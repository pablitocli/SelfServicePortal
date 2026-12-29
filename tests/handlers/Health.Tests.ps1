#Requires -Version 7.2
<#
.SYNOPSIS Offline tests of the infrastructure data: vCenter collector (Get-View stubs), Veeam collector (Veeam stubs), alerts, access and request summary.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Infrastructure health and alerts'
foreach ($m in 'modules/Portal.Sites.psm1', 'modules/Portal.Jobs.psm1', 'modules/Portal.Migration.psm1', 'modules/Portal.Health.psm1', 'automation/lib/Portal.Vsphere.psm1', 'automation/lib/Portal.MigrationOps.psm1') {
    Import-Module (Join-Path $global:SspHandlerTestRoot $m) -Force -Global -DisableNameChecking
}
$hCfgPath = Join-Path $global:SspHandlerTestRoot 'config/portal.config.json'
$hCfgBackup = Get-Content -LiteralPath $hCfgPath -Raw
$inv = Get-PortalPath -Name Inventory; $reqDir = Get-PortalPath -Name Requests
Remove-Item (Join-Path $inv 'HX1*'), (Join-Path $inv 'veeam.json*'), (Join-Path $reqDir 'REQ-*') -ErrorAction SilentlyContinue
Update-PortalConfig -Mutate { param($c) $s = New-TestSite -Code 'HX1'; $s.vcenter = 'vc-hx1.test.local'; $s.enabled = $true; $c['sites'] = @($s) }

#region vCenter collector
$now = (Get-Date).ToUniversalTime()
$o = { param($h) [pscustomobject]$h }
$hv = { param($id, $parent, $state, $maint, $cpu, $mem) & $o @{ MoRef = "HostSystem-host-$id"; Name = "esx$id"; Parent = $parent; OverallStatus = 'green'; Runtime = (& $o @{ ConnectionState = $state; InMaintenanceMode = $maint }); Config = (& $o @{ Product = (& $o @{ Version = '8.0.3'; Build = '1' }) })
    Summary = (& $o @{ Hardware = (& $o @{ CpuMhz = 2500; NumCpuCores = 40; MemorySize = 512GB; Model = 'M' }); QuickStats = (& $o @{ OverallCpuUsage = $cpu; OverallMemoryUsage = $mem; Uptime = 864000 }) }) } }
$vm = { param($id, $name, $power, $tools, $snap) & $o @{ MoRef = "VirtualMachine-vm-$id"; Name = $name; OverallStatus = 'green'; Snapshot = $snap; Runtime = (& $o @{ Host = 'HostSystem-host-1'; PowerState = $power }); Guest = (& $o @{ ToolsRunningStatus = $tools; IpAddress = '192.0.2.10' })
    Config = (& $o @{ Template = $false; GuestFullName = 'Windows'; Hardware = (& $o @{ NumCPU = 4; MemoryMB = 8192 }) }); Summary = (& $o @{ Storage = (& $o @{ Committed = 100GB }) }) } }
