# Guest script (Windows PowerShell 5.1) - remove the migration break-glass account and cancel a pending DHCP boot task.
# Payload: user, markerKey, bootTaskName, dataFolder, dryRun, force (remove even when not created by the portal).
# Only an account whose SID matches the marker written at creation is removed. When the script itself runs as that
# account (no other guest login works any more), the removal is handed to a one-time SYSTEM task one minute later.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$res = [ordered]@{ computer = $env:COMPUTERNAME; user = $P.user; action = ''; bootTask = 'NotFound'; status = 'OK'; detail = '' }
$baseDir = Join-Path $env:ProgramData $P.dataFolder

try {
    if (Get-ScheduledTask -TaskName $P.bootTaskName -ErrorAction SilentlyContinue) {
        if ($P.dryRun) { $res.bootTask = 'WouldRemove' }
        else {
            Unregister-ScheduledTask -TaskName $P.bootTaskName -Confirm:$false -ErrorAction Stop
            Remove-Item (Join-Path $baseDir 'Revert-ToDhcp.ps1'), (Join-Path $baseDir 'RevertToDhcp.json') -Force -ErrorAction SilentlyContinue
            $res.bootTask = 'Removed'
        }
    }
}
catch { $res.bootTask = 'Failed'; $res.status = 'Error'; $res.detail = "boot task: $($_.Exception.Message)" }

try {
    $u = Get-LocalUser -Name $P.user -ErrorAction SilentlyContinue
    if (-not $u) { $res.action = 'NotFound' }
    else {
        $mk = Get-ItemProperty -Path $P.markerKey -ErrorAction SilentlyContinue
        $owned = [bool]($mk -and "$($mk.LocalAdminSid)" -eq "$($u.SID.Value)")
        if (-not $owned -and -not $P.force) { $res.action = 'SkippedNotOwned'; $res.detail = 'the account was not created by the portal - left in place' }
        elseif ($P.dryRun) { $res.action = 'WouldRemove' }
        elseif ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "$($u.SID.Value)") {
            # Running as the account itself: delete it from a one-time SYSTEM task once this session has ended.
            $cmd = "Remove-LocalUser -SID '$($u.SID.Value)' -ErrorAction SilentlyContinue; Remove-Item -Path '$($P.markerKey)' -Recurse -Force -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName 'SSP-RemoveBreakGlass' -Confirm:`$false"
            $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
            $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $enc"
            $trg = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1))
            $prn = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
            Register-ScheduledTask -TaskName 'SSP-RemoveBreakGlass' -Action $act -Trigger $trg -Principal $prn -Force | Out-Null
            $res.action = 'RemovalScheduled'; $res.detail = 'removed by a SYSTEM task in about one minute (the script ran as this account)'
        }
        else {
            Remove-LocalUser -SID $u.SID -ErrorAction Stop
            Remove-Item -Path $P.markerKey -Recurse -Force -ErrorAction SilentlyContinue
            $res.action = 'Removed'
        }
    }
}
catch { $res.action = 'Failed'; $res.status = 'Error'; $res.detail = ($res.detail + ' ' + $_.Exception.Message).Trim() }
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress))
