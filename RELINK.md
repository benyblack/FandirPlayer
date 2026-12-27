# Rebuilding FandirPlayer with a modified FFmpeg

Download the named `FandirPlayer-<revision>.tar.gz` and the adjacent `SHA256SUMS` from the release. GitHub's automatic source archives omit generated libraries, wrapper objects and FFmpeg sources.

This kit covers the FandirPlayer library. It contains no app-store package, signing keys or proprietary application objects. Distributors of apps that link the player must evaluate their own final executable and provide the additional materials it needs. See [licensing and distribution](docs/licensing.md).

## Check the download

From the directory containing the two downloaded files, run the following. Keep the outer and inner checksum files in their separate directories.

```sh
shasum -a 256 -c SHA256SUMS
archive=$(awk 'NR == 1 {print $2}' SHA256SUMS)
tar xzf "$archive"
cd "${archive%.tar.gz}"
shasum -a 256 -c SHA256SUMS
```

The outer checksum covers the tarball. The inner file covers the original kit contents. Check both before edits. The checksums detect changes, so obtain them from a trusted release.

## What is included

- `RELEASE.json` records the source commit, toolchain versions, configuration for each target, input archive hashes and final library hashes. The temporary paths in FFmpeg's configuration describe the build environment. The scripts resolve local paths again on your machine.
- `FFmpeg/ffmpeg-*.tar.xz` is the unmodified upstream source used for this release. It includes upstream copyright notices and license texts. [Third-party notices](THIRD_PARTY_NOTICES.md) and [LGPL 2.1](docs/licenses/LGPL-2.1.txt) accompany the [Apache-licensed](LICENSE) player.
- `Relink/<sdk>/` contains the compiled C adapter objects before FFmpeg was linked. `Sources/`, `Package.swift`, `Scripts/` and `Android/CMakeLists.txt` provide the adapter source, Swift player and build recipes.
- `Vendor/CFandir.xcframework` includes arm64 macOS, iOS, tvOS and both Apple simulator slices. `Android/arm64-v8a/libfandir.so` targets Android API 26 and later.

## Prepare and edit FFmpeg

Use an Apple Silicon Mac with Python 3.9 or newer, Make, and Xcode with the relevant SDKs. For Android TV install Ninja, Android NDK 29.0.14206865 and CMake. The AAR wrapper also needs JDK 17 or newer and Android SDK platform 36. The default CMake location is the Android SDK's `cmake/3.22.1/bin/cmake`. Set `ANDROID_NDK_HOME` and `CMAKE` to local paths for other installations. Consult `RELEASE.json` for the versions used for your kit. Use a short working path without spaces.

```sh
Scripts/ffmpeg.sh --prepare
```

This verifies the bundled archive before first extraction and creates `FFmpeg/ffmpeg-<version>/`. Edit the extracted sources there. Keep the FFmpeg interfaces and target ABIs compatible with the supplied objects. Running preparation again preserves existing edits. The relink commands use this local source tree without downloading FFmpeg.

## Relink the target you need

**Apple**

```sh
Scripts/build-apple.sh --relink
```

The output is `Relinked/CFandir.xcframework`. To consume it with the supplied Swift package, move the original aside in this working copy, install the replacement and use a fresh Swift build directory.

```sh
mv Vendor/CFandir.xcframework Vendor/CFandir.original.xcframework
cp -R Relinked/CFandir.xcframework Vendor/
swift build --scratch-path .build/consumer --target FandirPlayer
```

For iOS or tvOS, rebuild the consuming Xcode target against this local package. Use your own identity for device signing.

**Android TV**

```sh
Scripts/build-android.sh --relink
Scripts/android-aar.sh Relinked/arm64-v8a/libfandir.so Relinked/FandirPlayer.aar
```

The build produces `Relinked/arm64-v8a/libfandir.so` and links a native reader test against the replacement. Use the resulting library in the consumer's arm64-v8a native library directory, then rebuild and sign the consuming application. For a Gradle consumer, replace the original Android/FandirPlayer.aar with Relinked/FandirPlayer.aar before rebuilding the application. This contains the same native binary and Java adapter.

Both commands use the original adapter objects, rebuild FFmpeg and run the project's LGPL configuration checks. Start from a fresh extraction when changing SDKs or toolchains. Use the regular build commands without `--relink` to compile the adapter sources against the pinned upstream FFmpeg instead. System SDKs and tools are supplied separately.
