#Requires -Version 7.2
<#
.SYNOPSIS
    Reads the Veeam Backup & Replication server of the migration settings (version, license, repositories, VMware
    proxies, managed vCenters / ESXi hosts, backup jobs) and writes a snapshot without secrets.
.DESCRIPTION
    Started by Admin > Migration > "Connect Veeam Backup & Replication" / "Re-discover" (Invoke-PortalMigrationVeeamDiscovery).
    Runs out-of-process with the portal service identity, like the connection tests. The password comes from the vault
    entry operations.migration.credentials.veeam (system scope) and is never written anywhere. Nothing is changed in
    Veeam. Windows only: the Veeam PowerShell module (Veeam.Backup.PowerShell) does not exist for other systems.
.PARAMETER OutFile
    Where the snapshot is written (a .json file under data/migration). Default: data/migration/veeam-discovery.json.
#>
[CmdletBinding()]
param([string] $OutFile, [ValidateRange(1, 5000)] [int] $MaxJobs = 300)

$ErrorActionPreference = 'Stop'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
Import-Module (Join-Path $root 'modules/Portal.Core.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'modules/Portal.Vault.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'modules/Portal.Migration.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking

$dir = [IO.Path]::GetFullPath((Get-PortalPath -Name Migration))
if (-not $OutFile) { $OutFile = Join-Path $dir 'veeam-discovery.json' }
$OutFile = [IO.Path]::GetFullPath($OutFile)
if (-not $OutFile.StartsWith($dir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or $OutFile -notmatch '\.json(\.new)?$') {
    throw "OutFile must be a .json file under $dir."
}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$set = Get-PortalMigrationSettings
$server = [string]$set.veeam.server

if (-not $IsWindows) {
    Write-PortalJson -Path $OutFile -Value ([ordered]@{
        ok = $false; supported = $false; discoveredAt = (Get-PortalTimestamp); server = $server; durationMs = $sw.ElapsedMilliseconds
        error = 'Veeam discovery needs the portal on Windows with the Veeam Backup & Replication console (the Veeam PowerShell module exists only for Windows).'
    })
    exit 0
}

$connected = $false
try {
    if (-not $server) { throw 'No Veeam Backup & Replication server is configured (Admin > Migration).' }
    Import-MigVeeam
    $cred = $null
    if (-not $set.veeam.useCurrentUser) {
        $id = [string]$set.credentials.veeam
        if (-not $id) { throw 'No vault entry is configured for the Veeam account (Admin > Migration).' }
        $cred = (Get-PortalVaultSecret -Id $id -Purpose system -Actor 'veeam-discovery').Credential
    }
    try { Disconnect-VBRServer -ErrorAction SilentlyContinue } catch { }
    Connect-MigVbr -Server $server -Port ([int]$set.veeam.port) -Credential $cred -AcceptTlsCertificate:([bool]$set.veeam.acceptTlsCertificate)
    $connected = $true
    $d = Get-MigVeeamDiscovery -MaxJobs $MaxJobs
    if (-not $d.server) { $d.server = $server }
    if (-not $d.port) { $d.port = [int]$set.veeam.port }
    $d['durationMs'] = $sw.ElapsedMilliseconds
    Write-PortalJson -Path $OutFile -Value $d
}
catch {
    Write-PortalJson -Path $OutFile -Value ([ordered]@{ ok = $false; supported = $true; discoveredAt = (Get-PortalTimestamp); server = $server; durationMs = $sw.ElapsedMilliseconds; error = (Get-PortalErrorDetail -ErrorRecord $_) })
    exit 1
}
finally {
    if ($connected) { Disconnect-MigVeeam }
}
