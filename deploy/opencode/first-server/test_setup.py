"""Offline contracts for the one-command setup; no test runs the installer as root."""
import json
import os
from pathlib import Path
import pty
import select
import subprocess
import tempfile
import time
import unittest

SCRIPT = Path(__file__).with_name("setup.sh")
HOST = "fixture.example.ts.net"
PROXY = "http://127.0.0.1:4096"


class SetupTests(unittest.TestCase):
    def shell(self, commands, *args, stdin=""):
        return subprocess.run(
            ["bash", "-c", 'source "$1" || exit 99; shift; ' + commands, "test", SCRIPT, *args],
            input=stdin, capture_output=True, text=True,
        )

    def seed_settings(self, directory, fresh):
        return self.shell('home=$1; service_user() { HOME="$home" "$@"; }; '
                          'seed_settings "$2"', str(directory), fresh)

    def test_new_server_enables_native_home_memory(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.seed_settings(directory, "yes")
            self.assertEqual(run.returncode, 0, run.stderr)
            value = json.loads((Path(directory) / ".config/opencode/opencode.json").read_text())
            self.assertIs(value["experimental"]["home_memory"], True)

    def test_retry_does_not_enable_home_memory_for_an_existing_account(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".config/opencode/opencode.json"
            run = self.seed_settings(directory, "no")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertNotIn("home_memory", json.loads(path.read_text())["experimental"])
            opted_out = '{"experimental":{"home_memory":false}}\n'
            path.write_text(opted_out)
            run = self.seed_settings(directory, "no")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(path.read_text(), opted_out)

    def test_after_initial_pairing_output_explains_model_use_and_opt_out(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "serve-host").write_text(HOST)
            run = self.shell(r'''
                work=$1 control=$1 host=$2
                tail_info() { connection=Running; }
                current_route() { printf 'ours\n'; }
                anonymous_status() { printf '401\n'; }
                authorized() { printf '{"code":"example","expires_in":300}\n'; }
                qrencode() { cat >/dev/null; }
                show_pair "$3"
            ''', directory, HOST, "install")
        self.assertEqual(run.returncode, 0, run.stderr)
        notice = run.stdout.splitlines()[-1]
        self.assertIn("can send recent chat text from your projects", notice)
        self.assertIn("AI model it uses for daily cleanup", notice)
        self.assertIn("Experiments → Shared home memory", notice)
        self.assertIn("New iPhone or iPad: open Unbound, send the first message, then choose Scan the code.", run.stdout)
        self.assertIn("New Mac: open Unbound, send the first message, choose Another computer", run.stdout)
        self.assertIn("paste the link below into Pairing link, then click Continue", run.stdout)
        self.assertIn("find Pair with a server", run.stdout)
        self.assertIn("choose Connect this device (or Pair with OpenCode)", run.stdout)
        app = SCRIPT.parents[3] / "apple/OpenCodeKit/Sources/OpenCodeKit"
        screens = (app / "OCLearnViews.swift").read_text() + (app / "OCServerViews.swift").read_text()
        for label in ("Scan the code", "Another computer", "Pairing link", "Continue", "Pair with a server",
                      "Connect this device", "Pair with OpenCode"):
            self.assertIn(f'"{label}"', screens)
        self.assertIn("Claude Code is optional. To use Claude Agent, run sudo unbound-server claude.", run.stdout)

    def test_partial_download_never_runs_or_sets_up_the_installer(self):
        data = SCRIPT.read_text().rstrip()
        last_line = data.rsplit("\n", 1)[1]
        for missing in range(1, len(last_line) + 1):
            run = subprocess.run(
                ["bash", "-s", "--", "invalid-fixture-action"],
                input=data[:-missing], capture_output=True, text=True,
            )
            self.assertEqual(run.stdout, "")
            self.assertNotIn("Use install, pair", run.stderr)

    def test_complete_piped_script_reaches_argument_validation(self):
        run = subprocess.run(
            ["bash", "-s", "--", "invalid-fixture-action"],
            input=SCRIPT.read_text(), capture_output=True, text=True,
        )
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("Use install, pair, claude, update, remove, or reset-sign-ins", run.stderr)

    def test_boot_on_upgraded_linux_needs_no_platform_check_when_there_is_nothing_to_recover(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.shell(r'''
                control=$1
                platform() { echo "installer no longer supports this Linux release" >&2; return 1; }
                create_work_dir() { echo "unexpected temporary directory" >&2; return 1; }
                main recover-before-start
            ''', directory)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stderr, "")

    def test_boot_does_not_take_the_update_lock_after_settings_are_restored(self):
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "update-backup").mkdir()
            run = self.shell(r'''
                control=$1
                create_work_dir() { echo "unexpected temporary directory" >&2; return 1; }
                main recover-before-start
            ''', directory)
            self.assertEqual(run.returncode, 0, run.stderr)

    def test_installed_command_recreates_the_complete_entry_point(self):
        run = self.shell("write_installer")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue(run.stdout.startswith("#!/usr/bin/env bash\n"))
        nested = subprocess.run(
            ["bash", "-s", "--", "invalid-fixture-action"],
            input=run.stdout, capture_output=True, text=True,
        )
        self.assertNotEqual(nested.returncode, 0)
        self.assertIn("Use install, pair, claude, update, remove, or reset-sign-ins", nested.stderr)

    def test_failed_explicit_claude_install_explains_how_to_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.shell(r'''
                home=$1 work=$1
                download() { return 1; }
                install_claude
            ''', directory)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("run sudo unbound-server claude again", run.stderr)

    def test_https_question_reads_the_terminal_not_the_script_stream(self):
        pid, terminal = pty.fork()
        if pid == 0:
            os.execlp("bash", "bash", "-c", r'''
                source "$1"
                exec </dev/null
                tail_info() {
                    connection=Running host=fixture.example.ts.net
                    cert=${cert_after_prompt:-no}
                    cert_after_prompt=yes
                }
                connect_tailscale
                printf 'continued after Enter\n'
            ''', "test", SCRIPT)
        output = b""
        answered = False
        deadline = time.monotonic() + 5
        try:
            while b"continued after Enter" not in output:
                remaining = deadline - time.monotonic()
                self.assertGreater(remaining, 0, output)
                self.assertTrue(select.select([terminal], [], [], remaining)[0], output)
                try:
                    chunk = os.read(terminal, 4096)
                except OSError:
                    self.fail(f"Installer exited before reading the terminal: {output!r}")
                self.assertTrue(chunk, output)
                output += chunk
                if b"HTTPS Certificates" in output and not answered:
                    os.write(terminal, b"\n")
                    answered = True
            self.assertTrue(answered)
        finally:
            os.close(terminal)
            os.waitpid(pid, 0)

    def test_downloads_stage_on_disk_not_the_runtime_tmpfs(self):
        run = self.shell('mktemp() { printf "%s\\n" "$@"; }; create_work_dir')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(), ["-d", "/var/tmp/unbound-opencode.XXXXXX"])

    def test_platforms_choose_exact_release_archives(self):
        with tempfile.TemporaryDirectory() as directory:
            os_release = Path(directory) / "os-release"
            for distro, release in (("ubuntu", "24.04"), ("debian", "13")):
                os_release.write_text(f"ID={distro}\nVERSION_ID={release}\n")
                for cpu, asset in (("x86_64", "x64"), ("aarch64", "arm64")):
                    with self.subTest(distro=distro, cpu=cpu):
                        run = self.shell('platform "$1" "$2"; printf "%s\\n" "$asset"', str(os_release), cpu)
                        self.assertEqual(run.returncode, 0, run.stderr)
                        self.assertEqual(run.stdout.strip(), f"opencode-linux-{asset}.tar.gz")

    def test_unsupported_os_has_single_next_step(self):
        with tempfile.TemporaryDirectory() as directory:
            os_release = Path(directory) / "os-release"
            os_release.write_text("ID=fedora\nVERSION_ID=45\n")
            run = self.shell('platform "$1" x86_64', str(os_release))
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stderr.strip().splitlines(), ["Use Ubuntu 24.04 LTS or Debian 13, then paste the setup command again."])

    def serve(self, data):
        return self.shell('serve_state "$1"', HOST, stdin=json.dumps(data))

    def test_empty_and_exact_private_route_are_distinct(self):
        self.assertEqual(self.serve(None).stdout.strip(), "empty")
        data = {"TCP": {"443": {"HTTPS": True}}, "Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": PROXY}}}}}
        self.assertEqual(self.serve(data).stdout.strip(), "ours")

    def test_existing_route_is_not_safe_to_replace(self):
        data = {"TCP": {"443": {"HTTPS": True}}, "Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8000"}}}}}
        self.assertEqual(self.serve(data).stdout.strip(), "occupied")
        self.assertEqual(self.serve({"Foreground": {"other": data}}).stdout.strip(), "occupied")

    def test_funnel_wins_even_if_serve_points_to_the_right_service(self):
        data = {
            "TCP": {"443": {"HTTPS": True}}, "Web": {HOST + ":443": {"Handlers": {"/": {"Proxy": PROXY}}}},
            "AllowFunnel": {HOST + ":443": True},
        }
        self.assertEqual(self.serve(data).stdout.strip(), "funnel")

    def test_bad_serve_response_is_not_empty(self):
        self.assertNotEqual(self.shell('serve_state "$1"', HOST, stdin="not JSON").returncode, 0)

    def test_real_qr_and_text_share_one_validated_link(self):
        run = self.shell('pair_link "$1"', HOST, stdin='{"code":"abc_123-XYZ","expires_in":300}')
        self.assertEqual(run.stdout.strip(), f"https://{HOST}/auth/connect/abc_123-XYZ")
        for invalid in ('{"code":"../abc","expires_in":300}', '{"code":"abc","expires_in":1}',
                        '{"code":"abc\\n123","expires_in":300}'):
            self.assertNotEqual(self.shell('pair_link "$1"', HOST, stdin=invalid).returncode, 0)

    def test_native_systemd_service_is_local_and_restartable(self):
        run = self.shell('render_unit')
        self.assertEqual(run.returncode, 0, run.stderr)
        for expected in ("User=unbound-opencode", "Environment=SHELL=/bin/bash",
                         "serve --service --hostname 127.0.0.1 --port 4096",
                         "Restart=on-failure", "WantedBy=multi-user.target"):
            self.assertIn(expected, run.stdout)

    def test_active_binary_can_be_recovered_from_a_completed_release(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.shell(r'''
                program=$1/opencode
                mkdir -p "$1/releases/2.6.7"
                printf 'verified program bytes' > "$1/releases/2.6.7/opencode"
                chmod 755 "$1/releases/2.6.7/opencode"
                cd "$1/releases/2.6.7"
                sha256sum opencode > sha256
                select_release releases/2.6.7
                active_release
            ''', directory)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip(), "releases/2.6.7")

    def test_active_binary_outside_the_managed_store_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.shell(r'''
                program=$1/opencode
                ln -s /bin/bash "$program"
                active_release
            ''', directory)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("not the one this setup saved", run.stderr)

    def update_release(self, directory, health_check):
        return self.shell(r'''
            program=$1/opencode work=$1 control=$1/control version=2.6.8 health=$2
            mkdir -p "$control"
            for v in 2.6.7 2.6.8; do
                mkdir -p "$1/releases/$v"
                (
                    cd "$1/releases/$v"
                    printf '%s\n' "$v" > opencode
                    chmod 755 opencode
                    sha256sum opencode > sha256
                )
            done
            select_release releases/2.6.7
            systemctl() { :; }
            check_local() {
                local target
                target=$(readlink "$program")
                [[ $health == 1 && $target == *releases/2.6.8/opencode ]] && return 1
                return 0
            }
            install_engine
        ''', directory, health_check)

    def test_update_selects_verified_new_release(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.update_release(directory, "0")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.8\n")

    def test_bad_update_restores_previous_release(self):
        with tempfile.TemporaryDirectory() as directory:
            run = self.update_release(directory, "1")
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("previous binary was put back", run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.7\n")

    def test_selecting_a_release_makes_it_readable_by_the_service(self):
        with tempfile.TemporaryDirectory() as directory:
            releases = Path(directory) / "releases"
            release = releases / "2.7.0"
            release.mkdir(parents=True)
            (release / "opencode").write_text("#!/bin/sh\n")
            (release / "opencode").chmod(0o755)
            digest = subprocess.run(["sha256sum", "opencode"], cwd=release, capture_output=True, text=True, check=True).stdout
            (release / "sha256").write_text(digest)
            release.chmod(0o700)
            releases.chmod(0o700)
            run = self.shell(r'''
                program=$1/opencode
                select_release releases/2.7.0
                stat -c '%a' "$1" "$1/releases" "$1/releases/2.7.0"
            ''', directory)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip().splitlines(), ["755", "755", "755"])

    def test_same_release_setup_repairs_a_private_release_folder_without_restarting(self):
        with tempfile.TemporaryDirectory() as directory:
            release = Path(directory) / "releases" / "2.7.0"
            release.mkdir(parents=True)
            release.chmod(0o700)
            (Path(directory) / "releases").chmod(0o700)
            run = self.shell(r'''
                version=2.7.0
                program=$1/opencode
                active_release() { printf 'releases/%s\n' "$version"; }
                systemctl() { printf 'unexpected systemctl\n' >&2; return 1; }
                install_engine
                stat -c '%a' "$1" "$1/releases" "$1/releases/2.7.0"
            ''', directory)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip().splitlines(), ["755", "755", "755"])

    def test_same_engine_update_restarts_once_for_updated_help_but_not_on_repeat(self):
        import hashlib
        import io
        import shutil
        import tarfile

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.prepare_releases(root, ("2.7.0",))
            (root / "opencode").symlink_to("releases/2.7.0/opencode")
            (root / "home").mkdir()
            (root / "control").mkdir()
            (root / "work").mkdir()
            restarts = root / "work/restarts"
            restarts.touch()
            stage = root / "starters"
            shutil.copytree(SCRIPT.parent / "site/unbound/packages", stage)
            setup = r'''
                starter_dir=$1/starters control=$1/control home=$1/home work=$1/work
                program=$1/opencode unit_path=$1/unbound-opencode.service version=2.7.0
                service_user() { HOME="$home" "$@"; }
            '''
            first = self.shell(setup + "seed_settings yes; install_starters", directory)
            self.assertEqual(first.returncode, 0, first.stderr)

            archive = stage / "fixture-help-9.9.9.tgz"
            with tarfile.open(archive, "w:gz") as package:
                data = b'{"name":"fixture-help","version":"9.9.9"}\n'
                entry = tarfile.TarInfo("package/package.json")
                entry.size = len(data)
                package.addfile(entry, io.BytesIO(data))

            update = setup + r'''
                for i in "${!starter_packages[@]}"; do
                    if [[ ${starter_packages[$i]} == "unbound.help "* ]]; then
                        starter_packages[$i]="unbound.help 9.9.9 $2 $3"
                    fi
                done
                systemctl() {
                    case "$1" in
                        restart) printf '%s\n' "$*" >> "$work/restarts" ;;
                        show) echo "$$" ;;
                        daemon-reload|is-active|is-enabled|enable) return 0 ;;
                        *) return 1 ;;
                    esac
                }
                readlink() {
                    if [[ $1 == "/proc/$$/exe" ]]; then
                        command readlink -f "$program"
                    else
                        command readlink "$@"
                    fi
                }
                check_local() { return 0; }
                stage_engine() { fail "Must not fetch a new engine"; }
                install_starters
                start_service
            '''
            for label in ("updated Help", "identical rerun"):
                with self.subTest(label=label):
                    result = self.shell(update, directory, hashlib.sha256(archive.read_bytes()).hexdigest(),
                                        archive.name)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(restarts.read_text().splitlines(), ["restart unbound-opencode.service"])
                    self.assertEqual(os.readlink(root / "opencode"), "releases/2.7.0/opencode")
                    config = json.loads((root / "home/.config/opencode/opencode.json").read_text())
                    self.assertTrue(any(path.endswith("/" + archive.name) for path in config["plugins"]))

    def test_existing_supported_claude_is_not_downloaded_or_signed_in(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            binary = home / ".local/bin/claude"
            binary.parent.mkdir(parents=True)
            binary.write_text("#!/bin/bash\nprintf '2.1.248 (Claude Code)\\n'\n")
            binary.chmod(0o755)
            run = self.shell(r'''
                home=$1 work=$1
                service_user() { "$@"; }
                download() { printf 'download was called\n' >&2; return 1; }
                install_claude
            ''', directory)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("on your iPhone or Mac, open Settings → Connections → Sign in to a model provider → Claude Agent", run.stdout)
        self.assertNotIn("download was called", run.stderr)


    def test_existing_tailscale_is_not_enabled_or_started(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "systemctl.log"
            for active in (False, True):
                with self.subTest(active=active):
                    log.write_text("")
                    run = self.shell(r'''
                        work=$1 log=$2 active=$3
                        command() { [[ $* == "-v tailscale" ]] && return 0; builtin command "$@"; }
                        systemctl() {
                            printf '%s\n' "$*" >> "$log"
                            case "$1" in
                                is-active) return "$active" ;;
                            esac
                            return 0
                        }
                        ensure_tailscale
                    ''', directory, str(log), "0" if active else "1")
                    calls = log.read_text()
                    self.assertNotIn("enable", calls)
                    self.assertNotIn("start", calls)
                    if active:
                        self.assertEqual(run.returncode, 0, run.stderr)
                    else:
                        self.assertNotEqual(run.returncode, 0)
                        self.assertIn("administrator", run.stderr)
                        self.assertIn("sudo systemctl start tailscaled", run.stderr)

    def test_tailscale_installed_by_setup_is_enabled_and_started(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "systemctl.log"
            run = self.shell(r'''
                work=$1 log=$2 distro=ubuntu codename=noble
                command() { return 1; }
                download() { :; }
                install_new() { :; }
                apt-get() { :; }
                systemctl() { printf '%s\n' "$*" >> "$log"; }
                ensure_tailscale
            ''', directory, str(log))
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("enable --now tailscaled.service", log.read_text())

    def install_stub(self, state):
        return r'''
            action=install
            control=$1/control
            work=$1
            mkdir -p "$control"
            host=fixture.example.ts.net
            log=$2 route_state=$3
            ensure_prerequisites() { echo prerequisites >> "$log"; }
            ensure_account() { echo account >> "$log"; }
            install_command() { echo install_command >> "$log"; }
            install_starters() { echo install_starters >> "$log"; }
            ensure_tailscale() { echo tailscale >> "$log"; }
            connect_tailscale() { echo connect >> "$log"; }
            start_service() { echo start_service >> "$log"; }
            try_claude_setup() { echo claude >> "$log"; }
            install_claude() { echo claude >> "$log"; }
            serve_private() { echo serve >> "$log"; }
            show_pair() { echo pair >> "$log"; }
            current_route() { printf '%s\n' "$route_state"; }
            install_or_update
        '''

    def test_default_install_pairs_without_attempting_claude_install(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "calls.log"
            run = self.shell(self.install_stub("empty"), directory, str(log), "empty")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(log.read_text().splitlines()[-3:], ["start_service", "serve", "pair"])
            self.assertNotIn("claude", log.read_text().splitlines())

    def test_funnel_or_existing_route_stops_before_any_service_starts(self):
        states = {
            "funnel": ("Funnel", "sudo tailscale funnel --https=443 off", "left in place"),
            "occupied": ("already serving something else", "sudo tailscale serve --https=443 off", "left in place"),
            "ours": ("A private route already uses this address", "sudo tailscale serve --https=443 off", "left in place"),
        }
        for state, phrases in states.items():
            with self.subTest(state=state), tempfile.TemporaryDirectory() as directory:
                control = Path(directory) / "control"
                log = Path(directory) / "calls.log"
                run = self.shell(self.install_stub(state), directory, str(log), state)
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(control.read_text() if control.is_file() else "", "")
                for phrase in phrases:
                    self.assertIn(phrase, run.stderr)
                calls = log.read_text().splitlines()
                self.assertNotIn("start_service", calls)
                self.assertNotIn("pair", calls)
                self.assertNotIn("serve", calls)
                self.assertNotIn("claude", calls)
                self.assertEqual(list(control.iterdir()), [])

    def test_update_checks_route_before_any_service_restarts(self):
        with tempfile.TemporaryDirectory() as directory:
            control = Path(directory) / "control"
            control.mkdir()
            (control / "serve-host").write_text(HOST + "\n")
            log = Path(directory) / "calls.log"
            run = self.shell(r'''
                action=update-pinned
                control=$1/control
                work=$1
                host=fixture.example.ts.net
                log=$2
                ensure_prerequisites() { echo prerequisites >> "$log"; }
                ensure_account() { echo account >> "$log"; }
                install_command() { echo install_command >> "$log"; }
                install_starters() { echo install_starters >> "$log"; }
                ensure_tailscale() { echo tailscale >> "$log"; }
                connect_tailscale() { echo connect >> "$log"; }
                current_route() { printf 'funnel\n'; }
                start_service() { echo start_service >> "$log"; }
                install_or_update
            ''', directory, str(log))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("Funnel", run.stderr)
            self.assertNotIn("start_service", log.read_text())

    def prepare_releases(self, directory, versions):
        for version in versions:
            release = Path(directory) / "releases" / version
            release.mkdir(parents=True, exist_ok=True)
            (release / "opencode").write_text(version + "\n")
            (release / "opencode").chmod(0o755)
            digest = subprocess.run(["sha256sum", "opencode"], cwd=release, capture_output=True, text=True, check=True).stdout
            (release / "sha256").write_text(digest)

    def test_update_records_previous_before_switching_and_clears_after_check(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8"))
            control = Path(directory) / "control"
            control.mkdir()
            seen = Path(directory) / "seen"
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.8
                seen=$3
                select_release releases/2.6.7
                systemctl() { :; }
                check_local() {
                    cat "$control/previous-release" >> "$seen" 2>/dev/null || echo missing >> "$seen"
                    return 0
                }
                install_engine
            ''', directory, str(control), str(seen))
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(seen.read_text().splitlines(), ["releases/2.6.7"])
            self.assertFalse((control / "previous-release").exists())
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.8\n")

    def test_failed_update_verifies_the_restored_release_answers(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8"))
            control = Path(directory) / "control"
            control.mkdir()
            log = Path(directory) / "checks"
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.8
                log=$3
                select_release releases/2.6.7
                systemctl() { :; }
                check_local() {
                    local target
                    target=$(readlink "$program")
                    printf '%s\n' "$target" >> "$log"
                    [[ $target == *releases/2.6.8/opencode ]] && return 1
                    return 0
                }
                install_engine
            ''', directory, str(control), str(log))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("previous binary was put back", run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.7\n")
            self.assertEqual(log.read_text().splitlines(), [
                "releases/2.6.8/opencode",
                "releases/2.6.7/opencode",
            ])
            self.assertFalse((control / "previous-release").exists())

    def test_failed_restore_keeps_record_and_does_not_claim_previous_is_back(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8"))
            control = Path(directory) / "control"
            control.mkdir()
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.8
                select_release releases/2.6.7
                systemctl() { :; }
                check_local() { return 1; }
                install_engine
            ''', directory, str(control))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("previous binary didn’t answer", run.stderr)
            self.assertNotIn("previous binary was put back", run.stderr)
            self.assertEqual((control / "previous-release").read_text(), "releases/2.6.7\n")

    def test_interrupted_update_uses_saved_previous_release_on_rerun(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8"))
            control = Path(directory) / "control"
            control.mkdir()
            (control / "previous-release").write_text("releases/2.6.7\n")
            log = Path(directory) / "checks"
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.8
                log=$3
                select_release releases/2.6.8
                systemctl() { printf '%s\n' "$*" >> "$log"; }
                check_local() {
                    local target
                    target=$(readlink "$program")
                    printf '%s\n' "$target" >> "$log"
                    [[ $target == *releases/2.6.8/opencode ]] && return 1
                    return 0
                }
                install_engine
            ''', directory, str(control), str(log))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("previous binary was put back", run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.7\n")
            self.assertEqual(log.read_text().splitlines(), [
                "restart unbound-opencode.service",
                "releases/2.6.8/opencode",
                "restart unbound-opencode.service",
                "releases/2.6.7/opencode",
            ])
            self.assertFalse((control / "previous-release").exists())

    def test_newer_update_after_interrupted_one_restores_saved_previous_release(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8", "2.6.9"))
            control = Path(directory) / "control"
            control.mkdir()
            (control / "previous-release").write_text("releases/2.6.7\n")
            log = Path(directory) / "checks"
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.9
                log=$3
                select_release releases/2.6.8
                systemctl() { printf '%s\n' "$*" >> "$log"; }
                check_local() {
                    local target
                    target=$(readlink "$program")
                    printf '%s\n' "$target" >> "$log"
                    [[ $target == *releases/2.6.9/opencode ]] && return 1
                    return 0
                }
                install_engine
            ''', directory, str(control), str(log))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("previous binary was put back", run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.7\n")
            self.assertEqual(log.read_text().splitlines(), [
                "restart unbound-opencode.service",
                "releases/2.6.9/opencode",
                "restart unbound-opencode.service",
                "releases/2.6.7/opencode",
            ])
            self.assertFalse((control / "previous-release").exists())

    def test_healthy_interrupted_update_finishes_the_check_on_rerun(self):
        with tempfile.TemporaryDirectory() as directory:
            self.prepare_releases(directory, ("2.6.7", "2.6.8"))
            control = Path(directory) / "control"
            control.mkdir()
            (control / "previous-release").write_text("releases/2.6.7\n")
            log = Path(directory) / "checks"
            run = self.shell(r'''
                program=$1/opencode work=$1 control=$2 version=2.6.8
                log=$3
                select_release releases/2.6.8
                systemctl() { printf '%s\n' "$*" >> "$log"; }
                check_local() { printf 'checked\n' >> "$log"; }
                install_engine
            ''', directory, str(control), str(log))
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual((Path(directory) / "opencode").read_text(), "2.6.8\n")
            self.assertFalse((control / "previous-release").exists())
            self.assertEqual(log.read_text().splitlines(), [
                "restart unbound-opencode.service",
                "checked",
            ])

    def test_maintenance_command_installed_before_first_start(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "calls"
            command = Path(directory) / "unbound-server"
            run = self.shell(r'''
                action=install
                control=$1/control
                work=$1
                command_path=$2
                host=fixture.example.ts.net
                log=$3
                mkdir -p "$control"
                ensure_prerequisites() { :; }
                ensure_account() { :; }
                install_starters() { :; }
                ensure_tailscale() { :; }
                connect_tailscale() { :; }
                current_route() { printf 'empty\n'; }
                start_service() {
                    [[ -x $command_path ]] && echo command-present >> "$log"
                    return 1
                }
                install_or_update
            ''', directory, str(command), str(log))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn("command-present", log.read_text())
            self.assertTrue(command.is_file())
            self.assertNotIn("start_service", run.stderr)

    def test_failed_first_start_disables_only_a_newly_enabled_unit(self):
        with tempfile.TemporaryDirectory() as directory:
            for was_enabled in ("yes", "no"):
                with self.subTest(was_enabled=was_enabled):
                    work = Path(directory) / was_enabled
                    work.mkdir()
                    log = work / "systemctl.log"
                    run = self.shell(r'''
                        work=$1 log=$2 fixture_enabled=$3
                        unit_path=$work/unbound-opencode.service
                        program=$work/bin/opencode
                        mkdir -p "$work/bin"
                        version=2.7.0
                        ss() { :; }
                        install_engine() { :; }
                        check_local() { return 1; }
                        systemctl() {
                            printf '%s\n' "$*" >> "$log"
                            if [[ $* == "is-active --quiet unbound-opencode.service" ]]; then return 1; fi
                            if [[ $* == "is-enabled --quiet unbound-opencode.service" ]]; then
                                [[ $fixture_enabled == yes ]]
                                return
                            fi
                            return 0
                        }
                        start_service
                    ''', str(work), str(log), was_enabled)
                    self.assertNotEqual(run.returncode, 0)
                    calls = log.read_text()
                    if was_enabled == "no":
                        self.assertIn("disable --now unbound-opencode.service", calls)
                    else:
                        self.assertNotIn("disable --now", calls)

    def test_same_engine_restarts_only_when_starter_addons_change(self):
        for changed in ("yes", "no"):
            with self.subTest(starter_changed=changed), tempfile.TemporaryDirectory() as directory:
                log = Path(directory) / "calls"
                run = self.shell(r'''
                    work=$1 log=$2 starter_changed=$3
                    unit_path=$work/unbound-opencode.service
                    program=$work/opencode
                    version=2.7.0
                    ln -s "$(readlink -f "/proc/$$/exe")" "$program"
                    install_engine() { echo 'engine unchanged' >> "$log"; }
                    check_local() { echo 'checked' >> "$log"; }
                    systemctl() {
                        printf '%s\n' "$*" >> "$log"
                        if [[ $1 == show ]]; then printf '%s\n' "$$"; fi
                        return 0
                    }
                    start_service
                ''', directory, str(log), changed)
                self.assertEqual(run.returncode, 0, run.stderr)
                calls = log.read_text().splitlines()
                self.assertIn("engine unchanged", calls)
                self.assertEqual(calls.count("restart unbound-opencode.service"), 1 if changed == "yes" else 0)
                self.assertEqual(calls.count("checked"), 2 if changed == "yes" else 1)

    def test_remove_clears_interrupted_update_record(self):
        with tempfile.TemporaryDirectory() as directory:
            control = Path(directory) / "control"
            control.mkdir()
            (control / "previous-release").write_text("releases/2.6.7\n")
            run = self.shell(r'''
                work=$1
                control=$1/control
                program=$1/opencode
                command_path=$1/unbound-server
                unit_path=$1/unbound-opencode.service
                systemctl() { :; }
                remove_server
            ''', directory)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertFalse((control / "previous-release").exists())

    def test_staged_starters_match_the_mac_app_resources_and_pins(self):
        import hashlib
        import re
        here = Path(__file__).resolve().parent
        repo = here.parents[2]
        resources = repo / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
        staged = here / "site/unbound/packages"
        script = (here / "setup.sh").read_text()
        catalog = {entry["id"]: entry for entry in json.loads((resources / "stock-plugins.json").read_text())}
        block = re.search(r"starter_packages=\((.*?)\n\)", script, re.S)
        self.assertIsNotNone(block, "starter_packages manifest is missing")
        rows = []
        for line in block.group(1).splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            row = line.strip('"').split()
            self.assertEqual(len(row), 4, f"malformed starter_packages row: {line}")
            rows.append(row)
        ids = [row[0] for row in rows]
        swift = (repo / "apple/OpenCodeKit/Sources/OpenCodeKit/OCNewWorkspace.swift").read_text()
        mac_ids = re.search(r"static let plugins = \[(.*?)\]", swift, re.S).group(1)
        mac_ids = re.findall(r'"([^"]+)"', mac_ids)
        # Server starter packages, versions, pins and checksums must equal the
        # Mac app's starter packages exactly: no missing, extra or stale row.
        self.assertEqual(ids, mac_ids)
        expected_files = {"new-workspace-instructions.md", "new-workspace-permissions.json"}
        for package_id, version, checksum, archive in rows:
            with self.subTest(package=package_id):
                self.assertIn(package_id, catalog, "server starter package is missing from the Mac app catalog")
                entry = catalog[package_id]
                self.assertEqual(entry["version"], version)
                self.assertEqual(entry["pin"], version)
                self.assertEqual(entry["bundleSHA256"], checksum)
                self.assertTrue(entry["target"].endswith("@" + version))
                staged_copy = (staged / archive).read_bytes()
                source = (resources / archive).read_bytes()
                self.assertEqual(staged_copy, source)
                self.assertEqual(hashlib.sha256(source).hexdigest(), checksum)
                expected_files.add(archive)
        for name, checksum_line in (
            ("new-workspace-instructions.md", "starter_instructions_checksum"),
            ("new-workspace-permissions.json", "starter_permissions_checksum"),
        ):
            source = (resources / name).read_bytes()
            self.assertEqual((staged / name).read_bytes(), source)
            digest = hashlib.sha256(source).hexdigest()
            self.assertRegex(script, rf"{checksum_line}={digest}\b")
        self.assertEqual({path.name for path in staged.iterdir()}, expected_files)
        self.assertIn("unbound.help", script)

    def test_fresh_install_seeds_starter_addons_instructions_and_rules(self):
        import stat
        here = Path(__file__).resolve().parent
        resources = here.parents[2] / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home"
            home.mkdir()
            stage = here / "site/unbound/packages"
            run = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                mkdir -p "$control"
                service_user() { HOME="$home" "$@"; }
                seed_settings yes
                install_starters
                printf 'changed=%s\n' "$starter_changed"
            ''', str(stage), str(root / "control"), str(home), str(root / "work"))
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout.strip(), "changed=yes")
            config_dir = home / ".config/opencode"
            config = json.loads((config_dir / "opencode.json").read_text())
            self.assertEqual(config["share"], "disabled")
            self.assertEqual(config["experimental"]["home_memory"], True)
            plugins = config["plugins"]
            self.assertEqual(len(plugins), 7)
            self.assertTrue(all(target.startswith("file:" + str(config_dir / "private-packages") + "/")
                                for target in plugins))
            for target in plugins:
                path = Path(target.removeprefix("file:"))
                self.assertTrue(path.is_file())
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(config["permissions"],
                             json.loads((resources / "new-workspace-permissions.json").read_text()))
            self.assertEqual((config_dir / "AGENTS.md").read_bytes(),
                             (resources / "new-workspace-instructions.md").read_bytes())
            self.assertEqual(stat.S_IMODE((config_dir / "AGENTS.md").stat().st_mode), 0o600)
            state = json.loads((root / "control/starter-state.json").read_text())
            self.assertEqual(sorted(state["packages"]),
                             sorted(["unbound.coordinator", "unbound.artifacts", "unbound.fallback",
                                     "unbound.limits", "unbound.onscreen", "unbound.proactive",
                                     "unbound.help"]))
            self.assertEqual(stat.S_IMODE((root / "control/starter-state.json").stat().st_mode), 0o600)

            again = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                mkdir -p "$control"
                service_user() { HOME="$home" "$@"; }
                install_starters
                printf 'changed=%s\n' "$starter_changed"
            ''', str(stage), str(root / "control"), str(home), str(root / "work"))
            self.assertEqual(again.returncode, 0, again.stderr)
            self.assertEqual(again.stdout.strip(), "changed=no")

    def test_update_refreshes_starters_and_keeps_the_persons_settings(self):
        import hashlib
        here = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home"
            home.mkdir()
            control = root / "control"
            stage = here / "site/unbound/packages"
            first = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                mkdir -p "$control"
                service_user() { HOME="$home" "$@"; }
                seed_settings yes
                install_starters
            ''', str(stage), str(control), str(home), str(root / "work"))
            self.assertEqual(first.returncode, 0, first.stderr)
            config_dir = home / ".config/opencode"
            config_path = config_dir / "opencode.json"
            config = json.loads(config_path.read_text())
            original_plugins = config["plugins"]
            limits_target = next(p for p in original_plugins if "opencode-limits-" in p)
            config["theme"] = "solarized"
            config["model"] = "fixture/first"
            config["providers"] = {"fixture": {"name": "fixture", "settings": {"baseURL": "http://127.0.0.1:1/v1"}}}
            config["plugins"] = [p for p in original_plugins if p != limits_target] + ["/opt/person-plugin.js"]
            config["permissions"][0]["effect"] = "allow"
            config["permissions"].append({"action": "shell", "resource": "chmod *", "effect": "allow"})
            config_path.write_text(json.dumps(config, indent=2) + "\n")
            (config_dir / "AGENTS.md").write_text("my own instructions\n")

            updated = root / "updated-starters"
            updated.mkdir()
            rows = []
            names = [("unbound.coordinator", "coordinator"), ("unbound.artifacts", "artifacts"),
                     ("unbound.fallback", "fallback"), ("unbound.limits", "limits"),
                     ("unbound.onscreen", "onscreen"), ("unbound.proactive", "proactive")]
            for package_id, name in names:
                version = "9.9.9"
                archive = f"unbound-opencode-{name}-{version}.tgz"
                data = f"updated {name} package\n".encode()
                (updated / archive).write_bytes(data)
                rows.append((package_id, version, hashlib.sha256(data).hexdigest(), archive))
            help_data = b"help package\n"
            (updated / "opencode-help-0.1.0.tgz").write_bytes(help_data)
            rows.append(("opencode-help", "0.1.0", hashlib.sha256(help_data).hexdigest(),
                         "opencode-help-0.1.0.tgz"))
            instructions = b"# Updated starter instructions\n"
            (updated / "new-workspace-instructions.md").write_bytes(instructions)
            rules = json.loads((stage / "new-workspace-permissions.json").read_text())
            new_rules = [rule for rule in rules if rule.get("resource") != "imessage-send_*"]
            new_rules.append({"action": "shell", "resource": "chmod *", "effect": "ask"})
            (updated / "new-workspace-permissions.json").write_text(json.dumps(new_rules))
            run = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                starter_packages=(
            ''' + "\n".join(f'        "{" ".join(row)}"' for row in rows) + r'''
                )
                starter_instructions_checksum=$5
                starter_permissions_checksum=$6
                service_user() { HOME="$home" "$@"; }
                install_starters
                printf 'changed=%s\n' "$starter_changed"
            ''', str(updated), str(control), str(home), str(root / "work"),
                hashlib.sha256(instructions).hexdigest(),
                hashlib.sha256((updated / "new-workspace-permissions.json").read_bytes()).hexdigest())
            self.assertEqual(run.returncode, 0, run.stderr + run.stdout)
            self.assertEqual(run.stdout.strip(), "changed=yes")
            after = json.loads(config_path.read_text())
            self.assertEqual(after["theme"], "solarized")
            self.assertEqual(after["model"], "fixture/first")
            self.assertEqual(after["providers"], config["providers"])
            self.assertEqual(after["experimental"], config["experimental"])
            self.assertEqual(after["share"], "disabled")
            self.assertIn("/opt/person-plugin.js", after["plugins"])
            self.assertTrue(all("opencode-limits-" not in entry for entry in after["plugins"]))
            coordinator = next(entry for entry in after["plugins"] if "opencode-coordinator-9.9.9.tgz" in entry)
            self.assertEqual(after["plugins"].index(coordinator), 0)
            help_entry = next(entry for entry in after["plugins"] if "opencode-help-0.1.0.tgz" in entry)
            self.assertTrue(Path(help_entry.removeprefix("file:")).is_file())
            self.assertTrue(Path(coordinator.removeprefix("file:")).is_file())
            self.assertEqual(after["permissions"][0]["effect"], "allow")
            self.assertNotIn({"action": "shell", "resource": "rm* -r*", "effect": "ask"}, after["permissions"])
            self.assertNotIn({"action": "shell", "resource": "imessage-send_*", "effect": "ask"},
                             after["permissions"])
            self.assertIn({"action": "shell", "resource": "chmod *", "effect": "allow"}, after["permissions"])
            self.assertNotIn({"action": "shell", "resource": "chmod *", "effect": "ask"}, after["permissions"])
            self.assertEqual((config_dir / "AGENTS.md").read_text(), "my own instructions\n")

    def test_update_refreshes_untouched_instructions(self):
        import hashlib
        here = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home"
            home.mkdir()
            control = root / "control"
            stage = here / "site/unbound/packages"
            first = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                mkdir -p "$control"
                service_user() { HOME="$home" "$@"; }
                seed_settings yes
                install_starters
            ''', str(stage), str(control), str(home), str(root / "work"))
            self.assertEqual(first.returncode, 0, first.stderr)
            updated = root / "updated-starters"
            updated.mkdir()
            rows = []
            # Keep the same archives and rules; change only the instructions.
            script = (here / "setup.sh").read_text()
            import re
            block = re.search(r"starter_packages=\((.*?)\n\)", script, re.S).group(1)
            for raw in block.splitlines():
                raw = raw.strip()
                if raw and not raw.startswith("#"):
                    row = raw.strip('"').split()
                    (updated / row[3]).write_bytes((stage / row[3]).read_bytes())
                    rows.append(row)
            for name in ("new-workspace-permissions.json",):
                (updated / name).write_bytes((stage / name).read_bytes())
            instructions = b"# New starter instructions\n"
            (updated / "new-workspace-instructions.md").write_bytes(instructions)
            run = self.shell(r'''
                starter_dir=$1 control=$2 home=$3 work=$4
                starter_instructions_checksum=$5
                service_user() { HOME="$home" "$@"; }
                install_starters
                printf 'changed=%s\n' "$starter_changed"
            ''', str(updated), str(control), str(home), str(root / "work"),
                hashlib.sha256(instructions).hexdigest())
            self.assertEqual(run.returncode, 0, run.stderr + run.stdout)
            self.assertEqual(run.stdout.strip(), "changed=yes")
            self.assertEqual((home / ".config/opencode/AGENTS.md").read_bytes(), instructions)

    def test_prepared_page_and_installer_match_the_reviewed_script(self):
        here = Path(__file__).resolve().parent
        self.assertEqual((here / "site/unbound/setup").read_bytes(), (here / "setup.sh").read_bytes())
        page = (here / "site/unbound/start/index.html").read_text()
        guide = (here.parents[2] / "docs/first-server-setup.md").read_text()
        self.assertIn("curl -fsSL https://kinglollipop.com/unbound/setup | bash", page)
        self.assertTrue((here / "site/unbound/start/unbound.css").is_file())
        for stale in ("Preview ·", "Don’t run it yet", "Installer preview", "still needs a live",
                      "Keep the sheet open until it says", "Keep the sheet open while Unbound checks"):
            self.assertTrue(stale not in page, f"page still has {stale!r}")
            self.assertTrue(stale not in guide, f"guide still has {stale!r}")
        self.assertIn("closes the terminal sheet", page)
        self.assertIn("closes the terminal sheet", guide)
        self.assertIn("Unbound Help", page)
        self.assertIn("Unbound Help", guide)
        self.assertTrue("Install Tailscale on each device you will pair and on the server" not in guide)


if __name__ == "__main__":
    unittest.main()
