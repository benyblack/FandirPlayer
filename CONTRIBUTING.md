# Contributing to FandirPlayer

FandirPlayer is a standalone playback library. A contribution should build and be testable without access to a private Fandir installation, IPTV subscription or Emby server.

## Working on a change

1. Read the [project setup](README.md#run-the-demo) and the [licensing guide](docs/licensing.md). Branch from `main` and keep each pull request focused.
2. Keep demuxing, timestamps and portable decoding in `Sources/CFandir`. Keep Apple presentation and playback policy in `Sources/FandirPlayer`. Preserve the Android C interface or document the migration.
3. Add a regression test for behavior changes. For a playback bug, include a synthetic fixture or a reproducible local delivery pattern. State the expected behavior and the observed failure.
4. Describe which targets you tested, any gaps in coverage and any new dependencies. For performance claims, include the device, OS, build, trial counts and failure counts. Separate simulators from hardware.

## Checks

From the repository root, run the dependency-free Python tests with Python 3.9 or newer.

```sh
python3 -m unittest discover -s Tests -p 'test_*.py'
```

On an Apple Silicon Mac with the [build prerequisites](README.md#run-the-demo), run the checks relevant to the change.

| Command | Coverage |
| --- | --- |
| `Scripts/test.sh` | Native reader, generated media, loopback interruptions, Swift and Python tests |
| `Scripts/build-lab.sh` | iOS and tvOS demo builds for devices and simulators |
| `Scripts/build-android.sh` | Android TV native library and reader test executable |
| `Scripts/check-benchmark.py` | Simulator control streams after [Benchmark Lab setup](Benchmark/README.md#setup) |

For FFmpeg changes, review the [license checks](docs/licensing.md#automated-checks) and update the notices, pinned archive and tests together. Explain any proposed change to the dependency policy.

## Privacy and licensing

Keep credentials, media URLs, private titles, signing identities, device identifiers, console logs and benchmark reports out of issues and commits. Use generated fixtures and placeholder URLs. Review `git diff --cached` before submitting. If you discover a credential leak, contact the owner privately and revoke the affected credential.

Submit only work you have the right to contribute. Unless you explicitly state otherwise, intentional contributions are submitted under [Apache License 2.0, section 5](LICENSE). Identify third-party code and retain its original license and notices.
