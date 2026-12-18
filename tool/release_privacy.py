"""Fail closed on unreviewed secrets or local state, without printing matched data."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def checksums(rows):
    return {path: digest for digest, path in (row.split("  ", 1) for row in rows.strip().splitlines())}


# Exact upstream localhost fixtures. Never permit one in an installed application.
TLS = checksums("""
706aad45c72dea812048a9d6d807bb0a81e59176e137946f5e7c0cd5e9d41ebd  packages/bao_agent/test/support/tls/server.key
8c43493005c213682b8a0eedf3782a6f741f523252431cf9ce89bdba0fcd2594  test/forge/fixtures/localhost.key
706aad45c72dea812048a9d6d807bb0a81e59176e137946f5e7c0cd5e9d41ebd  test/network/fixtures/server.key
""")
# Gitleaks 8.30.1 sees shortcut names, license hashes, a public extension
# identifier and a redaction test. A one-byte edit requires another review.
REVIEWED = checksums("""
f186f7dab43193c519119f48043ddf62cb0ebda0632c0d080c538390a03b7e71  assets/keymaps/k--kato.intellij-idea-keybindings.json
e1a16cf5718534898aabfa77d4f3e823d1d58caab6a5a84bd7a5b20370e2f81b  assets/keymaps/ms-vscode.atom-keybindings.json
1e16b8d5c218a4472c282fba5dd694bec9f266e91859351dd4866deae3337fcc  assets/keymaps/ms-vscode.sublime-keybindings.json
70f701d30c0e00f51336cec2cc29aba91adf86f03ee413b03df9c552518b7729  browser_extension/manifest.json
f24d66613458e204f53710299ef87ef8b7074eefb4048d92d62998e53e37e321  lib/keybindings/window_keybindings.dart
8118aa303319262252913aa1111878acc3476e0ad476e06a82f6dade41675062  packages/bao_editor/lib/monaco/flutter/editor_keybindings.dart
7b0cee07835d9d4a43c6ade0597eec61b17d4a6b9c2b6353d4249bbd6abd86f5  test/diagnostics/crash_reports_test.dart
e86f0bb3850a9dc31f5111d1ae1e974f516717f726483d698d3416a4746a64ff  tool/license_inventory.json
""")
# Debug certificate material in the upstream trace CLI and a JWT parser
# fixture in Zod. Byte-for-byte matches to the integrity-pinned npm tarballs.
RUNTIME = checksums("""
9ed49c296f2a796a85382f8d51f21243f1a788e365d1c4fd1e67a0db82be9af7  omp/node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js
d626a5ed6c81e087a47bc2b5662e4a441424f21b055da9ad1236d279706771db  omp/node_modules/@oh-my-pi/pi-coding-agent/src/cli/claude-trace-cli.ts
f4ebdab74387516508d0ce96a56979fe06af7e2425dccc13d34c0a229ba3a050  omp/node_modules/zod/src/v4/mini/tests/string.test.ts
""")
PRIVATE = {
    ".git", ".ssh", ".aws", ".gnupg", ".netrc", ".npmrc", ".pypirc", ".git-credentials",
    ".claude", ".claude.json", ".codex", ".gemini", ".omp", ".open-baocode",
    "credentials", "credentials.json", ".credentials.json", "auth.json", "accounts.json",
    "mobile.json", "config-dir.json", "argv.json", "cookies", "cookies.sqlite",
    "login data", "id_rsa", "id_dsa", "id_ed25519", "id_ecdsa", "known_hosts",
    "access_token", "refresh_token", "oauth_creds.json", "tokens.json", "secrets.json",
}
SUFFIX = (".key", ".p8", ".p12", ".pfx", ".jks", ".mobileprovision", ".keychain",
          ".keychain-db", ".db", ".sqlite", ".sqlite3", ".sqlite-wal", ".sqlite-shm", ".log")
# Short prefix filters keep binary scanning cheap. Also check UTF-16 in native binaries.
MARKERS = {
    b"-----BEGIN ": rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----\s+[A-Za-z0-9+/=]{24}",
    b"sk-": rb"\bsk-(?:(?:ant|proj|svcacct)-)?[a-zA-Z0-9_-]{32,}",
    b"gh": rb"\bgh[pousr]_[a-zA-Z0-9]{36}",
    b"github_pat_": rb"github_pat_[A-Za-z0-9_]{50,}",
    b"eyJ": rb"eyJ[\w-]{10,}\.[\w-]{12,}\.[\w-]{16,}",
    b"AIza": rb"AIza[\w-]{35}",
    b"ya29.": rb"ya29\.[\w.-]{32,}",
    b"AKIA": rb"AKIA[A-Z0-9]{16}",
    b"__Secure-": rb"__Secure-(?:authjs|next-auth)\.session-token=[^\s;]{20,}",
}
PATTERNS = [(marker, marker.decode().encode("utf-16-le"), re.compile(pattern))
            for marker, pattern in MARKERS.items()]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_name(name, *, source=False):
    rel = PurePosixPath(name)
    require(name and not rel.is_absolute() and ".." not in rel.parts and "\\" not in name
            and ":" not in name and name == rel.as_posix(), "Unsafe distribution path")
    if source and name in TLS:
        return
    parts = tuple(p.casefold() for p in rel.parts)
    require(not any(p in PRIVATE or p == ".env" or p.startswith(".env.") for p in parts)
            and not parts[-1].endswith(SUFFIX)
            and not (len(parts) > 1 and parts[-2] == "user" and parts[-1] == "settings.json")
            and not (parts[0] in {"backups", "secrets"} or
                     ("secrets" in parts and "node_modules" not in parts))
            and (source or not parts[-1].endswith(".jsonl")),
            "Unexpected local data in distribution")


def check_bytes(block):
    for marker, wide, pattern in PATTERNS:
        if ((marker in block and pattern.search(block))
                or (wide in block and pattern.search(block.replace(b"\x00", b"")))):
            raise ValueError("Credential-like material in payload")


def check_file(path, name, *, source=False):
    check_name(name, source=source)
    if source and name in TLS:
        require(hashlib.sha256(path.read_bytes()).hexdigest() == TLS[name], "Changed TLS test fixture")
        return
    runtime = name.removeprefix("Contents/Resources/")
    if not source and runtime in RUNTIME:
        require(hashlib.sha256(path.read_bytes()).hexdigest() == RUNTIME[runtime],
                "Changed npm debug or test file")
        return
    tail = b""
    with path.open("rb") as stream:
        while data := stream.read(1024 * 1024):
            block = tail + data
            check_bytes(block)
            tail = block[-2048:]


def installed(directory):
    require(directory.is_dir() and not directory.is_symlink(), "Invalid package root")
    directory = directory.resolve()
    count = 0

    def fail(_):
        raise ValueError("Could not inspect installed files")

    for base, dirs, files in os.walk(directory, onerror=fail, followlinks=False):
        for name in dirs + files:
            path = Path(base) / name
            relative = path.relative_to(directory).as_posix()
            if path.is_symlink():
                require(not Path(os.readlink(path)).is_absolute()
                        and path.resolve(strict=True).is_relative_to(directory),
                        "Link outside package")
                check_name(relative)
            elif path.is_dir():
                check_name(relative)
            else:
                require(path.is_file(), "Unexpected package entry")
                check_file(path, relative)
                count += 1
    require(count, "Empty installation")
    print(f"Checked {count} installed files for credentials and profile data.")


def git_snapshot():
    rows = subprocess.check_output(["git", "ls-tree", "-rz", "HEAD"], cwd=ROOT)
    entries = {}
    for row in rows.rstrip(b"\0").split(b"\0"):
        info, name = row.split(b"\t", 1)
        mode, kind, digest = info.split()
        require(mode in (b"100644", b"100755") and kind == b"blob", "Unexpected Git entry")
        entries[name.decode()] = digest.decode()
    return entries


def verify_source(archive, *, export=None, prefix="open-baocode/"):
    entries = git_snapshot()
    count = len(entries)
    with tarfile.open(fileobj=archive, mode="r|*") as tar:
        for member in tar:
            if member.isdir():
                continue
            require(member.name.startswith(prefix) and member.isfile(), "Unexpected source entry")
            name = member.name[len(prefix):]
            check_name(name, source=True)
            expected = entries.pop(name, None)
            require(expected and member.size <= 100 * 1024 * 1024, "Unexpected or repeated source file")
            data = tar.extractfile(member).read()
            digest = hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()
            require(digest == expected, "Source differs from Git")
            if export is not None:
                path = export / name
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_bytes(data)
                check_file(path, name, source=True)
    require(not entries, "Incomplete source archive")
    print(f"Verified {count} source files against the Git tree.")


def reviewed(rule, name, path):
    allowed = {"private-key": TLS, "generic-api-key": REVIEWED}.get(rule, {})
    return name in allowed and hashlib.sha256(path.read_bytes()).hexdigest() == allowed[name]


def scan(exe, directory, depth):
    with tempfile.TemporaryDirectory() as temp:
        report = Path(temp) / "findings.json"
        cmd = [exe, "dir", str(directory), "--no-banner", "--no-color", "--redact=100",
               "--ignore-gitleaks-allow", "--exit-code", "17", "--max-decode-depth", "3",
               "--max-archive-depth", str(depth), "--report-format", "json", "--report-path", str(report)]
        env = {k: v for k, v in os.environ.items() if not k.startswith("GITLEAKS_")}
        result = subprocess.run(cmd, cwd=temp, env=env, capture_output=True)
        require(result.returncode in (0, 17) and b" ERR " not in result.stderr
                and report.is_file(), "Gitleaks scan incomplete")
        findings = json.loads(report.read_bytes())
        require((result.returncode == 17) == bool(findings), "Inconsistent scan status")
        for item in findings:
            path = Path(item["File"])
            require(path.is_relative_to(directory) and ".." not in path.parts
                    and reviewed(item["RuleID"], path.relative_to(directory).as_posix(), path),
                    "New sensitive data finding. Review the scan locally.")
        print(f"Checked {len(findings)} previously reviewed findings. No new findings.")


def source(exe):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        tree, packed = root / "tree", root / "packed"
        packed.mkdir()
        with tempfile.TemporaryFile() as tar:
            subprocess.run(["git", "archive", "HEAD"], cwd=ROOT, check=True, stdout=tar)
            tar.seek(0)
            verify_source(tar, export=tree, prefix="")
        # The archive sniffer misclassifies some plain JSON as Brotli. Scan the
        # whole tree as files, then unpack known archive formats separately.
        scan(exe, tree, 0)
        for path in tree.rglob("*"):
            if path.is_file() and path.suffix.lower() in (".tar", ".zip", ".gz", ".tgz", ".xz", ".7z"):
                dest = packed / path.relative_to(tree)
                dest.parent.mkdir(exist_ok=True, parents=True)
                shutil.copyfile(path, dest)
        scan(exe, packed, 3)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--git", type=Path, metavar="GITLEAKS")
    mode.add_argument("--installed", type=Path)
    args = parser.parse_args()
    if args.git:
        source(args.git.resolve())
    else:
        installed(args.installed)
