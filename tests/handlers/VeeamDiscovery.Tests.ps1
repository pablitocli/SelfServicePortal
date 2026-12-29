#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of Admin > Migration > "Connect Veeam Backup & Replication": the discovery mapping
    (Get-MigVeeamDiscovery against stubs of the Veeam cmdlets), the suggestions and the auto-fill of operations.migration,
    the vault credential (password never in the config / snapshot / audit), and the out-of-process runner on a
    non-Windows portal (clear message, the save is kept, the last good discovery is kept).
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Veeam discovery'
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Vault.psm1') -Force -Global -DisableNameChecking   # undo the vault stubs of earlier files
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Sites.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking
Import-Module (Join-Path $global:SspHandlerTestRoot 'modules/Portal.Migration.psm1') -Force -Global -DisableNameChecking

$vdCfgPath = Join-Path $global:SspHandlerTestRoot 'config/portal.config.json'
$vdCfgBackup = Get-Content -LiteralPath $vdCfgPath -Raw
$vdSite = { param($c, $vc) $s = New-TestSite -Code $c; $s.vcenter = $vc; $s }
Update-PortalConfig -Mutate {
    param($c)
    $c['sites'] = @((& $vdSite 'SRC1' 'vc-src1.test.local'), (& $vdSite 'TGT1' 'vc-tgt1.test.local'), (& $vdSite 'OTH1' 'vc-oth.test.local'))
    if (-not $c.Contains('operations')) { $c['operations'] = [ordered]@{} }
    $c.operations['migration'] = Get-PortalMigrationDefaults
}
$vdSnap = Join-Path (Get-PortalPath -Name Migration) 'veeam-discovery.json'
Remove-Item -LiteralPath $vdSnap -ErrorAction SilentlyContinue
$vdPassword = 'Vbr-Secret-Pa55!'

#region Stubs of the Veeam cmdlets ---------------------------------------------------------------------------
function global:New-VdRepo {
    param([string] $Name, [double] $FreeGB, [double] $TotalGB, [switch] $Plain, [switch] $Off)
    $o = [pscustomobject]@{ Name = $Name; Type = 'WinLocal'; Path = "D:\Backups\$Name"; Host = [pscustomobject]@{ Name = 'repo01.test.local' }; IsUnavailable = [bool]$Off }
    if ($Plain) { $o | Add-Member -NotePropertyName FreeSpace -NotePropertyValue ([int64]($FreeGB * 1GB)); $o | Add-Member -NotePropertyName TotalSpace -NotePropertyValue ([int64]($TotalGB * 1GB)) }
    else {
        $c = [pscustomobject]@{ CachedFreeSpace = [pscustomobject]@{ InBytes = [int64]($FreeGB * 1GB) }; CachedTotalSpace = [pscustomobject]@{ InBytes = [int64]($TotalGB * 1GB) } }
        $o | Add-Member -NotePropertyName Container -NotePropertyValue $c
        $o | Add-Member -MemberType ScriptMethod -Name GetContainer -Value { $this.Container }
    }
    $o
}
$global:VdRepos = @(
    (New-VdRepo 'Default Backup Repository' 50 200), (New-VdRepo 'REPO-SMALL' 2048 4096 -Plain), (New-VdRepo 'REPO-BIG' 9216 20480),
    (New-VdRepo 'EXT-A' 5120 10240), (New-VdRepo 'EXT-B' 5120 10240), (New-VdRepo 'REPO-OFF' 20480 40960 -Off))
