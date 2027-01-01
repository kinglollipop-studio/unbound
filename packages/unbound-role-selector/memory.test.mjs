import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import test from "node:test";
import { setupMemory } from "./memory.mjs";

const hook = async (platform) => {
  let run;
  await setupMemory({ shell: { hook: async (_, callback) => void (run = callback) } }, platform);
  return run;
};

test("Linux ends a command before OpenCode when memory runs out", { skip: process.platform !== "linux" }, async () => {
  const event = { shell: "/bin/bash", command: "", env: { PATH: process.env.PATH } };
  (await hook("linux"))(event);
  const run = (command) => execFileSync("bash", ["-c", command], { env: event.env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  assert.equal(run("cat /proc/self/oom_score_adj; sh -c 'cat /proc/self/oom_score_adj'; echo $? [$BASH_ENV]"), "500\n500\n0 []\n");
});

test("other shells, other computers and a BASH_ENV of the owner's stay as they are", async () => {
  const run = await hook("linux");
  for (const [shell, env] of [["/bin/zsh", { PATH: "/bin" }], ["/bin/bash", {}], ["/bin/bash", { PATH: "/bin", BASH_ENV: "/mine" }]]) {
    const event = { shell, env: { ...env } };
    run(event);
    assert.deepEqual(event.env, env);
  }
  assert.equal(await hook("darwin"), undefined);
});
