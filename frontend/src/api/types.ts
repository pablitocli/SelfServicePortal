export type Permission = 'catalog.manage' | 'security.manage' | 'vault.manage' | 'connections.manage' | 'audit.read' | 'portal.manage';

/** GET api/me */
export interface Me {
  user: { username: string; name: string; roles: string[]; assignedRoles?: string[]; teams?: string[]; local?: boolean };
  permissions: Permission[];
  session?: { mustChangePassword?: boolean; mfaEnrollRequired?: boolean };
  portal?: { name: string; organization: string; version: string };
  features?: { migration?: boolean; rca?: boolean };
}
/** GET api/branding */
export interface Branding { productName?: string; organization?: string; accentColor?: string; logoUrl?: string; footerText?: string; supportContact?: string }
/** GET api/catalog */
export interface CatalogItem { id: string; name: string; category: string; summary: string; tags?: string[] }
/** GET api/requests */
export interface RequestSummary { id: string; itemName: string; target?: string; site?: string; status: string; updatedAt: string }
/** Dates are UTC (ISO 8601). A null means "the portal has not read it", never zero. */
export interface SiteTotals {
  clusters: number; hosts: number; hostsConnected: number; hostsMaintenance: number; vms: number; vmsOn: number; datastores: number; networks: number;
  cpuUsedGHz: number; cpuGHz: number; memoryUsedGB: number; memoryGB: number; storageUsedGB: number; storageGB: number; toolsNotRunning: number; snapshots: number;
}
/** GET api/infrastructure/vcenter */
export interface Site { site: string; name: string; vcenter: string; version: string; collectedAt: string | null; stale: boolean; running: boolean; failed: boolean; error: string; hasData: boolean; warnings: string[]; totals: SiteTotals | null }
export interface Cluster { name: string; status: string; hosts: number; vms: number; ha: boolean | null; drs: boolean | null; cpuUsedGHz: number; cpuGHz: number; memoryUsedGB: number; memoryGB: number }
export interface Host { name: string; cluster: string; status: string; connectionState: string; maintenance: boolean; version: string; build: string; model: string; cpuCores: number; cpuGHz: number; cpuUsedGHz: number; memoryGB: number; memoryUsedGB: number; uptimeDays: number }
export interface Datastore { name: string; type: string; status: string; capacityGB: number; freeGB: number; accessible: boolean; maintenance: boolean }
export interface Vm { name: string; host: string; cluster: string; status: string; powerState: string; numCpu: number; memoryGB: number; storageGB: number; guestOS: string; ip: string; toolsRunning: boolean; snapshots: number; oldestSnapshot: string | null }
export interface CapacityDay { date: string; storageUsedGB: number; storageGB: number; vms: number }
/** GET api/infrastructure/vcenter/:site */
export interface SiteDetail extends Site { clusters?: Cluster[]; hosts?: Host[]; datastores?: Datastore[]; vms?: Vm[]; history?: CapacityDay[] }
/** GET api/infrastructure/veeam */
export interface VeeamLicense { edition?: string; type?: string; status?: string; expiresAt?: string | null }
export interface VeeamJob { name: string; type: string; enabled: boolean; vms: number; lastResult: string; lastRun: string | null; repository: string }
export interface VeeamSession { job: string; type: string; result: string; state: string; start: string | null; end: string | null }
export interface VeeamRepository { name: string; type: string; scaleOut: boolean; extentOf: string; host: string; path: string; freeBytes: number | null; totalBytes: number | null; available: boolean }
export interface VeeamProxy { name: string; host: string; enabled: boolean; maxTasks: number; transportMode: string }
export interface Veeam {
  state: 'NotConfigured' | 'Unsupported' | 'Pending' | 'Failed' | 'Ok'; server: string; running?: boolean; error?: string; collectedAt?: string | null; stale?: boolean; version?: string; license?: VeeamLicense | null; jobCount?: number;
  jobs?: VeeamJob[]; sessions?: VeeamSession[]; repositories?: VeeamRepository[]; proxies?: VeeamProxy[]; warnings?: string[];
}
/** GET api/infrastructure/alerts */
export interface Alert { id: string; severity: 'critical' | 'warning'; source: 'vCenter' | 'Veeam'; site: string; object: string; title: string; detail: string; since: string | null; acknowledged: boolean }
export interface Alerts { alerts: Alert[]; limits: Record<string, number> }
/** GET api/overview. "infrastructure" is null for a user who may not see it. */
export interface OverviewRequest { id: string; itemName: string; status: string; site: string; target: string; requester: string; createdAt: string; updatedAt: string }
export interface Overview {
  generatedAt: string;
  requests: { scope: 'all' | 'mine'; finished: { at: string; ok: boolean }[]; running: OverviewRequest[]; approvals: OverviewRequest[]; recent: OverviewRequest[]; frequent: { itemId: string; itemName: string; count: number }[] };
  infrastructure: null | {
    sites: Site[]; alerts: { critical: number; warning: number; items: Alert[] };
    veeam: Pick<Veeam, 'state' | 'server' | 'error' | 'collectedAt' | 'stale' | 'version' | 'license'> & { jobs?: { total: number; success: number; warning: number; failed: number }; repositories?: { total: number; freeBytes: number; totalBytes: number } };
  };
}
