# Licensing and distribution

## Scope

FandirPlayer's original sources, examples, tests and build scripts are available under the [Apache License 2.0](../LICENSE) (`Apache-2.0`). You may use the player in a commercial application subject to the applicable licenses. The public repository contains no commercial Fandir app code.

[FFmpeg](https://ffmpeg.org/legal.html) is built separately and retains its own terms. The supported configuration reports `LGPL-2.1-or-later`. The current integration calls FFmpeg through its public APIs. Keep new Apache-licensed application code separate from FFmpeg itself. Incorporating code into FFmpeg, changing its configuration or adding external libraries requires a fresh compatibility review.

| Target | How FFmpeg enters the build |
| --- | --- |
| Apple | [The Apple build](../Scripts/build-apple.sh) combines FFmpeg static archives and the C adapter into `libCFandir.a` in each XCFramework slice. |
| Android TV | [CMake](../Android/CMakeLists.txt) links FFmpeg static archives into the shared `libfandir.so`. The outer shared library still incorporates FFmpeg statically. |
| Benchmark Lab | The standalone tvOS app uses the Apple build and also embeds TVVLCKit. Review its dependencies independently. |

## Automated checks

[The build script](../Scripts/ffmpeg.sh) disables GPL, nonfree, version 3 and automatic dependency detection. The version 3 exclusion keeps the project's chosen LGPL 2.1 baseline stable. It is a project policy.

[The checker](../Scripts/check_ffmpeg_license.py) runs after configuration, after installation and before a cached installation is reused. Direct Android CMake builds check the installed archives before building the native library. The [GitHub workflow](../.github/workflows/ffmpeg-license.yml) tests the policy and builds FFmpeg for the six supported SDKs on pushes to `main`, pull requests and manual runs.

The checker requires the approved license in both `obj/config.h` and `configure.log`. It checks disabled flags, including libx264 and libx265, and permits only zlib plus Secure Transport on Apple. It rejects external hardware libraries. It checks the exact set of five expected static archives and compares their embedded license and configuration strings with the generated settings.

To audit existing builds without downloading or rebuilding anything, pass one or more installation directories.

```sh
Scripts/check_ffmpeg_license.py .build/vendor/macosx .build/vendor/android
```

For a fresh checkout, use `Scripts/build-apple.sh` or `Scripts/build-android.sh` first. The check fails if evidence is missing or inconsistent. Inspect the reported SDK's configuration and dependency list. If the cache is stale, move that SDK's entire directory out of `.build/vendor/` and rebuild it. Keep the prior directory until you understand the failure.

The checks inspect FFmpeg metadata. They cannot establish source provenance, inspect every downstream binary, assess patent rights or prove distribution compliance. A prebuilt XCFramework used directly by Swift Package Manager bypasses the build scripts. Verify the origin and license materials of any such artifact separately.

## Library release pipeline

From a clean Git checkout on an Apple Silicon Mac with the [required toolchains](../RELINK.md#prepare-and-edit-ffmpeg), run `Scripts/release.py`. It builds the committed revision in a new temporary directory. A local FFmpeg source archive may be reused after digest verification. Previous source trees, object files, generated frameworks, signing data and local benchmark settings are excluded.

The [release workflow](../.github/workflows/release.yml) runs the Python tests and the same release command. A manual run produces a downloadable Actions artifact without publishing anything. A push of a stable version tag such as `v1.2.3` runs the checks and creates a GitHub Release with the complete tarball and its checksum. Only the publish job has write access. It checks the remote tag and the tarball digest again. It does not replace existing releases. Review the intended revision before tagging.

The package is tested after extraction. The verifier checks the inner checksums, builds the Swift player, links a native test consumer and changes a known diagnostic string in a disposable copy of FFmpeg. It disables recompilation of the adapter sources, relinks both targets from the distributed objects and checks that every library contains the modified diagnostic. The original source and shipped binaries stay unchanged.

Local outputs are under `.build/releases/<full-commit>/`. Distribute the complete kit and its adjacent checksum together. Keep release assets available for the applicable period. The GitHub-generated repository archive and expiring Actions artifacts alone are insufficient for this handoff. See [recipient instructions](../RELINK.md) for unpacking and rebuilding.

## Before distributing binaries

For each release of a library, application or benchmark that incorporates FFmpeg, record the responsible reviewer and complete the following steps.

1. **Identify the shipped components.** Record the release commit, target, toolchain, exact dependency versions, build options and checksums. Inspect the final link inputs and package. Recheck optional frameworks and plugins. Keep private paths, credentials and signing keys out of published materials.
2. **Preserve the Apache terms.** Include [Apache License 2.0](../LICENSE), retain applicable notices, mark modified files when redistributing changes and carry forward applicable attribution from any upstream NOTICE file. Review [third-party notices](../THIRD_PARTY_NOTICES.md) against the release.
3. **Provide the FFmpeg materials.** Give prominent notice of FFmpeg use, include the [LGPL 2.1 text](licenses/LGPL-2.1.txt) and preserve applicable copyright and license notices. Make the exact corresponding FFmpeg source, patches, configuration and build scripts available under the applicable license. Archive these per build. A link to the latest upstream sources alone cannot identify the code in a shipped binary.
4. **Plan for relinking.** Select and document an applicable [LGPL 2.1 section 6](https://opensource.org/license/lgpl-2-1) distribution method. For the static integration, a practical route under section 6(a) is to supply the required library source and the application or wrapper object files and/or source, link inputs and instructions needed to rebuild with a modified FFmpeg. Determine the necessary boundary for each shipped package. Test the procedure from a clean environment. A dynamic alternative under section 6(b) must actually work with an interface-compatible replacement.
5. **Review distribution terms.** Check the app EULA, signing, packaging and store restrictions against the chosen method. Preserve the user's ability to modify the work for personal use and reverse engineer it to debug those modifications as required by section 6. Review codec patent licensing separately for the intended products and markets.
6. **Verify the handoff.** Confirm recipients can obtain the correct materials and reproduce the relink for their version. Keep the package and instructions available for the period required by the distribution method.

The kit covers the player libraries. A commercial app distributor still needs to address the final link, store conditions and any additional app-specific inputs. Use the [FFmpeg licensing checklist](https://ffmpeg.org/legal.html) and the license texts alongside a review of the actual release.
