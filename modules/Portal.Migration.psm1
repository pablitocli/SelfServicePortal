#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Migration - migration waves: VM list, ordered steps, gating between steps, and the facts each step leaves
    for the next one.
.DESCRIPTION
    A wave is a group of VMs that moves from the source sites (operations.migration.sourceSites) to one target site
    with Veeam Backup & Replication (backup job, final incremental, restore) and VMware Tools guest operations.
    The wave is a JSON document in data/migration/waves/<WAVE-id>.json.

    Every step except "define" is a catalog item (catalog/items/migration-*.json, property "migration.step") whose
    handler runs through the normal job runner: approvals, vault credentials, job log, reports and audit are the same
    as for any other request. Migration items are hidden from the marketplace; they are run from the wave page, which
    calls New-PortalMigrationStepRequest. That function enforces the order of the steps (gating), injects the wave id,
    the target site and the run mode (Run / Validate = dry run), and links the request to the wave.

    Handlers read the wave and the facts of earlier steps with Get-PortalMigrationWave and record their own facts with
    Set-PortalMigrationFacts (locked write, safe from the runner process). A step is DONE when its latest real run
    (not a dry run) Succeeded with a verdict other than FAIL and, for the steps before the cut-over, was made against
    the current VM list (definition version).
#>

Set-StrictMode -Version Latest

$script:WaveIdPattern = '^WAVE-\d{8}-[A-F0-9]{4}$'
$script:VmNamePattern = '^[A-Za-z0-9][A-Za-z0-9_.-]{0,79}$'
$script:ActiveRequest = @('PendingApproval', 'Queued', 'Dispatched', 'Running')

# Ordered step definitions. requires = steps that must be DONE; optional steps never block the next ones unless their
# latest run failed or is still running. defBound = the step describes the VM list, so it must be re-run when the list
# changes, and it is locked once the cut-over has started.
$script:Steps = @(
    [ordered]@{ id = 'define';             order = 1;  phase = 'Plan';       title = 'Define the wave';               item = $null;                           requires = @();                         optional = $false; defBound = $false; summary = 'Name, VM list and target site. Editable until the cut-over starts.' }
    [ordered]@{ id = 'preflight';          order = 2;  phase = 'Plan';       title = 'Pre-flight inventory';          item = 'migration-preflight';           requires = @('define');                 optional = $false; defBound = $true;  summary = 'Finds every VM in the source sites, checks disks, snapshots, VMware Tools and name clashes, and records the network of each VM (DHCP / static) through VMware Tools.' }
    [ordered]@{ id = 'backup-job';         order = 3;  phase = 'Plan';       title = 'Veeam backup job';              item = 'migration-backup-job';          requires = @('preflight');              optional = $false; defBound = $true;  summary = 'Creates the backup job of the wave (or adopts an existing one) a few days before the cut-over.' }
    [ordered]@{ id = 'local-admin';        order = 4;  phase = 'Prepare';    title = 'Break-glass local admin';       item = 'migration-local-admin';         requires = @('preflight');              optional = $false; defBound = $true;  summary = 'Creates the local administrator (Windows) or sudo user (Linux) used after the move, and proves it works.' }
    [ordered]@{ id = 'network-mode';       order = 5;  phase = 'Prepare';    title = 'Network mode (optional)';       item = 'migration-network-mode';        requires = @('local-admin');            optional = $true;  defBound = $true;  summary = 'Windows: freeze DHCP addresses as static now, or arm a one-time switch to DHCP at the first boot after the move.' }
    [ordered]@{ id = 'readiness';          order = 6;  phase = 'Prepare';    title = 'Cut-over readiness (go / no-go)'; item = 'migration-readiness';         requires = @('backup-job', 'local-admin'); optional = $false; defBound = $true;  summary = 'Checks the backup job, proxy, repository space and the VMs right before the cut-over. Must be recent to start the final sync.' }
    [ordered]@{ id = 'final-sync';         order = 7;  phase = 'Cut-over';   title = 'Final sync';                    item = 'migration-final-sync';          requires = @('readiness');              optional = $false; defBound = $false; summary = 'Shuts the source VMs down, runs the last incremental and proves every restore point was taken after the shutdown.' }
    [ordered]@{ id = 'restore';            order = 8;  phase = 'Cut-over';   title = 'Restore to the target site';    item = 'migration-restore';             requires = @('final-sync');             optional = $false; defBound = $false; summary = 'Restores the VMs to the target cluster / datastore cluster / port groups, verifies every NIC, renames the sources and disables the job.' }
    [ordered]@{ id = 'reip';               order = 9;  phase = 'Cut-over';   title = 'Re-IP static VMs (optional)';   item = 'migration-reip';                requires = @('restore');                optional = $true;  defBound = $false; summary = 'Changes IP / prefix / gateway / DNS of static adapters through VMware Tools, with automatic roll-back.' }
    [ordered]@{ id = 'validate';           order = 10; phase = 'Validation'; title = 'Post-migration validation';     item = 'migration-validate';            requires = @('restore');                optional = $false; defBound = $false; summary = 'Waits for the DNS to follow the new addresses, then checks NICs, DNS, the domain secure channel and the guest of every VM.' }
    [ordered]@{ id = 'move-folder';        order = 11; phase = 'Clean-up';   title = 'Move to VM folder (optional)';  item = 'migration-move-folder';         requires = @('validate');               optional = $true;  defBound = $false; summary = 'Files the migrated VMs in their VM folder (inventory only).' }
    [ordered]@{ id = 'remove-local-admin'; order = 12; phase = 'Clean-up';   title = 'Remove the break-glass account'; item = 'migration-remove-local-admin'; requires = @('validate');               optional = $false; defBound = $false; summary = 'Removes the account created in step 4 (only accounts this portal created) and cancels a pending DHCP boot task.' }
    [ordered]@{ id = 'fix-network';        order = 90; phase = 'Recovery';   title = 'Fix port groups';               item = 'migration-fix-network';         requires = @();                         optional = $true;  defBound = $false; recovery = $true; summary = 'Assigns valid target port groups to restored VMs whose NICs came up on no / the wrong network.' }
    [ordered]@{ id = 'rollback';           order = 91; phase = 'Recovery';   title = 'Roll back the cut-over';        item = 'migration-rollback';            requires = @();                         optional = $true;  defBound = $false; recovery = $true; summary = 'Shuts the target copies down, renames the sources back, powers them on and re-enables the backup job. Nothing is deleted.' }
)

#region Helpers ---------------------------------------------------------------------------------------------

function Get-MgVal {
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { return $p.Value }
    return $Default
}

function New-MgError {
    param([int] $Status, [string] $Message, $Fields)
    $ex = [System.Exception]::new($Message)
    $ex.Data['status'] = $Status
    if ($Fields) { $ex.Data['fields'] = $Fields }
    throw $ex
}

function Get-PortalMigrationSteps {
    <# The ordered step definitions (copies). #>
    return @($script:Steps | ForEach-Object { [ordered]@{} + $_ })
}

function Get-PortalMigrationStep {
    param([Parameter(Mandatory)] [string] $Id)
    $s = $script:Steps | Where-Object { $_.id -eq $Id } | Select-Object -First 1
    if (-not $s) { New-MgError -Status 404 -Message "Unknown migration step '$Id'." }
    return $s
}

#endregion

#region Settings --------------------------------------------------------------------------------------------

function Get-PortalMigrationDefaults {
    return [ordered]@{
        enabled              = $true
        sourceSites          = @()
        targetSites          = @()
        maxVmsPerWave        = 50
        dnsSuffix            = ''
        dnsServers           = @()
        renamePrefix         = 'MIGRATED_'
        readinessMaxAgeHours = 24
        restorePointMaxAgeHours = 24
        credentials          = [ordered]@{ guestWindows = 'migration-guest-windows'; guestLinux = 'migration-guest-linux'; localAdmin = 'migration-localadmin'; veeam = 'migration-veeam' }
        localAdmin           = [ordered]@{ description = 'Break-glass local admin (migration)'; linuxTag = 'SSP migration break-glass'; linuxSudoGroups = @('wheel', 'sudo') }
        windows              = [ordered]@{ bootTaskName = 'SSP-Migration-RevertToDhcp'; dataFolder = 'SSP-Migration'; minFreeGB = 5; minFreePercent = 10 }
        linux                = [ordered]@{ diskFullPercent = 90; backupFolder = '/var/lib/ssp-migration'; databasePorts = [ordered]@{ '1433' = 'SQL Server'; '1521' = 'Oracle'; '3306' = 'MySQL/MariaDB'; '5432' = 'PostgreSQL'; '27017' = 'MongoDB'; '6379' = 'Redis'; '9200' = 'Elasticsearch' } }
        veeam                = [ordered]@{
            server = ''; port = 9392; useCurrentUser = $false; acceptTlsCertificate = $false; targetServerName = ''; restoreReason = 'Migration wave {Wave}'
            maxConcurrentRestores = 2; pollSeconds = 15; restoreTimeoutMinutes = 720; datastoreHeadroomPercent = 5
            jobProfile = [ordered]@{
                namePattern = 'Migration {Wave} {Date}'; repository = ''; proxyName = ''; description = 'Migration backup (created by the Self-Service Portal)'
                retentionRestorePoints = 7; backupMode = 'ForwardForever'; syntheticFullDay = 'Saturday'; scheduleMode = 'Daily'; scheduleTime = '22:00'; highPriority = $false
            }
        }
    }
}

