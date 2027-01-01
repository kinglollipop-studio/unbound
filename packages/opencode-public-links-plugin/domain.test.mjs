import assert from "node:assert/strict"
import test from "node:test"
import { careful, deleting, onDomain, remembering, usedFiles, walled } from "./domain.ts"

const key = { accountId: "acc", apiToken: "secret", domain: "example.com", zoneId: "zone" }
const context = { signal: new AbortController().signal }
function setup(refuse = "") {
  const log = []
  const made = { url: "https://unbound-example.example.workers.dev/plan.html", receipt: { script: "unbound-example", bindings: {} } }
  const base = { id: "cloudflare", create: async (input) => { base.sent = input; return made }, update: async (_, input) => { base.sent = input; return made }, delete: async (_, r) => { log.push(`delete ${r.script}`) } }
  const call = async (url, { method, body }) => {
    const path = url.replace("https://api.cloudflare.com/client/v4", "")
    log.push(`${method} ${path}`, ...(body ? [JSON.parse(body)] : []))
    return refuse && path.includes(refuse) ? Response.json({ success: false, errors: [{ code: 1, message: "no" }] }, { status: 403 })
      : Response.json({ success: true, result: { id: "r1" } })
  }
  return { log, base, pages: onDomain(base, key, call) }
}

test("a page gets a name on the domain and loses its workers.dev one", async () => {
  const { log, pages } = setup()
  const made = await pages.create({ id: "art_EXAMPLE", entry: "plan.html", assets: {} }, context)
  assert.equal(made.url, "https://page-example.example.com/plan.html")
  assert.deepEqual(made.receipt, { script: "unbound-example", bindings: {}, host: "page-example.example.com", route: "r1" })
  assert.deepEqual(log, [
    "POST /zones/zone/workers/routes", { pattern: "page-example.example.com/*", script: "unbound-example" },
    "POST /accounts/acc/workers/scripts/unbound-example/subdomain", { enabled: false, previews_enabled: false },
  ])
})

test("an update keeps the address and makes no new route", async () => {
  const { log, pages } = setup()
  const { receipt } = await pages.create({ id: "art_EXAMPLE", entry: "plan.html", assets: {} }, context)
  log.length = 0
  const next = await pages.update("art_EXAMPLE", { id: "art_EXAMPLE", receipt, entry: "plan.html", assets: {} }, context)
  assert.equal(next.url, "https://page-example.example.com/plan.html")
  assert.deepEqual(next.receipt, receipt)
  assert.deepEqual(log, [])
})

test("guarded copies use only the new shell and content hosts, not the legacy address", async () => {
  const { log, pages, base } = setup()
  const guard = { shell: "https://page-generation.example.com", content: "https://content-generation.example.com" }
  const file = { bytes: new TextEncoder().encode(`<meta http-equiv="Content-Security-Policy" content="connect-src 'self'">`) }
  const input = { id: "art_EXAMPLE", entry: "plan.html", guard, assets: { "plan.html": file } }
  const made = await pages.create(input, context)
  assert.equal(made.url, guard.shell + "/")
  assert.deepEqual(log.filter((item) => item.pattern).map((item) => item.pattern),
    ["page-generation.example.com/*", "content-generation.example.com/*"])
  assert.match(new TextDecoder().decode(base.sent.assets["plan.html"].bytes), /https:\/\/content-generation\.example\.com/)
  log.length = 0
  await assert.rejects(pages.update(input.id, { ...input, receipt: made.receipt }, context), /new Worker/)
  const next = { ...guard, shellWorker: false, content: "https://content-new-release.example.com" }
  assert.equal((await pages.create({ ...input, guard: next }, context)).url, made.url)
  assert.deepEqual(log.filter((item) => item.pattern).map((item) => item.pattern), ["content-new-release.example.com/*"])
})

