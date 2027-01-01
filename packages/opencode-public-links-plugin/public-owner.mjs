export const ARTIFACT_ID = /^art_[A-Za-z0-9_-]{1,64}$/
const generationID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const text = { type: "string" }
const flag = { type: "boolean" }
const number = { type: "number" }
const nullable = (schema) => ({ anyOf: [schema, { type: "null" }] })
const object = (properties, required = Object.keys(properties)) => ({ type: "object", properties, required, additionalProperties: false })
const pair = { artifactID: text, publicationID: text }
const state = object({ allowComments: flag })
const commentState = { enum: ["open", "done"] }
const anchor = object({ x: number, y: number, width: number, height: number, label: text,
  path: text, dx: number, dy: number, signature: text }, ["x", "y", "width", "height"])
const comment = object({ id: text, publicationID: text, author: text, text, createdAt: text, release: text, entry: text, version: number,
  anchor, state: commentState },
  ["id", "publicationID", "author", "text", "createdAt", "release", "entry"])
export const ownerRPC = {
  id: "unbound.public-links",
  methods: {
    publicLinkCapabilities: { input: object({}),
      output: object({ guardedPublish: flag, managesCommentState: flag, comparesStopRelease: flag }, ["guardedPublish"]) },
    preparePublicLink: {
      input: object({ ...pair, sourceUpdatedAt: number, sourceDigest: text, bundleDigest: text, entry: text, version: number,
        expectedPublicationEntry: text },
        ["artifactID", "sourceUpdatedAt", "sourceDigest", "bundleDigest", "entry"]),
      output: object({ intent: text }),
    },
    shareSettings: { input: object(pair), output: object({ allowComments: flag, state: { enum: ["active", "closed", "legacy", "stopOnly"] },
      release: text, generation: text, sourceUpdatedAt: number, sourceDigest: text, sourceVersion: number },
      ["allowComments", "state"]) },
    setShareSettings: { input: object({ ...pair, allowComments: flag }), output: state },
    listVisitorComments: { input: object({ artifactID: text, after: text }, ["artifactID"]),
      output: object({ comments: { type: "array", items: comment }, nextCursor: text }, ["comments"]) },
    readVisitorComment: {
      input: object({ ...pair, release: text, commentID: text }),
      output: object({ status: { enum: ["current", "deleted"] }, comment: nullable(comment), problem: text }, []),
    },
    setVisitorCommentState: {
      input: object({ ...pair, release: text, commentID: text, expectedState: commentState, state: commentState }),
      output: object({ comment, problem: text }, []),
    },
    resolveVisitorCommentDestination: {
      input: object({ ...pair, release: text, commentID: text }), output: object({ sessionID: text, sourceSessionID: text }, []),
    },
    resolveVisitorAlert: {
      input: object({ pushID: text, sessionID: text }),
      output: object({ pushID: text, sessionID: text, artifactID: text, directory: text, sourceSessionID: text,
        comment: nullable(comment), commentDeleted: flag, problem: nullable(text) }, []),
    },
    stopPublicLink: { input: object({ ...pair, generation: text, expectedRelease: text }, ["artifactID", "publicationID"]),
      output: object({ stopped: flag }) },
  },
  events: { visitorCommentsChanged: { schema: object({ artifactID: text }) } },
}

export const inLocation = (answer, id, scope, provider, visibility) =>
  !!scope && answer?.location?.directory === scope && !answer.location.workspaceID &&
  answer?.data?.info?.id === id && answer.data.info.provider === provider && answer.data.info.visibility === visibility

// Native parent links identify the main chat. Its project may differ from the
// author's repository, and either session can move without changing ancestry.
const nativeSessionID = /^ses_[A-Za-z0-9_-]{1,128}$/
export async function verifiedMainChat(ctx, id, projectAt) {
  if (!ctx.location?.directory || ctx.location.workspaceID != null || typeof projectAt !== "function" ||
      typeof id !== "string" || !nativeSessionID.test(id)) return
  const locations = new Map()
  const seen = new Set()
  while (typeof id === "string" && nativeSessionID.test(id) &&
      seen.size < 30 && !seen.has(id)) {
    seen.add(id)
    const session = await ctx.session.get({ sessionID: id }).catch(error => {
      if (error?.status === 404 || error?.name === "SessionNotFoundError") return
      throw error
    })
    const directory = session?.location?.directory
    if (session?.id !== id || typeof directory !== "string" || !directory.startsWith("/") ||
        session.location.workspaceID != null ||
        // Workers are archived all the time, so reading past them is fine. The chat that gets the comment must be open.
        (session.parentID == null && session.time?.archived != null) ||
        typeof session.projectID !== "string" || !session.projectID) return
    if (!locations.has(directory)) locations.set(directory, await projectAt(directory))
    const project = locations.get(directory)
    if ((typeof project === "string" ? project : project?.id) !== session.projectID) return
    if (session.parentID == null) return { sessionID: id, ...(project?.name && { projectName: project.name }) }
    id = session.parentID
  }
}

