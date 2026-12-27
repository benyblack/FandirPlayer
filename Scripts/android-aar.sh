#!/usr/bin/env bash
# Package the Java adapter with the exact native library chosen by the caller.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
input="${1:-.build/android/libfandir.so}"
output="${2:-.build/FandirPlayer.aar}"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/archive/jni/arm64-v8a" "$(dirname "$output")"
cp "$input" "$stage/archive/jni/arm64-v8a/libfandir.so"
javac --release 11 -classpath "$sdk/platforms/android-36/android.jar" -d "$stage/classes" Android/src/dev/fandir/player/*.java
jar cf "$stage/archive/classes.jar" -C "$stage/classes" .
cat >"$stage/archive/AndroidManifest.xml" <<'XML'
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="dev.fandir.player">
    <uses-sdk android:minSdkVersion="26"/>
    <uses-permission android:name="android.permission.INTERNET"/>
</manifest>
XML
echo '-keep class dev.fandir.player.FandirPlayer { native <methods>; }' >"$stage/archive/proguard.txt"
touch "$stage/archive/R.txt"
jar cf "$output" -C "$stage/archive" .
