#!/bin/sh
# Installs the plugin and the passwords service. Run as root from the unpacked package. Safe to run again.
# The service needs a newer Node than Ubuntu 24.04 has, so it gets its own copy. The server's Node stays as it is.
set -eu
node=v22.24.0
node_sha256=d97f6cf3dcda8aac8401ffc168b0e6b6debb387a10816752e40e4bc88de33fa2
cd "$(dirname "$0")/.."
version=$(sed -n 's/.*"version": "\(.*\)".*/\1/p' package.json)
release=/opt/unbound/releases/secret-$version
unit_dir=${UNBOUND_SYSTEMD_UNIT_DIR:-/etc/systemd/system}

render_unit() {
    source=$1 existing=$2 destination=$3
    if [ ! -f "$existing" ]; then
        cp "$source" "$destination"
        return
    fi
    # Keep the installed account's socket access and relay-token path.
    awk '
        FILENAME == ARGV[1] {
            if (/^[[:space:]]*[#;]/) next
            sub(/\r$/, "")
            line = continued $0
            if (sub(/\\$/, " ", line)) {
                continued = line
                next
            }
            continued = ""
            if (line ~ /^[[:space:]]*\[/) service = line ~ /^[[:space:]]*\[Service\][[:space:]]*$/
            if (service && line ~ /^[[:space:]]*Group[[:space:]]*=/) group = line
            if (service && !credential && line ~ /^[[:space:]]*LoadCredential[[:space:]]*=[[:space:]]*relay-token:.+/) credential = line
            next
        }
        /^Group=/ && group { print group; next }
        /^LoadCredential=relay-token:/ && credential { print credential; next }
        { print }
    ' "$existing" "$source" > "$destination"
}

if [ "${1:-}" = "--render-unit" ]; then
    [ $# -eq 3 ] || { echo "Usage: $0 --render-unit EXISTING DESTINATION" >&2; exit 2; }
    render_unit vault/unbound-passwords.service "$2" "$3"
    exit 0
fi

rm -rf "$release.new"
mkdir -p "$release.new"
cp -R index.mjs browsers.mjs hide.mjs mac.mjs owner.mjs shared.mjs codes.mjs vault-client.mjs package.json README.md vault "$release.new/"
mkdir -p "$release.new/node_modules"
cp -R node_modules/tldts node_modules/tldts-core "$release.new/node_modules/"
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl -fsSL "https://nodejs.org/dist/$node/node-$node-linux-x64.tar.xz" -o "$archive"
echo "$node_sha256  $archive" | sha256sum -c --quiet
tar -xJf "$archive" -C "$release.new/vault" --strip-components=2 "node-$node-linux-x64/bin/node"
(cd "$release.new/vault" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund)
chown -R root:root "$release.new"
chmod -R a+rX,go-w "$release.new"
rm -rf "$release"
mv "$release.new" "$release"
ln -sfn "$release" /opt/unbound/secret

[ -e /etc/unbound-passwords.json ] || install -m 644 vault/settings.example.json /etc/unbound-passwords.json
unit_tmp=$(mktemp)
render_unit vault/unbound-passwords.service "$unit_dir/unbound-passwords.service" "$unit_tmp"
install -m 644 "$unit_tmp" "$unit_dir/unbound-passwords.service"
rm -f "$unit_tmp"
systemctl daemon-reload
systemctl enable unbound-passwords.service
systemctl restart unbound-passwords.service
