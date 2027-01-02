---
name: bloodshot
description: Write, render and review your own short films in Blood with Bloodshot 0.1.2 (Blood 0.0.23). Use for a 2D or 3D film, camera moves, cuts, synthesized sound, still frames, contact sheets, short previews with sound, or picture and sound QA.
---

# Bloodshot

Bloodshot is a code-first film studio: a film is a `.blood` program that builds a 2D or 3D world, camera, lighting, cuts and synthesized sound, then renders from its timeline. Use `bloodshot_run` for every step. It prepares the pinned Bloodshot 0.1.2 tools and Blood 0.0.23 compiler once, runs headless, keeps caches in the runtime folder, and accepts paths relative to the project folder. No account or desktop is needed.

The standalone installer's two demo films are only starting lessons. You write your own film as `.blood` source inside the project folder, for example `out/paper_boat.blood`. Pass that path in the tool's `film` field. The tool stages your file into its pinned checkout under a safe unique name, so do not edit the checkout yourself.

## Read Bloodshot's own guides first

Before writing a film, read upstream's instructions with `bloodshot_run`:

- `{"arguments": ["doc", "skill"]}` — Bloodshot's main guide and map of the engine.
- `{"arguments": ["doc", "first-film"]}` — working lessons and how to start your own film (syntax, namespace, `FilmHost`, layout, build/verify/render).
- `{"arguments": ["doc", "iteration"]}` — controls, params, stills, contact strips, caching.
- `{"arguments": ["doc", "rendering"]}` and `{"arguments": ["doc", "qa"]}` — quality, safety and output checks.
- More topic guides: `camera`, `direction`, `lighting`, `materials`, `geometry`, `graphics`, `sound`, `acting`, `simulation`, `liquid`, `footage`, `grade`, `engine`, `setup`, `films`. Pass the name to `["doc", name]`.
- Look up engine types and functions with `["catalog", "Stage", "--limit", "3", "--json"]`, list runnable films with `["list", "--names"]`, and read live limits with `["probe", "--json"]`.

## Make a film, start to finish

Write files inside the project folder (create the folder first, for example `mkdir -p out`). The tool creates missing parent folders for output files.

1. **Write the source.** Create `out/paper_boat.blood` following upstream's `first-film` guide. Every film needs a unique `namespace bloodshot.<short_name>` and `provide { bloodshot.FilmHost }` in `main`; the layout is 960×540 points. Copy the structure of Copper Relay (2D Stage, shapes, `BeatGrid`, synthesized sound) or Celadon (3D `Scene3D` path tracing) and invent your own scene, motion and sound. Build the rig, assets and soundtrack once; draw each frame from its time. Keep it Blood source only.
2. **Verify on the CPU.** `bloodshot_run` with `{"film": "out/paper_boat.blood", "arguments": ["verify"]}`. Fix the first defect and repeat until it reports `CLEAN`.
3. **Look at stills before rendering.** Render frames and inspect them with the project's read tool: `{"film": "out/paper_boat.blood", "arguments": ["frame", "f0", "out/f0.png"]}`, then `f60`, `f120`, and so on. Check composition, contact, colour and readability at the real size. Change one thing in the source, verify and look again. `["strip", "out/contact.png", "--frames", "6", "--cols", "3"]` builds a labeled strip if you want several frames in one picture. `["params"]` lists `FilmParams` controls on the compiled film; pass `--set name=value` to vary one without editing.
4. **Render a preview with sound.** For a 5-second film at 960×540 and 30 fps with its soundtrack:
   `{"film": "out/paper_boat.blood", "arguments": ["render", "out/preview.mp4", "--from", "0s", "--to", "5s", "--size", "960x540", "--scale", "1", "--fps", "30"]}`.
   The scale must match the 960×540 layout. `--draft` is a faster 960×540 30 fps silent proxy; `--preset print` renders full HD 60 fps with sound. Frame ranges count at the `--fps` you pass, so timestamps like `0s` and `5s` are simplest.
5. **Inspect the result.** Build a contact sheet from the rendered clip with `["sheet", "--in", "out/preview.mp4", "--count", "9", "--labels", "--out", "out/contact.png"]` and open it. For picture and sound QA, decode the clip with the shell's ffmpeg (`ffmpeg -i out/preview.mp4 -fps_mode passthrough out/frames/%06d.png` and `ffmpeg -i out/preview.mp4 -c:a pcm_s16le out/sound.wav`), then run `bloodshot_run` with `["qa", "--frames", "out/frames", "--fps", "30", "--strict-health", "--flicker", "--json", "--audio", "out/sound.wav"]`. `["qa", "--help"]` lists all flags. A failed check exits non-zero with details; fix the cause and look again.
6. **Full render.** Once stills and the preview are right, render the whole film at full size (see Mac guidance below).

## This server and a Mac

Rendering uses the graphics hardware when present and falls back to the processor otherwise. On a server without a graphics chip, short 2D previews work fine (typically a few seconds to a minute for a few seconds of film), while path-traced 3D scenes are slow. Keep 3D work on this server to small stills and short checks.

For full-length, full-HD, 60 fps or 3D-heavy renders, use an Apple Silicon Mac when the conversation can reach one through a shell (macOS 15+ with Xcode Command Line Tools and `ffmpeg` on PATH, for example `brew install ffmpeg`). The same pinned source and compiler work there:

```sh
command -v ffmpeg >/dev/null || export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v ffmpeg >/dev/null || { echo "Install ffmpeg first (for example brew install ffmpeg)."; exit 1; }
DIR="$HOME/.local/share/unbound/film-tools/bloodshot-mac"
mkdir -p "$DIR" && cd "$DIR"
curl -fsSL https://github.com/anomalyco/bloodshot/releases/download/v0.1.2/bloodshot-source-0.1.2.tar.gz -o bloodshot-source.tar.gz
printf '%s  %s\n' 3350e29dd86c7c7e4d391fabbb42e72ea6ca8f00aa669e46ac9803235e03cd3a bloodshot-source.tar.gz | shasum -a 256 -c -
tar -xzf bloodshot-source.tar.gz
SRC="$DIR/bloodshot-0.1.2"
cd "$SRC" && ./scripts/bloodshot setup
# Copy your project film into the checkout as src/examples/flagship/<name>.blood,
# keeping namespace bloodshot.<name> and filename <name>.blood. Then:
./scripts/bloodshot verify <name>
./scripts/bloodshot render <name> "$PWD/out/full.mp4" --preset master
```

`setup` checks the pinned Blood compiler checksum before extracting and stages the matching packages; Metal does the rendering. Copy the finished file back to the project folder. If the conversation has no way to run commands on a Mac, tell the person what was checked and that the full render belongs there.

## Rules

- Keep generated files inside the project folder (for example `out/`). Create source folders before writing `.blood` files.
- Never run `update`, `view`, `preview`, or the desktop viewer; the tool rejects `--preview`. Versions are pinned to Bloodshot 0.1.2 and Blood 0.0.23. The 0.1.2 wrapper resolves its runner and tools from its own paths.
- Stopping the conversation cancels a running verify or render and stops its child process. Do not start long renders without telling the person.
- Everything works offline with no paid service, account, voices, footage or models. Do not turn any on.
- Upstream's repository is Blood-only; do not add Python scripts to a film.