$snap = & $o @{ RootSnapshotList = @(& $o @{ CreateTime = $now.AddDays(-20); ChildSnapshotList = @(& $o @{ CreateTime = $now.AddDays(-1); ChildSnapshotList = $null }) }) }
$ds = { param($id, $name, $cap, $free, $ok) & $o @{ MoRef = "Datastore-ds-$id"; Name = $name; OverallStatus = 'green'; Summary = (& $o @{ Type = 'VMFS'; Capacity = $cap * 1GB; FreeSpace = $free * 1GB; Accessible = $ok; MaintenanceMode = 'normal' }) } }
$global:HxViews = @{
    ClusterComputeResource = @(& $o @{ MoRef = 'ClusterComputeResource-domain-c1'; Name = 'CL1'; Host = @('a', 'b', 'c'); OverallStatus = 'yellow'; Summary = $null; ConfigurationEx = (& $o @{ DasConfig = (& $o @{ Enabled = $false }); DrsConfig = (& $o @{ Enabled = $true }) }) })
    HostSystem = @((& $hv 1 'ClusterComputeResource-domain-c1' 'Connected' $false 50000 (512 * 1024 * 0.96)), (& $hv 2 'ClusterComputeResource-domain-c1' 'NotResponding' $false 0 0), (& $hv 3 'ClusterComputeResource-domain-c1' 'Connected' $true 99000 1024))
    Datastore = @((& $ds 1 'DS-OK' 1000 500 $true), (& $ds 2 'DS-LOW' 1000 150 $true), (& $ds 3 'DS-FULL' 1000 20 $true), (& $ds 4 'DS-GONE' 1000 500 $false))
    VirtualMachine = @((& $vm 1 'APP01' 'PoweredOn' 'guestToolsRunning' $snap), (& $vm 2 'APP02' 'PoweredOn' 'guestToolsNotRunning' $null), (& $vm 3 'APP03' 'PoweredOff' $null $null))
    Network = @(1, 2)
}
$global:HxAlarmFail = $false
function global:Get-View {
    param($Server, [string] $ViewType, $Id, $Property)
    if ($ViewType) { return @($global:HxViews[$ViewType]) }
    if ("$Id" -eq 'Folder-group-d1') {
        if ($global:HxAlarmFail) { throw 'No permission.' }
        return [pscustomobject]@{ TriggeredAlarmState = @(
            [pscustomobject]@{ Alarm = 'Alarm-alarm-7'; Entity = 'Datastore-ds-3'; OverallStatus = 'red'; Time = [datetime]::UtcNow.AddHours(-2); Acknowledged = $false }
            [pscustomobject]@{ Alarm = 'Alarm-alarm-9'; Entity = 'ResourcePool-resgroup-5'; OverallStatus = 'yellow'; Time = [datetime]::UtcNow; Acknowledged = $true }) }
    }
    if (@($Id)[0] -like 'Alarm-*') { return @([pscustomobject]@{ MoRef = 'Alarm-alarm-7'; Info = [pscustomobject]@{ Name = 'Datastore usage on disk' } }, [pscustomobject]@{ MoRef = 'Alarm-alarm-9'; Info = [pscustomobject]@{ Name = 'Pool alarm' } }) }
    return [pscustomobject]@{ MoRef = "$Id"; Name = 'Pool A' }
}
$srv = & $o @{ Name = 'vc'; Version = '8.0.3'; Build = '24'; ExtensionData = (& $o @{ Content = (& $o @{ RootFolder = 'Folder-group-d1' }) }) }
$h = Get-PortalVsphereHealth -Server $srv
$h1 = $h.hosts[0]; $v1 = $h.vms[0]
Assert-Test -Name 'vCenter: use of a host in GHz and GB, uptime, cluster' -Condition ($h1.cpuGHz -eq 100 -and $h1.cpuUsedGHz -eq 50 -and $h1.memoryGB -eq 512 -and $h1.memoryUsedGB -eq 492 -and $h1.uptimeDays -eq 10 -and $h1.cluster -eq 'CL1') -Detail ($h1 | ConvertTo-Json -Compress)
Assert-Test -Name 'vCenter: a cluster sums its connected hosts; HA and DRS state' -Condition ($h.clusters[0].hosts -eq 3 -and $h.clusters[0].cpuGHz -eq 200 -and $h.clusters[0].ha -eq $false -and $h.clusters[0].drs -and $h.clusters[0].vms -eq 3)
Assert-Test -Name 'vCenter: VM with nested snapshots, IP address and VMware Tools' -Condition ($v1.snapshots -eq 2 -and [datetime]$v1.oldestSnapshot -lt $now.AddDays(-19) -and $v1.ip -eq '192.0.2.10' -and $v1.toolsRunning -and -not $h.vms[1].toolsRunning -and $v1.host -eq 'esx1')
Assert-Test -Name 'vCenter: triggered alarms with the name of the alarm and of the object' -Condition ($h.alarms.Count -eq 2 -and $h.alarms[0].name -eq 'Datastore usage on disk' -and $h.alarms[0].entity -eq 'DS-FULL' -and $h.alarms[1].entity -eq 'Pool A' -and $h.alarms[1].acknowledged)
$global:HxAlarmFail = $true; $hf = Get-PortalVsphereHealth -Server $srv
Assert-Test -Name 'vCenter: without permission on alarms the rest is collected, with a warning' -Condition ($hf.hosts.Count -eq 3 -and $hf.alarms.Count -eq 0 -and "$($hf.warnings)" -match 'Alarms: No permission')
$empty = $global:HxViews; $global:HxViews = @{}; $he = Get-PortalVsphereHealth -Server $srv; $global:HxViews = $empty
Assert-Test -Name 'vCenter: an empty vCenter does not fail' -Condition ($he.hosts.Count -eq 0 -and $he.vms.Count -eq 0)
#endregion

