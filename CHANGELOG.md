# Changelog

All notable changes to LawSpec are documented in this file. The format is based
on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/), and LawSpec adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.37.0] - 2026-11-28

### Added

- `prelude.utf16 text`, the UTF-16 encoding of a text as `Utf16Text`, on
  every target. `prelude.length (prelude.utf16 text)` is what Java's
  `String.length()`, JavaScript's `length` and .NET's `Length` count, so a
  law about a length check can hold past U+FFFF, where `prelude.length`
  counts code points (`DEC-text-utf16`).

### Changed

- **Haskell projects:** `lawspec init --target haskell` writes a `stack.yaml`
  that builds with GHC 9.14.1 over LTS 24.58: `compiler: ghc-9.14.1`,
  `allow-newer: true`, and `directory` and `process` (with its `os-string`
  flag) as extra-deps, since no Stackage snapshot ships 9.14 yet. `lawspec
  doctor` accepts GHC 9.14. On 9.10.3 the runtime could lose the wakeup of a
  thread blocked on a black hole (GHC #26324) and hang a parallel test run. An
  existing project on 9.10 keeps working until it runs `doctor`, which asks
  for 9.14. The `stack.yaml` also sets `ghc-options: "$everything":
  -fno-float-in`: 9.14.1's float-inwards pass can miscompile (Core Lint
  reports a binder and its occurrence with different types), and an adapter
  read garbage at `-O1`. The flag changes where a binding is allocated, never
  a result; keep it while the project is on 9.14.1.
- LawSpec, its native compilers and Canon bundles are built with GHC 9.14.1
  (the Linux toolchain image uses its Alpine 3.22 bindists). The WebAssembly
  core already used 9.14.1. Both build every package with `-fno-float-in`.
