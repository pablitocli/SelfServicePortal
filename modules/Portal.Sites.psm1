#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Sites - vCenter connection management for the Admin UI (settings, credentials, connection test).
.DESCRIPTION
    Service-account credentials entered in the portal are stored in the portal vault (Portal.Vault, entry
    vcenter-<site>, system scope). Sites still using a legacy CliXml file or a SecretManagement vault keep working;
    saving a credential from the UI moves the site to the portal vault.
#>

Set-StrictMode -Version Latest

function Get-SiteVal {
    param($Table, [string] $Key, $Default = $null)
    if ($Table -is [System.Collections.IDictionary] -and $Table.Contains($Key) -and $null -ne $Table[$Key]) { return $Table[$Key] }
    return $Default
}

function Update-PortalConfig {
    <# Locked read-modify-write of portal.config.json (keeps a timestamped backup). #>
    param([Parameter(Mandatory)] [scriptblock] $Mutate)
    $path = Get-PortalPath -Name Config
    Invoke-PortalLock -Name 'config' -ScriptBlock {
        $cfg = Read-PortalJson -Path $path
        & $Mutate $cfg
        $bak = Join-Path (Split-Path -Parent $path) ('_backup/portal.config.{0:yyyyMMddHHmmss}.json' -f (Get-Date))
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $bak) -Force
        Copy-Item -LiteralPath $path -Destination $bak
        Write-PortalJson -Path $path -Value $cfg
    } | Out-Null
}

function Get-PortalSiteView {
    <# Site list for the Admin UI (no secrets). #>
    [CmdletBinding()] param()
    $invDir = Get-PortalPath -Name Inventory
    foreach ($s in Get-PortalSite) {
        $cred = Get-SiteVal $s 'credential' @{}
        $type = Get-SiteVal $cred 'type' ''
        $configured = switch ($type) {
            'CliXml' {
                $p = [string](Get-SiteVal $cred 'path' '')
                if ($p -and -not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path (Get-PortalRoot) $p }
                [bool]($p -and (Test-Path -LiteralPath $p))
            }
            'Vault'            { [bool](Get-PortalVaultEntry -Id ([string](Get-SiteVal $cred 'id' ''))) }
            'SecretManagement' { $false }   # vault reference only; cannot be verified without reading the secret
            default { $false }
        }
        $defaults = Get-SiteVal $s 'defaults' @{}
        [ordered]@{
            code                     = $s.code
            name                     = Get-SiteVal $s 'name' $s.code
            enabled                  = [bool](Get-SiteVal $s 'enabled' $false)
            vcenter                  = Get-SiteVal $s 'vcenter' ''
            invalidCertificateAction = Get-SiteVal $s 'invalidCertificateAction' 'Ignore'
            catalogValues            = Get-SiteVal $s 'catalogValues' ([ordered]@{})
            credential               = [ordered]@{
                type       = $type
                configured = $configured
                username   = $(if ($type -eq 'Vault') { $ve = Get-PortalVaultEntry -Id ([string](Get-SiteVal $cred 'id' '')); if ($ve) { $ve.username } else { '' } } else { Get-SiteVal $cred 'username' '' })
                vaultId    = Get-SiteVal $cred 'id' ''
                updatedAt  = Get-SiteVal $cred 'updatedAt' $null
                vault      = Get-SiteVal $cred 'vault' ''
                secret     = Get-SiteVal $cred 'secret' ''
            }
            workloadClusters         = Get-SiteVal $defaults 'workloadClusters' ([ordered]@{ App = ''; DB = '' })
            vmFolder                 = Get-SiteVal $defaults 'vmFolder' ''
            dnsDomain                = Get-SiteVal $defaults 'dnsDomain' ''
            dnsServers               = @(Get-SiteVal $defaults 'dnsServers' @())
            allowedClusters          = @(Get-SiteVal $defaults 'allowedClusters' @())
            portgroupFilter          = [string](Get-SiteVal $defaults 'portgroupFilter' '.*')
            minDatastoreFreePercent  = Get-SiteVal $defaults 'minDatastoreFreePercent' $null
            lastTest                 = Read-PortalJson -Path (Join-Path $invDir "$($s.code).conn.json")
            discovery                = (Get-PortalSiteDiscoveryView -Site $s)
            aria                     = (Get-PortalSiteAriaView -Site $s)
        }
    }
}

function Get-PortalSiteAriaView {
    <# Aria Operations connection of a site for the Admin UI (no secrets) + last test / synced report definitions. #>
    param([Parameter(Mandatory)] $Site)
    $a = Get-SiteVal $Site 'aria' ([ordered]@{})
    $cred = Get-SiteVal $a 'credential' @{}
    $ve = $null
    $cid = [string](Get-SiteVal $cred 'id' '')
    if ($cid) { $ve = Get-PortalVaultEntry -Id $cid }
    [ordered]@{
        enabled                  = [bool](Get-SiteVal $a 'enabled' $false)
        endpoint                 = [string](Get-SiteVal $a 'endpoint' '')
        authSource               = [string](Get-SiteVal $a 'authSource' 'local')
        invalidCertificateAction = [string](Get-SiteVal $a 'invalidCertificateAction' 'Ignore')
        useSystemProxy           = [bool](Get-SiteVal $a 'useSystemProxy' $false)
        objectUrlTemplate        = [string](Get-SiteVal $a 'objectUrlTemplate' '')
        reports                  = @(Get-SiteVal $a 'reports' @())
        credential               = [ordered]@{ configured = [bool]$ve; username = $(if ($ve) { $ve.username } else { '' }); updatedAt = Get-SiteVal $cred 'updatedAt' $null }
        lastTest                 = Read-PortalJson -Path (Join-Path (Get-PortalPath -Name Inventory) "$($Site.code).aria.json")
    }
}

function New-PortalAriaDefaults {
    param([string] $Code)
    [ordered]@{ enabled = $false; endpoint = ''; authSource = 'local'; credential = [ordered]@{ type = 'Vault'; id = "aria-$($Code.ToLower())" }
                invalidCertificateAction = 'Ignore'; useSystemProxy = $false; objectUrlTemplate = ''; reports = @() }
}

