# Migration waves

The **Migration** section moves groups of VMs (*waves*) from one or more source sites to a target site with
**Veeam Backup & Replication** (backup job, final incremental, restore). Guest work (break-glass account, network
mode, re-IP, checks) goes through **VMware Tools** only: no WinRM, SSH or open guest ports.

A wave is a list of VMs plus a target site. Its steps run **in order**. Each step opens only when the steps before it
have passed. The wave remembers what every step found (VM identity, network, backup job, restore results), so later
steps never ask for it again.

## Contents

1. [How it works](#1-how-it-works)
2. [The steps](#2-the-steps)
3. [Validations: kept, added and removed](#3-validations-kept-added-and-removed)
4. [Configuration](#4-configuration)
5. [Prerequisites](#5-prerequisites)
6. [Break-glass account sweep](#6-break-glass-account-sweep)
7. [Files](#7-files)
8. [Disaster recovery drills](#8-disaster-recovery-drills)

## 1. How it works

- **Wave page.** *Migration* in the top bar (shown to users who can open the `migration-preflight` item) lists the waves.
  Open a wave to see its steps grouped by phase, each with its state, why it is locked, its recent runs and what it
  found. The page also shows a VM table built from the facts and the history of the wave.
- **Steps are catalog items.** Each step is a `catalog/items/migration-*.json` item with `"migration": { "step": "..." }`.
  The step runs as a normal request, so approvals, re-authentication, the job log, the HTML/CSV report and the audit
  all work as they do for any other item. Migration items are hidden from the marketplace. `POST /api/requests`
  refuses them (409), so they can only be started from the wave page.
- **Fixed inputs.** The portal sets `WaveId`, `Site` (the target site of the wave) and `DryRun` itself. These inputs are
  hidden in the form.
- **Validate only / Run.** Every step can run as *Validate only*: all the checks run and nothing is changed (a dry run).
  This replaces the "type YES to continue" prompts of the field scripts. *Run* changes things. When the item needs an
  approval or a re-authentication (final sync, restore, network mode, re-IP, rollback), the Run goes through it.
- **When a step counts as done.** A step is *done* when its latest **Run** succeeded with a verdict of `OK` or `WARN`.
  A validation run does not complete a step.
- **Preparation steps and the VM list.** Steps that describe the VM list (pre-flight, backup job, break-glass account,
  network mode, readiness) count only for the current VM list. Changing the VMs or the target re-opens them.
- **Gating rules.**
  - One step runs at a time per wave.
  - An optional step never blocks the next steps, unless its last run failed. Then you run it again or skip it, with a
    reason.
  - The **final sync** needs a readiness check younger than `readinessMaxAgeHours`. The readiness check must also be
    newer than the last backup-job, break-glass and network-mode runs.
  - Once a final sync has been approved, the preparation steps and the VM list are frozen, and the wave shows as
    *Cut-over*.
- **Recovery.**
  - *Fix port groups* becomes available after a restore run.
  - *Roll back* becomes available once the final sync has started. A successful rollback marks the wave *Rolled back*.
- **Closing a wave.**
  - *Complete* needs a successful validation. If the break-glass accounts were not removed, you must also give a comment.
  - *Cancel* is possible only before the cut-over.

## 2. The steps

| # | Step | Item | What it does | Approval |
|---|---|---|---|---|
| 1 | Define the wave | (wave page) | Name, VM list (one per line, `#` comments), target site. A VM can be in one open wave only. | - |
| 2 | Pre-flight inventory | `migration-preflight` | Read-only. Finds each VM in the source sites. *Not found* or *found twice* is a FAIL. Also checks: physical RDM / independent disks (FAIL), snapshots, VMware Tools, an existing VM with the same name in the target site, and Veeam protection. Records the identity and network of every VM. With a guest login it reads, through Tools: Windows (DHCP/static per adapter, gateway, DNS, free space, pending reboot, secure channel); Linux (network manager, cloud-init, iSCSI, network mounts, full disks, time sync, failed units, database ports). | No |
| 3 | Veeam backup job | `migration-backup-job` | Creates the job of the wave from the job profile, or adopts an existing job. Optional first run. VMs already protected by another job and site/geo mismatches are reported. | No |
| 4 | Break-glass local admin | `migration-local-admin` | Creates the account from the vault entry: on Windows a member of Administrators (by SID), on Linux a sudo user. **Proves the login** as that account (elevated token / `sudo -l`). The SID or tag of an account the portal created is recorded. An existing account is left alone unless *Take over* is ticked. | No |
| 5 | Network mode (optional) | `migration-network-mode` | Windows: *Freeze* (current DHCP values become static now), or *DhcpAtNextBoot* (a one-time SYSTEM task switches static adapters to DHCP at the first boot after the move, waits for a lease, registers DNS and restores the old values if no lease arrives). | Yes |
| 6 | Cut-over readiness | `migration-readiness` | Go / no-go right before the cut-over: job, proxy, repository space, latest restore points and the VMs. | No |
| 7 | Final sync | `migration-final-sync` | Shuts the source VMs down (hard power-off only if chosen), runs the last incremental, and proves every restore point is newer than the shutdown. Any VM not found aborts before anything is shut down. | Yes + re-auth |
| 8 | Restore | `migration-restore` | Restores to the target cluster, datastore cluster and port groups (map `source network=target port group`). An unmapped network fails before anything starts. Verifies every NIC (port group and connected). Powers a copy on only when its source is confirmed off. Renames the sources (`renamePrefix`) and disables the job. | Yes + re-auth |
| 9 | Re-IP (optional) | `migration-reip` | `VM;MAC;IP/PREFIX;GW;DNS` per adapter, pre-filled from the pre-flight. Changes the address through Tools with automatic roll-back. A stale adapter (address already changed) is left untouched. | Yes |
| 10 | Validation | `migration-validate` | Waits for DNS to follow the new addresses, then checks the NICs, DNS (forward and reverse), the domain secure channel and the guest of every VM. | No |
| 11 | Move to VM folder (optional) | `migration-move-folder` | One folder, or per-VM lines `VM=Datacenter/Folder/Sub`. Only folders in the VM's own datacenter; never `vCLS`. Each move is verified by VM id. | No |
| 12 | Remove the break-glass account | `migration-remove-local-admin` | Removes **only accounts the portal created** (by SID or tag) and cancels a still-armed DHCP boot task. If only the break-glass account can log in, the removal runs one minute later as a SYSTEM task. | No |
| R | Fix port groups | `migration-fix-network` | Re-assigns valid target port groups to restored NICs (same map as the restore). | No |
| R | Roll back | `migration-rollback` | Shuts the target copies down, renames the sources back, powers them on (optional) and re-enables the job (optional). Nothing is deleted. | Yes + re-auth |

## 3. Validations: kept, added and removed

**Kept or added (they protect the cut-over):**

- **Before anything happens:**
  - every VM is found exactly once;
  - disks Veeam cannot back up are a FAIL;
  - name clashes in the target are checked;
  - every source network must map to a target port group;
  - the restore points must be newer than the shutdown (a shutdown that failed fails the run);
  - the datastore must have free space plus headroom.
- **Identity:** VMs are tracked by their vCenter **id**, not by the first name match. Restore sessions are followed by
  their id.
- **Guest changes:**
  - each change is verified after it is made and rolled back on error;
  - a change on stale values (the address already moved) is refused;
  - the boot task folder gets a SYSTEM + Administrators ACL;
  - the boot task's time limit is derived from its wait settings;
  - an old result file is ignored when it predates the restore.
- **Break-glass account:**
  - login proved in step 4;
  - removal based on ownership (a pre-existing account is never removed);
  - SID-based Administrators group, so it works on localized Windows.
- **Gating:** the order of the steps, one run at a time, a fresh readiness check before the final sync, and the
  preparation frozen after the cut-over.

**Removed (redundant):**

- The separate IP report. The pre-flight records the network of every VM, and the network-mode and re-IP forms are
  pre-filled from it.
- Repeated "is the local admin still there?" checks before each later step. Step 4 proves the login, and the gating
  guarantees step 4 passed.
- Repeated source vCenter discovery and job selection in every script. The wave stores the source site, VM id and job.
- Duplicate snapshot / RDM checks in the Linux scripts (the pre-flight does them once for every OS).
- *VMware Tools active* as a FAIL in the readiness check (now a warning where Tools is not needed).
- PowerShell version and module checks at the top of each script (the portal checks its prerequisites once).
- Interactive prompts. They are replaced by approvals, re-authentication and *Validate only*.

## 4. Configuration

*Admin > Migration* (permission `connections.manage`) edits `operations.migration` in `config/portal.config.json`.
Upgrades add the section with the defaults below.

### Connect Veeam Backup & Replication (discovery)

The *Connect Veeam Backup & Replication* card asks only for the **VBR server**, a **user** and a **password** (the
port, default `9392`, is under *Advanced*). *Connect and discover*:

1. Stores the password in the vault entry named by `credentials.veeam` (default `migration-veeam`), creating or
   updating it. It needs a re-authentication. The entry is a *UsernamePassword* entry scoped to every migration step
   item plus *system* (the discovery is a connection test, like the vCenter one). Items and teams already granted by
   hand are kept. The password is never written to the configuration, the snapshot, the logs or an API answer. Leave the
   password empty to keep the stored one (the same user only).
2. Saves `veeam.server`, `veeam.port`, `credentials.veeam` and `useCurrentUser = false`.
3. Runs `automation/Invoke-VeeamDiscovery.ps1` out-of-process (service identity, 150 s timeout, below the 180 s web request timeout). It connects with
   `Veeam.Backup.PowerShell` and reads, without changing anything:
   - the VBR version / build and the license (edition, status, expiry, instances);
   - the backup repositories with free and total space, scale-out repositories (free space = sum of the extents) and
     their extents;
   - the VMware backup proxies (enabled, max concurrent tasks, transport mode);
   - the managed servers: vCenters with their ESXi hosts (names or IP addresses), stand-alone ESXi hosts, the other
     servers by type;
   - the backup jobs: name, type, VM count, vCenters, enabled, last result, target repository (the first 300 in
     detail, the total always).
4. Writes the snapshot to `data/migration/veeam-discovery.json` (no secrets) and fills the settings.

*Re-discover* runs steps 3 and 4 again with the stored account. A failed discovery never undoes the saved connection,
and the last good snapshot is kept, with the failed attempt shown next to it.

**How each setting is filled:**

| Setting | Rule |
|---|---|
| `veeam.server`, `port` | What you typed. |
| `veeam.jobProfile.repository` | Kept while Veeam still has it as a job target. Otherwise the job target with the most free space: extents of a scale-out repository and unavailable repositories are excluded; the *Default Backup Repository* is used only when it is the only one. A standard repository within 10 % of a scale-out repository's free space is preferred: a single, known target with no extent placement policy, which suits a short-lived migration chain. |
| `veeam.jobProfile.proxyName` | Kept while it is an enabled VMware proxy. One enabled proxy: its name. Several: empty (automatic selection, so Veeam balances the tasks). None: empty, with a warning. |
| `veeam.targetServerName` | Never filled. When Veeam knows the ESXi hosts of the target site only by IP address, the summary shows them. The restore matches the chosen host by its vmkernel IP, so nothing needs to be set. |
| `sourceSites`, `targetSites` | Suggested only. The vCenters Veeam manages are matched to `sites[].vcenter` (FQDN, short name or IP). Managed sites with existing backup jobs are suggested as sources and the others as targets. *Use suggested sites* ticks them, and you confirm with *Save migration settings*. Configured sites whose vCenter Veeam does not manage are a warning. |

The summary shows the version, repositories (with the one the wave jobs use), proxies, the portal sites with their
vCenter in Veeam, and the jobs. The detailed fields (credentials, every Veeam setting, JSON) stay under *Advanced*.

The discovery needs a **Windows** portal server with the Veeam console (see [Prerequisites](#5-prerequisites)). On
Linux, *Connect* still saves the server and the vault entry, and the card says why nothing was discovered. Fill the
repository and proxy under *Advanced* in that case.

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `true` | Shows the Migration section. |
| `sourceSites` / `targetSites` | `[]` | Site codes. With no target sites, every enabled site that is not a source can be a target. |
| `maxVmsPerWave` | `50` | Limit of a wave. |
| `renamePrefix` | `MIGRATED_` | Prefix of the source VMs after a successful restore. |
| `dnsSuffix`, `dnsServers` | `''`, `[]` | FQDN and resolvers used by the validation. |
| `readinessMaxAgeHours` | `24` | The final sync needs a readiness check younger than this. |
| `restorePointMaxAgeHours` | `24` | Restore points older than this are a warning in the readiness check. |
| `credentials.*` | `migration-guest-windows`, `migration-guest-linux`, `migration-localadmin`, `migration-veeam` | Vault entry ids. |
| `localAdmin.linuxTag`, `linuxSudoGroups` | `SSP migration break-glass`, `wheel, sudo` | Ownership tag (comment field) and sudo groups on Linux. |
| `windows.bootTaskName`, `dataFolder` | `SSP-Migration-RevertToDhcp`, `SSP-Migration` | Name of the DHCP boot task and of its folder under `ProgramData`. Set them to the names of an earlier toolkit to manage VMs it armed. |
| `windows.minFreeGB`, `minFreePercent` | `5`, `10` | Free-space thresholds of the Windows checks. |
| `linux.diskFullPercent`, `backupFolder`, `databasePorts` | `90`, `/var/lib/ssp-migration`, common ports | Linux checks and the network-config backup folder used by the re-IP. |
| `veeam.server`, `port`, `useCurrentUser` | `''`, `9392`, `false` | Veeam Backup & Replication server. |
| `veeam.targetServerName` | `''` | The restore host name as Veeam knows it. Empty = the chosen ESXi host (name, short name or vmkernel IP). |
| `veeam.maxConcurrentRestores`, `pollSeconds`, `restoreTimeoutMinutes`, `datastoreHeadroomPercent` | `2`, `15`, `720`, `5` | Restore behaviour. |
| `veeam.jobProfile.*` | see Admin | Name pattern (`{Wave}`, `{Date}`), repository, proxy, retention, backup mode, schedule. |

**Vault entries** (Admin > Vault). Scope each entry to the `migration-*` items and to the team that runs the waves:

| Id | Account |
|---|---|
| `migration-guest-windows` | Domain account that is a local administrator on the Windows VMs. |
| `migration-guest-linux` | `root`, or an account with passwordless `sudo`, on the Linux VMs. |
| `migration-localadmin` | User name and password of the break-glass account the portal creates on the VMs. |
| `migration-veeam` | Veeam Backup & Replication account (unless `useCurrentUser`). Created by *Connect Veeam Backup & Replication* (scope: the migration step items + system). An entry created by hand needs the *system* scope for the discovery. |

## 5. Prerequisites

- **Veeam steps** (backup job, readiness, final sync, restore, rollback) need a **Windows** portal server with the
  Veeam Backup & Replication console installed (PowerShell module `Veeam.Backup.PowerShell`, loaded in PowerShell 7).
  On a Linux portal these steps fail with a clear message. The guest and vCenter steps work on both.
- **vCenter roles:**
  - the portal account of the source and target sites needs *Guest operations* (modify, execute, query), power,
    rename, network assignment and folder move;
  - port **443** must be open from the portal to the ESXi hosts (VMware Tools guest operations).
- **Gating and approvals:**
  - final sync, restore, network mode, re-IP and rollback need an approval;
  - final sync, restore and rollback also need a re-authentication.

  Adjust the items in Admin > Catalog if your process differs. The order of the steps is part of the portal and does
  not change.

## 6. Break-glass account sweep

`migration-local-admin-sweep` is a normal marketplace item (step id `tool-local-admin-sweep`). It does not belong to
any wave. It scans the powered-on Windows VMs of a site, or of one cluster, for the break-glass account:

- whether it exists and is enabled;
- whether the portal created it;
- whether the VM is a domain controller or in a workgroup.

*RemoveOwned* deletes **only** accounts the portal created, and only on domain members that are not domain
controllers. On a workgroup VM the account may be the only way in, so it is kept. A pre-existing account belongs to
someone else and is kept too. Unreachable VMs are listed, never hidden.

## 7. Files

| Path | Content |
|---|---|
| `modules/Portal.Migration.psm1` | Steps, settings, wave store (`data/migration/waves/WAVE-*.json`), state, gating, step requests, Veeam connection / suggestions / auto-fill. |
| `automation/Invoke-VeeamDiscovery.ps1` | Out-of-process Veeam discovery; writes `data/migration/veeam-discovery.json`. |
| `automation/lib/Portal.MigrationOps.psm1` | Helpers for the handlers: wave facts, credentials, vCenter, Veeam, guest scripts, IPv4/DNS, verdicts and reports. |
| `automation/lib/migration/*` | Guest script templates. Windows templates take a base64 JSON payload; Linux templates take shell variables on their `__VARS__` line. |
| `automation/handlers/*Migration*.ps1` | One handler per step. Each returns `Verdict` (OK/WARN/FAIL), `Mode` (Run/Validate), `Details` and `Report`. |
| `catalog/items/migration-*.json` | The step items. |
| `web/assets/migration.js` | Wave pages and the Admin > Migration tab. |
| `tests/handlers/Migration*.Tests.ps1` | Offline tests against stubs. On Linux they also run the read-only Linux templates in bash. |

The handlers were validated offline against PowerCLI, VMware Tools and vault stubs. The Veeam steps have no stub
tests; the Veeam discovery (mapping, suggestions, auto-fill, credential) is tested against stubs of the Veeam cmdlets
in `tests/handlers/VeeamDiscovery.Tests.ps1`. Run a first wave in a lab before production.

## 8. Disaster recovery drills

A wave can also be used as a **planned failover drill**: move a group of VMs to the recovery site, check them there and
bring them back. The team runs it from the portal, with approvals and an audit trail, and does not need accounts in
vCenter or in the Veeam console.

1. Define a wave with the VMs of the drill and the recovery site as target. Agree a maintenance window: **the source VMs
   are shut down** by the final sync.
2. Run steps 2 to 6. *Validate only* shows the plan of every step without changing anything.
3. Run the final sync and the restore. Use a port group map that leads to the networks of the recovery site.
4. Run the validation and let the owners of the applications test. The report of each step is the evidence of the drill,
   and its times show how long the recovery took.
5. Run *Roll back*: the copies are shut down and the source VMs run again.

Limits:

- It is not an isolated test: production is down from the final sync to the end of the rollback. To test without an
  outage, use the *Isolated test clone* item or a Veeam SureBackup virtual lab.
- It does not cover a real disaster: the final sync needs the source site. If that site is lost, restore from the Veeam
  console.
- Changes written in the recovery site during the drill are **not** copied back.
- The rollback deletes nothing. Remove the copies by hand after the drill, and use a new wave for the next one.
