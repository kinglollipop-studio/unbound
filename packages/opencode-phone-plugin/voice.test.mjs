import assert from "node:assert/strict";
import test from "node:test";

import { attachVoice, voiceSession } from "./voice.mjs";

const STREAM = "MZfixture";
const URL = "wss://example.test/realtime";
const TOKEN = "fixture-token";
const AUDIO = Buffer.alloc(160, 0xff).toString("base64");
const PCMU = { format: { type: "audio/pcmu" } };
const created = { type: "session.created", session: { audio: { input: { ...PCMU, transcription: { model: "gpt-transcribe" } }, output: PCMU } } };
const start = {
  streamSid: STREAM,
  callSid: "CAfixture",
  tracks: ["inbound"],
  mediaFormat: { encoding: "audio/x-mulaw", sampleRate: 8000, channels: 1 },
  customParameters: { grant: "fixture" },
};
const tick = () => new Promise((resolve) => setImmediate(resolve));

function fixture(t, options = {}) {
  const phoneSent = [];
  const modelSent = [];
  const responses = () => modelSent.filter((frame) => frame.type === "response.create").map((frame) => frame.response);
  const opens = [];
  const minted = [];
  const questions = [];
  let phoneClosed = 0;
  let modelClosed = 0;
  const model = new EventTarget();
  model.readyState = 0;
  model.send = (value) => modelSent.push(JSON.parse(value));
  model.close = () => { model.readyState = 3; modelClosed++; };
  const phone = {
    send: (value) => phoneSent.push(JSON.parse(value)),
    close: () => { phoneClosed++; },
  };
  const bridge = attachVoice(phone, {
    validateStart: (value) => value.customParameters.grant === "fixture",
    authorizeDigit: () => true,
    mint: async () => { minted.push(true); return { url: URL, token: TOKEN }; },
    openSocket: (...args) => { opens.push(args); return model; },
    ask: async (...args) => { questions.push(args); args[1].onAccepted(); return "Fixture answer."; },
    ...options,
  });
  t.after(() => bridge.close());
  const emit = (value) => model.dispatchEvent(new MessageEvent("message", { data: JSON.stringify(value) }));
  const frame = (value) => bridge.message(JSON.stringify({ streamSid: STREAM, ...value }));
  const begin = (value = start) => {
    frame({ event: "start", start: value });
    if (!Object.hasOwn(options, "authorizeDigit")) {
      frame({ event: "dtmf", dtmf: { track: "inbound", digit: String(0) } });
    }
  };
  const media = () => frame({ event: "media", media: { track: "inbound", payload: AUDIO } });
  const open = () => { model.readyState = 1; model.dispatchEvent(new Event("open")); };
  const ready = async () => { begin(); await tick(); open(); emit(created); };
  const response = (id = "resp_first") => emit({ type: "response.created", response: { id } });
  const done = (id, output = [], status = "completed") => {
    emit({ type: "response.done", response: { id, output, status } });
  };
  const audio = (id, itemId = "item_1") => {
    emit({ type: "response.output_audio.delta", response_id: id, item_id: itemId, content_index: 0, delta: AUDIO });
  };
  const commit = (id) => emit({ type: "input_audio_buffer.committed", item_id: id });
  const transcript = (id, text) => emit({
    type: "conversation.item.input_audio_transcription.completed", item_id: id, content_index: 0, transcript: text,
  });
  const utterance = (id, text) => { commit(id); transcript(id, text); };
  const finishSpeech = (id = "resp_greeting") => { response(id); done(id); };
  return { bridge, phoneSent, modelSent, opens, minted, questions, emit, frame, begin, media, open, ready, response, done, audio,
    commit, transcript, utterance, responses, finishSpeech, model,
    closures: () => [phoneClosed, modelClosed] };
}

