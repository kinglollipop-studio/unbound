#!/usr/bin/env python3
"""Generate the unbound-help skill files from data/features.json.

One structured dataset is the source of truth. This script writes the small
main SKILL.md, one reference file per feature and a manifest. Run with
--check to verify the committed files match the dataset.
"""
import argparse
import hashlib
import json
import pathlib
import sys

PACKAGE_DIR = pathlib.Path(__file__).resolve().parent
REPO_DIR = PACKAGE_DIR.parents[1]
DATA = PACKAGE_DIR / "data/features.json"
APP_RESOURCE = REPO_DIR / "apple/OpenCodeKit/Sources/OpenCodeKit/Resources/unbound-help-features.json"
SKILL_DIR = PACKAGE_DIR / "skills/unbound-help"
SKILL_ID = "unbound-help"
SKILL_NAME = "unbound-help"
SKILL_DESCRIPTION = (
    "Use only for Unbound itself — the chat app this conversation runs in — never for the user's own app, code, site, "
    "editor, local dev server, repo, VPS, host or project. Answer questions about installing, setting up, pairing, "
    "updating, or using Unbound — the chat app this conversation runs in — and its own screens, settings and features "
    "(iPhone, iPad, Mac, server, AI providers, connections, dictation, live voice, artifacts, sharing, schedules, "
    "notifications, widgets, Watch). Use when the user asks about this app itself, about doing something here or in "
    "this app (in Unbound, not in their own project), or about getting it on another device, including questions like "
    "how do I get this on my phone or how do I talk to you. That applies only to Unbound itself: if this app, here or "
    "the server means software the user names or runs themselves (their own VPS, host, cloud, repo, codebase or "
    "project), it is not Unbound. Never use this skill to update, deploy, host, run or debug an app or server on the "
    "user's own VPS, host or machine (updating this app and the server on my VPS, deploying this app to my server), "
    "or to get an app they are building running on a phone. Never use it for the user's own software: if they name "
    "another app, code, site, editor, local server, repo, VPS or project (my Node app, this Node app running on my "
    "phone, my React app, my Python or Django app, my SwiftUI editor, my local dev server, my repo, my VPS, this app "
    "on my VPS), or ask to add LLM/OpenAI, ChatGPT, Google Drive, dictation, voice, notifications, widget or sharing "
    "features to their own app, or how to talk to an LLM or use an OpenAI key from their code or app, it is their own "
    "work — even if the wording mentions iPhone, phone, pairing, dictation, voice, notifications, widgets, GitHub, "
    "Google Drive, sharing, settings, updates or schedules, do not use this skill. Do not use it for implementing "
    "similar features in their project, notifications for their own CI, or ordinary coding, research, cron jobs or "
    "schedules in their repo."
)
REQUIRED_FEATURE_KEYS = ("id", "title", "shortTitle", "ask", "summary", "devices", "status", "statusDetail", "needs", "steps", "success", "fixes", "agent", "links")


def load_dataset():
    dataset = json.loads(DATA.read_text(encoding="utf-8"))
    if dataset.get("schema") != 1:
        raise SystemExit("Unsupported features.json schema")
    features = dataset["features"]
    ids = [feature["id"] for feature in features]
    if len(ids) != len(set(ids)):
        raise SystemExit("Duplicate feature id in features.json")
    labels = set(dataset["statusLabels"])
    for feature in features:
        missing = [key for key in REQUIRED_FEATURE_KEYS if key not in feature]
        if missing:
            raise SystemExit(f"{feature.get('id')}: missing {missing}")
        short = feature["shortTitle"]
        if not isinstance(short, str) or not short.strip() or len(short) > 40 or short.endswith("."):
            raise SystemExit(f"{feature.get('id')}: shortTitle must be a short plain title")
        if not set(feature["status"]) <= labels or not feature["status"]:
            raise SystemExit(f"{feature['id']}: unknown status {feature['status']}")
        for link in feature["links"]:
            if not link["url"].startswith("unbound://settings/"):
                raise SystemExit(f"{feature['id']}: bad link {link['url']}")
    return dataset


