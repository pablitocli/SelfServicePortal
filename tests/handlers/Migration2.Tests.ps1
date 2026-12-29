#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of the migration handlers that prepare and re-address the guests (break-glass account, network mode,
    re-IP) and of the pre-flight inventory. PowerCLI, the vCenter connection and Invoke-VMScript are stubbed; the guest
    answers are simulated per template (Windows: "__SSP_JSON=" line; Linux: "##L##key=value" lines).
    Not covered here (they need the Veeam PowerShell module): backup job, readiness, final sync, restore, rollback,
    validation.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Migration (guest steps, pre-flight)'
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Migration.psm1') -Force -Global -DisableNameChecking

#region Stubs ----------------------------------------------------------------------------------------------------
$global:M2VMs = [ordered]@{}            # "<vCenter>|<name>" -> VM
function global:New-M2Vm {
    param([string] $Name, [string] $Vc = 'vc-src1.test.local', [ValidateSet('windows', 'linux')] [string] $Os = 'windows', [string] $Power = 'PoweredOn',
          [string] $Tools = 'guestToolsRunning', [string] $Mac = '', [string] $Ip = '', [int] $Prefix = 24, [string] $Gw = '10.0.1.1', [string[]] $Dns = @('10.0.0.53'),
          [object[]] $Disks, [object[]] $Snaps = @())
    $nics = @(if ($Mac) { [pscustomobject]@{ Mac = $Mac; Pg = 'PG-App'; Ip = $Ip; Prefix = $Prefix } })
    $gNet = @($nics | ForEach-Object { [pscustomobject]@{ MacAddress = $_.Mac; IpAddress = @($_.Ip); IpConfig = [pscustomobject]@{ IpAddress = @([pscustomobject]@{ IpAddress = $_.Ip; PrefixLength = $_.Prefix }) } } })
    $routes = @(if ($Gw) { [pscustomobject]@{ Network = '0.0.0.0'; PrefixLength = 0; Gateway = [pscustomobject]@{ IpAddress = $Gw } } })
    $stack = [pscustomobject]@{ IpRouteConfig = [pscustomobject]@{ IpRoute = $routes }; DnsConfig = [pscustomobject]@{ IpAddress = @($Dns) } }
    if (-not $PSBoundParameters.ContainsKey('Disks')) { $Disks = @([pscustomobject]@{ Name = 'Hard disk 1'; CapacityGB = 40; DiskType = 'Flat'; Persistence = 'Persistent' }) }
    $global:M2VMs["$Vc|$Name"] = [pscustomobject]@{
        Name = $Name; Id = "VirtualMachine-vm-$Name-$($Vc.Split('.')[0])"; Uid = "/VIServer=svc@$($Vc):443/VirtualMachine=vm-$Name/"; Vc = $Vc; PowerState = $Power; ProvisionedSpaceGB = 42
        Guest = [pscustomobject]@{ IPAddress = @($nics | ForEach-Object { $_.Ip } | Where-Object { $_ }); HostName = $Name.ToLower() }
        ExtensionData = [pscustomobject]@{
            Guest  = [pscustomobject]@{ ToolsRunningStatus = $Tools; GuestFamily = "$($Os)Guest"; Net = $gNet; IpStack = @($stack) }
            Config = [pscustomobject]@{ GuestId = $(if ($Os -eq 'windows') { 'windows2019srv_64Guest' } else { 'rhel9_64Guest' }) }
        }
        M2Nics = $nics; M2Disks = @($Disks); M2Snaps = @($Snaps); M2Gw = $Gw; M2Dns = @($Dns)
    }
}
function global:Get-VM {
    param($Name, $Id, $Server, $Location, [Parameter(ValueFromRemainingArguments)] $Rest)
    $all = @($global:M2VMs.Values)
    if ($Server) { $vc = [string](@($Server)[0].Name); $all = @($all | Where-Object { $_.Vc -eq $vc }) }
    if ($Id) { return @($all | Where-Object { $_.Id -eq $Id }) }
    if ($Name) { $n = [System.Management.Automation.WildcardPattern]::Unescape([string]$Name); return @($all | Where-Object { $_.Name -like $n }) }
    return $all
}
function global:Get-NetworkAdapter {
    param($VM, $Server, [Parameter(ValueFromRemainingArguments)] $Rest)
    $i = 0
    foreach ($n in @(@($VM)[0].M2Nics)) {
        $i++
        [pscustomobject]@{ Name = "Network adapter $i"; NetworkName = $n.Pg; MacAddress = $n.Mac; Type = 'Vmxnet3'; ConnectionState = [pscustomobject]@{ Connected = $true }; ExtensionData = $null }
    }
}
function global:Get-HardDisk { param($VM, [Parameter(ValueFromRemainingArguments)] $Rest) @(@($VM)[0].M2Disks) }
function global:Get-Snapshot { param($VM, [Parameter(ValueFromRemainingArguments)] $Rest) @(@($VM)[0].M2Snaps) }
function global:Start-Sleep { param([int] $Seconds, [int] $Milliseconds) }     # the re-IP step polls VMware Tools
$global:M2Connected = [System.Collections.Generic.List[string]]::new()
$global:M2Disconnected = [System.Collections.Generic.List[string]]::new()
function global:Connect-PortalVIServer { param($SiteCode) $global:M2Connected.Add([string]$SiteCode); [pscustomobject]@{ Name = "vc-$($SiteCode.ToLower()).test.local" } }
function global:Disconnect-PortalVIServer { param($Server) $global:M2Disconnected.Add([string]$Server.Name) }
function global:Get-PortalVaultSecret {
    param($Id, $Purpose, $ItemId, $Teams, $RequestId, $Actor)
    $u = switch ($Id) { 'migration-localadmin' { '.\mig-admin' } 'migration-guest-linux' { 'root' } default { 'CORP\svc-guest' } }
    [pscustomobject]@{ Credential = [pscredential]::new($u, (ConvertTo-SecureString "Pw-$Id-1!" -AsPlainText -Force)) }
}
function global:Get-PortalVaultEntry { param($Id) [pscustomobject]@{ id = $Id; username = $(if ($Id -eq 'migration-localadmin') { '.\mig-admin' } else { 'svc' }) } }