test("the nested native voice session uses PCMU and preserves the shared Watch preferences", () => {
  const session = voiceSession({ voice: "cedar", speed: "slower", replyTiming: "patient", style: ' A "warm" voice. ' });
  assert.equal(session.type, "realtime");
  assert.deepEqual(session.audio.input.format, { type: "audio/pcmu" });
  assert.deepEqual(session.audio.output, { format: { type: "audio/pcmu" }, voice: "cedar", speed: 0.85 });
  assert.equal(session.audio.input.turn_detection.type, "semantic_vad");
  assert.equal(session.audio.input.turn_detection.eagerness, "low");
  assert.deepEqual(session.audio.input.transcription, { model: "gpt-transcribe" });
  assert.deepEqual(session.tools, []);
  assert.equal(session.audio.input.turn_detection.create_response, false);
  assert.equal(session.audio.input.turn_detection.interrupt_response, true);
  assert.match(session.instructions, /approve.*phone|phone.*approve/i);
  assert.match(session.instructions, /Speaking style preference: "A \\"warm\\" voice\."/);
});

test("malformed or unsupported preferences leave the defaults; style has the Watch byte budget", () => {
  const defaults = voiceSession(null);
  assert.deepEqual(voiceSession({ voice: "unknown", speed: 100, replyTiming: "invalid", style: {} }), defaults);
  assert.equal(defaults.audio.output.voice, "marin");
  assert.equal(defaults.audio.output.speed, undefined);
  assert.equal(defaults.audio.input.turn_detection.eagerness, undefined);
  const session = voiceSession({ speed: "faster", replyTiming: "quick", style: "🙂".repeat(257) });
  assert.equal(session.audio.output.speed, 1.15);
  assert.equal(session.audio.input.turn_detection.eagerness, "high");
  assert.equal(session.instructions.split("🙂").length - 1, 256);
});

test("the start validator sees the nested Twilio start once, and denied calls never mint or open", async (t) => {
  const checked = [];
  const wire = fixture(t, { validateStart: (payload) => { checked.push(payload); return false; } });
  wire.media();
  wire.begin();
  wire.begin();
  await tick();
  assert.deepEqual(checked, [start]);
  assert.deepEqual(wire.minted, []);
  assert.deepEqual(wire.opens, []);
  assert.deepEqual(wire.closures(), [1, 0]);
});

test("invalid media negotiation and asynchronous authorization fail closed", async (t) => {
  const malformed = fixture(t);
  malformed.begin({ ...start, mediaFormat: { ...start.mediaFormat, sampleRate: 24000 } });
  const asyncAuth = fixture(t, { validateStart: async () => true });
  asyncAuth.begin();
  await tick();
  for (const wire of [malformed, asyncAuth]) {
    assert.deepEqual(wire.minted, []);
    assert.deepEqual(wire.closures(), [1, 0]);
  }
});

function dtmf(wire, digit, streamSid = STREAM) {
  wire.frame({ event: "dtmf", streamSid, dtmf: { track: "inbound_track", digit } });
}

test("only matching DTMF after a validated start can complete the PIN and mint once", async (t) => {
  const digits = [];
  const wire = fixture(t, { authorizeDigit: (digit) => {
    digits.push(digit);
    if (digits.length === 2) return digits.join("") === "12";
  } });
  dtmf(wire, "9");
  wire.begin();
  dtmf(wire, "9", "MZother");
  wire.media();
  dtmf(wire, "1");
  await tick();
  assert.deepEqual(digits, ["1"]);
  assert.deepEqual(wire.minted, []);

  dtmf(wire, "2");
  dtmf(wire, "3");
  await tick();
  wire.open();
  assert.deepEqual(wire.modelSent, []);
  wire.emit(created);
  wire.emit(created);
  dtmf(wire, "4");
  assert.deepEqual(digits, ["1", "2"]);
  assert.deepEqual(wire.minted, [true]);
  assert.equal(wire.responses().length, 1);
  assert.match(wire.responses()[0].instructions, /hi|hello/i);
  assert.deepEqual(wire.questions, []);
});

