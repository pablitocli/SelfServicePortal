#Requires -Version 7.2
<#
.SYNOPSIS
    Discovers the Aria Operations instance of a site from its endpoint and account only (version, TLS trust, authentication
    source, report definitions) and writes data/inventory/<SITE>.aria.discovery.json.
.DESCRIPTION
    Started by Admin > vCenter connections > Aria Operations > "Connect and discover". Runs out-of-process with the portal
    service identity and the account stored in the portal vault (entry aria-<site>), like Test-AriaConnection.ps1.
    The result is also written as data/inventory/<SITE>.aria.json (same shape as a connection test), so the report
    definitions appear in the Admin page. The portal (Portal.Sites: Invoke-PortalSiteAriaDiscovery) applies the result.
    Nothing is changed in Aria; the token is released at the end.
#>
[CmdletBinding()]
param([Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9_-]+$')] [string] $Site)

$ErrorActionPreference = 'Stop'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
Import-Module (Join-Path $root 'modules/Portal.Core.psm1') -Force
Import-Module (Join-Path $root 'modules/Portal.Vault.psm1') -Force
Import-Module (Join-Path $root 'automation/lib/Portal.AriaOps.psm1') -Force

$Site = $Site.ToUpper()
$inv  = Get-PortalPath -Name Inventory
$out  = Join-Path $inv "$Site.aria.discovery.json"
$test = Join-Path $inv "$Site.aria.json"
Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $siteCfg = Get-PortalSite -Code $Site
    if (-not $siteCfg) { throw "Site $Site not found." }
    $a = if ($siteCfg.Contains('aria')) { $siteCfg.aria } else { @{} }
    $ep = if ($a.Contains('endpoint')) { [string]$a.endpoint } else { '' }
    if (-not $ep) { throw 'Enter the Aria Operations endpoint first.' }
    $id = if ($a.Contains('credential') -and $a.credential.Contains('id')) { [string]$a.credential.id } else { '' }
    if (-not $id) { throw 'No Aria Operations account stored for this site.' }
    $cred = Get-PortalVaultCredential -Id $id -Purpose site -Actor "aria:$Site"
    $d = Invoke-PortalAriaDiscovery -Endpoint $ep -Credential $cred -UseSystemProxy:([bool]($a.Contains('useSystemProxy') -and $a.useSystemProxy))
    $d['discoveredAt'] = Get-PortalTimestamp; $d['durationMs'] = $sw.ElapsedMilliseconds; $d['error'] = $null
    Write-PortalJson -Path $out -Value $d
    Write-PortalJson -Path $test -Value ([ordered]@{ ok = $true; testedAt = $d.discoveredAt; durationMs = $sw.ElapsedMilliseconds; endpoint = $d.endpoint; version = $d.version
                                                     user = $d.user; virtualMachines = $d.virtualMachines; reportDefinitions = @($d.reportDefinitions); error = $null })
}
catch {
    $err = Get-PortalErrorDetail -ErrorRecord $_
    Write-PortalJson -Path $out -Value ([ordered]@{ ok = $false; discoveredAt = (Get-PortalTimestamp); durationMs = $sw.ElapsedMilliseconds; error = $err })
    Write-PortalJson -Path $test -Value ([ordered]@{ ok = $false; testedAt = (Get-PortalTimestamp); durationMs = $sw.ElapsedMilliseconds; reportDefinitions = @(); error = $err })
    exit 1
}
