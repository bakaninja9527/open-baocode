"""Collect redistributable runtime sources alongside the installers, never in a profile."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile

from runtime import BUN, HERE, OMP, check, pins

NAME = f"Open-BaoCode-OMP-{OMP}-Bun-{BUN}-sources.tar"
WEBKIT = "d6375c72affe0f70222cdcb45012b10f0bf3a9d5"
# Build sources, scripts, patches and licenses are retained. Only upstream
# website content and test suites outside Source and Tools are excluded.
EXCLUDE = ("JSTests", "LayoutTests", "ManualTests", "PerformanceTests",
           "WebDriverTests", "Websites")
ARCHIVES = {
    "bun.tar.gz": (
        "https://codeload.github.com/oven-sh/bun/tar.gz/a7733435cf40429e3b35c36072769df2052b80f1",
        "f9815b6fbf8459d39936cf42cfd1f632b0e90eb5cd56af7437cac4b540bb6cf8"),
    "tinycc.tar.gz": (
        "https://codeload.github.com/oven-sh/tinycc/tar.gz/05f0fafaa3be31e31d7b4b5c17dc60f62c991171",
        "50750680312923a59fdd36ae41f7091d8e35e51909d0e0b25b0b33ea9534bc08"),
    "omp.tar.gz": (
        "https://codeload.github.com/can1357/oh-my-pi/tar.gz/refs/tags/v19.6.1",
        "03b3acea0a23464e3ee833b50f3469a5bb7e9eba1f78fed5a5b93428a2a61f90"),
    "axe-4.13.0.tar.gz": (
        "https://codeload.github.com/dequelabs/axe-core/tar.gz/refs/tags/v4.13.0",
        "74239772e23f4f05df31df396576cced84dc5dbb16534d90bf3e303d0d2a27e4"),
    "axe-4.14.1.tar.gz": (
        "https://codeload.github.com/dequelabs/axe-core/tar.gz/refs/tags/v4.14.1",
        "16dfebffa3d40a61ff83fd4fe0c8905ee764b5885a08daa84616dae59a6c4f89"),
    "uluru-3.1.0.crate": (
        "https://static.crates.io/crates/uluru/uluru-3.1.0.crate",
        "7c8a2469e56e6e5095c82ccd3afb98dad95f7af7929aab6d8ba8d6e0f73657da"),
}


def checksum(source):
    h = hashlib.sha256()
    while data := source.read(1024 * 1024):
        h.update(data)
    return h.hexdigest()


def download(cache, name):
    url, expected = ARCHIVES[name]
    destination = cache / name
    if not destination.exists():
        subprocess.run(["curl", "--proto", "=https", "--proto-redir", "=https",
                        "-fsSL", "--retry", "4", "--connect-timeout", "25",
                        "-o", destination, url], check=True)
    with destination.open("rb") as src:
        check(checksum(src) == expected, f"Unexpected source checksum for {name}")


def source_file(archive, tail):
    with tarfile.open(archive) as tar:
        for item in tar:
            if item.name.partition("/")[2] == tail and item.isfile():
                return tar.extractfile(item).read()
    raise ValueError(f"Missing source file {tail}")


def check_versions(cache):
    # Check the exact versions used by Bun's build, not WebKit main.
    for script, name, ref in [
        ("webkit", "WEBKIT_VERSION", WEBKIT),
        ("tinycc", "TINYCC_COMMIT", ARCHIVES["tinycc.tar.gz"][0].split("/")[-1]),
    ]:
        text = source_file(cache / "bun.tar.gz", f"scripts/build/deps/{script}.ts").decode()
        check(f'const {name} = "{ref}"' in text, f"Stale {script} pin")
    check(source_file(cache / "bun.tar.gz", "LICENSE.md").replace(b"\r\n", b"\n") ==
          (HERE / "licenses/BUN-LICENSE.md").read_bytes().replace(b"\r\n", b"\n"),
          "Bun license mismatch")
    check(json.loads(source_file(cache / "omp.tar.gz", "packages/coding-agent/package.json"))["version"]
          == OMP, "OMP source mismatch")
    check("axe-" + pins()["node_modules/axe-core"]["version"] + ".tar.gz" in ARCHIVES,
          "Missing axe-core source")


def add_bytes(archive, name, data, mode=0o644):
    info = tarfile.TarInfo(name)
    info.mode, info.size = mode, len(data)
    archive.addfile(info, io.BytesIO(data))


def webkit(cache):
    repo = cache / "WebKit"

    def git(*args):
        return subprocess.check_output(["git", "-C", repo, "-c", "core.autocrlf=false", *args])

    if not repo.exists():
        repo.mkdir()
        git("init", "-q")
        git("remote", "add", "origin", "https://github.com/oven-sh/WebKit.git")
        git("fetch", "--depth=1", "--filter=blob:none", "origin", WEBKIT)
        git("sparse-checkout", "set", "--no-cone", "/*", *[f"!/{name}/" for name in EXCLUDE])
        git("checkout", "-q", "--detach", WEBKIT)
    check(git("rev-parse", "HEAD").decode().strip() == WEBKIT, "Wrong WebKit revision")
    # Do not archive the worktree wholesale, or force git archive to hydrate
    # several gigabytes of unrelated test blobs. Read the pinned tree only.
    entries = git("ls-tree", "-r", "-z", WEBKIT).split(b"\0")
    seen = set()
    # Read original blobs, not a checkout with .gitattributes line endings.
    with subprocess.Popen(["git", "-C", repo, "cat-file", "--batch"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as blobs, \
            (cache / "WebKit.tar.gz").open("wb") as raw, \
            gzip.GzipFile(filename="", mode="wb", fileobj=raw, compresslevel=4, mtime=0) as out, \
            tarfile.open(mode="w|", fileobj=out, bufsize=1024 * 1024) as tar:
        for entry in entries:
            if not entry:
                continue
            meta, path = entry.split(b"\t", 1)
            name = path.decode()
            if name.split("/")[0] in EXCLUDE:
                continue
            mode, kind, oid = meta.split()
            link = mode == b"120000"
            check(kind == b"blob", f"Unexpected entry {name}")
            blobs.stdin.write(oid + b"\n")
            blobs.stdin.flush()
            key, kind, size = blobs.stdout.readline().split()
            check(key == oid and kind == b"blob", f"Missing WebKit source {name}")
            data = blobs.stdout.read(int(size))
            check(blobs.stdout.read(1) == b"\n", f"Truncated WebKit source {name}")
            digest = hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()
            check(digest == oid.decode(), f"WebKit mismatch {name}")
            rel = "WebKit/" + name
            if link:
                info = tarfile.TarInfo(rel)
                info.type, info.linkname = tarfile.SYMTYPE, os.fsdecode(data)
                tar.addfile(info)
            else:
                add_bytes(tar, rel, data, int(mode, 8) & 0o777)
            seen.add(name)
        blobs.stdin.close()
        check(blobs.wait() == 0, "WebKit source collection failed")
    check({"Source/JavaScriptCore/CMakeLists.txt", "Source/JavaScriptCore/COPYING.LIB",
           "Source/WTF/CMakeLists.txt", "Source/bmalloc/CMakeLists.txt", "build-icu.ps1",
           "CMakeLists.txt", "Tools/Scripts/build-jsc"} <= seen, "Incomplete WebKit archive")
    print(f"Verified {len(seen)} WebKit source entries from {WEBKIT}.")


def verify_kit(kit):
    with tarfile.open(kit, mode="r:") as tar:
        data = json.load(tar.extractfile("sources.json"))
        check(data["WebKit.tar.gz"]["commit"] == WEBKIT, "WebKit revision mismatch")
        for name in [*ARCHIVES, "WebKit.tar.gz"]:
            digest = checksum(tar.extractfile(name))
            check(digest == data[name]["sha256"], f"Source file damaged: {name}")
            if name in ARCHIVES:
                check(digest == ARCHIVES[name][1], f"Unexpected source file: {name}")
        for path in (HERE / "licenses").iterdir():
            if path.is_file():
                check(tar.getmember("licenses/" + path.name).size > 0, f"Missing {path.name}")
        check(tar.getmember("package-lock.json").size > 0, "Missing lock file")
    print(f"Verified source kit {kit.name}.")


def build(cache, destination):
    cache.mkdir(exist_ok=True, parents=True)
    with ThreadPoolExecutor(max_workers=4) as pool:
        jobs = [pool.submit(download, cache, name) for name in ARCHIVES]
        webkit(cache)
        for task in jobs:
            task.result()
    check_versions(cache)
    source_index = {key: {"url": url, "sha256": digest}
                    for key, (url, digest) in ARCHIVES.items()}
    with (cache / "WebKit.tar.gz").open("rb") as stream:
        source_index["WebKit.tar.gz"] = {"url": "https://github.com/oven-sh/WebKit",
                                         "commit": WEBKIT, "sha256": checksum(stream),
                                         "excluded": EXCLUDE}
    destination.mkdir(parents=True, exist_ok=True)
    kit = destination / NAME
    with tarfile.open(kit, "w") as tar:
        for name in source_index:
            tar.add(cache / name, arcname=name, recursive=False)
        add_bytes(tar, "sources.json", json.dumps(source_index, indent=2).encode())
        for file in ["package.json", "package-lock.json", "sources.py", "runtime.py", "licenses"]:
            tar.add(HERE / file, arcname=file)
    verify_kit(kit)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--cache", type=Path)
    parser.add_argument("--verify", action="store_true")
    args = parser.parse_args()
    if args.verify:
        verify_kit(args.destination / NAME)
    elif args.cache:
        build(args.cache, args.destination)
    else:
        with tempfile.TemporaryDirectory() as tmp:
            build(Path(tmp), args.destination)
