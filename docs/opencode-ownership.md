# Product boundaries

## What runs a project conversation

Unbound is an independent Apple client for stock OpenCode on Mac, iPhone and iPad. OpenCode runs on the computer you select and follows its own release cycle. The app renders OpenCode's sessions, tasks, permissions, artifacts and events; it does not replace OpenCode's runtime, APIs or model loop.

## OpenCode first

Use OpenCode's own feature first, then a supported OpenCode plugin, then the app. Do not add a second agent loop, route or substitute models, grant permissions on OpenCode's behalf, or schedule work behind OpenCode's back. Permissions, model requests, credentials and server settings stay with OpenCode. Plugins use OpenCode's documented hooks and configuration, and the app uses OpenCode's native APIs and event stream.

## What the client keeps on the device

- Pairing credentials, stored in the device Keychain.
- Unsent drafts, so a reply survives a restart.
- On-device preferences such as appearance, the selected server and channel, pins and the greeting.
- A cache of the channel list and last open conversation for a remote server while it reconnects. The first live read replaces it, and forgetting or disconnecting the server deletes it.
- The Mac updater and helper lifecycle belong to the installed Mac app.

The server owns project files, sessions, instructions, schedules, plugin state and shared memory. See [What stays where](data-and-connections.md#what-stays-where) and the [Unbound Help guides](../packages/opencode-help-plugin/README.md) for what each feature does and where its settings live.