function Set-PortalSiteSettings {
    <#
    .SYNOPSIS Creates or updates a site (vCenter endpoint, App/DB clusters, defaults).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Code,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [switch] $New,
        [Parameter(Mandatory)] [string] $Actor
    )
    $Code = $Code.ToUpperInvariant()
    if ($Code -notmatch '^[A-Z0-9]{2,8}$') { throw 'Site code must be 2-8 letters/digits.' }
    $vc = [string](Get-SiteVal $Settings 'vcenter' '')
    if ($vc -and $vc -notmatch '^[A-Za-z0-9.-]+$') { throw 'vCenter must be a host name or IP address.' }
    $cert = [string](Get-SiteVal $Settings 'invalidCertificateAction' '')
    if ($cert -and @('Fail', 'Warn', 'Ignore', 'Prompt') -notcontains $cert) { throw 'invalidCertificateAction must be Fail, Warn or Ignore.' }

    Update-PortalConfig -Mutate {
        param($cfg)
        $site = @($cfg.sites) | Where-Object { $_.code -eq $Code } | Select-Object -First 1
        if ($New -and $site) { throw "Site $Code already exists." }
        if (-not $site) {
            if (-not $vc) { throw 'vCenter is required for a new site.' }
            $cv = [ordered]@{}
            if ($cfg.Contains('catalog') -and $cfg.catalog.Contains('siteValues')) { foreach ($sv in @($cfg.catalog.siteValues)) { $cv[$sv.key] = [string]$sv.default } }
            $site = [ordered]@{ code = $Code; name = $Code; enabled = $false; vcenter = $vc; catalogValues = $cv; aria = (New-PortalAriaDefaults -Code $Code)
                                credential = [ordered]@{ type = 'Vault'; id = "vcenter-$($Code.ToLower())" }
                                defaults = [ordered]@{ vmFolder = 'Portal-Provisioned'; dnsDomain = ''; dnsServers = @(); minDatastoreFreePercent = 15
                                                       allowedClusters = @(); portgroupFilter = '.*'; workloadClusters = [ordered]@{ App = ''; DB = '' } } }
            $cfg.sites = @($cfg.sites) + $site
        }
        if ($Settings.Contains('name') -and $Settings.name)       { $site.name = [string]$Settings.name }
        if ($vc)                                                   { $site.vcenter = $vc }
        if ($Settings.Contains('enabled'))                         { $site.enabled = [bool]$Settings.enabled }
        if ($cert)                                                 { $site['invalidCertificateAction'] = $cert }
        if (-not $site.Contains('defaults')) { $site['defaults'] = [ordered]@{} }
        $d = $site.defaults
        if ($Settings.Contains('workloadClusters')) {
            $wc = [ordered]@{}
            foreach ($k in $Settings.workloadClusters.Keys) { $wc[$k] = [string]$Settings.workloadClusters[$k] }
            $d['workloadClusters'] = $wc
            # Keep the cluster allow-list aligned with the workload mapping.
            $d['allowedClusters'] = @($wc.Values | Where-Object { $_ } | Select-Object -Unique)
        }
        if ($Settings.Contains('catalogValues') -and $Settings.catalogValues -is [System.Collections.IDictionary]) {
            if (-not $site.Contains('catalogValues')) { $site['catalogValues'] = [ordered]@{} }
            $declared = @(@(if ($cfg.Contains('catalog')) { $cfg.catalog.siteValues }) | ForEach-Object { [string]$_.key })
            foreach ($k in $Settings.catalogValues.Keys) {
                if ($declared -notcontains $k) { throw "Unknown catalog value '$k' (declare it in configuration catalog.siteValues)." }
                $v = [string]$Settings.catalogValues[$k]
                if ($v.Length -gt 512 -or $v -match '[\x00-\x1f]') { throw "Catalog value '$k' is too long or contains control characters." }
                $site.catalogValues[$k] = $v.Trim()
            }
        }
        if ($Settings.Contains('aria') -and $Settings.aria -is [System.Collections.IDictionary]) {
            $in = $Settings.aria
            if (-not $site.Contains('aria')) { $site['aria'] = New-PortalAriaDefaults -Code $site.code }
            $a = $site.aria
            if ($in.Contains('endpoint')) {
                $ep = ([string]$in.endpoint).Trim() -replace '^https?://', '' -replace '/.*$', ''
                if ($ep -and $ep -notmatch '^[A-Za-z0-9.-]+(:\d{1,5})?$') { throw 'Aria Operations endpoint must be a host name (FQDN or IP).' }
                $a['endpoint'] = $ep
            }
            if ($in.Contains('authSource')) {
                $as = ([string]$in.authSource).Trim()
                if ($as.Length -gt 128 -or $as -match '[\x00-\x1f]') { throw 'Aria Operations auth source is invalid.' }
                $a['authSource'] = $(if ($as) { $as } else { 'local' })
            }
            if ($in.Contains('invalidCertificateAction')) {
                if (@('Ignore', 'Fail') -notcontains [string]$in.invalidCertificateAction) { throw 'Aria Operations certificate validation must be Ignore or Fail.' }
                $a['invalidCertificateAction'] = [string]$in.invalidCertificateAction
            }
            if ($in.Contains('useSystemProxy')) { $a['useSystemProxy'] = [bool]$in.useSystemProxy }
            if ($in.Contains('objectUrlTemplate')) {
                $t = ([string]$in.objectUrlTemplate).Trim()
                if ($t -and $t -notmatch '^https://[^\s"<>]+$') { throw 'Aria object link template must be an https:// URL ({endpoint} and {id} are replaced).' }
                $a['objectUrlTemplate'] = $t
            }
            if ($in.Contains('reports')) {
                $a['reports'] = @(@($in.reports) | ForEach-Object {
                    $rid = [string](Get-SiteVal $_ 'id' ''); $rn = [string](Get-SiteVal $_ 'name' '')
                    if ($rid -notmatch '^[A-Za-z0-9-]{1,64}$') { throw "Invalid Aria report definition id '$rid'." }
                    if (-not $rn -or $rn.Length -gt 200 -or $rn -match '[\x00-\x1f]') { throw 'Invalid Aria report definition name.' }
                    [ordered]@{ id = $rid; name = $rn; subject = @(@(Get-SiteVal $_ 'subject' @()) | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[A-Za-z0-9_]{1,64}$' }) }
                })
            }
            if ($in.Contains('enabled')) {
                if ([bool]$in.enabled -and -not $a.endpoint) { throw 'Set the Aria Operations endpoint before enabling it.' }
                $a['enabled'] = [bool]$in.enabled
            }
        }
        if ($Settings.Contains('allowedClusters')) {
            # Explicit allow-list (Advanced settings / discovery); the workload clusters are always part of it.
            $wcv = @(@(Get-SiteVal (Get-SiteVal $d 'workloadClusters' @{}) 'App' ''), @(Get-SiteVal (Get-SiteVal $d 'workloadClusters' @{}) 'DB' '')) | ForEach-Object { [string]$_ }
            $ac = @(@($Settings.allowedClusters) + $wcv | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
            foreach ($n in $ac) { if ($n.Length -gt 128 -or $n -match '[\x00-\x1f]') { throw 'Invalid cluster name in allowedClusters.' } }
            $d['allowedClusters'] = $ac
        }
        if ($Settings.Contains('portgroupFilter')) {
            $pf = ([string]$Settings.portgroupFilter).Trim()
            if (-not $pf) { $pf = '.*' }
            try { $null = [regex]::new($pf) } catch { throw 'Port group filter must be a valid regular expression.' }
            $d['portgroupFilter'] = $pf
        }
        if ($Settings.Contains('minDatastoreFreePercent') -and "$($Settings.minDatastoreFreePercent)" -ne '') {
            $mf = 0.0
            if (-not [double]::TryParse([string]$Settings.minDatastoreFreePercent, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$mf) -or $mf -lt 0 -or $mf -gt 90) { throw 'Minimum datastore free space must be a number between 0 and 90 (%).' }
            $d['minDatastoreFreePercent'] = $mf
        }
        if ($Settings.Contains('vmFolder'))   { $d['vmFolder']   = [string]$Settings.vmFolder }
        if ($Settings.Contains('dnsDomain'))  { $d['dnsDomain']  = [string]$Settings.dnsDomain }
        if ($Settings.Contains('dnsServers')) { $d['dnsServers'] = @($Settings.dnsServers | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
    }
    Write-PortalAudit -Actor $Actor -Action ($(if ($New) { 'site.create' } else { 'site.update' })) -Target $Code -Details @{ vcenter = $vc }
}

function Set-PortalSiteCredential {
    <# Stores the vCenter service credential in the portal vault (entry vcenter-<site>, system scope). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Code,
        [Parameter(Mandatory)] [string] $Username,
        [Parameter(Mandatory)] [string] $Password,
        [Parameter(Mandatory)] [string] $Actor
    )
    $site = Get-PortalSite -Code $Code
    if (-not $site) { throw "Site $Code not found." }
    if ($Username -notmatch '^[^\s]{1,128}$') { throw 'Invalid username.' }
    $id = "vcenter-$($site.code.ToLower())"
    Set-PortalVaultEntry -Id $id -Name "vCenter $($site.code) service account" -Type UsernamePassword -Username $Username -Secret $Password `
        -Target ([string]$site.vcenter) -Scope @{ system = $true } -Actor $Actor -New:(-not (Get-PortalVaultEntry -Id $id))
    Update-PortalConfig -Mutate {
        param($cfg)
        $s = @($cfg.sites) | Where-Object { $_.code -eq $site.code } | Select-Object -First 1
        $s['credential'] = [ordered]@{ type = 'Vault'; id = $id; updatedAt = (Get-PortalTimestamp) }
    }
    Write-PortalAudit -Actor $Actor -Action 'site.credential' -Target $site.code -Details @{ username = $Username }
}

function Set-PortalSiteAriaCredential {
    <# Stores the Aria Operations account of a site in the portal vault (entry aria-<site>, system scope). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Code,
        [Parameter(Mandatory)] [string] $Username,
        [Parameter(Mandatory)] [string] $Password,
        [Parameter(Mandatory)] [string] $Actor
    )
    $site = Get-PortalSite -Code $Code
    if (-not $site) { throw "Site $Code not found." }
    if ($Username -notmatch '^[^\s]{1,128}$') { throw 'Invalid Aria Operations username.' }
    $id = "aria-$($site.code.ToLower())"
    $target = [string](Get-SiteVal (Get-SiteVal $site 'aria' @{}) 'endpoint' '')
    Set-PortalVaultEntry -Id $id -Name "Aria Operations $($site.code) account" -Type UsernamePassword -Username $Username -Secret $Password `
        -Target $target -Scope @{ system = $true } -Actor $Actor -New:(-not (Get-PortalVaultEntry -Id $id))
    Update-PortalConfig -Mutate {
        param($cfg)
        $s = @($cfg.sites) | Where-Object { $_.code -eq $site.code } | Select-Object -First 1
        if (-not $s.Contains('aria')) { $s['aria'] = New-PortalAriaDefaults -Code $s.code }
        $s.aria['credential'] = [ordered]@{ type = 'Vault'; id = $id; updatedAt = (Get-PortalTimestamp) }
    }
    Write-PortalAudit -Actor $Actor -Action 'site.aria.credential' -Target $site.code -Details @{ username = $Username }
}

function Test-PortalSiteAria {
    <#
    .SYNOPSIS Runs automation/Test-AriaConnection.ps1 out-of-process; result (incl. report definitions) in data/inventory/<SITE>.aria.json.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Code, [int] $TimeoutSeconds = 90, [string] $Actor = 'system')
    $site = Get-PortalSite -Code $Code
    if (-not $site) { throw "Site $Code not found." }
    $cfg    = Get-PortalConfig
    $pwsh   = if ($cfg.jobs.pwshPath) { $cfg.jobs.pwshPath } else { 'pwsh' }
    $script = Join-Path (Get-PortalPath -Name Automation) 'Test-AriaConnection.ps1'
    $out    = Join-Path (Get-PortalPath -Name Inventory) "$($site.code).aria.json"
    $logBase = Join-Path (Get-PortalPath -Name JobLogs) "ariatest-$($site.code)"
    $env:SSP_PORTAL_ROOT = Get-PortalRoot
    $sp = @{ FilePath = $pwsh; PassThru = $true; RedirectStandardOutput = "$logBase.stdout.log"; RedirectStandardError = "$logBase.stderr.log"
             ArgumentList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-Site', $site.code) }
    if ($IsWindows) { $sp['WindowStyle'] = 'Hidden' }
    $proc = Start-Process @sp
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Write-PortalJson -Path $out -Value ([ordered]@{ ok = $false; testedAt = (Get-PortalTimestamp); reportDefinitions = @(); error = "Aria Operations test timed out after $TimeoutSeconds s (check DNS and firewall 443 to the endpoint)." })
    }
    $r = Read-PortalJson -Path $out
    if (-not $r) {
        $err = if (Test-Path "$logBase.stderr.log") { (Get-Content "$logBase.stderr.log" -Raw) } else { 'No result produced.' }
        $r = [ordered]@{ ok = $false; testedAt = (Get-PortalTimestamp); reportDefinitions = @(); error = "$err".Trim() }
    }
    Write-PortalAudit -Actor $Actor -Action 'site.aria.test' -Target $site.code -Details @{ ok = [bool]$r.ok }
    return $r
}

function Test-PortalSiteConnection {
    <#
    .SYNOPSIS Runs automation/Test-VCenterConnection.ps1 out-of-process (same identity as the job runners).
    .OUTPUTS  Result hashtable (also persisted to data/inventory/<SITE>.conn.json).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Code, [int] $TimeoutSeconds = 60, [string] $Actor = 'system')
    $site = Get-PortalSite -Code $Code
    if (-not $site) { throw "Site $Code not found." }
    $cfg    = Get-PortalConfig
    $pwsh   = if ($cfg.jobs.pwshPath) { $cfg.jobs.pwshPath } else { 'pwsh' }
    $script = Join-Path (Get-PortalPath -Name Automation) 'Test-VCenterConnection.ps1'
    $out    = Join-Path (Get-PortalPath -Name Inventory) "$($site.code).conn.json"
    $logBase = Join-Path (Get-PortalPath -Name JobLogs) "conntest-$($site.code)"
    $env:SSP_PORTAL_ROOT = Get-PortalRoot
    $sp = @{ FilePath = $pwsh; PassThru = $true; RedirectStandardOutput = "$logBase.stdout.log"; RedirectStandardError = "$logBase.stderr.log"
             ArgumentList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-Site', $site.code) }
    if ($IsWindows) { $sp['WindowStyle'] = 'Hidden' }
    $proc = Start-Process @sp
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        $r = [ordered]@{ ok = $false; testedAt = (Get-PortalTimestamp); error = "Connection test timed out after $TimeoutSeconds s (check DNS, firewall 443 to $($site.vcenter))." }
        Write-PortalJson -Path $out -Value $r
    }
    $r = Read-PortalJson -Path $out
    if (-not $r) {
        $err = if (Test-Path "$logBase.stderr.log") { (Get-Content "$logBase.stderr.log" -Raw) } else { 'No result produced.' }
        $r = [ordered]@{ ok = $false; testedAt = (Get-PortalTimestamp); error = "$err".Trim() }
    }
    Write-PortalAudit -Actor $Actor -Action 'site.test' -Target $site.code -Details @{ ok = [bool]$r.ok }
    return $r
}

#region Discovery (Connect a vCenter / Re-discover / Aria Operations discovery) ----------------------------------------

$script:DiscoveryLabels = [ordered]@{
    'name' = 'Display name'; 'defaults.vmFolder' = 'VM folder'; 'defaults.dnsDomain' = 'DNS domain'; 'defaults.dnsServers' = 'DNS servers'
    'defaults.allowedClusters' = 'Allowed clusters'; 'defaults.workloadClusters.App' = 'APP cluster'; 'defaults.workloadClusters.DB' = 'DB cluster'
    'defaults.portgroupFilter' = 'Port group filter'; 'defaults.minDatastoreFreePercent' = 'Minimum datastore free %'
    'aria.authSource' = 'Aria auth source'; 'aria.invalidCertificateAction' = 'Aria certificate validation'; 'aria.reports' = 'Aria report definitions offered'
}
# Values a site gets when it is created (or that the upgrade adds): treated as "not set" by a discovery.
$script:DiscoveryCreationDefaults = @{
    'defaults.vmFolder' = 'Portal-Provisioned'; 'defaults.portgroupFilter' = '.*'; 'defaults.minDatastoreFreePercent' = '15'
    'aria.authSource' = 'local'; 'aria.invalidCertificateAction' = 'Ignore'
}
# Filled only when not set; a different current value is a deliberate choice and is not reported.
$script:DiscoverySoftFields = @('defaults.portgroupFilter', 'defaults.minDatastoreFreePercent')

function Get-SitePathValue {
    param($Site, [string] $Path)
    $o = $Site
    foreach ($seg in $Path.Split('.')) { if ($o -isnot [System.Collections.IDictionary] -or -not $o.Contains($seg)) { return $null }; $o = $o[$seg] }
    return , $o
}

function Set-SitePathValue {
    param($Site, [string] $Path, $Value)
    $segs = $Path.Split('.'); $o = $Site
    for ($i = 0; $i -lt $segs.Count - 1; $i++) {
        if (-not $o.Contains($segs[$i]) -or $o[$segs[$i]] -isnot [System.Collections.IDictionary]) { $o[$segs[$i]] = [ordered]@{} }
        $o = $o[$segs[$i]]
    }
    $o[$segs[-1]] = $Value
}

function ConvertTo-DiscoveryText {
    <# Canonical text of a setting value (comparison and display): arrays joined, report definitions by name / id. #>
    param($Value, [switch] $Display)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return $Value.Trim() }
    if ($Value -is [System.Collections.IDictionary]) { return [string]$(if ($Display) { Get-SiteVal $Value 'name' (Get-SiteVal $Value 'id' '') } else { Get-SiteVal $Value 'id' (Get-SiteVal $Value 'name' '') }) }
    if ($Value -is [System.Collections.IEnumerable]) {
        $parts = @($Value | ForEach-Object { ConvertTo-DiscoveryText -Value $_ -Display:$Display } | Where-Object { $_ })
        if ($Display) { return ($parts -join ', ') }
        return (($parts | Sort-Object) -join '|')
    }
    if ($Value -is [double] -or $Value -is [decimal] -or $Value -is [single]) { return ([double]$Value).ToString([Globalization.CultureInfo]::InvariantCulture) }
    return ([string]$Value).Trim()
}

