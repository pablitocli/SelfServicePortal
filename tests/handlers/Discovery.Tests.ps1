#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of the first-connection discovery (Admin > vCenter connections > Connect a vCenter / Re-discover /
    Aria Operations "Connect and discover"): PowerCLI Get-View stubs for the vCenter collector, a REST transport stub for
    Aria Operations, and the mapping / merge rules that turn a discovery into site settings.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
$hadVsphere = [bool](Get-Module Portal.Vsphere)
$hadSites = [bool](Get-Module Portal.Sites)
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.Vsphere.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Sites.psm1') -Force -Global -DisableNameChecking

# ---------------------------------------------------------------------------------------------------------------------
Start-TestGroup 'Discovery: vCenter collector (Get-View stubs)'
$o = { param([hashtable] $h) [pscustomobject]$h }
$global:DiscoveryViews = @{
    Datacenter = @(& $o @{ MoRef = 'Datacenter-1'; Name = 'DC-East'; VmFolder = 'Folder-vm1'; HostFolder = 'Folder-host1'; Parent = 'Folder-root' })
    Folder = @(
        (& $o @{ MoRef = 'Folder-vm1'; Name = 'vm'; Parent = 'Datacenter-1'; ChildType = @('Folder', 'VirtualMachine', 'VirtualApp') }),
        (& $o @{ MoRef = 'Folder-host1'; Name = 'host'; Parent = 'Datacenter-1'; ChildType = @('Folder', 'ComputeResource') }),
        (& $o @{ MoRef = 'Folder-ds1'; Name = 'datastore'; Parent = 'Datacenter-1'; ChildType = @('Folder', 'Datastore', 'StoragePod') }),
        (& $o @{ MoRef = 'Folder-tpl'; Name = 'Templates'; Parent = 'Folder-vm1'; ChildType = @('Folder', 'VirtualMachine') }),
        (& $o @{ MoRef = 'Folder-p'; Name = 'Portal-VMs'; Parent = 'Folder-vm1'; ChildType = @('Folder', 'VirtualMachine') }),
        (& $o @{ MoRef = 'Folder-sub'; Name = 'Linux'; Parent = 'Folder-p'; ChildType = @('Folder', 'VirtualMachine') }))
    StoragePod = @(& $o @{ MoRef = 'StoragePod-1'; Name = 'DSC-PROD'; Parent = 'Folder-ds1'; ChildEntity = @('Datastore-2'); Summary = (& $o @{ Capacity = 4TB; FreeSpace = 1TB }) })
    ClusterComputeResource = @(
        (& $o @{ MoRef = 'Cluster-1'; Name = 'CL-MGMT-01'; Parent = 'Folder-host1'; Host = @('Host-9')
                 ConfigurationEx = (& $o @{ DasConfig = (& $o @{ Enabled = $true }); DrsConfig = (& $o @{ Enabled = $false; DefaultVmBehavior = 'manual' }) }); Summary = (& $o @{ EffectiveCpu = 40000; EffectiveMemory = 262144 }) }),
        (& $o @{ MoRef = 'Cluster-2'; Name = 'CL-PROD-APP'; Parent = 'Folder-host1'; Host = @('Host-1', 'Host-2')
                 ConfigurationEx = (& $o @{ DasConfig = (& $o @{ Enabled = $true }); DrsConfig = (& $o @{ Enabled = $true; DefaultVmBehavior = 'fullyAutomated' }) }); Summary = (& $o @{ EffectiveCpu = 120000; EffectiveMemory = 1048576 }) }),
        (& $o @{ MoRef = 'Cluster-3'; Name = 'CL-PROD-SQL'; Parent = 'Folder-host1'; Host = @('Host-3')
                 ConfigurationEx = (& $o @{ DasConfig = (& $o @{ Enabled = $true }); DrsConfig = (& $o @{ Enabled = $true; DefaultVmBehavior = 'partiallyAutomated' }) }); Summary = (& $o @{ EffectiveCpu = 60000; EffectiveMemory = 524288 }) }))
    HostSystem = @(
        foreach ($h in @(@('Host-1', 'esx01.east.example.com', 'Cluster-2', '10.10.0.11'), @('Host-2', 'esx02.east.example.com', 'Cluster-2', '10.10.0.12'), @('Host-3', 'esx03.east.example.com', 'Cluster-3', '10.10.0.13'))) {
            & $o @{ MoRef = $h[0]; Name = $h[1]; Parent = $h[2]
                    Runtime = (& $o @{ ConnectionState = 'connected'; InMaintenanceMode = $false })
                    Config = (& $o @{
                        Product = (& $o @{ Version = '8.0.3'; Build = '24280767' })
                        Network = (& $o @{
                            Vnic = @(& $o @{ Device = 'vmk0'; Portgroup = 'Management Network'; Spec = (& $o @{ Ip = (& $o @{ IpAddress = $h[3] }) }) })
                            DnsConfig = (& $o @{ HostName = $h[1].Split('.')[0]; DomainName = 'east.example.com'; Address = @('10.10.0.53', '10.10.1.53'); SearchDomain = @('east.example.com') })
                            Portgroup = @((& $o @{ Spec = (& $o @{ Name = 'Management Network'; VlanId = 10; VswitchName = 'vSwitch0' }) }), (& $o @{ Spec = (& $o @{ Name = 'VM Network'; VlanId = 0; VswitchName = 'vSwitch0' }) }))
                        })
                        DateTimeInfo = (& $o @{ NtpConfig = (& $o @{ Server = @('ntp1.east.example.com', 'ntp2.east.example.com') }) })
                    }) }
        })
    Datastore = @(
        (& $o @{ MoRef = 'Datastore-1'; Name = 'DS-LOCAL-01'; Parent = 'Folder-ds1'; Summary = (& $o @{ Type = 'VMFS'; Capacity = 1TB; FreeSpace = 512GB; Accessible = $true }) }),
        (& $o @{ MoRef = 'Datastore-2'; Name = 'DS-PROD-01'; Parent = 'StoragePod-1'; Summary = (& $o @{ Type = 'VMFS'; Capacity = 4TB; FreeSpace = 1TB; Accessible = $true }) }))
    VmwareDistributedVirtualSwitch = @(& $o @{ MoRef = 'DVS-1'; Name = 'vds-prod'; Summary = (& $o @{ ProductInfo = (& $o @{ Version = '8.0.3' }) }) })
    DistributedVirtualPortgroup = @(
        (& $o @{ MoRef = 'dvpg-1'; Name = 'dvpg-app-100'; Config = (& $o @{ Uplink = $false; DistributedVirtualSwitch = 'DVS-1'; DefaultPortConfig = (& $o @{ Vlan = (& $o @{ VlanId = 100 }) }) }) }),
        (& $o @{ MoRef = 'dvpg-2'; Name = 'dvpg-trunk'; Config = (& $o @{ Uplink = $false; DistributedVirtualSwitch = 'DVS-1'; DefaultPortConfig = (& $o @{ Vlan = (& $o @{ VlanId = @((& $o @{ Start = 0; End = 4094 })) }) }) }) }),
        (& $o @{ MoRef = 'dvpg-3'; Name = 'vds-prod-uplinks'; Config = (& $o @{ Uplink = $true; DistributedVirtualSwitch = 'DVS-1' }) }))
    VirtualMachine = @(
        (& $o @{ MoRef = 'vm-1'; Name = 'TPL-WIN2022-STD'; Config = (& $o @{ Template = $true; GuestId = 'windows2019srvNext_64Guest'; GuestFullName = 'Microsoft Windows Server 2022 (64-bit)' }) }),
        (& $o @{ MoRef = 'vm-2'; Name = 'TPL-WIN2025-STD'; Config = (& $o @{ Template = $true; GuestId = 'windows2022srvNext_64Guest'; GuestFullName = 'Microsoft Windows Server 2025 (64-bit)' }) }),
        (& $o @{ MoRef = 'vm-3'; Name = 'TPL-UBUNTU22'; Config = (& $o @{ Template = $true; GuestId = 'ubuntu64Guest'; GuestFullName = 'Ubuntu Linux (64-bit)' }) }),
        (& $o @{ MoRef = 'vm-4'; Name = 'TPL-ALMA9'; Config = (& $o @{ Template = $true; GuestId = 'other5xLinux64Guest'; GuestFullName = 'AlmaLinux (64-bit)' }) }),
        (& $o @{ MoRef = 'vm-5'; Name = 'APP01'; Config = (& $o @{ Template = $false; GuestId = 'windows2022srvNext_64Guest'; GuestFullName = 'Microsoft Windows Server 2022 (64-bit)' }) }))
}
$global:DiscoveryGetViewCalls = [System.Collections.Generic.List[string]]::new()
function global:Get-View {
    param($Server, [string] $ViewType, $Property, $Filter, $Id)
    $global:DiscoveryGetViewCalls.Add($ViewType)
    if ($Filter -and $ViewType -eq 'VirtualMachine') { return @($global:DiscoveryViews[$ViewType] | Where-Object { $_.Config.Template }) }
    return @($global:DiscoveryViews[$ViewType])
}
function global:Get-OSCustomizationSpec {
    param($Server)
    @([pscustomobject]@{ Name = 'WIN2025-BASE'; OSType = 'Windows'; Type = 'Persistent' }, [pscustomobject]@{ Name = 'LNX-ALMA-BASE'; OSType = 'Linux'; Type = 'Persistent' },
      [pscustomobject]@{ Name = 'tmp-clone'; OSType = 'Windows'; Type = 'NonPersistent' })
}
function global:Get-ContentLibrary { param($Server) throw 'Permission to perform this operation was denied.' }

