#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 2 - pre-flight inventory of a wave (READ-ONLY).
.DESCRIPTION
    For every VM of the wave:
      * finds it in the source sites (operations.migration.sourceSites) by exact name - not found or found more than
        once is a FAIL: every later step works on this identity (VM id + site), never on a name match;
      * guest OS family (VMware Tools first, configured guest id as fallback), power state, VMware Tools;
      * disks Veeam cannot back up (physical RDM, independent disks: FAIL), open snapshots (WARN);
      * a VM with the same name already in the target site (FAIL: the restore would create a second one);
      * which Veeam jobs already protect it (information; the readiness step checks the job of the wave strictly);
      * its network as VMware Tools reports it (port group, MAC, IPv4/prefix, gateway, DNS) - the "as it was" record;
      * guest checks through VMware Tools (no WinRM / SSH), when a guest login exists:
          Windows: DHCP / static per adapter, gateway and DNS per adapter, free space, pending reboot, domain secure channel;
          Linux:   network manager, DHCP / static per interface, cloud-init, in-guest iSCSI, network mounts, full disks,
                   time sync, failed units, sshd, database ports (crash-consistent backup).
    This step replaces the separate IP report and the Windows / Linux pre-flights of the original toolkit: one run,
    one verdict per VM, and the facts the next steps use (identity, OS, adapters, DHCP / static).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [string] $NoGuestAccess,
    [bool] $GuestChecks = $true,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'preflight' -Context $Context -DryRun $DryRun
$set = $job.Settings
if (-not @($set.sourceSites).Count) { throw 'No source sites are configured (Admin > Migration).' }

