import { describe, expect, it } from 'vitest';
import type { Me } from '../api/types';
import { brandVars } from '../design/brand';
import { contrast, textOn } from '../design/contrast';
import tokens from '../design/tokens.css?raw';
import { nameFields } from '../legacy/accessibleNames';
import { restoreInlineStyles } from '../legacy/inlineStyles';
import { buildCommands, search } from '../shell/commands';
import { isOwned, pageOf, visibleAdmin, visiblePages } from '../shell/nav';

const me = (roles: string[], permissions: Me['permissions'] = [], features = { rca: true, migration: false }): Me => ({ user: { username: 'u', name: 'U', roles }, permissions, features });

describe('navigation follows the permissions of the user', () => {
  it('a requester sees no infrastructure, approvals, migration or administration', () => expect(visiblePages(me(['Requester'])).map((p) => p.route)).toEqual(['home', 'catalog', 'requests', 'rca']));
  it('an approver sees the infrastructure, the approvals and every request', () => expect(visiblePages(me(['Requester', 'Approver'])).map((p) => p.route)).toEqual(['home', 'catalog', 'requests', 'vcenter', 'veeam', 'alerts', 'approvals', 'all', 'rca']));
  it('a vault administrator only sees the Vault tab', () => expect(visibleAdmin(me(['VaultAdmin'], ['vault.manage'])).map((t) => t.id)).toEqual(['vault']));
  it('addresses of the current interface keep their page', () => {
    expect(pageOf('')).toEqual({ route: 'home', detail: false });
    expect(pageOf('#/vcenter/DC1/vms')).toEqual({ route: 'vcenter', detail: false });
    expect(['', '#/home', '#/alerts', '#/catalog', '#/account', '#/nothing'].map(isOwned)).toEqual([true, true, true, false, false, false]);
    expect(pageOf('#/item/vm-power/from/REQ-1')).toEqual({ route: 'catalog', detail: true });
    expect(pageOf('#/requests/REQ-1')).toEqual({ route: 'requests', detail: true });
    expect(pageOf('#/admin/vault')).toEqual({ route: 'admin', detail: false });
    expect(pageOf('#/unknown/x')).toEqual({ route: 'catalog', detail: false });
  });
});

describe('command palette', () => {
  const items = [{ id: 'a', name: 'vSphere health report', category: 'Reports', summary: 'snapshots older than N days' }, { id: 'b', name: 'Snapshot cleanup', category: 'Datacenter operations', summary: '' }];
  const all = buildCommands(me(['Requester']), items, [{ id: 'REQ-9', itemName: 'VM power action', target: 'WEB01', status: 'Failed', updatedAt: '' }], { Failed: 'Failed' }, []);
  it('puts a match in the name first', () => expect(search(all, 'snapshot').map((c) => c.label)).toEqual(['Snapshot cleanup', 'vSphere health report']));
  it('finds a request by number and by target', () => { expect(search(all, 'req-9')).toHaveLength(1); expect(search(all, 'web01')).toHaveLength(1); });
  it('never offers what the user cannot open', () => { expect(search(all, 'vault')).toEqual([]); expect(search(all, 'approvals')).toEqual([]); });
});

describe('colors', () => {
  const theme = (block: string) => Object.fromEntries([...block.matchAll(/--u-([\w-]+):\s*(#[0-9A-Fa-f]{6})/g)].map((m) => [m[1]!, m[2]!]));
  const light = theme(tokens.slice(tokens.indexOf(':root {'), tokens.indexOf(':root[data-theme="dark"]')));
  const dark = { ...light, ...theme(tokens.slice(tokens.indexOf(':root[data-theme="dark"]'))) };
  for (const [name, t] of [['light', light], ['dark', dark]] as const) {
    it(`${name}: every text color reaches 4.5:1 on every surface`, () => {
      for (const fg of ['text', 'muted', 'link', 'ok', 'warn', 'err']) for (const bg of ['bg', 's1', 's2', 'hover']) expect(contrast(t[fg]!, t[bg]!), `${fg} on ${bg}`).toBeGreaterThanOrEqual(4.5);
      for (const s of ['ok', 'warn', 'err']) expect(contrast(t[s]!, t[`${s}-bg`]!), `${s} on its background`).toBeGreaterThanOrEqual(4.5);
      expect(contrast(t.link!, t.sel!)).toBeGreaterThanOrEqual(4.5);
      expect(contrast(t['on-accent']!, t.accent!)).toBeGreaterThanOrEqual(4.5);
    });
    it(`${name}: field borders reach 3:1`, () => { for (const bg of ['bg', 's1']) expect(contrast(t.field!, t[bg]!)).toBeGreaterThanOrEqual(3); });
  }
  it('a customized accent keeps its text readable', () => {
    expect(textOn('#FFD400')).toBe('#0F172A');
    expect(brandVars('#FFD400', 'light')).not.toHaveProperty('--u-link');
    expect(brandVars('#2F6FB8', 'light')).toEqual({});
  });
});

describe('names of the fields of the current screens', () => {
  it('uses the label next to the field, then the placeholder, and keeps the names that exist', () => {
    document.body.innerHTML = '<div class="field"><label>Product name</label><input id="a"></div><input id="b" placeholder="Search"><label for="c">Site</label><input id="c">';
    nameFields(document);
    expect(['a', 'b', 'c'].map((i) => document.getElementById(i)!.getAttribute('aria-label'))).toEqual(['Product name', 'Search', null]);
  });
});

describe('inline styles of the current screens', () => {
  it('leaves an element that already has its styles alone', () => {
    document.body.innerHTML = '<p style="color: red">x</p>';
    const stop = restoreInlineStyles();
    expect(document.querySelector('p')!.style.color).toBe('red');
    stop();
  });
});
