#Requires -Version 7.2
<#
.SYNOPSIS
    Migration recovery - roll the cut-over back: the wave's VMs run on the source side again. NOTHING is deleted
    (not the restored copies, not the restore points).
.DESCRIPTION
    Order (the copy in the target site must be OFF before its source comes on, or both would be up with the same name
    and address):
      1. shut every restored copy down (guest shutdown through VMware Tools; a hard power-off only when allowed -
         a copy still on blocks its source);
      2. rename the source back from the renamePrefix name (the collision check is repeated right before; a failed
         rename blocks the power-on);
      3. power the source on (unless not wanted) and verify it;
      4. re-enable the wave's Veeam job (and its schedule - Veeam 13 needs both) when wanted.
    What was written inside the restored copies after the cut-over is NOT copied back. The source VMs are found by
    the id the pre-flight recorded (renaming does not change it).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [bool] $AllowHardPowerOff,
    [int] $ShutdownTimeoutMinutes = 10,
    [bool] $PowerOnSource = $true,
    [bool] $ReEnableJob = $true,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'rollback' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$bj = Get-MigFacts -Job $job -Step 'backup-job'
$res = Get-MigFacts -Job $job -Step 'restore'
$target = $Context.VIServer
if ($ShutdownTimeoutMinutes -lt 1 -or $ShutdownTimeoutMinutes -gt 120) { throw 'Shutdown timeout must be 1-120 minutes.' }
$prefix = [string]$set.renamePrefix

