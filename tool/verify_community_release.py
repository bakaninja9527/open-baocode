"""Check the staged desktop release without any publishing permissions."""
import gzip
import hashlib
import json
import mmap
import re
import sys
from pathlib import Path
from zipfile import ZipFile


def check(condition, message):
    if not condition:
        raise ValueError(message)


def verify_install(resources, binary, revision):
    """Check what the installer put on disk, including the RPC fallback."""
    check(re.fullmatch(r'[a-f0-9]{40}', revision), 'Invalid build revision')
    check(binary.is_file() and binary.stat().st_size, f'Missing AOT image {binary}')
    with binary.open('rb') as source:
        with mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as image:
            check(image.find(revision[:10].encode('ascii')) >= 0, 'AOT revision mismatch')
    root = Path(__file__).resolve().parents[1]
    modules = Path('assets/omp')
    expected = {f.name for f in (root / modules).glob('*.mjs')}
    actual = {f.name for f in (resources / modules).glob('*.mjs')}
    check('bridge.mjs' in expected and actual == expected, 'Unexpected installed OMP module set')
    for name in sorted(expected):
        check((root / modules / name).read_bytes() == (resources / modules / name).read_bytes(),
              f'Installed OMP module mismatch in {name}')
    print(f'Checked installed AOT revision {revision[:10]} and {len(expected)} OMP modules.')


def verify(assets, version, *, desktop_preview=False, test_pair=False):
    platforms = (
        "linux-x64", "linux-arm64", "linux-riscv64", "darwin-arm64",
        "darwin-x64", "windows-x64", "windows-arm64",
    )
    if desktop_preview:
        platforms = tuple(p for p in platforms if not p.startswith("darwin-"))
    expected = {
        "setup.exe", "setup-arm64.exe", "arm64.dmg", "x64.dmg",
        "mac-arm64.zip", "mac-x64.zip", "linux-amd64.deb", "linux-arm64.deb",
        "linux-amd64.tar.gz", "linux-arm64.tar.gz",
    }
    if test_pair:
        expected = {"setup.exe", "arm64.dmg", "mac-arm64.zip"}
    for suffix in sorted(expected):
        asset = assets / f"Open-BaoCode-{version}-{suffix}"
        check(asset.is_file() and asset.stat().st_size > 0, f"Missing {asset}")
        if asset.suffix == ".zip":
            with ZipFile(asset) as archive:
                check("Open-BaoCode.app/Contents/MacOS/Open-BaoCode" in archive.namelist(),
                      f"Unexpected macOS bundle in {asset}")
                for path in ("bin/bun", "runtime.json", "licenses/inventory.json",
                             "node_modules/@oh-my-pi/pi-coding-agent/src/sdk.ts"):
                    check("Open-BaoCode.app/Contents/Resources/omp/" + path in archive.namelist(),
                          f"Missing bundled runtime file {path} in {asset}")
                check(archive.testzip() is None, f"Invalid ZIP {asset}")
    manifest = json.loads((assets / "servers.json").read_text())
    check(manifest["version"] == (assets / "VERSION").read_text().strip(),
          "SSH manifest version mismatch")
    check(set(manifest["files"]) == set(platforms), "Missing SSH target")
    for platform, entry in manifest["files"].items():
        name = f"baocode-server-{platform}.gz"
        expected_url = f"https://github.com/bakaninja9527/open-baocode/releases/download/v{version}/{name}"
        check(entry["url"] == expected_url, f"Incorrect SSH download {name}")
        data = (assets / name).read_bytes()
        check(len(data) == entry["size"] and
              hashlib.sha256(data).hexdigest() == entry["sha256"], f"Invalid {name}")
        check(len(gzip.decompress(data)) > 0, f"Empty {name}")
    with ZipFile(assets / "browser-extension.zip") as extension:
        json.loads(extension.read("manifest.json"))
        check(extension.testzip() is None, "Invalid browser extension")
    for name in ["LICENSE", "NOTICE.md", f"Open-BaoCode-v{version}-source.tar.gz"]:
        check((assets / name).stat().st_size > 0, f"Missing {name}")
    kits = list(assets.glob("Open-BaoCode-OMP-*-Bun-*-sources.tar"))
    check(len(kits) == 1 and kits[0].stat().st_size > 0, "Missing matching runtime source kit")
    print(f"Verified {len(expected)} desktop packages and {len(platforms)} SSH helpers.")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--installed"]:
        _, _, resources, binary, revision = sys.argv
        verify_install(Path(resources), Path(binary), revision)
        sys.exit(0)
    marketing = re.search(r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)", Path("pubspec.yaml").read_text(), re.M)
    flags = set(sys.argv[2:])
    check(flags <= {"--desktop-preview", "--test-pair"}, "Invalid verification options")
    verify(Path(sys.argv[1]), marketing.group(1), desktop_preview="--desktop-preview" in flags,
           test_pair="--test-pair" in flags)
