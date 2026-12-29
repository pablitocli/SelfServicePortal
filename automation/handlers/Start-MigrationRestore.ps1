#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 8 - restore the wave from the restore points of the final sync to the target site.
    Recovery mode (Mode = FixNetworks) - put the NICs of already-restored VMs on the right port groups (no Veeam).
.DESCRIPTION
    Restore (two-phase with "Validate": every lookup runs and the plan is shown, nothing is restored):
      * each VM's newest restore point must be newer than its shutdown recorded by the final sync;
      * no VM with the same name in the target site (re-checked here: the pre-flight was days ago);
      * port groups: every source network of every VM must map to an existing target port group (map lines
        "source network=target port group", then the default port group, then the same name) - an unmapped network
        stops the run before anything is restored;
      * Veeam restores through an ESXi host of the chosen cluster that Veeam knows (name / short name / vmkernel IP),
        into the cluster's resource pool when Veeam lists one (else the host root pool, DRS places the VM), on the
        member of the datastore cluster with the most free space after the VMs already planned (+ headroom);
      * a restored VM is powered on only when its source is confirmed OFF right now;
      * after the restores every NIC is checked and, when needed, set on its mapped port group (Set-NetworkAdapter, or
        the vSphere API when PowerCLI fails with _connectionId); the network check requires every NIC on its mapped
        port group and connected;
      * only VMs that restored and passed the network check get their source renamed (renamePrefix + name; inventory
        name only, re-checked for collisions right before) - the job is disabled (and verified, with the Veeam 13
        schedule fallback) when everything succeeded, or as chosen.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [ValidateSet('Restore', 'FixNetworks')] [string] $Mode = 'Restore',
    [string] $Cluster,
    [string] $DatastoreCluster,
    [string] $DefaultPortGroup,
    [string] $PortGroupMap,
    [bool] $PowerOn = $true,
    [bool] $RenameSource = $true,
    [ValidateSet('IfAllOk', 'Never', 'Always')] [string] $DisableJob = 'IfAllOk',
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step $(if ($Mode -eq 'FixNetworks') { 'fix-network' } else { 'restore' }) -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$target = $Context.VIServer

