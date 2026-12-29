import { useCallback, useState } from 'react';
export type Theme = 'light' | 'dark';
const read = (): Theme => (document.documentElement.getAttribute('data-theme') === 'dark' ? 'dark' : 'light');

/** Same preference as the current interface (web/assets/theme.js, localStorage "ssp-theme"). */
export function useTheme(): [Theme, () => void] {
  const [theme, set] = useState<Theme>(read);
  const toggle = useCallback(() => {
    const next: Theme = read() === 'dark' ? 'light' : 'dark';
    try { localStorage.setItem('ssp-theme', next); } catch { /* private mode */ }
    window.PortalTheme?.apply(next);
    set(next);
  }, []);
  return [theme, toggle];
}
