# Unbound Bloodmotion

**Only run films you made or read first.** A film is a program and runs with the same rights as OpenCode. A web address or redirect can still reach a local service; Bloodmotion does not return the local response.

Adds a Bloodmotion skill and a `bloodmotion_run` tool to stock OpenCode. It pins Bloodmotion 0.6.0 from GitHub Releases and, on first use, downloads and verifies the archive under `XDG_DATA_HOME/unbound/film-tools/bloodmotion/0.6.0`. It requires `ffmpeg` and `ffprobe` on the server for video clips and quality above draft; the server already provides them.

The tool runs Bloodmotion headless in the project folder, sets Bloodmotion’s project-read limit with `BM_INSIDE`, removes API keys and other secrets from the child environment, keeps caches and temporary files in the runtime folder, checks that the cached program is executable and repairs its permission bits if needed, cancels the process group when stopped, and recovers stale locks left by ended installs. It never opens a browser window, never updates itself and runs no installer script: the pinned archive is checked against its SHA-256 before unpacking.

Agent workflow: write a HyperFrames-style `film/index.html`, run `check --json`, review `snapshot --review --json` pictures, fix, render `--quality draft` for previews and `--quality high` for the final MP4. After an edit, unchanged frames are reused from the private cache.

Supported: Linux x86-64 with glibc 2.35+ (an older archive is selected automatically for glibc below 2.39 or CPUs without AVX2), Linux arm64 with glibc 2.39+, and macOS 15+ on Apple silicon. WebGL works on Linux x86-64 using the processor when there is no graphics card; it is not drawn on macOS. WebGPU is Linux x86-64 only.

This package ships only its own wrapper code, skill and hashes; Bloodmotion itself is downloaded from its GitHub Release when first used. Bloodmotion is Apache-2.0 (Copyright 2026 Ginanjar Noviawan): https://github.com/bikinmotion/bloodmotion (v0.6.0, commit 6b0a691a2642b27ee34f1d291793a596b765de76). Its release archive includes third-party parts with their own licences, listed in the archive's `licences/` folder and upstream `NOTICE.md` (including JavaScriptCore LGPL-2.1/BSD, ANGLE BSD, Apache-2.0 components, fonts under SIL OFL 1.1). No upstream files are shipped in this package. Bloodmotion has no account or telemetry; pages can fetch URLs they name with `curl` if they reference remote assets.

Removing the connection clears its verified, unused download when OpenCode can confirm the settings. If it cannot tell whether another project still uses it, it keeps the download. Older caches without usage information may also be kept.
