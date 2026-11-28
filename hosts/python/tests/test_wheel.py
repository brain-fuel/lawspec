"""Tests for tools/package-wheel.py."""

import base64
import hashlib
import os
import stat
import struct
import tarfile
import tempfile
import unittest
import zipfile

from tests.support import ROOT, tool


def write_macho(path, minos, machine=0x0100000C):
    """Writes a minimal Mach-O header with an LC_BUILD_VERSION command."""
    command = struct.pack("<IIIIII", 0x32, 24, 1, minos, 0, 0)
    header = struct.pack(
        "<IiiIIIII", 0xFEEDFACF, machine, 0, 2, 1, len(command), 0, 0
    )
    with open(path, "wb") as handle:
        handle.write(header + command + b"\0" * 64)


class TagTest(unittest.TestCase):
    """Platform tags and the checks on the executable's format."""

    def test_fixed_platforms(self):
        """Windows and Linux targets get fixed tags: `win_*`, plus `manylinux`
        and `musllinux` pairs.
        ref:REQ-python-host
        """
        self.assertEqual(tool.platform_tags("windows-x64"), ["win_amd64"])
        self.assertEqual(tool.platform_tags("windows-arm64"), ["win_arm64"])
        self.assertEqual(
            tool.platform_tags("linux-x64"),
            ["manylinux_2_17_x86_64", "musllinux_1_1_x86_64"],
        )
        self.assertEqual(
            tool.platform_tags("linux-arm64"),
            ["manylinux_2_17_aarch64", "musllinux_1_1_aarch64"],
        )

    def test_macos_floor_without_binaries(self):
        """Without binaries, macOS gets the lowest tags: 11.0 on arm64 and 10.15
        on x86-64.
        ref:REQ-python-host
        """
        self.assertEqual(
            tool.platform_tags("darwin-arm64"), ["macosx_11_0_arm64"]
        )
        self.assertEqual(
            tool.platform_tags("darwin-x64"), ["macosx_10_15_x86_64"]
        )

    def test_macos_minimum_comes_from_load_commands(self):
        """The macOS tag comes from the binaries' minimum OS version, rounded up
        to a whole version pip knows. With several binaries the highest one
        wins.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            old = os.path.join(tmp, "old")
            new = os.path.join(tmp, "new")
            write_macho(old, 11 << 16)
            write_macho(new, (14 << 16) | (4 << 8))
            self.assertEqual(tool.macho_minimum_os(old), (11, 0))
            self.assertEqual(
                tool.platform_tags("darwin-arm64", [old]), ["macosx_11_0_arm64"]
            )
            # 14.4 is not a tag pip knows; the next whole version is honest.
            self.assertEqual(
                tool.platform_tags("darwin-arm64", [new]), ["macosx_15_0_arm64"]
            )
            self.assertEqual(
                tool.platform_tags("darwin-arm64", [old, new]),
                ["macosx_15_0_arm64"],
            )

    def test_macos_x64_keeps_ten_fifteen_floor(self):
        """An x86-64 binary with an older minimum still gets the `macosx_10_15`
        tag.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            binary = os.path.join(tmp, "b")
            write_macho(binary, (10 << 16) | (13 << 8), 0x01000007)
            self.assertEqual(
                tool.platform_tags("darwin-x64", [binary]),
                ["macosx_10_15_x86_64"],
            )

    def test_unknown_platform(self):
        """An unknown platform raises `PackageError`.
        ref:REQ-python-host
        """
        with self.assertRaises(tool.PackageError):
            tool.platform_tags("plan9-mips")

    def test_executable_format_is_checked(self):
        """`check_executable` accepts a Mach-O binary for the matching macOS
        target and rejects it for the other architecture and for Linux.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            binary = os.path.join(tmp, "b")
            write_macho(binary, 11 << 16)
            tool.check_executable("darwin-arm64", binary)
            with self.assertRaises(tool.PackageError):
                tool.check_executable("darwin-x64", binary)
            with self.assertRaises(tool.PackageError):
                tool.check_executable("linux-arm64", binary)

    def test_wheel_file_name_joins_compound_tags(self):
        """The wheel file name joins several platform tags with dots.
        ref:REQ-python-host
        """
        self.assertEqual(
            tool.wheel_filename(
                "1.2.3", ["manylinux_2_17_x86_64", "musllinux_1_1_x86_64"]
            ),
            "lawspec-1.2.3-py3-none-manylinux_2_17_x86_64."
            "musllinux_1_1_x86_64.whl",
        )


class EpochTest(unittest.TestCase):
    """The timestamp used for the files in a build."""

    def test_source_date_epoch(self):
        """`SOURCE_DATE_EPOCH` is used as the epoch when it is set.
        ref:REQ-python-host
        """
        self.assertEqual(
            tool.source_epoch({"SOURCE_DATE_EPOCH": "1700000000"}), 1700000000
        )

    def test_rejects_a_non_integer(self):
        """A `SOURCE_DATE_EPOCH` that is not an integer raises `PackageError`.
        ref:REQ-python-host
        """
        with self.assertRaises(tool.PackageError):
            tool.source_epoch({"SOURCE_DATE_EPOCH": "yesterday"})

    def test_outside_a_checkout_it_is_1980(self):
        """With no variable and no git checkout, the epoch is the 1980 default.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(tool.source_epoch({}, tmp), tool.DEFAULT_EPOCH)