# Simulated guests: accounts per VM ('owned' = created by the portal, 'foreign' = pre-existing), their passwords, and
# per "<VM>|<template>" overrides merged into the answer (Throw = the guest operation fails with that message).
$global:M2Guest = [System.Collections.Generic.List[object]]::new()
$global:M2Accounts = @{}; $global:M2Passwords = @{}; $global:M2Answer = @{}
function global:Invoke-VMScript {
    param($VM, $Server, $GuestCredential, $ScriptText, $ScriptType, $ToolsWaitSecs, [Parameter(ValueFromRemainingArguments)] $Rest)
    $name = [string]$VM.Name; $user = [string]$GuestCredential.UserName
    $nics = @($VM.M2Nics)
    if ($ScriptType -eq 'Bash') {
        $vars = @{}
        foreach ($m in [regex]::Matches($ScriptText, "(?m)^([A-Z][A-Z0-9_]*)='([^']*)'$")) { $vars[$m.Groups[1].Value] = $m.Groups[2].Value }
        $tpl = if ($ScriptText -match 'create / reset the migration break-glass sudo user') { 'lcreate' } elseif ($ScriptText -match 'migration inventory of a Linux VM') { 'linv' }
               elseif ($ScriptText -match 'change the primary static IPv4') { 'lstatic' } else { 'other' }
        $global:M2Guest.Add([pscustomobject]@{ VM = $name; Vc = [string]$VM.Vc; Template = $tpl; Payload = $vars; User = $user })
        $ov = $global:M2Answer["$name|$tpl"]
        if ($ov -and $ov.Throw) { throw $ov.Throw }
        $o = [ordered]@{}
        switch ($tpl) {
            'lcreate' {
                $acct = $global:M2Accounts[$name]
                if ($acct -eq 'owned') { $o.state = 'ours' }
                elseif ($acct -and $vars.TAKEOVER -eq 'yes') { $o.state = 'existing-taken' }
                elseif ($acct) { $o.state = 'foreign'; $o.result = 'skipped'; $o.detail = "an account named $($vars.U) already exists and was not created by the portal" }
                elseif ($vars.DRYRUN -eq 'yes') { $o.state = 'would-create'; $o.result = 'ok' }
                else { $o.state = 'created'; $global:M2Accounts[$name] = 'owned' }
                if (-not $o.Contains('result')) {
                    if ($vars.DRYRUN -eq 'yes') { $o.result = 'ok' }
                    else {
                        $global:M2Passwords[$name] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($vars.PWB64))
                        $o.group = 'wheel'; $o.sudo = 'yes'; $o.ssh_password = 'yes'; $o.ssh_allowusers = ''; $o.result = 'ok'
                    }
                }
            }
            'linv' {
                $o.os = 'Rocky Linux 9.4'; $o.os_id = 'rocky'; $o.hostname = $name.ToLower(); $o.machine_id = 'present'; $o.net_mgr = 'NetworkManager'
                $i = 0
                $o['if'] = @($nics | ForEach-Object { $n = "eth$i"; $i++; "$n|$($_.Mac)|$($_.Ip)/$($_.Prefix)|no|$($VM.M2Gw)|$(@($VM.M2Dns) -join ',')|$n" })
                $o.cloud_init = 'absent'; $o.ad_join = 'none'; $o.iscsi_sessions = '0'; $o.time_sync = 'yes'; $o.sshd = 'active'; $o.listen_tcp = '22'
            }
            'lstatic' {
                if ($vars.DRYRUN -eq 'yes') { $o.status = 'would-change' }
                else { $o.status = 'ok'; $o.backup = '/var/lib/ssp-migration/backup-1'; $VM.Guest.IPAddress = @($vars.NEW_IP) }
            }
        }
        if ($ov) { foreach ($k in $ov.Keys) { $o[$k] = $ov[$k] } }
        $lines = foreach ($k in $o.Keys) { foreach ($v in @($o[$k])) { "##L##$k=$v" } }
        return [pscustomobject]@{ ScriptOutput = ((@('noise') + @($lines) + @('##L##done=yes', '__SSP_EXIT=0')) -join "`n"); ExitCode = 0 }
    }
    $text = if ($ScriptText -match "FromBase64String\('([^']+)'\)") { [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) } else { $ScriptText }
    $payload = if ($text -match "FromBase64String\('([^']+)'\)\) \| ConvertFrom-Json") { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json -AsHashtable } else { @{} }
    $tpl = if ($text -match 'break-glass local administrator') { 'create' } elseif ($text -match 'run AS the break-glass account') { 'probe' } elseif ($text -match 'migration inventory') { 'inventory' }
           elseif ($text -match 'freeze the current DHCP values') { 'freeze' } elseif ($text -match 'arm the one-time') { 'arm' } elseif ($text -match 'change the primary static address') { 'setstatic' }
           elseif ($text -match 'cancel the armed') { 'cancel' } else { 'other' }
    $global:M2Guest.Add([pscustomobject]@{ VM = $name; Vc = [string]$VM.Vc; Template = $tpl; Payload = $payload; User = $user })
    $ov = $global:M2Answer["$name|$tpl"]
    if ($ov -and $ov.Throw) { throw $ov.Throw }
    $res = [ordered]@{}
    switch ($tpl) {
        'create' {
            $res = [ordered]@{ computer = $name; user = $payload.user; action = ''; group = ''; owned = $false; preExisted = $false; status = 'OK'; detail = '' }
            $acct = $global:M2Accounts[$name]
            if ($acct) {
                $res.preExisted = $true; $res.owned = ($acct -eq 'owned')
                if (-not $res.owned -and -not $payload.takeOver) { $res.action = 'SkippedExisting'; $res.status = 'Error'; $res.detail = "a local account named '$($payload.user)' already exists and was not created by the portal (its password is unknown)." }
                elseif ($payload.dryRun) { $res.action = 'WouldResetPassword' }
                else { $res.action = $(if ($res.owned) { 'PasswordReset' } else { 'TakenOver' }); $global:M2Passwords[$name] = [string]$payload.password }
            }
            elseif ($payload.dryRun) { $res.action = 'WouldCreate' }
            else { $global:M2Accounts[$name] = 'owned'; $global:M2Passwords[$name] = [string]$payload.password; $res.action = 'Created'; $res.owned = $true }
            if ($res.status -eq 'OK') { $res.group = $(if ($payload.dryRun) { 'WouldEnsureMember' } else { 'Added' }) }
        }
        'probe' {
            if (-not $global:M2Accounts[$name] -or $user -ne [string]$payload.user -or $GuestCredential.GetNetworkCredential().Password -ne $global:M2Passwords[$name]) {
                throw 'Failed to authenticate with the guest operating system using the supplied credentials.'
            }
            $res = [ordered]@{ computer = $name; identity = "$name\$user"; elevated = $true; adminMember = $true; expectedUser = [string]$payload.user }
        }
        'inventory' {
            $res = [ordered]@{ computer = $name; os = 'Windows Server 2019'; partOfDomain = $true; domain = 'corp.example.com'; domainRole = 3; elevated = $true; lowSpace = @(); pendingReboot = $false
                               secureChannel = 'OK'; bootTask = 'None'; errors = @(); localAdmin = 'Absent'
                               adapters = @($nics | ForEach-Object { [ordered]@{ alias = 'Ethernet0'; mac = $_.Mac; dhcp = $false; addresses = @([ordered]@{ ip = $_.Ip; prefix = $_.Prefix }); apipaOnly = $false; gateways = @($VM.M2Gw); dns = @($VM.M2Dns) } }) }
        }
        'freeze' {
            $res = [ordered]@{ computer = $name; status = 'OK'; detail = ''
                               adapters = @($nics | ForEach-Object { [ordered]@{ alias = 'Ethernet0'; ip = $_.Ip; prefix = $_.Prefix; gateway = $VM.M2Gw; dns = @($VM.M2Dns); action = $(if ($payload.dryRun) { 'WouldFreeze' } else { 'Frozen' }); extra = 0 } }) }
        }
        'arm' {
            $res = [ordered]@{ computer = $name; action = $(if ($payload.dryRun) { 'WouldArm' } else { 'Armed' }); timeLimitMinutes = 45; status = 'OK'; detail = ''
                               adapters = @($nics | ForEach-Object { [ordered]@{ alias = 'Ethernet0'; ip = $_.Ip; prefix = $_.Prefix; secondary = 0 } }) }
        }
        'setstatic' {
            if ($payload.dryRun) { $res = [ordered]@{ status = 'WouldChange'; detail = ''; ip = [string]$payload.old.ip } }
            else { $VM.Guest.IPAddress = @([string]$payload.new.ip); $res = [ordered]@{ status = 'OK'; detail = ''; ip = [string]$payload.new.ip } }
        }
        'cancel' { $res = [ordered]@{ status = 'OK'; action = 'Cancelled'; detail = '' } }
    }
    if ($ov) { foreach ($k in $ov.Keys) { $res[$k] = $ov[$k] } }
    [pscustomobject]@{ ScriptOutput = ('__SSP_JSON=' + ($res | ConvertTo-Json -Compress -Depth 8) + "`n__SSP_EXIT=0"); ExitCode = 0 }
}