# ---------------------------------------------------------------- shared: port-group mapping
$map = [ordered]@{}
foreach ($line in @("$PortGroupMap" -split "\r?\n")) {
    $l = ($line -replace '#.*$', '').Trim()
    if (-not $l) { continue }
    if ($l -notmatch '^(.+?)\s*=\s*(.+)$') { throw "Port group map: '$l' is not 'source network=target port group'." }
    $map[$Matches[1].Trim()] = $Matches[2].Trim()
}
$pgs = @(Get-MigPortGroups -Server $target)
if (-not $pgs.Count) { throw "No port group was found in the target site $Site." }
$pgNames = @($pgs.Name)
foreach ($k in $map.Keys) { if ($pgNames -cnotcontains $map[$k]) { throw "Port group map: '$($map[$k])' does not exist in $Site." } }
if ($DefaultPortGroup -and $pgNames -cnotcontains $DefaultPortGroup) { throw "Default port group '$DefaultPortGroup' does not exist in $Site." }
function Get-TargetPg([string] $SourceNet) {
    if ($map.Contains($SourceNet)) { return $map[$SourceNet] }
    if ($DefaultPortGroup) { return $DefaultPortGroup }
    if ($pgNames -ccontains $SourceNet) { return $SourceNet }
    return $null
}
function Set-VmNics($TargetVm, $SrcNics, [bool] $WhatIfOnly) {
    <# Puts every NIC of a restored VM on the port group its source NIC maps to. Returns one row per NIC. #>
    $out = @()
    $i = 0
    foreach ($nic in @(Get-NetworkAdapter -VM $TargetVm -Server $target -ErrorAction Stop)) {
        $src = $SrcNics | Where-Object { $_.MacAddress -and [string]$_.MacAddress -ieq [string]$nic.MacAddress } | Select-Object -First 1
        if (-not $src) { $src = $SrcNics | Where-Object { $_.Name -eq $nic.Name } | Select-Object -First 1 }
        if (-not $src -and $i -lt @($SrcNics).Count) { $src = @($SrcNics)[$i] }
        $i++
        $row = [ordered]@{ Nic = [string]$nic.Name; SourceNetwork = $(if ($src) { [string]$src.NetworkName } else { '' }); Current = [string]$nic.NetworkName; Target = ''; Action = '' }
        if (-not $src) { $row.Action = 'NoSourceNic'; $out += $row; continue }
        $want = Get-TargetPg $row.SourceNetwork
        $row.Target = [string]$want
        if (-not $want) { $row.Action = 'NoMapping' }
        elseif ($row.Current -ceq $want) { $row.Action = 'AlreadyOk' }
        elseif ($WhatIfOnly) { $row.Action = 'WouldSet' }
        else {
            try { $how = Set-MigNicPortGroup -Server $target -Vm $TargetVm -Nic $nic -PortGroupName $want; $row.Action = "Set ($how)" }
            catch { $row.Action = "Failed: $($_.Exception.Message)" }
        }
        $out += $row
    }
    return $out
}
function Test-VmNetwork([string] $Name, $SrcNics) {
    <# '' when every NIC of the restored VM is on its mapped port group (and connected when the VM is on), else the problems. #>
    $vm = $null
    for ($t = 1; $t -le 3 -and -not $vm; $t++) { $vm = @(Find-MigVm -Server $target -Name $Name) | Select-Object -First 1; if (-not $vm) { Start-Sleep -Seconds 10 } }
    if (-not $vm) { return 'VM not found in the target site - could not verify' }
    $nics = @(Get-NetworkAdapter -VM $vm -Server $target -ErrorAction SilentlyContinue)
    if (-not $nics.Count) { return 'NO NICs on the restored VM' }
    $bad = @()
    $i = 0
    foreach ($n in $nics) {
        $src = $SrcNics | Where-Object { [string]$_.MacAddress -ieq [string]$n.MacAddress } | Select-Object -First 1
        if (-not $src -and $i -lt @($SrcNics).Count) { $src = @($SrcNics)[$i] }
        $i++
        $want = if ($src) { Get-TargetPg ([string]$src.NetworkName) } else { $null }
        if (-not $n.NetworkName -or $pgNames -cnotcontains [string]$n.NetworkName) { $bad += "$($n.Name) is on NO valid port group (now '$($n.NetworkName)')" }
        elseif ($want -and [string]$n.NetworkName -cne $want) { $bad += "$($n.Name) is on '$($n.NetworkName)', mapped to '$want'" }
        elseif ([string]$vm.PowerState -eq 'PoweredOn' -and -not $n.ConnectionState.Connected) { $bad += "$($n.Name) ($($n.NetworkName)) is not connected" }
    }
    return ($bad -join '; ')
}

