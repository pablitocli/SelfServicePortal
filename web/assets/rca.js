/* Self-Service Portal - Root cause analysis
   #/rca                     cases
   #/rca/new                 new case
   #/rca/<case>/<tab>        analysis | evidence | timeline | ai | report
   Admin > RCA (adminTab)    AI service, anonymisation, vendor domains
   The rules run on the server. The AI only receives the text that the user reviews and accepts here. */
(() => {
  'use strict';
  const P = () => window.Portal;
  const esc = (v) => P().esc(v);
  const $ = (id) => document.getElementById(id);
  const CAT = { cluster: 'Cluster failover / node lost', slow: 'Slowness / timeouts', reboot: 'Unexpected restart', storage: 'Storage', network: 'Network', backup: 'Failed backup', other: 'Other' };
  const SRC = { vcenter: 'vCenter events', esxi: 'ESXi logs', windows: 'Windows events', cluster: 'Windows cluster log', sql: 'SQL Server error log', linux: 'Linux journal / syslog', veeam: 'Veeam', report: 'Portal report' };
  const ST = { confirmed: ['Confirmed', 'st-Failed'], probable: ['Probable', 'st-PendingApproval'], possible: ['Possible', 'st-Running'], discarded: ['Discarded', 'st-Cancelled'], nodata: ['No data', 'st-Queued'], undetermined: ['Not determined', 'st-Queued'] };
  const SEV = { CRITICAL: 'tag-err', ERROR: 'tag-err', WARN: 'tag-approval', INFO: '' };
  const pill = (s) => { const [l, c] = ST[s] || [s, 'st-Queued']; return `<span class="pill ${c}">${esc(l)}</span>`; };
  const utc = (s, ms) => { if (!s) return ''; const d = new Date(s).toISOString(); return `${d.slice(0, 10)} ${d.slice(11, ms ? 23 : 19)}`; };
  const url = (id, rest = '') => `api/rca/${encodeURIComponent(id)}${rest}`;
  const fieldErr = (k, m) => { const w = $(`w_${k}`); if (!w) return; w.classList.toggle('invalid', !!m); w.querySelector('.err').textContent = m || ''; };
  const field = (k, label, ctl, help = '', wide = '') => `<div class="field ${wide}" id="w_${k}"><label for="${k}">${label}</label>${ctl}${help ? `<div class="help">${help}</div>` : ''}<div class="err"></div></div>`;
  const opts = (o, sel) => Object.entries(o).map(([k, l]) => `<option value="${esc(k)}" ${k === sel ? 'selected' : ''}>${esc(l)}</option>`).join('');
  const gap = (m) => { const a = Math.abs(m); const t = a < 0.05 ? '' : a < 1 ? `${Math.round(a * 60)} s` : `${Math.round(a * 10) / 10} min`; return t ? `${t} ${m < 0 ? 'before' : 'after'} the incident` : 'at the incident time'; };
  const copyBtn = (t) => `<button type="button" class="btn btn-sm" data-copy="${esc(t)}">Copy</button>`;
  const safeUrl = (u) => (/^https:\/\//.test(u || '') ? u : '');
  let poll = null;

  function bindCopy(root) {
    root.querySelectorAll('[data-copy]').forEach((b) => b.addEventListener('click', async () => {
      try { await navigator.clipboard.writeText(b.dataset.copy); P().toast('Copied.'); } catch { P().toast('Select the text and copy it by hand.'); }
    }));
  }

  async function view(app, args) {
    clearInterval(poll); poll = null;
    const [id, tab] = args || [];
    if (!id) return list(app);
    if (id === 'new') return form(app, null);
    return caseView(app, id, tab || 'analysis');
  }

  /* Which engine answers, and whether the text leaves the network. */
  function engineBar(e, extra) {
    const inside = e.location === 'private';
    return `<div class="rca-engine"><span class="muted">AI engine</span> <b>${esc(e.name)}</b> <span class="mono small">${esc(e.model)}</span> <span class="tag ${inside ? 'tag-auto' : 'tag-approval'}">${inside ? 'Own network' : 'External service'}</span> <span class="muted small">${esc(e.service)} &middot; ${e.webSearch ? 'searches the vendor sites' : 'no web search'} &middot; ${e.anonymize ? 'names replaced before sending' : 'real names are sent'}</span>${extra ? ` <span class="small rca-warn">${esc(extra)}</span>` : ''}</div>`;
  }

  /* ---------------- cases ---------------- */
  async function list(app) {
    const d = await P().api('api/rca');
    app.innerHTML = `
      <div class="page-head"><div><h1>Root cause analysis</h1><p>Gather the evidence of an incident, build one timeline and find the cause, with vendor documentation.</p></div>
        <a class="btn btn-primary" href="#/rca/new">New case</a></div>
      ${d.ruleErrors.length ? `<div class="alert alert-warn">Some rule files could not be read: ${esc(d.ruleErrors.join('; '))}</div>` : ''}
      <div class="card table-wrap">${d.cases.length ? `<table><thead><tr><th>Case</th><th>Incident (UTC)</th><th>Symptom</th><th>Result</th><th>Status</th><th>Opened by</th></tr></thead>
        <tbody>${d.cases.map((c) => `<tr class="click" data-id="${esc(c.id)}"><td><a href="#/rca/${esc(c.id)}"><b>${esc(c.title)}</b></a><div class="muted small">${esc(c.id)}${c.ticket ? ` &middot; ${esc(c.ticket)}` : ''}</div></td>
          <td>${esc(utc(c.incident).slice(0, 16))}</td><td>${esc(CAT[c.category] || c.category)}</td><td>${c.verdict ? `${pill(c.verdict.level)}<div class="small">${esc(c.verdict.text)}</div>` : '<span class="muted">No evidence yet</span>'}</td>
          <td>${esc(c.status)}</td><td>${esc(c.createdBy)}</td></tr>`).join('')}</tbody></table>` : '<div class="empty">No cases yet. Open one with the time of the incident and the systems involved.</div>'}</div>
      <p class="muted small">${esc(d.rules)} rules and ${esc(d.references)} vendor references. </p>
      ${d.ai.enabled ? engineBar(d.ai.engine, d.ai.allowed ? '' : 'Not enabled for your role.') : '<p class="muted small">AI engine: none. The rules work without it.</p>'}`;
    app.querySelectorAll('tr.click').forEach((tr) => tr.addEventListener('click', () => { location.hash = `#/rca/${tr.dataset.id}`; }));
  }

  async function form(app, c) {
    const tz = c ? c.timeZone : (await P().api('api/rca')).timeZone;
    const sites = (P().state.me && P().state.me.sites) || [];
    app.innerHTML = `<a class="back" href="#/rca${c ? `/${esc(c.id)}` : ''}">&larr; ${c ? 'Case' : 'Cases'}</a>
      <div class="page-head"><div><h1>${c ? 'Edit case' : 'New case'}</h1></div></div>
      <section class="card card-pad"><div id="fAlert"></div><div class="fields">
        ${field('title', 'What happened<span class="req">*</span>', `<input id="title" type="text" maxlength="120" value="${esc(c ? c.title : '')}" placeholder="SQL cluster node lost during the night">`)}
        ${field('category', 'Symptom<span class="req">*</span>', `<select id="category">${opts(CAT, c ? c.category : 'cluster')}</select>`)}
        ${field('incidentTime', 'Incident time<span class="req">*</span>', `<input id="incidentTime" type="text" value="${esc(c ? c.incidentLocal : '')}" placeholder="2026-12-29 03:40">`, `yyyy-MM-dd HH:mm, time zone ${esc(tz)}.`)}
        ${field('ticket', 'Ticket', `<input id="ticket" type="text" maxlength="60" value="${esc(c ? c.ticket : '')}">`)}
        ${field('minutesBefore', 'Minutes before', `<input id="minutesBefore" type="number" min="5" max="1440" value="${esc(c ? c.minutesBefore : 60)}">`)}
        ${field('minutesAfter', 'Minutes after', `<input id="minutesAfter" type="number" min="5" max="1440" value="${esc(c ? c.minutesAfter : 60)}">`)}
        ${field('systems', 'Systems', `<textarea id="systems" rows="4" class="mono" placeholder="One server or VM per line">${esc(c ? c.systems.join('\n') : '')}</textarea>`, 'Names as they appear in vCenter.')}
        ${field('site', 'Datacenter', `<select id="site"><option value="">Not specified</option>${sites.map((s) => `<option value="${esc(s.code)}" ${c && c.site === s.code ? 'selected' : ''}>${esc(s.code)} - ${esc(s.name)}</option>`).join('')}</select>`)}
        ${field('description', 'Details', `<textarea id="description" rows="3" maxlength="4000">${esc(c ? c.description : '')}</textarea>`, 'Recent changes, error messages, what was already tried.', 'wide')}
        ${field('impact', 'Impact', `<textarea id="impact" rows="2" maxlength="2000">${esc(c ? c.impact : '')}</textarea>`, '', 'wide')}
      </div><div class="actions rca-gap"><button class="btn btn-primary" id="save">${c ? 'Save' : 'Open case'}</button></div></section>`;
    const keys = ['title', 'category', 'incidentTime', 'ticket', 'minutesBefore', 'minutesAfter', 'systems', 'site', 'description', 'impact'];
    $('save').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; b.disabled = true; keys.forEach((k) => fieldErr(k, '')); $('fAlert').innerHTML = '';
      const body = Object.fromEntries(keys.map((k) => [k, $(k).value]));
      try { const r = await P().api(c ? url(c.id) : 'api/rca', { method: 'POST', body }); location.hash = c ? `#/rca/${c.id}` : `#/rca/${r.id}/evidence`; }
      catch (e) { $('fAlert').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; Object.entries(e.fields || {}).forEach(([k, m]) => fieldErr(k, m)); b.disabled = false; }
    });
  }

  /* ---------------- one case ---------------- */
  async function caseView(app, id, tab) {
    if (tab === 'edit') return form(app, await P().api(url(id)));
    const c = await P().api(url(id));
    const TABS = { analysis: 'Analysis', evidence: `Evidence (${c.evidence.length})`, timeline: `Timeline (${c.analysis ? c.analysis.eventCount + (c.analysis.stateCount || 0) : 0})`, ai: 'AI', report: 'Conclusion and report' };
    if (!TABS[tab]) tab = 'analysis';
    app.innerHTML = `<a class="back" href="#/rca">&larr; Cases</a>
      <div class="page-head"><div><h1>${esc(c.title)}</h1><p>${esc(c.id)}${c.ticket ? ` &middot; ${esc(c.ticket)}` : ''} &middot; ${esc(CAT[c.category])} &middot; ${esc(utc(c.incident).slice(0, 16))} UTC (${esc(c.incidentLocal)} ${esc(c.timeZone)})${c.systems.length ? ` &middot; ${esc(c.systems.join(', '))}` : ''}${c.status === 'Closed' ? ' &middot; <b>Closed</b>' : ''}</p></div>
        <div class="actions">${c.status === 'Open' ? `<a class="btn" href="#/rca/${esc(id)}/edit">Edit</a>` : ''}${c.canDelete ? '<button class="btn btn-danger" id="del">Delete</button>' : ''}</div></div>
      <nav class="tabs">${Object.entries(TABS).map(([k, l]) => `<a href="#/rca/${esc(id)}/${k}" class="${k === tab ? 'active' : ''}">${esc(l)}</a>`).join('')}</nav><div id="rcaBody" class="stack"></div>`;
    if ($('del')) $('del').addEventListener('click', async () => {
      if (!window.confirm('Delete this case with all its evidence? This cannot be undone.')) return;
      try { await P().api(url(id), { method: 'DELETE' }); location.hash = '#/rca'; } catch (e) { P().toast(e.message); }
    });
    const body = $('rcaBody');
    await ({ analysis, evidence, timeline, ai, report })[tab](body, c);
    bindCopy(body);
  }

  const refList = (refs) => (refs && refs.length ? `<ul class="rca-refs">${refs.map((r) => (safeUrl(r.url) ? `<li><a href="${esc(r.url)}" target="_blank" rel="noopener noreferrer">${esc(r.vendor)}: ${esc(r.title)}</a>${r.loginMayBeRequired ? ' <span class="muted small">(may require a login)</span>' : ''}</li>` : `<li>${esc(r.vendor)}: ${esc(r.title)}</li>`)).join('')}</ul>` : '');
  const evLinks = (c, ids) => (ids || []).map((e) => `<a class="mono" href="#/rca/${esc(c.id)}/timeline" data-ev="${esc(e)}">${esc(e)}</a>`).join(' ');
  const bindEv = (root) => root.querySelectorAll('[data-ev]').forEach((a) => a.addEventListener('click', () => { focusEvent = a.dataset.ev; }));
  let focusEvent = null;

  const askBlock = (list) => list.map((m) => `<div class="in-card"><b>${esc(m.what)}</b><div class="muted small">${esc(m.where)}${m.why ? ` &middot; ${esc(m.why)}` : ''}</div>
      ${m.command ? `<pre class="rca-cmd">${esc(m.command)}</pre>${copyBtn(m.command)}` : ''}</div>`).join('');

  async function analysis(el, c) {
    const a = c.analysis;
    if (!a) {
      el.innerHTML = `<div class="card empty">There is no evidence yet.<br><br><a class="btn btn-primary" href="#/rca/${esc(c.id)}/evidence">Add evidence</a></div>`;
      return;
    }
    const main = a.findings.filter((f) => ['confirmed', 'probable', 'possible'].includes(f.status));
    const rest = a.findings.filter((f) => ['discarded', 'nodata'].includes(f.status));
    el.innerHTML = `
      <section class="card card-pad rca-verdict">${pill(a.verdict.level)} <b>${esc(a.verdict.text)}</b>
        <p class="muted small">Automatic result of the rules, over ${esc(a.eventCount)} events from ${esc(a.coverage.map((s) => SRC[s]).join(', ') || 'no source')}. The conclusion is yours: write it in "Conclusion and report".</p></section>
      ${main.length ? `<section class="card card-pad"><h2 class="section-title">Causes and consequences found</h2>${main.map((f) => `
        <details class="rca-find" ${f.status !== 'possible' ? 'open' : ''}><summary>${pill(f.status)} <b>${esc(f.title)}</b> <span class="tag">${f.role === 'cause' ? 'cause' : 'consequence'}</span>${f.minutesFromIncident !== null ? `<span class="muted small">${gap(f.minutesFromIncident)}</span>` : ''}</summary>
          <p>${esc(f.explain)}</p><p><b>${esc(f.why)}</b> ${evLinks(c, f.events)}</p>
          ${f.actions.length ? `<ul>${f.actions.map((x) => `<li>${esc(x)}</li>`).join('')}</ul>` : ''}${refList(f.references)}</details>`).join('')}</section>` : ''}
      ${a.stateCount ? `<section class="card card-pad"><h2 class="section-title">State of the infrastructure in the reports</h2><p>What the imported reports show in warning or failed. It is how things were when the report was made, not events: the rules do not use it as a cause.</p>
        <div class="table-wrap"><table class="compact"><thead><tr><th>Id</th><th>Report time (UTC)</th><th>Severity</th><th>Finding</th></tr></thead><tbody>${a.state.map((s) => `<tr><td>${evLinks(c, [s.id])}</td><td class="small">${esc(utc(s.t))}</td><td><span class="tag ${SEV[s.sev] || ''}">${esc(s.sev)}</span></td><td>${esc(s.msg)}</td></tr>`).join('')}</tbody></table></div>${a.stateCount > a.state.length ? `<p class="muted small">${esc(a.stateCount - a.state.length)} more in the timeline.</p>` : ''}</section>` : ''}
      ${a.missing.length ? `<section class="card card-pad"><h2 class="section-title">Evidence that is missing</h2><p>These commands only read. Import the file they create in the Evidence tab.</p>${askBlock(a.missing)}</section>` : ''}
      ${rest.length ? `<section class="card card-pad"><details><summary><b>Discarded or without data (${rest.length})</b></summary><div class="table-wrap"><table class="compact"><tbody>${rest.map((f) => `<tr><td>${pill(f.status)}</td><td>${esc(f.title)}</td><td class="muted">${esc(f.why)}</td></tr>`).join('')}</tbody></table></div></details></section>` : ''}`;
    bindEv(el);
  }

  /* ---------------- evidence ---------------- */
  function decode(buf) {
    const b = new Uint8Array(buf);
    if (b[0] === 0xFF && b[1] === 0xFE) return new TextDecoder('utf-16le').decode(buf);
    if (b[0] === 0xFE && b[1] === 0xFF) return new TextDecoder('utf-16be').decode(buf);
    if (b.length > 20 && b[1] === 0 && b[3] === 0) return new TextDecoder('utf-16le').decode(buf);
    try { return new TextDecoder('utf-8', { fatal: true }).decode(buf); } catch { return new TextDecoder('windows-1252').decode(buf); }
  }
  // Large logs with a UTC hour in every line (cluster.log, vmkernel.log): keep only the hours of the window before uploading.
  function shrink(text, c) {
    if (text.length < 3e6) return text;
    const pre = [];
    for (let t = Math.floor(Date.parse(c.start) / 36e5) * 36e5; t <= Date.parse(c.end); t += 36e5) { const d = new Date(t).toISOString(); pre.push(d.slice(0, 13), `${d.slice(0, 10).replace(/-/g, '/')}-${d.slice(11, 13)}`); }
    if (!/^(\s*[0-9a-f]{8}\.[0-9a-f]{8}::\d{4}\/|\d{4}-\d\d-\d\dT[\d:.]+Z)/im.test(text.slice(0, 20000))) return text;
    const out = text.split('\n').filter((l) => pre.some((p) => l.slice(0, 48).includes(p))).join('\n');
    return out || text;
  }

  async function evidence(el, c) {
    const open = c.status === 'Open';
    const reqs = await Promise.all(c.requests.map(async (r) => { try { return { ...r, ...(await P().api(`api/requests/${encodeURIComponent(r.id)}`)), imported: r.imported }; } catch { return { ...r, status: '', itemName: 'Request not available' }; } }));
    el.innerHTML = `
      ${open ? `<div class="grid-2">
        <section class="card card-pad"><h2 class="section-title">Import a log or export</h2><div id="logMsg"></div>
          <div class="field"><label for="logFile">File</label><input id="logFile" type="file" multiple accept=".csv,.log,.txt,.json,.out,.1"></div>
          <div class="field"><label for="logText">or paste the text</label><textarea id="logText" rows="5" class="mono"></textarea></div>
          <div class="fields rca-gap">
            <div class="field"><label for="logSrc">Source</label><select id="logSrc"><option value="auto">Detect</option>${opts(SRC)}</select></div>
            <div class="field"><label for="logHost">Server</label><input id="logHost" type="text" list="rcaHosts"><datalist id="rcaHosts">${c.systems.map((s) => `<option value="${esc(s)}">`).join('')}</datalist></div>
            <div class="field wide"><label for="logTz">Time zone of the file</label><input id="logTz" type="text" placeholder="${esc(c.timeZone)}"><div class="help">Only for times without a zone. Examples: UTC, America/Argentina/Buenos_Aires. Cluster and ESXi logs are always UTC.</div></div>
          </div><button class="btn btn-primary" id="logAdd">Import</button></section>
        <section class="card card-pad"><h2 class="section-title">Import vendor documentation</h2><div id="docMsg"></div>
          <div class="field"><label for="docQ">Search the official sites</label><div class="inline"><input id="docQ" type="text" placeholder="e.g. ESXi APD timeout" class="rca-grow"><button class="btn" id="docGo">Search</button></div><div class="help">Opens a new tab. Do not write names of your servers or customers.</div></div>
          <div class="field"><label for="docName">Title or article number</label><input id="docName" type="text" maxlength="120" placeholder="KB 318712"></div>
          <div class="field"><label for="docUrl">Link</label><input id="docUrl" type="text" placeholder="https://knowledge.broadcom.com/external/article/..."></div>
          <div class="field"><label for="docText">Text of the article</label><textarea id="docText" rows="5"></textarea><div class="help">If the article needs a login, open it with your account, then copy and paste its text, or choose a .txt / .html file. It stays in this case only.</div></div>
          <div class="inline rca-gap"><input id="docFile" type="file" accept=".txt,.html,.htm,.md" aria-label="File of the article"><button class="btn btn-primary" id="docAdd">Import</button></div></section></div>
        <section class="card card-pad"><h2 class="section-title">Collect from vSphere</h2><p>Runs a read-only portal request with the time of this case. Then its results are imported here.</p>
          <div class="actions"><button class="btn" data-collect="vm-incident-evidence">vCenter events and performance of a VM</button><button class="btn" data-collect="rca-guest-events">Windows / Linux events of a VM</button></div><div id="collect"></div>
          ${reqs.length ? `<table class="compact rca-gap"><tbody>${reqs.map((r) => `<tr><td><a class="mono" href="#/requests/${esc(r.id)}">${esc(r.id)}</a></td><td>${esc(r.itemName)}${r.inputs ? ` &middot; ${esc(r.inputs.VMName)}` : ''}</td><td>${r.status ? P().pill(r.status) : ''}</td><td>${r.imported ? '<span class="muted">Imported</span>' : r.status === 'Succeeded' ? `<button class="btn btn-sm btn-primary" data-import="${esc(r.id)}">Import results</button>` : ''}</td></tr>`).join('')}</tbody></table>` : ''}</section>` : '<div class="alert alert-info">The case is closed.</div>'}
      ${open ? `<section class="card card-pad"><h2 class="section-title">Import a portal report</h2><p>Health check, hardening, versions, certificates and the other reports: the case takes what is in warning or failed. The CSV files of a report can also be imported on the left.</p><div id="repMsg"></div>
        <div class="inline"><select id="repSel" class="rca-grow" aria-label="Finished report" disabled><option value="">Loading reports...</option></select><button class="btn" id="repGo" disabled>Import</button></div></section>` : ''}
      <section class="card table-wrap">${c.evidence.length ? `<table><thead><tr><th>Id</th><th>Name</th><th>Content</th><th>Covers (UTC)</th><th></th></tr></thead><tbody>${c.evidence.map((e) => `<tr><td class="mono">${esc(e.id)}</td>
        <td>${safeUrl(e.url) ? `<a href="${esc(e.url)}" target="_blank" rel="noopener noreferrer">${esc(e.name)}</a>` : esc(e.name)}<div class="muted small">${esc(e.addedBy)}, ${esc(P().fmtDate(e.addedAt))}</div></td>
        <td>${e.kind === 'document' ? 'Document' : `${esc(SRC[e.source])}${e.host ? ` &middot; ${esc(e.host)}` : ''}<div class="small">${e.source === 'report' ? `${esc(e.inWindow)} findings, of ${esc(e.parsed)} rows` : `${esc(e.inWindow)} events in the window, of ${esc(e.parsed)}`}</div>`}${(e.warnings || []).map((w) => `<div class="small rca-warn">${esc(w)}</div>`).join('')}</td>
        <td class="small">${e.first ? `${esc(utc(e.first))}<br>${esc(utc(e.last))}` : ''}</td><td>${open ? `<button class="btn btn-sm btn-danger" data-rm="${esc(e.id)}">Remove</button>` : ''}</td></tr>`).join('')}</tbody></table>` : '<div class="empty">No evidence yet.</div>'}</section>`;
    el.querySelectorAll('[data-rm]').forEach((b) => b.addEventListener('click', async () => {
      if (!window.confirm(`Remove ${b.dataset.rm} and its events from the case?`)) return;
      try { await P().api(url(c.id, `/evidence/${b.dataset.rm}`), { method: 'DELETE' }); P().route(); } catch (e) { P().toast(e.message); }
    }));
    if (!open) return;
    const send = (body) => P().api(url(c.id, '/evidence'), { method: 'POST', body });

    $('logAdd').addEventListener('click', async (ev) => {
      const btn = ev.currentTarget; const files = [...$('logFile').files]; const text = $('logText').value; const out = [];
      if (!files.length && !text.trim()) { $('logMsg').innerHTML = '<div class="alert alert-err">Choose a file or paste the text.</div>'; return; }
      btn.disabled = true; $('logMsg').innerHTML = '<div class="alert alert-info">Importing...</div>';
      const common = { kind: 'log', source: $('logSrc').value, host: $('logHost').value.trim(), timeZone: $('logTz').value.trim() };
      const items = files.map((f) => ({ name: f.name, taken: new Date(f.lastModified).toISOString(), read: async () => shrink(decode(await f.arrayBuffer()), c) }));
      if (text.trim()) items.push({ name: 'pasted text', read: async () => text });
      let bad = false;
      for (const it of items) {
        try { const e = await send({ ...common, name: it.name, taken: it.taken, text: await it.read() }); out.push(`<div class="alert ${e.inWindow ? 'alert-ok' : 'alert-warn'}">${esc(it.name)}: ${esc(SRC[e.source])}, ${e.source === 'report' ? `${esc(e.inWindow)} findings` : `${esc(e.inWindow)} events in the window`}. ${esc((e.warnings || []).join(' '))}</div>`); if (!e.inWindow && e.source !== 'report') bad = true; }
        catch (e) { bad = true; out.push(`<div class="alert alert-err">${esc(it.name)}: ${esc(e.message)}</div>`); }
      }
      if (bad) { $('logMsg').innerHTML = out.join(''); btn.disabled = false; } else { P().toast('Evidence imported.'); location.hash = `#/rca/${c.id}/analysis`; }
    });
    (async () => {
      const sel = $('repSel'); let list = [];
      try { list = (await P().api(`api/requests?scope=${P().hasRole('Approver') ? 'all' : 'mine'}`)).requests.filter((r) => r.status === 'Succeeded' && (r.category === 'Reports' || r.itemId === 'vm-troubleshoot' || r.itemId === 'vm-rightsizing') && !c.requests.some((x) => x.id === r.id && x.imported)).slice(0, 60); } catch { /* shown as empty */ }
      if (!sel.isConnected) return;
      sel.innerHTML = `<option value="">${list.length ? 'Choose a finished report' : 'No finished reports'}</option>${list.map((r) => `<option value="${esc(r.id)}">${esc(P().fmtDate(r.updatedAt))} - ${esc(r.itemName)}${r.site ? `, ${esc(r.site)}` : ''}${r.target ? `, ${esc(r.target)}` : ''} (${esc(r.id)})</option>`).join('')}`;
      sel.disabled = !list.length; $('repGo').disabled = !list.length;
    })();
    $('repGo').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; if (!$('repSel').value) { $('repMsg').innerHTML = '<div class="alert alert-err">Choose a report.</div>'; return; }
      b.disabled = true;
      try { const r = await P().api(url(c.id, '/requests'), { method: 'POST', body: { requestId: $('repSel').value, import: true } }); P().toast(r.notes.length ? r.notes.join(' ') : 'Report imported.', 6000); location.hash = `#/rca/${c.id}/analysis`; }
      catch (e) { $('repMsg').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; b.disabled = false; }
    });
    $('docGo').addEventListener('click', () => {
      const q = $('docQ').value.trim(); if (!q) return;
      const sites = ['knowledge.broadcom.com', 'techdocs.broadcom.com', 'learn.microsoft.com', 'veeam.com', 'ubuntu.com', 'almalinux.org'].map((s) => `site:${s}`).join(' OR ');
      window.open(`https://www.google.com/search?q=${encodeURIComponent(`${q} (${sites})`)}`, '_blank', 'noopener,noreferrer');
    });
    $('docFile').addEventListener('change', async (ev) => {
      const f = ev.target.files[0]; if (!f) return; let t = decode(await f.arrayBuffer());
      if (/\.html?$/i.test(f.name)) { const d = new DOMParser().parseFromString(t, 'text/html'); d.querySelectorAll('script,style,nav,header,footer').forEach((n) => n.remove()); t = d.body.textContent.replace(/[ \t]+/g, ' ').replace(/\s*\n\s*/g, '\n').trim(); }
      $('docText').value = t; if (!$('docName').value) $('docName').value = f.name;
    });
    $('docAdd').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; b.disabled = true;
      try { await send({ kind: 'document', name: $('docName').value || 'Vendor article', url: $('docUrl').value.trim(), text: $('docText').value }); P().toast('Document imported.'); P().route(); }
      catch (e) { $('docMsg').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; b.disabled = false; }
    });
    el.querySelectorAll('[data-import]').forEach((b) => b.addEventListener('click', async () => {
      b.disabled = true;
      try { const r = await P().api(url(c.id, '/requests'), { method: 'POST', body: { requestId: b.dataset.import, import: true } }); P().toast(r.notes.length ? r.notes.join(' ') : 'Results imported.', 6000); P().route(); }
      catch (e) { P().toast(e.message, 6000); b.disabled = false; }
    }));
    el.querySelectorAll('[data-collect]').forEach((b) => b.addEventListener('click', () => collect($('collect'), c, b.dataset.collect)));
    if (reqs.some((r) => ['Queued', 'Dispatched', 'Running', 'PendingApproval'].includes(r.status))) {
      poll = setInterval(async () => {
        if (!$('collect')) { clearInterval(poll); return; }
        // Never redraw while something is being typed or a form is open.
        if ($('collect').innerHTML || $('logText').value || $('docText').value || $('logFile').files.length || (document.activeElement && /INPUT|TEXTAREA|SELECT/.test(document.activeElement.tagName))) return;
        for (const r of reqs) { try { const n = await P().api(`api/requests/${encodeURIComponent(r.id)}`, { background: true }); if (n.status !== r.status) { clearInterval(poll); P().route(); return; } } catch { /* next round */ } }
      }, 5000);
    }
  }

  async function collect(el, c, itemId) {
    el.innerHTML = '<p class="muted">Loading...</p>';
    let item;
    try { item = await P().api(`api/catalog/${itemId}`); } catch (e) { el.innerHTML = `<div class="alert alert-err">This service is not available to you: ${esc(e.message)}</div>`; return; }
    const presets = { Site: c.site, VMName: c.systems[0] || '', IncidentTime: c.incidentLocal, MinutesBefore: c.minutesBefore, MinutesAfter: c.minutesAfter, Reference: (c.ticket || c.id).slice(0, 40) };
    el.innerHTML = `<div class="rca-gap"><div id="colMsg"></div>${P().itemFormHtml(item, presets)}<div class="actions"><button class="btn btn-primary" id="colGo">Run</button><button class="btn" id="colNo">Cancel</button></div></div>`;
    const f = await P().bindItemForm(item, { presets });
    $('colNo').addEventListener('click', () => { el.innerHTML = ''; });
    $('colGo').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; b.disabled = true; f.clearErrors();
      try {
        const r = await P().api('api/requests', { method: 'POST', body: { itemId, inputs: f.readValues() } });
        await P().api(url(c.id, '/requests'), { method: 'POST', body: { requestId: r.id } });
        P().toast(`Request ${r.id} started.`); P().route();
      } catch (e) { $('colMsg').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; f.showErrors(e.fields); b.disabled = false; }
    });
  }

  /* ---------------- timeline ---------------- */
  async function timeline(el, c) {
    const all = (await P().api(url(c.id, '/events'))).events;
    if (!all.length) { el.innerHTML = '<div class="card empty">There are no events yet.</div>'; return; }
    const cited = new Set((c.analysis ? c.analysis.findings : []).flatMap((f) => f.events));
    const srcs = [...new Set(all.map((e) => e.src))]; const inc = Date.parse(c.incident);
    const target = focusEvent; focusEvent = null;
    el.innerHTML = `<section class="card card-pad"><div class="inline">
        <select id="tSrc" class="rca-auto" aria-label="Source"><option value="">All sources</option>${srcs.map((s) => `<option value="${esc(s)}">${esc(SRC[s])}</option>`).join('')}</select>
        <select id="tSev" class="rca-auto" aria-label="Severity"><option value="1">Warnings and above</option><option value="0" ${target ? 'selected' : ''}>Everything</option><option value="2">Errors and above</option><option value="c">Used by the analysis</option></select>
        <input id="tQ" type="text" placeholder="Filter by text, server or id" class="rca-grow" aria-label="Filter"><span class="muted small" id="tN"></span></div></section>
      <section class="card table-wrap"><table class="compact rca-time"><thead><tr><th>Id</th><th>Time (UTC)</th><th>Source</th><th>Level</th><th>Message</th></tr></thead><tbody id="tB"></tbody></table></section>`;
    const lv = { INFO: 0, WARN: 1, ERROR: 2, CRITICAL: 3 };
    const draw = () => {
      const s = $('tSrc').value, v = $('tSev').value, q = $('tQ').value.toLowerCase();
      const hit = all.filter((e) => (!s || e.src === s) && (v === 'c' ? cited.has(e.id) : lv[e.sev] >= +v || cited.has(e.id)) && (!q || `${e.id} ${e.host} ${e.code} ${e.provider} ${e.msg}`.toLowerCase().includes(q)));
      let shown = hit; if (hit.length > 800) { const i = target ? Math.max(0, hit.findIndex((e) => e.id === target) - 400) : 0; shown = hit.slice(i, i + 800); }
      let mark = false;
      $('tB').innerHTML = shown.map((e) => { const t = Date.parse(e.t); let m = ''; if (!mark && t >= inc) { mark = true; m = `<tr class="rca-inc"><td colspan="5">Incident: ${esc(utc(c.incident))} UTC</td></tr>`; }
        return `${m}<tr id="ev_${esc(e.id)}" class="${cited.has(e.id) ? 'rca-cited' : ''}"><td class="mono">${esc(e.id)}</td><td class="mono nowrap">${esc(utc(e.t, true))}</td><td>${esc(e.src)}<div class="muted small">${esc(e.host)}</div></td><td><span class="tag ${SEV[e.sev]}">${esc(e.sev)}</span></td><td class="rca-msg">${e.code ? `<b>${esc(e.code)}</b> ` : ''}${e.provider ? `<span class="muted">${esc(e.provider)}</span> ` : ''}${esc(e.msg)}</td></tr>`; }).join('');
      $('tN').textContent = `${shown.length} of ${all.length}${hit.length > shown.length ? ' (narrow the filter to see the rest)' : ''}`;
    };
    draw(); ['tSrc', 'tSev'].forEach((i) => $(i).addEventListener('change', draw)); $('tQ').addEventListener('input', draw);
    if (target && $(`ev_${target}`)) { $(`ev_${target}`).classList.add('rca-focus'); $(`ev_${target}`).scrollIntoView({ block: 'center' }); }
  }

  /* ---------------- AI ---------------- */
  function resultHtml(c, r) {
    return `${r.answer ? `<p>${esc(r.answer)}</p>` : ''}${r.summary ? `<p><b>${esc(r.summary)}</b></p>` : ''}
      ${r.determined ? '' : '<p class="muted">The cause is not determined yet.</p>'}
      ${r.hypotheses.map((h) => `<div class="in-card">${pill(h.status)} <b>${esc(h.title)}</b><p>${esc(h.reasoning)}</p><p class="small">${h.events.length ? `Events: ${evLinks(c, h.events)}` : '<span class="rca-warn">Hypothesis without supporting events</span>'}${h.references.length ? '' : ' &middot; <span class="rca-warn">without a verified reference</span>'}</p>${h.wouldConfirm ? `<p class="small muted">It would be confirmed by: ${esc(h.wouldConfirm)}</p>` : ''}${refList(h.references)}</div>`).join('')}
      ${r.requests.length ? `<h3>What it needs from you</h3>${askBlock(r.requests)}<p class="muted small">Written by the AI: read each command before running it.</p>` : ''}
      ${r.actions.length ? `<h3>Suggested actions</h3><ul>${r.actions.map((a) => `<li>${esc(a.action)} <span class="tag">${esc(a.type)}</span>${a.reason ? ` <span class="muted">${esc(a.reason)}</span>` : ''}</li>`).join('')}</ul>` : ''}
      ${(r.pages || []).length ? `<p class="small muted">Pages consulted:</p>${refList(r.pages.map((p) => ({ vendor: new URL(p.url).host, title: p.title || p.url, url: p.url })))}` : ''}
      ${r.notes.length ? `<p class="small rca-warn">${esc(r.notes.join(' '))}</p>` : ''}`;
  }
  async function ai(el, c) {
    const a = c.ai;
    if (!a.enabled && !a.turns.length) {
      el.innerHTML = `<div class="card card-pad"><p>The AI is not configured. The rules, the timeline and the report work without it.</p>${P().can('connections.manage') ? '<a class="btn" href="#/admin/rca">Configure it</a>' : '<p class="muted">An administrator can enable it in Admin &gt; RCA.</p>'}</div>`; return;
    }
    const can = a.allowed && c.status === 'Open';
    el.innerHTML = `${a.enabled ? engineBar(a.engine) : ''}${a.turns.map((t) => `<section class="card card-pad">${t.message ? `<p class="rca-q">${esc(t.message)}</p>` : ''}${resultHtml(c, t.result)}<p class="muted small">${esc(t.by)}, ${esc(P().fmtDate(t.at))} &middot; ${t.usage.engine ? `${esc(t.usage.engine)}, ` : ''}${esc(t.usage.model)} &middot; ${esc(t.usage.input + t.usage.output)} tokens${t.usage.searches ? ` &middot; ${esc(t.usage.searches)} searches` : ''}</p></section>`).join('')}
      ${a.state === 'failed' ? `<div class="alert alert-err">${esc(a.error)}</div>` : ''}
      ${a.state === 'running' ? '<section class="card card-pad"><span class="pill st-Running">Analysing</span> <span class="muted">It can take several minutes. You can leave this page.</span></section>'
        : can ? `<section class="card card-pad"><div class="field"><label for="aiMsg">${a.turns.length ? 'Answer or ask something' : 'Add context or a question (optional)'}</label><textarea id="aiMsg" rows="4" maxlength="6000" placeholder="${a.turns.length ? 'Paste here the output it asked for if it is short. Import logs in the Evidence tab.' : 'e.g. The switches were updated that night.'}"></textarea></div>
          <div class="rca-gap"><button class="btn btn-primary" id="aiPrev">Review what will be sent</button> <span class="muted small">Nothing leaves the portal until you accept it.</span></div></section>`
        : `<p class="muted">${c.status !== 'Open' ? 'The case is closed.' : 'The AI is not enabled for your role.'}</p>`}`;
    bindEv(el);
    if (a.state === 'running') {
      poll = setInterval(async () => { try { const n = await P().api(url(c.id), { background: true }); if (n.ai.state !== 'running') { clearInterval(poll); if (location.hash.includes(`${c.id}/ai`)) P().route(); } } catch { /* next round */ } }, 4000);
    }
    if ($('aiPrev')) $('aiPrev').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; b.disabled = true;
      try { preview(c, $('aiMsg').value, await P().api(url(c.id, '/ai/preview'), { method: 'POST', body: { message: $('aiMsg').value } })); } catch (e) { P().toast(e.message, 6000); }
      b.disabled = false;
    });
  }
  function preview(c, message, p) {
    const m = P().modal(`<h2 class="section-title">Review before sending</h2>
      ${engineBar(p.engine)}
      <p>${esc(p.events)} of ${esc(p.totalEvents)} events of the case are included${p.events < p.totalEvents ? ': the most important ones that fit in the engine' : ''}.${p.engine.webSearch ? ` It can search the web, only on: ${esc(p.domains.join(', '))}.` : ''}</p>
      ${p.engine.anonymize ? `<div class="alert alert-info">${p.mask.length} names and addresses were replaced. Customer names or data inside free text cannot always be recognised: read the text.</div>` : '<div class="alert alert-warn">Anonymisation is off: server names, addresses and accounts are sent as they are.</div>'}
      <textarea class="mono rca-prev" readonly aria-label="Text to send">${esc(p.text)}</textarea>
      ${p.mask.length ? `<details><summary>Replaced values (${p.mask.length}), only in the portal</summary><div class="rca-mask mono small">${p.mask.map((x) => `${esc(x.token)} = ${esc(x.real)}`).join('<br>')}</div></details>` : ''}
      <details><summary>Fixed instructions</summary><pre class="rca-cmd">${esc(p.system)}</pre></details>
      <div id="pvErr"></div><div class="modal-actions"><button class="btn" id="pvNo">Cancel</button><button class="btn btn-primary" id="pvGo">Send and analyse</button></div>`);
    m.el.querySelector('.modal').classList.add('modal-wide');
    m.el.querySelector('#pvNo').addEventListener('click', m.close);
    m.el.addEventListener('keydown', (e) => { if (e.key === 'Escape') m.close(); });
    m.el.querySelector('#pvGo').addEventListener('click', async (ev) => {
      const b = ev.currentTarget; b.disabled = true;
      try { await P().api(url(c.id, '/ai'), { method: 'POST', body: { message, hash: p.hash } }); m.close(); P().route(); }
      catch (e) { m.el.querySelector('#pvErr').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; b.disabled = false; }
    });
  }

  /* ---------------- conclusion ---------------- */
  async function report(el, c) {
    const k = c.conclusion || { cause: '', actions: '' }; const open = c.status === 'Open';
    el.innerHTML = `<section class="card card-pad"><div id="cMsg"></div>
        <div class="field"><label for="cCause">Root cause</label><textarea id="cCause" rows="5" maxlength="6000" ${open ? '' : 'readonly'} placeholder="What failed, why, and how it was proved. If it could not be determined, write what was discarded.">${esc(k.cause)}</textarea></div>
        <div class="field rca-gap"><label for="cAct">Corrective and preventive actions</label><textarea id="cAct" rows="5" maxlength="6000" ${open ? '' : 'readonly'} placeholder="One per line">${esc(k.actions)}</textarea></div>
        <div class="actions rca-gap">${open ? '<button class="btn btn-primary" id="cSave">Save</button><button class="btn" id="cClose">Save and close the case</button>' : '<button class="btn" id="cOpen">Reopen</button>'}</div></section>
      <section class="card card-pad"><h2 class="section-title">Report</h2><p>Summary, cause, actions, evaluated causes, timeline, evidence and references. It contains real server names.</p>
        <div class="actions"><a class="btn" href="${url(c.id, '/report/docx')}">Word (.docx)</a><a class="btn" href="${url(c.id, '/report/html')}" target="_blank" rel="noopener">Open as HTML</a></div></section>`;
    const save = async (extra) => {
      try { await P().api(url(c.id), { method: 'POST', body: { conclusion: { cause: $('cCause').value, actions: $('cAct').value }, ...extra } }); P().toast('Saved.'); P().route(); }
      catch (e) { $('cMsg').innerHTML = `<div class="alert alert-err">${esc(e.message)}</div>`; }
    };
    if (open) { $('cSave').addEventListener('click', () => save({})); $('cClose').addEventListener('click', () => save({ status: 'Closed' })); }
    else $('cOpen').addEventListener('click', async () => { try { await P().api(url(c.id), { method: 'POST', body: { status: 'Open' } }); P().route(); } catch (e) { P().toast(e.message); } });
  }

  /* ---------------- Admin > RCA ---------------- */
  const AUTH = { key: 'API key', bearer: 'API key or token (Bearer)', apikey: 'API key (api-key header)', basic: 'User and password', none: 'No credential' };
  async function adminTab(el, editing, tested) {
    const d = await P().api('api/admin/rca'); const s = d.settings;
    const cat = {}; d.catalog.forEach((x) => { cat[x.id] = x; });
    let cur = editing || s.active;
    const chk = (id, on, l) => `<label class="toggle"><input type="checkbox" id="${id}" ${on ? 'checked' : ''}> ${l}</label>`;
    const names = {}; d.catalog.forEach((x) => { names[x.id] = `${x.name}${x.id === s.active ? (s.enabled ? ' - in use' : ' - selected') : s.engines[x.id].configured ? ' - configured' : ''}`; });
    const act = s.engines[s.active];
    el.innerHTML = `<section class="card card-pad stack"><h2 class="section-title">AI engine</h2>
      ${s.enabled ? engineBar({ name: act.name, model: act.model, service: act.host, location: act.location, webSearch: s.search, anonymize: s.anonymize }) : '<div class="alert alert-info">The AI is off. The analysis works without it. With it, users ask questions and get requests for the data that is missing.</div>'}
      <div class="field"><label for="aEng">Engine to configure</label><select id="aEng">${opts(names, cur)}</select></div>
      <div id="aEngine" class="stack"></div>
      <h3>For every engine</h3>
      ${chk('aEn', s.enabled, 'Enable the AI')}
      ${chk('aAnon', s.anonymize, 'Replace server names, addresses, accounts and domains before sending')}
      ${chk('aWeb', s.webSearch, 'Search the official vendor sites, with the engines that can')}
      <div class="fields">
        <div class="field"><label for="aLang">Language of the answers</label><input id="aLang" type="text" value="${esc(s.language)}"></div>
        <div class="field"><label for="aMax">Output limit (tokens)</label><input id="aMax" type="number" min="2000" max="64000" value="${esc(s.maxTokens)}"></div>
        <div class="field"><label for="aTime">Timeout (minutes)</label><input id="aTime" type="number" min="1" max="30" value="${esc(s.timeoutMinutes)}"></div>
        <div class="field"><label for="aSearch">Web searches per analysis</label><input id="aSearch" type="number" min="0" max="20" value="${esc(s.maxSearches)}"></div>
        <div class="field wide"><label for="aDom">Sites it may search</label><textarea id="aDom" rows="3" class="mono">${esc(s.domains.join('\n'))}</textarea></div></div>
      <div><b>Who can use it</b><div class="checks">${d.roles.map((r) => `<label class="toggle"><input type="checkbox" name="aRole" value="${esc(r)}" ${s.roles.includes(r) ? 'checked' : ''}> ${esc(r)}</label>`).join('')}</div></div>
      <div id="aMsg" role="status"></div>
      <div class="actions"><button class="btn btn-primary" id="aUse"></button><button class="btn" id="aTest">Save and test</button></div></section>
      <section class="card card-pad rca-gap"><h2 class="section-title">Rule library</h2><p>${esc(d.rules)} rules and ${esc(d.references)} vendor references. Add your own as JSON files in <span class="mono">data/rca/rules</span> (see docs/rca.md).</p>${d.ruleErrors.length ? `<div class="alert alert-err">${esc(d.ruleErrors.join('; '))}</div>` : ''}</section>`;
    const show = (kind, text) => { $('aMsg').innerHTML = `<div class="alert alert-${kind}">${esc(text)}</div>`; };
    const testHtml = (t) => (t.state === 'done' ? `<div class="alert alert-${t.ok ? 'ok' : t.message.startsWith('Connected') ? 'info' : 'err'}">Last test, ${esc(P().fmtDate(t.at))}: ${esc(t.message)}</div>` : '');
    const engine = () => {
      const c = cat[cur]; const e = s.engines[cur]; const t = d.tests[cur] || {};
      const models = [...new Set([...(t.models || []), ...c.models])];
      $('aEngine').innerHTML = `<p class="muted">${esc(c.help)}</p>
        <div class="fields">
          <div class="field"><label for="aUrl">Address</label><input id="aUrl" type="text" class="mono" autocomplete="off" value="${esc(e.baseUrl)}" placeholder="${esc(c.example)}"><div class="help">Example: ${esc(c.example)}</div></div>
          <div class="field"><label for="aModel">Model</label><input id="aModel" type="text" list="aModels" autocomplete="off" value="${esc(e.model)}"><datalist id="aModels">${models.map((m) => `<option value="${esc(m)}"></option>`).join('')}</datalist><div class="help">${models.length ? `Suggestions: ${esc(models.slice(0, 4).join(', '))}${models.length > 4 ? '...' : ''}` : 'Leave it empty and test the connection to list the models.'}</div></div>
          <div class="field"><label for="aAuth">Sign-in</label><select id="aAuth">${opts(Object.fromEntries(c.auth.map((k) => [k, AUTH[k]])), e.auth)}</select></div>
          <div class="field" id="aUserF"><label for="aUser">User name</label><input id="aUser" type="text" autocomplete="off" value="${esc(e.username)}"></div>
          <div class="field" id="aKeyF"><label for="aKey" id="aKeyL"></label><input id="aKey" type="password" autocomplete="new-password" placeholder="${e.keySet ? 'Saved. Write a new one to replace it.' : 'Not set'}"><div class="help">Encrypted in the vault (${esc(e.keyId)}).</div></div>
          <div class="field"><label for="aCtx">Context (tokens)</label><input id="aCtx" type="number" min="8000" max="2000000" value="${esc(e.contextTokens)}"><div class="help">The portal sends only what fits. It must not be more than the model accepts.</div></div></div>
        ${tested === cur ? '' : testHtml(t)}`;
      const sync = () => { const v = $('aAuth').value; $('aUserF').hidden = v !== 'basic'; $('aKeyF').hidden = v === 'none'; $('aKeyL').textContent = v === 'basic' ? 'Password' : 'API key'; };
      $('aAuth').addEventListener('change', sync); sync();
      $('aUse').textContent = cur === s.active ? 'Save' : 'Save and use this engine';
    };
    engine();
    $('aEng').addEventListener('change', () => { cur = $('aEng').value; $('aMsg').innerHTML = ''; engine(); });
    const save = (activate) => {
      const body = { engine: cur, activate, baseUrl: $('aUrl').value, model: $('aModel').value, auth: $('aAuth').value, username: $('aUser').value, contextTokens: $('aCtx').value,
        enabled: $('aEn').checked, language: $('aLang').value, maxTokens: $('aMax').value, timeoutMinutes: $('aTime').value, maxSearches: $('aSearch').value,
        domains: $('aDom').value, anonymize: $('aAnon').checked, webSearch: $('aWeb').checked, roles: [...document.querySelectorAll('input[name="aRole"]:checked')].map((e) => e.value) };
      /* A test must not switch on an engine that is not complete yet. */
      if (!activate) body.enabled = s.enabled;
      if ($('aKey').value && $('aAuth').value !== 'none') body.apiKey = $('aKey').value;
      return P().api('api/admin/rca', { method: 'POST', body });
    };
    const busy = (on) => { $('aUse').disabled = on; $('aTest').disabled = on; $('aEng').disabled = on; };
    $('aUse').addEventListener('click', async () => {
      busy(true);
      try { await save(true); P().toast('Saved.'); await adminTab(el, cur); } catch (e) { show('err', e.message); busy(false); }
    });
    $('aTest').addEventListener('click', async () => {
      const id = cur; busy(true);
      try {
        await save(false); show('info', 'Testing. A local model can take minutes to load.');
        await P().api(`api/admin/rca/test/${id}`, { method: 'POST' });
        let t = { state: 'running' };
        while (t.state === 'running') {
          await new Promise((r) => { setTimeout(r, 1500); });
          if (!$('aTest') || !location.hash.includes('admin/rca')) return;
          t = await P().api(`api/admin/rca/test/${id}`, { background: true });
        }
        if (!location.hash.includes('admin/rca')) return;
        await adminTab(el, id, id);
        if (t.state === 'none') { $('aMsg').innerHTML = '<div class="alert alert-err">The test ended without a result. See the logs of the portal.</div>'; } else $('aMsg').innerHTML = testHtml(t);
      } catch (e) { if ($('aMsg')) { show('err', e.message); busy(false); } }
    });
  }

  window.PortalRca = { view, adminTab };
})();
