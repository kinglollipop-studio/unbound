#!/usr/bin/env python3
"""Build an offline Coordinator candidate, not the app catalog bundle."""

import argparse
import gzip
import io
import json
import re
import tarfile
from pathlib import Path


HERE = Path(__file__).resolve().parent
RUNTIME = (
    "alert-preview.mjs", "alerts.mjs", "amend.mjs", "approvals.mjs", "base.mjs", "codemode-end.mjs",
    "command.sh", "compaction.mjs", "finish.mjs", "index.mjs", "ledger.mjs", "listen.mjs", "memory.mjs",
    "news.mjs", "notes.mjs", "overview.mjs", "pictures.mjs", "places.mjs", "plan.mjs", "portable.mjs", "projects.mjs",
    "quiet-suffix.mjs", "quiet-view.mjs", "reactions.mjs", "replies.mjs", "repositories.mjs",
    "senders.mjs", "task-settlement.mjs", "unread-visibility.mjs", "updates.mjs", "view.mjs", "workers.mjs",
)
MEMBERS = (*RUNTIME, "LICENSE", "package.json")
NEARBY = re.compile(r"""["']\./([^"']+)["']""")


def files():
    result = {name: (HERE / name).read_bytes() for name in MEMBERS}
    for name in RUNTIME:
        missing = set(NEARBY.findall(result[name].decode())) - result.keys() if name.endswith(".mjs") else set()
        if missing:
            raise SystemExit(f"{name} needs local files not in the portable package: {', '.join(sorted(missing))}")
    manifest = json.loads(result["package.json"])
    if manifest.get("private") is not True or manifest.get("license") != "AGPL-3.0-only":
        raise SystemExit("The Coordinator candidate must be private and carry its AGPL notice.")
    manifest["exports"] = {".": "./portable.mjs"}
    result["package.json"] = (json.dumps(manifest, indent=2) + "\n").encode("utf-8")
    return result


def pack():
    source = files()
    result = io.BytesIO()
    with gzip.GzipFile(filename="", fileobj=result, mode="wb", mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in sorted(source.items()):
                info = tarfile.TarInfo(f"package/{name}")
                info.size = len(data)
                info.mode = 0o755 if name == "command.sh" else 0o644
                archive.addfile(info, io.BytesIO(data))
    return result.getvalue()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Path of the offline .tgz to create")
    args = parser.parse_args()
    args.output.write_bytes(pack())
