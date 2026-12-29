import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { RefreshCw } from 'lucide-react';
import { refreshSite, siteQuery, sitesQuery } from '../api/client';
import type { CapacityDay, Cluster, Datastore, Host, Me, SiteDetail, Vm } from '../api/types';
import { portal } from '../legacy/bridge';
import { ago, ghz, num, percent, plural, size, usedOf } from './format';
import { Collected, DataTable, Empty, Load, Notice, PageHead, Panel, Stat, Status, Usage, type Column } from './ui';
import css from './pages.module.css';

const TABS = [['clusters', 'Clusters'], ['hosts', 'Hosts'], ['datastores', 'Datastores'], ['vms', 'Virtual machines']] as const;
type Tab = (typeof TABS)[number][0];
const yesNo = (v: boolean | null) => (v === null ? 'Not available' : v ? 'On' : 'Off');

export const hostState = (h: Host) => (h.connectionState !== 'Connected' ? { tone: 'err' as const, text: h.connectionState === 'Disconnected' ? 'Disconnected' : 'Not responding' } : h.maintenance ? { tone: 'warn' as const, text: 'Maintenance' } : { tone: 'ok' as const, text: 'Connected' });
const clusters: Column<Cluster>[] = [
  { key: 'name', label: 'Cluster', value: (c) => c.name },
  { key: 'hosts', label: 'Hosts', value: (c) => c.hosts, num: true }, { key: 'vms', label: 'VMs', value: (c) => c.vms, num: true },
  { key: 'ha', label: 'vSphere HA', value: (c) => yesNo(c.ha), cell: (c) => (c.ha === false && c.hosts > 1 ? <Status tone="warn">Off</Status> : yesNo(c.ha)) }, { key: 'drs', label: 'DRS', value: (c) => yesNo(c.drs) },
  { key: 'cpu', label: 'CPU used', value: (c) => percent(c.cpuUsedGHz, c.cpuGHz), cell: (c) => <Usage label={`CPU used in ${c.name}`} used={c.cpuUsedGHz} total={c.cpuGHz} text={ghz(c.cpuUsedGHz, c.cpuGHz)} /> },
  { key: 'mem', label: 'Memory used', value: (c) => percent(c.memoryUsedGB, c.memoryGB), cell: (c) => <Usage label={`Memory used in ${c.name}`} used={c.memoryUsedGB} total={c.memoryGB} text={usedOf(c.memoryUsedGB, c.memoryGB)} /> }
];
const live = (h: Host, used: number) => (h.connectionState === 'Connected' ? used : null); // vCenter gives 0 for a host that it cannot read
const hosts: Column<Host>[] = [
  { key: 'name', label: 'Host', value: (h) => h.name, cell: (h) => <>{h.name}<div className={`${css.muted} ${css.sm}`}>{h.model}</div></> },
  { key: 'state', label: 'State', value: (h) => hostState(h).text, cell: (h) => <Status tone={hostState(h).tone} icon={h.maintenance ? 'wrench' : undefined}>{hostState(h).text}</Status> },
  { key: 'cluster', label: 'Cluster', value: (h) => h.cluster }, { key: 'version', label: 'ESXi', value: (h) => `${h.version} ${h.build}`.trim() },
  { key: 'cpu', label: 'CPU used', value: (h) => percent(live(h, h.cpuUsedGHz), h.cpuGHz), cell: (h) => <Usage label={`CPU used in ${h.name}`} used={live(h, h.cpuUsedGHz)} total={h.cpuGHz} text={ghz(h.cpuUsedGHz, h.cpuGHz)} /> },
  { key: 'mem', label: 'Memory used', value: (h) => percent(live(h, h.memoryUsedGB), h.memoryGB), cell: (h) => <Usage label={`Memory used in ${h.name}`} used={live(h, h.memoryUsedGB)} total={h.memoryGB} text={usedOf(h.memoryUsedGB, h.memoryGB)} /> },
  { key: 'up', label: 'Uptime', value: (h) => (h.connectionState === 'Connected' ? h.uptimeDays : null), cell: (h) => (h.connectionState === 'Connected' ? plural(h.uptimeDays, 'day') : '-'), num: true }
];
const datastores: Column<Datastore>[] = [
  { key: 'name', label: 'Datastore', value: (d) => d.name }, { key: 'type', label: 'Type', value: (d) => d.type },
  { key: 'state', label: 'State', value: (d) => (!d.accessible ? 'Not accessible' : d.maintenance ? 'Maintenance' : 'Accessible'), cell: (d) => (!d.accessible ? <Status tone="err">Not accessible</Status> : d.maintenance ? <Status tone="warn" icon="wrench">Maintenance</Status> : <Status tone="ok">Accessible</Status>) },
  { key: 'used', label: 'Space used', value: (d) => percent(d.capacityGB - d.freeGB, d.capacityGB), cell: (d) => <Usage label={`Space used in ${d.name}`} used={d.capacityGB - d.freeGB} total={d.capacityGB} text={usedOf(d.capacityGB - d.freeGB, d.capacityGB)} warn={80} crit={90} /> },
  { key: 'free', label: 'Free', value: (d) => d.freeGB, cell: (d) => size(d.freeGB), num: true }
];
const vms: Column<Vm>[] = [
  { key: 'name', label: 'VM', value: (v) => `${v.name} ${v.guestOS}`, cell: (v) => <>{v.name}<div className={`${css.muted} ${css.sm}`}>{v.guestOS}</div></> },
  { key: 'power', label: 'Power', value: (v) => (v.powerState === 'PoweredOn' ? 'On' : v.powerState === 'Suspended' ? 'Suspended' : 'Off'), cell: (v) => (v.powerState === 'PoweredOn' ? <Status tone="ok">On</Status> : <span className={css.muted}>{v.powerState === 'Suspended' ? 'Suspended' : 'Off'}</span>) },
  { key: 'ip', label: 'IP address', value: (v) => v.ip }, { key: 'host', label: 'Host', value: (v) => v.host },
  { key: 'cpu', label: 'vCPU', value: (v) => v.numCpu, num: true }, { key: 'mem', label: 'Memory', value: (v) => v.memoryGB, cell: (v) => size(v.memoryGB), num: true }, { key: 'disk', label: 'Storage', value: (v) => v.storageGB, cell: (v) => size(v.storageGB), num: true },
  { key: 'tools', label: 'VMware Tools', value: (v) => (v.powerState !== 'PoweredOn' ? '' : v.toolsRunning ? 'Running' : 'Not running'), cell: (v) => (v.powerState !== 'PoweredOn' ? '-' : v.toolsRunning ? 'Running' : <Status tone="warn">Not running</Status>) },
  { key: 'snap', label: 'Snapshots', value: (v) => v.snapshots, cell: (v) => (v.snapshots ? <>{v.snapshots}<div className={`${css.muted} ${css.sm}`}>oldest {ago(v.oldestSnapshot)}</div></> : '0'), num: true }
];
export const VM_FILTERS: [string, string, (v: Vm) => boolean][] = [['all', 'All', () => true], ['on', 'Powered on', (v) => v.powerState === 'PoweredOn'], ['tools', 'Tools not running', (v) => v.powerState === 'PoweredOn' && !v.toolsRunning], ['snap', 'With snapshots', (v) => v.snapshots > 0]];

