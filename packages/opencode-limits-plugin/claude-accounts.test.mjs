import assert from "node:assert/strict"
import { mkdtempSync, mkdirSync, readFileSync, realpathSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"

const ID = "unbound.limits"
const PROVIDER = "claude-agent"
const home = realpathSync(mkdtempSync(join(tmpdir(), "claude-usage-fixture-")))

// Fake only the external Claude Code boundary. Unexpected commands and directories cannot succeed.
const command = join(home, "fake-claude")
writeFileSync(command, `#!/bin/sh
set -eu
profile=\${CLAUDE_CONFIG_DIR:-$HOME/.claude}
printf '%s\\n' "$profile" >> "$HOME/starts"
[ "$PWD" = "$HOME" ] || exit 1
[ -z "\${ANTHROPIC_API_KEY:-}\${ANTHROPIC_AUTH_TOKEN:-}\${ANTHROPIC_BASE_URL:-}" ] || exit 1
while IFS= read -r line; do
  case "$line" in
    *'"subtype":"initialize"'*) cat "$profile/start" ;;
    *'"subtype":"get_usage"'*) printf '%s\\n' "$profile" >> "$HOME/usage-calls"; cat "$profile/usage" ;;
    *) exit 1 ;;
  esac
done
`, { mode: 0o700 })
const control = (id, response) => JSON.stringify({ type: "control_response", response: { subtype: "success", request_id: id, response } }) + "\n"
const now = Date.UTC(2026, 11, 26, 12)
const hour = 3_600_000
const reset = now + 3 * hour
const account = (email) => ({ apiProvider: "firstParty", subscriptionType: "Claude Max", email })
const profile = (dir, auth, percent, at = reset) => {
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "start"), control("start", { account: auth }))
  writeFileSync(join(dir, "usage"), control("usage", { rate_limits: { five_hour: { utilization: percent, resets_at: new Date(at).toISOString() } } }))
}

const first = join(home, ".claude")
const second = join(home, ".claude-1")
const outside = join(home, "repo")
const starts = () => readFileSync(join(home, "starts"), "utf8").trim().split("\n").filter(Boolean)
const usageCalls = () => readFileSync(join(home, "usage-calls"), "utf8").trim().split("\n").filter(Boolean)
let fixture = 0

async function withPlugin({ options = { claudeAccounts: ["~/.claude", "~/.claude-1"] }, settings = {}, models = [], extraEnv = {}, method = "external", otherFolder = false } = {}, verify) {
  const env = { HOME: home, OPENCODE_CLAUDE_PATH: command,
    CLAUDE_CONFIG_DIR: undefined, ANTHROPIC_API_KEY: undefined, ANTHROPIC_AUTH_TOKEN: undefined, ANTHROPIC_BASE_URL: undefined, ...extraEnv }
  const old = Object.fromEntries(Object.keys(env).map((key) => [key, process.env[key]]))
  const clock = Date.now
  const changes = []
  const hooks = {}
  let handlers, dispose, disposeOther, pending, stop
  const ctx = {
    options,
    provider: { get: async () => ({ data: { settings } }), list: async () => [] },
    integration: { connection: { active: async (id) => id === PROVIDER ? { method } : undefined }, list: async () => [] },
    agent: { list: async () => [] },
    model: { list: async () => [{ providerID: PROVIDER, id: "opus", modelID: "opus" }, ...models], default: async () => null },
    session: { hook: async (name, fn) => { hooks[name] = fn }, list: async () => [] },
    event: {
      async *subscribe({ signal }) {
        stop = () => pending?.(null)
        signal.addEventListener("abort", stop, { once: true })
        for (;;) {
          const event = await new Promise((resolve) => { pending = resolve })
          if (!event) return
          yield event
        }
      },
    },
    storage: { get: async () => null },
    tool: { transform() {} },
    rpc: Object.assign(() => ({}), {
      register: async (_, callbacks) => {
        handlers = callbacks
        return { events: { emit: async (name, data) => { changes.push([name, data]) } } }
      },
    }),
  }
  const assign = (values) => { for (const [key, value] of Object.entries(values)) value === undefined ? delete process.env[key] : process.env[key] = value }
  delete globalThis[Symbol.for(ID)]
  try {
    assign(env)
    Date.now = () => now
    writeFileSync(join(home, "starts"), "")
    writeFileSync(join(home, "usage-calls"), "")
    const { default: plugin } = await import(`./index.mjs?fixture=${++fixture}`)
    dispose = await plugin.setup(ctx)
    if (otherFolder) disposeOther = await plugin.setup({ ...ctx, event: { async *subscribe() {} } })
    await verify({
      async list(fresh = true) {
        const { providers } = await handlers.listLimits({ fresh })
        return providers.find((row) => row.provider === PROVIDER)
      },
      get: (model, flags) => handlers.getLimits({ provider: PROVIDER, model, ...flags }),
      limits: (input) => handlers.getLimits(input),
      async emit(data, type = "session.step.ended") {
        pending({ type, data })
        await new Promise(setImmediate)
      },
      async retry(model, error = { type: "provider.quota", status: 429, message: "usage limit reached" }) {
        hooks.retry({ model, error })
        await new Promise(setImmediate)
      },
      changes,
      time: (value) => { Date.now = () => value },
    })
  } finally {
    disposeOther?.()
    dispose?.()
    stop?.()
    Date.now = clock
    assign(old)
  }
}

