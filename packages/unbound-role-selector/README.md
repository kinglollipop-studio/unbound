# Unbound role selector

This extension uses stock OpenCode session hooks. Each native root session receives the coordinator instructions. Each native child session receives the worker instructions, including children of children. A failed or empty session lookup leaves the context as it was.

In the plugin instructions and tool text, the person using Unbound is called "the owner".

The active instructions live in `index.mjs`. `base.mjs` changes the few lines of OpenCode's own prompts that work against the roles, and `"base": false` in the plugin's options turns that off. [examples/AGENTS.md](examples/AGENTS.md) is the base set for every project: general habits for a new installation's global `AGENTS.md`. Machines, paths and personal rules belong in your own copy.

Set `"designer": true` in the plugin options once the artifacts plugin that brings the `designer` agent is installed. Coordinators then hand it the pages, comparisons and mockups you should look at.

## Use in OpenCode

Keep the package files together in a directory on the system running OpenCode. Add a local package entry to the intended OpenCode configuration's existing `plugins` array. Use an absolute file URL for the package directory.

```json
{
  "plugins": [
    { "package": "file:///absolute/path/to/unbound-role-selector" }
  ]
}
```

## Accounts and setup

This is an optional server-side add-on for stock OpenCode. It needs no credentials, accounts or payment from us.

- The plugin itself needs only stock OpenCode and the files in this package. It has no external services.
- The optional repository features (`repository_add` and `unbound.repositories`) use your own GitHub sign-in already configured for OpenCode.
- The optional designer hand-off works only when the artifacts plugin that provides the `designer` agent is installed.

The common instructions are optional. Review and merge them into that profile's global `AGENTS.md` if needed. Test in an isolated profile before enabling it on your profile.

## Verify

```sh
node --test index.test.mjs alerts.test.mjs finish.test.mjs updates.test.mjs compaction.test.mjs reactions.test.mjs projects.test.mjs repositories.test.mjs overview.test.mjs news.test.mjs ledger.test.mjs ledger_faults.test.mjs plan.test.mjs amend.test.mjs senders.test.mjs codemode-end.test.mjs
```

The tests use synthetic sessions and a mock native hook context. They cover root and child selection, preservation of existing context, and empty or failed session lookup.

`test_stock.py` runs a stock OpenCode of any version, on a Mac or Linux, with an empty home and a scripted model. It checks that main conversations and tasks each get their own instructions exactly once.

```sh
python3 packages/unbound-role-selector/test_stock.py "$opencode_binary"
```

Version 1.0.0 was the first installed selector. Version 1.1 adds guidance for native worktrees, checklists, worker reuse, pull requests, handoffs and memory. Version 1.1.6 gives the coordinator's own changes a worktree too, commits every follow-up and moves the shared rules out of the runbooks. It also reaches chats on OpenCode’s Claude Agent provider, which copies the instructions before plugin hooks run. The [project-level example](examples/AGENTS.md) belongs to the Unbound workspace above the source checkout. Keep that separate from the global file and the repository’s own instructions.

## Creating projects

`project_create` makes a project or channel the way the app does: a folder under `Projects`, its `AGENTS.md`, a conversation the sidebar shows, and its GitHub repositories as `references`. A missing repository copy is cloned in the background to `Repositories/github.com` beside `Projects`, the folder the app uses. It stops before creating anything when the name is taken or GitHub can't open a repository. Set `"projects": false` to turn it off.

## Adding a repository from the chat

`repository_add` (`repositories.mjs`, 1.5.23) attaches an existing GitHub repository to the project or channel. You can name it roughly. The tool looks through the repositories your GitHub sign-in can open, shows a card with Add and Don't add, or one choice per match, and waits. The agent can't add one without that answer. It then adds the same `references` entry the app writes, keeps the rest of the project's file as it was, and clones a missing copy. OpenCode reads the change without a restart. Workers can't use it. `repositories_check.py` runs all of this on a stock OpenCode with a scripted model. Set `"repositories": false` to turn it off.

### Repository RPCs

`unbound.repositories` (1.5.63) exposes the same project references to authenticated OpenCode clients. Send `POST /api/rpc/unbound.repositories/<method>?location[directory]=<project directory>` to the location where the plugin is active. Use a URL-encoded directory in the query. The body is `{"input": ...}` and the reply is `{"output": ...}`.

