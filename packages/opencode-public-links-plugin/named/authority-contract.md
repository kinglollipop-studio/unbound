# Named Worker authority contract

This is an opt-in local draft. It does not configure Access, install either
Worker, grant API permissions, or serve through the existing public Worker.

## Deployment boundary

| Entrypoint | Bindings and ingress |
| --- | --- |
| `authority-worker.mjs` default | Dedicated configured HTTPS owner hostname only. Restrict it at ingress to the owner network or a dedicated service-auth policy; the Worker also checks `NAMED_OWNER_BEARER`. Make the bearer available on the producer host and this Worker only. Never serve the visitor or public artifacts on this hostname. |
| `authority-worker.mjs` `NamedShareAuthority` | SQLite Durable Object (`NAMED_SHARES` namespace, SQLite class migration). Exactly one live ledger/writer for this account/app/policy. The persistent target pin prevents changing live accounts, apps, policies, audiences, visitor Workers or bootstrap owners on the same registry. |
| `authority-worker.mjs` `NamedVisitorAuthority` | Private Worker service entrypoint, with only `status`, `document`, and `comment`. Bind to it from the named visitor Worker only, as `NAMED_VISITOR_AUTHORITY`. Do not bind the visitor to the default owner entrypoint or the DO namespace. |
| `visitor-worker.mjs` default | Exact `NAMED_VISITOR_ORIGIN`, only its dedicated custom hostname. Protect **all traffic** at the Worker level (Access app destination `type: "worker"` with the pinned Worker ID, not `public` or `preview_worker`). No Static Assets binding, workers.dev, preview URL, cache rule, or extra domains. These are deployment conditions, not changes made by this draft. |

