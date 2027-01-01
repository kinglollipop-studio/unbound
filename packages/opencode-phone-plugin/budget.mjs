import { constants } from "node:fs"
import { lstat, mkdir, open, realpath, rename } from "node:fs/promises"
import { join } from "node:path"

const DAY = 24 * 60 * 60_000
const MAX_CALL_MINUTES = 60
const MAX_DAILY_MINUTES = DAY / 60_000
const PIN_WINDOW = 15 * 60_000
const PIN_FAILURE_LIMIT = 3
const utcDayStart = (time) => Math.floor(time / DAY) * DAY
const timestamp = (time) => Number.isSafeInteger(time) && time >= 0 && time <= Number.MAX_SAFE_INTEGER - DAY

function validateMinutes(name, minutes, max) {
  if (!Number.isInteger(minutes) || minutes < 1 || minutes > max) {
    throw new RangeError(`${name} must be an integer from 1 to ${max}`)
  }
}

// The gateway runs as one service process. Serialize reads and writes even when a
// listener is rebuilt in the same process. This is not a cross-process file lock.
let pending = Promise.resolve()
const failedWrites = new Set()

function privateDirectory(info) {
  return info.isDirectory() && info.uid === process.getuid() && (info.mode & 0o777) === 0o700
}

async function syncDirectory(directory) {
  const handle = await open(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW)
  try { await handle.sync() } finally { await handle.close() }
}

async function readState(path) {
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  try {
    const info = await file.stat()
    if (!info.isFile() || info.uid !== process.getuid() || (info.mode & 0o777) !== 0o600 || info.size > 1024) {
      throw new Error("Invalid voice budget file")
    }
    const state = JSON.parse(await file.readFile("utf8"))
    if (!validState(state)) throw new Error("Invalid voice budget state")
    return state
  } finally { await file.close() }
}

function validState(state) {
  if (!state || typeof state !== "object" || Object.keys(state).length !== 5) return false
  const { dayStart, usedSeconds, failures, lockedUntil, updatedAt } = state
  // The counter can legitimately exceed the current limit after a settings change.
  return timestamp(updatedAt) && dayStart === utcDayStart(updatedAt) &&
    Number.isInteger(usedSeconds) && usedSeconds >= 0 && usedSeconds <= DAY / 1000 &&
    Array.isArray(failures) && failures.length < PIN_FAILURE_LIMIT &&
    failures.every((at, i) => timestamp(at) && at <= updatedAt && updatedAt - at < PIN_WINDOW &&
      (i === 0 || at >= failures[i - 1])) &&
    // Settling a call can update the state after the lock began.
    (lockedUntil === 0 || (failures.length === 0 && lockedUntil > updatedAt && lockedUntil <= updatedAt + PIN_WINDOW))
}

async function pathExists(path) {
  try { await lstat(path); return true } catch (error) {
    if (error.code !== "ENOENT") throw error
    return false
  }
}

async function writeState(directory, path, staging, state) {
  const file = await open(staging, "wx", 0o600)
  try {
    await file.writeFile(JSON.stringify(state) + "\n")
    await file.sync()
  } finally { await file.close() }
  await rename(staging, path)
  await syncDirectory(directory)
}

function addFailure(state, at) {
  state.failures.push(at)
  if (state.failures.length === PIN_FAILURE_LIMIT) {
    state.failures = []
    state.lockedUntil = at + PIN_WINDOW
  }
}

