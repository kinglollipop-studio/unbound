import { get } from "node:http";

export function nativeReader(value) {
  let url;
  try { url = new URL(value); } catch { return undefined; }
  // Do not forward the server's credential to a proxy, redirect or different host.
  if (url.protocol !== "http:" || url.hostname !== "127.0.0.1" || !url.port ||
      url.pathname !== "/" || url.search || url.hash || url.username || url.password) return undefined;

  async function read(path) {
    const password = process.env.OPENCODE_PASSWORD || process.env.OPENCODE_SERVER_PASSWORD;
    const headers = { "x-opencode-capabilities": "experimental-media-uri" };
    if (password) headers.authorization = `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}`;
    return new Promise((resolve, reject) => {
      get(new URL(path, url), { headers, signal: AbortSignal.timeout(4000) }, (response) => {
        response.on("error", reject);
        if (response.statusCode !== 200) {
          response.resume();
          reject(new Error("Native OpenCode read failed"));
          return;
        }
        const chunks = [];
        let size = 0;
        response.on("data", (chunk) => {
          size += chunk.length;
          if (size > 16 * 1024 * 1024) response.destroy(new Error("Native OpenCode page is too large"));
          else chunks.push(chunk);
        });
        response.on("end", () => {
          try { resolve(JSON.parse(Buffer.concat(chunks))); } catch (error) { reject(error); }
        });
      }).on("error", reject);
    });
  }

  const base = (id) => `/api/session/${encodeURIComponent(id)}`;
  const messages = (id, query) => read(`${base(id)}/message?${query}`);
  async function history(id, until) {
    const rows = [];
    let cursor;
    for (let i = 0; i < 500; i++) {
      const query = new URLSearchParams({ limit: "32", ...(cursor ? { cursor } : { order: "desc" }) });
      const { data, cursor: next } = await messages(id, query);
      rows.push(...data);
      const at = until ? data.findIndex((row) => row.id === until) : -1;
      if (at !== -1) return rows.slice(0, rows.length - data.length + at + 1).reverse();
      if (!data.length || !next?.next) return rows.reverse();
      if (cursor === next.next) break;
      cursor = next.next;
    }
    throw new Error("Native OpenCode history exceeded the read limit");
  }

  return {
    history,
    firstUser: async (id) => (await messages(id, "order=asc&limit=1&type=user")).data[0],
    available: async () => (await read("/api/info")).version === "2.6.7",
    async busy(id) {
      const [active, approvals, forms, inbox] = await Promise.all([
        read("/api/session/active"), read(`${base(id)}/permission`), read(`${base(id)}/form`), read(`${base(id)}/inbox`),
      ]);
      return !!active.data[id] || approvals.data.length > 0 || forms.data.length > 0 || inbox.data.length > 0;
    },
  };
}