test("a denied PIN closes without minting even if later digits would be accepted", async (t) => {
  const wire = fixture(t, { authorizeDigit: (digit) => digit === "1" });
  wire.begin();
  dtmf(wire, "9");
  dtmf(wire, "1");
  await tick();
  assert.deepEqual(wire.closures(), [1, 0]);
  assert.deepEqual(wire.minted, []);
  assert.deepEqual(wire.responses(), []);
});

test("the pending PIN expires without minting", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const wire = fixture(t, { authorizeDigit: (digit) => digit === "2" || undefined });
  wire.begin();
  dtmf(wire, "1");
  t.mock.timers.tick(10_000);
  dtmf(wire, "2");
  await tick();
  assert.deepEqual(wire.closures(), [1, 0]);
  assert.deepEqual(wire.minted, []);
});

test("a caller can hang up during PIN entry without minting", async (t) => {
  const wire = fixture(t, { authorizeDigit: (digit) => digit === "2" || undefined });
  wire.begin();
  dtmf(wire, "1");
  wire.frame({ event: "stop" });
  dtmf(wire, "2");
  await tick();
  assert.deepEqual(wire.closures(), [1, 0]);
  assert.deepEqual(wire.minted, []);
});

test("an omitted PIN authority fails closed instead of opening a voice session", async (t) => {
  const wire = fixture(t, { authorizeDigit: undefined });
  wire.begin();
  dtmf(wire, "1");
  await tick();
  assert.deepEqual(wire.minted, []);
  assert.deepEqual(wire.closures(), [1, 0]);
});

test("no voice opens until the durable final PIN check resolves", async (t) => {
  let finish;
  const accepted = new Promise(resolve => { finish = resolve; });
  const wire = fixture(t, { authorizeDigit: () => accepted });
  wire.begin();
  dtmf(wire, String(0));
  await tick();
  assert.deepEqual(wire.minted, []);
  finish(true);
  await tick();
  assert.deepEqual(wire.minted, [true]);
});

test("only valid inbound audio after session creation is relayed without transcoding", async (t) => {
  const wire = fixture(t);
  wire.frame({ event: "connected", protocol: "Call", version: "1.0.0" });
  wire.begin();
  wire.media();
  await tick();
  wire.open();
  wire.media();
  wire.emit(created);
  wire.frame({ event: "media", streamSid: "MZother", media: { track: "inbound", payload: AUDIO } });
  wire.frame({ event: "media", media: { track: "outbound", payload: AUDIO } });
  wire.frame({ event: "media", media: { track: "inbound", payload: "not base64" } });
  wire.bridge.message(Buffer.from(JSON.stringify({ streamSid: STREAM, event: "media", media: { track: "inbound", payload: AUDIO } })));
  assert.deepEqual(wire.opens, [[URL, TOKEN]]);
  assert.deepEqual(wire.modelSent.filter(({ type }) => type !== "response.create"),
    [{ type: "input_audio_buffer.append", audio: AUDIO, event_id: "phone-2" }]);
});

test("interrupting playback clears Twilio, truncates to acknowledged audio, and drops stale deltas", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.response();
  wire.audio("resp_first");
  assert.deepEqual(wire.phoneSent[0], { event: "media", streamSid: STREAM, media: { payload: AUDIO } });
  const firstMark = wire.phoneSent[1].mark;
  wire.frame({ event: "mark", mark: firstMark });
  wire.audio("resp_first");
  const clearedMark = wire.phoneSent[3].mark;
  wire.emit({ type: "input_audio_buffer.speech_started" });
  assert.deepEqual(wire.phoneSent.at(-1), { event: "clear", streamSid: STREAM });
  assert.deepEqual(wire.modelSent.at(-1), {
    type: "conversation.item.truncate", item_id: "item_1", content_index: 0, audio_end_ms: 20, event_id: "phone-2",
  });
  wire.frame({ event: "mark", mark: clearedMark });
  wire.audio("resp_first");
  assert.equal(wire.phoneSent.length, 5);
  wire.done("resp_first", [], "cancelled");
  wire.emit({ type: "input_audio_buffer.speech_stopped" });
  wire.utterance("turn", "Find the fixture");
  await tick();
  wire.response("resp_next");
  wire.audio("resp_first");
  assert.equal(wire.phoneSent.length, 5);
  wire.audio("resp_next", "item_2");
  assert.equal(wire.phoneSent[5].event, "media");
});

