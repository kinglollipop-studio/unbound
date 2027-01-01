// Emoji reactions between the owner and the agent. OpenCode stores both. The agent's is an ordinary tool call, and the
// owner's is a synthetic message the app adds, with the message it is about in `unbound.reaction`.

import { FROM } from "./senders.mjs";

export const REACTION = "unbound.reaction";

/** The owner reacted to a reply. */
export const isReaction = (message) => message.type === "synthetic" && message.metadata?.source === "unbound-reaction";
/** A thumbs up or down on a question, which the app sends as the owner's answer. */
export const isAnswer = (message) => isReaction(message) && message.metadata[REACTION]?.answer === true;

/** The emoji as phones draw it, or undefined for anything else. */
export function emojiOf(text) {
  const emoji = String(text).trim();
  return [emoji, `${emoji}\uFE0F`].find((one) => /^\p{RGI_Emoji}$/v.test(one));
}

const isSessionID = (value) => typeof value === "string" && /^ses_[A-Za-z0-9_-]+$/.test(value);
/** Stock's cross-session receipt or the role plugin's explicit sender. The owner's mark always wins. */
export const fromAgent = (message) => {
  if (message.type !== "user" || message.metadata?.["unbound.owner"] === true) return false;
  const origin = message.metadata?.sessionOrigin?.sessionID;
  const sender = message.metadata?.[FROM];
  return isSessionID(origin) || (sender?.kind === "agent" && isSessionID(sender.sessionID));
};
/** Something the owner typed, not a message from another agent. */
export const fromOwner = (message) => message.type === "user" && (message.metadata?.["unbound.owner"] === true ||
  (!message.metadata?.[FROM] && !message.metadata?.sessionOrigin));

// A worker that has only heard from agents has no target for react. Check the same
// retained history as execute, not just the last turn: the owner can write directly
// in a task, and a later return must not take away that target or change the prefix.
export function filterWorkerReactions(ctx) {
  const last = new Map();
  return async ({ sessionID, messages, tools }) => {
    if (!tools?.react) return;
    // Don't infer absence from projected IDs: attachment-only input can be omitted
    // and a background summary can use a slice from before the owner wrote.
    let offer = messages.some((message) => message.role === "user" && message.metadata?.["unbound.owner"] === true);
    if (!offer) {
      const history = await ctx.session.context({ sessionID }).catch(() => undefined);
      // Only an outage reuses a decision. With no prior decision, keep the tool.
      offer = Array.isArray(history) ? history.some(fromOwner) : last.get(sessionID);
    }
    if (offer === undefined) return;
    last.delete(sessionID);
    last.set(sessionID, offer);
    if (last.size > 200) last.delete(last.keys().next().value);
    if (!offer) delete tools.react;
  };
}

export async function setupReactions(ctx) {
  await ctx.tool.transform((editor) => editor.add({
    name: "react",
    // Claude Code's own instructions, which come with the Claude Agent provider, forbid emojis unless the user asks for them.
    description: "Put one emoji on the owner's message, so they see at once that it landed. When a message from the owner sets you to work, such as a go-ahead, an instruction or a correction, make this your very first call, before you look anything up, also when the message arrives in the middle of other work: 👍 for a go-ahead or an instruction, 👀 for something to look into. Make your next tool calls in the same step. Also react, with an emoji that fits, when they thank or praise you, or share news or a feeling. A message that only asks something needs none. Give a message one at most, and leave messages from other agents alone. The owner asked for these reactions, so a general rule against emojis doesn't cover them. A reaction never replaces an answer or a result, so also reply in words. An emoji from the owner is feedback, or a yes or no to your question, but never approval to spend money, delete something for good, or send or publish as the owner: get that in words.",
    options: { codemode: false },
    input: {
      type: "object",
      required: ["emoji"],
      properties: {
        emoji: { type: "string", description: "A single emoji." },
        words: { type: "string", description: "Only for an earlier message: a few words copied exactly from it. Default: the owner's latest message." },
      },
      additionalProperties: false,
    },
    output: { type: "object" },
    execute: async (input, { sessionID }) => {
      const emoji = emojiOf(input.emoji);
      if (!emoji) throw new Error("Use a single emoji.");
      const words = input.words?.trim();
      const message = (await ctx.session.context({ sessionID })).findLast((one) => fromOwner(one) && (!words || one.text.includes(words)));
      if (!message) throw new Error(words ? "No recent message from the owner has those words. Copy them exactly, or leave them out for the latest message." : "There is no message from the owner to react to.");
      const output = { emoji, messageID: message.id };
      return { output, metadata: { [REACTION]: output }, content: "The owner sees it on their message." };
    },
  }));
}
