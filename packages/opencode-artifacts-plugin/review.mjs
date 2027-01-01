import { isUtf8 } from "node:buffer"
import { randomUUID } from "node:crypto"
import { isDeepStrictEqual } from "node:util"

const REQUEST_TOOL = "artifact_request_review"
const APPROVE = "Approve"
const CHANGES = "Ask for changes"
const COMMENTS_KEY = "unbound.comments"
const OWNER_KEY = "unbound.owner"
const OWNER_ORIGIN_KEYS = ["sessionOrigin", "unbound.from", "automation", "source"]
const TYPED_APPROVAL_WINDOW_MS = 15_000
const MAX_TYPED_APPROVALS = 64
const keyFor = (id) => `review:${id}`

export class ReviewError extends Error {
  constructor(message, code = "review_refused") {
    super(message)
    this.code = code
  }
}

const notAdmitted = (message) => new ReviewError(message, "review_not_admitted")
const unconfirmed = (message) => new ReviewError(message, "review_unconfirmed")

const string = { type: "string" }
const number = { type: "number" }
const object = (properties, required) => ({ type: "object", properties, required, additionalProperties: false })
const optionsSchema = {
  type: "array", items: object({ label: string, path: string }, ["label", "path"]),
}
const identitySchema = object({ artifactID: string }, ["artifactID"])
const reviewOutput = object({
  latestRevision: number,
  revisions: {
    type: "array",
    items: object({
      revision: number, serverUpdatedTime: number, title: string, entry: string,
      sessionID: string, options: optionsSchema, status: { type: "string", enum: ["pending", "approved", "changes"] },
      choice: string, decisionID: string, question: string,
    }, ["revision", "serverUpdatedTime", "title", "entry", "sessionID", "options", "status", "question"]),
  },
}, ["revisions"])
const submitOutput = object({
  ...reviewOutput.properties,
  receipt: object({
    revision: number, updated: number, kind: { type: "string", enum: ["approve", "changes"] },
    choice: string, messageID: string, superseded: { type: "boolean" },
  }, ["revision", "updated", "kind", "messageID", "superseded"]),
}, reviewOutput.required)

export const reviewMethods = {
  getReview: { input: identitySchema, output: reviewOutput },
  submitReview: {
    input: object({
      artifactID: string, revision: number, updated: number,
      kind: { type: "string", enum: ["approve", "changes"] },
      choice: string, expectedDecisionID: string,
      feedback: object({ text: string, metadata: { type: "object", additionalProperties: true } }, ["text", "metadata"]),
    }, ["artifactID", "revision", "updated", "kind"]),
    output: submitOutput,
    errors: {
      review_refused: object({}, []),
      review_unconfirmed: object({}, []),
      review_not_admitted: object({}, []),
    },
  },
}

export const reviewEvent = { schema: object({ artifactID: string, revision: number }, ["artifactID", "revision"]) }

function summary(index, reviews) {
  const revisions = Object.values(reviews).map(({ record, options, decision }) => ({
    revision: record.revision, serverUpdatedTime: record.serverUpdatedTime, title: record.title,
    entry: record.snapshotEntry, sessionID: record.sessionID, options,
    question: nativeQuestion(index.artifactID, record, options).question,
    status: !decision ? "pending" : decision.kind === "approve" ? "approved" : "changes",
    ...(decision?.choice !== undefined ? { choice: decision.choice } : {}),
    ...(decision ? { decisionID: decision.id } : {}),
  }))
  const latestRevision = index?.latestRevision > 0 && !index.deleted && !index.coverageGap && !index.snapshotsDisabled
    ? index.latestRevision : undefined
  return { revisions, ...(latestRevision === undefined ? {} : { latestRevision }) }
}

function nativeQuestion(artifactID, record, options) {
  return {
    header: "Mockup review",
    question: `Build version ${record.revision} of ${record.title} as shown?\n\nOpen mockup: /api/experimental/artifacts/${artifactID}/view/`,
    options: [
      ...(options.length > 0
        ? options.map(({ label }) => ({ label, description: `Build the ${label} design as shown.` }))
        : [{ label: APPROVE, description: "Build the mockup as shown." }]),
      { label: CHANGES, description: "Revise the mockup before building it." },
    ],
    multiple: false,
  }
}

