import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest

PACKAGE = Path(__file__).resolve().parent
INSTALL = PACKAGE / "server/install.sh"
TEMPLATES = PACKAGE / "server/systemd"


def run_install(*args, env=None, installer=INSTALL):
    merged = os.environ.copy()
    merged.update(env or {})
    return subprocess.run(["sh", str(installer), *args], env=merged, text=True, capture_output=True)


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


    def test_mac_host_probe_is_noninteractive_and_does_not_touch_the_bridge(self):
        commands = self.root / "bin"
        commands.mkdir()
        ssh = commands / "ssh"
        ssh.write_text("""#!/bin/sh
printf '%s\\n' "$@" > "$SSH_ARGS"
printf '%s' '/Users/test account'
""")
        ssh.chmod(0o755)
        arguments = self.root / "ssh-args"
        result = subprocess.run(["sh", str(PACKAGE / "server/server-chrome.sh"), "check-mac-host"],
                                env={"PATH": f"{commands}:{os.environ['PATH']}",
                                     "SERVER_MAC_SSH_HOST": "test-mac", "SSH_ARGS": str(arguments)},
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        args = arguments.read_text().splitlines()
        self.assertEqual(args[-2], "test-mac")
        self.assertIn("Darwin", args[-1])
        self.assertIn("BatchMode=yes", args)
        self.assertIn("StrictHostKeyChecking=yes", args)
        self.assertIn("ClearAllForwardings=yes", args)
        self.assertNotIn("-L", args)

    def upgrade_fixture(self, *, active="active", host="", reachable=True, custom_account=False, reload_needed=False):
        package = self.root / "package"
        shutil.copytree(PACKAGE, package)
        prefix = self.root / "opt"
        installer = package / "server/install.sh"
        installer.write_text(installer.read_text().replace("/opt/unbound", str(prefix)))
        previous = prefix / "releases/server-chrome-0.4.3"
        previous.mkdir(parents=True)
        current = prefix / "server-chrome"
        current.symlink_to(previous)
        state_root = self.root / "state"
        state = state_root / "server-chrome"
        state.mkdir(parents=True)
        state.chmod(0o750)
        (state / "profile").mkdir()
        (state / "profile/Preferences").write_text("keep")
        user, group = ("browser", "browsers") if custom_account else ("unbound", "unbound")
        for template in TEMPLATES.glob("*.service"):
            unit = template.read_text().replace("/var/lib/unbound/opencode", str(state_root))
            unit = unit.replace("User=unbound", f"User={user}").replace("Group=unbound", f"Group={group}")
            (self.units / template.name).write_text(unit)
        mac_drop_in = self.units / "unbound-server-chrome-mac.service.d"
        mac_drop_in.mkdir()
        if host:
            (mac_drop_in / "override.conf").write_text(f"[Service]\nEnvironment=SERVER_MAC_SSH_HOST={host}\n")

        # The installer runs against real files; only host processes and package installation are replaced.
        commands = self.root / "bin"
        commands.mkdir()
        log = self.root / "calls"
        stub = commands / "stub"
        stub.write_text("""#!/bin/sh
set -eu
command=${0##*/}
case "$command" in
    id) printf '0\\n';;
    google-chrome|node|chown) ;;
    npm) printf 'npm\\n' >> "$LOG";;
    apt-get) printf 'apt-get\\n' >> "$LOG";;
    systemctl)
        if [ "$1" = show ]; then
            case "$2" in
                --property=ActiveState) printf '%s\\n' "$ACTIVE";;
                --property=NeedDaemonReload) printf '%s\\n' "$RELOAD_NEEDED";;
                --property=User) printf '%s\\n' "$MAC_USER";;
                --property=Group) printf '%s\\n' "$MAC_GROUP";;
                --property=Environment) printf '%s\\n' "$MAC_ENVIRONMENT";;
                --property=EnvironmentFiles|--property=PassEnvironment|--property=UnsetEnvironment) ;;
                *) exit 2;;
            esac
        else
            printf 'systemctl %s\\n' "$*" >> "$LOG"
        fi
        ;;
    runuser)
        printf 'probe %s\\n' "$*" >> "$LOG"
        test "$(readlink "$CURRENT")" = "$PREVIOUS"
        test "$REACHABLE" = yes
        ;;
    *) exit 2;;
esac
""")
        stub.chmod(0o755)
        for name in ("id", "google-chrome", "node", "chown", "npm", "apt-get", "systemctl", "runuser"):
            (commands / name).symlink_to(stub)
        env = {
            "LOG": str(log),
            "PATH": f"{commands}:{os.environ['PATH']}",
            "CURRENT": str(current), "PREVIOUS": str(previous),
            "SERVER_CHROME_UNIT_DIR": str(self.units), "ACTIVE": active,
            "RELOAD_NEEDED": "yes" if reload_needed else "no",
            "MAC_USER": user, "MAC_GROUP": group,
            "MAC_ENVIRONMENT": f"HOME={state_root}/home SERVER_CHROME_STATE={state}"
                               + (f" SERVER_MAC_SSH_HOST={host}" if host else ""),
            "REACHABLE": "yes" if reachable else "no",
        }
        result = run_install(env=env, installer=installer)
        calls = log.read_text().splitlines() if log.exists() else []
        return result, current, previous, state, calls

    def test_updates_0_4_3_without_changing_the_installed_account_or_state(self):
        result, current, previous, state, calls = self.upgrade_fixture(
            host="test-mac", custom_account=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(current.resolve().name, "server-chrome-0.4.4")
        self.assertTrue(previous.is_dir())
        self.assertEqual((state / "profile/Preferences").read_text(), "keep")
        self.assertEqual(state.stat().st_mode & 0o777, 0o750)
        chrome = (self.units / "unbound-server-chrome-chrome.service").read_text()
        self.assertIn("User=browser\nGroup=browsers\n", chrome)
        self.assertIn(f"SERVER_CHROME_STATE={state}", chrome)
        mac = self.units / "unbound-server-chrome-mac.service.d/override.conf"
        self.assertEqual(mac.read_text(), "[Service]\nEnvironment=SERVER_MAC_SSH_HOST=test-mac\n")
        probe = next(call for call in calls if call.startswith("probe "))
        self.assertIn("-u browser -g browsers", probe)
        self.assertIn("SERVER_MAC_SSH_HOST=test-mac", probe)
        self.assertFalse(any(call.startswith("systemctl restart ") and
                             ("chrome-chrome" in call or "chrome-screen" in call) for call in calls))

    def test_active_legacy_mac_without_explicit_host_leaves_release_unchanged(self):
        result, current, previous, _, calls = self.upgrade_fixture()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SERVER_MAC_SSH_HOST", result.stderr)
        self.assertEqual(current.resolve(), previous)
        self.assertEqual(calls, [])

    def test_failed_mac_probe_leaves_release_unchanged(self):
        result, current, previous, _, calls = self.upgrade_fixture(host="test-mac", reachable=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not verify the Mac SSH host", result.stderr)
        self.assertEqual(current.resolve(), previous)
        self.assertEqual([call.split()[0] for call in calls], ["probe"])

    def test_pending_mac_unit_change_is_not_mistaken_for_its_loaded_host(self):
        result, current, previous, _, calls = self.upgrade_fixture(host="test-mac", reload_needed=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("daemon-reload", result.stderr)
        self.assertEqual(current.resolve(), previous)
        self.assertEqual(calls, [])

    def test_inactive_optional_mac_bridge_needs_no_host(self):
        result, current, _, _, calls = self.upgrade_fixture(active="inactive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(current.resolve().name, "server-chrome-0.4.4")
        self.assertFalse(any(call.startswith("probe ") for call in calls))

if __name__ == "__main__":
    unittest.main()
