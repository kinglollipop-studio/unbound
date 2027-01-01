export const id = "unbound.message-delete";
const sid = { type: "string", maxLength: 2048 };
const mid = { type: "string", maxLength: 2048 };
const array = (items) => ({ type: "array", items });
const object = (properties, required = Object.keys(properties)) => ({ type: "object", properties, required, additionalProperties: false });
const status = { type: "string", enum: ["ok", "unchanged", "busy", "not_found", "unavailable", "conflict", "unsupported"] };
const listInput = object({ sessionID: sid });
const available = { type: "boolean" };
const snapshot = { available, revision: { type: "integer", minimum: 0 }, removedIDs: array(mid), rootIDs: array(mid) };
const change = object({ ...snapshot, status });
const rpc = {
  id,
  methods: {
    list: { input: listInput, output: object(snapshot) },
    delete: { input: object({ sessionID: sid, messageID: mid, revision: snapshot.revision }), output: change },
    restore: { input: object({ sessionID: sid, messageID: mid, revision: snapshot.revision }), output: change },
  },
  events: { changed: { schema: listInput } },
};

export default rpc;
