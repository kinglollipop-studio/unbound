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
active = [d for d in displays if d.get("active")]
for d in displays:
    print(f"display {d.get('name')} active={d.get('active')} primary={d.get('primary')} "
          f"bounds={d.get('bounds')} scale={d.get('pointScale')} orientation={d.get('currentOrientation')}")
if not active or active[0].get("name") != "LCD-1" or active[0].get("primary"):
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
sample = data[offset::31]
non_zero = sum(1 for value in sample if value) / max(1, len(sample))
print(f"non-zero pixel sample={non_zero:.3f}")
if non_zero < 0.02:
    raise SystemExit("The inner display screenshot is blank.")
PY
echo "The iPhone Duo unfolded to its 951x669 point inner display."
