---
id: lawspec.how-to.install-python
kind: how-to
title: Install from PyPI
---
# Install from PyPI

> The `lawspec` package is built here but not published to PyPI yet. Until a
> release publishes it, build the wheel yourself
> ([Build a wheel](#build-a-wheel)).

`pip install lawspec` installs the `lawspec` command. The package is a thin
launcher: it finds the platform's executable inside the installed package, sets
`LAWSPEC_CANON` and `LAWSPEC_RESOURCES` when it carries a Canon bundle and the
resources `lawspec learn` serves (and you have not set them), and replaces
itself with the executable, passing the arguments, the environment, the
standard streams and the exit code through. It holds no LawSpec logic.
`python -m lawspec` does the same.

```sh
pip install lawspec
lawspec --version
```

## Requirements

- Python 3.9 or later, and pip.
- The selected target's own build tools, as for any other LawSpec install.

## Wheels

| Platform | Wheel tag | The wheel carries |
|---|---|---|
| macOS, Apple silicon | `macosx_<minimum>_arm64` | `lawspec-native` and the native Canon bundle |
| macOS, Intel | `macosx_<minimum>_x86_64` | `lawspec-native` and the native Canon bundle |
| Linux, arm64 | `manylinux_2_17_aarch64` and `musllinux_1_1_aarch64` | `lawspec-native` and the native Canon bundle |
| Linux, x64 | `manylinux_2_17_x86_64` and `musllinux_1_1_x86_64` | `lawspec-native` and the native Canon bundle |
| Windows, x64 | `win_amd64` | the [Go host](install-go.md), `lawspec.exe` |
| Windows, arm64 | `win_arm64` | the [Go host](install-go.md), `lawspec.exe` |

The Linux binaries are fully static, so one wheel serves glibc and musl
(Alpine). The macOS tag names the binaries' real minimum macOS version, read
from their Mach-O load commands, so a wheel never claims an older macOS than
its binaries need. Every wheel is tagged `py3-none`: it does not depend on the
Python version.

## Other platforms

On a platform with no wheel, pip takes the source distribution
(`lawspec-<version>.tar.gz`) and builds the Go host there:

1. It uses the `go` on `PATH` when that is at least the Go version pinned in
   `go-toolchain.json`. Otherwise it downloads the pinned toolchain from
   go.dev into your user cache (`~/Library/Caches/lawspec/pip` on macOS,
   `$XDG_CACHE_HOME/lawspec/pip` or `~/.cache/lawspec/pip` on Linux,
   `%LOCALAPPDATA%\lawspec\pip` on Windows, or `LAWSPEC_PIP_CACHE`), checks its
   SHA-256 against the pin and refuses it on a mismatch, and unpacks it once.
2. It runs `go install goforge.dev/lawspec/cmd/lawspec@v<version>` with
   `CGO_ENABLED=0`, so the build needs network access to the Go module proxy.
3. It packages the result as a wheel for your platform and installs it.

When the pin lists no toolchain for your platform and `go` is missing or too
old, the build stops and says which platforms are pinned. Install Go from
https://go.dev/dl/ and install again.

The Go host runs the LawSpec core under wazero. It does not carry a native Canon
bundle ([Canon on Windows](#canon-on-windows) says what that means).

## Canon on Windows

The Windows wheels carry the Go host and no native Canon, because no native
Canon is built for Windows. Canon-backed commands run Canon through Node when
`node` is on `PATH`, and otherwise report that Canon is unavailable. That
selection belongs to the LawSpec core and another change implements it: until
then the Windows host reports Canon as unavailable.

Windows support is checked by cross-builds and by path and quoting tests only.
It has not been verified on Windows hardware.

## Build a wheel

`tools/package-wheel.py` is the only code that writes a wheel or the source
distribution. It needs Python 3 and nothing else:

```sh
python3 -I tools/package-wheel.py --platform darwin-arm64 \
  --binary .artifacts/native-build/darwin-arm64/lawspec-native \
  --canon .artifacts/native-build/darwin-arm64/canon \
  --resources npm --version 0.36.3 --out .artifacts/pip
python3 -I tools/package-wheel.py --sdist --version 0.36.3 --out .artifacts/pip
```

`--platform` is one of `darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`,
`windows-x64` and `windows-arm64`. The script checks that the binary is an
executable for that platform. `--resources` names the built `npm/` directory;
the wheel takes `learn/`, `core.wasm.gz` and `core_jsffi.js` from it: what
`lawspec learn` serves. It leaves out `core.wasm` (17 MB, never served, and
PyPI caps a file at 100 MiB); `lawspec learn` serves the archive without it. `--canon` is optional. `--macos-min MAJOR.MINOR`
overrides the macOS minimum read from the binaries.

The output is deterministic: the entries are sorted, their timestamps are
`SOURCE_DATE_EPOCH` (or the HEAD commit time), and their permissions are fixed,
so two builds of the same inputs are byte for byte equal.

Run the package's tests with:

```sh
cd hosts/python
python3 -B -I -m unittest discover -s tests -t .
```

`lawspec-dev ci` runs them as the `python-package` step, and `lawspec-dev bump`
keeps `hosts/python/pyproject.toml` at the release version.