function Merge-MgDefaults {
    param($Value, $Default)
    if ($Default -isnot [System.Collections.IDictionary]) { return $(if ($null -ne $Value) { $Value } else { $Default }) }
    $out = [ordered]@{}
    foreach ($k in $Default.Keys) {
        $v = if ($Value -is [System.Collections.IDictionary] -and $Value.Contains($k)) { $Value[$k] } else { $null }
        $out[$k] = if ($Default[$k] -is [System.Collections.IDictionary] -and $k -ne 'databasePorts') { Merge-MgDefaults -Value $v -Default $Default[$k] }
                   elseif ($null -ne $v) { $v } else { $Default[$k] }
        # An 'if' expression unrolls a one-element array to a scalar (e.g. one DNS server): list settings stay arrays.
        if ($Default[$k] -is [array]) { $out[$k] = [object[]]@($out[$k] | Where-Object { $null -ne $_ -and "$_" -ne '' }) }
    }
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in $Value.Keys) { if (-not $out.Contains($k)) { $out[$k] = $Value[$k] } } }
    return $out
}

function Get-PortalMigrationSettings {
    <# operations.migration merged over the built-in defaults (a partial section is completed, never rejected). #>
    $cfg = Get-PortalConfig
    $ops = Get-MgVal $cfg 'operations' @{}
    return (Merge-MgDefaults -Value (Get-MgVal $ops 'migration' @{}) -Default (Get-PortalMigrationDefaults))
}

function Test-PortalMigrationSettings {
    <# Returns a list of error strings (empty = valid). #>
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Settings)
    $e = [System.Collections.Generic.List[string]]::new()
    $sites = @(Get-PortalSite | ForEach-Object { $_.code })
    $src = @($Settings.sourceSites); $tgt = @($Settings.targetSites)
    foreach ($s in $src + $tgt) { if ($sites -notcontains $s) { $e.Add("Site '$s' is not defined (Admin > vCenter connections).") } }
    foreach ($s in $tgt) { if ($src -contains $s) { $e.Add("Site '$s' cannot be a source and a target at the same time.") } }
    if ([int]$Settings.maxVmsPerWave -lt 1 -or [int]$Settings.maxVmsPerWave -gt 500) { $e.Add('maxVmsPerWave must be 1-500.') }
    if ($Settings.dnsSuffix -and $Settings.dnsSuffix -notmatch '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$') { $e.Add("dnsSuffix '$($Settings.dnsSuffix)' is not a DNS domain.") }
    foreach ($d in @($Settings.dnsServers)) { $ip = $null; if ("$d" -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or -not [System.Net.IPAddress]::TryParse("$d", [ref]$ip)) { $e.Add("DNS server '$d' is not an IPv4 address.") } }
    if ($Settings.renamePrefix -notmatch '^[A-Za-z0-9_-]{1,20}$') { $e.Add('renamePrefix must be 1-20 letters, digits, _ or -.') }
    foreach ($k in 'readinessMaxAgeHours', 'restorePointMaxAgeHours') { if ([int]$Settings[$k] -lt 1 -or [int]$Settings[$k] -gt 336) { $e.Add("$k must be 1-336.") } }
    foreach ($k in 'guestWindows', 'guestLinux', 'localAdmin', 'veeam') {
        $v = [string](Get-MgVal $Settings.credentials $k '')
        if ($v -and $v -notmatch '^[a-z0-9][a-z0-9._-]{1,62}$') { $e.Add("credentials.$k '$v' is not a valid vault id.") }
    }
    $w = $Settings.windows
    if ([string]$w.bootTaskName -notmatch '^[A-Za-z0-9_.-]{3,60}$') { $e.Add('windows.bootTaskName must be 3-60 letters, digits, _ . or -.') }
    if ([string]$w.dataFolder -notmatch '^[A-Za-z0-9_.-]{3,40}$') { $e.Add('windows.dataFolder must be a single folder name (3-40 characters).') }
    if ([string]$Settings.linux.backupFolder -notmatch '^/[A-Za-z0-9_./-]{2,100}$' -or [string]$Settings.linux.backupFolder -match '\.\.') { $e.Add('linux.backupFolder must be an absolute Linux path.') }
    if ([string]$Settings.localAdmin.linuxTag -notmatch '^[A-Za-z0-9 _.-]{4,60}$') { $e.Add('localAdmin.linuxTag must be 4-60 plain characters (it is stored in the account comment).') }
    $v = $Settings.veeam
    if ($v.server -and [string]$v.server -notmatch '^[A-Za-z0-9.-]{1,253}$') { $e.Add("veeam.server '$($v.server)' is not a host name or IP address.") }
    if ([int]$v.maxConcurrentRestores -lt 1 -or [int]$v.maxConcurrentRestores -gt 16) { $e.Add('veeam.maxConcurrentRestores must be 1-16.') }
    if ([int]$v.pollSeconds -lt 5 -or [int]$v.pollSeconds -gt 300) { $e.Add('veeam.pollSeconds must be 5-300.') }
    if ([int]$v.restoreTimeoutMinutes -lt 10 -or [int]$v.restoreTimeoutMinutes -gt 4320) { $e.Add('veeam.restoreTimeoutMinutes must be 10-4320.') }
    if ([int]$v.datastoreHeadroomPercent -lt 0 -or [int]$v.datastoreHeadroomPercent -gt 50) { $e.Add('veeam.datastoreHeadroomPercent must be 0-50.') }
    $p = $v.jobProfile
    if (-not [string]$p.namePattern -or [string]$p.namePattern -notmatch '^[^\\/:*?"<>|]{3,80}$') { $e.Add('veeam.jobProfile.namePattern must be 3-80 characters without \ / : * ? " < > |.') }
    if ([int]$p.retentionRestorePoints -lt 1 -or [int]$p.retentionRestorePoints -gt 999) { $e.Add('veeam.jobProfile.retentionRestorePoints must be 1-999.') }
    if (@('ForwardForever', 'ForwardSyntheticFull', 'ReverseIncremental') -notcontains [string]$p.backupMode) { $e.Add('veeam.jobProfile.backupMode must be ForwardForever, ForwardSyntheticFull or ReverseIncremental.') }
    if (@('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday') -notcontains [string]$p.syntheticFullDay) { $e.Add('veeam.jobProfile.syntheticFullDay must be a day of the week.') }
    if (@('None', 'Daily', 'Weekdays') -notcontains [string]$p.scheduleMode) { $e.Add('veeam.jobProfile.scheduleMode must be None, Daily or Weekdays.') }
    if ([string]$p.scheduleTime -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { $e.Add('veeam.jobProfile.scheduleTime must be HH:mm.') }
    return $e.ToArray()
}

function Set-PortalMigrationSettings {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Settings, [Parameter(Mandatory)] [string] $Actor)
    $merged = Merge-MgDefaults -Value $Settings -Default (Get-PortalMigrationDefaults)
    $errs = @(Test-PortalMigrationSettings -Settings $merged)
    if ($errs.Count) { New-MgError -Status 422 -Message 'The migration settings are not valid.' -Fields @{ errors = [string[]]$errs } }
    Update-PortalConfig -Mutate {
        param($c)
        if (-not $c.Contains('operations')) { $c['operations'] = [ordered]@{} }
        $c.operations['migration'] = $merged
    }
    Write-PortalAudit -Actor $Actor -Action 'migration.settings' -Target 'operations.migration' -Details @{ sourceSites = @($merged.sourceSites); targetSites = @($merged.targetSites); veeamServer = [string]$merged.veeam.server }
    return $merged
}

#endregion

#region Veeam connection and discovery ---------------------------------------------------------------------
# Admin > Migration > "Connect Veeam Backup & Replication": the administrator gives the server and an account; the
# portal stores the password in the vault, reads the VBR server out-of-process (automation/Invoke-VeeamDiscovery.ps1)
# and fills the Veeam settings from what it found. The snapshot (data/migration/veeam-discovery.json) holds no secret.

$script:DefaultRepoName = 'Default Backup Repository'

function Get-PortalMigrationVeeamDiscoveryPath { return (Join-Path (Get-PortalPath -Name Migration) 'veeam-discovery.json') }

function Get-PortalMigrationVeeamDiscovery {
    <# The last discovery snapshot ($null when Veeam was never discovered). #>
    [CmdletBinding()] param()
    return (Read-PortalJson -Path (Get-PortalMigrationVeeamDiscoveryPath))
}

