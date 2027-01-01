# Set a goal

Gives a conversation an objective that keeps running in rounds until it is complete, paused or cleared.

Status: A few taps — A few taps on a conversation with a working model.

Devices: Mac, iPhone, iPad.

You need: Online conversation and usable model; long runs consume model quota/API usage, so set a clear objective. About 1 minute to set.

## Steps
- Open the conversation's settings → **Goal**.
- Enter **Goal** (prompt **What should be finished?**), then choose **Start goal** (or **Replace goal** when changing an active/complete goal).
- Watch [completed] of [total] rounds and stalled-round count.
- Use **Pause**, **Resume**, **Change**, or **Clear** (confirm **Clear goal**).
- A goal pauses after 50 rounds, after 3 rounds without progress, after 30 minutes of waiting, when the server restarts, or when you stop the conversation; **Resume** starts a fresh limit.
- Removing the goal stops automatic follow-up and keeps chat history.

## Check that it worked
The goal card shows the objective, rounds increase as it works, and it completes or pauses with a clear reason.

## If something goes wrong

- Goal paused → read the reason and **Resume** if appropriate; a stalled goal may need a narrower objective or human input.
- Server restarted → resume.
- Over-long objective → shorten below the displayed character limit.
- Goal page says **Open a conversation to set its goal** → open a conversation first.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Project: Goal: unbound://settings/project/goal

## Agent notes

Check first (read-only): Read the conversation goal via session API/native goal status if exposed; don't start/pause/clear from a check.

Who does what: Person sets/approves the objective and spending; agent works toward it and reports pauses.

Data and state: Goal text/state and follow-up rounds live in OpenCode on the server; prompts and results go to the chosen model. Clearing the goal keeps history.

Not verified: Live long-running goal and pause/resume boundaries on the signed app; confirm with a small disposable goal and observe **Resume**.
