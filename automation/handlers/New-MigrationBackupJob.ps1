#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 3 - Veeam backup job of the wave: create a new job (default) or adopt an existing one.
.DESCRIPTION
    Create (run it a few days before the cut-over so the first full and some incrementals exist):
      * every VM of the wave is resolved in the Veeam inventory by name; when the name exists more than once the
        vCenter recorded by the pre-flight decides; a VM still ambiguous, not found, or already protected by another
        job (unless "include already protected" is set) is left out and reported;
      * settings come from the job profile (Admin > Migration) with the overrides of the form: name pattern
        ({Wave} {WaveId} {Date} {Time}), repository, proxy, retention, backup mode, schedule;
      * an immutable repository (hardened / immutability) only accepts forward incremental with periodic synthetic
        fulls: the mode is switched automatically (and retried once if Veeam still rejects it);
      * the job is created once (never edited or deleted; the name must be free), then each setting is applied on its
        own and read back: a setting Veeam rejects is reported as NOT applied (finish it in the console), the job stays;
      * Veeam's geographic-location check is only bypassed with "ignore geographic mismatch".
    Existing: the job must exist; the step records it and reports the wave VMs it does not protect.
    The job name is stored on the wave: the readiness, final sync, restore and roll-back steps use it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [ValidateSet('Create', 'Existing')] [string] $Mode = 'Create',
    [string] $JobName,
    [string] $Repository,
    [string] $ProxyName,
    [int] $RetentionRestorePoints,
    [string] $BackupMode,
    [string] $ScheduleMode,
    [string] $ScheduleTime,
    [bool] $RunNow,
    [bool] $IncludeAlreadyProtected,
    [bool] $IgnoreGeoMismatch,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'backup-job' -Context $Context -DryRun $DryRun
$prof = $job.Settings.veeam.jobProfile
$names = @($job.Wave.vms | ForEach-Object { [string]$_.name })

function Test-Immutable($Repo) {
    $why = @()
    if ("$($Repo.Type)" -match 'Hardened') { $why += "type $($Repo.Type)" }
    foreach ($obj in @($Repo, $(try { $Repo.Options } catch { $null }), $(try { $Repo.Info } catch { $null }))) {
        if (-not $obj) { continue }
        foreach ($p in $obj.PSObject.Properties) {
            if ($p.Name -notmatch 'Immutab') { continue }
            $v = $p.Value
            $on = if ($v -is [bool]) { $v } elseif ($v -is [timespan]) { $v.TotalSeconds -gt 0 } elseif ($v -is [int] -or $v -is [long] -or $v -is [double]) { $v -gt 0 } elseif ($v -is [string]) { $v -and $v -notmatch '^(false|0|none|disabled|no)$' } else { $false }
            if ($on) { $why += "$($p.Name)=$v" }
        }
    }
    return @($why)
}
function Get-AdvancedArgs([string] $M, [string] $Day) {
    <# Arguments of Set-VBRJobAdvancedBackupOptions for a backup mode. Veeam spells some parameters "Syntethic":
       the names are taken from the installed cmdlet, so either spelling works. #>
    $want = switch ($M) {
        'ForwardSyntheticFull' { [ordered]@{ Algorithm = 'Incremental'; FullToSynthetic = $true; SyntheticDays = @($Day); EnableFullBackup = $false } }
        'ReverseIncremental'   { [ordered]@{ Algorithm = 'ReverseIncremental' } }
        default                { [ordered]@{ Algorithm = 'Incremental'; FullToSynthetic = $false; EnableFullBackup = $false } }
    }
    $names = @{ Algorithm = @('Algorithm'); FullToSynthetic = @('TransformFullToSyntethic', 'TransformFullToSynthetic')
                SyntheticDays = @('TransformToSyntethicDays', 'TransformToSyntheticDays'); EnableFullBackup = @('EnableFullBackup') }
    $cmd = Get-Command -Name Set-VBRJobAdvancedBackupOptions -ErrorAction SilentlyContinue
    $out = @{}
    foreach ($k in $want.Keys) {
        $p = if ($cmd) { @($names[$k] | Where-Object { $cmd.Parameters.ContainsKey($_) })[0] } else { $names[$k][0] }
        if ($p) { $out[$p] = $want[$k] }
        else { $warn.Add("Backup mode ${M}: this Veeam version has no parameter for '$k' - check the job in the Veeam console.") }
    }
    return $out
}

