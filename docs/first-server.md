# Set up OpenCode on Linux and pair Unbound

Want the guided route? See [Set up your own Unbound server](first-server-setup.md). The manual steps here also work independently of the installer.

Use a Linux computer or VM you control and a **separate, non-admin Linux account** with an empty home for OpenCode. Anyone paired can use OpenCode and access what that account can access. Pair your own phone and Mac to the same server if you want them to share chats and files. Don't pair two people to one server. For a first setup, give each person their own VM or computer, with its own storage and private network access.

You need a terminal, `curl`, `tar`, `sha256sum`, `openssl`, and Python 3.11 or later. The steps below use the Linux x86-64 build of stock OpenCode **2.7.0**. The server doesn't need an Apple account, Claude Code, a model key, or any Unbound plugin to start or pair.

## 1. Start OpenCode

In the new account, open Bash. Keep this terminal open. If any command fails, stop rather than running the rest.

```bash
set -eo pipefail
umask 077
install -d -m 700 "$HOME/unbound-server" "$HOME/.config/opencode"
cd "$HOME/unbound-server"
release=https://github.com/anomalyco/opencode/releases/download/v2.7.0
archive=opencode-linux-x64.tar.gz
curl -fsSL "$release/$archive" -o "$archive"
curl -fsSL "$release/SHA256SUMS" -o SHA256SUMS
grep " $archive\$" SHA256SUMS | sha256sum --check
tar -xzf "$archive" opencode
./opencode --version
```

The checksum must say `OK` and the version must be `2.7.0`. If not, don't run the server. Shared home memory is on by default for this new server: OpenCode can send recent chat text from your projects to the AI model it uses for daily cleanup; turn it off in **Settings → Server → Advanced → Experiments → Shared home memory**, or set `home_memory` to `false` before starting. In that same terminal, still using the new account:

```bash
test ! -e "$HOME/.config/opencode/opencode.json"
cat > "$HOME/.config/opencode/opencode.json" <<'JSON'
{
  "$schema": "https://opencode.ai/config.json",
  "share": "disabled",
  "experimental": { "artifacts": true, "home_memory": true }
}
JSON
test -s password || openssl rand -hex 32 > password
test -s password
chmod 600 password
export XDG_CONFIG_HOME="$HOME/.config"
export OPENCODE_PASSWORD="$(cat password)"
export OPENCODE_DISABLE_AUTOUPDATE=1
./opencode serve --hostname 127.0.0.1 --port 4096
```

This example is for an empty account, not an upgrade. The first `test` above prevents replacing an existing configuration. When restarting this setup, leave the config file in place and run just the three `export` commands and the `serve` command from `$HOME/unbound-server`. Keep `password` in this account's private directory. Don't paste it into Unbound or send it to a device.

Look for `server listening on http://127.0.0.1:4096`. If the port is already in use, don't stop an unfamiliar service. Use a different unused port in the `serve` command and in all the steps below. Keep the address `127.0.0.1`.

## 2. Make the first invitation

Your iPhone or Mac cannot connect to the Linux machine's `127.0.0.1`. Give the **root** of this server a private HTTPS address that your devices can reach and trust. One option is [Tailscale Serve](https://tailscale.com/kb/1312/serve): [install and connect Tailscale](https://tailscale.com/kb/1017/install) on the new Linux machine and your devices, and turn on [HTTPS certificates](https://tailscale.com/kb/1153/enabling-https) for that private network. On the new Linux machine, run `sudo tailscale serve --bg http://127.0.0.1:4096` from your **administrator** account, not the separate OpenCode account. Keep OpenCode running as the non-admin account. Copy the HTTPS origin Serve prints, without the trailing `/`. Don't use Funnel, a public tunnel, a public port, or a URL path such as `/opencode`.

At the private address, `GET /api/info` should return HTTP `401` before pairing. From a client on that private network, you can check it with `curl -sS -o /dev/null -w '%{http_code}\n' https://YOUR-PRIVATE-HOST/api/info`, substituting your own address. If you can't reach it or see a certificate error, check the private network connection, routing and TLS first. Don't turn off certificate checking.

