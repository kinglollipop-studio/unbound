import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


class UpdateTransactionTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.scratch / "backup").mkdir()
        self.script = HERE / "server-update.sh"

    def shell(self, commands):
        return subprocess.run(
            ["bash", "-e", "-c", r'''
                source "$1"
                work=$2 control=$2 state_dir=$2 request_dir=$2
                touch "$request_dir/update"
                account=fixture unit=fixture.service
                status_update() { echo "status $*"; }
                systemctl() { echo "systemctl $*"; }
                update_activity() { echo 'snapshot' >&2; printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"calls":0}\n'; }
                sleep() { echo "wait $1"; }
            ''' + commands, "test", self.script, self.scratch],
            capture_output=True, text=True,
        )

    def test_no_stop_when_three_consecutive_reads_cannot_confirm_idle(self):
        run = self.shell(r'''
            i=0
            update_activity() {
                echo read >&2
                i=$(wc -l < "$work/reads")
                echo read >> "$work/reads"
                if ((i % 3 == 2)); then
                    printf '{"sessions":1,"jobs":0,"queued":0,"terminals":0,"calls":0}\n'
                else
                    printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"calls":0}\n'
                fi
            }
            : > "$work/reads"
            wait_and_stop 6
        ''')
        self.assertNotEqual(run.returncode, 0, run.stdout)
        self.assertNotIn("systemctl stop", run.stdout)
        self.assertIn("waiting", run.stdout)
        self.assertIn('"sessions":1', run.stdout)

    def test_stops_only_after_three_activity_snapshots(self):
        run = self.shell("wait_and_stop 6")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stderr.splitlines(), ["snapshot"] * 3)
        self.assertEqual((self.scratch / "systemd.log").read_text().strip(), "systemctl stop fixture.service")

    def test_unavailable_native_activity_never_counts_as_idle(self):
        run = self.shell("update_activity() { return 1; }; wait_and_stop 3")
        self.assertNotEqual(run.returncode, 0)
        self.assertNotIn("systemctl stop", run.stdout)

    def test_cancel_waiting_prevents_a_restart(self):
        run = self.shell(r'''
            sleep() { rm -f -- "$request_dir/update"; }
            wait_and_stop 3
        ''')
        self.assertEqual(run.returncode, 3)
        self.assertFalse((self.scratch / "systemd.log").exists())

    def test_an_active_live_call_holds_the_update(self):
        run = self.shell(r'''
            update_activity() { printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"calls":1}\n'; }
            wait_and_stop 3
        ''')
        self.assertEqual(run.returncode, 1)
        self.assertIn('"calls":1', run.stdout)
        self.assertFalse((self.scratch / "systemd.log").exists())

    def test_cancel_acknowledgment_never_cleans_up_a_later_request(self):
        run = self.shell(r'''
            touch "$request_dir/cancel"
            status_update() {
                test ! -e "$request_dir/update"
                test ! -e "$request_dir/cancel"
                touch "$request_dir/update"
            }
            finish_phase idle canceled
            clear_update_request
            test -f "$request_dir/update"
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_boot_recovery_restores_files_without_starting_or_stopping_opencode(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'releases/2.7.0\n' >"$checkpoint/previous"
            printf '8\n' >"$checkpoint/sequence"
            restore_signed_files() { printf 'restored %s\n' "$1"; }
            recover_before_start
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("restored releases/2.7.0", run.stdout)
        self.assertIn("status rolled_back", run.stdout)
        self.assertNotIn("systemctl", run.stdout)
        self.assertFalse((self.scratch / "update-backup").exists())

    def test_restore_puts_back_exact_personal_config_and_absence(self):
        home = self.scratch / "home"
        config = home / ".config" / "opencode"
        config.mkdir(parents=True)
        original = b'{"plugins":["example-personal-plugin"],"permissions":[ ]}\n'
        (config / "opencode.json").write_bytes(original)
        helper = str(HERE / "update_settings.py")
        command = ["python3", "-IB", helper]
        env = {**os.environ, "HOME": str(home)}
        backup = subprocess.check_output(command + ["snapshot"], env=env)
        (config / "opencode.json").write_text("candidate")
        (config / "AGENTS.md").write_text("candidate instructions")
        subprocess.run(command + ["restore"], input=backup, check=True, env=env)
        self.assertEqual((config / "opencode.json").read_bytes(), original)
        self.assertFalse((config / "AGENTS.md").exists())


if __name__ == "__main__":
    unittest.main()
