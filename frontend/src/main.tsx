import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import './design/tokens.css';
import './legacy/legacy.css';
import { restoreInlineStyles } from './legacy/inlineStyles';
import { keepFieldsNamed } from './legacy/accessibleNames';
import { App } from './shell/App';
import { isOwned } from './shell/nav';

window.PortalOwned = isOwned; // app.js leaves these addresses to this interface
restoreInlineStyles();
const screens = document.getElementById('app');
if (screens) keepFieldsNamed(screens);
// The portal client already retries GET calls that fail on the network.
const client = new QueryClient({ defaultOptions: { queries: { retry: false, refetchOnWindowFocus: false } } });
createRoot(document.getElementById('root')!).render(<StrictMode><QueryClientProvider client={client}><App /></QueryClientProvider></StrictMode>);
