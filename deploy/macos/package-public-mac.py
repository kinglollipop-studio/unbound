#!/usr/bin/env python3
"""Stage, build, notarize and package a public Developer ID Mac release of Unbound.

Everything project-specific is supplied through arguments or environment
variables. Signing requires an explicit bundle ID and no maintainer team,
path, repository address or signing account is built in. The Sparkle feed is
derived from UNBOUND_PUBLIC_REPO_URL in apple/UnboundApp/project.yml (or
--repo-url / UNBOUND_PUBLIC_REPO_URL). Requires Python 3.11+, macOS 27 SDK,
Xcode command line tools and XcodeGen for builds. Use "prepare --stage-only" to
inspect a staged project without signing or reading the Sparkle Keychain key.
"""

import argparse
import base64
import binascii
import hashlib
import json
import os
import plistlib
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urljoin, urlsplit

HERE = Path(__file__).resolve().parent
FETCH = runpy.run_path(str(HERE / "fetch-opencode.py"))

DEFAULT_BUNDLE_ID = "org.example.unbound"
DEFAULT_THEME_ALIAS = "candy"
DEFAULT_THEME_TITLE = "Candy"
SOURCE_TOOLS_STORAGE_PATH = "Unbound/Tools"
PUBLIC_APP_NAME = "Unbound for Mac.app"
DEFAULT_VERSION = "0.1.0"
DEFAULT_PUBLIC_AGENT = "MacTools/org.example.unbound.tools.plist"
OPENCODE_VERSION = FETCH["VERSION"]
OPENCODE_DIGESTS = {arch: digest for arch, (_, digest) in FETCH["ASSETS"].items()}
OPENCODE_LICENSE_NAME = FETCH["LICENSE_NAME"]
OPENCODE_LICENSE_SHA256 = FETCH["LICENSE_SHA256"]
SPARKLE_VERSION = "2.11.0"
SPARKLE_RELEASE = f"Sparkle-{SPARKLE_VERSION}.tar.xz"
SPARKLE_SHA256 = "34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"
MACOS_MINIMUM = "27.0"
VOICE_NOTICES = "LiveKitWebRTC-THIRD_PARTY_NOTICES.txt"
SPARKLE_NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
RELEASE_FILE = "Release.json"
OVERLAY_FILE = "PublicRelease.json"
REPO_URL_SETTING = "UNBOUND_PUBLIC_REPO_URL"
REPO_URL_INFO_KEY = "UnboundPublicRepoURL"
FEED_PATH = "/releases/latest/download/appcast.xml"
BUNDLE_ID = r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"
TEAM_ID = r"[A-Z0-9]{10}"
VERSION = r"[0-9]+(?:\.[0-9]+){0,2}"
BUILD = r"[0-9]*[1-9][0-9]*"
CONTENTS = {"Frameworks", "Helpers", "Info.plist", "Library", "MacOS", "PkgInfo", "Resources",
            "_CodeSignature", "embedded.provisionprofile", "CodeResources"}
WORKSPACE_FILES = ("new-workspace-experiments.json", "new-workspace-instructions.md",
                   "new-workspace-permissions.json", "stock-plugins.json")
IGNORED_SOURCE = {"Unbound.xcodeproj", "Personal", "Personal.json", "Updates.json", "Public.json",
                  "PublicRelease.json", "Release.json", "BuildProfile.local", "BuildProfile.local.json",
                  "DerivedData", "build", ".build", "Package.resolved.bak", "UpdateKit", "xcuserdata",
                  ".unbound-without-companions.yml", ".unbound-without-companions.json"}


class ReleaseError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def run_tool(*command, stderr=False):
    executable = str(command[0])
    if not executable.startswith("/"):
        executable = f"/usr/bin/{executable}"
    result = subprocess.run([executable, *map(str, command[1:])], capture_output=True, text=True, check=False)
    if result.returncode:
        error = result.stderr.strip() or result.stdout.strip()
        raise ReleaseError(f"{Path(executable).name} failed (exit {result.returncode}). {error}")
    return (result.stderr if stderr else result.stdout).strip()


def unsigned_helper_sha256(path):
    # Xcode changes the Mach-O signature on copy and export. Compare the payload
    # on a throwaway copy; the original must retain its signature for verification.
    with tempfile.TemporaryDirectory(prefix="unbound-helper.") as directory:
        copy = Path(directory) / "opencode"
        shutil.copyfile(path, copy)
        run_tool("codesign", "--remove-signature", str(copy))
        return sha256_file(copy)


def read_plist(path):
    with Path(path).open("rb") as source:
        return plistlib.load(source)


def read_plist_output(label, *command):
    output = run_tool(*command)
    require(bool(output), f"{label} returned no metadata.")
    return plistlib.loads(output.encode())


VOICE_FRAMEWORK = "LiveKitWebRTC.framework"
VOICE_LICENSE = "LiveKitWebRTC-LICENSE.txt"
VOICE_LICENSE_SHA256 = "d2784ca2e4bff2c4b38a489da1fc17b873fd84399fd96620436e5c460f207c75"
VOICE_INSTALL_NAME = f"@rpath/{VOICE_FRAMEWORK}/LiveKitWebRTC"
# With Hardened Runtime, macOS refuses these requests without asking unless the app itself has the entitlement.
# unbound-tools having it isn't enough: macOS judges its requests as Unbound's.
ACCESS_ENTITLEMENTS = {
    "NSMicrophoneUsageDescription": "com.apple.security.device.audio-input",
    "NSContactsUsageDescription": "com.apple.security.personal-information.addressbook",
    "NSAppleEventsUsageDescription": "com.apple.security.automation.apple-events",
}
BUNDLE_SUFFIXES = {".bundle", ".app", ".framework", ".xpc", ".plugin", ".appex"}
MACHO_HEADERS = {bytes.fromhex(value) for value in (
    "feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca",
)}
# Bun compiles JavaScript and loads native libraries outside the app's signature.
# These exceptions apply to OpenCode alone.
BUN_ENTITLEMENTS = {
    "com.apple.security.cs.allow-jit": True,
    "com.apple.security.cs.allow-unsigned-executable-memory": True,
    "com.apple.security.cs.disable-library-validation": True,
}
FORBIDDEN_PREFIXES = (".", "sparkle", "unboundaccount", "unboundenrollment", "unboundhub", "hubprofile")
FORBIDDEN_NAMES = {
    "updates.json", "updatekit", "duet-daemon", "opencode", "opencode-license.txt",
    "unbound chrome",
}


def access_entitlements(info):
    """The entitlements for everything the app's Info.plist says it will ask macOS for."""
    return {name: True for text, name in ACCESS_ENTITLEMENTS.items() if info.get(text)}


def version_parts(version):
    return tuple(map(int, (version + ".0.0").split(".")[:3]))


def run(tool, *args, stderr=False):
    return run_tool(tool, *args, stderr=stderr)


def check_macos_slice(path, arch, minimum_system, file_type):
    build = run("vtool", "-arch", arch, "-show-build", path)
    if re.search(r"^\s*platform\s+MACOS\s*$", build, re.MULTILINE):
        label = "minos"
    else:
        require(re.search(r"^\s*cmd\s+LC_VERSION_MIN_MACOSX\s*$", build, re.MULTILINE),
                f"{path.name} must target macOS.")
        label = "version"
    minimum = re.search(rf"^\s*{label}\s+([0-9]+(?:\.[0-9]+){{0,2}})\s*$", build, re.MULTILINE)
    require(minimum, f"Could not read the deployment target for {path.name}.")
    require(version_parts(minimum[1]) <= version_parts(minimum_system),
            f"{path.name} requires macOS {minimum[1]}, above the app minimum {minimum_system}.")
    header = run("otool", "-arch", arch, "-hv", path)
    require(file_type in header.split(), f"{path.name} has the wrong Mach-O file type.")


def linked_libraries(path, arch):
    dependencies = run("otool", "-arch", arch, "-L", path)
    return [line.strip().partition(" (")[0] for line in dependencies.splitlines()[1:]]


def check_libraries(path, arch, voice=False):
    dependencies = linked_libraries(path, arch)
    if voice:
        require(VOICE_INSTALL_NAME in dependencies, f"{path.name} must link the packaged LiveKitWebRTC.")
        dependencies.remove(VOICE_INSTALL_NAME)
    for dependency in dependencies:
        require(dependency.startswith(("/usr/lib/", "/System/Library/")),
                f"{path.name} links a non-system library {dependency!r}.")


