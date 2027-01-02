"""Tests for the read-only connection and plugin update check.

All package names, domains and advisories here are invented fixtures.  No test
talks to the network.
"""

import datetime as dt
import json
import tempfile
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_connection_updates as check


NOW = dt.datetime(2026, 3, 1, tzinfo=dt.timezone.utc)


def response(status=200, body=b"", headers=None):
    if isinstance(body, (dict, list)):
        body = json.dumps(body).encode("utf-8")
        headers = {"content-type": "application/json", **(headers or {})}
    elif isinstance(body, str):
        body = body.encode("utf-8")
    return check.Response(status, {k.lower(): v for k, v in (headers or {}).items()}, body, "")


class FakeHttp:
    def __init__(self, handler):
        self.handler = handler
        self.calls = []

    def request(self, method, url, headers=None, body=None, **kwargs):
        headers = dict(headers or {})
        self.calls.append({"method": method, "url": url, "headers": headers, "body": body})
        result = self.handler(method, url, headers, body)
        return result if result is not None else response(404, {"error": "missing fixture URL", "url": url})


def swift_presets(presets):
    blocks = []
    for preset_id, title, address, access in presets:
        blocks.append(
            '        .init("%s", "%s", "Summary", "book",\n'
            '              "%s", "https://docs.example.test",\n'
            '              overview: "Overview", example: "Example", access: "%s"),\n'
            % (preset_id, title, address, access)
        )
    return (
        "import Foundation\n\n"
        "package struct OpenCodeMCPPreset {\n"
        "    private static let publicPresets: [Self] = [\n"
        + "".join(blocks)
        + "    ]\n}\n"
    )


def plugin_entry(plugin_id, target, version="1.0.0"):
    return {
        "id": plugin_id, "title": plugin_id.replace("-", " ").title(),
        "summary": "Fixture plugin", "source": "https://www.npmjs.com/package/" + target.rsplit("@", 1)[0] + "/v/" + version,
        "version": version, "target": target, "pin": version, "publisher": "Community",
        "notice": "Fixture notice",
    }


def registry_doc(name, pinned, latest, pinned_time="2026-01-01T00:00:00Z", latest_time="2026-02-01T00:00:00Z"):
    return {
        "name": name,
        "dist-tags": {"latest": latest},
        "versions": {pinned: {"version": pinned}, latest: {"version": latest}},
        "time": {pinned: pinned_time, latest: latest_time},
    }


def security_handlers(responses):
    """Build a fake handler for npm, OSV and GHSA with per-package answers."""

    def handler(method, url, headers, body):
        if url.startswith(check.NPM_REGISTRY):
            name = url[len(check.NPM_REGISTRY):].replace("%2F", "/").replace("%40", "@")
            answer = responses.get(name, {}).get("registry")
            if isinstance(answer, check.Response):
                return answer
            if answer is None:
                return response(404, {"error": "Not found"})
            return response(200, answer)
        if url == check.OSV_API:
            query = json.loads(body)
            name = (query.get("package") or {}).get("name")
            answer = responses.get(name, {}).get("osv", [])
            if isinstance(answer, check.Response):
                return answer
            return response(200, {"vulns": answer} if answer else {})
        if url.startswith(check.GHSA_API + "?"):
            from urllib.parse import parse_qs, urlparse
            affects = parse_qs(urlparse(url).query).get("affects", [""])[0]
            name = affects.rsplit("@", 1)[0]
            answer = responses.get(name, {}).get("ghsa", [])
            if isinstance(answer, check.Response):
                return answer
            return response(200, answer)
        if url.startswith("https://auth.example.test/"):
            return responses.get("mcp", {}).get(url)
        if url in {"https://auth.example.test/mcp", "https://public.example.test/mcp"}:
            return responses.get("mcp", {}).get(url)
        return response(404, {"error": "unexpected fixture URL", "url": url})

    return handler


class UpdateCheckTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        (self.repo / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources").mkdir(parents=True)
        (self.repo / "packages").mkdir()

    def write_presets(self, presets):
        (self.repo / "apple/OpenCodeKit/Sources/OpenCodeKit/OpenCodeMCPPreset.swift").write_text(
            swift_presets(presets), encoding="utf-8"
        )

    def write_plugins(self, entries):
        (self.repo / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/stock-plugins.json").write_text(
            json.dumps(entries), encoding="utf-8"
        )

    def run_fake(self, handler):
        http = FakeHttp(handler)
        report = check.run_checks(self.repo, http=http, now=NOW, max_workers=1)
        return report, http

    def test_security_fix_available_with_invented_advisory(self):
        self.write_presets([])
        self.write_plugins([plugin_entry("security-demo", "demo-sec@1.0.0")])
        osv = {
            "id": "GHSA-aaaa-bbbb-cccc",
            "aliases": ["CVE-2099-0001"],
            "summary": "Fixture issue in the demo parser",
            "database_specific": {"severity": "HIGH"},
            "affected": [{
                "package": {"ecosystem": "npm", "name": "demo-sec"},
                "ranges": [{"type": "SEMVER", "events": [{"introduced": "0"}, {"fixed": "1.0.1"}]}],
            }],
        }
        ghsa = {
            "ghsa_id": "GHSA-aaaa-bbbb-cccc", "cve_id": "CVE-2099-0001",
            "summary": "Fixture issue in the demo parser", "severity": "high",
            "html_url": "https://github.com/advisories/GHSA-aaaa-bbbb-cccc",
            "withdrawn_at": None,
            "vulnerabilities": [{
                "package": {"ecosystem": "npm", "name": "demo-sec"},
                "vulnerable_version_range": "< 1.0.1", "first_patched_version": "1.0.1",
            }],
        }
        report, http = self.run_fake(security_handlers({
            "demo-sec": {
                "registry": registry_doc("demo-sec", "1.0.0", "1.0.1"),
                "osv": [osv], "ghsa": [ghsa],
            },
        }))
        groups = report["groups"]
        self.assertEqual(groups["newer_version_available"], [])
        self.assertEqual(groups["could_not_check"], [])
        entry = groups["security_fix_available"][0]
        self.assertEqual(entry["id"], "plugin.security-demo")
        self.assertEqual(entry["fixed_in"], "1.0.1")
        self.assertTrue(entry["fix_available"])
        advisory = entry["advisories"][0]
        self.assertEqual(advisory["id"], "GHSA-aaaa-bbbb-cccc")
        self.assertEqual(advisory["sources"], ["GHSA", "OSV"])
        self.assertEqual(advisory["fixed_in"], "1.0.1")
        self.assertEqual(entry["reach"]["level"], "likely")
        self.assertIn("Fixture issue in the demo parser", check.render_summary(report))
        # Both advisory sources were asked, and OSV never received a credential.
        advisory_calls = [c["url"] for c in http.calls if c["url"].startswith((check.OSV_API, check.GHSA_API))]
        self.assertTrue(any(url == check.OSV_API for url in advisory_calls))
        self.assertTrue(any(url.startswith(check.GHSA_API) for url in advisory_calls))
        self.assertTrue(all("authorization" not in c["headers"] for c in http.calls if c["url"].startswith(check.OSV_API)))

    def test_newer_version_available_without_security_issue(self):
        self.write_presets([])
        self.write_plugins([plugin_entry("newer-demo", "demo-new@1.0.0")])
        report, _ = self.run_fake(security_handlers({
            "demo-new": {"registry": registry_doc("demo-new", "1.0.0", "2.0.0")},
        }))
        groups = report["groups"]
        self.assertEqual(groups["security_fix_available"], [])
        self.assertEqual(groups["could_not_check"], [])
        entry = groups["newer_version_available"][0]
        self.assertEqual(entry["id"], "plugin.newer-demo")
        self.assertEqual(entry["pinned"], "1.0.0")
        self.assertEqual(entry["newest"], "2.0.0")
        self.assertEqual(entry["age_days"], 59)
        summary = check.render_summary(report)
        self.assertIn("Newer version available (1)", summary)
        self.assertIn("Newer Demo 1.0.0 → 2.0.0", summary)
        self.assertNotIn("All checked items are current", summary)

    def test_failed_lookup_is_listed_and_never_called_current(self):
        self.write_presets([])
        self.write_plugins([
            plugin_entry("broken-demo", "demo-broken@1.0.0"),
            plugin_entry("fine-demo", "demo-fine@1.0.0"),
        ])
        report, _ = self.run_fake(security_handlers({
            "demo-broken": {"registry": response(503, {"error": "fixture outage"})},
            "demo-fine": {"registry": registry_doc("demo-fine", "1.0.0", "1.0.0")},
        }))
        groups = report["groups"]
        self.assertEqual(groups["security_fix_available"], [])
        self.assertEqual(groups["newer_version_available"], [])
        self.assertEqual([entry["id"] for entry in groups["could_not_check"]], ["plugin.broken-demo"])
        self.assertIn("HTTP 503", " ".join(groups["could_not_check"][0]["reasons"]))
        self.assertFalse(report["totals"]["clean"])
        summary = check.render_summary(report)
        self.assertIn("Could not check (1)", summary)
        self.assertIn("do not treat everything as current yet", summary)
        self.assertNotIn("All checked items are current", summary)

    def test_known_issue_with_failed_second_lookup_stays_visible_and_incomplete(self):
        self.write_presets([])
        self.write_plugins([plugin_entry("partial-demo", "demo-partial@1.0.0")])
        osv = {
            "id": "GHSA-dddd-eeee-ffff", "summary": "Fixture issue", "database_specific": {"severity": "LOW"},
            "affected": [{
                "package": {"ecosystem": "npm", "name": "demo-partial"},
                "ranges": [{"type": "SEMVER", "events": [{"introduced": "0"}, {"fixed": "1.0.1"}]}],
            }],
        }
        report, _ = self.run_fake(security_handlers({
            "demo-partial": {
                "registry": registry_doc("demo-partial", "1.0.0", "1.0.1"),
                "osv": [osv], "ghsa": response(500, {"message": "fixture GHSA failure"}),
            },
        }))
        groups = report["groups"]
        self.assertEqual(len(groups["security_fix_available"]), 1)
        self.assertEqual(len(groups["could_not_check"]), 1)
        self.assertIn("GHSA", " ".join(groups["could_not_check"][0]["reasons"]))
        summary = check.render_summary(report)
        self.assertIn("Security fix available (1)", summary)
        self.assertIn("Could not check (1)", summary)
        self.assertIn("Some items need attention, and some checks failed", summary)
        self.assertNotIn("No issues were found", summary)
        self.assertNotIn("All checked items are current", summary)


    def test_locked_dependency_is_checked_and_reach_is_explained(self):
        self.write_presets([])
        self.write_plugins([])
        package_dir = self.repo / "packages/demo-bundled"
        package_dir.mkdir(parents=True)
        (package_dir / "package.json").write_text(json.dumps({
            "name": "@example/demo-bundled", "version": "1.2.3", "dependencies": {"demo-dep": "1.0.0"},
        }), encoding="utf-8")
        (package_dir / "index.mjs").write_text('import value from "demo-dep";\nexport default value;\n', encoding="utf-8")
        (package_dir / "package-lock.json").write_text(json.dumps({
            "name": "@example/demo-bundled", "lockfileVersion": 3,
            "packages": {
                "": {"dependencies": {"demo-dep": "1.0.0"}},
                "node_modules/demo-dep": {"version": "1.0.0"},
            },
        }), encoding="utf-8")
        osv = {
            "id": "GHSA-pppp-qqqq-rrrr", "summary": "Fixture dependency issue",
            "database_specific": {"severity": "MEDIUM"},
            "affected": [{
                "package": {"ecosystem": "npm", "name": "demo-dep"},
                "ranges": [{"type": "SEMVER", "events": [{"introduced": "0"}, {"fixed": "1.0.1"}]}],
            }],
        }
        report, _ = self.run_fake(security_handlers({"demo-dep": {"osv": [osv]}}))
        self.assertEqual(report["totals"]["dependencies"], 1)
        self.assertEqual(report["totals"]["checked_dependencies"], 1)
        entry = report["groups"]["security_fix_available"][0]
        self.assertEqual(entry["id"], "package.@example/demo-bundled>demo-dep@1.0.0")
        self.assertEqual(entry["reach"]["level"], "likely")
        self.assertEqual(entry["fixed_in"], "1.0.1")

    def test_hosted_connection_checks_sign_in_offer_without_sending_credentials(self):
        self.write_presets([
            ("auth-demo", "Auth Demo", "https://auth.example.test/mcp", "Sign in to your account."),
            ("public-demo", "Public Demo", "https://public.example.test/mcp", "This endpoint searches public documentation."),
        ])
        self.write_plugins([])
        challenge = 'Bearer realm="OAuth", resource_metadata="https://auth.example.test/.well-known/oauth-protected-resource/mcp"'
        mcp = {
            "https://public.example.test/mcp": response(
                200, 'event: message\ndata: {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}\n',
                {"content-type": "text/event-stream"},
            ),
            "https://auth.example.test/mcp": response(401, b"", {"www-authenticate": challenge}),
            "https://auth.example.test/.well-known/oauth-protected-resource/mcp": response(
                200, {"resource": "https://auth.example.test/mcp", "authorization_servers": ["https://auth.example.test"]}
            ),
            "https://auth.example.test/.well-known/oauth-authorization-server": response(
                200, {"issuer": "https://auth.example.test", "authorization_endpoint": "https://auth.example.test/authorize"}
            ),
        }
        report, http = self.run_fake(security_handlers({"mcp": mcp}))
        self.assertEqual(report["groups"]["security_fix_available"], [])
        self.assertEqual(report["groups"]["newer_version_available"], [])
        self.assertEqual(report["groups"]["could_not_check"], [])
        self.assertEqual(report["totals"]["connections"], 2)
        mcp_calls = [c for c in http.calls if c["url"].startswith("https://auth.example.test/") or c["url"].startswith("https://public.example.test/")]
        self.assertTrue(mcp_calls)
        for call in mcp_calls:
            headers = {key.lower(): value for key, value in call["headers"].items()}
            self.assertNotIn("authorization", headers)
            self.assertNotIn("cookie", headers)
            self.assertNotIn("x-api-key", headers)
        # The endpoint is never asked for a token or a sign-in page.
        self.assertFalse(any("/token" in c["url"] or "/authorize?" in c["url"] for c in http.calls))

    def test_hosted_connection_that_changed_auth_expectation_is_could_not_check(self):
        self.write_presets([
            ("public-demo", "Public Demo", "https://public.example.test/mcp", "This endpoint searches public documentation."),
            ("auth-demo", "Auth Demo", "https://auth.example.test/mcp", "Sign in to your account."),
        ])
        self.write_plugins([])
        mcp = {
            "https://public.example.test/mcp": response(401, b"", {"www-authenticate": "Bearer"}),
            "https://auth.example.test/mcp": response(
                200, 'event: message\ndata: {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}\n',
                {"content-type": "text/event-stream"},
            ),
        }
        report, _ = self.run_fake(security_handlers({"mcp": mcp}))
        reasons = {entry["id"]: " ".join(entry["reasons"]) for entry in report["groups"]["could_not_check"]}
        self.assertIn("mcp.public-demo", reasons)
        self.assertIn("expected a public endpoint", reasons["mcp.public-demo"])
        self.assertIn("mcp.auth-demo", reasons)
        self.assertIn("sign-in offer is missing", reasons["mcp.auth-demo"])


class RetryTests(unittest.TestCase):
    def test_older_path_commit_does_not_make_a_current_pin_newer(self):
        # The pinned commit is the repository HEAD; its plugin path was last touched earlier.
        self.assertFalse(check._commit_is_newer(
            "bbbbbbbb", "2026-12-01T00:00:00Z", "aaaaaaaa", "2026-10-04T00:00:00Z"))
        self.assertFalse(check._commit_is_newer(
            "bbbbbbbb", "2026-12-01T00:00:00Z", "bbbbbbbb", "2026-10-04T00:00:00Z"))
        self.assertTrue(check._commit_is_newer(
            "aaaaaaaa", "2026-10-04T00:00:00Z", "bbbbbbbb", "2026-12-01T00:00:00Z"))
        self.assertTrue(check._commit_is_newer(
            "aaaaaaaa", None, "bbbbbbbb", "2026-12-01T00:00:00Z"))

    def test_429_waits_and_retries_once(self):
        hits = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                hits.append(self.path)
                if len(hits) == 1:
                    self.send_response(429)
                    self.send_header("Retry-After", "0")
                    self.end_headers()
                    self.wfile.write(b"wait")
                else:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"ok")

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            client = check.Http(retries=1, max_retry_wait=1)
            result = client.request("GET", f"http://127.0.0.1:{server.server_port}/fixture")
        finally:
            server.shutdown()
            server.server_close()
            thread.join(2)
        self.assertEqual(result.status, 200)
        self.assertEqual(result.body, b"ok")
        self.assertEqual(len(hits), 2)

    def test_retry_after_accepts_seconds_and_http_date(self):
        self.assertEqual(check._retry_after_seconds("3"), 3.0)
        now = dt.datetime(2026, 3, 1, 12, 0, 0, tzinfo=dt.timezone.utc)
        self.assertEqual(check._retry_after_seconds("Sun, 01 Mar 2026 12:00:05 GMT", now), 5.0)


if __name__ == "__main__":
    unittest.main()
