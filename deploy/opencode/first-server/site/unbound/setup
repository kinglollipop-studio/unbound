#!/usr/bin/env bash
# Installs one stock OpenCode server on an otherwise empty Linux computer.
# Bash reads this entire function before it can do any work.
unbound_setup() {
local source_path=$1 source_dir= starter_dir=
shift
if [[ -n $source_path && -f $source_path ]]; then
    source_dir=$(cd -P -- "$(dirname -- "$source_path")" && pwd 2>/dev/null) || source_dir=
fi
set -Eeuo pipefail

version=2.7.0
packages_url=https://kinglollipop.com/unbound/packages
claude_minimum=2.1.248
account=unbound-opencode
unit=$account.service
home=/var/lib/$account
control=/etc/$account
program=/usr/local/lib/$account/opencode
command_path=/usr/local/sbin/unbound-server
unit_path=/etc/systemd/system/$unit
loopback=http://127.0.0.1:4096
guide_retry='paste the setup command again'
starter_changed=no
engine_restarted=no

# Starter add-ons bundled with the Mac app, in Mac order. Keep these rows and the
# files in site/unbound/packages equal to the Apple resources.
starter_packages=(
    "unbound.coordinator 0.1.3 0c6070631d8039e4d8194763412c7b62f49478a268e46e648e916fc4f51aeb24 unbound-opencode-coordinator-0.1.3.tgz"
    "unbound.artifacts 0.3.11 f5b88b0f07b4f17f82c651a35c51185934ccf45aaf9960541c31097d670f97ce unbound-opencode-artifacts-0.3.11.tgz"
    "unbound.fallback 0.2.16 6c2f88f5125831ad36d33ebcf9ceb1a0def1769307748cc0cee1fed8ffa54eb2 unbound-opencode-fallback-0.2.16.tgz"
    "unbound.limits 0.2.4 3bd06b1d3b3aa8d6fb3248a68e682ced5c8e016e25751c103b3338b58454ff33 unbound-opencode-limits-0.2.4.tgz"
    "unbound.onscreen 0.2.30 009629f66626e2b9724b697033c593da44036407849ddc31f13479513563d89c unbound-opencode-onscreen-0.2.30.tgz"
    "unbound.proactive 0.7.10 23bdc51520c0c212c22016eb8b514258ecb48d252bd24cad98d23063c996692e unbound-opencode-proactive-0.7.10.tgz"
    "unbound.help 0.1.16 74a420f4e7d0c3a909b156795104875621f4e3595c86e34e7efd298696e8432a unbound-opencode-help-0.1.16.tgz"
)
starter_instructions_checksum=5cd6c8eff2f90906ceedbc9aa366039b4d6efaf46a48bdabce1e27b967d949af
starter_permissions_checksum=d608d6a1905d48757550c4491469159d39542a3c2f28c6f96afed457aed9f781

say() { printf '%s\n' "$*"; }
fail() { printf '%s\n' "$*" >&2; exit 1; }
exists() { [[ -e $1 || -L $1 ]]; }
download() { curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 300 "$1" -o "$2"; }

create_work_dir() {
    # Both the archive and extracted engine are needed here; /run is a small
    # memory-backed filesystem on some supported Ubuntu and Debian machines.
    mktemp -d /var/tmp/unbound-opencode.XXXXXX
}

write_installer() {
    printf '#!/usr/bin/env bash\n'
    declare -f unbound_setup
    printf '%s\n' '{ unbound_setup "${BASH_SOURCE[0]-}" "$@"; }'
}

platform() {
    local id release
    id=$(sed -nE 's/^ID="?([a-z]+)"?$/\1/p' "$1" 2>/dev/null || :)
    release=$(sed -nE 's/^VERSION_ID="?([0-9.]+)"?$/\1/p' "$1" 2>/dev/null || :)
    case "$id:$release" in
        ubuntu:24.04) distro=ubuntu; codename=noble ;;
        debian:13) distro=debian; codename=trixie ;;
        *) fail 'Use Ubuntu 24.04 LTS or Debian 13, then paste the setup command again.' ;;
    esac
    case "$2" in
        x86_64)
            asset=opencode-linux-x64.tar.gz
            checksum=da3079ad0a80fa2c4c751ac5a14e1d6f7877f2529cbc417a039fe563e7171c60 ;;
        aarch64)
            asset=opencode-linux-arm64.tar.gz
            checksum=15ed34ebf68256a86b808ccbd99d32e9ab654186487c06d8199acb662edb498a ;;
        *) fail 'Use an x86-64 or arm64 Linux computer, then paste the setup command again.' ;;
    esac
}

render_unit() {
    cat <<UNIT
[Unit]
Description=Unbound's private OpenCode server
After=network.target

[Service]
Type=exec
User=$account
Group=$account
WorkingDirectory=$home
Environment=HOME=$home
Environment=SHELL=/bin/bash
Environment=PATH=$home/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=OPENCODE_DISABLE_AUTOUPDATE=1
Environment=OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1
UMask=0077
NoNewPrivileges=yes
ExecStartPre=/bin/bash -ec 'test "\$\$($program service get remote)" = false'
ExecStart=$program serve --service --hostname 127.0.0.1 --port 4096
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
}