def render_reference(feature, dataset):
    lines = [f"# {feature['shortTitle']}", "", feature["summary"], ""]
    status = ", ".join(feature["status"])
    lines.append(f"Status: {status} — {feature['statusDetail']}")
    lines.append("")
    lines.append(f"Devices: {feature['devices']}")
    lines.append("")
    lines.append(f"You need: {feature['needs']}")
    lines.append("")
    lines.append("## Steps")
    for group in feature["steps"]:
        if group.get("heading"):
            lines += ["", f"### {group['heading']}", ""]
        for item in group["items"]:
            lines.append(f"- {item}")
    lines.append("")
    lines.append("## Check that it worked")
    lines.append(feature["success"])
    if feature["fixes"]:
        lines += ["", "## If something goes wrong", ""]
        for fix in feature["fixes"]:
            lines.append(f"- {fix}")
    lines += ["", "## Links", ""]
    if feature["links"]:
        lines.append("Tapping a link opens that page in the Unbound app on iPhone, iPad and Mac. A link only opens the page; it never changes a setting. Include the link in your answer when the user needs to act on that page.")
        lines.append("")
        for link in feature["links"]:
            lines.append(f"- {link['label']}: {link['url']}")
    else:
        lines.append("This feature has no dedicated page link. Use the exact path in the steps above.")
    agent = feature["agent"]
    lines += ["", "## Agent notes", ""]
    lines.append(f"Check first (read-only): {agent.get('check') or 'No server-side check recorded.'}")
    lines.append("")
    lines.append(f"Who does what: {agent.get('roles') or 'Not recorded.'}")
    lines.append("")
    lines.append(f"Data and state: {agent.get('data') or 'Not recorded.'}")
    lines.append("")
    lines.append(f"Not verified: {agent.get('unverified') or 'Nothing recorded as unverified for this feature.'}")
    lines.append("")
    return "\n".join(lines)


def render_skill(dataset):
    features = dataset["features"]
    lines = [
        "---",
        f"name: {SKILL_NAME}",
        f"description: {SKILL_DESCRIPTION}",
        "---",
        "",
        "# Unbound help",
        "",
        "If the user asks for work to be done in their project, do not use this skill; do the work normally.",
        "",
        "This skill answers questions about Unbound itself: installing, setting up and using the app on Mac, iPhone and iPad, its private server, settings pages, connections and features.",
        "",
        "## How to help",
        "",
        "1. Find the matching feature in the index below from the user's words. Read only the one or two reference files that fit, from this skill's directory (references/<id>.md); do not load every reference.",
        "2. Run the read-only check under Agent notes first. For project reads, URL-encode the `location[directory]` query key and the conversation’s absolute project path as its value. Verify the returned `location.directory` (or the specific scope check noted in the reference) before interpreting results. If you cannot verify scope, say the check is inconclusive. Never print tokens, API keys or secrets, and never approve permissions, delete data, spend money or restart the server as a check.",
        "3. Do everything the agent can do itself: read configuration, plugins, providers and status, run a harmless test, or prepare the exact command or setting. Do not send the user to do what you can do. If the check needs a server address or port, look for it in the server's OpenCode configuration or environment before giving up; if it is still not available, say briefly that you could not check the server from here instead of guessing, and still do what you can and give the full steps and link.",
        "4. For steps only the person can do (passwords, API keys, OAuth sign-in approvals, payments, OS permission dialogs, phone taps, TestFlight), give the exact path from the steps. When the feature lists a page link, include it exactly as a Markdown link the user can tap, for example [Server](unbound://settings/server).",
        "5. Finish with the success check from the reference and the one or two most likely fixes. If the reference says something is not verified, say plainly what has not been tested and what would confirm it.",
        f"6. These guides match facts updated {dataset['updated']} for OpenCode {dataset['openCodeVersion']}. If the app shows different labels, ask the user to check **Settings** → **Server** → **About** → **App build** and say the guide may be older than their app.",
        "",
        "## Settings links",
        "",
        "A link opens a page in the Unbound app on iPhone, iPad and Mac. Links only open pages and never change anything.",
        "",
    ]
    routes = dataset.get("routes", [])
    settings = [row for row in routes if "/" not in row["slug"]]
    project = [row for row in routes if row["slug"].startswith("project/")]
    lines.append("Settings pages:")
    lines += [f"- {row['label']}: {row['url']}" for row in settings if row["slug"] != "connections"]
    lines.append("")
    lines.append("Connections:")
    lines += [f"- {row['label']}: {row['url']}" for row in routes if row["slug"] == "connections" or row["slug"].startswith("connections/")]
    lines.append("")
    lines.append("Project and conversation pages:")
    lines += [f"- {row['label']}: {row['url']}" for row in project]
    lines += [
        "",
        "## Feature index",
        "",
    ]
    for feature in sorted(features, key=lambda row: row["id"]):
        ask = ", ".join(feature["ask"][:5])
        lines.append(f"- {feature['id']} — {feature['shortTitle']}. Ask: {ask}. Read references/{feature['id']}.md")
    lines.append("")
    return "\n".join(lines)


