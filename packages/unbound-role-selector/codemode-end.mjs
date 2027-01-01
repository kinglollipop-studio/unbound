// Match OpenCode's codemode/input-blocks.ts so only a block it would reject is repaired.
const OPENER = /^\s*\/\/\s*@input:\s*([A-Za-z_$][\w$]*)\s*<<\s*(['"]?)([A-Za-z_$][\w$]*)\2\s*$/;
const COMMENT = /^\s*\/\/\s*([A-Za-z_$][\w$]*)\s*$/;

export function repairInputBlocks(code) {
  const lines = code.split("\n");
  const text = lines.map((line) => line.endsWith("\r") ? line.slice(0, -1) : line);
  const names = new Set();
  let started = false;
  let repaired = false;

  for (let index = 0; index < lines.length; index++) {
    const opener = OPENER.exec(text[index]);
    let close = opener ? text.indexOf(opener[3], index + 1) : -1;
    // Once code starts, OpenCode treats an unclosed opener as a plain comment.
    if (!opener || (close === -1 && started)) {
      if (text[index].trim() !== "") started = true;
      continue;
    }
    const [, name, , tag] = opener;
    if (names.has(name)) return code;
    names.add(name);

    if (close === -1) {
      for (let at = index + 1; at < lines.length; at++) {
        if (COMMENT.exec(text[at])?.[1] !== tag) continue;
        // Either comment could be part of the text, so keep the original program if there is a choice.
        if (close !== -1) return code;
        close = at;
      }
      if (close === -1) return code;
      lines[close] = tag + (lines[close].endsWith("\r") ? "\r" : "");
      repaired = true;
    }
    index = close;
  }
  return repaired ? lines.join("\n") : code;
}

export async function setupCodeModeEnd(ctx) {
  await ctx.tool.hook("execute.before", (event) => {
    if (event.tool !== "execute") return;
    const input = event.input;
    const original = input?.code;
    if (typeof original !== "string") return;
    const code = repairInputBlocks(original);
    if (code !== original) event.input = { ...input, code };
  });
}
