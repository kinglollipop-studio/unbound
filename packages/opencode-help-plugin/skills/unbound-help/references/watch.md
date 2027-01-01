# Use your Apple Watch

Lets an Apple Watch read and reply to chats, answer supported approval requests, and make live calls from its own network connection.

Status: Advanced — Advanced; needs a companion build signed with the Watch app and an operator-provided HTTPS address

Devices: Apple Watch paired with iPhone (watchOS 26.0 target in this revision).

You need: A signed companion build, app installed on a near/unlocked paired iPhone and supported Watch, and an approved HTTPS origin the Watch can reach independently (the Watch cannot join Tailscale in this design). The phone discovers OpenCode's remote address via `/api/info` or the server's `watch-address`, redeems a separate server token, and hands it to the Watch. Optional calls need an OpenAI API-billed model with WebSocket, not just WebRTC, and Watch mic access. Provisioning separately; about 5 minutes once signing/routing are ready. Ordinary chat bills the selected provider; no additional Watch UI fee confirmed.

## Steps
- Open Unbound on Watch → **Connect your Watch** → **Connect**.
- Select a chat → **Message**; tap a **Needs you** row to answer a supported form or use **Allow once** / **Always allow** / **Don’t allow**.
- Some forms say **Answer this one on your iPhone**.
- For voice, use **Talk** on home or **Talk live** in chat, with **Mute** / **Unmute**, **End call**, and **Try again** where shown.
- On an eligible watch face, add Unbound (open) or **Live voice** (call) complications.

## Check that it worked
Recent chat appears, a reply sends, one supported decision can be handled, and Watch networking works when the nearby iPhone is off/dependent network is unavailable; optional call returns audio.

## If something goes wrong

- **Connect again** / **Try again** after unlocking/bringing the phone near or opening its paired app.
- “This server isn’t set up for a Watch yet” → operator checks the Watch-specific public HTTPS origin (not a tailnet-only address).
- No live model → check WebSocket-capable model/catalog and API account.

## Links

This feature has no dedicated page link. Use the exact path in the steps above.

## Agent notes

Check first (read-only): Server pairing/session APIs can show the Watch token/session if exposed, but Watch pairing/network is device-local; operator checks the watch origin/service.

Who does what: Person pairs/connects the Watch and approves prompts; operator provisions the reachable HTTPS origin and (if needed) tunnel.

Data and state: Watch uses its own server token and reaches the configured HTTPS origin; chats/approvals stay on the server. Exposing a private server publicly is an operator decision and can expose all of OpenCode behind its auth; do not expose an everyday private server casually. Call audio goes to OpenAI.

Not verified: Physical watch pairing, standalone networking, approvals, calls, and complications; confirm on an actual Watch with a disposable server.
