"""Database rollback uses an isolated SQLite database, including committed WAL frames."""
import importlib.util
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "update_database.py"


class DatabaseUpdateTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.home = self.root / "home"
        self.data = self.home / ".local" / "share" / "opencode"
        self.data.mkdir(parents=True)
        self.database = self.data / "opencode.db"
        self.env = {**os.environ, "HOME": str(self.home)}

    def run_helper(self, action, data=None):
        return self.run_helper_args(action, data=data)

    def run_helper_args(self, *arguments, data=None):
        return subprocess.run(["python3", "-IB", SCRIPT, *arguments], input=data, env=self.env,
                              capture_output=True, timeout=10)

    def test_rollback_database_carries_committed_wal_frames_and_discards_candidate_schema(self):
        with sqlite3.connect(self.database) as writer:
            writer.execute("PRAGMA journal_mode=WAL")
            writer.execute("PRAGMA wal_autocheckpoint=0")
            writer.execute("CREATE TABLE chat (text TEXT)")
            writer.execute("INSERT INTO chat VALUES ('message sent before restart')")
            writer.commit()
            self.assertGreater((self.data / "opencode.db-wal").stat().st_size, 0)
            backup = self.run_helper("backup")
            self.assertEqual(backup.returncode, 0, backup.stderr)
            writer.execute("DROP TABLE chat")
            writer.execute("CREATE TABLE candidate_migration (replacement TEXT)")
            writer.commit()
            writer.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        writer.close()
        restore = self.run_helper("restore", backup.stdout)
        self.assertEqual(restore.returncode, 0, restore.stderr)
        with sqlite3.connect(self.database) as restored:
            self.assertEqual(restored.execute("SELECT text FROM chat").fetchall(),
                             [("message sent before restart",)])
            self.assertEqual(restored.execute(
                "SELECT name FROM sqlite_master WHERE name='candidate_migration'").fetchall(), [])

    def test_preflight_refuses_insufficient_space(self):
        with sqlite3.connect(self.database) as writer:
            writer.execute("CREATE TABLE chat (text TEXT)")
        writer.close()
        spec = importlib.util.spec_from_file_location("update_database", SCRIPT)
        db = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(db)
        with patch.object(db, "free_space", return_value=0):
            with self.assertRaisesRegex(db.DatabaseError, "enough free disk space"):
                db.require_space(self.database, control_free=0, same_filesystem=True)

    def test_backup_refuses_a_database_with_a_failed_quick_check(self):
        with sqlite3.connect(self.database) as writer:
            writer.execute("CREATE TABLE items (value TEXT)")
            writer.execute("CREATE INDEX values_index ON items(value)")
            writer.execute("INSERT INTO items VALUES ('keep')")
            writer.execute("PRAGMA writable_schema=ON")
            writer.execute("DELETE FROM sqlite_schema WHERE name='values_index'")
        writer.close()
        with sqlite3.connect(self.database) as database:
            self.assertNotEqual(database.execute("PRAGMA quick_check").fetchone(), ("ok",))
        database.close()
        result = self.run_helper("backup")
        self.assertNotEqual(result.returncode, 0, result.stdout[:16])
        self.assertEqual(result.stdout, b"")
        self.assertIn(b"database backup", result.stderr)

    def test_preflight_reserves_room_for_migrations_on_the_data_filesystem(self):
        with sqlite3.connect(self.database) as writer:
            writer.execute("CREATE TABLE chat (text TEXT)")
        writer.close()
        spec = importlib.util.spec_from_file_location("update_database", SCRIPT)
        db = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(db)
        reserve = self.database.stat().st_size + 16 * 1024 * 1024
        with patch.object(db, "free_space", return_value=reserve):
            with self.assertRaisesRegex(db.DatabaseError, "enough free disk space"):
                db.require_space(self.database, control_free=reserve, same_filesystem=False)

    def test_preflight_removes_stale_copy_but_not_other_files(self):
        with sqlite3.connect(self.database) as writer:
            writer.execute("CREATE TABLE chat (text TEXT)")
        writer.close()
        partial = self.data / ".unbound-db-abcdef12"
        partial.mkdir()
        (partial / "backup").touch()
        personal = self.data / "personal.db"
        personal.touch()
        result = self.run_helper_args("preflight", str(2**44), str(self.data.stat().st_dev))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(partial.exists())
        self.assertTrue(personal.exists())


if __name__ == "__main__":
    unittest.main()
