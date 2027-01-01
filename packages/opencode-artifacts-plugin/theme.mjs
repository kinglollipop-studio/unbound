// Unbound's house look for artifacts. A model writes plain HTML; this adds the stylesheet and a painting that fits the subject.
import fs from "node:fs"
import { TONES, SCENES, PIGMENTS, hash } from "./scenes.mjs"

export const STYLE = "unbound.css"
export const DAY = "unbound-day.svg"
export const NIGHT = "unbound-night.svg"
export const BRUSH = "unbound.js"
export const OURS = [STYLE, DAY, NIGHT, BRUSH]

// The faces come with Apple's systems; elsewhere each falls back to its kind.
export const TYPES = {
  paper: { say: "a warm serif, the usual", font: `ui-serif,"New York","Iowan Old Style",Charter,Georgia,serif` },
  book: { say: "an old book face; stories, history, letters", font: `"Hoefler Text",Baskerville,"Libre Baskerville",Palatino,Georgia,serif` },
  workshop: { say: "a sturdy slab; making, building, food, tools", font: `Rockwell,"Roboto Slab","American Typewriter",ui-serif,serif` },
  plain: { say: "a clear sans; data, engineering, products", font: `"Avenir Next",Avenir,-apple-system,"Segoe UI",Inter,sans-serif` },
  round: { say: "soft and friendly; children, home, play", font: `ui-rounded,"SF Pro Rounded",Nunito,"Avenir Next",sans-serif` },
}

// Only for a page whose picture explains something. Every other page opens with its own content.
export const TOPS = {
  plain: "no picture above, the usual",
  beside: "title on the left, the picture on the right; one object that the page explains",
  wide: "the picture across the page above the title; only for a place or journey the reader has to see first",
  strip: "the picture as a low band",
}

const TOPICS = [
  ["ochre", "desert", /\b(money|budget|price|cost|invoice|tax|financ|bank|recipe|cook|food|bread|histor|harvest|cheap)/i],
  ["slate", "rain", /\b(incident|outage|legal|contract|law|security|risk|audit|breach|postmortem|failure)/i],
  ["dusk", "stars", /\b(music|song|film|movie|book|novel|night|sleep|astro|space|star|dream|story)/i],
  ["sage", "meadow", /\b(garden|plant|health|fitness|home|house|kitchen|wellness|diet|nature|farm)/i],
  ["sage", "forest", /\b(hik|trail|camp|forest|park|wildlife)/i],
  ["lake", "sea", /\b(beach|ocean|sea|boat|sail|cruise|ship|travel|trip|itinerary|flight|island)/i],
  ["lake", "mountains", /\b(architect|infrastructure|roadmap|migration|deploy|server|database|system)/i],
  ["lake", ["lake", "mountains", "clouds", "hills", "stars"], /\b(research|report|data|analysis|study|benchmark|model|evaluat|compar|transcri|code|engineer|api)/i],
  ["clay", "city", /\b(city|office|market|customer|compan|business|sales|hiring|store)/i],
]

