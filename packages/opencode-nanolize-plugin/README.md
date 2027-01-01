# NanoLize skills for OpenCode

This optional OpenCode 2.6.6 plugin registers two skills. OpenCode advertises their names and short descriptions, then loads the selected skill when it matches the task or the user attaches it.

- **`nano-code2video`** guides procedural video, animation, shaders, and synchronized audio. Its rendering references and browser capture asset are available in the skill's base directory through native file tools. The selected rendering stack uses tools already available in the workspace. Use the browser capture asset with trusted local scenes in an isolated rendering environment.
- **`nano-coding`** guides requests for lightweight software, simpler code, or lean refactoring. Existing project architecture, instructions, and verification requirements govern the work.

The package registers skills through OpenCode's plugin API. It has zero runtime dependencies and adds no commands, tools, or background work.

## Install and remove

Add the exact private tarball path to the server's OpenCode configuration:

```json
{
  "plugins": ["file:/absolute/server/path/unbound-opencode-nanolize-0.1.0.tgz"]
}
```

Reload configuration and check for the active plugin `unbound.nanolize`. Remove the declaration and reload to remove the skills. OpenCode manages the package cache.

## Source and offline verification

These skills, reference files, and the capture asset are from [NVlabs/NanoLize](https://github.com/NVlabs/nanolize/tree/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/nano-skill). Copyright 2026 NVIDIA CORPORATION & AFFILIATES. The [Apache License 2.0](LICENSE), source revision, and per-file SHA-256 hashes are included. The upstream files are unchanged. The plugin supplies shorter OpenCode discovery descriptions and task scope alongside the upstream bodies.

Create the release archive and optionally compare all vendored files with a clone containing the pinned revision:

```sh
python3 -IB packages/opencode-nanolize-plugin/pack.py \
  --output /path/to/private-development-scratch/unbound-opencode-nanolize-0.1.0.tgz \
  --upstream /path/to/NVlabs-nanolize
```

Verify the exact archive in an isolated stock OpenCode 2.6.6 profile. The offline fixture checks package install, discovery, native skill invocation, resource access, removal, and preservation of JSONC comments.

```sh
python3 -IB packages/opencode-nanolize-plugin/test_stock_opencode_2_6_6.py \
  --opencode /path/to/stock-opencode-2.6.6 \
  --scratch-dir /path/to/private-development-scratch \
  --tarball /path/to/private-development-scratch/unbound-opencode-nanolize-0.1.0.tgz
```
