#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Health - what Home, vCenter, Veeam and Alerts show: state of the infrastructure, alerts and request summary.
.DESCRIPTION
    Read-only. Nothing here connects to vCenter or Veeam: it reads the files written by the collectors
      data/inventory/<SITE>.health.json   automation/Update-VsphereInventory.ps1 (hosts, clusters, datastores, VMs, alarms)
      data/inventory/veeam.json           automation/Update-VeeamStatus.ps1      (jobs, sessions, repositories, license)
    so a page never waits for them. An alert is computed from those files each time; it ends when its cause ends.
    Limits come from the "health" section of portal.config.json (optional; see $script:Defaults).
#>
Set-StrictMode -Version Latest

$script:Defaults = [ordered]@{
    datastoreWarnFreePercent = 20; datastoreCriticalFreePercent = 10
    hostWarnPercent = 85; hostCriticalPercent = 95
    snapshotMaxDays = 7
    repositoryWarnFreePercent = 20; repositoryCriticalFreePercent = 10
    licenseWarnDays = 30
}

function Get-HV {
    param($Table, [string] $Key, $Default = $null)
    if ($Table -is [System.Collections.IDictionary] -and $Table.Contains($Key) -and $null -ne $Table[$Key]) { return $Table[$Key] }
    return $Default
}
function Get-HealthUtcText { param($Value) $d = ConvertTo-PortalUtc $Value; if ($d) { return $d.ToString('yyyy-MM-ddTHH:mm:ssZ') } return $null }
function Get-HealthAge { param($Value) $d = ConvertTo-PortalUtc $Value; if ($d) { return [int][math]::Max(0, ((Get-Date).ToUniversalTime() - $d).TotalMinutes) } return $null }

function Get-PortalHealthLimits {
    <# Limits in use: defaults, with the values of "health" in portal.config.json over them. #>
    [CmdletBinding()] param()
    $own = Get-HV (Get-PortalConfig) 'health' @{}
    $out = [ordered]@{}
    foreach ($k in $script:Defaults.Keys) { $n = 0.0; $out[$k] = if ([double]::TryParse("$(Get-HV $own $k '')", [ref]$n) -and $n -ge 0) { $n } else { $script:Defaults[$k] } }
    return $out
}

function Test-PortalInfrastructureAccess {
    <# Who sees infrastructure data (every VM, host and backup job): Approver and Admin. #>
    param([Parameter(Mandatory)] $User)
    return [bool](Test-PortalRole -User $User -Role 'Approver', 'Admin')
}

#region vCenter ------------------------------------------------------------------------------------------------
function Get-PortalSiteHealth {
    <# One entry per enabled site: collection state, totals and, with -Detail, the objects. #>
    [CmdletBinding()]
    param([string] $Site, [switch] $Detail)
    $folder = Get-PortalPath -Name Inventory
    foreach ($st in @(Get-PortalInventoryStatus | Where-Object { $_.enabled -and (-not $Site -or $_.site -eq $Site) })) {
        $h = Read-PortalJson -Path (Join-Path $folder "$($st.site).health.json")
        $s = Get-PortalSite | Where-Object { $_.code -eq $st.site } | Select-Object -First 1
        $o = [ordered]@{
            site = $st.site; name = [string](Get-HV $s 'name' $st.site); vcenter = $st.vcenter; version = [string](Get-HV $h 'version' '')
            collectedAt = Get-HealthUtcText (Get-HV $h 'collectedAt'); ageMinutes = Get-HealthAge (Get-HV $h 'collectedAt')
            stale = [bool]$st.stale; running = [bool]$st.running; failed = ($st.lastState -eq 'Failed'); error = $(if ($st.lastState -eq 'Failed') { [string]$st.lastError } else { '' })
            hasData = [bool]$h; warnings = @(Get-HV $h 'warnings' @())
            totals = $null
        }
        if ($h) {
            $hosts = @(Get-HV $h 'hosts' @()); $ds = @(Get-HV $h 'datastores' @()); $vms = @(Get-HV $h 'vms' @())
            $on = @($hosts | Where-Object { $_.connectionState -eq 'Connected' })
            $sum = { param($list, $key) [math]::Round([double](($list | ForEach-Object { [double](Get-HV $_ $key 0) } | Measure-Object -Sum).Sum), 1) }
            $o.totals = [ordered]@{
                clusters = @(Get-HV $h 'clusters' @()).Count; hosts = $hosts.Count; hostsConnected = $on.Count; hostsMaintenance = @($hosts | Where-Object { $_.maintenance }).Count
                vms = $vms.Count; vmsOn = @($vms | Where-Object { $_.powerState -eq 'PoweredOn' }).Count; datastores = $ds.Count; networks = [int](Get-HV $h 'networks' 0)
                cpuUsedGHz = & $sum $on 'cpuUsedGHz'; cpuGHz = & $sum $on 'cpuGHz'; memoryUsedGB = & $sum $on 'memoryUsedGB'; memoryGB = & $sum $on 'memoryGB'
                storageUsedGB = [math]::Round((& $sum $ds 'capacityGB') - (& $sum $ds 'freeGB'), 1); storageGB = & $sum $ds 'capacityGB'
                toolsNotRunning = @($vms | Where-Object { $_.powerState -eq 'PoweredOn' -and -not $_.toolsRunning }).Count
                snapshots = [int](($vms | ForEach-Object { [int](Get-HV $_ 'snapshots' 0) } | Measure-Object -Sum).Sum)
            }
            if ($Detail) { foreach ($k in 'clusters', 'hosts', 'datastores', 'vms') { $o[$k] = @(Get-HV $h $k @()) }; $o['history'] = @(Get-PortalSiteHistory -Site $st.site) }
        }
        $o
    }
}

