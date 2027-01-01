// OpenCode stores what a coordinator tells its worker, and what one conversation sends another, like something the owner
// typed. This notes the real sender on the message, so an app can show it differently.

export const FROM = "unbound.from";
const OWNER = "unbound.owner";

export async function setupSenders(ctx) {
  // The worker may run in another folder, which has its own copy of this plugin.
  const calls = (globalThis[Symbol.for("unbound.senders")] ??= new Map());

  await ctx.tool.hook("execute.before", (event) => {
    if (event.tool !== "subagent" || typeof event.input?.prompt !== "string") return;
    calls.set(event.id, { sessionID: event.sessionID, prompt: event.input.prompt });
    if (calls.size > 200) calls.delete(calls.keys().next().value);
  });

  await ctx.tool.hook("execute.after", (event) => {
    // A call that sent its message is forgotten there. One that failed would leave its text behind.
    if (event.status !== "completed") calls.delete(event.id);
  });

  // Other plugins, such as Hindsight's, add a message beside this one. An idle conversation would start on that one alone
  // and get the queued text only in a second turn. With nothing to wait for, sending it at once is the same.
  // If another turn starts while such a plugin still looks something up, the message joins that turn, whole and beside its addition.
  async function unqueue(event) {
    if (event.delivery !== "queue") return;
    try {
      const messages = await ctx.session.context({ sessionID: event.sessionID });
      const last = (Array.isArray(messages) ? messages : messages.data).at(-1);
      if (!last || last.type === "idle") event.delivery = "steer";
    } catch (error) {
      console.error("unbound senders:", error?.message ?? error);
    }
  }

  await ctx.session.hook("prompt", async (event) => {
    await unqueue(event);
    try {
      if (event.metadata?.[OWNER] === true) return;
      let sender = event.metadata?.sessionOrigin?.sessionID;
      if (!sender) {
        const { parentID } = await ctx.session.get({ sessionID: event.sessionID });
        if (!parentID) return;
        const call = [...calls].find(([, { sessionID, prompt }]) => sessionID === parentID && event.prompt.text.endsWith(prompt));
        if (!call) return;
        calls.delete(call[0]);
        sender = parentID;
      }
      const name = (await ctx.session.get({ sessionID: sender }).catch(() => undefined))?.title;
      event.metadata = { ...event.metadata, [FROM]: { kind: "agent", sessionID: sender, ...(name ? { name } : {}) } };
    } catch (error) {
      // The message matters more than its label.
      console.error("unbound senders:", error?.message ?? error);
    }
  });
}
