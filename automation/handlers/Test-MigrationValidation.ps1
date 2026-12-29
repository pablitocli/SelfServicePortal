#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 10 - post-migration validation (READ-ONLY): waits for the DNS to follow the new addresses, then
    checks every migrated VM and records its data.
.DESCRIPTION
    A restored VM boots with its new address and its DNS record follows some minutes later; a VM whose
    "DHCP at next boot" task is still running changes its address again. So the step waits (up to DNS wait minutes,
    polling every 30 s) until, for every powered-on VM, the A record of its FQDN (asked to the configured DNS servers,
    no cache) is an address the VM really has (VMware Tools) and no boot task is still pending - a stale record that
    still points at the old address does not count.
    Then, per VM (OK / WARN / FAIL):
      vCenter  found in the target site, powered on, VMware Tools running, every NIC on a port group and connected.
      DNS      FQDN resolves to an address of the VM (FAIL after the wait).
      Windows  (as the break-glass account, else the guest credential) domain secure channel (BROKEN = FAIL), the
               DHCP boot task: still armed (WARN) or its result of THIS migration (DNS not verified / adapters still
               pending = FAIL; a result older than the restore is ignored).
      Linux    a global IPv4, sssd when domain-joined, time sync, sshd and SSH (22) reachable from the portal, and
               what CHANGED since the pre-flight: new failed units, network mounts that stopped mounting, host name.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [int] $DnsWaitMinutes = 30,
    [bool] $GuestChecks = $true,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'validate' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$res = Get-MigFacts -Job $job -Step 'restore' -Required
$nm = Get-MigFacts -Job $job -Step 'network-mode'
$target = $Context.VIServer
if ($DnsWaitMinutes -lt 0 -or $DnsWaitMinutes -gt 120) { throw 'DNS wait must be 0-120 minutes.' }
$restoredAt = ConvertTo-PortalUtc $res.recordedAt
$dnsServers = @($set.dnsServers)
$armedNames = if ($nm) { @($nm.vms | Where-Object { $_.mode -eq 'DhcpAtNextBoot' -and $_.status -ne 'FAIL' } | ForEach-Object name) } else { @() }

$admin = Get-MigCredential -Job $job -Key localAdmin -Optional
$user = Get-MigLocalAdminName -Job $job
$adminLogin = if ($admin) { [pscredential]::new($user, $admin.Password) } else { $null }
$credWin = if ($GuestChecks) { Get-MigCredential -Job $job -Key guestWindows -Optional } else { $null }
$credLin = if ($GuestChecks) { Get-MigCredential -Job $job -Key guestLinux -Optional } else { $null }
$base = Get-MigWindowsBase -Job $job

