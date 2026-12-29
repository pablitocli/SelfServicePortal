#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 7 - final sync (PRODUCTION OUTAGE): shut the source VMs down, run the wave's backup job once more,
    and prove that every VM's newest restore point was taken after it went off.
.DESCRIPTION
    Before anything is shut down (the run stops with nothing changed when one fails):
      * the job of the wave exists and protects every VM of the wave;
      * every VM is found by id where the pre-flight found it (a VM that cannot be found would stay on while its
        copy is restored - never accepted); a suspended VM is refused;
      * the job is not running (waits for a running job, up to the job timeout).
    Then:
      * guest shutdown through VMware Tools of every powered-on VM; VMs without running Tools and VMs still on at the
        shutdown timeout follow the chosen policy: Abort (default: the job is NOT started) or HardPowerOff (verified);
      * the job runs as a regular run (incremental on an existing chain), its session is identified by start time and
        followed by id until it ends;
      * each VM's newest restore point must be newer than its shutdown (VMs that were already off: newer than the job
        start) - otherwise the step FAILS: the restore would bring back a copy older than the outage.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [int] $ShutdownTimeoutMinutes = 15,
    [ValidateSet('Abort', 'HardPowerOff')] [string] $OnShutdownTimeout = 'Abort',
    [int] $JobTimeoutMinutes = 240,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'final-sync' -Context $Context -DryRun $DryRun
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$bj = Get-MigFacts -Job $job -Step 'backup-job' -Required
$names = @($job.Wave.vms | ForEach-Object { [string]$_.name })
if ($ShutdownTimeoutMinutes -lt 1 -or $ShutdownTimeoutMinutes -gt 240) { throw 'Shutdown timeout must be 1-240 minutes.' }
if ($JobTimeoutMinutes -lt 10 -or $JobTimeoutMinutes -gt 1440) { throw 'Job timeout must be 10-1440 minutes.' }

