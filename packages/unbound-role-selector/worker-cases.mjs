// Stock issues a continuation for every nonempty page, including a short final page.
export function workerPagesFixture(rows) {
  const calls = [];
  return { calls, async list(query) {
    calls.push(query);
    const start = Number(query.cursor ?? 0);
    const data = rows().slice(start, start + query.limit);
    return { data, cursor: data.length ? { next: String(start + data.length) } : {} };
  } };
}
