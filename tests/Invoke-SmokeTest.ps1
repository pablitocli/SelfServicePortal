#Requires -Version 7.2
<#
.SYNOPSIS
    Offline smoke test of the portal engine (no Pode, no vCenter).
.DESCRIPTION
    Copies the portal into a temporary root, injects a fake inventory and a test catalog item whose
    handler does not need vCenter, then exercises: catalog load/validation, role filtering, lookups,
    input validation, request creation, approval rules, dispatcher, out-of-process runner and audit.
#>
[CmdletBinding()] param()
$ErrorActionPreference = 'Stop'

$src  = Split-Path -Parent $PSScriptRoot
$temp = Join-Path ([IO.Path]::GetTempPath()) ("ssportal-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
Copy-Item -Path $src -Destination $temp -Recurse
$env:SSP_PORTAL_ROOT = $temp
foreach ($d in 'data/requests', 'data/inventory', 'logs/jobs') { $null = New-Item -ItemType Directory -Path (Join-Path $temp $d) -Force }   # not in a fresh clone
Get-ChildItem (Join-Path $temp 'data/requests') -Filter 'REQ-*' | Remove-Item -Force

'Portal.Core', 'Portal.Security', 'Portal.Vault', 'Portal.Identity', 'Portal.Auth', 'Portal.Data', 'Portal.Catalog', 'Portal.Jobs', 'Portal.Migration', 'Portal.Service', 'Portal.Storage', 'Portal.Sites', 'Portal.Cloud', 'Portal.Settings', 'Portal.Web' |
    ForEach-Object { Import-Module (Join-Path $temp "modules/$_.psm1") -Force }
Import-Module (Join-Path $temp "automation/lib/Portal.Vsphere.psm1") -Force
Initialize-PortalConfiguration | Out-Null   # creates config/*.json from *.default.json (first run)

$pass = 0; $fail = 0
function Check([string] $Name, [bool] $Condition) {
    if ($Condition) { $script:pass++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else            { $script:fail++; Write-Host "  [FAIL] $Name" -ForegroundColor Red }
}

Write-Host "`nFirst start" -ForegroundColor Cyan
$vs = Get-PortalVaultStatus
Check 'Vault status works on a new, empty vault (first start)' ($vs.healthy -and $vs.entries -eq 0)

Write-Host "`nWeb pages" -ForegroundColor Cyan
$pages = Get-ChildItem (Join-Path $temp 'web') -Filter '*.html'
Check 'No inline <script> blocks (pages must work under a strict Content-Security-Policy)' (-not ($pages | Where-Object { (Get-Content $_.FullName -Raw) -match '<script(?![^>]*\ssrc=)[^>]*>' }))
Check 'Every <form> uses POST (credentials never in a URL)' (-not ($pages | Where-Object { [regex]::Matches((Get-Content $_.FullName -Raw), '<form[^>]*>') | Where-Object { $_.Value -notmatch 'method="post"' } }))

# --- Fixtures ----------------------------------------------------------------------------------------------
$cfgPath = Join-Path $temp 'config/portal.config.json'
$cfg = Read-PortalJson -Path $cfgPath
$cfg.auth.roleMapping = @{ Admin = @('PortalAdmins'); Approver = @('PortalApprovers'); Requester = @('PortalUsers') }
foreach ($s in $cfg.sites) { $s.enabled = $true }
($cfg.sites | Where-Object code -eq 'DC1').defaults.portgroupFilter = '^dvpg_'
$cfg.jobs.pwshPath = (Get-Process -Id $PID).Path
Write-PortalJson -Path $cfgPath -Value $cfg

Write-PortalJson -Path (Join-Path $temp 'data/inventory/DC1.json') -Value ([ordered]@{
    site = 'DC1'; collectedAt = (Get-PortalTimestamp)
    clusters   = @(@{ name = 'CL-APP-01'; hosts = 8 }, @{ name = 'CL-DB-01'; hosts = 7 }, @{ name = 'LAB-CLUSTER'; hosts = 1 })
    datastores = @(
        @{ name = 'DC1-AP-DS01'; freeGB = 4200; capacityGB = 8192; clusters = @('CL-APP-01'); maintenance = $false; accessible = $true },
        @{ name = 'DC1-AP-DS02'; freeGB = 50;   capacityGB = 8192; clusters = @('CL-APP-01'); maintenance = $false; accessible = $true },
        @{ name = 'DC1-DB-DS01'; freeGB = 3000; capacityGB = 8192; clusters = @('CL-DB-01'); maintenance = $false; accessible = $true })
    datastoreClusters = @()
    portgroups = @(@{ name = 'dvpg_prod_server_trust_504'; vlanId = 504 }, @{ name = 'VM Network'; vlanId = 0 })
    templates  = @(@{ name = 'TPL-WIN2022-STD' }, @{ name = 'TPL-RHEL9' })
    folders    = @(@{ name = 'DC1'; path = 'DC1' }, @{ name = 'Portal-Provisioned'; path = 'DC1/Portal-Provisioned' })
    vms        = @(@{ name = 'APPWEB01'; cluster = 'CL-APP-01' })
})

Set-Content -Path (Join-Path $temp 'automation/handlers/Test-Echo.ps1') -Value @'
param([string] $Site, [string] $Message, [int] $Count, $Context)
Write-JobLog -Level STEP "Echo test for $($Context.RequestId)"
Write-Host "host output captured"
Write-Warning "warning captured"
1..$Count | ForEach-Object { Write-JobLog "iteration $_" }
return @{ Echo = $Message; Count = $Count; Requester = $Context.Requester.username }
'@
Write-PortalJson -Path (Join-Path $temp 'catalog/items/test-echo.json') -Value ([ordered]@{
    id = 'test-echo'; version = '1.0.0'; enabled = $true; name = 'Echo test'; category = 'Test'; summary = 'Test item'
    access = @{ roles = @('Requester') }; approval = @{ required = $true; approverRoles = @('Approver') }
    execution = @{ handler = 'Test-Echo.ps1'; requiresVCenter = $false; timeoutMinutes = 5 }
    inputs = @(
        @{ name = 'Site'; label = 'Site'; type = 'select'; required = $true; source = @{ type = 'sites' } },
        @{ name = 'Message'; label = 'Message'; type = 'text'; required = $true; validation = @{ pattern = '^[a-z ]+$' } },
        @{ name = 'Count'; label = 'Count'; type = 'number'; default = 2; validation = @{ min = 1; max = 5 } })
})
Set-Content -Path (Join-Path $temp 'automation/handlers/Test-Verdict.ps1') -Value @'
param([string] $Message, $Context)
Write-JobLog "verdict test: $Message"
return [ordered]@{ Verdict = $Message.ToUpper(); Summary = "0 of 1 VM(s) ready"; Details = @('APP01 [FAIL] guest login refused', 'APP02 [OK] done') }
'@
Write-PortalJson -Path (Join-Path $temp 'catalog/items/test-verdict.json') -Value ([ordered]@{
    id = 'test-verdict'; version = '1.0.0'; enabled = $true; name = 'Verdict test'; category = 'Test'; summary = 'Test item'
    access = @{ roles = @('Requester') }; approval = @{ required = $false }
    execution = @{ handler = 'Test-Verdict.ps1'; requiresVCenter = $false; timeoutMinutes = 5 }
    inputs = @(@{ name = 'Message'; label = 'Verdict'; type = 'text'; required = $true; validation = @{ pattern = '^[a-z]+$' } })
})
Set-Content -Path (Join-Path $temp 'catalog/items/broken.json') -Value '{ "id": "Broken Item", "version": "1", "name": "x" }'

$requester = Get-PortalUserContext -AuthUser @{ Username = 'jdoe'; Name = 'John Doe'; Domain = 'CORP'; Groups = @('PortalUsers', 'SSP-Team-Infrastructure') }
$approver  = Get-PortalUserContext -AuthUser @{ Username = 'asmith'; Name = 'Ann Smith'; Domain = 'CORP'; Groups = @('PortalApprovers', 'SSP-Team-Infrastructure') }
$admin     = Get-PortalUserContext -AuthUser @{ Username = 'padmin'; Name = 'Portal Admin'; Domain = 'CORP'; Groups = @('CORP\PortalAdmins') }

# --- Tests -------------------------------------------------------------------------------------------------
Write-Host "`nSecurity" -ForegroundColor Cyan
Check 'Requester has only Requester role' (($requester.roles -join ',') -eq 'Requester')
Check 'Admin inherits every role' (($admin.roles -join ',') -eq 'Admin,Approver,CatalogAdmin,Requester,SecurityAdmin,VaultAdmin')

Write-Host "`nLocal accounts" -ForegroundColor Cyan
$loc = Test-PortalLocalCredential -Username 'admin' -Password 'ChangeMe-2026!'
Check 'Shipped local admin authenticates' ([bool]$loc)
Check 'Local admin maps to Admin role set' (((Get-PortalUserContext -AuthUser $loc).roles -join ',') -eq 'Admin,Approver,CatalogAdmin,Requester,SecurityAdmin,VaultAdmin')
Check 'Wrong password rejected' (-not (Test-PortalLocalCredential -Username 'admin' -Password 'nope-nope'))
Check 'Unknown user falls through (no local match)' (-not (Test-PortalLocalCredential -Username 'jdoe' -Password 'x'))
$lc = Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json'); $lc.auth.localUsers.enabled = $false
Write-PortalJson -Path (Join-Path $temp 'config/portal.config.json') -Value $lc
Check 'Disabled provider rejects local admin' (-not (Test-PortalLocalCredential -Username 'admin' -Password 'ChangeMe-2026!'))
$lc.auth.localUsers.enabled = $true; Write-PortalJson -Path (Join-Path $temp 'config/portal.config.json') -Value $lc
Check 'Local users file has no clear-text password' (-not ((Get-Content (Join-Path $temp 'config/local-users.json') -Raw) -match 'ChangeMe-2026'))

Write-Host "`nCatalog" -ForegroundColor Cyan
$cat = Get-PortalCatalog
$shippedFiles = @(Get-ChildItem (Get-PortalPath -Name CatalogItems) -Filter *.json)
Check "Valid items loaded (all shipped items + test item; broken.json rejected)" (@($cat.items).Count -eq ($shippedFiles.Count - 1) -and @($cat.errors).Count -eq 1)
Check 'Broken item reported, not loaded' ((@($cat.errors).file -contains 'broken.json'))
$reqCat = Get-PortalCatalogForUser -User $requester
Check 'Snapshot item hidden from Requester' ((@($reqCat).id -notcontains 'vm-snapshot'))
Check 'Snapshot item visible to Approver' ((@(Get-PortalCatalogForUser -User $approver).id -contains 'vm-snapshot'))
Check 'Public projection hides handler' (-not ($reqCat[0].Contains('execution')))

Write-Host "`nLookups" -ForegroundColor Cyan
$win = Get-PortalCatalogItem -Id 'vm-windows-2025'
$ds = Get-PortalLookupOptions -Item $win -InputName 'Datastore' -Values @{ Site = 'DC1'; Workload = 'App' }
Check 'Datastores follow Workload=App -> APP cluster (+minFreeGB)' ((@($ds).value -join ',') -eq 'DC1-AP-DS01')
$dsDb = Get-PortalLookupOptions -Item $win -InputName 'Datastore' -Values @{ Site = 'DC1'; Workload = 'DB' }
Check 'Datastores follow Workload=DB -> DB cluster' ((@($dsDb).value -join ',') -eq 'DC1-DB-DS01')
Check 'Template is not a requester input' (@($win.inputs.name) -notcontains 'Template' -and @($win.inputs.name) -notcontains 'Cluster')
Check 'Shipped items reference per-site values and team roles, not deployment names' ($win.execution.fixedParameters.Template -eq '@site:windowsTemplate' -and -not (Read-PortalJson -Path (Join-Path $temp 'catalog/items/vm-windows-2025.json')).Contains('sites'))
Set-PortalSiteSettings -Code 'DC2' -Settings @{ catalogValues = @{ windowsTemplate = 'TPL-WIN2025-B' } } -Actor 'test'
Check 'Template resolved per site from sites[].catalogValues' ((Resolve-PortalSiteValue -Value $win.execution.fixedParameters.Template -Site 'DC2') -eq 'TPL-WIN2025-B')
$badCv = try { Set-PortalSiteSettings -Code 'DC2' -Settings @{ catalogValues = @{ notDeclared = 'x' } } -Actor 'test'; $false } catch { $_.Exception.Message -match 'catalog.siteValues' }
Check 'Undeclared catalog value rejected' $badCv
Check 'Team roles resolve to configured team ids' (@($win.access.teams) -join ',' -eq 'Infrastructure')
Check 'Workload DB maps to DC2 DB cluster' ((Get-PortalWorkloadCluster -Site 'DC2' -Workload 'DB') -eq 'CL-DB-02')
$pgs = Get-PortalLookupOptions -Item $win -InputName 'PortGroup' -Values @{ Site = 'DC1' }
Check 'Port groups filtered by site portgroupFilter' ((@($pgs).value -join ',') -eq 'dvpg_prod_server_trust_504')
Check 'Dependent lookup empty without parent' (@(Get-PortalLookupOptions -Item $win -InputName 'Datastore' -Values @{}).Count -eq 0)

Write-Host "`nInput validation" -ForegroundColor Cyan
$good = @{ Site = 'DC1'; VMName = 'apptst01'; Description = 'Test'; Workload = 'App'
           Datastore = 'DC1-AP-DS01'; Folder = 'DC1/Portal-Provisioned'; CpuCount = '4'; MemoryGB = '8'; PortGroup = 'dvpg_prod_server_trust_504'
           IpMode = 'Static'; IPAddress = '10.20.4.50'; SubnetMask = '255.255.254.0'; Gateway = '10.20.4.1'; Owner = 'owner@example.com'; CostCenter = 'CC100'
           NoteApplication = 'CRM'; NoteEnvironment = 'Production' }
$v = Test-PortalRequestInput -Item $win -Submitted $good
Check 'Valid Windows request accepted' $v.valid
Check 'VM name upper-cased by transform' ($v.values.VMName -eq 'APPTST01')
Check 'Default applied (AdditionalDiskGB=0)' ($v.values.AdditionalDiskGB -eq 0)
Check 'Boolean default applied (PowerOn=true)' ($v.values.PowerOn -eq $true)
$bad = $good.Clone(); $bad.Datastore = 'DC1-AP-DS02'; $bad.IPAddress = '10.20.4.999'; $bad.VMName = '1bad_name'; $bad.CpuCount = '64'
$v2 = Test-PortalRequestInput -Item $win -Submitted $bad
Check 'Injected datastore (below minFreeGB) rejected' ($v2.errors.Contains('Datastore'))
Check 'Invalid IP rejected' ($v2.errors.Contains('IPAddress'))
Check 'Invalid VM name rejected' ($v2.errors.Contains('VMName'))
Check 'Out-of-list CPU rejected' ($v2.errors.Contains('CpuCount'))
$dhcp = $good.Clone(); $dhcp.IpMode = 'DHCP'; $dhcp.Remove('IPAddress'); $dhcp.Remove('Gateway')
$v3 = Test-PortalRequestInput -Item $win -Submitted $dhcp
Check 'Hidden fields (visibleWhen) skipped for DHCP' ($v3.valid -and -not $v3.values.Contains('SubnetMask'))

Write-Host "`nWorkflow + execution" -ForegroundColor Cyan
$echo = Get-PortalCatalogItem -Id 'test-echo'
$chk = Test-PortalRequestInput -Item $echo -Submitted @{ Site = 'DC1'; Message = 'hello portal'; Count = '3' }
$req = New-PortalRequest -Item $echo -Values $chk.values -User $requester
Check 'Request requires approval' ($req.status -eq 'PendingApproval')
$selfFail = $false; try { Approve-PortalRequest -Id $req.id -User $requester } catch { $selfFail = $true }
Check 'Requester cannot approve' $selfFail
$null = Approve-PortalRequest -Id $req.id -User $approver -Comment 'ok'
Check 'Approved -> Queued' ((Get-PortalRequest -Id $req.id).status -eq 'Queued')
$badTransition = $false; try { Update-PortalRequest -Id $req.id -Status 'Succeeded' } catch { $badTransition = $true }
Check 'Illegal transition blocked' $badTransition

Invoke-PortalJobDispatcher
Check 'Dispatcher started runner' ((Get-PortalRequest -Id $req.id).status -in 'Dispatched', 'Running', 'Succeeded')
$deadline = (Get-Date).AddSeconds(60)
do { Start-Sleep -Seconds 1; $st = (Get-PortalRequest -Id $req.id).status } while ($st -notin 'Succeeded', 'Failed' -and (Get-Date) -lt $deadline)
$final = Get-PortalRequest -Id $req.id
Check "Runner completed (status=$($final.status))" ($final.status -eq 'Succeeded')
Check 'Handler result stored' ($final.result.Echo -eq 'hello portal' -and $final.result.Count -eq 3)
$log = Get-PortalRequestLog -Id $req.id
Check 'Job log captures Write-JobLog/Host/Warning' ($log -match 'iteration 3' -and $log -match 'host output captured' -and $log -match 'WARN')
if ($final.status -ne 'Succeeded') { Write-Host $log; Write-Host $final.error }

$req2 = New-PortalRequest -Item $echo -Values $chk.values -User $requester
$null = Stop-PortalRequest -Id $req2.id -User $requester
Check 'Requester can cancel pending request' ((Get-PortalRequest -Id $req2.id).status -eq 'Cancelled')
$view = Get-PortalRequestView -Request (Get-PortalRequest -Id $req.id) -User $requester
Check 'Request view hides execution contract' (-not $view.execution.Contains('handler'))

$audit = Get-Content (Get-PortalPath -Name Audit) | ConvertFrom-Json
Check 'Audit trail recorded (create/approve/dispatch/succeeded/cancel)' ((@('request.create', 'request.approve', 'job.dispatch', 'job.succeeded', 'request.cancel') | Where-Object { $audit.action -notcontains $_ }).Count -eq 0)

Write-Host "`nAdmin: local users" -ForegroundColor Cyan
Set-PortalLocalUserEntry -Username 'ops1' -Roles Requester -Password 'OpsUser-12345-ok' -DisplayName 'Ops One' -New -Actor 'LOCAL\admin'
Check 'Create local user' ((@(Get-PortalLocalUserList).username) -contains 'ops1')
Check 'New user can log in' ([bool](Test-PortalLocalCredential -Username 'ops1' -Password 'OpsUser-12345-ok'))
Set-PortalLocalUserEntry -Username 'ops1' -Enabled $false -Actor 'LOCAL\admin'
Check 'Disabled user cannot log in' (-not (Test-PortalLocalCredential -Username 'ops1' -Password 'OpsUser-12345-ok'))
$selfLock = $false; try { Set-PortalLocalUserEntry -Username 'admin' -Enabled $false -Actor 'LOCAL\admin' } catch { $selfLock = $true }
Check 'Admin cannot disable own account' $selfLock
$shortPw = $false; try { Set-PortalLocalUserEntry -Username 'ops2' -Roles Requester -Password 'short' -Actor 'LOCAL\admin' } catch { $shortPw = $true }
Check 'Short password rejected' $shortPw
Remove-PortalLocalUserEntry -Username 'ops1' -Actor 'LOCAL\admin'
Check 'Delete local user' ((@(Get-PortalLocalUserList).username) -notcontains 'ops1')
Check 'User list exposes no hashes' (-not ((Get-PortalLocalUserList | ConvertTo-Json -Depth 5) -match 'pbkdf2'))

Write-Host "`nAdmin: vCenter connections" -ForegroundColor Cyan
Set-PortalSiteSettings -Code 'DC1' -Settings @{ vcenter = 'vcenter01.corp.example.com'; workloadClusters = @{ App = 'CL-APP-01'; DB = 'CL-DB-01' }; enabled = $true } -Actor 'LOCAL\admin'
Set-PortalSiteCredential -Code 'DC1' -Username 'svc-portal@vsphere.local' -Password 'Secret-123456' -Actor 'LOCAL\admin'
$view = @(Get-PortalSiteView) | Where-Object code -eq 'DC1'
Check 'Site credential stored and reported as configured' ($view.credential.configured -and $view.credential.type -eq 'Vault' -and $view.credential.username -eq 'svc-portal@vsphere.local')
Check 'Site view exposes no password' (-not (($view | ConvertTo-Json -Depth 8) -match 'Secret-123456'))
Check 'Credential readable by runner (Get-PortalCredential)' ((Get-PortalCredential -Site (Get-PortalSite -Code 'DC1')).UserName -eq 'svc-portal@vsphere.local')
Set-PortalSiteSettings -Code 'DC3' -New -Settings @{ vcenter = 'vcenter03.corp.example.com'; name = 'Third Datacenter'; workloadClusters = @{ App = 'G10'; DB = '' } } -Actor 'LOCAL\admin'
Check 'New site added (disabled by default)' ((Get-PortalSite -Code 'DC3') -and -not (Get-PortalSite -Code 'DC3').enabled)
Check 'Config backup written' (@(Get-ChildItem (Join-Path $temp 'config/_backup') -Filter *.json).Count -ge 1)

Write-Host "`nAdmin: catalog editor" -ForegroundColor Cyan
$newItem = [ordered]@{ id = 'test-new-service'; version = '0.1.0'; enabled = $true; name = 'New service'; category = 'Test'; summary = 'Created from the editor'
    access = @{ roles = @('Requester') }; approval = @{ required = $false }
    execution = [ordered]@{ handler = 'Test-NewService.ps1'; requiresVCenter = $false; fixedParameters = @{} }
    inputs = @(@{ name = 'Site'; label = 'Site'; type = 'select'; required = $true; source = @{ type = 'sites' } }, @{ name = 'Target'; label = 'Target'; type = 'text'; required = $true }) }
$v1 = Save-PortalCatalogItem -Item $newItem -Actor 'LOCAL\admin' -New -ValidateOnly
Check 'Validation reports missing handler' ((@($v1.errors) -join ' ') -match 'not found')
$stub = New-PortalHandlerStub -Handler 'Test-NewService.ps1' -Parameters @('Site', 'Target') -RequiresVCenter $false -Actor 'LOCAL\admin'
Check 'Handler stub created' (Test-Path $stub)
$info = @(Get-PortalHandlerInfo -Path $stub)
Check 'Handler inspection lists parameters' ((($info.name) -join ',') -eq 'Site,Target,Context')
$sv = Save-PortalCatalogItem -Item $newItem -Actor 'LOCAL\admin' -New
Check 'New catalog item saved and published' ($sv.saved -and (Get-PortalCatalogItem -Id 'test-new-service'))
$dup = Save-PortalCatalogItem -Item $newItem -Actor 'LOCAL\admin' -New
Check 'Duplicate id rejected in create mode' (-not $dup.saved)
$bad = Read-PortalJson -Path (Join-Path $temp 'catalog/items/vm-windows-2025.json'); $bad.execution.fixedParameters.Remove('Template')
$bs = Save-PortalCatalogItem -Item $bad -Actor 'LOCAL\admin' -ValidateOnly
Check 'Missing mandatory handler param detected (Template)' ((@($bs.errors) -join ' ') -match "Mandatory handler parameter 'Template'")
$outside = $false; try { Resolve-PortalHandlerPath -Handler '/etc/evil.ps1' } catch { $outside = $true }
Check 'Handler outside allowed roots refused' $outside
Remove-PortalCatalogItem -Id 'test-new-service' -Actor 'LOCAL\admin'
Check 'Deleted item archived, not published' (-not (Get-PortalCatalogItem -Id 'test-new-service') -and @(Get-ChildItem (Join-Path $temp 'catalog/_archive') -Filter 'test-new-service*').Count -ge 1)

Write-Host "`nConfig bootstrap / upgrade" -ForegroundColor Cyan
Check 'First run created config from defaults' ((Test-Path (Join-Path $temp 'config/portal.config.json')) -and (Test-Path (Join-Path $temp 'config/local-users.json')))
$old = Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json')
$old.Remove('automation'); foreach ($s in $old.sites) { $s.defaults.Remove('workloadClusters') }
($old.sites | Where-Object code -eq 'DC2').credential = [ordered]@{ type = 'SecretManagement'; vault = 'SspPortalVault'; secret = 'svc-portal-vc-dc2' }
Write-PortalJson -Path (Join-Path $temp 'config/portal.config.json') -Value $old
Initialize-PortalConfiguration | Out-Null
$up = Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json')
$dc2 = $up.sites | Where-Object code -eq 'DC2'
Check 'Upgrade adds automation section' ($up.Contains('automation'))
Check 'Upgrade derives App/DB clusters from allowedClusters' ($dc2.defaults.workloadClusters.App -eq 'CL-APP-02' -and $dc2.defaults.workloadClusters.DB -eq 'CL-DB-02')
Check 'Unregistered vault migrated to portal-managed credential' ($dc2.credential.type -eq 'Vault' -and $dc2.credential.id -eq 'vcenter-dc2')
$noCred = $null; try { Get-PortalCredential -Site (Get-PortalSite -Code 'DC2') } catch { $noCred = $_.Exception.Message }
Check 'Missing credential gives actionable message' ($noCred -match 'Admin > vCenter connections')
Check 'Existing settings preserved on upgrade' ($up.auth.roleMapping.Admin[0] -eq 'PortalAdmins')

Write-Host "`nCloud Ops" -ForegroundColor Cyan
$aws = Get-PortalCatalogItem -Id 'cloud-aws-windows-2025'
$lkErr = $null; try { Get-PortalLookupOptions -Item $aws -InputName 'SubnetId' -Values @{} } catch { $lkErr = $_.Exception.Message }
Check 'Cloud lookup explains disabled connection' ($lkErr -match 'Cloud connections')
Set-PortalCloudSettings -Provider aws -Actor 'LOCAL\admin' -Secret 'AwsSecret-1234567890' -Settings @{
    enabled = $true; accessKeyId = 'AKIAEXAMPLE000000000'; region = 'us-east-1'; vpcId = 'vpc-0a1b2c3d4e5f60718'
    subnets = @(@{ id = 'subnet-0a1b2c3d4e5f60718'; label = 'private-a' }); securityGroupIds = @('sg-0a1b2c3d4e5f60718'); instanceTypes = @('t3.large', 'm6i.large') }
$badVpc = $false; try { Set-PortalCloudSettings -Provider aws -Actor 'LOCAL\admin' -Settings @{ vpcId = 'myvpc' } } catch { $badVpc = $true }
Check 'Invalid VPC id rejected' $badVpc
$cv = @(Get-PortalCloudView) | Where-Object provider -eq 'aws'
Check 'AWS secret stored, not exposed' ($cv.secretConfigured -and -not (($cv | ConvertTo-Json -Depth 10) -match 'AwsSecret'))
$subs = @(Get-PortalLookupOptions -Item $aws -InputName 'SubnetId' -Values @{})
Check 'AWS subnets offered from VPC config' ((@($subs).value -join ',') -eq 'subnet-0a1b2c3d4e5f60718')
$awsReq = Test-PortalRequestInput -Item $aws -Submitted @{ InstanceName = 'awsweb01'; Description = 'x'; InstanceType = 't3.large'; SubnetId = 'subnet-0a1b2c3d4e5f60718'; Owner = 'a@b.com'; CostCenter = 'CC1'; NoteApplication = 'Web'; NoteEnvironment = 'QA' }
Check 'AWS request validates (name upper-cased)' ($awsReq.valid -and $awsReq.values.InstanceName -eq 'AWSWEB01')
$awsBad = Test-PortalRequestInput -Item $aws -Submitted @{ InstanceName = 'awsweb01'; Description = 'x'; InstanceType = 'p5.48xlarge'; SubnetId = 'subnet-ffff'; Owner = 'a@b.com'; CostCenter = 'CC1' }
Check 'Non-allowed instance type / subnet rejected' ($awsBad.errors.Contains('InstanceType') -and $awsBad.errors.Contains('SubnetId'))
$areq = New-PortalRequest -Item $aws -Values $awsReq.values -User $requester
Check 'Cloud request snapshot carries provider and site label' ($areq.execution.cloud -eq 'aws' -and $areq.site -eq 'AWS' -and $areq.target -eq 'AWSWEB01')
$azBad = $false; try { Set-PortalCloudSettings -Provider azure -Actor 'LOCAL\admin' -Settings @{ tenantId = 'not-a-guid' } } catch { $azBad = $true }
Check 'Invalid Azure tenant id rejected' $azBad

Write-Host "`nMigrations" -ForegroundColor Cyan
Copy-Item (Join-Path $temp 'catalog/items/vm-almalinux.json') (Join-Path $temp 'catalog/items/vm-rhel-9.json')
$m = Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json'); $m.Remove('_migrations'); $m.Remove('clouds')
($m.sites | Where-Object code -eq 'DC1').invalidCertificateAction = 'Fail'
Write-PortalJson -Path (Join-Path $temp 'config/portal.config.json') -Value $m
Initialize-PortalConfiguration | Out-Null
$m2 = Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json')
Check 'Certificate policy migrated to Ignore' (($m2.sites | Where-Object code -eq 'DC1').invalidCertificateAction -eq 'Ignore')
Check 'Clouds section added on upgrade' ($m2.Contains('clouds') -and $m2.clouds.Contains('azure'))
Check 'Retired example item archived' (-not (Test-Path (Join-Path $temp 'catalog/items/vm-rhel-9.json')))
Initialize-PortalConfiguration | Out-Null
$migList = @((Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json'))._migrations)
Check 'Migrations run once (idempotent)' ($migList.Count -eq 6 -and @($migList | Select-Object -Unique).Count -eq 6)
Check 'Error detail flattens inner exceptions' ((Get-PortalErrorDetail -ErrorRecord ([Exception]::new('outer', [Exception]::new('inner cause')))) -eq 'outer -> inner cause')

Write-Host "`nTeams" -ForegroundColor Cyan
$cloudUser = Get-PortalUserContext -AuthUser @{ Username = 'cops'; Name = 'Cloud Op'; Domain = 'CORP'; Groups = @('PortalUsers', 'SSP-Team-Cloud') }
Check 'AD team mapping (Infrastructure / Cloud)' ((($requester.teams) -join ',') -eq 'Infrastructure' -and (($cloudUser.teams) -join ',') -eq 'Cloud')
$infraIds = @(Get-PortalCatalogForUser -User $requester).id; $cloudIds = @(Get-PortalCatalogForUser -User $cloudUser).id
Check 'Infrastructure user sees infra items only' (($infraIds -contains 'vm-windows-2025') -and -not ($infraIds | Where-Object { $_ -like 'cloud-*' }))
Check 'Cloud user sees cloud items only' (($cloudIds -contains 'cloud-aws-windows-2025') -and -not ($cloudIds | Where-Object { $_ -like 'vm-*' }))
$teamItems = @(Get-PortalCatalog).items | Where-Object { $_.enabled -and $_.Contains('access') -and $_.access.Contains('teams') -and @($_.access.teams).Count -and -not $_.Contains('migration') }  # wave steps run from the wave page
Check 'Admin sees every team item' (@(Get-PortalCatalogForUser -User $admin).Count -ge @($teamItems).Count -and @($teamItems).Count -ge 30)
$cloudApprover = Get-PortalUserContext -AuthUser @{ Username = 'capp'; Name = 'Cloud Approver'; Domain = 'CORP'; Groups = @('PortalApprovers', 'SSP-Team-Cloud') }
$winItem = Get-PortalCatalogItem -Id 'vm-windows-2025'
$infraReq = New-PortalRequest -Item $winItem -Values (Test-PortalRequestInput -Item $winItem -Submitted $good).values -User $requester
Check 'Request carries item teams' ((@($infraReq.teams) -join ',') -eq 'Infrastructure')
Check 'Cloud approver cannot approve Infrastructure request' (-not (Test-PortalCanApprove -Request $infraReq -User $cloudApprover))
Check 'Infrastructure approver can approve Infrastructure request' (Test-PortalCanApprove -Request $infraReq -User $approver)
Set-PortalLocalUserEntry -Username 'cloud1' -Roles Requester -Teams Cloud -Password 'CloudUser-12345-ok' -New -Actor 'LOCAL\admin'
$lu = Get-PortalUserContext -AuthUser (Test-PortalLocalCredential -Username 'cloud1' -Password 'CloudUser-12345-ok')
Check 'Local user teams applied' ((($lu.teams) -join ',') -eq 'Cloud')
$badTeam = $false; try { Set-PortalLocalUserEntry -Username 'x1x' -Roles Requester -Teams Nope -Password 'Whatever-12345-ok' -Actor 'LOCAL\admin' } catch { $badTeam = $true }
Check 'Unknown team rejected' $badTeam

Write-Host "`nVM notes" -ForegroundColor Cyan
$noteInputs = @($winItem.inputs | Where-Object { $_.Contains('isNote') })
Check 'Build item gets VM notes section from config' ($noteInputs.Count -ge 4 -and $noteInputs[0].name -eq 'NoteApplication')
$noNote = $good.Clone(); $noNote.Remove('NoteApplication')
$nv = Test-PortalRequestInput -Item $winItem -Submitted $noNote
Check 'Required note enforced' ($nv.errors.Contains('NoteApplication'))
Check 'Request snapshot has note labels' (@($infraReq.execution.vmNotes).Count -ge 4 -and $infraReq.inputs.NoteEnvironment -eq 'Production')
Check 'Day-2 items have no notes section' (-not (@((Get-PortalCatalogItem -Id 'vm-resize').inputs) | Where-Object { $_.Contains('isNote') }))

Write-Host "`nCustomization" -ForegroundColor Cyan
Set-PortalSettings -Actor 'LOCAL\admin' -Settings @{ branding = @{ productName = 'Acme Cloud Portal'; organization = 'Acme'; primaryColor = '#112233'; accentColor = '#445566' } }
$br = Get-PortalBranding
Check 'Branding saved and exposed' ($br.productName -eq 'Acme Cloud Portal' -and $br.primaryColor -eq '#112233' -and -not $br.Contains('logoFile'))
$badColor = $false; try { Set-PortalSettings -Actor 'LOCAL\admin' -Settings @{ branding = @{ primaryColor = 'red' } } } catch { $badColor = $true }
Check 'Invalid color rejected' $badColor
$inUse = $false; try { Set-PortalSettings -Actor 'LOCAL\admin' -Settings @{ teams = @(@{ id = 'Infrastructure'; name = 'Infra'; adGroups = @() }) } } catch { $inUse = $_.Exception.Message -match 'Cloud' }
Check 'Cannot delete a team used by catalog items' $inUse
Set-PortalSettings -Actor 'LOCAL\admin' -Settings @{ vmNotes = @{ enabled = $true; title = 'Build notes'; fields = @(@{ key = 'Project'; label = 'Project code'; type = 'text'; required = $true }) } }
$w2 = Get-PortalCatalogItem -Id 'vm-windows-2025'
Check 'VM notes fields editable live' (@($w2.inputs | Where-Object { $_.Contains('isNote') }).name -join ',' -eq 'NoteProject')
$png = 'data:image/png;base64,' + [Convert]::ToBase64String([byte[]](0x89,0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A,0,0,0,0))
Set-PortalBrandLogo -DataUrl $png -Actor 'LOCAL\admin'
Check 'Logo stored and served' ((Get-PortalLogoPath) -and (Get-PortalBranding).logoUrl -like 'brand/logo*')
$svg = $false; try { Set-PortalBrandLogo -DataUrl 'data:image/svg+xml;base64,PHN2Zy8+' -Actor 'LOCAL\admin' } catch { $svg = $true }
Check 'SVG logo refused' $svg
Set-PortalSettings -Actor 'LOCAL\admin' -Settings @{ policies = @{ allowSelfApproval = $true; localUsersEnabled = $true; sessionDurationMinutes = 240 } }
$selfReq = New-PortalRequest -Item $echo -Values $chk.values -User $approver
Check 'Self-approval policy applied live' (Test-PortalCanApprove -Request $selfReq -User $approver)

Write-Host "`nUpgrade from pre-teams release" -ForegroundColor Cyan
$legacy = Read-PortalJson -Path (Join-Path $temp 'catalog/items/cloud-aws-almalinux.json'); $legacy.access.Remove('teams'); $legacy.Remove('vmNotes'); $legacy.id = 'legacy-aws'
Write-PortalJson -Path (Join-Path $temp 'catalog/items/legacy-aws.json') -Value $legacy
$lu = Read-PortalJson -Path (Join-Path $temp 'config/local-users.json'); foreach ($u in $lu.users) { $u.Remove('teams') }
Write-PortalJson -Path (Join-Path $temp 'config/local-users.json') -Value $lu
Update-PortalConfig -Mutate { param($c) $c['_migrations'] = @($c._migrations | Where-Object { $_ -ne 'team-scopes-2026-10' }) }
Initialize-PortalTeamScopes
$la = Read-PortalJson -Path (Join-Path $temp 'catalog/items/legacy-aws.json')
Check 'Existing cloud item scoped to the cloud team role with notes' ((@($la.access.teams) -join ',') -eq '@cloud' -and $la.vmNotes -eq $true)
$lu2 = Read-PortalJson -Path (Join-Path $temp 'config/local-users.json')
Check 'Existing local users keep full visibility' (@($lu2.users | Where-Object { -not $_.Contains('teams') -or @($_.teams).Count -lt 2 }).Count -eq 0)
Initialize-PortalTeamScopes
Check 'Team scope migration runs once' (@(@((Read-PortalJson -Path (Join-Path $temp 'config/portal.config.json'))._migrations) | Where-Object { $_ -eq 'team-scopes-2026-10' }).Count -eq 1)

Write-Host "`nVault" -ForegroundColor Cyan
Set-PortalVaultEntry -Id 'guest-win' -Name 'Windows guest admin' -Type UsernamePassword -Username 'Administrator' -Secret 'Gu3st-Secret-Value!' `
    -Scope @{ items = @('test-cred'); teams = @() } -Actor 'LOCAL\admin' -New
$rawVault = Get-Content (Join-Path $temp 'data/vault/vault.json') -Raw
Check 'Vault file never contains clear-text secrets' (-not ($rawVault -match 'Gu3st-Secret-Value|Secret-123456'))
Check 'Site credential lives in the vault' ((Get-PortalVaultEntry -Id 'vcenter-dc1').username -eq 'svc-portal@vsphere.local')
Set-PortalVaultEntry -Id 'guest-win' -Secret 'Gu3st-Secret-Value-2!' -Actor 'LOCAL\admin'
$gv = Get-PortalVaultEntry -Id 'guest-win'
Check 'Secret rotation keeps version history' ($gv.version -eq 2 -and $gv.versions -eq 1)
Check 'Entry view exposes no secret' (-not (($gv | ConvertTo-Json -Depth 5) -match 'Gu3st|"data"'))
$scopeDenied = $false; try { $null = Get-PortalVaultCredential -Id 'guest-win' -Purpose item -ItemId 'test-echo' } catch { $scopeDenied = $true }
Check 'Vault scope: item not in scope is refused' $scopeDenied
$sysDenied = $false; try { $null = Get-PortalVaultCredential -Id 'guest-win' -Purpose site } catch { $sysDenied = $true }
Check 'Vault scope: non-system entry refused for platform use' $sysDenied
Check 'Vault scope: system entry usable for the site connection' ((Get-PortalVaultCredential -Id 'vcenter-dc1' -Purpose site).GetNetworkCredential().Password -eq 'Secret-123456')
$inUse = $false; try { Remove-PortalVaultEntry -Id 'vcenter-dc1' -Actor 'LOCAL\admin' } catch { $inUse = $_.Exception.Message -match 'site:DC1' }
Check 'Referenced vault entry cannot be deleted' $inUse
$badId = $false; try { Set-PortalVaultEntry -Id 'Bad Id' -Type ApiToken -Secret 'x' -Actor 'LOCAL\admin' -New } catch { $badId = $true }
Check 'Invalid vault id rejected' $badId

Set-Content -Path (Join-Path $temp 'automation/handlers/Test-Cred.ps1') -Value @'
param([string] $Site, [pscredential] $GuestCredential, $Context)
Write-JobLog "user=$($GuestCredential.UserName) secret=$($GuestCredential.GetNetworkCredential().Password)"
return @{ User = $GuestCredential.UserName; Length = $GuestCredential.GetNetworkCredential().Password.Length }
'@
Write-PortalJson -Path (Join-Path $temp 'catalog/items/test-cred.json') -Value ([ordered]@{
    id = 'test-cred'; version = '1.0.0'; enabled = $true; name = 'Credential test'; category = 'Test'; summary = 'Test item'
    access = @{ roles = @('Requester') }; approval = @{ required = $true; approverRoles = @('Approver') }
    execution = @{ handler = 'Test-Cred.ps1'; requiresVCenter = $false; timeoutMinutes = 5 }
    inputs = @(
        @{ name = 'Site'; label = 'Site'; type = 'select'; required = $true; source = @{ type = 'sites' } },
        @{ name = 'GuestCredential'; label = 'Guest account'; type = 'credential'; required = $true })
})
$credItem = Get-PortalCatalogItem -Id 'test-cred'
Check 'Credential input item is valid' ([bool]$credItem)
$credOpts = @(Get-PortalLookupOptions -Item $credItem -InputName 'GuestCredential')
Check 'Credential input lists only in-scope vault entries' ((@($credOpts.value) -join ',') -eq 'guest-win')
$badCred = Test-PortalRequestInput -Item $credItem -Submitted @{ Site = 'DC1'; GuestCredential = 'vcenter-dc1' }
Check 'Out-of-scope vault id rejected at submission' ($badCred.errors.Contains('GuestCredential'))
$credChk = Test-PortalRequestInput -Item $credItem -Submitted @{ Site = 'DC1'; GuestCredential = 'guest-win' }
$credReq = New-PortalRequest -Item $credItem -Values $credChk.values -User $requester
$vaultApprover = Get-PortalUserContext -AuthUser @{ Username = 'vkeeper'; Name = 'Vault Keeper'; Domain = 'CORP'; PortalRoles = @('Approver', 'VaultAdmin'); PortalTeams = @() }
Check 'SoD: VaultAdmin cannot approve a job that uses vault credentials' (-not (Test-PortalCanApprove -Request $credReq -User $vaultApprover))
Check 'SoD: regular approver can' (Test-PortalCanApprove -Request $credReq -User $approver)
$null = Approve-PortalRequest -Id $credReq.id -User $approver -Comment 'ok'
Invoke-PortalJobDispatcher
$deadline = (Get-Date).AddSeconds(60)
do { Start-Sleep -Seconds 1; $st = (Get-PortalRequest -Id $credReq.id).status } while ($st -notin 'Succeeded', 'Failed' -and (Get-Date) -lt $deadline)
$credFinal = Get-PortalRequest -Id $credReq.id
$credLog = Get-PortalRequestLog -Id $credReq.id
Check "Runner hands the vault credential to the handler (status=$($credFinal.status))" ($credFinal.status -eq 'Succeeded' -and $credFinal.result.User -eq 'Administrator' -and $credFinal.result.Length -eq 21)
Check 'Job log masks the secret' (-not ($credLog -match 'Gu3st-Secret') -and $credLog -match 'secret=\*{8}')
if ($credFinal.status -ne 'Succeeded') { Write-Host $credLog; Write-Host $credFinal.error }
Check 'Vault use audited with request id' (@(Get-Content (Get-PortalPath -Name Audit) | ConvertFrom-Json | Where-Object { $_.action -eq 'vault.use' -and $_.details.request -eq $credReq.id }).Count -ge 1)

Write-Host "`nPassword policy" -ForegroundColor Cyan
$weak = $false; try { Set-PortalLocalUserEntry -Username 'pol1' -Roles Requester -Password 'alllowercase-long' -New -Actor 'LOCAL\admin' } catch { $weak = $_.Exception.Message -match 'of: lowercase' }
Check 'Complexity enforced' $weak
$hasName = $false; try { Set-PortalLocalUserEntry -Username 'pol1' -Roles Requester -Password 'Pol1-Passw0rd-xyz' -New -Actor 'LOCAL\admin' } catch { $hasName = $_.Exception.Message -match 'username' }
Check 'Password containing the username refused' $hasName
Set-PortalLocalUserEntry -Username 'pol1' -Roles Requester -Password 'First-Passw0rd-xyz' -New -Actor 'LOCAL\admin'
Check 'Password set by an admin must be changed at sign-in' ((Test-PortalLocalCredential -Username 'pol1' -Password 'First-Passw0rd-xyz').MustChangePassword)
$reuse = $false; try { Set-PortalOwnPassword -Username 'LOCAL\pol1' -CurrentPassword 'First-Passw0rd-xyz' -NewPassword 'First-Passw0rd-xyz' } catch { $reuse = $true }
Check 'Same password refused' $reuse
Set-PortalOwnPassword -Username 'LOCAL\pol1' -CurrentPassword 'First-Passw0rd-xyz' -NewPassword 'Second-Passw0rd-xyz'
Check 'Self-service change clears the flag' (-not (Test-PortalLocalCredential -Username 'pol1' -Password 'Second-Passw0rd-xyz').MustChangePassword)
Set-PortalOwnPassword -Username 'LOCAL\pol1' -CurrentPassword 'Second-Passw0rd-xyz' -NewPassword 'Third-Passw0rd-xyz'
$hist = $false; try { Set-PortalOwnPassword -Username 'LOCAL\pol1' -CurrentPassword 'Third-Passw0rd-xyz' -NewPassword 'First-Passw0rd-xyz' } catch { $hist = $_.Exception.Message -match 'last' }
Check 'Password history enforced' $hist
$wrongCur = $false; try { Set-PortalOwnPassword -Username 'LOCAL\pol1' -CurrentPassword 'nope' -NewPassword 'Fourth-Passw0rd-xyz' } catch { $wrongCur = $true }
Check 'Current password required' $wrongCur

Write-Host "`nSign-in, lockout and sessions" -ForegroundColor Cyan
$ok = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.10'
Check 'Local sign-in returns a one-time ticket' ($ok.ok -and $ok.ticket)
Check 'Ticket bound to client IP' (-not (Use-PortalLoginTicket -Ticket $ok.ticket -Ip '10.9.9.9'))
$ok2 = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.10'
$au = Use-PortalLoginTicket -Ticket $ok2.ticket -Ip '10.1.1.10'
Check 'Ticket redeems to the auth user with a session id' ($au -and $au.Sid -and $au.Username -eq 'pol1')
Check 'Ticket is single-use' (-not (Use-PortalLoginTicket -Ticket $ok2.ticket -Ip '10.1.1.10'))
$fake = @{ RemoteIp = '10.1.1.10'; Headers = @{}; Auth = @{ User = $au } }
$api = Invoke-PortalApi -WebEvent $fake -Action { param($u) $u.username }
Check 'API call with a live session succeeds' ($api.Status -eq 200 -and $api.Body -eq 'LOCAL\pol1')
$re = Invoke-PortalApi -WebEvent $fake -RequireReauth -Action { 'x' }
Check 'Fresh sign-in counts as recent authentication' ($re.Status -eq 200)
$sessFile = Join-Path $temp 'data/security/sessions.json'
$ss = Read-PortalJson -Path $sessFile; $ss[$au.Sid].reauthAt = [datetime]::UtcNow.AddMinutes(-30).ToString('o'); Write-PortalJson -Path $sessFile -Value $ss
$re2 = Invoke-PortalApi -WebEvent $fake -RequireReauth -Action { 'x' }
Check 'Sensitive action asks for re-authentication' ($re2.Status -eq 401 -and $re2.Body.fields.code -eq 'REAUTH_REQUIRED')
$null = Confirm-PortalReauthentication -User (Get-PortalUserContext -AuthUser $au) -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.10'
Check 'Re-authentication re-opens the window' ((Invoke-PortalApi -WebEvent $fake -RequireReauth -Action { 'x' }).Status -eq 200)
$ss = Read-PortalJson -Path $sessFile; $before = $ss[$au.Sid].lastActivity
$ss[$au.Sid].lastActivity = [datetime]::UtcNow.AddMinutes(-20).ToString('o'); Write-PortalJson -Path $sessFile -Value $ss
$bg = @{ RemoteIp = '10.1.1.10'; Headers = @{ 'X-Portal-Background' = '1' }; Auth = @{ User = $au } }
$null = Invoke-PortalApi -WebEvent $bg -Action { 'x' }
Check 'Background polling does not count as activity' ((ConvertTo-PortalUtc (Read-PortalJson -Path $sessFile)[$au.Sid].lastActivity) -eq (ConvertTo-PortalUtc $ss[$au.Sid].lastActivity))
$ss = Read-PortalJson -Path $sessFile; $ss[$au.Sid].lastActivity = [datetime]::UtcNow.AddMinutes(-31).ToString('o'); Write-PortalJson -Path $sessFile -Value $ss
$idle = Invoke-PortalApi -WebEvent $fake -Action { 'x' }
Check 'Idle timeout (30 min) ends the session' ($idle.Status -eq 401 -and $idle.Body.fields.code -eq 'SESSION_IDLE')
Check 'Ended session stays ended' ((Invoke-PortalApi -WebEvent $fake -Action { 'x' }).Body.fields.code -eq 'SESSION_EXPIRED')
$noSid = Invoke-PortalApi -WebEvent @{ RemoteIp = '1.1.1.1'; Headers = @{}; Auth = @{ User = @{ Username = 'x'; Domain = 'LOCAL'; PortalRoles = @('Requester') } } } -Action { 'x' }
Check 'Session without a server record is rejected' ($noSid.Status -eq 401)

Set-PortalLocalUserEntry -Username 'pol2' -Roles Requester -Password 'Temp-Passw0rd-abc' -New -Actor 'LOCAL\admin'
$t2 = Invoke-PortalLogin -Username 'pol2' -Password 'Temp-Passw0rd-abc' -Ip '10.1.1.11'
$au2 = Use-PortalLoginTicket -Ticket $t2.ticket -Ip '10.1.1.11'
$f2 = @{ RemoteIp = '10.1.1.11'; Headers = @{}; Auth = @{ User = $au2 } }
$blocked = Invoke-PortalApi -WebEvent $f2 -Action { 'x' }
Check 'Pending password change blocks the API' ($blocked.Status -eq 403 -and $blocked.Body.fields.code -eq 'PASSWORD_CHANGE_REQUIRED')
Check '...but account self-service stays available' ((Invoke-PortalApi -WebEvent $f2 -AllowRestricted -Action { 'x' }).Status -eq 200)
Revoke-PortalSession -Username 'LOCAL\pol2' -Actor 'LOCAL\admin'
Check 'Revoked session is refused' ((Invoke-PortalApi -WebEvent $f2 -AllowRestricted -Action { 'x' }).Body.fields.code -eq 'SESSION_REVOKED')

1..5 | ForEach-Object { $null = Invoke-PortalLogin -Username 'pol1' -Password 'wrong-password' -Ip '10.1.1.12' }
$locked = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.12'
Check 'Lockout after 5 failures (even with the right password)' (-not $locked.ok -and $locked.message -match 'Too many')
Check 'Lockout listed for administrators' (@(Get-PortalLockoutList | Where-Object { $_.name -eq 'pol1' }).Count -eq 1)
Clear-PortalLockout -Key 'u:pol1' -Actor 'LOCAL\admin'
Check 'Unlock restores sign-in' ((Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.12').ok)
$unknown = Invoke-PortalLogin -Username 'nobody' -Password 'whatever-123' -Ip '10.1.1.13'
Check 'Unknown and wrong-password users get the same message' ($unknown.message -eq 'Invalid username or password.')

Write-Host "`nMFA (TOTP)" -ForegroundColor Cyan
Check 'RFC 6238 test vector (SHA1, T=59)' ((Get-PortalTotpCode -Secret ([Text.Encoding]::ASCII.GetBytes('12345678901234567890')) -Step 1) -eq '287082')
Check 'Base32 round trip' ((ConvertTo-Base32 ([Text.Encoding]::ASCII.GetBytes('foobar'))) -eq 'MZXW6YTBOI' -and [Text.Encoding]::ASCII.GetString((ConvertFrom-Base32 'MZXW6YTBOI')) -eq 'foobar')
$en = Start-PortalMfaEnrollment -Username 'LOCAL\pol1'
Check 'Enrolment returns an otpauth URI' ($en.uri -like 'otpauth://totp/*secret=*')
$sec = ConvertFrom-Base32 $en.secret
$badEnroll = $false; try { $null = Complete-PortalMfaEnrollment -Username 'LOCAL\pol1' -Code '000000' } catch { $badEnroll = $true }
Check 'Wrong code does not enrol' $badEnroll
$rc = @(Complete-PortalMfaEnrollment -Username 'LOCAL\pol1' -Code (Get-PortalTotpCode -Secret $sec -Step ((Get-TotpStep) - 1)))
Check 'Enrolment issues 10 recovery codes' ($rc.Count -eq 10)
Check 'MFA seed stored encrypted' (-not ((Get-Content (Join-Path $temp 'data/security/mfa.json') -Raw) -match $en.secret))
$m1 = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Ip '10.1.1.14'
Check 'Password alone is not enough once enrolled' (-not $m1.ok -and $m1.next -eq 'mfa')
$code = Get-PortalTotpCode -Secret $sec -Step (Get-TotpStep)
$m2 = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Otp $code -Ip '10.1.1.14'
Check 'Password + TOTP signs in' ($m2.ok)
$m3 = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Otp $code -Ip '10.1.1.14'
Check 'A TOTP code cannot be replayed' (-not $m3.ok)
$m4 = Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Otp $rc[0] -Ip '10.1.1.14'
Check 'Recovery code signs in' ($m4.ok)
Check 'Recovery code is single-use' (-not (Invoke-PortalLogin -Username 'pol1' -Password 'Third-Passw0rd-xyz' -Otp $rc[0] -Ip '10.1.1.14').ok)
Clear-PortalLockout -Key 'u:pol1' -Actor 'LOCAL\admin'
$tA = Invoke-PortalLogin -Username 'admin' -Password 'ChangeMe-2026!' -Ip '10.1.1.15'
$auA = Use-PortalLoginTicket -Ticket $tA.ticket -Ip '10.1.1.15'
$gate = Invoke-PortalApi -WebEvent @{ RemoteIp = '10.1.1.15'; Headers = @{}; Auth = @{ User = $auA } } -Action { 'x' }
Check 'Admin without authenticator is sent to MFA enrolment (after password change)' ($gate.Status -eq 403 -and $gate.Body.fields.code -in 'PASSWORD_CHANGE_REQUIRED', 'MFA_ENROLLMENT_REQUIRED')
Check 'MFA required for administrative roles' (Test-PortalMfaRequired -User $admin)
Check 'MFA optional for requesters' (-not (Test-PortalMfaRequired -User $requester))

Write-Host "`nPermissions and networks" -ForegroundColor Cyan
$catAdmin = Get-PortalUserContext -AuthUser @{ Username = 'cadm'; Domain = 'CORP'; PortalRoles = @('CatalogAdmin', 'Requester') }
Check 'CatalogAdmin manages the catalog' (Test-PortalPermission -User $catAdmin -Permission 'catalog.manage')
Check 'CatalogAdmin cannot open the vault' (-not (Test-PortalPermission -User $catAdmin -Permission 'vault.manage'))
Check 'VaultAdmin cannot manage security' (-not (Test-PortalPermission -User $vaultApprover -Permission 'security.manage'))
Check 'CIDR matching (IPv4/IPv6)' ((Test-PortalIpInCidr -Ip '10.20.30.40' -Cidr '10.20.0.0/16') -and -not (Test-PortalIpInCidr -Ip '10.21.0.1' -Cidr '10.20.0.0/16') -and (Test-PortalIpInCidr -Ip 'fd00::5' -Cidr 'fd00::/64'))
$lockMe = $false; try { Set-PortalSecurityPolicy -Policy @{ adminAllowedCidrs = @('192.168.50.0/24') } -Actor 'LOCAL\admin' -ActorIp '10.1.1.1' } catch { $lockMe = $_.Exception.Message -match 'lock you out' }
Check 'Admin network that excludes the caller is refused' $lockMe
Set-PortalSecurityPolicy -Policy @{ adminAllowedCidrs = @('10.1.0.0/16') } -Actor 'LOCAL\admin' -ActorIp '10.1.1.1'
$adm2 = Get-PortalUserContext -AuthUser @{ Username = 'padmin'; Domain = 'CORP'; Groups = @('PortalAdmins') } -ClientIp '172.16.0.9'
Check 'Admin roles dropped outside the admin networks' (-not ($adm2.roles -contains 'Admin') -and $adm2.networkRestricted)
$adm3 = Get-PortalUserContext -AuthUser @{ Username = 'padmin'; Domain = 'CORP'; Groups = @('PortalAdmins') } -ClientIp '10.1.200.3'
Check '...and kept inside them' ($adm3.roles -contains 'Admin')
Set-PortalSecurityPolicy -Policy @{ adminAllowedCidrs = @() } -Actor 'LOCAL\admin'
$badPol = $false; try { Set-PortalSecurityPolicy -Policy @{ session = @{ idleTimeoutMinutes = 1 } } -Actor 'LOCAL\admin' } catch { $badPol = $true }
Check 'Idle timeout range validated' $badPol

Write-Host "`nIdentity providers" -ForegroundColor Cyan
Set-PortalVaultEntry -Id 'ldap-bind' -Type UsernamePassword -Username 'uid=svc-portal,ou=people,dc=example,dc=org' -Secret 'Svc-Passw0rd!' -Scope @{ system = $true } -Actor 'LOCAL\admin' -New
$ldapHost = if ($env:SSP_TEST_LDAP_HOST) { $env:SSP_TEST_LDAP_HOST } else { '127.0.0.1' }
Set-PortalIdentityProvider -Provider ([ordered]@{ id = 'lab'; name = 'Lab OpenLDAP'; enabled = $true; flavor = 'openldap'; domains = @('example.org', 'LAB')
    hosts = @($ldapHost); port = [int]$(if ($env:SSP_TEST_LDAP_PORT) { $env:SSP_TEST_LDAP_PORT } else { 3636 }); security = 'ldaps'; baseDn = 'dc=example,dc=org'
    bindMode = 'search'; bindCredential = 'ldap-bind'; usernamePrefix = 'LAB'; tls = @{ verify = $true } }) -New -Actor 'LOCAL\admin'
$badProv = $false; try { Set-PortalIdentityProvider -Provider @{ id = 'x'; flavor = 'ad'; hosts = @('dc'); baseDn = 'DC=x'; security = 'none' } -Actor 'LOCAL\admin' } catch { $badProv = $true }
Check 'Unencrypted LDAP refused without allowInsecure' $badProv
Check 'Routing: DOMAIN\user -> provider' ((Resolve-PortalLoginTarget -Username 'LAB\alice').provider.id -eq 'lab')
Check 'Routing: user@domain -> provider' ((Resolve-PortalLoginTarget -Username 'alice@example.org').provider.id -eq 'lab')
Check 'Routing: existing local account stays local' ((Resolve-PortalLoginTarget -Username 'admin').kind -eq 'local')
Check 'Routing: unknown domain is rejected' (-not (Resolve-PortalLoginTarget -Username 'alice@unknown.test'))
Check 'LDAP filter escaping (RFC 4515)' ((ConvertTo-PortalLdapFilterValue 'a*(b)\c') -eq 'a\2a\28b\29\5cc')
if ($env:SSP_TEST_LDAP_CA -or $env:LDAPTLS_CACERT) {
    $cfgT = Read-PortalJson -Path $cfgPath
    $cfgT.auth.roleMapping['Admin'] = @(@($cfgT.auth.roleMapping['Admin']) + 'SSP-Admins'); $cfgT.auth.roleMapping['Requester'] = @(@($cfgT.auth.roleMapping['Requester']) + 'SSP-Requesters')
    $cloudTeam = $cfgT.teams | Where-Object { $_.id -eq 'Cloud' }; $cloudTeam.adGroups = @(@($cloudTeam.adGroups) + 'SSP-Team-Cloud')
    Write-PortalJson -Path $cfgPath -Value $cfgT
    $lt = Test-PortalIdentityProvider -Id 'lab' -LookupUser 'bob'
    Check 'LDAP test connection (service bind + user lookup)' ($lt.ok -and (@($lt.steps)[-1].groups -contains 'SSP-Team-Cloud'))
    $lb = Invoke-PortalLogin -Username 'LAB\bob' -Password 'Bob-Passw0rd!' -Ip '10.2.0.1'
    $lbu = Use-PortalLoginTicket -Ticket $lb.ticket -Ip '10.2.0.1'
    $lctx = Get-PortalUserContext -AuthUser $lbu
    Check 'OpenLDAP sign-in maps groups to role and team' ($lb.ok -and $lctx.username -eq 'LAB\bob' -and $lctx.roles -contains 'Requester' -and $lctx.teams -contains 'Cloud')
    Check 'OpenLDAP wrong password refused' (-not (Invoke-PortalLogin -Username 'bob@example.org' -Password 'nope-nope-nope' -Ip '10.2.0.1').ok)
    $la = Invoke-PortalLogin -Username 'alice@example.org' -Password 'Alice-Passw0rd!' -Ip '10.2.0.2'
    $lau = Use-PortalLoginTicket -Ticket $la.ticket -Ip '10.2.0.2'
    $lag = Invoke-PortalApi -WebEvent @{ RemoteIp = '10.2.0.2'; Headers = @{}; Auth = @{ User = $lau } } -Action { 'x' }
    Check 'Directory admin must enrol MFA before using the portal' ($la.ok -and $lag.Body.fields.code -eq 'MFA_ENROLLMENT_REQUIRED')
}
else { Write-Host '  [SKIP] live LDAP tests (set LDAPTLS_CACERT / SSP_TEST_LDAP_* to a test directory)' -ForegroundColor DarkYellow }

Write-Host "`nReview fixes" -ForegroundColor Cyan
Check 'SoD also applies to Admin (implies VaultAdmin)' (-not (Test-PortalCanApprove -Request (New-PortalRequest -Item $credItem -Values $credChk.values -User $requester) -User $admin))
Check 'Lockout key is canonical (DOMAIN\u, u@d, u)' ((& (Get-Module Portal.Auth) { Get-LockKey 'CORP\JDoe' }) -eq (& (Get-Module Portal.Auth) { Get-LockKey 'jdoe@corp.example.com' }))
$riItem = [ordered]@{ id = 'x'; inputs = @(@{ name = 'A'; type = 'text'; requireReauth = $true }) }
Check 'Input-level requireReauth applies to submission' (Test-PortalItemRequiresReauth -Item $riItem)
$sw = [Diagnostics.Stopwatch]::StartNew(); $null = Test-PortalLocalCredential -Username 'no-such-user' -Password 'x'; $t1 = $sw.ElapsedMilliseconds
Check 'Unknown local user costs as much as a wrong password' ($t1 -ge 700)
if ($env:SSP_TEST_LDAP_CA -or $env:LDAPTLS_CACERT) {
    $lb2 = Invoke-PortalLogin -Username 'bob@example.org' -Password 'Bob-Passw0rd!' -Ip '10.2.0.9'
    $bobCtx = Get-PortalUserContext -AuthUser (Use-PortalLoginTicket -Ticket $lb2.ticket -Ip '10.2.0.9')
    Check 'Directory user can re-authenticate against own provider' ((Confirm-PortalReauthentication -User $bobCtx -Password 'Bob-Passw0rd!' -Ip '10.2.0.9').ok)
}

Write-Host "`nPhase 3 platform: data files, lookups, storage rescan, reports" -ForegroundColor Cyan
Check 'Data files created at first start (software, baselines, backup)' (@('software', 'version-baseline', 'hardening-baseline', 'backup' | Where-Object { Test-Path (Join-Path $temp "config/$_.json") }).Count -eq 4)
Check 'Shipped data files are valid' (-not @(Get-PortalDataFileList | Where-Object { @(Test-PortalDataFile -Name $_.name -Content $_.content).Count }).Count)
$cfgNow = Get-PortalConfig -Force
Check 'Operations settings present (storage cooldown 10 min)' ($cfgNow.Contains('operations') -and $cfgNow.operations.storage.rescanCooldownMinutes -eq 10)
$swJson = Get-Content (Join-Path $temp 'config/software.json') -Raw
$bad = $swJson | ConvertFrom-Json -AsHashtable; $bad.packages += $bad.packages[0]
$dfErr = try { Set-PortalDataFile -Name software -Json ($bad | ConvertTo-Json -Depth 20) -Actor 'admin'; $null } catch { @($_.Exception.Data['errors']) }
Check 'Invalid data file rejected with reasons (duplicate package)' ($dfErr -and ($dfErr -join ' ') -match 'Duplicate package')
$ok = $swJson | ConvertFrom-Json -AsHashtable; ($ok.packages | Where-Object id -eq 'monitoring-agent-win').status = 'Approved'
Set-PortalDataFile -Name software -Json ($ok | ConvertTo-Json -Depth 20) -Actor 'admin'
Check 'Data file saved with backup copy' (@(Get-ChildItem (Join-Path $temp 'config/_backup') -Filter 'software.*.json' -ErrorAction SilentlyContinue).Count -ge 1)
$set = @(Get-PortalSoftwareSet -Os windows) | Select-Object -First 1
Check 'Software set: only Approved packages installable, others listed as skipped' ($set -and @($set.packages).id -contains 'monitoring-agent-win' -and @($set.skipped).Count -ge 1)
Check 'Backup agent stays pending (not installable)' (-not (@(Get-PortalSoftwareSet) | ForEach-Object { @($_.packages).id } | Where-Object { $_ -match 'backup' }))

$abItem = Get-PortalCatalogItem -Id 'agent-baseline'
Check 'Lookup softwareSets' (@(Get-PortalLookupOptions -Item $abItem -InputName 'BaselineSet' -Values @{ Site = 'DC1' }).Count -ge 1)
$bpItem = Get-PortalCatalogItem -Id 'backup-policy'
Check 'Lookup backupPolicies (vendor-agnostic)' (@(Get-PortalLookupOptions -Item $bpItem -InputName 'Policy' -Values @{ Site = 'DC1' }).value -contains 'Gold')

$invPath = Join-Path $temp 'data/inventory/DC1.json'
$inv = Read-PortalJson -Path $invPath
$inv['hosts'] = @(
    [ordered]@{ name = 'esx01.test'; cluster = 'CL-APP-01'; connectionState = 'Connected'; maintenance = $false; version = '8.0.3'; build = 24022510 },
    [ordered]@{ name = 'esx02.test'; cluster = 'CL-APP-01'; connectionState = 'Connected'; maintenance = $true; version = '8.0.3'; build = 24022510 },
    [ordered]@{ name = 'esx09.test'; cluster = 'CL-DB-01'; connectionState = 'Connected'; maintenance = $false; version = '8.0.3'; build = 24022510 })
$inv['vdSwitches'] = @([ordered]@{ name = 'DVS-PROD'; version = '8.0.0'; hosts = 3 })
Write-PortalJson -Path $invPath -Value $inv
$hmItem = Get-PortalCatalogItem -Id 'host-maintenance'
$hostOpts = @(Get-PortalLookupOptions -Item $hmItem -InputName 'HostName' -Values @{ Site = 'DC1'; Cluster = 'CL-APP-01' })
Check 'Lookup hosts filtered by cluster' ($hostOpts.Count -eq 2 -and $hostOpts.value -notcontains 'esx09.test')
Check 'Host maintenance is Admin-only with re-authentication' (-not (Test-PortalItemAccess -Item $hmItem -User $requester) -and (Test-PortalItemRequiresReauth -Item $hmItem))

$dsItem = Get-PortalCatalogItem -Id 'datastore-create'
Check 'New datastore requires re-authentication' (Test-PortalItemRequiresReauth -Item $dsItem)
$noScan = try { $null = Get-PortalLookupOptions -Item $dsItem -InputName 'Lun' -Values @{ Site = 'DC1'; Cluster = 'CL-APP-01' }; '' } catch { $_.Exception.Message }
Check 'LUN lookup never rescans by itself (asks for an explicit rescan)' ($noScan -match 'Rescan storage')
$st1 = Start-PortalStorageRescan -Site 'DC1' -Cluster 'CL-APP-01' -User $requester -Ip '10.9.9.9' -Rescan -ItemId 'datastore-create'
Check 'Rescan starts (out of process) and locks the cluster' ($st1.running -and $st1.lockedBy -eq $requester.username)
$e409 = try { $null = Start-PortalStorageRescan -Site 'DC1' -Cluster 'CL-APP-01' -User $admin -Ip '10.9.9.8' -Rescan; 0 } catch { [int]$_.Exception.Data['status'] }
Check 'Second rescan while running is refused (409)' ($e409 -eq 409)
for ($i = 0; $i -lt 60 -and (Get-PortalStorageView -Site 'DC1' -Cluster 'CL-APP-01').running; $i++) { Start-Sleep -Milliseconds 500 }
$v2 = Get-PortalStorageView -Site 'DC1' -Cluster 'CL-APP-01'
Check 'Scan without vCenter ends Failed and releases the lock' (-not $v2.running -and $v2.state -eq 'Failed')
$e429 = try { $null = Start-PortalStorageRescan -Site 'DC1' -Cluster 'CL-APP-01' -User $admin -Ip '10.9.9.8' -Rescan; 0 } catch { [int]$_.Exception.Data['status'] }
Check 'Rescan inside the 10-minute cooldown is refused (429)' ($e429 -eq 429 -and $v2.cooldownSeconds -gt 500)
$aud = @(Get-Content (Get-PortalPath -Name Audit) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object action -eq 'storage.rescan')
Check 'Rescan audited with user, time and IP' ($aud.Count -eq 1 -and $aud[0].actor -eq $requester.username -and $aud[0].details.ip -eq '10.9.9.9')
Complete-PortalStorageScan -Site 'DC1' -Cluster 'CL-APP-01' -Devices @(
    [ordered]@{ canonicalName = 'naa.600a0b80001'; sizeGB = 2048; vendor = 'PURE'; model = 'FlashArray'; allHosts = $true },
    [ordered]@{ canonicalName = 'naa.600a0b80002'; sizeGB = 1024; vendor = 'PURE'; model = 'FlashArray'; allHosts = $false }) -Hosts @('esx01.test')
$lunOpts = @(Get-PortalLookupOptions -Item $dsItem -InputName 'Lun' -Values @{ Site = 'DC1'; Cluster = 'CL-APP-01' })
Check 'LUN lookup lists only devices visible to every host (with scan timestamp)' ($lunOpts.Count -eq 1 -and $lunOpts[0].value -eq 'naa.600a0b80001' -and $lunOpts[0].label -match 'scanned')
Enter-PortalStorageLock -Site 'DC1' -Cluster 'CL-APP-01' -By 'job-1'
$lockErr = try { Enter-PortalStorageLock -Site 'DC1' -Cluster 'CL-APP-01' -By 'job-2'; '' } catch { $_.Exception.Message }
Exit-PortalStorageLock -Site 'DC1' -Cluster 'CL-APP-01'
Check 'Job handlers share the per-cluster lock' ($lockErr -match 'already running' -and -not (Get-PortalStorageView -Site 'DC1' -Cluster 'CL-APP-01').running)

$authz = [ordered]@{ by = $requester.username; at = (Get-PortalTimestamp); ip = '10.9.9.9'; reauthenticated = $true }
$tItem = (Get-PortalCatalog).items | Where-Object { $_.id -eq 'vm-snapshot' } | Select-Object -First 1
$rq = New-PortalRequest -Item $tItem -Values ([ordered]@{ Site = 'DC1'; VMName = 'APPWEB01'; ChangeTicket = 'CHG1'; RetentionDays = 3 }) -User $requester -Authorization $authz
Check 'Request keeps re-authentication evidence (who / when / IP)' ((Get-PortalRequest -Id $rq.id).authorization.ip -eq '10.9.9.9')
Import-Module (Join-Path $temp 'automation/lib/Portal.Report.psm1') -Force
$rctx = [pscustomobject]@{ RequestId = $rq.id; ReportDir = (Get-PortalReportDir -Id $rq.id) }
$files = New-PortalReport -Title 'Test report' -Context $rctx -Sections @(New-PortalReportSection -Title 'Rows' -Rows @([ordered]@{ Name = '<script>alert(1)</script>'; Status = 'FAIL' }))
$html = Get-Content (Join-Path $rctx.ReportDir 'test-report.html') -Raw
Check 'Report written as HTML + CSV, values encoded' (@($files).Count -eq 2 -and $html -notmatch '<script>alert' -and $html -match 's-fail')
Check 'Request lists its reports; path traversal rejected' (@(Get-PortalRequestReport -Id $rq.id).Count -eq 2 -and -not (Get-PortalRequestReport -Id $rq.id -Name '../x.html'))
Check 'Request view exposes reports' (@((Get-PortalRequestView -Request (Get-PortalRequest -Id $rq.id) -User $requester).reports).Count -eq 2)

Write-Host "`nUpgrade: legacy Windows-AD configuration" -ForegroundColor Cyan
$legacy = Read-PortalJson -Path $cfgPath
$legacy.auth.Remove('providers'); $legacy.auth.Remove('defaultProvider'); $legacy.Remove('security'); $legacy.Remove('vault')
$legacy.auth['provider'] = 'WindowsAD'; $legacy.auth['fqdn'] = 'corp.example.com'; $legacy.auth['domain'] = 'CORP'
$legacy.portal['sessionDurationMinutes'] = 600
Write-PortalJson -Path $cfgPath -Value $legacy
Initialize-PortalConfiguration | Out-Null
$up2 = Read-PortalJson -Path $cfgPath
$adp = @($up2.auth.providers)[0]
Check 'Legacy AD login becomes an LDAP provider' ($adp.id -eq 'ad' -and $adp.baseDn -eq 'DC=corp,DC=example,DC=com' -and $adp.usernamePrefix -eq 'CORP' -and $adp.security -eq $(if ($IsWindows) { 'negotiate' } else { 'ldaps' }))
Check 'Session duration carried into security.session' ($up2.security.session.absoluteTimeoutMinutes -eq 600 -and -not $up2.portal.Contains('sessionDurationMinutes'))
Check 'New admin roles added to role mapping' ($up2.auth.roleMapping.Contains('VaultAdmin') -and $up2.vault.keyProvider -eq 'auto')

Write-Host "`nUpgrade: deployment without catalog team roles / site values" -ForegroundColor Cyan
$oldCat = Read-PortalJson -Path $cfgPath
$oldCat.Remove('catalog'); foreach ($s in $oldCat.sites) { $s.Remove('catalogValues') }
$oldCat.teams = @([ordered]@{ id = 'OpsTeamA'; name = 'Ops A'; adGroups = @() }, [ordered]@{ id = 'CloudTeamB'; name = 'Cloud B'; adGroups = @() })
Write-PortalJson -Path $cfgPath -Value $oldCat
Initialize-PortalConfiguration | Out-Null
$upCat = Read-PortalJson -Path $cfgPath
Check 'Team roles mapped to the existing teams' ($upCat.catalog.teamRoles.datacenter -eq 'OpsTeamA' -and $upCat.catalog.teamRoles.cloud -eq 'CloudTeamB')
Check 'Every site receives the declared catalog values (TBD placeholders)' (@($upCat.sites | Where-Object { $_.catalogValues.windowsTemplate -like 'TBD-*' }).Count -eq @($upCat.sites).Count)

Write-Host "`n1.2: Aria Operations connection, operations upgrade, report attachments" -ForegroundColor Cyan
$c12 = Read-PortalJson -Path $cfgPath
foreach ($s in $c12.sites) { $s.Remove('aria') }
$c12.operations.Remove('troubleshooting'); $c12.operations.Remove('batchBuild')
Write-PortalJson -Path $cfgPath -Value $c12
Initialize-PortalConfiguration | Out-Null
$u12 = Read-PortalJson -Path $cfgPath
Check 'Upgrade adds a disabled Aria section to every site' (@($u12.sites | Where-Object { $_.aria -and -not $_.aria.enabled -and $_.aria.credential.id -eq "aria-$($_.code.ToLower())" }).Count -eq @($u12.sites).Count)
Check 'Upgrade adds missing operations sections (troubleshooting, batchBuild) without touching others' ([bool]$u12.operations.troubleshooting.timeZone -and $u12.operations.batchBuild.stuckMinutes -eq 45 -and $u12.operations.snapshots)
$e12 = try { Set-PortalSiteSettings -Code 'DC1' -Settings @{ aria = @{ enabled = $true; endpoint = '' } } -Actor 'test'; '' } catch { $_.Exception.Message }
Check 'Aria cannot be enabled without an endpoint' ($e12 -match 'endpoint')
$e12 = try { Set-PortalSiteSettings -Code 'DC1' -Settings @{ aria = @{ endpoint = 'ops01 bad"host' } } -Actor 'test'; '' } catch { $_.Exception.Message }
Check 'Aria endpoint validated' ($e12 -match 'host name')
Set-PortalSiteSettings -Code 'DC1' -Settings @{ aria = @{ enabled = $true; endpoint = 'https://ops01.corp.example.com/ui/'; authSource = 'CORP-AD'; invalidCertificateAction = 'Fail'; reports = @(@{ id = 'a1b2-c3'; name = 'VM Troubleshooting'; subject = @('VirtualMachine') }) } } -Actor 'test'
Set-PortalSiteAriaCredential -Code 'DC1' -Username 'svc-aria-ro@corp' -Password 'Ar1a-Secret-99' -Actor 'test'
$av = (@(Get-PortalSiteView) | Where-Object code -eq 'DC1').aria
Check 'Aria settings saved (endpoint normalised, auth source, TLS, offered reports)' ($av.enabled -and $av.endpoint -eq 'ops01.corp.example.com' -and $av.authSource -eq 'CORP-AD' -and $av.invalidCertificateAction -eq 'Fail' -and @($av.reports).Count -eq 1)
Check 'Aria account stored in the vault, never in the view or the config' ($av.credential.configured -and $av.credential.username -eq 'svc-aria-ro@corp' -and ((Get-PortalSiteView | ConvertTo-Json -Depth 10) -notmatch 'Ar1a-Secret-99') -and ((Get-Content $cfgPath -Raw) -notmatch 'Ar1a-Secret-99'))
$badRep = try { Set-PortalSiteSettings -Code 'DC1' -Settings @{ aria = @{ reports = @(@{ id = '../x'; name = 'x' }) } } -Actor 'test'; $false } catch { $true }
Check 'Report definition ids validated' $badRep
$rq = @(Get-ChildItem (Join-Path $temp 'data/requests') -Filter 'REQ-*.json' | Select-Object -First 1)
if ($rq.Count) {
    $rid = [IO.Path]::GetFileNameWithoutExtension($rq[0].Name)
    $rdir = Get-PortalReportDir -Id $rid; $null = New-Item -ItemType Directory -Path $rdir -Force
    Set-Content -LiteralPath (Join-Path $rdir 'aria-report-x.pdf') -Value 'pdf'; Set-Content -LiteralPath (Join-Path $rdir 'evidence-x.zip') -Value 'zip'; Set-Content -LiteralPath (Join-Path $rdir 'run.ps1') -Value 'x'
    $lst = @(Get-PortalRequestReport -Id $rid | ForEach-Object name)
    Check 'Request attachments: PDF and ZIP listed, scripts never served' ($lst -contains 'aria-report-x.pdf' -and $lst -contains 'evidence-x.zip' -and $lst -notcontains 'run.ps1' -and -not (Get-PortalRequestReport -Id $rid -Name 'run.ps1') -and (Get-PortalRequestReport -Id $rid -Name 'evidence-x.zip'))
}
$cat12 = Get-PortalCatalog
Check 'All 1.2 items load and validate' (@(@('vm-troubleshoot', 'vm-incident-evidence', 'aria-report', 'report-drs-compliance', 'report-change-impact', 'report-orphaned-vmdk', 'guest-local-groups', 'guest-data-disks', 'vm-move-folder', 'ad-move-computer', 'vm-windows-batch', 'dc-promote', 'spec-copy') | Where-Object { $id = $_; -not ($cat12.items | Where-Object id -eq $id) }).Count -eq 0)

Write-Host "`n1.3: Migration waves (ordered steps, gating, facts)" -ForegroundColor Cyan
$c13 = Read-PortalJson -Path $cfgPath; $c13.operations.Remove('migration')
foreach ($t in $c13.teams) { $t.adGroups = @(if ($t.id -eq 'OpsTeamA') { 'SSP-Team-Infrastructure' } elseif ($t.id -eq 'CloudTeamB') { 'SSP-Team-Cloud' }) }
Write-PortalJson -Path $cfgPath -Value $c13
Initialize-PortalConfiguration | Out-Null
Check 'Upgrade adds operations.migration with the defaults' ((Read-PortalJson -Path $cfgPath).operations.migration.credentials.veeam -eq 'migration-veeam')
$c13 = Read-PortalJson -Path $cfgPath; $c13.operations.migration = Get-PortalMigrationDefaults; Write-PortalJson -Path $cfgPath -Value $c13   # neutral values (an edition may ship its own)
$mUser  = Get-PortalUserContext -AuthUser @{ Username = 'mops'; Name = 'Migration Op'; Domain = 'CORP'; Groups = @('PortalUsers', 'SSP-Team-Infrastructure') }
$mCloud = Get-PortalUserContext -AuthUser @{ Username = 'mcloud'; Name = 'Cloud Op'; Domain = 'CORP'; Groups = @('PortalUsers', 'SSP-Team-Cloud') }
$ms = Get-PortalMigrationSettings
Check 'Migration settings: defaults merged (no client values)' ($ms.renamePrefix -eq 'MIGRATED_' -and -not $ms.veeam.server -and @($ms.sourceSites).Count -eq 0)
$pl = ConvertFrom-PortalMigrationVmList -Text "APP01, app01; DB01 # db`n# comment`nWEB01`nbad name!"
Check 'VM list: separators, comments, duplicates, invalid names' ((($pl.names) -join ',') -eq 'APP01,DB01,WEB01,name!' -or ((($pl.names) -join ',') -eq 'APP01,DB01,WEB01,bad' -and $pl.errors.Count -eq 1))
$e13 = try { New-PortalMigrationWave -Name 'Wave A' -VmList 'APP01' -TargetSite 'DC1' -User $mUser; '' } catch { [string]$_.Exception.Data['fields']['targetSite'] }
Check 'Wave refused while no source site is configured' ($e13 -match 'source')
$bad13 = try { Set-PortalMigrationSettings -Settings @{ sourceSites = @('DC1'); targetSites = @('DC1') } -Actor 'test'; $false } catch { $true }
Check 'Settings: a site cannot be source and target' $bad13
$null = Set-PortalMigrationSettings -Settings @{ sourceSites = @('DC2'); targetSites = @('DC1'); veeam = @{ server = 'vbr01.corp.example.com' } } -Actor 'test'
Check 'Settings saved, partial sections completed' ((Get-PortalMigrationSettings).veeam.jobProfile.scheduleTime -eq '22:00' -and (Get-PortalMigrationSettings).veeam.server -eq 'vbr01.corp.example.com')
Check 'Requester of the datacenter team may use migration' (Test-PortalMigrationAccess -User $mUser)
Check 'Cloud-only user may not' (-not (Test-PortalMigrationAccess -User $mCloud))
Check 'Wave steps hidden from the marketplace, the sweep tool too' (-not (@(Get-PortalCatalogForUser -User $admin).id | Where-Object { $_ -like 'migration-*' }))
$e13 = try { New-PortalMigrationWave -Name 'Wave A' -VmList 'APP01' -TargetSite 'DC2' -User $mUser; '' } catch { [string]$_.Exception.Data['fields']['targetSite'] }
Check 'Target cannot be a source site' ($e13 -match 'source site')
$w13 = New-PortalMigrationWave -Name 'Wave A' -VmList "APP01`nDB01" -TargetSite 'DC1' -User $mUser
Check 'Wave created (id, VMs, Open)' ($w13.id -match '^WAVE-\d{8}-[A-F0-9]{4}$' -and @($w13.vms).Count -eq 2 -and $w13.status -eq 'Open')
$e13 = try { New-PortalMigrationWave -Name 'Wave B' -VmList 'db01' -TargetSite 'DC1' -User $mUser; '' } catch { [string]$_.Exception.Data['fields']['vms'] }
Check 'A VM cannot be in two open waves' ($e13 -match $w13.id)
$v13 = Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)
$st = @{}; foreach ($x in $v13.steps) { $st[$x.id] = $x }
Check 'Steps in execution order (12 + 2 recovery)' (@($v13.steps).Count -eq 14 -and (($v13.steps | Select-Object -First 12 | ForEach-Object order) -join ',') -eq '1,2,3,4,5,6,7,8,9,10,11,12')
Check 'Only the pre-flight can run first' ($st['preflight'].canRun -and -not $st['backup-job'].canRun -and -not $st['final-sync'].canRun -and -not $st['rollback'].canRun -and $st['backup-job'].reason -match 'Pre-flight')
$e13 = try { $null = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'restore' -Mode Run -User $mUser; '' } catch { $_.Exception.Message }
Check 'Out-of-order step refused' ($e13 -match 'first')
$r13 = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'preflight' -Mode Validate -User $mUser
$rq13 = Get-PortalRequest -Id $r13.id
Check 'Step request: wave id, target site and dry run injected' ($rq13.values.WaveId -eq $w13.id -and $rq13.values.Site -eq 'DC1' -and $rq13.values.DryRun -eq $true -and $rq13.migration.step -eq 'preflight')
$e13 = try { $null = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'preflight' -Mode Run -User $mUser; '' } catch { $_.Exception.Message }
Check 'One step at a time per wave' ($e13 -match 'one step runs at a time')
$e13 = try { $null = Set-PortalMigrationWaveDefinition -Id $w13.id -Name 'Wave A' -VmList 'APP01' -TargetSite 'DC1' -User $mUser; '' } catch { $_.Exception.Message }
Check 'Definition locked while a step is active' ($e13 -match 'running')
function Complete-TestRun($Id, $Verdict) { $null = Update-PortalRequest -Id $Id -Mutate { param($r) $r.status = 'Succeeded'; $r['result'] = [ordered]@{ Verdict = $Verdict } } }
Complete-TestRun $r13.id 'OK'
$st = @{}; foreach ($x in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$x.id] = $x }
Check 'A validation run does not complete a step' ($st['preflight'].state -eq 'validated' -and -not $st['backup-job'].canRun)
$r13 = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'preflight' -Mode Run -User $mUser; Complete-TestRun $r13.id 'WARN'
$st = @{}; foreach ($x in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$x.id] = $x }
Check 'Pre-flight done (WARN) unlocks backup job and local admin' ($st['preflight'].state -eq 'warn' -and $st['backup-job'].canRun -and $st['local-admin'].canRun -and -not $st['readiness'].canRun)
$null = Set-PortalMigrationWaveDefinition -Id $w13.id -Name 'Wave A' -VmList "APP01`nDB01`nWEB01" -TargetSite 'DC1' -User $mUser
$st = @{}; foreach ($x in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$x.id] = $x }
Check 'New VM list: pre-flight must run again' ($st['preflight'].state -eq 'ready' -and -not $st['backup-job'].canRun -and $st['backup-job'].reason -match 'again')
foreach ($sid in 'preflight', 'backup-job', 'local-admin') { $x = New-PortalMigrationStepRequest -WaveId $w13.id -StepId $sid -Mode Run -Inputs @{ Mode = 'Create' } -User $mUser; Complete-TestRun $x.id 'OK' }
$x = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'network-mode' -Mode Run -Inputs @{ Changes = 'APP01=Keep' } -User $mUser
$null = Update-PortalRequest -Id $x.id -Mutate { param($r) $r.status = 'Failed' }
$st = @{}; foreach ($y in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$y.id] = $y }
Check 'A failed optional step blocks until re-run or skipped' (-not $st['readiness'].canRun -and $st['readiness'].reason -match 'Optional')
$e13 = try { $null = Set-PortalMigrationStepSkip -WaveId $w13.id -StepId 'network-mode' -User $mUser; '' } catch { $_.Exception.Message }
Check 'Skipping needs a reason' ($e13 -match 'why')
$null = Set-PortalMigrationStepSkip -WaveId $w13.id -StepId 'network-mode' -Reason 'all static' -User $mUser
$e13 = try { $null = Set-PortalMigrationStepSkip -WaveId $w13.id -StepId 'readiness' -Reason 'x' -User $mUser; '' } catch { $_.Exception.Message }
Check 'Mandatory steps cannot be skipped' ($e13 -match 'cannot be skipped')
$x = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'readiness' -Mode Run -User $mUser; Complete-TestRun $x.id 'OK'
$wv = Get-PortalMigrationWave -Id $w13.id
$null = Update-PortalMigrationWave -Id $w13.id -Mutate { param($w) $w.steps['readiness'].runs[-1].at = (Get-Date).ToUniversalTime().AddHours(-30).ToString('o') }
$null = Update-PortalRequest -Id $x.id -Mutate { param($r) $r['job'] = [ordered]@{ finishedAt = (Get-Date).ToUniversalTime().AddHours(-30).ToString('o') } }
$st = @{}; foreach ($y in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$y.id] = $y }
Check 'Final sync needs a fresh readiness check' (-not $st['final-sync'].canRun -and $st['final-sync'].reason -match 'old')
$x = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'readiness' -Mode Run -User $mUser; Complete-TestRun $x.id 'OK'
$st = @{}; foreach ($y in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$y.id] = $y }
Check 'Fresh readiness unlocks the final sync' ($st['final-sync'].canRun)
$fs = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'final-sync' -Mode Run -Inputs @{ OnShutdownTimeout = 'Abort' } -User $mUser
Check 'Final sync needs an approval' ((Get-PortalRequest -Id $fs.id).status -eq 'PendingApproval')
$null = Update-PortalRequest -Id $fs.id -Mutate { param($r) $r.status = 'Queued' }
$vw = Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)
$e13 = try { $null = Set-PortalMigrationWaveStatus -Id $w13.id -Status Cancelled -User $mUser; '' } catch { $_.Exception.Message }
Complete-TestRun $fs.id 'OK'
$st = @{}; $vw = Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id); foreach ($y in $vw.steps) { $st[$y.id] = $y }
Check 'Cut-over started: wave CutOver, preparation closed, rollback available' ($vw.status -eq 'CutOver' -and -not $st['preflight'].canRun -and $st['preflight'].reason -match 'cut-over' -and $st['rollback'].canRun -and $st['restore'].canRun)
$null = Update-PortalMigrationWave -Id $w13.id -Mutate { param($w) $w.steps['readiness'].runs[-1].at = (Get-Date).ToUniversalTime().AddDays(-9).ToString('o') }
$null = Update-PortalRequest -Id $x.id -Mutate { param($r) $r['job'] = [ordered]@{ finishedAt = (Get-Date).ToUniversalTime().AddDays(-9).ToString('o') } }
$st = @{}; foreach ($y in (Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)).steps) { $st[$y.id] = $y }
Check 'After the cut-over started, the final sync can run again with an old readiness (readiness is closed)' ($st['final-sync'].canRun -and -not $st['readiness'].canRun)
$e13b = try { $null = Set-PortalMigrationWaveStatus -Id $w13.id -Status Cancelled -User $mUser; '' } catch { $_.Exception.Message }
Check 'A wave cannot be cancelled after the cut-over started' ($e13b -match 'roll it back')
$e13 = try { $null = Set-PortalMigrationWaveDefinition -Id $w13.id -Name 'Wave A' -VmList 'APP01' -TargetSite 'DC1' -User $mUser; '' } catch { $_.Exception.Message }
Check 'VM list frozen after the cut-over' ($e13 -match 'frozen')
$e13 = try { $null = Set-PortalMigrationWaveStatus -Id $w13.id -Status Completed -User $mUser; '' } catch { $_.Exception.Message }
Check 'Completion needs a successful validation' ($e13 -match 'validation')
$inv13 = Read-PortalJson -Path (Join-Path $temp 'data/inventory/DC1.json'); $inv13.datastoreClusters = @(@{ name = 'DSC-APP-01'; freeGB = 9000 })
Write-PortalJson -Path (Join-Path $temp 'data/inventory/DC1.json') -Value $inv13
$rsItem = Get-PortalCatalogItem -Id 'migration-restore'
$rsCl = [string](@(Get-PortalLookupOptions -Item $rsItem -InputName 'Cluster' -Values @{ Site = 'DC1' })[0].value)
$rsDs = [string](@(Get-PortalLookupOptions -Item $rsItem -InputName 'DatastoreCluster' -Values @{ Site = 'DC1' })[0].value)
foreach ($sid in 'restore', 'validate') { $x = New-PortalMigrationStepRequest -WaveId $w13.id -StepId $sid -Mode Run -Inputs $(if ($sid -eq 'restore') { @{ Cluster = $rsCl; DatastoreCluster = $rsDs; DisableJob = 'IfAllOk' } } else { @{} }) -User $mUser; Complete-TestRun $x.id 'OK' }
$e13 = try { $null = Set-PortalMigrationWaveStatus -Id $w13.id -Status Completed -User $mUser; '' } catch { $_.Exception.Message }
Check 'Completion without removing the break-glass accounts needs a comment' ($e13 -match 'break-glass')
Set-PortalMigrationFacts -WaveId $w13.id -Step 'preflight' -Facts @{ verdict = 'OK'; vms = @(@{ name = 'APP01'; site = 'DC2'; family = 'windows'; status = 'OK' }) }
$vw = Get-PortalMigrationWaveView -Wave (Get-PortalMigrationWave -Id $w13.id)
Check 'Facts feed the VM table' ((@($vw.vmTable) | Where-Object name -eq 'APP01').sourceSite -eq 'DC2')
$done = Set-PortalMigrationWaveStatus -Id $w13.id -Status Completed -Comment 'accounts removed by hand' -User $mUser
Check 'Wave completed with a comment' ($done.status -eq 'Completed')
$e13 = try { $null = New-PortalMigrationStepRequest -WaveId $w13.id -StepId 'validate' -Mode Run -User $mUser; '' } catch { $_.Exception.Message }
Check 'A completed wave accepts no more runs' ($e13 -match 'Completed')
$c13 = Get-PortalCatalog
$migItems = @($c13.items | Where-Object { $_.Contains('migration') })
Check 'All 14 migration items load and validate' ($migItems.Count -eq 14 -and @(Get-PortalMigrationSteps | Where-Object item | Where-Object { $i = $_.item; -not ($migItems | Where-Object id -eq $i) }).Count -eq 0)

