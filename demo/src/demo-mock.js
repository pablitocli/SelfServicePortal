/* Online demo: answers the portal API in the browser with sample data. No automation runs. */
(() => {
  'use strict';
  const realFetch = window.fetch.bind(window);
  let cap = null;
  const loadCap = () => cap || (cap = realFetch('data/capture.json').then((r) => r.json()));
  const now = () => new Date().toISOString();
  const ago = (min) => new Date(Date.now() - min * 60000).toISOString();
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
  const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
  const err = (status, msg, fields) => json({ error: msg, fields }, status);
  const ME = { username: 'LOCAL\\admin', name: 'Portal Administrator', email: '' };

  /* ---------- sample inventory used by the form lookups ---------- */
  const INV = {
    clusters: [['CL-APP-01', 4], ['CL-DB-01', 4]],
    vms: [['APP-SQL01', 'CL-DB-01', 'PoweredOn'], ['APP-SQL02', 'CL-DB-01', 'PoweredOn'], ['APP-WEB01', 'CL-APP-01', 'PoweredOn'], ['APP-WEB02', 'CL-APP-01', 'PoweredOn'],
          ['APP-RPT01', 'CL-DB-01', 'PoweredOn'], ['DC-NEW01', 'CL-APP-01', 'PoweredOn'], ['APP-OLD03', 'CL-APP-01', 'PoweredOff']],
    hosts: [['esx-app-01.corp.example.com', 'CL-APP-01'], ['esx-app-02.corp.example.com', 'CL-APP-01'], ['esx-db-01.corp.example.com', 'CL-DB-01'], ['esx-db-02.corp.example.com', 'CL-DB-01']],
    datastores: [['DS-APP-01', 1800, 4096, 'CL-APP-01'], ['DS-APP-02', 950, 4096, 'CL-APP-01'], ['DS-DB-01', 2600, 8192, 'CL-DB-01']],
    portgroups: [['VL-210', 210], ['VL-220', 220], ['VL-300-BACKUP', 300]],
    folders: ['DC-MAIN', 'DC-MAIN/Apps', 'DC-MAIN/Apps/Prod', 'DC-MAIN/Databases', 'DC-MAIN/Portal-Provisioned'],
    templates: ['TPL-WIN2025', 'TPL-ALMALINUX9']
  };
  const VAULT = [
    ['guest-windows', 'Windows template administrator', 'Administrator'], ['guest-linux', 'Linux guest', 'svc-portal'],
    ['domain-join', 'Domain join account', 'CORP\\svc-join'], ['domain-admin', 'Domain admin (DC promotion)', 'CORP\\da-portal'],
    ['dsrm', 'DSRM password', 'dsrm'], ['ad-admin', 'AD computer mover', 'CORP\\svc-ou-mover'], ['local-account', 'Local ops account', 'localops'],
    ['ad-join', 'Domain join (installs)', 'CORP\\svc-join'], ['sql-service', 'SQL Server service account', 'CORP\\svc-sql']
  ];
  const opt = (value, label) => ({ value, label: label || value });

  function lookup(item, name, values) {
    const f = (item.inputs || []).find((i) => i.name === name);
    if (!f) return [];
    if (f.type === 'credential') {
      const tags = f.vaultTags || [];
      return VAULT.filter(([t]) => !tags.length || tags.includes(t)).map(([t, n, u]) => opt(`${t}-01`, `${n} (${u})`));
    }
    const src = f.source || {};
    const cl = values.Cluster;
    switch (src.type) {
      case 'clusters': return INV.clusters.map(([n, h]) => opt(n, `${n} (${h} hosts)`));
      case 'vms': return INV.vms.filter(([, c, p]) => (!src.powerState || p === src.powerState) && (!src.byCluster || !cl || c === cl)).map(([n, c]) => opt(n, `${n} (${c})`));
      case 'hosts': return INV.hosts.filter(([, c]) => !cl || c === cl).map(([n, c]) => opt(n, `${n} - ${c} - ESXi 8.0.3 build 24022515 - connected`));
      case 'datastores': return INV.datastores.filter(([, , , c]) => !cl || c === cl).map(([n, f2, cap2]) => opt(n, `${n} - ${f2.toLocaleString()} GB free (${Math.round(100 * f2 / cap2)}%)`));
      case 'datastoreClusters': return [opt('DSC-APP', 'DSC-APP - 2,750 GB free')];
      case 'portgroups': return INV.portgroups.map(([n, v]) => opt(n, `${n} (VLAN ${v})`));
      case 'folders': return INV.folders.map((p) => opt(p));
      case 'templates': return INV.templates.map((t) => opt(t));
      case 'vdSwitches': return [opt('VDS-01', 'VDS-01 (v8.0.0, 8 hosts)')];
      case 'storageDevices': return [opt('naa.600a0980383041', 'naa.600a0980383041 - 2048 GB - NETAPP LUN C-Mode (demo sample)')];
      case 'adDirectories': return [opt('ad', 'Active Directory (corp.example.com)')];
      case 'adOus': return ['Servers', 'Servers / SQL', 'Servers / SQL / Prod', 'Servers / Web', 'Staging'].map((p) => opt('OU=' + p.split(' / ').reverse().join(',OU=') + ',DC=corp,DC=example,DC=com', p));
      case 'awsSubnets': return [opt('subnet-0a1b2c3d', 'App private A (subnet-0a1b2c3d)'), opt('subnet-0e4f5a6b', 'App private B (subnet-0e4f5a6b)')];
      case 'awsInstanceTypes': return ['t3.medium', 't3.large', 'm6i.large', 'm6i.xlarge'].map((t) => opt(t));
      case 'azureSubnets': return [opt('snet-app', 'snet-app (vnet-prod)'), opt('snet-db', 'snet-db (vnet-prod)')];
      case 'azureVmSizes': return ['Standard_D2s_v5', 'Standard_D4s_v5', 'Standard_E4s_v5'].map((t) => opt(t));
      case 'sites': return [opt('DC1', 'DC1 - Primary Datacenter'), opt('DC2', 'DC2 - Secondary Datacenter')];
      default: {
        const c = cap.options[`${item.id}/${name}`];
        return c && c.s === 200 ? (c.j.options || []) : [];
      }
    }
  }

  /* ---------- requests ---------- */
  const REPORT = {
    'vm-troubleshoot': [['troubleshooting.html', 'html', 38], ['evidence-APP-SQL01.zip', 'zip', 61], ['aria-report-APP-SQL01.pdf', 'pdf', 412]],
    'vm-incident-evidence': [['incident-evidence.html', 'html', 34], ['evidence-APP-SQL01.zip', 'zip', 58]],
    'report-orphaned-vmdk': [['orphaned-vmdk.html', 'html', 22], ['orphaned-vmdk-06-full-inventory.csv', 'csv', 3]],
    'vm-windows-batch': [['build-closure.html', 'html', 19], ['build-closure-02-validation-checks.csv', 'csv', 2]],
    'report-drs-compliance': [['drs-compliance.html', 'html', 16]],
    'report-change-impact': [['change-impact.html', 'html', 21]],
    'guest-data-disks': [['data-disks.html', 'html', 6]],
    'guest-local-groups': [['local-groups.html', 'html', 7]],
    'ad-move-computer': [['ad-move.html', 'html', 6]]
  };
  const RESULT = {
    'vm-troubleshoot': { VM: 'APP-SQL01', Window: 'around the incident, 60 min before / 30 after (UTC)', Verdict: 'Snapshot / backup activity during the latency peak', Confidence: 'high',
      TopFindings: ['[CRITICAL] Snapshot / backup activity during the latency peak (vSphere)', '[CRITICAL] Storage latency peak: 58 ms (vSphere, Aria Operations)', '[CRITICAL] Guest disk L: low on space (7 % free) (Guest OS)', '[CRITICAL] Aria alert: Virtual machine disk latency is high (Aria Operations)', '[WARN] Guest memory in use 91.2 % (Guest OS)'],
      Sources: ['vSphere: OK (5 min samples, 9 counters, 3 events)', 'Guest OS: OK (Microsoft Windows Server 2022 Standard)', 'Aria Operations: OK (14 samples, 1 alert(s))'],
      Report: 'troubleshooting.html', EvidencePack: 'evidence-APP-SQL01.zip', AriaReport: 'aria-report-APP-SQL01.pdf',
      NextSteps: ['Review the backup / snapshot schedule of this VM and its datastore; consider moving the job out of business hours.', 'Compare with other VMs of the same datastore (Aria Operations datastore view) and the storage array.'] },
    'vm-incident-evidence': { VM: 'APP-SQL01', Window: 'incident +- 30 min (UTC)', Events: 3, AriaAlerts: 1, Aria: 'OK (8 samples, 1 alerts)', Report: 'incident-evidence.html', EvidencePack: 'evidence-APP-SQL01.zip' },
    'report-orphaned-vmdk': { Scope: ['DC1', 'DC2'], OrphanedTB: 0.59, ReclaimableTB: 0.57, Items: 4, DatastoresScanned: 2, NotScanned: 1, Report: 'orphaned-vmdk.html', NextSteps: ['Validate the items with backup / replication owners before any deletion; this report changes nothing.'] },
    'vm-windows-batch': { VMs: 3, Built: 2, Failed: 1, Profile: 'Standard', Details: ['APP-WEB01: OK (DONE)', 'APP-WEB02: OK (DONE)', 'APP-SQL-PRODUCTION-01: FAIL (FAILED) - NETWORK: Gateway 10.10.220.1 is not reachable after setting 10.10.220.15/24 (VLAN / portgroup?).'], Report: 'build-closure.html', ChangeTicket: 'CHG0042',
      NextSteps: ['Failed / stuck VMs were kept for troubleshooting: open the console, fix the cause and use the Day 2 items, or delete them with the decommission item.'] },
    'report-drs-compliance': { Cluster: 'CL-DB-01', Rules: 4, Compliant: 1, Violations: 2, HostsOvercommitted: 0, Report: 'drs-compliance.html', NonCompliant: ['AA-SQL-PROD: SQL-PROD-01 + SQL-PROD-02 share esx-db-01.', 'AA-SQL-MISSING: Rule not found in vCenter.'] },
    'report-change-impact': { Change: 'MTU 9000 iSCSI', Hosts: 3, Improved: 7, Worse: 0, KeyResults: ['Datastore read latency (ms) (avg): 9.5 -> 4.5 (OK improved)', 'Datastore write latency (ms) (avg): 18.5 -> 6.5 (OK improved)', 'Device max latency (ms) (p95): 41 -> 13 (OK improved)', 'Dropped packets rx (sum): 155 -> 5 (OK improved)'], Report: 'change-impact.html' },
    'guest-data-disks': { DryRun: true, VMs: 1, Formatted: 0, Skipped: 0, Errors: 0, Report: 'data-disks.html', Details: ['WIN-01 D: PLAN disk 1 100 GB (RAW, Offline) - CD-ROM moved off D:', 'WIN-01 L: PLAN disk 2 50 GB (GPT, Online)'], NextSteps: ['Review the plan, then submit again with "Dry run" cleared.'] },
    'guest-local-groups': { VMs: 2, Group: 'Both', Added: 4, AlreadyPresent: 1, Failed: 1, Report: 'local-groups.html' },
    'ad-move-computer': { Directory: 'ad', TargetOU: 'OU=Prod,OU=Servers,DC=corp,DC=example,DC=com', Moved: 1, AlreadyThere: 1, Failed: 1, Details: ['SQL01: OK moved (was OU=Staging,DC=corp,DC=example,DC=com)', 'SQL02: OK already in the OU', 'SQL99: ERROR not found in the directory'], Report: 'ad-move.html' }
  };
  const STEPS = {
    'vm-troubleshoot': [['STEP', 'Window: incident window (UTC) - symptom: Slowness'], ['STEP', 'Connecting to Aria Operations ops01.corp.example.com'], ['OK', 'Aria Operations token acquired (VCF Operations 9.0.1).'], ['STEP', 'vSphere: collecting APP-SQL01'], ['WARN', 'Counters not available at this interval (statistics level): cpu.costop.summation'], ['OK', 'vSphere: host esx-db-01.corp.example.com, 0 snapshot(s), 3 event(s).'], ['STEP', 'Guest OS: running read-only diagnostics through VMware Tools'], ['INFO', 'Guest (PowerShell) on APP-SQL01: read-only diagnostics'], ['OK', 'Guest OS: uptime 430.5 h, memory 91.2 %, 1 event group(s).'], ['STEP', 'Aria Operations: collecting APP-SQL01'], ['OK', 'Aria Operations: health 62, 1 alert(s) in the window.'], ['STEP', 'Aria Operations: generating report definition d-vm-ts'], ['OK', 'Aria report ready: aria-report-APP-SQL01.pdf'], ['OK', 'Verdict: Snapshot / backup activity during the latency peak (confidence high)'], ['INFO', 'Aria Operations token released.']],
    'vm-windows-batch': [['STEP', 'Validating the VM list and placement'], ['INFO', '3 VM(s), 0 invalid row(s).'], ['STEP', 'Cloning 3 VM(s) from TPL-WIN2025'], ['INFO', 'APP-WEB01: DEPLOY -> CUSTOMIZING (powered on)'], ['STEP', 'Bootstrap (profile Standard, up to 5 VM(s) in parallel)'], ['INFO', 'APP-WEB01: CUSTOMIZING -> NETWORK (customization done)'], ['INFO', 'APP-WEB01: NETWORK -> RENAME (IP set)'], ['INFO', 'APP-WEB01: RENAME -> REBOOTING (then UPDATES)'], ['INFO', 'APP-WEB01: UPDATES -> UPDATES_WAIT (round 1)'], ['INFO', 'APP-WEB01: UPDATES_WAIT -> REBOOTING (then UPDATES)'], ['INFO', 'APP-SQL-PRODUCTION-01: NETWORK -> FAILED (NETWORK)'], ['INFO', 'APP-WEB01: ACTIVATION -> FIREWALL (licensed: yes)'], ['INFO', 'APP-WEB01: DOMAIN_JOIN -> REBOOTING (then ACCOUNTS)'], ['INFO', 'APP-WEB01: CLEANUP -> DONE'], ['STEP', 'Validation'], ['OK', '2 of 3 VM(s) built; 1 failed.']]
  };
  const reqs = [];
  let seq = 0x3A10;
  const newId = () => { const d = new Date(); return `REQ-${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-${(seq++).toString(16).toUpperCase().padStart(6, '0')}`; };
  const hist = (status, actor, note, min) => ({ status, ts: min === undefined ? now() : ago(min), actor, note });
  function makeLog(itemId, item, minAgo) {
    const t0 = Date.now() - minAgo * 60000;
    const lines = [['STEP', `Request - ${item.name} v${item.version}`], ['INFO', `Requested by ${ME.name} (${ME.username})`]];
    if (item.approvalRequired) lines.push(['INFO', 'Approved by approver1']);
    lines.push(['STEP', 'Connecting to vCenter vcenter01.corp.example.com (site DC1)'], ['OK', 'Connected to vcenter01.corp.example.com - vCenter 8.0.3 build 24022515']);
    (STEPS[itemId] || [['STEP', `Invoking handler (demo mode)`], ['INFO', 'Demo: no automation ran; this log is a sample.']]).forEach((l) => lines.push(l));
    lines.push(['OK', 'Job completed successfully.'], ['INFO', 'Disconnected from vCenter.']);
    return lines.map(([lv, m], i) => `${stamp(new Date(t0 + i * 4000))} [${lv.padEnd(5)}] ${m}`).join('\n');
  }
  function addSample(itemId, status, minAgo, inputs, extra = {}) {
    const item = cap.items[itemId]; if (!item) return;
    const r = { id: newId(), itemId, itemName: item.name, category: item.category, status, site: inputs.Site || '', target: extra.target || inputs.VMName || inputs.Cluster || '',
      requester: { ...ME }, createdAt: ago(minAgo), updatedAt: ago(Math.max(0, minAgo - 3)), inputs,
      approval: { required: item.approvalRequired, approverRoles: ['Approver', 'Admin'] }, history: [hist('Submitted', ME.name, '', minAgo)], result: null, error: null, reports: [], log: '' };
    if (item.approvalRequired && status !== 'PendingApproval') { Object.assign(r.approval, { decision: 'Approved', decidedBy: 'approver1', decidedAt: ago(minAgo - 1), comment: 'OK for the change window.' }); r.history.push(hist('Approved', 'approver1', 'OK for the change window.', minAgo - 1)); }
    if (status === 'PendingApproval') r.history[0].status = 'PendingApproval';
    if (status === 'Succeeded') {
      r.history.push(hist('Running', 'runner', 'PID 4120', minAgo - 1), hist('Succeeded', 'runner', 'Completed', Math.max(0, minAgo - 3)));
      r.result = RESULT[itemId] || { Status: 'Done (demo sample)' };
      r.reports = (REPORT[itemId] || []).map(([name, type, sizeKB]) => ({ name, type, sizeKB }));
      r.log = makeLog(itemId, item, minAgo);
    }
    reqs.push(r);
  }
  function seed() {
    addSample('vm-windows-batch', 'Succeeded', 190, { Site: 'DC1', Cluster: 'CL-APP-01', Datastore: 'DS-APP-01', Profile: 'Standard', VmList: 'VMName,CPU,MemoryGB,Portgroup,IP,PrefixLength,Gateway,ExtraDisksGB,DriveLetters\nAPP-WEB01,4,16,VL-210,10.10.210.21,24,10.10.210.1,100;50,D;L\nAPP-WEB02,2,8,VL-210,,,,,\nAPP-SQL-PRODUCTION-01,8,64,VL-220,10.10.220.15,24,10.10.220.1,100,', JoinDomain: true, ChangeTicket: 'CHG0042' }, { target: '3 VMs' });
    addSample('report-change-impact', 'Succeeded', 160, { Site: 'DC1', Cluster: 'CL-DB-01', ChangeDescription: 'MTU 9000 iSCSI', WindowMode: 'AroundChange', Hours: 24 });
    addSample('report-drs-compliance', 'Succeeded', 130, { Site: 'DC1', Cluster: 'CL-DB-01' });
    addSample('report-orphaned-vmdk', 'Succeeded', 95, { Site: 'DC1', AllSites: true, AgeThresholdDays: 90 }, { target: 'All sites' });
    addSample('vm-incident-evidence', 'Succeeded', 60, { Site: 'DC1', VMName: 'APP-SQL01', IncidentTime: '2026-10-27 03:40', MinutesBefore: 30, MinutesAfter: 30, Reference: 'INC0012345' });
    addSample('vm-troubleshoot', 'Succeeded', 35, { Site: 'DC1', VMName: 'APP-SQL01', Symptom: 'Slowness', WindowMode: 'Incident', IncidentTime: '2026-10-27 03:40', UseGuest: true, UseAria: true, AriaReport: 'd-vm-ts' });
    addSample('dc-promote', 'PendingApproval', 12, { Site: 'DC1', VMName: 'DC-NEW01', Mode: 'Promote', Domain: 'corp.example.com', InstallDns: true, ConfirmVMName: 'DC-NEW01' });
    addSample('guest-data-disks', 'PendingApproval', 5, { Site: 'DC1', VMNames: 'APP-WEB01', DriveLetters: 'D,L', DryRun: false });
  }
  const summary = (r) => ({ id: r.id, itemId: r.itemId, itemName: r.itemName, category: r.category, status: r.status, site: r.site, target: r.target, requester: r.requester, createdAt: r.createdAt, updatedAt: r.updatedAt, approvalRequired: r.approval.required });
  const view = (r) => ({ ...r, canCancel: ['PendingApproval', 'Queued'].includes(r.status), canApprove: r.status === 'PendingApproval',
    resubmit: { allowed: ['Succeeded', 'Failed', 'Rejected', 'Cancelled'].includes(r.status) && !(r.inputs && r.inputs.WaveId), reason: '', itemId: r.itemId, waveUrl: r.inputs && r.inputs.WaveId ? `#/migration/${r.inputs.WaveId}` : '' } });

  function run(r) {
    const item = cap.items[r.itemId];
    const set = (status, note, actor = 'runner') => { r.status = status; r.updatedAt = now(); r.history.push(hist(status, actor, note)); };
    set('Queued', 'Waiting for a runner', 'dispatcher');
    const lines = makeLog(r.itemId, item, 0).split('\n');
    setTimeout(() => {
      set('Running', 'PID 5512 (demo)');
      let i = 0;
      const t = setInterval(() => {
        r.log += (r.log ? '\n' : '') + lines[i++];
        if (i >= lines.length) {
          clearInterval(t);
          r.result = RESULT[r.itemId] ? { ...RESULT[r.itemId], Note: 'Demo sample result: no automation ran.' } : { Status: 'Done', Note: 'Demo: no automation ran.' };
          r.reports = (REPORT[r.itemId] || []).map(([name, type, sizeKB]) => ({ name, type, sizeKB }));
          set('Succeeded', 'Completed');
        }
      }, 700);
    }, 2500);
  }

  function visible(f, values) {
    if (!f.visibleWhen) return true;
    return String(values[f.visibleWhen.field] ?? '') === String(f.visibleWhen.equals);
  }


  /* ---------- migration waves (in memory; steps run as demo requests) ---------- */
  let MIG = null;              // { steps, items } from data/migration.json
  const waves = [];
  const MIG_SET = { enabled: true, sourceSites: ['DC1'], targetSites: ['DC2'], maxVmsPerWave: 50, dnsSuffix: 'corp.example.com', dnsServers: ['10.10.0.53'], renamePrefix: 'MIGRATED_',
    readinessMaxAgeHours: 24, restorePointMaxAgeHours: 24, credentials: { guestWindows: 'migration-guest-windows', guestLinux: 'migration-guest-linux', localAdmin: 'migration-localadmin', veeam: 'migration-veeam' },
    localAdmin: { description: 'Break-glass local admin (migration)', linuxTag: 'SSP migration break-glass', linuxSudoGroups: ['wheel', 'sudo'] },
    windows: { bootTaskName: 'SSP-Migration-RevertToDhcp', dataFolder: 'SSP-Migration', minFreeGB: 5, minFreePercent: 10 },
    linux: { diskFullPercent: 90, backupFolder: '/var/lib/ssp-migration' },
    veeam: { server: 'vbr01.corp.example.com', port: 9392, useCurrentUser: false, targetServerName: '', restoreReason: 'Migration wave {Wave}', maxConcurrentRestores: 2, pollSeconds: 15, restoreTimeoutMinutes: 720, datastoreHeadroomPercent: 5,
      jobProfile: { namePattern: 'Migration {Wave} {Date}', repository: 'REPO-01', proxyName: '', description: 'Migration backup', retentionRestorePoints: 7, backupMode: 'ForwardForever', syntheticFullDay: 'Saturday', scheduleMode: 'Daily', scheduleTime: '22:00', highPriority: false } } };
  /* Admin > Migration > Connect Veeam: a sample discovery snapshot (nothing is contacted in the demo). */
  function migVeeamView(ran) {
    const TB = 1099511627776;
    const discovery = { ok: true, supported: true, discoveredAt: ran ? now() : ago(180), durationMs: 14200, server: 'vbr01.corp.example.com', port: 9392, user: 'CORP\\svc-veeam', version: '12.3', build: '12.3.1.1139',
      license: { edition: 'EnterprisePlus', type: 'Rental', status: 'Valid', expiresAt: '2027-06-30', instancesLicensed: 250, instancesUsed: 184 },
      repositories: [{ name: 'REPO-01', type: 'LinuxHardened', scaleOut: false, extents: [], extentOf: '', host: 'repo01.corp.example.com', freeBytes: 38 * TB, totalBytes: 96 * TB, available: true },
        { name: 'SOBR-ARCHIVE', type: 'ScaleOut', scaleOut: true, extents: ['EXT-A', 'EXT-B'], extentOf: '', host: '', freeBytes: 30 * TB, totalBytes: 120 * TB, available: true },
        { name: 'EXT-A', type: 'WinLocal', scaleOut: false, extents: [], extentOf: 'SOBR-ARCHIVE', host: 'repo02.corp.example.com', freeBytes: 15 * TB, totalBytes: 60 * TB, available: true },
        { name: 'Default Backup Repository', type: 'WinLocal', scaleOut: false, extents: [], extentOf: '', host: 'vbr01.corp.example.com', freeBytes: 0.2 * TB, totalBytes: 0.5 * TB, available: true }],
      proxies: [{ name: 'PRX-DC1-01', host: 'prx01.corp.example.com', enabled: true, maxTasks: 8, transportMode: 'HotAdd' }, { name: 'PRX-DC2-01', host: 'prx02.corp.example.com', enabled: true, maxTasks: 8, transportMode: 'HotAdd' },
        { name: 'VMware Backup Proxy', host: 'vbr01.corp.example.com', enabled: false, maxTasks: 2, transportMode: 'Auto' }],
      vcenters: [{ name: 'vcenter01.corp.example.com', knownByIp: false, esxiByIp: 0, esxiHosts: [{ name: 'esx01.corp.example.com', knownByIp: false }, { name: 'esx02.corp.example.com', knownByIp: false }] },
        { name: 'vcenter02.corp.example.com', knownByIp: false, esxiByIp: 2, esxiHosts: [{ name: '10.20.0.11', knownByIp: true }, { name: '10.20.0.12', knownByIp: true }] }],
      esxiHosts: [], otherServers: { Windows: 3, Linux: 2 },
      jobs: [{ name: 'DC1 - Production daily', type: 'Backup', enabled: true, vms: 142, vcenters: ['vcenter01.corp.example.com'], lastResult: 'Success', lastRun: ago(600), repository: 'REPO-01' },
        { name: 'DC1 - SQL hourly', type: 'Backup', enabled: true, vms: 12, vcenters: ['vcenter01.corp.example.com'], lastResult: 'Warning', lastRun: ago(40), repository: 'REPO-01' },
        { name: 'Archive copy', type: 'BackupSync', enabled: true, vms: 0, vcenters: [], lastResult: 'Success', lastRun: ago(900), repository: 'SOBR-ARCHIVE' }],
      jobCount: 3, jobsTruncated: false, warnings: [], error: null, autofill: { at: ago(180), by: 'LOCAL\\admin', changes: [] } };
    const suggestions = {
      repository: { value: 'REPO-01', current: 'REPO-01', changed: false, reason: "Kept: 'REPO-01' exists in Veeam (38,912 GB free)." },
      proxyName: { value: '', current: '', changed: false, reason: '2 enabled VMware proxies (16 tasks in total): automatic selection lets Veeam balance the tasks.' },
      targetServerName: { value: '', current: '', changed: false, hostsByIp: [{ site: 'DC2', count: 2, hosts: ['10.20.0.11', '10.20.0.12'] }],
        reason: 'Veeam knows ESXi hosts of DC2 by IP address: the restore matches the chosen host by its vmkernel IP, so nothing needs to be set.' },
      sites: { rows: [{ code: 'DC1', name: 'Primary Datacenter', enabled: true, vcenter: 'vcenter01.corp.example.com', managed: true, veeamName: 'vcenter01.corp.example.com', esxiHosts: 2, esxiByIp: 0, hostsByIp: [], jobs: 2, jobVms: 154 },
        { code: 'DC2', name: 'Secondary Datacenter', enabled: true, vcenter: 'vcenter02.corp.example.com', managed: true, veeamName: 'vcenter02.corp.example.com', esxiHosts: 2, esxiByIp: 2, hostsByIp: ['10.20.0.11', '10.20.0.12'], jobs: 0, jobVms: 0 }],
        unmatchedVCenters: [], sourceSites: ['DC1'], targetSites: ['DC2'], reason: 'Sources: managed sites whose VMs are already in Veeam jobs. Targets: managed sites with no job. Confirm before saving.' },
      warnings: [] };
    return { connection: { server: MIG_SET.veeam.server, port: MIG_SET.veeam.port, useCurrentUser: false }, credential: { id: 'migration-veeam', exists: true, username: 'CORP\\svc-veeam', updatedAt: ago(4320) },
      platform: { windows: true }, discovery, suggestions, autofill: [], note: ran ? 'Demo: sample discovery, nothing is contacted or stored.' : undefined };
  }
  const MIG_FACTS = {
    preflight: { verdict: 'WARN', summary: '4 VM(s): 3 OK, 1 WARN, 0 FAIL' }, 'backup-job': { verdict: 'OK', summary: 'Job created, 4 VM(s), first run succeeded', jobName: 'Migration WAVE-DEMO 2026-11-02' },
    'local-admin': { verdict: 'OK', summary: '3 created and verified, 1 owner-managed' }
  };
  function seedWave() {
    const w = { id: 'WAVE-20261102-3A7C', name: 'Wave 1 - finance apps', status: 'Open', createdAt: ago(4300), updatedAt: ago(60), createdBy: { username: ME.username, name: ME.name }, defVersion: 1,
      notes: 'Change CHG0042 - cut-over Saturday 22:00.', vms: ['APP-WEB01', 'APP-WEB02', 'APP-SQL01', 'APP-RPT01'], target: { site: 'DC2' }, steps: {}, history: [] };
    const doneRun = (step, min, mode = 'Run') => {
      const item = MIG.items[MIG.steps.find((x) => x.id === step).item];
      const r = { id: newId(), itemId: item.id, itemName: item.name, category: item.category, status: 'Succeeded', site: 'DC2', target: `${w.name} (${w.id})`, requester: { ...ME }, createdAt: ago(min), updatedAt: ago(min - 4),
        inputs: { WaveId: w.id, Site: 'DC2', DryRun: mode === 'Validate' }, approval: { required: item.approvalRequired, approverRoles: ['Approver', 'Admin'] }, history: [hist('Succeeded', 'runner', 'Completed', min - 4)],
        result: { Verdict: MIG_FACTS[step] ? MIG_FACTS[step].verdict : 'OK', Mode: mode, Details: ['Demo sample: no automation ran.'] }, error: null, reports: [], log: makeLog(item.id, item, min) };
      reqs.push(r);
      (w.steps[step] = w.steps[step] || { runs: [] }).runs.push({ requestId: r.id, mode, at: ago(min), by: ME.username, defVersion: 1 });
      w.history.push({ ts: ago(min), actor: ME.username, action: `step:${step}`, note: `${mode} ${r.id}` });
    };
    w.history.push({ ts: ago(4300), actor: ME.username, action: 'created', note: '4 VM(s) -> DC2' });
    doneRun('preflight', 4200, 'Validate'); doneRun('preflight', 4100); doneRun('backup-job', 4000); doneRun('local-admin', 3000);
    w.steps['network-mode'] = { runs: [], skipped: { by: ME.username, at: ago(2900), reason: 'All VMs keep their static addresses (same VLANs on DC2).' } };
    w.history.push({ ts: ago(2900), actor: ME.username, action: 'skip:network-mode', note: 'All VMs keep their static addresses' });
    w.facts = MIG_FACTS;
    waves.push(w);
  }
  const ACTIVE = ['PendingApproval', 'Queued', 'Dispatched', 'Running', 'Submitted'];
  function stepState(w, s) {
    const runs = ((w.steps[s.id] || {}).runs || []).map((x) => { const r = reqs.find((q) => q.id === x.requestId) || {}; return { ...x, status: r.status || 'Missing', verdict: (r.result && r.result.Verdict) || (r.status === 'Succeeded' ? 'OK' : ''), finishedAt: r.status === 'Succeeded' ? r.updatedAt : '' }; });
    const last = runs[runs.length - 1]; const real = runs.filter((x) => x.mode === 'Run' && !['Rejected', 'Cancelled'].includes(x.status)); const lr = real[real.length - 1];
    const skipped = (w.steps[s.id] || {}).skipped || null;
    let st = 'ready';
    if (s.id === 'define') st = 'done';
    else if (last && ACTIVE.includes(last.status)) st = 'active';
    else if (lr) st = lr.status === 'Succeeded' && lr.verdict !== 'FAIL' ? (lr.verdict === 'WARN' ? 'warn' : 'done') : 'failed';
    else if (skipped) st = 'skipped';
    else if (last && last.mode === 'Validate' && last.status === 'Succeeded') st = 'validated';
    if (skipped && ['ready', 'validated', 'failed'].includes(st)) st = 'skipped';
    return { st, runs, skipped };
  }
  function waveView(w) {
    const states = {}; MIG.steps.forEach((s) => (states[s.id] = stepState(w, s)));
    const done = (id) => ['done', 'warn'].includes(states[id].st);
    const active = MIG.steps.find((s) => states[s.id].st === 'active');
    const cut = ((w.steps['final-sync'] || {}).runs || []).some((x) => x.mode === 'Run' && states['final-sync'].runs.some((r) => r.requestId === x.requestId && !['PendingApproval', 'Rejected', 'Cancelled'].includes(r.status)));
    const status = w.status === 'Open' && cut ? 'CutOver' : w.status;
    const gate = (s) => {
      if (['Completed', 'Cancelled'].includes(w.status)) return `The wave is ${w.status}.`;
      if (s.id === 'define') return status !== 'Open' ? `The wave is ${status}; the definition is frozen.` : '';
      if (active) return `Step '${active.title}' is ${states[active.id].runs.slice(-1)[0].status}; one step runs at a time.`;
      if (s.defBound && cut) return 'The cut-over has started; the preparation steps are closed.';
      if (s.id === 'fix-network') return states.restore.runs.some((x) => x.mode === 'Run') ? '' : 'Available after the restore step has run.';
      if (s.id === 'rollback') return cut ? '' : 'Available once the final sync has started (nothing to roll back before that).';
      const miss = s.requires.find((r) => !done(r));
      if (miss) { const t = MIG.steps.find((x) => x.id === miss); return `Complete '${t.title}' first (${states[miss].st}).`; }
      const fo = MIG.steps.find((o) => o.optional && !o.recovery && o.order < s.order && states[o.id].st === 'failed');
      return fo ? `Optional step '${fo.title}' failed: run it again or skip it.` : '';
    };
    const steps = MIG.steps.map((s) => { const g = gate(s); return { id: s.id, order: s.order, phase: s.phase, title: s.title, summary: s.summary, item: s.item, optional: s.optional, recovery: s.recovery,
      state: states[s.id].st, canRun: !g, reason: g, skipped: states[s.id].skipped, runs: states[s.id].runs.slice(-8), facts: (w.facts || {})[s.id] || null }; });
    const vmTable = w.vms.map((n, i) => ({ name: n, sourceSite: 'DC1', os: i === 3 ? 'linux' : 'windows', guestAccess: i !== 2, network: i === 3 ? 'static 10.10.220.31/24' : `static 10.10.210.${21 + i}/24`, preflight: i === 2 ? 'WARN' : 'OK', restore: '', validation: '' }));
    return { id: w.id, name: w.name, status, createdAt: w.createdAt, updatedAt: w.updatedAt, createdBy: w.createdBy, defVersion: w.defVersion, notes: w.notes, vms: w.vms, target: w.target,
      cutOverStarted: cut, vmTable, steps, history: w.history.slice(-30), settings: { readinessMaxAgeHours: 24, renamePrefix: 'MIGRATED_', sourceSites: ['DC1'] } };
  }
  function migrationRoute(p, method, body) {
    let m;
    if (p === '/api/migration') return json({ waves: waves.map((w) => { const v = waveView(w); return { id: w.id, name: w.name, status: v.status, vms: w.vms.length, target: w.target.site, createdAt: w.createdAt, updatedAt: w.updatedAt, createdBy: w.createdBy.username }; }),
      steps: MIG.steps.map((s) => ({ id: s.id, order: s.order, phase: s.phase, title: s.title, summary: s.summary, optional: s.optional })), targetSites: [{ code: 'DC2', name: 'Secondary Datacenter' }], sourceSites: ['DC1'], maxVmsPerWave: 50, configured: true });
    const parse = () => {
      const names = [...new Set(String(body.vms || '').split('\n').map((l) => l.replace(/#.*$/, '')).join(' ').split(/[,;\s]+/).filter(Boolean))];
      const e = {};
      if (String(body.name || '').trim().length < 3) e.name = 'The name must have 3-80 characters.';
      if (!names.length) e.vms = 'List at least one VM.';
      if (body.targetSite !== 'DC2') e.targetSite = 'Choose the site the VMs move to.';
      return { names, e };
    };
    if (p === '/api/migration/waves' && method === 'POST') {
      const { names, e } = parse(); if (Object.keys(e).length) return err(422, 'Please correct the highlighted fields.', e);
      const w = { id: `WAVE-${new Date().toISOString().slice(0, 10).replace(/-/g, '')}-${(seq++).toString(16).toUpperCase().slice(-4).padStart(4, '0')}`, name: body.name.trim(), status: 'Open', createdAt: now(), updatedAt: now(),
        createdBy: { username: ME.username, name: ME.name }, defVersion: 1, notes: body.notes || '', vms: names, target: { site: 'DC2' }, steps: {}, facts: {}, history: [{ ts: now(), actor: ME.username, action: 'created', note: `${names.length} VM(s) -> DC2` }] };
      waves.unshift(w); return json({ id: w.id });
    }
    if (!(m = p.match(/^\/api\/migration\/waves\/([^/]+)(?:\/(.*))?$/))) return err(404, 'Not available in the online demo.');
    const w = waves.find((x) => x.id === decodeURIComponent(m[1])); if (!w) return err(404, 'Wave not found.');
    const rest = m[2] || '';
    if (!rest && method === 'GET') return json(waveView(w));
    if (!rest && method === 'POST') { const { names, e } = parse(); if (Object.keys(e).length) return err(422, 'Please correct the highlighted fields.', e); Object.assign(w, { name: body.name.trim(), notes: body.notes || '', vms: names, updatedAt: now() }); return json(waveView(w)); }
    if (rest === 'close') {
      const v = waveView(w);
      if (body.status === 'Cancelled' && v.cutOverStarted) return err(409, 'The cut-over has started: roll it back (Recovery) instead of cancelling the wave.');
      if (body.status === 'Completed' && !['done', 'warn'].includes(v.steps.find((s) => s.id === 'validate').state)) return err(409, 'Run the post-migration validation successfully before completing the wave.');
      w.status = body.status; w.history.push({ ts: now(), actor: ME.username, action: body.status.toLowerCase(), note: body.comment || '' }); return json(waveView(w));
    }
    if (!(m = rest.match(/^steps\/([^/]+)(?:\/(run|skip))?$/))) return err(404, 'Not available in the online demo.');
    const s = MIG.steps.find((x) => x.id === m[1]); if (!s) return err(404, 'Unknown step.');
    if (!m[2]) {
      const presets = s.id === 'reip' ? { Changes: '# Uncomment and edit one line per adapter to change: VM;MAC;NEW-IP/PREFIX;GATEWAY;DNS1,DNS2\n# APP-WEB01 00:50:56:aa:10:21 now 10.10.210.21/24 gw 10.10.210.1 dns 10.10.0.53\n#APP-WEB01;00:50:56:aa:10:21;10.10.210.21/24;10.10.210.1;10.10.0.53' }
        : s.id === 'network-mode' ? { Changes: '# One line per VM: NAME=Keep | Freeze | DhcpAtNextBoot\nAPP-WEB01=Keep\nAPP-WEB02=Keep' } : {};
      return json({ item: MIG.items[s.item], presets, fixed: { WaveId: w.id, Site: w.target.site } });
    }
    if (m[2] === 'skip') {
      if (!s.optional || s.recovery) return err(409, `'${s.title}' cannot be skipped.`);
      w.steps[s.id] = w.steps[s.id] || { runs: [] };
      if (body.clear) delete w.steps[s.id].skipped; else w.steps[s.id].skipped = { by: ME.username, at: now(), reason: body.reason };
      w.history.push({ ts: now(), actor: ME.username, action: `${body.clear ? 'unskip' : 'skip'}:${s.id}`, note: body.reason || '' }); return json(waveView(w));
    }
    const v = waveView(w).steps.find((x) => x.id === s.id);
    if (!v.canRun) return err(409, v.reason);
    const item = MIG.items[s.item]; const values = body.inputs || {}; const errors = {};
    (item.inputs || []).forEach((f) => { if (!f.hidden && f.required && f.type !== 'boolean' && visible(f, values) && (values[f.name] === undefined || String(values[f.name]).trim() === '')) errors[f.name] = `${f.label} is required.`; });
    if (Object.keys(errors).length) return err(422, 'Please correct the highlighted fields.', errors);
    const mode = body.mode === 'Validate' ? 'Validate' : 'Run'; const appr = item.approvalRequired && mode === 'Run';
    const r = { id: newId(), itemId: item.id, itemName: item.name, category: item.category, status: appr ? 'PendingApproval' : 'Submitted', site: w.target.site, target: `${w.name} (${w.id})`, requester: { ...ME }, createdAt: now(), updatedAt: now(),
      inputs: { ...values, WaveId: w.id, Site: w.target.site, DryRun: mode === 'Validate' }, approval: { required: appr, approverRoles: ['Approver', 'Admin'] }, history: [hist(appr ? 'PendingApproval' : 'Submitted', ME.name, '')], result: null, error: null, reports: [], log: '' };
    reqs.push(r);
    (w.steps[s.id] = w.steps[s.id] || { runs: [] }).runs.push({ requestId: r.id, mode, at: now(), by: ME.username, defVersion: w.defVersion });
    delete w.steps[s.id].skipped;
    w.history.push({ ts: now(), actor: ME.username, action: `step:${s.id}`, note: `${mode} ${r.id} (${r.status})` });
    if (!appr) run(r);
    return json({ id: r.id, status: r.status });
  }

  /* ---------- vCenter / Aria Operations discovery (Admin > vCenter connections) ---------- */
  let demoSites = null;
  const sitesState = () => { if (!demoSites) demoSites = JSON.parse(JSON.stringify(cap['/api/admin/sites'].j)); return demoSites; };
  const siteCodeOf = (a) => {
    a = (a || '').trim().replace(/^https?:\/\//i, '').replace(/[:/].*$/, '');
    if (/^\d+(\.\d+){3}$/.test(a)) return 'VC' + a.split('.').pop();
    const label = a.split('.')[0], rest = label.replace(/^(vcenter|vcsa|vcs|vc)/i, '').replace(/[^A-Za-z0-9]/g, '');
    const b = (/[A-Za-z]/.test(rest) && rest.length >= 2 ? rest : /^\d+$/.test(rest) ? 'VC' + rest : label.replace(/[^A-Za-z0-9]/g, '')).toUpperCase().slice(0, 8);
    return b.length < 2 ? 'VC' + b : b;
  };
  const chg = (field, label, current, discovered, action) => ({ field, label, current, discovered, action });
  function vcSummary(vc) {
    return { ok: true, discoveredAt: now(), durationMs: 4180, vcenter: vc, version: '8.0.3 build 24322831', user: 'svc-portal@vsphere.local', certificateTrusted: false,
      datacenters: ['DC-Main'], clusters: [{ name: 'CL-MGMT-01', hosts: 3, ha: true, drs: false }, { name: 'CL-PROD-APP', hosts: 8, ha: true, drs: true }, { name: 'CL-PROD-SQL', hosts: 4, ha: true, drs: true }],
      hostVersions: ['8.0.3'], ntpServers: ['ntp1.corp.example.com', 'ntp2.corp.example.com'],
      counts: { hosts: 15, datastores: 22, datastoreClusters: 2, distributedPortgroups: 31, standardPortgroups: 2, vmFolders: 14, templates: 6, customizationSpecs: 4, contentLibraries: 1 },
      templates: [{ name: 'TPL-WIN2025-STD', guestOS: 'Microsoft Windows Server 2025 (64-bit)' }, { name: 'TPL-ALMA9', guestOS: 'AlmaLinux (64-bit)' }], warnings: [] };
  }
  function discoverRoute(p, method, body) {
    const st = sitesState();
    if (p === '/api/admin/sites' && method === 'GET') return json(st);
    if (p === '/api/admin/sites/discover') {
      if (!body.address || !body.username || !body.password) return err(422, 'Enter the vCenter address, the account and its password.');
      const vc = body.address.trim().replace(/^https?:\/\//i, '').replace(/[:/].*$/, '').toLowerCase();
      const code = (body.code || siteCodeOf(vc)).toUpperCase();
      if (!/^[A-Z0-9]{2,8}$/.test(code)) return err(422, 'Site code must be 2-8 letters/digits.');
      if (st.sites.some((s) => s.code === code || s.vcenter === vc)) return err(422, `Site ${code} already exists. Use Re-discover on its card, or choose another site code.`);
      const name = body.name || 'DC-Main', summary = vcSummary(vc);
      const site = JSON.parse(JSON.stringify(st.sites[st.sites.length - 1]));
      Object.assign(site, { code, name, enabled: true, vcenter: vc, invalidCertificateAction: 'Ignore', vmFolder: 'Portal-Provisioned', dnsDomain: 'corp.example.com', dnsServers: ['10.20.0.53', '10.20.1.53'],
        workloadClusters: { App: 'CL-PROD-APP', DB: 'CL-PROD-SQL' }, allowedClusters: ['CL-MGMT-01', 'CL-PROD-APP', 'CL-PROD-SQL'], portgroupFilter: '.*', minDatastoreFreePercent: 15,
        credential: { type: 'Vault', configured: true, username: body.username, vaultId: `vcenter-${code.toLowerCase()}`, updatedAt: now(), vault: '', secret: '' },
        lastTest: { ok: true, testedAt: now(), durationMs: 4180, vcenter: vc, version: '8.0.3 build 24322831', user: body.username, datacenters: ['DC-Main'], clusters: ['CL-MGMT-01', 'CL-PROD-APP', 'CL-PROD-SQL'], workloadClusters: { App: { cluster: 'CL-PROD-APP', found: true }, DB: { cluster: 'CL-PROD-SQL', found: true } } },
        aria: { enabled: false, endpoint: '', authSource: 'local', invalidCertificateAction: 'Ignore', useSystemProxy: false, objectUrlTemplate: '', reports: [], credential: { configured: false, username: '', updatedAt: null }, lastTest: null } });
      site.catalogValues = { ...site.catalogValues, windowsTemplate: 'TPL-WIN2025-STD', linuxTemplate: 'TPL-ALMA9', windowsCustomizationSpec: 'WIN2025-BASE', linuxCustomizationSpec: 'ALMA9-BASE' };
      summary.user = body.username;
      site.discovery = { vcenterAt: now(), ariaAt: null, fields: ['name', 'defaults.vmFolder', 'defaults.dnsDomain', 'defaults.dnsServers', 'defaults.allowedClusters'], last: summary };
      st.sites.push(site);
      return json({ ok: true, code, name, vcenter: vc, enabled: true, created: true, adopted: false, rolledBack: false, inventoryStarted: true, summary, warnings: [],
        notes: ["VM folder 'Portal-Provisioned' does not exist in vCenter: create it (the portal does not create folders) or pick an existing folder in Advanced settings."],
        changes: [chg('name', 'Display name', code, name, body.name ? 'unchanged' : 'filled'), chg('defaults.allowedClusters', 'Allowed clusters', '', 'CL-MGMT-01, CL-PROD-APP, CL-PROD-SQL', 'filled'),
          chg('defaults.workloadClusters.App', 'APP cluster', '', 'CL-PROD-APP', 'filled'), chg('defaults.workloadClusters.DB', 'DB cluster', '', 'CL-PROD-SQL', 'filled'),
          chg('defaults.vmFolder', 'VM folder', 'Portal-Provisioned', 'Portal-Provisioned', 'unchanged'), chg('defaults.dnsDomain', 'DNS domain', '', 'corp.example.com', 'filled'),
          chg('defaults.dnsServers', 'DNS servers', '', '10.20.0.53, 10.20.1.53', 'filled'), chg('defaults.portgroupFilter', 'Port group filter', '.*', '.*', 'unchanged'),
          chg('catalogValues.windowsTemplate', 'Catalog value windowsTemplate', 'TBD-TPL-WIN2025', 'TPL-WIN2025-STD', 'filled'), chg('catalogValues.windowsCustomizationSpec', 'Catalog value windowsCustomizationSpec', 'TBD-WIN2025-BASE', 'WIN2025-BASE', 'filled'),
          chg('catalogValues.linuxTemplate', 'Catalog value linuxTemplate', 'TBD-TPL-ALMALINUX', 'TPL-ALMA9', 'filled'), chg('catalogValues.linuxCustomizationSpec', 'Catalog value linuxCustomizationSpec', 'TBD-ALMALINUX-BASE', 'ALMA9-BASE', 'filled')],
        sites: st.sites });
    }
    let m = p.match(/^\/api\/admin\/sites\/([^/]+)\/discover$/);
    if (m) {
      const site = st.sites.find((s) => s.code === decodeURIComponent(m[1])); if (!site) return err(422, 'Site not found.');
      const ow = (body.overwrite || []), summary = vcSummary(site.vcenter);
      const db = ow.includes('defaults.workloadClusters.DB');
      if (db) site.workloadClusters.DB = 'CL-PROD-SQL';
      site.discovery = { ...(site.discovery || {}), vcenterAt: now(), last: summary, fields: ['defaults.allowedClusters', 'defaults.dnsDomain'] };
      return json({ ok: true, code: site.code, name: site.name, vcenter: site.vcenter, enabled: site.enabled, inventoryStarted: true, summary, notes: [], warnings: [],
        changes: [chg('defaults.allowedClusters', 'Allowed clusters', 'CL-APP-01, CL-DB-01', 'CL-MGMT-01, CL-PROD-APP, CL-PROD-SQL', 'updated'),
          chg('defaults.workloadClusters.DB', 'DB cluster', db ? 'CL-PROD-SQL' : site.workloadClusters.DB, 'CL-PROD-SQL', db ? 'overwritten' : 'kept'),
          chg('defaults.dnsDomain', 'DNS domain', site.dnsDomain, 'corp.example.com', 'unchanged'),
          chg('catalogValues.windowsTemplate', 'Catalog value windowsTemplate', 'TBD-TPL-WIN2025', 'TPL-WIN2025-STD', 'filled')],
        sites: st.sites });
    }
    m = p.match(/^\/api\/admin\/sites\/([^/]+)\/aria\/discover$/);
    if (m) {
      const site = st.sites.find((s) => s.code === decodeURIComponent(m[1])); if (!site) return err(422, 'Site not found.');
      const ep = (body.endpoint || site.aria.endpoint || '').replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
      if (!ep) return err(422, 'Enter the Aria Operations endpoint.');
      const user = body.username || site.aria.credential.username || 'admin';
      const src = /@|\\/.test(user) ? 'CORP-AD' : 'local';
      const defs = [{ id: 'd-vm-ts', name: 'Virtual Machine Troubleshooting', subject: ['VirtualMachine'] }, { id: 'd-cap', name: 'Host and Cluster Capacity', subject: ['ClusterComputeResource'] }, { id: 'd-idle', name: 'Idle VMs', subject: ['VirtualMachine'] }];
      Object.assign(site.aria, { enabled: true, endpoint: ep, authSource: src, invalidCertificateAction: 'Ignore', reports: defs, credential: { configured: true, username: user, updatedAt: now() },
        lastTest: { ok: true, testedAt: now(), durationMs: 812, endpoint: ep, version: 'VCF Operations 9.0.1', user, virtualMachines: 1284, reportDefinitions: defs.concat([{ id: 'd-ds', name: 'Datastore Inventory', subject: ['Datastore'] }]), error: null } });
      return json({ ok: true, code: site.code, endpoint: ep, version: 'VCF Operations 9.0.1', user, certificateTrusted: false, authSources: [{ name: 'CORP-AD', type: 'ACTIVE_DIRECTORY' }], authSource: src,
        authSourceReason: src === 'local' ? 'The account has no domain part: local account.' : 'Source \'CORP-AD\' matches the domain corp.example.com.', virtualMachines: 1284, reportDefinitions: 4, proposedReports: defs, enabled: true,
        warnings: [`The certificate of ${ep} is not trusted by the portal server: certificate validation set to Ignore. Import the issuing CA on the portal server and set it to Fail.`],
        changes: [chg('aria.authSource', 'Aria auth source', 'local', src, src === 'local' ? 'unchanged' : 'filled'), chg('aria.invalidCertificateAction', 'Aria certificate validation', 'Ignore', 'Ignore', 'unchanged'),
          chg('aria.reports', 'Aria report definitions offered', '', defs.map((d) => d.name).join(', '), 'filled')], discoveredAt: now(), sites: st.sites });
    }
    return null;
  }

  /* ---------- router ---------- */
  async function handle(path, method, body) {
    await ready;
    const [p, qs] = path.split('?');
    const q = new URLSearchParams(qs || '');
    let m;
    if (p === '/api/branding') return json(cap.branding);
    if (p === '/api/me') {
      const me = JSON.parse(JSON.stringify(cap.me));
      me.session.expiresAt = new Date(Date.now() + 8 * 3600000).toISOString(); me.session.idleTimeoutMinutes = 600; me.session.reauthValidUntil = new Date(Date.now() + 3600000).toISOString();
      me.sites = [{ code: 'DC1', name: 'Primary Datacenter' }, { code: 'DC2', name: 'Secondary Datacenter' }];
      me.features = { ...(me.features || {}), migration: true };
      if (!(me.permissions || []).includes('portal.manage')) me.permissions = [...(me.permissions || []), 'portal.manage'];
      return json(me);
    }
    if (p.startsWith('/api/session/') || p === '/api/me/password') return json({ ok: true });
    if (p === '/api/me/mfa/begin' || p === '/api/me/mfa/confirm') return err(422, 'Demo: MFA enrollment is not available here.');
    if (p === '/api/catalog') return json(cap['/api/catalog'].j);
    if ((m = p.match(/^\/api\/catalog\/([^/]+)\/options\/([^/]+)$/))) {
      const item = cap.items[decodeURIComponent(m[1])];
      await new Promise((r) => setTimeout(r, 120));
      return json({ options: lookup(item, decodeURIComponent(m[2]), (body && body.values) || {}) });
    }
    if ((m = p.match(/^\/api\/catalog\/([^/]+)$/))) { const it = cap.items[decodeURIComponent(m[1])]; return it ? json(it) : err(404, 'Catalog item not found.'); }
    if (p === '/api/requests' && method === 'POST') {
      const item = cap.items[body.itemId]; const values = body.inputs || {};
      const errors = {};
      (item.inputs || []).forEach((f) => { if (f.required && f.type !== 'boolean' && visible(f, values) && (values[f.name] === undefined || String(values[f.name]).trim() === '')) errors[f.name] = `${f.label} is required.`; });
      if (Object.keys(errors).length) return err(422, 'Please correct the highlighted fields.', errors);
      const inputs = {}; (item.inputs || []).forEach((f) => { if (visible(f, values) && values[f.name] !== undefined && values[f.name] !== '') inputs[f.name] = values[f.name]; });
      const r = { id: newId(), itemId: item.id, itemName: item.name, category: item.category, status: item.approvalRequired ? 'PendingApproval' : 'Submitted', site: inputs.Site || '', target: inputs.VMName || inputs.Cluster || inputs.VMNames || '',
        requester: { ...ME }, createdAt: now(), updatedAt: now(), inputs, approval: { required: item.approvalRequired, approverRoles: ['Approver', 'Admin'] },
        history: [hist(item.approvalRequired ? 'PendingApproval' : 'Submitted', ME.name, '')], result: null, error: null, reports: [], log: '' };
      reqs.push(r);
      if (!item.approvalRequired) run(r);
      return json({ id: r.id, status: r.status });
    }
    if (p === '/api/requests') {
      const scope = q.get('scope') || 'mine';
      const list = reqs.filter((r) => scope !== 'approvals' || r.status === 'PendingApproval').slice().sort((a, b) => b.createdAt.localeCompare(a.createdAt));
      return json({ requests: list.map(summary) });
    }
    if ((m = p.match(/^\/api\/requests\/([^/]+)\/resubmit$/)) && method === 'POST') {
      const src = reqs.find((x) => x.id === m[1]); const item = src && cap.items[src.itemId];
      if (!item) return err(404, 'Request not found.');
      const appr = item.approvalRequired;
      const r = { ...JSON.parse(JSON.stringify(src)), id: newId(), status: appr ? 'PendingApproval' : 'Submitted', requester: { ...ME }, createdAt: now(), updatedAt: now(),
        approval: { required: appr, approverRoles: ['Approver', 'Admin'] }, history: [hist(appr ? 'PendingApproval' : 'Submitted', ME.name, `Launched again from ${src.id}`)],
        result: null, error: null, reports: [], log: '', resubmittedFrom: { id: src.id, status: src.status, edited: false }, resubmittedAs: undefined };
      reqs.push(r); (src.resubmittedAs = src.resubmittedAs || []).push({ id: r.id, by: ME.username, at: now(), edited: false });
      if (!appr) run(r);
      return json({ id: r.id, status: r.status });
    }
    if ((m = p.match(/^\/api\/requests\/([^/]+)\/log$/))) { const r = reqs.find((x) => x.id === m[1]); return json({ status: r.status, log: r.log }); }
    if ((m = p.match(/^\/api\/requests\/([^/]+)\/(approve|reject|cancel)$/))) {
      const r = reqs.find((x) => x.id === m[1]);
      if (m[2] === 'approve') { Object.assign(r.approval, { decision: 'Approved', decidedBy: ME.name, decidedAt: now(), comment: body.comment || '' }); r.history.push(hist('Approved', ME.name, body.comment || '')); run(r); }
      else if (m[2] === 'reject') { Object.assign(r.approval, { decision: 'Rejected', decidedBy: ME.name, decidedAt: now(), comment: body.comment }); r.status = 'Rejected'; r.history.push(hist('Rejected', ME.name, body.comment)); }
      else { r.status = 'Cancelled'; r.history.push(hist('Cancelled', ME.name, '')); }
      return json({ id: r.id, status: r.status });
    }
    if ((m = p.match(/^\/api\/requests\/([^/]+)$/))) { const r = reqs.find((x) => x.id === m[1]); return r ? json(view(r)) : err(404, 'Request not found.'); }
    if (p === '/api/storage/scan') return json({ running: false, cooldownSeconds: 0, lastRescanAt: ago(240), lastRescanBy: 'LOCAL\\admin', state: 'Done', devices: 1 });
    if (p === '/api/storage/rescan') return json({ started: true });
    if (p.startsWith('/api/migration')) return migrationRoute(p, method, body || {});
    if (p === '/api/admin/migration') return json({ settings: MIG_SET, sites: [{ code: 'DC1', name: 'Primary Datacenter', enabled: true }, { code: 'DC2', name: 'Secondary Datacenter', enabled: true }], note: method === 'POST' ? 'Demo: nothing is stored.' : undefined });
    if (p.startsWith('/api/admin/migration/veeam')) return json(migVeeamView(p !== '/api/admin/migration/veeam'));
    if (p === '/api/admin/portal') return json({ version: '1.5.0', host: 'portal01', pid: 4120, startedAt: ago(2880), uptimeMinutes: 2880, mode: 'ScheduledTask', powershell: '7.4.6', runningJobs: [], queuedJobs: 0,
      startCommand: 'Start-ScheduledTask -TaskName SelfServicePortal', jobsSurviveRestart: true, port: 8443, basePath: '', configuredBasePath: '' });
    if (p.startsWith('/api/admin/portal/')) return err(409, 'Demo: the online demo cannot be restarted, stopped or moved to a secret path.');
    if (p === '/api/admin/settings/favicon') return err(409, 'Demo: uploads are not stored in the online demo.');
    if (p.startsWith('/api/admin/')) {
      const dr = discoverRoute(p, method, body || {}); if (dr) return dr;
      if (method === 'GET' && cap[path]) return json(cap[path].j);
      if (p.match(/\/aria\/test$/)) { const sv = cap['/api/admin/sites'].j; return json(sv.sites[0].aria.lastTest); }
      if (p.match(/\/test$/)) return json({ ok: true, testedAt: now(), durationMs: 640, vcenter: 'vcenter01.corp.example.com', version: '8.0.3 build 24022515', user: 'svc-portal@vsphere.local', datacenters: ['DC-MAIN'], clusters: ['CL-APP-01', 'CL-DB-01'], workloadClusters: { App: { cluster: 'CL-APP-01', found: true }, DB: { cluster: 'CL-DB-01', found: true } } });
      if (p === '/api/admin/sites') return json({ saved: true, sites: sitesState().sites });
      if (p === '/api/admin/settings') return json(cap['/api/admin/settings'].j);
      if (p === '/api/admin/inventory/refresh') return json({ started: [] });
      if (method === 'GET') return json({});
      return json({ saved: true, note: 'Demo: nothing is stored.' });
    }
    return err(404, 'Not available in the online demo.');
  }

  window.fetch = async (input, init = {}) => {
    let url = typeof input === 'string' ? input : input.url;
    if (url.startsWith('api/') || url.startsWith('brand/')) url = '/' + url;   // the UI uses URLs relative to <base href>
    if (!url.startsWith('/api/')) return realFetch(input, init);
    let body = null; try { body = init.body ? JSON.parse(init.body) : null; } catch { body = null; }
    try { return await handle(url, (init.method || 'GET').toUpperCase(), body); }
    catch (e) { return err(500, `Demo: ${e.message}`); }
  };
  const ready = loadCap().then((c) => {
    cap = c;
    c.items = {}; c.me = c['/api/me'].j;
    Object.keys(c).forEach((k) => { const mm = k.match(/^\/api\/catalog\/([^/]+)$/); if (mm) c.items[mm[1]] = c[k].j; });
    return Promise.all([realFetch('data/branding.json').then((r) => r.json()), realFetch('data/migration.json').then((r) => r.json())])
      .then(([b, mg]) => { c.branding = b; MIG = mg; Object.assign(c.items, mg.items); seed(); seedWave(); });
  });

  /* ---------- reports open in a viewer inside the page ---------- */
  window.labSignOut = () => window.Portal && window.Portal.toast('Demo: sign-out is disabled.');
  document.addEventListener('click', async (e) => {
    const a = e.target.closest('a[data-lab-report]'); if (!a) return;
    e.preventDefault();
    const name = a.dataset.labReport;
    if (!/\.html$/.test(name)) { window.Portal.toast(`Demo: ${name} is listed as an example; downloads are not available here.`, 4500); return; }
    const html = await (await realFetch('reports/' + name)).text();
    const box = document.createElement('div'); box.className = 'lab-viewer';
    box.innerHTML = `<div class="lab-viewer-bar"><b>${name}</b><span class="muted">sample report from the offline handler tests</span><button class="btn btn-sm" type="button" id="labClose">Close</button></div><iframe title="${name}" sandbox=""></iframe>`;
    document.body.appendChild(box);
    box.querySelector('iframe').srcdoc = html;
    box.querySelector('#labClose').addEventListener('click', () => box.remove());
    box.addEventListener('keydown', (ev) => { if (ev.key === 'Escape') box.remove(); });
    box.querySelector('#labClose').focus();
  });
  window.addEventListener('hashchange', () => document.querySelectorAll('.lab-viewer').forEach((v) => v.remove()));
})();
