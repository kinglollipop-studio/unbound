import { inLocation } from "./public-owner.mjs"
import { proveNativeRelease, releaseEntry } from "./publish-intent.mjs"
import { guardedScript } from "./domain.ts"
import { stableHosts } from "./stable-hosts.mjs"
import { hasStableResource, stableBundle, stableResource, stageStableFiles, verifyStableResource, verifyTransport } from "./stable-publisher.mjs"

export const pendingKey = "public-pending:"
export const linkKey = (namespace, release) => `${namespace}destination:${release}`
export const releaseReceiptKey = (namespace, release) => `${namespace}receipt:${release}`
const timeout = () => ({ signal: AbortSignal.timeout(20_000), gateStopped: true })

async function journalSnapshots(storage, hint) {
  const { journalPrefix, guard, scope } = hint
  if (!journalPrefix) throw new Error("Publication recovery needs an immutable journal")
  const page = await storage.scan({ prefix: journalPrefix + ":", limit: 16 })
  const entries = page.entries.filter(({ value }) => value?.journalPrefix === journalPrefix &&
    value.scope === scope && value.guard?.artifactID === guard.artifactID &&
    value.guard.publicationID === guard.publicationID && value.guard.generation === guard.generation &&
    value.guard.release === guard.release)
  entries.sort((a, b) => a.value.sequence - b.value.sequence)
  const latest = entries.at(-1)?.value
  if (!latest) return
  return { keys: entries.map(({ key }) => key),
    latest: { ...latest, resource: Object.assign({}, ...entries.map(({ value }) => value.resource)) } }
}

async function finishJournal(storage, batch) {
  // A route callback never rewrites a key. Any snapshot written after this
  // batch was read remains available to the next pass, including across reloads.
  for (const key of batch?.keys ?? []) await storage.remove(key)
}

