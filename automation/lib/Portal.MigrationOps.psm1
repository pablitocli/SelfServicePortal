#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.MigrationOps - shared plumbing of the migration step handlers (automation/handlers/*Migration*.ps1).
.DESCRIPTION
    - Wave context: the wave, its settings (operations.migration), the facts of earlier steps; facts are only written
      by real runs (a dry run never changes what the next steps rely on).
    - vCenter: one session per site (source sites + the target site of the wave), VM lookup by id / exact name,
      guest family (VMware Tools first, configured guest id as fallback), network snapshot from VMware Tools.
    - Veeam Backup & Replication: module loading (PowerShell 7 on Windows with the VBR console), connection with a
      vault credential, restore points per VM of a job (backup found by job id, not by name).
    - Guest operations through VMware Tools (no WinRM / SSH): templates in automation/lib/migration, payloads in base64
      JSON (Windows) or validated shell assignments (Linux), structured output.
    - IPv4 helpers, DNS lookups against the configured DNS servers, per-VM verdicts.
#>

Set-StrictMode -Version Latest

$script:TemplateDir = Join-Path $PSScriptRoot 'migration'
$script:LoginError  = 'InvalidGuestLogin|incorrect user name|authentication|logon failure|Failed to authenticate|password'

function Write-MigLog {
    param([string] $Message, [string] $Level = 'INFO')
    if (Get-Command Write-JobLog -ErrorAction SilentlyContinue) { Write-JobLog -Level $Level $Message } else { Write-Host "[$Level] $Message" }
}

function Get-MigVal {
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { return $p.Value }
    return $Default
}

#region Wave context ----------------------------------------------------------------------------------------

function Initialize-MigJob {
    <#
    .SYNOPSIS Loads the wave of a step run. Returns @{ Wave; Settings; Step; DryRun; Context; RequestId }.
    .NOTES    Gating was enforced when the step was submitted; this re-checks only what can change while a request
              waits for approval (the wave closed or rolled back).
    #>
    param([Parameter(Mandatory)] [string] $WaveId, [Parameter(Mandatory)] [string] $Step, [Parameter(Mandatory)] $Context, [bool] $DryRun)
    if (-not (Get-Command Get-PortalMigrationWave -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path (Get-PortalRoot) 'modules/Portal.Migration.psm1') -Force -Global -DisableNameChecking
    }
    $w = Get-PortalMigrationWave -Id $WaveId
    if (-not $w) { throw "Wave $WaveId not found." }
    if ($w.status -in 'Completed', 'Cancelled') { throw "Wave $WaveId is $($w.status)." }
    if ($w.status -eq 'RolledBack' -and $Step -ne 'fix-network') { throw "Wave $WaveId was rolled back; create a new wave to try again." }
    $set = Get-PortalMigrationSettings
    Write-MigLog -Level STEP "Wave $($w.id) '$($w.name)' - $(@($w.vms).Count) VM(s) -> $($w.target.site) - step '$Step'$(if ($DryRun) { ' (VALIDATE ONLY: nothing is changed)' })"
    return [pscustomobject]@{ Wave = $w; Settings = $set; Step = $Step; DryRun = [bool]$DryRun; Context = $Context; RequestId = [string]$Context.RequestId
                              Secrets = [System.Collections.Generic.List[string]]::new() }
}

function Save-MigFacts {
    <# Records the facts of this step (real runs only). #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [System.Collections.IDictionary] $Facts, [switch] $Merge)
    if ($Job.DryRun) { return }
    Set-PortalMigrationFacts -WaveId $Job.Wave.id -Step $Job.Step -Facts $Facts -RequestId $Job.RequestId -Merge:$Merge
}

function Get-MigFacts {
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string] $Step, [switch] $Required)
    $f = Get-MigVal (Get-MigVal $Job.Wave 'facts' @{}) $Step $null
    if (-not $f -and $Required) { throw "Step '$Step' has no recorded result for this wave: run it first." }
    return $f
}

function Get-MigVmFacts {
    <# The pre-flight record of a VM (identity, site, family, network). #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string] $Name)
    $pre = Get-MigFacts -Job $Job -Step 'preflight'
    if (-not $pre) { return $null }
    return (@(Get-MigVal $pre 'vms' @()) | Where-Object { [string]$_.name -ieq $Name } | Select-Object -First 1)
}

function Get-MigCredential {
    <#
    .SYNOPSIS PSCredential of a migration vault entry (operations.migration.credentials.<Key>); scope = this item + teams.
    .PARAMETER Optional  Return $null (with a warning) instead of throwing when the entry is not configured / not found.
    #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [ValidateSet('guestWindows', 'guestLinux', 'localAdmin', 'veeam')] [string] $Key, [switch] $Optional)
    $id = [string](Get-MigVal $Job.Settings.credentials $Key '')
    if (-not $id) {
        if ($Optional) { return $null }
        throw "No vault entry is configured for the migration credential '$Key' (Admin > Migration)."
    }
    $ctx = $Job.Context
    try {
        $sec = Get-PortalVaultSecret -Id $id -Purpose item -ItemId ([string]$ctx.ItemId) -Teams @($ctx.Teams) -RequestId $Job.RequestId -Actor 'runner'
    }
    catch {
        if ($Optional) { Write-MigLog -Level WARN "Credential '$Key' (vault '$id'): $($_.Exception.Message)"; return $null }
        throw "Credential '$Key' (vault '$id'): $($_.Exception.Message)"
    }
    $pw = $sec.Credential.GetNetworkCredential().Password
    $Job.Secrets.Add($pw)
    $js = Get-Variable -Scope Global -Name JobSecrets -ValueOnly -ErrorAction SilentlyContinue
    if ($js -is [System.Collections.Generic.List[string]]) { $js.Add($pw) }
    Write-MigLog "Credential $Key <- vault '$id' (user $($sec.Credential.UserName))"
    return $sec.Credential
}

function Get-MigLocalAdminName {
    <# Account name of the break-glass account (user name of its vault entry, without a domain / .\ prefix). #>
    param([Parameter(Mandatory)] $Job)
    $id = [string](Get-MigVal $Job.Settings.credentials 'localAdmin' '')
    $e = if ($id) { Get-PortalVaultEntry -Id $id } else { $null }
    $u = if ($e -and $e.username) { [string]$e.username } else { 'localadmin' }
    $u = ($u -split '\\')[-1]
    if ($u -notmatch '^[A-Za-z_][A-Za-z0-9_.-]{0,19}$') { throw "The break-glass account name '$u' (vault entry '$id') is not a valid local account name (1-20 letters, digits, _ . -)." }
    return $u
}

function Get-MigWindowsBase {
    <# Payload values every Windows guest script shares. #>
    param([Parameter(Mandatory)] $Job)
    $w = $Job.Settings.windows
    return [ordered]@{
        bootTaskName = [string]$w.bootTaskName; dataFolder = [string]$w.dataFolder; markerKey = 'HKLM:\SOFTWARE\SelfServicePortal\Migration'
        localAdmin = (Get-MigLocalAdminName -Job $Job); minFreeGB = [double]$w.minFreeGB; minFreePercent = [int]$w.minFreePercent
    }
}

#endregion

#region vCenter ---------------------------------------------------------------------------------------------

