import { createHash } from "node:crypto"
import { posix as path } from "node:path"
import { parse as parseJS } from "acorn"
import { parse as parseCSS, walk as walkCSS } from "css-tree"
import { build } from "esbuild"
import { Parser as HTMLParser } from "parse5"
import { injectWorkspace, namedDocumentLimit, packedHead, workspaceSlot } from "./workspace.mjs"
import { runtimeDOMScript } from "./runtime-dom.mjs"

export const MAX_DOCUMENT_BYTES = namedDocumentLimit
const MAX_INPUT_BYTES = 100 * 1024 * 1024
const MAX_TEXT_BYTES = 8 * 1024 * 1024
const HTML = 'http://www.w3.org/1999/xhtml'
const TYPES = {
  '.png':'image/png', '.jpg':'image/jpeg', '.jpeg':'image/jpeg', '.gif':'image/gif',
  '.webp':'image/webp', '.avif':'image/avif', '.svg':'image/svg+xml', '.ico':'image/x-icon',
  '.woff':'font/woff', '.woff2':'font/woff2', '.ttf':'font/ttf', '.otf':'font/otf',
  '.mp3':'audio/mpeg', '.ogg':'audio/ogg', '.wav':'audio/wav', '.mp4':'video/mp4', '.webm':'video/webm',
  '.json':'application/json',
}
const MEDIA_DATA = /^data:(?:(?:image|font|audio|video)\/[a-z0-9.+-]+[;,]|,)/i
const reservedName = /^(?:__unbound|0-unbound-copy\.json$|cdn-cgi$|unbound-pack[:_-]|artifact\.json$|_headers$|_redirects$)/i
const reservedText = /<!--unbound:named-workspace-->|\bunbound-pack:|\b__unbound/i
const activeElements = new Set(['script', 'iframe', 'frame', 'frameset', 'embed', 'object', 'portal', 'fencedframe',
  'base', 'meta', 'link', 'style', 'img', 'image', 'use', 'audio', 'video', 'source', 'track', 'form', 'a', 'area'])
// The built-in brush from packages/opencode-artifacts-plugin/unbound.js. A named share cannot run it,
// so a byte-verified copy is dropped and the painting keeps its plain shapes.
const BRUSH_FILE = 'unbound.js'
const BUILTIN_BRUSH_SHA256 = '92e4c7ba4a44dcf67ffb146a34314c4a7d0ce15ecfe14209024ca2dd7ae1817d'
const PROHIBITED = new Set([
  'serviceWorker', 'ServiceWorker', 'ServiceWorkerContainer', 'ServiceWorkerRegistration',
  'Worker', 'SharedWorker', 'XMLHttpRequest', 'WebSocket', 'EventSource', 'WebTransport',
  'sendBeacon', 'importScripts', 'eval', 'Function', 'currentScript', 'Audio', 'Image', 'Request',
  'DOMParser', 'createElementNS', 'importNode', 'setHTMLUnsafe', 'adoptedStyleSheets',
])
const WEBRTC_NAMES = new Set([
  'RTCPeerConnection', 'RTCSessionDescription', 'RTCIceCandidate', 'RTCCertificate',
  'RTCDataChannel', 'RTCRtpSender', 'RTCRtpReceiver', 'RTCRtpTransceiver', 'RTCDTMFSender',
  'RTCDtlsTransport', 'RTCIceTransport', 'RTCSctpTransport', 'RTCStatsReport',
  'RTCEncodedAudioFrame', 'RTCEncodedVideoFrame', 'RTCRtpScriptTransform', 'RTCRtpScriptTransformer',
  'RTCPeerConnectionIceEvent', 'RTCPeerConnectionIceErrorEvent', 'RTCDataChannelEvent',
  'RTCTrackEvent', 'RTCDTMFToneChangeEvent', 'RTCTransformEvent', 'RTCError', 'RTCErrorEvent',
])
const isWebRTCName = name => name !== null && WEBRTC_NAMES.has(name.replace(/^(?:webkit|moz|ms)(?=RTC)/, ''))
const LOADING_ATTR = new Set(['src', 'srcset', 'imagesrcset', 'imagesizes', 'poster', 'href', 'action',
  'formaction', 'srcdoc', 'data', 'background', 'ping', 'manifest', 'archive', 'codebase', 'longdesc', 'attributionsrc'])
