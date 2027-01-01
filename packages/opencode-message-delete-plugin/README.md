# Reversible message deletion for OpenCode 2.6.7

## Accounts and setup

This optional server-side plugin needs no account, key, or outside service. It runs beside OpenCode 2.6.7 and reads the local loopback API at the `origin` option (`http://127.0.0.1:4096` in the example). If OpenCode requires authentication, set `OPENCODE_PASSWORD` or `OPENCODE_SERVER_PASSWORD` in the server process; never put it in the plugin options.

This optional server plugin hides a settled message from the app and from ordinary model requests. The original stays in OpenCode. Delete on a user message also hides the settled assistant steps that follow it in that turn; Delete on a reply hides only that step and its tools. Undo restores visibility without rewriting the transcript.

## Install and roll back

Extract the message-delete and Role archives into new, versioned directories on the OpenCode host. If the archives include a `SHA256SUMS` file, verify it with `sha256sum -c SHA256SUMS` before unpacking. Keep the previous settings and Role directory for rollback.

Make **one** edit to the existing `plugins` array: replace the Role package path without changing its options or position, and add the message-delete package after Role and other history transformations. If a final isolation plugin restores a captured message snapshot, put message-delete before that final plugin, leave the existing order intact, and supply the explicitly tested `preservedMessagesKey` in those plugin options. Do not change the agent, its permissions, provider, or helper plugin settings.

```jsonc
{ "package": "file:///absolute/versioned/path/opencode-message-delete-0.1.0",
  "options": { "origin": "http://127.0.0.1:4096" } }
```

Use the actual **loopback** listening port on this server. The plugin uses `OPENCODE_PASSWORD` or `OPENCODE_SERVER_PASSWORD` from the server process for native read-only requests. Do not put a password in this entry. Credential-bearing reads cannot redirect or use an external host. **The plugin only filters on stock OpenCode 2.6.7. Before any OpenCode update goes live, test the candidate engine with these exact packages on an isolated server and pin the plugin to the verified version.** Recheck Delete, Undo, Role dialogue, both provider formats, and the documented compaction size recovery. Check `list` after activation; `available: false` means the app should not offer Delete.

For an operational undo, call `restore` with the original root message ID and the latest revision. `rootIDs` lists the outstanding deletion actions. Restoring a user message does not undo an independent deletion of its reply. To roll back the installation, restore the original settings in one edit and let OpenCode reload that configuration. Removing the plugin makes originals visible again; its stored deletion IDs remain and take effect if re-enabled. Nothing touches OpenCode’s original message records.

## RPC for the app and operators

`POST /api/rpc/unbound.message-delete/<method>?location[directory]=<URL-encoded directory>`, using normal authenticated OpenCode requests. Request shape: `{"input": ...}`. Response shape: `{"output": ...}`.

| Method | Input | Output |
| --- | --- | --- |
| `list` | `{sessionID}` | `{available, revision, removedIDs, rootIDs}` |
| `delete` | `{sessionID, messageID, revision}` | Same fields, plus `status` |
| `restore` | `{sessionID, messageID, revision}` | Same fields, plus `status` |

`ok` and `unchanged` succeeded. `busy` means a turn, queued input, form or approval is still open; `not_found` means the message or session could not be selected. `unsupported` means an older or opaque checkpoint may replay that message without a verifiable ID. No change is recorded. `conflict` includes the latest revision and IDs; refetch before intentionally retrying. `unavailable`, a missing RPC, or a failed list means no Delete action. Do not infer success from a broken connection: refresh `list`. On `rpc.unbound.message-delete.changed`, refetch the affected `sessionID`. Refetch when the device reconnects or reopens a conversation as well.

## Limits

This is not permanent erasure. Stock history, search, exports, forks, past notifications, saved memory, and generated summaries can still contain the original. It does not undo work already done by tools or change files or separate child sessions.

Textual checkpoints are rewritten only when the complete stock recent section matches a projection of the original IDs. Legacy verbatim sections or opaque provider windows covering the selected message block a new deletion. Ambiguous or unfamiliar renderings are left intact and logged without transcript text. Role's new rows carry IDs; when an old row can't be matched uniquely by its full text, timestamp and speaker, it stays visible.

**Known stock 2.6.7 limit:** When OpenCode reduces a later compaction to fit, it can re-read the previous checkpoint's recent text from storage after the plugin hooks have run. This can happen on a first compaction request when OpenCode estimates the prompt is too large, after a provider rejects a compaction, or after the ordinary request exceeds the context limit. A resulting summary may mention deleted text on later turns. Ordinary matching recent sections remain filtered. The plugin does not replace or interfere with stock compaction.

## Verify

```sh
npm test
PYTHONDONTWRITEBYTECODE=1 node stock-test.mjs /path/to/opencode-2.6.7
# Optional: reproduce either trigger for the expected size-recovery limitation.
PYTHONDONTWRITEBYTECODE=1 node stock-test.mjs /path/to/opencode-2.6.7 --known-limit
PYTHONDONTWRITEBYTECODE=1 node stock-test.mjs /path/to/opencode-2.6.7 --primary-overflow
```

The stock test uses a disposable home, a loopback model fixture, and synthetic chats. It does not use a live conversation or consume model credits.