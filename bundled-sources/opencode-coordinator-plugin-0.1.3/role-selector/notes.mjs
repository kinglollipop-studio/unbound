// Makes sure OpenCode's personal workspace is used. OpenCode only points to that folder, and most conversations never look.
// General and current project notes go into the conversation. Only name-based callers list other notes by name.
// When the owner says something that sounds lasting and nothing was saved, the conversation is told once, when its next turn starts. A turn of its own
// for it would have to end without an answer, and OpenCode answers an empty reply by asking for a visible one.
import { readFile, readdir } from "node:fs/promises";
import path from "node:path";

export const SOURCE = "unbound-notes";
export const LIST = "unbound-notes";
const GENERAL = "unbound-notes-general";
export const PROJECT = "unbound-notes-project";
const NAMES = 100, ROOM = 8000, DAY = 86_400_000;

/** The notes folder of OpenCode's personal workspace, or undefined when that is off. */
export async function notesFolder(ctx) {
  const { data } = await ctx.reference.list();
  const files = data.find(({ name, source }) => name === "files" && source?.type === "local")?.path;
  return files && path.join(files, "memory");
}

export const plain = (name) => name.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");

/** The text of as many notes as fit, shortest first, so one long note can't push out the rest. */
async function contents(folder, names) {
  const notes = await Promise.all(names.map(async (name) => ({ name, text: (await readFile(path.join(folder, name), "utf8").catch(() => "")).trim() })));
  const kept = []; let room = ROOM;
  for (const note of notes.sort((a, b) => a.text.length - b.text.length)) if (note.text && (room -= note.text.length) >= 0) kept.push(note);
  return kept.sort((a, b) => a.name.localeCompare(b.name)).map(({ name, text }) => `## ${name}\n${text}`).join("\n\n");
}

export async function notesEntries(ctx, project, { notesBySession = false, projectID } = {}) {
  const folder = await notesFolder(ctx);
  if (!folder) return { [LIST]: undefined, [GENERAL]: undefined, [PROJECT]: undefined };
  const entries = await readdir(folder, { recursive: true, withFileTypes: true }).catch(() => []);
  const names = entries.filter((entry) => entry.isFile() && !entry.name.startsWith(".")).map((entry) => path.relative(folder, path.join(entry.parentPath, entry.name))).sort();
  const inProjects = (name) => name.split(path.sep)[0].toLowerCase() === "projects";
  const generalNames = names.filter((name) => !inProjects(name));
  // Session-scoped callers must never use a project title as a fallback.
  const id = notesBySession && typeof projectID === "string" && /^ses_[a-zA-Z0-9]+$/.test(projectID) ? projectID : undefined;
  const wanted = notesBySession ? "" : plain(project ?? "");
  const projectNames = names.filter((name) => {
    const [scope, key, file] = name.split(path.sep);
    if (file === undefined) return false;
    return notesBySession ? scope === "projects" && key === id : inProjects(name) && wanted && plain(key) === wanted;
  });
  const general = await contents(folder, generalNames.filter((name) => name.endsWith(".md")));
  const own = await contents(folder, projectNames.filter((name) => name.endsWith(".md")));
  const visible = notesBySession ? [...generalNames, ...projectNames].sort() : names;
  const heading = notesBySession ? "Notes for this conversation in" : "All notes in";
  const guide = id && `The project-note folder for ${project} is ${path.join(folder, "projects", id)}/.`;
  const projectNotes = own && `Your notes on ${project}, from earlier conversations. Check what may have changed.\n\n${own}`;
  return {
    [LIST]: visible.length ? `${heading} ${folder}:\n${visible.slice(0, NAMES).map((name) => `- ${name}`).join("\n")}${visible.length > NAMES ? `\n- and ${visible.length - NAMES} more` : ""}` : undefined,
    [GENERAL]: general ? `Your general notes on the owner, from earlier conversations. They can be out of date, and the owner's latest word counts.\n\n${general}` : undefined,
    [PROJECT]: [guide, projectNotes].filter(Boolean).join("\n\n") || undefined,
  };
}

// Words people use for something that should still hold next week. A miss is picked up by OpenCode's daily maintenance.
const LASTING = /\b(always|never|from now on|going forward|in (the )?future|next time|every time|each time|by default|remember|(don'?t|do not) forget|prefer|(i'?d|would|i) rather|hate|annoy\w*|(don'?t|do not) (like|want|ever)|(already|i) (told|said)|you should(n'?t)? have|(should|shouldn'?t|need to|have to|has to|must) (be|stay|go|have)|stop \w+ing|instead of|that'?s (wrong|not)|not what i|rule|hard line|we decided|let'?s (go with|use|stick)|as (we|i) see fit|no need to ask)\b/i;
const WRITES = new Set(["edit", "write", "patch"]);
const WRITING = />|\btee\b|\bwrite|\bedit|\bpatch|\bsed -i|\bmv\b|\bcp\b/;

/** Whether a tool call saved something lasting: a note, or a rule in a project's AGENTS.md. */
function saves(part, folder) {
  if (part.type !== "tool" || part.state?.status !== "completed") return false;
  const input = JSON.stringify(part.state.input ?? {});
  return (input.includes(folder) || /files\/memory\/|AGENTS\.md/.test(input)) && (WRITES.has(part.name) || WRITING.test(input));
}

/** What the owner said that sounds lasting, since the last save or check. */
export function unsaved(messages, folder, now = Date.now()) {
  const since = messages.findLastIndex((message) => message.metadata?.source === SOURCE || (message.type === "assistant" && message.content.some((part) => saves(part, folder))));
  return messages.slice(since + 1).filter((message) => message.type === "user" && !message.metadata?.["unbound.from"] && !message.metadata?.sessionOrigin
    && now - (message.time?.created ?? 0) < DAY && LASTING.test(message.text ?? "")).map((message) => message.text.replace(/\s+/g, " ").trim());
}

export const saveNote = (said, folder, notesBySession = false) => `<notes-check>\nThe owner said this, and nothing was saved since:\n${said.slice(-5).map((text) => `- "${text.length > 400 ? `${text.slice(0, 400)}…` : text}"`).join("\n")}\n\nDoes any of it hold a preference, correction, decision or fact that will matter in a later conversation? Then save it now in ${folder}, with the reason${notesBySession ? ". For a project-only note use the project-note folder shown in your context. If none is shown, do not save it as a general note." : ": in projects/<name>/ when it applies to one project only, otherwise in a general note."} Add to a note that fits instead of making another. A request that is over once it is done isn't worth a note. Do this along the way: what comes next in this conversation is still what you answer. Never mention this check.\n</notes-check>`;

/** What a main conversation should be told as its next turn starts, or undefined. */
export async function checkSaved(ctx, { messages }, notesBySession) {
  const folder = await notesFolder(ctx);
  const said = folder ? unsaved(messages, folder) : [];
  return said.length ? { text: saveNote(said, folder, notesBySession), metadata: { source: SOURCE } } : undefined;
}
