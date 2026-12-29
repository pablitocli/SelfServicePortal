#Requires -Version 7.2
<#
.SYNOPSIS
    Tests an AI engine of Admin > RCA out of the web process (started by Start-PortalRcaEngineTest).
.DESCRIPTION
    Sends a fixed question, never case data. Writes data/rca/engine-<engine>.test.json.
#>
[CmdletBinding()] param([Parameter(Mandatory)] [ValidatePattern('^[a-z][a-z-]{1,30}$')] [string] $Engine, [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9+/=]+$')] [string] $ActorB64)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
foreach ($m in 'Core', 'Security', 'Vault', 'Jobs', 'RcaAi') { Import-Module (Join-Path $root "modules/Portal.$m.psm1") -Force -DisableNameChecking }
$r = Invoke-PortalRcaEngineTest -Engine $Engine -Actor ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ActorB64)))
Write-Host "$(if ($r.ok) { 'OK' } else { 'NOT OK' }): $($r.message)"
