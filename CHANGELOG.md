# Changelog

All notable changes to the Self-Service Portal are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Planned work is tracked in [docs/roadmap.md](docs/roadmap.md).

## [Unreleased]

## [2.0.0] - 2026-12-29

### Added
- **Root cause analysis (RCA)**, a new section of the portal. Cases with evidence from vCenter, ESXi, Windows, Failover Cluster, SQL Server, Ubuntu / AlmaLinux and Veeam in one UTC timeline; 29 rules that separate causes from consequences, each with its evidence, and links to the official documentation; the exact read-only command for the evidence that is missing; report in Word and HTML. See [docs/rca.md](docs/rca.md).
- **AI for RCA, optional and disabled by default** (Admin > RCA). Eight engines, each with its own address, model and credential in the vault: Claude Platform, Claude in Amazon Bedrock and Microsoft Foundry, OpenAI, Azure OpenAI, Google Gemini, Ollama, and any OpenAI-compatible server. Connection test, and the engine in use is shown in the RCA section, in each answer and in the report. Names and addresses are replaced before sending, the user approves the exact text, and events or links that do not exist are removed from the answer.
- Documentation: how to use a migration wave as a planned [disaster recovery drill](docs/migration.md#8-disaster-recovery-drills), and its limits.
- Item *Guest events for RCA* (`rca-guest-events`): Windows or Linux events of a VM around an incident, through VMware Tools.

### Fixed
- **Windows: saving could fail with "Access to the path is denied"** when another process was reading the same file at that moment. Reads no longer block the replacement, and a write waits for the file.
- **LDAP: accounts without mail or display name could not sign in** ("Index was outside the bounds of the array").
- **Changing the secret path in Admin > Portal broke the pages until the restart**: they now keep using the path that the running server answers on.
- A section opened while another one was still loading could be painted over by the first one.
- Dark theme: light boxes in the catalog editor. The top bar fits with every section visible.

## [1.6.7] - 2026-12-29

First public release since 1.2.0: it includes everything listed under 1.3.0 to 1.6.6 below, which were not published separately.

### Fixed
- **Windows: the portal closed right after starting under a service account that is not an administrator** ("Must be running with administrator privileges to listen on non-localhost addresses"). This is a check made by Pode, not a Windows requirement: the endpoints are now created with `-Force`, so a gMSA or domain user without administrator rights works as documented.
- `Install-Portal.ps1` stops with a clear message when it runs in the MSIX (Microsoft Store / winget) edition of PowerShell, which is installed per user and cannot be started by Task Scheduler or by a service account.

### Changed
- Windows guide: install PowerShell from the MSI (7.6 LTS); PowerShell 7.7 and later ship only as MSIX. The Pode installation names the PowerShell Gallery explicitly, because PowerShell 7.7 looks in the Microsoft Artifact Registry first.
- The Linux, OVA and demo scripts have their executable permission in the repository again.

## [1.6.6] - 2026-11-16

### Fixed
- **Migration: the restore refused a good restore point ("the newest restore point ... is older than the final-sync shutdown") on portal servers that are not on UTC.** Timestamps stored by the portal (UTC, ISO 8601) come back from the JSON files as dates; they were turned into text without their zone and read again as local time, which moved them by the server's UTC offset (+6 h in US Central time). The shutdown time looked 6 hours later than it was, so every restore point taken after it was rejected. Every stored timestamp is now read with `ConvertTo-PortalUtc`: restore reference time, readiness age and order, validation start time, storage scan lock / cooldown / scan time, inventory lookup cache age. Veeam's `CreationTimeUtc` is never shifted either.

### Added
- The smoke and handler tests pass with the server in UTC, US Central and Japan time zones.

## [1.6.5] - 2026-11-16

### Fixed
- **Migration: a wave could get stuck after a failed final sync.** Once the cut-over has started, the preparation steps (readiness included) are closed, but running the final sync again still required a readiness check younger than `readinessMaxAgeHours`: after a day the wave could go neither forward nor back to the readiness step. The readiness age and order rules now apply only to the first final sync; once the cut-over has started the final sync can always be run again to finish it (the VMs may already be off).

## [1.6.4] - 2026-11-11

### Fixed
- **A migration step that failed for its VMs ended "Job completed successfully"** (for example the break-glass account step when no guest account could log in): a wave step whose verdict is FAIL now ends **Failed**, with the summary and the failed VMs as the error; a WARN verdict ends Succeeded with a warning line. Report items (health, hardening, ...) are not affected.
- When a large guest script cannot be copied because the guest account is refused, the message now says so (account missing on that VM, password, not a local administrator) instead of pointing to HTTPS 443.

## [1.6.3] - 2026-11-07

### Fixed
- **Migration: final sync / restore aborted when the link to Veeam dropped** ("Error starting gRPC call ... The HTTP/2 server didn't respond to a ping request within the configured KeepAlivePingDelay"): the Veeam PowerShell module (VBR 12) talks to the server over gRPC, and a long wait can lose the link while the job keeps running in Veeam. Following the job / restore sessions and reading the restore points now reconnect and go on (up to 5 reconnects, 30 s apart); an error of the operation itself still stops at once. When the link stays down, the final sync says the VMs stay off, the job keeps running, and that running the step again waits for it and finishes the check.

## [1.6.2] - 2026-11-07

### Fixed
- **Guest scripts failed with "Could not locate Powershell script interpreter"** (migration local admin, pre-flight inventory and every step with a large Windows script; PowerCLI 13.3): PowerCLI passes a PowerShell script on the guest command line, and the migration scripts exceed the Windows limit. A PowerShell script larger than 2000 characters is now copied to the guest (`C:\Windows\Temp\ssp-<guid>.ps1`, VMware Tools file transfer over HTTPS 443 to the ESXi host) and a short bootstrap reads it, deletes it and runs it. When the run fails, the copied file is removed.

### Changed
- The installable archives extract to a folder **without the version** (for example `self-service-portal/`); the version stays in the archive file name and in the software (footer, Admin > Portal, CHANGELOG).

### Added
- `tools/Update-PortalFiles.ps1`: updates a portal started by hand, in place, from a release archive (keeps configuration, data, logs, the vault and edited catalog items; runs the post-install fixes); `-ImportFrom` moves the configuration and data of an older portal folder.
- `tools/Test-PortalGuestOps.ps1`: diagnoses guest operations exactly as a job runs them (portal vCenter account and its Guest operations privileges, guest credential from the vault, small and large scripts through the portal wrapper).

## [1.6.1] - 2026-11-07

### Fixed
- **Migration: Veeam backup job** failed at once with "The variable cannot be validated because the value ForwardForever is not a valid value for the Mode variable": the backup mode was kept in a variable that PowerShell treats as the step parameter `Mode` (Create / Existing).
- **Migration: Veeam backup job** - the backup mode now uses the parameter names of the installed `Set-VBRJobAdvancedBackupOptions` (Veeam spells them `...Syntethic...`); before, forward incremental with synthetic fulls was reported as *NOT applied*. The retry on an immutable repository passed its options as a positional value instead of named parameters.

### Added
- Smoke test: no handler may overwrite one of its validated parameters through a variable with another case.

## [1.6.0] - 2026-11-06

### Added
- **Run a request again.** On a finished request (Succeeded, Failed, Rejected, Cancelled) the requester or an Admin has:
  - **Run again**: a new request with the same values (`POST /api/requests/:id/resubmit`), validated again against the current item and inventory, with approval and re-authentication as for any request;
  - **Edit and run again**: the form opens with the values of the request (`#/item/<id>/from/<request>`); change what is needed and submit.
  Both requests show the link (*Launched again from / as*), the audit records `request.resubmit`. A migration step offers *Open the step in the wave* instead (the wave keeps the order of the steps).
- Forms opened with preset values (run again, migration steps) also select the preset value in lists loaded from the inventory.

## [1.5.5] - 2026-11-06

### Fixed
- Windows / AlmaLinux VM: a VM folder that is the datacenter root (one segment, e.g. `DC1-Datacenter`) failed with *Get-Datacenter: Datacenter with name 'D' was not found*. The folder path is resolved by exact names, and a missing datacenter / folder gives a clear message.

## [1.5.4] - 2026-11-06

### Added
- Windows installer: post-install fixes shipped with a release or an edition (`packaging/windows/post-install/*.ps1`, run in name order with `-PortalRoot`) repair files an upgrade keeps, such as edited catalog items.

## [1.5.3] - 2026-11-06

### Fixed
- A role typed in lower case (`Set-PortalLocalUser.ps1 -Roles admin`) was kept as `admin`: the account had every permission on the server but Admin > Local users showed it unchecked and parts of the UI did not see it as Admin. Roles are now stored and used with their canonical names (existing accounts are corrected when they sign in or are listed).

### Added
- The footer shows the running version (`v1.5.3`), so an outdated portal is easy to spot.

## [1.5.2] - 2026-11-06

### Fixed
- A request form was re-drawn every 15 seconds (typed values lost, lists back to *Loading...*) after visiting a page that refreshes itself (My requests, a running request, a migration wave): the refresh timer of that page was not stopped on navigation.
- Dependent lists (datastore, VM folder...) show *Select ... first* instead of staying on *Loading...* until their parent is chosen.
- The pages load the web files with a version stamp (`assets/app.js?v=...`, `Cache-Control: no-cache` on the pages): after an update the browser never keeps an old script (for example an Admin without the *Portal* tab).

## [1.5.1] - 2026-11-06

### Fixed
- Windows installer: the service account is checked before anything is changed (clear message instead of *icacls failed* / *No mapping between account names and security IDs*); `.\user` is accepted for a local account.

## [1.5.0] - 2026-11-06

### Added
- **Restart / stop the portal from the web** (Admin > Portal, new permission `portal.manage` = Admin, re-authentication): no need to stop the script on the server. Restart reloads configuration, modules, catalog and web files. systemd: the service restarts (exit code 75); Windows scheduled task (`Start-Portal.ps1 -Supervisor ScheduledTask`, set by the installer): the task is started again; console: the portal restarts in the same console. Refused while jobs run unless confirmed (on Windows they keep running; under systemd they end with the service). The page waits for the portal and opens the sign-in page. Audited (`portal.restart`, `portal.stop`).
- **Secret URL path** (`portal.basePath`): the portal answers only on `https://<server>:<port>/<secret>/`; every other URL (including `/`) answers 404. New installations get a random 16-character path (Windows `-NoSecretPath`, Linux `--no-secret-path` to keep the root); `tools/Set-PortalEndpoint.ps1 -NewSecretPath | -BasePath`; Admin > Portal > *Portal address* generates, sets or removes it (applied at the next restart). Pages are served with `<base href>` and `Referrer-Policy: no-referrer`; the UI uses relative URLs only.
- **Browser icon (favicon)** in Admin > Customization: PNG or ICO, max 128 KB, content checked (SVG refused), served at `brand/favicon`.

### Fixed
- Aria Operations report definitions with a single subject broke Admin > vCenter connections (*d.subject.join is not a function*).

## [1.4.3] - 2026-11-06

### Fixed
- Veeam discovery: a vCenter added to Veeam by its IP address is matched to its portal site (the site FQDN is resolved), so the site is no longer reported as not managed; the table shows *added to Veeam by IP*.

## [1.4.2] - 2026-11-06

### Fixed
- Veeam discovery failed with *The property 'Count' cannot be found* when the VBR server has no job, or a single job / managed server / scale-out extent (PowerShell returns a single object, not a list).

## [1.4.1] - 2026-11-06

### Fixed
- Veeam connection: *Trust the VBR server certificate* (Admin > Migration > Advanced, `operations.migration.veeam.acceptTlsCertificate`) uses `Connect-VBRServer -ForceAcceptTlsCertificate` for the self-signed certificate Veeam installs. Connection errors now show the inner exception (for example *UntrustedRoot*) and what to check.

## [1.4.0] - 2026-11-06

### Added
- **Connections by discovery.** vCenter, Aria Operations and Veeam Backup & Replication ask only for the address and an account; the portal discovers the rest and fills the settings.
  - **vCenter** (Admin > vCenter connections > *Connect a vCenter*, `automation/Invoke-VCenterDiscovery.ps1`): version, datacenters, clusters, ESXi hosts, datastores and datastore clusters, port groups, VM folders, templates, customization specs, DNS / NTP of the hosts. Fills the site (code, name, clusters, workload clusters, VM folder, DNS domain and servers, template and spec values) and starts the inventory refresh. *Re-discover* never overwrites a value changed by hand: it reports it.
  - **Aria Operations** (per site, `automation/Invoke-AriaDiscovery.ps1`): version, authentication source chosen from the account, certificate check (TLS policy), report definitions offered; enabled when the test passes.
  - **Veeam** (Admin > Migration > *Connect Veeam Backup & Replication*, `automation/Invoke-VeeamDiscovery.ps1`, Windows portal): version, license, repositories with free space, proxies, managed vCenters / ESXi hosts, jobs. Fills the job repository and proxy and suggests the source / target sites. The account is stored in the vault.
  - API: `POST /api/admin/sites/discover`, `POST /api/admin/sites/:code/discover`, `POST /api/admin/sites/:code/aria/discover`, `GET /api/admin/migration/veeam`, `POST /api/admin/migration/veeam/connect`, `POST /api/admin/migration/veeam/discover`.
- **Dark mode**: light / dark switch in the top bar and on the sign-in page, remembered per browser, follows the operating system by default (`web/assets/theme.js`).
- **Footer** with the branding footer text and the credit *Designed by @pablitocli · Community Version*.
- **Windows installer** `packaging/windows/Install-Portal.ps1` (copy / upgrade, modules, session secret, folder permissions for the service account, endpoint, initial admin password, scheduled task, firewall) and `Uninstall-Portal.ps1`.
- `tools/build_packages.py`: Windows (.zip) and Linux (.tar.gz) packages of a release, with an optional edition overlay (branding, logo, environment values).

### Changed
- The Linux installer copies an edition logo (`data/brand/logo.*`) when the instance has none.
- Migration settings: list settings stay lists when they hold one value (one DNS server / one site broke Admin > Migration).

## [1.3.0] - 2026-11-05

### Added
- **Migration waves** (new top-bar section *Migration*, `modules/Portal.Migration.psm1`): a wave is a VM list and a target site; its steps run in order and each one opens only when the previous ones passed. Steps: pre-flight inventory, Veeam backup job, break-glass local admin, network mode (optional), cut-over readiness, final sync, restore, re-IP (optional), post-migration validation, move to VM folder (optional), remove the break-glass account; recovery: fix port groups, roll back. Every step is a catalog item (`migration-*`, hidden from the marketplace) run as a normal request with *Validate only* (dry run) or *Run*; approvals and re-authentication on the cut-over steps. The wave keeps what each step found (VM identity by id, network, job, restore) for the next steps. See `docs/migration.md`.
- **Break-glass account sweep** (`migration-local-admin-sweep`): scan a site or cluster for the account; remove only accounts the portal created, never on workgroup VMs or domain controllers.
- Guest script templates (`automation/lib/migration`) run through VMware Tools only; library `automation/lib/Portal.MigrationOps.psm1` (vCenter, Veeam, guest scripts, IPv4/DNS, verdicts).
- Admin > Migration (`connections.manage`): source / target sites, vault entry ids, Veeam server and job profile, Windows / Linux options. API: `/api/migration`, `/api/migration/waves[/:id[/steps/:step[/run|/skip]|/close]]`, `/api/admin/migration`.
- Catalog: top-level `migration { step }` and input `hidden`. The request form renderer is shared by the marketplace and the wave pages.
- Tests: wave gating in the smoke test; handler tests for the guest / vCenter steps (the read-only Linux templates also run in bash on Linux).

### Changed
- `GET /api/me` returns `features.migration`. `POST /api/requests` refuses wave steps (409): they run from the wave page.
- Configuration: `operations.migration` (added by upgrades with neutral defaults).

## [1.2.0] - 2026-10-23

### Added
- **Online demo**: a static build of the real web UI with sample data and simulated jobs (`tools/build_demo.py`, sources in `demo/src`, `netlify.toml` for one-click deploys). Nothing executes; see `docs/demo.md`.
- **Aria Operations integration** (optional, per site): Admin > vCenter connections > Aria Operations stores the endpoint, auth source, account (vault entry `aria-<site>`) and certificate policy; *Test Aria and sync reports* reads the report definitions, and the Admin ticks those offered in forms. Jobs get a token per run (`execution.aria`, `Context.Aria`), released at the end and masked in logs. Library `automation/lib/Portal.AriaOps.psm1`.
- **VM troubleshooting** (`vm-troubleshoot`): one VM, last hour / day / week or around an incident; vSphere counters of the VM and host (CPU ready, co-stop, balloon, swap, disk latency, drops), snapshots, Tools, events; optional read-only guest diagnostics (uptime, pending reboot, memory, disks, stopped services, error events); Aria Operations health, alerts and MAX-rollup peaks. Verdict, findings ranked by severity and number of sources, HTML report with charts, evidence pack (zip), optional Aria report (PDF).
- **Incident evidence export (RCA)** (`vm-incident-evidence`), **Aria Operations report** (`aria-report`).
- **Reports**: DRS rule compliance (`report-drs-compliance`, data file *Expected DRS rules*), before / after change metrics (`report-change-impact`), orphaned VMDK assessment across all sites (`report-orphaned-vmdk`).
- **Day 2**: local admins & RDP users (`guest-local-groups`), initialize data disks with letters and CD-ROM move (`guest-data-disks`, dry run by default), move VMs to folder (`vm-move-folder`), move computer to OU over LDAP (`ad-move-computer`, no RSAT).
- **Windows VM build (batch, bootstrap)** (`vm-windows-batch`): VM list as CSV with per-row validation (*Validate only*), clone with hardware, portgroup and extra disks, then a portal-driven bootstrap through VMware Tools (static IP, rename, Windows Update rounds, activation, firewall / RDP, recovery partition and C: extension, data disks, CD-ROM letter, domain join, local groups), read-only validation and a closure report with ticket text. Profile *Citrix*. Coexists with `vm-windows-2025`.
- **Admin items**: promote domain controller with mandatory snapshot, prerequisite test and verification (`dc-promote`), copy customization spec between sites with passwords from the vault (`spec-copy`).
- Lookup sources `ariaReports`, `adDirectories`, `adOus`. Report chart sections (`New-PortalReportChart`, inline SVG). Requests can attach `.pdf`, `.zip` and `.json` files.
- Configuration: `sites[].aria`, `operations.troubleshooting` (time zone and thresholds), `operations.orphanedDisks`, `operations.batchBuild`; data file `drs-rules.json`. Upgrades add them (Aria disabled).

### Changed
- `vm-power` 1.1.0: several VMs per request (*Additional VMs*) and an opt-in hard reset when VMware Tools is not running.
- Upgrades add any missing `operations.*` section, not only a missing `operations`.

### Security
- No secret is written inside a guest by the new items: domain, DSRM and local account passwords travel only in the sensitive script of the step that needs them (VMware Tools), never on a command line or in a file; the batch build cleans its update runner at the end.
- Account names and OU distinguished names are validated before they reach a guest script or an LDAP filter; LDAP filter values are escaped.

### Documentation
- requirements.md: vCenter privileges of the 1.2 items, Aria Operations account (8.5), ESXi 443 for guest operations, new pre-use configuration rows 15-19. configuration.md, catalog-authoring.md and the item contract updated.

## [1.1.3] - 2026-10-06

### Changed
- **License:** Apache License 2.0 with the "Commons Clause" License Condition v1.0. Free to use, modify and share (including inside organizations); selling the software, or hosting, support or consulting services whose value derives substantially from it, is not permitted. See LICENSE and NOTICE.

## [1.1.2] - 2026-10-06

### Fixed
- Several instances on one server (for example a new release validated next to production on another port):
  - cross-process locks are scoped to the installation folder, so instances no longer wait on each other's locks;
  - the session cookie is named per port (`ssp_sid_<port>`, or `portal.sessionCookieName`), so signing in to one instance no longer signs you out of the other (browsers share cookies across ports);
  - `tools/Set-PortalEndpoint.ps1` always edits its own installation, even when a portal-root environment variable points elsewhere.
- Users are asked to sign in again once after the upgrade (new cookie name).

### Documentation
- [operations.md 2.1](docs/operations.md#21-validating-a-new-release-side-by-side): running a new release side by side on another port.

## [1.1.1] - 2026-10-06

### Changed
- **No deployment-specific data in the shipped catalog.** Items reference team **roles** (`@datacenter`, `@cloud`) instead of team ids, have no `sites` list, and read per-site names (templates, customization specs, SQL media) as `@site:<key>` from the new configuration segment `sites[].catalogValues`, declared in `catalog.siteValues`.
- New configuration section `catalog` (`teamRoles`, `siteValues`). Team roles are mapped in Admin > Customization > Teams; catalog values are edited per site in Admin > vCenter connections. Upgrades map the roles to the existing teams and add the values with `TBD-` placeholders.
- Default team ids are now `Infrastructure` and `Cloud` (groups `SSP-Team-Infrastructure`, `SSP-Team-Cloud`).
- The job runner refuses to start a job while a fixed parameter is empty or still `TBD-`, naming the missing value.
- Catalog validation rejects unmapped team roles and undeclared `@site:` keys.

### Documentation
- [docs/requirements.md section 10](docs/requirements.md#10-deployment-specific-configuration-before-first-use): every configuration segment to complete before first use. [configuration.md 3.16](docs/configuration.md#316-catalog) documents the `catalog` section.

## [1.1.0] - 2026-10-05

### Added
- **21 operational catalog items (25 item files)**, each with a handler and offline tests: distributed port group, DRS rules, vMotion, host maintenance mode, decommission with quarantine and purge, snapshot clean-up, isolated test clone, right-sizing report, SQL Server 2022 unattended install, Windows roles (including MSDTC), agent baseline, AlmaLinux baseline, vSphere health, version compliance, hardening compliance, certificate expiry, capacity forecast, vendor-agnostic backup policy (vSphere tag), cloud cost reports and power actions (AWS / Azure), three-tier blueprint, and new datastore (VMFS / NFS, optional datastore cluster). See [docs/roadmap.md](docs/roadmap.md#40-delivered-in-110).
- **Storage rescan controls**: the LUN list of *New datastore* comes from an explicit **Rescan storage** action that requires a recent authentication (5 minutes), runs once per cluster at a time, has a 10-minute cool-down (`operations.storage.rescanCooldownMinutes`) and is audited with user, time and IP. Requests of re-authenticated items keep the evidence (`authorization`).
- **Reports**: handlers write HTML + CSV reports (`automation/lib/Portal.Report.psm1`); the request page lists them and the portal serves them with a script-free CSP.
- **Admin > Data files**: software repository (Approved / Pending / Retired packages; the backup agent stays Pending), version baseline, hardening baseline and backup policies, validated on save with a backup copy.
- New lookup sources: `hosts`, `vdSwitches`, `storageDevices`, `softwareSets`, `backupPolicies`; `vms` filters by power state and cluster.
- Inventory collects hosts (version, build, maintenance), distributed switches, VM sizing, and a daily capacity sample (`data/inventory/history/<SITE>.jsonl`) for the forecast.
- `operations` configuration section; job context gains `ReportDir`, `Approval`, `Authorization`, `Operations`, `Teams`, `ItemId`.
- Guest operations library (`automation/lib/Portal.Guest.psm1`) and backup connector templates (`catalog/_connectors/backup/`, not active).
- `tests/Invoke-HandlerTests.ps1` (offline handler tests with PowerCLI / cloud stubs) and the item contract `docs/dev/ITEM-CONTRACT.md`.

### Changed
- Single-option lookups are pre-selected only for required inputs.
- `.gitignore` ignores every live `config/*.json` (only `*.default.json` is tracked).

## [1.0.2] - 2026-10-05

### Security
- Sign-in page: the sign-in logic moved from an inline script to `web/assets/login.js`. With Pode's security headers (Content-Security-Policy) the inline script was blocked, and the browser fell back to submitting the form with GET, placing the username and password in the URL (and in the request log). The form now also declares `method="post"`, so credentials can never end up in a URL even if scripts are blocked.
- Smoke tests reject inline `<script>` blocks and non-POST forms in `web/*.html`.

## [1.0.1] - 2026-10-05

### Fixed
- First start failed with "The property 'Count' cannot be found on this object" in `Get-PortalVaultStatus` when the credential vault was still empty.
- The DPAPI vault key provider (Windows) now creates `data/vault` itself before writing the protected key.

## [1.0.0] - 2026-10-05

First public release.

### Added

#### Platform
- Web portal and REST API on PowerShell 7 and Pode, with no database and no build step. State is kept in JSON files under `data/` with cross-process locking.
- Runs on Windows and Linux. HTTPS with a Windows certificate-store thumbprint, or a PEM/PFX file. `-Http` switch for lab use only.
- Automatic configuration migrations at start-up. Upgrades keep configuration, users, branding, secrets, requests and logs.

#### Service catalog (marketplace)
- JSON-driven catalog (`catalog/items/*.json`) with a published JSON schema and an item template. Each item is rendered as a marketplace card and a request form, grouped by category, with search.
- Input types `text`, `textarea`, `number`, `select`, `boolean`, `ipv4` and `credential`. Attributes for defaults, help, transforms, regex/length/range validation, form sections and conditional visibility (`visibleWhen`).
- Dynamic lookups from a cached vCenter inventory (`clusters`, `datastores`, `datastoreClusters`, `portgroups`, `templates`, `folders`, `vms`), from sites, and from the cloud landing-zone settings (`awsSubnets`, `awsInstanceTypes`, `azureSubnets`, `azureVmSizes`), with `dependsOn`, regex filters and free-space thresholds.
- Server-side re-validation of every submitted value, including every select value against its allowed options.
- Catalog validator shared by the loader, the editor and `tools/Test-CatalogItem.ps1`. Invalid items are skipped and reported to administrators with the reasons.
- Hot reload: items and handler scripts are picked up without a restart.
- Per-site fixed parameters (`{ "DC1": ..., "*": ... }`), and vault credential bindings per handler parameter (`execution.credentials`).
- Admin catalog editor: create, edit, validate and archive items, inspect handler parameters, generate a handler skeleton, and edit the raw JSON. Previous versions are archived in `catalog/_archive/`.

#### Requests, approvals and execution
- Request lifecycle `PendingApproval` → `Queued` → `Dispatched` → `Running` → `Succeeded` / `Failed`, plus `Rejected` and `Cancelled`, with full history.
- Optional approval per item, with configurable approver roles. Self-approval is blocked by default, and rejection requires a comment.
- Out-of-process job runner (one `pwsh` process per request) with a concurrency limit, per-item timeouts, crash detection, a live job log, structured results and rollback on failure (`jobs.rollbackOnFailure`).
- Handlers are confined to `automation/handlers` and the folders listed in `automation.allowedHandlerRoots`.
- The execution contract is snapshotted with each request at submission time.

#### Teams
- Teams (for example Infrastructure and Cloud) scope catalog items, request lists and approvals. Membership comes from directory groups or from the local-user settings.

#### VM notes
- Configurable VM notes fields for new builds (text, textarea, select, required, help, pattern). They are written to the vSphere VM notes, and as `Note-<Label>` tags on AWS and Azure.

#### Branding and customization
- Admin > Customization: product name, organization, logo (PNG/JPEG/WebP, max 512 KB), colors, login message, footer and support contact; teams; directory role mapping; VM notes; policies. All are applied live.

#### Connections
- vCenter connections per site: endpoint, service account, application/database workload clusters, allowed clusters, port-group filter, folder, DNS settings, certificate policy and connection test. Scheduled and on-demand inventory refresh.
- AWS (access key or assumed role) and Azure (service principal or managed identity) connections, with landing-zone settings, images and a connection test.

#### Shipped catalog items
- Datacenter (vSphere): Windows Server 2025 VM, AlmaLinux VM. The template is fixed per site, the workload type selects the cluster, and VM notes are included.
- Datacenter operations (day 2): VM power action, add disk, resize CPU/memory, pre-change snapshot with expiry stamp.
- Cloud Ops: AWS EC2 and Azure VM, each with Windows Server 2025 or AlmaLinux.

#### Credential vault
- AES-256-GCM vault for automation credentials (username/password, SSH key, API token, certificate, service principal). Key providers: `auto`, `keyfile`, `dpapi`, `env`.
- Secrets are write-only through the UI and API, and decrypted only by job runners and connection tests. Scopes cover system, teams and catalog items, with tags, expiry and version history. Every use is audited and secrets are masked in job logs.
- `credential` catalog inputs with `vaultTags` filtering.
- Automatic migration of legacy DPAPI CliXml site and cloud credentials into the vault.

#### Identity
- Sign-in with local accounts, Active Directory and OpenLDAP (LDAPS, StartTLS, and Kerberos/NTLM sign-and-seal on Windows). Direct or search bind, and nested, `memberOf` or search group resolution.
- Admin > Identity: provider management, connection test and sign-in simulation.
- Roles `Requester`, `Approver`, `Admin`, plus `CatalogAdmin`, `SecurityAdmin` and `VaultAdmin` for separation of duties, mapped from directory groups.

#### User security
- Password policy (length, character classes, history, maximum age), forced password change, and account lockout.
- TOTP MFA with one-time recovery codes. MFA is required for the administrative roles by default.
- Break-glass local accounts that remain usable when local sign-in is disabled.
- Active-session list and revocation. 30-minute idle timeout with a warning, and an absolute session lifetime.
- Re-authentication for sensitive actions. Catalog items can opt in with `security.requireReauth`, and inputs with `requireReauth`.
- Administrative roles can be restricted to admin networks (CIDR). Trusted reverse proxies are supported.
- Vault administrators cannot approve jobs that use vault credentials (configurable).
- Anti-forgery header on state-changing calls. Local passwords are hashed with PBKDF2-SHA256. Audit trail of security and workflow events.

#### Linux and appliance
- Linux installer (`packaging/linux/install.sh`) for AlmaLinux, RHEL and Rocky Linux 9, and Ubuntu 24.04. It is idempotent, supports offline installation, and runs the portal as a systemd service. Includes a backup script.
- OVA appliance based on AlmaLinux 9, built with Packer. Per-instance settings come from OVF properties and are applied by a first-boot service.

#### Tooling and documentation
- `tools/` scripts for prerequisites, endpoint configuration, local users, credential registration and catalog validation.
- Offline smoke test suite (`tests/Invoke-SmokeTest.ps1`).
- Technical documentation in `docs/`.

[Unreleased]: https://github.com/pablitocli/SelfServicePortal/compare/v1.6.7...HEAD
[1.6.7]: https://github.com/pablitocli/SelfServicePortal/compare/v1.2.0...v1.6.7
[1.2.0]: https://github.com/pablitocli/SelfServicePortal/compare/v1.1.3...v1.2.0
[1.1.3]: https://github.com/pablitocli/SelfServicePortal/compare/v1.1.2...v1.1.3
[1.1.2]: https://github.com/pablitocli/SelfServicePortal/compare/v1.1.1...v1.1.2
[1.1.1]: https://github.com/pablitocli/SelfServicePortal/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/pablitocli/SelfServicePortal/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/pablitocli/SelfServicePortal/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/pablitocli/SelfServicePortal/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/pablitocli/SelfServicePortal/releases/tag/v1.0.0
