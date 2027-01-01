// Which Drive folder belongs to what. Folders are kept by Google's ID, which stays the same when one is renamed or
// moved. A folder that is gone is never replaced silently: the owner chooses.
import { folderType, safeName, shared } from "./files.mjs"
import { DriveError } from "./google.mjs"

export const quote = (value) => `'${value.replaceAll("\\", "\\\\").replaceAll("'", "\\'")}'`
class IncompleteListing extends DriveError {}
const isFolder = `mimeType = ${quote(folderType)}`
const brief = (folder) => ({ id: folder.id, name: folder.title, ...(folder.viewUrl ? { url: folder.viewUrl } : {}), ...(folder.parentId ? { parentId: folder.parentId } : {}) })

/** Everything that fits. Google decides how much is on a page: often five, however many are asked for. */
export async function searchAll(google, query, signal, pause = 500, enough) {
  const first = await searchOnce(google, query, signal, enough)
  if (!first.doubtful) return first.files
  // Seen once: only the first five of 53, without an error, and all of them seconds later.
  await new Promise((resolve) => setTimeout(resolve, pause))
  const again = await searchOnce(google, query, signal, enough)
  return again.files.length < first.files.length ? first.files : again.files
}

/** `doubtful` is a list that may have stopped too early. Google's first page names a next one, even when that is empty. */
async function searchOnce(google, query, signal, enough) {
  const found = new Map()
  const tokens = new Set()
  let pageToken, firstPage
  for (let page = 0; page < 100; page++) {
    const answer = await google("search_files", { query, excludeContentSnippets: true, pageSize: 100, ...(pageToken ? { pageToken } : {}) }, signal)
    for (const file of answer.files ?? []) {
      if (!file.trashed && enough?.(file)) return { files: [file], doubtful: false }
      found.set(file.id, file)
    }
    pageToken = answer.nextPageToken
    firstPage ??= { size: found.size, last: !pageToken }
    if (pageToken && tokens.has(pageToken)) throw new IncompleteListing("Google Drive repeated the same page token. The list couldn't be completed.", "offline")
    if (pageToken) tokens.add(pageToken)
    if (pageToken) continue
    const doubtful = found.size === firstPage.size && (firstPage.last ? found.size > 0 : found.size >= 5)
    return { files: [...found.values()].filter((file) => !file.trashed), doubtful }
  }
  throw new IncompleteListing("There is too much in this Google Drive folder to list.")
}

/** Every ordinary file directly in one folder, by title. Follows Google's short pages to the end. */
export async function children(google, folderId, signal) {
  let remaining = 6
  const bounded = async (...args) => {
    if (remaining-- <= 0) throw new IncompleteListing("The folder has too many pages for a shared lookup.")
    const answer = await google(...args)
    if (!Array.isArray(answer?.files) || answer.incompleteSearch) throw new IncompleteListing("Google Drive returned an incomplete listing.")
    return answer
  }
  const files = await searchAll(bounded, `parentId = ${quote(folderId)} and mimeType != ${quote(folderType)}`, signal)
    .catch((error) => { if (!(error instanceof IncompleteListing)) throw error })
  if (!files) return undefined
  const names = new Map()
  for (const file of files) if (file.mimeType !== folderType && typeof file.title === "string" && !names.has(file.title)) names.set(file.title, file.id)
  return names
}

/** The main folder, or one conversation's, can't be used any more. */
export class LostFolder extends DriveError {
  constructor(owner, name, inTrash, candidates) {
    super(`The Drive folder "${name}" ${inTrash ? "is in the trash" : "was deleted or can't be opened any more"}.`, "lost")
    Object.assign(this, { owner, name, inTrash, candidates })
  }
}

// Two conversations saving at once must not make the same folder twice.
const inTurn = (work) => (shared.turn = shared.turn.then(work, work))

const main = "main"
const key = (owner) => `folder/${owner}`

