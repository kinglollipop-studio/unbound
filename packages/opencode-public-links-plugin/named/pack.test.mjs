import assert from "node:assert/strict"
import test from "node:test"
import { packNamed, MAX_DOCUMENT_BYTES } from "./pack.mjs"
import { injectWorkspace } from "./workspace.mjs"

const entry = "pages/index.html"
const html = (body) => `<!doctype html><html><head><meta charset="utf-8"></head><body>${body}</body></html>`
const bytes = (files) => Object.fromEntries(Object.entries(files).map(([path, content]) =>
  [path, new Uint8Array(Buffer.from(content))]))

test("pack only referenced approved bytes and inject the bridge before artifact code", async () => {
  const packed = await packNamed(entry, bytes({
    [entry]: html('<link rel="stylesheet" href="theme.css"><script type="module" src="view.mjs"></script><script src="classic.js"></script>'),
    "pages/theme.css": 'p { background-image: url("../mark.png") }',
    "pages/view.mjs": 'import "./state.mjs";',
    "pages/state.mjs": 'export const x = 1',
    "pages/classic.js": 'fetch("fields.json")',
    "pages/fields.json": '{"note":"approved"}',
    "mark.png": "approved sample",
    "unreferenced.txt": "DO NOT INCLUDE",
  }))
  assert.match(packed, /data:image\/png;base64,/)
  assert.match(packed, /data:application\/json;base64,/)
  assert.match(packed, /unbound-pack:/)
  assert.doesNotMatch(packed, /DO NOT INCLUDE|unboundAnswers/)
  const served = injectWorkspace(packed)
  assert.ok(served.indexOf("Content-Security-Policy") < served.indexOf("unboundAnswers"))
  assert.ok(served.indexOf("unboundAnswers") < served.indexOf('import "unbound-pack:'))
  assert.throws(() => injectWorkspace(served), /not an approved packed document/)
  assert.throws(() => injectWorkspace(html("raw document")), /not an approved packed document/)
})

test("never resolves external, excluded, or reserved dependencies", async () => {
  for (const markup of [
    '<script src="unreviewed.js"></script>',
    '<link rel="stylesheet" href="https://example.invalid/private.css">',
    '<img src="../../not-in-snapshot.png">',
    '<script src="../__unbound/private.js"></script>',
  ]) {
    await assert.rejects(packNamed(entry, bytes({ [entry]: html(markup) })), error =>
      /missing local dependency|unsupported URL|leaves the approved snapshot|reserved/.test(error.message) &&
      !/example\.invalid|private\.(js|css)|unreviewed\.js/.test(error.message))
  }
  await assert.rejects(packNamed(entry, bytes({ [entry]: html("<p>ok</p>"), "pages/0-unbound-copy.json": "{}" })), /reserved/)
  await assert.rejects(packNamed(entry, bytes({ [entry]: html("<!--unbound:named-workspace-->") })), /reserved/)
  await assert.rejects(packNamed(entry, bytes({ [entry]: html('<div id="__unbound-workspace"></div>') })), /reserved/)
  await assert.rejects(packNamed(entry, bytes({ [entry]: html('<div id="&#95;&#95;unbound-workspace"></div>') })), /reserved/)
  await assert.rejects(packNamed(entry, { [entry]: html("not bytes") }), /byte array/)
})

test("keeps separately reviewed markup available and refuses unsupported interactions and known WebRTC references", async () => {
  const content = bytes({ [entry]: html('<div id="view"></div><script>document.querySelector("#view").innerHTML = "<b>Page</b>"</script>') })
  assert.match(await packNamed(entry, content, { allowReviewedRuntimeMarkup: true }), /innerHTML/)
  for (const [source, reason] of [
    ["const moduleFile = './page.mjs'; import(moduleFile)", /non-literal dynamic import/],
    ["const path = './fields.json'; fetch(path)", /only direct fetch/],
    ['document.createElement("script")', /runtime-generated loading element/],
    ['document.body.insertAdjacentHTML("beforeend", "<p>New</p>")', /runtime-generated markup/],
    ["const connection = RTCPeerConnection", /unsupported script capability/],
    ["const connection = window['webkit' + 'RTCPeerConnection']", /unsupported script capability/],
  ]) {
    await assert.rejects(packNamed(entry, bytes({ [entry]: html(`<script>${source}</script>`) }),
      { allowReviewedRuntimeMarkup: true }), reason)
  }
  await assert.rejects(packNamed(entry, bytes({ [entry]: html('<script defer src="later.js"></script>') })), /unsupported script attributes/)
  await assert.rejects(packNamed(entry, bytes({ [entry]: html('<link rel="alternate stylesheet" href="theme.css">') })), /unsupported URL attribute/)
})

test("packs ordinary generated markup and geometric styles without requesting a markup exception", async () => {
  const packed = await packNamed(entry, bytes({
    [entry]: html('<svg><g id="shape"></g></svg><div id="view"></div><script src="card.js"></script>'),
    "pages/card.js": `
      const node = document.querySelector("#view")
      const labels = ["First", "Second"]
      const rendered = (node.innerHTML = labels.map(label => '<button type="button">' + label + '</button>').join(""))
      ;(document.querySelector("#shape")).innerHTML = '<circle cx="3" cy="3" r="3"/>'
      const width = 10
      node.style.cssText = \`width:\${width}px;left:\${width + 2}px\`
      document.body.dataset.rendered = rendered.length
    `,
  }))
  assert.match(packed, /__unboundNamedDOM\.markup\(/)
  assert.match(packed, /__unboundNamedDOM\.style\(/)
  assert.ok(packed.indexOf("Content-Security-Policy") < packed.indexOf("const __unboundNamedDOM"))
  assert.ok(packed.indexOf("const __unboundNamedDOM") < packed.indexOf("const labels"))
  await assert.rejects(packNamed(entry, bytes({
    [entry]: html('<script>document.body.style.cssText = "background-image:url(private.png)"</script>'),
  })), /unsupported .*CSS URL/)
  await assert.rejects(packNamed(entry, bytes({
    [entry]: html('<script>document.body.innerHTML += "<p>New</p>"</script>'),
  })), /runtime-generated markup/)
})
test("size checks count UTF-8 bytes and reserve room for the workspace bridge", async () => {
  const nearLimit = bytes({ [entry]: html("界".repeat(Math.floor((MAX_DOCUMENT_BYTES - 300) / 3))) })
  await assert.rejects(packNamed(entry, nearLimit), /size limit/)
  assert.equal(MAX_DOCUMENT_BYTES, 1_500_000)
})

test("a watercolor painting artifact packs flat without Unbound's own brush script", async () => {
  const { dress } = await import("../../opencode-artifacts-plugin/theme.mjs")
  const source = '<!doctype html><html><head><meta charset="utf-8"><title>Test</title></head><body><h1>Hello</h1><p>Some words here.</p><svg class="painting" viewBox="0 0 100 100"><rect x="1" y="1" width="50" height="50" fill="#a33"/></svg></body></html>'
  const files = dress({ "index.html": source }, "Test")
  assert.ok(Object.hasOwn(files, "unbound.js"))
  const packed = await packNamed("index.html", bytes(files))
  assert.match(packed, /<svg class="painting"/)
  assert.doesNotMatch(packed, /unbound\.js/)
})