Write-Host "`nFirst connection: vCenter / Aria Operations discovery" -ForegroundColor Cyan
$invD = Join-Path $temp 'data/inventory'
Set-Content -LiteralPath (Join-Path $temp 'automation/Fake-VCenterDiscovery.ps1') -Value @'
param([string] $Site)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $env:SSP_PORTAL_ROOT 'modules/Portal.Core.psm1') -Force
Import-Module (Join-Path $env:SSP_PORTAL_ROOT 'modules/Portal.Vault.psm1') -Force
$inv = Get-PortalPath -Name Inventory
$d = Read-PortalJson -Path (Join-Path $inv 'fixture.discovery.json')
$s = Get-PortalSite -Code $Site
$cred = Get-PortalVaultCredential -Id $s.credential.id -Purpose site -Actor "site:$Site"   # the stored credential is usable out-of-process
$d.vcenter.user = $cred.UserName
$d.discoveredAt = Get-PortalTimestamp
Write-PortalJson -Path (Join-Path $inv "$Site.discovery.json") -Value $d
if (-not $d.ok) { exit 1 }
Write-PortalJson -Path (Join-Path $inv "$Site.conn.json") -Value ([ordered]@{ ok = $true; testedAt = $d.discoveredAt; vcenter = $s.vcenter; clusters = @($d.clusters | ForEach-Object { $_.name }) })
'@
Set-Content -LiteralPath (Join-Path $temp 'automation/Fake-AriaDiscovery.ps1') -Value @'
param([string] $Site)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $env:SSP_PORTAL_ROOT 'modules/Portal.Core.psm1') -Force
Import-Module (Join-Path $env:SSP_PORTAL_ROOT 'modules/Portal.Vault.psm1') -Force
$inv = Get-PortalPath -Name Inventory
$d = Read-PortalJson -Path (Join-Path $inv 'fixture.aria.json')
$s = Get-PortalSite -Code $Site
$d.user = (Get-PortalVaultCredential -Id $s.aria.credential.id -Purpose site -Actor "aria:$Site").UserName
$d.endpoint = $s.aria.endpoint; $d.discoveredAt = Get-PortalTimestamp
Write-PortalJson -Path (Join-Path $inv "$Site.aria.discovery.json") -Value $d
'@
$fx = [ordered]@{
    ok = $true; durationMs = 1200; certificateTrusted = $false
    vcenter = [ordered]@{ name = 'vcenter-east-01.corp.example.com'; version = '8.0.3'; build = '24322831'; user = '' }
    datacenters = @('DC-East')
    clusters = @([ordered]@{ name = 'CL-PROD-APP'; hosts = 4; ha = $true; drs = $true }, [ordered]@{ name = 'CL-PROD-SQL'; hosts = 2; ha = $true; drs = $true })
    hosts = @([ordered]@{ name = 'esx01.corp.example.com'; cluster = 'CL-PROD-APP'; version = '8.0.3'; dnsDomain = 'corp.example.com'; dnsServers = @('10.20.0.53', '10.20.1.53'); ntpServers = @('ntp.corp.example.com') })
    datastores = @([ordered]@{ name = 'DS01'; capacityGB = 4096; freeGB = 2048 }); datastoreClusters = @()
    portgroups = @([ordered]@{ name = 'dvpg-app-100'; vlanId = 100; kind = 'Distributed' })
    folders = @([ordered]@{ name = 'Portal-Provisioned'; path = 'DC-East/Portal-Provisioned' })
    templates = @([ordered]@{ name = 'TPL-WIN2025'; guestId = 'windows2022srvNext_64Guest'; guestOS = 'Microsoft Windows Server 2025 (64-bit)' }, [ordered]@{ name = 'TPL-ALMA9'; guestId = 'other5xLinux64Guest'; guestOS = 'AlmaLinux (64-bit)' })
    customizationSpecs = @([ordered]@{ name = 'WIN-BASE'; osType = 'Windows' }); contentLibraries = @(); warnings = @()
}
Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx
$fakeVc = Join-Path $temp 'automation/Fake-VCenterDiscovery.ps1'
$secretD = 'Vc-Disc0very-Secret!'
$cn = Connect-PortalVCenter -Address 'https://vcenter-east-01.corp.example.com/ui' -Username 'svc-portal@vsphere.local' -Password $secretD -Actor 'tester' -ScriptPath $fakeVc
$se = Get-PortalSite -Code 'EAST01'
Check 'Connect a vCenter: code from the host name, name from the datacenter, site enabled' ($cn.ok -and $cn.created -and $cn.code -eq 'EAST01' -and $se.name -eq 'DC-East' -and $se.enabled -and $se.vcenter -eq 'vcenter-east-01.corp.example.com')
Check 'Connect a vCenter: credential in the vault, used out-of-process' ((Get-PortalVaultEntry -Id 'vcenter-east01').username -eq 'svc-portal@vsphere.local' -and $cn.summary.user -eq 'svc-portal@vsphere.local' -and $se.credential.id -eq 'vcenter-east01')
Check 'Connect a vCenter: clusters, DNS, folder and catalog values filled' (@($se.defaults.allowedClusters).Count -eq 2 -and $se.defaults.workloadClusters.App -eq 'CL-PROD-APP' -and $se.defaults.workloadClusters.DB -eq 'CL-PROD-SQL' -and $se.defaults.dnsDomain -eq 'corp.example.com' -and ($se.defaults.dnsServers -join ',') -eq '10.20.0.53,10.20.1.53' -and $se.defaults.vmFolder -eq 'Portal-Provisioned' -and $se.catalogValues.windowsTemplate -eq 'TPL-WIN2025' -and $se.catalogValues.linuxTemplate -eq 'TPL-ALMA9' -and $se.catalogValues.linuxCustomizationSpec -like 'TBD-*')
Check 'Connect a vCenter: summary and changes returned; workload clusters checked' ($cn.summary.counts.templates -eq 2 -and @($cn.changes | Where-Object action -eq 'filled').Count -ge 8 -and (Read-PortalJson -Path (Join-Path $invD 'EAST01.conn.json')).workloadClusters.DB.found)
Check 'Connect a vCenter: the password is in none of config, discovery file, site view, audit trail' (((Get-Content $cfgPath -Raw) -notmatch [regex]::Escape($secretD)) -and ((Get-Content (Join-Path $invD 'EAST01.discovery.json') -Raw) -notmatch [regex]::Escape($secretD)) -and ((Get-PortalSiteView | ConvertTo-Json -Depth 20) -notmatch [regex]::Escape($secretD)) -and ((Get-Content (Get-PortalPath -Name Audit) -Raw) -notmatch [regex]::Escape($secretD)))
$audD = Get-Content (Get-PortalPath -Name Audit) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object target -eq 'EAST01'
Check 'Connect a vCenter: audited (create, credential, discover, connect)' (@(@('site.create', 'site.credential', 'site.discover', 'site.connect') | ForEach-Object { $a = $_; [bool]($audD | Where-Object action -eq $a) }) -notcontains $false)
$vwD = @(Get-PortalSiteView) | Where-Object code -eq 'EAST01'
Check 'Site view: last discovery and fields still at their discovered value' ($vwD.discovery.last.ok -and $vwD.discovery.vcenterAt -and @($vwD.discovery.fields) -contains 'defaults.vmFolder' -and @($vwD.allowedClusters).Count -eq 2 -and $vwD.portgroupFilter -eq '.*')
$eDup = try { $null = Connect-PortalVCenter -Address 'vcenter-east-01.corp.example.com' -Username 'x@vsphere.local' -Password 'y' -Actor 'tester' -ScriptPath $fakeVc; '' } catch { $_.Exception.Message }
Check 'Connect a vCenter: the same vCenter twice is refused' ($eDup -match 'already connected as site EAST01')