$sessions = $null
$rows = [System.Collections.Generic.List[object]]::new()
$warn = [System.Collections.Generic.List[string]]::new()
$jobState = ''
try {
    $sessions = Connect-MigSites -Job $job -Codes @($pre.vms | ForEach-Object { $_.site } | Select-Object -Unique)

    # ================================================================= FixNetworks (recovery, no Veeam)
    if ($Mode -eq 'FixNetworks') {
        $res = Get-MigFacts -Job $job -Step 'restore'
        foreach ($v in @($pre.vms)) {
            $row = [ordered]@{ VMName = $v.name; Status = 'OK'; Nics = ''; Detail = '' }
            try {
                $tv = $null
                $rv = if ($res) { @($res.vms) | Where-Object { $_.name -eq $v.name } | Select-Object -First 1 } else { $null }
                $tv = @(Find-MigVm -Server $target -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $v.name)
                if ($tv.Count -ne 1) { throw $(if ($tv.Count) { "more than one VM named '$($v.name)' in $Site" } else { "not found in $Site" }) }
                if (-not $sessions.Contains($v.site)) { throw "source site $($v.site) did not answer" }
                $sv = @(Find-MigVm -Server $sessions[$v.site] -Id $v.id) | Select-Object -First 1
                if (-not $sv) { throw "the source VM (id $($v.id)) was not found in $($v.site)" }
                $srcNics = @(Get-NetworkAdapter -VM $sv -Server $sessions[$v.site])
                $unmapped = @($srcNics | Where-Object { -not (Get-TargetPg ([string]$_.NetworkName)) } | ForEach-Object NetworkName | Select-Object -Unique)
                if ($unmapped.Count) { throw "no target port group for source network(s): $($unmapped -join ', ') (add map lines or a default)" }
                $nr = @(Set-VmNics -TargetVm $tv[0] -SrcNics $srcNics -WhatIfOnly $DryRun)
                $row.Nics = (@($nr | ForEach-Object { "$($_.Nic): $($_.Current) -> $($_.Target) [$($_.Action)]" }) -join '; ')
                if (@($nr | Where-Object { $_.Action -like 'Failed*' -or $_.Action -in 'NoMapping', 'NoSourceNic' }).Count) { $row.Status = 'FAIL' }
                elseif (-not $DryRun) { $chk = Test-VmNetwork -Name $v.name -SrcNics $srcNics; if ($chk) { $row.Status = 'FAIL'; $row.Detail = $chk } else { $row.Detail = 'network check OK' } }
            }
            catch { $row.Status = 'FAIL'; $row.Detail = $_.Exception.Message }
            $rows.Add($row)
            Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } else { 'OK' }) "$($v.name): $($row.Nics) $($row.Detail)"
        }
        $verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
        $files = Write-MigReport -Job $job -Title 'Migration port group fix' -FileName 'migration-fix-network' -Summary ([ordered]@{ VMs = $rows.Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
            (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'Status', 'Nics', 'Detail')))
        Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = "$(@($rows | Where-Object Status -eq 'OK').Count) of $($rows.Count) VM(s) on the right port groups" })
        return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Nics) $($_.Detail)" }); Report = $files[0].name }
    }

    # ================================================================= Restore
    if (-not $Cluster -or -not $DatastoreCluster) { throw 'Choose the target cluster and datastore cluster.' }
    $bj = Get-MigFacts -Job $job -Step 'backup-job' -Required
    $fs = Get-MigFacts -Job $job -Step 'final-sync' -Required
    Connect-MigVeeam -Job $job
    $vj = Get-MigVeeamJob -Name ([string]$bj.jobName)
    if (-not $vj) { throw "The backup job '$($bj.jobName)' does not exist in Veeam any more." }
    $rps = @(Get-MigLatestRestorePoints -VbrJob $vj)

    # Destination in Veeam: the target vCenter (for its network list); restores go through one of its ESXi hosts.
    $siteCfg = Get-PortalSite -Code $Site
    $vbrVcs = @(Get-VBRServer -Type VC -ErrorAction Stop)
    $dstName = [string]$set.veeam.targetServerName
    $vbrDst = if ($dstName) { $vbrVcs | Where-Object { [string]$_.Name -ieq $dstName } | Select-Object -First 1 } else { $null }
    if ($dstName -and -not $vbrDst) { throw "Veeam has no vCenter registered as '$dstName' (Admin > Migration > Veeam target name). Veeam lists: $(@($vbrVcs.Name) -join ', ')" }
    if (-not $vbrDst) {
        $ips = @(try { [System.Net.Dns]::GetHostAddresses([string]$siteCfg.vcenter) | ForEach-Object IPAddressToString } catch { @() })
        $vbrDst = $vbrVcs | Where-Object { [string]$_.Name -ieq [string]$siteCfg.vcenter -or $ips -contains [string]$_.Name -or (Get-MigShortName $_.Name) -eq (Get-MigShortName $siteCfg.vcenter) } | Select-Object -First 1
    }
    if (-not $vbrDst) { throw "The target vCenter $($siteCfg.vcenter) is not registered in Veeam under that name or IP: set 'Veeam target name' in Admin > Migration. Veeam lists: $(@($vbrVcs.Name) -join ', ')" }

    $cl = @(Get-Cluster -Server $target -ErrorAction Stop | Where-Object { [string]$_.Name -ceq $Cluster })
    if ($cl.Count -ne 1) { throw "Cluster '$Cluster' was not found in $Site." }
    $hosts = @(Get-VMHost -Location $cl[0] -Server $target | Where-Object { "$($_.ConnectionState)" -eq 'Connected' } | Sort-Object Name)
    if (-not $hosts.Count) { throw "Cluster '$Cluster' has no connected host." }
    $vbrHosts = @(Get-VBRServer -Type ESXi -ErrorAction Stop)
    function Find-VbrHost($VmHosts) {
        foreach ($h in $VmHosts) {
            $short = Get-MigShortName $h.Name
            $ips = @(@(try { [System.Net.Dns]::GetHostAddresses([string]$h.Name) | ForEach-Object IPAddressToString } catch { @() }) + @(Get-VMHostNetworkAdapter -VMHost $h -VMKernel -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.IP }))
            $hit = $vbrHosts | Where-Object { $vn = [string]$_.Name; ($vn -ieq $h.Name) -or ($vn -notmatch '^\d+\.\d+\.\d+\.\d+$' -and (Get-MigShortName $vn) -eq $short) -or ($ips -contains $vn) } | Select-Object -First 1
            if ($hit) { return [pscustomobject]@{ VbrHost = $hit; VmHost = $h } }
        }
        return $null
    }
    $esx = Find-VbrHost $hosts
    if (-not $esx) { throw "Veeam does not know any connected ESXi host of '$Cluster' ($(@($hosts.Name) -join ', ')); Veeam lists: $(@($vbrHosts.Name) -join ', ')" }
    Write-MigLog "Restore host: $($esx.VmHost.Name) (Veeam: $($esx.VbrHost.Name))"
    $rpool = $null
    $pools = @(Find-VBRViResourcePool -Server $esx.VbrHost -ErrorAction SilentlyContinue)
    $hostNames = @([string]$esx.VbrHost.Name, [string]$esx.VmHost.Name)
    $real = @($pools | Where-Object { $pn = [string]$_.Name; -not ($hostNames -contains $pn -or ((@($hostNames | ForEach-Object { Get-MigShortName $_ }) -contains (Get-MigShortName $pn)) -and $pn -notmatch '^\d+\.\d+\.\d+\.\d+$')) })
    if ($real.Count) {
        $rpool = @($real | Where-Object { [string]$_.Name -ieq $Cluster } | Sort-Object { "$($_.Path)".Length }) | Select-Object -First 1
        if (-not $rpool) { $rpool = @($real | Where-Object { [string]$_.Name -ceq 'Resources' }) | Select-Object -First 1 }
        if (-not $rpool) { $rpool = @($real | Sort-Object { "$($_.Path)".Length }, Name) | Select-Object -First 1 }
    }
    Write-MigLog "Resource pool: $(if ($rpool) { $rpool.Name } else { "(host root pool - DRS places the VMs)" })"

    $dsc = @(Get-DatastoreCluster -Server $target -ErrorAction Stop | Where-Object { [string]$_.Name -ceq $DatastoreCluster })
    if ($dsc.Count -ne 1) { throw "Datastore cluster '$DatastoreCluster' was not found in $Site." }
    $members = @(Get-Datastore -RelatedObject $dsc[0] -Server $target | Where-Object { "$($_.State)" -eq 'Available' -and $_.Accessible })
    if (-not $members.Count) { throw "Datastore cluster '$DatastoreCluster' has no available datastore." }

    $dstNets = @(Get-VBRViServerNetworkInfo -Server $vbrDst -ErrorAction SilentlyContinue)
    if (-not $dstNets.Count) { $dstNets = @(Get-VBRViServerNetworkInfo -Server $esx.VbrHost -ErrorAction SilentlyContinue) }
    function Get-NetName($n) { foreach ($p in 'NetworkName', 'Name', 'DisplayName', 'Network') { if ($n.PSObject.Properties[$p] -and "$($n.$p)") { return "$($n.$p)" } }; return '' }
    function Find-Net($Pool, [string] $Name) {
        $hit = @($Pool | Where-Object { (Get-NetName $_) -ceq $Name }) | Select-Object -First 1
        if (-not $hit) { $hit = @($Pool | Where-Object { (Get-NetName $_) -ieq $Name }) | Select-Object -First 1 }
        if (-not $hit) { $hit = @($Pool | Where-Object { $nn = Get-NetName $_; $nn.EndsWith("/$Name", 'OrdinalIgnoreCase') -or $nn.EndsWith("\$Name", 'OrdinalIgnoreCase') }) | Select-Object -First 1 }
        return $hit
    }
    $srcNetCache = @{}

    # ---------------- plan
    $alloc = @{}
    $plan = [System.Collections.Generic.List[object]]::new()
    foreach ($v in @($pre.vms)) {
        $row = [ordered]@{ VMName = $v.name; Status = ''; RestorePoint = ''; Datastore = ''; Networks = ''; PowerOn = $false; Result = ''; Detail = ''; NicFix = ''; NetCheck = ''; SourceRename = ''; TargetVmId = '' }
        $rows.Add($row)
        try {
            $fv = @($fs.vms) | Where-Object { $_.name -eq $v.name } | Select-Object -First 1
            $rp = $rps | Where-Object { (Get-MigShortName $_.Name) -eq (Get-MigShortName $v.name) } | Select-Object -First 1
            if (-not $rp) { throw 'no restore point in the job' }
            $rpUtc = Get-MigRestorePointUtc $rp
            $row.RestorePoint = $rpUtc.ToString('yyyy-MM-dd HH:mm') + ' UTC'
            $ref = if ($fv -and $fv.shutdownUtc) { ConvertTo-PortalUtc $fv.shutdownUtc } elseif ($fs.startedAt) { ConvertTo-PortalUtc $fs.startedAt } else { $null }
            if (-not $ref) { throw 'the final sync recorded no shutdown / start time for this VM' }
            if ($rpUtc -lt $ref.AddSeconds(-5)) { throw "the newest restore point ($($row.RestorePoint)) is older than the final-sync shutdown" }
            if (@(Find-MigVm -Server $target -Name $v.name).Count) { throw "a VM named '$($v.name)' already exists in $Site" }
            if (-not $sessions.Contains($v.site)) { throw "source site $($v.site) did not answer (its power state must be known before a restore)" }
            $sv = @(Find-MigVm -Server $sessions[$v.site] -Id $v.id) | Select-Object -First 1
            if (-not $sv) { throw "source VM not found in $($v.site) (id $($v.id))" }
            $srcNics = @(Get-NetworkAdapter -VM $sv -Server $sessions[$v.site])
            $srcNets = @($srcNics | ForEach-Object { [string]$_.NetworkName } | Where-Object { $_ } | Select-Object -Unique)
            $unmapped = @($srcNets | Where-Object { -not (Get-TargetPg $_) })
            if ($unmapped.Count) { throw "no target port group for source network(s): $($unmapped -join ', ') - add 'network=port group' lines or a default port group" }
            $need = [math]::Ceiling([double]$v.provisionedGB)
            if ($need -le 0) { throw 'the provisioned size of the VM is unknown (run the pre-flight again)' }
            $headroom = 1 + ([double]$set.veeam.datastoreHeadroomPercent / 100)
            $fit = $members | ForEach-Object { $remain = [double]$_.FreeSpaceGB - [double]$(if ($alloc.ContainsKey($_.Name)) { $alloc[$_.Name] } else { 0 }); [pscustomobject]@{ Ds = $_; Remain = $remain } } |
                Where-Object { $_.Remain -ge ($need * $headroom) } | Sort-Object Remain -Descending | Select-Object -First 1
            if (-not $fit) { throw "no datastore in '$DatastoreCluster' has $need GB (+$($set.veeam.datastoreHeadroomPercent)%) free" }
            $dsItem = @(Find-VBRViDatastore -Server $esx.VbrHost -Name $fit.Ds.Name -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -eq [string]$fit.Ds.Name }) | Select-Object -First 1
            if (-not $dsItem) { throw "Veeam cannot see datastore '$($fit.Ds.Name)' from host $($esx.VbrHost.Name)" }
            $alloc[$fit.Ds.Name] = [double]$(if ($alloc.ContainsKey($fit.Ds.Name)) { $alloc[$fit.Ds.Name] } else { 0 }) + $need
            $row.Datastore = "$($fit.Ds.Name) ($need GB)"
            # Veeam network objects: the source ones through the source VM's own host.
            $hostKey = [string]$sv.VMHost.Name
            if (-not $srcNetCache.ContainsKey($hostKey)) {
                $sh = Find-VbrHost @($sv.VMHost)
                $srcNetCache[$hostKey] = if ($sh) { @(Get-VBRViServerNetworkInfo -Server $sh.VbrHost -ErrorAction SilentlyContinue) } else { @() }
                if (-not $srcNetCache[$hostKey].Count) {
                    $vcName = Get-MigVmVCenter $sv
                    $vbrSrc = $vbrVcs | Where-Object { [string]$_.Name -ieq $vcName -or (Get-MigShortName $_.Name) -eq (Get-MigShortName $vcName) } | Select-Object -First 1
                    if ($vbrSrc) { $srcNetCache[$hostKey] = @(Get-VBRViServerNetworkInfo -Server $vbrSrc -ErrorAction SilentlyContinue) }
                }
            }
            $netMap = @(); $netTxt = @()
            foreach ($n in $srcNets) {
                $tpg = Get-TargetPg $n
                $s = Find-Net $srcNetCache[$hostKey] $n; $t = Find-Net $dstNets $tpg
                if ($s -and $t) { $netMap += [pscustomobject]@{ Src = $s; Dst = $t } ; $netTxt += "$n -> $tpg" }
                else { $netTxt += "$n -> $tpg (set after the restore: Veeam has no $(if (-not $s) { 'source' } else { 'target' }) network object)" }
            }
            $row.Networks = $netTxt -join '; '
            $srcOff = ([string]$sv.PowerState -ne 'PoweredOn')
            $row.PowerOn = ($PowerOn -and $srcOff)
            if ($PowerOn -and -not $srcOff) { $warn.Add("$($v.name): the source is still ON - restored but left OFF to avoid an IP / name clash") }
            $row.Status = 'PLANNED'
            $plan.Add([pscustomobject]@{ Row = $row; Rp = $rp; Datastore = $dsItem; NetMap = $netMap; SrcVm = $sv; SrcNics = $srcNics; Site = $v.site; Session = $null; StartedUtc = $null })
        }
        catch { $row.Status = 'FAIL'; $row.Result = 'Skipped'; $row.Detail = $_.Exception.Message; Write-MigLog -Level ERROR "$($v.name): $($row.Detail)" }
    }
    if (-not $plan.Count) { throw 'Nothing can be restored: see the per-VM reasons.' }
    foreach ($p in $plan) { Write-MigLog "Plan: $($p.Row.VMName) <- $($p.Row.RestorePoint) on $($p.Row.Datastore); $($p.Row.Networks); power on: $($p.Row.PowerOn)" }

    if ($DryRun) { foreach ($p in $plan) { $p.Row.Status = 'OK'; $p.Row.Result = 'WouldRestore' } }
    else {
        # ---------------- restore (N at a time)
        $reason = ([string]$set.veeam.restoreReason).Replace('{Wave}', "$($job.Wave.name) ($($job.Wave.id))")
        $queue = [System.Collections.Generic.Queue[object]]::new(); $plan | ForEach-Object { $queue.Enqueue($_) }
        $running = [System.Collections.Generic.List[object]]::new()
        $maxC = [int]$set.veeam.maxConcurrentRestores; $poll = [int]$set.veeam.pollSeconds; $timeout = [int]$set.veeam.restoreTimeoutMinutes
        while ($queue.Count -or $running.Count) {
            while ($queue.Count -and $running.Count -lt $maxC) {
                $it = $queue.Dequeue()
                # The source must still be off at the very moment a powered-on copy is created.
                if ($it.Row.PowerOn) {
                    $nowSrc = Get-VM -Id $it.SrcVm.Id -Server $sessions[$it.Site] -ErrorAction SilentlyContinue
                    if (-not $nowSrc -or [string]$nowSrc.PowerState -eq 'PoweredOn') { $it.Row.PowerOn = $false; $warn.Add("$($it.Row.VMName): the source came back ON - restored but left OFF") }
                }
                $p = @{ RestorePoint = $it.Rp; Server = $esx.VbrHost; Datastore = $it.Datastore; Reason = $reason; RunAsync = $true; ErrorAction = 'Stop' }
                if ($rpool) { $p.ResourcePool = $rpool }
                if ($it.Row.PowerOn) { $p.PowerUp = $true }
                if (@($it.NetMap).Count) { $p.SourceNetwork = @($it.NetMap.Src); $p.TargetNetwork = @($it.NetMap.Dst) }
                for ($attempt = 1; $attempt -le 2; $attempt++) {
                    try {
                        $it.StartedUtc = (Get-Date).ToUniversalTime()
                        $ret = Start-VBRRestoreVM @p
                        if ($ret -and $ret.PSObject.Properties['State']) { $it.Session = $ret }
                        $running.Add($it); Write-MigLog -Level STEP "Restore started: $($it.Row.VMName)"
                        break
                    }
                    catch {
                        if ($attempt -eq 1 -and $p.ContainsKey('ResourcePool') -and $_.Exception.Message -match 'ResourcePool') {
                            Write-MigLog -Level WARN "Veeam rejected the resource pool ($($_.Exception.Message)) - restoring into the host root pool."
                            $p.Remove('ResourcePool'); $rpool = $null; continue
                        }
                        $it.Row.Status = 'FAIL'; $it.Row.Result = 'Failed'; $it.Row.Detail = "Start-VBRRestoreVM: $($_.Exception.Message)"; break
                    }
                }
            }
            if (-not $running.Count) { continue }
            Start-Sleep -Seconds $poll
            foreach ($it in $running.ToArray()) {
                $s = $it.Session
                if (-not $s) {
                    $s = Invoke-MigVeeamCall -Job $job -What "finding the restore session of $($it.Row.VMName)" -Script {
                        @(Get-VBRRestoreSession -ErrorAction SilentlyContinue | Where-Object {
                            ([datetime]$_.CreationTime).ToUniversalTime() -ge $it.StartedUtc.AddMinutes(-1) -and (@("$($_.Name)" -split '[\s\(\)\[\]:]+') -contains $it.Row.VMName -or "$($_.Name)" -eq $it.Row.VMName) } |
                            Sort-Object CreationTime -Descending) | Select-Object -First 1 }
                    if ($s) { $it.Session = $s }
                }
                elseif ($s.PSObject.Properties['Id']) { $s2 = Invoke-MigVeeamCall -Job $job -What "following the restore of $($it.Row.VMName)" -Script { Get-VBRRestoreSession -Id $s.Id -ErrorAction SilentlyContinue }; if ($s2) { $s = $s2; $it.Session = $s2 } }
                $mins = [math]::Round(((Get-Date).ToUniversalTime() - $it.StartedUtc).TotalMinutes, 1)
                if ($s -and (($s.PSObject.Properties['IsCompleted'] -and $s.IsCompleted) -or "$($s.State)" -eq 'Stopped')) {
                    $r = "$($s.Result)"; if (-not $r -or $r -eq 'None') { $r = 'Unknown' }
                    $it.Row.Result = $r; $it.Row.Detail = "$mins min"; [void]$running.Remove($it)
                    Write-MigLog -Level $(if ($r -in 'Success', 'Warning') { 'OK' } else { 'ERROR' }) "$($it.Row.VMName): restore $r ($mins min)"
                }
                elseif ($mins -gt $timeout) { $it.Row.Result = 'StillRunning'; $it.Row.Detail = "still running in Veeam after $timeout min"; [void]$running.Remove($it) }
                elseif (-not $s -and $mins -gt 5) { $it.Row.Result = 'Unverified'; $it.Row.Detail = 'the restore session was not found'; [void]$running.Remove($it) }
                elseif ($s) { $pct = try { "$($s.Progress.Percents)%" } catch { '' }; Write-MigLog "$($it.Row.VMName): $($s.State) $pct ($mins min)" }
            }
        }

        # ---------------- NICs, network check, source rename
        foreach ($it in $plan) {
            $row = $it.Row
            if ($row.Result -notin 'Success', 'Warning') { $row.Status = 'FAIL'; $row.SourceRename = 'not renamed (restore did not succeed)'; continue }
            $tv = @(Find-MigVm -Server $target -Name $row.VMName)
            if ($tv.Count -ne 1) { $row.Status = 'FAIL'; $row.NetCheck = $(if ($tv.Count) { 'more than one VM with this name in the target' } else { 'VM not found in the target site' }); $row.SourceRename = 'not renamed'; continue }
            $row.TargetVmId = [string]$tv[0].Id
            $nr = @(Set-VmNics -TargetVm $tv[0] -SrcNics $it.SrcNics -WhatIfOnly $false)
            $row.NicFix = (@($nr | Where-Object { $_.Action -ne 'AlreadyOk' } | ForEach-Object { "$($_.Nic): $($_.Action) -> $($_.Target)" }) -join '; ')
            $chk = Test-VmNetwork -Name $row.VMName -SrcNics $it.SrcNics
            $row.NetCheck = $(if ($chk) { "NO: $chk" } else { 'OK' })
            $row.Status = $(if ($chk) { 'FAIL' } elseif ($row.Result -eq 'Warning') { 'WARN' } else { 'OK' })
            if (-not $RenameSource) { $row.SourceRename = 'not requested'; continue }
            if ($chk) { $row.SourceRename = 'not renamed (the restored VM failed the network check)'; continue }
            $src = Get-VM -Id $it.SrcVm.Id -Server $sessions[$it.Site] -ErrorAction SilentlyContinue
            if (-not $src) { $row.SourceRename = 'source VM not found any more'; $row.Status = 'WARN'; continue }
            $new = "$($set.renamePrefix)$($src.Name)"
            if ([string]$src.Name -like "$($set.renamePrefix)*") { $row.SourceRename = "already named $($src.Name)"; continue }
            if ([string]$src.PowerState -eq 'PoweredOn') { $row.SourceRename = 'NOT renamed: the source is powered ON'; $row.Status = 'WARN'; continue }
            if (@(Find-MigVm -Server $sessions[$it.Site] -Name $new).Count) { $row.SourceRename = "NOT renamed: '$new' already exists"; $row.Status = 'WARN'; continue }
            try { $null = Set-VM -VM $src -Name $new -Server $sessions[$it.Site] -Confirm:$false -ErrorAction Stop; $row.SourceRename = "renamed to $new" }
            catch { $row.SourceRename = "rename failed: $($_.Exception.Message)"; $row.Status = 'WARN' }
        }

        # ---------------- disable the job
        $allOk = -not @($rows | Where-Object { $_.Status -eq 'FAIL' }).Count
        $doDisable = ($DisableJob -eq 'Always') -or ($DisableJob -eq 'IfAllOk' -and $allOk)
        if (-not $doDisable) { $jobState = "left enabled ($(if ($DisableJob -eq 'Never') { 'as chosen' } else { 'not every VM succeeded: it may be needed again' }))" }
        else {
            try {
                $now = Get-MigVeeamJob -Name ([string]$vj.Name)
                if ($now.IsScheduleEnabled -eq $false) { $jobState = 'already disabled' }
                else {
                    $null = Disable-VBRJob -Job $now -ErrorAction Stop
                    $chk = Get-MigVeeamJob -Name ([string]$vj.Name)
                    if ($chk.IsScheduleEnabled -ne $false -and (Get-Command Disable-VBRJobSchedule -ErrorAction SilentlyContinue)) { $null = Disable-VBRJobSchedule -Job $chk -ErrorAction Stop; $chk = Get-MigVeeamJob -Name ([string]$vj.Name) }
                    if ($chk.IsScheduleEnabled -eq $false) { $jobState = 'disabled' } else { $jobState = 'STILL ENABLED - disable it in the Veeam console'; $warn.Add("The job '$($vj.Name)' is still scheduled: it will run against the renamed / powered-off sources. Disable it in Veeam.") }
                }
            }
            catch { $jobState = "disable failed: $($_.Exception.Message)"; $warn.Add("The job '$($vj.Name)' could not be disabled: $($_.Exception.Message)") }
        }
        Write-MigLog "Backup job: $jobState"
    }
}
finally {
    Disconnect-MigVeeam
    Disconnect-MigSites -Sessions $sessions -Job $job
}

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
if ($verdict -eq 'OK' -and $warn.Count) { $verdict = 'WARN' }
$summary = if ($DryRun) { "$(@($rows | Where-Object Status -eq 'OK').Count) of $($rows.Count) VM(s) can be restored" } else { "$(@($rows | Where-Object { $_.Status -ne 'FAIL' }).Count) of $($rows.Count) VM(s) restored and on the right networks; job $jobState" }
$files = Write-MigReport -Job $job -Title 'Migration restore' -FileName 'migration-restore' -Summary ([ordered]@{ VMs = $rows.Count; OK = @($rows | Where-Object { $_.Status -ne 'FAIL' }).Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count; Job = $(if ($jobState) { $jobState } else { '-' }) }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'Status', 'RestorePoint', 'Datastore', 'Networks', 'PowerOn', 'Result', 'Detail', 'NicFix', 'NetCheck', 'SourceRename'))
    (New-PortalReportSection -Title 'Warnings' -Rows @($warn | ForEach-Object { [ordered]@{ Warning = $_ } }) -Columns @('Warning'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summary; cluster = $Cluster; datastoreCluster = $DatastoreCluster; jobState = $jobState
                                            vms = @($rows | ForEach-Object { [ordered]@{ name = $_.VMName; result = $_.Result; status = $_.Status; targetVmId = $_.TargetVmId; poweredOn = [bool]$_.PowerOn; netCheck = $_.NetCheck; sourceRename = $_.SourceRename } }) })
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Summary = $summary; Job = $jobState; Warnings = $warn.ToArray()
                   Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Result) $($_.Detail) | net: $($_.NetCheck) | source: $($_.SourceRename)".Trim() }); Report = $files[0].name }
