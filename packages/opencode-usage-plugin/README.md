# `@unbound/opencode-usage` 0.1.3

## Accounts and setup

This optional server-side plugin needs no account, API key, or login for its core usage counts. Prices come from OpenCode, the public [models.dev](https://models.dev) catalog, and optionally the public OpenRouter catalog; no key is sent. To estimate a local model's API price, set the server environment variable `UNBOUND_USAGE_OPENROUTER_MODELS` to a JSON map of `providerID/modelID` to Hugging Face repository ID (for example `{"local-server/local-model-id":"publisher/Verified-Checkpoint"}`). The one-time `import_history.py` script needs `OPENCODE_PASSWORD` in its environment and a local OpenCode URL and open folder as arguments.

A plugin for stock OpenCode 2.6.7. It keeps what each conversation used, per hour, provider and model, for the Usage tab in a project's settings. It never changes a model, a request or a reply, and it stores counts and titles, not messages.

OpenCode's own statistics (`opencode stats`) can't answer this: they go by folder instead of by conversation, give no tokens per day, and lose a chat's numbers when the chat is deleted.

## How it counts

- Every finished request is counted from OpenCode's events, with its model. Compaction counts for the conversation's latest model. Titles aren't counted, as in OpenCode's statistics.
- After a start and every hour, it compares its counts with OpenCode's total for each conversation. A difference only counts when a second look a few seconds later finds the same total and no event came in between, so a step on its way is never added twice. What was missed goes to the conversation's latest model, at the time of its last change.
- Counts stay when a conversation is deleted.
- A copied conversation starts at zero, because its old messages were paid for in the original.

## Conversations from before the plugin

A plugin can't read old messages in 2.6.7, so run this once after installing, on the server:

```sh
OPENCODE_PASSWORD=… python3 import_history.py --url http://127.0.0.1:4096 --directory /a/folder/in/use
```

It only reads through OpenCode's API and sends the counts to the plugin, all through that one folder, so no other project is started. It can run again safely. Conversations that were deleted before are gone.

## Prices

API prices are what the same tokens cost through the maker's API today, not a bill. OpenCode's own price comes first. Plan sign-ins have none, so [models.dev](https://models.dev), OpenCode's own source, fills in once a day, with separate prices for cached tokens and long requests.

For a local model without a maker API price, you can add an **OpenRouter estimate**. Set `UNBOUND_USAGE_OPENROUTER_MODELS` in the OpenCode server's environment before starting it. The mapping is server-wide because the usage history spans folders. The key is the exact OpenCode `providerID/modelID` for your local model. The value is its publisher's exact Hugging Face repository ID, which must match `hugging_face_id` in the [OpenRouter catalog](https://openrouter.ai/api/v1/models). Confirm the checkpoint in the publisher's model card before adding it; a similar name, a fine-tune, or a different size isn't a match.

```sh
export UNBOUND_USAGE_OPENROUTER_MODELS='{"local-server/local-model-id":"publisher/Verified-Checkpoint"}'
```

The plugin starts refreshing the public catalog in the background when configured, once a day (retrying after an hour on failure). It keeps the last usable catalog and never sends OpenRouter model mappings, token counts, chats, or credentials. `OPENCODE_DISABLE_MODELS_FETCH` also stops OpenRouter downloads. Unset `UNBOUND_USAGE_OPENROUTER_MODELS` and restart OpenCode to stop showing estimates. Missing, ambiguous, or unpriced matches keep **No API price**. Only the standard route is used, not variants such as batch or TEE. If OpenRouter supplies no separate cache rate, the standard input rate applies to those tokens. The result is a comparison at current rates, not a prediction of routing, cache hits, or a historical bill.

## For the app

RPC `unbound.usage`, method `getUsage`:

```
{ sessionID?, timeZone }   // without sessionID: every conversation
→ {
  since,                   // ms, or null when nothing is counted
  pricesAt,                // ms, or null
  models: [{ providerID, modelID, provider, name, priced }],
  days:   [{ date: "2026-12-24", used: [{ model, steps, tokens: [input, output, cacheRead, cacheWrite], cost: [same four, USD] | null, openRouterEstimate?: USD }] }],
  tasks:  [{ id, title, days: { "2026-12-24": [tokens, USD] } }]
}
```

`model` is an index in `models`. `tasks` has a row for the conversation itself and for every one below it, so the rows add up to the total. Days are in the given time zone. `openRouterEstimate` is separate from API cost; a row with an OpenRouter estimate still has `cost: null`, `priced: false`, and contributes no dollars to `tasks`. Older apps keep showing **No API price**.

## Tests

```sh
node --test
python3 test_usage_2_6_7.py --opencode /path/to/opencode
```

`gaps.test.mjs` stages the order of steps, events and comparisons with a pretend OpenCode. The last command runs OpenCode in a temporary home with a scripted model and a local price list.
