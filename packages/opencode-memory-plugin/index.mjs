import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { afterDelivery } from "./after-delivery.mjs";

const texts = (message) => (message.content ?? []).filter((part) => part.type === "text" && part.text?.trim());

/** A conversation without its steps: what was asked, and the answer that ended each turn. */
export function essence(messages) {
  const kept = [];
  let answer;
  const close = () => { if (answer) kept.push(answer); answer = undefined; };
  for (const message of messages) {
    if (message.type === "user") { close(); kept.push(message); }
    else if (message.type === "assistant" && texts(message).length) answer = { ...message, content: texts(message) };
  }
  close();
  return kept;
}

/** Puts the reports of workers into the conversation they came back to. Hindsight only reads what the owner and the agent say, and would leave them out. */
export function withReports(messages) {
  return messages.map((message) => {
    if (message.type !== "synthetic" || message.metadata?.source !== "subagent") return message;
    const body = String(message.text ?? "").replace(/^<background-result [^\n]*\n/, "").replace(/\n<\/background-result>\s*$/, "");
    return { type: "assistant", time: message.time, content: [{ type: "text", text: `Report from a worker${message.description ? ` ("${message.description}")` : ""}:\n${body}` }] };
  });
}

/** What Hindsight reads of a conversation. An empty list is not saved. */
export async function remembered(ctx, sessionID, messages) {
  // When it can't be told whose conversation this is, all of it is kept.
  const parent = await ctx.session.get({ sessionID }).then((session) => session?.parentID, () => undefined);
  if (!parent) return withReports(messages);
  // A worker's report is saved where it was sent. What the owner told a worker is nowhere else.
  return messages.some((message) => message.type === "user" && message.metadata?.["unbound.owner"]) ? essence(messages) : [];
}

// Hindsight 0.10.1 checks these types *after* every folder's copy has decoded every event.
// Ask OpenCode to filter first. A new version may act on other events, so do not guess.
const memoryEvents = [
  "session.idle", "session.execution.succeeded", "session.execution.failed",
  "session.execution.interrupted", "session.compaction.ended",
];

export function adapted(ctx, manifest) {
  const context = async (input) => remembered(ctx, input.sessionID, await ctx.session.context(input));
  const reviewed = manifest?.name === "@vectorize-io/hindsight-coding-agents" && manifest.version === "0.10.1";
  const session = Object.create(ctx.session, { context: { value: context } });
  const api = Object.create(ctx, { session: { value: session } });
  if (reviewed) {
    if (typeof ctx.session.hook === "function") {
      const delivery = afterDelivery(ctx);
      Object.defineProperties(session, {
        hook: { value: delivery.hook },
        synthetic: { value: delivery.synthetic },
      });
    }
    const subscribe = (input) => ctx.event.subscribe(input?.types?.length ? input : { ...input, types: memoryEvents });
    Object.defineProperty(api, "event", { value: Object.create(ctx.event, { subscribe: { value: subscribe } }) });
  }
  return api;
}

export default {
  // The name Hindsight uses itself, so that everything that looks for it still finds it.
  id: "hindsight-opencode2",
  async setup(ctx) {
    if (!ctx.options?.package) throw new Error('unbound memory: set "package" to the folder of @vectorize-io/hindsight-coding-agents');
    const { default: hindsight } = await import(pathToFileURL(join(ctx.options.package, "index.js")).href);
    const manifest = await readFile(join(ctx.options.package, "package.json"), "utf8").then(JSON.parse).catch(() => null);
    return hindsight.setup(adapted(ctx, manifest));
  },
};
