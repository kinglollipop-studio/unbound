import { LINK_REFUSED, owesWrapUp, readable, REFUSED, WRAP } from "./news.mjs";
import { isAnswer } from "./reactions.mjs";

// An open question card holds up its conversation: workers' reports wait behind it. And on Claude models OpenCode shows
// what a model writes before a tool call as a thought, so the owner only reads what ends a turn. Without this, they come
// back to a card and nothing else. So after several reports the card waits: the overview ends the turn, then the card opens.
// It also waits while a step can go on without the answer, because the owner may be away for hours.

export const HOLD = REFUSED + ", because it would hide what your workers have reported since the owner last wrote. "
  + "End this turn with your overview as the reply: what needs the owner first, then new failures, what is done since the last update and what is still working. Use one line per task and its exact native title. Leave buttons out for what the card will ask. Don't call question again in this turn. "
  + "You will be told when to open the card. Never mention this note.";
const STOPS = ", because this conversation stops until the owner answers it, and these steps are still to do:\n";
export const stepsHold = (steps) => REFUSED + STOPS + steps.map((step) => `- ${step}`).join("\n")
  + "\n\nDo or hand out now what doesn't need the answer. Keep the question on record as waiting for the owner, and end the turn with a reply that asks it. You will be told when to open the card. "
  + "If all of these need the answer, or waiting would cost work or safety, call question again now and it opens. Never mention this note.";
const OPENS = "<open-card>";
export const openCard = (questions = []) => `${OPENS}\nThe owner can read your reply now. Call question with what you held back${questions.length ? ", unless it is settled" : ""}, and write nothing besides.${questions.map((one) => `\n- ${one}`).join("")}${questions.length ? "\n" : " "}Never mention this note.\n</open-card>`;
export const OPEN = openCard();const HELD = "held-card:", SHOWN = 8;

const rows = (value) => (Array.isArray(value) ? value : value?.data ?? []);
const isReport = (message) => message.type === "synthetic" && message.metadata?.source === "subagent";
const isOwner = (message) => (message.type === "user" && !message.metadata?.["unbound.from"]) || isAnswer(message);
const parts = (message, type) => (message.type === "assistant" ? message.content ?? [] : []).filter((part) => part.type === type);
const cards = (message) => parts(message, "tool").filter(({ name }) => name === "question");
const heldCards = (message) => cards(message).map(({ state }) => String(state?.error?.message ?? "")).filter((text) => text.includes(REFUSED));
const isHeld = (message) => heldCards(message).length > 0;
const heldForSteps = (message) => heldCards(message).some((text) => text.includes(STOPS));
const heldForNews = (message) => heldCards(message).some((text) => !text.includes(STOPS));
const asksForCard = (message) => String(message.text ?? "").startsWith(OPENS);
const refusedLink = ({ state }) => state?.status === "error" && state.error?.message === LINK_REFUSED;

