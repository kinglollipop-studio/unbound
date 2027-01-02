"""Exercise the installed package layout against an isolated stock OpenCode."""
from base64 import b64encode
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
from urllib.error import HTTPError
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen


HERE = Path(__file__).resolve().parent
ENGINE = os.environ.get("UNBOUND_TEST_OPENCODE")


@unittest.skipUnless(ENGINE, "set UNBOUND_TEST_OPENCODE to the verified stock executable")
class NativeUpdatePluginTests(unittest.TestCase):
    def test_native_service_loads_linked_package_and_requires_pairing_auth(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        home, config, workspace = root / "home", root / "config" / "opencode", root / "workspace"
        plugin = root / "installed" / "update-plugin"
        for path in (home, config / "plugins", workspace, plugin, root / "tmp"):
            path.mkdir(parents=True)
        (plugin / "package.json").write_text(
            '{"name":"@unbound/server-update","type":"module","exports":{"./server":"./index.mjs"}}',
            encoding="utf-8",
        )
        shutil.copyfile(HERE / "update-plugin.mjs", plugin / "production.mjs")
        (plugin / "index.mjs").write_text('''
import {createServerUpdatePlugin} from "./production.mjs";
export default createServerUpdatePlugin({
  readFile: async () => '{"phase":"idle","canUpdate":true,"opencode":"2.7.0","sequence":0,"keyGeneration":1}',
  writeFile: async () => {},
  lstat: async () => { throw Object.assign(new Error("no marker"), {code:"ENOENT"}); }
});
''', encoding="utf-8")
        (config / "plugins" / "unbound-server-update").symlink_to(plugin, target_is_directory=True)
        (config / "opencode.json").write_text('{"plugins":[],"share":"disabled"}', encoding="utf-8")
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        password = secrets.token_urlsafe(32)
        (config / "service.json").write_text(
            json.dumps({"password": password, "hostname": "127.0.0.1", "port": port}), encoding="utf-8")
        environment = {
            "HOME": str(home), "XDG_CONFIG_HOME": str(config.parent), "XDG_DATA_HOME": str(root / "data"),
            "XDG_STATE_HOME": str(root / "state"), "XDG_CACHE_HOME": str(root / "cache"), "TMPDIR": str(root / "tmp"),
            "PATH": "/usr/bin:/bin", "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1",
            "OPENCODE_DISABLE_CLAUDE_CODE": "1",
        }
        with (root / "fixture.log").open("wb") as output:
            process = subprocess.Popen(
                [ENGINE, "serve", "--service", "--hostname", "127.0.0.1", "--port", str(port)],
                cwd=workspace, env=environment, stdin=subprocess.DEVNULL, stdout=output, stderr=output,
            )
            self.addCleanup(self.stop, process)
        auth = "Basic " + b64encode(f"opencode:{password}".encode()).decode()
        url = f"http://127.0.0.1:{port}/api/rpc/unbound.server-update/getStatus"
        headers = {"Content-Type": "application/json", "Authorization": auth}
        deadline = time.monotonic() + 25
        while True:
            try:
                with urlopen(Request(url, data=b'{"input":{}}', headers=headers), timeout=2) as response:
                    status = json.load(response)["output"]
                break
            except OSError:
                self.assertIsNone(process.poll(), "the isolated stock service exited")
                self.assertLess(time.monotonic(), deadline, "stock did not activate the updater RPC")
                time.sleep(0.25)

        self.assertEqual(status["phase"], "idle")
        self.assertTrue(status["managed"])
        self.assertTrue(status["canUpdate"])
        with self.assertRaises(HTTPError) as error:
            urlopen(Request(url, data=b'{"input":{}}', headers={"Content-Type": "application/json"}), timeout=2)
        self.assertEqual(error.exception.code, 401)
        base = f"http://127.0.0.1:{port}"
        with urlopen(Request(base + "/api/pair", method="POST", headers={"Authorization": auth}), timeout=3) as response:
            code = json.load(response)["code"]
        with urlopen(base + "/auth/connect/" + quote(code, safe=""), timeout=3) as response:
            token = json.load(response)["token"]
        paired = "Basic " + b64encode(f"opencode:{token}".encode()).decode()
        update = Request(
            base + "/api/rpc/unbound.server-update/requestUpdate", data=b'{"input":{}}',
            headers={"Content-Type": "application/json", "Authorization": paired},
        )
        with urlopen(update, timeout=3) as response:
            self.assertEqual(json.load(response)["output"], {"requested": True})
        # A fresh workspace can contain sessions that haven't run yet.
        new_chat = Request(base + "/api/session", headers=headers, data=json.dumps({
            "location": {"directory": str(workspace)}, "title": "Fixture conversation",
        }).encode())
        with urlopen(new_chat, timeout=3) as response:
            self.assertTrue(json.load(response)["data"]["id"].startswith("ses_"))

        def get(path):
            with urlopen(Request(base + path, headers=headers), timeout=5) as response:
                return json.load(response)

        source = importlib.util.spec_from_file_location("update_activity", HERE / "update_activity.py")
        activity = importlib.util.module_from_spec(source)
        source.loader.exec_module(activity)
        self.assertEqual(activity.snapshot(get), {"sessions": 0, "jobs": 0, "queued": 0, "terminals": 0, "commands": 0})
        location = "?" + urlencode({"location[directory]": str(workspace)})
        terminal = Request(base + "/api/pty" + location, headers=headers, data=json.dumps({
            "command": "/bin/sh", "args": ["-c", "sleep 20"], "title": "Fixture terminal",
        }).encode())
        with urlopen(terminal, timeout=3) as response:
            pty = json.load(response)["data"]["id"]
        try:
            self.assertEqual(activity.snapshot(get)["terminals"], 1)
            command = Request(base + "/api/shell" + location, headers=headers, data=json.dumps({
                "command": "sleep 20", "cwd": str(workspace),
            }).encode())
            with urlopen(command, timeout=3) as response:
                shell_id = json.load(response)["data"]["id"]
            try:
                self.assertEqual(activity.snapshot(get)["commands"], 1)
            finally:
                stop_shell = Request(base + "/api/shell/" + quote(shell_id, safe="") + location,
                                     method="DELETE", headers=headers)
                with urlopen(stop_shell, timeout=3):
                    pass
        finally:
            close = Request(base + "/api/pty/" + quote(pty, safe="") + location,
                            method="DELETE", headers=headers)
            with urlopen(close, timeout=3):
                pass

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