| Method | Example body | Output |
| --- | --- | --- |
| `listAttached` | `{"input":{"sessionID":"ses_example"}}` | `{repositories: [{alias, repository, path, copyStatus}]}` |
| `attach` | `{"input":{"sessionID":"ses_example","repository":"owner/widget"}}` | `{alias, repository, path, copyStatus, alreadyAttached}` |
| `detach` | `{"input":{"sessionID":"ses_example","alias":"widget"}}` | `{alias, removed}` |

`attach` uses the exact GitHub `owner/name` and the existing server sign-in. Both mutations take a coordinator session ID and apply directly; `repository_add` still asks on a card. Repeat `attach` to find the same reference without starting another copy. Use `listAttached` to check whether the copy is `ready`, `copying`, or `failed` (missing with no copy underway). `detach` removes only that GitHub reference, never the checkout; `removed` is `false` if the alias is absent or not a managed GitHub reference. If both local configuration files have a GitHub reference with the same alias, `detach` returns `ambiguous_alias` with `{alias}` and leaves both in place. The list does not return unrelated references or configuration.

## Where work belongs

Every main conversation gets a list of the user's other channels and projects, with their session IDs (`places.mjs`, 1.5.17). It holds conversations without a parent that carry the `unbound.sidebar` metadata. Workers don't get it. `places_check.py` tests it with a real model, on a copy of the server only. Set `"places": false` to turn this and the notes below off.

## Notes from earlier conversations

OpenCode's personal workspace (`home_memory`) has a folder for notes, but OpenCode only points to it, and most conversations never look. `notes.mjs` (1.5.17) puts the general notes and those on the current project into every main conversation, up to 8,000 characters each, and lists the rest by name. The project's folder is found by its name, so `memory/projects/garden` belongs to Garden.

When the user says something that sounds lasting, such as a correction or a preference, and nothing was saved, the conversation gets one hidden note as its next turn starts, and saves what matters beside its answer. It never starts a turn for this: OpenCode treats a reply without text as a failure, asks for a visible one, and fails the turn after two tries. The words are matched in English, so a miss is left to OpenCode's own daily maintenance.

The list and the notes are OpenCode instruction entries, refreshed when the user writes. A change reaches the model as one short update, so the prompt cache stays valid.

## Who sent a message

OpenCode stores a coordinator's instructions to its worker, and a message from another conversation, like something the user typed. The plugin adds the sender to such a message as metadata: `"unbound.from": { "kind": "agent", "sessionID", "name" }`. It never labels what the user typed. Messages from before 1.5.2 have no label. Set `"senders": false` to turn this off.

## Memory

On Linux, commands run by Bash get a higher `oom_score_adj` (`memory.mjs` and `command.sh`, through `BASH_ENV`). When the server runs out of memory, Linux then ends the largest command instead of OpenCode. The service also needs `OOMPolicy=continue`; systemd otherwise stops all of it after any such kill. This isn't a memory limit per command. Set `"memory": false` to turn it off.

## Reactions

An open `question` card holds up its conversation: workers' reports wait behind it, and on Claude models what the agent writes before a tool call shows as a thought. So `overview.mjs` holds a card back when several workers have reported since the user last wrote and no overview followed. The agent ends its turn with the overview, then one synthetic message (`"source": "unbound-finish"`) asks it to open the card. Each report can hold a card back only once. A card also waits once for each step that can go on without the answer, because the user may be away for hours (1.5.60). The agent does those steps, and calls `question` again to open the card at once if it can't or if waiting would cost work or safety. Permission cards never wait. What is held back is read from the conversation and kept in storage, so neither a restart nor a compaction loses it (`overview_restart_check.py`). Turn it off with `"overview": false`. `away_check.py` shows how a real model catches up a user who was away.

`react` lets the agent put one emoji on the user's message. OpenCode stores the call, and its result metadata names the message: `"unbound.reaction": { "emoji", "messageID" }`. The app draws it from there. The tool is off until an app that shows reactions is installed. Turn it on with `"reactions": true`. Its description asks for a reaction as the first call when a message sets the agent to work, and none on plain questions.

