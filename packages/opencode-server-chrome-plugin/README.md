# `@unbound/opencode-server-chrome` 0.4.4

Gives conversations a Chrome on the server that you can watch and take over from Unbound, along with the server's own desktop. For stock OpenCode 2.6.6 on Ubuntu 24.04.

The tool text calls the person using Unbound "the owner".

| Part | What it is |
| --- | --- |
| Screen | TigerVNC with a small window manager. The picture is on a private socket, not a port. |
| Chrome | Google Chrome with its own profile, separate from any other Chrome on the server. |
| Desktop | The X desktop that already runs on the server, shared at its own size by `X0tigervnc` on a second private socket. Set `SERVER_DESKTOP_DISPLAY` and `SERVER_DESKTOP_XAUTHORITY` in `unbound-server-chrome-desktop` if it isn't `:0`. |
| Mac | Optional. A live picture of your Mac, on another private socket. SSH carries it from [Unbound's background part](../../apple/UnboundApp/MacTools) there, which records only while something is connected. |
| View | [noVNC](https://github.com/novnc/noVNC) and websockify on `127.0.0.1:6081`. Tailscale Serve carries it to paired devices. |
| Fingers | `touch.mjs`, on a third private socket. It scrolls a page exactly as far as the fingers moved, where a mouse wheel only turns in steps of 120 points, and tells whether a tap landed in something to type in. It never reads what is there. |
| Tools | [Playwright MCP](https://github.com/microsoft/playwright-mcp) on `127.0.0.1:8931`, attached to the same Chrome. |
| `index.mjs` | An OpenCode plugin. It keeps conversations, and Unbound's password tool, out while you have Chrome, and gives the app the key to the view. |

## For the app

Call `POST /api/rpc/unbound.server-chrome/{method}` with `{ "input": {} }`.

```
status  -> { running, desktop, heldUntil, lastUse: { sessionID, at } | null }
take    -> { token, heldUntil }   keeps conversations out for 15 minutes; repeat it while you are there
                                  with { turn }, a release naming another turn doesn't end it
release -> { released }           lets conversations back in and restores the normal screen size
watch   -> { token }              a picture only
desktop -> { token }              the whole desktop; nobody is kept out, because conversations have no tool for it
mac     -> { token, name }        a live picture of your Mac, without control; token is null when there is none
asks    -> { items: [{ id, sessionID, rootID, screen, title, reason, askedAt }] }
answer  -> { found }              input { id, done }: you finished, or said not now
```

Open `/server-chrome/index.html#token=…&control=1`; leave out `control` to watch, and add `desktop=1` for the desktop. The page is drawn at twice the size, so show it at half zoom. It provides `serverChrome.type(text, held)`, `serverChrome.key(name, held)`, `serverChrome.cover(height)` and `serverChrome.close()`, and posts `{ state }`, `{ copied }` and, after a tap in Chrome, `{ typing }` to the `serverChrome` message handler.

When `connected` comes with `covers: true`, keep the page's size while the phone's keyboard is open and call `cover` with the hidden height in the page's pixels. The picture slides so the last tap stays in sight, and Chrome isn't reshaped.

One finger scrolls Chrome and drags on the desktop. Two fingers zoom the picture, never the site. Holding first drags anywhere, for example to mark text, and holding without moving is a right click.

`take` doesn't stop a conversation. The app interrupts it, and sends it a message to carry on. The next look shows the page as you left it.

### The Mac's picture

Connect a WebSocket to `/server-chrome/websockify?token=…` with the subprotocol `binary` and the key from `mac`. It carries H.264 video in the packets that `OCScreenWire.swift` describes. Every watcher gets a recording of its own, which starts with the connection and ends with it. The app confirms each packet, and the Mac waits for that before it sends more, so a slow connection shows fewer pictures and not late ones.

## Asking the user

Conversations get the tool `ask_takeover`: it shows you a card with a reason, opens the screen from there, and waits. The app reads `asks` when the `changed` event arrives. The tool refuses until an app has read `asks` once, so a conversation never waits for a card that nobody can see.

## Security

- Whoever holds the desktop's key can do anything the server's signed-in desktop user can.
- Sites you sign in to here can be used by every conversation on this server.
- The key is random, changes at each restart, and is only given out through OpenCode's own sign-in. Without it the view shows nothing. A watcher holds the same key as someone in control; the page, not the server, stops a watcher from typing.
- Chrome's debugging port and the tools listen on `127.0.0.1` without a password, so anything running on the server can use them. Never put them on Tailscale Serve.
- The Mac's key shows its main screen, with everything on it, and can't click or type. It guards only the way through Tailscale: the socket is open to the `unbound` account, so a conversation's shell command can record the Mac too. That account already reaches the Mac over SSH.
- The plugin keeps out tool calls. A command run on the server could still reach the debugging port.

## Accounts and setup

This is an optional server-side add-on for stock OpenCode. It needs no hosted account or key from us.

- A Linux server (Ubuntu 24.04) with Google Chrome installed.
- systemd and private Unix sockets for the individual services (see `server/systemd/`), Node.js 22 or newer, and Playwright MCP. `server/install.sh` installs the Ubuntu packages, including Playwright MCP, and the service files; it also links noVNC into `server/view/novnc` at install time. The package does not commit that link, so a manual checkout needs `cd server && npm ci --ignore-scripts && ln -sfn ../node_modules/@novnc/novnc view/novnc`. The service files and `server/install.sh` use a neutral layout: `/opt/unbound` for releases, `/var/lib/unbound/opencode` for state and home (`HOME=/var/lib/unbound/opencode/home`, state `/var/lib/unbound/opencode/server-chrome`), and the `unbound` user and group. Override the state root and account with `SERVER_CHROME_STATE_ROOT`, `SERVER_CHROME_USER` and `SERVER_CHROME_GROUP`; for a server created by the first-server setup (`unbound-opencode` at `/var/lib/unbound-opencode`), pass `SERVER_CHROME_STATE_ROOT=/var/lib/unbound-opencode SERVER_CHROME_USER=unbound-opencode SERVER_CHROME_GROUP=unbound-opencode`.
- [Tailscale](https://tailscale.com/) Serve on the server if paired devices should reach the view over the app's private address. Tailscale is your own account.
- Optional: a Mac reachable over SSH from the installed service account for the live Mac picture, with Unbound's access and Screen Recording allowed on that Mac. Set `SERVER_MAC_SSH_HOST` to its SSH host name and set up key authentication and a trusted host key under that account.

## Install

Unpack the package on the server and run `server/install.sh` as root. To update from 0.4.3, run the newer installer, then change the version in the plugin entry below without changing its `stateDir`. Saving the OpenCode settings is enough. An update uses the state root, user and group in the existing `unbound-server-chrome-*` units and leaves the existing profile tree alone. Put local unit changes in `systemctl edit`; the installer preserves drop-ins and accepts earlier `Description=` wording, but refuses other edits to unit files that it would overwrite. Chrome and its tabs stay open.

If the optional Mac bridge is running, set the SSH host explicitly before upgrading: add an `Environment=SERVER_MAC_SSH_HOST=your-mac-alias` line under `[Service]` in its drop-in and run `systemctl daemon-reload`. The installer uses Python 3 to read the loaded environment and verifies a non-interactive SSH connection to that Mac as the installed service account before switching releases. It stops if the host is missing, unreachable, or not a Mac, if there are unreviewed changes waiting for a daemon reload, or if other environment sources could override the host. An inactive Mac bridge need not be configured to update Chrome.

On a first install, add both entries to OpenCode's settings (use the same state root you installed with):

```jsonc
"plugins": [{ "package": "/opt/unbound/releases/server-chrome-0.4.4", "options": { "stateDir": "/var/lib/unbound/opencode/server-chrome" } }],
"mcp": { "servers": { "server-chrome": { "type": "remote", "url": "http://127.0.0.1:8931/mcp" } } }
```

Carry the view over the app's own private address:

```sh
tailscale serve --bg --https=17423 --set-path /server-chrome http://127.0.0.1:6081
```

For a live picture of your Mac, set `SERVER_MAC_SSH_HOST` to its SSH host name with `systemctl edit unbound-server-chrome-mac`, which updates leave alone. The installed service account reaches that Mac over SSH. Turn on Unbound's access on that Mac and allow Screen Recording. Then run `systemctl enable --now unbound-server-chrome-mac`. Add `"macName": "Editing Mac"` to the plugin's options, matching the tool's name as OpenCode spells it (for example `editing-mac`), and change it whenever the SSH host or tool name changes. The app shows the live picture only for a tool with that name, so a conversation on another Mac never shows this one. Leave it out only if the tool's name has no Mac in it.

To remove it, take out both entries, run `tailscale serve --https=17423 --set-path /server-chrome off`, and turn off each `unbound-server-chrome-*` service with `systemctl disable --now`. The profile, with its sign-ins, is in `/var/lib/unbound/opencode/server-chrome/profile`.

## Verification

```sh
(cd server && npm ci --ignore-scripts && ln -sfn ../node_modules/@novnc/novnc view/novnc)
NODE_PATH="$PWD/server/node_modules" node test_server_chrome_2_6_6.cjs /path/to/opencode-2.6.6
node test_mac_picture.cjs
```

It needs Playwright, Chrome and the Ubuntu packages above. The second one, for the Mac's picture, only needs `openssh-server` and `websockify`. As root, set `SERVER_CHROME_FLAGS=--no-sandbox`.

## Notes from the first install

Checked on Ubuntu 24.04 with OpenCode 2.6.6 and Chrome 159:

- OpenCode logs `failed to subscribe` when the plugin entry names a link, and drops the plugin when the link moves. Name the release folder instead.
- OpenCode opens one tool connection per project folder, because this tool server uses an older MCP protocol than the shared pool needs. All of them drive the same Chrome.
- The offline test in this folder also passes on OpenCode 2.6.7.
- The first four services used about 0.9 GB of memory together with one page open.
