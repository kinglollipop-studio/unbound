// Named interactivity doesn't get a second route around the reviewed asset graph.
// Parse into an inert document; only validated nodes can enter the visible frame.
function runtimeDOM() {
  const html = "http://www.w3.org/1999/xhtml"
  const svg = "http://www.w3.org/2000/svg"
  const inert = document.implementation.createHTMLDocument()
  const create = inert.createElementNS.bind(inert), ElementType = Element
  const writeHTML = Object.getOwnPropertyDescriptor(Element.prototype, "innerHTML").set
  const { querySelectorAll, replaceChildren } = Element.prototype
  const apply = Reflect.apply
  const htmlTags = new Set((
    "a abbr address article aside audio b blockquote body br button canvas caption cite code col colgroup dd del " +
    "details dialog div dl dt em fieldset " +
    "figcaption figure footer h1 h2 h3 h4 h5 h6 header hr i img input ins kbd label legend li main mark menu meter nav ol " +
    "optgroup option output p picture pre progress q rp rt ruby s samp search section select small source span strong sub summary sup " +
    "table tbody td textarea tfoot th thead time tr track u ul var video wbr"
  ).split(" "))
  const svgTags = new Set((
    "svg g path rect circle ellipse line polygon polyline text tspan textpath title desc defs lineargradient " +
    "radialgradient stop clippath mask marker pattern symbol use image"
  ).split(" "))
  const resource = new Set(("src srcset imagesrcset imagesizes poster href action formaction srcdoc data background " +
    "ping manifest archive codebase longdesc attributionsrc").split(" "))
  const svgPaint = new Set(("fill stroke filter clip-path mask cursor marker marker-start marker-mid marker-end").split(" "))
  const reserved = /<!--unbound:(?:named-workspace-->)|\bunbound-pack:|\b__unbound/i
  const fragment = /^#[\w-]*$/
  const data = /^data:(?:(?:image|audio|video)\/[a-z0-9.+-]+[;,]|,)/i
  const markupError = () => new Error("This generated markup cannot be shown on a shared page.")
  const tagAllowed = (element, tag) => element.namespaceURI === html ? htmlTags.has(tag) :
    element.namespaceURI === svg && svgTags.has(tag)
  const valueText = value => value === null ? "" : String(value)
  function localStyle(value, allowFragment = false) {
    // Browser policy is still enforced independently. Reject loaders anywhere here because
    // runtime strings have no corresponding resource in the published snapshot.
    const withoutFragments = allowFragment ? value.replace(/url\(\s*(["']?)#[\w-]+\1\s*\)/gi, "") : value
    return !/\\|\/\*|@|(?:url|image(?:-set)?|src|attr)\s*\(/i.test(withoutFragments)
  }
  function markup(target, value) {
    if (!(target instanceof ElementType) || !tagAllowed(target, target.localName.toLowerCase())) throw markupError()
    const source = valueText(value)
    if (reserved.test(source)) throw markupError()
    const parsed = create(target.namespaceURI, target.localName)
    apply(writeHTML, parsed, [source])
    for (const element of apply(querySelectorAll, parsed, ["*"])) {
      const tag = element.localName.toLowerCase()
      if (!tagAllowed(element, tag)) throw markupError()
      for (const attribute of element.attributes) {
        const name = attribute.localName.toLowerCase(), { value } = attribute
        if (name.startsWith("on") || name === "is" || reserved.test(name) || reserved.test(value)) throw markupError()
        if (name === "target" && value.toLowerCase() !== "_self") throw markupError()
        if (name === "style" || element.namespaceURI === svg && svgPaint.has(name)) {
          if (!localStyle(value, true)) throw markupError()
        } else if (resource.has(name)) {
          if (name === "href" && ["a", "use", "textpath"].includes(tag) && fragment.test(value)) continue
          const media = ["img", "audio", "video", "source", "track", "input"].includes(tag) && ["src", "poster"].includes(name) ||
            element.namespaceURI === svg && tag === "image" && name === "href"
          if (!media || !data.test(value)) throw markupError()
        }
      }
    }
    apply(replaceChildren, target, [...parsed.childNodes])
    return value // A JavaScript assignment returns the value assigned.
  }
  function style(target, value) {
    const source = valueText(value)
    if (!localStyle(source)) throw markupError()
    target.cssText = source
    return value
  }
  return Object.freeze({ markup, style })
}

export const runtimeDOMScript = `<script>const __unboundNamedDOM=(${runtimeDOM})();</script>`