function Connect-MigSites {
    <#
    .SYNOPSIS One PowerCLI session per site code. The target site reuses the runner session (Context.VIServer).
    .OUTPUTS  [ordered] code -> VIServer (sites that did not answer are missing; a warning is logged).
    #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string[]] $Codes, [switch] $AllRequired)
    $out = [ordered]@{}
    foreach ($c in @($Codes | Where-Object { $_ } | Select-Object -Unique)) {
        if ($Job.Context.VIServer -and $Job.Context.Site -and [string]$Job.Context.Site.code -eq $c) { $out[$c] = $Job.Context.VIServer; continue }
        try {
            Write-MigLog -Level STEP "Connecting to site $c"
            $out[$c] = Connect-PortalVIServer -SiteCode $c
            Write-MigLog -Level OK "Connected to $($out[$c].Name) (site $c)"
        }
        catch {
            if ($AllRequired) { throw "Site ${c}: $($_.Exception.Message)" }
            Write-MigLog -Level WARN "Site $c did not answer: $($_.Exception.Message)"
        }
    }
    return $out
}

function Disconnect-MigSites {
    param($Sessions, $Job)
    if (-not $Sessions) { return }
    foreach ($k in @($Sessions.Keys)) {
        $s = $Sessions[$k]
        if ($Job -and $Job.Context.VIServer -and $s -eq $Job.Context.VIServer) { continue }
        Disconnect-PortalVIServer -Server $s
    }
}

function Get-MigShortName { param([string] $Name) return ("$Name".Trim().Split('.')[0]).ToLowerInvariant() }

function Find-MigVm {
    <#
    .SYNOPSIS Finds a VM by id (preferred, stable across renames) or by exact name (never a wildcard match).
    .OUTPUTS  Array of VMs (0, 1 or more: the caller decides what an ambiguity means).
    #>
    param([Parameter(Mandatory)] $Server, [string] $Name, [string] $Id)
    if ($Id) {
        $v = @(Get-VM -Id $Id -Server $Server -ErrorAction SilentlyContinue)
        if ($v.Count) { return $v }
    }
    if (-not $Name) { return @() }
    $esc = [System.Management.Automation.WildcardPattern]::Escape($Name)
    return @(Get-VM -Name $esc -Server $Server -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $Name })
}

function Get-MigVmVCenter { param($Vm) try { return ([string]$Vm.Uid -split '@')[-1].Split(':')[0] } catch { return '' } }

function Get-MigGuestFamily {
    <# windows | linux | '' from VMware Tools (GuestFamily), else the configured guest id. Returns @{ family; source; toolsFamily; guestId }. #>
    param([Parameter(Mandatory)] $Vm)
    $tf = ''; $gid = ''
    try { $tf = [string]$Vm.ExtensionData.Guest.GuestFamily } catch { $tf = '' }
    try { $gid = [string]$Vm.ExtensionData.Config.GuestId } catch { $gid = '' }
    $fromId = if ($gid -match '^windows') { 'windows' }
              elseif ($gid -match '(?i)^(rhel|redhat|centos|ubuntu|debian|sles|suse|opensuse|oracle|fedora|alma|rocky|photon|amazon|asianux|coreos|genericLinux|other\d*x?Linux|other\d*Linux|linux|vmwarePhoton|mandr|turbo|miracle|kylin|prolinux|fusionos)') { 'linux' } else { '' }
    $fromTools = if ($tf -match '^windows') { 'windows' } elseif ($tf -match '^linux') { 'linux' } else { '' }
    $fam = if ($fromTools) { $fromTools } else { $fromId }
    return [pscustomobject]@{ family = $fam; source = $(if ($fromTools) { 'VMware Tools' } elseif ($fromId) { 'guest id' } else { '' }); toolsFamily = $fromTools; guestId = $gid; idFamily = $fromId }
}

function Get-MigToolsStatus { param($Vm) try { return [string]$Vm.ExtensionData.Guest.ToolsRunningStatus } catch { return '' } }

function Get-MigVmNetwork {
    <#
    .SYNOPSIS Network of a VM from vCenter + VMware Tools (no guest login): every vNIC with port group, MAC, type,
              connected, IPv4/prefix; the default gateway and DNS servers the guest reports.
    #>
    param([Parameter(Mandatory)] $Vm)
    $gNets = @(); $stacks = @()
    try { $gNets = @($Vm.ExtensionData.Guest.Net) } catch { }
    try { $stacks = @($Vm.ExtensionData.Guest.IpStack) } catch { }
    $route = @($stacks | ForEach-Object { try { $_.IpRouteConfig.IpRoute } catch { } } | Where-Object { $_ -and $_.Network -eq '0.0.0.0' -and $_.PrefixLength -eq 0 }) | Select-Object -First 1
    $gw = if ($route) { try { [string]$route.Gateway.IpAddress } catch { '' } } else { '' }
    $dns = @($stacks | ForEach-Object { try { @($_.DnsConfig.IpAddress) } catch { } } | Where-Object { $_ -and "$_" -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -Unique)
    $nics = foreach ($nic in @(Get-NetworkAdapter -VM $Vm -ErrorAction SilentlyContinue)) {
        $g = $gNets | Where-Object { "$($_.MacAddress)" -ieq "$($nic.MacAddress)" } | Select-Object -First 1
        $ips = @()
        if ($g) {
            try { $ips = @(@($g.IpConfig.IpAddress) | Where-Object { "$($_.IpAddress)" -match '^\d{1,3}(\.\d{1,3}){3}$' -and "$($_.IpAddress)" -notlike '169.254.*' } | ForEach-Object { "$($_.IpAddress)/$($_.PrefixLength)" }) } catch { }
            if (-not $ips.Count) { $ips = @(@($g.IpAddress) | Where-Object { "$_" -match '^\d{1,3}(\.\d{1,3}){3}$' -and "$_" -notlike '169.254.*' }) }
        }
        [ordered]@{ adapter = [string]$nic.Name; portGroup = [string]$nic.NetworkName; mac = ([string]$nic.MacAddress).ToLowerInvariant(); type = [string]$nic.Type
                    connected = [bool]$(try { $nic.ConnectionState.Connected } catch { $false }); ipv4 = $ips }
    }
    $nics = @($nics)
    if ($nics.Count -eq 1 -and -not @($nics[0].ipv4).Count) {
        $nics[0].ipv4 = @(@($Vm.Guest.IPAddress) | Where-Object { "$_" -match '^\d{1,3}(\.\d{1,3}){3}$' -and "$_" -notlike '169.254.*' })
    }
    $summary = (@($nics | ForEach-Object { '{0} [{1}] {2}' -f $_.portGroup, $_.mac, $(if (@($_.ipv4).Count) { @($_.ipv4) -join ',' } else { 'no IP' }) }) -join '; ')
    return [ordered]@{ nics = $nics; gateway = $gw; dns = $dns; summary = $summary }
}

function Get-MigVmIPv4 {
    param([Parameter(Mandatory)] $Vm)
    return @(@($Vm.Guest.IPAddress) | Where-Object { "$_" -match '^\d{1,3}(\.\d{1,3}){3}$' -and "$_" -notlike '169.254.*' -and "$_" -notlike '127.*' })
}

function Wait-MigPowerOff {
    <# Polls a VM (by id) until it is no longer PoweredOn. Returns $true when off before the deadline. #>
    param([Parameter(Mandatory)] $Server, [Parameter(Mandatory)] [string] $Id, [int] $TimeoutSeconds = 600, [int] $PollSeconds = 10)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $v = Get-VM -Id $Id -Server $Server -ErrorAction SilentlyContinue
        if ($v -and [string]$v.PowerState -ne 'PoweredOn') { return $true }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds $PollSeconds
    } while ($true)
}

