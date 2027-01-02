"""Run as the OpenCode account, never root. Save only files setup edits."""
import base64
import json
import os
from pathlib import Path
import stat
import sys
import tempfile


FILES = ("opencode.json", "opencode.jsonc", "AGENTS.md")
LIMIT = 4 * 1024 * 1024
DIRECTORY = Path.home() / ".config/opencode"


def snapshot():
    result = {}
    for name in FILES:
        try:
            with os.fdopen(os.open(DIRECTORY / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as fd:
                info = os.fstat(fd.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size > LIMIT:
                    raise ValueError("unexpected settings file")
                contents = fd.read(LIMIT + 1)
                if len(contents) > LIMIT:
                    raise ValueError("oversize settings file")
                result[name] = [stat.S_IMODE(info.st_mode) & 0o777, base64.b64encode(contents).decode("ascii")]
        except FileNotFoundError:
            result[name] = None
    print(json.dumps(result, separators=(",", ":")))


def restore():
    state = json.load(sys.stdin)
    if not isinstance(state, dict) or state.keys() != set(FILES):
        raise ValueError("incomplete settings snapshot")
    for name in FILES:
        path = DIRECTORY / name
        entry = state[name]
        if entry is None:
            path.unlink(missing_ok=True)
            continue
        mode, contents = entry
        data = base64.b64decode(contents, validate=True)
        if len(data) > LIMIT or type(mode) is not int or mode & ~0o777:
            raise ValueError("invalid settings snapshot")
        with tempfile.NamedTemporaryFile(dir=DIRECTORY, prefix=f".{name}.", delete=False) as output:
            temporary = Path(output.name)
            try:
                os.fchmod(output.fileno(), mode)
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
                temporary.replace(path)
            finally:
                temporary.unlink(missing_ok=True)
    fd = os.open(DIRECTORY, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def main():
    if DIRECTORY.is_symlink() or not DIRECTORY.is_dir():
        return 1
    try:
        if sys.argv[1:] == ["snapshot"]:
            snapshot()
        elif sys.argv[1:] == ["restore"]:
            restore()
        else:
            return 1
    except (OSError, ValueError, TypeError, KeyError):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
