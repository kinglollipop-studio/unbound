#!/usr/bin/env python3
"""Require a versioned notice for every bundled dependency in the source export."""
import argparse
import json
from pathlib import Path
import re
import sys
import subprocess
import tarfile

KIT = Path("apple/OpenCodeKit/Sources/OpenCodeKit")
CATALOG = KIT / "Resources/stock-plugins.json"
SWIFT_LOCK = Path("apple/UnboundApp/Package.resolved")
TERMINAL = KIT / "Terminal/SOURCES.txt"
SECRET_LOCK = Path("packages/opencode-secret-plugin/package-lock.json")
TAG = re.compile(r"(?m)^<!-- notice: ([\w.@/-]+) \| ([\w.+-]+) \| (resolved|unresolved) -->\s*$")


def expected_versions(root):
    expected = {}

    def add(key, version):
        if not isinstance(version, str) or not version or key in expected:
            raise ValueError(f"ambiguous dependency version for {key}")
        expected[key] = version

    for package in json.loads((root / CATALOG).read_text()):
        if "bundleSHA256" in package:
            add(package["id"].removeprefix("unbound."), package["pin"])
    for pin in json.loads((root / SWIFT_LOCK).read_text())["pins"]:
        name = pin["identity"]
        add("livekit-webrtc" if name == "webrtc-xcframework" else name,
            pin["state"].get("version") or pin["state"]["revision"])
    secret_packages = json.loads((root / SECRET_LOCK).read_text())["packages"]
    tldts_version = secret_packages["node_modules/tldts"]["version"]
    if secret_packages["node_modules/tldts-core"]["version"] != tldts_version:
        raise ValueError("ambiguous dependency version for tldts")
    add("tldts", tldts_version)
    terminal = (root / TERMINAL).read_text()
    for upstream, key in (("@xterm/xterm", "xterm"), ("@xterm/addon-fit", "xterm-addon-fit")):
        matches = re.findall(rf"(?m)^{re.escape(upstream)} (\S+) supplies ", terminal)
        if len(matches) != 1:
            raise ValueError(f"missing exact vendored version for {upstream}")
        add(key, matches[0])
    return expected


FIRST_PARTY = {"artifacts", "chrome", "coordinator", "fallback", "limits", "onscreen", "proactive", "bloodshot", "openfilm", "bloodmotion", "help"}
LICENSING = Path("packages/bundled-plugin-licensing.json")


def verify_first_party(root, expected):
    """Require active, source-identical notices for the reviewed first-party archives."""
    checks = json.loads((root / LICENSING).read_bytes())["packages"]
    if set(checks) != FIRST_PARTY or not FIRST_PARTY <= expected.keys():
        return ["first-party package licensing inventory does not match the reviewed set"]
    errors = []
    renderer = root / "deploy/render-bundled-plugin-license.py"
    for slug, row in sorted(checks.items()):
        version = expected[slug]
        try:
            result = subprocess.run([sys.executable, "-IB", str(renderer), slug, "--root", str(root)],
                                    check=True, capture_output=True)
            package = root / "packages" / f"opencode-{slug}-plugin"
            if row["version"] != version or (package / "LICENSE").read_bytes() != result.stdout:
                raise ValueError
            archive = root / CATALOG.parent / f"unbound-opencode-{slug}-{version}.tgz"
            with tarfile.open(archive, "r:gz") as tar:
                for name, data in (("LICENSE", result.stdout), ("package.json", (package / "package.json").read_bytes())):
                    members = [member for member in tar.getmembers() if member.name == f"package/{name}"]
                    if len(members) != 1 or not members[0].isfile() or members[0].size != len(data):
                        raise ValueError
                    with tar.extractfile(members[0]) as file:
                        if file.read() != data:
                            raise ValueError
        except (OSError, KeyError, ValueError, subprocess.CalledProcessError, tarfile.TarError):
            errors.append(f"{slug}: approved notice or archive pin does not match the released source")
    return errors


def verify(root):
    expected = expected_versions(root)
    notices = (root / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
    records = list(TAG.finditer(notices))
    indexed = {}
    errors = []
    unresolved = []
    if notices.count("<!-- notice:") != len(records):
        errors.append("malformed notice record")
    for i, marker in enumerate(records):
        key, version, status = marker.groups()
        if key in indexed:
            errors.append(f"{key}: duplicate notice")
        indexed[key] = version
        end = records[i + 1].start() if i + 1 < len(records) else len(notices)
        body = notices[marker.end():end].strip()
        if not body or not any(line.strip() and not line.lstrip().startswith("#") for line in body.splitlines()):
            errors.append(f"{key}: empty notice")
        if status == "unresolved":
            unresolved.append(key)
    for key, version in sorted(expected.items()):
        if key not in indexed:
            errors.append(f"{key}: missing notice for {version}")
        elif indexed[key] != version:
            errors.append(f"{key}: notice version {indexed[key]} does not match {version}")
    for key in sorted(indexed.keys() - expected.keys()):
        errors.append(f"{key}: notice has no matching bundled dependency")
    if not errors and not unresolved:
        errors.extend(verify_first_party(root.resolve(), expected))
    return len(expected), errors, sorted(unresolved)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", default=Path.cwd(), nargs="?", type=Path)
    parser.add_argument("--inventory-only", action="store_true",
                        help="allow explicitly unresolved entries for private audit builds")
    args = parser.parse_args()
    try:
        count, errors, unresolved = verify(args.root)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"notice check failed: {error}", file=sys.stderr)
        return 1
    if not args.inventory_only:
        errors += [f"{key}: unresolved redistribution notice" for key in unresolved]
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    if unresolved:
        print(f"{count} pinned dependencies have notice records; {len(unresolved)} unresolved (not redistribution clearance).")
    else:
        print(f"Found {count} matching dependency notice records.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
