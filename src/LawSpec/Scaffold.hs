-- | Build-file scaffolds for generated projects. These render known project
-- structure only; they never reformat user source. The readable layout is the
-- default, and minify selects the compact form, as for generated code.
module LawSpec.Scaffold
  ( scaffoldTargets, testCommand, setupAdvice, scaffoldFiles, scaffoldFilesWith, scaffoldFilesFor, scaffoldFilesForActors, scaffoldFilesForRelease, pekkoVersion, springStarterVersion
  , generatedRootsAdvice, buildHelperVersion
  , prepareCommands, scaffoldRequirements
  , PresentationCheck(..), presentationChecks, gleamTestPackage, rapidMinimum, rapidMaximum, rapidDefault
  ) where

import Data.List (intercalate)
import LawSpec.ActorRuntime (ActorRemote (..), ActorRuntime (..), ActorSettings (..))
import LawSpec.ProjectName (ProjectNames (..), exampleProject)
import LawSpec.TargetOptions (defaultJavaRelease, javaReleases)
import qualified LawSpec.Targets as Targets

-- | Supported stable Rapid releases and the scaffold baseline.
rapidMinimum, rapidMaximum, rapidDefault :: String
rapidMinimum = "1.2.0"
rapidMaximum = "1.4.0"
rapidDefault = "1.3.0"

-- | The pytest releases a Python project's test extra accepts: the 8.4
-- patch releases doctor verifies. The acceptance environment stays on an
-- exact release (test/locks/python.txt).
pytestRange :: String
pytestRange = ">=8.4.2,<8.5"

-- | The Hypothesis releases a Python project's test extra accepts: 6.135.26
-- up to the next major release, as doctor accepts.
hypothesisRange :: String
hypothesisRange = ">=6.135.26,<7"

-- | The release of goforge.dev/blake3sum a Go project's go.mod requires: the
-- Go runtime's BLAKE3. ref:DEC-blake3-port
blake3sumVersion :: String
blake3sumVersion = "1.0.0"

-- | The Apache Pekko release generated actors run on with :runtime :pekko.
-- ref:DEC-pekko-runtime
pekkoVersion :: String
pekkoVersion = "1.7.1"

-- | The Spring Boot actor starter (io.github.seonwkim:actor-spring-boot-starter
-- and its actor-test slice, on Spring Boot 3.5.16) generated actors run
-- through with :runtime :spring. ref:DEC-spring-actor-starter
springStarterVersion :: String
springStarterVersion = "1.0.0"

-- | The order users see the targets in everywhere: the CLI, the generated npm
-- facts and the docs read this one list. ref:DEC-generated-javascript
scaffoldTargets :: [String]
scaffoldTargets = Targets.targets

-- | Each target's tests run with its own build tool, so a generated project is
-- tested the way its developers already test. ref:DEC-native-property-frameworks
testCommand :: String -> Maybe String
testCommand target = lookup target
  [ ("rust", "cargo test")
  , ("java", "mvn test")
  , ("python", "python -m pytest")
  , ("prolog", "python lawspec_test.py")
  , ("javascript", "node --test test/*.test.mjs")
  , ("typescript", "npm exec -- tsc -p tsconfig.json && node --test dist/test/*.test.js")
  , ("go", "go test ./...")
  , ("haskell", "stack test")
  , ("kotlin", "gradle test")
  , ("scala", "scala test .")
  , ("erlang", "rebar3 eunit")
  , ("elixir", "mix test")
  , ("gleam", "gleam test")
  , ("fsharp", "dotnet test")
  , ("csharp", "dotnet test")
  , ("groovy", "gradle test")
  , ("clojure", "clojure -M:test")
  , ("swift", "swift test") ]

-- | Native source validation without executing selected property cases. The
-- host substitutes generated paths in these command recipes; the compiler
-- owns which commands establish a valid presented artifact.
data PresentationCheck = PresentationCheck
  { checkCommand :: String, checkArguments :: [String]
  , checkSuffix :: Maybe String, checkEach :: Bool
  , checkEnvironment :: [(String, String)]
  }

presentationChecks :: String -> [PresentationCheck]
presentationChecks target = case target of
  "rust" -> one "cargo" ["test", "--no-run"]
  "java" -> one "mvn" ["-q", "test-compile"]
  "kotlin" -> one "gradle" ["testClasses", "--console=plain"]
  "groovy" -> one "gradle" ["testClasses", "--console=plain"]
  "scala" -> one "scala" ["compile", "--test", "."]
  "go" -> one "go" ["test", "./...", "-run", "^$"]
  "haskell" -> one "stack" ["--no-terminal", "build", "--test", "--no-run-tests"]
  "fsharp" -> one "dotnet" ["build"]
  "csharp" -> one "dotnet" ["build"]
  "swift" -> one "swift" ["build", "--build-tests"]
  "erlang" -> one "rebar3" ["as", "test", "compile"]
  "elixir" -> [PresentationCheck "mix" ["compile"] Nothing False [("MIX_ENV", "test")]]
  "gleam" -> one "gleam" ["build"]
  "clojure" -> one "clojure" ["-M", "-e", "(require 'lawspec.build) (lawspec.build/compile-java! true) (shutdown-agents)"]
  "python" -> python
  "prolog" -> python ++ [PresentationCheck "swipl" ["-q", "-g", "halt", "-s"] (Just ".pl") True []]
  "javascript" -> [PresentationCheck "node" ["--check"] (Just ".mjs") True []]
  "typescript" -> one "npm" ["exec", "--", "tsc", "-p", "tsconfig.json"]
  _ -> []
  where
    one command args = [PresentationCheck command args Nothing False []]
    python = [PresentationCheck "python3"
      ["-B", "-c", "import ast,pathlib,sys; [ast.parse(pathlib.Path(p).read_text(),filename=p) for p in sys.argv[1:]]"]
      (Just ".py") False []]

