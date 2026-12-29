import { Activity, Bell, DatabaseBackup, FileClock, House, LayoutGrid, ListChecks, Route, Server, Settings2, ShieldCheck, type LucideIcon } from 'lucide-react';
import type { Me, Permission } from '../api/types';

export interface Page { route: string; label: string; icon: LucideIcon; group: '' | 'Infrastructure' | 'Operations' | 'System'; owned?: true; visible?: (me: Me) => boolean }

const role = (r: string) => (me: Me) => me.user.roles.includes(r);

/** Who sees every VM, host and backup job (Test-PortalInfrastructureAccess in the server, which decides). */
export const seesInfrastructure = (me: Me) => role('Approver')(me) || role('Admin')(me);

/** "owned": drawn by this interface. The others are the screens of web/assets. */
export const PAGES: Page[] = [
  { route: 'home', label: 'Home', icon: House, group: '', owned: true },
  { route: 'catalog', label: 'Marketplace', icon: LayoutGrid, group: '' },
  { route: 'requests', label: 'My requests', icon: FileClock, group: '' },
  { route: 'vcenter', label: 'vCenter', icon: Server, group: 'Infrastructure', owned: true, visible: seesInfrastructure },
  { route: 'veeam', label: 'Veeam', icon: DatabaseBackup, group: 'Infrastructure', owned: true, visible: seesInfrastructure },
  { route: 'alerts', label: 'Alerts', icon: Bell, group: 'Infrastructure', owned: true, visible: seesInfrastructure },
  { route: 'approvals', label: 'Approvals', icon: ShieldCheck, group: 'Operations', visible: role('Approver') },
  { route: 'all', label: 'All requests', icon: ListChecks, group: 'Operations', visible: role('Approver') },
  { route: 'migration', label: 'Migration', icon: Route, group: 'Operations', visible: (me) => !!me.features?.migration },
  { route: 'rca', label: 'Root cause analysis', icon: Activity, group: 'Operations', visible: (me) => !!me.features?.rca },
  { route: 'admin', label: 'Administration', icon: Settings2, group: 'System', visible: (me) => me.permissions.length > 0 }
];
export const visiblePages = (me: Me): Page[] => PAGES.filter((p) => !p.visible || p.visible(me));

/** Tabs of Administration (TABS in web/assets/admin.js), for the command palette. */
const ADMIN: [string, string, Permission[]][] = [
  ['catalog', 'Catalog', ['catalog.manage']], ['datafiles', 'Data files', ['catalog.manage']], ['customization', 'Customization', ['catalog.manage', 'security.manage']],
  ['vcenters', 'vCenter connections', ['connections.manage']], ['clouds', 'Cloud connections', ['connections.manage']], ['migration', 'Migration settings', ['connections.manage']],
  ['rca', 'RCA engines', ['connections.manage']], ['identity', 'Identity', ['security.manage']], ['security', 'Security', ['security.manage']], ['vault', 'Vault', ['vault.manage']],
  ['users', 'Local users', ['security.manage']], ['audit', 'Audit', ['audit.read']], ['portal', 'Portal', ['portal.manage']]
];
export const visibleAdmin = (me: Me) => ADMIN.filter(([, , p]) => p.some((x) => me.permissions.includes(x))).map(([id, label]) => ({ id, label }));

/** Page of a hash: a catalog item belongs to Marketplace, no address is Home. Unknown addresses open Marketplace, as app.js does. */
export function pageOf(hash: string): { route: string; detail: boolean } {
  const [first = '', ...rest] = hash.replace(/^#\/?/, '').split('/');
  if (first === 'item') return { route: 'catalog', detail: true };
  if (first === 'account') return { route: 'account', detail: false };
  if (!first) return { route: 'home', detail: false };
  const page = PAGES.find((p) => p.route === first);
  return { route: page ? first : 'catalog', detail: !!page && !page.owned && first !== 'admin' && rest.some(Boolean) };
}
export const isOwned = (hash: string) => PAGES.some((p) => p.owned && p.route === pageOf(hash).route);
