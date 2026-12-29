import { useSyncExternalStore } from 'react';
const subscribe = (fn: () => void) => { window.addEventListener('hashchange', fn); return () => window.removeEventListener('hashchange', fn); };
export const useHash = () => useSyncExternalStore(subscribe, () => location.hash);
