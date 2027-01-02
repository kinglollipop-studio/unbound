# Sourced only by the installed first-server setup. Runtime paths are fixed;
# the request file has no contents that this helper ever reads.
state_dir=/var/lib/unbound-server-update
request_dir=/run/unbound-server-update-request

status_update() {
    python3 -IB - "$state_dir" "$account" "${program%/*}/server-release-key.pem" "$@" <<'PY'
import grp
import json
import os
from pathlib import Path
import sys
import tempfile

directory, group, key, phase, message, *extra = sys.argv[1:]
installed = Path(directory) / "installed.json"
value = json.loads(installed.read_text()) if installed.exists() else {}
value.update(phase=phase, message=message, canUpdate=Path(key).is_file())
if extra and extra[0]:
    value["active"] = json.loads(extra[0])
if len(extra) > 1 and extra[1]:
    value["interrupted"] = json.loads(extra[1])
with tempfile.NamedTemporaryFile(mode="w", dir=directory, prefix=".status-", delete=False) as out:
    temporary = Path(out.name)
    try:
        os.fchown(out.fileno(), 0, grp.getgrnam(group).gr_gid)
        os.fchmod(out.fileno(), 0o640)
        json.dump(value, out, separators=(",", ":"))
        out.flush()
        os.fsync(out.fileno())
        temporary.replace(Path(directory) / "status.json")
        fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        temporary.unlink(missing_ok=True)
PY
}

record_installed() {
    local temp
    temp=$(mktemp "$state_dir/.installed.XXXXXX") || return 1
    if ! python3 -IB - "$control/starter-state.json" "$1" "$2" "$3" >"$temp" <<'PY'
import json
from pathlib import Path
import sys

path, sequence, engine, generation = sys.argv[1:]
starter = json.loads(Path(path).read_text())
packages = starter["packages"]
print(json.dumps({"sequence": int(sequence), "opencode": engine, "keyGeneration": int(generation),
                  "addons": {k: v["version"] for k, v in packages.items()}}, separators=(",", ":")))
PY
    then
        rm -f -- "$temp"
        return 1
    fi
    chmod 600 "$temp" &&
        sync -f "$temp" &&
        mv -fT -- "$temp" "$state_dir/installed.json" &&
        sync -f "$state_dir"
}

update_field() {
    local field=$1 fallback=$2
    if [[ ! -e $state_dir/installed.json ]]; then printf '%s\n' "$fallback"; return; fi
    python3 -IB -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1],sys.argv[2]))' \
        "$field" "$fallback" <"$state_dir/installed.json"
}

update_activity() {
    local password
    password=$(service_user "$program" service get password 2>"$work/native.log") || return 1
    printf '%s\n' "$password" | timeout --kill-after=1s 55s \
        python3 -IB "${program%/*}/update_activity.py" "$@"
}

activity_is_idle() {
    [[ $1 == '{"sessions":0,"jobs":0,"queued":0,"terminals":0,"calls":0}' ]]
}

update_marker_present() {
    [[ -f $request_dir/update && ! -L $request_dir/update ]]
}

update_canceled() {
    [[ -f $request_dir/cancel && ! -L $request_dir/cancel ]]
}

clear_update_request() {
    # No file contents are read. Cancel prevents a new claim until both
    # markers are gone. Once cleared, this rotation does not clear again.
    [[ ${request_finished:-no} == yes ]] && return 0
    rm -f -- "$request_dir/update" "$request_dir/cancel" || return 1
    request_finished=yes
}

finish_phase() {
    clear_update_request || return 1
    status_update "$@"
}

queue_cli_update() {
    python3 -IB - "$request_dir/update" <<'PY'
import os
import sys
try:
    os.close(os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))
except FileExistsError:
    pass
PY
}

wait_and_stop() {
    local attempt quiet=0 activity limit=$((SECONDS+1800))
    for ((attempt=0; attempt<$1 && SECONDS<limit; attempt++)); do
        update_marker_present || return 3
        if update_canceled; then return 3; fi
        activity=$(update_activity snapshot) || activity=
        if activity_is_idle "$activity"; then
            ((quiet+=1))
            if ((quiet == 2)); then
                status_update restarting "Restarting OpenCode…" || return 1
                activity=$(update_activity snapshot) || activity=
                if activity_is_idle "$activity"; then
                    cutover_start=$(date +%s%3N)
                    update_marker_present || return 3
                    if update_canceled; then return 3; fi
                    systemctl stop "$unit" >"$work/systemd.log" 2>&1 || return 2
                    return $?
                fi
                quiet=0
            fi
        else
            quiet=0
        fi
        status_update waiting "Waiting for OpenCode to finish its work…" "$activity" || return 1
        sleep 3
    done
    return 1
}

