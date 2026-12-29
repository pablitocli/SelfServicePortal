import type { Alert } from '../api/types';
import { ago } from './format';
import { Status } from './ui';
import css from './pages.module.css';

export function AlertRow({ a }: { a: Alert }) {
  return (
    <li className={css.row}>
      <Status tone={a.severity === 'critical' ? 'err' : 'warn'}>{a.severity === 'critical' ? 'Critical' : 'Warning'}</Status>
      <div className={css.grow}><strong>{a.title}</strong><div className={`${css.muted} ${css.sm}`}>{[a.object !== 'snapshots' && !a.detail.includes(a.object) && a.object, a.detail].filter(Boolean).join('. ')}</div></div>
      <div className={`${css.muted} ${css.sm} ${css.right}`}>{a.source}{a.site ? `, ${a.site}` : ''}{a.since && <div>since {ago(a.since)}</div>}{a.acknowledged && <div>acknowledged in vCenter</div>}</div>
    </li>
  );
}
