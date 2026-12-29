#!/usr/bin/env python3
"""Build the static online demo of the portal (no server, sample data, nothing executes).

Output: demo/dist/ - deploy it to any static host (Netlify, GitHub Pages, S3...).
The demo reuses the real web UI (web/assets) and answers /api/* in the browser
with demo/src/demo-mock.js. Usage: python3 tools/build_demo.py [output_dir]
"""
import json
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / 'demo' / 'src'
WEB = ROOT / 'web'
OUT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / 'demo' / 'dist'

# The two places where the real UI talks to the server outside /api/*
PATCHES = {
    'app.js': [
        ("const f = document.createElement('form'); f.method = 'post'; f.action = 'logout'; document.body.appendChild(f); f.submit();",
         "window.labSignOut && window.labSignOut();"),
        ('<a href="api/requests/${encodeURIComponent(r.id)}/reports/${encodeURIComponent(f.name)}" target="_blank" rel="noopener">',
         '<a href="#" data-lab-report="${esc(f.name)}">'),
    ],
}


def migration_data():
    """Migration steps (parsed from modules/Portal.Migration.psm1) + the public view of the migration-* items."""
    mod = (ROOT / 'modules' / 'Portal.Migration.psm1').read_text(encoding='utf-8')
    steps = []
    for line in re.findall(r"^\s*\[ordered\]@\{ id = '[^\n]+$", mod, re.M):
        g = lambda k: (re.search(k + r"\s*=\s*'([^']*)'", line) or [None, ''])[1]
        req = re.search(r"requires\s*=\s*@\(([^)]*)\)", line).group(1)
        steps.append({'id': g('id'), 'order': int(re.search(r'order\s*=\s*(\d+)', line).group(1)), 'phase': g('phase'), 'title': g('title'),
                      'item': g('item') or None, 'requires': re.findall(r"'([^']+)'", req), 'summary': g('summary'),
                      'optional': '$true' in re.search(r'optional\s*=\s*(\$\w+)', line).group(1), 'recovery': 'recovery = $true' in line,
                      'defBound': '$true' in re.search(r'defBound\s*=\s*(\$\w+)', line).group(1)})
    if len(steps) < 14:
        sys.exit('build_demo: could not read the migration steps from Portal.Migration.psm1')
    items = {}
    for f in sorted((ROOT / 'catalog' / 'items').glob('migration-*.json')):
        it = json.loads(f.read_text(encoding='utf-8'))
        items[it['id']] = {k: it.get(k, d) for k, d in (('id', ''), ('version', ''), ('name', ''), ('category', ''), ('icon', 'generic'), ('summary', ''), ('description', ''),
                                                        ('owner', ''), ('tags', []), ('estimatedDuration', ''), ('inputs', []))}
        items[it['id']]['approvalRequired'] = bool(it.get('approval', {}).get('required'))
        items[it['id']]['migrationStep'] = it.get('migration', {}).get('step', '')
    return {'steps': steps, 'items': items}


def version():
    m = re.search(r'^## \[(\d+\.\d+\.\d+)\]', (ROOT / 'CHANGELOG.md').read_text(encoding='utf-8'), re.M)
    return m.group(1) if m else 'dev'


def main():
    if OUT.exists():
        shutil.rmtree(OUT)
    (OUT / 'assets').mkdir(parents=True)

    for name in ('app.js', 'admin.js', 'migration.js', 'branding.js', 'theme.js'):
        text = (WEB / 'assets' / name).read_text(encoding='utf-8')
        for old, new in PATCHES.get(name, []):
            if text.count(old) != 1:
                sys.exit(f'build_demo: patch target not found exactly once in web/assets/{name}: {old[:60]}...')
            text = text.replace(old, new)
        (OUT / 'assets' / name).write_text(text, encoding='utf-8')
    shutil.copy(WEB / 'assets' / 'vendor' / 'qrcode.js', OUT / 'assets' / 'qrcode.js')
    shutil.copy(SRC / 'demo-mock.js', OUT / 'assets' / 'demo-mock.js')
    shutil.copytree(SRC / 'data', OUT / 'data')
    (OUT / 'data' / 'migration.json').write_text(json.dumps(migration_data(), indent=1), encoding='utf-8')
    shutil.copytree(SRC / 'reports', OUT / 'reports')
    shutil.copy(SRC / 'robots.txt', OUT / 'robots.txt')

    index = (WEB / 'index.html').read_text(encoding='utf-8')
    start = index.index('<body>') + len('<body>')
    body = index[start:index.index('<script', start)].strip()
    css = (WEB / 'assets' / 'portal.css').read_text(encoding='utf-8')
    page = (SRC / 'index.template.html').read_text(encoding='utf-8')
    page = page.replace('/*@PORTAL_CSS@*/', css).replace('<!--@PORTAL_BODY@-->', body).replace('@VERSION@', version())
    (OUT / 'index.html').write_text(page, encoding='utf-8')
    print(f'Demo built in {OUT} (version {version()})')


if __name__ == '__main__':
    main()