function Test-DiscoveryUnset {
    param([string] $Path, [string] $Text, [string] $Code)
    if (-not $Text -or $Text -like 'TBD-*') { return $true }
    if ($Path -eq 'name' -and $Text -eq $Code) { return $true }
    return ($script:DiscoveryCreationDefaults.ContainsKey($Path) -and $script:DiscoveryCreationDefaults[$Path] -eq $Text)
}

function Select-DiscoveryByName {
    <# Best entry of a list for a catalog value: most label words found in the name / guest OS, then the highest version number. #>
    param($Items, [string] $Hint)
    $stop = 'template', 'specification', 'customization', 'server', 'path', 'media', 'base', 'the'
    $words = @([regex]::Matches($Hint.ToLowerInvariant(), '[a-z]{3,}|\d{2,}') | ForEach-Object Value | Where-Object { $stop -notcontains $_ } | Select-Object -Unique)
    $scored = foreach ($i in @($Items)) {
        $text = ("$($i.name) $(Get-SiteVal $i 'guestOS' '') $(Get-SiteVal $i 'guestId' '')").ToLowerInvariant()
        $score = @($words | Where-Object { $text.Contains($_) }).Count
        $num = (@([regex]::Matches([string]$i.name, '\d{2,4}') | ForEach-Object { [int]$_.Value }) | Measure-Object -Maximum).Maximum
        [pscustomobject]@{ Item = $i; Score = $score; Num = [int]$num; Name = [string]$i.name }
    }
    $best = @($scored) | Sort-Object @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Num'; Descending = $true }, Name | Select-Object -First 1
    if ($best) { return $best.Item } return $null
}

