# Get briefings and check-ins

Turns on optional server-side morning briefs, check-ins and suggested tasks built from Everything, connectors and notifications.

Status: A few taps, Needs a server, Advanced — Needs a server; then A few taps after package/model; Advanced to enable on an older/remote server.

Devices: Mac, iPhone, iPad (server-side; push alerts require iPhone/iPad + relay).

You need: Native scheduled runs, an **Everything** conversation, a chosen background model (and optional backup), and optional authorized mail/calendar/texts connectors plus push. **Unbound Proactive** is staged on a fresh **Run on this Mac** workspace, but that is not an enabled job or linked accounts; remote pairing doesn't install it. About 5–15 minutes after prerequisites. Model/connector billing applies to permitted use; context can include mail/calendar/texts and goes to the model.

## Steps
- Open **Everything** once.
- Go to **Settings** → **Proactive**; if the server lacks the plugin, choose **Set up Proactive** → **Install** (or install via Connections → Plugins).
- Pick **Model** and optional **Backup model**, choose **Turn on**, enable **Morning brief** and set its **Time (…)**, optionally **Check-ins** → **Times**, **Suggestions for new texts**, **Flag stuck work**, and **Quiet hours** with **Questions**/**Approval requests** exceptions if shown.
- Use **Pause**/**Resume** to stop/continue checks.
- Check **Tasks** (clear the search to see the Proactive section) and **Everything** for results; a separate composer action **Catch me up** asks for a manual summary.
- Review a suggestion and use **Start** only if you want a task; it does not authorize sending, buying, or deleting.

## Check that it worked
The settings show active Proactive with the intended model/time, **Run now**/a test period produces an entry in **Everything**/the Proactive section, and quiet hours hold checks; otherwise inspect schedule and next run.

## If something goes wrong

- No results → confirm **Everything** exists, the package is active (not merely saved), and native automation is enabled.
- Model unavailable/allowance exhausted → choose an eligible model/backup; don't assume an unapproved billed fallback.
- Missing mail/calendar/texts in brief → authorize the connector for that service.
- Quiet hours suppressing → check times/exceptions; push absent → see `notifications`.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Proactive: unbound://settings/proactive

## Agent notes

Check first (read-only): Read `GET /api/plugin` with `location[directory]` set to the project’s absolute path and verify the response’s `location.directory` before checking for active `unbound.proactive`. Use `unbound_proactive_scan` or the plugin’s settings read surface if available; do not start tasks or send messages.

Who does what: Person chooses model/times/connectors, approves accounts, and reviews suggestions; agent can run read-only scans and draft suggestions.

Data and state: Briefs/check-ins run on the server; selected mail/calendar/text context and prompts go to the chosen model; push alerts go through Apple and your relay. Suggested tasks are stored in project plugin storage and only start when you press **Start**.

Not verified: Live scheduled/overnight behavior, actual mail/calendar/text ingestion, and plugin install on the public server; confirm with a test schedule and a sandbox model.
