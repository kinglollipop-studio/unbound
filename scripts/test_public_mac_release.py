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
        supplied = {"bundle_id": BUNDLE_ID, "stage_only": True, **options}
        with patch.dict(os.environ, {}, clear=True):
            return RELEASE["validate_config"](argparse.Namespace(
                team_id="EXAMPLE123", build="1",
                repo_url="https://github.com/example/unbound", **supplied
            ))

    def test_public_tools_path_is_not_the_legacy_tools_path(self):
        self.assertEqual(self.config()["toolsStoragePath"], "UB-92fffde225/Tools")

    def test_tools_socket_fits_a_long_standard_home(self):
        path = "/Users/" + "a" * 32 + "/Library/Application Support/"
        path += self.config()["toolsStoragePath"] + "/password.sock"
        self.assertLessEqual(len(path.encode()) + 1, 104)

    def test_signed_release_requires_an_explicit_non_example_bundle_id(self):
        for bundle in (None, BUNDLE_ID, "ORG.EXAMPLE.Unbound"):
            with self.subTest(bundle=bundle):
                with self.assertRaisesRegex(RELEASE["ReleaseError"], "explicit non-example bundle ID"):
                    self.config(bundle_id=bundle, stage_only=False)
        self.assertEqual(self.config(bundle_id="com.example.production", stage_only=False)["bundleID"],
                         "com.example.production")

    def test_public_packager_rejects_the_legacy_tools_path(self):
        with self.assertRaisesRegex(RELEASE["ReleaseError"], "isolated Mac tools storage"):
            self.config(tools_storage_path="Unbound/Tools")

    def test_public_release_sets_the_same_isolated_identity_in_plist_and_app_config(self):
        config = self.config()
        identity = {key: config.get(key) for key in ("bundleID", "toolsStoragePath", "pairingScheme")}
        self.assertEqual(identity, {
            "bundleID": BUNDLE_ID,
            "toolsStoragePath": "UB-92fffde225/Tools",
            "pairingScheme": f"unbound-{BUNDLE_ID}",
        })


if __name__ == "__main__":
    unittest.main()