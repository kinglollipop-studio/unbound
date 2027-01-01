import assert from "node:assert/strict";
import { test } from "node:test";

import { ahead, dateOf, noted, planned, planText, ready, shaken } from "./plan.mjs";

const DAY = 86_400_000;
const DATE = "2026-03-31";
const TIME = "2026-03-31T12:00:00Z";
const NOW = Date.parse(TIME);
const step = (number, text, fields = {}) => ({ step: number, text, state: "todo", since: NOW, ...fields });
const change = (old, inputs) => planned(old, inputs, undefined, NOW);
const ledger = (fields) => ({ id: "guide", state: "open", changed: NOW, ...fields });

test("a partial update keeps the other steps in order", async () => {
  const old = [step(1, "Draft the guide", { state: "running", task: "writer" }),
    step(2, "Review the draft", { needs: [1] }), step(3, "Publish the guide", { due: DATE })];
  const steps = await change(old, [{ step: 2, text: "Review the new draft" }]);
  assert.deepEqual(steps.map(({ step }) => step), [1, 2, 3]);
  assert.deepEqual(steps[0], old[0]);
  assert.deepEqual(steps[2], old[2]);
  assert.equal(steps[1].text, "Review the new draft");
  assert.deepEqual(steps[1].needs, [1]);
  assert.equal(old[1].text, "Review the draft");
});

test("a step can start once the steps it needs are done", async () => {
  const steps = [step(1, "Write the guide"), step(2, "Review the guide", { needs: [1] })];
  assert.deepEqual(ready({ steps }).map(({ step }) => step), [1]);
  await assert.rejects(change(steps, [{ step: 2, state: "running" }]), /needs 1 \(Write the guide\) first/);
  const started = await change(steps, [
    { step: 2, state: "running" },
    { step: 1, state: "done", checked: "I read the whole guide and all sections are present." },
  ]);
  assert.equal(started[1].state, "running");
});

test("a milestone waits for open steps since the previous milestone", async () => {
  const steps = [step(1, "Revisit the outline"), step(2, "Outline agreed", { milestone: true, state: "done" }),
    step(3, "Write the guide"), step(4, "Guide ready", { milestone: true })];
  assert.deepEqual(ready({ steps }).map(({ step }) => step), [1, 3]);
  await assert.rejects(change(steps, [{ step: 4, state: "running" }]), /needs 3 \(Write the guide\) first/);
  const updated = await change(steps, [{ step: 3, state: "done", checked: "I read the guide and found all sections." }]);
  assert.deepEqual(ready({ steps: updated }).map(({ step }) => step), [1, 4]);
});

test("a new step with a worker cannot start before its prerequisite", async () => {
  const steps = [step(1, "Write the guide")];
  await assert.rejects(change(steps, [{ text: "Review the guide", task: "reviewer", needs: [1] }]),
    /needs 1 \(Write the guide\) first/);
});

test("a new milestone cannot start before the steps leading to it", async () => {
  const steps = [step(1, "Write the guide")];
  await assert.rejects(change(steps, [{ text: "Guide ready", milestone: true, state: "running" }]),
    /needs 1 \(Write the guide\) first/);
});

test("a new step cannot list itself as a prerequisite", async () => {
  await assert.rejects(change([], [{ text: "Write the guide", needs: [1] }]), /There is no step 1 to wait for/);
});

test("a date without a time uses the start of the day for a wait", () => {
  assert.equal(dateOf(DATE), new Date(2026, 2, 31).getTime());
  assert.equal(dateOf("2028-02-29"), new Date(2028, 1, 29).getTime());
});

test("a date with a time uses that time for a wait or deadline", () => {
  const time = "2026-03-31T00:15:00+02:00";
  const expected = Date.UTC(2026, 2, 30, 22, 15);
  assert.equal(dateOf(time), expected);
  assert.equal(dateOf(time, true), expected);
  assert.equal(dateOf("2026-03-31T17:00"), new Date(2026, 2, 31, 17).getTime());
});