$sessions = $null
$vmRows = [ordered]@{}
$sessionId = ''; $sessionResult = ''; $startedUtc = $null
try {
    Connect-MigVeeam -Job $job
    $vj = Get-MigVeeamJob -Name ([string]$bj.jobName)
    if (-not $vj) { throw "The backup job '$($bj.jobName)' of this wave does not exist in Veeam any more." }
    $members = Get-MigJobMembers -VbrJob $vj
    $missing = @($names | Where-Object { $members.Vms -notcontains (Get-MigShortName $_) })
    if ($missing.Count) { throw "The job '$($vj.Name)' does not protect: $($missing -join ', '). Nothing was shut down." }

    $sessions = Connect-MigSites -Job $job -Codes @($pre.vms | ForEach-Object { $_.site } | Select-Object -Unique) -AllRequired
    $targets = foreach ($v in @($pre.vms)) {
        $vm = @(Find-MigVm -Server $sessions[$v.site] -Id $v.id) | Select-Object -First 1
        if (-not $vm -or [string]$vm.Name -ne $v.name) { throw "$($v.name) is not where the pre-flight found it (site $($v.site), id $($v.id)). Nothing was shut down." }
        if ([string]$vm.PowerState -eq 'Suspended') { throw "$($v.name) is suspended: resume it (or power it off) first. Nothing was shut down." }
        [pscustomobject]@{ Name = $v.name; Site = $v.site; Server = $sessions[$v.site]; Vm = $vm; Tools = (Get-MigToolsStatus $vm); WasOn = ([string]$vm.PowerState -eq 'PoweredOn') }
        $vmRows[$v.name] = [ordered]@{ VMName = $v.name; Before = [string]$vm.PowerState; Shutdown = ''; ShutdownUtc = ''; RestorePointUtc = ''; Type = ''; AfterShutdown = ''; Status = '' }
    }
    $targets = @($targets)

    $live = Get-MigVeeamJob -Name ([string]$vj.Name)
    if ($live.IsRunning) {
        Write-MigLog -Level WARN "The job '$($vj.Name)' is running - waiting for it before anything is shut down (up to $JobTimeoutMinutes min)."
        $deadline = (Get-Date).AddMinutes($JobTimeoutMinutes)
        while ($live.IsRunning) {
            if ((Get-Date) -ge $deadline) { throw "The job '$($vj.Name)' is still running after $JobTimeoutMinutes min. Nothing was shut down." }
            Start-Sleep -Seconds 20
            $live = Invoke-MigVeeamCall -Job $job -What 'waiting for the running job' -Script { Get-MigVeeamJob -Name ([string]$vj.Name) }
        }
    }

    $toStop = @($targets | Where-Object WasOn)
    $noTools = @($toStop | Where-Object { $_.Tools -ne 'guestToolsRunning' })
    Write-MigLog -Level STEP "Plan: shut down $($toStop.Count) VM(s) ($(@($toStop.Name) -join ', ')); already off: $(@($targets | Where-Object { -not $_.WasOn }).Name -join ', '); then run '$($vj.Name)'."
    if ($noTools.Count) { Write-MigLog -Level WARN "No VMware Tools in $(@($noTools.Name) -join ', '): no clean shutdown possible (policy: $OnShutdownTimeout)." }
    if ($DryRun) {
        if ($noTools.Count -and $OnShutdownTimeout -eq 'Abort') { throw "$(@($noTools.Name) -join ', ') cannot be shut down cleanly (no VMware Tools) and the policy is Abort: the real run would stop before the job." }
        foreach ($t in $targets) { $vmRows[$t.Name].Status = 'OK'; $vmRows[$t.Name].Shutdown = $(if ($t.WasOn) { $(if ($t.Tools -eq 'guestToolsRunning') { 'would shut down (guest)' } else { "would $(if ($OnShutdownTimeout -eq 'HardPowerOff') { 'power off (hard)' } else { 'abort' })" }) } else { 'already off' }) }
    }
    else {
        # ---- shutdown
        foreach ($t in $toStop) {
            if ($t.Tools -eq 'guestToolsRunning') { $null = Stop-VMGuest -VM $t.Vm -Server $t.Server -Confirm:$false; $vmRows[$t.Name].Shutdown = 'guest shutdown requested' }
            else { $vmRows[$t.Name].Shutdown = 'no VMware Tools' }
        }
        $pending = [System.Collections.Generic.List[object]]::new(); $toStop | ForEach-Object { $pending.Add($_) }
        $deadline = (Get-Date).AddMinutes($ShutdownTimeoutMinutes)
        while ($pending.Count -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 10
            foreach ($t in @($pending)) {
                $now = Get-VM -Id $t.Vm.Id -Server $t.Server -ErrorAction SilentlyContinue
                if (-not $now) { throw "$($t.Name) disappeared from site $($t.Site) during the shutdown. The job was NOT started." }
                if ([string]$now.PowerState -ne 'PoweredOn') {
                    $vmRows[$t.Name].Shutdown = 'guest shutdown'; $vmRows[$t.Name].ShutdownUtc = (Get-Date).ToUniversalTime().ToString('o'); [void]$pending.Remove($t)
                    Write-MigLog -Level OK "$($t.Name) is off."
                }
            }
        }
        if ($pending.Count) {
            if ($OnShutdownTimeout -ne 'HardPowerOff') {
                $off = @($toStop | Where-Object { $pending -notcontains $_ } | ForEach-Object Name)
                throw "Still ON after $ShutdownTimeoutMinutes min: $(@($pending.Name) -join ', '). The job was NOT started. Already off: $(if ($off) { $off -join ', ' } else { 'none' }) - power them on again or roll the wave back."
            }
            foreach ($t in @($pending)) {
                Write-MigLog -Level WARN "$($t.Name): hard power-off (policy HardPowerOff)."
                $null = Stop-VM -VM (Get-VM -Id $t.Vm.Id -Server $t.Server) -Server $t.Server -Confirm:$false
                if (-not (Wait-MigPowerOff -Server $t.Server -Id $t.Vm.Id -TimeoutSeconds 120 -PollSeconds 5)) { throw "$($t.Name) is still ON after a hard power-off. The job was NOT started." }
                $vmRows[$t.Name].Shutdown = 'hard power-off'; $vmRows[$t.Name].ShutdownUtc = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        foreach ($t in $targets | Where-Object { -not $_.WasOn }) { $vmRows[$t.Name].Shutdown = 'already off' }

        # ---- the last run
        $startedUtc = (Get-Date).ToUniversalTime()
        Write-MigLog -Level STEP "Starting '$($vj.Name)' (regular run: incremental on the existing chain)."
        $null = Start-VBRJob -Job $live -RunAsync
        $session = $null
        $findDeadline = (Get-Date).AddMinutes(3)
        while (-not $session -and (Get-Date) -lt $findDeadline) {
            Start-Sleep -Seconds 5
            $cand = Invoke-MigVeeamCall -Job $job -What 'finding the job session' -Script { @(Get-VBRBackupSession -ErrorAction SilentlyContinue | Where-Object { [string]$_.JobName -eq [string]$vj.Name } | Sort-Object CreationTime -Descending) | Select-Object -First 1 }
            if ($cand -and ([datetime]$cand.CreationTime).ToUniversalTime() -ge $startedUtc.AddSeconds(-30)) { $session = $cand }
        }
        if (-not $session) { throw "The job was started but its session was not found (the VMs stay off; check the job in Veeam)." }
        $sessionId = [string]$session.Id
        Write-MigLog "Following session $sessionId."
        $deadline = (Get-Date).AddMinutes($JobTimeoutMinutes); $lastLine = ''
        do {
            Start-Sleep -Seconds 20
            try {
                $s = Invoke-MigVeeamCall -Job $job -What "following session $sessionId" -Script {
                    $x = @(Get-VBRBackupSession -Id $sessionId -ErrorAction SilentlyContinue) | Select-Object -First 1
                    if (-not $x) { $x = @(Get-VBRBackupSession -ErrorAction SilentlyContinue | Where-Object { [string]$_.Id -eq $sessionId }) | Select-Object -First 1 }
                    $x
                }
            }
            catch {
                throw "Lost contact with Veeam while following the session $sessionId of '$($vj.Name)': $($_.Exception.Message) The VMs stay OFF and the job keeps running in Veeam. Run this step again: it waits for the running job, then runs a last incremental and checks the restore points."
            }
            if ($s) {
                $pct = try { "$($s.Progress.Percents)%" } catch { '' }
                $tasks = @(try { $s.GetTaskSessions() } catch { @() })
                $done = @($tasks | Where-Object { "$($_.Status)" -in 'Success', 'Warning', 'Failed' }).Count
                $line = "state $($s.State) $pct VMs finished $done/$($tasks.Count)"
                if ($line -ne $lastLine) { Write-MigLog $line; $lastLine = $line }
                $complete = ($s.PSObject.Properties['IsCompleted'] -and $s.IsCompleted) -or ("$($s.State)" -eq 'Stopped')
                if ($complete) { $sessionResult = "$($s.Result)"; foreach ($tk in $tasks) { Write-MigLog "  $($tk.Name): $($tk.Status)" }; break }
            }
            if ((Get-Date) -ge $deadline) { $sessionResult = 'StillRunning'; break }
        } while ($true)
        Write-MigLog -Level $(if ($sessionResult -in 'Success', 'Warning') { 'OK' } else { 'ERROR' }) "Session result: $sessionResult"

        # ---- the proof: restore point after the shutdown
        $rps = @(Invoke-MigVeeamCall -Job $job -What 'reading the restore points' -Script { Get-MigLatestRestorePoints -VbrJob (Get-MigVeeamJob -Name ([string]$vj.Name)) })
        foreach ($t in $targets) {
            $r = $vmRows[$t.Name]
            $rp = $rps | Where-Object { (Get-MigShortName $_.Name) -eq (Get-MigShortName $t.Name) } | Select-Object -First 1
            if (-not $rp) { $r.Status = 'FAIL'; $r.AfterShutdown = 'no restore point'; continue }
            $utc = Get-MigRestorePointUtc $rp
            $r.RestorePointUtc = $utc.ToString('o'); $r.Type = [string]$rp.Type
            $ref = if ($r.ShutdownUtc) { ConvertTo-PortalUtc $r.ShutdownUtc } else { $startedUtc }
            $ok = ($utc -ge $ref.AddSeconds(-5))
            $r.AfterShutdown = $(if ($ok) { 'yes' } else { 'NO - older than the shutdown' })
            $r.Status = $(if ($ok) { 'OK' } else { 'FAIL' })
        }
    }
}
finally {
    Disconnect-MigVeeam
    Disconnect-MigSites -Sessions $sessions -Job $job
}

$rows = @($vmRows.Values)
$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
if (-not $DryRun -and $sessionResult -notin 'Success', 'Warning') { $verdict = 'FAIL' }
elseif (-not $DryRun -and $sessionResult -eq 'Warning' -and $verdict -eq 'OK') { $verdict = 'WARN' }
$summary = if ($DryRun) { 'plan validated (nothing shut down)' } else { "session $sessionResult; $(@($rows | Where-Object Status -eq 'OK').Count) of $($rows.Count) VM(s) with a restore point after the shutdown" }
$files = Write-MigReport -Job $job -Title 'Migration final sync' -FileName 'migration-final-sync' -Summary ([ordered]@{ Job = [string]$bj.jobName; Session = $(if ($sessionResult) { $sessionResult } else { 'not started' }); 'Clean restore points' = "$(@($rows | Where-Object Status -eq 'OK').Count)/$($rows.Count)" }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'Status', 'Before', 'Shutdown', 'ShutdownUtc', 'RestorePointUtc', 'Type', 'AfterShutdown'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summary; jobName = [string]$bj.jobName; sessionId = $sessionId; sessionResult = $sessionResult
                                            startedAt = $(if ($startedUtc) { $startedUtc.ToString('o') } else { '' })
                                            vms = @($rows | ForEach-Object { [ordered]@{ name = $_.VMName; shutdown = $_.Shutdown; shutdownUtc = $_.ShutdownUtc; restorePointUtc = $_.RestorePointUtc; type = $_.Type; status = $_.Status } }) })
if ($verdict -eq 'FAIL' -and -not $DryRun) {
    Write-MigLog -Level ERROR 'The final sync is NOT clean: do not restore. Fix the job and run this step again (the VMs stay off), or roll the wave back.'
}
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Job = [string]$bj.jobName; Session = $sessionResult; Summary = $summary
                   Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Shutdown) - restore point $($_.RestorePointUtc) $($_.Type) after shutdown: $($_.AfterShutdown)" }); Report = $files[0].name }