$global:VdSobr = @([pscustomobject]@{ Name = 'SOBR-01'; Extent = @([pscustomobject]@{ Name = 'EXT-A'; Repository = $global:VdRepos[3] }, [pscustomobject]@{ Name = 'EXT-B'; Repository = $global:VdRepos[4] }) })
function global:Get-VBRBackupRepository { param([switch] $ScaleOut, [Parameter(ValueFromRemainingArguments)] $Rest) if ($ScaleOut) { $global:VdSobr } else { $global:VdRepos } }
function global:Get-VBRServerSession { param([Parameter(ValueFromRemainingArguments)] $Rest) [pscustomobject]@{ Server = 'vbr01.test.local'; Port = 9392; User = 'TEST\svc-veeam'; SessionId = [guid]::NewGuid() } }
function global:Get-VBRBackupServerInfo { param([Parameter(ValueFromRemainingArguments)] $Rest) [pscustomobject]@{ Build = '12.3.1.1139' } }
function global:Get-VBRInstalledLicense {
    param([Parameter(ValueFromRemainingArguments)] $Rest)
    [pscustomobject]@{ Edition = 'EnterprisePlus'; Type = 'Rental'; Status = 'Valid'; ExpirationDate = [datetime]'2027-06-30'; InstanceLicenseSummary = [pscustomobject]@{ LicensedInstancesNumber = 100; UsedInstancesNumber = 42 } }
}
$global:VdProxies = @(
    [pscustomobject]@{ Name = 'VMware Backup Proxy'; IsDisabled = $true; Host = [pscustomobject]@{ Name = 'vbr01.test.local' }; Options = [pscustomobject]@{ MaxTasksCount = 2; TransportMode = 'Auto' } }
    [pscustomobject]@{ Name = 'PRX-01'; IsDisabled = $false; Host = [pscustomobject]@{ Name = 'prx01.test.local' }; Options = [pscustomobject]@{ MaxTasksCount = 4; TransportMode = 'HotAdd' } }
    [pscustomobject]@{ Name = 'PRX-02'; IsDisabled = $false; Host = [pscustomobject]@{ Name = 'prx02.test.local' }; Options = [pscustomobject]@{ MaxTasksCount = 8; TransportMode = 'San' } })
function global:Get-VBRViProxy { param([Parameter(ValueFromRemainingArguments)] $Rest) $global:VdProxies }
$global:VdServers = @(
    [pscustomobject]@{ Id = 'g-vc1'; Name = 'vc-src1.test.local'; Type = 'VC'; ParentId = '' }
    [pscustomobject]@{ Id = 'g-vc2'; Name = 'VC-TGT1'; Type = 'VC'; ParentId = '' }
    [pscustomobject]@{ Id = 'g-vc3'; Name = 'vc-lab.test.local'; Type = 'VC'; ParentId = '' }
    [pscustomobject]@{ Id = 'g-h1'; Name = 'esx01.test.local'; Type = 'ESXi'; ParentId = 'g-vc1' }
    [pscustomobject]@{ Id = 'g-h2'; Name = '10.20.0.11'; Type = 'ESXi'; ParentId = 'g-vc2' }
    [pscustomobject]@{ Id = 'g-h3'; Name = '10.20.0.12'; Type = 'ESXi'; ParentId = 'g-vc2' }
    [pscustomobject]@{ Id = 'g-h4'; Name = 'esx-sa.test.local'; Type = 'ESXi'; ParentId = '' }
    [pscustomobject]@{ Id = 'g-w1'; Name = 'prx01.test.local'; Type = 'Windows'; ParentId = '' }
    [pscustomobject]@{ Id = 'g-l1'; Name = 'repo-linux.test.local'; Type = 'Linux'; ParentId = '' })
function global:Get-VBRServer { param([Parameter(ValueFromRemainingArguments)] $Rest) $global:VdServers }
$vdJob1 = [pscustomobject]@{ Name = 'Prod-Daily'; JobType = 'Backup'; IsScheduleEnabled = $true; LatestRunLocal = [datetime]'2026-11-04T22:00:00' }
$vdJob1 | Add-Member -MemberType ScriptMethod -Name GetObjectsInJob -Value {
    @(1..3 | ForEach-Object { [pscustomobject]@{ Name = "APP0$_"; Type = 'Include'; Location = "vc-src1.test.local\DC-A\CL1\APP0$_" } }) + @([pscustomobject]@{ Name = 'TMP'; Type = 'Exclude'; Location = 'vc-src1.test.local\DC-A\CL1\TMP' })
}
$vdJob1 | Add-Member -MemberType ScriptMethod -Name GetLastResult -Value { 'Success' }
$vdJob1 | Add-Member -MemberType ScriptMethod -Name GetTargetRepository -Value { [pscustomobject]@{ Name = 'REPO-BIG' } }
$vdJob2 = [pscustomobject]@{ Name = 'Copy-Job'; JobType = 'BackupSync'; IsScheduleEnabled = $false; LastResult = 'Failed' }
$vdJob2 | Add-Member -MemberType ScriptMethod -Name GetObjectsInJob -Value { throw 'not supported for this job type' }
$global:VdJobs = @($vdJob1, $vdJob2)
function global:Get-VBRJob { param([Parameter(ValueFromRemainingArguments)] $Rest) $global:VdJobs }
function global:Get-VBRJobObject { param($Job, [Parameter(ValueFromRemainingArguments)] $Rest) @() }
#endregion