# Re-discover: manual edits kept and reported, untouched discovered values updated, overwrite on request.
Set-PortalSiteSettings -Code 'EAST01' -Settings @{ vmFolder = 'Ops-Built' } -Actor 'tester'
$fx.templates = @(@($fx.templates | Where-Object name -ne 'TPL-WIN2025') + [ordered]@{ name = 'TPL-WIN2025-V2'; guestId = 'windows2022srvNext_64Guest'; guestOS = 'Microsoft Windows Server 2025 (64-bit)' })
$fx.folders = @([ordered]@{ name = 'Portal-VMs'; path = 'DC-East/Portal-VMs' })
Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx
$rd = Invoke-PortalSiteDiscovery -Code 'EAST01' -Actor 'tester' -ScriptPath $fakeVc
$se = Get-PortalSite -Code 'EAST01'; $rdc = @{}; foreach ($c in $rd.changes) { $rdc[$c.field] = $c }
Check 'Re-discover: manual VM folder kept and reported with the discovered value' ($se.defaults.vmFolder -eq 'Ops-Built' -and $rdc['defaults.vmFolder'].action -eq 'kept' -and $rdc['defaults.vmFolder'].discovered -eq 'Portal-VMs')
Check 'Re-discover: a value still at its discovered value follows vCenter' ($se.catalogValues.windowsTemplate -eq 'TPL-WIN2025-V2' -and $rdc['catalogValues.windowsTemplate'].action -eq 'updated' -and $se.enabled)
$rd2 = Invoke-PortalSiteDiscovery -Code 'EAST01' -Actor 'tester' -ScriptPath $fakeVc -Overwrite @('defaults.vmFolder', 'not.a.field')
Check 'Re-discover: overwrite replaces only the listed manual value' ((Get-PortalSite -Code 'EAST01').defaults.vmFolder -eq 'Portal-VMs' -and @($rd2.changes | Where-Object action -eq 'overwritten').Count -eq 1)