export async function verifiedFeedbackDestination(ctx, native, sourceSessionID, sessionID) {
  if (typeof sessionID !== "string" || !nativeSessionID.test(sessionID)) return
  const main = await verifiedMainChat(ctx, sourceSessionID, native.project)
  if (main?.sessionID === sessionID) return { sessionID, sourceSessionID }
}

const alertLifetime = 7 * 86_400_000

// What a phone's tap on a visitor alert refers to. Only identities are kept,
// for a week, and a tap has to repeat the whole notification ID and its chat.
export function visitorAlertReceipts(storage, prefix, now) {
  const fresh = (receipt) => now() - receipt?.sentAt <= alertLifetime
  let after
  return {
    async keep(receipt) {
      const page = await storage.scan({ prefix, after, limit: 30 })
      after = page.next
      for (const { key, value } of page.entries) if (!fresh(value)) await storage.remove(key)
      await storage.set(prefix + receipt.pushID, { ...receipt, sentAt: now() })
    },
    async read({ pushID, sessionID }) {
      if (typeof pushID !== "string" || !pushID || pushID.length > 256) return
      const receipt = await storage.get(prefix + pushID)
      if (receipt?.pushID === pushID && receipt.sessionID === sessionID && fresh(receipt)) return receipt
    },
  }
}

// Stock sends a plugin's alert with empty `data` and lets a push hook fill it.
// Phones keep `kind`, which tells them to ask what a tap refers to.
export async function visitorAlertMarker(ctx, kind, sending) {
  await ctx.experimental.push.hook("send", (event) => {
    if (event.type === "plugin" && sending.has(event.id)) event.data = { ...event.data, kind }
  })
}

function preview(value, limit) {
  if (typeof value !== "string") return ""
  const characters = [...value.replace(/[\u0000-\u001F\u007F-\u009F\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]/g, " ")
    .replace(/\s+/gu, " ").trim()]
  return characters.length > limit ? characters.slice(0, limit - 1).join("").trimEnd() + "…" : characters.join("")
}

export async function verifiedFeedbackAlert(ctx, native, sourceSessionID, sessionID, copy) {
  const main = await verifiedMainChat(ctx, sourceSessionID, native.projectDetails ?? native.project)
  if (!main || main.sessionID !== sessionID) return
  return feedbackAlertCopy(main.projectName, copy)
}

export function feedbackAlertCopy(projectName, { artifactTitle, author, text }) {
  const artifact = preview(artifactTitle, 54) || "an artifact"
  const project = preview(projectName, 24)
  const from = preview(author, 32) || "Guest"
  const message = preview(text, 120)
  return {
    title: `Comment on ${artifact}${project ? " · " + project : ""}`,
    body: message ? `${from}: ${message}` : `${from} left a private comment on this artifact.`,
  }
}