def check_binary(path, arch, minimum_system, voice=False):
    require(run("lipo", "-archs", path).split() == [arch], f"{path.name} does not match {arch}.")
    check_macos_slice(path, arch, minimum_system, "EXECUTE")
    check_libraries(path, arch, voice=voice)


def is_executable(path):
    with path.open("rb") as file:
        return os.access(path, os.X_OK) or file.read(4) in MACHO_HEADERS


def check_voice_license(path):
    require(path.is_file() and not path.is_symlink()
            and hashlib.sha256(path.read_bytes()).hexdigest() == VOICE_LICENSE_SHA256,
            f"Expected the pinned {VOICE_LICENSE}.")


def check_voice_framework(contents, info):
    """Validate the versioned Xcode-embedded framework and its single expected executable."""
    framework = contents / "Frameworks" / VOICE_FRAMEWORK
    license_path = contents / "Resources" / VOICE_LICENSE
    if not info.get("NSMicrophoneUsageDescription") and not (framework.exists() or framework.is_symlink()):
        require(not (license_path.exists() or license_path.is_symlink()), f"Unexpected {VOICE_LICENSE}.")
        return None
    require(isinstance(info.get("NSMicrophoneUsageDescription"), str)
            and info["NSMicrophoneUsageDescription"].strip(),
            "The voice app must declare its microphone usage.")
    require(framework.is_dir() and not framework.is_symlink(), f"Expected {VOICE_FRAMEWORK}.")
    require(license_path.parent.is_dir() and not license_path.parent.is_symlink(), "Invalid app Resources directory.")
    check_voice_license(license_path)
    versions = framework / "Versions"
    version = versions / "A"
    for path in (versions, version, version / "Resources"):
        require(path.is_dir() and not path.is_symlink(), f"Expected a real {path.name} in {VOICE_FRAMEWORK}.")
    require({path.name for path in versions.iterdir()} == {"A", "Current"}, "Unexpected LiveKitWebRTC versions.")
    optional = {"Headers", "Modules"}
    expected = {"LiveKitWebRTC", "Resources"} | ({path.name for path in version.iterdir()} & optional)
    require({path.name for path in framework.iterdir()} == expected | {"Versions"}
            and {path.name for path in version.iterdir()} <= expected | {"_CodeSignature"},
            "Unexpected LiveKitWebRTC framework entries.")
    links = {framework / item: f"Versions/Current/{item}" for item in expected}
    links[versions / "Current"] = "A"
    for path, target in links.items():
        require(path.is_symlink() and os.readlink(path) == target and path.exists(),
                f"Unexpected LiveKitWebRTC link {path.name}.")
    binary = version / "LiveKitWebRTC"
    require(binary.is_file() and not binary.is_symlink() and os.access(binary, os.X_OK),
            "Expected the LiveKitWebRTC dynamic library.")
    resources = version / "Resources"
    require({path.name for path in resources.iterdir()} == {"Info.plist", "PrivacyInfo.xcprivacy"},
            "Unexpected LiveKitWebRTC resources.")
    for path in version.rglob("*"):
        name = path.name.casefold()
        require(not name.startswith(FORBIDDEN_PREFIXES) and name not in FORBIDDEN_NAMES
                and path.suffix.casefold() not in {".mobileprovision", ".provisionprofile"},
                f"Unexpected release file {path.name!r}.")
        require(not path.is_symlink() and (path.is_dir() or path.is_file()),
                f"Unexpected LiveKitWebRTC entry {path.name}.")
        if path.is_file() and path != binary:
            require(not is_executable(path), f"Unexpected executable in LiveKitWebRTC: {path.name}.")
        require(path.suffix.casefold() not in BUNDLE_SUFFIXES,
                f"Unexpected bundle in LiveKitWebRTC: {path.name}.")
    for name in expected & optional:
        require((version / name).is_dir(), f"Invalid LiveKitWebRTC {name}.")
    require(not (version / "_CodeSignature").exists() or (version / "_CodeSignature").is_dir(),
            "Invalid LiveKitWebRTC signature directory.")
    for filename in ("Info.plist", "PrivacyInfo.xcprivacy"):
        require((resources / filename).is_file(), f"Missing LiveKitWebRTC {filename}.")
    metadata = read_plist(resources / "Info.plist")
    require(isinstance(metadata, dict) and metadata.get("CFBundleIdentifier") == "io.livekit.LiveKitWebRTC"
            and metadata.get("CFBundlePackageType") == "FMWK"
            and metadata.get("CFBundleExecutable") == binary.name, "Unexpected LiveKitWebRTC framework identity.")
    app_binary = contents / "MacOS/Unbound"
    architectures = set(run("lipo", "-archs", binary).split())
    app_architectures = set(run("lipo", "-archs", app_binary).split())
    require(app_architectures and app_architectures <= architectures <= {"arm64", "x86_64"},
            "LiveKitWebRTC does not match the app architectures.")
    for arch in sorted(architectures):
        check_macos_slice(binary, arch, info["LSMinimumSystemVersion"], "DYLIB")
        require(run("otool", "-arch", arch, "-D", binary).splitlines()[1:] == [VOICE_INSTALL_NAME],
                "Unexpected LiveKitWebRTC install name.")
        check_libraries(binary, arch, voice=True)
    for arch in sorted(app_architectures):
        require(VOICE_INSTALL_NAME in linked_libraries(app_binary, arch),
                "Unbound must link the packaged LiveKitWebRTC.")
        commands = run("otool", "-arch", arch, "-l", app_binary)
        require(re.search(r"(?m)^\s*cmd LC_RPATH\n\s*cmdsize [0-9]+\n\s*"
                          r"path @executable_path/\.\./Frameworks \(offset [0-9]+\)$", commands),
                "Unbound must locate LiveKitWebRTC in Contents/Frameworks.")
    return binary


def outside_checkout(directory):
    return not any(os.path.lexists(path / ".git") for path in (Path(directory), *Path(directory).parents))


def read_project_repo_url(project_file):
    """Read UNBOUND_PUBLIC_REPO_URL from the base settings block of project.yml."""
    lines = Path(project_file).read_text(encoding="utf-8").splitlines()
    in_settings = False
    in_base = False
    for line in lines:
        if line.strip() and not line.startswith((" ", "\t")):
            in_settings = line.strip() == "settings:"
            in_base = False
            continue
        if not in_settings:
            continue
        if re.match(r"^  base:\s*(?:#.*)?$", line):
            in_base = True
            continue
        if in_base and line.strip() and not line.lstrip().startswith("#"):
            match = re.match(r"^    ([A-Za-z0-9_]+):\s*(.*)$", line)
            if match:
                if match.group(1) == REPO_URL_SETTING:
                    raw = match.group(2).strip()
                    if raw[:1] in ('"', "'"):
                        end = raw.find(raw[0], 1)
                        return raw[1:end] if end != -1 else raw[1:]
                    return raw.split(" #", 1)[0].strip()
            elif not line.startswith("      "):
                in_base = False
    return ""


def validate_repo_url(value):
    require(isinstance(value, str) and value,
            "The public repository address (--repo-url / UNBOUND_PUBLIC_REPO_URL) is empty. "
            "Set UNBOUND_PUBLIC_REPO_URL in apple/UnboundApp/project.yml or pass --repo-url; "
            "the public app cannot be prepared or packaged while the address is empty.")
    require(value == value.strip() and not any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in value),
            "UNBOUND_PUBLIC_REPO_URL must be a plain HTTPS URL with no spaces or control characters.")
    parts = urlsplit(value)
    require(parts.scheme == "https" and parts.hostname is not None
            and parts.username is None and parts.password is None
            and "@" not in parts.netloc and not parts.query and not parts.fragment
            and not parts.path.endswith("/appcast.xml"),
            "UNBOUND_PUBLIC_REPO_URL must be a plain HTTPS repository URL with no credentials, query or fragment.")
    base = value.rstrip("/")
    feed = base + FEED_PATH
    feed_parts = urlsplit(feed)
    require(feed_parts.scheme == "https" and feed_parts.hostname is not None
            and feed_parts.username is None and feed_parts.password is None
            and not feed_parts.query and not feed_parts.fragment
            and feed_parts.path.endswith("/releases/latest/download/appcast.xml")
            and feed_parts.path.endswith("/appcast.xml"),
            "The update feed derived from UNBOUND_PUBLIC_REPO_URL must be a plain HTTPS URL ending in /appcast.xml.")
    return base, feed


