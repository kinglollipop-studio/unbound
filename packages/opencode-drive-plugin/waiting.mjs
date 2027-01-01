// Files that couldn't be sent yet. A copy is kept, so cleaning up a project or restarting the server loses nothing.
import { randomUUID } from "node:crypto"
import fs from "node:fs/promises"
import path from "node:path"
import { dataFolder, hasSpace, shared } from "./files.mjs"

const prefix = "waiting/"
const sent = "sent/"
const retryEvery = 5 * 60_000
export const heldReason = "This upload may already be in Google Drive. It won't be sent again automatically."
/** The same thing would stop every other file too, and it passes. */
const passing = ["signIn", "busy", "full", "offline"]
const place = (item) => JSON.stringify([item.owner, item.folder, item.folderID, item.replaces, item.title])
/** What is known best about both decides: the Drive, then the sign-in, then OpenCode's connection. */
export function sameAccount(one, other) {
  if (!one || !other) return one === other
  const known = ["drive", "signIn", "connection"].find((name) => one[name] && other[name])
  return Boolean(known) && one[known] === other[known]
}
/** Two files can have the same name. Only one from the same path, for the same account, is a newer copy. */
const samePath = (one, other) => place(one) === place(other) && one.from === other.from
const sameFile = (one, other) => samePath(one, other) && sameAccount(one.account, other.account)

/** One upload at a time to the same place, so an older version never lands on a newer one. */
function alone(item, work) {
  const name = place(item)
  const result = (shared.places.get(name) ?? Promise.resolve()).then(work, work)
  shared.places.set(name, result)
  const done = () => { if (shared.places.get(name) === result) shared.places.delete(name) }
  result.then(done, done)
  return result
}

export function waiting({ storage, deliver, notify }) {
  const home = path.join(dataFolder, "drive-waiting")
  const list = async () => (await storage.scan({ prefix, limit: 1000 })).entries.map((entry) => entry.value).sort((a, b) => a.addedAt - b.addedAt)
  const remember = (item) => storage.set(prefix + item.id, item)
  const drop = async (item) => {
    await storage.remove(prefix + item.id)
    await fs.rm(path.join(home, item.id), { recursive: true, force: true })
  }
  const supersede = async (item, sent) => {
    // In any other folder, the same name can be a different file.
    if (item.folderID && !item.replaces) return
    for (const older of await list()) if (older.id !== item.id
      // One whose account can't be told would wait for good, and this is what it was told to wait for.
      && (sameFile(older, item) || (sent && older.kind === "account" && !older.account?.drive && samePath(older, item)))) await drop(older)
  }
  const tell = async (item) => {
    if (!notify || item.notified || !item.sessionID) return
    try {
      await notify(item)
      await remember({ ...item, notified: true })
    } catch { /* Try the notice again in the next round; never repeat the upload this way. */ }
  }
  const outcome = async (id) => {
    const item = await storage.get(prefix + id)
    if (item) return item.kind === "held" || item.kind === "stalled"
      ? { state: "held", reason: heldReason } : { state: "waiting", reason: item.reason }
    const receipt = await storage.get(sent + id)
    if (receipt?.action === "discarded") return { state: "discarded" }
    return receipt ? { state: "saved", file: receipt } : { state: "gone" }
  }
  const add = async (item, error) => {
    const id = randomUUID()
    const folder = path.join(home, id)
    const file = path.join(folder, "file")
    let kept
    try {
      await fs.mkdir(folder, { recursive: true, mode: 0o700 })
      if (!await hasSpace(home, (await fs.stat(item.source)).size)) return { error, notQueued: "there isn't enough free space here" }
      // A real copy, because the original may be written again.
      await fs.copyFile(item.source, file, fs.constants.COPYFILE_FICLONE)
      const { size } = await fs.stat(file)
      const record = { ...item, id, source: file, size, addedAt: Date.now(), reason: error.message, kind: error.kind }
      await remember(record)
      kept = record
    } catch (failure) {
      return { error, notQueued: failure.code === "ENOSPC" ? "there isn't enough free space here" : "this server couldn't make the waiting copy" }
    } finally {
      if (!kept) await fs.rm(folder, { recursive: true, force: true }).catch(() => {})
    }
    await supersede(kept).catch(() => {})
    if (kept.kind === "held") await tell(kept)
    return { kept, error }
  }

  /** `all` also tries files that Google refused. Waiting alone doesn't change that, but a new choice might. */
  const send = async (all) => {
    const items = await list()
    // One round shares the folders, names and checks it already made. It lives only for this round.
    const drain = { items }
    shared.driveDrain = drain
    for (const candidate of items) {
      const kind = await alone(candidate, async () => {
        // A newer copy may have been saved meanwhile.
        const item = await storage.get(prefix + candidate.id)
        if (!item) return
        if (["held", "stalled"].includes(item.kind)) { await tell(item); return }
        if (!all && !passing.includes(item.kind) && !["lost", "uncertain"].includes(item.kind)) return
        try {
          const receipt = await deliver(item, undefined, () => remember(item), drain)
          await storage.set(sent + item.id, receipt)
          await drop(item)
        } catch (error) {
          const changed = { ...item, reason: error.message, kind: error.kind ?? "refused" }
          await remember(changed)
          if (changed.kind === "held") await tell(changed)
          return error.kind
        }
      })
      if (passing.includes(kind)) return
    }
  }

  return {
    list,
    /** Sends a file now, or keeps it when that can work later. Answers with `file`, or with `kept` and why. */
    save: (item, signal) => alone(item, async () => {
      if (item.original) {
        const pending = (await list()).find((other) => sameFile(other, item) && other.original === item.original &&
          (other.attempt || ["held", "stalled", "uncertain"].includes(other.kind)))
        if (pending) return { kept: pending, error: {
          kind: pending.kind === "stalled" ? "held" : pending.kind, message: pending.reason,
        } }
      }
      try {
        const file = await deliver(item, signal)
        await supersede(item, true)
        return { file }
      } catch (error) {
        if (!passing.includes(error.kind) && !["lost", "uncertain", "held"].includes(error.kind)) throw error
        return add(item, error)
      }
    }),
    /** One round at a time for the whole server, whichever folder asks. */
    send(all = false) {
      // A new choice may concern a file that the running round already passed, so it gets a round of its own.
      if (shared.sending && all) return shared.next ??= shared.sending.catch(() => {}).then(() => { shared.next = undefined; return this.send(true) })
      return shared.sending ??= send(all).finally(() => {
        shared.driveDrain = undefined
        shared.sending = undefined
        shared.triedAt = Date.now()
      })
    },
    tick() { if (!shared.sending && Date.now() - shared.triedAt >= retryEvery) return this.send() },
    outcome,
    async resolve(id, decision) {
      const candidate = await storage.get(prefix + id)
      if (!candidate) return outcome(id)
      return alone(candidate, async () => {
        const item = await storage.get(prefix + id)
        if (!item || !["held", "stalled"].includes(item.kind)) return outcome(id)
        if (decision === "discard") {
          await storage.set(sent + id, { action: "discarded" })
          await drop(item)
        } else if (decision === "retry") {
          delete item.attempt
          await remember({ ...item, reason: "Waiting to retry the upload to Google Drive.", kind: "uncertain" })
        }
        return outcome(id)
      })
    },
  }
}
