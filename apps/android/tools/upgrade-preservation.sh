#!/usr/bin/env bash
#
#
#
set -euo pipefail
cd "$(dirname "$0")/.."

old_code=3
new_code="${1:-4}"
baseline_ref=1b99abe3f3f73c79aa6ba86d42c1458678cad98f
if [[ ! "$new_code" =~ ^[0-9]+$ ]] || (( new_code <= old_code || new_code > 2100000000 )); then
  echo "The new version code must be an integer above $old_code and at most 2100000000." >&2
  exit 2
fi
package=org.shelfarr.app.debug
runner="$package.test/androidx.test.runner.AndroidJUnitRunner"
out="app/build/reports/upgrade-preservation"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

if [[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" != "1" && "$(adb shell getprop ro.boot.qemu | tr -d '\r')" != "1" ]]; then
  echo "Refusing: this test uninstalls $package first. Use an emulator." >&2
  exit 2
fi

scratch_root="${TMPDIR:-${XDG_CACHE_HOME:-$HOME/.cache}/shelfarr-upgrade-tests}"
mkdir -p "$scratch_root"
baseline_dir="$(mktemp -d "$scratch_root/shelfarr-upgrade.XXXXXXXX")"
trap 'rm -rf -- "$baseline_dir"' EXIT
repo_root="$(git rev-parse --show-toplevel)"
git -C "$repo_root" archive "$baseline_ref" apps/android apps/design | tar -x -C "$baseline_dir"
seed_source="$(pwd)/tools/upgrade-seed/UpgradeSeedTest.kt"
mkdir -p "$baseline_dir/apps/android/app/src/androidTest/java/org/shelfarr/app/upgrade"
cp "$seed_source" "$baseline_dir/apps/android/app/src/androidTest/java/org/shelfarr/app/upgrade/"
(
  cd "$baseline_dir/apps/android"
  ./gradlew --no-daemon -q :app:assembleDebug :app:assembleDebugAndroidTest \
    -PshelfarrVersionCode="$old_code" -PshelfarrVersionName=0.1.2
  cp app/build/outputs/apk/debug/app-debug.apk "$out/old.apk"
  cp app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk "$out/old-test.apk"
)
./gradlew --no-daemon -q :app:assembleDebug :app:assembleDebugAndroidTest \
  -PshelfarrVersionCode="$new_code" -PshelfarrVersionName="0.0.$new_code"
cp app/build/outputs/apk/debug/app-debug.apk "$out/new.apk"
cp app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk "$out/test.apk"

instrument() {
  local stage="$1" test="$2"
  shift 2
  local log="$out/$stage.txt"
  adb shell am instrument -w -r -e shelfarrUpgradeStage "$stage" "$@" \
    -e class "org.shelfarr.app.upgrade.$test#$stage" "$runner" | tee "$log"
  grep -q "^OK (1 test)" "$log" || { echo "Stage $stage failed: $log" >&2; exit 1; }
  if grep -q "AssumptionViolatedException" "$log"; then echo "Stage $stage was skipped: $log" >&2; exit 1; fi
}

install_update() {
  local apk="$1" log="$out/install-$(basename "$1" .apk).txt"
  adb install -r "$apk" | tee "$log"
  grep -q "^Success" "$log" || { echo "In-place install of $apk failed: $log" >&2; exit 1; }
}

first_install() {
  adb shell dumpsys package "$package" | tr -d '\r' | sed -n 's/^ *firstInstallTime=//p' | head -1
}

adb logcat -c || true
adb uninstall "$package" > /dev/null 2>&1 || true
adb uninstall "$package.test" > /dev/null 2>&1 || true
adb install "$out/old.apk"
adb install "$out/old-test.apk"
adb shell dumpsys package "$package" | grep -E "versionCode|firstInstallTime|lastUpdateTime" | tee "$out/package-before.txt"
installed_at="$(first_install)"

instrument seed UpgradeSeedTest

install_update "$out/new.apk"
adb shell dumpsys package "$package" | grep -E "versionCode|firstInstallTime|lastUpdateTime" | tee "$out/package-after.txt"
if [[ -z "$installed_at" || "$(first_install)" != "$installed_at" ]]; then
  echo "The update reinstalled $package instead of replacing it in place." >&2
  exit 1
fi
install_update "$out/test.apk"

instrument verify UpgradePreservationTest -e shelfarrExpectVersionCode "$new_code" -e shelfarrUpgradeCleanup true
adb logcat -d > "$out/logcat.txt" || true
echo "Upgrade preservation passed: $out"
