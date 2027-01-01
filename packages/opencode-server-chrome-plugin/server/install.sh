#!/bin/sh
# Installs the server's Chrome on Ubuntu 24.04. Run as root from an unpacked copy of this package.
# It leaves OpenCode's own settings alone; see README.md for the two entries to add.
set -eu
package=$(dirname "$(dirname "$(readlink -f "$0")")")
version=$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$package/package.json")
release=/opt/unbound/releases/server-chrome-$version
unit_dir=${SERVER_CHROME_UNIT_DIR:-/etc/systemd/system}
state_root=${SERVER_CHROME_STATE_ROOT:-}
service_user=${SERVER_CHROME_USER:-}
service_group=${SERVER_CHROME_GROUP:-}

installed_setting() {
    label=$1
    pattern=$2
    found=
    for service in "$unit_dir"/unbound-server-chrome-*.service; do
        [ -e "$service" ] || continue
        value=$(sed -n "$pattern" "$service" | head -n 1)
        [ -n "$value" ] || continue
        if [ -n "$found" ] && [ "$found" != "$value" ]; then
            echo "Installed server-chrome services use different $label values ($found and $value)." >&2
            return 1
        fi
        found=$value
    done
    [ -z "$found" ] || printf '%s\n' "$found"
}

if [ -z "$state_root" ]; then
    state_root=$(installed_setting state 's/.*SERVER_CHROME_STATE=\([^ ]*\)\/server-chrome\([ ]*\|$\).*/\1/p') || exit 1
    [ -n "$state_root" ] || state_root=/var/lib/unbound/opencode
fi
if [ -z "$service_user" ]; then
    service_user=$(installed_setting User 's/^User=\(.*\)$/\1/p') || exit 1
    [ -n "$service_user" ] || service_user=unbound
fi
if [ -z "$service_group" ]; then
    service_group=$(installed_setting Group 's/^Group=\(.*\)$/\1/p') || exit 1
    [ -n "$service_group" ] || service_group=unbound