function New-M2Wave {
    param([string[]] $Vms, [System.Collections.IDictionary] $Facts = @{})
    $id = 'WAVE-20261105-' + ('{0:X4}' -f (Get-Random -Maximum 65535))
    $dir = Join-Path $global:SspHandlerTestRoot 'data/migration/waves'; $null = New-Item -ItemType Directory -Path $dir -Force
    $w = [ordered]@{ id = $id; name = 'Test wave 2'; status = 'Open'; createdAt = (Get-PortalTimestamp); updatedAt = (Get-PortalTimestamp); defVersion = 1; teams = @()
                     vms = @($Vms | ForEach-Object { [ordered]@{ name = $_ } }); target = [ordered]@{ site = 'DC1' }; steps = [ordered]@{}; facts = $Facts; history = @() }
    Write-PortalJson -Path (Join-Path $dir "$id.json") -Value $w
    return $id
}
function Get-M2Facts([string] $Id, [string] $Step) { (Read-PortalJson -Path (Join-Path $global:SspHandlerTestRoot "data/migration/waves/$Id.json")).facts[$Step] }
function Get-M2FactVm($Facts, [string] $Name) { @($Facts.vms) | Where-Object { $_.name -eq $Name } | Select-Object -First 1 }
function New-M2Pre([string] $Name, [string] $Family = 'windows', [bool] $Access = $true, [string] $Vc = 'vc-src1.test.local', [string] $SiteCode = 'SRC1') {
    [ordered]@{ name = $Name; site = $SiteCode; id = "VirtualMachine-vm-$Name-$($Vc.Split('.')[0])"; family = $Family; guestAccess = $Access; status = 'OK' }
}
$adminPw = 'Pw-migration-localadmin-1!'
#endregion

#region Break-glass account (step 4) ---------------------------------------------------------------------------------
$global:M2VMs.Clear(); $global:M2Accounts = @{ 'WIN02' = 'foreign'; 'LNX02' = 'foreign' }; $global:M2Passwords = @{}; $global:M2Answer = @{}
New-M2Vm 'WIN01' -Mac '00:50:56:aa:00:01' -Ip '10.0.1.10'; New-M2Vm 'WIN02' -Mac '00:50:56:aa:00:02' -Ip '10.0.1.11'; New-M2Vm 'OFF01' -Power 'PoweredOff'
New-M2Vm 'LNX01' -Os linux -Mac '00:50:56:aa:00:03' -Ip '10.0.1.20'; New-M2Vm 'LNX02' -Os linux -Mac '00:50:56:aa:00:04' -Ip '10.0.1.21'; New-M2Vm 'OWN01'
$facts = [ordered]@{ preflight = [ordered]@{ vms = @((New-M2Pre 'WIN01'), (New-M2Pre 'WIN02'), (New-M2Pre 'OFF01'), (New-M2Pre 'LNX01' 'linux'), (New-M2Pre 'LNX02' 'linux'), (New-M2Pre 'OWN01' 'windows' $false)) } }
$wid = New-M2Wave -Vms 'WIN01', 'WIN02', 'OFF01', 'LNX01', 'LNX02', 'OWN01' -Facts $facts
$global:M2Guest.Clear(); $global:M2Disconnected.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Context = (New-TestContext -ItemId 'migration-local-admin') }
$d = $r.Result.Details -join ' / '
Assert-Test -Name 'LocalAdmin: validate only reports what would be created' -Condition (-not $r.Error -and $r.Result.Mode -eq 'Validate' -and $d -match 'WIN01 \[OK\] WouldCreate / group: WouldEnsureMember' -and $d -match 'LNX01 \[OK\] would-create') -Detail "$($r.Error) $d"
Assert-Test -Name 'LocalAdmin: validate only changes nothing (no account, no login probe, no facts)' -Condition (-not $global:M2Accounts.ContainsKey('WIN01') -and -not $global:M2Accounts.ContainsKey('LNX01') -and @($global:M2Guest | Where-Object Template -eq 'probe').Count -eq 0 -and -not (Get-M2Facts $wid 'local-admin'))
Assert-Test -Name 'LocalAdmin: validate payloads carry the dry-run flag' -Condition (@($global:M2Guest | Where-Object { $_.Template -eq 'create' -and $_.Payload.dryRun -ne $true }).Count -eq 0 -and @($global:M2Guest | Where-Object { $_.Template -eq 'lcreate' -and $_.Payload.DRYRUN -ne 'yes' }).Count -eq 0)

