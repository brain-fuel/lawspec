-- | @lawspec-dev publish [--version vX.Y.Z|X.Y.Z] [--targets github,npm,maven,pypi,go] [--check]@
--
-- Publishes one release tag to every channel, from the release bundle
-- (tools/release-bundle.sh). Each channel checks what is already published
-- before it does anything, so a rerun skips what is out and stops loudly on
-- anything that is out but different. @--check@ does everything except
-- publish, create or push, and says what it would do.
--
-- Where the bundle comes from, in order: the GitHub release's assets, the
-- local worktree whose HEAD is the tag, a rebuild in a fresh worktree of the
-- tag. A downloaded bundle is untrusted: it is unpacked into a new empty
-- directory and verified against its manifest and against the records
-- committed at the tag before any byte is used.
--
-- Endpoints can be redirected for tests: LAWSPEC_PUBLISH_GITHUB_API,
-- LAWSPEC_PUBLISH_NPM_REGISTRY, LAWSPEC_PUBLISH_MAVEN_REPO,
-- LAWSPEC_PUBLISH_PYPI_URL, LAWSPEC_PUBLISH_GO_PROXY. The npm, Maven, PyPI
-- and Go channels publish through ax (ax v0.27.0 or newer; AX names it,
-- else it is on PATH): the bundle is unpacked into a worktree of the tag and
-- @ax publish --npm|--mvn|--pypi|--go@ runs there; LAWSPEC_PUBLISH_AX_CONFIG
-- names an assayxport.toml to use instead of the tag's (for a tag that
-- predates schema 2).
-- Credentials: GITHUB_TOKEN or ~/.config/lawspec/github-token (mode 0600);
-- for ax, the owner's npm login or NPM_TOKEN, LAWSPEC_MAVEN_SETTINGS,
-- PYPI_API_TOKEN or ~/.pypirc. None is read into the repository or printed.
module Publish
  ( publishCommand,
    Options (..),
    parseOptions,
    summaryTable,
  )
where

import Control.Monad (when)
import Publish.Ax (AxSetup (..))
import Publish.Bundle
import Publish.Exec
import Publish.GitHub (githubChannel)
import Publish.Go (goChannel)
import Publish.Maven (mavenChannel)
import Publish.Npm (npmChannel)
import Publish.Pypi (pypiChannel)
import Publish.Source
import Publish.Types
import Publish.Version
import System.Environment (lookupEnv)
import System.Exit (exitFailure)
import System.IO (hFlush, hPutStrLn, stderr, stdout)

data Options = Options
  { optVersion :: Maybe String,
    optTargets :: [ChannelName],
    optCheck :: Bool
  }
  deriving (Eq, Show)

parseOptions :: [String] -> Either String Options
parseOptions = go (Options Nothing [minBound .. maxBound] False)
  where
    go o [] = Right o
    go o ("--check" : rest) = go o {optCheck = True} rest
    go o ("--version" : v : rest) = do
      version <- normalizeVersion v
      go o {optVersion = Just version} rest
    go o ("--targets" : t : rest) = do
      targets <- parseChannels t
      go o {optTargets = targets} rest
    go _ (arg : _) = Left ("unknown option " ++ arg ++ "; usage: lawspec-dev publish [--version vX.Y.Z|X.Y.Z] [--targets github,npm,maven,pypi,go] [--check]")

publishCommand :: [String] -> IO ()
publishCommand arguments = case parseOptions arguments of
  Left e -> hPutStrLn stderr e >> exitFailure
  Right options -> publish options

say :: String -> IO ()
say s = putStrLn s >> hFlush stdout

