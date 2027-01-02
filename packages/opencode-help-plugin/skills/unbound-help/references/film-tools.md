# Make films

Makes videos and motion graphics on the server with OpenFilm, Bloodshot, Bloodmotion or Nanolize, and returns rendered files to the project.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up for rendering; install is A few taps after the plugin is available.

Devices: Mac, iPhone, iPad can request/inspect outputs; server does rendering.

You need: In **Settings** → **Connections** → **Add a connection or skill** → **Plugins**, install **OpenFilm** and/or **Bloodshot** and/or **Bloodmotion** (wait for **Installed**), or use the **Nanolize** skills. OpenFilm pins OpenFilm 1.0.0, needs Node.js 22.2+, npm, ffmpeg/ffprobe; first film downloads about 600 MB (a few minutes). Bloodshot pins 0.1.2 + Blood 0.0.23 compiler, needs Node/ffmpeg/toolchain; first film downloads about 1.1 GB; uses graphics hardware when available, otherwise CPU (3D can be slow on a server; full renders belong on an Apple Silicon Mac). Bloodmotion pins 0.6.0, needs ffmpeg/ffprobe; first film downloads about 63 MB (a minute or two); it renders fast HTML motion graphics on the server, with WebGL only on Linux. Nanolize registers `nano-code2video` and `nano-coding` skills; rendering uses tools already present (Blender/FFmpeg/browser). OpenFilm/Bloodshot/Bloodmotion say no account or per-render fee; machine/storage/model costs separate; paid voices/footage/models stay off unless enabled. Estimate 5–20 minutes first provisioning plus render time.

## Steps
- Install the plugin, then ask in a project, for example: “Make a silent five-second original title animation with OpenFilm; check stills and return a playable MP4.” The agent writes `film.html`/`.blood` in the project, uses `openfilm_run`/`bloodshot_run`/`bloodmotion_run` (stills, render, verify or check), and returns a playable MP4. For Bloodmotion, write a HyperFrames-style HTML page and check it before rendering. **Artifacts** → **Motion** is a prompt type, not a video model.
- The separate animate-video skill can draw HTML/canvas and render with Chrome + ffmpeg; no video-generation account needed.

## Check that it worked
A playable MP4/MOV opens with the expected duration/frames; stills/contact sheets show the intended look.

## If something goes wrong

- Missing runtime → verify plugin **Installed**, Node/npm/ffmpeg, and pinned browser/toolchain downloads; first run needs network.
- Resource stall → use short stills/previews/ranges and one worker, or an approved Mac with room.
- Missing command/tool/path → keep a relative project folder and use the wrapped `openfilm_run`/`bloodshot_run`/`bloodmotion_run` rather than raw Studio/cloud commands.
- Nanolize skill absent → confirm `unbound.nanolize` active and skill listed.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Plugins: unbound://settings/connections/plugins

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.openfilm`/`unbound.bloodshot`/`unbound.bloodmotion`/`unbound.nanolize` active; `GET /api/skill` for Nanolize skills; check server `node --version`, `ffmpeg`, disk read-only. Don't start a long render as a check.

Who does what: Person installs the plugin/approves resource use; agent can write/render films and inspect stills within project permissions.

Data and state: Source and renders stay in the project folder/server; first-use downloads live under OpenCode's data directory. Paid voices/stock/video models stay off unless you enable them; an ordinary AI model call may still be billed.

Not verified: Real OpenFilm/Bloodshot/Bloodmotion/Nanolize renders and playback on a device; confirm with a 5-second disposable film and inspect the MP4.
