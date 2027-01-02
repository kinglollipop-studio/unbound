import assert from "node:assert/strict";
import { lstat as fsLstat, mkdir, mkdtemp, readFile as fsReadFile, rm, stat, unlink as fsUnlink, writeFile as fsWriteFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import plugin, {
  CALLS_DIRECTORY,
  CANCEL_PATH,
  ID,
  REQUEST_PATH,
  STATUS_PATH,
  createServerUpdatePlugin,
  rpc,
} from "./update-plugin.mjs";

const PHASES = [
  "idle",
  "checking",
  "waiting",
  "staging",
  "restarting",
  "installed",
  "rolled_back",
  "failed",
];

const CANCELLABLE_PHASES = ["idle", "checking", "waiting", "staging"];
const UUID = "abcdef01-2345-6789-abcd-ef0123456789";
const REGULAR_FILE = { isFile: () => true };
const fsProblem = (code) => Object.assign(new Error(`private error detail for ${code}`), { code });

// The update marker is a regular file and no cancel marker exists.
function defaultLstat(path) {
  if (path === REQUEST_PATH) return Promise.resolve(REGULAR_FILE);
  return Promise.reject(fsProblem("ENOENT"));
}

function instance({ read, write, unlink, lstat } = {}) {
  const serverPlugin = createServerUpdatePlugin({
    readFile: read ?? (async () => JSON.stringify({ phase: "idle", canUpdate: true })),
    writeFile: write ?? (async () => {}),
    unlink: unlink ?? (async () => {}),
    lstat: lstat ?? defaultLstat,
  });
  let handlers;
  const ctx = {
    rpc: {
      register: async (_definition, registered) => {
        handlers = registered;
        return { events: {} };
      },
    },
  };
  serverPlugin.setup(ctx);
  return handlers;
}

function allowing(status = { phase: "waiting", canUpdate: true }) {
  const reads = [];
  const writes = [];
  const unlinks = [];
  const lstats = [];
  const result = instance({
    read: async (...args) => { reads.push(args); return JSON.stringify(status); },
    write: async (...args) => { writes.push(args); },
    unlink: async (...args) => { unlinks.push(args); },
    lstat: async (path) => {
      lstats.push(path);
      if (path === REQUEST_PATH) return REGULAR_FILE;
      throw fsProblem("ENOENT");
    },
  });
  return { ...result, reads, writes, unlinks, lstats };
}

test("default export registers only the server-update RPC and no model tools", async () => {
  assert.equal(plugin.id, ID);
  assert.equal(plugin.id, "unbound.server-update");
  assert.equal(typeof plugin.setup, "function");

  const calls = [];
  let toolsTouched = false;
  const ctx = {
    rpc: {
      register: async (definition, handlers) => {
        calls.push([definition, handlers]);
        return { events: {} };
      },
    },
    tool: {
      transform: async () => { toolsTouched = true; },
    },
  };

  await plugin.setup(ctx);

  assert.equal(toolsTouched, false);
  assert.equal(calls.length, 1);
  const [definition, handlers] = calls[0];
  assert.equal(definition, rpc);
  assert.equal(definition.id, "unbound.server-update");
  assert.deepEqual(Object.keys(definition.methods).sort(), ["cancelUpdate", "getStatus", "holdCall", "requestUpdate"]);
  assert.deepEqual(Object.keys(handlers).sort(), ["cancelUpdate", "getStatus", "holdCall", "requestUpdate"]);
  assert.deepEqual(definition.events, {});

  for (const method of ["getStatus", "requestUpdate", "cancelUpdate"]) {
    assert.deepEqual(definition.methods[method].input, {
      type: "object",
      properties: {},
      required: [],
      additionalProperties: false,
    });
  }
  for (const method of ["requestUpdate", "holdCall", "cancelUpdate"]) {
    assert.deepEqual(definition.methods[method].output.properties, { requested: { type: "boolean" } });
    assert.equal(definition.methods[method].output.additionalProperties, false);
  }
  assert.equal(definition.methods.getStatus.output.properties.requested, undefined);
  assert.equal(definition.methods.getStatus.output.properties.managed.type, "boolean");
  assert.equal(definition.methods.getStatus.output.properties.canUpdate.type, "boolean");
  assert.equal(definition.methods.getStatus.output.properties.keyGeneration.type, "integer");
  assert.deepEqual(definition.methods.getStatus.output.properties.phase.enum, PHASES);
  assert.equal(definition.methods.getStatus.output.additionalProperties, false);

  const holdInput = definition.methods.holdCall.input;
  assert.equal(holdInput.type, "object");
  assert.deepEqual(holdInput.required, ["id", "active"]);
  assert.equal(holdInput.additionalProperties, false);
  assert.equal(holdInput.properties.id.type, "string");
  assert.equal(holdInput.properties.id.minLength, 36);
  assert.equal(holdInput.properties.id.maxLength, 36);
  assert.match(holdInput.properties.id.pattern, /\[0-9a-fA-F\]\{8\}/);
  assert.equal(holdInput.properties.active.type, "boolean");
});

test("getStatus returns a clean managed status including update fields from the fixed path", async () => {
  const reads = [];
  const status = {
    phase: "waiting",
    canUpdate: true,
    keyGeneration: 4,
    opencode: "2.7.0",
    addons: { "unbound.coordinator": "0.1.3", "unbound.help": "0.1.16" },
    sequence: 7,
    message: "Waiting for the active turn to finish.",
    interrupted: ["ses_fixture_one", "ses_fixture_two"],
    active: { sessions: 2, turns: 1 },
    extra: "ignored by the contract",
  };
  const { getStatus } = instance({
    read: async (path, encoding) => {
      reads.push([path, encoding]);
      return JSON.stringify(status);
    },
  });

  assert.deepEqual(await getStatus({}), {
    managed: true,
    phase: "waiting",
    canUpdate: true,
    keyGeneration: 4,
    opencode: "2.7.0",
    addons: { "unbound.coordinator": "0.1.3", "unbound.help": "0.1.16" },
    sequence: 7,
    message: "Waiting for the active turn to finish.",
    interrupted: ["ses_fixture_one", "ses_fixture_two"],
    active: { sessions: 2, turns: 1 },
  });
  assert.deepEqual(reads, [[STATUS_PATH, "utf8"]]);
});

test("getStatus retains canUpdate false and zero keyGeneration", async () => {
  const { getStatus } = instance({
    read: async () => JSON.stringify({ phase: "idle", canUpdate: false, keyGeneration: 0 }),
  });
  assert.deepEqual(await getStatus({}), {
    managed: true,
    phase: "idle",
    canUpdate: false,
    keyGeneration: 0,
  });
});

test("getStatus accepts a minimal status and every contract phase", async () => {
  const { getStatus: minimal } = instance({ read: async () => JSON.stringify({ phase: "idle" }) });
  assert.deepEqual(await minimal({}), { managed: true, phase: "idle" });

  for (const phase of PHASES) {
    const { getStatus } = instance({
      read: async () => JSON.stringify({
        phase,
        canUpdate: true,
        keyGeneration: 2,
        addons: {},
        interrupted: [],
        active: {},
      }),
    });
    assert.deepEqual(await getStatus({}), {
      managed: true,
      phase,
      canUpdate: true,
      keyGeneration: 2,
      addons: {},
      interrupted: [],
      active: {},
    });
  }
});

test("getStatus reports absent, unreadable and malformed status as unmanaged without leaking errors", async () => {
  const cases = [
    ["absent file", async () => { throw fsProblem("ENOENT"); }],
    ["unreadable file", async () => { throw fsProblem("EACCES"); }],
    ["malformed JSON", async () => "{"],
    ["JSON array", async () => "[]"],
    ["JSON null", async () => "null"],
    ["JSON scalar", async () => '"idle"'],
    ["missing phase", async () => JSON.stringify({ opencode: "2.7.0" })],
    ["unknown phase", async () => JSON.stringify({ phase: "paused" })],
    ["non-boolean canUpdate", async () => JSON.stringify({ phase: "idle", canUpdate: "true" })],
    ["numeric canUpdate", async () => JSON.stringify({ phase: "idle", canUpdate: 1 })],
    ["non-integer keyGeneration", async () => JSON.stringify({ phase: "idle", keyGeneration: 1.5 })],
    ["string keyGeneration", async () => JSON.stringify({ phase: "idle", keyGeneration: "1" })],
    ["non-string opencode", async () => JSON.stringify({ phase: "idle", opencode: 2.7 })],
    ["addons array", async () => JSON.stringify({ phase: "idle", addons: [] })],
    ["addons null", async () => JSON.stringify({ phase: "idle", addons: null })],
    ["addons non-string version", async () => JSON.stringify({ phase: "idle", addons: { "unbound.help": 1 } })],
    ["sequence float", async () => JSON.stringify({ phase: "idle", sequence: 1.5 })],
    ["sequence string", async () => JSON.stringify({ phase: "idle", sequence: "1" })],
    ["message non-string", async () => JSON.stringify({ phase: "idle", message: { text: "hi" } })],
    ["interrupted non-array", async () => JSON.stringify({ phase: "idle", interrupted: "ses_one" })],
    ["interrupted non-string ID", async () => JSON.stringify({ phase: "idle", interrupted: [1] })],
    ["active array", async () => JSON.stringify({ phase: "idle", active: [] })],
    ["active null", async () => JSON.stringify({ phase: "idle", active: null })],
    ["active negative count", async () => JSON.stringify({ phase: "idle", active: { sessions: -1 } })],
    ["active fractional count", async () => JSON.stringify({ phase: "idle", active: { sessions: 0.5 } })],
  ];

  for (const [label, read] of cases) {
    const { getStatus } = instance({ read });
    const result = await getStatus({});
    assert.deepEqual(result, { managed: false }, label);
    assert.deepEqual(Object.keys(result), ["managed"], label);
    assert.doesNotMatch(JSON.stringify(result), /private error detail|ENOENT|EACCES/, label);
  }
});

test("empty-object RPC methods accept only an exact empty object and touch no files otherwise", async () => {
  const badInputs = [undefined, null, [], "x", { force: true }, { extra: undefined }];
  for (const handlerName of ["getStatus", "requestUpdate", "cancelUpdate"]) {
    const host = allowing();
    const handler = host[handlerName];
    for (const input of badInputs) {
      await assert.rejects(handler(input), /Expected \{\} input/, `${handlerName}: ${JSON.stringify(input)}`);
    }
    assert.equal(host.reads.length, 0, handlerName);
    assert.equal(host.writes.length, 0, handlerName);
    assert.equal(host.unlinks.length, 0, handlerName);
    assert.equal(host.lstats.length, 0, handlerName);
  }

  const host = allowing();
  assert.deepEqual(await host.getStatus({}), { managed: true, phase: "waiting", canUpdate: true });
  assert.deepEqual(await host.requestUpdate({}), { requested: true });
  assert.deepEqual(await host.cancelUpdate({}), { requested: true });
});

test("requestUpdate writes only the exact request marker after gates and a missing cancel marker", async () => {
  const host = allowing();
  assert.deepEqual(await host.requestUpdate({}), { requested: true });
  assert.deepEqual(host.reads, [[STATUS_PATH, "utf8"]]);
  assert.deepEqual(host.lstats, [CANCEL_PATH]);
  assert.deepEqual(host.writes, [[REQUEST_PATH, "", { flag: "wx", mode: 0o600 }]]);
  assert.deepEqual(host.unlinks, []);
});

test("requestUpdate is gated on managed status, canUpdate true and no pending cancel", async () => {
  const statusCases = [
    ["canUpdate false", async () => JSON.stringify({ phase: "waiting", canUpdate: false })],
    ["canUpdate missing", async () => JSON.stringify({ phase: "waiting" })],
    ["status absent", async () => { throw fsProblem("ENOENT"); }],
    ["status malformed", async () => "not json"],
  ];
  for (const [label, read] of statusCases) {
    let writes = 0;
    let lstats = 0;
    const { requestUpdate } = instance({
      read,
      write: async () => { writes += 1; },
      lstat: async () => { lstats += 1; return REGULAR_FILE; },
    });
    const result = await requestUpdate({});
    assert.deepEqual(result, { requested: false }, label);
    assert.equal(writes, 0, label);
    assert.equal(lstats, 0, label);
    assert.doesNotMatch(JSON.stringify(result), /private error detail|E[A-Z]+/, label);
  }

  for (const [label, lstat] of [
    ["cancel marker present", async (path) => { assert.equal(path, CANCEL_PATH); return REGULAR_FILE; }],
    ["cancel marker uncertain", async (path) => { assert.equal(path, CANCEL_PATH); throw fsProblem("EACCES"); }],
  ]) {
    let writes = 0;
    const { requestUpdate } = instance({
      read: async () => JSON.stringify({ phase: "waiting", canUpdate: true }),
      write: async () => { writes += 1; },
      lstat,
    });
    const result = await requestUpdate({});
    assert.deepEqual(result, { requested: false }, label);
    assert.equal(writes, 0, label);
  }
});

test("requestUpdate coalesces an existing marker and returns requested", async () => {
  const writes = [];
  const { requestUpdate } = instance({
    read: async () => JSON.stringify({ phase: "waiting", canUpdate: true }),
    write: async (...args) => {
      writes.push(args);
      throw fsProblem("EEXIST");
    },
  });

  assert.deepEqual(await requestUpdate({}), { requested: true });
  assert.deepEqual(writes, [[REQUEST_PATH, "", { flag: "wx", mode: 0o600 }]]);
});

test("requestUpdate reports other filesystem failures without leaking raw errors", async () => {
  for (const code of ["EACCES", "EROFS", "ENOSPC", "ENOENT", "EIO", undefined]) {
    const { requestUpdate } = instance({
      read: async () => JSON.stringify({ phase: "idle", canUpdate: true }),
      write: async () => {
        if (code === undefined) throw new Error("private error detail");
        throw fsProblem(code);
      },
    });
    const result = await requestUpdate({});
    assert.deepEqual(result, { requested: false }, String(code));
    assert.doesNotMatch(JSON.stringify(result), /private error detail|E[A-Z]+/, String(code));
  }
});

test("holdCall creates and refreshes a lowercase zero-length call lease", async () => {
  const host = allowing();
  const upper = UUID.toUpperCase();
  const expected = `${CALLS_DIRECTORY}/${UUID}`;

  assert.deepEqual(await host.holdCall({ id: upper, active: true }), { requested: true });
  assert.deepEqual(await host.holdCall({ id: UUID, active: true }), { requested: true });
  assert.deepEqual(host.reads, [[STATUS_PATH, "utf8"], [STATUS_PATH, "utf8"]]);
  assert.deepEqual(host.writes, [[expected, ""], [expected, ""]]);
  assert.deepEqual(host.unlinks, []);
  assert.deepEqual(host.lstats, []);
});

test("holdCall inactive removes the lease, treats ENOENT as success and hides failures", async () => {
  const host = allowing();
  const expected = `${CALLS_DIRECTORY}/${UUID}`;
  assert.deepEqual(await host.holdCall({ id: UUID.toUpperCase(), active: false }), { requested: true });
  assert.deepEqual(host.unlinks, [[expected]]);
  assert.deepEqual(host.writes, []);

  const { holdCall } = instance({
    unlink: async () => { throw fsProblem("ENOENT"); },
  });
  assert.deepEqual(await holdCall({ id: UUID, active: false }), { requested: true });

  const failing = instance({
    write: async () => { throw fsProblem("ENOSPC"); },
    unlink: async () => { throw fsProblem("EACCES"); },
  });
  assert.deepEqual(await failing.holdCall({ id: UUID, active: true }), { requested: false });
  assert.deepEqual(await failing.holdCall({ id: UUID, active: false }), { requested: false });
});

test("holdCall is gated on managed status and canUpdate true", async () => {
  const cases = [
    ["canUpdate false", async () => JSON.stringify({ phase: "waiting", canUpdate: false })],
    ["canUpdate missing", async () => JSON.stringify({ phase: "waiting" })],
    ["status absent", async () => { throw fsProblem("ENOENT"); }],
    ["status malformed", async () => "not json"],
  ];
  for (const [label, read] of cases) {
    let writes = 0;
    let unlinks = 0;
    const { holdCall } = instance({
      read,
      write: async () => { writes += 1; },
      unlink: async () => { unlinks += 1; },
    });
    assert.deepEqual(await holdCall({ id: UUID, active: true }), { requested: false }, label);
    assert.deepEqual(await holdCall({ id: UUID, active: false }), { requested: false }, label);
    assert.equal(writes, 0, label);
    assert.equal(unlinks, 0, label);
  }
});

test("holdCall accepts only {id, active} with a canonical UUID and boolean active", async () => {
  const host = allowing();
  const badInputs = [
    undefined,
    null,
    [],
    "x",
    {},
    { id: UUID },
    { active: true },
    { id: UUID, active: "true" },
    { id: UUID, active: true, extra: true },
    { id: 42, active: true },
    { id: "", active: true },
    { id: `{${UUID}}`, active: true },
    { id: `urn:uuid:${UUID}`, active: true },
    { id: UUID.replaceAll("-", ""), active: true },
    { id: UUID.replace("a", "g"), active: true },
    { id: `${UUID}\n`, active: true },
    { id: UUID.slice(0, 35), active: true },
  ];
  for (const input of badInputs) {
    await assert.rejects(host.holdCall(input), TypeError, JSON.stringify(input));
  }
  assert.equal(host.reads.length, 0);
  assert.equal(host.writes.length, 0);
  assert.equal(host.unlinks.length, 0);
  assert.equal(host.lstats.length, 0);
});

test("cancelUpdate writes the fixed cancel marker without unlinking the request marker", async () => {
  for (const phase of CANCELLABLE_PHASES) {
    const host = allowing({ phase, canUpdate: true });
    assert.deepEqual(await host.cancelUpdate({}), { requested: true }, phase);
    assert.deepEqual(host.reads, [[STATUS_PATH, "utf8"]], phase);
    assert.deepEqual(host.lstats, [REQUEST_PATH], phase);
    assert.deepEqual(host.writes, [[CANCEL_PATH, "", { flag: "wx", mode: 0o600 }]], phase);
    assert.deepEqual(host.unlinks, [], phase);
  }

  for (const phase of ["restarting", "installed", "rolled_back", "failed"]) {
    const host = allowing({ phase, canUpdate: true });
    assert.deepEqual(await host.cancelUpdate({}), { requested: false }, phase);
    assert.deepEqual(host.lstats, [], phase);
    assert.deepEqual(host.writes, [], phase);
    assert.deepEqual(host.unlinks, [], phase);
  }
});

test("cancelUpdate requires the update marker to be a regular file", async () => {
  const cases = [
    ["absent update marker", async () => { throw fsProblem("ENOENT"); }],
    ["non-regular update marker", async () => ({ isFile: () => false })],
    ["unreadable update marker", async () => { throw fsProblem("EACCES"); }],
  ];
  for (const [label, lstat] of cases) {
    let writes = 0;
    const { cancelUpdate } = instance({
      read: async () => JSON.stringify({ phase: "waiting", canUpdate: true }),
      write: async () => { writes += 1; },
      lstat: async (path) => { assert.equal(path, REQUEST_PATH); return lstat(); },
    });
    assert.deepEqual(await cancelUpdate({}), { requested: false }, label);
    assert.equal(writes, 0, label);
  }
});

test("cancelUpdate is gated on managed status and canUpdate true", async () => {
  const cases = [
    ["canUpdate false", async () => JSON.stringify({ phase: "waiting", canUpdate: false })],
    ["canUpdate missing", async () => JSON.stringify({ phase: "waiting" })],
    ["status absent", async () => { throw fsProblem("ENOENT"); }],
    ["status malformed", async () => "not json"],
  ];
  for (const [label, read] of cases) {
    let lstats = 0;
    let writes = 0;
    const { cancelUpdate } = instance({
      read,
      write: async () => { writes += 1; },
      lstat: async () => { lstats += 1; return REGULAR_FILE; },
    });
    assert.deepEqual(await cancelUpdate({}), { requested: false }, label);
    assert.equal(lstats, 0, label);
    assert.equal(writes, 0, label);
  }
});

test("cancelUpdate coalesces an existing cancel marker and hides other write failures", async () => {
  const { cancelUpdate } = instance({
    read: async () => JSON.stringify({ phase: "waiting", canUpdate: true }),
    write: async () => { throw fsProblem("EEXIST"); },
  });
  assert.deepEqual(await cancelUpdate({}), { requested: true });

  for (const code of ["EACCES", "EROFS", "ENOSPC", "ENOENT", "EIO", undefined]) {
    const { cancelUpdate: failing } = instance({
      read: async () => JSON.stringify({ phase: "waiting", canUpdate: true }),
      write: async () => {
        if (code === undefined) throw new Error("private error detail");
        throw fsProblem(code);
      },
    });
    const result = await failing({});
    assert.deepEqual(result, { requested: false }, String(code));
    assert.doesNotMatch(JSON.stringify(result), /private error detail|E[A-Z]+/, String(code));
  }
});

test("real filesystem markers use exact paths, exclusive creates and separate cancel semantics", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "unbound-update-plugin-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const statusFile = join(directory, "status.json");
  const requestFile = join(directory, "request");
  const cancelFile = join(directory, "cancel");
  const callDirectory = join(directory, "calls");
  await mkdir(callDirectory);
  await fsWriteFile(statusFile, JSON.stringify({ phase: "waiting", canUpdate: true }), { mode: 0o600 });

  const previousUmask = process.umask(0o077);
  t.after(() => process.umask(previousUmask));

  const map = (path) => {
    if (path === STATUS_PATH) return statusFile;
    if (path === REQUEST_PATH) return requestFile;
    if (path === CANCEL_PATH) return cancelFile;
    if (path.startsWith(`${CALLS_DIRECTORY}/`)) return join(callDirectory, path.slice(CALLS_DIRECTORY.length + 1));
    return path;
  };
  const { requestUpdate, holdCall, cancelUpdate } = instance({
    read: (path, encoding) => fsReadFile(map(path), encoding),
    write: (path, data, options) => fsWriteFile(map(path), data, options),
    unlink: (path) => fsUnlink(map(path)),
    lstat: (path) => fsLstat(map(path)),
  });

  assert.deepEqual(await requestUpdate({}), { requested: true });
  assert.equal(await fsReadFile(requestFile, "utf8"), "");
  assert.equal((await stat(requestFile)).mode & 0o777, 0o600);
  assert.deepEqual(await requestUpdate({}), { requested: true });
  assert.equal(await fsReadFile(requestFile, "utf8"), "");

  assert.deepEqual(await cancelUpdate({}), { requested: true });
  assert.equal(await fsReadFile(cancelFile, "utf8"), "");
  assert.equal((await stat(cancelFile)).mode & 0o777, 0o600);
  assert.equal((await stat(requestFile)).isFile(), true);
  assert.deepEqual(await cancelUpdate({}), { requested: true });
  assert.deepEqual(await requestUpdate({}), { requested: false });
  assert.equal((await stat(requestFile)).isFile(), true);

  // Root clears both markers before reporting the terminal result; the next request then proceeds.
  await fsUnlink(requestFile);
  await fsUnlink(cancelFile);
  assert.deepEqual(await requestUpdate({}), { requested: true });
  assert.equal((await stat(requestFile)).isFile(), true);
  assert.deepEqual(await cancelUpdate({}), { requested: true });
  await fsUnlink(requestFile);
  await fsUnlink(cancelFile);

  const callFile = join(callDirectory, UUID);
  assert.deepEqual(await holdCall({ id: UUID.toUpperCase(), active: true }), { requested: true });
  assert.equal(await fsReadFile(callFile, "utf8"), "");
  assert.deepEqual(await holdCall({ id: UUID, active: true }), { requested: true });
  assert.equal(await fsReadFile(callFile, "utf8"), "");
  assert.deepEqual(await holdCall({ id: UUID, active: false }), { requested: true });
  await assert.rejects(stat(callFile), { code: "ENOENT" });
  assert.deepEqual(await holdCall({ id: UUID, active: false }), { requested: true });
});
