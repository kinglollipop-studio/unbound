"""Isolated HTTPS fixture for the server Chrome takeover Duo walkthrough.

The stock OpenCode fixture stays on its loopback HTTP port. This module puts a
local TLS front in front of it and answers the server-chrome plugin RPC itself,
so the paired app opens the real takeover screen without a real Chrome, a real
server plugin, or any network beyond 127.0.0.1. The certificate is generated for
this run and trusted only in the disposable simulator.
"""

from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import http.client
import json
from pathlib import Path
import secrets
import ssl
import subprocess
import threading
import time

CHROME_PORT = 17423
TOKEN = secrets.token_hex(16)
HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "host", "content-length",
}

CA_CONFIG = """[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
default_md = sha256

[dn]
CN = Unbound Duo Chrome Fixture CA

[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
"""

LEAF_CONFIG = """[req]
distinguished_name = dn
req_extensions = v3_req
prompt = no
default_md = sha256

[dn]
CN = 127.0.0.1

[v3_req]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1, DNS:localhost
subjectKeyIdentifier = hash
"""

PAGE = b"""<!doctype html>
<html><head><meta charset="utf-8"><title>Fixture Chrome</title>
<style>
html, body { margin: 0; background: #202124; color: #e8eaed; font: 16px system-ui; }
#screen { width: 100vw; height: 100vh; display: grid; place-items: center; }
#fixture { width: 80px; height: 50px; background: #8ab4f8; }
</style></head>
<body><div id="screen"><canvas id="fixture" width="80" height="50"></canvas><p>Fixture Chrome</p></div>
<script>
window.serverChrome = { cover() {}, type() {}, key() {} };
function connected() {
  window.webkit?.messageHandlers?.serverChrome?.postMessage({ state: "connected", covers: false });
}
if (document.readyState === "complete") connected();
else window.addEventListener("load", connected);
</script></body></html>
"""


def make_certificate(folder):
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    ca_cnf = folder / "ca.cnf"
    leaf_cnf = folder / "leaf.cnf"
    ca_cnf.write_text(CA_CONFIG)
    leaf_cnf.write_text(LEAF_CONFIG)
    ca_key = folder / "ca.key"
    ca_crt = folder / "ca.crt"
    server_key = folder / "server.key"
    server_csr = folder / "server.csr"
    server_crt = folder / "server.crt"

    def run(*args):
        subprocess.run(["openssl", *map(str, args)], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    run("genrsa", "-out", ca_key, "2048")
    run("req", "-x509", "-new", "-key", ca_key, "-out", ca_crt, "-days", "2", "-config", ca_cnf)
    run("genrsa", "-out", server_key, "2048")
    run("req", "-new", "-key", server_key, "-out", server_csr, "-config", leaf_cnf)
    run("x509", "-req", "-in", server_csr, "-CA", ca_crt, "-CAkey", ca_key, "-CAcreateserial",
        "-out", server_crt, "-days", "2", "-sha256", "-extfile", leaf_cnf, "-extensions", "v3_req")
    return ca_crt, server_crt, server_key


class ChromeFixtureState:
    """Records real take/release RPCs so the test can prove hold and one release."""

    def __init__(self):
        self.lock = threading.Lock()
        self.held = False
        self.held_until = None
        self.takes = []
        self.releases = []

    def take(self, turn):
        until = int((time.time() + 900) * 1000)
        with self.lock:
            self.held = True
            self.held_until = until
            self.takes.append(turn if isinstance(turn, str) else "")
        return TOKEN, until

    def release(self, turn):
        with self.lock:
            self.held = False
            self.held_until = None
            self.releases.append(turn if isinstance(turn, str) else "")

    def snapshot(self):
        with self.lock:
            return {
                "held": self.held,
                "heldUntil": self.held_until,
                "takes": len(self.takes),
                "takeTurns": list(self.takes),
                "releases": len(self.releases),
                "releaseTurns": list(self.releases),
            }


class ChromeTakeoverFixture:
    def __init__(self, port, state):
        self.port = port
        self.pair_base = f"https://127.0.0.1:{port}"
        self.state = state


class _TLSThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class _TLSHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        self.request = self.server.ssl_context.wrap_socket(self.request, server_side=True)
        super().setup()

    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError, OSError):
            pass


