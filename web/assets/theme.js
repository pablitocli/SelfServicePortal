/* Light / dark mode: remembered per browser (localStorage), defaults to the operating system preference.
   Loaded in <head> so the page never flashes in the wrong theme. Any element with [data-theme-toggle] switches it. */
(() => {
  'use strict';
  const KEY = 'ssp-theme';
  const read = () => { try { return localStorage.getItem(KEY); } catch { return null; } };
  const write = (v) => { try { localStorage.setItem(KEY, v); } catch { /* private mode */ } };
  const system = () => (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
  const ICON = {
    dark: '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>',
    light: '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>'
  };
  function apply(t) {
    document.documentElement.setAttribute('data-theme', t);
    document.querySelectorAll('[data-theme-toggle]').forEach((b) => {
      b.innerHTML = t === 'dark' ? ICON.light : ICON.dark;
      const label = t === 'dark' ? 'Switch to light mode' : 'Switch to dark mode';
      b.title = label; b.setAttribute('aria-label', label);
    });
  }
  apply(read() || system());
  document.addEventListener('DOMContentLoaded', () => apply(document.documentElement.getAttribute('data-theme')));
  document.addEventListener('click', (e) => {
    if (!e.target.closest('[data-theme-toggle]')) return;
    const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    write(next); apply(next);
  });
  window.PortalTheme = { apply, current: () => document.documentElement.getAttribute('data-theme') };
})();
