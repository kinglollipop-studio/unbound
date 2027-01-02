---
name: bloodmotion
description: Make, look at and render short videos and motion graphics from HTML pages with Bloodmotion 0.6.0 (no browser needed). Use for titles, launch videos, product clips, explainers and motion graphics from HTML, CSS, SVG, GSAP and canvas, or when a page needs a fast edit-and-render loop.
---

# Bloodmotion

Bloodmotion turns a HyperFrames-style HTML page into a video without launching Chrome. You write the page, check it, look at still pictures, fix what is wrong, and render. Use `bloodmotion_run` for every step. The tool prepares the pinned Bloodmotion 0.6.0 runtime once and keeps all paths relative to the project folder.

**Safety first: until Unbound's review of Bloodmotion's engine is settled, render only pages we made or that you have read in full.** A page runs its own scripts and can read files in the project folder and fetch web addresses named in the page. The tool confines page reads to the project folder and removes API keys and other secrets from the render environment, but a page you did not write or read could still read project files or contact the web. Keep assets local and next to the page, and do not put keys or private files in a project you render with an unread page.

## What it is best at

- **Best fit:** HTML/CSS/SVG/GSAP/canvas motion graphics, titles, launch and product clips, social clips, explainers, and batch text variants. It renders fast on a server CPU, and after a small edit it re-draws only the frames that changed.
- **Also supported:** local sound files (WAV or MP3; mixed into AAC) and video clips via the server's FFmpeg. Tested on Linux here: an 8-second silent 1080p page renders in a few seconds; a 640x360 clip with a WAV soundtrack rendered as H.264 + stereo AAC.
- **WebGL:** works on Linux x86-64, drawn by the processor when there is no graphics card (simple pages were tested on this server). WebGL is not drawn on macOS; WebGPU is Linux x86-64 only.
- **Pick OpenFilm instead** when Bloodmotion reports features it cannot draw that matter to the picture or sound, when you want OpenFilm's film.html / window.film approach, or when a page is heavily browser-specific. OpenFilm has a full browser renderer behind it.
- **Pick HyperFrames instead** (when it is available) for full browser fidelity, its wider feature set, live preview, publishing, TTS or features Bloodmotion's `check` marks unsupported, especially WebGL on macOS.
- **Pick Bloodshot instead** for 3D scenes, cameras, lighting, cuts and synthesized sound written in Blood code.
- Bloodmotion is early 0.x software. Respect what `check` reports; render only pages that fit its engine.

## The page

A film is a folder with an `index.html`. Put it inside the project folder, for example `film/index.html`. This page is complete:

```html
<!doctype html>
<html><head><meta charset="utf-8"><style>
html, body { margin: 0; background: #101820; }
#root { position: relative; width: 1920px; height: 1080px; overflow: hidden; }
.clip { position: absolute; inset: 0; }
h1 { position: absolute; left: 160px; top: 420px; margin: 0; font: 700 160px Inter, sans-serif; color: #fff; }
</style></head>
<body><div id="root" data-composition-id="main" data-start="0" data-width="1920" data-height="1080" data-duration="4">
  <div class="clip" id="one" data-start="0" data-duration="2" data-track-index="0"><h1>First scene</h1></div>
  <div class="clip" id="two" data-start="2" data-duration="2" data-track-index="0"><h1>Second scene</h1></div>
</div>
<script>
const tl = gsap.timeline({ paused: true });
tl.from('#one h1', { y: 80, opacity: 0, duration: 0.6, ease: 'power3.out' }, 0);
tl.from('#two h1', { y: 80, opacity: 0, duration: 0.6, ease: 'power3.out' }, 2);
window.__timelines = { main: tl };
</script></body></html>
```

- The root names the size and length in seconds (`data-width`, `data-height`, `data-duration`). Each scene is a `.clip` with `data-start`, `data-duration` and `data-track-index`.
- Put movement in one paused GSAP timeline in `window.__timelines`, keyed by `data-composition-id`. Avoid `setTimeout`, `Date.now()` and unseeded `Math.random()`: every frame must render the same each time.
- Keep GSAP and every other asset beside the page; bring a local `gsap.min.js` or copy it from the project rather than relying on a CDN.
- Sound: `<audio src="tone.wav" data-start="0" data-duration="4" data-track-index="5" data-volume="0.6"></audio>`. WAV and MP3 work; other formats may go through FFmpeg.
- Footage: `<video class="clip" src="clip.mp4" data-start="0" data-duration="2" data-media-start="0" data-track-index="0" muted playsinline style="left:0;top:0;width:1920px;height:1080px;object-fit:cover"></video>`. Clips need muted; place and size them with CSS.
- Built-in fonts: Archivo Black, EB Garamond, IBM Plex Mono, Inter, JetBrains Mono, Lato, League Gothic, Montserrat, Nunito, Open Sans, Oswald, Outfit, Playfair Display, Poppins, Roboto, Source Code Pro, Space Mono. Bring other fonts with `@font-face` files beside the page.
- The page may name remote URLs; Bloodmotion fetches them with `curl` into its private cache. Prefer local files.

