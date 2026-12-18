"""Offline regression tests for the package pins and verification gates."""
import copy
import hashlib
from pathlib import Path
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import runtime
import sources


class RuntimeTest(unittest.TestCase):
    def test_kit_has_explicit_contents_and_no_builder_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache, dist = Path(tmp) / "cache", Path(tmp) / "dist"
            cache.mkdir()
            (cache / "WebKit.tar.gz").write_bytes(b"synthetic")
            (cache / "fake.tar.gz").write_bytes(b"fixture")
            (cache / "account.json").write_bytes(b"unrelated")
            archives = {"fake.tar.gz": ("https://example.invalid", hashlib.sha256(b"fixture").hexdigest())}
            with patch.object(sources, "ARCHIVES", archives), patch.object(sources, "webkit"), \
                    patch.object(sources, "check_versions"):
                sources.build(cache, dist)
                kit = dist / sources.NAME
                with tarfile.open(kit) as archive:
                    self.assertNotIn("account.json", archive.getnames())
                    for entry in archive:
                        self.assertEqual((entry.uname, entry.gname, entry.uid, entry.gid), ("", "", 0, 0))
                with tarfile.open(kit, mode="a") as archive:
                    sources.add_bytes(archive, "unrelated", b"unrelated")
                with self.assertRaisesRegex(ValueError, "Unexpected source kit"):
                    sources.verify_kit(kit)

    def test_exact_per_target_dependencies(self):
        for target in runtime.TARGETS:
            with self.subTest(target=target):
                packages = dict(runtime.matching_packages(target))
                self.assertEqual([key for key in packages if key.startswith("node_modules/@oven/")],
                                 ["node_modules/" + runtime.bun_name(target)])
                self.assertEqual([key for key in packages if "/pi-natives-" in key],
                                 ["node_modules/@oh-my-pi/pi-natives-" + target])
                self.assertEqual(packages["node_modules/" + runtime.AGENT]["version"], runtime.OMP)
                for entry in packages.values():
                    self.assertIn(entry["license"], {"MIT", "ISC", "Apache-2.0", "BSD-3-Clause", "MPL-2.0"})
        self.assertIn("axe-4.14.1.tar.gz", sources.ARCHIVES)
        self.assertIn("axe-4.13.0.tar.gz", sources.ARCHIVES)
        self.assertIn("uluru-3.1.0.crate", sources.ARCHIVES)

    def test_broken_lock_is_rejected_before_install(self):
        original = runtime.read(runtime.HERE / "package-lock.json")
        manifest = runtime.read(runtime.HERE / "package.json")
        for field, bad in (("integrity", "sha512-bad"), ("resolved", "file:///tmp/local.tgz"),
                           ("version", "next"), ("cpu", ["x64"])):
            lock = copy.deepcopy(original)
            lock["packages"]["node_modules/@oven/bun-darwin-aarch64"][field] = bad
            with patch.object(runtime, "read", side_effect=[lock, manifest]):
                with self.assertRaises(ValueError):
                    runtime.pins()

    def test_platform_checks_and_architecture_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "test"
            for target in runtime.TARGETS:
                os_name, arch = target.split("-")
                arm = arch == "arm64"
                image = bytearray(128)
                if os_name == "win32":
                    image[:2] = b"MZ"
                    struct.pack_into("<I", image, 60, 80)
                    struct.pack_into("<4sH", image, 80, b"PE\0\0", 0xaa64 if arm else 0x8664)
                elif os_name == "darwin":
                    struct.pack_into("<II", image, 0, 0xfeedfacf, 0x100000c if arm else 0x1000007)
                else:
                    image[:5] = b"\x7fELF\x02"
                    struct.pack_into("<H", image, 18, 183 if arm else 62)
                file.write_bytes(image)
                runtime.check_binary(file, target)
                for other in set(runtime.TARGETS) - {target}:
                    with self.assertRaises(ValueError):
                        runtime.check_binary(file, other)

    def test_notices_and_relink_sources(self):
        licenses = runtime.HERE / "licenses"
        for file in ["BUN-LICENSE.md", "Bun-MIT.txt", "LGPL-2.0-only.txt", "LGPL-2.1-only.txt",
                     "JavaScriptCore-COPYING.LIB", "TinyCC-COPYING", "PUPPETEER-LICENSE"]:
            self.assertGreater((licenses / file).stat().st_size, 1000)
        self.assertIn(sources.NAME, (licenses / "README.md").read_text(encoding="utf-8"))

    def test_tree_comparison_includes_nested_modules(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "node_modules/@oh-my-pi/sdk.ts"
            path.parent.mkdir(parents=True)
            path.write_bytes(b"original")
            before = runtime.tree_hash(root)
            path.write_bytes(b"modified")
            self.assertNotEqual(before, runtime.tree_hash(root))
            path.unlink()
            self.assertNotEqual(before, runtime.tree_hash(root))
