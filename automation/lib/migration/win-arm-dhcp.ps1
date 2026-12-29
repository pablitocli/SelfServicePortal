# Guest script (Windows PowerShell 5.1) - arm the one-time "static -> DHCP at next boot" task.
# Payload: dryRun, taskName, dataFolder, waitMinutes, dnsVerifyMinutes, scriptB64 (Revert-ToDhcp.ps1, UTF-8).
# Every static adapter (non link-local) is scheduled. Nothing changes on the network now: the switch happens at the
# first boot after the move. The folder gets an explicit ACL (SYSTEM + Administrators only) because the script runs as SYSTEM.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$out = [ordered]@{ computer = $env:COMPUTERNAME; action = ''; adapters = @(); timeLimitMinutes = 0; status = 'OK'; detail = '' }
try {
    $entries = @()
    foreach ($cfg in @(Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4Address })) {
        $if = Get-NetIPInterface -InterfaceIndex $cfg.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if (-not $if -or "$($if.Dhcp)" -eq 'Enabled') { continue }
        $addrs = @($cfg.IPv4Address | Where-Object { "$($_.IPAddress)" -notlike '169.254.*' })
        if (-not $addrs.Count) { continue }
        $nic = Get-NetAdapter -InterfaceIndex $cfg.InterfaceIndex -ErrorAction Stop
        $entries += [pscustomobject]@{
            AdapterName    = $nic.Name
            MacAddress     = $nic.MacAddress
            IPAddress      = "$($addrs[0].IPAddress)"
            PrefixLength   = [int]$addrs[0].PrefixLength
            DefaultGateway = "$(@($cfg.IPv4DefaultGateway | ForEach-Object { $_.NextHop })[0])"
            DnsServers     = @(@($cfg.DNSServer) | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses } | ForEach-Object { "$_" })
            Secondary      = [int]($addrs.Count - 1)
            Done           = $false
        }
    }
    $out.adapters = @($entries | ForEach-Object { [pscustomobject]@{ alias = $_.AdapterName; ip = $_.IPAddress; prefix = $_.PrefixLength; secondary = $_.Secondary } })
    $limit = 5 + [int]$P.waitMinutes + [int]$P.dnsVerifyMinutes + 10
    $out.timeLimitMinutes = $limit
    $armed = [bool](Get-ScheduledTask -TaskName $P.taskName -ErrorAction SilentlyContinue)
    if (-not $entries.Count) { $out.action = 'NoStaticAdapters' }
    elseif ($P.dryRun) { $out.action = $(if ($armed) { 'WouldRearm' } else { 'WouldArm' }) }
    else {
        $baseDir = Join-Path $env:ProgramData $P.dataFolder
        if (-not (Test-Path $baseDir)) { New-Item -ItemType Directory -Path $baseDir -Force | Out-Null }
        # SYSTEM and Administrators only: a standard user must not be able to replace a script that runs as SYSTEM.
        & icacls.exe $baseDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "could not set the permissions of $baseDir (icacls exit $LASTEXITCODE)" }
        $scriptPath = Join-Path $baseDir 'Revert-ToDhcp.ps1'
        $configPath = Join-Path $baseDir 'RevertToDhcp.json'
        $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$P.scriptB64))
        Set-Content -Path $scriptPath -Value $text -Encoding UTF8         # UTF-8 with BOM for Windows PowerShell 5.1
        [pscustomobject]@{ WaitMinutes = [int]$P.waitMinutes; DnsVerifyMinutes = [int]$P.dnsVerifyMinutes; MaxAttempts = 3; Attempts = 0
                           Adapters = @($entries | Select-Object AdapterName, MacAddress, IPAddress, PrefixLength, DefaultGateway, DnsServers, Done) } |
            ConvertTo-Json -Depth 5 | Set-Content -Path $configPath -Encoding UTF8
        Remove-Item (Join-Path $baseDir 'RevertToDhcp.result.json') -Force -ErrorAction SilentlyContinue   # an old result must not be read as the new one
        $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$scriptPath`""
        $trigger   = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $limit) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $P.taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force `
            -Description 'One-time (migration): Static -> DHCP + ipconfig /registerdns at the first boot after the move' | Out-Null
        if (-not (Get-ScheduledTask -TaskName $P.taskName -ErrorAction SilentlyContinue)) { throw "task '$($P.taskName)' was not found after registering it" }
        $out.action = $(if ($armed) { 'Rearmed' } else { 'Armed' })
    }
}
catch { $out.status = 'Error'; $out.action = 'Failed'; $out.detail = $_.Exception.Message }
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$out) -Depth 5 -Compress))
