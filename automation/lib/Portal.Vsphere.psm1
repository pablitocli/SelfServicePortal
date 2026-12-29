#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.Vsphere - credential retrieval and vCenter connection helpers for job runners and handlers.
.NOTES
    Credentials are never stored in the portal configuration. Supported credential types:
      - Vault            : portal vault entry (default; Admin > vCenter connections or Admin > Vault)
      - SecretManagement : Microsoft.PowerShell.SecretManagement vault (recommended; e.g. SecretStore or CyberArk/HashiCorp extension)
      - CliXml           : Export-Clixml file encrypted with DPAPI for the portal service account (Windows only)
    Use tools/Register-PortalCredential.ps1 to provision them.
#>

Set-StrictMode -Version Latest

function Get-PortalCredential {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Site)

    $c = $Site.credential
    switch ($c.type) {
        'Vault' {
            if (-not (Get-Command Get-PortalVaultCredential -ErrorAction SilentlyContinue)) { Import-Module (Join-Path (Get-PortalRoot) 'modules/Portal.Vault.psm1') -Force -Global }
            try { return (Get-PortalVaultCredential -Id ([string]$c.id) -Purpose site -Actor "site:$($Site.code)") }
            catch { throw "vCenter credential for site $($Site.code): $($_.Exception.Message) Admin > vCenter connections: enter the service account and password, then Save." }
        }
        'SecretManagement' {
            $hint = "Or store the account in the portal: Admin > vCenter connections > $($Site.code) > Service account + Password > Save."
            if (-not (Get-Module -ListAvailable Microsoft.PowerShell.SecretManagement)) { throw "SecretManagement module is not installed. $hint" }
            Import-Module Microsoft.PowerShell.SecretManagement -ErrorAction Stop
            if (-not (Get-SecretVault -Name $c.vault -ErrorAction SilentlyContinue)) { throw "Vault '$($c.vault)' is not registered on this server. $hint" }
            $secret = Get-Secret -Vault $c.vault -Name $c.secret -ErrorAction Stop
            if ($secret -isnot [pscredential]) { throw "Secret '$($c.secret)' in vault '$($c.vault)' is not a PSCredential." }
            return $secret
        }
        'CliXml' {
            $path = $c.path
            if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path (Get-PortalRoot) $path }
            if (-not (Test-Path -LiteralPath $path)) {
                throw "No vCenter credential stored for site $($Site.code). Admin > vCenter connections: enter the service account and password, then Save."
            }
            try { return (Import-Clixml -LiteralPath $path) }
            catch { throw "The stored credential for $($Site.code) cannot be decrypted by account '$([Environment]::UserName)'. Credentials are bound to the Windows account that runs the portal - save it again from Admin > vCenter connections." }
        }
        default { throw "Unsupported credential type '$($c.type)' for site $($Site.code)." }
    }
}

function Connect-PortalVIServer {
    <#
    .SYNOPSIS Connects to the vCenter of a site in a job-private PowerCLI session. Returns the VIServer object.
    .PARAMETER AllowDisabled  Also connect to a disabled site (first-connection discovery of a site that is not enabled yet).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $SiteCode, [switch] $AllowDisabled)

    $site = Get-PortalSite -Code $SiteCode
    if (-not $site)         { throw "Site '$SiteCode' is not defined in portal.config.json." }
    if (-not $site.enabled -and -not $AllowDisabled) { throw "Site '$SiteCode' is disabled." }

    if (-not (Get-Module -ListAvailable -Name VMware.VimAutomation.Core)) {
        throw 'VMware PowerCLI is not installed for PowerShell 7 on the portal server. Run tools\Install-PortalPrerequisites.ps1 (elevated pwsh) once.'
    }
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop
    # Session-scoped settings: no CEIP prompt, single default server, no interactive prompts.
    # Certificates: "Ignore" (default) accepts self-signed / VMCA certificates without prompting.
    #               Set the site to "Fail" once the VMCA root CA is trusted on the portal server.
    # Proxy: vCenter is reached directly (NoProxy) unless the site sets "useSystemProxy": true.
    $certAction = if ($site.Contains('invalidCertificateAction') -and $site.invalidCertificateAction) { $site.invalidCertificateAction } else { 'Ignore' }
    $proxy      = if ($site.Contains('useSystemProxy') -and $site.useSystemProxy) { 'UseSystemProxy' } else { 'NoProxy' }
    $null = Set-PowerCLIConfiguration -Scope Session -ParticipateInCEIP $false -DefaultVIServerMode Single `
                                      -InvalidCertificateAction $certAction -ProxyPolicy $proxy `
                                      -WebOperationTimeoutSeconds 300 -Confirm:$false

    $cred = Get-PortalCredential -Site $site
    try {
        return (Connect-VIServer -Server $site.vcenter -Credential $cred -Force -ErrorAction Stop)
    }
    catch {
        $detail = Get-PortalErrorDetail -ErrorRecord $_
        $hint = switch -Regex ($detail) {
            'SSL|certificate|TLS|trust relationship' { "Certificate/TLS negotiation failed (policy: $certAction, proxy: $proxy). Check that $($site.vcenter) resolves and port 443 is reachable from the portal server; set Certificate validation = Ignore for self-signed certificates." }
            'incorrect user name or password|InvalidLogin|Cannot complete login' { "Authentication failed for '$($cred.UserName)'. Use the SSO format (svc-account@vsphere.local) or DOMAIN\user, and check the account is not locked and has a vCenter role." }
            'No such host|could not be resolved|NameResolution' { "DNS: $($site.vcenter) cannot be resolved from the portal server." }
            'timed out|timeout|actively refused|unreachable' { "Network: $($site.vcenter):443 is not reachable from the portal server (firewall / routing)." }
            default { $null }
        }
        throw ($(if ($hint) { "$hint Detail: $detail" } else { $detail }))
    }
}

