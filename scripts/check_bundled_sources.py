#!/usr/bin/env python3
"""Verify the app-bundled packages without a Git checkout or a network call."""

import argparse
import ast
import hashlib
import importlib.util
import json
from pathlib import Path, PurePosixPath
import re
import sys
import tarfile


RESOURCE = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources")


class VerificationError(Exception):
    pass


def safe_relative(name):
    parts = name.split("/")
    if any(not part or part in (".", "..", ".git") or "\\" in part for part in parts):
        raise VerificationError(f"unsafe member path: {name!r}")
    return PurePosixPath(*parts)


def source_bytes(root, name):
    path = root
    for component in safe_relative(name).parts:
        path = path / component
        if path.is_symlink():
            raise VerificationError(f"symlink instead of a source file: {name!r}")
    if not path.is_file():
        raise VerificationError(f"missing source file: {name!r} in {root.name}")
    return path.read_bytes()


def load_packer(source):
    path = source / "pack.py"
    if path.is_symlink() or not path.is_file():
        raise VerificationError(f"missing reviewed pack recipe: {path}")
    spec = importlib.util.spec_from_file_location(source.name, path)
    if spec is None or spec.loader is None:
        raise VerificationError(f"cannot load pack recipe: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def artifacts_package_files(source):
    recipe = "test_stock_opencode_2_6_7.py"
    try:
        tree = ast.parse(source_bytes(source, recipe), filename=recipe)
    except SyntaxError as error:
        raise VerificationError(f"artifacts pack recipe: cannot parse {recipe}: {error.msg}") from error

    # Read the fixture's static file list without importing or running the fixture.
    bindings = [
        node for node in ast.walk(tree)
        if isinstance(node, ast.Name) and node.id == "PACKAGE_FILES"
        and isinstance(node.ctx, (ast.Store, ast.Del))
    ]
    assignments = [
        node for node in tree.body
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and node.targets == bindings
    ]
    if len(bindings) != 1 or len(assignments) != 1:
        raise VerificationError("artifacts pack recipe needs one top-level PACKAGE_FILES assignment")
    declaration = assignments[0].value
    if not isinstance(declaration, (ast.Tuple, ast.List)):
        raise VerificationError("artifacts PACKAGE_FILES must be a literal tuple or list")
    if any(not isinstance(item, ast.Constant) or not isinstance(item.value, str) for item in declaration.elts):
        raise VerificationError("artifacts PACKAGE_FILES must contain only string paths")

    names = [item.value for item in declaration.elts]
    if "package.json" not in names:
        raise VerificationError("artifacts PACKAGE_FILES must include package.json")
    return names

def package_source(root, slug, version):
    package_name = f"opencode-{slug}-plugin"
    source = root / "packages" / package_name
    manifest = json.loads(source_bytes(source, "package.json"))
    if manifest["version"] != version:
        raise VerificationError(f"{slug} {version} has no staged source; checkout has {manifest['version']}")
    if slug in {"bloodshot", "bloodmotion", "openfilm"} and "film-policy.mjs" in manifest["files"]:
        shared = root / "packages" / "opencode-film-common"
        vendored = {"film-lifecycle.mjs", "film-policy.mjs"}
        return {name: source_bytes(shared if name in vendored else source, name)
                for name in ["package.json", *manifest["files"]]}
    if slug == "coordinator":
        return load_packer(source).files()
    if slug == "nanolize":
        packer = load_packer(source)
        expected = {name: source_bytes(source, name) for name in packer.PACKAGE_FILES}
        packer.verify_vendor(expected)
        return expected
    if slug == "artifacts":
        names = artifacts_package_files(source)
    elif slug == "chrome":
        names = ["package.json", "index.mjs", "skills/chrome-bridge/SKILL.md", "LICENSE"]
    else:
        names = ["package.json", *manifest["files"]]
    if len(names) != len(set(names)):
        raise VerificationError(f"{slug} pack recipe has duplicate paths")
    return {name: source_bytes(source, name) for name in names}


def archive_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_archive(path, checksum, expected):
    if path.is_symlink() or archive_digest(path) != checksum:
        raise VerificationError(f"{path.name}: catalog checksum mismatch")
    seen = set()
    with tarfile.open(path, mode="r:gz") as archive:
        for member in archive:
            name = safe_relative(member.name)
            if name.parts[0] != "package" or len(name.parts) == 1 or not member.isfile():
                raise VerificationError(f"{path.name}: unexpected or nonregular member {member.name!r}")
            relative = PurePosixPath(*name.parts[1:]).as_posix()
            if relative in seen:
                raise VerificationError(f"{path.name}: duplicate member {member.name!r}")
            seen.add(relative)
            if relative not in expected:
                raise VerificationError(f"{path.name}: unexpected member {member.name!r}")
            pinned = expected[relative]
            if member.size != len(pinned):
                raise VerificationError(f"{path.name}: {member.name} differs from its source")
            with archive.extractfile(member) as stream:
                if stream.read(len(pinned) + 1) != pinned:
                    raise VerificationError(f"{path.name}: {member.name} differs from its source")
    if seen != expected.keys():
        missing = ", ".join(sorted(expected.keys() - seen))
        raise VerificationError(f"{path.name}: missing members: {missing}")


def verify(root):
    resources = root / RESOURCE
    rows = json.loads((resources / "stock-plugins.json").read_bytes())
    packages = {}
    for row in rows:
        if "bundleSHA256" not in row:
            continue
        name = re.fullmatch(r"unbound\.([a-z][a-z0-9-]*)", row["id"])
        version = row["version"]
        if not name or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[+-][a-zA-Z0-9.-]+)?", version):
            raise VerificationError("invalid bundled catalog package ID or version")
        slug = name[1]
        if slug in packages:
            raise VerificationError(f"duplicate bundled package ID: {slug}")
        packages[slug] = (f"unbound-opencode-{slug}-{version}.tgz", row)

    archives = {path.name for path in resources.glob("*.tgz")}
    declared = {name for name, _ in packages.values()}
    if not packages or archives != declared:
        raise VerificationError(
            f"archive/catalog inventory differs: unexpected {sorted(archives - declared)}, missing {sorted(declared - archives)}"
        )

    for slug, (filename, row) in sorted(packages.items()):
        version = row["version"]
        expected = package_source(root, slug, version)
        manifest = json.loads(expected["package.json"])
        if (manifest["version"], row["pin"], row["target"]) != (version, version, f"{manifest['name']}@{version}"):
            raise VerificationError(f"{filename}: bundled catalog does not match its source manifest")
        verify_archive(resources / filename, row["bundleSHA256"], expected)
        print(f"{slug} {version}: {len(expected)} source files match")
    print(f"Verified all {len(packages)} bundled packages from the source tree")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", nargs="?", type=Path, default=Path(__file__).resolve().parents[1],
                        help="Exported source root (defaults to this script's project root)")
    try:
        verify(parser.parse_args().root.resolve())
    except (VerificationError, KeyError, OSError, TypeError, ValueError, tarfile.TarError) as error:
        print(f"Bundle verification stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
