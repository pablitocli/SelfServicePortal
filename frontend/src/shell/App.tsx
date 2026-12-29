import { useQuery } from '@tanstack/react-query';
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { CircleHelp, LogOut, Menu as MenuIcon, Moon, PanelLeft, Search, Sun, X } from 'lucide-react';
import { alertsQuery } from '../api/client';
import { applyBrand } from '../design/brand';
import { signOut, usePortal } from '../legacy/bridge';
import type { Command } from './commands';
import { LegacyView } from './LegacyView';
import { Menu } from './Menu';
import { Alerts } from '../pages/Alerts';
import { Home } from '../pages/Home';
import { VCenter } from '../pages/VCenter';
import { Veeam } from '../pages/Veeam';
import { isOwned, pageOf, seesInfrastructure, visiblePages } from './nav';
import { Palette } from './Palette';
import { useHash } from './useHash';
import { useTheme } from './useTheme';
import css from './shell.module.css';

const COLLAPSED = 'ssp-nav-collapsed';
const DOCS = 'https://github.com/pablitocli/SelfServicePortal/tree/main/docs';
const initials = (name: string) => name.split(/[\s._-]+/).filter(Boolean).slice(0, 2).map((w) => w[0]!.toUpperCase()).join('') || '?';
const IS_MAC = /Mac|iPhone|iPad/.test(navigator.platform);

/** Title of the open detail (service, request, case): the <h1> that the screen writes. */
function useDetailTitle(hash: string): string {
  const [title, setTitle] = useState('');
  useEffect(() => {
    const app = document.getElementById('app');
    if (!app) return;
    const read = () => setTitle(app.querySelector('h1')?.textContent?.trim() ?? '');
    const watch = new MutationObserver(read);
    watch.observe(app, { childList: true });
    read();
    return () => watch.disconnect();
  }, [hash]);
  return title;
}