#region Alerts of vCenter
Write-PortalJson -Path (Join-Path $inv 'HX1.json') -Value ([ordered]@{ collectedAt = (Get-PortalTimestamp) })
Write-PortalJson -Path (Join-Path $inv 'HX1.status.json') -Value ([ordered]@{ state = 'Succeeded'; pid = 0 })
Write-PortalJson -Path (Join-Path $inv 'HX1.health.json') -Value $h
$al = @(Get-PortalAlerts); $find = { param($obj, $kind) ,@($al | Where-Object { $_.object -eq $obj -and $_.id -match "\|$kind" }) }
Assert-Test -Name 'Alerts: host not connected and host memory at 96 % are critical' -Condition ((& $find 'esx2' 'connection')[0].severity -eq 'critical' -and (& $find 'esx1' 'memory')[0].severity -eq 'critical' -and (& $find 'esx1' 'memory')[0].title -match '96 %')
Assert-Test -Name 'Alerts: a host in maintenance raises nothing' -Condition (@($al | Where-Object object -eq 'esx3').Count -eq 0)
Assert-Test -Name 'Alerts: datastore 15 % free = warning, not accessible = critical, 50 % free = nothing' -Condition ((& $find 'DS-LOW' 'space')[0].severity -eq 'warning' -and (& $find 'DS-GONE' 'access')[0].severity -eq 'critical' -and @($al | Where-Object object -eq 'DS-OK').Count -eq 0)
Assert-Test -Name 'Alerts: the vCenter alarm replaces the alert of the portal for the same datastore' -Condition (@($al | Where-Object object -eq 'DS-FULL').Count -eq 1 -and (& $find 'DS-FULL' 'alarm')[0].severity -eq 'critical')
Assert-Test -Name 'Alerts: cluster without HA and old snapshots' -Condition ((& $find 'CL1' 'ha').Count -eq 1 -and (& $find 'snapshots' 'snapshots')[0].detail -eq 'APP01')
Assert-Test -Name 'Alerts: critical first, acknowledged last' -Condition ($al[0].severity -eq 'critical' -and $al[-1].acknowledged)
Update-PortalConfig -Mutate { param($c) $c['health'] = @{ datastoreWarnFreePercent = 5; datastoreCriticalFreePercent = 1; snapshotMaxDays = 30 } }
$al = @(Get-PortalAlerts)
Assert-Test -Name 'Alerts: the limits of the configuration are used, the missing ones take the default' -Condition (-not (& $find 'DS-LOW' 'space') -and -not (& $find 'snapshots' 'snapshots') -and (Get-PortalHealthLimits).hostCriticalPercent -eq 95)
Write-PortalJson -Path (Join-Path $inv 'HX1.status.json') -Value ([ordered]@{ state = 'Failed'; pid = 0; error = 'Login failed' })
$al = @(Get-PortalAlerts)
Assert-Test -Name 'Alerts: a vCenter that cannot be read is critical and the last data stays' -Condition ((& $find 'vc-hx1.test.local' 'collection')[0].detail -eq 'Login failed' -and (Get-PortalSiteHealth).totals.hosts -eq 3)
#endregion

