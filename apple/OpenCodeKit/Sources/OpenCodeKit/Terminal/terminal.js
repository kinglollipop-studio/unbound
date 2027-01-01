(() => {
  const send = message => window.webkit.messageHandlers.terminal.postMessage(message)
  const host = document.getElementById('terminal')
  // OpenCode's PTY opens at 80 × 24. Decode its startup output at that size until the first resize.
  const initialCols = 80
  const initialRows = 24
  const terminal = new Terminal({
    allowProposedApi: false, allowTransparency: false,
    cols: initialCols, rows: initialRows,
    fontFamily: 'ui-monospace, Menlo, monospace', fontSize: 12.5, lineHeight: 1.32,
    cursorStyle: 'block', cursorBlink: false, scrollback: 3000, screenReaderMode: true,
    disableStdin: true,
    // Only the native view opens a link, after showing the whole address.
    linkHandler: { activate: (_, link) => send({ link }) }
  })
  const fit = new FitAddon.FitAddon()
  terminal.loadAddon(fit)
  terminal.open(host)
  // xterm.js draws its cursor once its own text field has focus. On iPhone and iPad the
  // native keyboard has it, so say "normal screen", which also starts the cursor.
  const showCursor = () => terminal.write('\x1b[?1047l')
  showCursor()
  let reportedSize
  let phase = 'starting'
  function layout() {
    const size = fit.proposeDimensions()
    if (!size || host.clientWidth < 80 || host.clientHeight < 40) return
    const rows = Math.max(2, Math.min(size.rows, 200))
    const cols = Math.max(2, Math.min(size.cols, 400))
    if (phase === 'ended') terminal.resize(cols, rows)
    if (reportedSize?.rows === rows && reportedSize.cols === cols) return
    reportedSize = { rows, cols }
    send(reportedSize)
  }
  new ResizeObserver(layout).observe(host)
  terminal.onData(data => { if (!terminal.options.disableStdin && data) send({ data }) })
  // Text from an input method, a held key's accent menu or another program arrives without a
  // key xterm.js knows. xterm.js then compares its text field before and after, which can send
  // a whole typed line again. Send only what the field reports as new.
  let fieldBefore
  terminal.attachCustomKeyEventHandler(event => {
    if (event.type !== 'keydown') return true
    fieldBefore = event.keyCode === 229 && !event.isComposing ? terminal.textarea.value : undefined
    return fieldBefore === undefined
  })
  terminal.textarea.addEventListener('input', ({ data, inputType, isComposing }) => {
    if (fieldBefore === undefined || isComposing) return
    const before = fieldBefore
    const after = fieldBefore = terminal.textarea.value
    if (terminal.options.disableStdin) return
    if (inputType === 'deleteContentBackward') terminal.input('\x7f')
    if (inputType !== 'insertText' || !data) return
    // An accent takes the place of the letter that was already sent.
    const replaced = after.endsWith(data) ? Math.max(0, before.length + data.length - after.length) : 0
    terminal.input('\x7f'.repeat(replaced) + data)
  })
  terminal.onSelectionChange(() => send({ selection: terminal.hasSelection() }))
  terminal.textarea.addEventListener('focus', () => send({ focused: true }))
  terminal.textarea.addEventListener('blur', () => send({ focused: false }))

  function currentBufferOutput() {
    const buffer = terminal.buffer.active
    const lines = []
    for (let i = 0; i < buffer.length; i++) {
      const row = buffer.getLine(i)
      if (!row) break
      const wraps = buffer.getLine(i + 1)?.isWrapped
      const text = row.translateToString(!wraps)
      if (row.isWrapped && lines.length) lines[lines.length - 1] += text
      else lines.push(text)
    }
    while (lines.length && lines[lines.length - 1] === '') lines.pop()
    return lines.join('\n')
  }

  window.shell = {
    reset: size => {
      phase = 'starting'
      terminal.clearSelection()
      terminal.resize(size?.cols ?? initialCols, size?.rows ?? initialRows)
      terminal.reset()
      showCursor()
    },
    pause: () => {
      terminal.options.disableStdin = true
      terminal.blur()
    },
    clearSelection: () => terminal.clearSelection(),
    selectAll: () => terminal.selectAll(),
    resize: (rows, cols) => terminal.resize(cols, rows),
    output: data => new Promise(resolve => terminal.write(data, () => resolve(true))),
    enable: (enabled, focus) => {
      terminal.options.disableStdin = !enabled
      if (enabled) {
        phase = 'live'
        if (focus) terminal.focus()
      } else {
        terminal.blur()
        phase = 'ended'
        layout()
      }
    },
    blur: () => terminal.blur(),
    nativeFocus: focused => { terminal.options.cursorInactiveStyle = focused ? 'block' : 'outline' },
    insert: text => { if (!terminal.options.disableStdin) terminal.input(text) },
    key: ({ keyCode, ...options }) => {
      if (terminal.options.disableStdin) return
      const event = new KeyboardEvent('keydown', { ...options, cancelable: true })
      Object.defineProperty(event, 'keyCode', { value: keyCode })
      terminal.textarea.dispatchEvent(event)
    },
    paste: text => { if (!terminal.options.disableStdin) terminal.paste(text) },
    copy: part => part === 'selection' ? terminal.getSelection() : currentBufferOutput(),
    appearance: ({ size, family, dark, background, foreground, cursor }) => {
      document.documentElement.style.colorScheme = dark ? 'dark' : 'light'
      document.documentElement.style.setProperty('--terminal-background', background)
      document.documentElement.style.setProperty('--terminal-foreground', foreground)
      document.documentElement.style.setProperty('--terminal-cursor', cursor)
      terminal.options = {
        fontFamily: family,
        fontSize: size,
        theme: {
          background, foreground, cursor, cursorAccent: background,
          selectionBackground: dark ? '#6b4432' : '#f6d9c8',
          black: dark ? '#3a3835' : '#2c2a27',
          red: dark ? '#f2a09a' : '#a8322a',
          green: dark ? '#9ccfa8' : '#2f6b46',
          yellow: dark ? '#e6c384' : '#855600',
          blue: dark ? '#a9c8ec' : '#2f5c8f',
          magenta: dark ? '#d3b1de' : '#7a4a86',
          cyan: dark ? '#93cfcb' : '#23656a',
          white: dark ? '#dedbd5' : '#65625b',
          brightBlack: dark ? '#a6a4a0' : '#6b6962',
          brightRed: dark ? '#ffb9b3' : '#9a2b33',
          brightGreen: dark ? '#b5e2bf' : '#25633c',
          brightYellow: dark ? '#f6d9a3' : '#784e00',
          brightBlue: dark ? '#c3dafa' : '#25508a',
          brightMagenta: dark ? '#e5caed' : '#703d7d',
          brightCyan: dark ? '#b2e3df' : '#1c5c61',
          brightWhite: foreground
        }
      }
      requestAnimationFrame(layout)
    }
  }
  window.touchTerminal(terminal, host, send)
  layout()
  send({ ready: true })
})()
