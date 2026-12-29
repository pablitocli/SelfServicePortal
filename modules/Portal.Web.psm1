#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Web - framework-agnostic API helpers used by the Pode routes in Start-Portal.ps1.
.DESCRIPTION
    Routes stay thin: they call Invoke-PortalApi with the authenticated user and an action scriptblock,
    then write the returned Status/Body with Write-PodeJsonResponse. Keeping Pode out of this module
    makes the API logic testable without a running web server (see tests/).
#>

Set-StrictMode -Version Latest

function New-PortalApiError {
    <# Throws an exception carrying an HTTP status code (and optional field errors). #>
    param(
        [Parameter(Mandatory)] [int] $Status,
        [Parameter(Mandatory)] [string] $Message,
        $Fields
    )
    $ex = [System.InvalidOperationException]::new($Message)
    $ex.Data['status'] = $Status
    if ($Fields) { $ex.Data['fields'] = $Fields }
    throw $ex
}

function Invoke-PortalApi {
    <#
    .SYNOPSIS Runs an API action with session checks, authorization and uniform error handling.
    .PARAMETER WebEvent        Pode $WebEvent (auth user, client IP, headers). Tests may pass -AuthUser instead.
    .PARAMETER Roles           Any of these roles is required (default: any portal role).
    .PARAMETER Permission      Named permission (catalog.manage, security.manage, vault.manage, connections.manage, audit.read).
    .PARAMETER AllowRestricted Usable while a password change / MFA enrolment is pending (account self-service).
    .PARAMETER RequireReauth   Sensitive action: password re-entered within the re-authentication window.
    .PARAMETER Action          { param($User) ... return body }   ($User.meta = client ip / user agent)
    .OUTPUTS   @{ Status = int; Body = object }
    #>
    [CmdletBinding()]
    param(
        $WebEvent,
        $AuthUser,
        [string[]] $Roles,
        [string] $Permission,
        [switch] $AllowRestricted,
        [switch] $RequireReauth,
        [switch] $SkipSessionGate,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    try {
        $meta = if ($WebEvent) { Get-PortalRequestMeta -WebEvent $WebEvent } else { [ordered]@{ ip = ''; background = $false; userAgent = '' } }
        if (-not $AuthUser -and $WebEvent) { try { $AuthUser = $WebEvent.Auth.User } catch { } }
        if (-not $AuthUser) { New-PortalApiError -Status 401 -Message 'Not signed in.' -Fields @{ code = 'SESSION_EXPIRED' } }
        $user = Get-PortalUserContext -AuthUser $AuthUser -ClientIp $meta.ip
        if ($WebEvent -and -not $SkipSessionGate) {
            $null = Test-PortalSessionGate -Sid $user.sid -Background:$meta.background -AllowRestricted:$AllowRestricted -RequireReauth:$RequireReauth
        }
        if (-not $user.roles) { New-PortalApiError -Status 403 -Message 'Your account is not mapped to any portal role.' }
        if ($Roles -and -not (Test-PortalRole -User $user -Role $Roles)) { New-PortalApiError -Status 403 -Message 'Insufficient permissions.' }
        if ($Permission -and -not (Test-PortalPermission -User $user -Permission $Permission)) {
            $why = if ($user.networkRestricted) { ' Administrative roles are only available from the management network.' } else { '' }
            New-PortalApiError -Status 403 -Message "Insufficient permissions.$why"
        }
        $user['meta'] = $meta
        $body = & $Action $user
        return @{ Status = 200; Body = $body }
    }
    catch {
        $ex = $_.Exception
        while ($ex.InnerException -and -not $ex.Data.Contains('status')) { $ex = $ex.InnerException }
        if ($ex.Data.Contains('status')) {
            $b = [ordered]@{ error = $ex.Message }
            if ($ex.Data.Contains('fields')) { $b['fields'] = $ex.Data['fields'] }
            return @{ Status = [int]$ex.Data['status']; Body = $b }
        }
        $ref = [guid]::NewGuid().ToString('N').Substring(0, 8)
        try { Write-PortalLog -Level ERROR -Message "API error [$ref]: $($_.Exception.Message) $($_.ScriptStackTrace)" } catch { }
        return @{ Status = 500; Body = [ordered]@{ error = "Unexpected server error (ref $ref)." } }
    }
}

function Assert-PortalRequestVisible {
    <# Requesters see their own requests; Approvers/Admins see all. #>
    param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)] $User)
    if ($Request.requester.username -eq $User.username) { return }
    if ((Test-PortalRole -User $User -Role 'Approver', 'Admin') -and
        (Test-PortalTeamAccess -User $User -Teams @(if ($Request.Contains('teams')) { $Request.teams } else { @() }))) { return }
    New-PortalApiError -Status 404 -Message 'Request not found.'
}

