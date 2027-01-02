# `@unbound/opencode-fallback` 0.2.24

An opt-in plugin for stock OpenCode. When an agent's model fails, the conversation moves to that agent's fallback model and answers the same message. When a plan runs out, the conversation pauses and asks first.

OpenCode does the work. The plugin's `retry` hook calls OpenCode's own `switchModel`, then asks OpenCode to repeat the step. The transcript shows OpenCode's usual model change.

## When it moves

- **The model fails.** For example, it can't be reached, is out of memory, needs a sign-in, is missing, or has too many requests. A brief error gets one of OpenCode's own quick retries first. A hosted service gets two, also for a lost connection.
- **The model failed recently.** Other conversations skip it for 10 minutes. After a lost connection, an overloaded service or too many requests it's 2 minutes, and after a used-up plan 60. An error about what one conversation sent makes only that conversation skip it. The first message after that goes back to the chosen model.
- **Unless the owner picks it.** A picked model is always tried. If it fails again, the fallback takes over again. A good answer from the model in any conversation, a new sign-in or another account also ends the wait.
- **The computer is asleep.** Models on a private network get a 3-second connection check. When it fails and a fallback is available, the fallback takes over without a second connection check.

It never moves when the model declined the content, when the conversation is too long (OpenCode compacts it), or when both models fail. Finished commands don't run again. The `proactive` agent skips a run rather than use the default fallback, so it needs its own choice.

### OpenScale DeepSeek capacity

Set `"waitForOpenScaleCapacity": true` in this plugin's options to keep any OpenScale Unlimited plan's `deepseek/…` model (provider `openscale-plan`, or any provider whose key starts `sk-openscale-plan-`) on the plan when its stream reports `model_at_capacity`. OpenCode keeps the turn open and retries the failed step; the plugin only lengthens the native retry delays. Ten retries span about 15 minutes of waiting, plus time spent on the requests. This error never switches models or marks the model unavailable to other conversations. If the retries run out, OpenCode shows the failure; the plugin does not send a new prompt or reopen a stopped turn. Other errors keep their existing behavior. Remove the option to restore the previous policy.

Matching context-compaction requests use the same retry policy. OpenCode 2.6.7 and 2.7.0 do not pass the `Retry-After` response header through to this HTTP 200 stream error; if OpenCode supplies a longer delay, the plugin keeps it.

### OpenScale worker placement (off by default)

Set `"placeOpenScaleWorkers": true` in the plugin options alongside `"waitForOpenScaleCapacity": true`. This lets a new native `subagent` tool worker on `openscale-plan` start on the same model on `openscale-plan-2`, including when its coordinator uses another provider. It never places work in the reverse direction. A project on plan 2, a worker starting on another provider, and a project worker whose fallback is explicitly off keep their existing behavior.

An explicit `openscale-plan/model#effort` tool model is eligible and keeps the same model and effort. For a launch without an explicit model, an applicable project backup may set the effort; otherwise the new worker also keeps its original effort. The alternate must offer the model and effort and use a distinct plan key. The main chat's selection does not change.

The hook chooses before OpenCode creates the worker, with one 250 ms budget for all placement lookups. It keeps the original selection unless this server sees the plan's full number of outstanding requests or reservations on plan 1 and room on plan 2. The per-plan capacity comes from Unbound Limits' `getPlanAgents` RPC, which learns OpenScale Unlimited's Lite/Plus/Pro/Crew size from the plan key (16 for both plans until it arrives or when Limits is unavailable). The first worker uses the known 16-agent default at once; placement never waits for the cold lookup and learns the real number in the background. Choosing and reserving happen together, so launches in a batch see each other's reservations across folders. A new request replaces any older attempt of the same kind for that session that never reached response headers; responding streams still count. Completions, stops, and restarts clear the relevant estimates. Two full plans, a broken counter, a timeout, or an unavailable backup leave the worker on home with normal waiting. The placement hook never forces a compaction or sends the fail-fast header.

If a native follow-up repeats the same model on `openscale-plan`, a previously placed worker that still uses that model on `openscale-plan-2` stays there. The record survives restart, the settings off switch, and Fallback's own failover and recovery. An explicit change to another model or provider clears it and goes through normally. The `plan_slots_busy` wait applies only to placed workers and, while placement is enabled, workers whose configured fallback is the other plan and whose project isn't pinned to plan 2. The original DeepSeek `model_at_capacity` wait is unchanged.

Each completed spill logs its time and both local counts, with no conversation data. Requests from other clients are invisible to these estimates. A direct child-session create or a separate worker mechanism that bypasses the native `subagent` tool is not changed by this option.