#region Veeam
Assert-Test -Name 'Veeam: not configured = no alert' -Condition ((Get-PortalVeeamHealth).state -eq 'NotConfigured' -and -not (Start-PortalVeeamRefresh) -and -not @(Get-PortalAlerts | Where-Object source -eq 'Veeam'))
$mk = { param($name, $result, $on) $j = & $o @{ Name = $name; JobType = 'Backup'; IsScheduleEnabled = $on; LatestRunLocal = (Get-Date).AddHours(-3); LastResult = $result }; $j | Add-Member -MemberType ScriptMethod -Name GetObjectsInJob -Value { @([pscustomobject]@{ Name = 'APP01'; Type = 'Include'; Location = 'vc\APP01' }) }; $j }
$global:HxJobs = @((& $mk 'Daily' 'Failed' $true), (& $mk 'Weekly' 'Warning' $true), (& $mk 'Old' 'Failed' $false), (& $mk 'Good' 'Success' $true))
function global:Get-VBRJob { $global:HxJobs }
function global:Get-VBRServerSession { [pscustomobject]@{ Server = 'vbr'; Port = 9392; User = 'u' } }
function global:Get-VBRBackupServerInfo { [pscustomobject]@{ Build = '12.3.1.1139' } }
function global:Get-VBRInstalledLicense { [pscustomobject]@{ Edition = 'EnterprisePlus'; Type = 'Rental'; Status = 'Valid'; ExpirationDate = (Get-Date).AddDays(10); InstanceLicenseSummary = $null } }
function global:Get-VBRBackupRepository { param([switch] $ScaleOut) if ($ScaleOut) { return }; [pscustomobject]@{ Name = 'REPO1'; Type = 'WinLocal'; Path = 'D:\'; Host = $null; IsUnavailable = $false; FreeSpace = 50GB; TotalSpace = 1000GB } }
function global:Get-VBRViProxy { }
function global:Get-VBRServer { }
function global:Get-VBRBackupSession {
    [pscustomobject]@{ JobName = 'Daily'; JobType = 'Backup'; Result = 'Failed'; State = 'Stopped'; CreationTime = (Get-Date).AddHours(-3); EndTime = (Get-Date).AddHours(-2) }
    [pscustomobject]@{ JobName = 'Good'; JobType = 'Backup'; Result = 'None'; State = 'Working'; CreationTime = (Get-Date).AddMinutes(-5); EndTime = [datetime]'1900-01-01' }
    [pscustomobject]@{ JobName = 'Daily'; JobType = 'Backup'; Result = 'Success'; State = 'Stopped'; CreationTime = (Get-Date).AddDays(-30); EndTime = (Get-Date).AddDays(-30) }
}
$vs = Get-MigVeeamStatus
Assert-Test -Name 'Veeam: sessions of the last 7 days, newest first; a running one has no end' -Condition ($vs.sessions.Count -eq 2 -and $vs.sessions[0].job -eq 'Good' -and $null -eq $vs.sessions[0].end -and $vs.sessions[1].result -eq 'Failed') -Detail ($vs.sessions | ConvertTo-Json -Compress)
Update-PortalConfig -Mutate { param($c) if (-not $c.Contains('operations')) { $c['operations'] = [ordered]@{} }; $c.operations['migration'] = Get-PortalMigrationDefaults; $c.operations.migration.veeam.server = 'vbr.test.local' }
Assert-Test -Name 'Veeam: configured and never read = pending' -Condition ((Get-PortalVeeamHealth).state -eq 'Pending')
$vs['configuredServer'] = 'vbr.test.local'; Write-PortalJson -Path (Get-PortalVeeamStatusPath) -Value $vs
$v = Get-PortalVeeamHealth; $al = @(Get-PortalAlerts | Where-Object source -eq 'Veeam')
Assert-Test -Name 'Veeam alerts: failed job critical, warning job, 5 % free repository critical, license near its end; a disabled job never' -Condition ($v.state -eq 'Ok' -and (& $find 'Daily' 'job')[0].severity -eq 'critical' -and (& $find 'Weekly' 'job')[0].severity -eq 'warning' -and
    -not (& $find 'Old' 'job') -and (& $find 'REPO1' 'space')[0].severity -eq 'critical' -and @($al | Where-Object { $_.id -match 'license' }).Count -eq 1) -Detail ($al | ConvertTo-Json -Compress)
Update-PortalConfig -Mutate { param($c) $c.operations.migration.veeam.server = 'other.test.local' }
Assert-Test -Name 'Veeam: data of the previous server is not shown for a new one' -Condition ((Get-PortalVeeamHealth).state -eq 'Pending')
if (-not $IsWindows) {
    $null = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $global:SspHandlerTestRoot 'automation/Update-VeeamStatus.ps1') 2>&1
    Assert-Test -Name 'Veeam (Linux): the collector ends well and the state is Unsupported' -Condition ($LASTEXITCODE -eq 0 -and (Get-PortalVeeamHealth).state -eq 'Unsupported')
}
#endregion

#region Requests and access
$mkReq = { param($n, $user, $status, $days, $teams) $t = $now.AddDays(-$days).ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-PortalJson -Path (Join-Path $reqDir "REQ-20261201-$('{0:D6}' -f $n).json") -Value ([ordered]@{ id = "REQ-20261201-$('{0:D6}' -f $n)"; itemId = 'vm-power'; itemName = 'VM power action'; status = $status; site = 'HX1'; target = 'APP01'; requester = @{ username = $user; name = $user }; teams = $teams
        approval = @{ required = $true; approverRoles = @('Approver', 'Admin') }; execution = @{}; createdAt = $t; updatedAt = $t; history = @(@{ ts = $t; status = $status; actor = 'x' }) }) }
1..520 | ForEach-Object { & $mkReq $_ 'ana' $(if ($_ % 10) { 'Succeeded' } else { 'Failed' }) 1 @('infrastructure') }
& $mkReq 601 'ana' 'PendingApproval' 0 @('infrastructure'); & $mkReq 602 'eva' 'Running' 0 @('cloud'); & $mkReq 603 'ana' 'Succeeded' 40 @('infrastructure')
$ana = @{ username = 'ana'; roles = @('Requester'); teams = @('infrastructure') }; $apr = @{ username = 'apr'; roles = @('Requester', 'Approver'); teams = @('infrastructure') }; $adm = @{ username = 'adm'; roles = @('Requester', 'Approver', 'Admin'); teams = @() }
$oa = Get-PortalOverview -User $ana; $op = Get-PortalOverview -User $apr; $od = Get-PortalOverview -User $adm
Assert-Test -Name 'Home: every finished request is counted (more than 500), older than 14 days not' -Condition ($oa.requests.finished.Count -eq 520 -and @($oa.requests.finished | Where-Object { -not $_.ok }).Count -eq 52) -Detail "$($oa.requests.finished.Count)"
Assert-Test -Name 'Home: a requester gets own requests only and no infrastructure' -Condition ($null -eq $oa.infrastructure -and $oa.requests.scope -eq 'mine' -and $oa.requests.approvals.Count -eq 0 -and $oa.requests.running.Count -eq 0)
Assert-Test -Name 'Home: an approver gets the requests of the team, what to decide and the infrastructure' -Condition ($op.requests.approvals.Count -eq 1 -and $op.requests.running.Count -eq 0 -and $op.infrastructure.sites.Count -eq 1 -and $op.infrastructure.alerts.critical -gt 0)
Assert-Test -Name 'Home: an administrator gets every team; the objects are not in the answer' -Condition ($od.requests.running.Count -eq 1 -and -not $od.infrastructure.sites[0].Contains('vms'))
& $mkReq 602 'eva' 'Succeeded' 0 @('cloud'); (Get-Item (Join-Path $reqDir 'REQ-20261201-000602.json')).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(5); Remove-Item (Join-Path $reqDir 'REQ-20261201-000001.json')
$od2 = Get-PortalOverview -User $adm
Assert-Test -Name 'Home: a changed file is read again and a deleted one leaves the counts' -Condition ($od2.requests.running.Count -eq 0 -and $od2.requests.finished.Count -eq 520) -Detail "$($od2.requests.finished.Count)"
#endregion

Remove-Item (Join-Path $inv 'HX1*'), (Join-Path $inv 'veeam.json*'), (Join-Path $reqDir 'REQ-*') -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText($hCfgPath, $hCfgBackup)
foreach ($f in 'Get-View', 'Get-VBRJob', 'Get-VBRServerSession', 'Get-VBRBackupServerInfo', 'Get-VBRInstalledLicense', 'Get-VBRBackupRepository', 'Get-VBRViProxy', 'Get-VBRServer', 'Get-VBRBackupSession') { Remove-Item "function:global:$f" -ErrorAction SilentlyContinue }