// The page's own choice wins. Without one, its title decides, and an unknown subject still gets its own hills.
export function choose(html, title = "") {
  const tag = html.match(/<html\b[^>]*>/i)?.[0] ?? ""
  const said = (name) => tag.match(new RegExp(`\\bdata-${name}\\s*=\\s*["']?([\\w-]+)`, "i"))?.[1]?.toLowerCase()
  const words = `${title} ${html.match(/<title>([^<]*)/i)?.[1] ?? ""} ${html.match(/<h1[^>]*>([^<]*)/i)?.[1] ?? ""}`
  const topic = TOPICS.find(([, , test]) => test.test(words))
  const tones = Object.keys(TONES), scenes = ["hills", "lake", "mountains", "clouds", "meadow"], pick = hash(words)
  const tone = said("tone"), scene = said("scene")
  // A page that paints its own background without choosing a scene was designed as a whole, so it stays as it is.
  const designed = !scene && !tone && [...html.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style>/gi)].some(([, rules]) => /(^|[}\s,])(body|html)\b[^{}]*\{[^}]*background/i.test(rules))
  return {
    own: said("look") === "own" || designed,
    // A picture above the title is something the page has to ask for, and it brings that picture itself.
    top: /<header\b[^>]*>\s*<svg\b[^>]*\bpainting\b/i.test(html) ? (Object.hasOwn(TOPS, said("top") ?? "") ? said("top") : "beside") : "plain",
    type: Object.hasOwn(TYPES, said("type") ?? "") ? said("type") : "paper",
    accent: tag.match(/\bdata-accent\s*=\s*["']?(#[0-9a-f]{6})\b/i)?.[1]?.toLowerCase(),
    tone: Object.hasOwn(TONES, tone ?? "") ? tone : topic?.[0] ?? tones[pick % 4],
    scene: Object.hasOwn(SCENES, scene ?? "") ? scene : typeof topic?.[1] === "string" ? topic[1] : (topic?.[1] ?? scenes)[(pick >>> 4) % 5],
  }
}

// Returns the files with the look added, or the same object when the page keeps its own.
export function dress(files, title = "") {
  const entry = Object.hasOwn(files, "index.html") ? "index.html" : Object.keys(files).find((name) => /^[^/]+\.html?$/i.test(name))
  if (!entry || typeof files[entry] !== "string") return files
  const html = files[entry], look = choose(html, title)
  // A game or mockup fills the whole screen, without the margins and column that the app gives plain pages.
  if (look.own && /<html\b[^>]*\bdata-look\s*=\s*["']?own\b/i.test(html)) return { ...files, [entry]: link(html, false), [STYLE]: css(look.tone, { ...look, colors: true }) + "@layer unbound{body{max-width:none;margin:0;padding:0}}\n" }
  // Another page with a look of its own still gets the colors when it uses them, or everything drawn with them turns black.
  if (look.own) return /var\(--(ink|mut|line|card|band|bg|soft|acc|sky|glow|far|mid|near|sun|snow|soot|stone)\b/.test(html) && !/--ink\s*:/.test(html)
    ? { ...files, [entry]: link(html, false), [STYLE]: css(look.tone, { ...look, colors: true }) } : files
  if (!/<(h1|h2|p|section|main|table|header)\b/i.test(html)) return files
  const painted = /<svg\b[^>]*\bpainting\b/i.test(html)
  return { ...files, [entry]: mark(link(html, painted), look), [STYLE]: css(look.tone, look), ...(painted ? { [BRUSH]: fs.readFileSync(new URL("./unbound.js", import.meta.url), "utf8") } : {}) }
}

// Writes the choice onto the page, so the app's cover shows the same painting and a later title can't change it.
function mark(html, { scene, tone, top, type }) {
  const page = /<html\b/i.test(html) ? html : html.replace(/<head\b/i, `<html lang="en"><head`)
  return page.replace(/<html\b[^>]*>/i, (tag) =>
    `${tag.replace(/\s+data-(scene|tone|top|type)(\s*=\s*("[^"]*"|'[^']*'|[^\s>]+))?/gi, "").slice(0, -1)} data-scene="${scene}" data-tone="${tone}" data-top="${top}" data-type="${type}">`)
}

function link(html, brush = true) {
  let page = html
  const add = []
  if (!/<meta[^>]+name=["']?viewport/i.test(page)) add.push(`<meta name="viewport" content="width=device-width,initial-scale=1">`)
  if (!page.includes(STYLE)) add.push(`<link rel="stylesheet" href="${STYLE}">`)
  if (brush && !page.includes(BRUSH)) add.push(`<script src="${BRUSH}" defer></script>`)
  if (!add.length) return page
  const text = add.join("\n")
  // First in the head, so what a page adds for itself comes after and wins.
  if (/<head\b[^>]*>/i.test(page)) return page.replace(/<head\b[^>]*>/i, (tag) => `${tag}\n${/<meta[^>]+charset/i.test(page) ? "" : `<meta charset="utf-8">\n`}${text}`)
  if (/<html\b[^>]*>/i.test(page)) return page.replace(/<html\b[^>]*>/i, (tag) => `${tag}<head><meta charset="utf-8">${text}</head>`)
  page = page.replace(/^\s*<!doctype[^>]*>/i, "")
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">${text}</head>${page}</html>`
}

const rgb = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16))
const blend = (a, b, part) => "#" + rgb(a).map((v, i) => Math.round(v * part + rgb(b)[i] * (1 - part)).toString(16).padStart(2, "0")).join("")
const light = (hex) => { const [r, g, b] = rgb(hex).map((v) => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * r + 0.7152 * g + 0.0722 * b }
const contrast = (a, b) => { const [x, y] = [light(a), light(b)].sort((p, q) => q - p); return (x + 0.05) / (y + 0.05) }

// A page's own accent, moved toward black or white until text in it reads well everywhere on the page.
export function tint(side, accent, mode) {
  const band = blend(accent, side.bg, mode === "day" ? 0.07 : 0.09)
  for (let part = 1; part > 0; part -= 0.04) {
    const acc = blend(accent, mode === "day" ? "#000000" : "#ffffff", part)
    if ([side.bg, band, blend(acc, side.bg, 0.13)].every((back) => contrast(acc, back) >= 4.6)) return { ...side, acc, band }
  }
  return side
}

// Drawn things need a little more light at night than the land in the landscapes, or they sink into it.
const LIFT = { near: 0.8, mid: 0.86, far: 0.88, water: 0.86 }

export function css(tone = "clay", { accent, type = "paper", colors = false } = {}) {
  let { day, night } = TONES[tone] ?? TONES.clay
  if (accent) [day, night] = [tint(day, accent, "day"), tint(night, accent, "night")]
  const both = (light, dark) => `light-dark(${light},${dark})`
  const root = `:root{color-scheme:light dark;--bg:${both(day.bg, night.bg)};--band:${both(day.band, night.band)};--acc:${both(day.acc, night.acc)};--ink:${both("#1f1e1c", "#f4f3f1")};--mut:${both("#5a5852", "#c0beb9")};--line:${both("#dfddd5", "#3a3936")};--card:${both("#ffffff", `color-mix(in srgb,#fff 5%,${night.band})`)};--soft:color-mix(in srgb,var(--acc) 13%,var(--bg));--r:20px;--gap:clamp(20px,3vw,32px);--side:max(20px,calc((100% - 1040px)/2));--serif:${(TYPES[type] ?? TYPES.paper).font};${["sky", "glow", "far", "mid", "near", "sun", "water"].map((name) => `--${name}:${both(day[name], LIFT[name] ? blend(night[name], "#fff4e4", LIFT[name]) : night[name])}`).join(";")};${Object.entries(PIGMENTS).map(([name, [a, b]]) => `--${name}:${both(a, b)}`).join(";")};--h:clamp(230px,38vw,430px);--paper:linear-gradient(#000,#000);--sans:-apple-system,BlinkMacSystemFont,"Segoe UI",Inter,Roboto,sans-serif}`
  // A deep field of the page's color for the centerpiece. Its scheme is dark by day too, so everything on it turns light by itself.
  const deep = accent ? blend(accent, "#0c0c0c", 0.5) : (TONES[tone] ?? TONES.clay).deep, on = (part) => blend("#ffffff", deep, part)
  const stage = `.stage{color-scheme:dark;--bg:${deep};--band:${on(0.05)};--card:${on(0.09)};--line:${on(0.26)};--mut:${on(0.8)};--acc:${[1, 0.8, 0.6, 0.4, 0.2].map((part) => blend(night.acc, "#ffffff", part)).find((acc) => contrast(acc, on(0.09)) >= 4.6)};--soft:${on(0.14)};background:var(--bg);color:var(--ink)}`
  if (colors) return `/* Unbound's colors, for a page with a look of its own. */\n@layer unbound{\n${root}\n${stage}\n}\n`
  return `/* Unbound's house look. Everything sits in a layer, so a page's own rules win. */
@layer unbound{
${root}
*,*::before,*::after{box-sizing:border-box}
html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
body{margin:0;padding:0;max-width:none;background:var(--bg);color:var(--ink);font:17px/1.6 var(--sans);overflow-wrap:break-word;overflow-x:clip}
h1,h2,h3,h4{font-family:var(--serif);font-weight:650;line-height:1.12;margin:0;text-wrap:balance;letter-spacing:-.005em}
h1{font-size:clamp(34px,6vw,54px)}h2{font-size:clamp(26px,3.6vw,36px)}h3{font-size:21px;line-height:1.25}h3+p{margin-top:.35em}h4{font-size:18px;line-height:1.3}
p,ul,ol,dl,table,figure,pre,blockquote,aside,details{margin:0}*+p,*+ul,*+ol,*+pre,*+blockquote{margin-top:.75em}*+aside{margin-top:22px}:is(h2,h3,h4):has(+:is(div,dl,table,figure,form,label,button)){margin-bottom:14px}*+details{margin-top:clamp(22px,3vw,34px)}
:where(p,ul:not(:has(input)),ol:not(:has(input)),pre,blockquote,figure,details){max-width:66ch}
:where(p,ul,ol,div,table,aside,figure,dl,pre)+:is(h3,h4){margin-top:1.7em}:where(:not(h1,h2,a,button,label,small,span,svg,img)):not(:where(.slide *))+h2{margin-top:1.5em}
li{margin:.4em 0}nav :is(ul,ol){list-style:none;padding:0;margin:0}nav li{margin:0}nav li a{display:inline-flex;align-items:center;min-height:44px}li::marker{color:var(--acc)}ul,ol{padding-left:1.25em}
a{color:var(--acc);text-decoration-thickness:1px;text-underline-offset:3px}:is(p,li,dd):not(nav *)>a:not([class]){display:inline!important;min-height:0!important;padding-block:0!important}strong,b{font-weight:650}
img,svg,video,canvas{max-width:100%;height:auto;display:block}
hr{border:0;border-top:1px solid var(--line);margin:var(--gap) 0}
.mut,small,figcaption,.note{color:var(--mut)}small,figcaption,.note{font-size:15px}figcaption{margin-top:10px}

body>header,body>section,body>footer,body>article,main>header,main>section,main>footer,main>article{padding:clamp(36px,6vw,68px) var(--side)}
body>:not(header,section,footer,article,nav,main,script,style,dialog,template,.slide){margin-inline:var(--side)}
main>:not(header,section,footer,article,script,style,dialog,.slide){margin-inline:var(--side)}
:is(body,main)>table{width:calc(100% - 2*var(--side))}:is(body,main)>table:not(:first-child){margin-top:clamp(22px,3vw,34px)}
:is(body,main)>:is(h1,h2,p,table):first-child{margin-top:clamp(32px,5vw,60px)}:is(body,main)>:is(p,table,ul,ol):last-child{margin-bottom:clamp(32px,5vw,60px)}
body>nav,main>nav{padding:18px 0;margin-inline:var(--side);display:flex;flex-wrap:wrap;gap:8px}body>nav a,main>nav a{display:inline-flex;align-items:center;min-height:44px;padding:8px 16px;border:1px solid var(--line);border-radius:22px;color:var(--ink);text-decoration:none;font-size:15px}
:is(body,main)>section:nth-of-type(even):not(.stage){background:var(--band)}
:is(body,main)>:is(header,section,article)>:is(div,dl,table,aside,.rows,.steps,figure):not(:first-child){margin-top:clamp(22px,3vw,34px)}
body>header+section,main>header+section{padding-top:clamp(20px,3vw,34px)}header>p{font-size:19px}header>p+h1{margin-top:10px}header>h1+p{margin-top:14px}
body>header:first-of-type,main:first-of-type>header:first-of-type{padding-block:clamp(32px,5vw,60px) clamp(18px,2.6vw,28px)}
main:first-of-type>header:first-of-type{margin:0}
[data-top=strip]{--h:clamp(150px,20vw,210px)}
/* A page that paints its own subject: a washed sky, and the drawing in front of it. */
svg.painting{width:100%;-webkit-mask:var(--paper) 0 0/420px;mask:var(--paper) 0 0/420px}
:is(body,main:first-of-type)>header:first-of-type:has(>svg.painting)::before{content:"";position:absolute;inset:0 0 auto;height:var(--h);pointer-events:none;background:radial-gradient(60% 75% at 22% 34%,color-mix(in srgb,var(--glow) 46%,transparent),transparent),radial-gradient(70% 80% at 78% 18%,var(--sky),transparent),linear-gradient(color-mix(in srgb,var(--sky) 65%,transparent),transparent 90%);-webkit-mask:var(--paper) 0 0/420px,linear-gradient(#000 58%,transparent);mask:var(--paper) 0 0/420px,linear-gradient(#000 58%,transparent);-webkit-mask-composite:source-in;mask-composite:intersect}
/* The opening with a painting is Unbound's to place, so a page's own reset can't pull it apart. */
:is(body,main:first-of-type)>header:first-of-type:has(>svg.painting){position:relative!important;display:block!important;max-width:none!important;margin:0!important;padding:calc(var(--h) + 4px) var(--side) clamp(28px,4vw,44px)!important}
header>svg.painting{position:absolute!important;inset:0 0 auto!important;width:100%!important;max-width:none!important;height:var(--h)!important;margin:0!important;-webkit-mask:var(--paper) 0 0/420px,linear-gradient(#000 80%,transparent);mask:var(--paper) 0 0/420px,linear-gradient(#000 80%,transparent);-webkit-mask-composite:source-in;mask-composite:intersect}
header>svg.painting+*{margin-top:0}
@media(max-width:720px){[data-top=beside]{--h:min(78vw,340px)}}
@media(min-width:721px){[data-top=beside]{--h:clamp(360px,44vw,480px)}
[data-top=beside] :is(body,main)>header:first-of-type:has(>svg.painting){padding:36px calc(var(--side) + min(50%,540px)) 36px var(--side)!important;display:grid!important;grid-template-columns:minmax(0,1fr)!important;align-content:center}
[data-top=beside] :is(body,main)>header:first-of-type::before,[data-top=beside] header>svg.painting{inset:36px var(--side) auto auto!important;width:min(46%,500px)!important;height:var(--h)!important;-webkit-mask:var(--paper) 0 0/420px,radial-gradient(closest-side,#000 86%,transparent);mask:var(--paper) 0 0/420px,radial-gradient(closest-side,#000 86%,transparent);-webkit-mask-composite:source-in;mask-composite:intersect;border-radius:46% 54% 42% 58%/52% 44% 56% 48%;overflow:hidden}}
:is(body,main)>section.full{padding-inline:0}
body>footer,main>footer{color:var(--mut);font-size:15px;padding-block:30px 44px}

${stage}
:is(body,main)>.stage{padding-block:clamp(36px,5vw,64px)}body>header.stage+section{padding-top:clamp(32px,4.5vw,56px)}:not(body,main)>.stage{border-radius:var(--r);padding:clamp(20px,3.4vw,40px)}.stage.slide{background:var(--bg)!important}

*+:is(.stats,.bars,.cards,.rows,.steps,.facts,.split){margin-top:22px}
.split{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:clamp(24px,5vw,64px);align-items:start}
.split>*,.cards>*,.stats>*,.split>*>:first-child,.cards>*>:first-child,.steps>li>:first-child{margin-top:0}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,250px),1fr));gap:16px}
.cards:has(>:nth-child(4):last-child){grid-template-columns:repeat(auto-fit,minmax(min(100%,400px),1fr))}
.cards>*{background:var(--card);border:1px solid var(--line);border-radius:var(--r);padding:22px}
:is(.rows,.cards,.stats,.split,.bars,.steps,table,figure,details)+:is(p,blockquote,div,label,form,fieldset,button){margin-top:24px}:is(.rows,.cards,.stats,.split,.bars,.steps,table)+label{display:inline-block}
.cards p{font-size:16px;color:var(--mut)}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,170px),1fr));gap:var(--gap)}
.stats b{display:block;font:650 clamp(30px,3.6vw,42px)/1.08 var(--serif);text-wrap:balance;color:var(--acc)}.stats span{display:block;margin-top:8px;color:var(--mut);font-size:16px;line-height:1.45}
.facts{display:grid;grid-template-columns:minmax(7em,auto) minmax(0,1fr);gap:10px 24px;font-size:16px;max-width:74ch}
.facts dt{font-weight:650}.facts dd{margin:0;color:var(--mut)}
.rows{list-style:none;padding:0;max-width:none;border-top:1px solid var(--line)}
.rows>*{margin:0;padding:20px 0;border-bottom:1px solid var(--line);display:grid;grid-template-columns:minmax(0,15em) minmax(0,1fr) auto;gap:6px 28px}
.rows>*>*,.facts>*{margin:0}.rows p{color:var(--mut);font-size:16px;grid-column:2}.rows span{color:var(--acc);font-weight:600;font-size:15px;grid-column:3;max-width:11em}
.steps{list-style:none;padding:0;counter-reset:s;max-width:none}
.steps>li{counter-increment:s;position:relative;margin:0;padding:0 0 26px 58px;max-width:74ch}
.steps>li::before{content:counter(s);position:absolute;left:0;top:-4px;width:36px;height:36px;border-radius:50%;display:grid;place-items:center;font:650 17px/1 var(--serif);background:var(--soft);color:var(--acc)}
.steps>li:not(:last-child)::after{content:"";position:absolute;left:17.5px;top:38px;bottom:8px;border-left:1px solid var(--line)}
aside{background:var(--soft);border-radius:var(--r);padding:22px 26px;max-width:74ch}aside>:first-child{margin-top:0}
blockquote{font:500 clamp(21px,2.6vw,27px)/1.4 var(--serif);padding-left:0;text-wrap:balance}
details{border-top:1px solid var(--line);max-width:none;padding:0}details:last-of-type{border-bottom:1px solid var(--line)}details+details{margin-top:0}
summary{cursor:pointer;font-weight:600;padding:16px 0;min-height:44px}details[open]{padding-bottom:18px}summary::marker{color:var(--acc)}
table{width:100%;border-collapse:collapse;font-size:16px;font-variant-numeric:tabular-nums}
caption{text-align:left;color:var(--mut);padding-bottom:10px}th,td{text-align:left;padding:13px 16px 13px 0;border-bottom:1px solid var(--line);vertical-align:top}
thead th{color:var(--mut);font-weight:600;font-size:15px}tbody th,tbody td:first-child:not(.num){font-weight:600}.num{text-align:right}
.pick>*{background:var(--soft)}.pick>:first-child{box-shadow:-14px 0 0 var(--soft);border-radius:0}.pick>:last-child{box-shadow:14px 0 0 var(--soft)}
.bars{display:grid;gap:14px;max-width:820px}.bars>div{display:grid;grid-template-columns:minmax(0,1fr) auto;gap:6px 16px;font-size:16px}
.bars>div::after{content:"";grid-column:1/-1;height:12px;border-radius:2px 4px 4px 2px;width:max(3px,calc(var(--v,0)*1%));background:var(--acc)}.bars>.rest::after{background:color-mix(in srgb,var(--mut) 45%,var(--bg))}
.bars b{font-variant-numeric:tabular-nums}
.columns{display:flex;align-items:stretch;gap:clamp(2px,.8vw,10px);height:clamp(220px,32vw,320px);max-width:960px;margin-top:22px;border-bottom:1px solid var(--line);margin-bottom:34px}
.columns>div{flex:1 1 0;min-width:0;position:relative;display:flex;flex-direction:column;justify-content:flex-end;padding-top:28px}
.columns>div::after{content:"";height:calc(var(--v,0)*1%);min-height:2px;border-radius:4px 4px 0 0;background:color-mix(in srgb,var(--acc) 55%,var(--bg))}.columns>div:has(b:not(:empty))::after{background:var(--acc)}
.columns :is(b,span){position:absolute;left:50%;translate:-50% 0;white-space:nowrap;font-size:14px;line-height:20px;font-variant-numeric:tabular-nums}.columns b{top:0}.columns span{top:calc(100% + 8px);color:var(--mut)}
.columns>div:first-child :is(b,span){left:0;translate:none}.columns>div:last-child :is(b,span){left:auto;right:0;translate:none}
.flow{list-style:none;padding:0;margin:22px 0 0;max-width:560px;display:grid;justify-items:stretch;gap:30px}
.flow>li{margin:0;position:relative;background:var(--card);border:1px solid var(--line);border-radius:14px;padding:14px 18px}.flow>li>b{display:block}.flow>li>span{display:block;color:var(--mut);font-size:15px;line-height:1.4;margin-top:2px}
.flow>li+li::before{content:"";position:absolute;left:50%;top:-29px;height:20px;border-left:2px solid var(--acc)}.flow>li+li::after{content:"";position:absolute;left:calc(50% - 4px);top:-10px;border:5px solid transparent;border-top:8px solid var(--acc);border-bottom:0}
.flow>.fork{background:none;border:0;padding:0}.flow>.fork>b{background:var(--soft);border-radius:14px;padding:14px 18px;text-align:center}
.fork>div{display:grid;grid-template-columns:repeat(auto-fit,minmax(0,1fr));gap:clamp(10px,2vw,20px);margin-top:14px}.fork>div>div{min-width:0;border-top:2px solid var(--acc);padding-top:10px}.fork i{display:block;font-style:normal;font-weight:600;font-size:15px;color:var(--acc);text-align:center}.fork .flow{margin-top:10px;max-width:none}.fork .flow>li{padding:12px 14px}
.flow:has(>.fork){max-width:760px}
@media(min-width:760px){.flow:not(:has(>.fork),.fork .flow){grid-auto-flow:column;grid-auto-columns:minmax(0,1fr);max-width:none;gap:34px}.flow:not(:has(>.fork),.fork .flow)>li+li::before{left:-33px;top:50%;height:0;width:24px;border-left:0;border-top:2px solid var(--acc)}.flow:not(:has(>.fork),.fork .flow)>li+li::after{left:-11px;top:calc(50% - 4px);border:5px solid transparent;border-left:8px solid var(--acc);border-right:0}}
.scroll{overflow-x:auto}@media(max-width:820px){div:has(>table){overflow-x:auto}}
@supports(animation-timeline:scroll(self inline)){@keyframes more{0%,92%{-webkit-mask-image:linear-gradient(90deg,#000 calc(100% - 48px),transparent);mask-image:linear-gradient(90deg,#000 calc(100% - 48px),transparent)}100%{-webkit-mask-image:none;mask-image:none}}.scroll,div:has(>table),:is(body,main)>:is(section,article,header)>table{animation:more linear both;animation-timeline:scroll(self inline)}}
code,pre,kbd{font-family:ui-monospace,"SF Mono",Menlo,Consolas,monospace;font-size:.88em}code{background:var(--soft);padding:.12em .36em;border-radius:6px}
pre{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px;overflow:auto;max-width:none;line-height:1.5}pre code{background:none;padding:0}
button,.button{font:600 16px/1.2 var(--sans);min-height:44px;padding:11px 22px;border-radius:22px;border:1px solid var(--line);background:var(--card);color:var(--ink);cursor:pointer}
button.main,button[type=submit],button[aria-pressed=true],button[aria-selected=true]{background:var(--ink);color:var(--bg);border-color:var(--ink)}
input:not([type=checkbox],[type=radio],[type=range],[type=color]),select,textarea{font:inherit;min-height:44px;padding:9px 14px;border:1px solid var(--line);border-radius:12px;background:var(--card);color:var(--ink);max-width:100%}
select{appearance:none;-webkit-appearance:none;padding-right:42px;background:var(--card) url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 12'%3E%3Cpath d='M2.5 4.5 6 8l3.5-3.5' fill='none' stroke='%23888' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'/%3E%3C/svg%3E") right 14px center/14px no-repeat}
input,progress{accent-color:var(--acc)}label{font-weight:600}
:focus-visible{outline:3px solid color-mix(in srgb,var(--acc) 60%,transparent);outline-offset:2px}

section.slide{width:1280px;height:720px;padding:72px 88px!important;position:relative;isolation:isolate;overflow:hidden;background:var(--bg)!important;display:flex;flex-direction:column;justify-content:center;font-size:24px;line-height:1.45}
.slide h1{font-size:68px;max-width:22ch}.slide h2{font-size:46px}.slide h3{font-size:28px}.slide .stats b{font-size:76px}.slide .stats span,.slide p,.slide li,.slide td,.slide .facts{font-size:24px}.slide .split{gap:72px}
.slide.cover h1{font-size:92px;max-width:16ch}.slide.cover>*{position:relative}
/* A cover with a painting has it on the right half. */
.slide.cover:has(>header>svg.painting) h1{font-size:68px}.slide.cover>header:has(>svg.painting){position:static!important;display:block!important;min-height:0!important;padding:0 600px 0 0!important}
.slide.cover>header>svg.painting{display:block!important;grid-area:auto!important;inset:60px 64px auto auto!important;width:560px!important;height:600px!important;-webkit-mask:var(--paper) 0 0/420px,radial-gradient(closest-side,#000 86%,transparent);mask:var(--paper) 0 0/420px,radial-gradient(closest-side,#000 86%,transparent);-webkit-mask-composite:source-in;mask-composite:intersect;border-radius:46% 54% 42% 58%/52% 44% 56% 48%;background:radial-gradient(70% 80% at 60% 20%,var(--sky),transparent),color-mix(in srgb,var(--glow) 40%,var(--bg))}

@media(max-width:720px){.split{grid-template-columns:minmax(0,1fr)}.rows>*{grid-template-columns:minmax(0,1fr)}.rows p,.rows span{grid-column:1;max-width:none}.facts{grid-template-columns:minmax(0,2fr) minmax(0,3fr);gap:10px 16px}.stats{grid-template-columns:repeat(2,minmax(0,1fr));gap:22px 18px}.stats b{font-size:27px}:is(body,main)>:is(section,article,header)>table,.scroll{display:block;overflow-x:auto}td,th{min-width:6.5em}}
@media print{body{background:none}section{break-inside:avoid}}
}
`
}
