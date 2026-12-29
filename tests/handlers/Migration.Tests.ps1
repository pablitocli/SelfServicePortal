#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of the migration section: guest script templates, Portal.MigrationOps helpers and the handlers
    that run through VMware Tools / vCenter only (break-glass removal and sweep, VM folders). PowerCLI and
    Invoke-VMScript are stubbed; the Windows guest answers are simulated per template.
    On Linux the read-only inventory template and the dry-run of the user removal really run in bash.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Migration'
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Migration.psm1') -Force -Global -DisableNameChecking
# Neutral migration settings for every migration test file (an edition may ship its own values in the default config).
$mgCfgPath = Join-Path $global:SspHandlerTestRoot 'config/portal.config.json'; $mgCfg = Read-PortalJson -Path $mgCfgPath
$mgCfg.operations['migration'] = Get-PortalMigrationDefaults; Write-PortalJson -Path $mgCfgPath -Value $mgCfg

#region Stubs ----------------------------------------------------------------------------------------------------
$global:MgVMs = [ordered]@{}
function global:New-MgVm([string] $Name, [string] $Family = 'windowsGuest', [string] $Power = 'PoweredOn', [string] $Tools = 'guestToolsRunning', [string] $Folder = 'Old', [string] $Dc = 'DC-A') {
    $global:MgVMs[$Name] = [pscustomobject]@{
        Name = $Name; Id = "VirtualMachine-vm-$Name"; PowerState = $Power; FolderId = "Folder-$Folder"; Folder = [pscustomobject]@{ Name = $Folder }; Dc = $Dc
        ExtensionData = [pscustomobject]@{ Guest = [pscustomobject]@{ ToolsRunningStatus = $Tools; GuestFamily = $Family }; Config = [pscustomobject]@{ GuestId = '' } }
    }
}
function global:Get-VM {
    param($Name, $Id, $Server, $Location, [Parameter(ValueFromRemainingArguments)] $Rest)
    if ($Id) { return @($global:MgVMs.Values | Where-Object { $_.Id -eq $Id }) }
    if ($Name) { $n = [System.Management.Automation.WildcardPattern]::Unescape([string]$Name); return @($global:MgVMs.Values | Where-Object { $_.Name -like $n }) }
    if ($Location) { return @($global:MgVMs.Values | Where-Object { $_.Name -like 'CL1*' }) }
    return @($global:MgVMs.Values)
}
function global:Get-Cluster { param($Server, [Parameter(ValueFromRemainingArguments)] $Rest) @([pscustomobject]@{ Name = 'CL1' }, [pscustomobject]@{ Name = 'CL2' }) }
function global:Get-Datacenter {
    param($Name, $VM, $Server, [Parameter(ValueFromRemainingArguments)] $Rest)
    if ($VM) { return [pscustomobject]@{ Name = $VM.Dc } }
    if ($Name -in 'DC-A', 'DC-B') { return [pscustomobject]@{ Name = $Name } }
}
$global:MgFolders = @{ 'vm' = 'Folder-root'; 'Apps' = 'Folder-apps'; 'Web' = 'Folder-web'; 'vCLS' = 'Folder-vcls' }
function global:Get-Folder {
    param($Name, $Location, $Type, [switch] $NoRecursion, $Server, [Parameter(ValueFromRemainingArguments)] $Rest)
    $n = [System.Management.Automation.WildcardPattern]::Unescape([string]$Name)
    if ($global:MgFolders.ContainsKey($n)) { [pscustomobject]@{ Name = $n; Id = $global:MgFolders[$n] } }
}
$global:MgMoves = [System.Collections.Generic.List[string]]::new()
function global:Move-VM {
    param($VM, $InventoryLocation, $Server, [switch] $Confirm, [Parameter(ValueFromRemainingArguments)] $Rest)
    $global:MgMoves.Add("$($VM.Name)->$($InventoryLocation.Name)")
    $global:MgVMs[$VM.Name].FolderId = $InventoryLocation.Id
}
$global:MgGuest = [System.Collections.Generic.List[object]]::new()
$global:MgAnswer = @{}   # VM name -> hashtable merged into the simulated answer
$global:MgTemplateStub = {
    param($VM, $Server, $GuestCredential, $ScriptText, $ScriptType, $ToolsWaitSecs, [Parameter(ValueFromRemainingArguments)] $Rest)
    $text = if ($ScriptText -match "FromBase64String\('([^']+)'\)") { [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) } else { $ScriptText }
    $payload = if ($text -match "FromBase64String\('([^']+)'\)\) \| ConvertFrom-Json") { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) | ConvertFrom-Json -AsHashtable } else { @{} }
    $tpl = if ($text -match 'migration inventory') { 'inventory' } elseif ($text -match 'remove the migration break-glass') { 'remove' } else { 'other' }
    $global:MgGuest.Add([pscustomobject]@{ VM = $VM.Name; Template = $tpl; Payload = $payload; User = $GuestCredential.UserName })
    $a = @{} + $(if ($global:MgAnswer.ContainsKey($VM.Name)) { $global:MgAnswer[$VM.Name] } else { @{} })
    if ($a.Throw) { throw $a.Throw }
    $res = switch ($tpl) {
        'inventory' { [ordered]@{ partOfDomain = $true; domain = 'corp.example.com'; domainRole = 3; localAdmin = 'Present'; localAdminEnabled = $true; localAdminOwned = $true } }
        'remove'    { [ordered]@{ action = $(if ($payload.dryRun) { 'WouldRemove' } else { 'Removed' }); bootTask = 'NotFound'; status = 'OK'; detail = '' } }
        default     { [ordered]@{} }
    }
    foreach ($k in $a.Keys) { $res[$k] = $a[$k] }
    [pscustomobject]@{ ScriptOutput = ('__SSP_JSON=' + ($res | ConvertTo-Json -Compress) + "`n__SSP_EXIT=0"); ExitCode = 0 }
}
Set-Item -Path function:global:Invoke-VMScript -Value $global:MgTemplateStub
function global:Get-PortalVaultSecret {
    param($Id, $Purpose, $ItemId, $Teams, $RequestId, $Actor)
    [pscustomobject]@{ Credential = [pscredential]::new($(if ($Id -eq 'migration-localadmin') { '.\mig-admin' } else { 'CORP\svc-guest' }), (ConvertTo-SecureString "Pw-$Id-1!" -AsPlainText -Force)) }
}
function global:Get-PortalVaultEntry { param($Id) [pscustomobject]@{ id = $Id; username = $(if ($Id -eq 'migration-localadmin') { '.\mig-admin' } else { 'svc' }) } }