function Get-PortalSiteHistory {
    <# Daily capacity samples (data/inventory/history), last 90 days: storage used and total, VMs. #>
    param([Parameter(Mandatory)] [string] $Site)
    $path = Join-Path (Get-PortalPath -Name Inventory) "history/$Site.jsonl"
    if (-not (Test-Path -LiteralPath $path)) { return }
    foreach ($l in Get-Content -LiteralPath $path -Tail 90) {
        try { $j = $l | ConvertFrom-Json -AsHashtable } catch { continue }
        $ds = @(Get-HV $j 'datastores' @())
        $total = [double](($ds | ForEach-Object { [double]$_.capacityGB } | Measure-Object -Sum).Sum); $free = [double](($ds | ForEach-Object { [double]$_.freeGB } | Measure-Object -Sum).Sum)
        $date = if ($j.date -is [datetime]) { $j.date.ToString('yyyy-MM-dd') } else { [string]$j.date }
        [ordered]@{ date = $date; storageUsedGB = [math]::Round($total - $free); storageGB = [math]::Round($total); vms = [int](($j.clusters | ForEach-Object { [int](Get-HV $_ 'vms' 0) } | Measure-Object -Sum).Sum) }
    }
}
#endregion

#region Veeam --------------------------------------------------------------------------------------------------
function Get-PortalVeeamStatusPath { Join-Path (Get-PortalPath -Name Inventory) 'veeam.json' }

function Get-PortalVeeamHealth {
    <# State of the Veeam server of Admin > Migration. state: NotConfigured | Unsupported | Pending | Failed | Ok #>
    [CmdletBinding()] param()
    $server = [string](Get-HV (Get-HV (Get-PortalMigrationSettings) 'veeam' @{}) 'server' '')
    if (-not $server) { return [ordered]@{ state = 'NotConfigured'; server = '' } }
    $p = Get-PortalVeeamStatusPath
    $d = Read-PortalJson -Path $p
    $run = Read-PortalJson -Path "$p.status"
    $running = [bool]((Get-HV $run 'state') -eq 'Running' -and (Test-PortalProcessAlive -ProcessId (Get-HV $run 'pid')))
    $o = [ordered]@{ state = 'Pending'; server = $server; running = $running; error = ''; collectedAt = $null; ageMinutes = $null; stale = $false }
    if ($d -and [string](Get-HV $d 'configuredServer' '') -ne $server) { $d = $null }      # another server was connected since
    if (-not $d) { return $o }
    $o.error = [string](Get-HV $d 'error' '')
    if (-not (Get-HV $d 'supported' $true)) { $o.state = 'Unsupported'; return $o }
    $o.state = if ($o.error) { 'Failed' } else { 'Ok' }
    $o.collectedAt = Get-HealthUtcText (Get-HV $d 'collectedAt'); $o.ageMinutes = Get-HealthAge (Get-HV $d 'collectedAt')
    $o.stale = ($null -ne $o.ageMinutes -and $o.ageMinutes -gt [int](Get-PortalConfig).inventory.staleAfterMinutes)
    foreach ($k in 'version', 'build', 'license', 'jobCount') { $o[$k] = Get-HV $d $k }
    foreach ($k in 'jobs', 'repositories', 'proxies', 'sessions', 'warnings') { $o[$k] = @(Get-HV $d $k @()) }
    foreach ($s in $o.sessions) { foreach ($k in 'start', 'end') { $s[$k] = Get-HealthUtcText (Get-HV $s $k) } }
    foreach ($j in $o.jobs) { $j['lastRun'] = Get-HealthUtcText (Get-HV $j 'lastRun') }
    return $o
}