test("only a committed final transcript reaches OpenCode, once, and a native answer is spoken", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.transcript("unknown", "Do not send this");
  wire.commit("turn_1");
  wire.emit({ type: "conversation.item.input_audio_transcription.delta", item_id: "turn_1", delta: "Find the" });
  assert.equal(wire.questions.length, 0);
  wire.transcript("turn_1", "  Find the fixture  ");
  wire.transcript("turn_1", "Do not send a duplicate");
  wire.utterance("turn_1", "Do not recreate this item");
  await tick();
  assert.equal(wire.questions.length, 1);
  assert.equal(wire.questions[0][0], "Find the fixture");
  assert.equal(wire.questions[0][1].signal.aborted, false);
  assert.match(JSON.stringify(wire.responses().at(-1)), /Fixture answer\./);
  assert.equal(wire.responses().length, 2);
});

test("blank and failed transcripts ask the caller to repeat, without sending work", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("turn_blank", " \t ");
  assert.match(wire.responses().at(-1).instructions, /repeat/i);
  wire.finishSpeech("resp_blank");
  wire.commit("turn_failed");
  wire.emit({ type: "conversation.item.input_audio_transcription.failed", item_id: "turn_failed", content_index: 0,
    error: { message: "Sensitive detail" } });
  wire.transcript("turn_failed", "A retry of the failed transcript");
  assert.match(wire.responses().at(-1).instructions, /repeat/i);
  assert.doesNotMatch(JSON.stringify(wire.responses()), /Sensitive detail|passed to Everything/i);
  assert.equal(wire.responses().length, 3);
  assert.deepEqual(wire.questions, []);
});

test("out-of-order finals are forwarded in caller turn order", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.commit("first");
  wire.commit("second");
  wire.transcript("second", "second utterance");
  assert.deepEqual(wire.questions, []);
  wire.transcript("first", "first utterance");
  assert.deepEqual(wire.questions.map(([request]) => request), ["first utterance", "second utterance"]);
});

test("a missing transcript asks for a repeat and releases following turns", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.commit("missing");
  wire.utterance("second", "second utterance");
  t.mock.timers.tick(10_000);
  assert.match(wire.responses().at(-1).instructions, /repeat/i);
  wire.transcript("missing", "Too late");
  assert.deepEqual(wire.questions.map(([request]) => request), ["second utterance"]);
});

test("only a positive native receipt triggers the slow update, and the call keeps listening", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  let accept, finish;
  const requests = [];
  const wire = fixture(t, { ask: (request, { onAccepted }) => {
    requests.push(request);
    if (request === "Second request") return Promise.resolve("Conversation busy");
    return new Promise((resolve) => { accept = onAccepted; finish = resolve; });
  } });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "Slow request");
  t.mock.timers.tick(3_000);
  assert.equal(wire.responses().length, 1);
  accept();
  accept();
  assert.equal(wire.responses().length, 2);
  assert.match(wire.responses().at(-1).instructions, /passed to Everything/i);

  wire.response("resp_status");
  wire.audio("resp_status");
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "second" });
  assert.equal(wire.phoneSent.at(-1).event, "clear");
  wire.media();
  assert.equal(wire.modelSent.at(-1).type, "input_audio_buffer.append");
  wire.done("resp_status", [], "cancelled");
  wire.utterance("second", "Second request");
  await tick();
  assert.deepEqual(requests, ["Slow request", "Second request"]);
  assert.match(wire.responses().at(-1).instructions, /couldn.t confirm/i);
  wire.finishSpeech("resp_busy");
  finish("The slow answer.");
  await tick();
  assert.match(JSON.stringify(wire.responses().at(-1)), /The slow answer\./);
});

