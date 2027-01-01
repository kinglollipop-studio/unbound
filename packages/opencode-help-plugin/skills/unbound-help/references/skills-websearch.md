# Use skills and web search

Uses installed skills for repeatable tasks and lets the server search the web with a configured search provider.

Status: A few taps, Needs a server — A few taps once present/configured; Needs a server for server search config; provider/tool usage may bill.

Devices: Mac, iPhone, iPad on a compatible server.

You need: Server skill/plugin or installed skill files, and a search provider configured on the server for web search. About a few taps; install/search setup 2–10 minutes.

## Steps
- Inspect/discover existing skills under **Settings** → **Connections** → **Skills** → **Your skills** or **Add a connection or skill**.
- Install a skill/plugin from the directory if offered, wait for active.
- In chat, type `/` → **Skills** → choose the named skill, or just ask for the task.
- For web search, open **Settings** → **Connections** → **Apps** → **Web search** and configure/observe the selected server's search option; ask a harmless question that needs sources.

## Check that it worked
The skill appears in `/` → **Skills** and runs; web search returns sourced results and the provider is shown/configured.

## If something goes wrong

- Skill absent → confirm it's installed for this server/project and the project permission allows it; manual `/` selection is separate from automatic discovery.
- Web search unavailable → check server search configuration and API/provider credentials, then retry a harmless query.
- A provider charge can occur even when the skill/instructions are free; check the provider.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Connections: Skills: unbound://settings/connections/skills
- Connections: unbound://settings/connections

## Agent notes

Check first (read-only): Read `GET /api/skill` and `GET /api/websearch/provider` with `location[directory]` set on both to the project’s absolute path. Verify that each response’s `location.directory` matches before reporting discoverable skills or the search provider.

Who does what: Person chooses/approves paid search provider or installs a skill; agent can inspect available skills and use them.

Data and state: Skill instructions come from the server/project; search queries go to the configured search provider.

Not verified: Live search provider config and directory skill install on the public server; confirm with one harmless query and one skill run.