test("separate Claude usage meters are opt-in and preserve the legacy linked meter", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ options: {} }, async (rpc) => {
    const row = await rpc.list()
    assert.equal(row.accounts, undefined)
    assert.deepEqual(row.windows.map((window) => window.percent), [100])
    assert.deepEqual(starts(), [first])
  })
  await withPlugin({}, async (rpc) => {
    const row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ id, ordinal, state, windows, checkedAt }) =>
      [id, ordinal, state, windows[0]?.percent, checkedAt]), [
      ["claude-1", 1, "reached", 100, now], ["claude-2", 2, "ok", 34, now],
    ])
    assert.deepEqual(row.windows.map(({ percent }) => percent), [100], "legacy clients still see the active plan")
    assert.deepEqual(row.accounts.map(({ windows }) => windows[0]?.pace?.average.status), ["used-up", "lasts-to-reset"])
    assert.equal(row.checkedAt, now)
    assert.equal(row.state, "reached")
    assert.equal(row.credits, null)
    assert.equal((await rpc.get()).reached, true, "the display is not a fallback authorization")
    assert.doesNotMatch(JSON.stringify(row), /example\.invalid|claude-usage-fixture/)
    assert.equal(starts().filter((dir) => dir === second).length, 1)

    await rpc.emit({ assistantMessageID: "fixture-step", model: { providerID: PROVIDER, id: "opus" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "fixture-step", native: { [PROVIDER]: { rateLimit: { rateLimitType: "five_hour", status: "allowed", utilization: 0.18, resetsAt: reset / 1000 } } } })
    assert.deepEqual((await rpc.list(false)).accounts.map(({ windows }) => windows[0]?.percent), [100, 34])
    assert.equal((await rpc.get()).reached, false, "the legacy use of the live signal is unchanged")
  })
})

test("the linked meter doesn't join verified readings across a Claude re-login", async () => {
  profile(first, account("first@example.invalid"), 20)
  await withPlugin({ options: {} }, async (rpc) => {
    assert.equal((await rpc.list()).windows[0].percent, 20)
    rpc.time(now + hour)
    profile(first, account("first@example.invalid"), 55)
    await rpc.get("opus", { force: true })
    assert.equal((await rpc.list(false)).windows[0].pace.recent.status, "runs-out")
    rpc.time(now + 1.5 * hour)
    profile(first, account("next@example.invalid"), 75)
    await rpc.get("opus", { force: true })
    assert.equal((await rpc.list(false)).windows[0].pace.recent.status, "unknown")
  })
})

