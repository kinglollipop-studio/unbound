// Keeps generated pictures and videos with the project. OpenCode saves them in its temporary folder unless the model names
// a path, and there they can be cleared and the app can't open them.
import { randomBytes } from "node:crypto";

const FOLDER = { generate_image: ["Pictures", ""], generate_video: ["Videos", ".mp4"] };

/** "A lighthouse at dusk, wide" becomes "a-lighthouse-at-dusk-wide". */
export function nameFor(prompt) {
  const words = String(prompt ?? "").normalize("NFKD").replace(/\p{M}/gu, "").toLowerCase().match(/[\p{L}\d]+/gu) ?? [];
  let name = "";
  for (const word of words.slice(0, 6)) {
    if (name.length + word.length > 48) break;
    name += (name && "-") + word;
  }
  return name || "untitled";
}

export async function setupPictures(ctx) {
  await ctx.tool.hook("execute.before", (event) => {
    const folder = Object.hasOwn(FOLDER, event.tool) && FOLDER[event.tool];
    if (!folder || !event.input || typeof event.input !== "object" || event.input.path) return;
    // OpenCode adds a picture's real extension itself. The ending keeps a second try from replacing the first.
    event.input = { ...event.input, path: `${folder[0]}/${nameFor(event.input.prompt)}-${randomBytes(3).toString("hex")}${folder[1]}` };
  });
}
