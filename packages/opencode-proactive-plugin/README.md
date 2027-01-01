# `@unbound/opencode-proactive` 0.5.3

An opt-in plugin for stock OpenCode 2.6.6 or later. It adds Morning Brief, Catch me up, and Suggested Tasks to Unbound. The Everything view combines project results and keeps their channel attribution.

- Briefs and suggested tasks use native session context, decisions, checklists, task outcomes, and working-tree status. Project storage keeps settings and suggestions by directory and channel. Busy projects show evidence from a bounded recent context window and indicate when older conversations or tasks were skipped.
- Choose a configured OpenCode model for optional synthesis, or follow OpenCode's default. Starting a suggestion creates a native child of its destination channel and preserves that channel's configured model.
- Optional synthesis runs when the check finds unfinished work or working-tree changes. Completed tasks and waiting decisions still appear in the native brief. Suggested tasks can be empty when there is no useful follow-up beyond the actions shown.
- A silent check runs only when explicitly requested or scheduled. A visible Code Mode schedule uses its bound OpenCode session and produces zero model calls and chat messages with the default arguments.

  ```json
  { "type": "code", "code": "await tools.unbound_proactive_check({}); return null;" }
  ```

- `getDailyBrief` presents current evidence and task previews on first open. It reads the native workspace without calling a model or starting work. Each preview has a noticed date and proposed steps. Pass the preview's `channelID` and `cardID` to Start, Dismiss, or Snooze to verify and save the requested action.
- Start opens the task on the General agent, so it uses that agent's model instead of copying the main chat's (without a General agent, it still copies it). It records the native child and prompt IDs before delivery. A retry checks the original receipt and avoids creating another child or user turn. `startSuggestion` also takes `prompt`, the text the owner edited; it starts from the `prompt` on the card, and `getOverview` shows `editablePrompt: true`. The safety rules around a background suggestion are added again and cannot be edited away.

- A native context hook can suggest a conversational reply or a task for review when the latest user turn explicitly opts in on an active sidebar channel. It uses the existing reply generation. A useful next step grounded in the conversation can offer up to three distinct choices, such as a reply, a deferral or a task for review. Each conversational choice uses the same text for the label and request. A suggested task requires user review before it can start through OpenCode.

## Scheduled brief and check-ins

`background.mjs` adds two visible schedules to the Everything conversation: **Morning brief** and **Check-in**. They are off until `updateBackground` turns them on with a model. Each schedule runs a small gate that makes no model call. When a run is due, the gate starts the `proactive` agent as a child of Everything. The agent reads connected apps, then posts one message with a notification or stays silent.

- **Reading only.** The agent can use named read actions in Composio (Gmail, Google Calendar and Slack), and read-named tools on the Notion, Linear, Recap, Sentry and iMessage servers. A permission hook refuses everything else, including web and browser tools. A step that needs a change becomes an offer in the message. Everything carries it out after a yes, under the normal approvals.
- **No paid credits.** OpenAI uses purchased credits by itself once a plan runs out. Before each run and each model call (checked at most once a minute), an `openai` model must be signed in with a ChatGPT plan that has used less than 95% of its allowance. The same check comes before a report or a finding wakes a conversation. One without a model of its own follows its agent, then the server's default, and one whose model can't be found isn't woken. Otherwise, or when the usage can't be read, the fallback runs instead; without one that can, the run is skipped and the schedule shows why. Any other provider must be a plan (an OAuth sign-in, Claude, OpenCode Go or Kimi) or a server on the owner's own network. A key that is billed for each use, and a provider that can't be recognized, are refused with `model_pay_per_use`. Where the limits plugin says that such a plan is used up, it counts as `plan_limit`.
- **Mail and calendar come first.** Where Composio is connected, the schedule itself reads the inbox, sent mail and all calendars, page by page and without a model (`apps.mjs`). The agent gets one list: the newest mail of each conversation, without the answered ones. If something couldn't be read or didn't fit, the list says so. Full mail text is refused in bulk, because Composio then cuts the answer.
- **One model.** `model` does everything here: the brief, check-ins, new texts and forgotten work. `fallback` is optional and takes over for all of it while `model` is out of allowance, not reachable, or not loaded. A model on this computer, a private network or Tailscale is asked only while its server already has it loaded, because asking oMLX for a model loads it. With a cloud model, texts and mail go to that provider. A saved `watchModel` from before 0.6.0 becomes `model`, and the old `model` becomes the fallback. The [fallback plugin](../opencode-fallback-plugin/README.md), when installed, gets the same choice for failures in the middle of a run.
- **Conversations:** the brief gets one entry for each main conversation, with its tasks included, so a long job can't push the others out. Channels in the sidebar come first, those with an unread question at the top. At most three other conversations follow. Give a made-up test conversation the metadata `"unbound.test": true` and the brief leaves it and its tasks out.
- **Overnight texts:** with `textsOn`, the brief also gets the unanswered texts that the texts schedule hasn't seen yet. That schedule still makes its cards afterwards.
- **Quiet hours and pause** are checked before the model starts. A check-in that finishes during quiet hours waits for the brief, or for the next check-in when the brief is off.
- **No repeats.** A check-in is dropped when all of its items were raised in the last seven days. The model reuses the keys it is shown, so a different key can still repeat a matter.
- **Server backup** is mentioned in the morning brief only when `/var/lib/unbound-backup/status.json` says it failed, is over 36 hours old or can't be read. The plugin option `backupStatus` names another file.
- **Suggestions** come from the same runs. The agent can leave up to two cards per run in Everything, each with its reason and source, and with no message when it isn't urgent. Start runs only what the card shows, and asks before anything is sent, booked, shared, paid or deleted. At most four stay open, for three days. The next run sees which were started or dismissed. After three dismissals of one kind in 30 days with none started, only urgent ones of that kind are kept. While the schedules are on, the fixed checklist, task and file suggestions are hidden in every folder. A run also sees what the main conversations offered in the last three days, with the owner's answers (`offers.mjs`), so it doesn't offer the same step again.
- **Forgotten work.** See below. `watchOn` turns it off.
- **Settings** live on the server. The app uses the RPC methods below. In a conversation, `unbound_proactive_settings` does the same when the owner asks.

