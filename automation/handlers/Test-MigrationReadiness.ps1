#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 6 - cut-over readiness, the go / no-go right before the final sync (READ-ONLY).
.DESCRIPTION
    One line per check (OK / WARN / FAIL), verdict READY / READY with warnings / NOT READY:
      Veeam      login; the wave's job exists and protects EVERY VM of the wave (FAIL); other VMs it also protects
                 (WARN: backed up too); not running / last result; restore points (none = the next run is a FULL;
                 older than restorePointMaxAgeHours = a big final incremental); backup proxy enabled; repository
                 free space (a first full with less than half of the provisioned size free is a FAIL).
      vCenter    every VM is still where the pre-flight found it (by id); powered on with VMware Tools (the final
                 sync shuts guests down through Tools); no VM with the same name appeared in the target site.
      Guest      the break-glass account is verified on every VM with a guest login (step 4); VMs armed for
                 "DHCP at next boot" are listed (do not reboot them before the final sync).
    The final sync only starts when this check is recent (operations.migration.readinessMaxAgeHours) and newer
    than any later change to the job, the accounts or the network mode. Checks already guaranteed by earlier steps
    (pre-flight disks / snapshots / OS, job creation details) are not repeated.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'readiness' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$bj = Get-MigFacts -Job $job -Step 'backup-job' -Required
$la = Get-MigFacts -Job $job -Step 'local-admin' -Required
$nm = Get-MigFacts -Job $job -Step 'network-mode'
$names = @($job.Wave.vms | ForEach-Object { [string]$_.name })

$lines = [System.Collections.Generic.List[object]]::new()
function Add-Line([string] $Status, [string] $Check, [string] $Detail) {
    $lines.Add([ordered]@{ Status = $Status; Check = $Check; Detail = $Detail })
    Write-MigLog -Level $(if ($Status -eq 'FAIL') { 'ERROR' } elseif ($Status -eq 'WARN') { 'WARN' } else { 'OK' }) "$Check - $Detail"
}