function hasPlaceholderLink(value) {
  // Card previews and choices can be nested. Only scan the strings the call supplies.
  if (value && typeof value === "object") return Object.values(value).some(hasPlaceholderLink);
  if (typeof value !== "string") return false;
  for (const [, emphasis, candidate] of value.matchAll(/(?<![a-z\d+.-])([*_~]*)([a-z][a-z\d+.-]*:\/\/[^\s<>"'`()]+)/gi)) {
    const link = candidate.replace(/[.,!;:\]]+$/, "");
    try {
      const { hostname } = new URL(emphasis && link.endsWith(emphasis) ? link.slice(0, -emphasis.length) : link);
      if (/(?:\.(?:invalid|example|test)|^example\.(?:com|org|net))$/i.test(hostname.replace(/\.$/, ""))) return true;
    } catch { /* The text does not contain a URL here. */ }
  }
  return false;
}

/** Whether a message told the owner more than a short line such as "one moment". Beside a tool other than the card or the checklist, it is a remark on the work. */
const isOverview = (message) => message.type === "assistant" && parts(message, "tool").every(({ name }) => ["question", "todowrite"].includes(name)) && readable(message).split(/\s+/).filter(Boolean).length >= 25;

/** Whether several workers reported and the owner has had no overview since. Holds only once for each report, so that a card always gets through. */
export function untold(messages) {
  if (owesWrapUp(messages) && !messages.slice(messages.findLastIndex((message) => message.metadata?.source === WRAP)).some(heldForNews)) return true;
  const since = messages.slice(messages.findLastIndex(isOwner) + 1);
  const last = since.findLastIndex(isReport);
  return since.filter(isReport).length > 1 && !since.slice(last + 1).some((message) => heldForNews(message) || isOverview(message));
}

/** Whether a card was held back that nobody has asked for since. It is read from the conversation, so a restart can't lose it. */
export function waiting(messages) {
  const held = messages.findLastIndex(isHeld);
  // After a message from the owner, the reply to it decides what is still open.
  return held >= 0 && !messages.slice(held + 1).some(settles);
}
const settles = (message) => isOwner(message) || asksForCard(message) || cards(message).some((card) => !refusedLink(card));

/** The steps on the checklist that nobody has begun. They hold a card once, until the owner writes again. */
function listed(messages) {
  if (messages.slice(messages.findLastIndex(isOwner) + 1).some(heldForSteps)) return [];
  const list = messages.flatMap((message) => parts(message, "tool")).findLast(({ name, state }) => name === "todowrite" && state?.status === "completed");
  return (list?.state.input?.todos ?? []).filter(({ status }) => status === "pending").map(({ content }) => content);
}

/**
 * Checks links and holds back a card that would hide news or stop work. OpenCode stops the call when the hook throws.
 * Returns what to call when a conversation stops: it asks for the card that was held back, and says whether it did.
 */
export async function setupOverview(ctx, overview = true, ledger) {
  const messagesOf = async (sessionID) => rows(await ctx.session.context({ sessionID }));
  /** Why a card has to wait, or undefined. */
  async function reason(sessionID) {
    if ((await ctx.session.get({ sessionID })).parentID) return;
    const messages = await messagesOf(sessionID);
    if (untold(messages)) return HOLD;
    const asked = messages.findLast(({ type }) => type === "user" || type === "synthetic");
    if (asked && asksForCard(asked)) return;
    const ready = await ledger?.next(sessionID) ?? [], steps = [...new Set([...ready.map(({ text }) => text), ...listed(messages)])].slice(0, SHOWN);
    // A step holds a card once, so one that can't be done never keeps the card shut.
    for (const step of ready) if (steps.includes(step.text)) await step.mark();
    return steps.length ? stepsHold(steps) : undefined;
  }
  await ctx.tool.hook("execute.before", async ({ tool, input, sessionID }) => {
    if (tool !== "question") return;
    if (hasPlaceholderLink(input)) throw new Error(LINK_REFUSED);
    if (!overview) return;
    let hold;
    try {
      hold = await reason(sessionID);
      // A summary can take the held card out of view before it opens.
      if (hold) await ctx.storage?.set(HELD + sessionID, { at: Date.now(), questions: (input?.questions ?? []).map(({ header, question }) => [header, question].filter(Boolean).join(": ")) });
    } catch (error) {
      console.error("unbound overview:", error?.message ?? error);
    }
    if (hold) throw new Error(hold);
  });
  if (!overview) return;
  return async (sessionID) => {
    const messages = await messagesOf(sessionID), kept = await ctx.storage?.get(HELD + sessionID);
    const due = waiting(messages) || (!!kept && !messages.some((message) => message.time?.created > kept.at && settles(message)));
    if (due) await ctx.session.synthetic({ sessionID, text: openCard(kept?.questions), metadata: { source: "unbound-finish" } });
    if (kept) await ctx.storage.remove(HELD + sessionID);
    return due;
  };
}