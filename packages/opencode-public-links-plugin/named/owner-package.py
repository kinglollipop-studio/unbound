#!/usr/bin/env python3
"""Assemble or check an exact, private named owner plugin archive without installing it."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile

PLUGIN = "packages/opencode-public-links-plugin/"
OWNER_MODULES = (
    "comment-wire.mjs", "http-boundary.mjs", "named-feedback.mjs", "owner-connection.mjs",
    "owner-plugin.mjs", "pack.mjs", "producer.mjs", "runtime-dom.mjs", "seat-admin.mjs",
    "seat-ledger.mjs", "workspace.mjs",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def git(root, *args):
    return subprocess.check_output(["git", "--no-replace-objects", "-C", str(root), *args], stderr=subprocess.DEVNULL)


def package_files(root, revision):
    require(re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", revision), "use a full Git commit ID")
    require(Path(git(root, "rev-parse", "--show-toplevel").decode().strip()) == root,
            "source tree must be the repository root")
    require(git(root, "cat-file", "-t", revision).strip() == b"commit", "source revision is not a commit")
    named = ["package.json", "package-lock.json", *OWNER_MODULES]
    parent = ["LICENSE-opencode", "guest-comment-write.mjs", "public-owner.mjs", "publish-intent.mjs"]
    entries = git(root, "ls-tree", "-rz", revision, "--",
                  *(PLUGIN + p for p in parent + ["named/" + p for p in named]))
    blobs = {}
    for entry in entries.split(b"\0"):
        if entry:
            meta, path = entry.decode().split("\t", 1)
            mode, kind, oid = meta.split()
            require(mode in ("100644", "100755") and kind == "blob", "source member is not a regular file")
            blobs[path.removeprefix(PLUGIN)] = oid
    required = parent + ["named/" + p for p in named]
    require(set(blobs) == set(required), "an allowlisted owner plugin source member is missing")
    files = {p: git(root, "cat-file", "blob", blobs[p]) for p in required}
    manifest = json.loads(files.pop("named/package.json"))
    lock = files.pop("named/package-lock.json")
    root_lock = json.loads(lock)["packages"][""]
    require(set(manifest) <= {"name", "version", "private", "type", "exports", "dependencies", "description", "license"}
            and {"name", "version", "private", "type", "exports", "dependencies"} <= set(manifest)
            and manifest["name"] == "@unbound/opencode-named-links"
            and manifest["private"] is True and manifest["type"] == "module"
            and manifest.get("license", "AGPL-3.0-only") == "AGPL-3.0-only"
            and manifest["exports"] == {".": "./owner-plugin.mjs", "./server": "./owner-plugin.mjs"}
            and all(root_lock.get(k) == manifest[k] for k in ("name", "version", "dependencies")),
            "unexpected named manifest, exports, or lock root")
    manifest["exports"] = {k: "./named/owner-plugin.mjs" for k in manifest["exports"]}
    files["package.json"] = (json.dumps(manifest, indent=2) + "\n").encode()
    files["package-lock.json"] = lock
    return manifest, files


def archive_bytes(files):
    result = io.BytesIO()
    with gzip.GzipFile(fileobj=result, mode="wb", filename="", mtime=0) as zipped:
        with tarfile.open(fileobj=zipped, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            for path, data in sorted(files.items()):
                member = tarfile.TarInfo("package/" + path)
                member.size = len(data)
                tar.addfile(member, io.BytesIO(data))
    return result.getvalue()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("build", "verify"))
    parser.add_argument("--source-tree", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--archive", type=Path, required=True)
    parser.add_argument("--installed-dir", type=Path, help="also check the extracted source files (verify only)")
    args = parser.parse_args()
    require(not args.installed_dir or args.action == "verify", "--installed-dir requires verify")
    manifest, files = package_files(args.source_tree.resolve(strict=True), args.revision)
    expected = archive_bytes(files)
    if args.action == "build":
        fd = os.open(args.archive, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as output:
            output.write(expected)
    else:
        with args.archive.open("rb") as source:
            require(source.read(len(expected) + 1) == expected, "archive differs from the exact source")
        if args.installed_dir:
            package = args.installed_dir.absolute()
            require(package.resolve(strict=True) == package, "unsafe extracted package path")
            for path, data in files.items():
                member = package / path
                require(member.resolve(strict=True) == member and member.is_file() and member.read_bytes() == data,
                        "extracted source differs from the exact archive")
    print(json.dumps({"sourceCommit": args.revision, "name": manifest["name"], "version": manifest["version"],
                      "sha256": sha(expected), "files": {p: sha(b) for p, b in files.items()}},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        sys.exit("Refused: exact source, archive, or extracted package did not validate; no package was installed.")