$global:M2Guest.Clear(); $global:M2Disconnected.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Context = (New-TestContext -ItemId 'migration-local-admin') }
$d = $r.Result.Details -join ' / '
$create = @($global:M2Guest | Where-Object { $_.VM -eq 'WIN01' -and $_.Template -eq 'create' })[0]
$probe = @($global:M2Guest | Where-Object Template -eq 'probe')
Assert-Test -Name 'LocalAdmin: Windows account created with the guest credential, then a login AS it proves it' -Condition ($d -match 'WIN01 \[OK\] Created / group: Added login as WIN01\\mig-admin verified \(elevated administrator\)' -and $create.User -eq 'CORP\svc-guest' -and $create.Payload.user -eq 'mig-admin' -and $create.Payload.password -eq $adminPw -and $create.Payload.takeOver -eq $false -and $create.Payload.markerKey -like 'HKLM:*' -and ($probe.VM -join ',') -eq 'WIN01' -and $probe[0].User -eq 'mig-admin') -Detail "$($r.Error) $d"
$lc = @($global:M2Guest | Where-Object { $_.VM -eq 'LNX01' -and $_.Template -eq 'lcreate' })[0]
Assert-Test -Name 'LocalAdmin: Linux sudo user created (portal tag, password in base64, sudo groups)' -Condition ($d -match 'LNX01 \[OK\] created / sudo via wheel' -and $lc.User -eq 'root' -and $lc.Payload.U -eq 'mig-admin' -and $lc.Payload.MARK -eq 'SSP migration break-glass' -and $lc.Payload.GROUPS_PREF -eq 'wheel sudo' -and $lc.Payload.TAKEOVER -eq 'no' -and $lc.Payload.DRYRUN -eq 'no' -and [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($lc.Payload.PWB64)) -eq $adminPw) -Detail $d
Assert-Test -Name 'LocalAdmin: existing accounts not created by the portal reported, never overwritten' -Condition ($d -match 'WIN02 \[FAIL\] SkippedExisting .*already exists' -and $d -match 'LNX02 \[FAIL\] foreign .*already exists' -and $global:M2Accounts['WIN02'] -eq 'foreign' -and -not $global:M2Passwords.ContainsKey('WIN02') -and -not $global:M2Passwords.ContainsKey('LNX02') -and @($probe | Where-Object VM -eq 'WIN02').Count -eq 0) -Detail $d
Assert-Test -Name 'LocalAdmin: owner-managed VM skipped, powered-off VM fails clearly' -Condition ($d -match 'OWN01 \[WARN\] Skipped no guest login' -and $d -match 'OFF01 \[FAIL\] Failed the VM must be powered on' -and @($global:M2Guest | Where-Object { $_.VM -in 'OWN01', 'OFF01' }).Count -eq 0 -and $r.Result.Verdict -eq 'FAIL') -Detail $d
Assert-Test -Name 'LocalAdmin: the password never reaches the job log' -Condition (-not (@($r.Log) -match [regex]::Escape($adminPw)).Count)
$lf = Get-M2Facts $wid 'local-admin'
$f1 = Get-M2FactVm $lf 'WIN01'; $f2 = Get-M2FactVm $lf 'WIN02'; $f3 = Get-M2FactVm $lf 'LNX01'
Assert-Test -Name 'LocalAdmin: facts recorded (owned / verified / pre-existing per VM)' -Condition ($lf.user -eq 'mig-admin' -and $lf.verdict -eq 'FAIL' -and $f1.owned -and $f1.verified -and $f1.status -eq 'OK' -and $f2.preExisted -and -not $f2.owned -and $f2.status -eq 'FAIL' -and $f3.action -eq 'created' -and $f3.owned) -Detail ($lf | ConvertTo-Json -Depth 5 -Compress)
Assert-Test -Name 'LocalAdmin: source site sessions closed' -Condition (($global:M2Disconnected -join ',') -eq 'vc-src1.test.local')

$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; TakeOverExisting = $true; Context = (New-TestContext -ItemId 'migration-local-admin') }
$d = $r.Result.Details -join ' / '
Assert-Test -Name 'LocalAdmin: take over existing accounts (password set, login verified), own account reset' -Condition ($d -match 'WIN02 \[OK\] TakenOver / group: Added login as WIN02\\mig-admin verified' -and $d -match 'LNX02 \[OK\] existing-taken' -and $d -match 'WIN01 \[OK\] PasswordReset' -and $d -match 'LNX01 \[OK\] ours') -Detail "$($r.Error) $d"
Assert-Test -Name 'LocalAdmin: taken-over account is not recorded as created by the portal' -Condition (-not (Get-M2FactVm (Get-M2Facts $wid 'local-admin') 'WIN02').owned -and (Get-M2FactVm (Get-M2Facts $wid 'local-admin') 'WIN02').verified)
$global:M2Answer = @{ 'WIN01|probe' = @{ elevated = $false } }
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Context = (New-TestContext -ItemId 'migration-local-admin') }
Assert-Test -Name 'LocalAdmin: a login without an elevated token fails the VM (UAC remote restrictions)' -Condition (($r.Result.Details -match 'WIN01 \[FAIL\] PasswordReset.*not elevated').Count -eq 1) -Detail ($r.Result.Details -join ' / ')
$global:M2Answer = @{ 'WIN01|create' = @{ Throw = 'Failed to authenticate with the guest operating system using the supplied credentials.' } }
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Context = (New-TestContext -ItemId 'migration-local-admin') }
Assert-Test -Name 'LocalAdmin: guest credential refused - break-glass login tried next, failure reported' -Condition ((@($global:M2Guest | Where-Object { $_.VM -eq 'WIN01' -and $_.Template -eq 'create' } | Select-Object -Last 2).User -join ',') -eq 'CORP\svc-guest,mig-admin' -and ($r.Result.Details -match 'WIN01 \[FAIL\] Failed .*authenticate').Count -eq 1) -Detail ($r.Result.Details -join ' / ')
$global:M2Answer = @{}
$wNo = New-M2Wave -Vms 'WIN01'
$r = Invoke-TestHandler -Handler 'Set-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wNo; Site = 'DC1'; DryRun = $true; Context = (New-TestContext -ItemId 'migration-local-admin') }
Assert-Test -Name 'LocalAdmin: refused before the pre-flight ran' -Condition ($r.Error -match "Step 'preflight' has no recorded result")
#endregion

