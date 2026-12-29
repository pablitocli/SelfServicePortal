import { useQuery, useQueryClient } from '@tanstack/react-query';
import { RefreshCw } from 'lucide-react';
import { refreshVeeam, veeamQuery } from '../api/client';
import type { Me, VeeamJob, VeeamProxy, VeeamRepository, VeeamSession } from '../api/types';
import { portal } from '../legacy/bridge';
import { ago, duration, gb, num, percent, perDay, plural, usedOf, when } from './format';
import { Collected, DataTable, DayBars, Empty, Load, Notice, PageHead, Panel, Stat, Status, Usage, type Column } from './ui';
import css from './pages.module.css';

const Result = ({ value, state }: { value: string; state?: string }) => (value === 'Success' ? <Status tone="ok">Success</Status> : value === 'Warning' ? <Status tone="warn">Warning</Status> : value === 'Failed' ? <Status tone="err">Failed</Status>
  : state && state !== 'Stopped' ? <Status tone="run">{state}</Status> : <span className={css.muted}>No result</span>);
const jobs: Column<VeeamJob>[] = [
  { key: 'name', label: 'Job', value: (j) => j.name }, { key: 'type', label: 'Type', value: (j) => j.type },
  { key: 'result', label: 'Last result', value: (j) => j.lastResult, cell: (j) => <Result value={j.lastResult} /> },
  { key: 'run', label: 'Last run', value: (j) => (j.lastRun ? Date.parse(j.lastRun) : null), cell: (j) => (j.lastRun ? <span title={when(j.lastRun)}>{ago(j.lastRun)}</span> : '-') },
  { key: 'objects', label: 'Objects', value: (j) => j.vms, num: true }, { key: 'repo', label: 'Repository', value: (j) => j.repository },
  { key: 'on', label: 'Schedule', value: (j) => (j.enabled ? 'Enabled' : 'Disabled'), cell: (j) => (j.enabled ? 'Enabled' : <span className={css.muted}>Disabled</span>) }
];
const sessions: Column<VeeamSession>[] = [
  { key: 'job', label: 'Job', value: (s) => s.job }, { key: 'result', label: 'Result', value: (s) => s.result || s.state, cell: (s) => <Result value={s.result} state={s.state} /> },
  { key: 'start', label: 'Started', value: (s) => (s.start ? Date.parse(s.start) : null), cell: (s) => when(s.start) },
  { key: 'time', label: 'Duration', value: (s) => (s.start && s.end ? Date.parse(s.end) - Date.parse(s.start) : null), cell: (s) => duration(s.start, s.end), num: true }
];
const used = (r: VeeamRepository) => (r.totalBytes && r.freeBytes !== null ? gb(r.totalBytes - r.freeBytes) : null);
const repositories: Column<VeeamRepository>[] = [
  { key: 'name', label: 'Repository', value: (r) => r.name, cell: (r) => <>{r.name}{r.extentOf && <div className={`${css.muted} ${css.sm}`}>part of {r.extentOf}</div>}</> },
  { key: 'type', label: 'Type', value: (r) => (r.scaleOut ? 'Scale-out' : r.type) },
  { key: 'state', label: 'State', value: (r) => (r.available ? 'Available' : 'Not available'), cell: (r) => (r.available ? <Status tone="ok">Available</Status> : <Status tone="err">Not available</Status>) },
  { key: 'used', label: 'Space used', value: (r) => percent(used(r), r.totalBytes ? gb(r.totalBytes) : null), cell: (r) => <Usage label={`Space used in ${r.name}`} used={used(r)} total={r.totalBytes ? gb(r.totalBytes) : null} text={used(r) === null ? '' : usedOf(used(r)!, gb(r.totalBytes!))} warn={80} crit={90} /> },
  { key: 'host', label: 'Server', value: (r) => r.host }
];
const proxies: Column<VeeamProxy>[] = [
  { key: 'name', label: 'Proxy', value: (p) => p.name }, { key: 'state', label: 'State', value: (p) => (p.enabled ? 'Enabled' : 'Disabled'), cell: (p) => (p.enabled ? <Status tone="ok">Enabled</Status> : <span className={css.muted}>Disabled</span>) },
  { key: 'tasks', label: 'Maximum tasks', value: (p) => p.maxTasks, num: true }, { key: 'mode', label: 'Transport', value: (p) => p.transportMode }
];

