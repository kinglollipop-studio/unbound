import os
from pathlib import Path
import subprocess
import tempfile
import unittest

PACKAGE = Path(__file__).resolve().parent
INSTALL = PACKAGE / "server/install.sh"
TEMPLATES = PACKAGE / "server/systemd"


def run_install(*args, env=None):
    merged = os.environ.copy()
    merged.update(env or {})
    return subprocess.run(["sh", str(INSTALL), *args], env=merged, text=True, capture_output=True)


class InstallUnitsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.units = self.root / "installed"
        self.units.mkdir()

    def tearDown(self):
        self.temp.cleanup()

    def test_new_install_uses_neutral_layout(self):
        rendered = self.root / "rendered"
        result = run_install("--render-units", str(rendered), env={"SERVER_CHROME_UNIT_DIR": str(self.units)})
        self.assertEqual(result.returncode, 0, result.stderr)
        chrome = (rendered / "unbound-server-chrome-chrome.service").read_text()
        mac = (rendered / "unbound-server-chrome-mac.service").read_text()
        self.assertIn("HOME=/var/lib/unbound/opencode/home SERVER_CHROME_STATE=/var/lib/unbound/opencode/server-chrome", chrome)
        self.assertIn("RequiresMountsFor=/var/lib/unbound/opencode", mac)
        self.assertIn("User=unbound", chrome)
        self.assertIn("Group=unbound", chrome)

    def test_update_keeps_existing_state_root_and_accepts_old_descriptions(self):
        # An earlier package installation used a different state root and description wording.
        for template in sorted(TEMPLATES.glob("*.service")):
            text = template.read_text().replace("/var/lib/unbound/opencode", "/legacy/state/unbound")
            if template.name == "unbound-server-chrome-mac.service":
                text = text.replace("Server Chrome: the user's Mac for paired apps",
                                    "Server Chrome: the owner's Mac for paired apps")
            if template.name == "unbound-server-chrome-touch.service":
                text = text.replace("Server Chrome: touch input for paired apps",
                                    "Server Chrome: the owner's fingers")
            (self.units / template.name).write_text(text)
        rendered = self.root / "rendered"
        env = {"SERVER_CHROME_UNIT_DIR": str(self.units)}
        result = run_install("--render-units", str(rendered), env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        for service in rendered.glob("*.service"):
            text = service.read_text()
            self.assertIn("/legacy/state/unbound", text)
            self.assertNotIn("/var/lib/unbound/opencode", text)
        result = run_install("--check-units", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_explicit_root_and_account_overrides(self):
        rendered = self.root / "rendered"
        result = run_install("--render-units", str(rendered), env={
            "SERVER_CHROME_UNIT_DIR": str(self.units),
            "SERVER_CHROME_STATE_ROOT": "/var/lib/unbound-opencode/",
            "SERVER_CHROME_USER": "unbound-opencode",
            "SERVER_CHROME_GROUP": "unbound-opencode",
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        chrome = (rendered / "unbound-server-chrome-chrome.service").read_text()
        self.assertIn("HOME=/var/lib/unbound-opencode/home SERVER_CHROME_STATE=/var/lib/unbound-opencode/server-chrome", chrome)
        self.assertIn("User=unbound-opencode", chrome)
        self.assertIn("Group=unbound-opencode", chrome)

    def test_customized_unit_file_is_refused_before_overwrite(self):
        env = {"SERVER_CHROME_UNIT_DIR": str(self.units)}
        rendered = self.root / "rendered"
        self.assertEqual(run_install("--render-units", str(rendered), env=env).returncode, 0)
        for service in rendered.glob("*.service"):
            (self.units / service.name).write_bytes(service.read_bytes())
        mac = self.units / "unbound-server-chrome-mac.service"
        mac.write_text(mac.read_text().replace(
            "Environment=HOME=/var/lib/unbound/opencode/home",
            "Environment=SERVER_MAC_SSH_HOST=other-mac HOME=/var/lib/unbound/opencode/home"))
        result = run_install("--check-units", env=env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unbound-server-chrome-mac.service was changed", result.stderr)

    def test_mac_part_requires_an_explicit_ssh_host(self):
        state = self.root / "state"
        env = {"PATH": os.environ["PATH"], "SERVER_CHROME_STATE": str(state)}
        result = subprocess.run(["sh", str(PACKAGE / "server/server-chrome.sh"), "mac"], env=env, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SERVER_MAC_SSH_HOST", result.stderr)


if __name__ == "__main__":
    unittest.main()