# Comments are removed per line before splitting (a comment's words are not VM names).
$noAccess = @("$NoGuestAccess" -split '\r?\n' | ForEach-Object { ($_ -replace '#.*$', '') -split '[,;\s]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$waveNames = @($job.Wave.vms | ForEach-Object { [string]$_.name })
foreach ($n in $noAccess) { if ($waveNames -inotcontains $n) { Write-MigLog -Level WARN "No-guest-login list: '$n' is not a VM of this wave (ignored)." } }

$sessions = $null; $veeamOk = $false
$protect = @{}; $veeamNote = ''
$rows = [System.Collections.Generic.List[object]]::new()
$netRows = [System.Collections.Generic.List[object]]::new()
$vmFacts = [System.Collections.Generic.List[object]]::new()
$summaryWarn = [System.Collections.Generic.List[string]]::new()
try {
    $sessions = Connect-MigSites -Job $job -Codes @($set.sourceSites)
    if (-not $sessions.Count) { throw "None of the source sites answered ($(@($set.sourceSites) -join ', '))." }
    if ($sessions.Count -lt @($set.sourceSites).Count) { $summaryWarn.Add("Only $($sessions.Count) of $(@($set.sourceSites).Count) source site(s) answered: VMs there are reported as not found.") }
    $target = $Context.VIServer

    # Veeam: which jobs protect which VM (information only here).
    if ($set.veeam.server) {
        try {
            Connect-MigVeeam -Job $job
            $veeamOk = $true
            foreach ($j in @(Get-VBRJob -ErrorAction Stop | Where-Object { "$($_.JobType)" -eq 'Backup' })) {
                foreach ($m in (Get-MigJobMembers -VbrJob $j).Vms) { if (-not $protect.ContainsKey($m)) { $protect[$m] = [System.Collections.Generic.List[string]]::new() }; $protect[$m].Add([string]$j.Name) }
            }
        }
        catch { $veeamNote = $_.Exception.Message; $summaryWarn.Add("Veeam not checked: $veeamNote") ; Write-MigLog -Level WARN "Veeam not checked: $veeamNote" }
    }
    else { $veeamNote = 'no Veeam server configured'; $summaryWarn.Add('Veeam not checked: no Veeam server is configured (Admin > Migration).') }

    $credWin = $null; $credLin = $null
    if ($GuestChecks) {
        $credWin = Get-MigCredential -Job $job -Key guestWindows -Optional
        $credLin = Get-MigCredential -Job $job -Key guestLinux -Optional
    }
    $winBase = Get-MigWindowsBase -Job $job

    foreach ($name in $waveNames) {
        $c = New-MigCheck -Name $name
        $hits = foreach ($code in $sessions.Keys) { foreach ($v in Find-MigVm -Server $sessions[$code] -Name $name) { [pscustomobject]@{ Site = $code; Vm = $v } } }
        $hits = @($hits)
        $fact = [ordered]@{ name = $name; site = ''; vcenter = ''; id = ''; family = ''; guestAccess = ($noAccess -inotcontains $name); powerState = ''; tools = ''
                            diskGB = 0; provisionedGB = 0; nics = @(); adapters = @(); networkSummary = ''; status = ''; guestChecked = $false }
        if (-not $hits.Count) {
            $c.Fail.Add("not found in the source sites ($(@($sessions.Keys) -join ', '))")
        }
        elseif ($hits.Count -gt 1) {
            $c.Fail.Add("$($hits.Count) VMs are named '$name' in the source sites ($(@($hits | ForEach-Object { "$($_.Site)/$(Get-MigVmVCenter $_.Vm)" }) -join ', ')) - rename the extra ones so the right VM is migrated")
        }
        else {
            $vm = $hits[0].Vm
            $fact.site = $hits[0].Site; $fact.vcenter = Get-MigVmVCenter $vm; $fact.id = [string]$vm.Id
            $fact.powerState = [string]$vm.PowerState
            $fact.tools = Get-MigToolsStatus $vm
            $fam = Get-MigGuestFamily -Vm $vm
            $fact.family = $fam.family
            if ($fam.toolsFamily -and $fam.idFamily -and $fam.toolsFamily -ne $fam.idFamily) { $c.Warn.Add("vCenter says the guest OS is $($fam.idFamily) ($($fam.guestId)) but VMware Tools reports $($fam.toolsFamily)") }
            if (-not $fam.family) { $c.Warn.Add("guest OS family unknown (guest id '$($fam.guestId)'): guest steps cannot run - set the guest OS in vCenter") }
            if ($fact.powerState -ne 'PoweredOn') { $c.Warn.Add("VM is $($fact.powerState): guest checks skipped, and the final sync has nothing to shut down") }
            elseif ($fact.tools -ne 'guestToolsRunning') { $c.Warn.Add("VMware Tools: $(if ($fact.tools) { $fact.tools } else { 'unknown' }) - the final sync cannot shut the guest down cleanly and guest steps cannot run") }

            $snaps = @(Get-Snapshot -VM $vm -ErrorAction SilentlyContinue)
            if ($snaps.Count) {
                $oldest = ($snaps | Sort-Object Created | Select-Object -First 1).Created
                $c.Warn.Add(('{0} open snapshot(s), oldest {1:yyyy-MM-dd} - remove / consolidate them before the backup chain starts' -f $snaps.Count, $oldest))
            }
            $disks = @(Get-HardDisk -VM $vm -ErrorAction SilentlyContinue)
            $fact.diskGB = [math]::Round((@($disks | Measure-Object -Property CapacityGB -Sum).Sum))
            try { $fact.provisionedGB = [math]::Ceiling([double]$vm.ProvisionedSpaceGB) } catch { $fact.provisionedGB = $fact.diskGB }
            $rdm = @($disks | Where-Object { "$($_.DiskType)" -eq 'RawPhysical' })
            if ($rdm.Count) { $c.Fail.Add("$($rdm.Count) physical RDM disk(s) - not backed up by Veeam: $(@($rdm.Name) -join ', ')") }
            $ind = @($disks | Where-Object { "$($_.Persistence)" -like 'Independent*' })
            if ($ind.Count) { $c.Fail.Add("$($ind.Count) independent disk(s) - not backed up by Veeam: $(@($ind.Name) -join ', ')") }

            $clash = @(Find-MigVm -Server $target -Name $name)
            if ($clash.Count) { $c.Fail.Add("a VM named '$name' already exists in the target site $Site - the restore would create a second one") }

            if ($veeamOk) {
                $jobs = if ($protect.ContainsKey((Get-MigShortName $name))) { @($protect[(Get-MigShortName $name)] | Select-Object -Unique) } else { @() }
                $fact['veeamJobs'] = $jobs
                if (-not $jobs.Count) { $c.Info.Add('not in any Veeam backup job yet (step 3 creates the job of the wave)') }
                elseif ($jobs.Count -gt 1) { $c.Warn.Add("protected by $($jobs.Count) Veeam jobs: $($jobs -join ', ')") }
            }

            $net = Get-MigVmNetwork -Vm $vm
            $fact.nics = @($net.nics); $fact.networkSummary = $net.summary
            foreach ($n in $net.nics) {
                $netRows.Add([ordered]@{ VMName = $name; Adapter = $n.adapter; PortGroup = $n.portGroup; MAC = $n.mac; Type = $n.type; Connected = $n.connected; IPv4 = (@($n.ipv4) -join '; '); Gateway = $net.gateway; DNS = (@($net.dns) -join ', ') })
            }
            # Adapters from VMware Tools (DHCP / static unknown until a guest check confirms it).
            $fact.adapters = @($net.nics | Where-Object { @($_.ipv4).Count } | ForEach-Object {
                $first = @($_.ipv4)[0]; $ipx = ($first -split '/')[0]; $pfx = if ($first -match '/') { [int]($first -split '/')[1] } else { 0 }
                [ordered]@{ mac = $_.mac; alias = $_.adapter; dhcp = $null; ip = $ipx; prefix = $pfx; gateway = $net.gateway; dns = @($net.dns); secondary = @(@($_.ipv4) | Select-Object -Skip 1); source = 'tools' }
            })

            if (-not $fact.guestAccess) {
                $c.Warn.Add('no guest login (owner-managed): the toolkit cannot change its IP or check it from inside, and Veeam takes a crash-consistent copy - the final sync powers it off through VMware Tools; the owner changes the IP')
                if (-not $fact.adapters.Count) { $c.Warn.Add('its current IP is unknown (VMware Tools reports none) - get it from the owner before it changes') }
            }
            elseif ($GuestChecks -and $fact.powerState -eq 'PoweredOn' -and $fact.tools -eq 'guestToolsRunning' -and $fam.family) {
                $cred = if ($fam.family -eq 'windows') { $credWin } else { $credLin }
                if (-not $cred) { $c.Warn.Add("guest checks skipped: no $($fam.family) guest credential (Admin > Migration / Vault)") }
                elseif ($fam.family -eq 'windows') {
                    $g = Invoke-MigGuest -Vm $vm -Server $sessions[$fact.site] -Family windows -Credentials @($cred) -Description 'migration inventory (read-only)' -TimeoutSeconds 300 `
                        -Script (New-MigWindowsScript -Template 'win-inventory.ps1' -Payload $winBase)
                    if (-not $g.Ok) { $c.Warn.Add("guest checks failed: $($g.Error)") }
                    else {
                        $d = $g.Data; $fact.guestChecked = $true
                        if (-not $d.elevated) { $c.Warn.Add("the guest account '$($cred.UserName)' has no elevated token here (UAC): the steps that change the guest will fail with it") }
                        foreach ($l in @($d.lowSpace)) { if ($l) { $c.Warn.Add("low free space: $l") } }
                        if ($d.pendingReboot) { $c.Warn.Add('a reboot is pending - reboot before the final sync') }
                        $sc = [string]$d.secureChannel
                        if ($sc -eq 'BROKEN') { $c.Fail.Add('the domain secure channel is BROKEN (Test-ComputerSecureChannel)') }
                        elseif ($sc -like 'Error:*') { $c.Warn.Add("secure channel not verified: $sc") }
                        foreach ($e in @($d.errors)) { if ($e) { $c.Warn.Add("guest: $e") } }
                        $fact['domain'] = [string]$d.domain; $fact['partOfDomain'] = [bool]$d.partOfDomain; $fact['os'] = [string]$d.os
                        $fact['bootTaskArmed'] = ([string]$d.bootTask -eq 'Armed')
                        $ads = foreach ($a in @($d.adapters)) {
                            $addrs = @($a.addresses)
                            if ($a.apipaOnly) { $c.Warn.Add("adapter $($a.alias) has only a link-local address (no DHCP lease)") }
                            if (-not $addrs.Count) { continue }
                            [ordered]@{ mac = [string]$a.mac; alias = [string]$a.alias; dhcp = [bool]$a.dhcp; ip = [string]$addrs[0].ip; prefix = [int]$addrs[0].prefix
                                        gateway = [string](@($a.gateways) | Select-Object -First 1); dns = @($a.dns); secondary = @($addrs | Select-Object -Skip 1 | ForEach-Object { "$($_.ip)/$($_.prefix)" }); source = 'guest' }
                        }
                        $fact.adapters = @($ads)
                        $mixed = @($fact.adapters | Group-Object dhcp)
                        $fact['ipMode'] = if (-not $fact.adapters.Count) { 'none' } elseif ($mixed.Count -gt 1) { 'Mixed' } elseif ($fact.adapters[0].dhcp) { 'DHCP' } else { 'Static' }
                    }
                }
                else {
                    $g = Invoke-MigGuest -Vm $vm -Server $sessions[$fact.site] -Family linux -Credentials @($cred) -Description 'migration inventory (read-only)' -TimeoutSeconds 300 `
                        -Script (New-MigLinuxScript -Template 'linux-inventory.sh' -Vars ([ordered]@{ DISK_FULL_PCT = [int]$set.linux.diskFullPercent }))
                    if (-not $g.Ok) { $c.Warn.Add("guest checks failed: $($g.Error)") }
                    else {
                        $li = ConvertTo-MigLinuxInfo -Map $g.Data; $fact.guestChecked = $true
                        $fact['netMgr'] = $li.netMgr; $fact['os'] = $li.os; $fact['adJoin'] = $li.adJoin; $fact['cloudInit'] = $li.cloudInit
                        $fact['linuxBaseline'] = [ordered]@{ failedUnits = $li.failedUnits; fstabUnmounted = $li.fstabUnmounted; hostname = $li.hostname }
                        if ($li.netMgr -eq 'unknown' -or @('wicked', 'systemd-networkd') -contains $li.netMgr) { $c.Warn.Add("network configured by '$($li.netMgr)': the re-IP step cannot change it automatically") }
                        if (-not @($li.interfaces).Count) { $c.Warn.Add('no interface with a global IPv4 address') }
                        if ($li.cloudInit -eq 'enabled') { $c.Warn.Add('cloud-init is enabled: it can rewrite the network configuration at boot (consider network: {config: disabled})') }
                        if ($li.iscsiSessions -gt 0) { $c.Warn.Add("$($li.iscsiSessions) in-guest iSCSI session(s): that storage is NOT in the Veeam backup") }
                        if ($li.fstabUnmounted) { $c.Warn.Add("fstab network mounts not mounted now (already broken before the move): $($li.fstabUnmounted)") }
                        if ($li.disksFull) { $c.Warn.Add("file systems at or above $($set.linux.diskFullPercent)%: $($li.disksFull)") }
                        if ($li.timeSync -eq 'no') { $c.Warn.Add('the clock is not synchronized (Kerberos / TLS)') }
                        if ($li.failedUnits) { $c.Warn.Add("failed systemd units: $($li.failedUnits)") }
                        if ($li.sshd -ne 'active') { $c.Warn.Add("sshd is $($li.sshd)") }
                        if ($li.machineId -eq 'missing') { $c.Warn.Add('/etc/machine-id is missing') }
                        $dbs = @($li.listenTcp | Where-Object { $set.linux.databasePorts.Contains([string]$_) } | ForEach-Object { "$($set.linux.databasePorts[[string]$_]) ($_)" })
                        if ($dbs.Count) { $c.Warn.Add("database listening: $($dbs -join ', ') - the backup of a Linux guest is crash-consistent unless pre-freeze / post-thaw scripts exist") }
                        if ($li.netMounts) { $c.Info.Add("network mounts: $($li.netMounts) (the file server may allow-list the source IP)") }
                        $fact.adapters = @($li.interfaces | ForEach-Object {
                            $first = @($_.addresses)[0]
                            [ordered]@{ mac = $_.mac; alias = $_.name; dhcp = [bool]$_.dynamic; ip = ($first -split '/')[0]; prefix = [int]($first -split '/')[1]; gateway = $_.gateway; dns = @($_.dns)
                                        secondary = @(@($_.addresses) | Select-Object -Skip 1); source = 'guest' }
                        })
                        $vnicMacs = @($fact.nics | ForEach-Object { $_.mac })
                        $fact.adapters = @($fact.adapters | Where-Object { $vnicMacs -contains $_.mac })   # bridges / docker / VPN interfaces are not vNICs
                        $mixed = @($fact.adapters | Group-Object dhcp)
                        $fact['ipMode'] = if (-not $fact.adapters.Count) { 'none' } elseif ($mixed.Count -gt 1) { 'Mixed' } elseif ($fact.adapters[0].dhcp) { 'DHCP' } else { 'Static' }
                    }
                }
            }
        }
        $fact.status = Get-MigStatus $c
        $vmFacts.Add($fact)
        $rows.Add([ordered]@{
            VMName = $name; Status = $fact.status; Site = $fact.site; OS = $fact.family; Power = $fact.powerState; Tools = $fact.tools
            'IP mode' = [string](Get-MigVal $fact 'ipMode' ''); Disks = "$($fact.diskGB) GB"; 'Veeam jobs' = (@(Get-MigVal $fact 'veeamJobs' @()) -join ', ')
            Network = $fact.networkSummary; Failures = ($c.Fail -join ' | '); Warnings = ($c.Warn -join ' | '); Notes = ($c.Info -join ' | ')
        })
        Write-MigLog -Level $(if ($fact.status -eq 'FAIL') { 'ERROR' } elseif ($fact.status -eq 'WARN') { 'WARN' } else { 'OK' }) "$name [$($fact.status)] $(@($c.Fail) + @($c.Warn) -join ' | ')"
    }
}
finally {
    if ($veeamOk) { Disconnect-MigVeeam }
    Disconnect-MigSites -Sessions $sessions -Job $job
}

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
if ($verdict -eq 'OK' -and $summaryWarn.Count) { $verdict = 'WARN' }
$counts = [ordered]@{ VMs = $rows.Count; OK = @($rows | Where-Object Status -eq 'OK').Count; Warnings = @($rows | Where-Object Status -eq 'WARN').Count; Failures = @($rows | Where-Object Status -eq 'FAIL').Count }
$summaryText = "$($counts.VMs) VM(s): $($counts.OK) OK, $($counts.Warnings) WARN, $($counts.Failures) FAIL"
$files = Write-MigReport -Job $job -Title 'Migration pre-flight' -FileName 'migration-preflight' -Summary $counts -Sections @(
    (New-PortalReportSection -Title 'Virtual machines' -Rows $rows)
    (New-PortalReportSection -Title 'Network as VMware Tools reports it' -Rows $netRows -Note 'The "as it was" record: port group, MAC and IPv4 of every vNIC before the migration.')
    (New-PortalReportSection -Title 'Run notes' -Rows @($summaryWarn | ForEach-Object { [ordered]@{ Note = $_ } }) -Columns @('Note'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summaryText; vms = $vmFacts.ToArray(); notes = $summaryWarn.ToArray() })

$result = [ordered]@{
    Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Wave = "$($job.Wave.name) ($($job.Wave.id))"; Summary = $summaryText
    Failures = @($rows | Where-Object Status -eq 'FAIL' | ForEach-Object { "$($_.VMName): $($_.Failures)" })
    Warnings = @(@($summaryWarn) + @($rows | Where-Object { $_.Warnings } | ForEach-Object { "$($_.VMName): $($_.Warnings)" }))
    Report = $files[0].name
}
if ($verdict -eq 'FAIL') { Write-MigLog -Level ERROR "Pre-flight: $summaryText - fix every FAIL and run it again." } else { Write-MigLog -Level OK "Pre-flight: $summaryText" }
return $result
