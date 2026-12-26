#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
Scripts/build-apple.sh
if [[ ! -f Demo/Media/hevc.mkv ]]; then Scripts/fixtures.sh; fi
xcodegen generate --spec Demo/project.yml
for platform in "iOS Simulator" "tvOS Simulator" iOS tvOS; do
  scheme=FandirLab
  if [[ "$platform" = tvOS* ]]; then scheme=FandirLabTV; fi
  log=".build/$platform.log"
  echo "Building $platform"
  xcodebuild -project Demo/FandirLab.xcodeproj -scheme "$scheme" -destination "generic/platform=$platform" \
    -derivedDataPath .build/lab ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build > "$log" 2>&1 || {
      grep -E 'error:|Undefined symbols' "$log" | head -15; exit 1;
    }
done
