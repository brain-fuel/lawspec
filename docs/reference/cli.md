---
id: lawspec.reference.cli
kind: reference
title: CLI
---
# CLI

```text
lawspec fmt [paths...] [--check] [--compile] [--json] [--config <path>]
lawspec lsp --stdio
lawspec mcp [--config <path>]
lawspec init --target <language> [--project <directory>] [--name <name>] [--group <id>] [--machine-bits <32|64>] [--minify] [--no-install] [--config <path>]
lawspec init --target java [--release <21|25>] [--generated-source-dir <directory>] [--generated-test-dir <directory>]
lawspec prove [--solver <z3-executable>] [--proof-timeout <ms>] [--proof-memory <MB>] [--proof-rlimit <n>] [--proof-seed <n>] [--machine-bits <32|64>] [--json] [--no-cache] [--config <path>]
lawspec check [--warn-matches] [--target <language>] [--machine-bits <32|64>] [--json] [--no-cache] [--timings] [--config <path>]
lawspec evidence [<unit> | <unit>::<declaration>] [--attestation <file>] [--target <language>] [--machine-bits <32|64>] [--json] [--no-cache] [--config <path>]
lawspec explain [<unit>::<law>] [--view eng|math|dev] [--machine-bits <32|64>] [--json] [--no-cache] [--config <path>]
lawspec doctor [--target <language>] [--json] [--config <path>]
lawspec generate [--target <language>] [--dry-run | --check] [--minify] [--machine-bits <32|64>] [--json] [--no-cache] [--timings] [--config <path>]
lawspec test [--target <language>] [--fresh] [--seed <n>] [--attestation <file>] [--update-recorded] [--tag <t>] [--exclude-tag <t>] [--report junit=<path>] [--coverage] [--benchmarks] [--minify] [--machine-bits <32|64>] [--json] [--no-cache] [--timings] [--config <path>]
lawspec describe --json [--config <path>]
lawspec fetch [--locked] [--offline] [--config <path>]
lawspec update [<package>] [--config <path>]
lawspec learn [--port <port>]
lawspec reference [<name>]
lawspec project init|adopt|status|validate [--project <directory>]
lawspec package [--project <package directory>] [--machine-bits <32|64>] [--json]
lawspec examples [--example payments] [--target <language>] [--output <directory>] [--machine-bits <32|64>] [--minify] [--json]
lawspec --version
lawspec help
```

Run the locally installed CLI with `npx lawspec`. `<language>` is one of `java`,
`python`, `javascript`, `typescript`, `go`, `haskell`, `kotlin`, `rust`, `erlang`,
`elixir`, `gleam`, `fsharp`, `csharp`, `scala`, `groovy`, `clojure` or `swift`.

`mcp` starts the LawSpec MCP server over stdio for the project containing
`lawspec.edn`. See [Use the MCP server](../how-to/use-mcp.md).

## Common options

| Option | Meaning |
| --- | --- |
| `--config <path>` | The project configuration file. Default: `./lawspec.edn`. Relative paths in it resolve from its directory. |
| `--target <language>` | Select configured targets of this language. Without it, generation uses every configured target and testing uses the configured program targets. |
| `--machine-bits <32\|64>` | Override the configuration's machine profile for this command. |
| `--json` | Print machine-readable output. Errors are printed as `{"diagnostics": [...]}`. |
| `--minify` | Compact output. Used by `init`, `generate`, `test` generation and `examples`; required language line breaks remain. |
| `--no-cache` | Do not read or write the compiler cache for this command. |
| `--timings` | Print, on standard error, a table of the compiler's stages and the milliseconds each took, once per compiler request. For `check`, `generate` and `test`; see [progress and timings](#progress-and-timings). |

## Project setup

`lawspec init --target <language>` leaves the project ready to generate and
test:

1. It writes `lawspec.edn` and the starter specification, and the target's
   build files when the target root has none.
2. In a project that already has build files, it adds the settings the target
   needs to an existing `package.json` or `global.json`, and creates
   `tsconfig.json` or `global.json` when absent. A setting the project already
   has is kept. The exception is `"type": "commonjs"` in `package.json`, which
   becomes `"module"` when the project has no `.js` or `.ts` source that
   depends on it; otherwise `init` stops and says which file does. Other build
   files, such as `pom.xml`, Gradle scripts, `Cargo.toml` and `mix.exs`, are
   never edited.
3. It fetches dependencies with the target's own tool, for example
   `npm install`, `mvn -q test-compile` or `go mod download all`. The tool's
   output goes to standard error. A Python or Prolog target that names no
   interpreter gets a virtual environment in `.venv`, recorded as the target's
   `python`. The .NET targets fetch nothing at this point: their projects
   restore when `dotnet test` first runs after `lawspec generate`.
4. It runs the checks of `lawspec doctor`.

`init` exits with status 1, after printing doctor's message and the target's
setup advice, when a tool is missing, a command fails or doctor does not pass.
The configuration it wrote stays in place, and running `init` again is safe.

`--no-install` stops after step 2 and prints the setup advice. It runs no build
tool and needs no network.

## Optional match warnings

`lawspec check --warn-matches` reports structurally unreachable case branches
(`case-unreachable`) and unnecessary fallbacks (`case-unnecessary-fallback`).
Warnings include source spans, do not fail the command, and are separate from
mandatory compiler errors. With `--json`, they appear in `warnings`, alongside
`warningAnalysis` describing the analysis scope. SDK requests select them with
`warnMatches: true`. They default to off and do not select law verification.

