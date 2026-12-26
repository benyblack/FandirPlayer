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
player.start(url, mode: .live)  // Use player.start(url) for on-demand media.
```

Update the layer frame on layout. Observe `state`, `isBuffering`, `rebufferCount`, `deinterlacing` and `hardwareDecoding`, and read `position` in seconds. Use `pause()`, `play()` and `stop()`. Create a new instance for a new URL or replay. The app owns the audio session, interruptions and navigation. See [Demo/Lab.swift](Demo/Lab.swift) for SwiftUI integration.

## Live playback

Choose `.live` explicitly for a linear channel. A transport stream can also be an on-demand recording.
The implementation separates three decisions.

1. **Read and probe.** The portable reader limits live stream analysis to 300 ms of media and 512 KiB of probe data. Codec detection has a separate three-packet budget per stream. These limits do not bound wall time or the wait for a key frame. If an AAC packet contains several frames, the reader derives missing timestamps from the last real timestamp and the exact number of samples.
2. **Decode.** H.264 marked interlaced uses the portable software decoder and BWDIF. It emits one progressive picture per field in presentation order. The Apple adapter copies NV12 into pooled display surfaces. Progressive H.264 and HEVC use VideoToolbox. Live H.264 uses the reported reorder depth when available. Other cases retain the six-picture default.
3. **Present.** A producer copies borrowed access units and PCM to a bounded [live queue](Sources/FandirPlayer/LiveBuffer.swift). It stops reading at 256 packets, 4 MiB or about 1.5 seconds of compressed video. The consumer joins at the first displayable picture, discards earlier audio and targets 60 ms of video before starting. The synchronizer holds audio and video together if the queue runs dry and video headroom drops to 15 ms. Recovery targets 300 ms, 600 ms and then 900 ms of queued video after successive holds. A full queue or end of input allows immediate draining. The consumer cancels and joins the producer before releasing the reader.

## Platform boundary

| Component | Responsibility |
| --- | --- |
| [CFandir](Sources/CFandir/include/CFandir.h) | Open an absolute file path or a network URL, select streams, normalize timestamps, convert video to Annex B and decode audio to stereo PCM. |
| [Field decoder](Sources/CFandir/Fields.c) | Decode interlaced H.264, resolve field order and output NV12 pictures with presentation timestamps. |
| [Apple video](Sources/FandirPlayer/Video.swift) | Extract parameter sets, convert NAL units to length-prefixed samples, request VideoToolbox hardware acceleration, check the selected decoder and reorder pictures. |
| [Apple playback](Sources/FandirPlayer/FandirPlayer.swift) | Schedule decoded pictures and PCM on one AVSampleBufferRenderSynchronizer, bound read-ahead, pause and stop. |
| [Android build](Android/CMakeLists.txt) | Cross-compile the same C sources as libfandir.so and link the native test executable for arm64-v8a, API 26 and later. |

The reader returns compressed video. The optional field decoder has a separate C interface. Each video sample is one H.264 or HEVC access unit in decode order. Audio is native-endian signed 16-bit stereo at the source rate. Presentation timestamps and durations share a microsecond timeline. Consume or copy each sample before the next read. One thread owns a reader, with `fp_cancel` available to a second thread before destruction.

The intended Android TV adapter will submit Annex B data to MediaCodec, render to a Surface and drive video timing from AudioTrack. The native library currently has no JNI wrapper, Android UI, MediaCodec adapter or audio output. Its transport supports files and HTTP. The Apple build also enables HTTPS.

## Verification

```sh
Scripts/test.sh
Scripts/build-android.sh
```

The test script generates six clips, checks the C reader over files and loopback HTTP, then runs the Swift tests on macOS. Tests cover non-silent PCM, timeline alignment, 180 pictures per progressive clip, 300 pictures at 20 ms intervals for both field orders, presentation order, shareable pixel buffers, pause and resume, completion, cancellation and open failure. A loopback server interrupts delivery for four seconds at the two-second key frame. The test checks a stationary playback clock, one recovery, continued playback and a complete drain. The fixture server uses ffprobe from the command-line FFmpeg installation. To check a similar local clip that has a tone or soundtrack and aligned endpoints, pass an absolute path to `Scripts/test-core.sh`.

For Android builds on macOS, install the Android SDK, NDK 29.0.14206865, CMake 3.22.1 and Ninja. Override `ANDROID_HOME`, `ANDROID_NDK_HOME` or `CMAKE` for other local paths. With a connected ARM64 test device, the following runs the native test after fixture generation.

```sh
adb shell mkdir -p /data/local/tmp/fandir-player
adb push .build/android/libfandir.so .build/android/reader-test Demo/Media/* /data/local/tmp/fandir-player/
adb shell 'cd /data/local/tmp/fandir-player && LD_LIBRARY_PATH=. ./reader-test "$PWD"/*.ts "$PWD"/*.mkv'
```

## Prototype limits

- Test media covers H.264 and HEVC with AAC in TS and AC-3 in MKV. The audio build also enables E-AC-3, MP2 and MP3. The first version plays one selected audio stream in stereo.
- Streams need usable timestamps, stable formats and correct field signaling. The field path handles 8-bit 4:2:0 H.264. Long sessions, discontinuities, HDR, high bitrates and thermal load still need qualification.
- Seeking, track switching, subtitles, automatic reconnect and audio device recovery are outside this first implementation. No HLS demuxer is included.
- Keep this build local for development. Before distribution, review the exact FFmpeg configuration, corresponding source, notices and relinking materials for the static builds. The source and license files are in `.build/vendor/ffmpeg-8.1.4/` after bootstrap. No release packaging is included.

## Benchmark Lab

The [tvOS Benchmark Lab](Benchmark/README.md) runs FandirPlayer, TVVLCKit and AVPlayer against identical IPTV URLs or Emby originals. It produces per-trial JSON Lines and an offline HTML comparison. VLC is linked only to the separate benchmark app.

## Release kits

Each [library release](https://github.com/benyblack/FandirPlayer/releases) includes one verified archive containing the Apple XCFramework, Android TV native library, matching FFmpeg source, adapter objects, build recipes and notices. Use the named kit and its checksum for [offline relinking](RELINK.md). Maintainers can run `Scripts/release.py` from a clean checkout or use the [release workflow](docs/licensing.md#library-release-pipeline).

## License and contributions

Copyright 2026 FandirPlayer contributors. The original FandirPlayer code is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`).

The build uses FFmpeg under [LGPL 2.1 or later](docs/licenses/LGPL-2.1.txt). Apple and Android builds check the FFmpeg configuration and static archives. See the [third-party notices](THIRD_PARTY_NOTICES.md) and [distribution checklist](docs/licensing.md#before-distributing-binaries) before shipping a binary.

See [Contributing](CONTRIBUTING.md) for development setup, tests and dependency reviews.
