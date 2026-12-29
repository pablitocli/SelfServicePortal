#Requires -Version 5.1
# Revert-ToDhcp.ps1 - written into the guest by the migration step "Network mode" (static -> DHCP at next boot).
# Runs once at startup as SYSTEM: Static -> DHCP, wait for the lease, ipconfig /registerdns, verify the DNS record,
# then removes itself. Restores the original static values if no lease arrives (the VM is never left without an IP).
# __TASK_NAME__ and __DATA_FOLDER__ are replaced when the script is written.
$ErrorActionPreference = 'Continue'
$baseDir    = Join-Path $env:ProgramData '__DATA_FOLDER__'
$configPath = Join-Path $baseDir 'RevertToDhcp.json'
$taskName   = '__TASK_NAME__'
$startedAt  = (Get-Date).ToString('o')

try { Start-Transcript -Path (Join-Path $baseDir 'RevertToDhcp.log') -Append | Out-Null } catch { }

function Write-Step {
    param([string]$Message)
    Write-Host ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message)
}

function Save-Config {
    $config | ConvertTo-Json -Depth 5 | Set-Content -Path $configPath -Encoding UTF8
}

function Remove-RevertArtifacts {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $configPath -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $baseDir 'Revert-ToDhcp.ps1') -Force -ErrorAction SilentlyContinue
}

function ConvertTo-MacKey {
    param([string]$Mac)
    return ("$Mac" -replace '[^0-9A-Fa-f]', '').ToUpper()
}

# Match by MAC first (stable across the migration), then by adapter name, then by the static IP it was given.
function Find-Nic {
    param($Entry)
    $nics = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    $key  = ConvertTo-MacKey $Entry.MacAddress
    $nic  = $nics | Where-Object { $key -and (ConvertTo-MacKey $_.MacAddress) -eq $key } | Select-Object -First 1
    if ($nic) { Write-Step ("{0}: matched by MAC" -f $nic.Name); return $nic }
    $nic = $nics | Where-Object { $_.Name -eq $Entry.AdapterName } | Select-Object -First 1
    if ($nic) { Write-Step ("{0}: matched by adapter name (MAC changed)" -f $nic.Name); return $nic }
    $nic = $nics | Where-Object {
        Get-NetIPAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -eq $Entry.IPAddress }
    } | Select-Object -First 1
    if ($nic) { Write-Step ("{0}: matched by its static IP" -f $nic.Name) }
    return $nic
}

function Clear-Ipv4Config {
    param([int]$InterfaceIndex)
    Get-NetRoute -InterfaceIndex $InterfaceIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    Get-NetIPAddress -InterfaceIndex $InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
}

function Restore-Static {
    param($Entry, $Nic)
    try {
        Set-NetIPInterface -InterfaceIndex $Nic.ifIndex -Dhcp Disabled -ErrorAction Stop
        Clear-Ipv4Config -InterfaceIndex $Nic.ifIndex
        $p = @{
            InterfaceIndex = $Nic.ifIndex
            IPAddress      = $Entry.IPAddress
            PrefixLength   = [int]$Entry.PrefixLength
            ErrorAction    = 'Stop'
        }
        if ($Entry.DefaultGateway) { $p.DefaultGateway = $Entry.DefaultGateway }
        New-NetIPAddress @p | Out-Null
        if ($Entry.DnsServers) {
            Set-DnsClientServerAddress -InterfaceIndex $Nic.ifIndex -ServerAddresses @($Entry.DnsServers) -ErrorAction Stop
        }
        Write-Step ("{0}: original static {1}/{2} restored" -f $Nic.Name, $Entry.IPAddress, $Entry.PrefixLength)
    }
    catch {
        Write-Step ("{0}: FAILED to restore the original static values: {1}" -f $Nic.Name, $_.Exception.Message)
    }
}

Write-Step "=== Revert-ToDhcp started on $env:COMPUTERNAME ==="

if (-not (Test-Path $configPath)) {
    Write-Step 'No config file found - nothing to do. Removing the task.'
    Remove-RevertArtifacts
    try { Stop-Transcript | Out-Null } catch { }
    exit 0
}

$config = Get-Content -Path $configPath -Raw | ConvertFrom-Json
$config.Attempts = [int]$config.Attempts + 1
Save-Config
Write-Step ("Attempt {0} of {1}" -f $config.Attempts, $config.MaxAttempts)