/** Line of the space used, with the capacity as the top line. */
function Trend({ days }: { days: CapacityDay[] }) {
  if (days.length < 2) return <Empty>The trend needs at least two days of data. The portal keeps one sample per day.</Empty>;
  const top = Math.max(...days.map((d) => Math.max(d.storageGB, d.storageUsedGB))) || 1, W = 600, H = 120;
  const line = (k: 'storageUsedGB' | 'storageGB') => days.map((d, i) => `${(W * i) / (days.length - 1)},${H - (H * d[k]) / top}`).join(' ');
  const a = days[0]!, z = days.at(-1)!, diff = z.storageUsedGB - a.storageUsedGB;
  return (
    <div className={css.pad}>
      <div className={css.legend}><span><i data-tone="link" />Used, {size(z.storageUsedGB)}</span><span><i data-tone="line" />Capacity, {size(z.storageGB)}</span></div>
      <svg className={css.trend} viewBox={`0 -4 ${W} ${H + 8}`} preserveAspectRatio="none" role="img" aria-label={`Datastore space used from ${a.date} to ${z.date}: ${size(a.storageUsedGB)} to ${size(z.storageUsedGB)}, of ${size(z.storageGB)}`}>
        <polygon points={`0,${H} ${line('storageUsedGB')} ${W},${H}`} /><polyline points={line('storageGB')} data-line="total" vectorEffect="non-scaling-stroke" /><polyline points={line('storageUsedGB')} vectorEffect="non-scaling-stroke" />
      </svg>
      <div className={`${css.between} ${css.muted} ${css.sm}`}><span>{a.date}</span><span>{diff === 0 ? 'No change' : `${diff > 0 ? '+' : '-'}${size(Math.abs(diff))}`} in {days.length} samples</span><span>{z.date}</span></div>
    </div>
  );
}

