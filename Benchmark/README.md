# FandirPlayer Benchmark Lab

Compare three engines on a physical Apple TV or in a tvOS simulator from an Apple Silicon Mac. The runner builds a standalone Release app, launches a fresh process for every trial and connects to one URL at a time. It does not change the Fandir app or its engine preferences.

## Setup

Use the [project prerequisites](../README.md), Python 3.9 or newer and TVVLCKit 3.7.4. The build looks for the existing framework under the sibling MyPTV checkout. Set `TVVLCKIT` to an absolute path ending in `TVVLCKit.xcframework` to use a different local copy. The lab links the framework dynamically. Run commands from the repository root.

```sh
Scripts/build-benchmark.sh
Scripts/check-benchmark.py
python3 -m unittest discover -s Tests -p 'test_*.py'
```

The check generates local H.264 and AAC streams, serves them over loopback and checks that every engine can produce moving video and an advancing clock on a supported format. It creates a dedicated simulator and stores its ID under `.build/benchmark/device`. Pass `--device SIMULATOR_UDID` to the benchmark runner to use another tvOS simulator.

## Physical Apple TV

Pair the TV in Xcode and choose the physical identifier from `xcrun devicectl list devices`. Use a signing team authorized for development. Build and install the isolated benchmark app once per revision. Increment the version and build in `Benchmark/project.yml` for a new deployment.

```sh
export APPLE_TV='device-id' DEVELOPMENT_TEAM='team-id'
Scripts/build-benchmark.sh
xcrun devicectl device install app --device "$APPLE_TV" \
  .build/benchmark/dd/Build/Products/Release-appletvos/Benchmark.app
Scripts/benchmark.py ../MyPTV/Local/stream-lab-sources.json --apple-tv "$APPLE_TV" \
  --ids L01-TS L04-TS L07-TS --rounds 3
```

Pass `--apple-tv "$APPLE_TV"` on each physical run, including Emby. The build script uses the environment variable to choose a signing destination. The runner defaults to the simulator when its flag is absent. Unset `APPLE_TV` before rebuilding for a simulator. The app embeds its player revision at build time. Keep reports for each revision and device model separate.

To test buffering, provide this Mac’s private LAN IPv4 address on a network reachable by the TV. The temporary server exposes only the generated H.264 and AAC fixture. The short gap should be absorbed without a hold. The four-second gap must produce one hold, followed by both video and clock progress. The long gap counts as a stall in the normal report even when recovery succeeds. This test sets `verifyMotion` on the generated pattern. The app samples a 32 × 18 grid from the displayed image and requires the pixels to stop changing during the long hold and start changing again afterward. The grid stays in memory on the device. Only timing and counts are reported. This check is optional for other FandirPlayer inputs because a still scene can be intentional.

```sh
Scripts/check-buffering.py --apple-tv "$APPLE_TV" --host "$MAC_LAN_IP"
```

The runner uploads each private request to the app’s temporary directory via devicectl. It captures the app’s console in memory and accepts a single encoded result. A transport failure stops the run and preserves completed trials. Do not count it as a player failure. Remove the isolated app after the session to clear any remaining private inputs or caches.

```sh
xcrun devicectl device uninstall app --device "$APPLE_TV" dev.fandir.player.benchmark
```

## Live TV

The runner accepts the MyPTV Stream Lab source array. Use private files with safe display labels. Source IDs must be unique. For example, a single source can be described like this.

```json
[{"id":"news-ts","description":"Example news","kindHint":"mpegTransportStream","isLive":true,"url":"https://example.invalid/news.ts"}]
```

```sh
Scripts/benchmark.py ../MyPTV/Local/stream-lab-sources.json \
  --ids L01-TS L04-TS L07-TS L12-TS L01-HLS L07-HLS --gap 4
```

Set `isLive` to true for live sources so FandirPlayer uses its live pipeline. Omitting it selects the on-demand pipeline. The lab opens each address directly. The TS and HLS variants of a channel are separate inputs. There is no automatic engine fallback. The four-second default gap gives single-connection providers time to release the previous session.

## Emby

Store an authorized key in a private file outside version control, e.g. `.build/emby-key` with mode 600. Use the root of your Emby API and exact titles with their container extension.

```sh
Scripts/benchmark.py --emby https://media.example.org/emby --key-file .build/emby-key \
  --movie 'Example film@mkv' --movie 'Another film@mp4' --rounds 3 --gap 1
```

For each selection, the controller queries the server for exactly one matching original and constructs a static stream URL with its media source ID. It does not ask for transcoding, report watch progress or modify library items. A file's first listed audio codec is metadata and does not guarantee which track a particular engine selected.

The app needs the full playback URL, including credentials. The host writes it to a temporary simulator cache file, which the app removes on read. The runner cleans up after each trial. The URL is excluded from command arguments, results and reports. Third-party player or server logs and simulator caches may still contain sensitive information. Use trusted servers, prefer HTTPS, and do not publish raw diagnostic logs. The benchmark app allows HTTP for provider testing. Reports include channel and film titles, so keep them private where appropriate.

## Compare

Each run prints the path to a JSON Lines file in `.build/benchmark`. Combine complete runs with distinct source IDs or round numbers, the same player revision, tvOS version and observation settings.

```sh
mkdir -p Reports
Scripts/report.py .build/benchmark/RUN1.jsonl .build/benchmark/RUN2.jsonl -o Reports/comparison.html
open Reports/comparison.html
```