$included = [System.Collections.Generic.List[object]]::new()
$excluded = [System.Collections.Generic.List[object]]::new()
$settingsRows = [System.Collections.Generic.List[object]]::new()
$warn = [System.Collections.Generic.List[string]]::new()
$result = [ordered]@{ Mode = $Mode }
try {
    Connect-MigVeeam -Job $job

    if ($Mode -eq 'Existing') {
        if (-not $JobName) { throw 'Name the existing backup job to use.' }
        $vj = Get-MigVeeamJob -Name $JobName
        if (-not $vj) { throw "Veeam has no VMware backup job named '$JobName'." }
        $members = Get-MigJobMembers -VbrJob $vj
        foreach ($n in $names) {
            if ($members.Vms -contains (Get-MigShortName $n)) { $included.Add([ordered]@{ VMName = $n; Path = ''; Included = $true; Note = 'protected by the job' }) }
            else { $excluded.Add([ordered]@{ VMName = $n; Path = ''; Included = $false; Note = 'NOT protected by this job - add it in Veeam (the readiness check fails until then)' }) }
        }
        $others = @($members.Vms | Where-Object { $names -inotcontains $_ -and @($names | ForEach-Object { Get-MigShortName $_ }) -notcontains $_ })
        if ($others.Count) { $warn.Add("The job also protects $($others.Count) VM(s) outside the wave ($((@($others) | Select-Object -First 10) -join ', ')): the final sync backs them up too.") }
        if ($members.Containers.Count) { $warn.Add("The job protects containers ($($members.Containers -join ', ')): coverage is taken from its restore points.") }
        $jobNameFinal = [string]$vj.Name; $jobId = [string]$vj.Id
    }
    else {
        $repos = @(Get-VBRBackupRepository -ErrorAction Stop)
        try { $repos += @(Get-VBRBackupRepository -ScaleOut -ErrorAction Stop) } catch { }
        if (-not $repos.Count) { throw 'Veeam lists no backup repository.' }
        $proxies = $null
        try { $proxies = @(Get-VBRViProxy -ErrorAction Stop) } catch { $warn.Add("The proxy list could not be read ($($_.Exception.Message)): the proxy is checked when it is assigned.") }

        # VMs already in another backup job (direct objects; exclusions are not protection).
        $existingJobs = @(Get-VBRJob -ErrorAction Stop)
        $inJob = @{}
        foreach ($j in ($existingJobs | Where-Object { "$($_.JobType)" -eq 'Backup' })) {
            foreach ($m in (Get-MigJobMembers -VbrJob $j).Vms) { if (-not $inJob.ContainsKey($m)) { $inJob[$m] = [System.Collections.Generic.List[string]]::new() }; $inJob[$m].Add([string]$j.Name) }
        }

        $entities = [System.Collections.Generic.List[object]]::new()
        foreach ($n in $names) {
            $short = Get-MigShortName $n
            $found = @(Find-VBRViEntity -Name $short -ErrorAction SilentlyContinue)
            if (-not $found.Count -and $n -ne $short) { $found = @(Find-VBRViEntity -Name $n -ErrorAction SilentlyContinue) }
            $found = @($found | Where-Object { (-not $_.PSObject.Properties['Type'] -or "$($_.Type)" -eq 'Vm') -and (Get-MigShortName $_.Name) -eq $short })
            $found = @($found | Group-Object { "$($_.Name)|$($_.Path)" } | ForEach-Object { $_.Group | Select-Object -First 1 })
            if ($found.Count -gt 1) {
                $vc = [string](Get-MigVal (Get-MigVmFacts -Job $job -Name $n) 'vcenter' '')
                if ($vc) { $narrow = @($found | Where-Object { "$($_.Path)" -like "$vc*" -or "$($_.Path)" -like "*$vc*" }); if ($narrow.Count -eq 1) { $found = $narrow } }
            }
            if (-not $found.Count) { $excluded.Add([ordered]@{ VMName = $n; Path = ''; Included = $false; Note = 'not found in the Veeam inventory' }); continue }
            if ($found.Count -gt 1) { $excluded.Add([ordered]@{ VMName = $n; Path = (@($found.Path) -join ' | '); Included = $false; Note = "found $($found.Count) times - ambiguous, left out" }); continue }
            $e = $found[0]
            $other = if ($inJob.ContainsKey($short)) { @($inJob[$short] | Select-Object -Unique) } else { @() }
            if ($other.Count -and -not $IncludeAlreadyProtected) { $excluded.Add([ordered]@{ VMName = $n; Path = [string]$e.Path; Included = $false; Note = "already in job: $($other -join ', ')" }); continue }
            $entities.Add($e)
            $included.Add([ordered]@{ VMName = $n; Path = [string]$e.Path; Included = $true; Note = $(if ($other.Count) { "also in job: $($other -join ', ')" } else { '' }) })
        }
        if (-not $entities.Count) { throw 'None of the VMs of the wave can be added to a new job (see the log).' }

        # Profile + overrides.
        $pattern = if ($JobName) { $JobName } else { [string]$prof.namePattern }
        $waveLabel = ($job.Wave.name -replace '[^A-Za-z0-9 _.-]', '').Trim()
        $now = Get-Date
        $jobNameFinal = $pattern.Replace('{Wave}', $waveLabel).Replace('{WaveId}', $job.Wave.id).Replace('{Date}', $now.ToString('yyyyMMdd')).Replace('{Time}', $now.ToString('HHmm')).Trim()
        if ($jobNameFinal -notmatch '^[^\\/:*?"<>|]{3,120}$') { throw "Job name '$jobNameFinal' is not valid." }
        $repoName = if ($Repository) { $Repository } else { [string]$prof.repository }
        $proxy = if ($PSBoundParameters.ContainsKey('ProxyName') -and $ProxyName) { $ProxyName } else { [string]$prof.proxyName }
        if ($proxy -match '^(Automatic|Auto)$') { $proxy = '' }
        $retention = if ($RetentionRestorePoints -gt 0) { $RetentionRestorePoints } else { [int]$prof.retentionRestorePoints }
        $bkMode = if ($BackupMode) { $BackupMode } else { [string]$prof.backupMode }
        $sched = if ($ScheduleMode) { $ScheduleMode } else { [string]$prof.scheduleMode }
        $time = if ($ScheduleTime) { $ScheduleTime } else { [string]$prof.scheduleTime }
        $repo = $null
        if ($repoName) { $repo = $repos | Where-Object { [string]$_.Name -eq $repoName } | Select-Object -First 1; if (-not $repo) { throw "Repository '$repoName' does not exist (Veeam lists: $(@($repos.Name) -join ', '))." } }
        if ($proxy -and $null -ne $proxies -and @($proxies.Name) -notcontains $proxy) { throw "Backup proxy '$proxy' does not exist (Veeam lists: $(@($proxies.Name) -join ', '); use 'Automatic' for automatic selection)." }
        if (@($existingJobs | Where-Object { [string]$_.Name -eq $jobNameFinal }).Count) { throw "A Veeam job named '$jobNameFinal' already exists: this step only creates new jobs (use mode 'Existing' to adopt it)." }
        $modeKept = $true
        if ($repo) {
            $imm = @(Test-Immutable $repo)
            if ($imm.Count -and $bkMode -ne 'ForwardSyntheticFull') {
                Write-MigLog -Level WARN "Repository '$repoName' is immutable ($($imm -join ', ')): mode $bkMode is rejected by Veeam - using forward incremental with a weekly synthetic full ($($prof.syntheticFullDay))."
                $bkMode = 'ForwardSyntheticFull'; $modeKept = $false
            }
        }
        $result['Plan'] = "job '$jobNameFinal', $($entities.Count) VM(s), repository $(if ($repoName) { $repoName } else { '(Veeam default)' }), proxy $(if ($proxy) { $proxy } else { 'automatic' }), $retention restore points, $bkMode, schedule $sched $(if ($sched -ne 'None') { $time })"
        Write-MigLog -Level STEP "Plan: $($result.Plan)"

        if ($DryRun) { Write-MigLog 'Validate only: the job is not created.' }
        else {
            $addArgs = @{ Name = $jobNameFinal; Entity = $entities.ToArray(); Description = "$($prof.description) - wave $($job.Wave.id)"; ErrorAction = 'Stop' }
            if ($repo) { $addArgs.BackupRepository = $repo }
            if ($prof.highPriority) { $addArgs.HighPriority = $true }
            if ($IgnoreGeoMismatch) { $addArgs.Force = $true }
            try { $null = Add-VBRViBackupJob @addArgs }
            catch {
                if ($_.Exception.Message -match 'geograph|location' -and -not $IgnoreGeoMismatch) {
                    throw "Veeam rejected the job because the VMs and the repository are in different geographic locations: $($_.Exception.Message) Run the step again with 'Ignore the geographic location check' if that is intended."
                }
                throw
            }
            $vj = Get-MigVeeamJob -Name $jobNameFinal
            if (-not $vj) { throw "The job '$jobNameFinal' was not found after it was created." }
            $jobId = [string]$vj.Id
            Write-MigLog -Level OK "Job '$jobNameFinal' created with $($entities.Count) VM(s)."

            try {
                $opts = Get-VBRJobOptions -Job $vj
                $opts.BackupStorageOptions.RetainCycles = $retention
                $null = Set-VBRJobOptions -Job $vj -Options $opts
                $ok = ([int](Get-VBRJobOptions -Job (Get-MigVeeamJob -Name $jobNameFinal)).BackupStorageOptions.RetainCycles -eq $retention)
                $settingsRows.Add([ordered]@{ Setting = 'Retention'; Status = $(if ($ok) { 'OK' } else { 'WARN' }); Detail = "$retention restore points$(if (-not $ok) { ' - read back differs' })" })
            }
            catch { $settingsRows.Add([ordered]@{ Setting = 'Retention'; Status = 'WARN'; Detail = "NOT applied: $($_.Exception.Message)" }) }

            $applied = $bkMode
            try {
                $adv = Get-AdvancedArgs $bkMode ([string]$prof.syntheticFullDay)
                try { $null = Set-VBRJobAdvancedBackupOptions -Job (Get-MigVeeamJob -Name $jobNameFinal) @adv }
                catch {
                    if ($_.Exception.Message -match 'immutab' -and $bkMode -ne 'ForwardSyntheticFull' -and $modeKept) {
                        $applied = 'ForwardSyntheticFull'
                        $adv = Get-AdvancedArgs $applied ([string]$prof.syntheticFullDay)
                        $null = Set-VBRJobAdvancedBackupOptions -Job (Get-MigVeeamJob -Name $jobNameFinal) @adv
                    }
                    else { throw }
                }
                $settingsRows.Add([ordered]@{ Setting = 'Backup mode'; Status = 'OK'; Detail = "$applied$(if ($applied -ne $BackupMode -and $BackupMode) { ' (switched automatically: immutable repository)' })" })
            }
            catch { $settingsRows.Add([ordered]@{ Setting = 'Backup mode'; Status = 'WARN'; Detail = "NOT applied: $($_.Exception.Message)" }) }

            if ($proxy) {
                try {
                    $px = @(Get-VBRViProxy -Name $proxy -ErrorAction Stop | Where-Object { [string]$_.Name -eq $proxy }) | Select-Object -First 1
                    if (-not $px) { throw "backup proxy '$proxy' not found" }
                    $null = Set-VBRJobProxy -Job (Get-MigVeeamJob -Name $jobNameFinal) -Proxy $px -ErrorAction Stop
                    $now2 = @(Get-VBRJobProxy -Job (Get-MigVeeamJob -Name $jobNameFinal) -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
                    $ok = (-not $now2.Count) -or ($now2 -contains $proxy)
                    $settingsRows.Add([ordered]@{ Setting = 'Proxy'; Status = $(if ($ok) { 'OK' } else { 'WARN' }); Detail = "$proxy$(if (-not $ok) { " - read back: $($now2 -join ', ')" })" })
                }
                catch { $settingsRows.Add([ordered]@{ Setting = 'Proxy'; Status = 'WARN'; Detail = "NOT applied ($proxy): $($_.Exception.Message)" }) }
            }
            else { $settingsRows.Add([ordered]@{ Setting = 'Proxy'; Status = 'OK'; Detail = 'automatic selection' }) }

            if ($sched -ne 'None') {
                try {
                    $null = Set-VBRJobSchedule -Job (Get-MigVeeamJob -Name $jobNameFinal) -Daily -At $time -DailyKind $(if ($sched -eq 'Weekdays') { 'Weekdays' } else { 'Everyday' })
                    $null = Enable-VBRJobSchedule -Job (Get-MigVeeamJob -Name $jobNameFinal)
                    $en = (Get-MigVeeamJob -Name $jobNameFinal).IsScheduleEnabled
                    $settingsRows.Add([ordered]@{ Setting = 'Schedule'; Status = $(if ($en -ne $false) { 'OK' } else { 'WARN' }); Detail = "$sched at $time$(if ($en -eq $false) { ' - schedule is still disabled' })" })
                }
                catch { $settingsRows.Add([ordered]@{ Setting = 'Schedule'; Status = 'WARN'; Detail = "NOT applied: $($_.Exception.Message)" }) }
            }
            else { $settingsRows.Add([ordered]@{ Setting = 'Schedule'; Status = 'OK'; Detail = 'none (run it manually)' }) }

            foreach ($s in $settingsRows | Where-Object Status -ne 'OK') { $warn.Add("$($s.Setting): $($s.Detail) - finish it in the Veeam console.") }
            if ($RunNow) { $null = Start-VBRJob -Job (Get-MigVeeamJob -Name $jobNameFinal) -RunAsync; Write-MigLog -Level OK 'First run started (it is not followed here; the readiness step checks the restore points).' }
        }
    }
}
finally { Disconnect-MigVeeam }

foreach ($e in $excluded) { $warn.Add("$($e.VMName): $($e.Note)") }
$verdict = if ($warn.Count) { 'WARN' } else { 'OK' }
$files = Write-MigReport -Job $job -Title 'Migration backup job' -FileName 'migration-backup-job' -Summary ([ordered]@{ Job = $jobNameFinal; Protected = $included.Count; 'Left out' = $excluded.Count }) -Sections @(
    (New-PortalReportSection -Title 'VMs of the wave' -Rows @(@($included) + @($excluded)) -Columns @('VMName', 'Included', 'Path', 'Note'))
    (New-PortalReportSection -Title 'Job settings' -Rows $settingsRows -Columns @('Setting', 'Status', 'Detail'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; jobName = $jobNameFinal; jobId = [string]$(if ($DryRun) { '' } else { $jobId }); mode = $Mode
                                            summary = "$jobNameFinal - $($included.Count) protected, $($excluded.Count) left out"
                                            included = @($included | ForEach-Object { $_.VMName }); excluded = @($excluded | ForEach-Object { [ordered]@{ vm = $_.VMName; reason = $_.Note } }) })
$result['Verdict'] = $verdict; $result['Mode'] = $(if ($DryRun) { 'Validate' } else { 'Run' }); $result['JobMode'] = $Mode
$result['Job'] = $jobNameFinal; $result['Protected'] = $included.Count; $result['LeftOut'] = @($excluded | ForEach-Object { "$($_.VMName): $($_.Note)" })
$result['Settings'] = @($settingsRows | ForEach-Object { "$($_.Setting): $($_.Status) $($_.Detail)" }); $result['Warnings'] = $warn.ToArray(); $result['Report'] = $files[0].name
return $result
