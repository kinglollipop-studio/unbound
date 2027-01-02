#!/usr/bin/env python3
"""Render an approved first-party package notice without changing source or archives."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile


HOLDER = "@COPYRIGHT_HOLDER@"
REVIEW = Path("packages/bundled-plugin-licensing.json")
RESOURCES = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources")
CATALOG = RESOURCES / "stock-plugins.json"

# (package, bundled version, checkout version): the reviewed release, not a moving ref.
HISTORICAL_RELEASES = {
    ("fallback", "0.2.16", "0.2.23"): "b6f3c0f710cac7cb2c730b1b7269dc82aa22bf8d",
    ("proactive", "0.7.9", "0.7.10"): "4c262b56575bb1561b11524fa1a077c07ba3f110",
}


def release_blob(root, revision, path):
    result = subprocess.run(
        ["git", "--no-replace-objects", "cat-file", "blob", f"{revision}:{path}"],
        cwd=root, env={**os.environ, "GIT_NO_LAZY_FETCH": "1"}, capture_output=True,
    )
    if result.returncode:
        raise ValueError(f"Missing reviewed release source {revision}:{path}; fetch Git history.")
    return result.stdout


def catalog_entries(data, slug):
    return [entry for entry in json.loads(data) if entry["id"] == f"unbound.{slug}"]


def manifest_identity(manifest):
    return (manifest["name"], manifest["version"], manifest.get("license"))


def verify_historical_bundle(root, revision, source, slug, config, entries, archive, notice):
    def read(path):
        return release_blob(root, revision, path)

    pinned = json.loads(read(REVIEW))
    record = config["packages"][slug]
    if (pinned["copyrightHolder"], pinned["packages"][slug]) != (config["copyrightHolder"], record):
        raise ValueError("The licensing record differs from the pinned release review.")
    if catalog_entries(read(CATALOG), slug) != entries:
        raise ValueError("The stock catalog differs from the pinned release catalog.")

    manifest_bytes = read(source / "package.json")
    manifest = json.loads(manifest_bytes)
    if manifest_identity(manifest) != (f"@unbound/opencode-{slug}", record["version"], record["license"]):
        raise ValueError("The pinned release manifest differs from the reviewed licensing record.")
    files = {name: read(source / name) for name in manifest["files"]}
    files["package.json"] = manifest_bytes
    if files["LICENSE"] != notice.encode("utf-8"):
        raise ValueError("The notice differs from the pinned release license.")
    with tarfile.open(archive, "r:gz") as bundle:
        members = bundle.getmembers()
        expected = {f"package/{name}": data for name, data in files.items()}
        if len(members) != len(expected) or set(bundle.getnames()) != expected.keys():
            raise ValueError("The bundled archive members differ from the pinned release source.")
        for member in members:
            if not member.isfile() or bundle.extractfile(member).read() != expected[member.name]:
                raise ValueError(f"Bundled file {member.name} differs from the pinned release source.")


def render(root, slug):
    if not re.fullmatch(r"[a-z][a-z0-9-]*", slug):
        raise ValueError("Invalid package name.")
    config = json.loads((root / REVIEW).read_text(encoding="utf-8"))
    record = config["packages"][slug]
    license_id = record["license"]
    approval = {"MIT": "existing", "AGPL-3.0-only": "approved"}.get(license_id)
    if approval is None or record["approval"] != approval:
        raise ValueError("The proposed package license awaits approval.")
    holder = config["copyrightHolder"]
    if not isinstance(holder, str) or not holder or holder != holder.strip() or not holder.isprintable() or HOLDER in holder:
        raise ValueError("Supply the confirmed public copyright holder in the licensing record.")
    if record["imports"] != "settled":
        raise ValueError("The package has unresolved imports.")

    source = Path("packages") / f"opencode-{slug}-plugin"
    manifest = json.loads((root / source / "package.json").read_text(encoding="utf-8"))
    name, checkout_version, checkout_license = manifest_identity(manifest)
    version = record["version"]
    revision = HISTORICAL_RELEASES.get((slug, version, checkout_version))
    if (
        name != f"@unbound/opencode-{slug}" or checkout_license != license_id
        or (checkout_version != version and revision is None)
    ):
        raise ValueError("The package manifest differs from the reviewed licensing record.")
    entries = catalog_entries((root / CATALOG).read_text(encoding="utf-8"), slug)
    expected = (version, version, record["bundleSHA256"])
    if len(entries) != 1 or tuple(entries[0].get(key) for key in ("version", "pin", "bundleSHA256")) != expected:
        raise ValueError("The stock catalog differs from the reviewed licensing record.")
    archive = root / RESOURCES / f"unbound-opencode-{slug}-{version}.tgz"
    with archive.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if digest != record["bundleSHA256"]:
        raise ValueError("The bundled archive differs from the reviewed import inventory.")

    forms = root / "deploy/bundled-plugin-licenses"
    template = (forms / ("AGPL.header" if license_id == "AGPL-3.0-only" else "MIT.template")).read_text(encoding="utf-8")
    if template.count(HOLDER) != 1:
        raise ValueError("The package license template must reference the single copyright holder.")
    notice = template.replace(HOLDER, holder)
    if license_id == "AGPL-3.0-only":
        notice += "\n" + (root / "LICENSE").read_text(encoding="utf-8")
    if revision:
        verify_historical_bundle(root, revision, source, slug, config, entries, archive, notice)
    return notice


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("package", help="Bundled plugin slug")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    try:
        notice = render(args.root, args.package)
    except (OSError, KeyError, TypeError, tarfile.TarError, json.JSONDecodeError):
        print("Incomplete bundled plugin licensing inputs.", file=sys.stderr)
        return 1
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1
    sys.stdout.write(notice)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
