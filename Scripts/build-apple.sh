#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdks=(macosx iphonesimulator appletvsimulator iphoneos appletvos)
triples=(macos14.0 ios18.0-simulator tvos18.0-simulator ios18.0 tvos18.0)
if [[ ${1:-} = --mac-only ]]; then sdks=(macosx); fi
Scripts/ffmpeg.sh "${sdks[@]}"
args=()
for i in "${!sdks[@]}"; do
  sdk=${sdks[$i]}
  prefix="$PWD/.build/vendor/$sdk"
  grep -qw https "$prefix/configure.log" || { echo "Missing HTTPS for $sdk"; exit 1; }
  objects=()
  for src in Sources/CFandir/*.c; do
    obj="$prefix/$(basename "$src" .c).o"
    objects+=("$obj")
    xcrun --sdk "$sdk" clang -target "arm64-apple-${triples[$i]}" -O2 -Wall -Wextra -Werror \
    -ISources/CFandir/include -I"$prefix/include" -c "$src" -o "$obj"
  done
  xcrun libtool -static -o "$prefix/libCFandir.a" "${objects[@]}" "$prefix"/lib/*.a
  args+=(-library "$prefix/libCFandir.a" -headers "$PWD/Sources/CFandir/include")
done
mkdir -p Vendor
rm -rf Vendor/CFandir.xcframework
xcodebuild -create-xcframework "${args[@]}" -output Vendor/CFandir.xcframework
