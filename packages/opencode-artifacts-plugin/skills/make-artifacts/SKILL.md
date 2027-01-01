---
name: make-artifacts
description: Use when making or changing an artifact in Unbound, from a page or deck to an interactive workspace.
---

# Make Artifacts

Coordinators hand even small artifacts to `designer` with the goal, sourced facts, a recommendation and files to read. The designer builds the artifact directly. Reply with the conclusion and `[Title](/api/experimental/artifacts/art_…/view/)`. Name it in **Make** if the app can't open chat links. Keep review pictures out of the reply.

Use `window.webkit?.messageHandlers?.unboundAnswers` in the local artifact’s main HTML. For workspace data, await `postMessage({stateAction:"load"})` before enabling edits. Parse the JSON (`null` means defaults); after each edit post `{stateAction:"save",json:JSON.stringify(state)}`. Save one versioned object (4 MiB UTF‑8 max); show failures. State survives revisions; File options → Reset saved state clears it. If unsupported or shared, say edits reset on reload.

Ask ordinary questions with the question tool. For artifact answers, restore with `postMessage('{"action":"load"}')`; keep picks with `stateAction` as you go, and after each pick post `JSON.stringify({action:"save",answers:rows,expected:N})` for the N decisions (retry without `expected` in older apps; if N isn't known, save only at the end). Each row is `{id,question,answer}` in plain text. Only the native answers bar posts to chat. Ask one decision per screen: the option itself is the button, then Next. Use click handlers, not form navigation; no browser storage or downloads; text selectable.

Publish with `opencode_artifact_create` or `opencode_artifact_update`, or `tools.opencode.artifact_create` / `artifact_update` in `execute`. A file written to the project isn't an artifact. Use the `local` provider and `visibility: "local"`. Bundle HTML, CSS, scripts and assets with literal relative paths; no external dependencies or network calls. Don't write, link or edit Unbound's generated files `unbound.css` and `unbound.js`.

Read the artifact before updating it; keep its design unless the job changed. A `files` update keeps omitted assets but removes previously shown UTF-8 files left out; a `directory` update supplies the whole bundle from a project path. Report a saved revision only with `snapshotSaved: true`.

Artifacts can play sound, including recordings, generated tones and sound effects. Give people a visible Play/Pause control and start sound only after they tap Play; on iPhone and iPad, set `navigator.audioSession.type = 'playback'` (when `navigator.audioSession` exists) in that tap handler so it plays with the silent switch on. Put audio files in the `directory` bundle, use quoted relative paths and `preload="none"` so clips load on demand, keep clips short and compressed, and use sound only the owner has permission to use.

## Design for the job

Choose the simplest shape that does the whole job. A small decision can be one beautiful page; a workflow can need connected views, real controls and shared state. Show the thing itself when it helps. Give the work character through type, spacing, hierarchy and a visual detail of the subject. For example, show a paint choice in swatches, not paragraphs about color. Write a clear answer where there is one; distinguish sourced facts, illustrative examples and unknowns. Use honest chart scales: bars and filled areas start at zero.

Unbound's defaults are paper and ink, warm type and an accent. Choose `data-tone` (clay, sage, lake, dusk, ochre, slate) and `data-type` (paper, book, workshop, plain, round) on `<html>`. Set `data-accent="#8a2f4b"` for a subject color. Use `--ink`, `--mut`, `--line`, `--card`, `--band`, `--bg`, `--soft` and `--acc` for light and dark. `data-look="own"` gives full width and the color variables without the default page styles; a whole-folder bundle brings its own.

Optional parts: `.full` spans the canvas, `.split` pairs content, `.stage` gives a section a deep tone, and `.scroll` wraps wide content. For watercolor, use `<svg class="painting" viewBox="…" role="img" aria-label="…">` with flat closed shapes filled from `--sky`, `--glow`, `--far`, `--mid`, `--near`, `--sun` or the named pigments `--rust`, `--wheat`, `--moss`, `--tide`, `--plum`, `--stone`, `--snow`, `--soot`. Keep diagrams crisp. For a painting that belongs first, put it first in `<header>` and set `data-top` to `beside`, `wide` or `strip`.

Check a 390px phone, a wide screen, and unfolded iPhone Duo sideways (951×537 points, less its header) with the answers bar showing, in light and dark. Keep bottom controls above it using `padding-bottom: var(--unbound-safe-bottom, 0px)`. Avoid accidental overflow; give intentional scrolling or panning its own region. Use named semantic controls, visible focus, readable labels, contrast, 44px touch targets and reduced motion. Exercise key interactions and states.

For a deck use one HTML file with a `<section class="slide">` per 1280×720 slide. Use `slide cover` for the first slide and text at least 24px. The viewer scales slides as a whole. For a small reply visual rather than **Make**, use `draw-in-replies`.

## Mockup approval (only when requested)

When the owner asks to review a mockup before implementation, use `artifact_request_review({ id })` in the conversation that created it after saving the local HTML version. For named alternatives, pass `options: [{ label, path }]` with their exact names and HTML paths.
Show a readable artifact link in your preamble. Then call the native `question` tool with `artifact_request_review`'s exact input. Wait for explicit approval of the version and, when offered, the named option. If the owner's reply is unclear, ask which version or option they mean; don't guess.
If the owner asks for changes, update the mockup and request review of the new version; earlier approval doesn't cover it.
