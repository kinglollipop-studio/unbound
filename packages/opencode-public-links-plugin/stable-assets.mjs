import {
  MAX_STABLE_BUNDLE_BYTES, MAX_STABLE_FILE_BYTES, MAX_STABLE_FILES, STABLE_CHUNK_BYTES, stableHosts,
} from "./stable-hosts.mjs"

const maxStoredBytes = 256 * 1024 * 1024
const maxStoredFiles = 16_000
const maxPathBytes = 1024
const mimeToken = "[!#$%&'*+.^_`|~0-9A-Za-z-]+"
const mimeType = new RegExp(`^${mimeToken}/${mimeToken}(?:;[ ]*${mimeToken}=(?:${mimeToken}|"[ -!#-\\[\\]-~]*"))*$`)
const maxBase64 = Math.ceil(STABLE_CHUNK_BYTES / 3) * 4
const encoder = new TextEncoder()

export const stableID = (value) => typeof value === "string" &&
  /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(value)

const validPath = (path) => {
  if (typeof path !== "string" || !path || path.length > maxPathBytes || !path.isWellFormed() ||
      /[\\\x00-\x1f\x7f]/.test(path) || encoder.encode(path).length > maxPathBytes) return false
  const parts = path.split("/")
  return !parts[0].startsWith("__unbound") && parts[0] !== "0-unbound-copy.json" &&
    parts.every((part) => part && part !== "." && part !== "..")
}

const validType = (value) => typeof value === "string" && value.length <= 160 &&
  /^[\x20-\x7e]+$/.test(value) && mimeType.test(value)

function decodeChunk(base64, size) {
  if (typeof base64 !== "string" || base64.length > maxBase64 || base64.length !== Math.ceil(size / 3) * 4) return
  try {
    const bytes = Uint8Array.fromBase64(base64, { lastChunkHandling: "strict" })
    return bytes.byteLength === size ? bytes.buffer : undefined
  } catch { return undefined }
}

export class StableAssets {
  constructor(sql, domain) {
    this.sql = sql
    this.domain = domain
    sql.exec(`
      CREATE INDEX IF NOT EXISTS links_by_generation ON links(generation);
      CREATE INDEX IF NOT EXISTS releases_by_id ON release_attempts(release);
      CREATE TABLE IF NOT EXISTS stable_manifests (
        release TEXT PRIMARY KEY, publication TEXT NOT NULL, generation TEXT NOT NULL, entry TEXT NOT NULL,
        bytes INTEGER NOT NULL, file_count INTEGER NOT NULL, sealed INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS stable_by_publication ON stable_manifests(publication,generation);
      CREATE TABLE IF NOT EXISTS stable_files (
        release TEXT NOT NULL, path TEXT NOT NULL, type TEXT NOT NULL, size INTEGER NOT NULL,
        PRIMARY KEY(release,path)
      );
      CREATE TABLE IF NOT EXISTS stable_chunks (
        release TEXT NOT NULL, path TEXT NOT NULL, part INTEGER NOT NULL, bytes BLOB NOT NULL,
        PRIMARY KEY(release,path,part)
      );
      CREATE TABLE IF NOT EXISTS stable_cleanup (
        release TEXT PRIMARY KEY, publication TEXT NOT NULL, generation TEXT NOT NULL
      );
    `)
  }

  first(query, ...bindings) {
    return this.sql.exec(query, ...bindings).toArray()[0]
  }

  hosts(generation, release) {
    try { return stableHosts(this.domain, generation, release) } catch { return undefined }
  }

  matchesHosts({ generation, release, shell, content }) {
    const expected = this.hosts(generation, release)
    return !!expected && shell === expected.shell && content === expected.content
  }

  manifest({ publicationID, generation, release }) {
    return this.first("SELECT * FROM stable_manifests WHERE release=? AND publication=? AND generation=?",
      release, publicationID, generation)
  }

  stage({ publicationID, generation, release, entry, files }) {
    if (!validPath(entry) || !Array.isArray(files) || !files.length) return 400
    if (files.length > MAX_STABLE_FILES) return 413
    const paths = new Set()
    let bytes = 0
    for (const file of files) {
      if (!file || !validPath(file.path) || !validType(file.type) || !Number.isSafeInteger(file.size) ||
          file.size < 0 || paths.has(file.path)) return 400
      if (file.size > MAX_STABLE_FILE_BYTES) return 413
      bytes += file.size
      paths.add(file.path)
    }
    if (bytes > MAX_STABLE_BUNDLE_BYTES) return 413
    if (!paths.has(entry)) return 400
    const existing = this.manifest({ publicationID, generation, release })
    if (existing) {
      if (existing.entry !== entry || existing.file_count !== files.length) return 409
      const stored = new Map(this.sql.exec("SELECT path,type,size FROM stable_files WHERE release=?", release)
        .toArray().map((file) => [file.path, file]))
      return files.every(({ path, type, size }) => {
        const file = stored.get(path)
        return file?.type === type && file.size === size
      }) ? 200 : 409
    }
    // Charge staged releases at their declared size, and count empty files too.
    // A closed release still occupies its reservation until its cleanup has run.
    const budget = this.first("SELECT coalesce(sum(bytes),0) AS bytes, coalesce(sum(file_count),0) AS files FROM stable_manifests")
    if (budget.bytes + bytes > maxStoredBytes || budget.files + files.length > maxStoredFiles) return 507
    this.sql.exec("INSERT INTO stable_manifests(release,publication,generation,entry,bytes,file_count) VALUES(?,?,?,?,?,?)",
      release, publicationID, generation, entry, bytes, files.length)
    for (const { path, type, size } of files)
      this.sql.exec("INSERT INTO stable_files(release,path,type,size) VALUES(?,?,?,?)", release, path, type, size)
    return 200
  }