$server = [pscustomobject]@{ Name = 'vc01.east.example.com'; Version = '8.0.3'; Build = '24322831'; User = 'VSPHERE.LOCAL\svc-portal' }
$disc = Get-PortalVCenterDiscovery -Server $server
$cl = @{}; foreach ($c in $disc.clusters) { $cl[$c.name] = $c }
Assert-Test -Name 'vCenter version and build' -Condition ($disc.vcenter.version -eq '8.0.3' -and $disc.vcenter.build -eq '24322831')
Assert-Test -Name 'Datacenters and clusters (hosts, HA, DRS, datacenter)' -Condition ($disc.datacenters -contains 'DC-East' -and $cl['CL-PROD-APP'].hosts -eq 2 -and $cl['CL-PROD-APP'].drs -and $cl['CL-PROD-APP'].ha -and -not $cl['CL-MGMT-01'].drs -and $cl['CL-PROD-SQL'].datacenter -eq 'DC-East')
$h1 = $disc.hosts | Where-Object name -eq 'esx01.east.example.com'
Assert-Test -Name 'Hosts: version, cluster, vmkernel IP, DNS, NTP' -Condition ($h1.version -eq '8.0.3' -and $h1.cluster -eq 'CL-PROD-APP' -and $h1.vmkernel[0].ip -eq '10.10.0.11' -and $h1.dnsDomain -eq 'east.example.com' -and $h1.dnsServers.Count -eq 2 -and $h1.ntpServers -contains 'ntp1.east.example.com')
$ds2 = $disc.datastores | Where-Object name -eq 'DS-PROD-01'
Assert-Test -Name 'Datastores (free %, datastore cluster membership) and datastore clusters' -Condition ($ds2.datastoreCluster -eq 'DSC-PROD' -and $ds2.freePercent -eq 25 -and $ds2.datacenter -eq 'DC-East' -and $disc.datastoreClusters[0].freeGB -eq 1024)
$pgs = @{}; foreach ($p in $disc.portgroups) { $pgs[$p.name] = $p }
Assert-Test -Name 'Port groups: distributed with VLAN / trunk, uplinks excluded, standard from the hosts' -Condition ($pgs['dvpg-app-100'].vlanId -eq 100 -and $pgs['dvpg-app-100'].switch -eq 'vds-prod' -and $pgs['dvpg-trunk'].vlanId -eq 'trunk' -and -not $pgs.ContainsKey('vds-prod-uplinks') -and $pgs['Management Network'].kind -eq 'Standard' -and $pgs['Management Network'].vmkernel -and $pgs['VM Network'].hosts -eq 3)
Assert-Test -Name 'VM folders with paths (root vm folder omitted)' -Condition (@($disc.folders | ForEach-Object path) -contains 'DC-East/Portal-VMs/Linux' -and -not ($disc.folders | Where-Object name -eq 'vm') -and -not ($disc.folders | Where-Object name -eq 'host'))
Assert-Test -Name 'Templates only (with guest OS), VMs excluded' -Condition ($disc.templates.Count -eq 4 -and -not ($disc.templates | Where-Object name -eq 'APP01') -and ($disc.templates | Where-Object name -eq 'TPL-ALMA9').guestOS -eq 'AlmaLinux (64-bit)')
Assert-Test -Name 'Persistent customization specifications; unreadable content libraries become a warning' -Condition ($disc.customizationSpecs.Count -eq 2 -and $disc.contentLibraries.Count -eq 0 -and ($disc.warnings -join ' ') -match 'Content libraries')