function Get-MigPortGroups {
    <# Valid port groups of a vCenter (distributed, uplinks excluded, and standard). #>
    param([Parameter(Mandatory)] $Server)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($pg in @(Get-VDPortgroup -Server $Server -ErrorAction SilentlyContinue)) {
        if ($pg.PSObject.Properties['IsUplink'] -and $pg.IsUplink) { continue }
        $vlan = ''
        try { $vc = $pg.VlanConfiguration; if ($vc) { $vlan = if ($vc.PSObject.Properties['VlanId'] -and $vc.VlanId) { [string]$vc.VlanId } elseif ($vc.PSObject.Properties['Ranges'] -and $vc.Ranges) { 'trunk' } else { '' } } } catch { }
        $list.Add([pscustomobject]@{ Name = [string]$pg.Name; Vlan = $vlan; Distributed = $true })
    }
    foreach ($pg in @(Get-VirtualPortGroup -Standard -Server $Server -ErrorAction SilentlyContinue)) {
        if ($list.Name -contains [string]$pg.Name) { continue }
        $list.Add([pscustomobject]@{ Name = [string]$pg.Name; Vlan = [string]$pg.VLanId; Distributed = $false })
    }
    return @($list | Sort-Object Name)
}

function Set-MigNicPortGroup {
    <#
    .SYNOPSIS Puts a NIC on a port group (Set-NetworkAdapter; the vSphere API when PowerCLI fails with _connectionId).
    .OUTPUTS  'Set-NetworkAdapter' | 'vSphere API'
    #>
    param([Parameter(Mandatory)] $Server, [Parameter(Mandatory)] $Vm, [Parameter(Mandatory)] $Nic, [Parameter(Mandatory)] [string] $PortGroupName)
    $pg = Get-VDPortgroup -Server $Server -Name $PortGroupName -ErrorAction SilentlyContinue | Select-Object -First 1
    $isDvs = [bool]$pg
    if (-not $pg) { $pg = Get-VirtualPortGroup -Server $Server -Standard -Name $PortGroupName -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $pg) { throw "port group '$PortGroupName' not found in $($Server.Name)" }
    $connectNow = ("$($Vm.PowerState)" -eq 'PoweredOn')
    try {
        $p = @{ NetworkAdapter = $Nic; Portgroup = $pg; StartConnected = $true; Confirm = $false; ErrorAction = 'Stop' }
        if ($connectNow) { $p.Connected = $true }
        Set-NetworkAdapter @p | Out-Null
        return 'Set-NetworkAdapter'
    }
    catch { if ($_.Exception.Message -notmatch '_connectionId|Field not found') { throw } }

    $dev = $Nic.ExtensionData
    if ($isDvs) {
        $backing = New-Object VMware.Vim.VirtualEthernetCardDistributedVirtualPortBackingInfo
        $backing.Port = New-Object VMware.Vim.DistributedVirtualSwitchPortConnection
        $backing.Port.PortgroupKey = $pg.Key
        $sw = $pg.VDSwitch
        $backing.Port.SwitchUuid = $(if ($sw.PSObject.Properties['Key'] -and $sw.Key) { $sw.Key } else { $sw.ExtensionData.Uuid })
    }
    else {
        $backing = New-Object VMware.Vim.VirtualEthernetCardNetworkBackingInfo
        $backing.DeviceName = $PortGroupName
    }
    $dev.Backing = $backing
    if (-not $dev.Connectable) { $dev.Connectable = New-Object VMware.Vim.VirtualDeviceConnectInfo }
    $dev.Connectable.StartConnected = $true
    if ($connectNow) { $dev.Connectable.Connected = $true }
    $change = New-Object VMware.Vim.VirtualDeviceConfigSpec
    $change.Operation = [VMware.Vim.VirtualDeviceConfigSpecOperation]::edit
    $change.Device = $dev
    $spec = New-Object VMware.Vim.VirtualMachineConfigSpec
    $spec.DeviceChange = @($change)
    $view = Get-View -Id $Vm.Id -Server $Server
    $view.ReconfigVM($spec)
    return 'vSphere API'
}

function Move-MigVmToFolder {
    <# Move-VM into a VM folder; the vSphere API (MoveIntoFolder_Task) when PowerCLI fails with _connectionId. #>
    param([Parameter(Mandatory)] $Server, [Parameter(Mandatory)] $Vm, [Parameter(Mandatory)] $Folder, [int] $TimeoutSeconds = 300)
    try { Move-VM -VM $Vm -InventoryLocation $Folder -Server $Server -Confirm:$false -ErrorAction Stop | Out-Null; return 'Move-VM' }
    catch {
        if ($_.Exception.Message -notmatch '_connectionId') { throw }
        Write-MigLog 'Move-VM failed with the PowerCLI _connectionId problem - moving through the vSphere API instead.'
        $folderView = Get-View -Id $Folder.Id -Server $Server -ErrorAction Stop
        $taskRef    = $folderView.MoveIntoFolder_Task(@($Vm.ExtensionData.MoRef))
        $task       = Get-View -Id $taskRef -Server $Server -ErrorAction Stop
        $waited     = 0
        while ("$($task.Info.State)" -in @('queued', 'running') -and $waited -lt $TimeoutSeconds) {
            Start-Sleep -Seconds 1; $waited++
            $task.UpdateViewData('Info')
        }
        if ("$($task.Info.State)" -in @('queued', 'running')) { throw "the move is still running in vCenter after $TimeoutSeconds s (task $($task.Info.Key)) - check the result in vCenter" }
        if ("$($task.Info.State)" -ne 'success') {
            $why = if ($task.Info.Error) { "$($task.Info.Error.LocalizedMessage)" } else { "task state $($task.Info.State)" }
            throw $why
        }
        return 'vSphere API'
    }
}

#endregion

#region Veeam Backup & Replication ---------------------------------------------------------------------------

function Import-MigVeeam {
    <# Loads Veeam.Backup.PowerShell (needs PowerShell 7 on Windows with the VBR console installed). #>
    if (Get-Command Get-VBRJob -ErrorAction SilentlyContinue) { return }
    if (-not $IsWindows) { throw 'The Veeam steps need the portal (job runner) on Windows with the Veeam Backup & Replication console: the Veeam PowerShell module only exists for Windows.' }
    # PowerShell 7 does not search the Windows PowerShell module folders, where modules are often installed.
    foreach ($p in @((Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Modules'), (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'))) {
        if ((Test-Path $p) -and (($env:PSModulePath -split ';') -notcontains $p)) { $env:PSModulePath += ";$p" }
    }
    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add('Veeam.Backup.PowerShell')
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
    foreach ($root in $roots) {
        foreach ($rel in 'Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1',
                         'Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell.psd1',
                         'Veeam\Backup and Replication\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1') {
            $p = Join-Path $root $rel; if (Test-Path $p) { $candidates.Add($p) }
        }
    }
    try {
        $reg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Veeam\Veeam Backup and Replication' -ErrorAction Stop
        foreach ($prop in 'ConsolePath', 'CorePath') {
            if ($reg.PSObject.Properties[$prop] -and $reg.$prop) { $p = Join-Path $reg.$prop 'Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1'; if (Test-Path $p) { $candidates.Add($p) } }
        }
    }
    catch { }
    foreach ($root in $roots) {
        $d = Join-Path $root 'Veeam'
        if (Test-Path $d) { Get-ChildItem -Path $d -Filter 'Veeam.Backup.PowerShell.psd1' -Recurse -Depth 4 -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_.FullName) } }
    }
    $tried = [System.Collections.Generic.List[string]]::new()
    foreach ($c in ($candidates | Select-Object -Unique)) {
        try {
            Import-Module $c -DisableNameChecking -ErrorAction Stop -Global
            if (Get-Command Get-VBRJob -ErrorAction SilentlyContinue) { return }
            $tried.Add("$c -> imported, but Get-VBRJob is not available")
        }
        catch { $tried.Add("$c -> $($_.Exception.Message)") }
    }
    throw ("The Veeam PowerShell module could not be loaded. Install the Veeam Backup & Replication console on the portal server. Tried:`n" + (($tried | ForEach-Object { "  - $_" }) -join "`n"))
}