test("a date in the wrong format is refused", () => {
  assert.throws(() => dateOf("March 31, 2026", true), /isn't a date/);
});

test("a day that does not exist is refused with or without a time", () => {
  for (const text of ["2026-02-30", "2026-02-30T17:00:00Z"]) {
    assert.throws(() => dateOf(text, true), /isn't a date/, text);
  }
});

test("a date-only deadline is due through the last moment of its day", () => {
  const end = new Date(2026, 2, 31, 23, 59, 59, 999).getTime();
  const item = ledger({ due: DATE });
  assert.equal(dateOf(DATE, true), end);
  assert.deepEqual(ahead(item, end).map(({ text }) => text), ["It is due today."]);
  assert.deepEqual(ahead(item, end + 1).map(({ text }) => text), [`It was due ${DATE}.`]);
});

test("a date-only wait is over at the first moment of its day", () => {
  const start = new Date(2026, 2, 31).getTime();
  const item = ledger({ steps: [step(1, "Add the figures", { state: "waiting", waits: "the totals", until: DATE })] });
  assert.deepEqual(ahead(item, start - 1), []);
  assert.deepEqual(ahead(item, start).map(({ text }) => text),
    [`Step 1, "Add the figures", waited for the totals until ${DATE}. See whether it is there.`]);
});

test("a worker's claim is refused as proof of a finished step", async () => {
  const steps = [step(1, "Check the export", { state: "running", task: "reviewer" })];
  await assert.rejects(change(steps, [{ step: 1, state: "done", checked: "The worker says it's done" }]),
    /look at the result yourself/);
  const checked = "I opened the export and counted all 24 rows.";
  const [done] = await change(steps, [{ step: 1, state: "done", checked }]);
  assert.equal(done.state, "done");
  assert.equal(done.checked, checked);
});

test("a changed decision marks its open steps that were left out of the update", () => {
  const steps = [step(1, "Review the layout"), step(2, "Prepare the images", { state: "running" }),
    step(3, "Write the copy", { state: "done" }), step(4, "Print a draft", { state: "dropped" }),
    step(5, "Check the colors"), step(6, "Record the credits")];
  const before = noted([], [{ text: "Use two columns", why: "It fits the draft", steps: [1, 2, 3, 4, 5] },
    { kind: "risk", text: "Credits may be missing", why: "Ask the author", steps: [6] }], NOW);
  const after = noted(before, [{ note: 1, text: "Use one column" }, { note: 2, text: "Credits may be late" }], NOW);
  const reviewed = shaken(steps, before, after, [5]);
  assert.deepEqual(reviewed.filter(({ review }) => review).map(({ step, review }) => [step, review]),
    [[1, "decision 1 changed"], [2, "decision 1 changed"]]);
});

test("withdrawing a decision marks the open steps it shaped", () => {
  const steps = [step(1, "Review the layout")];
  const before = noted([], [{ text: "Use two columns", why: "It fits the draft", steps: [1] }], NOW);
  const after = noted(before, [{ note: 1, settled: true }], NOW);
  assert.equal(shaken(steps, before, after)[0].review, "decision 1 changed");
});

const item = ledger({
  goal: "Publish the guide",
  steps: [
    step(1, "Write the outline", { state: "done", checked: "I read all the headings." }),
    step(2, "Outline agreed", { state: "done", milestone: true }),
    step(3, "Print the outline", { state: "dropped" }),
    step(4, "Write the guide", { state: "running", task: "writer" }),
    step(5, "Get illustrations", { state: "waiting", waits: "the illustrator" }),
    ...["Choose a title", "Collect examples", "Draft captions", "Collect credits", "Edit the glossary"]
      .map((text, i) => step(6 + i, text)),
    step(11, "Guide ready", { milestone: true, due: DATE }),
    step(12, "Proofread the guide", { needs: [4], review: "decision 1 changed" }),
  ],
  notes: noted([], [
    ...Array.from({ length: 5 }, (_, i) => [
      { text: `Decision ${i + 1}`, why: "It helps readers" },
      { kind: "risk", text: `Risk ${i + 1}`, why: "Check the source" },
    ]).flat(),
    { text: "Print copies", why: "For the launch", settled: true },
  ], NOW),
});
const stepNumbers = (text) => Array.from(text.matchAll(/^  (\d+)\. /gm), ([, number]) => Number(number));
const noteNumbers = (text) => Array.from(text.matchAll(/^  (?:Decided|Risk) .*?\(note (\d+)\b/gm), ([, number]) => Number(number));

test("the short plan shows current work, what can start, and the newest notes", () => {
  const text = planText(item, "short");
  assert.equal(planText(item), text);
  assert.deepEqual(stepNumbers(text), [4, 5, 6, 7, 8, 9, 12]);
  assert.deepEqual(noteNumbers(text), [4, 6, 8, 10, 3, 5, 7, 9]);
  assert.match(text, /2 of 11 steps done\. Next milestone: Guide ready, due 2026-03-31/);
  assert.match(text, /Look at it again, decision 1 changed/);
  assert.match(text, /and 2 more open/);
  assert.match(text, /and 2 older decisions and risks/);
});

test("the open plan shows every open step and uses reached milestones to summarize earlier work", () => {
  const text = planText(item, "open");
  assert.deepEqual(stepNumbers(text), [2, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
  assert.deepEqual(noteNumbers(text), [2, 4, 6, 8, 10, 1, 3, 5, 7, 9]);
  assert.match(text, /\[done\] Milestone: Outline agreed/);
});

test("the full plan includes finished steps and settled notes", () => {
  const text = planText(item, "all");
  assert.deepEqual(stepNumbers(text), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
  assert.deepEqual(noteNumbers(text), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
  assert.match(text, /\[done\] Write the outline: I read all the headings\./);
  assert.match(text, /\[dropped\] Print the outline/);
  assert.match(text, /\(note 11, settled\)/);
});

test("look-ahead findings have stable and distinct keys", async (t) => {
  const due = ledger({ due: TIME });
  const stepDue = ledger({ steps: [step(1, "Review the guide", { due: TIME })] });
  const milestoneDue = "2026-04-05T12:00:00Z";
  const waiting = { state: "waiting", waits: "the totals" };
  const cases = [
    ["the ledger is due soon", due, NOW - 60_000, `It is due ${TIME}.`],
    ["the ledger is overdue", due, NOW + 1, `It was due ${TIME}.`],
    ["a step is due soon", stepDue, NOW - 60_000, `Step 1, "Review the guide", is due ${TIME}.`],
    ["a step is overdue", stepDue, NOW + 1, `Step 1, "Review the guide", was due ${TIME}.`],
    ["a milestone due this week names the work still open before it", ledger({ steps: [
      step(1, "Write the guide"), step(2, "Guide ready", { milestone: true, due: milestoneDue }),
    ] }), NOW, `Step 2, "Guide ready", is due ${milestoneDue}. Still open before it: 1. Write the guide.`],
    ["a dated wait is over", ledger({ steps: [step(1, "Add the figures", { ...waiting, until: TIME })] }),
      NOW, `Step 1, "Add the figures", waited for the totals until ${TIME}. See whether it is there.`],
    ["an undated wait has dragged on", ledger({ steps: [step(1, "Add the figures", { ...waiting, since: NOW - 3 * DAY })] }),
      NOW, 'Step 1, "Add the figures", has waited for the totals since 2026-03-28.'],
    ["all steps are finished and the ledger is still open", ledger({ steps: [step(1, "Write the guide", { state: "done" })] }),
      NOW, "Every step is done, but it is still open. Archive it with its outcome, or add what is missing."],
    ["a quiet plan has work that can start", ledger({ changed: NOW - DAY, steps: [step(1, "Write the guide", { since: NOW - DAY })] }),
      NOW, "Nothing is under way, and this can start: 1. Write the guide."],
    ["a plan with several open steps comes up for another look", ledger({ asked: NOW - 3 * DAY,
      steps: Array.from({ length: 6 }, (_, i) => step(i + 1, `Write section ${i + 1}`)),
    }), NOW, "6 steps are open."],
  ];
  const keys = new Set();
  for (const [name, item, at, message] of cases) {
    await t.test(name, () => {
      const findings = ahead(item, at);
      assert.deepEqual(findings.map(({ text }) => text), [message]);
      const [{ key }] = findings;
      assert.equal(typeof key, "string");
      assert.ok(key);
      assert.deepEqual(ahead(item, at + 1_000), findings);
      assert.equal(keys.has(key), false, `Repeated finding key ${key}`);
      keys.add(key);
    });
  }
});

test("a step that says what it waits for is waiting", async () => {
  const [signature] = await planned([], [{ text: "Signature", waits: "your signature", until: "2027-01-08", owner: true }]);
  assert.deepEqual([signature.state, signature.waits, signature.until, signature.owner], ["waiting", "your signature", "2027-01-08", true]);
  const [done] = await planned([signature], [{ step: 1, state: "done", checked: "Signed page" }]);
  assert.equal((await planned([done], [{ step: 1, waits: "nothing" }]))[0].state, "done");
});
