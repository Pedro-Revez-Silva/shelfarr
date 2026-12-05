#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../android"

if [[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" != "1" && "$(adb shell getprop ro.boot.qemu | tr -d '\r')" != "1" ]]; then
  echo "Refusing fixture instrumentation on a physical or unidentified device. Use an emulator; follow the physical-device acceptance guide for a personal phone." >&2
  exit 2
fi

adb logcat -c
smoke_status=0
./gradlew --no-daemon :app:connectedDebugAndroidTest || smoke_status=$?

mkdir -p app/build/reports/reader-smoke
adb logcat -d > app/build/reports/reader-smoke/logcat.txt || true
exit "$smoke_status"