# Failure: nothing is left behind, the user can retry.
$fx.ok = $false; $fx['error'] = 'Authentication failed for svc-portal@vsphere.local.'
Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx
$cf = Connect-PortalVCenter -Address 'vc-west.corp.example.com' -Username 'svc-portal@vsphere.local' -Password 'bad' -Code 'west' -Actor 'tester' -ScriptPath $fakeVc
Check 'Failed discovery: error returned, site and credential removed' (-not $cf.ok -and $cf.rolledBack -and $cf.error -match 'Authentication failed' -and -not (Get-PortalSite -Code 'WEST') -and -not (Get-PortalVaultEntry -Id 'vcenter-west'))
$re = Invoke-PortalSiteDiscovery -Code 'EAST01' -Actor 'tester' -ScriptPath $fakeVc
Check 'Failed re-discover changes nothing' (-not $re.ok -and (Get-PortalSite -Code 'EAST01').defaults.vmFolder -eq 'Portal-VMs' -and (Get-PortalSite -Code 'EAST01').enabled)
$fx.ok = $true; $fx.Remove('error'); Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx

# A never-connected site (e.g. the example sites of a fresh installation) is taken over; with a failure it is restored.
Set-PortalSiteSettings -Code 'PH1' -Settings @{ vcenter = 'vcenter-placeholder.example.com' } -New -Actor 'tester'
$fx.ok = $false; $fx['error'] = 'timeout'; Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx
$cp = Connect-PortalVCenter -Address 'vc-ph.corp.example.com' -Username 'svc@vsphere.local' -Password 'pw-1' -Code 'PH1' -Actor 'tester' -ScriptPath $fakeVc
$ph = Get-PortalSite -Code 'PH1'
Check 'Never-connected site: failed take-over restores it' (-not $cp.ok -and $cp.adopted -and $ph -and $ph.vcenter -eq 'vcenter-placeholder.example.com' -and -not (Get-PortalVaultEntry -Id 'vcenter-ph1'))
$fx.ok = $true; $fx.Remove('error'); Write-PortalJson -Path (Join-Path $invD 'fixture.discovery.json') -Value $fx
$cp = Connect-PortalVCenter -Address 'vc-ph.corp.example.com' -Username 'svc@vsphere.local' -Password 'pw-1' -Code 'ph1' -Name 'Lab' -Actor 'tester' -ScriptPath $fakeVc
$ph = Get-PortalSite -Code 'PH1'
Check 'Never-connected site taken over; the name chosen by the user is kept' ($cp.ok -and $cp.adopted -and $ph.vcenter -eq 'vc-ph.corp.example.com' -and $ph.name -eq 'Lab' -and $ph.enabled -and $ph.defaults.workloadClusters.App -eq 'CL-PROD-APP')
$eEx = try { $null = Connect-PortalVCenter -Address 'vc-other.corp.example.com' -Username 'svc@vsphere.local' -Password 'pw' -Code 'EAST01' -Actor 'tester' -ScriptPath $fakeVc; '' } catch { $_.Exception.Message }
Check 'A connected site code cannot be taken over' ($eEx -match 'already exists')

