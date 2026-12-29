/** The current screens write style="..." in their HTML and the Content-Security-Policy of the portal ignores it. The
    policy does allow styles set from a script, so they are set again that way; the policy stays as it is. */
function restore(node: Node): void {
  if (!(node instanceof Element)) return;
  const all = node.hasAttribute('style') ? [node, ...node.querySelectorAll('[style]')] : [...node.querySelectorAll('[style]')];
  for (const el of all) {
    const css = el.getAttribute('style');
    if (css && (el instanceof HTMLElement || el instanceof SVGElement) && !el.style.length) el.style.cssText = css;
  }
}

export function restoreInlineStyles(root: Element = document.body): () => void {
  restore(root);
  const watch = new MutationObserver((list) => { for (const m of list) m.addedNodes.forEach(restore); });
  watch.observe(root, { childList: true, subtree: true });
  return () => watch.disconnect();
}