function Set-PortalMigrationVeeamCredential {
    <#
    .SYNOPSIS Stores the Veeam account in the vault entry operations.migration.credentials.veeam (default migration-veeam).
    .NOTES    Scope: the migration step items (kept: items and teams already granted) + system, so that the discovery
              (a connection test, like the vCenter one) can use it. The password is never written to the config.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Username, [Parameter(Mandatory)] [string] $Password, [string] $Server, [Parameter(Mandatory)] [string] $Actor)
    if ($Username -notmatch '^[^\s<>]{1,128}$') { New-MgError -Status 422 -Message 'Invalid Veeam user name.' -Fields @{ username = 'Enter a user name without spaces (DOMAIN\user or user@domain).' } }
    $set = Get-PortalMigrationSettings
    $id = [string](Get-MgVal $set.credentials 'veeam' '')
    if (-not $id) { $id = 'migration-veeam' }
    $old = Get-PortalVaultEntry -Id $id
    $items = [System.Collections.Generic.List[string]]::new()
    foreach ($i in @(Get-MgVal (Get-MgVal $old 'scope' @{}) 'items' @()) + @($script:Steps | Where-Object { $_.item } | ForEach-Object { $_.item })) { if ($i -and -not $items.Contains([string]$i)) { $items.Add([string]$i) } }
    $scope = [ordered]@{ system = $true; teams = @(Get-MgVal (Get-MgVal $old 'scope' @{}) 'teams' @()); items = $items.ToArray() }
    Set-PortalVaultEntry -Id $id -Name 'Veeam Backup & Replication (migration)' -Type UsernamePassword -Username $Username -Secret $Password -Target ([string]$Server) `
        -Description 'Account used by the migration waves and the Veeam discovery (set by Connect Veeam in the migration settings).' -Scope $scope -Actor $Actor -New:(-not $old)
    Write-PortalAudit -Actor $Actor -Action 'migration.veeam.credential' -Target $id -Details @{ username = $Username; server = [string]$Server }
    return $id
}

$script:MgDnsCache = @{}
function Get-MgAddresses {
    <# IPv4 addresses of a host name or IP (DNS of the portal server, cached per process; '' when it does not resolve). #>
    param([string] $Name)
    $n = "$Name".Trim().ToLowerInvariant()
    if (-not $n) { return @() }
    if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { return @($n) }
    if (-not $script:MgDnsCache.ContainsKey($n)) {
        $script:MgDnsCache[$n] = @(try {
            $t = [System.Net.Dns]::GetHostAddressesAsync($n)
            if ($t.Wait(3000)) { @($t.Result | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString }) }
        } catch { })
    }
    return @($script:MgDnsCache[$n])
}

function Test-MgSameHost {
    <# Same server: same name, same short name (two names), or - when one side is an IP - the name resolves to it. #>
    param([string] $A, [string] $B)
    if (-not $A -or -not $B) { return $false }
    if ($A -ieq $B) { return $true }
    $ipA = $A -match '^\d{1,3}(\.\d{1,3}){3}$'; $ipB = $B -match '^\d{1,3}(\.\d{1,3}){3}$'
    if (-not $ipA -and -not $ipB) { return ((Get-MgShort $A) -eq (Get-MgShort $B)) }
    # One side is an IP address (e.g. the vCenter was added to Veeam by IP): resolve the name and compare.
    $a = @(Get-MgAddresses $A); $b = @(Get-MgAddresses $B)
    return [bool](@($a | Where-Object { $b -contains $_ }).Count)
}

function Get-MgShort { param([string] $Name) $n = "$Name".Trim().ToLowerInvariant(); if ($n -match '^\d{1,3}(\.\d{1,3}){3}$') { return $n } return $n.Split('.')[0] }

function Get-PortalMigrationVeeamSuggestion {
    <#
    .SYNOPSIS What the discovery suggests for each setting, with the reason (nothing is changed here).
    .OUTPUTS  @{ repository; proxyName; targetServerName; sites; warnings[] }  each setting @{ value; current; reason; changed }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Discovery, [System.Collections.IDictionary] $Settings, $Sites)
    if (-not $Settings) { $Settings = Get-PortalMigrationSettings }
    if ($null -eq $Sites) { $Sites = @(Get-PortalSite) }
    $warn = [System.Collections.Generic.List[string]]::new()
    $gb = { param($b) if ($null -eq $b) { 'unknown' } else { '{0:N0} GB' -f ([double]$b / 1GB) } }
    $jp = $Settings.veeam.jobProfile

    # Repository: keep the configured one while Veeam still has it; otherwise the job target with the most free space.
    $repos = @(Get-MgVal $Discovery 'repositories' @())
    $targets = @($repos | Where-Object { -not (Get-MgVal $_ 'extentOf' '') -and (Get-MgVal $_ 'available' $true) })
    $cur = [string]$jp.repository
    $curRepo = if ($cur) { $targets | Where-Object { [string]$_.name -ieq $cur } | Select-Object -First 1 } else { $null }
    $repo = [ordered]@{ value = $cur; current = $cur; reason = ''; changed = $false }
    if ($curRepo) { $repo.value = [string]$curRepo.name; $repo.reason = "Kept: '$($curRepo.name)' exists in Veeam ($(& $gb $curRepo.freeBytes) free)." }
    elseif (-not $targets.Count) {
        $repo.reason = 'Veeam returned no repository that a job can use; the setting is left as it is.'
        $warn.Add('No usable backup repository was found.')
    }
    else {
        $pool = @($targets | Where-Object { [string]$_.name -ne $script:DefaultRepoName })
        if (-not $pool.Count) { $pool = $targets }
        $sorted = @($pool | Sort-Object @{ Expression = { if ($null -eq $_.freeBytes) { -1 } else { [double]$_.freeBytes } }; Descending = $true }, @{ Expression = { [string]$_.name } })
        $pick = $sorted[0]
        if ($pick.scaleOut -and $null -ne $pick.freeBytes) {
            # A standard repository within 10 % of the best free space wins over a scale-out one: one known target, no
            # extent placement policy, and the short-lived migration chain stays on one storage.
            $std = $sorted | Where-Object { -not $_.scaleOut -and $null -ne $_.freeBytes -and [double]$_.freeBytes -ge 0.9 * [double]$pick.freeBytes } | Select-Object -First 1
            if ($std) { $pick = $std }
        }
        $repo.value = [string]$pick.name
        $why = "most free space ($(& $gb $pick.freeBytes)) among $($pool.Count) repositor$(if ($pool.Count -eq 1) { 'y' } else { 'ies' }) a job can target$(if ($pick.scaleOut) { ' (scale-out)' })"
        $repo.reason = $(if ($cur) { "'$cur' is not a repository a job can use in Veeam; replaced by '$($pick.name)': $why." } else { "'$($pick.name)': $why." })
    }
    $repo.changed = ($repo.value -ne $cur)

    # Proxy: one enabled VMware proxy = that proxy; several = automatic selection (Veeam balances the tasks).
    $prox = @(Get-MgVal $Discovery 'proxies' @())
    $on = @($prox | Where-Object { Get-MgVal $_ 'enabled' $true })
    $curP = [string]$jp.proxyName
    $px = [ordered]@{ value = $curP; current = $curP; reason = ''; changed = $false }
    $curOk = $curP -and $curP -ne 'Automatic' -and ($on | Where-Object { [string]$_.name -ieq $curP })
    if ($curOk) { $px.reason = "Kept: '$curP' is an enabled VMware proxy." }
    elseif ($on.Count -eq 1) { $px.value = [string]$on[0].name; $px.reason = "The only enabled VMware proxy ($($on[0].maxTasks) concurrent tasks)." }
    elseif ($on.Count -gt 1) { $px.value = ''; $px.reason = "$($on.Count) enabled VMware proxies ($((@($on | ForEach-Object { [int](Get-MgVal $_ 'maxTasks' 0) }) | Measure-Object -Sum).Sum) tasks in total): automatic selection lets Veeam balance the tasks." }
    else { $px.value = ''; $px.reason = 'No enabled VMware proxy was found: automatic selection (the backup job will fail until a proxy is enabled).'; $warn.Add('No enabled VMware backup proxy.') }
    if ($curP -eq 'Automatic' -and $px.value -eq '') { $px.value = $curP }
    $px.changed = ($px.value -ne $curP)

    # Sites: the portal sites whose vCenter Veeam manages (name, short name or IP). Direction from the existing jobs.
    $vcs = @(Get-MgVal $Discovery 'vcenters' @())
    $jobs = @(Get-MgVal $Discovery 'jobs' @())
    $matched = [System.Collections.Generic.List[string]]::new()
    $rows = @(foreach ($s in @($Sites)) {
        $vcName = [string](Get-MgVal $s 'vcenter' '')
        $vc = $vcs | Where-Object { Test-MgSameHost -A ([string]$_.name) -B $vcName } | Select-Object -First 1
        $vName = if ($vc) { [string]$vc.name } else { '' }
        if ($vc) { $matched.Add($vName) }
        $sj = @(if ($vc) { $jobs | Where-Object { @(Get-MgVal $_ 'vcenters' @()) | Where-Object { Test-MgSameHost -A ([string]$_) -B $vName } } })
        [ordered]@{
            code = [string]$s.code; name = [string](Get-MgVal $s 'name' ''); enabled = [bool](Get-MgVal $s 'enabled' $false); vcenter = $vcName
            managed = [bool]$vc; veeamName = $vName; byIp = [bool]($vName -match '^\d{1,3}(\.\d{1,3}){3}$')
            esxiHosts = $(if ($vc) { @(Get-MgVal $vc 'esxiHosts' @()).Count } else { 0 }); esxiByIp = $(if ($vc) { [int](Get-MgVal $vc 'esxiByIp' 0) } else { 0 })
            hostsByIp = @(if ($vc) { @(Get-MgVal $vc 'esxiHosts' @()) | Where-Object { $_.knownByIp } | ForEach-Object { [string]$_.name } | Select-Object -First 10 })
            jobs = $sj.Count; jobVms = [int]((@($sj | ForEach-Object { [int](Get-MgVal $_ 'vms' 0) }) | Measure-Object -Sum).Sum)
        }
    })
    $managed = @($rows | Where-Object { $_.managed -and $_.enabled })
    $withJobs = @($managed | Where-Object { $_.jobs -gt 0 }); $noJobs = @($managed | Where-Object { $_.jobs -eq 0 })
    $sites = [ordered]@{ rows = $rows; unmatchedVCenters = @($vcs | Where-Object { $matched -notcontains [string]$_.name } | ForEach-Object { [string]$_.name }); sourceSites = @(); targetSites = @(); reason = '' }
    if (-not $managed.Count) { $sites.reason = 'Veeam manages none of the vCenters of the portal sites (Admin > vCenter connections): add the vCenters to Veeam, or check the names.' }
    elseif ($withJobs.Count -and $noJobs.Count) {
        $sites.sourceSites = @($withJobs | ForEach-Object { $_.code }); $sites.targetSites = @($noJobs | ForEach-Object { $_.code })
        $sites.reason = 'Sources: managed sites whose VMs are already in Veeam jobs. Targets: managed sites with no job. Confirm before saving.'
    }
    else { $sites.reason = "Veeam manages $(@($managed | ForEach-Object { $_.code }) -join ', '); the existing jobs do not tell the direction: tick the source and target sites yourself." }
    foreach ($c in @($Settings.sourceSites) + @($Settings.targetSites)) {
        $r = $rows | Where-Object { $_.code -eq $c } | Select-Object -First 1
        if ($r -and -not $r.managed) { $warn.Add("Site $c is a migration site but Veeam does not manage its vCenter ($($r.vcenter)).") }
    }

    # Restore host: never filled automatically. Shown when Veeam knows the target ESXi hosts only by IP.
    $curT = [string]$Settings.veeam.targetServerName
    $tgtCodes = @(if (@($Settings.targetSites).Count) { $Settings.targetSites } else { $sites.targetSites })
    $byIp = @($rows | Where-Object { $_.managed -and ((-not $tgtCodes.Count) -or $tgtCodes -contains $_.code) -and $_.esxiByIp -gt 0 })
    $ts = [ordered]@{ value = $curT; current = $curT; changed = $false; hostsByIp = @($byIp | ForEach-Object { [ordered]@{ site = $_.code; hosts = $_.hostsByIp; count = $_.esxiByIp } })
                      reason = $(if ($byIp.Count) { "Veeam knows ESXi hosts of $(@($byIp | ForEach-Object { $_.code }) -join ', ') by IP address: the restore matches the chosen host by its vmkernel IP, so nothing needs to be set." } else { 'Not needed: the restore uses the ESXi host it chooses (name, short name or vmkernel IP).' }) }

    return [ordered]@{ repository = $repo; proxyName = $px; targetServerName = $ts; sites = $sites; warnings = $warn.ToArray() }
}

function Set-PortalMigrationVeeamAutoFill {
    <# Applies the repository and proxy suggestions to operations.migration (sites are only suggested). Returns the changes. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Discovery, [Parameter(Mandatory)] [string] $Actor)
    $set = Get-PortalMigrationSettings
    $sug = Get-PortalMigrationVeeamSuggestion -Discovery $Discovery -Settings $set
    $changes = [System.Collections.Generic.List[object]]::new()
    foreach ($k in 'repository', 'proxyName') {
        if ($sug[$k].changed) {
            $changes.Add([ordered]@{ setting = "veeam.jobProfile.$k"; from = [string]$set.veeam.jobProfile[$k]; to = [string]$sug[$k].value; reason = $sug[$k].reason })
            $set.veeam.jobProfile[$k] = [string]$sug[$k].value
        }
    }
    if ($changes.Count) { $null = Set-PortalMigrationSettings -Settings $set -Actor $Actor }
    return [ordered]@{ changes = $changes.ToArray(); suggestions = (Get-PortalMigrationVeeamSuggestion -Discovery $Discovery) }
}

function Invoke-PortalMigrationVeeamDiscovery {
    <#
    .SYNOPSIS Runs automation/Invoke-VeeamDiscovery.ps1 out-of-process (service identity, timeout), then auto-fills the
              repository and proxy. Windows only (the Veeam module); on another OS it records why and changes nothing.
    .OUTPUTS  Get-PortalMigrationVeeamView + autofill (changes made by this run).
    #>
    [CmdletBinding()]
    param([int] $TimeoutSeconds = 150, [string] $Actor = 'system')
    $set = Get-PortalMigrationSettings
    if (-not $set.veeam.server) { New-MgError -Status 409 -Message 'Connect Veeam Backup & Replication first (server, user and password).' }
    $out = Get-PortalMigrationVeeamDiscoveryPath
    $old = Get-PortalMigrationVeeamDiscovery
    $now = Get-PortalTimestamp
    if (-not $IsWindows) {
        $r = [ordered]@{ ok = $false; supported = $false; discoveredAt = $now; server = [string]$set.veeam.server
                         error = 'Veeam discovery needs the portal on Windows with the Veeam Backup & Replication console (the Veeam PowerShell module exists only for Windows). The connection settings were saved; fill the repository and proxy under Advanced.' }
    }
    else {
        $cfg = Get-PortalConfig
        $pwsh = if ((Get-MgVal (Get-MgVal $cfg 'jobs' @{}) 'pwshPath' '')) { $cfg.jobs.pwshPath } else { 'pwsh' }
        $script = Join-Path (Get-PortalPath -Name Automation) 'Invoke-VeeamDiscovery.ps1'
        $logBase = Join-Path (Get-PortalPath -Name JobLogs) 'veeam-discovery'
        Remove-Item -LiteralPath "$out.new" -ErrorAction SilentlyContinue
        $env:SSP_PORTAL_ROOT = Get-PortalRoot
        $sp = @{ FilePath = $pwsh; PassThru = $true; RedirectStandardOutput = "$logBase.stdout.log"; RedirectStandardError = "$logBase.stderr.log"
                 ArgumentList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-OutFile', "`"$out.new`"") }
        $sp['WindowStyle'] = 'Hidden'
        $proc = Start-Process @sp
        $r = $null
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            $r = [ordered]@{ ok = $false; supported = $true; discoveredAt = $now; server = [string]$set.veeam.server; error = "Veeam discovery timed out after $TimeoutSeconds s (check DNS and port $($set.veeam.port) to $($set.veeam.server))." }
        }
        else { $r = Read-PortalJson -Path "$out.new" }
        Remove-Item -LiteralPath "$out.new" -ErrorAction SilentlyContinue
        if (-not $r) {
            $err = if (Test-Path "$logBase.stderr.log") { (Get-Content "$logBase.stderr.log" -Raw) } else { '' }
            $r = [ordered]@{ ok = $false; supported = $true; discoveredAt = $now; server = [string]$set.veeam.server; error = $(if ("$err".Trim()) { "$err".Trim() } else { 'The discovery produced no result.' }) }
        }
    }
    $auto = $null
    if ($r.ok) {
        $auto = Set-PortalMigrationVeeamAutoFill -Discovery $r -Actor $Actor
        $r['autofill'] = [ordered]@{ at = $now; by = $Actor; changes = @($auto.changes) }
    }
    elseif ($old -and (Get-MgVal $old 'ok' $false)) {
        # Keep what the last good discovery found; record the failed attempt next to it.
        $keep = $old
        $keep['lastAttempt'] = [ordered]@{ at = $now; ok = $false; supported = [bool](Get-MgVal $r 'supported' $true); error = [string](Get-MgVal $r 'error' '') }
        $r = $keep
    }
    Write-PortalJson -Path $out -Value $r
    $failed = -not $r.ok -or $r.Contains('lastAttempt')
    Write-PortalAudit -Actor $Actor -Action 'migration.veeam.discover' -Target ([string]$set.veeam.server) -Details @{
        ok = (-not $failed); supported = [bool](Get-MgVal $r 'supported' $true); changes = @(if ($auto) { $auto.changes | ForEach-Object { $_.setting } }) }
    $view = Get-PortalMigrationVeeamView
    $view['autofill'] = @(if ($auto) { $auto.changes })
    return $view
}