# Phase 1: find each adapter (the NICs can take a while to show up at boot) and switch it to DHCP.
$work     = @()
$deadline = (Get-Date).AddMinutes(5)
foreach ($entry in @($config.Adapters | Where-Object { -not $_.Done })) {
    $nic = $null
    while (-not $nic -and (Get-Date) -lt $deadline) {
        $nic = Find-Nic $entry
        if (-not $nic) { Start-Sleep -Seconds 5 }
    }
    if (-not $nic) {
        Write-Step ("Adapter '{0}' (MAC {1}) not found - will retry on the next boot" -f $entry.AdapterName, $entry.MacAddress)
        continue
    }

    Write-Step ("{0}: switching Static {1} -> DHCP" -f $nic.Name, $entry.IPAddress)
    try {
        Clear-Ipv4Config -InterfaceIndex $nic.ifIndex
        Set-NetIPInterface -InterfaceIndex $nic.ifIndex -Dhcp Enabled -ErrorAction Stop
        Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ResetServerAddresses -ErrorAction Stop
        & ipconfig.exe /renew $nic.Name | Out-Null
        $work += [pscustomobject]@{ Entry = $entry; Nic = $nic }
    }
    catch {
        Write-Step ("{0}: FAILED to switch to DHCP: {1}" -f $nic.Name, $_.Exception.Message)
        Restore-Static -Entry $entry -Nic $nic
    }
}

# Phase 2: wait for the leases.
$leases    = @{}
$deadline  = (Get-Date).AddMinutes([int]$config.WaitMinutes)
$lastRenew = Get-Date
while ($work.Count -gt 0 -and $leases.Count -lt $work.Count -and (Get-Date) -lt $deadline) {
    foreach ($w in $work) {
        if ($leases.ContainsKey($w.Nic.ifIndex)) { continue }
        $ip = Get-NetIPAddress -InterfaceIndex $w.Nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.PrefixOrigin -eq 'Dhcp' -and $_.IPAddress -notlike '169.254.*' } |
            Select-Object -First 1
        if ($ip) {
            $leases[$w.Nic.ifIndex] = $ip
            Write-Step ("{0}: DHCP lease received {1}/{2}" -f $w.Nic.Name, $ip.IPAddress, $ip.PrefixLength)
        }
    }
    if ($leases.Count -lt $work.Count) {
        if (((Get-Date) - $lastRenew).TotalSeconds -ge 60) {
            foreach ($w in $work) {
                if (-not $leases.ContainsKey($w.Nic.ifIndex)) { & ipconfig.exe /renew $w.Nic.Name | Out-Null }
            }
            $lastRenew = Get-Date
        }
        Start-Sleep -Seconds 5
    }
}

# Phase 3: keep the adapters that got a lease; put the others back as they were.
foreach ($w in $work) {
    if ($leases.ContainsKey($w.Nic.ifIndex)) {
        $w.Entry.Done = $true
    }
    else {
        Write-Step ("{0}: no DHCP lease after {1} minute(s)" -f $w.Nic.Name, $config.WaitMinutes)
        Restore-Static -Entry $w.Entry -Nic $w.Nic
    }
}
Save-Config

