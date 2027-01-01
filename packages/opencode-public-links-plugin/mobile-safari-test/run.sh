#!/bin/bash
set -euo pipefail

if [[ $# != 4 || ! "$1" =~ ^[0-9A-Fa-f-]{36}$ ||
      ! "$2" =~ ^(public|named)$ || ! "$3" =~ ^(normal|private)$ || ! -d "$4" ]]; then
  echo "Usage: $0 BOOTED-SIMULATOR-UDID public|named normal|private SCRATCH-DIRECTORY" >&2
  exit 2
fi

device=$1 surface=$2 mode=$3
here=$(cd "$(dirname "$0")" && pwd -P)
scratch=$(cd "$4" && pwd -P)
job=$(mktemp -d "$scratch/mobile-safari-XXXXXX")
export TMPDIR="$job/tmp"
mkdir "$TMPDIR"
fixture_pid=
trap 'if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; fi' EXIT

# Only the caller's existing simulator is used; never boot, erase, or select a device implicitly.
xcrun simctl get_app_container "$device" com.apple.mobilesafari app >/dev/null
cp -R "$here"/{Host,Tests,project.yml} "$job/"
cd "$job"
xcodegen generate
xcodebuild -project SafariTrial.xcodeproj -scheme SafariTrial \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$job/build" \
  build-for-testing >build.log 2>&1 || { tail -50 build.log >&2; exit 1; }

# The fixture provides one readiness line once all loopback listeners are ready.
mkfifo "$job/ready"
node "$here/fixture.mjs" >"$job/ready" 2>fixture.log &
fixture_pid=$!
IFS= read -r -t 30 endpoints <"$job/ready" || { cat "$job/fixture.log" >&2; echo "Fixture did not start" >&2; exit 1; }
url=$(printf '%s' "$endpoints" | jq -er --arg surface "$surface" '.[$surface]')
marker=$(printf '%s' "$endpoints" | jq -er '.marker')
[[ "$url" == http://127.0.0.1:* ]]
ledger=$(node -e 'console.log(new URL("/__fixture/ledger",process.argv[1]).href)' "$url")
cd "$job/build/Build/Products"
templates=(SafariTrial_*.xctestrun)
[[ ${#templates[@]} == 1 && -f "${templates[0]}" ]]
python3 - "${templates[0]}" fixture.xctestrun "$url" "$marker" <<'PY'
import plistlib, sys
source, output, url, marker = sys.argv[1:]
with open(source, "rb") as f:
    settings = plistlib.load(f)
targets = [settings["SafariTrialUITests"]] if "SafariTrialUITests" in settings else [
    target for config in settings.get("TestConfigurations", [])
    for target in config["TestTargets"] if target.get("BlueprintName") == "SafariTrialUITests"
]
if not targets:
    sys.exit("SafariTrialUITests target missing in xctestrun")
for target in targets:
    target.setdefault("EnvironmentVariables", {}).update(
        UNBOUND_SAFARI_FIXTURE_URL=url, UNBOUND_SAFARI_FIXTURE_MARKER=marker
    )
with open(output, "wb") as f:
    plistlib.dump(settings, f)
PY

run_test() {
  local method=$1 name=$2
  xcodebuild -xctestrun "$PWD/fixture.xctestrun" -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO -test-timeouts-enabled YES -maximum-test-execution-time-allowance 330 \
    -resultBundlePath "$job/$name.xcresult" -only-testing:"SafariTrialUITests/SafariTrialUITests/$method" \
    test-without-building >"$job/$name.log" 2>&1
}

method=testFixtureNormal
if [[ "$mode" == private ]]; then
  # Switch browsing mode first. simctl then opens the exact URL in that mode,
  # without relying on an address editor that differs between iPhone and iPad.
  run_test testPreparePrivateBrowsing private-mode || { tail -50 "$job/private-mode.log" >&2; exit 1; }
  method=testFixturePrivate
fi
xcrun simctl openurl "$device" "$url"
status=0
run_test "$method" result || status=$?
grep -E 'SAFARI_TRIAL|Test Case|TEST EXECUTE|error:' "$job/result.log" || true
curl --max-time 5 -fsS "$ledger" > "$job/ledger.json"
printf 'Evidence: %s\n' "$job"
if (( status != 0 )); then exit "$status"; fi
jq -e '
  map([.operation,.status,.revision]) == [["create",200,1],["edit",200,2],["delete",200,3]]
  and (map(.id)|unique|length) == 1
  and (.[0].anchor.x > 0.19 and .[0].anchor.x < 0.26)
  and (.[0].text|test("^Safari(Normal|Private)[0-9a-f]{6}$"))
  and ((.[1].text|sub(" checked"; "")) == .[0].text)
  and (.[1].text|contains(" checked"))
' "$job/ledger.json" >/dev/null
