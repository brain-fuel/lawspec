#!/usr/bin/env bash
# Assembles the release bundle every publish channel reads: from a release
# worktree that has run the release build (docs/how-to/release.md steps 3-5:
# the natives, `make wasm`, `make package` and tools/package-core.sh), it
# builds what is still missing (the Windows Go hosts, the six wheels and the
# sdist, the Maven central-staging repository with the Gradle plugin) and
# writes
#
#   .artifacts/<v>/release/
#     npm/*.tgz                      the ten npm packages, under their names
#     maven/central-staging.tar      the unsigned staging repository
#     pypi/*.whl, pypi/lawspec-<v>.tar.gz
#     go/lawspec-windows-{x64,arm64}.exe
#     manifest.json                  {version, commit, files: [{path, sha256,
#                                    size, channel, asset}]}
#
# The GitHub release carries each file as its own asset, named by the
# manifest's `asset` (the path with its slashes turned into dots, so
# npm/a.tgz is npm.a.tgz), plus manifest.json: GitHub caps an asset at 2 GiB,
# and the bundle is more than that as one archive. `lawspec-dev publish`
# downloads manifest.json and then each asset, or reads the directory, verifies
# every file against manifest.json and against the records committed at the
# tag, and publishes from it.
#
# Usage: tools/release-bundle.sh [--out <directory>]
#   --out  where the release directory goes; .artifacts/<version>/release by
#          default
#
# Inputs, under the repository root:
#   .artifacts/native-build/<p>/{lawspec-native,canon/}   p: darwin-arm64,
#                                  darwin-x64, linux-arm64, linux-x64
#   .artifacts/<v>/lawspec-<v>.tgz
#   .artifacts/core-npm/goforgedev-core-<v>.tgz
#   .artifacts/canon-npm/goforgedev-canon-<p>-<v>.tgz
#   component/vendor/goforgedev-compiler-<p>-<v>-<hash>.tgz, the one
#     component/native-packages.json records (a rebuild leaves older ones)
#   npm/host-core.wasm and the staged npm/ (make wasm)
# Tools: node, python3, mvn, gradle (.tools/gradle-9.3.0/bin/gradle or on PATH), go.
#
# The output is deterministic where its inputs are: the wheels, the sdist and
# the Go hosts are reproducible, the Maven archive and the manifest are written
# with sorted entries, fixed owners and the commit time.
# ref:DEC-release-bundle
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

version="$(sed -n 's/^version: //p' package.yaml)"
out="$root/.artifacts/$version/release"
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out="${2:?--out needs a directory}"; shift 2 ;;
    *) echo "usage: tools/release-bundle.sh [--out <directory>]" >&2; exit 2 ;;
  esac