-- | The commands that fetch a just-initialised project's dependencies, in
-- order. lawspec init runs them so that lawspec doctor passes without further
-- steps. Each was checked against the scaffold before any code is generated,
-- which is why .NET has none: its projects restore only once lawspec generate
-- has written the runtime projects they reference, and dotnet test restores
-- then. The host replaces {python} with the target's interpreter.
prepareCommands :: String -> [PresentationCheck]
prepareCommands target = case target of
  "java" -> one "mvn" ["-q", "test-compile"]
  "python" -> python
  "prolog" -> python
  "javascript" -> one "npm" ["install"]
  "typescript" -> one "npm" ["install"]
  -- "all" also records the checksums of the packages go test will load.
  "go" -> one "go" ["mod", "download", "all"]
  "haskell" -> one "stack" ["--no-terminal", "build", "--test", "--only-dependencies"]
  "kotlin" -> one "gradle" ["testClasses", "--console=plain"]
  "groovy" -> one "gradle" ["testClasses", "--console=plain"]
  "rust" -> one "cargo" ["fetch"]
  "erlang" -> one "rebar3" ["as", "test", "compile"]
  "elixir" -> [command "mix" ["deps.get"] [], command "mix" ["deps.compile"] [("MIX_ENV", "test")]]
  "gleam" -> one "gleam" ["build"]
  "scala" -> one "scala" ["compile", "--test", "."]
  "clojure" -> one "clojure" ["-P", "-M:test"]
  "swift" -> one "swift" ["package", "resolve"]
  _ -> []
  where
    command name args environment = PresentationCheck name args Nothing False environment
    one name args = [command name args []]
    python = one "{python}" ["-m", "pip", "install", "-e", ".[test]"]

-- | Settings an existing JSON build file must carry for the target, as key
-- paths and values. lawspec init adds the missing ones to a project that
-- already has the file and creates the file from the scaffold otherwise. Only
-- JSON files are listed: they can be changed without disturbing the rest of
-- the file, which a pom.xml or a Gradle script cannot.
scaffoldRequirements :: String -> [(FilePath, [([String], String)])]
scaffoldRequirements target = case target of
  "javascript" -> [("package.json", esModule : development ["fast-check"])]
  "typescript" ->
    [ ("package.json", esModule : development ["fast-check", "typescript", "@types/node"])
    , ("tsconfig.json", []) ]
  "fsharp" -> testingPlatform
  "csharp" -> testingPlatform
  _ -> []
  where
    esModule = (["type"], "module")
    development names = [(["devDependencies", name], version) | name <- names, Just version <- [lookup name nodeDevelopment]]
    testingPlatform = [("global.json", [(["test", "runner"], "Microsoft.Testing.Platform")])]

-- | The Node development packages the JavaScript and TypeScript scaffolds pin.
nodeDevelopment :: [(String, String)]
nodeDevelopment = [("fast-check", "4.10.2"), ("typescript", "5.9.3"), ("@types/node", "22.20.4")]