# Advanced settings: allow-list, port group filter and datastore floor.
Set-PortalSiteSettings -Code 'EAST01' -Settings @{ allowedClusters = @('CL-PROD-APP'); portgroupFilter = '^dvpg-'; minDatastoreFreePercent = '12.5' } -Actor 'tester'
$se = Get-PortalSite -Code 'EAST01'
Check 'Allowed clusters always include the workload clusters; filter and floor saved' ((@($se.defaults.allowedClusters) -join ',') -eq 'CL-PROD-APP,CL-PROD-SQL' -and $se.defaults.portgroupFilter -eq '^dvpg-' -and $se.defaults.minDatastoreFreePercent -eq 12.5)
$eRx = try { Set-PortalSiteSettings -Code 'EAST01' -Settings @{ portgroupFilter = '([' } -Actor 'tester'; '' } catch { $_.Exception.Message }
$eMf = try { Set-PortalSiteSettings -Code 'EAST01' -Settings @{ minDatastoreFreePercent = 95 } -Actor 'tester'; '' } catch { $_.Exception.Message }
Check 'Invalid port group filter / datastore floor refused' ($eRx -match 'regular expression' -and $eMf -match 'between 0 and 90')

# Aria Operations: endpoint + account only.
Write-PortalJson -Path (Join-Path $invD 'fixture.aria.json') -Value ([ordered]@{
    ok = $true; version = 'VCF Operations 9.0.1'; certificateTrusted = $true; invalidCertificateAction = 'Fail'; authSource = 'CORP-AD'; authSourceReason = 'matches the domain'
    authSources = @(@{ name = 'CORP-AD'; type = 'ACTIVE_DIRECTORY' }); virtualMachines = 640; warnings = @()
    reportDefinitions = @(@{ id = 'd-vm'; name = 'VM Troubleshooting'; subject = @('VirtualMachine') }, @{ id = 'd-ds'; name = 'Datastores'; subject = @('Datastore') })
    proposedReports = @(@{ id = 'd-vm'; name = 'VM Troubleshooting'; subject = @('VirtualMachine') }, @{ id = '../bad'; name = 'x'; subject = @() })
})
$fakeAria = Join-Path $temp 'automation/Fake-AriaDiscovery.ps1'
$secretA = 'Ar1a-Disc0very-Secret!'
$ar = Invoke-PortalSiteAriaDiscovery -Code 'EAST01' -Endpoint 'https://ops-east.corp.example.com/ui/' -Username 'svc-ops@corp.example.com' -Password $secretA -Actor 'tester' -ScriptPath $fakeAria
$sa = (Get-PortalSite -Code 'EAST01').aria
Check 'Aria discovery: endpoint normalised, account in the vault and used out-of-process' ($ar.ok -and $sa.endpoint -eq 'ops-east.corp.example.com' -and (Get-PortalVaultEntry -Id 'aria-east01').username -eq 'svc-ops@corp.example.com' -and $ar.user -eq 'svc-ops@corp.example.com')
Check 'Aria discovery: auth source, certificate validation, VM reports set and Aria enabled' ($sa.enabled -and $sa.authSource -eq 'CORP-AD' -and $sa.invalidCertificateAction -eq 'Fail' -and (@($sa.reports | ForEach-Object id) -join ',') -eq 'd-vm')
Check 'Aria discovery: the password is in none of config, discovery file, view, audit trail' (((Get-Content $cfgPath -Raw) -notmatch [regex]::Escape($secretA)) -and ((Get-Content (Join-Path $invD 'EAST01.aria.discovery.json') -Raw) -notmatch [regex]::Escape($secretA)) -and ((Get-PortalSiteView | ConvertTo-Json -Depth 20) -notmatch [regex]::Escape($secretA)) -and ((Get-Content (Get-PortalPath -Name Audit) -Raw) -notmatch [regex]::Escape($secretA)))
Set-PortalSiteSettings -Code 'EAST01' -Settings @{ aria = @{ authSource = 'OTHER-SRC' } } -Actor 'tester'
$ar2 = Invoke-PortalSiteAriaDiscovery -Code 'EAST01' -Actor 'tester' -ScriptPath $fakeAria
Check 'Aria re-discover with the stored account: manual auth source kept and reported' ($ar2.ok -and (Get-PortalSite -Code 'EAST01').aria.authSource -eq 'OTHER-SRC' -and @($ar2.changes | Where-Object { $_.field -eq 'aria.authSource' -and $_.action -eq 'kept' }).Count -eq 1)
$eAr = try { $null = Invoke-PortalSiteAriaDiscovery -Code 'EAST01' -Username 'only-user' -Actor 'tester' -ScriptPath $fakeAria; '' } catch { $_.Exception.Message }
Check 'Aria discovery: account without password refused' ($eAr -match 'both')
Check 'Aria discovery audited' ([bool](Get-Content (Get-PortalPath -Name Audit) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.action -eq 'site.aria.discover' -and $_.target -eq 'EAST01' -and $_.details.ok }))