test("taking a page down removes its route and its Worker", async () => {
  const { log, pages } = setup()
  await pages.delete("art_EXAMPLE", { script: "unbound-example", route: "r1" }, context)
  assert.deepEqual(log, ["DELETE /zones/zone/workers/routes/r1", "delete unbound-example"])
})

for (const step of ["/routes", "/subdomain"]) test(`nothing stays public when ${step} fails`, async () => {
  const { log, pages } = setup(step)
  await assert.rejects(pages.create({ id: "art_EXAMPLE", entry: "plan.html", assets: {} }, context), /failed: 1: no/)
  assert.equal(log.at(-1), "delete unbound-example")
  if (step === "/subdomain") assert.ok(log.includes("DELETE /zones/zone/workers/routes/r1"))
})

test("without a domain the provider stays as it is", () => {
  const { base } = setup()
  assert.equal(onDomain(base, { ...key, domain: undefined }), base)
})

test("every page is sandboxed, and other uploads pass unchanged", async () => {
  let sent
  const call = walled(async (_, init) => { sent = init.body; return Response.json({}) })
  const form = new FormData()
  form.set("metadata", new Blob([JSON.stringify({ main_module: "a", assets: { jwt: "j", config: { not_found_handling: "none" } } })]))
  await call("https://api.cloudflare.com/x", { method: "PUT", body: form })
  const { assets } = JSON.parse(await sent.get("metadata").text())
  assert.equal(assets.config.not_found_handling, "none")
  assert.match(assets.config._headers, /^\/\*\n  Content-Security-Policy: sandbox allow-scripts /)
  assert.doesNotMatch(assets.config._headers, /allow-same-origin/)
  await call("https://api.cloudflare.com/x", { method: "POST", body: "{}" })
  assert.equal(sent, "{}")
})

test("a page's rules name its own address, and its other files stay as they are", async () => {
  const { base, pages } = setup()
  const rules = (own) => `<meta http-equiv="Content-Security-Policy" content="connect-src ${own} data:"><p>'self'</p>`
  const css = { bytes: new TextEncoder().encode("'self'"), contentType: "text/css" }
  await pages.create({ id: "art_EXAMPLE", entry: "index.html", assets: { "index.html": { bytes: new TextEncoder().encode(rules("'self'")), contentType: "text/html" }, "a.css": css } }, context)
  assert.equal(new TextDecoder().decode(base.sent.assets["index.html"].bytes), rules("'self' https://page-example.example.com"))
  assert.equal(base.sent.assets["a.css"], css)
})

const file = (words) => ({ bytes: new TextEncoder().encode(words) })

test("only the files a page uses go online", () => {
  const assets = {
    "index.html": file(`<link href="css/look.css"><script>for (const n of ["jan", "feb"]) load("data/" + n + ".json")</script><p>notes</p>`),
    "css/look.css": file("@import 'deep.css'"), "css/deep.css": file(""), "data/jan.json": file(""), "data/feb.json": file(""),
    "notes.txt": file("private"), "0-unbound-copy.json": file("{}"),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), ["index.html", "css/look.css", "css/deep.css", "data/jan.json", "data/feb.json"])
})

test("a page whose publishing fails halfway is taken down", async () => {
  const down = [], input = { id: "art_EXAMPLE", entry: "index.html", assets: { "index.html": file("") } }
  const base = { create: async () => { throw new Error("schedules failed") }, delete: async (_, r) => { down.push(r.script) } }
  await assert.rejects(careful(base, "unbound").create(input, context), /^Error: schedules failed$/)
  assert.deepEqual(down, ["unbound-example"])
  let tries = 0
  base.delete = async () => { tries++; throw new Error("offline") }
  await assert.rejects(careful(base, "unbound", 1).create(input, context), /may still be online: delete the Worker unbound-example/)
  assert.equal(tries, 3)
})

