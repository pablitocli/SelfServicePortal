#Requires -Version 7.2
<#
.SYNOPSIS
    Migration step 4 - break-glass account on every VM of the wave (Windows local administrator / Linux sudo user).
.DESCRIPTION
    The account (name + password: vault entry operations.migration.credentials.localAdmin) is the way back into a VM
    after the move, when the domain or the network may not work yet. One step for both OS families (from the
    pre-flight), through VMware Tools with the guest credentials of the vault:
      Windows: created (or its password reset, when the portal created it before), never expires, member of the
               local Administrators group BY SID (works on localized Windows); an account the portal creates is
               recorded (SID) so the clean-up step removes only accounts the portal created. An existing account of
               that name is only taken over with "take over existing accounts". Then a guest login AS the new
               account proves it exists, has the right password and an elevated administrator token - this replaces
               the "local admin present" checks the DHCP / static steps used to repeat.
      Linux:   useradd with the portal tag in the comment field, password via chpasswd (stdin), never expires, sudo
               through wheel / sudo when sudoers really grants it (checked with sudo -l), otherwise a validated
               /etc/sudoers.d drop-in. A half-created account is removed again. sshd is reported, never changed.
    VMs marked "no guest login" in the pre-flight are skipped (owner-managed).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $WaveId,
    [Parameter(Mandatory)] [string] $Site,
    [bool] $DryRun,
    [bool] $TakeOverExisting,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -DisableNameChecking
$job = Initialize-MigJob -WaveId $WaveId -Step 'local-admin' -Context $Context -DryRun $DryRun
$set = $job.Settings
$pre = Get-MigFacts -Job $job -Step 'preflight' -Required

$admin = Get-MigCredential -Job $job -Key localAdmin
$user = Get-MigLocalAdminName -Job $job
$adminPw = $admin.GetNetworkCredential().Password
$adminLogin = [pscredential]::new($user, $admin.Password)          # local account login for the probe
$vms = @($pre.vms)
$needWin = @($vms | Where-Object { $_.family -eq 'windows' -and $_.guestAccess }).Count -gt 0
$needLin = @($vms | Where-Object { $_.family -eq 'linux' -and $_.guestAccess }).Count -gt 0
$credWin = if ($needWin) { Get-MigCredential -Job $job -Key guestWindows } else { $null }
$credLin = if ($needLin) { Get-MigCredential -Job $job -Key guestLinux } else { $null }
if ($needLin -and $user -notmatch '^[a-z_][a-z0-9_-]{0,31}$') { throw "'$user' is not a valid Linux user name (lower case letters, digits, _ -)." }
$base = Get-MigWindowsBase -Job $job

