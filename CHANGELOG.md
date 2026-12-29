# Changelog

All notable changes to the Self-Service Portal are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Planned work is tracked in [docs/roadmap.md](docs/roadmap.md).

This branch starts at 3.0.0. The changes of the earlier versions (1.x and 2.0.0) are in the [`main`](https://github.com/pablitocli/SelfServicePortal/blob/main/CHANGELOG.md) and `feature/rca-2.0` branches.

## [3.0.0] - 2026-12-29

### Added
- **New interface**, opened by default: side menu, light and dark themes, search and commands (Ctrl+K), mobile layout. The classic interface is still at `/classic`; Admin > Portal > Interface chooses the one that the portal address opens (`portal.defaultInterface`).
- **Home**: objects of the infrastructure, active alerts, state of each site and of Veeam, requests that wait for a decision, running jobs, executions of the last 14 days and recent activity. A requester sees only the own requests.
- **vCenter**: clusters, hosts, datastores and virtual machines with their use, state, snapshots and VMware Tools; search, order and capacity by day. One page per site.
- **Veeam**: jobs, sessions of the last 7 days, repositories, proxies and license of the Veeam server connected in Admin > Migration. Needs a portal on Windows with the Veeam console.
- **Alerts**: triggered vCenter alarms, hosts, datastores, clusters without HA, old snapshots, failed backups, repositories, license and data out of date. Limits in the `health` section of the configuration.
- The infrastructure pages and their API (`/api/overview`, `/api/infrastructure/*`) are for Approver and Admin.
- **RCA reads the reports of the portal** (vSphere health, hardening, versions, certificates and any other with a status column): choose a finished report in the case, or import its CSV files. What is in warning or failed is shown as the state of the infrastructure, apart from the events.
- `frontend/`: source of the interface (React, TypeScript), compiled into `web/next/app`. The server does not need Node.js.

### Changed
- The CSV files of the reports have one more column at the end, `Collected (UTC)`.

### Fixed
- RCA: the CSV files of the reports were refused with "The format was not recognised".

### Included from 2.0.0
- Root cause analysis with rules, vendor documentation and optional AI; migration waves with Veeam; catalog items for vSphere, AWS and Azure; Active Directory and OpenLDAP; credential vault; MFA; Windows, Linux and OVA installation.
