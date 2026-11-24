"""A PEP 517 build backend that builds LawSpec's Go host for this machine.

The source distribution is what pip installs on a platform without a
prebuilt wheel. Building its wheel builds `goforge.dev/lawspec/cmd/lawspec`
at this version with Go: the `go` on PATH when it is at least the version
pinned in go-toolchain.json, otherwise the pinned toolchain, downloaded from
go.dev into the user cache and verified against its SHA-256. The Go host is
then packaged by tools/package-wheel.py (beside this file in the sdist),
which also writes the sdist.

Environment: LAWSPEC_PIP_CACHE names the cache directory,
LAWSPEC_PIP_GO_TAGS adds Go build tags, and GOFLAGS, GOPROXY and the other Go
variables are the caller's.
"""

import hashlib
import importlib.util
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import sysconfig
import tarfile
import tempfile
import urllib.request
import zipfile

MODULE = "goforge.dev/lawspec/cmd/lawspec"
_GOARCH = {
    "x86_64": "amd64",
    "amd64": "amd64",
    "arm64": "arm64",
    "aarch64": "arm64",
    "i386": "386",
    "i686": "386",
    "x86": "386",
    "armv7l": "arm",
    "ppc64le": "ppc64le",
    "riscv64": "riscv64",
    "s390x": "s390x",
}


class BuildError(Exception):
    """The Go host cannot be built here."""


def _directory():
    return os.path.dirname(os.path.abspath(__file__))


