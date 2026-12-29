import { useSyncExternalStore } from 'react';
import type { Branding, Me } from '../api/types';

/** What web/assets/app.js publishes as window.Portal. */
interface LegacyPortal {
  api<T>(path: string, opts?: { method?: string; body?: unknown; background?: boolean }): Promise<T>;
  state: { me: Me | null; branding?: Branding };
  STATUS_LABEL: Record<string, string>;
  toast(message: string, ms?: number): void;
}
declare global {
  interface Window { Portal?: LegacyPortal; PortalOwned?: (hash: string) => boolean; PortalTheme?: { apply(t: string): void; current(): string | null } }
}

export function portal(): LegacyPortal {
  if (!window.Portal) throw new Error('web/assets/app.js is not loaded.');
  return window.Portal;
}

export interface Snapshot { me: Me | null; branding: Branding; approvals: number }
const EMPTY: Snapshot = { me: null, branding: {}, approvals: 0 };
let snapshot = EMPTY;

function read(): Snapshot {
  const s = window.Portal?.state;
  const n = document.getElementById('approvalCount');
  return { me: s?.me ?? null, branding: s?.branding ?? {}, approvals: n && !n.classList.contains('hidden') ? Number(n.textContent) || 0 : 0 };
}

/** app.js writes the user, the version and the approval count into #compat (hidden): each change is a new snapshot. */
function subscribe(notify: () => void): () => void {
  const update = () => {
    const next = read();
    if (next.me !== snapshot.me || next.branding !== snapshot.branding || next.approvals !== snapshot.approvals) { snapshot = next; notify(); }
  };
  const box = document.getElementById('compat');
  const watch = new MutationObserver(update);
  if (box) watch.observe(box, { subtree: true, childList: true, characterData: true, attributes: true });
  update();
  return () => watch.disconnect();
}
export const usePortal = (): Snapshot => useSyncExternalStore(subscribe, () => snapshot);

export function signOut(): void { document.getElementById('signOut')?.click(); }
