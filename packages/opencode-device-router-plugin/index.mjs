// DeviceRouter for Unbound: a browser sign-in and compact tools that rent, drive, and return remote iOS/Android devices.
// One agent-device runtime and daemon are shared by every open folder, and every rental has time and money limits.
import { randomUUID } from "node:crypto"
import { DeviceRouter, INTEGRATION_ID, METHOD_ID, dateLabel } from "./device-router.mjs"

const PLUGIN = "unbound.device-router"
const sharedKey = Symbol.for(PLUGIN)
const shared = globalThis[sharedKey] ??= { bootId: randomUUID(), runtime: null, swept: null, copies: new Set() }

const object = (properties, required = Object.keys(properties)) => ({ type: "object", additionalProperties: false, required, properties })
const string = (description, extra = {}) => ({ type: "string", description, ...extra })
const output = { type: "object", additionalProperties: true, properties: { ok: { type: "boolean" }, status: { type: "string" }, message: { type: "string" } } }

const RENT_DESCRIPTION = `DeviceRouter: rent a remote iOS simulator or Android emulator, drive it, take screenshots, and return it. A connection alone does not allow spending: call rent only after the user has agreed to a time and money cap, and pass that cap as max_usd (required, no default) and minutes (5 or more, required, no default). Each rental needs a unique job name. A rental is billed until it is returned: release it with device_router action release when done; it is also returned at its deadline, when this conversation's turn ends, if the worker fails, or if the server restarts. The cost comes back on release and from device_router action cost.

Actions:
- status: is DeviceRouter signed in, when does the sign-in end, and which devices are rented or recently returned with costs. No spending.
- list: devices, iOS/Android versions, vendors and price per minute from DeviceRouter. No spending. Filter with platform if needed.
- rent: rent one device. Requires name, max_usd, minutes; optional platform (ios default), vendor, device, os, needs (for example ["app-install"]). Returns the rental, its deadline, and timing. Nothing is rented without max_usd.
- release: return the rented device named name and report its charge.
- cost: read the charge for name, or all recent rentals when name is omitted.

If DeviceRouter isn't signed in, has no access, or has no balance, the result says so in status and message. Treat status signed_out / no_access / no_balance / needs_account as the real reason and tell the user exactly what it says.`

const DEVICE_DESCRIPTION = `DeviceRouter: use a device already rented with device_router action rent. Pass the rental name and an action:
- install: install a simulator .app build; needs path (on this server; relative to this project) and optional app bundle id.
- open: launch an app by bundle id (app) or open a URL (url).
- snapshot: read the screen as an accessibility tree with refs (@e1 ...). Use refs in press/fill; take a new snapshot after every change.
- screenshot: save a PNG; optional path (default is inside DeviceRouter's state folder) and return its path.
- press: tap a ref or selector in target.
- fill: replace text in target with text (for example a pairing link or a field).
- type: append text to the focused field (if the provider does not support type, fill with the full text instead).
- scroll: direction up/down/left/right/top/bottom/refresh, optional amount and until selector.
- orientation: value portrait, landscape-left, landscape-right or portrait-upside-down.
- fold: pose closed, half-open or open (only where the provider supports foldable pose).
- close: stop the app on the device; the device stays rented until release.
This tool never rents or changes the budget.`

function ok(output) { const value = { ok: true, ...output }; return { output: value, content: JSON.stringify(value) } }
function fail(output) { const value = { ok: false, ...output }; return { output: value, content: JSON.stringify(value) } }

