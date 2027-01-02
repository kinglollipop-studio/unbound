import plistlib
import runpy
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
MANIFEST = runpy.run_path(str(ROOT / ".github/scripts/run_sidebar_flow.py"))["test_manifest"]


class SidebarFlowTests(unittest.TestCase):
    def test_edge_and_hide_can_prepare_the_same_build(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "UnboundUITests.xctestrun"
            payload = {"UnboundUITests": {"IsUITestBundle": True, "TestBundlePath": "__TESTROOT__/test.xctest"}}
            source.write_bytes(plistlib.dumps(payload))

            targets = [MANIFEST(source, {"FIXTURE": mode}) for mode in ("edge", "hide")]

            self.assertNotEqual(*targets)
            for target, mode in zip(targets, ("edge", "hide")):
                self.assertEqual(target.parent, source.parent, "Relative XCTest paths must still resolve.")
                self.assertEqual(target.suffix, source.suffix)
                derived = plistlib.loads(target.read_bytes())["UnboundUITests"]
                self.assertEqual(derived["EnvironmentVariables"], {"FIXTURE": mode})
                self.assertEqual(derived["TestBundlePath"], "__TESTROOT__/test.xctest")
            self.assertEqual(plistlib.loads(source.read_bytes()), payload)
