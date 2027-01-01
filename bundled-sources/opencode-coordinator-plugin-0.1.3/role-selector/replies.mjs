// OpenCode tells a conversation that gets a message from another one not to write back unless asked. The result often
// comes much later, from a worker, and by then the conversation that asked is easily forgotten. This names it once, as
// the next turn starts, usually with that worker's report. It never starts a turn.

const LATER = "unbound.repliesTo";
const DAY = 86_400_000;
const sentTo = (message, sessionID) => message.type === "assistant" && message.content.some((part) => part.type === "tool" && part.state?.status === "completed"
  && ((text) => text.includes(sessionID) && /session[\w.\[\]\\"']*prompt/.test(text))(`${part.name} ${JSON.stringify(part.state.input ?? {})}`));

/** The conversations that asked this one something in the last day and haven't heard from it since. */
export function unanswered(messages, now = Date.now()) {
  const names = new Map();
  for (const { type, metadata } of messages) if (type === "user" && metadata?.sessionOrigin?.sessionID) names.set(metadata.sessionOrigin.sessionID, metadata["unbound.from"]?.name);
  return [...names].filter(([sessionID]) => {
    // Who is waiting for whom. A message settles what the other side waits for, or else asks something new.
    let waiting;
    for (const message of messages) {
      if (message.type === "user" && message.metadata?.sessionOrigin?.sessionID === sessionID) waiting = waiting === "here" ? undefined : now - (message.time?.created ?? now) < DAY ? "there" : undefined;
      else if (sentTo(message, sessionID)) waiting = waiting === "there" ? undefined : "here";
      else if (message.metadata?.[LATER]?.includes(sessionID)) waiting = undefined;
    }
    return waiting === "there";
  }).map(([sessionID, name]) => ({ sessionID, name }));
}

/** What a conversation should be told as a new turn starts, or undefined. `messages` don't have what started it yet. */
export function owes(messages) {
  const waiting = unanswered(messages);
  if (!waiting.length) return;
  return {
    text: `<task-updates>\nThis conversation got work from another one and hasn't written back:\n${waiting.map(({ sessionID, name }) => `- ${name ? `"${name}" ` : ""}(session ${sessionID})`).join("\n")}\n\nIf it asked a question or reported a problem, it is still waiting. Send it the outcome once, when you have it, with \`tools.opencode.session.prompt\`. If it only passed work on, it needs nothing back. Never mention this note.\n</task-updates>`,
    metadata: { source: "unbound-updates", [LATER]: waiting.map(({ sessionID }) => sessionID) },
  };
}