test("an address keeps signs that mean something else in a link", async () => {
  const { pages } = setup()
  assert.equal((await pages.create({ id: "art_EXAMPLE", entry: "a/what? #1.html", assets: {} }, context)).url, "https://page-example.example.com/a/what%3F%20%231.html")
})

test("a page from before the domain keeps its address", async () => {
  const { log, base, pages } = setup()
  const made = await pages.update("art_EXAMPLE", { receipt: { script: "unbound-example" }, entry: "plan.html", assets: {} }, context)
  assert.equal(made.url, "https://unbound-example.example.workers.dev/plan.html")
  assert.deepEqual(log, [])
  assert.ok(base.sent)
})

test("a drawing opened by itself can't load anything from elsewhere", async () => {
  let sent
  const form = new FormData()
  form.set("metadata", new Blob([JSON.stringify({ assets: { jwt: "j" } })]))
  await walled(async (_, init) => { sent = init.body; return Response.json({}) })("https://api.cloudflare.com/x", { method: "PUT", body: form })
  const { assets } = JSON.parse(await sent.get("metadata").text())
  assert.match(assets.config._headers, /\n\/\*\.svg\n  Content-Security-Policy: default-src 'none';/)
  assert.doesNotMatch(assets.config._headers, /https?:/)
})

test("deleting an artifact takes down its public pages and keeps the ones that stayed online", async () => {
  const kept = new Map(), gone = [], storage = { get: async (key) => kept.get(key), set: async (key, value) => void kept.set(key, value) }
  const pages = remembering({ create: async () => ({}), update: async () => ({}) }, storage)
  const copy = { assets: { "0-unbound-copy.json": file(JSON.stringify({ of: "art_1" })) } }
  await pages.create({ id: "art_a", ...copy }, context)
  await pages.update("art_a", copy, context)
  await pages.update("art_b", copy, context)
  await pages.create({ id: "art_c", assets: { "index.html": file("") } }, context)
  const tool = { id: "opencode_artifact_delete", execute: async ({ id }) => { if (id === "art_b") throw new Error("offline"); gone.push(id) } }
  const event = { tool: tool.id, status: "completed", input: { id: "art_1" }, result: { output: { id: "art_1", deleted: true } } }
  await deleting({ storage, tool: { list: async () => [tool] } })(event)
  assert.deepEqual(gone, ["art_a"])
  assert.deepEqual(kept.get("copies:art_1"), ["art_b"])
  assert.match(event.result.output.publicPage, /still online.*art_b/)
  assert.equal(event.result.output.deleted, true)
})

test("public copy create and update send the exact named JSON, not its same-named draft", async () => {
  const assets = {
    "index.html": file(`<script>fetch("public/data.json?next=draft/data.json#draft/data.json")</script>`),
    "draft/data.json": file('{"sample":"draft"}'),
    "public/data.json": file('{"sample":"public"}'),
    "0-unbound-copy.json": file('{"of":"art_example","look":"synthetic"}'),
  }
  const sent = []
  const base = { create: async (input) => sent.push(input), update: async (_, input) => sent.push(input) }
  const publish = careful(base, "unbound")
  const input = { id: "art_EXAMPLE", entry: "index.html", assets }
  await publish.create(input, context)
  await publish.update(input.id, input, context)
  assert.equal(sent.length, 2)
  for (const upload of sent) {
    assert.deepEqual(Object.keys(upload.assets), ["index.html", "public/data.json"])
    assert.equal(new TextDecoder().decode(upload.assets["public/data.json"].bytes), '{"sample":"public"}')
  }
})

test("a quoted path with spaces is not also a mention of its colliding suffix", () => {
  const assets = {
    "index.html": file(`<a href="public/file with spaces.json">File</a>`),
    "public/file with spaces.json": file("{}"), "spaces.json": file("{}"), "draft/spaces.json": file("{}"),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), ["index.html", "public/file with spaces.json"])
})

