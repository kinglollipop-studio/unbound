#!/bin/sh
# Runs one part of the server's Chrome. Each part has its own systemd service.
set -eu
umask 077

mac_host() {
    host=${SERVER_MAC_SSH_HOST:?Set SERVER_MAC_SSH_HOST to the Mac SSH host}
    case "$host" in
        -*|*[!A-Za-z0-9._@:%-]*) echo "Invalid SERVER_MAC_SSH_HOST." >&2; return 1 ;;
    esac
    printf '%s\n' "$host"
}

mac_home() {
    home=$(ssh -T -n -S none -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes \
        -o UpdateHostKeys=no -o ClearAllForwardings=yes -o PermitLocalCommand=no -- "$1" "$2") || return 1
    case "$home" in
        /*) printf '%s\n' "$home" ;;
        *) echo "The Mac didn't name its home folder." >&2; return 1 ;;
    esac
}

if [ "$1" = check-mac-host ]; then
    host=$(mac_host)
    mac_home "$host" 'test "$(uname -s)" = Darwin && printf %s "$HOME"' >/dev/null
    exit
fi

here=$(dirname "$(readlink -f "$0")")
: "${SERVER_CHROME_STATE:?}"
: "${SERVER_CHROME_DISPLAY:=:21}"
: "${SERVER_CHROME_VIEW_PORT:=6081}"
: "${SERVER_CHROME_TOOL_PORT:=8931}"
: "${SERVER_CHROME_DEBUG_PORT:=9229}"
# The server's real desktop, when it has one.
: "${SERVER_DESKTOP_DISPLAY:=:0}"
: "${SERVER_DESKTOP_XAUTHORITY:=/run/unbound-xorg/Xauthority}"
state=$SERVER_CHROME_STATE
export DISPLAY="$SERVER_CHROME_DISPLAY" XAUTHORITY="$state/Xauthority"
mkdir -p "$state"

wait_for() {
    tries=0
    until "$@" >/dev/null 2>&1; do
        tries=$((tries + 1))
        [ "$tries" -lt 100 ] || { echo "Timed out waiting for: $*" >&2; exit 1; }
        sleep 0.2
    done
}

case "$1" in
screen)
    rm -f "$state/vnc.sock" "$XAUTHORITY"
    xauth -q -f "$XAUTHORITY" add "$DISPLAY" . "$(mcookie)"
    # The picture is served only on a private socket, never on a port.
    exec Xtigervnc "$DISPLAY" -auth "$XAUTHORITY" -nolisten tcp -rfbport -1 \
        -rfbunixpath "$state/vnc.sock" -rfbunixmode 0600 -SecurityTypes None \
        -AlwaysShared -geometry 2560x1600 -depth 24 -desktop Chrome
    ;;
chrome)
    wait_for xrandr
    matchbox-window-manager -use_titlebar no &
    # Chrome allows a debugging port only with a profile folder of its own.
    # shellcheck disable=SC2086
    exec google-chrome --user-data-dir="$state/profile" \
        --remote-debugging-address=127.0.0.1 --remote-debugging-port="$SERVER_CHROME_DEBUG_PORT" \
        --force-device-scale-factor=2 --start-maximized --no-first-run \
        --no-default-browser-check --hide-crash-restore-bubble --password-store=basic \
        ${SERVER_CHROME_FLAGS:-}
    ;;
view)
    # New keys every start, one for each screen. The plugin hands them to paired apps only.
    for screen in vnc desktop mac; do
        key=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
        printf '%s: unix_socket:%s\n' "$key" "$state/$screen.sock"
        [ "$screen" != vnc ] || printf '%s-touch: unix_socket:%s\n' "$key" "$state/touch.sock"
    done >"$state/token.new"
    mv "$state/token.new" "$state/token"
    # Its log would hold the key, so only failures to start are kept.
    exec websockify --web "$here/view" --heartbeat 25 \
        --token-plugin TokenFile --token-source "$state/token" "127.0.0.1:$SERVER_CHROME_VIEW_PORT" >/dev/null
    ;;
touch)
    exec node "$here/touch.mjs" "$state/touch.sock" "$SERVER_CHROME_DEBUG_PORT"
    ;;
desktop)
    export DISPLAY="$SERVER_DESKTOP_DISPLAY" XAUTHORITY="$SERVER_DESKTOP_XAUTHORITY"
    rm -f "$state/desktop.sock"
    wait_for xrandr
    # It shares the desktop as it is. A phone must not change its size.
    exec X0tigervnc -display "$DISPLAY" -rfbport -1 -rfbunixpath "$state/desktop.sock" -rfbunixmode 0600 \
        -SecurityTypes None -AlwaysShared -AcceptSetDesktopSize=0 -desktop Desktop
    ;;
mac)
    # The Mac's screen, from Unbound's background part there. Its socket opens to the user's account only, and so does
    # this end. Nothing listens on the Mac's network.
    host=$(mac_host)
    home=$(mac_home "$host" 'printf %s "$HOME"')
    rm -f "$state/mac.sock"
    exec ssh -N -T -n -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 \
        -o ExitOnForwardFailure=yes -o StreamLocalBindUnlink=yes -o StreamLocalBindMask=0177 -o ControlPath=none \
        -o StrictHostKeyChecking=yes -o UpdateHostKeys=no \
        -L "$state/mac.sock:$home/Library/Application Support/Unbound/Tools/screen.sock" -- "$host"
    ;;
tool)
    wait_for curl -fsS "http://127.0.0.1:$SERVER_CHROME_DEBUG_PORT/json/version"
    exec node "$here/node_modules/@playwright/mcp/cli.js" --host 127.0.0.1 \
        --port "$SERVER_CHROME_TOOL_PORT" --shared-browser-context \
        --cdp-endpoint "http://127.0.0.1:$SERVER_CHROME_DEBUG_PORT" --output-dir "$state/output" \
        --output-max-size 200000000
    ;;
*)
    echo "Usage: $0 screen|chrome|view|touch|desktop|mac|tool" >&2
    exit 2
    ;;
esac
