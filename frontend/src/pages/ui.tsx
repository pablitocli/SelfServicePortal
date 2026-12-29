import { useMemo, useState, type ReactNode } from 'react';
import { ArrowDown, ArrowUp, Check, CircleX, Clock, LoaderCircle, Search, TriangleAlert, Wrench } from 'lucide-react';
import { ago, num, percent } from './format';
import css from './pages.module.css';

export type Tone = 'ok' | 'warn' | 'err' | 'run' | 'muted';
const ICON = { ok: Check, warn: TriangleAlert, err: CircleX, run: LoaderCircle, muted: Clock };
/** State with an icon and a word: never the color alone. */
export function Status({ tone, children, icon }: { tone: Tone; children: ReactNode; icon?: 'wrench' }) {
  const I = icon ? Wrench : ICON[tone];
  return <span className={`${css.st} ${css[tone]}`}><I size={14} strokeWidth={2.2} aria-hidden />{children}</span>;
}

export function PageHead({ title, sub, children }: { title: string; sub?: ReactNode; children?: ReactNode }) {
  return <div className={css.head}><div><h1>{title}</h1>{sub && <p>{sub}</p>}</div>{children && <div className={css.actions}>{children}</div>}</div>;
}
export function Panel({ title, side, span = 12, tall, children }: { title: string; side?: ReactNode; span?: number; tall?: boolean; children: ReactNode }) {
  return <section className={css.panel} data-span={span} data-tall={tall} aria-label={title}><div className={css.phead}><h2>{title}</h2>{side && <div className={css.sm}>{side}</div>}</div>{children}</section>;
}
export const Empty = ({ children }: { children: ReactNode }) => <div className={css.empty}>{children}</div>;
export const Notice = ({ tone, children }: { tone: 'warn' | 'err' | 'info'; children: ReactNode }) => <div className={`${css.notice} ${css[`n_${tone}`]}`} role={tone === 'err' ? 'alert' : undefined}>{children}</div>;

/** Loading and error of a page. */
export function Load({ query, children }: { query: { data?: unknown; error: Error | null; refetch: () => unknown }; children: ReactNode }) {
  if (query.data === undefined && query.error) return <Notice tone="err"><span>This page could not be read: {query.error.message}</span><button type="button" className={css.btn} onClick={() => query.refetch()}>Try again</button></Notice>;
  if (query.data === undefined) return <div className={css.loading} role="status">Loading...</div>;
  return <>{query.error && <Notice tone="warn">The last update failed ({query.error.message}). You see the previous data.</Notice>}{children}</>;
}

/** Used part of a capacity. The color changes at the limits, and the text says it too. */
export function Usage({ used, total, text, warn = 85, crit = 95, label }: { used: number | null; total: number | null; text: string; warn?: number; crit?: number; label: string }) {
  const p = percent(used, total);
  if (p === null) return <span className={css.muted}>Not available</span>;
  const tone = p >= crit ? 'err' : p >= warn ? 'warn' : '';
  return (
    <div className={css.usage}>
      <div>{tone ? <Status tone={tone}>{p}%</Status> : <span>{p}%</span>}<span className={css.muted}>{text}</span></div>
      <div className={css.bar} role="meter" aria-label={label} aria-valuenow={p} aria-valuemin={0} aria-valuemax={100}><span data-tone={tone || undefined} style={{ width: `${p}%` }} /></div>
    </div>
  );
}

export function Stat({ value, label, note, href, tone }: { value: ReactNode; label: string; note?: ReactNode; href?: string; tone?: Tone }) {
  const body = <><span className={css.big}>{value}</span><span className={css.statLabel}>{label}</span>{note && <span className={`${css.sm} ${tone ? css[tone] : css.muted}`}>{note}</span>}</>;
  return href ? <a className={css.stat} href={href}>{body}</a> : <div className={css.stat}>{body}</div>;
}

export function Collected({ at, stale, running }: { at: string | null | undefined; stale?: boolean; running?: boolean }) {
  if (running) return <Status tone="run">Updating</Status>;
  return stale ? <Status tone="warn">Collected {ago(at)}</Status> : <span className={css.muted}>Collected {ago(at)}</span>;
}

export interface Column<T> { key: string; label: string; value: (r: T) => string | number | null; cell?: (r: T) => ReactNode; num?: boolean }
export function compare(a: string | number | null, b: string | number | null): number {
  if (a === null || a === '') return b === null || b === '' ? 0 : 1;      // what is unknown goes last
  if (b === null || b === '') return -1;
  return typeof a === 'number' && typeof b === 'number' ? a - b : String(a).localeCompare(String(b), 'en', { numeric: true });
}
export function selectRows<T>(rows: T[], columns: Column<T>[], text: string, sort: { key: string; desc: boolean } | null): T[] {
  const words = text.toLowerCase().split(/\s+/).filter(Boolean);
  const list = words.length ? rows.filter((r) => { const all = columns.map((c) => c.value(r) ?? '').join(' ').toLowerCase(); return words.every((w) => all.includes(w)); }) : [...rows];
  const col = sort && columns.find((c) => c.key === sort.key);
  if (col) list.sort((a, b) => { const x = col.value(a), y = col.value(b), r = compare(x, y); return sort.desc && x !== null && x !== '' && y !== null && y !== '' ? -r : r; });
  return list;
}

