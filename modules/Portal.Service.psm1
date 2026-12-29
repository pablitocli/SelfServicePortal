#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Service - restart and stop the portal from Admin > Portal, without touching the server console.
.DESCRIPTION
    The web request only records the action (data/service/action.json) and asks Pode to close; Start-Portal.ps1 reads
    the action once the server has stopped and leaves accordingly:
      - systemd (Linux package): restart = exit code 75 (Restart=on-failure starts it again), stop = exit code 0;
      - Windows scheduled task (-Supervisor ScheduledTask, set by packaging/windows/Install-Portal.ps1): restart = a
        detached helper waits for this process to end, then starts the task again (or the portal directly when the
        account may not start tasks); stop = the task ends;
      - console: restart = the portal starts again in the same console; stop = the script ends.
    Jobs run in their own processes. A restart / stop is refused while jobs are running unless forced: on Windows they
    keep running and are picked up again; under systemd they are ended with the service (and marked Failed).
    Sessions are kept in memory: everybody signs in again after a restart.
#>

Set-StrictMode -Version Latest
$script:ExitRestart = 75
$script:StartedAt = (Get-Date).ToUniversalTime()

function Get-PortalServiceActionPath { Join-Path (Get-PortalRoot) 'data/service/action.json' }

function Get-PortalServiceMode {
    <# systemd | ScheduledTask | console #>
    if ($env:INVOCATION_ID -and -not $IsWindows) { return 'systemd' }
    if ($env:SSP_SUPERVISOR -eq 'ScheduledTask') { return 'ScheduledTask' }
    return 'console'
}

function Get-PortalVersion {
    $p = Join-Path (Get-PortalRoot) 'CHANGELOG.md'
    if (Test-Path -LiteralPath $p) {
        foreach ($l in [System.IO.File]::ReadAllLines($p)) { if ($l -match '^## \[(\d+\.\d+\.\d+)\]') { return $Matches[1] } }   # not ReadLines: leaving its loop with return keeps the file open
    }
    return ''
}

function Get-PortalServiceInfo {
    <# What Admin > Portal shows. #>
    [CmdletBinding()] param()
    $proc = Get-Process -Id $PID
    $start = try { $proc.StartTime.ToUniversalTime() } catch { $script:StartedAt }
    $active = @(Get-PortalRequestList -Status 'Dispatched', 'Running')
    $queued = @(Get-PortalRequestList -Status 'Queued')
    $mode = Get-PortalServiceMode
    return [ordered]@{
        version = Get-PortalVersion
        host = [System.Net.Dns]::GetHostName()
        pid = $PID
        startedAt = $start.ToString('o')
        uptimeMinutes = [int]((Get-Date).ToUniversalTime() - $start).TotalMinutes
        mode = $mode
        powershell = $PSVersionTable.PSVersion.ToString()
        os = [System.Runtime.InteropServices.RuntimeInformation]::OSDescription
        runningJobs = @($active | ForEach-Object { [ordered]@{ id = $_.id; item = [string]$_.itemName; status = $_.status } })
        queuedJobs = $queued.Count
        startCommand = switch ($mode) {
            'systemd'       { 'sudo systemctl start ssp-portal' }
            'ScheduledTask' { 'Start-ScheduledTask -TaskName SelfServicePortal' }
            default         { 'pwsh -File .\Start-Portal.ps1' }
        }
        jobsSurviveRestart = ($mode -ne 'systemd')
        port = [int](Get-PortalConfig).portal.port
        basePath = [string]$env:SSP_ACTIVE_BASEPATH          # the path the running server answers on
        configuredBasePath = Get-PortalBasePath               # applied at the next restart
        defaultInterface = Get-PortalDefaultInterface
    }
}

function Get-PortalDefaultInterface {
    <# The interface that "/" opens (portal.defaultInterface): classic | next. Anything else is next. #>
    [CmdletBinding()] param()
    $p = (Get-PortalConfig).portal
    if ($p.Contains('defaultInterface') -and [string]$p['defaultInterface'] -ceq 'classic') { return 'classic' }
    return 'next'
}

function Set-PortalDefaultInterface {
    <# Applied at once. Going back is the same call with 'classic': no data or configuration depends on the interface. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [ValidateSet('classic', 'next')] [string] $Name, [Parameter(Mandatory)] [string] $Actor)
    Update-PortalConfig -Mutate { param($c) $c.portal['defaultInterface'] = $Name }.GetNewClosure()
    Write-PortalAudit -Actor $Actor -Action 'portal.interface' -Details @{ interface = $Name }
    return (Get-PortalServiceInfo)
}

