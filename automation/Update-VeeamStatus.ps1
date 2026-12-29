#Requires -Version 7.2
<#
.SYNOPSIS
    Collects the state of the Veeam Backup & Replication server (Admin > Migration) into data/inventory/veeam.json:
    jobs with their last result, sessions of the last 7 days, repositories, proxies, version and license.
.DESCRIPTION
    Read-only; started by the portal every inventory.refreshIntervalMinutes or from the Veeam page, in its own process.
    Same account as the migration waves (vault entry operations.migration.credentials.veeam). No secret is written.
    A failed collection keeps the last good data and records the error. Windows only (Veeam.Backup.PowerShell).
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
foreach ($m in 'modules/Portal.Core.psm1', 'modules/Portal.Vault.psm1', 'modules/Portal.Migration.psm1', 'automation/lib/Portal.MigrationOps.psm1') { Import-Module (Join-Path $root $m) -Force -DisableNameChecking }

$out = Join-Path (Get-PortalPath -Name Inventory) 'veeam.json'
$started = Get-PortalTimestamp
$set = Get-PortalMigrationSettings
$server = [string]$set.veeam.server
$finish = { param($state) Write-PortalJson -Path "$out.status" -Value ([ordered]@{ state = $state; pid = $PID; startedAt = $started; finishedAt = (Get-PortalTimestamp) }) }
if (-not $server) { & $finish 'Skipped'; exit 0 }
if (-not $IsWindows) {
    Write-PortalJson -Path $out -Value ([ordered]@{ configuredServer = $server; supported = $false; collectedAt = $null; error = 'The state of Veeam can only be read from a portal on Windows with the Veeam Backup & Replication console.' })
    & $finish 'Unsupported'; exit 0
}
$connected = $false
try {
    Import-MigVeeam
    $cred = $null
    if (-not $set.veeam.useCurrentUser) {
        $id = [string]$set.credentials.veeam
        if (-not $id) { throw 'No vault entry is configured for the Veeam account (Admin > Migration).' }
        $cred = (Get-PortalVaultSecret -Id $id -Purpose system -Actor 'veeam-status').Credential
    }
    try { Disconnect-VBRServer -ErrorAction SilentlyContinue } catch { }
    Connect-MigVbr -Server $server -Port ([int]$set.veeam.port) -Credential $cred -AcceptTlsCertificate:([bool]$set.veeam.acceptTlsCertificate)
    $connected = $true
    $s = Get-MigVeeamStatus
    $s['configuredServer'] = $server
    Write-PortalJson -Path $out -Value $s
    & $finish 'Succeeded'
}
catch {
    $msg = Get-PortalErrorDetail -ErrorRecord $_
    $keep = Read-PortalJson -Path $out
    if (-not $keep -or [string]$keep['configuredServer'] -ne $server -or $keep['supported'] -eq $false) { $keep = [ordered]@{ configuredServer = $server; supported = $true; collectedAt = $null } }
    $keep['error'] = $msg
    Write-PortalJson -Path $out -Value $keep
    & $finish 'Failed'
    Write-PortalLog -Level ERROR -Message "Veeam status failed: $msg"
    exit 1
}
finally { if ($connected) { Disconnect-MigVeeam } }
