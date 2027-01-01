# `@unbound/opencode-secret` 0.1.16

## Accounts and setup

This optional server-side plugin needs no account to give the owner a private card. Optional connections each need their own account or service, and all are left unconfigured unless set: **1Password** needs a service account that can read and write one vault (its key starts with `ops_` and is saved in the vault service's state directory; the plugin creates logins in that vault); **texts** needs an iMessage MCP server command; **mail** needs a Composio MCP server configured for Gmail; **serverChrome** / **ownerChrome** need Chrome (or OpenCode Browse) with a debugging endpoint; and **mac** needs the MacPassword helper running on the Mac that owns the password window. The vault service is installed separately as `unbound-passwords` and reads `/etc/unbound-passwords.json` (copied from `vault/settings.example.json`; edit its browser path, group name, and relay-token credential path for your server before starting it).

Lets conversations sign in to sites and create accounts without sending the password or code as a chat message. An agent could still read it from the page. For stock OpenCode 2.6.7.

A conversation calls `fill_password` with the boxes to fill in. The value comes from:

1. **1Password**, if a vault is connected: the login saved for that site, its one-time code, or a new password that is saved before it is used. Nobody is asked.
2. **The owner's texts and mail**, for a code, if `texts` or `mail` is set: the newest matching code from the last ten minutes, or a new one for that site. Nobody is asked.
3. **A private card in Unbound** otherwise. For a code it appears after 45 seconds. The lookup continues beside the card and clears it if a matching text or mail fills the form. The owner can still answer from any device.

`fill_mac_password` does the same for a macOS window that asks for the Mac's own password, such as Safari's passkey window. It always asks the owner. A small program on that Mac reads the window, checks who owns it and fills it in. macOS closes such a window after about two minutes; the card then says so, and asks the conversation to open it again.

| File | What it does |
| --- | --- |
| `index.mjs` | The tools, the card's RPC, and filtering known values from model inputs |
| `owner.mjs` | Keeps owner-written prompt text out of the redactors |
| `browsers.mjs` | Checks the page and types into it: the server's Chrome, or the owner's through OpenCode Browse |
| `mac.mjs` | Seals the password for the password window that is open on the owner's Mac, and passes it to the program there |
| `codes.mjs` | Finds a code in texts, through Unbound's iMessage server, and in Gmail, through Composio |
| `vault/` | A small service with its own user. It keeps the 1Password key and fills saved credentials without returning their values to the conversation |

## For the app

`POST /api/rpc/unbound.secret/{method}` with `{ "input": {} }`. `rpc.unbound.secret.changed` says when to read `pending` again.

```
pending         -> { items: [{ id, sessionID, rootID, kind, service, reason, account?, site?, browser?, key?, closed?, stopped?, askedAt }] }
answer          { id, value } -> { status: "filled" | "gone" | "failed", message? }   the card stays unless the web page changed
decline         { id } -> { status: "declined" | "gone" }
again           { id } -> { status: "again" | "gone" }   only once the Mac's window is `closed`, and not after `stopped`
vault           -> { available, connected, vault?, message? }
disconnectVault -> the same
```

`kind` is `password`, `new_password`, `code`, `vault_key` (the card for connecting 1Password) or `mac_password`. Only with `mac.sealed` in the settings, for apps that know it: `service` and `reason` are the app and the words macOS shows, `value` is sealed for `key` by `OCMacPasswordSeal`, and a wrong password brings a new `key`. `stopped` means that the Mac refused three. Without `mac.sealed` the Mac's password uses a `password` card, whose words say what it is for. Once its window closed, any answer asks for a new one. `rootID` is the main conversation when a worker asked.

## Security

- The site on the card comes from Chrome, not the page's scripts or the model. Filling is tied to the tab and the document of the selected form. If a fill finds that the page or frame was replaced, it closes the old card and asks the conversation to inspect the page and call again. The kind and visibility of each box are checked as the value goes in.
- In server Chrome, use the current tab address. If there's no exact match, a single tab with the same origin and path can match without its query, fragment or trailing slash. A redirect to a different origin or path requires the new address. When no unique tab matches, the error lists open web tabs without queries or fragments. In the owner's Chrome, use the tab ID as before.
- For an embedded form, what matters is the form's own site, not the page around it. A non-sandboxed `srcdoc` or `about:blank` frame can use its parent's origin when Chrome confirms that it inherited it. If two embedded forms match, neither is filled in.
- A code can match the form's HTTPS site by an email address under the same registered domain, a site or brand named in the message or email display name, or a line like `@example.com #123456` for `login.example.com`. A line with two hosts must name the page and form or their parent domains; Apple's `@apple.com #123456 %apple.com` also works in the Apple sign-in frame inside iCloud. An unnamed text works on the top page or in a frame with the exact same origin, while the request is open or up to a minute before it, and only if there is one distinct fresh code. A matching sender address and a complete code in a mail preview can count if the full message is unavailable. A code already filled from a message isn't tried again, even if the same value is sent again. A retry looks for a newer code.
- A hosted verifier can send a code for a different domain: Cloudflare Access mail must identify the exact tenant and protected app from the checked form. Other sites, siblings, and arbitrary redirect URLs do not count.
- A saved website without an explicit port can fill on any HTTPS port for its matching host, including subdomains if allowed by the vault entry. An explicit port must match. An HTTP page needs an explicitly saved HTTP login at that exact host and effective port, including for a code stored in that login; a new password is saved for that exact origin. For `idmsa.apple.com` inside iCloud, an iCloud login is a fallback only when no Apple login matches directly.
- The tool fills web forms. It doesn't return the password or code or accept a file or command as a destination.
- The plugin filters known passwords and codes, and their common encodings, from tool results, tool errors, and model inputs. If the plugin can't check a tool result, it holds the result back.
- Text sent from the app's chat composer is not hidden when OpenCode replays its marked user message, including when it builds a compaction request. For new messages the plugin records a fingerprint of the typed text so separately injected text and attachments are still checked. Older, imported or ambiguous rows need a read of OpenCode's active context on a cache miss. The cache holds only fingerprints and the order of projected skill parts. Titles and rendered checkpoints that no longer identify individual user messages are still checked in full.
- The 1Password key is in `/var/lib/unbound-passwords`, readable only by the service's own user. Keep it out of backups if you don't want the key copied.
- A saved login isn't typed into the server's Chrome while the owner has taken it over, if the `unbound.server-chrome` plugin is there to say so. The owner can still answer a card that is already open.

For the Mac's own password:

- It is sealed for a key that the program on the Mac makes for that one window and uses once. The seal also covers the window's words, so it doesn't open for a window that says something else.
- With `mac.sealed` the app seals it, and this plugin and OpenCode only pass it on. Without, this plugin does, so the password is in OpenCode's memory for a moment, like every other password from a card. It is never written, logged or kept.
- The helper fills in macOS's passkey window only if it names the website. It also recognizes a Sign in with Apple sheet if Apple's AuthKit extension presents it and Apple's LocalAuthentication service presents the same secure field. The card names the requesting app and shows the system prompt. Text alone, a web form, and other Apple-signed windows are not enough. Requests for an administrator are left out.
- The window must be the same one, with the same words, at the same place, on an unlocked screen, from the card's opening until the value goes in. Two such windows at once are refused.
- After three wrong passwords within a day it stops, whichever conversation asked. A restart of OpenCode starts the count again.
- macOS doesn't say whether a password was right. When the window closes, the conversation is told only that, and has to check.
- Only main conversations in one of the `folders` in the settings, or inside one, can ask, and the workers they started. This keeps other projects from asking by mistake. It is no protection against one that sets out to, because a conversation can move itself to another folder.

What it doesn't stop:

- A program that runs as the owner on that Mac, or someone who controls the server, could pose as the program on the Mac and get the password. The seal keeps it out of logs and history; it is no defense against them.
- They can also send wrong passwords while such a window is open. macOS counts those and allows ten.
- Any conversation may use any login in the connected vault. Keep only logins there that conversations may use.
- The tool doesn't return the filled value, but an agent could still read it from the page.
- OpenCode stores conversation history, events, and command output separately. The plugin doesn't guarantee that values are hidden in those records.
- Restarting the service makes it forget which values to hide.
- Message matching uses sender addresses and recognizable formats, not a proof of who sent a text or mail.
- Messages that call the site by another name, or have more than one possible code, go to the card. Sign-in links in mail are not followed.

## Install

On an x64 Ubuntu server, run `npm ci --ignore-scripts` in this package directory first so `node_modules/` has the bundled `tldts` dependency, then run `vault/install.sh` as root. It brings its own Node. Edit `/etc/unbound-passwords.json` for your installed Browse path, and copy your Browse relay token to the unit's `LoadCredential` path (default `/etc/unbound-passwords/relay-token`) or change that path in `/etc/systemd/system/unbound-passwords.service`; set `Group=` to your OpenCode user's group if it is not `unbound`, then run `systemctl daemon-reload && systemctl restart unbound-passwords`. Then add the plugin to OpenCode's settings, with the same browsers. When updating from 0.1.15, keep its immutable release directory. In the same quiet maintenance window, run the 0.1.16 installer, update OpenCode's package pin, and reload OpenCode. A mismatch between the versions falls back to cards for saved logins. Pin the new plugin by its versioned directory, not the `/opt/unbound/secret` link: OpenCode 2.6.7 drops a plugin loaded through a link when the link moves.

```jsonc
{ "package": "/opt/unbound/releases/secret-0.1.16", "options": {
  "serverChrome": "http://127.0.0.1:9229",
  "ownerChrome": { "name": "Chrome on the owner's Mac", "command": "…/browse", "environment": { "OPENCODE_BROWSER_HOME": "…", "OPENCODE_BROWSER_PORT": "19988" } },
  "passwordsSocket": "/run/unbound-passwords/socket",
  "texts": { "command": ["/usr/bin/python3", "…/imessage_mcp.py", "read", "--", "…"] },
  "mail": { "server": "composio" },
  "mac": { "name": "My Mac", "folders": ["/path/to/project"], "command": ["/usr/bin/ssh", "-T", "my-mac", "\"$HOME/Library/Application Support/Unbound/MacPassword/unbound-password\" password"] }
} }
```

To connect 1Password, the owner makes a [service account](https://www.1password.dev/service-accounts/get-started) that can read and write one vault, and enters its key on Unbound's card. Leave out `passwordsSocket` to do without saved logins. `texts.command` is the same as the `imessage` server's command in OpenCode's settings; leave it out to keep Messages out of this. `mail` names the MCP server that reads Gmail. The plugin uses OpenCode's own tool for it, so OpenCode renews the sign-in and its permission rules apply. `codeWaitMs` changes the 45 seconds before the card. `mac` fills in the Mac's own password window; leave it out to do without. Its `command` runs [`MacPassword.swift`](../../apple/UnboundApp/MacTools/MacPassword.swift) on that Mac, either as a program of its own over SSH, as here, or in Unbound for Mac through `nc -U "$HOME/Library/Application Support/Unbound/Tools/password.sock"`. Whichever starts it needs Accessibility there. Set `mac.sealed` to `true` once every device has an app that knows `mac_password`; an older one would show no card.

**Roll back both parts together:** Restore OpenCode's pin to `/opt/unbound/releases/secret-0.1.15`. Point `/opt/unbound/secret` back to that release, restart `unbound-passwords.service`, and reload OpenCode. Keep the vault state, key, and browser settings in place.

To remove it: take out the plugin, run `systemctl disable --now unbound-passwords`, delete `/var/lib/private/unbound-passwords`, and revoke the service account at 1Password.

## Verification

```sh
(cd vault && npm ci --ignore-scripts)
npm ci --ignore-scripts
node --test   # typing.test.mjs needs Chrome (CHROMIUM=/path) and, for the owner's Chrome, Playwright
SECRET_BASELINE=/path/to/installed-0.1.13/codes.mjs node --test sign-in-compatibility.test.mjs
node test_secret_2_6_7.mjs /path/to/opencode-2.6.7 /path/to/chromium
node verify_owner_2_6_7.mjs /path/to/opencode-2.6.7 /path/to/role-1.5.80 /path/to/message-delete-0.1.0
```

The Mac's side is tested with a stand-in password window that appears for a few seconds.

The browser integration uses a scripted model, a made-up site and stand-ins for 1Password, Messages and Composio. The owner-text integration uses a loopback model with Role, Secret and Message Delete loaded in that order.
