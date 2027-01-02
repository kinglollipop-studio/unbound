#!/usr/bin/env python3
"""Read-only update and security check for what Unbound offers in Connections.

The inventory comes from this checkout: the MCP preset catalogue, the stock
plugin catalogue, every bundled package under packages/, and the tools the film
plugins download at install time.  It never installs, updates, signs in or sends
a stored key to a connection.  Hosted MCP checks send only a normal initialize
request and read public OAuth metadata.

Usage:
    python3 scripts/check_connection_updates.py --json report.json
    python3 scripts/check_connection_updates.py --json -  # JSON stdout, summary stderr

Set GITHUB_TOKEN for a higher GitHub API limit (the schedule's token is ideal).
That token is sent only to api.github.com, never to a connection endpoint.
An HTTP 429 waits for Retry-After and retries once, capped at 3600 seconds
(override with UNBOUND_RETRY_MAX_WAIT).
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

USER_AGENT = "unbound-connection-check/1.0 (+https://github.com/kinglollipop-studio/unbound)"
NPM_REGISTRY = "https://registry.npmjs.org/"
OSV_API = "https://api.osv.dev/v1/query"
GITHUB_API = "https://api.github.com"
GHSA_API = "https://api.github.com/advisories"
LAUNCHPAD_API = "https://api.launchpad.net/1.0/ubuntu/+archive/primary"
NPM_LATEST_METADATA_LIMIT = 8_000_000

# The catalogue's own wording says which services offer public tools and which
# sign in outright.  These are the small exceptions where a public endpoint also
# offers an account sign-in, and the public-only endpoints whose wording is
# unusual.  A new preset is classified from its access text below.
OPTIONAL_SIGN_IN = {"aws-docs", "context7", "exa", "huggingface"}
PUBLIC_ONLY = {
    "astro", "cloudflare-docs", "drawio", "langchain-docs", "livekit-docs",
    "microsoft-learn", "mintlify-docs", "openai-docs", "svelte",
}


class LookupError(RuntimeError):
    """A required remote lookup failed; the check must say so."""


@dataclass
class Response:
    status: int
    headers: dict[str, str]
    body: bytes
    url: str


def _retry_after_seconds(value: str | None, now: dt.datetime | None = None) -> float:
    """Read a Retry-After header (seconds or HTTP date), clamped to a non-negative wait."""
    if not value:
        return 1.0
    value = value.strip()
    try:
        return max(0.0, float(value))
    except ValueError:
        pass
    try:
        when = dt.datetime.strptime(value, "%a, %d %b %Y %H:%M:%S %Z").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        try:
            from email.utils import parsedate_to_datetime
            when = parsedate_to_datetime(value)
            if when.tzinfo is None:
                when = when.replace(tzinfo=dt.timezone.utc)
        except (TypeError, ValueError, OverflowError):
            return 1.0
    return max(0.0, (when - (now or dt.datetime.now(dt.timezone.utc))).total_seconds())


class Http:
    """Small urllib client.  It never attaches stored credentials by itself."""

    def __init__(self, timeout: float = 20.0, retries: int = 1, max_retry_wait: float | None = None):
        self.timeout = timeout
        self.retries = retries
        if max_retry_wait is None:
            try:
                max_retry_wait = float(os.environ.get("UNBOUND_RETRY_MAX_WAIT", "3600"))
            except ValueError:
                max_retry_wait = 3600.0
        self.max_retry_wait = max(0.0, max_retry_wait)

    def request(self, method: str, url: str, headers: dict[str, str] | None = None,
                body: bytes | str | None = None, max_bytes: int = 2_000_000) -> Response:
        if urllib.parse.urlparse(url).scheme not in {"http", "https"}:
            raise LookupError(f"unsupported URL scheme: {url}")
        data = body.encode("utf-8") if isinstance(body, str) else body
        request_headers = {"User-Agent": USER_AGENT}
        request_headers.update(headers or {})
        attempts = max(1, self.retries + 1)
        last_error: Exception | None = None
        for attempt in range(attempts):
            request = urllib.request.Request(url, data=data, headers=request_headers, method=method)
            try:
                with urllib.request.urlopen(request, timeout=self.timeout) as reply:
                    raw = reply.read(max_bytes + 1)
                    if len(raw) > max_bytes:
                        raise LookupError(f"response too large from {url}")
                    return Response(reply.status, {k.lower(): v for k, v in reply.headers.items()}, raw, reply.geturl())
            except urllib.error.HTTPError as error:
                raw = error.read(max_bytes + 1)
                response = Response(error.code, {k.lower(): v for k, v in error.headers.items()}, raw, url)
                # A 429 waits as the server asks (capped) and retries once. 5xx gets one short retry.
                if error.code not in {429, 500, 502, 503, 504} or attempt + 1 == attempts:
                    return response
                last_error = LookupError(f"HTTP {error.code} from {url}")
                if error.code == 429:
                    wait = min(_retry_after_seconds(response.headers.get("retry-after")), self.max_retry_wait)
                else:
                    wait = 1.0
                time.sleep(wait)
                continue
            except (urllib.error.URLError, TimeoutError, OSError) as error:
                last_error = LookupError(f"network error from {url}: {error}")
                if attempt + 1 == attempts:
                    raise LookupError(f"network error from {url}: {error}") from error
            time.sleep(1.0)
        raise last_error or LookupError(f"no answer from {url}")


def json_response(data: Any, status: int = 200) -> Response:
    return Response(status, {"content-type": "application/json"}, json.dumps(data).encode("utf-8"), "")


class GitHub:
    """GitHub REST access.  Tokens stay on api.github.com and are optional."""

    def __init__(self, http: Http, token: str | None = None):
        self.http = http
        self.token = token if token is not None else os.environ.get("GITHUB_TOKEN") or None

    def _headers(self) -> dict[str, str]:
        headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        return headers

    def get_json(self, path_or_url: str, allow_404: bool = False) -> Any:
        url = path_or_url if path_or_url.startswith("https://") else GITHUB_API + path_or_url
        response = self.http.request("GET", url, headers=self._headers())
        if response.status == 404 and allow_404:
            return None
        if response.status == 403 and response.headers.get("x-ratelimit-remaining") == "0":
            raise LookupError("GitHub API rate limit reached (set GITHUB_TOKEN for a larger limit)")
        if not 200 <= response.status < 300:
            detail = ""
            try:
                detail = str(json.loads(response.body.decode("utf-8")).get("message") or "")
            except (UnicodeDecodeError, json.JSONDecodeError, AttributeError):
                pass
            suffix = f": {detail[:180]}" if detail else ""
            raise LookupError(f"GitHub API returned HTTP {response.status} for {urllib.parse.urlparse(url).path}{suffix}")
        try:
            return json.loads(response.body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise LookupError(f"GitHub API returned unreadable JSON for {urllib.parse.urlparse(url).path}") from error


# ---------------------------------------------------------------------------
# Versions and advisory shaping


def parse_version(value: str | None) -> tuple[tuple[int, ...], tuple[Any, ...], bool] | None:
    """Parse enough semver/date version syntax for update comparison."""
    if value is None:
        return None
    text = str(value).strip()
    text = re.sub(r"^[vV]", "", text).split("+", 1)[0]
    pre = ""
    if "-" in text:
        text, pre = text.split("-", 1)
    pieces = re.split(r"[._]", text)
    numbers: list[int] = []
    for piece in pieces:
        if not re.fullmatch(r"\d+", piece):
            return None
        numbers.append(int(piece))
    while len(numbers) < 3:
        numbers.append(0)
    prerelease: list[Any] = []
    for part in pre.split(".") if pre else []:
        prerelease.append((0, int(part)) if part.isdigit() else (1, part))
    return tuple(numbers), tuple(prerelease), not pre


def compare_versions(left: str | None, right: str | None) -> int | None:
    a = parse_version(left)
    b = parse_version(right)
    if a is None or b is None:
        return None
    if a[0] != b[0]:
        return 1 if a[0] > b[0] else -1
    # A release is newer than a prerelease with the same core version.
    if a[2] != b[2]:
        return 1 if a[2] else -1
    if a[1] == b[1]:
        return 0
    return 1 if a[1] > b[1] else -1


def choose_fixed_version(fixed: list[str], pinned: str) -> str | None:
    candidates: list[str] = []
    for item in fixed:
        for part in re.split(r"[,\s]+", item or ""):
            part = part.strip()
            if not part or part.lower() == "none":
                continue
            if compare_versions(part, pinned) == 1:
                candidates.append(part)
    if not candidates:
        return None
    best = candidates[0]
    for candidate in candidates[1:]:
        if compare_versions(candidate, best) == -1:
            best = candidate
    return best


def version_in_range(version: str | None, expression: str | None) -> bool:
    """Evaluate the simple comparator ranges used by GitHub advisories."""
    if not version or not expression:
        return False
    for alternative in str(expression).split("||"):
        checks = [part.strip() for part in alternative.split(",") if part.strip()]
        if not checks:
            continue
        okay = True
        for check in checks:
            match = re.match(r"^(<=|>=|<|>|=)?\s*(.+)$", check)
            if not match:
                okay = False
                break
            op, bound = match.group(1) or "=", match.group(2).strip()
            if bound in {"*", "x", "X"}:
                continue
            # Drop npm range prefixes that do not change the comparator here.
            bound = re.sub(r"^[vV]", "", bound)
            comparison = compare_versions(version, bound)
            if comparison is None:
                okay = False
                break
            if (op == "=" and comparison != 0) or (op == "<" and comparison >= 0) or \
               (op == "<=" and comparison > 0) or (op == ">" and comparison <= 0) or \
               (op == ">=" and comparison < 0):
                okay = False
                break
        if okay:
            return True
    return False


def _summary(text: Any) -> str:
    first = str(text or "").strip().splitlines()[0] if text else ""
    return first[:240]


def _severity(value: Any) -> str:
    return str(value or "unknown").lower()


def advisory_from_osv(vulnerability: dict[str, Any], package_name: str | None = None) -> dict[str, Any]:
    fixed: list[str] = []
    for affected in vulnerability.get("affected") or []:
        package = affected.get("package") or {}
        if package_name and str(package.get("name", "")).lower() != package_name.lower():
            continue
        for version_range in affected.get("ranges") or []:
            for event in version_range.get("events") or []:
                if event.get("fixed"):
                    fixed.append(str(event["fixed"]))
    aliases = [str(alias) for alias in (vulnerability.get("aliases") or [])]
    id_value = str(vulnerability.get("id") or "")
    ghsa = id_value if id_value.startswith("GHSA-") else next((a for a in aliases if a.startswith("GHSA-")), None)
    key = ghsa or next((a for a in aliases if a.startswith("CVE-")), None) or id_value
    database_severity = (vulnerability.get("database_specific") or {}).get("severity")
    return {
        "key": key,
        "id": id_value,
        "ghsa": ghsa,
        "aliases": aliases,
        "summary": _summary(vulnerability.get("summary") or vulnerability.get("details")),
        "severity": _severity(database_severity),
        "url": f"https://github.com/advisories/{ghsa}" if ghsa else f"https://osv.dev/vulnerability/{id_value}",
        "sources": ["OSV"],
        "fixed": fixed,
    }


def advisory_from_ghsa(advisory: dict[str, Any], package_name: str | None = None,
                       require_package: bool = True) -> dict[str, Any] | None:
    fixed: list[str] = []
    matched = False
    for vulnerability in advisory.get("vulnerabilities") or []:
        package = vulnerability.get("package") or {}
        name = str(package.get("name", ""))
        if package_name and name.lower() != package_name.lower():
            continue
        if require_package and not name:
            continue
        matched = True
        patched = vulnerability.get("first_patched_version") or vulnerability.get("patched_versions")
        if isinstance(patched, str):
            fixed.extend(part for part in re.split(r"[,\s]+", patched) if part)
    if package_name and not matched:
        return None
    ghsa = advisory.get("ghsa_id")
    aliases = [alias for alias in (advisory.get("identifiers") or []) if isinstance(alias, dict) and alias.get("value")]
    alias_values = [str(item["value"]) for item in aliases if str(item.get("value")) != ghsa]
    cve = advisory.get("cve_id")
    if cve and cve not in alias_values:
        alias_values.append(cve)
    return {
        "key": ghsa or cve or advisory.get("url"),
        "id": ghsa,
        "ghsa": ghsa,
        "aliases": alias_values,
        "summary": _summary(advisory.get("summary")),
        "severity": _severity(advisory.get("severity")),
        "url": advisory.get("html_url") or (f"https://github.com/advisories/{ghsa}" if ghsa else ""),
        "sources": ["GHSA"],
        "fixed": fixed,
    }


def merge_advisories(records: list[dict[str, Any]], pinned: str) -> list[dict[str, Any]]:
    merged: dict[str, dict[str, Any]] = {}
    for record in records:
        key = record.get("key") or record.get("id")
        if not key:
            continue
        current = merged.get(key)
        if current is None:
            merged[key] = {
                "id": record.get("ghsa") or record.get("id") or key,
                "aliases": set(record.get("aliases") or []),
                "summary": record.get("summary", ""),
                "severity": record.get("severity", "unknown"),
                "url": record.get("url", ""),
                "sources": set(record.get("sources") or []),
                "fixed": list(record.get("fixed") or []),
            }
        else:
            current["aliases"].update(record.get("aliases") or [])
            current["sources"].update(record.get("sources") or [])
            current["fixed"].extend(record.get("fixed") or [])
            if not current["summary"] and record.get("summary"):
                current["summary"] = record["summary"]
            if current["severity"] == "unknown" and record.get("severity", "unknown") != "unknown":
                current["severity"] = record["severity"]
            if "GHSA" in (record.get("sources") or []) and record.get("url"):
                current["url"] = record["url"]
    output: list[dict[str, Any]] = []
    for record in merged.values():
        fixed = choose_fixed_version(record["fixed"], pinned)
        output.append({
            "id": record["id"],
            "aliases": sorted(a for a in record["aliases"] if a),
            "summary": record["summary"],
            "severity": record["severity"],
            "url": record["url"],
            "sources": sorted(record["sources"]),
            "fixed_in": fixed,
            "fix_available": fixed is not None,
        })
    output.sort(key=lambda item: (item["sources"] == [], item["id"]))
    return output


# ---------------------------------------------------------------------------
# Cached advisory lookups


class CheckContext:
    def __init__(self, http: Http, github: GitHub):
        self.http = http
        self.github = github
        self.osv_cache: dict[tuple[Any, ...], tuple[list[dict[str, Any]], list[str]]] = {}
        self.npm_security_cache: dict[tuple[str, str], tuple[list[dict[str, Any]], list[str]]] = {}
        self.npm_doc_cache: dict[str, tuple[dict[str, Any] | None, str | None]] = {}
        self.ghsa_repo_cache: dict[str, tuple[list[dict[str, Any]] | None, str | None]] = {}
        self.ghsa_npm_cache: dict[tuple[str, str], tuple[list[dict[str, Any]] | None, str | None]] = {}
        self.commit_cache: dict[str, Any] = {}

    def osv(self, package: dict[str, str] | None = None, version: str | None = None,
            commit: str | None = None) -> tuple[list[dict[str, Any]], list[str]]:
        body: dict[str, Any] = {}
        if commit:
            body["commit"] = commit
        else:
            body["package"] = package
            body["version"] = version
        key = ("commit", commit) if commit else ("package", package.get("ecosystem"), package.get("name"), version)
        if key in self.osv_cache:
            return self.osv_cache[key]
        try:
            response = self.http.request("POST", OSV_API, headers={"Content-Type": "application/json"},
                                         body=json.dumps(body), max_bytes=4_000_000)
            if response.status != 200:
                raise LookupError(f"OSV returned HTTP {response.status}")
            data = json.loads(response.body.decode("utf-8"))
            records = []
            for vulnerability in data.get("vulns") or []:
                records.append(advisory_from_osv(vulnerability, package.get("name") if package else None))
            result = (records, [])
        except (LookupError, UnicodeDecodeError, json.JSONDecodeError) as error:
            result = ([], [f"OSV: {error}"])
        self.osv_cache[key] = result
        return result

    def npm_document(self, name: str) -> tuple[dict[str, Any] | None, str | None]:
        if name in self.npm_doc_cache:
            return self.npm_doc_cache[name]
        url = NPM_REGISTRY + urllib.parse.quote(name, safe="@")
        try:
            response = self.http.request("GET", url, max_bytes=NPM_LATEST_METADATA_LIMIT)
            if response.status != 200:
                raise LookupError(f"npm registry returned HTTP {response.status}")
            data = json.loads(response.body.decode("utf-8"))
            if not isinstance(data, dict):
                raise LookupError("npm registry returned an unexpected document")
            result = (data, None)
        except (LookupError, UnicodeDecodeError, json.JSONDecodeError) as error:
            result = (None, f"npm registry: {error}")
        self.npm_doc_cache[name] = result
        return result

    def npm_latest(self, name: str) -> tuple[str | None, str | None]:
        url = NPM_REGISTRY + urllib.parse.quote(name, safe="@") + "/latest"
        try:
            response = self.http.request("GET", url, max_bytes=1_000_000)
            if response.status != 200:
                raise LookupError(f"npm registry returned HTTP {response.status}")
            data = json.loads(response.body.decode("utf-8"))
            version = data.get("version") if isinstance(data, dict) else None
            if not isinstance(version, str) or not version:
                raise LookupError("npm registry latest manifest has no version")
            return version, None
        except (LookupError, UnicodeDecodeError, json.JSONDecodeError) as error:
            return None, f"npm registry: {error}"

    def ghsa_npm(self, name: str, version: str, ecosystem: str = "npm") -> tuple[list[dict[str, Any]] | None, str | None]:
        key = (ecosystem, f"{name}@{version}")
        if key in self.ghsa_npm_cache:
            return self.ghsa_npm_cache[key]
        query = urllib.parse.urlencode({"ecosystem": ecosystem, "affects": f"{name}@{version}", "per_page": 100})
        try:
            data = self.github.get_json(f"{GHSA_API}?{query}")
            if not isinstance(data, list):
                raise LookupError("GitHub advisory API returned an unexpected document")
            records = []
            for advisory in data:
                if advisory.get("withdrawn_at"):
                    continue
                record = advisory_from_ghsa(advisory, name)
                if record:
                    records.append(record)
            result = (records, None)
        except (LookupError, json.JSONDecodeError) as error:
            result = (None, f"GHSA: {error}")
        self.ghsa_npm_cache[key] = result
        return result

    def ghsa_repo(self, repo: str) -> tuple[list[dict[str, Any]] | None, str | None]:
        if repo in self.ghsa_repo_cache:
            return self.ghsa_repo_cache[repo]
        try:
            data = self.github.get_json(f"/repos/{repo}/security-advisories?per_page=100")
            if not isinstance(data, list):
                raise LookupError("GitHub repository advisories returned an unexpected document")
            result = (data, None)
        except (LookupError, json.JSONDecodeError) as error:
            result = (None, f"GHSA repository advisories: {error}")
        self.ghsa_repo_cache[repo] = result
        return result

    def npm_security(self, name: str, version: str) -> tuple[list[dict[str, Any]], list[str]]:
        key = (name.lower(), version)
        if key in self.npm_security_cache:
            return self.npm_security_cache[key]
        osv_records, osv_errors = self.osv({"ecosystem": "npm", "name": name}, version)
        ghsa_records, ghsa_error = self.ghsa_npm(name, version)
        errors = list(osv_errors) + ([ghsa_error] if ghsa_error else [])
        records = osv_records + (ghsa_records or [])
        result = (merge_advisories(records, version), errors)
        self.npm_security_cache[key] = result
        return result


# ---------------------------------------------------------------------------
# Reading the public repository


def _read_json(path: Path, default: Any = None) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return default


def _swift_string(expression: str) -> str | None:
    expression = expression.strip()
    if expression == "nil":
        return None
    if len(expression) >= 2 and expression[0] == '"' and expression[-1] == '"':
        try:
            return json.loads(expression)
        except json.JSONDecodeError:
            return expression[1:-1]
    return None


def _split_swift_arguments(text: str) -> list[str]:
    arguments: list[str] = []
    start = 0
    depth = 0
    in_string = False
    escaped = False
    for index, character in enumerate(text):
        if in_string:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                in_string = False
            continue
        if character == '"':
            in_string = True
        elif character in "([{":
            depth += 1
        elif character in ")]}":
            depth -= 1
        elif character == "," and depth == 0:
            arguments.append(text[start:index].strip())
            start = index + 1
    tail = text[start:].strip()
    if tail:
        arguments.append(tail)
    return arguments


def _swift_init_calls(source: str) -> list[list[str]]:
    calls: list[list[str]] = []
    for match in re.finditer(r"\.init\(", source):
        start = match.end()
        depth = 1
        in_string = False
        escaped = False
        index = start
        while index < len(source) and depth:
            character = source[index]
            if in_string:
                if escaped:
                    escaped = False
                elif character == "\\":
                    escaped = True
                elif character == '"':
                    in_string = False
            elif character == '"':
                in_string = True
            elif character == "(":
                depth += 1
            elif character == ")":
                depth -= 1
            index += 1
        if depth:
            break
        calls.append(_split_swift_arguments(source[start:index - 1]))
    return calls


def _expected_sign_in(preset_id: str, access: str) -> str:
    if preset_id in PUBLIC_ONLY:
        return "public"
    if preset_id in OPTIONAL_SIGN_IN:
        return "optional"
    lowered = access.lower()
    if "sign in" in lowered or "sign-in" in lowered or "signing in" in lowered or "authorize" in lowered:
        return "required"
    if "public" in lowered or "does not require" in lowered or "no " in lowered and "sign-in" in lowered:
        return "public"
    return "required"


def parse_mcp_presets(repo: Path) -> list[dict[str, Any]]:
    path = repo / "apple/OpenCodeKit/Sources/OpenCodeKit/OpenCodeMCPPreset.swift"
    try:
        source = path.read_text(encoding="utf-8")
    except OSError:
        return []
    block_match = re.search(r"private static let publicPresets: \[Self\]\s*=\s*\[(.*?)\n\s*\]", source, re.S)
    block = block_match.group(1) if block_match else source
    items: list[dict[str, Any]] = []
    seen: set[str] = set()
    for arguments in _swift_init_calls(block):
        positional: list[str] = []
        named: dict[str, str] = {}
        for argument in arguments:
            match = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$", argument, re.S)
            if match:
                named[match.group(1)] = match.group(2)
            else:
                positional.append(argument)
        if len(positional) < 5:
            continue
        preset_id = _swift_string(positional[0])
        address = _swift_string(positional[4])
        if not preset_id or not address or not address.startswith(("http://", "https://")):
            continue
        title = _swift_string(positional[1]) or preset_id
        access = _swift_string(named.get("access", "")) or ""
        seen.add(preset_id)
        items.append({
            "id": f"mcp.{preset_id}", "title": title, "kind": "connection", "subkind": "mcp",
            "pinned": "hosted", "source": address, "address": address, "preset_id": preset_id,
            "requires_address": False, "expected_sign_in": _expected_sign_in(preset_id, access),
        })
    if "recap" not in seen:
        placeholder = re.search(r'recapPlaceholderAddress\s*=\s*"([^"]+)"', source)
        if placeholder:
            items.append({
                "id": "mcp.recap", "title": "Recap", "kind": "connection", "subkind": "mcp",
                "pinned": "user-supplied", "source": placeholder.group(1), "address": placeholder.group(1),
                "preset_id": "recap", "requires_address": True, "expected_sign_in": "required",
            })
    return items


def _parse_git_target(target: str, source: str) -> dict[str, Any] | None:
    owner = repo = ref = path = None
    if target.startswith("github:"):
        rest = target[len("github:"):]
        if "::path:" in rest:
            location, path = rest.split("::path:", 1)
        else:
            location = rest
        if "#" in location:
            location, ref = location.split("#", 1)
        pieces = location.split("/", 1)
        if len(pieces) == 2:
            owner, repo = pieces
    elif "git+https://github.com/" in target or target.startswith("https://github.com/"):
        rest = target.split("https://github.com/", 1)[1]
        if "#" in rest:
            rest, ref = rest.split("#", 1)
        rest = rest.removesuffix(".git")
        pieces = rest.split("/", 1)
        if len(pieces) == 2:
            owner, repo = pieces
    if (not owner or not repo) and "github.com/" in source:
        match = re.search(r"github\.com/([^/]+)/([^/#?]+)(?:/tree/([0-9a-fA-F]{7,40})(?:/([^?#]+))?)?", source)
        if match:
            owner, repo = match.group(1), match.group(2).removesuffix(".git")
            ref = ref or match.group(3)
            path = path or match.group(4)
    if not owner or not repo:
        return None
    if path:
        path = urllib.parse.unquote(path).strip("/")
    return {"owner": owner, "repo": repo, "full_repo": f"{owner}/{repo}", "ref": ref, "path": path or ""}


def _parse_npm_target(target: str) -> tuple[str, str] | None:
    if "@" not in target:
        return None
    name, version = target.rsplit("@", 1)
    if not name or not version or "/" in version and not re.match(r"^\d", version):
        return None
    return name, version


def _lock_dependencies(lock_path: Path, root_dir: Path) -> list[dict[str, Any]]:
    data = _read_json(lock_path)
    if not isinstance(data, dict):
        raise LookupError("lock file is not valid JSON")
    entries: list[dict[str, Any]] = []
    packages = data.get("packages")
    if isinstance(packages, dict):
        root = packages.get("") or {}
        direct_names = set()
        for field_name in ("dependencies", "optionalDependencies", "devDependencies"):
            direct_names.update((root.get(field_name) or {}).keys())
        for key, meta in packages.items():
            if not key or not isinstance(meta, dict) or meta.get("link"):
                continue
            if "node_modules/" not in key:
                continue
            name = key.rsplit("node_modules/", 1)[-1]
            version = meta.get("version")
            if not name or not version:
                continue
            entries.append({
                "name": name, "version": str(version),
                "scope": "dev" if meta.get("dev") else ("optional" if meta.get("optional") else "prod"),
                "direct": name in direct_names, "lock": str(lock_path.relative_to(root_dir)),
            })
    elif isinstance(data.get("dependencies"), dict):
        # Lockfile v1 fallback: walk the dependency tree.
        def walk(dependencies: dict[str, Any], direct: bool) -> None:
            for name, meta in dependencies.items():
                if not isinstance(meta, dict) or not meta.get("version"):
                    continue
                entries.append({
                    "name": name, "version": str(meta["version"]),
                    "scope": "dev" if meta.get("dev") else ("optional" if meta.get("optional") else "prod"),
                    "direct": direct, "lock": str(lock_path.relative_to(root_dir)),
                })
                if isinstance(meta.get("dependencies"), dict):
                    walk(meta["dependencies"], False)
        walk(data["dependencies"], True)
    return entries


def _local_package_imports(package_dir: Path, names: set[str]) -> set[str]:
    if not names:
        return set()
    texts: list[str] = []
    for path in package_dir.rglob("*"):
        if not path.is_file() or "node_modules" in path.parts:
            continue
        if path.name in {"package.json", "package-lock.json"} or path.suffix not in {".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".py", ".sh"}:
            continue
        try:
            if path.stat().st_size > 1_000_000:
                continue
            texts.append(path.read_text(encoding="utf-8", errors="ignore"))
        except OSError:
            continue
    joined = "\n".join(texts)
    return {name for name in names if name in joined}


def parse_stock_plugins(repo: Path) -> list[dict[str, Any]]:
    path = repo / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/stock-plugins.json"
    entries = _read_json(path, [])
    if not isinstance(entries, list):
        return []
    local_packages: dict[str, dict[str, Any]] = {}
    for package_json in sorted((repo / "packages").glob("*/package.json")):
        data = _read_json(package_json)
        if isinstance(data, dict) and data.get("name") and data.get("version"):
            local_packages[str(data["name"])] = {
                "name": str(data["name"]), "version": str(data["version"]),
                "dir": package_json.parent, "json": data,
            }
    items: list[dict[str, Any]] = []
    matched_packages: set[str] = set()
    for entry in entries:
        if not isinstance(entry, dict) or not entry.get("id"):
            continue
        target = str(entry.get("target") or "")
        pin = str(entry.get("pin") or entry.get("version") or "")
        title = str(entry.get("title") or entry["id"])
        item: dict[str, Any] = {
            "id": f"plugin.{entry['id']}", "title": title, "kind": "plugin",
            "pinned": pin, "source": str(entry.get("source") or target),
            "catalogue_version": str(entry.get("version") or ""), "parse_errors": [],
        }
        git = _parse_git_target(target, item["source"])
        npm = _parse_npm_target(target) if not target.startswith("github:") and "git+" not in target else None
        if git:
            item.update({
                "subkind": "git", "repo": git["full_repo"], "ref": str(git["ref"] or pin),
                "path": git["path"], "package": None,
                "pinned": str(entry.get("version") or pin),
            })
        elif npm:
            name, version = npm
            local = local_packages.get(name)
            if local is not None:
                matched_packages.add(name)
                locks: list[dict[str, Any]] = []
                lock_errors: list[str] = []
                for lock_path in sorted(local["dir"].rglob("package-lock.json")):
                    relative_parents = lock_path.relative_to(local["dir"]).parts[:-1]
                    if "node_modules" in relative_parents or "install" in relative_parents:
                        continue
                    try:
                        locks.append({"path": str(lock_path.relative_to(repo)), "deps": _lock_dependencies(lock_path, repo)})
                    except LookupError as error:
                        lock_errors.append(f"lock {lock_path.relative_to(repo)}: {error}")
                dep_names = {dep["name"] for lock in locks for dep in lock["deps"]}
                dep_names.update((local["json"].get("dependencies") or {}).keys())
                item.update({
                    "subkind": "bundled", "package": name, "pinned": pin,
                    "local_dir": local["dir"], "local_version": local["version"],
                    "locks": locks, "parse_errors": lock_errors,
                    "imported": _local_package_imports(local["dir"], dep_names),
                    "root_dependencies": set((local["json"].get("dependencies") or {}).keys()),
                })
            else:
                item.update({"subkind": "npm", "package": name, "pinned": pin})
        else:
            item.update({"subkind": "unknown", "package": None,
                         "parse_errors": [f"unrecognised plugin target {target!r}"]})
        items.append(item)

    # Ship all bundled packages, including packages a server installs without a
    # catalogue card.  They are first-party, so main is their newest source.
    for name, local in sorted(local_packages.items()):
        if name in matched_packages:
            continue
        locks: list[dict[str, Any]] = []
        lock_errors: list[str] = []
        for lock_path in sorted(local["dir"].rglob("package-lock.json")):
            relative_parents = lock_path.relative_to(local["dir"]).parts[:-1]
            if "node_modules" in relative_parents or "install" in relative_parents:
                continue
            try:
                locks.append({"path": str(lock_path.relative_to(repo)), "deps": _lock_dependencies(lock_path, repo)})
            except LookupError as error:
                lock_errors.append(f"lock {lock_path.relative_to(repo)}: {error}")
        dep_names = {dep["name"] for lock in locks for dep in lock["deps"]}
        dep_names.update((local["json"].get("dependencies") or {}).keys())
        items.append({
            "id": f"package.{name}", "title": name, "kind": "plugin", "subkind": "bundled",
            "pinned": local["version"], "source": str(local["dir"].relative_to(repo)),
            "package": name, "local_dir": local["dir"], "local_version": local["version"],
            "locks": locks, "parse_errors": lock_errors,
            "imported": _local_package_imports(local["dir"], dep_names),
            "root_dependencies": set((local["json"].get("dependencies") or {}).keys()),
        })
    return items


def _const_string(text: str, name: str) -> str | None:
    match = re.search(rf'\b{re.escape(name)}\s*=\s*"([^"]+)"', text)
    return match.group(1) if match else None


def parse_film_downloads(repo: Path) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    openfilm_dir = repo / "packages/opencode-openfilm-plugin"
    install_manifest = _read_json(openfilm_dir / "install/package.json", {})
    openfilm_version = (install_manifest.get("dependencies") or {}).get("openfilm") if isinstance(install_manifest, dict) else None
    if openfilm_version:
        items.append({
            "id": "film.openfilm", "title": "OpenFilm", "kind": "download", "subkind": "download-npm",
            "pinned": str(openfilm_version), "package": "openfilm",
            "source": "packages/opencode-openfilm-plugin/install/package.json",
            "lock_path": openfilm_dir / "install/package-lock.json",
        })
    for base_name in ("packages/opencode-openfilm-plugin/install.mjs", "packages/opencode-bloodshot-plugin/install.mjs"):
        try:
            text = (repo / base_name).read_text(encoding="utf-8")
        except OSError:
            continue
        if base_name.endswith("opencode-openfilm-plugin/install.mjs"):
            revision = _const_string(text, "PLAYWRIGHT_REVISION")
            if revision:
                match = re.match(r"^(.*?)-(\d+)$", revision)
                browser_name = (match.group(1) if match else revision).replace("_", "-")
                items.append({
                    "id": "film.openfilm-browser", "title": "OpenFilm headless browser",
                    "kind": "download", "subkind": "browser", "pinned": f"{browser_name}-{match.group(2) if match else revision}",
                    "browser_name": browser_name,
                    "revision": match.group(2) if match else revision,
                    "source": base_name,
                })
            continue
        version = _const_string(text, "VERSION")
        source_tag = _const_string(text, "SOURCE_TAG")
        blood_sha = _const_string(text, "BLOOD_SHA")
        blood_url = re.search(r'https://github\.com/anomalyco/blood/releases/download/v([^/"\s]+)/', text)
        blood_version = blood_url.group(1) if blood_url else None
        if version:
            items.append({
                "id": "film.bloodshot", "title": "Bloodshot", "kind": "download", "subkind": "github-release",
                "pinned": version, "tag": f"v{version}", "repo": "anomalyco/bloodshot",
                "commit": source_tag, "source": base_name,
            })
        if blood_version:
            items.append({
                "id": "film.blood", "title": "Blood compiler", "kind": "download", "subkind": "github-release",
                "pinned": blood_version, "tag": f"v{blood_version}", "repo": "anomalyco/blood",
                "commit": blood_sha, "source": base_name,
            })
        ffmpeg_tag = re.search(r'https://github\.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/([^/]+)/', text)
        ffmpeg_dir = _const_string(text, "LINUX_FFMPEG_DIR")
        if ffmpeg_tag and ffmpeg_dir:
            asset = ffmpeg_dir + ".tar.xz"
            asset_suffix = re.search(r"linux64-(?:gpl|lgpl)(?:-shared)?-[\d.]+\.tar\.xz$", asset)
            items.append({
                "id": "film.ffmpeg", "title": "FFmpeg Linux build", "kind": "download", "subkind": "ffmpeg-build",
                "pinned": ffmpeg_tag.group(1), "tag": ffmpeg_tag.group(1), "asset": asset,
                "asset_suffix": asset_suffix.group(0) if asset_suffix else asset,
                "repo": "FFmpeg-Builds/FFmpeg-Builds", "source": base_name,
            })
        wgpu = re.search(r'https://github\.com/gfx-rs/wgpu-native/releases/download/v([^/]+)/', text)
        if wgpu:
            items.append({
                "id": "film.wgpu", "title": "wgpu-native", "kind": "download", "subkind": "github-release",
                "pinned": wgpu.group(1), "tag": f"v{wgpu.group(1)}", "repo": "gfx-rs/wgpu-native",
                "commit": None, "source": base_name,
            })
        seen_ubuntu: set[tuple[str, str]] = set()
        for match in re.finditer(r'https?://archive\.ubuntu\.com/ubuntu/pool/[^"\s]+/([^/"\s]+)_([^_"\s]+)_amd64\.deb', text):
            name, package_version = match.group(1), match.group(2)
            if (name, package_version) in seen_ubuntu:
                continue
            seen_ubuntu.add((name, package_version))
            items.append({
                "id": f"film.ubuntu.{name}", "title": f"{name} (Ubuntu 24.04 amd64)",
                "kind": "download", "subkind": "ubuntu", "pinned": package_version,
                "package": name, "suite": "24.04", "architecture": "amd64", "source": base_name,
            })
    return items


def build_inventory(repo: Path) -> list[dict[str, Any]]:
    return parse_mcp_presets(repo) + parse_stock_plugins(repo) + parse_film_downloads(repo)


# ---------------------------------------------------------------------------
# Hosted MCP checks


def _parse_mcp_result(body: bytes, content_type: str) -> bool:
    text = body.decode("utf-8", errors="replace")
    candidates: list[Any] = []
    if "text/event-stream" in content_type or text.lstrip().startswith(("event:", "data:")):
        for line in text.splitlines():
            if line.startswith("data:"):
                try:
                    candidates.append(json.loads(line[5:].strip()))
                except json.JSONDecodeError:
                    pass
    else:
        try:
            candidates.append(json.loads(text))
        except json.JSONDecodeError:
            pass
    for candidate in candidates:
        if isinstance(candidate, dict) and isinstance(candidate.get("result"), dict):
            return True
    return False


def _resource_metadata_urls(address: str, challenge: str) -> list[str]:
    urls: list[str] = []
    match = re.search(r'resource_metadata\s*=\s*"([^"]+)"', challenge) or re.search(r"resource_metadata\s*=\s*([^,\s]+)", challenge)
    if match:
        urls.append(match.group(1).strip().strip('"'))
    parsed = urllib.parse.urlsplit(address)
    origin = f"{parsed.scheme}://{parsed.netloc}"
    path = parsed.path.rstrip("/")
    if path:
        urls.append(f"{origin}/.well-known/oauth-protected-resource{path}")
    urls.append(f"{origin}/.well-known/oauth-protected-resource")
    deduped: list[str] = []
    for url in urls:
        if url not in deduped:
            deduped.append(url)
    return deduped


def _authorization_metadata_urls(issuer: str) -> list[str]:
    parsed = urllib.parse.urlsplit(issuer)
    origin = f"{parsed.scheme}://{parsed.netloc}"
    path = parsed.path.rstrip("/")
    urls = []
    if path:
        urls.append(f"{origin}/.well-known/oauth-authorization-server{path}")
        urls.append(f"{issuer.rstrip('/')}/.well-known/openid-configuration")
        urls.append(f"{origin}/.well-known/openid-configuration{path}")
    urls.append(f"{issuer.rstrip('/')}/.well-known/oauth-authorization-server")
    urls.append(f"{origin}/.well-known/openid-configuration")
    deduped: list[str] = []
    for url in urls:
        if url not in deduped:
            deduped.append(url)
    return deduped


def _oauth_offer(http: Http, address: str, challenge: str) -> tuple[bool, str | None]:
    resource_meta = None
    for url in _resource_metadata_urls(address, challenge):
        try:
            response = http.request("GET", url, headers={"Accept": "application/json"})
        except LookupError:
            continue
        if response.status != 200:
            continue
        try:
            data = json.loads(response.body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            continue
        if isinstance(data, dict) and isinstance(data.get("authorization_servers"), list) and data["authorization_servers"]:
            resource_meta = data
            break
    if resource_meta is None:
        return False, "no OAuth protected-resource metadata with authorization_servers"
    for issuer in resource_meta["authorization_servers"]:
        if not isinstance(issuer, str) or not issuer.startswith(("http://", "https://")):
            continue
        for url in _authorization_metadata_urls(issuer):
            try:
                response = http.request("GET", url, headers={"Accept": "application/json"})
            except LookupError:
                continue
            if response.status != 200:
                continue
            try:
                data = json.loads(response.body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                continue
            if isinstance(data, dict) and isinstance(data.get("authorization_endpoint"), str) and data["authorization_endpoint"].startswith(("http://", "https://")):
                return True, None
    return False, "authorization server metadata has no authorization_endpoint"


def check_mcp(item: dict[str, Any], http: Http) -> dict[str, Any]:
    result = empty_result(item)
    if item.get("requires_address"):
        result["errors"].append("user-supplied server address; no published endpoint to check")
        result["skipped"] = True
        return result
    address = item["address"]
    body = json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "unbound-connection-check", "version": "1.0"}},
    })
    # Deliberately only these headers: never an Authorization header, cookie or key.
    headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
    try:
        response = http.request("POST", address, headers=headers, body=body, max_bytes=1_000_000)
    except LookupError as error:
        result["errors"].append(f"address did not answer: {error}")
        return result
    if response.status >= 500:
        result["errors"].append(f"address returned HTTP {response.status}")
        return result
    expected = item["expected_sign_in"]
    if expected == "public":
        if response.status in {401, 403}:
            result["errors"].append(f"expected a public endpoint, got HTTP {response.status} (sign-in required)")
        elif response.status != 200 or not _parse_mcp_result(response.body, response.headers.get("content-type", "")):
            result["errors"].append(f"expected a public MCP initialize result, got HTTP {response.status}")
        return result
    challenge = response.headers.get("www-authenticate") or response.headers.get("x-amzn-remapped-www-authenticate", "")
    if response.status == 200:
        if not _parse_mcp_result(response.body, response.headers.get("content-type", "")):
            result["errors"].append("address answered 200 but not with an MCP initialize result")
            return result
        if expected in {"optional", "required"}:
            ok, reason = _oauth_offer(http, address, challenge)
            if not ok:
                result["errors"].append(f"public MCP result works, but sign-in offer is missing: {reason}")
        return result
    if response.status not in {401, 403}:
        result["errors"].append(f"unexpected HTTP {response.status} from MCP initialize")
        return result
    ok, reason = _oauth_offer(http, address, challenge)
    if not ok:
        result["errors"].append(f"sign-in offer is incomplete: {reason}")
    return result


# ---------------------------------------------------------------------------
# Package and download checks


def empty_result(item: dict[str, Any]) -> dict[str, Any]:
    return {
        "item": item, "pinned": item.get("pinned"), "newest": None, "newest_commit": None,
        "age_days": None, "newer": False, "reason": None, "advisories": [], "errors": [],
        "dependency_results": [], "skipped": False, "security_checked": True,
        "dependencies_total": 0, "dependencies_checked": 0,
    }


def _days_since(timestamp: str | None, now: dt.datetime) -> int | None:
    if not timestamp:
        return None
    try:
        when = dt.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    except ValueError:
        return None
    if when.tzinfo is None:
        when = when.replace(tzinfo=dt.timezone.utc)
    return max(0, (now - when).days)


def _commit_is_newer(pinned_sha: str, pinned_date: str | None, latest_sha: str | None, latest_date: str | None) -> bool:
    """Whether the latest commit touching a path is newer than the pinned commit."""
    if not latest_sha or latest_sha == pinned_sha:
        return False
    if not pinned_date or not latest_date:
        return True
    try:
        pinned_when = dt.datetime.fromisoformat(pinned_date.replace("Z", "+00:00"))
        latest_when = dt.datetime.fromisoformat(latest_date.replace("Z", "+00:00"))
    except ValueError:
        return True
    return latest_when > pinned_when


def _reach(item: dict[str, Any], dep: dict[str, Any] | None = None) -> dict[str, str]:
    subkind = item.get("subkind")
    if dep is not None:
        if subkind == "bundled":
            if dep["name"] in item.get("imported", set()):
                return {"level": "likely", "why": "direct dependency imported by this package's source"}
            if dep.get("direct") or dep["name"] in item.get("root_dependencies", set()):
                return {"level": "possible", "why": "direct dependency declared by this package; source search did not find an import"}
            return {"level": "unclear", "why": "transitive dependency in the lock file; its call path was not traced"}
        if subkind in {"download-npm", "github-release", "browser", "ubuntu", "ffmpeg-build"}:
            return {"level": "unclear", "why": "dependency of a downloaded tool/runtime; its code was not traced"}
        return {"level": "unclear", "why": "dependency of a third-party package; its code was not inspected"}
    if subkind == "bundled":
        return {"level": "likely", "why": "first-party package runs when installed and enabled"}
    if subkind == "download-npm":
        return {"level": "likely", "why": "OpenFilm's entry package runs whenever the film tool is used"}
    if subkind in {"github-release", "ffmpeg-build", "browser", "ubuntu"}:
        return {"level": "possible", "why": "downloaded tool/runtime; affected code is reached only when that feature runs"}
    if subkind in {"npm", "git"}:
        return {"level": "likely", "why": "third-party plugin runs inside OpenCode when installed and enabled; the affected feature was not inspected"}
    return {"level": "unclear", "why": "usage was not determined"}


def _dep_results(item: dict[str, Any], ctx: CheckContext, result: dict[str, Any]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for lock in item.get("locks") or []:
        for dep in lock["deps"]:
            result["dependencies_total"] += 1
            advisories, errors = ctx.npm_security(dep["name"], dep["version"])
            if not errors:
                result["dependencies_checked"] += 1
            if not advisories and not errors:
                continue
            output.append({
                "dep": dep, "advisories": advisories, "errors": errors,
                "reach": _reach(item, dep),
            })
    return output


def _check_npm_item(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = empty_result(item)
    name, pinned = item["package"], item["pinned"]
    document, error = ctx.npm_document(name)
    if error:
        result["errors"].append(error)
    elif document is not None:
        latest = (document.get("dist-tags") or {}).get("latest")
        if not isinstance(latest, str) or not latest:
            result["errors"].append("npm registry: no latest dist-tag")
        else:
            result["newest"] = latest
            comparison = compare_versions(latest, pinned)
            if comparison is None:
                result["errors"].append(f"npm registry: cannot compare pinned {pinned!r} with latest {latest!r}")
            elif comparison > 0:
                result["newer"] = True
                result["reason"] = "newer npm release"
            times = document.get("time") if isinstance(document.get("time"), dict) else {}
            result["age_days"] = _days_since(times.get(pinned), now)
    advisories, errors = ctx.npm_security(name, pinned)
    result["advisories"] = advisories
    result["errors"].extend(errors)
    return result


def _check_bundled_item(item: dict[str, Any], ctx: CheckContext) -> dict[str, Any]:
    result = empty_result(item)
    pinned = item["pinned"]
    local_version = item.get("local_version")
    if local_version and local_version != pinned:
        result["errors"].append(f"catalogue pin {pinned} differs from packages/ version {local_version}")
    result["newest"] = pinned
    result["errors"].extend(item.get("parse_errors") or [])
    result["dependency_results"] = _dep_results(item, ctx, result)
    return result


def _repo_package_matches(repo: str, package_name: str, manifest_name: str | None = None) -> bool:
    """Match a repository advisory's package without catching unrelated monorepo packages."""
    name = package_name.strip().lower()
    if not name:
        return False
    basename = repo.split("/", 1)[-1].lower()
    if manifest_name:
        manifest = manifest_name.strip().lower()
        return name in {manifest, basename} or name.startswith(basename + " ")
    return name == basename or name.startswith(basename + " ") or name.startswith(basename + "-")