The analysis reuses ordered-pattern specialization. Guards do not establish
coverage. It is incomplete: an empty warning list does not prove that every
branch is reachable. Constructor/refinement facts that are only available after
typing may establish further unreachable branches without producing warnings.
Mandatory exhaustiveness, definedness and contract validation still apply.

In VS Code, enable `lawspec.warnMatches`. Other LSP clients can send
`initializationOptions: {warnMatches: true}`, or update the Boolean
`settings.lawspec.warnMatches` through `workspace/didChangeConfiguration`.
Warnings use severity 2 and UTF-16 source ranges; compiler errors use severity 1.

## `fmt`

`fmt` formats the supplied paths, or the configured project sources when paths
are omitted. By default it parses canonical syntax without compiling or
validating definitions and does not require package resolution, so work in
progress can be formatted. Independent syntax errors are reported together
across files; syntax errors prevent all writes. Add `--compile` to compile before
and after formatting, including mandatory definition validation; a compile
error also prevents all writes. No optional law checks are selected.

`--check` reports files that need formatting and exits with status 1 without
writing. It can be combined with `--compile` to check both formatting and
compilation. An ordinary `fmt` success establishes syntax only; use `check`
or `fmt --compile` for compiler validation. Available package sources contribute
parser headers for imported generic types; missing package directories are
ignored unless `--compile` is requested. Package bodies are not checked in
parse-only mode.

Source layout uses two spaces and an 80-column target. Comments, literal
values, names, equality wording, annotations and infix notation retain their
spelling. Long indivisible names and literals may exceed the target. Harness
settings keep their line boundaries; settings under `for law` or `for laws`
are indented within their group. Scenario commands also keep their line
boundaries, including long arguments in parallel branches and recovery blocks.
Other code in the same unit can still wrap. Resource operations, workflow groups
and parallel scenario branches retain their enclosing block indentation.
Multiline literal contents keep their whitespace, including blank lines;
block endings after the closing quote still close the enclosing formatter scope.
Optional record-type field commas are omitted. Commas in record values,
patterns, tuple types and tuple values are retained.

## The compiler cache

`check`, `evidence`, `explain`, `generate`, `prove` and `test` keep the
compiler's work in a cache directory and reuse it on later runs: each law is
expanded, elaborated and planned again only when it or something it depends
on changes, and each unit's files are emitted again only when their inputs
change. The results are the same as without the cache. One command also
compiles once: the advice that `check` and `generate` print uses the same
compiler instance and the same cache as the command itself.

The directory is the first of these that is set:

1. `LAWSPEC_COMPILER_CACHE`, relative to the working directory. (It is not
   `LAWSPEC_CACHE_DIR`, which is the package cache.)
2. `:cache-directory` in `lawspec.edn`, relative to that file.
3. `.lawspec/cache` next to the configuration file.

- An entry is `<directory>/<build>/<table>/<entry>`, with names of 16, 3 and
  32 characters: 54 characters below the directory. Windows refuses a path of
  260 characters or more unless `LongPathsEnabled` is set, so the default
  directory fits a project path of up to 190 characters. A directory named by
  `LAWSPEC_COMPILER_CACHE` or `:cache-directory` can be short, and several
  projects can share it.
- The cache holds one folder per compiler build. In `.lawspec/cache`,
  upgrading LawSpec discards the previous build's folder, and the folder has
  its own `.gitignore`, so it is never committed. LawSpec removes nothing
  from a directory you name.
- A damaged entry is recomputed and replaced. Deleting the directory is
  always safe.
- An entry that cannot be written changes no result. The command prints one
  warning on standard error with the reason, the path and its length, and
  `lawspec doctor` checks the directory.
- `--no-cache`, or `:cache false` in `lawspec.edn`, turns it off.
- `lawspec inspect` and `lawspec advise` write nothing, so they keep no cache.

## Progress and timings

On a terminal, `check`, `generate` and `test` show the compiler's current
stage on one line of standard error, which is cleared when the compiler
returns. Nothing is shown with `--json` or when standard error is not a
terminal.

`--timings` prints a table for each request the command makes of the compiler
(`check`, then `inspect` for each target's advice, then `planGeneration`):

```text
lawspec timings: inspect java (5612 ms)
  parse                            759 ms
  imports                         1129 ms
  validate lawspec.text            186 ms
  expand prelude                     2 ms  (29 runs)
  emit java                       1347 ms
  (outside the stages above)       589 ms
```

A row is a stage and the unit or target it worked on. Its time excludes the
stages that ran inside it, and repeated runs of one row are added up. Work a
stage leaves unevaluated is counted where it is first needed, so read the
table as where the time went, not as a profile of each function. A request
the compiler answers from memory has few rows.

`LAWSPEC_CACHE_TRACE=1` adds a line for each cache table miss: the table,
whether the entry was read from disk, computed, or too heavy to keep, its
weight and its time.

Options that take a value require one. Unknown options, and positional
arguments where none are expected, are errors. An unknown option or a missing
value prints the problem and the command's usage lines on standard error (a
`usage` diagnostic under `--json`). The command exits with status 1 on any
error.

## `init`

Creates or extends a project configuration.

- `--target <language>` (required): the target to add.
- `--project <directory>`: the target's root, relative to the configuration
  file. Default: the configuration file's directory.