def resolve_repo_url(args, project_file=None):
    declared = read_project_repo_url(project_file) if project_file and Path(project_file).is_file() else ""
    supplied = [
        ("--repo-url", getattr(args, "repo_url", None) or ""),
        (REPO_URL_SETTING, os.environ.get(REPO_URL_SETTING) or ""),
        ("UNBOUND_PUBLIC_REPO_URL in apple/UnboundApp/project.yml", declared),
    ]
    resolved = []
    for label, value in supplied:
        if value:
            base, _ = validate_repo_url(value)
            resolved.append((label, base))
    if not resolved:
        return validate_repo_url("")
    require(len({base for _, base in resolved}) == 1,
            "The repository URL supplied with --repo-url, UNBOUND_PUBLIC_REPO_URL and "
            "UNBOUND_PUBLIC_REPO_URL in apple/UnboundApp/project.yml must agree; "
            "set that one build setting once.")
    return validate_repo_url(resolved[0][1])


def mac_identity(bundle_id):
    lower = bundle_id.lower()
    # Match OCBuildProfile.storageDirectory; Darwin's socket paths are short.
    digest = hashlib.sha256(lower.encode("ascii")).hexdigest()[:10]
    return f"UB-{digest}/Tools", f"unbound-{lower}"


def validate_config(args, project_file=None):
    def option(attr, env, default=None):
        return getattr(args, attr, None) or os.environ.get(env) or default

    stage_only = getattr(args, "stage_only", False)
    bundle = option("bundle_id", "UNBOUND_BUNDLE_ID", DEFAULT_BUNDLE_ID if stage_only else None)
    require(stage_only or (isinstance(bundle, str) and not bundle.lower().startswith("org.example.")),
            "Provide an explicit non-example bundle ID for a signed release.")
    require(isinstance(bundle, str) and re.fullmatch(BUNDLE_ID, bundle),
            "Provide a valid reverse-DNS bundle identifier.")
    team = option("team_id", "UNBOUND_TEAM_ID")
    require(isinstance(team, str) and re.fullmatch(TEAM_ID, team), "Provide a 10-character Apple team ID.")
    version = option("version", "UNBOUND_VERSION", DEFAULT_VERSION)
    require(isinstance(version, str) and re.fullmatch(VERSION, version),
            "Use a numeric app version such as 1.2.0.")
    build = str(option("build", "UNBOUND_BUILD", ""))
    require(re.fullmatch(BUILD, build), "Provide a positive integer build number.")
    repo_url, feed = resolve_repo_url(args, project_file)
    style = option("signing_style", "UNBOUND_SIGNING_STYLE", "automatic")
    require(style in ("automatic", "manual"), "Choose automatic or manual signing.")
    profile = option("provisioning_profile", "UNBOUND_PROVISIONING_PROFILE", "")
    require(isinstance(profile, str) and profile == profile.strip()
            and not re.search(r"[\x00-\x1f\x7f$]", profile), "Provide a valid provisioning profile specifier.")
    if style == "manual":
        require(profile, "Manual signing requires --provisioning-profile.")
    else:
        require(not profile,
                "--provisioning-profile is for manual signing; use automatic signing or choose manual.")
    identity = option("signing_identity", "UNBOUND_SIGNING_IDENTITY", "")
    require(isinstance(identity, str) and identity == identity.strip()
            and not re.search(r"[\x00-\x1f\x7f]", identity), "Provide a valid signing identity.")
    alias = option("theme_alias", "UNBOUND_THEME_ALIAS", DEFAULT_THEME_ALIAS)
    require(re.fullmatch(r"[A-Za-z0-9.-]+", alias) and alias not in ("unbound", "classic"),
            "Choose a theme alias other than unbound or classic.")
    title = option("theme_title", "UNBOUND_THEME_TITLE", DEFAULT_THEME_TITLE)
    require(isinstance(title, str) and title == title.strip() and 0 < len(title) <= 80
            and not re.search(r"[\x00-\x1f\x7f$]", title), "Choose a short theme title.")
    storage, scheme = mac_identity(bundle)
    require(option("tools_storage_path", "UNBOUND_TOOLS_STORAGE_PATH", storage) == storage,
            f"The public release uses its own isolated Mac tools storage: {storage}.")
    account = option("sparkle_account", "UNBOUND_SPARKLE_ACCOUNT", bundle + ".private")
    require(isinstance(account, str) and re.fullmatch(r"[A-Za-z0-9._-]+", account),
            "Choose a simple Sparkle key account name.")
    arch = option("arch", "UNBOUND_ARCH", "arm64")
    require(arch in OPENCODE_DIGESTS, "Choose arm64 or x86_64.")
    return {"bundleID": bundle, "teamID": team, "version": version, "build": build,
            "repoURL": repo_url, "feed": feed,
            "signingStyle": style, "provisioningProfile": profile, "signingIdentity": identity,
            "themeAlias": alias, "themeTitle": title, "toolsStoragePath": storage, "pairingScheme": scheme,
            "sparkleAccount": account, "arch": arch}


def validate_public_key(value):
    require(isinstance(value, str) and value, "Provide the Sparkle Ed25519 public key.")
    try:
        decoded = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ReleaseError("The Sparkle public key is not valid base64.") from error
    require(len(decoded) == 32, "The Sparkle public key must be a 32-byte Ed25519 key.")
    return value


def stage_package_manifest(source_manifest, destination):
    """Copy Package.swift for the app build without the test target whose sources are not staged."""
    manifest = Path(source_manifest).read_text(encoding="utf-8")
    require('.target(name: "OpenCodeKit"' in manifest,
            "Review apple/OpenCodeKit/Package.swift before staging a public release.")
    kept = []
    removed = 0
    for line in manifest.splitlines(keepends=True):
        if re.match(r"\s*\.testTarget\(", line):
            removed += 1
            continue
        kept.append(line)
    require(removed > 0, "The base OpenCodeKit Package.swift has no testTarget to omit from staging.")
    staged = re.sub(r",(\s*)\]", r"\1]", "".join(kept))
    require("testTarget" not in staged and '.target(name: "OpenCodeKit"' in staged,
            "Could not remove the OpenCodeKit test target cleanly from the staged Package.swift.")
    destination.write_text(staged, encoding="utf-8")


def copy_public_source(source_root, stage):
    source_root = Path(source_root).resolve(strict=True)
    app = source_root / "apple/UnboundApp"
    kit = source_root / "apple/OpenCodeKit"
    for path in (app / "project.yml", app / "Info.plist", app / "BuildAudience.json",
                 app / "CompanionFeatures.yml", app / DEFAULT_PUBLIC_AGENT,
                 app / "Resources/LiveKitWebRTC-LICENSE.txt", app / "Resources" / VOICE_NOTICES,
                 app / "Package.resolved", kit / "Package.swift",
                 kit / "Sources/OpenCodeKit/OCMacServer.swift"):
        require(path.is_file() and not path.is_symlink(),
                f"The public source copy is missing {path.relative_to(source_root)}.")
    project_text = (app / "project.yml").read_text()
    require(f'macOS: "{MACOS_MINIMUM}"' in project_text,
            "Review the Mac deployment target in apple/UnboundApp/project.yml.")
    require("BuildAudience.json" in project_text,
            "The base project.yml must include BuildAudience.json.")
    require(re.search(r"(?m)^    UNBOUND_PUBLIC_REPO_URL:\s*", project_text),
            "The base project.yml must declare UNBOUND_PUBLIC_REPO_URL under settings.base.")
    require((app / "Resources" / VOICE_NOTICES).stat().st_size > 0,
            "The public source copy needs the LiveKitWebRTC third-party notices.")
    resources = kit / "Sources/OpenCodeKit/Resources"
    for name in WORKSPACE_FILES:
        require((resources / name).is_file(), f"The public source copy is missing {name}.")
    base = read_plist(app / "Info.plist")
    require(isinstance(base, dict), "Invalid base Info.plist.")
    require(not any(key in base for key in ("UnboundRecapMCPAddress", "UnboundRecapDocumentationURL")),
            "The base Info.plist must not carry a built-in Recap server address.")
    require(not any(key.startswith("SU") for key in base), "The base Info.plist must not carry update settings.")
    require(base.get("UnboundPortableBuild") in (None, False),
            "The base Info.plist must not force portable mode.")
    if "UnboundPushTopic" in base:
        require(base["UnboundPushTopic"] in ("$(PRODUCT_BUNDLE_IDENTIFIER)", "$(UNBOUND_APP_BUNDLE_ID)", ""),
                "The base Info.plist must take UnboundPushTopic from the bundle identifier, "
                "not a hardcoded topic.")
    require(REPO_URL_INFO_KEY in base,
            "The base Info.plist must expose UnboundPublicRepoURL from $(UNBOUND_PUBLIC_REPO_URL).")
    require(base[REPO_URL_INFO_KEY] in ("$(UNBOUND_PUBLIC_REPO_URL)", ""),
            "The base Info.plist must take UnboundPublicRepoURL from $(UNBOUND_PUBLIC_REPO_URL), "
            "not a hardcoded repository address.")

    def ignore(directory, names):
        skipped = set()
        for name in names:
            if name in IGNORED_SOURCE or name.startswith(("BuildProfile.local", ".DS_Store")):
                skipped.add(name)
        return skipped

    shutil.copytree(app, stage / "apple/UnboundApp", symlinks=False, ignore=ignore)
    (stage / "apple/OpenCodeKit/Sources").mkdir(parents=True)
    shutil.copytree(kit / "Sources/OpenCodeKit", stage / "apple/OpenCodeKit/Sources/OpenCodeKit", symlinks=False)
    stage_package_manifest(kit / "Package.swift", stage / "apple/OpenCodeKit/Package.swift")
    return stage / "apple/UnboundApp"


