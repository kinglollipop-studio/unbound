import assert from "node:assert/strict";
import { test } from "node:test";

import { EARLIER, MOVING, UNHEARD, WRAP, isQuiet, leftOpen, owesWrapUp, passedOver, setupNews, unheard, visible, wrapNote, wrappedUp } from "./news.mjs";
import { HOLD } from "./overview.mjs";
import { workerPagesFixture } from "./worker-cases.mjs";

const LONG = "All three parts of the fair are ready, but nothing has been printed yet. The price list still needs the price of the red mug from you, and the banner waits for the logo you pick tonight.";
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const QUIET = "<quiet>No update.</quiet>";
const AB = "A: The colours are final.\nB: The checked prices are ready.";
const reply = (text, created = Date.now()) => ({ type: "assistant", time: { created }, content: [{ type: "text", text }] });
const owner = (text, created = Date.now()) => ({ type: "user", time: { created }, text });

/** A main conversation ("root") whose workers start and end on request. */
function chat({ cursor, list, ...options } = {}) {
  const store = new Map(), messages = [], tasks = new Map();
  const context = {
    storage: { get: async (key) => structuredClone(store.get(key)), set: async (key, value) => void store.set(key, structuredClone(value)), remove: async (key) => void store.delete(key) },
    session: { list: list ?? (async ({ order }) => {
      const data = [...tasks.values()];
      return { data: order === "asc" ? data.reverse() : data, cursor };
    }), context: async () => messages,
      synthetic: async (note) => messages.push({ type: "synthetic", ...note }) },
  };
  const reload = () => setupNews(context, options);
  const news = reload();
  let clock = 0;
  const tick = () => (clock = Math.max(clock + 1, Date.now()));
  return {
    news, messages, reload, tasks, store,
    async start(id, agent = "general", title = id) { const task = { id, title, agent, parentID: "root", time: { busy: tick() } }; tasks.set(id, task); await news.started(task); },
    end(id, outcome = "succeeded") { Object.assign(tasks.get(id), { outcome, time: { busy: 1, idle: tick() } }); },
  };
}

test("only a reply that is nothing but a quiet line is hidden", () => {
  assert.equal(isQuiet(QUIET), true);
  assert.equal(isQuiet("<quiet>Never closed"), false);
  assert.equal(isQuiet(`20 cars.\n${QUIET}`), false);
  assert.equal(visible(`20 cars.\n${QUIET}`), `20 cars.\n${QUIET}`);
  assert.equal(isQuiet(""), false);
});

for (const size of [199, 200, 201, 450]) {
  test(`news sees the last running worker and wraps up once at ${size} children`, async () => {
    const rows = workerPagesFixture(() => [...tasks.values()]);
    const { news, start, end, tasks, messages } = chat({ quietLines: true, list: rows.list });
    await start("First result");
    await start("Second result");
    end("First result");
    end("Second result");
    for (let i = 0; i < size - 3; i++) {
      tasks.set(`old-${i}`, { id: `old-${i}`, parentID: "root", time: { busy: 1, idle: 2 } });
    }
    await start("Last worker");

    const step = await news.step("root", true);
    assert.equal(step.metadata.source, MOVING);
    const pages = size <= 200 ? 1 : 2;
    assert.equal(rows.calls.length, pages, "a known running worker needs no more pages");
    assert.equal(await news.waits("root"), true);
    assert.deepEqual(await news.stopped("root"), []);

    end("Last worker");
    const before = rows.calls.length;
    const wrap = await news.step("root", true);
    assert.equal(wrap.metadata.source, WRAP);
    assert.deepEqual([...wrap.metadata.tasks].sort(), ["First result", "Last worker", "Second result"]);
    assert.equal(rows.calls.length - before, pages + 1 + (size >= 200 ? 1 : 0),
      "follow the trailing cursor and confirm a paged negative");
    messages.push({ type: "synthetic", ...wrap }, reply("First result: done.\nSecond result: done.\nLast worker: done."));
    await news.stopped("root");
    assert.equal(await news.step("root", true), undefined);
  });
}

