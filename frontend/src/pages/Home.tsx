import { useQuery } from '@tanstack/react-query';
import { overviewQuery } from '../api/client';
import type { Me, Overview, OverviewRequest, Site } from '../api/types';
import { portal } from '../legacy/bridge';
import { AlertRow } from './AlertList';
import { ago, gb, num, perDay, plural, usedOf, when } from './format';
import { Collected, DayBars, Empty, Load, PageHead, Panel, Stat, Status, Usage, type Tone } from './ui';
import css from './pages.module.css';

const TONE: Record<string, Tone> = { Succeeded: 'ok', Failed: 'err', Rejected: 'err', PendingApproval: 'warn', Running: 'run', Queued: 'run', Dispatched: 'run' };
export const RequestStatus = ({ status }: { status: string }) => <Status tone={TONE[status] ?? 'muted'}>{portal().STATUS_LABEL[status] ?? status}</Status>;
const link = (r: OverviewRequest) => `#/requests/${encodeURIComponent(r.id)}`;
const where = (r: OverviewRequest) => r.target || r.site || '-';

/** Adds the totals of the sites that the portal could read. */
export function objects(sites: Site[]) {
  const t = sites.flatMap((s) => (s.totals ? [s.totals] : []));
  const sum = (k: keyof (typeof t)[number]) => t.reduce((n, x) => n + x[k], 0);
  return { read: t.length, clusters: sum('clusters'), hosts: sum('hosts'), hostsConnected: sum('hostsConnected'), hostsMaintenance: sum('hostsMaintenance'), vms: sum('vms'), vmsOn: sum('vmsOn'), datastores: sum('datastores'), networks: sum('networks'), snapshots: sum('snapshots') };
}
export function greeting(o: Overview): string {
  const parts = [o.requests.approvals.length && `${plural(o.requests.approvals.length, 'request')} waiting for your decision`, o.requests.running.length && `${plural(o.requests.running.length, 'job')} running`, o.infrastructure?.alerts.critical && plural(o.infrastructure.alerts.critical, 'critical alert')].filter(Boolean);
  return parts.length ? `${parts.join(', ')}.` : 'Nothing is waiting for you.';
}

