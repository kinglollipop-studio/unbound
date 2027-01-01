#!/usr/bin/env python3
"""Render the public Mac download page from a signed release and its appcast.

Reads the release ZIP and the signed appcast.xml produced by
"package-public-mac.py package", then fills the checked-in HTML template in
deploy/macos/public-site/index.html with the verified values. The page has no
inline scripts and no external assets.
"""

import argparse
import hashlib
import html
import re
import runpy
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import urlsplit

FETCH = runpy.run_path(str(Path(__file__).with_name("fetch-opencode.py")))
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
TEMPLATE = Path(__file__).with_name("public-site") / "index.html"
ARCH_LABELS = {"arm64": "Apple silicon", "x86_64": "Intel"}
TOKEN = re.compile(r"\{\{([A-Z0-9_]+)\}\}")


class PageError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise PageError(message)


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def plain_notes(text):
    paragraphs = [part.strip() for part in re.split(r"\n\s*\n", text.strip()) if part.strip()]
    if not paragraphs:
        return "<p>No release notes were provided.</p>"
    return "".join("<p>" + html.escape(paragraph).replace("\n", "<br>") + "</p>" for paragraph in paragraphs)


def render(archive, appcast, arch, template, output, notes=None):
    archive, appcast, template, output = (Path(path) for path in (archive, appcast, template, output))
    require(archive.is_file() and not archive.is_symlink(), "Provide the signed release ZIP.")
    require(appcast.is_file() and not appcast.is_symlink(), "Provide the signed appcast.xml.")
    require(template.is_file() and not template.is_symlink(), "Provide the public page template.")
    require(arch in ARCH_LABELS, "Choose arm64 or x86_64.")
    require(output.parent.is_dir() and not output.exists() and not output.is_symlink(),
            "Choose a fresh output HTML file.")
    tree = ET.parse(appcast)
    rss = tree.getroot()
    require(rss.tag == "rss", "Unexpected appcast root element.")
    channel = rss.find("channel")
    require(channel is not None, "The appcast has no channel.")
    bundle = (channel.findtext(SPARKLE + "bundleIdentifier") or "").strip()
    require(bundle, "The appcast does not name its bundle identifier.")
    items = channel.findall("item")
    require(len(items) == 1, "The appcast must describe exactly one release.")
    item = items[0]
    version = (item.findtext(SPARKLE + "shortVersionString") or "").strip()
    build = (item.findtext(SPARKLE + "version") or "").strip()
    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version), "Invalid appcast version.")
    require(re.fullmatch(r"[0-9]*[1-9][0-9]*", build), "Invalid appcast build number.")
    minimum = (item.findtext(SPARKLE + "minimumSystemVersion") or "").strip()
    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", minimum), "Invalid appcast minimum system version.")
    enclosure = item.find("enclosure")
    require(enclosure is not None, "The appcast has no download enclosure.")
    download = enclosure.get("url", "")
    parts = urlsplit(download)
    require(parts.scheme == "https" and parts.hostname and parts.username is None and parts.password is None
            and not parts.query and not parts.fragment and "@" not in parts.netloc
            and parts.path.endswith("/" + archive.name),
            "The enclosure URL must be HTTPS and name the release ZIP.")
    length = enclosure.get("length", "")
    require(length.isdigit() and int(length) == archive.stat().st_size,
            "The appcast enclosure length does not match the release ZIP.")
    signature = enclosure.get(SPARKLE + "edSignature", "")
    require(re.fullmatch(r"[A-Za-z0-9+/]{86}==", signature), "The appcast enclosure is not signed.")
    feed = (channel.findtext("link") or "").strip()
    feed_parts = urlsplit(feed)
    require(feed_parts.scheme == "https" and feed_parts.hostname is not None
            and feed_parts.username is None and feed_parts.password is None
            and "@" not in feed_parts.netloc and not feed_parts.query and not feed_parts.fragment
            and feed_parts.path.endswith("/releases/latest/download/appcast.xml"),
            "The appcast link must be derived from the public repository URL and end in "
            "/releases/latest/download/appcast.xml.")
    require(parts.path.rsplit("/", 1)[0] == feed_parts.path.rsplit("/", 1)[0],
            "The enclosure URL must be beside the appcast on the same release path.")
    notes_text = notes if notes is not None else (item.findtext("description") or "")
    require(notes_text.strip(), "Provide plain-text release notes in the appcast or with --notes.")
    values = {
        "VERSION": html.escape(version),
        "BUILD": html.escape(build),
        "ARCH_LABEL": html.escape(ARCH_LABELS[arch]),
        "MINIMUM_MACOS": html.escape(minimum),
        "DOWNLOAD_URL": html.escape(download, quote=True),
        "DOWNLOAD_FILENAME": html.escape(archive.name, quote=True),
        "SHA256": html.escape(sha256_file(archive)),
        "SIZE": f"{archive.stat().st_size / (1024 * 1024):.1f} MB",
        "APPCAST_URL": html.escape(feed, quote=True),
        "OPENCODE_VERSION": html.escape(FETCH["VERSION"]),
        "RELEASE_NOTES": plain_notes(notes_text),
    }
    page = template.read_text(encoding="utf-8")
    for token in TOKEN.findall(page):
        require(token in values, f"The page template uses an unknown placeholder {{{{ {token} }}}}.")
    for key, value in values.items():
        page = page.replace("{{" + key + "}}", value)
    require(not TOKEN.search(page), "The rendered page still contains a placeholder.")
    output.write_text(page, encoding="utf-8")
    print(output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", required=True, type=Path, help="Signed Unbound-BUILD.zip from package")
    parser.add_argument("--appcast", required=True, type=Path, help="Signed appcast.xml from package")
    parser.add_argument("--arch", required=True, choices=sorted(ARCH_LABELS), help="Architecture of this build")
    parser.add_argument("--template", type=Path, default=TEMPLATE)
    parser.add_argument("--notes", default=None, help="Plain-text release notes (default: from appcast)")
    parser.add_argument("--output", required=True, type=Path, help="New index.html file to write")
    args = parser.parse_args()
    try:
        render(args.archive, args.appcast, args.arch, args.template, args.output, args.notes)
    except (OSError, PageError, ET.ParseError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
