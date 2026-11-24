"""Tests for build_backend.py: toolchain selection and verification."""

import hashlib
import io
import os
import tarfile
import tempfile
import unittest
import zipfile

from tests.support import backend

PIN = {
    "version": "go1.26.11",
    "files": {
        "darwin-arm64": {
            "url": "https://go.dev/dl/go1.26.11.darwin-arm64.tar.gz",
            "sha256": "ab",
        },
        "windows-amd64": {
            "url": "https://go.dev/dl/go1.26.11.windows-amd64.zip",
            "sha256": "cd",
        },
    },
}


class VersionTest(unittest.TestCase):
    def test_parse(self):
        self.assertEqual(backend.parse_go_version("go1.26.5"), (1, 26, 5))
        self.assertEqual(backend.parse_go_version("go1.25"), (1, 25, 0))
        self.assertEqual(backend.parse_go_version("go1.27rc1"), (1, 27, 0))
        with self.assertRaises(backend.BuildError):
            backend.parse_go_version("devel +abc")

    def test_ordering_is_numeric(self):
        self.assertGreater(
            backend.parse_go_version("go1.26.11"),
            backend.parse_go_version("go1.26.5"),
        )

    def test_the_shipped_pin_is_well_formed(self):
        pin = backend.load_pin()
        self.assertGreaterEqual(
            backend.parse_go_version(pin["version"]), (1, 25, 0)
        )
        for key, entry in pin["files"].items():
            self.assertRegex(key, r"^[a-z0-9]+-[a-z0-9]+$")
            self.assertRegex(entry["sha256"], r"^[0-9a-f]{64}$")
            self.assertTrue(entry["url"].startswith("https://go.dev/dl/"))
            self.assertIn(pin["version"], entry["url"])


class HostTest(unittest.TestCase):
    def test_target_names(self):
        self.assertEqual(
            backend.host_target("darwin", "arm64"), ("darwin", "arm64")
        )
        self.assertEqual(
            backend.host_target("win32", "AMD64"), ("windows", "amd64")
        )
        self.assertEqual(
            backend.host_target("linux", "aarch64"), ("linux", "arm64")
        )
        self.assertEqual(
            backend.host_target("freebsd14", "x86_64"), ("freebsd", "amd64")
        )


class TagTest(unittest.TestCase):
    def test_tags(self):
        self.assertEqual(backend.wheel_platform_tag("win-amd64"), "win_amd64")
        self.assertEqual(
            backend.wheel_platform_tag("linux-x86_64"), "linux_x86_64"
        )
        self.assertEqual(
            backend.wheel_platform_tag("macosx-10.9-universal2", "arm64"),
            "macosx_10_9_arm64",
        )
        self.assertEqual(
            backend.wheel_platform_tag("macosx-10.9-universal2", "x86_64"),
            "macosx_10_9_x86_64",
        )
        self.assertEqual(
            backend.wheel_platform_tag("macosx-11.0-arm64"), "macosx_11_0_arm64"
        )


class SelectionTest(unittest.TestCase):
    def test_pinned_entry(self):
        self.assertEqual(
            backend.select_pinned(PIN, "darwin", "arm64")["sha256"], "ab"
        )

    def test_no_toolchain_for_the_platform_is_a_clear_error(self):
        with self.assertRaises(backend.BuildError) as raised:
            backend.select_pinned(PIN, "plan9", "mips")
        message = str(raised.exception)
        self.assertIn("plan9/mips", message)
        self.assertIn("darwin-arm64", message)
        self.assertIn("https://go.dev/dl/", message)

    def test_path_go_is_used_when_new_enough(self):
        def unreachable(*args):
            raise AssertionError("fetched")

        go, fetched = backend.find_go(
            PIN,
            "darwin",
            "arm64",
            "/c",
            which=lambda n: "/usr/bin/go",
            version_of=lambda e: (1, 26, 11),
            fetch=unreachable,
        )
        self.assertEqual((go, fetched), ("/usr/bin/go", False))

    def test_old_or_missing_path_go_means_the_pin(self):
        for which, have in (
            (lambda n: "/usr/bin/go", lambda e: (1, 26, 5)),
            (lambda n: None, lambda e: None),
            (lambda n: "/usr/bin/go", lambda e: None),
        ):
            with tempfile.TemporaryDirectory() as cache:
                calls = []
                original = backend.ensure_toolchain
                backend.ensure_toolchain = lambda *args: (
                    calls.append(args) or "/cache/go"
                )
                try:
                    go, fetched = backend.find_go(
                        PIN,
                        "darwin",
                        "arm64",
                        cache,
                        which=which,
                        version_of=have,
                    )
                finally:
                    backend.ensure_toolchain = original
                self.assertEqual((go, fetched), ("/cache/go", True))
                self.assertEqual(len(calls), 1)

    def test_cache_directories(self):
        self.assertEqual(
            backend.cache_directory({}, "darwin", "/Users/a"),
            "/Users/a/Library/Caches/lawspec/pip",
        )
        self.assertEqual(
            backend.cache_directory({"XDG_CACHE_HOME": "/x"}, "linux", "/h"),
            "/x/lawspec/pip",
        )
        self.assertEqual(
            backend.cache_directory({}, "linux", "/h"), "/h/.cache/lawspec/pip"
        )
        self.assertEqual(
            backend.cache_directory({"LAWSPEC_PIP_CACHE": "/c"}, "linux", "/h"),
            "/c",
        )
        self.assertEqual(
            backend.cache_directory(
                {"LOCALAPPDATA": "C:\\L"}, "win32", "C:\\h"
            ),
            os.path.join("C:\\L", "lawspec", "pip"),
        )