  stageChunk(body) {
    const { release, path, index, base64 } = body
    if (!validPath(path) || !Number.isSafeInteger(index) || index < 0) return 400
    if (!this.manifest(body)) return 409
    const file = this.first("SELECT size FROM stable_files WHERE release=? AND path=?", release, path)
    if (!file || index >= Math.ceil(file.size / STABLE_CHUNK_BYTES)) return 400
    const bytes = decodeChunk(base64, Math.min(STABLE_CHUNK_BYTES, file.size - index * STABLE_CHUNK_BYTES))
    if (!bytes) return 400
    const existing = this.first("SELECT bytes=? AS matches FROM stable_chunks WHERE release=? AND path=? AND part=?",
      bytes, release, path, index)
    if (existing) return existing.matches ? 200 : 409
    this.sql.exec("INSERT INTO stable_chunks(release,path,part,bytes) VALUES(?,?,?,?)", release, path, index, bytes)
    return 200
  }

  seal(body) {
    const { release, entry } = body
    if (this.manifest(body)?.entry !== entry || !validPath(entry)) return false
    // Index and length were checked on every write. With unique chunk indexes, the count proves there are no gaps.
    const incomplete = this.first(`SELECT 1 FROM stable_files f WHERE f.release=? AND
      (SELECT count(*) FROM stable_chunks c WHERE c.release=f.release AND c.path=f.path) !=
      CAST((f.size + ? - 1) / ? AS INTEGER) LIMIT 1`, release, STABLE_CHUNK_BYTES, STABLE_CHUNK_BYTES)
    if (incomplete) return false
    this.sql.exec("UPDATE stable_manifests SET sealed=1 WHERE release=?", release)
    return true
  }

  purge(body, row) {
    if (row && (row.generation !== body.generation ||
        (row.state !== "stopped" && (row.release === body.release || row.update_release === body.release)))) return 409
    if (this.manifest(body)) this.#remove(body.release)
    return 200
  }

  hasQueuedCleanup() {
    return !!this.first("SELECT 1 FROM stable_cleanup LIMIT 1")
  }

  enqueueStopped(publication, generation) {
    this.sql.exec(`INSERT OR IGNORE INTO stable_cleanup(release,publication,generation)
      SELECT release,publication,generation FROM stable_manifests WHERE publication=? AND generation=?`, publication, generation)
    return this.hasQueuedCleanup()
  }

  cleanBatch() {
    const next = this.first("SELECT release,publication,generation FROM stable_cleanup ORDER BY rowid LIMIT 1")
    if (!next) return false
    const { release, publication, generation } = next
    const stillStopped = this.first("SELECT 1 FROM links WHERE publication=? AND generation=? AND state='stopped'",
      publication, generation)
    if (stillStopped) {
      // At most 8 MiB of BLOBs per alarm; the manifest keeps its full reservation until cleanup finishes.
      this.sql.exec(`DELETE FROM stable_chunks WHERE rowid IN
        (SELECT rowid FROM stable_chunks WHERE release=? LIMIT 16)`, release)
      if (this.first("SELECT 1 FROM stable_chunks WHERE release=? LIMIT 1", release)) return true
      this.#remove(release)
    } else this.sql.exec("DELETE FROM stable_cleanup WHERE release=?", release)
    return this.hasQueuedCleanup()
  }

  #remove(release) {
    this.sql.exec("DELETE FROM stable_chunks WHERE release=?", release)
    this.sql.exec("DELETE FROM stable_files WHERE release=?", release)
    this.sql.exec("DELETE FROM stable_manifests WHERE release=?", release)
    this.sql.exec("DELETE FROM stable_cleanup WHERE release=?", release)
  }

  active(role, id) {
    if (!stableID(id)) return null
    const indexedColumn = role === "shell" ? "l.generation" : role === "content" ? "m.release" : null
    if (!indexedColumn) return null
    const row = this.first(`SELECT l.* FROM stable_manifests m JOIN links l
      ON l.publication=m.publication AND l.generation=m.generation AND l.release=m.release AND l.entry=m.entry
      WHERE ${indexedColumn}=? AND l.state='active' AND m.sealed=1`, id)
    if (!row) return null
    const hosts = this.hosts(row.generation, row.release)
    if (!hosts || hosts.content !== row.content) return null
    return {
      artifactID: row.artifact, publicationID: row.publication, generation: row.generation,
      release: row.release, entry: row.entry, allowComments: row.enabled === 1, content: row.content, shell: hosts.shell,
    }
  }

  asset(release, path, head) {
    if (!validPath(path) || !this.active("content", release)) return null
    const file = this.first("SELECT type,size FROM stable_files WHERE release=? AND path=?", release, path)
    if (!file) return null
    const headers = { "Content-Type": file.type, "Content-Length": String(file.size) }
    if (head) return new Response(null, { headers })
    // Read one bounded file synchronously with the gate, not later from an async stream after an update or stop.
    const body = new Uint8Array(file.size)
    let offset = 0
    for (const { bytes } of this.sql.exec("SELECT bytes FROM stable_chunks WHERE release=? AND path=? ORDER BY part", release, path)) {
      body.set(new Uint8Array(bytes), offset)
      offset += bytes.byteLength
    }
    if (offset !== file.size) return null
    return new Response(body, { headers })
  }
}