function New-MgWave {
    param([string[]] $Vms, [hashtable] $Facts = @{})
    $id = 'WAVE-20261105-' + ('{0:X4}' -f (Get-Random -Maximum 65535))
    $dir = Join-Path $global:SspHandlerTestRoot 'data/migration/waves'; $null = New-Item -ItemType Directory -Path $dir -Force
    $w = [ordered]@{ id = $id; name = 'Test wave'; status = 'Open'; createdAt = (Get-PortalTimestamp); updatedAt = (Get-PortalTimestamp); defVersion = 1; teams = @()
                     vms = @($Vms | ForEach-Object { [ordered]@{ name = $_ } }); target = [ordered]@{ site = 'DC1' }; steps = [ordered]@{}; facts = $Facts; history = @() }
    Write-PortalJson -Path (Join-Path $dir "$id.json") -Value $w
    return $id
}
function Get-MgWaveFacts([string] $Id, [string] $Step) { (Read-PortalJson -Path (Join-Path $global:SspHandlerTestRoot "data/migration/waves/$Id.json")).facts[$Step] }
#endregion

#region Library ----------------------------------------------------------------------------------------------------
$ws = New-MigWindowsScript -Template 'win-inventory.ps1' -Payload ([ordered]@{ user = "o'brien"; x = 'a"b' })
$b64 = [regex]::Match($ws, "FromBase64String\('([^']+)'\)").Groups[1].Value
$pl = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) | ConvertFrom-Json
Assert-Test -Name 'Lib: Windows payload travels as base64 JSON (quotes safe)' -Condition ($ws -notmatch "FromBase64String\('__PAYLOAD_B64__'\)" -and $pl.user -eq "o'brien" -and $pl.x -eq 'a"b')
$ls = New-MigLinuxScript -Template 'linux-user-remove.sh' -Vars ([ordered]@{ U = "x'; rm -rf /"; MARK = 'tag'; FORCE = 'no'; DRYRUN = 'yes' })
Assert-Test -Name 'Lib: Linux variables single-quoted (no injection)' -Condition ($ls -match "U='x'\\''; rm -rf /'" -and $ls -notmatch '(?m)^__VARS__' -and $ls -notmatch "`r")
$bad = try { $null = New-MigLinuxScript -Template 'linux-user-remove.sh' -Vars @{ 'u;x' = '1' }; $false } catch { $true }
Assert-Test -Name 'Lib: invalid shell variable names refused' -Condition $bad
$m = ConvertFrom-MigLinuxOutput -Text "noise`n##L##if=eth0|a`n##L##if=eth1|b`n##L##done=yes"
Assert-Test -Name 'Lib: Linux key=value output (repeated keys)' -Condition ($m['if'].Count -eq 2 -and (Get-MigLinuxValue $m 'done') -eq 'yes' -and (Get-MigLinuxValue $m 'none' 'd') -eq 'd')
Assert-Test -Name 'Lib: IPv4 prefix / mask conversions' -Condition ((ConvertTo-MigPrefix '255.255.252.0') -eq 22 -and (ConvertTo-MigMask 22) -eq '255.255.252.0' -and (Test-MigIPv4 '10.1.2.3') -and -not (Test-MigIPv4 '10.1.2.256'))
Assert-Test -Name 'Lib: same subnet / host address checks' -Condition ((Test-MigSameSubnet '10.0.1.10' '10.0.1.1' 24) -and -not (Test-MigSameSubnet '10.0.1.10' '10.0.2.1' 24))
$c = New-MigCheck -Name 'APP01'; $c.Warn.Add('w')
Assert-Test -Name 'Lib: verdict = worst status' -Condition ((Get-MigStatus $c) -eq 'WARN' -and (Get-MigOverall -Statuses @('OK', 'WARN', 'FAIL')) -eq 'FAIL' -and (Get-MigOverall -Statuses @('OK')) -eq 'OK')
Assert-Test -Name 'Lib: guest family from VMware Tools, else the guest id' -Condition ((Get-MigGuestFamily -Vm ([pscustomobject]@{ ExtensionData = [pscustomobject]@{ Guest = [pscustomobject]@{ GuestFamily = '' }; Config = [pscustomobject]@{ GuestId = 'rhel9_64Guest' } } })).family -eq 'linux')
foreach ($t in Get-ChildItem (Join-Path $global:SspHandlerTestRoot 'automation/lib/migration') -Filter '*.sh') {
    Assert-Test -Name "Template LF only: $($t.Name)" -Condition (-not ([IO.File]::ReadAllText($t.FullName).Contains("`r")))
}

