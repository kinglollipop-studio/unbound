#!/usr/bin/env python3
"""Fetch and verify the pinned stock OpenCode 2.7.0 macOS binaries and LICENSE.

Downloads only from the official anomalyco/opencode GitHub release and tag. Every
file is checked against the SHA-256 values pinned in this source before it is
kept. The release's own SHA256SUMS asset is checked as well.
"""

import argparse
import hashlib
import os
import re
import sys
import tempfile
import urllib.request
from pathlib import Path

VERSION = "2.7.0"
RELEASE_TAG = f"https://github.com/anomalyco/opencode/releases/tag/v{VERSION}"
RELEASE_URL = f"https://github.com/anomalyco/opencode/releases/download/v{VERSION}/"
LICENSE_URL = f"https://raw.githubusercontent.com/anomalyco/opencode/v{VERSION}/LICENSE"
# Upstream release assets. Intel Macs use the baseline build, as before.
ASSETS = {
    "arm64": ("opencode-darwin-arm64.zip", "241b846a3008c6b5ca091f50d9cedcfcebd21b298d51e9b83c451bb2821a055c"),
    "x86_64": ("opencode-darwin-x64-baseline.zip", "9bcce90660ab5f1e95e255d6f4fb7c4eaabfbd521fedd701e72d24b6bfa5c2bd"),
}
LICENSE_SHA256 = "625f0f619133f89bbbb2abe37369613dfa1885eba1e50d02170deb62bb42cb6b"
SHA256SUMS_ASSET = ("SHA256SUMS", "9041b95e3b0dd6064143e785a2fe2d286ff957748ddf85667cc4bc3c5588e8ef")
LICENSE_NAME = "OpenCode-LICENSE.txt"
CHUNK = 1024 * 1024


class FetchError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise FetchError(message)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(CHUNK), b""):
            digest.update(block)
    return digest.hexdigest()


def download(url, expected, destination):
    """Download one HTTPS file, verify its exact digest and replace the destination."""
    destination = Path(destination)
    require(destination.name and not destination.is_symlink(), f"Invalid destination {destination}.")
    if destination.exists():
        require(destination.is_file() and not destination.is_symlink() and sha256_file(destination) == expected,
                f"{destination.name} exists and does not match the pinned OpenCode {VERSION} digest.")
        return "already verified"
    request = urllib.request.Request(url, headers={"User-Agent": f"unbound-fetch-opencode/{VERSION}"})
    descriptor, temporary = tempfile.mkstemp(prefix=f".{destination.name}.", dir=destination.parent)
    digest = hashlib.sha256()
    try:
        with os.fdopen(descriptor, "wb") as output, urllib.request.urlopen(request, timeout=300) as response:
            require(response.status == 200, f"Could not download {url}.")
            for block in iter(lambda: response.read(CHUNK), b""):
                digest.update(block)
                output.write(block)
        require(digest.hexdigest() == expected,
                f"{destination.name} did not match its pinned OpenCode {VERSION} SHA-256; delete the download and try again.")
        os.chmod(temporary, 0o600)
        os.replace(temporary, destination)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise
    return "downloaded and verified"


def read_sums(path):
    entries = {}
    for line in Path(path).read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if match:
            entries[match[2]] = match[1]
    return entries


def fetch(architectures, output, force=False):
    output = Path(output)
    require(not output.is_symlink(), "Choose a real output directory for the OpenCode files.")
    output.mkdir(mode=0o700, parents=True, exist_ok=True)
    if force:
        for name in [LICENSE_NAME, SHA256SUMS_ASSET[0]] + [ASSETS[arch][0] for arch in architectures]:
            path = output / name
            if path.exists() or path.is_symlink():
                require(path.is_file() and not path.is_symlink(), f"Refusing to replace {path.name}.")
                path.unlink()
    download(RELEASE_URL + SHA256SUMS_ASSET[0], SHA256SUMS_ASSET[1], output / SHA256SUMS_ASSET[0])
    sums = read_sums(output / SHA256SUMS_ASSET[0])
    download(LICENSE_URL, LICENSE_SHA256, output / LICENSE_NAME)
    results = {LICENSE_NAME: LICENSE_SHA256, SHA256SUMS_ASSET[0]: SHA256SUMS_ASSET[1]}
    for arch in architectures:
        name, expected = ASSETS[arch]
        require(sums.get(name) == expected,
                f"The release SHA256SUMS does not list the pinned {name} digest.")
        download(RELEASE_URL + name, expected, output / name)
        results[name] = expected
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", action="append", choices=sorted(ASSETS) + ["all"], default=None,
                        help="Architecture to fetch (repeatable; default all: arm64 and x86_64)")
    parser.add_argument("--output", required=True, type=Path, help="Directory for the verified ZIPs and LICENSE")
    parser.add_argument("--force", action="store_true", help="Replace existing files after verifying the new download")
    args = parser.parse_args()
    architectures = sorted(ASSETS) if args.arch is None or "all" in args.arch else sorted(set(args.arch))
    try:
        results = fetch(architectures, args.output, force=args.force)
    except (OSError, FetchError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    for name, digest in sorted(results.items()):
        print(f"{digest}  {args.output / name}")
    print(f"Verified OpenCode {VERSION}. Use {args.output / 'OpenCode-LICENSE.txt'} as --opencode-license.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
