import test from "node:test"
import assert from "node:assert/strict"
import { existsSync, readFileSync } from "node:fs"
import { POLICY, PEER_SCRIPT, byteRange, look } from "./look.mjs"

const swift = new URL("../../apple/OpenCodeKit/Sources/OpenCodeKit/OCArtifactPage.swift", import.meta.url)
const chrome = { includePictures: false }

function wav(seconds = 2, rate = 8000) {
  const samples = rate * seconds, data = Buffer.alloc(44 + samples * 2)
  data.write("RIFF", 0); data.writeUInt32LE(36 + samples * 2, 4); data.write("WAVE", 8)
  data.write("fmt ", 12); data.writeUInt32LE(16, 16); data.writeUInt16LE(1, 20); data.writeUInt16LE(1, 22)
  data.writeUInt32LE(rate, 24); data.writeUInt32LE(rate * 2, 28); data.writeUInt16LE(2, 32); data.writeUInt16LE(16, 34)
  data.write("data", 36); data.writeUInt32LE(samples * 2, 40)
  for (let i = 0; i < samples; i++) data.writeInt16LE(Math.round(Math.sin(2 * Math.PI * 440 * i / rate) * 8000), 44 + i * 2)
  return data
}

function swiftPolicy() {
  const source = readFileSync(swift, "utf8")
  const block = source.match(/static let policy = \[([\s\S]*?)\]\.joined/)
  assert.ok(block, "OCArtifactSandbox.policy was not found in the app source.")
  return [...block[1].matchAll(/"((?:[^"\\]|\\.)*)"/g)]
    .map((match) => match[1].replaceAll("\\(scheme):", "{origin}"))
}

test("the check loads pages with the app's sandbox rules", { skip: !existsSync(swift) }, () => {
  assert.deepEqual(swiftPolicy(), POLICY)
  const source = readFileSync(swift, "utf8")
  const script = source.match(/static let withoutPeerConnections = """\n([\s\S]*?)\n\s*"""/)
  assert.ok(script, "OCArtifactSandbox.withoutPeerConnections was not found in the app source.")
  const lines = (text) => text.split("\n").map((line) => line.trim()).filter(Boolean).join("\n")
  assert.equal(lines(script[1]), lines(PEER_SCRIPT))
})

test("frames, scripts, network requests and blocked submits are reported", async () => {
  const files = {
    "index.html": `<!doctype html><body><p>Hello</p>
      <iframe id="same" src="frame.html"></iframe>
      <iframe src="https://example.com/remote-frame"></iframe>
      <form id="cancelled" action="https://example.com/cancelled"><input name="q" value="1"><button type="button" id="send">Send</button></form>
      <form id="real" action="https://example.com/real"><input name="q" value="1"></form>
      <script>
        document.getElementById("cancelled").addEventListener("submit", (event) => { event.preventDefault(); window.cancelledRan = true; });
        addEventListener("load", () => {
          if (typeof RTCPeerConnection !== "undefined" || typeof webkitRTCPeerConnection !== "undefined") throw new Error("RTC present");
          document.getElementById("cancelled").requestSubmit();
          setTimeout(() => document.getElementById("real").requestSubmit(), 100);
          fetch("https://example.com/data").catch(() => {});
        });
      </script>
      <script src="missing.js"></script></body>`,
    "frame.html": `<!doctype html><body><p>Frame</p><script>if (typeof RTCPeerConnection !== "undefined") throw new Error("frame RTC present"); throw new Error("frame boom")</script></body>`,
  }
  const { notes } = await look(files, { ...chrome, omitted: { "bundle.js": 70_000 } })
  const text = notes.join("\n")
  assert.match(text, /Error: frame boom/, "An error raised inside an artifact frame must be reported.")
  assert.match(text, /Framing 'https:\/\/example\.com\/[^']*' violates.*frame-src/, "A remote frame is blocked and reported.")
  assert.match(text, /Connecting to 'https:\/\/example\.com\/data' violates.*connect-src/, "A blocked network request is reported.")
  assert.match(text, /Sending form data to 'https:\/\/example\.com\/real\?q=1' violates.*form-action/, "A blocked form submit is reported.")
  assert.doesNotMatch(text, /example\.com\/cancelled/, "A form whose submit handler prevents the default must work.")
  assert.doesNotMatch(text, /RTC present/, "Peer connections must be removed in pages and frames.")
  assert.doesNotMatch(text, /Browser storage/, "Storage that works must not be reported.")
  assert.match(text, /missing\.js.*failed \(404\)/, "A missing file that a page asks for is reported.")
  assert.match(text, /Not checked because they are too large to read back: bundle\.js \(70000 bytes\)\./)
})

test("an SVG entry page opens with its HTML wrapper", async () => {
  const files = {
    "drawing.svg": `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="#dce8f2"/><script>console.error("svg ran")</script><text x="8" y="40">Drawing</text></svg>`,
  }
  const { notes } = await look(files, { ...chrome, entry: "drawing.svg" })
  assert.match(notes.join("\n"), /svg ran/)
})

test("blocked storage is reported", async () => {
  const files = {
    "index.html": `<!doctype html><body><p>Storage</p><script>
      Object.defineProperty(window, "localStorage", { configurable: true, get() { throw new DOMException("denied", "SecurityError") } });
    </script></body>`,
  }
  const { notes } = await look(files, chrome)
  assert.match(notes.join("\n"), /Browser storage localStorage is blocked: SecurityError/)
})