-- | The pinned toolchain each target is verified against, stated once so doctor,
-- the CLI and the docs give the same advice.
setupAdvice :: String -> Maybe String
setupAdvice "hcl" = Just "Generate Terraform variables and checked tfvars using lawspec generate. Run tofu init -backend=false, tofu validate and tofu plan -var-file=configuration.tfvars.json. Artifact generation does not execute application laws."
setupAdvice "yaml" = Just "Generate YAML 1.2 configuration and a JSON Schema 2020-12 schema using lawspec generate. Validate edited YAML with a JSON Schema validator. Artifact generation does not execute application laws."
setupAdvice "make" = Just "Run make to check the project, generate its configured targets and execute its program target tests using the installed lawspec CLI."
setupAdvice "antlr4" = Just "Compile LawSpecData.g4 with ANTLR 4. The grammar checks data syntax; numeric ranges and field predicates require the companion JSON Schema after decoding. Artifact generation does not execute application laws."
setupAdvice "prolog" = Just "Use SWI-Prolog 10.0+ and Python 3.13+ with janus-swi 1.5.3, pytest 8.4.x and Hypothesis 6.x. Install the generated project with python -m pip install -e \".[test]\". Run python lawspec_test.py (PLUnit with the checked Python model), or lawspec test. Set the target python field to the selected interpreter."
setupAdvice target = lookup target
  [ ("rust", "Use Rust 1.85+ with edition 2024, Proptest 1.11.0, num-bigint 0.4.8, num-rational 0.4.2, num-complex 0.4.6 and num-traits 0.2.19; a program that imports lawspec.crypto, lawspec.network or lawspec.randomness also needs sha3 0.12.0, shake 0.1.0, ml-kem 0.3.2, ml-dsa 0.1.1, slh-dsa 0.2.0-rc.5, aes-gcm 0.11.1 and getrandom 0.4.3. Run cargo test.")
  , ("java", "Use JDK 25+, Maven, JetCheck 0.3.0, JUnit Jupiter 5.14.x or 6.0.x, compiler plugin 3.14.1+, Surefire 3.5.x, and maven.compiler.release=25; a target with :release 21 in lawspec.edn uses JDK 21+ and maven.compiler.release=21 instead. A program that imports lawspec.crypto or lawspec.network needs the default release 25 (its JDK APIs arrived in Java 24) and Bouncy Castle bcprov-jdk18on 1.86. Run mvn test-compile.")
  , ("python", "Use Python 3.13+. Install pytest 8.4.x and Hypothesis 6.x into the selected environment, and, for a program that imports lawspec.crypto or lawspec.network, cryptography 50: python -m pip install -e \".[test]\". Configure pytest pythonpath=[\"src\"] and testpaths=[\"tests\"]. Set the target python field to the interpreter path if needed.")
  , ("javascript", "Use Node 22+, package.json type=module, npm install --save-dev fast-check@4.10.2, and for a program that imports lawspec.crypto or lawspec.network npm install @noble/post-quantum@0.7.1.")
  , ("typescript", "Use Node 22+, package.json type=module, npm install --save-dev fast-check@4.10.2 typescript@5.9.3 @types/node@22.20.4 (and npm install @noble/post-quantum@0.7.1 for a program that imports lawspec.crypto or lawspec.network). Configure tsconfig.json with module=NodeNext, target=ES2022, rootDir=., outDir=dist, include=[\"src/**/*.ts\",\"test/**/*.ts\"].")
  , ("go", "Use Go 1.25+ and go get pgregory.net/rapid@v" ++ rapidDefault ++ " goforge.dev/blake3sum@v" ++ blake3sumVersion ++ " (the second for a program that validates or masks records, whose masks hash with BLAKE3; and github.com/cloudflare/circl@v1.6.5 for a program that imports lawspec.crypto or lawspec.network), then go mod download.")
  , ("haskell", "Use Stack with lts-24.58 and compiler ghc-9.14.1 (allow-newer: true; extra-deps directory-1.3.11.0 and process-1.6.30.0 with the process flag os-string), directory and time as dependencies (and, for a program that imports lawspec.crypto, lawspec.network or lawspec.randomness, extra-deps crypton-1.1.5, ram-0.22.1, mlkem-0.2.3.0 and mldsa-0.1.1.0 as dependencies too), and test dependencies hspec, hedgehog, hspec-hedgehog, hspec-discover, and a test/Spec.hs using hspec-discover. Run stack build --test --no-run-tests.")
  , ("kotlin", "Use JDK 25, Gradle 9.3.0, Kotlin plugin 2.3.21, JVM target 25, Kotest 5.9.1 (runner, assertions, property), and useJUnitPlatform(); a program that imports lawspec.crypto or lawspec.network also needs Bouncy Castle bcprov-jdk18on 1.86. Run gradle testClasses.")
  , ("scala", "Use JDK 25 and Scala CLI 1.16 (the scala command), with Scala 3.9.0, ScalaCheck 1.20.0 and ScalaTest 3.2.20 (scalatest-funsuite) as test dependencies in project.scala; a program that imports lawspec.crypto or lawspec.network also needs Bouncy Castle bcprov-jdk18on 1.86. Run scala compile --test .")
  , ("erlang", "Use Erlang/OTP 29, Rebar3 3.27.1 and PropEr 1.5.0 as a Hex dependency in the test profile. Configure {eunit_opts, [{print_depth, 100}, {report, {lawspec_beam_report, []}}]}. Run rebar3 as test compile to prepare dependencies, then rebar3 eunit. Custom test directories must be in extra_src_dirs." ++ beamCryptoSetup)
  , ("elixir", "Use Erlang/OTP 29, Elixir 1.20.x and StreamData 1.4.0 as a direct Hex test dependency. Run mix deps.get and MIX_ENV=test mix deps.compile. In MIX_ENV=test include src and test/support in erlc_paths, and lib and test/support in elixirc_paths. Add LawSpec.Beam.ExUnitFormatter to ExUnit's formatters in test/test_helper.exs and use unfiltered discovery. Run mix test." ++ beamCryptoSetup)
  , ("fsharp", "Use the .NET 10 SDK (10.0.100 or later) with F# 10. dotnet test runs on Microsoft.Testing.Platform (global.json opts in) with xunit.v3 4.0.2; the generated runtime projects under lawspec/ use FSharp.Core from the SDK, LawSpec.Testing runs properties on FsCheck 3.4.0 and, for a program that imports lawspec.crypto or lawspec.network, BouncyCastle.Cryptography 2.7.0. Import src/LawSpec.Sources.props and tests/LawSpec.Tests.props in the project files, as lawspec init does. Run dotnet build.")
  , ("csharp", "Use the .NET 10 SDK (10.0.100 or later); the LawSpec runtime is F# and builds with the SDK's F# compiler. dotnet test runs on Microsoft.Testing.Platform (global.json opts in) with xunit.v3 4.0.2 and FsCheck 3.4.0 (referenced by lawspec/LawSpec.Testing); for a program that imports lawspec.crypto or lawspec.network the runtime also uses BouncyCastle.Cryptography 2.7.0. Reference lawspec/LawSpec.Runtime from the source project and lawspec/LawSpec.Testing from the test project, as lawspec init does. Run dotnet build.")
  , ("groovy", "Use JDK 25, Gradle 9.3.0 with the groovy plugin, Groovy 5.0.8 (org.apache.groovy:groovy), Spock 2.5-groovy-5.0, JetCheck 0.3.0 and JUnit Jupiter's API 5.14.0, and useJUnitPlatform(); the Java model compiles jointly with the Groovy sources, so src/main/java and src/test/java are Groovy source directories. A program that imports lawspec.crypto or lawspec.network also needs Bouncy Castle bcprov-jdk18on 1.86. Run gradle testClasses.")
  , ("clojure", "Use JDK 25 and the Clojure CLI 1.12 with Clojure 1.12.5 and, for tests, test.check 1.1.3 (the :test alias). The Java model in java/src compiles with the JDK's compiler into target/classes, which lawspec.build does before the tests run (clojure -M:build compiles it alone). A program that imports lawspec.crypto or lawspec.network also needs Bouncy Castle bcprov-jdk18on 1.86. Run clojure -M:test.")
  , ("swift", "Use Swift 6.2 or later (Xcode 26 on macOS 26, where CryptoKit has ML-KEM and ML-DSA) and SwiftPM. The generated runtime and test support are local targets under lawspec/ with no package dependencies; tests run on Swift Testing, from the toolchain, with LawSpec's own property engine. Package.swift declares the targets LawSpecRuntime, LawSpecTesting, App (src) and AppTests (tests), as lawspec init writes it. Run swift build --build-tests.")
  , ("gleam", "Use Erlang/OTP 29, Gleam 1.18 or 1.19, gleam_stdlib 1.0.5, gleeunit 1.11.0 and qcheck 1.0.5. Select target=erlang, src/test directories, and the lawspec_test_support development dependency at ./test-support. In test/<package>_test.gleam use @external(erlang, \"lawspec_beam_test_run\", \"gleam_main\") pub fn main() -> Nil. Prepare dependencies with gleam build, then run gleam test." ++ beamCryptoSetup) ]

beamCryptoSetup :: String
beamCryptoSetup = " Programs importing lawspec.crypto or lawspec.network need OTP's post-quantum crypto support and a Unix C toolchain (WSL on Windows). Install OpenSSL 3.5+ development headers with the same major version as OTP, then run escript lawspec_crypto_build.escript before compiling. The builder uses pkg-config or Homebrew; LAWSPEC_OPENSSL_PREFIX overrides the installation. Ship the compiled priv directory with the application."

-- | The example project's files in the order the project is written, for a
-- program that uses no crypto library. This and the four functions after it
-- name the project lawspec-example, for the examples corpus, Learn and the
-- suites whose fixtures spell that name; lawspec init names the project it
-- is run in (scaffoldFilesForRelease). ref:DEC-scaffold-project-name
scaffoldFiles :: Bool -> String -> Either String [(FilePath, String)]
scaffoldFiles = scaffoldFilesWith False

-- | Erlang test FFI is a local development dependency so Gleam production
-- exports omit it along with qcheck. Gleam otherwise ships foreign test files.
-- PropEr, StreamData and qcheck are the BEAM property libraries.
-- ref:DEC-beam-property-libraries
gleamTestPackage :: String
gleamTestPackage = unlines
  [ "# Generated test helpers are a development-only dependency."
  , "name = \"lawspec_test_support\"", "version = \"0.1.0\"", "target = \"erlang\"", ""
  , "[dependencies]", "qcheck = \"== 1.0.5\"" ]

