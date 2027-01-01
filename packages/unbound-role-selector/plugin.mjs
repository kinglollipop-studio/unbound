import pkg from "./package.json" with { type: "json" };
import { OWN, editBase, hasHarness } from "./base.mjs";
import { setupApprovals } from "./approvals.mjs";
import { setupDialogue } from "./compaction.mjs";
import { setupFinish } from "./finish.mjs";
import { setupMemory } from "./memory.mjs";
import { checkSaved } from "./notes.mjs";
import { setupPlaces } from "./places.mjs";
import { setupPictures } from "./pictures.mjs";
import { setupProjects } from "./projects.mjs";
import { setupRepositories } from "./repositories.mjs";
import { setupReactions } from "./reactions.mjs";
import { setupSenders } from "./senders.mjs";
import { checkPrompt, quietFor, setupUpdates } from "./updates.mjs";

const updatesRpc = {
  id: "unbound.role-selector",
  events: {},
  methods: {
    getOpenUpdates: { input: { type: "object", additionalProperties: false }, output: { type: "object", additionalProperties: true } },
    getInstructions: { input: { type: "object", additionalProperties: false }, output: { type: "object", additionalProperties: true } },
    addUpdate: {
      input: {
        type: "object",
        properties: {
          sessionID: { type: "string" }, kind: { enum: ["needs_you", "stalled"] }, key: { type: "string", minLength: 1 },
          note: { type: "string" }, title: { type: "string" },
        },
        required: ["sessionID", "kind", "key", "note"], additionalProperties: false,
      },
      output: { type: "object", additionalProperties: true },
    },
    markUpdatesTold: {
      input: { type: "object", properties: { ids: { type: "array", items: { type: "string" } } }, required: ["ids"], additionalProperties: false },
      output: { type: "object", additionalProperties: true },
    },
  },
};

const open = { type: "object", additionalProperties: true };
const fallbackRpc = { id: "unbound.fallback", events: {}, methods: { getPauses: { input: { type: "object" }, output: { type: "object" } } } };
const proactiveRpc = { id: "unbound.proactive", events: {}, methods: { getBackground: { input: open, output: open } } };

/** An optional small model that reads a reply when its wording doesn't obviously cover an update. */
function checker(ctx, model) {
  if (!model) return void console.info("unbound updates: no checker model set, so replies are matched by wording only");
  return async (item, reply) => {
    const prompt = checkPrompt(item, reply);
    const late = new Promise((_, reject) => setTimeout(() => reject(new Error("no answer in 8 seconds")), 8000).unref?.());
    const result = await Promise.race([ctx.experimental.generate.text({ model, prompt }), late])
      .catch((error) => void console.error("unbound updates: the checker failed:", error?.message ?? error));
    return /^\W*yes\b/i.test(result?.text ?? "");
  };
}

/**
 * OpenCode fails the owner's message when a plugin's hook throws. Nothing here is worth that, so an error is only logged.
 * A new object that inherits the rest, because OpenCode may freeze the one it hands over.
 */
export function guarded(ctx) {
  const domains = ["session", "tool", "shell", "permission"].filter((name) => typeof ctx[name]?.hook === "function");
  return Object.create(ctx, Object.fromEntries(domains.map((name) => [name, {
    value: Object.create(ctx[name], {
      hook: {
        value: (event, run, ...rest) => ctx[name].hook(event, async (input) => {
          try {
            return await run(input);
          } catch (error) {
            console.error(`unbound ${name} ${event}:`, error?.message ?? error);
          }
        }, ...rest),
      },
    }),
  }])));
}

/**
 * The plugin around two role texts: coordinators get one, their workers the other. This package holds the owner's own
 * texts. `opencode-coordinator-plugin` packs this code with general ones for new users. `base` is the default for that option.
 */
