#!/usr/bin/env python3
"""Exercise native plugin updates on a simulator with the disposable OpenCode wire."""

import argparse
from contextlib import contextmanager
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
from threading import Lock, Thread
from urllib.parse import parse_qs, urlsplit

HARNESS = runpy.run_path(str(Path(__file__).with_name("run_simulator_flow.py")))
RESOURCES = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources")
CATALOG = RESOURCES / "stock-plugins.json"
TEST = "testPluginUpdatePictures"
PICTURES = ("01-update-available", "02-updating", "03-installed", "04-rollback")


class UpdateWire:
    def __init__(self, stock, item):
        self.stock, self.item = stock, item.copy()
        self.item["whatsNew"] = "New: alerts stay quiet on your iPad too."
        self.previous = item["previousVersions"][0].copy()
        self.directory = next(row["path"] for row in stock.request("GET", "/api/config")
                              if row["type"] == "directory")
        self.config_path = self.directory + "/opencode.jsonc"
        self.archive, self.archive_path, self.archive_route = None, None, None
        self.archive_received = False
        if digest := item.get("bundleSHA256"):
            name = f"unbound-opencode-{item['id'].removeprefix('unbound.')}-{item['version']}.tgz"
            archive = (RESOURCES / name).read_bytes()
            if sha256(archive).hexdigest() != digest:
                raise RuntimeError("The bundled fixture archive does not match its catalog digest.")
            relative_path = f"private-packages/{item['version']}-{digest}/{name}"
            self.archive = archive
            self.archive_path = f"{self.directory}/{relative_path}"
            self.archive_route = "/api/fs/read/" + relative_path
            self.item["target"] = "file:" + self.archive_path
            self.previous["target"] = f"file:{self.directory}/{self.previous['target']}"
        self.original = (
            '{\n  // Keep the fixture note and options byte-for-byte.\n'
            '  "plugins": [{ "package": ' + json.dumps(self.previous["target"])
            + ', "options": {"fixture": "orchard"} }]\n}\n'
        ).encode()
        self.candidate = self.original.replace(
            json.dumps(self.previous["target"]).encode(), json.dumps(self.item["target"]).encode(), 1)
        assert self.candidate != self.original
        self.saved = self.original
        self.writes = []
        self.trace = []
        self.state = "held"
        self.lock = Lock()

    def control(self, action):
        # XCTest can see progress before the app finishes its optimistic preflight reads.
        if action == "activate" and self.state == "held":
            self.state = "active"
        elif action == "reset-for-rollback" and self.writes == [self.candidate] and self.state == "active":
            self.saved = self.original
            self.state = "fail"
        else:
            return 409
        return 204

    def save(self, body):
        expected = (self.candidate, self.candidate, self.original)
        if ((self.archive is not None and not self.archive_received)
                or len(self.writes) >= len(expected) or body != expected[len(self.writes)]):
            return 409
        self.saved = body
        self.writes.append(body)
        return 204

    def entry(self):
        package = self.previous if self.saved == self.original else self.item
        return {"package": package["target"], "options": {"fixture": "orchard"}}

    def inventory(self, directory):
        if self.saved == self.original or self.state == "held":
            package, status = self.previous, "active"
        else:
            package, status = self.item, "failed" if self.state == "fail" else "active"
        row = {"id": self.item["id"], "source": {"type": "package", "target": package["target"],
               "version": package["pin"]}, "state": {"status": status}}
        return {"location": {"directory": directory}, "data": [row]}

    def verify(self):
        if self.writes != [self.candidate, self.candidate, self.original] or self.saved != self.original:
            raise RuntimeError("Expected one write for success and two for rollback, restoring exact bytes.")


class WireHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        # The app and stock server exchange only short-lived synthetic credentials; never log them.
        pass

    def do_GET(self):
        try:
            self.route()
        except (BrokenPipeError, ConnectionResetError, ValueError):
            pass  # Leaving a screen cancels its in-progress reads.

    do_POST = do_GET

    def reply(self, status, payload=b"", content_type="application/octet-stream"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def json(self, payload):
        self.reply(200, json.dumps(payload).encode(), "application/json")

    def route(self):
        wire = self.server.wire
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        query = parse_qs(url.query)
        directory = query.get("location[directory]", [str(wire.stock.project)])[0]
        if self.command == "POST" and url.path.startswith("/fixture/plugin-update/"):
            action = url.path.rsplit("/", 1)[-1]
            with wire.lock:
                code = wire.control(action)
                wire.trace.append(("control", action, code, wire.state, len(wire.writes)))
                self.reply(code)
        elif self.command == "GET" and url.path == "/api/plugin":
            with wire.lock:
                self.json(wire.inventory(directory))
        elif self.command == "GET" and url.path == "/api/config":
            rows = wire.stock.request("GET", self.path)
            with wire.lock:
                for row in rows:
                    if row.get("type") == "document" and row.get("path") == wire.config_path:
                        row.setdefault("info", {})["plugins"] = [wire.entry()]
                self.json(rows)
        elif self.command == "GET" and url.path == "/api/fs/read/opencode.jsonc" and directory == wire.directory:
            with wire.lock:
                self.reply(200, wire.saved)
        elif self.command == "GET" and url.path == wire.archive_route and directory == wire.directory:
            with wire.lock:
                wire.trace.append(("read-archive", wire.archive_received))
                if wire.archive_received:
                    self.reply(200, wire.archive)
                else:
                    self.reply(404)
        elif self.command == "POST" and url.path == "/api/experimental/fs/write" and directory == wire.directory:
            with wire.lock:
                path = query.get("path", [""])[0]
                if path == "opencode.jsonc":
                    code = wire.save(body)
                    wire.trace.append(("write-config", code, len(body), len(wire.writes), body == wire.candidate, body == wire.original))
                    self.reply(code)
                elif path == wire.archive_path and body == wire.archive and not wire.archive_received:
                    wire.archive_received = True
                    wire.trace.append(("write-archive", 204, len(body)))
                    self.json({"location": {"directory": directory}, "data": {"path": path}})
                else:
                    wire.trace.append(("write-rejected", path == wire.archive_path, len(body), None if wire.archive is None else len(wire.archive), wire.archive_received))
                    self.reply(409)
        else:
            self.forward(wire.stock.port, body)

    def forward(self, port, body):
        # Pairing, session list, chat, and events still come from the existing stock fixture.
        connection = HTTPConnection("127.0.0.1", port, timeout=120)
        excluded = {"connection", "host", "transfer-encoding", "upgrade", "keep-alive"}
        headers = {key: value for key, value in self.headers.items() if key.lower() not in excluded}
        try:
            connection.request(self.command, self.path, body=body or None, headers=headers)
            response = connection.getresponse()
            self.send_response(response.status)
            for key, value in response.getheaders():
                if key.lower() not in excluded:
                    self.send_header(key, value)
            self.end_headers()
            while chunk := response.read1(65536):
                self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass  # XCTest and the app close their open streams when the app exits.
        finally:
            connection.close()


@contextmanager
def plugin_wire(stock, item):
    wire = UpdateWire(stock, item)
    with ThreadingHTTPServer(("127.0.0.1", 0), WireHandler) as server:
        server.wire = wire
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server.server_port, wire
        finally:
            server.shutdown()
            thread.join()


def run_xctest(manifest, device, workspace, environment, invite):
    result = workspace / "plugin-update.xcresult"
    fixture_manifest = HARNESS["test_manifest"](manifest, environment)
    log = workspace / "xctest.log"
    try:
        with log.open("wb") as output:
            completed = subprocess.run([
                "xcrun", "xcodebuild", "test-without-building", "-xctestrun", str(fixture_manifest),
                "-destination", f"platform=iOS Simulator,id={device}", "-parallel-testing-enabled", "NO",
                f"-only-testing:UnboundUITests/DirectOpenCodeTests/{TEST}", "-resultBundlePath", str(result),
            ], stdout=output, stderr=subprocess.STDOUT, timeout=950)
    finally:
        fixture_manifest.unlink()
    for line in log.read_text(errors="replace").splitlines():
        if any(marker in line for marker in ("XCTAssert", "error:", "Test Case ", "** TEST ")):
            print(line.replace(invite, "[fixture invitation]"), flush=True)
    if completed.returncode:
        raise RuntimeError(f"{TEST} exited {completed.returncode}.")
    summary = json.loads(subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)]))
    if [summary.get(key) for key in ("passedTests", "failedTests", "skippedTests")] != [1, 0, 0]:
        raise RuntimeError(f"{TEST} did not pass without skips.")
    return result