# ---------------------------------------------------------------------------------------------------------------------
Start-TestGroup 'Discovery: mapping to site settings'
$siteValues = @((Get-PortalConfig).catalog.siteValues)
$p = Get-PortalSiteDiscoveryProposal -Discovery $disc -SiteValues $siteValues -VCenter 'vc01.east.example.com'
$f = $p.fields
Assert-Test -Name 'Display name = the single datacenter' -Condition ($f['name'] -eq 'DC-East')
Assert-Test -Name 'All clusters allowed; APP / DB clusters by name' -Condition (@($f['defaults.allowedClusters']).Count -eq 3 -and $f['defaults.workloadClusters.App'] -eq 'CL-PROD-APP' -and $f['defaults.workloadClusters.DB'] -eq 'CL-PROD-SQL')
Assert-Test -Name 'VM folder: existing portal folder preferred' -Condition ($f['defaults.vmFolder'] -eq 'Portal-VMs')
Assert-Test -Name 'DNS domain and servers from the hosts' -Condition ($f['defaults.dnsDomain'] -eq 'east.example.com' -and ($f['defaults.dnsServers'] -join ',') -eq '10.10.0.53,10.10.1.53')
Assert-Test -Name 'Match-all port group filter and datastore floor' -Condition ($f['defaults.portgroupFilter'] -eq '.*' -and $f['defaults.minDatastoreFreePercent'] -eq 15)
Assert-Test -Name 'Templates by OS: Windows 2025 preferred over 2022, AlmaLinux over Ubuntu' -Condition ($f['catalogValues.windowsTemplate'] -eq 'TPL-WIN2025-STD' -and $f['catalogValues.linuxTemplate'] -eq 'TPL-ALMA9')
Assert-Test -Name 'Customization specifications by OS type; media path not guessed' -Condition ($f['catalogValues.windowsCustomizationSpec'] -eq 'WIN2025-BASE' -and $f['catalogValues.linuxCustomizationSpec'] -eq 'LNX-ALMA-BASE' -and -not $f.Contains('catalogValues.sqlServerMediaPath'))

