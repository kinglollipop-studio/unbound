#!/usr/bin/env python3
"""Publish a reviewed Unbound server release stage as prereleases only."""
import argparse
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys


HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location(
    "unbound_server_packager_for_publish", HERE / "package_server_release.py")
packager = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(packager)
release = packager.release

REPO = "kinglollipop-studio/unbound"
STABLE_TAG = "server-stable"
ROOT_KEY = Path("apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem")
RELEASE_LIST_LIMIT = 1000
STABLE_TITLE = "Unbound server stable index"
STABLE_NOTES = "Signed index for the tested Unbound server release."


class PublishError(RuntimeError):
    pass


def expected_payload(release_data):
    return [
        release.ARCHIVES["x86_64"],
        release.ARCHIVES["aarch64"],
        "new-workspace-instructions.md",
        "new-workspace-permissions.json",
        *[addon["name"] for addon in release_data["addons"]],
    ]


def load_stage(stage, openssl):
    if not stage.is_dir() or stage.is_symlink():
        raise PublishError("The staging directory is missing or is a link.")
    root = HERE.parents[2] / ROOT_KEY
    if not root.is_file() or root.is_symlink():
        raise PublishError("The shipped server release root public key is missing.")
    manifest = stage / release.MANIFEST
    signature = stage / release.SIGNATURE
    data = release.read_verified(manifest, signature, root, openssl=openssl)
    payload = expected_payload(data)
    expected = set(payload) | {release.MANIFEST, release.SIGNATURE}
    try:
        actual = {path.name for path in stage.iterdir()}
    except OSError:
        raise PublishError("The staging directory could not be read.") from None
    if actual != expected:
        raise PublishError("The staging directory does not contain exactly the signed release set.")
    for name in sorted(expected):
        path = stage / name
        if not path.is_file() or path.is_symlink():
            raise PublishError("A staged release file is missing or is not a regular file.")
    checksums = {
        release.ARCHIVES["x86_64"]: data["engine"]["x86_64"],
        release.ARCHIVES["aarch64"]: data["engine"]["aarch64"],
        "new-workspace-instructions.md": data["instructions_sha256"],
        "new-workspace-permissions.json": data["permissions_sha256"],
        **{addon["name"]: addon["sha256"] for addon in data["addons"]},
    }
    for name in payload:
        release.verify_asset(stage / name, checksums[name])
    return data, payload


def parse_releases(raw):
    try:
        entries = json.loads(raw)
    except (ValueError, TypeError):
        raise PublishError("GitHub returned an unreadable release list.") from None
    if not isinstance(entries, list) or len(entries) >= RELEASE_LIST_LIMIT:
        raise PublishError("GitHub returned an ambiguous release list.")
    releases = {}
    for entry in entries:
        if not isinstance(entry, dict):
            raise PublishError("GitHub returned a malformed release entry.")
        tag = entry.get("tagName")
        if not isinstance(tag, str) or not tag or tag in releases:
            raise PublishError("GitHub returned a missing or duplicate release tag.")
        for field in ("isPrerelease", "isDraft", "isLatest"):
            if type(entry.get(field)) is not bool:
                raise PublishError("GitHub returned incomplete release flags.")
        releases[tag] = {
            "tag": tag,
            "prerelease": entry["isPrerelease"],
            "draft": entry["isDraft"],
            "latest": entry["isLatest"],
        }
    return releases


def parse_assets(raw):
    try:
        data = json.loads(raw)
    except (ValueError, TypeError):
        raise PublishError("GitHub returned unreadable release assets.") from None
    if not isinstance(data, dict) or not isinstance(data.get("assets"), list):
        raise PublishError("GitHub returned incomplete release assets.")
    names = []
    for asset in data["assets"]:
        if not isinstance(asset, dict) or not isinstance(asset.get("name"), str) or not asset["name"]:
            raise PublishError("GitHub returned a malformed release asset.")
        names.append(asset["name"])
    if len(names) != len(set(names)):
        raise PublishError("GitHub returned duplicate release assets.")
    return frozenset(names)


def is_server_tag(tag):
    return tag == STABLE_TAG or re.fullmatch(r"server-v[0-9]+", tag) is not None


def find_latest(releases):
    latest = [item for item in releases.values() if item["latest"]]
    if len(latest) != 1:
        raise PublishError("GitHub does not identify exactly one latest release.")
    item = latest[0]
    if item["draft"] or item["prerelease"] or item["tag"].startswith("server-"):
        raise PublishError("The latest GitHub release has unexpected flags or is a server release.")
    return item


def check_server_flags(releases):
    for tag, item in releases.items():
        if tag.startswith("server-"):
            if not item["prerelease"] or item["draft"] or item["latest"]:
                raise PublishError(f"Existing server release {tag} is not a non-latest prerelease.")