function Start-PortalVeeamRefresh {
    <# Starts the collector (own process). $false when Veeam is not connected, not supported here or already running. #>
    [CmdletBinding()] param([string] $Actor = 'system')
    if (-not [string](Get-HV (Get-HV (Get-PortalMigrationSettings) 'veeam' @{}) 'server' '')) { return $false }
    $p = Get-PortalVeeamStatusPath
    $st = Read-PortalJson -Path "$p.status"
    if ((Get-HV $st 'state') -eq 'Running' -and (Test-PortalProcessAlive -ProcessId (Get-HV $st 'pid'))) {
        # A Veeam server that does not answer must not block the next collections.
        if ((Get-HealthAge (Get-HV $st 'startedAt')) -lt 20) { return $false }
        Stop-Process -Id ([int]$st.pid) -Force -ErrorAction SilentlyContinue
    }
    $proc = Start-PortalProcess -Script (Join-Path (Get-PortalPath -Name Automation) 'Update-VeeamStatus.ps1') -Arguments @() -LogBase (Join-Path (Get-PortalPath -Name JobLogs) 'veeam-status')
    Write-PortalJson -Path "$p.status" -Value ([ordered]@{ state = 'Running'; pid = $proc.Id; startedAt = (Get-PortalTimestamp) })
    if ($Actor -ne 'system') { Write-PortalAudit -Actor $Actor -Action 'veeam.refresh' }
    return $true
}
#endregion

#region Alerts -------------------------------------------------------------------------------------------------
function New-HealthAlert {
    param([string] $Severity, [string] $Source, [string] $Site, [string] $Kind, [string] $Object, [string] $Title, [string] $Detail = '', $Since = $null, [bool] $Acknowledged = $false)
    [ordered]@{ id = "$Source|$Site|$Kind|$Object"; severity = $Severity; source = $Source; site = $Site; object = $Object; title = $Title; detail = $Detail; since = (Get-HealthUtcText $Since); acknowledged = $Acknowledged }
}