-- With crypto: the libraries of lawspec.crypto's default handlers and of
-- lawspec.network's secure transport, only for programs that import them.
scaffoldFilesWith :: Bool -> Bool -> String -> Either String [(FilePath, String)]
scaffoldFilesWith = scaffoldFilesFor LawSpecActors

-- | A JVM target's build with the actor runtime it chose: Pekko's typed actors
-- join the dependencies only when :actors selects :pekko, so the default
-- scaffolds are unchanged. ref:DEC-pekko-runtime
scaffoldFilesFor :: ActorRuntime -> Bool -> Bool -> String -> Either String [(FilePath, String)]
scaffoldFilesFor runtime = scaffoldFilesForActors (ActorSettings runtime LawSpecRemote)

-- | The same with the target's whole :actors settings: Pekko Cluster's typed
-- API joins the dependencies only with :remote :cluster.
-- ref:DEC-pekko-cluster-remote
scaffoldFilesForActors :: ActorSettings -> Bool -> Bool -> String -> Either String [(FilePath, String)]
scaffoldFilesForActors = scaffoldFilesForRelease exampleProject defaultJavaRelease

-- | A named project's files at a Java release (lawspec.edn's :release). Only
-- the Java target's build file names a release; the others ignore it. The
-- names are written as given: LawSpec.ProjectName makes them valid.
scaffoldFilesForRelease :: ProjectNames -> Int -> ActorSettings -> Bool -> Bool -> String -> Either String [(FilePath, String)]
scaffoldFilesForRelease names release (ActorSettings runtime remote) crypto minify target = case target of
  "hcl" -> Right []
  "yaml" -> Right []
  "make" -> Right []
  "antlr4" -> Right []
  "erlang" -> Right
    [ ("rebar.config", unlines $
        [ "{erl_opts, [debug_info]}."
        , "{eunit_opts, [{print_depth, 100}, {report, {lawspec_beam_report, []}}]}."
        , "{profiles, [{test, [{deps, [{proper, \"1.5.0\"}]}]}]}." ] ++
        [ "{pre_hooks, [{compile, \"escript lawspec_crypto_build.escript\"}]}." | crypto])
    , ("src/" ++ projectAtom names ++ ".app.src", unlines
        [ "{application, " ++ projectAtom names ++ ", ["
        , "    {description, \"" ++ projectDescription names ++ "\"},"
        , "    {vsn, \"0.1.0\"},"
        , "    {modules, []},"
        , "    {registered, []},"
        , "    {applications, [kernel, stdlib" ++ (if crypto then ", crypto" else "") ++ "]}"
        , "]}." ]) ]
  "elixir" -> Right
    [ ("mix.exs", unlines $ (if crypto then
        [ "defmodule Mix.Tasks.Compile.LawspecCrypto do"
        , "  use Mix.Task.Compiler"
        , "  def run(_args) do"
        , "    {output, status} = System.cmd(\"escript\", [\"lawspec_crypto_build.escript\"], stderr_to_stdout: true)"
        , "    IO.write(output)"
        , "    if status != 0, do: Mix.raise(\"LawSpec crypto bridge compilation failed\")"
        , "    {:ok, []}"
        , "  end", "end", "" ] else []) ++
        [ "defmodule " ++ projectModule names ++ ".MixProject do"
        , "  use Mix.Project", ""
        , "  def project do"
        , "    [app: :" ++ projectAtom names ++ ", version: \"0.1.0\", elixir: \"~> 1.20\","
        , "     erlc_paths: [\"src\"] ++ test_paths(), elixirc_paths: [\"lib\"] ++ test_paths()," ] ++
        [ "     compilers: [:lawspec_crypto] ++ Mix.compilers()," | crypto] ++
        [
          "     deps: [{:stream_data, \"== 1.4.0\", only: :test}]]"
        , "  end", ""
        , "  defp test_paths, do: if(Mix.env() == :test, do: [\"test/support\"], else: [])", ""
        , "  def application do"
        , "    [extra_applications: [:logger" ++ (if crypto then ", :crypto" else "") ++ "]]"
        , "  end", "end" ])
    , ("test/test_helper.exs", unlines
        [ "case System.get_env(\"LAWSPEC_SEED\") do"
        , "  nil -> ExUnit.start()"
        , "  seed -> ExUnit.start(seed: String.to_integer(seed))"
        , "end"
        , "if Code.ensure_loaded?(LawSpec.Beam.ExUnitFormatter) do"
        , "  ExUnit.configure(formatters: Enum.uniq(ExUnit.configuration()[:formatters] ++ [LawSpec.Beam.ExUnitFormatter]))"
        , "end"
        , "if Code.ensure_loaded?(:lawspec_beam_resources) do"
        , "  :lawspec_beam_resources.configure_suite(Process.whereis(ExUnit.Server))"
        , "  ExUnit.after_suite(fn _ -> :lawspec_beam_resources.stop_suite() end)"
        , "end" ]) ]
  "gleam" -> Right
    [ ("gleam.toml", unlines
        [ "name = \"" ++ projectAtom names ++ "\"", "version = \"0.1.0\""
        , "gleam = \">= 1.18.0\"", "target = \"erlang\"", ""
        , "[dependencies]", "gleam_stdlib = \"== 1.0.5\"", ""
        , "[dev-dependencies]", "gleeunit = \"== 1.11.0\"", "qcheck = \"== 1.0.5\""
        , "lawspec_test_support = { path = \"./test-support\" }" ])
    , ("test-support/gleam.toml", gleamTestPackage)
    , ("test-support/src/.gitkeep", "")
    , ("test/" ++ projectAtom names ++ "_test.gleam", unlines
        [ "@external(erlang, \"lawspec_beam_test_run\", \"gleam_main\")"
        , "pub fn main() -> Nil" ]) ]
  "rust" -> Right
    [ ("src/lib.rs", "// Application library. LawSpec maintains the included module declarations.\ninclude!(\"lawspec_modules.rs\");\n")
    , ("Cargo.toml", unlines $
        [ "[package]", "name = \"" ++ projectPackage names ++ "\"", "version = \"0.1.0\"", "edition = \"2024\""
        , "rust-version = \"1.85\"", "publish = false", ""
        , "[dependencies]", "num-bigint = \"=0.4.8\"", "num-rational = \"=0.4.2\""
        , "num-complex = \"=0.4.6\"", "num-traits = \"=0.2.19\"" ] ++
        (if crypto then
        [ "# lawspec.crypto's default handlers and lawspec.network"
        , "sha3 = \"=0.12.0\"", "shake = \"=0.1.0\"", "ml-kem = \"=0.3.2\""
        , "ml-dsa = { version = \"=0.1.1\", default-features = false, features = [\"alloc\"] }"
        , "slh-dsa = \"=0.2.0-rc.5\"", "aes-gcm = \"=0.11.1\"", "getrandom = \"=0.4.3\"" ] else []) ++
        [ "", "[dev-dependencies]", "proptest = \"=1.11.0\"" ]) ]
  "javascript" -> Right
    [ ("package.json", json (Obj (commonPackage ++
        [ ("scripts", Obj [("test", Str "node --test test/*.test.mjs")]) ] ++ noble ++
        [ ("devDependencies", Obj (nodePackages ["fast-check"])) ]))) ]
  "typescript" -> Right
    [ ("package.json", json (Obj (commonPackage ++
        [ ("scripts", Obj [("test", Str "npm exec -- tsc -p tsconfig.json && node --test dist/test/*.test.js")]) ] ++ noble ++
        [ ("devDependencies", Obj (nodePackages ["fast-check", "typescript", "@types/node"])) ])))
    , ("tsconfig.json", json (Obj
        [ ("compilerOptions", Obj
            [ ("target", Str "ES2022"), ("module", Str "NodeNext"), ("rootDir", Str "."), ("outDir", Str "dist")
            , ("strict", Bool True), ("esModuleInterop", Bool True), ("skipLibCheck", Bool True) ])
        , ("include", Arr [Str "src/**/*.ts", Str "test/**/*.ts"]) ])) ]
  language | language `elem` ["python","prolog"] -> Right
    [ ("pyproject.toml", unlines
        [ "[build-system]", "requires = [\"setuptools==80.9.0\"]", "build-backend = \"setuptools.build_meta\"", ""
        , "[project]", "name = \"" ++ projectPackage names ++ "\"", "version = \"0.1.0\"", "requires-python = \">=3.13\""
        , "dependencies = [" ++ intercalate ", "
            (["\"cryptography==50.0.2\"" | crypto] ++ ["\"janus-swi==1.5.3\"" | language=="prolog"]) ++ "]", ""
        , "[project.optional-dependencies]", "test = [\"pytest" ++ pytestRange ++ "\", \"hypothesis" ++ hypothesisRange ++ "\"]", ""
        , "[tool.setuptools.packages.find]", "where = [\"src\"]", ""
        , "[tool.pytest.ini_options]", "pythonpath = [\"src\"]", "testpaths = [\"tests\"]" ]) ]
  "java"
    | release `notElem` javaReleases -> Left ("Java release " ++ show release ++ " is not supported; choose " ++ intercalate " or " (map show javaReleases))
    | otherwise -> Right [("pom.xml", renderXml minify 0 (mavenProject names release crypto pekko cluster spring) ++ "\n")]
  "go" -> Right [("go.mod", unlines $
    [ "module " ++ projectGoModule names, "", "go 1.25.0", ""
    ] ++
    -- goforge.dev/blake3sum is the runtime's BLAKE3 (maskDigest, maskHash):
    -- lawspec_blake3.go imports it in a program whose definitions hash.
    (if crypto then
    [ "require (", "\tgithub.com/cloudflare/circl v1.6.5", "\tgoforge.dev/blake3sum v" ++ blake3sumVersion, "\tpgregory.net/rapid v" ++ rapidDefault, ")", ""
    , "require (", "\tgithub.com/klauspost/cpuid/v2 v2.2.7 // indirect", "\tgolang.org/x/crypto v0.54.0 // indirect", "\tgolang.org/x/sys v0.47.0 // indirect", ")" ]
    else
    [ "require (", "\tgoforge.dev/blake3sum v" ++ blake3sumVersion, "\tpgregory.net/rapid v" ++ rapidDefault, ")", ""
    , "require (", "\tgithub.com/klauspost/cpuid/v2 v2.2.7 // indirect", "\tgolang.org/x/sys v0.29.0 // indirect", ")" ]))]
  "haskell" -> Right
    [ ("stack.yaml", unlines
        [ "# GHC 9.14.1 over LTS 24.58. No Stackage snapshot ships 9.14 yet, so the"
        , "# boot packages it needs newer than the snapshot's are extra-deps."
        , "snapshot: lts-24.58", "compiler: ghc-9.14.1", "allow-newer: true", "packages: [.]"
        , "flags:", "  process:", "    os-string: true"
        , "# GHC 9.14.1's float-inwards pass can miscompile; turning it off for"
        , "# every package changes where a binding is allocated, never a result."
        , "ghc-options:", "  \"$everything\": -fno-float-in"
        ] ++
        (if crypto
          then "# with lawspec.crypto's default handlers and lawspec.network's\nextra-deps: [directory-1.3.11.0, process-1.6.30.0, crypton-1.1.5, ram-0.22.1, mlkem-0.2.3.0, mldsa-0.1.1.0]\n"
          else "extra-deps: [directory-1.3.11.0, process-1.6.30.0]\n"))
    , ("package.yaml", unlines
        [ "name: " ++ projectPackage names, "version: 0.1.0", "dependencies: [base, text, bytestring, containers, network, directory, time" ++
            (if crypto then ", crypton, mlkem, mldsa, ram]" else "]")
        , "library:", "  source-dirs: src", "tests:", "  laws:", "    main: Spec.hs", "    source-dirs: test"
        , "    dependencies: [" ++ projectPackage names ++ ", hspec, hedgehog, hspec-hedgehog, containers, mtl]"
        -- Deep Hedgehog bind plans make GHC specialization prohibitively
        -- expensive. Keep the test component and its support modules at O0;
        -- the adapter/definition library retains the project's optimization.
        , "    ghc-options: [-O0, -threaded, -rtsopts, \"-with-rtsopts=-N\"]"
        , "    build-tools: [hspec-discover]" ])
    , ("test/Spec.hs", "{-# OPTIONS_GHC -F -pgmF hspec-discover #-}\n") ]
  "kotlin" -> Right
    [ ("settings.gradle.kts", "rootProject.name = \"" ++ projectPackage names ++ "\"\n")
    -- Kotlin otherwise inherits Gradle's small default heap. Complete finite
    -- boundary suites need room for all generated registration helpers.
    -- https://kotlinlang.org/docs/gradle-compilation-and-caches.html
    , ("gradle.properties", "kotlin.daemon.jvmargs=-Xmx2g\n")
    , ("build.gradle.kts", intercalate (if minify then "\n" else "\n\n")
        ([ kotlinBlock "plugins" ["kotlin(\"jvm\") version \"2.3.21\""] ] ++
        [ "group = \"" ++ group ++ "\"" | Just group <- [projectGradleGroup names] ] ++
        [ kotlinBlock "repositories" ["mavenCentral()"]
        , kotlinBlock "kotlin" ["jvmToolchain(25)"]
        , kotlinBlock "dependencies"
            ([ "implementation(\"org.jetbrains.kotlinx:kotlinx-coroutines-core:1.8.0\")" ] ++
             [ "implementation(\"org.bouncycastle:bcprov-jdk18on:1.86\")" | crypto ] ++
             [ "implementation(\"org.apache.pekko:pekko-actor-typed_3:" ++ pekkoVersion ++ "\")" | pekko ] ++
             [ "implementation(\"org.apache.pekko:pekko-cluster-typed_3:" ++ pekkoVersion ++ "\")" | cluster ] ++
             [ "implementation(\"io.github.seonwkim:actor-spring-boot-starter:" ++ springStarterVersion ++ "\")" | spring ] ++
             [ "testImplementation(\"io.kotest:kotest-runner-junit5:5.9.1\")"
             , "testImplementation(\"io.kotest:kotest-assertions-core:5.9.1\")"
             , "testImplementation(\"io.kotest:kotest-property:5.9.1\")" ])
        , kotlinBlock "tasks.test" ["useJUnitPlatform()"] ]) ++ "\n") ]
  -- Scala CLI reads the build from directives; the sources keep sbt's
  -- layout. ref:DEC-scala-on-the-jvm-runtime
  "scala" -> Right
    [ ("project.scala", unlines (
        [ "// The build, for Scala CLI (the scala command): scala test ."
        , "//> using scala 3.9.0"
        , "//> using options -deprecation -feature"
        , "//> using javaOpt --sun-misc-unsafe-memory-access=allow" ] ++
        [ "//> using dep org.bouncycastle:bcprov-jdk18on:1.86" | crypto ] ++
        [ "//> using dep org.apache.pekko::pekko-actor-typed:" ++ pekkoVersion | pekko ] ++
        [ "//> using dep org.apache.pekko::pekko-cluster-typed:" ++ pekkoVersion | cluster ] ++
        [ "//> using test.dep org.scalacheck::scalacheck:1.20.0"
        , "//> using test.dep org.scalatest::scalatest-funsuite:3.2.20" ])) ]
  -- Groovy over the Java model: Gradle compiles both jointly (DEC-groovy-over-java).
  "groovy" -> Right
    [ ("settings.gradle", "rootProject.name = '" ++ projectPackage names ++ "'\n")
    , ("build.gradle", intercalate (if minify then "\n" else "\n\n")
        ([ kotlinBlock "plugins" ["id 'groovy'"] ] ++
        [ "group = '" ++ group ++ "'" | Just group <- [projectGradleGroup names] ] ++
        [ kotlinBlock "repositories" ["mavenCentral()"]
        , kotlinBlock "java" ["toolchain { languageVersion = JavaLanguageVersion.of(25) }"]
        , kotlinBlock "sourceSets"
            [ "main { java { srcDirs = [] }; groovy { srcDirs = ['src/main/groovy', 'src/main/java'] } }"
            , "test { java { srcDirs = [] }; groovy { srcDirs = ['src/test/groovy', 'src/test/java'] } }" ]
        , kotlinBlock "tasks.withType(org.gradle.api.tasks.compile.GroovyCompile).configureEach"
            [ "groovyOptions.forkOptions.memoryMaximumSize = '2g'" ]
        , kotlinBlock "dependencies"
            ([ "implementation 'org.apache.groovy:groovy:5.0.8'" ] ++
             [ "implementation 'org.bouncycastle:bcprov-jdk18on:1.86'" | crypto ] ++
             [ "implementation 'org.apache.pekko:pekko-actor-typed_3:" ++ pekkoVersion ++ "'" | pekko ] ++
             [ "implementation 'org.apache.pekko:pekko-cluster-typed_3:" ++ pekkoVersion ++ "'" | cluster ] ++
             [ "implementation 'io.github.seonwkim:actor-spring-boot-starter:" ++ springStarterVersion ++ "'" | spring ] ++
             [ "testImplementation platform('org.spockframework:spock-bom:2.5-groovy-5.0')"
             , "testImplementation 'org.spockframework:spock-core'"
             , "testImplementation 'org.jetbrains:jetCheck:0.3.0'"
             , "testImplementation 'org.junit.jupiter:junit-jupiter-api:5.14.0'"
             , "testRuntimeOnly 'org.junit.platform:junit-platform-launcher'" ])
        , kotlinBlock "test" ["useJUnitPlatform()"] ]) ++ "\n") ]
  -- Clojure over the Java model: deps.edn, with the compiled model on the
  -- classpath (DEC-clojure-over-java).
  "clojure" -> Right
    [ ("deps.edn", unlines $
        [ "{:paths [\"src\" \"target/classes\"]"
        , " :deps {org.clojure/clojure {:mvn/version \"1.12.5\"}" ++
            (if crypto then "\n        org.bouncycastle/bcprov-jdk18on {:mvn/version \"1.86\"}" else "") ++
            (if pekko then "\n        org.apache.pekko/pekko-actor-typed_3 {:mvn/version \"" ++ pekkoVersion ++ "\"}" else "") ++
            (if cluster then "\n        org.apache.pekko/pekko-cluster-typed_3 {:mvn/version \"" ++ pekkoVersion ++ "\"}" else "") ++
            (if spring then "\n        io.github.seonwkim/actor-spring-boot-starter {:mvn/version \"" ++ springStarterVersion ++ "\"}" else "") ++ "}"
        , " :aliases"
        , " {:test {:extra-paths [\"test\" \"target/test-classes\"]"
        , "         :extra-deps {org.clojure/test.check {:mvn/version \"1.1.3\"}}"
        , "         :main-opts [\"-m\" \"lawspec.test-runner\"]}"
        , "  :build {:main-opts [\"-m\" \"lawspec.build\"]}}}" ]) ]
  _ | target `elem` ["fsharp", "csharp"] -> Right (dotnetScaffold (projectType names) minify target)
  "swift" -> Right (swiftScaffold (projectType names) minify)
  _ -> Left ("Unknown target: " ++ target)
  where
    pekko = runtime /= LawSpecActors
    spring = runtime == SpringActors
    cluster = pekko && remote == ClusterRemote
    noble = [("dependencies", Obj [("@noble/post-quantum", Str "0.7.1")]) | crypto]
    commonPackage = [("name", Str (projectPackage names)), ("version", Str "0.1.0"), ("private", Bool True), ("type", Str "module")]
    nodePackages packages = [(name, Str version) | name <- packages, Just version <- [lookup name nodeDevelopment]]
    kotlinBlock name statements
      | minify = name ++ " { " ++ intercalate "; " statements ++ " }"
      | otherwise = name ++ " {\n" ++ intercalate "\n" (map ("    " ++) statements) ++ "\n}"
    json value = renderJson minify 0 value ++ "\n"

