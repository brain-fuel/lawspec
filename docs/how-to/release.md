---
id: lawspec.how-to.release
kind: how-to
title: Release LawSpec
---
# Releasing LawSpec

A release moves one version of LawSpec from `main` to the npm registry, Maven
Central, PyPI, the Go module proxy and a GitHub release, from one verified
release bundle. Every step runs on your machine; there is no hosted CI.

## Rules

- Release from `main`, pushing over the existing SSH remote. Do not use the
  GitHub CLI.
- Never put an npm token, one-time code or other credential in the repository.
- npm versions are immutable: never try to overwrite or unpublish one. Never
  move an existing tag or force-push `main`.
- Roadmap milestones are minor releases (0.x.0). Everything else, such as
  tooling, documentation and fixes, is a patch release (0.x.y). The milestones
  are listed in [the roadmap](../explanation/roadmap.md).

## 1. Check the preconditions

```sh
git switch main && git pull --ff-only
git status --short
```

Start from a clean `main`. Run `release-check` after preparing and committing
the new version; the current released version already has a tag and registry
entry, so it cannot pass those new-version preconditions.

## 2. Bump the version

```sh
make bump VERSION=0.36.4
```

`lawspec-dev bump` sets the version in `package.yaml` (Stack writes
`lawspec.cabal` from it), `wasm/lawspec-wasm.cabal`, the Rust conformance crate
(`runtime/rust/Cargo.toml`, `Cargo.lock`) and `canon.yaml`, updates install
instructions that name the version (`lawspec@x.y.z`) in the README and docs,
then regenerates `npm/package.json` and the CLI's `--version`.

`CHANGELOG.md` follows Keep a Changelog ref:keep-a-changelog.
Rename its `## [Unreleased]` section to `## [x.y.z] - YYYY-MM-DD`, keeping the
`Added`, `Changed`, `Deprecated`, `Removed`, `Fixed` and `Security` groups: what
changed for users, and anything that needs their action. Start a new, empty
`## [Unreleased]` above it, and add the version's comparison link at the bottom.

`canon.yaml`'s version is the project version canon checks against: an open
decision or an exemption whose `revisit` version the release reaches fails
`make canon` until it is settled. Vet what is pending first, on Rice's Tax's
review page, and settle each exemption the release reaches: see
[Vet the canonical material](vet.md); `make audit` says what is left.

## 3. Build the package