Write-Host "`n1.5: Portal restart / stop, browser icon" -ForegroundColor Cyan
Check 'Permission portal.manage: Admin only' ((Test-PortalPermission -User $admin -Permission 'portal.manage') -and -not (Test-PortalPermission -User $requester -Permission 'portal.manage'))
$invocationId = $env:INVOCATION_ID; $env:INVOCATION_ID = $null      # set by systemd (GitHub's Linux runners are a systemd service)
$si = Get-PortalServiceInfo
$env:INVOCATION_ID = $invocationId
Check 'Service info: version, PID, mode and start command' ($si.version -match '^\d+\.\d+\.\d+$' -and $si.pid -eq $PID -and $si.mode -eq 'console' -and $si.startCommand)
$runReq = @(Get-PortalRequestList -Status 'Running', 'Dispatched')
$fakeRun = $null
if (-not $runReq.Count) {
    $rq15 = @(Get-ChildItem (Join-Path $temp 'data/requests') -Filter 'REQ-*.json' | Select-Object -First 1)
    if ($rq15.Count) { $fakeRun = [IO.Path]::GetFileNameWithoutExtension($rq15[0].Name); $orig15 = (Get-PortalRequest -Id $fakeRun).status; $null = Update-PortalRequest -Id $fakeRun -Mutate { param($r) $r.status = 'Running' } }
}
$e15 = try { $null = Request-PortalServiceAction -Action Restart -Actor 'padmin'; '' } catch { "$($_.Exception.Data['status']) $($_.Exception.Message)" }
Check 'Restart refused while jobs run (409), unless forced' ($e15 -match '^409 .*running')
$a15 = Request-PortalServiceAction -Action Restart -Actor 'padmin' -Ip '10.0.0.5' -Force
Check 'Restart recorded for this process and audited' ($a15.action -eq 'Restart' -and (Test-Path (Get-PortalServiceActionPath)) -and (((Get-Content (Get-PortalPath -Name Audit) -Tail 5) -join "`n") -match 'portal\.restart'))
Check 'Start-Portal reads the action once (then it is gone)' ((Complete-PortalServiceAction) -eq 'Restart' -and (Complete-PortalServiceAction) -eq '' -and -not (Test-Path (Get-PortalServiceActionPath)))
Write-PortalJson -Path (Get-PortalServiceActionPath) -Value @{ action = 'Stop'; pid = 1 }
Check 'An action left by another process is ignored' ((Complete-PortalServiceAction) -eq '')
if ($fakeRun) { $null = Update-PortalRequest -Id $fakeRun -Mutate { param($r) $r.status = $orig15 } }
$png = 'data:image/png;base64,' + [Convert]::ToBase64String([byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A) + [byte[]]::new(40))
Set-PortalBrandFavicon -DataUrl $png -Actor 'test'
$b15 = Get-PortalBranding
Check 'Browser icon stored and exposed (/brand/favicon)' ($b15.faviconUrl -like 'brand/favicon?v=*' -and (Get-PortalFaviconPath) -like '*favicon.png' -and -not $b15.Contains('faviconFile'))
$bad15 = try { Set-PortalBrandFavicon -DataUrl 'data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=' -Actor 'test'; $false } catch { $true }
$fake15 = try { Set-PortalBrandFavicon -DataUrl ('data:image/png;base64,' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('<script>alert(1)</script>'))) -Actor 'test'; $false } catch { $true }
Check 'Browser icon: SVG and non-PNG content refused' ($bad15 -and $fake15 -and (Get-PortalFaviconPath))
Set-PortalBrandFavicon -DataUrl '' -Actor 'test'
Check 'Browser icon removed' (-not (Get-PortalBranding).faviconUrl -and -not (Get-PortalFaviconPath))

