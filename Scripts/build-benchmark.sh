#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/benchmark
vlc="${TVVLCKIT:-$PWD/../MyPTV/Pods/TVVLCKit/TVVLCKit.xcframework}"
[[ -d "$vlc" ]] || { echo "Set TVVLCKIT to the TVVLCKit.xcframework path"; exit 1; }
vlc=$(cd "$vlc" && pwd)
# The native target is an XCFramework. Regenerate it before resolving the package
# so changes in headers, decoder sources and FFmpeg options cannot be missed.
Scripts/build-apple.sh
ln -sfn "$vlc" Benchmark/TVVLCKit.xcframework
xcodegen generate --spec Benchmark/project.yml
if [[ -n "${APPLE_TV:-}" ]]; then
  options=(-destination "platform=tvOS,id=$APPLE_TV" -allowProvisioningUpdates
           "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM for tvOS signing}" CODE_SIGN_STYLE=Automatic)
else
  options=(-destination 'generic/platform=tvOS Simulator' CODE_SIGNING_ALLOWED=NO)
fi
revision=$(git describe --always --dirty --abbrev=10)
xcodebuild -project Benchmark/Benchmark.xcodeproj -scheme Benchmark -configuration Release \
  "${options[@]}" "FP_REVISION=$revision" -derivedDataPath .build/benchmark/dd ARCHS=arm64 >.build/benchmark/build.log 2>&1 || {
  grep -m12 -E 'error:|Undefined symbols' .build/benchmark/build.log
  exit 1
}