/** `owner` is "main", or the ID of the conversation at the top of a project or channel. */
export function folders({ storage, google, avoid }) {
  const plain = (title) => String(title).normalize("NFC").trim().toLowerCase()
  const closed = new Set(avoid.map(plain))
  const allowed = (folder) => !closed.has(plain(folder.title))

  const search = async (query, signal, enough) => (await searchAll(google, `${query} and ${isFolder}`, signal, undefined, enough)).filter(allowed)
  const metadata = async (id, signal, drain) => {
    if (!drain) {
      const item = await google("get_file_metadata", { fileId: id, excludeContentSnippets: true }, signal)
      if (!item?.id) throw new DriveError("Google Drive gave an answer that can't be read.", "offline")
      return item
    }
    let pending = drain.meta.get(id)
    if (!pending) {
      pending = google("get_file_metadata", { fileId: id, excludeContentSnippets: true }, signal).then((item) => {
        if (!item?.id) throw new DriveError("Google Drive gave an answer that can't be read.", "offline")
        return item
      })
      drain.meta.set(id, pending)
      pending.catch((error) => { if (error.kind !== "missing") drain.meta.delete(id) })
    }
    return pending
  }
  const read = async (id, signal, drain) => {
    const folder = await metadata(id, signal, drain)
    if (folder.mimeType !== folderType) throw new DriveError("This isn't a folder.")
    if (!allowed(folder)) throw new DriveError(`"${folder.title}" isn't for conversations. Choose another folder.`, "closed")
    return folder
  }
  /** Stops anything that is off limits, or inside a folder that is. */
  const permitItem = async (item, signal, drain) => {
    const visited = []
    const verify = () => { for (const id of visited) drain?.verified?.add(id) }
    for (let depth = 0; depth < 100; depth++) {
      if (!allowed(item)) throw new DriveError(`"${item.title}" in Google Drive is off limits to conversations, with everything in it.`, "closed")
      visited.push(item.id)
      if (!item.parentId || item.parentId === "root" || drain?.verified?.has(item.parentId)) return verify()
      // A folder above that the owner can't open isn't one of theirs. Don't cache an incomplete check.
      item = await metadata(item.parentId, signal, drain).catch((error) => { if (error.kind !== "missing") throw error })
      if (!item) return
    }
    throw new DriveError("This is too deep inside Google Drive's folders.")
  }
  const permit = async (id, signal, drain) => {
    if (id === "root") return
    const item = await metadata(id, signal, drain)
    await permitItem(item, signal, drain)
    return item
  }
  const make = async (title, parentId, signal) => {
    if (!allowed({ title })) throw new DriveError(`"${title}" isn't for conversations. Choose another name.`)
    const folder = await google("create_file", { title, parentId, contentMimeType: folderType }, signal)
    if (!folder.id) throw new DriveError("Google Drive didn't confirm the new folder.")
    return { title, parentId, ...folder }
  }
  const keep = async (owner, folder) => {
    const entry = brief(folder)
    await storage.set(key(owner), entry)
    return entry
  }

  const keepChoice = async (owner, folder) => {
    const kept = await keep(owner, folder)
    // A running round must use the new destination for the files it has not started.
    const drain = shared.driveDrain
    drain?.folders?.delete(owner)
    drain?.meta?.delete(folder.id)
    drain?.verified?.delete(folder.id)
    return kept
  }

  /** The folder kept for this owner, with its current name. Undefined when there is none yet. */
  const current = async (owner, signal, drain) => {
    const saved = await storage.get(key(owner))
    if (!saved) return undefined
    let folder
    try {
      folder = await read(saved.id, signal, drain)
    } catch (error) {
      if (error.kind !== "missing") throw error
    }
    if (folder && !folder.trashed) {
      // A stored parent ID says nothing about where that parent is now. Verify the chain once in this drain.
      await permitItem(folder, signal, drain)
      return folder.title === saved.name && folder.parentId === saved.parentId ? saved : keep(owner, folder)
    }
    const alike = await search(`title = ${quote(saved.name)}`, signal)
    throw new LostFolder(owner, saved.name, Boolean(folder), alike.map(brief))
  }

  const taken = async (id) => {
    const page = await storage.scan({ prefix: key(""), limit: 1000 })
    return page.entries.some((entry) => entry.value.id === id)
  }

  const mainFolder = async (signal, drain) => await current(main, signal, drain) ?? await (async () => {
    const [found] = (await search(`title = 'Unbound' and parentId = 'root'`, signal)).filter((folder) => folder.title === "Unbound")
    const folder = await keep(main, found ?? await make("Unbound", "root", signal))
    drain?.verified?.add(folder.id)
    return folder
  })()

  /** A folder the app names: an ID, or "main" for the main folder, which is made if there is none yet. */
  const named = async (id, signal) => {
    if (id === main) return inTurn(() => mainFolder(signal))
    await permit(id, signal)
    return { id }
  }
  const insideBase = (parentId, title, signal, drain) => inTurn(async () => {
    const name = safeName(title)
    const found = (await search(`title = ${quote(name)} and parentId = ${quote(parentId)}`, signal, (folder) => folder.title === name && allowed(folder))).find((folder) => folder.title === name)
    const folder = brief(found ?? await make(name, parentId, signal))
    if (drain?.verified) {
      drain.verified.add(folder.id)
      if (folder.parentId && folder.parentId !== "root") drain.verified.add(folder.parentId)
    }
    return folder
  })
  const inside = (parentId, title, signal, drain) => {
    if (!drain) return insideBase(parentId, title, signal)
    const cacheKey = `${parentId}\u0000${safeName(title)}`
    let pending = drain.subfolders.get(cacheKey)
    if (!pending) {
      pending = insideBase(parentId, title, signal, drain)
      drain.subfolders.set(cacheKey, pending)
      pending.catch((error) => {
        if (!["missing", "busy", "offline"].includes(error.kind)) drain.subfolders.delete(cacheKey)
      })
    }
    return pending
  }
  const ofBase = (owner, title, signal, drain) => inTurn(async () => {
    const kept = await current(owner, signal, drain)
    if (kept) return kept
    const parent = await mainFolder(signal, drain)
    const name = safeName(title)
    const [found] = (await search(`title = ${quote(name)} and parentId = ${quote(parent.id)}`, signal)).filter((folder) => folder.title === name)
    // Two channels can have the same name, but never the same folder by accident.
    const folder = await keep(owner, found && !await taken(found.id) ? found : await make(found ? `${name} 2` : name, parent.id, signal))
    if (drain?.verified) {
      drain.verified.add(folder.id)
      if (parent.id) drain.verified.add(parent.id)
    }
    return folder
  })
  const of = (owner, title, signal, drain) => {
    if (!drain) return ofBase(owner, title, signal)
    let pending = drain.folders.get(owner)
    if (!pending) {
      pending = ofBase(owner, title, signal, drain)
      drain.folders.set(owner, pending)
      pending.catch((error) => { if (!(error instanceof LostFolder)) drain.folders.delete(owner) })
    }
    return pending
  }

  return {
    current,
    permit,
    permitItem,
    main: (signal, drain) => inTurn(() => mainFolder(signal, drain)),
    /** A conversation's folder, made inside the main one the first time. */
    of,
    /** A folder inside another, by name. */
    inside,
    makeIn: async (parent, title, signal) => inside((await named(parent, signal)).id, title, signal),
    choose: (owner, id, signal) => inTurn(async () => {
      await permit(id, signal)
      const folder = await read(id, signal)
      if (folder.trashed) throw new DriveError("This folder is in the trash. Restore it in Google Drive first.")
      return keepChoice(owner, folder)
    }),
    create: (owner, title, signal) => inTurn(async () => {
      const parent = owner === main ? { id: "root" } : await mainFolder(signal)
      return keepChoice(owner, await make(safeName(title), parent.id, signal))
    }),
    list: async (parent, signal) => {
      const at = await named(parent, signal)
      const inside = (await search(`parentId = ${quote(at.id)}`, signal)).map(brief)
      return { parent: at, folders: inside.sort((left, right) => left.name.localeCompare(right.name, undefined, { numeric: true })) }
    },
    /** Moves every conversation's folder into the main one. Returns how many moved. */
    gather: async (signal) => {
      const parent = await inTurn(() => mainFolder(signal))
      const { entries } = await storage.scan({ prefix: key(""), limit: 1000 })
      let moved = 0
      for (const { key: name, value } of entries) {
        if (name === key(main) || value.id === parent.id) continue
        try {
          const folder = await read(value.id, signal)
          if (folder.trashed || folder.parentId === parent.id) continue
          await permitItem(folder, signal)
        } catch (error) {
          // A folder that is gone, or inside one that is off limits, stays as it is.
          if (["missing", "closed"].includes(error.kind)) continue
          throw error
        }
        await google("update_file", { fileId: value.id, parentId: parent.id }, signal)
        moved++
      }
      return moved
    },
  }
}