$sessions = $null
$items = [System.Collections.Generic.List[object]]::new()
$jobResult = ''
try {
    $sessions = Connect-MigSites -Job $job -Codes @($pre.vms | ForEach-Object { $_.site } | Select-Object -Unique)
    foreach ($v in @($pre.vms)) {
        $it = [pscustomobject]@{ Name = $v.name; Site = $v.site; Copy = $null; Src = $null; Orig = $v.name; NeedRename = $false; Blocked = ''; CopyResult = ''; RenameResult = ''; PowerResult = ''; Status = '' }
        $items.Add($it)
        $rv = if ($res) { @($res.vms) | Where-Object { $_.name -eq $v.name } | Select-Object -First 1 } else { $null }
        $copy = @(Find-MigVm -Server $target -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $v.name)
        if ($copy.Count -gt 1) { $it.Blocked = "more than one VM named '$($v.name)' in $Site"; continue }
        $it.Copy = $copy | Select-Object -First 1
        if (-not $sessions.Contains($v.site)) { $it.Blocked = "source site $($v.site) did not answer"; continue }
        $src = @(Find-MigVm -Server $sessions[$v.site] -Id $v.id) | Select-Object -First 1
        if (-not $src) { $it.Blocked = "the source VM (id $($v.id)) was not found in $($v.site)"; continue }
        $it.Src = $src
        if ([string]$src.Name -like "$prefix*") {
            $it.NeedRename = $true
            if (@(Find-MigVm -Server $sessions[$v.site] -Name $v.name | Where-Object { $_.Id -ne $src.Id }).Count) { $it.Blocked = "another VM named '$($v.name)' already exists in $($v.site) - cannot rename back" }
        }
        elseif ([string]$src.Name -ne $v.name) { $it.Blocked = "the source is now named '$($src.Name)' (expected '$($v.name)' or '$prefix$($v.name)')" }
    }
    foreach ($it in $items) {
        $copyState = if ($it.Copy) { "copy $($it.Copy.PowerState)" } else { 'no copy in the target' }
        Write-MigLog "Plan: $($it.Name): $copyState; $(if ($it.NeedRename) { "rename $($it.Src.Name) -> $($it.Orig); " })$(if ($PowerOnSource) { 'power the source on' } else { 'leave the source off' })$(if ($it.Blocked) { " - BLOCKED: $($it.Blocked)" })"
    }
    $onCopies = @($items | Where-Object { $_.Copy -and [string]$_.Copy.PowerState -eq 'PoweredOn' })
    if ($onCopies.Count) { Write-MigLog -Level WARN "$($onCopies.Count) restored copy(ies) are ON: what was written in them since the cut-over is NOT copied back." }

    if ($DryRun) { foreach ($it in $items) { $it.Status = $(if ($it.Blocked) { 'FAIL' } else { 'OK' }); $it.CopyResult = $(if ($it.Copy) { "would shut down ($($it.Copy.PowerState))" } else { 'none' }) } }
    else {
        # ---- 1. copies off
        $waiting = [System.Collections.Generic.List[object]]::new()
        foreach ($it in $items | Where-Object { -not $_.Blocked }) {
            if (-not $it.Copy) { $it.CopyResult = 'no copy'; continue }
            $cur = Get-VM -Id $it.Copy.Id -Server $target
            if ([string]$cur.PowerState -ne 'PoweredOn') { $it.CopyResult = "already $($cur.PowerState)"; continue }
            if ((Get-MigToolsStatus $cur) -eq 'guestToolsRunning') {
                try { $null = Stop-VMGuest -VM $cur -Server $target -Confirm:$false; $waiting.Add($it) }
                catch { $it.Blocked = "the copy could not be shut down: $($_.Exception.Message)" }
            }
            elseif ($AllowHardPowerOff) {
                $null = Stop-VM -VM $cur -Server $target -Confirm:$false
                if (Wait-MigPowerOff -Server $target -Id $cur.Id -TimeoutSeconds 120 -PollSeconds 5) { $it.CopyResult = 'powered off (hard, no VMware Tools)' } else { $it.Blocked = 'the copy is still ON after a hard power-off' }
            }
            else { $it.Blocked = 'the copy is ON without VMware Tools and a hard power-off is not allowed - its source stays off' }
        }
        $deadline = (Get-Date).AddMinutes($ShutdownTimeoutMinutes)
        while ($waiting.Count -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 10
            foreach ($it in @($waiting)) { $cur = Get-VM -Id $it.Copy.Id -Server $target -ErrorAction SilentlyContinue; if (-not $cur -or [string]$cur.PowerState -ne 'PoweredOn') { $it.CopyResult = 'shut down'; [void]$waiting.Remove($it) } }
        }
        foreach ($it in @($waiting)) {
            if ($AllowHardPowerOff) {
                $null = Stop-VM -VM (Get-VM -Id $it.Copy.Id -Server $target) -Server $target -Confirm:$false
                if (Wait-MigPowerOff -Server $target -Id $it.Copy.Id -TimeoutSeconds 120 -PollSeconds 5) { $it.CopyResult = 'powered off (hard, after the timeout)' } else { $it.Blocked = 'the copy is still ON after a hard power-off' }
            }
            else { $it.CopyResult = 'still ON after the timeout'; $it.Blocked = 'the copy is still ON - its source stays off to avoid a duplicate' }
        }
        # ---- 2 + 3. source side
        foreach ($it in $items) {
            if ($it.Blocked) { $it.RenameResult = 'not done (blocked)'; $it.PowerResult = 'not done (blocked)'; continue }
            $srv = $sessions[$it.Site]
            if ($it.NeedRename) {
                if (@(Find-MigVm -Server $srv -Name $it.Orig | Where-Object { $_.Id -ne $it.Src.Id }).Count) { $it.Blocked = "another VM named '$($it.Orig)' appeared in $($it.Site)"; $it.RenameResult = 'not renamed'; $it.PowerResult = 'not done (rename failed)'; continue }
                try { $null = Set-VM -VM (Get-VM -Id $it.Src.Id -Server $srv) -Name $it.Orig -Server $srv -Confirm:$false -ErrorAction Stop; $it.RenameResult = "renamed to $($it.Orig)" }
                catch { $it.Blocked = "rename failed: $($_.Exception.Message)"; $it.RenameResult = 'rename failed'; $it.PowerResult = 'not done (rename failed)'; continue }
            }
            else { $it.RenameResult = 'not needed' }
            $cur = Get-VM -Id $it.Src.Id -Server $srv -ErrorAction SilentlyContinue
            if (-not $cur) { $it.Blocked = 'the source VM is not found any more'; $it.PowerResult = 'not done'; continue }
            if (-not $PowerOnSource) { $it.PowerResult = 'not requested' }
            elseif ([string]$cur.PowerState -eq 'PoweredOn') { $it.PowerResult = 'already ON' }
            else {
                try { $null = Start-VM -VM $cur -Server $srv -Confirm:$false -ErrorAction Stop; $it.PowerResult = 'powered ON' }
                catch { $it.Blocked = "power on failed: $($_.Exception.Message)"; $it.PowerResult = 'power on failed' }
            }
        }
        foreach ($it in $items) { $it.Status = $(if ($it.Blocked) { 'FAIL' } else { 'OK' }) }

        # ---- 4. Veeam job
        if ($ReEnableJob -and $bj -and $bj.jobName) {
            try {
                Connect-MigVeeam -Job $job
                $vj = Get-MigVeeamJob -Name ([string]$bj.jobName)
                if (-not $vj) { $jobResult = "job '$($bj.jobName)' not found" }
                else {
                    $null = Enable-VBRJob -Job $vj -ErrorAction Stop
                    $chk = Get-MigVeeamJob -Name ([string]$bj.jobName)
                    if ($chk.IsScheduleEnabled -eq $false -and (Get-Command Enable-VBRJobSchedule -ErrorAction SilentlyContinue)) { $null = Enable-VBRJobSchedule -Job $chk -ErrorAction Stop; $chk = Get-MigVeeamJob -Name ([string]$bj.jobName) }
                    $jobResult = $(if ($chk.IsScheduleEnabled -ne $false) { 're-enabled' } else { 'enabled, but its schedule is still OFF - enable it in the Veeam console' })
                }
            }
            catch { $jobResult = "not re-enabled: $($_.Exception.Message)" }
            finally { Disconnect-MigVeeam }
        }
        else { $jobResult = 'left as it is' }
        Write-MigLog "Veeam job: $jobResult"
    }
}
finally { Disconnect-MigSites -Sessions $sessions -Job $job }

