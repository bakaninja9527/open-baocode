"""Build a relocatable private OMP runtime from registry integrity pins.

Only build hosts need npm. Neither the installer nor the app runs npm.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
TARGETS = tuple(f"{os_name}-{cpu}" for os_name in ("darwin", "win32", "linux")
                for cpu in ("arm64", "x64"))
OMP = "19.6.1"
BUN = "1.4.5"
AGENT = "@oh-my-pi/pi-coding-agent"


def check(ok, reason):
    if not ok:
        raise ValueError(reason)


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def bun_name(target):
    return "@oven/bun-" + target.replace("win32", "windows").replace("arm64", "aarch64")


def pins():
    lock = read(HERE / "package-lock.json")
    declared = read(HERE / "package.json")
    packages = lock["packages"]
    check(lock["lockfileVersion"] == 3 and declared["private"], "Expected private npm lock v3")
    for key in ("dependencies", "optionalDependencies"):
        check(declared[key] == packages[""][key], "Stale runtime lock")
    check(declared["dependencies"] == {AGENT: OMP}, "Unexpected OMP version")
    check(declared["optionalDependencies"] == {bun_name(t): BUN for t in TARGETS},
          "Unexpected Bun version or platform")
    for target in TARGETS:
        for name, version in [(bun_name(target), BUN), ("@oh-my-pi/pi-natives-" + target, OMP)]:
            entry = packages["node_modules/" + name]
            system, cpu = target.split("-")
            check(entry["version"] == version and entry["os"] == [system]
                  and entry["cpu"] == [cpu], f"Wrong platform for {name}")
    for name, item in packages.items():
        if not name:
            continue
        check(name.startswith("node_modules/") and ".." not in name and "\\" not in name
              and item["resolved"].startswith("https://registry.npmjs.org/")
              and re.fullmatch("sha512-[a-zA-Z0-9+/]{86}==", item["integrity"]),
              f"Missing registry or integrity pin for {name}")
    return packages


def matching_packages(target):
    system, cpu = target.split("-")
    for key, item in pins().items():
        if key and system in item.get("os", [system]) and cpu in item.get("cpu", [cpu]):
            yield key, item


def binaries(root, target):
    bun = root / "bin" / ("bun.exe" if target.startswith("win32") else "bun")
    native = (root / "node_modules/@oh-my-pi" / ("pi-natives-" + target)
              / f"pi_natives.{target}.node")
    return bun, native


def check_binary(path, target):
    system, cpu = target.split("-")
    arm = cpu == "arm64"
    with path.open("rb") as f:
        header = f.read(64)
        if system == "win32":
            f.seek(struct.unpack_from("<I", header, 60)[0])
            valid = header[:2] == b"MZ" and f.read(4) == b"PE\0\0" and (
                struct.unpack("<H", f.read(2))[0] == (0xaa64 if arm else 0x8664))
        elif system == "darwin":
            valid = struct.unpack_from("<II", header) == (0xfeedfacf, 0x100000c if arm else 0x1000007)
        else:
            valid = header[:5] == b"\x7fELF\x02" and (
                struct.unpack_from("<H", header, 18)[0] == (183 if arm else 62))
    check(valid, f"Wrong {target} architecture for {path.name}")


def verify(root, target):
    check(target in TARGETS, "Unsupported OMP target")
    check(read(root / "runtime.json") == {"format": 1, "omp": OMP, "bun": BUN, "target": target},
          "Incorrect private runtime")
    packages = list(matching_packages(target))
    inventory = {}
    for key, pin in packages:
        directory = root / key
        manifest = read(directory / "package.json")
        name = key.split("node_modules/")[-1]
        check(manifest["name"] == name and manifest["version"] == pin["version"],
              f"Wrong installed package {name}")
        inventory[key] = {k: pin[k] for k in ("version", "license", "integrity", "resolved")}
        if name not in (bun_name(target), "@puppeteer/browsers", "puppeteer-core"):
            check(any(f.is_file() and f.name.upper().startswith(("LICENSE", "LICENCE", "COPYING"))
                      for f in directory.iterdir()), f"Missing license for {key}")
    check(read(root / "licenses/inventory.json") == inventory, "Incorrect runtime inventory")
    for file in (HERE / "licenses").iterdir():
        if file.is_file():
            check((root / "licenses" / file.name).read_bytes().replace(b"\r\n", b"\n")
                  == file.read_bytes().replace(b"\r\n", b"\n"), f"Incorrect {file.name}")
    for name in [AGENT, "@oh-my-pi/pi-natives", "@oh-my-pi/pi-natives-" + target]:
        check((root / "node_modules" / name / "THIRD-PARTY-NOTICES.txt").stat().st_size > 1000,
              f"Missing third-party notices for {name}")
    for name in ("src/sdk.ts", "src/modes/rpc/rpc-mode.ts", "dist/cli.js"):
        check((root / "node_modules" / AGENT / name).stat().st_size > 0, f"Missing {name}")
    bun, native = binaries(root, target)
    for file in (bun, native):
        check_binary(file, target)
    if os.name != "nt" and not target.startswith("win32"):
        check(os.access(bun, os.X_OK), "Bundled Bun is not executable")
    check(sorted((root / "node_modules/@oh-my-pi").glob("pi-natives-*")) == [native.parent],
          "Wrong or extra native package")
    check([p.name for p in (root / "node_modules/@oven").iterdir()] == [bun_name(target).split("/")[1]],
          "Wrong or extra Bun package")
    print(f"Verified {target}, Bun {BUN}, OMP {OMP}, {len(packages)} locked packages and notices.")


def stage(destination, target):
    system, arch = target.split("-")
    packages = list(matching_packages(target))
    npm = shutil.which("npm.cmd" if os.name == "nt" else "npm")
    check(npm, "Install Node.js and npm on the build host.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="omp-", dir=destination.parent) as folder:
        root = Path(folder)
        for name in ("package.json", "package-lock.json"):
            shutil.copyfile(HERE / name, root / name)
        subprocess.run([npm, "ci", "--ignore-scripts", "--no-bin-links", "--no-fund",
                        "--no-audit", "--omit=dev", "--include=optional", "--registry=https://registry.npmjs.org",
                        f"--os={system}", f"--cpu={arch}"], cwd=root, check=True)
        (root / "node_modules/.package-lock.json").unlink(missing_ok=True)
        for parent, dirs, files in os.walk(root):
            for name in dirs + files:
                check(not (Path(parent) / name).is_symlink(), f"Unexpected runtime link {name}")
        bun, _ = binaries(root, target)
        bun.parent.mkdir()
        (root / "node_modules" / bun_name(target) / "bin" / bun.name).rename(bun)
        if system != "win32":
            bun.chmod(0o755)
        shutil.copytree(HERE / "licenses", root / "licenses")
        inventory = {key: {k: value[k] for k in ("version", "license", "integrity", "resolved")}
                     for key, value in packages}
        (root / "licenses/inventory.json").write_text(json.dumps(inventory, indent=2) + "\n", encoding="utf-8")
        (root / "runtime.json").write_text(json.dumps({
            "format": 1, "target": target, "omp": OMP, "bun": BUN,
        }) + "\n", encoding="utf-8")
        verify(root, target)
        if destination.exists():
            check(not destination.is_symlink() and (destination / "runtime.json").is_file(),
                  f"Refusing to replace unrelated directory {destination}")
            shutil.rmtree(destination)
        root.rename(destination)


def tree_hash(root):
    result = hashlib.sha256()
    for parent, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            file = Path(parent) / name
            check(not file.is_symlink(), "Unexpected runtime link")
            result.update(file.relative_to(root).as_posix().encode() + b"\0")
            result.update(hashlib.sha256(file.read_bytes()).digest())
    return result.digest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("stage", "verify"))
    parser.add_argument("target", choices=TARGETS)
    parser.add_argument("resources", type=Path)
    parser.add_argument("--compare", type=Path, help="Compare installed tree with the packaged runtime")
    args = parser.parse_args()
    root = args.resources.absolute() / "omp"
    if args.command == "stage":
        stage(root, args.target)
    else:
        verify(root, args.target)
    if args.compare:
        check(tree_hash(root) == tree_hash(args.compare / "omp"), "Installed OMP files differ from package")


if __name__ == "__main__":
    main()
