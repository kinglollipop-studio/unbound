# Connect Gmail and apps

Connects Gmail, Google Calendar and other app accounts through Composio so agents can read or act on the data you allow.

Status: Needs an account — Needs an account.

Devices: Mac, iPhone, iPad via OpenCode.

You need: Composio account and separate Google/other service grants for each linked app; network access from the server. About 3–8 minutes per service. Google may bill storage/Workspace and Composio bills its own usage/features (free Hobby tier exists; paid tiers for more); exact prices not verified.

## Steps
- **Settings** → **Connections** → **Add a connection or skill**; search Gmail, Google Calendar, or **Composio**; choose **Composio** → **Connect** → **Sign in** when offered.
- In the provider flow authorize the individual account and specific service; if an agent returns a consent link, open it in that chat (child links appear under **Tasks**).
- Then ask for one known message/event/file as a read-only test without sending, booking, or changing anything.

## Check that it worked
The specific service is **Connected** and a known message/event/file is returned; a parent Composio connection alone isn't proof the specific Gmail/Calendar grant works.

## If something goes wrong

- Wrong account/consent → reconnect the correct service in Connections.
- Composio **Connected** but no data → check the exact app grant and organization permissions.
- Missing messages/events → check account/calendar selection, scopes, and **Refresh connection**.
- Provider button labels/tenant flows vary and are not verified here.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Composio: unbound://settings/connections/composio
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): Read `GET /api/mcp`, `GET /api/mcp/resource` and `GET /api/integration` with `location[directory]` set on each to the project’s absolute path. Verify each response’s `location.directory` before checking Composio. A harmless tool read confirms account access; don’t send, book or delete.

Who does what: Person chooses services and grants access in the browser; agent can read and take only allowed actions.

Data and state: Data needed for a tool goes through Composio to OpenCode and may be used by the selected model; don't assume on-device processing or a local mail sync.

Not verified: Live Composio OAuth and exact provider consent screens; confirm one harmless Gmail/Calendar read on your own account.
