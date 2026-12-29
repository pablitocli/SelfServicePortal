# Guest script (Windows PowerShell 5.1) - cancel the armed "static -> DHCP at next boot" task. Payload: taskName, dataFolder.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$res = [ordered]@{ status = 'OK'; action = 'NotFound'; detail = '' }
try {
    if (Get-ScheduledTask -TaskName $P.taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $P.taskName -Confirm:$false -ErrorAction Stop
        $baseDir = Join-Path $env:ProgramData $P.dataFolder
        Remove-Item (Join-Path $baseDir 'Revert-ToDhcp.ps1'), (Join-Path $baseDir 'RevertToDhcp.json') -Force -ErrorAction SilentlyContinue
        $res.action = 'Cancelled'
    }
}
catch { $res.status = 'Error'; $res.action = 'Failed'; $res.detail = $_.Exception.Message }
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress))
