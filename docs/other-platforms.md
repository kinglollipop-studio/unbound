# Build Unbound for another platform

Unbound is made for Apple devices: its screens use Apple's own tools, so it can't simply be compiled for Windows, Linux or Android. We don't plan to build those versions ourselves. If you'd like to, please do.

## What you can reuse

- **The server.** Everything Unbound shows comes from [OpenCode](https://opencode.ai/), which already runs on Linux. The [server guide](first-server-setup.md) sets one up, so you can start with just the app.
- **The API.** Your app talks to the same OpenCode API as ours. A running server describes it at `/openapi.json`, once you're signed in to it. [How Unbound and OpenCode divide the work](opencode-ownership.md) explains which part does what.
- **The add-ons.** They run on the server, not in the app, and are in [`packages`](../packages). Plans and limits, shared pages and schedules work the same whatever app you connect.
- **The design and the code.** [`apple`](../apple) shows how each screen behaves. Ideas, wording and layouts are yours to build on.

Web technology is probably the shortest way: one app can then cover Windows and Linux, and much of it Android too. Chats, questions, approvals and tasks make a good first version.

## Two things to know

- **License.** Unbound's code is [AGPL-3.0-only](../LICENSE). If you share an app that uses it, your app's source has to be available under the same license. Some bundled parts have [their own terms](../THIRD_PARTY_NOTICES.md).
- **Name.** Please give your app its own name and icon, so people know who made it and where to get help. You're welcome to say that it "works with Unbound servers".

## Tell us about it

Keep your version in your own repository. When people can try it, [open an issue](https://github.com/kinglollipop-studio/unbound/issues/new/choose) and we'll be glad to link to it here. The same goes for questions about how something works. We can't promise to keep every detail stable for other apps, but we'll try to answer.