test("unique filename and quoted stem rules survive collisions in the same bundle", () => {
  const assets = {
    "index.html": file(`<p>prefix-only.txt-suffix and report%20with%20spaces.txt</p><script>load("month"); show("one/report.css")</script>`),
    "notes/only.txt": file(""), "notes/report with spaces.txt": file(""), "data/month.json": file(""),
    "one/report.css": file(""), "two/report.css": file(""),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), [
    "index.html", "notes/only.txt", "notes/report with spaces.txt", "data/month.json", "one/report.css",
  ])
})

test("colliding basenames and stems use exact paths and may both be explicitly selected", () => {
  const assets = {
    "pages/index.html": file(`<link href="../css/look.css"><img src="/media/one/tile.svg"><img src="media/two/tile.svg"><p>"labels/summary"</p>`),
    "css/look.css": file(`@import "./nested/base.css"`),
    "css/nested/base.css": file(`a{background:url("tone.svg")} b{background:url("swatch.svg")}`),
    "css/nested/tone.svg": file(""), "pages/swatch.svg": file(""), "draft/tone.svg": file(""), "draft/swatch.svg": file(""),
    "media/one/tile.svg": file(""), "media/two/tile.svg": file(""), "other/tile.svg": file(""),
    "labels/summary.json": file(""), "draft/summary.txt": file(""),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "pages/index.html")), [
    "pages/index.html", "css/look.css", "css/nested/base.css", "css/nested/tone.svg",
    "pages/swatch.svg", "media/one/tile.svg", "media/two/tile.svg", "labels/summary.json",
  ])
})

test("a unique full filename does not pick another file with the same stem", () => {
  const assets = {
    "index.html": file(`example/caption.json`), "example/caption.json": file(""), "draft/caption.txt": file(""),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), ["index.html", "example/caption.json"])
})

test("quoted stem resolution keeps dots in directory names", () => {
  const assets = { "index.html": file(`load("docs.v2/summary")`), "docs.v2/summary": file(""), "draft/summary.md": file("") }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), ["index.html", "docs.v2/summary"])
})

test("a colliding mention can add nothing when every choice was independently selected", () => {
  const assets = {
    "index.html": file(`<img src="tile.svg"><link href="gallery.css"><script src="gallery.js"></script><a href="extra.html">Extra</a>`),
    "gallery.css": file(""), "gallery.js": file(`document.getElementById("gallery")`),
    "extra.html": file(`<img src="public/tile.svg"><img src="draft/tile.svg">`),
    "public/tile.svg": file(""), "draft/tile.svg": file(""),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), Object.keys(assets))
})

for (const [reference, first, second] of [
  ["tile.svg", "public/tile.svg", "draft/tile.svg"],
  ["chart", "pages/chart.svg", "pages/chart.png"],
  ["folder/data.json", "pages/folder/data.json", "folder/data.json"],
]) test(`an ambiguous ${reference} stops before provider create or update`, async () => {
  const input = { id: "art_EXAMPLE", entry: "pages/index.html", assets: {
    "pages/index.html": file(`<script>load("${reference}")</script>`), [first]: file(""), [second]: file(""),
  } }
  const actions = []
  const base = {
    create: async () => actions.push("create"), update: async () => actions.push("update"), delete: async () => actions.push("delete"),
  }
  const publish = careful(base, "unbound")
  const verify = (error) => error.status === 422 && error.message.includes("Spell out") &&
    error.message.includes(first) && error.message.includes(second) && !error.message.includes("\n")
  await assert.rejects(publish.create(input, context), verify)
  await assert.rejects(publish.update(input.id, input, context), verify)
  assert.deepEqual(actions, [])
})

test("an exact filename is not taken from a longer path or a remote URL", () => {
  const assets = {
    "index.html": file(`https://example.invalid/public/data.json and files/longer-data.json
      <img src="data:text/plain;base64,public/data.json">`),
    "public/data.json": file(""), "draft/data.json": file(""),
  }
  assert.deepEqual(Object.keys(usedFiles(assets, "index.html")), ["index.html"])
})

