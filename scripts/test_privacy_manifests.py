"""Validate bundled privacy manifests and their target resource wiring."""

import plistlib
import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "apple" / "UnboundApp"

FILE_TIMESTAMP = "NSPrivacyAccessedAPICategoryFileTimestamp"
SYSTEM_BOOT_TIME = "NSPrivacyAccessedAPICategorySystemBootTime"
USER_DEFAULTS = "NSPrivacyAccessedAPICategoryUserDefaults"

APPROVED_REASONS = {
    FILE_TIMESTAMP: {"DDA9.1", "C617.1", "3B52.1", "0A2A.1"},
    SYSTEM_BOOT_TIME: {"35F9.1", "8FFB.1", "3D61.1"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {"85F4.1", "E174.1", "7D9E.1", "B728.1"},
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {"3EC4.1", "54BD.1"},
    USER_DEFAULTS: {"CA92.1", "1C8F.1", "C56D.1", "AC6B.1"},
}

# FileTimestamp C617.1 covers metadata of files in the app/app-group containers;
# SystemBootTime 35F9.1 covers elapsed-time measurement and timers;
# UserDefaults CA92.1 covers each target's own defaults.
EXPECTED = {
    "Unbound": {
        FILE_TIMESTAMP: ["C617.1"],
        SYSTEM_BOOT_TIME: ["35F9.1"],
        USER_DEFAULTS: ["CA92.1"],
    },
    "UnboundNotifications": {},
    "UnboundShare": {
        FILE_TIMESTAMP: ["C617.1"],
        SYSTEM_BOOT_TIME: ["35F9.1"],
        USER_DEFAULTS: ["CA92.1"],
    },
    "UnboundLive": {},
    "UnboundHomeWidgets": {},
    "UnboundWatch": {
        FILE_TIMESTAMP: ["C617.1"],
        USER_DEFAULTS: ["CA92.1"],
    },
    "UnboundWatchWidget": {},
}

MANIFESTS = {
    "Unbound": ("project.yml", "PrivacyInfo.xcprivacy", None),
    "UnboundNotifications": ("project.yml", "NotificationService/PrivacyInfo.xcprivacy", "NotificationService"),
    "UnboundShare": ("project.yml", "ShareExtension/PrivacyInfo.xcprivacy", "ShareExtension"),
    "UnboundLive": ("project.yml", "LiveActivity/PrivacyInfo.xcprivacy", "LiveActivity"),
    "UnboundHomeWidgets": ("CompanionFeatures.yml", "HomeWidgets/PrivacyInfo.xcprivacy", "HomeWidgets"),
    "UnboundWatch": ("CompanionFeatures.yml", "Watch/PrivacyInfo.xcprivacy", "Watch"),
    "UnboundWatchWidget": ("CompanionFeatures.yml", "WatchWidget/PrivacyInfo.xcprivacy", "WatchWidget"),
}


def target_block(text, target):
    lines = text.splitlines()
    start = lines.index(f"  {target}:")
    end = len(lines)
    for index in range(start + 1, len(lines)):
        line = lines[index]
        if re.match(r"^  [A-Za-z0-9_]+:\s*$", line) or re.match(r"^[A-Za-z]", line):
            end = index
            break
    return lines[start:end]


def source_entries(block):
    entries = {}
    current = None
    for line in block:
        if line.startswith("      - path: "):
            current = line[len("      - path: "):].strip()
            entries[current] = [line]
        elif current is not None and (line.startswith("        ") or not line.strip()):
            entries[current].append(line)
        else:
            current = None
    return entries


class PrivacyManifestTests(unittest.TestCase):
    def load(self, target):
        path = APP / Path(MANIFESTS[target][1])
        self.assertTrue(path.is_file(), f"missing manifest for {target}")
        with path.open("rb") as source:
            return plistlib.load(source)

    def test_only_expected_manifests_exist(self):
        found = {path.relative_to(APP).as_posix() for path in APP.rglob("PrivacyInfo.xcprivacy")}
        self.assertEqual(found, {value[1] for value in MANIFESTS.values()})

    def test_manifest_schema_and_target_inventory(self):
        for target in MANIFESTS:
            with self.subTest(target=target):
                manifest = self.load(target)
                self.assertEqual(set(manifest), {
                    "NSPrivacyTracking",
                    "NSPrivacyTrackingDomains",
                    "NSPrivacyCollectedDataTypes",
                    "NSPrivacyAccessedAPITypes",
                })
                self.assertIs(manifest["NSPrivacyTracking"], False)
                self.assertEqual(manifest["NSPrivacyTrackingDomains"], [])
                self.assertEqual(manifest["NSPrivacyCollectedDataTypes"], [])
                accessed = manifest["NSPrivacyAccessedAPITypes"]
                self.assertIsInstance(accessed, list)
                seen = {}
                for entry in accessed:
                    self.assertEqual(set(entry), {"NSPrivacyAccessedAPIType", "NSPrivacyAccessedAPITypeReasons"})
                    category = entry["NSPrivacyAccessedAPIType"]
                    reasons = entry["NSPrivacyAccessedAPITypeReasons"]
                    self.assertIn(category, APPROVED_REASONS)
                    self.assertNotIn(category, seen)
                    self.assertTrue(reasons)
                    self.assertTrue(all(isinstance(reason, str) for reason in reasons))
                    self.assertEqual(len(reasons), len(set(reasons)))
                    self.assertLessEqual(set(reasons), APPROVED_REASONS[category])
                    seen[category] = reasons
                self.assertEqual(seen, EXPECTED[target])

    def test_manifest_is_a_resource_of_its_target(self):
        files = {
            "project.yml": (APP / "project.yml").read_text(encoding="utf-8"),
            "CompanionFeatures.yml": (APP / "CompanionFeatures.yml").read_text(encoding="utf-8"),
        }
        for target, (config, manifest, directory) in MANIFESTS.items():
            with self.subTest(target=target):
                block = target_block(files[config], target)
                entries = source_entries(block)
                self.assertIn(manifest, entries)
                self.assertIn("buildPhase: resources", "\n".join(entries[manifest]))
                if directory is not None:
                    self.assertIn(directory, entries)
                    self.assertIn("- PrivacyInfo.xcprivacy", "\n".join(entries[directory]))


if __name__ == "__main__":
    unittest.main()
