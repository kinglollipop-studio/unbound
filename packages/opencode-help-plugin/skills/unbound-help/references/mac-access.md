# Control your Mac

Lets agents see and control a Mac through a desktop tool, using the macOS permissions you grant to Unbound on that Mac.

Status: A few taps, Needs a server, Advanced — Needs a server; Advanced to set up and a Mac host; permissions are A few taps once the MCP/helper exists.

Devices: Mac host; agent can be prompted from any paired client.

You need: On the target Mac, **Settings** → **Permissions** → **This Mac** → **Allow Mac access** and explicit macOS permissions for the component actually used: **Screen Recording**, **Accessibility**, **Contacts**, **Messages** automation, and **Full Disk Access** where applicable. A compatible desktop-control MCP must be installed/configured on the server; the permission switch alone does not provision it. About 15–45 minutes for host/MCP/permissions; host/model fees may apply.

## Steps
- Install/configure the desktop MCP on the OpenCode host and ensure the Mac helper is installed (the ready-made Mac app includes it).
- On the Mac open **Settings** → **Permissions** → **This Mac** → **Allow Mac access**.
- Grant **Screen Recording** and **Accessibility** to the actual binary/component used, plus **Contacts**/**Messages**/**Full Disk Access** only if needed.
- If a chat card says “Allow Unbound to …”, choose **Allow** or **Open System Settings**, then **Try again**.
- Test a visible, harmless app action (for example read a window title or click a non-destructive control).

## Check that it worked
The Mac permission page shows the required permissions granted, and a harmless visible action works; a denied permission produces a card naming the exact permission and Mac.

## If something goes wrong

- No picture/access → check Screen Recording for the correct binary and login session; macOS can cache old answers, so relaunch/recheck.
- Click/type has no effect → check Accessibility and re-inspect.
- Nothing available → verify the private transport and actual MCP installation, not just the switch.
- Wrong Mac named in the card → open Unbound on that Mac.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Permissions: unbound://settings/permissions

## Agent notes

Check first (read-only): App/helper-only; `GET /api/mcp` shows whether a desktop MCP is configured, but cannot read macOS permissions. A harmless tool call may return `permission_missing: <name> on <mac>`; don't approve on the user's behalf.

Who does what: Person turns on **Allow Mac access** and grants macOS permissions in System Settings and any app card; agent can check MCP presence and use granted tools.

Data and state: Screen images, contacts, messages, and actions are read/performed on the Mac and can reach the OpenCode server/model. macOS permission grants belong to the helper/app on that Mac; the server API cannot read them remotely.

Not verified: Clean Mac host desktop-control flow, macOS prompts, and binary identity matching; confirm with a disposable app action and one permission denial/allow cycle.
