# Guest script (Windows PowerShell 5.1) - migration inventory. READ-ONLY.
# Sent by Portal.MigrationOps through VMware Tools (Invoke-VMScript); __PAYLOAD_B64__ is replaced by a base64 JSON payload.
# Output: one "__SSP_JSON=" line.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$out = [ordered]@{
    computer = $env:COMPUTERNAME; domain = ''; partOfDomain = $false; domainRole = 0; os = ''
    elevated = $false; adapters = @(); lowSpace = @(); pendingReboot = $false
    localAdmin = 'Missing'; localAdminEnabled = $false; localAdminIsAdmin = $false; localAdminOwned = $false
    secureChannel = ''; bootTask = 'None'; bootResult = $null; errors = @()
}
function Add-Err([string] $m) { $script:out.errors += $m }

try { $out.elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { Add-Err "elevation: $($_.Exception.Message)" }

$cs = $null
try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $out.partOfDomain = [bool]$cs.PartOfDomain; $out.domain = "$($cs.Domain)"; $out.domainRole = [int]$cs.DomainRole
    $out.os = "$((Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption)"
}
catch { Add-Err "computer system: $($_.Exception.Message)" }

# Network: one entry per IPv4-configured interface (DHCP / static, every address, gateway(s), IPv4 DNS servers).
try {
    foreach ($cfg in @(Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4Address })) {
        $ad = Get-NetAdapter -InterfaceIndex $cfg.InterfaceIndex -ErrorAction SilentlyContinue
        $if = Get-NetIPInterface -InterfaceIndex $cfg.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $all = @($cfg.IPv4Address | ForEach-Object { [pscustomobject]@{ ip = "$($_.IPAddress)"; prefix = [int]$_.PrefixLength; origin = "$($_.PrefixOrigin)" } })
        $addrs = @($all | Where-Object { $_.ip -notlike '169.254.*' })
        $dns = @()
        foreach ($d in @($cfg.DNSServer)) { if ($d.AddressFamily -eq 2) { foreach ($s in @($d.ServerAddresses)) { $dns += "$s" } } }
        $out.adapters += [pscustomobject]@{
            index     = [int]$cfg.InterfaceIndex
            alias     = "$($cfg.InterfaceAlias)"
            mac       = $(if ($ad) { ("$($ad.MacAddress)" -replace '-', ':').ToLower() } else { '' })
            dhcp      = [bool]($if -and "$($if.Dhcp)" -eq 'Enabled')
            addresses = $addrs
            apipaOnly = [bool]($all.Count -gt 0 -and $addrs.Count -eq 0)
            gateways  = @($cfg.IPv4DefaultGateway | ForEach-Object { "$($_.NextHop)" })
            dns       = $dns
        }
    }
}
catch { Add-Err "network: $($_.Exception.Message)" }

# Free space on fixed disks.
try {
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | Where-Object { $_.Size -gt 0 } | ForEach-Object {
        $freeGB = [math]::Round($_.FreeSpace / 1GB, 1); $pct = [math]::Round(100 * $_.FreeSpace / $_.Size)
        if ($freeGB -lt [double]$P.minFreeGB -or $pct -lt [int]$P.minFreePercent) { $out.lowSpace += ('{0} {1} GB free ({2}%)' -f $_.DeviceID, $freeGB, $pct) }
    }
}
catch { Add-Err "disks: $($_.Exception.Message)" }

# Pending reboot (servicing stack / Windows Update).
$out.pendingReboot = [bool]((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                            (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))

# Break-glass local admin: exists, enabled, member of Administrators (by SID, works on localized Windows), created by the portal.
try {
    if ($out.domainRole -ge 4) { $out.localAdmin = 'n/a (domain controller)' }
    else {
        $u = Get-LocalUser -Name $P.localAdmin -ErrorAction SilentlyContinue
        if ($u) {
            $out.localAdmin = 'Present'; $out.localAdminEnabled = [bool]$u.Enabled
            $sid = "$($u.SID.Value)"
            $members = @()
            try { $members = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { "$($_.SID.Value)" }) }
            catch {
                $grp = [ADSI]("WinNT://$env:COMPUTERNAME/" + ((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]) + ',group')
                $members = @($grp.Invoke('Members') | ForEach-Object { (New-Object Security.Principal.SecurityIdentifier($_.GetType().InvokeMember('objectSid', 'GetProperty', $null, $_, $null), 0)).Value })
            }
            $out.localAdminIsAdmin = ($members -contains $sid)
            $mk = Get-ItemProperty -Path $P.markerKey -ErrorAction SilentlyContinue
            $out.localAdminOwned = [bool]($mk -and "$($mk.LocalAdminSid)" -eq $sid)
        }
    }
}
catch { Add-Err "local admin: $($_.Exception.Message)" }

# Domain secure channel.
try {
    if (-not $out.partOfDomain) { $out.secureChannel = 'Not domain-joined' }
    elseif ($out.domainRole -ge 4) { $out.secureChannel = 'n/a (domain controller)' }
    else { $out.secureChannel = $(if (Test-ComputerSecureChannel -ErrorAction Stop) { 'OK' } else { 'BROKEN' }) }
}
catch { $out.secureChannel = "Error: $($_.Exception.Message)" }

# One-time "static -> DHCP at next boot" task and the result it leaves behind.
try {
    if (Get-ScheduledTask -TaskName $P.bootTaskName -ErrorAction SilentlyContinue) { $out.bootTask = 'Armed' }
    $rf = Join-Path (Join-Path $env:ProgramData $P.dataFolder) 'RevertToDhcp.result.json'
    if (Test-Path $rf) {
        $r = Get-Content -Path $rf -Raw | ConvertFrom-Json
        $out.bootResult = [pscustomobject]@{ dns = "$($r.Dns)"; finishedAt = "$($r.FinishedAt)"; pending = @($r.AdaptersPending); onDhcp = @($r.AdaptersOnDhcp); newIps = @($r.NewIPs); attempt = [int]$r.Attempt }
    }
}
catch { Add-Err "boot task: $($_.Exception.Message)" }

Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$out) -Depth 6 -Compress))
