# Named feedback runtime

The owner plugin installs one private watcher per configured `authorityID`.
`namedFeedbackTransport(settings)` uses the exact owner HTTPS/WSS origin and
owner bearer, not the visitor host. An open socket or a literal `changed`
message wakes ordered replay; the socket does not supply a route or comment.
The app refresh hint is `unbound.named-links` → `visitorCommentsChanged`
with just `{artifactID}`.

## Producer and RPC hooks

1. Await `recordRelease({artifactID, shareKey, release, entry,
   sourceSessionID, sourceVersion?})` after the exact source review and before
   the authority publish. `sourceVersion` is a verified native numbered
   revision; the optional `sourceUpdatedAt` is the reviewed native update
   timestamp, not a display version. The runtime independently verifies the
   source location, alias, artifact, entry and exact native publishing
   session. It separately verifies and records that session's main chat by
   following the stock parent chain within the same verified project,
   including linked worktrees. Each location is checked by stock OpenCode.
   The catch-all non-Git project is not proof that different folders belong
   together. The project and main chat stay pinned across later moves. No native
   session, location, or local receipt is sent to the authority.
2. Await `confirmRelease({artifactID, shareKey, release, entry, generation,
   publishVersion?, stopped?})` with the exact verified active authority
   snapshot. If the publish response is uncertain, read that snapshot back
   without retrying the write or guessing the generation; confirm only when
   it matches. A false result is not confirmation. Keep tentative receipts:
   exact authenticated comment readback can later prove the generation even
   after Stop. Do not reassign a receipt to a newer generation.
3. `receiptFor({artifactID, shareKey, release, entry})` returns
   `{sessionID, generation, sourceVersion?}` or `undefined`. The caller
   must first read and validate the exact comment; also compare its
   generation with the returned generation. `sessionID` is the verified
   main chat, not the publishing worker, currently selected chat, or the
   chat on a newer artifact edit.
4. Return `dispose` from the plugin setup for its native lifecycle.

Replay stores only minimal event metadata in the scoped native plugin
store, then acknowledges the feed. It re-reads the exact authority comment
and verifies the local project, source artifact and recorded main chat before
emitting a hint. `status` only emits that hint. A new comment also requests
a durable claim with an opaque random channel bucket. Only a positive claim
can send the native push with the artifact, main project, and a short
plain-text preview prefixed by the verified sender's email. A crash after claiming, a lost claim
response, or throttling can mean no alert; the owner’s comment remains in
the authority inbox. Stop does not clear receipts or discard comments.

An alert's `data.kind` is `unbound.named-links.visitor.v1`. On a tap, the owner app sends its whole ID and
chat ID to `resolveVisitorAlert`. For seven days that names the verified main chat and the artifact, and
reads the exact comment again from the authority. Only identities are kept in the plugin store. The comment
is absent when it can't be read, and nothing is returned when the main chat can't be verified.