#region Network mode (step 5) ----------------------------------------------------------------------------------------
$global:M2VMs.Clear(); $global:M2Answer = @{}
New-M2Vm 'WIN01' -Mac '00:50:56:aa:00:01' -Ip '10.0.1.10'; New-M2Vm 'WIN02' -Mac '00:50:56:aa:00:02' -Ip '10.0.1.11'; New-M2Vm 'WIN03'; New-M2Vm 'LNX01' -Os linux -Mac '00:50:56:aa:00:03' -Ip '10.0.1.20'; New-M2Vm 'OWN01'
$facts = [ordered]@{
    preflight     = [ordered]@{ vms = @((New-M2Pre 'WIN01'), (New-M2Pre 'WIN02'), (New-M2Pre 'WIN03'), (New-M2Pre 'LNX01' 'linux'), (New-M2Pre 'OWN01' 'windows' $false)) }
    'local-admin' = [ordered]@{ user = 'mig-admin'; vms = @(@{ name = 'WIN01'; status = 'OK'; verified = $true }, @{ name = 'WIN02'; status = 'OK'; verified = $true }, @{ name = 'WIN03'; status = 'FAIL' }, @{ name = 'LNX01'; status = 'OK' }) }
}
$wid = New-M2Wave -Vms 'WIN01', 'WIN02', 'WIN03', 'LNX01', 'OWN01' -Facts $facts
$nmCtx = { New-TestContext -ItemId 'migration-network-mode' }
$cases = [ordered]@{
    "WIN01=Bogus"                  = 'expected NAME=Keep\|Freeze\|DhcpAtNextBoot'
    "NOTINWAVE=Keep"               = "'NOTINWAVE' is not a VM of this wave"
    "LNX01=Freeze"                 = 'LNX01: only Windows VMs change mode here'
    "LNX01=DhcpAtNextBoot"         = 'LNX01: only Windows VMs change mode here'
    "WIN03=DhcpAtNextBoot"         = 'WIN03: the break-glass account is not verified'
    "OWN01=Freeze"                 = 'OWN01: no guest login'
    "WIN01=Keep`nwin01=Freeze"     = "'win01' is listed twice"
}
$global:M2Guest.Clear()
foreach ($k in $cases.Keys) {
    $r = Invoke-TestHandler -Handler 'Set-MigrationNetworkMode.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = $k; Context = (& $nmCtx) }
    Assert-Test -Name "NetworkMode: plan refused - $($k -replace "`n", ' | ')" -Condition ($r.Error -match 'The plan is not valid' -and $r.Error -match $cases[$k]) -Detail "$($r.Error)"
}
Assert-Test -Name 'NetworkMode: a refused plan touches no guest' -Condition ($global:M2Guest.Count -eq 0)
$r = Invoke-TestHandler -Handler 'Set-MigrationNetworkMode.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = 'WIN01=Freeze'; DhcpWaitMinutes = 0; Context = (& $nmCtx) }
Assert-Test -Name 'NetworkMode: DHCP wait outside 1-60 minutes refused' -Condition ($r.Error -match 'DHCP wait must be 1-60 minutes')

$plan = "# plan`nWIN01 = Freeze`nWIN02=DhcpAtNextBoot   # arm before the final sync`nLNX01=Keep"
$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationNetworkMode.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = $plan; Context = (& $nmCtx) }
$d = $r.Result.Details -join ' / '
$fz = @($global:M2Guest | Where-Object Template -eq 'freeze')[0]; $arm = @($global:M2Guest | Where-Object Template -eq 'arm')[0]
$bootScript = if ($arm) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$arm.Payload.scriptB64)) } else { '' }
Assert-Test -Name 'NetworkMode: validate only - Freeze / DhcpAtNextBoot simulated, Linux kept' -Condition (-not $r.Error -and $r.Result.Mode -eq 'Validate' -and $d -match 'WIN01 \[OK\] Freeze: WouldFreeze Ethernet0 10\.0\.1\.10/24 gw 10\.0\.1\.1' -and $d -match 'WIN02 \[OK\] DhcpAtNextBoot: WouldArm' -and $d -match 'LNX01 \[OK\] Keep: Unchanged') -Detail "$($r.Error) $d"
Assert-Test -Name 'NetworkMode: runs as the break-glass account, dry-run flag passed, nothing sent to the kept VM' -Condition ($fz.VM -eq 'WIN01' -and $fz.User -eq 'mig-admin' -and $fz.Payload.dryRun -eq $true -and $arm.VM -eq 'WIN02' -and $arm.User -eq 'mig-admin' -and $arm.Payload.dryRun -eq $true -and @($global:M2Guest | Where-Object VM -eq 'LNX01').Count -eq 0) -Detail (($global:M2Guest | ForEach-Object { "$($_.VM):$($_.Template):$($_.User)" }) -join ' ')
Assert-Test -Name 'NetworkMode: boot task payload (task name, wait times, script with placeholders replaced)' -Condition ($arm.Payload.taskName -eq 'SSP-Migration-RevertToDhcp' -and $arm.Payload.dataFolder -eq 'SSP-Migration' -and $arm.Payload.waitMinutes -eq 10 -and $arm.Payload.dnsVerifyMinutes -eq 10 -and $bootScript -match "'SSP-Migration-RevertToDhcp'" -and $bootScript -notmatch '__TASK_NAME__|__DATA_FOLDER__')
Assert-Test -Name 'NetworkMode: validate only records no facts' -Condition (-not (Get-M2Facts $wid 'network-mode'))

$global:M2Answer = @{ 'WIN02|arm' = @{ adapters = @(@{ alias = 'Ethernet0'; ip = '10.0.1.11'; prefix = 24; secondary = 1 }) } }
$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationNetworkMode.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Changes = $plan; DhcpWaitMinutes = 15; Context = (& $nmCtx) }
$d = $r.Result.Details -join ' / '
$nf = Get-M2Facts $wid 'network-mode'
Assert-Test -Name 'NetworkMode: run - frozen and armed, secondary address loss is a warning' -Condition ($r.Result.Mode -eq 'Run' -and $d -match 'WIN01 \[OK\] Freeze: Frozen' -and $d -match 'WIN02 \[WARN\] DhcpAtNextBoot: Armed .*secondary addresses are dropped on DHCP' -and $r.Result.Verdict -eq 'WARN' -and @($global:M2Guest | Where-Object Template -eq 'arm')[0].Payload.waitMinutes -eq 15) -Detail "$($r.Error) $d"
Assert-Test -Name 'NetworkMode: facts recorded for the later steps' -Condition ($nf.summary -eq '1 frozen, 1 armed for DHCP' -and (Get-M2FactVm $nf 'WIN02').mode -eq 'DhcpAtNextBoot' -and (Get-M2FactVm $nf 'WIN02').status -eq 'WARN' -and (Get-M2FactVm $nf 'LNX01').action -eq 'Unchanged') -Detail ($nf | ConvertTo-Json -Depth 5 -Compress)
$global:M2Answer = @{ 'WIN01|freeze' = @{ status = 'Error'; detail = 'Set-NetIPInterface failed - adapter put back on DHCP' } }
$r = Invoke-TestHandler -Handler 'Set-MigrationNetworkMode.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = 'WIN01=Freeze'; Context = (& $nmCtx) }
Assert-Test -Name 'NetworkMode: a guest error fails the VM' -Condition ($r.Result.Verdict -eq 'FAIL' -and ($r.Result.Details -match 'WIN01 \[FAIL\] Freeze: WouldFreeze .*put back on DHCP').Count -eq 1) -Detail ($r.Result.Details -join ' / ')
$global:M2Answer = @{}
#endregion

