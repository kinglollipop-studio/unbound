import { randomUUID } from "node:crypto"
import { createServer } from "node:http"
import { shellPage } from "../public-shell.mjs"
import { namedShell } from "../named/visitor-shell.mjs"
import { injectWorkspace, namedSandbox, packedHead, packedPolicy, workspaceSlot } from "../named/workspace.mjs"
import { guestPlacementHTML } from "../guest-placement.mjs"
import { parseGuestCommentWrite } from "../guest-comment-write.mjs"

// Test-only authority: real browser shells and placement, with disposable comments on loopback.
const head = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
const marker = "Safari guest comment test " + randomUUID().slice(0,8)
const article = `<style>body{margin:0;font:18px system-ui}section{min-height:320px;padding:24px;border-bottom:1px solid #ccc}</style></head>
<body><main><h1>${marker}</h1>${["Harbor steps", "Wind marker", "Tide gauge", "Lighthouse"].map(name =>
  `<section><h2>${name}</h2><p>Test a pin, a deliberate tap, and page scrolling.</p></section>`).join("")}</main></body></html>`
const publicHTML = head + guestPlacementHTML + article
const namedHTML = injectWorkspace(head + packedHead + workspaceSlot + guestPlacementHTML + article)
const sandbox = "allow-scripts allow-forms allow-modals allow-downloads allow-popups"
const shareBase = "/s/" + randomUUID()
const viewer = randomUUID(), scope = randomUUID()
const state = Object.fromEntries(["public","named"].map(surface => [surface, {
  release: randomUUID(), csrf: surface === "named" ? scope : randomUUID(),
  rows: new Map(), writes: [],
}]))
const origin = {}
const response = (res, code, body, headers={}) => {
  res.writeHead(code, { "Cache-Control": "private, no-store", "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff", ...headers })
  res.end(body)
}
const json = (res, code, value) => response(res, code, JSON.stringify(value), { "Content-Type": "application/json" })
const html = (res, body, headers) => response(res, 200, body, { "Content-Type": "text/html; charset=utf-8", ...headers })
const anchorOf = value => value === undefined ? undefined :
  value && [value.x,value.y,value.width,value.height].every(Number.isFinite)
    && value.x >= 0 && value.x <= 1 && value.y >= 0 && value.y <= 1
    && value.width > 0 && value.height > 0 ? value : null

async function write(req, res, surface) {
  const service = state[surface]
  const named = surface === "named"
  const reject = (status) => {
    service.writes.push({status})
    return json(res,status,{})
  }
  if (req.headers.origin !== origin[surface] || req.headers["x-unbound-csrf"] !== service.csrf) return reject(403)
  try {
    let body = ""
    for await (const part of req) {
      body += part
      if (body.length > 16_384) return reject(400)
    }
    const op = parseGuestCommentWrite(JSON.parse(body), {anchorOf,named})
    if (!op || op.release !== service.release || named && op.scope !== scope) return reject(400)
    let id = op.commentID
    if (op.operation === "create") {
      id = String(service.rows.size+1)
      service.rows.set(id, {receipt:op.receipt,revision:0,anchor:op.anchor,createdAt:new Date().toISOString()})
    }
    const row = service.rows.get(id)
    if (!row || row.deleted || row.receipt !== op.receipt || op.operation !== "create" && op.expectedRevision !== row.revision) return reject(409)
    row.revision += 1
    if (op.operation === "delete") {
      row.deleted = true
      row.text = ""
      delete row.anchor
    } else {
      row.text = op.text
    }
    // Deliberately count every request, including unexpected duplicate creates.
    service.writes.push({status:200,operation:op.operation,id,revision:row.revision,...(op.anchor && {anchor:op.anchor}),...(!row.deleted && {text:row.text})})
    return json(res,200,{status:row.deleted?"deleted":"current",commentID:id,revision:row.revision,
      ...(!row.deleted && {createdAt:row.createdAt})})
  } catch {
    return reject(400)
  }
}

async function handle(req,res,surface) {
  const url = new URL(req.url,"http://127.0.0.1")
  const requestPath = url.pathname
  if (surface === "content" && requestPath === "/index.html" && req.method === "GET") {
    return html(res, req.headers["sec-fetch-dest"] === "iframe" ? publicHTML : head + article,
      { "Content-Security-Policy": `sandbox ${sandbox}`, "Permissions-Policy":"microphone=()" })
  }
  if (surface === "content") return response(res,404)
  const named = surface === "named", service=state[surface], base=named?shareBase:""
  if (requestPath === "/__fixture/ledger" && req.method === "GET") return json(res,200,service.writes)
  if (requestPath === base + "/__unbound/status" && req.method === "GET") {
    return json(res,200,{allowComments:true,release:service.release,csrf:service.csrf,commentWrites:2,
      ...(named && {viewer,scope})})
  }
  if (requestPath === base + "/__unbound/comment-write" && req.method === "POST") return write(req,res,surface)
  const documentPath = shareBase + "/document/" + service.release
  if (named && requestPath === documentPath && req.method === "GET") return html(res,namedHTML,
    {"Content-Security-Policy":`sandbox ${namedSandbox}; ${packedPolicy}; frame-ancestors 'self'`,
      "X-Frame-Options":"SAMEORIGIN","Permissions-Policy":"microphone=()"})
  if (requestPath !== base + "/" || req.method !== "GET") return response(res,404)
  const nonce = randomUUID(), src = named ? origin.named + documentPath : origin.content + "/index.html"
  const page = named
    ? namedShell(nonce,src,service.release,{person:viewer,scope,share:"a".repeat(64),shareBase})
    : shellPage(nonce,src,service.release)
  const csp = `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; frame-src ${src}; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`
  return html(res,page,{"Content-Security-Policy":csp,"X-Frame-Options":"DENY",
    "Cross-Origin-Opener-Policy":"same-origin","Permissions-Policy":"fullscreen=(),camera=(),microphone=(self),geolocation=()"})
}

for (const surface of ["content","public","named"]) {
  const server=createServer((req,res) => { void handle(req,res,surface).catch(()=>response(res,500)) })
  await new Promise((resolve,reject) => server.once("error",reject).listen(0,"127.0.0.1",resolve))
  origin[surface]="http://127.0.0.1:"+server.address().port
}
console.log(JSON.stringify({marker,public:origin.public+"/",named:origin.named+shareBase+"/"}))