function Connect-MigVbr {
    <#
    .SYNOPSIS Connect-VBRServer with the portal options; errors carry the inner exceptions and a hint.
    .PARAMETER AcceptTlsCertificate  Accept the certificate of the VBR server (self-signed / untrusted / name mismatch):
              Connect-VBRServer -ForceAcceptTlsCertificate (VBR 12.1+ console).
    #>
    param([Parameter(Mandatory)] [string] $Server, [int] $Port = 9392, [pscredential] $Credential, [switch] $AcceptTlsCertificate)
    $p = @{ Server = $Server; ErrorAction = 'Stop' }
    if ($Port -and $Port -ne 9392) { $p.Port = $Port }
    if ($Credential) { $p.Credential = $Credential }
    if ($AcceptTlsCertificate) {
        if ((Get-Command Connect-VBRServer).Parameters.ContainsKey('ForceAcceptTlsCertificate')) { $p.ForceAcceptTlsCertificate = $true }
        else { Write-MigLog -Level WARN 'This Veeam console has no -ForceAcceptTlsCertificate (VBR 12.1+): the certificate must be trusted by the portal server.' }
    }
    try { Connect-VBRServer @p }
    catch {
        $msgs = [System.Collections.Generic.List[string]]::new()
        $ex = $_.Exception
        while ($ex) { $m = "$($ex.Message)".Trim(); if ($m -and -not $msgs.Contains($m)) { $msgs.Add($m) }; $ex = $ex.InnerException }
        $all = $msgs -join ' -> '
        $hint = ''
        if ($all -match '(?i)ssl|tls|certificate|remote certificate|handshake|authentication failed because') {
            $hint = if ($AcceptTlsCertificate) { ' Check that the console on the portal server has the same version as the VBR server and that TCP ' + $(if ($Port) { $Port } else { 9392 }) + ' reaches it.' }
                    else { ' The VBR certificate is not trusted by the portal server (self-signed, or issued for another name: use the FQDN). Tick "Trust the VBR server certificate" (Admin > Migration > Advanced) or import the certificate into Trusted Root on the portal server.' }
        }
        elseif ($all -match '(?i)version|incompatible|not supported') { $hint = ' The Veeam console on the portal server must have the same version as the VBR server.' }
        throw "Veeam ${Server}: $all.$hint"
    }
}

function Connect-MigVeeam {
    <# Connects to the VBR server of operations.migration.veeam (vault credential, or the service account). #>
    param([Parameter(Mandatory)] $Job)
    $v = $Job.Settings.veeam
    if (-not $v.server) { throw 'No Veeam Backup & Replication server is configured (Admin > Migration).' }
    Import-MigVeeam
    $cred = if (-not $v.useCurrentUser) { Get-MigCredential -Job $Job -Key veeam } else { $null }
    Write-MigLog -Level STEP "Connecting to Veeam Backup & Replication $($v.server)"
    Connect-MigVbr -Server ([string]$v.server) -Port ([int]$v.port) -Credential $cred -AcceptTlsCertificate:([bool](Get-MigVal $v 'acceptTlsCertificate' $false))
    Write-MigLog -Level OK "Connected to Veeam $($v.server) (PowerShell $($PSVersionTable.PSVersion))"
}

function Test-MigVeeamTransient {
    <# True for errors of the link to the VBR server (gRPC / HTTP2 keep-alive, reset, timeout, session lost), which a
       reconnect fixes - not for errors of the operation itself. #>
    param([string] $Message)
    return ($Message -match 'gRPC|HTTP/2|KeepAlive|HttpProtocolError|StatusCode="(Unavailable|Internal|DeadlineExceeded|Unknown)"|connection (was )?(forcibly )?(reset|closed|aborted)|actively refused|No connection could be made|The operation has timed out|timed out|not connected to (a|the) (Veeam|backup) server|Connect-VBRServer|session (has )?expired')
}

function Invoke-MigVeeamCall {
    <#
    .SYNOPSIS Runs a Veeam call; when the link to the VBR server drops (gRPC / HTTP2 keep-alive, reset, timeout), waits,
              reconnects and tries again. Errors of the operation itself are thrown at once.
    .PARAMETER Attempts  Tries in all (default 6, about 3 minutes of reconnecting with the default wait).
    #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [scriptblock] $Script, [string] $What = 'Veeam call', [int] $Attempts = 6, [int] $WaitSeconds = 30)
    for ($i = 1; ; $i++) {
        try { return (& $Script) }
        catch {
            $m = $_.Exception.Message
            if ($i -ge $Attempts -or -not (Test-MigVeeamTransient $m)) { throw }
            $short = ($m -replace '\s+', ' '); if ($short.Length -gt 160) { $short = $short.Substring(0, 160) + '...' }
            Write-MigLog -Level WARN "${What}: lost contact with Veeam ($short) - reconnecting in $WaitSeconds s (attempt $i of $($Attempts - 1))."
            Start-Sleep -Seconds $WaitSeconds
            Disconnect-MigVeeam
            try { Connect-MigVeeam -Job $Job } catch { Write-MigLog -Level WARN "Reconnect to Veeam failed: $($_.Exception.Message)" }
        }
    }
}

function Disconnect-MigVeeam { try { if (Get-Command Disconnect-VBRServer -ErrorAction SilentlyContinue) { Disconnect-VBRServer -ErrorAction SilentlyContinue } } catch { } }

function Get-MigVeeamJob {
    <# The VMware backup job of that exact name ($null when absent). #>
    param([Parameter(Mandatory)] [string] $Name)
    return (@(Get-VBRJob -ErrorAction Stop | Where-Object { "$($_.JobType)" -eq 'Backup' -and [string]$_.Name -eq $Name }) | Select-Object -First 1)
}

function Get-MigRestorePointUtc {
    param($Rp)
    if ($Rp.PSObject.Properties['CreationTimeUTC'] -and $Rp.CreationTimeUTC) {
        $u = [datetime]$Rp.CreationTimeUTC   # already UTC: never shift it by the portal server's offset
        return $(if ($u.Kind -eq [DateTimeKind]::Unspecified) { [datetime]::SpecifyKind($u, [DateTimeKind]::Utc) } else { $u.ToUniversalTime() })
    }
    return ([datetime]$Rp.CreationTime).ToUniversalTime()
}

function Get-MigJobBackup {
    <# The backup of a job, found by the job id (a renamed job or backup still matches), with the name as fallback. #>
    param([Parameter(Mandatory)] $VbrJob)
    $all = @(Get-VBRBackup -ErrorAction SilentlyContinue)
    $b = @($all | Where-Object { $_.PSObject.Properties['JobId'] -and "$($_.JobId)" -eq "$($VbrJob.Id)" }) | Select-Object -First 1
    if (-not $b) { $b = @($all | Where-Object { [string]$_.Name -eq [string]$VbrJob.Name }) | Select-Object -First 1 }
    return $b
}