# Evaluate the node-level Serve configuration without changing it. A foreground
# handler can also occupy this port; any Funnel enablement makes us stop.
serve_state() {
    python3 -c '
import json,sys
host=sys.argv[1]+":443"
cfg=json.load(sys.stdin)
if cfg is None:
    cfg={}
if not isinstance(cfg,dict):
    sys.exit(1)
def configs(item):
    yield item
    for entry in (item.get("Foreground") or {}).values():
        yield from configs(entry)
scopes=list(configs(cfg))
if any(any((c.get("AllowFunnel") or {}).values()) for c in scopes):
    print("funnel")
    sys.exit()
def port_in_use(c):
    return "443" in (c.get("TCP") or {}) or any(
        k.endswith(":443") for k in (c.get("Web") or {}))
web={key: value for key,value in (cfg.get("Web") or {}).items() if key.endswith(":443")}
expected={host: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:4096"}}}}
if any(port_in_use(c) for c in scopes[1:]):
    print("occupied")
elif not port_in_use(cfg):
    print("empty")
elif web == expected and (cfg.get("TCP") or {}).get("443") == {"HTTPS": True}:
    print("ours")
else:
    print("occupied")
' "$1"
}

pair_link() {
    python3 -c '
import json,re,sys
host=sys.argv[1]
data=json.load(sys.stdin)
code=data.get("code","")
if (not re.fullmatch(r"(?:[a-z0-9][a-z0-9-]*\.)+ts\.net",host)
    or not isinstance(code,str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}",code)
    or data.get("expires_in")!=300):
    sys.exit(1)
print(f"https://{host}/auth/connect/{code}")
' "$1"
}

service_user() {
    runuser -u "$account" -- env -i HOME="$home" PATH="$home/.local/bin:/usr/local/bin:/usr/bin:/bin" \
        LANG=C.UTF-8 "$@"
}

install_new() {
    local source=$1 target=$2 mode=$3
    if exists "$target"; then
        [[ -f $target && ! -L $target ]] && cmp -s "$source" "$target" ||
            fail "An existing file uses $target; leave it in place and use an empty server."
    else
        install -m "$mode" -- "$source" "$target"
    fi
}

ensure_prerequisites() {
    local pkg missing=()
    for pkg in ca-certificates curl git iproute2 openssl python3 qrencode; do
        dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null | grep -qx installed || missing+=("$pkg")
    done
    if ((${#missing[@]})); then
        apt-get -qq update >"$work/apt.log" 2>&1 &&
            DEBIAN_FRONTEND=noninteractive apt-get -qq install -y "${missing[@]}" >>"$work/apt.log" 2>&1 ||
            fail "Linux couldn’t install the setup tools; check this computer’s internet connection and $guide_retry."
    fi
}

ensure_tailscale() {
    local installed=no
    if ! command -v tailscale >/dev/null; then
        local url=https://pkgs.tailscale.com/stable/$distro/$codename
        download "$url.noarmor.gpg" "$work/tailscale.gpg" &&
            download "$url.tailscale-keyring.list" "$work/tailscale.list" ||
            fail "Tailscale couldn’t be downloaded; check the internet connection and $guide_retry."
        install_new "$work/tailscale.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg 644
        install_new "$work/tailscale.list" /etc/apt/sources.list.d/tailscale.list 644
        apt-get -qq update >"$work/apt.log" 2>&1 &&
            DEBIAN_FRONTEND=noninteractive apt-get -qq install -y tailscale >>"$work/apt.log" 2>&1 ||
            fail "Linux couldn’t install Tailscale; check the internet connection and $guide_retry."
        installed=yes
    fi
    if [[ $installed == yes ]]; then
        systemctl enable --now tailscaled.service >"$work/systemd.log" 2>&1 ||
            fail "Tailscale couldn’t start; run sudo systemctl status tailscaled and fix the reported problem."
    elif ! systemctl is-active --quiet tailscaled.service >"$work/systemd.log" 2>&1; then
        fail 'Tailscale is installed on this computer but stopped; ask its administrator to start it (sudo systemctl start tailscaled), then run setup again.'
    fi
}

# Claim only our own empty locations, or an earlier invocation of this kit.
ensure_account() {
    local fresh=no
    if ! exists "$control/managed"; then
        if exists "$control" || exists "$home" || exists "$unit_path" || exists "$command_path" ||
            exists "${program%/*}" || getent passwd "$account" >/dev/null || getent group "$account" >/dev/null; then
            fail 'An existing setup uses the Unbound server name or files; leave it in place and use an empty server.'
        fi
        install -d -m 700 "$control"
        printf '%s\n' "$account" > "$control/managed"
    fi
    require_managed
    if ! getent passwd "$account" >/dev/null; then
        # The marker can predate account creation if setup was interrupted.
        useradd --system --create-home --user-group --home-dir "$home" --shell /usr/sbin/nologin "$account" ||
            fail "Linux couldn’t create the OpenCode account; check the user settings and $guide_retry."
        fresh=yes
    fi
    local name uid gid account_home login
    IFS=: read -r name _ uid gid _ account_home login < <(getent passwd "$account")
    [[ $name == "$account" && $uid != 0 && $account_home == "$home" && $login == /usr/sbin/nologin &&
        $(id -G "$account") == "$gid" && -d $home && ! -L $home && $(stat -c %u "$home") == "$uid" ]] ||
        fail 'The OpenCode account was changed; restore its original non-admin account and then run setup again.'
    seed_settings "$fresh"
}

seed_settings() {
    # As on Mac, replacing a missing config for an existing account must not turn memory on.
    local memory=
    if [[ $1 == yes ]]; then memory='"home_memory":true,'; fi
    service_user /bin/bash -ec '
        umask 077
        d=$HOME/.config/opencode
        mkdir -p "$d"
        if [[ ! -e $d/opencode.json && ! -L $d/opencode.json &&
              ! -e $d/opencode.jsonc && ! -L $d/opencode.jsonc ]]; then
            set -o noclobber
            printf "{\"share\":\"disabled\",\"experimental\":{\"artifacts\":true,%s\"sqlite_fts\":true}}\n" "$1" > "$d/opencode.json"
        fi
    ' unbound-seed "$memory" ||
        fail "OpenCode couldn’t create its settings; check the space on this computer and $guide_retry."
}

starter_package_file() {
    local id=$1 package_version=$2 package_sha=$3 name=$4
    if [[ -n ${starter_dir:-} ]]; then
        install -m 644 -- "$starter_dir/$name" "$work_starter/$name" ||
            fail "The staged starter add-ons are incomplete; check the repository files and $guide_retry."
    else
        download "$packages_url/$name" "$work_starter/$name" ||
            fail "The starter add-ons couldn’t be downloaded; check the internet connection and $guide_retry."
        chmod 644 "$work_starter/$name"
    fi
    printf '%s  %s\n' "$package_sha" "$work_starter/$name" | sha256sum -c --status ||
        fail "The starter add-ons didn’t match their checksum; discard that download and $guide_retry."
}

install_starters() {
    work_starter=$work/starter
    install -d -m 755 "$work_starter"
    : > "$work_starter/packages.tsv"
    local spec id package_version package_sha archive
    for spec in "${starter_packages[@]}"; do
        read -r id package_version package_sha archive <<<"$spec"
        starter_package_file "$id" "$package_version" "$package_sha" "$archive"
        printf '%s\t%s\t%s\t%s\n' "$id" "$package_version" "$package_sha" "$archive" >> "$work_starter/packages.tsv"
    done
    starter_package_file instructions - "$starter_instructions_checksum" new-workspace-instructions.md
    starter_package_file permissions - "$starter_permissions_checksum" new-workspace-permissions.json
    chmod 644 "$work_starter/packages.tsv"
    if exists "$control/starter-state.json"; then
        [[ -f $control/starter-state.json && ! -L $control/starter-state.json ]] ||
            fail 'The starter add-on record was changed; leave it in place and ask the Unbound support contact.'
        install -m 644 -- "$control/starter-state.json" "$work_starter/previous.json"
    else
        printf 'null\n' > "$work_starter/previous.json"
        chmod 644 "$work_starter/previous.json"
    fi
    local result state
    result=$(service_user python3 - "$work_starter" <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile


def fail(message):
    raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def write_private(path, data):
    fd, temporary = tempfile.mkstemp(prefix="." + path.name + ".", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def ensure_directory(path):
    if path.is_symlink():
        fail("OpenCode's settings folder contains an unexpected link: " + str(path))
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not path.is_dir():
        fail("OpenCode's settings folder is not a folder: " + str(path))


def rule_key(rule):
    if isinstance(rule, dict):
        action, resource = rule.get("action"), rule.get("resource")
        if isinstance(action, str) and isinstance(resource, str):
            return (action, resource)
    return None


def merge_permissions(config, new_rules, previous_rules):
    current = config.get("permissions")
    if previous_rules is None:
        if current is None:
            return list(new_rules)
        if not isinstance(current, list):
            fail("OpenCode's permissions setting is not a list.")
        result = list(current)
        present = {rule_key(rule) for rule in result if rule_key(rule) is not None}
        for rule in new_rules:
            key = rule_key(rule)
            if key is not None and key in present:
                continue
            if rule in result:
                continue
            result.append(rule)
            if key is not None:
                present.add(key)
        return result

    old_rules = previous_rules if isinstance(previous_rules, list) else []
    old_keys = {rule_key(rule) for rule in old_rules if rule_key(rule) is not None}
    new_by_key = {}
    for rule in new_rules:
        key = rule_key(rule)
        if key is not None:
            new_by_key.setdefault(key, []).append(rule)
    if current is None:
        return None
    if not isinstance(current, list):
        fail("OpenCode's permissions setting is not a list.")
    result = []
    for entry in current:
        if entry in old_rules:
            key = rule_key(entry)
            replacements = new_by_key.get(key)
            if replacements:
                result.append(replacements.pop(0))
            continue
        result.append(entry)
    present = {rule_key(rule) for rule in result if rule_key(rule) is not None}
    for rule in new_rules:
        key = rule_key(rule)
        if key is not None and key in present:
            continue
        if key is not None and key in old_keys:
            continue
        if rule in result:
            continue
        result.append(rule)
        if key is not None:
            present.add(key)
    return result


def main(starter_dir):
    starter_dir = Path(starter_dir)
    home = Path(os.environ["HOME"])
    config_dir = home / ".config/opencode"
    if config_dir.is_symlink() or not config_dir.is_dir():
        fail("OpenCode's settings folder is missing or was changed.")
    json_path = config_dir / "opencode.json"
    jsonc_path = config_dir / "opencode.jsonc"
    if json_path.exists() or not jsonc_path.exists():
        config_path = json_path
    else:
        config_path = jsonc_path
    if config_path.is_symlink():
        fail("OpenCode's settings file is a link; leave it in place and ask the Unbound support contact.")
    if config_path.exists():
        try:
            config = json.loads(config_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            fail("OpenCode's settings file is not plain JSON, so the starter add-ons were not changed: " + str(error))
    else:
        config = {}
    if not isinstance(config, dict):
        fail("OpenCode's settings file does not contain a JSON object.")
    original = copy.deepcopy(config)
    changed = False

    previous_file = starter_dir / "previous.json"
    previous = json.loads(previous_file.read_text(encoding="utf-8"))
    if previous is not None and not isinstance(previous, dict):
        fail("The starter add-on record is malformed.")
    previous_packages = previous.get("packages", {}) if previous else {}
    if not isinstance(previous_packages, dict):
        fail("The starter add-on record is malformed.")

    packages = []
    for line in (starter_dir / "packages.tsv").read_text(encoding="utf-8").splitlines():
        parts = line.split("\t")
        if len(parts) != 4:
            fail("The starter add-on list is malformed.")
        packages.append(tuple(parts))
    new_targets = {}
    state_packages = {}
    for package_id, version, checksum, archive in packages:
        source = starter_dir / archive
        data = source.read_bytes()
        if digest(data) != checksum:
            fail("A starter add-on changed before it could be installed.")
        target_path = config_dir / "private-packages" / (version + "-" + checksum) / archive
        ensure_directory(target_path.parent)
        if target_path.is_symlink():
            fail("A starter add-on path is a link: " + str(target_path))
        if not target_path.is_file() or digest(target_path.read_bytes()) != checksum:
            write_private(target_path, data)
            changed = True
        target = "file:" + str(target_path)
        new_targets[package_id] = target
        state_packages[package_id] = {"version": version, "sha": checksum, "target": target}

    plugins = config.get("plugins")
    if plugins is None:
        plugins = []
    elif not isinstance(plugins, list):
        fail("OpenCode's plugins setting is not a list.")
    expected_targets = set(new_targets.values())
    if previous is None:
        for package_id, _, _, _ in packages:
            target = new_targets[package_id]
            if target not in plugins:
                plugins.append(target)
    else:
        old_targets = {}
        for package_id, info in previous_packages.items():
            if isinstance(info, dict) and isinstance(info.get("target"), str):
                old_targets[info["target"]] = package_id
        updated = []
        for entry in plugins:
            if isinstance(entry, str) and entry in old_targets:
                package_id = old_targets[entry]
                if package_id in new_targets:
                    updated.append(new_targets[package_id])
                continue
            updated.append(entry)
        plugins = updated
        for package_id, _, _, _ in packages:
            if package_id in previous_packages:
                continue
            target = new_targets[package_id]
            if target not in plugins:
                plugins.append(target)
    deduped = []
    seen_targets = set()
    for entry in plugins:
        if isinstance(entry, str) and entry in expected_targets:
            if entry in seen_targets:
                continue
            seen_targets.add(entry)
        deduped.append(entry)
    plugins = deduped
    if plugins != original.get("plugins"):
        if plugins or "plugins" in config:
            config["plugins"] = plugins

    new_instructions = (starter_dir / "new-workspace-instructions.md").read_bytes()
    new_instructions_sha = digest(new_instructions)
    agents = config_dir / "AGENTS.md"
    if agents.is_symlink():
        fail("OpenCode's AGENTS.md is a link; leave it in place and ask the Unbound support contact.")
    existing_instructions = agents.read_bytes() if agents.is_file() else None
    if existing_instructions is None and not agents.exists() and previous is None:
        write_private(agents, new_instructions)
        changed = True
        instructions_sha = new_instructions_sha
    elif existing_instructions == new_instructions and (previous is None or previous.get("instructions_sha256")):
        instructions_sha = new_instructions_sha
    elif (existing_instructions is not None and previous is not None and
          previous.get("instructions_sha256") and digest(existing_instructions) == previous.get("instructions_sha256")):
        write_private(agents, new_instructions)
        changed = True
        instructions_sha = new_instructions_sha
    else:
        instructions_sha = None

    new_rules = json.loads((starter_dir / "new-workspace-permissions.json").read_text(encoding="utf-8"))
    if not isinstance(new_rules, list):
        fail("The starter ask-first rules are malformed.")
    previous_rules = previous.get("permissions") if previous is not None else None
    if previous_rules is not None and not isinstance(previous_rules, list):
        fail("The starter add-on record is malformed.")
    merged_rules = merge_permissions(config, new_rules, previous_rules)
    if merged_rules != original.get("permissions"):
        if merged_rules is not None:
            config["permissions"] = merged_rules

    if config != original:
        write_private(config_path, (json.dumps(config, indent=2, ensure_ascii=False) + "\n").encode("utf-8"))
        changed = True

    state = {
        "packages": state_packages,
        "instructions_sha256": instructions_sha,
        "permissions": new_rules,
    }
    print(("changed:" if changed else "unchanged:") +
          json.dumps(state, sort_keys=True, separators=(",", ":")))
    return 0


try:
    sys.exit(main(sys.argv[1]))
except Exception as error:
    sys.stderr.write(str(error) + "\n")
    sys.exit(1)
PY
    ) || fail "OpenCode’s starter add-ons couldn’t be configured; check free disk space and $guide_retry."
    case "$result" in
        changed:*) starter_changed=yes; state=${result#changed:} ;;
        unchanged:*) state=${result#unchanged:} ;;
        *) fail 'OpenCode’s starter add-ons gave an unexpected result; paste the setup command again.' ;;
    esac
    local temp
    temp=$(mktemp "$control/.starter-state.XXXXXX")
    printf '%s\n' "$state" > "$temp"
    chmod 600 "$temp"
    mv -fT -- "$temp" "$control/starter-state.json"
}

require_managed() {
    [[ -d $control && ! -L $control && $(stat -c '%u:%a' "$control") == 0:700 &&
       -f $control/managed && ! -L $control/managed && $(<"$control/managed") == "$account" ]] ||
        fail 'This computer has no setup managed by this command; paste the setup command from the guide first.'
}

anonymous_status() {
    curl -qsS --noproxy '*' --connect-timeout 3 --max-time 7 -o /dev/null -w '%{http_code}' "$1/api/info" 2>/dev/null
}

authorized() {
    # The native credential stays out of command arguments, terminal output,
    # the shell's environment, and the service manager.
    local password
    password=$(service_user "$program" service get password 2>"$work/native.log") || return 1
    [[ $password =~ ^[A-Za-z0-9_-]{32,128}$ ]] || return 1
    printf 'user = "opencode:%s"\n' "$password" |
        curl -qfsS --config - --noproxy '*' --connect-timeout 3 --max-time 7 "$@" 2>"$work/curl.log"
}

check_local() {
    local n code
    for ((n=0; n<15; n++)); do
        code=$(anonymous_status "$loopback") || code=
        if [[ $code == 401 ]] && authorized "$loopback/api/info" >/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

verified_release() {
    local dir=${program%/*}/$1 digest file
    [[ $1 =~ ^releases/[0-9]+\.[0-9]+\.[0-9]+$ && -d $dir && ! -L $dir &&
       -f $dir/sha256 && ! -L $dir/sha256 && -x $dir/opencode && ! -L $dir/opencode ]] || return 1
    read -r digest file < "$dir/sha256"
    [[ $digest =~ ^[0-9a-f]{64}$ && $file == opencode ]] &&
        printf '%s  %s\n' "$digest" "$dir/opencode" | sha256sum -c --status
}

active_release() {
    local target
    exists "$program" || return 0
    if [[ -L $program ]] && target=$(readlink "$program") &&
       [[ $target == */opencode ]] && verified_release "${target%/opencode}"; then
        printf '%s\n' "${target%/opencode}"
    else
        fail 'The installed OpenCode file is not the one this setup saved; keep your files and ask the Unbound support contact.'
    fi
}

release_permissions() {
    # The service account runs the stored binary, so every folder in the path
    # must stay readable and searchable even if an earlier folder was private.
    chmod 755 "${program%/*}" "${program%/*}/releases" "${program%/*}/$1"
}

select_release() {
    local link
    verified_release "$1" || fail 'The staged OpenCode release failed verification; paste the setup command again.'
    release_permissions "$1"
    link=$(mktemp "${program%/*}/.program.XXXXXX")
    ln -sfn "$1/opencode" "$link"
    mv -fT -- "$link" "$program"
}

stage_engine() {
    local staged
    local release=https://github.com/anomalyco/opencode/releases/download/v$version
    if [[ -n ${verified_engine_archive:-} ]]; then
        cp -- "$verified_engine_archive" "$work/engine.tar.gz"
    else
        download "$release/$asset" "$work/engine.tar.gz" ||
        fail "OpenCode couldn’t be downloaded; check the internet connection and $guide_retry."
    fi
    printf '%s  %s\n' "$checksum" "$work/engine.tar.gz" | sha256sum -c --status ||
        fail "The OpenCode download didn’t match its checksum; discard that download and $guide_retry."
    tar -xOzf "$work/engine.tar.gz" opencode >"$work/opencode" 2>"$work/tar.log" ||
        fail "The verified OpenCode archive couldn’t be opened; check available disk space and $guide_retry."
    chmod 755 "$work/opencode"
    # Do not execute a downloaded binary with root privileges.
    local reported
    reported=$(service_user "$work/opencode" --version 2>"$work/native.log") || reported=
    [[ ${reported#opencode v} == "$version" ]] ||
        fail "This OpenCode build couldn’t run on this computer; check the CPU architecture and $guide_retry."
    staged=$(mktemp -d "${program%/*}/releases/.stage.XXXXXX")
    install -m 755 "$work/opencode" "$staged/opencode"
    (cd "$staged"; sha256sum opencode > sha256)
    chmod 755 "$staged"
    mv -T -- "$staged" "${program%/*}/releases/$version"
}

record_previous_release() {
    local temp
    temp=$(mktemp "$control/.previous-release.XXXXXX")
    printf '%s\n' "$1" > "$temp"
    mv -fT -- "$temp" "$control/previous-release"
}

clear_previous_release() {
    rm -f -- "$control/previous-release"
}

restore_release() {
    select_release "$1"
    if systemctl restart "$unit" >"$work/systemd.log" 2>&1 && check_local; then
        clear_previous_release
        fail 'The OpenCode update didn’t start, so the previous binary was put back; check sudo systemctl status unbound-opencode.'
    fi
    fail 'The OpenCode update didn’t start, and the previous binary didn’t answer; check sudo systemctl status unbound-opencode.'
}

install_engine() {
    local previous selected=releases/$version saved=
    previous=$(active_release) || exit 1
    if [[ $previous == "$selected" ]]; then
        release_permissions "$selected"
        if exists "$control/previous-release"; then
            saved=$(<"$control/previous-release")
            [[ $saved != "$selected" ]] && verified_release "$saved" ||
                fail 'An interrupted OpenCode update left an invalid previous version; ask the Unbound support contact.'
            if systemctl restart "$unit" >"$work/systemd.log" 2>&1 && check_local; then
                engine_restarted=yes
                clear_previous_release
            else
                restore_release "$saved"
            fi
        fi
        return 0
    fi
    if [[ -n $previous && $(printf '%s\n' "${previous#releases/}" "$version" | sort -V | tail -1) != "$version" ]]; then
        fail 'This installer is older than your OpenCode; use the setup command from the current guide.'
    fi
    install -d -m 755 "${program%/*}/releases"
    if ! exists "${program%/*}/$selected"; then stage_engine; fi
    if [[ -n $previous ]]; then
        if exists "$control/previous-release"; then
            saved=$(<"$control/previous-release")
            [[ $saved != "$selected" ]] && verified_release "$saved" ||
                fail 'An interrupted OpenCode update left an invalid previous version; ask the Unbound support contact.'
        else
            saved=$previous
            record_previous_release "$previous"
        fi
    fi
    select_release "$selected"
    if [[ -n $saved ]]; then
        if systemctl restart "$unit" >"$work/systemd.log" 2>&1 && check_local; then
            engine_restarted=yes
            clear_previous_release
        else
            restore_release "$saved"
        fi
    fi
}

start_service() {
    render_unit >"$work/unit"
    install_new "$work/unit" "$unit_path" 644
    systemctl daemon-reload >"$work/systemd.log" 2>&1 ||
        fail "Linux couldn’t read the OpenCode service; check that this computer uses systemd and $guide_retry."
    if ! systemctl is-active --quiet "$unit" && ss -H -ltn 'sport = :4096' | grep -q .; then
        fail 'Another program is using port 4096; leave it running and use an empty server.'
    fi
    install_engine
    # Recover an update interrupted after the pointer changed but before restart.
    local pid running was_enabled=no
    if systemctl is-active --quiet "$unit"; then
        pid=$(systemctl show --property=MainPID --value "$unit")
        running=$(readlink "/proc/$pid/exe") || running=
        if [[ -n $running && $running != "$(readlink -f "$program")" ]]; then
            systemctl restart "$unit" >"$work/systemd.log" 2>&1 ||
                fail 'OpenCode couldn’t start the installed release; check sudo systemctl status unbound-opencode.'
            engine_restarted=yes
        fi
        if [[ $starter_changed == yes && ${engine_restarted:-no} != yes ]]; then
            systemctl restart "$unit" >"$work/systemd.log" 2>&1 && check_local ||
                fail 'OpenCode couldn’t start with the updated starter add-ons; check sudo systemctl status unbound-opencode and run setup again.'
        fi
    fi
    systemctl is-enabled --quiet "$unit" 2>/dev/null && was_enabled=yes
    if ! { systemctl enable --now "$unit" >"$work/systemd.log" 2>&1 && check_local; }; then
        if [[ $was_enabled == no ]]; then
            systemctl disable --now "$unit" >"$work/systemd.log" 2>&1 || :
        fi
        fail 'OpenCode couldn’t start privately; check sudo systemctl status unbound-opencode and run setup again.'
    fi
}

tail_info() {
    local status
    status=$(tailscale status --json 2>"$work/tailscale.log") || return 1
    read -r connection host cert < <(python3 -c '
import json,sys
info=json.load(sys.stdin)
host=(info.get("Self") or {}).get("DNSName","").rstrip(".")
print(info["BackendState"],host or "-", "yes" if host in (info.get("CertDomains") or []) else "no")
' <<<"$status" 2>"$work/tailscale.log")
}

current_route() {
    tailscale serve status --json 2>"$work/tailscale.log" | serve_state "$host" 2>>"$work/tailscale.log"
}

connect_tailscale() {
    tail_info || fail 'Tailscale isn’t answering; start Tailscale on this computer and run setup again.'
    if [[ $connection == NeedsLogin ]]; then
        say 'Open this link to sign in to Tailscale, then return here.'
        # Tailscale displays the actual one-time login URL.
        tailscale up --timeout=3m 2>&1 | awk '/https:\/\/login[.]tailscale[.]com\/a\// { print; fflush() }' || :
        tail_info || fail 'Tailscale didn’t finish signing in; open the link and run setup again.'
    fi
    [[ $connection == Running && $host =~ ^([a-z0-9][a-z0-9-]*\.)+ts\.net$ ]] ||
        fail 'Finish signing in to Tailscale and approving this computer, then run setup again.'
    if [[ $cert != yes ]]; then
        say 'In the Tailscale admin console, open DNS → HTTPS Certificates, turn on HTTPS certificates, then press Enter here.'
        say 'https://login.tailscale.com/admin/dns'
        { read -r _ </dev/tty; } 2>/dev/null ||
            fail 'Turn on HTTPS certificates in the Tailscale admin console, then run setup again from a terminal.'
        local n
        for ((n=0; n<10; n++)); do
            tail_info && [[ $cert == yes ]] && break
            sleep 2
        done
        [[ $cert == yes ]] || fail 'HTTPS certificates are still off; ask a Tailscale network admin to turn them on, then run setup again.'
    fi
}

preflight_route() {
    local state
    state=$(current_route) || fail 'Tailscale couldn’t show its private routes; check Tailscale and run setup again.'
    case "$state" in
        funnel) fail 'Tailscale Funnel is on; turn it off on this computer with sudo tailscale funnel --https=443 off, then run setup again. Its route was left in place.' ;;
        occupied) fail 'Tailscale HTTPS is already serving something else on port 443; its route was left in place. Use an empty server, or turn it off yourself with sudo tailscale serve --https=443 off, then run setup again.' ;;
    esac
    if exists "$control/serve-host"; then
        [[ $(<"$control/serve-host") == "$host" ]] ||
            fail 'This computer is on a different Tailscale address than before; reconnect it to its original network and run setup again.'
        [[ $state == ours || $state == empty ]] ||
            fail 'A private route already uses this address; it was left in place. Use an empty server, or turn it off yourself with sudo tailscale serve --https=443 off, then run setup again.'
    else
        [[ $state == empty ]] ||
            fail 'A private route already uses this address; it was left in place. Use an empty server, or turn it off yourself with sudo tailscale serve --https=443 off, then run setup again.'
    fi
}

serve_private() {
    local state
    preflight_route
    state=$(current_route) || fail 'Tailscale couldn’t show its private routes; check Tailscale and run setup again.'
    if ! exists "$control/serve-host"; then
        [[ $state == empty ]] ||
            fail 'A private route already uses this address; it was left in place. Use an empty server, or turn it off yourself with sudo tailscale serve --https=443 off, then run setup again.'
        printf '%s\n' "$host" > "$control/serve-host"
    fi
    if [[ $state == empty ]]; then
        tailscale serve --bg --https=443 "$loopback" >"$work/tailscale.log" 2>&1 ||
            fail 'Tailscale couldn’t create the private address; check DNS → HTTPS Certificates in the Tailscale admin console, then run setup again.'
    fi
    [[ $(current_route) == ours ]] ||
        fail 'Tailscale didn’t create a private route; check its Serve settings before trying again.'
}

show_pair() {
    local n status link
    [[ -s $control/serve-host ]] || fail 'The private address isn’t set up yet; paste the setup command from the guide.'
    tail_info && [[ $connection == Running && $host == "$(<"$control/serve-host")" && $(current_route) == ours ]] ||
        fail 'The private address isn’t ready; connect Tailscale and paste the setup command from the guide again.'
    for ((n=0; n<10; n++)); do
        status=$(anonymous_status "https://$host") || status=
        [[ $status != 401 ]] || break
        sleep 2
    done
    [[ $status == 401 ]] && authorized "https://$host/api/info" >/dev/null ||
        fail 'The private HTTPS address couldn’t reach OpenCode securely; check Tailscale and run sudo unbound-server pair again.'
    link=$(authorized -X POST "$loopback/api/pair" | pair_link "$host" 2>"$work/pair.log") ||
        fail 'OpenCode couldn’t make a pairing link; check the server and run sudo unbound-server pair again.'
    say 'New iPhone or iPad: open Unbound, send the first message, then choose Scan the code.'
    say 'New Mac: open Unbound, send the first message, choose Another computer, paste the link below into Pairing link, then click Continue.'
    say 'Unbound already set up there? Open Settings → Server, choose the server listed there and find Pair with a server.'
    printf '%s' "$link" | qrencode -t ANSIUTF8 -m 4 2>"$work/qr.log" || say 'Copy the pairing link below into Unbound.'
    say "$link"
    say 'Check that the address matches, then choose Connect this device (or Pair with OpenCode).'
    say 'This link works once and expires in 5 minutes; run sudo unbound-server pair for a new one.'
    if [[ ${1:-pair} == install ]]; then
        say 'Starter add-ons are installed: coordinator, Artifacts, Proactive, Fallback, Limits, Quiet Alerts, and Unbound Help. Updates refresh them, and your own settings are kept.'
        say 'Claude Code is optional. To use Claude Agent, run sudo unbound-server claude.'
        say 'Shared home memory is on by default for new servers: OpenCode can send recent chat text from your projects to the AI model it uses for daily cleanup; turn it off in Settings → Server → Advanced → Experiments → Shared home memory.'
    fi
}

claude_ready() {
    local binary=$home/.local/bin/claude reported
    [[ -x $binary ]] || return 1
    reported=$(service_user "$binary" --version 2>"$work/claude.log") || return 1
    reported=${reported%% *}
    [[ $reported =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
       $(printf '%s\n' "$claude_minimum" "$reported" | sort -V | head -1) == "$claude_minimum" ]]
}

install_claude() {
    if ! claude_ready; then
        download https://claude.ai/install.sh "$work/claude.sh" ||
            fail 'Claude Code couldn’t be downloaded; check the internet connection and run sudo unbound-server claude again.'
        service_user /bin/bash -c 'cd "$HOME" && exec timeout --kill-after=5s 240s /bin/bash -s -- stable' \
            <"$work/claude.sh" >"$work/claude.log" 2>&1 ||
            fail 'Claude Code couldn’t be installed; check the Claude Code Linux setup guide and try again.'
        claude_ready || fail "Claude Code needs to be at least $claude_minimum; update it for the OpenCode account and try again."
    fi
    say 'Claude Code is ready; on your iPhone or Mac, open Settings → Connections → Sign in to a model provider → Claude Agent to sign in.'
}

reset_sign_ins() {
    systemctl stop "$unit" >"$work/systemd.log" 2>&1 ||
        fail 'OpenCode couldn’t stop; check sudo systemctl status unbound-opencode before resetting sign-ins.'
    local changed=0
    service_user "$program" service unset password >"$work/native.log" 2>&1 || changed=1
    systemctl start "$unit" >"$work/systemd.log" 2>&1 && check_local ||
        fail 'OpenCode couldn’t restart; check sudo systemctl status unbound-opencode before pairing again.'
    ((changed == 0)) || fail 'OpenCode couldn’t reset its sign-ins; check the server settings before trying again.'
    say 'All OpenCode devices have been signed out; run sudo unbound-server pair for each device you still have.'
}

remove_server() {
    render_unit >"$work/unit"
    if [[ -f /etc/systemd/system/unbound-server-update.path ]]; then
        systemctl disable --now unbound-server-update.path >"$work/systemd.log" 2>&1
        rm -f -- /etc/systemd/system/unbound-server-update.{path,service} \
            /etc/systemd/system/unbound-server-update-recover.service \
            /etc/systemd/system/unbound-server-update-boot.service \
            /etc/systemd/system/unbound-opencode.service.d/50-unbound-update.conf \
            /etc/tmpfiles.d/unbound-server-update.conf
        service_user /bin/bash -ec '
            link=$HOME/.config/opencode/plugins/unbound-server-update
            if [[ -L $link && $(readlink "$link") == "$1" ]]; then rm -- "$link"; fi
        ' unbound-remove-update "${program%/*}/update-plugin"
    fi
    if exists "$unit_path"; then
        cmp -s "$work/unit" "$unit_path" ||
            fail 'The service file was changed outside setup; leave it in place and ask the Unbound support contact.'
        systemctl disable --now "$unit" >"$work/systemd.log" 2>&1 ||
            fail 'Linux couldn’t stop OpenCode; check sudo systemctl status unbound-opencode and retry removal.'
    fi
    if exists "$control/serve-host"; then
        host=$(<"$control/serve-host")
        local state
        state=$(current_route) ||
            fail 'OpenCode is stopped; start Tailscale and run sudo unbound-server remove again to clear the private address.'
        if [[ $state == ours ]]; then
            tailscale serve --https=443 off >"$work/tailscale.log" 2>&1 && [[ $(current_route) == empty ]] ||
                fail 'OpenCode is stopped; check Tailscale Serve and retry removal to clear its private address.'
        elif [[ $state != empty ]]; then
            say 'Tailscale is serving a changed route, so it was left alone.'
        fi
        rm -f -- "$control/serve-host"
    fi
    rm -f -- "$unit_path" "$program" "$command_path" "$control/previous-release"
    rm -rf -- "${program%/*}/releases"
    systemctl daemon-reload >"$work/systemd.log" 2>&1 ||
        fail 'OpenCode was removed; run sudo systemctl daemon-reload to refresh Linux’s service list.'
    say "OpenCode and the unbound-server command were removed; your chats, settings, and files are still in $home."
}

require_update_support() {
    local directory=${program%/*}
    [[ ! -L $directory && $(stat -c '%u:%a' "$directory") == 0:755 &&
       -f $directory/server-update.sh && ! -L $directory/server-update.sh &&
       $(stat -c '%u:%a' "$directory/server-update.sh") == 0:644 ]] ||
        fail 'Run the git update from the Linux setup guide once to enable signed updates.'
    source "$directory/server-update.sh"
}

install_update_support() {
    local directory=${program%/*} name key generation
    # The optional website-only script remains self-contained. The git
    # bootstrap installs these additional files from the administrator's clone.
    [[ -n ${source_dir:-} && -f $source_dir/server-update.sh ]] || return 0
    for name in server-update.sh server_release.py update_activity.py update_settings.py update_database.py; do
        install -m 644 -- "$source_dir/$name" "$directory/.$name"
        mv -fT -- "$directory/.$name" "$directory/$name"
    done
    install -d -m 755 "$directory/update-plugin"
    install -m 644 -- "$source_dir/update-plugin.mjs" "$directory/update-plugin/.index"
    printf '%s\n' '{"name":"@unbound/server-update","type":"module","exports":{"./server":"./index.mjs"}}' \
        >"$directory/update-plugin/.package"
    chmod 644 "$directory/update-plugin/.package"
    mv -fT -- "$directory/update-plugin/.index" "$directory/update-plugin/index.mjs"
    mv -fT -- "$directory/update-plugin/.package" "$directory/update-plugin/package.json"
    require_update_support
    generation=$(update_field keyGeneration 1)
    key=$source_dir/../../../apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem
    if [[ -f $key && ! -L $key ]]; then
        # A different trust root only enters by this deliberate local Git
        # install. A signed feed cannot replace the trust root by itself.
        cmp -s -- "$key" "$directory/server-release-key.pem" || generation=1
        install -m 644 -- "$key" "$directory/.server-release-key.pem"
        mv -fT -- "$directory/.server-release-key.pem" "$directory/server-release-key.pem"
    fi
    install -d -m 750 -o root -g "$account" "$state_dir"
    for name in unbound-server-update.path unbound-server-update.service unbound-server-update-recover.service unbound-server-update-boot.service; do
        install -m 644 -- "$source_dir/$name" "/etc/systemd/system/.$name"
        mv -fT -- "/etc/systemd/system/.$name" "/etc/systemd/system/$name"
    done
    install -d -m 755 /etc/systemd/system/unbound-opencode.service.d
    install -m 644 -- "$source_dir/unbound-update-boot.conf" \
        /etc/systemd/system/unbound-opencode.service.d/50-unbound-update.conf
    install -m 644 -- "$source_dir/unbound-server-update.conf" /etc/tmpfiles.d/unbound-server-update.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/unbound-server-update.conf
    service_user /bin/bash -ec '
        plugins=$HOME/.config/opencode/plugins
        test ! -L "$plugins"
        install -d -m 700 "$plugins"
        name=$plugins/unbound-server-update
        if test -L "$name"; then test "$(readlink "$name")" = "$1"
        else ln -s -- "$1" "$name"; fi
    ' unbound-update-link "$directory/update-plugin"
    systemctl daemon-reload
    systemctl start unbound-server-update-boot.service
    systemctl enable --now unbound-server-update.path
    record_installed "$(update_field sequence 0)" "$(active_release | sed 's|^releases/||')" "$generation"
    status_update idle 'Unbound checks GitHub for tested server updates.'
}

install_command() {
    write_installer >"$work/installer.sh"
    install -m 755 -- "$work/installer.sh" "$command_path.new"
    mv -fT -- "$command_path.new" "$command_path"
}

install_or_update() {
    ensure_prerequisites
    ensure_account
    install_command
    install_starters
    ensure_tailscale
    connect_tailscale
    preflight_route
    start_service
    install_update_support
    if [[ $action == update-pinned ]]; then
        say "OpenCode $version is ready; the starter add-ons are up to date, and your chats, settings, and files were kept."
    else
        serve_private
        show_pair install
    fi
}

main() {
    local action=${1:-install}
    [[ $# -le 1 ]] || fail 'Use install, pair, claude, update, remove, or reset-sign-ins with this command.'
    case "$action" in
        install|pair|claude|update|update-pinned|remove|reset-sign-ins|apply-signed-update|recover-signed-update|recover-before-start) ;;
        *) fail 'Use install, pair, claude, update, remove, or reset-sign-ins with this command.' ;;
    esac
    if [[ $action == recover-before-start && ! -f $control/update-backup/settings ]]; then
        # A later distro upgrade must not make this dependency stop OpenCode.
        # This also avoids locking during the one-time migration.
        return 0
    fi
    case "$action" in
        recover-before-start|recover-signed-update) ;;
        *) platform /etc/os-release "$(uname -m)" ;;
    esac
    if ((EUID != 0)); then
        command -v sudo >/dev/null || fail 'Sign in as an administrator with sudo or as root, then paste the setup command again.'
        if [[ -n $source_path && -f $source_path ]]; then
            exec sudo /bin/bash "$source_path" "$@"
        fi
        exec sudo /bin/bash -c "$(write_installer)" unbound-server "$@"
    fi
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
    umask 077
    trap 'fail "Setup couldn’t write to this computer; check free disk space and administrator access, then try again."' ERR
    [[ -d /run/systemd/system ]] ||
        fail 'Start a normal Ubuntu or Debian server with systemd, then paste the setup command again.'
    work=$(create_work_dir)
    chmod 711 "$work"
    trap 'rm -rf -- "$work"' EXIT
    if [[ -n $source_dir && -d $source_dir/site/unbound/packages && ! -L $source_dir/site/unbound/packages ]]; then
        starter_dir=$source_dir/site/unbound/packages
    fi
    if [[ $action == update ]]; then
        require_managed
        require_update_support
        local result=0
        rearm_update_watcher >"$work/systemd.log" 2>&1 ||
            fail 'The Unbound update watcher could not start; check sudo systemctl status unbound-server-update.path.'
        queue_cli_update
        update_marker_present || fail 'The Unbound update request could not be queued.'
        systemctl start unbound-server-update.service >"$work/systemd.log" 2>&1 || result=$?
        python3 -IB -c 'import json,sys; print(json.load(sys.stdin)["message"])' <"$state_dir/status.json" ||
            fail 'The update could not start; check sudo systemctl status unbound-server-update.'
        return "$result"
    fi
    exec 9>/run/unbound-opencode.lock
    if [[ $action == apply-signed-update || $action == recover-signed-update || $action == recover-before-start ]]; then
        flock -w 180 9 || fail 'Setup is running in another terminal; let it finish, then try this command again.'
    else
        flock -n 9 || fail 'Setup is running in another terminal; let it finish, then try this command again.'
    fi
    if [[ $action != install ]]; then require_managed; fi
    case "$action" in
        recover-before-start)
            require_update_support
            recover_before_start
            ;;
        apply-signed-update)
            require_update_support
            trap 'finish_signed_update "$?"' EXIT
            trap 'exit 1' TERM
            apply_signed_update
            ;;
        recover-signed-update)
            require_update_support
            if ! recover_signed_update; then
                status_update failed 'The update failed and OpenCode did not come back. Check sudo systemctl status unbound-opencode.'
                exit 1
            fi
            ;;
        pair) show_pair ;;
        claude) install_claude ;;
        reset-sign-ins) reset_sign_ins ;;
        remove) remove_server ;;
        install|update-pinned)
            if [[ $action == install ]]; then
                say 'Setting up OpenCode on this computer…'
            else
                say 'Updating OpenCode and the starter add-ons…'
            fi
            install_or_update ;;
    esac
}

if [[ -z $source_path || $source_path == "$0" ]]; then main "$@"; fi
}

# Keep the complete final command in a block, so it cannot run if cut short.
{ unbound_setup "${BASH_SOURCE[0]-}" "$@"; }