- **Canon:** every host ships canon 0.3.0 with Rice's Tax 0.5.0's grammar
  presets (were canon 0.2.6 and Rice's Tax 0.4.3). The npm package's optional
  `ricestax`, and the one the core downloads for a host with no native Canon
  (the Go host on Windows), are 0.5.0. `lawspec project validate` runs `canon
  check --all`, the whole project, since canon 0.3.0's `check` reports only
  what changed since the last release tag. A project whose `canon.yaml` names
  canon 0.2 is reported incomplete until it names 0.3.
- For contributors, LawSpec checks its canonical format with canon 0.3.0.
  `make canon` (and the CI `canon` step) reports what changed since the last
  release tag, and `make canon-all` checks the whole repository. A file not
  yet committed is reported, informationally, instead of failing the step, and
  `make canon-diff` (or `lawspec-dev canon check --base <rev>`, `--staged`,
  `--unstaged`) reports the findings on what changed from any other base.
- **Breaking (Java, Kotlin):** `Integer` is `java.math.BigInteger` at every
  native boundary: arguments, results, list elements at any depth and record
  fields. Results and record fields were `java.lang.Number`, so an adapter
  received `List<BigInteger>` and had to return `List<List<Number>>`. Change
  an adapter's `Number` result or field to `BigInteger`.
  ref:DEC-jvm-integer-biginteger
- **Breaking (every target):** a `one of` type with a single case keeps its
  case. `type TransformFailure is one of | TransformFailed of type Text end
  type` is a sealed interface with the case record `TransformFailed` in Java,
  as with two cases, instead of `record TransformFailure(String value)`; the
  other targets keep the case the same way. Records and wrappers are
  unchanged. Code that built the collapsed type now names the case:
  `new TransformFailure.TransformFailed(...)`. ref:DEC-one-case-sums
- The Python scaffold's `pyproject.toml` asks for pytest `>=8.4.2,<8.5` and
  Hypothesis `>=6.135.26,<7` instead of exact pins, the ranges that
  `lawspec doctor` already accepts. An adopter reported that the exact pins
  clashed with their other dependencies. The acceptance environment stays on
  the exact releases it was verified with.

### Fixed

- `generate`, `init` and `doctor` reported `spawn mvn ENOENT` or
  `spawn python3 ENOENT` when a target's root directory did not exist yet,
  because hosts report a missing working directory the same way as a missing
  program. An adopter reported it. The message now names the missing working
  directory and says the target root may not have been created; a command that
  is really missing keeps the existing message.
- LawSpec wrote an empty Python adapter stub for every unit, including
  built-in units such as `lawspec.Text` and `lawspec.Matchers` and units that
  declare no functions, such as a model-only unit. An adopter reported the
  noise. Python now writes a stub only for a unit that declares functions or
  owns abilities, which are the units whose generated test imports an adapter.
  A stub already on disk stays yours and is never deleted.
- Java, Groovy and Clojure draw a restricted integer nested in a constructor
  within the range its predicates allow, instead of drawing the whole type and
  filtering. The compiler derives each field's range and the Java schema
  carries it; the predicates still check every value. An adopter saw a law
  over a 100..599 status wrapper two sums below the input take 181 s on 0.34.0;
  0.36 runs it in under a second on every target tried, and the aimed draw
  reaches the status in nearly every case. A restricted type whose filter
  discards most of at least 20 generated values is now reported once on
  standard error (Java only). ref:DEC-nested-refinement-draws
- `lawspec test` says why a known discrepancy has no reach: `reach unknown
  (reproduced by an example; the property did not run)`, instead of saying
  the run recorded no counts. A known discrepancy's run stops at its first
  reproduction, and examples run before the property.
- The text-properties how-to said Java draws only printable ASCII text. It
  draws code points from U+0000 to U+10FFFF without surrogates, as the other
  targets do.

## [0.36.5] - 2026-11-27

### Added

- The Go host builds for Windows (`windows/amd64` and `windows/arm64`):
  Windows paths reach the core as POSIX paths with the drive first
  (`/C:/Users/me`), programs are found with `PATHEXT` and batch files run
  through `cmd.exe` with the quoting of `templates/npm/spawn.mjs`, linear
  memory is reserved with `VirtualAlloc`, and consoles get virtual-terminal
  output. It is cross-built and unit-checked, not yet verified on Windows
  hardware. The `go-windows-cross` CI step vets and test-compiles it for both.
- An `embedcore` build tag compiles the core into the Go host and checks it
  against the pinned SHA-256 at start-up, so the executable needs no network.
  `tools/build-go-host.sh --platform <platform>` builds it reproducibly into
  `.artifacts/go-host`.
- `tools/go-toolchain.json` pins the Go toolchain (version, URL and SHA-256
  per platform) that packages fetch to build the Go host locally.
- The `lawspec` pip package (`hosts/python`, built by `tools/package-wheel.py`):
  deterministic platform wheels for macOS and Linux (the native build with the
  native Canon bundle) and Windows (the Go host), and a source distribution
  whose in-tree build backend builds the Go host with the `go` on `PATH` or a
  pinned, verified toolchain (`tools/go-toolchain.json`). `lawspec-dev bump`
  keeps its version, and the `python-package` CI step tests it. See
  [Install from PyPI](docs/how-to/install-python.md).
- Maven and Gradle: Windows platform jars `dev.goforge:lawspec-windows-x64` and
  `lawspec-windows-arm64`, carrying `lawspec.exe`, the Go host, and no native
  Canon bundle. The launcher accepts Windows, unpacks into
  `%LOCALAPPDATA%\lawspec\jvm` and sets no POSIX permissions there.
  `stage-native.sh` stages six platforms, checks the PE format and records a
  platform without Canon in `natives.properties`. Cross-built and unit-checked;
  not yet verified on Windows hardware.
- On a platform with no jar, the launcher and both build plugins build the Go
  host locally instead of failing: the `go` on the `PATH` if it meets the pin
  in `tools/go-toolchain.json`, else the pinned archive, verified by SHA-256.
  The result is cached per LawSpec version.
- `make release-bundle` (`tools/release-bundle.sh`) assembles everything a
  release publishes into `.artifacts/<version>/release/`: the ten npm
  packages, the Maven staging repository (six platform jars and the Gradle
  plugin), the six wheels and the sdist, the Windows Go hosts, and a
  `manifest.json` of SHA-256 digests, with the same files in one
  `lawspec-<version>-release.tar`.
- `make publish` (`lawspec-dev publish [--version vX.Y.Z] [--targets
  github,npm,maven,pypi,go] [--check]`) publishes a release tag to every
  channel from the bundle: the GitHub release's, the worktree of the tag's, or
  one rebuilt from the tag. The bundle is verified against its manifest and
  the records committed at the tag before use. Each channel checks first and
  is idempotent: it skips what is published and identical, and fails with a
  code (`NPM_VERSION_MISMATCH`, ...) on anything published but different.
  `--check` reports what would be done and publishes nothing. GitHub releases
  go through the REST API, never the `gh` CLI. See
  [Release LawSpec](docs/how-to/release.md).

### Changed

- `lawspec learn` serves `core.wasm.gz` without a `core.wasm` beside it (it
  only compares the two when both are there), and the pip wheels leave
  `core.wasm` out: the largest wheel drops from 98.6 to 82.2 MiB, under PyPI's
  100 MiB limit.
- The GitHub release carries one asset per bundle file plus `manifest.json`
  (names in the manifest's new `asset` field) instead of a 1.7 GB tar, which
  GitHub's 2 GiB asset limit made fragile. `make release-bundle` no longer
  writes the tar.
- `lawspec-dev publish` publishes the npm, Maven, PyPI and Go channels through
  `ax publish --npm|--mvn|--pypi|--go` (ax v0.27.0 or newer) in a worktree of
  the tag, and `assayxport.toml` is schema 2 and lists every channel. The
  direct `npm publish` loop and the twine upload are gone.

- The core chooses which Canon runs, the same way for every host. A host
  reports what it found (the `LAWSPEC_CANON` bundle, a native
  `@goforgedev/canon-<platform>` package, `node` and its version, a ricestax
  package or a cache to download one into), and the core picks the native
  provider, else the node-hosted ricestax provider (Node 22 or later), else
  "unavailable" with the reason, such as "Canon on Windows needs Node 22+ (or
  WSL)". `lawspec doctor` prints the provider and the reason. The Go host can
  now use the node-hosted provider on Windows: the core downloads
  `ricestax@0.4.3` from npm into the user cache and checks its SHA-256. The
  npm host reports instead of choosing, and the core runs `canon.exe` from a
  bundle on Windows.
- For contributors, LawSpec checks its canonical format with canon 0.2.6, and
  the native Canon bundles are built from it. A file not yet committed is
  reported, informationally, instead of failing the `canon` step, and
  `make canon-diff` (or `lawspec-dev canon check --base <rev>`, `--staged`,
  `--unstaged`) reports only the findings on what changed.

### Fixed

- `check` and `generate` audit a program's definitions once per run again.
  The audit's cache recognised definitions by their place in memory, and
  each compiler stage builds its own copies, so every stage audited the
  whole program again; it now compares their contents. Fourier-Motzkin
  elimination in refinement proofs removes duplicate bounds and counts each
  variable's bounds in near-linear time instead of quadratic, with the same
  elimination order and the same verdicts. On a 6-unit, 13,230-line project
  a cold native `generate` went from 4,323 s to 876 s, writing the same 207
  files; peak memory rose from 5.1 GB to 6.3 GB.
- On BEAM, generating values of a restricted recursive type with witnesses is
  fast again. Since 0.35.0 the cache of each type's minimum size was keyed on
  every witness part the generator seeds from, which it never reads, so each
  lookup hashed them all: a 65-level witness took 2.9 s instead of 0.4 s.
- The WebAssembly core and the host component are built with `-fno-float-in`.
  GHC 9.14.1's float-inwards pass, which builds them, can miscompile: Core
  Lint finds a binder and its occurrence with different types in the
  compiler cache's eviction, which runs once the cache passes its budget. The
  native compilers, built with GHC 9.10.3, were not affected.

## [0.36.4] - 2026-11-24

### Fixed

- The npm CLI on Windows passed native paths (`C:\...`) to the core, which
  rejects them as not absolute. It now maps them to the core's form
  (`/C:/Users/me`, and `//server/share/dir` for a UNC path) in the
  invocation, the Canon paths and every file or process request and
  response, the convention every host follows.
- The npm host started programs without PATHEXT resolution or the `cmd.exe`
  route for `.cmd` and `.bat` files, so a tool such as `mvn.cmd` could not
  start on Windows. It now uses the same starter as LawSpec's other tool
  launches, and the package ships `spawn.mjs`.

Both fixes are checked against Windows path and quoting rules on macOS, not
yet on Windows hardware.

### Changed

- The macOS native compilers and Canon bundles run on macOS 13 and later.
  They declared macOS 26 as their minimum, because their dependencies were
  compiled for the build machine's macOS. The build now targets macOS 13
  with every dependency compiled for it, and checks the result.

## [0.36.3] - 2026-11-22

### Fixed

- Typed Rust lays out a method chain that ends in a call to a `match` as
  rustfmt does, such as `1 + itemLines item.children`, so the generated code
  passes `rustfmt --check`. The mutual-recursion example uses that form
  again, and its Rust suite checks it. A case that only returns a field
  clones it once instead of twice.

## [0.36.2] - 2026-11-20

### Changed

- The Canon bundles (`@goforgedev/canon-<platform>`) carry canon 0.2.5, which
  reads Haskell foreign imports with the `capi` calling convention and lambdas
  over variables spelled like `\cases`, and skips every path git ignores. Rice's
  Tax stays at 0.4.3, which accepts any canon 0.2.x.

### Fixed

- For contributors, `lawspec-dev ci --only a,b` runs the steps matching `a` or
  `b`, as the contributing guide says, instead of looking for one step named
  `a,b`.
- Native authoring advice no longer reports a plain Go import (`import "fmt"`)
  as unresolved import syntax; only an import spec without a readable path is.
- Native authoring advice resolves the imports generated projects make, so
  `advise` stops reporting identity resolution as incomplete for them:
  members of generated runtime modules (`lawspec.runtime.LawSpecRuntime.Value`,
  `crate::lawspec_runtime::Decimal`), packages and Python packages
  (`import lawspec`), the Swift `App` module, Go standard-library paths
  (`math/big`, `sync`), more of the Python and Swift standard libraries, and
  the property-testing libraries generated tests use. An import nothing
  supplies is still reported.
- The Gradle plugin's release staging command passes
  `-PlawspecRepository=$PWD/../target/central-staging`, so Gradle finds the
  staged `dev.goforge:lawspec` at the release version
  ([Install the Gradle plugin](docs/how-to/install-gradle.md#publish-a-release-owner)).
- The Gradle plugin's task declares itself untracked with `@UntrackedTask`, so
  the plugin's own build passes Gradle 9.9's plugin validation.
- canon ignores the Perl email oracles, and verdicts on removed code are
  dropped (all were pending).
- The contributor setup installs Learn's formatters before `make generate`.

## [0.36.1] - 2026-11-19

### Added

- `lawspec reference [<name>]` prints the references the LawSpec skills read:
  the authoring guide, compiler inventory, library reference, reusable law
  source and course, from the installed package.

### Changed

- GoForge's assayxport publishes the Maven packages, as it does the other
  `dev.goforge` artifacts. The release profile no longer signs or uploads:
  it deploys the nine artifacts, with sources and javadoc, unsigned to
  `hosts/jvm/target/central-staging`, and `ax publish` (configured by the new
  `assayxport.toml`, whose version `lawspec-dev bump` keeps) checks their
  POMs, signs them, and uploads and publishes one bundle. See
  [Install from Maven](docs/how-to/install-maven.md#publish-a-release-owner).
- The Gradle plugin `dev.goforge.lawspec` is published to Maven Central, as
  `dev.goforge:lawspec-gradle-plugin` with its plugin marker, in the same
  bundle as the Maven packages, instead of to the Gradle Plugin Portal. Add
  `mavenCentral()` to `pluginManagement { repositories { } }` in
  `settings.gradle.kts` to apply it by id. See
  [Install the Gradle plugin](docs/how-to/install-gradle.md).
- The repository keeps no build output in Git. Everything `lawspec-dev
  generate` writes (the npm package's scripts and tests, `tools/*.mjs`, the
  component and editor scripts, the course), `lawspec.cabal` and the skill
  references are ignored; run `make generate` after cloning. Every `make` task
  that reads them, and every CI step, runs it first.
- The runtime sources, bundled examples and Unicode tables are embedded at
  compile time by Template Haskell, instead of through generated Haskell
  modules.
- The LawSpec plugin's skills hold only their instructions and print their
  references with `lawspec reference`, so they always match the installed
  compiler. `.agents/skills` links to the plugin's skills.

### Fixed

- The CLI stops quietly when the program reading its output closes early
  (`lawspec reference library.md | head`), instead of failing with `EPIPE`.

## [0.36.0] - 2026-11-18

### Added

- LawSpec for Go: the module `goforge.dev/lawspec` (`hosts/go`, tagged
  `hosts/go/vX.Y.Z`) is a pure-Go host, with no cgo, that runs the LawSpec
  core under [wazero](https://wazero.io).
  `go install goforge.dev/lawspec/cmd/lawspec@v0.36.0` installs the
  `lawspec` command, and the `lawspec` package (`lawspec.New` with
  `WithCore`, `WithCanon`, `WithStdio` and the other options) embeds it.
  wazero's compiled code is cached in the user cache directory. See
  [Install the Go host](docs/how-to/install-go.md).
  ref:DEC-host-effect-abi
- The Go host downloads its core. The host-effect core is over 100 MB, past
  GitHub's file limit, so the Go module no longer embeds it: on first use
  `lawspec.New` downloads this release's npm package `@goforgedev/core`
  (`LAWSPEC_CORE_REGISTRY` names another HTTPS registry), runs it only if its
  SHA-256 is the one `hosts/go/internal/core/pin.go` records, and keeps it in
  `lawspec/core/<version>` under the user cache directory.
  `tools/package-core.sh` packs the package, and `make wasm` writes the pin.
  ref:DEC-go-core-download
- A native Canon ships with every host, and the core always spawns it, so
  no `lawspec project` command falls back to the Node CLI any more. The core
  sets Canon up itself, as Rice's Tax's setup does (the same
  `.ricestax/` presets, `canon.yaml` and ledgers, byte for byte), and runs
  the shipped Canon for `status` and `validate` when `CANON` is unset. Hosts
  pass it in the invocation's new `"tools"` member (an ABI 2 addition).
  `tools/build-canon.sh` builds it reproducibly from pinned canon and Rice's
  Tax releases, in lockstep: canon 0.2.3 (tag v0.2.3) with the presets of
  Rice's Tax 0.4.3 (tag v0.4.3), which the npm package now pins in place of
  ricestax@0.3.2 (Canon 0.1.0). The JVM platform
  jars carry it (verified by SHA-256 like the binary, exposed as
  `LAWSPEC_CANON`), the Go host takes it with `lawspec.WithCanon` or
  `LAWSPEC_CANON` or, without either, has the core download this
  release's `@goforgedev/canon-<platform>` package into the user cache and
  verify it against the SHA-256 the build records
  (`lawspec-dev canon-packages --record`), and `tools/package-canon.sh` packs
  `@goforgedev/canon-<platform>` for npm, which the Node host prefers over
  the ricestax package. ref:DEC-native-canon
- LawSpec on the JVM, natively: `dev.goforge:lawspec-<platform>` jars
  (darwin-arm64, darwin-x64, linux-arm64, linux-x64) each hold
  `lawspec-native` for one platform, and `dev.goforge:lawspec` is a launcher
  with no logic: `java -jar` finds this platform's jar, unpacks the binary
  into the user cache, refuses it unless its SHA-256 matches the launcher's
  manifest, and runs it with the arguments, environment and standard
  streams passed through. Its compiler API mirrors `createCompiler()`, each
  call a run of the new `lawspec-native --api <method>`.
  `dev.goforge:lawspec-resources` carries the Learn site for `lawspec
  learn`. `hosts/jvm/stage-native.sh` stages a platform's binary; only the
  darwin-arm64 jar is built so far, since GHC does not cross-build it.
  ref:DEC-jvm-native-host
- `dev.goforge:lawspec-maven-plugin`, with a goal for every command,
  `generate` bound to `generate-sources` and `check` and `test` to
  `verify`, each with a skip switch, a `config` parameter and per-goal
  flags; and the Gradle plugin `dev.goforge.lawspec` (Java, configuration
  cache safe), with `lawspec<Command>` tasks, `lawspecGenerate` before
  `compileJava`, `compileKotlin`, `compileGroovy` and `compileScala`
  (`generateBeforeMainCompile`), and `lawspecCheck` and `lawspecTest` in
  `check`, each switchable in `lawspec { }`. Both resolve the platform jar
  themselves, and both add the directories `lawspec generate` writes into
  (a target's `:generated-source-dir` and `:generated-test-dir`, as `lawspec
  describe --json` reports them) to the build, so neither
  `build-helper-maven-plugin` nor task ordering by hand is needed
  (`addSourceRoots` switches it off). `lawspec doctor` accepts the bound
  `generate` goal in place of build-helper's executions.
  Release profiles prepare signed Central Portal and Plugin Portal
  publications; nothing is published. ref:DEC-maven-central-coordinates
- Host parity runs the JVM launcher as a fourth host, and `lawspec-dev ci`
  gains `hosts-jvm`, `hosts-jvm-maven` (a sample Maven project through `mvn
  verify`) and `hosts-jvm-gradle` (TestKit functional tests and a sample
  Gradle project through `gradle check`).
- The host-effect ABI gains `rename` (`from`, `to`), POSIX rename(2) within
  one file system, which needs write access to both paths and is guarded as
  `remove` is. It also gains an optional `permissions` field (the bits
  `0o7777` covers) on `write` and `mkdirs`, applied as open(2) and mkdir(2)
  apply a creation mode, and on the `stat` reply. Both are added within ABI
  2, so older requests decode unchanged. The native interpreter, the
  in-memory fake and the Node and Go hosts provide them, and the
  conformance suite checks them.
- The host-effect invocation gains an optional `resources` directory, the
  package resources a host ships, which `lawspec learn` serves; the Node
  host sends its legacy package's directory, and the Go host and
  `lawspec-native` send `LAWSPEC_RESOURCES` when it is set. `serve` reports
  a port in use as `already-exists`, and every host passes any visible-ASCII
  request target on as received (a malformed percent escape included) and
  answers `400` to any other, as Node's parser does; the Go host now reads
  the request line itself. The conformance suite checks both.
- `tools/learn-compiler.mjs` writes `npm/core.wasm.gz` (Node's level-9
  gzip of `npm/core.wasm`, the bytes `lawspec learn` served) from
  `tools/wasm.sh` and `tools/learn-build.mjs`. The bytes are that Node's
  zlib output, equal to what the legacy CLI serves only under the same
  Node build.
- LawSpec's own checks test each law of the list operations on sample
  functions besides proving it: integers, text, a map that sends every
  element to one value, steps whose result depends on order, and functions
  that fail on some elements. Each law runs on every small input both through
  the evaluator's operations and through the definitions the proofs are
  about, and a deliberately wrong filter definition is shown to be caught.
  See [the laws of the list operations](docs/reference/language/sequences.md#the-laws-of-the-list-operations).

### Changed

- The native fact extractor tests no longer use the frozen Tree-sitter corpus
  (`test/fixtures/authoring-facts`, 3.8 MB, removed). Hand-written expectations
  for each language and invariants over the repository's native sources replace
  it.
- The npm package's `lawspec` is the Node host of the LawSpec core: every
  command runs in `host-core.wasm`, which the package now ships, and the
  host only performs the effects it asks for. There is no fallback to the
  legacy Node CLI, which is removed (see Removed). On darwin and Linux the
  host runs the optional `@goforgedev/canon-<platform>` package for
  `lawspec project`; `ricestax` stays an optional dependency for platforms
  with no native Canon (Windows). `@modelcontextprotocol/server`,
  `edn-data`, `tar` and `zod` are no longer installed with the package.
  `tools/hosts.sh parity` compares every host with `lawspec-native`, which
  matched the legacy CLI on every case before it was removed.
  ref:DEC-haskell-application-port
- `lawspec learn` runs under the host-effect core, the last command to
  leave the legacy CLI: the core checks the packaged assets, listens on
  loopback through `serve`, and answers each request as learn.mjs did
  (the URL parsed as Node's `URL` parses it, `decodeURIComponent`,
  `path.join`, `realpath` inside the site, the same statuses, types and
  headers), one request at a time. It serves `npm/core.wasm.gz` instead of
  gzipping `npm/core.wasm` on the first request, and refuses to start when
  that file is missing or older than `core.wasm`. It stops on `SIGINT` on
  every host, as before.

- `lawspec lsp --stdio` and `lawspec mcp` run under the host-effect core,
  reading their requests through the host's `input` effect and calling the
  compiler in-process, with the legacy servers' replies byte for byte. Each
  server handles one message before reading the next, so replies come in
  the order requests came: where the MCP SDK answered a fast request before
  a slow tool call, and dropped requests still running when standard input
  ended, the core answers every request it read, in order, and the language
  server stops at `exit` instead of also handling messages already read
  after it. The MCP server speaks the 2025 protocol revisions; an opening
  message claiming the 2026-07-28 envelope is served as a 2025 message.
- `lawspec evidence` runs under the host-effect core with the legacy CLI's
  output and exit codes: every obligation by status, the harness plane,
  attested environments and the native conformance `lawspec test` recorded.
  `lawspec explain` reads that native evidence there too. A recorded native
  attempt matches only results recorded under the same host, since result
  keys name the host that ran the core. Result files are read in sorted name
  order, where the legacy CLI read them in directory order.
- `lawspec mutate` runs under the host-effect core with the legacy CLI's
  output, exit codes and report. Each mutant's project copy is made through
  the host's file effects in a scratch folder of the temporary directory
  (`lawspec-scratch/lawspec-mutate-*`) and removed afterwards, and each test
  run is the ported `lawspec test` run in the same process instead of a
  child Node process. `--mutation-timeout` bounds the processes a test run
  starts (one still running at the deadline is killed, and none starts
  after it), where the legacy CLI killed the whole child, so time spent
  compiling in the core is not counted.
- `lawspec project validate` produces its proof and native rows by running
  the ported `lawspec prove` and `lawspec test` in the same process, where
  the legacy CLI ran them as child processes; the rows are unchanged. A
  compiler entry already in memory is now also stored in a cache directory
  a later request names, as a separate run would store it.
- `lawspec test` runs under the host-effect core (`lawspec-native`, the Node
  and Go hosts) with the legacy CLI's output, exit codes, result cache,
  failure database and JUnit report. A recorded result is keyed by the host
  that ran the core (its kind, its version and the core's digest) instead of
  the Node binary and SDK files, so a result recorded under one host runs
  again, not reused, under another. The BEAM coverage collector's scratch
  folder is made inside the coverage folder instead of the system temporary
  directory.
- `lawspec fetch`, `update`, `init` and `package`, and Git and archive
  contract packages for every command that resolves packages, run under the
  host-effect core with the legacy CLI's output, exit codes, lockfiles,
  package cache and archives. The core reads and writes tar and gzip itself
  (`LawSpec.Archive.Tar` and `LawSpec.Archive.Deflate`, zlib 1.2.12's level-6
  deflate), so a packed archive is byte-identical to node-tar's over vanilla
  zlib, and an unpack refuses absolute paths, `..` components, links,
  devices and FIFOs. As in the legacy CLI, a cache entry (an unpacked
  archive, or a Git remote's bare repository) is prepared in a temporary
  directory inside the cache and renamed into place, so a repository left
  without `HEAD` is reported as an initialization that did not complete.
  Packed files keep node-tar's portable mode (0755 for an executable, 0644
  otherwise), and unpacked files and directories get the archive's modes as
  node-tar's extract gives them. The hosts download archives over HTTPS
  only, so a loopback `http://` archive the legacy CLI accepted is refused,
  and unpacked files keep the time they were written rather than the
  archive's modification times.
- `lawspec project` and `lawspec examples` run under the host-effect core
  with the legacy CLI's output, exit codes and files. `project adopt` writes
  `lawspec.edn` and a starter unit beside an existing Canon configuration,
  and every check before anything is written is the core's own; `project
  status` and `validate` report Canon, the mandatory definition checks and
  the selected verification, and run the canon executable `CANON` names. The
  bundled examples are embedded in the core (`LawSpec.App.ExampleSources`,
  which `lawspec-dev generate` writes from `examples/`). Canon's setup and
  Canon checks without `CANON` run the Canon each host ships (above).
- A list `foldLeft` or `foldRight` in a checked definition runs as typed
  native code on every target, as list `map` and `filter` do since 0.35.1:
  one walk of the list with the accumulator in a local, or the language's
  own fold.
- A `check` of a project with mappings compiles once instead of twice when
  its mappings, and the units they import, are unchanged since the last
  check. The selection of derived inverses is kept in the cache directory,
  keyed by those sources, and the compile confirms it: if it ever differs,
  or the compile fails, the selection is derived afresh, so diagnostics are
  what the two-pass compile reported. A warm `check` of a 7-unit project
  with mappings went from 9.7 s to 6.9 s natively.
- A response for a program that folds case no longer carries the Unicode
  table's definition bodies (about 17 MB). The case-fold provider's
  definitions keep their `owner`, `id` and `arguments` and carry
  `bodyOmitted: "compiler-owned"` in place of `body`.

### Removed

- The legacy Node CLI and the modules only it used leave the npm package,
  with the `lawspec/proof` export (`proveWithZ3`, `proofTaskFingerprint`;
  `lawspec prove --json` prints the same result) and the `lawspec/component`
  export (`lawspec describe` and `lawspec.edn` are the interface). The
  compiler API, `createCompiler` from `lawspec`, is unchanged.
  ref:DEC-haskell-application-port

### Fixed

- `lawspec-native` renders parse errors and request errors as the
  WebAssembly core does. Stack resolved megaparsec 9.7.0 and aeson 2.2.5.1
  from the LTS snapshot while `wasm/cabal.project.freeze` pins 9.8.2 and
  2.3.2.0, so the native build counted a newline or control character in an
  error's span as a column (one caret too many), listed other expected
  items, could report a different alternative's failure, and spelled
  aeson's control-character error "Unespected". `stack.yaml` now pins
  megaparsec, aeson and text-iso8601 to the freeze's versions, and the
  `fmt-parse-error-carets` parity case and a parser-diagnostics test pin the
  rendering.
- Reach is counted on every program target: Go, Haskell, Rust, Kotlin,
  Groovy, Clojure, Erlang, Elixir, Gleam, F#, C#, Swift and Prolog report
  `n of m generated cases reached the consequence` for a guarded law, and a
  law no generated case reached is `vacuous`, as on Java, JavaScript,
  TypeScript, Python and Scala. Before, they said `reach unknown`.
- The `vacuity` and `vacuity-sampled` acceptance suites have adapters for all
  18 targets and run on all of them in `lawspec-dev ci`. A suite's
  `suite.json` can name another suite's `"adapters"` to share them.
- Swift's typed code puts an `if`'s brace after a condition that is a call
  spanning several lines (`) {`), as swift-format does, rather than on a line
  of its own.

## [0.35.1] - 2026-11-17

### Changed

- A list `map` or `filter` in a checked definition runs as typed native code
  on every target, instead of sending the whole definition, and every
  definition that calls it, to the dynamic path. Each walks the list once,
  with no stack per element.
- The repository no longer keeps the built compiler core, `npm/core.wasm`,
  or its JavaScript glue, `npm/core_jsffi.js`, in Git. `make wasm` builds
  both from the Haskell sources. The npm package still ships them.

### Fixed

- Swift: a definition that calls itself inside a `map`, `filter` or `all`
  closure no longer becomes a loop that `continue`s from inside the closure,
  which did not compile.

## [0.35.0] - 2026-11-16

### Added

- A definition may take a function as a parameter, `(f :: a -> b)`. A call
  names the function (a definition, a partial application or a composition),
  and the compiler makes one first-order copy of the definition per function
  named, so generated code and proofs never hold a function value. See
  [a definition that takes a function](docs/reference/language/definitions.md#a-definition-that-takes-a-function).
- `prelude.foldLeft`, `prelude.foldRight` and `prelude.concat` fold and join
  lists on every target. See
  [folding a list](docs/reference/language/sequences.md#folding-a-list).
- A definition may require `Filterable`, `Foldable` or `Appendable` of a type
  variable, as it may `Mappable`, and then filter, fold or append values of
  any instance.
- The built-in unit `lawspec.instances` states what each list operation means
  as an ordinary recursive definition (`mapList`, `filterList`, `foldLeftList`
  and the rest). The `native-agreement` acceptance suite tests, on every
  target, that the target's own loop gives the same result. See
  [what the list operations mean](docs/reference/language/sequences.md#what-the-list-operations-mean).

- The built-in unit `lawspec.instances.laws` states the laws of the list
  operations (map, filter, the folds, all, any, length, `++` and how they
  combine) over element types and functions the solver knows nothing
  about. LawSpec's own
  checks prove each of them with Z3. See
  [the laws of the list operations](docs/reference/language/sequences.md#the-laws-of-the-list-operations).

- A proof by induction can cite a law of the list operations by name
  (`prove by induction on xs using "|map distributes over append|`), with no
  import. LawSpec restates the law for the functions your law writes at its
  map, filter, all and fold calls. The laws are proved once by LawSpec's own
  checks, and a receipt for each proof ships with LawSpec; a citation is
  accepted only while its receipt matches. Proof tasks list these citations
  as `induction.capabilityLaws`, and give the names an induction's evidence
  is to cite, already worded, as `induction.citing`.

### Changed

- The solver no longer unfolds a recursion to learn that a list (or other
  data) of unrestricted values is well formed, which let Z3 time out on
  some induction steps.

- The solver reasons about `prelude.map`, `prelude.filter`, `prelude.all`,
  `prelude.any`, `prelude.contains`, the folds, `prelude.concat`, and
  `prelude.length` and `++` on lists, through each operation's definition in
  `lawspec.instances`: by unfolding on a list that is written out, and by
  induction over any list. These laws were reported unsupported before.
- The solver takes a record with a `Rational` or `Decimal` field, and a
  wrapper with a type parameter whose rule calls a list operation. A proof
  about such a record covers every value the field can hold; a law that
  claims some value exists states that the field is exact.
- The solver states a law over an enumeration once per value, and defines a
  definition whose only argument is `Unit` once per script. A law that reads
  a table chosen by an enumeration's value is then proved by evaluating it.
- The solver decides whether a text is blank: `prelude.trim text` compared
  with the empty text, or its length with zero. A wrapper of nonblank text
  is then a type the solver takes. `prelude.trim` as a value is still
  unsupported there.
- The kept-values store no longer derives its folder from the failure
  database's path. `lawspec test` gives every native test command
  `LAWSPEC_FOUND`, the absolute `<project>/.lawspec/found`. A test run
  directly (`mvn test`, `cargo test`) finds the store the same way on every
  target: the nearest `lawspec.edn` in the working directory or a parent
  directory, and `.lawspec/found` beside it. With neither the variable nor a
  `lawspec.edn`, it neither records nor reads kept values.

### Fixed

- A kept case that fails its law now counts as used in the store on every
  target, as the failure passes through, instead of leaving the store
  unchanged. The failure is still reported.
- The reference no longer says the Prolog target keeps no values. Its tests are
  the Python target's tests, run through Janus, so it records and replays kept
  values; the kept-values acceptance suite runs on Prolog.
- A law whose input a harness strategy draws from part of its type no longer
  replays a kept value another law recorded, which could fail the law with a
  value its strategy never draws. Such a law neither records nor replays kept
  values; a plain `any T` strategy still does.
- In a browser and in Learn's lessons, the JavaScript runtime has no
  kept-values store instead of failing every kept-values test with
  "Cannot read properties of undefined".
- Checked definitions that call each other as the last thing they do no
  longer run out of stack on long chains: the typed fast path joins such a
  group into one loop on every target. F# keeps every tail call a tail call.
  The `deep-recursion` suite checks a 200,000-deep chain on all 18 targets.

## [0.34.1] - 2026-11-16

### Added

- Kept values. A run that draws a case holding a value of a restricted type
  records its inputs in the wire encoding under `.lawspec/found`, keyed by a
  hash of the definitions the inputs reach, restrictions included. Later runs,
  on any target, run the kept cases as extra cases of their law after
  checking each against the current restrictions, and drop one that fails.
  `:generation {:kept-values 16}` in `lawspec.edn` sets how many a key keeps
  (the most recent); 0 turns the store off. The store never replaces the
  compiler's own value of each restricted type. The wire descriptors of a
  law's inputs now cover restricted types and generic types applied to
  arguments, for this store only.
- The Learn course has a seventh lesson, "Practice: bind a generator for a
  rare value". A law over a request holding an ISBN-13, whose check digit
  random numbers almost never get right, is refused for want of a value; the
  lesson repairs it with an example and with a generator that computes the
  check digit, in F#, TypeScript and JavaScript, and shows a wrong check digit
  being caught.

### Changed

- Haskell and JavaScript/TypeScript tests draw half their integers between
  -128 and 127. A wide range alone held almost no small value, so a
  restriction to small numbers (`value >= 0 && value <= 100`) refused nearly
  every draw. A law's cases for a seed differ from those of 0.34.0 on these
  targets.
- A law is refused at generation when its input can hold a restricted type
  that no value was found of (`no value of <type> found by the boundary
  search or in 1000 sampled values`). Until now only the input's own type was
  checked; a restricted type under one constructor of a sum, in a `List` or in
  a `Maybe` could have no witness, and the law passed on the cases without it.
  The compiler now finds a value from the law's examples, from the boundary
  search of the type, or from a fixed sequence of a thousand sampled values,
  and adds an input holding it to the law's boundary cases on every target.
  Give the law an example whose input holds a value, or bind a generator, when
  it finds none. A specification that relied on a lucky draw is now refused.
  The same holds when the boundary search of the input itself fails: the
  law's examples, the type's own search and the sampled values are tried
  before the law is refused, and the refusal is this message rather than
  `constructor field boundary search exhausted`. An input drawn from a harness
  strategy (`use`), search or witness is never refused: the generator makes
  its values, and the compiler adds boundary cases only where it can find them.
- On the BEAM, .NET and Swift runtimes a restricted type inside a law's input
  takes a value from the law's witnesses when its own draws are all refused.
  These runtimes mixed witnesses in only for the input as a whole, so a
  nested type that only a witness has a value of failed the law.
- A restricted type with no witness that a runtime's probe finds no value of
  at the law's whole budget fails the law on the JVM, Kotlin, Scala, Go,
  Python (and Prolog), Rust and JavaScript/TypeScript runtimes.
- `make package` and `make release-check` run `lawspec-dev integrity`, which
  refuses a staged core or host component that differs from what
  `npm/build.json` records, and `make package` builds the lesson assets
  again. The package ships build outputs that git ignores, and a worktree
  that had not rebuilt them packed a stale copy.

### Fixed

- The Learn browser runner defines `process.once` and
  `process.getBuiltinModule`, so a law over generated records no longer fails
  with "process.once is not a function" or "process.getBuiltinModule is not a
  function".
- A law could pass without ever drawing a value of a restricted type it has
  no literal of. On Rust, Haskell, JavaScript and TypeScript a restricted
  integer under a `List` or a `Maybe` (`List Percent`) was drawn only as an
  empty list or an absent value: the Rust and JavaScript/TypeScript runtimes
  filtered the law's whole input, so one refused element refused the case,
  and the Haskell and JavaScript/TypeScript integer ranges held no small
  value. These runtimes and Python's now draw a restricted type's values
  through its restriction where they stand, and Python and Rust probe the
  budgets no witness fits, as the JVM, Kotlin, Scala, Go and
  JavaScript/TypeScript runtimes have since 0.34.0.
- On Elixir a restriction that no small integer meets (`prelude.rem value 16 =
  5`) failed with `FilterTooNarrowError`: StreamData draws every attempt of a
  filter at one size. Each quarter of the attempts now gets a larger size.
- A probe that found no value of a restricted type removed its constructor
  from every case without saying so when the restriction was one that draws
  seldom meet. A probe is now believed only when a probe at the law's whole
  budget finds a value, or a witness shows one.
- Generated Swift put the brace of a parameterless function on a line of its
  own when its signature was too long even without the brace (a codec of a
  type with a long unit name); `swift-format` breaks inside the result
  type's angle brackets, and the generator now does.
- Generated Rust tells two units' types of one name apart with a number
  (`Label_2`), which the `non_camel_case_types` lint refused; the declaration
  now allows it.
- Generated Python wrapped `lsf_length(...)` around a call too long for the
  line in a way `ruff format` changes.
- The `nested-refinements` acceptance suite runs on every program target,
  under three fixed seeds besides the run's own (`"seeds"` in a suite's
  `suite.json`), with laws and mutants for each shape of a restricted type
  that no law writes a value of.
- A field restriction that calls a recursive function is refused with a message
  naming the function and saying why, not "unknown value".
- A definition over `Whole` runs as typed code in Python, JavaScript and
  TypeScript, so its tail calls loop there too.

## [0.34.0] - 2026-11-14

### Added

- `lawspec init --name <name>` names the project in the build files `init`
  creates, and `--group <id>` gives the Maven `groupId`, the Gradle `group`
  or the start of the Go module path (Java, Kotlin, Groovy and Go targets).
  The compiler writes the one name the way each target does (`billing-service`
  in `package.json`, `Cargo.toml`, `pyproject.toml` and `pom.xml`,
  `billing_service` for the Erlang, Mix and Gleam applications,
  `BillingService` for .NET and Swift), moves it off a leading digit or a
  reserved word, and refuses a name it cannot write. See
  [project name](docs/reference/cli.md#project-name).
- Record rules. A record's rules are the restrictions its fields carry,
  split at `&&`, and named rules of the whole record (`rule <name> is
  <condition>` after its fields). Each has a stable id: `<field>.<suffix>`
  (`age.min`, `code.maxLength`, `plan.oneOf`), a name given with `as`, or the
  rule's name. Naming `validateR`, `violationsOfR`, `draftOfR` or `RDraft`
  for a record `R` generates them: the validator takes a draft and returns
  the record or every `Violation` (rule id, field, message). An example may
  end `fails with <rule id>`. LawSpec adds a law that every record passes its
  validator and, per field rule, a law that breaking it alone is reported as
  it alone; a rule of the whole record needs such an example. Run on Java,
  JavaScript, TypeScript and Python; other targets were not run.
- Named formats: `v matches format email`, `rfc822Address` and `uuid`.
  `email` is one mailbox in ASCII with a domain of at least two labels (or
  an IPv4 address in brackets), at most 64 characters before the `@` and
  254 in all. It accepts nothing Email::Valid 1.204 refuses (`fqdn` on,
  network checks off) and is narrower in six documented ways: no comment,
  display name, white space, control character, loose IP literal or quoted
  string beside other words. `rfc822Address` accepts exactly what `valid()`
  of Perl's Mail::RFC822::Address 0.3 accepts: any RFC 822 address,
  comments included. Its comment pass (`prelude.rfc822Uncommented`) is a
  primitive of the Java, JavaScript, TypeScript and Python runtimes; other
  targets refuse the format with `target-unsupported`. Both are checked
  against the modules on recorded vectors.
- Masking: `masking R is <field> shown as hidden | last <n> | email | digest
  | hash ... end masking` generates `maskedR` and `maskedRDraft`, shows masked
  fields through their masks in violation messages, and adds a law per
  masked field that what the mask hides appears in no rendering and no
  message. On Java, JavaScript, TypeScript and Python a record with a
  masking block also renders itself masked (`toString()`, `util.inspect`,
  `repr()`), with the real text behind `toUnmaskedString()` or
  `unmasked_repr()`; the output of a failed generated test shows `***` for
  every masked field; and `hash` shows a keyed BLAKE3-256 digest under a key
  the application sets at start (`LawSpecMasks.setMaskHashKey`,
  `setMaskHashKey`, `set_mask_hash_key`). No key is generated or embedded, and a rendering without
  one throws. Java also gets `LawSpecMasked.of` for logging arguments and a
  Logback converter, generated in `lawspec-logback/` outside the compiled
  sources. Fields, accessors and serialised forms are never masked. Other
  targets mask `maskedR` and messages only, and generation warns
  `target-unsupported` for each masked record. Log4j 2 has no converter.
- The masks are named functions: `maskStar`, `maskLast`, `maskEmail`,
  `maskHash` and `maskHashBlake3`, in a specification (`prelude.maskStar`)
  and in the Java, JavaScript, TypeScript and Python runtimes in each
  language's casing (`LawSpecMasks.maskHash`, `maskHash`, `mask_hash`).
  `maskHash` is `maskHashBlake3` in this version; a change of the default
  algorithm will be a breaking change. `shown as hash blake3` names the
  algorithm in a masking block. In a specification the hash takes its key,
  `prelude.maskHash key text` with a key refined to 32 bytes, and naming
  `maskedRWith` generates `maskedRWith key r` and `maskedRDraftWith key
  draft`, in which hashed fields show their hashes. The runtimes also have
  `maskHashWith(key, text)`. Half of a surrogate pair, which a Java or
  JavaScript string can hold, is hashed as U+FFFD by the runtime functions.
- `shown as digest` (and `shown as digest blake3`): a mask that needs no
  key. It shows `digest:` and 64 hexadecimal digits in every rendering
  (`maskedR`, violation messages, the native renderings, failed-test output
  and the Java logging hook) and is marked `"digest"` in JSON Schema output.
  A field's digest is taken within the context `<unit>.<Record>.<field>`
  (BLAKE3 key derivation with the context string `lawspec 0.34 mask
  <unit>.<Record>.<field>`), so one value in two fields shows two unrelated
  digests. As functions: `maskDigest text`, the plain BLAKE3-256 hash of the
  text's UTF-8 bytes, which `b3sum` reproduces, and `maskDigestIn context
  text`; `maskDigestBlake3` and `maskDigestBlake3In` name the algorithm. A
  digest hides a value from a reader and not from someone who can guess it:
  where a digest field's restriction allows at most 2^64 values, `advise`
  reports `enumerable-digest` and generation warns with the same text,
  suggesting `hash` or `hidden`.
- BLAKE3 on every target, in its three modes: `prelude.blake3`,
  `prelude.blake3Keyed` (the key shown to have 32 bytes) and
  `prelude.blake3DeriveKey`, with `prelude.hex` to write bytes as lowercase
  hexadecimal. The masks `maskDigest`, `maskDigestIn` and `maskHash` are
  checked definitions over them, so they and `maskedRWith` now run on every
  target and are no longer refused as `target-unsupported`. Go uses the
  module `goforge.dev/blake3sum` v1.0.0, which `init` adds to `go.mod` and
  a program that hashes imports through the generated `lawspec_blake3.go`;
  an existing Go project needs `go get goforge.dev/blake3sum@v1.0.0`. Every
  other runtime carries its own single-threaded implementation and adds no
  dependency. The acceptance suite `contracts-digest` runs BLAKE3's official
  test vectors (35 inputs, three modes) inside each target's runtime.
- Two records whose generated names would be the same (`Order` and
  `OrderWith` both need `maskedOrderWith`) are refused with both named.
- Erlang, F#, C# and Swift: a long `bytes([...])` literal is laid out as
  each target's formatter leaves it.
- Record rules and masking blocks now pass their acceptance suites on every
  program target. Erlang, Elixir, Gleam and Swift build a record with
  several restricted fields field by field: before, Erlang, Elixir and Gleam
  failed with `cant_generate` and a Swift run did not finish. Generated
  Rust, Kotlin, F#, C# and Swift for such records is now what rustfmt,
  ktfmt, Fantomas and swift-format leave unchanged. The output of a failed
  generated test is masked on Java, JavaScript, TypeScript, Python, Kotlin,
  Scala, Groovy, Clojure and Prolog, and is not masked on Go, Haskell, Rust,
  Erlang, Elixir, Gleam, F#, C# or Swift; see
  [compatibility](docs/reference/compatibility.md#record-rules-and-masking).
- Java: a model or scenario failure prints `***` for masked fields, as the
  other failure output already did.
- Java: a long text concatenation in a typed definition breaks before `+`
  rather than exceed 100 columns.
- JSON Schema output writes `pattern`, `minLength`, `maxLength`, `minItems`,
  `maxItems` and `enum` for a record's rules, and marks a masked field with
  `x-lawspec-masking`. `email` is written exactly, as two patterns and
  `maxLength`. A rule it cannot express, `rfc822Address` among them, is
  still refused as `target-unsupported`.
- The audit of a definition proves a length restriction from a text
  literal: `Code record{code = "GB-12"}` satisfies `prelude.length v <= 8`
  without a guard around it.
- Guarded laws report their reach. For a law `for all x => guard implies
  claim`, the generated tests of the Java, JavaScript, TypeScript, Python and Scala
  targets count the generated cases that satisfied each guard, and `lawspec test`
  prints `n of m generated cases reached the consequence` per law and keeps
  the counts with the run's results. Other targets say `reach unknown`.
- The outcome `vacuous`: a guarded law whose generated tests passed without
  one case reaching the consequence did not pass. It is not recorded as
  passed, `lawspec evidence` lists it under `VACUOUS`, and `lawspec test`
  exits with status 2 when nothing failed. Examples keep their own results.
  `vacuous` is a new value of the evidence status, native outcome and native
  conformance vocabularies.
- Generation reads guards. A `matches regex` guard or a literal-list guard
  (`x in ["a", "b"]`) about one directly quantified input gives that
  input's generator the hints a refinement would, and on the targets that
  count reach a law aimed only by its guards draws its inputs among them. The
  guard is still evaluated on every case.
- Membership is a finite domain. An input refined by `x in c`, where `c` is
  a list written out or an expression over the inputs before it that calls
  only checked definitions (a mapping's row, for example), ranges over the
  items of `c`: with the other inputs finite, the law is checked on every
  tuple. `(key :: Text where key in ["a", "b", "c"])` used to exhaust
  generation (`refinement-generation-exhausted`), and `(stage :: Stage where
  stage in stagesOf kind)` used to find no satisfying value.
- `lawspec advise` rules `vacuous-guard` (a regex or literal-list guard on a
  directly quantified input; suggests the refined quantifier, written out)
  and `adapter-guard` (a guard that calls an adapter on a quantified input;
  suggests a harness strategy). `lawspec test` prints the same suggestion
  under a vacuous law.
- `--timings` on `check`, `generate` and `test` prints a table of the
  compiler's stages and their milliseconds for each compiler request, and on a
  terminal those commands show the running stage on one line. The compiler
  writes both itself, on standard error, when a request has the new
  `progress` field (`"lines"`, `"terminal"`, `"timings"`, or a list).
- `:cache-directory` in `lawspec.edn` and the `LAWSPEC_COMPILER_CACHE`
  environment variable choose where the compiler cache lives. A short
  directory outside the project avoids Windows' 260-character path limit, and
  projects can share one.
- `lawspec doctor` checks the compiler cache: it creates and removes the
  deepest path the compiler would write, and on Windows reports
  `LongPathsEnabled`.
- `LAWSPEC_CACHE_TRACE` reaches the WebAssembly compiler.
- Native Windows is supported for the CLI with the Java, Kotlin, Groovy,
  Scala, JavaScript and TypeScript targets. Other targets are best-effort
  there; WSL runs all of them. The Windows code paths are tested on macOS
  against Windows path and quoting rules, and have not yet been run on
  Windows.
- `:release 21` on a Java target, for a build on that LTS; the default stays
  25. `lawspec init --target java --release 21` scaffolds the POM at release
  21, and `doctor` requires that release of the build and accepts a JDK from
  21 to 25. The generated code and runtime needed no change: every construct
  compiles at release 21 except the ML-KEM and ML-DSA calls of
  `lawspec.crypto` and `lawspec.network`, which need Java 24. Generating a
  program that imports either for a release 21 target stops with a `release`
  diagnostic naming the unit and that minimum. Certified with
  `javac --release 21` on JDK 25; a JDK 21 virtual machine has not been
  exercised.
- JUnit Jupiter 6.0.x is supported on the Java target beside 5.14.x. The Java
  acceptance suites pass on 6.0.3, the release Spring Boot 4.0 and 4.1 manage.
  `init` still pins 5.14.0.
- `:generated-source-dir` and `:generated-test-dir` on a Java target place
  files by ownership: generated source, tests, test support and a harness's
  JUnit configuration go to the generated directories, and adapters and
  generator factories stay in `source-dir` and `test-dir`. A build can keep
  generated code under `target/` without losing adapters to `mvn clean`, and
  generating again writes the same bytes. `lawspec init` takes
  `--generated-source-dir` and `--generated-test-dir` and prints the
  `build-helper-maven-plugin` executions and Gradle `sourceSets` lines that
  register the directories; `doctor` checks that a Maven build has them. The
  compiler request gains `generatedSourceDir`, `generatedTestDir` and
  `release`.
- A how-to, [Add LawSpec to a Spring Boot service](docs/how-to/spring-boot.md):
  a separate target root on the application's non-repackaged jar, the
  application's BOMs, JUnit BOM ordering, release 21, generated directories
  under `target/`, and native bindings for classes the application already
  generates.

- `lawspec explain` selects a phrase-named law by the phrase alone
  (`unit::an eligible flagged refund requires review`) as well as with its
  delimiters. A selector that matches no law lists the nearest law names of
  that unit, or the units that have laws. The CLI reference showed a selector
  that never matched; it is corrected.
- `of type` is accepted wherever `::` annotates a name: a scenario's
  `channel report of type Report` was the one site that took the symbol only.
- `prelude.presentOr m v` and `prelude.fromMaybe v m` give a `Maybe`'s
  `Present` value, or `v` when it is `Absent`, as `fallback` and `fromEither`
  do for an `Either`. Like them they are rewritten into a match, so every
  target runs them.
- `prelude.isUnicodeWhitespace text` (every code point has Unicode's
  `White_Space` property, the set `trim` and `words` use) and
  `prelude.trimAsciiControl text` (the text without the code points up to
  U+0020 at its ends, which is Java's `String.trim()`), on every target. They
  are named for what they do; the sequences reference says how each relates
  to Java's `trim()` and `isBlank()`.
- An example's inputs may be built by checked definitions and record updates:
  `consumer = usualConsumer () with offerCode = Present ""`. The compiler
  evaluates the input and stores its value; it may call no adapter. Expected
  results remain literals (`DEC-examples-pin-laws`, amended).
- A constructor may be given where a prelude combinator takes a function:
  `prelude.map Present m`, `m >>= Right`, `value |> Present`.

- For contributors, `lawspec-dev ci` chooses its steps: `--only <glob>` by
  name, `--affected [<base>]` by the files a step declares it reads,
  `--no-core` for the build and the target checks alone, `--exact` without
  the steps the selection follows, and `--list` to print the selection
  without running it. Each finished step appends its seconds to
  `.artifacts/ci/timings.jsonl`. Recorded passes live in one cache for the
  machine (`LAWSPEC_DEV_CACHE`, by default `~/.cache/lawspec-dev`), concurrent
  runs share one job budget, and `lawspec-dev clean --artifacts
  [--keep-cache]` removes a worktree's build output. The check now also runs
  the `vacuity` suites and Java at release 21 and on JUnit 6.0.3. See
  [Contribute](docs/how-to/contribute.md#checks).

### Changed

- An unknown option or an option without its value is a usage error: the
  CLI prints `lawspec: Unknown option: --frob` (or `Missing value for
  --seed`) and the usage lines of the command on standard error, or a
  `usage` diagnostic under `--json`, and exits with status 1. It used to end
  with Node's stack trace of the exception, also with status 1.
- `lawspec doctor` no longer requires Node 22+ for every target from the CLI
  that runs it; under the host-effect core it checks the `node` a
  JavaScript or TypeScript target runs its tests with.
- `lawspec init` names a new project after itself. The build files it
  creates used to be named `lawspec-example` (Maven `example:lawspec-example`,
  module `example.com/lawspec-example`, `Example.slnx`, application
  `lawspec_example`). The name now comes from `--name`, a build file already
  in the target's root, the component or package in `lawspec.edn`, or the
  directory, in that order, and `init` prints it. A new `lawspec.edn` whose
  directory name the configuration does not admit (a space, for example)
  gets the kebab-case name where it used to get one `check` refused.
  `lawspec examples` and the examples corpus keep `lawspec-example`.
- A second `lawspec init` in a .NET project whose solution has another name
  than the one `init` would write (any `.slnx` or `.sln` file) preserves it.
  `init --target java --release <n>` reports an unsupported release as
  `Java release 17 is not supported; choose 21 or 25`.
- Generated texts for a regex with nested repetitions are shorter: an inner
  repetition repeats at most twice more than its minimum, and one inside
  that at most once more. A regex's pattern is no longer itself a seed text
  for the fields of the record it restricts. Generated cases for such
  records change.
- Boundary values for a record with several restricted fields are searched
  per field: each field's candidates are first narrowed by the restrictions
  that read only that field.
- Generated parameters take their names from the signature. `add :: (a ::
  Int32) -> (b :: Int32) -> Int32` gives `add(int a, int b)` in Java,
  `def add(a: int, b: int)` in Python and `add(_A, _B)` in Erlang: the name
  is cased as each target cases a value and kept clear of its reserved words
  (`class_`, `r#type`) and of the other names in the signature. A parameter
  without a name is named after its type and numbered from 1, in place of
  `value0`: `int32_1`, `int32_2`, `text_1`, `list_1` for a `List Text`,
  `order_line_1` for an `OrderLine`. camelCase targets join the number
  directly (`text1`, `orderLine1`) and keep the underscore only between two
  numbers (`int32_1`); Clojure writes `order-line-1`. This applies to adapter stubs, ability interfaces and production
  handler stubs on every target, and to the native API of checked definitions
  in Java, Kotlin and Scala. A result's name stays in the spec.
- The built-in abilities name their parameters. Their signatures in
  `lawspec.time`, `lawspec.randomness`, `lawspec.crypto`, `lawspec.host` and
  `lawspec.logging` now read `sleep :: (duration :: Duration) -> Unit`,
  `sign :: (signingKey :: SigningKey) -> (message :: Bytes) -> SignatureBytes`
  and `writeBytes :: (path :: Text) -> (contents :: Bytes) -> Unit`, so
  their generated interfaces say `sleep(duration)` where they said
  `sleep(value0)`, and the default handlers use the same names. The code
  generated around any ability (spec handlers, typed handlers, recordings,
  try-methods and binding bridges) takes the operation's names as well; a
  name that code needs for itself is numbered from 2. A JavaScript or
  TypeScript data class's constructor names its parameters after its fields
  (`constructor(verifyingKey, signingKey)`). The rest of the generated code
  follows: a definition's entry takes its binders' names, a helper local is
  named after its parameter or field (`pathCodec`, `amountCodec`,
  `durationNative`), a model's reference operations take `element`, `key` and
  `value`, and an actor's methods take their handler's names. Positional
  names remain in the adapter reference, in generic type parameters (`T0`)
  and the generators made for them, and in two kinds of temporaries (Rust's
  `argument_1` and `field_0`, a Haskell test's `argument1`); a test fails on
  any other.
  **Migration:** a handler you wrote for a built-in ability keeps compiling
  with its old parameter names, except that Kotlin warns when an override
  renames a parameter (rename it, or the build fails if it treats warnings as
  errors). A call that passes a built-in operation's arguments by name
  (`clock.sleep(value0 = d)` in Kotlin, Scala, Python, C# or F#) needs the
  new name.
- Existing adapters are not rewritten and are not reported as needing an
  update: the reference an adapter is compared with keeps positional names,
  so neither the upgrade nor naming a parameter later changes it. Interfaces
  and stubs that generation owns are regenerated with the new names; code
  that passes their parameters by name (Kotlin, Scala, Python, C#, F#) needs
  the new names.
- A claims block's `not covered:` text shows an adapter's inputs by these
  names (`current = Cancelled`, `state_1 = Cancelled`) in place of
  `argument 1`.
- A backslash that starts no escape in a text or regex literal (`"\s*"`) is
  reported alone, at the backslash, with the valid escapes and the spelling to
  use (`"\\s*"`). It was reported after an unrelated "unexpected … expecting"
  at the start of the expression.
- `prelude.map` over an operand that is neither a `List` nor an `Either` says
  what `map` applies to and, for a `Maybe`, what to write instead. It reported
  `unknown constructor: Either::Left`.
- "wrong constructor arity" says how many values the constructor takes and,
  when too few were given, how to pass it as a function.
- A law with a universal quantifier nested inside its definition
  (`(for all … end for all) and q`), or the denial of an existential, over a
  domain with no complete finite cover is decided by bounded sampling and can
  never pass. `check`, `generate` and `test` now warn
  (`quantifier-decided-by-sampling`) and say how to hoist it; `explain` says
  so in every view; the wire law carries `sampledQuantifiers`. Evidence
  statuses are unchanged.
- Java, JavaScript and TypeScript failures say more. A failing case ends with
  the law's inputs by name (`| inputs: userId = "a\uD800"`), so a boundary
  case is no longer only an index. A side of a law that throws puts the cause
  in the headline (`… | quantifier-search-incomplete: …`); it was only the
  exception's cause in Java. A violated adapter contract names the argument
  values. Text in these messages is a quoted literal with invisible
  characters escaped, a lone surrogate included.
- One command compiles once. The advice in `check` and `generate` ran with no
  cache directory, which made the launcher start a new compiler instance and
  compile the project again, and a second time when the command went back to
  its cache directory. A request that names no cache directory now runs on
  the instance there is, and that advice uses the command's cache.
- `inspect` and `advise` requests still write nothing, whatever
  `cacheDirectory` they name, unless they also set the new `cacheAdvisory`
  field. `check` and `generate` set it for their own advice. `lawspec
  inspect`, `lawspec advise`, the MCP tools and the SDK methods are unchanged.
- A cache entry is `<directory>/<build>/<table>/<entry>`, 54 characters below
  the cache directory, where it was up to 182 (`<build>/<64 hex>/lawspec-<version>/<table name>/<64 hex>`)
  and its temporary file four more.
  The entry's name digests the version, the table and the key; its temporary
  file is no longer than the entry. Existing caches are not read: `.lawspec/cache`
  is rebuilt on the first run.
- A cache entry that cannot be written is reported. The response carries
  `cacheFailure` with the path and reason, and the CLI prints one warning with
  the path's length. It was skipped silently.
- `inspect` lays files out compactly once per unchanged project: the digests
  that recognize a file generated with `--minify` are kept in the cache.
- Definition templates stay in memory. Reading a unit's stored templates
  took longer than inferring them.
- A unit that declares its own `caseFold` or `textContains` function and
  never names `prelude.caseFold` no longer brings in `lawspec.text`.
- A unit's cache keys digest its binary encoding where they digested its
  `Show` text, and whether an imported unit names the bounded arithmetic
  operations is found once per unit, not once per importer. Each unit that
  uses `prelude.caseFold` carries a copy of the 1,585 mappings, so both
  were paid again for every such unit.
- `ricestax` is an optional dependency. A registry that lacks it no longer
  stops `lawspec` from installing, and `--omit=optional` leaves it out. Only
  `lawspec project` uses it: without it, `project init` and `adopt` (when
  there is no `canon.yaml` yet) stop before writing anything and say to
  install `ricestax@0.3.2`, and `project status` and `validate` report Canon
  as incomplete with the same instruction, or use the executable named by
  `CANON`. Every other command works without it.

### Fixed

- A property test no longer stops with `constructor generation exhausted
  10000 attempts` (Kotlin, Scala) or `cannot satisfy the generator's
  condition` (Clojure) when its input holds, some records down, a wrapper
  whose smallest shape is not a value, such as `NonEmptyList a is List a
  where length value > 0`. Every runtime shares out an input's node budget by
  each field's smallest shape, and a non-empty list of records got the two
  nodes of an empty one, so the only list it could build was the one its
  wrapper refuses. A type with a restriction of its own now reserves the
  size of its smallest witness. The runtimes of Java, Groovy, Clojure,
  Kotlin, Scala, Go, Python, JavaScript and TypeScript do this, and each
  runs the new `nested-refinements` acceptance suite. The Haskell, Rust,
  Swift, .NET and BEAM runtimes are unchanged: there such a value is still
  drawn only from the witnesses the compiler supplies. Haskell and Rust pass
  the suite as they are; the others were not run on it.
  A law that writes no value of the wrapper gives it no witness, and the
  same failure then came back for some seeds (`NonEmptyList Weekday` under a
  wide record). The Kotlin, Scala, JVM (Java, Groovy, Clojure), Go and
  JavaScript/TypeScript runtimes now also ask, once per restricted type and
  budget, whether a fixed-seed run of draws finds a value the restriction
  accepts. A budget where none does is no budget for the type: an enclosing
  constructor gives it more or is left out. If that would leave the law's
  input nothing to generate, the plan is made again without the question, as
  before. The Python runtime has the witness rule only: it filters whole
  inputs, not parts, so it rejects such a draw and does not fail.
- A type used in a data declaration without being imported is refused where
  it is written, in the unit that writes it: `GoalId is not imported.
  shop.ids declares it: add it to the import list (import shop.ids (Written,
  GoalId)) or write ids.GoalId`, or `unknown type: Gaol` when no unit
  declares it. The message was `field restriction: unknown type constructor`
  at whichever wrapper the compiler checked first, often in another unit.
- A signature or quantified variable that names a type the unit neither
  declares nor imports is refused with `unknown type: Gaol`, at the
  declaration for a signature. The messages were `functions require one or
  more concrete value inputs and a value result`, with no place, and
  `unsupported quantified type: Named "Gaol"`.
- `Duration` needs no import in a unit that names it only as a constructor's
  payload (`| Every of type Duration`), as the durations page says. The scan that decides
  whether a unit uses `lawspec.time` read `type Duration` there as the unit
  declaring its own `Duration`. The same scan for `Regex`, `Symbol` and
  `Resource` is corrected likewise.
- In a definition, a wrapper or refined field given a text literal is checked
  by evaluating its restriction when that passes the literal through `trim`,
  `trimAsciiControl`, `append`, `utf8` or `rfc822Uncommented`, as it already
  was in a law: `Written "No"` is accepted where `Written` requires
  `length (trim value) > 0`. A literal that breaks the restriction is refused
  with `constructor field refinement does not hold for the value given`; a
  value the compiler cannot decide is still `could not be proved`.
- A reserved word written as the name of a field, parameter or quantified
  variable (`description :: Text`) gives one error, at the word: `description
  is a reserved word, so it cannot name a field`, with the list of reserved
  words. There is no escape; the name has to change. The first message was
  `unexpected 'd', expecting '}'`, and each later use of the name was
  reported again.
- Compiling a record with rules no longer takes time exponential in its
  rules. The totality audit doubled its proof term at every binding whose
  value was itself a shared binding, which is the shape of the generated
  `violationsOf` function; `examples/specs/validation.lawspec` took 164 s and
  10 GB. The audit now moves an inner binding out of a binding's value and
  walks a shared binding's value once, and a law's static proof binds a
  record argument once instead of copying it into every field read. The
  example compiles in about 4 s with the same response, byte for byte. No
  check is skipped. A record of 32 ruled fields still takes about 40 s.
  `lawspec examples --json` for every target, which ran out of memory,
  finishes at a peak of 2.5 GB.
- A JavaScript or TypeScript property test over a refined record or data
  input no longer runs forever when random values do not meet the refinement.
  fast-check's `filter` never gives up; the generated filter now stops after
  `maxAttempts` rejections in a row with `refinement-generation-exhausted`.
  A harness strategy's `such that` (and an inline refinement of its type)
  likewise stops at its discard limit there, with the message the other
  targets give.
  An input refined by membership (`stage in stagesOf kind`) is drawn from the
  list's items on every target when only the `property` layer is selected,
  instead of being sampled from its type and filtered.
- One failing law no longer keeps other laws from running. After a failing
  `lawspec test`, every law of the failing native invocation, passing or not,
  was written to the failure database with that run's seed; the next run
  replayed all of them in one batch with the old seed, the batch failed
  again, and the run stopped before the fresh batch started. New laws never
  ran, and the others stayed on the old seed. Now:
  - a law is recorded in the failure database only when its own tests failed
    (entries carry `"cause": "own-tests-failed"`);
  - a failed batch does not stop the later batches, unless no test in it
    executed at all (a missing tool, a project that does not compile);
  - a law no native process was started for has the outcome `not-run`, not
    `incomplete`, in `.lawspec/results`, in the JSON summary (`notRun`), in
    the text summary and in `lawspec evidence`;
  - the summary names the seed each batch used (`ran 9 law(s): 1 replayed
    with seed 319946530, 8 with seed 1729797406`), and the JSON summary has a
    `batches` list. `ran` no longer includes `notRun` laws.

  Databases written by 0.33 and earlier need no manual step: an entry without
  a `cause` is replayed once with its seed, then recorded again if the law's
  own tests failed and removed otherwise.

- `lawspec doctor` read a Java build's JUnit version from the first
  `junit-jupiter` line of `mvn dependency:tree`, which is the declared
  aggregate. Under a BOM that manages JUnit, such as Spring Boot's, the
  `junit-jupiter-api` and engine beneath it resolve to the BOM's release, and
  doctor then reported a missing test engine. It now reads the resolved
  `junit-jupiter-api` and `junit-jupiter-engine`, names the resolved release
  when it is outside the supported range, and says to import
  `org.junit:junit-bom` before the managing BOM.

- On Windows the CLI could not start `mvn`, `gradle`, `gradlew.bat`, `npm`,
  `npx`, `mix` or `rebar3`: Node does not apply `PATHEXT` and refuses to start
  a batch file without a shell (`spawn mvn ENOENT`, `EINVAL`). The CLI now
  resolves a command through the project directory, `PATH` and `PATHEXT`, and
  runs a `.cmd` or `.bat` through `cmd.exe /e:ON /v:OFF /d /s /c` with every
  argument quoted for `cmd.exe`. `:maven "mvn.cmd"` and absolute paths work.
  `init` ran its build tools through a shell with no quoting; it now uses the
  same path. An argument that cannot be quoted (a line break or NUL) stops
  the command before anything runs.
- A build tool that is not installed is reported with the directories
  searched, the manifest field that names it and what to install, where
  `doctor`, `generate` and `test` printed `spawn <tool> ENOENT`.
- `doctor` uses the project's `gradlew.bat` on Windows, as `init`, `generate`
  and `test` do.
- The `Test:` line is quoted for the shell of the platform: on Windows
  `cmd /d /s /c "cd /d <project> && <command>"` where it was POSIX `(cd '…'
  && …)`.
- `npm install <checkout>/npm` no longer fails in `postinstall` with
  `MODULE_NOT_FOUND`. The step does nothing where there is no
  `host-component` directory, as in a git checkout. Where
  `wasm-platform-kit` or its package for the platform is not installed
  (`--omit=optional`, a mirror without it, Windows), it prints one line and
  succeeds. A native component runtime that is present and fails its
  preparation still fails the installation.
- The installation guide named the 0.24.0 package as the current release, and
  the README's checkout steps left out `npm ci --prefix lawspec/npm`, without
  which a new clone has none of the CLI's dependencies. The guide now also
  covers installing the `lawspec-<version>.tgz` attached to a GitHub release,
  for registries that lag, and the release procedure attaches it.
- Text that begins with a pipe, written `"|"` or `"|x|"`, is refused at the
  literal with the triple-quote spelling to use. `"|` opens a phrase name, so
  such text used to swallow the rest of its line and fail at a later block
  with `block-unclosed`.
- `lawspec generate`, `test` and `doctor` on a Haskell project that has never
  been built say so in one line and name the command to run. They used to
  print a long Stack and hpack trace with that advice at the end.

## [0.33.1] - 2026-11-13

### Added

- A definition can abstract over what `map` works on: `m a` is a type
  constructor variable applied, and `requires Mappable m` allows `prelude.map`
  on it. The instances are `List` and `Either` with its failure type fixed.
  See [Definitions](docs/reference/language/definitions.md#a-definition-over-a-type-constructor).
- Calendar dates: the built-in unit `lawspec.calendar`, with `Date` (days
  since 1970-01-01, from 0001-01-01 to 9999-12-31), `Weekday` and `CivilDate`,
  and `dateOf`, `dateFromDays`, `civilOf`, `weekdayOf`, `weekdayNumber`,
  `addDays`, `daysBetween`, `isLeapYear`, `daysInMonth` and `daysFromCivil` as
  checked definitions on every target. Z3 proves its laws, and the `calendar`
  acceptance suite runs them (DEC-calendar-date). Time zones are not included.

### Changed

- `lawspec-dev ci` builds once, runs the compiler's tests in five parts and
  each SDK test file as a step of its own, and reuses an SDK test's pass
  while the files and tools it can read are unchanged. A step is stopped
  after two hours, and on macOS the machine is kept awake while the check
  runs. See [Contribute](docs/how-to/contribute.md).
- Compiling a project with structural records no longer normalizes every
  declaration again for each example and refinement check. The 70 bundled
  example specs compile for their first target in 44 s, from 55 s.
- A second `check` of an unchanged project reads each source's stored parse
  from the cache directory. On a 3,087-line probe it takes 2.2 s against
  3.8 s for the first. Definition templates are no longer stored on disk:
  reading them took longer than inferring them.

## [0.33.0] - 2026-11-11

### Added

- Prior-art decisions for 0.33's Pekko and Spring actor runtimes
  (DEC-pekko-runtime, DEC-pekko-otp-supervision, DEC-restart-keeps-state,
  DEC-pekko-cluster-remote, DEC-spring-actor-starter), and a planned 0.33
  roadmap row.
- `:actors {:runtime :lawspec|:pekko|:spring, :remote :cluster}` on a target in
  `lawspec.edn`. `:lawspec` stays the default with unchanged output; `:pekko`
  and `:spring` are rejected on non-JVM targets.
- `restart keeps state`: an actor line saying that after a crash the actor and
  its model keep the state committed by the last message handled. It is
  implemented on every target, with the `restarts` acceptance suite and a
  mutant that loses the state.
- An Apache Pekko 1.7.1 actor runtime (`runtime/pekko`): `LawSpecPekko`,
  `LawSpecPekkoSupervisor` (OTP strategies, lifetimes, restart limit and
  escalation) and `LawSpecCrashInterceptor`. With `:runtime :pekko`, Java,
  Kotlin, Groovy and Clojure actors run on it, and the build gains
  `pekko-actor-typed_3`. Scala on `:pekko` reuses the Java runtime through
  Scala 3's SAM conversion. Without `:remote :cluster`, actors on `:pekko`
  have no `serve` and `connect`.
- `:remote :cluster` on `:pekko` (Java, Kotlin, Scala, Groovy, Clojure) and
  `:spring` (Java, Kotlin, Groovy, Clojure): generated actors' `serve` and
  `connect` work across Pekko Cluster through `LawSpecPekkoCluster`
  (`runtime/pekko`). A `LawSpecPekkoCluster.Node` is a cluster member; `serve`
  registers the actor with the typed Receptionist, `connect` finds it there,
  and calls cross Artery with LawSpec's canonical wire encoding in a Pekko
  serializer (`WireSerializer`), never Java serialization. A call to a member
  that is unreachable or has left throws `Unreachable` at once; partitions
  are an explicit unsupported operation. The build gains
  `pekko-cluster-typed_3` 1.7.1. The distribution suite runs its remote law
  on a two-node cluster in one JVM (`LAWSPEC_REMOTE=cluster`, adapters in
  `files-cluster`), on Pekko for every JVM target and through Spring for
  Java, with mutants and `lawspec-dev ci` steps. DEC-pekko-cluster-remote is
  decided.
- A `:spring` actor runtime on Spring Boot 3.5.16 and
  `io.github.seonwkim:actor-spring-boot-starter` 1.0.0 (`runtime/spring`).
  Java and Kotlin actors gain a nested `@Component` `SpringActor` and are
  spawned through the starter's `SpringActorSystem`; supervision is the
  `:pekko` OTP emulation. Groovy and Clojure reuse the Java classes. Java's
  generated supervision test is an `@ActorTest` (`actor-test` 1.0.0). Scala
  on `:spring` is an explicit unsupported diagnostic.
- Native bindings accept `actors`: an existing Pekko Typed actor, named by its
  behaviour factory and each handler's message, `replyTo`, reply class and
  result accessor, stands in for a LawSpec `actor`. On Java, the actor's model
  checks drive it in Pekko's `ActorTestKit` through the new
  `LawSpecRuntime.ActorBackend`: sequential runs with injected crashes,
  shrinking, model invariants, linearizability and scenarios. Event-sourced
  actors run on the in-memory journal and recover after a crash. Ask
  timeouts fail the run. Shapes LawSpec cannot ask or observe (several
  replies, a missing `replyTo`, invariants on the actor's state) are explicit
  diagnostics, and other targets are rejected as unsupported. Scala binds
  Pekko actors too, with generated Scala wiring over the Java checker and the
  same binding fields as Java (callers, generic replies, result fields,
  message factories and sharded entities). On Java, `"spring": "<class>"`
  binds an existing starter `SpringActor` component (not event-sourced or
  sharded ones yet). The
  `pekko-native-actors` acceptance suite checks a hand-written event-sourced
  account on Java and Scala, and `pekko-native-actors-spring` a Spring
  account on Java, with mutants for a wrong reply, state lost on restart and
  a non-linearizable implementation.
- Native actor handlers accept `replyArguments` (a generic reply such as
  `StatusReply<Summary>`), `resultField` (a public field of the reply),
  `caller` (the first argument is a caller the actor knows by address, with
  one reply address for the run) and `messageFactory` (a static method that
  makes the message). An actor binding's `entity` now runs the actor as a
  sharded entity in a one-node cluster (`LawSpecPekkoSharding`), each
  handler taking the entity's id first. The generated wiring sits in the
  behaviour's package, so package-private messages can be bound. An
  event-sourced sharded entity, and a caller of one, are unsupported.
- The `pekko-samples/persistence`, `pekko-samples/fsm` and
  `pekko-samples/sharding` acceptance suites check apache/pekko-samples'
  Java shopping cart, dining hakkers and weather station, vendored unchanged
  at f9ce3d60 and built on Pekko 1.7.1, with mutants: an item lost after a
  restart, a checkout that is not final, a chopstick granted twice, one never
  put down, a starvation law that LawSpec refutes, and stations that share
  their readings. A how-to, "Check Pekko actors with LawSpec", uses them as
  worked examples and lists what LawSpec cannot check yet, including the CQRS
  sample, which has no Pekko code upstream. The Scala persistence,
  sharding and fsm samples are checked the same way.
- Native actor bindings observe an actor that answers no message through
  probes, as Pekko's `TestProbe` does. `behaviorArguments` pass the
  behaviour strings and probe addresses; a probe handler `hears` the next
  message the actor sends it, or `answers` the actor from the probe.
  `messageValue` tells a static message value, and `replyCases` reads a
  `Bool` or `Text` result from the reply's class, as `{"Taken": true,
  "Busy": false}`.
- `time passes by r [when p]`: an actor's step in which time passes by the
  `Duration` its reference returns, so the actor's timers fire. A native
  Pekko actor runs it on `ManualTime`; every other implementation is an
  explicit unsupported diagnostic, and parallel runs leave the step out.
  Fairness lists name it `time passes`.
- The dining hakkers suite binds the sample's real `Hakker` instead of a
  restated protocol: its chopsticks are probes, its timers run on virtual
  time, and its laws are proved over a one-hakker model and checked against
  it on Java and Scala. The starvation law is still refuted with a run, and
  a mutant hakker that keeps a chopstick it was given after a refusal is
  rejected.
- Partial model references: refine a reference's parameters, its state
  included, and a step outside them is not enabled, in the model checker and
  in generated runs, instead of being a step that changes nothing.
- `LAWSPEC_MODEL_REPORT`: each model and actor check on every target appends
  one JSON line with its runs, accepted steps, rejected steps and outcome.

### Changed

- `lawspec init` leaves the project ready to generate and test
  (DEC-init-prepares-project). It adds missing settings to an existing
  `package.json` or `global.json` and creates a missing `tsconfig.json`, fetches
  dependencies with the target's build tool, creates `.venv` for a Python or
  Prolog target that names no interpreter, and runs the `doctor` checks. It
  exits with status 1 and doctor's message when the project is not ready.
  Before, a project that already had a build file, which includes every
  project where `lawspec` was installed with npm first, was left unchanged
  with printed instructions. `init --no-install` keeps that offline behaviour.
  Build files other than JSON are still never edited.
- A definition in which each call shrinks one of two arguments and keeps the
  other is now admitted. It was rejected with "no single parameter strictly
  decreases in every recursive call". The three "no single parameter" messages
  are replaced by one that names the call cycle.

- Manifest admission and version selection now run in compiler-independent
  Haskell services, the first checkpoint of the Haskell application port.
  Recorded results from before the change (739 JSON requests and 647 EDN
  admissions) replay unchanged; this is finite regression evidence, not a
  proof for every input. A Haskell manifest EDN codec is included but is not
  connected to any public entrypoint. The existing runtime remains the default.
  See the [application port status](docs/reference/host-sdk.md#application-port-status).
- Generated model and actor runs draw only steps the reference accepts where
  they can: arguments follow the refinements of the reference as well as the
  adapter (`(oneof ...)` descriptors for a choice of constants), and a
  command whose arguments have at most 64 values draws from the tuples its
  reference accepts in that state. Every refused draw is counted. A run
  whose refused draws outnumber its accepted steps stops the check with an
  "incomplete model generation" error instead of passing, and a failure
  says how many draws its run had refused. Runs stay identical on every
  target for a seed. The shopping cart's references refine its item names
  and quantities again.
- `assuming fairness for c` is fair to each argument value of `c`, as TLA+'s
  fairness for each `c(v)`: taking `c u` for ever no longer satisfies it
  while `c v` stays enabled.
- The model checker explores each model once for all its laws, with an exact
  visited set of compact keys and cheaper reference calls. A restated
  five-seat dining hakkers table (9,864 states) took about 6 seconds instead
  of more than 12 minutes; the `pekko-samples/fsm` suite now binds the real
  `Hakker` instead. A law with no fairness or deadline is checked with
  partial-order reduction (stubborn sets), and its reason says how many
  states took a reduced set of steps. Symmetry reduction is not
  implemented.

### Fixed

- `lawspec test` runs a Kotlin or Groovy project's own `./gradlew` when the
  manifest names no `:gradle`, as `lawspec init` already did. It used to
  require `gradle` on PATH and failed with `spawn gradle ENOENT` without it.
- Kotlin trailing lambdas whose parameters fit on the call line but whose
  arrow does not are laid out as ktfmt does (`{ s` then `->` on the next
  line).
- Scala output follows scalafmt where long lines broke differently: nested
  type arguments break inside their own brackets, one argument a line; an
  actor's handler lambda puts its parameter below `actor.call[T] {` when the
  line is full; an actor's restart lambda puts its body on the next line;
  and a long model-test backend reference breaks before its method. A
  definition whose one-line body does not fit after its `=` (an actor's
  handler with no reply) moves the body to the next line.

### Added

- `prelude.map` over a list and `prelude.filter`, on every target. There is
  one `map`: over a list it gives the list of results, over an `Either` it
  maps the success value as before, and the operand's type decides. A
  recursive definition may map itself over the children of its argument.
  See [Sequences](docs/reference/language/sequences.md#mapping-and-filtering-a-list).

- Text built-ins `prelude.split`, `prelude.trim`, `prelude.words` and
  `prelude.lines`, on every target. `split` keeps empty pieces, so `join`
  gives the text back. White space is Unicode 17.0.0's `White_Space` property
  on every target. See [Sequences](docs/reference/language/sequences.md#pieces-of-a-text).

- Mutually recursive checked definitions. Termination is now inferred by
  size-change analysis over each cycle of calls, so definitions that call each
  other are admitted when every cycle keeps one argument and makes it strictly
  smaller. The same analysis admits a second argument that takes over when
  the first stays the same, and arguments that change places. No annotation
  is needed. A cycle that makes nothing smaller is rejected with the cycle
  named. This replaces "mutually recursive total definitions are not
  supported" (S1.j report 14).
- `decreases` on a function states a termination measure when no argument
  shrinks visibly: `function f (low :: Integer) (high :: Integer) -> Integer
  decreases high - low is ...`. The compiler proves at each recursive call
  that the measure is smaller and at least 0, and rejects the definition
  otherwise. Several measures are read in order of importance. The measure
  does not appear in generated code.

### Fixed

- `npm/package-lock.json` pins every package again, including the optional
  native compiler packages and the Wasm Platform Kit platform packages, so
  `npm ci` in a checkout's `npm/` verifies their integrity. The lock had stayed
  at 0.31.2. `make lock` regenerates it and CI checks it against
  `npm/package.json` and the recorded native package integrity.
- `check` no longer takes exponential time on a chain of `let` bindings in
  which each binding uses the previous one more than once. The totality proof
  copied a bound conditional, match or sum into every use; it now keeps the
  binder and assumes what it equals on each branch. A 14-deep chain that ran
  past two minutes is admitted in under a second.
- Totality diagnostics are reported for every rejected definition of a unit,
  not only the first, so one slow or failing definition does not hide another.
- `lawspec mutate` keeps one compiler cache across its copies, seeded from
  the project's `.lawspec/cache`. Each mutant used to compile the whole
  project again from nothing.
- `lawspec mutate` can judge a mutant that edits an owned generated file,
  such as a checked definition's generated code. The run tests the file as
  edited; it used to stop with "unowned or edited generated file".
- `check` and `generate` compile a project once for all its targets. Each
  target's native bindings were part of the compiled program's key, so every
  target with different bindings compiled the project again. Bindings are now
  resolved for each target against the one compiled program. A native-binding
  error is therefore reported after the program's own errors, not before.
- An unchanged `check` no longer spends most of its time computing cache
  keys. Each unit was rendered and hashed three times on every run, which
  cost as much as the validation the cache saved.
- Evaluating a nested or list literal takes work in proportion to its size.
  Each constructor used to validate every value beneath it again, so the work
  grew with the square of the size: a 64-element list literal took 5,197
  evaluation steps and now takes 1,101. A value is still validated in full
  when it is built or enters from outside; only the repeat is gone. Larger
  models fit in the same evaluation allowance (S1.j report 6).
- Go: a bound handler's bridge is generated only in packages that use the
  ability: its owner, and units whose laws, declarations or spec handlers need
  it. A unit that only imported the declaring unit received
  `lawspec_bound_handlers.go` too.

## [0.32.0] - 2026-11-09

### Added

- Independent Wasm Platform Kit integration exposes the compiler through a
  capability-scoped component runtime, with typed Haskell services, generated
  bindings and integrity-pinned native platform packages. The full application
  port and default-runtime cutover remain incomplete.
  The `@goforgedev/compiler-<platform>` packages cover macOS and glibc Linux on
  ARM64 and x64. Linux x64 is accepted on execution under emulation; macOS x64
  is cross-built and unverified.
- Component installation verifies prebuilt native code or compiles the packaged
  Wasm during installation. `WASM_PLATFORM_KIT_BUILD_FROM_SOURCE=1 npm rebuild lawspec`
  forces source preparation; normal commands never trigger that compilation.

### Changed

- The component API rejects runtime `compilation: 'source'` with installation
  repair instructions. The public SDK packages are named `wasm-platform-kit`.
- S1J compiler and runtime work covers checked strategies, host defaults,
  native bindings, cache behavior and mutation tooling; its disposition and
  remaining review are recorded in `docs/explanation/s1j-disposition.md`.
- Every custom `FileSystem` handler must implement `createDirectories`;
  `writeBytes` does not create missing parents. New Go projects use Rapid
  1.3.0, and stable 1.2.x projects remain accepted.
- `maxSteps` and `deferLaws` bound optional compiler evaluation only. A
  deferred or exhausted law is planned or incomplete, never completed evidence.

### Fixed

- `check` and `generate` no longer segfault (exit 139) on Linux x64 when they
  read a warm `.lawspec/cache`. Node's WASI file calls ran as V8 fast API calls
  and could start a garbage collection that V8 cannot complete from there; the
  compiler host now disables those fast calls. Reproduced and verified under
  x64 emulation with Node 22; native x64 confirmation remains open.
- A deferred law over a provably empty input domain reports incomplete
  evidence when no executable case or generator remains.
- Gradle test and benchmark invocations disable filesystem watching, so a
  restored source is recompiled instead of reusing stale bytecode.

## [0.31.3] - 2026-11-03

### Added

- Prelude-first authoring skill and twelve checked worked cases cover library
  selection, generated-model ownership, migration and explicit native bindings.
  All three skills include portable compiler references and shared examples.
- Git-backed marketplaces install the same LawSpec plugin in Codex and Claude
  Code. The README includes installation, release pinning and update commands.
- Read-only `prelude`, `inspect` and `advise` commands expose library discovery,
  generated interfaces and bounded authoring findings through the CLI, SDK and
  MCP. Native analysis includes bundled offline parsers for all 18 program
  targets; strict advice rejects unresolved findings and incomplete checks.

### Changed

- Ordinary checks and generation show nonblocking authoring advice, with
  `--no-advice` to disable it. Advice remains separate from semantic diagnostics
  and law evidence and never rewrites application files.
- The learning course explains reuse and generated-model migration without
  changing saved progress identities or its pending teaching-review status.

### Fixed

- Read-only inspection and advice do not repair dependency caches, unpack Git
  dependencies or create lock files.
- Defer effectful compile-time evaluation through called procedures, including
  caught failures, and render evaluator source locations without raw AST dumps.
- Resolve imported Go native failure types and handler factories consistently;
  report why a handler lacks typed embedding entry points.
- Admit refined fields in indexed constructors without placeholder-type errors,
  and carry structural induction through record and Pair payloads.
- Analyze bounded refined law sets without a solver and surface expired
  exemptions even when completeness remains undecided.
- Restrict HCL representation checks to reachable configuration types while
  preserving mandatory validation of every definition.
- Preserve measurement evidence for budget checks, with native-check durations
  explicitly distinguished from operation timings.
- Include model and history laws in MCP listings and explanations, advertise
  read-only tools and use the package version in MCP/LSP handshakes. Editor type
  displays retain source signatures instead of raw JSON or erased ABI types.
- Repair missing declared target scaffolds, explain missing output roots and
  mark copied starter specifications as user-owned. Refresh manifest examples
  and document the boundaries of compact Go output.

## [0.31.2] - 2026-11-01

### Added

- Project helpers (`project init`, `adopt`, `status` and `validate`) coordinate
  Canon decisions, mandatory definition checks and configured evidence without
  rewriting application code. The local MCP server exposes read-only compiler
  checks, listings and explanations.
- Linear-model command arguments can use the current reference state's indices
  and refinements. Generation and shrinking recheck the affected sequence;
  finite model checking enumerates finite dependent domains. Empty domains and
  incomplete generation remain distinct.
- The portable plugin includes the project-workflow skill alongside the tutor.

### Changed

- Repository formatters and generated code follow the owner's Allman preference
  where supported, with established language formatters and pinned browser
  formatting tools. Public bindings and evidence meanings are preserved.
- Learn comments retain pending human-review verdicts under the same pre-1.0
  deferral as compiler/runtime comments. Teaching review remains open.

### Fixed

- Python's 80-column output and Rust's Allman output remain stable for long
  calls, enum variants, bound handlers, match guards and grouped imports.
  Recorded adapter stubs reflect the same interfaces in the selected style.
- Rust native bindings import only emitted conversion helpers: opaque handles
  convert inline, and mixed handle/data bindings retain their helper indices.
- C# crypto-vector fixtures and shared Erlang model support follow their pinned
  formatter layouts.
- Quantified record headers retain the same layout after record braces expand;
  repeated formatting remains stable.
- Browser formatter assets are published into an empty staging directory, so
  obsolete content-hashed assemblies cannot accumulate in the package. Formatter
  assembly metadata is independent of unrelated Git commits, and bundle paths
  are anchored to the repository root regardless of the invocation directory.
- Release instructions, package versions and hosted Learn references identify
  the same release while preserving the course's `preview-4` progress identity.

## [0.31.1] - 2026-10-29

### Added

- `lawspec learn` serves the packaged F#-first learning track without a project
  manifest. Six executable lessons pair worked examples with practice in F#,
  TypeScript or JavaScript, covering examples, property selection, generators,
  shrinking, replay and kept regression cases. The same artifact replaces the
  previous coffee-order tutorial on GoForge. Teaching review remains open;
  later lessons, capstones and the complete API collection remain deferred.
- The browser workspace includes independent Laws, Solution and Harness tabs,
  local formatting and execution, progressive hints, complete solutions,
  autosaved drafts and progress backup/restore. F# executes through Fable and
  the JavaScript harness with fast-check, separately from native .NET/FsCheck.
  Samples, mandatory definition checks, missing results and execution failures
  retain their own meanings; saved progress is not proof.
- A portable LawSpec tutor skill shares the generated course and executable
  projects with the browser app.
### Fixed

- Quantified-claim formatting uses parsed header, body and closing boundaries,
  keeping short arithmetic bodies together and long binders intact. Formatting
  before a learning run saves and executes the same complete project snapshot.
- The local Learn server serves JavaScript modules with the correct MIME type,
  including the compiler's JavaScript glue, and packages all required browser
  compiler, editor, formatter, runtime and font assets for local execution.

## [0.31.0] - 2026-10-26

### Fixed

- The installed npm package declares its own Go module boundary, so a host
  application's `go test ./...` does not collect the bundled example adapters
  before those examples have been generated.
- Rust groups block-like operands where its statement grammar requires it,
  including comparisons between record fields lowered to `match` expressions.
- Persistent layout caches preserve shared document graphs when loading them,
  avoiding the memory expansion caused by decoding each use as a separate
  tree. Existing compiler cache entries are recomputed; generated code and
  semantic identities are unchanged.

### Changed

- Complete and bounded scoped searches share one typed candidate body and enumerate
  their domain at runtime. Their ordered, three-outcome execution preserves
  short-circuiting and incomplete results. Finite quantifier and witness proof
  lowering likewise keeps candidate data and one scoped predicate instead of
  copying the predicate per candidate. Source comments retain the original
  checked proposition, independently of its execution plan.
- All 18 executable targets use compact finite test plans: ordered shared
  prefixes, value lists and inclusive integer ranges, with one shared check
  body per law. Cases retain stable indices, fresh attempt values, selection
  and failure context. Native runners register cases individually where their
  APIs support it; Rust uses runtime row loops with indexed failure reports.
  In the handler-bindings suite, the JavaScript test file shrinks from 1,096,011
  lines to 2,355 and Python from 1,127,192 to 2,535, preserving all 8,012 cases
  and rejecting both adapter mutations. Haskell shrinks from 92,352 to 2,235
  lines and Rust from 42,006 to 1,905. Generated test size is checked against
  source-relative byte and line limits, including compact layouts.
- Prolog registers individual PLUnit cases from the Python host's collected
  case metadata. Exact selection executes only the selected provider case;
  unknown, duplicate and incomplete results cannot supply completed evidence.
  Ordered Swift tests report individual starts and completions under a fresh
  run identity, checked against the native Swift Testing aggregate result.
- **Content identity.** Every type, declaration, handler, ability and law
  has a semantic hash of its checked structure and a presentation hash of its
  names, docs and spans ([Content identity](docs/explanation/content-identity.md)).
  Binders are positions, references are hashes, and mutually recursive groups
  are hashed together. Identity is structural: equivalent calculations can
  still have different hashes. Presentation-bearing plans and emitted chunks
  retain both hashes; pure execution and proof results can survive renames,
  line moves and doc edits when their other inputs remain unchanged.
- `lawspec test` keys results on semantic identity, compiler build, target,
  toolchain, adapters and execution settings, rather than generated file
  bytes. Native interfaces and recorded comparisons also retain the public
  names they can observe. A constructor rename that changes portable ordering
  changes semantic identity. Changed presentation is validated before execution
  reuse; mandatory definition validation remains independent of optional proofs.
- **Breaking in 0.31: proof tasks.** `programFingerprint` is replaced by a
  per-law `lawFingerprint` over semantic dependencies, encoding, machine width
  and proof settings. Receipts from public 0.30.0 and earlier must be recomputed.
  The lawspec-smtlib-v1 byte freeze is replaced by semantic invariance checks;
  this does not add a new proof backend or a kernel-checked certificate.
- **Breaking in 0.31: remote content hashes** are `blake3-semantic-1:` then
  the semantic hash, replacing `sha3-256:`. A 0.31 node cannot exchange remote
  definition identities with a 0.30 or earlier node. There is no pre-1.0
  identity migration.
- Acceptance records exact generated-byte hits separately from semantic
  execution hits. Reuse still requires matching compiler, toolchain, adapters,
  mutants and execution context; changed presentation is formatted and
  compiled/parsed before an earlier execution result is reused.
- BLAKE3 follows goforge's blake3sum design: unboxed words, an unrolled
  compression function and a batch `hashMany`. It is 9.2 times faster on
  20,000 48-byte inputs (97.5 ms to 10.6 ms) and 22 times faster on 4 MiB
  (432 ms to 19 ms), and agrees with the official vectors and blake3sum.

- **Breaking: generated Python names.** Generated Python is written to be
  read. Locals keep their source names, checked definitions are named after
  the definition (`_definitions.fee_model`, `lawspec_typed.settings`, with
  `_2` only on a clash) and typed helpers after their type (`to_settings`).
  Tests are named after the law and the example
  (`test_normalizers_agree__spaces_become_hyphens_punctuation_is_preserved`),
  and boundaries are numbered from 1. Anonymous records have a name from
  where they are used (`DeclinedDetails`) instead of `Record<digest>`.
  Adapters and native code that use the old names must be renamed.
- Generated Python writes text and bytes as Python literals, names the
  machine width (`MACHINE_BITS`) and the integers' draw limit once per
  module, imports only what it uses, and makes a case's `symbols` only when
  the case uses them. Each law's comment gives its name, source line, what it
  says and the statement its tests check, with source names and real
  characters; each test, definition and helper links to its source line.
  Assertion messages name the law and example and point at the expectation's
  line instead of repeating its text.
- Generated Python is laid out as `ruff format` (0.17.2, default settings)
  lays it out, at 88 columns rather than PEP 8's 79, and the Python runtimes
  are formatted the same way. Acceptance runs `ruff format --check` on every
  generated Python project (the formatted step).
- **Breaking: generated JavaScript and TypeScript names.** Locals keep their
  source names; checked definitions are named after the definition
  (`_definitions.feeModel` instead of `_definitions.evaluate0`), typed
  functions after the definition (`modelPeek` instead of
  `Def_modelPeek_a0205a6d`), typed classes after their type (`Pair` instead
  of `T_Pair`) and typed helpers after their kind and type
  (`fromPairInt64Int64` instead of `from_<digest>`). Anonymous records have a
  name from where they are used, and a data name that is still taken gets
  `_2`. Adapters and native code that use the old names must be renamed.
- Generated JavaScript and TypeScript are laid out as Prettier (3.9.10,
  default settings) lays them out, and the web runtimes and default handlers
  are formatted the same way. LawSpec prints the code itself, from a syntax
  tree, with a port of Prettier's printer; acceptance runs
  `prettier --check` on every generated JavaScript and TypeScript project.
  Text is written as string literals (never split mid-word), small integers
  and booleans as literals, `MACHINE_BITS` is named once per module, modules
  import only what they use, and each test, definition and class links to
  its source line. Each law's comment gives its name, source line, what it
  says and the statement its tests check. The assertion helpers, the seed
  option and the data generators' scalar table are the runtime's
  (`ls.check`, `ls.checkData`, `ls.seeded`, `primitiveGenerators`), so a
  test module holds only its laws.

- **Breaking: artifact and Prolog names.** HCL variables are named after their
  declarations (`settings`, and `type_settings` for a type-only variable)
  instead of `value_<identity>_<digest>`; schema `$defs`, ANTLR rules and
  manifest keys are named after their types (`settings`, `listText`,
  `boxUint8`) instead of `t_<digest>`, in spec order; ANTLR entry rules are
  `<type>Document`; manifest `types` are written as LawSpec writes them.
  Prolog modules are named after their unit (`example_payments`,
  `example_payments_model`) instead of `lawspec_<digest>`, PLUnit units after
  their test file, and the bridge's Python functions after their definitions.
  Adapters that name the old modules must be renamed.
- Artifacts are laid out to be read: YAML in block style (yamllint's
  defaults), JSON indented as `json.dumps(indent=2)` writes it, HCL as
  `tofu fmt` writes it with one validation block and message per restriction,
  ANTLR rules in the grammars-v4 layout, and a generated-file header on the
  Makefile. Prolog is printed as SWI-Prolog's `portray_clause/2` prints it, and
  the Prolog runtime is reformatted the same way; the Prolog project's Python
  host files and runtimes follow `ruff format`. Each entry, variable, rule and
  predicate links to its source line. The artifact validator and Prolog
  acceptance check these layouts (yamllint 1.37.1, OpenTofu 1.13.1, SWI-Prolog
  10.0.2, ruff 0.17.2).
- **Breaking: generated Go names.** Generated Go is written to be read and
  held to `gofmt`. Tests are named after the law and the example
  (`TestNormalizersAgree_SpacesBecomeHyphensPunctuationIsPreserved`,
  `_Boundary1` from 1, `_Property`), locals keep their source names, a
  checked definition's evaluator is `lawSpecEvaluateFeeModel` and its typed
  function `lsfFeeModel` (no digest suffix), typed helpers are named after
  their type (`lsfToValueSettings`), and anonymous records are named from
  where they are used (`PushDetails`) instead of `Record<digest>`; data names
  that still meet take `_2`. Native code that uses the old names must be
  renamed.
- Generated Go writes text as Go string literals and characters as rune
  literals, links each test and law to its source line, names a failing
  assertion's law and example and its expectation's line, shows text as text
  in failures, and leaves out unused `symbols`, `_ = x` markers and wrapper
  helpers. Every generated Go file, runtime copies included, starts with
  `// Code generated by LawSpec. DO NOT EDIT.`. Acceptance runs the `gofmt`
  of a pinned Go release (1.26.5, `test/locks/go/gofmt.txt`) in check mode on
  every generated Go project, and the Go runtimes are formatted with it.
- **Breaking: generated F# and C# names.** Generated .NET code is written to
  be read. Parameters, inputs and binders keep their source names, typed
  definitions are named after the definition (`LawSpec.TypedProgram.settings`,
  `Settings` in C#, with `_2` only on a clash), and each example's test is
  named after its law and example
  (`lawNormalizersAgree_spacesBecomeHyphensPunctuationIsPreserved`).
  Anonymous records have a name from where they are used (`DeclinedDetails`)
  instead of `Record<digest>`. Adapters and native code that use the old
  names must be renamed.
- Generated F# and C# write text as string literals, link each test, law and
  typed definition to its source line, and drop helpers that only forward
  (a law's scoped case when it has no handlers, resources or policies).
  Remote serving and evaluation, a typed operation's Result, a codec built
  by an expression and a model's callbacks are runtime functions the
  generated code calls (`Remote.serveDefinitions`, `Typed.tryResult`,
  `Codec.toNative`, `Model.call1`).
- Generated F# is laid out as Fantomas (8.1.0, default settings) lays it
  out, and the .NET runtime is formatted the same way; generated C# is what
  `dotnet format` leaves unchanged. Acceptance runs `fantomas --check` and,
  for C#, `dotnet format whitespace --verify-no-changes` on every generated
  .NET project.
- **Breaking: generated Erlang, Elixir and Gleam names.** BEAM output is
  written to be read. `lawspec_definitions` functions are named after their
  definitions (`fee_model`, not `evaluate_3`), `lawspec_abilities` functions
  after their abilities and handlers (`gateway_production`, not
  `ability_0_production`), and `lawspec_typed` functions and conversions
  after their definitions and types (`settings`, `from_dynamic_settings`),
  with `_2` only on a clash; a specialised copy is named from its definition
  and argument types. Binders keep their source names as Erlang variables.
  Each law's cases are functions named after the law and the case
  (`law_normalizers_agree__spaces_become_hyphens_punctuation_is_preserved`),
  boundaries are numbered from 1, ExUnit tests are named for their cases,
  and Gleeunit tests for the law and the case instead of `__case_N`.
  Anonymous records have a name from where they are used (a payload of
  `Declined` is the tag `declined_details`, the struct
  `LawSpec.Data.DeclinedDetails` and the Gleam type `DeclinedDetails`)
  instead of `Record<digest>`. Adapters and native code that use the old
  names must be renamed.
- Generated BEAM code writes text as binaries (`<<"café"/utf8>>`) and
  scalars through their runtime constructors instead of code-unit maps,
  integer arithmetic and comparison as Erlang's operators and other
  operations as named runtime functions (`lawspec_beam_scalar:add/4`), and
  a let as `bind(Value, fun(X) -> ... end)`. A law's identity is a macro
  written once, each law has the shared comment block, and every case,
  definition and typed function links to its source line; test modules
  name their specification in their header. ExUnit test modules name only
  their laws (`law/4` in the new `LawSpec.Beam.ExUnitCases` test runtime).
- Generated Erlang is laid out as `erlfmt` 1.8.0 lays it out, Elixir as
  `mix format` (Elixir 1.20.4) and Gleam as `gleam format` 1.19.0, each with
  its default settings, and the BEAM runtimes are formatted the same way.
  Acceptance runs each in check mode on every generated BEAM project (the
  formatted step), pinned in `test/locks/beam-formatters.txt`.
- **Breaking: generated Haskell names.** Generated Haskell is written to be
  read. Binders keep their source names, checked definitions are named after
  the definition (`Definitions.feeModel`, `Typed.feeModel`, with `_2` only on
  a clash), spec handlers after the handler (`fakeGatewayHandler`), typed
  conversions after their type (`toPayment`, `fromNativeListInt32`), and
  model and remote definitions take their arguments through `LS.uncurried`.
  Tests are named after the law and the example
  (`lawNormalizersAgree_spacesBecomeHyphensPunctuationIsPreserved`), and
  boundaries are numbered from 1 (`_boundary1`). Anonymous records have a
  name from where they are used (`PushDetails`) instead of `Record<digest>`.
  Adapters and native code that use the old names must be renamed.
- Generated Haskell is printed by precedence, with no parentheses around
  atoms, and laid out as `ormolu` (0.9.0.0) lays it out; the Haskell runtimes
  and default handlers are formatted the same way. Acceptance runs
  `ormolu --mode check` on every generated Haskell project (the formatted
  step), remembering files it has passed by their content. Text is a Haskell
  string literal (`LS.textScalar "café"`), never one code point per line.
- Generated Haskell tests hold only their laws: the assertion, the seeded
  Hedgehog check (`LawSpecTesting.holds`), checked values
  (`Schema.checked`, `Schema.literal`, `Schema.built`, `Schema.same`) and
  adapter calls (`Codec.call1` to `call8`, `perform1` to `perform8`) are in
  the runtime. A test module names its machine width, schema, scalar codecs
  and the integers' draw limit once, imports only what it uses, and each
  law's comment, test, definition and handler links to its source line.
- **Breaking: generated Swift names.** Generated Swift is written to be
  read. A law's inputs, a definition's arguments and every binder keep their
  source names; typed definitions are named after the definition
  (`LawSpec.TypedProgram.settings`, a specialised copy `countListInt32`,
  with `_2` only on a clash) instead of carrying a digest; specialised and
  compiler-made entries lose their digests too. Tests are named after the law
  and the example (`lawNormalizersAgree_spacesBecomeHyphensPunctuationIsPreserved`,
  with readable `@Test` display names), and a law's statement is a helper
  named after the law. Anonymous records have a name from where they are used
  (`DeclinedDetails`), and acronyms in lowerCamelCase names are lowercased
  whole (the case `usd`, not `uSD`). Adapters and native code that use the
  old names must be renamed.
- Generated Swift writes text as Swift string literals, a long machine or
  scenario spec as a multiline literal, and the crypto vectors as one
  multiline literal. Each law's comment gives its name, source line, what it
  says and the statement its tests check; each test, definition, data type,
  typed function and spec handler links to its source line, and assertion
  messages name the law and example and point at the expectation's line.
  Files start with `Generated by LawSpec from <spec>. Do not edit.` and a
  blank line, then sorted imports. Dead values (`_ = Value.bool(true)`) and
  a law's case that only forwards to its statement are gone.
- Generated Swift is laid out as `swift-format` (6.3.0, from the Swift
  toolchain, default configuration) lays it out: two-space indentation, 100
  columns, one item a line when a call, array or signature does not fit,
  trailing closures and grouped integer literals. The Swift runtime and the
  `Package.swift` scaffold are formatted the same way. Acceptance formats a
  copy of every generated Swift project with `swift format` and fails on any
  difference (the formatted step).

- **Breaking: generated Rust names and tests.** Each Rust law is a module
  named after it. Examples remain native `#[test]` functions, such as
  `law_normalizers_agree::spaces_become_hyphens_punctuation_is_preserved`.
  Boundary and exhaustive tests walk a compact cover at runtime, with stable
  row indices and values in failures; generated cases use the `property` test.
  `lawspec test` selects a law's tests by its module. Inputs and binders keep
  their source names; checked definitions, typed functions and operation
  bridges are named after what
  they implement in snake case (`fee_model`, `count_list_int32`,
  `perform_store_text_save`) instead of `evaluate_<n>` and digest suffixes;
  anonymous records are named from where they are used (`DeclinedDetails`);
  a handler from the context is typed by its binding. Adapters and native
  code that use the old names must be renamed. Actors' handler methods are
  snake case too (`withdraw_all`, `tell_withdraw_all`). The tests of one
  generated file run one at a time (`ls::with_stack`), as a law's cases
  share what they acquire; tests the harness orders run on `ls::on_stack`.
- Generated Rust writes text as Rust string literals, never split, links each
  law, test, adapter call and definition to its source line, and gives each
  law a comment with its name, what it says and the statement its tests
  check. A failing expectation names its law, its example and its line, and
  the runtime says how the values differ (`ls::expect_equal`, `ls::called`).
  Seed and failure-database settings, handler locking, remote definitions,
  served actor messages (`ls::net::message`), resource brackets
  (`ls::bracket`) and session listening move into the runtimes. Generated Rust carries no
  blanket `allow` attributes and builds without warnings.
- Generated Rust is laid out as `rustfmt` (1.97.1, edition 2024, default
  settings) lays it out, by a Rust layout module that follows rustfmt's
  rules for calls, chains, match arms and lets, and the Rust runtimes are
  formatted the same way. Acceptance runs `rustfmt --check` on every
  generated Rust project.

- **Breaking: generated JVM names.** Java, Kotlin, Scala and Groovy keep
  the specification's names: locals keep their source names in camel case,
  checked definitions and typed helpers are named after the definition
  instead of `evaluateN`, tests after the law and the example
  (`normalizersAgree_spacesBecomeHyphensPunctuationIs`), and anonymous
  records after where they are used (`PushDetails`) instead of
  `Record<digest>`. Adapters and native code that use the old names must be
  renamed.
- Generated Java uses Allman braces with Google Java Style's other rules;
  Kotlin is laid out as ktfmt 0.64 (kotlinlang style) lays it out; Scala as
  scalafmt 3.11.5 (default configuration) accepts it; Groovy specifications
  use Allman braces and pass CodeNarc; Clojure is laid out as cljfmt lays it
  out. Acceptance checks each with its formatter (the formatted step):
  Checkstyle 14.3.0, ktfmt, scalafmt, CodeNarc 4.0.0 and cljfmt 0.16.6.
- JVM tests write text as the language's string literals, name the machine
  width and schema once per file, and point each assertion at its source
  line; each law's comment gives its name, source line and statement. The
  Kotlin and Scala tests' scalar generators and checks moved into the
  runtime (`LawSpecScalars`, `LawSpecTesting`), so a test file holds only its
  laws. Groovy's Spock specifications are generated from the plan instead of
  rewritten from the Java tests, and Clojure's tests show the law's
  statement.
- JVM property draws are flat: each sub-draw of a harness strategy is a
  named function defined before its use (`gridCandidate`, `rowsOption1`),
  drawn through `LawSpecDraws.oneOf`, `frequency` and `suchThat` (Kotlin,
  Scala) or named suppliers (Java), instead of one nested closure per step.
  Lets leave constructor arguments, match scrutinees and (in Java) strict
  argument lists, and Java builds a value with its fields last
  (`SCHEMA.construct(type, tag, bits, symbols, fields...)`), so nested
  values indent once per level.
- A Scala unit whose tests would exceed 20,000 lines gets a file per law
  (`<Unit><Law>Law.scala`) beside its `<Unit>LawSpecTest` object, and a long
  chain of one boolean operator is `LawSpecScala.anyOf`/`allOf`, which
  scalafmt can lay out.
- Acceptance's formatted step reads `acceptance/<suite>/<target>/unformatted.txt`:
  a generated file it lists (path, then the reason) is not checked, and the
  step reports it. Keywords' Java stub uses it: its `_class` adapter, the
  documented escape of a Java keyword, is not a name Checkstyle's Google
  rules accept.

- Swift codecs, Java actor/mailbox/session layout, Groovy stubs and the
  Clojure bridge consume structured documents and interface metadata instead
  of re-reading generated source. Definition source links use source names,
  and labelled-law display names no longer carry an internal quote marker.
- Scala calls constructors with no non-`Unit` arguments directly from Scala,
  avoiding the unnecessary Java-to-provider-Scala edge in the asynchronous
  binding fixture. Constructors with values retain the Java bridge where raw
  generic casts are needed. Scala build failures capture commands, Bloop
  configuration and class inventories before cleanup; this is not a general
  Bloop race fix.
- Replace project and package JSON manifests with `lawspec.edn`. The component
  and published contract identities are explicit; obsolete JSON is rejected.
- Native runtimes, editor discovery, examples and test tooling use the same
  manifest. Optional verification still leaves definition validation mandatory.

### Added

- Shared foundations for readable output on every target: a naming service,
  per-target string escaping tables, source links from Core origins, record
  display names, and per-target layout profiles (brace style, indent, width,
  trailing commas, blank lines, import order), with display widths and
  printability from pinned Unicode 17.0.0 tables.
- `LawSpec.Code.Doc.flatReserve`: columns a flat layout keeps free without
  printing anything, as swift-format keeps one for the trailing comma an
  array gains when it breaks.
- **Breaking:** `lawspec explain` has three views: `--view eng` (plain
  English, the default), `--view math` (mathematical notation) and `--view dev`
  (LawSpec notation with types, examples and native conformance). The values
  `developer`, `business`, `formal` and `evidence` are removed. Each one is an
  error that names its replacement: `dev`, `eng`, `math`, or
  `lawspec evidence <unit>::<law>`.
- `lawspec explain --json` prints the chosen view as records with `view`,
  `law`, `name` and ordered `sections` of `lines`. The text output is derived
  from them. Records no longer copy the typed assertion, inputs, examples or
  evidence; `check --json` and `lawspec evidence --json` report those.
- The compiler words explanations. The new `explain` method is in the API,
  with `ExplainRequest`, `ExplainResult` and `Explanation` types. The CLI calls
  it, so CLI and API give the same text, and the native and WASM compilers
  agree byte for byte.
- The dev view brackets terms only where LawSpec's precedence needs them, for
  example `a > 0 and b implies f a = X`.
- Local, Git-tag/revision and SHA-256 HTTPS archive contract dependencies,
  `lawspec.lock.edn`, fetch/update and locked/offline execution.
- Deterministic contract archives and the checked `lawspec/component` SDK and
  `lawspec describe --json` descriptor for CALM consumers.
- Completed evidence can identify a component independently of its contracts,
  retaining architecture, implementation and selected contract content digests.

## [0.30.0] - 2026-10-23

### Added

- Triple-double-quoted multiline text literals (`"""..."""`) support ordinary
  quotes within their content and share existing text escapes. Literal
  whitespace, newlines and Unicode are preserved without implicit indentation
  removal. Parser recovery, formatting and editor highlighting recognize the
  same delimiters.

### Changed

- Acknowledged law mismatches are called **known discrepancies**. Use
  `known discrepancy "reason"` in harnesses, `knownDiscrepancy` in API fields,
  and `known-discrepancy` in evidence and native observations. The prior
  `known failing` vocabulary is replaced in this pre-1.0 interface.
- A known discrepancy assigns no fault to the specification or implementation;
  human review determines whether either or both need correction. Unexpected
  passing checks still fail the run and request review before removing the
  annotation. Concrete execution failures and proof refutations retain their
  meanings, and mandatory definition validation is unchanged.

### Fixed

- Current observation reports use neutral discrepancy wording for older stored
  runs while preserving the archived receipt and its freshness status.
- Formatting preserves trailing whitespace on the opening line of a multiline
  literal, retaining its exact text value across repeated formatting.

## [0.29.2] - 2026-10-22

### Fixed

- Unknown literal constructor diagnostics point at the rejected name rather
  than the following punctuation, table row or block closer. Independent
  constructor errors continue to be collected together.

## [0.29.1] - 2026-10-22

### Fixed

- Parsing now reports independent errors together across fields, collection
  items, table rows, law sections, declarations, harness settings and files.
  This includes repeated bad constructors and general syntax errors. Recovery
  preserves source locations and block opener links, keeps quoted tokens
  opaque, and never admits a partial program or writes a formatting result.

## [0.29.0] - 2026-10-22

### Changed

- `lawspec fmt` parses syntax without compiling by default, including sources
  whose definitions or imports are unfinished. `--compile` opts into checked
  formatting before any write; `--check` works with either mode. SDK formatting
  remains checked by default and accepts `compile: false` for parsing alone.
- Source formatting uses separate brace lines and two-space fields for record
  types, including one-field and nested records, with one field per line.

## [0.28.0] - 2026-10-22

### Added

- Laws about observed histories: `law n in history h is definition: the
  complete history holds P` (closed: proved or refuted) or `the history so far
  holds P` (open: proved, refuted, or the new status `pending` while what
  comes next decides). A deadline is refuted as soon as an entry is observed
  past it.
- Model laws with deadlines (`whenever P, Q within 24h`) in whole
  microsecond ticks, only through the model's `wait` command; a
  missed deadline is refuted with the run and the time waited. For models
  the explicit search cannot finish, `lawspec prove` proves an invariant by
  induction, or by an invariant Z3's Spacer proposes and plain queries
  re-check, and refutes one with a bounded run the evaluator replays.
- Laws about a model's runs: `property` declares a claim in plain words
  (`always`, `eventually`, `whenever P, Q`, `never P before Q`, `until`),
  and `law n in model m [assuming [strong] fairness for c] is definition:
  every run holds P end definition end law` (or `some run holds P`) checks it
  over the model's reference by an in-house explicit-state search, shared by
  the native and WASM compilers. A law is proved with the number of states
  explored, refuted with the run that breaks it, or incomplete past the
  search's bound; native conformance keeps its own evidence.
- `lawspec prove` quantifies `Rational` inputs exactly (never an irrational
  witness), handles `Decimal`, and reasons about `Float32` and `Float64` with
  IEEE equality: NaN differs from itself and the zeros are equal. A law true
  for reals but not floats is refuted with a float the evaluator confirms.
- `lawspec prove` reasons about `Text`: joining, length, slices, decimal
  text, ordering, `starts with`, `ends with`, `contains` and
  `matches regex`, using UTF-32BE to preserve the complete Unicode scalar
  domain through U+10FFFF despite Z3's smaller alphabet. List length and joining are
  supported too, and the codec portfolio and unbounded laws of the
  Chapter 6 reference models are proved.
- `lawspec prove` proves laws by induction. A law's harness says
  `prove by induction on xs`, citing other laws with `using "|a|`; with no
  setting, a law with one list-like input gets one try. Each case is its own
  task with its own receipt, a law rests on the laws it cites, and a case
  whose model the law survives reports that the induction hypothesis is too
  weak. The harness can also choose how recursion is unfolded:
  `prove by unfolding step by step [up to n times]`,
  `prove by solver recursion`, or both in turn (the default). Unproved laws
  over recursive definitions get a counterexample search, so obviously false
  ones are refuted.
- `lawspec prove` handles laws over recursive definitions. Each task gives Z3
  the definitions unfolded step by step (guarded axioms with fuel, as Why3
  and Dafny do) and by solver recursion (`define-fun-rec`); the host tries
  them in turn, and the evidence records which one proved the law and every
  attempt.
- The laws about a function are checked together: completeness, overlap,
  conflict and vacuity, on by default. A `laws for f are ... end laws` block
  states claims (`complete over`, `without overlap`, `without conflict`) and
  excuses checks with a reason (`partial`, `overlap allowed`,
  `conflict allowed until`, `vacuity allowed for`), until a project version
  or a UTC date-time. An excused failure is `exempted`, a new status weaker
  than `assumed`, and keeps its counterexample; an expired exemption is
  `refuted` and fails the build. The `exhaustive` layer decides finite
  domains; `lawspec prove` sends the rest to Z3, and the evaluator confirms
  every input Z3 gives. `lawspec.json` gains `projectVersion`.
- A new evidence status, `refuted`: a law a confirmed counterexample shows
  false (the compiler's exhaustive check, or a Z3 model the reference
  evaluator confirms). The build still fails with a `refuted` diagnostic, and
  `lawspec evidence` lists the law under `REFUTED` and exits with status 1.
- Z3 proof tasks cover data (`lawspec-smtlib-v2`): enums, records,
  alternatives, structural records, `Maybe`, `List` and `Either` become SMT
  datatypes whose field refinements are part of their well-formedness. The
  refund policy and order lifecycle laws in `examples/rc1` are proved, and a
  counterexample over data is read back and confirmed by the evaluator.
- `lawspec prove` validates counterexamples. When Z3 finds a law's negation
  satisfiable, it gives values for the law's outer inputs, and the compiler
  re-checks the law at them with its reference evaluator. A confirmed law is
  `refuted` with its inputs, and `prove` exits with status 1. Unconfirmed
  values are a `proof-translation` diagnostic, never a refutation.
- `lawspec-smtlib-v1` proof tasks are frozen byte for byte, checked against
  a corpus of every current task. The compiler can name a later encoding,
  `lawspec-smtlib-v2`, for tasks that need new features.
- A definition may rely on an ability operation's refined result. The
  generated code checks each such result where the definition performs the
  operation, and stops the definition if a handler broke the type.
  `lawspec evidence` reports each check as `runtime-checked`.
### Changed

- **Breaking:** `Maybe`'s values are now `Present x` and `Absent`. They were
  `Just x` and `Nothing`. The type is still `Maybe a`. The old names are not
  aliases: a source that uses them is refused, and the error names the new
  constructor. Generated code follows the new names wherever LawSpec's
  constructors appear: data tags (`Maybe::Present`, `Maybe::Absent`), the
  Python, JavaScript, TypeScript and JVM `Present` and `Absent` classes, the
  Go `LawSpecPresent` and `LawSpecAbsent` helpers, the C# `Maybe.Absent`
  helper, the typed Java `Maybe.present`, `absent` and `isPresent`, the
  Erlang and Elixir `present` and `absent` atoms, rendered values, the
  editor grammar and the npm names. Native mappings are unchanged: Rust,
  Swift, Scala, F# and Gleam keep their options, and Haskell keeps `Maybe`.

### Fixed

- Proof execution discards imported settlement answers, checks the complete
  solver protocol for law-set and model tasks, and records model solver
  identities and raw output. An unavailable model solver stays explicit.
- Model induction keeps an unencodable command obligation incomplete rather
  than proving only the remaining steps. Reachability counts obey the search
  bound, and unfinished history searches cannot refute a law. Open history
  deadlines stay pending, late responses fail, and backwards times are refused.
- Go harness statistics belong to each test run, so a law's boundary tests no
  longer reset its property test's counts while they run in parallel. Python,
  JavaScript, Rust, Haskell and Java (with Kotlin, Scala, Groovy and Clojure)
  keep statistics per run too.
- The workflows example's `|an all group's checks run at the same time|` law
  checks that the two slow checks overlapped in time, on every target,
  instead of timing the call against 550 ms, which failed on a loaded machine.

## [0.27.0] - 2026-10-21

### Added

- The `prolog` program target uses SWI-Prolog and Janus with checked schemas,
  native functions and handlers, Hypothesis generator factories, PLUnit
  selection, replay and structured incomplete execution evidence. Its reference
  page records supported interfaces and remaining acceptance work.
- Prolog native bindings support qualified record/variant/unit representations,
  resolved nested field layouts, retained native handle tokens, constructors,
  methods and typed native exception mappings, including message products.
- The `hcl`, `yaml`, `antlr4` and `make` artifact targets emit checked
  configuration, schemas, syntax grammars and ordered CLI pipelines. Missing
  inputs and unsupported constraints remain explicit; artifact generation
  does not claim application law execution.
- Generated Rust handlers expose supported construction and state
  snapshot/restoration methods for embedding checked reference models.
- `lawspec evidence --attestation` links each law `lawspec test` recorded
  under the attestation's run id to that run as completed, with its outcome
  and the run's exit code. An attestation whose `execution.status` is
  `wired` or `running` stays planned and says why.
- Evidence reports a completed run's architecture, topology and application
  identities and, per dependency, its node, edge, contract, implementation
  and whether the real provider or a fixture implemented it, with the
  history it ran against (the completed history digest, else the
  stand-in's). Each law lists its providers.

### Fixed

- BEAM workflow acceptance checks observe overlapping checks within their own
  runtime instead of a host-speed deadline. Sequential and unrelated-runtime
  mutants must fail the concurrency law. Erlang's hedge check observes the
  winning attempt and cancellation of its stalled predecessor, with an explicit
  missing-hedge control.
- Cached `lawspec evidence` keeps explicit running or wired environment
  attestations planned. Passing native tests no longer relabel an unfinished
  environment as executed wiring. Completed documents retain their outcomes;
  older receipts without execution states keep their existing meaning.

- ANTLR includes concrete declaration inputs and exports typed EOF parser
  entries with exact schema references. Overlapping generic representations
  retain their expected type; closed indexed inputs remain explicitly unsupported.
- Prolog application and generator modules retain qualified predicate names
  without conflicting imports into the global `user` module.
- Prolog retains the host harness's seeded ordering, parallel execution and
  shared-resource scopes in one selected test session. Per-slot reports keep
  incomplete worker results distinct from failures and successful cases.
- Cancelling an async Prolog waiter releases timeouts and losing hedges
  without joining still-running native work at event-loop shutdown. Worker
  contexts and structured incomplete results remain attached to their calls.
- Cached network replies tolerate a caller that already closed, as original
  replies do. Duplicate requests still reuse their recorded result.
- Prolog uses plain assertions and standard Python tracebacks for large
  generated suites. Optimized Python is rejected before native execution or
  cache reuse, so removed assertions cannot produce successful law evidence.
- A complete empty input domain retains its Core evidence without planning a
  nonexistent native test. Unexpected empty native discovery still fails.
- A stand-in's history digest, and other observations of a run, no longer
  make attested results stale; results are keyed by wiring only.
- An environment attestation stored inside the project is no longer a
  project input, so rewriting it as the run completes leaves results fresh.
- A refinement alias in an ability operation's signature elaborates, and its
  implied result law is generated; a type that cannot reach Core is reported
  at the declaration that uses it.

## [0.26.0] - 2026-10-19

### Added

- Mandatory named endings for every block, including units, ability law groups,
  harness law groups, let expressions and generator binds. Handler clauses use
  explicit `operation` openers and `end operation` closers.
- Grammar profile `1.0-rc.2`, shared by compiler and authoring consumers.

### Fixed

- Formatter source spans survive wrapping and indentation changes, preserving
  line-scoped generator expressions and phrase names on repeated formatting.
- Source formatting indents continued applications and expectations, aligns
  record fields and closers, and keeps long phrase declarations together.
- Both Chapter 6 entry points use the current grammar with readable nested
  cases, conditionals, records and expectation tables.
- Harness strategies expand parameterized refinements and retain dependent
  predicates during generation and shrinking.
- Generated Kotlin registrations fit JVM method limits, and Haskell test
  components avoid excessive optimization of large generated test expressions.
- Large JVM suites share assertion bodies and Scala registration traits retain
  every case without exceeding class-size limits. Haskell boundary helpers
  retain fresh symbol contexts, checked inputs and per-case handler execution.
- Explicit BEAM harness strategies supply observations alongside finite checks;
  coverage uses actual strategy trials, and known failures cannot bypass their
  strategy validation or coverage checks.
- Closed record handler initializers preserve distinct local bindings.
- Indexed generation traverses intervening structural records while preserving
  constructor guards and dependent restrictions.
- WASM transfers generated JSON directly as UTF-8 and reclaims transport
  buffers between serialized calls; the host queue releases completed responses.
- Large Groovy and Clojure exports release Java conversion inputs earlier.
  Shared WASM startup uses GHC's in-place compaction within wasm32's address
  limit, preserving the complete generated projects and test domains.

### Removed

- Pre-1.0 migration tooling, APIs and compatibility grammars. Active source and
  consumers are updated directly until the API is stable.

## [0.25.0] - 2026-10-18

### Added

- Optional case warnings through `lawspec check --warn-matches`, SDK requests
  with `warnMatches: true`, and the VS Code `lawspec.warnMatches` setting.
  Findings retain source spans and remain separate from compiler errors and
  law evidence. An empty warning list does not prove that every branch is reachable.

- Checked documentation rejection examples with `reject=<diagnostic-code>`.
  Each fixture requires exactly its expected compiler diagnostic, preserves
  failure context and reports unexpected acceptance after editing.
- Canonical authoring with `function` and `procedure`, phrase names, explicit
  record and alternative payloads, first-matching cases, readable equality
  wording and nested logical quantifiers.
- Checked mappings over resolved scalar, record, constructor and collection
  constants. Typed Eq detects duplicate and non-reflexive keys; complete finite
  coverage or an explicit fallback is required. Complete mappings derive
  preimages and, when justified by unique outputs, a Maybe-valued inverse.
- Formatting, validated project migration from 0.24, four explanation views,
  and compiler-backed editor support. Ordinary interfaces use API schema 5,
  configuration version 2 and the technical language profile `1.0-rc.1`.
- A canonical Chapter 6 specification, with independent native Python oracles
  for all A-instruction addresses and C-instruction combinations.
- Scoped native execution evidence shared by the four explanation views,
  including current/stale inputs, actual completions, seeds and failure output.
  Interrupted or undiscovered checks cannot reuse an older successful result;
  sampled model runs remain distinct from proofs.
- Refund policy and native conformance examples, contradictory requirements
  with concrete refutations, and a stateful order-processing example.

### Changed

- Formatting omits optional record-type field commas using the parser's source
  inventory, retaining commas in values, patterns, tuples, comments and text.
- Formatting preserves line-scoped scenario arguments, including command
  bindings, parallel branches and recovery, while wrapping surrounding code.
  Multiline literal contents retain their whitespace, and block endings after
  a closing quote update the indentation of subsequent declarations.
- Documentation highlighting now uses the editor's shared TextMate grammar and
  tokenizer. Phrase names end at their delimiter, and canonical function/type
  syntax receives the editor's scopes. Highlighting asset failures preserve
  readable source and compiler interaction.
- Formatting retains the indentation of abilities, stateful handler operations
  and handled expressions, including conditional initializers.
- Source formatting covers workflows, models, actors, supervisors, protocols,
  scenarios, resources, wrappers, refinements and harness groups. Paired scenario
  and benchmark names remain indivisible; words inside them do not affect block
  indentation. A top-level `handle` declaration does not open an expression block.

- Law verification layers are selected independently and default to none.
  Definition validation and deliberately deferred runtime contracts remain
  mandatory. New-project instructions explicitly select starter law checks.
- Model checks can be selected independently on all 17 native targets while
  actor and supervisor APIs remain available to ordinary law tests. Native
  manifests register model checks, and runners require their actual completions.
- Canonical `Set` uses Eq and first-occurrence order; legacy ordered-set uses
  migrate to `SortedSet`. Canonical numeric names distinguish `Whole` and `Nat`.
- Validated payload transport preserves indexed, GADT and existential metadata.
  Unsupported source, population, dependency and native-binding correspondence
  continues to block migration writes.
- Java and Groovy structural property checks retain seeded generation and native
  shrinking without exhausting a small domain's JetCheck generation trees.
  Go equality generation handles payload-free alternatives alongside payloads.

## [0.24.0] - 2026-10-13

### Added

- A Scala target (`--target scala`): Scala 3.9 over the shared JVM runtime,
  built and tested with Scala CLI (`scala test .`) in sbt's source layout.
  Data types are case classes and enums, and the built-in types are Scala's
  own: `List`, `Option`, `Either`, `Set`, `Map`, `Queue`, `Vector`, `BigInt`,
  exact `BigDecimal`, `FiniteDuration` and `IArray`. Abilities are traits,
  and an adapter or operation that fails with `E` returns `Either[E, R]`;
  async adapters return `Future`. Laws are ScalaTest suites whose properties
  run on ScalaCheck 1.20.0 with LawSpec's shrink-tree generators, so shrinks
  stay inside refinements and `LAWSPEC_SEED` replays a run
  (DEC-scala-property-library). Checked definitions run on the shared JVM
  bodies, typed where the plan allows; actors, supervisors, sessions,
  mailboxes, remote evaluation, the secure network, post-quantum crypto, the
  built-in abilities' default handlers, native bindings and every harness
  feature (strategies, cover, targeted search, the failure database, retries,
  timeouts, order random, parallel units, benchmarks and JUnit reports) are
  supported. `lawspec test --coverage` measures Scala with Scala 3's own
  instrumentation and the scoverage reporter, with nothing to install.
- Typed BEAM code: on Erlang, Elixir and Gleam, a checked definition whose
  values all have native forms, and a spec handler whose clauses are all
  typed, run as native Erlang in `lawspec_typed`, over each language's own
  tuples, structs or custom types, with `KeyVal` as maps and `Set` as
  version 2 `sets` whose entries and items come out in the portable order.
  Integers are checked where their type bounds them, raise and attempt fail
  as the dynamic code does, and definitions that perform other abilities'
  operations take the handler context. A typed handler keeps its state in
  its cell's process and runs each operation there, so an operation copies
  only its arguments and result; `cluster_typed_state` and
  `cluster_set_typed_state` read and replace that state without
  conversion. `lawspec-dev bench kafka` has Erlang, Elixir and Gleam
  drivers: at 10,000 produces the workload took 34 to 36 seconds on the
  dynamic path and 0.02 to 0.03 seconds typed, and a million produces now
  run at 400,000 to 770,000 operations a second. `--typed` reports the BEAM
  plan too.
- Groovy target (`--target groovy`) on Groovy 5.0, Gradle and Spock 2.5. Groovy
  runs over the Java model: the data types (records and sealed interfaces),
  codecs, ability interfaces, checked definitions, actors, sessions, mailboxes,
  the network and the secure handler are the Java target's, compiled jointly
  with the Groovy sources. Adapters and bound application code are Groovy
  classes checked with `@CompileStatic`, and each unit's laws are a Spock
  specification with a feature per test, named in words. Properties run on
  JetCheck with LawSpec's generators, so shrinks stay inside refinements, and
  `LAWSPEC_SEED` replays a run; `order random` and `parallel` become a seeded
  feature order and Spock's concurrent execution. The surveys behind the
  property libraries are DEC-groovy-property-library and
  DEC-clojure-property-library.
- Clojure target (`--target clojure`) on Clojure 1.12 with deps.edn,
  `clojure.test` and test.check. Clojure runs over the Java model too, which
  `lawspec.build` compiles with the JDK's compiler. Each unit's adapters are
  functions of a namespace, called through a generated Java bridge, and
  values cross as Clojure data: tagged maps (`{:lawspec/tag
  :payment/approved, :cents 500}`) or a tag alone for a constructor without
  fields, vectors, sets, maps, nil for Maybe's nothing, `[:left e]` and
  `[:right a]`, and failures as ex-info. Native handlers are maps of
  operations. `lawspec.json` binds functions, handle constructors and
  methods, handlers and failures (an ex-info's `:type`) to Clojure.
  Properties run on test.check: LawSpec's generators make rose trees whose
  shrinks stay inside refinements, and `LAWSPEC_SEED` replays a run; a
  namespace's `test-ns-hook` gives `order random` and `parallel`.
- A Swift target (`--target swift`) on Swift 6.2 and later, with SwiftPM and
  `swift test`. Its runtime is written for Swift 6 with strict concurrency:
  structs and enums with associated values (`indirect` where recursive) in
  LawSpec's order, exact integers, persistent lists (`PersistentList`) and
  sorted collections, typed throws for failures, abilities as protocols,
  `async` adapters, supervised actors whose messages also have `async`
  overloads, single-use session ends, mailboxes, a virtual clock, workflow
  policies, remote evaluation and the secure network on the shared wire
  format, and post-quantum crypto from CryptoKit (macOS 26), with the
  runtime's own SHAKE256 and SLH-DSA where CryptoKit has none. Tests are Swift
  Testing functions; no maintained Swift property library shrinks inside
  refinements and replays from a seed, so properties run on a small
  shrink-tree engine in `LawSpecTesting`, with `LAWSPEC_SEED` replay. Models,
  linearizability, scenarios and the whole harness run around it.
  Definitions whose values all have native types run typed, with self tail
  calls as loops, and each spec handler is a native class with its state to
  read or restore. `lawspec test`, `lawspec doctor` and `lawspec examples`
  support it. See [Set up Swift](docs/how-to/targets/swift.md).

### Fixed

- Erlang and Elixir: a data type named after a built-in type that a module
  may redefine, such as `Record`, no longer makes `lawspec_data` warn. The
  type takes its qualified name, and its constructors keep their tags.
- Erlang and Elixir: EUnit and ExUnit now allow a law, model check or
  benchmark ten minutes on top of its own timeouts. This is a guard against
  hangs, not a budget. Before, the limit was 60 s, and a law that retries
  over a lossy network on the real clock could run past it on a loaded
  machine.
- BEAM parallel model checks pause with a run of yields instead of a 1 ms
  timer, which a loaded machine stretches across hundreds of runs.
- Refined record fields are now generated instead of filtered. On Python, a
  constructor field refined by a regex also draws samples of that regex. On
  every target, a data input whose refinement matches one of its fields
  against a regex (`validPet p`) now starts from values whose field matches.
  This stops Hypothesis's `filter_too_much` health check from failing.

## [0.23.0] - 2026-10-12

### Added

- F# and C# targets (`--target fsharp`, `--target csharp`) on .NET 10, with
  xunit.v3 on Microsoft.Testing.Platform and `dotnet test`. F# gets a runtime
  written for it: records and unions in LawSpec's order, exact integers,
  persistent collections, `Result` for typed failures, abilities as
  interfaces, `Task` for async, typed actors and supervisors, single-use
  session ends, mailboxes, a virtual clock, remote evaluation and the secure
  network on the shared wire format, and post-quantum crypto from .NET with
  BouncyCastle where .NET lacks it. Properties run on FsCheck 3.4.0, driven
  from the xUnit facts: LawSpec's refinement-directed generators are FsCheck
  generators of shrink trees, so shrinks stay inside refinements, and FsCheck
  runs, sizes, shrinks and replays (`LAWSPEC_SEED`) the cases; generator
  bindings return FsCheck Arbitraries. Models, linearizability, scenarios and
  the whole harness run around it. C# runs over it: the program's model is a generated F#
  project, and adapters, entries, the embedding API and tests are C#, with
  `LawSpec.CSharp` as the compatibility layer. Definitions whose values all
  have native types run typed, over the program's own F# types with checked
  .NET integers, and each spec handler is a native class with `Result`
  try-forms and its state to read or restore (typed handlers keep it native).
  Native bindings, `lawspec test`, `lawspec doctor`, the native payments
  example and `lawspec-dev bench kafka` cover both targets. Every acceptance
  suite passes on both, with its mutants rejected, and the tutorial lessons
  have F# and C# implementations. Text in a Set or a KeyVal orders by code
  point on .NET as everywhere: F#'s own string order (by UTF-16 unit) is
  never observed, as items, keys, entries or a comparison. See the F# and C#
  setup guides.
- The collections suite checks that text keys and items order by code point,
  with a character outside the Basic Multilingual Plane beside a fullwidth
  letter, on every target.
- `lawspec evidence` says which tested laws ran against stand-ins. It reads
  an environment attestation, a versioned JSON document any tool may write
  for one run: the environment, the run's id and times, and for each
  dependency its endpoint, whether it was reached, and whether it was the
  real dependency or a stand-in (with the stand-in's identity, version,
  declared conformance level and optional history digest). A dependency is
  matched by name to an ability whose production handler a law runs under
  (`unit::Name` or `unit::ability::Name`) or to an adapter or bound native
  function the law calls. Each such law whose tests ran gets a line, and
  `--json` the fields `environment`, `environmentRun` and `against`; an
  `ENVIRONMENT` section lists the dependencies. It is reporting only: no
  status changes and no law means anything different.
- `lawspec evidence --attestation <file>` and `lawspec test --attestation
  <file>`, or `attestation` in `lawspec.json`, name the attestation. `lawspec
  test` keeps it with the run's results in `.lawspec/results`, so a later
  `lawspec evidence` shows the attested run each law last passed in; a law it
  touches runs again when its dependencies are wired differently.
- The compiler API takes an `attestation` in any request: the result's
  `evidence` carries the fields above and `attestation` lists each dependency
  with the obligations it touched. A malformed attestation, or an unknown
  format or version, is a diagnostic with code `attestation`.
- Checked definitions and stateful spec handlers run as typed native code on
  all eight targets wherever every value they touch has a typed form
  (Bool, Unit, the bounded integers, Integer, Text, Bytes, List, Maybe,
  Either, KeyVal, Set and data built from them); anything else runs on the
  dynamic values, as before. A definition that performs an operation of
  another ability, or calls one that does, runs typed too: it takes the
  handler context first and performs through the handler in scope, so
  LawTwin's Kafka client handlers (`kafkaProducer`, `kafkaConsumer`,
  `kafkaTransactions`) run typed, and 829 of the contract's 865 definitions
  do (only the IntSize and UIntPtr helpers stay dynamic). Python represents
  data as tuples, lists as shared cons cells that know their length and
  KeyVal and Set as persistent AVL trees, and turns self tail calls into
  loops; JavaScript and TypeScript use classes with generated TypeScript
  types, and a number for every integer that fits a safe integer, a BigInt
  only beyond; Haskell uses strict data types, `Data.Map.Strict` and
  `Data.Set`, and threads a handler's state through an `MVar`. Definitions that `fail with E`, `raise` and `prelude.attempt`, field
  access and record update, bounded arithmetic, recursion on integers and
  the sequence helpers run typed, and so does a spec handler of several
  abilities with a computed start; a typed failure is the same panic or
  exception the dynamic code raises, so each catches the other's.
  `lawspec-dev bench <name> --typed` lists what stays dynamic, and why. Lists are
  persistent cons lists that share their tails, KeyVal and Set persistent AVL
  trees in the portable order, Integer stays in a machine word until it
  outgrows it, data with fields is shared by reference, and a definition's
  self tail calls become a loop. A handler's state is never copied: an
  operation costs what it changes. Values convert directly between the typed
  forms and each target's native types at a handler's interface, and through
  the dynamic value where typed and dynamic code meet.
- Embedding entry points: a stateful spec handler can be made outside any law
  and called from native code, `Handler::start()` in Rust,
  `Start<Handler>()` in Go, the no-argument constructor in Java and Kotlin,
  `Handler()` in Python, `new Handler()` in JavaScript and TypeScript and
  the handler's function over a symbol context in Haskell. Its operations apply one at a time, so it can
  be shared between threads. Each operation that fails with `E` also has a
  form that returns the failure as a value: `try_op` gives `Result<T, E>` in
  Rust, `TryOp` gives `(T, error)` with a `*LawSpecRaised[E]` in Go, `tryOp`
  an `Outcome<T, E>` in Java and Kotlin, `Right` or `Left` in Python,
  JavaScript and TypeScript, and `Either E T` in Haskell. A handler's state
  can be read and replaced (`state`, `set_state` and their typed forms;
  `<h>Snapshot` and `<h>Restore` in Haskell), and the state's type is
  public. The new guide "Embed a generated model" shows how.
- `lawspec-dev bench <name>` runs a benchmark of generated code on all eight
  targets. `bench/kafka` drives LawTwin's Kafka reference model (a
  copy under its MIT licence, re-expressed with failing operations, one
  handler for three abilities, fields and bounded arithmetic) through its
  `cluster` handler: a million produces over 100 partitions, a consumer
  group of ten fetching and committing with a rebalance, and ten thousand
  transactions. Every definition of the model and the handler run typed.
  It runs the whole workload at 0.53 (Rust), 1.03 (Go), 0.78 (Java) and 0.93
  (Kotlin) million operations a second, holding about 190 to 270 MiB for the
  million records, where 0.21.0's generated Rust managed 9 operations a
  second, and 1.5 GiB, at two thousand. Python runs it at 118 thousand
  operations a second (it ran 1,100 on the dynamic values, at twenty
  thousand), JavaScript at 942 thousand and TypeScript at 964 thousand
  (7,300 before) and Haskell at 1.83 million (57 before, at two thousand).
  `lawspec-dev bench kafka --deterministic` generates the contract on each
  target with and without a cache, cold and warm, and by `lawspec-core`, and
  fails unless every run gives the same bytes.
- Fields: `b.balance` reads a field of a single-constructor value, and
  `b with balance = v, owner = o` copies it with fields replaced.
- Handlers of several abilities: `handler reference for Broker, Admin with
  state s :: S start e is ... end` answers every operation of each from one
  state. A law that runs it for one of its abilities runs it for the others
  it uses, made once per case.
- Sets of handlers: `handlers reference is cluster, client end`. Every law of
  an ability a set covers runs under all of its handlers at once,
  `` Broker: law [reference] ``, and so does every law that uses one of its
  abilities.
- `ability Broker with Cluster is ... end`: native handlers made with a
  resource. Each case acquires one `Cluster` and makes every such native
  handler with it, so native handlers of one case share it.
- Ability operations may fail: `produce :: Batch -> Int64 fails with
  KafkaError`. Spec handler clauses `raise`; native handlers raise the
  runtime's `Fail`. `prelude.attempt` works in definitions.
- Handler clauses: a start value may call definitions and the prelude
  (`start prelude.keyValOf []`); a tail `match` or `if` may update the state
  in its branches; `op by f` makes a clause of a definition that gives
  `Pair result next`.
- Sequences: `++`, `prelude.slice`, `take`, `drop`, `at`, `range`, `octets`,
  `bytesOf`, `utf8`, `textOf` and `join` over `Text`, `Bytes` and `List`.
- Bounded arithmetic: `prelude.wrapping`, `prelude.saturating` and
  `prelude.bounded` put an integer result into the bounded type the context
  wants.
- Recursion on integers: a recursive call may move an integer argument
  strictly toward a bound.
- The totality checker knows what guards say about calls, fields and lengths,
  that a call lies in its result type's range, that lengths are not negative,
  and the bounds of `prelude.rem` and `prelude.quot`.
- A text refined by a regex, directly or through a checked definition, is
  generated from texts the regex matches instead of filtered from any text,
  also in laws that mix it with record or list inputs.
- On Python, a unit named like another unit's package (`shop.tax` beside
  `shop.tax.rates`) is the package's `__init__.py`.
- New acceptance suites `records`, `sequences` and `composition`.
- Erlang, Elixir and Gleam run the language gaps on their dynamic path:
  handlers of several abilities and sets of handlers, operations that `fail
  with`, natives made with a resource, computed starts and state updated in
  branches, field access and record update, the sequence, `Bytes` and `Text`
  operations, bounded arithmetic, and regex-shaped generation of refined text
  fields. A handler of several abilities gives one native interface per
  ability over its one state; each operation that fails has a try form
  (`{ok, V}` or `{error, E}`, a `Result` in Gleam), and a spec handler with
  state has `<handler>_state` and `<handler>_set_state`. The `records`,
  `sequences`, `composition` and `contracts` suites run on all eleven
  targets, and a `beam-embedding` suite checks the embedding forms.
- Vetting on Rice's Tax's review page: `make assess` records every pending
  row, `make tax` serves the page on which each comment, page, decision and
  reference is judged beside the code or page it explains, and `make audit`
  says what is left. `lawspec-dev tax` runs the Rice's Tax checkout named by
  `RICESTAX_HOME`; see the new how-to guide, Vet the canonical material.

### Changed

- `canon.yaml` names the canon version its vetting files were written with,
  0.2.1, which both `make canon` and Rice's Tax require. Code reshaped in
  0.20.1 for canon's Haskell grammar has its original forms back, since canon
  0.2.1 reads them.
- Definitions that are the same up to their names, such as an import's
  copies, share one generated body: Rust aliases the copies' functions, and
  Java and Go delegate to it. Go packages hold only the bodies they reach,
  and the native entry points of typed definitions convert their values
  directly. LawTwin's Kafka contract generates 23,606 lines of
  `lawspec_definitions.rs` instead of 83,157, 27,439 lines of Java
  definitions instead of 80,444, 27,309 of Kotlin and Java instead of 87,537,
  and 37,900 lines of Go definitions over its four packages instead of
  113,462.
- Generated Rust builds its data schema once: `lawspec_schema::schema()`
  returns `&'static ls::Schema`.
- `lawspec-dev ci` runs its steps in parallel: `--jobs N` at a time
  (`LAWSPEC_CI_JOBS`, half the processors by default), and `--jobs 1` runs
  them one at a time as before. Each step declares the steps it follows and
  what it holds (its target's `.integration` environment, its acceptance
  project, the repository's `.stack-work`, Stack's snapshot database, the
  runtime crate's Cargo target, a timing class for real-time suites), so
  parallel steps never share what one of them changes, and every step still
  runs after a failure. A line is printed as each step finishes, a terminal
  shows the running steps, the summary names failures in step order, and
  Ctrl-C stops every running step's process group. Cached steps are skipped
  exactly as before. See Contribute to LawSpec.
- The npm package's `prepack` replaces `README.md` and `CHANGELOG.md` in
  `npm/` by rename, and leaves identical copies alone, so concurrent packs
  never read a half-written copy.
- `package-smoke` allows half an hour for exporting the examples, and
  `lawspec-dev ci` runs it alone.

### Fixed

- The predicates npm test makes its scratch project under `.artifacts`, so a
  `generate --check` running beside it in parallel CI no longer sees it.
- `tools/bootstrap-integration.mjs` installs the crypto packages the crypto
  and distribution suites need (`@noble/post-quantum` from the JavaScript and
  TypeScript locks, `cryptography` for Python), so a new `.integration`
  passes them.

- The acceptance harness strips ANSI escape sequences before it decides
  whether a mutant failed to compile, so a coloured toolchain (Gleam under
  `FORCE_COLOR`) no longer hides a compile failure behind its colour codes.
- Generation is deterministic: the on-disk cache is keyed by the build of
  the compiler that wrote it (its executable's path, size and time) as well
  as its version, so a rebuilt compiler no longer reads another build's
  entries.
- Generated names are stable under unrelated edits: the typed functions a
  handler's clauses call, and its start, are named from the definitions and
  the handler (with a suffix from the digest of what they name where one is
  needed), not from their position among the others.
- Generated code builds without warnings, or with targeted allow attributes,
  on every target, also as a dependency of another project.
- A TypeScript type with several type arguments no longer has a trailing
  comma.
- A spec handler clause that fails no longer poisons the handler on Rust:
  later operations see the state as the failure left it.
- A field's refinement may call a checked definition of its unit
  (`label :: (v :: Text where validName v)`).
- A record update or a rebuild proves a field's regex refinement, which the
  copied field already met; text tests and the sequence helpers are facts
  the checker knows.
- A definition that says it `fails with E` but never raises may be a
  handler clause (`op by f`).
- A spec handler named like its ability (`counter` for `Counter`) is
  `CounterSpec` where the two would share a name.
- A record whose field a regex constrains has boundary witnesses that match
  the regex.
- Bounded arithmetic used by an import's definitions resolves in the
  importing unit, packages included.
- Checking scales with a program's size: LawTwin's import of GitHub's whole
  REST description (2,108 types, 1,232 operations, 87 laws) checks in
  minutes, where it did not finish in 30. Field access is typed without
  building its match, registries, indexes, audits and unit elaboration are
  made once per program, and sets and maps replace quadratic list scans.
  `lawspec-dev bench compile` times a scaled model. Field access and record
  update are Core's own projection and update, read directly by validation,
  evaluation and the totality audits, instead of a match binding every field
  of the record: the scaled model of 100, 200 and 400 types checks in 22.5,
  46.9 and 129.9 seconds instead of 33.8, 95.5 and 340.2 (unoptimized
  builds).
- Java and Kotlin generation accepts a field named `record`, `sealed`,
  `permits` or `var`, which Java restricts only as type names.
- Prelude helpers such as `prelude.isRight` work in an ability's laws and in
  handler clauses.
- A numeric literal in a `match` or `if` branch, or a list, takes its type
  from the other branches or items.

## [0.22.0] - 2026-10-10

### Added

- Erlang, Elixir and Gleam targets share a BEAM runtime and generate native
  data types, adapters and checked definitions. Tests use PropEr with EUnit,
  StreamData with ExUnit, and qcheck with gleeunit, including each framework's
  own generation and shrinking.
- BEAM ability handlers, typed failures, asynchronous tasks, workflow policies
  and built-in abilities, with native type, function, handler and generator
  bindings. Native payment examples demonstrate adopting and removing
  generated tests in an existing application.
- BEAM stateful models, collection models, opaque handles, consistency
  models, scenarios, typed sessions and mailboxes, and actors with OTP
  supervision. Stateful checks have individual identities for CLI selection,
  reports, caching and replay.
- Secure BEAM distribution uses the shared wire format and cryptographic
  seed keys. Projects importing `lawspec.crypto` or `lawspec.network` build a
  small C/OpenSSL NIF before compilation. The bridge requires OTP 29,
  OpenSSL 3.5 or later matching OTP's OpenSSL major version, and a Unix C
  toolchain on macOS, Linux or WSL. Projects without those imports have no
  native crypto build step.
- BEAM setup guides, toolchain checks, offline dependencies, JUnit reporting,
  coverage, and failure replay from the exact shrunk inputs.
- BEAM harness strategies, generated-case coverage and labels, targeted
  search, repeats and flaky retries, skips and known failures, random law
  order, parallel execution and benchmarks in the native test frameworks.
- BEAM matcher, table and description examples, with recorded values read
  from the shared project folder and updated by `lawspec test --update-recorded`.
- BEAM per-case and shared resources use dedicated owner processes for
  acquisition, reset and release. Harness timeouts cancel test workers and
  join their asynchronous children; cleanup has a separate bounded allowance.
  Cleanup failures fail the run, including under retries and known failures.

### Fixed

- Recorded values use one typed format across targets, including exact
  numbers, floats, bytes, raw text, presence and nested data. Identity labels
  are local to each recording. Existing extended scalar recordings may need
  updating with `lawspec test --update-recorded`.
- Generated TypeScript, Python, Go and Kotlin product types retain their type
  parameters when their sole constructor fixes a parameter's type.
- Generated Haskell constructors and codecs apply fixed type parameters to
  their fields, including nested data.
- Erlang EUnit output retains deeper failure diagnostics, including native
  generator identities used by acceptance checks.
- CI logs include exit statuses, and acceptance logs retain completed stages
  when a runner exits unexpectedly.
- Failure databases and reports keep separate project roots apart, including
  projects using the same target. Replaying or repairing one project's
  failure cannot clear another project's counterexample.
- CLI JUnit output retains cases from flat Node reports and nested native
  suites.
- BEAM JUnit output includes intentionally skipped laws and their reasons;
  skips remain separate from evidence that a test executed. Scheduled cases
  keep their declaring unit, so identical test names in different units
  remain distinct.
- BEAM generators follow scalar and constructor-field refinements, including
  named symbol identities, minimum lengths and bounds depending on earlier
  fields. Native shrinking preserves these constraints.
- Generated BEAM sets and maps keep their portable order and distinct keys;
  native values with unsorted or duplicate entries fail validation.

## [0.21.0] - 2026-10-07

### Added

- Existing features are abilities. `async f ::` is `f :: ... uses Async`
  (both spellings mean the same declaration); workflow policies are handler
  transformers over `Async`, `Clock` and `Fail`; a protocol is `Session P`,
  a mailbox `Mailbox T`, an actor a `Process` with a `State` handler, a
  supervisor a `Fail` handler that restarts, a model a stateful spec
  handler checked through `abstract`, a scenario a program under a
  `Scheduler` handler, and distribution the `Network` ability whose
  transports are handlers. The syntax is unchanged; `lawspec check --json`
  lists each unit's `abilityRows`, and the new page "Existing features as
  abilities" shows each mapping.
- The network is secure by default on every target: each node has an
  ML-DSA-65 identity, the first frame between two nodes waits for a signed
  ML-KEM-768 handshake, and frames cross sealed with AES-256-GCM. The record
  format is the same on every target, and each checks the same handshake
  vector. `nativeBindings.network` in `lawspec.json` binds a node identity
  and trusted peers (written to `lawspec-network.conf`). An in-memory
  transport without the handshake exists for tests only; no setting turns
  security off. A program that makes nodes imports `lawspec.network`, which
  writes the secure handler's module beside the runtime; programs without
  it, or without `lawspec.crypto`, no longer depend on any crypto library,
  and `lawspec init` scaffolds projects without them. Scenarios' network
  runs use the in-memory transport made for tests. (Rust and Haskell call
  `lawspec_network::install()` / `LawSpecNetwork.install` before making
  nodes; the generated tests do.)
- Temporal propositions: `eventually within 2 s, P`, `always within 500 ms,
  P` and `never within d, P`, over the `Clock`; under `using virtual clock`
  they are deterministic and checked at compile time.
- Performance budgets: `expect f x takes at most 5 ms`, or `e takes at most
  d` as a law's claim, timed on the real clock, with the new evidence status
  `measured`.
- Typed mailboxes have `receive_within` / `receiveWithin`: the next message,
  or nothing when none arrives in time.
- The `Async` default handler also starts tasks, waits for them and runs
  several side by side; workflows' `all` groups run through it.
- Built-in abilities. `import lawspec.time`, `lawspec.randomness`,
  `lawspec.crypto`, `lawspec.host`, `lawspec.logging` or `lawspec.concurrent`
  adds the unit and its abilities: `Clock`; `Random` and `SecureRandom`;
  `Hash`, `KeyExchange`, `Signature` and `Aead`; `FileSystem`, `Environment`
  and `Ports`; `Log` and `Trace`; `Async`. Each has laws, and a default
  handler on every target, generated into the unit's module and reported in
  evidence with the new status `default-handler` (`DEFAULT HANDLER`).
  `handlers` in `lawspec.json` binds another, and the ability's laws then
  check it.
- `Instant`, microseconds since 1970: `t + d`, `t - d`, `b - a` (a
  `Duration`) and comparisons, saturating rather than failing. `Clock` has
  `now` and `sleep`, and its laws say time does not go back and sleeping
  lets the time pass. `using virtual clock` runs a law under a clock that
  moves only when told to; `advance d` lets `d` pass.
- `Random` is reproducible: the same seed gives the same draws on all eight
  targets. `using seeded random n` starts it at `n`; the default handler
  starts at the run's seed. `SecureRandom` is the operating system's
  generator. They are separate abilities: seeded random where SecureRandom
  is needed is a compile error, SecureRandom has no spec handlers, and the
  native interfaces differ, so the typed targets reject the mix too.
- Cryptography is post-quantum by default: ML-KEM-768 (FIPS 203) key
  exchange, ML-DSA-65 (FIPS 204) signatures, SHA3-256 and SHAKE256 (FIPS
  202), and AES-256-GCM authenticated encryption, with SLH-DSA-SHAKE-128f
  (FIPS 205) as an alternative Signature handler. Keys, ciphertexts and
  signatures are opaque values whose bytes are the standards' encodings.
  Their laws: decapsulating gives the encapsulated secret, a signature
  verifies exactly for its message and its signer's key, and unsealing fails
  for another key or other associated data.
- A program that imports `lawspec.crypto` gets a test of the default
  handlers against NIST's ACVP and CAVP vectors, on every target.
- New acceptance suites `builtins` and `crypto`, on all eight targets, with
  mutants: a clock that goes back, a seeded Random used as SecureRandom (a
  compile error in the typed targets), a log written twice, a signature
  handler that verifies a tampered message, and a key exchange that returns
  another secret.
- Abilities. `ability Gateway is authorize :: Card -> Payment ... laws ... end`
  names a dependency's operations and the laws every handler of it keeps.
  `uses Gateway, Clock` after a signature says what it uses; a native adapter
  gets one handler per ability before its arguments. A checked definition may
  use abilities, and its ability row is inferred; a definition that lists its
  abilities must list at least those.
- Handlers. `handler fakeGateway for Gateway is authorize c is ... end ... end`
  is a spec handler; each clause is a checked definition. `with state s :: S
  start e` keeps a state, updated with `~s := e;`. Each ability's native
  production handler is written by hand (`GatewayHandler`), or bound under
  `handlers` in `lawspec.json`.
- A law holds for every lawful handler. `using h` names a handler only when
  it is part of the claim; otherwise the law runs under each lawful handler in
  turn, one law per choice. `using recording Gateway` records calls, which a
  law counts with `calls of capture` and `calls of capture with (cents)`.
- Each ability law is one obligation per handler. For a spec handler without
  state the compiler proves it, or checks every case of a finite domain, so a
  handler that breaks it is a compile error; native handlers are
  property-tested.
- `fails with E` is short for `uses Fail E`. `raise e` aborts with a failure,
  and `prelude.attempt e` in a law gives `Right` of the value or `Left` of the
  failure.
- Core has `Perform`, `Handle` and `Calls`. Every target passes handlers in
  the context it gives every definition (evidence passing), and generates a
  native interface per ability: a Python `Protocol`, a TypeScript interface, a
  Go interface, a Java or Kotlin interface, a Rust trait, a Haskell record of
  `IO` operations; with spec handler and recording classes beside it.
- Abilities cross units. `import` brings a unit's abilities and handlers;
  imported definitions may use abilities, and the declaring unit keeps the
  native interface, production handler and recording.
- Effects in order: `a; b` and `let x = e in body` in definitions and laws.
  An operation that gives `Unit` is called for its effect.
- `handle e with h end` installs a spec handler around part of a definition,
  which then does not use its ability. A handler's clauses may use other
  abilities; a law under that handler gets handlers for them too.
- A parameterized ability may be used at several types in one unit (`Store
  Int32`, `Store Text`), each with its own interface (`StoreInt32`).
- An operation's type may be refined; every handler owes its result's
  refinement as a law.
- Native adapters fail with the runtime's `Fail` on every target (`raise
  ls.Fail(v)`, `throw new ls.Fail(v)`, `panic(LawSpecFail{Value: v})`,
  `LawSpecRuntime.Fail`, `ls::fail`, `LS.Fail`), and `failures` in
  `lawspec.json` maps the application's own exceptions to failure
  constructors.
- The compiler runs spec handlers with state over a finite domain, so a law
  they break is a compile error.
- `lawspec explain` shows a law's handlers and the ability rows of what it
  calls.
- A bound production handler speaks the bound native types: through the
  handler schema in Python and JavaScript, and an `<Ability>Bound` wrapper in
  the typed targets. A bound adapter gets its handlers too.
- New acceptance suite `abilities`, with mutants: an adapter that calls its
  dependency twice, native handlers that break an ability law or a refined
  result, and an adapter that fails with the wrong failure. It now covers two
  units. New suite `handlerbindings`: bound handlers, bound types and mapped
  exceptions on all eight targets.
- Matchers: typed predicates that read like sentences. `xs has same items
  as ys`, `xs contains x` (an item, or text inside text), `xs contains all of
  ys`, `xs is subset of ys`, `x is within 0.001 of y`, `t starts with "a"`,
  `t ends with "z"`, `t matches regex "[a-z]+"` and `v matches Shipped _ _`.
  The list matchers are checked definitions of a built-in unit,
  `lawspec.matchers`.
- `Regex` and `regex "..."`. Every regex literal is checked at compile time
  against a portable dialect, the part of RE2 and ECMAScript that means the
  same in both, and matches a whole text. Each runtime has its own matcher, so
  no target needs a regex library.
- Typed failures in laws: `expect charge o fails with Declined _`, with
  `message contains "..."` for a failure's message field. `expect e` takes
  any `Bool`.
- Tables: `table (a, b, expected) is row 1, 2, 3 ... expect f a b = expected
  end`. Each row is its own example.
- Examples fenced with `example` in a law's description are examples of the
  law, named after the description.
- Recorded values: `expect f x = recorded "name"` compares with
  `recorded/<unit>/<name>`, by the portable rendering every target shares. A
  missing or changed recording fails; `lawspec test --update-recorded`
  records again.
- Resources: `resource Database is acquire ... release ... reset ... end`,
  taken by a law with `law ... for db :: Database is`. Each case acquires
  them first and releases them after, even when it fails. Built in:
  `TemporaryDirectory`, `TemporaryFile`, `FreePort` and `SavedEnvironment`.
- A failing comparison names where a list or data value first differs, with
  both values in the portable rendering.
- New acceptance suites `matchers`, `failures`, `tables` and `resources`, with
  mutants: a reordered list that fails `=` but passes `has same items as`, a
  resource never released, a failure of the wrong constructor, and a stale
  recording.
- Harness units: `harness shop.testing for shop is ... end`, in its own file
  or after a unit's members, says how a unit's laws are tested and can never
  change what they mean. It may not declare laws, definitions, abilities,
  handlers or types, refers only to its unit's laws, handlers and resources,
  and its expressions call checked definitions only.
  - Strategies: `strategy orders :: Order is frequency 9 small, 1 bulk end`,
    with `any`, `one of`, `such that p at most n discards` and `bind x :: T
    from g in g'`, used with `for law \`x\` use orders for o`. A strategy's
    type must be the input's, and every value it draws is checked against the
    input's refinements.
  - `test with fakeGateway, native` narrows the lawful handlers a law runs
    against; a variant it leaves out stays an obligation, reported skipped.
  - Adequacy: `cover 10% "label" when p` (an unmet cover fails the run),
    `classify p as "label"`, `label e` and `target maximize e`, with
    statistics printed and kept by `lawspec test`.
  - Run metadata per unit, group (`for laws`) or law: `tags`, `skip`,
    `known failing` (a known-failing law that passes fails the run), `timeout`,
    `repeat`, `retry flaky`, `order random` and `parallel`.
  - `share R per group | unit | run`, only for a resource that declares
    `reset`; `benchmark \`name\` is e end`, measured and never asserted.
  - All eight targets, through each one's property-testing library.
- Evidence has three harness statuses, `known-failing`, `flaky` and `skipped`.
  `lawspec evidence` shows a `HARNESS` section after the obligations: each
  law's harness and its last run's adequacy.
- `lawspec test --tag a --exclude-tag b` selects laws by harness tags;
  `--report junit=path` writes one JUnit report merged across targets;
  `--coverage` measures coverage with coverage.py, c8, `go test -cover`,
  JaCoCo, Kover, cargo-llvm-cov or hpc, and says how to install a missing one.
  A failing law is kept with its seed in `.lawspec/failures` and replayed
  first; Hypothesis and proptest keep their counterexamples there too.
- New acceptance suite `harness`, with mutants, among them spec mutants (an
  acceptance suite may now edit its specs): an unmet cover, a strategy drawing
  outside the input's refinement, a harness declaring a law, sharing a
  resource without `reset`, and a known-failing law that passes.
- A shared resource is shared at run time: `share R per group | unit | run`
  acquires R once per scope, resets it before every later case, lets one case
  hold it at a time, and releases it when the test process ends, on all eight
  targets. The `resources` suite shares a pool that may be opened only once
  per process, with mutants for a pool never drained and for a harness that
  does not share it.
- `expect ... fails with` checks native adapters' failures too: synchronous
  and async adapters raise the runtime's `Fail` on every target, and a
  constructor mapped from an application's exception under `failures` in
  `lawspec.json` matches with its message.
- A benchmark may call what uses abilities; it runs under their production
  handlers. `lawspec test --benchmarks` runs the harness's benchmarks after the
  laws.
- A strategy's type may be an inline refinement, `strategy small :: (o ::
  Order where itemsOf o <= 3) is ... end`, whose values are kept like `such
  that`. Harness expressions and strategies may name a unit's imports through
  their aliases.
- `target maximize` steers on every target: where the property library has
  no targeted search, LawSpec climbs after the property, moving the
  best-scoring case's integers while the score rises.
- LawSpec owns a unit's scheduling through a small harness driver in each
  runtime; the test framework hosts and reports. `order random` is seeded by
  the run's seed, printed, and replayable on all eight targets; `parallel`
  runs a unit's tests at the same time on all eight (Python on a thread pool
  when pytest-xdist is absent, Java through a generated
  `junit-platform.properties`, Haskell on the threaded runtime), and each
  runtime records the parallelism it achieved, which `lawspec test` prints.
  The test manifest carries whether a law's unit is parallel, and its
  benchmarks.
- `resource T is concurrent`: a resource cases cannot interfere through. A
  harness may share a resource under `parallel` only if it is concurrent.
- New acceptance suite `scheduling`: on every target, the same seed gives
  the same order, other seeds other orders, and a `parallel` unit's laws
  overlap.

### Changed

- Workflow time is the `Clock` ability's: a law that installs a clock (such
  as `using virtual clock`) runs its workflows on it. On a virtual clock,
  timeouts and hedges count virtual time, so generated workflow tests now
  run with them on, deterministically; before, they were off because they
  used real time.
- Channel-end `take` tokens are 32 bytes from the operating system's secure
  generator on every target (Haskell's were clock-based).
- Remote definitions are named by a SHA3-256 content hash that names its
  algorithm: `sha3-256:` then 64 hexadecimal digits.
- A generated project that imports `lawspec.crypto` or `lawspec.network`
  depends on the default handlers' libraries (in Haskell and Rust,
  `lawspec.randomness` does too, for its secure generator):
  `cryptography` (Python), `@noble/post-quantum` (JavaScript, TypeScript),
  `circl` and Go 1.25 (Go), Bouncy Castle (Java, Kotlin), `crypton`, `mlkem`
  and `mldsa` (Haskell), and RustCrypto's `ml-kem`, `ml-dsa`, `slh-dsa`,
  `sha3`, `shake` and `aes-gcm` (Rust).
- In Go, a program's ability that shares a name with another unit's (such
  as a built-in `Log`) is named after its unit (`ExampleShopLog`), since
  every Go package holds every ability.
- A Haskell project depends on `directory`. A Go test file imports rapid only
  when a law draws its inputs with it.
- Generated tests are named after law labels on every target
  (`test_charges_once__property`, `TestChargesOnce_Property`,
  `lawChargesOnce_property`, `law_charges_once`), unique within a unit. The
  test manifest carries each law's name, tags, skip and known failing.
- On Java and Kotlin, an ability or handler whose class would be named like
  the class holding its unit's abilities is a compile error that says what to
  rename.
- The failure database keeps a failing case's inputs in LawSpec's wire
  encoding (`.lawspec/failures/<target>/inputs`), on every target, and the
  law's tests replay them before any new case.
- Built-in resources acquire and release through `lawspec.host`'s
  abilities, under their production handlers: `FileSystem` gains
  `temporaryDirectory` and `temporaryFile`, `Environment` gains
  `environmentSnapshot` and `restoreEnvironment`, and `FreePort` uses
  `freePort`. A program that names a built-in resource gets `lawspec.host`.

### Fixed

- Java ability interfaces no longer end a wrapped parameter list with a
  comma; a Rust handler parameter that is a keyword is a raw identifier; a
  Rust ability operation's result is checked against its type.
- A law that hands a resource it takes to a definition that releases it,
  through any chain of checked definitions or spec handler clauses, is now
  an error, like a law that calls the release itself. The check is a
  conservative data-flow analysis over the whole program.
- `any` in a strategy of a refined type aims at the refinement, as a law
  input's generator does: the refinement's constant integer bounds narrow
  the range it draws from, instead of drawing the whole type and discarding
  what the refinement rejects.
- A size-indexed collection input (`SizedStack 3 Int8`, `SizedQueue n a`)
  is generated from its size, as a user family's index directs generation,
  instead of drawing a collection of any size and filtering for the size.
  The family's measure is recognised under the name an importing unit calls
  it by. Python's Hypothesis no longer fails the `collections` suite now and
  then with the `filter_too_much` health check.
- Generating a program with many data types no longer takes time quadratic
  in their number: each target's native data names count clashes once, and
  each codec and native type maker builds its type registry and names once
  per unit rather than once per adapter argument. Generating every bundled
  example is about three times faster for Haskell and twice for Go and
  Kotlin, with byte-identical output.

## [0.20.1] - 2026-10-06

### Added

- The repository follows canon's canonical format. `canon.yaml`,
  `canonical_refs.yaml` (every work the docs and code cite, and the
  requirements the tests verify), `canonical_decisions.yaml` (the design
  decisions, each cited as `ref:KEY`) and `canonical_exemptions.yaml` sit at
  the root, and `canonical_vetting/` holds every comment, page, decision and
  reference as pending with owner review deferred until 1.0.
- `make canon` and `lawspec-dev canon` run canon over the repository, and the
  complete check runs it as its `canon` step. Set `CANON_HOME` to a canon
  checkout built with `stack build`; without one the step is skipped with a
  message.
- Documentation pages cite sources and decisions as `ref:KEY`, rendered as
  links on the site.

### Changed

- `CHANGELOG.md` follows Keep a Changelog 1.0.0: dated releases, changes
  grouped as Added, Changed, Removed and Fixed, and comparison links.
- Every documentation page begins with front matter naming its id, kind and
  title; `docs/nav.json` no longer repeats page titles.
- Documentation fences include files with `include=` instead of `file=`,
  which is left to canon's tangled blocks.
- The contributing and release guides move to `docs/how-to/contribute.md` and
  `docs/how-to/release.md`, and appear on the site.
- `lawspec-dev bump` and `version --check` cover `canon.yaml`.
- The npm package's `README.md` and `CHANGELOG.md` are copied from the
  repository root when the package is packed, instead of being kept twice in
  git. The package's contents are unchanged.

## [0.20.0] - 2026-10-05

### Added

- `lawspec.json` can bind an `async` adapter to native code returning the
  target's task: a coroutine, `Promise`, `CompletableFuture`, `suspend fun`,
  `LawSpecTask`, Rust future or `IO` action. The bridge stays asynchronous
  and converts the result once the task completes.
- `SizedStack n a` and `SizedQueue n a` are stacks and queues indexed by their
  size: `prelude.sizedPop`, `sizedTop`, `sizedDequeue` and `sizedFront` take a
  non-empty one by type.
- A function may take several flow parameters (`A / A'`); a call passes a
  state to each (`pushBoth x ~a ~b`), and a definition may update each.
- Flow calls may sit in the branches of an `if` or a `match`. A state the
  branches leave at different types cannot be used afterwards, and the error
  names each branch's type.
- `if c then a else b` in laws and checked definitions. Only the selected
  branch is evaluated, and the totality audit checks each branch knowing which
  way the condition went.
- A unit can re-export names it imports with an `export` line after its
  imports (`export Band, rates.rateOf`), so a package can offer one facade
  unit. Re-exported names are the original declarations, not copies.
- A build can hold several versions of one package. Each unit sees the version
  its own package's range selects (the highest supplied version the range
  accepts), and each version's units are compiled under names with the
  version after the package name (`shop.tax.v2x0x0.api`), so their types and
  native names stay apart. A mismatch between two versions' types names both
  versions. A package supplied in one version is unchanged.
- New channel frames `take`, `state`, `moved` and `moved-ack`, for moving a
  channel end between nodes.

### Changed

- `lawspec package` lists only the package's own units, not those of the
  packages it depends on.
- An `all` group with an asynchronous step runs its steps at the same time,
  on each target's own concurrency, so it takes as long as its slowest step.
  Results and accumulated errors keep the order of declaration, and every
  step finishes before the group fails. Groups of synchronous steps still run
  in turn.
- A channel end that already talks across the network now moves when it is
  sent to another node, instead of being relayed. The old node hands the
  end's state over (sequence numbers, unacknowledged values, values received
  but not yet used), forwards anything still in flight, and the peer is told
  the new address, so the old node can stop once the receive returns. Ends
  can move on again, and a peer that does not answer the move is still
  reached through the old node. Local ends are relayed as before.
- A match may leave out constructors that the value's index rules out: taking
  the head of a `Vec (n + 1) a` needs no `VNil` branch. The compiler proves
  each one impossible, and names a constructor the index allows.
- `prelude.select` now means the same as `if c then a else b`.
- The totality audit bounds products: `x * x` for an `Int16` `x` fits `Int64`,
  and factors with known bounds give their product's bounds.
- Scenarios may close cycles between processes: LawSpec accepts channels that
  form a cycle when no process can wait for another in a cycle, and names the
  waits when one could. Scenarios with mailboxes or `or else` keep the tree
  rule.

### Fixed

- A node's channel ends stop resending once the node closes (Python, Go,
  Haskell).
- A Rust unit with native bindings keeps its generated remote, session, actor
  and mailbox code.

## [0.19.1] - 2026-10-05

### Added

- A handle's Kotlin type binding can give the native class's type
  `arguments` (`["kotlin.Int"]`), so generated Kotlin names the handle's type
  in full instead of `kotlin.Any`.

### Changed

- A Haskell method binding on a handle with no type binding names the handle
  and the `lawspec.json` entry to add.

### Fixed

- The sessions example's adapters are asynchronous, so the JavaScript and
  TypeScript ones await each receive instead of using `receiveNow`.

## [0.19.0] - 2026-10-04

### Added

- Stateful models: a `model` pairs a system's commands with a reference, a
  model state and a checked definition per command. LawSpec generates runs of
  commands from the model, runs them against the adapters, and checks every
  result, abstracted state and invariant. See
  [models](docs/reference/language/models.md).
- **Linear** models thread a flow-typed state, and each command's typestate
  comes from its flow signature, so runs never take a step the types forbid.
  **Shared** models share one handle; `when` preconditions come from the
  model state.
- Portable generation and shrinking for models: a SplitMix64 generator over
  type descriptors gives the same runs and the same shrinks on every target
  for the same seed. A failing run is shrunk by dropping commands and
  shrinking arguments.
- Shared models also run in parallel: a short prefix, then a branch per
  thread, run at the same time with random yields, repeated, and each history
  must be linearizable. Sets and maps are checked key by key.
- `consistency sequential`, `causal` or `eventual` relaxes what a shared
  model's histories must satisfy, for replicated systems.
- `behaves like Queue a` (and `Stack`, `Deque`, `Set`, `KeyVal`) checks a
  model against a built-in collection, with no reference definitions to write.
- `handle Name` declares a type only adapters create. With native bindings,
  a handle can be a target's own class, such as a concurrent queue, and
  commands can call its methods and constructors directly.
- A `protocol` lists what one end of a channel sends and receives. A
  `scenario` runs a shared model's commands from processes (`par ... with ...
  end`) that talk over channels (`send`, `receive`, `expect`). LawSpec proves
  each scenario deadlock-free (its channels form a tree) and race-free (every
  channel end has one owner; sending it gives it up), then runs it on many
  schedules. See [scenarios](docs/reference/language/scenarios.md).
- Every protocol becomes typed channel ends on every target, for
  implementation code: a type per step, so an out-of-order send does not
  compile. A used end fails if used again (in Rust, it does not compile).
  `spawn` and `par` run processes on the target's own concurrency.
- An `actor` owns a state and handles one message at a time. Handlers are
  plain functions from the state to a reply and the next state. Actors are
  checked like shared models, with injected crashes, and generated as typed
  actor classes on every target. See
  [actors](docs/reference/language/actors.md).
- A failing handler crashes the actor. `restart from f by g` says how it
  restarts. A `supervisor` restarts its children one for one, one for all or
  rest for one. Children are permanent, transient or temporary, within a
  restart limit that escalates to the parent supervisor. Actors also have
  links and monitors.
- Failures are affine in scenarios: a receive from a failed process fails,
  or runs its `or else`, instead of blocking. One run in three crashes a
  process. Typed channel ends raise `PeerFailed` when the other end gives up.
- `mailbox jobs of Job` declares a typed queue with many senders and one
  receiver. Every target generates `JobsMailbox`, which can also be served on
  a node and sent to from others.
- In scenarios, `mailbox m of T` sits beside `channel`. One process receives,
  every message sent must be received, and senders join the receiver in the
  deadlock-freedom tree. A receive whose senders have all failed fails, or
  runs its `or else`.
- Nodes talk over a transport: in memory (with loss, duplication, delay and
  partitions, for testing), TCP or HTTP. Actors can be served and called
  across nodes, protocols can listen and dial, and checked definitions can be
  evaluated on another node by content hash. See
  [distribution](docs/reference/language/distribution.md).
- Values cross the network in one canonical encoding, the same bytes on every
  target, checked against shared vectors.
- Calls and mailbox sends across nodes are resent until answered and run once.
  Channels number, acknowledge and resend their messages, so loss,
  duplication and reordering are repaired.
- A channel end sent to another node keeps working there: the sending node
  relays the conversation. Every protocol can `listen` and `dial`.
- One scenario run in three sends every channel over a faulty network.
- `lawspec evidence` lists models, consistency, restarts and supervision as
  property-tested, and each scenario as proved deadlock-free and race-free.

### Changed

- A refinement's constant integer bounds narrow generation on every target,
  so `(amount :: Int32 where amount >= 1 && amount <= 1000)` is drawn from
  `1..1000` instead of being filtered out of every `Int32`.

### Removed

- Generated Python property tests no longer have a per-example deadline, since
  adapters may wait on networks or timers.

## [0.18.0] - 2026-10-03

### Added

- Railway combinators: `>>=`, `<$>`, `<!>`, `<|>`, `??`, `>=>`, `|>` and
  `<*>`, and the prelude names `bind`, `then`, `map`, `mapError`, `orElse`,
  `fallback`, `fromEither`, `andThen`, `pipe`, `both`, `ensure`, `isLeft` and
  `isRight`, sequence, map and recover `Either` values in laws and checked
  definitions on every target. See
  [expressions](docs/reference/language/expressions-and-arithmetic.md).
- `Pair` joins the built-in collections unit, and `prelude.select` chooses
  between two values.
- LawSpec generates each `workflow` on every target from its stages: steps,
  `then`, `map`, `mapError`, `tap`, `ensure`, `orElse`, `fallback`, and `all`
  groups whose results `combine` joins. With `accumulate`, an `all` group
  reports every failing step's error. See
  [workflows](docs/reference/language/workflows.md).
- Workflow steps may fail with different error types. A declared error type
  takes them through `mapError`; with `Either _ T`, LawSpec generates an error
  type named after the workflow, with a constructor per failing step
  (`PlaceOrderValidateOrderFailed`).
- Generated laws check that each workflow composes its stages, succeeds when
  every stage does, stops when a step fails, and recovers with each handler.
- Step policies: `retry` (immediate, fixed, linear, exponential, fibonacci or
  custom, with optional jitter and a `when` predicate), `timeout`,
  `rateLimit` (token bucket, leaky bucket, fixed or sliding window; wait or
  reject), `circuitBreaker`, `bulkhead`, `cache`, `compensate` and `hedge`. A
  policy failure becomes a constructor of a generated error type, or the value
  a declared error type names with `else`.
- A workflow runtime: a real or virtual clock, a SplitMix64 random source
  identical on every target, a trace, and the state of limiters, breakers,
  bulkheads and caches. Callers create one to give a workflow its own state or
  a virtual clock; otherwise a shared runtime is used.
- The built-in unit `lawspec.resilience` defines the rate limits, breaker and
  bulkhead once, as checked definitions, so they behave the same on every
  target. A new `resilience` acceptance suite checks each target's runtime
  against them.
- `Duration`, a whole number of microseconds, exact on every target, with
  literals (`250ms`, `2s`, `5min`), arithmetic, comparisons and native types
  (`timedelta`, `time.Duration`, `java.time.Duration`,
  `kotlin.time.Duration`, `std::time::Duration`). See
  [durations](docs/reference/language/durations.md).
- Kotlin workflows can call `suspend` adapters. The Kotlin scaffold depends on
  `kotlinx-coroutines-core`, and `lawspec doctor` reports it missing.

### Changed

- **Migration:** hand-written workflow adapters are no longer called. Remove
  them, and move any behaviour they had into the steps.
- Generated tests run workflows on a virtual clock with stateful policies,
  timeouts and hedges off; retries still apply.
- The totality audit proves more: products and quotients are atoms, quotients
  are bounded, calls satisfy their definitions' postconditions, and unwrapped
  wrapper values satisfy their constraints.
- On JavaScript and TypeScript, a checked definition that calls an `async`
  adapter, directly or through another definition, is itself `async`.

### Removed

- Python property tests have no per-example deadline, since adapters may do
  real work.

### Fixed

- A definition or adapter named with a target keyword is emitted with a
  leading underscore on that target (`class` is `_class` in Python); such names
  were rejected or broke the build before.
- Python: a synchronous definition called from inside a running event loop
  (from an `async` adapter) awaits its asynchronous steps on a thread of its
  own instead of failing.

## [0.17.5] - 2026-10-02

### Changed

- Results and runner reports of `lawspec test` live in `.lawspec/results` and
  `.lawspec/reports`, each with its own `.gitignore`.

### Fixed

- A test filter that matches nothing made Go, Rust, Node, Kotest and hspec
  report success without running anything. `lawspec test` now reads each
  runner's own report (pytest and Node JUnit XML, `go test -json`, the
  Surefire and Gradle reports, and Rust's and hspec's per-test output) and
  records a law as passing only if at least one of its tests ran and was not
  skipped. A selected law with no executed test fails the run, naming the law.

## [0.17.4] - 2026-10-02

### Added

- `lawspec test` runs the generated tests of only the laws whose results may
  have changed since their last passing run, through each target's own runner,
  and records the laws that pass. A law runs again when the law changes, or
  anything it depends on: the types and definitions it reaches, its unit's
  generated tests, the LawSpec version, the target's settings, the project's
  build and lock files, the toolchain, and, for a law that calls adapters, any
  file in the project LawSpec did not generate. `--fresh` runs every law. See
  [`lawspec test`](docs/reference/cli.md#test).
- Every `lawspec test` run uses one random seed for all property tests,
  printed in the summary and recorded with each pass; `--seed` fixes it.
- `planGeneration` responses list each law's generated test file, its
  position in the unit, its dependency key and whether it calls adapters
  (`tests`).

### Changed

- Property tests read their seed from `LAWSPEC_SEED` on every target, so a
  failing run can be repeated exactly.
- Kotlin and Haskell property tests are named `law<n>Property: <law>` like
  their example and boundary tests, so each law's tests can be selected by
  name.

## [0.17.3] - 2026-10-02

### Added

- `lawspec check`, `evidence`, `explain` and `generate` keep the compiler's
  work in `.lawspec/cache` and reuse it across runs. Results are identical to
  an uncached run. With every bundled example in one project, a repeated
  `lawspec check` takes 4.7 seconds instead of 8.4, and generating Python
  tests through the API 9.2 instead of 18.2 (natively, a third of the time).
- The cache keeps one folder per compiler build, with its own `.gitignore`;
  damaged entries are recomputed. `--no-cache` or `"cache": false` turns it
  off. See [the compiler cache](docs/reference/cli.md#the-compiler-cache).
- API requests may name a `cacheDirectory` to share work the same way.

### Changed

- Each law's expansion and type checking, and its elaboration to Core, are
  keyed by exactly their inputs: the law, the laws it invokes, its unit's
  signatures and the program's data types. Editing a definition's body, or
  another unit's laws, no longer re-checks a law.
- Unit validation and totality checks are keyed by the unit.
- Evidence discharge shares the test planner's work, and builds the type
  registry once per program rather than once per law.

## [0.17.2] - 2026-10-02

### Added

- The compiler builds a dependency graph of each program. Its nodes are data
  types and declarations (with their contracts and checked definitions), and
  each node has a Merkle digest (SHA-256) of its content and of everything it
  references, with recursive groups digested together.

### Changed

- A law is planned again only when it, or a type or definition it can reach,
  changes. A unit's files are emitted again only when the unit or one of its
  laws' plans changes, when a data type changes, or when a checked definition
  is added, removed or renamed. Editing one definition's body no longer
  replans and re-emits the whole program, and reverting an edit reuses the
  earlier results.
- Each law is planned from only the types and definitions it reaches, which
  cuts planning time for the bundled examples by two thirds. Evidence
  discharge plans laws the same way, so `lawspec evidence` reports the boundary
  cases the generated tests use.
- Boundary search for constrained data takes its depth, and its scalar
  boundary seeds, from the types the law reaches rather than the whole
  program, so adding an unrelated type no longer changes a law's tests.
  Regenerating can change the boundary cases of laws over indexed families and
  constrained data; among the bundled examples, `indexed_arithmetic`,
  `domain_modeling` and the shop package's domain unit gain or lose cases.

## [0.17.1] - 2026-10-01

### Added

- `lawspec-dev ci` records passing results by content. Acceptance suites key
  each run by the generated project and everything else its tests read, so a
  compiler change that leaves a target's output unchanged skips that target's
  native tests. Core steps key by the repository files they read.
- `lawspec-dev ci --fresh` (`make ci-fresh`) runs every step, and releases use
  it. See [contributing](docs/how-to/contribute.md#checks).

### Changed

- The compiler reuses work for whatever did not change. A compiler instance
  (one `createCompiler()`, one wasm instance or one process) compiles,
  discharges and plans a set of sources once for every method and target, plans
  each law again only when it or the program's types, declarations, contracts
  or definitions changed, and emits each unit again only when it, its laws or
  that interface changed. Results are identical to a full compile.
- `lawspec examples` and other multi-target runs compile once instead of once
  per target: generating every bundled example for all eight targets takes
  about 105 seconds instead of about 270.
- A single compile is faster: kind lookups use a map instead of scanning every
  type in the program, boundary candidates are deduplicated in `n log n`, and
  long failure messages are split by bisection. Compiling all bundled examples
  together takes a quarter less time.

## [0.17.0] - 2026-10-01

### Added

- Built-in collections `Set a`, `KeyVal k v`, `Queue a`, `Stack a` and
  `Deque a`, with `Entry k v` and `Ordering`. Operations are total prelude
  functions, such as `prelude.setOf`, `prelude.lookup`, `prelude.push` and
  `prelude.popBack`, and `prelude.compare` orders two keyed values. A unit
  that declares a type of the same name keeps its own. See
  [collections](docs/reference/language/collections.md).
- The `Keyed` capability, needed by Set elements and KeyVal keys: a total
  order shared by every target. Exact numbers order by value, text by code
  point, lists element by element and data by constructor, then fields.
  Floats, complex numbers and symbols are not keyed.
- Collection adapters use each target's own collections: `frozenset` and
  `dict` in Python, `Set` and `Map` in JavaScript, sorted slices in Go,
  `java.util.Set` and `Map` in Java and Kotlin, `BTreeSet` and `BTreeMap` in
  Rust, and `Data.Set` and `Data.Map` in Haskell. Python and JavaScript use
  sorted tuples or arrays where elements are structured. Codecs sort,
  deduplicate and keep the last value for a repeated key.
- `async price :: Text -> Int32` declares an asynchronous adapter. It returns
  a coroutine in Python, a `Promise` in JavaScript and TypeScript, a
  `CompletableFuture` in Java, a `suspend fun` in Kotlin, a goroutine-backed
  `lawspec.Task` in Go, an `IO` action in Haskell and a `Future` in Rust. The
  generated tests await each call where it is made, and check contracts on the
  awaited result. See
  [asynchronous functions](docs/reference/language/async-functions.md).
- `examples/specs/collections.lawspec` covers the new collections.

### Changed

- Generated Haskell projects depend on `containers`. Rust and Haskell
  generated data derive `Ord` when it is keyed.
- A numeric literal passed to a generic function takes the type its other
  arguments fix: `prelude.insert 1 s` with `s :: Set Int32` needs no
  annotation.
- Generated schemas no longer revalidate a whole value on each construction,
  match or checked-definition call; values are checked at the adapter
  boundary. Large recursive values test much faster.
- The list example is now `examples/specs/lists.lawspec`.

## [0.16.0] - 2026-10-01

### Added

- GADTs: a constructor can fix a type parameter, so `| Number value :: BigInt
  where a = BigInt` builds only `Expr BigInt`. Matching refines the parameter
  in each branch, so `definition eval (e :: Expr a) :: a` type-checks. A
  constructor that cannot build a type is no value of it: matches need no
  branch for it, and decoding rejects it. See
  [GADTs](docs/reference/language/gadts.md).
- Definitions may call themselves at other instances (polymorphic recursion),
  up to 64 instances each.
- Existentials determined by the type (`where a = Pair b c`), and existentials
  only a field mentions: each such value carries its type as a trailing
  `witness` field, and generated values draw it from `Bool` and `Int32`.
- Native GADT types use each target's own form where it has one: sealed
  interfaces of records in Java, Kotlin data classes, Haskell GADT syntax,
  TypeScript conditional unions and `Expr[int]` in Python.
- Index expressions accept `+ - * div mod ^`. Subtraction never truncates:
  `n = m - 1` requires `m >= 1`, as a runtime-checked constructor constraint.
  See [indexed families](docs/reference/language/indexed-families.md).
- A variable bound by several fields makes their indices equal, so
  `Node left :: Perfect m right :: Perfect m` declares perfect trees.
- An implicit index may first appear as `v + k` or `k * v`:
  `dropFirst :: (xs :: Row (k + 1)) -> (r :: Rest k)`.
- Flow types: `pop :: Stack (n + 1) / Stack n -> Int8` declares a flow
  parameter, which the call takes from one type to another. In laws, `~s`
  passes a state and rebinds it to the state the call leaves, and `e1; e2`
  sequences: `(push x ~s; pop ~s) = x`. Each clause is checked left to right,
  so a pop the stack cannot take is a compile error that suggests a bound. A
  definition updates its flow parameter with `~s := e`. Each flow function
  returns a generated product (`PopFlow` with `result` and `state`), indexed by
  the state it leaves, so adapters' output states are runtime checked. See
  [flow types](docs/reference/language/flow-types.md).
- New acceptance suites `gadt` and `flow`, and `indexed` gains
  `examples/specs/indexed_arithmetic.lawspec`, with mutants for every target.
- The [roadmap](docs/explanation/roadmap.md) records 0.12 to 0.19.

### Changed

- Products and powers are uninterpreted atoms in the prover, so `r * c` and
  `c * r` agree. A definition's non-linear result index that cannot be proved
  is checked on each result and reported as `runtime-checked`; a linear one is
  still an error.
- Generation solves any equation backwards over the indices each constructor
  can reach, in all seven runtimes, and builds balanced trees even without a
  fixed index.
- A type variable that only a field mentions is now an existential, not an
  error.
- Rust property tests run on a thread with a 64 MiB stack, for deep generated
  values.

### Fixed

- Generation for `n = m + m` used to build children of the wrong size.

## [0.15.2] - 2026-09-30

### Changed

- Generated data types are the types you would write by hand, so adapters no
  longer cast. A product (a type with one constructor) is named after its type
  and read directly; a sum (several constructors) is a closed family that the
  language's own pattern matching checks for exhaustiveness. Laws, tests,
  evidence and codec checks are unchanged, but the generated types adapters
  compile against change:

  | Target | Before | After |
  | --- | --- | --- |
  | Java | `var d = (Drink.DrinkCase) value0; d.shots` | `value0.shots()` (a `record`) |
  | Java | `new Size.LargeCase()`, `x instanceof Size.LargeCase` | `new Size.Large()`, `case Size.Large large ->` (sealed interface of records) |
  | Kotlin | `(value0 as Drink.DrinkCase).shots` | `value0.shots` (a `data class`) |
  | Kotlin | `Size.SmallCase()`, `is Size.LargeCase` | `Size.Small` (a `data object`), `is Size.Large` |
  | Go | `value0.(DrinkDrink).Shots`, `DrinkDrink{...}` | `value0.Shots`, `Drink{...}` (a plain struct) |
  | Rust | `let Drink::Drink { shots, .. } = value0;` | `value0.shots` (a `struct` with public fields) |
  | Python | `data.DrinkDrink(...)` | `data.Drink(...)` |
  | JavaScript, TypeScript | `new data.DrinkDrink(...)` | `new data.Drink(...)`; TypeScript's `Drink` is the class |
  | Haskell | `Data.DrinkDrink size shots` | `Data.Drink size shots` |

- A case is named after its constructor. When that name equals the type's name
  or clashes with another case, Java and Kotlin keep a `Case` suffix.
- Java records compare by value. A field named like a `java.lang.Object`
  method (`hashCode`, `toString`, ...) is rejected, since its accessor would
  override that method.
- A nullary case of a generic Kotlin sum is a class with value equality
  (`Chain.Stop<T>()`); other nullary cases are `data object`s.
- Sums in Go, Rust, Python, JavaScript, TypeScript and Haskell keep their
  names (`SizeSmall`, `Size::Small`).

## [0.15.1] - 2026-09-30

A maintenance release. The language and generated code are unchanged.

### Added

- Documentation in a [Diátaxis](https://diataxis.fr) site in `docs/`:
  tutorials, how-to guides, reference and explanation.
- Eight tutorial lessons build a coffee shop's ordering system, in Java,
  Python and JavaScript tracks. Each lesson's specification is editable and
  compiles in the browser, and the JavaScript tests run in the page. The lesson
  implementations are a new acceptance suite, `lessons`, with a mutant per
  lesson on each of the three targets; the suite also covers TypeScript.
- The site is static and built with `make docs`: `make docs-serve` previews
  it and `make docs-deploy` deploys it to Cloudflare Pages. It runs the npm
  package's `core.wasm` through a browser launcher with a minimal WASI shim,
  and highlights LawSpec and every target language, in the editor too. Every
  example is an editable sandbox: **Check** shows each law's evidence, and
  lessons' **▶ Run** runs the generated JavaScript or TypeScript tests against
  an editable implementation in an isolated frame, reporting each law's
  examples, boundary cases and generated cases. Generated tests are read-only.
- The Makefile covers every task (`make` lists them), `lawspec-dev bump`
  sets the version everywhere, and the [release guide](docs/how-to/release.md)
  documents the release.
- The npm package ships `README.md`, `CHANGELOG.md` and `LICENSE`.

### Changed

- The documentation site replaces the README's version-history sections, the
  per-target guides, `LANGUAGE.md`, `NATIVE-BINDINGS.md`, `PRIMITIVES.md`,
  `REFINEMENTS.md`, `API-MIGRATION.md` and the separate release notes, which
  this changelog now collects.
- A law whose equation compares two Boolean expressions shows its claim as
  written (`isWeekend d == (d == 0 || d == 6)`), not as the equivalence the
  prover uses.
- Every JavaScript file in the repository is generated from `templates/` by
  `lawspec-dev generate`, with the version, targets, scaffolds and test
  commands filled in from the Haskell sources.
- The TypeScript API type check is an npm test.

### Removed

- 121 unmaintained integration scripts; the acceptance suites and the Hspec
  tests cover what they did.

## [0.15.0] - 2026-09-30

### Added

- Every obligation of a program reports how it is discharged, strongest first:
  - `proved`: statically. Definition postconditions and indices, as since 0.12,
    and now laws that call only checked definitions.
  - `exhaustively-checked`: every input of a finite domain, by the compiler for
    laws over checked definitions and otherwise by the generated tests. A law
    with no inputs is a single case.
  - `property-tested`: generated cases, boundary cases and examples.
  - `runtime-checked`: adapter contracts, definition preconditions,
    constructor constraints and native type bindings, at every native boundary.
  - `assumed`: adapters, native functions, custom generators and codec hooks,
    taken on trust. Each adapter reports how many laws call it, or that none
    does.
- `lawspec check` summarizes the obligations by status, and the new
  `lawspec evidence` lists each with its claim and reason (`--json` for the API
  records, and a unit or `unit::declaration` filter). See
  [evidence and discharge](docs/reference/language/evidence-and-discharge.md).
- A law over checked definitions is attempted as a proof by exact linear
  arithmetic, from its input refinements, with definitions that have no
  preconditions unfolded into the claim. When it is not proved and its domain
  is finite, the compiler evaluates every input; a counterexample is a compile
  error with code `refuted`, such as `law always positive is false for x =
  -128`.
- The prover handles constant factors on integer expressions (`x * 2`), so
  more definition results are proved.
- API `evidence` items have the five statuses above and new stages: `law`,
  `adapter`, and, with native bindings, `binding`, `codec`, `generator` and
  `native-function`. The TypeScript API declares `ObligationEvidence` and
  `DischargeStatus`. See
  [API migration](docs/explanation/api-migration.md#evidence-and-discharge-0150).

### Changed

- Specifications that compiled before may be rejected if a law over
  definitions is false.
- `claim` is `null` for obligations without one.

## [0.14.0] - 2026-09-29

### Added

- A unit imports other units by name: ``import shop.domain as domain (Money,
  Cents, `commutative`)``. Every declaration of an imported unit is available
  through the alias (`domain.Usd`, `domain.centsOf`), and listed names also
  unqualified. Types, wrappers, indexed families, refinements, checked
  definitions and generic laws can be imported. Adapters and concrete laws stay
  with their unit. Import cycles, unknown units and missing or ambiguous names
  are reported at the import, with the reason: an adapter, a constructor listed
  without its type, or a law without parameters.
- A `lawspec-package.json` names a package, its version, its source
  directories and the version ranges of its dependencies. Package units are
  named after the package, a unit imports only from its own package and direct
  dependencies, and every range must accept the supplied version. A project
  lists `dependencies` and the `packages` directories in `lawspec.json`. A
  package's adapters and laws are a published contract: dependent projects
  implement and test them as their own. `lawspec package` checks a package and
  summarizes it. See
  [imports and packages](docs/reference/language/imports-and-packages.md).
- The compiler API accepts `dependencies`, `packages` and `package`, and
  reports the resolved packages (see
  [API migration](docs/explanation/api-migration.md#imports-and-packages-0140)).
- The VS Code grammar highlights `import` and `as`.
- A new acceptance suite, `packages`, runs the
  [package example](examples/packages) on all eight targets in both machine
  profiles and rejects five adapter mutants plus the bare stubs.
  `lawspec-dev ci` includes it.

### Changed

- Names are scoped to their unit, so units compiled together no longer need
  distinct constructor names. Targets with one data namespace (Python,
  JavaScript, TypeScript, Go and Haskell) name colliding types after their
  unit, `ShopDomainCurrency` and `ShopOrdersCurrency`, and their constructors
  `ShopDomainCurrencyUsd`. Java, Kotlin and Rust qualify only the type.
  Earlier versions qualified only the colliding names, for example
  `ShopDomainTypeCurrencyUsd` next to `CurrencyEur`.

### Fixed

- Rust: a law without quantified inputs no longer emits an untyped empty case
  vector, which did not compile.

## [0.13.2] - 2026-09-29

A maintenance release. The language, generated code and API are unchanged.

### Added

- `stack run lawspec-dev -- ci` (or `make ci`) runs the complete check
  locally: compiler, npm, parity, package and editor checks, then for each
  target the dependency bootstrap, every acceptance suite in both machine
  profiles, and the installed native-binding example. It logs each step to
  `.artifacts/ci/` and exits non-zero on any failure. `--target`, `--core`,
  `--fail-fast`, `--rust-toolchains` and `--rust-targets` select what to run.

### Changed

- The repository has no hosted CI.
- The package smoke test's per-command timeout is ten minutes.

### Removed

- The JavaScript acceptance runners and fixture modules replaced by
  `lawspec-acceptance`.

### Fixed

- Exporting every bundled example exceeded the package smoke test's former
  two-minute limit on slower machines.
- The integration bootstrap restores missing scaffold files in existing
  projects.

## [0.13.1] - 2026-09-29

A maintenance release. The language, generated code and API are unchanged from
0.13.0.

### Added

- A new npm test checks that generation never rewrites build files and that
  regeneration is a no-op on every target.

### Changed

- Repository checks move from JavaScript to Haskell. `lawspec-dev boundaries`
  and `lawspec-dev integrity` replace `tools/check-boundaries.mjs` and
  `tools/build-integrity.mjs`. The integrity check also rejects staged npm
  copies of documentation and examples that differ from their sources.
- `lawspec-acceptance` runs the bundled-example acceptance suites
  (`integration`, `algebra`, `scalar`, `refinement`, `indexed`, `domain`) in
  process. Adapters and mutants are real files under `acceptance/`, and a
  mutant that only breaks the build now fails the suite.
- Build-file scaffolds are defined once in Haskell (`LawSpec.Scaffold`) and
  checked against the npm templates byte for byte.
- Compiler API contract tests formerly in `npm/test` run in hspec against the
  same JSON boundary that `core.wasm` exports.

### Fixed

- A TypeScript scalar mutant counted as rejected because it failed
  type-checking; it now exercises the laws.

## [0.13.0] - 2026-09-29

### Added

- `wrapper UnitQuantity is Int32 where value >= 1 && value <= 1000 end`
  declares a distinct nominal type with one field, `value`, and an optional
  constraint. Its constructor checks the constraint, so an invalid value
  cannot be constructed in an example (the compiler rejects `UnitQuantity 0`),
  produced by a generator, or decoded from native code. `valueOf<Name>`
  unwraps a value. Wrappers may take type parameters (`wrapper NonEmptyList (a
  :: Type) is List a where prelude.length value > 0 end`), and all eight
  targets represent them natively.
- A `workflow` declares its steps as adapters and checks the pipeline: each
  step must accept the previous step's state, and fallible steps must share an
  error type. The workflow's result must match `Either E T` when any step can
  fail, or `T` otherwise. The compiler adds the law `placeOrder composes its
  steps`: the native workflow must equal the railway composition of the native
  steps. Diagnostics name the step and the mismatched types, with the
  workflow's source location. See
  [domain modeling](docs/reference/language/domain-modeling.md).
- Constructor field constraints, including wrapper constraints, appear in the
  evidence as `construction` obligations with status `runtime-checked`. The
  TypeScript API declares these records as `ObligationEvidence`.
- `examples/specs/domain_modeling.lawspec` combines wrappers, a parameterized
  `NonEmptyList`, order states and the workflow. It runs on all eight targets
  in both machine profiles, with mutants for wrapper invariants, the railway
  composition and non-empty list operations.

### Changed

- `wrapper` and `workflow` begin new declarations. Specifications that do not
  use them compile as in 0.12. API schemas 3 and 4 are unchanged, apart from
  the additive `construction` stage in `evidence`.

## [0.12.0] - 2026-09-29

### Added

- Checked definitions may return natural-indexed families, and the compiler
  proves their result indices statically, as in `definition concatV (xs :: Vec
  n Int8) (ys :: Vec m Int8) :: Vec (n + m) Int8`. See
  [proved indices](docs/reference/language/indexed-families.md#proved-indices).
- Every contract obligation is recorded as `proved` or `runtime-checked`.
  `lawspec check` prints a summary, and API responses include an additive
  `evidence` array; see
  [API migration](docs/explanation/api-migration.md#evidence-0120).
- The indexed example includes proved definitions `concatV` and `flattenV`,
  used as reference models for the native `append` and `flatten` adapters.

### Changed

- The totality prover treats calls of checked definitions as pure linear
  atoms, so equal calls have equal results. A single-argument definition that
  matches on its argument unfolds on a known constructor, so `nOfVec (VCons h
  t)` is `nOfVec t + 1`. Natural measures are non-negative. The prover rejects
  definitions whose result indices do not follow.
- Definition postconditions are proved, and generated code on all eight
  targets no longer re-checks them at runtime. This changes generated output
  but not behavior. Definition preconditions and adapter contracts remain
  runtime-checked.
- Specifications that compiled with 0.11 compile unchanged. API schemas 3 and
  4 are unchanged apart from the additive `evidence` field. See the
  [current limits](docs/reference/language/index.md#current-limits).

## [0.11.0] - 2026-09-29

### Added

- Data declarations may take `Natural` parameters, and each constructor states
  its index equation (`type Vec (n :: Natural) (a :: Type) is | VNil where n =
  0 | VCons head :: a tail :: Vec m a where n = m + 1 end`). Native code works
  with the erased type, and every index claim is evidence checked at test
  time: a dependent result such as `Vec (n + m) Int8` is an adapter
  postcondition. An otherwise unbound index variable is implicit. Index
  expressions are sums of natural literals and index variables. `Natural` is
  also available as a value type. Diagnostics use the `indexed` code. See
  [indexed families](docs/reference/language/indexed-families.md).
- A quantifier constrained by a linear structural measure, including a fixed
  index (`Vec 3 Int8`) or a shared one, is generated by solving the
  constructor equations backwards instead of filtering, natively on all eight
  targets, and framework shrinking stays within the index. The same applies to
  user-written linear measures over declared data.
- `examples/specs/indexed_families.lawspec` runs on all eight targets.

### Fixed

- Kotlin and Haskell adapters whose result is the abstract `Integer` again
  return `Number` (Kotlin) and `LS.IntegerValue` (Haskell), as in 0.8 and as
  Java always did; 0.9 had narrowed them to `BigInteger` and `Integer`.
  Adapters written against 0.9 or 0.10 stubs still compile.
- The Kotlin and Haskell target checks and the scalar mutation fixtures, which
  had failed since 0.9, pass again.

## [0.10.0] - 2026-09-29

### Added

- Native bindings connect LawSpec products and sums to existing application
  types on Java, Python, JavaScript, TypeScript, Go, Haskell, Kotlin and Rust:
  constructor and field mappings, adapter declarations bound to existing
  functions, or paired conversion hooks. See
  [Bind native types and functions](docs/how-to/bind-native-types.md).
- Checked bridges compose through generic and recursive types and the
  built-in containers. They preserve exact numeric values, Symbol identity and
  distinct absence states. Invalid native inputs, results, generator samples
  and shrink candidates fail with context.
- Native generator factories return their framework's generator: JetCheck,
  Hypothesis, fast-check, Rapid, Hedgehog, Kotest or Proptest. Generic
  factories receive child generators, and composition keeps native shrinking.
  Explicit examples, boundaries and finite-domain enumeration still run.
- A factory can ignore an uninhabited parameter, as in `Phantom Empty`;
  requesting a value from it fails generation instead of passing vacuously.
- Optional `stub: true` generator bindings create user-owned implementation
  files. Regeneration preserves edits and reports changed factory signatures.
- API schema 4 for native binding requests. Go supports explicit import
  aliases; Rust binds tests to the application library's type identities.
- `lawspec examples --example payments` exports a runnable project for every
  target (`--target` selects one), with an application model, native
  generator, configuration, build files and instructions. Re-exporting
  preserves application edits.

### Changed

- Schema 3 remains supported for specifications without bindings. Strict
  configuration validation prevents older compilers from silently ignoring
  mappings.
- Adopting a binding never overwrites existing adapter files: move their
  implementations into the application module first. See the
  [migration guide](docs/explanation/api-migration.md#native-bindings-schema-4-0100) and
  [adopting bindings](docs/how-to/bind-native-types.md#adopt-bindings-in-an-existing-project).
- Python output follows PEP 8.

## [0.9.0] - 2026-09-28

### Added

- `List a` with nested contextual literals, structural equality, exact
  length, deterministic boundaries, and native framework generation and
  shrinking.
- Algebraic `Maybe a` and `Either a b`, with `Nothing`/`Just` and
  `Left`/`Right`, distinct from interoperability `Nullable` and `Optional`.
- Named parameterized products and sums with constructors and ordered fields,
  preserved by generated native types and typed adapters.
- Total definitions with exhaustive matching and checked structural recursion.
  The compiler rejects partial matches and recursion it cannot establish as
  terminating. Generic definitions specialize to their concrete uses.
- Refined definition signatures become executable native contracts. Scoped
  payload predicates preserve type-parameter roles through recursive and
  mutual data declarations, including predicates that depend on preceding
  inputs.
- `--minify` selects compact output for `init`, `generate` and `examples`; the
  compiler API accepts `minify: true`.
- API schema 3 adds named data declarations, structural values, checked
  definitions, construction and matching expressions, and scoped payload
  predicates. Exhaustive expression visitors must handle the new variants; see
  [API migration](docs/explanation/api-migration.md#structural-data-and-definitions-090).
- Bundled examples for reverse involution, sorting, nested presence, products
  and sums, exhaustive matches, total functions and recursive payload
  refinements.

### Changed

- Readable code is the default for runtimes, declarations, definitions,
  adapters, tests and scaffolds. Output follows Google language-specific
  guidance where applicable, PEP 8 for Python, standard Go and Rust
  formatting, and an 80-column Haskell layout. Formatting is deterministic in
  native and WASM compilation and needs no formatter download. Changing the
  formatting mode does not overwrite edited adapters or create false
  adapter-signature updates.

## [0.8.0] - 2026-09-25

### Added

- Rust 2024, with Rust 1.85 as the minimum toolchain, Cargo scaffolding,
  Proptest generation and shrinking, the complete scalar catalog, refinements
  and contracts. See [Rust](docs/how-to/targets/rust.md).
- An independent numeric Rust runtime with owned native bridges, exact
  arithmetic, checked conversions, direct IEEE rounding, raw text, Symbol
  identity and distinct nested absence states.
- A typed core and proposition tree shared by all eight emitters.
- An independent core validator and evaluator. Testing plans distinguish
  semantic validity from execution feasibility and preserve dependent
  refinement domains.
- API schema v3 with explicit wire views and unchanged lossless scalar
  encodings. See
  [API migration](docs/explanation/api-migration.md#schema-2-to-schema-3-080).
- Rust module wiring, custom layouts, Cargo preflight, adapter preservation,
  generation manifests, bundled examples and installed-package coverage.
- Exact algebra and numeric currying examples, covering Int32 overflow, large
  products, Int32-minimum negation, and values beyond machine and safe-number
  bounds.

### Changed

- API clients must migrate to schema v3; explicit schema-v2 requests receive a
  migration diagnostic.
- Logical `Integer` replaces the examples' former modular Int32 contracts;
  wrapping adapters are rejected on every target.
- All nonempty plans emit scalar runtime source; existing Haskell projects
  need direct `text` and `bytestring` dependencies in the component compiling
  that source.
- Machine-sized domains use an explicit 32/64-bit profile, and native
  machine-sized bindings reject an architecture mismatch. Rust adapters take
  owned values.

[Unreleased]: https://github.com/brain-fuel/lawspec/compare/v0.37.0...HEAD
[0.37.0]: https://github.com/brain-fuel/lawspec/compare/v0.36.5...v0.37.0
[0.36.5]: https://github.com/brain-fuel/lawspec/compare/v0.36.4...v0.36.5
[0.36.4]: https://github.com/brain-fuel/lawspec/compare/v0.36.3...v0.36.4
[0.36.3]: https://github.com/brain-fuel/lawspec/compare/v0.36.2...v0.36.3
[0.36.2]: https://github.com/brain-fuel/lawspec/compare/v0.36.1...v0.36.2
[0.36.1]: https://github.com/brain-fuel/lawspec/compare/v0.36.0...v0.36.1
[0.36.0]: https://github.com/brain-fuel/lawspec/compare/v0.35.1...v0.36.0
[0.35.1]: https://github.com/brain-fuel/lawspec/compare/v0.35.0...v0.35.1
[0.35.0]: https://github.com/brain-fuel/lawspec/compare/v0.34.1...v0.35.0
[0.34.1]: https://github.com/brain-fuel/lawspec/compare/v0.34.0...v0.34.1
[0.34.0]: https://github.com/brain-fuel/lawspec/compare/v0.33.1...v0.34.0
[0.33.1]: https://github.com/brain-fuel/lawspec/compare/v0.33.0...v0.33.1
[0.33.0]: https://github.com/brain-fuel/lawspec/compare/v0.32.0...v0.33.0
[0.32.0]: https://github.com/brain-fuel/lawspec/compare/v0.31.3...v0.32.0
[0.31.3]: https://github.com/brain-fuel/lawspec/compare/v0.31.2...v0.31.3
[0.31.2]: https://github.com/brain-fuel/lawspec/compare/v0.31.0...v0.31.2
[0.31.1]: https://www.npmjs.com/package/lawspec/v/0.31.1
[0.31.0]: https://github.com/brain-fuel/lawspec/compare/v0.30.0...v0.31.0
[0.30.0]: https://github.com/brain-fuel/lawspec/compare/v0.29.2...v0.30.0
[0.29.2]: https://github.com/brain-fuel/lawspec/compare/v0.29.1...v0.29.2
[0.29.1]: https://github.com/brain-fuel/lawspec/compare/v0.29.0...v0.29.1
[0.29.0]: https://github.com/brain-fuel/lawspec/compare/v0.28.0...v0.29.0
[0.28.0]: https://github.com/brain-fuel/lawspec/compare/v0.27.0...v0.28.0
[0.27.0]: https://github.com/brain-fuel/lawspec/compare/v0.26.0...v0.27.0
[0.26.0]: https://github.com/brain-fuel/lawspec/compare/v0.25.0...v0.26.0
[0.25.0]: https://github.com/brain-fuel/lawspec/compare/v0.24.0...v0.25.0
[0.24.0]: https://github.com/brain-fuel/lawspec/compare/v0.23.0...v0.24.0
[0.23.0]: https://github.com/brain-fuel/lawspec/compare/v0.22.0...v0.23.0
[0.22.0]: https://github.com/brain-fuel/lawspec/compare/v0.21.0...v0.22.0
[0.21.0]: https://github.com/brain-fuel/lawspec/compare/v0.20.1...v0.21.0
[0.20.1]: https://github.com/brain-fuel/lawspec/compare/v0.20.0...v0.20.1
[0.20.0]: https://github.com/brain-fuel/lawspec/compare/v0.19.1...v0.20.0
[0.19.1]: https://github.com/brain-fuel/lawspec/compare/v0.19.0...v0.19.1
[0.19.0]: https://github.com/brain-fuel/lawspec/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/brain-fuel/lawspec/compare/v0.17.5...v0.18.0
[0.17.5]: https://github.com/brain-fuel/lawspec/compare/v0.17.4...v0.17.5
[0.17.4]: https://github.com/brain-fuel/lawspec/compare/v0.17.3...v0.17.4
[0.17.3]: https://github.com/brain-fuel/lawspec/compare/v0.17.2...v0.17.3
[0.17.2]: https://github.com/brain-fuel/lawspec/compare/v0.17.1...v0.17.2
[0.17.1]: https://github.com/brain-fuel/lawspec/compare/v0.17.0...v0.17.1
[0.17.0]: https://github.com/brain-fuel/lawspec/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/brain-fuel/lawspec/compare/v0.15.2...v0.16.0
[0.15.2]: https://github.com/brain-fuel/lawspec/compare/v0.15.1...v0.15.2
[0.15.1]: https://github.com/brain-fuel/lawspec/compare/v0.15.0...v0.15.1
[0.15.0]: https://github.com/brain-fuel/lawspec/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/brain-fuel/lawspec/compare/v0.13.2...v0.14.0
[0.13.2]: https://github.com/brain-fuel/lawspec/compare/v0.13.1...v0.13.2
[0.13.1]: https://github.com/brain-fuel/lawspec/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/brain-fuel/lawspec/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/brain-fuel/lawspec/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/brain-fuel/lawspec/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/brain-fuel/lawspec/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/brain-fuel/lawspec/compare/4bf7fe5...v0.9.0
[0.8.0]: https://github.com/brain-fuel/lawspec/compare/v0.7.0...4bf7fe5