function Get-MigLatestRestorePoints {
    <# Newest restore point per VM of a job's backup. #>
    param([Parameter(Mandatory)] $VbrJob)
    $backup = Get-MigJobBackup -VbrJob $VbrJob
    if (-not $backup) { return @() }
    return @(@(Get-VBRRestorePoint -Backup $backup -ErrorAction SilentlyContinue) | Group-Object Name |
        ForEach-Object { $_.Group | Sort-Object { Get-MigRestorePointUtc $_ } -Descending | Select-Object -First 1 })
}

function ConvertTo-MigBytes {
    <# A Veeam size (object with InBytes, or a number) as [int64] bytes; $null when unknown. #>
    param($Value)
    if ($null -eq $Value) { return $null }
    $b = Get-MigVal $Value 'InBytes' $null
    if ($null -ne $b) { return [int64]$b }
    try { return [int64]$Value } catch { return $null }
}

function Get-MigVeeamRepoSpace {
    <# Free / total bytes of a repository: cached container values (the console figures), then plain properties. #>
    param($Repo)
    $free = $null; $total = $null
    try { $c = $Repo.GetContainer(); if ($c) { $free = ConvertTo-MigBytes (Get-MigVal $c 'CachedFreeSpace' $null); $total = ConvertTo-MigBytes (Get-MigVal $c 'CachedTotalSpace' $null) } } catch { }
    if ($null -eq $free) { foreach ($n in 'FreeSpace', 'CachedFreeSpace') { $v = Get-MigVal $Repo $n $null; if ($null -ne $v) { $free = ConvertTo-MigBytes $v; break } } }
    if ($null -eq $total) { foreach ($n in 'TotalSpace', 'Capacity', 'CachedTotalSpace') { $v = Get-MigVal $Repo $n $null; if ($null -ne $v) { $total = ConvertTo-MigBytes $v; break } } }
    return @{ free = $free; total = $total }
}

function Get-MigVeeamDiscovery {
    <#
    .SYNOPSIS Reads, from the connected VBR server, what the migration settings need: version, license, repositories
              (standard and scale-out, with free space), VMware proxies, managed vCenters / ESXi hosts and backup jobs.
    .DESCRIPTION Read-only. Every section is best-effort: a cmdlet that fails becomes a warning, the rest is still
              returned. The result holds no secret (no password, no license holder) and is safe to show in the UI.
    .PARAMETER MaxJobs  Jobs read in detail (VM count, vCenters); the total is always reported.
    #>
    param([int] $MaxJobs = 300)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $try = { param([string] $What, [scriptblock] $Block) try { & $Block } catch { $warnings.Add("${What}: $($_.Exception.Message)"); $null } }
    $isIp = { param([string] $n) [bool]($n -match '^\d{1,3}(\.\d{1,3}){3}$') }

    $session = & $try 'Session' { Get-VBRServerSession -ErrorAction Stop }
    $ver = & $try 'Version' {
        $build = ''
        if (Get-Command Get-VBRBackupServerInfo -ErrorAction SilentlyContinue) { $i = Get-VBRBackupServerInfo -ErrorAction Stop; $build = [string](Get-MigVal $i 'Build' '') }
        if (-not $build) { $t = 'Veeam.Backup.Core.CBackupJob' -as [type]; if ($t) { $build = [string]$t.Assembly.GetName().Version } }
        $v = $null
        if ($build -and [version]::TryParse($build, [ref]$v)) { [ordered]@{ version = "$($v.Major).$($v.Minor)"; build = $build } } else { [ordered]@{ version = $build; build = $build } }
    }

    $license = & $try 'License' {
        $l = @(Get-VBRInstalledLicense -ErrorAction Stop) | Select-Object -First 1
        if ($l) {
            $sum = Get-MigVal $l 'InstanceLicenseSummary' $null
            $exp = Get-MigVal $l 'ExpirationDate' $null
            [ordered]@{
                edition = [string](Get-MigVal $l 'Edition' ''); type = [string](Get-MigVal $l 'Type' ''); status = [string](Get-MigVal $l 'Status' '')
                expiresAt = $(if ($exp) { ([datetime]$exp).ToString('yyyy-MM-dd') } else { '' })
                instancesLicensed = Get-MigVal $sum 'LicensedInstancesNumber' $null; instancesUsed = Get-MigVal $sum 'UsedInstancesNumber' $null
            }
        }
    }

    # Repositories: a scale-out repository is listed with the sum of its extents; its extents cannot be a job target.
    $repos = [System.Collections.Generic.List[object]]::new()
    $extentOf = @{}
    foreach ($s in @(& $try 'Scale-out repositories' { @(Get-VBRBackupRepository -ScaleOut -ErrorAction Stop) }) | Where-Object { $_ }) {
        $ext = @(@(Get-MigVal $s 'Extent' @()) | Where-Object { $_ })
        $free = $null; $total = $null; $names = @()
        foreach ($e in $ext) {
            $r = Get-MigVal $e 'Repository' $e
            $n = [string](Get-MigVal $r 'Name' (Get-MigVal $e 'Name' ''))
            if ($n) { $extentOf[$n] = [string]$s.Name; $names += $n }
            $sp = Get-MigVeeamRepoSpace -Repo $r
            if ($null -ne $sp.free) { $free = [int64]$free + $sp.free }
            if ($null -ne $sp.total) { $total = [int64]$total + $sp.total }
        }
        $repos.Add([ordered]@{ name = [string]$s.Name; type = 'ScaleOut'; scaleOut = $true; extents = $names; extentOf = ''; host = ''; path = ''; freeBytes = $free; totalBytes = $total; available = $true })
    }
    foreach ($r in @(& $try 'Repositories' { @(Get-VBRBackupRepository -ErrorAction Stop) }) | Where-Object { $_ }) {
        $n = [string]$r.Name
        if ($repos | Where-Object { $_.name -eq $n -and $_.scaleOut }) { continue }
        $sp = Get-MigVeeamRepoSpace -Repo $r
        $h = Get-MigVal $r 'Host' $null
        $repos.Add([ordered]@{
            name = $n; type = [string](Get-MigVal $r 'Type' ''); scaleOut = $false; extents = @(); extentOf = $(if ($extentOf.ContainsKey($n)) { $extentOf[$n] } else { '' })
            host = [string](Get-MigVal $h 'Name' ''); path = [string](Get-MigVal $r 'Path' ''); freeBytes = $sp.free; totalBytes = $sp.total
            available = -not [bool](Get-MigVal $r 'IsUnavailable' $false)
        })
    }

    $proxies = @(foreach ($p in @(& $try 'VMware proxies' { @(Get-VBRViProxy -ErrorAction Stop) }) | Where-Object { $_ }) {
        $o = Get-MigVal $p 'Options' $null
        [ordered]@{
            name = [string]$p.Name; host = [string](Get-MigVal (Get-MigVal $p 'Host' $null) 'Name' '')
            enabled = -not [bool](Get-MigVal $p 'IsDisabled' $false)
            maxTasks = [int](Get-MigVal $o 'MaxTasksCount' (Get-MigVal $p 'MaxTasksCount' 0))
            transportMode = [string](Get-MigVal $o 'TransportMode' (Get-MigVal $p 'TransportMode' ''))
        }
    })

    # Managed servers: vCenters with their ESXi hosts (ParentId), stand-alone ESXi hosts, the rest counted by type.
    $servers = @(@(& $try 'Managed servers' { @(Get-VBRServer -ErrorAction Stop) }) | Where-Object { $_ })
    $vcs = @($servers | Where-Object { "$($_.Type)" -eq 'VC' })
    $esx = @($servers | Where-Object { "$($_.Type)" -eq 'ESXi' })
    $hostView = { param($h) [ordered]@{ name = [string]$h.Name; knownByIp = (& $isIp ([string]$h.Name)) } }
    $vcenters = @(foreach ($vc in $vcs) {
        $hs = @($esx | Where-Object { "$(Get-MigVal $_ 'ParentId' '')" -and "$(Get-MigVal $_ 'ParentId' '')" -eq "$(Get-MigVal $vc 'Id' '')" } | ForEach-Object { & $hostView $_ })
        [ordered]@{ name = [string]$vc.Name; knownByIp = (& $isIp ([string]$vc.Name)); esxiHosts = $hs; esxiByIp = @($hs | Where-Object { $_.knownByIp }).Count }
    })
    $vcIds = @($vcs | ForEach-Object { "$(Get-MigVal $_ 'Id' '')" } | Where-Object { $_ })
    $standalone = @($esx | Where-Object { $vcIds -notcontains "$(Get-MigVal $_ 'ParentId' '')" } | ForEach-Object { & $hostView $_ })
    $other = [ordered]@{}
    foreach ($g in @($servers | Where-Object { "$($_.Type)" -notin 'VC', 'ESXi' } | Group-Object { "$($_.Type)" })) { $other[$g.Name] = $g.Count }

    # Jobs: VM count, vCenters (first element of the object location) and last result.
    $allJobs = @(@(& $try 'Jobs' { @(Get-VBRJob -ErrorAction Stop -WarningAction SilentlyContinue) }) | Where-Object { $_ })
    $jobs = @(foreach ($j in @($allJobs | Select-Object -First $MaxJobs)) {
        $objs = @(@(try { @($j.GetObjectsInJob()) } catch { try { @(Get-VBRJobObject -Job $j -ErrorAction Stop) } catch { @() } }) | Where-Object { $_ })
        $inc = @($objs | Where-Object { -not (Get-MigVal $_ 'Type' $null) -or "$($_.Type)" -eq 'Include' })
        $where = @($inc | ForEach-Object { ([string](Get-MigVal $_ 'Location' '') -split '\\')[0] } | Where-Object { $_ } | Sort-Object -Unique)
        $last = try { [string]$j.GetLastResult() } catch { [string](Get-MigVal $j 'LastResult' '') }
        $repo = try { [string]$j.GetTargetRepository().Name } catch { '' }
        $lr = Get-MigVal $j 'LatestRunLocal' $null
        [ordered]@{
            name = [string]$j.Name; type = [string](Get-MigVal $j 'JobType' ''); enabled = [bool](Get-MigVal $j 'IsScheduleEnabled' $true)
            vms = $inc.Count; vcenters = $where; lastResult = $last; lastRun = $(if ($lr) { try { ([datetime]$lr).ToUniversalTime().ToString('o') } catch { '' } } else { '' })
            repository = $repo
        }
    })

    return [ordered]@{
        ok = $true; supported = $true; discoveredAt = (Get-Date).ToUniversalTime().ToString('o')
        server = [string](Get-MigVal $session 'Server' ''); port = [int](Get-MigVal $session 'Port' 0); user = [string](Get-MigVal $session 'User' '')
        version = [string](Get-MigVal $ver 'version' ''); build = [string](Get-MigVal $ver 'build' '')
        license = $license
        repositories = @($repos); proxies = $proxies
        vcenters = $vcenters; esxiHosts = $standalone; otherServers = $other
        jobs = $jobs; jobCount = $allJobs.Count; jobsTruncated = ($allJobs.Count -gt $MaxJobs)
        warnings = $warnings.ToArray()
        error = $null
    }
}