$rows = [System.Collections.Generic.List[object]]::new()
$facts = [System.Collections.Generic.List[object]]::new()
$sessions = Connect-MigSites -Job $job -Codes @($vms | ForEach-Object { $_.site } | Where-Object { $_ } | Select-Object -Unique)
try {
    foreach ($v in $vms) {
        $row = [ordered]@{ VMName = $v.name; OS = $v.family; Status = ''; Action = ''; Detail = '' }
        $f = [ordered]@{ name = $v.name; family = $v.family; action = ''; owned = $false; preExisted = $false; status = '' }
        try {
            if (-not $v.guestAccess) { $row.Status = 'WARN'; $row.Action = 'Skipped'; $row.Detail = 'no guest login (owner-managed VM)'; continue }
            if (-not $v.family) { throw 'guest OS family unknown (pre-flight)' }
            if (-not $sessions.Contains($v.site)) { throw "source site $($v.site) did not answer" }
            $srv = $sessions[$v.site]
            $vm = @(Find-MigVm -Server $srv -Id $v.id -Name $v.name) | Select-Object -First 1
            if (-not $vm) { throw "not found in site $($v.site) any more" }
            if ([string]$vm.PowerState -ne 'PoweredOn' -or (Get-MigToolsStatus $vm) -ne 'guestToolsRunning') { throw "the VM must be powered on with VMware Tools running (now $($vm.PowerState), Tools $(Get-MigToolsStatus $vm))" }
            if ($v.family -eq 'windows') {
                $p = [ordered]@{ user = $user; password = $adminPw; description = [string]$set.localAdmin.description; waveId = $job.Wave.id; takeOver = $TakeOverExisting; markerKey = $base.markerKey; dryRun = $DryRun }
                $g = Invoke-MigGuest -Vm $vm -Server $srv -Family windows -Credentials @($credWin, $adminLogin) -Description "create break-glass account '$user'" -Sensitive -Secrets @($adminPw) `
                    -Script (New-MigWindowsScript -Template 'win-localadmin-create.ps1' -Payload $p)
                if (-not $g.Ok) { throw $g.Error }
                $d = $g.Data
                $row.Action = "$($d.action)$(if ($d.group) { " / group: $($d.group)" })"; $f.action = [string]$d.action; $f.owned = [bool]$d.owned; $f.preExisted = [bool]$d.preExisted
                if ($d.status -ne 'OK') { throw "$($d.action): $($d.detail)" }
                if (-not $DryRun -and $d.action -ne 'Skipped') {
                    $pr = Invoke-MigGuest -Vm $vm -Server $srv -Family windows -Credentials @($adminLogin) -Description "log in as '$user' (proof)" `
                        -Script (New-MigWindowsScript -Template 'win-localadmin-probe.ps1' -Payload ([ordered]@{ user = $user }))
                    if (-not $pr.Ok) { throw "the account was set, but a guest login with it failed: $($pr.Error)" }
                    if (-not $pr.Data.adminMember) { throw "the login works but '$user' is not in the Administrators group" }
                    if (-not $pr.Data.elevated) { throw "the login works but the token is not elevated (UAC remote restrictions): guest steps with this account would fail" }
                    $row.Detail = "login as $($pr.Data.identity) verified (elevated administrator)"
                    $f['verified'] = $true
                }
            }
            else {
                $vars = [ordered]@{ U = $user; MARK = [string]$set.localAdmin.linuxTag; PWB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($adminPw))
                                    TAKEOVER = $(if ($TakeOverExisting) { 'yes' } else { 'no' }); GROUPS_PREF = (@($set.localAdmin.linuxSudoGroups) -join ' '); DRYRUN = $(if ($DryRun) { 'yes' } else { 'no' }) }
                $g = Invoke-MigGuest -Vm $vm -Server $srv -Family linux -Credentials @($credLin) -Description "create break-glass user '$user'" -Sensitive -Secrets @($adminPw, $vars.PWB64) `
                    -Script (New-MigLinuxScript -Template 'linux-user-create.sh' -Vars $vars)
                if (-not $g.Ok) { throw $g.Error }
                $res = Get-MigLinuxValue $g.Data 'result'; $state = Get-MigLinuxValue $g.Data 'state'
                $f.action = $state; $f.owned = ($state -in 'created', 'ours', 'would-create'); $f.preExisted = ($state -in 'ours', 'existing-taken', 'foreign')
                $row.Action = "$state$(if (Get-MigLinuxValue $g.Data 'group') { " / sudo via $(Get-MigLinuxValue $g.Data 'group')" })"
                if ($res -ne 'ok') { throw "$state - $(Get-MigLinuxValue $g.Data 'detail' $res)" }
                $ssh = Get-MigLinuxValue $g.Data 'ssh_password'
                if ($ssh -eq 'no') { $row.Detail = 'sshd does not allow passwords: use the VM console (or keys) with this account' }
                elseif (Get-MigLinuxValue $g.Data 'ssh_allowusers') { $row.Detail = "sshd AllowUsers is set ($(Get-MigLinuxValue $g.Data 'ssh_allowusers')): the account may not be allowed in over SSH" }
            }
            $row.Status = $(if ($row.Detail -match 'sshd') { 'WARN' } else { 'OK' })
        }
        catch { $row.Status = 'FAIL'; $row.Detail = $_.Exception.Message; if (-not $row.Action) { $row.Action = 'Failed' } }
        finally {
            $f.status = $row.Status; $facts.Add($f); $rows.Add($row)
            Write-MigLog -Level $(if ($row.Status -eq 'FAIL') { 'ERROR' } elseif ($row.Status -eq 'WARN') { 'WARN' } else { 'OK' }) "$($v.name): $($row.Action) $($row.Detail)"
        }
    }
}
finally { Disconnect-MigSites -Sessions $sessions -Job $job }

$verdict = Get-MigOverall -Statuses @($rows | ForEach-Object { $_.Status })
$summary = "$(@($rows | Where-Object Status -ne 'FAIL').Count) of $($rows.Count) VM(s) ready with '$user'"
$files = Write-MigReport -Job $job -Title 'Migration break-glass account' -FileName 'migration-local-admin' -Summary ([ordered]@{ VMs = $rows.Count; Failed = @($rows | Where-Object Status -eq 'FAIL').Count; Account = $user }) -Sections @(
    (New-PortalReportSection -Title 'Per VM' -Rows $rows -Columns @('VMName', 'OS', 'Status', 'Action', 'Detail'))
)
Save-MigFacts -Job $job -Facts ([ordered]@{ verdict = $verdict; summary = $summary; user = $user; vms = $facts.ToArray() })
return [ordered]@{
    Verdict = $verdict; Mode = $(if ($DryRun) { 'Validate' } else { 'Run' }); Account = $user; Summary = $summary
    Details = @($rows | ForEach-Object { "$($_.VMName) [$($_.Status)] $($_.Action) $($_.Detail)".Trim() }); Report = $files[0].name
}
