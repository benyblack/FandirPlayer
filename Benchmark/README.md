# FandirPlayer Benchmark Lab

Compare three engines on an Apple Silicon Mac with an installed tvOS simulator runtime. The runner builds a standalone Release app, launches a fresh process for every trial and connects to one URL at a time. It does not change the Fandir app or its engine preferences.

## Setup

Use the [project prerequisites](../README.md), Python 3.9 or newer and TVVLCKit 3.7.4. The build looks for the existing framework under the sibling MyPTV checkout. Set `TVVLCKIT` to an absolute path ending in `TVVLCKit.xcframework` to use a different local copy. The lab links the framework dynamically. Run commands from the repository root.

```sh
Scripts/build-benchmark.sh
Scripts/check-benchmark.py
python3 -m unittest discover -s Tests -p 'test_*.py'
```

The check generates local H.264 and AAC streams, serves them over loopback and checks that every engine can produce moving video and an advancing clock on a supported format. It creates a dedicated simulator and stores its ID under `.build/benchmark/device`. Pass `--device SIMULATOR_UDID` to the benchmark runner to use another tvOS simulator.

## Live TV

The runner accepts the MyPTV Stream Lab source array. Use private files with safe display labels. Source IDs must be unique. For example, a single source can be described like this.

```json
[{"id":"news-ts","description":"Example news","kindHint":"mpegTransportStream","url":"https://example.invalid/news.ts"}]
```

```sh
Scripts/benchmark.py ../MyPTV/Local/stream-lab-sources.json \
  --ids L01-TS L04-TS L07-TS L12-TS L01-HLS L07-HLS --gap 4
```

The lab opens each address directly. The TS and HLS variants of a channel are separate inputs. There is no automatic engine fallback. The four-second default gap gives single-connection providers time to release the previous session.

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
