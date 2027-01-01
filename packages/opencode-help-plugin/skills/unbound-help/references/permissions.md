# Approve what agents do

Controls what agents may do through in-chat approval cards and saved rules, separate from macOS and iOS device permissions.

Status: Works right after install, A few taps — A few taps after pairing; Works right after install with default rules on a new Mac workspace (full access by default; asks before reading `.env` and before selected destructive commands).

Devices: Mac, iPhone, iPad; agent cards also on companion Watch.

You need: Online chat; no separate fee. About 1 minute per decision.

## Steps
- When an agent asks, open the original chat/task, inspect **Details**/**Show full command and details** and what **Always allow** covers.
- Choose **Allow once**, **Always allow**, or **Don’t allow** (optionally **Say what to do instead**, then confirm).
- To change saved grants: **Settings** → **Permissions** (or project **Project permissions**) → find **Always allow** → choose another policy or **Remove**.
- To add a rule on Mac: **Settings** → **Permissions** → **Add a rule**.
- On a new Mac workspace, starter rules ask before recursive `rm`, `find -delete`, force push, `git reset --hard`, `git clean -f`, deleting a GitHub repo, erasing disk, and sending iMessage; change them there.

## Check that it worked
**Allow once** acts once and doesn't create a standing grant; **Always allow** appears under saved permissions and can be revoked; a harmless requested action behaves as set.

## If something goes wrong

- Details cut off → open **Details**/**Show full command and details** before approving.
- Prompt offline/pending → reconnect or **Try again**, and confirm the server's current request instead of double-submitting.
- Missing grant → check project vs global scope. iOS/macOS system permission still missing → fix it in device Settings (see `mac-access`/`permissions` OS steps).

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Permissions: unbound://settings/permissions
- Project: Project permissions: unbound://settings/project/permissions

## Agent notes

Check first (read-only): Read `GET /api/permission/saved` with `location[directory]` set to the project’s absolute path and `projectID` set from the confirmed conversation. This endpoint does not return `location.directory`; verify the `projectID` on any returned rules instead. Read-only inspection should not approve anything.

Who does what: Person makes approval/“Always allow” decisions; agent can explain the action, show details, and inspect existing rules.

Data and state: Rules/grants live in OpenCode on the server; approval choices apply to server tools and project folders. Device permissions are separate.

Not verified: Physical-device approval cards and saved-rule editing; confirm with a harmless command on a disposable project.
