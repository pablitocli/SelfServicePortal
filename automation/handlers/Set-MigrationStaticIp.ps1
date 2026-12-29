#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 9 (optional) - re-IP static adapters of restored VMs through VMware Tools (Windows and Linux).
.DESCRIPTION
    One line per adapter to change:  VM;MAC;NEW-IP/PREFIX;GATEWAY;DNS1,DNS2   ('keep' keeps a value, an empty gateway /
    DNS removes it). The form is pre-filled with the static adapters the pre-flight recorded.
    Checked before anything changes: the VM is part of the wave; IPv4 syntax; prefix 1-32 or a contiguous mask; the
    address is usable for a host (not network / broadcast / loopback / multicast / link-local); the gateway is not the
    address itself and is inside the new subnet (unless allowed); every DNS server is IPv4.
    In the guest (read and change in the same job, so the values cannot be stale):
      Windows  the adapter is found by MAC and must still hold the address that was read; a VM whose "DHCP at next
               boot" task is still armed is left alone (its adapters become DHCP at the next boot) unless the task is
               cancelled; only the old and the new address are touched (secondaries stay); any error rolls back.
      Linux    the tool that owns the configuration is used (netplan / NetworkManager / ifcfg / ifupdown), with a
               backup in the guest, a verification of address and default route, and an automatic roll-back.
    Runs first as the break-glass account (the domain may not be reachable yet), then with the guest credential.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [Parameter(Mandatory)] [string] $Changes,
    [bool] $CancelArmedBootTask,
    [bool] $AllowGatewayOutsideSubnet,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'reip' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$res = Get-MigFacts -Job $job -Step 'restore' -Required
$target = $Context.VIServer

# ---------------- parse and validate every line first
$plan = [System.Collections.Generic.List[object]]::new(); $errors = [System.Collections.Generic.List[string]]::new()
foreach ($line in @($Changes -split "\r?\n")) {
    $l = ($line -replace '#.*$', '').Trim()
    if (-not $l) { continue }
    $f = @($l -split ';' | ForEach-Object { $_.Trim() })
    if ($f.Count -lt 3 -or $f.Count -gt 5) { $errors.Add("'$l': expected VM;MAC;IP/PREFIX;GATEWAY;DNS"); continue }
    $v = @($pre.vms) | Where-Object { $_.name -ieq $f[0] } | Select-Object -First 1
    if (-not $v) { $errors.Add("'$($f[0])' is not a VM of this wave"); continue }
    $mac = $f[1].ToLowerInvariant() -replace '-', ':'
    if ($mac -notmatch '^([0-9a-f]{2}:){5}[0-9a-f]{2}$') { $errors.Add("$($v.name): '$($f[1])' is not a MAC address"); continue }
    if ($f[2] -notmatch '^([^/]+)/(.+)$') { $errors.Add("$($v.name): '$($f[2])' must be IP/PREFIX (or IP/MASK)"); continue }
    $ip = $Matches[1].Trim(); $pfx = ConvertTo-MigPrefix $Matches[2]
    if ($pfx -lt 1) { $errors.Add("$($v.name): '$($Matches[2])' is not a prefix (1-32) or a contiguous mask"); continue }
    $why = Test-MigHostAddress -Ip $ip -Prefix $pfx
    if ($why) { $errors.Add("$($v.name): $ip is $why"); continue }
    $gw = if ($f.Count -ge 4) { $f[3] } else { 'keep' }
    if ($gw -and $gw -ne 'keep') {
        if (-not (Test-MigIPv4 $gw)) { $errors.Add("$($v.name): gateway '$gw' is not an IPv4 address"); continue }
        if ($gw -eq $ip) { $errors.Add("$($v.name): the gateway cannot be the address itself"); continue }
        if (-not $AllowGatewayOutsideSubnet -and -not (Test-MigSameSubnet $ip $gw $pfx)) { $errors.Add("$($v.name): gateway $gw is outside $ip/$pfx (allow it explicitly if that is intended)"); continue }
    }
    $dns = if ($f.Count -ge 5) { $f[4] } else { 'keep' }
    if ($dns -and $dns -ne 'keep') {
        $bad = @($dns -split '[,\s]+' | Where-Object { $_ -and -not (Test-MigIPv4 $_) })
        if ($bad.Count) { $errors.Add("$($v.name): DNS '$($bad -join ', ')' is not IPv4"); continue }
    }
    if (@($plan | Where-Object { $_.Name -eq $v.name -and $_.Mac -eq $mac }).Count) { $errors.Add("$($v.name) $mac is listed twice"); continue }
    if (-not $v.guestAccess) { $errors.Add("$($v.name): no guest login (owner-managed) - the owner changes its IP"); continue }
    $plan.Add([pscustomobject]@{ Name = $v.name; Family = $v.family; Mac = $mac; Ip = $ip; Prefix = $pfx; Gw = $gw; Dns = $dns })
}
if ($errors.Count) { throw ('The changes are not valid: ' + ($errors -join '; ')) }
if (-not $plan.Count) { throw 'No change is listed (uncomment / edit at least one line).' }