In a **second** Bash terminal on Linux, sign in as the same Linux account. Set `origin` to the HTTPS address from the previous step. This requests the first invitation directly from your new stock server:

```bash
set -eo pipefail
origin=https://YOUR-PRIVATE-HOST
cd "$HOME/unbound-server"
code=$(
  printf 'user = "opencode:%s"\n' "$(cat password)" |
    curl -q -fsS --noproxy '*' --config - -X POST http://127.0.0.1:4096/api/pair |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])'
)
test -n "$code"
printf '%s/auth/connect/%s\n' "$origin" "$code"
unset code
```

On a new iPhone or iPad, open Unbound, choose **Connect your computer**, then **Use a link instead**, paste the link into **Pairing link** and choose **Continue**. On a new Mac, open Unbound, choose **Connect your computer**, then **Another computer**, paste the link into **Pairing link** and choose **Continue**. Where Unbound is already set up, open **Settings → Server**, choose the server listed there and find **Pair with a server**. For a first run of a Mac app you built yourself, use a fresh macOS user account and don't use the profile of an installed app or copy its settings or Keychain items; a source build doesn't include the local OpenCode helper.

Copy the link privately. It works once and expires quickly. Don't open it in a browser first or paste it into a ticket. Check the exact HTTPS address, then choose **Connect this device** (**Pair with OpenCode** in Settings). If it fails after the address check, confirm the device can still reach that address, then ask the server for a fresh link. To add your second device, make another link or use **Settings → Server → Pair another device** on the paired device.

If the request to make the link gets `401`, check that you're using the password file and loopback port from this server. A `403` means the server refused to issue an invitation; ask whoever manages its OpenCode policy to check it instead of weakening access rules. If you have two instances, don't try the other's password or origin.

## 3. Try it

Stock OpenCode is enough for chat, files, artifacts, the role picker and workers. The optional bundled Coordinator adds its own instructions when installed on the server; it does not enable the separate project-plan and milestone view. Without the plugin, **Settings → Instructions** still lets you edit project and global instructions.

1. After you pair, **Choose your AI** opens: sign in to Claude or another AI provider you already use, and choose it when it says **Ready**. If you left the tutorial, open **Settings → Setup checklist** and choose **Connect an AI provider** on its **Not connected** row. Pairing alone doesn't sign you into any model. For a Claude subscription through **Claude Agent**, install [Claude Code](https://code.claude.com/docs/en/setup), version **2.1.248 or later**, in the Linux account running OpenCode, not on your iPhone or Mac. In that account, run `command -v claude` and `claude --version`. If you installed it after starting OpenCode, stop the first server with `Ctrl+C`, then restart it from that account with `OPENCODE_CLAUDE_PATH` set to the absolute path printed by `command -v claude`. Keep the existing server password. Use Claude Code's own sign-in in that Linux account if the app directs you to sign in on the server. Return to Unbound to check that sign-in is ready, then choose the matching model in a new chat.
2. Make a channel and ask it to reply with one short line. Check the response, then ask it to create a small text file. In **Make**, open the folder and the file. Ask it to create a simple **local** HTML artifact and open it in **Make**. Don't use public sharing for this check. **Unbound Artifacts** is optional; it adds the Make skill and saved revisions. Native artifacts use the `artifacts` setting above.
3. Dictation is optional. In **Settings → Setup checklist**, open Dictation settings to choose Apple on the device or a [transcription provider](set-up-dictation.md) on your server, then try it with the microphone. Pairing doesn't install a speech model. If you skip this, typed chat still works.
4. Apple push alerts are optional and are not set up by this guide. They need a compatible, separately configured relay on the paired HTTPS address and an Apple build that can register for push; see the [push alerts guide](push-alerts.md). Without that setup the app can still show updates while it's open, and the Mac app has no push or local system alerts. Don't use another server's relay, keys or notification subscriptions.

To stop this first server, press `Ctrl+C` in its terminal. To keep it running after logout or reboot, install it as a dedicated service under the same non-admin account. Keep the listener private, keep the same protected password and directories, and check after restart that the paired app reopens its original chat. The manual start above is not a background-service installer.
