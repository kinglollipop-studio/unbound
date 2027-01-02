#!/usr/bin/env python3
"""Update stock plugin pins or packaged archives while retaining shipped identities."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile


ROOT = Path(__file__).resolve().parents[1]
CATALOG = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources/stock-plugins.json")
SHIPPED_BASE = "origin/main"
FIELDS = ("target", "pin", "version")
HISTORY = "previousVersions"
WHATS_NEW = "whatsNew"
BUNDLE_VERSION = r"[0-9]+\.[0-9]+\.[0-9]+(?:[+-][a-zA-Z0-9.-]+)*"


def identity(row):
    result = {key: row[key] for key in FIELDS}
    if any(not isinstance(value, str) or not value.strip() for value in result.values()):
        raise ValueError("target, pin and version must all be nonempty strings")
    return result


def whats_new(value):
    if not isinstance(value, str) or not value.strip() or "\n" in value or "\r" in value:
        raise ValueError("whatsNew must be one nonempty line")
    return value.strip()


def archive_filename(plugin_id, version):
    slug = re.fullmatch(r"unbound\.([a-z][a-z0-9-]*)", plugin_id)
    if not slug or not re.fullmatch(BUNDLE_VERSION, version):
        raise ValueError(f"{plugin_id}: invalid bundled plugin ID or version")
    return f"unbound-opencode-{slug[1]}-{version}.tgz"


def shipped_identity(row):
    result = identity(row)
    if "bundleSHA256" in row:
        version = result["version"]
        digest = row["bundleSHA256"]
        if not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise ValueError(f"{row['id']}: invalid bundle SHA-256")
        result["target"] = f"private-packages/{version}-{digest}/{archive_filename(row['id'], version)}"
    return result


def index_catalog(rows):
    indexed = {}
    current_targets = set()
    for row in rows:
        plugin_id = row["id"]
        current = shipped_identity(row)
        if plugin_id in indexed or row["target"] in current_targets:
            raise ValueError(f"{plugin_id}: duplicate plugin ID or current target")
        if WHATS_NEW in row:
            row[WHATS_NEW] = whats_new(row[WHATS_NEW])
        indexed[plugin_id] = row
        current_targets.add(row["target"])

        history = row.get(HISTORY, [])
        if not isinstance(history, list):
            raise ValueError(f"{plugin_id}: {HISTORY} must be an array")
        for position, previous in enumerate(history):
            if not isinstance(previous, dict) or previous.keys() != current.keys():
                raise ValueError(f"{plugin_id}: history must contain target, pin and version")
            previous = identity(previous)
            if "bundleSHA256" in row:
                version = previous["version"]
                filename = archive_filename(plugin_id, version)
                if not re.fullmatch(rf"private-packages/{re.escape(version)}-[a-f0-9]{{64}}/{re.escape(filename)}",
                                    previous["target"]) or previous["pin"] != version:
                    raise ValueError(f"{plugin_id}: invalid bundled history target {previous['target']}")
            if previous == current or previous in history[:position]:
                raise ValueError(f"{plugin_id}: duplicated or current identity in {HISTORY}: {previous['target']}")
    return indexed


def read_shipped_catalog(root, revision):
    git = ["git", "--no-replace-objects", "-C", str(root), "-c", "protocol.allow=never"]
    try:
        commit = subprocess.check_output(
            [*git, "rev-parse", "--verify", "--end-of-options", revision + "^{commit}"],
            stderr=subprocess.PIPE, text=True,
        ).strip()
        return json.loads(subprocess.check_output([*git, "show", f"{commit}:{CATALOG.as_posix()}"],
                                                   stderr=subprocess.PIPE))
    except subprocess.CalledProcessError as error:
        raise ValueError(f"cannot read the shipped catalogue at {revision!r}; "
                         "use --against with an available shipped revision") from error


def needed_history(current, shipped):
    if shipped is None:
        return []
    candidates = [shipped_identity(shipped), *shipped.get(HISTORY, [])]
    return [entry for entry in candidates if entry != shipped_identity(current)]


def update_catalog(rows, shipped_rows, plugin_id, fields):
    current = index_catalog(rows)
    shipped = index_catalog(shipped_rows)
    if plugin_id not in current:
        raise ValueError(f"{plugin_id}: not in the catalogue")
    row = current[plugin_id]
    if ("bundleSHA256" in row) != ("bundleSHA256" in fields):
        raise ValueError(f"{plugin_id}: use bundle for app archives and pin for external packages")
    row.update(fields)
    active = shipped_identity(row)
    history = needed_history(row, shipped.get(plugin_id))
    for entry in row.get(HISTORY, []):
        if entry != active and entry not in history:
            history.append(entry)
    if history:
        row[HISTORY] = history
    else:
        row.pop(HISTORY, None)
    index_catalog(rows)
    return rows


def check_catalog(rows, shipped_rows):
    current, shipped = index_catalog(rows), index_catalog(shipped_rows)
    omissions = []
    for plugin_id, row in current.items():
        shipped_row = shipped.get(plugin_id)
        for entry in needed_history(row, shipped_row):
            if entry not in row.get(HISTORY, []):
                omissions.append(f"{plugin_id}: missing shipped identity {entry['target']} "
                                 f"(pin {entry['pin']}, version {entry['version']})")
        if (shipped_row is not None and "bundleSHA256" not in row
                and shipped_identity(row) != shipped_identity(shipped_row)
                and not row.get(WHATS_NEW)):
            omissions.append(f"{plugin_id}: missing plain whatsNew sentence for updated pin {row['pin']}")
    if omissions:
        raise ValueError("\n".join(omissions))


def archive_fields(plugin_id, filename, data):
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        manifests = [member for member in archive if member.name == "package/package.json"]
        if len(manifests) != 1 or not manifests[0].isfile():
            raise ValueError(f"{filename}: expected one regular package/package.json")
        with archive.extractfile(manifests[0]) as stream:
            manifest = json.load(stream)
    version = manifest["version"]
    expected = archive_filename(plugin_id, version)
    name = "@unbound/opencode-" + plugin_id.removeprefix("unbound.")
    if filename != expected or manifest["name"] != name:
        raise ValueError(f"{plugin_id}: archive does not match the package name and version")
    return {"target": f"{name}@{version}", "pin": version, "version": version,
            "bundleSHA256": hashlib.sha256(data).hexdigest()}


def catalogue_bytes(rows):
    return (json.dumps(rows, ensure_ascii=False, indent=2) + "\n").encode("utf-8")


def update_bundle_catalog(root, plugin_id, filename, data, against=SHIPPED_BASE):
    """Return the candidate catalogue bytes for a packer without writing files."""
    rows = json.loads((root / CATALOG).read_bytes())
    fields = archive_fields(plugin_id, filename, data)
    return catalogue_bytes(update_catalog(rows, read_shipped_catalog(root, against), plugin_id, fields))


def install_bundle(root, plugin_id, filename, data, *, against=SHIPPED_BASE):
    """Replace the single app resource and preserve the old installed identity."""
    path = root / CATALOG
    previous = index_catalog(json.loads(path.read_bytes()))[plugin_id]
    updated = update_bundle_catalog(root, plugin_id, filename, data, against)
    old = path.with_name(archive_filename(plugin_id, previous["version"]))
    target = path.with_name(filename)
    old_bytes = old.read_bytes() if old.is_file() else None
    if old_bytes is not None and hashlib.sha256(old_bytes).hexdigest() != previous["bundleSHA256"]:
        if old != target or old_bytes != data:
            raise ValueError(f"{old.name}: old archive differs from its catalogue checksum")
    if target.exists() and target != old and target.read_bytes() != data:
        raise ValueError(f"{target.name}: a different archive already exists")
    if not target.exists() or target.read_bytes() != data:
        target.write_bytes(data)
    if updated != path.read_bytes():
        path.write_bytes(updated)
    # Only retire the checked-in app resource identified by the previous
    # catalogue. This never removes archived packages on an OpenCode server.
    if old != target and old_bytes is not None:
        old.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="source checkout (defaults to this script's root)")
    parser.add_argument("--against", default=SHIPPED_BASE,
                        help="Git revision with the shipped catalogue (default: %(default)s)")
    modes = parser.add_subparsers(dest="mode", required=True)
    pin = modes.add_parser("pin", help="replace an external package's current pin and record its shipped predecessor")
    pin.add_argument("plugin_id")
    for field in (*FIELDS, "source"):
        pin.add_argument(f"--{field}", required=True)
    pin.add_argument("--whats-new", required=True, help="one plain sentence describing what is new in this version")
    bundle = modes.add_parser("bundle", help="replace an app resource from a built .tgz and retain its shipped history")
    bundle.add_argument("plugin_id")
    bundle.add_argument("archive", type=Path)
    modes.add_parser("check", help="fail if any retained plugin is missing identities from the shipped catalogue")
    args = parser.parse_args()

    try:
        path = args.root / CATALOG
        if args.mode == "bundle":
            install_bundle(args.root, args.plugin_id, args.archive.name, args.archive.read_bytes(), against=args.against)
            return 0
        else:
            rows = json.loads(path.read_bytes())
            shipped = read_shipped_catalog(args.root, args.against)
            if args.mode == "check":
                check_catalog(rows, shipped)
                return 0
            fields = {key: getattr(args, key) for key in (*FIELDS, "source")}
            fields[WHATS_NEW] = whats_new(args.whats_new)
            output = catalogue_bytes(update_catalog(rows, shipped, args.plugin_id, fields))
        if output != path.read_bytes():
            path.write_bytes(output)
    except (KeyError, OSError, TypeError, ValueError, tarfile.TarError) as error:
        print(f"Stock plugin catalogue: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
