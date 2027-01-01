import test from "node:test"
import assert from "node:assert/strict"
import { TONES, SCENES, PIGMENTS } from "./scenes.mjs"
import { readFileSync } from "node:fs"
import { BRUSH, STYLE, choose, css, dress, tint } from "./theme.mjs"

const guide = readFileSync(new URL("./skills/make-artifacts/SKILL.md", import.meta.url), "utf8")

const light = (hex) => {
  const [r, g, b] = [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
  return 0.2126 * r + 0.7152 * g + 0.0722 * b
}
const contrast = (a, b) => { const [x, y] = [light(a), light(b)].sort((p, q) => q - p); return (x + 0.05) / (y + 0.05) }
const mix = (a, b, part) => "#" + [1, 3, 5].map((i) => Math.round(parseInt(a.slice(i, i + 2), 16) * part + parseInt(b.slice(i, i + 2), 16) * (1 - part)).toString(16).padStart(2, "0")).join("")

test("text and accents stay readable in every tone", () => {
  for (const [name, tone] of Object.entries(TONES)) for (const [mode, ink, mut] of [["day", "#1f1e1c", "#5a5852"], ["night", "#f4f3f1", "#c0beb9"]]) {
    const { acc, bg, band } = tone[mode]
    for (const back of [bg, band, mix(acc, bg, 0.13)]) for (const text of [acc, ink, mut])
      assert.ok(contrast(text, back) >= 4.5, `${name} ${mode}: ${text} on ${back} is ${contrast(text, back).toFixed(2)}`)
  }
})

test("the page chooses, then its title, and a wrong name falls back", () => {
  assert.deepEqual(choose(`<html data-scene="sea" data-tone="dusk">`, "Budget"), { own: false, scene: "sea", tone: "dusk", top: "plain", type: "paper", accent: undefined })
  assert.deepEqual(choose("<h1>Household budget</h1>"), { own: false, scene: "desert", tone: "ochre", top: "plain", type: "paper", accent: undefined })
  assert.deepEqual(choose(`<html data-scene="constructor" data-tone="__proto__"><h1>Household budget</h1>`), { own: false, scene: "desert", tone: "ochre", top: "plain", type: "paper", accent: undefined })
})

test("a page gets the look once, and keeps its own files", () => {
  const once = dress({ "index.html": "<h1>Hello</h1><p>There</p>", "app.js": "1" })
  assert.deepEqual(Object.keys(once).sort(), ["app.js", "index.html", STYLE])
  assert.match(once["index.html"], /^<!doctype html>[\s\S]*viewport[\s\S]*unbound\.css/)
  assert.deepEqual(dress(once), once)
  assert.ok(Object.hasOwn(dress({ "index.html": "<style>.total{background:red}</style><h1>Hi</h1>" }), STYLE))
})

test("the page says which colors it carries", () => {
  const tag = (html) => dress({ "index.html": html })["index.html"].match(/<html[^>]*>/)[0]
  assert.equal(tag("<h1>Garden plan</h1>"), `<html lang="en" data-scene="meadow" data-tone="sage" data-top="plain" data-type="paper">`)
  assert.equal(tag(`<html data-scene='volcano' lang="de" data-tone=lake><h1>Garden plan</h1>`), `<html lang="de" data-scene="meadow" data-tone="lake" data-top="plain" data-type="paper">`)
  assert.equal(tag("<head><title>Our trip</title></head><h1>Our trip</h1>"), tag("<h1>Our trip</h1>"))
})

test("a page opens with a picture only when it brings one", () => {
  // Pages from earlier versions carry a scene and an opening. They lose the landscape with their next change.
  const page = dress({ "index.html": `<html data-scene="sea" data-top="wide"><header><h1>Budget</h1></header>` })
  assert.match(page["index.html"], /data-top="plain"/)
  assert.doesNotMatch(page["unbound.css"], /var\(--art\)|unbound-day/)
  assert.ok(!Object.hasOwn(page, BRUSH))
  const drawn = dress({ "index.html": `<html data-top="wide"><header>\n<svg class="painting" viewBox="0 0 1200 460"></svg><h1>Acadia</h1></header>` })
  assert.match(drawn["index.html"], /data-top="wide"/)
  assert.ok(Object.hasOwn(drawn, BRUSH))
  const inside = dress({ "index.html": `<html data-top="wide"><header><h1>Knots</h1></header><section><svg class="painting" viewBox="0 0 60 60"></svg></section>` })
  assert.match(inside["index.html"], /data-top="plain"/)
  assert.ok(Object.hasOwn(inside, BRUSH))
})

test("the page takes the full width, whatever the app gives a plain page", () => {
  const css = dress({ "index.html": "<h1>Trip</h1>" })["unbound.css"]
  const body = css.match(/^body\{[^}]*\}/m)[0]
  for (const rule of ["margin:0", "padding:0", "max-width:none"]) assert.ok(body.includes(rule), rule)
})