function Get-PortalSiteDiscoveryProposal {
    <#
    .SYNOPSIS Maps a vCenter discovery (automation/Invoke-VCenterDiscovery.ps1) to site settings. Pure function (no I/O).
    .OUTPUTS  @{ fields = ordered @{ '<path>' = value }; notes = @() }   Paths: name, defaults.*, catalogValues.<key>.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Discovery, $SiteValues = @(), [string] $VCenter = '')
    $f = [ordered]@{}; $notes = [System.Collections.Generic.List[string]]::new()
    $dcs = @(Get-SiteVal $Discovery 'datacenters' @())
    $short = if ($VCenter -match '^\d+(\.\d+){3}$') { $VCenter } else { ($VCenter -split '\.')[0] }
    $f['name'] = $(if ($dcs.Count -eq 1) { [string]$dcs[0] } elseif ($short) { $short } else { '' })

    # Clusters: all allowed; APP / DB by name (APP|WEB|COMPUTE / DB|SQL|ORACLE), else the first non-management cluster.
    $clusters = @(@(Get-SiteVal $Discovery 'clusters' @()) | ForEach-Object { [string](Get-SiteVal $_ 'name' '') } | Where-Object { $_ })
    $mgmt = '(?i)MGMT|MANAGEMENT|EDGE|WITNESS'
    $db  = @($clusters | Where-Object { $_ -match '(?i)DB|SQL|ORACLE|ORA([-_ ]|$)' }) | Select-Object -First 1
    $app = @($clusters | Where-Object { $_ -match '(?i)APP|WEB|COMPUTE|WORKLOAD|WKLD' -and $_ -ne $db }) | Select-Object -First 1
    if (-not $app) { $app = @(@($clusters | Where-Object { $_ -ne $db -and $_ -notmatch $mgmt }) + @($clusters | Where-Object { $_ -ne $db }) + @($clusters)) | Select-Object -First 1 }
    if (-not $db -and $app) { $db = $app; if ($clusters.Count) { $notes.Add("No cluster name contains DB / SQL: database workloads use $app (change it in Advanced settings).") } }
    if (-not $clusters.Count) { $notes.Add('No cluster found: build items need at least one cluster.') }
    $f['defaults.allowedClusters'] = $clusters
    $f['defaults.workloadClusters.App'] = [string]$app
    $f['defaults.workloadClusters.DB'] = [string]$db

    # VM folder: an existing folder named like the portal, otherwise the suggested name (the portal never creates folders).
    $folders = @(@(Get-SiteVal $Discovery 'folders' @()) | ForEach-Object { [string](Get-SiteVal $_ 'name' '') } | Where-Object { $_ })
    $folder = @(@($folders | Where-Object { $_ -match '(?i)portal' }) + @($folders | Where-Object { $_ -match '(?i)provision|self.?service' })) | Select-Object -First 1
    if (-not $folder) { $folder = 'Portal-Provisioned'; $notes.Add("VM folder 'Portal-Provisioned' does not exist in vCenter: create it (the portal does not create folders) or pick an existing folder in Advanced settings.") }
    $f['defaults.vmFolder'] = [string]$folder

    # DNS from the hosts' network configuration (most common values first).
    $hosts = @(Get-SiteVal $Discovery 'hosts' @())
    $domain = @($hosts | ForEach-Object { [string](Get-SiteVal $_ 'dnsDomain' '') } | Where-Object { $_ } | Group-Object | Sort-Object Count -Descending | Select-Object -First 1 -ExpandProperty Name)
    $domain = if ($domain.Count) { [string]$domain[0] } else { '' }
    if (-not $domain) {
        $fqdn = @($hosts | ForEach-Object { [string](Get-SiteVal $_ 'name' '') } | Where-Object { $_ -match '^[^.]+\.[^.]+\.[^.]+' -and $_ -notmatch '^\d+(\.\d+){3}$' }) + @($(if ($VCenter -match '^[^.]+\.[^.]+\.[^.]+' -and $VCenter -notmatch '^\d+(\.\d+){3}$') { $VCenter }))
        $first = @($fqdn | Where-Object { $_ }) | Select-Object -First 1
        if ($first) { $domain = $first.Substring($first.IndexOf('.') + 1) }
    }
    $f['defaults.dnsDomain'] = $domain.ToLowerInvariant()
    $order = [System.Collections.Generic.List[string]]::new(); $count = @{}
    foreach ($h in $hosts) { foreach ($a in @(Get-SiteVal $h 'dnsServers' @())) { $a = [string]$a; if (-not $a) { continue }; if (-not $count.ContainsKey($a)) { $count[$a] = 0; $order.Add($a) }; $count[$a]++ } }
    $f['defaults.dnsServers'] = @($order | Sort-Object @{ Expression = { $count[$_] }; Descending = $true }, @{ Expression = { $order.IndexOf($_) } } | Select-Object -First 4)
    if (-not @($f['defaults.dnsServers']).Count) { $notes.Add('The hosts have no DNS servers configured: set them in Advanced settings.') }
    $f['defaults.portgroupFilter'] = '.*'
    $f['defaults.minDatastoreFreePercent'] = 15

    # Catalog values: templates by guest OS / name, customization specifications by OS type.
    $templates = @(Get-SiteVal $Discovery 'templates' @())
    $specs = @(Get-SiteVal $Discovery 'customizationSpecs' @())
    $linuxRx = '(?i)linux|rhel|centos|alma|rocky|ubuntu|debian|sles|suse|oracle|photon'
    foreach ($sv in @($SiteValues)) {
        $key = [string](Get-SiteVal $sv 'key' ''); if (-not $key) { continue }
        $hint = "$key $(Get-SiteVal $sv 'label' '')"
        $os = if ($hint -match '(?i)win') { 'windows' } elseif ($hint -match $linuxRx) { 'linux' } else { '' }
        if (-not $os) { continue }
        if ($key -match '(?i)template') {
            $cand = @($templates | Where-Object {
                $isWin = ([string](Get-SiteVal $_ 'guestId' '') -match '(?i)^win') -or ("$($_.name) $(Get-SiteVal $_ 'guestOS' '')" -match '(?i)windows|\bwin')
                if ($os -eq 'windows') { $isWin } else { -not $isWin -and ("$($_.name) $(Get-SiteVal $_ 'guestOS' '') $(Get-SiteVal $_ 'guestId' '')" -match $linuxRx) } })
            $pick = Select-DiscoveryByName -Items $cand -Hint $hint
            if ($pick) { $f["catalogValues.$key"] = [string]$pick.name } else { $notes.Add("No $os template found for catalog value '$key'.") }
        }
        elseif ($key -match '(?i)customizationspec|spec$') {
            $cand = @($specs | Where-Object { [string](Get-SiteVal $_ 'osType' '') -ieq $os })
            $pick = Select-DiscoveryByName -Items $cand -Hint $hint
            if ($pick) { $f["catalogValues.$key"] = [string]$pick.name } else { $notes.Add("No $os customization specification found for catalog value '$key'.") }
        }
    }
    return [ordered]@{ fields = $f; notes = @($notes) }
}

function Merge-PortalSiteDiscovery {
    <#
    .SYNOPSIS Applies discovered values to a site (config hashtable, modified in place) without overwriting manual edits.
    .DESCRIPTION
        Per field: filled (was empty, a TBD- placeholder or the creation default), updated (still equal to the value the
        previous discovery set), unchanged, notFound (nothing discovered), kept (changed by hand: NOT overwritten, the
        discovered value is reported) or overwritten (kept, but listed in -Overwrite). -Initial fills everything (new site).
        The values set by discovery are remembered in sites[].discovery.applied.
    .OUTPUTS  @(@{ field; label; current; discovered; action })
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Site, [Parameter(Mandatory)] [System.Collections.IDictionary] $Fields,
          [switch] $Initial, [string[]] $Overwrite = @())
    if (-not $Site.Contains('discovery') -or $Site.discovery -isnot [System.Collections.IDictionary]) { $Site['discovery'] = [ordered]@{} }
    if (-not $Site.discovery.Contains('applied') -or $Site.discovery.applied -isnot [System.Collections.IDictionary]) { $Site.discovery['applied'] = [ordered]@{} }
    $applied = $Site.discovery.applied
    $changes = [System.Collections.Generic.List[object]]::new()
    foreach ($path in @($Fields.Keys)) {
        $new = $Fields[$path]; $cur = Get-SitePathValue -Site $Site -Path $path
        $cn = ConvertTo-DiscoveryText $new; $cc = ConvertTo-DiscoveryText $cur
        $prev = if ($applied.Contains($path)) { ConvertTo-DiscoveryText $applied[$path] } else { $null }
        $unset = Test-DiscoveryUnset -Path $path -Text $cc -Code ([string]$Site.code)
        $action = if (-not $cn) { 'notFound' }
                  elseif ($cc -eq $cn) { 'unchanged' }
                  elseif ($Initial -or $unset) { 'filled' }
                  elseif ($script:DiscoverySoftFields -contains $path) { 'skip' }
                  elseif ($null -ne $prev -and $cc -eq $prev) { 'updated' }
                  elseif ($Overwrite -contains $path) { 'overwritten' }
                  else { 'kept' }
        if ($action -eq 'skip') { continue }
        if ($action -in 'filled', 'updated', 'overwritten') { Set-SitePathValue -Site $Site -Path $path -Value $new }
        if ($action -in 'filled', 'updated', 'overwritten', 'unchanged') { $applied[$path] = $new }
        $label = if ($script:DiscoveryLabels.Contains($path)) { $script:DiscoveryLabels[$path] } elseif ($path -like 'catalogValues.*') { "Catalog value $($path.Substring(14))" } else { $path }
        $changes.Add([ordered]@{ field = $path; label = $label; current = (ConvertTo-DiscoveryText $cur -Display); discovered = (ConvertTo-DiscoveryText $new -Display); action = $action })
    }
    return $changes.ToArray()
}