Write-Host "`n1.5: Secret base path" -ForegroundColor Cyan
Check 'Base path: root by default' ((Get-PortalBasePath) -eq '')
$gen = New-PortalBasePath
Check 'Base path: generated secret is valid (16 characters)' ((Test-PortalBasePath $gen) -and $gen.Length -eq 17)
Check 'Base path: invalid values refused (short, nested, traversal)' (-not (Test-PortalBasePath '/abc') -and -not (Test-PortalBasePath '/abcdefgh/x') -and -not (Test-PortalBasePath '/../../etc') -and -not (Test-PortalBasePath 'abcdefgh'))
$i15 = Set-PortalServiceBasePath -Mode Custom -BasePath 'my-secret-path-01' -Actor 'padmin'
Check 'Base path: custom path saved (applied after restart)' ($i15.configuredBasePath -eq '/my-secret-path-01' -and (Get-PortalBasePath) -eq '/my-secret-path-01')
$e15 = try { $null = Set-PortalServiceBasePath -Mode Custom -BasePath '/x' -Actor 'padmin'; '' } catch { "$($_.Exception.Data['status'])" }
Check 'Base path: invalid custom path = 422' ($e15 -eq '422')
$null = Set-PortalServiceBasePath -Mode Root -Actor 'padmin'
Check 'Base path: back to root' ((Get-PortalBasePath) -eq '')