def extract_opencode(archive_path, destination, arch, minimum_system, verify_binary=True):
    archive_path = Path(archive_path)
    expected = OPENCODE_DIGESTS[arch]
    require(sha256_file(archive_path) == expected,
            f"Archive does not match the stock OpenCode {OPENCODE_VERSION} {arch} ZIP. "
            f"See {FETCH['RELEASE_TAG']}.")
    with zipfile.ZipFile(archive_path) as archive:
        entries = archive.infolist()
        require(len(entries) == 1, "Expected exactly one file in the OpenCode ZIP.")
        entry = entries[0]
        require(entry.filename == "opencode" and entry.orig_filename == "opencode"
                and stat.S_ISREG(entry.external_attr >> 16) and entry.file_size > 0,
                "Expected a regular top-level opencode executable in the ZIP.")
        with archive.open(entry) as binary, destination.open("xb") as file:
            shutil.copyfileobj(binary, file)
    destination.chmod(0o755)
    if verify_binary:
        check_binary(destination, arch, minimum_system)
    return sha256_file(destination)


def stage_sparkle(distribution, project, personal):
    require(distribution.is_file() and not distribution.is_symlink(),
            f"Provide {SPARKLE_RELEASE} from the official Sparkle release.")
    require(sha256_file(distribution) == SPARKLE_SHA256,
            f"The Sparkle distribution does not match {SPARKLE_RELEASE}.")
    vendor = project / "UpdateKit"
    vendor.mkdir(mode=0o700)
    with distribution.open("rb") as file, tarfile.open(fileobj=file, mode="r:xz") as archive:
        archive.extractall(vendor, filter="data")
    for required in ("Sparkle.framework", "bin/generate_keys", "bin/sign_update", "LICENSE"):
        path = vendor / required
        require(path.exists() and not path.is_symlink(), f"The Sparkle distribution is missing {required}.")
    require((vendor / "Sparkle.framework").is_dir() and not (vendor / "Sparkle.framework").is_symlink()
            and (vendor / "bin/generate_keys").is_file() and (vendor / "bin/sign_update").is_file()
            and (vendor / "LICENSE").is_file(), "The Sparkle distribution has an unexpected layout.")
    (personal / "Sparkle-LICENSE.txt").write_bytes((vendor / "LICENSE").read_bytes())
    return vendor


def stage_launch_agent(project, config):
    base_path = project / DEFAULT_PUBLIC_AGENT
    base = read_plist(base_path)
    require(isinstance(base, dict) and base.get("BundleProgram") == "Contents/MacOS/unbound-tools"
            and base.get("KeepAlive") is True, "Unexpected public Mac tools LaunchAgent.")
    agent = {**base, "Label": config["bundleID"] + ".tools",
             "BundleProgram": "Contents/MacOS/unbound-tools", "KeepAlive": True}
    filename = f"{config['bundleID']}.tools.plist"
    (project / "Personal" / filename).write_bytes(plistlib.dumps(agent))
    return filename


def rewrite_build_audience(project, agent_filename):
    path = project / "BuildAudience.json"
    audience = json.loads(path.read_text())
    require(isinstance(audience, dict) and audience.get("include") == ["CompanionFeatures.yml"],
            "Start from the checked-in public BuildAudience.json with its CompanionFeatures include.")
    targets = audience.get("targets")
    require(isinstance(targets, dict) and isinstance(targets.get("Unbound"), dict),
            "Start from the public BuildAudience.json.")
    main = targets["Unbound"]
    sources = main.get("sources")
    properties = main.get("info", {}).get("properties", {})
    require(isinstance(properties, dict) and properties.get("UnboundPortableBuild") in (None, False)
            and properties.get("UnboundStorageNamespace") == "$(UNBOUND_APP_BUNDLE_ID)"
            and properties.get("UnboundMacToolsAgentPlist") == Path(DEFAULT_PUBLIC_AGENT).name
            and properties.get("UnboundMacToolsStoragePath") == SOURCE_TOOLS_STORAGE_PATH
            and isinstance(sources, list) and len(sources) == 1
            and isinstance(sources[0], dict) and sources[0].get("path") == DEFAULT_PUBLIC_AGENT,
            "Start from the checked-in public BuildAudience.json with its Mac tools LaunchAgent.")
    agent_source = {**sources[0], "path": f"Personal/{agent_filename}"}
    # The ready-made Mac app is generated without the iPhone/iPad/watch companion targets,
    # matching generate.sh --without-companions.
    audience.pop("include", None)
    targets["Unbound"] = {"sources": [agent_source], "info": {"properties": {}}}
    path.write_text(json.dumps(audience, indent=2) + "\n")


def overlay_document(config, agent_filename, properties, app_settings, tools_settings, notice_source):
    sources = [
        {"path": "Personal/OpenCode-LICENSE.txt", "buildPhase": "resources"},
        {"path": "Personal/Sparkle-LICENSE.txt", "buildPhase": "resources"},
    ]
    if notice_source:
        sources.append({"path": "Resources/" + VOICE_NOTICES, "buildPhase": "resources"})
    sources.append({
        "path": "Personal/opencode", "type": "file", "attributes": ["CodeSignOnCopy"],
        "buildPhase": {"copyFiles": {"destination": "wrapper", "subpath": "Contents/Helpers"}},
    })
    return {
        "include": ["project.yml"],
        "settings": {"base": {"UNBOUND_APP_BUNDLE_ID": config["bundleID"],
                              "UNBOUND_PUBLIC_REPO_URL": config["repoURL"],
                              "UNBOUND_PAIRING_URL_SCHEME": config["pairingScheme"]}},
        "targets": {
            "Unbound": {
                "sources": sources,
                "info": {"path": "Info.plist", "properties": properties},
                "settings": {"base": app_settings},
                "dependencies": [{"framework": "UpdateKit/Sparkle.framework", "embed": True, "codeSign": True}],
            },
            "UnboundTools": {"settings": {"base": tools_settings}},
        },
    }


