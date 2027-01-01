import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

PACKAGE = Path(__file__).resolve().parent
INSTALL = PACKAGE / "vault/install.sh"


class VaultUnitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def render(self, existing, destination):
        return subprocess.run(["sh", str(INSTALL), "--render-unit", str(existing), str(destination)],
                              text=True, capture_output=True)

    def test_new_install_uses_default_credential_path(self):
        destination = self.root / "unit"
        result = self.render(self.root / "missing", destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("LoadCredential=relay-token:/etc/unbound-passwords/relay-token", destination.read_text())
        self.assertIn("Group=unbound", destination.read_text().splitlines())

    def test_update_keeps_the_installed_service_group(self):
        existing = self.root / "installed"
        existing.write_text(
            "[Service]\n"
            "Group=old-group\n"
            " Group = opencode-fixture\n"
        )
        destination = self.root / "unit"
        result = self.render(existing, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        groups = [line.split("=", 1)[1].strip() for line in destination.read_text().splitlines()
                  if line.split("=", 1)[0].strip() == "Group"]
        self.assertEqual(groups, ["opencode-fixture"])

    def test_update_keeps_a_continued_service_group(self):
        existing = self.root / "installed"
        existing.write_text("[Service]\nGroup=\\\n# Group for the socket\n  opencode-fixture\n"
                            "ExecStart=/some/program \\\nGroup=not-a-unit-directive\n")
        destination = self.root / "unit"
        result = self.render(existing, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(destination.read_text(), r"(?m)^Group=\s*opencode-fixture$")

    def test_update_keeps_existing_credential_path(self):
        existing = self.root / "installed"
        existing.write_text(
            "[Service]\n"
            "LoadCredential=relay-token:/legacy/state/browse/relay-token#1&\n"
        )
        destination = self.root / "unit"
        result = self.render(existing, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        text = destination.read_text()
        self.assertIn("LoadCredential=relay-token:/legacy/state/browse/relay-token#1&", text.splitlines())
        self.assertNotIn("/etc/unbound-passwords/relay-token", text)

    def test_render_mode_only_needs_an_existing_unit_path_when_present(self):
        existing = self.root / "installed"
        existing.write_text("[Service]\nExecStart=/bin/true\n")
        destination = self.root / "unit"
        result = self.render(existing, destination)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("LoadCredential=relay-token:/etc/unbound-passwords/relay-token", destination.read_text())


class VaultInstallTests(unittest.TestCase):
    def test_staged_plugin_entry_point_imports(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "package"
            shutil.copytree(PACKAGE, package, ignore=shutil.ignore_patterns("node_modules"))
            # The installer copies the bundled npm dependencies into the release.
            # Seed small stand-ins so this check does not need a network install.
            for name, source in (("tldts", "export const getDomain = () => undefined\n"),
                                 ("tldts-core", "export function getDomain() { return undefined }\n")):
                dependency = package / "node_modules" / name
                dependency.mkdir(parents=True)
                (dependency / "package.json").write_text(
                    '{"name": "%s", "version": "0.0.0", "type": "module", "exports": "./index.js"}' % name)
                (dependency / "index.js").write_text(source)
            installer = package / "vault/install.sh"
            # Exercise the installer's actual copy step, but relocate the
            # system paths and stop at the first download. No live services.
            dest = root / "install"
            installer.write_text(installer.read_text()
                                 .replace("/opt/unbound", str(dest))
                                 .replace("/etc/unbound-passwords.json", str(root / "settings.json")))
            commands = root / "bin"
            commands.mkdir()
            curl = commands / "curl"
            curl.write_text("#!/bin/sh\nexit 42\n")
            curl.chmod(0o755)
            install = subprocess.run(
                ["sh", str(installer)], capture_output=True, text=True,
                env={**os.environ, "PATH": f"{commands}:{os.environ['PATH']}",
                     "UNBOUND_SYSTEMD_UNIT_DIR": str(root / "units")},
            )
            self.assertEqual(install.returncode, 42, install.stderr)
            (entry,) = (dest / "releases").glob("secret-*.new/index.mjs")
            load = subprocess.run(
                ["node", "--input-type=module", "-e",
                 'import plugin from "./index.mjs"; if (typeof plugin.setup !== "function") process.exit(1)'],
                cwd=entry.parent, capture_output=True, text=True,
            )
            self.assertEqual(load.returncode, 0, load.stderr)


if __name__ == "__main__":
    unittest.main()
