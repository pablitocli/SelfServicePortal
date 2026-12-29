import { describe, expect, it } from 'vitest';
import type { Overview, Site } from '../api/types';
import { ago, duration, percent, perDay, usedOf } from '../pages/format';
import { greeting, objects } from '../pages/Home';
import { selectRows, type Column } from '../pages/ui';

describe('figures', () => {
  it('without a total there is no percentage', () => { expect(percent(5, 0)).toBeNull(); expect(percent(null, 10)).toBeNull(); expect(percent(43, 48)).toBe(90); });
  it('sizes in the unit of the total', () => { expect(usedOf(512, 2048)).toBe('0.5 of 2 TB'); expect(usedOf(40, 100)).toBe('40 of 100 GB'); });
  it('age and duration', () => {
    const now = Date.parse('2026-12-29T12:00:00Z');
    expect([ago(null, now), ago('2026-12-29T11:46:00Z', now), ago('2026-12-29T03:00:00Z', now), ago('2026-12-20T12:00:00Z', now)]).toEqual(['never', '14 min ago', '9 h ago', '9 days ago']);
    expect(duration('2026-12-29T01:00:00Z', '2026-12-29T02:05:00Z')).toBe('1 h 5 min'); expect(duration('2026-12-29T01:00:00Z', null)).toBe('-');
  });
  it('each row falls on its day; the rest is left out', () => {
    const d = perDay([{ at: new Date(2026, 11, 29, 1).toISOString() }, { at: new Date(2026, 11, 28, 23).toISOString() }, { at: new Date(2026, 10, 1).toISOString() }], (r) => r.at, 3, new Date(2026, 11, 29, 15));
    expect(d.map((x) => x.rows.length)).toEqual([0, 1, 1]);
  });
});

describe('Home', () => {
  const site = (totals: Partial<Site['totals']> | null) => ({ site: 'A', totals } as Site);
  it('adds the sites that were read and counts how many', () => expect(objects([site({ hosts: 2, vms: 10 }), site({ hosts: 1, vms: 5 }), site(null)])).toMatchObject({ read: 2, hosts: 3, vms: 15 }));
  it('says what waits, and nothing when nothing does', () => {
    const o = (approvals: number, critical: number) => ({ requests: { approvals: Array(approvals).fill({}), running: [] }, infrastructure: { alerts: { critical } } }) as unknown as Overview;
    expect(greeting(o(2, 1))).toBe('2 requests waiting for your decision, 1 critical alert.');
    expect(greeting(o(0, 0))).toBe('Nothing is waiting for you.');
  });
});

describe('tables', () => {
  const col: Column<{ n: string; v: number | null }>[] = [{ key: 'n', label: 'N', value: (r) => r.n }, { key: 'v', label: 'V', value: (r) => r.v }];
  const rows = [{ n: 'esx10', v: 5 }, { n: 'esx2', v: null }, { n: 'esx1', v: 9 }];
  const names = (text: string, key: string, desc = false) => selectRows(rows, col, text, { key, desc }).map((r) => r.n);
  it('names in natural order', () => expect(names('', 'n')).toEqual(['esx1', 'esx2', 'esx10']));
  it('what is unknown goes last in both directions', () => { expect(names('', 'v')).toEqual(['esx10', 'esx1', 'esx2']); expect(names('', 'v', true)).toEqual(['esx1', 'esx10', 'esx2']); });
  it('every word must match', () => expect(selectRows(rows, col, 'esx1 9', null).map((r) => r.n)).toEqual(['esx1']));
});