function decisionPayload(input, record, options, artifactID) {
  const identity = `version ${record.revision} of “${record.title}”`
  const metadata = { [OWNER_KEY]: true }
  // Titles aren't unique, even inside the same conversation.
  const reference = ` [Open mockup](/api/experimental/artifacts/${artifactID}/view/)`
  if (input.kind === "approve") {
    if (input.feedback !== undefined) throw new ReviewError("Approval does not accept pinned comments.")
    if (options.length === 0 && (input.choice === undefined || input.choice === APPROVE)) {
      return { text: `I approve building ${identity} as shown.${reference}`, metadata }
    }
    const choice = options.find(({ label }) => label === input.choice)
    if (!choice) throw new ReviewError("Choose one of the named options in this review.")
    return { choice: choice.label, text: `I approve building ${identity} using “${choice.label}” (${choice.path}) as shown.${reference}`, metadata }
  }
  if (input.kind !== "changes" || input.choice !== undefined) throw new ReviewError("Invalid review decision.")
  if (input.feedback === undefined) {
    return { text: `Please make changes to ${identity} before building it.${reference}`, metadata }
  }
  const { text } = input.feedback
  const comments = input.feedback.metadata?.[COMMENTS_KEY]
  const title = `${record.title} · v${record.revision}`
  if (!comments || comments.title !== title || comments.publication !== artifactID ||
      !Array.isArray(comments.notes) || !comments.notes.length ||
      typeof text !== "string" || !text.startsWith(`My comments on the artifact “${title}” (${artifactID}):\n\n`)) {
    throw new ReviewError("The pinned comments do not identify this artifact and version.")
  }
  return { text, metadata: { ...metadata, [COMMENTS_KEY]: comments } }
}

function sameDecision(previous, proposed) {
  return previous?.kind === proposed.kind && previous.choice === proposed.choice &&
    previous.text === proposed.text && isDeepStrictEqual(previous.metadata, proposed.metadata)
}

function confirmedDecisions(review) {
  return review.decision ? [...(review.previousDecisions ?? []), review.decision] : []
}

function hasCompleteReceipts(confirmed) {
  // Earlier plugin versions retained only the last decision. A missing CAS
  // predecessor means we cannot prove an unmatched historical request unsent.
  return confirmed.every((decision, i) => decision.expectedDecisionID === confirmed[i - 1]?.id)
}

function submission(index, reviews, review, decision) {
  const { revision, serverUpdatedTime: updated } = review.record
  return {
    ...summary(index, reviews),
    receipt: {
      revision, updated, kind: decision.kind,
      ...(decision.choice === undefined ? {} : { choice: decision.choice }),
      messageID: decision.id, superseded: decision.id !== review.decision.id,
    },
  }
}

function isOwner(metadata) {
  return metadata?.[OWNER_KEY] === true && OWNER_ORIGIN_KEYS.every((key) => metadata[key] === undefined)
}

function isTypedApproval(text, metadata) {
  return isOwner(metadata) && typeof text === "string" && /^looks good[.!]?$/iu.test(text.trim())
}

function verifyReceipt(receipt, sessionID, attempt, fromSessionContext) {
  const message = receipt?.payload ?? receipt
  const metadata = message?.metadata
  // Native prompt hooks may add fields such as the secret plugin's owner-text stamp.
  // Verify our own fields exactly and never treat an agent or automation row as the owner.
  const sameOwnerMessage = isOwner(metadata) &&
    Object.entries(attempt.metadata).every(([key, value]) => isDeepStrictEqual(metadata[key], value))
  // The context endpoint scopes rows to its session; those rows do not
  // repeat sessionID. A new admission receipt must carry it explicitly.
  const verifiedSession = receipt?.sessionID === sessionID ||
    (fromSessionContext && receipt?.sessionID === undefined)
  if (receipt?.id !== attempt.id || !verifiedSession || receipt.type !== "user" ||
      message?.text !== attempt.text || !sameOwnerMessage) {
    throw unconfirmed("OpenCode returned a mismatched review message receipt. Retry the same decision.")
  }
}

function reviewField(form) {
  const field = form?.fields?.[0]
  if (form?.title === "Questions" && form.metadata?.kind === "question" &&
      form.metadata.tool?.id && form.metadata.tool?.messageID && form.fields?.length === 1 &&
      field.key === "q0" && field.type === "string" && field.custom === true && field.title === "Mockup review" &&
      typeof field.description === "string") return field
}