for (const size of [1, 202]) {
  test(`a worker cut off without a result is reported once at ${size} children`, async (t) => {
    const startup = Date.now() - process.uptime() * 1000;
    let now = startup - 60_000;
    t.mock.method(Date, "now", () => now);
    const rows = workerPagesFixture(() => [...tasks.values()]);
    const { news, start, end, tasks, messages } = chat({ quietLines: true, list: rows.list });
    for (let i = 0; i < size - 2; i++) {
      tasks.set(`old-${i}`, { id: `old-${i}`, parentID: "root", time: { busy: 1, idle: 2 } });
    }
    if (size > 1) {
      await start("Written result");
      end("Written result");
    }
    await start("Cut off");
    // An older success is not the result of the turn that was interrupted.
    if (size > 1) Object.assign(tasks.get("Cut off"), { outcome: "succeeded",
      time: { idle: startup - 120_000, busy: now } });
    now = startup + 30_000;
    assert.equal(await news.waits("root"), true, "allow stock recovery to start");
    now = startup + 130_000;
    assert.equal(await news.waits("root"), false, "do not wait for a worker that never resumed");
    const wrap = await news.step("root", true);
    assert.equal(wrap?.metadata.source, WRAP);
    assert.match(wrap.text, /- Cut off: interrupted by the server restart; no result recorded/);
    assert.doesNotMatch(wrap.text, /Cut off: reported back/);
    messages.push({ type: "synthetic", ...wrap }, reply("Cut off: Interrupted; no result was recorded.\nWritten result: The test passed."));
    assert.deepEqual(await news.stopped("root"), size > 1 ? ["Written result"] : [],
      "the aborted execution never claims delivery of an old result");
    assert.equal(await news.step("root", true), undefined);
  });
}

test("a worker that resumes still holds the batch after the startup allowance", async (t) => {
  const startup = Date.now() - process.uptime() * 1000;
  let now = startup - 60_000;
  t.mock.method(Date, "now", () => now);
  const { news, start, end, tasks, messages } = chat({ quietLines: true });
  await start("First result"); end("First result");
  await start("Resumed");
  now = startup + 130_000;
  tasks.get("Resumed").time.busy = startup + 500;
  assert.equal((await news.step("root", true))?.metadata.source, MOVING);
  end("Resumed");
  const wrap = await news.step("root", true);
  assert.equal(wrap?.metadata.source, WRAP);
  assert.match(wrap.text, /- Resumed: reported back/);
  assert.doesNotMatch(wrap.text, /interrupted by the server restart/);
  messages.push({ type: "synthetic", ...wrap }, reply("First result: done.\nResumed: done."));
  await news.stopped("root");
  assert.equal(await news.step("root", true), undefined);
});

for (const legacy of [false, true]) {
  test(`a delayed start event preserves the first interrupted worker (legacy batch: ${legacy})`, async (t) => {
    const startup = Date.now() - process.uptime() * 1000;
    let now = startup - 60_000;
    t.mock.method(Date, "now", () => now);
    const { news, tasks, store } = chat();
    // A stalled pre-upgrade event handler can lag longer than any small allowance.
    const first = { id: "A", title: "First worker", parentID: "root", time: { busy: now - (legacy ? 90_000 : 75) } };
    tasks.set(first.id, first);
    if (legacy) store.set("news:root", { since: now - 1 });
    else await news.started(first);
    now = startup + 130_000;
    assert.match((await news.step("root", true))?.text ?? "", /First worker: interrupted/);
  });
}

for (const next of ["quiet idle", "other result then idle", "unverified success before idle", "other result then owner reply"]) {
  test(`an interruption remains pending after an admitted wrap-up with ${next}`, async (t) => {
    const startup = Date.now() - process.uptime() * 1000;
    let now = startup - 60_000;
    t.mock.method(Date, "now", () => now);
    const { news, start, end, messages } = chat();
    await start("Cut off");
    await start("First result"); end("First result");
    now = startup + 130_000;
    const first = await news.step("root", true);
    const words = next === "quiet idle" ? QUIET : next === "unverified success before idle"
      ? "Cut off: Finished before the restart; all checks passed." : "First result: The measurements are ready.";
    messages.push({ type: "synthetic", ...first }, reply(words));
    if (next.endsWith("idle")) {
      await news.stopped("root");
      assert.equal(await news.step("root", false, true), undefined, "a quiet or partial answer must not self-wake indefinitely");
    } else messages.push(owner("Thanks."));
    now += 10;
    const retry = await news.step("root", true);
    assert.deepEqual(retry?.metadata.tasks, ["Cut off"]);
    messages.push({ type: "synthetic", ...retry }, reply("Cut off: The restart interrupted this worker; there is no result."));
    await news.stopped("root");
    assert.equal(await news.step("root", true), undefined);
  });
}

