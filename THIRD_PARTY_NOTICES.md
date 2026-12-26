# Third-party notices

The [Apache License 2.0](LICENSE) covers the original FandirPlayer code. External components retain their own licenses. This inventory describes the source repository and its player builds. A distributor must assemble notices and materials for the actual binaries it ships.

## FFmpeg 8.1.4

FandirPlayer uses libraries from the [FFmpeg project](https://ffmpeg.org/), copyright the FFmpeg developers and individual contributors. The current build selects **GNU Lesser General Public License version 2.1 or later** (`LGPL-2.1-or-later`).

- [License text](docs/licenses/LGPL-2.1.txt) copied from the upstream release.
- [Upstream source archive](https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz). The [build script](Scripts/ffmpeg.sh) pins the archive digest and specifies the configuration.
- The linked libraries are `libavcodec`, `libavfilter`, `libavformat`, `libavutil` and `libswresample`. The project currently applies no FFmpeg source patches.
- The upstream archive includes `LICENSE.md`, `COPYING.LGPLv2.1`, contributor credits and per-file notices. Preserve applicable notices when redistributing source or binaries.

A source checkout downloads FFmpeg separately. Each [release kit](RELINK.md) includes the exact source archive alongside the libraries and relinking materials. See the [distribution checklist](docs/licensing.md#before-distributing-binaries) for source and relinking materials.

## Platform libraries

The current builds link the platform's [zlib](https://zlib.net/zlib_license.html), copyright Jean-loup Gailly and Mark Adler. Apple builds also use system frameworks including Secure Transport, VideoToolbox and AVFoundation. These dependencies come from the target platform. Review any separately bundled replacement under its own terms.

## Benchmark and fixture tools

- The optional tvOS Benchmark Lab uses [TVVLCKit](https://code.videolan.org/videolan/VLCKit) 3.7.4 from a local installation. Its package includes the LGPL 2.1 license text. The benchmark app embeds the framework separately. Check the exact package, plugins and bundled dependencies before distributing that app. FandirPlayer's library target does not link TVVLCKit.
- [Fixture generation](Scripts/fixtures.sh) uses the developer's separately installed FFmpeg executable with libx264 and libx265. Those encoders and the host executable are excluded from the player builds. The test scripts also use the host's ffprobe.
