// Unprivileged OpenCode plugin for Unbound's managed first-server updates.
// It reads the root-owned status file and manages only local request, cancel and call-lease markers.
// It never registers model tools.

import { lstat as fsLstat, readFile as fsReadFile, unlink as fsUnlink, writeFile as fsWriteFile } from "node:fs/promises";

export const ID = "unbound.server-update";
export const STATUS_PATH = "/var/lib/unbound-server-update/status.json";
export const REQUEST_PATH = "/run/unbound-server-update-request/update";
export const CANCEL_PATH = "/run/unbound-server-update-request/cancel";
export const CALLS_DIRECTORY = "/run/unbound-server-update-calls";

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

const emptyInput = () => ({
  type: "object",
  properties: {},
  required: [],
  additionalProperties: false,
});

const statusOutput = () => ({
  type: "object",
  required: ["managed"],
  additionalProperties: false,
  properties: {
    managed: { type: "boolean" },
    phase: { type: "string", enum: PHASES },
    canUpdate: { type: "boolean" },
    keyGeneration: { type: "integer" },
    opencode: { type: "string" },
    addons: { type: "object", additionalProperties: { type: "string" } },
    sequence: { type: "integer" },
    message: { type: "string" },
    interrupted: { type: "array", items: { type: "string" } },
    active: { type: "object", additionalProperties: { type: "integer", minimum: 0 } },
  },
});

const requestOutput = () => ({
  type: "object",
  required: ["requested"],
  additionalProperties: false,
  properties: { requested: { type: "boolean" } },
});

const UUID = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const CANCELLABLE_PHASES = ["idle", "checking", "waiting", "staging"];

const holdCallInput = () => ({
  type: "object",
  required: ["id", "active"],
  additionalProperties: false,
  properties: {
    id: {
      type: "string",
      minLength: 36,
      maxLength: 36,
      pattern: "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
    },
    active: { type: "boolean" },
  },
});

export const rpc = {
  id: ID,
  methods: {
    getStatus: { input: emptyInput(), output: statusOutput() },
    requestUpdate: { input: emptyInput(), output: requestOutput() },
    holdCall: { input: holdCallInput(), output: requestOutput() },
    cancelUpdate: { input: emptyInput(), output: requestOutput() },
  },
  events: {},
};

const isObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);

const isCounts = (value) =>
  isObject(value) &&
  Object.values(value).every((count) => Number.isInteger(count) && count >= 0);

// Returns a clean contract-only status object, or null when the file is malformed.
function parseStatus(raw) {
  const parsed = JSON.parse(typeof raw === "string" ? raw : String(raw));
  if (!isObject(parsed)) return null;

  const { phase, canUpdate, keyGeneration, opencode, addons, sequence, message, interrupted, active } = parsed;
  if (typeof phase !== "string" || !PHASES.includes(phase)) return null;

  const status = { phase };

  if (canUpdate !== undefined) {
    if (typeof canUpdate !== "boolean") return null;
    status.canUpdate = canUpdate;
  }
  if (keyGeneration !== undefined) {
    if (!Number.isInteger(keyGeneration)) return null;
    status.keyGeneration = keyGeneration;
  }
  if (opencode !== undefined) {
    if (typeof opencode !== "string") return null;
    status.opencode = opencode;
  }
  if (addons !== undefined) {
    if (!isObject(addons) || !Object.values(addons).every((version) => typeof version === "string")) return null;
    status.addons = { ...addons };
  }
  if (sequence !== undefined) {
    if (!Number.isInteger(sequence)) return null;
    status.sequence = sequence;
  }
  if (message !== undefined) {
    if (typeof message !== "string") return null;
    status.message = message;
  }
  if (interrupted !== undefined) {
    if (!Array.isArray(interrupted) || !interrupted.every((sessionID) => typeof sessionID === "string")) return null;
    status.interrupted = [...interrupted];
  }
  if (active !== undefined) {
    if (!isCounts(active)) return null;
    status.active = { ...active };
  }

  return status;
}

function expectEmptyInput(input) {
  if (!isObject(input) || Object.keys(input).length !== 0) {
    throw new TypeError("Expected {} input");
  }
}

function parseHoldInput(input) {
  if (!isObject(input)) throw new TypeError("Expected {id, active} input");
  const keys = Object.keys(input);
  if (keys.length !== 2 || !keys.includes("id") || !keys.includes("active")) {
    throw new TypeError("Expected {id, active} input");
  }
  const { id, active } = input;
  if (typeof id !== "string" || !UUID.test(id) || typeof active !== "boolean") {
    throw new TypeError("Expected a canonical UUID id and boolean active");
  }
  return { id: id.toLowerCase(), active };
}

export function createServerUpdatePlugin({
  readFile = fsReadFile,
  writeFile = fsWriteFile,
  unlink = fsUnlink,
  lstat = fsLstat,
} = {}) {
  async function getStatus(input) {
    expectEmptyInput(input);
    try {
      const raw = await readFile(STATUS_PATH, "utf8");
      const status = parseStatus(raw);
      return status ? { managed: true, ...status } : { managed: false };
    } catch {
      return { managed: false };
    }
  }

  async function updateMarkerIsFile() {
    try {
      return (await lstat(REQUEST_PATH)).isFile();
    } catch {
      return false;
    }
  }

  async function cancelPending() {
    try {
      await lstat(CANCEL_PATH);
      return true;
    } catch (error) {
      // Missing is the only clear state. Any uncertainty refuses a new request.
      return error?.code !== "ENOENT";
    }
  }

  async function requestUpdate(input) {
    expectEmptyInput(input);
    const status = await getStatus({});
    if (!status.managed || status.canUpdate !== true) return { requested: false };
    if (await cancelPending()) return { requested: false };

    try {
      await writeFile(REQUEST_PATH, "", { flag: "wx", mode: 0o600 });
      return { requested: true };
    } catch (error) {
      // A pending request marker coalesces repeated requests. Other failures stay silent.
      return { requested: error?.code === "EEXIST" };
    }
  }

  async function holdCall(input) {
    const { id, active } = parseHoldInput(input);
    const status = await getStatus({});
    if (!status.managed || status.canUpdate !== true) return { requested: false };

    const marker = `${CALLS_DIRECTORY}/${id}`;
    try {
      if (active) {
        await writeFile(marker, "");
        return { requested: true };
      }
      try {
        await unlink(marker);
        return { requested: true };
      } catch (error) {
        return { requested: error?.code === "ENOENT" };
      }
    } catch {
      return { requested: false };
    }
  }

  async function cancelUpdate(input) {
    expectEmptyInput(input);
    const status = await getStatus({});
    if (!status.managed || status.canUpdate !== true || !CANCELLABLE_PHASES.includes(status.phase)) {
      return { requested: false };
    }
    if (!(await updateMarkerIsFile())) return { requested: false };

    try {
      // Root alone clears both markers; this separate marker cannot race with a new request.
      await writeFile(CANCEL_PATH, "", { flag: "wx", mode: 0o600 });
      return { requested: true };
    } catch (error) {
      return { requested: error?.code === "EEXIST" };
    }
  }

  return {
    id: ID,
    async setup(ctx) {
      await ctx.rpc.register(rpc, { getStatus, requestUpdate, holdCall, cancelUpdate });
    },
  };
}

export default createServerUpdatePlugin();
