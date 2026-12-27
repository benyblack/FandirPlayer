"""Release safety checks that also run on hosts without Apple and Android SDKs."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest
import zipfile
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

    def test_release_publication_gate(self):
        # Exercise the actual shell step offline. No credentials or real gh
        # executable are passed to this process.
        workflow = (release.ROOT / ".github/workflows/release.yml").read_text()
        body = textwrap.dedent(workflow.split("  publish:\n", 1)[1].split("run: |\n", 1)[1])
        stub = self.root / "gh"
        stub.write_text("""#!/bin/sh
case "$1" in
    api) echo "$TEST_REMOTE_SHA" ;;
    release) echo "$@" > attempt ;;
    *) exit 99 ;;
esac
""")
        stub.chmod(0o755)
        revision = "a" * 40
        kit = self.root / f"FandirPlayer-{revision[:12]}.tar.gz"
        attempt = self.root / "attempt"
        for tag, remote, tampered, expected in (
                ("v1.2.3", revision, False, True),
                ("v1.2.3", "b" * 40, False, False),
                ("v1.2.3", revision, True, False),
                ("v1.2.3-rc", revision, False, False)):
            with self.subTest(tag=tag, remote=remote, tampered=tampered):
                kit.write_bytes(b"kit")
                release.checksum_file(self.root, [kit], "SHA256SUMS")
                if tampered:
                    kit.write_bytes(b"changed")
                env = dict(PATH=f"{self.root}:/usr/bin:/bin:/sbin", TEST_REMOTE_SHA=remote,
                           GITHUB_REPOSITORY="example/testing", GITHUB_SHA=revision, GITHUB_REF_NAME=tag)
                result = subprocess.run(["/bin/bash", "-c", body], cwd=self.root, env=env, capture_output=True)
                self.assertEqual(result.returncode == 0, expected, result.stderr)
                self.assertEqual(attempt.exists(), expected)
                if expected:
                    self.assertIn(f"release create {tag} {kit.name} SHA256SUMS", attempt.read_text())
                    self.assertIn("--verify-tag", attempt.read_text())
                    attempt.unlink()

    @patch("Scripts.release.run")
    def test_each_target_must_use_the_replacement(self, run):
        products = [self.root / "Relinked/CFandir.xcframework" / name / "libCFandir.a" for name, _ in release.APPLE.values()]
        products.append(self.root / "Relinked/arm64-v8a/libfandir.so")
        for product in products:
            product.parent.mkdir(parents=True)
            product.write_bytes(release.MARKER)
        def write_aar(content):
            with zipfile.ZipFile(self.root / "Relinked/FandirPlayer.aar", "w") as archive:
                archive.writestr("classes.jar", b"adapter")
                archive.writestr("jni/arm64-v8a/libfandir.so", content)
        write_aar(release.ORIGINAL)
        with self.assertRaisesRegex(ValueError, "AAR native binary mismatch"):
            release.verify_binaries(self.root, True)
        write_aar(release.MARKER)
        release.verify_binaries(self.root, True)
        for product in products:
            with self.subTest(target=product.parent.name):
                product.write_bytes(release.ORIGINAL)
                if product == products[-1]:
                    write_aar(release.ORIGINAL)
                with self.assertRaisesRegex(ValueError, "Unexpected FFmpeg"):
                    release.verify_binaries(self.root, True)
                product.write_bytes(release.MARKER)