To stop new placements without a reload, write `{ "settings": { "placeOpenScaleWorkers": false } }` with the `unbound.fallback` `updateFallbacks` RPC. `true` resumes placement while the plugin option is enabled. This override does not change a worker's selected model or any plan wait setting.

## When a plan runs out

With Unbound Limits 0.1.4 or later and a Claude model pinned to the second account, limits and saved choices apply to that account only. For two Claude models, Fallback checks the provider, model, and selected variant settings. It skips the switch if their configured account directories or endpoints differ, the account can rotate, or credential overrides make the account uncertain.

At 100%, the conversation pauses before its next request and asks with OpenCode's own question card, which also alerts the owner's phone. This covers every provider that [Unbound Limits](../opencode-limits-plugin/README.md) can read, and any provider that refuses a request because the plan is used up. A Google refusal only counts when it says that the monthly allowance is used up, because OpenCode reports a model outside the plan the same way.

- **Switch** moves the conversation to its fallback. It returns after the reset.
- **Wait** stops the turn. It carries on by itself after the reset, also after a server restart. A new message asks again.
- **Use credits** is offered only when the provider reports credits. It covers the limit the question named. When another limit of the same provider runs out, it asks again.

### When credit runs out

A provider that refuses because its pay-as-you-go credit is empty has no reset time. Its question says it is out of credits and offers **I've topped up, try again**, **Switch** (when a fallback is available), and **Wait until I top up**. It never says to wait for a reset or offers purchased credits.

- **A new message tries once.** Sending a new message to a waiting chat, including a paused subagent (or any chat on that provider), lets one real request through. If it works, the hold ends for every conversation on that provider and paused chats and subagents carry on by themselves; a pending card in another chat is released so its request goes through instead of being cancelled into stop. For a second Claude account, a success clears only that account's waits. If it is refused again, the card says it is still out of credits and keeps the work paused.
- **The card's retry sends once.** **I've topped up, try again** sends the held message. If it is refused again, the same "still out of credits" card appears.
- **A readable balance ends it too.** Unbound Limits reporting a balance above zero also clears the hold. An empty wallet never pauses or blocks a request by itself: only the provider's refusal does, and a flat plan's wallet never matters. A request without a hold does not read balances; a held provider's known balance is read without waiting while a refresh runs in the background. Subscriptions with a known reset time keep their usual behaviour, and nothing spends purchased ChatGPT credits by itself.
- **Waits don't outlive a refill.** A successful request clears the old wait choice and waiting pause, so the next time credit runs out the owner is asked again. If some sessions in a waiting group have worked since, only the still-waiting ones keep their resume record, including the parent of a paused child; only a successful finished turn counts as having worked, not viewing or changing metadata. After installing this version, leftover waits whose conversation has worked since, or that were left behind while `planLimit` was `"continue"`, are cleared quietly by themselves.

The answer covers the whole project until the plan is available again. Folders without a repository share no project, so each conversation there asks for itself. A subagent's question appears in its main conversation. An agent without a usable fallback can't follow a project's switch, so it asks for itself, and that answer leaves the others switching. Skip or Stop ends the turn without choosing.

A request already running at 100% finishes, and may use credits. A plan that can't be read is never paused. The `proactive` agent never asks: it moves to its own fallback, or skips its run without one. If the plugin itself has an error, the message goes out on its current model. Only when the plan is known to be used up is it held and tried again, so it never spends credits by accident.

## Settings

Settings live on the server. An agent without its own choice uses the default.

```
getFallbacks {}                                 -> { revision, settings }
updateFallbacks { settings, expectedRevision? } -> { ok: true, revision, settings } | { ok: false, error }
getChanges { sessionID }                        -> { changes: [{ at, from, to, fromName, toName, reason }] }
getPauses {}                                    -> { pauses: [{ sessionID, provider, model, project, state, since, resetAt }] }
event "pause"                                   -> { sessionID, provider, state }

settings: { fallback: "provider/model#variant" | null, agents: { [agent]: model | "off" | null }, planLimit: "ask" | "fallback" | "continue" }
reason:   limit | sign_in | unreachable | memory | failed | resting | recovered
state:    asking | waiting, and in the event also cleared
```

In an update, `null` removes an agent's own choice. `#variant` is optional.

### Project backup models

A project can override the backup for each visible agent except Proactive. A project model replaces only that agent's server choice; `"off"` disables its backup in this project, and `null` removes the override so the server choice applies again. The server's plan-limit and account rules still apply.

Changing a backup affects future failover. A conversation already on a backup stays there until its original model recovers or the owner picks another model or effort.