function Detail({ s, tab }: { s: SiteDetail; tab: Tab }) {
  const [filter, setFilter] = useState('all');
  const t = s.totals;
  if (!t) return <Empty>{s.failed ? 'The portal has not been able to read this vCenter yet.' : 'The first collection has not finished. This page updates by itself.'}</Empty>;
  const move = (e: React.KeyboardEvent) => {
    const step = { ArrowRight: 1, ArrowLeft: -1 }[e.key]; if (!step) return;
    const next = TABS[(TABS.findIndex(([id]) => id === tab) + step + TABS.length) % TABS.length]![0];
    location.hash = `#/vcenter/${encodeURIComponent(s.site)}/${next}`;
    requestAnimationFrame(() => document.getElementById(`tab-${next}`)?.focus());
  };
  const down = t.hosts - t.hostsConnected;
  return (
    <>
      <div className={css.bento}>
        <Panel title="Objects" span={12}><div className={css.stats}>
          <Stat value={num(t.clusters)} label="Clusters" /><Stat value={num(t.hosts)} label="Hosts" note={down ? `${down} not connected` : t.hostsMaintenance ? `${t.hostsMaintenance} in maintenance` : 'All connected'} tone={down ? 'err' : undefined} />
          <Stat value={num(t.vms)} label="Virtual machines" note={`${num(t.vmsOn)} powered on`} /><Stat value={num(t.datastores)} label="Datastores" note={plural(t.networks, 'network')} />
          <Stat value={num(t.snapshots)} label="Snapshots" /><Stat value={num(t.toolsNotRunning)} label="Tools not running" note="powered-on VMs" />
        </div></Panel>
        <Panel title="Use of resources" span={5}><div className={`${css.pad} ${css.stack}`}>
          <div>CPU<Usage label="CPU used" used={t.cpuUsedGHz} total={t.cpuGHz} text={ghz(t.cpuUsedGHz, t.cpuGHz)} /></div>
          <div>Memory<Usage label="Memory used" used={t.memoryUsedGB} total={t.memoryGB} text={usedOf(t.memoryUsedGB, t.memoryGB)} /></div>
          <div>Datastore space<Usage label="Datastore space used" used={t.storageUsedGB} total={t.storageGB} text={usedOf(t.storageUsedGB, t.storageGB)} warn={80} crit={90} /></div>
        </div></Panel>
        <Panel title="Datastore space, by day" span={7}><Trend days={s.history ?? []} /></Panel>
      </div>
      <section className={css.panel} aria-label="Inventory">
        <div className={css.tabs} role="tablist" aria-label="Inventory" onKeyDown={move}>{TABS.map(([id, label]) => <a key={id} id={`tab-${id}`} role="tab" aria-selected={id === tab} aria-controls="tabpanel" tabIndex={id === tab ? 0 : -1} href={`#/vcenter/${encodeURIComponent(s.site)}/${id}`}>{label}<span>{num(s[id]?.length ?? 0)}</span></a>)}</div>
        <div role="tabpanel" id="tabpanel" aria-labelledby={`tab-${tab}`}>
          {tab === 'clusters' && <DataTable key={tab} name="clusters" rows={s.clusters ?? []} columns={clusters} rowKey={(r) => r.name} empty="This vCenter has no clusters." />}
          {tab === 'hosts' && <DataTable key={tab} name="hosts" rows={s.hosts ?? []} columns={hosts} rowKey={(r) => r.name} empty="This vCenter has no hosts." />}
          {tab === 'datastores' && <DataTable key={tab} name="datastores" rows={s.datastores ?? []} columns={datastores} rowKey={(r, i) => `${r.name}${i}`} empty="This vCenter has no datastores." />}
          {tab === 'vms' && <DataTable key={`${tab}${filter}`} name="virtual machines" rows={(s.vms ?? []).filter(VM_FILTERS.find(([id]) => id === filter)![2])} columns={vms} rowKey={(r, i) => `${r.name}${i}`} empty="No virtual machines here."
            tools={<select value={filter} aria-label="Show" onChange={(e) => setFilter(e.target.value)}>{VM_FILTERS.map(([id, label]) => <option key={id} value={id}>{label}</option>)}</select>} />}
        </div>
      </section>
    </>
  );
}

