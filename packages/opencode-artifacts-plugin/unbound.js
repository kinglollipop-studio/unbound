// Unbound's brush. A page draws its subject as plain shapes in <svg class="painting">, and this lays each one down as watercolor:
// a few thin passes that miss each other a little, denser where the paint pooled. Without it, the same shapes show flat.
(() => {
  const NS = "http://www.w3.org/2000/svg"
  const make = (name, set, inside) => { const el = document.createElementNS(NS, name); for (const key in set) el.setAttribute(key, set[key]); inside?.append(el); return el }
  const roll = (seed) => () => { seed = (seed + 0x6d2b79f5) | 0; let t = Math.imul(seed ^ (seed >>> 15), 1 | seed); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296 }
  const said = (el, name) => { for (let at = el; at && at.nodeName !== "svg"; at = at.parentNode) { const value = at.style?.[name] || at.getAttribute?.(name); if (value) return value } return getComputedStyle(el)[name] }
  let count = 0

  function lay(shape, defs, unit, dice) {
    const fill = said(shape, "fill"), line = said(shape, "stroke"), size = shape.getBBox()
    if (/^url/.test(fill) || shape.querySelector("animate,animateTransform")) return
    const long = shape.getTotalLength(), open = shape.nodeName === "path" && (shape.getAttribute("d").match(/m/gi) ?? []).length > 1
    if (!long) return
    const steps = Math.min(420, Math.max(16, Math.round(long / (unit * 5)))), points = open ? null : Array.from({ length: steps }, (_, i) => { const p = shape.getPointAtLength((i / (steps - (fill === "none" ? 1 : 0))) * long); return [p.x, p.y] })
    // How far a pass may stray: little on small things, never enough to spoil the drawing.
    const stray = Math.min(unit * 4.5, Math.sqrt(size.width * size.height || long) * 0.028)
    const pass = (amount) => {
      if (!points) return shape.getAttribute("d")
      const waves = Array.from({ length: 5 }, (_, i) => [(i + 1) * (0.012 + dice() * 0.012) / unit, dice() * 6.28, dice() * 6.28, amount / (1 + i * 0.55)])
      const at = points.map(([x, y]) => { let dx = 0, dy = 0; for (const [f, a, b, k] of waves) { dx += Math.sin(y * f + x * f * 0.6 + a) * k; dy += Math.sin(x * f - y * f * 0.5 + b) * k } return `${(x + dx * 0.6).toFixed(1)} ${(y + dy * 0.6).toFixed(1)}` })
      return `M${at.join("L")}${fill === "none" ? "" : "Z"}`
    }
    const group = make("g", { "aria-hidden": "true", opacity: said(shape, "opacity") || 1 })
    if (shape.getAttribute("transform")) group.setAttribute("transform", shape.getAttribute("transform"))
    if (fill !== "none") {
      make("path", { d: pass(stray * 0.5), style: "fill:var(--bg)", "fill-opacity": 0.92 }, group)
      for (let i = 0; i < 4; i++) {
        const id = `wash${count++}`, turn = dice() * 0.9 - 0.45
        const g = make("linearGradient", { id, x1: 0.5 - turn, y1: i % 2 ? 1 : 0, x2: 0.5 + turn, y2: i % 2 ? 0 : 1 }, defs)
        for (const [at, thick] of [[0, 0.52], [0.35 + dice() * 0.3, 0.2 + dice() * 0.14], [1, i % 2 ? 0.1 : 0.3]]) make("stop", { offset: at, style: `stop-color:${fill}`, "stop-opacity": thick }, g)
        make("path", { d: pass(stray * (0.5 + i * 0.35)), fill: `url(#${id})` }, group)
      }
      make("path", { d: pass(stray * 0.5), style: `fill:none;stroke:${fill}`, "stroke-width": unit * 1.6, "stroke-opacity": 0.5, "stroke-linejoin": "round" }, group)
    }
    if (line && line !== "none") {
      const wide = parseFloat(said(shape, "strokeWidth") || said(shape, "stroke-width")) || 1
      for (const [k, thick] of [[1, 0.55], [0.7, 0.5]]) make("path", { d: pass(stray * 0.4), style: `fill:none;stroke:${line}`, "stroke-width": wide * k, "stroke-opacity": thick, "stroke-linecap": "round", "stroke-linejoin": "round" }, group)
    }
    shape.after(group)
    shape.style.visibility = "hidden"
  }

  // Paper: slow blotches where the water gathered, and fine tooth. It repeats without a seam.
  function paper() {
    const N = 512, dice = roll(11), sheet = Object.assign(document.createElement("canvas"), { width: N, height: N }), ink = sheet.getContext("2d"), dots = ink.createImageData(N, N)
    const depth = new Float32Array(N * N)
    for (const [cells, amount] of [[4, 0.17], [9, 0.12], [22, 0.06], [170, 0.08], [256, 0.08]]) {
      const grid = Float32Array.from({ length: cells * cells }, () => dice() - 0.5), ease = (t) => t * t * (3 - 2 * t)
      for (let y = 0; y < N; y++) for (let x = 0; x < N; x++) {
        const u = (x / N) * cells, v = (y / N) * cells, a = Math.floor(u), b = Math.floor(v), s = ease(u - a), t = ease(v - b), c = (a + 1) % cells, d = ((b + 1) % cells) * cells, e = b * cells
        depth[y * N + x] += amount * ((grid[e + a] * (1 - s) + grid[e + c] * s) * (1 - t) + (grid[d + a] * (1 - s) + grid[d + c] * s) * t) * 2
      }
    }
    for (let i = 0; i < N * N; i++) dots.data[i * 4 + 3] = 255 * Math.min(1, Math.max(0.25, 0.86 + depth[i]))
    ink.putImageData(dots, 0, 0)
    document.documentElement.style.setProperty("--paper", `url(${sheet.toDataURL()})`)
  }

  // A low band shows the whole subject: closer in height, and the ground runs on to both sides.
  function fit(art) {
    const { x, y, width, height } = art.viewBox.baseVal, land = [], tops = []
    for (const el of art.querySelectorAll("path,rect,circle,ellipse,polygon,polyline")) {
      if (el.closest("defs,clipPath,mask,pattern,symbol,[transform]")) continue
      const box = el.getBBox()
      box.width > width * 0.8 ? land.push(el) : box.height && tops.push(box.y)
    }
    if (!tops.length || !land.length) return
    const top = Math.max(y, Math.min(...tops) - height * 0.05), high = y + height - top, wide = high * 10, middle = x + width / 2, k = Math.max(1, (wide / width) * 1.02)
    for (const el of land) el.setAttribute("transform", `translate(${middle * (1 - k)} 0) scale(${k} 1)`)
    art.setAttribute("viewBox", `${middle - wide / 2} ${top} ${wide} ${high}`)
  }

  const paint = () => {
    if (!document.querySelector("svg.painting")) return
    try { paper() } catch {}
    for (const art of document.querySelectorAll("svg.painting:not([data-dry])")) {
      art.dataset.dry = ""
      try {
        // Fills its place like the painted scenes do, with the ground at the foot.
        if (!art.hasAttribute("preserveAspectRatio") && art.closest("header")) art.setAttribute("preserveAspectRatio", "xMidYMax slice")
        const wide = art.viewBox.baseVal?.width || 1200, defs = make("defs", {}, art)
        let seed = 7; for (const c of art.innerHTML.slice(0, 4000)) seed = Math.imul(seed ^ c.charCodeAt(0), 16777619)
        const dice = roll(seed)
        if (art.parentNode.nodeName === "HEADER" && document.documentElement.dataset.top === "strip" && !art.closest(".slide")) fit(art)
        for (const shape of [...art.querySelectorAll("path,rect,circle,ellipse,polygon,polyline,line")].filter((el) => !el.closest("defs,clipPath,mask,pattern,symbol")).slice(0, 160)) try { lay(shape, defs, wide / 1200, dice) } catch {}
      } catch {}
    }
  }
  document.readyState === "loading" ? addEventListener("DOMContentLoaded", paint) : paint()
})()
