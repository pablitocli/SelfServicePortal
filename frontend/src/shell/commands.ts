import type { CatalogItem, Me, RequestSummary } from '../api/types';
import { visibleAdmin, visiblePages } from './nav';

export interface Command { id: string; group: string; label: string; hint?: string; words?: string; run: () => void }
const go = (hash: string) => () => { location.hash = hash; };

export function buildCommands(me: Me, items: CatalogItem[], requests: RequestSummary[], status: Record<string, string>, actions: Command[]): Command[] {
  return [
    ...visiblePages(me).map((p) => ({ id: `page-${p.route}`, group: 'Pages', label: p.label, run: go(`#/${p.route}`) })),
    { id: 'page-account', group: 'Pages', label: 'My account', words: 'password mfa', run: go('#/account') },
    ...items.map((i) => ({ id: `item-${i.id}`, group: 'Services', label: i.name, hint: i.category, words: `${i.summary} ${(i.tags ?? []).join(' ')}`, run: go(`#/item/${encodeURIComponent(i.id)}`) })),
    ...requests.slice(0, 50).map((r) => ({ id: `req-${r.id}`, group: 'My requests', label: r.target ? `${r.itemName}, ${r.target}` : r.itemName, hint: status[r.status] ?? r.status, words: `${r.id} ${r.site ?? ''}`, run: go(`#/requests/${encodeURIComponent(r.id)}`) })),
    ...visibleAdmin(me).map((t) => ({ id: `admin-${t.id}`, group: 'Administration', label: t.label, words: 'admin settings', run: go(`#/admin/${t.id}`) })),
    ...actions
  ];
}

/** Every word must match. A match in the name goes before one in the description; each group keeps its order. */
export function search(all: Command[], text: string, perGroup = 6): Command[] {
  const words = text.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return all.filter((c) => c.group === 'Pages' || c.group === 'Actions');
  const rank = (c: Command) => {
    const label = c.label.toLowerCase(), rest = `${label} ${c.hint ?? ''} ${c.words ?? ''}`.toLowerCase();
    if (!words.every((w) => rest.includes(w))) return -1;
    return label.startsWith(words[0]!) ? 0 : words.every((w) => label.includes(w)) ? 1 : 2;
  };
  const groups = new Map<string, { c: Command; r: number }[]>();
  for (const c of all) { const r = rank(c); if (r >= 0) groups.set(c.group, [...(groups.get(c.group) ?? []), { c, r }]); }
  return [...groups.values()].map((g) => g.sort((a, b) => a.r - b.r)).sort((a, b) => a[0]!.r - b[0]!.r).flatMap((g) => g.slice(0, perGroup).map((x) => x.c));
}
