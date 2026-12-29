#Requires -Version 7.2
<#
.SYNOPSIS
    Diagnoses guest operations (VMware Tools / Invoke-VMScript) exactly as a portal job runs them: the site's vCenter
    account from the vault, the guest credential from the vault, the portal's script wrapper. Read-only on the VM.
.DESCRIPTION
    Runs, in order, and stops at nothing (each test reports OK / FAIL):
      1. connection with the portal account of the site (Admin > vCenter connections);
      2. Guest operations privileges of that account on the VM (Query, Execute, Modify);
      3. the guest credential: user name and password shape (length, leading / trailing spaces) - never the password;
      4. Invoke-VMScript 'whoami' with the vault credential;
      5. the same with a credential typed now (-PromptGuestCredential), to compare with 4;
      6. a small script through the portal wrapper;
      7. a large script (~40 KB, the size of the migration scripts) through the portal wrapper.
    Run it on the portal server, from the portal folder, with the account that runs the portal (the vault key belongs
    to it).
.EXAMPLE
    pwsh -File .\tools\Test-PortalGuestOps.ps1 -Site DC1 -VMName APP01 -CredentialId guest-windows-ops -PromptGuestCredential
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Site,
    [Parameter(Mandatory)] [string] $VMName,
    [Parameter(Mandatory)] [string] $CredentialId,
    [string] $ItemId = 'migration-local-admin',
    [string[]] $Teams = @(),
    [ValidateSet('windows', 'linux')] [string] $Family = 'windows',
    [switch] $PromptGuestCredential
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$env:SSP_PORTAL_ROOT = $root
foreach ($m in 'modules/Portal.Core.psm1', 'modules/Portal.Security.psm1', 'modules/Portal.Jobs.psm1', 'modules/Portal.Vault.psm1', 'modules/Portal.Data.psm1',
               'automation/lib/Portal.Vsphere.psm1', 'automation/lib/Portal.Guest.psm1') {
    Import-Module (Join-Path $root $m) -Force -DisableNameChecking -WarningAction SilentlyContinue
}
function global:Write-JobLog { param([string] $Message, [string] $Level = 'INFO') Write-Host "      [$Level] $Message" -ForegroundColor DarkGray }
function Step([string] $n, [string] $t) { Write-Host "`n$n. $t" -ForegroundColor Cyan }
function Ok([string] $t) { Write-Host "   OK    $t" -ForegroundColor Green }
function Bad([string] $t) { Write-Host "   FAIL  $t" -ForegroundColor Red }
$type = if ($Family -eq 'windows') { 'PowerShell' } else { 'Bash' }

$pcli = Get-Module -ListAvailable VMware.VimAutomation.Core | Sort-Object Version -Descending | Select-Object -First 1
Write-Host "Portal root: $root  |  PowerShell $($PSVersionTable.PSVersion)  |  PowerCLI Core $($pcli.Version)  |  run as $([Environment]::UserDomainName)\$([Environment]::UserName)"

Step 1 "Connect to site $Site with the portal account"
try { $srv = Connect-PortalVIServer -SiteCode $Site; Ok "$($srv.Name) as $($srv.User)" } catch { Bad $_.Exception.Message; return }
$vm = @(Get-VM -Name ([System.Management.Automation.WildcardPattern]::Escape($VMName)) -Server $srv -ErrorAction SilentlyContinue | Where-Object Name -ieq $VMName)[0]
if (-not $vm) { Bad "VM '$VMName' not found in $($srv.Name)"; return }
Write-Host "   VM: $($vm.Name)  power $($vm.PowerState)  Tools $($vm.ExtensionData.Guest.ToolsRunningStatus) $($vm.ExtensionData.Guest.ToolsVersion)  OS $($vm.ExtensionData.Guest.GuestFullName)"

Step 2 "Guest operations privileges of $($srv.User) on the VM"
try {
    $am = Get-View AuthorizationManager -Server $srv
    $privs = 'VirtualMachine.GuestOperations.Query', 'VirtualMachine.GuestOperations.Execute', 'VirtualMachine.GuestOperations.Modify'
    $res = $am.HasUserPrivilegeOnEntities(@($vm.ExtensionData.MoRef), [string]$srv.User, $privs)
    foreach ($p in $res[0].PrivAvailability) { if ($p.IsGranted) { Ok $p.PrivId } else { Bad "$($p.PrivId) NOT granted" } }
}
catch { Write-Host "   (could not check: $($_.Exception.Message))" -ForegroundColor Yellow }

Step 3 "Guest credential '$CredentialId' from the vault"
try {
    $cred = Get-PortalVaultCredential -Id $CredentialId -Purpose item -ItemId $ItemId -Teams $Teams -Actor 'Test-PortalGuestOps'
    $pw = $cred.GetNetworkCredential().Password
    Ok "user '$($cred.UserName)', password $($pw.Length) characters"
    if ($pw -ne $pw.Trim()) { Bad 'the password starts or ends with a space / line break (pasted?) - edit the vault entry' }
    if ($cred.UserName -ne $cred.UserName.Trim()) { Bad 'the user name starts or ends with a space' }
}
catch { Bad $_.Exception.Message; return }

Step 4 "Invoke-VMScript 'whoami' with the vault credential"
$st = if ($Family -eq 'windows') { 'Powershell' } else { 'Bash' }
try { $r = Invoke-VMScript -VM $vm -Server $srv -GuestCredential $cred -ScriptType $st -ScriptText 'whoami' -ToolsWaitSecs 120 -ErrorAction Stop; Ok ("$($r.ScriptOutput)".Trim()) }
catch { Bad $_.Exception.Message }

if ($PromptGuestCredential) {
    Step 5 'Invoke-VMScript whoami with a credential typed now'
    $typed = Get-Credential -UserName $cred.UserName -Message "Guest password of $VMName"
    try { $r = Invoke-VMScript -VM $vm -Server $srv -GuestCredential $typed -ScriptType $st -ScriptText 'whoami' -ToolsWaitSecs 120 -ErrorAction Stop; Ok ("$($r.ScriptOutput)".Trim()) }
    catch { Bad $_.Exception.Message }
    if ($typed.GetNetworkCredential().Password -ceq $pw) { Write-Host '   the typed password IS the vault password' } else { Write-Host '   the typed password DIFFERS from the vault password' -ForegroundColor Yellow }
}

$small = if ($Family -eq 'windows') { 'Write-Output ("user=" + [Environment]::UserName); Write-Output ("ps=" + $PSVersionTable.PSVersion)' } else { 'echo "user=$(id -un)"' }
Step 6 'Small script through the portal wrapper'
try { $o = Invoke-PortalGuestScript -VM $vm -Server $srv -Credential $cred -ScriptText $small -Type $type -TimeoutSeconds 120 -Description 'diagnostic (small)'; Ok (($o -split "`n" | Where-Object { $_.Trim() }) -join ' | ') }
catch { Bad $_.Exception.Message }

Step 7 'Large script (~40 KB) through the portal wrapper'
$pad = ('# ' + ('x' * 98) + "`n") * 400
try { $o = Invoke-PortalGuestScript -VM $vm -Server $srv -Credential $cred -ScriptText ($pad + $small) -Type $type -TimeoutSeconds 120 -Description 'diagnostic (large)'; Ok (($o -split "`n" | Where-Object { $_.Trim() }) -join ' | ') }
catch { Bad $_.Exception.Message }

Disconnect-VIServer -Server $srv -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "`nDone. Send this output (it contains no password)." -ForegroundColor Cyan