publish :: Options -> IO ()
publish options = do
  repository <- either die' (pure . trim) =<< runChecked Nothing "git" ["rev-parse", "--show-toplevel"]
  origin <- either die' (pure . trim) =<< runChecked (Just repository) "git" ["remote", "get-url", "origin"]
  remote <- either die' pure =<< runChecked (Just repository) "git" ["ls-remote", "--tags", "origin", "refs/tags/v*"]
  local <- either die' pure =<< runChecked (Just repository) "git" ["for-each-ref", "--format=%(refname) %(objectname) %(*objectname)", "refs/tags/v*"]
  let localTags = parseLocalTags local
  (version, commit) <- either die' pure (resolveVersion (optVersion options) remote (`lookup` localTags))
  say ("release v" ++ version ++ " (" ++ take 12 commit ++ ")" ++ (if optCheck options then "; --check: nothing will be published" else ""))
  let targets = optTargets options
      needsBundle = any (/= Go) targets
  withScratch "lawspec-publish" $ \scratch -> do
    bundle <-
      if not needsBundle
        then pure Nothing
        else do
          records <- either die' pure =<< loadRecords repository version
          let sources =
                [ githubSource version commit origin records (scratch ++ "/github"),
                  localSource repository version commit records (scratch ++ "/local"),
                  rebuildSource (optCheck options) repository version commit records
                ]
          chosen <- chooseBundle sources
          case chosen of
            Left reasons -> do
              hPutStrLn stderr ("NO_BUNDLE: no source yields a release bundle for v" ++ version ++ ":")
              mapM_ (hPutStrLn stderr . ("  " ++)) reasons
              exitFailure
            Right (name, b) -> do
              say ("bundle: " ++ name ++ " (" ++ show (length (manifestFiles (bundleManifest b))) ++ " files verified against manifest.json and the committed records)")
              pure (Just b)
    committed <- either (const "") id <$> runChecked (Just repository) "git" ["show", "v" ++ version ++ ":assayxport.toml"]
    override <- lookupEnv "LAWSPEC_PUBLISH_AX_CONFIG"
    toml <- maybe (pure committed) (\f -> readFile f) (override >>= \f -> if null f then Nothing else Just f)
    let setup = AxSetup version toml (maybe False (not . null) override)
    changelog <- either (const "") id <$> runChecked (Just repository) "git" ["show", "v" ++ version ++ ":CHANGELOG.md"]
    let channelFor = \case
          GitHub -> githubChannel version origin bundle changelog
          Npm -> npmChannel repository version setup bundle
          Maven -> mavenChannel repository version setup bundle
          Pypi -> pypiChannel repository version setup bundle
          Go -> goChannel repository version commit setup
    outcomes <- runAll (optCheck options) [(c, channelFor c) | c <- targets]
    putStr (summaryTable outcomes)
    hFlush stdout
    when (any (outcomeFailed . snd) outcomes) exitFailure
  where
    die' e = hPutStrLn stderr e >> exitFailure
    trim = reverse . dropWhile (`elem` ("\n\r " :: String)) . reverse

-- | Run the channels in order. The Go module needs @goforgedev/core on npm,
-- so it does not run after a failed npm.
runAll :: Bool -> [(ChannelName, Channel)] -> IO [(ChannelName, Outcome)]
runAll check = go []
  where
    go done [] = pure (reverse done)
    go done ((name, channel) : rest) = do
      say ("== " ++ channelText name)
      outcome <-
        if name == Go && any (\(n, o) -> n == Npm && outcomeFailed o) done
          then pure (Failed "BLOCKED_BY_NPM" "the Go host downloads @goforgedev/core from npm, and npm failed")
          else runChannel check channel
      say ("   " ++ describe outcome)
      go ((name, outcome) : done) rest

describe :: Outcome -> String
describe = \case
  Published n -> "published: " ++ n
  Already n -> "already published, matches: " ++ n
  Would n -> "would publish: " ++ n
  Failed c r -> "FAILED [" ++ c ++ "] " ++ r

-- | One line per channel.
summaryTable :: [(ChannelName, Outcome)] -> String
summaryTable outcomes =
  unlines $
    ["", pad "channel" ++ pad "result" ++ "detail"]
      ++ [pad (channelText c) ++ pad (status o) ++ detail o | (c, o) <- outcomes]
  where
    pad s = s ++ replicate (max 1 (20 - length s)) ' '
    status = \case
      Published _ -> "published"
      Already _ -> "already published"
      Would _ -> "would publish"
      Failed _ _ -> "failed"
    detail = \case
      Published n -> n
      Already n -> n
      Would n -> n
      Failed c r -> "[" ++ c ++ "] " ++ r
