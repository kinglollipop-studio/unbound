# Named artifact renderer and offline packer

## Accounts and setup

This optional server-side extension needs a Cloudflare account with the named owner and visitor Workers deployed, two exact HTTPS hostnames, a Cloudflare Access application and reusable policy (One-time PIN) protecting the visitor Worker, and separate bearer/API secrets (`NAMED_OWNER_BEARER`, `NAMED_WORKSPACE_KEY`, `NAMED_ACCESS_APP_READ_TOKEN`, `NAMED_ACCESS_POLICY_ADMIN_TOKEN`). The owner sidecar `namedFile` holds only `ownerOrigin`, `visitorOrigin`, `ownerToken`, and `authorityID`; all account, zone, worker, Access app/policy/OTP IDs, audience, and bootstrap email are operator input in `deployment/preflight.mjs` and are not shipped in the package. The producer's Node dependencies are pinned in this folder's `package-lock.json`. The public-links Cloudflare account/token is kept in the parent plugin's `keyFile`; no account values are built in. See `deployment/README.md` and `authority-contract.md` for the full deployment account and secret list.

These modules are separate from the public link viewer. Import `pack.mjs` only on the producer after named sharing is enabled, not in the Worker or on the public path. The visitor shell uses `workspace.mjs` for saved work and shares `../guest-composer.mjs` with public links.

## Producer and packaging

`await packNamed(entry, files)` takes a relative HTML entry and a plain path-to-`Buffer`/`Uint8Array` object. The producer must verify the owner's exact review digest over the entire stock snapshot and pass those same bytes and entry. Do not pass public copy metadata or discover additional files to satisfy missing references. The packer only uses the supplied snapshot and includes only referenced contents. It returns packed UTF-8 HTML or throws a safe reason without an input path, source excerpt, or underlying exception. The packed and bridge-injected documents must fit within 1,500,000 bytes. Packing is not approval.

The private nested package pins the exact producer dependencies: parse5 8.1.1 (including its start-tag parser hook, which needs rechecking on upgrades), Acorn 8.19.2, css-tree 3.2.1, and esbuild 0.28.2 with the matching native binary for the producer's platform. Install under `named/` for local checks. Use the checked-in lockfile to install them only for the producer; the Worker must not import a parser or esbuild. Do not add them to the public runtime. Local verification used Node 22.24.0 and the cached packages.

## Supported inputs and refusals

- UTF-8 HTML with ordinary static markup and local classic scripts/styles, literal relative or root-relative module imports, literal `import()` without options, direct `fetch("path.json")` with default options, and supported local media/font URL references. Local modules still run through the browser's native module linker; the import map is generated solely from the reviewed file graph. No runtime lookup of unapproved files is supplied.
- Unsupported examples include external URLs, missing files, source import maps, nonliteral imports or fetch, script load/error/async/defer attributes, navigation that requires popups or form submission, arbitrary loader elements constructed by script, source CSPs and nested documents. Reserved internal path names, document markers, and slots must not appear in input. Refusal means the producer should ask for a compatible snapshot; it must not strip a feature and publish anyway.
- Ordinary `element.innerHTML = value` uses an inert-document check. Generated HTML can use normal text, controls, SVG shapes, same-page references and self-contained media. If a fragment would need unsupported elements, event attributes or an unpacked resource, the assignment fails without replacing the rendered content. `element.style.cssText = value` accepts ordinary inline CSS under the existing no-loader check. Other markup sinks and known loader/WebRTC references are still refused; named startup removes both peer-connection constructors before authored scripts run.
- `packNamed(entry, files, { allowReviewedRuntimeMarkup: true })` keeps the raw `innerHTML` exception for separately reviewed, exact snapshots. The producer does not use it for ordinary publishing. Neither the syntax checks nor the generated DOM checks replace the iframe sandbox, CSP, or per-request grant checks; they are not a general network-egress guarantee for arbitrary JavaScript.

## Visitor integration

`namedShell(nonce, documentURL, release, { person, scope, share, shareBase })` renders the shell for a verified invite. The authority supplies an exact grant-checked document URL, a nonce-based shell CSP and a document CSP using the same exported `namedSandbox` as the iframe. Serve only exact approved packed bytes through `injectWorkspace(html)`. Do not expose the document on an unguarded path.

The shell reads `/s/<id>/__unbound/status` (`release`, `viewer`, `scope`, `allowComments`, optional `csrf`) and posts to `/s/<id>/__unbound/comment`. The authority must enforce the current session, scope, release, CSRF and permission on every write. A successful workspace save is a local IndexedDB transaction, not a server write; loading a local record still requires the mounted invite to verify. A stale open release can keep using that workspace, but cannot comment.

Run `node --test pack.test.mjs visitor-shell.test.mjs` from this directory. The browser tests (`visitor-browser.test.mjs` and `runtime-dom-browser.test.mjs`) use local authority fixtures; set `NAMED_BROWSER_PLAYWRIGHT` to an installed Playwright module path, and optionally `NAMED_CHROMIUM` to an existing Chromium executable. It runs Chromium and WebKit serially.

## Owner extension (draft, disabled unless explicitly configured)

Build the named package from this source tree, preserving the parent `public-owner.mjs` and
`publish-intent.mjs` dependencies at their existing relative paths. Use this directory’s lockfile for the producer,
not the public provider or Worker. The named extension registers `unbound.named-links` and does not register or
replace a stock public artifact provider. Leave the configured public plugin, routes and version as they are.

For an isolated rehearsal, use a global stock OpenCode plugin entry:

```json
{
  "package": "file:///absolute/path/to/opencode-public-links-plugin/named",
  "options": {
    "namedFile": "/absolute/owner-only/path/named-link-owner.json",
    "openCodeOrigin": "http://127.0.0.1:4096"
  }
}
```

The option is a path, not credentials. Its separate regular file is owned by the OpenCode service user, mode `0600`,
and is not a symlink. It contains only `ownerOrigin`, `visitorOrigin`, `ownerToken`, and `authorityID`. The first two
are distinct exact HTTPS origins. `ownerToken` is a separate randomly generated bearer for the owner ingress, not an
Access login or Cloudflare API token. `authorityID` is a UUID assigned to this named install and never changed for
an existing authority, even during a token rotation. The private OpenCode Basic credential goes only to the fixed
authenticated numeric loopback address in `openCodeOrigin`, not to either Worker or a browser. Neither credential
belongs in project settings, a shell environment variable for user command execution, a log, or the package.

Run `python3 -IB test_named_2_6_7.py /path/to/verified/stock/opencode` for the isolated stock producer fixture.
It uses a temporary native location, authenticated loopback and an HTTPS owner fixture. No real credentials,
routes or emails are used. The verified source is read independently from stock and hashed across the full snapshot;
the control request sends only packed HTML, exact entry and a generation precondition, with no public fallback.

For removal or rollback, first confirm every named link is closed and no policy/seat cleanup is unresolved.
Removing the plugin entry alone does not close a Worker-hosted link. If the installed app does not understand
named links, do not enable this extension on that server. Native Apple Delete must close the named link first;
the extension also observes the completed built-in artifact delete tool. Generic direct API clients should use Stop
before deleting a source; stock OpenCode does not provide a durable per-artifact HTTP deletion hook here.