test("two folders publish one update each for the linked Claude meter and the pair of accounts", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ otherFolder: true }, async (rpc) => {
    const row = await rpc.list()
    assert.equal(row.state, "reached")
    assert.deepEqual(row.accounts.map((account) => account.state), ["reached", "ok"])
    assert.deepEqual(rpc.changes.map(([name, data]) => [name, data.provider, data.state]).sort(), [
      ["updated", PROVIDER, "ok"],
      ["updated", PROVIDER, "reached"],
    ])
  })
})

test("the legacy meter still reads the ordinary and server-selected single profiles", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ options: {}, settings: { configDir: "~/.claude/" } }, async (rpc) => {
    assert.deepEqual((await rpc.list()).windows.map((window) => window.percent), [100])
  })
  await withPlugin({ options: {}, settings: { configDir: second }, extraEnv: { CLAUDE_CONFIG_DIR: second } }, async (rpc) => {
    const row = await rpc.list()
    assert.equal(row.accounts, undefined)
    assert.deepEqual(row.windows.map((window) => window.percent), [34])
  })
})

test("both plans can be used up; stale or reset windows do not say ready", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 100, now + hour)
  await withPlugin({}, async (rpc) => {
    let row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ state }) => state), ["reached", "reached"])
    rpc.time(now + hour)
    row = await rpc.list(false)
    assert.deepEqual(row.accounts.map(({ state }) => state), ["reached", "unknown"])
    assert.deepEqual(row.accounts[1].windows, [])
    rpc.time(now + 2 * hour + 1)
    row = await rpc.list(false)
    assert.deepEqual(row.accounts.map(({ state }) => state), ["stale", "stale"])
    assert.deepEqual(row.accounts[0].windows, [])
  })
})

test("repo config is not allowed to pick a Claude usage subprocess profile", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  profile(outside, account("not-a-profile@example.invalid"), 5)
  await withPlugin({ settings: { configDir: [outside, "~/.claude-1"] } }, async (rpc) => {
    const row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ state }) => state), ["reached", "ok"])
    assert.ok(starts().every((dir) => dir === first || dir === second))
    assert.equal((await rpc.get()).reached, null, "the arbitrary repository profile was never read")
  })
})

test("paid provider settings or inherited credentials do not start a usage probe", async () => {
  for (const options of [
    { settings: { apiKey: "fixture-only" } },
    { settings: { baseURL: "http://unused.invalid" } },
    { extraEnv: { ANTHROPIC_API_KEY: "fixture-only" } },
    { method: "key" },
  ]) {
    await withPlugin(options, async (rpc) => {
      await rpc.list()
      assert.deepEqual(starts(), [])
    })
  }
})

test("a profile with no subscription never gets a usage request; the same login is not two allowances", async () => {
  profile(first, account("first@example.invalid"), 34)
  profile(second, { apiProvider: "firstParty", email: "second@example.invalid", apiKeySource: "user" }, 41)
  await withPlugin({}, async (rpc) => {
    const row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ state }) => state), ["ok", "unknown"])
    assert.ok(!usageCalls().includes(second))
    rpc.time(now + 60_000)
    assert.deepEqual((await rpc.list()).accounts.map(({ state }) => state), ["ok", "unknown"])
  })
  profile(second, account("FIRST@example.invalid"), 41)
  await withPlugin({}, async (rpc) => {
    const row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ state }) => state), ["ok", "unknown"])
    assert.deepEqual(row.accounts[1].windows, [])
  })
})

test("profile symlinks cannot point a usage probe at a different directory", async () => {
  const aliasHome = join(home, "aliased")
  const alias = join(aliasHome, ".claude-1")
  const primary = join(aliasHome, ".claude")
  profile(primary, account("other@example.invalid"), 34)
  symlinkSync(primary, alias, "dir")
  await withPlugin({ extraEnv: { HOME: aliasHome } }, async (rpc) => {
    const row = await rpc.list()
    assert.deepEqual(row.accounts?.map(({ state }) => state), ["ok", "unknown"])
    assert.ok(!readFileSync(join(aliasHome, "starts"), "utf8").includes(alias))
  })
})