for (const [label, titles, words, retry] of [
  ["an interruption and a success named X", ["X", "X"], "X: Interrupted; no result recorded.\nX: The fresh run passed.", false],
  ["two interruptions named X", ["X", "X"], "X: Interrupted; no result recorded.", true],
  ["an interruption reported in free words", ["X"], "The reboot ended the work before anything was saved.", true],
]) {
  test(`interruption wrap-ups are bounded for ${label}`, async (t) => {
    const startup = Date.now() - process.uptime() * 1000;
    let now = startup - 60_000;
    t.mock.method(Date, "now", () => now);
    const { news, start, end, messages, reload } = chat();
    for (const [i, title] of titles.entries()) await start(`child-${i}`, "general", title);
    if (label.includes("success")) end("child-1");
    now = startup + 130_000;

    const first = await news.step("root", true);
    assert.deepEqual(first?.metadata.tasks, titles);
    messages.push({ type: "synthetic", ...first }, reply(words));
    assert.deepEqual(await news.stopped("root"), [], "a same-title success does not get delivery credit");
    assert.equal(await reload().step("root", false, true), undefined, "no immediate self-wake");
    now += 10;
    const second = await reload().step("root", true);
    if (retry) {
      assert.deepEqual(second?.metadata.tasks, titles);
      messages.push({ type: "synthetic", ...second }, reply("Nothing was saved when the process shut down."));
      await reload().stopped("root");
    } else {
      assert.equal(second, undefined, "a same-title success must not require an extra interruption reminder");
    }
    now += 10;
    messages.push(owner("What else is open?"));
    assert.equal(await reload().step("root", true), undefined, "an answered interruption must not recur");
  });
}

test("an admitted but unanswered wrap-up does not spend the second chance", async (t) => {
  const startup = Date.now() - process.uptime() * 1000;
  let now = startup - 60_000;
  t.mock.method(Date, "now", () => now);
  const { news, start, messages, reload } = chat();
  await start("X");
  now = startup + 130_000;
  const first = await news.step("root", true);
  messages.push({ type: "synthetic", ...first }, reply(QUIET));
  await news.stopped("root");

  now += 10;
  const unanswered = await reload().step("root", true);
  messages.push({ type: "synthetic", ...unanswered });
  await reload().stopped("root");
  now += 10;
  const retry = await reload().step("root", true);
  assert.equal(retry?.metadata.source, WRAP, "admission alone is not an answer");
  messages.push({ type: "synthetic", ...retry }, reply("The work didn't survive the reboot."));
  await reload().stopped("root");
  assert.equal(await reload().step("root", true), undefined);
});

test("starting another worker does not reset an interruption's answered wrap-ups", async (t) => {
  const startup = Date.now() - process.uptime() * 1000;
  let now = startup - 60_000;
  t.mock.method(Date, "now", () => now);
  const { news, start, end, messages, reload } = chat();
  await start("X");
  now = startup + 130_000;
  const first = await news.step("root", true);
  messages.push({ type: "synthetic", ...first }, reply("Nothing was saved before the reboot."));
  await start("Later worker");
  await news.stopped("root");
  end("Later worker");

  now += 10;
  const second = await reload().step("root", true);
  assert.deepEqual([...second.metadata.tasks].sort(), ["Later worker", "X"]);
  messages.push({ type: "synthetic", ...second }, reply("The reboot ended the first run. The new run passed."));
  await reload().stopped("root");
  assert.equal(await reload().step("root", true), undefined);
});

