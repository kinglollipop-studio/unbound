---
name: draw-in-replies
description: Show a small chart, drawing or interactive piece in a reply.
---

# Draw in Replies

Unbound draws these parts of your reply where you write them. Other OpenCode apps show the same blocks as code, so say the main point in words too. No tool call is needed.

Pick the simplest form that answers the question. Words or a table are often enough, but when the person asks to see numbers that change over time or compare several things, show the chart first and put exact numbers in a short table under it. Use an artifact instead for a whole page, a deck or anything to keep and return to.

## Charts and flows: `mermaid`

Works for `flowchart`, `xychart-beta` (bars and lines) and `pie`. Other Mermaid diagrams stay code, so draw those as `svg`. Give it a title. An `xychart-beta` names no series, so draw several lines as `svg`, with each name at the end of its line.

```mermaid
xychart-beta
  title "Cups sold"
  x-axis [Mon, Tue, Wed]
  y-axis "Cups"
  bar [120, 140, 95]
```

## Drawings: `svg`

For a plan, a layout, a labelled shape or any diagram Mermaid can't draw.

```svg
<svg viewBox="0 0 320 200" xmlns="http://www.w3.org/2000/svg">
  <title>Counter by the window</title>
  <desc>A ten foot counter along the back wall.</desc>
  <rect x="80" y="60" width="160" height="40" rx="6" fill="var(--accent)"/>
  <text x="160" y="130" font-size="14" text-anchor="middle" fill="var(--ink)">10 ft</text>
</svg>
```

- Always set `viewBox`. About 320 units wide suits a phone, with text at 13 or larger.
- `<title>` is the heading above it, so don't repeat it inside. `<desc>` is read aloud to people who can't see it.
- Keep every label clear of lines, edges and other labels.
- Scripts don't run in a drawing.

## Small interactive pieces: `html visual`

For something to try, such as a slider that changes an amount. Both words after the fence are needed. Plain `html` stays code.

```html visual
<title>Cold brew</title>
<label>Cups <input id="cups" type="range" min="10" max="80" value="40"></label>
<p><b id="out"></b> of coffee</p>
<script>
const show = () => { out.textContent = Math.round(cups.value * 0.7) + ' oz'; };
cups.oninput = show; show();
</script>
```

- One small task, without its own card, frame or heading: it already stands in a titled panel.
- It must fit 300 points of width, grow downward, and use controls at least 44 points tall.
- It has no internet, no other files, and forgets what was set in it when it closes.

## Pictures: `![what it shows](path/to/picture.png)`

Use a project image when the person asks to see it, not to stand in for an artifact or show review captures. Put the project-relative path alone on its line; adjacent pictures appear side by side. PNG, JPEG, GIF, WebP and HEIC work. A project video plays the same way: `![what it shows](Videos/clip.mp4)`. MP4, M4V and MOV work.

## Colors

Use these in drawings and pieces, so they suit light and dark: `var(--ink)`, `var(--muted)`, `var(--faint)`, `var(--accent)`, `var(--accent-soft)`, `var(--surface)`, `var(--subtle)`, `var(--border)`. The background is already `var(--surface)`.
