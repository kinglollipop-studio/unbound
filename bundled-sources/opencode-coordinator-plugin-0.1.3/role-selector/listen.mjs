// OpenCode runs one copy of this plugin per open folder and sends every event to each of them. With many folders open,
// that repeats the same work for every event, so only two copies listen. The second is there so that nothing is missed
// while the first one's folder closes.
const LISTENERS = 2;

/**
 * Calls `handle` for each event while this copy is one of the two that listen. When one of those closes, the copy that
 * has waited longest takes over, and `takeOver` picks up what the closed one was still waiting for.
 */
export function listen(ctx, name, types, handle, takeOver) {
  const shared = (globalThis[Symbol.for("unbound.listeners")] ??= new Map());
  const copies = shared.get(name) ?? new Set();
  shared.set(name, copies);
  const abort = new AbortController();
  const fill = () => {
    let listening = [...copies].filter((one) => one.listening).length;
    for (const one of copies) {
      if (listening >= LISTENERS) return;
      if (one.listening) continue;
      one.start();
      listening++;
    }
  };
  const leave = () => {
    abort.abort();
    if (copies.delete(copy)) fill();
  };
  const copy = {
    listening: false,
    start() {
      copy.listening = true;
      (async () => {
        for await (const event of ctx.event.subscribe({ types, signal: abort.signal })) {
          if (abort.signal.aborted) return;
          await handle(event);
        }
      })().catch((error) => abort.signal.aborted || console.error(`unbound ${name}:`, error?.message ?? error)).finally(leave);
      if (ready) takeOver?.();
    },
  };
  let ready = false;
  const first = ![...copies].some((candidate) => candidate.listening);
  copies.add(copy);
  fill();
  ready = true;
  return { first, get listening() { return copy.listening; }, stop: leave };
}