#Requires -Version 7.2
<#
.SYNOPSIS
    Discovers a site's vCenter (version, datacenters, clusters, hosts, datastores, port groups, folders, templates, DNS / NTP)
    and writes data/inventory/<SITE>.discovery.json.
.DESCRIPTION
    Started by Admin > vCenter connections > "Connect a vCenter" and "Re-discover". Runs out-of-process with the portal
    service identity and the credential stored in the portal vault, exactly like Test-VCenterConnection.ps1, so a green
    result also guarantees that jobs can authenticate. Read-only: nothing is created or changed in vCenter.
    The portal (Portal.Sites: Invoke-PortalSiteDiscovery) turns the result into site settings. A successful discovery also
    writes data/inventory/<SITE>.conn.json, like a connection test.
#>
[CmdletBinding()]
param([Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9_-]+$')] [string] $Site)

$ErrorActionPreference = 'Stop'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
Import-Module (Join-Path $root 'modules/Portal.Core.psm1') -Force
Import-Module (Join-Path $root 'automation/lib/Portal.Vsphere.psm1') -Force

$Site = $Site.ToUpper()
$inv  = Get-PortalPath -Name Inventory
$out  = Join-Path $inv "$Site.discovery.json"
Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
$vi = $null
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $siteCfg = Get-PortalSite -Code $Site
    if (-not $siteCfg) { throw "Site $Site not found." }
    $vi = Connect-PortalVIServer -SiteCode $Site -AllowDisabled
    $d = Get-PortalVCenterDiscovery -Server $vi
    $trusted = Test-PortalTlsTrust -HostName ([string]$siteCfg.vcenter) -UseSystemProxy:([bool]($siteCfg.Contains('useSystemProxy') -and $siteCfg.useSystemProxy))
    $result = [ordered]@{ ok = $true; discoveredAt = (Get-PortalTimestamp); durationMs = $sw.ElapsedMilliseconds; certificateTrusted = $trusted; error = $null }
    foreach ($k in $d.Keys) { $result[$k] = $d[$k] }
    Write-PortalJson -Path $out -Value $result
    $wc = [ordered]@{}
    Write-PortalJson -Path (Join-Path $inv "$Site.conn.json") -Value ([ordered]@{
        ok = $true; testedAt = $result.discoveredAt; durationMs = $sw.ElapsedMilliseconds; vcenter = $vi.Name; version = "$($vi.Version) build $($vi.Build)"
        user = $vi.User; datacenters = @($d.datacenters); clusters = @($d.clusters | ForEach-Object { $_.name }); workloadClusters = $wc; error = $null
    })
}
catch {
    Write-PortalJson -Path $out -Value ([ordered]@{ ok = $false; discoveredAt = (Get-PortalTimestamp); durationMs = $sw.ElapsedMilliseconds; error = (Get-PortalErrorDetail -ErrorRecord $_) })
    exit 1
}
finally {
    Disconnect-PortalVIServer -Server $vi
}
