#!/usr/bin/env python3
"""Build the deterministic Bloodshot skill package and print its SHA-512 integrity."""
import argparse, base64, gzip, hashlib, io, os, tarfile
from pathlib import Path

SOURCE_DIR = Path(__file__).resolve().parent
PKG_VERSION = "0.1.0"
ARCHIVE_NAME = f"unbound-opencode-bloodshot-{PKG_VERSION}.tgz"
PACKAGE_FILES = ("LICENSE", "README.md", "index.mjs", "install.mjs", "linux-sysroot.json", "package.json", "skills/bloodshot/SKILL.md", "film-policy.mjs", "film-lifecycle.mjs", "bloodshot-arguments.mjs")

SHARED = ("film-policy.mjs", "film-lifecycle.mjs")

def files(source_dir=SOURCE_DIR):
    root = Path(source_dir).resolve(strict=True)
    payload = {}
    for name in PACKAGE_FILES:
        location = root.parent / "opencode-film-common" if name in SHARED else root
        source = location / name
        if not source.is_file() or source.resolve() != source:
            raise ValueError(f"Missing or linked package file: {name}")
        payload[name] = source.read_bytes()
    return payload


def build_and_verify_tarball(source_dir, out_tarball):
    payload = files(source_dir)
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
    args = parser.parse_args()
    os.umask(0o077)
    integrity = build_and_verify_tarball(SOURCE_DIR, args.output)
    print(f"sha512-{integrity}")

if __name__ == "__main__":
    main()
