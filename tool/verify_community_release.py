"""Check the staged desktop release without any publishing permissions."""
import gzip
import hashlib
import json
import mmap
import re
import sys
from pathlib import Path
from zipfile import ZipFile
from release_privacy import check_bytes, git_snapshot, verify_source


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


def verify_files(assets, allowed):
    files = list(assets.iterdir())
    check(all(p.is_file() and not p.is_symlink() and p.stat().st_size for p in files),
          "Unexpected directory, link or empty file in staged release")
    check({p.name for p in files} == allowed, "Unexpected or missing release assets")


def verify_extension(path):
    files = {k.removeprefix("browser_extension/"): v for k, v in git_snapshot().items()
             if k.startswith("browser_extension/") or k in ("LICENSE", "NOTICE.md")}
    with ZipFile(path) as extension:
        for entry in extension.infolist():
            if entry.is_dir():
                continue
            expected = files.pop(entry.filename, None)
            check(expected and entry.file_size < 10 * 1024 * 1024, "Unexpected extension file")
            data = extension.read(entry)
            check(hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest() == expected,
                  "Extension differs from reviewed source")
        check(not files, "Incomplete browser extension")
        json.loads(extension.read("manifest.json"))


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
    source = f"Open-BaoCode-v{version}-source.tar.gz"
    runtime = Path(__file__).resolve().parent / "omp"
    omp = json.loads((runtime / "package.json").read_text())
    agent = omp["dependencies"]["@oh-my-pi/pi-coding-agent"]
    bun = omp["optionalDependencies"]["@oven/bun-darwin-aarch64"]
    kit = f"Open-BaoCode-OMP-{agent}-Bun-{bun}-sources.tar"
    allowed = {"LICENSE", "NOTICE.md", source, kit, "browser-extension.zip", "VERSION", "servers.json"}
    allowed.update(f"Open-BaoCode-{version}-{suffix}" for suffix in expected)
    allowed.update(f"baocode-server-{platform}.gz" for platform in platforms)
    verify_files(assets, allowed)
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
        payload = gzip.decompress(data)
        check(payload, f"Empty {name}")
        check_bytes(payload)
    verify_extension(assets / "browser-extension.zip")
    with (assets / source).open("rb") as archive:
        verify_source(archive)
    for name in ("LICENSE", "NOTICE.md"):
        check((assets / name).read_bytes() == (runtime.parents[1] / name).read_bytes(),
              "Legal notice differs from reviewed source")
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