Pin `NAMED_OWNER_ORIGIN`, `NAMED_VISITOR_ORIGIN`, and `NAMED_ACCESS_AUDIENCE`
as appropriate to each Worker. The visitor gets its own stable, random
`NAMED_WORKSPACE_KEY` secret, not an owner or Cloudflare credential. It reads
the email and exact audience from Cloudflare's direct
[`ctx.access`](https://developers.cloudflare.com/workers/configuration/cloudflare-access/#read-authenticated-user-identity-with-ctxaccess),
not a header or cookie supplied by the caller. `ctx.access` does not cross the
service binding; only the verified identity is sent to the visitor entrypoint.
The shell gets per-artifact pseudonyms, not the email or owner control key.
Re-invited people also need a strictly newer login timestamp from the verified
Access user identity. The application token's issuance or refresh time is
not a fresh login.

The authority also pins `NAMED_ACCESS_ACCOUNT`, `NAMED_ACCESS_APP`,
`NAMED_ACCESS_POLICY`, `NAMED_ACCESS_POLICY_NAME`, `NAMED_VISITOR_WORKER_ID`,
`NAMED_ACCESS_OTP_ID`, and `NAMED_BOOTSTRAP_EMAIL`. Confirm the pinned identity provider is One-time PIN
and is the only configured provider. The Worker checks that exact ID, that the App Launcher stays hidden,
and that the authorization cookie is HTTP-only. Keep Cloudflare API credentials in authority
Worker secrets; do not share them with the visitor, owner producer, or
OpenCode options. Keep the configuration free of real credentials and addresses.

## Owner and visitor requests

Owner requests use `Authorization: Bearer …` and return `private, no-store`.
`/shares/:id` uses the producer-derived opaque artifact key, not the visitor
handle. No GET creates a record or returns HTML bytes.

- `GET /access/preflight` verifies the pinned whole-Worker Access app and
  both read-only policy endpoints using the deployed runtime credentials.
  It returns `{ready:true}` only with an exact bootstrap-only policy. It is
  unavailable to visitors and never returns members or upstream errors.
- `GET /shares/:id`: 404 if missing, otherwise `{share}`.
- `PUT /shares/:id/release`: raw, final packed and bridged UTF‑8 HTML (maximum
  1,500,000 bytes). Send `X-Unbound-Release` (opaque UUID), `If-None-Match: *`
  for first publication or a single quoted `If-Match` with the current version.
  Optional: `X-Unbound-Entry` (`encodeURIComponent(entry)`, defaults to
  `index.html`); `X-Unbound-Allow-Comments: true|false`; `X-Unbound-Publish-Version`
  (an independently verified, positive source version integer, if known);
  `X-Unbound-Restore-Recipients: true` only when switching back from Anyone with the link.
  Returns 201 on first
  publication and 200 on replacement or restoration. A conflict returns 409
  with the authoritative snapshot when there is one. No release UUID can be
  used twice for an artifact.
- `POST /shares/:id/manage`: JSON `expectedVersion` and `operation`. `invite`
  takes `email` and optional `role` (default `view`); `role`/`remove` take
  `email` and the exact existing `scope`, with `role` also taking the new role;
  `comments` takes `allowComments`; `stop` accepts `retainRecipients: true` only
  for the deliberate switch to Anyone with the link. It stores the list as
  inactive preferences, not grants. Ordinary Stop forgets those preferences.
  A pending invitation returns 202; a 41st distinct reservation returns 429.
  The same address can reuse its held reservation with a fresh grant, unless
  a previous seat edit is still unresolved. Stale versions/scopes fail
  without changing anything.
- `GET /shares/:id/restore` checks only whether the stopped generation's
  inactive recipients fit the 40-recipient ledger and have no unresolved
  seat edit. It returns `{ready:true}` or a conflict; it does not reserve seats
  or open a link. Publication repeats the checks transactionally before
  recreating grants with new scopes.
- `GET /shares/:id/comments`: `{comments:[{id,generation,email,at,message,
  release,entry,anchor?,publishVersion?,state}], nextBefore?}`. The exact verified
  author, published source version (if supplied), entry, and release are stored
  when posted. `id` is a stable, server-assigned decimal string, not the
  visitor's idempotency key. The newest 100 are returned in chronological order;
  request `?before=<nextBefore>` for older pages, including stopped generations.
- `GET /shares/:id/comments/:commentID` returns `{comment}` for the exact inbox row.
  `PATCH /shares/:id/comments` takes `{id,publicationID,release,expectedState,state}`
  and returns `{comment}`. `publicationID` is the comment's `generation`;
  the release and old `expectedState` must match the row. A mismatch returns 409,
  an unknown comment under this share returns 404, and an unchanged state with
  the current compare produces no event. States are `open` and `done`;
  legacy comments default to `open`. Legacy version is unknown, not inferred.
- `GET /seats/held` returns `{seats:[{email,token}]}` only for owner review.
  `POST /seats/release` accepts the exact `{email,token,confirmed:true}` only
  after the owner has manually confirmed the seat is free. It also requires
  a fresh read of the pinned policy with the address absent, no active grant
  and no unresolved write. It never edits a Cloudflare user or seat.

`share` includes `{id,generation,version,release,entry,publishVersion?,stopped,allowComments,
recipients:[{email,role,scope,state}]}` and a `url` only when open. `generation`
is the random public handle. Stop revokes all grants and removes the document
immediately. Republishing against the current stopped version generates a new
handle with comments off and no grants by default; the old URL can never reopen.
A deliberate switch back can restore the remembered roles, subject to the same
policy confirmation and seat treatment as new invitations. A user's
browser workspace key stays stable for the same person/artifact.

On stock OpenCode, the authenticated `unbound.named-links` RPC maps the
generation to `namedLinkState.share.id`, and the immutable release to
`share.release`. The exact confirmed publishing receipt can add
`share.sourceUpdatedAt`, `share.sourceDigest` (the digest of the complete
original artifact reviewed for publishing, not the packed document), and
optionally its independently verified `share.sourceVersion`. These fields
do not track later source edits. A legacy or unverified receipt omits the
source witness. A stopped share returns only `stoppedVersion`. The owner
inbox uses the public DTO plus `verifiedEmail` and `state`; `publicationID`
is the generation and an optional numeric `version` comes from the verified
publishing receipt. `resolveVisitorCommentDestination` verifies the exact
comment and release, then checks that the original native author still reaches
the pinned topmost chat by OpenCode's parent links. Those links can cross native
projects (for example, a project-folder chat and its worker in a repository
worktree). Moving a session does not change its ancestry. The owner RPC returns
the verified root and author for the app's internal check; neither an unrelated
chat in the same project nor a broken chain is a destination. An older public
receipt can resolve only if it already pins a root and the native author still
reaches that root; update that link to establish a full new receipt. Listing
comments or stopping a confirmed publication does not depend on chat ancestry.
`setVisitorCommentState`
requires the expected row state, generation and release. Both new comments
and changes emit `visitorCommentsChanged` with only `{artifactID}`.

Visitor routes are `GET|HEAD /s/:generation/`, `GET|HEAD
/s/:generation/document/:release`, `GET|HEAD /s/:generation/__unbound/status`,
`POST /s/:generation/__unbound/comment`, and
`POST /s/:generation/__unbound/comment-write`. No query or asset aliases.
Status returns `{release,viewer,scope,allowComments,csrf?,commentWrites:2}`.
The authority status is the source of `commentWrites:2` for an actual writer;
an older reader authority omits it. The visitor status forwards only positive
v2, and the comment-write route refuses with an unmarked 404 before attempting
a writer whose status lacks v2 or that has no write method. Authentication and
CSRF gates are unchanged. Comment posts
carry `X-Unbound-CSRF`, same-origin `Origin`, and JSON `{text,idempotencyKey,
release,scope,anchor?}`. Author writes use the same CSRF, same-origin Origin,
body limit and current live verified grant for explicit
`{operation,operationID,receipt,release,scope,...}` create, edit and delete
operations. The browser generates a 32-byte receipt before create; only its
SHA-256 hash and a canonical operation fingerprint are stored. Creation
requires the current live release. Edit and delete require the same current
verified grant, email and scope and the comment's original generation even
after the owner publishes a new release; the wire `release` participates only
in the mutation's idempotency fingerprint and neither gates the mutation nor
rewrites the comment's original release, placement, entry or version. Edit and
delete require the matching receipt and `expectedRevision`, atomically
increment a
revision, scrub a deleted comment's text and anchor, and append only status
feedback (no new alert). Disabled comments, Stop or removal still block a
write; wrong receipts and missing comments share one 404. An authoritative
mutation 404 carries `X-Unbound-Comment-Write: 2`; router missing,
old-authority fallback and grant-status 404s are unmarked. For an authorized
live row, a stale delete revision returns 409 `{revision: current}` after the
same grant and receipt checks, with no guest text and no revision disclosure
on failed checks; edits keep a generic 409 and compare-and-swap is unchanged.
Rate limits and exact-retry deduplication are unchanged. Creation quotas stay
unchanged (30/hour per verified email and 1000 lifetime rows per share, the
latter gating creation only). Accepted edits and deletes share a durable
rolling 30/hour mutation budget per verified email, charged transactionally
only for an accepted new revision; exact idempotent retries and refusals are
not charged. Expired charges are pruned in the transaction and kept in the
additive `named_comment_mutations` table with no migration or backfill; older
readers ignore it. Legacy rows are never backfilled and tombstones remain
readable by the older reader schema. A duplicate create whose stored receipt
is absent, wrong or from another generation returns the same generic 404 as
an unknown mutation, including a legacy-row key collision; only a proven
receipt with a changed fingerprint returns 409. The grant scope is the opaque
same-origin
synchronizer token and is independently checked against the live grant; role,
global comments, creation release, idempotency and pin are all checked in one
SQLite transaction. No CSRF token is available in the sandboxed document.
An unauthenticated request is 401, absent or permanently removed is 404,
and a still-pending or unconfirmed grant is 503. An old login on a new
invitation gets 401 for the page and document, or 410 for status and comments
so an open older tab closes instead of attaching to the new grant. No
subsequent requests return the page's bytes until a fresh sign-in. The
top-level 401 offers a link to sign out at `/cdn-cgi/access/logout` on the same
host, with a private-browser fallback. It never signs out automatically.
Already delivered bytes cannot be recalled.

### Private feedback delivery

Use the same exact owner HTTPS hostname and Bearer for all feedback operations.
`GET /feedback/watch` upgrades to a read-only hibernating WebSocket. It sends
only the literal text `changed` on connection and after a committed new comment
or real state change. No text, pin, email or identifier is sent on the socket.
Do not configure Worker-level Access on the owner Worker if it blocks WebSocket
upgrades; restrict the owner ingress separately (for example, an owner network
ACL or hostname-level service authentication compatible with WebSockets).
The visitor Worker still requires the separate whole-Worker Access policy.

- `GET /feedback/feed?after=<decimal string>` returns `{after,events}`.
  Omit the cursor to use the persisted checkpoint. Each page has up to 100
  events, ordered across every named artifact. An event is
  `{id,kind,commentID,shareID,generation,release}`. `id` is the event cursor;
  `commentID` is the owner inbox ID. `shareID` is the opaque owner record key;
  map it and the release to the locally verified publication receipt. The
  `created` event can alert; a `status` event only refreshes inbox state.
- `POST /feedback/ack` takes `{id}` and returns `{after}`. Advance only after
  durably queuing the ordered events through that ID. The checkpoint never
  moves backwards. Legacy rows enter replay once, in comment order.
- `POST /feedback/claim` takes `{id,release,bucket}` with the exact created
  event's release and a 64-character lowercase hex producer channel bucket.
  Returns `{claimed}`. Like public feedback, a claim is permanent, even if
  throttled (two minutes per bucket) or if the caller loses the response. This
  is at-most-once push, not a guarantee that a push is sent after a crash.

## Access and account seat changes

Cloudflare's [policy documentation](https://developers.cloudflare.com/cloudflare-one/access-controls/policies/#cloudflare-access-rule-types)
requires at least one Include rule; the reusable-policy OpenAPI requires
`include` without an array minimum. Do not depend on empty `include`. The
dedicated policy's baseline is one fixed bootstrap owner email and no
exclude; there is no wildcard, domain or generic OTP selector. `require` and
other known settings are preserved. The verified bootstrap owner has view-only access while the share is open, without a recipient grant or
ledger entry. The owner is never looked up or sent to the seat endpoint. Reserve
account headroom for at most one bootstrap principal in addition to the
ledger's 40 distinct recipients, which includes pending additions/removals.

All API paths below begin `/client/v4/accounts/{account_id}/access`. These
are published groups, not verified live token capabilities. The `Individual
Access …` groups appear in the endpoint OpenAPI, but are individual-resource
roles, not groups to assume can be selected in a custom token. The published
[API token permissions catalog](https://developers.cloudflare.com/fundamentals/api/reference/permissions/)
lists the corresponding account token labels below (some screens use
Edit for Write). Verify selectable groups for the approved account/operator
before rollout; do not broaden them as a fallback.

| Runtime token group | Why it is needed | Scope and limits |
| --- | --- | --- |
| `Access: Apps Read` (`NAMED_ACCESS_APP_READ_TOKEN`) | Reads `GET /apps/:app` to verify that the expected email sign-in protects the entire visitor Worker. | Read only, not app creation, edits, or session revocation; prefer `Individual Access App Read` for that one app only if it is actually available for this token. |
| `Access: Policies Write` (`NAMED_ACCESS_POLICY_ADMIN_TOKEN`) | Reads the app's attached policies and the dedicated reusable policy, then updates its exact invite list and reads it back. | If account-scoped, the credential can read, create, edit or delete other Access policies in that account even though this Worker only reads and updates the pinned policy. Prefer `Individual Access Policy Admin` for that one policy only if available. No separate `Access: Policies Read` is needed. |
| `Access: Users Read` (`NAMED_ACCESS_USERS_READ_TOKEN`, seat cleanup only) | Reads `GET /users?email=…` to confirm the exact account seat before and after removal. | Account-scoped read access, including other Zero Trust user details and session records; cannot edit users or release seats. |
| `Zero Trust: Seats Write` (`NAMED_ACCESS_SEATS_WRITE_TOKEN`, seat cleanup only) | Sends `PATCH /seats` for the one independently proven seat, with both flags false. | Account-wide seat changes can affect other Access or Gateway users and billable usage. The API also lists this group for editing a Zero Trust user's display name; this Worker never calls that endpoint. |

These are separate account-limited API tokens, stored only as secret bindings
on the authority Worker. Do not grant Workers, DNS, site/content, organization
or identity-provider admin, general billing admin, session-revocation, or token
management access. Tokens do not authenticate as a visitor or grant access to
Unbound chats. `Access: Apps Read` and `Access: Policies Write` are the only
runtime groups needed for invitations and grant removal. Do not add seat
permissions until the independent cleanup proof exists. Reading available
token groups is itself an admin operation; a refusal does not justify widening
any runtime token.

Access readback must match the entire known set or its journaled target.
Unknown edits block reconciliation rather than being overwritten; after
detected drift or failed confirmation recipients close. Each visitor request
still requires fresh Access context and the live SQLite grant. The policy
confirmation lease is stored in SQLite and is at most 120 seconds; it
survives eviction or restart, and a failed check clears it. The draft code
rechecks using a Durable Object alarm; no
live job or alarm was installed. This API provides no conditional PUT: designate
one writer and prevent other policy edits during mutations. A response lost
after PUT or PATCH leaves a durable journal. A PUT already applied is
confirmed only by its exact readback. During quarantine, a fresh exact
readback of the last confirmed list renews that list's lease without activating
a pending address or permitting another policy write. Every request still
checks today's local grants. After at least five minutes, recompute the
current desired set and check again before writing it. A late write that
matches a remembered exact superseded target can be repaired; unrelated drift
is not overwritten. If all 32 superseded entries remain unresolved, the
ledger keeps them and refuses another uncertain retry. This delay and
history are not a Cloudflare guarantee about how late a prior write can land.
Never repeat an uncertain seat PATCH. Ambiguous cases retain their reservations.

The users endpoint cannot prove sole named use. Account seat PATCH is
account-wide. Cleanup additionally requires a separately operated,
independently authorized `NAMED_SEAT_REVIEW` service binding, never caller
data. It receives `POST https://named-seat-review.invalid/verify` with the exact
account, app, policy, Worker, bootstrap owner, audience, domain, address,
reservation time, observation time, observed state and seat UID. It must echo
those facts and attest a pre-invite `baselineAt` with
`baselineAccessSeat:false, baselineGatewaySeat:false`, as well as
`soleNamedUse:true, noOtherAccessOrGatewayUse:true, noLateAuthentication:true`
and fresh `checkedAt`/`expiresAt` timestamps in epoch milliseconds.
Real review needs evidence covering other Access entitlements and use,
App Launcher, Gateway/WARP/device enrollment, and delayed authentication.
There is no atomic provider guard that can replace that review or operational
isolation. Cloudflare [counts seats across the organization and can seat a
user again when they authenticate](https://developers.cloudflare.com/cloudflare-one/team-and-resources/users/seat-management/).
The [OTP audit log does not show a requested code until someone submits it](https://developers.cloudflare.com/cloudflare-one/integrations/identity-providers/one-time-pin/);
quiet logs cannot attest there is no pending sign-in. No supported source
has been verified for both exclusive use and no late authentication in this
account. Leave `NAMED_SEAT_REVIEW` and seat-write credentials unconfigured
until that changes. Without proof, removal closes local access and removes
the Access rule, but the slot stays held. The same address can reuse that
slot after policy reconciliation with a new grant and fresh sign-in. Freeing
a place by hand does not erase the login-denial history. A missing, changed
or Gateway seat never justifies PATCH or releases an in-flight ambiguous
seat reservation.
