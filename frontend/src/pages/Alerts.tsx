import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { alertsQuery, sitesQuery, veeamQuery } from '../api/client';
import type { Alert, Me } from '../api/types';
import { AlertRow } from './AlertList';
import { plural } from './format';
import { Empty, Load, PageHead, Panel } from './ui';
import css from './pages.module.css';

export const FILTERS: [string, string, (a: Alert) => boolean][] = [
  ['active', 'Active', (a) => !a.acknowledged], ['critical', 'Critical', (a) => !a.acknowledged && a.severity === 'critical'], ['warning', 'Warning', (a) => !a.acknowledged && a.severity === 'warning'],
  ['vcenter', 'vCenter', (a) => !a.acknowledged && a.source === 'vCenter'], ['veeam', 'Veeam', (a) => !a.acknowledged && a.source === 'Veeam'], ['ack', 'Acknowledged', (a) => a.acknowledged]
];

export function Alerts({ me }: { me: Me }) {
  const q = useQuery(alertsQuery), sites = useQuery(sitesQuery).data?.sites, veeam = useQuery(veeamQuery).data;
  const [filter, setFilter] = useState('active');
  const all = q.data?.alerts ?? [], l = q.data?.limits ?? {}, list = all.filter(FILTERS.find(([id]) => id === filter)![2]);
  const active = all.filter((a) => !a.acknowledged);
  // "No alerts" is only true when something was read.
  const read = !!sites?.some((s) => s.hasData) || !!veeam?.collectedAt;
  return (
    <div className={css.page}>
      <PageHead title="Alerts" sub={q.data && (active.length ? `${plural(active.length, 'active alert')}, ${active.filter((a) => a.severity === 'critical').length} critical.` : read ? 'Nothing needs attention.' : undefined)} />
      <Load query={q}>
        <div className={css.chips} role="group" aria-label="Filter">{FILTERS.map(([id, label, test]) => <button key={id} type="button" aria-pressed={id === filter} onClick={() => setFilter(id)}>{label}<span>{all.filter(test).length}</span></button>)}</div>
        <Panel title={FILTERS.find(([id]) => id === filter)![1]}>
          {list.length ? <ul className={css.list}>{list.map((a) => <AlertRow key={a.id} a={a} />)}</ul>
            : <Empty>{all.length || read ? 'No alerts here.' : <>There is no data to check yet: connect a vCenter or Veeam.{me.permissions.includes('connections.manage') && <> <a href="#/admin/vcenters">Connect a vCenter</a></>}</>}</Empty>}
        </Panel>
        <Panel title="What is checked"><div className={css.pad}>
          <p>Triggered vCenter alarms; hosts that are not connected; CPU or memory of a host from {l.hostWarnPercent}% (critical from {l.hostCriticalPercent}%); datastores with less than {l.datastoreWarnFreePercent}% free (critical {l.datastoreCriticalFreePercent}%); clusters without vSphere HA; snapshots older than {l.snapshotMaxDays} days.</p>
          <p>Veeam jobs that failed or ended with warnings; repositories that are not available or have less than {l.repositoryWarnFreePercent}% free (critical {l.repositoryCriticalFreePercent}%); a license that expires in {l.licenseWarnDays} days or less. Data that is out of date is an alert too.</p>
          <p className={css.muted}>An alert ends when its cause ends. The limits are in the "health" section of portal.config.json.</p>
        </div></Panel>
      </Load>
    </div>
  );
}