test("meter configuration cannot probe arbitrary paths or duplicate a profile", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  profile(outside, account("not-a-profile@example.invalid"), 5)
  for (const claudeAccounts of [["~/.claude", outside], ["~/.claude", "~/.claude"]]) {
    await withPlugin({ options: { claudeAccounts } }, async (rpc) => {
      assert.equal((await rpc.list()).accounts, undefined)
      assert.deepEqual(starts(), [first])
    })
  }
})

test("a pinned alias uses only its Claude account and the underlying model family", async () => {
  profile(first, account("first@example.invalid"), 34)
  profile(second, account("second@example.invalid"), 100)
  const models = [{ providerID: PROVIDER, id: "opus-2", modelID: "opus", settings: { configDir: "~/.claude-1" } }]
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const firstLimit = await rpc.get("opus")
    const secondLimit = await rpc.get("opus-2")
    assert.deepEqual([firstLimit.reached, secondLimit.reached], [false, true])
    assert.equal(secondLimit.account, "claude-2")
  })
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    assert.deepEqual([(await rpc.get("opus")).reached, (await rpc.get("opus-2")).reached], [true, false])
  })
})

test("Claude model account follows its profile pin, not its title or suffix", async () => {
  profile(first, account("first@example.invalid"), 34)
  profile(second, account("second@example.invalid"), 100)
  const models = [
    { providerID: PROVIDER, id: "opus-2", modelID: "opus", name: "Opus (Work)", settings: { configDir: "~/.claude-1" } },
    { providerID: PROVIDER, id: "research-2", modelID: "opus", name: "Research", settings: { configDir: "~/.claude-1" } },
    { providerID: PROVIDER, id: "opus-3", modelID: "opus", name: "Unknown suffix" },
  ]
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const [renamed, secondAlias, unknownSuffix] = await Promise.all([
      rpc.get("opus-2"), rpc.get("research-2"), rpc.get("opus-3"),
    ])
    assert.deepEqual([renamed.reached, renamed.account], [true, "claude-2"])
    assert.deepEqual([secondAlias.reached, secondAlias.account], [true, "claude-2"])
    assert.deepEqual([unknownSuffix.reached, unknownSuffix.account], [false, undefined])
    assert.equal(renamed.label, "5-hour Claude (Account 2) allowance")
  })
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    assert.equal((await rpc.get("opus-2")).reached, false)
    assert.equal((await rpc.get("opus-3")).reached, true)
  })
})

test("one configured Claude account keeps the legacy meter and other providers are unchanged", async () => {
  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  const models = [{ providerID: PROVIDER, id: "opus-2", modelID: "opus", name: "Opus (Work)", settings: { configDir: "~/.claude-1" } }]
  await withPlugin({ options: {}, models }, async (rpc) => {
    await rpc.list()
    const limit = await rpc.get("opus-2")
    assert.equal(limit.reached, true)
    assert.equal(limit.account, undefined)
    assert.deepEqual(starts(), [first], "only the linked profile is read")
  })
  await withPlugin({ options: { claudeAccounts: ["~/.claude"] }, models }, async (rpc) => {
    const limit = await rpc.get("opus-2")
    assert.equal(limit.reached, true)
    assert.equal(limit.account, undefined)
  })
  await withPlugin({ models }, async (rpc) => {
    const other = await rpc.limits({ provider: "meta", model: "opus-2" })
    assert.equal(other.account, undefined)
    assert.equal(other.name, "Meta")
    assert.equal(other.reached, null)
  })
})

