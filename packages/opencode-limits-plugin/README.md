# `@unbound/opencode-limits` 0.2.5

A plugin for stock OpenCode 2.6.7. It knows how much of each connected subscription is used, shows the API credit balance of connected pay-as-you-go providers, and alerts the owner's devices at 95% and at 100%. It never changes a model, a request or a reply. The pause at 100% belongs to [Unbound Fallback](../opencode-fallback-plugin/README.md), which asks this plugin.

Shared state, timers and event listeners belong to one package version and are cleared when its last open folder unloads, so upgrading to a new version never inherits the old version's state or leaves its timers running. A folder opened again in the same cached module registers a fresh state for that version and shares it with any other open copy.

New subscriptions and connected API-key providers are picked up by themselves. Subscription rows come from sign-ins; pay-as-you-go providers get a row in the separate `balances` list described below. A RouterPlus key with a [pass named in the options](#routerplus-pass) still has its counted plan meter.

## Where the numbers come from

| Service | With each reply | On its own |
| --- | --- | --- |
| ChatGPT | Yes | The usage page Codex uses |
| Claude | Yes | Claude Code's own usage request, without a prompt |
| Grok, OpenCode Go, Kimi | No | The service's usage page |
| Meta | Yes | No |
| RouterPlus Pass | No | The key's request log, added up here. See below |
| Google AI Ultra | When Google refuses because the monthly allowance is used up. No percentage: Google only allows its listed apps to use the plan and names unofficial plugins as a reason to lose access, so this plugin never sends the sign-in to Google | No |
| Any other subscription | When it refuses because the plan is used up | No |

Most of these pages are undocumented and can change. An answer that isn't recognized counts as unknown, never as 0%. The plugin looks every 15 minutes, every 5 minutes from 90%, and every 30 minutes for Claude. Sign-ins stay in OpenCode and Claude Code, and each is only used with its own service.

The endpoints were learned from the MIT plugin `@pfoundation/oc2usage`. The code here is new.

## API credit balances

Every connected provider with an API key gets a row in `listLimits`'s `balances` list. The built-in `opencode` provider, providers that already have a connected subscription row, and local or private-network providers (like OMLX, localhost or a LAN address) are left out. A local model costs nothing, so it has no credit row.

The key is only ever sent with a `Bearer` header over HTTPS to a host already configured for that provider. Redirects are refused. A known provider's host uses the provider's own documented endpoint; any other HTTPS host is probed with a small set of common shapes on that same host only. The key is never returned, logged, or included in an error. If someone points a provider at a different host, the known provider's host is not contacted.

| Provider | Host match | Read from | Billing page |
| --- | --- | --- | --- |
| OpenUncensored | `api.openuncensored.com` | `GET /v1/credits` → `data.remaining_usd` (or `balance_usd` − `pending_usage_usd`) | `openuncensored.com/credits` |
| OpenScale | `api.openscale.so`, `app.openscale.so` | `GET /api/cli/balance` → `balanceUusd / 1e6`; `planCovered: true` or an `openscale-plan` provider / `sk-openscale-plan-` key becomes a flat `Plan` row (the endpoint names no plan or token limit and reports the pay-as-you-go wallet for plan keys too) | `app.openscale.so/credits` |
| OpenRouter | `openrouter.ai` | `GET /api/v1/credits` → `total_credits − total_usage`; when that isn't allowed, `GET /api/v1/key` → `limit_remaining` | `openrouter.ai/settings/credits` |
| DeepSeek | `api.deepseek.com` | `GET /user/balance` → `balance_infos[].total_balance` | `platform.deepseek.com/top_up` |
| Moonshot / Kimi | `api.moonshot.ai` (USD), `api.moonshot.cn` (CNY) | `GET /v1/users/me/balance` → `available_balance` | `platform.kimi.ai/console/account`, `platform.kimi.com/console/account` |
| SiliconFlow | `api.siliconflow.com` | `GET /v1/user/info` → `data.totalBalance` (or `balance`) | `cloud.siliconflow.com/account/billing` |
| Novita | `api.novita.ai` | `GET /openapi/v1/billing/balance/detail` → `availableBalance / 10000` | `novita.ai/billing` |
| Vercel AI Gateway | `ai-gateway.vercel.sh` | `GET /v1/credits` → `balance` | `vercel.com/dashboard/ai-gateway` |
| RunPod | `api.runpod.io` | `GET /v2/billing/balance` → `balanceAmount` | `console.runpod.io/user/billing` |
| Any other HTTPS gateway | configured host only | New API `/api/usage/token/` (+ `/api/status` for `quota_per_unit`); old One API `/v1/dashboard/billing/subscription` + `/usage`; common `/v1/credits` balance fields | None unless known |
| OpenAI API key, Anthropic API key, Together, xAI inference key, Google Gemini API key, Groq, Mistral, SiliconFlow China, RunPod endpoint subdomains | configured host | Not offered with the ordinary key; plain-word note and billing link, no request | Provider's billing page |
| Any other unrecognised provider | configured host | "Balance isn't available with an API key" after safe probes | None |

The OpenRouter and DeepSeek response shapes were learned from the installed MIT plugin `@slkiser/opencode-quota` 6.6.0 (its `openrouter-key-v1` and DeepSeek readers); the code is new and self-contained. The existing Grok OAuth subscription meter was already in this plugin. The quota plugin has no readers for the other providers listed above.

The New API/One API probes recognise a key quota or site wallet from `data.object = "token_usage"` and convert quota points with `quota_per_unit` (default `500000`), including a CNY display type. A key with `unlimited_quota` and no node/wallet quota becomes a flat plan row. A flat plan row has `kind: "plan"`, `plan.name` and no balance meter; the app can choose whether to display it. When the provider tells us its plan name and that there is no token limit, `plan.name` says the plan name and `note` says `"No token limit"`. Otherwise the row just says `"Plan"` with no note. OpenScale's `planCovered: true` arrives this way because its endpoint gives no plan name or token limit; a New API unlimited key gets a name and `"No token limit"` only when its response includes one (`planName` / `plan_name`). An OpenScale Unlimited provider (`openscale-plan` or a key starting `sk-openscale-plan-`) is always a flat `Plan` row: the live balance endpoint reports its small pay-as-you-go wallet with `planCovered: false`, so plan identity comes from the provider id or key prefix and the plan key is never read as a credit balance or sent to the balance endpoint.

Flat plans also carry a `usage` object for use counted on this server, across all projects and by provider id, so use of the same key elsewhere is not counted. The totals come from [`@unbound/opencode-usage`](../opencode-usage-plugin/README.md) through its supported `unbound.usage/getUsage` RPC (which reads the app's optional `timeZone`, or Proactive's time zone, or UTC); this plugin never opens OpenCode's database files. When that plugin isn't available or the report is malformed, `usage` is left out of the row. Each `kind: "plan"` row then gets `{ counted: "server", timeZone, today: { answers, tokens, costUsd? }, last7Days: { answers, tokens, costUsd? }, wait?: { averageMs, samples, minutes } }`; identified OpenScale Unlimited plans also get `live: { limit, answering, waiting, peak, peakSince? }` when OpenCode reports step first-token events (2.7.0+); on engines without them, such as 2.6.6 and 2.6.7, `live` is left out rather than shown as zero. `answers` counts finished steps; `tokens` is input, output (including reasoning) and cache read/write together; `costUsd` prices those tokens at the model prices in the OpenCode settings and is left out when a used model has no price; `wait` is the average time before the first token over the last 15 minutes, measured from OpenCode's `session.step.started` and `session.step.first-token` events (stock OpenCode 2.7.0+) and kept in plugin storage; older builds without the first-token event fall back to reading the conversation at most once per provider every 30 seconds. It is left out when there are no samples. "Today" and "last 7 days" are the local calendar days the usage plugin reports for the time zone. Flat-plan providers are recognized from provider identity and from balance rows, and learned IDs are kept across the background refreshes; a finished step whose provider hasn't been classified yet waits for that provider's balance probe, so wait tracking doesn't depend on opening the limits page.

`live` is only for identified OpenScale Unlimited plans (provider id or `sk-openscale-plan-` key); other flat plans such as New API unlimited gateways keep their counted `usage` without an OpenScale agent limit. It counts agents from the events OpenCode already sends, in memory, without asking OpenScale, reading the database or reading conversations. `model.request` (primary requests only) marks a request waiting for its first word; `session.step.first-token` moves it to answering; `session.step.streamed` ends the answer before any tools run. `session.step.ended` and `session.step.failed` only clear leftovers, and tool time is not counted as answering. The peak is updated before an answer is cleared at its completion time, so answers that carry across local midnight count toward the new day's peak. `answering` is how many agents are answering now, `waiting` is how many primary requests have not produced their first word yet, `limit` is the plan's agents at once, learned from OpenScale or set in `openScaleAgents` (16 by default; see [OpenScale agent limits](#openscale-agent-limits)), and `peak` is the most agents seen answering at once today in the usage time zone. The tracker starts in the saved app usage time zone, else the owner's Proactive time zone, else UTC, so a UTC date change before the first page read cannot discard part of the local day's peak; a page read updates and saves the zone the app asks for. `peakSince` is the time counting began when the plugin first saw that plan after midnight; it is omitted when the plugin watched continuously from midnight. Only the day's peak per OpenScale provider is stored (at most once every 3 seconds), never active requests. Entries whose end event went missing are dropped after 30 minutes waiting or 2 hours answering. Older Limits versions don't send `live`; older apps ignore it.

Because the usage plugin keeps the totals incrementally, this plugin only asks for its cached report (briefly cached per time zone) and keeps the recent waits; `usage` is omitted until the usage plugin has a report for the requested time zone.

`fresh: true` on `listLimits` bypasses the five-minute balance cache so reopening the page shows a refill at once. Ordinary polling uses the cached reading. The cache is per provider, configured address and a SHA-256 fingerprint of the API key, so two projects with different keys for one provider never share a balance; the key itself is never used as an identity or stored in a row. A failed refresh keeps the last good reading; with no earlier reading it shows `kind: "unknown"` ("Couldn't check balance"), not "not offered". A generic probe is only "not offered" when no probe hit a network failure, auth refusal or server error; a mix of 404 and a network failure stays unknown. If a New API gateway's unit lookup (`/api/status`) fails temporarily, the previous good reading is kept rather than converting with default units. A negative generic probe is retried after 30 minutes. Unavailability reported by a provider reader (such as an OpenRouter key without a budget) is not cached permanently and is checked again on refresh; a temporary OpenRouter credits endpoint failure keeps the last good balance. A credential change forgets that provider's cached balances. A balance at or below 5 currency units (and above 0) is `state: "near"` for an amber display; 0 is `state: "reached"`.

## OpenScale agent limits

OpenScale Unlimited plans differ in how many agents run at once: Lite 2, Plus 4, Pro 8, Crew 16. `GET /api/cli/limits` with the plan key reports the plan tier in its `plan` field, so the plugin learns each plan's number by itself on every balance refresh and uses it for the Agents card and Fallback worker placement. `GET /api/cli/balance` with the same plan key gives that plan account's pay-as-you-go wallet; plan rows carry it as `balance` and leave `state` at `ok` even when the wallet is small, because the plan does not need it.

If a plan has an unrecognized tier name, or the limits call is unavailable, the optional `openScaleAgents` option supplies its number, keyed by provider id:

```jsonc
{ "package": "@unbound/opencode-limits@0.2.5", "options": { "openScaleAgents": { "openscale-plan": 16, "openscale-plan-2": 8 } } }
```

Values must be positive whole numbers; unlisted plans use 16. The plugin exposes the combined map through `getPlanAgents` so Fallback does not need a second setting.

## RouterPlus Pass

A pass is a monthly allowance behind an ordinary API key, so name it in the plugin entry. It applies to a provider called `routerplus` whose `baseURL` is at `https://api.routerplus.com/`, and the key is only sent there.

```jsonc
{ "package": "@unbound/opencode-limits@0.2.5", "options": { "routerplus": { "pass": 5, "renews": "2027-01-29" } } }
```

- `pass` is the monthly price: `5`, `10` or `50` dollars, for an allowance of $125, $260 or $1,500.
- `renews` is optional: any renewal date, past or coming, such as `2027-01-29` or `2026-12-29T18:20:00-05:00`. Without it the meter covers the last 30 days and shows no reset.

RouterPlus shows what is left only on its signed-in website. So this is a count made here, and the meter's label says so. It adds what RouterPlus's own request log (`GET /v1/usage`) says each request took from the pass, three seconds after a RouterPlus reply in OpenCode and otherwise every 15 minutes. Use of the same key outside OpenCode counts too.

The log lists the last 20 requests only. When some went by unseen, for example everything before the plugin was installed, the label adds "some missing". The count stops at 99%: only a refusal from RouterPlus shows the pass as used up.

With pay as you go on and credit bought, RouterPlus carries on from credit when the pass is used up, without refusing. The meter then stays at 99%.

## Alerts

Each limit alerts once at 95%, once at 100% and once when it is available again. Alerts open the conversation marked as primary in Unbound's sidebar, or else the latest one. [Unbound Proactive](../opencode-proactive-plugin/README.md)'s quiet hours hold an alert, which then goes out only if it is still true. When a paused conversation is already asking the owner what to do, there is no second alert at 100%.

## For other plugins and the app

RPC `unbound.limits`:

```
getLimits { provider, model?, variant?, fresh?, force?, balance? } -> { name, label, state, reached, resetAt, hasCredits, checkedAt, credits? }
listLimits { fresh?, timeZone? }       -> { alerts, providers: [{ provider, name, state, readable, usedBy, windows, credits, checkedAt }], balances: [{ provider, name, kind, state, balance, plan, note, billingUrl, checkedAt, usage? }]
getPlanAgents {}                       -> { agents: { [provider]: agentsAtOnce }, default: 16 } (learned from OpenScale, else openScaleAgents)
updateSettings { alerts }              -> { ok: true, alerts } | { ok: false, error }
event updated                          -> { provider, state }

state:   ok | near | reached | unknown
reached: true | false | null (unknown)
windows: [{ id, label, percent | null, reached, resetAt | null }]
credits: { has, left | null } | null

balances rows:
kind:    credit | plan | not-offered | unknown
state:   ok | near | reached | unknown | unavailable
balance: { left, currency } | null
plan:    { name } | null
note:    plain words for not-offered or unknown, "No token limit" on a named flat plan, or null
usage:   on a flat plan when @unbound/opencode-usage reports counts: { counted: "server", timeZone, today: { answers, tokens, costUsd? }, last7Days: { answers, tokens, costUsd? }, wait?: { averageMs, samples, minutes } } (OpenScale plans also: live: { limit, answering, waiting, peak, peakSince? })
```

Each window can also have `pace: { observedAt, average, recent }`. Each estimate has a `status` of `runs-out` (with an approximate `at` in milliseconds), `lasts-to-reset`, `used-up`, or `unknown`. The average uses the whole window so far; the recent estimate uses samples no more than three hours apart, never from before a reset or drop in usage. Reset times up to three minutes from the start of a sample series count as the same window, and 0% readings don't seed a recent estimate. The plugin needs a known window length and reset, and at least 30 minutes and three percentage points of use to project a pace. It does not project through an uncertain reset boundary. Readings over two hours old don't have a pace.

The searchable OpenCode tool `unbound_limits.pace` reads these same meters without asking the services again. It reports subscription totals, not which projects spent a share of a provider's quota. Pace is informational; it doesn't change alerts or routing.

On the server event feed, `updated` invalidates the shared meter once per change, not once per open folder. Its location identifies the emitter, not the scope of the meter. Read `getLimits` for a decision about a particular model or account.

`fresh` asks the service again, at most every 20 seconds (60 for Claude), and waits up to 5 seconds. Times are in milliseconds. A limit for one model only counts in `getLimits` for that model.

`getLimits` also accepts the selected effort variant via an optional `variant` field, a `model` string carrying `#variant`, or a `Model.Ref` (`{ id, variant? }`, including `id` carrying `#variant`). An explicit `variant` field takes precedence over a `#variant` suffix. A variant's `configDir` applies only when that variant is selected. `balance: true` asks for an API credit balance only while fallback has a hold for that provider; it returns what is already known without waiting and refreshes that provider in the background. A balance only reports (`reached: false` and `credits.left`), never pauses, and a flat plan's wallet is left out.

For services with a usage reader, `getLimits` accepts `force: true` to recheck before a plan-limit question or while waiting for Claude to recover. This bypasses the interval, never an in-progress check. Failed reads do not advance `checkedAt`; only a newer successful reading can confirm recovery. Ordinary meter refreshes still use `fresh`.

### Optional Claude account meters

For a linked Claude Agent subscription, enable separate meters in the global plugin entry:

```jsonc
{ "package": "@unbound/opencode-limits@0.2.5", "options": { "claudeAccounts": ["~/.claude", "~/.claude-1"] } }
```

The Claude row can then include:

```
accounts: [{ id, ordinal, state, windows, checkedAt }]
id:       claude-1 | claude-2
ordinal:  1 | 2
state:    ok | near | reached | unknown | stale
```

The slots are the service user's home profiles `~/.claude` and `~/.claude-1`, in that order. They show the same window shape as the provider row, but don't expose paths, login names or extra-usage credit information. An unverified or duplicate login, unreadable profile or expired window isn't counted as available. After two hours, cached readings are stale. With accounts present, clients presenting the two-account view use those windows rather than drawing the linked profile a second time. Older clients can still read the provider row for the linked profile.

This is off by default and only changes the display. It doesn't configure native account rotation or grant permission to use a different model or purchased credits. Keep Claude Agent on its original profile; `getLimits`, fallback decisions and alerts still use the reading for that profile. A rate-limit signal from a running turn never updates either separate meter.

[Native model aliases](https://opencode.ai/docs/claude-agent/#use-a-second-claude-account) pinned to the second profile are the exception: `getLimits` uses the second reading and returns `account: "claude-2"`. Use Unbound Fallback 0.2.9 or later with those aliases so refusals, choices and waits stay with the selected account.

## Known limits

- Replies already running when a plan reaches 100% can still use purchased credits. OpenAI has no setting that prevents this.
- These readers were checked against recorded shapes, not live accounts: Grok, OpenCode Go, Kimi, Meta, and Claude's note with each reply.
- API credit readers use documented response shapes and recorded fixtures; they have not been checked against live provider accounts in this environment, except the OpenScale live shape (a plan key returns `planCovered: false` with the pay-as-you-go wallet, so plan keys are identified by provider id or key prefix). Novita's `availableBalance` unit is taken as 1/10000 USD from its documented format.
- Flat-plan usage depends on `@unbound/opencode-usage` being installed. Its 0.1.3 report groups stored steps into UTC hours, so in a time zone whose offset is not a whole number of hours (for example Asia/Kolkata, +5:30) the hour that contains local midnight is assigned to the previous day; fix that in the usage plugin's day grouping.
- Not every gateway exposes a balance; a gateway that returns an unrecognised shape is shown as not offered after the safe probes, with no guessing.
- What RouterPlus answers when a pass is used up has not been seen. A refusal is read from its documented form.

## Verification

```sh
node --test *.test.mjs
python3 -B test_limits_2_6_7.py --opencode /path/to/opencode-2.6.7
```

The second test starts a temporary OpenCode with a fake ChatGPT, Claude Code, local usage plugin and a scripted flat-plan provider. It makes no outside requests.