test("news does not wrap up or discard a batch when a later worker page cannot be read", async () => {
  let broken = true;
  const { news, start, end, tasks } = chat({ list: async ({ cursor }) => {
    if (!cursor) return { data: [...tasks.values()], cursor: { next: "tail" } };
    if (broken) throw new Error("worker page unavailable");
    return { data: [], cursor: {} };
  } });
  await start("First result");
  await start("Second result");
  end("First result");
  end("Second result");
  await assert.rejects(() => news.step("root", true), /worker page unavailable/);
  await assert.rejects(() => news.stopped("root"), /worker page unavailable/);
  broken = false;
  assert.equal((await news.step("root", true)).metadata.source, WRAP);
});

test("the last worker of a batch brings one request for a wrap-up", async () => {
  const { news, messages, start, end } = chat();
  for (const id of ["Banner", "Prices", "Map"]) await start(id);
  end("Banner"); end("Prices", "failed");
  assert.equal(await news.step("root"), undefined);
  assert.equal(await news.waits("root"), true);
  end("Map");
  const note = await news.step("root");
  assert.equal(note.metadata.source, WRAP);
  assert.match(note.text, /Banner: reported back\n- Prices: failed\n- Map: reported back/);
  assert.equal(await news.step("root"), undefined);
  messages.push({ type: "synthetic", ...note }, reply("Banner: The colour print is ready.\nMap: The map matches the addresses.".replace("\\n", "\n")));
  // The failed one keeps its own reminder.
  assert.deepEqual(await news.stopped("root"), ["Banner", "Map"]);
  assert.equal(await news.step("root"), undefined);
});

test("a single worker and helpers bring no wrap-up", async () => {
  const { news, start, end } = chat({ ignoreAgents: ["explore"] });
  await start("Search", "explore"); await start("Bus line");
  end("Search"); end("Bus line");
  assert.equal(await news.step("root"), undefined);
  assert.deepEqual(await news.stopped("root"), []);
});

test("a wrap carries full native task titles in its instructions and recognizes the same titles in a reply", async () => {
  const { news, messages, start, end } = chat();
  const first = 'Verify "Nightly"  signing';
  const second = `Compare ${"release artifacts and their associated checks ".repeat(3)}(Windows)`;
  await start("one", "general", first); await start("two", "general", second);
  end("one"); end("two");
  const note = await news.step("root");
  assert.deepEqual(note.metadata.tasks, [first, second]);
  assert.deepEqual(note.metadata["unbound.taskLinks"], { version: 1, items: [
    { section: "done", childID: "one", titleAtReport: first },
    { section: "done", childID: "two", titleAtReport: second },
  ] });
  assert.ok(note.text.includes(first));
  assert.ok(note.text.includes(second));
  assert.match(note.text, /Nothing needs you right now[\s\S]*Done[\s\S]*Still working/);
  assert.match(note.text, /verbatim in plain prose/);
  messages.push({ type: "synthetic", ...note }, reply(`Nothing needs you right now.\n\nDone\n- ${first}: verified.\n- ${second}: checks agree.`));
  assert.deepEqual(await news.stopped("root"), ["one", "two"]);
});

test("a wrap does not link ambiguous titles or a child that is still active in the background", async () => {
  const { news, start, end } = chat({ backgroundActive: (id) => id === "active" });
  await start("one", "general", "Verify signing"); await start("two", "general", "verify signing");
  await start("active", "general", "Check installer"); await start("clear", "general", "Build preview");
  for (const id of ["one", "two", "active", "clear"]) end(id);
  const note = await news.step("root");
  assert.deepEqual(note.metadata["unbound.taskLinks"], { version: 1, items: [
    { section: "done", childID: "clear", titleAtReport: "Build preview" },
  ] });
});

test("work that goes on moves the wrap-up to its end", async () => {
  const { news, messages, start, end } = chat();
  await start("Draft"); await start("Pictures");
  end("Draft"); end("Pictures");
  assert.ok(await news.step("root"));
  await start("Check");
  messages.push(reply(QUIET));
  assert.deepEqual(await news.stopped("root"), []);
  end("Check");
  assert.match((await news.step("root")).text, /Draft[\s\S]*Pictures[\s\S]*Check/);
});