#region Re-IP (step 9) -----------------------------------------------------------------------------------------------
$global:M2VMs.Clear(); $global:M2Answer = @{}
New-M2Vm 'WIN01' -Vc 'vc-dc1.test.local' -Mac '00:50:56:bb:00:01' -Ip '10.0.1.10'
New-M2Vm 'LNX01' -Vc 'vc-dc1.test.local' -Os linux -Mac '00:50:56:bb:00:02' -Ip '10.0.1.20'
New-M2Vm 'WIN01' -Mac '00:50:56:aa:00:01' -Ip '10.0.1.10'     # the source copy (renamed in real life): never touched
$facts = [ordered]@{
    preflight = [ordered]@{ vms = @((New-M2Pre 'WIN01'), (New-M2Pre 'LNX01' 'linux'), (New-M2Pre 'OWN01' 'windows' $false)) }
    restore   = [ordered]@{ vms = @(@{ name = 'WIN01'; targetVmId = 'VirtualMachine-vm-WIN01-vc-dc1' }, @{ name = 'LNX01'; targetVmId = '' }, @{ name = 'OWN01' }) }
}
$wid = New-M2Wave -Vms 'WIN01', 'LNX01', 'OWN01' -Facts $facts
$ipCtx = { New-TestContext -ItemId 'migration-reip' }
$cases = [ordered]@{
    'WIN01;00:50:56:bb:00:01;10.0.2.10/24;10.0.1.1;10.0.0.53' = 'WIN01: gateway 10\.0\.1\.1 is outside 10\.0\.2\.10/24'
    'NOTINWAVE;00:50:56:bb:00:01;10.0.1.30/24'                = "'NOTINWAVE' is not a VM of this wave"
    'WIN01;00:50:56:bb:00;10.0.1.30/24'                       = "WIN01: '00:50:56:bb:00' is not a MAC address"
    'WIN01;00:50:56:bb:00:01;10.0.1.30'                       = 'must be IP/PREFIX'
    'WIN01;00:50:56:bb:00:01;10.0.1.30/255.0.255.0'           = 'is not a prefix \(1-32\) or a contiguous mask'
    'WIN01;00:50:56:bb:00:01;10.0.1.0/24'                     = 'WIN01: 10\.0\.1\.0 is the network address of /24'
    'WIN01;00:50:56:bb:00:01;10.0.1.30/24;10.0.1.30'          = 'the gateway cannot be the address itself'
    'WIN01;00:50:56:bb:00:01;10.0.1.30/24;keep;10.0.0.53,dns1' = "DNS 'dns1' is not IPv4"
    'OWN01;00:50:56:cc:00:01;10.0.1.30/24'                    = 'OWN01: no guest login'
    "WIN01;00:50:56:bb:00:01;10.0.1.30/24`nWIN01;00-50-56-BB-00-01;10.0.1.31/24" = 'WIN01 00:50:56:bb:00:01 is listed twice'
    'WIN01;00:50:56:bb:00:01'                                 = 'expected VM;MAC;IP/PREFIX;GATEWAY;DNS'
}
$global:M2Guest.Clear()
foreach ($k in $cases.Keys) {
    $r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = $k; Context = (& $ipCtx) }
    Assert-Test -Name "ReIP: refused - $($k -replace "`n", ' | ')" -Condition ($r.Error -match 'The changes are not valid' -and $r.Error -match $cases[$k]) -Detail "$($r.Error)"
}
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = "# WIN01;00:50:56:bb:00:01;10.0.1.30/24`n"; Context = (& $ipCtx) }
Assert-Test -Name 'ReIP: an all-comment form is refused' -Condition ($r.Error -match 'No change is listed')
Assert-Test -Name 'ReIP: refused changes touch no guest' -Condition ($global:M2Guest.Count -eq 0)

$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; AllowGatewayOutsideSubnet = $true; Changes = 'WIN01;00-50-56-BB-00-01;10.0.2.10/255.255.255.0;10.0.1.1'; Context = (& $ipCtx) }
$ss = @($global:M2Guest | Where-Object Template -eq 'setstatic')[0]
Assert-Test -Name 'ReIP: gateway outside the subnet accepted when allowed (mask and dashed MAC normalised)' -Condition (-not $r.Error -and ($r.Result.Details -match 'WIN01 00:50:56:bb:00:01 \[OK\] WouldChange: 10\.0\.1\.10/24 gw 10\.0\.1\.1 dns 10\.0\.0\.53 -> 10\.0\.2\.10/24 gw 10\.0\.1\.1').Count -eq 1 -and $ss.Payload.new.prefix -eq 24 -and $ss.Payload.mac -eq '00:50:56:bb:00:01') -Detail "$($r.Error) $($r.Result.Details -join ' / ')"

$global:M2Guest.Clear()
$changes = "WIN01;00:50:56:bb:00:01;10.0.1.30/24`nLNX01;00:50:56:bb:00:02;10.0.1.40/24;10.0.1.1;10.0.0.53, 10.0.0.54"
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = $changes; Context = (& $ipCtx) }
$d = $r.Result.Details -join ' / '
$ss = @($global:M2Guest | Where-Object Template -eq 'setstatic')[0]; $ls = @($global:M2Guest | Where-Object Template -eq 'lstatic')[0]
Assert-Test -Name 'ReIP: validate only - Windows values read in the guest, keep = current gateway / DNS' -Condition (-not $r.Error -and $d -match 'WIN01 00:50:56:bb:00:01 \[OK\] WouldChange' -and $ss.Payload.dryRun -eq $true -and $ss.Payload.old.ip -eq '10.0.1.10' -and $ss.Payload.old.prefix -eq 24 -and $ss.Payload.new.ip -eq '10.0.1.30' -and $ss.Payload.new.gw -eq '10.0.1.1' -and (@($ss.Payload.new.dns) -join ',') -eq '10.0.0.53') -Detail "$($r.Error) $d"
Assert-Test -Name 'ReIP: the restored VM (target site, by id) is changed, never the source copy' -Condition (@($global:M2Guest | Where-Object { $_.VM -eq 'WIN01' }).Count -ge 2 -and @($global:M2Guest | Where-Object { $_.Vc -ne 'vc-dc1.test.local' }).Count -eq 0 -and $ss.User -eq 'mig-admin')
Assert-Test -Name 'ReIP: validate only - Linux variables (manager, interface, old / new values, DNS list)' -Condition ($d -match 'LNX01 00:50:56:bb:00:02 \[OK\] WouldChange: 10\.0\.1\.20/24 gw 10\.0\.1\.1 dns 10\.0\.0\.53 -> 10\.0\.1\.40/24 gw 10\.0\.1\.1 dns 10\.0\.0\.53,10\.0\.0\.54' -and $ls.User -eq 'root' -and $ls.Payload.MGR -eq 'NetworkManager' -and $ls.Payload.IFC -eq 'eth0' -and $ls.Payload.OLD_IP -eq '10.0.1.20' -and $ls.Payload.NEW_IP -eq '10.0.1.40' -and $ls.Payload.NEW_MASK -eq '255.255.255.0' -and $ls.Payload.NEW_DNS -eq '10.0.0.53 10.0.0.54' -and $ls.Payload.DRYRUN -eq 'yes') -Detail $d
Assert-Test -Name 'ReIP: validate only records no facts' -Condition (-not (Get-M2Facts $wid 'reip'))

