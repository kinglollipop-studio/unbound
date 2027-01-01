import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { unreadTurn } from "./unread-visibility.mjs";

const shared = JSON.parse(readFileSync(new URL("../../apple/Tests/StockOpenCode/unread-visibility.json", import.meta.url)));
const text = (value) => ({ type: "text", text: value });
const assistant = (parts) => ({ type: "assistant", finish: "stop", content: parts.map(text) });
for (const scenario of shared) {
  test(`native transcript visibility: ${scenario.id}`, () => {
    const { source, state, prior, beforeTool, keepPreamble, failedHandoff, followUp, afterTool, parts, request, outcome = "succeeded" } = scenario;
    const wake = source === "owner" ? { type: "user", metadata: { "unbound.owner": true } }
      : source === "handoff" ? { type: "user", text: "How did it go?", metadata: { sessionOrigin: { sessionID: "ses_other" } } }
      : source === "labelled-check" ? { type: "user", text: "Please check the status.", metadata: { source: "unbound-check" } }
      : { type: "synthetic", metadata: { source, state } };
    const fixtureTool = failedHandoff ? { id: "call", type: "tool", name: "execute", state: {
      status: "completed", metadata: { toolCalls: [
        { tool: "opencode.session.prompt", input: { sessionID: "ses_other" }, status: "error" },
      ] } } } : { id: "read", type: "tool", name: "read", state: { status: "completed" } };
    const work = beforeTool ? [{ id: "preamble", type: "assistant", finish: "tool-calls", model: { providerID: "claude-agent" },
      content: [text(beforeTool), fixtureTool] }] : [];
    const later = followUp ? [{ type: "synthetic", metadata: { source: followUp } }] : [];
    const rows = [{ type: "idle" }, wake, ...(afterTool ? [] : later), ...(prior ? [assistant([prior])] : []),
      ...work, ...(afterTool ? later : []), assistant(parts),
      { type: "idle", outcome }];
    assert.equal(unreadTurn(rows, { openRequest: !!request, keep: keepPreamble ? ["preamble"] : [] }),
      scenario.visible ? "visible" : "quiet");
  });
}

const quietLine = "<quiet>No update.</quiet>";
const wake = (source = "subagent", metadata = {}) => ({ type: "synthetic", metadata: { source, ...metadata } });
const idle = (outcome = "succeeded") => ({ type: "idle", outcome });
const tool = (name, state = {}) => ({ id: "call", type: "tool", name, state: { status: "completed", ...state } });
const picture = (name = "/tmp/sample.png", mime = "image/png") =>
  ({ type: "file", mime, name, uri: `data:${mime};base64,AAAA` });
const work = (parts) => ({ id: "work", type: "assistant", finish: "tool-calls", content: parts });

test("a picture the agent only looked at through a tool stays quiet", () => {
  const turn = [
    { type: "idle" }, wake(),
    work([tool("read", { content: [picture("/tmp/sample.png")] })]),
    assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(turn), "quiet");
});

test("a picture from a read in a code step stays quiet beside a text-only call", () => {
  const turn = [
    { type: "idle" }, wake(),
    work([tool("execute", {
      content: [picture("/tmp/sample.png")],
      metadata: { toolCalls: [
        { tool: "read", status: "completed", input: { path: "/tmp/sample.png" } },
        { tool: "opencode.session.prompt", status: "completed", input: { sessionID: "ses_peer" } },
      ] },
    })]),
    assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(turn), "quiet");
});

test("a picture or file not proved to be an inspection stays visible", () => {
  const unmatched = [
    { type: "idle" }, wake(),
    work([tool("execute", {
      content: [picture("/tmp/sample.png")],
      metadata: { toolCalls: [
        { tool: "read", status: "completed", input: { path: "/tmp/other.png" } },
        { tool: "write", status: "completed", input: { path: "/tmp/sample.png" } },
      ] },
    })]),
    assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(unmatched), "visible");
  const shared = [
    { type: "idle" }, wake(),
    work([tool("execute", {
      content: [picture("/tmp/sample.png"), { type: "file", mime: "application/pdf", name: "/tmp/sample.pdf",
        uri: "data:application/pdf;base64,AAAA" }],
      metadata: { toolCalls: [{ tool: "read", status: "completed", input: { path: "/tmp/sample.png" } }] },
    })]),
    assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(shared), "visible");
});

test("a question card beside a looked-at picture stays visible", () => {
  const turn = [
    { type: "idle" }, wake(),
    work([tool("read", { content: [picture()] }), tool("question")]),
    assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(turn), "visible");
});

test("a waiting note for another agent folds its working note, while an owner update keeps it", () => {
  const note = [text("I will inspect the sample before changing it.")];
  const watched = [
    { type: "idle" }, wake("unbound-updates", { "unbound.repliesTo": ["ses_peer"] }),
    work([...note, tool("read")]), assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(watched), "quiet");
  const ownerUpdate = [
    { type: "idle" }, wake("unbound-updates"),
    work([...note, tool("read")]), assistant([quietLine]), idle(),
  ];
  assert.equal(unreadTurn(ownerUpdate), "visible");
});
