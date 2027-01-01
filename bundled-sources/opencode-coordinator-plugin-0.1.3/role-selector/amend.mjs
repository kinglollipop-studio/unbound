// Lets an agent bring one of its own earlier messages up to date. OpenCode can't change a stored message, so the change is
// kept with the call that made it, and the app draws it over the old words.

export const AMEND = "update_message";
export const KEY = "unbound.update";

const DESCRIPTION = `Crosses out something you wrote earlier in this conversation and shows the owner how it stands now, in the same place. Use it when an old message would mislead them: a request for approval they have given, a question that is settled, a state that has changed, a mistake. It sends nothing and alerts nobody, so what they need to hear now still goes in a message. Don't use it to polish wording.`;

const escaped = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
/** The words as they stand in the text, also when the model left out marks or line breaks. */
export function quote(text, words) {
  if (text.includes(words)) return words;
  const parts = words.match(/[\p{L}\p{N}]+/gu);
  return parts ? text.match(new RegExp(parts.map(escaped).join("[^\\p{L}\\p{N}]+"), "iu"))?.[0] : undefined;
}

const texts = (message) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === "text").map(({ text }) => text);
/** The newest of the agent's own messages that holds the words. `earlier` are the ones from before a compaction. */
export function locate(messages, earlier, words) {
  const said = [...earlier.filter((item) => item.id), ...messages.flatMap((message) => texts(message).map((text) => ({ id: message.id, text })))];
  for (const { id, text } of said.reverse()) {
    const found = quote(text, words);
    if (found) return { messageID: id, words: found };
  }
}

const wordsOf = (text) => new Set(text.toLowerCase().match(/[\p{L}\p{N}]{4,}/gu) ?? []);
/** The sentence of a reply that asked for something, or undefined when none clearly did. */
export function asking(text, ask) {
  const wanted = wordsOf(ask);
  const scored = text.split(/(?<=[.!?:])\s+|\n+/).map((one) => one.trim()).filter(Boolean).map((one) => ({ one, score: [...wordsOf(one)].filter((word) => wanted.has(word)).length }));
  const best = scored.sort((a, b) => b.score - a.score || b.one.endsWith("?") - a.one.endsWith("?"))[0];
  return best && best.score >= Math.max(1, wanted.size / 2) ? best.one : undefined;
}

/** The changes that calls in these messages made, oldest first. */
export const amendments = (messages) => messages.flatMap((message) => (message.type === "assistant" ? message.content ?? [] : []).flatMap((part) => (part.type === "tool" && part.state?.status === "completed" && part.state.metadata?.[KEY]) || []));

/** An earlier message with what has changed since. */
export function amended(item, changes) {
  const mine = item.id ? changes.filter(({ messageID, words, all }) => messageID === item.id && (all || item.text.includes(words))) : [];
  return mine.length ? `${item.text}\n${mine.map(({ words, all, now }) => `[You updated this later. ${all ? "All of it" : `"${words}"`} is now: ${now}]`).join("\n")}` : item.text;
}

/** `earlier` returns what was said before a conversation's compaction. */
export const setupAmend = (ctx, earlier = async () => []) => ctx.tool.transform((editor) => editor.add({
  name: AMEND, description: DESCRIPTION, options: { codemode: false }, output: { type: "object" },
  input: {
    type: "object", required: ["words", "now"], additionalProperties: false,
    properties: {
      words: { type: "string", minLength: 3, description: "A few words copied exactly from your earlier message. The sentence with them is crossed out." },
      now: { type: "string", minLength: 1, description: "How it stands now, in one short sentence for the owner." },
      all: { type: "boolean", description: "Cross out the whole message, not only that sentence." },
    },
  },
  execute: async ({ words, now, all = false }, { sessionID }) => {
    const found = locate(await ctx.session.context({ sessionID }), await earlier(sessionID), words.trim());
    if (!found) throw new Error("None of your messages here holds these words. Copy a few of them exactly.");
    return { output: {}, content: "Updated. The owner sees it in place of the old words.", metadata: { [KEY]: [{ ...found, all, now: now.trim(), by: "agent" }] } };
  },
}));