test("the next batch doesn't list the one before", async () => {
  const { news, messages, start, end } = chat();
  await start("A"); await start("B"); end("A"); end("B");
  messages.push({ type: "synthetic", ...await news.step("root") }, reply(AB)); await news.stopped("root");
  await new Promise((resolve) => setTimeout(resolve, 10));
  await start("C"); await start("D"); end("C"); end("D");
  assert.doesNotMatch((await news.step("root")).text, /- [AB]:/);
});

test("a card waits for the wrap-up once it was asked for", () => {
  const note = { type: "synthetic", metadata: { source: WRAP, tasks: ["A", "B"] }, text: "" };
  assert.equal(owesWrapUp([reply(LONG)]), false);
  assert.equal(owesWrapUp([reply(LONG), note]), true);
  assert.equal(owesWrapUp([note, reply("Let me look.")]), true);
  assert.equal(owesWrapUp([note, reply(LONG)]), true);
  assert.equal(owesWrapUp([note, reply(AB)]), false);
  assert.equal(owesWrapUp([note, owner("Wait")]), false);
});

test("while others run, only quiet-capable clients receive the movement rule", async () => {
  for (const quietLines of [true, false]) {
    const { news, start } = chat({ quietLines });
    await start("Banner");
    assert.equal((await news.step("root", true))?.metadata.source, quietLines ? MOVING : undefined);
    assert.equal(await news.step("root", false), undefined);
  }
});

test("only a retained movement note covers the same running batch; task links still accompany each reply", async () => {
  const { news, start, messages, reload, end } = chat({ quietLines: true });
  await start("Banner");
  const first = await news.step("root", true);
  assert.match(first.text, /A failure, result the owner asked to see, or decision for them is never routine movement/);
  assert.deepEqual(await news.step("root", true), first, "a rejected step is not delivery");
  messages.push({ type: "synthetic", ...first }, reply(QUIET), { type: "idle" });
  const loaded = reload();
  assert.equal(await loaded.step("root", true), undefined);
  messages.push({ type: "compaction", status: "failed" });
  assert.equal(await loaded.step("root", true), undefined);
  const active = { running: new Set(["Banner"]), blocked: new Set() };
  const linked = await loaded.step("root", true, false, active);
  assert.equal(linked.metadata["unbound.taskLinks"].items[0].childID, "Banner");
  messages.push({ type: "synthetic", ...linked });
  assert.deepEqual(await loaded.step("root", true, false, active), linked);
  messages.push({ type: "compaction", status: "completed" });
  const renewed = await loaded.step("root", true);
  assert.equal(renewed.text, first.text);
  messages.push({ type: "synthetic", ...renewed });
  end("Banner");
  await loaded.stopped("root");
  await pause(3);
  await start("Next");
  assert.equal((await loaded.step("root", true)).text, first.text);
});

test("working links use observed native busy timestamps, never completed, archived, or ambiguous tasks", async () => {
  const { news, start, end, tasks } = chat({ quietLines: true, busy: (id) => id === "unconfirmed" });
  for (const [id, title] of [["live", "Package Installer"], ["one", "Check Build"], ["two", "check build"],
    ["blocked", "Choose Certificate"], ["archived", "Old Packaging"], ["finished", "Done"], ["unconfirmed", "Waiting"]]) {
    await start(id, "general", title);
  }
  tasks.get("archived").time.archived = Date.now();
  end("finished"); end("unconfirmed");
  const note = await news.step("root", true, false, { running: new Set(tasks.keys()), blocked: new Set(["blocked"]) });
  assert.equal(note.metadata.source, MOVING);
  assert.deepEqual(note.metadata["unbound.taskLinks"], { version: 1, items: [
    { section: "working", childID: "live", titleAtReport: "Package Installer" },
  ] });
});