$bare = [ordered]@{ datacenters = @('DC-A', 'DC-B'); clusters = @(@{ name = 'Cluster-MGMT' }, @{ name = 'Cluster-Prod' }); hosts = @(@{ name = 'esx1.lab.example.org'; dnsServers = @() }); folders = @(); templates = @(); customizationSpecs = @() }
$p2 = Get-PortalSiteDiscoveryProposal -Discovery $bare -SiteValues $siteValues -VCenter 'vcsa.lab.example.org'
Assert-Test -Name 'No APP/DB names: first non-management cluster for both, with a note' -Condition ($p2.fields['defaults.workloadClusters.App'] -eq 'Cluster-Prod' -and $p2.fields['defaults.workloadClusters.DB'] -eq 'Cluster-Prod' -and ($p2.notes -join ' ') -match 'DB / SQL')
Assert-Test -Name 'Missing folder suggested (not created); name = vCenter short name with several datacenters' -Condition ($p2.fields['defaults.vmFolder'] -eq 'Portal-Provisioned' -and ($p2.notes -join ' ') -match 'does not create folders' -and $p2.fields['name'] -eq 'vcsa')
Assert-Test -Name 'DNS domain derived from the host FQDN; no templates -> notes' -Condition ($p2.fields['defaults.dnsDomain'] -eq 'lab.example.org' -and -not $p2.fields.Contains('catalogValues.windowsTemplate') -and ($p2.notes -join ' ') -match 'No windows template')

