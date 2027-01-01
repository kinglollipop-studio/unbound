import assert from "node:assert/strict";
import { generateKeyPairSync, randomBytes, verify } from "node:crypto";
import { once } from "node:events";
import { chmodSync, lstatSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer as createHTTPServer, request } from "node:http";
import { connect, constants, createServer } from "node:http2";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import {
  apnsOrigin, createAPNsDelivery, createRelay, listenRelay, loadConfig, parseListenPort,
} from "./relay.mjs";

const topic = "org.example.unbound";
const registration = {
  deviceID: "f82c1433-0093-460f-ba8a-a9f991f92193",
  token: "a1b2c3d4".repeat(8),
  topic,
  environment: "production",
};
const login = "owner@example.invalid";
const header = "X-Proxy-User";
const identity = { [header]: login };
const expiry = 60 * 24 * 60 * 60 * 1000;
const teamID = "TEAMID1234";
const keyID = "APNSKEY001";
const box = randomBytes(2628).toString("base64");

async function localAddress(server) {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  return "http://127.0.0.1:" + server.address().port;
}

async function fixture(t, overrides = {}, expose = localAddress) {
  const options = {
    topic,
    environment: registration.environment,
    proxyHeader: header,
    proxyIdentity: login,
    routeKey: randomBytes(32),
    deliver: async () => 204,
    ...overrides,
  };
  const relay = createRelay(options);
  t.after(() => new Promise((done) => {
    relay.close(done);
    relay.closeAllConnections();
  }));
  const origin = await expose(relay);
  const post = (path, body, headers = {}) => fetch(origin + path, {
    method: "POST",
    body: JSON.stringify(body),
    headers: { "content-type": "application/json", ...headers },
  });
  async function register() {
    const response = await post("/apple-delivery/register", registration, identity);
    assert.equal(response.status, 200);
    return response.json();
  }
  return { origin, post, register, options };
}

test("discovery and enrollment are restricted to the configured topic and proxy identity", async (t) => {
  const { origin, post } = await fixture(t);
  for (const path of ["/info", "/apple-delivery/info"]) {
    const response = await fetch(origin + path);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("cache-control"), "no-store");
    assert.deepEqual(await response.json(), {
      version: 1,
      topic: registration.topic,
      environment: registration.environment,
    });
  }
  assert.equal((await post("/register", registration)).status, 403);
  assert.equal((await post("/register", registration, { [header]: "Owner@example.invalid" })).status, 403);
  assert.equal((await post("/register", registration, { "Tailscale-User-Login": login })).status, 403);
  assert.equal((await post("/register", registration, { [header]: login + ", owner@example.invalid" })).status, 403);
  assert.equal((await post("/register", registration, { ...identity, Authorization: "Bearer synthetic" })).status, 400);
  const duplicate = await new Promise((resolve, reject) => {
    const body = JSON.stringify(registration);
    const req = request(origin + "/register", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Content-Length": Buffer.byteLength(body),
        [header]: [login, login],
      },
    }, (response) => {
      response.resume();
      resolve(response.statusCode);
    });
    req.on("error", reject);
    req.end(body);
  });
  assert.equal(duplicate, 403);
  for (const changes of [
    { topic: "com.example.other" },
    { environment: "sandbox" },
    { token: "invalid" },
    { token: "f" },
    { token: "FF" },
    { token: "f00f\n" },
    { token: "ff".repeat(513) },
    { deviceID: registration.deviceID.toUpperCase() },
    { deviceID: registration.deviceID + "\n" },
    { name: "Synthetic device" },
  ]) {
    assert.equal((await post("/register", { ...registration, ...changes }, identity)).status, 400);
  }
  assert.equal((await post("/register", { ...registration, token: "ff".repeat(512) }, identity)).status, 200);
});

