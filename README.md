# LawSpec

**State the law once. Check it everywhere.**

> **Platform status — 2026-11-09:** The opt-in component runtime ships
> precompiled native packages. Linux x64 is accepted on emulated execution and
> **macOS x64 is unverified**. See the
> [release status](docs/reference/host-sdk.md#release-status).
>
> **Development status:** The full Haskell application port is **incomplete**;
> the existing runtime remains the default. See the
> [application work and acceptance gates](docs/reference/host-sdk.md#application-port-status).

LawSpec is a specification language for the laws your code must obey. It
compiles reusable laws and concrete examples into native property-based tests
and implementation adapters for Java, Python, JavaScript, TypeScript, Go,
Haskell, Kotlin, Rust, C#, F#, Swift, Erlang, Elixir, Gleam, Clojure, Groovy and
Scala. The compiler is written in Haskell and distributed on npm as prebuilt
WebAssembly, with a Node CLI and a typed JavaScript API.

The examples below use the current canonical authoring profile. The npm package
includes the compiler and learning track; no Haskell installation is needed.

## Features

- **Reusable laws.** A prelude of [round-trip, equivalence and algebraic laws](docs/reference/prelude-algebra.md), and your own generic laws.
- **Examples with expected results** that [pin each law down](docs/reference/language/laws-and-examples.md).
- **Native tests** with each [target's framework, generators and shrinkers](docs/how-to/targets/index.md).
- **A full scalar catalog** with [exact arithmetic](docs/reference/primitives.md) that never wraps.
- **Structural data**: [lists, `Maybe`, `Either`, products and sums](docs/reference/language/types-and-data.md).
- **Refinements and contracts** with [dependent generation](docs/reference/refinements.md) that constructs valid inputs.
- **Automatic definition checks** for [exhaustiveness, termination, definedness and contracts](docs/reference/language/definitions.md), with deliberately deferred postconditions enforced at runtime.
- **Indexed families** such as [length-indexed vectors](docs/reference/language/indexed-families.md), with proved indices.
- **Domain modeling** with [wrappers and workflows](docs/reference/language/domain-modeling.md).
- **Imports and versioned packages** of [shared laws and types](docs/reference/language/imports-and-packages.md).
- **Optional Z3 law proofs** through an [explicit solver host](docs/explanation/smt-proof.md), with task identities, limits and outcomes recorded.
- **Evidence** for every obligation: [proved, exhaustively checked, property tested, runtime checked or assumed](docs/reference/language/evidence-and-discharge.md).
- **Native bindings** to [your existing domain types and generators](docs/how-to/bind-native-types.md).
- **Safe regeneration**: [your adapters and build files stay yours](docs/explanation/ownership-and-regeneration.md).

## Install

Node 22+ and the selected target's build tools are required. No Haskell
toolchain is needed. The reference platforms are macOS and Linux. Native
Windows is supported for the CLI with the Java, Kotlin, Groovy, Scala,
JavaScript and TypeScript targets; the other targets are best-effort there, and
WSL runs all of them. See [compatibility](docs/reference/compatibility.md#windows).

To open the learning track locally:

```sh
npm install --global lawspec@0.37.0
lawspec learn
```

The `lawspec` command is also on PyPI (`pip install lawspec`; see
[Install from PyPI](docs/how-to/install-python.md)).

Open the printed loopback URL, or use [Learn on GoForge](https://goforge.dev/lawspec/learn/).
Six lessons pair worked examples with practice in F#, TypeScript or JavaScript.
The course is a teaching preview; later lessons and capstones remain deferred.

A checkout holds sources only: Git keeps no build output, so build the package
before using it. That needs Stack and the GHC WebAssembly toolchain
([Contribute](docs/how-to/contribute.md#building)); the npm release above does
not. To try a checkout's build in a **new, empty directory**, initialize before
installing, so that LawSpec can create `package.json` and its test script:

```sh
git clone https://github.com/brain-fuel/lawspec.git lawspec
make -C lawspec wasm
(cd lawspec && tools/wasm-host-core.sh)
npm ci --ignore-scripts --prefix lawspec/npm
mkdir lawspec-example
cd lawspec-example
node ../lawspec/npm/bin/lawspec.mjs init --target javascript
npm install --save-dev ../lawspec/npm
npx lawspec --version
npx lawspec check
npx lawspec explain 'example.codec::codec'
npx lawspec doctor
```

`npm ci` installs the checkout's own dependencies: npm links a directory
outside the project and does not install that directory's dependencies.
Installing the link needs no flags, and `--ignore-scripts` also works. If your
registry mirror does not have a released version yet,
[install from a release tarball](docs/how-to/install-and-init.md#install-from-a-release-tarball).
`ricestax`, which only `lawspec project` uses, is an
[optional package](docs/how-to/install-and-init.md#optional-packages).

New projects start with `verification.layers: []`: intrinsic definition checks
run, and no law verification is selected. Set `verification.layers` to
`[:property :examples]` in `lawspec.edn`, then run `npx lawspec generate`.
Implement `src/example/codec.mjs`, then run `npm test`:

```javascript
export function itoa(value) { return String(value); }
export function atoi(value) { return Number(value); }
```

In an existing project, install the checkout's `npm` directory first, then run
`npx lawspec init --target javascript`. `init` adds `"type": "module"` and the
`fast-check` development dependency to your `package.json`, installs
dependencies and runs the `doctor` checks. See
[Install LawSpec and create a project](docs/how-to/install-and-init.md).

## Codex and Claude Code plugin

The Git-backed `brain-fuel` marketplace includes the LawSpec plugin with three
skills: `lawspec-author` for specifications and adapters, `lawspec-project` for
project discovery and changes, and `lawspec-learn` for tutoring. The skills
print their references (the authoring guide, compiler inventory, library
reference and course) with `lawspec reference`, so they always match the
installed compiler and need no repository checkout. Install the LawSpec CLI
separately with Node 22+:

```sh
npm install --global lawspec@0.37.0
```

For **Codex**, run these commands in your terminal:

```sh
codex plugin marketplace add brain-fuel/lawspec \
  --sparse .agents/plugins --sparse plugins/lawspec
codex plugin add lawspec@brain-fuel
```

For **Claude Code**, run:

```sh
claude plugin marketplace add brain-fuel/lawspec \
  --sparse .claude-plugin plugins/lawspec
claude plugin install lawspec@brain-fuel
```

Alternatively, inside Claude Code use `/plugin marketplace add brain-fuel/lawspec`
and `/plugin install lawspec@brain-fuel`. Start a new session after installation.
Ask Codex to use `lawspec-author`, or invoke `/lawspec:lawspec-author` in Claude
Code; the project and tutor skills follow the same naming pattern.

The terminal commands use sparse checkouts for the marketplace and plugin
directories. For a local checkout, omit `--sparse` and its paths and replace
`brain-fuel/lawspec` with the checkout's absolute path. To pin a release in Codex, append
`--ref v0.37.0` to its marketplace-add command. In Claude Code, use
`https://github.com/brain-fuel/lawspec.git#v0.37.0` as the marketplace source.
Private repository installations require your existing GitHub access.

To refresh the Git source, run `codex plugin marketplace upgrade brain-fuel` or
`claude plugin marketplace update brain-fuel`; in Claude Code then run
`claude plugin update lawspec@brain-fuel`. In Codex, reinstall with
`codex plugin add lawspec@brain-fuel` to select the refreshed package. Restart
the host to load updated skills.

This is a repository marketplace, not a listing in either host's curated public
directory. The plugin has its own version, in its two host manifests
(`plugins/lawspec/.claude-plugin/plugin.json` and `.codex-plugin/plugin.json`,
kept identical); the course remains a teaching preview. The skills hold only
their instructions: they print the authoring guide, compiler inventory,
library reference, law source and course with `lawspec reference`, so they need
the `lawspec` CLI installed and always match its version. See the official
[Codex marketplace documentation](https://developers.openai.com/plugins/build/plugins)
and [Claude Code marketplace documentation](https://code.claude.com/docs/en/plugin-marketplaces).

## MCP server

LawSpec can expose a project's compiler through a local MCP server. From the
project directory, run `npx lawspec mcp`; a host can also launch that command
as a child process. To inspect it interactively, run:

```sh
npx @modelcontextprotocol/inspector npx lawspec mcp
```

The server provides `lawspec_check`, `lawspec_list_laws`, and
`lawspec_explain`. It reads the project's `lawspec.edn`, validates definitions,
and reports the configured law verification and its evidence statuses. See the
[MCP server guide](docs/how-to/use-mcp.md) for host setup and details.

## Example

```lawspec
unit example.atoi_codec

itoa :: Int32 -> Text
atoi :: Text -> Int32

law "|round trip| is
  definition :
    apply law "|left inverse| atoi itoa
  end definition
  description :
    "applying {itoa} and then {atoi} recovers the original integer"
  end description
  example "|negative integers use a minus sign and round-trip unchanged| :
    x = -42
    expect itoa x = "-42"
    expect atoi (itoa x) = -42
  end example
end law
end unit
```

`lawspec explain` says what the law checks, in plain English:

```text
Law: round trip
applying {itoa} and then {atoi} recovers the original integer
For every x (an Int32):
  The atoi for the itoa for this x must be this x.
```

`--view dev` shows the expanded property `atoi (itoa x) = x` with its
examples. `--view math` uses mathematical notation.

The generated tests check the example, signed 32-bit boundary cases and
randomized inputs against your `itoa` and `atoi`, on whichever targets you
configure.

## Targets

| Target | Build setup | Test libraries | Test command |
| --- | --- | --- | --- |
| `java` | Maven, JDK 25, release 25 (or release 21) | JetCheck 0.3.0, JUnit Jupiter 5.14.x or 6.0.x | `mvn test` |
| `python` | Python 3.13 or 3.14, pyproject | pytest 8.4.x, Hypothesis 6.135.26+ (6.x) | `python -m pytest` |
| `javascript` | Node 22+, npm, ESM | fast-check 4.x, node:test | `npm test` |
| `typescript` | Node 22+, npm, TypeScript 5.9.x, ESM | fast-check 4.x, node:test | `npm test` |
| `go` | Go modules, Go 1.22–1.26 | Rapid 1.2.0, testing | `go test ./...` |
| `haskell` | Stack, GHC 9.14.1 over LTS 24.58 | Hspec 2.11, Hedgehog 1.5, hspec-hedgehog 0.3 | `stack test` |
| `kotlin` | JDK/JVM 25, Gradle 9.1–9.3, Kotlin 2.3.21 | Kotest 5.9.1 | `gradle test` |
| `rust` | Rust 1.85+, edition 2024, Cargo | Proptest 1.11.0 | `cargo test` |

See the [target guides](docs/how-to/targets/index.md).

The [Prolog target](docs/reference/prolog.md) uses SWI-Prolog 10+, Janus and
Python 3.13+, with PLUnit slots over pytest and Hypothesis. Its public interfaces
are implemented; the full shared native acceptance matrix remains open.

The [artifact targets](docs/reference/artifact-targets.md) generate HCL
variables and values, YAML configuration and schemas, ANTLR data grammars,
and Make pipelines. These targets emit no application law tests.

## Documentation

The [documentation](docs/index.md) has tutorials, how-to guides, a reference
for the language, CLI, configuration and API, and explanations of the design.
Release history is in the [changelog](CHANGELOG.md). To work on LawSpec itself,
see [contributing](docs/how-to/contribute.md).

Syntax highlighting is available as a [VS Code extension](editors/vscode/README.md).

## License

MIT. See [LICENSE](LICENSE).

Start or adopt a project without choosing a language with `lawspec project init`
or `lawspec project adopt`. `lawspec project status` separates Canon decisions
from LawSpec evidence; `lawspec project validate` checks definitions and the
configured verification layers. [Project workflow](docs/how-to/manage-projects.md).
