"""Checks the shape of tools/go-toolchain.json.

It is the Go toolchain the pip and Maven "build locally" fallbacks fetch when
no Go is installed: the version is the one hosts/go/go.mod names (its
toolchain directive, else its minimum go directive), and every platform names
the go.dev archive of that version with a SHA-256. Run with python3 -I from
the repository root.
"""

import json
import re
import sys

PLATFORMS = [
    "darwin-amd64", "darwin-arm64",
    "linux-386", "linux-amd64", "linux-arm64", "linux-armv6l",
    "linux-ppc64le", "linux-riscv64", "linux-s390x",
    "windows-386", "windows-amd64", "windows-arm64",
    "freebsd-amd64", "freebsd-arm64",
]


def main():
    problems = []
    with open("tools/go-toolchain.json", encoding="utf-8") as handle:
        toolchain = json.load(handle)
    with open("hosts/go/go.mod", encoding="utf-8") as handle:
        go_mod = handle.read()
    directive = re.search(r"^go (\d+\.\d+(?:\.\d+)?)$", go_mod, re.M)
    toolchain_line = re.search(r"^toolchain (go\S+)$", go_mod, re.M)
    expected = None
    if toolchain_line:
        expected = toolchain_line.group(1)
    elif directive:
        number = directive.group(1)
        expected = "go" + (number + ".0" if number.count(".") == 1 else number)

    if sorted(toolchain) != ["files", "version"]:
        problems.append("the top level must be exactly {version, files}")
    version = toolchain.get("version", "")
    if not re.fullmatch(r"go\d+\.\d+\.\d+", version):
        problems.append(f"version {version} is not goX.Y.Z")
    if version != expected:
        problems.append(f"version {version} is not the version hosts/go/go.mod names ({expected})")
    files = toolchain.get("files", {})
    if sorted(files) != sorted(PLATFORMS):
        problems.append(f"files must name exactly {', '.join(PLATFORMS)}; it has {', '.join(sorted(files))}")
    for platform, entry in files.items():
        extension = "zip" if platform.startswith("windows-") else "tar.gz"
        url = f"https://go.dev/dl/{version}.{platform}.{extension}"
        if sorted(entry) != ["sha256", "url"]:
            problems.append(f"{platform}: an entry is exactly {{url, sha256}}")
        if entry.get("url") != url:
            problems.append(f"{platform}: url must be {url}")
        if not re.fullmatch(r"[0-9a-f]{64}", entry.get("sha256", "")):
            problems.append(f"{platform}: sha256 must be 64 lowercase hexadecimal digits")
    if problems:
        print("tools/go-toolchain.json:\n  " + "\n  ".join(problems), file=sys.stderr)
        return 1
    print(f"tools/go-toolchain.json: {version}, {len(files)} platforms")
    return 0


sys.exit(main())