# The templates need root: like the portal wrapper, use sudo -n when the tests run as another user (GitHub runners).
# Both scripts only read here (inventory; removal of a missing account with DRYRUN).
$bashCmd = @()
if ($IsLinux -and (Get-Command bash -ErrorAction SilentlyContinue)) {
    if ((& id -u) -eq '0') { $bashCmd = @('bash') }
    elseif (Get-Command sudo -ErrorAction SilentlyContinue) { $null = & sudo -n true 2>&1; if ($LASTEXITCODE -eq 0) { $bashCmd = @('sudo', '-n', 'bash') } }
    if (-not $bashCmd.Count) { Write-Host '  [SKIP] Linux templates: root or passwordless sudo is needed' -ForegroundColor Yellow }
}
if ($bashCmd.Count) {
    $bashExe = $bashCmd[0]; $bashArgs = @($bashCmd | Select-Object -Skip 1)
    $inv = New-MigLinuxScript -Template 'linux-inventory.sh' -Vars ([ordered]@{ DISK_FULL_PCT = '90'; DBPORTS = '5432 3306' })
    $f = Join-Path ([IO.Path]::GetTempPath()) "ssp-inv-$([guid]::NewGuid().ToString('N')).sh"; [IO.File]::WriteAllText($f, "set -eo pipefail`n" + $inv)
    $out = (& $bashExe @bashArgs $f 2>&1) -join "`n"; Remove-Item $f -Force
    $map = ConvertFrom-MigLinuxOutput -Text $out
    Assert-Test -Name 'Template: linux-inventory.sh runs read-only to the end under set -eo pipefail' -Condition ((Get-MigLinuxValue $map 'done') -eq 'yes') -Detail (($out -split "`n" | Select-Object -Last 3) -join ' | ')
    $rm = New-MigLinuxScript -Template 'linux-user-remove.sh' -Vars ([ordered]@{ U = 'sspnosuchuser'; MARK = 'SSP migration break-glass'; FORCE = 'no'; DRYRUN = 'yes' })
    $f = Join-Path ([IO.Path]::GetTempPath()) "ssp-rm-$([guid]::NewGuid().ToString('N')).sh"; [IO.File]::WriteAllText($f, "set -eo pipefail`n" + $rm)
    $map = ConvertFrom-MigLinuxOutput -Text ((& $bashExe @bashArgs $f 2>&1) -join "`n"); Remove-Item $f -Force
    Assert-Test -Name 'Template: linux-user-remove.sh reports an absent account' -Condition ((Get-MigLinuxValue $map 'result') -eq 'absent' -and (Get-MigLinuxValue $map 'done') -eq 'yes')
}
#endregion

