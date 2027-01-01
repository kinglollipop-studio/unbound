# Watch or control a screen

Streams the server’s Chrome or X desktop, or a Mac’s screen, into a chat so you can watch or take over.

Status: Needs a server, Advanced — Needs a server; Advanced to set up; not shipped by default or tested on a fresh server.

Devices: Mac, iPhone, iPad as viewers; operator-configured server Chrome + noVNC + OpenCode plugin; optional remote Mac helper with Screen Recording and SSH.

You need: Operator installs `@unbound/opencode-server-chrome` and its private server Chrome/noVNC transport; optional Mac helper needs Screen Recording and existing SSH. Estimate 30–90 minutes operator setup; about 1 minute to accept a card. Self-host hardware/network costs only unless provider hosting charges; no separate app fee shown. Chrome extension setup alone is not enough.

## Steps
- When a conversation asks to show/take over, tap the chat card **Take over**; the pane has **Done** to return to the conversation.
- If a watch panel is tucked, its control is **Show window, [name]**; it lists active/queued windows, not a generic always-on remote desktop launcher.
- On failure use **Try again** / **Close**.
- Verify a harmless handoff and a visible picture change; for server Chrome confirm control only if enabled.

## Check that it worked
A picture appears and updates; **Done** returns cleanly; an authorized viewer sees the intended browser/desktop; Mac stream shows picture without pretending to type.

## If something goes wrong

- Empty/blank screen → check host/Screen Recording (Mac), private route, and the actual stream service.
- No request/card → plugin must see a compatible app; verify screen RPC/service is running.
- Stuck after handoff → **Done**, then inspect the current page before retrying.
- Foreground/Chrome focus issues → check server Chrome state.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Plugins: unbound://settings/connections/plugins

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.server-chrome` active; server service/socket status read-only; a native screen RPC status if exposed. Don't start a stream or click as a check without consent.

Who does what: Operator provisions the add-on/transport; person taps **Take over**/handles consent and **Done**; agent requests the take-over card when needed.

Data and state: The browser profile/desktop stays at the server; authorized viewers can see sensitive screen material, so restrict who can reach the server. The Mac stream sends screen images to the viewer through the private server.

Not verified: Live stream/control, noVNC, Mac stream, and fresh deployment; confirm on an isolated server with a disposable browser window.
