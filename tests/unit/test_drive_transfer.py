"""Fixture and tests for actions/drive-transfer/drive_transfer.py. Standard library only.

rclone is replaced by a recorder, so nothing touches the network.
"""

import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "actions" / "drive-transfer"))

import drive_transfer as dt

SERVICE_ACCOUNT = json.dumps({"type": "service_account", "private_key": "not-a-key"})
OAUTH_TOKEN = json.dumps({"access_token": "a", "refresh_token": "r"}, indent=2)


class Recorder:
    """Stands in for rclone. Writes the files a download would write."""

    def __init__(self, content=b"hello"):
        self.calls = []
        self.configs = []
        self.modes = []
        self.content = content

    def __call__(self, config, *args):
        self.calls.append(list(args))
        self.configs.append(Path(config).read_text(encoding="utf-8"))
        self.modes.append(os.stat(config).st_mode & 0o777)
        self.config_path = Path(config)
        target = None
        if args[0] == "copyto":
            target = Path(args[2])
        elif args[:2] == ("backend", "copyid"):
            target = Path(args[4])
        if target:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(self.content)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.rclone = Recorder()

    def manifest(self, data):
        path = self.root / "manifest.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return str(path)

    def env(self, **extra):
        env = {
            "DT_MODE": "fetch",
            "DT_DESTINATION": str(self.root / "out"),
            "DT_SERVICE_ACCOUNT_JSON": SERVICE_ACCOUNT,
            "RUNNER_TEMP": str(self.root),
        }
        env.update(extra)
        return env


class ManifestTests(Base):
    def test_rejects_destination_outside_the_folder(self):
        for dest in ("../x", "/etc/x", "a/../../x", "C:/x"):
            manifest = self.manifest({"files": [{"id": "1", "dest": dest}]})
            with self.assertRaises(dt.TransferError, msg=dest):
                dt.run(self.env(DT_MANIFEST=manifest), self.rclone)
        self.assertEqual(self.rclone.calls, [])

    def test_entry_needs_exactly_one_of_id_or_name(self):
        for entry in ({"dest": "x"}, {"id": "1", "name": "n", "dest": "x"}, {"id": "1"}):
            manifest = self.manifest({"files": [entry]})
            with self.assertRaises(dt.TransferError, msg=entry):
                dt.run(self.env(DT_MANIFEST=manifest), self.rclone)

    def test_name_needs_a_folder_id(self):
        manifest = self.manifest({"files": [{"name": "a.bin"}]})
        with self.assertRaises(dt.TransferError):
            dt.run(self.env(DT_MANIFEST=manifest), self.rclone)


class FetchTests(Base):
    def test_fetch_by_id_and_name(self):
        md5 = hashlib.md5(b"hello").hexdigest()
        manifest = self.manifest(
            {
                "folder_id": "FOLDER",
                "files": [
                    {"id": "ID1", "dest": "a/one.bin", "size": 5, "md5": md5},
                    {"name": "sub/two.bin"},
                ],
            }
        )
        dt.run(self.env(DT_MANIFEST=manifest), self.rclone)
        self.assertEqual((self.root / "out" / "a" / "one.bin").read_bytes(), b"hello")
        self.assertEqual((self.root / "out" / "two.bin").read_bytes(), b"hello")
        self.assertEqual(self.rclone.calls[0][:4], ["backend", "copyid", "gd:", "ID1"])
        self.assertIn("--drive-root-folder-id=FOLDER", self.rclone.calls[1])

    def test_wrong_checksum_fails_and_removes_the_file(self):
        manifest = self.manifest({"files": [{"id": "1", "dest": "x", "sha256": "0" * 64}]})
        with self.assertRaises(dt.TransferError):
            dt.run(self.env(DT_MANIFEST=manifest), self.rclone)
        self.assertFalse((self.root / "out" / "x").exists())

    def test_wrong_size_fails(self):
        manifest = self.manifest({"files": [{"id": "1", "dest": "x", "size": 99}]})
        with self.assertRaises(dt.TransferError):
            dt.run(self.env(DT_MANIFEST=manifest), self.rclone)

    def test_file_that_already_matches_is_not_downloaded(self):
        (self.root / "out").mkdir()
        (self.root / "out" / "x").write_bytes(b"hello")
        md5 = hashlib.md5(b"hello").hexdigest()
        manifest = self.manifest({"files": [{"id": "1", "dest": "x", "md5": md5}]})
        dt.run(self.env(DT_MANIFEST=manifest), self.rclone)
        self.assertEqual(self.rclone.calls, [])

    def test_folder_fetch_copies_then_checks(self):
        dt.run(self.env(DT_FOLDER_ID="FOLDER"), self.rclone)
        self.assertEqual([c[0] for c in self.rclone.calls], ["copy", "check"])


class UploadTests(Base):
    def test_upload_copies_then_checks(self):
        (self.root / "render").mkdir()
        (self.root / "render" / "a.txt").write_text("a", encoding="utf-8")
        dt.run(
            self.env(DT_MODE="upload", DT_SOURCE=str(self.root / "render"), DT_DESTINATION_FOLDER_ID="DEST"),
            self.rclone,
        )
        self.assertEqual([c[0] for c in self.rclone.calls], ["copy", "check"])
        for call in self.rclone.calls:
            self.assertIn("--drive-root-folder-id=DEST", call)

    def test_upload_of_a_missing_folder_fails(self):
        with self.assertRaises(dt.TransferError):
            dt.run(
                self.env(DT_MODE="upload", DT_SOURCE=str(self.root / "no"), DT_DESTINATION_FOLDER_ID="D"),
                self.rclone,
            )


class CredentialTests(Base):
    def fetch(self, **extra):
        manifest = self.manifest({"files": [{"id": "1", "dest": "x"}]})
        dt.run(self.env(DT_MANIFEST=manifest, **extra), self.rclone)

    def test_service_account_file_is_private_and_deleted(self):
        self.fetch()
        self.assertIn("service_account_file", self.rclone.configs[0])
        self.assertNotIn("not-a-key", self.rclone.configs[0])
        if os.name == "posix":
            self.assertEqual(self.rclone.modes[0], 0o600)
        self.assertFalse(self.rclone.config_path.parent.exists())

    def test_oauth_token_wins_over_service_account(self):
        self.fetch(DT_OAUTH_TOKEN=OAUTH_TOKEN, DT_OAUTH_CLIENT_ID="cid", DT_OAUTH_CLIENT_SECRET="cs")
        config = self.rclone.configs[0]
        self.assertIn('token = {"access_token":"a","refresh_token":"r"}', config)
        self.assertIn("client_id = cid", config)
        self.assertNotIn("service_account_file", config)

    def test_no_credentials_fails(self):
        with self.assertRaises(dt.TransferError):
            self.fetch(DT_SERVICE_ACCOUNT_JSON="")

    def test_credentials_are_deleted_when_rclone_fails(self):
        seen = []

        def broken(config, *args):
            seen.append(Path(config))
            raise dt.TransferError("boom")

        manifest = self.manifest({"files": [{"id": "1", "dest": "x"}]})
        with self.assertRaises(dt.TransferError):
            dt.run(self.env(DT_MANIFEST=manifest), broken)
        self.assertFalse(seen[0].parent.exists())

    def test_dry_run_needs_no_credentials_and_runs_nothing(self):
        self.fetch(DT_SERVICE_ACCOUNT_JSON="", DT_DRY_RUN="true")
        self.assertEqual(self.rclone.calls, [])
        self.assertFalse((self.root / "out" / "x").exists())


if __name__ == "__main__":
    unittest.main()