test("a page with its own look, and a file that is no page, stay as they are", () => {
  for (const files of [{ "index.html": "<style>:root{--a:1}\nbody{margin:0;background:#111}</style><h1>Mine</h1>" }, { "notes.md": "# Hi" }]) assert.equal(dress(files), files)
})

test("the guide names every tone, face and opening", () => {
  for (const selection of ["clay, sage, lake, dusk, ochre, slate", "paper, book, workshop, plain, round", "beside`, `wide` or `strip"])
    assert.ok(guide.includes(selection), selection)
  assert.ok(css("sage").includes("@layer unbound"))
})

test("every piece the guide offers has a style", () => {
  const offered = new Set([
    ...[...guide.matchAll(/class="([\w -]+)"/g)].flatMap(([, names]) => names.split(" ")),
    ...[...guide.matchAll(/`\.([\w-]+)`/g)].map(([, name]) => name),
  ])
  const sheet = css("sage")
  for (const name of ["full", "split", "stage", "scroll", "painting"]) assert.ok(offered.has(name), name)
  for (const name of offered) assert.match(sheet, new RegExp(`\\.${name}\\b`), name)
})

test("a page's own accent is kept, and made readable by day and by night", () => {
  for (const accent of ["#ffcc00", "#101010", "#ffffff", "#8a2f4b", "#00ff00"]) for (const [name, tone] of Object.entries(TONES)) for (const [mode, ink, mut] of [["day", "#1f1e1c", "#5a5852"], ["night", "#f4f3f1", "#c0beb9"]]) {
    const { acc, bg, band } = tint(tone[mode], accent, mode)
    for (const back of [bg, band, mix(acc, bg, 0.13)]) for (const text of [acc, ink, mut])
      assert.ok(contrast(text, back) >= 4.5, `${accent} ${name} ${mode}: ${text} on ${back} is ${contrast(text, back).toFixed(2)}`)
  }
  const page = dress({ "index.html": `<html data-accent="#8A2F4B" data-type="book" data-top="beside"><header><svg class="painting"></svg><h1>Letters</h1></header>` })
  assert.ok(page[STYLE].includes("--acc:light-dark(#8a2f4b,"))
  assert.match(page["index.html"], /data-accent="#8A2F4B".*data-top="beside" data-type="book"/)
})

test("every pigment the guide offers exists", () => {
  const sheet = css("sage")
  for (const [, name] of guide.matchAll(/`--(\w+)`/g)) assert.ok(sheet.includes(`--${name}:`), name)
  assert.ok(Object.keys(PIGMENTS).every((name) => guide.includes("`--" + name + "`")))
})

test("a page with a look of its own keeps the colors it uses, and nothing else is added", () => {
  const own = (style) => dress({ "index.html": `<!doctype html><html data-look="own" data-tone="sage"><head><title>App</title><style>${style}</style></head><body><main>Hi</main></body></html>` })
  const page = own("main{color:var(--ink)}")
  assert.deepEqual(Object.keys(page).sort(), ["index.html", "unbound.css"])
  assert.match(page["unbound.css"], /--ink:/)
  assert.doesNotMatch(page["unbound.css"], /unbound-day|svg/)
  assert.doesNotMatch(page["index.html"], /unbound\.js/)
  assert.match(page["unbound.css"], /body\{max-width:none;margin:0;padding:0\}/)
  assert.deepEqual(Object.keys(own("main{color:red}")), ["index.html", "unbound.css"])
})
