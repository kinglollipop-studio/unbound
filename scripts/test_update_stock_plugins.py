import hashlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("update_stock_plugins.py").resolve()
CATALOG = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources/stock-plugins.json")
GIT_PIN = "0123456789abcdef0123456789abcdef01234567"
PREVIOUS_GIT = {
    "version": "1.1.0",
    "pin": "broken-shipped-pin",
    "target": "example@git+https://example.org/example.git#broken-shipped-pin",
}
OLDER_GIT = {
    "version": "1.0.0",
    "pin": "1.0.0",
    "target": "example@1.0.0",
}


class StockPluginUpdates(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.catalog = self.root / CATALOG
        self.catalog.parent.mkdir(parents=True)
        self.git("init", "-q")
        self.shipped = [
            {"id": "example", **PREVIOUS_GIT, "source": "https://example.org/example",
             "title": "Example · Tools", "previousVersions": [OLDER_GIT]},
            {"id": "unbound.example", "target": "@unbound/opencode-example@2.0.0",
             "pin": "2.0.0", "version": "2.0.0", "bundleSHA256": "a" * 64,
             "source": "Bundled with Unbound"},
        ]
        self.save(self.shipped)
        self.git("add", str(CATALOG))
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Shipped catalogue")

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True)

    def save(self, rows):
        self.catalog.write_text(json.dumps(rows, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    def rows(self):
        return json.loads(self.catalog.read_text(encoding="utf-8"))

    def run_update(self, *args, succeeds=True):
        result = subprocess.run(
            [sys.executable, "-IB", str(SCRIPT), "--root", str(self.root), "--against", "HEAD", *args],
            capture_output=True, text=True, check=False,
        )
        if succeeds:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertEqual(result.returncode, 1, result.stderr)
        return result

    def archive(self, filename, *, name="@unbound/opencode-example", version="2.0.0"):
        path = self.root / filename
        payload = json.dumps({"name": name, "version": version}).encode()
        with tarfile.open(path, "w:gz") as archive:
            member = tarfile.TarInfo("package/package.json")
            member.size = len(payload)
            archive.addfile(member, io.BytesIO(payload))
        return path

    def test_pin_records_the_exact_shipped_target_without_promoting_a_draft(self):
        draft = self.rows()
        draft[0].update(pin="1.2.0-beta.1", target="example@1.2.0-beta.1", version="1.2.0-beta.1")
        self.save(draft)

        target = f"example@git+https://example.org/example.git#{GIT_PIN}"
        source = f"https://example.org/example/tree/{GIT_PIN}"
        note = "New: the example plugin now stays calm."
        args = ("pin", "example", "--version", "1.2.0", "--pin", GIT_PIN, "--target", target, "--source", source,
                "--whats-new", note)
        self.run_update(*args)

        released, unchanged = self.rows()
        self.assertEqual(released, {
            "id": "example", "target": target, "pin": GIT_PIN, "version": "1.2.0", "source": source,
            "whatsNew": note, "title": "Example · Tools", "previousVersions": [PREVIOUS_GIT, OLDER_GIT],
        })
        self.assertEqual(unchanged, self.shipped[1])
        before_retry = self.catalog.read_bytes()
        self.run_update(*args)
        self.assertEqual(self.catalog.read_bytes(), before_retry)
        self.run_update("check")

    def test_bundle_installs_the_new_archive_with_its_catalogue_and_retires_the_old_copy(self):
        old = self.archive("unbound-opencode-example-2.0.0.tgz")
        new = self.archive("unbound-opencode-example-2.1.0.tgz", version="2.1.0")
        resources = self.catalog.parent
        (resources / old.name).write_bytes(old.read_bytes())
        rows = self.rows()
        rows[1]["bundleSHA256"] = hashlib.sha256(old.read_bytes()).hexdigest()
        self.save(rows)
        self.git("add", str(CATALOG), str(resources / old.name))
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Shipped bundle")
        self.run_update("bundle", "unbound.example", str(new))
        self.assertEqual((resources / new.name).read_bytes(), new.read_bytes())
        self.assertFalse((resources / old.name).exists())
        self.assertTrue(self.rows()[1]["previousVersions"][0]["target"].endswith(old.name))

    def test_bundle_records_a_same_version_rebuild_by_exact_staged_path(self):
        archive = self.archive("unbound-opencode-example-2.0.0.tgz")
        self.run_update("bundle", "unbound.example", str(archive))
        self.assertEqual(self.rows()[1], {
            **self.shipped[1],
            "bundleSHA256": hashlib.sha256(archive.read_bytes()).hexdigest(),
            "previousVersions": [{
                "target": f"private-packages/2.0.0-{'a' * 64}/unbound-opencode-example-2.0.0.tgz",
                "pin": "2.0.0", "version": "2.0.0",
            }],
        })
        self.run_update("check")

    def test_bundle_uses_the_archive_manifest_to_update_the_current_pin(self):
        archive = self.archive("unbound-opencode-example-2.1.0.tgz", version="2.1.0")
        self.run_update("bundle", "unbound.example", str(archive))
        row = self.rows()[1]
        self.assertEqual((row["target"], row["pin"], row["version"]),
                         ("@unbound/opencode-example@2.1.0", "2.1.0", "2.1.0"))

    def test_bundle_refuses_a_mismatched_identity_without_writing(self):
        before = self.catalog.read_bytes()
        for filename, name in [
            ("unbound-opencode-example-99.0.0.tgz", "@unbound/opencode-example"),
            ("unbound-opencode-example-2.0.0.tgz", "@unbound/opencode-other"),
        ]:
            with self.subTest(filename=filename, name=name):
                archive = self.archive(filename, name=name)
                result = self.run_update("bundle", "unbound.example", str(archive), succeeds=False)
                self.assertIn("archive does not match", result.stderr)
                self.assertEqual(self.catalog.read_bytes(), before)

    def test_pin_update_requires_a_plain_whats_new_sentence(self):
        target = f"example@git+https://example.org/example.git#{GIT_PIN}"
        source = f"https://example.org/example/tree/{GIT_PIN}"
        args = ("pin", "example", "--version", "1.2.0", "--pin", GIT_PIN, "--target", target, "--source", source)
        result = subprocess.run(
            [sys.executable, "-IB", str(SCRIPT), "--root", str(self.root), "--against", "HEAD", *args],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("--whats-new", result.stderr)

    def test_check_fails_when_an_updated_pin_has_no_whats_new_sentence(self):
        rows = self.rows()
        rows[0].update(target="example@1.2.0", version="1.2.0", pin="1.2.0",
                       previousVersions=[PREVIOUS_GIT, OLDER_GIT])
        self.save(rows)
        result = self.run_update("check", succeeds=False)
        self.assertIn("missing plain whatsNew sentence for updated pin", result.stderr)

    def test_check_catches_a_hand_edit_missing_previous_identity_and_history(self):
        rows = self.rows()
        rows[0].update(target="example@1.2.0", version="1.2.0", pin="1.2.0", previousVersions=[])
        rows[1].update(bundleSHA256="b" * 64)
        self.save(rows)
        result = self.run_update("check", succeeds=False)
        self.assertIn(PREVIOUS_GIT["target"], result.stderr)
        self.assertIn(OLDER_GIT["target"], result.stderr)
        self.assertIn(f"private-packages/2.0.0-{'a' * 64}/unbound-opencode-example-2.0.0.tgz", result.stderr)

    def test_check_rejects_an_archive_basename_instead_of_the_full_history_path(self):
        rows = self.rows()
        rows[1]["previousVersions"] = [
            {"target": "unbound-opencode-example-1.9.0.tgz", "pin": "1.9.0", "version": "1.9.0"},
        ]
        self.save(rows)
        result = self.run_update("check", succeeds=False)
        self.assertIn("invalid bundled history target", result.stderr)

    def test_reverting_to_a_previous_shipped_target_removes_it_from_history(self):
        self.run_update("pin", "example", "--version", "1.0.0", "--pin", "1.0.0",
                        "--target", "example@1.0.0", "--source", "https://example.org/example/1.0.0",
                        "--whats-new", "New: restored the earlier example release.")
        self.assertEqual(self.rows()[0]["previousVersions"], [PREVIOUS_GIT])
        self.run_update("check")


    def test_coordinator_app_pack_records_the_shipped_archive_when_content_changes(self):
        repository = SCRIPT.parents[1]
        package = Path("packages/opencode-coordinator-plugin")
        snapshot = Path("bundled-sources/opencode-coordinator-plugin-0.1.3")
        shutil.copytree(repository / package, self.root / package)
        shutil.copytree(repository / snapshot, self.root / snapshot)
        (self.root / "scripts").mkdir()
        shutil.copy2(SCRIPT, self.root / "scripts" / SCRIPT.name)
        rows = json.loads((repository / CATALOG).read_text(encoding="utf-8"))
        original = next(row for row in rows if row["id"] == "unbound.coordinator")
        self.save([original])
        self.git("add", str(CATALOG))
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Shipped Coordinator")
        source = self.root / package / "README.md"
        with source.open("a", encoding="utf-8") as stream:
            stream.write("\\nTest a new archive with the same package version.\\n")
        pack = [sys.executable, "-IB", str(self.root / package / "pack.py"), "--against", "HEAD"]

        result = subprocess.run([*pack, "--app"], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        version = original["version"]
        filename = f"unbound-opencode-coordinator-{version}.tgz"
        archived = (self.catalog.parent / filename).read_bytes()
        row = self.rows()[0]
        self.assertNotEqual(row["bundleSHA256"], original["bundleSHA256"])
        self.assertEqual(row["bundleSHA256"], hashlib.sha256(archived).hexdigest())
        self.assertIn({
            "target": f"private-packages/{version}-{original['bundleSHA256']}/{filename}",
            "pin": version, "version": version,
        }, row["previousVersions"])
        result = subprocess.run([*pack, "--check"], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