export function readNativeArtifact(origin, authorization, send = fetch) {
  const url = new URL(origin)
  if (url.protocol !== "http:" || !["127.0.0.1", "[::1]"].includes(url.hostname) || !url.port ||
      url.username || url.password || url.pathname !== "/" || url.search || url.hash)
    throw new Error("Public links needs the fixed numeric OpenCode loopback origin")
  if (!authorization) throw new Error("Public links needs authenticated OpenCode loopback")
  const get = async (artifactID, directory) => {
    if (typeof artifactID !== "string" || !ARTIFACT_ID.test(artifactID)) throw new Error("Invalid artifact identity")
    const request = new URL("/api/experimental/artifacts/" + artifactID, url)
    if (directory !== undefined) {
      if (typeof directory !== "string" || !directory.startsWith("/")) throw new Error("Invalid artifact directory")
      request.searchParams.set("location[directory]", directory)
    }
    const response = await send(request, {
      headers: { Authorization: authorization }, redirect: "error", signal: AbortSignal.timeout(8_000),
    })
    if (response.status === 404) {
      // Stock can also return 404 for its Location or provider. Neither
      // proves the artifact is absent, so recovery must leave it queued.
      const error = await response.json().catch(() => undefined)
      if (error?._tag === "ArtifactNotFoundError" && error.artifactID === artifactID && typeof error.message === "string")
        return undefined
    }
    if (!response.ok) throw new Error("OpenCode did not verify the artifact")
    return response.json()
  }
  get.files = async ({ data: { info, files, omitted } }) => {
    const buffers = Object.fromEntries(Object.entries(files).map(([path, text]) => [path, Buffer.from(text)]))
    let total = Object.values(buffers).reduce((size, value) => size + value.length, 0)
    for (const [path, size] of Object.entries(omitted)) {
      total += size
      if (!Number.isSafeInteger(size) || size < 0 || total > 100 * 1024 * 1024) throw new Error("Source exceeds verification limit")
      const encoded = path.split("/").map(encodeURIComponent).join("/")
      const response = await send(new URL("/api/experimental/artifacts/" + info.id + "/view/" + encoded, url), {
        headers: { Authorization: authorization }, redirect: "error", signal: AbortSignal.timeout(8_000),
      })
      if (!response.ok || !response.body) throw new Error("A reviewed source file was not available")
      const chunks = []; let received = 0
      for await (const chunk of response.body) {
        received += chunk.length
        if (received > size) throw new Error("Source changed during verification")
        chunks.push(chunk)
      }
      if (received !== size) throw new Error("Source changed during verification")
      buffers[path] = Buffer.concat(chunks)
    }
    return buffers
  }
  get.revision = async (scope, artifactID, revision) => {
    const request = new URL("/api/rpc/unbound.artifacts/getRevision", url)
    request.searchParams.set("location[directory]", scope)
    const response = await send(request, { method: "POST",
      headers: { Authorization: authorization, "Content-Type": "application/json" }, redirect: "error",
      signal: AbortSignal.timeout(10_000), body: JSON.stringify({ input: { artifactID, revision } }),
    })
    if (response.ok) return (await response.json()).output
  }
  get.projectDetails = async (scope) => {
    if (typeof scope !== "string" || !scope.startsWith("/")) return
    const request = new URL("/api/location", url)
    request.searchParams.set("location[directory]", scope)
    const response = await send(request, {
      headers: { Authorization: authorization }, redirect: "error", signal: AbortSignal.timeout(8_000),
    })
    if (!response.ok) return
    const data = await response.json()
    const project = data?.project
    if (data?.directory === scope && data.workspaceID == null && project?.workspaceID == null &&
        typeof project?.id === "string" && project.id) {
      const directory = [project.canonical, project.directory, scope].find(path => typeof path === "string" && path.startsWith("/"))
      const name = typeof project.name === "string" ? project.name.trim() : ""
      return { id: project.id, name: name || directory.split("/").filter(Boolean).at(-1) }
    }
  }
  get.project = async (scope) => (await get.projectDetails(scope))?.id
  return get
}

export function publicAuthority(origin, token, send = fetch) {
  const url = new URL(origin)
  if (url.protocol !== "https:" || url.username || url.password || url.pathname !== "/" || url.search || url.hash ||
      typeof token !== "string" || !/^[A-Za-z0-9_-]{32,256}$/.test(token)) throw new Error("Invalid public-link control configuration")
  const call = async (op, body, signal) => {
    const timeout = AbortSignal.timeout(10_000)
    const answer = await send(new URL("/owner/" + op, url), {
      method: "POST", redirect: "error", signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body: JSON.stringify(body),
    })
    if (answer.status === 404 && op === "record") return undefined
    if (!answer.ok) throw Object.assign(new Error(`Public link control refused ${op} (${answer.status})`), { status: answer.status })
    return answer.json()
  }
  call.watch = () => {
    const endpoint = new URL("/owner/watch", url)
    endpoint.protocol = "wss:"
    return new WebSocket(endpoint, { headers: { Authorization: `Bearer ${token}` } })
  }
  return call
}