$rows = @($items | ForEach-Object { [ordered]@{ VMName = $_.Name; Status = $(if ($_.Status) { $_.Status } elseif ($_.Blocked) { 'FAIL' } else { 'OK' }); Copy = $_.CopyResult; Rename = $_.RenameResult; Source = $_.PowerResult; Blocked = $_.Blocked } })
$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
if ($verdict -eq 'OK' -and $jobResult -and $jobResult -notin 're-enabled', 'left as it is') { $verdict = 'WARN' }
$summary = if ($DryRun) { "$(@($rows | Where-Object Status -eq 'OK').Count) of $($rows.Count) VM(s) can be rolled back" } else { "$(@($rows | Where-Object Status -eq 'OK').Count) of $($rows.Count) VM(s) back on the source side; Veeam job $jobResult" }
$files = Write-MigReport -Job $job -Title 'Migration roll-back' -FileName 'migration-rollback' -Summary ([ordered]@{ VMs = $rows.Count; 'Rolled back' = @($rows | Where-Object Status -eq 'OK').Count; Blocked = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'Status', 'Copy', 'Rename', 'Source', 'Blocked')))
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summary; jobResult = $jobResult; dryRun = $DryRun })
if (-not $DryRun -and $verdict -ne 'FAIL') { Write-MigLog -Level OK 'Rolled back. Run a new wave (pre-flight first) before trying again.' }
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Summary = $summary; Job = $jobResult
                   Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] copy: $($_.Copy); $($_.Rename); source: $($_.Source) $($_.Blocked)".Trim() }); Report = $files[0].name }
