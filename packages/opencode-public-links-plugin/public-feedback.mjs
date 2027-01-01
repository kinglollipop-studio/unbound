const wait = async (work) => {
  const signal = AbortSignal.timeout(12_000)
  return Promise.race([Promise.resolve().then(work), new Promise((_, reject) => {
    signal.addEventListener("abort", () => reject(signal.reason), { once: true })
  })])
}

export async function deliverQueuedFeedback(records, { claim, finish, resolve, feedbackWait = wait, now = Date.now }) {
  for (const { key, value } of records) {
    try {
      if (typeof value.queuedAt === "number" && now() - value.queuedAt > 7 * 86_400_000) {
        await finish(key)
        continue
      }
      const destination = await feedbackWait(() => resolve(value))
      if (!destination) { await finish(key); continue }
      await feedbackWait(destination.hint)
      // A durable claim is never removed by either overlapping runtime.
      if (destination.sessionID && await claim(value, destination.sessionID)) await feedbackWait(destination.send)
      await finish(key)
    } catch {
      // Other projects keep moving. The source comment remains available by RPC.
    }
  }
}

export async function storeOrderedFeedback({ after, events, enqueue, checkpoint }) {
  for (const { id, artifactID, publicationID, release } of events) {
    if (!/^[1-9]\d{0,14}$/.test(id) || !/^[a-f0-9-]{36}$/.test(release) || +id <= +after ||
        !/^art_[A-Za-z0-9_-]{1,64}$/.test(artifactID) || !/^art_[A-Za-z0-9_-]{1,64}$/.test(publicationID))
      throw new Error("Invalid ordered visitor feed")
    await enqueue({ id, artifactID, publicationID, release })
    await checkpoint(id)
    after = id
  }
}