@contextmanager
def capture_mailbox(output, variant):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"
        def log_message(self, *_):
            pass
        def do_POST(self):
            name = self.path.rsplit("/", 1)[-1]
            size = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(size)
            if not name or any(c not in "abcdefghijklmnopqrstuvwxyz0123456789-" for c in name) or not body.startswith(b"\x89PNG\r\n\x1a\n"):
                self.send_response(400); self.send_header("Content-Length", "0"); self.end_headers(); return
            (output / f"{variant}-{name}.png").write_bytes(body)
            self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server.server_port
    finally:
        server.shutdown()
        thread.join()


def export_screenshots(result, output, variant):
    raw = result.parent / "attachments"
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                    "--output-path", str(raw)], check=True)
    manifest = json.loads((raw / "manifest.json").read_text())
    matches = {}
    for test in manifest:
        for item in test.get("attachments", []):
            filename = item["exportedFileName"]
            name = item.get("suggestedHumanReadableName", "") + " " + item.get("name", "") + " " + filename
            for picture in PICTURES:
                if picture in name and (raw / filename).read_bytes().startswith(b"\x89PNG\r\n\x1a\n"):
                    if picture in matches:
                        raise RuntimeError(f"Duplicate attachment for {picture}.")
                    matches[picture] = raw / filename
    if set(matches) != set(PICTURES):
        raise RuntimeError(f"Expected four PNG screenshots; got {sorted(matches)}.")
    output.mkdir(parents=True, exist_ok=True)
    for picture, path in matches.items():
        shutil.copyfile(path, output / f"{variant}-{picture}.png")
    print(f"Saved all four native simulator screenshots for {variant}.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("device")
    parser.add_argument("workspace", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("variant", choices=("iphone-light", "iphone-dark", "ipad-light", "ipad-dark"))
    parser.add_argument("--plugin", default="cc-safety-net")
    args = parser.parse_args()
    os.umask(0o077)
    theme = "dark" if args.variant.endswith("-dark") else "light"
    subprocess.run(["xcrun", "simctl", "ui", args.device, "appearance", theme], check=True)
    subprocess.run(["xcrun", "simctl", "status_bar", args.device, "override",
                    "--time", "9:41"], check=True)
    binary = HARNESS["STOCK"]["checked_binary"](args.binary)
    item = next(item for item in json.loads(Path(CATALOG).read_text()) if item["id"] == args.plugin)
    args.output.mkdir(parents=True, exist_ok=True)
    with capture_mailbox(args.output, args.variant) as capture_port:
        with HARNESS["stock_fixture"](binary, args.workspace.resolve()) as stock:
            stock.session("Everything", primary=True, order=0)
            with plugin_wire(stock, item) as (port, wire):
                invite = stock.request("POST", "/api/pair")["code"]
                environment = {
                    "OC_TEST_PLUGIN_UPDATE_PAIR": f"http://127.0.0.1:{port}/auth/connect/{invite}",
                    "OC_TEST_PLUGIN_UPDATE_CAPTURE": f"http://127.0.0.1:{capture_port}/capture",
                    "OC_TEST_PLUGIN_UPDATE_THEME": "2" if theme == "dark" else "1",
                    "OC_TEST_PLUGIN_UPDATE_ID": item["id"],
                    "OC_TEST_PLUGIN_UPDATE_TITLE": item["title"],
                    "OC_TEST_PLUGIN_UPDATE_OLD": wire.previous["version"],
                    "OC_TEST_PLUGIN_UPDATE_NEW": item["version"],
                }
                try:
                    run_xctest(args.manifest, args.device, args.workspace, environment, invite)
                    with wire.lock:
                        wire.verify()
                except Exception:
                    found = sorted(p.name for p in args.output.glob(args.variant + "-*.png"))
                    print(f"Pictures saved before failure for {args.variant}: {found}", flush=True)
                    print("Wire trace:", wire.trace[-30:], flush=True)
                    print("Remaining saved config:", wire.saved[:300], flush=True)
                    raise
    saved = [args.output / f"{args.variant}-{name}.png" for name in PICTURES]
    missing = [p.name for p in saved if not p.is_file()]
    if missing:
        raise RuntimeError(f"Missing captured pictures for {args.variant}: {missing}")
    print(f"Saved all four native simulator screenshots for {args.variant}.", flush=True)


if __name__ == "__main__":
    main()
