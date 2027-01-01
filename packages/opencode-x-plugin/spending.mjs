// What reading X costs, and the user's monthly limit. Amounts are whole tenths of a cent.
// Prices: https://docs.x.com/x-api/getting-started/pricing. X charges for each post or person it returns, once per UTC day.

export const price = { post: 5, person: 10, counts: 5, request: 10 }
/** A call that never reported back stops holding money after this long. */
const forgotten = 10 * 60_000

export const dollars = (amount) => `$${(amount / 1000).toFixed(2)}`

export class LimitReached extends Error {
  constructor(limit, since) {
    super(`The ${dollars(limit)} monthly limit for reading X doesn't allow this until next month. Only the user can raise it: call x_settings if they want to.`)
    this.since = since
  }
}

/** Everything X charges for in one of its answers. Without an ID, X charges for the request. */
export function charges(reply) {
  const found = []
  const add = (item) => {
    if (!item || typeof item !== "object") return
    if (item.id) found.push({ id: String(item.id), cost: item.username ? price.person : price.post })
    else if (!found.some((other) => !other.id)) found.push({ cost: price.request })
  }
  for (const item of [reply?.data ?? []].flat()) add(item)
  for (const item of [...reply?.includes?.users ?? [], ...reply?.includes?.tweets ?? [], ...reply?.includes?.posts ?? []]) add(item)
  return found
}

/** `saved` is what `save` was last given. */
export function ledger(saved, save, now = Date.now) {
  const state = { month: "", spent: 0, day: "", seen: [], ...saved }
  const held = new Map()
  let writing = Promise.resolve()

  const today = () => {
    const day = new Date(now()).toISOString().slice(0, 10)
    if (state.month !== day.slice(0, 7)) { Object.assign(state, { month: day.slice(0, 7), spent: 0 }); delete state.reached }
    if (state.day !== day) Object.assign(state, { day, seen: [] })
    for (const [key, { at }] of held) if (now() - at > forgotten) held.delete(key)
  }
  const open = () => [...held.values()].reduce((sum, item) => sum + item.most, 0)
  /** What is set aside is saved as spent, so a restart in the middle of a call can't forget it. */
  const store = () => writing = writing.catch(() => {}).then(() => save(structuredClone({ ...state, spent: state.spent + open() })))

  return {
    /** Sets aside the most a call can cost, before it is made. */
    async hold(key, most, limit) {
      today()
      if (state.spent + open() + most > limit) {
        if (!state.reached) { state.reached = new Date(now()).toISOString(); await store() }
        throw new LimitReached(limit, state.reached)
      }
      delete state.reached
      held.set(key, { most, at: now() })
      await store()
    },
    /** Counts what the call returned. Without a list, it cost all that was set aside. */
    async settle(key, items) {
      today()
      const most = held.get(key)?.most ?? 0
      held.delete(key)
      if (!items) state.spent += most
      const seen = new Set(state.seen)
      for (const { id, cost } of items ?? []) {
        if (id && seen.has(id)) continue
        if (id) seen.add(id)
        state.spent += cost
      }
      state.seen = [...seen]
      await store()
    },
    spent() { today(); return state.spent },
  }
}
