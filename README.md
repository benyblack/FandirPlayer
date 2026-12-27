# FandirPlayer

A standalone playback library for MPEG transport streams, Matroska, MP4 and clear HTTP Live Streaming. A portable FFmpeg reader feeds Apple and Android renderers. It has no dependency on Fandir, VLCKit or an IPTV account.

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

For on-demand sources use `seek(to:)`, `setRate(_:)` (0.5–2), `selectAudio(_:)` and `selectSubtitle(_:)`. Track identifiers come from `tracks`. Pass nil to disable subtitles. Draw the current `subtitle` string in the host view. Changing selection reopens the input and seeks back. Await `finishStopping()` after `stop()` to serialize connection ownership.

## Live playback

Choose `.live` explicitly for a linear channel. A transport stream can also be an on-demand recording.
The implementation separates three decisions.

1. **Read and probe.** The portable reader limits live stream analysis to 150 ms of media and 512 KiB of probe data. Codec detection has a separate three-packet budget per stream. These limits do not bound wall time or the wait for a key frame. If an AAC packet contains several frames, the reader derives missing timestamps from the last real timestamp and the exact number of samples.
2. **Decode.** H.264 marked interlaced uses the portable software decoder and BWDIF. It emits one progressive picture per field in presentation order. The Apple adapter copies NV12 into pooled display surfaces. Progressive H.264 and HEVC use VideoToolbox. Live H.264 uses the reported reorder depth when available. Other cases retain the six-picture default.
3. **Present.** A producer copies borrowed access units and PCM to a bounded [live queue](Sources/FandirPlayer/LiveBuffer.swift). It stops reading at 256 packets, 4 MiB or about 1.5 seconds of compressed video. The consumer joins at the first displayable picture and discards earlier audio. It cancels and joins the producer before releasing the reader.

**Startup on Apple.** After decoding the first picture, the player can build a reserve in the compressed queue. H.264 targets 200 ms and HEVC targets 260 ms to cover deeper reordering. Recent delivery delays can add up to 90 ms for either codec. The reserve check waits at most 120 ms for H.264 or 350 ms for HEVC. It ends immediately on a full queue or end of input. The playback clock normally starts with 60 ms of decoded video or four pictures. Network probing and waiting for a key frame are separate from these budgets.

**Playback and recovery.** The Apple adapter targets up to 320 ms of decoded live media when the other track has over 120 ms queued or video plays alone. Otherwise it allows up to 750 ms for uneven packet delivery. Both platforms hold playback when the input queue runs dry and video headroom drops to 15 ms. The shared policy measures delivery deficits over short windows and ignores time blocked by the consumer. Its estimate falls by 50 ms per second of stable delivery. A first recovery needs 220 ms plus the measured deficit. A gap detected only when packets return sets a minimum reserve for that recovery, up to 400 ms. Closely spaced stalls raise the base to 560 ms and then 900 ms, with a 900 ms overall cap. Each 12 seconds of uninterrupted media retires one level. A full queue or end of input permits immediate draining.

The [shared policy](Sources/CFandir/Policy.c) also normalizes large live timestamp jumps. Live network failures retry after 250, 500 and 1000 ms, with a new budget after sustained playback. Live network EOF reconnects automatically. Use `reconnectOnEOF: false` for finite live fixtures. The Apple player publishes opening, playing, paused, seeking, buffering, recovering, ended, stopped and failed states. Inspect `metrics` for queue and decoder statistics.

[LiveTuner](Sources/FandirPlayer/LiveTuner.swift) owns one channel by default. Hosts with an available connection can opt into `allowSpareConnection` and call `prepare(_:)` with a predicted URL. One muted prediction expires after five seconds. Await `tune(_:)` and attach the resulting display layer. Use `await tuner.stop()` when leaving the screen. The library stores no channel history.

## Platform boundary

