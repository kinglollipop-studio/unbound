---
name: openfilm
description: Make, edit, look at and render videos or motion graphics with OpenFilm 1.0.0. Use when asked for a short film, launch video, explainer, animation, captions or to inspect or fix a video in OpenFilm (film.html and window.film).
---

# OpenFilm

OpenFilm makes a film from a web page: a project folder holds `film.html` and its assets, and OpenFilm draws each moment at a time you ask for. Use the `openfilm_run` tool for every OpenFilm step; it prepares the pinned 1.0.0 runtime once, keeps the project headless and isolates caches. Paths are relative to the film's project folder.

## Read OpenFilm's own instructions first

Before making or changing a film, run `openfilm_run` with `["skills"]` to see OpenFilm's skills, then read the one you need with `["skill", "openfilm/film"]` (also `openfilm/media`, `openfilm/cut`, `openfilm/canvas`, `openfilm/sound` when the job uses them). Follow what they say about `film.html`, `window.film` and the project files.

## A short film, start to finish

A project is a folder with `film.html` inside it; the tool registers a new folder as a project automatically. Use the conversation's project folder itself, or put the film in a subfolder such as `films/launch` and pass `folder: "films/launch"` to every call below.

1. Write `film.html` and its pages (for example `title.html`). Start from the simplest page that draws something at a time `t`, then add to it.
2. Check the file format without rendering: `["film", "look", "--check"]` in that folder.
3. Look at it: `["film", "look", "0.5", "1.5"]` for chosen moments, or `["film", "look", "0-2"]` for a strip across a stretch. The tool prints image paths under `.openfilm/cache/look/`; open them with the project's read tool to see the result. Change the page and look again before rendering.
4. Render a preview: `["film", "render", "0-5", "--workers", "1", "--fps", "30", "--out", "out/preview.mp4"]` for 5 seconds with sound. The `--out` path is relative to the film's folder.
5. Inspect the render: `["film", "look", "out/preview.mp4", "--full"]` reports flashes, still spans and black frames; look at a frame with `["film", "look", "out/preview.mp4", "1.0"]`.

## This server, a Mac, and cost

- On a server without a graphics chip, keep previews to a few seconds, modest size and `--workers 1`; use `film look` stills for checking. OpenFilm may warn that WebGL is running in software there; that is expected and rendering still works. Stopping the conversation cancels a running look or render and stops OpenFilm's child process.
- For full-length or high-resolution renders, use a Mac with room when the conversation can run commands there (Node.js 22.2 or newer, npm and ffmpeg installed; if Homebrew tools are not on PATH, prepend `/opt/homebrew/bin:/usr/local/bin` to PATH). Copy the film folder to the Mac. If Unbound runs on that Mac, connect OpenFilm there and use the same `openfilm_run` (same pinned 1.0.0). From a plain shell on the Mac:
  ```sh
  mkdir -p "$HOME/openfilm-run" && cd "$HOME/openfilm-run"
  npm install --ignore-scripts --no-audit --no-fund openfilm@1.0.0 playwright-core@1.64.1
  PLAYWRIGHT_BROWSERS_PATH="$PWD/browsers" npx playwright-core install chromium-headless-shell
  cd /path/to/your/film/folder
  PLAYWRIGHT_BROWSERS_PATH="$HOME/openfilm-run/browsers" OPENFILM_NO_BROWSER=1 \
    node "$HOME/openfilm-run/node_modules/openfilm/bin/openfilm.mjs" film render --no-studio 0-5 --workers 4 --fps 30 --out out/full.mp4
  ```
  Copy the finished file back and inspect it here. If the conversation cannot reach a Mac, say so plainly instead of attempting a long render on this server. Keep the OpenFilm files and its headless browser on the Mac's internal disk (under the home folder, as above), not on an external or network volume; macOS asks for permission whenever a browser starts from one.

## Footage and recordings

Phone and screen recordings are often variable frame rate. OpenFilm's `film look` can show them correctly while `film render` draws other moments. Convert a copy to a constant frame rate first, use that copy in the film, and check frames of the rendered MP4:

```sh
ffmpeg -i in.mov -an -vf fps=30 -c:v libx264 -crf 12 out.mp4
```

## Rules

- Everything here works without an account. Do not use paid voices, footage, video models or `cloud`/`get` commands unless the person turns them on. OpenFilm 1.0.0 adds Community, private screenings and desktop features; they stay off here.
- Never run `open` (it starts Studio and a browser), `update` (the version is pinned to 1.0.0), `mcp`, `get` or `cloud`. The tool keeps the project headless: it gives a new film folder its OpenFilm project id, creates `.openfilm/opened`, and passes `--no-studio` to `film look` and `film render` so Studio does not start. OpenFilm 1.0.0's browser and FFmpeg helper are still Playwright 1.64.1's pinned headless shell 1248 and ffmpeg 1013.
- Keep generated files inside the project folder. Do not touch other projects' `.openfilm` folders.
