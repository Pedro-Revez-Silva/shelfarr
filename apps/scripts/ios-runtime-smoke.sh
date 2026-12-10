#!/usr/bin/env bash
#
#
#
#
#
#
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")/../ios"

device="${SHELFARR_SMOKE_DEVICE:-iphone}"
if [ "${1:-}" = "--device" ]; then
  device="${2:?--device needs iphone, ipad or all}"
  shift 2
fi
case "$device" in
  iphone|ipad) ;;
  all)
    if [ -n "${IOS_SIMULATOR_UDID:-}" ]; then
      echo "IOS_SIMULATOR_UDID names one simulator; use it with --device iphone or ipad" >&2
      exit 2
    fi
    overall=0
    for family in iphone ipad; do
      env -u SHELFARR_SMOKE_PORT -u SHELFARR_SMOKE_CONTROL_PORT -u SHELFARR_SMOKE_DEVICE \
        "$script" --device "$family" "$@" || overall=1
    done
    exit "$overall"
    ;;
  *) echo "Unknown device family '$device' (use iphone, ipad or all)" >&2; exit 2 ;;
esac

derived="${SHELFARR_SMOKE_DERIVED_DATA:-build}"
xcodegen generate
sdk_version="$(xcrun --sdk iphonesimulator --show-sdk-version)"

pick_simulator() {
  xcrun simctl list devices available --json | python3 -c '
import json, re, sys
family, sdk_text = sys.argv[1], sys.argv[2]
prefix = {"iphone": "iPhone", "ipad": "iPad"}[family]
runtimes = json.load(sys.stdin)["devices"]
sdk = tuple((list(map(int, sdk_text.split("."))) + [0, 0])[:3])
def version(key):
    found = re.search(r"iOS-(\d+)-(\d+)(?:-(\d+))?$", key)
    return tuple(int(part or 0) for part in found.groups()) if found else None
best = None
for key, devices in runtimes.items():
    v = version(key)
    if v is None or v > sdk:
        continue
    for device in devices:
        name = device["name"]
        if not device.get("isAvailable") or not name.startswith(prefix):
            continue
        # Prefer full-size models: no iPhone SE, no iPad mini.
        rank = (v, device.get("state") == "Booted", "SE" not in name and "mini" not in name)
        if best is None or rank > best[0]:
            best = (rank, device["udid"], name, key)
if best is None:
    sys.exit(f"No available {prefix} simulator supported by iOS SDK {sdk_text}")
print(best[1])
print(f"Using {best[2]} ({best[3]})", file=sys.stderr)
' "$1" "$sdk_version"
}

family="$device"
out="build/runtime-smoke/$family"
results="test-results/runtime-smoke/$family"
summary="$results/summary.json"
default_port=8765 default_control=8766
if [ "$family" = ipad ]; then default_port=8775; default_control=8776; fi
port="${SHELFARR_SMOKE_PORT:-$default_port}"
control_port="${SHELFARR_SMOKE_CONTROL_PORT:-$default_control}"

rm -rf "$out" "$results"
mkdir -p "$out" "$results"

udid="${IOS_SIMULATOR_UDID:-}"
[ -n "$udid" ] || udid="$(pick_simulator "$family")"

booted_here=0
server_pid=""
# shellcheck disable=SC2329
cleanup() {
  [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || true
  if [ "$booted_here" -eq 1 ]; then
    xcrun simctl shutdown "$udid" 2>/dev/null || true
  fi
}
trap cleanup EXIT
if xcrun simctl boot "$udid" 2>/dev/null; then booted_here=1; fi
xcrun simctl bootstatus "$udid" -b
xcrun simctl list devices --json | python3 -c '
import json, sys
udid, family, sdk, booted = sys.argv[1:5]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for device in devices:
        if device["udid"] == udid:
            json.dump({"family": family, "name": device["name"], "udid": udid, "runtime": runtime,
                       "sdk": sdk, "booted_by_script": booted == "1"}, sys.stdout, indent=2)
' "$udid" "$family" "$sdk_version" "$booted_here" > "$out/device.json" || true

if ! python3 -B RuntimeSmoke/test_formats_fixture.py > "$out/fixture-tests.log" 2>&1; then
  echo "The fixture's format tests failed:" >&2
  tail -n 40 "$out/fixture-tests.log" >&2
  exit 1
fi
if ! python3 -B RuntimeSmoke/test_read_along_fixture.py > "$out/read-along-fixture-tests.log" 2>&1; then
  echo "The fixture's read-along tests failed:" >&2
  tail -n 40 "$out/read-along-fixture-tests.log" >&2
  exit 1
fi

python3 -B RuntimeSmoke/smoke_server.py --port "$port" --control-port "$control_port" > "$out/server.log" 2>&1 &
server_pid=$!
ready=0
for _ in $(seq 1 300); do
  if curl -fsS "http://127.0.0.1:$control_port/stats" > /dev/null 2>&1; then ready=1; break; fi
  kill -0 "$server_pid" 2>/dev/null || break
  sleep 0.2
done
if [ "$ready" -ne 1 ]; then
  if kill -0 "$server_pid" 2>/dev/null; then
    echo "The fixture server did not answer on port $control_port within 60 seconds." >&2
  else
    echo "The fixture server exited before answering on port $control_port." >&2
  fi
  cat "$out/server.log" >&2 || true
  exit 1
fi

status=0
TEST_RUNNER_SHELFARR_SMOKE_PORT="$port" \
TEST_RUNNER_SHELFARR_SMOKE_CONTROL_PORT="$control_port" \
xcodebuild test \
  -project Shelfarr.xcodeproj \
  -scheme ShelfarrRuntimeSmoke \
  -configuration Debug \
  -destination "id=$udid" \
  -derivedDataPath "$derived" \
  -resultBundlePath "$out/RuntimeSmoke.xcresult" \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGN_STYLE=Manual \
  "$@" 2>&1 | tee "$out/xcodebuild.log" || status=$?

curl -fsS "http://127.0.0.1:$control_port/stats" > "$out/server-stats.json" 2>/dev/null || true
xcrun simctl spawn "$udid" log show --style compact --last 20m \
  --predicate 'process == "Shelfarr" OR process == "nsurlsessiond"' > "$out/device.log" 2>/dev/null || true
if [ -d "$out/RuntimeSmoke.xcresult" ]; then
  xcrun xcresulttool export attachments --path "$out/RuntimeSmoke.xcresult" --output-path "$out/attachments" \
    || echo "warning: could not export screenshots from the result bundle"
  xcrun xcresulttool get test-results summary --path "$out/RuntimeSmoke.xcresult" > "$summary" \
    || echo "warning: could not summarise the result bundle"
fi

if [ "$status" -eq 0 ]; then
  python3 - "$summary" "$family" <<'PY' || status=1
import json, sys
try:
    summary = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit("No readable test summary")
passed = summary.get("passedTests", 0)
failed = summary.get("failedTests", 0)
skipped = summary.get("skippedTests", 0)
print(f"Runtime smoke ({sys.argv[2]}): {passed} passed, {failed} failed, {skipped} skipped, result {summary.get('result')}")
if summary.get("result") != "Passed" or passed == 0 or failed:
    sys.exit(1)
PY
fi
exit "$status"

