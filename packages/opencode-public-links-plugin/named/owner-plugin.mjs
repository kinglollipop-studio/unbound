import { readNativeArtifact } from "../public-owner.mjs"
import { namedAuthority, readNamedFile } from "./owner-connection.mjs"
import { installNamedFeedback, namedFeedbackTransport } from "./named-feedback.mjs"
import { NamedSharingProblem, namedDeleteRevocations, namedMethods, stopAfterNativeDelete } from "./producer.mjs"
import { injectWorkspace } from "./workspace.mjs"

const text = { type: "string" }
const flag = { type: "boolean" }
const number = { type: "number" }
const nullable = (schema) => ({ anyOf: [schema, { type: "null" }] })
const choices = (...values) => ({ enum: values })
const object = (properties, required = Object.keys(properties)) => ({
  additionalProperties: false, type: "object", properties, required,
})
const list = (items) => ({ type: "array", items })
const role = choices("view", "comment")
const recipients = list(object({ email: text, role, scope: text, state: choices("active", "pending") }))
const shareCore = { id: text, url: text, release: text, version: text, allowComments: flag, recipients }
const share = object({ share: object({ ...shareCore, sourceUpdatedAt: number, sourceDigest: text, sourceVersion: number },
  Object.keys(shareCore)),
  stoppedVersion: text, problem: text }, [])
const identity = object({ artifactID: text })
const anchor = object({ x: number, y: number, width: number, height: number, label: text,
  path: text, dx: number, dy: number, signature: text }, ["x", "y", "width", "height"])
const commentState = choices("open", "done")
const comment = object({ id: text, publicationID: text, author: text, verifiedEmail: text, text, createdAt: text,
  release: text, entry: text, anchor, state: commentState, version: number },
  ["id", "publicationID", "author", "verifiedEmail", "text", "createdAt", "release", "entry", "state"])
const commentKey = { artifactID: text, publicationID: text, release: text, commentID: text }
const sourceReview = { artifactID: text, sourceUpdatedAt: number, sourceDigest: text, sourceVersion: number }
const requiredReview = ["artifactID", "sourceUpdatedAt", "sourceDigest"]
export const namedRPC = {
  id: "unbound.named-links",
  methods: {
    namedLinkCapabilities: { input: object({}), output: object({ available: flag }) },
    namedLinkState: { input: identity, output: share },
    prepareNamedLink: { input: object(sourceReview, requiredReview), output: object({ ready: flag, problem: text }, []) },
    publishNamedLink: {
      input: object({ ...sourceReview, expectedVersion: text, restoreRecipients: flag }, requiredReview),
      output: share,
    },
    manageNamedLink: {
      input: object({ artifactID: text, expectedVersion: text, operation: choices("invite", "role", "remove", "comments", "stop"),
        email: text, role, scope: text, allowComments: flag, retainRecipients: flag }, ["artifactID", "expectedVersion", "operation"]),
      output: share,
    },
    namedLinkComments: {
      input: object({ artifactID: text, before: text }, ["artifactID"]),
      output: object({ comments: list(comment), nextBefore: text, problem: text }, ["comments"]),
    },
    setVisitorCommentState: {
      input: object({ ...commentKey, expectedState: commentState, state: commentState }),
      output: object({ comment, problem: text }, []),
    },
    readVisitorComment: { input: object(commentKey),
      output: object({ status: choices("current", "deleted"), comment: nullable(comment), problem: text }, []) },
    resolveVisitorCommentDestination: { input: object(commentKey), output: object({ sessionID: text, sourceSessionID: text, problem: text }, []) },
    resolveVisitorAlert: {
      input: object({ pushID: text, sessionID: text }),
      output: object({ pushID: text, sessionID: text, artifactID: text, directory: text, sourceSessionID: text,
        comment: nullable(comment), commentDeleted: flag, problem: nullable(text) }, []),
    },
  },
  events: { visitorCommentsChanged: { schema: identity } },
}

export default {
  id: namedRPC.id,
  async setup(ctx) {
    const directory = ctx.location?.directory
    if (!directory || ctx.location.workspaceID) return
    const settings = await readNamedFile(ctx.options?.namedFile)
    if (!settings) return
    const password = process.env.OPENCODE_SERVER_PASSWORD ?? process.env.OPENCODE_PASSWORD
    const username = process.env.OPENCODE_SERVER_USERNAME ?? process.env.OPENCODE_USERNAME ?? "opencode"
    if (!password || typeof ctx.options?.openCodeOrigin !== "string") return
    let native
    try {
      native = readNativeArtifact(ctx.options.openCodeOrigin, "Basic " + Buffer.from(`${username}:${password}`).toString("base64"))
    } catch { return }
    const { packNamed } = await import("./pack.mjs")
    let rpc
    const feedback = installNamedFeedback(ctx, {
      authorityID: settings.authorityID, transport: namedFeedbackTransport(settings), native,
      emit: async (payload) => {
        if (!rpc) throw new Error("Named comment events are not registered")
        await rpc.events.emit("visitorCommentsChanged", payload)
      },
    })
    const authority = namedAuthority(settings)
    const deletions = namedDeleteRevocations({ storage: ctx.storage, namespace: settings.authorityID,
      directory, native, authority })
    const producer = {
      directory, namespace: settings.authorityID, native, authority, revocations: deletions,
      pack: async (entry, files) => injectWorkspace(await packNamed(entry, files)),
      recordRelease: feedback.recordRelease, confirmRelease: feedback.confirmRelease,
      receiptFor: feedback.receiptFor, sourceForRelease: feedback.sourceForRelease, alertDestination: feedback.alertDestination,
      commentDestination: async (input) => {
        if (!await feedback.confirmRelease(input)) return
        return feedback.receiptFor(input)
      },
    }
    const methods = namedMethods(producer)
    const handlers = Object.fromEntries(Object.entries(methods).map(([method, handle]) =>
      [method, async (input) => {
        try { return await handle(input) }
        catch (error) {
          const problem = error instanceof NamedSharingProblem ? error.message : "Unbound couldn’t verify private sharing."
          return method === "namedLinkComments" ? { comments: [], problem } : { problem }
        }
      }]))
    try {
      rpc = await ctx.rpc.register(namedRPC, handlers)
      await ctx.tool.hook("execute.after", async (event) => {
        if (event.tool !== "opencode_artifact_delete" || event.status !== "completed") return
        const id = event.result?.output?.id ?? event.input?.id
        let notice
        try {
          if (await stopAfterNativeDelete(producer, id)) notice = "Its link for specific people was closed."
        } catch {
          notice = "Unbound couldn’t confirm that its link for specific people closed. Tell the owner."
        }
        if (notice) event.result = { ...event.result, output: { ...event.result?.output, namedPage: notice } }
      })
      deletions.start()
    } catch (error) {
      feedback.dispose()
      deletions.dispose()
      throw error
    }
    return () => {
      feedback.dispose()
      deletions.dispose()
    }
  },
}