function Get-PortalAlerts {
    <#
    .SYNOPSIS Current alerts, critical first: triggered vCenter alarms, limits passed, failed backups, data out of date.
    .NOTES    A vCenter alarm about usage or connection on an object replaces the alert of the portal for the same thing.
    #>
    [CmdletBinding()]
    param([object[]] $Sites = @(Get-PortalSiteHealth -Detail), $Veeam = (Get-PortalVeeamHealth), $Limits = (Get-PortalHealthLimits))
    $out = [System.Collections.Generic.List[object]]::new()
    $level = { param($value, $warn, $crit) if ($value -ge $crit) { 'critical' } elseif ($value -ge $warn) { 'warning' } }
    foreach ($s in $Sites) {
        $c = [string]$s.site
        if ($s.failed) { $out.Add((New-HealthAlert critical vCenter $c collection $s.vcenter 'The portal cannot read this vCenter' $s.error)) }
        elseif ($s.stale -and -not $s.running) { $out.Add((New-HealthAlert warning vCenter $c stale $s.vcenter 'vCenter data is out of date' $(if ($s.collectedAt) { "Last collected $($s.collectedAt)" } else { 'Never collected' }) $s.collectedAt)) }
        if (-not $s.hasData) { continue }
        $h = Read-PortalJson -Path (Join-Path (Get-PortalPath -Name Inventory) "$c.health.json")
        $seen = @{}
        foreach ($a in @(Get-HV $h 'alarms' @())) {
            $sev = if ($a.status -eq 'red') { 'critical' } else { 'warning' }
            $out.Add((New-HealthAlert $sev vCenter $c "alarm:$($a.name)" $a.entity $a.name "vCenter alarm on $($a.entityType) $($a.entity)" $a.time ([bool]$a.acknowledged)))
            if ($a.name -match 'usage|space|connection|memory|cpu|snapshot') { $seen["$($a.entity)"] = "$($seen["$($a.entity)"]) $($a.name)".ToLowerInvariant() }
        }
        $has = { param($object, $pattern) "$($seen[$object])" -match $pattern }
        foreach ($x in @($s.hosts)) {
            if ($x.connectionState -ne 'Connected') { if (-not (& $has $x.name 'connection')) { $out.Add((New-HealthAlert critical vCenter $c connection $x.name 'Host is not connected' "State: $($x.connectionState)")) }; continue }
            if ($x.maintenance) { continue }
            foreach ($m in @(@('memory', 'memoryUsedGB', 'memoryGB', 'GB'), @('cpu', 'cpuUsedGHz', 'cpuGHz', 'GHz'))) {
                if (-not [double](Get-HV $x $m[2] 0) -or (& $has $x.name $m[0])) { continue }
                $pct = [math]::Round(100 * [double](Get-HV $x $m[1] 0) / [double]$x[$m[2]])
                $sev = & $level $pct $Limits.hostWarnPercent $Limits.hostCriticalPercent
                if ($sev) { $out.Add((New-HealthAlert $sev vCenter $c $m[0] $x.name "Host $(if ($m[0] -eq 'cpu') { 'CPU' } else { 'memory' }) at $pct %" "$($x[$m[1]]) of $($x[$m[2]]) $($m[3])")) }
            }
        }
        foreach ($d in @($s.datastores)) {
            if (-not $d.accessible) { $out.Add((New-HealthAlert critical vCenter $c access $d.name 'Datastore is not accessible')); continue }
            if ($d.maintenance -or -not [double]$d.capacityGB -or (& $has $d.name 'usage|space')) { continue }
            $free = [math]::Round(100 * [double]$d.freeGB / [double]$d.capacityGB)
            $sev = & $level (100 - $free) (100 - $Limits.datastoreWarnFreePercent) (100 - $Limits.datastoreCriticalFreePercent)
            if ($sev) { $out.Add((New-HealthAlert $sev vCenter $c space $d.name "Datastore with $free % free" "$($d.freeGB) of $($d.capacityGB) GB free")) }
        }
        foreach ($k in @($s.clusters)) { if ([int]$k.hosts -gt 1 -and $k.ha -eq $false) { $out.Add((New-HealthAlert warning vCenter $c ha $k.name 'Cluster without vSphere HA' "$($k.hosts) hosts")) } }
        $limit = (Get-Date).ToUniversalTime().AddDays(-$Limits.snapshotMaxDays)
        $old = @($s.vms | Where-Object { $t = ConvertTo-PortalUtc (Get-HV $_ 'oldestSnapshot'); $t -and $t -lt $limit } | Sort-Object { ConvertTo-PortalUtc $_.oldestSnapshot })
        if ($old.Count) {
            $names = (@($old | Select-Object -First 5 | ForEach-Object { $_.name }) -join ', ') + $(if ($old.Count -gt 5) { " and $($old.Count - 5) more" })
            $out.Add((New-HealthAlert warning vCenter $c snapshots 'snapshots' "$($old.Count) VM$(if ($old.Count -gt 1) { 's' }) with snapshots older than $($Limits.snapshotMaxDays) days" $names $old[0].oldestSnapshot))
        }
    }
    $v = $Veeam
    if ($v.state -eq 'Failed') { $out.Add((New-HealthAlert critical Veeam '' collection $v.server 'The portal cannot read the Veeam server' $v.error)) }
    if ($v.state -in 'Ok', 'Failed' -and $v.Contains('jobs')) {
        if ($v.state -eq 'Ok' -and $v.stale -and -not $v.running) { $out.Add((New-HealthAlert warning Veeam '' stale $v.server 'Veeam data is out of date' "Last collected $($v.collectedAt)" $v.collectedAt)) }
        foreach ($j in $v.jobs) {
            if (-not $j.enabled -or $j.lastResult -notin 'Failed', 'Warning') { continue }
            $out.Add((New-HealthAlert $(if ($j.lastResult -eq 'Failed') { 'critical' } else { 'warning' }) Veeam '' job $j.name $(if ($j.lastResult -eq 'Failed') { 'Backup job failed' } else { 'Backup job ended with warnings' }) $(if ([int]$j.vms) { "$($j.vms) object(s) in the job" } else { '' }) $j.lastRun))
        }
        foreach ($r in $v.repositories) {
            if (-not $r.available) { $out.Add((New-HealthAlert critical Veeam '' access $r.name 'Repository is not available')); continue }
            if ($r.extentOf -or -not [double](Get-HV $r 'totalBytes' 0) -or $null -eq (Get-HV $r 'freeBytes')) { continue }
            $free = [math]::Round(100 * [double]$r.freeBytes / [double]$r.totalBytes)
            $sev = & $level (100 - $free) (100 - $Limits.repositoryWarnFreePercent) (100 - $Limits.repositoryCriticalFreePercent)
            if ($sev) { $out.Add((New-HealthAlert $sev Veeam '' space $r.name "Repository with $free % free" "$([math]::Round($r.freeBytes / 1GB)) of $([math]::Round($r.totalBytes / 1GB)) GB free")) }
        }
        $exp = ConvertTo-PortalUtc (Get-HV $v.license 'expiresAt')
        if ($exp) {
            $days = [int][math]::Floor(($exp - (Get-Date).ToUniversalTime()).TotalDays)
            if ($days -lt 0) { $out.Add((New-HealthAlert critical Veeam '' license $v.server 'The Veeam license has expired' "Expired $($exp.ToString('yyyy-MM-dd'))")) }
            elseif ($days -le $Limits.licenseWarnDays) { $out.Add((New-HealthAlert warning Veeam '' license $v.server "The Veeam license expires in $days days" $exp.ToString('yyyy-MM-dd'))) }
        }
    }
    return @($out | Sort-Object { [int]$_.acknowledged }, { if ($_.severity -eq 'critical') { 0 } else { 1 } }, { $_.source }, { $_.site }, { $_.object })
}
#endregion