function Connect-PortalMigrationVeeam {
    <#
    .SYNOPSIS "Connect Veeam Backup & Replication": stores server / port, the account (password to the vault, only when
              given), then runs the discovery and the auto-fill. A failed or unsupported discovery never undoes the save.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Server, [int] $Port = 9392, [string] $Username, [string] $Password, [Parameter(Mandatory)] [string] $Actor, [int] $TimeoutSeconds = 150, [bool] $AcceptTlsCertificate = $false)
    $Server = $Server.Trim(); $Username = "$Username".Trim()
    $fields = [ordered]@{}
    if ($Server -notmatch '^[A-Za-z0-9.-]{1,253}$') { $fields['server'] = 'Enter the host name or IP address of the VBR server.' }
    if ($Port -lt 1 -or $Port -gt 65535) { $fields['port'] = 'Port 1-65535 (default 9392).' }
    $set = Get-PortalMigrationSettings
    $id = [string](Get-MgVal $set.credentials 'veeam' ''); if (-not $id) { $id = 'migration-veeam' }
    $entry = Get-PortalVaultEntry -Id $id
    if (-not $Username) { $Username = [string](Get-MgVal $entry 'username' '') }
    if (-not $Username) { $fields['username'] = 'Enter the Veeam user name.' }
    if (-not $Password) {
        if (-not $entry) { $fields['password'] = 'Enter the password (it is stored in the vault).' }
        elseif ([string](Get-MgVal $entry 'username' '') -ne $Username) { $fields['password'] = 'Enter the password of the new user.' }
    }
    if ($fields.Count) { New-MgError -Status 422 -Message 'Please correct the highlighted fields.' -Fields $fields }
    if ($Password) { $id = Set-PortalMigrationVeeamCredential -Username $Username -Password $Password -Server $Server -Actor $Actor }
    $set.veeam.server = $Server; $set.veeam.port = $Port; $set.veeam.useCurrentUser = $false; $set.veeam.acceptTlsCertificate = $AcceptTlsCertificate; $set.credentials.veeam = $id
    $null = Set-PortalMigrationSettings -Settings $set -Actor $Actor
    Write-PortalAudit -Actor $Actor -Action 'migration.veeam.connect' -Target $Server -Details @{ port = $Port; acceptTlsCertificate = $AcceptTlsCertificate; username = $Username; credential = $id; credentialChanged = [bool]$Password }
    return (Invoke-PortalMigrationVeeamDiscovery -Actor $Actor -TimeoutSeconds $TimeoutSeconds)
}

