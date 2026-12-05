#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../android"
./gradlew --no-daemon \
  :app:testDebugUnitTest \
  :app:lintDebug \
  :app:assembleDebug \
  -Proborazzi.test.record=true
echo "Debug APK: $(pwd)/app/build/outputs/apk/debug/app-debug.apk"
echo "Rendered screens: $(pwd)/app/build/screenshots"