#region Discovery mapping ------------------------------------------------------------------------------------
$d = Get-MigVeeamDiscovery
$repo = { param($n) @($d.repositories) | Where-Object { $_.name -eq $n } | Select-Object -First 1 }
Assert-Test -Name 'Discovery: server, version 12.3 from the build, license summary' -Condition ($d.ok -and $d.server -eq 'vbr01.test.local' -and $d.version -eq '12.3' -and $d.build -eq '12.3.1.1139' -and
    $d.license.edition -eq 'EnterprisePlus' -and $d.license.expiresAt -eq '2027-06-30' -and $d.license.instancesUsed -eq 42 -and $d.license.instancesLicensed -eq 100) -Detail "$($d.version) $($d.license | ConvertTo-Json -Compress)"
$sobr = & $repo 'SOBR-01'
Assert-Test -Name 'Discovery: scale-out repository = sum of its extents, extents marked' -Condition ($sobr.scaleOut -and $sobr.freeBytes -eq [int64](10240 * 1GB) -and $sobr.totalBytes -eq [int64](20480 * 1GB) -and
    (@($sobr.extents) -join ',') -eq 'EXT-A,EXT-B' -and (& $repo 'EXT-A').extentOf -eq 'SOBR-01' -and -not (& $repo 'REPO-BIG').extentOf) -Detail ($sobr | ConvertTo-Json -Compress)
Assert-Test -Name 'Discovery: free space from the cached container and from plain properties; unavailable flagged' -Condition (@($d.repositories).Count -eq 7 -and
    (& $repo 'REPO-BIG').freeBytes -eq [int64](9216 * 1GB) -and (& $repo 'REPO-SMALL').freeBytes -eq [int64](2048 * 1GB) -and (& $repo 'REPO-SMALL').totalBytes -eq [int64](4096 * 1GB) -and
    (& $repo 'REPO-OFF').available -eq $false -and (& $repo 'REPO-BIG').host -eq 'repo01.test.local')
$p2 = @($d.proxies) | Where-Object { $_.name -eq 'PRX-02' }
Assert-Test -Name 'Discovery: VMware proxies with enabled state, max tasks and transport mode' -Condition (@($d.proxies).Count -eq 3 -and $p2.enabled -and $p2.maxTasks -eq 8 -and $p2.transportMode -eq 'San' -and
    -not (@($d.proxies) | Where-Object { $_.name -eq 'VMware Backup Proxy' }).enabled)
$vc2 = @($d.vcenters) | Where-Object { $_.name -eq 'VC-TGT1' }
Assert-Test -Name 'Discovery: vCenters with their ESXi hosts (IP-named hosts counted), stand-alone hosts, other servers by type' -Condition (@($d.vcenters).Count -eq 3 -and
    @((@($d.vcenters) | Where-Object { $_.name -eq 'vc-src1.test.local' }).esxiHosts).Count -eq 1 -and @($vc2.esxiHosts).Count -eq 2 -and $vc2.esxiByIp -eq 2 -and
    @($d.esxiHosts).Count -eq 1 -and $d.esxiHosts[0].name -eq 'esx-sa.test.local' -and $d.otherServers['Windows'] -eq 1 -and $d.otherServers['Linux'] -eq 1)
$j1 = @($d.jobs) | Where-Object { $_.name -eq 'Prod-Daily' }; $j2 = @($d.jobs) | Where-Object { $_.name -eq 'Copy-Job' }
Assert-Test -Name 'Discovery: jobs with VM count (exclusions not counted), vCenters, last result, repository' -Condition ($d.jobCount -eq 2 -and -not $d.jobsTruncated -and $j1.vms -eq 3 -and
    (@($j1.vcenters) -join ',') -eq 'vc-src1.test.local' -and $j1.lastResult -eq 'Success' -and $j1.repository -eq 'REPO-BIG' -and $j1.enabled -and $j1.lastRun -and
    $j2.vms -eq 0 -and $j2.lastResult -eq 'Failed' -and -not $j2.enabled -and $j2.repository -eq '') -Detail ($d.jobs | ConvertTo-Json -Compress -Depth 5)