def prepare(args):
    require(args.stage is not None, "Provide a fresh output directory with --stage or UNBOUND_STAGE.")
    stage = Path(args.stage).resolve()
    require(not os.path.lexists(stage), "Choose a fresh stage directory that does not exist yet.")
    require(stage.parent.is_dir(), "The stage parent directory must already exist.")
    require(outside_checkout(stage), "Use a disposable stage outside the Git checkout.")
    source_root = Path(args.source_root or HERE.parents[1]).resolve(strict=True)
    config = validate_config(args, source_root / "apple/UnboundApp/project.yml")
    for path in (args.opencode_zip, args.opencode_license, args.sparkle):
        require(path.is_file() and not path.is_symlink(), f"Provide {path} as a regular file.")
    public_key = validate_public_key(args.sparkle_public_key) if args.sparkle_public_key else None
    if args.stage_only:
        require(public_key is not None, "--stage-only requires --sparkle-public-key with a fixture key.")
    license_bytes = args.opencode_license.read_bytes()
    require(hashlib.sha256(license_bytes).hexdigest() == OPENCODE_LICENSE_SHA256,
            f"OpenCode LICENSE does not match the v{OPENCODE_VERSION} source release.")

    stage.mkdir(mode=0o700)
    try:
        project = copy_public_source(source_root, stage)
        personal = project / "Personal"
        personal.mkdir(mode=0o700)
        original_info = read_plist(project / "Info.plist")
        (personal / OPENCODE_LICENSE_NAME).write_bytes(license_bytes)
        verify_binary = (not args.stage_only) or sys.platform == "darwin"
        if args.stage_only and not verify_binary:
            print("Skipped Mach-O inspection of the bundled OpenCode helper on non-macOS.", file=sys.stderr)
        helper_digest = extract_opencode(args.opencode_zip, personal / "opencode", config["arch"],
                                         MACOS_MINIMUM, verify_binary=verify_binary)
        (personal / "OpenCode.entitlements").write_bytes(plistlib.dumps(BUN_ENTITLEMENTS))
        app_entitlements = {"keychain-access-groups": ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)"]}
        app_entitlements |= access_entitlements(original_info)
        (personal / "Unbound.entitlements").write_bytes(plistlib.dumps(app_entitlements))
        if not args.stage_only:
            run_tool("codesign", "--force", "--sign", "-", "--options", "runtime", "--timestamp=none",
                     "--entitlements", str(personal / "OpenCode.entitlements"), str(personal / "opencode"))
            unsigned_helper_digest = unsigned_helper_sha256(personal / "opencode")

        vendor = stage_sparkle(args.sparkle, project, personal)
        if args.stage_only:
            public = public_key
        else:
            looked_up = run_tool(str(vendor / "bin/generate_keys"), "--account", config["sparkleAccount"], "-p")
            require(public_key is None or public_key == looked_up,
                    "The supplied Sparkle public key does not match the Sparkle account in the Keychain.")
            public = validate_public_key(looked_up)

        agent_filename = stage_launch_agent(project, config)
        rewrite_build_audience(project, agent_filename)
        project_text = (project / "project.yml").read_text()
        notice_source = VOICE_NOTICES not in project_text
        properties = {
            "LSApplicationCategoryType": "public.app-category.productivity",
            "UnboundStorageNamespace": config["bundleID"],
            "UnboundIsolatedMacStorage": True,
            "UnboundDisableMacChromeBridge": True,
            "UnboundPushTopic": config["bundleID"],
            "UnboundMacToolsAgentPlist": agent_filename,
            "UnboundMacToolsStoragePath": config["toolsStoragePath"],
            "UnboundCustomThemeStorageAlias": config["themeAlias"],
            "UnboundCustomThemeTitle": config["themeTitle"],
            REPO_URL_INFO_KEY: config["repoURL"],
            "SUFeedURL": config["feed"],
            "SUPublicEDKey": public,
            "SURequireSignedFeed": True,
            "SURequireFeedBundleIdentifier": True,
            "SUVerifyUpdateBeforeExtraction": True,
            "SUEnableAutomaticChecks": True,
            "SUAllowsAutomaticUpdates": True,
            "SUAutomaticallyUpdate": True,
            "SUSendProfileInfo": False,
        }
        style = "Manual" if config["signingStyle"] == "manual" else "Automatic"
        app_settings = {
            "ENABLE_HARDENED_RUNTIME": "YES",
            "ARCHS[sdk=macosx*]": config["arch"],
            "CODE_SIGN_ENTITLEMENTS[sdk=macosx*]": "Personal/Unbound.entitlements",
            "DEVELOPMENT_TEAM": config["teamID"],
            "CODE_SIGN_STYLE": style,
            "MARKETING_VERSION": config["version"],
            "CURRENT_PROJECT_VERSION": config["build"],
        }
        tools_settings = {
            "DEVELOPMENT_TEAM": config["teamID"],
            "CODE_SIGN_STYLE": style,
            "MARKETING_VERSION": config["version"],
            "CURRENT_PROJECT_VERSION": config["build"],
        }
        if config["provisioningProfile"]:
            app_settings["PROVISIONING_PROFILE_SPECIFIER"] = config["provisioningProfile"]
        if config["signingIdentity"]:
            app_settings["CODE_SIGN_IDENTITY"] = config["signingIdentity"]
            tools_settings["CODE_SIGN_IDENTITY"] = config["signingIdentity"]
        (project / OVERLAY_FILE).write_text(json.dumps(
            overlay_document(config, agent_filename, properties, app_settings, tools_settings, notice_source)))
        export_options = {
            "destination": "export", "method": "developer-id", "signingStyle": config["signingStyle"],
            "teamID": config["teamID"], "manageAppVersionAndBuildNumber": False,
        }
        if config["provisioningProfile"]:
            export_options["provisioningProfiles"] = {config["bundleID"]: config["provisioningProfile"]}
        (stage / "ExportOptions.plist").write_bytes(plistlib.dumps(export_options))
        metadata = {**config, "sparklePublicKey": public, "sparkleVersion": SPARKLE_VERSION,
                    "sparkleSHA256": SPARKLE_SHA256, "opencodeVersion": OPENCODE_VERSION,
                    "opencodeArchiveSHA256": OPENCODE_DIGESTS[config["arch"]],
                    "opencodeLicenseSHA256": OPENCODE_LICENSE_SHA256,
                    "opencodeSHA256": helper_digest}
        if not args.stage_only:
            metadata["opencodeUnsignedSHA256"] = unsigned_helper_digest
        (stage / RELEASE_FILE).write_text(json.dumps(metadata, indent=2) + "\n")
        (stage / RELEASE_FILE).chmod(0o600)

        try:
            subprocess.run(["xcodegen", "generate", "--spec", OVERLAY_FILE], cwd=project, check=True)
        except (OSError, subprocess.CalledProcessError) as error:
            raise ReleaseError(f"Could not generate the Xcode project: {error}") from error
        expected = {**original_info, **properties}
        require(read_plist(project / "Info.plist") == expected,
                "Generated Mac metadata differs from the base project and requested release settings.")
    except BaseException:
        shutil.rmtree(stage, ignore_errors=True)
        raise
    print(stage)
    return stage


# ----- Final app validation and update packaging -----

def check_workspace_resources(contents):
    bundle = contents / "Resources/OpenCodeKit_OpenCodeKit.bundle"
    require(bundle.is_dir() and not bundle.is_symlink(), "The app is missing its compiled OpenCodeKit resources.")
    files = {path.name: path for path in bundle.rglob("*") if path.is_file() and not path.is_symlink()}
    for name in WORKSPACE_FILES:
        require(name in files, f"The app is missing its workspace resource {name}.")
    try:
        catalog = json.loads(files["stock-plugins.json"].read_text())
    except (OSError, ValueError) as error:
        raise ReleaseError("The app's stock plugin catalog could not be read.") from error
    require(isinstance(catalog, list), "Invalid stock plugin catalog.")
    expected_archives = set()
    for entry in catalog:
        if not isinstance(entry, dict) or not isinstance(entry.get("id"), str):
            continue
        if not entry["id"].startswith("unbound.") or "bundleSHA256" not in entry:
            continue
        version = entry.get("pin") or entry.get("version")
        require(isinstance(version, str) and version, f"The app's plugin catalog has no version for {entry['id']}.")
        archive = f"unbound-opencode-{entry['id'].removeprefix('unbound.')}-{version}.tgz"
        expected_archives.add(archive)
        require(archive in files, f"The app is missing the bundled plugin archive {archive}.")
    archives = {name for name in files if name.startswith("unbound-opencode-") and name.endswith(".tgz")}
    require(archives == expected_archives,
            "The app's bundled plugin archives do not match its stock plugin catalog.")