export const rolePlugin = ({ id, coordinator, worker, base = "own", notesBySession = false }) => ({
  id,
  async setup(original) {
    const ctx = guarded(original);
    // "edits", "own" or false: see base.mjs.
    const baseMode = ctx.options?.base ?? base;
    // OpenCode's plugin storage holds the conversation, so a failure here must leave the role instructions working.
    let dialogue;
    // A summary request only reuses the prompt cache when it starts exactly like a normal one, so treat them the same.
    for (const name of ["context", "compaction", "generate"]) {
      await ctx.session.hook(name, async (event) => {
        const session = await ctx.session.get({ sessionID: event.sessionID }).catch(() => undefined);
        if (!session) return;
        const text = session.parentID ? worker : coordinator;
        const role = session.parentID ? "worker" : "coordinator";
        // An agent with a prompt of its own, such as Explore, keeps it on every model.
        const general = typeof event.system[0]?.text !== "string" || hasHarness(event.system[0].text);
        if (baseMode) editBase(event.system, role, baseMode);
        event.system.push({ type: "text", text });
        // OpenCode's Claude Agent provider copies the instructions before this hook runs, so add the role to its copy too.
        const copied = event.options?.claudeCodeInstructions;
        if (typeof copied === "string") {
          event.options.claudeCodeInstructions = [copied, baseMode === "own" && general && OWN[role], text].filter(Boolean).join("\n\n");
        }
        await dialogue?.add(event, session, name === "compaction");
      });
    }
    if (ctx.options?.dialogue !== false) {
      dialogue = await setupDialogue(ctx, { notesBySession }).catch((error) => void console.error("unbound compaction:", error?.message ?? error));
    }

    // Without this, OpenCode's rules simply ask about every command they list.
    if (ctx.options?.approvals !== false) {
      await setupApprovals(ctx).catch((error) => void console.error("unbound approvals:", error?.message ?? error));
    }

    if (ctx.options?.memory !== false) {
      await setupMemory(ctx).catch((error) => void console.error("unbound memory:", error?.message ?? error));
    }

    if (ctx.options?.senders !== false) {
      await setupSenders(ctx).catch((error) => void console.error("unbound senders:", error?.message ?? error));
    }

    if (ctx.options?.places !== false) {
      await setupPlaces(ctx, { notesBySession }).catch((error) => void console.error("unbound places:", error?.message ?? error));
    }

    if (ctx.options?.projects !== false) {
      await setupProjects(ctx).catch((error) => void console.error("unbound projects:", error?.message ?? error));
    }

    if (ctx.options?.repositories !== false) {
      await setupRepositories(ctx).catch((error) => void console.error("unbound repositories:", error?.message ?? error));
    }

    if (ctx.options?.pictures !== false) {
      await setupPictures(ctx).catch((error) => void console.error("unbound pictures:", error?.message ?? error));
    }

    // Off until the owner's app shows reactions. Until then the agent would react where nobody sees it.
    if (ctx.options?.reactions === true) {
      await setupReactions(ctx).catch((error) => void console.error("unbound reactions:", error?.message ?? error));
    }

    // Works with the list of updates below, so a conversation never gets two notes at once.
    const finish = ctx.options?.finish === false ? undefined
      : await setupFinish(ctx).catch((error) => void console.error("unbound finish:", error?.message ?? error));

    const options = ctx.options?.updates ?? {};
    if (options.enabled === false) return dialogue?.stop;
    try {
      // The owner's quiet hours live in the Proactive plugin. Without it there are none.
      const quiet = async () => quietFor((await ctx.rpc(proactiveRpc).getBackground({})).settings);
      // The Fallback plugin stops a worker while the owner waits for a plan's reset, and continues it afterwards.
      const paused = async (sessionID) => (await ctx.rpc(fallbackRpc).getPauses({})).pauses.some((pause) => pause.sessionID === sessionID);
      const saved = ctx.options?.places !== false && ((input) => checkSaved(ctx, input, notesBySession));
      const updates = await setupUpdates(ctx, { quiet, paused, finish, saved, ...options }, checker(ctx, options.checker));
      await ctx.rpc.register(updatesRpc, {
        getOpenUpdates: async () => ({
          items: (await updates.open()).map(({ id, coordinatorID, taskID, title, kind, at, told }) => ({ id, coordinatorID, taskID, title, kind, at, told })),
        }),
        // The context report can't list this text, because the hook above adds it later. The app shows it from here.
        getInstructions: async () => ({ version: pkg.version, ...(baseMode === "own" ? { coordinator: `${OWN.coordinator}\n\n${coordinator}`, worker: `${OWN.worker}\n\n${worker}` } : { coordinator, worker }) }),
        addUpdate: async (finding) => ({ added: await updates.add(finding) }),
        markUpdatesTold: async ({ ids }) => (await updates.markTold(ids), {}),
      });
      return () => (updates.stop(), dialogue?.stop());
    } catch (error) {
      // The role instructions above must keep working even if this part can't start.
      console.error("unbound updates:", error?.message ?? error);
      return dialogue?.stop;
    }
  },
});