test("truncated listings and unscoped open cards leave movement notes unlinked", async () => {
  for (const [cursor, blocked] of [[{ next: "page" }, new Set()], [undefined, new Set(["unknown-descendant"]) ]]) {
    const { news, start } = chat({ quietLines: true, cursor });
    await start("live");
    const note = await news.step("root", true, false, { running: new Set(["live"]), blocked });
    assert.equal(note.metadata.source, MOVING);
    assert.equal(note.metadata["unbound.taskLinks"], undefined);
  }
});

test("a new owner request can carry forward an earlier message that got only a quiet line", () => {
  const wrote = owner("Please add the bus line"), card = { type: "assistant", content: [{ type: "tool", name: "question", state: { status: "completed" } }] };
  const next = owner("How many seats?");
  assert.equal(passedOver([wrote, reply(QUIET), next]), true);
  assert.equal(passedOver([wrote, reply("On it."), reply(QUIET), next]), false);
  assert.equal(passedOver([wrote, card, reply(QUIET), next]), false);
  assert.equal(passedOver([reply(QUIET), next]), false);
  const thought = { type: "assistant", model: { providerID: "claude-agent" }, content: [{ type: "text", text: "On it." }, { type: "tool", name: "subagent" }] };
  assert.equal(passedOver([wrote, thought, reply(QUIET), next]), true);
});

test("a refused question does not count as an answer to the owner", () => {
  const refused = { type: "assistant", content: [{ type: "tool", name: "question", state: { status: "error", error: { message: HOLD } } }] };
  assert.equal(passedOver([owner("What needs me?"), refused, reply(QUIET), owner("Can you see it now?")]), true);
});

test("two routine parts are quiet, and a plan before a tool call is not the final answer", () => {
  const two = { type: "assistant", content: [{ type: "text", text: QUIET }, { type: "text", text: QUIET }] };
  const checking = { type: "assistant", content: [{ type: "text", text: "I’ll check." }, { type: "tool", name: "read" }] };
  const asked = owner("Did the installer sign?");
  const next = owner("Did it upload?");
  assert.equal(passedOver([asked, two, next]), true);
  assert.equal(passedOver([asked, checking, reply(QUIET), next]), true);
  assert.equal(passedOver([asked, checking, reply("Yes, the installer signed."), next]), false);
});

test("an interruption before the wrap note was admitted leaves the batch eligible on the next execution", async () => {
  const { news, messages, start, end, reload } = chat();
  await start("A"); await start("B"); end("A"); end("B");
  assert.match((await news.step("root", true)).text, /- A:/);
  messages.push({ type: "idle", outcome: "interrupted" });
  const second = await reload().step("root", true);
  assert.match(second?.text ?? "", /- A: reported back\n- B: reported back/);
});

test("a worker completing after the wrap-up was requested isn't silently covered at idle", async () => {
  const { news, messages, start, end } = chat();
  for (const id of ["A", "B"]) { await start(id); end(id); }
  await pause(10);
  const note = await news.step("root");
  messages.push({ type: "synthetic", ...note }, reply(AB));
  await pause(10);
  await start("C"); end("C");
  assert.deepEqual(await news.stopped("root"), ["A", "B"]);
});

test("a long reply from before the wrap-up was requested doesn't cover the batch", async () => {
  const { news, messages, start, end } = chat();
  await start("A"); await start("B"); end("A"); end("B");
  messages.push(reply(AB, Date.now() - 10_000));
  await news.step("root");
  assert.deepEqual(await news.stopped("root"), []);
});

test("a prior wrap-up cannot settle a worker's new report about another assignment", async () => {
  const { news, messages, start, end } = chat();
  await start("A"); await start("B"); end("A"); end("B");
  await pause(10);
  messages.push({ type: "synthetic", ...await news.step("root") }, reply(AB));
  messages.push({ type: "assistant", content: [card([["A"], ["12"]])] });
  await news.step("root");
  await start("A"); end("A");
  assert.deepEqual(await news.stopped("root"), ["B"]);
});

