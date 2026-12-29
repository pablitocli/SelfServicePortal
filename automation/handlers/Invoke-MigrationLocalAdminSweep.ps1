#Requires -Version 7.2
<#
.SYNOPSIS
    Migration tool - find (and optionally remove) migration break-glass accounts left on Windows VMs of a site,
    independent of any wave.
.DESCRIPTION
    Scope: the powered-on Windows VMs (VMware Tools running) of a site, optionally of one cluster. Each VM is read
    through VMware Tools (guest credential of the vault): does the account exist, is it enabled, did the PORTAL create
    it (SID recorded at creation), is the VM a domain controller or outside a domain.
    Remove: deletes ONLY accounts the portal created, on domain members that are not domain controllers - a
    workgroup server may have no other way in, an account that existed before belongs to someone else. A still-armed
    "DHCP at next boot" task is cancelled together with the account. Unreachable VMs are listed, never hidden.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Site,
    [string] $Cluster,
    [ValidateSet('Scan', 'RemoveOwned')] [string] $Action = 'Scan',
    [int] $MaxVms = 300,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
if (-not (Get-Command Get-PortalMigrationSettings -ErrorAction SilentlyContinue)) { Import-Module (Join-Path $Context.PortalRoot 'modules/Portal.Migration.psm1') -Force -Global -DisableNameChecking }
$job = [pscustomobject]@{ Wave = $null; Settings = (Get-PortalMigrationSettings); Step = 'tool-local-admin-sweep'; DryRun = $false; Context = $Context; RequestId = [string]$Context.RequestId; Secrets = [System.Collections.Generic.List[string]]::new() }
$vi = $Context.VIServer
$cred = Get-MigCredential -Job $job -Key guestWindows
$base = Get-MigWindowsBase -Job $job
$user = $base.localAdmin

$vms = if ($Cluster) {
    $cl = @(Get-Cluster -Server $vi -ErrorAction Stop | Where-Object { [string]$_.Name -ceq $Cluster })
    if ($cl.Count -ne 1) { throw "Cluster '$Cluster' was not found in $Site." }
    @(Get-VM -Location $cl[0] -Server $vi)
} else { @(Get-VM -Server $vi) }
$vms = @($vms | Where-Object { [string]$_.PowerState -eq 'PoweredOn' -and (Get-MigGuestFamily -Vm $_).family -eq 'windows' } | Sort-Object Name)
Write-MigLog -Level STEP "$($vms.Count) powered-on Windows VM(s) in scope ($Site$(if ($Cluster) { " / $Cluster" }))"
if ($vms.Count -gt $MaxVms) { throw "$($vms.Count) VMs are in scope (limit $MaxVms): narrow it to a cluster." }

$rows = [System.Collections.Generic.List[object]]::new()
foreach ($vm in $vms) {
    $row = [ordered]@{ VMName = [string]$vm.Name; Status = 'OK'; Result = ''; Enabled = ''; Owned = ''; Domain = ''; Removal = ''; Detail = '' }
    try {
        if ((Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { $row.Status = 'WARN'; $row.Result = 'Unreachable'; $row.Detail = 'VMware Tools not running'; continue }
        $g = Invoke-MigGuest -Vm $vm -Server $vi -Family windows -Credentials @($cred) -Description 'break-glass account scan (read-only)' -TimeoutSeconds 180 -Script (New-MigWindowsScript -Template 'win-inventory.ps1' -Payload $base)
        if (-not $g.Ok) { $row.Status = 'WARN'; $row.Result = 'Unreachable'; $row.Detail = $g.Error; continue }
        $d = $g.Data
        $row.Domain = $(if ($d.partOfDomain) { [string]$d.domain } else { 'WORKGROUP' })
        if ([int]$d.domainRole -ge 4) { $row.Result = 'DomainController'; continue }
        if ([string]$d.localAdmin -ne 'Present') { $row.Result = 'NotFound'; continue }
        $row.Result = 'HasAccount'; $row.Enabled = [bool]$d.localAdminEnabled; $row.Owned = [bool]$d.localAdminOwned
        if ($Action -ne 'RemoveOwned') { continue }
        if (-not $d.localAdminOwned) { $row.Removal = 'skipped: not created by the portal'; continue }
        if (-not $d.partOfDomain) { $row.Removal = 'skipped: not domain-joined (it may be the only way in)'; $row.Status = 'WARN'; continue }
        $r = Invoke-MigGuest -Vm $vm -Server $vi -Family windows -Credentials @($cred) -Description "remove break-glass account '$user'" `
            -Script (New-MigWindowsScript -Template 'win-localadmin-remove.ps1' -Payload ([ordered]@{ user = $user; markerKey = $base.markerKey; bootTaskName = $base.bootTaskName; dataFolder = $base.dataFolder; dryRun = $false; force = $false }))
        if (-not $r.Ok) { throw $r.Error }
        $row.Removal = "$($r.Data.action)$(if ($r.Data.bootTask -ne 'NotFound') { "; boot task $($r.Data.bootTask)" })"
        if ($r.Data.status -ne 'OK') { $row.Status = 'FAIL'; $row.Detail = [string]$r.Data.detail }
    }
    catch { $row.Status = 'FAIL'; $row.Detail = $_.Exception.Message }
    finally { $rows.Add($row) }
}
$found = @($rows | Where-Object Result -eq 'HasAccount')
$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$files = New-PortalReport -Title "Break-glass account sweep - $Site" -Subtitle "Account '$user', action $Action" -Context $Context -FileName 'migration-local-admin-sweep' -Summary ([ordered]@{ VMs = $rows.Count; 'With the account' = $found.Count; 'Created by the portal' = @($found | Where-Object Owned).Count; Unreachable = @($rows | Where-Object Result -eq 'Unreachable').Count }) -Sections @(
    (New-PortalReportSection -Title 'VMs' -Rows $rows -Columns @('VMName', 'Status', 'Result', 'Enabled', 'Owned', 'Domain', 'Removal', 'Detail')))
return [ordered]@{ Verdict = $verdict; Action = $Action; Account = $user; Scanned = $rows.Count; WithAccount = $found.Count
                   Unreachable = @($rows | Where-Object Result -eq 'Unreachable' | ForEach-Object { "$($_.VMName): $($_.Detail)" })
                   Details = @($found | ForEach-Object { "$($_.VMName): enabled $($_.Enabled), created by the portal $($_.Owned), $($_.Domain) $($_.Removal)".Trim() }); Report = $files[0].name }