test("byte ranges match the app's single-range answers", () => {
  assert.deepEqual(byteRange(null, 100), { kind: "full" })
  assert.deepEqual(byteRange("bytes=10-19", 100), { kind: "partial", start: 10, end: 19 })
  assert.deepEqual(byteRange("bytes=90-", 100), { kind: "partial", start: 90, end: 99 })
  assert.deepEqual(byteRange("bytes=-5", 100), { kind: "partial", start: 95, end: 99 })
  assert.deepEqual(byteRange("bytes=-200", 100), { kind: "partial", start: 0, end: 99 })
  assert.deepEqual(byteRange("bytes=0-999", 100), { kind: "partial", start: 0, end: 99 })
  assert.deepEqual(byteRange("bytes=100-", 100), { kind: "unsatisfiable" })
  assert.deepEqual(byteRange("bytes=5-", 0), { kind: "unsatisfiable" })
  for (const header of ["bytes=20-10", "bytes=0-1,4-5", "items=0-1", "bytes=-", "bytes=-0", "bytes=x-9", "bytes=+"])
    assert.deepEqual(byteRange(header, 100), { kind: "full" }, header)
  assert.deepEqual(byteRange("bytes=0-0", 0), { kind: "unsatisfiable" })
})

test("pages run in a secure context like the app", async () => {
  const files = {
    "index.html": `<!doctype html><body><script>
      if (!window.isSecureContext) console.error("insecure context");
      if (!window.crypto || !window.crypto.subtle) console.error("missing crypto.subtle");
      if (!navigator.clipboard) console.error("missing clipboard");
      (async () => {
        try { await crypto.subtle.digest("SHA-256", new TextEncoder().encode("fixture")); }
        catch (error) { console.error("subtle failed: " + error); }
      })();
    </script></body>`,
  }
  const { notes } = await look(files, chrome)
  assert.deepEqual(notes, [])
})

test("a video seeks and Range requests are answered like in the app", async () => {
  const bytes = Array.from({ length: 100 }, (_, i) => String.fromCharCode(65 + (i % 26))).join("")
  const files = {
    "index.html": `<!doctype html><body><video id="v" src="clip.wav" muted playsinline preload="auto"></video><script>
      (async () => {
        const full = await fetch("data.txt");
        if (full.status !== 200 || full.headers.get("accept-ranges") !== "bytes") console.error("full " + full.status + " " + full.headers.get("accept-ranges"));
        if (await full.text() !== ${JSON.stringify(bytes)}) console.error("full body");
        const part = await fetch("data.txt", { headers: { Range: "bytes=10-19" } });
        if (part.status !== 206) console.error("range status " + part.status);
        if (part.headers.get("content-range") !== "bytes 10-19/100") console.error("content-range " + part.headers.get("content-range"));
        if (part.headers.get("content-length") !== "10") console.error("content-length " + part.headers.get("content-length"));
        if (await part.text() !== ${JSON.stringify(bytes.slice(10, 20))}) console.error("range body");
        const past = await fetch("data.txt", { headers: { Range: "bytes=200-" } });
        if (past.status !== 416 || past.headers.get("content-range") !== "bytes */100") console.error("past " + past.status + " " + past.headers.get("content-range"));
        const v = document.getElementById("v");
        await new Promise((resolve) => { if (v.readyState >= 1) return resolve(); v.addEventListener("loadedmetadata", resolve, { once: true }); v.addEventListener("error", resolve, { once: true }); setTimeout(resolve, 3000); });
        if (v.error) { console.error("video error " + v.error.code); return; }
        if (!(v.duration > 1)) { console.error("bad duration " + v.duration); return; }
        await new Promise((resolve) => {
          let done = false;
          const finish = (what) => { if (done) return; done = true; if (what !== "seeked") console.error("seek " + what); resolve(); };
          v.addEventListener("seeked", () => finish("seeked"), { once: true });
          v.addEventListener("error", () => finish("error"), { once: true });
          setTimeout(() => finish("timeout"), 3000);
          v.currentTime = 1.2;
        });
        if (Math.abs(v.currentTime - 1.2) > 0.2) console.error("bad time " + v.currentTime);
      })();
    </script></body>`,
    "data.txt": bytes,
    "clip.wav": wav(),
  }
  const { notes } = await look(files, chrome)
  assert.deepEqual(notes, [])
})

test("dialogs, new windows and downloads are plain notes and behave like the app", async () => {
  const files = {
    "index.html": `<!doctype html><body>
      <a download="report.txt" href="data:text/plain,hello">Save</a>
      <a target="_blank" href="https://example.com/doc">Docs</a>
      <script>
        if (confirm("Send?") !== false) console.error("confirm was not false");
        if (prompt("Name?") !== null) console.error("prompt was not null");
        if (alert("Hello") !== undefined) console.error("alert returned a value");
        if (window.open("https://example.com", "_blank") !== null) console.error("window.open was not null");
      </script></body>`,
  }
  const { notes } = await look(files, chrome)
  const expected = [
    "The app shows no alert() dialog; build it into the page.",
    "The app shows no confirm() dialog (it returns false); build it into the page.",
    "The app shows no prompt() dialog (it returns null); build it into the page.",
    "The app opens no new window for window.open() (it returns null); build it into the page.",
    "The app saves no downloaded files; keep the content in the page instead.",
  ]
  assert.deepEqual([...notes].sort(), [...expected].sort())
})

test("many faults are counted and omitted files are always named", async () => {
  const errors = Array.from({ length: 10 }, (_, i) => `console.error("fault ${i}")`).join(";")
  const files = { "index.html": `<!doctype html><body><p>Faults</p><script>${errors}</script></body>` }
  const { notes } = await look(files, { ...chrome, omitted: { "large.bundle.js": 900_000 } })
  const text = notes.join("\n")
  assert.match(text, /And 2 more faults\./)
  assert.match(text, /Not checked because they are too large to read back: large\.bundle\.js \(900000 bytes\)\./)
})