const JS_URL_ATTR = new Set([...LOADING_ATTR, 'location', 'cssText'])
const MARKUP_PROP = new Set(['innerHTML', 'outerHTML', 'insertAdjacentHTML', 'createContextualFragment', 'parseFromString', 'setHTML', 'setHTMLUnsafe'])
const SVG_PAINT = new Set(['fill', 'stroke', 'filter', 'clip-path', 'mask', 'cursor', 'marker', 'marker-start', 'marker-mid', 'marker-end'])
const CSS_AT_RULES = new Set(['media','supports','layer','container','scope','keyframes','-webkit-keyframes','font-face','starting-style'])
const CSS_STRING_LOADERS = new Set(['image', 'image-set', '-webkit-image-set', 'src', 'attr'])
class PackError extends Error {}
const fail = (why) => { throw new PackError(why) }
const attr = s => String(s).replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;')
const jsJSON = value => JSON.stringify(value).replaceAll('<', '\\u003c')
const text = new TextDecoder('utf-8', { fatal: true })
const own = (object, key) => Object.hasOwn(object, key)
const safePath = name => typeof name === 'string' && name.length > 0 && name.length <= 1024 && name.isWellFormed() &&
  !/[\x00-\x1f\x7f\\:#?%]/.test(name) &&
  !name.split('/').some(p => !p || p === '.' || p === '..')
// parse5 8.1.1's internal parser hook observes start tags in the correct tokenizer
// mode, including those that HTML tree construction silently ignores.
class StrictHTMLParser extends HTMLParser {
  startTags = new Map()

  onStartTag(token) {
    this.startTags.set(token.location.startOffset,token.tagName)
    super.onStartTag(token)
  }
}
const rawSafe = (value, tag) => {
  if (new RegExp(`</${tag}|<!--`, 'i').test(value)) fail(`cannot embed raw ${tag} markup safely`)
  return value
}

function splice(source, changes) {
  let cutoff = source.length
  let suffix = ''
  for (const [start, end, replacement] of changes.sort((a,b) => b[0] - a[0] || b[1] - a[1])) {
    if (end > cutoff) throw new Error('Overlapping transformations')
    suffix = replacement + source.slice(end, cutoff) + suffix
    cutoff = start
  }
  return source.slice(0, cutoff) + suffix
}

function visit(node, callback, parent) {
  if (!node || typeof node.type !== 'string') return
  if (callback(node, parent) === false) return
  for (const value of Object.values(node)) {
    if (Array.isArray(value)) for (const item of value) visit(item, callback, node)
    else if (value && typeof value === 'object') visit(value, callback, node)
  }
}

/**
 * The producer verifies the review digest and passes exactly that snapshot.
 * This function never opens source paths or contacts an external service.
 * Only referenced bytes can be included. Ordinary generated markup is limited to inert, offline DOM.
 */
export async function packNamed(entry, files, options) {
  try {
    return await pack(entry, files, options)
  } catch (error) {
    // Parser/build errors may quote authored content, paths, or host details.
    // Return only code-authored messages, never the original exception or cause.
    if (error instanceof PackError) throw error
    throw new PackError("Could not pack this document. Check the named sharing requirements.")
  }
}

async function pack(entry, input, { allowReviewedRuntimeMarkup = false } = {}) {
  if (typeof allowReviewedRuntimeMarkup !== "boolean") fail("Invalid runtime-markup option")
  if (!input || typeof input !== "object" || Array.isArray(input)) fail("Expected a map of approved files")
  const entries = Object.entries(input)
  if (!safePath(entry) || !/\.html?$/i.test(entry) || !own(input, entry)) fail("Expected an approved HTML entry file")
  if (entries.length > 1000) fail("Source exceeds the file-count limit")
  let total = 0
  for (const [name, value] of entries) {
    if (!safePath(name)) fail("Invalid virtual path")
    if (name.split("/").some(part => reservedName.test(part))) fail("Source uses a reserved file name")
    if (!(value instanceof Uint8Array)) fail("Expected an exact byte array for each file")
    total += value.byteLength
    if (value.byteLength > MAX_DOCUMENT_BYTES || total > MAX_INPUT_BYTES) fail("Source exceeds the size limit")
  }
  // CSS building is asynchronous. Copy bytes up front so a caller cannot
  // replace a validated dependency while the pack is being built.
  const files = Object.fromEntries(entries.map(([name, value]) => [name, Buffer.from(value)]))
  const builtinBrush = own(files, BRUSH_FILE) &&
    createHash('sha256').update(files[BRUSH_FILE]).digest('hex') === BUILTIN_BRUSH_SHA256
  let embeddedBytes = 0
  let parsedBytes = 0
  const countedText = new Set()
  function bytes(name) {
    if (!own(files, name)) fail("missing local dependency in the approved snapshot")
    return files[name]
  }
  function string(name) {
    const value = bytes(name)
    if (!countedText.has(name)) {
      countedText.add(name)
      parsedBytes += value.byteLength
      if (parsedBytes > MAX_TEXT_BYTES) fail('text exceeds 8 MiB total parse cap')
    }
    let decoded
    try { decoded = text.decode(value) } catch { fail('expected UTF-8 text') }
    if (reservedText.test(decoded)) fail("Source uses a reserved name or tag")
    return decoded
  }
  function resolve(from, ref, module = false) {
    if (typeof ref !== 'string' || !ref || ref !== ref.trim() || /[\x00-\x1f\x7f\\:#?]/.test(ref) || ref.startsWith('//'))
      fail('unsupported URL')
    if (module && !/^(?:\.\.?\/|\/)/.test(ref)) fail('unsupported bare external module')
    const parts = ref.startsWith('/') ? [] : path.dirname(from).split('/').filter(p => p !== '.')
    for (const raw of (ref.startsWith('/') ? ref.slice(1) : ref).split('/')) {
      let part
      try { part = decodeURIComponent(raw) } catch { fail('invalid URL escape') }
      if (part === '.') continue
      if (part === '..') {
        if (!parts.length) fail('reference leaves the approved snapshot')
        parts.pop()
      } else {
        if (!safePath(part) || part.includes('/')) fail('invalid URL path segment')
        if (reservedName.test(part)) fail("Source references a reserved file name")
        parts.push(part)
      }
    }
    const name = parts.join('/')
    bytes(name)
    return name
  }
  function data(name, kind) {
    const type = TYPES[path.extname(name).toLowerCase()]
    if (!type || (kind === 'json' ? type !== 'application/json' : !/^(image|font|audio|video)\//.test(type)))
      fail(`unsupported ${kind} resource type`)
    const value = bytes(name)
    if (kind === 'json') {
      const value = string(name)
      try { JSON.parse(value) } catch { fail('invalid or unsupported JSON asset') }
    }
    const prefix = `data:${type};base64,`
    embeddedBytes += prefix.length + 4 * Math.ceil(value.byteLength / 3)
    if (embeddedBytes > MAX_DOCUMENT_BYTES) fail('embedded assets exceed the size limit')
    return prefix + Buffer.from(value.buffer, value.byteOffset, value.byteLength).toString('base64')
  }
  function media(from, ref) {
    return MEDIA_DATA.test(ref) || /^#[\w-]+$/.test(ref) ? ref : data(resolve(from, ref), 'embedded')
  }

  // Native ESM linker owns identity, cycles, live bindings, TLA, and lazy execution.
  // Replace only parser-identified source specifiers; blobs hold the text, not HTML.
  const modules = new Map()
  function addModule(key, name, source) {
    if (!modules.has(key)) modules.set(key,{id:`unbound-pack:${modules.size}`,name,source,code:''})
    return modules.get(key).id
  }
  const isMetaURL = node => node?.type === 'MemberExpression' && !node.computed &&
    node.property.name === 'url' && node.object.type === 'MetaProperty' && node.object.meta.name === 'import'
  const literal = node => node?.type === 'Literal' && typeof node.value === 'string' ? node.value : null
  const memberName = node => node?.type === 'MemberExpression' ?
    (node.computed ? staticString(node.property) : node.property.name) : null
  // Resolve small, statically known names without evaluating any script.
  function staticString(node, depth = 0) {
    const maxLength = 64
    if (depth > 32) return null
    if (!node) return null
    const value = literal(node)
    if (value !== null) return value.length <= maxLength ? value : null
    if (node.type === 'BinaryExpression' && node.operator === '+') {
      const left = staticString(node.left,depth+1)
      if (left === null) return null
      const right = staticString(node.right,depth+1)
      if (right === null || left.length + right.length > maxLength) return null
      return left + right
    }
    if (node.type !== 'TemplateLiteral') return null
    let result = ''
    for (const [index, quasi] of node.quasis.entries()) {
      const chunk = quasi.value.cooked
      if (chunk === null || result.length + chunk.length > maxLength) return null
      result += chunk
      if (index === node.expressions.length) break
      const segment = staticString(node.expressions[index],depth+1)
      if (segment === null || result.length + segment.length > maxLength) return null
      result += segment
    }
    return result
  }
  let needsRuntimeDOM = false
  function rewriteJS(source, from, module) {
    let ast
    try { ast = parseJS(source, {sourceType: module ? 'module' : 'script', ecmaVersion:'latest'}) }
    catch { fail(`cannot parse ${module ? 'module' : 'classic script'}`) }
    const changes = []
    const replace = (node, value) => changes.push([node.start,node.end,value])
    function dep(node) {
      const ref = literal(node)
      if (ref === null) fail('unsupported non-literal dynamic import()')
      const name = resolve(from,ref,true)
      if (!/\.m?js$/i.test(name)) fail('unsupported module file type')
      return name
    }
    // Inline classic scripts can be embedded directly and modules load from blobs.
    // Keep the original receiver and value evaluation (including nested assignments) in both.
    function replaceDOMAssignment(node, method) {
      const receiver = node.left.object, value = node.right
      if (receiver.type === "Super") fail("unsupported runtime-generated markup receiver")
      needsRuntimeDOM = true
      changes.push(
        [node.start, receiver.start, `__unboundNamedDOM.${method}((`],
        [receiver.end, value.start, "), ("],
        [value.end, node.end, "))"],
      )
      visit(receiver, inspect, node.left)
      visit(value, inspect, node)
      return false
    }
    function inspect(node, parent) {
      if (node.type === 'ImportExpression') {
        const name = dep(node.source)
        if (node.options) fail('unsupported dynamic import options')
        replace(node, `import(${JSON.stringify(addModule('file:' + name,name))})`)
        return false
      }
      if (node.source && /^(ImportDeclaration|ExportNamedDeclaration|ExportAllDeclaration)$/.test(node.type)) {
        const name = dep(node.source)
        if (node.attributes?.length) fail('unsupported import attributes')
        replace(node.source, JSON.stringify(addModule('file:' + name,name)))
        return false
      }
      if (node.type === 'CallExpression' && node.callee.type === 'Identifier' && node.callee.name === 'fetch') {
        const ref = literal(node.arguments[0])
        if (ref === null || node.arguments.length !== 1 || node.optional) fail('only direct fetch("literal.json") with default options is supported')
        // Relative fetch resolves against the HTML document, even from an imported script.
        replace(node.arguments[0], JSON.stringify(data(resolve(entry, ref), 'json')))
        return false
      }
      if (node.type === 'NewExpression' && node.callee.name === 'URL' && isMetaURL(node.arguments[1])) {
        const ref = literal(node.arguments[0])
        if (ref === null || node.arguments.length !== 2) fail('unsupported dynamic new URL(..., import.meta.url)')
        replace(node, `new URL(${JSON.stringify(media(from, ref))})`)
        return false
      }
      if (node.type === 'MetaProperty' && node.meta.name === 'import') fail('unsupported import.meta usage')
      if (node.type === 'CallExpression' && node.callee.type === 'MemberExpression' &&
          /^(?:write|writeln|open)$/.test(node.callee.property.name ?? node.callee.property.value) &&
          /^(?:document|window|self|globalThis)$/.test(node.callee.object.name)) fail('unsupported document rewrite or popup')
      if (node.type === 'AssignmentExpression' && node.left.type === 'Identifier' && node.left.name === 'location')
        fail('unsupported script navigation')
      if (node.type === 'AssignmentExpression' && node.left.type === 'MemberExpression') {
        const prop = memberName(node.left)
        if (prop === "innerHTML" && !allowReviewedRuntimeMarkup && node.operator === "=")
          return replaceDOMAssignment(node, "markup")
        if (prop === "cssText" && memberName(node.left.object) === "style" && node.operator === "=") {
          const fixed = literal(node.right)
          if (fixed !== null) checkCSS(fixed, "declarationList")
          return replaceDOMAssignment(node, "style")
        }
        if (JS_URL_ATTR.has(prop) || prop === 'srcSet' ||
            prop === 'image' || prop === 'backgroundImage' ||
            (memberName(node.left.object) === 'style' &&
              !['transform','backgroundPosition','left','top','width','height','display','opacity'].includes(prop)))
          fail('unsupported script-assigned resource URL or CSS')
      }
      if (node.type === 'CallExpression') {
        const method = memberName(node.callee)
        if (['assign','replace'].includes(method) &&
            (node.callee.object.name === 'location' || memberName(node.callee.object) === 'location'))
          fail('unsupported script navigation')
        if (method === 'createElement') {
          const tag = staticString(node.arguments[0])?.toLowerCase()
          if (!tag || activeElements.has(tag) || node.arguments.length !== 1)
            fail('unsupported runtime-generated loading element')
        }
        if (method === 'setAttribute') {
          const key = literal(node.arguments[0])?.toLowerCase()
          if (!key || LOADING_ATTR.has(key) || key === 'style' || key.startsWith('on') || key.includes(':'))
            fail('unsupported computed or resource-bearing DOM attribute')
        }
        if (['setAttributeNS','setProperty','insertRule','replaceSync'].includes(method))
          fail('unsupported script-generated resource-bearing DOM or CSS')
      }
      // Match known names without assuming a receiver or lexical scope.
      // This is a conservative compatibility check, not runtime security analysis.
      const key = node.computed && (node.type === 'MemberExpression' ? node.property :
        node.type === 'Property' && parent?.type === 'ObjectPattern' ? node.key : null)
      const symbol = node.type === 'Identifier' ? node.name : literal(node)
      const capability = key ? staticString(key) : symbol
      if (capability && reservedText.test(capability)) fail('source uses a reserved name or tag')
      if (MARKUP_PROP.has(capability) &&
          !(allowReviewedRuntimeMarkup && capability === 'innerHTML'))
        fail('unsupported runtime-generated markup assignment')
      if (PROHIBITED.has(capability) || capability === 'fetch' || isWebRTCName(capability))
        fail('unsupported script capability')
    }
    visit(ast, inspect)
    return splice(source,changes)
  }
  function checkCSS(source, context = 'stylesheet') {
    // esbuild resolves url() and @import, but does not resolve string operands
    // to image() or image-set(). Check the actual emitted CSS, not source substrings.
    let tree
    try { tree = parseCSS(source,{context,parseCustomProperty:true}) }
    catch { fail('invalid CSS syntax') }
    walkCSS(tree,node => {
      if (node.type === 'Raw') fail('unparsed CSS syntax')
      if (node.type === 'Atrule' && !CSS_AT_RULES.has(node.name.toLowerCase()))
        fail('unsupported CSS at-rule')
      if (node.type === 'Function' && (node.name.includes('\\') || CSS_STRING_LOADERS.has(node.name.toLowerCase())))
        fail('unsupported CSS function')
      if (node.type === 'Url' && !/^#[\w-]+$/.test(node.value) &&
          (context !== 'stylesheet' || !MEDIA_DATA.test(node.value)))
        fail('unsupported unresolved CSS URL')
    })
  }

  async function css(source, from) {
    const {outputFiles, warnings} = await build({
      absWorkingDir: '/',
      stdin:{ contents:source, sourcefile:from, loader:'css' },
      platform:'browser', bundle:true, write:false, logLevel:'silent', legalComments:'none',
      plugins:[{name:'virtual-only', setup(plugin) {
        plugin.onResolve({filter:/.*/}, args => {
          const importer = args.namespace === 'named-css' ? args.importer : from
          if (args.kind === 'url-token') return {path:media(importer,args.path), external:true}
          if (args.kind !== 'import-rule') fail('unsupported CSS dependency')
          const name = resolve(importer,args.path)
          if (!/\.css$/i.test(name)) fail('unsupported stylesheet file type')
          return {path:name, namespace:'named-css'}
        })
        plugin.onLoad({filter:/.*/,namespace:'named-css'}, args => ({contents:string(args.path),loader:'css'}))
      }}],
    })
    if (warnings.length) fail('unsupported stylesheet syntax or dependency')
    if (outputFiles[0].contents.byteLength > MAX_DOCUMENT_BYTES) fail('compiled stylesheet exceeds the size limit')
    const value = rawSafe(outputFiles[0].text, 'style')
    checkCSS(value)
    return value
  }

  const html = string(entry)
  const parser = new StrictHTMLParser({sourceCodeLocationInfo:true,onParseError: () =>
    fail('unsupported HTML parse error')})
  parser.tokenizer.write(html,true)
  const doc = parser.document

  const changes = []
  const rewrite = (loc, replacement) => changes.push([loc.startOffset,loc.endOffset,replacement])
  const htmlNode = doc.childNodes.find(node => node.tagName === 'html')
  const head = htmlNode.childNodes.find(node => node.tagName === 'head')
  const documentType = doc.childNodes.find(node => node.nodeName === '#documentType')
  const insert = head.sourceCodeLocation?.startTag?.endOffset ??
    htmlNode.sourceCodeLocation?.startTag?.endOffset ?? documentType?.sourceCodeLocation.endOffset ?? 0
  async function htmlVisit(node, inTemplate = false) {
    const loc = node.sourceCodeLocation
    const attrs = Object.fromEntries(node.attrs?.map(a => [a.name,a.value]) ?? [])
    const tag = node.tagName
    if (loc && tag) {
      parser.startTags.delete(loc.startTag?.startOffset ?? loc.startOffset)
      if (reservedName.test(tag) || node.attrs.some(({ name, value }) =>
        reservedText.test(name) || reservedText.test(value))) fail('source uses a reserved name or tag')
      const htmlTag = node.namespaceURI === HTML
      if (['base','iframe','frame','frameset','object','embed','portal','fencedframe','noscript','form'].includes(tag))
        fail('unsupported HTML element')
      if (tag === 'meta' && own(attrs,'http-equiv')) fail('unsupported source meta http-equiv')
      if (tag === 'meta' && own(attrs,'charset') && !/^utf-8$/i.test(attrs.charset.trim())) fail('only UTF-8 HTML is supported')
      if (tag === 'script' || tag === 'style' || tag === 'link' && /^stylesheet$/i.test(attrs.rel ?? '')) {
        if (inTemplate || !htmlTag) fail('unsupported loading element outside the HTML document')
        const type = attrs.type?.toLowerCase().trim() ?? ''
        const src = attrs.src
        if (builtinBrush && tag === 'script' && src !== undefined) {
          let from = null
          try { from = resolve(entry, src) } catch {}
          if (from === BRUSH_FILE) {
            rewrite(loc, '')
            return
          }
        }
        if (tag === 'script' && /^(application\/json|application\/ld\+json)$/.test(type) && src === undefined) {
          if (Object.keys(attrs).some(key => !['type','id'].includes(key))) fail('unsupported JSON script attributes')
          if (!loc.endTag) fail('unclosed JSON <script>')
          const value = html.slice(loc.startTag.endOffset,loc.endTag.startOffset)
          try { JSON.parse(value) } catch { fail('invalid inline JSON script') }
          return
        }
        if (Object.keys(attrs).some(key => !(tag === 'script' ? ['src','type','id'] :
          tag === 'style' ? ['media','type','id'] : ['rel','href','media','type','id']).includes(key)))
          fail(`unsupported ${tag} attributes (including async/defer, integrity and load handlers)`)
        const extra = `${attrs.id === undefined ? '' : ` id="${attr(attrs.id)}"`}${attrs.media === undefined ? '' : ` media="${attr(attrs.media)}"`}`
        if (tag === 'script') {
          if (!loc.endTag) fail('unclosed <script>')
          const from = src === undefined ? entry : resolve(entry,src)
          if (src !== undefined && !/\.m?js$/i.test(from)) fail('unsupported script type')
          const source = src === undefined ? html.slice(loc.startTag.endOffset,loc.endTag.startOffset) : string(from)
          if (type === 'module') {
            const id = addModule(src === undefined ? `inline:${loc.startOffset}` : 'file:' + from, from, source)
            rewrite(loc,`<script type="module"${extra}>import ${jsJSON(id)};</script>`)
          } else if (/^(?:|application\/javascript|text\/javascript)$/.test(type)) {
            const code = rewriteJS(source,from,false)
            rewrite(loc,`<script${extra}>${rawSafe(code,'script')}</script>`)
          } else fail('unsupported script type (including import maps)')
          return
        }
        if (type && type !== 'text/css') fail('unsupported stylesheet type')
        if (tag === 'style' && !loc.endTag) fail('unclosed <style>')
        const from = tag === 'link' ? resolve(entry,attrs.href) : entry
        const source = tag === 'link' ? string(from) : html.slice(loc.startTag.endOffset,loc.endTag.startOffset)
        rewrite(loc,`<style${extra}>${await css(source,from)}</style>`)
        return
      }
      for (const {name,value,prefix} of node.attrs) {
        if (/^on/i.test(name)) fail('unsupported inline event handler')
        if (name === 'target' && !/^_self$/i.test(value)) fail('unsupported navigation target')
        if (name === 'style') {
          checkCSS(value,'declarationList')
        } else if (!htmlTag && SVG_PAINT.has(name)) {
          checkCSS(value,'value')
        } else if (LOADING_ATTR.has(name)) {
          if (name === 'href' && (tag === 'a' || !htmlTag && tag === 'use') && /^#[\w-]*$/.test(value)) continue
          const icon = tag === 'link' && name === 'href' && /^(?:shortcut )?icon$/i.test(attrs.rel)
          const loadMedia = ['img','audio','video','source','track','input'].includes(tag) && /^(src|poster)$/.test(name) ||
            !htmlTag && tag === 'image' && name === 'href'
          if (!icon && !loadMedia) fail('unsupported URL attribute')
          rewrite(loc.attrs[prefix ? `${prefix}:${name}` : name],`${prefix ? `${prefix}:` : ''}${name}="${attr(media(entry,value))}"`)
        }
      }
    }
    for (const child of node.childNodes ?? []) await htmlVisit(child,inTemplate)
    if (node.content) await htmlVisit(node.content,true)
  }
  await htmlVisit(doc)
  if (parser.startTags.size) {
    fail('unsupported HTML start tag outside the parsed document')
  }
  // Iterating a Map also visits dependencies discovered during iteration;
  // this keeps independent module ASTs off the same call stack.
  for (const item of modules.values()) item.code = rewriteJS(item.source ?? string(item.name),item.name,true)
  let startup = packedHead + workspaceSlot + '<script>delete globalThis.RTCPeerConnection;delete globalThis.webkitRTCPeerConnection</script>' + (needsRuntimeDOM ? runtimeDOMScript : '')
  if (modules.size) {
    // No source strings in a script raw-text context. Inline import maps map only generated IDs to generated blobs.
    const rows = [...modules.values()].map(({id,code}) => [id,Buffer.from(code).toString('base64')])
    startup += `<script>(()=>{const imports=Object.create(null);for(const [id,code] of ${jsJSON(rows)}){const bytes=Uint8Array.from(atob(code),c=>c.charCodeAt(0));imports[id]=URL.createObjectURL(new Blob([bytes],{type:'text/javascript'}));}const map=document.createElement('script');map.type='importmap';map.textContent=JSON.stringify({imports});document.head.append(map);})();</script>`
  }
  changes.push([insert,insert,startup])
  const result = splice(html,changes)
  if (Buffer.byteLength(result) > MAX_DOCUMENT_BYTES) fail('packed document exceeds the size limit')
  // Enforce the same cap on the served document, including the bridge script.
  try { injectWorkspace(result) } catch { fail('packed document exceeds the size limit or has a reserved slot') }
  return result
}
