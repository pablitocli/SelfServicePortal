# Self-Service Portal

**A free, community self-service portal for infrastructure teams** (source-available, not for resale). Users request services from a marketplace —
new VMs on VMware vSphere, AWS or Azure, day-2 operations — and the portal validates, routes for approval,
executes the automation and keeps a complete audit trail. Every service is a JSON catalog item plus a PowerShell
script, so adding a service needs no web development and no restart.

![License](https://img.shields.io/badge/license-Apache--2.0%20%2B%20Commons%20Clause-orange) ![PowerShell](https://img.shields.io/badge/PowerShell-7.4%2B-5391FE) ![Platforms](https://img.shields.io/badge/runs%20on-Linux%20%7C%20Windows%20%7C%20OVA-informational)

**Version 3.0.0.** New interface with the state of the infrastructure: Home, vCenter, Veeam and Alerts.

![Home](docs/screenshots/home.png)

<table><tr>
<td><img src="docs/screenshots/vcenter.png" alt="vCenter page"></td>
<td><img src="docs/screenshots/veeam.png" alt="Veeam page"></td>
</tr></table>

The screenshots use sample data. The [online demo](docs/demo.md) shows the classic interface of 1.6.

## Features

| Area | What you get |
|---|---|
| **Service catalog** | JSON items with typed inputs, live lookups from vCenter / AWS / Azure inventory, per-site fixed parameters, VM notes section, validation, hot reload. Visual catalog editor in Admin. |
| **Infrastructure** | Home, vCenter, Veeam and Alerts pages: objects, capacity, hosts, datastores, VMs, backup jobs, repositories and what needs attention. For Approver and Admin. |
| **Workflow** | Optional approvals per item, team-scoped approvers, self-approval policy, out-of-process job runner with timeouts, live job log, rollback convention. |
| **Shipped items (48)** | Build: Windows Server 2025 / AlmaLinux on vSphere, **batch Windows build from a CSV with in-guest bootstrap and closure report**, AWS EC2, Azure VMs, three-tier blueprint. Troubleshooting: **VM troubleshooting (guest OS + vSphere + Aria Operations, ranked probable causes)**, **incident evidence export (RCA)**, **Aria Operations reports**. Day 2: power (batch), disk, resize, snapshot, vMotion, test clone, decommission with quarantine, snapshot clean-up, local admins / RDP users, data disk initialization, move to folder, move computer to OU. Infrastructure: distributed port groups, DRS rules, host maintenance, new datastore (VMFS / NFS) with controlled rescans. Software: SQL Server 2022, Windows roles / MSDTC, agent baseline from a software repository, AlmaLinux baseline. Reports (HTML / CSV): vSphere health, version and hardening compliance, certificates, capacity forecast, right-sizing, DRS rule compliance, before / after change metrics, orphaned VMDK assessment, cloud cost. Admin: promote domain controller, copy customization spec. Backup policy by vSphere tag (vendor-agnostic). |
| **Root cause analysis** | Evidence of vCenter, ESXi, Windows, Failover Cluster, SQL Server, Linux and Veeam in one timeline; reads the reports of the portal too; rules with links to vendor documentation; missing evidence requested with its command; Word / HTML report. Optional AI with anonymisation: Claude, OpenAI, Azure, Bedrock, Gemini, Ollama or your own server. See [RCA](docs/rca.md). |
| **Migration waves** | Move groups of VMs to another site with Veeam Backup & Replication in 12 ordered steps (pre-flight, backup job, break-glass account, network mode, readiness, final sync, restore, re-IP, validation, folder, clean-up) plus fix-network and rollback. Each step opens only when the previous one passed; every step has *Validate only*; guest work goes through VMware Tools. See [Migration](docs/migration.md). |
| **Aria Operations** | Optional per-site connection to Aria Operations / VCF Operations (vault account, token per job): health, alerts, peak statistics and report definitions offered in forms. |
| **Identity** | Local accounts, Active Directory and OpenLDAP (LDAPS / StartTLS), several directories at once, user@domain / DOMAIN\user routing, group → role and group → team mapping, sign-in simulation. |
| **Security** | TOTP MFA with recovery codes (required for admin roles), password policy, lockout, 30-minute idle timeout with warning, re-authentication for sensitive actions, session revocation, admin networks, separation of duties (Catalog / Security / Vault admins), break-glass accounts, CSRF protection, full audit trail. |
| **Credential vault** | AES-256-GCM vault for automation credentials (vCenter, guests, LDAP bind, cloud, APIs): write-only, scoped to items and teams, versioned, expiry-aware, injected into jobs as `[pscredential]` and masked in logs. |
| **Connections by discovery** | vCenter, Aria Operations and Veeam ask only for the address and an account: the portal discovers datacenters, clusters, hosts, datastores, port groups, folders, templates, DNS, Aria auth sources and reports, Veeam repositories, proxies and jobs, and fills the settings. |
| **White label** | Product name, organization, logo, colours, login text and footer from Admin > Customization; teams such as Infrastructure / Cloud decide who sees which items. |
| **Look and feel** | Light / dark mode (per browser). Footer: *Designed by @pablitocli · Community Version*. |
| **Deployment** | Windows installer (`packaging/windows/Install-Portal.ps1`: scheduled task, permissions, certificate, firewall), OVA appliance (AlmaLinux 9, built with Packer, OVF properties for network and passwords), Linux installer (AlmaLinux/RHEL/Rocky 9, Ubuntu 24.04) or Windows Server. |


## Quick start

### Option 1 — OVA appliance (vSphere)

Build the OVA with Packer ([docs/ova.md](docs/ova.md)), deploy it from the vSphere Client, fill in the vApp properties
(hostname, IP, DNS, NTP, passwords) and open `https://<appliance>/`.

### Option 2 — Linux (AlmaLinux / RHEL / Rocky 9, Ubuntu 24.04)

```bash
tar xzf self-service-portal-<version>-linux.tar.gz && cd self-service-portal
sudo ./packaging/linux/install.sh --hostname-cert portal.example.com
```

Installs PowerShell, the modules, a systemd service (`ssp-portal`), a self-signed certificate, the vault key and
firewall rules. Offline (air-gapped) installs are supported. See [docs/installation-linux.md](docs/installation-linux.md).

### Option 3 — Windows Server

Extract `self-service-portal-<version>-windows.zip`, then in an elevated PowerShell 7 console (MSI edition, 7.6 LTS recommended; not 7.7, see the guide):

```powershell
pwsh -File .\self-service-portal\packaging\windows\Install-Portal.ps1 -ServiceAccount 'CORP\svc-ssp' -CertificateThumbprint <thumbprint>
```

Installs to `C:\SelfServicePortal`: modules, session secret, folder permissions for the service account, endpoint,
a scheduled task that starts at boot and restarts on failure, and the firewall rule. It prints the initial `admin`
password once. See [docs/installation-windows.md](docs/installation-windows.md).

### First sign-in

Sign in with `admin` and the password printed by the Windows installer (Linux / OVA: the one you set, or `ChangeMe-2026!`). The portal makes you change the password and enrol an authenticator app,
then:

1. **Admin > Identity** — add your Active Directory or OpenLDAP directory and test it.
2. **Admin > Customization** — branding, teams, role-mapping groups, VM notes fields.
3. **Admin > vCenter / Cloud connections** — endpoints and service accounts (stored in the vault).
4. **Admin > vCenter connections > Catalog values** — per site, the template, customization-spec and media names the items use (no item file needs editing).
5. **Admin > Security** — review session, password, MFA and admin-network policies; disable local accounts except a break-glass one.

## Requirements (summary)

| | Minimum | Recommended |
|---|---|---|
| CPU / RAM / disk | 2 vCPU / 4 GB / 40 GB | 4 vCPU / 8 GB / 60 GB |
| OS | AlmaLinux / RHEL / Rocky 9, Ubuntu 24.04, Windows Server 2019+ | The OVA (AlmaLinux 9) |
| Runtime | PowerShell 7.4, Pode 2.14.x | |
| Automation modules | VMware PowerCLI (vSphere items); AWS.Tools / Az (optional, Cloud Ops) | |
| Network | Inbound 443/tcp; outbound vCenter 443, LDAP 636/389, DNS, NTP, cloud APIs | |

Everything that depends on your environment is configuration, not code: the checklist of segments to complete before first use is in [docs/requirements.md, section 10](docs/requirements.md#10-deployment-specific-configuration-before-first-use).

The complete list — service-account permissions for vCenter, AWS IAM and Azure RBAC, certificates, port matrix and a
pre-deployment checklist — is in [docs/requirements.md](docs/requirements.md).

## Documentation

| Topic | Document |
|---|---|
| Everything needed before installing | [Requirements](docs/requirements.md) |
| How it works (components, sign-in, job execution) | [Architecture](docs/architecture.md) |
| Install on Linux / build and deploy the OVA / install on Windows | [Linux](docs/installation-linux.md) · [OVA](docs/ova.md) · [Windows](docs/installation-windows.md) |
| All configuration keys and environment variables | [Configuration](docs/configuration.md) |
| Local accounts, Active Directory, OpenLDAP | [Identity](docs/identity.md) |
| Security model and hardening checklist | [Security](docs/security.md) |
| Credential vault | [Vault](docs/vault.md) |
| Root cause analysis, AI and custom rules | [RCA](docs/rca.md) |
| Migration waves (Veeam + VMware Tools) | [Migration](docs/migration.md) |
| Adding services: items, inputs, handlers | [Catalog authoring](docs/catalog-authoring.md) |
| REST API | [API](docs/api.md) |
| Backup, upgrades, logs, monitoring, troubleshooting | [Operations](docs/operations.md) |
| Online demo: build and publish it (Netlify, GitHub Pages) | [Demo](docs/demo.md) |
| Delivered items and what comes next | [Roadmap](docs/roadmap.md) |

## Repository layout

```
Start-Portal.ps1          web server entry point (Pode routes)
modules/                  portal logic: catalog, jobs, identity, auth, vault, settings, ...
automation/               job runner, connection tests, inventory, handlers/ (one script per service)
catalog/                  items/*.json, schema, templates
config/                   *.default.json (live config is created at first start)
web/                      classic interface (assets/) and compiled interface 3.0 (next/)
frontend/                 source of the interface 3.0 (React, TypeScript); not needed on the server
tools/                    CLI helpers (prerequisites, local users, endpoint, catalog validation)
packaging/                Linux installer, systemd unit, OVA build (Packer, kickstart, first boot)
tests/                    offline smoke tests (+ optional live LDAP tests)
docs/                     documentation
```

## Testing

```powershell
pwsh -File ./tests/Invoke-SmokeTest.ps1      # engine, security, workflow (~260 checks)
pwsh -File ./tests/Invoke-HandlerTests.ps1   # every catalog item + handlers against PowerCLI / cloud / Aria stubs (~600 checks)
```

The smoke test runs offline checks — catalog, roles and teams, workflow and runner, vault, password policy, lockout, sessions,
TOTP (RFC 6238 vectors), permissions, identity routing and migrations — plus live LDAP checks when a test directory is
configured. CI runs them on Linux and Windows ([.github/workflows/ci.yml](.github/workflows/ci.yml)).

## Status

Version 3.0.0. The engine, UI, identity layer (verified against OpenLDAP over LDAPS and StartTLS) and vault are
covered by automated tests; integration with production vCenter, Active Directory and cloud tenants must be validated
in your environment — start with a lab site. Planned work is in the [roadmap](docs/roadmap.md).

## Versions

| Version | Where | Status |
|---|---|---|
| 3.0.x | this branch, `release/3.0` | New version, with its own history |
| 1.6.x | [`main`](../../tree/main) | Previous version |
| 1.0.x | [`release/1.0`](../../tree/release/1.0) | Kept for reference |

Every release (tag `vX.Y.Z`) has its packaged download on the [Releases](../../releases) page; see
[CHANGELOG.md](CHANGELOG.md) for what changed and [docs/operations.md](docs/operations.md) for upgrades.

## Contributing, security and license

- Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) and the [code of conduct](CODE_OF_CONDUCT.md).
- Report vulnerabilities privately — see [SECURITY.md](SECURITY.md).
- Licensed under the [Apache License 2.0 with the Commons Clause](LICENSE): free to use, modify and share, including inside your organization, but **it may not be sold** — no resale, paid hosting, or paid support / consulting whose value derives substantially from the portal. Because of this condition the project is *source-available* rather than OSI open source. Third-party components: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Community project, provided **as is, without support or warranty**. Use it at your own risk and validate it in a lab first.

VMware, vSphere, Active Directory, Azure, AWS and AlmaLinux are trademarks of their respective owners. This project is
not affiliated with or endorsed by them.
