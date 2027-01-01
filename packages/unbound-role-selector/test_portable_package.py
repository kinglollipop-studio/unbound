import io
import json
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


HERE = Path(__file__).resolve().parent


class PortablePackageTest(unittest.TestCase):
    def test_archive_contains_runtime_sources_and_notice_only(self):
        with tempfile.TemporaryDirectory() as directory:
            first = Path(directory) / "first.tgz"
            second = Path(directory) / "second.tgz"
            for target in (first, second):
                subprocess.run([sys.executable, "-B", str(HERE / "pack.py"), str(target)], check=True)
            self.assertEqual(first.read_bytes(), second.read_bytes())
            with tarfile.open(fileobj=io.BytesIO(first.read_bytes()), mode="r:gz") as archive:
                members = archive.getmembers()
                self.assertEqual(len(members), len({member.name for member in members}))
                for member in members:
                    self.assertTrue(member.isfile())
                    name = Path(member.name)
                    self.assertEqual(name.parent, Path("package"))
                    self.assertNotIn(".test.", name.name)
                    self.assertNotIn("-cases.", name.name)
                    self.assertNotIn(name.suffix, {".md", ".py"})
                    if name.name != "package.json":
                        self.assertEqual(archive.extractfile(member).read(), (HERE / name.name).read_bytes())
                self.assertEqual(archive.getmember("package/command.sh").mode, 0o755)
                manifest = json.load(archive.extractfile("package/package.json"))
                original = json.loads((HERE / "package.json").read_bytes())
                self.assertEqual(manifest, {**original, "exports": {".": "./portable.mjs"}})
                self.assertTrue(original["private"])
                self.assertEqual(original["license"], "AGPL-3.0-only")
                archive.getmember("package/LICENSE")
                for name in ("portable.mjs", "index.mjs", "ledger.mjs", "quiet-view.mjs", "unread-visibility.mjs", "workers.mjs"):
                    archive.getmember("package/" + name)


if __name__ == "__main__":
    unittest.main()