#region Move to VM folder -----------------------------------------------------------------------------------------
$global:MgVMs.Clear(); New-MgVm 'APP01'; New-MgVm 'DB01'; New-MgVm 'WEB01' -Folder 'Web'; New-MgVm 'OTHERDC' -Dc 'DC-B'
$facts = [ordered]@{
    preflight = [ordered]@{ vms = @(@{ name = 'APP01' }, @{ name = 'DB01' }, @{ name = 'WEB01' }, @{ name = 'OTHERDC' }) }
    restore   = [ordered]@{ vms = @(@{ name = 'APP01'; targetVmId = 'VirtualMachine-vm-APP01' }, @{ name = 'DB01'; targetVmId = '' }, @{ name = 'WEB01' }, @{ name = 'OTHERDC' }) }
}
$wid = New-MgWave -Vms 'APP01', 'DB01', 'WEB01', 'OTHERDC' -Facts $facts
$ctx = New-TestContext -ItemId 'migration-move-folder'
$r = Invoke-TestHandler -Handler 'Move-MigrationVmFolder.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Folder = 'DC-A/Apps'; PerVmFolders = "WEB01 = DC-A/Web"; Context = $ctx }
Assert-Test -Name 'Folder: validate only moves nothing' -Condition ($r.Result.Mode -eq 'Validate' -and $global:MgMoves.Count -eq 0 -and ($r.Result.Details -match 'WouldMove').Count -eq 2) -Detail "$($r.Error) $($r.Result.Details -join ' / ')"
Assert-Test -Name 'Folder: already in place recognised, other datacenter refused' -Condition (($r.Result.Details -match 'WEB01 \[OK\] AlreadyThere').Count -eq 1 -and ($r.Result.Details -match 'OTHERDC \[FAIL\].*datacenter DC-B').Count -eq 1 -and $r.Result.Verdict -eq 'FAIL')
Assert-Test -Name 'Folder: validate only records no facts' -Condition (-not (Get-MgWaveFacts $wid 'move-folder'))
$global:MgVMs.Remove('OTHERDC')
$r = Invoke-TestHandler -Handler 'Move-MigrationVmFolder.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Folder = 'DC-A/Apps'; PerVmFolders = "WEB01 = DC-A/Web"; Context = (New-TestContext -ItemId 'migration-move-folder') }
Assert-Test -Name 'Folder: moves verified by id, missing VM reported' -Condition ((($global:MgMoves) -join ',') -eq 'APP01->Apps,DB01->Apps' -and ($r.Result.Details -match 'OTHERDC \[FAIL\].*not found').Count -eq 1) -Detail ($r.Result.Details -join ' / ')
Assert-Test -Name 'Folder: facts recorded for the wave' -Condition ((Get-MgWaveFacts $wid 'move-folder').summary -match '2 moved, 1 already there, 1 failed')
$r = Invoke-TestHandler -Handler 'Move-MigrationVmFolder.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Folder = 'DC-A/vCLS'; Context = (New-TestContext) }
Assert-Test -Name 'Folder: the vCLS folder is never a destination' -Condition (($r.Result.Details -match 'vCLS system folder').Count -ge 1)
$r = Invoke-TestHandler -Handler 'Move-MigrationVmFolder.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; PerVmFolders = "NOTINWAVE = DC-A/Apps"; Context = (New-TestContext) }
Assert-Test -Name 'Folder: per-VM line for a VM outside the wave refused' -Condition ($r.Error -match 'not a VM of this wave')
#endregion