export function VCenter({ me, hash }: { me: Me; hash: string }) {
  const [, wanted = '', part = ''] = hash.replace(/^#\/?/, '').split('/').map(decodeURIComponent);
  const list = useQuery(sitesQuery), cache = useQueryClient();
  const sites = list.data?.sites ?? [];
  const site = sites.find((s) => s.site === wanted)?.site ?? sites[0]?.site ?? '';
  const tab: Tab = TABS.find(([id]) => id === part)?.[0] ?? 'clusters';
  const one = useQuery({ ...siteQuery(site), enabled: !!site });
  const s = one.data, manage = me.permissions.includes('connections.manage');
  const refresh = async () => {
    try { const r = await refreshSite(site); portal().toast(r.started.length ? 'The collection has started. This page updates by itself.' : 'A collection is already running.'); await cache.invalidateQueries({ queryKey: ['vcenter'] }); }
    catch (e) { portal().toast((e as Error).message); }
  };
  return (
    <div className={css.page}>
      <PageHead title="vCenter" sub={s ? <>{s.vcenter}{s.version && `, version ${s.version}`}. <Collected at={s.collectedAt} stale={s.stale} running={s.running} /></> : undefined}>
        {sites.length > 1 && <select aria-label="Site" value={site} onChange={(e) => { location.hash = `#/vcenter/${encodeURIComponent(e.target.value)}/${tab}`; }}>{sites.map((x) => <option key={x.site} value={x.site}>{x.name}</option>)}</select>}
        {manage && site && <button type="button" className={css.btn} onClick={refresh} disabled={s?.running}><RefreshCw size={16} aria-hidden />Refresh</button>}
      </PageHead>
      <Load query={list}>
        {!sites.length ? <Panel title="Connection"><Empty>No vCenter is connected yet.{manage && <> <a href="#/admin/vcenters">Connect a vCenter</a></>}</Empty></Panel> : (
          <Load query={one}>
            {s?.failed && <Notice tone="err"><span>The portal cannot read this vCenter: {s.error}{s.hasData && ` You see the data of ${ago(s.collectedAt)}.`}</span></Notice>}
            {s && s.warnings.length > 0 && <Notice tone="warn"><span>Part of the data could not be read. {s.warnings.join(' ')}</span></Notice>}
            {s && <Detail key={s.site} s={s} tab={tab} />}
          </Load>
        )}
      </Load>
    </div>
  );
}
