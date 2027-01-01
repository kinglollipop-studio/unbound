# Public links

## Accounts and setup

This optional server-side plugin needs a Cloudflare account and a Workers API token. For basic public links, make a token with **Workers Scripts: Edit** and save `{"accountId":"…","apiToken":"…"}` in a mode-600 file named by the `keyFile` option. The account must have a `workers.dev` subdomain; visitors see that subdomain in each link. For a custom domain on the same account, add **Workers Routes: Edit**, add a proxied wildcard DNS record (`AAAA * 100::`), and include `"domain"` and `"zoneId"` in the key file. The optional guarded-comments and named-sharing modes need extra Cloudflare resources (a control Worker and SQLite Durable Object, optionally a stable Worker, and a Cloudflare Access app/policy with One-time PIN plus separate runtime tokens); their settings, secrets, and email pins are supplied in the key/sidecar files and Worker environment, with `example.com` placeholders in the examples here. No account-specific IDs, domains, worker names, or tokens are built into the package.

Lets the app's **Create public link** put an artifact on Cloudflare Workers as static files.
`cloudflare.ts` is adapted from OpenCode's provider in its
[2.6.7 release](https://github.com/anomalyco/opencode/tree/e78283a2217c8c7501c5b45a4687ab1781f8e8c2/packages/plugins/cloudflare-artifacts)
(MIT, `LICENSE-opencode`; SHA-256 `ccfbce67f569ee8bf89312a6e7e352bff7a8cdb55077e10efb6711d0bb34ba71`).
`index.ts` limits it to static pages and reads the key from a private file.

## Install

1. Make a Cloudflare API token with one permission, **Workers Scripts: Edit**. The account needs a workers.dev name, and visitors see that name in every link.
   To use a domain of yours instead, it has to be on the same account. Give the token **Workers Routes: Edit** for that domain too,
   and add one proxied DNS record, `AAAA * 100::`. Each page then gets `page-<id>.<domain>` and has no workers.dev address. Names that exist already keep working.
2. Save `{"accountId": "…", "apiToken": "…"}`, and with a domain also `"domain"` and `"zoneId"`, in a file only OpenCode's user can read (mode 600).
3. Add the plugin and, after `* allow`, the rule that makes an agent ask first:

```jsonc
"plugins": [{ "package": "file:///path/to/opencode-public-links-plugin", "options": { "keyFile": "/path/to/key.json" } }],
"permissions": [
  { "action": "*", "resource": "*", "effect": "allow" },
  { "action": "artifact_publish", "resource": "*:public", "effect": "ask" }
]
```

The app's button doesn't raise that question, because the owner pressed it.
When an agent deletes an artifact, the public page the app made from it is taken down too, and the agent is told if that failed.
Taking a legacy link down deletes its Worker. Other Workers in the account are left alone.
Without the key file the plugin does nothing, and the app says that public links aren't set up.

Pages are served in a browser sandbox without an origin, so their scripts can't use cookies or sign-ins of other sites on the domain. They keep no data between visits. The app gives each HTML page rules against loading from elsewhere; drawings (SVG) get theirs with the page's headers.

The page and the files it mentions go online. A unique filename still matches
as text or percent-encoded text, and a unique stem matches in quotes. Exact
paths also resolve, including percent escapes, after other files have been
removed from the copy. If files share a filename or quoted stem, spell out the
intended path: bare names are relative to the mentioning file or entry page;
paths with folders may also be bundle-root-relative. A leading slash chooses
the bundle root. A quoted
path is one mention; its query and fragment do not name other files. A quoted
`style` attribute in an opening tag contributes its literal CSS `url(...)`
arguments, not comments or other strings. Otherwise, a quoted value assigned
to `style` is an ordinary mention. An ambiguous mention cannot add files,
and publishing stops if it could still select an otherwise unselected file.

## Guarded public links (local verification only)

Without opt-in, new links still use the original provider, and the private feedback RPCs are absent. Existing
unguarded publications keep their addresses and delete-only behavior. They do not acquire comment settings.

The original route-per-release fixture uses a fixed control Worker and two guarded hostnames per page under the approved domain. Use the stable routing opt-in below for a new rollout.
`wrangler.public-links.example.toml` describes the control Worker and its SQLite migration; it is not installed by
the plugin. The owner endpoint needs a separate randomly generated bearer secret (`OWNER_TOKEN`); the viewer
uses only a private Worker service binding. In the existing protected key file, the opt-in shape is:

```json
{
  "guarded": {
    "controlOrigin": "https://feedback-control.example.com",
    "controlWorker": "example-public-link-control",
    "authorityID": "<unique UUID for this control authority, stable across token rotation>",
    "controlToken": "<secret also configured as OWNER_TOKEN>",
    "openCodeOrigin": "http://127.0.0.1:4096"
  }
}
```

It requires the existing `accountId`, `apiToken`, `domain`, and `zoneId`, and OpenCode's existing authenticated
loopback listener. The OpenCode password stays in the loopback request; it is not sent to Cloudflare or a browser.
With opt-in, an authenticated owner must prepare a review intent for the current source digest, optional verified
Make revision, and exact transformed bundle digest. The intent supplies a unique native entry prefix. The stock
native record commits its entry and provider receipt together; a new timestamp, URL, or copy marker alone is not
a commitment. Old clients may still update their legacy links but cannot create new guarded copies without an
intent. The opt-in plugin does not register a legacy provider in a workspace.
For a guarded update, `preparePublicLink` also takes `expectedPublicationEntry`, the complete native entry of
the release the owner saw. The intent binds that entry to the active receipt and the authority's compare-and-set.
A stale update is rejected rather than overwriting a newer release or creating another link. Legacy updates
continue through the old provider without this field.

In the original route-per-release fixture, new releases stage their own content Worker closed. The old public shell and release are not overwritten:
the stable shell follows SQLite's active release only once promotion can prove the new native commitment. An
aborted or expired stage cannot promote, and cannot delete a concurrently promoted release. A failed stage
leaves the previous public release in place. Reverting an already committed release requires reviewing and
publishing the older source again; the edge does not silently show a revision other than the native record.
An updated link needs its original shell Worker and one active content Worker, plus a temporary Worker while
staging. Capacity and live route behavior must be checked before a pilot, not by opening a paid plan.

The upload lease is 120 seconds. Only the latest reservation can be sealed within that window, after the asset
and route journal is durable. A sealed candidate can still recover after restart if exact native proof exists;
expiry without a seal, discard, supersession, and Stop cannot grant access. If native never confirms the
candidate before reconciliation discards it, the previous public release stays live. If OpenCode nevertheless
commits that discarded candidate later, settings do not claim it is the public release. Use Stop and an explicit
reviewed re-share if a new link is wanted. Recovery reads in the project saved in the journal, even if the
server's startup directory has artifacts disabled. The journal starts before provider upload and records the
script name and returned route IDs as immutable snapshots. Cleanup acknowledges just the snapshots it used;
a route receipt that arrives during cleanup stays queued. A lost route-creation response can leave an untracked route: it cannot serve the
candidate through the gate, and an approved rollout needs an operator cleanup check for that case.

**Stop sharing** commits in SQLite before route/Worker cleanup. A new link gets a new generation and hostnames;
bytes already rendered or downloaded can't be recalled. `shareSettings` returns `active`, `closed`, or `legacy`
alongside `allowComments`; a committed stop stays distinguishable if cleanup fails. Old plugin versions don't
understand guarded receipts: close those links before downgrading.

Visitors can only submit comments when the owner turns them on for that link. Feedback stays after Stop and is
stored in Cloudflare without a verified name. The app lists it through authenticated OpenCode RPC; the visitor
cannot read it. Pins refer to one viewport and one release, not a lasting location in the document.
One outbound authenticated hibernating WebSocket per authority signals changes without carrying comment text.
The server replays ordered IDs into an authority-scoped local inbox after reconnect. There is no periodic
edge poll; a reconnect or new commit wakes replay in batches of up to 100. The authority advances a monotonic
cursor only after the batch is durable in the inbox. One authority is for one OpenCode server and its durable
plugin storage, not independent homes sharing a token. Publication recovery, replay, and delivery run in
separate lanes. An unreachable destination can retry independently for up to seven days. The owner can
still read the stored comment by RPC.

The verified publish-time chat is the only native alert and feedback draft destination. Resolve it with
`resolveVisitorCommentDestination` at draft time; its optional `sessionID` is absent if the exact comment
or session can no longer be verified. Do not use a current or fallback chat. Chat IDs stay on the paired server.
An alert's `data.kind` is `unbound.public-links.visitor.v1`. On a tap, send its whole ID and chat ID to
`resolveVisitorAlert`. For seven days it names that verified chat and the artifact, and reads the exact comment
again; only identities are kept. The comment is absent when it can't be read.
A durable SQLite claim precedes native push so an
ambiguous send is not submitted again. This is **at-most-once submission**, not exactly-once device delivery:
a crash after the claim may lose the alert. The comment remains. Alerts show the artifact and verified main
project, with a short plain-text preview prefixed by `Guest` when the exact comment can be read. They are
limited to one every two minutes per chat and still use OpenCode's native settings and push hooks.
No model or chat prompt runs. Guarded reads still check SQLite on every new request, so the free-plan quota and
production controls are separate rollout gates; a control outage fails closed.

Use a fresh control Worker/SQLite namespace and a new authority ID for the first pilot. The example
migration creates the SQLite class; its tables are created by the Worker. This draft does not migrate
earlier draft journals, cursors, or experimental guarded publications. Existing legacy links are not
moved. Do not repoint a populated or older control namespace without a separately reviewed migration.

### Stable routing opt-in

To use a separate stable authority file without changing `keyFile`, add `guardedFile`
and `openCodeOrigin` to the same plugin's options. Use an absolute path to an owner-only
regular file (mode 600, owned by the OpenCode user, not a symlink). Its entire JSON
object holds `stable: true`, `controlOrigin`, `authorityID`, and `controlToken`. For
`controlOrigin` use `https://owner-unbound-share.<domain>`. `openCodeOrigin` is the
existing authenticated numeric HTTP loopback address and explicit port, for example
`http://127.0.0.1:4096`. Do not put credentials in plugin options. Keep the account
credentials in `keyFile`; do not also put `guarded` there when using `guardedFile`.
Invalid sidecar options disable public publishing rather than switching to legacy.
Existing profiles using embedded `guarded.stable: true` still work.

The plugin never creates,
changes, or deletes a Cloudflare route or Worker for a stable link. It stages only
reviewed files as data in the `PublicLinks` SQLite Durable Object. New releases
activate after stock OpenCode commits the exact reviewed copy. Stop closes that
generation in SQLite before retryable payload cleanup. All new file requests check
the active release, including conditional GETs and HEADs; there is no alternate
public asset endpoint or cache fallback. An already loaded or downloaded copy is
outside Stop's reach.

Deploy separately from the plugin. `wrangler.stable-public-links.example.toml` shows one
ordinary Worker running `stable-router.mjs` and its local modules, Workers Dev, preview
URLs and Worker caching disabled, `SHARE_DOMAIN` set to
the existing zone name, one `LINKS` binding to the `PublicLinks` SQLite class, and
a fresh `OWNER_TOKEN` secret. Attach one fail-closed `*unbound-share.<domain>/*` Workers Route.
Reserve **all hostnames matched by that suffix**, not just the three shapes accepted
by the router. Verify no existing hostnames or route patterns overlap it; otherwise
do not attach it. Do not use a parent-zone catch-all. The existing proxied wildcard
DNS record supplies the first-level names; no new DNS record or certificate per link
is needed. Verify that zone rules do not override cache/headers on this suffix and that
Images URL transformations and flows cannot cache derivatives of its content. The
router declines the documented `Via: image-resizing` subrequest as a second check.
Use a new authority ID and an empty namespace; do not repoint old guarded
links. Existing unguarded links, their exact routes, and their URLs stay as they are.

The shell and each content release have different random first-level hostnames.
This preserves root-relative references without making two artifacts share a content
origin. Sandboxed pages may load only resources from their own content hostname
(plus local data/blob resources where the policy permits). Approved bundles are
bounded to 1,000 files, 25 MiB per file and 64 MiB total, stored in 512 KiB chunks.
The authority reserves at most 256 MiB and 16,000 files for public payloads (including
staged releases); cleanup frees that capacity without deleting private comments.
An inactive candidate or retired payload is not a public asset. Closed and unknown
links return an uncached “This page is no longer shared.” response rather than
Cloudflare's missing-origin page. A storage or runtime limit does not bypass the
gate. A Free Workers daily request cap returns Cloudflare error 1027; Durable Object
limits can prevent reads or writes until reset at 00:00 UTC. An interruption may prevent
updates or confirmation of a Stop. Do not enable
the guard for the older installed Apple client before it supports the Prepare step.

## Local checks

- `node --test domain.test.mjs guarded-file.test.mjs guarded.test.mjs review-fixes.test.mjs recovery-lanes.test.mjs stable-publisher.test.mjs` on Node 22.18 or later.
- `PUBLIC_LINK_TEST_DEPS=/path/to/node_modules node --test --test-concurrency=1 public-worker.test.mjs stable-router.test.mjs stable-assets.test.mjs stable-publisher.test.mjs`
  with Miniflare 5.20261217.1, Playwright Core 1.66.1 and Chromium. Set `CHROME` to use an alternate Chromium binary.
- `python3 -IB test_delete_2_6_7.py /path/to/opencode` and
  `python3 -IB test_guarded_2_6_7.py /path/to/opencode` with the stock Linux x86-64 2.6.7 binary.
  The guarded fixture uses an isolated home, a loopback OpenCode process and a synthetic control transport.
  Run it again with `--scoped-recovery` to interrupt a sealed first share before the native commit while
  artifacts are enabled in the project and disabled in the server's startup directory.