for (const { title, html, paths, wanted } of [
  {
    title: "an exact percent-decoded reference still resolves after the copy dropped its same-named draft",
    html: `<script>fetch("public/%64ata.json?next=draft/%64ata.json")</script>`,
    paths: { "public/data.json": '{"sample":"public"}' },
    wanted: "public/data.json",
  },
  {
    title: "a nested inline CSS URL selects the intended same-named file",
    html: `<div style="background:url('public/tile.svg');content:'url(draft/tile.svg)'"></div>`,
    paths: { "public/tile.svg": "<svg><title>public</title></svg>", "draft/tile.svg": "<svg><title>draft</title></svg>" },
    wanted: "public/tile.svg",
  },
]) test(title, async () => {
  // The app sends the original reference text, the selected paths, and its copy marker.
  const assets = Object.fromEntries(Object.entries({
    "index.html": html, ...paths, "0-unbound-copy.json": '{"of":"art_example","look":"synthetic"}',
  }).map(([path, text]) => [path, file(text)]))
  const sent = []
  const base = { create: async (input) => sent.push(input), update: async (_, input) => sent.push(input) }
  const publicLinks = careful(base, "unbound")
  const input = { id: "art_EXAMPLE", entry: "index.html", assets }
  await publicLinks.create(input, context)
  await publicLinks.update(input.id, input, context)
  assert.equal(sent.length, 2)
  for (const upload of sent) {
    assert.deepEqual(Object.keys(upload.assets), ["index.html", wanted])
    assert.equal(new TextDecoder().decode(upload.assets[wanted].bytes), paths[wanted])
  }
})
for (const { title, page, scripts = {}, wanted } of [
  {
    title: "a JavaScript style assignment uses the ordinary path matcher",
    page: `<script>const style = "public/theme.css"</script>`,
    wanted: "public/theme.css",
  },
  {
    title: "an external script's style assignment uses the ordinary path matcher",
    page: `<script src="theme.js"></script>`,
    scripts: { "theme.js": `const style = "public/theme.css"` },
    wanted: "public/theme.css",
  },
  {
    title: "a quoted angle bracket does not hide the next HTML style attribute",
    page: `<div title="a > b" style="background:url('public/tile.svg')"></div>`,
    wanted: "public/tile.svg",
  },
  {
    title: "an apparent style attribute inside script text is not a nested CSS reference",
    page: `<script>/* <div style="background:url('drafts/tile.svg')"> is only script text. */</script>`,
    wanted: undefined,
  },
]) test(title, async () => {
  const files = {
    "index.html": page, ...scripts,
    "public/theme.css": "body { color: green }", "drafts/theme.css": "body { color: gray }",
    "public/tile.svg": "<svg><title>Public</title></svg>", "drafts/tile.svg": "<svg><title>Draft</title></svg>",
    "0-unbound-copy.json": '{"of":"art_example","look":"synthetic"}',
  }
  const assets = Object.fromEntries(Object.entries(files).map(([path, text]) => [path, file(text)]))
  const input = { id: "art_EXAMPLE", entry: "index.html", assets }
  const expected = ["index.html", ...Object.keys(scripts), ...(wanted ? [wanted] : [])]
  const sent = []
  const publicLinks = careful({ create: async (payload) => sent.push(payload), update: async (_, payload) => sent.push(payload) }, "unbound")
  await publicLinks.create(input, context)
  await publicLinks.update(input.id, input, context)
  assert.equal(sent.length, 2)
  for (const upload of sent) {
    assert.deepEqual(Object.keys(upload.assets), expected)
    if (wanted) assert.equal(new TextDecoder().decode(upload.assets[wanted].bytes), files[wanted])
  }
  assert.deepEqual(Object.keys(usedFiles(assets, input.entry)), expected)
})
