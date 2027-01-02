#!/usr/bin/env python3
"""Stage a public Unbound server release locally without publishing it."""
import argparse
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("unbound_server_release", HERE / "server_release.py")
release = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(release)

ED25519_DER = bytes.fromhex("302a300506032b6570032100")
INDEX_TAG = "server-stable"
MAX_CHAIN = 8
ROOT_KEY = "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-server-release-key.pem"
OPENSSL_CANDIDATES = (
    "/opt/homebrew/opt/openssl@3/bin/openssl",
    "/usr/local/opt/openssl@3/bin/openssl",
    "/opt/homebrew/bin/openssl",
    "/usr/local/bin/openssl",
)


class PackagingError(RuntimeError):
    pass


def openssl3(path):
    try:
        result = subprocess.run([str(path), "version"], stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0 and result.stdout.decode("ascii", "replace").startswith("OpenSSL 3.")


def resolve_openssl(environ=None):
    environment = os.environ if environ is None else environ
    override = environment.get("UNBOUND_OPENSSL")
    if override:
        if openssl3(override):
            return override
        raise PackagingError("UNBOUND_OPENSSL does not name a working OpenSSL 3 program.")
    candidates = [*OPENSSL_CANDIDATES, shutil.which("openssl"), "/usr/bin/openssl"]
    seen = set()
    for candidate in candidates:
        if not candidate or candidate in seen:
            continue
        seen.add(candidate)
        if openssl3(candidate):
            return candidate
    raise PackagingError("OpenSSL 3 was not found; install OpenSSL 3 or set UNBOUND_OPENSSL.")


def sha256_file(path):
    try:
        with path.open("rb") as handle:
            return hashlib.file_digest(handle, "sha256").hexdigest()
    except OSError:
        raise PackagingError("A release file could not be read.") from None


def regular_file(path, label):
    if not path.is_file() or path.is_symlink():
        raise PackagingError(f"{label} is missing or is not a regular file.")
    return path


def parse_installer(text):
    version = re.search(r"(?m)^version=([0-9]+\.[0-9]+\.[0-9]+)[ \t]*$", text)
    if not version or not release.matches(release.VERSION, version.group(1)):
        raise PackagingError("The installer does not declare one valid OpenCode version.")
    engine = {"version": version.group(1)}
    platform = {}
    for match in re.finditer(r"(?ms)^[ \t]*(x86_64|aarch64)\)[ \t]*\r?\n(.*?);;", text):
        arch, block = match.group(1), match.group(2)
        if arch in platform:
            raise PackagingError("The installer declares a platform more than once.")
        asset = re.search(r"(?m)^[ \t]*asset=([A-Za-z0-9._-]+)[ \t]*$", block)
        checksum = re.search(r"checksum=([0-9a-f]{64})", block)
        if not asset or not checksum or asset.group(1) != release.ARCHIVES[arch]:
            raise PackagingError("The installer has an incomplete OpenCode platform pin.")
        platform[arch] = checksum.group(1)
    if set(platform) != set(release.ARCHIVES):
        raise PackagingError("The installer must pin both Linux architectures.")
    engine.update(platform)
    instruction = re.search(r"(?m)^starter_instructions_checksum=([0-9a-f]{64})[ \t]*$", text)
    permission = re.search(r"(?m)^starter_permissions_checksum=([0-9a-f]{64})[ \t]*$", text)
    if not instruction or not permission:
        raise PackagingError("The installer is missing a starter file checksum.")
    block = re.search(r"(?ms)^starter_packages=\([ \t]*\r?\n(.*?)^[ \t]*\)[ \t]*$", text)
    if not block:
        raise PackagingError("The installer is missing its starter package list.")
    addons = []
    for raw in block.group(1).splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith('"') and line.endswith('"'):
            line = line[1:-1]
        row = line.split()
        if len(row) != 4:
            raise PackagingError("A starter package row in the installer is malformed.")
        package_id, package_version, checksum, name = row
        if not (release.matches(r"unbound\.[a-z0-9-]{1,64}", package_id)
                and release.matches(release.VERSION, package_version)
                and release.matches(release.HEX, checksum)
                and release.matches(r"unbound-opencode-[a-z0-9-]{1,64}-"
                                     + re.escape(package_version) + r"\.tgz", name)):
            raise PackagingError("A starter package row in the installer is malformed.")
        addons.append({"id": package_id, "version": package_version, "name": name, "sha256": checksum})
    if not addons or len(addons) > 50:
        raise PackagingError("The installer has an invalid number of starter packages.")
    if len({addon["id"] for addon in addons}) != len(addons) or \
            len({addon["name"] for addon in addons}) != len(addons):
        raise PackagingError("The installer repeats a starter package.")
    return {
        "engine": engine,
        "addons": addons,
        "instructions_sha256": instruction.group(1),
        "permissions_sha256": permission.group(1),
    }


def load_source(root):
    directory = root / "deploy/opencode/first-server"
    setup = directory / "setup.sh"
    site = directory / "site/unbound"
    try:
        setup_bytes = regular_file(setup, "The installer setup.sh").read_bytes()
        parser_source = setup_bytes.decode("utf-8")
    except (OSError, UnicodeError):
        raise PackagingError("The installer setup.sh could not be read.") from None
    pins = parse_installer(parser_source)
    if (site / "setup").is_symlink() or not (site / "setup").is_file() or \
            (site / "setup").read_bytes() != setup_bytes:
        raise PackagingError("The staged installer does not match setup.sh.")

    resources = root / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources"
    try:
        catalog_rows = json.loads(regular_file(resources / "stock-plugins.json", "The plugin catalog")
                                  .read_text("utf-8"))
        catalog = {row["id"]: row for row in catalog_rows if isinstance(row, dict) and "id" in row}
        swift = regular_file(root / "apple/OpenCodeKit/Sources/OpenCodeKit/OCNewWorkspace.swift",
                             "The Mac starter list").read_text("utf-8")
    except (OSError, ValueError, UnicodeError, TypeError):
        raise PackagingError("The Mac bundled resources could not be read.") from None
    match = re.search(r"static let plugins = \[(.*?)\]", swift, re.S)
    if not match:
        raise PackagingError("The Mac starter plugin list is missing.")
    mac_ids = re.findall(r'"([^"]+)"', match.group(1))
    if mac_ids != [addon["id"] for addon in pins["addons"]]:
        raise PackagingError("The Mac starter plugin list does not match the Linux installer.")

    files = {}
    for addon in pins["addons"]:
        entry = catalog.get(addon["id"])
        if not isinstance(entry, dict) or entry.get("version") != addon["version"] or \
                entry.get("pin") != addon["version"] or entry.get("bundleSHA256") != addon["sha256"] or \
                not str(entry.get("target", "")).endswith("@" + addon["version"]):
            raise PackagingError("The Mac plugin catalog does not match the Linux installer.")
        staged = regular_file(site / "packages" / addon["name"], "A staged starter package")
        bundled = regular_file(resources / addon["name"], "A Mac bundled starter package")
        try:
            same = staged.read_bytes() == bundled.read_bytes()
        except OSError:
            raise PackagingError("A starter package could not be read.") from None
        if not same or sha256_file(staged) != addon["sha256"]:
            raise PackagingError("A starter package does not match the installer and Mac resources.")
        files[addon["name"]] = staged
    for name, checksum in (("new-workspace-instructions.md", pins["instructions_sha256"]),
                           ("new-workspace-permissions.json", pins["permissions_sha256"])):
        staged = regular_file(site / "packages" / name, "A staged starter file")
        bundled = regular_file(resources / name, "A Mac bundled starter file")
        try:
            same = staged.read_bytes() == bundled.read_bytes()
        except OSError:
            raise PackagingError("A starter file could not be read.") from None
        if not same or sha256_file(staged) != checksum:
            raise PackagingError("A starter file does not match the installer and Mac resources.")
        files[name] = staged
    pins["files"] = files
    return pins


def load_engine(directory, pins):
    if not directory.is_dir():
        raise PackagingError("The OpenCode archives directory is missing.")
    paths = {}
    for arch in ("x86_64", "aarch64"):
        path = regular_file(directory / release.ARCHIVES[arch], "An OpenCode archive")
        if sha256_file(path) != pins["engine"][arch]:
            raise PackagingError("An OpenCode archive does not match the installer checksum.")
        paths[arch] = path
    return paths


def read_chain(path):
    try:
        chain = json.loads(regular_file(path, "The key chain").read_text("utf-8"),
                           object_pairs_hook=release.distinct_fields)
    except (OSError, ValueError, UnicodeError, TypeError):
        raise PackagingError("The key chain is not valid JSON.") from None
    if not isinstance(chain, list) or len(chain) > MAX_CHAIN:
        raise PackagingError("The key chain is invalid.")
    for link in chain:
        if not release.fields(link, "key signature") or \
                not release.matches(r"[A-Za-z0-9+/]{43}=", link["key"]) or \
                not release.matches(r"[A-Za-z0-9+/]{86}==", link["signature"]):
            raise PackagingError("The key chain is invalid.")
    return chain


def run_openssl(openssl, arguments, message):
    try:
        result = subprocess.run(
            [openssl, *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise PackagingError(message) from None
    if result.returncode:
        raise PackagingError(message)
    return result.stdout


def public_pem(openssl, path, public_only, message):
    arguments = ["pkey"] + (["-pubin"] if public_only else []) + ["-in", str(path), "-pubout"]
    output = run_openssl(openssl, arguments, message)
    try:
        text = output.decode("ascii")
        match = re.fullmatch(
            r"-----BEGIN PUBLIC KEY-----\n([A-Za-z0-9+/=\n]+)\n-----END PUBLIC KEY-----\n?",
            text,
        )
        if not match:
            raise ValueError
        der = base64.b64decode("".join(match.group(1).split()), validate=True)
    except (ValueError, UnicodeError):
        raise PackagingError(message) from None
    if len(der) != 44 or not der.startswith(ED25519_DER):
        raise PackagingError(message)
    return output, base64.b64encode(der[len(ED25519_DER):]).decode("ascii")


def sign_manifest(openssl, key, manifest, signature):
    run_openssl(
        openssl,
        ["pkeyutl", "-sign", "-inkey", str(key), "-rawin", "-in", str(manifest), "-out", str(signature)],
        "The server release manifest could not be signed with the Ed25519 key.",
    )
    if not signature.is_file() or signature.stat().st_size != 64:
        raise PackagingError("The server release signature has an invalid size.")


def check_manifest(openssl, manifest, signature, root_pem, chain):
    with tempfile.TemporaryDirectory(prefix="unbound-release-signature.") as directory:
        root_file = Path(directory) / "root.pem"
        root_file.write_bytes(root_pem)
        if chain:
            release.read_verified(manifest, signature, root_file, len(chain) + 1, openssl=openssl)
        else:
            release.read_verified(manifest, signature, root_file, openssl=openssl)


def stage_file(source, expected, destination):
    try:
        shutil.copyfile(source, destination)
        os.chmod(destination, 0o644)
    except OSError:
        raise PackagingError("A release file could not be staged.") from None
    if sha256_file(destination) != expected:
        raise PackagingError("A staged release file changed while it was being copied.")


def canonical_root(root, openssl):
    path = root / ROOT_KEY
    if not path.exists() and not path.is_symlink():
        return None
    regular_file(path, "The shipped server release root public key")
    return public_pem(openssl, path, True, "The shipped server release root public key is not Ed25519.")


def package_release(sequence, app_version, notes, security_update, opencode_archives,
                    output, signing_key, key_chain=None, root_public_key=None, root=None,
                    openssl=None, environ=None):
    if type(sequence) is not int or not 1 <= sequence < 2**53:
        raise PackagingError("The release sequence must be a positive whole number.")
    if not release.matches(release.VERSION, app_version):
        raise PackagingError("app-version must have three numeric components such as 0.1.0.")
    if type(security_update) is not bool:
        raise PackagingError("Choose whether this is a security update.")
    if not isinstance(notes, (list, tuple)) or not 1 <= len(notes) <= 20 or any(
            not isinstance(note, str) or not 1 <= len(note) <= 500 or not note.isprintable()
            for note in notes):
        raise PackagingError("Provide between 1 and 20 plain-text release notes of at most 500 characters.")

    openssl = resolve_openssl(environ) if openssl is None else openssl
    if not openssl3(openssl):
        raise PackagingError("The selected OpenSSL is not a working OpenSSL 3 program.")
    signing_key = Path(signing_key)
    output = Path(output)
    opencode_archives = Path(opencode_archives)
    if not signing_key.is_file():
        raise PackagingError("The signing key file is missing.")
    root_path = Path(root) if root is not None else HERE.parents[2]
    root_public_key = Path(root_public_key) if root_public_key is not None else None
    chain = read_chain(Path(key_chain)) if key_chain is not None else []
    if root_public_key is not None and not chain:
        raise PackagingError("--root-public-key is only used with a non-empty --key-chain.")
    if root_public_key is not None and not root_public_key.is_file():
        raise PackagingError("The root public key file is missing.")
    if output.exists() or output.is_symlink():
        raise PackagingError("Choose a new output directory; it must not exist yet.")

    signing_pem, signing_raw = public_pem(
        openssl, signing_key, False, "The signing key is not a usable Ed25519 key.")
    shipped = canonical_root(root_path, openssl)
    if chain:
        if shipped is not None:
            root_pem, root_raw = shipped
            if root_public_key is not None:
                _, supplied_raw = public_pem(
                    openssl, root_public_key, True, "The root public key is not a usable Ed25519 key.")
                if supplied_raw != root_raw:
                    raise PackagingError("The root public key does not match the shipped root key.")
        else:
            if root_public_key is None:
                raise PackagingError("--root-public-key is required with a non-empty --key-chain.")
            root_pem, _ = public_pem(
                openssl, root_public_key, True, "The root public key is not a usable Ed25519 key.")
    else:
        if shipped is not None:
            root_pem, root_raw = shipped
            if signing_raw != root_raw:
                raise PackagingError("The signing key does not match the shipped server release root key.")
        else:
            root_pem = signing_pem

    source = load_source(root_path)
    engines = load_engine(opencode_archives, source)
    data = {
        "schema": 1,
        "sequence": sequence,
        "app_version": app_version,
        "security_update": security_update,
        "notes": list(notes),
        "engine": source["engine"],
        "addons": source["addons"],
        "instructions_sha256": source["instructions_sha256"],
        "permissions_sha256": source["permissions_sha256"],
    }
    if chain:
        data["key_chain"] = chain
    try:
        release.validate(data)
    except release.ReleaseError as error:
        raise PackagingError(str(error)) from None

    payload = (json.dumps(data, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    if len(payload) > release.MAX_MANIFEST:
        raise PackagingError("The server release manifest is too large.")

    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = Path(tempfile.mkdtemp(prefix=f".{output.name}.", dir=output.parent))
    final = False
    try:
        os.chmod(temporary, 0o755)
        staged = []
        for arch in ("x86_64", "aarch64"):
            name = release.ARCHIVES[arch]
            stage_file(engines[arch], source["engine"][arch], temporary / name)
            staged.append(name)
        for name, checksum in (("new-workspace-instructions.md", source["instructions_sha256"]),
                               ("new-workspace-permissions.json", source["permissions_sha256"])):
            stage_file(source["files"][name], checksum, temporary / name)
            staged.append(name)
        for addon in source["addons"]:
            stage_file(source["files"][addon["name"]], addon["sha256"], temporary / addon["name"])
            staged.append(addon["name"])
        manifest = temporary / release.MANIFEST
        signature = temporary / release.SIGNATURE
        manifest.write_bytes(payload)
        os.chmod(manifest, 0o644)
        sign_manifest(openssl, signing_key, manifest, signature)
        os.chmod(signature, 0o644)
        check_manifest(openssl, manifest, signature, root_pem, chain)
        os.rename(temporary, output)
        final = True
    finally:
        if not final:
            shutil.rmtree(temporary, ignore_errors=True)

    return {
        "output": str(output),
        "release_tag": f"server-v{sequence}",
        "index_tag": INDEX_TAG,
        "release_assets": staged,
        "index_assets": [release.MANIFEST, release.SIGNATURE],
    }


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sequence", required=True, type=int, help="Monotonic server release sequence.")
    parser.add_argument("--app-version", required=True, help="Exact app release tested with this set, such as 0.1.0.")
    parser.add_argument("--notes", action="append", required=True, help="One plain-text note; repeat for more.")
    security = parser.add_mutually_exclusive_group(required=True)
    security.add_argument("--security-update", dest="security_update", action="store_true")
    security.add_argument("--no-security-update", dest="security_update", action="store_false")
    parser.add_argument("--opencode-archives", required=True, type=Path,
                        help="Directory holding both verified OpenCode Linux archives.")
    parser.add_argument("--output", "--out-dir", dest="output", required=True, type=Path,
                        help="New directory to receive the staged release.")
    parser.add_argument("--signing-key", required=True, type=Path,
                        help="Ed25519 private key used to sign the manifest.")
    parser.add_argument("--key-chain", type=Path,
                        help="JSON array of {key, signature} transitions, earliest successor first.")
    parser.add_argument("--root-public-key", type=Path,
                        help="Original Ed25519 root public PEM, if it differs from or is absent beside the app bundle.")
    return parser


def main(argv=None):
    arguments = build_parser().parse_args(argv)
    try:
        summary = package_release(
            arguments.sequence, arguments.app_version, arguments.notes, arguments.security_update,
            arguments.opencode_archives, arguments.output, arguments.signing_key,
            key_chain=arguments.key_chain, root_public_key=arguments.root_public_key,
        )
    except (PackagingError, release.ReleaseError) as error:
        print(error, file=sys.stderr)
        return 1
    except OSError:
        print("The server release could not be prepared; check the paths and free disk space.",
              file=sys.stderr)
        return 1
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