Assert-Test -Name 'Discovery: complete without warnings' -Condition (@($d.warnings).Count -eq 0) -Detail (@($d.warnings) -join ' | ')

$dT = Get-MigVeeamDiscovery -MaxJobs 1
# A real VBR returns single objects (one job, one server, one SOBR extent), not arrays: StrictMode must not fail on .Count.
$keep = @{ jobs = $global:VdJobs; servers = $global:VdServers; sobr = $global:VdSobr }
$global:VdJobs = $vdJob1; $global:VdServers = $global:VdServers[0]
$global:VdSobr = [pscustomobject]@{ Name = 'SOBR-01'; Extent = [pscustomobject]@{ Name = 'EXT-A'; Repository = $global:VdRepos[3] } }
$d1 = try { Get-MigVeeamDiscovery } catch { $_.Exception.Message }
Assert-Test -Name 'Discovery: single job / server / extent (no arrays) works under StrictMode' -Condition ($d1 -is [System.Collections.IDictionary] -and $d1.jobCount -eq 1 -and @($d1.jobs).Count -eq 1) -Detail "$d1"
$global:VdJobs = @(); $d0 = try { Get-MigVeeamDiscovery } catch { $_.Exception.Message }
Assert-Test -Name 'Discovery: no job at all works under StrictMode' -Condition ($d0 -is [System.Collections.IDictionary] -and $d0.jobCount -eq 0) -Detail "$d0"
$global:VdJobs = $keep.jobs; $global:VdServers = $keep.servers; $global:VdSobr = $keep.sobr
Assert-Test -Name 'Discovery: -MaxJobs limits the jobs read in detail, the total is kept' -Condition (@($dT.jobs).Count -eq 1 -and $dT.jobCount -eq 2 -and $dT.jobsTruncated)
function global:Get-VBRInstalledLicense { param([Parameter(ValueFromRemainingArguments)] $Rest) throw 'Access denied to the license.' }
$dW = Get-MigVeeamDiscovery
Assert-Test -Name 'Discovery: a failing cmdlet is a warning, the other sections are still read' -Condition ($dW.ok -and $null -eq $dW.license -and (@($dW.warnings) -join ' ') -match 'License: Access denied' -and @($dW.repositories).Count -eq 7)
#endregion