test("the default proxy identity header matches Tailscale Serve", async (t) => {
  const relay = await fixture(t, { proxyHeader: undefined });
  assert.equal((await relay.post("/register", registration, { "Tailscale-User-Login": login })).status, 200);
  assert.equal((await relay.post("/register", registration, { [header]: login })).status, 403);
});

test("configured base paths and an Authorization identity header are honored", async (t) => {
  const token = "Bearer synthetic-token";
  const relay = await fixture(t, {
    basePath: "/custom/apple-delivery",
    proxyHeader: "Authorization",
    proxyIdentity: token,
  });
  assert.equal((await fetch(relay.origin + "/custom/apple-delivery/info")).status, 200);
  assert.equal((await fetch(relay.origin + "/info")).status, 200);
  assert.equal((await fetch(relay.origin + "/apple-delivery/info")).status, 404);
  const response = await relay.post("/custom/apple-delivery/register", registration, { Authorization: token });
  assert.equal(response.status, 200);
  assert.equal((await relay.post("/custom/apple-delivery/register", registration)).status, 403);
  assert.equal((await relay.post("/custom/apple-delivery/register", registration, { Authorization: "Bearer wrong" })).status, 403);
  const { route } = await response.json();
  assert.equal((await relay.post("/custom/apple-delivery/v2/notify/" + route, { box })).status, 204);
});

test("the relay listener keeps its default and rejects invalid port overrides", () => {
  const listener = { listen: (...args) => args };
  assert.deepEqual(listenRelay(listener, {}), [17428, "127.0.0.1"]);
  assert.deepEqual(listenRelay(listener, { port: "17429" }), [17429, "127.0.0.1"]);
  assert.deepEqual(listenRelay(listener, { host: "127.0.0.1", port: "17429" }), [17429, "127.0.0.1"]);
  assert.deepEqual(listenRelay(listener, { host: "127.0.0.2" }), [17428, "127.0.0.2"]);
  assert.deepEqual(listenRelay(listener, { host: "::1", port: "17430" }), [17430, "::1"]);
  assert.equal(parseListenPort(), 17428);
  assert.equal(parseListenPort("17429"), 17429);
  assert.equal(parseListenPort("65535"), 65535);
  for (const value of ["", "0", "65536", "-1", "17429.0", " 17429", "17429\n", "1e4", "port"]) {
    assert.throws(() => parseListenPort(value), /Invalid Apple delivery relay port/);
  }
});

test("the TCP listener rejects non-loopback addresses without attempting to bind", () => {
  const listener = { listen: () => assert.fail("must not bind") };
  for (const host of ["0.0.0.0", "::", "192.0.2.1", "100.64.0.1", "2001:db8::1", "relay.example.invalid", "127.0.0.256"]) {
    assert.throws(() => listenRelay(listener, { host }), /loopback.*APPLE_DELIVERY_HOST/, host);
  }
});

