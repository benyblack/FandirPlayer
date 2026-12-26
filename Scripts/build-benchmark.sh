#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/benchmark
vlc="${TVVLCKIT:-$PWD/../MyPTV/Pods/TVVLCKit/TVVLCKit.xcframework}"
[[ -d "$vlc" ]] || { echo "Set TVVLCKIT to the TVVLCKit.xcframework path"; exit 1; }
vlc=$(cd "$vlc" && pwd)
if [[ ! -d Vendor/CFandir.xcframework/tvos-arm64-simulator || Sources/CFandir/Reader.c -nt Vendor/CFandir.xcframework/Info.plist ]]; then
  Scripts/build-apple.sh
fi
ln -sfn "$vlc" Benchmark/TVVLCKit.xcframework
xcodegen generate --spec Benchmark/project.yml
xcodebuild -project Benchmark/Benchmark.xcodeproj -scheme Benchmark -configuration Release \
  -destination 'generic/platform=tvOS Simulator' -derivedDataPath .build/benchmark/dd \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build >.build/benchmark/build.log 2>&1 || {
  grep -m12 -E 'error:|Undefined symbols' .build/benchmark/build.log
  exit 1
}
