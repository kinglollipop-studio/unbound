import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".github/scripts/duo_display.py"
spec = importlib.util.spec_from_file_location("duo_display", SCRIPT)
duo_display = importlib.util.module_from_spec(spec)
spec.loader.exec_module(duo_display)


def display(name, primary, active, backlight, bounds, orientation):
    return {
        "active": active,
        "backlightState": backlight,
        "bounds": bounds,
        "currentOrientation": orientation,
        "name": name,
        "pointScale": 3,
        "primary": primary,
    }


def report(cover_backlight="unknown", inner_backlight="unknown", cover_active=False, inner_active=True):
    # The display fields match the reports captured in runs 53265499862 (unknown)
    # and 53262004943 (known), including their exact LCD bounds and scale.
    return {
        "result": {
            "backlightState": "unknown",
            "displays": [
                display("LCD", True, cover_active, cover_backlight, [[0, 0], [1398, 2034]], "rot0"),
                display("LCD-1", False, inner_active, inner_backlight, [[0, 0], [2007, 2853]], "rot90"),
            ],
        }
    }


class DuoDisplayTests(unittest.TestCase):
    def test_actual_captured_unknown_backlight_identifies_inner_display(self):
        duo_display.check_report(report())

    def test_real_hinge_proof_with_known_backlight_still_passes(self):
        duo_display.check_report(report("off", "activeOn"))

    def test_known_backlight_preserves_strict_values(self):
        for cover, inner in [("off", "off"), ("activeOn", "activeOn"), ("off", "unknownish"), (None, "activeOn"), ("off", None)]:
            with self.subTest(cover=cover, inner=inner):
                state = report(cover, inner)
                if cover is None:
                    state["result"]["displays"][0].pop("backlightState")
                if inner is None:
                    state["result"]["displays"][1].pop("backlightState")
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)

    def test_known_backlight_still_allows_missing_active_flags(self):
        state = report("off", "activeOn")
        for item in state["result"]["displays"]:
            item.pop("active")
        duo_display.check_report(state)

    def test_known_backlight_rejects_contradictory_or_malformed_active_flags(self):
        for change in [("LCD", True), ("LCD-1", False), ("LCD", "false"), ("LCD-1", None)]:
            with self.subTest(change=change):
                state = report("off", "activeOn")
                target = next(d for d in state["result"]["displays"] if d["name"] == change[0])
                target["active"] = change[1]
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)

    def test_unknown_backlight_requires_explicit_switched_active_flags(self):
        for cover_active, inner_active in [(True, True), (False, False), (True, False)]:
            with self.subTest(cover=cover_active, inner=inner_active):
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(report(cover_active=cover_active, inner_active=inner_active))
        for name in ("LCD", "LCD-1"):
            with self.subTest(missing_active=name):
                state = report()
                next(d for d in state["result"]["displays"] if d["name"] == name).pop("active")
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)
        for value in ("false", 0, None):
            with self.subTest(malformed_active=value):
                state = report()
                state["result"]["displays"][0]["active"] = value
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)

    def test_unknown_backlight_requires_mixed_active_flags_too(self):
        state = report("off", "unknown")
        state["result"]["displays"][0].pop("active")
        with self.assertRaises(duo_display.DisplayMismatch):
            duo_display.check_report(state)

    def test_unknown_backlight_requires_exact_dimensions_scale_and_role(self):
        mutations = [
            lambda d: d[0].update(bounds=[[0, 0], [1398, 2032]]),
            lambda d: d[1].update(bounds=[[0, 0], [1396, 2853]]),
            lambda d: d[1].update(bounds=d[0]["bounds"]),
            lambda d: d[0].update(pointScale=2),
            lambda d: d[1].update(primary=True),
            lambda d: d[0].update(primary=False),
            lambda d: d[1].update(name="LCD-2"),
        ]
        for mutation in mutations:
            with self.subTest(mutation=mutation):
                state = report()
                mutation(state["result"]["displays"])
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)

    def test_malformed_reports_are_rejected(self):
        bad = [
            None,
            [],
            {},
            {"result": None},
            {"result": {}},
            {"result": {"displays": {}}},
            {"result": {"displays": [None]}},
            {"result": {"displays": report()["result"]["displays"][:1]}},
            {"result": {"displays": report()["result"]["displays"] * 2}},
        ]
        for state in bad:
            with self.subTest(state=state):
                with self.assertRaises(duo_display.DisplayMismatch):
                    duo_display.check_report(state)

    def test_cli_accepts_captured_state_and_rejects_malformed(self):
        with tempfile.TemporaryDirectory() as tmp:
            good = Path(tmp) / "displays.json"
            good.write_text(json.dumps(report()))
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), str(good)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("display LCD active=False primary=True backlight=unknown", result.stdout)
            self.assertIn("display LCD-1 active=True primary=False backlight=unknown", result.stdout)

            bad = Path(tmp) / "bad.json"
            bad.write_text("{")
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), str(bad)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertTrue(result.stderr.strip())

    def test_unfold_script_uses_checked_in_reader(self):
        script = (ROOT / ".github/scripts/duo_unfold.sh").read_text()
        self.assertIn('python3 -I "$HERE/duo_display.py" "$DISPLAYS"', script)
        self.assertNotIn("cat > \"$RUNNER_TEMP/duo_display.py\"", script)


if __name__ == "__main__":
    unittest.main()