def preflight(releases, sequence, versioned_tag):
    latest = find_latest(releases)
    check_server_flags(releases)
    if versioned_tag in releases:
        raise PublishError(f"The immutable versioned release tag {versioned_tag} already exists.")
    for tag in releases:
        match = re.fullmatch(r"server-v([0-9]+)", tag)
        if match and int(match.group(1)) >= sequence:
            raise PublishError(f"Release sequence {sequence} is not newer than existing {tag}.")
    return latest


def postflight(releases, versioned_tag, before_latest):
    latest = find_latest(releases)
    if latest["tag"] != before_latest["tag"]:
        raise PublishError("The latest GitHub release changed while publishing the server release.")
    check_server_flags(releases)
    if versioned_tag not in releases:
        raise PublishError(f"The published release {versioned_tag} is missing after publication.")
    if STABLE_TAG not in releases:
        raise PublishError("The server-stable release is missing after publication.")
    return latest


def run_gh(arguments):
    try:
        result = subprocess.run(
            ["gh", *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, timeout=180,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise PublishError("GitHub CLI gh could not be run.") from None
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip() or "unknown error"
        raise PublishError("GitHub CLI gh failed: " + detail)
    return result.stdout


def query_releases():
    output = run_gh([
        "release", "list", "--repo", REPO, "--limit", str(RELEASE_LIST_LIMIT),
        "--json", "tagName,isPrerelease,isDraft,isLatest",
    ])
    return parse_releases(output)


def query_assets(tag):
    output = run_gh(["release", "view", tag, "--repo", REPO, "--json", "assets"])
    return parse_assets(output)


def publish_versioned(stage, data, assets, versioned_tag):
    sequence = data["sequence"]
    run_gh([
        "release", "create", versioned_tag, "--repo", REPO,
        "--prerelease", "--latest=false",
        "--title", f"Unbound server release {sequence}",
        "--notes", "\n".join(data["notes"]),
        *[str(stage / name) for name in assets],
    ])


def publish_stable(stage, exists):
    index = [str(stage / release.MANIFEST), str(stage / release.SIGNATURE)]
    if exists:
        run_gh(["release", "edit", STABLE_TAG, "--repo", REPO, "--prerelease", "--latest=false"])
        run_gh(["release", "upload", STABLE_TAG, "--repo", REPO, "--clobber", *index])
    else:
        run_gh([
            "release", "create", STABLE_TAG, "--repo", REPO,
            "--prerelease", "--latest=false",
            "--title", STABLE_TITLE, "--notes", STABLE_NOTES, *index,
        ])


def publish(stage):
    stage = stage.absolute()
    openssl = packager.resolve_openssl()
    if not packager.openssl3(openssl):
        raise PublishError("OpenSSL 3 is required to verify the signed release.")
    data, payload = load_stage(stage, openssl)
    versioned_tag = f"server-v{data['sequence']}"
    versioned_assets = [*payload, release.MANIFEST, release.SIGNATURE]
    index_assets = frozenset({release.MANIFEST, release.SIGNATURE})
    before = query_releases()
    before_latest = preflight(before, data["sequence"], versioned_tag)
    before_latest_assets = query_assets(before_latest["tag"])
    if STABLE_TAG in before:
        before_stable_assets = query_assets(STABLE_TAG)
        if not before_stable_assets <= index_assets:
            raise PublishError("The existing server-stable release contains unexpected assets.")
    publish_versioned(stage, data, versioned_assets, versioned_tag)
    publish_stable(stage, STABLE_TAG in before)
    after = query_releases()
    latest = postflight(after, versioned_tag, before_latest)
    if query_assets(latest["tag"]) != before_latest_assets:
        raise PublishError("The latest GitHub release assets changed while publishing the server release.")
    if query_assets(versioned_tag) != frozenset(versioned_assets):
        raise PublishError(f"The published release {versioned_tag} does not have the exact staged assets.")
    if query_assets(STABLE_TAG) != index_assets:
        raise PublishError("The server-stable index does not have exactly the two signed index assets after publication.")
    return {"release_tag": versioned_tag, "index_tag": STABLE_TAG, "latest": latest["tag"]}


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("staging_directory", type=Path,
                        help="Reviewed staging directory produced by package_server_release.py.")
    return parser


def main(argv=None):
    arguments = build_parser().parse_args(argv)
    try:
        summary = publish(arguments.staging_directory)
    except (PublishError, release.ReleaseError) as error:
        print(error, file=sys.stderr)
        return 1
    except OSError:
        print("The server release could not be published safely; check gh and the staged files.",
              file=sys.stderr)
        return 1
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