function Get-PortalRequestView {
    <# Request document + UI permission flags for the current user. #>
    param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)] $User)
    $view = [ordered]@{}
    foreach ($k in $Request.Keys) { if ($k -ne 'execution') { $view[$k] = $Request[$k] } }
    $view['execution'] = [ordered]@{ timeoutMinutes = $Request.execution.timeoutMinutes }
    $view['canApprove'] = [bool](Test-PortalCanApprove -Request $Request -User $User)
    $view['reports'] = @(Get-PortalRequestReport -Id $Request.id)
    $view['requiresReauth'] = [bool]($Request.execution.Contains('requireReauth') -and $Request.execution.requireReauth)
    $view['canCancel']  = [bool](@('PendingApproval', 'Queued') -contains $Request.status -and
                                 ($Request.requester.username -eq $User.username -or (Test-PortalRole -User $User -Role 'Admin')))
    $view['resubmit'] = Get-PortalResubmitState -Request $Request -User $User
    return $view
}

function Get-PortalResubmitState {
    <#
    .SYNOPSIS Can this request be launched again (same item, same or edited values, as a NEW request)?
    .OUTPUTS  @{ allowed; reason; itemId; waveUrl }  - a migration step is run again from its wave (gating).
    #>
    param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)] $User)
    $out = [ordered]@{ allowed = $false; reason = ''; itemId = [string]$Request.itemId; waveUrl = '' }
    if (@('Succeeded', 'Failed', 'Rejected', 'Cancelled') -notcontains [string]$Request.status) { $out.reason = 'The request has not finished.'; return $out }
    if ($Request.Contains('migration') -and $Request.migration) {
        $out.reason = 'A migration step is run again from its wave.'
        $out.waveUrl = "#/migration/$($Request.migration.waveId)/step/$($Request.migration.step)"
        return $out
    }
    if ($Request.requester.username -ne $User.username -and -not (Test-PortalRole -User $User -Role 'Admin')) { $out.reason = 'Only the requester or an Admin can launch it again.'; return $out }
    $item = Get-PortalCatalogItem -Id ([string]$Request.itemId)
    if (-not $item -or -not (Test-PortalItemAccess -Item $item -User $User)) { $out.reason = 'The catalog item is no longer available to you.'; return $out }
    if ($item.Contains('migration') -and [string]$item.migration.step -notlike 'tool-*') { $out.reason = 'A migration step is run again from its wave.'; return $out }
    $out.allowed = $true
    return $out
}

$script:PageCache = @{}
function Write-PortalPage {
    <#
    .SYNOPSIS Serves web/<Name> with <base href="<basePath>/"> so that every relative URL of the UI (api/, assets/,
              brand/, login) resolves under the secret base path.
    .PARAMETER NoBase  Pages at <basePath>/<name>: relative URLs already resolve under the base path, and without
              <base> the #/... links stay on that page.
    #>
    param([Parameter(Mandatory)] [ValidateSet('index.html', 'login.html', 'next/index.html')] [string] $Name, [switch] $NoBase)
    # The path the running server answers on: a new portal.basePath only takes effect after a restart.
    $bp = if ($null -ne [Environment]::GetEnvironmentVariable('SSP_ACTIVE_BASEPATH_SET')) { [string]$env:SSP_ACTIVE_BASEPATH } else { Get-PortalBasePath }
    $path = Join-Path (Get-PortalPath -Name Web) $Name
    # Version stamp of the web files: assets/*.js|css get ?v=<stamp>, so a browser never keeps an old script after an update.
    $assets = Join-Path (Get-PortalPath -Name Web) 'assets'
    $dirs = @($assets) + @(if ($Name -eq 'next/index.html') { Join-Path (Get-PortalPath -Name Web) 'next/app' })
    $stamp = (@(Get-Item -LiteralPath $path) + @(Get-ChildItem -LiteralPath $dirs -File -Include *.js, *.css -Recurse) | Measure-Object -Property LastWriteTimeUtc -Maximum).Maximum.Ticks
    $key = "$Name|$bp|$NoBase"
    if (-not $script:PageCache.ContainsKey($key) -or $script:PageCache[$key].stamp -ne $stamp) {
        $html = [System.IO.File]::ReadAllText($path)
        if (-not $NoBase) { $html = ([regex]'(?i)<head>').Replace($html, "<head>`n  <base href=`"$bp/`">", 1) }
        $html = ([regex]'((?:src|href)="(?:assets|next-app)/[A-Za-z0-9_./-]+\.(?:js|css))"').Replace($html, "`$1?v=$stamp`"")
        $script:PageCache[$key] = @{ stamp = $stamp; html = $html }
    }
    Set-PodeHeader -Name 'Referrer-Policy' -Value 'no-referrer'     # never leak the secret path to other sites
    Set-PodeHeader -Name 'Cache-Control' -Value 'no-cache'
    Write-PodeTextResponse -Value $script:PageCache[$key].html -ContentType 'text/html; charset=utf-8'
}

Export-ModuleMember -Function New-PortalApiError, Invoke-PortalApi, Assert-PortalRequestVisible, Get-PortalRequestView, Get-PortalResubmitState, Write-PortalPage
