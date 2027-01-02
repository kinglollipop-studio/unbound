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
                         {"sessions": 0, "jobs": 0, "queued": 0, "terminals": 0})

    def test_pending_work_is_counted_even_on_another_page_or_location(self):
        self.results["/api/session/ses_two/inbox"] = {"data": [{"id": "test work"}]}
        self.results["/api/pty?location%5Bdirectory%5D=%2Fexample%2Fnested"] = {
            "data": [{"id": "pty_one", "status": "running"}, {"id": "pty_two", "status": "exited"}]}
        self.results["/api/experimental/session/ses_two/terminal"] = {
            "data": [{"id": "pty_one", "status": "running"}, {"id": "pty_three", "status": "running"}]}
        self.results["/api/experimental/job?status=running"] = {"data": [{}]}
        self.results["/api/session/active"] = {"data": {"ses_three": {}}}
        self.assertEqual(activity.snapshot(self.results.__getitem__),
                         {"sessions": 1, "jobs": 1, "queued": 1, "terminals": 2})

    def test_unknown_or_partial_activity_is_not_idle(self):
        self.results["/api/pty"] = {"data": [{"id": "pty_one", "status": "new-state"}]}
        with self.assertRaises(activity.ActivityError):
            activity.snapshot(self.results.__getitem__)

    def test_report_only_recent_interrupted_chats(self):
        self.results["/api/session?limit=100"]["data"][0].update(
            outcome="interrupted", time={"updated": 800, "idle": 123})
        self.results["/api/session?cursor=another+page"]["data"][0].update(
            outcome="interrupted", time={"updated": 550, "idle": 650})
        self.assertEqual(activity.interrupted(self.results.__getitem__, 600), ["ses_two"])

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
