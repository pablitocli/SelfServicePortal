# Interface 3.0

Source of the page that the portal serves at `/next`. The compiled files are in `web/next/app` and are part of the repository, so a server or an installation from the source archive does not need Node.js.

```sh
npm ci
npm test
npm run build     # type check + compile into ../web/next/app; commit the result
```

| Folder | Content |
|---|---|
| `src/shell` | Menu, top bar, command palette (Ctrl+K), navigation and permissions |
| `src/design` | Tokens, brand color, contrast |
| `src/api` | Types and calls; they use the client of `web/assets/app.js` (one session for both interfaces) |
| `src/legacy` | Adapter: the current screens (`web/assets/*.js`) run unchanged inside the shell |

Rules: no inline scripts, styles or `data:` files (Content-Security-Policy `default-src 'self'`), nothing loaded from other sites, and permissions are enforced by the server; the menu only hides what the user cannot open.
