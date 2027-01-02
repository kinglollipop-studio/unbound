import argparse
import os
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

RELEASE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "deploy/macos/package-public-mac.py"))
BUNDLE_ID = "org.example.public-test"


class PublicMacReleaseTests(unittest.TestCase):
    def config(self, **options):
        with patch.dict(os.environ, {}, clear=True):
            return RELEASE["validate_config"](argparse.Namespace(
                bundle_id=BUNDLE_ID, team_id="EXAMPLE123", build="1",
                repo_url="https://github.com/example/unbound", **options
            ))

    def test_public_tools_path_is_not_the_legacy_tools_path(self):
        self.assertEqual(self.config()["toolsStoragePath"], f"Unbound-{BUNDLE_ID}/Tools")

    def test_public_packager_rejects_the_legacy_tools_path(self):
        with self.assertRaisesRegex(RELEASE["ReleaseError"], "isolated Mac tools storage"):
            self.config(tools_storage_path="Unbound/Tools")

    def test_public_release_sets_the_same_isolated_identity_in_plist_and_app_config(self):
        config = self.config()
        identity = {key: config.get(key) for key in ("bundleID", "toolsStoragePath", "pairingScheme")}
        self.assertEqual(identity, {
            "bundleID": BUNDLE_ID,
            "toolsStoragePath": f"Unbound-{BUNDLE_ID}/Tools",
            "pairingScheme": f"unbound-{BUNDLE_ID}",
        })


if __name__ == "__main__":
    unittest.main()