test("loadConfig uses neutral defaults and fails clearly on missing or invalid configuration", () => {
  const routeKey = randomBytes(32);
  const files = new Map([
    ["/keys/apns.p8", Buffer.from("synthetic-key")],
    ["/keys/route-key", routeKey],
    ["/keys/short-route", Buffer.alloc(31)],
  ]);
  const read = (path) => {
    if (!files.has(path)) throw new Error("ENOENT");
    return files.get(path);
  };
  const baseEnv = {
    APPLE_PUSH_TOPIC: topic,
    APPLE_TEAM_ID: teamID,
    APPLE_KEY_ID: keyID,
    APPLE_PROXY_IDENTITY: login,
    APPLE_APNS_KEY_PATH: "/keys/apns.p8",
    APPLE_ROUTE_KEY_PATH: "/keys/route-key",
  };
  const envWith = (changes) => {
    const values = { ...baseEnv, ...changes };
    for (const key of Object.keys(values)) if (values[key] === undefined) delete values[key];
    return values;
  };

  const config = loadConfig(baseEnv, read);
  assert.equal(config.topic, topic);
  assert.equal(config.environment, "production");
  assert.equal(config.basePath, "/apple-delivery");
  assert.equal(config.proxyHeader, "tailscale-user-login");
  assert.equal(config.proxyIdentity, login);
  assert.equal(config.host, "127.0.0.1");
  assert.equal(config.port, "17428");
  assert.equal(config.socket, undefined);
  assert.equal(config.log, "stderr");
  assert.deepEqual(config.routeKey, routeKey);
  assert.equal(config.privateKey.toString(), "synthetic-key");

  const custom = loadConfig(envWith({
    APPLE_PUSH_ENVIRONMENT: "sandbox",
    APPLE_DELIVERY_HOST: "::1",
    APPLE_DELIVERY_PORT: "18443",
    APPLE_DELIVERY_BASE_PATH: "/relay/apple-delivery",
    APPLE_PROXY_IDENTITY_HEADER: "X-Relay-Auth",
    APPLE_PROXY_IDENTITY: "Bearer synthetic-token",
    APPLE_DELIVERY_LOG: "off",
  }), read);
  assert.equal(custom.environment, "sandbox");
  assert.equal(custom.host, "::1");
  assert.equal(custom.port, "18443");
  assert.equal(custom.basePath, "/relay/apple-delivery");
  assert.equal(custom.proxyHeader, "x-relay-auth");
  assert.equal(custom.proxyIdentity, "Bearer synthetic-token");
  assert.equal(custom.log, "off");

  const credentials = loadConfig(envWith({
    APPLE_APNS_KEY_PATH: undefined,
    APPLE_ROUTE_KEY_PATH: undefined,
    CREDENTIALS_DIRECTORY: "/keys",
  }), read);
  assert.deepEqual(credentials.routeKey, routeKey);

  const legacy = loadConfig(envWith({ APPLE_PROXY_IDENTITY: undefined, TAILSCALE_LOGIN: login }), read);
  assert.equal(legacy.proxyIdentity, login);

  const socketConfig = loadConfig(envWith({ APPLE_DELIVERY_SOCKET: "/run/apple-delivery/relay.sock" }), read);
  assert.equal(socketConfig.socket, "/run/apple-delivery/relay.sock");
  assert.equal(socketConfig.host, undefined);
  assert.equal(socketConfig.port, undefined);

  assert.equal(apnsOrigin("production"), "https://api.push.apple.com");
  assert.equal(apnsOrigin("sandbox"), "https://api.sandbox.push.apple.com");

  for (const [changes, pattern] of [
    [{ APPLE_PUSH_TOPIC: undefined }, /APPLE_PUSH_TOPIC/],
    [{ APPLE_PUSH_TOPIC: "not a topic" }, /APPLE_PUSH_TOPIC/],
    [{ APPLE_PUSH_ENVIRONMENT: "staging" }, /APPLE_PUSH_ENVIRONMENT/],
    [{ APPLE_TEAM_ID: "short" }, /APPLE_TEAM_ID/],
    [{ APPLE_KEY_ID: "lowercase1" }, /APPLE_KEY_ID/],
    [{ APPLE_PROXY_IDENTITY: undefined }, /APPLE_PROXY_IDENTITY/],
    [{ APPLE_PROXY_IDENTITY: " leading" }, /APPLE_PROXY_IDENTITY/],
    [{ APPLE_PROXY_IDENTITY: "" }, /APPLE_PROXY_IDENTITY/],
    [{ APPLE_PROXY_IDENTITY_HEADER: "bad header" }, /APPLE_PROXY_IDENTITY_HEADER/],
    [{ APPLE_DELIVERY_HOST: "bad host" }, /APPLE_DELIVERY_HOST/],
    [{ APPLE_DELIVERY_HOST: "0.0.0.0" }, /loopback.*APPLE_DELIVERY_HOST/],
    [{ APPLE_DELIVERY_HOST: "192.0.2.1" }, /loopback.*APPLE_DELIVERY_HOST/],
    [{ APPLE_DELIVERY_PORT: "0" }, /port/],
    [{ APPLE_DELIVERY_BASE_PATH: "apple-delivery" }, /APPLE_DELIVERY_BASE_PATH/],
    [{ APPLE_DELIVERY_BASE_PATH: "/apple-delivery/" }, /APPLE_DELIVERY_BASE_PATH/],
    [{ APPLE_DELIVERY_BASE_PATH: "/../apple-delivery" }, /APPLE_DELIVERY_BASE_PATH/],
    [{ APPLE_DELIVERY_LOG: "journal" }, /APPLE_DELIVERY_LOG/],
    [{ APPLE_APNS_KEY_PATH: undefined }, /APPLE_APNS_KEY_PATH/],
    [{ APPLE_ROUTE_KEY_PATH: undefined }, /APPLE_ROUTE_KEY_PATH/],
    [{ APPLE_APNS_KEY_PATH: "/keys/missing.p8" }, /APNs key file/],
    [{ APPLE_APNS_KEY_PATH: " /keys/apns.p8" }, /APPLE_APNS_KEY_PATH/],
    [{ APPLE_ROUTE_KEY_PATH: "/keys/short-route" }, /32-byte/],
    [{ APPLE_DELIVERY_SOCKET: "" }, /APPLE_DELIVERY_SOCKET/],
    [{ APPLE_DELIVERY_SOCKET: "/run/apple-delivery/relay.sock", APPLE_DELIVERY_PORT: "17428" }, /only one Apple delivery listener/],
    [{ APPLE_DELIVERY_SOCKET: "/run/apple-delivery/relay.sock", APPLE_DELIVERY_HOST: "127.0.0.1" }, /only one Apple delivery listener/],
  ]) {
    assert.throws(() => loadConfig(envWith(changes), read), pattern, JSON.stringify(changes));
  }
  assert.throws(() => apnsOrigin("staging"), /APPLE_PUSH_ENVIRONMENT/);
  assert.throws(() => createRelay({
    topic, proxyIdentity: login, routeKey: Buffer.alloc(31), deliver: async () => 204,
  }), /32-byte/);
  assert.throws(() => createRelay({
    topic, proxyIdentity: login, routeKey: randomBytes(32), deliver: async () => 204,
    proxyHeader: "bad header",
  }), /APPLE_PROXY_IDENTITY_HEADER/);
});

