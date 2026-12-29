#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 5 (optional) - Windows network mode before the move, per VM:
      Keep            nothing changes;
      Freeze          DHCP -> static NOW with the exact values the adapter has (IP / prefix / gateway / DNS), so the VM
                      keeps its address even without its DHCP server after the move (link-local adapters are skipped,
                      any error puts the adapter back on DHCP);
      DhcpAtNextBoot  arms a one-time SYSTEM task that, at the first boot after the move, switches every static adapter
                      to DHCP, waits for the lease, registers and VERIFIES the DNS record, and restores the original
                      static values when no lease arrives (up to 3 boots). It fires at the NEXT boot whatever the
                      reason: arm it right before the final sync.
.DESCRIPTION
    Runs AS the break-glass account verified in step 4 (a successful login proves the way back in exists), so the
    separate "local admin present" safety checks of the original scripts are not repeated. Linux VMs only take Keep
    (change their address with the re-IP step after the move).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [Parameter(Mandatory)] [string] $Changes,
    [int] $DhcpWaitMinutes = 10,
    [int] $DnsVerifyMinutes = 10,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'network-mode' -Context $Context -DryRun $DryRun
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required
$la = Get-MigFacts -Job $job -Step 'local-admin' -Required
if ($DhcpWaitMinutes -lt 1 -or $DhcpWaitMinutes -gt 60) { throw 'DHCP wait must be 1-60 minutes.' }
if ($DnsVerifyMinutes -lt 1 -or $DnsVerifyMinutes -gt 30) { throw 'DNS verification must be 1-30 minutes.' }

# Parse and validate the plan before touching anything.
$plan = [ordered]@{}; $errors = [System.Collections.Generic.List[string]]::new()
foreach ($line in @($Changes -split "\r?\n")) {
    $l = ($line -replace '#.*$', '').Trim()
    if (-not $l) { continue }
    if ($l -notmatch '^([^=\s]+)\s*=\s*(Keep|Freeze|DhcpAtNextBoot)$') { $errors.Add("'$l': expected NAME=Keep|Freeze|DhcpAtNextBoot"); continue }
    $n = $Matches[1]; $m = $Matches[2]
    $v = @($pre.vms) | Where-Object { $_.name -ieq $n } | Select-Object -First 1
    if (-not $v) { $errors.Add("'$n' is not a VM of this wave"); continue }
    if ($plan.Contains($v.name)) { $errors.Add("'$n' is listed twice"); continue }
    if ($m -ne 'Keep') {
        if ($v.family -ne 'windows') { $errors.Add("${n}: only Windows VMs change mode here (re-IP Linux VMs after the move)"); continue }
        if (-not $v.guestAccess) { $errors.Add("${n}: no guest login (owner-managed)"); continue }
        $lv = @($la.vms) | Where-Object { $_.name -ieq $n } | Select-Object -First 1
        if (-not $lv -or $lv.status -eq 'FAIL' -or -not (Get-MigVal $lv 'verified' $false)) { $errors.Add("${n}: the break-glass account is not verified on this VM (step 4)"); continue }
    }
    $plan[$v.name] = $m
}
if ($errors.Count) { throw ('The plan is not valid: ' + ($errors -join '; ')) }
$todo = @($plan.Keys | Where-Object { $plan[$_] -ne 'Keep' })
Write-MigLog -Level STEP "Plan: $(@($plan.Keys | ForEach-Object { "$_=$($plan[$_])" }) -join ', ')$(if (-not $todo.Count) { ' (nothing to change)' })"

$admin = Get-MigCredential -Job $job -Key localAdmin
$user = Get-MigLocalAdminName -Job $job
$login = [pscredential]::new($user, $admin.Password)
$base = Get-MigWindowsBase -Job $job
$boot = (Get-MigTemplate -Name 'win-revert-to-dhcp.ps1').Replace('__TASK_NAME__', $base.bootTaskName).Replace('__DATA_FOLDER__', $base.dataFolder)
$bootB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($boot))