$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = 'WIN01;00:50:56:bb:00:99;10.0.1.30/24'; Context = (& $ipCtx) }
Assert-Test -Name 'ReIP: unknown MAC fails that adapter' -Condition (-not $r.Error -and $r.Result.Verdict -eq 'FAIL' -and ($r.Result.Details -match 'WIN01 00:50:56:bb:00:99 \[FAIL\] Failed: .*no vNIC with MAC 00:50:56:bb:00:99').Count -eq 1) -Detail "$($r.Error) $($r.Result.Details -join ' / ')"
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Changes = 'WIN01;00:50:56:bb:00:01;10.0.1.10/24'; Context = (& $ipCtx) }
Assert-Test -Name 'ReIP: same values = Unchanged (nothing sent)' -Condition (($r.Result.Details -match 'WIN01 00:50:56:bb:00:01 \[OK\] Unchanged').Count -eq 1) -Detail ($r.Result.Details -join ' / ')

$global:M2Answer = @{ 'WIN01|inventory' = @{ bootTask = 'Armed' } }
$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Changes = 'WIN01;00:50:56:bb:00:01;10.0.1.30/24'; Context = (& $ipCtx) }
Assert-Test -Name 'ReIP: a VM whose DHCP boot task is armed is left alone' -Condition (($r.Result.Details -match 'WIN01 .*\[WARN\] BootTaskArmed').Count -eq 1 -and @($global:M2Guest | Where-Object { $_.Template -in 'setstatic', 'cancel' }).Count -eq 0) -Detail ($r.Result.Details -join ' / ')

$global:M2Guest.Clear()
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; CancelArmedBootTask = $true; Changes = $changes; Context = (& $ipCtx) }
$d = $r.Result.Details -join ' / '
$rf = Get-M2Facts $wid 'reip'
Assert-Test -Name 'ReIP: run - boot task cancelled first, both adapters changed' -Condition ((@($global:M2Guest | Where-Object VM -eq 'WIN01' | ForEach-Object Template) -join ',') -eq 'inventory,cancel,setstatic' -and $d -match 'WIN01 00:50:56:bb:00:01 \[OK\] Changed' -and $d -match 'LNX01 00:50:56:bb:00:02 \[OK\] Changed' -and $d -notmatch 'does not report the new address') -Detail "$($r.Error) $d"
Assert-Test -Name 'ReIP: a Linux VM that is not domain-joined gets a DNS reminder' -Condition ($d -match 'LNX01 .*backup: /var/lib/ssp-migration/backup-1 - not domain-joined: update its DNS record by hand')
Assert-Test -Name 'ReIP: facts recorded' -Condition ($rf.summary -eq '2 adapter(s) changed, 0 failed' -and @($rf.changes).Count -eq 2 -and (@($rf.changes) | Where-Object { $_.name -eq 'WIN01' }).new -match '^10\.0\.1\.30/24') -Detail ($rf | ConvertTo-Json -Depth 5 -Compress)
$global:M2Answer = @{}
$wNo = New-M2Wave -Vms 'WIN01' -Facts ([ordered]@{ preflight = [ordered]@{ vms = @((New-M2Pre 'WIN01')) } })
$r = Invoke-TestHandler -Handler 'Set-MigrationStaticIp.ps1' -Parameters @{ WaveId = $wNo; Site = 'DC1'; DryRun = $true; Changes = 'WIN01;00:50:56:bb:00:01;10.0.1.30/24'; Context = (& $ipCtx) }
Assert-Test -Name 'ReIP: refused before the restore ran' -Condition ($r.Error -match "Step 'restore' has no recorded result")
#endregion

