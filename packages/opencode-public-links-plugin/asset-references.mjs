const decoder = new TextDecoder()
const stem = (name) => name.replace(/\.[^.]*$/, "")
const directory = (path) => path.split("/").slice(0, -1)
const scheme = /^(?:[a-z][a-z\d+.-]*:|\/\/)/i
const word = /[^\s"'`<>()\[\]{}]+/g
const quoted = /"([^"\r\n]*)"|'([^'\r\n]*)'|`([^`\r\n]*)`/
const style = /style\s*=\s*(?:"([^"]*)"|'([^']*)')/
const tokens = new RegExp(`${style.source}|${quoted.source}|${word.source}`, "gi")
const openingTag = /<!--[\s\S]*?(?:-->|$)|<([a-z][a-z0-9:_-]*)(?=[\t\n\f\r />])(?:[^"'<>]|"[^"]*"|'[^']*')*>/gi
const attribute = /([\t\n\f\r ]+)([^\t\n\f\r "'<>/=]+)(?:[\t\n\f\r ]*=[\t\n\f\r ]*(?:"[^"]*"|'[^']*'|[^\t\n\f\r >]+))?/g
const rawText = new Set(["script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes", "noscript"])
// In an inline style, read only literal url() arguments, not strings or comments.
const cssURLs = /\/\*[\s\S]*?(?:\*\/|$)|(?<![-\w])url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s"'()]+))\s*\)|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/gi

function inlineStyleOffsets(words, path) {
  const offsets = new Set()
  if (!/\.(?:html?|xhtml?|svg)$/i.test(path)) return offsets
  const tags = new RegExp(openingTag)
  for (let match; (match = tags.exec(words));) {
    if (!match[1]) continue // A comment, not a tag.
    const start = match[1].length + 1
    for (const field of match[0].slice(start, -1).matchAll(attribute)) {
      if (field[2].toLowerCase() !== "style") continue
      offsets.add(match.index + start + field.index + field[1].length)
      break // HTML uses the first attribute with a name.
    }
    const tag = match[1].toLowerCase()
    if (tag === "plaintext") break
    if (rawText.has(tag) && !(/\.(?:xhtml?|svg)$/i.test(path) && match[0].endsWith("/>"))) {
      const close = new RegExp(`</${tag}(?=[\\t\\n\\f\\r />])[^>]*>`, "gi")
      close.lastIndex = tags.lastIndex
      if (!close.exec(words)) break
      tags.lastIndex = close.lastIndex
    }
  }
  return offsets
}

function index(paths, nameOf) {
  const byName = new Map()
  for (const path of paths) {
    const name = nameOf(path.split("/").at(-1))
    if (!byName.has(name)) byName.set(name, [])
    byName.get(name).push(path)
  }
  return byName
}

function resolve(parts, base) {
  const path = [...base]
  for (const part of parts) {
    if (part === "..") {
      if (!path.length) return
      path.pop()
    } else if (part !== ".") path.push(part)
  }
  return path.join("/")
}

function selectReference(token, quoted, from, entry, filenames, stems, used, unresolved) {
  const raw = (quoted ? token : token.replace(/^[\w:-]+=|[,;]+$/g, "")).split(/[?#]/, 1)[0]
  if (!raw || scheme.test(raw)) return
  const root = raw.startsWith("/")
  const encoded = (root ? raw.slice(1) : raw).split("/")
  let parts
  try { parts = encoded.map(decodeURIComponent) } catch { return }
  const name = parts.at(-1)
  const files = filenames.get(name)
  const byStem = !(files?.length > 1)
  const candidates = !byStem ? files : quoted ? stems.get(name) : undefined
  if (!name || (!files && !candidates)) return
  const bases = root ? [[]] : [directory(from), directory(entry)]
  if (!root && parts.length > 1 && parts[0] !== "." && parts[0] !== "..") bases.push([])
  const paths = new Set()
  if (parts.every((part, i) => part && !/[/\\\x00-\x1f\x7f]/.test(part) &&
      (![".", ".."].includes(part) || part === encoded[i]))) {
    for (const base of bases) paths.add(resolve(parts, base))
  }
  // The app may already have removed a namesake. The remaining exact path
  // still resolves even if it is not spelled like the legacy substring.
  if (files?.length === 1 && paths.has(files[0])) {
    used.add(files[0])
    return
  }
  const matches = candidates?.filter((path) => {
    const split = path.lastIndexOf("/") + 1
    return paths.has(byStem ? path.slice(0, split) + stem(path.slice(split)) : path)
  }) ?? []
  if (matches.length === 1) used.add(matches[0])
  else if (candidates?.length > 1) unresolved.push({ from, choices: matches.length ? matches : candidates })
}

/** Keep the legacy mention rule for unique names and recognize exact paths. */
export function reachableAssets(assets, entry) {
  const paths = Object.keys(assets)
  const files = index(paths, (name) => name), stems = index(paths, stem)
  const used = new Set([entry]), unresolved = []
  for (const from of used) {
    if (!Object.hasOwn(assets, from)) continue
    const words = decoder.decode(assets[from].bytes)
    for (const [name, [path, duplicate]] of files) {
      if (!duplicate && (words.includes(name) || words.includes(encodeURIComponent(name)))) used.add(path)
    }
    for (const [name, [path, duplicate]] of stems) {
      if (!duplicate && ['"', "'", "`"].some((quote) => words.includes(quote + name + quote))) used.add(path)
    }
    const styleOffsets = inlineStyleOffsets(words, from)
    const select = (token, quoted) => selectReference(token, quoted, from, entry, files, stems, used, unresolved)
    for (const match of words.matchAll(tokens)) {
      const inlineStyle = match[1] ?? match[2]
      if (inlineStyle !== undefined && styleOffsets.has(match.index)) {
        for (const url of inlineStyle.matchAll(cssURLs)) {
          const argument = url[1] ?? url[2] ?? url[3]
          if (argument !== undefined) select(argument, url[3] === undefined)
        }
      } else {
        const literal = inlineStyle ?? match[3] ?? match[4] ?? match[5]
        // A quoted path may contain spaces or URL parameters; never rescan it.
        select(literal ?? match[0], literal !== undefined)
      }
    }
  }
  // A colliding mention is harmless if every choice is already in the bundle
  // through other mentions; it must never be what adds a file.
  const pending = unresolved.find(({ choices }) => choices.some((path) => !used.has(path)))
  if (pending) {
    const choices = pending.choices.map((path) => JSON.stringify(path)).join(" and ")
    throw Object.assign(new Error(`Spell out the full bundle-root path in ${JSON.stringify(pending.from)} to choose between ${choices}.`), { status: 422 })
  }
  return Object.fromEntries(paths.filter((path) => used.has(path)).map((path) => [path, assets[path]]))
}