-- | A .NET solution: the source project and its tests, over the LawSpec
-- runtime projects the compiler writes to lawspec/. F# lists its files in
-- order, so its projects import the generated props. dotnet test runs the
-- tests on Microsoft.Testing.Platform. ref:DEC-fsharp-runtime-from-scratch
dotnetScaffold :: String -> Bool -> String -> [(FilePath, String)]
dotnetScaffold name minify target =
  [ ("global.json", "{ \"test\": { \"runner\": \"Microsoft.Testing.Platform\" } }\n")
  , (name ++ ".slnx", lines' $
      [ "<Solution>"
      , "  <Project Path=\"src/" ++ name ++ "." ++ ext ++ "\" />"
      , "  <Project Path=\"tests/" ++ name ++ ".Tests." ++ ext ++ "\" />"
      , "  <Project Path=\"lawspec/LawSpec.Runtime/LawSpec.Runtime.fsproj\" />"
      , "  <Project Path=\"lawspec/LawSpec.Testing/LawSpec.Testing.fsproj\" />" ] ++
      [ "  <Project Path=\"lawspec/LawSpec.Model/LawSpec.Model.fsproj\" />" | target == "csharp" ] ++
      [ "</Solution>" ])
  , ("src/" ++ name ++ "." ++ ext, lines'
      ([ "<Project Sdk=\"Microsoft.NET.Sdk\">"
       , "  <PropertyGroup>"
       , "    <TargetFramework>net10.0</TargetFramework>"
       , "    <RootNamespace>" ++ name ++ "</RootNamespace>" ] ++
       [ "    <Nullable>disable</Nullable>" | target == "csharp" ] ++
       [ "  </PropertyGroup>"
       , "  <Import Project=\"LawSpec.Sources.props\" />"
       , "  <ItemGroup>"
       , "    <ProjectReference Include=\"../lawspec/LawSpec.Runtime/LawSpec.Runtime.fsproj\" />"
       , "  </ItemGroup>"
       , "</Project>" ]))
  , ("tests/" ++ name ++ ".Tests." ++ ext, lines'
      ([ "<Project Sdk=\"Microsoft.NET.Sdk\">"
       , "  <PropertyGroup>"
       , "    <TargetFramework>net10.0</TargetFramework>"
       , "    <OutputType>Exe</OutputType>"
       , "    <IsPackable>false</IsPackable>"
       , "    <IsTestProject>true</IsTestProject>" ] ++
       [ "    <Nullable>disable</Nullable>" | target == "csharp" ] ++
       [ "  </PropertyGroup>"
       , "  <Import Project=\"LawSpec.Tests.props\" />"
       , "  <ItemGroup>"
       , "    <ProjectReference Include=\"../src/" ++ name ++ "." ++ ext ++ "\" />"
       , "    <ProjectReference Include=\"../lawspec/LawSpec.Testing/LawSpec.Testing.fsproj\" />"
       , "    <PackageReference Include=\"xunit.v3\" Version=\"4.0.2\" />"
       , "  </ItemGroup>"
       , "</Project>" ])) ]
  where
    ext = if target == "fsharp" then "fsproj" else "csproj"
    lines' = if minify then unlines . map (dropWhile (== ' ')) else unlines