#region Break-glass removal (step 12) ------------------------------------------------------------------------------
$global:MgVMs.Clear(); New-MgVm 'APP01'; New-MgVm 'DB01'; New-MgVm 'OWNER01'; New-MgVm 'OFF01' -Power 'PoweredOff'
$facts = [ordered]@{
    preflight = [ordered]@{ vms = @(@{ name = 'APP01'; family = 'windows'; guestAccess = $true }, @{ name = 'DB01'; family = 'windows'; guestAccess = $true }, @{ name = 'OWNER01'; family = 'windows'; guestAccess = $false }, @{ name = 'OFF01'; family = 'windows'; guestAccess = $true }) }
    restore   = [ordered]@{ vms = @(@{ name = 'APP01'; targetVmId = 'VirtualMachine-vm-APP01' }, @{ name = 'DB01' }, @{ name = 'OWNER01' }, @{ name = 'OFF01' }) }
}
$wid = New-MgWave -Vms 'APP01', 'DB01', 'OWNER01', 'OFF01' -Facts $facts
$global:MgGuest.Clear(); $global:MgAnswer = @{ 'DB01' = @{ action = 'SkippedNotOwned'; detail = 'the account was not created by the portal - left in place' } }
$r = Invoke-TestHandler -Handler 'Remove-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $false; Context = (New-TestContext -ItemId 'migration-remove-local-admin') }
$d = $r.Result.Details -join ' / '
Assert-Test -Name 'Remove: owned account removed, payload carries the account and the boot task' -Condition ($d -match 'APP01 \[OK\] Removed' -and @($global:MgGuest | Where-Object { $_.VM -eq 'APP01' -and $_.Payload.user -eq 'mig-admin' -and $_.Payload.bootTaskName -eq 'SSP-Migration-RevertToDhcp' -and $_.Payload.force -eq $false }).Count -eq 1) -Detail "$($r.Error) $d"
Assert-Test -Name 'Remove: account not created by the portal left in place (WARN)' -Condition ($d -match 'DB01 \[WARN\] SkippedNotOwned')
Assert-Test -Name 'Remove: owner-managed VM skipped, powered-off VM fails clearly' -Condition ($d -match 'OWNER01 \[WARN\] Skipped' -and $d -match 'OFF01 \[FAIL\] Failed.*powered on' -and $r.Result.Verdict -eq 'FAIL')
Assert-Test -Name 'Remove: guest credential first, break-glass login as fallback' -Condition ((@($global:MgGuest | Where-Object VM -eq 'APP01')[0]).User -eq 'CORP\svc-guest')
$global:MgGuest.Clear(); $global:MgAnswer = @{ 'APP01' = @{ Throw = 'Failed to authenticate with the guest operating system using the supplied credentials.' } }
Set-Item -Path function:global:Invoke-VMScript -Value {
    param($VM, $Server, $GuestCredential, $ScriptText, $ScriptType, $ToolsWaitSecs, [Parameter(ValueFromRemainingArguments)] $Rest)
    $global:MgGuest.Add([pscustomobject]@{ VM = $VM.Name; User = $GuestCredential.UserName })
    if ($GuestCredential.UserName -eq 'CORP\svc-guest') { throw 'Failed to authenticate with the guest operating system using the supplied credentials.' }
    [pscustomobject]@{ ScriptOutput = ('__SSP_JSON=' + (@{ action = 'RemovalScheduled'; bootTask = 'Cancelled'; status = 'OK'; detail = 'removed by a SYSTEM task in about one minute' } | ConvertTo-Json -Compress) + "`n__SSP_EXIT=0"); ExitCode = 0 }
}
$global:MgVMs.Remove('DB01'); $global:MgVMs.Remove('OFF01')
$r = Invoke-TestHandler -Handler 'Remove-MigrationLocalAdmin.ps1' -Parameters @{ WaveId = $wid; Site = 'DC1'; DryRun = $true; Context = (New-TestContext -ItemId 'migration-remove-local-admin') }
$d = $r.Result.Details -join ' / '
Assert-Test -Name 'Remove: domain unreachable - logs in as the break-glass account, removal scheduled' -Condition ($d -match 'APP01 \[OK\] RemovalScheduled Cancelled' -and (@($global:MgGuest | Where-Object VM -eq 'APP01').User -join ',') -eq 'CORP\svc-guest,mig-admin') -Detail $d
#endregion

