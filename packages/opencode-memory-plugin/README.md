# `@unbound/opencode-memory` 0.2.5

Loads [Hindsight](https://github.com/hindsightai/hindsight)'s own OpenCode plugin, unchanged, and decides which conversations it reads.

Hindsight saves every conversation when it stops, and a local model reads each one. With many workers that model falls hours behind, and your own conversations wait in the same line. Each save costs a few thousand tokens however short it is, so shorter saves hardly help: fewer do. Hindsight 0.10.1 has no setting for workers, and it leaves out the reports they send back.

- A worker's conversation isn't saved. Its report is saved in the conversation it came back to.
- When the user wrote to a worker, that conversation is saved after all: what was asked, and the answer that ended each turn.
- Everything else is saved as before, and looking things up is unchanged.

For Hindsight 0.10.1, OpenCode delivers just the five events Hindsight handles: idle, execution success, failure or interruption, and completed compaction. Each folder still checks which conversations belong to it. Other package versions keep their own subscriptions unchanged.

With Hindsight 0.10.1, a send no longer waits for memory lookup. Lookup starts at the first model request that contains the delivered user message, and that request waits at most 125 ms for it. If it finishes later, it can be shown during another step of the same turn; it is not added to a newer user message. Memory already shown stays at the point where the model first saw it, even after a settings save. Late results follow the new tool output instead of editing an earlier message. The process retains at most 128 lookup entries per location and keeps up to 128 recent locations across settings saves, scoped to the session and source message. The lookup result isn't written back to the conversation; Hindsight still reads and saves the conversation as before.

A worker that is stopped before it reports, or whose result went to a script, leaves nothing in Hindsight. Its conversation stays in OpenCode.

```jsonc
// Instead of Hindsight's own entry, never beside it:
{ "package": "file:///…/opencode-memory-plugin", "options": { "package": "/…/node_modules/@vectorize-io/hindsight-coding-agents" } }
```

Hindsight's settings stay where they are. To undo it, put Hindsight's own entry back.

## Accounts and setup

This is an optional server-side add-on for OpenCode. It needs no account, key or payment from us.

- Install [Hindsight](https://github.com/hindsightai/hindsight) and its OpenCode plugin yourself, including its local model setup. Hindsight and the model run on your own machine or server.
- Point this plugin's `package` option at that Hindsight plugin folder (`@vectorize-io/hindsight-coding-agents`). The option is required; without it the plugin stops with a clear error.
- Hindsight's own settings stay where they are.

## Tests

```
node --test
python3 test_memory_2_6_7.py --binary <opencode 2.6.7> --hindsight <package folder>
```