function Disconnect-PortalVIServer {
    [CmdletBinding()]
    param($Server)
    if ($Server) { Disconnect-VIServer -Server $Server -Confirm:$false -Force -ErrorAction SilentlyContinue }
}

function Get-PortalVCenterDiscovery {
    <#
    .SYNOPSIS Reads what the portal needs to configure a site from a connected vCenter (read-only, Get-View with selected properties).
    .DESCRIPTION
        Used by automation/Invoke-VCenterDiscovery.ps1 (Admin > vCenter connections > Connect a vCenter / Re-discover).
        Returns an ordered hashtable: vcenter, datacenters, clusters (hosts, HA, DRS), hosts (version, vmkernel IPs, DNS, NTP),
        datastores, datastoreClusters, vdSwitches, portgroups (standard + distributed, VLAN), folders (VM folders),
        templates (guest OS), customizationSpecs, contentLibraries and warnings. Optional sections (customization
        specifications, content libraries) are skipped with a warning when the account cannot read them.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Server)

    $warnings = [System.Collections.Generic.List[string]]::new()
    $ref = { param($r) if ($null -eq $r) { '' } else { $r.ToString() } }
    $prop = { param($o, [string] $Path) foreach ($seg in $Path.Split('.')) { if ($null -eq $o) { return $null }; $p = $o.PSObject.Properties[$seg]; $o = if ($p) { $p.Value } else { $null } }; return $o }

    $dcViews     = @(Get-View -Server $Server -ViewType Datacenter -Property Name, VmFolder, HostFolder, Parent)
    $folderViews = @(Get-View -Server $Server -ViewType Folder -Property Name, Parent, ChildType)
    $podViews    = @(Get-View -Server $Server -ViewType StoragePod -Property Name, Parent, Summary, ChildEntity -ErrorAction SilentlyContinue)
    $clViews     = @(Get-View -Server $Server -ViewType ClusterComputeResource -Property Name, Parent, Host, ConfigurationEx, Summary)

    # Parent chain -> datacenter (folders, storage pods and clusters can sit between an object and its datacenter).
    $dcByRef = @{}; foreach ($d in $dcViews) { $dcByRef[(& $ref $d.MoRef)] = $d.Name }
    $parentOf = @{}
    foreach ($o in @($folderViews) + @($podViews) + @($clViews)) { $parentOf[(& $ref $o.MoRef)] = (& $ref $o.Parent) }
    $dcOf = {
        param($ParentRef)
        $p = [string]$ParentRef; $guard = 0
        while ($p -and -not $dcByRef.ContainsKey($p) -and $parentOf.ContainsKey($p) -and $guard++ -lt 64) { $p = $parentOf[$p] }
        if ($dcByRef.ContainsKey($p)) { return $dcByRef[$p] } return $null
    }
    $clusterByRef = @{}; foreach ($c in $clViews) { $clusterByRef[(& $ref $c.MoRef)] = $c.Name }

    # Hosts: version, vmkernel adapters, DNS, NTP, standard port groups.
    $hostViews = @(Get-View -Server $Server -ViewType HostSystem -Property Name, Parent, Runtime.ConnectionState, Runtime.InMaintenanceMode,
        Config.Product.Version, Config.Product.Build, Config.Network.Vnic, Config.Network.DnsConfig, Config.Network.Portgroup, Config.DateTimeInfo)
    $hosts = [System.Collections.Generic.List[object]]::new()
    $stdPg = [ordered]@{}
    foreach ($h in $hostViews) {
        $vnics = @(& $prop $h 'Config.Network.Vnic')
        $dns = & $prop $h 'Config.Network.DnsConfig'
        foreach ($pg in @(& $prop $h 'Config.Network.Portgroup')) {
            $n = [string](& $prop $pg 'Spec.Name'); if (-not $n) { continue }
            if (-not $stdPg.Contains($n)) { $stdPg[$n] = [ordered]@{ name = $n; vlanId = (& $prop $pg 'Spec.VlanId'); kind = 'Standard'; switch = [string](& $prop $pg 'Spec.VswitchName'); hosts = 0; vmkernel = $false } }
            $stdPg[$n].hosts++
            if (@($vnics | Where-Object { [string](& $prop $_ 'Portgroup') -eq $n }).Count) { $stdPg[$n].vmkernel = $true }
        }
        $hosts.Add([ordered]@{
            name            = [string]$h.Name
            cluster         = $clusterByRef[(& $ref $h.Parent)]
            datacenter      = (& $dcOf (& $ref $h.Parent))
            connectionState = [string](& $prop $h 'Runtime.ConnectionState')
            maintenance     = [bool](& $prop $h 'Runtime.InMaintenanceMode')
            version         = [string](& $prop $h 'Config.Product.Version')
            build           = [string](& $prop $h 'Config.Product.Build')
            vmkernel        = @($vnics | Where-Object { $_ } | ForEach-Object {
                [ordered]@{ device = [string](& $prop $_ 'Device'); ip = [string](& $prop $_ 'Spec.Ip.IpAddress'); portgroup = [string](& $prop $_ 'Portgroup') } })
            dnsServers      = @(& $prop $dns 'Address' | Where-Object { $_ } | ForEach-Object { [string]$_ })
            dnsDomain       = [string](& $prop $dns 'DomainName')
            searchDomains   = @(& $prop $dns 'SearchDomain' | Where-Object { $_ } | ForEach-Object { [string]$_ })
            ntpServers      = @(& $prop $h 'Config.DateTimeInfo.NtpConfig.Server' | Where-Object { $_ } | ForEach-Object { [string]$_ })
        })
    }

    $clusters = foreach ($c in $clViews) {
        [ordered]@{
            name       = [string]$c.Name
            datacenter = (& $dcOf (& $ref $c.Parent))
            hosts      = @($c.Host | Where-Object { $_ }).Count
            ha         = [bool](& $prop $c 'ConfigurationEx.DasConfig.Enabled')
            drs        = [bool](& $prop $c 'ConfigurationEx.DrsConfig.Enabled')
            drsMode    = [string](& $prop $c 'ConfigurationEx.DrsConfig.DefaultVmBehavior')
            cpuGHz     = [math]::Round([double](& $prop $c 'Summary.EffectiveCpu') / 1000, 1)
            memoryGB   = [math]::Round([double](& $prop $c 'Summary.EffectiveMemory') / 1024, 0)
        }
    }

    $podByRef = @{}; foreach ($p in $podViews) { $podByRef[(& $ref $p.MoRef)] = $p.Name }
    $datastores = foreach ($d in @(Get-View -Server $Server -ViewType Datastore -Property Name, Parent, Summary)) {
        $cap = [double](& $prop $d 'Summary.Capacity'); $free = [double](& $prop $d 'Summary.FreeSpace')
        [ordered]@{
            name        = [string]$d.Name
            type        = [string](& $prop $d 'Summary.Type')
            capacityGB  = [math]::Round($cap / 1GB, 0)
            freeGB      = [math]::Round($free / 1GB, 0)
            freePercent = $(if ($cap -gt 0) { [math]::Round(100 * $free / $cap, 1) } else { $null })
            accessible  = [bool](& $prop $d 'Summary.Accessible')
            datastoreCluster = $podByRef[(& $ref $d.Parent)]
            datacenter  = (& $dcOf (& $ref $d.Parent))
        }
    }
    $datastoreClusters = foreach ($p in $podViews) {
        $cap = [double](& $prop $p 'Summary.Capacity'); $free = [double](& $prop $p 'Summary.FreeSpace')
        [ordered]@{ name = [string]$p.Name; datastores = @($p.ChildEntity | Where-Object { $_ }).Count
                    capacityGB = [math]::Round($cap / 1GB, 0); freeGB = [math]::Round($free / 1GB, 0)
                    freePercent = $(if ($cap -gt 0) { [math]::Round(100 * $free / $cap, 1) } else { $null }) }
    }

    # Distributed switches and port groups (uplink port groups excluded), then the standard port groups of the hosts.
    $vdsViews = @(Get-View -Server $Server -ViewType VmwareDistributedVirtualSwitch -Property Name, Summary -ErrorAction SilentlyContinue)
    $vdsByRef = @{}; foreach ($v in $vdsViews) { $vdsByRef[(& $ref $v.MoRef)] = $v.Name }
    $vdSwitches = @($vdsViews | ForEach-Object { [ordered]@{ name = [string]$_.Name; version = [string](& $prop $_ 'Summary.ProductInfo.Version') } })
    $portgroups = [System.Collections.Generic.List[object]]::new()
    foreach ($pg in @(Get-View -Server $Server -ViewType DistributedVirtualPortgroup -Property Name, Config -ErrorAction SilentlyContinue)) {
        if (& $prop $pg 'Config.Uplink') { continue }
        $vlan = & $prop $pg 'Config.DefaultPortConfig.Vlan.VlanId'
        $vlanId = if ($vlan -is [int] -or $vlan -is [long]) { [int]$vlan } elseif ($null -ne $vlan) { 'trunk' } else { $null }
        $portgroups.Add([ordered]@{ name = [string]$pg.Name; vlanId = $vlanId; kind = 'Distributed'; switch = $vdsByRef[(& $ref (& $prop $pg 'Config.DistributedVirtualSwitch'))] })
    }
    foreach ($k in $stdPg.Keys) { if (@($portgroups | Where-Object { $_.name -eq $k }).Count -eq 0) { $portgroups.Add($stdPg[$k]) } }

    # VM folders ("Datacenter/Folder/Sub"; the hidden root 'vm' folder of each datacenter is omitted).
    $dcByVmRoot = @{}; foreach ($d in $dcViews) { $dcByVmRoot[(& $ref $d.VmFolder)] = $d.Name }
    $folderByRef = @{}; foreach ($f in $folderViews) { $folderByRef[(& $ref $f.MoRef)] = $f }
    $folders = [System.Collections.Generic.List[object]]::new()
    foreach ($f in $folderViews | Where-Object { @($_.ChildType) -contains 'VirtualMachine' }) {
        $me = & $ref $f.MoRef
        if ($dcByVmRoot.ContainsKey($me)) { continue }
        $segments = [System.Collections.Generic.List[string]]::new(); $segments.Add([string]$f.Name)
        $p = & $ref $f.Parent; $guard = 0
        while (-not $dcByVmRoot.ContainsKey($p) -and $folderByRef.ContainsKey($p) -and $guard++ -lt 32) { $segments.Insert(0, [string]$folderByRef[$p].Name); $p = & $ref $folderByRef[$p].Parent }
        if ($dcByVmRoot.ContainsKey($p)) { $segments.Insert(0, $dcByVmRoot[$p]); $folders.Add([ordered]@{ name = [string]$f.Name; path = ($segments -join '/'); datacenter = $dcByVmRoot[$p] }) }
    }

    $templates = foreach ($t in @(Get-View -Server $Server -ViewType VirtualMachine -Filter @{ 'Config.Template' = 'true' } -Property Name, Config.Template, Config.GuestId, Config.GuestFullName)) {
        if (-not (& $prop $t 'Config.Template')) { continue }
        [ordered]@{ name = [string]$t.Name; guestId = [string](& $prop $t 'Config.GuestId'); guestOS = [string](& $prop $t 'Config.GuestFullName') }
    }

    $specs = @()
    if (Get-Command -Name Get-OSCustomizationSpec -ErrorAction SilentlyContinue) {
        try { $specs = @(Get-OSCustomizationSpec -Server $Server -ErrorAction Stop | Where-Object { [string]$_.Type -ne 'NonPersistent' } | ForEach-Object { [ordered]@{ name = [string]$_.Name; osType = [string]$_.OSType } }) }
        catch { $warnings.Add("Customization specifications not read: $($_.Exception.Message)") }
    }
    $libraries = @()
    if (Get-Command -Name Get-ContentLibrary -ErrorAction SilentlyContinue) {
        try { $libraries = @(Get-ContentLibrary -Server $Server -ErrorAction Stop | ForEach-Object { [ordered]@{ name = [string]$_.Name; type = [string]$_.Type } }) }
        catch { $warnings.Add("Content libraries not read: $($_.Exception.Message)") }
    }

    return [ordered]@{
        vcenter            = [ordered]@{ name = [string]$Server.Name; version = [string]$Server.Version; build = [string]$Server.Build; user = [string](& $prop $Server 'User') }
        datacenters        = @($dcViews | ForEach-Object { [string]$_.Name } | Sort-Object)
        clusters           = @($clusters | Sort-Object { $_.name })
        hosts              = @($hosts | Sort-Object { $_.name })
        datastores         = @($datastores | Sort-Object { $_.name })
        datastoreClusters  = @($datastoreClusters | Sort-Object { $_.name })
        vdSwitches         = @($vdSwitches | Sort-Object { $_.name })
        portgroups         = @($portgroups | Sort-Object { $_.name })
        folders            = @($folders | Sort-Object { $_.path })
        templates          = @($templates | Sort-Object { $_.name })
        customizationSpecs = @($specs | Sort-Object { $_.name })
        contentLibraries   = @($libraries | Sort-Object { $_.name })
        warnings           = @($warnings)
    }
}

