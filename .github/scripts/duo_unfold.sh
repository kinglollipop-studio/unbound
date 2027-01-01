#!/bin/bash
# Unfolds a booted iPhone Duo simulator onto its inner display and checks that the
# display switched, the screenshot has the inner panel's size, and it is not blank.
set -euo pipefail

UDID=$1
SHOT=$2
DISPLAYS=$3
CHECK=$4
HERE=$(cd "$(dirname "$0")" && pwd)
HELPER="$RUNNER_TEMP/duo_hinge"
ARCH=$(uname -m)

xcrun -sdk iphonesimulator clang -fobjc-arc -O2 -arch "$ARCH" \
  -mios-simulator-version-min=17.0 -framework Foundation -framework IOKit \
  "$HERE/duo_hinge.m" -o "$HELPER"
codesign -f -s - "$HELPER"
xcrun simctl spawn "$UDID" "$HELPER" 180 0 0.6

cat > "$RUNNER_TEMP/duo_display.py" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
displays = [d for d in data.get("result", {}).get("displays", []) if d.get("name", "").startswith("LCD")]
for d in displays:
    print(f"display {d.get('name')} active={d.get('active')} primary={d.get('primary')} "
          f"backlight={d.get('backlightState')} bounds={d.get('bounds')} "
          f"scale={d.get('pointScale')} orientation={d.get('currentOrientation')}")
panels = {d["name"]: d for d in displays}
cover, inner = panels.get("LCD", {}), panels.get("LCD-1", {})
# CoreDevice does not always include `active`; the explicit backlight state
# still identifies which display is in use. Reject contradictory flags.
if not (cover.get("primary") is True and cover.get("backlightState") == "off"
        and cover.get("active") is not True and inner.get("primary") is False
        and inner.get("backlightState") == "activeOn" and inner.get("active") is not False):
    raise SystemExit(1)
PY

unfolded=false
for attempt in $(seq 1 40); do
  if xcrun devicectl device info displays -d "$UDID" --json-output - > "$DISPLAYS" 2> "$DISPLAYS.err"; then
    if python3 -I "$RUNNER_TEMP/duo_display.py" "$DISPLAYS"; then
      unfolded=true
      break
    fi
  fi
  sleep 0.5
done
if [ "$unfolded" != true ]; then
  echo "The iPhone Duo did not switch to its inner display." >&2
  cat "$DISPLAYS" 2>/dev/null || true
  cat "$DISPLAYS.err" 2>/dev/null || true
  exit 1
fi

xcrun simctl io "$UDID" screenshot --display=primary-1 "$SHOT"
sips -g pixelWidth -g pixelHeight "$SHOT" | tee "$CHECK"
sips -s format bmp "$SHOT" --out "$RUNNER_TEMP/duo-unfolded.bmp" > /dev/null
python3 -I - "$RUNNER_TEMP/duo-unfolded.bmp" <<'PY' | tee -a "$CHECK"
import struct
import sys

data = open(sys.argv[1], "rb").read()
if data[:2] != b"BM":
    raise SystemExit("The screenshot is not a BMP after conversion.")
offset = struct.unpack_from("<I", data, 10)[0]
width, height = struct.unpack_from("<ii", data, 18)
width, height = abs(width), abs(height)
points = sorted((round(width / 3), round(height / 3)))
print(f"inner screenshot pixels={width}x{height} points={points[0]}x{points[1]}")
if points != [669, 951]:
    raise SystemExit(f"Expected the 951x669 point inner panel, got {points}.")
bits = struct.unpack_from("<H", data, 28)[0]
if bits not in (24, 32):
    raise SystemExit(f"Unexpected screenshot format: {bits} bits per pixel.")
pixel_bytes = bits // 8
stride = (width * pixel_bytes + 3) & ~3
if len(data) < offset + stride * height:
    raise SystemExit("The screenshot pixel data is incomplete.")
# Sample only colours, not alpha or line padding, so an opaque black panel
# cannot pass as a rendered screenshot.
colours = set()
for row in range(0, height, 19):
    for column in range(0, width, 23):
        start = offset + row * stride + column * pixel_bytes
        colours.add(data[start:start + 3])
print(f"distinct sampled colours={len(colours)}")
if len(colours) < 16:
    raise SystemExit("The inner display screenshot has no visible content.")
PY
echo "The iPhone Duo unfolded to its 951x669 point inner display."
