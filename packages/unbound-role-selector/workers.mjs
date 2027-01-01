const LIMIT = 200;
const NEXT_LIMIT = 400;
const firstPage = (parentID, limit) => ({ parentID, archived: false, order: "asc", limit });
export const SERVER_STARTED = Date.now() - process.uptime() * 1000;
const RECOVERY_GRACE = 2 * 60_000;

const openExecution = (task) => (task.time?.busy ?? 0) > (task.time?.idle ?? 0);
// Stock can discard a recovery claim without writing an idle record. A resumed
// execution gets a new busy time; give the recovery sweep a chance to start it.
export const workerCutOff = (task) => openExecution(task) && task.time.busy < SERVER_STARTED &&
  Date.now() >= SERVER_STARTED + RECOVERY_GRACE;
export const workerRunning = (task) => openExecution(task) && !workerCutOff(task);

/** Read direct, unarchived children, without opening child folders. Only the end of the cursor proves absence. */
export async function* childPages(ctx, parentID) {
  const seen = new Set();
  for (let cursor; ;) {
    // Stock pages by time.updated. An updated worker moves ahead of an oldest-first cursor,
    // instead of disappearing behind it while another page is being read.
    const page = await ctx.session.list(cursor ? { cursor, limit: NEXT_LIMIT } : firstPage(parentID, LIMIT));
    if (!Array.isArray(page?.data)) throw new Error("Invalid worker list page");
    const next = page.cursor?.next ?? undefined;
    if (next !== undefined && (typeof next !== "string" || !next || seen.has(next)))
      throw new Error("Invalid or repeated worker list cursor");
    yield { data: page.data, complete: !next };
    if (!next) return;
    seen.add(next);
    cursor = next;
  }
}

/** Confirm a paged negative from one scoped database read, not from rows sampled at different times. */
export async function confirmChildRows(ctx, parentID, pages, count) {
  if (pages <= 1 && count < LIMIT) return;
  // Stock filters before applying its limit. One extra slot proves the rows fit even
  // though stock also emits a cursor for a short page. A start can change time.busy
  // without moving the worker's cursor, so re-read the rows together.
  const limit = count + 1;
  const { data } = await ctx.session.list(firstPage(parentID, limit));
  if (!Array.isArray(data) || data.length >= limit) throw new Error("Worker list changed during the check");
  return data;
}

/** A positive match can stop early. A partial scan never returns false. */
export async function hasChild(ctx, parentID, predicate) {
  let pages = 0, count = 0;
  for await (const { data } of childPages(ctx, parentID)) {
    if (data.some(predicate)) return true;
    if (data.length) pages++;
    count += data.length;
  }
  return (await confirmChildRows(ctx, parentID, pages, count))?.some(predicate) ?? false;
}
