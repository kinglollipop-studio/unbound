# Unbound OpenFilm

Adds an OpenFilm skill and an `openfilm_run` tool to stock OpenCode. It pins OpenFilm 0.6.1 from npm (the latest version published on npm; the upstream 0.6.3 tag has no npm package or release archive) and, on first use, installs a private copy with its lockfile (`npm ci --ignore-scripts`) plus its pinned Playwright headless browser (chromium-headless-shell revision 1248) under `XDG_DATA_HOME/unbound/film-tools/openfilm/0.6.1`. It needs Node.js 22.2 or newer, npm, ffmpeg and ffprobe on the server.

The tool runs OpenFilm headless in the project folder: it gives a new film folder its OpenFilm project id, keeps Studio from starting, uses isolated caches and no update check, and only runs local actions. Before each run it checks that OpenFilm's cached headless browser and its ffmpeg helper are executable and repairs their permission bits if needed. On a server without much room, use `film look` stills and short `film render` ranges; full renders belong on a Mac with room (the skill includes Mac instructions). Stopping a run kills the process group, and installs recover stale locks left by ended processes.

This package ships only its own wrapper code, skill and npm lockfile; OpenFilm itself is downloaded from npm when first used. OpenFilm is MIT licensed: https://github.com/openfilm/openfilm (v0.6.1, tag a5a9fcc36fbb00382df3d35cb7f0ad8b4551f7d0).
