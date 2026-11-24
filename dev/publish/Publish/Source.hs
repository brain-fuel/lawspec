-- | Where a bundle comes from, in order: the GitHub release's assets, the
-- release worktree that holds the tag, a rebuild from the tag. The first
-- source that yields a verified bundle wins; when none does, every reason is
-- reported.
module Publish.Source
  ( Source (..),
    chooseBundle,
    Worktree (..),
    parseWorktrees,
    githubSource,
    localSource,
    rebuildSource,
    rebuildCommands,
    legacyBundle,
  )
where

import Control.Monad (forM_)
import qualified Data.ByteString.Lazy as BL
import Data.Char (isSpace)
import Data.List (isPrefixOf, isSuffixOf, sort)
import qualified Data.Map.Strict as M
import Publish.Bundle
import Publish.GitHub (githubBundle)
import Publish.Maven (worktreeBase)
import Publish.Exec
import System.Directory
import System.Exit (ExitCode (..))
import System.FilePath (takeFileName, (</>))
import System.IO (hFlush, stdout)

data Source = Source
  { sourceName :: String,
    sourceObtain :: IO (Either String Bundle)
  }

-- | The first source that yields a bundle, with its name; otherwise every
-- source's reason.
chooseBundle :: [Source] -> IO (Either [String] (String, Bundle))
chooseBundle = go []
  where
    go reasons [] = pure (Left (reverse reasons))
    go reasons (s : rest) = do
      result <- sourceObtain s
      case result of
        Right bundle -> pure (Right (sourceName s, bundle))
        Left reason -> go ((sourceName s ++ ": " ++ reason) : reasons) rest

data Worktree = Worktree
  { worktreePath :: FilePath,
    worktreeHead :: String
  }
  deriving (Eq, Show)

-- | The worktrees of @git worktree list --porcelain@.
parseWorktrees :: String -> [Worktree]
parseWorktrees output =
  [ Worktree path sha
  | block <- blocks (lines output),
    path <- [v | l <- block, Just v <- [field "worktree " l]],
    sha <- [v | l <- block, Just v <- [field "HEAD " l]]
  ]
  where
    blocks ls = case break null ls of
      ([], []) -> []
      (b, []) -> [b]
      (b, _ : rest) -> b : blocks rest
    field prefix l = if prefix `isPrefixOf` l then Just (drop (length prefix) l) else Nothing

-- | The release's own assets: the tar and manifest.json, unpacked into the
-- scratch directory and verified.
githubSource :: String -> String -> String -> Records -> FilePath -> Source
githubSource version commit originUrl records scratch = Source "GitHub release" $ do
  downloaded <- githubBundle version originUrl scratch
  case downloaded of
    Left e -> pure (Left e)
    Right (unpacked, tar) -> do
      verified <- verifyBundle version commit records unpacked
      pure $ case verified of
        Left problems -> Left ("downloaded bundle failed verification: " ++ unwords problems)
        Right b -> Right b {bundleTar = Just tar}

-- | A worktree whose HEAD is the tag: its @.artifacts/<v>/release@, or, when
-- it has none, the files of the older release layout copied by reference
-- into a scratch directory (nothing in the worktree changes).
localSource :: FilePath -> String -> String -> Records -> FilePath -> Source
localSource repository version commit records scratch = Source "local release worktree" $ do
  listing <- runChecked (Just repository) "git" ["worktree", "list", "--porcelain"]
  case listing of
    Left e -> pure (Left e)
    Right out -> do
      let candidates = [w | w <- parseWorktrees out, worktreeHead w == commit]
      if null candidates
        then pure (Left ("no worktree has HEAD at v" ++ version ++ " (" ++ take 12 commit ++ ")"))
        else tryAll [] candidates
  where
    tryAll reasons [] = pure (Left (unwords (reverse reasons)))
    tryAll reasons (w : rest) = do
      let dir = worktreePath w </> ".artifacts" </> version
          release = dir </> "release"
          tar = dir </> ("lawspec-" ++ version ++ "-release.tar")
      hasRelease <- doesFileExist (release </> "manifest.json")
      if hasRelease
        then do
          verified <- verifyBundle version commit records release
          hasTar <- doesFileExist tar
          case verified of
            Right b -> pure (Right b {bundleTar = if hasTar then Just tar else Nothing})
            Left problems -> tryAll ((worktreePath w ++ ": " ++ unwords problems) : reasons) rest
        else do
          legacy <- legacyBundle repository version commit (worktreePath w) (scratch </> ("legacy-" ++ takeFileName (worktreePath w)))
          case legacy of
            Left e -> tryAll ((worktreePath w ++ ": " ++ e) : reasons) rest
            Right root -> do
              verified <- verifyBundle version commit records root
              case verified of
                Right b -> pure (Right b)
                Left problems -> tryAll ((worktreePath w ++ ": " ++ unwords problems) : reasons) rest

