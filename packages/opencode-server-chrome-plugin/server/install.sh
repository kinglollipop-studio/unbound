#!/bin/sh
# Installs the server's Chrome on Ubuntu 24.04. Run as root from an unpacked copy of this package.
# It leaves OpenCode's own settings alone; see README.md for the two entries to add.
set -eu
package=$(dirname "$(dirname "$(readlink -f "$0")")")
version=$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$package/package.json")
release=/opt/unbound/releases/server-chrome-$version
unit_dir=${SERVER_CHROME_UNIT_DIR:-/etc/systemd/system}
state_root=${SERVER_CHROME_STATE_ROOT:-}
service_user=${SERVER_CHROME_USER:-unbound}
service_group=${SERVER_CHROME_GROUP:-unbound}

installed_root() {
    found=
    for service in "$unit_dir"/unbound-server-chrome-*.service; do
        [ -e "$service" ] || continue
        root=$(sed -n 's/.*SERVER_CHROME_STATE=\([^ ]*\)\/server-chrome\([ ]*\|$\).*/\1/p' "$service" | head -n 1)
        [ -n "$root" ] || continue
        if [ -n "$found" ] && [ "$found" != "$root" ]; then
            echo "Installed server-chrome services use different state folders ($found and $root)." >&2
            return 1
        fi
        found=$root
    done
    [ -z "$found" ] || printf '%s\n' "$found"
}

if [ -z "$state_root" ]; then
    state_root=$(installed_root) || exit 1
    [ -n "$state_root" ] || state_root=/var/lib/unbound/opencode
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
if [ "${1:-}" = "--check-units" ]; then
    [ $# -eq 1 ] || { echo "Usage: $0 --check-units" >&2; exit 2; }
    for service in "$rendered"/*.service; do
        installed=$unit_dir/$(basename "$service")
        [ ! -e "$installed" ] || same_unit "$service" "$installed" || {
            echo "$installed was changed. Move the change to 'systemctl edit $(basename "$service")', put back $package/server/systemd/$(basename "$service"), and run this again." >&2
            exit 1
        }
    done
    exit 0
fi

[ "$(id -u)" -eq 0 ] || { echo "Run this as root." >&2; exit 1; }
command -v google-chrome >/dev/null || { echo "Google Chrome isn't installed." >&2; exit 1; }
node -e WebSocket 2>/dev/null || { echo "Node.js 22 or newer is needed." >&2; exit 1; }
[ ! -e "$release" ] || { echo "$release already exists." >&2; exit 1; }
# An update leaves the screen, Chrome and its tabs running.
update=; [ ! -e /opt/unbound/server-chrome ] || update=1
# The services get replaced. A change made in one of them would be lost, and the Mac's could then reach another Mac.
for service in "$rendered"/*.service; do
    installed=$unit_dir/$(basename "$service")
    [ ! -e "$installed" ] || same_unit "$service" "$installed" || {
        echo "$installed was changed. Move the change to 'systemctl edit $(basename "$service")', put back $package/server/systemd/$(basename "$service"), and run this again." >&2
        exit 1
    }
done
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
mv "$new" "$release"
ln -sfn "$release" /opt/unbound/server-chrome
install -m 0644 "$rendered"/*.service "$unit_dir/"
install -d -o "$service_user" -g "$service_group" -m 0700 "$state_root/server-chrome"
systemctl daemon-reload
[ -z "$update" ] || systemctl restart unbound-server-chrome-view
[ -z "$update" ] || systemctl try-restart unbound-server-chrome-touch unbound-server-chrome-mac
systemctl enable --now unbound-server-chrome-screen unbound-server-chrome-chrome \
    unbound-server-chrome-view unbound-server-chrome-touch unbound-server-chrome-tool unbound-server-chrome-desktop
