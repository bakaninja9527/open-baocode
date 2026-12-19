"""Only synthetic credentials. No user profiles, accounts or network calls."""
import hashlib
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import release_privacy as privacy
import verify_community_release as verify


def git_blob(data):
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.sample = b"gh" + b"p_" + b"1" * 36

    def test_profile_files_do_not_need_a_recognizable_token(self):
        for path in ["lib/.env.prod", "state/mobile.json", "User/settings.json", "AUTH.JSON",
                     "data/config-dir.json", "secrets/opaque", "Cookies", ".codex/sessions/t",
                     "token.keychain-db", "windows/LOGIN DATA", "a.db", "history.jsonl",
                     "personal.p12", ".npmrc", "id_ed25519", "/outside", "../notes", "C:\\data"]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                privacy.check_name(path)

    def test_hidden_binary_and_split_tokens_do_not_appear_in_errors(self):
        target = self.root / "app.so"
        for data in (self.sample, self.sample.decode().encode("utf-16-le")):
            target.write_bytes(b"\x00" * (1024 * 1024 - 9) + data + b"\0")
            with self.assertRaises(ValueError) as err:
                privacy.installed(self.root)
            self.assertNotIn(self.sample.decode(), str(err.exception))

    def test_renamed_key_and_session_cookie(self):
        for data in [b"-----BEGIN " + b"PRIVATE KEY-----\n" + b"x" * 64,
                     b"__Secure-" + b"authjs.session-token=" + b"x" * 36]:
            with self.assertRaises(ValueError):
                privacy.check_bytes(data)

    def test_exceptions_are_bound_to_path_hash_rule_and_artifact_type(self):
        name = next(iter(privacy.TLS))
        original = privacy.ROOT / name
        self.assertTrue(privacy.reviewed("private-key", name, original))
        self.assertFalse(privacy.reviewed("generic-api-key", name, original))
        self.assertFalse(privacy.reviewed("private-key", "renamed.key", original))
        privacy.check_file(original, name, source=True)
        with self.assertRaises(ValueError):
            privacy.check_file(original, name)
        changed = self.root / "modified"
        changed.write_bytes(b"modified")
        with self.assertRaises(ValueError):
            privacy.check_file(changed, name, source=True)
        with self.assertRaises(ValueError):
            privacy.check_file(changed, next(iter(privacy.RUNTIME)))

    def test_bundle_links_cannot_escape(self):
        test = self.root / "test.app"
        test.mkdir()
        (self.root / "external").write_bytes(b"unrelated")
        (test / "alias").symlink_to("../external")
        with self.assertRaisesRegex(ValueError, "outside"):
            privacy.installed(test)

    def test_only_the_exact_asset_set_can_ship(self):
        name = "installer.exe"
        (self.root / name).write_bytes(b"fixture")
        verify.verify_files(self.root, {name})
        (self.root / ".private").write_bytes(b"fixture")
        with self.assertRaises(ValueError):
            verify.verify_files(self.root, {name})

    def test_source_matches_blobs_and_rejects_extra_or_edited_files(self):
        with patch.object(privacy, "git_snapshot", side_effect=lambda: {"a": git_blob(b"one")}):
            for files in [[("a", b"one")], [("a", b"two")], [("a", b"one"), ("x", b"extra")], []]:
                archive = io.BytesIO()
                with tarfile.open(fileobj=archive, mode="w:gz") as tar:
                    for name, data in files:
                        info = tarfile.TarInfo("open-baocode/" + name)
                        info.size = len(data)
                        tar.addfile(info, io.BytesIO(data))
                archive.seek(0)
                if files == [("a", b"one")]:
                    privacy.verify_source(archive)
                else:
                    with self.assertRaises(ValueError):
                        privacy.verify_source(archive)

    def test_extension_rejects_untracked_files_and_modified_manifest(self):
        path = self.root / "browser-extension.zip"
        with patch.object(verify, "git_snapshot", return_value={"browser_extension/manifest.json": git_blob(b"{}")}):
            with ZipFile(path, "w") as package:
                package.writestr("manifest.json", b"{}")
            verify.verify_extension(path)
            with ZipFile(path, "a") as package:
                package.writestr("credentials.json", b"{}")
            with self.assertRaises(ValueError):
                verify.verify_extension(path)
            with ZipFile(path, "w") as package:
                package.writestr("manifest.json", b"{ }")
            with self.assertRaises(ValueError):
                verify.verify_extension(path)