def tarball(members):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        for name, data in members:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o755
            archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


class DownloadTest(unittest.TestCase):
    def pin_for(self, data, url="https://go.dev/dl/go.tar.gz", digest=None):
        return {
            "version": "go1.26.11",
            "files": {
                "linux-amd64": {
                    "url": url,
                    "sha256": digest or hashlib.sha256(data).hexdigest(),
                }
            },
        }

    def fetcher(self, data):
        def fetch(url, destination):
            with open(destination, "wb") as handle:
                handle.write(data)

        return fetch

    def test_verifies_unpacks_and_reuses(self):
        data = tarball([("go/bin/go", b"#!go\n")])
        with tempfile.TemporaryDirectory() as cache:
            go = backend.ensure_toolchain(
                self.pin_for(data), "linux", "amd64", cache, self.fetcher(data)
            )
            self.assertTrue(os.path.isfile(go))
            self.assertTrue(go.endswith(os.path.join("go", "bin", "go")))

            def unreachable(*args):
                raise AssertionError("downloaded again")

            self.assertEqual(
                backend.ensure_toolchain(
                    self.pin_for(data), "linux", "amd64", cache, unreachable
                ),
                go,
            )
            self.assertEqual(
                [n for n in os.listdir(cache) if n.startswith(".fetch")], []
            )

    def test_a_wrong_digest_is_refused_and_nothing_is_kept(self):
        data = tarball([("go/bin/go", b"#!go\n")])
        with tempfile.TemporaryDirectory() as cache:
            pin = self.pin_for(data, digest="0" * 64)
            with self.assertRaises(backend.BuildError) as raised:
                backend.ensure_toolchain(
                    pin, "linux", "amd64", cache, self.fetcher(data)
                )
            self.assertIn("refusing", str(raised.exception))
            self.assertEqual(os.listdir(cache), [])

    def test_a_tampered_archive_fails_even_with_a_valid_pin_for_the_original(
        self,
    ):
        original = tarball([("go/bin/go", b"#!go\n")])
        tampered = tarball([("go/bin/go", b"#!evil\n")])
        with tempfile.TemporaryDirectory() as cache:
            with self.assertRaises(backend.BuildError):
                backend.ensure_toolchain(
                    self.pin_for(original),
                    "linux",
                    "amd64",
                    cache,
                    self.fetcher(tampered),
                )

    def test_verify_sha256(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "f")
            with open(path, "wb") as handle:
                handle.write(b"abc")
            backend.verify_sha256(
                path, hashlib.sha256(b"abc").hexdigest().upper()
            )
            with self.assertRaises(backend.BuildError):
                backend.verify_sha256(path, "00")

    def test_archives_cannot_escape(self):
        evil = tarball([("../escape", b"x")])
        with tempfile.TemporaryDirectory() as tmp:
            archive = os.path.join(tmp, "a.tar.gz")
            os.mkdir(os.path.join(tmp, "out"))
            with open(archive, "wb") as handle:
                handle.write(evil)
            with self.assertRaises(backend.BuildError):
                backend.extract(archive, os.path.join(tmp, "out"))
            self.assertFalse(os.path.exists(os.path.join(tmp, "escape")))

    def test_zip_toolchain_for_windows(self):
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            archive.writestr("go/bin/go.exe", b"MZ")
        data = buffer.getvalue()
        pin = {
            "version": "go1.26.11",
            "files": {
                "windows-amd64": {
                    "url": "https://go.dev/dl/go.zip",
                    "sha256": hashlib.sha256(data).hexdigest(),
                }
            },
        }
        with tempfile.TemporaryDirectory() as cache:
            go = backend.ensure_toolchain(
                pin, "windows", "amd64", cache, self.fetcher(data)
            )
            self.assertTrue(go.endswith(os.path.join("go", "bin", "go.exe")))
            self.assertTrue(os.path.isfile(go))


if __name__ == "__main__":
    unittest.main()
