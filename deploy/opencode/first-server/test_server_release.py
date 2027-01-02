"""The release is verified with a real test key, before it can supply a pin."""
import base64
import errno
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("server_release.py")
spec = importlib.util.spec_from_file_location("server_release", SCRIPT)
release = importlib.util.module_from_spec(spec)


class ReleaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec.loader.exec_module(release)

    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory())
        self.directory = Path(scratch)
        self.private = self.directory / "private.pem"
        self.public = self.directory / "public.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", self.private], check=True)
        subprocess.run(["openssl", "pkey", "-in", self.private, "-pubout", "-out", self.public], check=True)
        archive = b"verified build"
        self.digest = hashlib.sha256(archive).hexdigest()
        self.data = {
            "schema": 1, "sequence": 8, "app_version": "0.2.0", "security_update": True,
            "notes": ["Fixes a startup error."],
            "engine": {"version": "2.7.0", "x86_64": self.digest, "aarch64": "2" * 64},
            "addons": [{"id": "unbound.help", "version": "0.2.0",
                        "name": "unbound-opencode-help-0.2.0.tgz", "sha256": self.digest}],
            "instructions_sha256": self.digest, "permissions_sha256": self.digest,
        }
        self.manifest = self.directory / "server-release.json"
        self.signature = self.directory / "server-release.sig"

    def sign(self, data=None):
        self.manifest.write_bytes(data if data is not None else json.dumps(self.data).encode())
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", self.private, "-rawin", "-in",
                        self.manifest, "-out", self.signature], check=True)

    def read(self):
        return release.read_verified(self.manifest, self.signature, self.public)

    def test_valid_signature_identifies_exact_engine_and_addons(self):
        self.sign()
        result = self.read()
        self.assertEqual(result["engine"]["version"], "2.7.0")
        self.assertEqual(result["addons"][0]["version"], "0.2.0")
        self.assertTrue(result["security_update"])

    def test_changed_manifest_is_rejected_before_decoding(self):
        self.sign()
        self.manifest.write_text("not json")
        with self.assertRaisesRegex(release.ReleaseError, "signature"):
            self.read()

    def test_signed_manifest_cannot_supply_a_path_or_url(self):
        self.data["addons"][0]["name"] = "../unbound-opencode-help-0.2.0.tgz"
        self.sign()
        with self.assertRaisesRegex(release.ReleaseError, "manifest"):
            self.read()

    def test_ambiguous_duplicate_signed_field_fails_closed(self):
        self.sign(json.dumps(self.data).replace('"sequence": 8', '"sequence": 8, "sequence": 9').encode())
        with self.assertRaisesRegex(release.ReleaseError, "manifest"):
            self.read()

    def test_engine_and_release_must_not_move_backward(self):
        for installed in (9, 8):
            with self.subTest(installed=installed):
                self.assertFalse(release.is_new(self.data, installed, "2.6.7"))
        with self.assertRaisesRegex(release.ReleaseError, "older"):
            release.is_new(self.data, 7, "2.8.0")
        self.assertTrue(release.is_new(self.data, 7, "2.7.0"))

    def test_bad_asset_is_not_available_to_the_installer(self):
        staged = self.directory / "unbound-opencode-help-0.2.0.tgz"
        staged.write_bytes(b"incomplete download")
        with self.assertRaisesRegex(release.ReleaseError, "checksum"):
            release.verify_asset(staged, self.digest)

    def test_old_key_authorizes_the_successor_but_not_a_later_rollback(self):
        successor = self.directory / "successor.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "Ed25519", "-out", successor], check=True)
        public_der = subprocess.check_output(["openssl", "pkey", "-in", successor, "-pubout", "-outform", "DER"])
        public_b64 = base64.b64encode(public_der[-32:]).decode()
        proof = self.directory / "rotation"
        proof.write_text(f"Unbound server release key 2\n{public_b64}\n")
        signature_path = self.directory / "rotation.sig"
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", self.private, "-rawin", "-in",
                        proof, "-out", signature_path], check=True)
        old_key = self.private
        self.sign()
        with self.assertRaisesRegex(release.ReleaseError, "older signing key"):
            release.read_verified(self.manifest, self.signature, self.public, 2)
        self.data["key_chain"] = [{"key": public_b64, "signature": base64.b64encode(signature_path.read_bytes()).decode()}]
        self.private = successor
        self.sign()
        self.assertEqual(self.read()["sequence"], 8)
        self.assertEqual(release.read_verified(self.manifest, self.signature, self.public, 2)["sequence"], 8)
        self.private = old_key
        self.sign()
        with self.assertRaisesRegex(release.ReleaseError, "signature"):
            self.read()

    def test_manifest_cannot_self_authorize_another_key(self):
        self.data["key_chain"] = [{
            "key": base64.b64encode(b"x" * 32).decode(),
            "signature": base64.b64encode(b"x" * 64).decode(),
        }]
        self.sign()
        with self.assertRaisesRegex(release.ReleaseError, "signature"):
            self.read()

    def stage_fixture(self, fail_on=None, installed=7):
        self.sign()
        expected = {
            "server-release.json": self.manifest.read_bytes(),
            "server-release.sig": self.signature.read_bytes(),
            "opencode-linux-x64.tar.gz": b"verified build",
            "unbound-opencode-help-0.2.0.tgz": b"verified build",
            "new-workspace-instructions.md": b"verified build",
            "new-workspace-permissions.json": b"verified build",
        }
        stage = self.directory / "stage"
        stage.mkdir()
        metadata = self.directory / "installed.json"
        metadata.write_text('{"addons":{"unbound.help":"0.1.0"}}')

        def download(url, path, limit):
            tag = "server-stable" if path.name in ("server-release.json", "server-release.sig") else "server-v8"
            self.assertEqual(url, f"https://github.com/kinglollipop-studio/unbound/releases/download/{tag}/{path.name}")
            if fail_on == path.name:
                raise OSError(errno.ENOSPC, "disk full")
            path.write_bytes(expected[path.name])

        return stage, release.stage, [stage, self.public, "x86_64", installed, "2.7.0", 1, metadata], download

    def test_stage_releases_the_pins_only_after_every_asset_verifies(self):
        stage, prepare, arguments, download = self.stage_fixture()
        with patch.object(release, "download", download):
            self.assertTrue(prepare(*arguments))
        self.assertEqual((stage / "pins").read_text().splitlines()[0:3],
                         ["8", "2.7.0", "opencode-linux-x64.tar.gz"])

    def test_full_disk_leaves_no_pins_to_apply(self):
        stage, prepare, arguments, download = self.stage_fixture(fail_on="new-workspace-permissions.json")
        with patch.object(release, "download", download), self.assertRaises(OSError):
            prepare(*arguments)
        self.assertFalse((stage / "pins").exists())

    def test_repeated_request_for_installed_release_never_stages_an_engine(self):
        stage, prepare, arguments, download = self.stage_fixture(installed=8)
        with patch.object(release, "download", download):
            self.assertFalse(prepare(*arguments))
        self.assertEqual({p.name for p in stage.iterdir()}, {"server-release.json", "server-release.sig"})


if __name__ == "__main__":
    unittest.main()