def check_sparkle_framework(framework):
    require(not framework.parent.is_symlink() and framework.is_dir() and not framework.is_symlink(),
            "Expected Sparkle.framework in Contents/Frameworks.")
    info = read_plist(framework / "Resources/Info.plist")
    require(info.get("CFBundleIdentifier") == "org.sparkle-project.Sparkle"
            and info.get("CFBundleShortVersionString") == SPARKLE_VERSION,
            f"Expected embedded Sparkle {SPARKLE_VERSION}.")
    sparkle = framework / "Versions/B"
    require(sparkle.is_dir() and not sparkle.is_symlink(), "Expected Sparkle's versioned framework.")
    return sparkle


def check_bundle_code(app, config, require_ticket=True):
    app = Path(app)
    require(app.is_dir() and app.suffix == ".app" and not app.is_symlink(), "Provide the built Mac .app.")
    require(not (app / "Contents").is_symlink(), "Expected a standalone Mac app.")
    contents = app.resolve(strict=True) / "Contents"
    require(contents.is_dir(), "Invalid app Contents directory.")
    require({path.name for path in contents.iterdir()} <= CONTENTS, "Unexpected top-level app contents.")
    ticket = contents / "CodeResources"
    if require_ticket:
        require(ticket.is_file() and not ticket.is_symlink(),
                "The app lacks Apple's notarization ticket. Notarize and staple it first.")
    else:
        require(not ticket.is_symlink() and (not ticket.exists() or ticket.is_file()),
                "Expected the notarization ticket to be a plain file.")
    plist_path = contents / "Info.plist"
    require(plist_path.is_file() and not plist_path.is_symlink(), "Expected the app Info.plist.")
    info = read_plist(plist_path)
    require(isinstance(info, dict), "Invalid app metadata.")
    require(info.get("CFBundleIdentifier") == config["bundleID"]
            and info.get("CFBundlePackageType") == "APPL" and info.get("CFBundleExecutable") == "Unbound",
            "Unexpected app identity.")
    require(info.get("CFBundleVersion") == config["build"]
            and info.get("CFBundleShortVersionString") == config["version"],
            "The app version or build does not match the staged release configuration.")
    require(isinstance(info.get("LSMinimumSystemVersion"), str)
            and re.fullmatch(VERSION, info["LSMinimumSystemVersion"]), "Invalid LSMinimumSystemVersion.")
    for key in ("SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction"):
        require(info.get(key) is True, f"{key} must be enabled.")
    for key in ("SUEnableAutomaticChecks", "SUAllowsAutomaticUpdates", "SUAutomaticallyUpdate"):
        require(info.get(key) is True, f"{key} must enable automatic updates by default.")
    repo_url, feed = validate_repo_url(config.get("repoURL"))
    require(feed == config.get("feed"),
            "The release configuration's update feed is not derived from UNBOUND_PUBLIC_REPO_URL.")
    require(info.get("SUFeedURL") == feed,
            "The app's SUFeedURL must be derived from UNBOUND_PUBLIC_REPO_URL and match the release configuration.")
    require(info.get(REPO_URL_INFO_KEY) == repo_url,
            "The app's UnboundPublicRepoURL must match UNBOUND_PUBLIC_REPO_URL in the release configuration.")
    require(not any(key in info for key in ("UnboundRecapMCPAddress", "UnboundRecapDocumentationURL")),
            "The public release must not carry a built-in Recap server address.")
    require(info.get("UnboundStorageNamespace") == config["bundleID"]
            and info.get("UnboundIsolatedMacStorage") is True, "The app must isolate its Mac storage.")
    require(info.get("UnboundDisableMacChromeBridge") is True,
            "The app must not register the shared native Chrome host.")
    schemes = info.get("CFBundleURLTypes")
    require(isinstance(schemes, list) and len(schemes) == 1 and isinstance(schemes[0], dict)
            and schemes[0].get("CFBundleURLSchemes") == [config["pairingScheme"]],
            "The app must register only its own pairing URL scheme.")
    require(info.get("UnboundPushTopic") in (None, config["bundleID"]),
            "UnboundPushTopic must be omitted or equal the bundle identifier.")
    require(info.get("UnboundPortableBuild") in (None, False),
            "The ready-made app must not be a portable source build.")
    require(info.get("UnboundCustomThemeStorageAlias") == config["themeAlias"]
            and info.get("UnboundCustomThemeTitle") == config["themeTitle"],
            "The app theme does not match the release configuration.")
    agent_name = f"{config['bundleID']}.tools.plist"
    require(info.get("UnboundMacToolsAgentPlist") == agent_name, "The Mac tools LaunchAgent is not configured.")
    require(info.get("UnboundMacToolsStoragePath") == config["toolsStoragePath"],
            "The Mac tools storage path is not configured.")
    agent = contents / "Library/LaunchAgents" / agent_name
    require(agent.is_file() and not agent.is_symlink(), "The app is missing its Mac tools LaunchAgent.")
    agent_data = read_plist(agent)
    require(agent_data.get("Label") == config["bundleID"] + ".tools"
            and agent_data.get("BundleProgram") == "Contents/MacOS/unbound-tools"
            and agent_data.get("KeepAlive") is True, "Unexpected Mac tools LaunchAgent contents.")
    require(not (contents / "Library").is_symlink()
            and {path for path in (contents / "Library").rglob("*") if not path.is_dir()} == {agent},
            "Expected only Unbound's launch agent in Library.")

    helpers = contents / "Helpers"
    engine = helpers / "opencode"
    require(helpers.is_dir() and not helpers.is_symlink()
            and {path.name for path in helpers.iterdir()} == {"opencode"}, "Expected the bundled OpenCode helper.")
    require(engine.is_file() and not engine.is_symlink() and os.access(engine, os.X_OK),
            "The bundled OpenCode helper is missing or not executable.")
    expected_helper = config.get("opencodeUnsignedSHA256")
    require(isinstance(expected_helper, str) and unsigned_helper_sha256(engine) == expected_helper,
            f"The bundled OpenCode helper does not match the pinned stock OpenCode {OPENCODE_VERSION} binary.")
    licenses = {
        OPENCODE_LICENSE_NAME: config.get("opencodeLicenseSHA256", OPENCODE_LICENSE_SHA256),
        VOICE_LICENSE: VOICE_LICENSE_SHA256,
    }
    for name, digest in licenses.items():
        license_path = contents / "Resources" / name
        require(license_path.is_file() and not license_path.is_symlink()
                and sha256_file(license_path) == digest,
                f"Expected the pinned {name} in the app resources.")
    for name in (VOICE_NOTICES, "Sparkle-LICENSE.txt"):
        notice = contents / "Resources" / name
        require(notice.is_file() and not notice.is_symlink() and notice.stat().st_size > 0,
                f"The app is missing its {name} resource.")
    check_workspace_resources(contents)

    binaries = contents / "MacOS"
    tools = binaries / "unbound-tools"
    require({path.name for path in binaries.iterdir()} == {"Unbound", "unbound-tools"}
            and (binaries / "Unbound").is_file() and not (binaries / "Unbound").is_symlink()
            and os.access(binaries / "Unbound", os.X_OK)
            and tools.is_file() and not tools.is_symlink() and os.access(tools, os.X_OK),
            "Expected the built Unbound and unbound-tools executables.")
    frameworks = contents / "Frameworks"
    framework = frameworks / "Sparkle.framework"
    require(not frameworks.is_symlink() and frameworks.is_dir()
            and framework in set(frameworks.iterdir())
            and {path.name for path in frameworks.iterdir()} <= {framework.name, VOICE_FRAMEWORK},
            "Expected only Sparkle and the voice framework in Frameworks.")
    sparkle = check_sparkle_framework(framework)
    voice = check_voice_framework(contents, info)
    voice_framework = frameworks / VOICE_FRAMEWORK
    executables = {
        engine, binaries / "Unbound", tools, sparkle / "Sparkle", sparkle / "Autoupdate",
        sparkle / "Updater.app/Contents/MacOS/Updater",
        sparkle / "XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
        sparkle / "XPCServices/Installer.xpc/Contents/MacOS/Installer",
    }
    bundles = {
        framework, voice_framework, contents / "Resources/OpenCodeKit_OpenCodeKit.bundle",
        sparkle / "Updater.app", sparkle / "XPCServices/Downloader.xpc", sparkle / "XPCServices/Installer.xpc",
    }
    for path in contents.rglob("*"):
        if voice and voice_framework in path.parents:
            continue
        if path.is_symlink():
            require(framework in path.parents and not path.readlink().is_absolute()
                    and path.resolve(strict=True).is_relative_to(framework),
                    "Only relative links within Sparkle are permitted.")
        elif path.is_file():
            require(path in executables or not is_executable(path),
                    f"Unexpected executable {path.name}.")
        else:
            require(path.is_dir(), f"Unexpected bundle entry {path.name}.")
            require(path.suffix.casefold() not in BUNDLE_SUFFIXES or path in bundles,
                    f"Unexpected bundle {path.name}.")
    return info