On an earlier build, add `--fandir-only` to capture a baseline. To compare it to a new three-engine run, add `--baseline previous.jsonl` to the report command. Each baseline record needs the same input ID, label, format, round, device model, tvOS version and trial settings. Keep the underlying URLs stable. The comparison also checks the initial seek position and whether pixel sampling was enabled. When both builds provide complete version 2 measurements, the resource table groups successful pairs by format and decoder path. It shows median process CPU, sampled peak resident memory and elapsed decoder time per decoded picture. Each trial contributes one value. A short trial includes startup work, and live content can vary between runs. The report can also take `--controls short.jsonl long.jsonl` from the buffering test on the current build.

Use the format filter and expand individual results for timings. A trial starts immediately before creating the player. App launch, Emby lookup and UI setup are excluded. The process is fresh, but network, server and OS caches may be warm. The engine order rotates across inputs and rounds. To continue a run with the same ordering, keep the same input sequence and pass `--first-round 2 --rounds 2` for rounds two and three. If you rerun a contiguous subset, set `--order-offset` to the zero-based start index in the original sequence. The first-attempt table counts each input once and matched timing includes all rounds.

| Signal | Measurement |
| --- | --- |
| First picture | FandirPlayer's displayed pixel buffer, VLC's first positive displayed-picture count, or AVPlayer's first available video output buffer |
| Motion | Second observed picture update using the same probe |
| Clock | First increase in the engine's reported playback time |
| Played | Motion and clock progress before the timeout, then observation without a 1.5-second gap in either signal |
| Stalled | Motion and clock were observed but a gap reached 1.5 seconds, including startup after the first signal |
| Timeout | No confirmation within the startup window |
| Failed | Engine reported a playback error |
| No result | Host watchdog expired or the process exited before saving a result |

The default startup limit is 10 seconds. Observation continues for five seconds after confirmation. Use `--timeout` and `--watch` to change them. Samples are taken roughly every 50 ms. VLC uses 2,000 ms network caching to match the normal Fandir adapter. The time at which its statistics update can lag the actual picture. AVPlayer output buffers can arrive ahead of presentation. Timings are useful for diagnosis but are not frame-accurate screen measurements.

The app requests muted audio on each engine. Tests do not establish audible output, lip sync, visual fidelity, live latency, energy use or endurance. The simulator may use software decoding, and cold-start results on physical hardware can differ. The current FandirPlayer build only includes MPEG-TS and Matroska demuxers. Treat failures on MP4 and HLS as coverage gaps.

## Benchmark Lab 2.0

A signed Release build reports schema 2 telemetry on the same 50 ms observation loop. The app samples resident memory every half second, CPU time for the process and minute checkpoints. The counters include measurement overhead. With FandirPlayer the lab also records decoded video, frames discarded for lateness, stereo sample frames, PCM timestamp gaps, queue size, reconnects and timestamp repairs. The difference between enqueued track endpoints is a scheduling diagnostic. It cannot establish audible lip sync. The output remains muted.

### Reproducible failures and switches

Run after installing the signed benchmark. The server exposes generated clips only. Use a private interface reachable from the TV.

```sh
Scripts/check-buffering.py --apple-tv "$APPLE_TV" --host "$LAN_IP"
Scripts/check-reliability.py --apple-tv "$APPLE_TV" --host "$LAN_IP"
```

The reliability suite requires actual pixel changes, an advancing clock near the end and nonempty PCM. It runs progressive H.264 and HEVC, interlaced H.264, a timestamp jump, a flagged damaged packet, a broken connection and three seconds at 64 KiB/s. It then alternates H.264 and HEVC for 100 channel changes in one process. It waits for the old player to finish stopping. A failed tune is recorded as -1. The first warmup is separate.

### Soak runs

For private suites choose a channel and a movie longer than the observation window. A 30-minute session uses 1800 seconds, a two-hour one uses 7200 seconds. A real motionless scene can register as a gap with `--motion`. Check the clock gap and decoder counters too. The Apple TV stays occupied until each run finishes.

```sh
Scripts/benchmark.py suite.json --apple-tv "$APPLE_TV" --ids channel --fandir-only --motion --watch 1800
Scripts/benchmark.py --apple-tv "$APPLE_TV" --emby "$SERVER" --movie 'Example film@mkv' --fandir-only --motion --watch 7200
Scripts/report.py comparison.jsonl --baseline earlier.jsonl --controls short.jsonl long.jsonl \
    --reliability faults.jsonl switches.jsonl movie.jsonl live.jsonl -o Reports/lab.html
```

A break in the connection to the developer computer may lose a pending trial. The app emits results at the end of each run. Separate reliability rows retain their own revision and timing. Use the same device model and tvOS release as the comparison group. Choose `finite: true` in a suite entry for a finite recording replayed with live buffer settings.

### Verification boundaries

Pull requests exercise the generated clips, native reader, Apple playback tests, local HTTP recovery and the Android adapter build. The separate physical-device suite requires a signed app, the selected Apple TV and a local network. Run the two control scripts before using real URLs. Review all seven validation rows and the 100-switch result. Keep any timeouts in the comparison. Record the signed build revision and use `--baseline` only with matching trial settings. Credentials, viewing history, release signing and physical-device addresses stay outside CI.

Motion trials record the media times at the edges of the longest gap, pictures enqueued and display surface changes during it. A static source can produce many new surfaces with identical pixels. To investigate a stall, compare that interval with the original content and the clock gap. The original classification is retained even for a likely static scene.

For a suspected on-demand freeze, use `--start-at SECONDS --fandir-only --motion` with a movie, starting several seconds before the suspect interval. This tests the real seek path. Only include these results in the separate validation panel. They include the initial open and seek in their startup time.