function Get-PortalDiscoverySummary {
    <# Compact summary of a vCenter discovery for the Admin page and the API (no host details). #>
    param($Discovery)
    if (-not $Discovery) { return $null }
    $d = $Discovery
    if (-not (Get-SiteVal $d 'ok' $false)) { return [ordered]@{ ok = $false; discoveredAt = Get-SiteVal $d 'discoveredAt' $null; error = Get-SiteVal $d 'error' '' } }
    $vc = Get-SiteVal $d 'vcenter' @{}
    $hosts = @(Get-SiteVal $d 'hosts' @()); $pgs = @(Get-SiteVal $d 'portgroups' @())
    [ordered]@{
        ok                 = $true
        discoveredAt       = Get-SiteVal $d 'discoveredAt' $null
        durationMs         = Get-SiteVal $d 'durationMs' $null
        vcenter            = [string](Get-SiteVal $vc 'name' '')
        version            = ('{0} build {1}' -f (Get-SiteVal $vc 'version' ''), (Get-SiteVal $vc 'build' '')).Trim()
        user               = [string](Get-SiteVal $vc 'user' '')
        certificateTrusted = Get-SiteVal $d 'certificateTrusted' $null
        datacenters        = @(Get-SiteVal $d 'datacenters' @())
        clusters           = @(@(Get-SiteVal $d 'clusters' @()) | ForEach-Object { [ordered]@{ name = $_.name; hosts = Get-SiteVal $_ 'hosts' 0; ha = [bool](Get-SiteVal $_ 'ha' $false); drs = [bool](Get-SiteVal $_ 'drs' $false) } })
        hostVersions       = @($hosts | ForEach-Object { [string](Get-SiteVal $_ 'version' '') } | Where-Object { $_ } | Sort-Object -Unique)
        ntpServers         = @($hosts | ForEach-Object { @(Get-SiteVal $_ 'ntpServers' @()) } | Where-Object { $_ } | Sort-Object -Unique)
        counts             = [ordered]@{
            hosts = $hosts.Count; datastores = @(Get-SiteVal $d 'datastores' @()).Count; datastoreClusters = @(Get-SiteVal $d 'datastoreClusters' @()).Count
            distributedPortgroups = @($pgs | Where-Object { $_.kind -eq 'Distributed' }).Count; standardPortgroups = @($pgs | Where-Object { $_.kind -eq 'Standard' }).Count
            vmFolders = @(Get-SiteVal $d 'folders' @()).Count; templates = @(Get-SiteVal $d 'templates' @()).Count
            customizationSpecs = @(Get-SiteVal $d 'customizationSpecs' @()).Count; contentLibraries = @(Get-SiteVal $d 'contentLibraries' @()).Count
        }
        templates          = @(@(Get-SiteVal $d 'templates' @()) | ForEach-Object { [ordered]@{ name = $_.name; guestOS = Get-SiteVal $_ 'guestOS' '' } })
        warnings           = @(Get-SiteVal $d 'warnings' @())
    }
}

function Get-PortalSiteDiscoveryView {
    <# Discovery state of a site for the Admin page: last vCenter / Aria discovery and the fields still at their discovered value. #>
    param([Parameter(Mandatory)] $Site)
    $inv = Get-PortalPath -Name Inventory
    $disc = Get-SiteVal $Site 'discovery' @{}
    $applied = Get-SiteVal $disc 'applied' @{}
    $last = $null
    try { $last = Get-PortalDiscoverySummary -Discovery (Read-PortalJson -Path (Join-Path $inv "$($Site.code).discovery.json")) } catch { $last = $null }
    [ordered]@{
        vcenterAt = Get-SiteVal $disc 'vcenterAt' $null
        ariaAt    = Get-SiteVal $disc 'ariaAt' $null
        fields    = @($applied.Keys | Where-Object { (ConvertTo-DiscoveryText (Get-SitePathValue -Site $Site -Path $_)) -eq (ConvertTo-DiscoveryText $applied[$_]) })
        last      = $last
    }
}

function Invoke-PortalSiteScript {
    <# Runs an automation script for a site out-of-process (service identity) and returns the JSON it wrote. #>
    param([Parameter(Mandatory)] [string] $Script, [Parameter(Mandatory)] [string] $Code, [Parameter(Mandatory)] [string] $OutFile,
          [Parameter(Mandatory)] [string] $LogName, [int] $TimeoutSeconds = 180, [string] $TimeoutHint = '')
    $cfg  = Get-PortalConfig
    $pwsh = if ($cfg.jobs.pwshPath) { $cfg.jobs.pwshPath } else { 'pwsh' }
    $logBase = Join-Path (Get-PortalPath -Name JobLogs) "$LogName-$Code"
    Remove-Item -LiteralPath $OutFile -ErrorAction SilentlyContinue
    $env:SSP_PORTAL_ROOT = Get-PortalRoot
    $sp = @{ FilePath = $pwsh; PassThru = $true; RedirectStandardOutput = "$logBase.stdout.log"; RedirectStandardError = "$logBase.stderr.log"
             ArgumentList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-Site', $Code) }
    if ($IsWindows) { $sp['WindowStyle'] = 'Hidden' }
    $proc = Start-Process @sp
    if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        Write-PortalJson -Path $OutFile -Value ([ordered]@{ ok = $false; discoveredAt = (Get-PortalTimestamp); error = "Discovery timed out after $TimeoutSeconds s$TimeoutHint." })
    }
    $r = Read-PortalJson -Path $OutFile
    if (-not $r) {
        $err = if (Test-Path "$logBase.stderr.log") { (Get-Content "$logBase.stderr.log" -Raw) } else { 'No result produced.' }
        $r = [ordered]@{ ok = $false; discoveredAt = (Get-PortalTimestamp); error = "$err".Trim() }
    }
    return $r
}

function Invoke-PortalSiteDiscovery {
    <#
    .SYNOPSIS Discovers the vCenter of a site (automation/Invoke-VCenterDiscovery.ps1, out-of-process) and fills its settings.
    .PARAMETER Initial    New site: every discovered value is applied (Connect a vCenter).
    .PARAMETER Overwrite  Fields (paths such as defaults.vmFolder) whose manual value may be replaced by the discovered one.
    .PARAMETER Name       Display name chosen by the user (kept; not treated as a discovered value).
    .PARAMETER Enable     Enable the site when the discovery succeeds.
    .OUTPUTS  @{ ok; code; name; vcenter; summary; changes[]; notes[]; warnings[]; error }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Code, [Parameter(Mandatory)] [string] $Actor, [switch] $Initial, [string[]] $Overwrite = @(),
          [string] $Name, [switch] $Enable, [string] $ScriptPath, [int] $TimeoutSeconds = 180)
    $site = Get-PortalSite -Code $Code.ToUpperInvariant()
    if (-not $site) { throw "Site $Code not found." }
    $script = if ($ScriptPath) { $ScriptPath } else { Join-Path (Get-PortalPath -Name Automation) 'Invoke-VCenterDiscovery.ps1' }
    $out = Join-Path (Get-PortalPath -Name Inventory) "$($site.code).discovery.json"
    $d = Invoke-PortalSiteScript -Script $script -Code $site.code -OutFile $out -LogName 'discovery' -TimeoutSeconds $TimeoutSeconds -TimeoutHint " (check DNS, firewall 443 to $($site.vcenter))"
    if (-not (Get-SiteVal $d 'ok' $false)) {
        Write-PortalAudit -Actor $Actor -Action 'site.discover' -Target $site.code -Details @{ ok = $false; initial = [bool]$Initial }
        return [ordered]@{ ok = $false; code = $site.code; vcenter = $site.vcenter; discoveredAt = (Get-SiteVal $d 'discoveredAt' (Get-PortalTimestamp)); error = [string](Get-SiteVal $d 'error' 'Discovery failed.') }
    }
    $cat = (Get-PortalConfig)['catalog']
    $defs = @(if ($cat -and $cat.Contains('siteValues')) { $cat.siteValues })
    $p = Get-PortalSiteDiscoveryProposal -Discovery $d -SiteValues $defs -VCenter ([string]$site.vcenter)
    $fields = $p.fields
    if ($Name) { $fields.Remove('name') }
    $valid = @($fields.Keys)
    $res = @{ changes = @() }
    Update-PortalConfig -Mutate {
        param($cfg)
        $s = @($cfg.sites) | Where-Object { $_.code -eq $site.code } | Select-Object -First 1
        $res.changes = @(Merge-PortalSiteDiscovery -Site $s -Fields $fields -Initial:$Initial -Overwrite @($Overwrite | Where-Object { $valid -contains $_ }))
        if ($Name) { $s['name'] = $Name.Trim() }
        $s.discovery['vcenterAt'] = $d.discoveredAt
        if ($Enable) { $s['enabled'] = $true }
    }
    # The connection result written by the discovery: add the workload cluster checks (same as Test connection).
    $connPath = Join-Path (Get-PortalPath -Name Inventory) "$($site.code).conn.json"
    $conn = Read-PortalJson -Path $connPath
    $site = Get-PortalSite -Code $site.code
    if ($conn) {
        $names = @($conn['clusters'])
        $wc = [ordered]@{}; foreach ($k in $site.defaults.workloadClusters.Keys) { $c = $site.defaults.workloadClusters[$k]; $wc[$k] = [ordered]@{ cluster = $c; found = [bool]($c -and $names -contains $c) } }
        $conn['workloadClusters'] = $wc
        Write-PortalJson -Path $connPath -Value $conn
    }
    $changes = @($res.changes)
    Write-PortalAudit -Actor $Actor -Action 'site.discover' -Target $site.code -Details @{
        ok = $true; initial = [bool]$Initial; filled = @($changes | Where-Object { $_.action -in 'filled', 'updated', 'overwritten' } | ForEach-Object { $_.field })
        kept = @($changes | Where-Object { $_.action -eq 'kept' } | ForEach-Object { $_.field }) }
    return [ordered]@{
        ok = $true; code = $site.code; name = $site.name; vcenter = $site.vcenter; enabled = [bool]$site.enabled
        summary = (Get-PortalDiscoverySummary -Discovery $d); changes = $changes; notes = @($p.notes); warnings = @(Get-SiteVal $d 'warnings' @()); error = $null
    }
}