function Get-PortalMigrationVeeamView {
    <# What the Connect card shows: connection, credential (no secret), last discovery and the suggestions. #>
    [CmdletBinding()] param()
    $set = Get-PortalMigrationSettings
    $id = [string](Get-MgVal $set.credentials 'veeam' '')
    $e = if ($id) { Get-PortalVaultEntry -Id $id } else { $null }
    $d = Get-PortalMigrationVeeamDiscovery
    $hasData = $d -and (Get-MgVal $d 'ok' $false)
    return [ordered]@{
        connection = [ordered]@{ server = [string]$set.veeam.server; port = [int]$set.veeam.port; useCurrentUser = [bool]$set.veeam.useCurrentUser; acceptTlsCertificate = [bool]$set.veeam.acceptTlsCertificate }
        credential = [ordered]@{ id = $id; exists = [bool]$e; username = [string](Get-MgVal $e 'username' ''); updatedAt = [string](Get-MgVal $e 'updatedAt' '') }
        platform = [ordered]@{ windows = [bool]$IsWindows }
        discovery = $d
        suggestions = $(if ($hasData) { Get-PortalMigrationVeeamSuggestion -Discovery $d -Settings $set } else { $null })
    }
}

#endregion

#region Wave store ------------------------------------------------------------------------------------------

function Get-PortalMigrationWavePath {
    param([Parameter(Mandatory)] [string] $Id)
    if ($Id -notmatch $script:WaveIdPattern) { New-MgError -Status 404 -Message "Invalid wave id '$Id'." }
    return (Join-Path (Get-PortalPath -Name Migration) "waves/$Id.json")
}

function ConvertFrom-PortalMigrationVmList {
    <#
    .SYNOPSIS Parses the VM list of a wave: one name per line (or separated by , ;), '#' comments, duplicates removed.
    .OUTPUTS  @{ names = string[]; errors = string[] }
    #>
    param([AllowEmptyString()] [string] $Text)
    $names = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in @("$Text" -split "\r?\n")) {
        $l = ($line -replace '#.*$', '').Trim()
        if (-not $l) { continue }
        foreach ($tok in @($l -split '[,;\s]+' | Where-Object { $_ })) {
            $n = $tok.Trim()
            if ($n -notmatch $script:VmNamePattern) { $errors.Add("'$n' is not a valid VM name (letters, digits, . _ -; up to 80 characters)."); continue }
            if ($seen.Add($n)) { $names.Add($n) }
        }
    }
    return [ordered]@{ names = $names.ToArray(); errors = $errors.ToArray() }
}

function Get-PortalMigrationWave {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Id)
    return (Read-PortalJson -Path (Get-PortalMigrationWavePath -Id $Id))
}

function Get-PortalMigrationWaveList {
    [CmdletBinding()] param()
    $dir = Join-Path (Get-PortalPath -Name Migration) 'waves'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $list = foreach ($f in Get-ChildItem -LiteralPath $dir -Filter 'WAVE-*.json' -File) {
        try { $w = Read-PortalJson -Path $f.FullName; if ($w) { $w } } catch { continue }
    }
    return @($list | Sort-Object { $_.createdAt } -Descending)
}

function Update-PortalMigrationWave {
    <# Locked read-modify-write of a wave. $Mutate receives the wave hashtable. Returns the saved wave. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Id, [Parameter(Mandatory)] [scriptblock] $Mutate)
    $path = Get-PortalMigrationWavePath -Id $Id
    Invoke-PortalLock -Name "wave-$Id" -ScriptBlock {
        $w = Read-PortalJson -Path $path
        if (-not $w) { New-MgError -Status 404 -Message "Wave $Id not found." }
        & $Mutate $w
        $w.updatedAt = Get-PortalTimestamp
        Write-PortalJson -Path $path -Value $w
        $w
    }
}

function Test-MgTargetSite {
    param([string] $Site, $Settings)
    $s = Get-PortalSite -Code $Site
    if (-not $s) { return "Target site '$Site' is not defined." }
    if (-not (Get-MgVal $s 'enabled' $false)) { return "Target site '$Site' is disabled (Admin > vCenter connections)." }
    if (@($Settings.sourceSites) -contains $Site) { return "Site '$Site' is a source site; choose the site the VMs move to." }
    if (@($Settings.targetSites).Count -and @($Settings.targetSites) -notcontains $Site) { return "Site '$Site' is not an allowed target (Admin > Migration)." }
    return $null
}

function Get-MgVmConflicts {
    <# Names of the list already in another wave that has not finished. #>
    param([string[]] $Names, [string] $ExceptId)
    $out = [ordered]@{}
    foreach ($w in Get-PortalMigrationWaveList) {
        if ($w.id -eq $ExceptId -or @('Completed', 'Cancelled', 'RolledBack') -contains $w.status) { continue }
        foreach ($v in @($w.vms)) { if ($Names -icontains [string]$v.name) { $out[[string]$v.name] = $w.id } }
    }
    return $out
}

function New-PortalMigrationWave {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [AllowEmptyString()] [string] $VmList,
        [Parameter(Mandatory)] [string] $TargetSite,
        [string] $Notes,
        [Parameter(Mandatory)] $User
    )
    $set = Get-PortalMigrationSettings
    if (-not $set.enabled) { New-MgError -Status 409 -Message 'Migration waves are disabled (Admin > Migration).' }
    $fields = Test-MgDefinition -Name $Name -VmList $VmList -TargetSite $TargetSite -Notes $Notes -Settings $set -ExceptId ''
    if ($fields.errors.Count) { New-MgError -Status 422 -Message 'Please correct the highlighted fields.' -Fields $fields.errors }
    $now = Get-PortalTimestamp
    $rand = -join ((1..4) | ForEach-Object { '{0:X}' -f (Get-Random -Maximum 16) })
    $id = 'WAVE-{0:yyyyMMdd}-{1}' -f (Get-Date).ToUniversalTime(), $rand
    $wave = [ordered]@{
        id = $id; name = $Name.Trim(); status = 'Open'; createdAt = $now; updatedAt = $now
        createdBy = [ordered]@{ username = $User.username; name = $User.name }
        teams = @(Get-MgVal $User 'teams' @())
        defVersion = 1
        vms = @($fields.names | ForEach-Object { [ordered]@{ name = $_ } })
        target = [ordered]@{ site = $TargetSite }
        notes = [string]$Notes
        steps = [ordered]@{}
        facts = [ordered]@{}
        history = @([ordered]@{ ts = $now; actor = $User.username; action = 'created'; note = "$($fields.names.Count) VM(s) -> $TargetSite" })
    }
    Write-PortalJson -Path (Get-PortalMigrationWavePath -Id $id) -Value $wave
    Write-PortalAudit -Actor $User.username -Action 'migration.wave.create' -Target $id -Details @{ name = $wave.name; vms = $fields.names.Count; target = $TargetSite }
    return $wave
}

function Test-MgDefinition {
    param([string] $Name, [string] $VmList, [string] $TargetSite, [string] $Notes, $Settings, [string] $ExceptId)
    $errors = [ordered]@{}
    if ("$Name".Trim().Length -lt 3 -or "$Name".Trim().Length -gt 80) { $errors['name'] = 'The name must have 3-80 characters.' }
    $parsed = ConvertFrom-PortalMigrationVmList -Text $VmList
    if ($parsed.errors.Count) { $errors['vms'] = ($parsed.errors | Select-Object -First 5) -join ' ' }
    elseif (-not $parsed.names.Count) { $errors['vms'] = 'List at least one VM.' }
    elseif ($parsed.names.Count -gt [int]$Settings.maxVmsPerWave) { $errors['vms'] = "At most $($Settings.maxVmsPerWave) VMs per wave ($($parsed.names.Count) given)." }
    else {
        $dup = Get-MgVmConflicts -Names $parsed.names -ExceptId $ExceptId
        if ($dup.Count) { $errors['vms'] = 'Already in another open wave: ' + (@($dup.Keys | ForEach-Object { "$_ ($($dup[$_]))" }) -join ', ') + '.' }
    }
    $t = Test-MgTargetSite -Site $TargetSite -Settings $Settings
    if ($t) { $errors['targetSite'] = $t }
    if (@($Settings.sourceSites).Count -eq 0) { $errors['targetSite'] = 'No source sites are configured (Admin > Migration).' }
    if ("$Notes".Length -gt 2000) { $errors['notes'] = 'Notes: at most 2000 characters.' }
    return [ordered]@{ errors = $errors; names = $parsed.names }
}