fi
state_root=${state_root%/}
case "$state_root" in
    /*) ;;
    *) echo "SERVER_CHROME_STATE_ROOT must be an absolute path." >&2; exit 1 ;;
esac
case "$state_root" in
    *[!A-Za-z0-9._/-]*) echo "SERVER_CHROME_STATE_ROOT contains unsupported characters." >&2; exit 1 ;;
esac
for value in "$service_user" "$service_group"; do
    case "$value" in
        ''|*[!A-Za-z0-9._-]*) echo "SERVER_CHROME_USER and SERVER_CHROME_GROUP must name a user and group." >&2; exit 1 ;;
    esac
done

rendered=$(mktemp -d)
trap 'rm -rf "$rendered"' EXIT
for service in "$package/server/systemd/"*.service; do
    sed -e "s#/var/lib/unbound/opencode#$state_root#g" \
        -e "s#^User=unbound\$#User=$service_user#" \
        -e "s#^Group=unbound\$#Group=$service_group#" \
        "$service" > "$rendered/$(basename "$service")"
done

same_unit() {
    cmp -s "$1" "$2" && return 0
    first=$(mktemp)
    second=$(mktemp)
    sed '/^Description=/d' "$1" > "$first"
    sed '/^Description=/d' "$2" > "$second"
    if cmp -s "$first" "$second"; then result=0; else result=1; fi
    rm -f "$first" "$second"
    return "$result"
}

if [ "${1:-}" = "--render-units" ]; then
    [ $# -eq 2 ] || { echo "Usage: $0 --render-units DIR" >&2; exit 2; }
    mkdir -p "$2"
    cp "$rendered"/unbound-server-chrome-*.service "$2"/
    exit 0
fi
check_units() {
    for service in "$rendered"/*.service; do
        installed=$unit_dir/$(basename "$service")
        [ ! -e "$installed" ] || same_unit "$service" "$installed" || {
            echo "$installed was changed. Move the change to 'systemctl edit $(basename "$service")', put back $package/server/systemd/$(basename "$service"), and run this again." >&2
            return 1
        }
    done
}

check_mac_bridge() {
    mac_unit=unbound-server-chrome-mac.service
    active=$(systemctl show --property=ActiveState --value "$mac_unit") || return 1
    case "$active" in
        inactive|failed) return 0 ;;
        active|activating|reloading) ;;
        *) echo "Wait for $mac_unit to finish changing state before upgrading." >&2; return 1 ;;
    esac
    reload_needed=$(systemctl show --property=NeedDaemonReload --value "$mac_unit") || return 1
    if [ "$reload_needed" != no ]; then
        echo "Run systemctl daemon-reload to load changes to $mac_unit before upgrading." >&2
        return 1
    fi
    # Read systemd's loaded configuration, including drop-ins, without shell-evaluating it.
    # Other sources could change the host at service start, so do not guess their effective value.
    for property in EnvironmentFiles PassEnvironment UnsetEnvironment; do
        value=$(systemctl show --property="$property" --value "$mac_unit") || return 1
        if [ -n "$value" ]; then
            echo "$mac_unit uses $property. Set the Mac's SERVER_MAC_SSH_HOST explicitly with Environment= in a drop-in before upgrading." >&2
            return 1
        fi
    done
    settings=$(systemctl show --property=Environment --value "$mac_unit") || return 1
    target=$(printf '%s\n' "$settings" | python3 -c '
import shlex, sys
environment = dict(item.split("=", 1) for item in shlex.split(sys.stdin.read()))
host, home = environment.get("SERVER_MAC_SSH_HOST", ""), environment.get("HOME", "")
if any(character in host + home for character in "\r\n\t"):
    sys.exit("The Mac service host and home must each fit on one line.")
print(host, home, sep="\t")
') || return 1
    mac_host=$(printf '%s\n' "$target" | cut -f1)
    mac_home=$(printf '%s\n' "$target" | cut -f2)
    if [ -z "$mac_host" ]; then
        echo "Set SERVER_MAC_SSH_HOST in a drop-in for $mac_unit and run systemctl daemon-reload before upgrading." >&2
        return 1
    fi
    mac_user=$(systemctl show --property=User --value "$mac_unit") || return 1
    mac_group=$(systemctl show --property=Group --value "$mac_unit") || return 1
    if [ -z "$mac_user" ] || [ -z "$mac_group" ] ||
        ! timeout 20 runuser -u "$mac_user" -g "$mac_group" -- env -i PATH=/usr/bin:/bin \
            "HOME=$mac_home" "SERVER_MAC_SSH_HOST=$mac_host" sh -s check-mac-host \
            < "$package/server/server-chrome.sh"; then
        echo "Could not verify the Mac SSH host for $mac_unit; the installed release has not changed." >&2
        return 1
    fi
}

if [ "${1:-}" = "--check-units" ]; then
    [ $# -eq 1 ] || { echo "Usage: $0 --check-units" >&2; exit 2; }
    check_units
    exit
fi

[ "$(id -u)" -eq 0 ] || { echo "Run this as root." >&2; exit 1; }
command -v google-chrome >/dev/null || { echo "Google Chrome isn't installed." >&2; exit 1; }
node -e WebSocket 2>/dev/null || { echo "Node.js 22 or newer is needed." >&2; exit 1; }
[ ! -e "$release" ] || { echo "$release already exists." >&2; exit 1; }
# An update leaves the screen, Chrome and its tabs running.
update=; [ ! -e /opt/unbound/server-chrome ] || update=1
# The services get replaced. A change made in one of them would be lost, and the Mac's could then reach another Mac.
check_units
[ -z "$update" ] || check_mac_bridge
[ -n "$update" ] || for port in 6081 8931 9229; do
    [ -z "$(ss -Hltn "sport = :$port")" ] || { echo "Port $port is in use." >&2; exit 1; }
done

DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
    tigervnc-standalone-server tigervnc-scraping-server matchbox-window-manager websockify x11-xserver-utils xauth curl
# It gets its real name once it is whole, so a failed download can simply be tried again.
new=$release.new
rm -rf "$new"
mkdir -p "$new"
cp -a "$package/index.mjs" "$package/package.json" "$package/README.md" "$package/server" "$new/"
(cd "$new/server" && npm ci --ignore-scripts --no-audit --no-fund)
(cd "$new/server/view" && ln -sfn ../node_modules/@novnc/novnc novnc)
chown -R root:root "$new"
chmod -R u=rwX,go=rX "$new"
if [ -z "$update" ] || [ ! -d "$state_root/server-chrome" ]; then
    install -d -o "$service_user" -g "$service_group" -m 0700 "$state_root/server-chrome"
fi
mv "$new" "$release"
ln -sfn "$release" /opt/unbound/server-chrome
install -m 0644 "$rendered"/*.service "$unit_dir/"
systemctl daemon-reload
[ -z "$update" ] || systemctl restart unbound-server-chrome-view
[ -z "$update" ] || systemctl try-restart unbound-server-chrome-touch unbound-server-chrome-mac
systemctl enable --now unbound-server-chrome-screen unbound-server-chrome-chrome \
    unbound-server-chrome-view unbound-server-chrome-touch unbound-server-chrome-tool unbound-server-chrome-desktop