test("a forced Claude recovery check bypasses throttling but concurrent requests share each probe", async () => {
  const models = [{ providerID: PROVIDER, id: "opus-2", modelID: "opus", settings: { configDir: "~/.claude-1" } }]
  for (const [model, dir, options] of [["opus", first, {}], ["opus", first], ["opus-2", second]]) {
    profile(first, account("first@example.invalid"), 100)
    profile(second, account("second@example.invalid"), 100)
    await withPlugin({ options, models }, async (rpc) => {
      await rpc.list()
      const prior = await rpc.get(model)
      assert.equal(prior.reached, true)
      rpc.time(now + 1000)
      writeFileSync(join(dir, "usage"), control("usage", {}))
      const failed = await rpc.get(model, { force: true })
      assert.deepEqual(failed, prior, "an unsuccessful probe is not a new observation")
      rpc.time(now + 2000)
      profile(dir, account(dir === first ? "first@example.invalid" : "second@example.invalid"), 12)
      const calls = () => usageCalls().filter((call) => call === dir).length
      const before = calls()
      assert.deepEqual(await rpc.get(model, { fresh: true }), prior)
      assert.deepEqual(await rpc.get(model, { force: "true" }), prior)
      assert.equal(calls(), before)
      const results = await Promise.all(Array.from({ length: 10 }, () => rpc.get(model, { force: true })))
      assert.equal(calls(), before + 1)
      for (const answer of results) {
        assert.equal(answer.reached, false)
        assert.equal(answer.checkedAt, now + 2000)
        assert.equal(answer.account, dir === first ? undefined : "claude-2")
      }
      if (options === undefined) assert.equal((await rpc.get(dir === first ? "opus-2" : "opus")).reached, true)
    })
  }
})

test("forcing a Claude check without a usable reading never invents availability", async () => {
  profile(first, account("first@example.invalid"), 100)
  writeFileSync(join(first, "usage"), control("usage", {}))
  await withPlugin({ options: {} }, async (rpc) => {
    const answer = await rpc.get("opus", { force: true })
    assert.equal(answer.reached, null)
    assert.equal(answer.checkedAt, null)
  })
})

async function waitUntil(check, attempts = 200) {
  for (let i = 0; i < attempts; i++) {
    if (check()) return true
    await new Promise((resolve) => setTimeout(resolve, 10))
  }
  return check()
}

test("Claude model variant configDir overrides account resolution for getLimits without affecting unselected or default", async () => {
  const models = [
    {
      providerID: PROVIDER, id: "sonnet", modelID: "sonnet",
      experimental: { defaultVariant: "work" },
      variants: [
        { id: "work", settings: { configDir: "~/.claude-1" } },
        { id: "plain", settings: { reasoningEffort: "low" } },
        { id: "outside", settings: { configDir: outside } },
      ],
    },
    {
      providerID: PROVIDER, id: "sonnet-2", modelID: "sonnet",
      settings: { configDir: "~/.claude-1" },
      variants: [
        { id: "high", settings: { reasoningEffort: "high" } },
        { id: "primary", settings: { configDir: "~/.claude" } },
        { id: "unset", settings: { configDir: null } },
      ],
    },
  ]

  profile(first, account("first@example.invalid"), 34)
  profile(second, account("second@example.invalid"), 100)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const base = await rpc.get("sonnet")
    const def = await rpc.get("sonnet", { variant: "default" })
    const plain = await rpc.get("sonnet", { variant: "plain" })
    const work = await rpc.get("sonnet", { variant: "work" })
    const workSuffix = await rpc.get("sonnet#work")
    const workRef = await rpc.limits({ provider: PROVIDER, model: { providerID: PROVIDER, id: "sonnet", variant: "work" } })
    const workRefSuffix = await rpc.limits({ provider: PROVIDER, model: { providerID: PROVIDER, id: "sonnet#work" } })
    const workOverride = await rpc.get("sonnet#work", { variant: "plain" })
    const unknownDir = await rpc.get("sonnet", { variant: "outside" })
    const alias = await rpc.get("sonnet-2")
    const inherited = await rpc.get("sonnet-2", { variant: "high" })
    const overriddenPrimary = await rpc.get("sonnet-2", { variant: "primary" })
    const cleared = await rpc.get("sonnet-2", { variant: "unset" })
    const other = await rpc.limits({ provider: "meta", model: "sonnet", variant: "work" })

    assert.deepEqual([base.reached, base.account], [false, undefined], "unselected variant ignores catalog defaultVariant")
    assert.deepEqual([def.reached, def.account], [false, undefined], "variant 'default' behaves like no variant")
    assert.deepEqual([plain.reached, plain.account], [false, undefined], "variant without configDir inherits account 1")
    assert.deepEqual([work.reached, work.account], [true, "claude-2"], "variant pinned to ~/.claude-1 uses account 2")
    assert.equal(work.label, "5-hour Claude (Account 2) allowance")
    assert.deepEqual([workSuffix.reached, workSuffix.account], [true, "claude-2"], "canonical #variant string resolves account 2")
    assert.deepEqual([workRef.reached, workRef.account], [true, "claude-2"], "Model.Ref input shape also resolves variant")
    assert.deepEqual([workRefSuffix.reached, workRefSuffix.account], [true, "claude-2"], "Model.Ref id carrying #variant resolves account 2")
    assert.deepEqual([workOverride.reached, workOverride.account], [false, undefined], "explicit variant argument takes precedence over #variant suffix")
    assert.deepEqual([unknownDir.reached, unknownDir.account], [false, undefined], "unknown directory does not map to account 2")
    assert.deepEqual([alias.reached, alias.account], [true, "claude-2"], "plain string model pin stays backward compatible")
    assert.deepEqual([inherited.reached, inherited.account], [true, "claude-2"], "absent configDir inherits model pin")
    assert.deepEqual([overriddenPrimary.reached, overriddenPrimary.account], [false, undefined], "variant configDir can override back to account 1")
    assert.deepEqual([cleared.reached, cleared.account], [false, undefined], "explicit null overrides model pin")
    assert.deepEqual([other.name, other.reached, other.account], ["Meta", null, undefined], "other providers are unaffected")
  })

  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    assert.deepEqual([(await rpc.get("sonnet")).reached, (await rpc.get("sonnet", { variant: "work" })).reached], [true, false])
    assert.deepEqual([(await rpc.get("sonnet-2")).reached, (await rpc.get("sonnet-2", { variant: "unset" })).reached], [false, true])
  })
})

