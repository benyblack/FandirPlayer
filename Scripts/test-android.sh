#!/usr/bin/env bash
# Explicitly target a disposable ARM64 emulator. Test actual Surface deliveries.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
device="${ANDROID_SERIAL:?Specify a test emulator}"
[[ "$device" == emulator-* ]] || exit 2
out="$PWD/.build/android-test"
mkdir -p "$out"
rm -rf "$out/classes"
jar="$sdk/platforms/android-36/android.jar"
Scripts/build-android.sh
[[ -f Demo/Media/h264.mp4 ]] || Scripts/fixtures.sh
javac --release 11 -classpath "$jar" -d "$out/classes" Android/src/dev/fandir/player/*.java Tests/Android/Playback.java
jar cf "$out/input.jar" -C "$out/classes" .
"$sdk/build-tools/36.0.0/d8" --lib "$jar" --min-api 26 --output "$out" "$out/input.jar"
adb=("$sdk/platform-tools/adb" -s "$device")
dest="/data/local/tmp/fandir-$$"
"${adb[@]}" shell mkdir "$dest"
trap '"${adb[@]}" shell rm -rf "$dest"' EXIT
"${adb[@]}" push "$out/classes.dex" .build/android/libfandir.so Demo/Media/{h264.ts,h264.mp4,hevc.mkv} "$dest/" >/dev/null
"${adb[@]}" shell "cd $dest && export CLASSPATH=$dest/classes.dex LD_LIBRARY_PATH=$dest && app_process $dest Playback $dest/h264.ts $dest/hevc.mkv $dest/h264.mp4"
