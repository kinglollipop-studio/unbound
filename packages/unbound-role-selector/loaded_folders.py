"""Unloads a check's folders from OpenCode when it ends, and removes what the check scheduled there.

OpenCode keeps a folder loaded, with every plugin and connection, until nothing has happened in it for an hour, and a
reload rebuilds all of them at once. Unloading deletes nothing. Call it before the folder itself is deleted.
A scheduled task outlives the conversation that made it, so a check that leaves one behind would run for good.
"""
import subprocess
from pathlib import Path
from urllib.parse import urlencode


def unload(call, folder):
    folder = Path(folder).resolve()
    listed = subprocess.run(["git", "-C", str(folder), "worktree", "list", "--porcelain"], capture_output=True, text=True).stdout
    mine = {str(folder), *(line[9:] for line in listed.splitlines() if line.startswith("worktree "))}
    try:
        # The list also holds the owner's own tasks. Only those of this folder and its worktrees are the check's.
        for task in call("GET", "/api/experimental/automation").get("data", []):
            if task.get("directory") in mine: call("DELETE", f"/api/experimental/automation/{task['id']}")
    except Exception as error: print("could not remove scheduled tasks", folder, error)
    try:
        for loaded in call("GET", "/api/debug/location"):
            if loaded["directory"] in mine:
                call("DELETE", "/api/debug/location?" + urlencode({"location[directory]": loaded["directory"]}))
    except Exception as error:
        # A check's result matters more than its clean-up.
        print("could not unload", folder, error)