test("step reply and retry attribution follow the selected Claude model variant", async () => {
  const models = [
    {
      providerID: PROVIDER, id: "sonnet", modelID: "sonnet",
      variants: [{ id: "work", settings: { configDir: "~/.claude-1" } }],
    },
    {
      providerID: PROVIDER, id: "sonnet-2", modelID: "sonnet",
      settings: { configDir: "~/.claude-1" },
      variants: [{ id: "unset", settings: { configDir: null } }],
    },
  ]

  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const rateLimit = { rateLimitType: "five_hour", status: "allowed", utilization: 0.18, resetsAt: reset / 1000 }

    await rpc.emit({ assistantMessageID: "step-work-end", model: { providerID: PROVIDER, id: "sonnet", variant: "work" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "step-work-end", native: { [PROVIDER]: { rateLimit } } }, "session.step.ended")
    assert.equal((await rpc.get("sonnet")).reached, true, "account 2 variant reply must not overwrite primary meter")

    await rpc.emit({ assistantMessageID: "step-work-fail", model: { providerID: PROVIDER, id: "sonnet", variant: "work" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "step-work-fail", native: { [PROVIDER]: { rateLimit } } }, "session.step.failed")
    assert.equal((await rpc.get("sonnet")).reached, true, "account 2 variant failed step must not overwrite primary meter")

    await rpc.emit({ assistantMessageID: "step-unset", model: { providerID: PROVIDER, id: "sonnet-2", variant: "unset" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "step-unset", native: { [PROVIDER]: { rateLimit } } }, "session.step.ended")
    assert.equal((await rpc.get("sonnet")).reached, false, "variant with explicit null configDir attributes to account 1")

    await rpc.emit({ assistantMessageID: "step-default", model: { providerID: PROVIDER, id: "sonnet", variant: "default" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "step-default", native: { [PROVIDER]: { rateLimit: { ...rateLimit, status: "rejected", utilization: 1 } } } }, "session.step.ended")
    assert.equal((await rpc.get("sonnet")).reached, true, "variant 'default' attributes to account 1")
  })

  profile(first, account("first@example.invalid"), 34)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const secondCallsBefore = usageCalls().filter((dir) => dir === second).length
    rpc.time(now + 60_000)
    profile(second, account("second@example.invalid"), 100)

    await rpc.retry({ providerID: PROVIDER, id: "sonnet", variant: "work" })
    const refreshed = await waitUntil(() => usageCalls().filter((dir) => dir === second).length > secondCallsBefore)
    assert.equal(refreshed, true, "account 2 variant refusal refreshes separate accounts")
    assert.equal((await rpc.get("sonnet", { variant: "work", fresh: true })).reached, true, "account 2 meter reflects refreshed 100% usage")
    assert.equal(usageCalls().filter((dir) => dir === second).length, secondCallsBefore + 1, "retry itself performed the single account 2 refresh")
    assert.equal((await rpc.get("sonnet")).reached, false, "account 2 variant refusal must not mark primary reached")

    // Refusal on a variant whose explicit null cleared a model pin still updates primary.
    writeFileSync(join(first, "usage"), control("usage", {}))
    await rpc.retry({ providerID: PROVIDER, id: "sonnet-2", variant: "unset" })
    assert.equal((await rpc.get("sonnet")).reached, true, "cleared pin refusal updates primary meter")
  })
})

