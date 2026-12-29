const n1 = new Intl.NumberFormat('en-US', { maximumFractionDigits: 1 }), n0 = new Intl.NumberFormat('en-US', { maximumFractionDigits: 0 });
export const num = (v: number) => n0.format(v);
export const plural = (n: number, one: string, many = `${one}s`) => `${num(n)} ${n === 1 ? one : many}`;
/** 0-100. null when there is no total: "unknown" is not "0 %". */
export const percent = (used: number | null | undefined, total: number | null | undefined) => (used == null || !total ? null : Math.min(100, Math.max(0, Math.round((100 * used) / total))));
export const size = (gb: number) => (gb >= 1024 ? `${n1.format(gb / 1024)} TB` : `${n0.format(gb)} GB`);
export const usedOf = (used: number, total: number) => (total >= 1024 ? `${n1.format(used / 1024)} of ${n1.format(total / 1024)} TB` : `${n0.format(used)} of ${n0.format(total)} GB`);
export const ghz = (used: number, total: number) => `${n1.format(used)} of ${n1.format(total)} GHz`;
export const gb = (bytes: number) => bytes / 1024 ** 3;

export function ago(iso: string | null | undefined, now = Date.now()): string {
  if (!iso) return 'never';
  const m = Math.round((now - Date.parse(iso)) / 60000);
  if (Number.isNaN(m)) return 'never';
  return m < 1 ? 'just now' : m < 60 ? `${m} min ago` : m < 48 * 60 ? `${Math.round(m / 60)} h ago` : `${Math.round(m / 1440)} days ago`;
}
export const when = (iso: string | null | undefined) => (iso ? new Date(iso).toLocaleString('en-GB', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' }) : '-');
export function duration(start: string | null, end: string | null): string {
  if (!start || !end) return '-';
  const s = Math.max(0, Math.round((Date.parse(end) - Date.parse(start)) / 1000));
  return s < 60 ? `${s} s` : s < 3600 ? `${Math.round(s / 60)} min` : `${Math.floor(s / 3600)} h ${Math.round((s % 3600) / 60)} min`;
}
/** Local days, oldest first, today last. */
export function perDay<T>(rows: T[], at: (r: T) => string | null, days: number, now = new Date()): { day: Date; rows: T[] }[] {
  const out = Array.from({ length: days }, (_, i) => ({ day: new Date(now.getFullYear(), now.getMonth(), now.getDate() - (days - 1 - i)), rows: [] as T[] }));
  for (const r of rows) { const t = at(r); if (t) out.find((d) => d.day.toDateString() === new Date(t).toDateString())?.rows.push(r); }
  return out;
}