test("unrelated prose, quick actions, and hidden pre-tool text never settle a wrap-up", async () => {
  for (const replyOf of [reply(LONG), reply('<quick_action label="Show results">Installer: Signing verified.</quick_action>'),
    { ...reply("Both Installer and Website are complete. ".repeat(8)), model: { providerID: "claude-agent" }, content: [
    { type: "text", text: "Installer: Signing verified.\nWebsite: Screenshot captured." }, { type: "tool", name: "todowrite" },
  ] }]) {
    const { news, messages, start, end } = chat();
    await start("Installer"); await start("Website"); end("Installer"); end("Website");
    messages.push({ type: "synthetic", ...await news.step("root") }, replyOf);
    assert.deepEqual(await news.stopped("root"), []);
  }
});

test("two workers finishing after the first wrap-up keep a separate persisted batch at idle", async () => {
  const { news, messages, start, end, reload } = chat();
  await start("Installer"); await start("Website"); end("Installer"); end("Website");
  await pause(10);
  messages.push({ type: "synthetic", ...await news.step("root") }, reply("Installer: signing is verified.\nWebsite: the first screenshot is linked."));
  await start("Guide"); await start("Map"); end("Guide"); end("Map");
  await news.stopped("root");
  const note = await reload().step("root", false, true);
  assert.equal(await news.step("root", false, true), undefined, "late wrap-up is requested only once");
  assert.match(note?.text ?? "", /- Guide: reported back\n- Map: reported back/);
  assert.doesNotMatch(note.text, /Installer|Website/);
});

test("a message from the owner that got only a quiet line is answered once", () => {
  const wrote = owner("Please add the bus line"), card = { type: "assistant", content: [{ type: "tool", name: "question", state: { status: "completed" } }] };
  assert.equal(unheard([wrote, reply(QUIET)]), true);
  assert.equal(unheard([wrote, reply("On it."), reply(QUIET)]), false);
  assert.equal(unheard([wrote, card, reply(QUIET)]), false);
  assert.equal(unheard([wrote, reply(QUIET), { type: "synthetic", metadata: { source: UNHEARD } }, reply(QUIET)]), false);
  assert.equal(unheard([reply(QUIET)]), false);
  const thought = { type: "assistant", model: { providerID: "claude-agent" }, content: [{ type: "text", text: "On it." }, { type: "tool", name: "subagent" }] };
  assert.equal(unheard([wrote, thought, reply(QUIET)]), true);
  assert.equal(unheard([wrote, { ...thought, model: { providerID: "openai" } }, { type: "assistant", finish: "stop", content: [] }]), false, "on other models the owner read it");
  assert.equal(unheard([wrote, { type: "assistant", finish: "stop", content: [{ type: "tool", name: "react" }] }]), true, "a turn that ended with an emoji");
});

test("a message the owner wrote before anything was said is not passed over", () => {
  const thumb = { type: "assistant", content: [{ type: "tool", name: "react" }] }, first = owner("Start the fair"), second = owner("How many cars fit?");
  assert.equal(passedOver([first, thumb, second]), true);
  assert.equal(passedOver([first, thumb, second, { type: "synthetic", metadata: { source: EARLIER } }]), false, "said once");
  assert.equal(passedOver([first, reply("I'm starting six workers."), second]), false);
  assert.equal(passedOver([first, thumb]), false);
  assert.equal(passedOver([first, thumb, second, reply("20 cars.")]), false, "too late for a note");
});

test("what a worker left running holds the wrap-up only while it can still end soon", async () => {
  let waits = false;
  const { news, start, end } = chat({ busy: async (id) => id === "Map" && !waits });
  await start("Banner"); await start("Map");
  end("Banner"); end("Map");
  assert.equal(await news.step("root"), undefined, "its script still runs");
  waits = true;
  assert.equal((await news.step("root"))?.metadata.source, WRAP, "the script waits for a permission");
  const later = chat({ busy: async () => true });
  await later.start("A"); await later.start("B"); later.end("A"); later.end("B");
  const now = Date.now; Date.now = () => now() + 11 * 60_000;
  try { assert.equal((await later.news.step("root"))?.metadata.source, WRAP, "a server nobody stopped"); } finally { Date.now = now; }
});

const card = (answers, message = answers ? undefined : "The user left this question open and wrote a message instead.") => ({ type: "tool", name: "question", state: { status: message ? "error" : "completed", ...(message ? { error: { type: "unknown", message } } : {}), input: { questions: [{ header: "Logo", question: "Which logo goes on the banner?" }, { header: "Rust", question: "What does Rust cost?" }] }, ...(answers ? { metadata: { answers } } : {}) } });

