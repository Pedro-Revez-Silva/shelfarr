#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../android"

if [[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" != "1" && "$(adb shell getprop ro.boot.qemu | tr -d '\r')" != "1" ]]; then
  echo "Refusing fixture instrumentation on a physical or unidentified device. Use an emulator; follow the physical-device acceptance guide for a personal phone." >&2
  exit 2
fi

adb shell settings put global hide_error_dialogs 1 || true
adb shell settings put secure anr_show_background 0 || true
adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS >/dev/null 2>&1 || true
adb logcat -c
smoke_status=0
./gradlew --no-daemon :app:connectedDebugAndroidTest || smoke_status=$?

mkdir -p app/build/reports/reader-smoke
adb logcat -d > app/build/reports/reader-smoke/logcat.txt || true
exit "$smoke_status"