First build the four platforms' Canon bundles, pack them and record their
digests ([Build the native executables](build-native.md#pack-canon-for-npm-and-record-the-digests)),
because the core compiles the digests in.

```sh
make wasm
make generate-check integrity
```

`make wasm` builds the native compiler, writes the generated files, compiles
the WASM core with `wasm32-wasi-ghc`, stages the shipped files into `npm/`,
and records their fingerprints in `npm/build.json`.

Git keeps no build output: everything in `npm/` except `npm/build.json` and
`npm/package-lock.json`, `tools/*.mjs` and the other generated files are
written by `make generate` (which `make wasm` and every task that reads them
run first), and `git add -A` never stages them. The package ships them all,
including the skill references in `npm/references/`. It also ships the WASM
cores (`npm/core.wasm` and `npm/host-core.wasm`, from `make wasm`), the host
component (`npm/host-component/`, from `make component SDK_DIST=<SDK
tarballs>`) and the lesson assets (`npm/learn/vendor/`). A worktree holds
whatever it last built of them, and a new worktree holds none, so build them
in the worktree you release from, before `make wasm`: its last step records
the host component's fingerprints and stops if the directory is missing.
Build, verify and pack in that one worktree.

## 4. Commit the candidate and verify

```sh
git add -A
git commit -m "Prepare LawSpec 0.36.4"
make ci-fresh
make smoke-release
make docs-check
make release-check
```

Canon reads versioned sources from `HEAD`, so commit the candidate before
running CI. If a check requires changes, commit those changes and rerun CI.

`make ci-fresh` ignores recorded results, so every step runs against the
release commit. Steps run in parallel, half the processors at a time; pass
`--jobs N` (or set `LAWSPEC_CI_JOBS`) to change that, and `--jobs 1` to run
them one at a time, for example to time a single step on an idle machine.

`make smoke-release` (`node tools/package-smoke.mjs --examples`) repeats the
package smoke test with the export of every bundled example from the
installed archive. The export runs single-threaded for the better part of an
hour, under a one-hour limit, so the `package-smoke` step of the complete
check leaves it out; a release must run it. Run it on an otherwise idle
machine: a loaded one can push the export past its limit.

Every CI step must pass: compiler and npm tests, native/WASM parity, the
package smoke test, the editor grammar, artifact validators, and program-target
acceptance suites in both machine profiles. Logs are in `.artifacts/ci/`.

`release-check` then requires a clean `main`, matching versions, current
generated files, no existing tag for the prepared version, and no published npm version
with that number. Passing these checks does not create a tag or publish.

## 5. Pack and inspect

```sh
make package
tar -tzf .artifacts/0.36.4/lawspec-0.36.4.tgz
```

`make package` first runs `make integrity`, which refuses a staged core or
host component that differs from what `npm/build.json` records (`Stale build
artifact/source: ...`), and builds the lesson assets again, which
`npm/build.json` does not record. `release-check` runs the same integrity
check. Neither can tell that an ignored output is stale if you record it
again without rebuilding it, so do not run `lawspec-dev integrity --record`
by hand.

The archive holds the CLI and library code, `core.wasm` and its JavaScript glue,
`README.md`, `CHANGELOG.md`, `LICENSE`, the starter specification and
`examples/`. `README.md` and `CHANGELOG.md` live only at the repository root:
the package's `prepack` script copies them into `npm/`, where git ignores them.
The smoke tests in step 4 already installed and exercised a
packed copy.

Pack the host-effect core for the Go host:

```sh
tools/package-core.sh
```

It packs `npm/host-core.wasm` as `@goforgedev/core` into
`.artifacts/core-npm/goforgedev-core-0.36.4.tgz`, after checking that
`hosts/go/internal/core/pin.go` records that core's SHA-256 for this version
(`make wasm` writes the pin). The Go module carries no core: on first use it
downloads this package and refuses any other bytes, so the commit the
`hosts/go/v0.36.4` tag names needs nothing added.

## 6. Build the release bundle

```sh
make release-bundle
```

`tools/release-bundle.sh` is the one place the publishable files are
assembled, from the release build of steps 3 to 5 (the native executables and
Canon bundles in `.artifacts/native-build/`, the npm archives, the core
package and the component packages). It also builds what only publishing
needs: the Go hosts for Windows (`tools/build-go-host.sh`), the four platform
wheels and two Windows wheels plus the sdist (`tools/package-wheel.py`), and
the unsigned Maven staging repository, with the Gradle plugin in it (the
Windows jars, `hosts/jvm/stage-native.sh` for six platforms, then `mvn
deploy:deploy` and the Gradle publish). It writes `.artifacts/0.36.4/release/`:

| Path | Content | Channel |
|---|---|---|
| `npm/*.tgz` | the ten npm packages, as packed | npm |
| `maven/central-staging.tar` | the Maven staging repository | Maven Central |
| `pypi/*.whl`, `pypi/lawspec-0.36.4.tar.gz` | six wheels and the sdist | PyPI |
| `go/lawspec-windows-{x64,arm64}.exe` | the Go hosts for Windows | (in the wheels and jars) |
| `manifest.json` | `{version, commit, files: [{path, sha256, size, channel}]}` | |

and `.artifacts/0.36.4/lawspec-0.36.4-release.tar`, the same files in one
archive, which the GitHub release carries. Equal inputs give equal bytes
where the tools are deterministic (the wheels, the Go hosts, the archives and
the manifest).

## 7. Tag and push

Tag and push only with the owner's approval.

```sh
git tag -a v0.36.4 -m "LawSpec 0.36.4"
git push --atomic origin main v0.36.4
```

Push the branch and the annotated tag together, so the tag always names a
commit that is on `main`.

## 8. Publish

```sh
make publish ARGS=--check          # what would be published; nothing changes
make publish                       # the latest release tag, to every channel
make publish VERSION=v0.36.4 TARGETS=npm,go
```

Run it at your own terminal: npm's web login happens there. `lawspec-dev
publish` resolves the version (the highest `vX.Y.Z` tag on `origin`, or
`VERSION`; the tag must exist locally at the same commit), finds the bundle
and publishes every channel in a fixed order. `TARGETS` takes `github`,
`npm`, `maven`, `pypi` and `go`.

**The bundle** comes from the first place that has it: the GitHub release's
assets, the local worktree whose HEAD is the tag (its
`.artifacts/0.36.4/release`, which is step 6), or a rebuild in a fresh
`../lawspec-wt/release-0.36.4` worktree of the tag, which takes hours and is
announced before it starts. When none works, the command lists every reason.
A downloaded bundle is untrusted: it is unpacked into a new empty directory,
and every file must match `manifest.json` and, where the tag commits a record
of it, that record (`component/canon-packages.json`,
`component/native-packages.json`, the digests in
`src/LawSpec/App/CanonPackages.hs` and the core digest in
`hosts/go/internal/core/pin.go`).

**Each channel checks before it publishes**, so a rerun skips what is out and
a failure part-way is continued by running the command again. A channel whose
published files differ from the bundle fails with a code
(`NPM_VERSION_MISMATCH`, `MAVEN_VERSION_MISMATCH`, `PYPI_FILE_MISMATCH`,
`GO_TAG_MISMATCH`, `GITHUB_ASSET_MISMATCH`) and publishes nothing; versions
are immutable, so release the next patch instead. The command ends with a
table, one line per channel (published, already published, would publish,
failed), and exits non-zero if any channel failed.

| Channel | Already published when | Published by |
|---|---|---|
| `github` | release `v0.36.4` exists and its assets match by name, size and digest | the REST API: it creates the release with the version's `CHANGELOG.md` section as the notes and attaches the release tar and `manifest.json` |
| `npm` | `npm view name@0.36.4 dist.integrity` equals the bundle's SHA-512 | `npm publish <archive> --access public`, the platform packages first, then `@goforgedev/core`, then `lawspec` with `--tag latest` |
| `maven` | each POM's SHA-1 on `repo1.maven.org` equals the staged one | `ax publish` in a clean worktree of the tag |
| `pypi` | each file's SHA-256 on PyPI equals the bundle's | `python3 -m twine upload` (`pip install twine`) |
| `go` | `hosts/go/v0.36.4` on `origin` names the commit of `v0.36.4` | the annotated tag `hosts/go/v0.36.4` ("LawSpec Go host 0.36.4"), pushed alone, then the module proxy is polled until it serves it |

The Go module is published after npm, because the Go host downloads
`@goforgedev/core`; it does not run when npm failed. Credentials stay outside
the repository and are never printed:

- GitHub: `GITHUB_TOKEN`, or `~/.config/lawspec/github-token` (mode 0600).
- npm: your `npm login`.
- Maven Central: `ax` (on `PATH`, or `AX`) with the Portal settings at
  `LAWSPEC_MAVEN_SETTINGS` (default `~/para/projects/goforge/maven_settings.xml`);
  it is never read by `lawspec-dev`. `ax publish` checks that the checkout is
  exactly the tag and clean, so the maven channel makes
  `../lawspec-wt/maven-0.36.4` if it is missing, puts the staging repository
  in its ignored `hosts/jvm/target/central-staging` and runs `ax` there; it
  resumes from `.assayxport/releases/0.36.4.json`.
- PyPI: `PYPI_API_TOKEN`, or `~/.pypirc`.

Tests point the endpoints elsewhere with `LAWSPEC_PUBLISH_GITHUB_API`,
`LAWSPEC_PUBLISH_NPM_REGISTRY`, `LAWSPEC_PUBLISH_MAVEN_REPO`,
`LAWSPEC_PUBLISH_PYPI_URL` (and `LAWSPEC_PUBLISH_PYPI_UPLOAD_URL`) and
`LAWSPEC_PUBLISH_GO_PROXY`.

## 9. Verify the registry

`make publish ARGS=--check` is the verification: every channel must say
"already published, matches". For npm alone:

```sh
npm view lawspec@0.36.4 version dist.integrity
npm view lawspec dist-tags
```

`dist.integrity` must be `sha512-` followed by the local archive's digest, and
`latest` must name the new version.

[Install from a release tarball](install-and-init.md#install-from-a-release-tarball)
tells users how to install the archive the GitHub release carries.

## 10. Publish the documentation (optional)

```sh
make docs-deploy
```

This builds the site and deploys it to Cloudflare Pages with Wrangler; see
[the contributing guide](contribute.md).

## If something goes wrong

- A failed or interrupted `npm publish` may still have published. Check
  `npm view lawspec@x.y.z` before trying again.
- If a published version is broken, deprecate it with
  `npm deprecate lawspec@x.y.z "<reason>; use x.y.(z+1)"` and release the next
  patch. Do not unpublish.
- If the push was rejected, do not force it. Rebase onto `origin/main`, delete
  the local tag (`git tag -d vx.y.z`), and start again from step 4.
- If `make publish` stops part-way, run it again: every channel checks what is
  already published and does only what is missing.