# ---------------------------------------------------------------------------------------------------------------------
Start-TestGroup 'Discovery: merge rules (never overwrite manual edits silently)'
$site = [ordered]@{ code = 'EAST'; name = 'EAST'; defaults = [ordered]@{ vmFolder = 'Portal-Provisioned'; dnsDomain = ''; dnsServers = @(); minDatastoreFreePercent = 15; allowedClusters = @(); portgroupFilter = '.*'; workloadClusters = [ordered]@{ App = ''; DB = '' } }
                    catalogValues = [ordered]@{ windowsTemplate = 'TBD-TPL-WIN2025'; windowsCustomizationSpec = 'TBD-WIN2025-BASE'; linuxTemplate = 'TBD-TPL-ALMALINUX'; linuxCustomizationSpec = 'TBD-ALMALINUX-BASE'; sqlServerMediaPath = 'TBD-\\fs\SQL' } }
$ch = @(Merge-PortalSiteDiscovery -Site $site -Fields $p.fields)
$act = @{}; foreach ($c in $ch) { $act[$c.field] = $c.action }
Assert-Test -Name 'Empty / TBD / creation defaults are filled' -Condition ($site.name -eq 'DC-East' -and $site.defaults.vmFolder -eq 'Portal-VMs' -and $site.catalogValues.windowsTemplate -eq 'TPL-WIN2025-STD' -and $act['defaults.vmFolder'] -eq 'filled' -and $act['defaults.workloadClusters.App'] -eq 'filled')
Assert-Test -Name 'Unchanged values reported as unchanged; undiscoverable values untouched' -Condition ($act['defaults.portgroupFilter'] -eq 'unchanged' -and $site.catalogValues.sqlServerMediaPath -eq 'TBD-\\fs\SQL')
Assert-Test -Name 'Applied values remembered' -Condition ($site.discovery.applied['defaults.vmFolder'] -eq 'Portal-VMs' -and @($site.discovery.applied['defaults.allowedClusters']).Count -eq 3)