```
getBackground {}                                    -> { revision, settings, lastRun: { brief?, check? }, quietNow, quietAlertsNow, watched }
checkBackgroundModel { model }                      -> { blocked: null | reason }
judgeChange { sessionID, source, watchFor, change, key?, always? } -> { status: queued | duplicate | refused, reason? }
updateBackground { settings, expectedRevision? }    -> { ok: true, revision, settings } | { ok: false, error }
reason: model_not_loaded | plan_limit | model_not_on_plan | plan_usage_unknown | model_pay_per_use

settings: { enabled, paused, model: "provider/model#variant" | null, fallback: same | null, timeZone, briefOn, briefTime, checksOn, checkTimes,
            quietOn, quietStart, quietEnd, quietAllowQuestions, quietAllowApprovals,
            watchOn, textsOn }   times are "HH:MM"; check-ins share the same minute
```

The final message is written by the model selected in Everything, from the background agent's report.

## Quiet hours for notifications

**Quiet hours** (`quietOn`) holds replies, questions, approvals and plugin alerts, even when the background model and checks are off. The same window applies to Proactive. It's off on a fresh setup; saved hours, timezone and exceptions are unchanged when upgrading. `quietAlertsNow` says whether alerts are being held now; `quietNow` describes the Proactive window.

You can explicitly allow all native questions (`quietAllowQuestions`) or all native approvals (`quietAllowApprovals`) through separately. Both are off unless you enable them. An alert labelled “needs attention”, including a task or plan alert, is not an exception. Use the existing `updateBackground` RPC or `unbound_proactive_settings` tool; there is no second schedule to configure.

The push hook saves IDs, kinds and times only, then returns without waiting for quiet hours to end. A one-shot timer handles the local boundary, including clock changes, while a folder is loaded. The same settings maintain one native **Quiet hours catch-up** schedule in Everything, so OpenCode can wake a folder even after all folders unload. It uses no model and posts no chat message. Holding alerts needs Everything and native automations. If the native schedule later becomes unavailable or is paused or removed, new alerts pass through normally and the settings report that quiet alerts are not ready. Turning Quiet hours off still saves when native automations are unavailable, without committing other edits from that save.

Catch-ups keep chat updates separate from plugin-only alerts and preserve each notification level. Seen or superseded replies and resolved native requests are omitted. A newer turn cut off before it answers does not replace an unread reply. A question that OpenCode no longer has after restart is counted as interrupted only if its recorded tool call was unfinished or aborted by shutdown. That historical notice never stands in for a new, answerable form. A restored live form for the same tool call that races a live catch-up is included once. If a native exception or unavailable wake allows it through instead, the timer retires the held copy and Watch waits its normal reminder gap. That does not block a later native form. Proactive text alerts it withdraws are removed; stock OpenCode does not expose other plugins’ clear calls, so the catch-up counts those as alerts that arrived, not requests that are still open. Catch-ups open the original conversation and contain no native reply or approval actions. They use normal OpenCode delivery preferences, including mute, device levels and pause. With the on-screen plugin, put it before Proactive in the plugin list so the quiet check runs **after** its possible wait, not before it.

