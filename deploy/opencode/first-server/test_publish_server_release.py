"""The publisher enforces prerelease, not-latest writes and protects the Mac latest release."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
OPENSSL = "/usr/bin/openssl"
PAYLOAD = (
    "opencode-linux-x64.tar.gz",
    "opencode-linux-arm64.tar.gz",
    "new-workspace-instructions.md",
    "new-workspace-permissions.json",
    "unbound-opencode-help-0.2.0.tgz",
)
INDEX = ("server-release.json", "server-release.sig")
FULL = PAYLOAD + INDEX


def digest(data):
    return hashlib.sha256(data).hexdigest()


class PublishServerReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temporary = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.root = self.temporary / "repo"
        server = self.root / "deploy/opencode/first-server"
        resources = self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
        server.mkdir(parents=True)
        resources.mkdir(parents=True)
        for name in ("publish-server-release.py", "package_server_release.py", "server_release.py"):
            shutil.copyfile(HERE / name, server / name)
        self.publisher = server / "publish-server-release.py"

        self.keys = self.temporary / "keys"
        self.keys.mkdir()
        self.root_key = self.keys / "root.pem"
        self.root_public = self.keys / "root.pub.pem"
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "Ed25519", "-out", str(self.root_key)],
                       check=True, capture_output=True)
        subprocess.run([OPENSSL, "pkey", "-in", str(self.root_key), "-pubout", "-out", str(self.root_public)],
                       check=True, capture_output=True)
        shutil.copyfile(self.root_public, resources / "unbound-server-release-key.pem")

        self.stage = self.temporary / "stage"
        self.stage.mkdir()
        self.files = {
            "opencode-linux-x64.tar.gz": b"x86-64 test engine",
            "opencode-linux-arm64.tar.gz": b"arm64 test engine",
            "new-workspace-instructions.md": b"test instructions",
            "new-workspace-permissions.json": b"test permissions",
            "unbound-opencode-help-0.2.0.tgz": b"test addon",
        }
        for name, data in self.files.items():
            (self.stage / name).write_bytes(data)
        self.data = {
            "schema": 1,
            "sequence": 7,
            "app_version": "0.1.0",
            "security_update": False,
            "notes": ["Tested release."],
            "engine": {
                "version": "2.7.0",
                "x86_64": digest(self.files["opencode-linux-x64.tar.gz"]),
                "aarch64": digest(self.files["opencode-linux-arm64.tar.gz"]),
            },
            "addons": [{
                "id": "unbound.help",
                "version": "0.2.0",
                "name": "unbound-opencode-help-0.2.0.tgz",
                "sha256": digest(self.files["unbound-opencode-help-0.2.0.tgz"]),
            }],
            "instructions_sha256": digest(self.files["new-workspace-instructions.md"]),
            "permissions_sha256": digest(self.files["new-workspace-permissions.json"]),
        }
        self.write_manifest()

        self.fake_bin = self.temporary / "bin"
        self.fake_bin.mkdir()
        self.fake_dir = self.temporary / "fake-gh"
        self.fake_dir.mkdir()
        self.fake_gh = self.fake_bin / "gh"
        self.fake_gh.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "from pathlib import Path\n"
            "arguments = sys.argv[1:]\n"
            "directory = Path(os.environ['FAKE_GH_DIR'])\n"
            "with (directory / 'calls.jsonl').open('a', encoding='utf-8') as log:\n"
            "    log.write(json.dumps(arguments) + '\\n')\n"
            "failure = os.environ.get('FAKE_GH_FAIL_ON', '')\n"
            "if failure and failure in ' '.join(arguments):\n"
            "    sys.stderr.write('fake gh failed\\n')\n"
            "    raise SystemExit(1)\n"
            "counter = directory / 'list-count'\n"
            "count = int(counter.read_text()) if counter.exists() else 0\n"
            "if arguments[:2] == ['release', 'list']:\n"
            "    count += 1\n"
            "    counter.write_text(str(count))\n"
            "    path = directory / ('list-before.json' if count == 1 else 'list-after.json')\n"
            "    sys.stdout.write(path.read_text(encoding='utf-8'))\n"
            "    raise SystemExit(0)\n"
            "if arguments[:2] == ['release', 'view']:\n"
            "    phase = 'before' if count <= 1 else 'after'\n"
            "    path = directory / f'view-{phase}-{arguments[2]}.json'\n"
            "    if not path.exists():\n"
            "        sys.stderr.write('release not found\\n')\n"
            "        raise SystemExit(1)\n"
            "    sys.stdout.write(path.read_text(encoding='utf-8'))\n"
            "    raise SystemExit(0)\n"
            "raise SystemExit(0)\n",
            encoding="utf-8",
        )
        self.fake_gh.chmod(0o755)

    def write_manifest(self):
        manifest = self.stage / "server-release.json"
        signature = self.stage / "server-release.sig"
        manifest.write_text(json.dumps(self.data, separators=(",", ":")), encoding="utf-8")
        subprocess.run([OPENSSL, "pkeyutl", "-sign", "-inkey", str(self.root_key), "-rawin",
                        "-in", str(manifest), "-out", str(signature)],
                       check=True, capture_output=True)

    def release(self, tag, assets=(), prerelease=True, latest=False, draft=False):
        return {
            "tagName": tag,
            "isPrerelease": prerelease,
            "isDraft": draft,
            "isLatest": latest,
            "assets": [{"name": name} for name in assets],
        }

    def mac_latest(self, assets=("appcast.xml", "Unbound-103.zip")):
        return self.release("v0.2.0", assets, prerelease=False, latest=True)

    def stable(self, assets=INDEX):
        return self.release("server-stable", assets)

    def versioned(self, sequence=6, assets=FULL, prerelease=True, latest=False):
        return self.release(f"server-v{sequence}", assets, prerelease=prerelease, latest=latest)

    def publish(self, before, after, stage=None, fail_on=None):
        if stage is None:
            stage = self.stage
        def list_schema(entries):
            return [{key: value for key, value in entry.items() if key != "assets"} for entry in entries]
        def write_views(phase, entries):
            for entry in entries:
                (self.fake_dir / f"view-{phase}-{entry['tagName']}.json").write_text(
                    json.dumps({"assets": entry["assets"]}), encoding="utf-8")
        (self.fake_dir / "list-before.json").write_text(json.dumps(list_schema(before)), encoding="utf-8")
        (self.fake_dir / "list-after.json").write_text(json.dumps(list_schema(after)), encoding="utf-8")
        write_views("before", before)
        write_views("after", after)
        (self.fake_dir / "calls.jsonl").write_text("", encoding="utf-8")
        (self.fake_dir / "list-count").unlink(missing_ok=True)
        env = os.environ.copy()
        env["PATH"] = str(self.fake_bin) + os.pathsep + env.get("PATH", "")
        env["FAKE_GH_DIR"] = str(self.fake_dir)
        if fail_on:
            env["FAKE_GH_FAIL_ON"] = fail_on
        result = subprocess.run(
            [sys.executable, "-IB", str(self.publisher), str(stage)],
            capture_output=True, text=True, env=env, input="",
        )
        calls = [json.loads(line) for line in (self.fake_dir / "calls.jsonl").read_text().splitlines() if line]
        count_file = self.fake_dir / "list-count"
        list_count = int(count_file.read_text()) if count_file.exists() else 0
        return result, calls, list_count

    def files_in(self, call):
        return {Path(argument).name for argument in call if argument.startswith(str(self.stage))}

    def test_help_does_not_call_gh(self):
        result = subprocess.run([sys.executable, "-IB", str(self.publisher), "--help"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("staging", result.stdout.lower())

    def test_new_stable_index_and_versioned_tag_are_prerelease_not_latest(self):
        before = [self.mac_latest(), self.versioned(6)]
        after = [self.mac_latest(), self.versioned(6), self.versioned(7), self.stable()]
        result, calls, list_count = self.publish(before, after)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list_count, 2)
        lists = [call for call in calls if call[:2] == ["release", "list"]]
        self.assertEqual(len(lists), 2)
        for call in lists:
            self.assertIn("tagName,isPrerelease,isDraft,isLatest", call)
            self.assertNotIn("assets", " ".join(call))
        views = [call for call in calls if call[:2] == ["release", "view"]]
        self.assertIn("assets", views[0])
        for call in views:
            self.assertIn("--json", call)
            self.assertEqual(call[call.index("--json") + 1], "assets")

        create = next(call for call in calls if call[:3] == ["release", "create", "server-v7"])
        self.assertIn("--prerelease", create)
        self.assertIn("--latest=false", create)
        self.assertNotIn("--latest", create)
        self.assertEqual(self.files_in(create), set(FULL))
        stable = next(call for call in calls if call[:3] == ["release", "create", "server-stable"])
        self.assertIn("--prerelease", stable)
        self.assertIn("--latest=false", stable)
        self.assertEqual(self.files_in(stable), set(INDEX))
        self.assertFalse(any(call[:2] == ["release", "edit"] for call in calls))

    def test_existing_stable_is_edited_with_flags_and_only_index_assets_uploaded(self):
        before = [self.mac_latest(), self.versioned(6), self.stable()]
        after = [self.mac_latest(), self.versioned(6), self.versioned(7), self.stable()]
        result, calls, list_count = self.publish(before, after)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list_count, 2)
        edit = next(call for call in calls if call[:3] == ["release", "edit", "server-stable"])
        self.assertIn("--prerelease", edit)
        self.assertIn("--latest=false", edit)
        upload = next(call for call in calls if call[:3] == ["release", "upload", "server-stable"])
        self.assertIn("--clobber", upload)
        self.assertEqual(self.files_in(upload), set(INDEX))
        create = next(call for call in calls if call[:3] == ["release", "create", "server-v7"])
        self.assertEqual(self.files_in(create), set(FULL))

    def test_missing_stable_index_asset_can_be_repaired_by_next_publish(self):
        before = [self.mac_latest(), self.versioned(6), self.stable(("server-release.json",))]
        after = [self.mac_latest(), self.versioned(6), self.versioned(7), self.stable()]
        result, calls, list_count = self.publish(before, after)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list_count, 2)
        edit = next(call for call in calls if call[:3] == ["release", "edit", "server-stable"])
        self.assertIn("--prerelease", edit)
        self.assertIn("--latest=false", edit)
        upload = next(call for call in calls if call[:3] == ["release", "upload", "server-stable"])
        self.assertIn("--clobber", upload)
        self.assertEqual(self.files_in(upload), set(INDEX))

    def test_wrong_existing_state_fails_before_any_write(self):
        cases = {
            "no latest": [self.versioned(6)],
            "two latest": [self.mac_latest(), self.release("v0.1.0", (), prerelease=False, latest=True)],
            "latest is server tag": [self.versioned(6, latest=True)],
            "latest is prerelease": [self.release("v0.2.0", (), prerelease=True, latest=True)],
            "stable not prerelease": [self.mac_latest(), self.release("server-stable", INDEX, prerelease=False)],
            "stable latest with fallback latest ambiguity":
                [self.mac_latest(), self.release("server-stable", INDEX, latest=True)],
            "versioned not prerelease":
                [self.mac_latest(), self.versioned(6, prerelease=False)],
            "versioned latest": [self.mac_latest(), self.versioned(6, latest=True)],
            "tag already exists": [self.mac_latest(), self.versioned(6), self.versioned(7)],
            "older than existing": [self.mac_latest(), self.versioned(8)],
            "stable has extra asset":
                [self.mac_latest(), self.versioned(6), self.stable(("server-release.json", "server-release.sig", "extra.txt"))],
        }
        for label, before in cases.items():
            with self.subTest(case=label):
                result, calls, list_count = self.publish(before, before)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertEqual(list_count, 1, label)
                self.assertEqual(calls[0][:2], ["release", "list"], label)
                self.assertFalse(any(call[:2] == ["release", "create"] or call[:2] == ["release", "edit"]
                                     or call[:2] == ["release", "upload"] for call in calls), label)

    def test_postflight_failures_report_error_after_writes(self):
        before = [self.mac_latest(), self.versioned(6), self.stable()]
        good_after = [self.mac_latest(), self.versioned(6), self.versioned(7), self.stable()]
        cases = {
            "latest moved": [self.mac_latest(("appcast.xml",)), self.release(
                "v0.3.0", ("appcast.xml",), prerelease=False, latest=True),
                self.versioned(6), self.versioned(7), self.stable()],
            "new tag missing": [self.mac_latest(), self.versioned(6), self.stable()],
            "new tag not prerelease": [self.mac_latest(), self.versioned(6),
                                       self.versioned(7, prerelease=False), self.stable()],
            "new tag latest": [self.release("v0.2.0", ("appcast.xml", "Unbound-103.zip"), prerelease=False, latest=False),
                               self.versioned(6), self.versioned(7, latest=True), self.stable()],
            "new tag missing asset": [self.mac_latest(), self.versioned(6),
                                      self.versioned(7, assets=FULL[:-1]), self.stable()],
            "new tag extra asset": [self.mac_latest(), self.versioned(6),
                                    self.versioned(7, assets=FULL + ("extra.txt",)), self.stable()],
            "stable not prerelease": [self.mac_latest(), self.versioned(6), self.versioned(7),
                                      self.release("server-stable", INDEX, prerelease=False)],
            "stable extra asset": [self.mac_latest(), self.versioned(6), self.versioned(7),
                                   self.stable(("server-release.json", "server-release.sig", "extra.txt"))],
            "latest assets changed": [self.mac_latest(("appcast.xml",)), self.versioned(6),
                                      self.versioned(7), self.stable()],
        }
        for label, after in cases.items():
            with self.subTest(case=label):
                result, calls, list_count = self.publish(before, after)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertEqual(list_count, 2, label)
                self.assertTrue(any(call[:3] == ["release", "create", "server-v7"] for call in calls), label)
        result, calls, list_count = self.publish(before, good_after)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_staging_is_rejected_before_querying_gh(self):
        cases = {}
        stage = self.temporary / "missing-asset"
        shutil.copytree(self.stage, stage)
        (stage / "new-workspace-permissions.json").unlink()
        cases["missing asset"] = stage
        stage = self.temporary / "extra-file"
        shutil.copytree(self.stage, stage)
        (stage / "unreviewed.txt").write_text("extra", encoding="utf-8")
        cases["extra file"] = stage
        stage = self.temporary / "tampered-asset"
        shutil.copytree(self.stage, stage)
        (stage / "new-workspace-instructions.md").write_bytes(b"changed")
        cases["tampered asset"] = stage
        stage = self.temporary / "bad-signature"
        shutil.copytree(self.stage, stage)
        (stage / "server-release.sig").write_bytes(b"\0" * 64)
        cases["bad signature"] = stage
        stage = self.temporary / "symlink-asset"
        shutil.copytree(self.stage, stage)
        (stage / "new-workspace-instructions.md").unlink()
        (stage / "new-workspace-instructions.md").symlink_to(self.stage / "new-workspace-instructions.md")
        cases["symlink asset"] = stage
        for label, candidate in cases.items():
            with self.subTest(case=label):
                result, calls, list_count = self.publish([self.mac_latest()], [self.mac_latest()], stage=candidate)
                self.assertNotEqual(result.returncode, 0, label)
                self.assertEqual(list_count, 0, label)
                self.assertEqual(calls, [], label)

    def test_wrong_canonical_root_refuses_before_gh(self):
        other = self.keys / "other.pem"
        other_public = self.keys / "other.pub.pem"
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "Ed25519", "-out", str(other)],
                       check=True, capture_output=True)
        subprocess.run([OPENSSL, "pkey", "-in", str(other), "-pubout", "-out", str(other_public)],
                       check=True, capture_output=True)
        shutil.copyfile(other_public, self.root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem")
        result, calls, list_count = self.publish([self.mac_latest()], [self.mac_latest()])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list_count, 0)
        self.assertEqual(calls, [])

    def test_gh_failure_stops_before_postflight(self):
        before = [self.mac_latest(), self.versioned(6), self.stable()]
        result, calls, list_count = self.publish(before, before, fail_on="release create")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list_count, 1)
        self.assertEqual([call[:2] for call in calls],
                         [["release", "list"], ["release", "view"], ["release", "view"], ["release", "create"]])


if __name__ == "__main__":
    unittest.main()
