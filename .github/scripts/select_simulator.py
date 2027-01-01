#!/usr/bin/env python3
"""Pick an available iOS simulator whose name starts with the given prefix."""
import json
import subprocess
import sys

prefix = sys.argv[1]
devices = json.loads(subprocess.check_output(
    ["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
for runtime in sorted((runtime for runtime in devices if ".iOS-" in runtime), reverse=True):
    for device in devices[runtime]:
        name = device["name"]
        matches = name.startswith(prefix)
        if prefix == "iPhone":
            matches = matches and not name.startswith("iPhone Duo")
        if device.get("isAvailable") and matches:
            print(f"selected {name}, {runtime}", file=sys.stderr)
            print(device["udid"])
            raise SystemExit(0)

if prefix == "iPhone Duo":
    runtimes = json.loads(subprocess.check_output(
        ["xcrun", "simctl", "list", "runtimes", "-j"]))["runtimes"]
    for runtime in sorted(runtimes, key=lambda item: item["identifier"], reverse=True):
        if not runtime.get("isAvailable"):
            continue
        if any(item.get("identifier") == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
               for item in runtime.get("supportedDeviceTypes", [])):
            udid = subprocess.check_output(
                ["xcrun", "simctl", "create", "Unbound Duo",
                 "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo", runtime["identifier"]],
                text=True).strip()
            print(udid)
            raise SystemExit(0)

raise SystemExit("No available " + prefix + " simulator")
