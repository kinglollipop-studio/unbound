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

# FileTimestamp C617.1 covers metadata of files in the app/app-group containers.
# Apple's current FileTimestamp API list names creationDate, modificationDate,
# fileModificationDate, contentModificationDateKey, creationDateKey, getattrlist*,
# and stat/fstat/fstatat/lstat/getattrlistat. Document-picker and Share-provider files use
# only .isRegularFileKey and .fileSizeKey (OCAttachmentImport.file), which are not on that
# list; OCGoogleDrive.text reads a user-granted file with FileHandle only. No listed API is
# used on user-granted files, so 3B52.1 is intentionally omitted and C617.1 remains sufficient.
# SystemBootTime 35F9.1 covers elapsed-time measurement and timers; UserDefaults CA92.1
# covers each target's own defaults. UnboundShare links the OpenCodeKit library product:
# its reachable share path does not call systemUptime, but the module includes
# OCMacAccess/OCWatchWindow systemUptime code. Its manifest keeps the module-level
# declarations conservatively until signed-archive symbols confirm dead stripping.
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

    def test_file_timestamp_reason_distinguishes_container_and_user_granted_files(self):
        sources = ROOT / "apple" / "OpenCodeKit" / "Sources" / "OpenCodeKit"
        chat = (sources / "OCChat.swift").read_text(encoding="utf-8")
        share = (sources / "OCShare.swift").read_text(encoding="utf-8")
        drive = (sources / "OCGoogleDrive.swift").read_text(encoding="utf-8")

        def body(text, signature):
            start = text.index(signature)
            end = text.index("\n    }\n", start) + len("\n    }\n")
            return text[start:end]

        picked = body(chat, "    static func file(_ url: URL) throws -> OCComposeFile {")
        drive_text = body(drive, "    private static func text(of url: URL) throws -> String {")
        self.assertIn("startAccessingSecurityScopedResource()", picked)
        self.assertIn("resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])", picked)
        self.assertIn("FileHandle(forReadingFrom: url)", picked)
        self.assertIn("startAccessingSecurityScopedResource()", drive_text)
        self.assertNotIn("resourceValues", drive_text)

        listed_tokens = (
            ".creationDateKey",
            "contentModificationDateKey",
            ".creationDate",
            ".modificationDate",
            "fileModificationDate",
            "getattrlist(",
            "fstat(",
            "lstat(",
            "stat(",
            "fstatat(",
            "getattrlistat(",
        )
        for name, text in (("OCAttachmentImport.file", picked), ("OCGoogleDrive.text", drive_text)):
            for token in listed_tokens:
                self.assertNotIn(token, text, f"{name} now uses listed FileTimestamp API {token}")

        self.assertIn("OCAttachmentImport.offered", share)
        self.assertIn("OCAttachmentImport.file(link)", share)
        for token in listed_tokens:
            self.assertNotIn(token, share)

        manifest = self.load("Unbound")
        reasons = next(
            entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
            if entry["NSPrivacyAccessedAPIType"] == FILE_TIMESTAMP
        )
        self.assertEqual(reasons, ["C617.1"])
        self.assertNotIn("3B52.1", reasons)
        # C617.1 is still needed by container/App Group cache and draft metadata reads.
        for name, token in (
            ("OCLaunchSnapshot.swift", ".contentModificationDateKey"),
            ("OCKeptRecording.swift", ".contentModificationDateKey"),
            ("OCSettingsDisplayCopies.swift", ".contentModificationDateKey"),
            ("OCDraftWriter.swift", "attrs[.modificationDate]"),
            ("OCMacServer.swift", "lstat("),
        ):
            self.assertIn(token, (sources / name).read_text(encoding="utf-8"))

    def test_share_manifest_keeps_linked_module_boot_time_declaration(self):
        sources = ROOT / "apple" / "OpenCodeKit" / "Sources" / "OpenCodeKit"
        for name in ("OCShare.swift", "OCShareView.swift", "OCSessionClient.swift"):
            self.assertNotIn("systemUptime", (sources / name).read_text(encoding="utf-8"))
        self.assertIn("systemUptime", (sources / "OCMacAccess.swift").read_text(encoding="utf-8"))
        self.assertIn("systemUptime", (sources / "OCWatchWindow.swift").read_text(encoding="utf-8"))
        manifest = self.load("UnboundShare")
        reasons = {
            entry["NSPrivacyAccessedAPIType"]: entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
        }
        self.assertEqual(reasons, {
            FILE_TIMESTAMP: ["C617.1"],
            SYSTEM_BOOT_TIME: ["35F9.1"],
            USER_DEFAULTS: ["CA92.1"],
        })


if __name__ == "__main__":
    unittest.main()