test("a fast answer skips the slow update", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "Fast request");
  await tick();
  t.mock.timers.tick(3_000);
  assert.equal(wire.responses().length, 2);
  assert.doesNotMatch(JSON.stringify(wire.responses()), /passed to Everything/i);
});

test("an admission failure never reads a returned answer or fabricates success", async (t) => {
  const wire = fixture(t, { ask: async () => "Misleading success." });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "Please do this");
  await tick();
  assert.match(wire.responses().at(-1).instructions, /couldn.t confirm/i);
  assert.doesNotMatch(JSON.stringify(wire.responses()), /Misleading success|passed to Everything/i);
});

test("a relay timeout after admission is not mistaken for a submission failure", async (t) => {
  const wire = fixture(t, { ask: async (_request, { onAccepted }) => {
    onAccepted();
    throw new DOMException("Fixture timeout", "TimeoutError");
  } });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "A longer request");
  await tick();
  assert.match(wire.responses().at(-1).instructions, /received.*ran out of time/i);
  assert.deepEqual(wire.closures(), [0, 0]);
});

test("hangup aborts delivery and ignores late realtime data or an OpenCode answer", async (t) => {
  let settle;
  let delivery, accept;
  const wire = fixture(t, { ask: (request, { signal, onAccepted }) => {
    delivery = signal;
    accept = onAccepted;
    return new Promise((resolve) => { settle = resolve; });
  } });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("turn", "Find the fixture");
  await tick();
  const messageCount = wire.modelSent.length;
  wire.frame({ event: "stop", stop: { callSid: start.callSid } });
  assert.equal(delivery.aborted, true);
  accept();
  settle("Late private answer.");
  wire.audio("resp_first");
  wire.bridge.close();
  await tick();
  assert.deepEqual(wire.closures(), [1, 1]);
  assert.equal(wire.modelSent.length, messageCount);
  assert.deepEqual(wire.phoneSent, []);
});

test("a stop during mint does not open a late provider socket", async (t) => {
  let settle;
  const wire = fixture(t, { mint: () => new Promise((resolve) => { settle = resolve; }) });
  wire.begin();
  await tick();
  wire.frame({ event: "stop" });
  settle({ url: URL, token: TOKEN });
  await tick();
  assert.deepEqual(wire.opens, []);
  assert.deepEqual(wire.closures(), [1, 0]);
});

test("an upstream socket error tears down both sides", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.model.dispatchEvent(new Event("error"));
  assert.deepEqual(wire.closures(), [1, 1]);
  assert.deepEqual(wire.phoneSent, []);
});

test("an explicit non-PCMU provider session closes before any caller audio leaves", async (t) => {
  const wire = fixture(t);
  wire.begin();
  await tick();
  wire.open();
  wire.emit({ type: "session.created", session: { audio: { input: { format: { type: "audio/pcm" } } } } });
  wire.media();
  assert.deepEqual(wire.closures(), [1, 1]);
  assert.deepEqual(wire.modelSent, []);
});

test("native answers arriving during caller speech wait for a clear moment", async (t) => {
  let settle;
  const wire = fixture(t, { ask: (_request, { onAccepted }) => {
    onAccepted();
    return new Promise((resolve) => { settle = resolve; });
  } });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "Find the fixture");
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "second" });
  settle("Fixture answer.");
  await tick();
  assert.equal(wire.responses().length, 1);
  wire.emit({ type: "input_audio_buffer.speech_stopped", item_id: "second" });
  assert.equal(wire.responses().length, 1);
  wire.commit("second");
  assert.equal(wire.responses().length, 2);
});

test("unverified transcription configuration never greets or forwards caller media", async (t) => {
  const wire = fixture(t);
  wire.begin();
  await tick();
  wire.open();
  wire.emit({ type: "session.created", session: { audio: { input: PCMU, output: PCMU } } });
  wire.media();
  assert.deepEqual(wire.closures(), [1, 1]);
  assert.deepEqual(wire.modelSent, []);
});

