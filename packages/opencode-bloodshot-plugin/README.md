# Unbound Bloodshot

Adds a Bloodshot skill and a `bloodshot_run` tool to stock OpenCode. It pins Bloodshot 0.1.1, the Blood 0.0.23 compiler and the matching Bloodshot source tag (`ff7732d4d40683674059ffa9d87e336167136947`). On first use it downloads and verifies them, then prepares a private source checkout and toolchain under `XDG_DATA_HOME/unbound/film-tools/bloodshot/0.1.1`.

Agents write their own `.blood` films inside the project folder and pass the file to `bloodshot_run`, which stages it under a safe unique name and runs upstream's launcher for verify, stills, contact sheets, previews and full renders. On Linux the install also stages pinned FFmpeg, Mesa software Vulkan, OpenGL compatibility libraries, wgpu-native and a private clang/sysroot so the compiler works without root. On Apple Silicon it uses Xcode Command Line Tools and Metal.

The tool runs headless in the project folder with isolated caches, and checks that its cached binaries are executable, repairing their permission bits if needed. On a server without a graphics chip it handles short 2D previews and checks; full-length or 3D-heavy renders belong on an Apple Silicon Mac (the skill includes pinned Mac instructions). Stopping a run cancels the process group, and installs recover stale locks left by ended processes.

No Bloodshot or Blood code, binaries or packages are shipped in this package; the installer fetches them from upstream. Bloodshot and Blood are MIT licensed: https://github.com/anomalyco/bloodshot and https://github.com/anomalyco/blood.
