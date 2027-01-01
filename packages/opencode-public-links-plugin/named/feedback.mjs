import { isUUID } from "./http-boundary.mjs"

export function feedbackCursor(value) {
  if (typeof value !== "string" || !/^(0|[1-9][0-9]{0,15})$/.test(value)) return -1
  const n = Number(value)
  return Number.isSafeInteger(n) ? n : -1
}

export class NamedFeedback {
  #sql
  #tx

  constructor(sql, transactionSync) {
    this.#sql = sql
    this.#tx = transactionSync
    transactionSync(() => {
      sql(`CREATE TABLE IF NOT EXISTS named_comment_events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, comment_seq INTEGER NOT NULL,
        kind TEXT NOT NULL CHECK(kind IN ('created','status'))
      )`)
      sql("CREATE TABLE IF NOT EXISTS named_feedback_checkpoint (slot INTEGER PRIMARY KEY, seq INTEGER NOT NULL)")
      sql("CREATE TABLE IF NOT EXISTS named_feedback_claims (seq INTEGER PRIMARY KEY)")
      sql("CREATE TABLE IF NOT EXISTS named_feedback_throttle (bucket TEXT PRIMARY KEY, until_time INTEGER NOT NULL)")
      const oldComments = sql("PRAGMA table_info(comments)")
      if (!oldComments.some(({ name }) => name === "state")) {
        sql("ALTER TABLE comments ADD COLUMN state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open','done'))")
        // The schema upgrade and ordered backfill commit together. Legacy
        // entries already have a stable local row number, release and entry.
        sql("INSERT INTO named_comment_events(comment_seq,kind) SELECT seq,'created' FROM comments ORDER BY seq")
      }
      if (!oldComments.some(({ name }) => name === "publish_version"))
        sql("ALTER TABLE comments ADD COLUMN publish_version INTEGER")
      if (!sql("PRAGMA table_info(used_releases)").some(({ name }) => name === "publish_version"))
        sql("ALTER TABLE used_releases ADD COLUMN publish_version INTEGER")
    })
  }

  // Call in the same transaction as the corresponding comment write.
  append(comment, kind) {
    this.#sql("INSERT INTO named_comment_events(comment_seq,kind) VALUES (?,?)", comment, kind)
  }

  #checkpoint() {
    return this.#sql("SELECT seq FROM named_feedback_checkpoint WHERE slot=1")[0]?.seq ?? 0
  }

  feed(cursor) {
    const after = cursor === undefined ? this.#checkpoint() : feedbackCursor(cursor)
    if (after < 0) return { status: 400 }
    const rows = this.#sql(`SELECT e.seq,e.kind,c.seq AS comment_seq,c.share_id,c.generation,c.release
      FROM named_comment_events e JOIN comments c ON c.seq=e.comment_seq
      WHERE e.seq > ? ORDER BY e.seq LIMIT 100`, after)
    return { status: 200, after: String(after), events: rows.map((row) => ({
      id: String(row.seq), kind: row.kind, commentID: String(row.comment_seq), shareID: row.share_id,
      generation: row.generation, release: row.release,
    })) }
  }

  ack(data) {
    const id = feedbackCursor(data?.id)
    if (id <= 0) return { status: 400 }
    return this.#tx(() => {
      if (!this.#sql("SELECT 1 FROM named_comment_events WHERE seq=?", id)[0]) return { status: 404 }
      this.#sql(`INSERT INTO named_feedback_checkpoint VALUES(1,?)
        ON CONFLICT(slot) DO UPDATE SET seq=max(seq,excluded.seq)`, id)
      return { status: 200, after: String(this.#checkpoint()) }
    })
  }

  claim(data) {
    const id = feedbackCursor(data?.id), { release, bucket } = data ?? {}
    if (id <= 0 || !isUUID(release) || typeof bucket !== "string" || !/^[a-f0-9]{64}$/.test(bucket)) return { status: 400 }
    return this.#tx(() => {
      const event = this.#sql(`SELECT e.kind,c.release,r.deleted FROM named_comment_events e
        JOIN comments c ON c.seq=e.comment_seq LEFT JOIN guest_comment_receipts r ON r.comment=c.seq
        WHERE e.seq=?`, id)[0]
      if (!event) return { status: 404 }
      if (event.kind !== "created" || event.release !== release) return { status: 400 }
      if (this.#sql("SELECT 1 FROM named_feedback_claims WHERE seq=?", id)[0]) return { status: 200, claimed: false }
      // Like public feedback, no retry releases a claim, even if the push
      // outcome is uncertain or the two-minute channel bucket throttles it.
      this.#sql("INSERT INTO named_feedback_claims VALUES(?)", id)
      if (event.deleted) return { status: 200, claimed: false }
      const now = Date.now()
      this.#sql("DELETE FROM named_feedback_throttle WHERE until_time<=?", now)
      if (this.#sql("SELECT 1 FROM named_feedback_throttle WHERE bucket=?", bucket)[0]) return { status: 200, claimed: false }
      this.#sql("INSERT INTO named_feedback_throttle VALUES(?,?)", bucket, now + 120_000)
      return { status: 200, claimed: true }
    })
  }
}