test("a card in the same turn as the wrap-up ends the batch", async () => {
  for (const next of ["card", "owner"]) {
    const { news, messages, start, end } = chat();
    await start("A"); await start("B"); end("A"); end("B");
    await pause(10);
    messages.push({ type: "synthetic", metadata: (await news.step("root")).metadata, text: "" });
    assert.equal(await news.step("root"), undefined);
    messages.push(reply(AB));
    await pause(10);
    if (next === "card") messages.push({ type: "assistant", time: {}, content: [card()] }); else messages.push(owner("Thanks! Add the bus line."));
    assert.equal(await news.step("root"), undefined);
    await pause(10);
    await start("Bus line"); end("Bus line");
    assert.equal(await news.step("root"), undefined, "one small job, and nothing from before");
    assert.deepEqual(await news.stopped("root"), ["A", "B"], "what the wrap-up told isn't brought up again");
    assert.deepEqual(await news.stopped("root"), []);
  }
});

test("workers that ended while the card was open get a wrap-up of their own", async () => {
  const { news, messages, start, end } = chat();
  await start("A"); await start("B"); end("A"); end("B");
  await pause(10);
  messages.push({ type: "synthetic", metadata: (await news.step("root")).metadata, text: "" }, reply(AB));
  await pause(10);
  await start("C"); await start("D"); end("C"); end("D");
  messages.push({ type: "assistant", time: {}, content: [card([["A"], ["12"]])] });
  const note = await news.step("root");
  assert.match(note.text, /- C: reported back\n- D: reported back/);
  assert.doesNotMatch(note.text, /- A:/);
  messages.push({ type: "synthetic", ...note }, reply("C: The map was checked.\nD: The guide is ready."));
  assert.deepEqual(await news.stopped("root"), ["A", "B", "C", "D"]);
});

test("a remark on the work that goes on isn't the wrap-up", () => {
  const note = { type: "synthetic", metadata: { source: WRAP, tasks: ["A", "B"] } };
  const remark = { type: "assistant", content: [{ type: "text", text: AB }, { type: "tool", name: "subagent" }] };
  assert.equal(wrappedUp([note, remark, owner("How many cars?")]), false);
  assert.equal(wrappedUp([note, reply(LONG)]), false);
  assert.equal(wrappedUp([reply(LONG), owner("How many cars?")]), false);
  assert.equal(wrappedUp([note, reply(LONG), owner("How many cars?")]), false);
  assert.equal(wrappedUp([note, reply(AB), owner("How many cars?")]), true);
});

test("the next wrap-up names what the owner left open on a card", () => {
  const note = { type: "synthetic", metadata: { source: WRAP } }, asks = (part) => ({ type: "assistant", content: [part] });
  assert.deepEqual(leftOpen([note, asks(card([["A"], []]))]), ["Rust: What does Rust cost?"]);
  assert.equal(leftOpen([note, asks(card())]).length, 2, "they wrote instead of answering");
  assert.deepEqual(leftOpen([note, asks(card(undefined, HOLD))]), [], "held back, so never seen");
  assert.deepEqual(leftOpen([asks(card()), note]), [], "the wrap-up before this one has named it");
  assert.match(wrapNote([], ["Rust: What does Rust cost?"]), /earlier card:\n- Rust/);
  assert.doesNotMatch(wrapNote([]), /earlier card/);
});

test("a wrap-up that also updates the ledger closes its batch", () => {
  const wrap = { type: "synthetic", metadata: { source: WRAP, tasks: ["Banner"] } }, words = { type: "text", text: "Banner: The print matches." };
  const tool = (name) => ({ type: "tool", name, state: { status: "completed", input: {} } });
  const owner = { type: "user", text: "Thanks" };
  assert.equal(wrappedUp([wrap, { type: "assistant", content: [words, tool("ledger")] }, owner]), true);
  assert.equal(wrappedUp([wrap, { type: "assistant", content: [words, tool("subagent")] }, owner]), false);
});