-- | A SwiftPM package: the runtime and test support the compiler writes to
-- lawspec/, the program's sources in src (the App module) and its tests in
-- tests. macOS 26 is the first with CryptoKit's ML-KEM and ML-DSA. It is
-- laid out as swift-format writes it.
-- ref:DEC-swift-runtime-from-scratch
swiftScaffold :: String -> Bool -> [(FilePath, String)]
swiftScaffold name minify =
  [ ("Package.swift", lines'
      [ "// swift-tools-version: 6.2"
      , "import PackageDescription"
      , ""
      , "let package = Package("
      , "  name: \"" ++ name ++ "\","
      , "  platforms: [.macOS(.v26)],"
      , "  targets: ["
      , "    .target(name: \"LawSpecRuntime\", path: \"lawspec/LawSpecRuntime\"),"
      , "    .target("
      , "      name: \"LawSpecTesting\", dependencies: [\"LawSpecRuntime\"], path: \"lawspec/LawSpecTesting\"),"
      , "    .target(name: \"App\", dependencies: [\"LawSpecRuntime\"], path: \"src\"),"
      , "    .testTarget("
      , "      name: \"AppTests\", dependencies: [\"App\", \"LawSpecRuntime\", \"LawSpecTesting\"], path: \"tests\"),"
      , "  ]"
      , ")" ]) ]
  where lines' = if minify then unlines . filter (not . null) else unlines

