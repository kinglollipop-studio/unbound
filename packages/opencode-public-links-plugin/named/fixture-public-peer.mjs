// Stock integration fixture only: add the real public provider and owner RPC
// beside the named provider, backed by invented loopback publication state.
import { guardedPublisher } from "../guarded-publisher.mjs"
import { readNativeArtifact } from "../public-owner.mjs"
import { installPublicOwner } from "../public-runtime.mjs"

const publications = new Map()
const authority = async (operation, body) => {
  const id = body.publicationID
  const current = publications.get(id)
  if (operation === "reserve" && !current) {
    publications.set(id, { ...body, state: "reserved" })
    return {}
  }
  if (operation === "record") return current
  if (operation === "seal" && current?.release === body.release) return {}
  if (operation === "activate" && current?.release === body.release && current.generation === body.generation) {
    current.state = "active"
    return {}
  }
  if (operation === "settings" && current?.state === "active") {
    return { state: "active", allowComments: false, release: current.release }
  }
  if (operation === "commentExists") {
    return { exists: current?.state === "active" && current.artifactID === body.artifactID &&
      current.release === body.release && body.id === "1" }
  }
  throw new Error("Unexpected fixture operation: " + operation)
}
authority.watch = () => Object.assign(new EventTarget(), { close() {} })

export default {
  id: "unbound.public-links",
  async setup(ctx) {
    const origin = ctx.options.openCodeOrigin
    const native = readNativeArtifact(origin, "Basic " + Buffer.from("opencode:" + process.env.OPENCODE_PASSWORD).toString("base64"))
    const runtime = await installPublicOwner(ctx, { authority, native, identity: origin })
    const create = async ({ guard }) => ({ url: guard.shell + "/", receipt: { script: guard.release } })
    const base = {
      id: "cloudflare", name: "Fixture", capabilities: ["static"], audiences: ["public"], defaultAudience: "public",
      prompt: "Loopback fixture", destination: async () => "fixture", create, update: (_, next) => create(next), delete: async () => {},
    }
    const publisher = guardedPublisher(base, {
      authority, native, scope: ctx.location.directory, domain: "example.invalid", controlWorker: "fixture",
      storage: ctx.storage, wake: runtime.wake, namespace: runtime.namespace, review: runtime.review,
    })
    runtime.setCleanup(publisher.cleanup)
    await ctx.experimental.artifact.transform(editor => editor.add(publisher))
    return runtime.dispose
  },
}