#region Suggestions ------------------------------------------------------------------------------------------
$set0 = Get-PortalMigrationSettings
$sg = Get-PortalMigrationVeeamSuggestion -Discovery $d -Settings $set0
Assert-Test -Name 'Suggest: repository = most free space; a standard repository within 10 % beats the scale-out one' -Condition ($sg.repository.value -eq 'REPO-BIG' -and $sg.repository.changed -and $sg.repository.reason -match 'most free space') -Detail $sg.repository.reason
$dBig = Get-MigVeeamDiscovery; (@($dBig.repositories) | Where-Object { $_.name -eq 'REPO-BIG' }).freeBytes = [int64](5000 * 1GB)
Assert-Test -Name 'Suggest: the scale-out repository when it has clearly more free space; extents and unavailable repositories never' -Condition ((Get-PortalMigrationVeeamSuggestion -Discovery $dBig -Settings $set0).repository.value -eq 'SOBR-01')
$dDef = Get-MigVeeamDiscovery; $dDef.repositories = @(@($dDef.repositories) | Where-Object { $_.name -in 'Default Backup Repository', 'EXT-A', 'REPO-OFF' })
Assert-Test -Name 'Suggest: the default repository only when it is the only job target' -Condition ((Get-PortalMigrationVeeamSuggestion -Discovery $dDef -Settings $set0).repository.value -eq 'Default Backup Repository')
$setK = Get-PortalMigrationSettings; $setK.veeam.jobProfile.repository = 'repo-small'; $setK.veeam.jobProfile.proxyName = 'PRX-01'
$sgK = Get-PortalMigrationVeeamSuggestion -Discovery $d -Settings $setK
Assert-Test -Name 'Suggest: a configured repository / proxy that Veeam still has is kept' -Condition ($sgK.repository.value -eq 'REPO-SMALL' -and $sgK.repository.reason -match '^Kept' -and $sgK.proxyName.value -eq 'PRX-01' -and -not $sgK.proxyName.changed)
$setX = Get-PortalMigrationSettings; $setX.veeam.jobProfile.repository = 'EXT-A'; $setX.veeam.jobProfile.proxyName = 'VMware Backup Proxy'
$sgX = Get-PortalMigrationVeeamSuggestion -Discovery $d -Settings $setX
Assert-Test -Name 'Suggest: an extent / a disabled proxy in the settings is replaced, with the reason' -Condition ($sgX.repository.value -eq 'REPO-BIG' -and $sgX.repository.reason -match "'EXT-A' is not a repository a job can use" -and $sgX.proxyName.value -eq '' -and $sgX.proxyName.changed) -Detail $sgX.repository.reason
Assert-Test -Name 'Suggest: several enabled proxies = automatic selection' -Condition ($sg.proxyName.value -eq '' -and -not $sg.proxyName.changed -and $sg.proxyName.reason -match '2 enabled VMware proxies \(12 tasks')
$dOne = Get-MigVeeamDiscovery; $dOne.proxies = @(@($dOne.proxies) | Where-Object { $_.name -ne 'PRX-02' })
$dNone = Get-MigVeeamDiscovery; $dNone.proxies = @(@($dNone.proxies) | Where-Object { -not $_.enabled })
$sgNone = Get-PortalMigrationVeeamSuggestion -Discovery $dNone -Settings $set0
Assert-Test -Name 'Suggest: the only enabled proxy by name; none enabled = warning' -Condition ((Get-PortalMigrationVeeamSuggestion -Discovery $dOne -Settings $set0).proxyName.value -eq 'PRX-01' -and
    $sgNone.proxyName.value -eq '' -and (@($sgNone.warnings) -join ' ') -match 'No enabled VMware backup proxy')
$row = { param($c) @($sg.sites.rows) | Where-Object { $_.code -eq $c } | Select-Object -First 1 }
Assert-Test -Name 'Suggest: portal sites matched to the vCenters Veeam manages (FQDN or short name), unmatched ones listed' -Condition ((& $row 'SRC1').managed -and (& $row 'SRC1').jobs -eq 1 -and (& $row 'SRC1').jobVms -eq 3 -and
    (& $row 'TGT1').managed -and (& $row 'TGT1').veeamName -eq 'VC-TGT1' -and (& $row 'TGT1').esxiByIp -eq 2 -and -not (& $row 'OTH1').managed -and (@($sg.sites.unmatchedVCenters) -join ',') -eq 'vc-lab.test.local')
Assert-Test -Name 'Suggest: sources = managed sites with jobs, targets = managed sites without (to confirm)' -Condition ((@($sg.sites.sourceSites) -join ',') -eq 'SRC1' -and (@($sg.sites.targetSites) -join ',') -eq 'TGT1' -and $sg.sites.reason -match 'Confirm')
Assert-Test -Name 'Suggest: restore host name never filled; target hosts known by IP are shown' -Condition ($sg.targetServerName.value -eq '' -and -not $sg.targetServerName.changed -and @($sg.targetServerName.hostsByIp).Count -eq 1 -and
    $sg.targetServerName.hostsByIp[0].site -eq 'TGT1' -and (@($sg.targetServerName.hostsByIp[0].hosts) -join ',') -eq '10.20.0.11,10.20.0.12' -and $sg.targetServerName.reason -match 'by IP')
$dNoJobs = Get-MigVeeamDiscovery; $dNoJobs.jobs = @()
$sgNo = Get-PortalMigrationVeeamSuggestion -Discovery $dNoJobs -Settings $set0
Assert-Test -Name 'Suggest: no direction suggested when the jobs do not tell it' -Condition (@($sgNo.sites.sourceSites).Count -eq 0 -and @($sgNo.sites.targetSites).Count -eq 0 -and $sgNo.sites.reason -match 'SRC1, TGT1')
$setO = Get-PortalMigrationSettings; $setO.sourceSites = @('OTH1')
Assert-Test -Name 'Suggest: a migration site whose vCenter Veeam does not manage is a warning' -Condition ((@((Get-PortalMigrationVeeamSuggestion -Discovery $d -Settings $setO).warnings) -join ' ') -match 'Site OTH1 .*\(vc-oth\.test\.local\)')
#endregion

