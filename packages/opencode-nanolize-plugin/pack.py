#!/usr/bin/env python3
"""Build the deterministic NanoLize skill package and print its SHA-512 integrity."""
import argparse
import base64
import gzip
import hashlib
import io
import json
import os
import subprocess
import tarfile
from pathlib import Path

SOURCE_DIR = Path(__file__).resolve().parent
PKG_NAME = "@unbound/opencode-nanolize"
PKG_VERSION = "0.1.0"
ARCHIVE_NAME = f"unbound-opencode-nanolize-{PKG_VERSION}.tgz"
UPSTREAM_REPO = "https://github.com/NVlabs/nanolize"
UPSTREAM_REVISION = "b184db3dbd47c0a0b7ee6bf2fb9164c314239319"
VENDORED_FILES = (
    "LICENSE",
    "skills/nano-code2video/SKILL.md",
    "skills/nano-code2video/assets/capture.cjs",
    "skills/nano-code2video/references/audio.md",
    "skills/nano-code2video/references/blender.md",
    "skills/nano-code2video/references/cpp.md",
    "skills/nano-code2video/references/moderngl.md",
    "skills/nano-code2video/references/python2d.md",
    "skills/nano-code2video/references/threejs.md",
    "skills/nano-coding/SKILL.md",
)
PACKAGE_FILES = tuple(sorted(("README.md", "UPSTREAM.json", "index.mjs", "package.json", *VENDORED_FILES)))


def verify_vendor(payload, upstream=None):
    manifest = json.loads(payload["UPSTREAM.json"])
    if (manifest["repository"], manifest["revision"], manifest["license"]) != (
        UPSTREAM_REPO, UPSTREAM_REVISION, "Apache-2.0"
    ) or set(manifest["files"]) != set(VENDORED_FILES):
        raise ValueError("Unexpected NanoLize source manifest")
    for name in VENDORED_FILES:
        original = name.replace("skills/", "nano-skill/", 1)
        data = payload[name]
        expected = {"source": original, "sha256": hashlib.sha256(data).hexdigest()}
        if manifest["files"][name] != expected:
            raise ValueError(f"NanoLize checksum mismatch: {name}")
        if upstream is not None:
            pinned = subprocess.check_output(["git", "-C", upstream, "show", f"{UPSTREAM_REVISION}:{original}"])
            if pinned != data:
                raise ValueError(f"NanoLize source bytes differ from the pinned revision: {original}")


def build_and_verify_tarball(source_dir, out_tarball, *, upstream=None):
    source_dir = Path(source_dir).resolve(strict=True)
    payload = {}
    for name in PACKAGE_FILES:
        path = source_dir / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Missing or linked package file: {name}")
        payload[name] = path.read_bytes()
    verify_vendor(payload, upstream)

    packed = io.BytesIO()
    with gzip.GzipFile(filename="", fileobj=packed, mode="wb", mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in payload.items():
                info = tarfile.TarInfo("package/" + name)
                info.size = len(data)
                info.mode = 0o644
                archive.addfile(info, io.BytesIO(data))
    result = packed.getvalue()
    with Path(out_tarball).open("xb") as stream:
        stream.write(result)
    return base64.b64encode(hashlib.sha512(result).digest()).decode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--upstream", type=Path, help="Verify vendored bytes against the pinned git revision")
    args = parser.parse_args()
    os.umask(0o077)
    integrity = build_and_verify_tarball(SOURCE_DIR, args.output, upstream=args.upstream)
    print(f"sha512-{integrity}")


if __name__ == "__main__":
    main()
