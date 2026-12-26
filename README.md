# FandirPlayer

A standalone playback library for MPEG transport streams and Matroska files. The first prototype uses a portable C reader, an Apple renderer and a SwiftUI test app. It has no dependency on Fandir, VLCKit or an IPTV account.

## Run the demo

On an Apple Silicon Mac with Xcode 16 or newer, XcodeGen, Python 3 and a command-line FFmpeg with libx264 and libx265, run the following from the repository root.

```sh
Scripts/build-lab.sh
open Demo/FandirLab.xcodeproj
```

Select **FandirLab** for iPhone or iPad, or **FandirLabTV** for Apple TV. Run on an ARM64 simulator. For hardware, select your signing team in Xcode. The minimum versions are iOS 18 and tvOS 18. The build script checks unsigned device builds as well as both simulator builds.

The app plays a six-second test pattern with a tone. Select a clip to switch inputs, use the transport button to pause, resume or replay, and check the decoder indicator. The timestamp burned into the pattern should follow the player clock. Launch arguments include `--muted` and one of `h264.ts`, `hevc.ts`, `h264.mkv` or `hevc.mkv`.

The first build downloads the pinned FFmpeg 8.1.4 source archive, verifies its SHA-256 digest and builds the selected libraries locally. The command-line FFmpeg is only used to generate test media. The generated Xcode project, fixtures, XCFramework and build directory are ignored by Git. Run the scripts again after a fresh clone.

## Use the Apple library

Run `Scripts/build-apple.sh` before resolving the local Swift package and after changing the C core. Add this directory as a local package dependency and link the FandirPlayer product. The package also supports macOS 14 for testing.

```swift
import FandirPlayer

// On the main actor, retain one player for the lifetime of this load.
let player = FandirPlayer()
view.layer.addSublayer(player.displayLayer)
player.displayLayer.frame = view.bounds
player.start(url)
```

Update the layer frame on layout. Observe `state` and `hardwareDecoding`, and read `position` in seconds. Use `pause()`, `play()` and `stop()`. Create a new instance for a new URL or replay. The app owns the audio session, interruptions and navigation. See [Demo/Lab.swift](Demo/Lab.swift) for SwiftUI integration.

## Platform boundary

| Component | Responsibility |
| --- | --- |
| [CFandir](Sources/CFandir/include/CFandir.h) | Open an absolute file path or a network URL, select streams, normalize timestamps, convert video to Annex B and decode audio to stereo PCM. |
| [Apple video](Sources/FandirPlayer/Video.swift) | Extract parameter sets, convert NAL units to length-prefixed samples, request VideoToolbox hardware acceleration, check the selected decoder and reorder pictures. |
| [Apple playback](Sources/FandirPlayer/FandirPlayer.swift) | Schedule decoded pictures and PCM on one AVSampleBufferRenderSynchronizer, bound read-ahead, pause and stop. |
| [Android build](Android/CMakeLists.txt) | Cross-compile the same C sources as libfandir.so and link the native test executable for arm64-v8a, API 26 and later. |

Video stays compressed across the C boundary. Each video sample is one H.264 or HEVC access unit in decode order. Audio is native-endian signed 16-bit stereo at the source rate. Presentation timestamps and durations share a microsecond timeline. Consume or copy each sample before the next read. One thread owns a reader, with `fp_cancel` available to a second thread before destruction.

The intended Android TV adapter will submit Annex B data to MediaCodec, render to a Surface and drive video timing from AudioTrack. The native library currently has no JNI wrapper, Android UI, video decoder or audio output. Its transport supports files and HTTP. The Apple build also enables HTTPS.

## Verification

```sh
Scripts/test.sh
Scripts/build-android.sh
```

The test script generates four clips, checks the C reader over files and loopback HTTP, then runs the Swift tests on macOS. Tests cover non-silent PCM, timeline alignment, all 180 pictures per clip, presentation order, shareable pixel buffers, pause and resume, completion, cancellation and open failure. To check a similar local clip that has a tone or soundtrack and aligned endpoints, pass an absolute path to `Scripts/test-core.sh`.

For Android builds on macOS, install the Android SDK, NDK 29.0.14206865, CMake 3.22.1 and Ninja. Override `ANDROID_HOME`, `ANDROID_NDK_HOME` or `CMAKE` for other local paths. With a connected ARM64 test device, the following runs the native test after fixture generation.

```sh
adb shell mkdir -p /data/local/tmp/fandir-player
adb push .build/android/libfandir.so .build/android/reader-test Demo/Media/* /data/local/tmp/fandir-player/
adb shell 'cd /data/local/tmp/fandir-player && LD_LIBRARY_PATH=. ./reader-test "$PWD"/*.ts "$PWD"/*.mkv'
```

## Prototype limits

- Test media covers H.264 and HEVC with AAC in TS and AC-3 in MKV. The audio build also enables E-AC-3, MP2 and MP3. The first version plays one selected audio stream in stereo.
- Streams need usable timestamps and a stable format. Video reordering holds up to six decoded frames. Long-running live streams, discontinuities, HDR, high bitrates, real providers and physical devices still need qualification.
- Seeking, track switching, subtitles, adaptive buffering, reconnect and audio recovery are outside this first implementation. No HLS demuxer is included.
- Keep this build local for development. Before distribution, review the exact FFmpeg configuration, corresponding source, notices and relinking materials for the static builds. The source and license files are in `.build/vendor/ffmpeg-8.1.4/` after bootstrap. No release packaging is included.

## Benchmark Lab

The [tvOS Benchmark Lab](Benchmark/README.md) runs FandirPlayer, TVVLCKit and AVPlayer against identical IPTV URLs or Emby originals. It produces per-trial JSON Lines and an offline HTML comparison. VLC is linked only to the separate benchmark app.
