# Use a backup model

Sets a backup model that can take over when a model fails, and chooses what happens when a readable plan limit is reached.

Status: A few taps — A few taps after providers/plugin; no backup model is selected by default.

Devices: Mac, iPhone, iPad.

You need: Online OpenCode with the **Unbound Fallback** plugin (seeded on a fresh Mac workspace; programmatic project overrides require a compatible plugin/RPC version) and a second connected/reachable model. About 1–3 minutes. The backup provider may bill its quota/API rates and receives the request/context when used.

## Steps
- Server default: **Settings** → **Models & agents** → **Default coordinator** → **Backup model**.
- Project: [name/icon] → **General** → **Coordinator** → **Model** → **Backup model**, or **Workers** → [role] → **Backup model**; picker can inherit or choose **No fallback**.
- Pick a genuinely different available model/effort and reopen to verify.
- For plan policy: **Settings** → **Plans and limits** → **When a plan runs out** → **Ask me** / **Use the fallback** / **Keep going** (may appear under **Models & agents** when the Limits page is absent but Fallback supports the policy).
- **Keep going** requires explicit confirmation.
- Test with an isolated/simulated failure if possible and look for **Switched to [model]** / **Back to [model]**.

## Check that it worked
The selected backup is saved and, when the primary fails in scope, the conversation switches and later returns; plan-exhaustion policy matches your choice.

## If something goes wrong

- No **Backup model**/project override → confirm plugin active and version supports scoped RPC; old/absent remote plugin isn't replaced by app logic.
- Same model/unavailable model/effort → choose another usable model.
- Failure outside the hook scope or backup provider also down → no switch is guaranteed; read the error before retrying.
- If credits matter, watch actual usage: **Ask me** is the starting policy for known limits and cannot pause when usage is unreadable; replies already in flight may still use credits.
- **Use the fallback** asks when no usable fallback; **Keep going** can spend bought OpenAI ChatGPT credits.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Models & agents: unbound://settings/models
- Plans and limits: unbound://settings/usage
- Project: Other models: unbound://settings/project/models
- Project: This coordinator only: unbound://settings/project/coordinator

## Agent notes

Check first (read-only): `GET /api/plugin` for `unbound.fallback` active; `GET /api/config`/model settings read-only for selected backup/policy; do not cause a failure or spend credits to check.

Who does what: Person chooses backup/policy and accepts credit spending; agent can inspect status and explain the tradeoff.

Data and state: Requests/context go to whichever provider handles each attempt; policy/selection is stored in OpenCode on the server.

Not verified: Real failover and plan-limit switching with live providers; confirm on a disposable project with a simulated/provider error and watch the switch UI.