function Infrastructure({ infra, me }: { infra: NonNullable<Overview['infrastructure']>; me: Me }) {
  const o = objects(infra.sites), down = o.hosts - o.hostsConnected, v = infra.veeam, first = infra.sites[0]?.site ?? '';
  const connect = me.permissions.includes('connections.manage');
  return (
    <>
      <Panel title="Infrastructure objects" side={infra.sites.length > 0 && <a href="#/vcenter">Open vCenter</a>}>
        {!infra.sites.length ? <Empty>No vCenter is connected yet.{connect && <> <a href="#/admin/vcenters">Connect a vCenter</a></>}</Empty>
          : !o.read ? <Empty>The first collection has not finished. The objects appear here when it does.</Empty> : (
            <div className={css.stats}>
              <Stat value={num(infra.sites.length)} label={infra.sites.length === 1 ? 'vCenter' : 'vCenters'} note={o.read < infra.sites.length ? `${infra.sites.length - o.read} without data` : plural(o.clusters, 'cluster')} tone={o.read < infra.sites.length ? 'warn' : undefined} href="#/vcenter" />
              <Stat value={num(o.hosts)} label="Hosts" note={down ? `${down} not connected` : o.hostsMaintenance ? `${o.hostsMaintenance} in maintenance` : 'All connected'} tone={down ? 'err' : undefined} href={`#/vcenter/${first}/hosts`} />
              <Stat value={num(o.vms)} label="Virtual machines" note={`${num(o.vmsOn)} powered on`} href={`#/vcenter/${first}/vms`} />
              <Stat value={num(o.datastores)} label="Datastores" note={plural(o.networks, 'network')} href={`#/vcenter/${first}/datastores`} />
              <Stat value={num(o.snapshots)} label="Snapshots" note="in all the VMs" href={`#/vcenter/${first}/vms`} />
            </div>
          )}
      </Panel>
      <Panel title="Alerts" span={5} tall side={<a href="#/alerts">All alerts</a>}>
        {infra.alerts.items.length ? <ul className={css.list}>{infra.alerts.items.slice(0, 5).map((a) => <AlertRow key={a.id} a={a} />)}</ul> : <Empty>{o.read ? 'No active alerts.' : 'There is no data to check yet.'}</Empty>}
      </Panel>
      <Panel title="Sites" span={7}>
        {infra.sites.length ? (
          <div className={css.wrap}><table className={css.table}><thead><tr><th scope="col">Site</th><th scope="col" className={css.num}>Hosts</th><th scope="col" className={css.num}>VMs</th><th scope="col">Memory used</th><th scope="col">Datastore space used</th></tr></thead>
            <tbody>{infra.sites.map((s) => (
              <tr key={s.site}><th scope="row"><a href={`#/vcenter/${encodeURIComponent(s.site)}`}>{s.name}</a><div className={css.sm}>{s.failed ? <Status tone="err">Cannot be read</Status> : <Collected at={s.collectedAt} stale={s.stale} running={s.running} />}</div></th>
                {s.totals ? <><td className={css.num}>{num(s.totals.hosts)}</td><td className={css.num}>{num(s.totals.vms)}</td><td><Usage label={`Memory used in ${s.name}`} used={s.totals.memoryUsedGB} total={s.totals.memoryGB} text={usedOf(s.totals.memoryUsedGB, s.totals.memoryGB)} /></td><td><Usage label={`Datastore space used in ${s.name}`} used={s.totals.storageUsedGB} total={s.totals.storageGB} text={usedOf(s.totals.storageUsedGB, s.totals.storageGB)} warn={80} crit={90} /></td></>
                  : <td colSpan={4} className={css.muted}>No data yet</td>}</tr>
            ))}</tbody></table></div>
        ) : <Empty>No sites.</Empty>}
      </Panel>
      <Panel title="Veeam" span={7} side={v.jobs && <a href="#/veeam">Open Veeam</a>}>
        {v.jobs ? (
          <div className={css.pad}>
            {v.state === 'Failed' && <p><Status tone="err">The last collection failed</Status></p>}
            <div className={css.trio}><Stat value={num(v.jobs.success)} label="Succeeded" /><Stat value={num(v.jobs.warning)} label="Warning" /><Stat value={num(v.jobs.failed)} label="Failed" /></div>
            <p className={`${css.muted} ${css.sm}`}>Last result of {plural(v.jobs.total, 'enabled job')}. <Collected at={v.collectedAt} stale={v.stale} /></p>
            {v.repositories && <Usage label="Repository space used" used={gb(v.repositories.totalBytes - v.repositories.freeBytes)} total={gb(v.repositories.totalBytes)} text={`${usedOf(gb(v.repositories.totalBytes - v.repositories.freeBytes), gb(v.repositories.totalBytes))} in ${plural(v.repositories.total, 'repository', 'repositories')}`} warn={80} crit={90} />}
          </div>
        ) : <Empty>{v.state === 'NotConfigured' ? <>Veeam is not connected.{connect && <> <a href="#/admin/migration">Connect Veeam</a></>}</> : v.state === 'Unsupported' ? 'Veeam can only be read from a portal on Windows.' : v.state === 'Failed' ? `Veeam could not be read: ${v.error}` : 'The first collection of Veeam has not finished.'}</Empty>}
      </Panel>
    </>
  );
}