const PAGE = 25;
/** Table with search, order by any column and pages of 25 rows. */
export function DataTable<T>({ rows, columns, name, rowKey, empty, tools }: { rows: T[]; columns: Column<T>[]; name: string; rowKey: (r: T, i: number) => string; empty: ReactNode; tools?: ReactNode }) {
  const [text, setText] = useState('');
  const [sort, setSort] = useState<{ key: string; desc: boolean } | null>(null);
  const [page, setPage] = useState(0);
  const list = useMemo(() => selectRows(rows, columns, text, sort), [rows, columns, text, sort]);
  const last = Math.max(0, Math.ceil(list.length / PAGE) - 1), at = Math.min(page, last);
  if (!rows.length && !tools) return <Empty>{empty}</Empty>;
  return (
    <>
      <div className={css.tools}>
        <label className={css.search}><Search size={16} aria-hidden /><input type="search" value={text} placeholder={`Search ${name}`} aria-label={`Search ${name}`} onChange={(e) => { setText(e.target.value); setPage(0); }} /></label>
        {tools}
        <span className={`${css.muted} ${css.sm}`} role="status">{list.length === rows.length ? num(rows.length) : `${num(list.length)} of ${num(rows.length)}`}</span>
      </div>
      {list.length ? (
        <div className={css.wrap} tabIndex={0} role="region" aria-label={`Table of ${name}`}>
          <table className={css.table}>
            <thead><tr>{columns.map((c) => {
              const on = sort?.key === c.key;
              return (
                <th key={c.key} scope="col" className={c.num ? css.num : undefined} aria-sort={on ? (sort.desc ? 'descending' : 'ascending') : undefined}>
                  <button type="button" onClick={() => { setSort(on && sort.desc ? null : { key: c.key, desc: on }); setPage(0); }}>{c.label}{on && (sort.desc ? <ArrowDown size={12} aria-hidden /> : <ArrowUp size={12} aria-hidden />)}</button>
                </th>
              );
            })}</tr></thead>
            <tbody>{list.slice(at * PAGE, (at + 1) * PAGE).map((r, i) => (
              <tr key={rowKey(r, at * PAGE + i)}>{columns.map((c, n) => {
                const body = c.cell ? c.cell(r) : c.value(r) ?? '-';
                return n ? <td key={c.key} className={c.num ? css.num : undefined}>{body === '' ? '-' : body}</td> : <th key={c.key} scope="row">{body}</th>;
              })}</tr>
            ))}</tbody>
          </table>
        </div>
      ) : <Empty>{rows.length ? 'Nothing matches the search.' : empty}</Empty>}
      {last > 0 && <div className={css.pager}><button type="button" className={css.btn} disabled={at === 0} onClick={() => setPage(at - 1)}>Previous</button><span>Page {at + 1} of {last + 1}</span><button type="button" className={css.btn} disabled={at === last} onClick={() => setPage(at + 1)}>Next</button></div>}
    </>
  );
}

export interface Bar { day: Date; parts: { tone: 'link' | 'warn' | 'err'; label: string; value: number }[] }
/** Stacked bars per day. The same numbers are in a table for screen readers. */
export function DayBars({ bars, title }: { bars: Bar[]; title: string }) {
  const top = Math.max(1, ...bars.map((b) => b.parts.reduce((s, p) => s + p.value, 0)));
  const text = (b: Bar) => b.parts.map((p) => `${p.value} ${p.label.toLowerCase()}`).join(', ');
  const date = (d: Date) => d.toLocaleDateString('en-GB', { day: 'numeric', month: 'short' });
  return (
    <>
      <div className={css.legend} aria-hidden>{bars[0]?.parts.map((p) => <span key={p.label}><i data-tone={p.tone} />{p.label}</span>)}</div>
      <div className={css.bars} aria-hidden>{bars.map((b) => (
        <div key={+b.day} title={`${date(b.day)}: ${text(b)}`}>
          <div>{[...b.parts].reverse().map((p) => p.value > 0 && <span key={p.label} data-tone={p.tone} style={{ height: `${(100 * p.value) / top}%` }} />)}</div><small>{b.day.getDate()}</small>
        </div>
      ))}</div>
      <table className={css.sr}><caption>{title}</caption><tbody>{bars.map((b) => <tr key={+b.day}><th scope="row">{date(b.day)}</th><td>{text(b)}</td></tr>)}</tbody></table>
    </>
  );
}