function Set-PortalMigrationWaveDefinition {
    <# Edits name / VM list / target / notes. The VM list and target are frozen once the cut-over has started. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter(Mandatory)] [string] $Name,
        [AllowEmptyString()] [string] $VmList,
        [Parameter(Mandatory)] [string] $TargetSite,
        [string] $Notes,
        [Parameter(Mandatory)] $User
    )
    $set = Get-PortalMigrationSettings
    $w = Get-PortalMigrationWave -Id $Id
    if (-not $w) { New-MgError -Status 404 -Message "Wave $Id not found." }
    Assert-PortalMigrationWaveAccess -Wave $w -User $User
    if ($w.status -ne 'Open') { New-MgError -Status 409 -Message "The wave is $($w.status); its definition can no longer change." }
    if (Test-MgActiveRun -Wave $w) { New-MgError -Status 409 -Message 'A step of this wave is running or waiting for approval; wait for it before changing the definition.' }
    if (Test-MgCutOverStarted -Wave $w) { New-MgError -Status 409 -Message 'The cut-over has started; the VM list and the target are frozen.' }
    $fields = Test-MgDefinition -Name $Name -VmList $VmList -TargetSite $TargetSite -Notes $Notes -Settings $set -ExceptId $Id
    if ($fields.errors.Count) { New-MgError -Status 422 -Message 'Please correct the highlighted fields.' -Fields $fields.errors }
    $old = @($w.vms | ForEach-Object { [string]$_.name })
    $changed = (($old -join "`n").ToLowerInvariant() -ne ($fields.names -join "`n").ToLowerInvariant()) -or ([string]$w.target.site -ne $TargetSite)
    $saved = Update-PortalMigrationWave -Id $Id -Mutate {
        param($x)
        $x.name = $Name.Trim(); $x.notes = [string]$Notes
        if ($changed) {
            $x.vms = @($fields.names | ForEach-Object { [ordered]@{ name = $_ } })
            $x.target.site = $TargetSite
            $x.defVersion = [int]$x.defVersion + 1
        }
        $x.history += , ([ordered]@{ ts = (Get-PortalTimestamp); actor = $User.username; action = 'definition'; note = $(if ($changed) { "VM list / target changed (version $($x.defVersion)); run the pre-flight again" } else { 'name / notes' }) })
    }
    Write-PortalAudit -Actor $User.username -Action 'migration.wave.update' -Target $Id -Details @{ vms = $fields.names.Count; target = $TargetSite; definitionChanged = $changed }
    return $saved
}

function Set-PortalMigrationWaveStatus {
    <# Complete / Cancel a wave. Completed needs a successful validation; Cancelled only before the cut-over. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Id, [Parameter(Mandatory)] [ValidateSet('Completed', 'Cancelled')] [string] $Status, [string] $Comment, [Parameter(Mandatory)] $User)
    $w = Get-PortalMigrationWave -Id $Id
    if (-not $w) { New-MgError -Status 404 -Message "Wave $Id not found." }
    Assert-PortalMigrationWaveAccess -Wave $w -User $User
    if (@('Completed', 'Cancelled', 'RolledBack') -contains $w.status) { New-MgError -Status 409 -Message "The wave is already $($w.status)." }
    if (Test-MgActiveRun -Wave $w) { New-MgError -Status 409 -Message 'A step of this wave is running or waiting for approval.' }
    $cache = @{}
    if ($Status -eq 'Completed') {
        if ((Get-MgStepState -Wave $w -StepId 'validate' -Cache $cache).state -notin 'done', 'warn') { New-MgError -Status 409 -Message 'Run the post-migration validation successfully before completing the wave.' }
        if ((Get-MgStepState -Wave $w -StepId 'remove-local-admin' -Cache $cache).state -notin 'done', 'warn', 'skipped' -and -not $Comment) {
            New-MgError -Status 422 -Message 'The break-glass accounts have not been removed: remove them (step 12) or explain why in the comment.'
        }
    }
    else {
        if (Test-MgCutOverStarted -Wave $w -Cache $cache) { New-MgError -Status 409 -Message 'The cut-over has started: roll it back (Recovery) instead of cancelling the wave.' }
    }
    $saved = Update-PortalMigrationWave -Id $Id -Mutate {
        param($x) $x.status = $Status
        $x.history += , ([ordered]@{ ts = (Get-PortalTimestamp); actor = $User.username; action = $Status.ToLowerInvariant(); note = [string]$Comment })
    }
    Write-PortalAudit -Actor $User.username -Action "migration.wave.$($Status.ToLowerInvariant())" -Target $Id -Details @{ comment = [string]$Comment }
    return $saved
}

function Set-PortalMigrationFacts {
    <#
    .SYNOPSIS Records what a step found / did, for the next steps (called by handlers in the runner process).
    .PARAMETER Merge  Merge the keys into the existing facts of the step instead of replacing them.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $WaveId, [Parameter(Mandatory)] [string] $Step, [Parameter(Mandatory)] [System.Collections.IDictionary] $Facts, [string] $RequestId, [switch] $Merge)
    $null = Get-PortalMigrationStep -Id $Step
    $null = Update-PortalMigrationWave -Id $WaveId -Mutate {
        param($x)
        if (-not $x.Contains('facts') -or $null -eq $x.facts) { $x['facts'] = [ordered]@{} }
        $f = if ($Merge -and $x.facts.Contains($Step) -and $x.facts[$Step] -is [System.Collections.IDictionary]) { $x.facts[$Step] } else { [ordered]@{} }
        foreach ($k in $Facts.Keys) { $f[$k] = $Facts[$k] }
        $f['recordedAt'] = Get-PortalTimestamp
        if ($RequestId) { $f['requestId'] = $RequestId }
        $x.facts[$Step] = $f
        if ($Step -eq 'rollback' -and [string](Get-MgVal $Facts 'verdict' '') -ne 'FAIL' -and -not [bool](Get-MgVal $Facts 'dryRun' $false)) { $x.status = 'RolledBack' }
    }
}

function Get-PortalMigrationFacts {
    param([Parameter(Mandatory)] $Wave, [Parameter(Mandatory)] [string] $Step)
    $f = Get-MgVal $Wave 'facts' @{}
    return (Get-MgVal $f $Step $null)
}

#endregion

#region Step state and gating -------------------------------------------------------------------------------

function Get-MgRequest {
    param([string] $Id, [hashtable] $Cache)
    if (-not $Id) { return $null }
    if ($Cache -and $Cache.ContainsKey($Id)) { return $Cache[$Id] }
    $r = try { Get-PortalRequest -Id $Id } catch { $null }
    if ($Cache) { $Cache[$Id] = $r }
    return $r
}

function Get-MgRuns {
    param($Wave, [string] $StepId)
    $s = Get-MgVal (Get-MgVal $Wave 'steps' @{}) $StepId $null
    return @(Get-MgVal $s 'runs' @())
}

function Get-MgRunView {
    param($Run, $Request)
    $verdict = ''
    if ($Request -and $Request.result -is [System.Collections.IDictionary]) { $verdict = [string](Get-MgVal $Request.result 'Verdict' '') }
    return [ordered]@{
        requestId  = [string]$Run.requestId
        mode       = [string]$Run.mode
        at         = [string]$Run.at
        by         = [string]$Run.by
        defVersion = [int](Get-MgVal $Run 'defVersion' 0)
        status     = $(if ($Request) { [string]$Request.status } else { 'Missing' })
        verdict    = $verdict
        finishedAt = $(if ($Request) { [string](Get-MgVal $Request.job 'finishedAt' '') } else { '' })
        error      = $(if ($Request) { [string](Get-MgVal $Request 'error' '') } else { '' })
    }
}

function Get-MgStepState {
    <#
    .SYNOPSIS State of one step: locked | ready | active | done | warn | failed | validated | skipped (+ the runs).
    .NOTES    done / warn = latest real run Succeeded with verdict OK / WARN (and current definition for defBound steps).
    #>
    param([Parameter(Mandatory)] $Wave, [Parameter(Mandatory)] [string] $StepId, [hashtable] $Cache)
    $step = Get-PortalMigrationStep -Id $StepId
    if ($StepId -eq 'define') { return [ordered]@{ state = 'done'; runs = @(); lastRun = $null; doneRun = $null; skipped = $null } }
    $runs = @(Get-MgRuns -Wave $Wave -StepId $StepId | ForEach-Object { Get-MgRunView -Run $_ -Request (Get-MgRequest -Id $_.requestId -Cache $Cache) })
    $last = $runs | Select-Object -Last 1
    $realRuns = @($runs | Where-Object { $_.mode -eq 'Run' -and $_.status -notin 'Rejected', 'Cancelled' })
    $lastReal = $realRuns | Select-Object -Last 1
    $skip = Get-MgVal (Get-MgVal (Get-MgVal $Wave 'steps' @{}) $StepId @{}) 'skipped' $null
    $state = 'ready'; $doneRun = $null
    if ($last -and $script:ActiveRequest -contains $last.status) { $state = 'active' }
    elseif ($lastReal) {
        $current = (-not $step.defBound) -or ([int]$lastReal.defVersion -eq [int]$Wave.defVersion)
        if ($lastReal.status -eq 'Succeeded' -and $lastReal.verdict -ne 'FAIL') {
            if ($current) { $state = $(if ($lastReal.verdict -eq 'WARN') { 'warn' } else { 'done' }); $doneRun = $lastReal }
            else { $state = 'ready' }
        }
        elseif ($lastReal.status -in 'Failed', 'Succeeded') { $state = 'failed' }
    }
    elseif ($skip) { $state = 'skipped' }
    elseif ($last -and $last.mode -eq 'Validate' -and $last.status -eq 'Succeeded') { $state = 'validated' }
    if ($skip -and $state -in 'ready', 'validated', 'failed') { $state = 'skipped' }
    return [ordered]@{ state = $state; runs = $runs; lastRun = $last; doneRun = $doneRun; skipped = $skip }
}

function Test-MgDone { param($State) return ($State.state -in 'done', 'warn') }

function Test-MgActiveRun {
    param($Wave, [hashtable] $Cache)
    foreach ($s in $script:Steps) {
        foreach ($r in Get-MgRuns -Wave $Wave -StepId $s.id) {
            $req = Get-MgRequest -Id $r.requestId -Cache $Cache
            if ($req -and $script:ActiveRequest -contains $req.status) { return [ordered]@{ step = $s.id; requestId = [string]$r.requestId; status = [string]$req.status } }
        }
    }
    return $null
}

function Get-PortalMigrationWaveStatus {
    <# Stored status, or CutOver for an Open wave whose final sync was approved / has run. #>
    param([Parameter(Mandatory)] $Wave, [hashtable] $Cache)
    if ([string]$Wave.status -eq 'Open' -and (Test-MgCutOverStarted -Wave $Wave -Cache $Cache)) { return 'CutOver' }
    return [string]$Wave.status
}

