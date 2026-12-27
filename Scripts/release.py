#!/usr/bin/env python3
"""Build a self-contained FandirPlayer kit and test the actual archive before export."""
import ast
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import zipfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APPLE = {
    "macosx": ("macos-arm64", "macos14.0"),
    "iphoneos": ("ios-arm64", "ios18.0"),
    "iphonesimulator": ("ios-arm64-simulator", "ios18.0-simulator"),
    "appletvos": ("tvos-arm64", "tvos18.0"),
    "appletvsimulator": ("tvos-arm64-simulator", "tvos18.0-simulator"),
}
ORIGINAL = b"Invalid data found when processing input"
MARKER = b"FandirPlayer offline relink verification"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def output(directory, *cmd):
    return subprocess.check_output(cmd, cwd=directory, text=True).strip()


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def checksum_file(base, paths, name):
    lines = []
    for path in sorted(paths):
        require(not path.is_symlink(), f"Unexpected link in release: {path.name}")
        if path.is_file():
            lines.append(f"{sha(path)}  {path.relative_to(base)}\n")
    (base / name).write_text("".join(lines))


def private_path_check(data, label):
    for needle in (b"/Users/", b"/home/", b"/private/var/folders/", b"/var/folders/"):
        require(needle not in data, f"Private build path in {label}")


def run(directory, *cmd, env=None):
    subprocess.run(cmd, cwd=directory, env=env, check=True)


def collect(kit, revision, archive, digest, env):
    vendor = kit / ".build/vendor"
    source = vendor / archive
    require(sha(source) == digest, "FFmpeg source archive mismatch")
    (kit / "FFmpeg").mkdir()
    shutil.copyfile(source, kit / "FFmpeg" / archive)
    ndk = Path(env["ANDROID_NDK_HOME"])
    tools = {
        "xcode": output(kit, "xcodebuild", "-version"),
        "apple_clang": output(kit, "xcrun", "clang", "--version").splitlines()[0],
        "android_ndk": (ndk / "source.properties").read_text().split("Pkg.Revision = ")[1].splitlines()[0],
        "cmake": output(kit, env["CMAKE"], "--version").splitlines()[0],
        "ninja": output(kit, "ninja", "--version"),
    }
    builds = {}
    run(kit, "Scripts/android-aar.sh", ".build/android/libfandir.so", "Android/FandirPlayer.aar", env=env)
    for sdk in [*APPLE, "android"]:
        prefix = vendor / sdk
        target = kit / "Relink" / sdk
        target.mkdir(parents=True)
        if sdk == "android":
            objects = list((kit / ".build/android/CMakeFiles/fandir.dir").rglob("*.c.o"))
            product = kit / "Android/arm64-v8a/libfandir.so"
            product.parent.mkdir()
            shutil.copyfile(kit / ".build/android/libfandir.so", product)
            platform = "arm64-v8a API 26"
        else:
            objects = list(prefix.glob("*.o"))
            product = kit / "Vendor/CFandir.xcframework" / APPLE[sdk][0] / "libCFandir.a"
            platform = output(kit, "xcrun", "--sdk", sdk, "--show-sdk-version")
        suffix = ".c.o" if sdk == "android" else ".o"
        wrappers = ["Audio", "Fields", "Policy", "Reader"]
        if sdk == "android":
            wrappers.append("Bridge")
        require(sorted(p.name for p in objects) == sorted(name + suffix for name in wrappers),
                f"Unexpected wrapper objects for {sdk}")
        for obj in objects:
            shutil.copyfile(obj, target / obj.name)
        config = (prefix / "obj/config.h").read_text()
        args = re.search(r"^#define FFMPEG_CONFIGURATION (.+)$", config, re.M)
        require(args, f"Missing FFmpeg configuration for {sdk}")
        builds[sdk] = {
            "platform": platform,
            "configuration": ast.literal_eval(args[1]),
            "input_archives_sha256": {p.name: sha(p) for p in sorted((prefix / "lib").glob("*.a"))},
            "product": str(product.relative_to(kit)),
            "product_sha256": sha(product),
        }
    manifest = {"revision": revision, "toolchain": tools, "targets": builds,
                "ffmpeg": {"source": archive, "sha256": digest, "patches": [], "license": "LGPL-2.1-or-later"}}
    (kit / "RELEASE.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    for path in [kit / "RELEASE.json", *kit.glob("Relink/*/*.o"), *kit.glob("Vendor/**/*.a"),
                 kit / "Android/arm64-v8a/libfandir.so"]:
        private_path_check(path.read_bytes(), path.name)