-- | A bundle directory made from the older release layout of a worktree
-- (npm tarballs under .artifacts and component/vendor, and the Maven staging
-- of a sibling @maven-<v>@ worktree): symlinks and a manifest in a scratch
-- directory. Nothing in the worktree is written.
legacyBundle :: FilePath -> String -> String -> FilePath -> FilePath -> IO (Either String FilePath)
legacyBundle repository version commit worktree root = do
  let main' = worktree </> ".artifacts" </> version </> ("lawspec-" ++ version ++ ".tgz")
      core = worktree </> ".artifacts/core-npm" </> ("goforgedev-core-" ++ version ++ ".tgz")
  haveMain <- doesFileExist main'
  haveCore <- doesFileExist core
  canonDir <- listIfExists (worktree </> ".artifacts/canon-npm")
  vendorDir <- listIfExists (worktree </> "component/vendor")
  let canon = [worktree </> ".artifacts/canon-npm" </> f | f <- canonDir, "goforgedev-canon-" `isPrefixOf` f, ("-" ++ version ++ ".tgz") `isSuffixOf` f]
      compilers = [worktree </> "component/vendor" </> f | f <- vendorDir, "goforgedev-compiler-" `isPrefixOf` f, ("-" ++ version ++ "-") `isInfixOfS` f]
  if not (haveMain && haveCore)
    then pure (Left ("no .artifacts/" ++ version ++ "/release, and no lawspec-" ++ version ++ ".tgz and goforgedev-core-" ++ version ++ ".tgz either"))
    else do
      createDirectoryIfMissing True (root </> "npm")
      forM_ ([main', core] ++ canon ++ compilers) $ \f ->
        createFileLink f (root </> "npm" </> takeFileName f)
      base <- worktreeBase repository
      let staging = base </> ("maven-" ++ version) </> "hosts/jvm/target/central-staging"
      haveStaging <- doesDirectoryExist staging
      if haveStaging
        then do
          createDirectoryIfMissing True (root </> "maven")
          _ <- run Nothing "tar" ["-cf", root </> "maven/central-staging.tar", "-C", staging, "."]
          pure ()
        else pure ()
      actuals <- scanFiles root
      let entries = [Entry p (actualSha256 a) (actualSize a) (channelOfPath p) | (p, a) <- M.toList actuals]
      BL.writeFile (root </> "manifest.json") (encodeManifest (Manifest version commit entries))
      pure (Right root)
  where
    listIfExists d = do
      e <- doesDirectoryExist d
      if e then sort <$> listDirectory d else pure []
    isInfixOfS needle hay = any (needle `isPrefixOf`) (tailsOf hay)
    tailsOf [] = [[]]
    tailsOf s@(_ : r) = s : tailsOf r

-- | The documented release build (docs/how-to/release.md steps 3-5), as the
-- commands to run, in order, from the worktree's root.
rebuildCommands :: [(String, [String])]
rebuildCommands =
  concat
    [ [ ("tools/build-native.sh", ["--platform", p]),
        ("tools/build-native.sh", ["--platform", p, "--canon"])
      ]
    | p <- platforms
    ]
    ++ [ ("tools/package-canon.sh", ["--platform", p, "--bundle", ".artifacts/native-build/" ++ p ++ "/canon"])
       | p <- platforms
       ]
    ++ [ ("make", ["component"]),
         ("make", ["wasm"]),
         ("make", ["package"]),
         ("tools/package-core.sh", []),
         ("make", ["release-bundle"])
       ]
  where
    platforms = ["linux-arm64", "linux-x64", "darwin-x64", "darwin-arm64"]

-- | Rebuild the release in a fresh worktree of the tag. Under @--check@ it
-- only says that it would.
rebuildSource :: Bool -> FilePath -> String -> String -> Records -> Source
rebuildSource check repository version commit records = Source "rebuild from the tag" $ do
  base <- worktreeBase repository
  let worktree = base </> ("release-" ++ version)
  if check
    then pure (Left ("would rebuild v" ++ version ++ " in " ++ worktree ++ " (takes hours); not done under --check"))
    else do
      putStrLn ("WARNING: rebuilding v" ++ version ++ " from the tag in " ++ worktree ++ " takes hours (native builds for four platforms, the component, the WASM cores, the packages).")
      hFlush stdout
      exists <- doesDirectoryExist worktree
      created <-
        if exists
          then pure (Right ())
          else do
            createDirectoryIfMissing True base
            fmap (const ()) <$> runChecked (Just repository) "git" ["worktree", "add", "--detach", worktree, "v" ++ version]
      case created of
        Left e -> pure (Left e)
        Right () -> do
          head' <- runChecked (Just worktree) "git" ["rev-parse", "HEAD"]
          case head' of
            Right h | trimEnd h == commit -> build worktree
            _ -> pure (Left (worktree ++ " is not at v" ++ version))
  where
    trimEnd = reverse . dropWhile isSpace . reverse
    build worktree = do
      failed <- firstFailure worktree rebuildCommands
      case failed of
        Just e -> pure (Left e)
        Nothing -> do
          let release = worktree </> ".artifacts" </> version </> "release"
          verified <- verifyBundle version commit records release
          pure $ case verified of
            Left problems -> Left ("the rebuilt bundle failed verification: " ++ unwords problems)
            Right b ->
              Right b {bundleTar = Just (worktree </> ".artifacts" </> version </> ("lawspec-" ++ version ++ "-release.tar"))}
    firstFailure _ [] = pure Nothing
    firstFailure worktree ((program, args) : rest) = do
      putStrLn ("+ " ++ unwords (program : args))
      code <- runInherited (Just worktree) [] program args
      case code of
        ExitSuccess -> firstFailure worktree rest
        ExitFailure n -> pure (Just (unwords (program : args) ++ " exited " ++ show n))
