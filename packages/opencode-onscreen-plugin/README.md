# Alerts that mean something

This stock OpenCode plugin is the last stop before an alert goes out. It lets through only what the owner needs to know, and keeps a conversation that is open on screen quiet.

## What is worth an alert

| Reply | Alert |
| --- | --- |
| To a message, an answered question card or a yes or no from the owner | At once |
| To a reminder, or a schedule that last ran more than 12 hours ago | At once |
| Ordinary success in a standalone chat an agent opened, where the owner has never written, answered or reacted | None |
| To another agent's message elsewhere | With `quietLines: true`, a substantive handoff reply uses the normal end-of-work grouping. Otherwise none. |
| To a schedule that ran within 12 hours | None |
| Exactly `<quiet>No update.</quiet>` in a settled, verified background turn | None only with `quietLines: true`. An owner request, answered card or incomplete history keeps the reply visible or gets a notice to check the conversation. |
| To anything else, such as a worker's report | One, when the conversation and its tasks have been quiet for 10 minutes. None if the last such alert there is still unread and less than 4 hours old. |
| Failed turn | Its own native alert stays eligible. A later successful turn doesn't prove the failure was fixed. |
| Can't be judged, for example after compaction | At once |

Main chats in the sidebar (including ones started by an agent) and native child tasks and forks keep their existing rules. If retained history can't establish who opened a chat or whether the owner participated, the usual reply rules still apply. The new filter does not change schedule, brief, failure, question or permission delivery.

Native questions and permission requests already carry OpenCode's attention flag. For a failed turn, this plugin sets that flag only when the provider rejected its credentials (a terminal `provider.auth` error with status 401 and no retry delay). This lets OpenCode deliver it to devices set to attention only. It does not bypass mute, pause, quiet hours or the on-screen check.

Questions, permission requests and alerts that other plugins send under an ID of their own bypass the reply filter. The on-screen and quiet-hours rules still apply. If another agent's message takes the alert of an unseen answer off the phone, the answer alerts once more.

Grouping holds the original send in OpenCode's live hook chain. On a settings reload the original can finish through that chain, including the downstream quiet-hours check, or OpenCode can clear it. A true server restart can lose a send still waiting in OnScreen. The reply stays in the transcript, and OnScreen never creates a new notification to replay it. This does not change Proactive's catch-up for an alert it has already held.

OpenCode uses one notification ID per conversation for turn outcomes. Apple can reconcile them to one entry, and Proactive's quiet-hours catch-up keeps the latest turn per conversation. Passing both outcomes to OpenCode does not guarantee two banners.

## The open conversation

Someone reading a conversation in Unbound can already see its replies. This plugin stops that conversation from alerting them, on every device they registered. Other conversations alert as usual.

Before OpenCode sends an alert, the plugin asks the connected apps whether that conversation is on screen. An app answers only while the conversation is visible, the app is active and its connection is live. Someone must also have used the device lately: within five minutes on iPhone and iPad, where dictating counts too, and within two minutes on a Mac.

| Alert | Conversation on screen | No answer in 2 seconds |
| --- | --- | --- |
| Finished reply | Not sent | Sent |
| Question or permission request | Waits, and asks again every 15 seconds. Sent once nobody has the conversation open, or after 10 minutes. Not sent if it was answered. | Sent |
| Proactive brief, check-in or quiet-hours catch-up about the conversation | Not sent; open the conversation to see its updates | Sent |
| Plugin alert about a reply, sent with the conversation's own ID | Not sent | Sent |
| Any other plugin alert, such as a usage limit | Sent, because the apps never answer for these | Sent |

No answer is remembered, so a phone that locks or loses its connection can't keep one back. If anything in the plugin fails, the alert is sent. App versions without this feature never answer, so with them alerts only arrive about 2 seconds later.

The server log has a line for each reply: passed on, waiting, or not sent and why. If an alert didn't go out and there is no such line, something else stopped it: a muted conversation, a new message in it within those 2 seconds, or another plugin.

## Install

Add the package to `plugins`, after other plugins that rewrite alerts. If Proactive supplies quiet hours for alerts, put **Proactive after this plugin**, so an alert that has been waiting on screen is checked against quiet hours just before sending. Options are in milliseconds, with these defaults. `"newsOnly": false` turns off reply filtering but still respects whether a conversation is on screen:

```jsonc
{ "package": "file:///path/to/package", "options": { "quietLines": false, "answerMs": 2000, "recheckMs": 15000, "holdMs": 600000, "settleMs": 600000, "longestMs": 3600000, "againMs": 14400000 } }
```

`quietLines` defaults to off: the reply filter treats quiet tags as literal text, without changing grouping. Opt in here and in the Role plugin together, once the app supports quiet lines. With the option on, substantive wrapped replies are shown without the wrapper; literal inline markers and code examples remain intact.

A complete quiet tag on its own final line after prose folds that final reply only when the turn is known to be internal and succeeded. A reply to the owner keeps its prose and drops the marker from the notification. Earlier independent replies and cards remain eligible. Quotes, code, and incomplete tags are not suffixes.

**Upgrading from 0.2.0 or another version that stored waiting alerts:** Drain and verify there are no outstanding old grouping callbacks before switching versions. If you can't verify that, defer the upgrade. The new copy neither claims old callbacks nor reads, deletes, or replays old waiting rows.

## Interface

RPC `unbound.onscreen`:

```
event asking  -> { ask, id, type, sessionID, openID }
seen { ask }  -> { ok }
```

`openID` is the worker that asks, when an alert names its main conversation. Answer in the folder given by the event's `location.directory`. `ok` is false when the answer came too late.

## Verification

```sh
node --test
python3 -B test_onscreen_2_6_7.py --opencode /path/to/opencode-2.7.0
python3 -B test_onscreen_2_6_7.py --opencode /path/to/opencode-2.7.0 --quiet-lines
python3 -B test_with_coordinator.py /path/to/opencode-2.6.7 /path/to/unbound-role-selector --onscreen-archive /path/to/exact-candidate.tgz
```

The Python tests start a temporary OpenCode with a scripted model and two simulated devices. They make no outside requests and need the Python `cryptography` package.

Use `--quiet-hours` to add Proactive and `--priority` to verify the decrypted alert payloads and attention-only routing. Use `--bundled` to exercise the app's pinned archives, or add `--onscreen-archive /path/to/candidate.tgz` to replace only the bundled alert filter in that fixture.