class WheelTest(unittest.TestCase):
    """Building a wheel from a fake binary and a fake Canon bundle."""

    def setUp(self):
        """Creates a temporary directory holding a fake executable and a fake
        Canon bundle with mixed file permissions.
        """
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.binary = os.path.join(self.tmp.name, "lawspec-native")
        with open(self.binary, "wb") as handle:
            handle.write(b"#!fake\n" * 100)
        os.chmod(self.binary, 0o755)
        self.canon = os.path.join(self.tmp.name, "canon")
        os.makedirs(os.path.join(self.canon, "presets"))
        for name, mode in (
            ("canon", 0o755),
            ("canon.json", 0o644),
            ("presets/a.json", 0o600),
        ):
            path = os.path.join(self.canon, name)
            with open(path, "w") as handle:
                handle.write(name)
            os.chmod(path, mode)

    def build(self, out, **extra):
        """Builds a wheel into `out` with test defaults that `extra` can
        override.
        """
        arguments = dict(
            version="1.2.3",
            out=out,
            binary=self.binary,
            tags=["win_amd64"],
            windows=False,
            epoch=1700000000,
        )
        arguments.update(extra)
        return tool.build_wheel(**arguments)

    def test_contents_and_metadata(self):
        """The wheel has the launcher, executable, Canon files and licence, with
        sorted names and `RECORD` last. Its metadata, wheel file and entry
        points are as expected.
        ref:REQ-python-host
        """
        path = self.build(os.path.join(self.tmp.name, "o"), canon=self.canon)
        with zipfile.ZipFile(path) as wheel:
            names = wheel.namelist()
            self.assertEqual(names[-1], "lawspec-1.2.3.dist-info/RECORD")
            self.assertEqual(names[:-1], sorted(names[:-1]))
            for needed in (
                "lawspec/__main__.py",
                "lawspec/_launcher.py",
                "lawspec/_native/lawspec",
                "lawspec/_native/canon/canon",
                "lawspec/_native/canon/presets/a.json",
                "lawspec-1.2.3.dist-info/LICENSE",
            ):
                self.assertIn(needed, names)
            metadata = wheel.read("lawspec-1.2.3.dist-info/METADATA").decode()
            self.assertIn("Name: lawspec\nVersion: 1.2.3\n", metadata)
            self.assertIn("Requires-Python: >=3.9", metadata)
            wheel_file = wheel.read("lawspec-1.2.3.dist-info/WHEEL").decode()
            self.assertIn("Root-Is-Purelib: false\n", wheel_file)
            self.assertIn("Tag: py3-none-win_amd64\n", wheel_file)
            self.assertEqual(
                wheel.read("lawspec-1.2.3.dist-info/entry_points.txt").decode(),
                "[console_scripts]\nlawspec = lawspec._launcher:main\n",
            )

    def test_resources_take_only_what_learn_serves(self):
        """Of the npm package, only the compressed core, the JS glue and the
        `learn` tree go into the wheel's resources.
        ref:REQ-python-host
        """
        npm = os.path.join(self.tmp.name, "npm")
        os.makedirs(os.path.join(npm, "learn", "sub"))
        for name in (
            "core.wasm",
            "core.wasm.gz",
            "core_jsffi.js",
            "package.json",
            "learn/a.html",
            "learn/sub/b.js",
        ):
            with open(os.path.join(npm, name), "w") as handle:
                handle.write(name)
        path = self.build(os.path.join(self.tmp.name, "o"), resources=npm)
        with zipfile.ZipFile(path) as wheel:
            names = {n for n in wheel.namelist() if "_native/resources" in n}
        self.assertEqual(
            names,
            {
                "lawspec/_native/resources/" + n
                for n in (
                    "core.wasm.gz",
                    "core_jsffi.js",
                    "learn/a.html",
                    "learn/sub/b.js",
                )
            },
        )

    def test_resources_must_be_built(self):
        """A resources directory that has not been built raises `PackageError`.
        ref:REQ-python-host
        """
        with self.assertRaises(tool.PackageError):
            self.build(
                os.path.join(self.tmp.name, "o"), resources=self.tmp.name
            )

    def test_one_tag_line_per_compound_tag(self):
        """The `WHEEL` file has one `Tag:` line for each tag.
        ref:REQ-python-host
        """
        path = self.build(
            os.path.join(self.tmp.name, "o"),
            tags=["manylinux_2_17_x86_64", "musllinux_1_1_x86_64"],
        )
        with zipfile.ZipFile(path) as wheel:
            text = wheel.read("lawspec-1.2.3.dist-info/WHEEL").decode()
        self.assertIn("Tag: py3-none-manylinux_2_17_x86_64\n", text)
        self.assertIn("Tag: py3-none-musllinux_1_1_x86_64\n", text)

    def test_windows_names_the_executable_exe(self):
        """For Windows the executable is stored as `lawspec.exe`.
        ref:REQ-python-host
        """
        path = self.build(os.path.join(self.tmp.name, "o"), windows=True)
        with zipfile.ZipFile(path) as wheel:
            self.assertIn("lawspec/_native/lawspec.exe", wheel.namelist())

    def test_record_is_correct(self):
        """`RECORD` lists every file, with the right SHA-256 and size, and empty
        values for itself.
        ref:REQ-python-host
        """
        path = self.build(os.path.join(self.tmp.name, "o"), canon=self.canon)
        with zipfile.ZipFile(path) as wheel:
            record = wheel.read("lawspec-1.2.3.dist-info/RECORD").decode()
            rows = [line.split(",") for line in record.splitlines()]
            self.assertEqual(
                sorted(r[0] for r in rows), sorted(wheel.namelist())
            )
            for name, digest, size in rows:
                if name.endswith("/RECORD"):
                    self.assertEqual((digest, size), ("", ""))
                    continue
                data = wheel.read(name)
                expected = (
                    base64.urlsafe_b64encode(hashlib.sha256(data).digest())
                    .rstrip(b"=")
                    .decode()
                )
                self.assertEqual(digest, "sha256=" + expected, name)
                self.assertEqual(int(size), len(data), name)

    def test_permissions_and_timestamps_are_fixed(self):
        """Every file has mode 0755 if it is an executable and 0644 if not, and
        the timestamp from the epoch.
        ref:REQ-python-host
        """
        path = self.build(os.path.join(self.tmp.name, "o"), canon=self.canon)
        with zipfile.ZipFile(path) as wheel:
            for info in wheel.infolist():
                mode = stat.S_IMODE(info.external_attr >> 16)
                executable = info.filename in (
                    "lawspec/_native/lawspec",
                    "lawspec/_native/canon/canon",
                )
                self.assertEqual(
                    mode, 0o755 if executable else 0o644, info.filename
                )
                self.assertEqual(info.date_time, (2023, 11, 14, 22, 13, 20))

    def test_two_builds_are_byte_identical(self):
        """Two builds with the same inputs give identical bytes.
        ref:REQ-python-host
        """
        first = self.build(os.path.join(self.tmp.name, "a"), canon=self.canon)
        second = self.build(os.path.join(self.tmp.name, "b"), canon=self.canon)
        with open(first, "rb") as one, open(second, "rb") as two:
            self.assertEqual(one.read(), two.read())

    def test_epoch_changes_the_bytes(self):
        """A different epoch gives a different wheel.
        ref:REQ-python-host
        """
        first = self.build(os.path.join(self.tmp.name, "a"))
        second = self.build(os.path.join(self.tmp.name, "b"), epoch=1700000002)
        with open(first, "rb") as one, open(second, "rb") as two:
            self.assertNotEqual(one.read(), two.read())

    def test_bad_version(self):
        """A version that is not `major.minor.patch` raises `PackageError`.
        ref:REQ-python-host
        """
        for version in ("1.2", "v1.2.3", "1.2.3-rc1", ""):
            with self.assertRaises(tool.PackageError):
                self.build(os.path.join(self.tmp.name, "o"), version=version)