function Test-PortalTlsTrust {
    <# True when https://<host> presents a certificate trusted by this server, $false when only an untrusted certificate is offered, $null when unreachable. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $HostName, [switch] $UseSystemProxy, [int] $TimeoutSec = 10)
    $p = @{ Uri = "https://$HostName/"; Method = 'Get'; TimeoutSec = $TimeoutSec; MaximumRedirection = 0; ErrorAction = 'Stop'; UseBasicParsing = $true }
    if (-not $UseSystemProxy) { $p['NoProxy'] = $true }
    try { $null = Invoke-WebRequest @p; return $true }
    catch {
        if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { return $true }   # an HTTP answer (3xx/4xx) means TLS succeeded
        $msg = "$($_.Exception.Message) $($_.Exception.InnerException)"
        if ($msg -match 'SSL|certificate|TLS|trust|RemoteCertificate') { return $false }
        return $null
    }
}

function Get-ViewValue {
    <# Value of a nested property ('Summary.QuickStats.OverallCpuUsage'); $null when any part is missing. #>
    param($Object, [string] $Path)
    $v = $Object
    foreach ($n in $Path.Split('.')) { if ($null -eq $v) { return $null }; $p = $v.PSObject.Properties[$n]; if (-not $p) { return $null }; $v = $p.Value }
    return $v
}