#region Auto-fill --------------------------------------------------------------------------------------------
$af = Set-PortalMigrationVeeamAutoFill -Discovery $d -Actor 'tester'
$saved = Get-PortalMigrationSettings
Assert-Test -Name 'Auto-fill: repository saved, proxy left automatic, sites only suggested' -Condition (@($af.changes).Count -eq 1 -and $af.changes[0].setting -eq 'veeam.jobProfile.repository' -and
    $saved.veeam.jobProfile.repository -eq 'REPO-BIG' -and $saved.veeam.jobProfile.proxyName -eq '' -and @($saved.sourceSites).Count -eq 0 -and @($saved.targetSites).Count -eq 0 -and $saved.veeam.targetServerName -eq '') -Detail ($af.changes | ConvertTo-Json -Compress)
$af2 = Set-PortalMigrationVeeamAutoFill -Discovery $d -Actor 'tester'
Assert-Test -Name 'Auto-fill: a second run changes nothing' -Condition (@($af2.changes).Count -eq 0 -and -not $af2.suggestions.repository.changed)
#endregion

#region Connect: validation, vault credential, non-Windows discovery ------------------------------------------
$err = { param($sb) try { & $sb; $null } catch { $_.Exception } }
$e1 = & $err { Connect-PortalMigrationVeeam -Server 'bad host!' -Port 70000 -Username 'TEST\svc-veeam' -Password '' -Actor 'tester' }
Assert-Test -Name 'Connect: invalid server / port / missing password = 422 with fields' -Condition ($e1 -and $e1.Data['status'] -eq 422 -and $e1.Data['fields'].Contains('server') -and $e1.Data['fields'].Contains('port') -and $e1.Data['fields'].Contains('password'))
$e2 = & $err { Invoke-PortalMigrationVeeamDiscovery -Actor 'tester' }
Assert-Test -Name 'Discover: refused (409) before a server is connected' -Condition ($e2 -and $e2.Data['status'] -eq 409)

$res = Connect-PortalMigrationVeeam -Server 'vbr02.test.local' -Port 9401 -Username 'TEST\svc-veeam' -Password $vdPassword -Actor 'tester' -TimeoutSeconds 60
$after = Get-PortalMigrationSettings
Assert-Test -Name 'Connect: server, port and vault id saved even when the discovery cannot run' -Condition ($after.veeam.server -eq 'vbr02.test.local' -and $after.veeam.port -eq 9401 -and -not $after.veeam.useCurrentUser -and
    $after.credentials.veeam -eq 'migration-veeam' -and $res.connection.server -eq 'vbr02.test.local' -and $res.credential.exists -and $res.credential.username -eq 'TEST\svc-veeam')
if (-not $IsWindows) {
    Assert-Test -Name 'Connect (Linux): discovery not supported, clear message, snapshot written' -Condition (-not $res.discovery.ok -and $res.discovery.supported -eq $false -and $res.discovery.error -match 'Windows' -and
        (Read-PortalJson -Path $vdSnap).supported -eq $false -and $null -eq $res.suggestions) -Detail ($res.discovery | ConvertTo-Json -Compress)
}
else {
    Assert-Test -Name 'Connect (Windows, no Veeam console): the discovery fails with a message, the save is kept' -Condition (-not $res.discovery.ok -and $res.discovery.error)
}
$ve = Get-PortalVaultEntry -Id 'migration-veeam'
Assert-Test -Name 'Credential: vault entry with user, VBR target, system scope and every migration step item' -Condition ($ve -and $ve.username -eq 'TEST\svc-veeam' -and $ve.target -eq 'vbr02.test.local' -and $ve.type -eq 'UsernamePassword' -and
    $ve.scope.system -and @($ve.scope.items) -contains 'migration-backup-job' -and @($ve.scope.items) -contains 'migration-restore' -and @($ve.scope.items) -contains 'migration-rollback' -and -not (@($ve.scope.items) -contains 'migration-define'))
