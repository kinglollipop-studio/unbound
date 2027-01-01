#!/usr/bin/env python3
"""Stage, verify or undo just the named plugin entry in a private scratch fixture."""
import argparse
from contextlib import closing
import fcntl
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import sys
import tempfile
from urllib.parse import unquote, urlsplit

NOFOLLOW = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC
TOKEN = re.compile(r'"(?:[^"\\\x00-\x1f]|\\.)*"|//[^\r\n]*|/\*[\s\S]*?\*/|[^\s]')
CONFIG = "opencode.jsonc"
AUTHORITY_TABLES = {
    "authority_target", "shares", "used_releases", "used_generations", "release_chunks", "grants",
    "comments", "named_seats", "named_policy_write", "named_cleanup_cursor", "named_comment_events",
    "named_feedback_checkpoint", "named_feedback_claims", "named_feedback_throttle",
}
LEGACY_AUTHORITY_TABLES = AUTHORITY_TABLES | {"paused_recipients"}
LEASE_AUTHORITY_TABLES = LEGACY_AUTHORITY_TABLES | {
    "named_policy_confirmation", "named_removed_addresses", "revoked_named_grants",
}
CURRENT_AUTHORITY_TABLES = LEASE_AUTHORITY_TABLES | {"named_policy_superseded"}
READER_AUTHORITY_TABLES = CURRENT_AUTHORITY_TABLES | {"guest_comment_receipts"}
WRITER_AUTHORITY_TABLES = READER_AUTHORITY_TABLES | {"named_comment_mutations"}