class SdistTest(unittest.TestCase):
    """Building the source distribution."""

    def build(self, out):
        """Builds a source distribution for version 9.8.7 into `out`."""
        return tool.build_sdist("9.8.7", out, epoch=1700000000)

    def test_contents(self):
        """The source tarball is named for the version, has sorted names and the
        needed files, carries the version in `pyproject.toml`, and has fixed
        owner and timestamp.
        ref:REQ-python-host
        """
        with tempfile.TemporaryDirectory() as tmp:
            path = self.build(tmp)
            self.assertEqual(os.path.basename(path), "lawspec-9.8.7.tar.gz")
            with tarfile.open(path) as archive:
                names = archive.getnames()
                self.assertEqual(names, sorted(names))
                root = "lawspec-9.8.7/"
                for needed in (
                    "PKG-INFO",
                    "pyproject.toml",
                    "build_backend.py",
                    "package-wheel.py",
                    "go-toolchain.json",
                    "src/lawspec/_launcher.py",
                    "src/lawspec/__main__.py",
                    "LICENSE",
                ):
                    self.assertIn(root + needed, names)
                pyproject = (
                    archive.extractfile(root + "pyproject.toml").read().decode()
                )
                self.assertIn('\nversion = "9.8.7"\n', pyproject)
                for member in archive.getmembers():
                    self.assertEqual(
                        (member.uid, member.gid, member.mtime),
                        (0, 0, 1700000000),
                    )

    def test_two_builds_are_byte_identical(self):
        """Two source builds give identical bytes.
        ref:REQ-python-host
        """
        with (
            tempfile.TemporaryDirectory() as one,
            tempfile.TemporaryDirectory() as two,
        ):
            with (
                open(self.build(one), "rb") as a,
                open(self.build(two), "rb") as b,
            ):
                self.assertEqual(a.read(), b.read())


class ProjectTest(unittest.TestCase):
    """The checked-in `pyproject.toml` against the packaging tool."""

    def test_pyproject_matches_the_tool(self):
        """`pyproject.toml` has the same Python requirement, summary and
        classifiers as the tool, and the `lawspec` console script.
        ref:REQ-python-host
        """
        with open(os.path.join(ROOT, "hosts", "python", "pyproject.toml")) as f:
            text = f.read()
        self.assertIn('requires-python = "%s"' % tool.REQUIRES_PYTHON, text)
        self.assertIn('description = "%s"' % tool.SUMMARY, text)
        for classifier in tool.CLASSIFIERS:
            self.assertIn('"%s"' % classifier, text)
        self.assertIn('lawspec = "lawspec._launcher:main"', text)


if __name__ == "__main__":
    unittest.main()
