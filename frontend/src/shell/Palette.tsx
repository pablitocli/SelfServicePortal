import { useEffect, useMemo, useRef, useState, type KeyboardEvent } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Search } from 'lucide-react';
import { getCatalog, getMyRequests } from '../api/client';
import type { Me } from '../api/types';
import { portal } from '../legacy/bridge';
import { buildCommands, search, type Command } from './commands';
import css from './shell.module.css';

export function Palette({ me, actions, onClose }: { me: Me; actions: Command[]; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [text, setText] = useState('');
  const [index, setIndex] = useState(0);
  const catalog = useQuery({ queryKey: ['catalog'], queryFn: getCatalog, staleTime: 60_000 });
  const requests = useQuery({ queryKey: ['requests', 'mine'], queryFn: getMyRequests, staleTime: 15_000 });
  const all = useMemo(() => buildCommands(me, catalog.data ?? [], requests.data ?? [], portal().STATUS_LABEL, actions), [me, catalog.data, requests.data, actions]);
  const hits = useMemo(() => search(all, text), [all, text]);
  const active = Math.min(index, hits.length - 1);

  useEffect(() => { dialog.current?.showModal(); }, []);
  useEffect(() => { document.getElementById(`cmd-${active}`)?.scrollIntoView({ block: 'nearest' }); }, [active]);

  const run = (c?: Command) => { if (c) { onClose(); c.run(); } };
  const onKey = (e: KeyboardEvent) => {
    const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
    if (step && hits.length) { e.preventDefault(); setIndex((active + step + hits.length) % hits.length); }
    if (e.key === 'Enter') { e.preventDefault(); run(hits[active]); }
  };
  const failed = catalog.isError || requests.isError;
  return (
    <dialog ref={dialog} className={css.palette} aria-label="Search and commands" onClose={onClose} onClick={(e) => { if (e.target === dialog.current) onClose(); }}>
      <div className={css.paletteIn}>
        <Search size={18} aria-hidden />
        <input autoFocus type="text" role="combobox" aria-expanded aria-controls="cmd-list" aria-autocomplete="list" aria-activedescendant={hits.length ? `cmd-${active}` : undefined}
          aria-label="Search services, pages and requests" placeholder="Search services, pages and requests" value={text} onKeyDown={onKey} onChange={(e) => { setText(e.target.value); setIndex(0); }} />
        <kbd>Esc</kbd>
      </div>
      <ul id="cmd-list" role="listbox" aria-label="Results" className={css.hits}>
        {hits.map((c, i) => (
          <li key={c.id} id={`cmd-${i}`} role="option" aria-selected={i === active} className={css.hit} onPointerMove={() => setIndex(i)} onClick={() => run(c)}>
            <span>{c.label}</span><span className={css.hint}>{c.hint ? `${c.hint}, ` : ''}{c.group}</span>
          </li>
        ))}
      </ul>
      <p className={css.note} role="status">
        {failed ? 'Services or requests could not be loaded. Pages still work.' : catalog.isPending ? 'Loading services' : hits.length ? '' : `Nothing matches "${text}"`}
      </p>
    </dialog>
  );
}
