#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 11 (optional) - file the migrated VMs in their VM folder of the target site (inventory only).
.DESCRIPTION
    Destination: one folder for every VM ("Datacenter/Folder/Sub" from the inventory) and/or per-VM lines
    "VM=Datacenter/Folder/Sub". A VM only moves to a folder of its own datacenter; the vCLS system folder is never a
    destination. Move-VM is used, or the vSphere API (MoveIntoFolder_Task) when PowerCLI fails with _connectionId.
    Every move is verified by reading the VM (by id) again.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [string] $Folder,
    [string] $PerVmFolders,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'move-folder' -Context $Context -DryRun $DryRun
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$res = Get-MigFacts -Job $job -Step 'restore' -Required
$vi = $Context.VIServer

$per = [ordered]@{}
foreach ($line in @("$PerVmFolders" -split "\r?\n")) {
    $l = ($line -replace '#.*$', '').Trim(); if (-not $l) { continue }
    if ($l -notmatch '^([^=]+?)\s*=\s*(.+)$') { throw "'$l': expected VM=Datacenter/Folder/Sub" }
    $v = @($pre.vms) | Where-Object { $_.name -ieq $Matches[1].Trim() } | Select-Object -First 1
    if (-not $v) { throw "'$($Matches[1].Trim())' is not a VM of this wave." }
    $per[$v.name] = $Matches[2].Trim().Trim('/')
}
if (-not $Folder -and -not $per.Count) { throw 'Choose a folder (or list per-VM folders).' }

$folderCache = @{}
function Resolve-Folder([string] $Path) {
    if ($folderCache.ContainsKey($Path)) { return $folderCache[$Path] }
    $parts = @($Path -split '/' | Where-Object { $_ })
    if ($parts.Count -lt 2) { throw "Choose a VM folder, not the datacenter root ('$Path')." }
    if ($parts[1] -ieq 'vCLS') { throw 'The vCLS system folder cannot be a destination.' }
    $dc = Get-Datacenter -Name $parts[0] -Server $vi -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -eq $parts[0] } | Select-Object -First 1
    if (-not $dc) { throw "Datacenter '$($parts[0])' was not found in $Site." }
    $f = Get-Folder -Name 'vm' -Location $dc -Type VM -NoRecursion -Server $vi
    foreach ($p in ($parts | Select-Object -Skip 1)) {
        $f = @(Get-Folder -Name ([System.Management.Automation.WildcardPattern]::Escape($p)) -Location $f -Type VM -NoRecursion -Server $vi -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -eq $p }) | Select-Object -First 1
        if (-not $f) { throw "Folder '$Path' was not found (missing '$p'); refresh the inventory." }
    }
    $folderCache[$Path] = [pscustomobject]@{ Folder = $f; Datacenter = [string]$dc.Name; Path = $Path }
    return $folderCache[$Path]
}

$rows = [System.Collections.Generic.List[object]]::new()
foreach ($v in @($pre.vms)) {
    $path = if ($per.Contains($v.name)) { $per[$v.name] } else { $Folder }
    $row = [ordered]@{ VMName = $v.name; From = ''; To = $path; Status = 'OK'; Action = ''; Detail = '' }
    try {
        if (-not $path) { $row.Action = 'Unchanged'; $row.Detail = 'no folder chosen'; continue }
        $rv = @($res.vms) | Where-Object { $_.name -eq $v.name } | Select-Object -First 1
        $vm = @(Find-MigVm -Server $vi -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $v.name)
        if ($vm.Count -ne 1) { throw $(if ($vm.Count) { "more than one VM named '$($v.name)'" } else { "not found in $Site" }) }
        $vm = $vm[0]
        $dest = Resolve-Folder $path
        $vmDc = Get-Datacenter -VM $vm -Server $vi -ErrorAction SilentlyContinue | Select-Object -First 1
        $row.From = "$($vmDc.Name)/$($vm.Folder.Name)"
        if ($vmDc -and [string]$vmDc.Name -ne $dest.Datacenter) { throw "the VM is in datacenter $($vmDc.Name); '$path' is in $($dest.Datacenter)" }
        if ([string]$vm.FolderId -eq [string]$dest.Folder.Id) { $row.Action = 'AlreadyThere'; continue }
        if ($DryRun) { $row.Action = 'WouldMove'; continue }
        $how = Move-MigVmToFolder -Server $vi -Vm $vm -Folder $dest.Folder
        $after = Get-VM -Id $vm.Id -Server $vi
        if ([string]$after.FolderId -ne [string]$dest.Folder.Id) { throw 'the VM is not in the destination folder after the move' }
        $row.Action = 'Moved'; $row.Detail = "via $how"
    }
    catch { $row.Status = 'FAIL'; $row.Action = 'Failed'; $row.Detail = $_.Exception.Message }
    finally { $rows.Add($row); Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } else { 'OK' }) "$($v.name): $($row.Action) $($row.From) -> $($row.To) $($row.Detail)" }
}
$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$files = Write-MigReport -Job $job -Title 'Migration VM folders' -FileName 'migration-move-folder' -Summary ([ordered]@{ VMs = $rows.Count; Moved = @($rows | Where-Object Action -eq 'Moved').Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'From', 'To', 'Status', 'Action', 'Detail')))
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = "$(@($rows | Where-Object Action -eq 'Moved').Count) moved, $(@($rows | Where-Object Action -eq 'AlreadyThere').Count) already there, $(@($rows | Where-Object Status -eq 'FAIL').Count) failed" })
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Action) $($_.From) -> $($_.To) $($_.Detail)".Trim() }); Report = $files[0].name }