| Component | Responsibility |
| --- | --- |
| [CFandir](Sources/CFandir/include/CFandir.h) | Open an absolute file path or a network URL, select streams, normalize timestamps, convert video to Annex B and decode audio to PCM. |
| [Field decoder](Sources/CFandir/Fields.c) | Decode interlaced H.264, resolve field order and output NV12 pictures with presentation timestamps. |
| [Apple video](Sources/FandirPlayer/Video.swift) | Extract parameter sets, convert NAL units to length-prefixed samples, request VideoToolbox hardware acceleration, check the selected decoder and reorder pictures. |
| [Apple playback](Sources/FandirPlayer/FandirPlayer.swift) | Schedule decoded pictures and PCM on one AVSampleBufferRenderSynchronizer, bound read-ahead, pause and stop. |
| [Android build](Android/CMakeLists.txt) | Cross-compile the same C sources as libfandir.so and link the native test executable for arm64-v8a, API 26 and later. |

The reader returns compressed video. The optional field decoder has a separate C interface. Each video sample is one H.264 or HEVC access unit in decode order. Audio is native-endian signed 16-bit PCM at the source rate. Stereo is the default. Call `fp_enable_surround` before reading to preserve a known 5.1 layout or fold wider layouts into 5.1. Use `FPSample.channels` for the interleaved stride. Presentation timestamps and durations share a microsecond timeline. Consume or copy each sample before the next read. One thread owns a reader, with `fp_cancel` available to a second thread before destruction.

## Audio output

On Apple platforms, use `FandirPlayer(audioOutput: .auto, dialogueBoost: false, selectOutput: ...)`. The host sets up the audio session. The selector receives a candidate channel count on the serial playback worker before audio starts. Return the number of usable outputs after negotiating the route. An unavailable or rejected 5.1 request should return 2. Compare `metrics.audioChannels` with `metrics.outputChannels` to see the decoded and rendered layouts. The host can restore its prior preference after `finishStopping()`.

| Mode | Behavior |
| --- | --- |
| Auto | Follow the host's route choice. Without route information, choose stereo. |
| Stereo | Always render two channels, including for a 5.1 input. |
| Surround | Prefer 5.1 for a matching source. The host should verify the route and select stereo when unavailable. Without an Apple selector this delegates 5.1 routing to the OS. |

Both adapters use the same PCM mixer. It folds the center equally into left and right, keeps each surround on its own side, and omits the effects-only LFE channel from stereo. The weights sum to unity at full scale. Dialogue Boost increases center level relative to the other channels by about 6 dB. It normalizes the stereo mix and attenuates the other five channels for 5.1 output. It does not isolate speech or alter native stereo tracks. Set preferences when creating the player. There is no upmix or encoded passthrough.

## Android TV

Build with `Scripts/build-android.sh && Scripts/android-aar.sh` and import `.build/FandirPlayer.aar` in an arm64-v8a app (API 26+). Packaging requires JDK 17+ and Android SDK platform 36. The [adapter](Android/src/dev/fandir/player/FandirPlayer.java) sends progressive Annex B to MediaCodec, presents to a host Surface and uses AudioTrack for PCM output and timing. The listener runs on the playback worker. The host manages audio focus and posts UI updates on the main thread.

```java
FandirPlayer player = new FandirPlayer(surface, false, state -> logState(state));
player.start(pathOrHttpURL, true);
// On teardown
player.close();
player.awaitStopped(); // off the UI thread, before releasing the Surface
```

For audio policy, pass `AudioOutputMode`, a Dialogue Boost flag, and the active output's `AudioDeviceInfo` after the listener. Auto considers HDMI, ARC, eARC and USB audio devices. Surround also considers other devices advertising six-channel PCM. A missing route, unsupported layout or rejected 5.1 track gets a local stereo mix. Supply a fresh route when reopening after a device change. The original constructor remains stereo-safe. Use `decodedChannels()` and `outputChannels()` to inspect the two layouts.

The adapter feeds the earliest queued PCM up to 280 ms ahead of the video presentation time. This lets AudioTrack keep advancing while video waits for its deadline. Read `audioUnderruns()` alongside `rebuffers()` and `positionUs()` to distinguish audio starvation from deliberate buffering. For live HEVC, if the first decoder blocks input for 1.25 seconds before producing a picture, the player can try another decoder. Playback and file decoding retain the five-second input timeout.

For resume and track selection supply the desired microsecond position, audio ID and subtitle ID when starting a fresh session. The adapter reports text cues to the host. To test real output buffers on a disposable ARM64 emulator run `ANDROID_SERIAL=emulator-5554 Scripts/test-android.sh` with Android build tools 36.0.0.

## Verification

```sh
Scripts/test.sh
Scripts/build-android.sh
```