- `--name <name>`: the project's name in the build files `init` creates and
  in a new configuration. Default: see [project name](#project-name).
- `--group <id>`, with `--target java`, `kotlin`, `groovy` or `go` only: the
  Maven `groupId`, the Gradle `group`, or the start of the Go module path.
- `--machine-bits <32|64>`: write `machineBits` into the configuration.
- `--minify`: write compact scaffolds and an EDN configuration.
- `--release <21|25>`, `--generated-source-dir <directory>` and
  `--generated-test-dir <directory>`, with `--target java` only: write the
  target's [`release`](configuration.md#java-release) and
  [generated directories](configuration.md#generated-directories) into the
  configuration. A new scaffold compiles at that release.

When there is no configuration file, `init` creates `lawspec.edn` with
`sources: ["laws"]` and a starter specification `laws/atoi_codec.lawspec`. It
fails if the starter already exists. When the file exists, it adds the target.
A target of the same language with the same root is an error.

New manifests use `:manifest-version 1`, `:language-profile "1.0-rc.2"` and
`:verification {:layers []}`. Select optional law checks explicitly; intrinsic
definition validation remains mandatory.

If the target root has no build files (such as `pom.xml`, `pyproject.toml`,
`package.json`, `go.mod`, `stack.yaml`, `package.yaml`, a `.cabal` file,
`Cargo.toml` or Gradle files), `init` creates the target's scaffold. Otherwise
it leaves the build alone. Either way it prints the target's setup instructions.
It never overwrites a file.

For a Java target with generated directories, given as options or already in
the configuration, `init` also prints what registers them in the build: the
`build-helper-maven-plugin` executions for Maven and the `sourceSets` lines for
Gradle. It prints them and does not edit the build file.

### Project name

The build files `init` creates name your project. `init` takes the name from
the first of these that gives one:

1. `--name <name>`;
2. a build file already in the target's root: `package.json`, `Cargo.toml`,
   `pyproject.toml`, `pom.xml` (its own `artifactId`), `settings.gradle.kts`
   or `settings.gradle`, `go.mod` (the last element of the module path),
   `mix.exs`, `gleam.toml`, `package.yaml`, a `.cabal` file, a `.slnx` or
   `.sln` file (its file name) or `Package.swift`, tried in that order;
3. the `:name` of the `:component` or `:package` in `lawspec.edn`;
4. the name of the directory that holds `lawspec.edn`.

`init` never renames an existing build file. The second source applies to
the files it adds beside one, such as a missing `package.json`. When it
creates `lawspec.edn`, the component takes the same name, as given when the
configuration admits it (letters, digits, `.`, `_` and `-`) and in kebab-case
otherwise. After creating build files, `init` prints the name and its source:
`Project name: billing-service (from the directory name).`

The name is one value. Capitals, spaces, dots, hyphens and underscores
separate its words, so `Billing Service`, `billing_service` and
`BillingService` are the same name, and each target writes it in its own way:

| Target | Where | `Billing Service` is written |
| --- | --- | --- |
| JavaScript, TypeScript | `name` in `package.json` | `billing-service` |
| Rust | package `name` in `Cargo.toml` | `billing-service` |
| Python, Prolog | project `name` in `pyproject.toml` | `billing-service` |
| Haskell | `name` in `package.yaml` | `billing-service` |
| Java | `artifactId` in `pom.xml`; `groupId` | `billing-service`; `billing_service` |
| Kotlin, Groovy | `rootProject.name` in the settings file | `billing-service` |
| Go | module path in `go.mod` | `example.com/billing-service` |
| Erlang | application and `src/<name>.app.src` | `billing_service` |
| Elixir | `app` and the project module in `mix.exs` | `billing_service`, `BillingService.MixProject` |
| Gleam | `name` in `gleam.toml`; `test/<name>_test.gleam` | `billing_service` |
| F#, C# | solution, project files and `RootNamespace` | `BillingService` |
| Swift | package `name` in `Package.swift` | `BillingService` |

Scala CLI's `project.scala`, Clojure's `deps.edn` and the artifact targets
carry no project name.

- Characters other than ASCII letters and digits only separate words: `café`
  is written `caf`. Give `--name` when the directory's name loses too much.
- Where a name must begin with a letter (Rust, Haskell, Erlang, Elixir,
  Gleam, F#, C#, Swift and the default Java `groupId`), a leading digit gets
  the word `project` in front: `2048` is `project-2048` in `Cargo.toml`.
- A name the target reserves gets the word `project` after it: a keyword or
  a standard crate in Rust (`test` is `test-project`), and on every target a
  package the scaffold depends on (`lawspec`, `pytest`, `containers`,
  `stream_data`), which a project of the same name would hide.
- Each part of a Haskell package name needs a letter, so a part made of
  digits joins the part before it: `app-2` is `app2`.
- A name with no ASCII letter or digit, or one longer than 64 characters as
  written (Cargo's limit, applied to every target), is an error that says so
  and asks for `--name`. Nothing is written.

`--group` is checked and written as given. For Java, Kotlin and Groovy it is
a Java package name such as `com.acme.billing`. Without it, the Maven
`groupId` is the project name as one Java package segment
(`billing_service`), because `init` cannot know a domain you own, and the
Gradle scripts set no `group`. For Go it is a host and path such as `github.com/acme`, and the
module is `github.com/acme/billing-service`. Without it, the module is under
`example.com`, the domain reserved for examples, which works for a module
that nothing fetches. On other targets `--group` is an error.

The examples that `lawspec examples` exports keep the name `lawspec-example`.

## `check`

Parses, resolves and type-checks the project, validates definitions and expands
every law, without target tools. Prints the number of laws and the count of
obligations with each [evidence status](language/evidence-and-discharge.md).
Optional law layers default to none; those laws remain `not-verified`.
Configured native tests are planned until their execution supplies evidence.
The command also validates native bindings of selected targets. `--json` prints
the compiler's full result.

## `prove`

Requires a version 1 `lawspec.edn` manifest and selects the configured `proof` layer.
The compiler prepares typed tasks; the Node host invokes the specified Z3
executable, or `z3` on `PATH`. With no proof layer selected, no solver is invoked.
See [proof with Z3](../explanation/smt-proof.md) for supported theories, resource
limits, model-validation limits and the recorded trust boundary.

A successful solver proof updates the matching law's evidence. When Z3 finds
the law's negation satisfiable, it gives values for the law's outer inputs.
The compiler checks the law at those values with its reference evaluator. The
law is `refuted` only when the evaluator confirms it. Values the evaluator
does not confirm are reported as a `proof-translation` diagnostic. Unknown,
timeout, resource-limit, unavailable and unsupported outcomes do not establish
a law. `prove` also runs the [law-set checks](language/law-sets.md) the
compiler could not decide, with the same confirmation. `--json` includes task identities,
solver evidence and raw output. Other verification layers and intrinsic
contracts retain their own guarantees.

## `evidence`

Lists every obligation with its stage, identity, claim and reason, grouped by
status. Completed evidence, `PLANNED`, `NOT VERIFIED`, `INCOMPLETE`,
`UNSUPPORTED`, `ASSUMED / EXTERNAL`, `EXEMPTED` and `PENDING` retain their distinct meanings, alongside
the harness plane's `KNOWN DISCREPANCY`, `FLAKY` and `SKIPPED`. A `HARNESS` section
follows: for each
law with a [harness](language/harness.md), how it is tested (strategies,
`cover`, `classify`, `label`, tags, timeout, retries) and, from the last
`lawspec test`, how many cases ran and what they covered. The law's obligation
and its harness are kept apart: the harness can never change the obligation.

- `<unit>` limits the list to one unit.
- `<unit>::<declaration>` limits it to one obligation, such as
  `example.codec::codec` or `example.codec::itoa`.
  No match is an error.
- Binding, codec, generator and native-function obligations of the selected
  targets are included and labelled with their target.
- `--attestation <file>`: an environment attestation, a versioned JSON
  document any tool may write, that says where each dependency of a run was
  wired and whether it was the real dependency or a stand-in. Each tested law
  that relies on an attested dependency gets a line saying where it ran and
  against what, and an `ENVIRONMENT` section lists the dependencies. Without
  it, the `attestation` path in `lawspec.edn` is read; without either, each
  law shows the attested `lawspec test` run it last passed in, if any. When
  the named attestation's run id is one `lawspec test` recorded, each law
  run in it is reported as completed, with its outcome, the run's exit code
  and whether a real provider or a fixture implemented each dependency;
  unless the attestation's `execution.status` is `wired` (wiring only) or
  `running` (in progress), when it stays planned. No status changes. See
  [where the tests ran](language/evidence-and-discharge.md#where-the-tests-ran).
  The cached document is the snapshot read by `lawspec test`. If Ironframe
  completes the run after that child exits, pass the completed file to
  `lawspec evidence --attestation <file>` to consume its final state. Without
  it, the cached running snapshot retains `plannedAgainst` and makes no
  completed environment claim, even when the native tests passed.
- `--json` prints the `ObligationEvidence` records; a law with a harness has
  `harness` (its settings) and, after a run, `adequacy` (its statistics); a law
  an attestation touches has `environment`, `environmentRun`, `against` and
  `environmentProviders`, with `environmentOutcome` when a completed run is
  linked, or the `planned` forms of these when none is.

## `explain`

Explains a checked law in one of three views. The compiler writes every view
from the same typed law. Explaining a law changes no obligation and runs no
adapter or law test.

- `<unit>::<law>` selects one law by its unit and name. Without it, every
  law is explained. A law named by a phrase is selected by the phrase alone
  (`example.refunds::an eligible flagged refund requires review`) or with its
  delimiters, as `check --json` returns it (`example.refunds::|an eligible
  flagged refund requires review|`). Quote the selector for the shell. A
  selector that matches no law is an error that lists the nearest law names of
  that unit, or the units that have laws when the unit is unknown.
- `--view eng` explains the law in plain English. This is the default. Each
  condition gets its own line. An input reads as "this request" after it is
  introduced. A function call reads as "the refund for this request", and a
  union case reads as `the refund decision "approved"`.
- `--view math` uses mathematical notation: quantifiers over sets
  (`∀ request ∈ RefundRequest`, `ℕ`, `ℤ`, `𝔹`), `∧`, `∨`, `¬`, `⇒`, `≤`, `≥`
  and `≠`.
- `--view dev` is for programmers: LawSpec notation with types. It shows the
  law's identity, documentary references, expansion trace, configured
  witness and search settings, inputs, the property, its source and every
  example. Brackets appear only where LawSpec's precedence needs them. Recorded
  native conformance appears last.
- `--json` prints the chosen view as structured records. Each record has
  `view`, `law`, `name` and an ordered `sections` list. Each section has a
  `kind` and its `lines`. The text output is every section's lines, in order,
  with a blank line between laws. In `eng`, a section that mentions a union
  case also has `cases`, which names each case's type, the case, and all of
  that type's cases.
- The former views `developer`, `business`, `formal` and `evidence` are
  errors. Each error names the replacement: `dev`, `eng`, `math`, or
  `lawspec evidence <unit>::<law>`.

For example, with the refund law from
[examples/rc1/refund-policy.lawspec](../../examples/rc1/refund-policy.lawspec):

```text
$ npx lawspec explain 'example.refunds::an eligible flagged refund requires review'
Law: an eligible flagged refund requires review
For every request (a RefundRequest):
  If all of these are true:
    - the requested amount of this request is greater than 0
    - the requested amount of this request is at most its captured amount
    - this request is flagged
  then the refund for this request must be the refund decision "review required".

$ npx lawspec explain 'example.refunds::an eligible flagged refund requires review' --view math
Law: an eligible flagged refund requires review
∀ request ∈ RefundRequest.
  (request.requestedAmount > 0 ∧ request.requestedAmount ≤ request.capturedAmount ∧ request.flagged) ⇒ refund(request) = ReviewRequired

$ npx lawspec explain 'example.refunds::an eligible flagged refund requires review' --view dev
example.refunds::law::"|an eligible flagged refund requires review|
"|an eligible flagged refund requires review|
Inputs: request of type RefundRequest
request.requestedAmount > 0 and request.requestedAmount <= request.capturedAmount and request.flagged implies refund request = ReviewRequired
Source: refund-policy.lawspec:47:1
Examples: 0
```

`--json` on the first command prints a record of this shape:

```json
[
  {
    "law": "example.refunds::law::\"|an eligible flagged refund requires review|",
    "name": "\"|an eligible flagged refund requires review|",
    "sections": [
      { "kind": "title", "lines": ["Law: an eligible flagged refund requires review"] },
      { "kind": "inputs", "lines": ["For every request (a RefundRequest):"] },
      {
        "cases": [
          { "case": "review required", "cases": ["approved", "review required", "rejected"], "type": "refund decision" }
        ],
        "kind": "statement",
        "lines": [
          "  If all of these are true:",
          "    - the requested amount of this request is greater than 0",
          "    - the requested amount of this request is at most its captured amount",
          "    - this request is flagged",
          "  then the refund for this request must be the refund decision \"review required\"."
        ]
      }
    ],
    "view": "eng"
  }
]
```

A law's evidence is reported by [`evidence`](#evidence), not by `explain`.

Canonical phrase names keep their `"|...|` delimiters in a selector. Quote the
whole selector for the shell, as above. The same qualified spelling selects
that law in `evidence`.

## `doctor`

Artifact targets report `generation ready`; their downstream validators and
build tools are checked by the [artifact acceptance workflow](artifact-targets.md#acceptance-tools).

Inspects each selected target's environment and prints `ready`, or a message
and setup instructions. Exits with status 1 if any target is not ready. See
[Diagnose your environment with doctor](../how-to/run-doctor.md).

It also checks the project's [compiler cache](#the-compiler-cache), unless the
cache is off: it creates and removes the deepest path the compiler would
write there, and prints `compiler cache: ready` with the directory and that
path's length, or the reason it cannot be written. On Windows it reports the
`LongPathsEnabled` registry setting. With `--json` the check is one more
report, whose `target` is `compiler cache`.

## `generate`

Plans every selected target's files, runs the `doctor` checks, validates every
write against the ownership manifest, and then writes. Prints, per target, the
number of changes, the number of preserved adapters, any required adapter
signatures, and the command that runs the tests.

- `--dry-run`: print the planned changes; write nothing.
- `--check`: write nothing, and exit with status 1 if any file would change.
- `--minify`: compact generated code.

`--dry-run` and `--check` cannot be combined. If any target fails its checks,
nothing is written for any target.

## `test`

Runs the generated tests of the laws whose results may have changed since their
last passing run, through each target's own test runner, and records the laws
that pass.

```text
$ lawspec test
python: ran 2 law(s) with seed 1219107216, 41 unchanged since their last passing run.
$ lawspec test
python: nothing to run, 43 unchanged since their last passing run.
```

A law runs again when anything its result depends on changes:

- the law, or a type, definition, signature or contract it reaches;
- its unit's generated tests, the LawSpec version, or the target's settings;
- the project's build and lock files, or the toolchain `doctor` reports;
- for a law that calls adapters, any file in the target project that LawSpec
  did not generate, such as an adapter or a helper it imports.

The generated files must be current; run `generate` first. A failing native
invocation records no pass for the laws it ran, so they run again next time.
A law is
recorded as passing only if the runner's own report shows that its tests ran:
a test filter that matches nothing makes many runners succeed without running
anything, so a selected law with no executed test fails the run instead.
Results are kept in `.lawspec/results`, and runner reports in
`.lawspec/reports`; neither is committed.

On Erlang, Elixir and Gleam, a selection keeps the selected units in one
native test run, preserving shared resource lifetimes. Law identities include
their unit, so identical labels in different units remain independently
selectable. EUnit and ExUnit completion events supply the execution report;
an incomplete report or a report from an earlier invocation cannot count as
evidence. Skipped laws run no checks. A known-discrepancy BEAM law must complete
its native test to count as checked.

BEAM selections also include each model's sequential check, its parallel
check when shared, each scenario and the unit's supervision check. These
checks have separate cache entries and appear in native and JUnit reports.
A failed model or scenario retains its seed for the next run, just as a
failed law does. They have no harness tags, so a `--tag` selection excludes
them.

- `--fresh`: run every law's tests.
- `--update-recorded`: run every law's tests, and record each value a law
  compares with `recorded "name"` again, under `recorded/<unit>/<name>` beside
  `lawspec.edn`. Without it, a missing or different recording fails its law.
  See [recorded values](language/laws-and-examples.md#recorded-values).
- `--attestation <file>`: the environment attestation of the environment the
  tests run in (default: the `attestation` path in `lawspec.edn`). It is
  checked, kept with the run's results, and each law it touches that passes
  names it, so `lawspec evidence` later shows which laws ran against
  stand-ins. A law it touches runs again when its dependencies are wired
  differently: by endpoint, kind, and a stand-in's product, version and
  conformance, never by what the run observed, such as a history digest. An
  attestation stored inside the project is not one of its inputs. It
  changes no law and no outcome.
- `--seed <n>`: the property tests' random seed. Without it, each run draws a
  new one, and the summary prints it. A recorded pass keeps the seed it ran
  with.
- `--minify`: the generated files are compact (as `generate --minify` wrote).
- `--tag <t>`, `--exclude-tag <t>`: run only the laws whose
  [harness](language/harness.md) gives them one of the `--tag` tags, and none of
  the `--exclude-tag` ones. Each may be repeated or list several: `--tag a,b`.
- `--report junit=<path>`: write one JUnit XML report for every target's run,
  each suite identified by its target language and project root. Runners without a JUnit report of their
  own (JavaScript, TypeScript, Go, Rust, Haskell, Erlang, Elixir and Gleam) contribute their tests,
  passed or failed. BEAM reports retain native failure details and durations.
  JavaScript and TypeScript use [Node's structured reporter API](https://nodejs.org/api/test.html#custom-reporters)
  to preserve exact phrase names, including quotes and literal XML entities.
  Skipped tests do not count as passes. Missing, stale or incomplete structured
  reports do not establish that the selected laws ran.
- `--coverage`: measure code coverage with each target's tool, into
  `.lawspec/coverage/<target>/<project-hash>`: coverage.py (Python), c8 (JavaScript and
  TypeScript), `go test -cover`, JaCoCo (Java, through Maven), Kover (Kotlin, if
  the build applies its plugin), cargo-llvm-cov (Rust) and hpc
  (`stack test --coverage`), OTP `cover` (Erlang, Elixir and Gleam), and
  scoverage (Scala: Scala 3 instruments the sources, not the tests, and the
  scoverage reporter, which Scala CLI fetches, writes Cobertura, scoverage XML
  and HTML under `report/`).
  BEAM reports use `.lawspec/coverage/<target>/<project-hash>/index.html`
  and `coverage.json`, with native exports retained under `runs/`. Each report
  combines this invocation's replay batches and includes suite cleanup;
  separate project roots have separate reports. Gleam source coverage requires
  Gleam 1.19, whose counters map to the original `.gleam` and foreign Erlang
  source lines; with 1.18 the CLI reports the upgrade needed and runs without
  coverage. Elixir uses the default
  `Mix.Tasks.Test.Coverage` tool and respects `test_coverage[:output]`.
  Benchmarks run after collection and do not contribute to BEAM law coverage.
  A failed test can still produce coverage; a missing export or failed report
  collection makes the command fail with `coverageError` in the JSON summary.
  With no selected laws, BEAM writes no report. A missing tool is reported, with how to install
  it, and the run goes on without coverage. Coverage runs every selected law.
- `--benchmarks`: after the laws, run the harness's
  [benchmarks](language/harness.md#benchmarks) with each target's test runner,
  every time (they are never cached), and print their measurements.
- `--json`: print a summary per target (`ran`, `unchanged`, `seed`, `ok`,
  `batches`, and `notRun`, `flaky`, `unmetCover`, `reach`, `vacuous`,
  `benchmarks` and `coverage` when there are any); the test runners' output
  goes to standard error. `seed`
  is the run's fresh seed. `batches` lists each [batch](#the-failure-database)
  in order with the `seed` it actually used, whether it was a `replay`, the
  laws it `ran` and any laws it left `notRun`. `ran` leaves out the `notRun`
  laws.

`lawspec test` exits with status 0 when every selected law passed, 1 when a
test or the run failed, and 2 when nothing failed but a law was
[vacuous](refinements.md#guards-and-reach): its generated tests passed
without one case reaching a guarded consequence. Each guarded law is listed
after the summary with `n of m generated cases reached the consequence`, or
`reach unknown` with the reason: the target's tests do not count it, or a
known discrepancy reproduced by an example, so the property did not run. A
vacuous law is not
recorded as passed, so the next run tests it again.

A law's [harness](language/harness.md) shapes the run: a skipped law has no
test to run, a known-discrepancy law's one test is expected to fail, flaky retries
and unmet `cover` requirements are listed after the summary. Benchmarks are
not laws, so `lawspec test` runs them only with `--benchmarks`; the target's
own test command runs them too, and prints their measurements. The harness runtimes write their statistics to
`.lawspec/reports/<target>/statistics`; `lawspec test` keeps each law's in its
results, and `lawspec evidence` shows them.

### The failure database

A law is recorded in
`.lawspec/failures/<target>/<project-hash>/laws.json` only when its own tests
failed, with the seed that exposed the failure. A law that passed, or whose
tests did not complete because another law in the same native invocation
failed, is not recorded. The next `lawspec test` runs the recorded laws first,
each with its failing seed, so the same inputs are generated again; a law
leaves the database when it passes. `--seed` overrides it. The Python and Rust
runtimes also keep their libraries' counterexamples there (Hypothesis's
example database and proptest's regressions), which they replay first.

A run is a sequence of batches: one replay batch for each recorded seed, then
the remaining laws with a fresh seed. The summary names the seed each batch
used:

```text
$ lawspec test
java: ran 9 law(s): 1 replayed with seed 319946530, 8 with seed 1729797406, 61 unchanged since their last passing run. FAILED
```

A failed batch does not stop the later ones, so a law that keeps failing
cannot keep new or changed laws from running. The one exception is a failed
batch in which no test executed at all (the tool is missing, or the project
does not compile): the later batches would fail the same way and are not
started. The laws no native process was started for have the outcome
`not-run` in `.lawspec/results`, in the JSON summary (`notRun`), in the text
summary (`Not run: …`) and in `lawspec evidence`. `not-run` is distinct from
`incomplete`, which means a native process ran for the law without
establishing a result. Neither is a pass, and both run again next time.

Each entry written by this rule has `"cause": "own-tests-failed"`. LawSpec
0.33 and earlier recorded every law of a failing native invocation, passing
or not, with that invocation's seed and no `cause`. An entry without a `cause`
is therefore unverified. It is replayed once with its seed: if the law's own
tests fail it is recorded again with a `cause`, and otherwise it is removed,
so a passing law runs with a fresh seed from then on. An unverified entry is
kept only while no test of its law has executed. There is nothing to migrate
by hand.

The project hash identifies its resolved root directory, as it does for cached
results and reports. Projects using the same target language have independent
failures; a passing project cannot clear another project's failures. Removing
and re-adding a target keeps its project identity.
JSON test summaries include each target's `root`, and text summaries distinguish
the roots when more than one project uses the same language.

Older databases without a project hash are preserved. Their seeds and saved
inputs are copied once into each project's initial database; subsequent runs
update only that project's copy.

Every target also keeps a failing case's inputs, not only its seed: in
`.lawspec/failures/<target>/<project-hash>/inputs/<law-id>.json`, each input in LawSpec's
[wire encoding](language/distribution.md#the-wire-encoding), the last (and
so, after shrinking, the smallest) failing case. The law's tests replay them
before new generated cases, with the message "replaying the failing inputs kept in
.lawspec/failures", and drop them once the law holds for them. A law whose
inputs the wire encoding cannot describe (a float, a handle, a generic data
type) is kept by its seed only.

On BEAM targets, the file name hashes the full law name so labels differing only
in punctuation remain separate. Its JSON record contains the readable law name
and wire inputs. Replays check the current refinements before calling an adapter
or acquiring a resource; incompatible inputs from an older law are discarded.

### Kept values

A run also keeps values it found, so later runs start from them. When a
generated case that passes holds a value of a restricted type (a wrapper or
record with a `where` restriction, however deep in the law's inputs), the
run records the case's inputs in the same [wire
encoding](language/distribution.md#the-wire-encoding), once for each set of
input types in a run, in `.lawspec/found/<key>.json`. The key is a hash of the
descriptors of the law's inputs and of the definitions they reach, the
restrictions included, so a changed restriction makes the old values
unreachable rather than wrong. Laws with the same input types share a file,
and so do the targets: the encoding is the same on every target, and a target
merges what it writes into what another wrote (a temporary file renamed over
the old one) instead of replacing it. A law whose input a harness strategy
draws from part of its type (`such that`, `one of`, a refined `any`) neither
records nor replays kept values: what is read back is checked against the
type, not the strategy, and another law may have recorded it. A plain
`any T` draws from the whole type, so it keeps values as the default does.

A later run, on any target, runs each kept case as one more case of its law
before the generated ones ("`<law>`: ran N kept value(s) found by earlier runs
in .lawspec/found"). Nothing read from the store is trusted: each input is
decoded and checked against the current restrictions of its type, and a case
that fails the check, or whose inputs no longer decode, is dropped from the
file. A case that passes the check but fails the law fails the test, as any
generated case would.

A file keeps the 16 most recent distinct cases of its key; `:kept-values` in
[`:generation`](configuration.md#generation) sets another number, and 0 turns
the store off: nothing is recorded and nothing is read, and the generated
tests carry no code for it. The store only adds cases. A clean checkout with
no store still has the compiler's own value of every restricted type a law's
input can hold, or the law is refused, and a law the compiler refuses stays
refused whatever the store holds.

`.lawspec/found` has a `.gitignore` that ignores it, as `.lawspec/failures`
has: kept values are a cache of luck, not part of the project. A project that
wants its found values in the repository removes that `.gitignore` and commits
the files; they are plain JSON, `{"key": ..., "values": [{"inputs": [hex, ...],
"used": N}]}`, where `used` counts the runs that ran the case, a case that
fails its law included.

Every native test command `lawspec test` starts gets `LAWSPEC_FOUND`, the
absolute path of `<project>/.lawspec/found`, where the project is the folder
of `lawspec.edn` (or of the file `--config` names). A test run directly, as
`mvn test` or `cargo test` does, finds the store by one rule on every target:
the runtime looks for `lawspec.edn` in its working directory and then in each
parent directory in turn, and uses `.lawspec/found` beside the first one it
finds. It does not depend on where the generated project sits, or on the
failure database. If no `lawspec.edn` is found above the working directory,
and `LAWSPEC_FOUND` is not set, the run neither records nor reads kept
values.

A law whose inputs the wire encoding cannot describe (a float, a handle, a type
defined by the program's native code) keeps nothing, and a restricted type
that is still checked by its generator is drawn as before. The Prolog target
runs the Python target's tests through Janus, so it records and replays kept
values as the Python target does.

Generated property tests read the seed from `LAWSPEC_SEED`, so a failure can
be repeated with the same seed outside LawSpec. Haskell tests also read hspec's
`HSPEC_SEED`, which `lawspec test` sets as well.

## `package`

Checks a package directory on its own and prints its name, version, units, laws,
data types and dependencies.

- `--project <directory>`: the package directory, containing
  `lawspec.edn`. Default: the current directory.

The package's own `dependencies` and `packages` fields are used to resolve its
dependencies. See [configuration](configuration.md#lawspec-packagejson).

## `examples`

Exports the bundled examples. Needs no configuration and no target tools.
This command exports program targets; artifact projects use `init` and `generate`.

- Without `--example`, compiles every bundled specification and writes its
  generated tests and adapter stubs to `<output>/<language>/`. Default output:
  `example_artifacts`.
- `--example payments` exports the runnable native-binding project for each
  target to `<output>/<language>/`. Default output: `native_payments`.
- `--target <language>` selects one program target; default, all program targets.
- `--output <directory>` must be relative, without parent traversal or symbolic
  links.

`examples` accepts only `--example`, `--target`, `--output`, `--machine-bits`,
`--json` and `--minify`. See
[Generate example artifacts](../how-to/generate-example-artifacts.md).

## Exit status

`0` on success. `1` when a command fails, a law is refuted, `doctor` finds a
target that is not ready, or `generate --check` finds changes. `evidence`
still lists a refuted law under `REFUTED` before it exits with status `1`. `prove` uses status `1` when a
law is refuted, and status `2` when a selected task remains incomplete or
unsupported. An `exempted` law-set check does not change the status until its
exemption expires.

## Project workflow and Learn

`lawspec project init|adopt|status|validate [--project <directory>] [--json]`
provides target-free setup and adoption, separate Canon/definition/evidence
reports, and validation of only configured layers ref:DEC-project-workflow.
`init` and `adopt` accept `--languages folio,javascript` for pinned Rice's Tax
setup. Existing metadata and application files are preserved. Use the existing
`lawspec init --target` command to add an application target. A compatible native
Canon executable may be selected through `CANON` for existing Canon projects.

`lawspec learn [--port <port>]` serves the packaged F#-first coding-course preview on
`127.0.0.1:8384` by default, without a manifest ref:DEC-learn-course-preview. Port 0 selects an
available port. See [the project workflow](../how-to/manage-projects.md).

`lawspec reference [<name>]` prints one of the references the LawSpec skills
read: `authoring.md` (the authoring guide), `library.json` (the compiler
inventory), `library.md` (the library reference), `prelude.lawspec` (the
reusable law source) or `curriculum.json` (the course). With no name it lists
them. They ship in the npm package, so they always match the installed
compiler; the skills keep only their instructions.

## Authoring discovery

See [authoring advisories](authoring-advisories.md) for `prelude`, `inspect`,
`advise`, strict enforcement, read-only behavior and analysis limits.

## Mutation testing

`lawspec mutate [paths...] --target go --json` runs acceptance-format `.mutant`
files. With no paths, it recursively finds `mutants/**/*.mutant`. Each file has
optional `expect:` / `expect-any:` output expectations, optional `forbid:`
lines naming text the failing output must not contain, an optional
`output-unchecked-on: <targets> | <reason>` line naming targets where the mutant
must fail but its output is not held to those expectations (the result carries
the reason as `outputUnchecked`), then edits:

    expect: sample::identity
    @@ native/adapter.go
    <<<<<<<
    return value
    =======
    return value + 1
    >>>>>>>


A search must occur exactly once; `*` replaces the entire existing file. The
baseline must pass with actual native checks. Baseline and mutations run in
separate temporary project copies, cleaned afterward. Files outside the project
and external symbolic links are rejected. Native application code still has its
normal host privileges; a temporary copy is not a process sandbox.

The copies share one compiler cache, seeded from the project's
`.lawspec/cache`, so a mutant that edits only native code compiles nothing
again and one that edits a specification recompiles only what the edit reaches.
Native test results are never reused between runs.

A mutant may edit a generated file, such as the generated code of a checked
definition. That run tests the file as edited: it is neither regenerated nor
accepted as the generated content, and every other generated file must still
be up to date.

`--mutation-timeout 120000` sets a positive per-run timeout in milliseconds.
Reports distinguish `killed`, `surviving`, `invalid`, `errored`, `timed-out` and
`unsupported`. A compiler rejection is invalid, not a law kill. Unexpected
failure expectations are errors. A kill requires an individually identified
executed failing law; a failed combined model method is not attributed to every
logical alias. JSON includes actual failing identities, a law-to-mutant
`killMatrix` and `uniqueKills` for mutants killed by exactly one observed law.
These are observed adequacy results for these mutations, not a proof that a law
is necessary or sufficient. Any result other than killed fails the command.
The acceptance `rejected-at:` header is parsed but does not promote rejection to
a kill in the public runner. ref:DEC-s1j-shared-failures