# Manual edits, then a re-discovery with changed vCenter content.
$site.defaults.vmFolder = 'Ops-Built'; $site.defaults.minDatastoreFreePercent = 20; $site.defaults.workloadClusters.DB = 'CL-MGMT-01'
$global:DiscoveryViews.VirtualMachine += (& $o @{ MoRef = 'vm-6'; Name = 'TPL-WIN2025-DC'; Config = (& $o @{ Template = $true; GuestId = 'windows2022srvNext_64Guest'; GuestFullName = 'Microsoft Windows Server 2025 (64-bit)' }) })
$global:DiscoveryViews.ClusterComputeResource += (& $o @{ MoRef = 'Cluster-4'; Name = 'CL-PROD-WEB'; Parent = 'Folder-host1'; Host = @(); ConfigurationEx = $null; Summary = $null })
$disc2 = Get-PortalVCenterDiscovery -Server $server
$p3 = Get-PortalSiteDiscoveryProposal -Discovery $disc2 -SiteValues $siteValues -VCenter 'vc01.east.example.com'
$p3.fields['catalogValues.windowsTemplate'] = 'TPL-WIN2025-DC'   # a newer template
$ch2 = @(Merge-PortalSiteDiscovery -Site $site -Fields $p3.fields)
$a2 = @{}; foreach ($c in $ch2) { $a2[$c.field] = $c }
Assert-Test -Name 'Manual edit kept and reported with the discovered value' -Condition ($site.defaults.vmFolder -eq 'Ops-Built' -and $a2['defaults.vmFolder'].action -eq 'kept' -and $a2['defaults.vmFolder'].discovered -eq 'Portal-VMs' -and $a2['defaults.workloadClusters.DB'].action -eq 'kept' -and $site.defaults.workloadClusters.DB -eq 'CL-MGMT-01')
Assert-Test -Name 'Values still at their discovered value are updated' -Condition ($site.catalogValues.windowsTemplate -eq 'TPL-WIN2025-DC' -and $a2['catalogValues.windowsTemplate'].action -eq 'updated' -and @($site.defaults.allowedClusters).Count -eq 4 -and $a2['defaults.allowedClusters'].action -eq 'updated')
Assert-Test -Name 'Soft defaults (datastore floor) changed by hand are left alone silently' -Condition ($site.defaults.minDatastoreFreePercent -eq 20 -and -not $a2.ContainsKey('defaults.minDatastoreFreePercent'))
$ch3 = @(Merge-PortalSiteDiscovery -Site $site -Fields $p3.fields -Overwrite @('defaults.vmFolder'))
Assert-Test -Name 'Overwrite applies only the listed field' -Condition ($site.defaults.vmFolder -eq 'Portal-VMs' -and (@($ch3 | Where-Object action -eq 'overwritten').field -join ',') -eq 'defaults.vmFolder' -and $site.defaults.workloadClusters.DB -eq 'CL-MGMT-01')
$init = [ordered]@{ code = 'DC1'; name = 'Primary Datacenter'; defaults = [ordered]@{ vmFolder = 'X'; workloadClusters = [ordered]@{ App = 'CL-APP-01'; DB = 'CL-DB-01' } } }
$null = Merge-PortalSiteDiscovery -Site $init -Fields $p.fields -Initial
Assert-Test -Name 'Initial (new or never-connected site) applies every discovered value' -Condition ($init.name -eq 'DC-East' -and $init.defaults.vmFolder -eq 'Portal-VMs' -and $init.defaults.workloadClusters.App -eq 'CL-PROD-APP')
$disc2['ok'] = $true
$sum = Get-PortalDiscoverySummary -Discovery $disc2
Assert-Test -Name 'Summary: counts, host versions, NTP' -Condition ($sum.counts.hosts -eq 3 -and $sum.counts.distributedPortgroups -eq 2 -and $sum.counts.templates -eq 5 -and ($sum.hostVersions -join ',') -eq '8.0.3' -and $sum.ntpServers.Count -eq 2 -and $sum.version -eq '8.0.3 build 24322831')

Start-TestGroup 'Discovery: site code proposal'
Assert-Test -Name 'Site code from the host name' -Condition ((New-PortalSiteCode -Address 'vcenter-dal-01.corp.example.com') -eq 'DAL01' -and (New-PortalSiteCode -Address 'vc01.corp') -eq 'VC01' -and (New-PortalSiteCode -Address '10.1.2.30') -eq 'VC30')
Assert-Test -Name 'Site code: long names truncated, collisions numbered' -Condition ((New-PortalSiteCode -Address 'chicago-datacenter.example.com') -eq 'CHICAGOD' -and (New-PortalSiteCode -Address 'vc01.corp' -Existing @('VC01')) -eq 'VC012')

# ---------------------------------------------------------------------------------------------------------------------
Start-TestGroup 'Discovery: Aria Operations (REST transport stub)'
$sources = @(
    [ordered]@{ id = 's1'; name = 'CORP-AD'; sourceType = @{ name = 'ACTIVE_DIRECTORY' }; property = @(@{ name = 'domain'; value = 'corp.example.com' }, @{ name = 'baseDN'; value = 'DC=corp,DC=example,DC=com' }) },
    [ordered]@{ id = 's2'; name = 'Partner LDAP'; sourceType = @{ name = 'OPEN_LDAP' }; property = @(@{ name = 'host'; value = 'ldap.partner.example.net' }) })
