#!/usr/bin/env python3
"""Writes LawSpec's pip packages: platform wheels and the source distribution.

Run it with `python3 -I`, using the standard library only:

  python3 -I tools/package-wheel.py --platform <platform> --binary <path> \
      [--canon <dir>] [--resources <npm dir>] --version <v> --out <dir>
  python3 -I tools/package-wheel.py --sdist --version <v> --out <dir>

Platforms: darwin-arm64, darwin-x64, linux-arm64, linux-x64, windows-x64,
windows-arm64. The binary is `lawspec-native` (the first four) or the Go host
`lawspec.exe` (Windows); `--canon` is the native Canon bundle directory
(`canon`, `canon.json`, `presets/`) and `--resources` the built npm package
directory (npm/), of which the wheel carries what `lawspec learn` serves:
`learn/`, `core.wasm.gz` and `core_jsffi.js`. It leaves out `core.wasm`, which
the executable never serves and the archive makes redundant (17 MB of a wheel
PyPI caps at 100 MiB); `lawspec learn` serves the archive as it is when there
is no `core.wasm` beside it.

The output is deterministic: entries are sorted, timestamps come from
SOURCE_DATE_EPOCH (or the commit time, or 1980-01-01 outside a checkout), and
permissions are fixed (0755 for executables, 0644 otherwise). The wheel's
macOS tag is the binaries' real minimum macOS version, from their Mach-O load
commands, never lower than the platform's floor.

The in-tree build backend (hosts/python/build_backend.py) imports this file to
write the wheel it builds from the sdist.
"""

import argparse
import base64
import gzip
import hashlib
import io
import os
import re
import stat
import struct
import subprocess
import sys
import tarfile
import time
import zipfile

NAME = "lawspec"
SUMMARY = "Portable executable laws"
HOMEPAGE = "https://github.com/brain-fuel/lawspec"
LICENSE_NAME = "MIT"
REQUIRES_PYTHON = ">=3.9"
CLASSIFIERS = (
    "Programming Language :: Python :: 3",
    "License :: OSI Approved :: MIT License",
    "Topic :: Software Development :: Compilers",
)
ENTRY_POINTS = "[console_scripts]\nlawspec = lawspec._launcher:main\n"
DEFAULT_EPOCH = 315532800  # 1980-01-01, the earliest zip timestamp.
NATIVE = "lawspec/_native"

# platform -> (executable format, architecture, platform tags, macOS floor).
PLATFORMS = {
    "darwin-arm64": ("macho", "arm64", ("macosx_{}_{}_arm64",), (11, 0)),
    "darwin-x64": ("macho", "x64", ("macosx_{}_{}_x86_64",), (10, 15)),
    "linux-arm64": (
        "elf",
        "arm64",
        ("manylinux_2_17_aarch64", "musllinux_1_1_aarch64"),
        None,
    ),
    "linux-x64": (
        "elf",
        "x64",
        ("manylinux_2_17_x86_64", "musllinux_1_1_x86_64"),
        None,
    ),
    "windows-x64": ("pe", "x64", ("win_amd64",), None),
    "windows-arm64": ("pe", "arm64", ("win_arm64",), None),
}
MACHINE = {  # (format, architecture) -> the code the file header holds.
    ("macho", "arm64"): 0x0100000C,
    ("macho", "x64"): 0x01000007,
    ("elf", "arm64"): 183,
    ("elf", "x64"): 62,
    ("pe", "arm64"): 0xAA64,
    ("pe", "x64"): 0x8664,
}


class PackageError(Exception):
    """The inputs cannot make the package asked for."""


def here():
    """Returns the directory of this file."""
    return os.path.dirname(os.path.abspath(__file__))


def python_package_dir():
    """Returns the directory holding pyproject.toml and src/.

    This is the sdist root when this file sits in one, else hosts/python.
    """
    if os.path.isfile(os.path.join(here(), "pyproject.toml")):
        return here()
    return os.path.join(os.path.dirname(here()), "hosts", "python")