// Use an existing private local directory. Never recreate the state of an
// initialized store if the file is missing, or guess what an interrupted write meant.
export function createVoiceBudget({ directory, now = Date.now, callMinutes = 20, dailyMinutes = 60 } = {}) {
  validateMinutes("callMinutes", callMinutes, MAX_CALL_MINUTES)
  validateMinutes("dailyMinutes", dailyMinutes, MAX_DAILY_MINUTES)
  if (dailyMinutes < callMinutes) throw new RangeError("dailyMinutes must be at least callMinutes")
  const callSeconds = callMinutes * 60
  const dailySeconds = dailyMinutes * 60

  function operate(deny, action) {
    const result = pending.then(async () => {
      try {
        const at = now()
        if (!timestamp(at) || typeof directory !== "string" || !directory ||
          !privateDirectory(await lstat(directory))) return deny
        const root = await realpath(directory)
        if (failedWrites.has(root)) return deny

        const store = join(root, ".voice-budget")
        let fresh = false
        try {
          await mkdir(store, { mode: 0o700 })
          fresh = true
          await syncDirectory(root)
        } catch (error) {
          if (error.code !== "EEXIST") throw error
        }
        if (!privateDirectory(await lstat(store))) return deny

        const path = join(store, "state.json")
        const staging = join(store, "pending.json")
        if (await pathExists(staging)) return deny

        const dayStart = utcDayStart(at)
        const state = fresh
          ? { dayStart, usedSeconds: 0, failures: [], lockedUntil: 0, updatedAt: at }
          : await readState(path)
        if (at < state.updatedAt) return deny
        if (state.dayStart !== dayStart) {
          state.dayStart = dayStart
          state.usedSeconds = 0
        }
        state.failures = state.failures.filter((failure) => at - failure < PIN_WINDOW)
        if (at >= state.lockedUntil) state.lockedUntil = 0

        const [value, dirty] = action(state, at)
        if (fresh || dirty) {
          state.updatedAt = at
          try { await writeState(store, path, staging, state) } catch (error) {
            // With no durable write we may have lost a failure. Do not resume
            // automatically if storage starts working again in this process.
            failedWrites.add(root)
            throw error
          }
        }
        return value
      } catch {
        return deny
      }
    })
    pending = result.then(() => {})
    return result
  }

  return {
    // Reserve before minting. Start the gateway's cutoff clock before awaiting this
    // operation; neither storage latency nor mint latency may extend the grant.
    tryReserve: ({ skipPin } = {}) => operate(0, (state, at) => {
      if ((state.lockedUntil && skipPin !== true) || state.usedSeconds >= dailySeconds) return [0, false]
      const secondsUntilMidnight = Math.floor((state.dayStart + DAY - at) / 1000)
      const seconds = Math.min(callSeconds, dailySeconds - state.usedSeconds, secondsUntilMidnight)
      state.usedSeconds += seconds
      return [seconds, seconds > 0]
    }),
    // Return the unused part of one finished reservation. Time counts from just
    // before the reservation, rounded up to whole minutes like the carrier's bill.
    // The caller settles each reservation once; an unsettled one stays charged.
    settle: (seconds, startedAt) => operate(false, (state, at) => {
      if (!timestamp(startedAt) || startedAt > at || !Number.isInteger(seconds) || seconds < 1) return [false, false]
      // Midnight already cleared a reservation made on an earlier day.
      if (utcDayStart(startedAt) !== state.dayStart) return [true, false]
      const spent = Math.max(1, Math.ceil((at - startedAt) / 60_000)) * 60
      const unused = Math.min(Math.max(0, seconds - spent), state.usedSeconds)
      state.usedSeconds -= unused
      return [true, unused > 0]
    }),
    allowPin: () => operate(false, (state) => [!state.lockedUntil, false]),
    recordPinFailure: () => operate(false, (state, at) => {
      if (state.lockedUntil) return [true, false]
      addFailure(state, at)
      return [true, true]
    }),
    // Pass only the outcome of comparing the digits, never the PIN. Checking
    // the lock and counting a wrong result must be a single queued operation.
    checkPin: (matches) => operate(false, (state, at) => {
      if (state.lockedUntil) return [false, false]
      if (matches === true) return [true, false]
      if (matches !== false) return [false, false]
      addFailure(state, at)
      return [false, true]
    }),
  }
}