test("a pending relay lasts through the configured 60 minute cap and the warning is one minute early", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 10_000 });
  let delivery, finish;
  const wire = fixture(t, {
    callExpiry: () => 3_610_000,
    ask: (_request, { signal, onAccepted }) => {
      delivery = signal;
      onAccepted();
      return new Promise((resolve) => { finish = resolve; });
    },
  });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "A longer request");
  t.mock.timers.tick(3_000);
  wire.finishSpeech("resp_status");
  t.mock.timers.tick(3_536_999);
  assert.equal(delivery.aborted, false);
  assert.equal(wire.responses().length, 2);
  assert.deepEqual(wire.closures(), [0, 0]);
  t.mock.timers.tick(1);
  assert.equal(wire.responses().length, 3);
  assert.match(wire.responses().at(-1).instructions, /one minute/i);
  wire.finishSpeech("resp_warning");
  t.mock.timers.tick(59_999);
  assert.deepEqual(wire.closures(), [0, 0]);
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "ongoing" });
  t.mock.timers.tick(1);
  assert.deepEqual(wire.closures(), [1, 1]);
  assert.equal(delivery.aborted, true);
  finish("The answer arrived after the call.");
  await tick();
  assert.equal(wire.responses().length, 3);
});

test("the quota warning waits for caller speech but the absolute cap stays fixed", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 10_000 });
  const wire = fixture(t, { callExpiry: () => 130_000 });
  await wire.ready();
  wire.finishSpeech();
  t.mock.timers.tick(59_000);
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "turn" });
  t.mock.timers.tick(4_000);
  assert.equal(wire.responses().length, 1);
  wire.commit("turn");
  assert.match(wire.responses().at(-1).instructions, /one minute/i);
  t.mock.timers.tick(57_000);
  assert.deepEqual(wire.closures(), [1, 1]);
});

test("a call cannot wait indefinitely for the model session or stay open past the call cap", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const opening = fixture(t);
  opening.begin();
  await tick();
  opening.open();
  t.mock.timers.tick(10_000);
  assert.deepEqual(opening.closures(), [1, 1]);

  const live = fixture(t);
  await live.ready();
  t.mock.timers.tick(1_199_999);
  assert.deepEqual(live.closures(), [0, 0]);
  t.mock.timers.tick(1);
  assert.deepEqual(live.closures(), [1, 1]);
});


test("trusted start greets without DTMF; a pressed digit is ignored", async (t) => {
  const logs = [];
  const wire = fixture(t, { skipPin: () => true, authorizeDigit: () => assert.fail("trusted PIN check"),
    log: (event, fields) => logs.push({ event, ...fields }) });
  await wire.ready();
  dtmf(wire, "1");
  assert.equal(wire.minted.length, 1);
  assert.match(wire.responses()[0].instructions, /talking to Everything/);
  assert.ok(logs.some(({ event, outcome }) => event === "pin" && outcome === "skipped"));
});

function modelError(wire, frame, code = "invalid_value") {
  assert.match(frame.event_id, /^phone-\d+$/);
  wire.emit({ type: "error", event_id: "server-event-id",
    error: { event_id: frame.event_id, type: "invalid_request_error", code, message: "private provider detail" } });
}

test("a correlated create rejection retries the same speech once; stale errors cannot release a later create", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  const first = wire.modelSent.at(-1);
  modelError(wire, first);
  const retry = wire.modelSent.at(-1);
  assert.notEqual(retry.event_id, first.event_id);
  assert.deepEqual(retry.response, first.response);
  modelError(wire, first);
  assert.equal(wire.responses().length, 2);
  modelError(wire, retry);
  assert.equal(wire.responses().length, 2);
  wire.utterance("turn", "A later question");
  await tick();
  assert.equal(wire.responses().length, 3);
  assert.deepEqual(wire.closures(), [0, 0]);
});