#region Pre-flight (step 2) -------------------------------------------------------------------------------------------
$cfgPath = Join-Path $global:SspHandlerTestRoot 'config/portal.config.json'
$cfgRaw = [IO.File]::ReadAllText($cfgPath)
try {
    $wNo = New-M2Wave -Vms 'APP01'
    $r = Invoke-TestHandler -Handler 'Invoke-MigrationPreflight.ps1' -Parameters @{ WaveId = $wNo; Site = 'DC1'; DryRun = $true; Context = (New-TestContext -ItemId 'migration-preflight') }
    Assert-Test -Name 'Preflight: refused when no source site is configured' -Condition ($r.Error -match 'No source sites are configured')

    $cfg = Read-PortalJson -Path $cfgPath
    $cfg.operations.migration.sourceSites = @('SRC1', 'SRC2')
    Write-PortalJson -Path $cfgPath -Value $cfg
    $null = Get-PortalConfig -Force

    $global:M2VMs.Clear(); $global:M2Answer = @{}
    New-M2Vm 'APP01' -Mac '00:50:56:aa:00:01' -Ip '10.0.1.10' -Snaps @([pscustomobject]@{ Name = 'before patch'; Created = [datetime]'2026-10-01' })
    New-M2Vm 'LNX01' -Os linux -Mac '00:50:56:aa:00:02' -Ip '10.0.1.20'
    New-M2Vm 'DUP01' -Mac '00:50:56:aa:00:03' -Ip '10.0.1.30'; New-M2Vm 'DUP01' -Vc 'vc-src2.test.local' -Mac '00:50:56:aa:00:04' -Ip '10.0.2.30'
    New-M2Vm 'RDM01' -Vc 'vc-src2.test.local' -Mac '00:50:56:aa:00:05' -Ip '10.0.2.40' -Disks @(
        [pscustomobject]@{ Name = 'Hard disk 1'; CapacityGB = 40; DiskType = 'Flat'; Persistence = 'Persistent' }
        [pscustomobject]@{ Name = 'Hard disk 2'; CapacityGB = 100; DiskType = 'RawPhysical'; Persistence = 'Persistent' }
        [pscustomobject]@{ Name = 'Hard disk 3'; CapacityGB = 10; DiskType = 'Flat'; Persistence = 'IndependentPersistent' })
    New-M2Vm 'CLASH01' -Mac '00:50:56:aa:00:06' -Ip '10.0.1.60'; New-M2Vm 'CLASH01' -Vc 'vc-dc1.test.local'
    New-M2Vm 'OWN01' -Vc 'vc-src2.test.local' -Mac '00:50:56:aa:00:07' -Ip '10.0.2.70'
    $wid = New-M2Wave -Vms 'APP01', 'LNX01', 'DUP01', 'MISSING01', 'RDM01', 'CLASH01', 'OWN01'
    $noGuest = "OWN01   # owner-managed appliance`nNOTINWAVE"

    $global:M2Guest.Clear(); $global:M2Connected.Clear(); $global:M2Disconnected.Clear()
    $r = Invoke-TestHandler -Handler 'Invoke-MigrationPreflight.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; NoGuestAccess = $noGuest; Context = (New-TestContext -ItemId 'migration-preflight') }
    $fl = $r.Result.Failures -join ' / '; $wn = $r.Result.Warnings -join ' / '
    Assert-Test -Name 'Preflight: runs and gives one verdict (FAIL when a VM fails)' -Condition (-not $r.Error -and $r.Result.Mode -eq 'Validate' -and $r.Result.Verdict -eq 'FAIL' -and $r.Result.Summary -eq '7 VM(s): 1 OK, 2 WARN, 4 FAIL') -Detail "$($r.Error) $($r.Result.Summary) | $fl | $wn"
    Assert-Test -Name 'Preflight: VM found twice (two source sites) = FAIL, with where' -Condition ($fl -match "DUP01: 2 VMs are named 'DUP01' in the source sites \(SRC1/vc-src1\.test\.local, SRC2/vc-src2\.test\.local\)") -Detail $fl
    Assert-Test -Name 'Preflight: VM not found = FAIL' -Condition ($fl -match 'MISSING01: not found in the source sites \(SRC1, SRC2\)') -Detail $fl
    Assert-Test -Name 'Preflight: physical RDM and independent disks = FAIL' -Condition ($fl -match 'RDM01: 1 physical RDM disk\(s\).*Hard disk 2 \| 1 independent disk\(s\).*Hard disk 3') -Detail $fl
    Assert-Test -Name 'Preflight: same name already in the target site = FAIL' -Condition ($fl -match "CLASH01: a VM named 'CLASH01' already exists in the target site DC1") -Detail $fl
    Assert-Test -Name 'Preflight: open snapshot, owner-managed VM and unchecked Veeam are warnings' -Condition ($wn -match 'APP01: 1 open snapshot\(s\), oldest 2026-10-01' -and $wn -match 'OWN01: no guest login \(owner-managed\)' -and $wn -match 'Veeam not checked: no Veeam server') -Detail $wn
    Assert-Test -Name 'Preflight: comments in the no-guest-login list are not VM names' -Condition (@($r.Log -match "'NOTINWAVE' is not a VM of this wave").Count -eq 1 -and @($r.Log -match "'owner-managed'|'appliance'").Count -eq 0) -Detail (($r.Log -match 'No-guest-login') -join ' / ')
    Assert-Test -Name 'Preflight: read-only guest checks (inventory templates only), none on the owner-managed VM' -Condition (@($global:M2Guest | Where-Object { $_.Template -notin 'inventory', 'linv' }).Count -eq 0 -and @($global:M2Guest | Where-Object VM -eq 'OWN01').Count -eq 0 -and @($global:M2Guest | Where-Object VM -eq 'APP01').User -eq 'CORP\svc-guest' -and @($global:M2Guest | Where-Object VM -eq 'LNX01').User -eq 'root') -Detail (($global:M2Guest | ForEach-Object { "$($_.VM):$($_.Template)" }) -join ' ')
    Assert-Test -Name 'Preflight: both source sites connected and closed, the target session kept' -Condition ((($global:M2Connected | Sort-Object) -join ',') -eq 'SRC1,SRC2' -and (($global:M2Disconnected | Sort-Object) -join ',') -eq 'vc-src1.test.local,vc-src2.test.local')
    Assert-Test -Name 'Preflight: validate only records no facts' -Condition (-not (Get-M2Facts $wid 'preflight'))

    $r = Invoke-TestHandler -Handler 'Invoke-MigrationPreflight.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; NoGuestAccess = $noGuest; Context = (New-TestContext -ItemId 'migration-preflight') }
    $pf = Get-M2Facts $wid 'preflight'
    $a = Get-M2FactVm $pf 'APP01'; $l = Get-M2FactVm $pf 'LNX01'; $dup = Get-M2FactVm $pf 'DUP01'; $own = Get-M2FactVm $pf 'OWN01'
    Assert-Test -Name 'Preflight: run records the identity (id + site) and the OS of each VM' -Condition (-not $r.Error -and $pf.verdict -eq 'FAIL' -and @($pf.vms).Count -eq 7 -and $a.id -eq 'VirtualMachine-vm-APP01-vc-src1' -and $a.site -eq 'SRC1' -and $a.vcenter -eq 'vc-src1.test.local' -and $a.family -eq 'windows' -and $l.family -eq 'linux' -and $own.site -eq 'SRC2' -and -not $own.guestAccess) -Detail "$($r.Error) $($pf | ConvertTo-Json -Depth 6 -Compress)"
    Assert-Test -Name 'Preflight: run records the network from the guest (static adapters, Linux network manager)' -Condition ($a.guestChecked -and $a.ipMode -eq 'Static' -and @($a.adapters)[0].ip -eq '10.0.1.10' -and @($a.adapters)[0].prefix -eq 24 -and @($a.adapters)[0].gateway -eq '10.0.1.1' -and @($a.adapters)[0].dhcp -eq $false -and @($a.adapters)[0].source -eq 'guest' -and $l.netMgr -eq 'NetworkManager' -and $l.ipMode -eq 'Static' -and @($l.adapters)[0].mac -eq '00:50:56:aa:00:02') -Detail ($a | ConvertTo-Json -Depth 5 -Compress)
    Assert-Test -Name 'Preflight: a failed lookup records no identity' -Condition ($dup.status -eq 'FAIL' -and -not $dup.id -and -not $dup.site -and (Get-M2FactVm $pf 'MISSING01').status -eq 'FAIL')
    Assert-Test -Name 'Preflight: owner-managed VM keeps the address VMware Tools reports' -Condition (@($own.adapters)[0].ip -eq '10.0.2.70' -and @($own.adapters)[0].source -eq 'tools' -and -not $own.guestChecked)
}
finally {
    [IO.File]::WriteAllText($cfgPath, $cfgRaw)
    $null = Get-PortalConfig -Force
}
#endregion

'Get-VM', 'Get-NetworkAdapter', 'Get-HardDisk', 'Get-Snapshot', 'Start-Sleep', 'Invoke-VMScript', 'Connect-PortalVIServer', 'Disconnect-PortalVIServer',
'Get-PortalVaultSecret', 'Get-PortalVaultEntry', 'New-M2Vm' | ForEach-Object { Remove-Item "function:global:$_" -ErrorAction SilentlyContinue }