Write-Host "`nInterface" -ForegroundColor Cyan
Check 'Interface: the 3.0 one by default' ((Get-PortalDefaultInterface) -eq 'next')
$ui = Set-PortalDefaultInterface -Name 'next' -Actor 'padmin'
Check 'Interface: the new one can be the default' ($ui.defaultInterface -eq 'next' -and (Get-PortalDefaultInterface) -eq 'next')
$null = Set-PortalDefaultInterface -Name 'classic' -Actor 'padmin'
Check 'Interface: back to classic' ((Get-PortalDefaultInterface) -eq 'classic')
$bad = Read-PortalJson -Path $cfgPath; $bad.portal['defaultInterface'] = 'other'; Write-PortalJson -Path $cfgPath -Value $bad
Check 'Interface: an unknown value opens the 3.0 one' ((Get-PortalDefaultInterface) -eq 'next')
$bad.portal.Remove('defaultInterface'); Write-PortalJson -Path $cfgPath -Value $bad
Check 'Interface: a configuration without the setting opens the 3.0 one' ((Get-PortalDefaultInterface) -eq 'next')
$np = Get-Content (Join-Path $temp 'web/next/index.html') -Raw
Check 'Interface: the new page has no inline script or style and its files exist' ($np -notmatch '<script(?![^>]*\ssrc=)[^>]*>|<style|style=' -and (Test-Path (Join-Path $temp 'web/next/app/app.js')) -and (Test-Path (Join-Path $temp 'web/next/app/app.css')))

Write-Host "`n1.5.3: Role names" -ForegroundColor Cyan
Set-PortalLocalUserEntry -Username 'caseadmin' -Roles 'admin' -Password 'Case-Admin-Pass-2026!' -Enabled $true -Actor 'test'
$ca = Get-PortalUserContext -AuthUser @{ Username = 'caseadmin'; Domain = 'LOCAL'; PortalRoles = @('admin'); PortalTeams = @() }
Check 'Role typed in lower case is stored and used as Admin (every role, every permission)' ((@(Get-PortalLocalUserList | Where-Object username -eq 'caseadmin').roles -ccontains 'Admin') -and ($ca.roles -ccontains 'Admin') -and ($ca.roles -ccontains 'Approver') -and (Test-PortalPermission -User $ca -Permission 'portal.manage'))

Write-Host "`n1.6: Run a request again" -ForegroundColor Cyan
$echo16 = Get-PortalCatalogItem -Id 'test-echo'
$admin16 = Get-PortalUserContext -AuthUser @{ Username = 'padmin16'; Name = 'Admin 16'; Domain = 'CORP'; Groups = @('CORP\PortalAdmins') }
$src16 = New-PortalRequest -Item $echo16 -Values (Test-PortalRequestInput -Item $echo16 -Submitted @{ Site = 'DC1'; Message = 'run again'; Count = '2' }).values -User $admin16
$st16 = Get-PortalResubmitState -Request (Get-PortalRequest -Id $src16.id) -User $admin16
Check 'Run again: refused while the request is not finished' (-not $st16.allowed -and $st16.reason -match 'not finished')
$null = Update-PortalRequest -Id $src16.id -Mutate { param($r) $r.status = 'Failed'; $r['error'] = 'boom' }
$src16 = Get-PortalRequest -Id $src16.id
Check 'Run again: allowed for the requester / an Admin once finished' ((Get-PortalResubmitState -Request $src16 -User $admin16).allowed)
$other16 = Get-PortalUserContext -AuthUser @{ Username = 'someone16'; Name = 'Someone'; Domain = 'CORP'; Groups = @('PortalUsers', 'SSP-Team-Infrastructure') }
Check 'Run again: refused for another requester' (-not (Get-PortalResubmitState -Request $src16 -User $other16).allowed)
$chk16 = Test-PortalRequestInput -Item $echo16 -Submitted $src16.inputs
$new16 = New-PortalRequest -Item $echo16 -Values $chk16.values -User $admin16
Set-PortalRequestResubmitLink -Source $src16 -New $new16 -User $admin16 -Edited $false
$n16 = Get-PortalRequest -Id $new16.id; $s16 = Get-PortalRequest -Id $src16.id
Check 'Run again: new request with the same values, linked both ways, source untouched' ($n16.id -ne $s16.id -and $n16.inputs.Message -eq 'run again' -and $n16.resubmittedFrom.id -eq $s16.id -and @($s16.resubmittedAs)[0].id -eq $n16.id -and $s16.status -eq 'Failed')
Check 'Run again: goes through approval again and is audited' ($n16.status -eq 'PendingApproval' -and (((Get-Content (Get-PortalPath -Name Audit) -Tail 10) -join "`n") -match 'request\.resubmit'))
$fakeMig = @{ id = 'REQ-X'; itemId = 'migration-restore'; status = 'Failed'; requester = @{ username = $admin16.username }; migration = @{ waveId = 'WAVE-20261106-ABCD'; step = 'restore' } }
$sm16 = Get-PortalResubmitState -Request $fakeMig -User $admin16
Check 'Run again: a migration step points to its wave instead' (-not $sm16.allowed -and $sm16.waveUrl -eq '#/migration/WAVE-20261106-ABCD/step/restore')

Write-Host "`n1.6.1: Handler parameters" -ForegroundColor Cyan
# PowerShell variable names ignore case: '$mode = ...' in a handler writes the parameter '$Mode' and its
# [Validate*] / type attribute rejects the value (New-MigrationBackupJob: "ForwardForever is not a valid value for Mode").
$clash161 = foreach ($f in @(Get-ChildItem (Join-Path $src 'automation/handlers'), (Join-Path $src 'automation') -Filter *.ps1 -File)) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
    if (-not $ast.ParamBlock) { continue }
    $pars = @($ast.ParamBlock.Parameters | Where-Object { @($_.Attributes | Where-Object { $_.TypeName.Name -match '^Validate' }).Count } | ForEach-Object { $_.Name.VariablePath.UserPath })
    foreach ($a in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
        $n = $a.Left.VariablePath.UserPath
        foreach ($pp in $pars) { if ($n -ieq $pp -and $n -cne $pp) { "$($f.Name):$($a.Extent.StartLineNumber) `$$n overwrites the parameter `$$pp" } }
    }
}
Check "No handler overwrites a validated parameter through a variable of another case $(if ($clash161) { "($($clash161 -join '; '))" })" (-not @($clash161).Count)

$bj161 = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $src 'automation/handlers/New-MigrationBackupJob.ps1'), [ref]$null, [ref]$null)
$fn161 = $bj161.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-AdvancedArgs' }, $true)
$adv161 = & {
    function Set-VBRJobAdvancedBackupOptions { param($Job, [string] $Algorithm, [bool] $TransformFullToSyntethic, [bool] $TransformIncrementsToSyntethic, [System.DayOfWeek[]] $TransformToSyntethicDays, [bool] $EnableFullBackup) }
    $warn = [System.Collections.Generic.List[string]]::new()
    . ([scriptblock]::Create($fn161.Extent.Text))
    [pscustomobject]@{ Fs = Get-AdvancedArgs 'ForwardSyntheticFull' 'Saturday'; Ff = Get-AdvancedArgs 'ForwardForever' 'Saturday'; Ri = Get-AdvancedArgs 'ReverseIncremental' 'Saturday'; Warn = @($warn) }
}
Check 'Backup mode: Veeam parameter names taken from the cmdlet ("Syntethic" spelling)' ($adv161.Fs.Algorithm -eq 'Incremental' -and $adv161.Fs.TransformFullToSyntethic -eq $true -and @($adv161.Fs.TransformToSyntethicDays) -contains 'Saturday' -and -not $adv161.Fs.ContainsKey('TransformFullToSynthetic') -and -not $adv161.Warn.Count)
Check 'Backup mode: forever forward incremental / reverse incremental' ($adv161.Ff.TransformFullToSyntethic -eq $false -and $adv161.Ff.EnableFullBackup -eq $false -and $adv161.Ri.Algorithm -eq 'ReverseIncremental' -and $adv161.Ri.Count -eq 1)

Write-Host "`n1.6.4: Migration step verdict" -ForegroundColor Cyan
$vItem = Get-PortalCatalogItem -Id 'test-verdict'
$vRun = {
    param($verdict, [switch] $NotAStep)
    $r = New-PortalRequest -Item $vItem -Values (Test-PortalRequestInput -Item $vItem -Submitted @{ Message = $verdict }).values -User $requester
    if (-not $NotAStep) { $null = Update-PortalRequest -Id $r.id -Mutate { param($q) $q['migration'] = [ordered]@{ waveId = 'WAVE-20261111-TEST'; step = 'local-admin'; mode = 'Run' } } }
    Invoke-PortalJobDispatcher
    $dl = (Get-Date).AddSeconds(60)
    do { Start-Sleep -Seconds 1; $x = Get-PortalRequest -Id $r.id } while ($x.status -notin 'Succeeded', 'Failed' -and (Get-Date) -lt $dl)
    $x
}
$vf = & $vRun 'fail'
Check "Step with verdict FAIL ends Failed, not 'completed successfully' (status=$($vf.status))" ($vf.status -eq 'Failed' -and $vf.error -match 'Step verdict FAIL' -and $vf.error -match 'APP01 \[FAIL\]' -and $vf.error -notmatch 'APP02' -and $vf.result.Verdict -eq 'FAIL' -and (Get-PortalRequestLog -Id $vf.id) -notmatch 'completed successfully')
$vw = & $vRun 'warn'
Check "Step with verdict WARN ends Succeeded with a warning line (status=$($vw.status))" ($vw.status -eq 'Succeeded' -and (Get-PortalRequestLog -Id $vw.id) -match 'Finished with warnings')
$vn = & $vRun 'fail' -NotAStep
Check "A report item (not a wave step) with findings FAIL still ends Succeeded (status=$($vn.status))" ($vn.status -eq 'Succeeded')

Write-Host "`n1.6.6: Stored timestamps stay UTC" -ForegroundColor Cyan
$tzPath = Join-Path $temp 'data/tz-check.json'
$stamp = '2026-11-16T19:29:42.1234567Z'
Write-PortalJson -Path $tzPath -Value ([ordered]@{ shutdownUtc = $stamp; plain = '2026-11-16 19:29:42'; none = '' })
$tzBack = Read-PortalJson -Path $tzPath
$utcBack = ConvertTo-PortalUtc $tzBack.shutdownUtc
Check "A timestamp read back from a JSON file keeps its UTC value (server offset $([TimeZoneInfo]::Local.BaseUtcOffset))" ($utcBack.Kind -eq 'Utc' -and $utcBack.ToString('yyyy-MM-ddTHH:mm:ss') -eq '2026-11-16T19:29:42')
Check 'Strings with Z, without zone, and [datetime] values all convert to the same UTC instant' ((ConvertTo-PortalUtc $stamp).ToString('HH:mm:ss') -eq '19:29:42' -and (ConvertTo-PortalUtc $tzBack.plain).ToString('HH:mm:ss') -eq '19:29:42' -and (ConvertTo-PortalUtc ([datetime]::Parse($stamp))).ToString('HH:mm:ss') -eq '19:29:42' -and $null -eq (ConvertTo-PortalUtc $tzBack.none))
$tzBad = [datetime]::Parse([string]$tzBack.shutdownUtc).ToUniversalTime()
Check 'Documented failure mode reproduced: [string] + Parse shifts by the local offset (when the server is not on UTC)' ([TimeZoneInfo]::Local.BaseUtcOffset -eq [TimeSpan]::Zero -or $tzBad -ne $utcBack)

Write-Host ("`nResult: {0} passed, {1} failed  (temp root: {2})" -f $pass, $fail, $temp) -ForegroundColor ($fail ? 'Red' : 'Green')
exit $fail
