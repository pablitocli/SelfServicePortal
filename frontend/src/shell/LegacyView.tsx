import { useLayoutEffect, useRef } from 'react';

/** Puts the element that web/assets/app.js draws in (#app, created by index.html) inside the shell. React never touches its content. */
export function LegacyView({ hidden }: { hidden: boolean }) {
  const slot = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const app = document.getElementById('app');
    if (app && slot.current) slot.current.appendChild(app);
  }, []);
  return <div ref={slot} hidden={hidden} />;
}