The test script generates progressive, interlaced and multitrack clips, checks the C reader over files and loopback HTTP, then runs the Swift tests on macOS. Tests cover non-silent PCM, timeline alignment, 180 pictures per progressive clip, 300 pictures at 20 ms intervals for both field orders, presentation order, shareable pixel buffers, pause and resume, completion, cancellation and open failure. A loopback server interrupts delivery for four seconds at the two-second key frame. The test checks a stationary playback clock, one recovery, continued playback and a complete drain. A separate paced HEVC test checks startup, zero holds and playback to the end of the clip. The Android emulator test checks playback time, output frames and audio underruns with grouped AAC packets. The fixture server uses ffprobe from the command-line FFmpeg installation. To check a similar local clip that has a tone or soundtrack and aligned endpoints, pass an absolute path to `Scripts/test-core.sh`.

For Android builds on macOS, install the Android SDK, NDK 29.0.14206865, CMake 3.22.1 and Ninja. Override `ANDROID_HOME`, `ANDROID_NDK_HOME` or `CMAKE` for other local paths. With a connected ARM64 test device, the following runs the native test after fixture generation.

```sh
adb shell mkdir -p /data/local/tmp/fandir-player
adb push .build/android/libfandir.so .build/android/reader-test Demo/Media/* /data/local/tmp/fandir-player/
adb shell 'cd /data/local/tmp/fandir-player && LD_LIBRARY_PATH=. ./reader-test "$PWD"/*.ts "$PWD"/*.mkv'
```

## Qualification limits

- Apple clients can use `FandirPlayer(surround: true)` for 5.1 PCM with compatible layouts, including E-AC-3, TrueHD, DTS and FLAC. The OS chooses physical speaker output. Hosts can use the optional `prepareAudioOutput` initializer callback to configure the active audio session on the serial playback worker before the first PCM buffer. The callback receives the decoded channel count and may run again on a seek, reconnect or track change. Keep it short and restore any session changes after awaiting `finishStopping()`. Object audio and compressed passthrough are not provided. Text tracks support plain SubRip, WebVTT and MOV text payloads. Rendering, styling and bitmap subtitles need further work.
- Apple HTTPS is enabled. Android currently supports files and HTTP. Use trusted sources. Encrypted HLS, DRM and custom request headers are outside the current profile.
- The Apple field renderer accepts 8-bit 4:2:0 H.264. The Android adapter rejects signaled interlaced content. Validate hardware decoding, HDR, thermal load, audio routes and long playback on each target device before deployment.
- The benchmark measures muted playback. PCM continuity and scheduled timestamps cannot validate speaker output or physical lip sync.

## Benchmark Lab

The [tvOS Benchmark Lab](Benchmark/README.md) runs FandirPlayer, TVVLCKit and AVPlayer against identical IPTV URLs or Emby originals. It produces per-trial JSON Lines and an offline HTML comparison. VLC is linked only to the separate benchmark app.

## Release kits

Each [library release](https://github.com/benyblack/FandirPlayer/releases) includes one verified archive containing the Apple XCFramework, Android TV native library and AAR, matching FFmpeg source, adapter objects, build recipes and notices. Use the named kit and its checksum for [offline relinking](RELINK.md). Maintainers can run `Scripts/release.py` from a clean checkout or use the [release workflow](docs/licensing.md#library-release-pipeline).

## License and contributions

Copyright 2026 FandirPlayer contributors. The original FandirPlayer code is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`).

The build uses FFmpeg under [LGPL 2.1 or later](docs/licenses/LGPL-2.1.txt). Apple and Android builds check the FFmpeg configuration and static archives. See the [third-party notices](THIRD_PARTY_NOTICES.md) and [distribution checklist](docs/licensing.md#before-distributing-binaries) before shipping a binary.

See [Contributing](CONTRIBUTING.md) for development setup, tests and dependency reviews.


### HDR and startup

The Apple HEVC decoder requests 10-bit YUV for PQ and HLG transfer functions and propagates color metadata to the display layer. The host app manages display matching and decides whether to route Dolby Vision to a native player. Live inputs use a 150 ms media analysis budget and skip frame rate sampling. This is a probe budget, not a network timeout. `metrics.openSeconds` reports the latest reader open and `metrics.audioChannels` the PCM output channel count.