def _check_git_item(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = empty_result(item)
    repo = item["repo"]
    pinned = item["pinned"]
    path = item.get("path") or ""
    pin = item.get("ref") or pinned
    try:
        info = ctx.github.get_json(f"/repos/{repo}")
        default_branch = info.get("default_branch")
        if not default_branch:
            raise LookupError("GitHub repository has no default branch")
    except LookupError as error:
        result["errors"].append(f"latest lookup: {error}")
        return result
    manifest = None
    manifest_path = f"{path}/package.json" if path else "package.json"
    try:
        content = ctx.github.get_json(f"/repos/{repo}/contents/{urllib.parse.quote(manifest_path, safe='/')}?ref={urllib.parse.quote(default_branch)}", allow_404=True)
        if isinstance(content, dict) and content.get("content"):
            manifest = json.loads(base64.b64decode(content["content"]).decode("utf-8"))
    except (LookupError, ValueError, json.JSONDecodeError) as error:
        # A repository can have no package.json; that is not a failed update check.
        manifest = None
    try:
        query = {"sha": default_branch, "per_page": 1}
        if path:
            query["path"] = path
        commits = ctx.github.get_json(f"/repos/{repo}/commits?{urllib.parse.urlencode(query)}")
        if not isinstance(commits, list) or not commits:
            raise LookupError("no commits found at the default branch for this path")
        latest_sha = commits[0].get("sha")
        if not latest_sha:
            raise LookupError("latest commit has no SHA")
        result["newest_commit"] = latest_sha
        result["newest_commit_date"] = ((commits[0].get("commit") or {}).get("committer") or {}).get("date")
    except LookupError as error:
        result["errors"].append(f"latest lookup: {error}")
        latest_sha = None
    # Resolve the pinned commit before judging whether a later path commit exists.
    pinned_date = None
    try:
        pinned_info = ctx.github.get_json(f"/repos/{repo}/commits/{pin}")
        pinned_date = ((pinned_info.get("commit") or {}).get("committer") or {}).get("date")
        result["age_days"] = _days_since(pinned_date, now)
    except LookupError as error:
        if "No commit found" in str(error) or "HTTP 422" in str(error):
            result["errors"].append("pinned commit not found in the repository; the pinned target may not install")
        else:
            result["errors"].append(f"pinned commit date: {error}")
    manifest_version = str(manifest.get("version")) if isinstance(manifest, dict) and manifest.get("version") else None
    manifest_name = str(manifest.get("name")) if isinstance(manifest, dict) and manifest.get("name") else None
    if manifest_version:
        result["newest"] = manifest_version
        comparison = compare_versions(manifest_version, pinned)
        if comparison is None:
            result["errors"].append(f"latest lookup: cannot compare pinned {pinned!r} with default-branch {manifest_version!r}")
        elif comparison > 0:
            result["newer"] = True
            result["reason"] = "newer version at the default branch"
        elif comparison == 0 and _commit_is_newer(pin, pinned_date, latest_sha, result.get("newest_commit_date")):
            result["newer"] = True
            result["reason"] = "newer commit for the pinned version"
    elif latest_sha:
        result["newest"] = latest_sha[:12]
        if _commit_is_newer(pin, pinned_date, latest_sha, result.get("newest_commit_date")):
            result["newer"] = True
            result["reason"] = "newer commit"

    # Security: OSV commit query plus this repository's published GitHub advisories.
    records: list[dict[str, Any]] = []
    osv_records, osv_errors = ctx.osv(commit=pin)
    records.extend(osv_records)
    result["errors"].extend(osv_errors)
    advisories, ghsa_error = ctx.ghsa_repo(repo)
    if ghsa_error:
        result["errors"].append(ghsa_error)
    elif advisories is not None:
        for advisory in advisories:
            if advisory.get("withdrawn_at"):
                continue
            for vulnerability in advisory.get("vulnerabilities") or []:
                package_name = str((vulnerability.get("package") or {}).get("name") or "")
                if not _repo_package_matches(repo, package_name, manifest_name):
                    continue
                version_range = vulnerability.get("vulnerable_version_range")
                if version_range and not version_in_range(pinned, version_range):
                    continue
                record = advisory_from_ghsa(advisory, None, require_package=False)
                if record:
                    records.append(record)
                break
    result["advisories"] = merge_advisories(records, pinned)
    return result


def _check_github_release(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = empty_result(item)
    repo = item["repo"]
    pinned = item["pinned"]
    try:
        release = ctx.github.get_json(f"/repos/{repo}/releases/latest")
        latest_tag = str(release.get("tag_name") or "")
        if not latest_tag:
            raise LookupError("latest release has no tag")
        newest = latest_tag.lstrip("vV")
        result["newest"] = newest
        comparison = compare_versions(newest, pinned)
        if comparison is None:
            result["errors"].append(f"cannot compare pinned {pinned!r} with latest release {newest!r}")
        elif comparison > 0:
            result["newer"] = True
            result["reason"] = "newer GitHub release"
    except LookupError as error:
        result["errors"].append(f"latest release: {error}")
    try:
        pinned_release = ctx.github.get_json(f"/repos/{repo}/releases/tags/{urllib.parse.quote(item.get('tag') or f'v{pinned}')}", allow_404=True)
        if isinstance(pinned_release, dict):
            result["age_days"] = _days_since(pinned_release.get("published_at"), now)
    except LookupError:
        pass
    commit = item.get("commit")
    if not commit:
        try:
            tag_info = ctx.github.get_json(f"/repos/{repo}/commits/{urllib.parse.quote(item.get('tag') or f'v{pinned}')}")
            commit = tag_info.get("sha")
        except LookupError as error:
            result["errors"].append(f"pinned tag: {error}")
    records: list[dict[str, Any]] = []
    if commit:
        osv_records, osv_errors = ctx.osv(commit=commit)
        records.extend(osv_records)
        result["errors"].extend(osv_errors)
    advisories, ghsa_error = ctx.ghsa_repo(repo)
    if ghsa_error:
        result["errors"].append(ghsa_error)
    elif advisories is not None:
        for advisory in advisories:
            if advisory.get("withdrawn_at"):
                continue
            matched = False
            for vulnerability in advisory.get("vulnerabilities") or []:
                package_name = str((vulnerability.get("package") or {}).get("name") or "")
                if not _repo_package_matches(repo, package_name):
                    continue
                version_range = vulnerability.get("vulnerable_version_range")
                if version_range and not version_in_range(pinned, version_range):
                    continue
                record = advisory_from_ghsa(advisory, None, require_package=False)
                if record:
                    records.append(record)
                matched = True
                break
    result["advisories"] = merge_advisories(records, pinned)
    return result


def _check_ffmpeg_build(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = empty_result(item)
    repo = item["repo"]
    try:
        release = ctx.github.get_json(f"/repos/{repo}/releases/latest")
        assets = release.get("assets") or []
        suffix = item.get("asset_suffix") or ""
        matching = [asset for asset in assets if str(asset.get("name") or "").endswith(suffix)]
        if not matching:
            raise LookupError(f"latest release has no asset ending {suffix}")
        asset = matching[0]
        url = str(asset.get("browser_download_url") or "")
        tag_match = re.search(r"/download/([^/]+)/", url)
        newest_tag = tag_match.group(1) if tag_match else str(release.get("tag_name") or "")
        published = asset.get("updated_at") or release.get("published_at")
        result["newest"] = f"latest autobuild {str(published)[:10]}" if newest_tag == "latest" and published else newest_tag
        result["newest_commit_date"] = published
        if newest_tag != item["pinned"]:
            result["newer"] = True
            result["reason"] = "newer FFmpeg autobuild"
    except LookupError as error:
        result["errors"].append(f"latest FFmpeg build: {error}")
    # The pinned build is identified by its release tag; resolve that tag to a
    # commit for the OSV commit lookup and try the repository's advisories.
    commit = None
    try:
        tag_info = ctx.github.get_json(f"/repos/{repo}/commits/{urllib.parse.quote(item['pinned'])}")
        commit = tag_info.get("sha")
    except LookupError as error:
        result["errors"].append(f"pinned tag: {error}")
    records: list[dict[str, Any]] = []
    if commit:
        osv_records, osv_errors = ctx.osv(commit=commit)
        records.extend(osv_records)
        result["errors"].extend(osv_errors)
    advisories, ghsa_error = ctx.ghsa_repo(repo)
    if ghsa_error:
        result["errors"].append(ghsa_error)
    elif advisories is not None:
        for advisory in advisories:
            if advisory.get("withdrawn_at"):
                continue
            for vulnerability in advisory.get("vulnerabilities") or []:
                package_name = str((vulnerability.get("package") or {}).get("name") or "")
                if not _repo_package_matches(repo, package_name) and package_name.lower() != "ffmpeg":
                    continue
                version_range = vulnerability.get("vulnerable_version_range")
                if version_range and not version_in_range(item["pinned"], version_range):
                    continue
                record = advisory_from_ghsa(advisory, None, require_package=False)
                if record:
                    records.append(record)
                break
    result["advisories"] = merge_advisories(records, item["pinned"])
    return result


def _check_ubuntu(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = empty_result(item)
    suite = item["suite"]
    release = "noble" if suite == "24.04" else suite
    params = {
        "ws.op": "getPublishedBinaries", "binary_name": item["package"], "exact_match": "true",
        "status": "Published",
        "distro_arch_series": f"https://api.launchpad.net/1.0/ubuntu/{release}/{item['architecture']}",
    }
    url = LAUNCHPAD_API + "?" + urllib.parse.urlencode(params)
    entries = []
    try:
        response = ctx.http.request("GET", url, max_bytes=2_000_000)
        if response.status != 200:
            raise LookupError(f"Launchpad returned HTTP {response.status}")
        data = json.loads(response.body.decode("utf-8"))
        entries = [entry for entry in data.get("entries") or [] if entry.get("status") == "Published"]
        if not entries:
            raise LookupError("no published binary found in Ubuntu 24.04 amd64")
        entries.sort(key=lambda entry: entry.get("date_published") or "", reverse=True)
        newest = str(entries[0].get("binary_package_version") or "")
        if not newest:
            raise LookupError("Launchpad entry has no version")
        result["newest"] = newest
        if newest != item["pinned"]:
            result["newer"] = True
            result["reason"] = "newer Ubuntu package"
        for entry in entries:
            if str(entry.get("binary_package_version")) == item["pinned"]:
                result["age_days"] = _days_since(entry.get("date_published"), now)
                break
    except (LookupError, UnicodeDecodeError, json.JSONDecodeError) as error:
        result["errors"].append(f"Ubuntu latest: {error}")
    osv_records, osv_errors = ctx.osv({"ecosystem": f"Ubuntu:{suite}:LTS", "name": item["package"]}, item["pinned"])
    result["advisories"] = merge_advisories(osv_records, item["pinned"])
    result["errors"].extend(osv_errors)
    return result


def _check_browser(item: dict[str, Any], ctx: CheckContext) -> dict[str, Any]:
    result = empty_result(item)
    latest, error = ctx.npm_latest("playwright-core")
    if error:
        result["errors"].append(error)
    elif latest:
        result["newest_package"] = latest
        url = f"https://unpkg.com/playwright-core@{urllib.parse.quote(latest)}/browsers.json"
        try:
            response = ctx.http.request("GET", url, max_bytes=1_000_000)
            if response.status != 200:
                raise LookupError(f"unpkg returned HTTP {response.status}")
            browsers = json.loads(response.body.decode("utf-8")).get("browsers") or []
            entry = next((b for b in browsers if b.get("name") == item["browser_name"]), None)
            if not entry or not entry.get("revision"):
                raise LookupError(f"no {item['browser_name']} revision in playwright-core {latest}")
            newest_revision = str(entry["revision"])
            result["newest"] = f"{item['browser_name']}-{newest_revision}"
            if newest_revision != str(item["revision"]):
                result["newer"] = True
                result["reason"] = "newer browser revision pinned by latest playwright-core"
        except (LookupError, UnicodeDecodeError, json.JSONDecodeError) as error:
            result["errors"].append(f"browser latest: {error}")
    # GHSA/OSV index package versions, not Chromium binary revisions.  The
    # playwright-core package advisories are checked under OpenFilm's lock file.
    result["security_checked"] = False
    result["errors"].append("browser binary has no GHSA/OSV revision lookup; playwright-core package advisories are checked under OpenFilm")
    return result


def _check_download_npm(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    result = _check_npm_item(item, ctx, now)
    lock_path = item.get("lock_path")
    if lock_path:
        try:
            deps = _lock_dependencies(lock_path, lock_path.parents[3])
        except LookupError as error:
            result["errors"].append(f"lock {lock_path.name}: {error}")
            deps = []
        dep_results = []
        for dep in deps:
            result["dependencies_total"] += 1
            advisories, errors = ctx.npm_security(dep["name"], dep["version"])
            if not errors:
                result["dependencies_checked"] += 1
            if not advisories and not errors:
                continue
            dep_results.append({"dep": dep, "advisories": advisories, "errors": errors, "reach": _reach(item, dep)})
        result["dependency_results"] = dep_results
    return result


def check_item(item: dict[str, Any], ctx: CheckContext, now: dt.datetime) -> dict[str, Any]:
    if item["kind"] == "connection":
        return check_mcp(item, ctx.http)
    subkind = item.get("subkind")
    if item.get("parse_errors") and subkind == "unknown":
        result = empty_result(item)
        result["errors"].extend(item["parse_errors"])
        return result
    if subkind == "npm":
        return _check_npm_item(item, ctx, now)
    if subkind == "bundled":
        return _check_bundled_item(item, ctx)
    if subkind == "git":
        return _check_git_item(item, ctx, now)
    if subkind == "download-npm":
        return _check_download_npm(item, ctx, now)
    if subkind == "github-release":
        return _check_github_release(item, ctx, now)
    if subkind == "ffmpeg-build":
        return _check_ffmpeg_build(item, ctx, now)
    if subkind == "ubuntu":
        return _check_ubuntu(item, ctx, now)
    if subkind == "browser":
        return _check_browser(item, ctx)
    result = empty_result(item)
    result["errors"].append(f"unknown item kind {subkind!r}")
    return result


# ---------------------------------------------------------------------------
# Report


def run_checks(repo: Path, http: Http | None = None, now: dt.datetime | None = None,
               max_workers: int = 8) -> dict[str, Any]:
    repo = Path(repo)
    http = http or Http()
    now = now or dt.datetime.now(dt.timezone.utc)
    github = GitHub(http)
    ctx = CheckContext(http, github)
    inventory = build_inventory(repo)
    connections = [item for item in inventory if item["kind"] == "connection"]
    others = [item for item in inventory if item["kind"] != "connection"]
    results: list[dict[str, Any]] = []
    if connections:
        workers = max(1, min(max_workers, len(connections)))
        if workers == 1:
            results.extend(check_mcp(item, http) for item in connections)
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                results.extend(pool.map(lambda item: check_mcp(item, http), connections))
    for item in others:
        results.append(check_item(item, ctx, now))
    return build_report(results, now)


def _security_entry(result: dict[str, Any], advisories: list[dict[str, Any]],
                    dep: dict[str, Any] | None = None) -> dict[str, Any]:
    item = result["item"]
    if dep:
        entry_id = f"{item['id']}>{dep['name']}@{dep['version']}"
        title = f"{item['title']} dependency {dep['name']}"
        pinned = dep["version"]
    else:
        entry_id = item["id"]
        title = item["title"]
        pinned = str(result["pinned"])
    reach = result.get("reach") if dep is None else dep.get("reach")
    recommended = None
    for advisory in advisories:
        fixed = advisory.get("fixed_in")
        if fixed and (recommended is None or (compare_versions(fixed, recommended) or 0) > 0):
            recommended = fixed
    return {
        "id": entry_id, "parent": item["id"], "title": title, "kind": item["kind"],
        "pinned": pinned, "newest": result.get("newest"), "fixed_in": recommended,
        "fix_available": any(advisory.get("fix_available") for advisory in advisories),
        "advisories": advisories, "reach": reach or _reach(item, dep),
    }


def build_report(results: list[dict[str, Any]], now: dt.datetime) -> dict[str, Any]:
    security: list[dict[str, Any]] = []
    newer: list[dict[str, Any]] = []
    could_not: list[dict[str, Any]] = []
    inventory: list[dict[str, Any]] = []
    totals = {
        "connections": 0, "plugins": 0, "downloads": 0,
        "dependencies": 0, "checked_dependencies": 0,
    }
    for result in results:
        item = result["item"]
        if item["kind"] == "connection":
            totals["connections"] += 1
        elif item["kind"] == "plugin":
            totals["plugins"] += 1
        else:
            totals["downloads"] += 1
        totals["dependencies"] += int(result.get("dependencies_total", 0))
        totals["checked_dependencies"] += int(result.get("dependencies_checked", 0))
        errors = list(result["errors"])
        if errors:
            could_not.append({
                "id": item["id"], "title": item["title"], "kind": item["kind"],
                "pinned": result.get("pinned"), "reasons": errors,
                "skipped": bool(result.get("skipped")),
            })
        if result["advisories"]:
            entry = _security_entry(result, result["advisories"])
            entry["reach"] = _reach(item)
            security.append(entry)
        elif result["newer"]:
            newer.append({
                "id": item["id"], "title": item["title"], "kind": item["kind"],
                "pinned": result.get("pinned"), "newest": result.get("newest"),
                "newest_commit": result.get("newest_commit"), "age_days": result.get("age_days"),
                "reason": result.get("reason"),
            })
        dependency_problem = False
        for dep_result in result["dependency_results"]:
            dep = dep_result["dep"]
            if dep_result["advisories"]:
                security.append(_security_entry(result, dep_result["advisories"], dep))
                dependency_problem = True
            if dep_result["errors"]:
                dependency_problem = True
                could_not.append({
                    "id": f"{item['id']}>{dep['name']}@{dep['version']}",
                    "parent": item["id"], "title": f"{item['title']} dependency {dep['name']}",
                    "kind": "dependency", "pinned": dep["version"], "reasons": dep_result["errors"],
                })
        inventory.append({
            "id": item["id"], "title": item["title"], "kind": item["kind"], "subkind": item.get("subkind"),
            "pinned": result.get("pinned"), "newest": result.get("newest"),
            "newest_commit": result.get("newest_commit"), "age_days": result.get("age_days"),
            "newer": bool(result.get("newer")), "security_problems": len(result["advisories"]) + sum(len(d["advisories"]) for d in result["dependency_results"]),
            "errors": errors + [e for d in result["dependency_results"] for e in d["errors"]],
            "dependency_problem": dependency_problem,
        })
    totals["security_findings"] = len(security)
    totals["newer_findings"] = len(newer)
    totals["could_not_check"] = len(could_not)
    totals["clean"] = not security and not newer and not could_not
    return {
        "schema": 1,
        "generated_at": now.isoformat().replace("+00:00", "Z"),
        "totals": totals,
        "groups": {
            "security_fix_available": security,
            "newer_version_available": newer,
            "could_not_check": could_not,
        },
        "inventory": inventory,
    }


def render_summary(report: dict[str, Any]) -> str:
    totals = report["totals"]
    groups = report["groups"]
    lines = [f"Unbound connection and plugin update check — {report['generated_at'][:10]}"]
    lines.append(
        f"Checked {totals['connections']} hosted connections, {totals['plugins']} plugins/packages, "
        f"{totals['downloads']} downloaded tools/components, and {totals['dependencies']} locked dependencies."
    )
    lines.append("Read-only: nothing was installed or changed.")
    lines.append("")
    security = groups["security_fix_available"]
    lines.append(f"Security fix available ({len(security)}):")
    if not security:
        lines.append("  none")
    for entry in security:
        problems = []
        for advisory in entry["advisories"]:
            fixed = f"fixed in {advisory['fixed_in']}" if advisory.get("fixed_in") else "no fixed version listed"
            problems.append(f"{advisory['id']} ({advisory['severity']}, {fixed}): {advisory['summary']}")
        lines.append(f"  - {entry['title']} {entry['pinned']}" + (f" → {entry['fixed_in']}" if entry.get("fix_available") else "") + f" [{entry['id']}]")
        for problem in problems:
            lines.append(f"      {problem}")
        reach = entry.get("reach") or {}
        lines.append(f"      our use: {reach.get('level', 'unclear')} — {reach.get('why', 'not determined')}")
    lines.append("")
    newer = groups["newer_version_available"]
    lines.append(f"Newer version available ({len(newer)}):")
    if not newer:
        lines.append("  none")
    for entry in newer:
        newest = entry.get("newest") or "unknown"
        if entry.get("newest_commit") and str(newest) == str(entry.get("pinned")):
            newest = f"{newest} (newer commit {str(entry['newest_commit'])[:12]})"
        age = f", pinned {entry['age_days']} days old" if entry.get("age_days") is not None else ""
        lines.append(f"  - {entry['title']} {entry['pinned']} → {newest}{age} [{entry['id']}]")
    lines.append("")
    could_not = groups["could_not_check"]
    lines.append(f"Could not check ({len(could_not)}):")
    if not could_not:
        lines.append("  none")
    for entry in could_not:
        reason = "; ".join(entry.get("reasons") or ["lookup failed"])
        lines.append(f"  - {entry['title']} [{entry['id']}]: {reason}")
    lines.append("")
    if totals.get("clean"):
        lines.append("All checked items are current and no known advisories affect the pinned versions.")
    elif could_not:
        if security or newer:
            lines.append("Some items need attention, and some checks failed; do not treat everything as current yet.")
        else:
            lines.append("No issues were found in completed checks, but some checks failed; do not treat everything as current yet.")
    else:
        lines.append("Not all items are current; see the groups above. Nothing was changed by this check.")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent,
                        help="public Unbound checkout to read (default: parent of scripts/)")
    parser.add_argument("--json", metavar="PATH", help="write the short JSON report to PATH; '-' writes JSON to stdout")
    parser.add_argument("--inventory-json", metavar="PATH", help="also write the compact per-item inventory")
    args = parser.parse_args(argv)
    if args.repo != Path(__file__).resolve().parent.parent and not args.repo.is_dir():
        parser.error(f"repository not found: {args.repo}")
    report = run_checks(args.repo)
    summary = render_summary(report)
    short = {key: value for key, value in report.items() if key != "inventory"}
    if args.json == "-":
        print(json.dumps(short, indent=2, ensure_ascii=False))
        print(summary, file=sys.stderr)
    else:
        print(summary)
        if args.json:
            Path(args.json).write_text(json.dumps(short, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if args.inventory_json:
        Path(args.inventory_json).write_text(json.dumps(report["inventory"], indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
