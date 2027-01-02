import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

script = importlib.util.spec_from_file_location("update_activity", Path(__file__).with_name("update_activity.py"))
activity = importlib.util.module_from_spec(script)


class ActivityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script.loader.exec_module(activity)

    def setUp(self):
        self.results = {
            "/api/session?limit=100": {"data": [{"id": "ses_one", "location": {"directory": "/example/nested"}}],
                                      "cursor": {"next": "another page"}},
            "/api/session?cursor=another+page": {"data": [{"id": "ses_two", "location": {"directory": "/example"}}],
                                               "cursor": {}},
            "/api/project?archived=true": [{"canonical": "/new-project", "sandboxes": []}],
            "/api/debug/location": [{"directory": "/example"}, {"directory": "/example/nested"}],
            "/api/shell?location%5Bdirectory%5D=%2Fexample": {"data": []},
            "/api/shell?location%5Bdirectory%5D=%2Fexample%2Fnested": {"data": []},
            "/api/pty?location%5Bdirectory%5D=%2Fnew-project": {"data": []},
            "/api/pty": {"data": []},
            "/api/pty?location%5Bdirectory%5D=%2Fexample": {"data": []},
            "/api/pty?location%5Bdirectory%5D=%2Fexample%2Fnested": {"data": []},
            "/api/session/ses_one/inbox": {"data": []},
            "/api/session/ses_two/inbox": {"data": []},
            "/api/experimental/session/ses_one/terminal": {"data": []},
            "/api/experimental/session/ses_two/terminal": {"data": []},
            "/api/experimental/job?status=running": {"data": []},
            "/api/session/active": {"data": {}},
        }

    def test_quiet_on_all_pages(self):
        self.assertEqual(activity.snapshot(self.results.__getitem__),
                         {"sessions": 0, "jobs": 0, "queued": 0, "terminals": 0, "commands": 0})

    def test_pending_work_is_counted_even_on_another_page_or_location(self):
        self.results["/api/session/ses_two/inbox"] = {"data": [{"id": "test work"}]}
        self.results["/api/pty?location%5Bdirectory%5D=%2Fexample%2Fnested"] = {
            "data": [{"id": "pty_one", "status": "running"}, {"id": "pty_two", "status": "exited"}]}
        self.results["/api/experimental/session/ses_two/terminal"] = {
            "data": [{"id": "pty_one", "status": "running"}, {"id": "pty_three", "status": "running"}]}
        self.results["/api/experimental/job?status=running"] = {"data": [{}]}
        self.results["/api/session/active"] = {"data": {"ses_three": {}}}
        self.assertEqual(activity.snapshot(self.results.__getitem__),
                         {"sessions": 1, "jobs": 1, "queued": 1, "terminals": 2, "commands": 0})

    def test_unknown_or_partial_activity_is_not_idle(self):
        self.results["/api/pty?location%5Bdirectory%5D=%2Fexample"] = {"data": [{"id": "pty_one", "status": "new-state"}]}
        with self.assertRaises(activity.ActivityError):
            activity.snapshot(self.results.__getitem__)

    def test_idle_check_ignores_deleted_or_archived_folders_that_are_not_loaded(self):
        looked_up = []
        historical = "/api/pty?location%5Bdirectory%5D=%2Fnew-project"

        def get(path):
            looked_up.append(path)
            if path == historical:
                raise AssertionError("asked OpenCode to load an old project")
            return self.results[path]

        activity.snapshot(get)
        self.assertIn("/api/debug/location", looked_up)
        self.assertNotIn("/api/project?archived=true", looked_up)

    def test_running_command_counts_even_without_an_active_session_or_job(self):
        self.results["/api/shell?location%5Bdirectory%5D=%2Fexample%2Fnested"] = {
            "data": [{"id": "sh_git_clone", "status": "running"}],
        }
        self.assertEqual(activity.snapshot(self.results.__getitem__).get("commands"), 1)

    def test_only_recent_call_markers_are_active(self):
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        live = directory / "00000000-0000-0000-0000-000000000001"
        old = directory / "00000000-0000-0000-0000-000000000002"
        other = directory / "00000000-0000-0000-0000-000000000003"
        for path, mtime in ((live, 1000), (old, 950)):
            path.touch()
            os.utime(path, (mtime, mtime))
        other.symlink_to(live)
        self.assertEqual(activity.live_calls(directory, 1010), 1)


if __name__ == "__main__":
    unittest.main()
