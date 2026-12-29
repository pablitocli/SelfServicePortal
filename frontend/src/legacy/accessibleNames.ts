/** Some fields of the current screens have a <label> without "for", or only a placeholder: screen readers get no name.
    The visible text next to the field becomes its name; nothing changes on screen. */
type Field = HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement;
const FIELDS = 'input:not([type=hidden]), select, textarea';

function nameOf(f: Field): string {
  const clean = (s?: string | null) => (s ?? '').replace(/\s+/g, ' ').trim();
  const box = f.closest('.field, .fx-row, .in-card, td, li');
  return clean(box?.querySelector('label')?.textContent) || clean(f.getAttribute('placeholder')) || clean(f.title)
    || clean(f.closest('.card, section')?.querySelector('h2, h3, .section-title')?.textContent) || clean(f.id || f.name);
}

export function nameFields(root: ParentNode): void {
  for (const f of root.querySelectorAll<Field>(FIELDS)) {
    if (f.labels?.length || f.hasAttribute('aria-label') || f.hasAttribute('aria-labelledby') || f.title) continue;
    const name = nameOf(f);
    if (name) f.setAttribute('aria-label', name);
  }
}

export function keepFieldsNamed(root: Element): () => void {
  let queued = false;
  const run = () => { queued = false; nameFields(root); };
  const watch = new MutationObserver(() => { if (!queued) { queued = true; queueMicrotask(run); } });
  watch.observe(root, { childList: true, subtree: true });
  run();
  return () => watch.disconnect();
}