Assert-Test -Name 'Auth source: no domain part -> local' -Condition ((Resolve-PortalAriaAuthSource -Username 'admin' -Sources $sources).name -eq 'local')
Assert-Test -Name 'Auth source: UPN domain matches a source property' -Condition ((Resolve-PortalAriaAuthSource -Username 'svc-ops@corp.example.com' -Sources $sources).name -eq 'CORP-AD')
Assert-Test -Name 'Auth source: DOMAIN\user matches the source name' -Condition ((Resolve-PortalAriaAuthSource -Username 'CORP-AD\svc-ops' -Sources $sources).name -eq 'CORP-AD')
$nm = Resolve-PortalAriaAuthSource -Username 'svc@other.example.org' -Sources $sources
Assert-Test -Name 'Auth source: no match among several -> local, not matched' -Condition ($nm.name -eq 'local' -and -not $nm.matched -and $nm.reason -match 'CORP-AD')
Assert-Test -Name 'Auth source: a single directory source is used' -Condition ((Resolve-PortalAriaAuthSource -Username 'svc@other.example.org' -Sources @($sources[0])).name -eq 'CORP-AD')

$global:AriaStub = @{ Untrusted = $false; SourcesNeedToken = $false; Calls = [System.Collections.Generic.List[string]]::new(); Bodies = [System.Collections.Generic.List[object]]::new(); Sources = $sources }
$ariaTransport = {
    param($Method, $Path, $Body, $OutFile, $Aria)
    $s = $global:AriaStub
    $s.Calls.Add("$($Method.ToUpper()) $Path")
    if ($s.Untrusted -and -not $Aria.SkipCertificateCheck) { throw 'The SSL connection could not be established, see inner exception. The remote certificate is invalid because of errors in the certificate chain: UntrustedRoot' }
    $j = { param($v) $v | ConvertTo-Json -Depth 10 | ConvertFrom-Json }
    switch -Wildcard ("$($Method.ToUpper()) $Path") {
        'GET /versions/current' { return (& $j @{ releaseName = 'VCF Operations 9.0.1' }) }
        'GET /auth/sources' { if ($s.SourcesNeedToken -and -not $Aria.Token) { throw "Aria Operations Get $Path failed (HTTP 401): Unauthorized" }; return (& $j @{ sources = $s.Sources }) }
        'POST /auth/token/acquire' {
            $s.Bodies.Add($Body)
            if ($Body.password -ne 'S3cret-Ar1a!' -or [string]$Body['authSource'] -ne [string]$s.Expect) { throw "Aria Operations Post $Path failed (HTTP 401): Unauthorized" }
            return (& $j @{ token = 'tok-123'; validity = 1893456000000 })
        }
        'POST /auth/token/release' { return $null }
        'GET /reportdefinitions*' { return (& $j @{ reportDefinitions = @(
            @{ id = 'd-vm'; name = 'VM Troubleshooting'; subject = @('VirtualMachine') }, @{ id = 'd-cl'; name = 'Cluster Capacity'; subject = @('ClusterComputeResource') },
            @{ id = 'd-ds'; name = 'Datastore Inventory'; subject = @('Datastore') }) }) }
        'GET /resources?resourceKind=VirtualMachine*' { return (& $j @{ pageInfo = @{ totalCount = 812 } }) }
        default { throw "Aria Operations $Method $Path failed (HTTP 404): no fake route." }
    }
}
$cred = [pscredential]::new('svc-ops@corp.example.com', (ConvertTo-SecureString 'S3cret-Ar1a!' -AsPlainText -Force))
$global:AriaStub.Expect = 'CORP-AD'
$ad = Invoke-PortalAriaDiscovery -Endpoint 'https://ops01.corp.example.com/ui/' -Credential $cred -Transport $ariaTransport
Assert-Test -Name 'Aria: trusted certificate -> Fail; version; auth source by domain' -Condition ($ad.ok -and $ad.certificateTrusted -and $ad.invalidCertificateAction -eq 'Fail' -and $ad.version -eq 'VCF Operations 9.0.1' -and $ad.authSource -eq 'CORP-AD' -and $ad.endpoint -eq 'ops01.corp.example.com')
Assert-Test -Name 'Aria: report definitions synced; VM / host / cluster ones proposed' -Condition ($ad.reportDefinitions.Count -eq 3 -and (@($ad.proposedReports | ForEach-Object id) -join ',') -eq 'd-cl,d-vm' -and $ad.virtualMachines -eq 812)
Assert-Test -Name 'Aria: token released, password never in the result' -Condition ($global:AriaStub.Calls -contains 'POST /auth/token/release' -and (($ad | ConvertTo-Json -Depth 10) -notmatch 'S3cret-Ar1a'))

