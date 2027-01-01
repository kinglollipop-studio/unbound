const maxSeats = 40
const leaseMs = 120_000
// Cloudflare documents a five-minute account API throttle window. This
// quarantine is a retry floor, not a provider guarantee about late writes.
// https://developers.cloudflare.com/fundamentals/api/reference/limits/
const policyRetryMs = 300_000
const maxSupersededPolicies = 32

export function canonicalEmail(input) {
  if (typeof input !== "string") return null
  const email = input.trim().toLowerCase()
  const [local, domain] = email.split("@")
  return email.length <= 254 && local?.length <= 64 &&
    /^[a-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[a-z0-9!#$%&'*+/=?^_`{|}~-]+)*$/.test(local) &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(domain ?? "") &&
    `${local}@${domain}` === email && !domain.endsWith(".invalid") ? email : null
}

export class RejectedWrite extends Error {}

const ordered = (emails) => JSON.stringify([...emails].sort())

// One ledger owns the whole dedicated policy and account's named-seat budget.
// A grant and its reservation must change in the same SQLite transaction.
export class SeatLedger {
  #sql
  #tx
  #running
  #manualInProgress = false

  constructor({ sql, transactionSync }) {
    this.#sql = sql
    this.#tx = transactionSync
    sql(`CREATE TABLE IF NOT EXISTS named_seats (
      email TEXT PRIMARY KEY NOT NULL, since INTEGER NOT NULL,
      policy INTEGER NOT NULL DEFAULT 0, cleanup INTEGER NOT NULL DEFAULT 0, dispatched TEXT
    )`)
    sql(`CREATE TABLE IF NOT EXISTS named_policy_write (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1), target TEXT NOT NULL
    )`)
    sql(`CREATE TABLE IF NOT EXISTS named_cleanup_cursor (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1), email TEXT NOT NULL
    )`)
    sql(`CREATE TABLE IF NOT EXISTS named_policy_confirmation (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1), target TEXT NOT NULL, observed_at INTEGER NOT NULL
    )`)
    sql(`CREATE TABLE IF NOT EXISTS named_policy_superseded (
      target TEXT PRIMARY KEY NOT NULL, possible INTEGER NOT NULL
    )`)
    // Freeing capacity does not revoke any Access login. Keep the last-grant
    // history independently of the counted row, including across restarts.
    sql("CREATE TABLE IF NOT EXISTS named_removed_addresses (email TEXT PRIMARY KEY NOT NULL)")
    sql("INSERT OR IGNORE INTO named_removed_addresses SELECT email FROM named_seats WHERE cleanup=1")
    const columns = sql("PRAGMA table_info(named_seats)").map(({ name }) => name)
    if (!columns.includes("removal_token")) sql("ALTER TABLE named_seats ADD COLUMN removal_token TEXT")
    if (!columns.includes("needs_removal")) sql("ALTER TABLE named_seats ADD COLUMN needs_removal INTEGER NOT NULL DEFAULT 0")
    const writeColumns = sql("PRAGMA table_info(named_policy_write)").map(({ name }) => name)
    if (!writeColumns.includes("dispatched_at"))
      sql("ALTER TABLE named_policy_write ADD COLUMN dispatched_at INTEGER")
    if (!writeColumns.includes("repaired_from"))
      sql("ALTER TABLE named_policy_write ADD COLUMN repaired_from TEXT")
    for (const email of this.#emails("cleanup = 1 AND removal_token IS NULL"))
      sql("UPDATE named_seats SET removal_token = ? WHERE email = ?", crypto.randomUUID(), email)
  }

  count() { return this.#sql("SELECT count(*) AS n FROM named_seats")[0].n }

  wasRemoved(email) {
    return this.#sql("SELECT 1 FROM named_removed_addresses WHERE email=?", email).length > 0
  }

  #row(email) {
    return this.#sql("SELECT * FROM named_seats WHERE email = ?", email)[0]
  }

  active(email) {
    const row = this.#row(email)
    if (row?.policy !== 1 || row.cleanup || row.needs_removal) return false
    const lease = this.#sql("SELECT target,observed_at FROM named_policy_confirmation")[0]
    if (!lease) return false
    const age = Date.now() - lease.observed_at
    return age >= 0 && age <= leaseMs && JSON.parse(lease.target).includes(email)
  }

  reserve(email) {
    if (!email || canonicalEmail(email) !== email) throw new TypeError("Invalid canonical recipient")
    const existing = this.#row(email)
    if (existing?.cleanup) {
      // A PATCH that was already dispatched must first be resolved by the
      // independent seat reviewer. Reusing this seat while it could land is unsafe.
      if (existing.dispatched !== null) return "pending-cleanup"
      this.#sql(`UPDATE named_seats SET cleanup=0, removal_token=NULL, needs_removal=1 WHERE email=?`, email)
      return "reused"
    }
    if (existing) return this.active(email) ? "active" : "pending"
    if (this.count() >= maxSeats) return "cap"
    this.#sql("INSERT INTO named_seats (email,since) VALUES (?,?)", email, Date.now())
    return "pending"
  }

  canReserveAll(emails) {
    let count = this.count()
    for (const email of new Set(emails)) {
      const row = this.#row(email)
      if (row?.cleanup && row.dispatched !== null) return "pending-cleanup"
      if (!row && ++count > maxSeats) return "cap"
    }
    return true
  }

  queueUnreferenced() {
    for (const email of this.#emails("cleanup = 0 AND NOT EXISTS (SELECT 1 FROM grants WHERE grants.email = named_seats.email)")) {
      this.#sql("INSERT OR IGNORE INTO named_removed_addresses VALUES (?)", email)
      this.#sql("UPDATE named_seats SET cleanup=1, removal_token=? WHERE email=?", crypto.randomUUID(), email)
    }
  }

  #emails(clause) {
    return this.#sql(`SELECT email FROM named_seats WHERE ${clause}`).map(({ email }) => email)
  }

  #confirmedPolicy() { return ordered(this.#emails("policy = 1")) }
  #desiredPolicy() { return ordered(this.#emails("cleanup = 0 AND needs_removal = 0")) }
  #journal() { return this.#sql("SELECT target,dispatched_at,repaired_from FROM named_policy_write")[0] }
  #invalidate() { this.#sql("DELETE FROM named_policy_confirmation") }
  #renew(target) { this.#sql("INSERT OR REPLACE INTO named_policy_confirmation VALUES (1,?,?)", target, Date.now()) }

  #knows(target) {
    return this.#sql("SELECT 1 FROM named_policy_superseded WHERE target=?", target).length > 0
  }

  #canRemember(target) {
    if (this.#knows(target)) return true
    return this.#sql("SELECT count(*) AS n FROM named_policy_superseded WHERE possible>0")[0].n < maxSupersededPolicies
  }

  #remember(target) {
    // Bound storage without assuming any time limit on a pending request.
    // Only evict a target whose potential late writes have been accounted for.
    if (!this.#knows(target) &&
        this.#sql("SELECT count(*) AS n FROM named_policy_superseded")[0].n >= maxSupersededPolicies)
      this.#sql(`DELETE FROM named_policy_superseded WHERE rowid=(
        SELECT rowid FROM named_policy_superseded WHERE possible=0 ORDER BY rowid LIMIT 1)`)
    this.#sql(`INSERT INTO named_policy_superseded VALUES (?,1)
      ON CONFLICT(target) DO UPDATE SET possible=possible+1`, target)
  }

  #resolveOne(target) {
    this.#sql("UPDATE named_policy_superseded SET possible=possible-1 WHERE target=? AND possible>0", target)
  }

  #atRisk() {
    return new Set(this.#sql("SELECT target FROM named_policy_superseded WHERE possible>0")
      .flatMap(({ target }) => JSON.parse(target)))
  }

  #acceptPolicy(target, repairedFrom, superseded) {
    this.#tx(() => {
      if (superseded) this.#remember(superseded)
      if (repairedFrom) this.#resolveOne(repairedFrom)
      this.#sql("UPDATE named_seats SET policy = 0 WHERE policy = 1")
      for (const email of JSON.parse(target)) this.#sql("UPDATE named_seats SET policy = 1 WHERE email = ?", email)
      this.#sql("UPDATE named_seats SET needs_removal=0 WHERE policy=0 AND needs_removal=1")
      this.#sql("DELETE FROM named_policy_write")
      this.#renew(target)
    })
  }

  wantsFollowUp() {
    return !this.#journal() && this.#sql("SELECT 1 FROM named_policy_confirmation").length > 0 &&
      this.#desiredPolicy() !== this.#confirmedPolicy()
  }

  async #policy(adapter) {
    const journal = this.#journal()
    const expected = this.#confirmedPolicy()
    const actual = ordered(await adapter.readPolicy())
    if (journal?.target === actual) {
      this.#acceptPolicy(actual, journal.repaired_from)
      return true
    }
    const isPrior = actual === expected
    const repairedFrom = !isPrior && this.#knows(actual) ? actual : null
    if (!isPrior && !repairedFrom) throw new Error("Dedicated policy differs from the last verified set")
    if (journal) {
      // Only this exact prior set can keep its lease while the write remains
      // uncertain. Do not change membership bits or clear a removal fence.
      if (isPrior) this.#renew(expected)
      else this.#invalidate()
      // Older journals had no timestamp. Start a full quarantine on first
      // observing the prior set instead of assuming the PUT was long ago.
      const now = Date.now()
      if (journal.dispatched_at === null)
        this.#sql("UPDATE named_policy_write SET dispatched_at=?", now)
      if (now - (journal.dispatched_at ?? now) < policyRetryMs || !this.#canRemember(journal.target)) return false
    }
    const desired = this.#desiredPolicy()
    if (desired !== actual) {
      this.#tx(() => {
        this.#invalidate()
        if (journal) this.#remember(journal.target)
        this.#sql("INSERT OR REPLACE INTO named_policy_write VALUES (1,?,?,?)", desired, Date.now(), repairedFrom)
      })
      try { await adapter.writePolicy(JSON.parse(desired), JSON.parse(actual)) }
      catch (err) {
        if (err instanceof RejectedWrite) {
          // A rejected retry says nothing about the earlier ambiguous PUT.
          this.#tx(() => {
            if (journal) {
              this.#resolveOne(journal.target)
              this.#sql("UPDATE named_policy_write SET target=?,repaired_from=?,dispatched_at=?", journal.target, journal.repaired_from, journal.dispatched_at)
            } else this.#sql("DELETE FROM named_policy_write")
          })
        }
        throw err
      }
      if (ordered(await adapter.readPolicy()) !== desired) throw new Error("Policy write not confirmed")
    }
    this.#acceptPolicy(desired, repairedFrom, desired === actual ? journal?.target : undefined)
    return true
  }

  pendingSeatReleases(bootstrapEmail) {
    const atRisk = this.#atRisk()
    const seats = this.#journal() ? [] : this.#sql(`SELECT email,removal_token AS token FROM named_seats
      WHERE cleanup=1 AND policy=0 AND dispatched IS NULL AND email<>?
      AND NOT EXISTS (SELECT 1 FROM grants WHERE grants.email=named_seats.email) ORDER BY email`, bootstrapEmail)
      .filter(({ email }) => !atRisk.has(email))
    return { status: 200, seats }
  }

  #held(email, token) {
    return !this.#atRisk().has(email) &&
      this.#sql(`SELECT 1 FROM named_seats WHERE email=? AND removal_token=? AND cleanup=1 AND policy=0
      AND dispatched IS NULL AND NOT EXISTS (SELECT 1 FROM grants WHERE grants.email=named_seats.email)`, email, token).length > 0
  }

  async releaseHeldSeat(adapter, email, token) {
    if (this.#running || this.#manualInProgress || this.#journal() || !this.#held(email, token)) return { status: 409 }
    this.#manualInProgress = true
    try {
      const expected = this.#confirmedPolicy()
      const actual = ordered(await adapter.readPolicy())
      if (actual !== expected) {
        this.#invalidate()
        return { status: 409 }
      }
      return this.#tx(() => {
        if (JSON.parse(actual).includes(email) || this.#journal() || !this.#held(email, token)) return { status: 409 }
        this.#sql("DELETE FROM named_seats WHERE email=? AND removal_token=?", email, token)
        return { status: 200, released: true }
      })
    } catch {
      this.#invalidate()
      return { status: 503 }
    } finally {
      this.#manualInProgress = false
    }
  }

  async #release(adapter, { email, since, dispatched, removal_token: token }) {
    let recorded
    try {
      const confirmed = await adapter.releaseSeat(email, {
        reservedAt: since,
        expected: this.#emails("policy = 1"),
        dispatchedSeat: dispatched,
        beforeWrite: (seat) => {
          if (!seat || !this.#held(email, token))
            throw new Error("Stale seat operation")
          this.#sql("UPDATE named_seats SET dispatched=? WHERE email=? AND removal_token=?", seat, email, token)
          recorded = seat
        },
      })
      if (confirmed === true) this.#sql(`DELETE FROM named_seats WHERE email=? AND removal_token=? AND policy=0
        AND cleanup=1 AND NOT EXISTS (SELECT 1 FROM grants WHERE grants.email=named_seats.email)`, email, token)
    } catch (err) {
      if (recorded && err instanceof RejectedWrite)
        this.#sql("UPDATE named_seats SET dispatched=NULL WHERE email=? AND removal_token=? AND dispatched=?", email, token, recorded)
      throw err
    }
  }

  reconcile(adapter) {
    if (this.#manualInProgress) return Promise.resolve()
    this.#running ??= this.#reconcile(adapter).finally(() => { this.#running = null })
    return this.#running
  }

  async #reconcile(adapter) {
    try {
      if (!await this.#policy(adapter)) return
      const cursor = this.#sql("SELECT email FROM named_cleanup_cursor")[0]?.email ?? ""
      const atRisk = this.#atRisk()
      const candidates = this.#sql("SELECT * FROM named_seats WHERE cleanup=1 AND policy=0 ORDER BY email")
        .filter(({ email }) => !atRisk.has(email))
      const row = candidates.find(({ email }) => email > cursor) ?? candidates[0]
      // Bound external I/O per alarm; one ambiguous seat must not starve others.
      if (row) {
        this.#sql("INSERT OR REPLACE INTO named_cleanup_cursor VALUES (1,?)", row.email)
        await this.#release(adapter, row)
      }
    } catch {
      // A failed or ambiguous read/write cannot establish a fresh confirmation.
      this.#invalidate()
    }
  }
}
