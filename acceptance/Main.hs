-- | Acceptance suites: generate a bundled example for a target in process,
-- install the suite's native adapters, run the target's own test tool, and
-- require every mutant to fail its laws at test time. ref:DEC-acceptance-with-mutants
--
--   lawspec-acceptance <suite> [target...]
--   lawspec-acceptance <suite> --check [target...]   generation only, compare disk
--   lawspec-acceptance <suite> --no-mutants [target...]  correct adapters only
--
-- A suite lives in acceptance/<suite>/:
--   suite.json                     {"specs": ["examples/specs/x.lawspec", ...],
--                                    "vectors": "test/scalar-vectors.json",  (optional)
--                                    "architecture": true,                  (optional)
--                                    "packages": ["examples/packages/p"],   (optional)
--                                    "dependencies": {"p.name": "^1.0.0"}}  (optional)
--                                    "reach": {"unit::law": "reached" | "vacuous"},  (optional)
--                                    "seeds": [1, 2, 3]}                    (optional)
--                                    "adapters": "other-suite"              (optional: use that
--                                                                           suite's <target>/ directories)
--   <target>/files/<path>          adapters replacing generated user-owned stubs
--   <target>/stubs/<path>          the stub an adapter was written against (optional)
--   <target>/mutants/<name>.mutant search/replace edits, one mutant per file
--                                  (a "rejected-at: compile" header line marks
--                                  one the target's compiler must reject)
--   <target>/bindings.json         native bindings, as in lawspec.edn (optional)
--   <target>/native/<path>         application code those bindings call, copied
--                                  as is (bound units have no adapters)
--   recorded/<unit>/<name>         recorded values, copied to every target's
--                                  project as recorded/<unit>/<name> (optional)
--   mutants/<name>.mutant          spec mutants, for every target: edits to a
--                                  spec file, regenerated and run like any
--                                  mutant ("rejected-at: generation" marks one
--                                  the compiler must reject)
--
-- A package directory holds lawspec.edn ({"name", "version",
-- "sources": [directories or files], "dependencies"}); its sources are sent
-- with the request as they would be by the lawspec CLI.
--
-- With stubs, a regenerated stub that differs fails the suite (review the
-- adapter's signature), and the bare stub is itself a mutant that must fail.
-- With architecture, a profile whose width differs from the host must be
-- rejected by native machine-sized adapters (Go, Haskell, Rust).
--
-- LAWSPEC_MACHINE_BITS=32 and LAWSPEC_MINIFY=1 select the profile; output goes
-- to .artifacts/<suite>[32][-compact]/<target>.
--
-- A passing run is recorded in the machine's shared development cache
-- (LAWSPEC_DEV_CACHE, by default ~/.cache/lawspec-dev), keyed by the
-- generated project and everything else its tests read (see Cache). An
-- unchanged project reuses the result without being written or built;
-- LAWSPEC_CACHE=refresh runs everything and records it, and LAWSPEC_CACHE=0
-- neither reads nor records.
--
-- Once a pass is recorded, the project's native build output (target,
-- .build, .stack-work) is removed: the record answers the next run, and
-- across every suite, profile and target those directories are most of a
-- worktree's size. The sources, logs and reports stay. LAWSPEC_KEEP_BUILD=1
-- keeps the build output, for working on one suite.
module Main (main) where

import Control.Exception (finally, try, SomeException)
import Control.Monad (filterM, foldM, forM, forM_, unless, when)
import Data.Aeson
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, sort, stripPrefix)
import Data.Maybe (fromMaybe)
import Data.Time.Clock (addUTCTime)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import qualified Data.Vector as V
import System.Directory
import System.Environment (getArgs, getEnvironment, lookupEnv)
import System.Exit (ExitCode(..), die, exitFailure)
import System.FilePath ((</>), takeDirectory, takeFileName)
import System.IO (BufferMode(LineBuffering), hPutStrLn, hSetBuffering, readFile', stderr, stdout)
import System.Process (CreateProcess(..), proc, readCreateProcessWithExitCode)
import LawSpec.Api (dispatch)
import qualified LawSpec.Testing.Size as TestSize
import qualified LawSpec.Common as Common
import LawSpec.Blake3 (hexOf)
import qualified LawSpec.Core as C
import LawSpec.Core.Vacuity (reachTargets)
import LawSpec.Dependencies (Identity(..), Ref(..), dependencyGraphWithBits, identityOf, nodeIdentity)
import LawSpec.Frontend (compileCore)
import LawSpec.Memo (buildIdentity)
import LawSpec.Model (Source(..), defaultGeneration)
import LawSpec.ActorRuntime (ActorRemote(..), ActorRuntime(..), ActorSettings(ActorSettings))
import LawSpec.Scaffold (PresentationCheck(..), presentationChecks, scaffoldFilesForRelease)
import LawSpec.TargetOptions (defaultJavaRelease)
import LawSpec.ProjectName (ProjectNames, exampleProject)
import LawSpec.Targets (programTargets)
import LawSpec.BuiltinDefaults (adapterPath)
import Toolchain
import Cache

data Generated = Generated { generatedPath :: FilePath, generatedContent :: String, generatedOwnership :: String }

-- | Each expectation is a set of alternatives, one of which the failing
-- output must contain (the diagnostic that exposed the mutant). A mutant
-- rejected at compile time (an end used twice, under Rust's moves) must fail
-- to compile; any other must compile and fail its laws.
data Mutant = Mutant
  { mutantName :: String, mutantExpect :: [[String]], mutantEdits :: [(FilePath, String, String)]
  , mutantAtCompile :: Bool, mutantAtGeneration :: Bool
    -- Targets whose failing output is not held to the expectations, and why:
    -- the mutant must still fail there, and the run says what was left out.
  , mutantUnchecked :: ([String], String) }

main :: IO ()
main = do
  -- Preserve completed stages in CI logs even if a later process is killed.
  hSetBuffering stdout LineBuffering
  args <- getArgs
  (suite, flags, selected) <- case args of
    suite : rest -> pure (suite, filter ("--" `isPrefixOf`) rest, filter (not . ("--" `isPrefixOf`)) rest)
    [] -> die "usage: lawspec-acceptance <suite> [--check | --formatted | --no-mutants] [target...]"
  let check = "--check" `elem` flags
      formattedOnly = "--formatted" `elem` flags
      mutate = "--no-mutants" `notElem` flags
  bits <- maybe 64 read <$> lookupEnv "LAWSPEC_MACHINE_BITS"
  minify <- (== Just "1") <$> lookupEnv "LAWSPEC_MINIFY"
  runtime <- actorRuntime
  remote <- actorRemote
  let settings = ActorSettings runtime remote
  manifest <- BL.readFile ("acceptance" </> suite </> "suite.json")
  specs <- case decode manifest >>= list . field "specs" of
    Just values -> pure [T.unpack s | String s <- values]
    Nothing -> die ("invalid acceptance/" ++ suite ++ "/suite.json")
  sources <- forM specs $ \path -> (,) path <$> readFile path
  vectors <- case field "vectors" <$> decode manifest of
    Just (String path) -> pure . conformance <$> BL.readFile (T.unpack path)
    _ -> pure []
  let architecture = (field "architecture" <$> decode manifest) == Just (Bool True)
  packages <- case decode manifest >>= list . field "packages" of
    Just values -> mapM (loadPackage . T.unpack) [s | String s <- values]
    Nothing -> pure []
  let dependencies = maybe (object []) (field "dependencies") (decode manifest)
      protocol = case field "languageProfile" <$> decode manifest of
        Just profile | profile /= Null -> [("schemaVersion", toJSON (5 :: Int)), ("languageProfile", profile)] ++
          [("verification", verification) | Just verification <- [field "verification" <$> decode manifest], verification /= Null]
        -- Shared suites select their checks explicitly on the ordinary
        -- canonical generation API.
        _ -> [("schemaVersion", toJSON (5 :: Int)), ("languageProfile", String "1.0-rc.2"),
              ("verification", object ["layers" .= (["proof","exhaustive","property","examples","runtime","model"] :: [String])])]
      extra = protocol ++ [("packages", toJSON packages) | not (null packages)] ++
        [("dependencies", dependencies) | dependencies /= Null] ++
        [("actors", object (["runtime" .= name] ++ ["remote" .= ("cluster" :: String) | remote == ClusterRemote]))
        | Just name <- [runtimeName runtime]]
  let targets = if null selected then programTargets else selected
      profile = (if bits == 32 then "32" else "") ++ (if minify then "-compact" else "") ++ maybe "" ('-' :) (runtimeName runtime) ++
        (if remote == ClusterRemote then "-cluster" else "")
  forM_ targets $ \target -> do
    targetBase <- suiteTarget suite target
    let project = ".artifacts" </> (suite ++ profile) </> target
        bindingsFile = targetBase </> "bindings.json"
    -- A target's native bindings, sent as the CLI sends lawspec.edn's.
    hasBindings <- doesFileExist bindingsFile
    bound <- if hasBindings then decode <$> BL.readFile bindingsFile else pure Nothing
    release <- javaRelease
    let native = maybe [] (\b -> [("nativeBindings", b)]) bound ++
          [("release", toJSON r) | target == "java", Just r <- [release]]
    generated <- plan (extra ++ native) (sources ++ vectors) target bits minify
    if check then checkDisk project generated else if formattedOnly then do
      writeProject suite target project (bits == 64 && not minify) minify generated
      unless minify (formatted suite target project generated >>= mapM_ putStrLn)
    else do
      let write = writeProject suite target project (bits == 64 && not minify) minify generated
      mismatch <- if architecture then architectureMismatch target bits else pure False
      if mismatch then write >> expectMismatch target bits project
      else do
        mode <- cacheMode
        scaffolds <- acceptanceScaffolds settings (usesCrypto target generated) minify target
        formatInputs <- maybe [] formatterInputs <$> formatter target
        -- The ownership of each generated file is part of the key with its
        -- bytes: writing the project checks adapters against it.
        -- Whether the target counts reach decides what checkReach checks.
        let labels = [suite, target, profile, show mutate, "reach " ++ show (target `elem` reachTargets)] ++ maybe [] actorRuntimePins (runtimeName runtime) ++
              ["org.apache.pekko:pekko-cluster-typed_3:1.7.1" | remote == ClusterRemote] ++
              [generatedOwnership g ++ ":" ++ generatedPath g | g <- generated]
            suiteKey = do
              suiteInputs <- fmap concat $ forM [targetBase, "acceptance" </> suite </> "mutants"] $ \base ->
                doesDirectoryExist base >>= \exists -> if exists then walk base else pure []
              recordingInputs <- map snd <$> suiteRecordings suite
              let inputs = ("acceptance" </> suite </> "suite.json") : suiteInputs ++ recordingInputs ++ harnessInputs target ++ formatInputs
              key <- runKey target labels (scaffolds ++ [(generatedPath g, generatedContent g) | g <- generated]) inputs
              pure (key, inputs)
        -- The exact key is known before anything is written: the generated
        -- files come from the compiler in process, and the rest are the
        -- suite's own files. A recorded pass for these bytes also passed
        -- every check writing the project makes (an adapter replaces a
        -- generated user-owned file; a recorded stub equals the generated
        -- one), since those checks read nothing else. So a hit neither
        -- writes nor builds the project.
        (early, _) <- suiteKey
        exact <- if mode == Reuse then lookupResult early else pure Nothing
        case exact of
          Just output -> mapM_ (putStrLn . (++ " (cached)")) output
          Nothing -> do
            write
            -- LAWSPEC_UPDATE_STUBS=1 lets writing the project rewrite a
            -- recorded stub, which is one of the key's inputs.
            (key, inputs) <- suiteKey
            semanticScaffolds <- acceptanceScaffolds settings (usesCrypto target generated) False target
            meaning <- forM (semanticIdentities bits sources) $ \hashes ->
              meaningKey target [suite,target,show bits,show mutate] buildIdentity (hashes ++ map snd vectors ++ [show (extra ++ native)]) semanticScaffolds inputs
            -- Semantic execution reuse cannot certify changed presentation.
            -- Always validate the current generated layout before consulting
            -- the meaning cache. Bytes hits already checked these bytes.
            format <- if minify then pure [] else formatted suite target project generated
            recorded <- if mode == Reuse then maybe (pure Nothing) lookupResult meaning else pure Nothing
            output <- case recorded of
              Just previous -> do
                compilePresentation target project generated
                mapM_ (putStrLn . (++ " (cached)")) previous
                pure previous
              Nothing -> do
                let regenerate more edited = planEither (extra ++ native ++ more) (edited ++ vectors) target bits minify
                runSuite suite target project mutate (sources, regenerate, generated)
            when (mode /= Off) $ do
              storeResult key (format ++ output)
              mapM_ (`storeResult` output) meaning
              releaseBuildOutput project

-- | Remove a project's native build output once its pass is recorded. No
-- later step of a run reuses it: each suite, profile and target has its own
-- project, and the Rust toolchain and architecture variants that share one
-- rebuild for another compiler or target anyway. A failing run records
-- nothing and keeps its build for the next attempt.
releaseBuildOutput :: FilePath -> IO ()
releaseBuildOutput project = do
  keep <- (== Just "1") <$> lookupEnv "LAWSPEC_KEEP_BUILD"
  unless keep $ forM_ ["target", ".build", ".stack-work"] (removePathForcibly . (project </>))

-- A semantic execution hit says nothing about whether newly presented
-- source still compiles. Check the current source with its native compiler
-- without running property cases. Dynamic targets receive their ordinary
-- parser/import compilation checks. Formatter validation ran separately.
compilePresentation :: String -> FilePath -> [Generated] -> IO ()
compilePresentation target project generated = do
  tool <- toolchain project target
  let offline = [a | a <- arguments tool, a `elem` ["--offline", "-o", "--no-restore", "--release"]]
      paths suffix = [generatedPath g | g <- generated, suffix `isSuffixOf` generatedPath g]
      checks = presentationChecks target
  when (null checks) (die (target ++ ": semantic execution reuse has no presentation validator"))
  forM_ checks $ \check -> do
    let sources = maybe [] paths (checkSuffix check)
        batches = if checkEach check then map (:[]) sources else [sources]
        selected = if checkCommand check == "swipl" then tool { command = "swipl" } else tool
    forM_ batches $ \source -> do
      (code, output) <- runToolWith (checkEnvironment check) selected (checkArguments check ++ offline ++ source) project
      when (code /= ExitSuccess) $ do
        writeFile (project </> "presentation.log") output
        die (target ++ ": changed generated source does not compile (see " ++ project </> "presentation.log)")

-- | The semantic hashes of every law, declaration and data type the suite's
-- specs define, or Nothing when they do not compile on their own (a suite
-- with packages), which leaves only the bytes key.
semanticIdentities :: Int -> [(FilePath, String)] -> Maybe [String]
semanticIdentities bits sources = case compileCore bits defaultGeneration [Source path content | (path, content) <- sources] of
  Left _ -> Nothing
  Right program ->
    let graph = dependencyGraphWithBits bits (C.programDataDeclarations program) (C.programUnits program)
    in Just ([ hexOf (semanticHash (identityOf graph p)) | u <- C.programUnits program, p <- C.unitProperties u ] ++
             [ hexOf (semanticHash i) | u <- C.programUnits program, d <- C.unitDeclarations u ++ map C.definitionDeclaration (C.unitDefinitions u)
             , Just i <- [nodeIdentity graph (DeclarationNode (C.declarationId d))] ] ++
             [ hexOf (semanticHash i) | d <- C.programDataDeclarations program, Just i <- [nodeIdentity graph (TypeNode (C.dataId d))] ] ++
             [ hexOf (semanticHash (identityOf graph (C.unitMachines u, C.unitSessions u, (C.unitMailboxes u, C.unitSupervisors u), C.unitHarnessSettings u)))
             | u <- C.programUnits program ])


-- | Files outside the project that a run reads: the harness itself and the
-- dependency locks it installs.
harnessInputs :: String -> [FilePath]
harnessInputs target =
  [ "acceptance/Main.hs", "acceptance/Toolchain.hs", "acceptance/Cache.hs", "test/locks/go/go.sum"
  , ".integration" </> target </> "package.json", ".integration" </> target </> "package-lock.json" ] ++
  ["test/locks" </> target </> lock | Just lock <- [beamLock target]] ++
  ["test/locks/" ++ file ++ ".txt" | target == "prolog", file <- ["python","prolog"]]

beamLock :: String -> Maybe FilePath
beamLock target = lookup target [("erlang","rebar.lock"),("elixir","mix.lock"),("gleam","manifest.toml")]

-- | Generation goes through the same JSON boundary that core.wasm exports.
-- | LAWSPEC_JAVA_RELEASE compiles the Java target at another supported
-- release (21), to certify it.
javaRelease :: IO (Maybe Int)
javaRelease = fmap read <$> lookupEnv "LAWSPEC_JAVA_RELEASE"

-- | The suites' fixtures and toolchain steps spell the example project's
-- names (lawspec_example::, example.com/lawspec-example, the BEAM
-- application's build directories), so every run is scaffolded under them.
-- ref:DEC-scaffold-project-name
acceptanceProject :: ProjectNames
acceptanceProject = exampleProject

-- | A run's build files. LAWSPEC_JAVA_RELEASE selects the Java release, and
-- LAWSPEC_JUNIT another JUnit Jupiter release in place of the scaffold's, to
-- certify it before the supported range admits it. Both change the build
-- files, which are part of every cache key.
acceptanceScaffolds :: ActorSettings -> Bool -> Bool -> String -> IO [(FilePath, String)]
acceptanceScaffolds settings crypto minify target = do
  release <- javaRelease
  junit <- lookupEnv "LAWSPEC_JUNIT"
  files <- either die pure (scaffoldFilesForRelease acceptanceProject (if target == "java" then fromMaybe defaultJavaRelease release else defaultJavaRelease) settings crypto minify target)
  pure [ (path, if target == "java" && path == "pom.xml" then maybe content (\version -> T.unpack (T.replace "5.14.0" (T.pack version) (T.pack content))) junit else content)
       | (path, content) <- files ]

plan :: [(K.Key, Value)] -> [(FilePath, String)] -> String -> Int -> Bool -> IO [Generated]
plan extra sources target bits minify =
  either (\message -> die (target ++ ": generation failed: " ++ message)) pure (planEither extra sources target bits minify)

planEither :: [(K.Key, Value)] -> [(FilePath, String)] -> String -> Int -> Bool -> Either String [Generated]
planEither extra sources target bits minify = do
  let request = object $
        [ "method" .= ("planGeneration" :: String), "target" .= target, "machineBits" .= bits, "minify" .= minify
        , "sources" .= [object ["path" .= takeName path, "content" .= content] | (path, content) <- sources] ] ++ extra
      response = fromMaybe Null (decode (dispatch (encode request)))
  case list (field "diagnostics" response) of
    Just [] -> pure ()
    _ -> Left (show (encode (field "diagnostics" response)))
  let files = fromMaybe [] (list (field "files" response))
      -- A law LawSpec generates (from a record's rules, or in a built-in
      -- unit) has no text among the sources. Its statement is its source:
      -- the output must stay proportional to that too.
      written name = any (\(_, content) -> name `isInfixOf` content) sources
      generatedStatements = concat
        [ text statement
        | (law, statement) <- zip (fromMaybe [] (list (field "laws" response)))
                                  (fromMaybe [] (list (field "expansions" response)))
        , not (written (text (field "name" law))) ]
      budget = TestSize.testSizeBudget
        (Source "generated laws" generatedStatements : [Source path content | (path,content) <- sources])
        (length (fromMaybe [] (list (field "tests" response))))
        (TestSize.quantifiedFields response)
  mapM_ (\file -> TestSize.checkTestSize budget (Common.Artifact
    (text (field "path" file)) (text (field "content" file))
    (text (field "ownership" file)) (text (field "placement" file)))) files
  pure [ Generated (text (field "path" f)) (text (field "content" f)) (text (field "ownership" f))
       | f <- fromMaybe [] (list (field "files" response)) ]
  where takeName = reverse . takeWhile (/= '/') . reverse

-- | A package as the lawspec CLI sends it: its manifest with the sources read.
loadPackage :: FilePath -> IO Value
loadPackage directory = do
  (status, text, errors) <- readCreateProcessWithExitCode
    (proc "node" ["--input-type=module", "-e", "import {readManifest} from './npm/component.mjs'; console.log(JSON.stringify(await readManifest(process.argv[1])));", directory </> "lawspec.edn"]) ""
  unless (status == ExitSuccess) (die errors)
  manifest <- maybe (die ("invalid " ++ directory ++ "/lawspec.edn")) pure (decode (BLC.pack text))
  let value = case manifest of
        Object fields | Just (Object identity) <- KM.lookup "package" fields -> Object (KM.union identity (KM.delete "package" fields))
        _ -> manifest
  let roots = [T.unpack s | String s <- fromMaybe [] (list (field "sources" value))]
  files <- concat <$> mapM (lawspecFiles . (directory </>)) roots
  sources <- forM (sort files) $ \path -> do
    content <- readFile path
    pure (object ["path" .= path, "content" .= content])
  case value of
    Object o -> pure (Object (KM.insert "sources" (toJSON sources) o))
    _ -> die ("invalid " ++ directory ++ "/lawspec.edn")
  where
    lawspecFiles path = do
      isDirectory <- doesDirectoryExist path
      if isDirectory
        then do
          entries <- sort <$> listDirectory path
          concat <$> mapM (lawspecFiles . (path </>)) entries
        else pure [path | ".lawspec" `isSuffixOf` path]

-- The crypto libraries only for programs that import lawspec.crypto or
-- lawspec.network (or, in Haskell and Rust, lawspec.randomness, whose secure
-- generator comes from them), as lawspec init and the setup advice say.
usesCrypto :: String -> [Generated] -> Bool
usesCrypto target | target `elem` ["erlang", "elixir", "gleam"] =
  any ((== "priv/lawspec_crypto_native.c") . generatedPath)
usesCrypto target = any (\g -> generatedPath g == adapterPath target "lawspec.crypto"
  || (target `elem` ["haskell", "rust"] && generatedPath g == adapterPath target "lawspec.randomness")
  || any (`isInfixOf` generatedPath g) ["lawspec_network.", "LawSpecNetwork.", "src/lawspec/network.rs"])

-- | LAWSPEC_ACTORS=pekko (or spring) runs a suite's JVM targets with that
-- actor runtime, as lawspec.edn's :actors {:runtime :pekko} would; the
-- default is LawSpec's own runtime. ref:DEC-pekko-runtime
actorRuntime :: IO ActorRuntime
actorRuntime = lookupEnv "LAWSPEC_ACTORS" >>= \choice -> case choice of
  Nothing -> pure LawSpecActors
  Just "" -> pure LawSpecActors
  Just "lawspec" -> pure LawSpecActors
  Just "pekko" -> pure PekkoActors
  Just "spring" -> pure SpringActors
  Just other -> die ("LAWSPEC_ACTORS must be lawspec, pekko or spring, not " ++ other)

-- | LAWSPEC_REMOTE=cluster serves the JVM targets' actors over Pekko Cluster,
-- as lawspec.edn's :actors {:remote :cluster} would, with LAWSPEC_ACTORS=pekko
-- or spring. A target's adapters then come from files-cluster where it has
-- them (its nodes are cluster members), and from files otherwise.
-- ref:DEC-pekko-cluster-remote
actorRemote :: IO ActorRemote
actorRemote = lookupEnv "LAWSPEC_REMOTE" >>= \choice -> case choice of
  Nothing -> pure LawSpecRemote
  Just "" -> pure LawSpecRemote
  Just "cluster" -> pure ClusterRemote
  Just other -> die ("LAWSPEC_REMOTE must be cluster, not " ++ other)

runtimeName :: ActorRuntime -> Maybe String
runtimeName runtime = case runtime of
  LawSpecActors -> Nothing
  PekkoActors -> Just "pekko"
  SpringActors -> Just "spring"

writeProject :: String -> String -> FilePath -> Bool -> Bool -> [Generated] -> IO ()
writeProject suite target project defaultProfile minify generated = do
  runtime <- actorRuntime
  remote <- actorRemote
  createDirectoryIfMissing True project
  -- Kept values from an earlier run of this project are not this run's.
  removePathForcibly (project </> "found")
  forM_ ["src", "lib", "java", "test", "test-support", "tests", "example", "dist", "lawspec", "priv", "lawspec_crypto_build.escript"] $ \folder -> removePathForcibly (project </> folder)
  -- Clojure's Java model and reports must describe this generated project.
  -- Removed or renamed units must not survive as classes or old test suites.
  when (target == "clojure") (removePathForcibly (project </> "target"))
  -- Gradle trusts its recorded task history. A history written while its
  -- filesystem observations were stale reports classes compiled from a mutant
  -- as up to date for the restored sources, so a fresh run discards the
  -- project's classes and history. Downloaded dependencies live outside it.
  -- ref:DEC-s1j-shared-failures
  mode <- cacheMode
  when (mode == Refresh && target `elem` ["kotlin", "groovy"]) $
    forM_ ["build", ".gradle", ".kotlin"] $ \folder -> removePathForcibly (project </> folder)
  -- Gleam retains foreign Erlang modules in its compiled application after
  -- their source files move or disappear. Clear compiled applications, while
  -- retaining downloaded packages and path-dependency config fingerprints.
  -- Deleting those fingerprints forces Hex resolution despite a valid lock.
  when (target == "gleam") $ forM_ ["dev", "prod", "lsp", "erlang-shipment"] $ \mode ->
    removePathForcibly (project </> "build" </> mode)
  scaffolds <- acceptanceScaffolds (ActorSettings runtime remote) (usesCrypto target generated) minify target
  forM_ scaffolds $ \(path, content) -> writeAt (project </> path) content
  forM_ generated $ \g -> writeAt (project </> generatedPath g) (generatedContent g)
  adapters <- suiteFiles suite target
  -- An adapter may only replace a generated user-owned file, so a renamed or
  -- removed stub cannot leave a stale adapter unnoticed.
  forM_ adapters $ \(relative, source) -> do
    unless (relative `elem` [generatedPath g | g <- generated, generatedOwnership g == "user"])
      (die (target ++ ": adapter " ++ relative ++ " does not replace a generated user-owned file"))
    readFile source >>= writeAt (project </> relative)
  natives <- suiteDirectory suite target "native"
  forM_ natives $ \(relative, source) -> readFile source >>= writeAt (project </> relative)
  -- Recorded values are spec data, the same for every target.
  removePathForcibly (project </> "recorded")
  recordings <- suiteRecordings suite
  forM_ recordings $ \(relative, source) -> readFile' source >>= writeAt (project </> relative)
  -- Stubs depend on the profile, so they are compared in the default one.
  targetBase <- suiteTarget suite target
  when defaultProfile $ forM_ adapters $ \(relative, _) -> do
    let recorded = targetBase </> "stubs" </> relative
    exists <- doesFileExist recorded
    when exists $ do
      expected <- readFile' recorded
      -- LAWSPEC_UPDATE_STUBS=1 records the new stub, once its adapter is reviewed.
      update <- (== Just "1") <$> lookupEnv "LAWSPEC_UPDATE_STUBS"
      case lookup relative [(generatedPath g, generatedContent g) | g <- generated] of
        Just current | current /= expected && update -> writeFile recorded current
        _ -> unless (Just expected == lookup relative [(generatedPath g, generatedContent g) | g <- generated])
          (die (target ++ ": the generated stub for " ++ relative ++ " changed; review the adapter and update " ++ recorded))
  root <- getCurrentDirectory
  when (target `elem` ["javascript", "typescript"]) $ do
    let link = project </> "node_modules"
    exists <- doesPathExist link
    unless exists (createDirectoryLink (root </> ".integration" </> target </> "node_modules") link)
  when (target == "go") (copyFile "test/locks/go/go.sum" (project </> "go.sum"))
  forM_ (beamLock target) $ \lock -> copyFile ("test/locks" </> target </> lock) (project </> lock)
  when (target == "gleam") $ do
    -- Reuse the bootstrap's fingerprint only for the identical local package
    -- configuration. A changed dependency graph still resolves normally.
    let bootstrap = root </> ".integration/gleam"
        config = "test-support/gleam.toml"
        fingerprint = "build/packages/lawspec_test_support.config_fingerprint"
    ready <- (&&) <$> doesFileExist (bootstrap </> config) <*> doesFileExist (bootstrap </> fingerprint)
    when ready $ do
      same <- (==) <$> readFile' (bootstrap </> config) <*> readFile' (project </> config)
      when same $ do
        createDirectoryIfMissing True (project </> "build/packages")
        copyFile (bootstrap </> fingerprint) (project </> fingerprint)
        -- Force Gleam to compare the actual hash, even if bootstrap's config
        -- was edited since its last build; a recent copy is not validation.
        changed <- getModificationTime (project </> config)
        setModificationTime (project </> fingerprint) (addUTCTime (-1) changed)
  when (target == "elixir") $ do
    let link = project </> "deps"
    exists <- doesPathExist link
    unless exists (createDirectoryLink (root </> ".integration/elixir/deps") link)

-- A suite's recorded values: acceptance/<suite>/recorded/<unit>/<name>, as
-- recorded/<unit>/<name> in each project.
suiteRecordings :: String -> IO [(FilePath, FilePath)]
suiteRecordings suite = do
  let base = "acceptance" </> suite </> "recorded"
  exists <- doesDirectoryExist base
  files <- if exists then walk base else pure []
  pure [("recorded" </> drop (length base + 1) file, file) | file <- files]

-- | The lines printed for a passing run.
runSuite :: String -> String -> FilePath -> Bool -> ([(FilePath, String)], [(K.Key, Value)] -> [(FilePath, String)] -> Either String [Generated], [Generated]) -> IO [String]
runSuite suite target project mutate (sources, regenerate, generated) = do
  tool <- toolchain project target
  (code, output) <- runTool tool (arguments tool) project
  writeFile (project </> "correct.log") output
  when (code /= ExitSuccess) $ do
    hPutStrLn stderr (target ++ ": correct adapters failed (see " ++ project </> "correct.log)")
    exitFailure
  let passed = target ++ ": " ++ suite ++ " passes"
  putStrLn passed
  -- A suite with "schedule": true checks how the harness ran it.
  manifest <- BL.readFile ("acceptance" </> suite </> "suite.json")
  scheduled' <- if (field "schedule" <$> decode manifest) == Just (Bool True) then pure <$> checkSchedule target tool project else pure []
  -- A suite with "reach" checks what each guarded law's generated cases reached.
  reached <- case field "reach" <$> decode manifest of
    Just (Object expected) -> checkReach target tool project [(K.toString law, text outcome) | (law, outcome) <- KM.toList expected]
    _ -> pure []
  -- A suite with "seeds" passes again under each of them: what a generator
  -- plans for one seed says little about the next.
  swept <- case list . field "seeds" =<< decode manifest of
    Just seeds@(_ : _) -> pure <$> checkSeeds suite target tool project [round n :: Integer | Number n <- seeds]
    _ -> pure []
  -- A suite with "kept" checks the kept-values store (checkKept).
  keptLines <- if (field "kept" <$> decode manifest) == Just (Bool True)
    then pure <$> checkKept suite target tool project sources (regenerate [("generation", object ["keptValues" .= (0 :: Int)])]) generated
    else pure []
  -- A suite with "keptFailing" checks a kept case that fails its law.
  keptFailingLines <- if (field "keptFailing" <$> decode manifest) == Just (Bool True)
    then pure <$> checkKeptFailing suite target tool project
    else pure []
  let scheduled = scheduled' ++ reached ++ swept ++ keptLines ++ keptFailingLines
  mutants <- if mutate then suiteMutants suite target else pure []
  stubs <- if mutate then suiteStubs suite target else pure []
  -- Mutants edit adapters, or the native code a bound unit calls.
  adapters <- (++) <$> suiteFiles suite target <*> suiteDirectory suite target "native"
  let restore = forM_ adapters $ \(relative, source) -> readFile source >>= writeAt (project </> relative)
  rejected <- flip finally restore $ forM (stubs ++ mutants) $ \mutant -> do
    restore
    forM_ (mutantEdits mutant) $ \(relative, search, replacement) -> do
      unless (relative `elem` map fst adapters)
        (die (target ++ ": mutant " ++ mutantName mutant ++ " must edit an adapter, not " ++ relative))
      original <- readFile' (project </> relative)
      case if search == "*" then Just replacement else replaceOnce search replacement original of
        Just changed -> writeAt (project </> relative) changed
        Nothing -> die (target ++ ": mutant " ++ mutantName mutant ++ " does not match " ++ relative)
    (mutantCode, mutantOutput) <- runTool tool (mutantArguments target (arguments tool)) project
    writeFile (project </> ("mutant-" ++ mutantName mutant ++ ".log")) mutantOutput
    when (mutantCode == ExitSuccess) (die (target ++ ": mutant " ++ mutantName mutant ++ " escaped detection"))
    when (compileFailure mutantOutput /= mutantAtCompile mutant)
      (die (target ++ ": mutant " ++ mutantName mutant ++
        (if mutantAtCompile mutant then " compiled" else " failed to compile") ++ " (see log)"))
    let unchecked = target `elem` fst (mutantUnchecked mutant)
    unless unchecked $ forM_ (mutantExpect mutant) $ \alternatives ->
      unless (expectationMet mutantOutput alternatives)
        (die (target ++ ": mutant " ++ mutantName mutant ++ " failed without " ++ show alternatives))
    let line = rejectedLine target mutant
    putStrLn line
    pure line
  -- Spec mutants edit a spec, so the project is regenerated for each.
  specMutants <- if mutate then suiteMutantsIn ("acceptance" </> suite </> "mutants") else pure []
  let compilerOwned gs = [g | g <- gs, generatedOwnership g /= "user"]
      writeGenerated gs = forM_ (compilerOwned gs) $ \g -> writeAt (project </> generatedPath g) (generatedContent g)
  specRejected <- flip finally (writeGenerated generated) $ forM specMutants $ \mutant -> do
    edited <- forM sources $ \(path, content) -> do
      let edits = [(search, replacement) | (relative, search, replacement) <- mutantEdits mutant, relative == path]
      changed <- foldM (\text (search, replacement) -> maybe
        (die (target ++ ": spec mutant " ++ mutantName mutant ++ " does not match " ++ path)) pure
        (replaceOnce search replacement text)) content edits
      pure (path, changed)
    forM_ (mutantEdits mutant) $ \(relative, _, _) -> unless (relative `elem` map fst sources)
      (die (target ++ ": spec mutant " ++ mutantName mutant ++ " must edit a spec of the suite, not " ++ relative))
    output <- case regenerate [] edited of
      Left diagnostics -> do
        unless (mutantAtGeneration mutant)
          (die (target ++ ": spec mutant " ++ mutantName mutant ++ " was rejected by the compiler: " ++ diagnostics))
        pure diagnostics
      Right regenerated -> do
        when (mutantAtGeneration mutant)
          (die (target ++ ": spec mutant " ++ mutantName mutant ++ " compiled"))
        writeGenerated regenerated
        (mutantCode, mutantOutput) <- runTool tool (mutantArguments target (arguments tool)) project
        writeFile (project </> ("mutant-" ++ mutantName mutant ++ ".log")) mutantOutput
        when (mutantCode == ExitSuccess) (die (target ++ ": spec mutant " ++ mutantName mutant ++ " escaped detection"))
        writeGenerated generated
        pure mutantOutput
    let unchecked = target `elem` fst (mutantUnchecked mutant)
    unless unchecked $ forM_ (mutantExpect mutant) $ \alternatives ->
      unless (expectationMet output alternatives)
        (die (target ++ ": spec mutant " ++ mutantName mutant ++ " failed without " ++ show alternatives))
    let line = rejectedLine target mutant
    putStrLn line
    pure line
  pure (passed : scheduled ++ rejected ++ specRejected)

-- | A rejected mutant's line; where its output was not held to the
-- expectations, the line says so and why.
rejectedLine :: String -> Mutant -> String
rejectedLine target mutant
  | target `elem` fst (mutantUnchecked mutant) =
      target ++ ": rejected " ++ mutantName mutant ++ " (output not checked: " ++ snd (mutantUnchecked mutant) ++ ")"
  | otherwise = target ++ ": rejected " ++ mutantName mutant

-- | The formatted step: every generated source, the stubs adapters replace
-- included, must be unchanged by the target's canonical formatter. The
-- compact profile is exempt; it is not laid out for reading. So is a file
-- that acceptance/<suite>/<target>/unformatted.txt lists, one path and the
-- reason (the formatter's upstream issue) per line, which the step reports.
formatted :: String -> String -> FilePath -> [Generated] -> IO [String]
formatted suite target project generated = formatter target >>= \case
  Nothing -> pure []
  Just f -> do
    targetBase <- suiteTarget suite target
    let exemptions = targetBase </> "unformatted.txt"
    listed <- doesFileExist exemptions >>= \exists -> if exists then lines <$> readFile' exemptions else pure []
    let exempt = [(path, dropWhile (== ' ') reason) | entry <- listed, (path, reason) <- [break (== ' ') entry], not (null path)]
        staging = project </> ".lawspec-formatted"
        sources = [g | g <- generated, any (`isSuffixOf` generatedPath g) (formatterExtensions f), generatedPath g `notElem` map fst exempt]
        notes = [target ++ ": not formatted: " ++ path ++ " (" ++ reason ++ ")" | (path, reason) <- exempt]
    removePathForcibly staging
    forM_ sources $ \g -> writeAt (staging </> generatedPath g) (generatedContent g)
    (code, out, err) <- readCreateProcessWithExitCode (proc (formatterCommand f) (formatterArguments f staging)) ""
    removePathForcibly staging
    when (code /= ExitSuccess) $ do
      writeFile (project </> "formatted.log") (out ++ err)
      hPutStrLn stderr (take 6000 (out ++ err))
      die (target ++ ": generated code differs from " ++ formatterName f ++ " (see " ++ project </> "formatted.log)")
    let line = target ++ ": formatted (" ++ formatterName f ++ ")"
    mapM_ putStrLn (notes ++ [line])
    pure (notes ++ [line])

-- | Regenerate without running anything and compare with the files on disk.
checkDisk :: FilePath -> [Generated] -> IO ()
checkDisk project generated = do
  -- User-owned files hold adapters, so only compiler-owned output is compared.
  stale <- filterM (\g -> do
    let path = project </> generatedPath g
    exists <- doesFileExist path
    if exists then (/= generatedContent g) <$> readFile' path else pure True)
    [g | g <- generated, generatedOwnership g /= "user"]
  unless (null stale) (die ("stale generated files: " ++ unwords (map generatedPath stale)))
  putStrLn (project ++ ": generated files match")

-- | The correct project run again with each of the suite's seeds
-- (LAWSPEC_SEED), which every program target's generated tests read.
checkSeeds :: String -> String -> Toolchain -> FilePath -> [Integer] -> IO String
checkSeeds suite target tool project seeds = do
  -- Gradle would skip a test task whose inputs did not change.
  let rerun = ["--rerun" | target `elem` ["kotlin", "groovy"]]
  forM_ seeds $ \seed -> do
    (code, output) <- runToolWith [("LAWSPEC_SEED", show seed)] tool (arguments tool ++ rerun) project
    let logFile = project </> ("seed-" ++ show seed ++ ".log")
    writeFile logFile output
    unless (code == ExitSuccess) (die (target ++ ": " ++ suite ++ " fails with seed " ++ show seed ++ " (see " ++ logFile ++ ")"))
  let line = target ++ ": " ++ suite ++ " passes with seeds " ++ intercalate ", " (map show seeds)
  putStrLn line
  pure line

-- | A kept case that fails its law (docs/reference/cli.md, "Kept values"). The
-- suite's law fails on exactly one value of its restricted type, 123456786,
-- which is 00 (the constructor) then the zigzag LEB128 integer a4b4de75. A
-- run records a value; the store then holds the failing value as an earlier
-- run might have kept it; the next run must fail, and the store must show the
-- case counted as used (not dropped, since it meets the restriction).
checkKeptFailing :: String -> String -> Toolchain -> FilePath -> IO String
checkKeptFailing suite target tool project = do
  root <- getCurrentDirectory
  let found = root </> project </> "found"
      rerun = ["--rerun" | target `elem` ["kotlin", "groovy"]]
      fail' what = die (target ++ ": " ++ suite ++ ": kept failing case: " ++ what ++ " (see " ++ project </> "kept.log)")
      failing = "00a4b4de75"
      run = do
        (code, output) <- runToolWith [("LAWSPEC_FOUND", found)] tool (arguments tool ++ rerun) project
        appendFile (project </> "kept.log") output
        pure code
      stored = do
        exists <- doesDirectoryExist found
        names <- if exists then sort . filter (".json" `isSuffixOf`) <$> listDirectory found else pure []
        forM names $ \name -> do
          content <- decode <$> BL.readFile (found </> name)
          pure (name, [ (map text (fromMaybe [] (list (field "inputs" entry))), case field "used" entry of Number n -> round n :: Int; _ -> 0)
                      | Just row <- [content], entry <- fromMaybe [] (list (field "values" row)) ])
  removePathForcibly found
  writeFile (project </> "kept.log") ""
  flip finally (removePathForcibly found) $ do
    first <- run
    unless (first == ExitSuccess) (fail' "the first run failed")
    recorded <- stored
    name <- case recorded of
      [(one, _ : _)] -> pure one
      _ -> fail' ("the first run recorded " ++ show recorded)
    writeFile (found </> name) $ BLC.unpack $ encode $ object
      ["key" .= takeWhile (/= '.') name, "values" .= [object ["inputs" .= [failing], "used" .= (0 :: Int)]]]
    second <- run
    when (second == ExitSuccess) (fail' "the run passed although a kept case fails the law")
    after <- stored
    let counted = [used | (_, entries) <- after, (inputs, used) <- entries, inputs == [failing]]
    case counted of
      [] -> fail' ("the failing case left the store instead of being counted: " ++ show after)
      used : _ -> unless (used >= 1) (fail' "the failing case was not counted as used")
    let line = target ++ ": " ++ suite ++ ": a kept case that fails its law fails the run and counts as used"
    putStrLn line
    pure line

-- | The kept-values store (docs/reference/cli.md, "Kept values"), checked
-- through LAWSPEC_FOUND. The suite's one restricted input is an `Even`
-- wrapper over Integer, so a value's wire encoding is known: the constructor
-- position 0, then the zigzag LEB128 integer (3 is 06, 4 is 08).
--   a  a run records a value;
--   b  a second run reads it and runs the law on it (its use count rises);
--   c  a stored value that no longer meets the restriction (3) is dropped,
--      and one that does (4) is used;
--   d  the cap holds: more than the default 16 stored values leave 16 at most;
--   e  with `:kept-values 0` the project records nothing and reads nothing;
--   f  without LAWSPEC_FOUND the store is found beside the nearest lawspec.edn.
checkKept :: String -> String -> Toolchain -> FilePath -> [(FilePath, String)]
  -> ([(FilePath, String)] -> Either String [Generated]) -> [Generated] -> IO String
checkKept suite target tool project sources regenerateZero generated = do
  root <- getCurrentDirectory
  let found = root </> project </> "found"
      rerun = ["--rerun" | target `elem` ["kotlin", "groovy"]]
      fail' what = die (target ++ ": " ++ suite ++ ": kept values: " ++ what ++ " (see " ++ project </> "kept.log)")
      run = do
        (code, output) <- runToolWith [("LAWSPEC_FOUND", found)] tool (arguments tool ++ rerun) project
        appendFile (project </> "kept.log") output
        unless (code == ExitSuccess) (fail' "the run failed")
      -- Each stored file as (name, [(inputs, used)]).
      stored = do
        exists <- doesDirectoryExist found
        names <- if exists then sort . filter (".json" `isSuffixOf`) <$> listDirectory found else pure []
        forM names $ \name -> do
          content <- decode <$> BL.readFile (found </> name)
          pure (name, [ (map text (fromMaybe [] (list (field "inputs" entry))), case field "used" entry of Number n -> round n :: Int; _ -> 0)
                      | Just row <- [content], entry <- fromMaybe [] (list (field "values" row)) ])
      uses files = sum [used | (_, entries) <- files, (_, used) <- entries]
      write :: FilePath -> [[String]] -> IO ()
      write name entries = writeFile (found </> name) $ BLC.unpack $ encode $ object
        ["key" .= takeWhile (/= '.') name, "values" .= [object ["inputs" .= inputs, "used" .= (0 :: Int)] | inputs <- entries]]
      hexByte :: Int -> String
      hexByte n = let digit d = "0123456789abcdef" !! d in [digit (n `div` 16), digit (n `mod` 16)]
  removePathForcibly found
  writeFile (project </> "kept.log") ""
  run
  recorded <- stored
  unless (length recorded == 1 && not (null (snd (head recorded)))) (fail' ("the first run recorded " ++ show recorded))
  run
  again <- stored
  unless (uses again > uses recorded) (fail' ("the second run did not use the value it found: " ++ show again))
  let name = fst (head recorded)
  -- A stored 3 is odd: dropped. A stored 4 is even: used.
  write name [["0006"], ["0008"]]
  run
  checked <- stored
  let entries = concatMap snd checked
  when (any ((== ["0006"]) . fst) entries) (fail' "a value that fails the restriction was not dropped")
  unless (any (\(inputs, used) -> inputs == ["0008"] && used >= 1) entries) (fail' ("a value that meets the restriction was not used: " ++ show checked))
  -- Twenty values, the cap is sixteen.
  write name [["00" ++ hexByte (2 * k)] | k <- [0 .. 19 :: Int]]
  run
  capped <- stored
  let count = sum [length entries' | (_, entries') <- capped]
  unless (count > 0 && count <= 16) (fail' ("the cap did not hold: " ++ show count ++ " values kept"))
  -- f  without LAWSPEC_FOUND, the store is .lawspec/found beside the nearest
  --    lawspec.edn above the working directory.
  removePathForcibly found
  removePathForcibly (project </> ".lawspec")
  writeFile (project </> "lawspec.edn") "{}\n"
  flip finally (removeFile (project </> "lawspec.edn") >> removePathForcibly (project </> ".lawspec")) $ do
    (code, output) <- runToolWith [("LAWSPEC_FOUND", "")] tool (arguments tool ++ rerun) project
    appendFile (project </> "kept.log") output
    unless (code == ExitSuccess) (fail' "the run without LAWSPEC_FOUND failed")
    beside <- doesDirectoryExist (project </> ".lawspec" </> "found")
    names <- if beside then filter (".json" `isSuffixOf`) <$> listDirectory (project </> ".lawspec" </> "found") else pure []
    when (null names) (fail' "without LAWSPEC_FOUND nothing was recorded beside lawspec.edn")
  -- Kept values off: regenerate the project, and nothing is read or written.
  zero <- either (\message -> die (target ++ ": " ++ suite ++ ": regenerating without kept values: " ++ message)) pure (regenerateZero sources)
  let compilerOwned gs = [g | g <- gs, generatedOwnership g /= "user"]
      writeGenerated gs = forM_ (compilerOwned gs) $ \g -> writeAt (project </> generatedPath g) (generatedContent g)
  flip finally (writeGenerated generated) $ do
    writeGenerated zero
    removePathForcibly found
    run
    off <- stored
    unless (null off) (fail' ("a project with kept-values 0 recorded " ++ show off))
  let line = target ++ ": " ++ suite ++ ": kept values are recorded, used, dropped when stale and capped at 16, and off with kept-values 0"
  putStrLn line
  pure line

-- The scheduling checks: the adapters note when each call starts and ends
-- (LAWSPEC_SCHEDULE_LOG). `order random` must follow the run's seed (the
-- same seed, the same order; another seed, another order) in the unit that
-- calls pause (arguments below 100), and the `parallel` unit's naps (from
-- 100) must overlap.
checkSchedule :: String -> Toolchain -> FilePath -> IO String
checkSchedule target tool project = do
  root <- getCurrentDirectory
  let logFile = root </> project </> "schedule.log"
      runWith seed = do
        removePathForcibly logFile
        -- Gradle would skip a test task whose inputs did not change.
        let rerun = ["--rerun" | target `elem` ["kotlin", "groovy"]]
        (code, output) <- runToolWith [("LAWSPEC_SEED", show seed), ("LAWSPEC_SCHEDULE_LOG", logFile)] tool (arguments tool ++ rerun) project
        writeFile (project </> ("schedule-" ++ show seed ++ ".log")) output
        unless (code == ExitSuccess) (die (target ++ ": the run with seed " ++ show seed ++ " failed (see " ++ project </> "schedule-" ++ show seed ++ ".log)"))
        content <- readFile' logFile
        pure [(event, read n :: Int, read t :: Double) | [event, n, t] <- map words (lines content)]
      order events = nub [n | ("start", n, _) <- events, n < 100]
      naps events = [(n, start, end) | ("start", n, start) <- events, n >= 100, ("end", m, end) <- events, m == n]
      overlapping events = or [s1 < e2 && s2 < e1 | (n1, s1, e1) <- naps events, (n2, s2, e2) <- naps events, n1 /= n2]
  first <- runWith (11 :: Int)
  again <- runWith 11
  unless (length (order first) == 6)
    (die (target ++ ": order random: expected six pauses, found " ++ show (order first)))
  unless (order first == order again)
    (die (target ++ ": order random with seed 11 ran " ++ show (order first) ++ ", then " ++ show (order again)))
  let differing [] = pure Nothing
      differing (seed : rest) = do
        events <- runWith seed
        if order events /= order first then pure (Just (seed, order events)) else differing rest
  other <- differing [12 .. 16 :: Int]
  case other of
    Nothing -> die (target ++ ": order random gave " ++ show (order first) ++ " for seeds 11 to 16")
    Just _ -> pure ()
  unless (overlapping first && overlapping again)
    (die (target ++ ": parallel: the naps did not overlap: " ++ show (naps first)))
  let line = target ++ ": order random follows the seed " ++ show (order first) ++ "; parallel laws overlap"
  putStrLn line
  pure line

-- | Run the correct project with LAWSPEC_STATS set and read the reach counts
-- its guarded laws wrote, as lawspec test does: a law is "reached" when some
-- generated case satisfied every guard, and "vacuous" when cases ran and none
-- did. A target that does not count reach says so and checks nothing; it
-- never passes as measured. ref:DEC-vacuous-outcome
checkReach :: String -> Toolchain -> FilePath -> [(String, String)] -> IO [String]
checkReach target tool project expected
  | target `notElem` reachTargets = do
      let line = target ++ ": reach unknown (this target does not count reached consequences)"
      putStrLn line
      pure [line]
  | otherwise = do
      root <- getCurrentDirectory
      let statistics = root </> project </> "reach-statistics"
          -- Gradle and go test reuse a passing run's results, which would
          -- write no counts.
          rerun = ["--rerun" | target `elem` ["kotlin", "groovy"]] ++ ["-count=1" | target == "go"]
      removePathForcibly statistics
      (code, output) <- runToolWith [("LAWSPEC_STATS", statistics)] tool (arguments tool ++ rerun) project
      writeFile (project </> "reach.log") output
      unless (code == ExitSuccess) (die (target ++ ": the run counting reach failed (see " ++ project </> "reach.log)"))
      exists <- doesDirectoryExist statistics
      names <- if exists then filter ("reach_" `isPrefixOf`) <$> listDirectory statistics else pure []
      rows <- fmap concat $ forM names $ \name -> do
        content <- decode <$> BL.readFile (statistics </> name)
        pure [ (text (field "law" row), [(count "evaluated" site, count "held" site) | site <- sites])
             | Just row <- [content], Just sites <- [list (field "reach" row)] ]
      forM expected $ \(law, outcome) -> do
        let counted = [sites | (name, sites) <- rows, name == law]
            width = maximum (0 : map length counted)
            total index = (sum [fst (sites !! index) | sites <- counted, index < length sites],
                           sum [snd (sites !! index) | sites <- counted, index < length sites])
            sites = map total [0 .. width - 1]
            cases = if null sites then 0 else fst (head sites)
            reachedCases = if null sites then 0 else minimum (map snd sites)
            line = target ++ ": " ++ law ++ ": " ++ show reachedCases ++ " of " ++ show cases ++ " generated cases reached the consequence" ++
              (if outcome == "vacuous" then " (vacuous)" else "")
        when (null counted) (die (target ++ ": no reach counts for " ++ law ++ " (found " ++ show (map fst rows) ++ ")"))
        case outcome of
          "reached" -> unless (reachedCases > 0) (die (target ++ ": " ++ law ++ " should reach its consequence: " ++ show reachedCases ++ " of " ++ show cases))
          "vacuous" -> unless (cases > 0 && reachedCases == 0) (die (target ++ ": " ++ law ++ " should be vacuous: " ++ show reachedCases ++ " of " ++ show cases))
          _ -> die ("acceptance: reach expects \"reached\" or \"vacuous\", not " ++ show outcome)
        -- The counts vary with the seed; the recorded line is the verdict.
        putStrLn line
        pure (target ++ ": " ++ law ++ ": " ++ outcome)
  where
    count name site = case field name site of
      Number n -> truncate n :: Integer
      _ -> 0

runTool :: Toolchain -> [String] -> FilePath -> IO (ExitCode, String)
runTool = runToolWith []

runToolWith :: [(String, String)] -> Toolchain -> [String] -> FilePath -> IO (ExitCode, String)
runToolWith extra tool args project = do
  prepare tool
  environment <- getEnvironment
  -- Test runners such as Go execute from a package directory. The harness
  -- knows the project root, so a package named recorded must not shadow the
  -- suite's recordings when the runtime searches parent directories.
  recordings <- makeAbsolute (project </> "recorded")
  -- Every run keeps its kept values in the project, not in the repository
  -- above it; an empty value leaves the variable unset for the runtime.
  found <- makeAbsolute (project </> "found")
  let overrides = extra ++ [("LAWSPEC_FOUND", found) | "LAWSPEC_FOUND" `notElem` map fst extra] ++ [("LAWSPEC_CASE", "") | "LAWSPEC_CASE" `notElem` map fst extra] ++ [("LAWSPEC_RECORDED", recordings) | "LAWSPEC_RECORDED" `notElem` map fst extra]
        ++ [setting | setting <- buildSettings tool, fst setting `notElem` map fst extra]
      settings = Just (overrides ++ [kv | kv@(k, _) <- environment, k `notElem` map fst overrides])
  (code, out, err) <- readCreateProcessWithExitCode (proc (command tool) args) { cwd = Just project, env = settings } ""
  -- Capture compiler-owned state before a caller restores a mutant or
  -- regenerates the project. The original exit status stays authoritative.
  when (code /= ExitSuccess && takeFileName (command tool) `elem` ["scala","scala-cli"] && compileFailure (out ++ err)) $ do
    let context = object ["root" .= project, "command" .= command tool, "args" .= args,
                          "output" .= (out ++ err), "phase" .= ("native" :: String)]
    captured <- try (readCreateProcessWithExitCode (proc "node" ["tools/scala-build-state.mjs"])
      (T.unpack (TE.decodeUtf8 (BL.toStrict (encode context))))) :: IO (Either SomeException (ExitCode,String,String))
    case captured of
      Right (ExitSuccess, message, _) -> hPutStrLn stderr message
      _ -> pure ()
  extra' <- report tool
  pure (code, out ++ err ++ extra')


suiteFiles :: String -> String -> IO [(FilePath, FilePath)]
suiteFiles suite target = do
  remote <- actorRemote
  files <- suiteDirectory suite target "files"
  overlay <- if remote == ClusterRemote then suiteDirectory suite target "files-cluster" else pure []
  pure ([(relative, source) | (relative, source) <- files, relative `notElem` map fst overlay] ++ overlay)

-- | Where a suite keeps a target's adapters, stubs and mutants: its own
-- directory, or that of the suite its suite.json names as "adapters", so two
-- suites over one spec share one set rather than keeping copies.
suiteTarget :: String -> String -> IO FilePath
suiteTarget suite target = do
  manifest <- BL.readFile ("acceptance" </> suite </> "suite.json")
  let owner = case field "adapters" <$> decode manifest of
        Just (String name) -> T.unpack name
        _ -> suite
  pure ("acceptance" </> owner </> target)

suiteDirectory :: String -> String -> FilePath -> IO [(FilePath, FilePath)]
suiteDirectory suite target folder = do
  base <- (</> folder) <$> suiteTarget suite target
  exists <- doesDirectoryExist base
  if not exists then pure [] else map (\path -> (dropBase base path, path)) <$> walk base
  where dropBase base path = fromMaybe path (stripPrefix (base ++ "/") path)

-- | The generated stub replaces the adapter wholesale: unimplemented functions
-- must fail the laws rather than pass vacuously.
suiteStubs :: String -> String -> IO [Mutant]
suiteStubs suite target = do
  base <- (</> "stubs") <$> suiteTarget suite target
  exists <- doesDirectoryExist base
  stubs <- if exists then walk base else pure []
  adapters <- suiteFiles suite target
  edits <- forM stubs $ \path -> do
    let relative = fromMaybe path (stripPrefix (base ++ "/") path)
    source <- maybe (die (path ++ ": no adapter for this stub")) pure (lookup relative adapters)
    (,,) relative <$> readFile' source <*> readFile' path
  pure [Mutant "stub" [] edits False False ([], "") | not (null edits)]

-- | The conformance unit checks every shared scalar vector as a law.
conformance :: BL.ByteString -> (FilePath, String)
conformance bytes = ("conformance.lawspec", unlines (["unit conformance", ""] ++
  [ "law \"|vector " ++ show i ++ "| is\n" ++
      "  definition:\n" ++
      "    for all (marker of type Unit) =>\n" ++
      "      " ++ text (field "expression" v) ++ " = " ++ text (field "expected" v) ++ "\n" ++
      "    end for all\n" ++
      "  end definition\n" ++
      "end law\n"
  | (i, v) <- zip [0 :: Int ..] (fromMaybe [] (decode bytes >>= list)) ] ++ ["end unit"]))

-- | Machine-sized native adapters check the executing architecture. The width
-- of the host comes from the toolchain that will run the tests.
architectureMismatch :: String -> Int -> IO Bool
architectureMismatch target bits
  | target `notElem` ["go", "haskell", "rust"] = pure False
  | otherwise = (/= bits) <$> nativeBits
  where
    nativeBits = case target of
      "rust" -> do
        cross <- lookupEnv "CARGO_BUILD_TARGET"
        (_, out, _) <- readCreateProcessWithExitCode
          (proc "rustc" (["--print", "cfg"] ++ maybe [] (\t -> ["--target", t]) cross)) ""
        pure (if "target_pointer_width=\"32\"" `elem` lines out then 32 else 64)
      "go" -> (\arch -> if arch == Just "386" then 32 else 64) <$> lookupEnv "GOARCH"
      _ -> pure 64

expectMismatch :: String -> Int -> FilePath -> IO ()
expectMismatch target bits project = do
  tool <- toolchain project target
  (code, output) <- runTool tool (arguments tool) project
  writeFile (project </> "architecture-mismatch.log") output
  when (code == ExitSuccess || not ("machineBits does not match native architecture" `isInfixOf` output))
    (die (target ++ ": missing architecture mismatch diagnostic"))
  putStrLn (target ++ ": " ++ show bits ++ "-bit profile rejected for the native machine adapter")

-- | With LAWSPEC_REMOTE=cluster, a mutant in mutants-cluster replaces the one
-- of the same name, for adapters that files-cluster replaces.
suiteMutants :: String -> String -> IO [Mutant]
suiteMutants suite target = do
  remote <- actorRemote
  targetBase <- suiteTarget suite target
  mutants <- suiteMutantsIn (targetBase </> "mutants")
  overlay <- if remote == ClusterRemote then suiteMutantsIn (targetBase </> "mutants-cluster") else pure []
  pure ([m | m <- mutants, mutantName m `notElem` map mutantName overlay] ++ overlay)

suiteMutantsIn :: FilePath -> IO [Mutant]
suiteMutantsIn base = do
  exists <- doesDirectoryExist base
  names <- if exists then sort . filter (".mutant" `isSuffixOf`) <$> listDirectory base else pure []
  forM names $ \name -> do
    content <- readFile' (base </> name)
    let (header, body) = span (not . ("@@ " `isPrefixOf`)) (lines content)
        atCompile = "rejected-at: compile" `elem` header
        atGeneration = "rejected-at: generation" `elem` header
        declared = [rest | line <- header, Just rest <- [stripPrefix "output-unchecked-on: " line]]
        unchecked = case declared of
          rest : _ | (targets, '|' : reason) <- break (== '|') rest -> (words targets, dropWhile (== ' ') reason)
          _ -> ([], "")
    unless (null declared || (not (null (fst unchecked)) && not (null (snd unchecked))))
      (die (base </> name ++ ": output-unchecked-on needs targets, then | and a reason"))
    (expectations, edits) <- either (die . ((base </> name ++ ": ") ++)) pure
      (parseMutant (unlines (filter (\line -> line `notElem` ["rejected-at: compile", "rejected-at: generation"] && not ("output-unchecked-on: " `isPrefixOf` line)) header ++ body)))
    pure (Mutant (take (length name - length (".mutant" :: String)) name) expectations edits atCompile atGeneration unchecked)

-- | rejected-at: compile                                (optional)
-- output-unchecked-on: <target> <target> | <reason>     (optional: the mutant
--   must fail on those targets too, but its output is not held to the
--   expectations there, and the run's line says so with the reason)
-- expect: <text the failing output must contain>        (optional, repeatable)
-- expect-any: <alternative> | <alternative>            (optional, repeatable)
-- forbid: <text the failing output must not contain>   (optional, repeatable)
-- @@ <path>
-- <<<<<<<
-- text to find (exactly once), or * to replace the whole file
-- =======
-- replacement
-- >>>>>>>
-- | Whether a mutant's output meets one expectation: it contains one of the
-- alternatives, or lacks a forbidden text (a masked value, say).
expectationMet :: String -> [String] -> Bool
expectationMet output alternatives = case alternatives of
  [marker, forbidden] | marker == forbidMarker -> not (forbidden `isInfixOf` output)
  _ -> any (`isInfixOf` output) alternatives

forbidMarker :: String
forbidMarker = "\0forbid"

parseMutant :: String -> Either String ([[String]], [(FilePath, String, String)])
parseMutant content = do
  let (header, body) = span (not . ("@@ " `isPrefixOf`)) (lines content)
  expectations <- mapM expectation (filter (not . all (== ' ')) header)
  edits <- go Nothing body
  pure (expectations, edits)
  where
    expectation line
      | Just text' <- stripPrefix "expect: " line = Right [text']
      | Just alternatives <- stripPrefix "expect-any: " line = Right (splitOn " | " alternatives)
      | Just text' <- stripPrefix "forbid: " line = Right [forbidMarker, text']
      | otherwise = Left ("unexpected header line: " ++ line)
    splitOn separator = go' ""
      where go' current [] = [reverse current]
            go' current rest@(c : cs)
              | separator `isPrefixOf` rest = reverse current : go' "" (drop (length separator) rest)
              | otherwise = go' (c : current) cs
    go _ [] = Right []
    go _ (line : rest) | Just path <- stripPrefix "@@ " line = go (Just path) rest
    go (Just path) ("<<<<<<<" : rest) = do
      let (search, afterSearch) = break (== "=======") rest
      (replacement, afterReplacement) <- case afterSearch of
        _ : more -> Right (break (== ">>>>>>>") more)
        [] -> Left "missing ======="
      remaining <- case afterReplacement of
        _ : more -> Right more
        [] -> Left "missing >>>>>>>"
      ((path, joined search, joined replacement) :) <$> go (Just path) remaining
    go path (line : rest) | all (== ' ') line = go path rest
    go _ (line : _) = Left ("unexpected line: " ++ line)
    joined = foldr1' (\a b -> a ++ "\n" ++ b)
    foldr1' _ [] = ""
    foldr1' f xs = foldr1 f xs

replaceOnce :: String -> String -> String -> Maybe String
replaceOnce search replacement = go ""
  where
    go _ [] = Nothing
    go before rest@(c : cs)
      | search `isPrefixOf` rest = Just (reverse before ++ replacement ++ drop (length search) rest)
      | otherwise = go (c : before) cs

walk :: FilePath -> IO [FilePath]
walk dir = do
  entries <- sort <$> listDirectory dir
  concat <$> forM entries (\entry -> do
    let path = dir </> entry
    isDirectory <- doesDirectoryExist path
    if isDirectory then walk path else pure [path])

writeAt :: FilePath -> String -> IO ()
writeAt path content = do
  createDirectoryIfMissing True (takeDirectory path)
  writeFile path content

field :: String -> Value -> Value
field name (Object o) = fromMaybe Null (KM.lookup (K.fromString name) o)
field _ _ = Null

list :: Value -> Maybe [Value]
list (Array a) = Just (V.toList a)
list _ = Nothing

text :: Value -> String
text (String s) = T.unpack s
text _ = ""