function socketDirectory(t) {
  const directory = mkdtempSync(join(tmpdir(), "apple-push-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  return directory;
}

function withUmask(mode, run) {
  const previous = process.umask(mode);
  try {
    return run();
  } finally {
    process.umask(previous);
  }
}

test("the Unix listener fails closed on unsafe settings and leaves an existing path alone", async (t) => {
  const directory = socketDirectory(t);
  const socket = join(directory, "relay.sock");
  const relay = createRelay({
    topic, proxyHeader: header, proxyIdentity: login, routeKey: randomBytes(32), deliver: async () => 204,
  });

  assert.throws(() => listenRelay(relay, { socket, port: "17429" }), /only one Apple delivery listener/);
  for (const invalid of ["", "relative.sock", "/test\0.sock", join(directory, "a".repeat(108))]) {
    assert.throws(() => listenRelay(relay, { socket: invalid }), /Invalid Apple delivery socket path/);
  }
  chmodSync(directory, 0o750);
  assert.throws(() => listenRelay(relay, { socket }), /owned by the relay with mode 0700/);
  chmodSync(directory, 0o700);
  assert.throws(() => withUmask(0o022, () => listenRelay(relay, { socket })), /private umask/);

  writeFileSync(socket, "fixture", { mode: 0o600 });
  const failed = once(relay, "error");
  withUmask(0o177, () => listenRelay(relay, { socket }));
  const [error] = await failed;
  assert.equal(error.code, "EADDRINUSE");
  assert.equal(readFileSync(socket, "utf8"), "fixture");
});

test("opaque routes are unique, survive a restart and expire without reaching APNs", async (t) => {
  let now = 1_800_000_000_000;
  const deliveries = [];
  const relay = await fixture(t, {
    now: () => now,
    deliver: async (delivery) => {
      deliveries.push(delivery);
      return 204;
    },
  });
  const first = await relay.register();
  const second = await relay.register();
  assert.equal(first.expiresAt, now + expiry);
  assert.match(first.route, /^[A-Za-z0-9_-]+$/);
  assert.ok(!first.route.includes(registration.token) && !first.route.includes(registration.deviceID));
  assert.notEqual(first.route, second.route);
  const restarted = await fixture(t, relay.options);
  const path = "/v2/notify/" + first.route;
  assert.equal((await restarted.post(path, { box })).status, 204);
  assert.equal(deliveries[0].token, registration.token);
  const wrongKey = await fixture(t);
  assert.equal((await wrongKey.post(path, { box })).status, 404);
  const alternate = first.route[0] === "A" ? "B" : "A";
  assert.equal((await restarted.post("/v2/notify/" + alternate + first.route.slice(1), { box })).status, 404);
  now = first.expiresAt;
  assert.equal((await restarted.post("/apple-delivery" + path, { box })).status, 410);
  assert.equal(deliveries.length, 1);
});

test("notify rejects oversized, malformed, and non-stock requests before delivery", async (t) => {
  const { origin, post, register } = await fixture(t, { deliver: async () => assert.fail("APNs delivery attempted") });
  const { route } = await register();
  const path = "/v2/notify/" + route;
  for (const body of [
    [],
    { box: false },
    { box: "!" + box },
    { box: Buffer.alloc(28).toString("base64") },
    { box: box + "\n" },
    { box, silent: false },
    { box, silent: "true" },
    { box, topic: registration.topic },
  ]) {
    assert.equal((await post(path, body)).status, 400);
  }
  assert.equal((await post(path, { box: Buffer.alloc(3072).toString("base64") })).status, 413);
  assert.equal((await post(path, { box: "x".repeat(9000) })).status, 413);
  assert.equal((await fetch(origin + path, { method: "POST", body: "{}" })).status, 415);
  const oversizedChunked = await new Promise((resolve, reject) => {
    const req = request(origin + path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
    }, (response) => {
      response.resume();
      resolve(response.statusCode);
    });
    req.on("error", reject);
    req.write('{"box":"');
    req.write("x".repeat(9000));
    req.end('"}');
  });
  assert.equal(oversizedChunked, 413);
  const headers = { "content-type": "application/json" };
  assert.equal((await fetch(origin + path, { method: "POST", headers, body: "{" })).status, 400);
  assert.equal((await fetch(origin + path, { method: "POST", headers, body: Buffer.from([0xff]) })).status, 400);
});

async function mockAPNs(t, {
  origin = "https://api.push.apple.com",
  topic: mockTopic = topic,
  environment = "production",
} = {}) {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const requests = [];
  const replies = [];
  const logs = [];
  const sessions = [];
  const server = createServer();
  server.on("stream", async (stream, headers) => {
    stream.on("error", () => {});
    const chunks = [];
    for await (const chunk of stream) chunks.push(chunk);
    requests.push({ headers, payload: JSON.parse(Buffer.concat(chunks)) });
    const reply = replies.shift();
    if (reply === null) return;
    const [status = 200, reason] = reply ?? [];
    if (status === 0) {
      stream.close(constants.NGHTTP2_REFUSED_STREAM);
      return;
    }
    stream.respond({ ":status": status });
    stream.end(reason ? JSON.stringify({ reason }) : undefined);
  });
  const address = await localAddress(server);
  t.after(() => new Promise((done) => {
    for (const session of sessions) session.destroy();
    server.close(done);
  }));
  const delivery = (options) => createAPNsDelivery({
    teamID,
    keyID,
    privateKey: privateKey.export({ format: "pem", type: "pkcs8" }),
    topic: mockTopic,
    environment,
    ...options,
    connectToApple: (target) => {
      assert.equal(target, origin);
      const session = connect(address);
      sessions.push(session);
      return session;
    },
    log: (message) => logs.push(message),
  });
  return { delivery, requests, replies, logs, sessions, publicKey };
}

async function providerFixture(t, { requestTimeoutMs } = {}) {
  const provider = await mockAPNs(t);
  let now = 1_800_000_000_000;
  const deliver = provider.delivery({ now: () => now, requestTimeoutMs });
  return {
    ...await fixture(t, { deliver }),
    ...provider,
    advance: (milliseconds) => { now += milliseconds; },
  };
}

test("a sandbox relay advertises sandbox and sends to the sandbox APNs origin", async (t) => {
  const provider = await mockAPNs(t, {
    origin: "https://api.sandbox.push.apple.com",
    environment: "sandbox",
  });
  let now = 1_800_000_000_000;
  const relay = await fixture(t, {
    environment: "sandbox",
    now: () => now,
    deliver: provider.delivery({ now: () => now }),
  });
  const info = await fetch(relay.origin + "/apple-delivery/info");
  assert.deepEqual(await info.json(), { version: 1, topic, environment: "sandbox" });
  const sandboxRegistration = { ...registration, environment: "sandbox" };
  assert.equal((await relay.post("/apple-delivery/register", registration, identity)).status, 400);
  const response = await relay.post("/apple-delivery/register", sandboxRegistration, identity);
  assert.equal(response.status, 200);
  const { route } = await response.json();
  assert.equal((await relay.post("/apple-delivery/v2/notify/" + route, { box })).status, 204);
  assert.equal(provider.requests.length, 1);
  assert.equal(provider.requests[0].headers["apns-topic"], topic);
  assert.equal(provider.requests[0].payload.oc.box, box);
});

async function mockUnixIngress(t, relay, peers) {
  const directory = socketDirectory(t);
  const socket = join(directory, "relay.sock");
  withUmask(0o177, () => listenRelay(relay, { socket }));
  await once(relay, "listening");
  assert.equal(relay.address(), socket);
  const dirStat = lstatSync(directory);
  const socketStat = lstatSync(socket);
  assert.ok(socketStat.isSocket());
  assert.equal(dirStat.uid, process.getuid());
  assert.equal(socketStat.uid, process.getuid());
  assert.equal(dirStat.mode & 0o777, 0o700);
  assert.equal(socketStat.mode & 0o777, 0o600);

  // A same-UID probe can verify that Unix socket permissions are enforced, not cross-UID access.
  if (process.getuid() !== 0 && process.platform === "linux") {
    chmodSync(socket, 0o400);
    try {
      const probe = request({ socketPath: socket, path: "/info" });
      const denied = once(probe, "error");
      probe.end();
      assert.equal((await denied)[0].code, "EACCES");
    } finally {
      chmodSync(socket, 0o600);
    }
  }

  // This stand-in replaces caller identity using a synthetic authenticated peer, not actual proxy state.
  const proxy = createHTTPServer((incoming, outgoing) => {
    const headers = { ...incoming.headers };
    const login = peers.get(headers["x-fixture-peer"]);
    delete headers["x-fixture-peer"];
    delete headers[header.toLowerCase()];
    if (login) headers[header.toLowerCase()] = login;
    const upstream = request({ socketPath: socket, method: incoming.method, path: incoming.url, headers }, (reply) => {
      outgoing.writeHead(reply.statusCode, reply.headers);
      reply.pipe(outgoing);
    });
    upstream.on("error", () => outgoing.writeHead(502).end());
    incoming.pipe(upstream);
  });
  t.after(() => new Promise((done) => {
    proxy.close(done);
    proxy.closeAllConnections();
  }));
  return localAddress(proxy);
}

test("TCP and private Unix relays isolate enrollment and deliver only to their own registered devices", async (t) => {
  const otherLogin = "second-owner@example.invalid";
  const peers = new Map([["first", login], ["second", otherLogin]]);
  const otherRegistration = {
    ...registration,
    deviceID: "ae78c278-4e76-4288-b8be-ef48e7a583ce",
    token: "1234abcd".repeat(8),
  };
  const otherBox = randomBytes(2628).toString("base64");
  const provider = await mockAPNs(t);
  let now = 1_800_000_000_000;
  const clock = () => now;
  // Independent route keys and relay listeners, but one synthetic APNs signing identity/topic.
  const first = await fixture(t, { now: clock, deliver: provider.delivery({ now: clock }) });
  const second = await fixture(t, {
    proxyIdentity: otherLogin, now: clock, deliver: provider.delivery({ now: clock }),
  }, (relay) => mockUnixIngress(t, relay, peers));
  assert.notEqual(first.origin, second.origin);
  const info = await fetch(second.origin + "/apple-delivery/info");
  assert.equal(info.status, 200);
  assert.equal((await info.json()).topic, registration.topic);

  const register = "/apple-delivery/register";
  assert.equal((await first.post(register, registration, { [header]: otherLogin })).status, 403);
  assert.equal((await second.post(register, otherRegistration, { "X-Fixture-Peer": "first" })).status, 403);
  assert.equal((await second.post(register, otherRegistration)).status, 403);
  assert.equal((await second.post(register, otherRegistration, { [header]: otherLogin })).status, 403);
  const firstReceipt = await first.register();
  const response = await second.post(register, otherRegistration, { "X-Fixture-Peer": "second" });
  assert.equal(response.status, 200);
  const secondReceipt = await response.json();
  assert.equal(firstReceipt.expiresAt, now + expiry);
  assert.equal(secondReceipt.expiresAt, now + expiry);

  const notify = "/apple-delivery/v2/notify/";
  const firstPath = notify + firstReceipt.route;
  const secondPath = notify + secondReceipt.route;
  assert.equal((await first.post(secondPath, { box: otherBox })).status, 404);
  assert.equal((await second.post(firstPath, { box })).status, 404);
  assert.equal(provider.requests.length, 0);

  assert.equal((await first.post(firstPath, { box })).status, 204);
  assert.equal((await second.post(secondPath, { box: otherBox, silent: true })).status, 204);
  assert.deepEqual(provider.requests.map(({ headers, payload }) => ({
    path: headers[":path"], topic: headers["apns-topic"], type: headers["apns-push-type"], oc: payload.oc,
  })), [
    { path: "/3/device/" + registration.token, topic: registration.topic, type: "alert", oc: { deviceID: registration.deviceID, box } },
    { path: "/3/device/" + otherRegistration.token, topic: registration.topic, type: "background", oc: { deviceID: otherRegistration.deviceID, box: otherBox } },
  ]);
  for (const { headers } of provider.requests) {
    assertJWT(headers.authorization, provider.publicKey, now / 1000);
  }

  now = secondReceipt.expiresAt;
  assert.equal((await first.post(firstPath, { box })).status, 410);
  assert.equal((await second.post(secondPath, { box: otherBox })).status, 410);
  assert.equal(provider.requests.length, 2);
});

function assertJWT(authorization, publicKey, iat) {
  assert.ok(authorization.startsWith("bearer "));
  const [header, claims, signature] = authorization.slice(7).split(".");
  assert.deepEqual(JSON.parse(Buffer.from(header, "base64url")), { alg: "ES256", kid: keyID });
  assert.deepEqual(JSON.parse(Buffer.from(claims, "base64url")), { iss: teamID, iat });
  const signatureBytes = Buffer.from(signature, "base64url");
  assert.equal(signatureBytes.length, 64);
  assert.ok(verify("sha256", Buffer.from(header + "." + claims), {
    key: publicKey, dsaEncoding: "ieee-p1363",
  }, signatureBytes));
}

test("APNs receives exact alert and silent payloads and a refreshed ES256 provider token", async (t) => {
  const { post, register, requests, logs, sessions, publicKey, advance } = await providerFixture(t);
  const { route } = await register();
  const path = "/apple-delivery/v2/notify/" + route;
  assert.equal((await post(path, { box })).status, 204);
  const { headers, payload } = requests[0];
  assert.equal(headers[":method"], "POST");
  assert.equal(headers[":path"], "/3/device/" + registration.token);
  assert.equal(headers["apns-topic"], registration.topic);
  assert.equal(headers["apns-push-type"], "alert");
  assert.equal(headers["apns-priority"], "10");
  assert.equal(headers["apns-expiration"], "1800000300");
  assert.deepEqual(payload, {
    aps: {
      alert: { title: "Unbound", body: "Open Unbound to see your update." },
      "mutable-content": 1,
      sound: "default",
    },
    oc: { deviceID: registration.deviceID, box },
  });
  assertJWT(headers.authorization, publicKey, 1_800_000_000);

  advance(49 * 60 * 1000);
  assert.equal((await post(path, { box, silent: true })).status, 204);
  assert.equal(requests[1].headers["apns-push-type"], "background");
  assert.equal(requests[1].headers["apns-priority"], "5");
  assert.equal(requests[1].headers.authorization, headers.authorization);
  assert.deepEqual(requests[1].payload, {
    aps: { "content-available": 1 },
    oc: { deviceID: registration.deviceID, box },
  });
  advance(60 * 1000);
  assert.equal((await post(path, { box })).status, 204);
  assert.notEqual(requests[2].headers.authorization, headers.authorization);
  assertJWT(requests[2].headers.authorization, publicKey, 1_800_003_000);
  assert.deepEqual(logs, ["APNs alert accepted", "APNs silent accepted", "APNs alert accepted"]);
  assert.equal(sessions.length, 1);
});

test("only a confirmed APNs Unregistered response retires a route", async (t) => {
  const { post, register, requests, replies, logs } = await providerFixture(t);
  const { route } = await register();
  const path = "/v2/notify/" + route;
  for (const [status, reason] of [
    [403, "ExpiredProviderToken"],
    [400, "BadDeviceToken"],
    [404, "BadPath"],
    [410, "UnknownReason"],
    [429, "TooManyRequests"],
    [500, "InternalServerError"],
    [503, "Shutdown"],
    [0],
  ]) {
    replies.push([status, reason]);
    assert.equal((await post(path, { box })).status, 502);
  }
  assert.notEqual(requests[0].headers.authorization, requests[1].headers.authorization);
  assert.equal(requests[1].headers.authorization, requests[2].headers.authorization);
  replies.push([410, "Unregistered"]);
  assert.equal((await post(path, { box })).status, 410);
  assert.deepEqual(logs, [
    "APNs rejected delivery (403)",
    "APNs rejected delivery (400)",
    "APNs rejected delivery (404)",
    "APNs rejected delivery (410)",
    "APNs rejected delivery (429)",
    "APNs rejected delivery (500)",
    "APNs rejected delivery (503)",
    "APNs transport failed",
    "APNs rejected delivery (410)",
  ]);
});

test("an APNs request timeout retires the established HTTP/2 session before OpenCode retries", async (t) => {
  const { post, register, requests, replies, logs, sessions } = await providerFixture(t, { requestTimeoutMs: 150 });
  const { route } = await register();
  const path = "/v2/notify/" + route;
  assert.equal((await post(path, { box })).status, 204);
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].connecting, false);

  replies.push(null);
  assert.equal((await post(path, { box })).status, 502);
  assert.equal(requests.length, 2);
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].destroyed, true);

  assert.equal((await post(path, { box })).status, 204);
  assert.equal(sessions.length, 2);
  assert.equal(requests[0].headers.authorization, requests[2].headers.authorization);
  assert.deepEqual(logs, ["APNs alert accepted", "APNs transport failed", "APNs alert accepted"]);
});