function Set-PortalServiceBasePath {
    <#
    .SYNOPSIS Changes the secret path of the portal (portal.basePath). Takes effect after a restart.
    .PARAMETER Mode  Generate (new random path) | Root (no secret path) | Custom (-BasePath).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [ValidateSet('Generate', 'Root', 'Custom')] [string] $Mode, [string] $BasePath, [Parameter(Mandatory)] [string] $Actor)
    $new = switch ($Mode) { 'Generate' { New-PortalBasePath } 'Root' { '' } default { ([string]$BasePath).Trim().TrimEnd('/') } }
    if ($new -and -not $new.StartsWith('/')) { $new = '/' + $new }
    if (-not (Test-PortalBasePath $new)) {
        $ex = [System.Exception]::new('The secret path must be 8-64 letters, digits, - or _ (one segment).'); $ex.Data['status'] = 422; $ex.Data['fields'] = @{ basePath = 'One segment of 8-64 letters, digits, - or _.' }; throw $ex
    }
    Update-PortalConfig -Mutate { param($c) $c.portal['basePath'] = $new }.GetNewClosure()
    Write-PortalAudit -Actor $Actor -Action 'portal.basepath' -Details @{ mode = $Mode; secret = [bool]$new }
    return (Get-PortalServiceInfo)
}

function Request-PortalServiceAction {
    <#
    .SYNOPSIS Records a restart / stop and asks the server to close shortly after the HTTP answer is sent.
    .PARAMETER Force  Go on although jobs are running.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [ValidateSet('Restart', 'Stop')] [string] $Action, [Parameter(Mandatory)] [string] $Actor, [string] $Ip, [switch] $Force)
    $info = Get-PortalServiceInfo
    $running = @($info.runningJobs)
    if ($running.Count -and -not $Force) {
        $ex = [System.Exception]::new("$($running.Count) job(s) are running ($(@($running | ForEach-Object { $_.id }) -join ', ')). Wait for them, or confirm to go on.")
        $ex.Data['status'] = 409; $ex.Data['fields'] = @{ runningJobs = $running.Count }
        throw $ex
    }
    $path = Get-PortalServiceActionPath
    $null = New-Item -ItemType Directory -Path (Split-Path $path) -Force
    Write-PortalJson -Path $path -Value ([ordered]@{ action = $Action; by = $Actor; ip = [string]$Ip; at = (Get-PortalTimestamp); pid = $PID; mode = $info.mode; forced = [bool]$Force; runningJobs = $running.Count })
    Write-PortalAudit -Actor $Actor -Action "portal.$($Action.ToLowerInvariant())" -Target $info.host -Details @{ mode = $info.mode; forced = [bool]$Force; runningJobs = $running.Count; ip = [string]$Ip }
    Write-PortalLog -Level WARN -Message "Portal $($Action.ToLowerInvariant()) requested by $Actor ($($info.mode))."
    return [ordered]@{ action = $Action; mode = $info.mode; startCommand = $info.startCommand; jobsSurviveRestart = $info.jobsSurviveRestart; basePath = $info.configuredBasePath }
}

function Complete-PortalServiceAction {
    <#
    .SYNOPSIS Called by Start-Portal.ps1 after Start-PodeServer returned. Returns 'Restart', 'Stop' or '' (normal end)
              and removes the action file. A stale file (another process) is ignored.
    #>
    [CmdletBinding()] param()
    $path = Get-PortalServiceActionPath
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $a = Read-PortalJson -Path $path
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $a -or [int]$a['pid'] -ne $PID) { return '' }
    return [string]$a['action']
}

function Start-PortalRestartHelper {
    <#
    .SYNOPSIS Windows scheduled task: a detached process waits for this one to end, then starts the task again (or the
              portal directly when the account may not start tasks).
    #>
    [CmdletBinding()] param([Parameter(Mandatory)] [string] $ScriptPath, [string[]] $Arguments = @())
    $pwsh = (Get-Process -Id $PID).Path
    $argLine = (@($Arguments) | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ', '
    $cmd = @"
`$ErrorActionPreference = 'SilentlyContinue'
Wait-Process -Id $PID -Timeout 120
Start-Sleep -Seconds 2
`$ok = `$false
try { Start-ScheduledTask -TaskName 'SelfServicePortal' -ErrorAction Stop; `$ok = `$true } catch { }
if (-not `$ok) {
    `$env:SSP_SUPERVISOR = 'ScheduledTask'
    Start-Process -FilePath '$($pwsh -replace "'", "''")' -ArgumentList (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', '"$($ScriptPath -replace "'", "''")"') + @($argLine)) -WindowStyle Hidden -WorkingDirectory '$((Split-Path $ScriptPath) -replace "'", "''")'
}
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process -FilePath $pwsh -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $enc -WindowStyle Hidden | Out-Null
}

Export-ModuleMember -Function Get-PortalServiceMode, Get-PortalVersion, Get-PortalServiceInfo, Get-PortalDefaultInterface, Set-PortalDefaultInterface, Set-PortalServiceBasePath, Request-PortalServiceAction, Complete-PortalServiceAction, Start-PortalRestartHelper, Get-PortalServiceActionPath
