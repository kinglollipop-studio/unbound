# Unbound artifacts plugin for OpenCode 2.6.6 and 2.6.7

This optional package adds the `unbound.make` skill, tells models how to draw in a reply with the `unbound.draw` skill and how to draw a video with the `unbound.animate` skill (which needs Chrome and ffmpeg where OpenCode runs), and records revisions from completed native local artifact tool calls. OpenCode owns the published artifact and serves its files. The plugin archives project files and attaches a receipt without replacing the native tool result. The offline fixture works with both direct tool calls and Code Mode.

## The look

HTML artifacts can receive Unbound's stylesheet from `theme.mjs`; the create and update tools point to the `make-artifacts` skill for design guidance. A page opens with a picture only when it brings one that explains something: `<svg class="painting">`, which `unbound.js` turns into watercolor. No font ships. The files are added before the tool runs, as `unbound.css` and, for a painting, `unbound.js`, and the read tool leaves them out. The styles sit in a CSS layer, so a page's own rules win. A page with `data-look="own"` on its `<html>` tag gets only the colors and the full screen, and an artifact published from a `directory` is left alone. No pre-rendered landscape files are included.

## The designer

`designer.mjs` adds an agent, `designer`, that makes artifacts and mockups, and a tool, `artifact_look`, that checks layout and page errors. It loads the page under the app's own sandbox policy and secure context, answers the same single byte ranges, reports blocked frames, submits, network requests and storage, plus files omitted because they are too large to read back, and notes dialogs, new windows and downloads the app does not show. A worker or designer sees the page on a phone and a wide screen in light and dark; the main conversation receives text only. The check needs Chrome where OpenCode runs; the plugin option `chrome` names it when it isn't in a usual place. Choose the agent's model like any other agent's, in the app or in OpenCode's settings:

```json
{ "agents": { "designer": { "model": "openai/gpt-6.3-astra#high" } } }
```

The effort after `#` matters: in the test of December 25, the same model made far better pages with high effort than with its usual one.


```sh
node --test packages/opencode-artifacts-plugin/theme.test.mjs
node --test packages/opencode-artifacts-plugin/look.test.mjs
```

The second check needs Chrome, like `artifact_look` itself.

## Offline proof

Run on an Apple silicon Mac with Python 3.11 or newer, the signed stock OpenCode 2.6.6 or 2.6.7 executable, and an existing private scratch directory. The runner checks the stock executable's SHA-256 and signature, builds the package twice with normalized metadata, and compares both archives byte for byte. It stages the exact package into disposable OpenCode npm caches. Network access for OpenCode is restricted to the local fixture. No provider credentials are used.

```sh
python3 -IB packages/opencode-artifacts-plugin/test_stock_opencode_2_6_7.py \
  --opencode /path/to/stock-opencode \
  --scratch-dir /path/to/private-scratch \
  --tarball-out /path/to/private-scratch/unbound-opencode-artifacts-0.3.10.tgz
```

The optional output path must be new. The runner writes the tested archive there after all checks pass and prints its SHA-512 integrity and size. The test covers package install, reload, skill discovery, tool receipts, binary and large-file readback, cross-location isolation, tamper refusal, and byte preservation across uninstall and reinstall. It also checks that an existing revision directory is preserved and that a native artifact still succeeds if archive capture is refused.

Run the revision-integrity scenarios against a disposable package build to exercise missing folders, occupied revision paths, project aliases, and overlapping direct and Code Mode updates.

```sh
python3 -IB packages/opencode-artifacts-plugin/test_stock_revision_integrity.py \
  --opencode /path/to/stock-opencode \
  --scratch-dir /path/to/private-scratch
```

The skills have their own check. It builds the package, installs it in stock OpenCode 2.6.7 on Linux or a Mac, and uses only a local scripted model.

```sh
python3 -B packages/opencode-artifacts-plugin/test_draw_skill_2_6_7.py /path/to/stock-opencode-2.6.7
python3 -B packages/opencode-artifacts-plugin/test_designer_2_6_7.py /path/to/stock-opencode-2.6.7 /path/to/chrome
```

On Linux, the stock revision-write check covers retry receipts, binary carry-forward, reloads, and deletes:

```sh
python3 -B packages/opencode-artifacts-plugin/test_stock_write_rpc.py \
  --binary /path/to/stock-opencode-2.6.7 --scratch /path/to/private-scratch
```

## Private file-source proof

The stock plugin declaration accepts `file:/absolute/server/path/package.tgz`. Use the literal absolute server path after `file:`. The fixture also verifies the object form with a `package` field.

```json
{
  "plugins": [
    "file:/path/to/private-packages/0.3.10-<digest>/unbound-opencode-artifacts-0.3.10.tgz"
  ]
}
```

Upload the tested tarball to a versioned path through the stock filesystem API. Read the uploaded bytes back and verify the reported integrity before editing global configuration. Then reload the server configuration and check the runtime plugin source, version, and active status. The native plugin row uses the exact declaration for `source.target`. OpenCode manages its own package cache. To remove the plugin, remove its declaration and reload. The archive file remains available for rollback.

Run the separate cold-cache install proof using the tarball and integrity from the lifecycle run.