#region Requests -----------------------------------------------------------------------------------------------
function Get-PortalRequestIndex {
    <#
    .SYNOPSIS Small record of EVERY request (Get-PortalRequestList stops at 500), for counts and charts.
    .NOTES    Kept in memory for all the threads of the server: only new or changed files are read again.
    #>
    [CmdletBinding()] param()
    $folder = Get-PortalPath -Name Requests
    $key = "ssp.requests|$folder"
    $index = [AppDomain]::CurrentDomain.GetData($key)
    if (-not $index) { $index = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new(); [AppDomain]::CurrentDomain.SetData($key, $index) }
    $names = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($f in [System.IO.DirectoryInfo]::new($folder).EnumerateFiles('REQ-*.json')) {
        $null = $names.Add($f.Name)
        $e = $null
        if (-not $index.TryGetValue($f.Name, [ref]$e) -or $e.stamp -ne $f.LastWriteTimeUtc.Ticks) {
            try { $r = Read-PortalJson -Path $f.FullName } catch { continue }
            if (-not $r) { continue }
            $end = $null
            if ($r.status -in 'Succeeded', 'Failed') { $h = @(Get-HV $r 'history' @()) | Where-Object { $_.status -eq $r.status } | Select-Object -Last 1; $end = Get-HealthUtcText $(if ($h) { $h.ts } else { $r.updatedAt }) }
            $e = @{ stamp = $f.LastWriteTimeUtc.Ticks; id = [string]$r.id; itemId = [string]$r.itemId; itemName = [string]$r.itemName; status = [string]$r.status; site = [string](Get-HV $r 'site' ''); target = [string](Get-HV $r 'target' '')
                    username = [string]$r.requester.username; requester = [string](Get-HV $r.requester 'name' $r.requester.username); teams = @(Get-HV $r 'teams' @()); createdAt = Get-HealthUtcText $r.createdAt; updatedAt = Get-HealthUtcText $r.updatedAt; finishedAt = $end }
            $index[$f.Name] = $e
        }
        $e
    }
    foreach ($k in @($index.Keys)) { if (-not $names.Contains($k)) { $gone = $null; $null = $index.TryRemove($k, [ref]$gone) } }
}