The ledger is bounded to the newest 1,000 entries, and entries expire after seven days. The ledger survives a restart, but no catch-up runs until the plugin can run again. Stock OpenCode can send without hooks when a conversation's location is not running or fails to load; unrelated OS alerts and already-submitted pushes are outside this policy. If the hook cannot read or save alert state, the original alert is allowed and a warning is logged. OpenCode retries transport failures but does not report which devices presented an alert. An interruption between a catch-up's submission and saving its result may repeat it.

## Checks that a conversation asked for

Anything that is watched regularly, such as a website, a feed or a webhook, stays one of OpenCode's own schedules in that conversation. `checks.mjs` adds the shared part:

1. The schedule's code looks without a model, compares, and calls `tools.unbound_proactive_change` only when something is different. It always speaks for the conversation that made the schedule. Another plugin can use the `judgeChange` method instead.
2. The background model reads the change as information, without tools, and decides if it is what the owner wants to hear about.
3. Only then a hidden note (`source: "unbound-check"`) wakes the conversation. It marks the text as coming from outside.

- While Proactive is on, OpenCode's `automation_create` tool carries this advice with a working example, so agents choose it by themselves. The example uses the shell from code, which needs `experimental.full_codemode`.
- A change waits up to three days while no model can be used, during quiet hours and pause, and while the conversation's own model is out of allowance. After three unusable answers the conversation decides itself. When Proactive is off, the call is refused, and the example then tells the conversation directly.
- A `key` counts once in seven days, the same text without a key once in an hour. A conversation is woken at most every ten minutes, and changes in between arrive together. `always` skips step 2 only.
- `node checks-check.mjs '<command>'` tries the judging on a real model with made-up changes, and `test_checks.py` runs the whole path on stock OpenCode.

## Forgotten work

OpenCode reports what finishes, fails or asks, and the coordinator plugin follows those events. `watch.mjs` looks for silence, every five minutes, while the schedules are on:

| Finding | When | Who hears |
| --- | --- | --- |
| A running task shows no activity | 20 minutes, or 45 during one command | its coordinator; the phone when a main conversation hangs |
| A message or a worker's report ended in an error | 10 minutes | that conversation, then the phone if it fails again |
| A conversation stopped with open steps, or after saying it would continue | 15 minutes, with nothing running or scheduled | that conversation |
| A server restart cut a turn off, which OpenCode neither continues nor marks as ended | 10 minutes after the restart, 2 for a worker | that conversation, or the worker's coordinator |
| A schedule keeps failing | three times in a row over an hour, or once with nothing better for 12 hours | the conversation that made it |

- **The look is code.** It makes no model call.
- **The background model judges** each new finding once. A clear FINE drops the finding. When the model is unsure, unreachable or not loaded, the finding is passed on. An ending that the wording rules don't recognize needs a clear PROBLEM. A finding that rests on wording alone waits up to three hours for an opinion. After three hours of silence, or an error, no opinion is needed.
- **One wake per finding.** It goes on the coordinator plugin's list with `addUpdate` (1.4.0 or later), which tells it once. Without that list, for a conversation whose model could cost credits, or after three wakes in 24 hours for the same conversation, the phone gets one notification instead, but only for something certain. A guess waits.
- **Finished stays finished.** A reply after a checklist with every step done, a stop older than three hours that shows no open work, and a turn that our own notes started are not judged.
- **Silent** while paused, in quiet hours and for 15 minutes after them when the brief is on. Anything older than 24 hours is left alone. `getBackground` returns daily counts in `watched`.

## Still needs the owner

OpenCode's own open questions and approvals are the list, in every folder, plus a reply that ends with a question the owner hasn't opened. `open.mjs` only remembers how often each was brought up. Answering, skipping or closing one takes it off.

- **One reminder names everything open** and replaces the one before it on the phone. A tap opens the conversation that has waited longest.
- **Longer gaps each time:** after 3 hours (20 minutes once the owner writes in another conversation without opening it), a day, 3 days and 7 days. Then no more. Never two reminders within 3 hours.
- **The ledger** of a newer coordinator plugin adds its lines that wait for the owner (`getOpenRequests`), one for each decision. A line drops out once its question card is open, the owner has written in that conversation since, or the ledger moves it on. It takes the place of the question the watch found in the same reply. When the ledger doesn't answer, its lines are kept but not told.
- **The morning brief** names what it hasn't named before and counts the rest. It takes the place of the next day's reminder. Check-ins leave these out.
- **A restart** gives a question a new id when the model asks again. It keeps its age and its reminders.
- **Looking ahead:** what the coordinator plugin's ledger finds (a date that comes close, a wait that drags on, a plan that stands still) goes to its conversation as a hidden message, once. It waits while that chat is busy or has an open question or approval, also an unread question in a reply, during quiet hours and while the switch is off, and counts toward the daily limit of wake-ups. An older coordinator plugin has no ledger, and nothing happens.
- **Hidden lines:** a coordinator may end a turn with one `<quiet>…</quiet>` line, which the app hides. The watch, the reminders and the brief then go by the reply before it, so a question there stays open until the owner opens the chat or answers.
- **Silent** at the same times as the look for forgotten work.

