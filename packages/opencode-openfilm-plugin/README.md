# Unbound OpenFilm

**Only run films you made or read first.** A film is a program and runs with the same rights as OpenCode.

Adds an OpenFilm skill and an `openfilm_run` tool to stock OpenCode. It pins OpenFilm 1.0.0 from npm and, on first use, installs a private copy with its lockfile (`npm ci --ignore-scripts`) plus its pinned Playwright headless browser (chromium-headless-shell revision 1248, FFmpeg helper build 1013; OpenFilm 1.0.0 still depends on playwright-core 1.64.1) under `XDG_DATA_HOME/unbound/film-tools/openfilm/1.0.0`. Both browser ZIPs are checked against platform-specific SHA-256 pins before either is unpacked. The fallback browser installer is disabled; a missing browser is repaired through the verified downloads on the next run. It needs Node.js 22.2 or newer, npm, ffmpeg and ffprobe on the server.

The tool runs OpenFilm headless in the project folder: it gives a new film folder its OpenFilm project id, adds `--no-studio` to film look/render so Studio does not start, uses isolated caches and no update check, and only runs local actions. OpenFilm 1.0.0 adds Community, private screenings and desktop features; the tool does not turn them on and needs no account. Before each run it checks that OpenFilm's cached headless browser and its ffmpeg helper are executable and repairs their permission bits if needed. On a server without much room, use `film look` stills and short `film render` ranges; full renders belong on a Mac with room (the skill includes Mac instructions). Stopping a run kills the process group, and installs recover stale locks left by ended processes.

This package ships only its own wrapper code, skill and npm lockfile; OpenFilm itself is downloaded from npm when first used. OpenFilm is MIT licensed: https://github.com/openfilm/openfilm (v1.0.0, tag e5d80d05a806511596d98d7f727a4e4ce8b1c137).

Removing the connection clears its verified, unused download when OpenCode can confirm the settings. If it cannot tell whether another project still uses it, it keeps the download. Older caches without usage information may also be kept.

The browser and FFmpeg downloads do not use custom proxy or certificate settings from the server. The npm package download can use them; films never inherit them.