def _tool():
    """Loads package-wheel.py, from the sdist root or tools/."""
    path = os.path.join(_directory(), "package-wheel.py")
    if not os.path.isfile(path):
        path = os.path.join(
            os.path.dirname(os.path.dirname(_directory())),
            "tools",
            "package-wheel.py",
        )
    spec = importlib.util.spec_from_file_location("package_wheel", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _pin_path():
    for base in (
        _directory(),
        os.path.join(os.path.dirname(os.path.dirname(_directory())), "tools"),
    ):
        path = os.path.join(base, "go-toolchain.json")
        if os.path.isfile(path):
            return path
    raise BuildError("go-toolchain.json is missing from the sources")


def project_version():
    """Returns the version pyproject.toml states."""
    with open(
        os.path.join(_directory(), "pyproject.toml"), encoding="utf-8"
    ) as handle:
        found = re.search(r'(?m)^version = "([^"]+)"$', handle.read())
    if not found:
        raise BuildError("pyproject.toml has no version")
    return found.group(1)


def load_pin(path=None):
    """Reads the toolchain pin: {"version": "go1.x.y", "files": {...}}."""
    with open(path or _pin_path(), encoding="utf-8") as handle:
        pin = json.load(handle)
    if not isinstance(pin.get("version"), str) or not isinstance(
        pin.get("files"), dict
    ):
        raise BuildError("go-toolchain.json needs a version and files")
    parse_go_version(pin["version"])
    return pin


def parse_go_version(text):
    """Returns (major, minor, patch) of `go1.26.5`, `go1.25`, `go1.26rc1`."""
    found = re.match(r"go(\d+)\.(\d+)(?:\.(\d+))?", text or "")
    if not found:
        raise BuildError("not a Go version: %r" % (text,))
    return tuple(int(part or 0) for part in found.groups())


def go_version(executable, runner=subprocess.run):
    """Returns the version of a go executable, or None if it will not run."""
    try:
        out = runner(
            [executable, "version"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        return parse_go_version(
            out.stdout.decode().split()[2] if out.stdout else ""
        )
    except (OSError, subprocess.CalledProcessError, BuildError, IndexError):
        return None


def host_target(system=None, machine=None):
    """Returns (goos, goarch) of this machine."""
    system = (system or sys.platform).lower()
    goos = (
        "darwin"
        if system.startswith("darwin")
        else "windows"
        if system.startswith(("win", "cygwin"))
        else "linux"
        if system.startswith("linux")
        else "freebsd"
        if system.startswith("freebsd")
        else system
    )
    machine = (machine or platform.machine()).lower()
    return goos, _GOARCH.get(machine, machine)


def select_pinned(pin, goos, goarch):
    """Returns the pin's download for a target, or fails clearly."""
    entry = pin["files"].get("%s-%s" % (goos, goarch))
    if entry is None:
        raise BuildError(
            "LawSpec has no prebuilt wheel for %s/%s, and no Go %s toolchain "
            "is pinned for it (pinned: %s). Install Go %s or later from "
            "https://go.dev/dl/ and put it on PATH, then install again."
            % (
                goos,
                goarch,
                pin["version"],
                ", ".join(sorted(pin["files"])),
                pin["version"][2:],
            )
        )
    for key in ("url", "sha256"):
        if not isinstance(entry.get(key), str):
            raise BuildError(
                "the toolchain pin for %s-%s lacks %s" % (goos, goarch, key)
            )
    return entry


def cache_directory(environ=None, system=None, home=None):
    """Returns the directory toolchains are cached in."""
    environ = os.environ if environ is None else environ
    system = system or sys.platform
    if environ.get("LAWSPEC_PIP_CACHE"):
        return environ["LAWSPEC_PIP_CACHE"]
    home = home or os.path.expanduser("~")
    if system == "darwin":
        base = os.path.join(home, "Library", "Caches")
    elif system.startswith("win"):
        base = environ.get("LOCALAPPDATA") or os.path.join(
            home, "AppData", "Local"
        )
    else:
        base = environ.get("XDG_CACHE_HOME") or os.path.join(home, ".cache")
    return os.path.join(base, "lawspec", "pip")


def verify_sha256(path, expected):
    """Fails unless the file's SHA-256 is the expected one."""
    sha = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            sha.update(chunk)
    if sha.hexdigest() != expected.lower():
        raise BuildError(
            "%s has SHA-256 %s, but the pin says %s; refusing "
            "to use it" % (path, sha.hexdigest(), expected)
        )


def _inside(directory, name):
    target = os.path.realpath(os.path.join(directory, name))
    return target == directory or target.startswith(directory + os.sep)


def extract(archive, directory):
    """Unpacks a .tar.gz or .zip, refusing entries outside the directory."""
    directory = os.path.realpath(directory)
    if archive.endswith(".zip"):
        with zipfile.ZipFile(archive) as zipped:
            for name in zipped.namelist():
                if not _inside(directory, name):
                    raise BuildError("unsafe path in archive: " + name)
            zipped.extractall(directory)
        return
    with tarfile.open(archive) as tarred:
        for member in tarred.getmembers():
            if (
                not _inside(directory, member.name)
                or member.isdev()
                or (
                    (member.issym() or member.islnk())
                    and not _inside(
                        directory,
                        os.path.join(
                            os.path.dirname(member.name), member.linkname
                        ),
                    )
                )
            ):
                raise BuildError("unsafe entry in archive: " + member.name)
        tarred.extractall(directory)


def download(url, destination, opener=urllib.request.urlopen):
    """Downloads a URL to a file."""
    try:
        with opener(url) as response, open(destination, "wb") as sink:
            shutil.copyfileobj(response, sink, 1 << 20)
    except OSError as error:
        raise BuildError("cannot download %s: %s" % (url, error))


def ensure_toolchain(pin, goos, goarch, cache, fetch=download):
    """Returns the go executable of the pinned toolchain, fetching it once."""
    entry = select_pinned(pin, goos, goarch)
    root = os.path.join(cache, "%s-%s-%s" % (pin["version"], goos, goarch))
    executable = os.path.join(
        root, "go", "bin", "go.exe" if goos == "windows" else "go"
    )
    if os.path.isfile(executable):
        return executable
    os.makedirs(cache, exist_ok=True)
    work = tempfile.mkdtemp(prefix=".fetch-", dir=cache)
    try:
        archive = os.path.join(work, os.path.basename(entry["url"]))
        sys.stderr.write(
            "lawspec: downloading Go %s from %s\n"
            % (pin["version"], entry["url"])
        )
        fetch(entry["url"], archive)
        verify_sha256(archive, entry["sha256"])
        unpacked = os.path.join(work, "unpacked")
        os.mkdir(unpacked)
        extract(archive, unpacked)
        try:
            os.replace(unpacked, root)
        except OSError:
            if not os.path.isfile(executable):  # not a concurrent install
                raise
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return executable


def find_go(
    pin,
    goos,
    goarch,
    cache,
    which=shutil.which,
    version_of=go_version,
    fetch=download,
):
    """Returns (go, fetched): the go on PATH if recent enough, else pinned."""
    wanted = parse_go_version(pin["version"])
    found = which("go")
    if found:
        have = version_of(found)
        if have and have >= wanted:
            return found, False
    return ensure_toolchain(pin, goos, goarch, cache, fetch), True


def build_host(version, goos, goarch, work, environ=None):
    """Builds the Go host into `work` and returns its path."""
    environ = dict(os.environ if environ is None else environ)
    pin = load_pin()
    go, fetched = find_go(pin, goos, goarch, cache_directory(environ))
    output = os.path.join(work, "bin")
    os.makedirs(output)
    scratch = os.path.join(work, "scratch")
    os.makedirs(scratch)
    environ.update(
        {
            "GOBIN": output,
            "CGO_ENABLED": "0",
            "GOWORK": "off",
            "GOFLAGS": "-mod=mod",
        }
    )
    if fetched:
        environ["GOTOOLCHAIN"] = "local"
    command = [go, "install", "-trimpath"]
    if environ.get("LAWSPEC_PIP_GO_TAGS"):
        command += ["-tags", environ["LAWSPEC_PIP_GO_TAGS"]]
    command.append("%s@v%s" % (MODULE, version))
    sys.stderr.write("lawspec: building the Go host: %s\n" % " ".join(command))
    result = subprocess.run(command, cwd=scratch, env=environ)
    if result.returncode != 0:
        raise BuildError(
            "`go install %s@v%s` failed (exit %d)"
            % (MODULE, version, result.returncode)
        )
    binary = os.path.join(
        output, "lawspec.exe" if goos == "windows" else "lawspec"
    )
    if not os.path.isfile(binary):
        raise BuildError("go install produced no " + binary)
    return binary


def wheel_platform_tag(platform_name=None, machine=None):
    """Returns the wheel platform tag of the executable built on this machine.

    A universal2 Python reports a macOS tag for both architectures, but the
    Go host is built for the machine's own, so the tag names that one.
    """
    tag = re.sub(r"[-.]", "_", platform_name or sysconfig.get_platform())
    found = re.fullmatch(r"(macosx_\d+_\d+)_(universal2|fat64|intel)", tag)
    if found:
        arch = (machine or platform.machine()).lower()
        tag = "%s_%s" % (
            found.group(1),
            "arm64" if arch in ("arm64", "aarch64") else "x86_64",
        )
    return tag


def get_requires_for_build_wheel(config_settings=None):
    """Returns the build requirements: none."""
    return []


def get_requires_for_build_sdist(config_settings=None):
    """Returns the build requirements: none."""
    return []


def build_wheel(wheel_directory, config_settings=None, metadata_directory=None):
    """Builds the Go host and packages it as this platform's wheel."""
    version = project_version()
    goos, goarch = host_target()
    tool = _tool()
    work = tempfile.mkdtemp(prefix="lawspec-build-")
    try:
        binary = build_host(version, goos, goarch, work)
        tag = wheel_platform_tag()
        try:
            path = tool.build_wheel(
                version, wheel_directory, binary, [tag], goos == "windows"
            )
        except tool.PackageError as error:
            raise BuildError(str(error))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    return os.path.basename(path)


def build_sdist(sdist_directory, config_settings=None):
    """Writes the source distribution."""
    return os.path.basename(
        _tool().build_sdist(project_version(), sdist_directory)
    )