function New-PortalSiteCode {
    <# Site code proposed from a vCenter address: vcenter-dal-01.corp -> DAL01, vc01 -> VC01, 10.1.2.3 -> VC3. #>
    param([Parameter(Mandatory)] [string] $Address, [string[]] $Existing = @())
    if ($Address -match '^\d+(\.\d+){3}$') { $base = 'VC' + $Address.Split('.')[-1] }
    else {
        $label = $Address.Split('.')[0]
        $rest = ($label -replace '(?i)^(vcenter|vcsa|vcs|vc)', '') -replace '[^A-Za-z0-9]', ''
        $base = if ($rest -match '[A-Za-z]' -and $rest.Length -ge 2) { $rest } elseif ($rest -match '^\d+$') { "VC$rest" } else { $label -replace '[^A-Za-z0-9]', '' }
    }
    $base = $base.ToUpperInvariant(); if ($base.Length -gt 8) { $base = $base.Substring(0, 8) }
    if ($base.Length -lt 2) { $base = "VC$base" }
    $code = $base; $n = 2
    while ($Existing -contains $code -and $n -lt 100) { $code = $base.Substring(0, [math]::Min($base.Length, 8 - "$n".Length)) + $n; $n++ }
    return $code
}

function Test-PortalSitePlaceholder {
    <# A site that was never connected (disabled, no stored credential, never discovered): "Connect a vCenter" may take it over. #>
    param([Parameter(Mandatory)] $Site)
    if ([bool](Get-SiteVal $Site 'enabled' $false) -or (Get-SiteVal $Site 'discovery' $null)) { return $false }
    $c = Get-SiteVal $Site 'credential' @{}
    $t = [string](Get-SiteVal $c 'type' '')
    if ($t -and $t -ne 'Vault') { return $false }
    if ($t -eq 'Vault' -and (Get-PortalVaultEntry -Id ([string](Get-SiteVal $c 'id' '')))) { return $false }
    $conn = Read-PortalJson -Path (Join-Path (Get-PortalPath -Name Inventory) "$($Site.code).conn.json")
    return -not ($conn -and $conn['ok'])
}

function Connect-PortalVCenter {
    <#
    .SYNOPSIS "Connect a vCenter": address + account only. Creates the site, stores the credential in the vault, discovers and fills it.
    .DESCRIPTION
        The site code is the one given, or one derived from the host name (New-PortalSiteCode); the display name is the one
        given, or the datacenter name. A site that exists but was never connected (Test-PortalSitePlaceholder, e.g. the
        example sites of a fresh installation) is taken over. When the discovery fails, the site and the stored credential
        are removed again (a taken-over site is restored), so the user can simply retry.
    .OUTPUTS  Invoke-PortalSiteDiscovery result + created / adopted / rolledBack.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Address, [Parameter(Mandatory)] [string] $Username, [Parameter(Mandatory)] [string] $Password,
          [string] $Code, [string] $Name, [Parameter(Mandatory)] [string] $Actor, [string] $ScriptPath, [int] $TimeoutSeconds = 180)
    $addr = $Address.Trim() -replace '^https?://', '' -replace '[:/].*$', ''
    if ($addr -notmatch '^[A-Za-z0-9.-]{1,253}$') { throw 'vCenter must be a host name or IP address.' }
    if ($Username -notmatch '^[^\s]{1,128}$') { throw 'Invalid username.' }
    if ($Name -and ($Name.Length -gt 128 -or $Name -match '[\x00-\x1f<>]')) { throw 'Invalid display name.' }
    $sites = @(Get-PortalSite)
    $other = $sites | Where-Object { [string]$_.vcenter -ieq $addr -and -not (Test-PortalSitePlaceholder -Site $_) } | Select-Object -First 1
    if ($other) { throw "vCenter $addr is already connected as site $($other.code). Use Re-discover on its card." }
    if ($Code) { $Code = $Code.Trim().ToUpperInvariant() }
    else { $Code = New-PortalSiteCode -Address $addr -Existing @($sites | Where-Object { -not (Test-PortalSitePlaceholder -Site $_) } | ForEach-Object { [string]$_.code }) }
    if ($Code -notmatch '^[A-Z0-9]{2,8}$') { throw 'Site code must be 2-8 letters/digits.' }
    $prev = $sites | Where-Object { $_.code -eq $Code } | Select-Object -First 1
    $adopt = [bool]$prev
    if ($prev -and -not (Test-PortalSitePlaceholder -Site $prev)) { throw "Site $Code already exists. Use Re-discover on its card, or choose another site code." }
    $snapshot = if ($prev) { ($prev | ConvertTo-Json -Depth 32 | ConvertFrom-Json -AsHashtable -Depth 32) } else { $null }

    $index = [array]::IndexOf(@($sites | ForEach-Object { [string]$_.code }), $Code)
    $rollback = {
        # Remove the site first (the vault entry is still referenced by it), then the credential, then restore a taken-over site.
        Update-PortalConfig -Mutate { param($cfg) $cfg.sites = @(@($cfg.sites) | Where-Object { $_.code -ne $Code }) }
        $vid = "vcenter-$($Code.ToLower())"
        if ((Get-PortalVaultEntry -Id $vid) -and -not @(Get-PortalVaultReference -Id $vid).Count) { Remove-PortalVaultEntry -Id $vid -Actor $Actor }
        if ($snapshot) {
            Update-PortalConfig -Mutate {
                param($cfg)
                $list = [System.Collections.Generic.List[object]]::new(); foreach ($x in @($cfg.sites)) { $list.Add($x) }
                $list.Insert([math]::Max(0, [math]::Min($index, $list.Count)), $snapshot)
                $cfg.sites = $list.ToArray()
            }
        }
    }
    try {
        if ($adopt) { Set-PortalSiteSettings -Code $Code -Settings @{ vcenter = $addr } -Actor $Actor }
        else { Set-PortalSiteSettings -Code $Code -Settings @{ vcenter = $addr } -New -Actor $Actor }
        Set-PortalSiteCredential -Code $Code -Username $Username -Password $Password -Actor $Actor
    }
    catch { & $rollback; throw }
    try { $r = Invoke-PortalSiteDiscovery -Code $Code -Actor $Actor -Initial -Name $Name -Enable -ScriptPath $ScriptPath -TimeoutSeconds $TimeoutSeconds }
    catch { $r = [ordered]@{ ok = $false; code = $Code; vcenter = $addr; error = $_.Exception.Message } }
    $r['created'] = -not $adopt; $r['adopted'] = $adopt; $r['rolledBack'] = $false
    if (-not $r.ok) {
        & $rollback
        $r['rolledBack'] = $true
        Remove-Item -LiteralPath (Join-Path (Get-PortalPath -Name Inventory) "$Code.conn.json") -ErrorAction SilentlyContinue
    }
    Write-PortalAudit -Actor $Actor -Action 'site.connect' -Target $Code -Details @{ vcenter = $addr; username = $Username; ok = [bool]$r.ok; adopted = $adopt }
    return $r
}

