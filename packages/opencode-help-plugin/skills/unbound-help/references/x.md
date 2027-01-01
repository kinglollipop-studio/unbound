# Read and search X

Reads and searches X, and can check for new posts on a schedule within a local monthly spending cap. It does not post or like.

Status: Needs an account, Advanced — Needs an account and a server; Advanced to set up.

Devices: Mac, iPhone, iPad via configured OpenCode server.

You need: Server operator adds `@unbound/opencode-x`; you need an X developer app/credentials (consumer key/secret or Bearer token) and API access. About 5–15 minutes after getting keys. X API is pay-per-use credits; Unbound's local monthly cap is separate from X billing. The package documents **Settings** → **Connections** → **Add a connection or skill** → **X**, but this is not a static preset/clean-install tile; verify it renders with the matching server + app.

## Steps
- After the operator enables the package, open **Settings** → **Connections** → **Add a connection or skill** → **X** (or search X) and use the server-offered credential method (consumer key/secret or Bearer token) / **API key** → **Save API key** if shown; never put keys in chat.
- Ask for a small read only with spending consent, or use a zero-spend status check. `x_settings` can open a limit card and report connection in supported clients.

## Check that it worked
Connection is reported and a small read/search returns posts; the local spending counter respects its cap.

## If something goes wrong

- API auth rejected → check key format, app permissions, and X API access. `limit_reached` → wait or deliberately change the cap; don't blindly retry.
- No new results → check query/time window vs cap.
- If the tile is absent, the server package isn't installed or this app's directory doesn't list it.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: X: unbound://settings/connections/x
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.x`; native status tool / `x_settings` if exposed; read-only status (no spend) first.

Who does what: Person creates X developer credentials and approves spending; agent can read/check status within the cap.

Data and state: Queries and results go through X to the server/model; credentials live with OpenCode on the server; local accounting applies only to reads through this plugin instance.

Not verified: Clean-install tile rendering, key flow, and a live X API read; confirm on a disposable X app/account with a small cap.