$global:AriaStub.Untrusted = $true; $global:AriaStub.Calls.Clear()
$ad2 = Invoke-PortalAriaDiscovery -Endpoint 'ops01.corp.example.com' -Credential $cred -Transport $ariaTransport
Assert-Test -Name 'Aria: untrusted certificate -> Ignore with a warning' -Condition ($ad2.ok -and -not $ad2.certificateTrusted -and $ad2.invalidCertificateAction -eq 'Ignore' -and ($ad2.warnings -join ' ') -match 'not trusted')

$global:AriaStub.Untrusted = $false; $global:AriaStub.SourcesNeedToken = $true; $global:AriaStub.Bodies.Clear()
$ad3 = Invoke-PortalAriaDiscovery -Endpoint 'ops01.corp.example.com' -Credential ([pscredential]::new('svc-ops@CORP-AD', (ConvertTo-SecureString 'S3cret-Ar1a!' -AsPlainText -Force))) -Transport $ariaTransport
Assert-Test -Name 'Aria: sources behind authentication -> domain tried as the source name, then listed' -Condition ($ad3.ok -and $ad3.authSource -eq 'CORP-AD' -and $ad3.authSources.Count -eq 2)

$global:AriaStub.SourcesNeedToken = $false; $global:AriaStub.Expect = $null; $global:AriaStub.Bodies.Clear()
$ad4 = Invoke-PortalAriaDiscovery -Endpoint 'ops01.corp.example.com' -Credential ([pscredential]::new('admin', (ConvertTo-SecureString 'S3cret-Ar1a!' -AsPlainText -Force))) -Transport $ariaTransport
Assert-Test -Name 'Aria: local account signs in without an auth source' -Condition ($ad4.ok -and $ad4.authSource -eq 'local' -and -not $global:AriaStub.Bodies[0].Contains('authSource'))

$global:AriaStub.Expect = 'CORP-AD'
$e = try { $null = Invoke-PortalAriaDiscovery -Endpoint 'ops01.corp.example.com' -Credential ([pscredential]::new('svc-ops@corp.example.com', (ConvertTo-SecureString 'wrong-pw' -AsPlainText -Force))) -Transport $ariaTransport; '' } catch { $_.Exception.Message }
Assert-Test -Name 'Aria: failed sign-in reported (no secret in the message)' -Condition ($e -match 'sign-in failed' -and $e -notmatch 'wrong-pw')
$e = try { $null = Invoke-PortalAriaDiscovery -Endpoint 'ops 01' -Credential $cred -Transport $ariaTransport; '' } catch { $_.Exception.Message }
Assert-Test -Name 'Aria: endpoint validated' -Condition ($e -match 'not a valid host name')

# Clean up the stubs and modules so later test files start from the same state.
foreach ($fn in 'Get-View', 'Get-OSCustomizationSpec', 'Get-ContentLibrary') { Remove-Item -LiteralPath "function:global:$fn" -ErrorAction SilentlyContinue }
if (-not $hadVsphere) { Remove-Module Portal.Vsphere -ErrorAction SilentlyContinue }
if (-not $hadSites) { Remove-Module Portal.Sites -ErrorAction SilentlyContinue }
