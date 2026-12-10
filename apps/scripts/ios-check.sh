#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../ios"

(cd ShelfarrCore && swift test)

xcodegen generate
destination="${IOS_DESTINATION:-generic/platform=iOS Simulator}"
xcodebuild \
  -project Shelfarr.xcodeproj \
  -scheme Shelfarr \
  -configuration Debug \
  -destination "$destination" \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  build
