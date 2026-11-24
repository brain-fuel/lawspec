#!/usr/bin/env bash
# Checks the Go host for Windows without a Windows machine: go vet and a
# compile (not a run) of every package's tests for windows/amd64 and
# windows/arm64, and the shape of the Go toolchain pin the pip and Maven
# fallbacks read. The Windows-specific logic (paths, quoting, command
# resolution) is also unit-tested on this machine, as pure functions that take
# the operating system as a parameter.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -I tools/check-go-toolchain.py
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cd hosts/go
for arch in amd64 arm64; do
  export CGO_ENABLED=0 GOOS=windows GOARCH="$arch"
  go vet ./...
  # go test -c takes one package at a time.
  for package in $(go list ./...); do
    go test -c -o "$scratch/$arch-${package////_}.test" "$package"
  done
done
echo "go-windows-cross: windows/amd64 and windows/arm64 vet and test compile pass"
