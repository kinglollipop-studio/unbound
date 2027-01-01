#!/usr/bin/env python3
"""Build the deterministic Unbound help package and print its SHA-512 integrity."""
import argparse
import base64
import gzip
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
from pathlib import Path

SOURCE_DIR = Path(__file__).resolve().parent
PKG_NAME = "@unbound/opencode-help"
PKG_VERSION = json.loads((SOURCE_DIR / "package.json").read_text(encoding="utf-8"))["version"]
ARCHIVE_NAME = f"unbound-opencode-help-{PKG_VERSION}.tgz"


def package_files(source_dir=SOURCE_DIR):
    manifest = json.loads((Path(source_dir) / "package.json").read_text(encoding="utf-8"))
    files = manifest.get("files")
    if not isinstance(files, list) or len(files) != len(set(files)):
        raise ValueError("package.json files must be a list without duplicates")
    return tuple(sorted(("package.json", *files)))


PACKAGE_FILES = package_files()


def build_tarball(source_dir, out_tarball):
    source_dir = Path(source_dir).resolve(strict=True)
    payload = {}
    for name in PACKAGE_FILES:
        path = source_dir / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Missing or linked package file: {name}")
        payload[name] = path.read_bytes()
    packed = io.BytesIO()
    with gzip.GzipFile(filename="", fileobj=packed, mode="wb", mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for name, data in payload.items():
                info = tarfile.TarInfo("package/" + name)
                info.size = len(data)
                info.mode = 0o644
                info.uid = 0
                info.gid = 0
                info.uname = ""
                info.gname = ""
                info.mtime = 0
                archive.addfile(info, io.BytesIO(data))
    result = packed.getvalue()
    with Path(out_tarball).open("xb") as stream:
        stream.write(result)
    return result


def build_and_verify_tarball(source_dir, out_tarball, *, check_generated=True):
    if check_generated:
        subprocess.run([sys.executable, "-IB", str(Path(source_dir) / "generate.py"), "--check"], check=True)
    result = build_tarball(source_dir, out_tarball)
    return base64.b64encode(hashlib.sha512(result).digest()).decode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    integrity = build_and_verify_tarball(SOURCE_DIR, args.output)
    print(f"sha512-{integrity}")


if __name__ == "__main__":
    main()