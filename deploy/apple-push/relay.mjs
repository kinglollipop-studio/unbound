import {
  createCipheriv,
  createDecipheriv,
  createPrivateKey,
  randomBytes,
  sign,
  timingSafeEqual,
} from "node:crypto";
import { lstatSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { connect, constants, sensitiveHeaders } from "node:http2";
import { isIPv4 } from "node:net";
import { dirname, isAbsolute, join, normalize } from "node:path";
import { pathToFileURL } from "node:url";

export const DEFAULT_HOST = "127.0.0.1";
export const DEFAULT_PORT = "17428";
export const DEFAULT_BASE_PATH = "/apple-delivery";
export const DEFAULT_ENVIRONMENT = "production";
export const DEFAULT_PROXY_HEADER = "Tailscale-User-Login";
export const DEFAULT_LOG = "stderr";

const appleOrigins = {
  production: "https://api.push.apple.com",
  sandbox: "https://api.sandbox.push.apple.com",
};
const routeContext = Buffer.from("Unbound Apple delivery route v1");
const routeLifetime = 60 * 24 * 60 * 60 * 1000;
const refreshAfter = 50 * 60;
const payloadLimit = 4096;
const requestLimit = 8192;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const invalidTokenCharacter = /[^0-9a-f]/;
const notifyPath = /^\/v2\/notify\/([A-Za-z0-9_-]{38,2048})$/;
const appleIdentifier = /^[A-Z0-9]{10}$/;
const headerName = /^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/;
const printableASCII = /^[\x20-\x7e]+$/;

function mintRoute(routeKey, route) {
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", routeKey, nonce);
  cipher.setAAD(routeContext);
  return Buffer.concat([
    nonce,
    cipher.update(JSON.stringify(route), "utf8"),
    cipher.final(),
    cipher.getAuthTag(),
  ]).toString("base64url");
}

function openRoute(routeKey, handle) {
  const bytes = Buffer.from(handle, "base64url");
  if (bytes.toString("base64url") !== handle) return;
  try {
    const decipher = createDecipheriv("aes-256-gcm", routeKey, bytes.subarray(0, 12));
    decipher.setAAD(routeContext);
    decipher.setAuthTag(bytes.subarray(-16));
    const plaintext = Buffer.concat([decipher.update(bytes.subarray(12, -16)), decipher.final()]);
    return JSON.parse(plaintext.toString("utf8"));
  } catch {
    return;
  }
}

class RequestError extends Error {
  constructor(status) {
    super();
    this.status = status;
  }
}

async function readJSON(request) {
  const mediaType = request.headers["content-type"]?.split(";")[0].trim().toLowerCase();
  if (mediaType !== "application/json") throw new RequestError(415);
  if (Number(request.headers["content-length"]) > requestLimit) throw new RequestError(413);
  const chunks = [];
  let bytes = 0;
  for await (const chunk of request.iterator({ destroyOnReturn: false })) {
    bytes += chunk.length;
    if (bytes > requestLimit) throw new RequestError(413);
    chunks.push(chunk);
  }
  try {
    const body = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
    if (body && typeof body === "object" && !Array.isArray(body)) return body;
  } catch {
    // Treat invalid UTF-8 and invalid JSON as malformed requests.
  }
  throw new RequestError(400);
}

function validBox(box) {
  if (typeof box !== "string" || box.length > payloadLimit) return false;
  const bytes = Buffer.from(box, "base64");
  // Stock boxes contain a 12-byte nonce, ciphertext and a 16-byte tag.
  return bytes.length > 28 && bytes.toString("base64") === box;
}

function respond(response, status, body) {
  const headers = { "cache-control": "no-store" };
  if (status >= 400) headers.connection = "close";
  if (body) headers["content-type"] = "application/json";
  response.writeHead(status, headers);
  response.end(body && JSON.stringify(body));
}

export function parseTopic(value) {
  if (typeof value !== "string" || value.length > 255
    || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(value)) {
    throw new Error("Invalid Apple push topic (APPLE_PUSH_TOPIC): use the app bundle ID.");
  }
  return value;
}

export function parseEnvironment(value = DEFAULT_ENVIRONMENT) {
  if (typeof value !== "string" || !Object.hasOwn(appleOrigins, value)) {
    throw new Error("Invalid Apple push environment (APPLE_PUSH_ENVIRONMENT): use production or sandbox.");
  }
  return value;
}

export function parseBasePath(value = DEFAULT_BASE_PATH) {
  if (typeof value !== "string" || value.length > 255 || !value.startsWith("/") || value.endsWith("/")
    || value.includes("//") || value.includes("?") || value.includes("#") || /[\x00-\x20\x7f]/.test(value)
    || value.split("/").some((part) => part === "." || part === "..")) {
    throw new Error("Invalid Apple delivery base path (APPLE_DELIVERY_BASE_PATH): use a path such as /apple-delivery.");
  }
  return value;
}

export function parseProxyHeader(value = DEFAULT_PROXY_HEADER) {
  if (typeof value !== "string" || !headerName.test(value)) {
    throw new Error("Invalid proxy identity header (APPLE_PROXY_IDENTITY_HEADER).");
  }
  return value.toLowerCase();
}

export function parseProxyIdentity(value) {
  if (typeof value !== "string" || value.length === 0 || value.length > 512
    || value !== value.trim() || !printableASCII.test(value)) {
    throw new Error("Missing or invalid APPLE_PROXY_IDENTITY: set the exact header value your proxy adds.");
  }
  return value;
}

export function parseAPNsID(value, name) {
  if (typeof value !== "string" || !appleIdentifier.test(value)) {
    throw new Error(`Invalid ${name}: provide the 10-character uppercase Apple identifier.`);
  }
  return value;
}

export function parseListenHost(value = DEFAULT_HOST) {
  if (value !== "::1" && !(typeof value === "string" && value.startsWith("127.") && isIPv4(value))) {
    throw new Error("Apple delivery TCP requires a loopback IP address (APPLE_DELIVERY_HOST).");
  }
  return value;
}

export function parseLogTarget(value = DEFAULT_LOG) {
  if (!["stdout", "stderr", "off"].includes(value)) {
    throw new Error("Invalid Apple delivery log target (APPLE_DELIVERY_LOG): use stdout, stderr or off.");
  }
  return value;
}

export function parseRouteKey(value) {
  if (!Buffer.isBuffer(value) || value.length !== 32) {
    throw new Error("Invalid route key: provide a 32-byte binary route key file.");
  }
  return value;
}

export function apnsOrigin(environment = DEFAULT_ENVIRONMENT) {
  return appleOrigins[parseEnvironment(environment)];
}

function identityMatches(values, expected) {
  if (!Array.isArray(values) || values.length !== 1 || typeof values[0] !== "string") return false;
  const received = Buffer.from(values[0], "utf8");
  const wanted = Buffer.from(expected, "utf8");
  return received.length === wanted.length && timingSafeEqual(received, wanted);
}

export function createRelay({
  topic,
  environment = DEFAULT_ENVIRONMENT,
  basePath = DEFAULT_BASE_PATH,
  proxyHeader = DEFAULT_PROXY_HEADER,
  proxyIdentity,
  routeKey,
  deliver,
  now = Date.now,
}) {
  const config = {
    topic: parseTopic(topic),
    environment: parseEnvironment(environment),
    basePath: parseBasePath(basePath),
    proxyHeader: parseProxyHeader(proxyHeader),
    proxyIdentity: parseProxyIdentity(proxyIdentity),
  };
  parseRouteKey(routeKey);
  if (typeof deliver !== "function") throw new Error("Missing Apple delivery function.");
  const info = { version: 1, topic: config.topic, environment: config.environment };
  return createServer({
    headersTimeout: 5000,
    requestTimeout: 10_000,
    connectionsCheckingInterval: 1000,
    maxHeaderSize: 8192,
  }, async (request, response) => {
    const path = request.url.startsWith(config.basePath + "/")
      ? request.url.slice(config.basePath.length) : request.url;
    try {
      // Reject a forwarded OpenCode authorization header unless the proxy uses it as the identity header.
      if (request.headers.authorization !== undefined && config.proxyHeader !== "authorization") {
        throw new RequestError(400);
      }
      if (request.method === "GET" && path === "/info") return respond(response, 200, info);
      if (request.method === "POST" && path === "/register") {
        if (!identityMatches(request.headersDistinct[config.proxyHeader], config.proxyIdentity)) {
          throw new RequestError(403);
        }
        const { deviceID, token, topic: sentTopic, environment: sentEnvironment, ...extra } = await readJSON(request);
        if (typeof deviceID !== "string" || deviceID.length !== 36 || !uuid.test(deviceID)
          || typeof token !== "string" || token.length < 2 || token.length > 1024
          || token.length % 2 !== 0 || invalidTokenCharacter.test(token)
          || sentTopic !== info.topic || sentEnvironment !== info.environment || Object.keys(extra).length > 0) {
          throw new RequestError(400);
        }
        const expiresAt = now() + routeLifetime;
        const route = mintRoute(routeKey, { deviceID, token, expiresAt });
        return respond(response, 200, { route, expiresAt });
      }
      const match = notifyPath.exec(path);
      if (request.method !== "POST" || !match) throw new RequestError(404);
      const route = openRoute(routeKey, match[1]);
      if (!route) throw new RequestError(404);
      if (route.expiresAt <= now()) throw new RequestError(410);
      const { box, silent, ...extra } = await readJSON(request);
      if (!validBox(box) || (silent !== undefined && silent !== true) || Object.keys(extra).length > 0) {
        throw new RequestError(400);
      }
      const aps = silent
        ? { "content-available": 1 }
        // The app's notification extension opens the box and replaces this generic text.
        : {
          alert: { title: "Unbound", body: "Open Unbound to see your update." },
          "mutable-content": 1,
          sound: "default",
        };
      const payload = JSON.stringify({ aps, oc: { deviceID: route.deviceID, box } });
      if (Buffer.byteLength(payload) > payloadLimit) throw new RequestError(413);
      return respond(response, await deliver({ token: route.token, payload, silent: silent === true }));
    } catch (error) {
      if (!response.destroyed) respond(response, error instanceof RequestError ? error.status : 500);
    }
  });
}

function encodeJSON(value) {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

export function createAPNsDelivery({
  teamID, keyID, privateKey, topic, environment = DEFAULT_ENVIRONMENT,
  now = Date.now, connectToApple = connect, log = () => {}, requestTimeoutMs = 8000,
}) {
  parseAPNsID(teamID, "APPLE_TEAM_ID");
  parseAPNsID(keyID, "APPLE_KEY_ID");
  const configuredTopic = parseTopic(topic);
  const origin = apnsOrigin(environment);
  let signingKey;
  try {
    signingKey = createPrivateKey(privateKey);
  } catch {
    throw new Error("Invalid APNs signing key: provide an Apple .p8 ES256 key.");
  }
  if (signingKey.asymmetricKeyType !== "ec" || signingKey.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
    throw new Error("Invalid APNs signing key type");
  }
  const header = encodeJSON({ alg: "ES256", kid: keyID });
  let cached;
  let session;

  function providerToken(issuedAt) {
    if (cached && issuedAt >= cached.issuedAt && issuedAt - cached.issuedAt < refreshAfter) {
      return cached.token;
    }
    const input = header + "." + encodeJSON({ iss: teamID, iat: issuedAt });
    const signature = sign("sha256", Buffer.from(input), {
      key: signingKey,
      dsaEncoding: "ieee-p1363",
    });
    const token = input + "." + signature.toString("base64url");
    cached = { token, issuedAt };
    return token;
  }

  function appleSession() {
    if (session && !session.closed && !session.destroyed) return session;
    const next = connectToApple(origin);
    next.on("error", () => next.destroy());
    next.on("goaway", () => {
      if (session === next) session = undefined;
      next.close();
    });
    session = next;
    return next;
  }

  return async ({ token, payload, silent }) => {
    const time = Math.floor(now() / 1000);
    const jwt = providerToken(time);
    const result = await new Promise((resolve) => {
      const connection = appleSession();
      const stream = connection.request({
        ":method": "POST",
        ":path": "/3/device/" + token,
        authorization: "bearer " + jwt,
        "content-type": "application/json",
        "apns-topic": configuredTopic,
        "apns-push-type": silent ? "background" : "alert",
        "apns-priority": silent ? "5" : "10",
        "apns-expiration": String(time + 300),
        [sensitiveHeaders]: [":path", "authorization"],
      });
      let status;
      let bytes = 0;
      const chunks = [];
      const timer = setTimeout(() => {
        resolve();
        // A stalled connection can still appear open. Let OpenCode's retry use a fresh one.
        if (session === connection) session = undefined;
        connection.destroy();
      }, requestTimeoutMs);
      stream.on("response", (headers) => { status = headers[":status"]; });
      stream.on("data", (chunk) => {
        bytes += chunk.length;
        if (bytes > payloadLimit) {
          stream.close(constants.NGHTTP2_CANCEL);
          return;
        }
        chunks.push(chunk);
      });
      stream.on("end", () => {
        if (!status || stream.rstCode !== constants.NGHTTP2_NO_ERROR || bytes > payloadLimit) return;
        let reason;
        if (bytes > 0) {
          try {
            reason = JSON.parse(Buffer.concat(chunks).toString("utf8"))?.reason;
          } catch {
            // Unknown error responses cannot retire a registration.
          }
        }
        if (status === 403 && reason === "ExpiredProviderToken" && cached?.token === jwt) cached = undefined;
        resolve({ status, reason });
      });
      stream.on("error", () => resolve());
      stream.on("close", () => {
        clearTimeout(timer);
        resolve();
      });
      stream.end(payload);
    }).catch(() => undefined);

    if (result?.status === 200) {
      log(silent ? "APNs silent accepted" : "APNs alert accepted");
      return 204;
    }
    log(result ? "APNs rejected delivery (" + result.status + ")" : "APNs transport failed");
    if (result?.status === 410 && result.reason === "Unregistered") return 410;
    return 502;
  };
}

export function parseListenPort(value = DEFAULT_PORT) {
  const port = Number(value);
  if (!Number.isInteger(port) || port < 1 || port > 65535 || String(port) !== value) {
    throw new Error("Invalid Apple delivery relay port");
  }
  return port;
}

export function listenRelay(relay, { host, port, socket } = {}) {
  if (socket === undefined) {
    return relay.listen(parseListenPort(port ?? DEFAULT_PORT), parseListenHost(host));
  }
  if (port !== undefined || host !== undefined) throw new Error("Set only one Apple delivery listener");
  // Limit pathname bytes so Node cannot silently truncate the socket address.
  if (!isAbsolute(socket) || normalize(socket) !== socket || socket.endsWith("/")
    || socket.includes("\0") || Buffer.byteLength(socket) > 103) {
    throw new Error("Invalid Apple delivery socket path");
  }
  const directory = lstatSync(dirname(socket), { throwIfNoEntry: false });
  if (!directory?.isDirectory() || directory.uid !== process.geteuid() || (directory.mode & 0o7777) !== 0o700) {
    throw new Error("Apple delivery socket directory must be owned by the relay with mode 0700");
  }
  if ((process.umask() & 0o077) !== 0o077) {
    throw new Error("Apple delivery socket requires a private umask");
  }
  // Do not unlink a path here. The service manager owns the private runtime directory lifecycle.
  return relay.listen(socket);
}

function credentialPath(env, variable, credentialName) {
  if (env[variable] !== undefined) {
    const value = env[variable];
    if (typeof value !== "string" || value.length === 0 || value !== value.trim() || value.includes("\0")) {
      throw new Error(`Invalid ${variable}.`);
    }
    return value;
  }
  const directory = env.CREDENTIALS_DIRECTORY;
  if (typeof directory === "string" && directory.length > 0 && directory === directory.trim()
    && !directory.includes("\0")) {
    return join(directory, credentialName);
  }
  throw new Error(`Missing ${variable} (or set CREDENTIALS_DIRECTORY with ${credentialName}).`);
}

function readCredential(path, label, read) {
  try {
    const bytes = read(path);
    if (!Buffer.isBuffer(bytes)) throw new Error();
    return bytes;
  } catch {
    throw new Error(`Could not read ${label}.`);
  }
}

export function loadConfig(env = process.env, read = readFileSync) {
  const topic = parseTopic(env.APPLE_PUSH_TOPIC);
  const environment = parseEnvironment(env.APPLE_PUSH_ENVIRONMENT ?? DEFAULT_ENVIRONMENT);
  const teamID = parseAPNsID(env.APPLE_TEAM_ID, "APPLE_TEAM_ID");
  const keyID = parseAPNsID(env.APPLE_KEY_ID, "APPLE_KEY_ID");
  const proxyHeader = parseProxyHeader(env.APPLE_PROXY_IDENTITY_HEADER ?? DEFAULT_PROXY_HEADER);
  const proxyIdentity = parseProxyIdentity(env.APPLE_PROXY_IDENTITY ?? env.TAILSCALE_LOGIN);
  const basePath = parseBasePath(env.APPLE_DELIVERY_BASE_PATH ?? DEFAULT_BASE_PATH);
  const log = parseLogTarget(env.APPLE_DELIVERY_LOG ?? DEFAULT_LOG);
  const socket = env.APPLE_DELIVERY_SOCKET;
  let host;
  let port;
  if (socket !== undefined) {
    if (typeof socket !== "string" || socket.length === 0) {
      throw new Error("Invalid APPLE_DELIVERY_SOCKET.");
    }
    if (env.APPLE_DELIVERY_PORT !== undefined || env.APPLE_DELIVERY_HOST !== undefined) {
      throw new Error("Set only one Apple delivery listener: use APPLE_DELIVERY_SOCKET without APPLE_DELIVERY_PORT or APPLE_DELIVERY_HOST.");
    }
  } else {
    host = parseListenHost(env.APPLE_DELIVERY_HOST);
    port = env.APPLE_DELIVERY_PORT ?? DEFAULT_PORT;
    parseListenPort(port);
  }
  const apnsKeyPath = credentialPath(env, "APPLE_APNS_KEY_PATH", "apns.p8");
  const routeKeyPath = credentialPath(env, "APPLE_ROUTE_KEY_PATH", "route-key");
  const privateKey = readCredential(
    apnsKeyPath, "the APNs key file (APPLE_APNS_KEY_PATH or CREDENTIALS_DIRECTORY/apns.p8)", read,
  );
  const routeKey = parseRouteKey(readCredential(
    routeKeyPath, "the route key file (APPLE_ROUTE_KEY_PATH or CREDENTIALS_DIRECTORY/route-key)", read,
  ));
  return {
    topic, environment, basePath, proxyHeader, proxyIdentity,
    teamID, keyID, privateKey, routeKey, host, port, socket, log,
  };
}

function logWriter(target) {
  if (target === "stdout") return console.log;
  if (target === "stderr") return console.error;
  return () => {};
}

function start() {
  const config = loadConfig(process.env);
  const deliver = createAPNsDelivery({
    teamID: config.teamID,
    keyID: config.keyID,
    privateKey: config.privateKey,
    topic: config.topic,
    environment: config.environment,
    log: logWriter(config.log),
  });
  const relay = createRelay({
    topic: config.topic,
    environment: config.environment,
    basePath: config.basePath,
    proxyHeader: config.proxyHeader,
    proxyIdentity: config.proxyIdentity,
    routeKey: config.routeKey,
    deliver,
  });
  relay.on("error", startFailed);
  listenRelay(relay, { host: config.host, port: config.port, socket: config.socket });
}

function startFailed(error) {
  const detail = error instanceof Error && error.message ? ": " + error.message : "";
  console.error("Apple delivery relay could not start" + detail);
  process.exitCode = 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    start();
  } catch (error) {
    startFailed(error);
  }
}