function reviewFormIdentity(form) {
  const field = reviewField(form)
  if (!field || typeof form.id !== "string" || typeof form.sessionID !== "string") return null
  const identity = /^Build version ([1-9][0-9]*) of [^\r\n]+ as shown\?\n\nOpen mockup: \/api\/experimental\/artifacts\/(art_[A-Za-z0-9_-]+)\/view\/$/u
    .exec(field.description)
  if (!identity) return null
  const revision = Number(identity[1])
  return Number.isSafeInteger(revision) ? { artifactID: identity[2], revision } : null
}

function matchesQuestion(form, artifactID, record, options) {
  const field = reviewField(form)
  const question = nativeQuestion(artifactID, record, options)
  return field && form.sessionID === record.sessionID && field.description === question.question &&
    field.options?.length === question.options.length && field.options.every((option, i) =>
      option.value === question.options[i].label && option.label === question.options[i].label)
}

async function cancelQuestion(ctx, { sessionID, id: formID }) {
  await ctx.session.form.cancel({ sessionID, formID, message: "The owner sent their mockup decision as a message." })
}

async function closeQuestion(ctx, artifactID, record, options) {
  const { sessionID } = record
  try {
    const forms = await ctx.session.form.list({ sessionID })
    const matches = forms.filter((form) => matchesQuestion(form, artifactID, record, options))
    if (matches.length === 1) await cancelQuestion(ctx, matches[0])
  } catch {
    // A form may already have closed. The verified native message is authoritative.
  }
}

