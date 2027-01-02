"""Regression tests for the public Privacy Policy link on first launch and About."""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "apple" / "OpenCodeKit" / "Sources" / "OpenCodeKit"
LINK = SOURCES / "OCPrivacyPolicyLink.swift"
LEARN = SOURCES / "OCLearnViews.swift"
SERVER = SOURCES / "OCServerViews.swift"
ABOUT = SOURCES / "OCServerPage.swift"
URL = "https://kinglollipop.com/unbound/privacy/"


def section(source: str, start: str, end: str) -> str:
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


class PrivacyPolicyLinkTests(unittest.TestCase):
    def setUp(self):
        self.link = LINK.read_text(encoding="utf-8")
        self.learn = LEARN.read_text(encoding="utf-8")
        self.server = SERVER.read_text(encoding="utf-8")
        self.about = ABOUT.read_text(encoding="utf-8")

    def test_exact_policy_url_and_native_link(self):
        self.assertIn(f'URL(string: "{URL}")!', self.link)
        self.assertIn("Link(destination: OCPrivacyPolicy.url)", self.link)
        self.assertNotIn("openURL", self.link)
        self.assertNotIn("UIApplication.shared.open", self.link)

    def test_link_is_accessible_and_easy_to_tap(self):
        for requirement in (
            'String(localized: "Privacy Policy")',
            ".accessibilityLabel",
            ".fixedSize(horizontal: false, vertical: true)",
            ".frame(minHeight: 44)",
            ".contentShape(Rectangle())",
        ):
            self.assertIn(requirement, self.link)

    def test_first_run_tutorial_root_shows_one_quiet_link(self):
        start = section(self.learn, "struct OCLearnStartScreen: View", "// MARK: - 2. Pair Screen")
        self.assertEqual(start.count("OCPrivacyPolicyLink("), 1)
        self.assertEqual(self.learn.count("OCPrivacyPolicyLink("), 1)
        self.assertLess(start.index("GeometryReader"), start.index("OCPrivacyPolicyLink("))

    def test_plain_unpaired_fallback_shows_one_link_only_when_unpaired(self):
        view = section(self.server, "struct OCServerView: View", "struct OCPairCode: View")
        self.assertEqual(view.count("OCPrivacyPolicyLink("), 1)
        self.assertEqual(self.server.count("OCPrivacyPolicyLink("), 1)
        self.assertIn("!isPage && selection.api == nil", view)

    def test_existing_about_group_includes_the_link(self):
        about = section(self.about, 'OCSettingsGroup(String(localized: "About"))', "OCSettingsGroup {")
        self.assertEqual(about.count("OCPrivacyPolicyLink("), 1)
        self.assertEqual(self.about.count("OCPrivacyPolicyLink("), 1)
        self.assertIn(".settingsRow", about)


if __name__ == "__main__":
    unittest.main()