def content_hash(dataset, files):
    digest = hashlib.sha256()
    digest.update(json.dumps(dataset, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8"))
    for name in sorted(files):
        digest.update(name.encode("utf-8"))
        digest.update(b"\0")
        digest.update(files[name].encode("utf-8"))
        digest.update(b"\0")
    return digest.hexdigest()


def generate(dataset):
    files = {}
    files["SKILL.md"] = render_skill(dataset)
    for feature in dataset["features"]:
        files[f"references/{feature['id']}.md"] = render_reference(feature, dataset)
    manifest = {
        "skill": SKILL_ID,
        "package": "@unbound/opencode-help",
        "packageVersion": json.loads((PACKAGE_DIR / "package.json").read_text(encoding="utf-8"))["version"],
        "openCodeVersion": dataset["openCodeVersion"],
        "factsUpdated": dataset["updated"],
        "features": len(dataset["features"]),
        "contentSha256": content_hash(dataset, files),
    }
    files["manifest.json"] = json.dumps(manifest, indent=2) + "\n"
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail if committed skill files differ from the dataset")
    args = parser.parse_args()
    dataset = load_dataset()
    files = generate(dataset)
    if args.check:
        problems = []
        existing = {p.relative_to(SKILL_DIR).as_posix() for p in SKILL_DIR.rglob("*") if p.is_file()} if SKILL_DIR.exists() else set()
        for name, content in files.items():
            path = SKILL_DIR / name
            if not path.is_file() or path.read_text(encoding="utf-8") != content:
                problems.append(f"stale or missing: {name}")
        for name in sorted(existing - set(files)):
            problems.append(f"unexpected file: {name}")
        if not APP_RESOURCE.is_file() or APP_RESOURCE.read_bytes() != DATA.read_bytes():
            problems.append(f"stale or missing app resource: {APP_RESOURCE.relative_to(REPO_DIR)}")
        if problems:
            print("\n".join(problems), file=sys.stderr)
            return 1
        print(f"unbound-help skill is current ({len(dataset['features'])} features)")
        return 0
    SKILL_DIR.mkdir(parents=True, exist_ok=True)
    refs = SKILL_DIR / "references"
    refs.mkdir(exist_ok=True)
    for stale in list(refs.glob("*.md")):
        if f"references/{stale.name}" not in files:
            stale.unlink()
    for name, content in files.items():
        path = SKILL_DIR / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    APP_RESOURCE.parent.mkdir(parents=True, exist_ok=True)
    APP_RESOURCE.write_bytes(DATA.read_bytes())
    print(f"wrote {len(files)} files for {len(dataset['features'])} features")
    return 0


if __name__ == "__main__":
    sys.exit(main())