test("failed answer and no-audio incomplete retry once, then try a chat notice and keep listening", async (t) => {
  const logs = [];
  const wire = fixture(t, { log: (event, fields) => logs.push({ event, ...fields }) });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "private caller request");
  await tick();
  const answer = wire.responses().at(-1);
  wire.response("answer-1");
  wire.done("answer-1", [], "failed");
  assert.equal(wire.responses().length, 3);
  assert.deepEqual(wire.responses().at(-1), answer);
  wire.response("answer-2");
  wire.done("answer-2", [], "incomplete");
  assert.match(wire.responses().at(-1).instructions, /answer is in .*chat/i);
  assert.equal(wire.responses().length, 4);
  wire.response("notice");
  wire.done("notice", [], "failed");
  assert.equal(wire.responses().length, 4);
  assert.deepEqual(wire.closures(), [0, 0]);
  assert.deepEqual(logs.filter(({ event }) => event === "speech-failed").map(({ reason }) => reason),
    ["failed", "incomplete", "failed"]);
  wire.utterance("second", "another request");
  await tick();
  assert.equal(wire.responses().length, 5);
});

test("an incomplete speech with audio does not repeat what was already spoken", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.response();
  wire.audio("resp_first");
  wire.done("resp_first", [], "incomplete");
  wire.frame({ event: "mark", mark: wire.phoneSent.at(-1).mark });
  assert.equal(wire.responses().length, 1);
  assert.deepEqual(wire.closures(), [0, 0]);
});

test("an incomplete response with no audio retries after caller speech ends", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.response();
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "turn" });
  wire.done("resp_first", [], "incomplete");
  assert.equal(wire.responses().length, 1, "do not retry over the caller");
  wire.commit("turn");
  assert.deepEqual(wire.responses(), [wire.responses()[0], wire.responses()[0]]);
});

test("interrupting the last buffered audio of a failed repeatable announcement does not queue a second retry", async (t) => {
  const wire = fixture(t);
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("blank", " ");
  wire.response("failed");
  wire.audio("failed");
  wire.done("failed", [], "failed");
  assert.equal(wire.responses().length, 2, "retry waits for old playout");
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "next" });
  wire.commit("next");
  assert.equal(wire.responses().length, 3);
  wire.finishSpeech("retry");
  assert.equal(wire.responses().length, 3);
});

test("provider errors before ready and a burst of errors after ready end the call", async (t) => {
  const opening = fixture(t);
  opening.begin();
  await tick();
  opening.open();
  opening.emit({ type: "error" });
  assert.deepEqual(opening.closures(), [1, 1]);
  const live = fixture(t);
  await live.ready();
  live.emit({ type: "error" });
  assert.deepEqual(live.closures(), [0, 0]);
  for (let i = 0; i < 40; i++) live.emit({ type: "error" });
  assert.deepEqual(live.closures(), [1, 1]);
});

