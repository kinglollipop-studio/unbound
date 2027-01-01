# Hide a message

Hides a settled message or reply from the app and later model requests, with Undo, without rewriting the original history.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up (optional server add-on); once installed, A few taps per message.

Devices: Mac, iPhone, iPad.

You need: The optional the `@unbound/opencode-message-delete` server plugin installed and active on the OpenCode host; no extra account. The plugin README pins it to stock OpenCode 2.6.7 while the server guide pins OpenCode 2.7.0, so compatibility with OpenCode 2.7.0 is not verified. About 1 minute to use.

## Steps
- In the conversation, right-click a settled message/reply (or use its menu) → **Delete**.
- A notice says **Message deleted** with **Undo**; tap **Undo** immediately, or restore later from the message controls/conversation settings where offered.
- If no Delete action appears, the server plugin is not active for that conversation/version or the turn is still open; refresh the conversation.

## Check that it worked
The message disappears from the app and later ordinary model replies don't use it, and **Undo** brings it back.

## If something goes wrong

- Delete action absent → check `unbound.message-delete` active and version compatibility; don't assume the app alone provides it.
- Couldn’t confirm your Delete request → refresh the conversation before retrying; don't delete twice.
- Busy turn/form/approval → finish or close it first.
- Compaction/provider rewrites or search/notifications/exports may still contain the original; this is not permanent erasure and does not undo tool side effects or change files.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Plugins: unbound://settings/connections/plugins

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.message-delete` active; native/RPC list `{sessionID}` reports `available` and removed IDs. Never delete/restore as a check.

Who does what: Person chooses Delete/Undo; agent can inspect availability/status and must not hide messages on its own.

Data and state: Originals remain in OpenCode; deleted IDs are filtered from the app and ordinary requests. History search, saved memory, exports, forks, past notifications, summaries, or an older/opaque checkpoint can still contain the text.

Not verified: Operation on OpenCode 2.7.0/public server, phone menus, and restore UI on a fresh install; confirm with a disposable chat on the public server build.