```sh
python3 -IB packages/opencode-artifacts-plugin/test_stock_file_install.py \
  --opencode /path/to/stock-opencode \
  --scratch-dir /path/to/private-scratch \
  --tarball /path/to/private-scratch/unbound-opencode-artifacts-0.3.10.tgz \
  --integrity 'sha512-<base64 from the lifecycle proof>'
```

## Revision scope and receipts

- The plugin records files at `Artifacts/Versions/<title> - <10 hex>/Revision N/` with a manifest under the artifact folder. A full artifact ID binds each archive folder. A pre-existing revision is preserved, even if it is empty.
- The `unbound.artifacts` RPC exposes `capabilities`, `listRevisions`, and `getRevision` for the archive's project location. `latestRevision` is the newest captured revision. `latestRevisionVerified` reports whether that archived copy still passes its stored size and digest checks. `getRevision` rejects missing or altered files.
- Plugin storage holds the revision index and deletion state. The plugin refreshes the project manifest when it can verify the archive folder. Missing or occupied archives leave a recorded reason and preserve any existing files.
- Overlapping native updates can leave a `coverageGap` while the previously captured revisions remain readable. A later verified snapshot can resume capture. A readable text baseline is recorded as recovered readback with no authoring mode attributed. When bytes from the intervening state were omitted, capture can resume from a complete directory or a fully inline current artifact. It never copies older omitted bytes across the gap.
- Completed native tool results carry `metadata.unboundArtifact`. The receipt reports `snapshotSaved` and a revision number or capture gap. Code Mode puts those receipts under the outer `execute` result's `metadata.toolCalls` entries. Use native inventory for current artifact state.
- Native `/api/experimental/artifacts` HTTP writes bypass tool hooks. Stock 2.6.6 emits `artifact.updated` for provider setup, with no event observed for local artifact CRUD in the fixture. The plugin emits `rpc.unbound.artifacts.revisionRecorded` for recorded revisions and reported capture gaps.
- The stock plugin API exposes artifact provider registration and reload. The native read tool returns inline UTF-8 files and omitted-file sizes. For a directory bundle with omitted bytes, the plugin requires an absolute source folder inside the project and checks its file inventory against native readback. It verifies the inline content and the size of each omitted file. Those omitted bytes are captured from the local source or a verified prior archive. The fixture independently confirms exact published bytes through the native `/view` route.
- Unreadable omitted bytes on an externally changed artifact and an incomplete prior revision stop further capture. Relative tool paths may start in a session working directory that the plugin cannot query. A relative source with omitted bytes therefore leaves the native artifact available with a capture gap.
- The fixture installs this package in isolated test profiles. The package provides no Office export formats.

## Mockup review

Mockup review is opt-in. In the conversation that created a captured local HTML mockup, the agent calls `artifact_request_review({ id })` after creating or updating it. For alternatives, it includes `options: [{ label, path }]`, using HTML paths from that archive. The agent shows a link to the mockup and immediately asks the stock `question` returned by the tool. Unbound uses the version and native artifact link in that question to open the right review. A newer version has no approval unless the owner approves it separately.

The owner's typed “Looks good” can approve the current version when its exact single-layout review question is the only pending decision in that conversation. It remains the original chat message: the plugin records the approval only after stock OpenCode admits that message and never sends a second prompt. A question, an ambiguous reply, or a reply that doesn't name one of several layouts does not approve a version.

`getReview` returns historical review records and the latest captured revision when capture is current. The latest revision may have no review. `submitReview` accepts decisions only for the exact current reviewed version. It checks the native owning session and archived files, then sends a native owner prompt with a stable ID. A confirmed decision can be revised with its decision ID. Pinned comments retain their text and anchors. Once OpenCode accepts the prompt, the plugin closes its matching review question even if that question arrives after the decision. It leaves other questions alone. Status changes emit `rpc.unbound.artifacts.reviewChanged`. Review status is separate from the project archive.

On success, `submitReview` can return `output.receipt` with `revision`, `updated`, `kind`, optional `choice`, `messageID`, and `superseded`. An exact retry of an admitted decision, including its original expected decision ID, returns that receipt without resending or replacing the current decision. `output.revisions` still shows current status; `getReview` does not return a submit receipt.

If a decision is definitely unsent, `submitReview` returns HTTP 400 with `"_tag": "RpcError"` and top-level `"type": "review_not_admitted"`. The client can let the owner edit or move the unsent feedback. Other errors do not give that guarantee. A matching attempted decision can still be in OpenCode's inbox after the version has changed. An older plugin may also have kept only the latest decision, leaving earlier receipts unavailable.

Test with a disposable stock OpenCode 2.6.7 executable and a private scratch directory. The fixture uses a loopback scripted model, checks both direct requests and admission with a lost reply, and writes only the tested deterministic tarball:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -B packages/opencode-artifacts-plugin/test_stock_review_2_6_7.py \
  --opencode /path/to/stock-opencode-2.6.7 \
  --scratch-dir /path/to/private-scratch \
  --tarball-out /path/to/private-scratch/unbound-opencode-artifacts-0.3.10.tgz
```

To roll back, restore the previous package pin or private file declaration and reload OpenCode. Keep the archive and plugin storage; no file migration or cleanup is needed.
