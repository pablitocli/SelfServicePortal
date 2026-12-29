import { contrast, isHex, textOn } from './contrast';

/** Accent of a portal without customization (config/portal.config.default.json): it keeps the colors of the design. */
export const DEFAULT_ACCENT = '#2f6fb8';
const SURFACE = { light: '#FFFFFF', dark: '#111827' } as const;
const VARS = ['--u-accent', '--u-accent-hover', '--u-on-accent', '--u-link'];

/** Admin > Customization accent color over the design tokens. Links only take it where it can be read. */
export function brandVars(accent: unknown, theme: 'light' | 'dark'): Record<string, string> {
  if (!isHex(accent) || accent.toLowerCase() === DEFAULT_ACCENT) return {};
  const out: Record<string, string> = { '--u-accent': accent, '--u-accent-hover': accent, '--u-on-accent': textOn(accent) };
  if (contrast(accent, SURFACE[theme]) >= 4.5) out['--u-link'] = accent;
  return out;
}

export function applyBrand(accent: unknown, theme: 'light' | 'dark'): void {
  const vars = brandVars(accent, theme);
  const root = document.documentElement.style;
  for (const v of VARS) if (vars[v]) root.setProperty(v, vars[v]); else root.removeProperty(v);
}
