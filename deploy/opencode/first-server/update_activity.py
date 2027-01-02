"""Read the managed listener's native activity snapshots without modifying work."""
from base64 import b64encode
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import re
import stat
import sys
import time
from urllib.parse import urlencode


class ActivityError(Exception):
    pass


def read_data(get, path, expected):
    body = get(path)
    if not isinstance(body, dict) or not isinstance(body.get("data"), expected):
        raise ActivityError("unexpected OpenCode activity response")
    return body["data"]


def sessions(get):
    path = "/api/session?limit=100"
    cursors = set()
    while True:
        body = get(path)
        cursor = body.get("cursor") if isinstance(body, dict) else None
        if not isinstance(body, dict) or not isinstance(body.get("data"), list) or not isinstance(cursor, dict):
            raise ActivityError("unexpected OpenCode session page")
        for row in body["data"]:
            if not isinstance(row, dict) or not re.fullmatch(r"ses_[a-zA-Z0-9_-]+", str(row.get("id"))):
                raise ActivityError("unexpected OpenCode session ID")
            yield row
        cursor = cursor.get("next")
        if cursor is None:
            return
        if not isinstance(cursor, str) or cursor in cursors:
            raise ActivityError("unexpected OpenCode session cursor")
        cursors.add(cursor)
        path = "/api/session?" + urlencode({"cursor": cursor})


def snapshot(get):
    rows = list(sessions(get))
    directories = {row.get("location", {}).get("directory") for row in rows}
    projects = get("/api/project?archived=true")
    if not isinstance(projects, list):
        raise ActivityError("unexpected OpenCode projects")
    for project in projects:
        if (not isinstance(project, dict) or not isinstance(project.get("canonical"), str)
                or not isinstance(project.get("sandboxes"), list)
                or not all(isinstance(directory, str) for directory in project["sandboxes"])):
            raise ActivityError("unexpected OpenCode project")
        directories.add(project["canonical"])
        directories.update(project["sandboxes"])
    terminal_paths = ["/api/pty"] + [
        "/api/pty?" + urlencode({"location[directory]": directory})
        for directory in sorted(d for d in directories if d)
    ]
    session_paths = [f"/api/experimental/session/{row['id']}/terminal" for row in rows]
    inbox_paths = [f"/api/session/{row['id']}/inbox" for row in rows]
    running = set()
    count = 0
    with ThreadPoolExecutor(max_workers=8) as pool:
        for terms in pool.map(lambda path: read_data(get, path, list), terminal_paths + session_paths):
            for terminal in terms:
                if (not isinstance(terminal, dict) or terminal.get("status") not in ("running", "exited")
                        or not isinstance(terminal.get("id"), str)):
                    raise ActivityError("unexpected OpenCode terminal")
                if terminal["status"] == "running":
                    running.add(terminal["id"])
        for queued in pool.map(lambda path: read_data(get, path, list), inbox_paths):
            count += len(queued)
    # Take the quick process-wide checks last, closest to the actual stop.
    jobs = read_data(get, "/api/experimental/job?status=running", list)
    active = read_data(get, "/api/session/active", dict)
    return {"sessions": len(active), "jobs": len(jobs), "queued": count, "terminals": len(running)}


def interrupted(get, since_ms):
    return [row["id"] for row in sessions(get) if row.get("outcome") == "interrupted"
            and row.get("time", {}).get("idle", 0) >= since_ms]


def live_calls(directory, now):
    count = 0
    with os.scandir(directory) as entries:
        for entry in entries:
            if not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", entry.name):
                continue
            try:
                info = entry.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode) and now - 30 <= info.st_mtime <= now + 1:
                count += 1
    return count


def main():
    password = sys.stdin.readline(130).strip()
    if not re.fullmatch(r"[a-zA-Z0-9_-]{32,128}", password):
        return 1
    authorization = "Basic " + b64encode(f"opencode:{password}".encode("ascii")).decode("ascii")

    def get(path):
        # Fixed native listener. Do not follow redirects or consult proxy settings.
        conn = http.client.HTTPConnection("127.0.0.1", 4096, timeout=4)
        try:
            conn.request("GET", path, headers={"Authorization": authorization})
            reply = conn.getresponse()
            if reply.status != 200:
                raise ActivityError("OpenCode activity API not ready")
            content = reply.read(8 * 1024 * 1024 + 1)
            if len(content) > 8 * 1024 * 1024:
                raise ActivityError("OpenCode activity response is too large")
            return json.loads(content)
        finally:
            conn.close()

    try:
        if sys.argv[1:] == ["snapshot"]:
            result = snapshot(get)
            result["calls"] = live_calls(Path("/run/unbound-server-update-calls"), time.time())
        elif len(sys.argv) == 3 and sys.argv[1] == "interrupted":
            result = interrupted(get, int(sys.argv[2]))
        else:
            return 1
    except (ActivityError, OSError, ValueError, AttributeError, TypeError, http.client.HTTPException):
        return 1
    print(json.dumps(result, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
