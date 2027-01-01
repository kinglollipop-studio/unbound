# Back up or remove

Explains how to stop a server, disconnect or forget a device, back up data, remove a server service and reset sign-ins.

Status: A few taps, Advanced — A few taps for stop/disconnect/forget; Advanced/manual for backup/restore/server removal.

Devices: Mac, iPhone, iPad (client actions); server admin (server actions).

You need: Device/server access; backup storage of your own; restore/uninstall not verified. About 3–15 minutes plus copy/restore; storage provider costs if used.

## Steps
- Stop local Mac server: **Settings** → **Server** → [current server] → **Stop the server on this Mac…** → **Stop** (ends running local work, keeps history).
- Disconnect remote: **Settings** → **Server** → Saved servers → **Server options** → **Disconnect…** (keeps pairing; remote work continues).
- Forget device: Saved servers → **Server options** → **Forget on this device** (removes pairing/local snapshot; may ask about unfinished dictation; attempts push unregistration).
- Back up Mac local data: quit/stop the server first, then copy the app's Application Support workspace (projects under `Files`, and OpenCode state/config under `state/opencode/home`, including hidden directories) to encrypted storage; it does not include Keychain pairing, Claude Code user-home credentials, or user folders outside the workspace.
- Uninstall Mac app only: move `Unbound.app` to Trash; leave Application Support to keep work.
- Remote backup: ask the server administrator to back up the actual `/var/lib/unbound-opencode` data/state and validate a restore in an isolated location.
- Remove server service: `sudo unbound-server remove` stops the service, removes the private route setup created (not Tailscale itself), and removes the `unbound-server` command; it reports that your chats, settings, and files are still in `/var/lib/unbound-opencode`. Rerun setup to reinstall; don't delete that folder.
- Reset sign-ins: `sudo unbound-server reset-sign-ins` restarts OpenCode and signs out every paired device, then pair each remaining device again with `sudo unbound-server pair`.

## Check that it worked
Stopped server frees local work while history remains; disconnected device drops out of saved servers only after Forget; a restored copy opens the test workspace/history with the original untouched.

## If something goes wrong

- Keychain/device locked → unlock and retry.
- Forgotten offline → some push enrollment may linger; ask the admin.
- Missing chats after restore → verify the correct server/profile, hidden state included; missing credentials expected → re-pair/reconnect rather than importing secrets blindly.
- Don't delete `/var/lib/unbound-opencode` to repair a server.
- Don't world-write workspace ownership errors.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Server: unbound://settings/server

## Agent notes

Check first (read-only): Read-only list servers/sessions, check paths and service status; don't run stop/forget/remove/reset without explicit consent. For a restore check, use an isolated copy.

Who does what: Person confirms stop/forget/uninstall and stores backups; admin runs server remove/reset; agent can prepare commands/checklists and verify a restored isolated copy.

Data and state: Local workspace path as above; remote data under the server account's home (`/var/lib/unbound-opencode`); app upgrade/reinstall preserves local Application Support unless you remove it. Forget is not remote credential revocation on a lost device; use `lost-device`/reset.

Not verified: Full backup restore, uninstall, and server removal on a fresh public install; confirm by restoring into an isolated location and opening history, then removing a disposable server.
