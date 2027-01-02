# Schedule a task

Runs a prompt in a chosen conversation at a set time or on a repeating schedule while the app is closed.

Status: A few taps — A few taps on a server with native schedules enabled.

Devices: Mac, iPhone, iPad can create/manage; runs on the server.

You need: Online compatible server, target conversation, and usable model; no scheduler fee shown. About 2–5 minutes.

## Steps
- Open the project/channel name or icon → **Schedules** (Settings search also matches “Scheduled tasks”) → **New schedule** → **Name**, **Prompt** (“What should Unbound do?”), then choose **Once**, **Every day**, **Weekdays**, **Weekly** or **At intervals**. For any other timing, open **Advanced** and enter a **Cron expression**.
- Set **Time zone** where shown and **Save**.
- Open an existing item for **Run now**, **Pause**/**Resume**, or **Delete schedule**.
- Test with a benign near-future run and confirm one message appears in the originating conversation.

## Check that it worked
The schedule row shows the intended time/zone, **Run now** or a near-future run adds one message to the target chat, and pause stops further runs.

## If something goes wrong

- Invalid timing/time zone → fix **When**, or the **Cron expression** under **Advanced**, and save again.
- No capability/403 → enable native automation on the server.
- Save unconfirmed → inspect the schedule list instead of creating a duplicate.
- Not every existing Code Mode/shell/event schedule type can be created in this editor; MCP events need provider event support.
- Adding a connection alone does not schedule checks.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Project: Schedules: unbound://settings/project/schedules

## Agent notes

Check first (read-only): `GET /api/experimental/automation` (read-only) lists schedules and state; session/target chats via read APIs. Don't run/create/delete from a check.

Who does what: Person chooses what/when and confirms recurring actions; agent can propose a schedule or inspect existing ones.

Data and state: Schedule definition and runs live on the server; prompts/results go to the target chat and its selected model/provider.

Not verified: Live scheduled firing, DST/time-zone behavior, and native automation availability on the public server build; confirm with a near-future disposable schedule and a timezone boundary test.