# Phase 4: register the new address(es) in DNS and VERIFY the record. The DNS client registers asynchronously and a
# freshly booted VM often gets "DNS server failure" from its DNS server for the first minutes, so: register, then check
# every 30 s (re-registering on every 3rd check) for up to DnsVerifyMinutes, and log a clear verdict.
$dnsVerdict = 'NotApplicable'; $dnsFqdn = ''; $dnsMine = @(); $lastResolved = @(); $lastError = ''
if ($leases.Count -gt 0) {
    $dnsMine = @($leases.Values | ForEach-Object { $_.IPAddress })
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    $dnsFqdn = if ($cs -and $cs.PartOfDomain -and $cs.Domain) { "$($cs.DNSHostName).$($cs.Domain)" } else { $env:COMPUTERNAME }
    $verifyMinutes = 10
    if ($config.PSObject.Properties['DnsVerifyMinutes'] -and [int]$config.DnsVerifyMinutes -gt 0) { $verifyMinutes = [int]$config.DnsVerifyMinutes }
    $maxChecks = [math]::Max(1, [int][math]::Ceiling($verifyMinutes * 60 / 30))
    $verified = $false
    $check = 0
    while (-not $verified -and $check -lt $maxChecks) {
        if ($check % 3 -eq 0) {
            Write-Step 'Running: ipconfig /registerdns'
            & ipconfig.exe /registerdns | ForEach-Object { if ("$_".Trim()) { Write-Step "  $_" } }
        }
        Start-Sleep -Seconds $(if ($check -eq 0) { 20 } else { 30 })
        $check++
        try { Clear-DnsClientCache } catch { }
        $lastResolved = @(); $lastError = ''
        try {
            $lastResolved = @(Resolve-DnsName -Name $dnsFqdn -Type A -DnsOnly -ErrorAction Stop | Where-Object { $_.Type -eq 'A' } | ForEach-Object { $_.IPAddress })
            if (@($lastResolved | Where-Object { $_ -in $dnsMine }).Count -gt 0) { $verified = $true }
        }
        catch { $lastError = $_.Exception.Message }
        Write-Step ("DNS check {0}/{1}: {2} -> [{3}]{4}" -f $check, $maxChecks, $dnsFqdn, ($lastResolved -join ', '),
            $(if ($lastError) { "   error: $lastError" } elseif ($verified) { '   = the new lease' } else { '   (not the new lease yet)' }))
    }

    if ($verified) {
        $dnsVerdict = 'Verified'
        Write-Step ("DNS VERIFIED: {0} resolves to {1} (the new lease)" -f $dnsFqdn, ($lastResolved -join ', '))
    }
    else {
        $dnsVerdict = 'NotVerified'
        Write-Step ("DNS NOT VERIFIED after {0} minute(s): {1} resolves to [{2}], the new lease is {3}; last error: {4}" -f
            $verifyMinutes, $dnsFqdn, ($lastResolved -join ', '), ($dnsMine -join ', '), $(if ($lastError) { $lastError } else { 'none' }))
        foreach ($w in $work) {
            if ($leases.ContainsKey($w.Nic.ifIndex)) {
                $srv = @(Get-DnsClientServerAddress -InterfaceIndex $w.Nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses })
                Write-Step ("  {0}: DNS servers from DHCP: {1}" -f $w.Nic.Name, ($srv -join ', '))
            }
        }
        try {
            Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-DNS-Client'; StartTime = (Get-Date).AddMinutes(-($verifyMinutes + 10)) } -MaxEvents 5 -ErrorAction Stop | ForEach-Object {
                $m = ("$($_.Message)" -replace '\s+', ' ').Trim()
                if ($m.Length -gt 170) { $m = $m.Substring(0, 170) + '...' }
                Write-Step ("  DNS-Client event {0} at {1:HH:mm:ss}: {2}" -f $_.Id, $_.TimeCreated, $m)
            }
        }
        catch { }
        Write-Step '  Likely causes: the A record is static or owned by another account (secure dynamic updates), or the DNS servers DHCP handed out on this network cannot reach the zone. Check: Resolve-DnsName <fqdn> -Type A -DnsOnly ; ipconfig /registerdns'
    }
}

# Done when every adapter is converted; otherwise retry on the next boot until MaxAttempts, then give up (the original
# static values were restored above).
$remaining = @($config.Adapters | Where-Object { -not $_.Done }).Count
if ($remaining -eq 0) {
    Write-Step "All adapters are on DHCP (DNS: $dnsVerdict). Removing the scheduled task."
    Remove-RevertArtifacts
}
elseif ([int]$config.Attempts -ge [int]$config.MaxAttempts) {
    Write-Step "$remaining adapter(s) still not on DHCP after $($config.Attempts) attempt(s) - giving up and removing the task."
    Remove-RevertArtifacts
}
else {
    Write-Step "$remaining adapter(s) still pending - the task stays armed for the next boot."
}

# Leave the outcome where it can be collected later (the scheduled task itself is gone by now).
try {
    [pscustomobject]@{
        ComputerName    = $env:COMPUTERNAME
        StartedAt       = $startedAt
        FinishedAt      = (Get-Date).ToString('o')
        Attempt         = [int]$config.Attempts
        AdaptersOnDhcp  = @($config.Adapters | Where-Object { $_.Done } | ForEach-Object { $_.AdapterName })
        AdaptersPending = @($config.Adapters | Where-Object { -not $_.Done } | ForEach-Object { $_.AdapterName })
        NewIPs          = $dnsMine
        Dns             = $dnsVerdict
        Fqdn            = $dnsFqdn
        ResolvedTo      = $lastResolved
        DnsLastError    = $lastError
    } | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $baseDir 'RevertToDhcp.result.json') -Encoding UTF8
}
catch { }

Write-Step '=== Revert-ToDhcp finished ==='
try { Stop-Transcript | Out-Null } catch { }