function Get-MigVeeamStatus {
    <#
    .SYNOPSIS What the Veeam page shows: Get-MigVeeamDiscovery (jobs, repositories, proxies, license) plus the backup
              sessions of the last days, newest first. Read-only; no secret in the result.
    #>
    param([int] $Days = 7, [int] $MaxSessions = 500)
    $d = Get-MigVeeamDiscovery
    $warnings = [System.Collections.Generic.List[string]]::new([string[]]@($d.warnings))
    $utc = { param($v) if ($v -and ([datetime]$v).Year -gt 1970) { ([datetime]$v).ToUniversalTime().ToString('o') } else { $null } }   # a session that has not ended says 1900
    $from = (Get-Date).AddDays(-$Days)
    $sessions = @()
    try {
        $sessions = @(@(Get-VBRBackupSession -ErrorAction Stop) | Where-Object { $_ -and [datetime]$_.CreationTime -ge $from } | Sort-Object { [datetime]$_.CreationTime } -Descending |
            Select-Object -First $MaxSessions | ForEach-Object {
                $name = [string](Get-MigVal $_ 'JobName' (Get-MigVal $_ 'Name' ''))
                [ordered]@{ job = $name; type = [string](Get-MigVal $_ 'JobType' ''); result = [string](Get-MigVal $_ 'Result' ''); state = [string](Get-MigVal $_ 'State' ''); start = (& $utc $_.CreationTime); end = (& $utc (Get-MigVal $_ 'EndTime' $null)) }
            })
    }
    catch { $warnings.Add("Sessions: $($_.Exception.Message)") }
    return [ordered]@{
        supported = $true; error = $null; collectedAt = (Get-Date).ToUniversalTime().ToString('o'); server = $d.server; version = $d.version; build = $d.build; license = $d.license
        jobs = @($d.jobs); jobCount = $d.jobCount; repositories = @($d.repositories); proxies = @($d.proxies); sessions = $sessions; warnings = $warnings.ToArray()
    }
}

function Get-MigJobMembers {
    <#
    .SYNOPSIS What a job protects: VM names (short, lower-case) and container objects (folder / cluster / tag).
    .NOTES    Exclusions are skipped. With containers (or no objects), the VMs of the newest restore points are added.
    #>
    param([Parameter(Mandatory)] $VbrJob)
    $vms = [System.Collections.Generic.List[string]]::new(); $containers = [System.Collections.Generic.List[string]]::new()
    foreach ($o in @(Get-VBRJobObject -Job $VbrJob -ErrorAction SilentlyContinue)) {
        if ("$($o.Type)" -match 'Exclude') { continue }
        $kind = ''
        try { $kind = "$($o.Object.Type)" } catch { $kind = '' }
        if ($kind -and $kind -notmatch '^(VM|VirtualMachine)$') { $containers.Add("$($o.Name) [$kind]") } else { $vms.Add((Get-MigShortName $o.Name)) }
    }
    if ($containers.Count -or -not $vms.Count) { foreach ($rp in Get-MigLatestRestorePoints -VbrJob $VbrJob) { $vms.Add((Get-MigShortName $rp.Name)) } }
    return [pscustomobject]@{ Vms = @($vms | Select-Object -Unique); Containers = @($containers) }
}

#endregion

#region Guest operations -------------------------------------------------------------------------------------

function Get-MigTemplate {
    param([Parameter(Mandatory)] [string] $Name)
    $p = Join-Path $script:TemplateDir $Name
    if (-not (Test-Path -LiteralPath $p)) { throw "Guest script template '$Name' is missing." }
    return [System.IO.File]::ReadAllText($p)
}

function New-MigWindowsScript {
    <# A Windows guest script with its payload (base64 JSON: no quoting / injection problem, secrets included). #>
    param([Parameter(Mandatory)] [string] $Template, [System.Collections.IDictionary] $Payload = @{})
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Depth 8 -Compress)))
    # Only the placeholder of the decoding statement is replaced (a comment may mention the placeholder).
    return (Get-MigTemplate -Name $Template).Replace("FromBase64String('__PAYLOAD_B64__')", "FromBase64String('$b64')")
}