done
case "$out" in /*) ;; *) out="$root/$out" ;; esac

fail()
{
  echo "release-bundle: $*" >&2
  exit 1
}

# What a bundle needs from the release build, said all at once.
platforms=(darwin-arm64 darwin-x64 linux-arm64 linux-x64)
windows=(windows-x64 windows-arm64)
missing=()
need()
{
  [ -e "$1" ] || missing+=("$1")
}
# The platform's compiler package of this version that the record names, or
# nothing.
recorded_compiler()
{
  node -e '
    const [record, platform, version] = process.argv.slice(1);
    const entry = JSON.parse(require("fs").readFileSync(record, "utf8"))[platform];
    if (entry && entry.version === version) console.log(entry.file);
  ' component/native-packages.json "$1" "$version"
}
need ".artifacts/$version/lawspec-$version.tgz"
need ".artifacts/core-npm/goforgedev-core-$version.tgz"
need npm/host-core.wasm
need npm/core.wasm.gz
for p in "${platforms[@]}"; do
  need ".artifacts/native-build/$p/lawspec-native"
  need ".artifacts/native-build/$p/canon/canon"
  need ".artifacts/canon-npm/goforgedev-canon-$p-$version.tgz"
  compiler="$(recorded_compiler "$p")"
  [ -n "$compiler" ] && [ -e "component/vendor/$compiler" ] ||
    missing+=("component/vendor/goforgedev-compiler-$p-$version-*.tgz, as component/native-packages.json records it")
done
if [ ${#missing[@]} -gt 0 ]; then
  printf 'release-bundle: the release build has not produced:\n' >&2
  printf '  %s\n' "${missing[@]}" >&2
  echo "run docs/how-to/release.md steps 3-5 first (tools/build-native.sh, make wasm, make package, tools/package-core.sh)" >&2
  exit 1
fi
command -v python3 >/dev/null || fail "python3 is required"
command -v mvn >/dev/null || fail "mvn is required for the Maven staging repository"
gradle="$root/.tools/gradle-9.3.0/bin/gradle"
[ -x "$gradle" ] || gradle="$(command -v gradle || true)"
[ -n "$gradle" ] || fail "gradle is required (.tools/gradle-9.3.0/bin/gradle or on PATH)"

# The commit time makes archives and wheels reproducible.
commit="$(git rev-parse HEAD)"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct HEAD)}"
export SOURCE_DATE_EPOCH

rm -rf "$out"
mkdir -p "$out/npm" "$out/maven" "$out/pypi" "$out/go"

echo "release-bundle: npm packages"
cp ".artifacts/$version/lawspec-$version.tgz" "$out/npm/"
cp ".artifacts/core-npm/goforgedev-core-$version.tgz" "$out/npm/"
for p in "${platforms[@]}"; do
  cp ".artifacts/canon-npm/goforgedev-canon-$p-$version.tgz" "$out/npm/"
  cp "component/vendor/$(recorded_compiler "$p")" "$out/npm/"
done

echo "release-bundle: Go hosts for Windows"
for p in "${windows[@]}"; do
  tools/build-go-host.sh --platform "$p" >/dev/null
  cp ".artifacts/go-host/$p/lawspec.exe" "$out/go/lawspec-$p.exe"
done

echo "release-bundle: wheels and sdist"
for p in "${platforms[@]}"; do
  python3 -I tools/package-wheel.py --platform "$p" \
    --binary ".artifacts/native-build/$p/lawspec-native" \
    --canon ".artifacts/native-build/$p/canon" \
    --resources npm --version "$version" --out "$out/pypi" >/dev/null
done
for p in "${windows[@]}"; do
  python3 -I tools/package-wheel.py --platform "$p" \
    --binary ".artifacts/go-host/$p/lawspec.exe" \
    --resources npm --version "$version" --out "$out/pypi" >/dev/null
done
python3 -I tools/package-wheel.py --sdist --version "$version" --out "$out/pypi" >/dev/null

echo "release-bundle: Maven staging repository"
# The platform jars carry the binaries; the resources jar the Learn site and
# the cores the npm archive shipped (release.md step 7).
if [ ! -f npm/core_jsffi.js ] || [ ! -d npm/learn ]; then
  tar -xzf ".artifacts/$version/lawspec-$version.tgz" -C npm --strip-components 1 \
    package/core.wasm package/core.wasm.gz package/core_jsffi.js package/learn
fi
for p in "${platforms[@]}"; do
  hosts/jvm/stage-native.sh --platform "$p" \
    --binary ".artifacts/native-build/$p/lawspec-native" \
    --canon ".artifacts/native-build/$p/canon" >/dev/null
done
for p in "${windows[@]}"; do
  hosts/jvm/stage-native.sh --platform "$p" >/dev/null
done
hosts/jvm/stage-native.sh --check-all
staging="$root/hosts/jvm/target/central-staging"
rm -rf "$staging"
mvn -f hosts/jvm -Prelease,all-platforms "-Drevision=$version" -DskipTests \
  package deploy:deploy "-DaltDeploymentRepository=staging::file:$staging"
(
  cd hosts/jvm/gradle-plugin
  "$gradle" "-Pversion=$version" "-PlawspecRepository=$staging" \
    publishAllPublicationsToCentralStagingRepository
)

# The Maven archive and the manifest, by one stdlib-only script: sorted
# entries, owner 0, the commit time, so equal inputs give equal bytes.
python3 -I - "$root" "$out" "$version" "$commit" "$SOURCE_DATE_EPOCH" <<'PYTHON'
import hashlib, json, os, sys, tarfile

root, out, version, commit, epoch = sys.argv[1:6]
epoch = int(epoch)
staging = os.path.join(root, "hosts/jvm/target/central-staging")


def add_tree(archive, base, prefix):
    names = []
    for directory, subdirectories, files in os.walk(base):
        subdirectories.sort()
        for name in sorted(files):
            names.append(os.path.join(directory, name))
    names.sort()
    for path in names:
        info = tarfile.TarInfo(prefix + os.path.relpath(path, base).replace(os.sep, "/"))
        info.size = os.path.getsize(path)
        info.mtime = epoch
        info.mode = 0o644
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        with open(path, "rb") as handle:
            archive.addfile(info, handle)


with tarfile.open(os.path.join(out, "maven/central-staging.tar"), "w", format=tarfile.PAX_FORMAT) as archive:
    add_tree(archive, staging, "")

CHANNELS = {"npm": "npm", "maven": "maven", "pypi": "pypi", "go": "go"}
entries = []
for directory, subdirectories, files in os.walk(out):
    subdirectories.sort()
    for name in sorted(files):
        path = os.path.join(directory, name)
        relative = os.path.relpath(path, out).replace(os.sep, "/")
        if relative == "manifest.json":
            continue
        digest = hashlib.sha256()
        with open(path, "rb") as handle:
            for block in iter(lambda: handle.read(1 << 20), b""):
                digest.update(block)
        entries.append(
            {
                "path": relative,
                "sha256": digest.hexdigest(),
                "size": os.path.getsize(path),
                "channel": CHANNELS[relative.split("/")[0]],
                # The release asset's name: flat, from the path.
                "asset": relative.replace("/", "."),
            }
        )
entries.sort(key=lambda entry: entry["path"])
with open(os.path.join(out, "manifest.json"), "w") as handle:
    json.dump({"version": version, "commit": commit, "files": entries}, handle, indent=2)
    handle.write("\n")
PYTHON

echo "release-bundle: $out"