check_running_release() {
    local expected=$1 pid
    check_local || return 1
    pid=$(systemctl show --property=MainPID --value "$unit") || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$(readlink -f "$program")" ]] &&
        authorized "$loopback/api/info" | python3 -IB -c '
import json,sys
info=json.load(sys.stdin)
sys.exit(info.get("version") != sys.argv[1])
' "$expected"
}

check_update_rpc() {
    local attempt
    for ((attempt=0; attempt<5; attempt++)); do
        if authorized -H 'Content-Type: application/json' -d '{"input":{}}' \
             "$loopback/api/rpc/unbound.server-update/getStatus" |
             python3 -IB -c '
import json,sys
result=json.load(sys.stdin)
sys.exit(result.get("output", {}).get("managed") is not True)
' 2>/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

prepare_rollback() {
    local checkpoint=$control/update-backup tmp
    [[ ! -e $checkpoint && ! -L $checkpoint ]] || return 1
    tmp=$(mktemp -d "$control/.update-backup.XXXXXX") || return 1
    if ! (printf '%s\n' "$1" >"$tmp/previous" &&
        printf '%s\n' "$2" >"$tmp/sequence" &&
        if [[ -f $control/starter-state.json ]]; then
            cp -- "$control/starter-state.json" "$tmp/starter.json"
        fi &&
        sync -f "$tmp" && mv -T -- "$tmp" "$checkpoint" && sync -f "$control"); then
        rm -rf -- "$tmp"
        return 1
    fi
}

record_settings() {
    local checkpoint=$control/update-backup
    service_user /usr/bin/python3 -IB "${program%/*}/update_settings.py" snapshot >"$checkpoint/settings.tmp" &&
        sync -f "$checkpoint/settings.tmp" &&
        mv -T -- "$checkpoint/settings.tmp" "$checkpoint/settings" &&
        sync -f "$checkpoint"
}

restore_signed_files() {
    local checkpoint=$control/update-backup
    [[ -f $checkpoint/settings ]] || return 0
    service_user /usr/bin/python3 -IB "${program%/*}/update_settings.py" restore <"$checkpoint/settings" || return 1
    if [[ -f $checkpoint/starter.json ]]; then
        cp -- "$checkpoint/starter.json" "$control/.restore-starter" &&
            mv -fT -- "$control/.restore-starter" "$control/starter-state.json" || return 1
    else
        rm -f -- "$control/starter-state.json" || return 1
    fi
    select_release "$1"
    sync -f "$control" && sync -f "${program%/*}"
}

recover_before_start() {
    local checkpoint=$control/update-backup pending installed
    [[ -d $checkpoint && ! -L $checkpoint ]] || return 0
    pending=$(<"$checkpoint/sequence")
    installed=$(update_field sequence 0) || return 1
    if [[ $installed == "$pending" ]]; then
        status_update installed 'The tested update is installed.' || return 1
    else
        restore_signed_files "$(<"$checkpoint/previous")" || return 1
        # The app only reads this through the restored native service.
        status_update rolled_back 'The update was interrupted. OpenCode is back on the previous version.' || return 1
    fi
    rm -rf -- "$checkpoint"
}

recover_signed_update() {
    local checkpoint=$control/update-backup previous pending installed
    [[ -d $checkpoint && ! -L $checkpoint ]] || return 0
    previous=$(<"$checkpoint/previous")
    pending=$(<"$checkpoint/sequence")
    installed=$(update_field sequence 0) || return 1
    if [[ $installed == "$pending" ]]; then
        finish_phase installed 'The tested update is installed.' && rm -rf -- "$checkpoint"
        return $?
    fi
    # If settings weren't snapshotted, no files have been changed. A waiting
    # install must not stop the old server to recover an empty checkpoint.
    if [[ -f $checkpoint/settings ]]; then
        systemctl stop "$unit" >"$work/systemd.log" 2>&1 || return 1
        restore_signed_files "$previous" || return 1
        systemctl reset-failed "$unit" >"$work/systemd.log" 2>&1 || return 1
    fi
    systemctl start "$unit" >"$work/systemd.log" 2>&1 &&
        check_running_release "${previous#releases/}" || return 1
    finish_phase rolled_back "The update didn’t start. OpenCode is back on the previous version." &&
        rm -rf -- "$checkpoint"
}

apply_signed_update() {
    local current installed generation sequence reason result cutover_start interrupted existing_hash update_hash
    [[ ! -d $control/update-backup ]] || recover_signed_update || return 1
    update_marker_present || return 0
    current=$(active_release) || return 1
    [[ -n $current ]] || return 1
    installed=$(update_field sequence 0) || return 1
    generation=$(update_field keyGeneration 1) || return 1
    status_update checking "Checking the tested Unbound release…"
    install -d -m 700 "$work/signed"
    result=0
    reason=$(python3 -IB "${program%/*}/server_release.py" "$work/signed" \
        "${program%/*}/server-release-key.pem" "$(uname -m)" "$installed" "${current#releases/}" \
        "$generation" "$state_dir/installed.json" 2>&1) || result=$?
    case $result in
        2) finish_phase idle "The installed release is current."; return ;;
        0) ;;
        *) finish_phase failed "${reason:-The verified update could not be prepared.}"; return 1 ;;
    esac
    mapfile -t pins <"$work/signed/pins"
    sequence=${pins[0]} version=${pins[1]} asset=${pins[2]} checksum=${pins[3]}
    starter_instructions_checksum=${pins[4]} starter_permissions_checksum=${pins[5]}
    generation=${pins[6]}
    starter_packages=("${pins[@]:7}")
    starter_dir=$work/signed
    status_update staging "Preparing the verified update…"
    if [[ ! -e ${program%/*}/releases/$version ]]; then
        verified_engine_archive=$starter_dir/$asset
        stage_engine
    else
        # A published version must always refer to the same engine bytes.
        # Never silently select a locally cached binary not in this release.
        existing_hash=$(sha256sum "${program%/*}/releases/$version/opencode") || return 1
        update_hash=$(tar -xOzf "$starter_dir/$asset" opencode | sha256sum) || return 1
        if [[ ${existing_hash%% *} != "${update_hash%% *}" ]]; then
            finish_phase failed 'The signed release has different files for the same OpenCode version.'
            return 1
        fi
    fi
    verified_release "releases/$version" || return 1
    prepare_rollback "$current" "$sequence" || return 1
    result=0
    wait_and_stop 600 || result=$?
    if ((result)); then
        if ((result == 3)); then
            rm -rf -- "$control/update-backup"
            finish_phase idle 'The server update was canceled. No update was installed.'
            return
        fi
        if ((result == 1)); then
            rm -rf -- "$control/update-backup"
            finish_phase failed 'OpenCode did not become idle, or its work could not be checked. No update was installed.'
        fi
        return 1
    fi
    record_settings || return 1
    install_starters
    select_release "releases/$version"
    systemctl start "$unit" >"$work/systemd.log" 2>&1 &&
        check_running_release "$version" && check_update_rpc || return 1
    sync -f "$home" && sync -f "${program%/*}" || return 1
    record_installed "$sequence" "$version" "$generation" || return 1
    if interrupted=$(update_activity interrupted "$cutover_start"); then
        finish_phase installed 'The tested update is installed.' '' "$interrupted" || return 1
    else
        finish_phase installed 'The update is installed. Unbound couldn’t check whether a chat was interrupted during the restart.' ||
            return 1
    fi
    rm -rf -- "$control/update-backup"
}

finish_signed_update() {
    local result=$1
    trap - ERR EXIT TERM
    if ((result)); then
        if [[ -d $control/update-backup ]]; then
            recover_signed_update ||
                finish_phase failed 'OpenCode did not come back. Check sudo systemctl status unbound-opencode.'
        elif ! python3 -IB -c 'import json,sys; sys.exit(json.load(sys.stdin).get("phase") != "failed")' \
                 <"$state_dir/status.json"; then
            finish_phase failed 'The verified update could not be prepared. Check free disk space and try again.'
        fi
    fi
    clear_update_request || :
    rm -rf -- "$work"
    exit "$result"
}