test("interrupted greeting survives a truncate error, plays the working cue during a 24-second wait, and speaks two answers", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  let accept, finish;
  const questions = [], logs = [];
  const wire = fixture(t, { ask: (text, { onAccepted }) => {
    questions.push(text);
    if (questions.length > 1) { onAccepted(); return "Second private answer"; }
    return new Promise((resolve) => { accept = onAccepted; finish = resolve; });
  }, log: (event, fields) => logs.push({ event, ...fields }) });
  await wire.ready();
  wire.response("greeting");
  wire.audio("greeting");
  wire.frame({ event: "mark", mark: wire.phoneSent.at(-1).mark });
  wire.audio("greeting");
  const cleared = wire.phoneSent.at(-1).mark;
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "turn-1" });
  assert.equal(wire.phoneSent.at(-1).event, "clear");
  const truncate = wire.modelSent.at(-1);
  assert.equal(truncate.audio_end_ms, 20);
  wire.frame({ event: "mark", mark: cleared });
  wire.emit({ type: "input_audio_buffer.speech_stopped", item_id: "turn-1" });
  wire.utterance("turn-1", "First private question");
  modelError(wire, truncate);
  wire.emit({ type: "error", error: { type: "invalid_request_error", code: "response_cancel_not_active" } });
  wire.done("greeting", [], "cancelled");
  assert.deepEqual(wire.closures(), [0, 0]);
  t.mock.timers.tick(2_000);
  assert.equal(wire.phoneSent.length, 5);
  accept();
  t.mock.timers.tick(1_000);
  assert.match(wire.responses().at(-1).instructions, /passed to Everything/);
  wire.finishSpeech("progress");
  t.mock.timers.tick(6_999);
  assert.equal(wire.phoneSent.length, 5);
  t.mock.timers.tick(1);
  const [cue, cueMark] = wire.phoneSent.slice(-2);
  assert.equal(cue.event, "media");
  assert.equal(Buffer.from(cue.media.payload, "base64").length, 1080);
  assert.notEqual(cue.media.payload, AUDIO);
  wire.frame({ event: "mark", mark: cueMark.mark });
  t.mock.timers.tick(15_999);
  assert.equal(wire.phoneSent.length, 7);
  t.mock.timers.tick(1);
  assert.equal(wire.phoneSent.length, 9);
  const secondCueMark = wire.phoneSent.at(-1).mark;
  finish("First private answer");
  await tick();
  assert.equal(wire.phoneSent.at(-1).event, "clear", "the answer preempts buffered cue audio");
  wire.frame({ event: "mark", mark: secondCueMark });
  assert.match(JSON.stringify(wire.responses().at(-1)), /First private answer/);
  wire.response("answer-1");
  wire.audio("answer-1", "answer-item");
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "turn-2" });
  assert.equal(wire.modelSent.at(-1).audio_end_ms, 0, "cue acknowledgement does not advance speech playback");
  wire.done("answer-1", [], "cancelled");
  wire.utterance("turn-2", "Second private question");
  await tick();
  assert.match(JSON.stringify(wire.responses().at(-1)), /Second private answer/);
  wire.response("answer-2");
  wire.audio("answer-2");
  wire.frame({ event: "mark", mark: wire.phoneSent.at(-1).mark });
  wire.done("answer-2");
  wire.frame({ event: "stop" });
  const framesOnHangup = wire.phoneSent.length;
  t.mock.timers.tick(40_000);
  assert.equal(wire.phoneSent.length, framesOnHangup);
  assert.deepEqual(questions, ["First private question", "Second private question"]);
  assert.equal(logs.find(({ event }) => event === "request-accepted").durationMs, 2_000);
  assert.equal(logs.find(({ event }) => event === "request-answered").durationMs, 26_000);
  assert.ok(logs.some(({ event, reason }) => event === "close" && reason === "caller-hangup"));
  assert.ok(logs.some(({ event, type, code }) => event === "error" &&
    type === "invalid_request_error" && code === "invalid_value"));
  assert.doesNotMatch(JSON.stringify(logs), /private|fixture|wss:|server-event-id/);
});

test("caller speech and provider errors immediately clear an in-flight cue", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const logs = [];
  const wire = fixture(t, { ask: (_text, { onAccepted }) => {
    onAccepted();
    return new Promise(() => {});
  }, log: (event, fields) => logs.push({ event, ...fields }) });
  await wire.ready();
  wire.finishSpeech();
  wire.utterance("first", "Slow request");
  t.mock.timers.tick(3_000);
  wire.finishSpeech("progress");
  t.mock.timers.tick(5_000);
  assert.equal(wire.phoneSent.at(-1).event, "mark");
  wire.emit({ type: "input_audio_buffer.speech_started", item_id: "second" });
  assert.equal(wire.phoneSent.at(-1).event, "clear");
  const count = wire.phoneSent.length;
  t.mock.timers.tick(16_000);
  assert.equal(wire.phoneSent.length, count, "no working cue while caller is speaking");
  wire.utterance("second", "Another request");
  t.mock.timers.tick(350);
  assert.equal(wire.phoneSent.at(-1).event, "mark");
  wire.emit({ type: "error", error: { type: TOKEN, code: "https://fixture.invalid/secret" } });
  assert.equal(wire.phoneSent.at(-1).event, "clear");
  assert.deepEqual(wire.closures(), [0, 0]);
  assert.deepEqual(logs.at(-1), { event: "error", type: "unknown", code: "unknown" });
});