-- | The JSON subset these files need, laid out as JSON.stringify(value, null, 2)
-- (or without indentation when minified), keeping field order.
data Json = Str String | Bool Bool | Arr [Json] | Obj [(String, Json)]

renderJson :: Bool -> Int -> Json -> String
renderJson minify depth value = case value of
  Str s -> quote s
  Bool b -> if b then "true" else "false"
  Arr items -> container "[" "]" (map (renderJson minify (depth + 1)) items)
  Obj fields -> container "{" "}"
    [quote key ++ (if minify then ":" else ": ") ++ renderJson minify (depth + 1) v | (key, v) <- fields]
  where
    container open close [] = open ++ close
    container open close items
      | minify = open ++ intercalate "," items ++ close
      | otherwise = open ++ "\n" ++ intercalate ",\n" (map (indent (depth + 1) ++) items) ++
          "\n" ++ indent depth ++ close
    indent n = replicate (2 * n) ' '
    quote s = "\"" ++ concatMap escape s ++ "\""
    escape '"' = "\\\""
    escape '\\' = "\\\\"
    escape c = [c]

data Xml = Element String [(String, String)] (Either String [Xml])

-- | The build-helper-maven-plugin release the generated-roots advice names.
buildHelperVersion :: String
buildHelperVersion = "3.6.2"

