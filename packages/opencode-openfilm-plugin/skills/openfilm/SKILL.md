---
name: openfilm
description: Make, edit, look at and render videos or motion graphics with OpenFilm 1.0.0. Use when asked for a short film, launch video, explainer, animation, captions or to inspect or fix a video in OpenFilm (film.html and window.film).
---

# OpenFilm

**Only run films you made or read first.** A film is a program and runs with the same rights as OpenCode.

OpenFilm makes a film from a web page: a project folder holds `film.html` and its assets, and OpenFilm draws each moment at a time you ask for. Use the `openfilm_run` tool for every OpenFilm step; it prepares the pinned 1.0.0 runtime once, keeps the project headless and isolates caches. Paths are relative to the film's project folder.

## What the connection supports

- `["skills"]`, `["skill", "openfilm/film"]` and `["actions"]` for local guidance.
- `film look` and `film render` to check, inspect and render films without opening Studio.
- `cut add` and `sound analyze` for local project files.

The upstream guides describe other commands too. This connection does not run `media` or `canvas` commands, download skills, or publish films.

## A short film, start to finish

A project is a folder with `film.html` inside it; the tool registers a new folder as a project automatically. Use the conversation's project folder itself, or put the film in a subfolder such as `films/launch` and pass `folder: "films/launch"` to every call below.

1. Write `film.html` and its pages (for example `title.html`). Start from the simplest page that draws something at a time `t`, then add to it.
2. Check the file format without rendering: `["film", "look", "--check"]` in that folder.
3. Look at it: `["film", "look", "0.5", "1.5"]` for chosen moments, or `["film", "look", "0-2"]` for a strip across a stretch. The tool prints image paths under `.openfilm/cache/look/`; open them with the project's read tool to see the result. Change the page and look again before rendering.
4. Render a preview: `["film", "render", "0-5", "--workers", "1", "--fps", "30", "--out", "out/preview.mp4"]` for 5 seconds with sound. The `--out` path is relative to the film's folder.
5. Inspect the render: `["film", "look", "out/preview.mp4", "--full"]` reports flashes, still spans and black frames; look at a frame with `["film", "look", "out/preview.mp4", "1.0"]`.

## This server, a Mac, and cost

- Supported: macOS 14 or newer and Ubuntu 22.04, 24.04 or 26.04 or Debian 12 or 13 on x64 and arm64. The browser and FFmpeg downloads need direct access; this connection does not pass custom proxy or certificate settings to those downloads.

- On a server without a graphics chip, keep previews to a few seconds, modest size and `--workers 1`; use `film look` stills for checking. OpenFilm may warn that WebGL is running in software there; that is expected and rendering still works. Stopping the conversation cancels a running look or render and stops OpenFilm's child process.
- For full-length or high-resolution work, connect OpenFilm on a Mac's OpenCode server, copy the project files there, and run the same `openfilm_run` commands with a full render range. Use Node.js 22.2 or newer, npm and ffmpeg on the Mac. Keep the OpenFilm runtime and its browser on the Mac's internal disk. The connection checks the browser and FFmpeg downloads before using them. Copy the finished file back. If the conversation cannot reach that Mac, say so instead of starting a long render here.

## Footage and recordings

Phone and screen recordings are often variable frame rate. OpenFilm's `film look` can show them correctly while `film render` draws other moments. Convert a copy to a constant frame rate first, use that copy in the film, and check frames of the rendered MP4:

```sh
ffmpeg -i in.mov -an -vf fps=30 -c:v libx264 -crf 12 out.mp4
```

## Rules

- Everything here works without an account. The connection only handles local films and media; it does not download footage or skills, use paid services, or publish films.
- Never run `open` (it starts Studio and a browser), `update` (the version is pinned to 1.0.0), `mcp`, `get` or `cloud`. The tool keeps the project headless: it gives a new film folder its OpenFilm project id, creates `.openfilm/opened`, and passes `--no-studio` to `film look` and `film render` so Studio does not start. OpenFilm verifies the SHA-256 of the headless browser and its FFmpeg helper before unpacking either.
- Keep generated files inside the project folder. Do not touch other projects' `.openfilm` folders.