export function App() {
  const { me, branding, approvals } = usePortal();
  const hash = useHash();
  const [theme, toggleTheme] = useTheme();
  const [collapsed, setCollapsed] = useState(() => { try { return localStorage.getItem(COLLAPSED) === '1'; } catch { return false; } });
  const [drawer, setDrawer] = useState(false);
  const [palette, setPalette] = useState(false);
  const main = useRef<HTMLElement>(null);
  const { route, detail } = pageOf(hash);
  const detailTitle = useDetailTitle(hash);
  const pages = me ? visiblePages(me) : [];
  const page = route === 'account' ? 'My account' : pages.find((p) => p.route === route)?.label ?? (route === 'home' ? 'Home' : 'Marketplace');
  const product = branding.productName || 'Self-Service Portal';

  const owned = isOwned(hash);
  const locked = !!(me?.session?.mustChangePassword || me?.session?.mfaEnrollRequired);
  const alerts = useQuery({ ...alertsQuery, enabled: !!me && !locked && seesInfrastructure(me) }).data?.alerts.filter((a) => !a.acknowledged) ?? [];
  const counts: Record<string, [number, string]> = { approvals: [approvals, 'pending'], alerts: [alerts.length, 'active'] };

  useEffect(() => { applyBrand(branding.accentColor, theme); }, [branding, theme]);
  useEffect(() => { document.title = `${detail && detailTitle ? detailTitle : page} - ${product}`; }, [page, product, detail, detailTitle]);
  useEffect(() => {
    const moved = (e: HashChangeEvent) => {
      setDrawer(false);
      const from = new URL(e.oldURL).hash, to = new URL(e.newURL).hash;
      if (isOwned(to) && pageOf(from).route === pageOf(to).route) return; // a tab of the same page keeps the focus and the position
      window.scrollTo(0, 0); main.current?.focus({ preventScroll: true });
    };
    window.addEventListener('hashchange', moved);
    return () => window.removeEventListener('hashchange', moved);
  }, []);
  useEffect(() => {
    const key = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        if (!document.querySelector('.modal-backdrop')) setPalette((p) => !p); // never over a dialog of the current screens
      }
      if (e.key === 'Escape') setDrawer(false);
    };
    window.addEventListener('keydown', key);
    return () => window.removeEventListener('keydown', key);
  }, []);

  const collapse = () => setCollapsed((c) => { try { localStorage.setItem(COLLAPSED, c ? '0' : '1'); } catch { /* private mode */ } return !c; });
  const actions = useMemo<Command[]>(() => [
    { id: 'act-theme', group: 'Actions', label: theme === 'dark' ? 'Switch to light mode' : 'Switch to dark mode', words: 'theme', run: toggleTheme },
    { id: 'act-classic', group: 'Actions', label: 'Open the classic interface', run: () => { location.href = `classic${location.hash}`; } },
    { id: 'act-out', group: 'Actions', label: 'Sign out', words: 'logout exit', run: signOut }
  ], [theme, toggleTheme]);
  const closePalette = useCallback(() => setPalette(false), []);
  const skip = () => main.current?.focus();

  return (
    <div className={css.shell} data-collapsed={collapsed || undefined} data-drawer={drawer || undefined}>
      <button type="button" className={css.skip} onClick={skip}>Skip to content</button>
      <aside className={css.side}>
        <div className={css.brand}>
          {branding.logoUrl ? <img src={branding.logoUrl} alt="" /> : <span className={css.mark} aria-hidden>{initials(product).slice(0, 1)}</span>}
          <span className={css.brandName}>{product}</span>
          <button type="button" className={`${css.icon} ${css.onlySmall}`} aria-label="Close menu" onClick={() => setDrawer(false)}><X size={18} aria-hidden /></button>
        </div>
        <nav aria-label="Main">
          {(['', 'Infrastructure', 'Operations', 'System'] as const).map((group) => {
            const list = pages.filter((p) => p.group === group);
            return list.length > 0 && (
              <div key={group || 'top'} className={css.group}>
                {group && <p>{group}</p>}
                {list.map(({ route: r, label, icon: Icon }) => (
                  <a key={r} href={`#/${r}`} aria-current={r === route ? 'page' : undefined} title={collapsed ? label : undefined}>
                    <Icon size={18} strokeWidth={1.7} aria-hidden /><span className={css.label}>{label}</span>
                    {(counts[r]?.[0] ?? 0) > 0 && <span className={css.count} data-critical={(r === 'alerts' && alerts.some((a) => a.severity === 'critical')) || undefined}>{counts[r]![0]}<span className={css.sr}> {counts[r]![1]}</span></span>}
                  </a>
                ))}
              </div>
            );
          })}
        </nav>
        <p className={css.credit}>Designed by @pablitocli<br />Community Version{me?.portal?.version ? `, v${me.portal.version}` : ''}</p>
      </aside>
      <div className={css.scrim} onClick={() => setDrawer(false)} />
      <div className={css.body}>
        <header className={css.top}>
          <button type="button" className={`${css.icon} ${css.onlySmall}`} aria-label="Open menu" onClick={() => setDrawer(true)}><MenuIcon size={18} aria-hidden /></button>
          <button type="button" className={`${css.icon} ${css.onlyWide}`} aria-label={collapsed ? 'Expand menu' : 'Collapse menu'} onClick={collapse}><PanelLeft size={18} aria-hidden /></button>
          <nav aria-label="Breadcrumb" className={css.crumbs}>
            {detail ? <><a href={`#/${route}`}>{page}</a><span aria-hidden>/</span><span aria-current="page">{detailTitle}</span></> : <span aria-current="page">{page}</span>}
          </nav>
          <button type="button" className={css.find} onClick={() => setPalette(true)} aria-keyshortcuts="Control+K Meta+K">
            <Search size={16} aria-hidden /><span>Search or run a command</span><kbd>{IS_MAC ? '⌘ K' : 'Ctrl K'}</kbd>
          </button>
          <button type="button" className={css.icon} aria-label={theme === 'dark' ? 'Switch to light mode' : 'Switch to dark mode'} onClick={toggleTheme}>{theme === 'dark' ? <Sun size={18} aria-hidden /> : <Moon size={18} aria-hidden />}</button>
          <Menu label="Help" className={`${css.icon} ${css.onlyWide}`} trigger={<CircleHelp size={18} aria-hidden />}>
            <a href={DOCS} target="_blank" rel="noopener noreferrer">Documentation on GitHub</a>
            {branding.supportContact && <p>Support: {branding.supportContact}</p>}
          </Menu>
          {me && (
            <Menu className={css.user} trigger={<>
              <span className={css.avatar} aria-hidden>{initials(me.user.name)}</span>
              <span className={css.who}><span>{me.user.name}</span><small>{(me.user.assignedRoles?.length ? me.user.assignedRoles : me.user.roles).join(', ')}</small></span><span className={css.sr}>, account menu</span></>}>
              <a href="#/account">My account</a>
              <a href={`classic${hash}`}>Classic interface</a>
              <button type="button" onClick={signOut}><LogOut size={16} aria-hidden />Sign out</button>
            </Menu>
          )}
        </header>
        <main ref={main} tabIndex={-1} className={css.main}>
          {me && !locked && owned && (route === 'home' ? <Home me={me} /> : route === 'vcenter' ? <VCenter me={me} hash={hash} /> : route === 'veeam' ? <Veeam me={me} /> : <Alerts me={me} />)}
          <LegacyView hidden={owned && !!me} />
        </main>
        {branding.footerText && <footer className={css.foot}>{branding.footerText}</footer>}
      </div>
      {palette && me && <Palette me={me} actions={actions} onClose={closePalette} />}
    </div>
  );
}