function Get-PortalVsphereHealth {
    <#
    .SYNOPSIS State of the objects of a vCenter for the vCenter page and the alerts: use of hosts, HA / DRS, datastores,
              VMs (VMware Tools, IP address, snapshots) and triggered alarms. Read-only.
    .DESCRIPTION One Get-View per type with selected properties. Alarms and networks are best-effort: a missing
              privilege is a warning in the result.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)] $Server)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $utc = { param($d) if ($d) { ([datetime]$d).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null } }
    $names = @{}
    $note = { param($view, $type) $names["$($view.MoRef)"] = @{ name = [string]$view.Name; type = $type } }

    $clusterViews = @(Get-View -Server $Server -ViewType ClusterComputeResource -Property Name, Host, OverallStatus, ConfigurationEx, Summary | Where-Object { $_ })
    foreach ($c in $clusterViews) { & $note $c 'cluster' }
    $hostViews = @(Get-View -Server $Server -ViewType HostSystem -Property Name, Parent, OverallStatus, Runtime.ConnectionState, Runtime.InMaintenanceMode, Config.Product.Version, Config.Product.Build,
        Summary.Hardware.CpuMhz, Summary.Hardware.NumCpuCores, Summary.Hardware.MemorySize, Summary.Hardware.Model, Summary.QuickStats.OverallCpuUsage, Summary.QuickStats.OverallMemoryUsage, Summary.QuickStats.Uptime | Where-Object { $_ })
    foreach ($h in $hostViews) { & $note $h 'host' }
    $clusterOf = { param($h) $r = $names["$(Get-ViewValue $h 'Parent')"]; if ($r -and $r.type -eq 'cluster') { $r.name } else { '' } }
    $dsViews = @(Get-View -Server $Server -ViewType Datastore -Property Name, OverallStatus, Summary | Where-Object { $_ })
    foreach ($d in $dsViews) { & $note $d 'datastore' }
    $vmViews = @(Get-View -Server $Server -ViewType VirtualMachine -Property Name, OverallStatus, Config.Template, Config.GuestFullName, Config.Hardware.NumCPU, Config.Hardware.MemoryMB, Runtime.Host, Runtime.PowerState,
        Guest.ToolsRunningStatus, Guest.IpAddress, Snapshot, Summary.Storage.Committed | Where-Object { $_ })
    foreach ($v in $vmViews) { & $note $v 'VM' }

    $hosts = @(foreach ($h in $hostViews) {
        $cores = [double](Get-ViewValue $h 'Summary.Hardware.NumCpuCores'); $mhz = [double](Get-ViewValue $h 'Summary.Hardware.CpuMhz')
        [ordered]@{
            name = [string]$h.Name; cluster = [string](& $clusterOf $h); status = [string](Get-ViewValue $h 'OverallStatus'); connectionState = [string](Get-ViewValue $h 'Runtime.ConnectionState'); maintenance = [bool](Get-ViewValue $h 'Runtime.InMaintenanceMode')
            version = [string](Get-ViewValue $h 'Config.Product.Version'); build = [string](Get-ViewValue $h 'Config.Product.Build'); model = [string](Get-ViewValue $h 'Summary.Hardware.Model')
            cpuCores = [int]$cores; cpuGHz = [math]::Round($cores * $mhz / 1000, 1); cpuUsedGHz = [math]::Round([double](Get-ViewValue $h 'Summary.QuickStats.OverallCpuUsage') / 1000, 1)
            memoryGB = [math]::Round([double](Get-ViewValue $h 'Summary.Hardware.MemorySize') / 1GB); memoryUsedGB = [math]::Round([double](Get-ViewValue $h 'Summary.QuickStats.OverallMemoryUsage') / 1024)
            uptimeDays = [int][math]::Floor([double](Get-ViewValue $h 'Summary.QuickStats.Uptime') / 86400)
        }
    })
    $vms = @(foreach ($v in $vmViews) {
        if (Get-ViewValue $v 'Config.Template') { continue }
        $count = 0; $oldest = $null
        $stack = [System.Collections.Generic.Stack[object]]::new()
        foreach ($t in @(Get-ViewValue $v 'Snapshot.RootSnapshotList')) { if ($t) { $stack.Push($t) } }
        while ($stack.Count) {
            $t = $stack.Pop(); $count++
            if ($null -eq $oldest -or $t.CreateTime -lt $oldest) { $oldest = $t.CreateTime }
            foreach ($k in @(Get-ViewValue $t 'ChildSnapshotList')) { if ($k) { $stack.Push($k) } }
        }
        $on = $names["$(Get-ViewValue $v 'Runtime.Host')"]
        $hv = if ($on) { $hosts | Where-Object { $_.name -eq $on.name } | Select-Object -First 1 }
        [ordered]@{
            name = [string]$v.Name; host = $(if ($on) { $on.name } else { '' }); cluster = $(if ($hv) { $hv.cluster } else { '' }); status = [string](Get-ViewValue $v 'OverallStatus'); powerState = [string](Get-ViewValue $v 'Runtime.PowerState')
            numCpu = [int](Get-ViewValue $v 'Config.Hardware.NumCPU'); memoryGB = [math]::Round([double](Get-ViewValue $v 'Config.Hardware.MemoryMB') / 1024, 1); storageGB = [math]::Round([double](Get-ViewValue $v 'Summary.Storage.Committed') / 1GB)
            guestOS = [string](Get-ViewValue $v 'Config.GuestFullName'); ip = [string](Get-ViewValue $v 'Guest.IpAddress'); toolsRunning = ("$(Get-ViewValue $v 'Guest.ToolsRunningStatus')" -eq 'guestToolsRunning')
            snapshots = $count; oldestSnapshot = (& $utc $oldest)
        }
    })
    $clusters = @(foreach ($c in $clusterViews) {
        $mine = @($hosts | Where-Object { $_.cluster -eq [string]$c.Name -and $_.connectionState -eq 'Connected' })
        $sum = { param($k) [math]::Round([double](($mine | ForEach-Object { $_[$k] } | Measure-Object -Sum).Sum), 1) }
        $ha = Get-ViewValue $c 'ConfigurationEx.DasConfig.Enabled'; $drs = Get-ViewValue $c 'ConfigurationEx.DrsConfig.Enabled'
        [ordered]@{ name = [string]$c.Name; status = [string](Get-ViewValue $c 'OverallStatus'); hosts = @($c.Host | Where-Object { $_ }).Count; vms = @($vms | Where-Object { $_.cluster -eq [string]$c.Name }).Count
                    ha = $(if ($null -ne $ha) { [bool]$ha }); drs = $(if ($null -ne $drs) { [bool]$drs })
                    cpuUsedGHz = & $sum 'cpuUsedGHz'; cpuGHz = & $sum 'cpuGHz'; memoryUsedGB = & $sum 'memoryUsedGB'; memoryGB = & $sum 'memoryGB' }
    })
    $datastores = @(foreach ($d in $dsViews) {
        $mode = [string](Get-ViewValue $d 'Summary.MaintenanceMode')
        [ordered]@{ name = [string]$d.Name; type = [string](Get-ViewValue $d 'Summary.Type'); status = [string](Get-ViewValue $d 'OverallStatus'); capacityGB = [math]::Round([double](Get-ViewValue $d 'Summary.Capacity') / 1GB); freeGB = [math]::Round([double](Get-ViewValue $d 'Summary.FreeSpace') / 1GB)
                    accessible = [bool](Get-ViewValue $d 'Summary.Accessible'); maintenance = [bool]($mode -and $mode -ne 'normal') }
    })
    $networks = 0
    try { $networks = @(Get-View -Server $Server -ViewType Network -Property Name).Count } catch { $warnings.Add("Networks: $($_.Exception.Message)") }

    # Triggered alarms: the root folder reports those of every object below it.
    $alarms = @()
    try {
        $root = Get-View -Server $Server -Id $Server.ExtensionData.Content.RootFolder -Property TriggeredAlarmState
        $states = @(@(Get-ViewValue $root 'TriggeredAlarmState') | Where-Object { $_ -and "$($_.OverallStatus)" -in 'red', 'yellow' })
        if ($states.Count) {
            $def = @{}
            foreach ($a in @(Get-View -Server $Server -Id @($states.Alarm | Sort-Object { "$_" } -Unique) -Property Info)) { $def["$($a.MoRef)"] = [string](Get-ViewValue $a 'Info.Name') }
            $alarms = @(foreach ($s in $states) {
                $k = "$($s.Entity)"
                if (-not $names.ContainsKey($k)) { try { & $note (Get-View -Server $Server -Id $s.Entity -Property Name) ($k -replace '-.*$') } catch { $names[$k] = @{ name = $k; type = 'object' } } }
                [ordered]@{ name = $(if ($def["$($s.Alarm)"]) { $def["$($s.Alarm)"] } else { "$($s.Alarm)" }); status = "$($s.OverallStatus)"; entity = $names[$k].name; entityType = $names[$k].type; time = (& $utc (Get-ViewValue $s 'Time')); acknowledged = [bool](Get-ViewValue $s 'Acknowledged') }
            })
        }
    }
    catch { $warnings.Add("Alarms: $($_.Exception.Message)") }
    return [ordered]@{
        version = "$($Server.Version) build $($Server.Build)"; collectedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        clusters = @($clusters | Sort-Object { $_.name }); hosts = @($hosts | Sort-Object { $_.name }); datastores = @($datastores | Sort-Object { $_.name }); vms = @($vms | Sort-Object { $_.name })
        networks = $networks; alarms = $alarms; warnings = $warnings.ToArray()
    }
}

Export-ModuleMember -Function Get-PortalVsphereHealth, Get-PortalCredential, Connect-PortalVIServer, Disconnect-PortalVIServer, Get-PortalVCenterDiscovery, Test-PortalTlsTrust