$rows = [System.Collections.Generic.List[object]]::new()
$facts = [System.Collections.Generic.List[object]]::new()
$sessions = if ($todo.Count) { Connect-MigSites -Job $job -Codes @($todo | ForEach-Object { $n = $_; (@($pre.vms) | Where-Object { $_.name -eq $n }).site } | Select-Object -Unique) } else { [ordered]@{} }
try {
    foreach ($n in $plan.Keys) {
        $m = $plan[$n]
        $v = @($pre.vms) | Where-Object { $_.name -eq $n } | Select-Object -First 1
        $row = [ordered]@{ VMName = $n; Mode = $m; Status = 'OK'; Action = ''; Adapters = ''; Detail = '' }
        try {
            if ($m -eq 'Keep') { $row.Action = 'Unchanged'; continue }
            if (-not $sessions.Contains($v.site)) { throw "site $($v.site) did not answer" }
            $srv = $sessions[$v.site]
            $vm = @(Find-MigVm -Server $srv -Id $v.id -Name $v.name) | Select-Object -First 1
            if (-not $vm) { throw "not found in site $($v.site)" }
            if ([string]$vm.PowerState -ne 'PoweredOn' -or (Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { throw 'the VM must be powered on with VMware Tools running' }
            if ($m -eq 'Freeze') {
                $g = Invoke-MigGuest -Vm $vm -Server $srv -Family windows -Credentials @($login) -Description 'DHCP -> static (same values)' `
                    -Script (New-MigWindowsScript -Template 'win-dhcp-to-static.ps1' -Payload ([ordered]@{ dryRun = $DryRun }))
                if (-not $g.Ok) { throw $g.Error }
                $ads = @($g.Data.adapters)
                $row.Action = $(if (-not $ads.Count) { 'NoDhcpAdapters' } else { (@($ads | ForEach-Object { $_.action }) | Select-Object -Unique) -join ', ' })
                $row.Adapters = (@($ads | ForEach-Object { "$($_.alias) $($_.ip)/$($_.prefix) gw $($_.gateway) dns $(@($_.dns) -join ',') -> $($_.action)$(if ($_.detail) { " ($($_.detail))" })" }) -join '; ')
                if ($g.Data.status -ne 'OK') { throw "$($row.Adapters) $($g.Data.detail)".Trim() }
                if (@($ads | Where-Object { [int]$_.extra -gt 0 }).Count) { $row.Status = 'WARN'; $row.Detail = 'secondary DHCP addresses are not kept' }
            }
            else {
                $p = [ordered]@{ dryRun = $DryRun; taskName = $base.bootTaskName; dataFolder = $base.dataFolder; waitMinutes = $DhcpWaitMinutes; dnsVerifyMinutes = $DnsVerifyMinutes; scriptB64 = $bootB64 }
                $g = Invoke-MigGuest -Vm $vm -Server $srv -Family windows -Credentials @($login) -Description 'arm static -> DHCP at next boot' `
                    -Script (New-MigWindowsScript -Template 'win-arm-dhcp.ps1' -Payload $p)
                if (-not $g.Ok) { throw $g.Error }
                $row.Action = [string]$g.Data.action
                $row.Adapters = (@($g.Data.adapters) | ForEach-Object { "$($_.alias) $($_.ip)/$($_.prefix)$(if ([int]$_.secondary -gt 0) { " (+$($_.secondary) secondary: dropped on DHCP)" })" }) -join '; '
                if ($g.Data.status -ne 'OK') { throw "$($g.Data.action): $($g.Data.detail)" }
                if ($row.Action -eq 'NoStaticAdapters') { $row.Status = 'WARN'; $row.Detail = 'no static adapter: nothing armed' }
                elseif ($row.Action -match 'Rearm') { $row.Status = 'WARN'; $row.Detail = 'the task was already armed: re-armed (attempt counter reset)' }
                else { $row.Detail = "fires at the NEXT boot (task limit $($g.Data.timeLimitMinutes) min) - do not reboot before the final sync" }
                if (@($g.Data.adapters | Where-Object { [int]$_.secondary -gt 0 }).Count) { $row.Status = 'WARN'; $row.Detail += '; secondary addresses are dropped on DHCP' }
            }
        }
        catch { $row.Status = 'FAIL'; $row.Detail = $_.Exception.Message; if (-not $row.Action) { $row.Action = 'Failed' } }
        finally {
            $rows.Add($row); $facts.Add([ordered]@{ name = $n; mode = $m; action = $row.Action; status = $row.Status })
            Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } elseif ($row.Status -eq 'WARN') { 'WARN' } else { 'OK' }) "${n}: $m -> $($row.Action) $($row.Adapters) $($row.Detail)"
        }
    }
}
finally { Disconnect-MigSites -Sessions $sessions -Job $job }

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$files = Write-MigReport -Job $job -Title 'Migration network mode' -FileName 'migration-network-mode' -Summary ([ordered]@{ VMs = $rows.Count; Changed = @($rows | Where-Object { $_.Mode -ne 'Keep' -and $_.Status -ne 'FAIL' }).Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'Mode', 'Status', 'Action', 'Adapters', 'Detail'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = "$(@($rows | Where-Object Mode -eq 'Freeze').Count) frozen, $(@($rows | Where-Object Mode -eq 'DhcpAtNextBoot').Count) armed for DHCP"; vms = $facts.ToArray() })
return [ordered]@{ Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Mode): $($_.Action) $($_.Adapters) $($_.Detail)".Trim() }); Report = $files[0].name }
