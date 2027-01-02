import os
from configparser import ConfigParser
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
                work=$2 control=$2 state_dir=$2 request_dir=$2 home=$2
                touch "$request_dir/update"
                account=fixture unit=fixture.service
                status_update() { echo "status $*"; }
                systemctl() { echo "systemctl $*"; }
                update_activity() { echo 'snapshot' >&2; printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"commands":0,"calls":0}\n'; }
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
                    printf '{"sessions":1,"jobs":0,"queued":0,"terminals":0,"commands":0,"calls":0}\n'
                else
                    printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"commands":0,"calls":0}\n'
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
            update_activity() { printf '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"commands":0,"calls":1}\n'; }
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

    def test_slow_engine_gets_more_than_sixteen_startup_checks(self):
        run = self.shell(r'''
            ticks=0
            check_local() { return 1; }
            probe_running_release() { ((++ticks >= 17)); }
            systemctl() {
                if [[ $1 == show ]]; then printf 'activating\n'; else return 0; fi
            }
            check_running_release 2.7.0
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_failed_readiness_does_not_leave_restored_settings_to_overwrite_again(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'releases/2.7.0\n' >"$checkpoint/previous"
            printf '8\n' >"$checkpoint/sequence"
            touch "$checkpoint/settings"
            service_user() { cat >/dev/null; printf 'restore\n' >>"$work/calls"; }
            select_release() { return 0; }
            program="$work/opencode"
            check_running_release() { return 1; }
            recover_signed_update || :
            check_running_release() { return 0; }
            recover_signed_update
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((self.scratch / "calls").read_text(), "restore\n")

    def test_a_short_burst_of_repeated_requests_does_not_disable_the_watcher(self):
        parser = ConfigParser()
        parser.read(HERE / "unbound-server-update.path")
        self.assertGreaterEqual(parser["Path"].getint("TriggerLimitBurst"), 20)

    def test_an_engine_with_a_custom_database_path_is_not_updated(self):
        run = self.shell(r'''
            OPENCODE_DB=/var/lib/custom.db /bin/sleep 30 &
            child=$!
            trap 'kill "$child" 2>/dev/null || :; wait "$child" 2>/dev/null || :' EXIT
            /bin/sleep 0.1
            systemctl() { echo "$child"; }
            require_default_database
        ''')
        self.assertNotEqual(run.returncode, 0, run.stdout)
        self.assertIn("custom OpenCode database", run.stderr)

    def test_failed_database_recovery_rearms_the_boot_guard_before_a_manual_start(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'releases/2.7.0\n' >"$checkpoint/previous"
            printf '8\n' >"$checkpoint/sequence"
            touch "$checkpoint/settings" "$checkpoint/database"
            restore_signed_files() { return 1; }
            recover_signed_update
        ''')
        self.assertNotEqual(run.returncode, 0, run.stdout)
        self.assertIn("stop unbound-server-update-boot.service", run.stdout)
        self.assertTrue((self.scratch / "update-backup" / "database").exists())

    def test_restore_does_not_use_the_copy_time_limit(self):
        run = self.shell(r'''
            program=$work/opencode
            service_user() { printf '%s\n' "$*"; }
            database_update restore
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("/usr/bin/timeout", run.stdout)

    def test_recovery_marker_is_detached_before_cleanup_can_remove_sequence(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'releases/2.7.0\n' >"$checkpoint/previous"
            printf '8\n' >"$checkpoint/sequence"
            restore_signed_files() { return 0; }
            rm() {
                if [[ -e $checkpoint ]]; then
                    command rm -f "$checkpoint/sequence"
                    return 1
                fi
                command rm "$@"
            }
            recover_before_start
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((self.scratch / "update-backup").exists())

    def test_terminal_update_can_rearm_a_failed_path_watcher(self):
        run = self.shell("rearm_update_watcher")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(), [
            "systemctl reset-failed unbound-server-update.path",
            "systemctl start unbound-server-update.path",
        ])

    def test_failed_engine_restores_database_before_selecting_previous_release(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'verified snapshot' >"$checkpoint/database"
            touch "$checkpoint/settings"
            database_update() { printf 'restored '; cat; printf '\n'; }
            service_user() { cat >/dev/null; }
            select_release() { echo "selected $1"; }
            program="$work/opencode"
            restore_signed_files releases/2.7.0
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(), ["restored verified snapshot", "selected releases/2.7.0"])

    def test_a_ready_engine_does_not_restore_the_old_database(self):
        run = self.shell(r'''
            checkpoint=$control/update-backup
            mkdir "$checkpoint"
            printf 'releases/2.7.0\n' >"$checkpoint/previous"
            printf '8\n' >"$checkpoint/sequence"
            touch "$checkpoint/database" "$checkpoint/settings"
            record_native_online 2.7.1 1
            record_installed() { echo "recorded $*"; }
            restore_signed_files() { echo "unexpected rollback"; return 1; }
            recover_before_start
        ''')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("recorded 8 2.7.1 1", run.stdout)
        self.assertNotIn("unexpected rollback", run.stdout)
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