export function guardedPublisher(base, { authority, native, scope, domain, controlWorker, storage, review, namespace = "", stable = false, wake = () => {} }) {
  const head = ({ script, route, contentRoute }) => ({ ...(script ? { script } : {}), ...(route ? { route } : {}),
    ...(contentRoute ? { contentRoute } : {}) })
  const staged = (release) => releaseReceiptKey(namespace, release)
  function verify(id, resource, guard) {
    if (guard) verifyTransport(stable, domain, guard)
    if (stable && guard) return verifyStableResource(id, resource, guard)
    if (hasStableResource(resource)) throw new Error("Public link transport does not match the configured publisher")
  }
  async function cleanup(id, resource, context = timeout()) {
    if (stable) return authority("purgeFiles", verifyStableResource(id, resource), context.signal)
    verify(id, resource)
    return base.delete(id, resource, context)
  }
  cleanup.verify = (guard, resource, retire) => {
    verify(guard.publicationID, resource, guard)
    if (retire && stable)
      verifyStableResource(guard.publicationID, retire, { ...guard, release: guard.previousRelease })
    else if (retire) verify(guard.publicationID, retire)
  }
  async function stage(input, prior, ctx) {
    const approved = await review.use(input, prior)
    const generation = prior?.generation ?? crypto.randomUUID(), release = crypto.randomUUID()
    const hosts = stable ? stableHosts(domain, generation, release) : {
      shell: `https://page-${generation.replaceAll("-", "")}.${domain}`, content: `https://content-${release.replaceAll("-", "")}.${domain}`,
    }
    const gate = { artifactID: approved.artifactID, publicationID: input.id, generation, release, entry: approved.entry,
      shell: hosts.shell, content: hosts.content, shellWorker: !stable && !prior,
      ...(stable ? { stable: true } : {}), ...(prior ? { previousRelease: prior.release } : {}),
      ...(approved.version === undefined ? {} : { version: approved.version }),
    }
    const guard = { ...gate, proof: approved.intent, bundleDigest: approved.bundleDigest, manifest: approved.manifest }
    const assets = stable ? stableBundle(input.manifest, approved, gate.content) : approved.assets
    const resource = stable ? stableResource(guard) : { script: guardedScript(release) }
    // Keep retry/session state in the private plugin namespace, never the page
    // metadata. The release identity is fresh for every staging attempt.
    await authority(prior ? "claimUpdate" : "reserve", gate, ctx.signal)
    const journalPrefix = namespace + pendingKey + input.id + ":" + release
    let journal = { guard, scope, journalPrefix, sequence: 0, created: Date.now(), phase: "uploading", resource }
    let mayHaveUploaded = false
    const persist = async (changes = {}) => {
      journal = { ...journal, ...changes, sequence: journal.sequence + 1 }
      await storage.set(journalPrefix + ":" + journal.sequence, journal)
    }
    let made
    try {
      // A crash at the first provider call still leaves a deterministic
      // cleanup identity. Record legacy route IDs as soon as we receive them.
      await persist()
      wake()
      await storage.set(linkKey(namespace, release), { scope, owner: approved.owner, artifactID: guard.artifactID,
        ...(approved.sourceSessionID ? { sourceSessionID: approved.sourceSessionID } : {}), publicationID: input.id, generation })
      mayHaveUploaded = true
      const signal = AbortSignal.any([ctx.signal, AbortSignal.timeout(stable ? 100_000 : 65_000)])
      made = stable ? await stageStableFiles(authority, gate, assets, signal) :
        await base.create({ ...input, receipt: undefined, assets, entry: approved.entry, guard: gate, controlWorker,
          journal: (resource) => persist({ resource: head(resource) }) }, { signal })
      const shell = stable ? undefined : prior?.shellResource ?? head(made.receipt)
      const next = { ...made.receipt, guard, ...(stable ? {} : { shellResource: shell }) }
      // Retire the old payload only after exact promotion. The first legacy
      // content Worker also serves every later release's shell.
      const old = prior && (stable ? stableResource(prior) : head(prior))
      const retire = stable ? old : old?.script && old.script !== shell.script ? old : null
      const copiesKey = "copies:" + approved.artifactID
      const copies = await storage.get(copiesKey) ?? []
      if (!copies.includes(input.id)) await storage.set(copiesKey, [...copies, input.id])
      // Keep the full-source review local; the provider receipt and the gate
      // carry only their existing publication proof.
      await storage.set(staged(release), { ...next, sourceWitness: {
        scope, sourceUpdatedAt: approved.sourceUpdatedAt, sourceDigest: approved.sourceDigest,
        ...(approved.version === undefined ? {} : { sourceVersion: approved.version }),
      } })
      await persist({ phase: "ready", readyAt: Date.now(), url: made.url, retire,
        resource: stable ? resource : head(made.receipt) })
      await authority("seal", gate, ctx.signal)
      wake()
      return { ...made, receipt: next }
    } catch (error) {
      const discarded = await authority("discard", gate).catch(() => undefined)
      if (stable ? discarded?.discarded === true : discarded?.discarded) {
        try {
          const batch = await journalSnapshots(storage, journal)
          if (mayHaveUploaded)
            await cleanup(input.id, { ...batch?.latest.resource, ...journal.resource, ...made?.receipt })
          await finishJournal(storage, batch)
        } catch { /* retain journal for restart cleanup */ }
      }
      throw error
    }
  }
  return {
    ...base,
    create: (input, context) => stage(input, undefined, context),
    async update(id, input, context) {
      const prior = input.receipt?.guard
      if (prior || hasStableResource(input.receipt)) verify(id, input.receipt, prior)
      if (!prior) return base.update(id, input, context) // deliberate legacy maintenance, never a new legacy publish
      if (id !== input.id) throw new Error("Invalid publication update")
      const publication = await native(id, scope)
      if (!inLocation(publication, id, scope, "cloudflare", "public")) throw new Error("Public link location changed")
      if (publication.data.info.entry !== releaseEntry(prior.proof, prior.entry))
        throw new Error("The published release changed. Review it before updating the link")
      const record = await authority("record", prior)
      if (record?.state !== "active" || record.generation !== prior.generation || record.release !== prior.release ||
          (stable && record.artifactID !== prior.artifactID))
        throw new Error("The published release changed. Review it before updating the link")
      const receipt = input.receipt
      return stage(input, { ...receipt.guard, ...head(receipt), shellResource: receipt.shellResource }, context)
    },
    async delete(id, receipt, context) {
      if (receipt?.guard || hasStableResource(receipt)) verify(id, receipt, receipt?.guard)
      if (!receipt?.guard) return base.delete(id, receipt, context)
      await authority("stop", receipt.guard, context.signal)
      const record = await authority("record", receipt.guard)
      if (stable) {
        if (record?.state !== "stopped" || record.generation !== receipt.guard.generation || record.artifactID !== receipt.guard.artifactID)
          throw new Error("Public link stop was not verified")
        if (record.release !== receipt.guard.release)
          await cleanup(id, stableResource({ ...receipt.guard, release: record.release }), context)
        return cleanup(id, receipt, context)
      }
      if (record?.release && record.release !== receipt.guard.release) {
        const live = await storage.get(staged(record.release))
        if (live?.script && live.script !== live.shellResource?.script)
          await base.delete(id, live, { ...context, gateStopped: true })
      }
      if (receipt.shellResource?.script && receipt.shellResource.script !== receipt.script)
        await base.delete(id, receipt.shellResource, { ...context, gateStopped: true })
      return base.delete(id, receipt, { ...context, gateStopped: true })
    },
    cleanup,
  }
}

