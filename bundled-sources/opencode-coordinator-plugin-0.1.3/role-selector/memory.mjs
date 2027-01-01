// Keeps OpenCode running when one of its commands uses up the server's memory.

import { basename } from "node:path";
import { fileURLToPath } from "node:url";

const FILE = fileURLToPath(new URL("./command.sh", import.meta.url));

export async function setupMemory(ctx, platform = process.platform) {
  if (platform !== "linux") return;
  await ctx.shell.hook("create.before", (event) => {
    // A command on another computer gets no environment from this one, and wouldn't find the file.
    if (event.env.PATH && !event.env.BASH_ENV && basename(event.shell) === "bash") event.env.BASH_ENV = FILE;
  });
}
