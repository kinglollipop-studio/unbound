# Unbound coordinator

The coordinator behavior a new Unbound user starts with, for stock OpenCode 2.6.6 or later. The main conversation runs the work and its child sessions carry it out. It uses OpenCode's plugin hooks only.

The bundled role-selector modules handle task updates, long conversations, approvals, message senders and creating projects. This package supplies its own instructions in `index.mjs`. They must stay true for any person, model and computer. Never copy an owner's `Coordinator.md`, `Worker.md` or `AGENTS.md` into it.

The Mac app gives a new workspace this plugin, Make, Proactive, Fallback, Limits and Quiet Alerts. It also writes two files from its [resources](../../apple/OpenCodeKit/Sources/OpenCodeKit/Resources/), which then belong to the owner:

- `new-workspace-instructions.md` becomes OpenCode's global `AGENTS.md`, so every project gets it. A workspace that already exists keeps its own.
- `new-workspace-permissions.json` lists the commands OpenCode asks about because they can delete work for good. The plugin answers the ones Git or a rebuild can undo.

Unbound starts a new Mac workspace with OpenCode's shared home memory. The coordinator uses those native files; there is no separate memory store. Its project notes live under `memory/projects/<sidebar session ID>/`, so a new project cannot inherit notes just by reusing a name. It does not automatically load old name-only project folders or migrate their files. Existing workspaces keep their settings and plugin versions.

## Build and test

```sh
python3 packages/opencode-coordinator-plugin/pack.py --app
python3 packages/opencode-coordinator-plugin/test_new_workspace.py --opencode /path/to/opencode
```

`--app` updates the app's archive and checksum. In checkouts with a workspace-instructions template it also updates the seed. `--check` fails while a managed copy is out of date. The archive is the same bytes on every build. The test starts an empty workspace with the app's first settings and a loopback scripted model. It checks the role instructions, saving and recalling notes in new conversations, project scoping and persistence across restarts.

Raise the package version before releasing a change. `pack.py --app` updates the app archive and catalogue together and retains the shipped version for Connections.
