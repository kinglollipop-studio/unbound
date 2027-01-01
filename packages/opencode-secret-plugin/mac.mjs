// The macOS password window that is open on the owner's Mac. Unbound's background part there reads the window, checks who
// owns it and fills it in. The password is sealed for that part: by the app, or here if the app doesn't do that yet.
import { createHmac, createPublicKey, diffieHellman, generateKeyPairSync } from "node:crypto"
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"

const patience = 20_000

const bytes = (...parts) => Buffer.concat(parts.map((part) => Buffer.from(part)))
const hmac = (key, data) => createHmac("sha256", key).update(data).digest()
const kem = bytes("KEM", [0, 0x20])
const suite = bytes("HPKE", [0, 0x20, 0, 1, 0, 3])
const extract = (id, salt, label, input) => hmac(salt.length ? salt : Buffer.alloc(32), bytes("HPKE-v1", id, label, input))
// One round is enough: nothing here is longer than 32 bytes.
const expand = (id, key, label, info, length) => hmac(key, bytes([0, length], "HPKE-v1", id, label, info, [1])).subarray(0, length)
const room = 1024

/** The same as `OCMacPasswordSeal` in the app: RFC 9180 with X25519, HKDF-SHA256 and ChaCha20-Poly1305. Undefined if it doesn't fit. */
export async function seal(value, { key, app, text }) {
  const plain = Buffer.alloc(room)
  if (!value || Buffer.byteLength(value) > room || value.includes("\0")) return undefined
  plain.write(value)
  const theirs = Buffer.from(key, "base64")
  const mine = generateKeyPairSync("x25519")
  const sender = mine.publicKey.export({ type: "spki", format: "der" }).subarray(-32)
  const publicKey = createPublicKey({ key: bytes(Buffer.from("302a300506032b656e032100", "hex"), theirs), format: "der", type: "spki" })
  const agreed = extract(kem, "", "eae_prk", diffieHellman({ privateKey: mine.privateKey, publicKey }))
  const secret = expand(kem, agreed, "shared_secret", bytes(sender, theirs), 32)
  const info = ["unbound-mac-password-v1", app, text].map((part) => `${Buffer.byteLength(part)}:${part}`).join("")
  const context = bytes([0], extract(suite, "", "psk_id_hash", ""), extract(suite, "", "info_hash", info))
  const schedule = extract(suite, secret, "secret", "")
  // OpenCode's runtime has this cipher only here, not in node:crypto.
  const cipher = await crypto.subtle.importKey("raw-secret", expand(suite, schedule, "key", context, 32), "ChaCha20-Poly1305", false, ["encrypt"])
  const iv = expand(suite, schedule, "base_nonce", context, 12)
  const sealed = bytes(sender, new Uint8Array(await crypto.subtle.encrypt({ name: "ChaCha20-Poly1305", iv, tagLength: 128 }, cipher, plain))).toString("base64")
  plain.fill(0)
  return sealed
}

/** `opened` is called again when the same window stays open after a wrong password, with a new key. */
export function macWindow({ command }, { opened, closed }) {
  const child = spawn(command[0], command.slice(1), { stdio: ["pipe", "pipe", "ignore"] })
  const first = Promise.withResolvers()
  let filling
  let refused = false
  let refusal
  let state
  const end = (next) => {
    if (state) return
    state = next
    clearTimeout(slow)
    clearTimeout(refusal)
    first.resolve({ state })
    filling?.resolve(state)
    if (!filling) closed(state)
    child.stdin.destroy()
    child.kill()
  }
  const slow = setTimeout(() => end("lost"), patience)
  child.on("error", () => end("lost")).on("close", () => end("lost"))
  child.stdin.on("error", () => {})
  createInterface({ input: child.stdout }).on("line", (line) => {
    let reply
    try { reply = JSON.parse(line) } catch { return }
    if (reply.state === "open") {
      clearTimeout(slow)
      clearTimeout(refusal)
      opened(reply)
      first.resolve(reply)
      if (refused) filling?.resolve("refused")
      refused = false
      filling = undefined
    } else if (reply.state === "refused" && !refused) {
      // The window's words can change after a wrong password. They come next, unless macOS or the helper stops here.
      refused = true
      clearTimeout(refusal)
      refusal = setTimeout(() => refused && end("closed"), 5000)
      refusal.unref()
    } else end(reply.state)
  })
  return {
    /** What the window shows, or why there is nothing to fill in. */
    first: first.promise,
    /** "entered" when the window closed afterwards, "refused" with the window still open, or why the window can't be filled in any more. */
    fill: async (sealed) => {
      if (state) return state
      filling = Promise.withResolvers()
      const { promise } = filling
      child.stdin.write(`${sealed}\n`)
      const late = setTimeout(() => end("lost"), patience)
      return promise.finally(() => clearTimeout(late))
    },
    stop: () => end("stopped"),
  }
}
