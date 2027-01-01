# Check usage and costs

Shows plan and subscription limits, remaining API credits, and token usage for a project.

Status: A few taps, Needs an account — A few taps for basic project totals; Needs an account and the Unbound Limits plugin for plan/allowance cards.

Devices: Mac, iPhone, iPad.

You need: Online server and a supported signed-in provider; **Unbound Limits** is seeded on a fresh Mac workspace and can be installed on another server. Enhanced historical charts/cost use the `unbound.usage` server add-on (not one of the starter plugins). About 30 seconds–2 minutes. Provider sets charges; Limits reads, does not buy, credits.

## Steps
- **Settings** → **Plans and limits** (also linked from **Models & agents** and project **Usage**).
- Look for named plan/reset windows, last-checked time, and API credits where supported; enable **Usage alerts** if shown (once at 95% and again at 100%).
- For a project: open its name/icon → **Usage**, check **Total tokens**, **Breakdown**, **Chat context**, or date/price presentation, and compare after a completed reply.
- Compare actual charges on the provider's own dashboard.

## Check that it worked
A supported plan shows a current reading with a timestamp, or a key's API credits show; project token totals increase after a reply.

## If something goes wrong

- Plugin missing → **Settings** → **Connections** → **Add a connection or skill** → **Plugins** → **Unbound Limits**, wait for **Installed** (not just **Configured**).
- No readings/**Previous reading** → sign in to a supported provider, check timestamp/connection; a missing reading is not zero balance or an exhausted plan.
- API key with no allowance card is expected; use the provider's billing page.
- No chart/cost → native basic totals may still appear; verify the enhanced plugin independently.

## Links

Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.

- Plans and limits: unbound://settings/usage
- Project: Usage: unbound://settings/project/usage

## Agent notes

Check first (read-only): Read `GET /api/plugin` and `GET /api/provider` with `location[directory]` set on both to the project’s absolute path. Verify each returned `location.directory` matches before checking active `unbound.limits`/`unbound.usage` or provider status. Use the plugin’s read surface if exposed; never trigger a charge.

Who does what: Person signs in to the provider and interprets billing; agent can read limits and warn before a plan runs out.

Data and state: Usage readings come from the provider through the server; project usage is stored/read on the server. Readings don't purchase credits.

Not verified: Live provider usage APIs and real plugin readings on 2026-12-31; confirm with a connected ChatGPT/Claude plan and a completed reply.