function Test-MgCutOverStarted {
    <# True once a real final-sync run has been approved / queued (the source VMs may be off). #>
    param($Wave, [hashtable] $Cache)
    foreach ($r in Get-MgRuns -Wave $Wave -StepId 'final-sync') {
        if ([string]$r.mode -ne 'Run') { continue }
        $req = Get-MgRequest -Id $r.requestId -Cache $Cache
        if ($req -and $req.status -in 'Queued', 'Dispatched', 'Running', 'Succeeded', 'Failed') { return $true }
    }
    return $false
}

function Get-MgGateReason {
    <#
    .SYNOPSIS Why a step cannot run now ('' = it can). Validation (dry) runs follow the same rules as real runs.
    #>
    param([Parameter(Mandatory)] $Wave, [Parameter(Mandatory)] [string] $StepId, [hashtable] $Cache, [hashtable] $States)
    $step = Get-PortalMigrationStep -Id $StepId
    $st = { param($id) if (-not $States.ContainsKey($id)) { $States[$id] = Get-MgStepState -Wave $Wave -StepId $id -Cache $Cache }; $States[$id] }
    if ($StepId -eq 'define') { $ws = Get-PortalMigrationWaveStatus -Wave $Wave -Cache $Cache; return $(if ($ws -ne 'Open') { "The wave is $ws; the definition is frozen." } else { '' }) }
    if ($Wave.status -in 'Completed', 'Cancelled') { return "The wave is $($Wave.status)." }
    if ($Wave.status -eq 'RolledBack' -and $StepId -ne 'fix-network') { return 'The cut-over was rolled back: create a new wave to try again.' }
    $active = Test-MgActiveRun -Wave $Wave -Cache $Cache
    if ($active) { return "Step '$((Get-PortalMigrationStep -Id $active.step).title)' is $($active.status) ($($active.requestId)); one step runs at a time." }
    $cut = Test-MgCutOverStarted -Wave $Wave -Cache $Cache
    if ($step.defBound -and $cut) { return 'The cut-over has started; the preparation steps are closed.' }

    switch ($StepId) {
        'fix-network' {
            $r = @(Get-MgRuns -Wave $Wave -StepId 'restore' | Where-Object { $_.mode -eq 'Run' })
            if (-not $r.Count) { return 'Available after the restore step has run.' }
            return ''
        }
        'rollback' { if (-not $cut) { return 'Available once the final sync has started (nothing to roll back before that).' } ; return '' }
    }
    foreach ($req in @($step.requires)) {
        $s = & $st $req
        if (-not (Test-MgDone $s)) {
            $t = (Get-PortalMigrationStep -Id $req).title
            if ($req -eq 'preflight' -and $s.state -eq 'ready' -and @($s.runs).Count) { return "The VM list changed: run '$t' again." }
            return "Complete '$t' first ($($s.state))."
        }
    }
    # Optional steps never block, unless their latest run failed or is still active.
    foreach ($o in @($script:Steps | Where-Object { $_.optional -and -not (Get-MgVal $_ 'recovery' $false) -and $_.order -lt $step.order })) {
        $s = & $st $o.id
        if ($s.state -eq 'failed') { return "Optional step '$($o.title)' failed: run it again or skip it." }
    }
    # The readiness age and order rules guard the first shutdown. Once the cut-over has started (the VMs may be off
    # already) the final sync can always be run again to finish it - the readiness step is closed by then.
    if ($StepId -eq 'final-sync' -and -not $cut) {
        $set = Get-PortalMigrationSettings
        $rd = & $st 'readiness'
        $at = ConvertTo-PortalUtc $(if ($rd.doneRun.finishedAt) { $rd.doneRun.finishedAt } else { $rd.doneRun.at })
        $age = ((Get-Date).ToUniversalTime() - $at).TotalHours
        if ($age -gt [double]$set.readinessMaxAgeHours) { return ("The readiness check is {0:N1} h old (limit {1} h): run it again right before the cut-over." -f $age, $set.readinessMaxAgeHours) }
        foreach ($p in 'backup-job', 'local-admin', 'network-mode') {
            $ps = & $st $p
            if ($ps.doneRun -and (ConvertTo-PortalUtc $ps.doneRun.at) -gt (ConvertTo-PortalUtc $rd.doneRun.at)) {
                return "'$((Get-PortalMigrationStep -Id $p).title)' ran after the readiness check: run the readiness check again."
            }
        }
    }
    return ''
}

function Get-PortalMigrationWaveView {
    <# Wave + every step with its state, gate reason and runs (no secrets: facts are summaries written by handlers). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Wave)
    $cache = @{}; $states = @{}
    $steps = foreach ($s in $script:Steps) {
        $state = Get-MgStepState -Wave $Wave -StepId $s.id -Cache $cache
        $states[$s.id] = $state
        $gate = Get-MgGateReason -Wave $Wave -StepId $s.id -Cache $cache -States $states
        [ordered]@{
            id = $s.id; order = $s.order; phase = $s.phase; title = $s.title; summary = $s.summary; item = $s.item
            optional = [bool]$s.optional; recovery = [bool](Get-MgVal $s 'recovery' $false)
            state = $state.state; canRun = (-not $gate); reason = $gate
            skipped = $state.skipped
            runs = @($state.runs | Select-Object -Last 8)
            facts = Get-MgFactSummary -Wave $Wave -StepId $s.id
        }
    }
    $set = Get-PortalMigrationSettings
    return [ordered]@{
        id = $Wave.id; name = $Wave.name; status = (Get-PortalMigrationWaveStatus -Wave $Wave -Cache $cache); createdAt = $Wave.createdAt; updatedAt = $Wave.updatedAt
        createdBy = $Wave.createdBy; defVersion = $Wave.defVersion; notes = $Wave.notes
        vms = @($Wave.vms | ForEach-Object { $_.name }); target = $Wave.target
        cutOverStarted = (Test-MgCutOverStarted -Wave $Wave -Cache $cache)
        vmTable = @(Get-MgVmTable -Wave $Wave)
        steps = @($steps)
        history = @(@($Wave.history) | Select-Object -Last 30)
        settings = [ordered]@{ readinessMaxAgeHours = $set.readinessMaxAgeHours; renamePrefix = $set.renamePrefix; sourceSites = @($set.sourceSites) }
    }
}

function Get-MgFactSummary {
    <# Small, display-safe view of a step's facts (counts and verdict). #>
    param($Wave, [string] $StepId)
    $f = Get-PortalMigrationFacts -Wave $Wave -Step $StepId
    if (-not $f) { return $null }
    $o = [ordered]@{}
    foreach ($k in 'verdict', 'summary', 'jobName', 'recordedAt', 'requestId', 'dryRun') { if ($f.Contains($k)) { $o[$k] = $f[$k] } }
    return $o
}

function Get-MgVmTable {
    <# One row per VM with what the steps learned (source site, OS, network, restore, IP changes). #>
    param($Wave)
    $pre = Get-PortalMigrationFacts -Wave $Wave -Step 'preflight'
    $res = Get-PortalMigrationFacts -Wave $Wave -Step 'restore'
    $val = Get-PortalMigrationFacts -Wave $Wave -Step 'validate'
    foreach ($v in @($Wave.vms)) {
        $n = [string]$v.name
        $p = if ($pre) { @(Get-MgVal $pre 'vms' @()) | Where-Object { $_.name -ieq $n } | Select-Object -First 1 } else { $null }
        $r = if ($res) { @(Get-MgVal $res 'vms' @()) | Where-Object { $_.name -ieq $n } | Select-Object -First 1 } else { $null }
        $c = if ($val) { @(Get-MgVal $val 'vms' @()) | Where-Object { $_.name -ieq $n } | Select-Object -First 1 } else { $null }
        [ordered]@{
            name = $n
            sourceSite = [string](Get-MgVal $p 'site' '')
            os = [string](Get-MgVal $p 'family' '')
            guestAccess = [bool](Get-MgVal $p 'guestAccess' $true)
            network = [string](Get-MgVal $p 'networkSummary' '')
            preflight = [string](Get-MgVal $p 'status' '')
            restore = [string](Get-MgVal $r 'result' '')
            validation = [string](Get-MgVal $c 'status' '')
        }
    }
}

#endregion

#region Access and runs --------------------------------------------------------------------------------------

function Test-PortalMigrationAccess {
    <# A user may use the migration section when it is enabled and they can open the pre-flight item. #>
    param([Parameter(Mandatory)] $User)
    $set = Get-PortalMigrationSettings
    if (-not $set.enabled) { return $false }
    $item = Get-PortalCatalogItem -Id 'migration-preflight'
    return [bool]($item -and (Test-PortalItemAccess -Item $item -User $User))
}

function Assert-PortalMigrationWaveAccess {
    param([Parameter(Mandatory)] $Wave, [Parameter(Mandatory)] $User)
    if (-not (Test-PortalMigrationAccess -User $User)) { New-MgError -Status 403 -Message 'You do not have access to migration waves.' }
    $teams = @(Get-MgVal $Wave 'teams' @())
    if (-not (Test-PortalTeamAccess -User $User -Teams $teams)) { New-MgError -Status 404 -Message 'Wave not found.' }
}