$sessions = $null
try {
    # ---------------- Veeam
    Connect-MigVeeam -Job $job
    Add-Line OK 'Veeam' "logged in to $($set.veeam.server)"
    $vj = Get-MigVeeamJob -Name ([string]$bj.jobName)
    if (-not $vj) { Add-Line FAIL 'Backup job' "the job '$($bj.jobName)' of this wave no longer exists in Veeam" }
    else {
        $members = Get-MigJobMembers -VbrJob $vj
        $waveShort = @($names | ForEach-Object { Get-MigShortName $_ })
        $missing = @($names | Where-Object { $members.Vms -notcontains (Get-MigShortName $_) })
        if ($missing.Count) { Add-Line FAIL 'Job covers the wave' "the job '$($vj.Name)' does NOT protect $($missing.Count) of $($names.Count) VM(s): $($missing -join ', ')" }
        else { Add-Line OK 'Job covers the wave' "the job '$($vj.Name)' protects all $($names.Count) VM(s)" }
        $others = @($members.Vms | Where-Object { $waveShort -notcontains $_ })
        if ($others.Count) { Add-Line WARN 'Other VMs in the job' "$($others.Count) VM(s) outside the wave are backed up by the final sync too: $((@($others) | Select-Object -First 15) -join ', ')" }
        $live = Get-MigVeeamJob -Name ([string]$vj.Name)
        $last = ''
        try { $last = [string]$live.GetLastResult() } catch { $last = '' }
        if ($live.IsRunning) { Add-Line WARN 'Job state' 'the job is running right now (the final sync waits for it)' }
        elseif ($last -eq 'Failed') { Add-Line WARN 'Job state' 'its last run Failed - check it in Veeam before the cut-over' }
        else { Add-Line OK 'Job state' "idle, last result: $(if ($last -and $last -ne 'None') { $last } else { 'never run' })" }

        $rps = @(Get-MigLatestRestorePoints -VbrJob $vj)
        $withRp = @($rps | Where-Object { $waveShort -contains (Get-MigShortName $_.Name) })
        $firstFull = ($withRp.Count -eq 0)
        if ($firstFull) { Add-Line WARN 'Restore points' 'no restore point yet: the final sync will be a FULL backup (long outage)' }
        else {
            $oldest = ($withRp | ForEach-Object { Get-MigRestorePointUtc $_ } | Sort-Object | Select-Object -First 1)
            $age = ((Get-Date).ToUniversalTime() - $oldest).TotalHours
            $missingRp = @($names | Where-Object { @($withRp | ForEach-Object { Get-MigShortName $_.Name }) -notcontains (Get-MigShortName $_) })
            if ($missingRp.Count) { Add-Line WARN 'Restore points' "no restore point yet for $($missingRp -join ', '): their final sync is a full" }
            elseif ($age -gt [double]$set.restorePointMaxAgeHours) { Add-Line WARN 'Restore points' ("oldest newest-point is {0:N0} h old (limit {1} h): the final incremental will be large" -f $age, $set.restorePointMaxAgeHours) }
            else { Add-Line OK 'Restore points' ("every VM has a restore point; the oldest newest-point is {0:N0} h old" -f $age) }
        }

        try {
            $allPx = @(Get-VBRViProxy -ErrorAction Stop)
            $jobPx = @(Get-VBRJobProxy -Job $live -ErrorAction SilentlyContinue)
            $usable = if ($jobPx.Count) { $jobPx } else { $allPx }
            $who = if ($jobPx.Count) { "job proxy: $(@($jobPx.Name) -join ', ')" } else { "automatic selection among $($allPx.Count) proxy(ies)" }
            $off = @($usable | Where-Object { $_.PSObject.Properties['IsDisabled'] -and $_.IsDisabled })
            if (-not $allPx.Count) { Add-Line FAIL 'Backup proxy' 'no VMware backup proxy is registered in Veeam' }
            elseif ($off.Count -ge $usable.Count) { Add-Line FAIL 'Backup proxy' "$who - disabled in Veeam" }
            elseif ($off.Count) { Add-Line WARN 'Backup proxy' "$who - disabled: $(@($off.Name) -join ', ')" }
            else { Add-Line OK 'Backup proxy' $who }
        }
        catch { Add-Line WARN 'Backup proxy' "not checked: $($_.Exception.Message)" }

        $needGB = [math]::Round((@($pre.vms | Where-Object { $names -contains $_.name } | Measure-Object -Property provisionedGB -Sum).Sum))
        try {
            $repo = $live.GetTargetRepository()
            $free = $null; $total = $null
            try { $st = [Veeam.Backup.Core.CBackupRepository]::GetRepositoryStats($repo.Id); $free = [double]$st.FreeSpace; $total = [double]$st.TotalSpace } catch { }
            if ($null -eq $free) { $cont = $repo.GetContainer(); $free = [double]$cont.CachedFreeSpace.InBytes; $total = [double]$cont.CachedTotalSpace.InBytes }
            $freeGB = [math]::Round($free / 1GB); $pct = if ($total) { [math]::Round(100 * $free / $total) } else { 0 }
            if ($firstFull) {
                if ($freeGB -lt $needGB / 2) { Add-Line FAIL 'Repository space' "$($repo.Name): $freeGB GB free for a first full of $needGB GB provisioned - not enough even with compression" }
                elseif ($freeGB -lt $needGB) { Add-Line WARN 'Repository space' "$($repo.Name): $freeGB GB free for a first full of $needGB GB provisioned - tight" }
                else { Add-Line OK 'Repository space' "$($repo.Name): $freeGB GB free ($pct %)" }
            }
            elseif ($pct -lt 10) { Add-Line WARN 'Repository space' "$($repo.Name): only $pct % free ($freeGB GB)" }
            else { Add-Line OK 'Repository space' "$($repo.Name): $freeGB GB free ($pct %)" }
        }
        catch { Add-Line WARN 'Repository space' "not checked: $($_.Exception.Message)" }
    }

    # ---------------- vCenter
    $sites = @($pre.vms | ForEach-Object { $_.site } | Where-Object { $_ } | Select-Object -Unique)
    $sessions = Connect-MigSites -Job $job -Codes $sites
    $gone = @(); $off = @(); $noTools = @(); $clash = @()
    foreach ($v in @($pre.vms)) {
        if (-not $sessions.Contains($v.site)) { $gone += "$($v.name) (site $($v.site) did not answer)"; continue }
        $vm = @(Find-MigVm -Server $sessions[$v.site] -Id $v.id) | Select-Object -First 1
        if (-not $vm) { $gone += "$($v.name) (not found by id in $($v.site))"; continue }
        if ([string]$vm.Name -ne $v.name) { $gone += "$($v.name) (now named '$($vm.Name)')"; continue }
        if ([string]$vm.PowerState -ne 'PoweredOn') { $off += "$($v.name) ($($vm.PowerState))" }
        elseif ((Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { $noTools += $v.name }
        if (@(Find-MigVm -Server $Context.VIServer -Name $v.name).Count) { $clash += $v.name }
    }
    if ($gone.Count) { Add-Line FAIL 'Source VMs' "not where the pre-flight found them: $($gone -join ', ')" } else { Add-Line OK 'Source VMs' "all $(@($pre.vms).Count) VM(s) found by id" }
    if ($off.Count) { Add-Line WARN 'Power state' "already off: $($off -join ', ') (their restore point must come from the final sync run)" }
    if ($noTools.Count) { Add-Line WARN 'VMware Tools' "not running in $($noTools -join ', '): no clean guest shutdown (the final sync needs the hard power-off policy)" }
    if ($clash.Count) { Add-Line FAIL 'Target site' "a VM with the same name now exists in $Site`: $($clash -join ', ')" } else { Add-Line OK 'Target site' "no name clash in $Site" }

    # ---------------- Guest
    $needAdmin = @($pre.vms | Where-Object { $_.guestAccess })
    $notReady = @($needAdmin | Where-Object { $n = $_.name; $l = @($la.vms) | Where-Object { $_.name -eq $n } | Select-Object -First 1; -not $l -or $l.status -eq 'FAIL' })
    if ($notReady.Count) { Add-Line FAIL 'Break-glass account' "not ready on: $(@($notReady.name) -join ', ') (step 4)" }
    else { Add-Line OK 'Break-glass account' "ready on $($needAdmin.Count) VM(s) with a guest login" }
    $noLogin = @($pre.vms | Where-Object { -not $_.guestAccess })
    if ($noLogin.Count) { Add-Line WARN 'No guest login' "$(@($noLogin.name) -join ', '): owner-managed (crash-consistent copy, IP changed by the owner)" }
    if ($nm) {
        $armed = @($nm.vms | Where-Object { $_.mode -eq 'DhcpAtNextBoot' -and $_.status -ne 'FAIL' })
        if ($armed.Count) { Add-Line WARN 'DHCP at next boot' "armed on $(@($armed.name) -join ', '): any reboot before the final sync switches them to DHCP now" }
    }
}
finally {
    Disconnect-MigVeeam
    Disconnect-MigSites -Sessions $sessions -Job $job
}

$verdict = Get-MigOverall -Statuses @($lines | ForEach-Object { $_.Status })
$label = switch ($verdict) { 'FAIL' { 'NOT READY' } 'WARN' { 'READY with warnings' } default { 'READY' } }
$files = Write-MigReport -Job $job -Title "Cut-over readiness: $label" -FileName 'migration-readiness' -Summary ([ordered]@{ Verdict = $label; FAIL = @($lines | Where-Object Status -eq 'FAIL').Count; WARN = @($lines | Where-Object Status -eq 'WARN').Count }) -Sections @(
    (New-PortalReportSection -Title 'Checks' -Rows $lines -Columns @('Status', 'Check', 'Detail'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $label; checkedAt = (Get-PortalTimestamp); jobName = [string]$bj.jobName })
Write-MigLog -Level $(if ($verdict -eq 'FAIL') { 'ERROR' } else { 'OK' }) "Verdict: $label"
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Readiness = $label; Job = [string]$bj.jobName
                   Checks = @($lines | ForEach-Object { "$($_.Status) $($_.Check): $($_.Detail)" }); Report = $files[0].name }