export default {
  id: PLUGIN,
  async setup(ctx) {
    const options = ctx.options ?? {}
    if (!shared.runtime) {
      shared.runtime = new DeviceRouter(options)
      shared.runtime.bootId = shared.bootId
    }
    const runtime = shared.runtime
    const directory = ctx.location?.directory ?? ctx.location?.worktree ?? undefined

    await ctx.integration.transform((integrations) => {
      integrations.update(INTEGRATION_ID, (integration) => { integration.name = "DeviceRouter" })
      integrations.method.update({
        integrationID: INTEGRATION_ID,
        method: { id: METHOD_ID, type: "oauth", label: "Sign in" },
        authorize: async () => {
          const started = await runtime.beginSignIn()
          return { mode: "auto", url: started.url, instructions: started.instructions, callback: started.poll }
        },
        refresh: (credential) => runtime.refreshCredential(credential),
        revoke: async () => await runtime.signOut(),
        label: (credential) => dateLabel(credential?.expires),
      })
    })

    // Old rentals are swept once per server process, before this process can rent anything new.
    if (!shared.swept) {
      shared.swept = runtime.sweepOnStartup().catch(() => {})
      runtime.sweepDone = shared.swept
    }

    await ctx.tool.transform((tools) => {
      tools.add({
        name: "device_router",
        description: RENT_DESCRIPTION,
        options: { codemode: {} },
        input: object({
          action: string("status, list, rent, release or cost", { enum: ["status", "list", "rent", "release", "cost"] }),
          name: string("Job name for the rental; required for rent, release and cost when reading one rental. Letters, numbers, dots, dashes or underscores, 1 to 64."),
          platform: string("ios (default), android or harmonyos", { enum: ["ios", "android", "harmonyos"] }),
          minutes: { type: "integer", minimum: 5, maximum: 1440, description: "Rental time limit in minutes (5 or more). Required for rent." },
          max_usd: { type: "string", pattern: "^\\d+(\\.\\d{1,6})?$", description: "Most this rental may charge, in US dollars. Required for rent; set it to the cap the user agreed to." },
          vendor: string("Optional provider id, such as revyl, limrun or runcloud. Omit to let DeviceRouter choose the lowest price that fits."),
          device: string("Optional device model id, such as iphone-duo or iphone-17e."),
          os: string("Optional OS version, such as iOS 27 or iOS 26."),
          needs: { type: "array", items: { type: "string" }, description: "Optional capabilities, such as app-install." },
        }, ["action"]),
        output,
        execute: async (input, call) => {
          try {
            if (input.action === "status") return ok(await runtime.status())
            if (input.action === "list") return ok(await runtime.list(input))
            if (input.action === "rent") {
              if (runtime.sweepDone) await runtime.sweepDone
              const result = await runtime.rent(input, call)
              return result.ok ? ok(result) : fail(result)
            }
            if (input.action === "release") {
              if (!input.name) return fail({ status: "error", message: "release needs the rental name." })
              const result = await runtime.release(String(input.name), "requested")
              return result.ok ? ok(result) : fail(result)
            }
            if (input.action === "cost") return ok(await runtime.cost(input))
            return fail({ status: "error", message: "Unknown action." })
          } catch (error) {
            return fail({ status: "error", message: String(error?.message || error) })
          }
        },
      })
      tools.add({
        name: "device_router_device",
        description: DEVICE_DESCRIPTION,
        options: { codemode: {} },
        input: object({
          name: string("Name of the rented device, as passed to device_router action rent."),
          action: string("install, open, snapshot, screenshot, press, fill, type, scroll, orientation, fold or close", { enum: ["install", "open", "snapshot", "screenshot", "press", "fill", "type", "scroll", "orientation", "fold", "close"] }),
          app: string("App bundle id, for example com.example.app, or the bundle id passed to install."),
          path: string("Local .app build path for install (relative to this project), or PNG output path for screenshot."),
          url: string("URL or deep link to open."),
          target: string("Snapshot ref (for example @e7) or selector for press and fill."),
          text: string("Text to enter for fill or type."),
          direction: string("Scroll direction: up, down, left, right, top, bottom or refresh."),
          amount: { type: "number", description: "Optional scroll distance as a fraction of the screen." },
          until: string("Optional selector to scroll until visible."),
          value: string("Orientation value for orientation.", { enum: ["portrait", "landscape-left", "landscape-right", "portrait-upside-down"] }),
          pose: string("Pose for fold.", { enum: ["closed", "half-open", "open"] }),
          settle: { type: "boolean", description: "Wait for the screen to settle and return the diff (default true for press, fill and scroll)." },
          timeout_ms: { type: "integer", minimum: 1000, maximum: 300000, description: "Optional startup timeout for open." },
        }, ["name", "action"]),
        output,
        execute: async (input, call) => {
          try {
            const result = await runtime.device({ ...input, signal: call?.signal }, directory)
            return result.ok ? ok(result) : fail(result)
          } catch (error) {
            return fail({ status: "error", message: String(error?.message || error) })
          }
        },
      })
    })

    // Keep the connection and cleanup in step with OpenCode, whichever folder is open.
    const stop = new AbortController()
    const cleanups = []
    const active = async () => {
      try { return await ctx.integration.connection.active(INTEGRATION_ID) } catch { return undefined }
    }
    const credentialWatch = (async () => {
      let timer = null
      for await (const event of ctx.event.subscribe({ types: ["credential.updated", "credential.switched", "credential.removed"], signal: stop.signal })) {
        const id = event.data?.integrationID
        if (id !== undefined && id !== INTEGRATION_ID) continue
        if (timer) clearTimeout(timer)
        timer = setTimeout(async () => {
          timer = null
          try {
            const live = await active()
            if (!live && event.type !== "credential.updated") await runtime.signOut()
            else if (!live) {
              // The credential may have been removed by another path; check once more.
              await new Promise((resolve) => setTimeout(resolve, 100))
              if (!await active()) await runtime.signOut()
            }
          } catch {}
        }, 120)
        timer.unref?.()
      }
    })().catch(() => {})
    const sessionWatch = (async () => {
      // OpenCode reports a finished run as session.execution.*; older builds used session.idle / session.error.
      const types = ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.idle", "session.error", "session.deleted"]
      for await (const event of ctx.event.subscribe({ types, signal: stop.signal })) {
        const sessionID = event.data?.sessionID ?? event.data?.info?.id
        if (!sessionID) continue
        const reason = event.type === "session.execution.failed" || event.type === "session.error" ? "worker_failed"
          : event.type === "session.execution.interrupted" ? "worker_stopped"
          : event.type === "session.deleted" ? "session_deleted" : "session_ended"
        runtime.releaseSession(sessionID, reason).catch(() => {})
      }
    })().catch(() => {})
    cleanups.push(stop, credentialWatch, sessionWatch)
    let closed = false
    const close = () => {
      if (closed) return
      closed = true
      stop.abort()
      shared.copies.delete(close)
    }
    shared.copies.add(close)
    return close
  },
}

export { DeviceRouter, INTEGRATION_ID, METHOD_ID, dateLabel }