def verify_binaries(kit, modified):
    apple = kit / ("Relinked" if modified else "Vendor") / "CFandir.xcframework"
    android = kit / ("Relinked" if modified else "Android") / "arm64-v8a/libfandir.so"
    aar = kit / ("Relinked" if modified else "Android") / "FandirPlayer.aar"
    with zipfile.ZipFile(aar) as bundle:
        require(bundle.read("jni/arm64-v8a/libfandir.so") == android.read_bytes(), "AAR native binary mismatch")
        require(bundle.getinfo("classes.jar").file_size > 0, "Empty Android adapter")
    for sdk in [*APPLE, "android"]:
        path = android if sdk == "android" else apple / APPLE[sdk][0] / "libCFandir.a"
        data = path.read_bytes()
        require((MARKER in data) == modified and (ORIGINAL in data) != modified,
                f"Unexpected FFmpeg implementation in {sdk}")
        if sdk in APPLE:
            # A static archive alone does not establish that it links into a consumer.
            binary = kit / ".build" / f"consumer-{sdk}"
            run(kit, "xcrun", "--sdk", sdk, "clang", "-target", "arm64-apple-" + APPLE[sdk][1],
                "-I" + str(path.parent / "Headers"), "Tests/reader.c", path, "-lz",
                "-framework", "Security", "-framework", "CoreFoundation", "-o", binary)
            if sdk == "macosx":
                run(kit, binary)


def verify_kit(kit, env):
    run(kit, "shasum", "-a", "256", "--quiet", "-c", "SHA256SUMS")
    (kit / ".build").mkdir()
    verify_binaries(kit, False)
    run(kit, "swift", "build", "--target", "FandirPlayer")
    run(kit, "Scripts/ffmpeg.sh", "--prepare")
    source, = (kit / "FFmpeg").glob("ffmpeg-*/libavutil/error.c")
    data = source.read_bytes()
    require(data.count(ORIGINAL) == 1, "Review relink probe for this FFmpeg version")
    source.write_bytes(data.replace(ORIGINAL, MARKER))
    # Fail the test if a relinker silently recompiles the adapter from source.
    for path in (kit / "Sources/CFandir").glob("*.c"):
        path.write_text('#error "Relink must consume the distributed objects"\n')
    run(kit, "Scripts/build-apple.sh", "--relink", env=env)
    run(kit, "Scripts/build-android.sh", "--relink", env=env)
    run(kit, "Scripts/android-aar.sh", "Relinked/arm64-v8a/libfandir.so", "Relinked/FandirPlayer.aar", env=env)
    verify_binaries(kit, True)
    (kit / "Vendor/CFandir.xcframework").rename(kit / "Vendor/CFandir.original.xcframework")
    (kit / "Relinked/CFandir.xcframework").rename(kit / "Vendor/CFandir.xcframework")
    run(kit, "swift", "build", "--scratch-path", ".build/consumer", "--target", "FandirPlayer")
    print("Verified modified FFmpeg in all five Apple slices and Android TV", flush=True)


def main():
    revision = output(ROOT, "git", "rev-parse", "HEAD")
    require(not output(ROOT, "git", "status", "--porcelain"), "Commit changes before building a release")
    name = "FandirPlayer-" + revision[:12]
    sdk = Path(os.environ.get("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
    ndk = Path(os.environ.get("ANDROID_NDK_HOME", sdk / "ndk/29.0.14206865")).resolve(strict=True)
    cmake = os.environ.get("CMAKE", str(sdk / "cmake/3.22.1/bin/cmake"))
    # Use a clean, path-neutral workspace. Only the checksummed source tarball may be reused.
    with tempfile.TemporaryDirectory(prefix="fandir-", dir="/tmp") as tmp:
        stage = Path(tmp)
        (stage / "ndk").symlink_to(ndk)
        env = dict(os.environ, ANDROID_NDK_HOME=str(stage / "ndk"), CMAKE=cmake)
        kit = stage / name
        kit.mkdir()
        tracked = subprocess.check_output(["git", "archive", revision], cwd=ROOT)
        subprocess.run(["tar", "xf", "-"], cwd=kit, input=tracked, check=True)
        version, digest = output(kit, "Scripts/ffmpeg.sh", "--source-info").split()
        archive = f"ffmpeg-{version}.tar.xz"
        cached = ROOT / ".build/vendor" / archive
        if cached.exists():
            (kit / ".build/vendor").mkdir(parents=True)
            shutil.copyfile(cached, kit / ".build/vendor" / archive)
        run(kit, "Scripts/build-apple.sh", env=env)
        run(kit, "Scripts/build-android.sh", env=env)
        collect(kit, revision, archive, digest, env)
        shutil.rmtree(kit / ".build")
        checksum_file(kit, kit.rglob("*"), "SHA256SUMS")
        bundle = stage / f"{name}.tar.gz"
        with tarfile.open(bundle, "w:gz") as tar:
            tar.add(kit, arcname=name)
        # Exercise only the files a recipient actually receives, in a different path.
        shutil.rmtree(kit)
        unpack = stage / "verify"
        unpack.mkdir()
        run(unpack, "tar", "xzf", bundle)
        verify_kit(unpack / name, env)
        checksum_file(stage, [bundle], "SHA256SUMS")
        destination = ROOT / ".build/releases" / revision
        destination.mkdir(parents=True, exist_ok=True)
        for path in (bundle, stage / "SHA256SUMS"):
            shutil.copyfile(path, destination / path.name)
        print(f"Verified release files in {destination}")


if __name__ == "__main__":
    main()