The app sends the user's emoji as a synthetic message with `"source": "unbound-reaction"` and `"unbound.reaction": { "messageID", "partID", "emoji", "answer", "removed" }`. It uses `resume: false`, so no model runs, and the agent reads it the next time it works. A thumbs up or down on a question is sent as the answer (`answer: true`) and starts the agent. These messages always count as the user's words after a compaction, and an answer lets finished tasks resolve. Their text starts with "The owner reacted", "The owner answered your question with" or "The owner took back their", which is how `compaction.mjs` finds one that arrived in the step that compacted. `reactions_check.py` runs all of this on a stock OpenCode with a scripted model, and `reactions_model_check.py` shows how a real model uses the tool.

## Worker updates

`updates.mjs` keeps a list of workers that finished, failed or need the user. Before a coordinator goes idle, it compares its replies with that list and gets one hidden note about anything it left out. An idle coordinator is woken after a short wait, so the user can answer a card first. If reminders don't work, a failure or a request goes to the user's phone. The list is in OpenCode's plugin storage and survives a restart.

OpenCode sends every event to every open folder's copy of a plugin. `listen.mjs` (1.5.62) lets only two copies listen, for the updates, the alerts and the "Always allow" answers. When one of their folders closes, another copy takes over with what was still waiting. Hooks need nothing like it, because they run only in the conversation's own folder.

`finish.mjs` looks at a conversation as it stops, and gives it one hidden note if something is left behind. A coordinator hears about open checklist steps when nothing is running or scheduled, once for each version of the list, and beside an open card only about steps nobody has begun. A step of a ledger's plan stands on its own: it comes up once as soon as nothing holds that step, whatever else runs or waits, and again only after progress (1.5.60). A worker hears about open steps on its checklist, about code it changed after its last check and about uncommitted changes in a folder of its own, once for each assignment. The last checklist is remembered, because a compaction can hide it (1.5.24). The check reads state, not wording, so an ordinary turn costs nothing. If the check fails, the turn ends normally. Set the option `"finish": false` to turn it off.

It reacts to OpenCode events only. Schedules and quiet hours belong to the Proactive plugin. During quiet hours it doesn't wake an idle coordinator or notify the phone. If a morning brief is on, it waits another 15 minutes so the brief can report held updates first. Proactive can read the list with `getOpenUpdates` and settle items with `markUpdatesTold` on `unbound.role-selector`. It can also add something it found that no event reports, with `addUpdate`: a `sessionID` (a worker or a main conversation), a `kind` (`stalled` or `needs_you`), a `note` and a unique `key`. For a permission or question, use its request ID as the key. A key that is already listed, told or not, is ignored. A `stalled` finding is a guess, so the coordinator is asked once to look into it, tells the user only what is new, and stays silent when nothing is left (1.5.17). It never goes to the phone. A new request gets `graceSeconds` to be answered before anyone brings it up. A finished task counts as told when the reply names it by its first or current title (a line with a task's exact title is about that task alone), or when the reply to that task's report alone is full or passes on what the report says. A worker that only says it is waiting has no result to report. One reply can cover a batch, such as "All 24 parts are finished", and a result is brought up once at most. Options go under `updates` in the plugin entry: `enabled`, `graceSeconds`, `ignoreAgents` and `checker`, an optional `{ "providerID", "id" }` for a small model that reads replies whose wording isn't clear. Without it, or when it takes over eight seconds, the wording rules decide and the server log says why. `getInstructions` returns the plugin version and the exact coordinator and worker text it adds, for showing in the app. When the coordinator's turn fails or the server stops before it passed an update on, the reminder comes back up to three times, each later than the last, and then goes to the user's phone. OpenCode's own alert for a failed turn is sent for the first failure only, not for the turns that repeat the reminder (1.5.37). A card that a restart took away is no longer brought up; the coordinator is asked to look at that task instead (1.5.31). During a plan pause nothing wakes the coordinator; OpenCode itself still sends new cards to the phone (1.5.32).

The plugin uses OpenCode's native view endpoint to acknowledge only that ending, on a server with `quietView` configured. It checks the durable native result and a later successful coordinator turn, including old results on activation and listener takeover. The coordinator does not get another prompt or instruction. A new run reopens the task. An old checklist, retained job record, or ledger entry alone does not veto a handled successful ending; actual activity and unanswered native cards still do. The quiet receipt retains the last confirmed user visit. Explicit Stop still writes its existing `unbound.resolved` marker. A native automation worker with a proven no-report finish acknowledges itself without waking the coordinator.

