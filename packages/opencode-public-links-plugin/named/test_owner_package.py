#!/usr/bin/env python3
"""Exercise archive provenance and scratch-only undo at the CLI boundary."""
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]


class OwnerPackageTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="named-package-test.", dir="/tmp/opencode")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.stage = self.root / "disposable"
        self.stage.mkdir(mode=0o700)
        self.revision = subprocess.check_output(["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip()

    def cli(self, script, *args):
        return subprocess.run([sys.executable, "-IB", str(HERE / script), *map(str, args)],
                              capture_output=True, text=True)

    def package(self, action, archive):
        return self.cli("owner-package.py", action, "--source-tree", ROOT,
                        "--revision", self.revision, "--archive", archive)

    def test_exact_archive_is_reproducible_and_contains_the_original_lock(self):
        first, second = (self.stage / f"{n}.tar.gz" for n in (1, 2))
        one, two = (self.package("build", f) for f in (first, second))
        self.assertEqual(one.returncode, 0, one.stderr)
        self.assertEqual(two.returncode, 0, two.stderr)
        self.assertEqual(first.read_bytes(), second.read_bytes())
        self.assertEqual(first.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(one.stdout)["sourceCommit"], self.revision)
        with tarfile.open(first) as tar:
            names = tar.getnames()
            for original in ("package-lock.json", "../guest-comment-write.mjs", "../public-owner.mjs", "../publish-intent.mjs"):
                expected = subprocess.check_output(["git", "-C", str(ROOT), "show",
                    f"{self.revision}:packages/opencode-public-links-plugin/"
                    + (original[3:] if original.startswith("../") else f"named/{original}")])
                self.assertEqual(tar.extractfile(f"package/{Path(original).name}").read(), expected)
            self.assertIn("package/named/owner-plugin.mjs", names)
            self.assertIn("package/named/comment-wire.mjs", names)
            self.assertIn("package/named/runtime-dom.mjs", names)
            self.assertIn("package/named/seat-admin.mjs", names)
            self.assertNotIn("package/named/authority-worker.mjs", names)
            self.assertFalse(any(n.endswith((".test.mjs", ".py", ".jsonc")) for n in names))
        self.assertEqual(self.package("verify", first).returncode, 0)
        first.write_bytes(first.read_bytes() + b"changed")
        self.assertNotEqual(self.package("verify", first).returncode, 0)

    def test_undo_only_removes_its_exact_entry_and_refuses_unknown_authority(self):
        archive = self.stage / "owner.tar.gz"
        built = self.package("build", archive)
        self.assertEqual(built.returncode, 0, built.stderr)
        with tarfile.open(archive) as tar:
            tar.extractall(self.stage, filter="data")
        config = self.stage / "opencode.jsonc"
        before = b'''{
  "unrelated": {"plugins": ["ignore"]},
  "plugins": [
    // Preserve comments and trailing commas.
    {"package": "public-pin", "options": {"enabled": false}},
  ],
  "model": "fixture/old",
}
'''
        config.write_bytes(before)
        config.chmod(0o600)
        db = self.stage / "authority-fixture.sqlite"
        argv = ("--fixture-root", self.stage, "--package-dir", self.stage / "package", "--port", 13042)

        def run(action, *flags):
            return self.cli("rehearse-owner-config.py", action, *argv, *flags)

        result = run("stage", "--exclusive-fixture-writer")
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertEqual(config.read_bytes(), before)

        subprocess.run(["node", "--no-warnings", "--input-type=module", "-e", """
import { DatabaseSync } from "node:sqlite"
import { NamedShares } from "./authority.mjs"
const db = new DatabaseSync(process.argv[1])
const sql = (query, ...args) => db.prepare(query).all(...args)
new NamedShares({ sql, transactionSync: (fn) => fn(), origin: "https://named.invalid",
                  audience: "fixture", provider: {}, bootstrapEmail: "owner@example.invalid" })
db.exec("CREATE TABLE authority_target (pinned TEXT PRIMARY KEY)")
db.exec("INSERT INTO authority_target VALUES ('invented fixture authority')")
db.close()
""", str(db)], cwd=HERE, check=True)
        db.chmod(0o600)
        result = run("stage", "--exclusive-fixture-writer")
        self.assertEqual(result.returncode, 0, result.stderr)
        changed = config.read_bytes()
        self.assertIn(b'"namedFile"', changed)
        self.assertEqual(run("verify").returncode, 0)
        self.assertEqual(run("stage", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.read_bytes(), changed)
        self.assertNotEqual(run("undo").returncode, 0)

        for mutate, clear in [
            ("INSERT INTO used_releases (share_id, release) VALUES ('stopped', 'old')", "DELETE FROM used_releases"),
            ("INSERT INTO named_removed_addresses VALUES ('example@example.org')", "DELETE FROM named_removed_addresses"),
            ("INSERT INTO named_policy_superseded VALUES ('[]',1)", "DELETE FROM named_policy_superseded"),
            ("INSERT INTO guest_comment_receipts (comment,receipt_hash,create_fingerprint,deleted) VALUES (1,'hash','fingerprint',1)",
             "DELETE FROM guest_comment_receipts"),
            ("INSERT INTO named_comment_mutations (email,at) VALUES ('example@example.org',1)",
             "DELETE FROM named_comment_mutations"),
            ("DROP TABLE named_policy_confirmation",
             "CREATE TABLE named_policy_confirmation (singleton INTEGER PRIMARY KEY, target TEXT NOT NULL, observed_at INTEGER NOT NULL)"),
            ("CREATE TABLE unknown (state TEXT)", "DROP TABLE unknown"),
            ("UPDATE sqlite_sequence SET seq=1", "UPDATE sqlite_sequence SET seq=0"),
        ]:
            with sqlite3.connect(db) as con:
                con.execute(mutate)
            result = run("undo", "--exclusive-fixture-writer")
            self.assertNotEqual(result.returncode, 0, result.stderr)
            self.assertEqual(config.read_bytes(), changed)
            with sqlite3.connect(db) as con:
                con.execute(clear)
        other_change = changed.replace(b"fixture/old", b"fixture/new")
        config.write_bytes(other_change)
        result = run("undo", "--exclusive-fixture-writer")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(config.read_bytes(), before.replace(b"fixture/old", b"fixture/new"))
        self.assertEqual(run("undo", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.stat().st_mode & 0o777, 0o600)
        originally_empty = b'{"plugins":[/* Preserve this empty-array comment. */]}'
        config.write_bytes(originally_empty)
        self.assertEqual(run("stage", "--exclusive-fixture-writer").returncode, 0)
        saved = config.read_bytes()
        edited = saved.replace(b"127.0.0.1:13042", b"127.0.0.1:13043")
        config.write_bytes(edited)
        self.assertNotEqual(run("undo", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.read_bytes(), edited)
        config.write_bytes(saved)
        self.assertEqual(run("undo", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.read_bytes(), originally_empty)
        with sqlite3.connect(db) as con:
            con.execute("DROP TABLE named_comment_mutations")
        self.assertEqual(run("stage", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(run("undo", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.read_bytes(), originally_empty)
        with sqlite3.connect(db) as con:
            con.execute("DROP TABLE guest_comment_receipts")
        self.assertEqual(run("stage", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(run("undo", "--exclusive-fixture-writer").returncode, 0)
        self.assertEqual(config.read_bytes(), originally_empty)

    def test_config_symlink_cannot_change_a_different_file(self):
        target = self.root / "unrelated.jsonc"
        target.write_text('{"plugins":[]}')
        target.chmod(0o600)
        (self.stage / "opencode.jsonc").symlink_to(target)
        result = self.cli("rehearse-owner-config.py", "undo", "--fixture-root", self.stage,
                          "--package-dir", self.stage / "package", "--port", 13042, "--exclusive-fixture-writer")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(target.read_text(), '{"plugins":[]}')


if __name__ == "__main__":
    unittest.main()
