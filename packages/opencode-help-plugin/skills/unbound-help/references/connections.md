# Add connections and plugins

Finds and adds outside services, MCP apps and server plugins so agents can use their tools.

Status: A few taps, Needs an account, Needs a server — A few taps for a service with an existing account; Needs an account; Needs a server for server-side plugins/credentials.

Devices: Mac, iPhone, iPad.

You need: Reachable compatible OpenCode server; provider account only if the service asks; about 2–5 minutes on an existing account. No fee is collected in the flow; each provider/connector/model bills on its own terms. The directory is a catalog of presets/guides, not preinstalled paid subscriptions or a guarantee that every third-party label is available.

## Steps
- Tap the house → **Settings** → **Connections** → **Add a connection or skill** (the grid shortcut is another entry).
- Search **Search connections, plugins & skills**; choose a service (or category **All** / **Models** / **Plugins** / **Skills** / **Design & media** / **Developer** / **Productivity** / **Search & research**), then **Connect**.
- To add a custom remote MCP endpoint: + / **Add connection** → **Name**, **Address, starting with https://**, **Add**.
- On a connected-app row or its more menu, choose **Sign in** when offered; follow the provider's browser flow, approve only the listed access, and return.
- Use **Continue**, **Open sign-in**, or **Continue sign-in** as offered; device-code/copied-response methods are provider-specific.
- A server key form uses **API key** → **Save API key**; never paste keys into chat.
- For plugins: **Plugins** category → plugin details → **Install**; wait for **Installed** and a matching loaded version.

## Check that it worked
The row shows **Connected**/**Installed**, and a harmless read through the actual tool returns the expected data (not merely an OAuth success screen).

## If something goes wrong

- **Sign-in unavailable** → check whether OpenCode/the provider supports an auth method.
- Failed/expired sign-in → reopen **Sign in**, check account/org/grants.
- Not loaded → **Refresh connections**, **Details** → **Refresh connection**/**Reconnect**.
- Settings can't be written → an add may be runtime-only and disappear after restart; **Configured in OpenCode** is not proof of live connection.
- Plugin says **Configured** (saved but not loaded) or **Failed to load** → read **What OpenCode reported**, use **Check status**/**Refresh**; **Managed elsewhere** → don't overwrite another manager.
- Removing a runtime connection doesn't revoke upstream access at the provider.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: unbound://settings/connections
- Connections: Models: unbound://settings/connections/models
- Connections: Plugins: unbound://settings/connections/plugins
- Connections: All: unbound://settings/connections/all

## Agent notes

Check first (read-only): Read `GET /api/mcp`, `GET /api/mcp/resource`, `GET /api/plugin` and `GET /api/skill` with `location[directory]` set on each to the project’s absolute path. Verify each returned `location.directory` matches before reporting status. A harmless tool read can confirm access. Never echo tokens or config secrets.

Who does what: Person signs in/approves OAuth or enters keys; agent can install a plugin where permitted, read status, and run a harmless verification.

Data and state: OpenCode on the server stores credentials/authorization and runs tools. Data returned by a connected service may be used by the selected model; review each service's access screen.

Not verified: Live OAuth for each preset and exact third-party button labels; confirm one service end-to-end and run a harmless read.