## New texts

With `textsOn`, the visible schedule "New texts" looks every five minutes for texts that need something from the owner and turns them into suggestion cards. It is off by default and needs the [`imessage`](../../workers/imessage-mcp) server.

1. **Code picks the conversations.** Only people the owner knows (a saved contact, or someone they have written to), only when the last text is theirs and has waited ten minutes, up to a day old. Groups and short codes are left out. OpenCode runs this part without a model and refuses it any tool that needs a yes.
2. **The background model decides** whether something is needed and writes the card: title, reason, steps, project and a draft reply. It has no tools. A cloud model gets new texts at most every half hour, so several from one person are read together. While neither model can be used, no text is read.
3. **The card** goes to the project whose name the model picked, or to Everything, with one notification (at most eight a day). A later text updates an open card. An open card goes away when the matter is settled or, for a plain reply, when the owner has answered. Start works like any other suggestion: it asks before anything is sent.

To use a single text inbox, set `textsInbox` in `unbound_proactive_settings` or `updateBackground`:

```json
{
  "textsInbox": {
    "sessionID": "ses_example",
    "ownerName": "Drew",
    "includeUnknown": true,
    "excludeDirectChatIDs": [123]
  }
}
```

Choose an active sidebar conversation other than Everything. Groups are read but only messages that clearly need you personally are eligible. `includeUnknown` also considers unsaved people you have not written to. The IDs in `excludeDirectChatIDs` are direct Messages conversations, not people; other conversations with the same person are unaffected. If a separate automation handles those excluded texts, set `excludeAutomationID` to its native `aut_…` ID so its replies and offers also stay out of scheduled briefings. That does not change the separate automation. The morning brief keeps its known-direct coverage, without excluded threads or texts already processed by the monitor. It does not make its own text cards.

The same New texts schedule drafts and rechecks, without a second monitor. It tries your selected model first and can use your configured backup if the selected model is unavailable or times out. When a draft is ready, the next look reads the conversation again before showing it. Quiet hours still apply. The generic alert opens your chosen conversation without previewing the text. No message is sent and no task is started by the monitor. Set `textsInbox` to `{}` to restore the old routing and coverage without changing other settings.

**Rollback to 0.7.9:** While 0.7.10 is still loaded, set `textsInbox` to `{}` and verify there is exactly one **New texts** schedule. Then restore the older plugin. If the package was reverted first, the inbox schedule can still run the old scan, but 0.7.9 does not recognize that schedule as managed. Restore 0.7.10 long enough to clear the setting and retire the inbox schedule before saving settings on 0.7.9.

`texts-check.mjs` scores a model on made-up conversations. Its `KEY_FILE` names the file with the server's key.

## Verification

Run the fixtures with the stock OpenCode 2.6.7 executable.

```sh
python3 -B test_proactive_prototype_2_6_6.py --opencode /path/to/opencode
python3 -B test_same_folder_routing_2_6_6.py --opencode /path/to/opencode
python3 -B test_quick_action_2_6_6.py --opencode /path/to/opencode
python3 -B test_background_2_6_6.py --opencode /path/to/opencode
python3 -B test_background_2_6_6.py --opencode /path/to/opencode --updates
python3 -B test_watch.py --opencode /path/to/opencode --role ../unbound-role-selector
python3 -B test_texts.py --opencode /path/to/opencode
python3 -B test_texts.py --inbox --opencode /path/to/opencode
node --test watch.test.mjs backup.test.mjs quiet-alerts.test.mjs
python3 -B ../opencode-onscreen-plugin/test_onscreen_2_6_7.py --quiet-hours --opencode /path/to/opencode
```

The tests use disposable profiles and loopback fixtures. All but the background, watch and texts tests also use macOS `sandbox-exec`. The lifecycle check installs the release package from an empty cache. The crash cases use a separately instrumented archive to pause Start at its native child and prompt boundaries, then restart with the release archive to verify recovery.

`watch-check.mjs` scores a local model on made-up conversations. `watch-replay.mjs` runs the watch over a server's last days and prints only counts.
