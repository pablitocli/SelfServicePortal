#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 12 - remove the break-glass account from the migrated VMs (after a successful validation).
.DESCRIPTION
    Only accounts the portal CREATED are removed: Windows checks the SID recorded at creation, Linux the portal tag in
    the comment field. An account that existed before (even if it was taken over) is left in place and reported.
    Windows: a still-armed "DHCP at next boot" task is cancelled first (a later reboot would otherwise switch the
    adapters to DHCP). The guest credential is tried first; when only the break-glass account itself can log in
    (domain not reachable), the account is removed by a one-time SYSTEM task one minute after the session ends.
    Linux: the user's processes are stopped, the account, its home and its sudoers drop-in are removed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'remove-local-admin' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$res = Get-MigFacts -Job $job -Step 'restore' -Required
$target = $Context.VIServer
$admin = Get-MigCredential -Job $job -Key localAdmin
$user = Get-MigLocalAdminName -Job $job
$adminLogin = [pscredential]::new($user, $admin.Password)
$credWin = Get-MigCredential -Job $job -Key guestWindows -Optional
$credLin = if (@($pre.vms | Where-Object { $_.family -eq 'linux' -and $_.guestAccess }).Count) { Get-MigCredential -Job $job -Key guestLinux } else { $null }
$base = Get-MigWindowsBase -Job $job

$rows = [System.Collections.Generic.List[object]]::new()
foreach ($v in @($pre.vms)) {
    $row = [ordered]@{ VMName = $v.name; OS = $v.family; Status = 'OK'; Action = ''; BootTask = ''; Detail = '' }
    try {
        if (-not $v.guestAccess) { $row.Status = 'WARN'; $row.Action = 'Skipped'; $row.Detail = 'no guest login (owner-managed)'; continue }
        $rv = @($res.vms) | Where-Object { $_.name -eq $v.name } | Select-Object -First 1
        $vm = @(Find-MigVm -Server $target -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $v.name) | Select-Object -First 1
        if (-not $vm) { throw "not found in $Site" }
        if ([string]$vm.PowerState -ne 'PoweredOn' -or (Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { throw 'the VM must be powered on with VMware Tools running' }
        if ($v.family -eq 'windows') {
            $p = [ordered]@{ user = $user; markerKey = $base.markerKey; bootTaskName = $base.bootTaskName; dataFolder = $base.dataFolder; dryRun = $DryRun; force = $false }
            $g = Invoke-MigGuest -Vm $vm -Server $target -Family windows -Credentials @($credWin, $adminLogin) -Description "remove break-glass account '$user'" `
                -Script (New-MigWindowsScript -Template 'win-localadmin-remove.ps1' -Payload $p)
            if (-not $g.Ok) { throw $g.Error }
            $row.Action = [string]$g.Data.action; $row.BootTask = [string]$g.Data.bootTask; $row.Detail = [string]$g.Data.detail
            if ($g.Data.status -ne 'OK') { $row.Status = 'FAIL' }
            elseif ($row.Action -eq 'SkippedNotOwned') { $row.Status = 'WARN' }
        }
        else {
            $vars = [ordered]@{ U = $user; MARK = [string]$set.localAdmin.linuxTag; FORCE = 'no'; DRYRUN = $(if ($DryRun) { 'yes' } else { 'no' }) }
            $g = Invoke-MigGuest -Vm $vm -Server $target -Family linux -Credentials @($credLin) -Description "remove break-glass user '$user'" -Script (New-MigLinuxScript -Template 'linux-user-remove.sh' -Vars $vars)
            if (-not $g.Ok) { throw $g.Error }
            $r = Get-MigLinuxValue $g.Data 'result'
            $row.Action = switch ($r) { 'removed' { 'Removed' } 'absent' { 'NotFound' } 'foreign' { 'SkippedNotOwned' } 'would-remove' { 'WouldRemove' } default { 'Failed' } }
            $row.Detail = Get-MigLinuxValue $g.Data 'detail'
            if ($row.Action -eq 'Failed') { $row.Status = 'FAIL' } elseif ($row.Action -eq 'SkippedNotOwned') { $row.Status = 'WARN'; $row.Detail = 'the account was not created by the portal - left in place' }
        }
    }
    catch { $row.Status = 'FAIL'; $row.Action = 'Failed'; $row.Detail = $_.Exception.Message }
    finally { $rows.Add($row); Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } elseif ($row.Status -eq 'WARN') { 'WARN' } else { 'OK' }) "$($v.name): $($row.Action) $($row.BootTask) $($row.Detail)" }
}
$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$files = Write-MigReport -Job $job -Title 'Migration break-glass removal' -FileName 'migration-remove-local-admin' -Summary ([ordered]@{ VMs = $rows.Count; Removed = @($rows | Where-Object { $_.Action -in 'Removed', 'RemovalScheduled' }).Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'OS', 'Status', 'Action', 'BootTask', 'Detail')))
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = "$(@($rows | Where-Object { $_.Action -in 'Removed', 'RemovalScheduled', 'NotFound' }).Count) of $($rows.Count) VM(s) clean" })
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Account = $user; Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Action) $($_.BootTask) $($_.Detail)".Trim() }); Report = $files[0].name }
