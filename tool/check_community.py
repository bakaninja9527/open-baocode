"""Check distribution identity and preserved notices without making requests."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parent.parent
NOTICES = json.loads((ROOT / 'tool/license_inventory.json').read_text())
RETIRED = re.compile(
    rb'\bbaocode[.]dev\b|\bbaocode-dev[/]|\bbaocode-app\b|'
    rb'\bsignpath(?:[.]io|[.]org| Foundation)\b|[?&](?:aff|affiliate)='
    rb'|cloudcode-pa[.]googleapis[.]com|antigravity[/]hub[/]|[/]v1internal:streamGenerateContent'
    rb'|FeaturedUpstream(?:sStrip)?\b|BAOCODE_CHANNEL\b|Open-Open-BaoCode',
    re.IGNORECASE,
)


def check():
    errors = []
    for name, expected in NOTICES.items():
        path = ROOT / name
        if not path.is_file() or hashlib.sha256(
            path.read_bytes().replace(b'\r\n', b'\n')
        ).hexdigest() != expected:
            errors.append(f'Missing or modified component notice: {name}')
    paths = subprocess.check_output(
        ['git', 'ls-files', '-z'], cwd=ROOT
    ).decode().strip('\0').split('\0')
    for name in paths:
        if name.startswith(('packages/bao_screen/ios/', 'packages/bao_screen/macos/')):
            errors.append('Excluded Apple screen plugin in distribution')
        if name in NOTICES or name == 'tool/check_community.py':
            continue
        if name.split('/')[0] in ('site', 'site-worker', 'site-redesign'):
            errors.append(f'Obsolete site content: {name}')
        path = ROOT / name
        if not path.is_file() or path.is_symlink():
            continue
        with path.open('rb') as stream:
            head = stream.read(2048)
            if b'\0' in head:
                continue
            match = RETIRED.search(head + stream.read())
            if match:
                errors.append(f'Obsolete service or promotion in {name}: {match[0]!r}')
    if 'bao_screen' in (ROOT / 'macos/Flutter/GeneratedPluginRegistrant.swift').read_text():
        errors.append('Unexpected Apple screen plugin registration')
    for name, notice in [
        ('windows/runner/Runner.rc', 'Copyright (C) 2026 BaoCode. All rights reserved.'),
        ('macos/Runner/Configs/AppInfo.xcconfig', 'Copyright © 2026 BaoCode. All rights reserved.'),
        ('macos/FinderExtension/Info.plist', 'Copyright © 2026 BaoCode. All rights reserved.'),
    ]:
        if notice not in (ROOT / name).read_text(encoding='utf-8'):
            errors.append(f'Missing original copyright notice in {name}')
    folder = ROOT / 'vendor/windows-bash'
    shell = folder / 'source.tar.gz'
    if hashlib.sha256(shell.read_bytes()).hexdigest() != (folder / 'SHA256SUMS').read_text().split()[0]:
        errors.append('Shell source checksum mismatch')
    with tarfile.open(shell) as source:
        names = set(source.getnames())
        for name in ('LICENSE', 'LICENSE-MIT', 'Cargo.lock', 'bash-exe/src/main.rs',
                     'crates/pi-builtins/LICENSE', 'crates/pi-shell/Cargo.toml'):
            if name not in names:
                errors.append(f'Shell archive is missing {name}')
        for entry in source:
            path = Path(entry.name)
            if not entry.isfile() or path.is_absolute() or '..' in path.parts:
                errors.append(f'Unexpected archive entry {entry.name}')
                continue
            if RETIRED.search(source.extractfile(entry).read()):
                errors.append(f'Obsolete service or promotion in shell source {entry.name}')
    if errors:
        raise SystemExit('\n'.join(errors))
    print(f'Checked {len(paths)} files, {len(NOTICES)} license records and {len(names)} shell sources.')


if __name__ == '__main__':
    check()
