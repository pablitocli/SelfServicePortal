import { useEffect, useId, useRef, useState, type ReactNode } from 'react';
import css from './shell.module.css';

/** Button with a small panel of links and buttons. Escape, a click outside or leaving with Tab closes it. */
export function Menu({ label, trigger, className, children }: { label?: string; trigger: ReactNode; className?: string; children: ReactNode }) {
  const [open, setOpen] = useState(false);
  const box = useRef<HTMLDivElement>(null);
  const button = useRef<HTMLButtonElement>(null);
  const id = useId();
  useEffect(() => {
    if (!open) return;
    const away = (e: Event) => { if (!box.current?.contains(e.target as Node)) setOpen(false); };
    const esc = (e: KeyboardEvent) => { if (e.key === 'Escape') { setOpen(false); button.current?.focus(); } };
    document.addEventListener('pointerdown', away); document.addEventListener('focusin', away); document.addEventListener('keydown', esc);
    return () => { document.removeEventListener('pointerdown', away); document.removeEventListener('focusin', away); document.removeEventListener('keydown', esc); };
  }, [open]);
  return (
    <div className={css.menuBox} ref={box}>
      <button ref={button} type="button" className={className} aria-label={label} aria-expanded={open} aria-controls={id} onClick={() => setOpen(!open)}>{trigger}</button>
      {open && <div id={id} className={css.menu} onClick={(e) => { if ((e.target as Element).closest('a, button')) setOpen(false); }}>{children}</div>}
    </div>
  );
}
