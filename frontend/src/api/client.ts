import { queryOptions } from '@tanstack/react-query';
import type { Alerts, CatalogItem, Overview, RequestSummary, Site, SiteDetail, Veeam } from './types';
import { portal } from '../legacy/bridge';

/** Every call goes through the client of web/assets/app.js: one session, one re-authentication dialog and one idle timer
    for both interfaces. It retries GET only, never a call that could start a change twice. */
const get = <T,>(path: string) => portal().api<T>(path);

export const getCatalog = async () => (await get<{ items?: CatalogItem[] }>('api/catalog')).items ?? [];
export const getMyRequests = async () => (await get<{ requests?: RequestSummary[] }>('api/requests?scope=mine')).requests ?? [];

/** Queries of the pages of 3.0. After the first load they repeat every minute in the background, so an open page does not keep an idle session alive. */
const live = <T,>(key: string[], path: string, seconds = 60) => queryOptions({
  queryKey: key,
  queryFn: ({ client, queryKey }) => portal().api<T>(path, { background: client.getQueryData(queryKey) !== undefined }),
  refetchInterval: seconds * 1000
});
export const overviewQuery = live<Overview>(['overview'], 'api/overview');
export const sitesQuery = live<{ sites: Site[] }>(['vcenter'], 'api/infrastructure/vcenter');
export const siteQuery = (site: string) => live<SiteDetail>(['vcenter', site], `api/infrastructure/vcenter/${encodeURIComponent(site)}`);
export const veeamQuery = live<Veeam>(['veeam'], 'api/infrastructure/veeam');
export const alertsQuery = live<Alerts>(['alerts'], 'api/infrastructure/alerts');

export const refreshSite = (site: string) => portal().api<{ started: string[] }>('api/admin/inventory/refresh', { method: 'POST', body: { site } });
export const refreshVeeam = () => portal().api<{ started: boolean }>('api/infrastructure/veeam/refresh', { method: 'POST' });