export function Home({ me }: { me: Me }) {
  const q = useQuery(overviewQuery);
  const o = q.data, r = o?.requests;
  const days = perDay(r?.finished ?? [], (x) => x.at, 14);
  const done = days.flatMap((d) => d.rows), ok = done.filter((x) => x.ok).length;
  const hour = new Date().getHours();
  return (
    <div className={css.page}>
      <PageHead title={`Good ${hour < 12 ? 'morning' : hour < 19 ? 'afternoon' : 'evening'}, ${me.user.name || me.user.username}`} sub={o && greeting(o)}>
        {me.features?.rca && <a className={css.btn} href="#/rca/new">Open an RCA case</a>}<a className={`${css.btn} ${css.primary}`} href="#/catalog">Request a service</a>
      </PageHead>
      <Load query={q}>
        {o && r && (
          <div className={css.bento}>
            {r.approvals.length > 0 && <Panel title="Waiting for your decision" side={<a href="#/approvals">All approvals</a>}><ul className={css.list}>{r.approvals.slice(0, 4).map((x) => (
              <li key={x.id} className={css.row}><Status tone="warn">Pending</Status><div className={css.grow}><strong>{x.itemName}</strong><div className={`${css.muted} ${css.sm}`}>{x.target && `${x.target}, `}asked by {x.requester} {ago(x.createdAt)}</div></div><a className={css.btn} href={link(x)} aria-label={`Review ${x.itemName}`}>Review</a></li>
            ))}</ul></Panel>}
            {o.infrastructure && <Infrastructure infra={o.infrastructure} me={me} />}
            <Panel title={r.scope === 'all' ? 'Executions, last 14 days' : 'My executions, last 14 days'} span={7} side={<a href={r.scope === 'all' ? '#/all' : '#/requests'}>View requests</a>}>
              {done.length ? <>
                <div className={css.figures}><Stat value={num(done.length)} label="finished" /><Stat value={`${Math.round((100 * ok) / done.length)}%`} label="succeeded" /><Stat value={num(done.length - ok)} label="failed" /></div>
                <DayBars title="Executions per day" bars={days.map((d) => { const good = d.rows.filter((x) => x.ok).length; return { day: d.day, parts: [{ tone: 'link', label: 'Succeeded', value: good }, { tone: 'err', label: 'Failed', value: d.rows.length - good }] }; })} />
              </> : <Empty>Nothing has finished in the last 14 days.</Empty>}
            </Panel>
            <Panel title="Running now" span={5}>
              {r.running.length ? <ul className={css.list}>{r.running.slice(0, 5).map((x) => <li key={x.id} className={css.row}><RequestStatus status={x.status} /><div className={css.grow}><a href={link(x)}>{x.itemName}</a><div className={`${css.muted} ${css.sm}`}>{where(x)}, {x.requester}, {ago(x.createdAt)}</div></div></li>)}</ul> : <Empty>No jobs are running.</Empty>}
            </Panel>
            <Panel title="Recent activity" span={r.frequent.length ? 7 : 12}>
              {r.recent.length ? <div className={css.wrap}><table className={css.table}><thead><tr><th scope="col">Service</th><th scope="col">Target</th><th scope="col">Status</th><th scope="col">Updated</th></tr></thead><tbody>{r.recent.map((x) => <tr key={x.id}><th scope="row"><a href={link(x)}>{x.itemName}</a></th><td>{where(x)}</td><td><RequestStatus status={x.status} /></td><td className={css.muted}>{when(x.updatedAt)}</td></tr>)}</tbody></table></div> : <Empty>There are no requests yet. <a href="#/catalog">Open the marketplace</a></Empty>}
            </Panel>
            {r.frequent.length > 0 && <Panel title="Services you use most" span={5} side={<a href="#/catalog">Marketplace</a>}><ul className={css.list}>{r.frequent.map((f) => <li key={f.itemId} className={css.row}><a className={css.grow} href={`#/item/${encodeURIComponent(f.itemId)}`}>{f.itemName}</a><span className={`${css.muted} ${css.sm}`}>{plural(f.count, 'request')}</span></li>)}</ul></Panel>}
          </div>
        )}
      </Load>
    </div>
  );
}
