"""Small synthetic builds exercise the license gate without an SDK or network."""
from pathlib import Path
import subprocess
import tempfile
import unittest

from Scripts.check_ffmpeg_license import check

ROOT = Path(__file__).resolve().parents[1]
FLAGS = ("GPL", "GPLV3", "LGPLV3", "NONFREE", "VERSION3", "AUTODETECT", "LIBX264", "LIBX265")
LICENSE = "LGPL version 2.1 or later"
ARGS = "--disable-autodetect --enable-zlib"


class LicenseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.prefix = Path(tmp.name) / "macosx"
        self.header = self.prefix / "obj/config.h"
        self.log = self.prefix / "configure.log"
        self.lib = self.prefix / "lib"
        self.header.parent.mkdir(parents=True)
        self.lib.mkdir()
        self.header.write_text(f'#define FFMPEG_LICENSE "{LICENSE}"\n'
                               f'#define FFMPEG_CONFIGURATION "{ARGS}"\n' +
                               "".join(f"#define CONFIG_{name} 0\n" for name in FLAGS))
        self.log.write_text("External libraries:\nsecuretransport  zlib\n\n"
                            "External libraries providing hardware acceleration:\n\n"
                            f"Libraries:\navcodec\n\nLicense: {LICENSE}\n")
        for library in ("avcodec", "avformat", "avfilter", "avutil", "swresample"):
            (self.lib / f"lib{library}.a").write_bytes(
                f"lib{library} license: {LICENSE}\0{ARGS}\0".encode())

    def test_allowed_builds(self):
        check(self.prefix)
        android = self.prefix.rename(self.prefix.with_name("android"))
        with self.assertRaisesRegex(ValueError, "external libraries"):
            check(android)
        (android / "configure.log").write_text((android / "configure.log").read_text().replace("securetransport", ""))
        check(android)

    def test_missing_duplicate_and_enabled_flags(self):
        original = self.header.read_text()
        for flag in FLAGS:
            line = f"#define CONFIG_{flag} 0\n"
            for replacement in ("", line + line, line.replace(" 0", " 1")):
                with self.subTest(flag=flag, replacement=replacement):
                    self.header.write_text(original.replace(line, replacement))
                    with self.assertRaisesRegex(ValueError, "CONFIG_" + flag):
                        check(self.prefix, configured_only=True)

    def test_disagreeing_license_reports(self):
        for path in (self.header, self.log):
            original = path.read_text()
            for bad in ("GPL version 2 or later", "LGPL version 3 or later", "nonfree and unredistributable"):
                path.write_text(original.replace(LICENSE, bad))
                with self.assertRaisesRegex(ValueError, "must report"):
                    check(self.prefix)
            path.write_text(original)

    def test_disallowed_flag_even_when_report_claims_lgpl(self):
        original = self.header.read_text()
        for option in ("gpl", "nonfree", "libx264", "libx265", "version3", "autodetect"):
            self.header.write_text(original.replace(ARGS, f"{ARGS} --enable-{option}"))
            with self.assertRaisesRegex(ValueError, "disallowed configure"):
                check(self.prefix, configured_only=True)

    def test_unreviewed_external_libraries(self):
        original = self.log.read_text()
        for section in ("External libraries:", "External libraries providing hardware acceleration:"):
            self.log.write_text(original.replace(section, section + "\nunreviewed"))
            with self.assertRaisesRegex(ValueError, "external libraries"):
                check(self.prefix)

    def test_missing_extra_or_stale_archives(self):
        codec = self.lib / "libavcodec.a"
        original = codec.read_bytes()
        codec.unlink()
        check(self.prefix, configured_only=True)
        with self.assertRaisesRegex(ValueError, "static archives"):
            check(self.prefix)
        for data in (b"", original.replace(b"LGPL", b"GPL"), original.replace(b"--enable-zlib", b"--enable-gpl")):
            codec.write_bytes(data)
            with self.assertRaisesRegex(ValueError, "libavcodec.a"):
                check(self.prefix)
        codec.write_bytes(original)
        (self.lib / "libunexpected.a").touch()
        with self.assertRaisesRegex(ValueError, "static archives"):
            check(self.prefix)

    def test_cached_install_is_checked_before_reuse(self):
        # Exercise the actual shell entry point without touching the developer's cache.
        root = self.prefix.parent
        scripts = root / "Scripts"
        scripts.mkdir()
        for name in ("ffmpeg.sh", "check_ffmpeg_license.py"):
            (scripts / name).symlink_to(ROOT / "Scripts" / name)
        vendor = root / ".build/vendor"
        vendor.mkdir(parents=True)
        version = next(line.split("=")[1] for line in (scripts / "ffmpeg.sh").read_text().splitlines()
                       if line.startswith("version="))
        source = vendor / f"ffmpeg-{version}"
        source.mkdir()
        (source / "configure").symlink_to("/usr/bin/false")
        (self.prefix / "complete").touch()
        self.header.write_text(self.header.read_text().replace("CONFIG_GPL 0", "CONFIG_GPL 1"))
        self.prefix.rename(vendor / "macosx")
        result = subprocess.run([scripts / "ffmpeg.sh", "macosx"], text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CONFIG_GPL must be disabled", result.stderr)