$sec = Get-PortalVaultSecret -Id 'migration-veeam' -Purpose system -Actor 'tester'
Assert-Test -Name 'Credential: the password decrypts for the discovery (system) and for a step item' -Condition ($sec.Credential.GetNetworkCredential().Password -eq $vdPassword -and
    (Get-PortalVaultSecret -Id 'migration-veeam' -Purpose item -ItemId 'migration-readiness' -Actor 'tester').Credential.UserName -eq 'TEST\svc-veeam')
Set-PortalVaultEntry -Id 'migration-veeam' -Scope @{ system = $false; items = @('migration-backup-job', 'custom-veeam-report') } -Actor 'tester'
$null = Set-PortalMigrationVeeamCredential -Username 'TEST\svc-veeam2' -Password "$vdPassword-2" -Server 'vbr02.test.local' -Actor 'tester'
$ve2 = Get-PortalVaultEntry -Id 'migration-veeam'
Assert-Test -Name 'Credential: an update keeps the items granted by hand and versions the secret' -Condition (@($ve2.scope.items) -contains 'custom-veeam-report' -and @($ve2.scope.items) -contains 'migration-final-sync' -and $ve2.scope.system -and $ve2.version -eq 2 -and $ve2.username -eq 'TEST\svc-veeam2')
$e3 = & $err { Connect-PortalMigrationVeeam -Server 'vbr02.test.local' -Username 'TEST\other' -Actor 'tester' }
Assert-Test -Name 'Connect: a new user without its password is refused' -Condition ($e3 -and $e3.Data['status'] -eq 422 -and $e3.Data['fields'].Contains('password'))
$e4 = & $err { $null = Connect-PortalMigrationVeeam -Server 'vbr03.test.local' -Port 9392 -Username '' -Actor 'tester' -TimeoutSeconds 60 }
Assert-Test -Name 'Connect: server change without password keeps the stored account' -Condition (-not $e4 -and (Get-PortalMigrationSettings).veeam.server -eq 'vbr03.test.local' -and (Get-PortalVaultEntry -Id 'migration-veeam').version -eq 2) -Detail "$($e4.Message)"

# Re-discover after a good discovery: the good data is kept, the failed attempt is recorded next to it.
$good = Get-MigVeeamDiscovery; Write-PortalJson -Path $vdSnap -Value $good
$view = Invoke-PortalMigrationVeeamDiscovery -Actor 'tester' -TimeoutSeconds 60
Assert-Test -Name 'Re-discover: a failed / unsupported attempt keeps the last good discovery and its suggestions' -Condition ($view.discovery.ok -and $view.discovery.lastAttempt -and -not $view.discovery.lastAttempt.ok -and
    @($view.discovery.repositories).Count -eq 7 -and $view.suggestions.repository.value -eq 'REPO-BIG') -Detail ($view.discovery.lastAttempt | ConvertTo-Json -Compress)

$cfgText = Get-Content -LiteralPath $vdCfgPath -Raw
$snapText = Get-Content -LiteralPath $vdSnap -Raw
$auditText = Get-Content -LiteralPath (Get-PortalPath -Name Audit) -Raw
$viewText = $view | ConvertTo-Json -Depth 20
Assert-Test -Name 'No secret: the password is in none of config, snapshot, audit trail, API view' -Condition (-not ($cfgText + $snapText + $auditText + $viewText).Contains('Vbr-Secret') -and $viewText -notmatch '"secret"')
Assert-Test -Name 'Audit: connect, credential and discover recorded' -Condition ($auditText -match '"action":"migration.veeam.connect"' -and $auditText -match '"action":"migration.veeam.credential"' -and $auditText -match '"action":"migration.veeam.discover"')