def first_file(*candidates):
    """Returns the first candidate that is a file."""
    for candidate in candidates:
        if os.path.isfile(candidate):
            return candidate
    raise PackageError("none of these exists: " + ", ".join(candidates))


def source_epoch(environ=None, directory=None):
    """Returns the timestamp every entry gets.

    Args:
      environ: The environment; the process's by default.
      directory: Where to ask git for the commit time; this file's directory.

    Returns:
      SOURCE_DATE_EPOCH, else the HEAD commit time, else 1980-01-01.
    """
    environ = os.environ if environ is None else environ
    value = environ.get("SOURCE_DATE_EPOCH")
    if value:
        if not value.isdigit():
            raise PackageError("SOURCE_DATE_EPOCH is not an integer: " + value)
        return max(int(value), DEFAULT_EPOCH)
    try:
        out = subprocess.run(
            ["git", "log", "-1", "--format=%ct"],
            cwd=directory or here(),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        return max(int(out.stdout.decode().strip()), DEFAULT_EPOCH)
    except (OSError, subprocess.CalledProcessError, ValueError):
        return DEFAULT_EPOCH


# ---- executable formats -------------------------------------------------


def _read(path, count):
    with open(path, "rb") as handle:
        return handle.read(count)


def machine_of(path):
    """Returns (format, machine code) of an executable, or None."""
    head = _read(path, 4096)
    if head[:4] == b"\xcf\xfa\xed\xfe":
        return "macho", struct.unpack_from("<I", head, 4)[0]
    if head[:4] == b"\x7fELF":
        return "elf", struct.unpack_from("<H", head, 18)[0]
    if head[:2] == b"MZ":
        offset = struct.unpack_from("<I", head, 0x3C)[0]
        with open(path, "rb") as handle:
            handle.seek(offset)
            pe = handle.read(6)
        if pe[:4] == b"PE\0\0":
            return "pe", struct.unpack_from("<H", pe, 4)[0]
    return None


def check_executable(platform, path):
    """Fails unless the file is an executable for the platform."""
    kind, arch = PLATFORMS[platform][:2]
    found = machine_of(path)
    if found != (kind, MACHINE[(kind, arch)]):
        raise PackageError(
            "%s is not a %s %s executable for %s (found %s)"
            % (path, kind, arch, platform, found)
        )


def macho_minimum_os(path):
    """Returns the (major, minor) macOS a thin 64-bit Mach-O needs, or None.

    Reads LC_BUILD_VERSION (0x32) and LC_VERSION_MIN_MACOSX (0x24).
    """
    with open(path, "rb") as handle:
        head = handle.read(32)
        if head[:4] != b"\xcf\xfa\xed\xfe":
            return None
        ncmds, size = struct.unpack_from("<II", head, 16)
        commands = handle.read(size)
    offset = 0
    for _ in range(ncmds):
        cmd, length = struct.unpack_from("<II", commands, offset)
        value = None
        if cmd == 0x32:  # platform, minos, sdk, ntools
            platform, value = struct.unpack_from("<II", commands, offset + 8)
            if platform != 1:  # macOS
                value = None
        elif cmd == 0x24:
            value = struct.unpack_from("<I", commands, offset + 8)[0]
        if value is not None:
            return value >> 16, (value >> 8) & 0xFF
        offset += length
    return None


def platform_tags(platform, binaries=(), override=None):
    """Returns the wheel platform tags for a platform.

    Args:
      platform: One of PLATFORMS.
      binaries: The Mach-O files whose minimum macOS the tag must cover.
      override: A (major, minor) macOS minimum to use instead of the files'.

    Returns:
      A list of tags (two on Linux: glibc and musl).
    """
    if platform not in PLATFORMS:
        raise PackageError(
            "unknown platform %s (one of %s)"
            % (platform, ", ".join(sorted(PLATFORMS)))
        )
    tags, floor = PLATFORMS[platform][2:]
    if floor is None:
        return list(tags)
    wanted = [floor]
    if override:
        wanted.append(override)
    else:
        wanted += [m for m in map(macho_minimum_os, binaries) if m]
    major, minor = max(wanted)
    if major >= 11:
        # Tags for macOS 11 and later carry no minor version, so a binary that
        # needs 15.4 is tagged for 16.0 rather than claiming 15.0.
        if minor:
            major += 1
        minor = 0
    return [tags[0].format(major, minor)]


# ---- the zip ------------------------------------------------------------


def _digest(path):
    sha = hashlib.sha256()
    size = 0
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            sha.update(chunk)
            size += len(chunk)
    return sha.digest(), size


def record_entry(name, digest, size):
    """Returns one RECORD line."""
    encoded = base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
    return "%s,sha256=%s,%d" % (name, encoded, size)


def _walk(directory, prefix):
    """Yields (archive name, path, executable) for each file, sorted."""
    for root, dirs, files in os.walk(directory):
        dirs[:] = sorted(d for d in dirs if d != "__pycache__")
        for name in sorted(files):
            path = os.path.join(root, name)
            relative = os.path.relpath(path, directory).replace(os.sep, "/")
            executable = bool(os.stat(path).st_mode & stat.S_IXUSR)
            yield prefix + "/" + relative, path, executable


RESOURCE_FILES = ("core.wasm.gz", "core_jsffi.js")


def _resources(directory):
    """Yields the package resources of an npm package directory.

    What `lawspec learn` serves: learn/, the gzipped compiler and the glue.
    core.wasm is not among them: the executable only compares the archive with
    it when it is there, and serves the archive alone otherwise.
    """
    for name in RESOURCE_FILES:
        path = os.path.join(directory, name)
        if not os.path.isfile(path):
            raise PackageError(
                "%s has no %s; build the npm package first" % (directory, name)
            )
        yield NATIVE + "/resources/" + name, path, False
    learn = os.path.join(directory, "learn")
    if not os.path.isdir(learn):
        raise PackageError("%s has no learn/" % directory)
    yield from _walk(learn, NATIVE + "/resources/learn")


def _python_sources():
    source = os.path.join(python_package_dir(), "src", "lawspec")
    for name in sorted(os.listdir(source)):
        if name.endswith(".py"):
            yield "lawspec/" + name, os.path.join(source, name), False


def metadata_text(version, readme):
    """Returns the METADATA file's text."""
    lines = [
        "Metadata-Version: 2.1",
        "Name: " + NAME,
        "Version: " + version,
        "Summary: " + SUMMARY,
        "Home-page: " + HOMEPAGE,
        "License: " + LICENSE_NAME,
    ]
    lines += ["Classifier: " + c for c in CLASSIFIERS]
    lines += [
        "Requires-Python: " + REQUIRES_PYTHON,
        "Description-Content-Type: text/markdown",
        "",
        readme,
    ]
    return "\n".join(lines)


def check_version(version):
    """Fails unless the version is a plain MAJOR.MINOR.PATCH."""
    if not re.fullmatch(r"\d+\.\d+\.\d+", version or ""):
        raise PackageError("not a MAJOR.MINOR.PATCH version: %s" % version)


def _zipinfo(name, epoch, mode):
    info = zipfile.ZipInfo(name, time.gmtime(epoch)[:6])
    info.create_system = 3
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = (stat.S_IFREG | mode) << 16
    return info


def wheel_filename(version, tags):
    """Returns the wheel's file name; compound tags are joined by dots."""
    return "%s-%s-py3-none-%s.whl" % (NAME, version, ".".join(tags))


def build_wheel(
    version, out, binary, tags, windows, canon=None, resources=None, epoch=None
):
    """Writes the wheel and returns its path.

    Args:
      version: MAJOR.MINOR.PATCH.
      out: The directory to write into.
      binary: The executable to bundle.
      tags: The platform tags, such as ["win_amd64"].
      windows: Whether the executable is `lawspec.exe`.
      canon: The native Canon bundle directory, or None.
      resources: The built npm package directory (npm/), or None.
      epoch: The timestamp of every entry; source_epoch() by default.

    Returns:
      The path of the wheel written.
    """
    check_version(version)
    epoch = source_epoch() if epoch is None else epoch
    package = python_package_dir()
    with open(os.path.join(package, "README.md"), encoding="utf-8") as handle:
        readme = handle.read()
    license_path = first_file(
        os.path.join(here(), "LICENSE"),
        os.path.join(os.path.dirname(here()), "LICENSE"),
    )
    dist_info = "%s-%s.dist-info" % (NAME, version)
    entries = list(_python_sources())
    entries.append(
        (NATIVE + "/" + ("lawspec.exe" if windows else "lawspec"), binary, True)
    )
    if canon:
        entries += list(_walk(canon, NATIVE + "/canon"))
    if resources:
        entries += list(_resources(resources))
    generated = {
        dist_info + "/METADATA": metadata_text(version, readme),
        dist_info + "/WHEEL": "".join(
            "%s: %s\n" % pair
            for pair in [
                ("Wheel-Version", "1.0"),
                ("Generator", "lawspec-package-wheel"),
                ("Root-Is-Purelib", "false"),
            ]
            + [("Tag", "py3-none-" + tag) for tag in tags]
        ),
        dist_info + "/entry_points.txt": ENTRY_POINTS,
    }
    names = [e[0] for e in entries]
    if len(set(names)) != len(names):
        raise PackageError("duplicate wheel entries")
    os.makedirs(out, exist_ok=True)
    path = os.path.join(out, wheel_filename(version, tags))
    partial = path + ".partial"
    records = []
    with zipfile.ZipFile(
        partial, "w", zipfile.ZIP_DEFLATED, compresslevel=9
    ) as archive:
        files = [(n, p, x) for n, p, x in entries]
        files.append((dist_info + "/LICENSE", license_path, False))
        for name, text in generated.items():
            files.append((name, text.encode("utf-8"), False))
        for name, source, executable in sorted(files, key=lambda f: f[0]):
            info = _zipinfo(name, epoch, 0o755 if executable else 0o644)
            if isinstance(source, bytes):
                digest = hashlib.sha256(source).digest()
                size = len(source)
                archive.writestr(info, source, zipfile.ZIP_DEFLATED, 9)
            else:
                digest, size = _digest(source)
                with (
                    open(source, "rb") as handle,
                    archive.open(info, "w", force_zip64=True) as sink,
                ):
                    for chunk in iter(lambda: handle.read(1 << 20), b""):
                        sink.write(chunk)
            records.append(record_entry(name, digest, size))
        records.append(dist_info + "/RECORD,,")
        archive.writestr(
            _zipinfo(dist_info + "/RECORD", epoch, 0o644),
            "\n".join(records) + "\n",
        )
    os.replace(partial, path)
    return path


# ---- the source distribution ---------------------------------------------


def sdist_files():
    """Returns [(archive path, source path)] of the sdist, sorted."""
    package = python_package_dir()
    toolchain = os.path.join(here(), "go-toolchain.json")
    files = {
        "pyproject.toml": os.path.join(package, "pyproject.toml"),
        "README.md": os.path.join(package, "README.md"),
        "build_backend.py": os.path.join(package, "build_backend.py"),
        "package-wheel.py": os.path.abspath(__file__),
        "go-toolchain.json": toolchain,
        "LICENSE": first_file(
            os.path.join(here(), "LICENSE"),
            os.path.join(os.path.dirname(here()), "LICENSE"),
        ),
    }
    for name, path, _ in _python_sources():
        files["src/" + name] = path
    return sorted(files.items())


def build_sdist(version, out, epoch=None):
    """Writes lawspec-<version>.tar.gz and returns its path."""
    check_version(version)
    epoch = source_epoch() if epoch is None else epoch
    root = "%s-%s" % (NAME, version)
    with open(
        os.path.join(python_package_dir(), "README.md"), encoding="utf-8"
    ) as handle:
        readme = handle.read()
    os.makedirs(out, exist_ok=True)
    path = os.path.join(out, root + ".tar.gz")
    partial = path + ".partial"
    with (
        open(partial, "wb") as raw,
        gzip.GzipFile(
            filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9
        ) as zipped,
        tarfile.open(
            fileobj=zipped, mode="w", format=tarfile.PAX_FORMAT
        ) as archive,
    ):
        entries = [("PKG-INFO", metadata_text(version, readme).encode())]
        for name, source in sdist_files():
            with open(source, "rb") as handle:
                data = handle.read()
            if name == "pyproject.toml":
                text, count = re.subn(
                    r'(?m)^version = "[^"]*"$',
                    'version = "%s"' % version,
                    data.decode("utf-8"),
                )
                if count != 1:
                    raise PackageError("pyproject.toml has no version line")
                data = text.encode("utf-8")
            entries.append((name, data))
        for name, data in sorted(entries):
            info = tarfile.TarInfo(root + "/" + name)
            info.size = len(data)
            info.mtime = epoch
            info.mode = 0o644
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.pax_headers = {}
            archive.addfile(info, io.BytesIO(data))
    os.replace(partial, path)
    return path


# ---- command line --------------------------------------------------------


def parse_arguments(argv):
    """Parses the command line."""
    parser = argparse.ArgumentParser(
        prog="package-wheel.py", description=__doc__.split("\n")[0]
    )
    parser.add_argument("--platform", choices=sorted(PLATFORMS))
    parser.add_argument("--binary", help="lawspec-native, or lawspec.exe")
    parser.add_argument("--canon", help="the native Canon bundle directory")
    parser.add_argument("--resources", help="the built npm package directory")
    parser.add_argument(
        "--macos-min",
        metavar="MAJOR.MINOR",
        help="the macOS minimum, instead of the binaries'",
    )
    parser.add_argument("--version", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument(
        "--sdist",
        action="store_true",
        help="write the source distribution instead",
    )
    return parser.parse_args(argv)


def main(argv=None):
    """Writes the wheel or sdist the command line asks for."""
    args = parse_arguments(sys.argv[1:] if argv is None else argv)
    try:
        if args.sdist:
            print(build_sdist(args.version, args.out))
            return 0
        if not args.platform or not args.binary:
            raise PackageError("--platform and --binary are required")
        if not os.path.isfile(args.binary):
            raise PackageError("no such binary: " + args.binary)
        check_executable(args.platform, args.binary)
        kind = PLATFORMS[args.platform][0]
        binaries = [args.binary]
        if args.canon:
            canon_binary = os.path.join(args.canon, "canon")
            if not os.path.isfile(canon_binary):
                raise PackageError("no canon executable in " + args.canon)
            check_executable(args.platform, canon_binary)
            binaries.append(canon_binary)
        if args.resources and not os.path.isdir(args.resources):
            raise PackageError("no such directory: " + args.resources)
        override = None
        if args.macos_min:
            override = tuple(int(p) for p in args.macos_min.split("."))
        tags = platform_tags(
            args.platform, binaries if kind == "macho" else (), override
        )
        print(
            build_wheel(
                args.version,
                args.out,
                args.binary,
                tags,
                args.platform.startswith("windows"),
                args.canon,
                args.resources,
            )
        )
        return 0
    except PackageError as error:
        sys.stderr.write("package-wheel: %s\n" % error)
        return 2


if __name__ == "__main__":
    sys.exit(main())