class _ChromeProxyHandler(_TLSHandler):
    upstream_port = 0
    chrome_state = None

    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def do_PATCH(self):
        self._handle()

    def do_PUT(self):
        self._handle()

    def do_DELETE(self):
        self._handle()

    def _send_json(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _rpc_reply(self, output):
        self._send_json({"output": output})

    def _handle(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length > 0 else None
        path = self.path.partition("?")[0]

        if self.command == "POST" and path.startswith("/api/rpc/unbound.server-chrome/"):
            self._server_chrome(path.rsplit("/", 1)[-1], body)
            return

        connection = http.client.HTTPConnection("127.0.0.1", self.upstream_port, timeout=600)
        headers = {}
        for name, value in self.headers.items():
            if name.lower() in HOP or name.lower() == "accept-encoding":
                continue
            headers[name] = value
        headers["Host"] = f"127.0.0.1:{self.upstream_port}"
        headers["Accept-Encoding"] = "identity"
        try:
            connection.request(self.command, self.path, body=body, headers=headers)
            response = connection.getresponse()
            streaming = (response.getheader("Content-Type", "").startswith("text/event-stream")
                         or path == "/api/event")
            if streaming:
                self.send_response_only(response.status, response.reason or "OK")
                for name, value in response.getheaders():
                    if name.lower() in ("transfer-encoding", "content-length", "connection", "keep-alive"):
                        continue
                    self.send_header(name, value)
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                while True:
                    chunk = response.read1(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            else:
                data = response.read()
                self.send_response_only(response.status, response.reason or "OK")
                for name, value in response.getheaders():
                    if name.lower() in ("transfer-encoding", "content-length", "connection", "keep-alive"):
                        continue
                    self.send_header(name, value)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        finally:
            connection.close()

    def _server_chrome(self, method, body):
        try:
            payload = json.loads(body or b"{}")
        except (TypeError, ValueError):
            payload = {}
        inputs = payload.get("input") if isinstance(payload, dict) else {}
        turn = inputs.get("turn") if isinstance(inputs, dict) else None
        state = self.chrome_state
        if method == "status":
            snapshot = state.snapshot()
            self._rpc_reply({"running": True, "desktop": False,
                             "heldUntil": snapshot["heldUntil"], "lastUse": None})
        elif method == "take":
            token, until = state.take(turn)
            self._rpc_reply({"token": token, "heldUntil": until})
        elif method == "release":
            state.release(turn)
            self._rpc_reply({"released": True})
        elif method == "watch":
            self._rpc_reply({"token": TOKEN})
        elif method == "asks":
            self._rpc_reply({"items": []})
        elif method == "desktop":
            token, _ = state.take(turn)
            self._rpc_reply({"token": token})
        else:
            self._rpc_reply({})


class _ChromePageHandler(_TLSHandler):
    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == "/server-chrome/index.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()


@contextmanager
def chrome_tls_fixture(upstream_port, device, folder):
    folder = Path(folder)
    ca_crt, server_crt, server_key = make_certificate(folder)
    trusted = subprocess.run(["xcrun", "simctl", "keychain", device, "add-root-cert", str(ca_crt)],
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if trusted.returncode:
        raise RuntimeError("Could not trust the Chrome fixture certificate in the simulator: "
                           + trusted.stderr.strip()[-300:])
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certfile=str(server_crt), keyfile=str(server_key))
    state = ChromeFixtureState()

    proxy_handler = type("ChromeProxyHandler", (_ChromeProxyHandler,), {
        "upstream_port": upstream_port, "chrome_state": state,
    })
    proxy = _TLSThreadingHTTPServer(("127.0.0.1", 0), proxy_handler)
    proxy.ssl_context = context
    port = proxy.server_address[1]

    try:
        page = _TLSThreadingHTTPServer(("127.0.0.1", CHROME_PORT), _ChromePageHandler)
    except OSError as error:
        proxy.server_close()
        raise RuntimeError(f"The Chrome fixture needs the server-chrome page port {CHROME_PORT}: {error}") from error
    page.ssl_context = context

    threads = [threading.Thread(target=server.serve_forever, daemon=True) for server in (proxy, page)]
    for thread in threads:
        thread.start()
    try:
        yield ChromeTakeoverFixture(port, state)
    finally:
        for server in (proxy, page):
            server.shutdown()
            server.server_close()
        for thread in threads:
            thread.join(timeout=5)