class Refused(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def no_duplicates(pairs):
    data = {}
    for key, value in pairs:
        require(key not in data, "duplicate config key")
        data[key] = value
    return data


def config_array(text):
    # Reuse the public pilot's offset-preserving JSONC sanitization. Never reserialize the config.
    sanitized = list(text)
    previous = None
    for token in TOKEN.finditer(text):
        value = token[0]
        start, end = token.span()
        if value.startswith(("//", "/*")):
            sanitized[start:end] = " " * (end - start)
            continue
        if value in ("]", "}") and previous is not None and previous[0] == ",":
            sanitized[previous.start()] = " "
        previous = token
    clean = "".join(sanitized)
    data = json.loads(clean, object_pairs_hook=no_duplicates)
    require(isinstance(data, dict) and isinstance(data.get("plugins"), list),
            "expected an existing top-level plugins array")
    depth = 0
    for token in TOKEN.finditer(clean):
        value = token[0]
        if depth == 1 and value.startswith('"') and json.loads(value) == "plugins":
            key = re.match(r"\s*:\s*\[", clean[token.end():])
            if key:
                return token.end() + key.end(), data["plugins"]
        if value in ("{", "["):
            depth += 1
        elif value in ("}", "]"):
            depth -= 1
    raise Refused("cannot locate the top-level plugins array")


def own_entry(entries, package):
    hits = []
    for entry in entries:
        pin = entry.get("package") if isinstance(entry, dict) else entry
        if not isinstance(pin, str):
            continue
        url = urlsplit(pin)
        local_path = unquote(url.path)
        if ("opencode-named-links" in pin or local_path.rstrip("/").endswith("/opencode-public-links-plugin/named")
                or (url.scheme == "file" and Path(local_path).resolve() == package)):
            hits.append(entry)
    return hits


def private_regular(info):
    return (stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
            and info.st_nlink == 1 and stat.S_IMODE(info.st_mode) == 0o600)


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def snapshot(fd):
    with os.fdopen(os.open(CONFIG, NOFOLLOW, dir_fd=fd), "rb") as source:
        info = os.fstat(source.fileno())
        require(private_regular(info) and not os.listxattr(source.fileno()), "unsafe fixture config")
        raw = source.read(8 * 1024 * 1024 + 1)
        require(fingerprint(info) == fingerprint(os.fstat(source.fileno())) and len(raw) <= 8 * 1024 * 1024,
                "fixture config changed or exceeds the size limit")
        return raw, info


def replace(root, fd, original, info, updated):
    # The scratch runner serializes cooperating callers, and requires all other writers paused.
    with tempfile.NamedTemporaryFile(prefix=".named-fixture-", dir=root, delete=False) as output:
        name = Path(output.name).name
        try:
            os.fchown(output.fileno(), info.st_uid, info.st_gid)
            output.write(updated)
            output.flush()
            os.fsync(output.fileno())
            current, current_info = snapshot(fd)
            require(current == original and fingerprint(current_info) == fingerprint(info)
                    and os.path.samestat(root.stat(), os.fstat(fd)),
                    "fixture config changed before the save")
            os.replace(name, CONFIG, src_dir_fd=fd, dst_dir_fd=fd)
            os.fsync(fd)
            require(snapshot(fd)[0] == updated, "fixture config changed after the save")
        finally:
            try:
                os.unlink(name, dir_fd=fd)
            except FileNotFoundError:
                pass


def empty_fixture_authority(root):
    path = root / "authority-fixture.sqlite"
    require(os.path.lexists(path) and private_regular(path.lstat()), "named authority is unknown")
    require(not any(os.path.lexists(str(path) + suffix) for suffix in ("-wal", "-shm", "-journal")),
            "named authority has a journal or is not quiescent")
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro&immutable=1", uri=True)) as db:
        objects = set(db.execute("SELECT type,name FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*'"))
        names = {name for kind, name in objects if kind == "table"}
        require(names in (AUTHORITY_TABLES, LEGACY_AUTHORITY_TABLES, LEASE_AUTHORITY_TABLES,
                          CURRENT_AUTHORITY_TABLES, READER_AUTHORITY_TABLES, WRITER_AUTHORITY_TABLES)
                and all(kind in {"table", "index"} for kind, _ in objects), "named authority schema is unknown")
        pins = db.execute("SELECT pinned FROM authority_target LIMIT 2").fetchall()
        require(len(pins) == 1 and isinstance(pins[0][0], str) and bool(pins[0][0]),
                "named authority identity is unknown")
        if db.execute("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='sqlite_sequence'").fetchone():
            sequences = db.execute("SELECT name,seq FROM sqlite_sequence LIMIT 2").fetchall()
            require(sequences in ([], [("named_comment_events", 0)]),
                    "named authority has feedback history; no downgrade")
        for table in sorted(names - {"authority_target"}):
            # Table names are constrained by the allowlist above.
            require(db.execute(f'SELECT 1 FROM "{table}" LIMIT 1').fetchone() is None,
                    "named authority is not empty; no downgrade")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("stage", "verify", "undo"))
    parser.add_argument("--fixture-root", type=Path, required=True)
    parser.add_argument("--package-dir", type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--exclusive-fixture-writer", action="store_true")
    args = parser.parse_args()
    root = args.fixture_root.absolute()
    package = args.package_dir.absolute()
    require(root.is_relative_to("/tmp/opencode") and root != Path("/tmp/opencode")
            and root == root.resolve(strict=True) and package.is_relative_to(root) and package != root
            and package == package.resolve() and 1024 <= args.port <= 65535,
            "fixture requires exact scratch paths and a numeric loopback port")
    require(args.action == "verify" or args.exclusive_fixture_writer, "pause other fixture writers first")
    entry = {"package": package.as_uri(), "options": {
        "namedFile": str(root / "named-link-owner.json"),
        "openCodeOrigin": f"http://127.0.0.1:{args.port}",
    }}
    added = "\n    " + json.dumps(entry)
    fd = os.open(root, NOFOLLOW | os.O_DIRECTORY)
    try:
        info = os.fstat(fd)
        require(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
                and os.path.samestat(root.stat(), info), "fixture root must be private mode 0700")
        fcntl.flock(fd, fcntl.LOCK_SH if args.action == "verify" else fcntl.LOCK_EX)
        raw, info = snapshot(fd)
        text = raw.decode("utf-8")
        start, entries = config_array(text)
        hits = own_entry(entries, package)
        require(not hits or hits == [entry], "named plugin entry is ambiguous or does not match the fixture")
        if args.action != "undo":
            require((package / "named/owner-plugin.mjs").is_file(), "verified extracted package is missing")
        if args.action == "verify":
            require(bool(hits), "named plugin entry is not staged")
        else:
            empty_fixture_authority(root)
            if args.action == "stage" and not hits:
                text = text[:start] + added + ("," if entries else "") + text[start:]
            if args.action == "undo" and hits:
                end = start + len(added)
                require(text[start:end] == added, "staged entry has moved or changed; inspect before undo")
                if text[end:end + 1] == ",":
                    end += 1
                text = text[:start] + text[end:]
            updated = text.encode("utf-8")
            if updated != raw:
                _, revised = config_array(text)
                require(own_entry(revised, package) == ([entry] if args.action == "stage" else []),
                        "generated config failed verification")
                replace(root, fd, raw, info, updated)
    finally:
        os.close(fd)
    print(f"Fixture {args.action}: checked only the named plugin entry; no service was contacted.")


if __name__ == "__main__":
    try:
        main()
    except Refused as error:
        sys.exit(f"Refused: {error}.")
    except (OSError, ValueError, RecursionError, sqlite3.Error):
        sys.exit("Refused or interrupted: scratch settings or named authority could not be verified.")
