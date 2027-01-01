// Tells a main conversation which channels and projects the owner has, so it can send work where it belongs, and gives it
// the notes from earlier conversations (notes.mjs). OpenCode's own instruction entries carry both. A change arrives as one
// short update, and the rest of the conversation stays in the prompt cache.
import { LIST, PROJECT, notesEntries } from "./notes.mjs";

export const PLACES = "unbound-places";
export const GENERAL = "the owner's general channel";

/** One main conversation per channel or project: the ones Unbound shows in its sidebar. Oldest first, so the list rarely changes.
 * A fork copies the metadata of the conversation it came from, but isn't a channel of its own. */
export async function findPlaces(ctx) {
  const found = [];
  let page = await ctx.session.list({ parentID: null, archived: false, limit: 100 });
  for (let n = 0; n < 20; n++) {
    found.push(...page.data.filter((session) => session.metadata?.["unbound.sidebar"] && !session.parentID && !session.fork && !session.time?.archived));
    if (!page.cursor?.next) break;
    page = await ctx.session.list({ cursor: page.cursor.next, limit: 100 });
  }
  return found.sort((a, b) => a.time.created - b.time.created || a.id.localeCompare(b.id)).map((session) => {
    const { primary, project } = session.metadata["unbound.sidebar"];
    return { id: session.id, directory: session.location?.directory, name: (session.title ?? "Untitled").replace(/\s+/g, " ").trim(), kind: primary ? GENERAL : project ? "project" : "channel" };
  });
}

export function placesText(places, sessionID) {
  const own = places.find((place) => place.id === sessionID);
  const others = places.filter((place) => place.id !== sessionID);
  if (!others.length) return;
  return `${own ? `This conversation is "${own.name}" (${own.kind}). ` : ""}The owner's other channels and projects. Each has its own coordinator, files, notes and history:\n`
    + others.map(({ id, name, kind, directory }) => `- ${name} (${kind}): ${id}${directory ? `, folder ${directory}` : ""}`).join("\n");
}

/** Brings a main conversation's list of places and notes up to date. Returns the texts it should have. */
async function refresh(ctx, sessionID, notesBySession) {
  const session = await ctx.session.get({ sessionID });
  if (session.parentID) return [];
  const failed = (part) => (error) => void console.error(`unbound ${part}:`, error?.message ?? error);
  const places = await findPlaces(ctx).catch(failed("places"));
  const directory = session.location?.directory;
  const here = directory ? places?.filter((place) => place.directory === directory) ?? [] : [];
  const place = notesBySession
    ? here.find(({ id }) => id === sessionID) ?? (here.length === 1 ? here[0] : undefined)
    : places?.find(({ id }) => id === sessionID) ?? here[0];
  const projectID = place && place.kind !== GENERAL ? place.id : undefined;
  const notes = await notesEntries(ctx, place?.name, { notesBySession, projectID }).catch(failed("notes"));
  // Preserve Role's last known notes on lookup failure. The scoped mode must
  // retire old project content and filenames when its scope can't be verified.
  if (!notesBySession && !places && notes) delete notes[PROJECT];
  const wanted = {
    ...(places && { [PLACES]: placesText(places, sessionID) }),
    ...(notes ?? (notesBySession ? { [LIST]: undefined, [PROJECT]: undefined } : undefined)),
  };
  const entries = await ctx.session.instructions.entry.list({ sessionID });
  for (const [key, value] of Object.entries(wanted)) {
    const now = entries.find((entry) => entry.key === key)?.value;
    if (value && value !== now) await ctx.session.instructions.entry.put({ sessionID, key, value });
    else if (!value && now !== undefined) await ctx.session.instructions.entry.remove({ sessionID, key });
  }
  return Object.values(wanted).filter(Boolean);
}

export async function setupPlaces(ctx, { notesBySession = false } = {}) {
  // A prompt is stored before its first step reads the instructions, so that step already sees the entries.
  await ctx.session.hook("prompt", ({ sessionID }) => refresh(ctx, sessionID, notesBySession).then(() => {}));
  // A finished worker wakes the conversation without a prompt. What is stored when it stops is there for that.
  await ctx.session.hook("experimental.idle", ({ sessionID }) => refresh(ctx, sessionID, notesBySession).then(() => {}));
  // The first wake after an update has neither yet, and entries stored now only show from the next step on.
  const seen = new Set();
  await ctx.session.hook("context", async (event) => {
    if (seen.has(event.sessionID)) return;
    const entries = await ctx.session.instructions.entry.list({ sessionID: event.sessionID });
    if (!entries.some(({ key }) => key === PLACES || key === LIST || (notesBySession && key === PROJECT))) {
      for (const text of await refresh(ctx, event.sessionID, notesBySession)) event.system.push({ type: "text", text });
    }
    seen.add(event.sessionID);
  });
}