def verify_keychain_profile(app, config, access=()):
    app = Path(app)
    profile = app / "Contents/embedded.provisionprofile"
    require(profile.is_file() and not profile.is_symlink(), "The app lacks a Developer ID provisioning profile.")
    bundle_id, team = config["bundleID"], config["teamID"]
    app_id = f"{team}.{bundle_id}"
    signature = read_plist_output("Paired Keychain entitlement verification", "codesign",
                                  "--display", "--entitlements", ":-", "--xml", str(app))
    require(signature.get("com.apple.application-identifier") == app_id
            and signature.get("com.apple.developer.team-identifier") == team
            and signature.get("keychain-access-groups") == [app_id],
            "The signed app must use its own paired Keychain group.")
    for entitlement in access:
        require(signature.get(entitlement) is True,
                f"The app asks for access that macOS refuses without the entitlement {entitlement}.")
    require(not signature.get("aps-environment"),
            "The Mac app must not carry an APNs entitlement; push alerts are iPhone and iPad only.")
    require(not any(signature.get(key) for key in BUN_ENTITLEMENTS),
            "The app must retain Hardened Runtime library protections.")
    claims = read_plist_output("Developer ID provisioning profile verification", "security",
                               "cms", "-D", "-i", str(profile))
    granted = claims.get("Entitlements", {})
    expiry = claims.get("ExpirationDate")
    groups = granted.get("keychain-access-groups", [])
    require(team in claims.get("TeamIdentifier", []) and "OSX" in claims.get("Platform", [])
            and claims.get("ProvisionsAllDevices") is True and not claims.get("ProvisionedDevices")
            and isinstance(expiry, datetime) and expiry > datetime.now(timezone.utc).replace(tzinfo=None)
            and granted.get("com.apple.application-identifier") == app_id
            and any(group in groups for group in (app_id, f"{team}.*")),
            "The Developer ID profile must authorize the paired Keychain group on any Mac.")


def verify_signatures(app, config, info):
    app = Path(app)
    bundle_id, team = config["bundleID"], config["teamID"]
    requirement = f'anchor apple generic and identifier "{bundle_id}" and certificate leaf[subject.OU] = "{team}"'
    run_tool("codesign", "--verify", "--strict", "--deep", f"-R={requirement}", str(app))
    helper = app / "Contents/Helpers/opencode"
    helper_requirement = f'anchor apple generic and certificate leaf[subject.OU] = "{team}"'
    run_tool("codesign", "--verify", "--strict", f"-R={helper_requirement}", str(helper))
    details = run_tool("codesign", "--display", "--verbose=4", str(helper), stderr=True)
    require(re.search(r"^flags=.*\bruntime\b", details, re.MULTILINE)
            and re.search(rf"^TeamIdentifier={re.escape(team)}$", details, re.MULTILINE),
            "The bundled OpenCode helper must be signed by the app team with Hardened Runtime.")
    entitlements = read_plist_output("Bundled OpenCode helper entitlements", "codesign",
                                     "--display", "--entitlements", ":-", "--xml", str(helper))
    require(all(entitlements.get(key) is True for key in BUN_ENTITLEMENTS),
            "The bundled OpenCode helper is missing its Bun entitlements.")
    sparkle = app / "Contents/Frameworks/Sparkle.framework"
    sparkle_requirement = (f'anchor apple generic and identifier "org.sparkle-project.Sparkle"'
                           f' and certificate leaf[subject.OU] = "{team}"')
    run_tool("codesign", "--verify", "--strict", f"-R={sparkle_requirement}", str(sparkle))
    if info.get("NSMicrophoneUsageDescription"):
        voice_requirement = (f'anchor apple generic and identifier "io.livekit.LiveKitWebRTC"'
                             f' and certificate leaf[subject.OU] = "{team}"')
        run_tool("codesign", "--verify", "--strict", f"-R={voice_requirement}",
                 str(app / "Contents/Frameworks" / VOICE_FRAMEWORK))


def read_release(stage):
    stage = Path(stage).resolve(strict=True)
    require(stage.is_dir() and outside_checkout(stage), "Use the disposable release stage.")
    path = stage / RELEASE_FILE
    require(path.is_file() and not path.is_symlink(), "This stage has no release configuration; run prepare first.")
    config = json.loads(path.read_text())
    require(isinstance(config, dict), "The release configuration is incomplete.")
    required = ("bundleID", "teamID", "version", "build", "signingStyle", "themeAlias",
                "themeTitle", "toolsStoragePath", "pairingScheme", "sparkleAccount", "sparklePublicKey", "arch",
                "opencodeSHA256", "opencodeLicenseSHA256")
    require(all(isinstance(config.get(key), str) and config[key] for key in required),
            "The release configuration is incomplete.")
    require(re.fullmatch(BUNDLE_ID, config["bundleID"])
            and not config["bundleID"].lower().startswith("org.example."),
            "Provide an explicit non-example bundle ID for a signed release.")
    require((config["toolsStoragePath"], config["pairingScheme"]) == mac_identity(config["bundleID"]),
            "The release configuration's Mac tools storage or pairing URL scheme is not isolated.")
    repo_url, feed = validate_repo_url(config.get("repoURL"))
    require(config.get("repoURL") == repo_url and config.get("feed") == feed,
            "The release configuration's update feed is not derived from UNBOUND_PUBLIC_REPO_URL.")
    digest = config.get("opencodeUnsignedSHA256")
    require(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest),
            "Run prepare again without --stage-only to record the unsigned OpenCode helper digest.")
    return stage, config


def archive_release(args):
    stage, config = read_release(args.stage)
    project = stage / "apple/UnboundApp"
    require((project / "Unbound.xcodeproj").is_dir(), "Run prepare first to generate the Xcode project.")
    home = str(Path.home())
    flags = (f"$(inherited) -file-prefix-map {stage}=Unbound -debug-prefix-map {stage}=Unbound "
             f"-file-prefix-map {home}=UnboundHome")
    run_tool("xcodebuild", "-project", str(project / "Unbound.xcodeproj"), "-scheme", "Unbound",
             "-configuration", "Release", "-destination", "generic/platform=macOS",
             f"ARCHS={config['arch']}", "ONLY_ACTIVE_ARCH=YES",
             "-derivedDataPath", str(stage / "DerivedData"), "-archivePath", str(stage / "Unbound.xcarchive"),
             f"OTHER_SWIFT_FLAGS={flags}", "archive")
    require((stage / "Unbound.xcarchive").is_dir(), "xcodebuild did not write the archive.")
    print(stage / "Unbound.xcarchive")


def export_release(args):
    stage, config = read_release(args.stage)
    archive = stage / "Unbound.xcarchive"
    require(archive.is_dir(), "Build the archive first.")
    export = stage / "Export"
    require(not export.exists(), "Choose a fresh stage for each export.")
    command = ["xcodebuild", "-exportArchive", "-archivePath", str(archive),
               "-exportOptionsPlist", str(stage / "ExportOptions.plist"), "-exportPath", str(export)]
    if config["signingStyle"] == "automatic":
        command.append("-allowProvisioningUpdates")
    run_tool(*command)
    apps = sorted(path for path in export.iterdir() if path.suffix == ".app")
    require(len(apps) == 1 and apps[0].name == "Unbound.app", "Expected the exported Unbound.app.")
    # Give Finder a different filename too: moving the downloaded app into
    # Applications must not offer to replace an existing Unbound.app.
    public_app = export / PUBLIC_APP_NAME
    apps[0].rename(public_app)
    print(public_app)