export async function setupReviews(ctx, {
  withArtifactLock, loadOwnedIndex, readNative, verifyArchive, nativeFilesMatch, normalizeRelativePath, snapshotEntryFor, hasPendingMutation, emit,
}) {
  const load = async (artifactID) => await ctx.storage.get(keyFor(artifactID)) ?? {}
  const save = (artifactID, reviews) => ctx.storage.set(keyFor(artifactID), reviews)
  // A candidate is only the observed state when the user submitted the text.
  // It is not a decision or an outbox, and is never replayed across reloads.
  const typedCandidates = new Map()

  async function requireOwner(sessionID) {
    if (!sessionID) throw new ReviewError("The artifact's original session is not known.")
    const session = await ctx.session.get({ sessionID }).catch(() => null)
    if (session?.id !== sessionID || session.location?.directory !== ctx.location.directory || ctx.location.workspaceID) {
      throw new ReviewError("The artifact's original session is unavailable in this project.")
    }
  }

  async function closeLateQuestion(form, signal) {
    const identity = reviewFormIdentity(form)
    if (!identity) return
    const { artifactID, revision } = identity
    await withArtifactLock(artifactID, async () => {
      if (signal.aborted) return
      const index = await loadOwnedIndex(artifactID)
      const original = index?.revisions.find((row) => row.action === "create")
      if (!original || original.sessionID !== form.sessionID) return
      const { record, options, decision } = (await load(artifactID))[revision] ?? {}
      if (!decision || record.revision !== revision || !matchesQuestion(form, artifactID, record, options)) return
      const archived = index.revisions.find((row) => row.revision === revision)
      if (!archived || archived.sessionID !== record.sessionID || archived.title !== record.title ||
          archived.entry !== record.entry || archived.serverUpdatedTime !== record.serverUpdatedTime) return
      await requireOwner(record.sessionID)
      if (!signal.aborted) await cancelQuestion(ctx, form)
    })
  }

  async function requireCurrent(index, record, originalSessionID, call = { sessionID: originalSessionID }) {
    if (index.deleted || index.snapshotsDisabled || index.coverageGap ||
        index.latestRevision !== record.revision || index.lastKnownServerUpdatedTime !== record.serverUpdatedTime ||
        hasPendingMutation(index.artifactID)) {
      throw new ReviewError("This mockup review is stale. Open the current version.")
    }
    const files = await verifyArchive(index, record)
    if (!files) throw new ReviewError("This mockup's revision archive is missing or has changed.")
    const native = await readNative(index.artifactID, call)
    const info = native?.info
    if (!info) throw new ReviewError("The native mockup is no longer available.")
    if (info.sessionID !== originalSessionID || record.sessionID !== originalSessionID) {
      throw new ReviewError("This mockup no longer belongs to its original session.")
    }
    if (info.id !== index.artifactID || info.time?.updated !== record.serverUpdatedTime ||
        info.title !== record.title || info.entry !== record.entry ||
        info.provider !== "local" || info.visibility !== "local" ||
        !nativeFilesMatch(native, files) || hasPendingMutation(index.artifactID)) {
      throw new ReviewError("This mockup review is stale. Open the current version.")
    }
    return files
  }

  async function captureTypedCandidate({ sessionID, messageID, prompt, metadata, delivery }) {
    if (delivery !== "steer" || !isTypedApproval(prompt.text, metadata) ||
        prompt.files?.length || prompt.agents?.length || prompt.skills?.length) return
    const previous = typedCandidates.get(sessionID)
    if (previous && Date.now() <= previous.expires) {
      if (previous.messageID !== messageID) typedCandidates.delete(sessionID) // Two affirmations are ambiguous.
      return
    }
    typedCandidates.delete(sessionID)
    if (typedCandidates.size >= MAX_TYPED_APPROVALS) typedCandidates.delete(typedCandidates.keys().next().value)
    const candidate = { messageID, text: prompt.text, expires: Date.now() + TYPED_APPROVAL_WINDOW_MS }
    typedCandidates.set(sessionID, candidate)
    try {
      const [forms, permissions] = await Promise.all([
        ctx.session.form.list({ sessionID }), ctx.permission.list({ sessionID }),
      ])
      if (forms.length !== 1 || permissions.length !== 0) return
      const [form] = forms
      const identity = reviewFormIdentity(form)
      if (identity && form.sessionID === sessionID) candidate.form = { form, ...identity }
    } finally {
      if (!candidate.form && typedCandidates.get(sessionID) === candidate) typedCandidates.delete(sessionID)
    }
  }

  async function recordTypedApproval({ sessionID, inboxID, item }, signal) {
    const candidate = typedCandidates.get(sessionID)
    if (!candidate || item?.type !== "user" || !isOwner(item.payload?.metadata)) return
    typedCandidates.delete(sessionID)
    if (!candidate.form || inboxID !== candidate.messageID || item.payload.text !== candidate.text ||
        item.delivery !== "steer" || item.payload.files?.length || item.payload.agents?.length ||
        item.payload.skills?.length || Date.now() > candidate.expires) return
    const { form, artifactID, revision } = candidate.form
    await withArtifactLock(artifactID, async () => {
      if (signal.aborted) return
      const index = await loadOwnedIndex(artifactID)
      const original = index?.revisions.find((row) => row.action === "create")
      if (!original || original.sessionID !== sessionID) return
      const reviews = await load(artifactID)
      const review = reviews[revision]
      if (!review || review.decision || review.pending || review.options.length ||
          !matchesQuestion(form, artifactID, review.record, review.options)) return
      const archived = index.revisions.find((row) => row.revision === revision)
      if (!archived || archived.sessionID !== sessionID || archived.title !== review.record.title ||
          archived.entry !== review.record.entry || archived.serverUpdatedTime !== review.record.serverUpdatedTime) return
      await requireOwner(sessionID)
      await requireCurrent(index, archived, sessionID)
      if (signal.aborted) return
      // The native inbox event is published after commit. Refer to that real
      // owner message; do not rewrite it or enqueue a canonical second prompt.
      review.decision = { id: inboxID, kind: "approve", typed: true }
      await save(artifactID, reviews)
      await emit({ artifactID, revision })
      await cancelQuestion(ctx, form).catch(() => {}) // The composer may already have closed it.
    })
  }

  if (ctx.event?.subscribe && ctx.session.hook && ctx.permission?.list) {
    await ctx.session.hook("prompt", (event) => captureTypedCandidate(event).catch(() => {}))
  }

  await ctx.tool.transform((editor) => editor.add({
    name: REQUEST_TOOL,
    description: "Request explicit approval of the current archived local HTML mockup. Only use when the owner asked to review a mockup before implementation. Call from the original artifact conversation after creating or updating it. Show a readable native artifact link in your preamble, then immediately ask the exact native question returned by this tool. For a choice, give each option's exact name and its HTML path in this version. A revision needs its own approval.",
    input: object({ id: string, options: optionsSchema }, ["id"]),
    output: object({
      questions: { type: "array", items: object({
        header: string, question: string, multiple: { type: "boolean" },
        options: { type: "array", items: object({ label: string, description: string }, ["label", "description"]) },
      }, ["header", "question", "multiple", "options"]) },
    }, ["questions"]),
    options: { codemode: false },
    execute: async ({ id, options = [] }, call) => withArtifactLock(id, async () => {
      const index = await loadOwnedIndex(id)
      const record = index?.revisions.at(-1)
      if (!record) throw new ReviewError("No captured local mockup version was found.")
      if (/[\u0000-\u001f\u007f]/u.test(record.title)) {
        throw new ReviewError("Give the mockup a single-line title before requesting review.")
      }
      // Native updates can retarget an artifact. A recovered baseline alone does not
      // establish the original creating session.
      const originalSessionID = index.revisions.find((row) => row.action === "create")?.sessionID
      if (call.sessionID !== originalSessionID) throw new ReviewError("Only the mockup's original session can request review.")
      await requireOwner(originalSessionID)
      const files = await requireCurrent(index, record, originalSessionID, call)
      const isHTML = (path) => typeof path === "string" && normalizeRelativePath(path) === path &&
        /\.html?$/iu.test(path) && Object.hasOwn(files, path) && isUtf8(files[path])
      const snapshotEntry = snapshotEntryFor(record.entry, files)
      if (!isHTML(snapshotEntry)) throw new ReviewError("The mockup entry is not an archived HTML file.")
      const labels = new Set([APPROVE.toLowerCase(), CHANGES.toLowerCase()])
      for (const { label, path } of options) {
        if (!isHTML(path)) throw new ReviewError("Each option must name an HTML file in this exact version.")
        const key = label.normalize("NFC").toLowerCase()
        if (!label || label !== label.trim() || /[\u0000-\u001f\u007f]/u.test(label) || labels.has(key)) {
          throw new ReviewError("Give each mockup option a different, non-reserved label.")
        }
        labels.add(key)
      }
      const reviews = await load(id)
      const existing = reviews[record.revision]
      if (existing) {
        if (existing.decision) throw new ReviewError("This version has already been reviewed. Request review of a new version.")
        if (!isDeepStrictEqual(existing.options, options)) throw new ReviewError("The review options for this version are already set.")
      } else {
        const { revision, serverUpdatedTime, title, entry, sessionID } = record
        reviews[revision] = { record: { revision, serverUpdatedTime, title, entry, snapshotEntry, sessionID }, options }
        await save(id, reviews)
        await emit({ artifactID: id, revision: record.revision })
      }
      const output = { questions: [nativeQuestion(id, record, options)] }
      return {
        output,
        content: `Show [Open the mockup](/api/experimental/artifacts/${id}/view/) in your preamble, then call the native question tool immediately with this exact input:\n` +
          `${JSON.stringify(output)}\nDo not begin implementation without explicit approval for this exact version and, when offered, one named option. ` +
          "If the reply is unclear, ask rather than assuming approval. After revising the mockup, request review of the new version.",
      }
    }),
  }))

  return {
    watchQuestions: () => {
      if (!ctx.event?.subscribe) return
      const stop = new AbortController()
      const listening = (async () => {
        const types = ["form.created", "form.replied", "form.cancelled", "permission.asked", "permission.replied",
          "session.inbox.enqueued"]
        for await (const { type, data } of ctx.event.subscribe({ types, signal: stop.signal })) {
          if (type === "session.inbox.enqueued") {
            await recordTypedApproval(data, stop.signal).catch(() => {})
          } else {
            // This stream preserves publish order across types. A decision
            // opening or closing before inbox admission invalidates the
            // candidate; a composer dismissal after admission does not.
            typedCandidates.delete(data?.form?.sessionID ?? data?.sessionID)
            if (type === "form.created") await closeLateQuestion(data?.form, stop.signal).catch(() => {})
          }
        }
      })().catch(() => {})
      return async () => {
        stop.abort()
        typedCandidates.clear()
        await listening
      }
    },
    getReview: async ({ artifactID }) => {
      const index = await loadOwnedIndex(artifactID)
      return index ? summary(index, await load(artifactID)) : { revisions: [] }
    },
    submitReview: async (input) => withArtifactLock(input.artifactID, async () => {
      const { artifactID, revision, updated, kind, expectedDecisionID } = input
      const index = await loadOwnedIndex(artifactID)
      const reviews = index ? await load(artifactID) : {}
      const review = Number.isInteger(revision) && reviews[revision]
      if (!review) {
        const message = "Review was not requested for this mockup version."
        // An unavailable index does not prove whether another location has
        // a reservation, and a supplied CAS may name an older decision.
        throw index && expectedDecisionID === undefined ? notAdmitted(message) : new ReviewError(message)
      }
      const { record, options, decision } = review
      const untouched = !decision && !review.pending && expectedDecisionID === undefined
      let proposed
      try {
        if (updated !== record.serverUpdatedTime) throw new ReviewError("This mockup review is stale. Open the current version.")
        proposed = { kind, ...decisionPayload(input, record, options, artifactID) }
      } catch (error) {
        if (untouched && error instanceof ReviewError) throw notAdmitted(error.message)
        throw error
      }
      const { sessionID } = record
      let attempt = review.pending
      let receipt
      let fromSessionContext = false
      const confirmed = confirmedDecisions(review)
      const previous = confirmed.findLast((item) =>
        item.expectedDecisionID === expectedDecisionID && sameDecision(item, proposed))
      if (previous) {
        if (previous.id === decision.id) await closeQuestion(ctx, artifactID, record, options)
        return submission(index, reviews, review, previous)
      }
      if (attempt) {
        if (!sameDecision(attempt, proposed) || attempt.expectedDecisionID !== expectedDecisionID) {
          throw new ReviewError("A different review decision is still pending. Retry the original decision first.")
        }
        // An accepted prompt can outlive the request or a later artifact edit. Read
        // its native receipt before checking whether a *new* send is still safe.
        const context = await ctx.session.context({ sessionID })
        receipt = context.find((message) => message.id === attempt.id)
        fromSessionContext = receipt !== undefined
      } else if ((decision?.id === expectedDecisionID && sameDecision(decision, proposed)) ||
          (decision?.typed && kind === "approve" && (expectedDecisionID === undefined || expectedDecisionID === decision.id))) {
        // A no-op against the current decision has no exact attempt of its
        // own, so return the current status without a submit receipt.
        await closeQuestion(ctx, artifactID, record, options)
        return summary(index, reviews)
      } else if (decision?.id !== expectedDecisionID) {
        const message = "The review decision changed. Reload it before making a new decision."
        throw hasCompleteReceipts(confirmed) ? notAdmitted(message) : new ReviewError(message)
      }

      if (!receipt) {
        try {
          await requireOwner(sessionID)
          const archived = index.revisions.find((item) => item.revision === revision)
          if (!archived || archived.sessionID !== sessionID || archived.serverUpdatedTime !== updated ||
              archived.title !== record.title || archived.entry !== record.entry) {
            throw new ReviewError("The review no longer matches the captured mockup version.")
          }
          await requireCurrent(index, archived, sessionID)
        } catch (error) {
          if (!(error instanceof ReviewError)) throw error
          // A missing transcript row is not proof of non-admission: the
          // native prompt may still be in the inbox or outside the context.
          if (attempt) throw unconfirmed(`OpenCode could not confirm this decision. ${error.message}`)
          // With no reservation, either this is the first decision or the
          // caller's CAS names the current confirmed decision it will replace.
          throw notAdmitted(error.message)
        }
        const newlyReserved = !attempt
        if (newlyReserved) {
          attempt = {
            ...proposed, id: `msg_${randomUUID().replaceAll("-", "")}`,
            ...(expectedDecisionID === undefined ? {} : { expectedDecisionID }),
          }
          review.pending = attempt
          await save(artifactID, reviews)
        }
        if (hasPendingMutation(artifactID)) {
          if (newlyReserved) {
            // The update began during our storage write. No prompt was sent.
            // An older reservation may already exist in OpenCode's inbox.
            delete review.pending
            await save(artifactID, reviews)
            throw notAdmitted("This mockup review is stale. Open the current version.")
          }
          throw unconfirmed("OpenCode could not confirm this decision. This mockup review is stale.")
        }
        // Stock session.prompt waits for durable admission, not the model. Hold
        // the archive lock only through that receipt and the status write.
        const { id, text, metadata } = attempt
        receipt = await ctx.session.prompt({ sessionID, id, text, metadata })
      }
      verifyReceipt(receipt, sessionID, attempt, fromSessionContext)
      if (decision) (review.previousDecisions ??= []).push(decision)
      review.decision = attempt
      delete review.pending
      await save(artifactID, reviews)
      await emit({ artifactID, revision })
      await closeQuestion(ctx, artifactID, record, options)
      return submission(index, reviews, review, attempt)
    }),
  }
}