function Invoke-PortalSiteAriaDiscovery {
    <#
    .SYNOPSIS Aria Operations of a site from endpoint + account only: stores them, discovers (automation/Invoke-AriaDiscovery.ps1)
              and sets the auth source, certificate validation and offered report definitions; enables Aria when it succeeds.
    .PARAMETER Overwrite  Fields (aria.authSource, aria.invalidCertificateAction, aria.reports) whose manual value may be replaced.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Code, [Parameter(Mandatory)] [string] $Actor, [string] $Endpoint, [string] $Username, [string] $Password,
          [string[]] $Overwrite = @(), [string] $ScriptPath, [int] $TimeoutSeconds = 120)
    $site = Get-PortalSite -Code $Code.ToUpperInvariant()
    if (-not $site) { throw "Site $Code not found." }
    if ($Endpoint) { Set-PortalSiteSettings -Code $site.code -Settings @{ aria = @{ endpoint = $Endpoint } } -Actor $Actor }
    if ($Username -or $Password) {
        if (-not ($Username -and $Password)) { throw 'Enter both the Aria Operations account and its password.' }
        Set-PortalSiteAriaCredential -Code $site.code -Username $Username -Password $Password -Actor $Actor
    }
    $site = Get-PortalSite -Code $site.code
    $a = Get-SiteVal $site 'aria' @{}
    if (-not [string](Get-SiteVal $a 'endpoint' '')) { throw 'Enter the Aria Operations endpoint.' }
    if (-not (Get-PortalVaultEntry -Id ([string](Get-SiteVal (Get-SiteVal $a 'credential' @{}) 'id' '')))) { throw 'Enter the Aria Operations account and password.' }
    $script = if ($ScriptPath) { $ScriptPath } else { Join-Path (Get-PortalPath -Name Automation) 'Invoke-AriaDiscovery.ps1' }
    $out = Join-Path (Get-PortalPath -Name Inventory) "$($site.code).aria.discovery.json"
    $d = Invoke-PortalSiteScript -Script $script -Code $site.code -OutFile $out -LogName 'ariadiscovery' -TimeoutSeconds $TimeoutSeconds -TimeoutHint ' (check DNS and firewall 443 to the endpoint)'
    if (-not (Get-SiteVal $d 'ok' $false)) {
        Write-PortalAudit -Actor $Actor -Action 'site.aria.discover' -Target $site.code -Details @{ ok = $false }
        return [ordered]@{ ok = $false; code = $site.code; endpoint = $a.endpoint; discoveredAt = (Get-SiteVal $d 'discoveredAt' (Get-PortalTimestamp)); error = [string](Get-SiteVal $d 'error' 'Discovery failed.') }
    }
    $reports = @(@(Get-SiteVal $d 'proposedReports' @()) | Where-Object { [string](Get-SiteVal $_ 'id' '') -match '^[A-Za-z0-9-]{1,64}$' -and [string](Get-SiteVal $_ 'name' '') } | ForEach-Object {
        [ordered]@{ id = [string]$_.id; name = ([string]$_.name).Substring(0, [math]::Min(200, ([string]$_.name).Length)); subject = @(@(Get-SiteVal $_ 'subject' @()) | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[A-Za-z0-9_]{1,64}$' }) } })
    $fields = [ordered]@{ 'aria.authSource' = [string](Get-SiteVal $d 'authSource' 'local'); 'aria.invalidCertificateAction' = [string](Get-SiteVal $d 'invalidCertificateAction' 'Ignore'); 'aria.reports' = $reports }
    $valid = @($fields.Keys)
    $res = @{ changes = @() }
    Update-PortalConfig -Mutate {
        param($cfg)
        $s = @($cfg.sites) | Where-Object { $_.code -eq $site.code } | Select-Object -First 1
        $res.changes = @(Merge-PortalSiteDiscovery -Site $s -Fields $fields -Overwrite @($Overwrite | Where-Object { $valid -contains $_ }))
        $s.aria['enabled'] = $true
        $s.discovery['ariaAt'] = $d.discoveredAt
    }
    $changes = @($res.changes)
    $warn = [System.Collections.Generic.List[string]]::new(); foreach ($w in @(Get-SiteVal $d 'warnings' @())) { $warn.Add([string]$w) }
    $cert = $changes | Where-Object { $_.field -eq 'aria.invalidCertificateAction' -and $_.action -eq 'kept' }
    if ($cert -and -not (Get-SiteVal $d 'certificateTrusted' $true)) { $warn.Add('Certificate validation is set to Fail but the certificate is not trusted: Aria calls will fail until the CA is trusted or the setting is changed to Ignore.') }
    Write-PortalAudit -Actor $Actor -Action 'site.aria.discover' -Target $site.code -Details @{
        ok = $true; authSource = $fields['aria.authSource']; certificateTrusted = Get-SiteVal $d 'certificateTrusted' $null
        filled = @($changes | Where-Object { $_.action -in 'filled', 'updated', 'overwritten' } | ForEach-Object { $_.field }); kept = @($changes | Where-Object { $_.action -eq 'kept' } | ForEach-Object { $_.field }) }
    return [ordered]@{
        ok = $true; code = $site.code; endpoint = Get-SiteVal $d 'endpoint' ''; version = Get-SiteVal $d 'version' ''; user = Get-SiteVal $d 'user' ''
        certificateTrusted = Get-SiteVal $d 'certificateTrusted' $null; authSources = @(Get-SiteVal $d 'authSources' @()); authSource = $fields['aria.authSource']
        authSourceReason = Get-SiteVal $d 'authSourceReason' ''; virtualMachines = Get-SiteVal $d 'virtualMachines' $null
        reportDefinitions = @(Get-SiteVal $d 'reportDefinitions' @()).Count; proposedReports = $reports; enabled = $true
        changes = $changes; warnings = @($warn); discoveredAt = Get-SiteVal $d 'discoveredAt' $null; error = $null
    }
}

#endregion

function Test-VaultMissing {
    <# True when a site points to a SecretManagement vault that is not registered on this server. #>
    param($Site)
    if (-not $Site.Contains('credential') -or $Site.credential.type -ne 'SecretManagement') { return $false }
    if (-not (Get-Module -ListAvailable Microsoft.PowerShell.SecretManagement)) { return $true }
    try {
        Import-Module Microsoft.PowerShell.SecretManagement -ErrorAction Stop
        return -not (Get-SecretVault -Name $Site.credential.vault -ErrorAction SilentlyContinue)
    } catch { return $true }
}

function Initialize-PortalConfiguration {
    <#
    .SYNOPSIS First-run / upgrade bootstrap, executed by Start-Portal.ps1 before the server starts.
    .DESCRIPTION
        * Creates config/portal.config.json and config/local-users.json from the *.default.json files when missing
          (the release zip ships only defaults, so extracting it over an existing install never overwrites your settings).
        * Adds settings introduced by newer versions to an existing configuration (non-destructive).
    #>
    [CmdletBinding()] param()
    $cfgDir = Split-Path -Parent (Get-PortalPath -Name Config)
    foreach ($pair in @(@('portal.config.default.json', 'portal.config.json'), @('local-users.default.json', 'local-users.json'))) {
        $src = Join-Path $cfgDir $pair[0]; $dst = Join-Path $cfgDir $pair[1]
        if (-not (Test-Path -LiteralPath $dst) -and (Test-Path -LiteralPath $src)) {
            Copy-Item -LiteralPath $src -Destination $dst
            Write-Host "Created config/$($pair[1]) from defaults." -ForegroundColor Yellow
        }
    }
    if (Get-Command -Name Initialize-PortalDataFiles -ErrorAction SilentlyContinue) { Initialize-PortalDataFiles }   # software, baselines, backup
    $changes = [System.Collections.Generic.List[string]]::new()
    $cfg = Read-PortalJson -Path (Get-PortalPath -Name Config)
    if (-not $cfg.Contains('automation')) { $changes.Add('automation.allowedHandlerRoots') }
    if (-not $cfg.auth.Contains('localUsers')) { $changes.Add('auth.localUsers') }
    foreach ($s in @($cfg.sites)) {
        if (-not $s.Contains('defaults') -or -not $s.defaults.Contains('workloadClusters')) { $changes.Add("sites[$($s.code)].defaults.workloadClusters") }
        if (-not $s.Contains('aria')) { $changes.Add("sites[$($s.code)].aria (Aria Operations connection, disabled)") }
        if ((Test-VaultMissing -Site $s)) { $changes.Add("sites[$($s.code)].credential -> portal-managed (vault '$($s.credential.vault)' not registered)") }
    }
    $done = @($(if ($cfg.Contains('_migrations')) { $cfg._migrations } else { @() }))
    if ($done -notcontains 'cert-ignore-2026-09') { $changes.Add('vCenter certificate policy -> Ignore (accept self-signed/VMCA)') }
    if ($done -notcontains 'clouds-2026-09' -and -not $cfg.Contains('clouds')) { $changes.Add('clouds (AWS / Azure connections)') }
    if (-not $cfg.Contains('teams'))    { $changes.Add('teams') }
    if (-not $cfg.Contains('catalog'))  { $changes.Add('catalog (team roles and per-site catalog values)') }
    elseif ($cfg.catalog.Contains('siteValues')) {
        foreach ($s in @($cfg.sites)) {
            $missing = @(@($cfg.catalog.siteValues) | Where-Object { -not ($s.Contains('catalogValues') -and $s.catalogValues.Contains($_.key)) })
            if ($missing.Count) { $changes.Add("sites[$($s.code)].catalogValues ($(@($missing.key) -join ', '))") }
        }
    }
    if (-not $cfg.Contains('branding')) { $changes.Add('branding') }
    if (-not $cfg.Contains('vmNotes'))  { $changes.Add('vmNotes (VM notes section)') }
    if (-not $cfg.auth.Contains('providers')) { $changes.Add('auth.providers (identity: AD / OpenLDAP over LDAPS)') }
    if (-not $cfg.Contains('security')) { $changes.Add('security (session timeout, password policy, lockout, MFA)') }
    if (-not $cfg.Contains('vault'))    { $changes.Add('vault (credential vault)') }
    if (-not $cfg.Contains('operations')) { $changes.Add('operations (storage rescan cooldown, decommission quarantine, snapshots, test clones, power schedules)') }
    else {
        $defOpsPath = Join-Path $cfgDir 'portal.config.default.json'
        $defOps = if (Test-Path -LiteralPath $defOpsPath) { (Read-PortalJson -Path $defOpsPath)['operations'] } else { $null }
        if ($defOps) { foreach ($k in $defOps.Keys) { if (-not $cfg.operations.Contains($k)) { $changes.Add("operations.$k") } } }
    }
    $itemsDir = Get-PortalPath -Name CatalogItems
    $retired = @('vm-windows-2022.json', 'vm-rhel-9.json') | Where-Object { Test-Path -LiteralPath (Join-Path $itemsDir $_) }
    if ($done -notcontains 'examples-2025' -and $retired) { $changes.Add("retired example items: $($retired -join ', ')") }
    if (-not $changes.Count) { return }

    # Retire the previous example items (replaced by Windows Server 2025 / AlmaLinux). Archived, not deleted.
    if ($done -notcontains 'examples-2025') {
        foreach ($f in $retired) {
            $arch = Join-Path (Get-PortalRoot) ('catalog/_archive/{0}.retired.{1:yyyyMMddHHmmss}.json' -f [IO.Path]::GetFileNameWithoutExtension($f), (Get-Date))
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $arch) -Force
            Move-Item -LiteralPath (Join-Path $itemsDir $f) -Destination $arch
        }
    }
    Update-PortalConfig -Mutate {
        param($c)
        if (-not $c.Contains('automation')) { $c['automation'] = [ordered]@{ allowedHandlerRoots = @() } }
        if (-not $c.auth.Contains('localUsers')) { $c.auth['localUsers'] = [ordered]@{ enabled = $true; file = 'config/local-users.json' } }
        $mig = [System.Collections.Generic.List[string]]::new()
        if ($c.Contains('_migrations')) { @($c._migrations) | ForEach-Object { $mig.Add($_) } }
        if (-not $mig.Contains('cert-ignore-2026-09')) {
            foreach ($s in @($c.sites)) { $s['invalidCertificateAction'] = 'Ignore' }
            $mig.Add('cert-ignore-2026-09')
        }
        if (-not $c.Contains('clouds')) { $c['clouds'] = New-PortalCloudDefaults }
        # New sections come from portal.config.default.json (shipped with the release) so every edition upgrades with its own defaults.
        $defPath = Join-Path (Split-Path -Parent (Get-PortalPath -Name Config)) 'portal.config.default.json'
        $def = if (Test-Path -LiteralPath $defPath) { Read-PortalJson -Path $defPath } else { [ordered]@{} }
        if (-not $c.Contains('teams')) {
            $c['teams'] = if ($def.Contains('teams')) { $def.teams } else {
                @([ordered]@{ id = 'Infrastructure'; name = 'Infrastructure Operations'; adGroups = @() }, [ordered]@{ id = 'Cloud'; name = 'Cloud Operations'; adGroups = @() }) }
        }
        if (-not $c.Contains('branding')) {
            $b = if ($def.Contains('branding')) { $def.branding } else { [ordered]@{} }
            $b['productName'] = [string]$c.portal.name; $b['organization'] = [string]$c.portal.organization; $b['logoFile'] = ''
            $c['branding'] = $b
        }
        if (-not $c.Contains('vmNotes') -and $def.Contains('vmNotes')) { $c['vmNotes'] = $def.vmNotes }
        foreach ($m in 'teams-2026-10', 'vmnotes-2026-10') { if (-not $mig.Contains($m)) { $mig.Add($m) } }

        # Identity: the former Windows-AD form login (auth.fqdn / auth.domain) becomes an LDAP provider.
        if (-not $c.auth.Contains('providers')) {
            $prov = @()
            $fqdn = [string](Get-SiteVal $c.auth 'fqdn' '')
            if ($fqdn) {
                $netbios = [string](Get-SiteVal $c.auth 'domain' ($fqdn.Split('.')[0].ToUpperInvariant()))
                $prov += [ordered]@{
                    id = 'ad'; name = 'Active Directory'; enabled = $true; flavor = 'ad'
                    domains = @($fqdn, $netbios); hosts = @($fqdn)
                    # Windows keeps the previous behaviour (Kerberos/NTLM signed + sealed on 389); Linux requires LDAPS.
                    port = $(if ($IsWindows) { 389 } else { 636 }); security = $(if ($IsWindows) { 'negotiate' } else { 'ldaps' })
                    baseDn = (($fqdn.Split('.') | ForEach-Object { "DC=$_" }) -join ',')
                    bindMode = 'direct'; upnSuffix = $fqdn; usernamePrefix = $netbios
                    groupMode = $(if (Get-SiteVal $c.auth 'directGroupsOnly' $false) { 'memberOf' } else { 'nested' })
                    tls = [ordered]@{ verify = $true }
                }
            }
            $c.auth['providers'] = $prov
            $c.auth['defaultProvider'] = $(if ($prov) { 'ad' } else { '' })
            foreach ($k in 'provider', 'fqdn', 'domain', 'directGroupsOnly') { if ($c.auth.Contains($k)) { $c.auth.Remove($k) } }
        }
        foreach ($r in 'CatalogAdmin', 'SecurityAdmin', 'VaultAdmin') { if (-not $c.auth.roleMapping.Contains($r)) { $c.auth.roleMapping[$r] = @() } }
        if (-not $c.Contains('security')) {
            $c['security'] = if ($def.Contains('security')) { $def.security } else { [ordered]@{} }
            if ($c.portal.Contains('sessionDurationMinutes')) {
                if (-not $c.security.Contains('session')) { $c.security['session'] = [ordered]@{} }
                $c.security.session['absoluteTimeoutMinutes'] = [int]$c.portal.sessionDurationMinutes
                $c.portal.Remove('sessionDurationMinutes')
            }
        }
        if (-not $c.Contains('operations') -and $def.Contains('operations')) { $c['operations'] = $def.operations }
        elseif ($def.Contains('operations')) { foreach ($k in $def.operations.Keys) { if (-not $c.operations.Contains($k)) { $c.operations[$k] = $def.operations[$k] } } }
        if (-not $c.Contains('catalog')) {
            $cat = if ($def.Contains('catalog')) { $def.catalog } else { [ordered]@{ teamRoles = [ordered]@{}; siteValues = @() } }
            # Map the team roles to the teams this installation already has (first team = datacenter, a team named *cloud* = cloud).
            $ids = @(@($c.teams) | ForEach-Object { [string]$_.id })
            if ($ids.Count -and -not ($ids -contains [string]$cat.teamRoles['datacenter'])) {
                $cloudId = @($ids | Where-Object { $_ -match 'cloud' }) + @($ids | Select-Object -Skip 1) + @($ids[0]) | Select-Object -First 1
                $dcId = @($ids | Where-Object { $_ -ne $cloudId }) + @($ids[0]) | Select-Object -First 1
                $cat['teamRoles'] = [ordered]@{ datacenter = $dcId; cloud = $cloudId }
            }
            $c['catalog'] = $cat
        }
        # Every site gets the per-site catalog values declared in catalog.siteValues (TBD placeholders until set in Admin).
        foreach ($s in @($c.sites)) {
            if (-not $s.Contains('aria')) { $s['aria'] = New-PortalAriaDefaults -Code $s.code }
            if (-not $s.Contains('catalogValues')) { $s['catalogValues'] = [ordered]@{} }
            foreach ($sv in @($c.catalog.siteValues)) { if (-not $s.catalogValues.Contains($sv.key)) { $s.catalogValues[$sv.key] = [string]$sv.default } }
        }
        if (-not $c.Contains('vault')) { $c['vault'] = if ($def.Contains('vault')) { $def.vault } else { [ordered]@{ keyProvider = 'auto'; maxVersions = 5 } } }
        if (-not $mig.Contains('identity-2026-10')) { $mig.Add('identity-2026-10') }
        if (-not $mig.Contains('clouds-2026-09')) { $mig.Add('clouds-2026-09') }
        if (-not $mig.Contains('examples-2025')) { $mig.Add('examples-2025') }
        $c['_migrations'] = $mig.ToArray()
        foreach ($s in @($c.sites)) {
            if (Test-VaultMissing -Site $s) {
                $s['credential'] = [ordered]@{ type = 'Vault'; id = "vcenter-$($s.code.ToLower())" }
            }
            if (-not $s.Contains('defaults')) { $s['defaults'] = [ordered]@{} }
            if (-not $s.defaults.Contains('workloadClusters')) {
                # Derive from allowedClusters: a name containing "DB" is the database cluster, the first other one is APP.
                $allowed = @($s.defaults['allowedClusters'])
                $db  = $allowed | Where-Object { $_ -match 'DB' } | Select-Object -First 1
                $app = $allowed | Where-Object { $_ -and $_ -ne $db } | Select-Object -First 1
                $s.defaults['workloadClusters'] = [ordered]@{ App = [string]$app; DB = [string]$db }
            }
        }
    }
    Write-Host "Configuration upgraded: $($changes -join ', ')" -ForegroundColor Yellow
    Write-PortalAudit -Actor 'system' -Action 'config.upgrade' -Details @{ added = @($changes) }
}

Export-ModuleMember -Function Initialize-PortalConfiguration, Get-PortalSiteView, Set-PortalSiteSettings, Set-PortalSiteCredential, Test-PortalSiteConnection, Update-PortalConfig,
    Set-PortalSiteAriaCredential, Test-PortalSiteAria, Get-PortalSiteDiscoveryProposal, Merge-PortalSiteDiscovery, Get-PortalDiscoverySummary,
    Invoke-PortalSiteDiscovery, Connect-PortalVCenter, Invoke-PortalSiteAriaDiscovery, New-PortalSiteCode