## The loop

1. **Check the page:** `bloodmotion_run` with `{"arguments": ["check", "film/", "--json"]}`. Fix everything in `errors`. `unsupported` lists what the engine cannot draw; entries whose `effect` is not `harmless` will look or sound different, so rewrite those parts or switch to OpenFilm or HyperFrames. `ok` and `supported` should be true.
2. **Look at stills:** `{"arguments": ["snapshot", "film/", "--review", "--json"]}` writes contact sheets and frames under `film/.hyperframes/artifacts/snapshots/...` and returns their paths. Open them with the project read tool. Check text is not cut off, nothing overlaps, and every scene shows what it should. `--at 1.5,3` takes single moments.
3. **Fix and repeat:** edit the page, run check and snapshot again.
4. **Preview:** `{"arguments": ["render", "film/", "-o", "out/clip.mp4", "--quality", "draft"]}` while you work, then `--quality high` for the final file. A short preview range is `--start 1 --end 3`; other formats are `--format webm|mov|gif|png-sequence`; size and rate are `--resolution 1080p|4k|portrait` and `--fps 30`.
5. **Inspect the result:** confirm the file exists and check its duration/streams with `ffprobe` if useful. Tell the person where the film is, how long it is, and what `check` still reports.
6. **Re-render after an edit:** run the same render command. The frame cache keeps unchanged pieces and reuses them; add `--no-cache` to force a full redraw or clear `film/.hyperframes` artifacts in the project if needed.

## Server and Mac

- On an Unbound server, `bloodmotion_run` installs Bloodmotion 0.6.0 once (about 63 MB download, about 137 MB unpacked) under `XDG_DATA_HOME/unbound/film-tools/bloodmotion/0.6.0`. It needs `ffmpeg` and `ffprobe` on the server's PATH (present on Unbound servers). Run `{"arguments": ["doctor", "--json"]}` if something is missing.
- Short previews and 1080p clips work on a GPU-less server. For very long, 4K or 60 fps renders, or heavy WebGL, use a Mac with Apple silicon when the conversation can reach one; keep the runtime and outputs on the Mac's disk and copy the checked MP4 back to the project. On macOS 15+ Bloodmotion has no WebGL, so use OpenFilm or HyperFrames for WebGL there.
- Everything works offline once installed, with no account, paid service, voices or AI video models. Do not turn any on.

## Commands

`bloodmotion_run` accepts `arguments` (paths relative to the project folder) and optional `timeout_seconds` (default 900, max 3600):

- `["doctor", "--json"]` — FFmpeg, fonts, JavaScriptCore, WebGL, memory.
- `["check", "film/", "--json"]` — faults and unsupported features.
- `["snapshot", "film/", "--review", "--json"]` — contact sheets and review frames; `--at 1.5,3` for single moments.
- `["render", "film/", "-o", "out/clip.mp4", "--quality", "draft"|"high"]` — MP4 (or `--format webm|mov|gif|png-sequence`).
- `["render", "film/", "-o", "out/clip.mp4", "--quality", "high", "--resolution", "1080p", "--fps", "30", "--start", "0", "--end", "3"]` — a range.
- `["render", "film/", "-o", "out/{name}.mp4", "--batch", "rows.json"]` — one page, many variants.
- `["--version"]`, `["--help"]` — pinned version and command help.

## Rules

- Keep the page, assets, caches and outputs inside the project folder. Paths passed to the tool must stay inside the project folder; use relative paths.
- Do not edit the installed runtime; it is pinned to Bloodmotion 0.6.0 and updates only when a new Unbound plugin release changes the pin.
- Stopping the conversation cancels a running render and stops its child processes.
- Only render pages we made or that you have read, until the safety review is settled. The tool sets `BM_INSIDE` to the project folder and strips provider keys from the environment, but a page's scripts can still read project files and fetch URLs it names.
- Do not put API keys, tokens or private data in a project folder that will be rendered by an untrusted page.