function New-MigLinuxScript {
    <# A bash guest script; $Vars become single-quoted shell assignments (values are validated by the caller). #>
    param([Parameter(Mandatory)] [string] $Template, [System.Collections.IDictionary] $Vars = @{})
    $lines = foreach ($k in $Vars.Keys) {
        if ($k -notmatch '^[A-Z][A-Z0-9_]*$') { throw "Invalid shell variable name '$k'." }
        "$k=$(ConvertTo-PortalBashLiteral ([string]$Vars[$k]))"
    }
    # The placeholder is the line that holds only __VARS__ (comments may mention it). Literal replacement: values may hold '$'.
    $assign = @($lines) -join "`n"
    $rx = [regex]::new('(?m)^__VARS__[ \t]*$')
    $text = (Get-MigTemplate -Name $Template) -replace "`r`n", "`n"
    if ($rx.Matches($text).Count -ne 1) { throw "Guest script template '$Template' must contain exactly one __VARS__ line." }
    return $rx.Replace($text, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $assign }, 1)
}

function ConvertFrom-MigLinuxOutput {
    <# "##L##key=value" lines -> key -> string[] (a key may repeat). #>
    param([AllowEmptyString()] [AllowNull()] [string] $Text)
    $map = @{}
    foreach ($line in @("$Text" -split "\r?\n")) {
        if ($line -notlike '##L##*') { continue }
        $kv = $line.Substring(5); $i = $kv.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $kv.Substring(0, $i); $v = $kv.Substring($i + 1)
        if (-not $map.ContainsKey($k)) { $map[$k] = [System.Collections.Generic.List[string]]::new() }
        $map[$k].Add($v)
    }
    return $map
}

function Get-MigLinuxValue { param($Map, [string] $Key, [string] $Default = '') if ($Map.ContainsKey($Key) -and $Map[$Key].Count) { return [string]$Map[$Key][0] } return $Default }

function Invoke-MigGuest {
    <#
    .SYNOPSIS Runs a guest script through VMware Tools, trying the credentials in order (next one on a login error).
    .OUTPUTS  @{ Ok; Output; Data (Windows JSON / Linux map); Error; Credential (the one that worked) }
    #>
    param(
        [Parameter(Mandatory)] $Vm,
        [Parameter(Mandatory)] $Server,
        [Parameter(Mandatory)] [ValidateSet('windows', 'linux')] [string] $Family,
        [AllowNull()] [AllowEmptyCollection()] [pscredential[]] $Credentials = @(),
        [Parameter(Mandatory)] [string] $Script,
        [Parameter(Mandatory)] [string] $Description,
        [switch] $Sensitive,
        [string[]] $Secrets = @(),
        [int] $TimeoutSeconds = 900
    )
    $type = if ($Family -eq 'windows') { 'PowerShell' } else { 'Bash' }
    $last = 'no guest credential is available'
    foreach ($cred in @($Credentials | Where-Object { $_ })) {
        try {
            $out = Invoke-PortalGuestScript -VM $Vm -Server $Server -Credential $cred -ScriptText $Script -Type $type -TimeoutSeconds $TimeoutSeconds -Description $Description -Sensitive:$Sensitive -Secrets $Secrets
            $data = if ($Family -eq 'windows') { Get-PortalGuestData -Output $out } else { ConvertFrom-MigLinuxOutput -Text $out }
            if ($Family -eq 'linux' -and (Get-MigLinuxValue $data 'done') -ne 'yes') {
                return [pscustomobject]@{ Ok = $false; Output = $out; Data = $data; Error = 'no complete answer from the guest (the account must be root or have passwordless sudo)'; Credential = $cred }
            }
            if ($Family -eq 'windows' -and -not $data.Count) {
                return [pscustomobject]@{ Ok = $false; Output = $out; Data = $data; Error = 'unexpected output from the guest: ' + (("$out" -replace '\s+', ' ').Trim() | ForEach-Object { if ($_.Length -gt 200) { $_.Substring(0, 200) } else { $_ } }); Credential = $cred }
            }
            return [pscustomobject]@{ Ok = $true; Output = $out; Data = $data; Error = ''; Credential = $cred }
        }
        catch {
            $last = $_.Exception.Message
            if ($last -match $script:LoginError -and @($Credentials).Count -gt 1) { Write-MigLog -Level WARN "$($Vm.Name): guest login as '$($cred.UserName)' failed - trying the next credential."; continue }
            break
        }
    }
    return [pscustomobject]@{ Ok = $false; Output = ''; Data = @{}; Error = $last; Credential = $null }
}

function ConvertTo-MigLinuxInfo {
    <# Parsed inventory of a Linux guest (linux-inventory.sh). #>
    param([Parameter(Mandatory)] $Map)
    $ifs = foreach ($l in @($(if ($Map.ContainsKey('if')) { $Map['if'] } else { @() }))) {
        $f = "$l" -split '\|', 7
        if ($f.Count -lt 6) { continue }
        $addrs = @($f[2] -split ',' | Where-Object { $_ })
        [ordered]@{ name = $f[0]; mac = $f[1].ToLowerInvariant(); addresses = $addrs; dynamic = ($f[3] -eq 'yes'); gateway = $f[4]
                    dns = @($f[5] -split ',' | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notlike '127.*' }); connection = $(if ($f.Count -ge 7) { $f[6] } else { '' }) }
    }
    $g = { param($k, $d = '') Get-MigLinuxValue $Map $k $d }
    return [ordered]@{
        os = & $g 'os'; osId = & $g 'os_id'; kernel = & $g 'kernel'; hostname = & $g 'hostname'; fqdn = & $g 'fqdn'
        machineId = & $g 'machine_id'; netMgr = & $g 'net_mgr' 'unknown'; interfaces = @($ifs); cloudInit = & $g 'cloud_init'
        adJoin = & $g 'ad_join' 'none'; sssd = & $g 'sssd'; netMounts = & $g 'net_mounts'; fstabNet = & $g 'fstab_net'; fstabUnmounted = & $g 'fstab_unmounted'
        iscsiSessions = [int](& $g 'iscsi_sessions' '0'); disksFull = & $g 'disks_full'; timeSync = & $g 'time_sync'; failedUnits = & $g 'failed_units'
        vmTools = & $g 'vmtools'; sshd = & $g 'sshd'; rebootRequired = & $g 'reboot_required'
        listenTcp = @((& $g 'listen_tcp') -split ',' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
    }
}

#endregion

#region IPv4 and DNS ----------------------------------------------------------------------------------------

function Test-MigIPv4 {
    param([string] $Text)
    if ("$Text" -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $false }
    foreach ($o in $Text.Split('.')) { if ([int]$o -gt 255) { return $false } }
    return $true
}

function ConvertTo-MigUInt32 { param([string] $Ip) $o = $Ip.Split('.'); return ([int64]$o[0] * 16777216) + ([int64]$o[1] * 65536) + ([int64]$o[2] * 256) + [int64]$o[3] }

function ConvertTo-MigPrefix {
    <# "24", "/24" or "255.255.255.0" -> 24; -1 when not valid. #>
    param([string] $Text)
    $t = "$Text".Trim().TrimStart('/')
    if ($t -match '^\d{1,2}$') { $p = [int]$t; if ($p -ge 1 -and $p -le 32) { return $p }; return -1 }
    if (Test-MigIPv4 $t) {
        $bits = (($t.Split('.') | ForEach-Object { [Convert]::ToString([int]$_, 2).PadLeft(8, '0') }) -join '')
        if ($bits -notmatch '^1+0*$') { return -1 }
        $z = $bits.IndexOf('0'); if ($z -lt 0) { return 32 }; return $z
    }
    return -1
}

