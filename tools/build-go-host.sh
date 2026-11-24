#!/usr/bin/env bash
# Builds the Go host as one self-contained executable: the host-effect core
# (npm/host-core.wasm, built by tools/wasm-host-core.sh) is compiled into it
# with the embedcore build tag, so it needs neither the npm registry nor a
# cache. This is the LawSpec executable for Windows (pip wheels and Maven
# platform jars) and for installs that build it on the installing machine.
#
#   tools/build-go-host.sh --platform <p> [--out <dir>]
#
#   <p>      windows-x64, windows-arm64, darwin-arm64, darwin-x64,
#            linux-arm64 or linux-x64
#   --out    where to write, default .artifacts/go-host; the executable is
#            <dir>/<p>/lawspec (lawspec.exe on Windows) with its SHA-256 in
#            <dir>/<p>/lawspec(.exe).sha256, as `sha256sum` writes it
#
# The core is copied to hosts/go/internal/core/embedded/host-core.wasm (git
# ignores it) after its SHA-256 is checked against
# hosts/go/internal/core/pin.go, which the executable checks again at start-up.
# The build is reproducible: no cgo, -trimpath and an empty build id, so two
# builds with the same Go toolchain are byte for byte equal.
# ref:DEC-go-core-download
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
platform=""
out="$root/.artifacts/go-host"
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) platform="${2:?--platform needs a value}"; shift 2 ;;
    --out) out="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: tools/build-go-host.sh --platform <windows-x64|windows-arm64|darwin-arm64|darwin-x64|linux-arm64|linux-x64> [--out dir]" >&2; exit 2 ;;
  esac
done
case "$platform" in
  windows-x64) goos=windows; goarch=amd64; name=lawspec.exe ;;
  windows-arm64) goos=windows; goarch=arm64; name=lawspec.exe ;;
  darwin-arm64) goos=darwin; goarch=arm64; name=lawspec ;;
  darwin-x64) goos=darwin; goarch=amd64; name=lawspec ;;
  linux-arm64) goos=linux; goarch=arm64; name=lawspec ;;
  linux-x64) goos=linux; goarch=amd64; name=lawspec ;;
  "") echo "build-go-host: --platform is required" >&2; exit 2 ;;
  *) echo "build-go-host: unknown platform $platform" >&2; exit 2 ;;
esac
case "$out" in /*) ;; *) out="$root/$out" ;; esac

sha256()
{
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

core=npm/host-core.wasm
if [ ! -f "$core" ]; then
  echo "build-go-host: $core is missing; build it with tools/wasm-host-core.sh (make wasm)" >&2
  exit 1
fi
pin="$(sed -n 's/^const SHA256 = "\([0-9a-f]*\)"$/\1/p' hosts/go/internal/core/pin.go)"
actual="$(sha256 "$core")"
if [ -z "$pin" ] || [ "$actual" != "$pin" ]; then
  echo "build-go-host: $core has SHA-256 $actual, but hosts/go/internal/core/pin.go records ${pin:-nothing}; rebuild the core or the pin" >&2
  exit 1
fi

embedded=hosts/go/internal/core/embedded
mkdir -p "$embedded"
cp "$core" "$embedded/host-core.wasm"

target="$out/$platform"
mkdir -p "$target"
rm -f "$target/$name" "$target/$name.sha256"
(
  cd hosts/go
  CGO_ENABLED=0 GOOS="$goos" GOARCH="$goarch" GOFLAGS=-mod=readonly \
    go build -tags embedcore -trimpath -ldflags "-buildid= -s -w" -o "$target/$name" ./cmd/lawspec
)
printf '%s  %s\n' "$(sha256 "$target/$name")" "$name" > "$target/$name.sha256"
echo "$target/$name"
