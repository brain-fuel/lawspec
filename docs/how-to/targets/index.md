---
id: lawspec.how-to.targets.index
kind: how-to
title: Target setup guides
---
# Target setup guides

Each guide covers one target: the toolchain it needs, what `init` creates,
where generated files go, and how LawSpec types appear in your code.

| Target | Build setup | Test libraries | Test command |
| --- | --- | --- | --- |
| [`java`](java.md) | Maven, JDK 25, release 25 (or release 21) | JetCheck 0.3.0, JUnit Jupiter 5.14.x or 6.0.x | `mvn test` |
| [`python`](python.md) | Python 3.13 or 3.14, pyproject | pytest 8.4.x, Hypothesis 6.135.26+ (6.x) | `python -m pytest` |
| [`javascript`](javascript.md) | Node 22+, npm, ESM | fast-check 4.x, node:test | `npm test` |
| [`typescript`](typescript.md) | Node 22+, npm, TypeScript 5.9.x, ESM | fast-check 4.x, node:test | `npm test` |
| [`go`](go.md) | Go modules, Go 1.22–1.26 | Rapid >=1.2.0 <1.4.0, testing | `go test ./...` |
| [`haskell`](haskell.md) | Stack, GHC 9.14.1 over LTS 24.58 | Hspec 2.11, Hedgehog 1.5, hspec-hedgehog 0.3 | `stack test` |
| [`kotlin`](kotlin.md) | JDK/JVM 25, Gradle 9.1–9.3, Kotlin 2.3.21 | Kotest 5.9.1 | `gradle test` |
| [`rust`](rust.md) | Rust 1.85+, edition 2024, Cargo | Proptest 1.11.0 | `cargo test` |
| [`erlang`](erlang.md) | OTP 29, Rebar3 3.27.1 | PropEr 1.5.0, EUnit | `rebar3 eunit` |
| [`elixir`](elixir.md) | OTP 29, Elixir 1.20.x, Mix | StreamData 1.4.0, ExUnit | `mix test` |
| [`gleam`](gleam.md) | OTP 29, Gleam 1.18 or 1.19, Erlang target | qcheck 1.0.5, gleeunit 1.11.0 | `gleam test` |
| [`fsharp`](fsharp.md) | .NET SDK 10, MSBuild | xunit.v3 4.0.2 on Microsoft.Testing.Platform, FsCheck 3.4.0 | `dotnet test` |
| [`csharp`](csharp.md) | .NET SDK 10, MSBuild, over the F# runtime | xunit.v3 4.0.2 on Microsoft.Testing.Platform, FsCheck 3.4.0 | `dotnet test` |
| [`scala`](scala.md) | JDK 25, Scala CLI 1.16, Scala 3.9.0, over the JVM runtime | ScalaTest 3.2.20, ScalaCheck 1.20.0 | `scala test .` |
| [`clojure`](clojure.md) | JDK 25, Clojure CLI 1.12, deps.edn, over the Java model | test.check 1.1.3, clojure.test | `clojure -M:test` |
| [`groovy`](groovy.md) | JDK 25, Gradle 9.1–9.3, Groovy 5.0, over the Java model | Spock 2.5, JetCheck 0.3.0 | `gradle test` |
| [`swift`](swift.md) | Swift 6.2+, SwiftPM, macOS 26 for crypto | Swift Testing, LawSpec's property engine | `swift test` |
| [`prolog`](../../reference/prolog.md) | SWI-Prolog 10+, Python 3.13+, Janus 1.5.3 | PLUnit over pytest 8.4.x and Hypothesis 6.135.26+ (6.x) | `python lawspec_test.py` |

Exact version bounds are in [compatibility](../../reference/compatibility.md).

## What every target has in common

- **Adapters are yours.** `generate` creates one adapter stub per unit the first
  time, then never rewrites it. If a contract changes, it prints the new
  signature for you to apply.
- **Runtime support is source; test helpers are tests.** Generated data types,
  schemas, codecs, checked definitions and the scalar runtime go in the source
  directory and have no test-framework dependency. Property-testing helpers go
  in the test directory.
- **Values are checked at the boundary.** Every call into an adapter validates
  its arguments and result against the LawSpec types, including ranges,
  Unicode validity and the machine profile.
- **LawSpec equality is used, not native equality.** NaN differs from itself,
  signed zeros compare equal, Symbols compare by identity, and structures
  compare field by field.
- **Generation is native.** Tests use the framework's own generators and
  shrinkers. Recursive values have a size budget that reserves room for every
  field. Small finite domains are enumerated. An empty domain never makes a
  property pass.

See [formatting](../../reference/formatting.md) for each target's layout.