// The unique native entry and provider receipt commit in the same native row.
// It is possible to observe new snapshot bytes before that transaction, so
// digest, timestamps, stable URL and a client marker, alone, do not promote.
export async function reconcilePublicLink({ storage, authority, native, cleanup }, pending, now = Date.now) {
  const captured = await journalSnapshots(storage, pending)
  if (!captured) return
  const { guard, scope, url, created, readyAt = created, phase } = captured.latest
  if (guard.stable === true && !cleanup?.verify) return // no stable provider is installed for this journal
  cleanup?.verify?.(guard, captured.latest.resource, captured.latest.retire)
  if (phase === "uploading" && now() - created < 120_000) return
  const record = await authority("record", guard)
  if (!record || record.generation !== guard.generation || (guard.stable && record.artifactID !== guard.artifactID))
    throw new Error("Publication authority not verified")
  // The scan may have taken its snapshot before the ready journal write.
  // A sealed candidate must be evaluated from its ready entry, never this old snapshot.
  if (phase === "uploading" && record.sealedRelease === guard.release) return
  let promoted = record.state === "active" && record.release === guard.release
  if (!promoted && phase === "ready" && record.state !== "stopped") {
    const published = await native(guard.publicationID, scope)
    if (published && !inLocation(published, guard.publicationID, scope, "cloudflare", "public"))
      throw new Error("Recovery did not verify the publication location")
    if (await proveNativeRelease(guard, published, scope, url)) {
      try { await authority("activate", guard); promoted = true } catch (error) {
        if (error.status !== 409) throw error
      }
    } else if (now() - readyAt < 120_000) return
  }
  const decision = promoted ? undefined : await authority("discard", phase === "uploading" ? { ...guard, onlyUnsealed: true } : guard)
  if (!promoted && guard.stable && typeof decision?.discarded !== "boolean") throw new Error("Publication discard was not verified")
  if (decision) promoted = !decision.discarded
  const batch = await journalSnapshots(storage, pending)
  if (!batch) return
  const { retire, resource } = batch.latest
  cleanup?.verify?.(guard, resource, retire)
  // The first Worker also hosts the stable shell for later active releases.
  const disposable = promoted ? retire : guard.shellWorker && decision?.keepShell ? undefined : resource
  if (disposable && !cleanup) return // a runtime without its provider cannot retire the journal
  if (disposable) await cleanup(guard.publicationID, disposable)
  // A later release can win while an earlier promotion's purge is queued.
  // Retain its retirement intent even when the candidate is no longer active.
  if (guard.stable && !promoted && retire && (record.state === "stopped" ||
      (record.state === "active" && record.release !== guard.previousRelease)))
    await cleanup(guard.publicationID, retire)
  await finishJournal(storage, batch)
}