function ConvertTo-MigMask {
    param([int] $Prefix)
    $m = ([int64]4294967295 -shl (32 - $Prefix)) -band [int64]4294967295
    return ('{0}.{1}.{2}.{3}' -f (($m -shr 24) -band 255), (($m -shr 16) -band 255), (($m -shr 8) -band 255), ($m -band 255))
}

function Test-MigSameSubnet {
    param([string] $IpA, [string] $IpB, [int] $Prefix)
    $mask = ([int64]4294967295 -shl (32 - $Prefix)) -band [int64]4294967295
    return ((ConvertTo-MigUInt32 $IpA) -band $mask) -eq ((ConvertTo-MigUInt32 $IpB) -band $mask)
}

function Test-MigHostAddress {
    <# '' when the IP can be given to a host with this prefix, else the reason (network / broadcast / reserved). #>
    param([string] $Ip, [int] $Prefix)
    if (-not (Test-MigIPv4 $Ip)) { return 'not a valid IPv4 address' }
    $first = [int]$Ip.Split('.')[0]
    if ($first -eq 0 -or $first -eq 127 -or $first -ge 224) { return 'a reserved / loopback / multicast address' }
    if ($Ip -like '169.254.*') { return 'a link-local address' }
    if ($Prefix -le 30) {
        $mask = ([int64]4294967295 -shl (32 - $Prefix)) -band [int64]4294967295
        $n = ConvertTo-MigUInt32 $Ip
        if (($n -band $mask) -eq $n) { return "the network address of /$Prefix" }
        if (($n -bor (-bnot $mask -band [int64]4294967295)) -eq $n) { return "the broadcast address of /$Prefix" }
    }
    return ''
}

function Resolve-MigDns {
    <#
    .SYNOPSIS A-records of a name, asked to the configured DNS servers directly (no resolver cache).
    .OUTPUTS  @{ Addresses = string[]; Error = '' }
    #>
    param([Parameter(Mandatory)] [string] $Name, [string[]] $Servers = @())
    try {
        if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
            $p = @{ Name = $Name; Type = 'A'; DnsOnly = $true; NoHostsFile = $true; ErrorAction = 'Stop' }
            if (@($Servers).Count) { $p.Server = @($Servers) }
            return [pscustomobject]@{ Addresses = @(Resolve-DnsName @p | Where-Object { "$($_.Type)" -eq 'A' } | ForEach-Object { [string]$_.IPAddress }); Error = '' }
        }
        $dig = Get-Command dig -ErrorAction SilentlyContinue
        if ($dig) {
            $srv = @($Servers | Select-Object -First 1)
            $digArgs = @('+short', '+time=3', '+tries=2', 'A', $Name) + @($(if ($srv) { "@$srv" }))
            $out = @(& $dig.Source @digArgs 2>$null | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' })
            if (-not $out.Count) { return [pscustomobject]@{ Addresses = @(); Error = 'no A record' } }
            return [pscustomobject]@{ Addresses = $out; Error = '' }
        }
        $a = @([System.Net.Dns]::GetHostAddresses($Name) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString })
        return [pscustomobject]@{ Addresses = $a; Error = $(if ($a.Count) { '' } else { 'no A record' }) }
    }
    catch { return [pscustomobject]@{ Addresses = @(); Error = $_.Exception.Message } }
}

function Get-MigFqdn {
    <# FQDN of a VM: the dotted host name VMware Tools reports, else name + the configured DNS suffix. #>
    param([Parameter(Mandatory)] $Vm, [string] $Name, $Settings)
    $h = ''
    try { $h = ([string]$Vm.Guest.HostName).Trim() } catch { $h = '' }
    if ($h -like '*.*') { return $h }
    $short = if ($h) { $h } elseif ($Name) { $Name } else { [string]$Vm.Name }
    if ($Settings -and $Settings.dnsSuffix) { return "$short.$($Settings.dnsSuffix)" }
    return $short
}

#endregion

#region Verdicts and reports ---------------------------------------------------------------------------------

function New-MigCheck {
    <# Per-VM findings collector: Fail / Warn / Info lists; Status = FAIL > WARN > OK. #>
    param([Parameter(Mandatory)] [string] $Name)
    return [pscustomobject]@{ Name = $Name; Fail = [System.Collections.Generic.List[string]]::new(); Warn = [System.Collections.Generic.List[string]]::new(); Info = [System.Collections.Generic.List[string]]::new() }
}

function Get-MigStatus { param($Check) if ($Check.Fail.Count) { 'FAIL' } elseif ($Check.Warn.Count) { 'WARN' } else { 'OK' } }

function Get-MigOverall {
    <# FAIL if any FAIL, WARN if any WARN, else OK. #>
    param([string[]] $Statuses)
    if ($Statuses -contains 'FAIL') { return 'FAIL' }
    if ($Statuses -contains 'WARN') { return 'WARN' }
    return 'OK'
}

function Write-MigReport {
    <# HTML + CSV report of a step (in the request's report folder). Returns the file list. #>
    param([Parameter(Mandatory)] $Job, [Parameter(Mandatory)] [string] $Title, [Parameter(Mandatory)] [object[]] $Sections, [System.Collections.IDictionary] $Summary, [Parameter(Mandatory)] [string] $FileName)
    $sub = "Wave $($Job.Wave.id) '$($Job.Wave.name)' -> $($Job.Wave.target.site)$(if ($Job.DryRun) { ' - VALIDATION ONLY (nothing changed)' })"
    return (New-PortalReport -Title $Title -Subtitle $sub -Context $Job.Context -Sections $Sections -Summary $Summary -FileName $FileName)
}

#endregion

Export-ModuleMember -Function Write-MigLog, Test-MigVeeamTransient, Invoke-MigVeeamCall, Get-MigVal, Initialize-MigJob, Save-MigFacts, Get-MigFacts, Get-MigVmFacts, Get-MigCredential, Get-MigLocalAdminName, Get-MigWindowsBase,
    Connect-MigSites, Disconnect-MigSites, Get-MigShortName, Find-MigVm, Get-MigVmVCenter, Get-MigGuestFamily, Get-MigToolsStatus, Get-MigVmNetwork, Get-MigVmIPv4,
    Wait-MigPowerOff, Get-MigPortGroups, Set-MigNicPortGroup, Move-MigVmToFolder,
    Import-MigVeeam, Connect-MigVbr, Connect-MigVeeam, Disconnect-MigVeeam, Get-MigVeeamJob, Get-MigRestorePointUtc, Get-MigJobBackup, Get-MigLatestRestorePoints, Get-MigJobMembers,
    ConvertTo-MigBytes, Get-MigVeeamRepoSpace, Get-MigVeeamDiscovery, Get-MigVeeamStatus,
    Get-MigTemplate, New-MigWindowsScript, New-MigLinuxScript, ConvertFrom-MigLinuxOutput, Get-MigLinuxValue, Invoke-MigGuest, ConvertTo-MigLinuxInfo,
    Test-MigIPv4, ConvertTo-MigUInt32, ConvertTo-MigPrefix, ConvertTo-MigMask, Test-MigSameSubnet, Test-MigHostAddress, Resolve-MigDns, Get-MigFqdn,
    New-MigCheck, Get-MigStatus, Get-MigOverall, Write-MigReport
