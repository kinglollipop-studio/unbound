"""Snapshot the managed OpenCode database as its unprivileged service account."""
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import stat
import sys
import tempfile


class DatabaseError(Exception):
    pass


def database_path():
    return Path.home() / ".local" / "share" / "opencode" / "opencode.db"


def sidecars(path):
    return [path.with_name(path.name + suffix) for suffix in ("-wal", "-shm", "-journal")]


def verify_file(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise DatabaseError("The managed OpenCode database isn't a regular file.")


def free_space(path):
    space = os.statvfs(path)
    return space.f_bavail * space.f_frsize


def require_space(path, control_free, same_filesystem):
    verify_file(path)
    size = path.stat().st_size
    for file in sidecars(path):
        if file.exists() or file.is_symlink():
            verify_file(file)
            size += file.stat().st_size
    # Leave room for a complete rewrite plus temporary SQLite files on
    # the data filesystem, in addition to the copy beside the checkpoint.
    reserve = size + 16 * 1024 * 1024
    if control_free < reserve or free_space(path.parent) < reserve * (2 if same_filesystem else 1) + size:
        raise DatabaseError("There isn't enough free disk space to back up the OpenCode database safely.")


def connect_readonly(path):
    verify_file(path)
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=10)


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def remove_partial_copies(parent):
    for partial in parent.glob(".unbound-db-*"):
        if not re.fullmatch(r"\.unbound-db-[a-z0-9_]{8}", partial.name):
            continue
        if partial.is_dir() and not partial.is_symlink():
            shutil.rmtree(partial)
        else:
            partial.unlink(missing_ok=True)


def check(snapshot):
    connection = connect_readonly(snapshot)
    try:
        if connection.execute("PRAGMA quick_check").fetchone() != ("ok",):
            raise DatabaseError("The OpenCode database backup couldn't be verified.")
    finally:
        connection.close()


def backup(path, output):
    # SQLite's backup API produces a standalone database including all
    # committed WAL frames, without changing the original database schema.
    with tempfile.TemporaryDirectory(prefix=".unbound-db-", dir=path.parent) as directory:
        snapshot = Path(directory) / "backup"
        with connect_readonly(path) as source, sqlite3.connect(snapshot) as target:
            source.backup(target)
            target.execute("PRAGMA journal_mode=DELETE")
        source.close()
        target.close()
        check(snapshot)
        with snapshot.open("rb") as data:
            shutil.copyfileobj(data, output)


def restore(path, source):
    remove_partial_copies(path.parent)
    with tempfile.NamedTemporaryFile(prefix=".unbound-db-", dir=path.parent, delete=False) as temporary:
        snapshot = Path(temporary.name)
        try:
            shutil.copyfileobj(source, temporary)
            temporary.flush()
            os.fsync(temporary.fileno())
            check(snapshot)
            # Only the stopped candidate can have created these sidecars.
            # Never let its WAL be replayed into the restored database.
            for file in sidecars(path):
                file.unlink(missing_ok=True)
            sync_directory(path.parent)
            snapshot.replace(path)
            sync_directory(path.parent)
        finally:
            snapshot.unlink(missing_ok=True)


def suspended(path):
    with connect_readonly(path) as connection:
        rows = connection.execute("SELECT id FROM session_v2 WHERE time_suspended IS NOT NULL").fetchall()
    connection.close()
    if any(not isinstance(row[0], str) or not re.fullmatch(r"ses_[a-zA-Z0-9_-]+", row[0]) for row in rows):
        raise DatabaseError("OpenCode returned an unexpected suspended chat ID.")
    return [row[0] for row in rows]


def main(arguments):
    path = database_path()
    try:
        if len(arguments) == 3 and arguments[0] == "preflight":
            remove_partial_copies(path.parent)
            require_space(path, int(arguments[1]), int(arguments[2]) == path.parent.stat().st_dev)
        elif arguments == ["backup"]:
            backup(path, sys.stdout.buffer)
        elif arguments == ["restore"]:
            restore(path, sys.stdin.buffer)
        elif arguments == ["suspended"]:
            print(json.dumps(suspended(path), separators=(",", ":")))
        else:
            return 2
    except DatabaseError as error:
        print(error, file=sys.stderr)
        return 1
    except (OSError, sqlite3.Error, ValueError):
        print("The OpenCode database couldn't be checked or copied safely.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