function Get-PortalRequestOverview {
    <# Requests of the user, or of the teams of an Approver / Admin: finished in the last 14 days, running, waiting, recent. #>
    [CmdletBinding()] param([Parameter(Mandatory)] $User)
    $wide = Test-PortalInfrastructureAccess -User $User
    $all = @(Get-PortalRequestIndex)
    $mine = @($all | Where-Object { $_.username -eq $User.username })
    $list = @(if ($wide) { $all | Where-Object { Test-PortalTeamAccess -User $User -Teams $_.teams } } else { $mine })
    $row = { param($e) [ordered]@{ id = $e.id; itemName = $e.itemName; status = $e.status; site = $e.site; target = $e.target; requester = $e.requester; createdAt = $e.createdAt; updatedAt = $e.updatedAt } }
    $from = (Get-Date).ToUniversalTime().AddDays(-15).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $waiting = @(if ($wide) { $list | Where-Object { $_.status -eq 'PendingApproval' } | ForEach-Object { $q = Get-PortalRequest -Id $_.id; if ($q -and (Test-PortalCanApprove -Request $q -User $User)) { $_ } } })
    return [ordered]@{
        scope     = $(if ($wide) { 'all' } else { 'mine' })
        finished  = @($list | Where-Object { $_.finishedAt -and $_.finishedAt -ge $from } | ForEach-Object { [ordered]@{ at = $_.finishedAt; ok = ($_.status -eq 'Succeeded') } })
        running   = @($list | Where-Object { $_.status -in 'Queued', 'Dispatched', 'Running' } | Sort-Object { $_.createdAt } | ForEach-Object { & $row $_ })
        approvals = @($waiting | Sort-Object { $_.createdAt } | ForEach-Object { & $row $_ })
        recent    = @($list | Sort-Object { $_.updatedAt } -Descending | Select-Object -First 6 | ForEach-Object { & $row $_ })
        frequent  = @($mine | Group-Object { $_.itemId } | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object { $last = $_.Group | Sort-Object { $_.createdAt } | Select-Object -Last 1; [ordered]@{ itemId = $last.itemId; itemName = $last.itemName; count = $_.Count } })
    }
}

function Get-PortalOverview {
    <# Home. "infrastructure" is $null for a user who may not see it. #>
    [CmdletBinding()] param([Parameter(Mandatory)] $User)
    $o = [ordered]@{ generatedAt = (Get-HealthUtcText (Get-Date)); requests = (Get-PortalRequestOverview -User $User); infrastructure = $null }
    if (Test-PortalInfrastructureAccess -User $User) {
        $sites = @(Get-PortalSiteHealth -Detail); $v = Get-PortalVeeamHealth
        $alerts = @(Get-PortalAlerts -Sites $sites -Veeam $v)
        foreach ($s in $sites) { foreach ($k in 'clusters', 'hosts', 'datastores', 'vms', 'history') { $s.Remove($k) } }
        $veeam = [ordered]@{}; foreach ($k in 'state', 'server', 'error', 'collectedAt', 'stale', 'version', 'license') { if ($v.Contains($k)) { $veeam[$k] = $v[$k] } }
        if ($v.Contains('jobs')) {
            $on = @($v.jobs | Where-Object { $_.enabled }); $rep = @($v.repositories | Where-Object { -not $_.extentOf })
            $veeam['jobs'] = [ordered]@{ total = $on.Count; success = @($on | Where-Object { $_.lastResult -eq 'Success' }).Count; warning = @($on | Where-Object { $_.lastResult -eq 'Warning' }).Count; failed = @($on | Where-Object { $_.lastResult -eq 'Failed' }).Count }
            $veeam['repositories'] = [ordered]@{ total = $rep.Count; freeBytes = [int64](($rep | ForEach-Object { [int64](Get-HV $_ 'freeBytes' 0) } | Measure-Object -Sum).Sum); totalBytes = [int64](($rep | ForEach-Object { [int64](Get-HV $_ 'totalBytes' 0) } | Measure-Object -Sum).Sum) }
        }
        $active = @($alerts | Where-Object { -not $_.acknowledged })
        $o.infrastructure = [ordered]@{ sites = $sites; veeam = $veeam; alerts = [ordered]@{ critical = @($active | Where-Object severity -eq 'critical').Count; warning = @($active | Where-Object severity -eq 'warning').Count; items = @($active | Select-Object -First 6) } }
    }
    return $o
}
#endregion

Export-ModuleMember -Function Get-PortalHealthLimits, Test-PortalInfrastructureAccess, Get-PortalSiteHealth, Get-PortalVeeamHealth, Get-PortalVeeamStatusPath, Start-PortalVeeamRefresh, Get-PortalAlerts,
    Get-PortalRequestIndex, Get-PortalRequestOverview, Get-PortalOverview