test("a Claude variant with route overrides is not mistaken for a subscription", async () => {
  const models = [
    {
      providerID: PROVIDER, id: "sonnet", modelID: "sonnet",
      variants: [
        { id: "api-key", settings: { configDir: "~/.claude-1", apiKey: "fixture-only" } },
        { id: "auth-token", settings: { authToken: "fixture-only" } },
        { id: "base-url", settings: { configDir: "~/.claude-1", baseURL: "https://proxy.invalid" } },
        { id: "headers", settings: { configDir: "~/.claude-1" }, headers: { "x-route": "paid" } },
        { id: "body", settings: { configDir: "~/.claude-1" }, body: { extra: true } },
      ],
    },
    {
      providerID: PROVIDER, id: "paid-base", modelID: "sonnet",
      settings: { apiKey: "fixture-only" },
      variants: [
        { id: "sub", settings: { apiKey: null, configDir: "~/.claude-1" } },
      ],
    },
  ]

  profile(first, account("first@example.invalid"), 100)
  profile(second, account("second@example.invalid"), 100)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const callsBefore = starts().length
    for (const variant of ["api-key", "auth-token", "base-url", "headers", "body"]) {
      const limit = await rpc.get("sonnet", { variant, force: true })
      assert.deepEqual([limit.state, limit.reached, limit.account], ["unknown", null, undefined], `${variant} is not a subscription`)
    }
    assert.equal(starts().length, callsBefore, "route-overridden variants do not start usage probes")

    const clearedRoute = await rpc.get("paid-base", { variant: "sub" })
    assert.deepEqual([clearedRoute.reached, clearedRoute.account], [true, "claude-2"], "explicit null clears inherited apiKey")

    const rateLimit = { rateLimitType: "five_hour", status: "allowed", utilization: 0.12, resetsAt: reset / 1000 }
    await rpc.emit({ assistantMessageID: "step-paid", model: { providerID: PROVIDER, id: "sonnet", variant: "base-url" } }, "session.step.started")
    await rpc.emit({ assistantMessageID: "step-paid", native: { [PROVIDER]: { rateLimit } } }, "session.step.ended")
    assert.equal((await rpc.get("sonnet")).reached, true, "route-overridden variant reply does not overwrite primary meter")
  })

  profile(first, account("first@example.invalid"), 34)
  profile(second, account("second@example.invalid"), 34)
  await withPlugin({ models }, async (rpc) => {
    await rpc.list()
    const callsBefore = starts().length
    rpc.time(now + 60_000)
    await rpc.retry({ providerID: PROVIDER, id: "sonnet", variant: "api-key" })
    await rpc.retry({ providerID: PROVIDER, id: "sonnet", variant: "headers" })
    await rpc.retry({ providerID: PROVIDER, id: "sonnet", variant: "body" })
    await new Promise((resolve) => setTimeout(resolve, 40))
    assert.equal((await rpc.get("sonnet")).reached, false, "route-overridden variant refusal does not mark primary reached")
    assert.equal(starts().length, callsBefore, "route-overridden variant refusal does not probe subscription accounts")
  })
})