export function ownerMethods({ native, authority, scope, reconcile = async () => {}, confirm = async () => true,
    prepare, destination, ownsCommentRelease, readComment, alert = async () => ({}) }) {
  const source = async (id) => {
    const record = await native(id, scope)
    if (!inLocation(record, id, scope, "local", "local")) throw new Error("Artifact location is not verified")
    return record
  }
  const check = async ({ artifactID, publicationID }) => {
    await source(artifactID)
    const publication = await native(publicationID, scope)
    if (publication && !inLocation(publication, publicationID, scope, "cloudflare", "public"))
      throw new Error("Publication location is not verified")
    const record = await authority("record", { artifactID, publicationID })
    if (record && record.artifactID !== artifactID) throw new Error("Publication does not belong to this artifact")
    if (!publication && record?.state !== "stopped") throw new Error("Publication location is not verified")
    return record
  }
  const settings = async (input, op) => {
    const record = await check(input)
    if (!record || record.state === "stopped") {
      if (op === "settings") return { state: record ? "closed" : "legacy", allowComments: false }
      throw new Error("This publication has no active comment settings")
    }
    let reconciled = true
    try { await reconcile(input.publicationID) }
    catch (error) {
      if (op !== "settings") throw error
      reconciled = false
    }
    const answer = await authority(op, input)
    if (op !== "settings") return answer
    const state = answer.state ?? "active"
    let confirmed = false
    if (state === "active" && reconciled) {
      try { confirmed = await confirm(input, answer.release, record.generation) } catch { /* Ownership can be checked independently. */ }
    }
    if (state === "active" && !confirmed) {
      // The live gate can still be closed even when the native release is out of sync.
      const owned = await check(input)
      if (owned?.state === "stopped") return { state: "closed", allowComments: false }
      if (owned?.state !== "active" || !generationID.test(owned.generation))
        throw new Error("The public link generation has not been verified")
      return { state: "stopOnly", allowComments: false, generation: owned.generation }
    }
    return { state, allowComments: answer.allowComments,
      ...(state === "active" && typeof answer.release === "string" ? { release: answer.release, ...confirmed?.witness } : {}) }
  }
  const unavailable = { problem: "Comment state is unavailable. Refresh feedback and try again." }
  return {
    publicLinkCapabilities: async () => {
      const support = await authority("capabilities", {}).catch(() => undefined)
      return { guardedPublish: true, ...(support?.managesCommentState === true ? { managesCommentState: true } : {}),
        ...(support?.comparesStopRelease === true ? { comparesStopRelease: true } : {}) }
    },
    preparePublicLink: (input) => prepare(input),
    shareSettings: (input) => settings(input, "settings"),
    setShareSettings: (input) => settings(input, "set"),
    listVisitorComments: async (input) => {
      await source(input.artifactID)
      return authority("list", { ...input, includeCommentState: true })
    },
    readVisitorComment: async (input) => {
      const unavailable = { problem: "This comment could not be verified. Refresh feedback and try again." }
      try {
        await source(input.artifactID)
        if (!await ownsCommentRelease?.(input)) return unavailable
        return await readComment(input) ?? unavailable
      } catch { return unavailable }
    },
    setVisitorCommentState: async (input) => {
      try {
        await source(input.artifactID)
        if (!await ownsCommentRelease?.(input)) return unavailable
        const answer = await authority("setVisitorCommentState", input)
        return answer?.comment ? { comment: answer.comment } : unavailable
      } catch (error) {
        return error?.status === 409 ? { problem: "This comment changed. Refresh feedback and try again." } : unavailable
      }
    },
    resolveVisitorCommentDestination: async (input) => {
      return destination(input, await source(input.artifactID))
    },
    // The artifact may be gone by the time of the tap, so this never requires it.
    resolveVisitorAlert: (input) => alert(input),
    stopPublicLink: async (input) => {
      const record = await check(input)
      if (input.generation !== undefined && record?.generation !== input.generation)
        throw new Error("The public link generation changed. Review it before stopping it.")
      if (input.expectedRelease !== undefined) {
        if (!record || !generationID.test(input.expectedRelease))
          throw new Error("This server cannot stop a specific release without a verified public link.")
        // Older Workers ignore unknown fields on ordinary Stop. A distinct operation must fail closed there.
        try {
          const answer = await authority("stopExpectedRelease", { ...input, generation: record.generation })
          if (answer?.stopped === true) return { stopped: true }
        } catch (error) {
          if (error?.status === 409) throw new Error("The public release changed. Review it before stopping it.")
          if (error?.status !== 400 && error?.status !== 404) throw error
        }
        throw new Error("This server cannot stop a specific release. Refresh sharing settings.")
      }
      return record ? authority("stop", { ...input, generation: record.generation }) : { stopped: false }
    },
  }
}
