"""Reject common private details without writing their values to CI logs."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


PRIVATE_FILE = re.compile(
    r"(^|/)(?:evidence|design-references|screenshots|rollback-notes|"
    r"buildprofile\.local(?:\.json)?|\.env(?:\.local)?)(?:/|$)"
    r"|\.(?:p8|p12|pfx|mobileprovision|jks|xcresult|pyc)(?:/|$)",
    re.IGNORECASE,
)
PRIVATE_PATH = r"/(?-i:Users|home|Volumes)/(?!whoami\b|someuser\b|someone\b|me\b|user\b|sam\b|x\b|Projects\b|Repositories\b|getting-started\b)[a-z0-9][\w.-]*(?:/|$)"
PRIVATE_URL = (
    r"(?<![\w.])(?!(?:[a-z0-9-]+\.)*example\.ts\.net\b)"
    r"(?:(?:https?|wss?)://(?:[a-z0-9-]+\.)+local|(?:[a-z0-9-]+\.)+ts\.net)(?![\w.])"
)
LOCAL_BRANCH = re.compile(r"(?:^|/)(?:[a-z0-9-]+\.)+local(?:/|$)", re.IGNORECASE)
# Exact invented names allowed in fixtures only. Prefer example.com or .test for new fixtures.
FIXTURE_HOSTS = re.compile(
    r"(?:(?:https?|wss?)://)?(?:studio\.local|mac-studio\.local|opencode\.local|"
    r"paperclip\.local|box\.ts\.net|a\.ts\.net|b\.ts\.net|a\.b\.ts\.net|"
    r"[a-z0-9-]+\.(?:tail1|tail|nowhere-test)\.ts\.net)",
    re.IGNORECASE,
)
PRIVATE_CHAT = r"https://(?:claude\.ai|chatgpt\.com)/(?:code/project|chat/project|g/[^/]+/c|c|share)/"
NOREPLY = re.compile(r"(?:[^\s<>]+@users\.noreply\.github\.com|noreply@github\.com)", re.IGNORECASE)
OID = re.compile(r"[0-9a-f]{40}")


def git(*args: str) -> bytes:
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL)


def private_details(text: str) -> set[str]:
    findings = set()
    for label, pattern in (
        ("private path", PRIVATE_PATH),
        ("private URL", PRIVATE_URL),
        ("private conversation link", PRIVATE_CHAT),
    ):
        if re.search(pattern, text, re.IGNORECASE):
            findings.add(label)
    return findings


def check_ref(ref: str, findings: set[str]) -> None:
    paths = git("ls-tree", "--name-only", "-rz", ref).decode("utf-8", "replace").split("\0")
    if any(PRIVATE_FILE.search(path) for path in paths):
        findings.add("private file")
    for label, pattern in (
        ("private path", PRIVATE_PATH),
        ("private URL", PRIVATE_URL),
        ("private conversation link", PRIVATE_CHAT),
    ):
        result = subprocess.run(
            ["git", "grep", "-a", "-i", "-P", "-l", "-z", "-e", pattern, ref, "--"],
            capture_output=True,
            check=False,
        )
        if result.returncode not in (0, 1):
            raise RuntimeError("could not scan tracked files")
        for match in result.stdout.decode("utf-8", "replace").split("\0"):
            path = match.removeprefix(f"{ref}:")
            if not path:
                continue
            if label == "private URL" and is_fixture(path):
                matches = git("grep", "-a", "-i", "-P", "-h", "-o", "-e", pattern, ref, "--", path)
                if all(FIXTURE_HOSTS.fullmatch(host) for host in matches.decode().splitlines()):
                    continue
            findings.add(label)
            break


def is_fixture(path: str) -> bool:
    return (
        path.startswith("apple/OpenCodeKit/Tests/")
        or re.search(r"(?:^|/)(?:test_[^/]+\.py|[^/]+\.test\.[cm]?js)$", path)
        is not None
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True, help="full commit ID to scan")
    parser.add_argument("--base", help="exclude commits reachable from this full commit ID")
    args = parser.parse_args()
    for oid in (args.head, args.base):
        if oid is not None and not OID.fullmatch(oid):
            parser.error("expected a full commit ID")

    try:
        findings: set[str] = set()
        roots = git("rev-list", "--max-parents=0", args.head).splitlines()
        if len(roots) != 1 or (
            args.base and git("rev-list", "--max-parents=0", args.base).splitlines() != roots
        ):
            print("Public source check: unrelated Git history", file=sys.stderr)
            return 1
        rev_range = f"{args.base}..{args.head}" if args.base else args.head
        for ref in git("rev-list", rev_range).decode().splitlines():
            author_email, committer_email, author, committer, message = git(
                "show", "-s", "--format=%ae%x00%ce%x00%an%x00%cn%x00%B", ref
            ).decode("utf-8", "replace").split("\0", 4)
            if not all(NOREPLY.fullmatch(email) for email in (author_email, committer_email)):
                findings.add("use a GitHub noreply address for author and committer")
            for text in (author, committer, message):
                findings.update(private_details(text))
            check_ref(ref, findings)

        if event_path := os.environ.get("GITHUB_EVENT_PATH"):
            event = json.loads(Path(event_path).read_text(encoding="utf-8"))
            pr = event.get("pull_request")
            if pr:
                branch = pr["head"]["ref"]
                for text in (pr.get("title"), pr.get("body"), branch):
                    findings.update(private_details(text or ""))
                if LOCAL_BRANCH.search(branch):
                    findings.add("private URL")

        for label in sorted(findings):
            print(f"Public source check: {label}", file=sys.stderr)
        return int(bool(findings))
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError):
        print("Public source check could not complete.", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