export function Veeam({ me }: { me: Me }) {
  const q = useQuery(veeamQuery), cache = useQueryClient(), v = q.data;
  const manage = me.permissions.includes('connections.manage');
  const refresh = async () => {
    try { const r = await refreshVeeam(); portal().toast(r.started ? 'The collection has started. This page updates by itself.' : 'A collection is already running, or Veeam cannot be read from this server.'); await cache.invalidateQueries({ queryKey: ['veeam'] }); }
    catch (e) { portal().toast((e as Error).message); }
  };
  const on = v?.jobs?.filter((j) => j.enabled) ?? [], count = (r: string) => on.filter((j) => j.lastResult === r).length;
  const days = perDay(v?.sessions ?? [], (s) => s.start, 7), l = v?.license;
  const left = l?.expiresAt ? Math.floor((Date.parse(l.expiresAt) - Date.now()) / 86400000) : null;
  return (
    <div className={css.page}>
      <PageHead title="Veeam" sub={v && v.server ? <>{v.server}{v.version && `, version ${v.version}`}. {v.jobs && <Collected at={v.collectedAt} stale={v.stale} running={v.running} />}</> : undefined}>
        {manage && v && !['NotConfigured', 'Unsupported'].includes(v.state) && <button type="button" className={css.btn} onClick={refresh} disabled={v.running}><RefreshCw size={16} aria-hidden />Refresh</button>}
      </PageHead>
      <Load query={q}>
        {v?.state === 'Failed' && <Notice tone="err"><span>The portal cannot read the Veeam server: {v.error}{v.collectedAt && ` You see the data of ${ago(v.collectedAt)}.`}</span></Notice>}
        {v && v.warnings && v.warnings.length > 0 && <Notice tone="warn"><span>Part of the data could not be read. {v.warnings.join(' ')}</span></Notice>}
        {v && (!v.jobs || !v.collectedAt ? <Panel title="Connection"><Empty>{
          v.state === 'NotConfigured' ? <>Veeam is not connected.{manage && <> <a href="#/admin/migration">Connect Veeam</a></>}</>
            : v.state === 'Unsupported' ? 'The state of Veeam can only be read from a portal on Windows with the Veeam Backup & Replication console.'
              : v.state === 'Failed' ? 'There is no earlier data to show.' : 'The first collection has not finished. This page updates by itself.'}</Empty></Panel> : <>
          <div className={css.bento}>
            <Panel title="Backup jobs" span={5}><div className={css.pad}><div className={css.trio}><Stat value={num(count('Success'))} label="Succeeded" /><Stat value={num(count('Warning'))} label="Warning" /><Stat value={num(count('Failed'))} label="Failed" /></div>
              <p className={`${css.muted} ${css.sm}`}>Last result of {plural(on.length, 'enabled job')}{(v.jobCount ?? 0) > v.jobs.length ? `. The server has ${v.jobCount} jobs: the first ${v.jobs.length} are shown` : ''}.</p>
              <dl className={css.kv}><dt>License</dt><dd>{l ? [l.edition, l.type].filter(Boolean).join(', ') || 'Not available' : 'Not available'}</dd><dt>Expires</dt><dd>{left === null ? 'Not available' : left < 0 ? <Status tone="err">Expired {l!.expiresAt!.slice(0, 10)}</Status> : left <= 30 ? <Status tone="warn">In {plural(left, 'day')}</Status> : `${l!.expiresAt!.slice(0, 10)}, in ${plural(left, 'day')}`}</dd></dl></div></Panel>
            <Panel title="Sessions, last 7 days" span={7}>{v.sessions?.length ? <DayBars title="Backup sessions per day" bars={days.map((d) => ({ day: d.day, parts: ([['link', 'Success'], ['warn', 'Warning'], ['err', 'Failed']] as const).map(([tone, label]) => ({ tone, label, value: d.rows.filter((s) => s.result === label).length })) }))} /> : <Empty>No sessions in the last 7 days.</Empty>}</Panel>
          </div>
          <Panel title="Jobs"><DataTable name="jobs" rows={v.jobs} columns={jobs} rowKey={(r, i) => `${r.name}${i}`} empty="This server has no backup jobs." /></Panel>
          <Panel title="Repositories"><DataTable name="repositories" rows={v.repositories ?? []} columns={repositories} rowKey={(r, i) => `${r.name}${i}`} empty="This server has no repositories." /></Panel>
          <div className={css.bento}>
            <Panel title="Session history" span={7}><DataTable name="sessions" rows={v.sessions ?? []} columns={sessions} rowKey={(r, i) => `${r.job}${r.start}${i}`} empty="No sessions in the last 7 days." /></Panel>
            <Panel title="VMware proxies" span={5}><DataTable name="proxies" rows={v.proxies ?? []} columns={proxies} rowKey={(r, i) => `${r.name}${i}`} empty="This server has no VMware proxies." /></Panel>
          </div>
        </>)}
      </Load>
    </div>
  );
}
