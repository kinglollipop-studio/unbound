"""Verify and stage a public Unbound server release; never run a release asset."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ORIGIN = "https://github.com/kinglollipop-studio/unbound/releases"
ARCHIVES = {"x86_64": "opencode-linux-x64.tar.gz", "aarch64": "opencode-linux-arm64.tar.gz"}
MANIFEST = "server-release.json"
SIGNATURE = "server-release.sig"
MAX_MANIFEST = 64 * 1024
VERSION = r"(?:0|[1-9][0-9]{0,8})(?:\.(?:0|[1-9][0-9]{0,8})){2}"
HEX = r"[a-f0-9]{64}"


class ReleaseError(RuntimeError):
    pass


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def fields(value, names):
    return isinstance(value, dict) and value.keys() == set(names.split())


def distinct_fields(pairs):
    result = dict(pairs)
    if len(pairs) != len(result):
        raise ValueError("duplicate field")
    return result


def verify_signature(message, signature, key, key_form="PEM", *, openssl="/usr/bin/openssl"):
    try:
        verify = subprocess.run(
            [openssl, "pkeyutl", "-verify", "-pubin", "-inkey", key,
             "-keyform", key_form, "-rawin", "-in", message, "-sigfile", signature],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise ReleaseError("The Unbound release signature could not be checked.") from None
    if verify.returncode:
        raise ReleaseError("The Unbound release signature did not verify.")


def leaf_key(temporary, key, chain, *, openssl):
    if not isinstance(chain, list) or len(chain) > 8:
        raise ReleaseError("The Unbound release signing key chain is invalid.")
    key_form = "PEM"
    for generation, link in enumerate(chain, 2):
        if not fields(link, "key signature") or not matches(r"[A-Za-z0-9+/]{43}=", link["key"]) \
                or not matches(r"[A-Za-z0-9+/]{86}==", link["signature"]):
            raise ReleaseError("The Unbound release signing key chain is invalid.")
        raw_key = base64.b64decode(link["key"], validate=True)
        # Use the OpenSSL Ed25519 SubjectPublicKeyInfo header plus the raw key.
        next_key = temporary / f"key-{generation}.der"
        next_key.write_bytes(bytes.fromhex("302a300506032b6570032100") + raw_key)
        message = temporary / "transition"
        proof = temporary / "transition.sig"
        message.write_text(f"Unbound server release key {generation}\n{link['key']}\n", encoding="ascii")
        proof.write_bytes(base64.b64decode(link["signature"], validate=True))
        verify_signature(message, proof, key, key_form, openssl=openssl)
        key, key_form = next_key, "DER"
    return key, key_form


def read_verified(manifest, signature, key, minimum_generation=1, *, openssl="/usr/bin/openssl"):
    if not key.is_file():
        raise ReleaseError("The Unbound release verification key is not installed.")
    if not 0 < manifest.stat().st_size <= MAX_MANIFEST or signature.stat().st_size != 64:
        raise ReleaseError("The Unbound release signature or manifest has an invalid size.")
    try:
        data = json.loads(manifest.read_text("utf-8"), object_pairs_hook=distinct_fields)
    except (ValueError, UnicodeError, RecursionError):
        verify_signature(manifest, signature, key, openssl=openssl)
        raise ReleaseError("The signed Unbound release manifest is malformed.") from None
    chain = data.get("key_chain", []) if isinstance(data, dict) else []
    with tempfile.TemporaryDirectory(dir=manifest.parent) as directory:
        leaf, form = leaf_key(Path(directory), key, chain, openssl=openssl)
        verify_signature(manifest, signature, leaf, form, openssl=openssl)
    if len(chain) + 1 < minimum_generation:
        raise ReleaseError("The Unbound release uses an older signing key.")
    validate(data)
    return data


def validate(data):
    invalid = ReleaseError("The signed Unbound release manifest is not supported.")
    without_chain = {name: value for name, value in data.items() if name != "key_chain"} if isinstance(data, dict) else data
    if not fields(without_chain, "schema sequence app_version security_update notes engine addons "
                                "instructions_sha256 permissions_sha256"):
        raise invalid
    if (type(data["schema"]) is not int or data["schema"] != 1
            or type(data["sequence"]) is not int or not 1 <= data["sequence"] < 2**53
            or not matches(VERSION, data["app_version"])
            or type(data["security_update"]) is not bool
            or not isinstance(data["notes"], list) or not 1 <= len(data["notes"]) <= 20
            or any(not isinstance(note, str) or not 1 <= len(note) <= 500
                   or not note.isprintable() for note in data["notes"])):
        raise invalid
    engine = data["engine"]
    if not fields(engine, "version x86_64 aarch64") or not matches(VERSION, engine["version"]):
        raise invalid
    if any(not matches(HEX, digest) for digest in
           (engine["x86_64"], engine["aarch64"], data["instructions_sha256"], data["permissions_sha256"])):
        raise invalid
    addons = data["addons"]
    if not isinstance(addons, list) or len(addons) > 50:
        raise invalid
    ids, names = set(), set()
    for addon in addons:
        if (not fields(addon, "id version name sha256")
                or not matches(r"unbound\.[a-z0-9-]{1,64}", addon["id"])
                or not matches(VERSION, addon["version"])
                or not matches(r"unbound-opencode-[a-z0-9-]{1,64}-" + re.escape(addon["version"]) + r"\.tgz",
                               addon["name"])
                or not matches(HEX, addon["sha256"])
                or addon["id"] in ids or addon["name"] in names):
            raise invalid
        ids.add(addon["id"])
        names.add(addon["name"])


def is_new(release, installed_sequence, installed_engine):
    if release["sequence"] <= installed_sequence:
        return False
    if tuple(map(int, release["engine"]["version"].split("."))) < tuple(map(int, installed_engine.split("."))):
        raise ReleaseError("The signed Unbound release carries an older OpenCode version.")
    return True


def verify_asset(path, expected):
    with path.open("rb") as handle:
        actual = hashlib.file_digest(handle, "sha256").hexdigest()
    if not hmac.compare_digest(actual, expected):
        raise ReleaseError("An Unbound release file did not match its checksum.")


def download(url, path, limit):
    try:
        result = subprocess.run(
            ["/usr/bin/curl", "-qfLsS", "--proto", "=https", "--proto-redir", "=https",
             "--max-redirs", "5", "--connect-timeout", "15", "--max-time", "300",
             "--max-filesize", str(limit), "--output", path, url],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=310,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise ReleaseError("The Unbound release could not be downloaded.") from None
    if result.returncode or path.stat().st_size > limit:
        raise ReleaseError("The Unbound release could not be downloaded; check the connection and free disk space.")


def stage(directory, key, architecture, installed_sequence, installed_engine, generation, installed_metadata):
    if architecture not in ARCHIVES:
        raise ReleaseError("Unbound does not publish a server release for this computer.")
    if not key.is_file():
        raise ReleaseError("The Unbound release verification key is not installed.")
    manifest = directory / MANIFEST
    signature = directory / SIGNATURE
    index = f"{ORIGIN}/download/server-stable"
    download(f"{index}/{MANIFEST}", manifest, MAX_MANIFEST)
    download(f"{index}/{SIGNATURE}", signature, 64)
    release = read_verified(manifest, signature, key, generation)
    if not is_new(release, installed_sequence, installed_engine):
        return False
    installed_addons = json.loads(installed_metadata.read_text("utf-8"))["addons"]
    for addon in release["addons"]:
        before = installed_addons.get(addon["id"])
        if before is not None and tuple(map(int, addon["version"].split("."))) < tuple(map(int, before.split("."))):
            raise ReleaseError("The signed Unbound release carries an older starter add-on.")
    root = f"{ORIGIN}/download/server-v{release['sequence']}"
    engine_file = ARCHIVES[architecture]
    assets = [
        (engine_file, release["engine"][architecture], 256 * 1024 * 1024),
        ("new-workspace-instructions.md", release["instructions_sha256"], 1024 * 1024),
        ("new-workspace-permissions.json", release["permissions_sha256"], 1024 * 1024),
        *((addon["name"], addon["sha256"], 32 * 1024 * 1024) for addon in release["addons"]),
    ]
    for name, checksum, limit in assets:
        path = directory / name
        download(f"{root}/{name}", path, limit)
        verify_asset(path, checksum)
    (directory / "pins").write_text(
        f"{release['sequence']}\n{release['engine']['version']}\n{engine_file}\n"
        f"{release['engine'][architecture]}\n{release['instructions_sha256']}\n{release['permissions_sha256']}\n"
        f"{len(release.get('key_chain', [])) + 1}\n"
        + "".join(f"{a['id']} {a['version']} {a['sha256']} {a['name']}\n" for a in release["addons"]),
        encoding="ascii",
    )
    return True


def main():
    if len(sys.argv) != 8:
        return 1
    directory, key, architecture, sequence, engine, generation, metadata = sys.argv[1:]
    try:
        return 0 if stage(Path(directory), Path(key), architecture, int(sequence), engine,
                          int(generation), Path(metadata)) else 2
    except ReleaseError as error:
        print(error, file=sys.stderr)
    except (OSError, ValueError):
        print("Unbound couldn’t prepare the update; check free disk space and the installed release.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
