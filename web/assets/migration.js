/* Self-Service Portal - Migration waves
   #/migration                       waves (list + new wave)
   #/migration/<wave>                the wave: ordered steps with their state, VMs, history
   #/migration/<wave>/step/<step>    form of one step: Validate only (dry run) or Run
   Admin > Migration (adminTab)      operations.migration settings
   Every step is a catalog item run as a normal request (approval, job log, report, audit). The portal decides which
   step may run (gating); the page only shows why a step is locked. */
(() => {
  'use strict';
  const P = () => window.Portal;
  const esc = (v) => P().esc(v);
  const PHASES = ['Plan', 'Prepare', 'Cut-over', 'Validation', 'Clean-up', 'Recovery'];
  const STATE = {
    done: ['Done', 'st-Succeeded'], warn: ['Done (warnings)', 'st-PendingApproval'], failed: ['Failed', 'st-Failed'], active: ['In progress', 'st-Running'],
    ready: ['Ready', 'st-Queued'], locked: ['Locked', 'st-Cancelled'], validated: ['Validated (dry run)', 'st-Running'], skipped: ['Skipped', 'st-Cancelled']
  };
  const WAVE = { Open: 'st-Queued', CutOver: 'st-Running', Completed: 'st-Succeeded', Cancelled: 'st-Cancelled', RolledBack: 'st-Failed' };
  const statePill = (s) => { const [l, c] = STATE[s] || [s, 'st-Queued']; return `<span class="pill ${c}">${esc(l)}</span>`; };
  const wavePill = (s) => `<span class="pill ${WAVE[s] || 'st-Queued'}">${esc(s === 'CutOver' ? 'Cut-over' : s === 'RolledBack' ? 'Rolled back' : s)}</span>`;
  const verdictTag = (v) => (v ? `<span class="tag ${v === 'OK' ? 'tag-auto' : v === 'WARN' ? 'tag-approval' : 'tag-err'}">${esc(v)}</span>` : '');
  const reqLink = (id) => `<a class="mono" href="#/requests/${esc(id)}">${esc(id)}</a>`;
  const fieldErr = (id, msg) => { const w = document.getElementById(id); if (!w) return; w.classList.toggle('invalid', !!msg); const e = w.querySelector('.err'); if (e) e.textContent = msg || ''; };
  const grow = (root) => root.querySelectorAll('textarea').forEach((t) => { const n = (t.value.match(/\n/g) || []).length + 2; if (n > 3) { t.rows = Math.min(n, 18); t.classList.add('mono'); } });

  async function view(app, args) {
    const [waveId, kind, stepId] = args || [];
    if (!waveId) return list(app);
    if (kind === 'step' && stepId) return stepForm(app, waveId, stepId);
    return wave(app, waveId);
  }

  /* ---------------- waves ---------------- */
  async function list(app) {
    const d = await P().api('api/migration');
    const waves = d.waves || [];
    app.innerHTML = `
      <div class="page-head"><div><h1>Migration</h1><p>Waves of VMs moved to another site with Veeam Backup &amp; Replication. Each wave runs its steps in order; a step opens when the previous one passed.</p></div>
        <button class="btn btn-primary" id="newWave">New wave</button></div>
      ${d.configured ? '' : '<div class="alert alert-warn">The migration settings are incomplete (source sites, Veeam server): an administrator completes them in Admin &gt; Migration.</div>'}
      <div id="newWaveHost"></div>
      <div class="card table-wrap">${waves.length ? `
        <table><thead><tr><th>Wave</th><th>Status</th><th>VMs</th><th>Target site</th><th>Created by</th><th>Updated</th></tr></thead>
        <tbody>${waves.map((w) => `<tr class="click" data-id="${esc(w.id)}"><td><b>${esc(w.name)}</b><div class="muted mono small">${esc(w.id)}</div></td>
          <td>${wavePill(w.status)}</td><td>${esc(w.vms)}</td><td>${esc(w.target)}</td><td>${esc(w.createdBy)}</td><td>${esc(P().fmtDate(w.updatedAt))}</td></tr>`).join('')}</tbody></table>`
        : '<div class="empty">No waves yet. Create one with the VMs that move together.</div>'}</div>
      <section class="card card-pad mig-steps-ref"><h2 class="section-title">Steps of a wave</h2>
        <ol class="steps">${(d.steps || []).filter((s) => s.order < 90).map((s) => `<li><b>${esc(s.title)}</b>${s.optional ? ' <span class="tag">optional</span>' : ''} <span class="muted">- ${esc(s.summary)}</span></li>`).join('')}</ol>
        <p class="muted small">Recovery (any time after the restore / the cut-over): fix port groups, roll back. Tool: <a href="#/item/migration-local-admin-sweep">break-glass account sweep</a> (whole site or cluster, outside any wave).</p></section>`;
    app.querySelectorAll('tr.click').forEach((tr) => tr.addEventListener('click', () => (location.hash = `#/migration/${tr.dataset.id}`)));
    document.getElementById('newWave').addEventListener('click', () => definitionForm(document.getElementById('newWaveHost'), d, null));
  }

  function definitionForm(hostEl, meta, w) {
    const targets = meta.targetSites || [];
    hostEl.innerHTML = `
      <section class="card card-pad stack mig-def">
        <h2 class="section-title">${w ? 'Edit the wave' : 'New wave'}</h2>
        <div id="defAlert"></div>
        ${w && w.steps.some((s) => s.id === 'preflight' && s.runs.length) ? '<div class="alert alert-info">Changing the VM list or the target site re-opens the preparation: the pre-flight and the steps after it must run again.</div>' : ''}
        <div class="fields">
          <div class="field" id="w_def_name"><label for="def_name">Name<span class="req">*</span></label><input id="def_name" type="text" maxlength="80" value="${esc(w ? w.name : '')}" placeholder="e.g. Wave 3 - finance apps"><div class="err"></div></div>
          <div class="field" id="w_def_target"><label for="def_target">Target site<span class="req">*</span></label>
            <select id="def_target"><option value="">Select...</option>${targets.map((t) => `<option value="${esc(t.code)}" ${w && w.target.site === t.code ? 'selected' : ''}>${esc(t.code)} - ${esc(t.name)}</option>`).join('')}</select>
            <div class="help">Source sites searched for the VMs: ${esc((meta.sourceSites || []).join(', ') || 'none configured')}.</div><div class="err"></div></div>
          <div class="field wide" id="w_def_vms"><label for="def_vms">VMs<span class="req">*</span></label><textarea id="def_vms" rows="8" class="mono" placeholder="One VM name per line (or separated by , ;)&#10;# comments are ignored">${esc(w ? w.vms.join('\n') : '')}</textarea>
            <div class="help">Exact vCenter names, at most ${esc(meta.maxVmsPerWave || 50)} per wave. A VM can be in one open wave only.</div><div class="err"></div></div>
          <div class="field wide" id="w_def_notes"><label for="def_notes">Notes</label><textarea id="def_notes" rows="2" maxlength="2000">${esc(w ? w.notes : '')}</textarea><div class="err"></div></div>
        </div>
        <div class="row-actions"><button class="btn btn-primary" id="defSave">${w ? 'Save' : 'Create wave'}</button> <button class="btn" id="defCancel">Cancel</button></div>
      </section>`;
    document.getElementById('defCancel').addEventListener('click', () => { hostEl.innerHTML = ''; });
    document.getElementById('defSave').addEventListener('click', async (ev) => {
      const btn = ev.currentTarget; btn.disabled = true;
      ['name', 'target', 'vms', 'notes'].forEach((k) => fieldErr(`w_def_${k}`, ''));
      document.getElementById('defAlert').innerHTML = '';
      const body = { name: document.getElementById('def_name').value, targetSite: document.getElementById('def_target').value, vms: document.getElementById('def_vms').value, notes: document.getElementById('def_notes').value };
      try {
        const res = await P().api(w ? `api/migration/waves/${encodeURIComponent(w.id)}` : 'api/migration/waves', { method: 'POST', body });
        P().toast(w ? 'Wave saved.' : `Wave ${res.id} created.`);
        if (w) P().route(); else location.hash = `#/migration/${res.id}`;
      } catch (e) {
        document.getElementById('defAlert').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`;
        const map = { name: 'name', targetSite: 'target', vms: 'vms', notes: 'notes' };
        if (e.fields) Object.entries(e.fields).forEach(([k, m]) => fieldErr(`w_def_${map[k] || k}`, m));
        btn.disabled = false;
      }
    });
  }

  /* ---------------- one wave ---------------- */
  async function wave(app, id) {
    const [w, meta] = await Promise.all([P().api(`api/migration/waves/${encodeURIComponent(id)}`), P().api('api/migration')]);
    const def = w.steps.find((s) => s.id === 'define');
    const open = !['Completed', 'Cancelled', 'RolledBack'].includes(w.status);
    const byPhase = PHASES.map((ph) => [ph, w.steps.filter((s) => s.phase === ph && s.id !== 'define')]).filter(([, l]) => l.length);
    const stepRow = (s) => {
      const st = !s.canRun && s.state === 'ready' ? 'locked' : s.state;
      const runs = s.runs.slice(-3).reverse().map((r) => `<div class="small">${reqLink(r.requestId)} <span class="muted">${esc(r.mode === 'Validate' ? 'validate only' : 'run')}</span> ${P().pill(r.status)} ${verdictTag(r.verdict)} <span class="muted">${esc(P().fmtDate(r.finishedAt || r.at))} &middot; ${esc(r.by)}</span></div>`).join('');
      const actions = s.item ? `<a class="btn btn-sm ${s.canRun ? 'btn-primary' : ''}" href="#/migration/${esc(w.id)}/step/${esc(s.id)}">${s.canRun ? 'Open' : 'View'}</a>` : '';
      return `<li class="mig-step st-${esc(st)}">
        <div class="mig-num">${s.order < 90 ? esc(s.order) : '&#x21ba;'}</div>
        <div class="mig-body">
          <div class="mig-title"><b>${esc(s.title)}</b> ${statePill(st)} ${s.facts && s.facts.verdict ? verdictTag(s.facts.verdict) : ''}</div>
          <div class="muted small">${esc(s.summary)}</div>
          ${s.facts && s.facts.summary ? `<div class="small">${esc(s.facts.summary)}${s.facts.jobName ? ` &middot; job <b>${esc(s.facts.jobName)}</b>` : ''}</div>` : ''}
          ${s.skipped ? `<div class="small muted">Skipped by ${esc(s.skipped.by)}: ${esc(s.skipped.reason)}</div>` : ''}
          ${!s.canRun && s.reason && open ? `<div class="small mig-reason">${esc(s.reason)}</div>` : ''}
          ${runs ? `<div class="mig-runs">${runs}</div>` : ''}
        </div>
        <div class="mig-act">${actions}</div>
      </li>`;
    };
    app.innerHTML = `
      <a class="back" href="#/migration">&larr; Waves</a>
      <div class="page-head"><div><h1>${esc(w.name)} ${wavePill(w.status)}</h1>
        <p><span class="mono">${esc(w.id)}</span> &middot; ${esc(w.vms.length)} VM(s) &rarr; <b>${esc(w.target.site)}</b> &middot; created by ${esc(w.createdBy.username)} ${esc(P().fmtDate(w.createdAt))}</p></div>
        <div class="row-actions">
          ${def && def.canRun ? '<button class="btn" id="editDef">Edit VMs / target</button>' : ''}
          ${open && !w.cutOverStarted ? '<button class="btn btn-danger" id="cancelWave">Cancel wave</button>' : ''}
          ${open ? '<button class="btn btn-ok" id="completeWave">Complete wave</button>' : ''}
          <button class="btn" id="refreshWave">Refresh</button></div></div>
      ${w.notes ? `<div class="alert alert-info">${esc(w.notes)}</div>` : ''}
      <div id="defHost"></div>
      <div class="two-col">
        <div class="stack">${byPhase.map(([ph, l]) => `<section class="card card-pad"><h2 class="section-title">${esc(ph)}</h2><ol class="mig-list">${l.map(stepRow).join('')}</ol></section>`).join('')}</div>
        <aside class="aside stack">
          <section class="card card-pad"><h2 class="section-title">History</h2>
            <ul class="steps-result">${w.history.slice().reverse().map((h) => `<li><span class="muted small">${esc(P().fmtDate(h.ts))}</span> <b>${esc(h.actor)}</b> ${esc(h.action)} <span class="muted">${esc(h.note || '')}</span></li>`).join('')}</ul></section>
        </aside>
      </div>
          <section class="card card-pad mig-vms"><h2 class="section-title">VMs</h2>
            <div class="table-wrap"><table class="compact"><thead><tr><th>VM</th><th>Source</th><th>OS</th><th>Network</th><th>Checks</th></tr></thead>
            <tbody>${w.vmTable.map((v) => `<tr><td class="mono">${esc(v.name)}${v.guestAccess ? '' : ' <span class="tag" title="no guest login: owner-managed">owner</span>'}</td><td>${esc(v.sourceSite || '-')}</td><td>${esc(v.os || '-')}</td><td class="small">${esc(v.network || '-')}</td>
              <td class="small">${[v.preflight && `pre-flight ${v.preflight}`, v.restore && `restore ${v.restore}`, v.validation && `validation ${v.validation}`].filter(Boolean).map(esc).join('<br>') || '-'}</td></tr>`).join('')}</tbody></table></div></section>`;
    document.getElementById('refreshWave').addEventListener('click', () => P().route());
    const ed = document.getElementById('editDef');
    if (ed) ed.addEventListener('click', () => definitionForm(document.getElementById('defHost'), meta, w));
    const close = async (status) => {
      const label = status === 'Completed' ? 'Complete the wave' : 'Cancel the wave';
      const m = P().modal(`<h2>${label}</h2><p class="muted">${status === 'Completed' ? 'Needs a successful post-migration validation. If the break-glass accounts were not removed by step 12, say why.' : 'Possible only before the cut-over. Nothing is changed in vCenter or Veeam.'}</p>
        <div class="field wide"><label for="closeComment">Comment</label><textarea id="closeComment" rows="3"></textarea></div><div id="closeErr"></div>
        <div class="row-actions"><button class="btn ${status === 'Completed' ? 'btn-ok' : 'btn-danger'}" id="closeGo">${label}</button> <button class="btn" id="closeBack">Back</button></div>`);
      m.el.querySelector('#closeBack').addEventListener('click', () => m.close());
      m.el.querySelector('#closeGo').addEventListener('click', async () => {
        try { await P().api(`api/migration/waves/${encodeURIComponent(w.id)}/close`, { method: 'POST', body: { status, comment: m.el.querySelector('#closeComment').value } }); m.close(); P().toast(`Wave ${status.toLowerCase()}.`); P().route(); }
        catch (e) { m.el.querySelector('#closeErr').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; }
      });
    };
    const cw = document.getElementById('cancelWave'); if (cw) cw.addEventListener('click', () => close('Cancelled'));
    const cp = document.getElementById('completeWave'); if (cp) cp.addEventListener('click', () => close('Completed'));
    // While a step is queued / running: refresh in the background (stops when the user navigates away).
    if (w.steps.some((s) => s.state === 'active')) {
      const sig = JSON.stringify(w.steps.map((s) => [s.state, s.runs.map((r) => r.status)]));
      P().state.timer = setInterval(async () => {
        try {
          const n = await P().api(`api/migration/waves/${encodeURIComponent(w.id)}`, { background: true });
          if (JSON.stringify(n.steps.map((s) => [s.state, s.runs.map((r) => r.status)])) !== sig && !document.querySelector('.mig-def')) P().route();
        } catch { /* next tick */ }
      }, 10000);
    }
  }

  /* ---------------- one step ---------------- */
  async function stepForm(app, waveId, stepId) {
    const [w, f] = await Promise.all([P().api(`api/migration/waves/${encodeURIComponent(waveId)}`), P().api(`api/migration/waves/${encodeURIComponent(waveId)}/steps/${encodeURIComponent(stepId)}`)]);
    const s = w.steps.find((x) => x.id === stepId);
    const item = f.item;
    const st = !s.canRun && s.state === 'ready' ? 'locked' : s.state;
    app.innerHTML = `
      <a class="back" href="#/migration/${esc(w.id)}">&larr; ${esc(w.name)}</a>
      <div class="page-head"><div><h1>${s.order < 90 ? `${esc(s.order)}. ` : ''}${esc(s.title)} ${statePill(st)}</h1><p>${esc(s.summary)}</p></div></div>
      ${!s.canRun ? `<div class="alert alert-warn">${esc(s.reason || 'This step cannot run now.')}</div>` : ''}
      <div class="two-col">
        <form id="reqForm" novalidate><div id="formAlert"></div>${P().itemFormHtml(item, f.presets || {}) || '<section class="card card-pad muted">This step has no options: everything comes from the wave.</section>'}</form>
        <aside class="aside card card-pad stack">
          <div><h2 class="section-title">What it does</h2><p style="margin:0">${esc(item.description || item.summary)}</p></div>
          <dl class="kv">
            <dt>Wave</dt><dd>${esc(w.name)}<div class="mono small muted">${esc(w.id)}</div></dd>
            <dt>Target site</dt><dd>${esc(w.target.site)}</dd>
            <dt>VMs</dt><dd>${esc(w.vms.length)}</dd>
            <dt>Duration</dt><dd>${esc(item.estimatedDuration || '-')}</dd>
            <dt>Approval</dt><dd>${item.approvalRequired ? '<span class="tag tag-approval">Required to run</span>' : '<span class="tag tag-auto">Not required</span>'}</dd>
          </dl>
          <button class="btn mig-wide" id="validateBtn" type="button" ${s.canRun ? '' : 'disabled'} title="Every check of the step, nothing is changed">Validate only</button>
          <button class="btn btn-primary mig-wide" id="runBtn" type="button" ${s.canRun ? '' : 'disabled'}>${item.approvalRequired ? 'Run (submit for approval)' : 'Run'}</button>
          ${s.optional && !s.recovery ? `<hr><div class="small muted">Not needed for this wave?</div>${s.skipped ? '<button class="btn btn-sm" id="unskipBtn" type="button">Undo skip</button>' : '<button class="btn btn-sm" id="skipBtn" type="button">Skip this step</button>'}` : ''}
          ${s.runs.length ? `<div><h2 class="section-title">Runs</h2>${s.runs.slice().reverse().map((r) => `<div class="small">${reqLink(r.requestId)} ${esc(r.mode === 'Validate' ? 'validate' : 'run')} ${P().pill(r.status)} ${verdictTag(r.verdict)}</div>`).join('')}</div>` : ''}
        </aside>
      </div>`;
    grow(app);
    const form = await P().bindItemForm(item, { fixed: f.fixed || {}, presets: f.presets || {} });
    const submit = async (mode, btn) => {
      btn.disabled = true; form.clearErrors(); document.getElementById('formAlert').innerHTML = '';
      try {
        const res = await P().api(`api/migration/waves/${encodeURIComponent(w.id)}/steps/${encodeURIComponent(stepId)}/run`, { method: 'POST', body: { mode, inputs: form.readValues() } });
        P().toast(`${mode === 'Validate' ? 'Validation' : 'Run'} ${res.id} submitted (${P().STATUS_LABEL[res.status] || res.status}).`);
        location.hash = `#/requests/${res.id}`;
      } catch (e) {
        document.getElementById('formAlert').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`;
        form.showErrors(e.fields);
        btn.disabled = false;
      }
    };
    document.getElementById('validateBtn').addEventListener('click', (ev) => submit('Validate', ev.currentTarget));
    document.getElementById('runBtn').addEventListener('click', (ev) => submit('Run', ev.currentTarget));
    const skip = async (clear) => {
      let reason = '';
      if (!clear) { reason = window.prompt('Why is this step not needed for this wave?') || ''; if (!reason.trim()) return; }
      try { await P().api(`api/migration/waves/${encodeURIComponent(w.id)}/steps/${encodeURIComponent(stepId)}/skip`, { method: 'POST', body: { reason, clear } }); P().toast(clear ? 'Skip undone.' : 'Step skipped.'); location.hash = `#/migration/${w.id}`; }
      catch (e) { document.getElementById('formAlert').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; }
    };
    const sk = document.getElementById('skipBtn'); if (sk) sk.addEventListener('click', () => skip(false));
    const us = document.getElementById('unskipBtn'); if (us) us.addEventListener('click', () => skip(true));
  }

  /* ---------------- Admin > Migration ---------------- */
  const fmtBytes = (b) => (b === null || b === undefined ? '-' : b >= 1099511627776 ? `${(b / 1099511627776).toFixed(1)} TB` : `${Math.round(b / 1073741824)} GB`);
  const RESULT = { Success: 'tag-auto', Warning: 'tag-approval', Failed: 'tag-err' };

  /* What the Veeam discovery found + what it suggests (data from GET /api/admin/migration/veeam). */
  function veeamSummary(v) {
    const d = v.discovery; const sg = v.suggestions;
    if (!d) return '<p class="muted">Not discovered yet: connect Veeam Backup &amp; Replication above.</p>';
    if (!d.ok) return `<div class="alert ${d.supported === false ? 'alert-info' : 'alert-err'}">${esc(d.error || 'The discovery failed.')}</div><p class="muted small">Attempted ${esc(P().fmtDate(d.discoveredAt))}.</p>`;
    const lic = d.license ? [d.license.edition, d.license.type, d.license.status, d.license.expiresAt && `expires ${d.license.expiresAt}`,
      d.license.instancesLicensed != null && `${d.license.instancesUsed ?? '?'} / ${d.license.instancesLicensed} instances`].filter(Boolean).join(' · ') : '';
    const chosenRepo = sg && sg.repository.value; const chosenProxy = sg && sg.proxyName.value;
    const repos = (d.repositories || []).slice().sort((a, b) => (b.freeBytes || 0) - (a.freeBytes || 0));
    const sites = sg ? sg.sites : { rows: [], unmatchedVCenters: [] };
    const jobs = d.jobs || [];
    const changes = (d.autofill && d.autofill.changes) || [];
    const sugLine = (label, s) => `<li><b>${label}:</b> ${s.value ? `<span class="mono">${esc(s.value)}</span>` : '<i>automatic / empty</i>'}${s.changed ? ' <span class="tag tag-approval">differs from the saved value</span>' : ''} <span class="muted">${esc(s.reason)}</span></li>`;
    return `
      ${d.lastAttempt ? `<div class="alert alert-warn">The last discovery (${esc(P().fmtDate(d.lastAttempt.at))}) failed: ${esc(d.lastAttempt.error)} Showing the discovery of ${esc(P().fmtDate(d.discoveredAt))}.</div>` : ''}
      ${changes.length ? `<div class="alert alert-info"><b>Filled automatically:</b><ul>${changes.map((c) => `<li><span class="mono">${esc(c.setting)}</span>: ${esc(c.from || '(empty)')} &rarr; <b>${esc(c.to || '(automatic)')}</b> <span class="muted">${esc(c.reason)}</span></li>`).join('')}</ul></div>` : ''}
      <dl class="kv">
        <dt>Server</dt><dd class="mono">${esc(d.server)}${d.port ? `:${esc(d.port)}` : ''}</dd>
        <dt>Version</dt><dd>${esc(d.version || '-')}${d.build && d.build !== d.version ? ` <span class="muted">(build ${esc(d.build)})</span>` : ''}</dd>
        ${lic ? `<dt>License</dt><dd>${esc(lic)}</dd>` : ''}
        <dt>Discovered</dt><dd>${esc(P().fmtDate(d.discoveredAt))}${d.durationMs ? ` <span class="muted">(${esc(Math.round(d.durationMs / 100) / 10)} s)</span>` : ''}${d.user ? ` as <span class="mono">${esc(d.user)}</span>` : ''}</dd>
      </dl>
      ${sg ? `<h3 class="section-title">Settings from the discovery</h3><ul class="steps-result">
        ${sugLine('Repository', sg.repository)}${sugLine('Proxy', sg.proxyName)}
        <li><b>Restore host name:</b> ${sg.targetServerName.value ? `<span class="mono">${esc(sg.targetServerName.value)}</span>` : '<i>empty</i>'} <span class="muted">${esc(sg.targetServerName.reason)}</span>
          ${(sg.targetServerName.hostsByIp || []).map((h) => `<div class="small muted">${esc(h.site)}: ${esc(h.count)} host(s) by IP, e.g. ${esc((h.hosts || []).slice(0, 4).join(', '))}</div>`).join('')}</li></ul>
        ${(sg.warnings || []).length ? `<div class="alert alert-warn"><ul>${sg.warnings.map((w) => `<li>${esc(w)}</li>`).join('')}</ul></div>` : ''}` : ''}
      <h3 class="section-title">Portal sites managed by Veeam</h3>
      <div class="table-wrap"><table class="compact"><thead><tr><th>Site</th><th>vCenter</th><th>In Veeam</th><th>ESXi hosts</th><th>Jobs</th></tr></thead><tbody>
        ${sites.rows.map((r) => `<tr><td><b>${esc(r.code)}</b> <span class="muted">${esc(r.name)}${r.enabled ? '' : ' (disabled)'}</span></td><td class="mono small">${esc(r.vcenter)}</td>
          <td>${r.managed ? `<span class="tag tag-auto">yes</span> <span class="mono small">${esc(r.veeamName)}</span>${r.byIp ? ' <span class="muted small">(added to Veeam by IP)</span>' : ''}` : '<span class="tag tag-err">no</span>'}</td>
          <td>${r.managed ? `${esc(r.esxiHosts)}${r.esxiByIp ? ` <span class="muted small">(${esc(r.esxiByIp)} by IP)</span>` : ''}` : '-'}</td><td>${r.managed ? `${esc(r.jobs)} <span class="muted small">(${esc(r.jobVms)} VMs)</span>` : '-'}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">No portal sites.</td></tr>'}
      </tbody></table></div>
      ${sites.unmatchedVCenters && sites.unmatchedVCenters.length ? `<p class="small muted">vCenters in Veeam that are no portal site: ${esc(sites.unmatchedVCenters.join(', '))}.</p>` : ''}
      ${sg ? `<p class="small">${esc(sites.reason)}</p>${sites.sourceSites.length && sites.targetSites.length ? `<button class="btn btn-sm" id="vbrUseSites" type="button">Use suggested sites (sources ${esc(sites.sourceSites.join(', '))}; targets ${esc(sites.targetSites.join(', '))})</button>` : ''}` : ''}
      <h3 class="section-title">Repositories</h3>
      <div class="table-wrap"><table class="compact"><thead><tr><th>Name</th><th>Type</th><th>Free</th><th>Total</th><th></th></tr></thead><tbody>
        ${repos.map((r) => `<tr><td><b>${esc(r.name)}</b>${r.name === chosenRepo ? ' <span class="tag tag-auto">used by the wave jobs</span>' : ''}</td><td>${esc(r.scaleOut ? 'Scale-out' : r.type || '-')}</td><td>${esc(fmtBytes(r.freeBytes))}</td><td>${esc(fmtBytes(r.totalBytes))}</td>
          <td class="small muted">${r.extentOf ? `extent of ${esc(r.extentOf)} (not a job target)` : r.scaleOut ? `${esc((r.extents || []).length)} extent(s)` : esc(r.host || '')}${r.available === false ? ' unavailable' : ''}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">None.</td></tr>'}
      </tbody></table></div>
      <h3 class="section-title">VMware backup proxies</h3>
      <div class="table-wrap"><table class="compact"><thead><tr><th>Name</th><th>Host</th><th>Enabled</th><th>Max tasks</th><th>Transport</th></tr></thead><tbody>
        ${(d.proxies || []).map((p) => `<tr><td><b>${esc(p.name)}</b>${p.name === chosenProxy ? ' <span class="tag tag-auto">used by the wave jobs</span>' : ''}</td><td class="mono small">${esc(p.host)}</td><td>${p.enabled ? 'yes' : '<span class="tag tag-err">disabled</span>'}</td><td>${esc(p.maxTasks)}</td><td>${esc(p.transportMode || '-')}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">None.</td></tr>'}
      </tbody></table></div>
      <h3 class="section-title">Backup jobs <span class="muted small">(${esc(d.jobCount)}${d.jobsTruncated ? `, first ${esc(jobs.length)} read` : ''})</span></h3>
      <div class="table-wrap"><table class="compact"><thead><tr><th>Name</th><th>VMs</th><th>Enabled</th><th>Last result</th><th>Repository</th></tr></thead><tbody>
        ${jobs.slice(0, 15).map((j) => `<tr><td>${esc(j.name)} <span class="muted small">${esc(j.type)}</span></td><td>${esc(j.vms)}</td><td>${j.enabled ? 'yes' : 'no'}</td><td>${j.lastResult ? `<span class="tag ${RESULT[j.lastResult] || ''}">${esc(j.lastResult)}</span>` : '-'}</td><td class="small">${esc(j.repository || '-')}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">None.</td></tr>'}
      </tbody></table></div>${jobs.length > 15 ? `<p class="small muted">and ${esc(jobs.length - 15)} more.</p>` : ''}
      ${(d.warnings || []).length ? `<p class="small muted">Not read: ${esc(d.warnings.join(' | '))}</p>` : ''}`;
  }

  async function adminTab(body, flash) {
    const [d, vb] = await Promise.all([P().api('api/admin/migration'), P().api('api/admin/migration/veeam')]);
    const s = d.settings; const sites = d.sites || [];
    const arr = (v) => (Array.isArray(v) ? v : (v === null || v === undefined || v === '' ? [] : [v]));   // tolerate a list saved as one value
    ['sourceSites', 'targetSites', 'dnsServers'].forEach((k) => { s[k] = arr(s[k]); });
    const boxes = (name, sel) => sites.map((x) => `<label class="toggle"><input type="checkbox" name="${name}" value="${esc(x.code)}" ${sel.includes(x.code) ? 'checked' : ''}> ${esc(x.code)} <span class="muted">${esc(x.name)}${x.enabled ? '' : ' (disabled)'}</span></label>`).join('') || '<span class="muted">No sites (vCenter connections).</span>';
    const inp = (id, label, v, help = '', type = 'text') => `<div class="field" id="w_${id}"><label for="${id}">${label}</label><input id="${id}" type="${type}" value="${esc(v ?? '')}">${help ? `<div class="help">${help}</div>` : ''}<div class="err"></div></div>`;
    const sel = (id, label, v, opts) => `<div class="field"><label for="${id}">${label}</label><select id="${id}">${opts.map((o) => `<option ${o === v ? 'selected' : ''}>${esc(o)}</option>`).join('')}</select></div>`;
    const jp = s.veeam.jobProfile;
    const cr = vb.credential || {}; const conn = vb.connection || {};
    body.innerHTML = `
      <div id="migAlert">${flash || ''}</div><div class="stack">
      <section class="card card-pad stack" id="vbrCard"><h2 class="section-title">Connect Veeam Backup &amp; Replication</h2>
        <p class="muted small">Only the server and an account: the portal reads the rest from Veeam (version, repositories, proxies, managed vCenters, jobs) and fills the settings.
          The password is stored in the vault entry <span class="mono">${esc(cr.id || 'migration-veeam')}</span> (scoped to the migration items), never in the configuration.${vb.platform && !vb.platform.windows ? ' <b>This portal server is not Windows:</b> the connection is saved, but the discovery needs the Veeam console on a Windows portal server.' : ''}</p>
        <div id="vbrAlert"></div>
        <div class="fields">
          <div class="field" id="w_vbr_server"><label for="vbr_server">VBR server<span class="req">*</span></label><input id="vbr_server" type="text" value="${esc(conn.server || '')}" placeholder="vbr01.example.com"><div class="err"></div></div>
          <div class="field" id="w_vbr_username"><label for="vbr_username">User<span class="req">*</span></label><input id="vbr_username" type="text" autocomplete="off" value="${esc(cr.username || '')}" placeholder="DOMAIN\\svc-veeam"><div class="err"></div></div>
          <div class="field" id="w_vbr_password"><label for="vbr_password">Password${cr.exists ? '' : '<span class="req">*</span>'}</label><input id="vbr_password" type="password" autocomplete="new-password" placeholder="${cr.exists ? 'Stored in the vault: leave empty to keep it' : ''}">
            ${cr.exists && cr.updatedAt ? `<div class="help">Stored ${esc(P().fmtDate(cr.updatedAt))}. Saving a new password asks you to confirm yours.</div>` : '<div class="help">Saving it asks you to confirm your own password.</div>'}<div class="err"></div></div>
        </div>
        <details><summary class="small" style="cursor:pointer">Advanced</summary>
          <div class="fields" style="margin-top:8px"><div class="field" id="w_vbr_port"><label for="vbr_port">Port</label><input id="vbr_port" type="number" min="1" max="65535" value="${esc(conn.port || 9392)}"><div class="help">Veeam Backup Service port (default 9392).</div><div class="err"></div></div>
            <div class="field wide"><label class="toggle"><input type="checkbox" id="vbr_acceptTls" ${conn.acceptTlsCertificate ? 'checked' : ''}> Trust the VBR server certificate</label><div class="help">For the self-signed certificate Veeam installs (or a certificate issued for another name). Uses Connect-VBRServer -ForceAcceptTlsCertificate (VBR 12.1+). Prefer the FQDN and a trusted certificate.</div></div></div></details>
        <div class="row-actions"><button class="btn btn-primary" id="vbrConnect" type="button">Connect and discover</button>
          ${conn.server ? '<button class="btn" id="vbrRediscover" type="button">Re-discover</button>' : ''} <span class="muted small" id="vbrBusy"></span></div>
      </section>
      <section class="card card-pad stack" id="vbrSummary"><h2 class="section-title">Veeam discovery</h2>${veeamSummary(vb)}</section>
      <section class="card card-pad stack"><h2 class="section-title">Sites</h2>
        <label class="toggle"><input type="checkbox" id="m_enabled" ${s.enabled ? 'checked' : ''}> Migration section enabled</label>
        <div class="fields">
          <div class="field wide"><label>Source sites (where the VMs are today)</label><div class="checks">${boxes('m_src', s.sourceSites || [])}</div></div>
          <div class="field wide"><label>Target sites (empty = every enabled site that is not a source)</label><div class="checks">${boxes('m_tgt', s.targetSites || [])}</div></div>
          ${inp('m_max', 'Max VMs per wave', s.maxVmsPerWave, '', 'number')}
          ${inp('m_prefix', 'Rename prefix of the source VMs', s.renamePrefix, 'Source VMs are renamed after a successful restore (rolled back by Recovery).')}
          ${inp('m_dnsSuffix', 'DNS suffix', s.dnsSuffix, 'Used to build the FQDN checked in the validation.')}
          ${inp('m_dns', 'DNS servers to query', (s.dnsServers || []).join(', '), 'Comma separated IPv4; empty = the portal server resolver.')}
          ${inp('m_rdAge', 'Readiness check valid for (hours)', s.readinessMaxAgeHours, 'The final sync needs a readiness check younger than this.', 'number')}
          ${inp('m_rpAge', 'Restore point max age (hours)', s.restorePointMaxAgeHours, '', 'number')}
        </div></section>
      <details class="card card-pad" id="m_adv"><summary class="section-title" style="cursor:pointer">Advanced: credentials, Veeam details and JSON</summary>
      <div class="stack" style="margin-top:12px">
      <section class="stack"><h2 class="section-title">Credentials (vault entry ids)</h2>
        <p class="muted small">Create these entries in Admin &gt; Vault and scope them to the migration-* items (the Veeam entry is created by <i>Connect</i> above). Passwords never appear here.</p>
        <div class="fields">
          ${inp('m_cWin', 'Windows guest (domain account, local admin on the VMs)', s.credentials.guestWindows)}
          ${inp('m_cLin', 'Linux guest (root or passwordless sudo)', s.credentials.guestLinux)}
          ${inp('m_cAdm', 'Break-glass account (user name + password created on the VMs)', s.credentials.localAdmin)}
          ${inp('m_cVbr', 'Veeam Backup &amp; Replication', s.credentials.veeam)}
        </div></section>
      <section class="stack"><h2 class="section-title">Veeam Backup &amp; Replication</h2>
        <div class="fields">
          ${inp('m_vbr', 'VBR server', s.veeam.server)}
          ${inp('m_vbrPort', 'Port', s.veeam.port, '', 'number')}
          ${inp('m_tgtHost', 'Restore host name as Veeam knows it', s.veeam.targetServerName, 'Empty = the ESXi host chosen by the restore (name, short name or vmkernel IP).')}
          ${inp('m_conc', 'Concurrent restores', s.veeam.maxConcurrentRestores, '', 'number')}
          ${inp('m_jName', 'Job name pattern', jp.namePattern, '{Wave} and {Date} are replaced.')}
          ${inp('m_jRepo', 'Repository', jp.repository, 'Empty = Veeam default. Filled by the discovery.')}
          ${inp('m_jProxy', 'Proxy', jp.proxyName, "Empty / 'Automatic' = automatic selection. Filled by the discovery.")}
          ${inp('m_jRet', 'Restore points kept', jp.retentionRestorePoints, '', 'number')}
          ${sel('m_jMode', 'Backup mode', jp.backupMode, ['ForwardForever', 'ForwardSyntheticFull', 'ReverseIncremental'])}
          ${sel('m_jSched', 'Schedule', jp.scheduleMode, ['Daily', 'Weekdays', 'None'])}
          ${inp('m_jTime', 'Schedule time (HH:mm)', jp.scheduleTime)}
        </div></section>
      <section class="stack"><h2 class="section-title">JSON</h2>
        <p class="muted small">Every other setting (Windows boot task, Linux checks, timeouts). The fields above win over the same keys here.</p>
        <textarea id="m_json" rows="14" class="mono">${esc(JSON.stringify(s, null, 2))}</textarea></section></div></details></div>
      <div class="row-actions" style="margin-top:16px"><button class="btn btn-primary" id="m_save">Save migration settings</button></div>`;
    const v = (id) => document.getElementById(id).value.trim();
    const n = (id) => Number(document.getElementById(id).value);
    const checked = (name) => [...body.querySelectorAll(`input[name="${name}"]:checked`)].map((e) => e.value);

    // Connect / re-discover: the server may take a while (connection + one read per job).
    const vbrRun = async (btn, path, payload) => {
      const al = document.getElementById('vbrAlert'); al.innerHTML = '';
      ['server', 'username', 'password', 'port'].forEach((k) => fieldErr(`w_vbr_${k}`, ''));
      const busy = document.getElementById('vbrBusy');
      body.querySelectorAll('#vbrCard button').forEach((b) => { b.disabled = true; });
      busy.textContent = 'Connecting and reading Veeam (up to 2.5 minutes)...';
      try {
        const res = await P().api(path, { method: 'POST', body: payload });
        const dd = res.discovery || {};
        const msg = dd.ok && !dd.lastAttempt ? `<div class="alert alert-ok">Veeam ${esc(dd.version || '')} discovered: ${esc((dd.repositories || []).length)} repositories, ${esc((dd.proxies || []).length)} proxies, ${esc((dd.vcenters || []).length)} vCenters, ${esc(dd.jobCount || 0)} jobs.</div>`
          : `<div class="alert alert-warn">Connection settings saved. ${esc((dd.lastAttempt && dd.lastAttempt.error) || dd.error || 'The discovery did not complete.')}</div>`;
        P().toast(dd.ok && !dd.lastAttempt ? 'Veeam discovered.' : 'Veeam connection saved.');
        await adminTab(body, msg);
      } catch (e) {
        al.innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`;
        if (e.fields) Object.entries(e.fields).forEach(([k, m]) => fieldErr(`w_vbr_${k}`, m));
        body.querySelectorAll('#vbrCard button').forEach((b) => { b.disabled = false; });
        busy.textContent = '';
      }
    };
    document.getElementById('vbrConnect').addEventListener('click', (ev) => vbrRun(ev.currentTarget, 'api/admin/migration/veeam/connect',
      { server: v('vbr_server'), port: v('vbr_port'), username: v('vbr_username'), password: document.getElementById('vbr_password').value, acceptTlsCertificate: document.getElementById('vbr_acceptTls').checked }));
    const rd = document.getElementById('vbrRediscover');
    if (rd) rd.addEventListener('click', (ev) => vbrRun(ev.currentTarget, 'api/admin/migration/veeam/discover', {}));
    const us = document.getElementById('vbrUseSites');
    if (us) us.addEventListener('click', () => {
      const st = vb.suggestions.sites;
      body.querySelectorAll('input[name="m_src"]').forEach((c) => { c.checked = st.sourceSites.includes(c.value); });
      body.querySelectorAll('input[name="m_tgt"]').forEach((c) => { c.checked = st.targetSites.includes(c.value); });
      document.getElementById('migAlert').innerHTML = '<div class="alert alert-info">Suggested sites ticked below: review them and click <b>Save migration settings</b>.</div>';
      document.getElementById('m_enabled').closest('section').scrollIntoView({ behavior: 'smooth' });
    });

    document.getElementById('m_save').addEventListener('click', async (ev) => {
      const btn = ev.currentTarget; const al = document.getElementById('migAlert'); al.innerHTML = '';
      let x;
      try { x = JSON.parse(document.getElementById('m_json').value); } catch (e) { al.innerHTML = `<div class="alert alert-err">Advanced JSON: ${esc(e.message)}</div>`; return; }
      x.veeam = x.veeam || {}; x.veeam.jobProfile = x.veeam.jobProfile || {}; x.credentials = x.credentials || {};
      Object.assign(x, { enabled: document.getElementById('m_enabled').checked, sourceSites: checked('m_src'), targetSites: checked('m_tgt'), maxVmsPerWave: n('m_max'), renamePrefix: v('m_prefix'),
        dnsSuffix: v('m_dnsSuffix'), dnsServers: v('m_dns').split(/[,;\s]+/).filter(Boolean), readinessMaxAgeHours: n('m_rdAge'), restorePointMaxAgeHours: n('m_rpAge') });
      Object.assign(x.credentials, { guestWindows: v('m_cWin'), guestLinux: v('m_cLin'), localAdmin: v('m_cAdm'), veeam: v('m_cVbr') });
      Object.assign(x.veeam, { server: v('m_vbr'), port: n('m_vbrPort'), targetServerName: v('m_tgtHost'), maxConcurrentRestores: n('m_conc') });
      Object.assign(x.veeam.jobProfile, { namePattern: v('m_jName'), repository: v('m_jRepo'), proxyName: v('m_jProxy'), retentionRestorePoints: n('m_jRet'), backupMode: v('m_jMode'), scheduleMode: v('m_jSched'), scheduleTime: v('m_jTime') });
      btn.disabled = true;
      try { await P().api('api/admin/migration', { method: 'POST', body: { settings: x } }); P().toast('Migration settings saved.'); await adminTab(body); }
      catch (e) {
        const list = e.fields && e.fields.errors ? `<ul>${e.fields.errors.map((m) => `<li>${esc(m)}</li>`).join('')}</ul>` : '';
        if (e.fields && e.fields.errors) document.getElementById('m_adv').open = true;
        al.innerHTML = `<div class="alert alert-err">${esc(e.message)}${list}</div>`; btn.disabled = false; al.scrollIntoView({ behavior: 'smooth' });
      }
    });
  }

  window.PortalMigration = { view, adminTab };
})();
