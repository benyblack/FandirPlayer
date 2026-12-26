#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$sdk/ndk/29.0.14206865}"
cmake="${CMAKE:-$sdk/cmake/3.22.1/bin/cmake}"
build=.build/android
relink=OFF
if [[ ${1:-} = --relink ]]; then
  build=.build/android-relink
  relink=ON
  Scripts/ffmpeg.sh --relink android
else
  Scripts/ffmpeg.sh android
fi
"$cmake" -G Ninja -S Android -B "$build" -DFANDIR_RELINK="$relink" \
  -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-26 -DCMAKE_BUILD_TYPE=Release
"$cmake" --build "$build"
if [[ "$relink" = ON ]]; then
  mkdir -p Relinked/arm64-v8a
  cp "$build/libfandir.so" Relinked/arm64-v8a/
fi
