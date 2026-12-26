#!/usr/bin/env python3
"""Check FFmpeg's generated settings and static archives before linking."""
import argparse
import ast
from pathlib import Path
import re
import shlex
import sys

LICENSE = "LGPL version 2.1 or later"
ARCHIVES = {"libavcodec", "libavfilter", "libavformat", "libavutil", "libswresample"}
APPLE = {"macosx", "iphoneos", "iphonesimulator", "appletvos", "appletvsimulator"}
DISABLED = ("GPL", "GPLV3", "LGPLV3", "NONFREE", "VERSION3", "AUTODETECT",
            "LIBX264", "LIBX265")


def single(pattern, text, label):
    values = re.findall(pattern, text, re.MULTILINE)
    if len(values) != 1:
        raise ValueError(f"expected exactly one {label}")
    return values[0]


def check(prefix, configured_only=False):
    sdk = prefix.name
    if sdk not in APPLE | {"android"}:
        raise ValueError(f"unknown SDK {sdk}")
    header = (prefix / "obj/config.h").read_text()
    log = (prefix / "configure.log").read_text()

    def macro(name):
        return single(r"^#define[ \t]+" + name + r"[ \t]+(.*)$", header, name).strip()

    if macro("FFMPEG_LICENSE") != f'"{LICENSE}"' or single(
            r"^License: (.*)$", log, "license summary") != LICENSE:
        raise ValueError(f"FFmpeg must report {LICENSE} in config.h and configure.log")
    for flag in DISABLED:
        if macro("CONFIG_" + flag) != "0":
            raise ValueError(f"CONFIG_{flag} must be disabled")

    # The configure summary also exposes dependencies that have no LIB prefix.
    external = single(r"^External libraries:\n([\s\S]*?)^External libraries providing hardware acceleration:",
                      log, "external library list")
    hardware = single(r"^External libraries providing hardware acceleration:\n([\s\S]*?)^Libraries:",
                      log, "hardware library list")
    allowed = {"zlib", "securetransport"} if sdk in APPLE else {"zlib"}
    if set(external.split()) != allowed or hardware.strip():
        raise ValueError(f"unexpected external libraries for {sdk}, expected {sorted(allowed)}")

    args = ast.literal_eval(macro("FFMPEG_CONFIGURATION"))
    if not isinstance(args, str) or "--disable-autodetect" not in shlex.split(args):
        raise ValueError("missing explicit --disable-autodetect")
    for option in shlex.split(args):
        if option.partition("=")[0] in {"--enable-gpl", "--enable-nonfree", "--enable-version3",
                                        "--enable-libx264", "--enable-libx265", "--enable-autodetect"}:
            raise ValueError(f"disallowed configure option {option}")
    if configured_only:
        return

    # Apple packages every .a in this directory. Refuse extra or stale libraries.
    libraries = {path.stem: path for path in (prefix / "lib").glob("*.a")}
    if set(libraries) != ARCHIVES:
        raise ValueError(f"missing or unexpected static archives: {sorted(set(libraries) ^ ARCHIVES)}")
    for name, path in libraries.items():
        data = path.read_bytes()
        labels = re.findall(rb"lib[a-z0-9]+ license: [^\0]{1,128}\0", data)
        if labels != [f"{name} license: {LICENSE}\0".encode()]:
            raise ValueError(f"{path.name} has missing or inconsistent license metadata")
        if args.encode() + b"\0" not in data:
            raise ValueError(f"{path.name} does not match the recorded configuration")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--configured-only", action="store_true", help="Before make, check generated settings only")
    parser.add_argument("prefix", nargs="+", type=Path, help="Build directories such as .build/vendor/macosx")
    args = parser.parse_args()
    for prefix in args.prefix:
        try:
            check(prefix, args.configured_only)
        except (OSError, ValueError, SyntaxError) as error:
            sys.exit(f"FFmpeg license check failed for {prefix.name}: {error}")
        scope = "configuration" if args.configured_only else "configuration and archives"
        print(f"FFmpeg {prefix.name} {scope} passed ({LICENSE})")


if __name__ == "__main__":
    main()