$admin = Get-MigCredential -Job $job -Key localAdmin
$user = Get-MigLocalAdminName -Job $job
$adminLogin = [pscredential]::new($user, $admin.Password)
$credWin = if (@($plan | Where-Object Family -eq 'windows').Count) { Get-MigCredential -Job $job -Key guestWindows -Optional } else { $null }
$credLin = if (@($plan | Where-Object Family -eq 'linux').Count) { Get-MigCredential -Job $job -Key guestLinux } else { $null }
$base = Get-MigWindowsBase -Job $job

$rows = [System.Collections.Generic.List[object]]::new()
$cache = @{}
foreach ($p in $plan) {
    $row = [ordered]@{ VMName = $p.Name; MAC = $p.Mac; PortGroup = ''; Old = ''; New = ''; Status = 'OK'; Action = ''; Detail = '' }
    try {
        $rv = @($res.vms) | Where-Object { $_.name -eq $p.Name } | Select-Object -First 1
        $vm = @(Find-MigVm -Server $target -Id ([string](Get-MigVal $rv 'targetVmId' '')) -Name $p.Name) | Select-Object -First 1
        if (-not $vm) { throw "not found in $Site" }
        if ([string]$vm.PowerState -ne 'PoweredOn' -or (Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { throw 'the VM must be powered on with VMware Tools running' }
        $nic = @(Get-NetworkAdapter -VM $vm -Server $target) | Where-Object { ([string]$_.MacAddress).ToLowerInvariant() -eq $p.Mac } | Select-Object -First 1
        if (-not $nic) { throw "the VM has no vNIC with MAC $($p.Mac)" }
        $row.PortGroup = [string]$nic.NetworkName
        if ($p.Family -eq 'windows') {
            $creds = @($adminLogin, $credWin)
            if (-not $cache.ContainsKey($p.Name)) {
                $g = Invoke-MigGuest -Vm $vm -Server $target -Family windows -Credentials $creds -Description 'read network (re-IP)' -Script (New-MigWindowsScript -Template 'win-inventory.ps1' -Payload $base)
                if (-not $g.Ok) { throw "guest read failed: $($g.Error)" }
                $cache[$p.Name] = $g.Data
                if ($g.Data.bootTask -eq 'Armed') {
                    if (-not $CancelArmedBootTask) { $cache[$p.Name]['blocked'] = 'its "DHCP at next boot" task is still armed: the adapters switch to DHCP at the next boot (cancel the task to keep them static)' }
                    elseif (-not $DryRun) {
                        $c = Invoke-MigGuest -Vm $vm -Server $target -Family windows -Credentials $creds -Description 'cancel the DHCP boot task' -Script (New-MigWindowsScript -Template 'win-cancel-boot-task.ps1' -Payload ([ordered]@{ taskName = $base.bootTaskName; dataFolder = $base.dataFolder }))
                        if (-not $c.Ok -or $c.Data.status -ne 'OK') { $cache[$p.Name]['blocked'] = "the DHCP boot task could not be cancelled: $($c.Error)$($c.Data.detail)" }
                        else { Write-MigLog -Level OK "$($p.Name): DHCP boot task cancelled." }
                    }
                }
            }
            $d = $cache[$p.Name]
            if ($d.Contains('blocked')) { $row.Status = 'WARN'; $row.Action = 'BootTaskArmed'; $row.Detail = $d.blocked; continue }
            $a = @($d.adapters) | Where-Object { [string]$_.mac -eq $p.Mac } | Select-Object -First 1
            if (-not $a) { throw "no IPv4-configured adapter with MAC $($p.Mac) in the guest" }
            if ($a.dhcp) { $row.Status = 'WARN'; $row.Action = 'Dhcp'; $row.Detail = 'the adapter is on DHCP - left alone'; continue }
            $oldIp = [string](@($a.addresses)[0].ip); $oldPfx = [int](@($a.addresses)[0].prefix); $oldGw = [string](@($a.gateways) | Select-Object -First 1); $oldDns = @($a.dns)
            $newGw = if ($p.Gw -eq 'keep') { $oldGw } else { $p.Gw }
            $newDns = if ($p.Dns -eq 'keep') { $oldDns } else { @($p.Dns -split '[,\s]+' | Where-Object { $_ }) }
            $row.Old = "$oldIp/$oldPfx gw $oldGw dns $($oldDns -join ',')"; $row.New = "$($p.Ip)/$($p.Prefix) gw $newGw dns $($newDns -join ',')"
            if ($oldIp -eq $p.Ip -and $oldPfx -eq $p.Prefix -and $oldGw -eq $newGw -and (($oldDns -join ',') -eq ($newDns -join ','))) { $row.Action = 'Unchanged'; continue }
            $pl = [ordered]@{ mac = $p.Mac; dryRun = $DryRun; old = [ordered]@{ ip = $oldIp; prefix = $oldPfx; gw = $oldGw; dns = $oldDns }; new = [ordered]@{ ip = $p.Ip; prefix = $p.Prefix; gw = $newGw; dns = $newDns } }
            $g = Invoke-MigGuest -Vm $vm -Server $target -Family windows -Credentials $creds -Description "re-IP $($p.Mac)" -Script (New-MigWindowsScript -Template 'win-set-static.ps1' -Payload $pl)
            if (-not $g.Ok) { throw $g.Error }
            $st = [string]$g.Data.status
            $row.Action = switch ($st) { 'OK' { 'Changed' } 'WouldChange' { 'WouldChange' } 'RolledBack' { 'RolledBack' } 'Stale' { 'Stale' } 'Dhcp' { 'Dhcp' } default { $st } }
            $row.Detail = "$($g.Data.detail) now: $($g.Data.ip)".Trim()
            if ($st -in 'RolledBack', 'FailedNoRollback', 'Failed', 'Stale') { $row.Status = 'FAIL' }
        }
        else {
            if (-not $cache.ContainsKey($p.Name)) {
                $g = Invoke-MigGuest -Vm $vm -Server $target -Family linux -Credentials @($credLin) -Description 'read network (re-IP)' -Script (New-MigLinuxScript -Template 'linux-inventory.sh' -Vars ([ordered]@{ DISK_FULL_PCT = 90 }))
                if (-not $g.Ok) { throw "guest read failed: $($g.Error)" }
                $cache[$p.Name] = ConvertTo-MigLinuxInfo -Map $g.Data
            }
            $li = $cache[$p.Name]
            if (@('netplan', 'NetworkManager', 'ifcfg', 'ifupdown') -notcontains $li.netMgr) { $row.Status = 'WARN'; $row.Action = 'Unsupported'; $row.Detail = "network configured by '$($li.netMgr)': change it by hand"; continue }
            $i = @($li.interfaces) | Where-Object { $_.mac -eq $p.Mac } | Select-Object -First 1
            if (-not $i) { throw "no interface with MAC $($p.Mac) and a global IPv4 in the guest" }
            if ($i.dynamic) { $row.Status = 'WARN'; $row.Action = 'Dhcp'; $row.Detail = 'the interface is on DHCP - left alone'; continue }
            if ($i.name -notmatch '^[A-Za-z0-9_.:@-]{1,32}$') { throw "unusual interface name '$($i.name)'" }
            $first = @($i.addresses)[0]; $oldIp = ($first -split '/')[0]; $oldPfx = [int]($first -split '/')[1]
            $others = @(@($i.addresses) | Select-Object -Skip 1)
            $newGw = if ($p.Gw -eq 'keep') { [string]$i.gateway } else { $p.Gw }
            $newDns = if ($p.Dns -eq 'keep') { @($i.dns) } else { @($p.Dns -split '[,\s]+' | Where-Object { $_ }) }
            $row.Old = "$oldIp/$oldPfx gw $($i.gateway) dns $(@($i.dns) -join ',')"; $row.New = "$($p.Ip)/$($p.Prefix) gw $newGw dns $($newDns -join ',')"
            if ($oldIp -eq $p.Ip -and $oldPfx -eq $p.Prefix -and [string]$i.gateway -eq $newGw -and ((@($i.dns) -join ',') -eq ($newDns -join ','))) { $row.Action = 'Unchanged'; continue }
            if ($li.netMgr -eq 'netplan' -and $li.cloudInit -eq 'enabled') { $row.Detail = 'cloud-init is enabled: it may rewrite netplan at a later boot. ' }
            $vars = [ordered]@{ MGR = $li.netMgr; IFC = $i.name; MAC = $p.Mac; OLD_IP = $oldIp; OLD_PFX = $oldPfx; OLD_MASK = (ConvertTo-MigMask $oldPfx); OLD_GW = [string]$i.gateway; OLD_DNS = (@($i.dns) -join ' ')
                                NEW_IP = $p.Ip; NEW_PFX = $p.Prefix; NEW_MASK = (ConvertTo-MigMask $p.Prefix); NEW_GW = $newGw; NEW_DNS = ($newDns -join ' '); OTHERS = ($others -join ' ')
                                BKROOT = [string]$set.linux.backupFolder; DRYRUN = $(if ($DryRun) { 'yes' } else { 'no' }) }
            $g = Invoke-MigGuest -Vm $vm -Server $target -Family linux -Credentials @($credLin) -Description "re-IP $($i.name)" -Script (New-MigLinuxScript -Template 'linux-set-static.sh' -Vars $vars)
            if (-not $g.Ok) { throw $g.Error }
            $st = Get-MigLinuxValue $g.Data 'status'
            $row.Action = switch ($st) { 'ok' { 'Changed' } 'would-change' { 'WouldChange' } 'rolledback' { 'RolledBack' } 'stale' { 'Stale' } 'unsupported' { 'Unsupported' } default { 'Failed' } }
            $row.Detail += "$(Get-MigLinuxValue $g.Data 'detail') backup: $(Get-MigLinuxValue $g.Data 'backup')$(if ((Get-MigLinuxValue $g.Data 'stale_old') -eq 'yes') { '; the old address is still present' })$(if ((Get-MigLinuxValue $g.Data 'gw_ping') -eq 'no') { '; the gateway does not answer ping' })".Trim()
            if ($row.Action -in 'RolledBack', 'Failed', 'Stale') { $row.Status = 'FAIL' }
            elseif ($row.Action -eq 'Changed' -and $li.adJoin -notlike 'joined:*') { $row.Detail += ' - not domain-joined: update its DNS record by hand' }
        }
        if ($row.Action -eq 'Changed') {
            $seen = $false
            for ($t = 0; $t -lt 6 -and -not $seen; $t++) { Start-Sleep -Seconds 10; $seen = (Get-MigVmIPv4 -Vm (Get-VM -Id $vm.Id -Server $target)) -contains $p.Ip }
            if (-not $seen) { $row.Detail += ' (VMware Tools does not report the new address yet)' }
        }
    }
    catch { $row.Status = 'FAIL'; $row.Action = 'Failed'; $row.Detail = $_.Exception.Message }
    finally {
        $rows.Add($row)
        Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } elseif ($row.Status -eq 'WARN') { 'WARN' } else { 'OK' }) "$($p.Name) $($p.Mac): $($row.Action) $($row.Old) -> $($row.New) $($row.Detail)"
    }
}

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$files = Write-MigReport -Job $job -Title 'Migration re-IP' -FileName 'migration-reip' -Summary ([ordered]@{ Adapters = $rows.Count; Changed = @($rows | Where-Object Action -eq 'Changed').Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
    (New-PortalReportSection -Title 'Per adapter' -Rows $rows -Columns @('VMName', 'MAC', 'PortGroup', 'Old', 'New', 'Status', 'Action', 'Detail'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = "$(@($rows | Where-Object Action -eq 'Changed').Count) adapter(s) changed, $(@($rows | Where-Object Status -eq 'FAIL').Count) failed"
                                            changes = @($rows | ForEach-Object { [ordered]@{ name = $_.VMName; mac = $_.MAC; old = $_.Old; new = $_.New; action = $_.Action; status = $_.Status } }) })
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Details = @($rows | ForEach-Object { "$($_.VMName) $($_.MAC) [$($_.Status)] $($_.Action): $($_.Old) -> $($_.New) $($_.Detail)".Trim() }); Report = $files[0].name }