function Test-Vm([pscustomobject] $V) {
    <# vCenter + DNS view of one VM (no guest login). #>
    $c = New-MigCheck -Name $V.name
    $o = [ordered]@{ Check = $c; Vm = $null; Ips = @(); Fqdn = ''; Dns = ''; DnsResolved = ''; Nics = '' }
    $rv = @($res.vms) | Where-Object { $_.name -eq $V.name } | Select-Object -First 1
    $vm = @(Find-MigVm -Server $target -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $V.name)
    if (-not $vm.Count) { $c.Fail.Add("not found in $Site"); return $o }
    if ($vm.Count -gt 1) { $c.Warn.Add("$($vm.Count) VMs named '$($V.name)' in $Site - checked the first") }
    $vm = $vm[0]; $o.Vm = $vm
    $nics = @(Get-NetworkAdapter -VM $vm -Server $target -ErrorAction SilentlyContinue)
    if (-not $nics.Count) { $c.Fail.Add('NO NICs on the VM') }
    foreach ($n in $nics) {
        if (-not $n.NetworkName) { $c.Fail.Add("$($n.Name) is on NO port group") }
        elseif ([string]$vm.PowerState -eq 'PoweredOn' -and -not $n.ConnectionState.Connected) { $c.Fail.Add("$($n.Name) ($($n.NetworkName)) is not connected") }
    }
    $o.Nics = (@($nics | ForEach-Object { "$($_.Name)->$($_.NetworkName)" }) -join '; ')
    if ([string]$vm.PowerState -ne 'PoweredOn') { $c.Warn.Add("VM is $($vm.PowerState) - DNS and guest not checked"); return $o }
    if ((Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { $c.Warn.Add('VMware Tools is not running') }
    $o.Ips = @(Get-MigVmIPv4 -Vm $vm)
    $o.Fqdn = Get-MigFqdn -Vm $vm -Name $V.name -Settings $set
    $r = Resolve-MigDns -Name $o.Fqdn -Servers $dnsServers
    $o.DnsResolved = (@($r.Addresses) -join ', ')
    if ($r.Error -and -not @($r.Addresses).Count) { $o.Dns = 'NoRecord' }
    elseif (-not $o.Ips.Count) { $o.Dns = 'Unknown' }
    elseif (@($r.Addresses | Where-Object { $o.Ips -contains $_ }).Count) { $o.Dns = 'OK' }
    else { $o.Dns = 'Mismatch' }
    return $o
}

function Get-WinGuest($V, $O) {
    $g = Invoke-MigGuest -Vm $O.Vm -Server $target -Family windows -Credentials @($adminLogin, $credWin) -Description 'post-migration checks (read-only)' -TimeoutSeconds 300 `
        -Script (New-MigWindowsScript -Template 'win-inventory.ps1' -Payload $base)
    return $g
}

$waitStart = Get-Date
$deadline = $waitStart.AddMinutes($DnsWaitMinutes)
$state = [ordered]@{}
foreach ($v in @($pre.vms)) { $state[$v.name] = [ordered]@{ V = $v; O = $null; Guest = $null; WaitedSec = 0 } }
$sshProbe = {
    param([string] $Ip)
    $t = [System.Net.Sockets.TcpClient]::new()
    try { return ($t.ConnectAsync($Ip, 22).Wait(3000) -and $t.Connected) } catch { return $false } finally { $t.Dispose() }
}

do {
    $pending = @()
    foreach ($k in $state.Keys) {
        $s = $state[$k]
        if ($s.O -and $s.O.Vm -and $s.O.Dns -eq 'OK' -and -not ($s.Guest -and $s.Guest.Ok -and [string]$s.Guest.Data.bootTask -eq 'Armed')) { continue }
        if ($s.O -and -not $s.O.Vm) { continue }
        $s.O = Test-Vm -V $s.V
        if (-not $s.O.Vm -or [string]$s.O.Vm.PowerState -ne 'PoweredOn') { continue }
        # A Windows VM armed for DHCP-at-next-boot: wait for its task to finish (its address changes once more).
        if ($GuestChecks -and $s.V.family -eq 'windows' -and $s.V.guestAccess -and $armedNames -contains $s.V.name) {
            $s.Guest = Get-WinGuest -V $s.V -O $s.O
            if ($s.Guest.Ok -and [string]$s.Guest.Data.bootTask -eq 'Armed') { $pending += "$($s.V.name): its DHCP boot task has not finished yet"; continue }
        }
        if ($s.O.Dns -ne 'OK') {
            $s.WaitedSec = [int]((Get-Date) - $waitStart).TotalSeconds
            $pending += switch ($s.O.Dns) { 'Mismatch' { "$($s.V.name): DNS says [$($s.O.DnsResolved)], the VM has [$($s.O.Ips -join ', ')]" } 'NoRecord' { "$($s.V.name): $($s.O.Fqdn) does not resolve" } default { "$($s.V.name): VMware Tools reports no IPv4 address yet" } }
        }
    }
    if (-not $pending.Count -or $DnsWaitMinutes -eq 0) { break }
    if ((Get-Date).AddSeconds(30) -gt $deadline) { Write-MigLog -Level WARN "Gave up waiting after $DnsWaitMinutes min: $($pending -join ' | ')"; break }
    Write-MigLog "Waiting: $($pending -join ' | ')"
    Start-Sleep -Seconds 30
} while ($true)

$rows = [System.Collections.Generic.List[object]]::new()
$facts = [System.Collections.Generic.List[object]]::new()
foreach ($k in $state.Keys) {
    $s = $state[$k]; $v = $s.V; $o = $s.O; $c = $o.Check
    $vm = $o.Vm
    $secure = ''; $boot = ''
    if ($vm -and [string]$vm.PowerState -eq 'PoweredOn') {
        switch ($o.Dns) {
            'OK'       { if ($s.WaitedSec -gt 0) { $c.Info.Add("DNS followed after $([math]::Round($s.WaitedSec / 60, 1)) min") } }
            'Mismatch' { $c.Fail.Add("DNS: $($o.Fqdn) resolves to [$($o.DnsResolved)] but the VM has [$($o.Ips -join ', ')]") }
            'NoRecord' { $c.Fail.Add("DNS: $($o.Fqdn) does not resolve") }
            'Unknown'  { $c.Warn.Add('DNS not compared: VMware Tools reports no IPv4 address') }
        }
        if ($GuestChecks -and $v.guestAccess -and (Get-MigToolsStatus $vm) -eq 'guestToolsRunning') {
            if ($v.family -eq 'windows') {
                $g = if ($s.Guest) { $s.Guest } else { Get-WinGuest -V $v -O $o }
                if (-not $g.Ok) { $c.Warn.Add("guest checks failed: $($g.Error)") }
                else {
                    $d = $g.Data
                    $secure = [string]$d.secureChannel
                    if ($secure -eq 'BROKEN') { $c.Fail.Add('the domain secure channel is BROKEN') } elseif ($secure -like 'Error:*') { $c.Warn.Add("secure channel not verified: $secure") }
                    if ([string]$d.bootTask -eq 'Armed') { $boot = 'armed'; $c.Warn.Add('the static -> DHCP boot task is still armed (it has not run)') }
                    elseif ($d.bootResult) {
                        $fin = [datetime]::MinValue
                        $ok = [datetime]::TryParse([string]$d.bootResult.finishedAt, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$fin)
                        if ($ok -and $fin.ToUniversalTime() -lt $restoredAt.AddHours(-1)) { $boot = 'result of an earlier run (ignored)' }
                        else {
                            $boot = "DNS $($d.bootResult.dns)"
                            if ([string]$d.bootResult.dns -eq 'NotVerified') { $c.Fail.Add("the boot task could not verify the DNS record of the new lease (see %ProgramData%\$($base.dataFolder)\RevertToDhcp.log)") }
                            if (@($d.bootResult.pending).Count) { $c.Fail.Add("adapters still not on DHCP: $(@($d.bootResult.pending) -join ', ')") }
                        }
                    }
                    elseif ($armedNames -contains $v.name) { $boot = 'no result'; $c.Warn.Add('the DHCP boot task left no result (it may have been cancelled)') }
                }
            }
            elseif ($v.family -eq 'linux' -and $credLin) {
                $g = Invoke-MigGuest -Vm $vm -Server $target -Family linux -Credentials @($credLin) -Description 'post-migration checks (read-only)' -TimeoutSeconds 300 `
                    -Script (New-MigLinuxScript -Template 'linux-inventory.sh' -Vars ([ordered]@{ DISK_FULL_PCT = [int]$set.linux.diskFullPercent }))
                if (-not $g.Ok) { $c.Warn.Add("guest checks failed: $($g.Error)") }
                else {
                    $li = ConvertTo-MigLinuxInfo -Map $g.Data
                    $basel = Get-MigVal $v 'linuxBaseline' $null
                    if (-not @($li.interfaces).Count) { $c.Fail.Add('no interface has a global IPv4 address') }
                    if ($li.hostname -and $li.hostname -ine $v.name -and (-not $basel -or $li.hostname -ne $basel.hostname)) { $c.Warn.Add("host name is now '$($li.hostname)' (cloud-init?)") }
                    $oldUnits = @(if ($basel) { "$($basel.failedUnits)" -split ',' } else { @() })
                    $newUnits = @("$($li.failedUnits)" -split ',' | Where-Object { $_ -and $oldUnits -notcontains $_ })
                    if ($newUnits.Count) { $c.Warn.Add("units that failed since the move: $($newUnits -join ', ')") }
                    $oldMiss = @(if ($basel) { "$($basel.fstabUnmounted)" -split ';' } else { @() })
                    $newMiss = @("$($li.fstabUnmounted)" -split ';' | Where-Object { $_ -and $oldMiss -notcontains $_ })
                    if ($newMiss.Count) { $c.Warn.Add("network mounts that no longer mount (allow-listed source IP?): $($newMiss -join ', ')") }
                    if ($li.timeSync -eq 'no') { $c.Warn.Add('the clock is not synchronized') }
                    if ($li.adJoin -like 'joined:*' -and $li.adJoin -ne 'joined:winbind' -and $li.sssd -ne 'active') { $c.Warn.Add("domain-joined but sssd is $($li.sssd)") }
                    if ($li.sshd -ne 'active') { $c.Warn.Add("sshd is $($li.sshd)") }
                    elseif ($li.listenTcp -contains 22 -and $o.Ips.Count -and -not (& $sshProbe $o.Ips[0])) { $c.Warn.Add("SSH (22) on $($o.Ips[0]) does not answer from the portal server") }
                }
            }
        }
    }
    $status = Get-MigStatus $c
    $data = if ($vm) { "host $($vm.VMHost.Name), $($vm.NumCpu) vCPU, $([math]::Round($vm.MemoryGB, 1)) GB, $($vm.Guest.OSFullName)" } else { '' }
    $rows.Add([ordered]@{ VMName = $v.name; Status = $status; OS = $v.family; Power = $(if ($vm) { [string]$vm.PowerState } else { '' }); Fqdn = $o.Fqdn; IPs = ($o.Ips -join ', '); Dns = $o.Dns
                         'DNS resolves to' = $o.DnsResolved; 'Waited (s)' = $s.WaitedSec; Network = $o.Nics; 'Secure channel' = $secure; 'Boot task' = $boot; Data = $data
                         Failures = ($c.Fail -join ' | '); Warnings = ($c.Warn -join ' | '); Notes = ($c.Info -join ' | ') })
    $facts.Add([ordered]@{ name = $v.name; status = $status; dns = $o.Dns; ips = $o.Ips; fqdn = $o.Fqdn })
    Write-MigLog -Level $(if ($status -eq 'FAIL') { 'ERROR' } elseif ($status -eq 'WARN') { 'WARN' } else { 'OK' }) "$($v.name) [$status] $(@($c.Fail) + @($c.Warn) -join ' | ')"
}

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$summary = "$(@($rows | Where-Object Status -eq 'OK').Count) OK, $(@($rows | Where-Object Status -eq 'WARN').Count) WARN, $(@($rows | Where-Object Status -eq 'FAIL').Count) FAIL"
$files = Write-MigReport -Job $job -Title 'Post-migration validation' -FileName 'migration-validation' -Summary ([ordered]@{ VMs = $rows.Count; OK = @($rows | Where-Object Status -eq 'OK').Count; Failures = @($rows | Where-Object Status -eq 'FAIL').Count; 'DNS wait (min)' = [math]::Round(((Get-Date) - $waitStart).TotalMinutes, 1) }) -Sections @(
    (New-PortalReportSection -Title 'Migrated VMs' -Rows $rows)
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summary; vms = $facts.ToArray() })
if (@($rows | Where-Object { $_.Failures -match 'port group|NO NICs|not connected' }).Count) { Write-MigLog -Level WARN "Some NICs are on no / the wrong port group: use Recovery > 'Fix port groups'." }
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Summary = $summary
                   Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Fqdn) $($_.IPs) DNS $($_.Dns) $($_.Failures) $($_.Warnings)".Trim() }); Report = $files[0].name }