`updates_check.py` runs the whole job with real workers, checks that the user hears what a stopped worker had found, or scores a checker model on `update_cases.json`. The wording rules were tuned on those cases, so their own score there says little.

## The ledgers

OpenCode's checklist holds the steps of the work at hand, and each `todowrite` replaces the last one. `ledger.mjs` keeps what outlasts it, in OpenCode's plugin storage, so a compaction, a new conversation or a restart leaves it as it was. The coordinator keeps it with the `ledger` tool.

- Each project folder has a main ledger that is always open. It holds the goals, long term and now, and one line for each thing the user asked for: open, waiting for them, promised or parked.
- Each larger piece of work gets a ledger of its own with a plan (`plan.mjs`): steps in order, what each needs first, milestones, dates, waits, decisions with their reason, and risks. A step can't start before what it needs, and it is done once the coordinator says in one sentence what it looked at. A request or a ledger closes the same way.
- When a goal or a decision changes, the open steps it shaped are marked to be looked at again. Finished steps stay finished.
- A call saves every entry it can and names the ones it couldn't.
- What is over moves to an archive. Nothing is deleted: the tool searches the archive and can open a ledger again.

Each main conversation of the project sees a short form. OpenCode adds it to a conversation again only when it changed, so the prompt cache still fits. A compaction puts it beside the summary. Tasks get neither the ledger nor the tool.

Hidden notes keep it true. As a turn starts, one points to tasks that ended, what waits for the user and what a look ahead found, and after a compaction to the user's messages that no line comes from, each once. As a turn ends, one asks for what is missing: work handed out, a decision, a finished step or a ledger that is done but open. That happens at most once a turn, after the user has the reply, and only with `"quietLines": true`. `"ledger": { "check": true }` or `false` overrides that. Without the note, `getLedgerCounts` still counts how often each model left something out.

Other plugins and the app use these methods:

- `getLedgers` with a `directory` returns that project's goals, ledgers, small requests and newest 50 archived items for the app. `taskWaits` lists task IDs with explicit external dependencies, including milestone steps; it excludes user requests and inferred stops. The event `rpc.unbound.role-selector.ledgerChanged` says that a folder's ledgers changed.
- `getOpenRequests` returns what is unfinished in every project. A line that waits says in `text` what the user has to do, with the reply that asked (`messageID`) and since when (`at`).
- `getLookAhead` returns one entry for each conversation where a date passed or comes close, a wait is over or drags on, a task shows no progress for 30 minutes, or a plan stands still. Send its `text` to that conversation as a hidden message, then call `markLookAhead` with its `directory` and `keys`, so it comes up once.

Set `"ledger": false` in the plugin options to turn all this off. The coordinator's text then speaks of the checklist only. `ledger_check.py` tests it on stock OpenCode with a scripted model.

The last checklist of each conversation is in the plugin storage too, so the end-of-turn check still knows its open steps after a compaction and a restart.

## Messages that stay up to date

OpenCode can't change a stored message. So `amend.mjs` gives agents the tool `update_message`: a few `words` from one of their own earlier replies, how it stands `now`, and `all` to cross out the whole reply. The finished call keeps `state.metadata["unbound.update"]`, a list of `{ messageID, words, all, now, by }`, and the app draws it over the old words. `by` is "agent" or the ID of a ledger line. When the user settles something that waited for them, the `ledger` call that says so carries the same list for the sentence that asked. After a compaction the update stands beside the old text, so the model doesn't take it for open. Both need `"messageUpdates": true` in the plugin options, because an older app wouldn't show the change.

## Alerts while a worker runs

A model has to end every turn with text, so a coordinator used to answer each worker's report even when it changed nothing for the user. With `"quietLines": true` in the plugin entry, such a turn ends with exactly `<quiet>No update.</quiet>`. Only a confirmed background turn with exactly that token can be quiet. When the user wrote and the turn ended without anything they can read, one hidden note asks for the answer. Leave this option off on clients that hide non-routine text inside quiet tags or cannot show that a direct reply was missing. The option also asks for a "Why:" line on the recommended choice of a question card, and a "Preview:" line where it is about a picture. Turn it on only with an app that knows both. `news.mjs` also counts the workers of a conversation: when none runs any more and at least two have ended, the coordinator gets one note asking for a wrap-up of the whole job, and a question card waits until it is written. If the coordinator starts the next piece instead, the wrap-up moves to the end of that. Set `"updates": { "news": false }` to turn the notes off. `wrap_check.py` plays a job with six workers, one of them slow, and a user who writes in between. `plan_check.py` plays a job that runs for months, with an approval that takes long, a changed deadline and a quick way that hurts a later goal.

