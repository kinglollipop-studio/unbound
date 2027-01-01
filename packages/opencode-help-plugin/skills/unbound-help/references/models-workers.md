# Make a page with a helper

Chooses which models and agents the coordinator and workers use, and lets the coordinator hand work to child tasks.

Status: A few taps — A few taps after server/provider setup.

Devices: Mac, iPhone, iPad.

You need: Online host, a working model, and the **Unbound Coordinator** plugin for the built-in role behavior (seeded on a new local Mac workspace; not automatically added to an existing remote server). Separate worker model calls use the selected provider's quota/API rates; there is no universal “one task = one credit” conversion. About 1–3 minutes to set choices or start a task; runtime varies.

## Steps
- Server defaults: **Settings** → **Models & agents** → **Default coordinator** → **Agent** / **Model** for new chats that follow server settings.
- For a project: open the project/channel name or icon → **General** → **Coordinator** → **Agent** / **Model**; **Workers** → [role] changes future workers.
- For only this chat: **Model and agent for this chat** → **Agent** / **Model**; **Same as project ([agent])** is a chat action where offered, not a model reset.
- To delegate, tell the coordinator the goal/limits/what good looks like, or open **Tasks** in the conversation, type in **Add a task…**, and press its up-arrow (**Start task**).
- Open the task row to verify its parent conversation/model and wait for its report.

## Check that it worked
The task appears as a child of the intended conversation, runs with the chosen model, and reports a result back to the parent.

## If something goes wrong

- Model/effort unavailable or picker offline → reconnect, confirm it's enabled for that folder, pick another listed entry.
- Project preference saved but chat switch unconfirmed → use **Try again** in Coordinator (or **Refresh** in chat when verification only).
- Pending task says “delivery is unconfirmed” → **Retry task delivery** (it checks the same task rather than creating another).
- Missing built-in roles on a remote host → check **Connections** → **Add a connection or skill** → **Plugins** → **Unbound Coordinator** with the server owner; don't install a second coordinator over an active one.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Models & agents: unbound://settings/models
- Project: This coordinator only: unbound://settings/project/coordinator
- Project: Other models: unbound://settings/project/models

## Agent notes

Check first (read-only): Session list/thread APIs show parent/child sessions and task state; `GET /api/agent` lists agents, `/api/provider`/model endpoints show models, `/api/plugin` confirms `unbound.coordinator` active. Read-only.

Who does what: Person chooses a model/goal or confirms a task; agent/coordinator can launch tasks within granted permissions and inspect results.

Data and state: Prompts/context go to the selected provider(s); child tasks and results stay with the conversation on the server.

Not verified: A live multi-worker task on the signed app/remote server and coordinator plugin installation on an older server. Confirm by delegating a harmless read task and watching it appear/return in **Tasks**.