def notarize_release(args):
    stage, config = read_release(args.stage)
    app = stage / "Export" / PUBLIC_APP_NAME
    require(app.is_dir() and not app.is_symlink(), "Export the Developer ID app first.")
    require(args.keychain_profile and args.keychain_profile == args.keychain_profile.strip()
            and not re.search(r"[\x00-\x1f\x7f]", args.keychain_profile),
            "Provide an existing notarytool keychain profile with --keychain-profile.")
    info = check_bundle_code(app, config, require_ticket=False)
    verify_signatures(app, config, info)
    verify_keychain_profile(app, config, access_entitlements(info))
    work = stage / "Notary"
    require(not work.exists(), "This stage already has a notary record; use a fresh stage.")
    work.mkdir(mode=0o700)
    zip_path = work / "Unbound-notary.zip"
    run_tool("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app), str(zip_path))
    submitted = run_tool("xcrun", "notarytool", "submit", str(zip_path), "--keychain-profile",
                         args.keychain_profile, "--wait", "--output-format", "json")
    try:
        result = json.loads(submitted)
    except ValueError as error:
        raise ReleaseError("Could not read the notarytool submission result.") from error
    submission_id = result.get("id")
    status = result.get("status")
    require(isinstance(submission_id, str) and submission_id, "The notary service did not return a submission ID.")
    (work / "submission.json").write_text(json.dumps({"id": submission_id, "status": status}, indent=2) + "\n")
    (work / "submission.json").chmod(0o600)
    if status != "Accepted":
        log = run_tool("xcrun", "notarytool", "log", submission_id, "--keychain-profile", args.keychain_profile)
        (work / "log.json").write_text(log)
        (work / "log.json").chmod(0o600)
        raise ReleaseError(f"Apple did not accept the notarization submission (status {status}, id {submission_id}).")
    log = run_tool("xcrun", "notarytool", "log", submission_id, "--keychain-profile", args.keychain_profile)
    (work / "log.json").write_text(log)
    (work / "log.json").chmod(0o600)
    run_tool("xcrun", "stapler", "staple", str(app))
    run_tool("xcrun", "stapler", "validate", str(app))
    run_tool("codesign", "--verify", "--strict", "--deep", str(app))
    run_tool("syspolicy_check", "distribution", str(app))
    check_bundle_code(app, config, require_ticket=True)
    print(f"Accepted and stapled: {submission_id}")


def package_release(args):
    stage, config = read_release(args.stage)
    app = stage / "Export" / PUBLIC_APP_NAME
    require(app.is_dir() and not app.is_symlink(), "Export the Developer ID app first.")
    output = (args.output or stage / "Release").resolve()
    require(output.name and not output.exists() and not output.is_symlink(), "Choose a fresh output directory.")
    require(output.parent.is_dir(), "The output parent directory must already exist.")
    require(isinstance(args.notes, str) and args.notes.strip(), "Provide plain-text release notes.")
    info = check_bundle_code(app, config, require_ticket=True)
    verify_signatures(app, config, info)
    verify_keychain_profile(app, config, access_entitlements(info))
    tools = stage / "apple/UnboundApp/UpdateKit/bin"
    require((tools / "generate_keys").is_file() and (tools / "sign_update").is_file(),
            "The stage is missing the Sparkle signing tools.")
    account = config["sparkleAccount"]
    public_key = validate_public_key(config.get("sparklePublicKey"))
    key = run_tool(str(tools / "generate_keys"), "--account", account, "-p")
    require(key == public_key, "Sparkle signing account does not match the app's embedded public key.")
    sign = (str(tools / "sign_update"), "--account", account)
    with tempfile.TemporaryDirectory(prefix=".package-public.", dir=stage) as directory:
        scratch = Path(directory)
        archive = scratch / f"Unbound-{config['build']}.zip"
        appcast = scratch / "appcast.xml"
        run_tool("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(app), str(archive))
        signature = run_tool(*sign, "-p", str(archive))
        require(re.fullmatch(r"[A-Za-z0-9+/]{86}==", signature), "Invalid Sparkle archive signature output.")
        run_tool(*sign, "--verify", str(archive), signature)
        ET.register_namespace("sparkle", SPARKLE_NS[1:-1])
        rss = ET.Element("rss", version="2.0")
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "Unbound for macOS"
        ET.SubElement(channel, "link").text = config["feed"]
        ET.SubElement(channel, "description").text = "Unbound releases"
        ET.SubElement(channel, SPARKLE_NS + "bundleIdentifier").text = config["bundleID"]
        item = ET.SubElement(channel, "item")
        ET.SubElement(item, "title").text = f"Unbound {config['version']} ({config['build']})"
        ET.SubElement(item, "description", {SPARKLE_NS + "format": "plain-text"}).text = args.notes
        ET.SubElement(item, SPARKLE_NS + "version").text = config["build"]
        ET.SubElement(item, SPARKLE_NS + "shortVersionString").text = config["version"]
        ET.SubElement(item, SPARKLE_NS + "minimumSystemVersion").text = info["LSMinimumSystemVersion"]
        ET.SubElement(item, "enclosure", {
            "url": urljoin(config["feed"], archive.name),
            "length": str(archive.stat().st_size),
            "type": "application/octet-stream",
            SPARKLE_NS + "edSignature": signature,
        })
        ET.ElementTree(rss).write(appcast, encoding="utf-8", xml_declaration=True)
        ET.parse(appcast)
        run_tool(*sign, str(appcast))
        run_tool(*sign, "--verify", str(appcast))
        output.mkdir(mode=0o700)
        try:
            shutil.copyfile(archive, output / archive.name)
            shutil.copyfile(appcast, output / "appcast.xml")
        except BaseException:
            (output / "appcast.xml").unlink(missing_ok=True)
            (output / archive.name).unlink(missing_ok=True)
            output.rmdir()
            raise
    print(output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare_parser = commands.add_parser("prepare", help="Stage a disposable Xcode project for Developer ID export")
    prepare_parser.add_argument("--stage", type=Path,
                                default=Path(os.environ["UNBOUND_STAGE"]) if os.environ.get("UNBOUND_STAGE") else None)
    prepare_parser.add_argument("--source-root", type=Path, help="Public source root (default: this checkout)")
    prepare_parser.add_argument("--bundle-id", default=None)
    prepare_parser.add_argument("--team-id", default=None)
    prepare_parser.add_argument("--signing-style", choices=("automatic", "manual"), default=None)
    prepare_parser.add_argument("--signing-identity", default="")
    prepare_parser.add_argument("--provisioning-profile", default="")
    prepare_parser.add_argument("--version", default=None)
    prepare_parser.add_argument("--build", default=None)
    prepare_parser.add_argument("--arch", choices=sorted(OPENCODE_DIGESTS), default=None)
    prepare_parser.add_argument("--repo-url", default=None, help="Public repository base URL (same as UNBOUND_PUBLIC_REPO_URL)")
    prepare_parser.add_argument("--opencode-zip", required=True, type=Path)
    prepare_parser.add_argument("--opencode-license", required=True, type=Path)
    prepare_parser.add_argument("--sparkle", required=True, type=Path, help=SPARKLE_RELEASE)
    prepare_parser.add_argument("--sparkle-public-key", default=None)
    prepare_parser.add_argument("--sparkle-account", default=None)
    prepare_parser.add_argument("--theme-alias", default=None)
    prepare_parser.add_argument("--theme-title", default=None)
    prepare_parser.add_argument("--tools-storage-path", default=None)
    prepare_parser.add_argument("--stage-only", action="store_true",
                                help="Stage without signing or reading the Sparkle key; requires --sparkle-public-key")
    for name, help_text in (("archive", "Archive the staged project with xcodebuild"),
                            ("export", "Export the archive for Developer ID"),
                            ("notarize", "Submit, wait, staple and validate the exported app"),
                            ("package", "Verify the stapled app and write Unbound-BUILD.zip and appcast.xml")):
        sub = commands.add_parser(name, help=help_text)
        sub.add_argument("--stage", required=True, type=Path)
        if name == "notarize":
            sub.add_argument("--keychain-profile", required=True)
        if name == "package":
            sub.add_argument("--notes", required=True)
            sub.add_argument("--output", type=Path, default=None)
    args = parser.parse_args()
    try:
        if args.command == "prepare":
            prepare(args)
        elif args.command == "archive":
            archive_release(args)
        elif args.command == "export":
            export_release(args)
        elif args.command == "notarize":
            notarize_release(args)
        elif args.command == "package":
            package_release(args)
    except (OSError, ReleaseError, RuntimeError, plistlib.InvalidFileException, zipfile.BadZipFile,
            tarfile.TarError, ET.ParseError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