OpenCode sends no phone alert for a reply while one of the chat's workers still runs, because the worker's report starts another turn. `alerts.mjs` sends the missing one, with the chat's own ID, so OpenCode's next alert replaces it and opening the chat clears it. An answer to the user's message or thumbs up alerts at once. Other replies alert at once if the chat had no alert in the last ten minutes. If it had, one alert with the newest reply comes when the ten minutes are up. It is dropped if the user writes or views the chat, or if another alert covers the reply, and quiet hours hold it. The wait survives a restart. It needs the on-screen plugin 0.1.3, which keeps it quiet while the chat is open. The server log has a line starting with `unbound alerts:` for each such reply and what became of it, with IDs only. `alerts_check.py` tests this on a stock OpenCode. Options go under `alerts`: `settleSeconds` (3) and `everyMinutes` (10). Set `"alerts": false` to turn it off.

## Long conversations

OpenCode compacts a long conversation in the background: a summary replaces everything but the latest messages. The full conversation stays in the app and in session search, but the model loses the exact words. Version 1.3 makes that hard to notice.

- `compaction.mjs` keeps what the user and the agent said in OpenCode's plugin storage and puts it back beside the summary, word for word. Tool calls and output stay summarized. It uses up to 12% of the model's context window, newest messages first, and saves half of that for messages to the agent. A message over 8,000 characters loses its middle. Set `"dialogue": false` in the plugin options to turn it off. The copy is removed when the conversation is deleted.
- Beside those words it lists the conversation's tasks with their state, the ledgers and the general notes and this project's own by name, as they stood at the compaction, and says how to search everything older, worker chats included (1.5.9).
- Summary requests now get the same role instructions as normal ones. Before 1.3 they didn't, so they couldn't reuse the prompt cache and had to process the whole conversation again.
- The instructions tell the agent what to record in a summary and to carry on without mentioning it.

`compaction_check.py` drives a long conversation on a real OpenCode with a scripted model and reports lost messages, waiting time and cache reuse. `compaction_recall.py` asks real models about facts from before two compactions. It uses model turns on the running server.

## Compare models

`explore_check.py` checks that broad searching goes to Explore and a one-file question doesn't. `search_check.py` asks five questions about this repository and prints what each model found, its time and its tokens. `history_check.py` buries small details under a long chat, compacts it twice and asks for them. `keep_going_check.py` sends an unrelated request while a job runs, and checks that both get finished.

`consistency_check.py` gives coordinators on different models the same four jobs in a throwaway repository. It prints what each one did: delegation, worktrees, worker reuse, questions to the user and files kept. It uses real model turns on the running server and removes its own conversations afterwards.

## Fewer approvals

Agents can do ordinary project work on their own. Ask before incurring costs, making an irreversible deletion, or communicating on the user's behalf. Approval for the job also applies to its delegated steps.

`approvals.mjs` does the same for the server's permission rules (see `deploy/opencode/hub/opencode.jsonc.example`). When a rule asks about a shell command, it lets the command run if everything it removes can come back:

- `rm -r` of files Git has, of ignored build output with no keys or databases in it, or of a temporary folder
- `git reset --hard` and `git clean` when nothing unsaved would be lost
- a forced worktree removal when its files are committed and a branch keeps the commits
- `git push --force-with-lease` to a branch other than the main one, when it only replaces commits that were on this copy's branch

The command has to come first in its script, apart from one `cd` to a folder that exists, because anything before it could change what the check saw. A folder that holds a repository with unpushed commits, a stash or unsaved files always asks, however deep it is, and the remote itself is asked what it still has (1.5.13). Several risky commands in one script ask unless they are all `rm`.

It also covers commands inside a Code Mode script, and judges each one separately. Anything it can't read or check still asks, and it never overrides a rule that denies. Set `"approvals": false` in the plugin options to turn it off.

OpenCode saves "Always allow" for a program, such as `ssh *`, so a yes to tidying up on another computer would also let a chat send texts from it. With this part on, the two rules about sending texts still ask. "Always allow" on that card is then kept for that way of sending in that project. Deletes and force pushes stay covered by the user's earlier answers.