```
getProjectFallbacks { projectSessionID }
updateProjectFallbacks { projectSessionID, expectedRevision?, settings: { agents: { [agent]: model | "off" | null } } }
```

Both return `{ projectSessionID, revision, settings, projectAgents }`. The revision belongs to this project, `settings` is still server-wide, and `projectAgents` includes only explicit overrides. Updates also return `ok: true`. A rejected request returns `{ ok: false, projectSessionID?, error }`, including `settings_conflict` for a stale revision. Use `getFallbacks` to display server defaults if the project method isn't supported; never retry a project write with `updateFallbacks`.

Use the native root session ID, not a folder or Git project ID. Children and forks follow their native parent or fork origin, including a worker moved to another worktree. An independent worktree session with no native link does not pick up the original project's backup.

To let one project keep going into credits without a question, list its OpenCode project ID or folder in the plugin's options. Its worktrees and subagents count when they share the project ID.

```json
{ "package": "file:///path/to/opencode-fallback-plugin", "options": { "keepGoing": ["/srv/projects/example"] } }
```

## Known limits

- A conversation that followed the default model is pinned to it after it returns from a fallback.
- Claude Agent models retry a rejected key inside Claude Code for more than a minute before OpenCode sees the failure.
- A fallback with a smaller context window can make a long conversation compact.

## Verification

```sh
node --test pause.test.mjs
python3 -B test_fallback.py --opencode /path/to/opencode-2.6.7
python3 -B test_fallback.py --only refill --opencode /path/to/opencode-2.7.0
python3 -B test_fallback.py --only capacity --opencode /path/to/opencode-2.7.0
python3 -B test_fallback.py --only placement --opencode /path/to/opencode-2.7.0
python3 -B test_claude.py --opencode /path/to/opencode-2.6.7 --claude /path/to/claude
```

The test starts a temporary OpenCode with scripted models. It makes no outside requests.

## Follow model settings in existing work

On stock OpenCode 2.7.0, changing the configured default or an agent’s model
updates conversations in that configuration scope. Running and queued work is
checked without scanning finished conversations. An idle conversation is
checked when it next receives a prompt. A model explicitly supplied in a
native subagent continuation or separately selected in the conversation after
the settings change takes precedence, until the next settings change. A
settings update does not interrupt a running step. Stock scheduled automation
uses the synthetic inbox rather than prompt admission. The plugin checks that
inbox event and the step boundary, but a timer fired immediately after a save
can start its first step on the previous model.

A worker started with a model named for its job keeps that model when the
setting of its kind changes. A model named for one follow-up counts for that
follow-up; the next one without a name returns to the setting. A worker that moved to its own worktree starts its
helpers on the project's model for their kind, not on the main one.

The plugin uses the native configuration, active-session and session-model
APIs. A managed OpenCode service uses its own private local registration. A
foreground `serve --port` with `OPENCODE_PASSWORD` also works. The connection
stays on literal loopback and the plugin never copies the service password to
its settings or logs. Without a compatible local API, existing fallback
behavior continues. The first read establishes a baseline rather than changing
unrelated existing selections. Route changes are taken from native decoded
settings documents, not inferred from the runtime agent catalog during reload.
An existing source that temporarily fails to load does not advance the baseline.
Model choices supplied only by a custom agent file or plugin are not settings
changes. To turn off only this behavior, set `"followModelSettings": false`
in this plugin’s options.

When an actual settings change moves work that was running or queued, a
compatible app can show one quiet notice in the project's main chat. An
expiration that restores a configured model through the same settings file
takes the same route. No native question or prompt is sent. Finished work
that is picked up later does not add a notice to the main chat. The notice
survives restart, and **Keep the old model for these** applies only to the
recorded selections that still match their settings round and native model
change. OpenCode 2.7.0 does not expose an atomic conditional model switch:
the plugin rechecks the current selection immediately before switching, but
cannot make that call atomic with simultaneous native picks. A notice names
only changes for which the old model can be proved. An unknown billing
arrangement is not labeled as pay per use.

The location-scoped `unbound.fallback` RPCs `getModelSettingsNotice` and
`keepModelSettingsNotice` read and restore the record. The `modelSettingsNotice`
event is only an invalidation; fetch the latest record on reconnect. The
`applyProjectModelSettings` RPC lets the app's settings-save flow apply a
verified Coordinator model change through the same route. Ordinary model
picks still use OpenCode directly.

`node --test settings-routing.test.mjs model-settings-notices.test.mjs` checks
scope, precedence, the active/queued inventory, and the stored restore record.