if (-not $IsWindows) {
    $pw = (Get-Process -Id $PID).Path
    $script = Join-Path $global:SspHandlerTestRoot 'automation/Invoke-VeeamDiscovery.ps1'
    $tmpOut = Join-Path (Get-PortalPath -Name Migration) 'script-test.json'
    $env:SSP_PORTAL_ROOT = $global:SspHandlerTestRoot
    $null = & $pw -NoProfile -NonInteractive -File $script -OutFile $tmpOut 2>&1; $rc = $LASTEXITCODE
    $o = Read-PortalJson -Path $tmpOut
    Assert-Test -Name 'Script (Linux): exits 0 with supported=false and the server name' -Condition ($rc -eq 0 -and $o -and $o.supported -eq $false -and $o.server -eq 'vbr03.test.local' -and $o.error -match 'Windows')
    $null = & $pw -NoProfile -NonInteractive -File $script -OutFile (Join-Path $global:SspHandlerTestRoot 'config/evil.json') 2>&1; $rc2 = $LASTEXITCODE
    Assert-Test -Name 'Script: an output path outside data/migration is refused' -Condition ($rc2 -ne 0 -and -not (Test-Path (Join-Path $global:SspHandlerTestRoot 'config/evil.json')))
    Remove-Item -LiteralPath $tmpOut -ErrorAction SilentlyContinue
}
#endregion

# Clean up: the next test files see the configuration and vault as before.
Remove-PortalVaultEntry -Id 'migration-veeam' -Actor 'tester'
Remove-Item -LiteralPath $vdSnap -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText($vdCfgPath, $vdCfgBackup)
foreach ($f in 'Get-VBRBackupRepository', 'Get-VBRServerSession', 'Get-VBRBackupServerInfo', 'Get-VBRInstalledLicense', 'Get-VBRViProxy', 'Get-VBRServer', 'Get-VBRJob', 'Get-VBRJobObject', 'New-VdRepo') {
    Remove-Item -LiteralPath "function:global:$f" -ErrorAction SilentlyContinue
}

#region Connect-MigVbr: certificate option and error detail ---------------------------------------------------------
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking
$global:VbrCall = $null
function global:Connect-VBRServer {
    param([string] $Server, [int] $Port, [pscredential] $Credential, [switch] $ForceAcceptTlsCertificate)
    $global:VbrCall = [pscustomobject]@{ Server = $Server; Port = $Port; Force = [bool]$ForceAcceptTlsCertificate }
    if (-not $ForceAcceptTlsCertificate) {
        throw [System.Exception]::new('The SSL connection could not be established, see inner exception.', [System.Exception]::new('The remote certificate is invalid because of errors in the certificate chain: UntrustedRoot'))
    }
}
$err = try { Connect-MigVbr -Server 'vbr01'; '' } catch { $_.Exception.Message }
Assert-Test -Name 'VBR connect: SSL error shows the inner exception and the certificate hint' -Condition ($err -match 'UntrustedRoot' -and $err -match 'Trust the VBR server certificate' -and -not $global:VbrCall.Force) -Detail $err
$err = try { Connect-MigVbr -Server 'vbr01' -Port 9401 -AcceptTlsCertificate; '' } catch { $_.Exception.Message }
Assert-Test -Name 'VBR connect: trust option passes -ForceAcceptTlsCertificate and the port' -Condition (-not $err -and $global:VbrCall.Force -and $global:VbrCall.Port -eq 9401) -Detail $err
Remove-Item function:global:Connect-VBRServer -ErrorAction SilentlyContinue
#endregion

#region vCenter added to Veeam by IP ------------------------------------------------------------------------------
& (Get-Module Portal.Migration) { $script:MgDnsCache['vcenter-dc1.test.local'] = @('10.9.4.10') }
$dIp = @{ ok = $true; vcenters = @(@{ name = '10.9.4.10'; knownByIp = $true; esxiHosts = @(@{ name = 'esx01.test.local'; knownByIp = $false }); esxiByIp = 0 }); jobs = @(@{ name = 'J1'; vms = 2; vcenters = @('10.9.4.10') }); repositories = @(); proxies = @() }
$sIp = Get-PortalMigrationVeeamSuggestion -Discovery $dIp -Settings (Get-PortalMigrationSettings) -Sites @(@{ code = 'DC1'; name = 'DC1'; enabled = $true; vcenter = 'vcenter-dc1.test.local' })
$rIp = @($sIp.sites.rows)[0]
Assert-Test -Name 'Suggestion: a vCenter added to Veeam by IP matches the site (FQDN resolves to that IP)' -Condition ($rIp.managed -and $rIp.byIp -and $rIp.jobs -eq 1 -and @($sIp.sites.unmatchedVCenters).Count -eq 0) -Detail ($rIp | ConvertTo-Json -Compress -Depth 4)
#endregion

