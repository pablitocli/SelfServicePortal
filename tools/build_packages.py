#!/usr/bin/env python3
"""Build the installable packages of a release from a git tag.

Output (in --out). The installable archives extract to a folder without the version (<name>/):
  <name>-<version>-windows.zip     install with packaging/windows/Install-Portal.ps1 (elevated pwsh 7.4)
  <name>-<version>-linux.tar.gz    install with packaging/linux/install.sh (root)
  <name>-<version>-source.zip / .tar.gz   (only for the white-label build: the GitHub release assets)

An edition (branding, logo, environment values) is a folder laid over the release tree with --overlay: its files
replace or add files at the same relative paths (for example config/portal.config.default.json, data/brand/logo.png,
catalog/items/*.json). Nothing in the overlay is committed to this repository.

Usage:
  python3 tools/build_packages.py --tag v1.4.0 --out dist
  python3 tools/build_packages.py --tag v1.4.0 --name AcmeSelfServicePortal --overlay ../acme-overlay --out dist
"""
import argparse
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXCLUDE_TOP = {'.github', 'demo', 'tests', 'frontend', 'netlify.toml'}       # not needed on a server


def run(*args, **kw):
    return subprocess.run(args, check=True, capture_output=True, **kw).stdout


def export_tree(tag, dest):
    data = run('git', '-C', str(ROOT), 'archive', '--format=tar', tag)   # honours .gitattributes (eol)
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        t.extractall(dest)


def apply_overlay(tree, overlay):
    for src in Path(overlay).rglob('*'):
        if src.is_file():
            rel = src.relative_to(overlay)
            dst = Path(tree) / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            data = src.read_bytes()
            if src.suffix.lower() in ('.ps1', '.psm1') and b'\r\n' not in data:
                data = data.replace(b'\n', b'\r\n')                 # same line endings as the release
            dst.write_bytes(data)


def pack(tree, prefix, out_zip=None, out_tgz=None):
    files = sorted(p for p in Path(tree).rglob('*') if p.is_file() and p.relative_to(tree).parts[0] not in EXCLUDE_TOP)
    if out_zip:
        with zipfile.ZipFile(out_zip, 'w', zipfile.ZIP_DEFLATED) as z:
            for p in files:
                z.write(p, f'{prefix}/{p.relative_to(tree).as_posix()}')
    if out_tgz:
        with tarfile.open(out_tgz, 'w:gz') as t:
            for p in files:
                info = t.gettarinfo(str(p), f'{prefix}/{p.relative_to(tree).as_posix()}')
                info.uid = info.gid = 0; info.uname = info.gname = 'root'
                info.mode = 0o755 if p.suffix == '.sh' else 0o644
                with open(p, 'rb') as fh:
                    t.addfile(info, fh)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tag', required=True)
    ap.add_argument('--name', default='self-service-portal')
    ap.add_argument('--overlay')
    ap.add_argument('--out', default=str(ROOT / 'dist'))
    a = ap.parse_args()
    version = a.tag.lstrip('v')
    out = Path(a.out); out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        tree = Path(tmp) / 'tree'; tree.mkdir()
        export_tree(a.tag, tree)
        if a.overlay:
            apply_overlay(tree, a.overlay)
        base = f'{a.name}-{version}'
        # The archives carry the version in their file name only: they extract to <name>/ (no version in the path);
        # the version is in the software (CHANGELOG.md, footer, Admin > Portal).
        pack(tree, a.name, out_zip=out / f'{base}-windows.zip')
        pack(tree, a.name, out_tgz=out / f'{base}-linux.tar.gz')
        if not a.overlay:
            for fmt, ext in (('zip', 'zip'), ('tar.gz', 'tar.gz')):
                run('git', '-C', str(ROOT), 'archive', f'--format={fmt}', f'--prefix={base}/', '-o', str(out / f'{base}-source.{ext}'), a.tag)
    for f in sorted(out.glob(f'{a.name}-{version}*')):
        print(f'{f.name}  {f.stat().st_size // 1024} KB')


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as e:
        sys.exit(f'build_packages: {e.cmd}: {e.stderr.decode(errors="replace")}')
