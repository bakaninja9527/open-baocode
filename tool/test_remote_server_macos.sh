#!/usr/bin/env bash
# Exercise both macOS helpers, including x64 via Rosetta on Apple silicon.
# A cold launch can take several seconds. Closing stdin before the replies
# arrive cancels pending work, so keep it open until the last response.
set -euo pipefail

exec python3 -I - "${1:-build/remote}" <<'PY'
import asyncio
import json
from pathlib import Path
import sys
import tempfile

directory = Path(sys.argv[1]).resolve()
version = (directory / 'VERSION').read_text().strip()


async def request(server, number, method, params):
    message = dict(jsonrpc='2.0', id=number, method=method, params=params)
    server.stdin.write((json.dumps(message) + '\n').encode())
    await server.stdin.drain()
    while line := await server.stdout.readline():
        if not line.startswith(b'{'):
            continue
        reply = json.loads(line)
        if reply.get('id') == number:
            if 'error' in reply:
                raise RuntimeError(f'{method}: {reply["error"]}')
            return reply['result']
    raise RuntimeError(f'EOF waiting for {method}')


async def probe(server, arch, root):
    hello = await request(server, 1, 'initialize', {})
    platform = hello['platform']
    if platform['os'] != 'darwin' or platform['arch'] != arch:
        raise RuntimeError(f'unexpected platform: {platform}')
    if not version.startswith(hello['version'].replace('+', '.') + '-'):
        raise RuntimeError(f'helper reports {hello["version"]}, VERSION is {version}')

    root.mkdir()
    sample = root / '测试 file.txt'
    sample.write_text('example\n', encoding='utf-8')
    listing = await request(server, 2, 'fs/list', dict(root=str(root), path=str(root)))
    if listing != [[str(sample), sample.name, False]]:
        raise RuntimeError(f'unexpected folder listing: {listing}')
    content = await request(server, 3, 'fs/read', dict(root=str(root), path=str(sample)))
    if content != 'example\n':
        raise RuntimeError('unexpected file contents')
    server.stdin.close()
    if await server.wait() != 0:
        raise RuntimeError(f'helper exited with {server.returncode}')
    print(f"{arch}: protocol {hello['protocol']}, version, fs/list, fs/read and exit OK")


async def run(arch):
    binary = directory / f'baocode-server-darwin-{arch}'
    binary.chmod(0o755)
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        server = await asyncio.create_subprocess_exec(
            str(binary), '--data', str(base / 'data'),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        )
        try:
            await asyncio.wait_for(probe(server, arch, base / '项目 1'), timeout=30)
        finally:
            if server.returncode is None:
                try:
                    server.kill()
                except ProcessLookupError:
                    pass
                await server.wait()


failed = False
for architecture in ('x64', 'arm64'):
    try:
        asyncio.run(run(architecture))
    except Exception as error:
        print(f'{architecture}: {error!r}', file=sys.stderr)
        failed = True
sys.exit(int(failed))
PY