-- | What a Java build needs so that it compiles the generated directories
-- (lawspec.edn's :generated-source-dir and :generated-test-dir): Maven's
-- build-helper executions and the Gradle sourceSets equivalent. Maven and
-- Gradle each compile one source root unless told of more; this is the
-- registration both document for generated sources. A harness's JUnit
-- configuration is generated beside the tests, so the generated test
-- directory is also a test resource root, without its Java files.
-- lawspec init prints this and never edits a build file.
-- ref:DEC-adapter-ownership
generatedRootsAdvice :: Maybe FilePath -> Maybe FilePath -> String
generatedRootsAdvice Nothing Nothing = ""
generatedRootsAdvice source tests = intercalate "\n" $
  [ "Maven (pom.xml, in build/plugins):"
  , renderXml False 0 (Element "plugin" [] (Right
      [ text "groupId" "org.codehaus.mojo"
      , text "artifactId" "build-helper-maven-plugin"
      , text "version" buildHelperVersion
      , Element "executions" [] (Right (
          [ execution "lawspec-generated-sources" "generate-sources" "add-source"
              [Element "sources" [] (Right [text "source" ("${project.basedir}/" ++ d)])] | Just d <- [source] ] ++
          concat
            [ [ execution "lawspec-generated-tests" "generate-test-sources" "add-test-source"
                  [Element "sources" [] (Right [text "source" ("${project.basedir}/" ++ d)])]
              , execution "lawspec-generated-test-resources" "generate-test-resources" "add-test-resource"
                  [Element "resources" [] (Right [Element "resource" [] (Right
                    [ text "directory" ("${project.basedir}/" ++ d)
                    , Element "excludes" [] (Right [text "exclude" "**/*.java"]) ])])] ]
            | Just d <- [tests] ])) ]))
  , ""
  , "Gradle (build.gradle.kts):"
  , "sourceSets {" ] ++
  [ "    main { java.srcDir(" ++ show d ++ ") }" | Just d <- [source] ] ++
  concat
    [ [ "    test {"
      , "        java.srcDir(" ++ show d ++ ")"
      , "        resources { srcDir(" ++ show d ++ "); exclude(\"**/*.java\") }"
      , "    }" ]
    | Just d <- [tests] ] ++
  [ "}"
  , ""
  , "Run lawspec generate before the build compiles: the generated directories are empty in a clean checkout." ]
  where
    text name value = Element name [] (Left value)
    execution name phase goal configuration = Element "execution" [] (Right
      [ text "id" name, text "phase" phase
      , Element "goals" [] (Right [text "goal" goal])
      , Element "configuration" [] (Right configuration) ])

mavenProject :: ProjectNames -> Int -> Bool -> Bool -> Bool -> Bool -> Xml
mavenProject names release crypto pekko cluster spring = Element "project"
  [ ("xmlns", "http://maven.apache.org/POM/4.0.0")
  , ("xmlns:xsi", "http://www.w3.org/2001/XMLSchema-instance")
  , ("xsi:schemaLocation", "http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd") ]
  (Right (fields [("modelVersion", "4.0.0"), ("groupId", projectGroup names), ("artifactId", projectPackage names), ("version", "0.1.0")] ++
    [ node "properties" (fields [("maven.compiler.release", show release), ("project.build.sourceEncoding", "UTF-8")])
    , node "dependencies"
        ([ compileDependency "org.bouncycastle" "bcprov-jdk18on" "1.86" | crypto ] ++
        [ compileDependency "org.apache.pekko" "pekko-actor-typed_3" pekkoVersion | pekko ] ++
        [ compileDependency "org.apache.pekko" "pekko-cluster-typed_3" pekkoVersion | cluster ] ++
        [ compileDependency "io.github.seonwkim" "actor-spring-boot-starter" springStarterVersion | spring ] ++
        [ dependency "org.jetbrains" "jetCheck" "0.3.0"
        , dependency "org.junit.jupiter" "junit-jupiter" "5.14.0" ] ++
        -- After JUnit, so Maven's nearest-first choice keeps JUnit 5.14's
        -- own API rather than the 5.12 one the starter's actor-test names.
        [ dependency "io.github.seonwkim" "actor-test" springStarterVersion | spring ])
    , node "build" [node "plugins"
        [ plugin "maven-compiler-plugin" "3.14.1"
        , plugin "maven-surefire-plugin" "3.5.4" ]] ]))
  where
    node name children = Element name [] (Right children)
    fields = map (\(name, text) -> Element name [] (Left text))
    dependency group artifact version =
      node "dependency" (fields [("groupId", group), ("artifactId", artifact), ("version", version), ("scope", "test")])
    -- Bouncy Castle: lawspec.crypto's SHAKE256 and SLH-DSA.
    compileDependency group artifact version =
      node "dependency" (fields [("groupId", group), ("artifactId", artifact), ("version", version)])
    plugin artifact version =
      node "plugin" (fields [("groupId", "org.apache.maven.plugins"), ("artifactId", artifact), ("version", version)])

renderXml :: Bool -> Int -> Xml -> String
renderXml minify depth (Element name attributes body) =
  let indent = if minify then "" else replicate (2 * depth) ' '
      rendered = [key ++ "=\"" ++ escape v ++ "\"" | (key, v) <- attributes]
      open = "<" ++ name ++ (if null rendered then ""
        else if minify then " " ++ unwords rendered
        else "\n" ++ intercalate "\n" (map ((indent ++ "  ") ++) rendered)) ++ ">"
  in case body of
    Left text -> indent ++ open ++ escape text ++ "</" ++ name ++ ">"
    Right children ->
      let inner = map (renderXml minify (depth + 1)) children
      in if minify then open ++ concat inner ++ "</" ++ name ++ ">"
         else indent ++ open ++ "\n" ++ intercalate "\n" inner ++ "\n" ++ indent ++ "</" ++ name ++ ">"
  where
    escape = concatMap (\c -> case c of
      '&' -> "&amp;"; '"' -> "&quot;"; '<' -> "&lt;"; '>' -> "&gt;"; _ -> [c])
