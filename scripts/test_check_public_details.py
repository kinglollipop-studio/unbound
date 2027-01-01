"""Regression tests for the public metadata and private details check."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


CHECK = Path(__file__).resolve().with_name("check_public_details.py")


class PublicDetailsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Example Maintainer")
        self.git("config", "user.email", "1234+example@users.noreply.github.com")
        self.git("config", "commit.gpgsign", "false")
        self.write("README.md", "OpenCode example: https://example.com\n")
        self.base = self.commit("Start with clean source")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, text=True).strip()

    def write(self, name, body):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)

    def commit(self, subject):
        self.git("add", ".")
        self.git("commit", "-qm", subject)
        return self.git("rev-parse", "HEAD")

    def scan(self, head, event=None, base=None):
        arguments = [sys.executable, "-I", str(CHECK), "--head", head]
        if base is not None:
            arguments.extend(["--base", base])
        env = os.environ.copy()
        env.pop("GITHUB_EVENT_PATH", None)
        if event is not None:
            self.write("event.json", json.dumps({"pull_request": event}))
            env["GITHUB_EVENT_PATH"] = str(self.repo / "event.json")
        return subprocess.run(arguments, cwd=self.repo, env=env, text=True, capture_output=True)

    def test_public_example_and_noreply_pass(self):
        self.write("example.md", "Use ~/.config/opencode with https://example.com or 127.0.0.1.\n")
        result = self.scan(self.commit("Document a setup example"), base=self.base)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_removed_private_path_is_still_blocked_without_printing_it(self):
        private_path = "/Users/" + "example-owner/Library/Example"
        self.write("notes.md", f"Working copy: {private_path}\n")
        self.commit("Add a note")
        (self.repo / "notes.md").unlink()
        result = self.scan(self.commit("Remove note"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private path", result.stderr)
        self.assertNotIn(private_path, result.stdout + result.stderr)

    def test_binary_signing_file_is_blocked(self):
        self.write("sample.mobileprovision", "fixture contents")
        result = self.scan(self.commit("Add sample"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private file", result.stderr)

    def test_author_and_committer_use_noreply_addresses(self):
        address = "maintainer@example.org"
        self.git("config", "user.email", address)
        self.write("README.md", "Reword public description")
        result = self.scan(self.commit("Edit readme"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("noreply", result.stderr)
        self.assertNotIn(address, result.stderr)

    def test_private_location_in_commit_identity_is_blocked(self):
        self.git("config", "user.name", "Example /Users/" + "personal-owner/Workspace")
        self.write("README.md", "Edit the explanation")
        result = self.scan(self.commit("Update help"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private path", result.stderr)
        self.assertNotIn("personal-owner", result.stderr)

    def test_readable_private_url_in_binary_file_is_blocked(self):
        (self.repo / "fixture.bin").write_bytes(
            b"\x00metadata https://private-fixture." + b"local/path\x00"
        )
        result = self.scan(self.commit("Add binary fixture"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private URL", result.stderr)

    def test_pr_body_and_source_branch_are_checked_without_interpretation(self):
        body = "Build on https://workstation.example-tailnet." + "ts.net with $(false)"
        result = self.scan(self.base, {"title": "A patch", "body": body, "head": {"ref": "feature/test"}}, self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private URL", result.stderr)
        self.assertNotIn(body, result.stderr)
        result = self.scan(self.base, {"title": "A patch", "body": None, "head": {"ref": "work/machine.local"}}, self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private URL", result.stderr)

    def test_new_private_host_in_test_source_is_also_blocked(self):
        self.write("packages/example/setup.test.mjs", "Connect to https://" + "private-box.local")
        result = self.scan(self.commit("Update tests"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private URL", result.stderr)

    def test_unrelated_history_cannot_enter_via_a_merge(self):
        tree = self.git("rev-parse", "HEAD^{tree}")
        other_root = self.git("commit-tree", tree, "-m", "A different source archive")
        self.git("merge", "--allow-unrelated-histories", "--no-edit", other_root)
        result = self.scan(self.git("rev-parse", "HEAD"), base=self.base)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("unrelated Git history", result.stderr)

    def test_full_snapshot_check_includes_initial_tree(self):
        self.write("private-notes.md", "Run from /home/" + "example-owner/workspace")
        result = self.scan(self.commit("Document checkout"))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("private path", result.stderr)


if __name__ == "__main__":
    unittest.main()
