# Unbound Bloodshot

**Only run films you made or read first.** A film is a program and runs with the same rights as OpenCode.

Adds a Bloodshot skill and a `bloodshot_run` tool to stock OpenCode. It pins Bloodshot 0.1.2, the Blood 0.0.23 compiler and the matching Bloodshot 0.1.2 source archive. On first use it downloads and verifies them, then prepares a private source checkout and toolchain under `XDG_DATA_HOME/unbound/film-tools/bloodshot/0.1.2`.

Agents write their own `.blood` films inside the project folder and pass the file to `bloodshot_run`, which stages it under a safe unique name and runs upstream's launcher for verify, stills, contact sheets, previews and full renders. On Linux the install also stages pinned FFmpeg, Mesa software Vulkan, OpenGL compatibility libraries, wgpu-native and a private clang/sysroot so the compiler works without root. On Apple Silicon it uses Xcode Command Line Tools and Metal. Bloodshot 0.1.2 fixes the runner path hardening described in upstream GHSA-h33g-pfhj-x3jx. Blood 0.0.30 could not be paired with 0.1.2 because the 0.1.2 source still targets Blood 0.0.23 APIs; the compiler stays pinned to 0.0.23.

The tool runs headless in the project folder with isolated caches, and checks that its cached binaries are executable, repairing their permission bits if needed. On a server without a graphics chip it handles short 2D previews and checks; full-length or 3D-heavy renders belong on an Apple Silicon Mac (the skill includes pinned Mac instructions). Stopping a run cancels the process group, and installs recover stale locks left by ended processes.

No Bloodshot or Blood code, binaries or packages are shipped in this package; the installer fetches them from upstream. Bloodshot and Blood are MIT licensed: https://github.com/anomalyco/bloodshot and https://github.com/anomalyco/blood.

Removing the connection clears its verified, unused download when OpenCode can confirm the settings. If it cannot tell whether another project still uses it, it keeps the download. Older caches without usage information may also be kept.
