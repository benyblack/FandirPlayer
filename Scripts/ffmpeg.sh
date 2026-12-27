#!/usr/bin/env bash
# Build the same minimal codec set for the Apple and Android adapters.
set -euo pipefail
cd "$(dirname "$0")/.."
base="$PWD/.build/vendor"
check="$PWD/Scripts/check_ffmpeg_license.py"
version=8.1.4
digest=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
src="$base/ffmpeg-$version"
relink=false
case "${1:-}" in
  --source-info) echo "$version $digest"; exit 0 ;;
  --prepare|--relink)
    # Recipient builds must use the source in the kit, even without a network.
    src="$PWD/FFmpeg/ffmpeg-$version"
    relink=true
    shift ;;
esac
mkdir -p "$base"
if [[ ! -x "$src/configure" ]]; then
  if ! $relink && [[ ! -f "$src.tar.xz" ]]; then
    curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz" -o "$src.tar.xz"
  fi
  echo "$digest  $src.tar.xz" | shasum -a 256 -c -
  [[ ! -e "$src" ]] || { echo "Refusing to overwrite an existing source directory"; exit 1; }
  tar xf "$src.tar.xz" -C "$(dirname "$src")"
fi
for sdk in "$@"; do
  out="$base/$sdk"
  if ! $relink && [[ -f "$out/complete" ]] && [[ "$out/complete" -nt "$0" ]]; then
    "$check" "$out"
    continue
  fi
  rm -f "$out/complete"
  mkdir -p "$out/obj"
  (
    cd "$out/obj"
    case "$sdk" in
      macosx) triple=arm64-apple-macos14.0 ;;
      iphoneos) triple=arm64-apple-ios18.0 ;;
      iphonesimulator) triple=arm64-apple-ios18.0-simulator ;;
      appletvos) triple=arm64-apple-tvos18.0 ;;
      appletvsimulator) triple=arm64-apple-tvos18.0-simulator ;;
      android)
        ndk="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/29.0.14206865}"
        bin="$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin" ;;
      *) exit 2 ;;
    esac
    if [[ "$sdk" = android ]]; then
      platform=(--target-os=android --cc="$bin/aarch64-linux-android26-clang" --ar="$bin/llvm-ar" --ranlib="$bin/llvm-ranlib" --nm="$bin/llvm-nm" --strip="$bin/llvm-strip")
    else
      platform=(--target-os=darwin --cc="xcrun --sdk $sdk clang -target $triple" --sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)" --enable-securetransport --enable-protocol=https,tls)
    fi
    echo "Building FFmpeg for $sdk"
    "$src/configure" --prefix="$out" --enable-cross-compile --arch=aarch64 \
      --disable-gpl --disable-nonfree --disable-version3 \
      --disable-everything --disable-autodetect "${platform[@]}" --disable-programs --disable-doc --disable-debug \
      --disable-avdevice --disable-swscale --enable-avfilter --enable-filter=bwdif,buffer,buffersink --enable-pic --enable-zlib \
      --enable-protocol=file,http,tcp --enable-demuxer=mpegts,matroska,mov,hls,webvtt,aac \
      --enable-parser=h264,hevc,aac,ac3,mpegaudio,mlp,dca,flac --enable-decoder=h264,aac,ac3,eac3,mp2,mp3,truehd,dca,flac \
      --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb > "$out/configure.log" 2>&1 || { tail -30 "$out/configure.log"; exit 1; }
    "$check" --configured-only "$out"
    make -j"${JOBS:-10}" install > "$out/build.log" 2>&1 || { tail -40 "$out/build.log"; exit 1; }
    "$check" "$out"
    if ! $relink; then touch "$out/complete"; fi
  )
done