function Get-PortalMigrationStepForm {
    <# The step's catalog item (public view) + pre-filled values computed from the wave facts. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Wave, [Parameter(Mandatory)] [string] $StepId, [Parameter(Mandatory)] $User)
    $step = Get-PortalMigrationStep -Id $StepId
    if (-not $step.item) { New-MgError -Status 404 -Message 'This step has no form.' }
    $item = Get-PortalCatalogItem -Id $step.item
    if (-not $item -or -not (Test-PortalItemAccess -Item $item -User $User)) { New-MgError -Status 404 -Message "Catalog item '$($step.item)' is not available to you (or not valid: Admin > Catalog)." }
    return [ordered]@{
        item = (ConvertTo-PortalPublicItem -Item $item)
        presets = (Get-MgPresets -Wave $Wave -StepId $StepId)
        fixed = [ordered]@{ WaveId = $Wave.id; Site = [string]$Wave.target.site }
    }
}

function Get-MgPresets {
    <# Form values suggested from earlier facts (the user can change them). #>
    param($Wave, [string] $StepId)
    $p = [ordered]@{}
    $pre = Get-PortalMigrationFacts -Wave $Wave -Step 'preflight'
    $vms = if ($pre) { @(Get-MgVal $pre 'vms' @()) } else { @() }
    switch ($StepId) {
        'preflight' {
            $no = @($vms | Where-Object { -not (Get-MgVal $_ 'guestAccess' $true) } | ForEach-Object { $_.name })
            if ($no.Count) { $p['NoGuestAccess'] = ($no -join "`n") }
        }
        'network-mode' {
            $lines = foreach ($v in $vms | Where-Object { $_.family -eq 'windows' -and (Get-MgVal $_ 'guestAccess' $true) }) {
                $dhcp = @(@(Get-MgVal $v 'adapters' @()) | Where-Object { (Get-MgVal $_ 'dhcp' $null) -eq $true })
                $stat = @(@(Get-MgVal $v 'adapters' @()) | Where-Object { (Get-MgVal $_ 'dhcp' $null) -eq $false })
                $mode = if ($dhcp.Count -and -not $stat.Count) { 'Keep' } else { 'Keep' }
                "# $($v.name): $($dhcp.Count) DHCP / $($stat.Count) static adapter(s)`n$($v.name)=$mode"
            }
            if ($lines) { $p['Changes'] = ("# One line per VM: NAME=Keep | Freeze (DHCP -> static now) | DhcpAtNextBoot (static -> DHCP at the first boot after the move)`n" + ($lines -join "`n")) }
        }
        'reip' {
            $lines = foreach ($v in $vms) {
                foreach ($a in @(Get-MgVal $v 'adapters' @()) | Where-Object { (Get-MgVal $_ 'dhcp' $null) -eq $false -and (Get-MgVal $_ 'ip' '') }) {
                    "# $($v.name) $($a.mac) now $($a.ip)/$($a.prefix) gw $($a.gateway) dns $(@($a.dns) -join ',')`n#$($v.name);$($a.mac);$($a.ip)/$($a.prefix);$($a.gateway);$(@($a.dns) -join ',')"
                }
            }
            $p['Changes'] = "# Uncomment and edit one line per adapter to change: VM;MAC;NEW-IP/PREFIX;GATEWAY;DNS1,DNS2`n# (an empty gateway / DNS removes it; 'keep' keeps the current value)`n" + (@($lines) -join "`n")
        }
    }
    return $p
}

function New-PortalMigrationStepRequest {
    <#
    .SYNOPSIS Runs one step of a wave: gating, fixed inputs (WaveId, Site, DryRun), validation, request, link.
    .PARAMETER Mode  Run | Validate (dry run: every check, no change).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $WaveId,
        [Parameter(Mandatory)] [string] $StepId,
        [ValidateSet('Run', 'Validate')] [string] $Mode = 'Run',
        [System.Collections.IDictionary] $Inputs = @{},
        [Parameter(Mandatory)] $User,
        [System.Collections.IDictionary] $Authorization
    )
    $step = Get-PortalMigrationStep -Id $StepId
    if (-not $step.item) { New-MgError -Status 409 -Message 'The wave definition is edited, not run.' }
    $created = Invoke-PortalLock -Name "wave-$WaveId-run" -ScriptBlock {
        $w = Get-PortalMigrationWave -Id $WaveId
        if (-not $w) { New-MgError -Status 404 -Message "Wave $WaveId not found." }
        Assert-PortalMigrationWaveAccess -Wave $w -User $User
        $why = Get-MgGateReason -Wave $w -StepId $StepId -Cache @{} -States @{}
        if ($why) { New-MgError -Status 409 -Message $why }
        $item = Get-PortalCatalogItem -Id $step.item
        if (-not $item -or -not (Test-PortalItemAccess -Item $item -User $User)) { New-MgError -Status 404 -Message "Catalog item '$($step.item)' is not available (Admin > Catalog)." }
        $values = [ordered]@{}
        foreach ($k in $Inputs.Keys) { if ($k -notin 'WaveId', 'Site', 'DryRun') { $values[$k] = $Inputs[$k] } }
        $values['WaveId'] = $w.id
        $values['Site'] = [string]$w.target.site
        $values['DryRun'] = ($Mode -eq 'Validate')
        $check = Test-PortalRequestInput -Item $item -Submitted $values
        if (-not $check.valid) { New-MgError -Status 422 -Message 'Please correct the highlighted fields.' -Fields $check.errors }
        $req = New-PortalRequest -Item $item -Values $check.values -User $User -Authorization $Authorization
        $null = Update-PortalRequest -Id $req.id -Mutate { param($r) $r['target'] = "$($w.name) ($($w.id))"; $r['migration'] = [ordered]@{ waveId = $w.id; step = $StepId; mode = $Mode } }
        $null = Update-PortalMigrationWave -Id $w.id -Mutate {
            param($x)
            if (-not $x.steps.Contains($StepId)) { $x.steps[$StepId] = [ordered]@{ runs = @() } }
            $x.steps[$StepId].runs = @(@($x.steps[$StepId].runs) + , ([ordered]@{ requestId = $req.id; mode = $Mode; at = (Get-PortalTimestamp); by = $User.username; defVersion = [int]$x.defVersion }))
            if ($x.steps[$StepId].Contains('skipped')) { $x.steps[$StepId].Remove('skipped') }
            $x.history += , ([ordered]@{ ts = (Get-PortalTimestamp); actor = $User.username; action = "step:$StepId"; note = "$Mode $($req.id) ($($req.status))" })
        }
        $req
    }
    Write-PortalAudit -Actor $User.username -Action 'migration.step.run' -Target $WaveId -Details @{ step = $StepId; mode = $Mode; request = $created.id }
    return $created
}

function Set-PortalMigrationStepSkip {
    <# Marks an optional step as not needed (or clears the mark). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $WaveId, [Parameter(Mandatory)] [string] $StepId, [string] $Reason, [switch] $Clear, [Parameter(Mandatory)] $User)
    $step = Get-PortalMigrationStep -Id $StepId
    if (-not $step.optional -or (Get-MgVal $step 'recovery' $false)) { New-MgError -Status 409 -Message "'$($step.title)' cannot be skipped." }
    $w = Get-PortalMigrationWave -Id $WaveId
    if (-not $w) { New-MgError -Status 404 -Message "Wave $WaveId not found." }
    Assert-PortalMigrationWaveAccess -Wave $w -User $User
    if ($w.status -notin 'Open', 'CutOver') { New-MgError -Status 409 -Message "The wave is $($w.status)." }
    $s = Get-MgStepState -Wave $w -StepId $StepId -Cache @{}
    if ($s.state -eq 'active') { New-MgError -Status 409 -Message 'The step is running.' }
    if (-not $Clear -and -not "$Reason".Trim()) { New-MgError -Status 422 -Message 'Say why the step is not needed.' }
    $saved = Update-PortalMigrationWave -Id $WaveId -Mutate {
        param($x)
        if (-not $x.steps.Contains($StepId)) { $x.steps[$StepId] = [ordered]@{ runs = @() } }
        if ($Clear) { if ($x.steps[$StepId].Contains('skipped')) { $x.steps[$StepId].Remove('skipped') } }
        else { $x.steps[$StepId]['skipped'] = [ordered]@{ by = $User.username; at = (Get-PortalTimestamp); reason = "$Reason".Trim() } }
        $x.history += , ([ordered]@{ ts = (Get-PortalTimestamp); actor = $User.username; action = $(if ($Clear) { "unskip:$StepId" } else { "skip:$StepId" }); note = "$Reason" })
    }
    Write-PortalAudit -Actor $User.username -Action $(if ($Clear) { 'migration.step.unskip' } else { 'migration.step.skip' }) -Target $WaveId -Details @{ step = $StepId; reason = "$Reason" }
    return $saved
}

#endregion

Export-ModuleMember -Function Get-PortalMigrationSteps, Get-PortalMigrationStep, Get-PortalMigrationDefaults, Get-PortalMigrationSettings, Test-PortalMigrationSettings,
    Set-PortalMigrationSettings, ConvertFrom-PortalMigrationVmList, Get-PortalMigrationWave, Get-PortalMigrationWaveList, Update-PortalMigrationWave,
    New-PortalMigrationWave, Set-PortalMigrationWaveDefinition, Set-PortalMigrationWaveStatus, Set-PortalMigrationFacts, Get-PortalMigrationFacts,
    Get-PortalMigrationWaveView, Get-PortalMigrationWaveStatus, Test-PortalMigrationAccess, Assert-PortalMigrationWaveAccess, Get-PortalMigrationStepForm, New-PortalMigrationStepRequest,
    Set-PortalMigrationStepSkip, Get-PortalMigrationVeeamDiscovery, Set-PortalMigrationVeeamCredential, Get-PortalMigrationVeeamSuggestion,
    Set-PortalMigrationVeeamAutoFill, Invoke-PortalMigrationVeeamDiscovery, Connect-PortalMigrationVeeam, Get-PortalMigrationVeeamView
