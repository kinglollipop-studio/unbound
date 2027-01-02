#!/usr/bin/env python3
"""Check that a Duo simulator display report shows the unfolded inner LCD."""

import json
import sys

PANELS = {
    "LCD": {"primary": True, "active": False, "backlight": "off", "bounds": [[0, 0], [1398, 2034]]},
    "LCD-1": {"primary": False, "active": True, "backlight": "activeOn", "bounds": [[0, 0], [2007, 2853]]},
}
POINT_SCALE = 3


class DisplayMismatch(ValueError):
    pass


def lcd_panels(report):
    if not isinstance(report, dict):
        raise DisplayMismatch("display report is not an object")
    result = report.get("result")
    if not isinstance(result, dict):
        raise DisplayMismatch("display report has no result object")
    displays = result.get("displays")
    if not isinstance(displays, list):
        raise DisplayMismatch("display report has no displays list")
    panels = []
    for item in displays:
        if not isinstance(item, dict):
            raise DisplayMismatch("display entry is not an object")
        name = item.get("name")
        if isinstance(name, str) and name.startswith("LCD"):
            panels.append(item)
    return panels


def describe(panel):
    return (f"display {panel.get('name')} active={panel.get('active')} primary={panel.get('primary')} "
            f"backlight={panel.get('backlightState')} bounds={panel.get('bounds')} "
            f"scale={panel.get('pointScale')} orientation={panel.get('currentOrientation')}")


def check_switched(panels):
    by_name = {}
    for panel in panels:
        name = panel.get("name")
        if name in by_name:
            raise DisplayMismatch(f"duplicate {name} display")
        by_name[name] = panel
    if set(by_name) != set(PANELS):
        raise DisplayMismatch(f"expected LCD and LCD-1 panels, got {sorted(by_name)}")

    backlight = {name: panel.get("backlightState") for name, panel in by_name.items()}
    requires_active = any(value == "unknown" for value in backlight.values())

    for name, expected in PANELS.items():
        panel = by_name[name]
        if panel.get("primary") is not expected["primary"]:
            raise DisplayMismatch(f"{name} primary must be {expected['primary']}")
        if panel.get("bounds") != expected["bounds"]:
            raise DisplayMismatch(f"{name} bounds must be {expected['bounds']}, got {panel.get('bounds')}")
        scale = panel.get("pointScale")
        if isinstance(scale, bool) or not isinstance(scale, int) or scale != POINT_SCALE:
            raise DisplayMismatch(f"{name} pointScale must be {POINT_SCALE}")
        value = backlight[name]
        if not isinstance(value, str) or value not in (expected["backlight"], "unknown"):
            raise DisplayMismatch(f"{name} backlight must be {expected['backlight']} or unknown, got {value!r}")
        if "active" in panel:
            active = panel["active"]
            if not isinstance(active, bool) or active is not expected["active"]:
                raise DisplayMismatch(f"{name} active must be {expected['active']}, got {active!r}")
        elif requires_active:
            raise DisplayMismatch(f"{name} active is required when backlightState is unknown")
    return by_name


def check_report(report):
    return check_switched(lcd_panels(report))


def main(argv):
    if len(argv) != 2:
        print("usage: duo_display.py DISPLAYS.json", file=sys.stderr)
        return 2
    try:
        with open(argv[1], encoding="utf-8") as source:
            report = json.load(source)
        panels = lcd_panels(report)
    except (OSError, json.JSONDecodeError, DisplayMismatch) as error:
        print(f"Could not read Duo display report: {error}", file=sys.stderr)
        return 1
    for panel in panels:
        print(describe(panel))
    try:
        check_switched(panels)
    except DisplayMismatch as error:
        print(f"Duo displays do not show the unfolded inner panel: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
