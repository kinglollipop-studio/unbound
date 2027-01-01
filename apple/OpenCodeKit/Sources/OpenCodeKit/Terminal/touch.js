/// Touch scrolling, selection and links. xterm.js 6 handles only mouse and wheel input.
window.touchTerminal = (terminal, host, send) => {
  const marks = document.getElementById('marks')
  const calm = matchMedia('(prefers-reduced-motion: reduce)')
  const urlPattern = /https?:\/\/[^\s"'<>`{}|\\^]+/g
  const wordCell = /[^\s"'`()[\]{}<>|;,]/

  function grid() {
    const box = terminal.element.querySelector('.xterm-screen').getBoundingClientRect()
    return { left: box.left, top: box.top, width: box.width / terminal.cols, height: box.height / terminal.rows }
  }
  function cellAt(x, y) {
    const g = grid()
    const row = Math.min(terminal.rows - 1, Math.max(0, Math.floor((y - g.top) / g.height)))
    const col = Math.min(terminal.cols - 1, Math.max(0, Math.floor((x - g.left) / g.width)))
    return { row: row + terminal.buffer.active.viewportY, col }
  }

  // Links

  // One entry per terminal cell, so a wide character cannot shift the columns after it.
  function cells(row, trimRight = false) {
    const line = terminal.buffer.active.getLine(row)
    const out = []
    let end = line ? terminal.cols : 0
    if (trimRight) {
      while (end > 0) {
        const cell = line.getCell(end - 1)
        if (cell && cell.getWidth() !== 0 && cell.getChars() !== '') break
        end--
      }
    }
    for (let col = 0; col < end; col++) {
      const cell = line.getCell(col)
      out.push(!cell || cell.getWidth() === 0 ? '' : cell.getChars() || ' ')
    }
    return out
  }
  // Some programs break a long address themselves. Join the next row only when this
  // one is full and the next holds nothing but more of the address.
  function continues(row) {
    const buffer = terminal.buffer.active
    const next = buffer.getLine(row + 1)
    if (!next) return false
    if (next.isWrapped) return true
    const text = buffer.getLine(row).translateToString(true)
    const more = next.translateToString(true)
    if (!/(^|https?:\/\/)[^\s"'<>`]+$/.test(text) || !/^[\w\-.~:/?#@!$&*+=%]+$/.test(more) || /^https?:/.test(more)) return false
    // An address that stops one cell short is less certain, so a plain word there is not part of it.
    return text.length === terminal.cols || (text.length === terminal.cols - 1 && /[\d\-_/?#&=%]/.test(more))
  }
  function linksInBlock(row) {
    let first = row
    let last = row
    while (first > 0 && row - first < 40 && continues(first - 1)) first--
    while (last - row < 40 && continues(last)) last++
    const rows = []
    let text = ''
    for (let y = first; y <= last; y++) {
      const line = cells(y, y < last)
      rows.push({ y, line })
      text += line.join('')
    }
    if (!text.includes('http://') && !text.includes('https://')) return { items: [], last }
    const origin = []
    for (const { y, line } of rows) {
      for (let col = 0; col < line.length; col++) {
        const chars = line[col]
        for (let i = 0; i < chars.length; i++) origin.push({ row: y, col })
      }
    }
    const items = [...text.matchAll(urlPattern)].map(match => {
      let link = match[0].replace(/[.,;:!?*]+$/, '')
      while (link.endsWith(')') && link.split(')').length > link.split('(').length) link = link.slice(0, -1)
      return { link, start: origin[match.index], end: origin[match.index + link.length - 1] }
    })
    return { items, last }
  }
  const links = row => linksInBlock(row).items
  const inside = (item, { row, col }) =>
    (row > item.start.row || (row === item.start.row && col >= item.start.col)) &&
    (row < item.end.row || (row === item.end.row && col <= item.end.col))

  terminal.registerLinkProvider({
    provideLinks: (line, done) => done(links(line - 1).map(item => ({
      text: item.link,
      range: {
        start: { x: item.start.col + 1, y: item.start.row + 1 },
        end: { x: item.end.col + 1, y: item.end.row + 1 }
      },
      activate: () => send({ link: item.link })
    })))
  })

  // Selection

  let selecting = false
  let ends
  const offset = ({ row, col }) => row * terminal.cols + col
  function select(a, b) {
    const [from, to] = offset(a) <= offset(b) ? [a, b] : [b, a]
    ends = { from, to }
    terminal.select(from.col, from.row, offset(to) - offset(from) + 1)
  }
  function selectWord(at) {
    const row = cells(at.row)
    let from = at.col
    let to = at.col
    const word = col => row[col] === '' || wordCell.test(row[col] ?? ' ')
    if (word(at.col)) {
      while (from > 0 && word(from - 1)) from--
      while (to < terminal.cols - 1 && word(to + 1)) to++
    }
    select({ row: at.row, col: from }, { row: at.row, col: to })
    return { ...ends }
  }

  let drawing = false
  function draw() {
    if (drawing) return
    drawing = true
    requestAnimationFrame(() => {
      drawing = false
      const g = grid()
      const top = terminal.buffer.active.viewportY
      const shapes = []
      const seen = new Set()
      const mark = (tag, className, style) => {
        const node = document.createElement(tag)
        node.className = className
        for (const [name, value] of Object.entries(style)) node.style[name] = `${value}px`
        shapes.push(node)
      }
      for (let row = top; row < top + terminal.rows; row++) {
        const block = linksInBlock(row)
        row = Math.max(row, block.last)
        for (const item of block.items) {
          const key = `${item.start.row}:${item.start.col}`
          if (seen.has(key)) continue
          seen.add(key)
          for (let y = Math.max(item.start.row, top); y <= Math.min(item.end.row, top + terminal.rows - 1); y++) {
            const from = y === item.start.row ? item.start.col : 0
            const to = y === item.end.row ? item.end.col : terminal.cols - 1
            mark('i', '', { left: g.left + from * g.width, width: (to - from + 1) * g.width,
                            top: g.top + (y - top + 1) * g.height - 2 })
          }
        }
      }
      if (ends && terminal.hasSelection()) {
        const place = (cell, side) => {
          const y = cell.row - top
          if (y < 0 || y >= terminal.rows) return
          mark('b', side, { left: g.left + (cell.col + (side === 'end' ? 1 : 0)) * g.width - 1,
                            top: g.top + y * g.height, height: g.height })
        }
        place(ends.from, 'start')
        place(ends.to, 'end')
      }
      marks.replaceChildren(...shapes)
    })
  }
  function report() {
    const visible = !selecting && ends && terminal.hasSelection()
    if (!visible) return send({ menu: false })
    const g = grid()
    const top = terminal.buffer.active.viewportY
    if (ends.to.row < top || ends.from.row >= top + terminal.rows) return send({ menu: false })
    const row = Math.max(ends.from.row, top) - top
    const last = Math.min(ends.to.row, top + terminal.rows - 1) - top
    send({ menu: true, top: g.top + row * g.height, bottom: g.top + (last + 1) * g.height })
  }
  terminal.onSelectionChange(() => {
    if (!terminal.hasSelection()) { ends = undefined; report() }
    draw()
  })
  terminal.onRender(draw)
  terminal.onScroll(() => { draw(); if (ends) report() })
  terminal.onResize(() => { ends = undefined; terminal.clearSelection(); draw() })

  // Gestures

  let touch
  let glide
  let edge
  const stopGlide = () => { cancelAnimationFrame(glide); glide = undefined }
  // Programs that own the whole screen get wheel events, so xterm.js sends what they asked for.
  function scroll(pixels, x, y) {
    if (!pixels) return
    const g = grid()
    touch.carry = (touch.carry ?? 0) + pixels
    const lines = Math.trunc(touch.carry / g.height)
    if (!lines) return
    touch.carry -= lines * g.height
    if (terminal.buffer.active.type === 'alternate' || terminal.modes.mouseTrackingMode !== 'none') {
      for (let i = 0; i < Math.min(Math.abs(lines), 8); i++) {
        terminal.element.querySelector('.xterm-screen').dispatchEvent(new WheelEvent('wheel', {
          deltaY: Math.sign(lines), deltaMode: 1, clientX: x, clientY: y, bubbles: true, cancelable: true
        }))
      }
    } else {
      terminal.scrollLines(lines)
    }
  }
  function coast(speed, x, y) {
    if (calm.matches || Math.abs(speed) < 0.2) return
    let last = performance.now()
    const step = now => {
      const elapsed = Math.min(40, now - last)
      last = now
      scroll(speed * elapsed, x, y)
      speed *= Math.pow(0.996, elapsed)
      glide = Math.abs(speed) > 0.03 ? requestAnimationFrame(step) : undefined
    }
    glide = requestAnimationFrame(step)
  }
  function extend(x, y) {
    const at = cellAt(x, y)
    if (touch.word) {
      select(offset(at) < offset(touch.word.from) ? at : touch.word.from,
             offset(at) > offset(touch.word.to) ? at : touch.word.to)
    } else {
      select(touch.fixed, at)
    }
  }
  // Holding a selection against the top or bottom keeps scrolling.
  function follow(x, y) {
    const g = grid()
    const direction = y < g.top + g.height ? -1 : y > g.top + g.height * (terminal.rows - 1) ? 1 : 0
    touch.x = x
    touch.y = y
    if (!direction) { clearInterval(edge); edge = undefined; return }
    edge ??= setInterval(() => {
      if (!touch) return
      terminal.scrollLines(touch.y < innerHeight / 2 ? -1 : 1)
      extend(touch.x, touch.y)
    }, 70)
  }
  function finish() {
    clearTimeout(touch?.hold)
    clearInterval(edge)
    edge = undefined
    selecting = false
  }
  const spread = list => Math.hypot(list[0].clientX - list[1].clientX, list[0].clientY - list[1].clientY)

  function handleNear(x, y) {
    if (!ends || !terminal.hasSelection()) return
    const g = grid()
    const top = terminal.buffer.active.viewportY
    const near = (cell, side) => {
      const dx = x - (g.left + (cell.col + side) * g.width)
      const dy = y - (g.top + (cell.row - top + side) * g.height)
      return Math.hypot(dx, dy)
    }
    const from = near(ends.from, 0)
    const to = near(ends.to, 1)
    if (Math.min(from, to) > 28) return
    return from < to ? 'from' : 'to'
  }

  host.addEventListener('touchstart', event => {
    event.preventDefault()
    event.stopPropagation()
    const coasting = glide !== undefined
    stopGlide()
    if (event.touches.length === 2) {
      finish()
      touch = { mode: 'pinch', distance: spread(event.touches) }
      send({ pinch: 'began' })
      return
    }
    if (event.touches.length > 1) return
    const { clientX: x, clientY: y } = event.touches[0]
    touch = { mode: coasting ? 'stopped' : 'tap', x, y, lastY: y, time: event.timeStamp, speed: 0 }
    const handle = handleNear(x, y)
    if (handle) {
      touch.mode = 'select'
      touch.fixed = handle === 'from' ? ends.to : ends.from
      selecting = true
      report()
      return
    }
    touch.hold = setTimeout(() => {
      touch.mode = 'select'
      selecting = true
      report()
      touch.word = selectWord(cellAt(x, y))
      send({ haptic: true })
    }, 420)
  }, { capture: true, passive: false })

  host.addEventListener('touchmove', event => {
    event.preventDefault()
    event.stopPropagation()
    if (!touch) return
    if (touch.mode === 'pinch') {
      if (event.touches.length === 2) send({ pinch: spread(event.touches) / touch.distance })
      return
    }
    const { clientX: x, clientY: y } = event.touches[0]
    if (touch.mode === 'select') { extend(x, y); follow(x, y); return }
    if (touch.mode !== 'scroll') {
      if (Math.hypot(x - touch.x, y - touch.y) < 9) return
      clearTimeout(touch.hold)
      touch.mode = 'scroll'
    }
    const elapsed = Math.max(1, event.timeStamp - touch.time)
    const delta = touch.lastY - y
    touch.speed = 0.7 * (delta / elapsed) + 0.3 * touch.speed
    touch.lastY = y
    touch.time = event.timeStamp
    scroll(delta, x, y)
  }, { capture: true, passive: false })

  const end = event => {
    event.preventDefault()
    event.stopPropagation()
    if (!touch) return
    const { mode, x, y } = touch
    finish()
    if (event.touches.length) return
    if (mode === 'pinch') send({ pinch: 'ended' })
    if (mode === 'select') report()
    if (mode === 'scroll' && event.type === 'touchend' && event.timeStamp - touch.time < 60) coast(touch.speed, x, y)
    if (mode === 'tap' && event.type === 'touchend') tap(x, y)
  }
  host.addEventListener('touchend', end, { capture: true, passive: false })
  host.addEventListener('touchcancel', end, { capture: true, passive: false })

  function tap(x, y) {
    if (terminal.hasSelection()) { terminal.clearSelection(); return }
    const at = cellAt(x, y)
    const found = links(at.row).find(item => inside(item, at))
    if (found) { send({ link: found.link }); return }
    if (terminal.modes.mouseTrackingMode !== 'none') {
      const target = terminal.element.querySelector('.xterm-screen')
      for (const [type, buttons] of [['mousedown', 1], ['mouseup', 0]]) {
        target.dispatchEvent(new MouseEvent(type, { clientX: x, clientY: y, button: 0, buttons, bubbles: true, cancelable: true }))
      }
    }
    send({ tap: true })
  }
}
