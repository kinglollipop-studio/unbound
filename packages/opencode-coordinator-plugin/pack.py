#!/usr/bin/env python3
"""Build the general coordinator package for new users. The same sources always give the same bytes."""
import argparse
import gzip
import hashlib
import io
import json
import re
import runpy
import subprocess
import tarfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SHARED = HERE.parent / "unbound-role-selector"
# This is the older app bundle, not the current standalone Role Selector.
SHARED_RELEASE = "4c262b56575bb1561b11524fa1a077c07ba3f110"
SHARED_DIGEST = "37a22cf7bce40bbf6d2571ee574b8bc5ff57756f3e7dbfdd398796951fbfca77"
SHARED_SNAPSHOT = ROOT / "bundled-sources/opencode-coordinator-plugin-0.1.3/role-selector"
OWN = ("README.md", "index.mjs", "package.json")
# Code only. The other package's texts belong to its owner.
CODE = ("alerts.mjs", "amend.mjs", "approvals.mjs", "base.mjs", "command.sh", "compaction.mjs", "finish.mjs", "ledger.mjs",
        "listen.mjs", "memory.mjs", "news.mjs", "notes.mjs", "pictures.mjs", "places.mjs", "plan.mjs", "plugin.mjs",
        "projects.mjs", "reactions.mjs", "replies.mjs", "repositories.mjs", "senders.mjs", "task-settlement.mjs",
        "updates.mjs", "view.mjs")
# A file next to this one that the code imports or opens. A missing one can fail without a word, so it stops the build.
NEARBY = re.compile(r'"\./([^"]+)"')
APP = HERE.parents[1] / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
# Catch personal paths and network addresses before packaging.
PRIVATE = re.compile(r"(/Users/|/home/|/(?:srv|Volumes)/|\.ts\.net\b|https?://(?:10\.|192\.168\.))", re.IGNORECASE)


def released_role_files():
    """Read the old bundle's exact code from Git or a reviewed source export."""
    result = {}
    digest = hashlib.sha256()
    try:
        for name in sorted(CODE):
            if SHARED_SNAPSHOT.is_dir():
                data = (SHARED_SNAPSHOT / name).read_bytes()
            else:
                data = subprocess.run(
                    ["git", "--no-replace-objects", "-C", str(ROOT), "-c", "protocol.allow=never",
                     "cat-file", "blob", f"{SHARED_RELEASE}:packages/unbound-role-selector/{name}"],
                    check=True, capture_output=True,
                ).stdout
            digest.update(name.encode("utf-8") + b"\0" + hashlib.sha256(data).digest())
            result[name] = data
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit("The pinned Coordinator 0.1.3 source is missing.") from error
    if digest.hexdigest() != SHARED_DIGEST:
        raise SystemExit("The pinned Coordinator 0.1.3 source has changed.")
    return result


def files():
    found = {name: (HERE / name).read_bytes() for name in OWN} | released_role_files()
    for name, data in found.items():
        general(name, data)
        if missing := set(NEARBY.findall(data.decode())) - found.keys() if name.endswith(".mjs") else set():
            raise SystemExit(f"{name} needs {', '.join(sorted(missing))}, which CODE doesn't list.")
    # The license carries the approved public holder, not a runtime setting.
    found["LICENSE"] = (HERE / "LICENSE").read_bytes()
    return dict(sorted(found.items()))


def general(name, data):
    if match := PRIVATE.search(data.decode()):
        raise SystemExit(f"{name} mentions {match.group()!r}, which belongs to one owner's setup.")
    return data


def pack():
    packed = io.BytesIO()
    with gzip.GzipFile(filename="", fileobj=packed, mode="wb", mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in files().items():
                info = tarfile.TarInfo("package/" + name)
                info.size, info.mode = len(data), 0o644
                archive.addfile(info, io.BytesIO(data))
    return packed.getvalue()


def archive_name():
    return f"unbound-opencode-coordinator-{json.loads((HERE / 'package.json').read_text())['version']}.tgz"


def app_files(against=None):
    """What the Mac app gives a new workspace from this repository, by resource name."""
    archive = pack()
    filename = archive_name()
    catalogue = runpy.run_path(str(ROOT / "scripts/update_stock_plugins.py"))
    options = {"against": against} if against is not None else {}
    return {filename: archive, "stock-plugins.json": catalogue["update_bundle_catalog"](
        ROOT, "unbound.coordinator", filename, archive, **options,
    )}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--output", type=Path, help="A new file, or a folder to put the archive in")
    action.add_argument("--app", action="store_true", help="Update the Mac app's archive and catalogue")
    action.add_argument("--check", action="store_true", help="Fail if one of the app's copies is out of date")
    parser.add_argument("--against", help="Git revision with the shipped catalogue (default: origin/main)")
    args = parser.parse_args()
    if args.app or args.check:
        try:
            candidates = app_files(args.against)
        except (KeyError, OSError, TypeError, ValueError, tarfile.TarError) as error:
            raise SystemExit(f"Stock plugin catalogue: {error}") from error
        names = [name for name, data in candidates.items()
                 if not (APP / name).is_file() or (APP / name).read_bytes() != data]
        if args.check and names:
            raise SystemExit(f"Run pack.py --app. Out of date: {', '.join(names)}")
        if args.app and names:
            catalogue = runpy.run_path(str(ROOT / "scripts/update_stock_plugins.py"))
            filename = archive_name()
            options = {"against": args.against} if args.against is not None else {}
            try:
                catalogue["install_bundle"](ROOT, "unbound.coordinator", filename, candidates[filename], **options)
            except (KeyError, OSError, TypeError, ValueError, tarfile.TarError) as error:
                raise SystemExit(f"Stock plugin catalogue: {error}") from error
        print("Updated: " + ", ".join(names) if names else "Up to date")
        raise SystemExit
    data = pack()
    target = args.output / archive_name() if args.output.is_dir() else args.output
    target.write_bytes(data)
    print(hashlib.sha256(data).hexdigest(), target)
