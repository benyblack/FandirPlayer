"""Release safety checks that also run on hosts without Apple and Android SDKs."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from Scripts import release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_digest_covers_all_files_and_rejects_external_links(self):
        file = self.root / "SDK/Reader.o"
        file.parent.mkdir()
        file.write_bytes(b"object")
        release.checksum_file(self.root, self.root.rglob("*"), "SHA256SUMS")
        self.assertEqual((self.root / "SHA256SUMS").read_text(),
                         hashlib.sha256(b"object").hexdigest() + "  SDK/Reader.o\n")
        (self.root / "link").symlink_to(file)
        with self.assertRaisesRegex(ValueError, "Unexpected link"):
            release.checksum_file(self.root, self.root.rglob("*"), "sums")

    def test_local_paths_are_rejected(self):
        release.private_path_check(b"/tmp/build/ndk", "manifest")
        for home in (b"/Users/", b"/home/", b"/var/folders/"):
            with self.assertRaisesRegex(ValueError, "Private build path"):
                release.private_path_check(b"prefix=" + home + b"user", "library")

    def test_offline_preparation_rejects_missing_and_corrupt_archive(self):
        scripts = self.root / "Scripts"
        scripts.mkdir()
        recipe = scripts / "ffmpeg.sh"
        shutil.copy(release.ROOT / "Scripts/ffmpeg.sh", recipe)
        version, digest = release.output(self.root, recipe, "--source-info").split()
        archive = self.root / "FFmpeg" / f"ffmpeg-{version}.tar.xz"
        archive.parent.mkdir()
        self.assertEqual(len(digest), 64)
        for missing in (True, False):
            if not missing:
                archive.write_bytes(b"truncated")
            result = subprocess.run([recipe, "--prepare"], cwd=self.root, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((archive.parent / f"ffmpeg-{version}").exists())
            self.assertIn(b"shasum", result.stderr)

    @patch("Scripts.release.run")
    def test_each_target_must_use_the_replacement(self, run):
        products = [self.root / "Relinked/CFandir.xcframework" / name / "libCFandir.a" for name, _ in release.APPLE.values()]
        products.append(self.root / "Relinked/arm64-v8a/libfandir.so")
        for product in products:
            product.parent.mkdir(parents=True)
            product.write_bytes(release.MARKER)
        release.verify_binaries(self.root, True)
        for product in products:
            with self.subTest(target=product.parent.name):
                product.write_bytes(release.ORIGINAL)
                with self.assertRaisesRegex(ValueError, "Unexpected FFmpeg"):
                    release.verify_binaries(self.root, True)
                product.write_bytes(release.MARKER)