#region Break-glass sweep (tool) -----------------------------------------------------------------------------------
$global:MgVMs.Clear()
New-MgVm 'CL1-APP'; New-MgVm 'CL1-WG'; New-MgVm 'CL1-DC'; New-MgVm 'CL1-NONE'; New-MgVm 'CL1-FOREIGN'; New-MgVm 'CL1-NOTOOLS' -Tools 'guestToolsNotRunning'; New-MgVm 'CL1-LNX' -Family 'linuxGuest'; New-MgVm 'CL2-OTHER'
$global:MgAnswer = @{
    'CL1-WG' = @{ partOfDomain = $false; domain = '' }; 'CL1-DC' = @{ domainRole = 5 }; 'CL1-NONE' = @{ localAdmin = 'Absent' }; 'CL1-FOREIGN' = @{ localAdminOwned = $false }
}
Set-Item -Path function:global:Invoke-VMScript -Value $global:MgTemplateStub
$global:MgGuest.Clear()
$sweepCtx = New-TestContext -ItemId 'migration-local-admin-sweep'
$r = Invoke-TestHandler -Handler 'Invoke-MigrationLocalAdminSweep.ps1' -Parameters @{ Site = 'DC1'; Cluster = 'CL1'; Action = 'Scan'; Context = $sweepCtx }
$d = $r.Result.Details -join ' / '
Assert-Test -Name 'Sweep: scan is read-only (inventory template only), Linux and other clusters out of scope' -Condition (-not $r.Error -and @($global:MgGuest | Where-Object Template -ne 'inventory').Count -eq 0 -and $r.Result.Scanned -eq 6 -and $d -notmatch 'CL2-OTHER|CL1-LNX') -Detail "$($r.Error) $d"
Assert-Test -Name 'Sweep: accounts found, unreachable VM listed (never hidden)' -Condition ($r.Result.WithAccount -eq 3 -and ($r.Result.Unreachable -join ' ') -match 'CL1-NOTOOLS' -and $r.Result.Verdict -eq 'WARN')
$global:MgGuest.Clear()
$r = Invoke-TestHandler -Handler 'Invoke-MigrationLocalAdminSweep.ps1' -Parameters @{ Site = 'DC1'; Cluster = 'CL1'; Action = 'RemoveOwned'; Context = $sweepCtx }
$d = $r.Result.Details -join ' / '
$removed = @($global:MgGuest | Where-Object Template -eq 'remove' | ForEach-Object VM)
Assert-Test -Name 'Sweep: removes only portal-created accounts on domain members' -Condition ((($removed) -join ',') -eq 'CL1-APP') -Detail "removed: $($removed -join ','); $d"
Assert-Test -Name 'Sweep: workgroup VM kept (may be the only way in), foreign account kept, DC never touched' -Condition ($d -match 'CL1-WG.*not domain-joined' -and $d -match 'CL1-FOREIGN.*not created by the portal' -and $d -notmatch 'CL1-DC')
$r = Invoke-TestHandler -Handler 'Invoke-MigrationLocalAdminSweep.ps1' -Parameters @{ Site = 'DC1'; Cluster = 'NOPE'; Context = $sweepCtx }
Assert-Test -Name 'Sweep: unknown cluster refused' -Condition ($r.Error -match "Cluster 'NOPE' was not found")
$r = Invoke-TestHandler -Handler 'Invoke-MigrationLocalAdminSweep.ps1' -Parameters @{ Site = 'DC1'; MaxVms = 3; Context = $sweepCtx }
Assert-Test -Name 'Sweep: scope limit enforced' -Condition ($r.Error -match 'narrow it to a cluster')
#endregion

'Get-VM', 'Get-Cluster', 'Get-Datacenter', 'Get-Folder', 'Move-VM', 'Invoke-VMScript', 'Get-PortalVaultSecret', 'Get-PortalVaultEntry', 'New-MgVm' |
    ForEach-Object { Remove-Item "function:global:$_" -ErrorAction SilentlyContinue }
