# X for OpenCode

Conversations and scheduled checks read X with your own key, within a monthly spending limit.

- X's own [MCP server](https://docs.x.com/tools/mcp) searches and reads, in its read-only mode. The plugin adds it once there is a key.
- `x_new_posts` tells a scheduled check what is new for a search. It needs no model, so it suits OpenCode's code schedules.
- `x_settings` shows you a form for the limit, and says if X is connected.
- It can't post, like, follow or message.

## Accounts and setup

This is an optional server-side add-on for stock OpenCode. It needs no account or key from us.

- Your own X developer account with an app's consumer key and secret, or a Bearer token from that app. The plugin uses X's read-only MCP server and the X API.
- X API charges your developer account for each post ($0.005) or person ($0.010) it returns, once per UTC day. Nothing new costs nothing.
- The plugin keeps its own monthly limit, $10 until you change it with `x_settings`. A call that could pass it isn't made, and counting is on the careful side. Only calls through this plugin, in one running OpenCode, are counted, so also set a spending limit in the [X developer account](https://console.x.com).

Add the package to `plugins`. Then open Settings, Connections, Add a connection or skill, X in Unbound, and enter
the X app's consumer key and its secret in the one hidden field, with a colon, space or line break between them. A Bearer token
alone works too. OpenCode keeps the key with its other credentials. A conversation never asks for it.

## A scheduled check

```js
const search = "from:XDevelopers -is:reply"
const r = await tools.x_new_posts({ search, since_id: state?.newest_id })
const next = { newest_id: r.newest_id, limit: r.since ?? null }
let news
if (r.posts.length) news = { change: JSON.stringify(r.posts), key: search + r.newest_id }
if (r.status === "limit_reached" && state?.limit !== r.since) news = { change: "The spending limit for reading X is used up.", key: "limit:" + r.since, always: true }
if (news) {
  const told = await tools.unbound_proactive_change({ source: "X", watchFor: "New API features or prices", ...news })
  if (told.status === "refused") return { state: next, send: { prompt: r.posts.length
    ? `The check of X found new posts. Read them with x_new_posts, search ${JSON.stringify(search)} and since_id "${state.newest_id}", and tell me what matters.`
    : news.change } }
}
return { state: next }
```

If Proactive refuses the change, for example because it is off, the conversation is asked to read the posts itself. So text
by strangers reaches it as a tool's answer, never as a prompt. Reading the same posts again on the same day is free.

## Tests

```sh
node --test
python3 -B test_x_2_6_7.py --opencode "$(command -v opencode)"
```

The second runs a private copy of OpenCode with a pretend X and a scripted model. It makes no outside requests.
