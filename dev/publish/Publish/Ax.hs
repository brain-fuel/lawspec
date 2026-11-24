-- | Publishing through assayxport (@ax publish --npm|--mvn|--pypi|--go@, ax
-- v0.27.0 or newer). ax requires a clean checkout of the tag, so the channels
-- unpack the verified bundle into a worktree of the tag, under @.artifacts/@
-- (ignored by git, so the checkout stays clean), and run ax there. Which
-- files each target publishes comes from the tag's @assayxport.toml@
-- (schema 2); when its lists differ from the bundle's files (a wheel's macOS
-- tag depends on the machine that built it), the lists are replaced from the
-- bundle in a copy of the file outside the checkout, passed with
-- @--config@. ax is found from the @AX@ environment variable, else on PATH.
module Publish.Ax
  ( publishDirectory,
    npmFileName,
    npmEntry,
    pypiEntry,
    listValue,
    syncConfig,
    versionLine,
    tagWorktree,
    placeFile,
    AxSetup (..),
    axPublish,
  )
where

import Control.Exception (IOException, try)
import qualified Data.Aeson as A
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.Char (isSpace)
import Data.List (isPrefixOf)
import Publish.Exec
import System.Directory (copyFile, createDirectoryIfMissing, doesDirectoryExist, removePathForcibly)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.Posix.Files (createLink)

-- | Where a release's unpacked files go in the tag worktree.
publishDirectory :: String -> FilePath
publishDirectory version = ".artifacts/publish" </> version

-- | The file an npm package is placed under: the package's name without its
-- scope marker, the version and @.tgz@ (@\@goforgedev/core@ is
-- @goforgedev-core-0.36.3.tgz@), so assayxport.toml can name it without the
-- content hash that compiler packages carry in the bundle.
npmFileName :: String -> String -> FilePath
npmFileName name version = map (\c -> if c == '/' then '-' else c) (dropWhile (== '@') name) ++ "-" ++ version ++ ".tgz"

-- | An @[npm] packages@ entry for a package placed by 'npmFileName'. Only
-- lawspec itself is tagged @latest@, as the direct npm loop did.
npmEntry :: String -> String -> String
npmEntry version name =
  name ++ "=" ++ (publishDirectory version </> "npm" </> npmFileName name version) ++ (if name == "lawspec" then "@latest" else "")

-- | A @[pypi] files@ entry for a bundle file.
pypiEntry :: String -> FilePath -> String
pypiEntry version bundlePath = publishDirectory version </> "pypi" </> takeFileName bundlePath

-- | The single-line array of strings a key holds in a section of the config
-- (the root is the empty section).
listValue :: String -> String -> String -> Maybe [String]
listValue section key toml =
  case [raw | (s, l) <- inSections toml, s == section, Just raw <- [assignment key l]] of
    raw : _ -> A.decode (BLC.pack raw)
    [] -> Nothing

-- | @key = value@ lines with the section each is in.
inSections :: String -> [(String, String)]
inSections = go "" . lines
  where
    go _ [] = []
    go section (l : rest)
      | "[" `isPrefixOf` trimmed = go (takeWhile (/= ']') (drop 1 trimmed)) rest
      | otherwise = (section, trimmed) : go section rest
      where
        trimmed = trim l

assignment :: String -> String -> Maybe String
assignment key l = case break (== '=') l of
  (k, '=' : v) | trim k == key -> Just (trim (takeWhile (/= '#') v))
  _ -> Nothing

trim :: String -> String
trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- | The config with @[npm] packages@ and @[pypi] files@ replaced by these
-- lists (each only when non-empty and only where the key is present).
syncConfig :: [String] -> [String] -> String -> String
syncConfig npm pypi = unlines . go "" . lines
  where
    go _ [] = []
    go section (l : rest)
      | "[" `isPrefixOf` trim l = l : go (takeWhile (/= ']') (drop 1 (trim l))) rest
      | section == "npm", not (null npm), Just _ <- assignment "packages" l = ("packages = " ++ encode npm) : go section rest
      | section == "pypi", not (null pypi), Just _ <- assignment "files" l = ("files = " ++ encode pypi) : go section rest
      | otherwise = l : go section rest
    encode = BLC.unpack . A.encode

-- | The root @version@ the config states.
versionLine :: String -> Maybe String
versionLine toml = case [v | ("", l) <- inSections toml, Just raw <- [assignment "version" l], Just v <- [A.decode (BLC.pack raw)]] of
  v : _ -> Just v
  [] -> Nothing

-- | The worktree of the tag that ax runs in: an existing @publish-<v>@ or
-- @maven-<v>@ beside the main checkout (the second is where earlier releases
-- published Maven), else a new detached @publish-<v>@. Its HEAD must be the
-- tag's commit. @base@ is the directory of sibling worktrees.
tagWorktree :: FilePath -> FilePath -> String -> IO (Either (String, String) FilePath)
tagWorktree repository base version = do
  existing <- filterM' doesDirectoryExist [base </> ("publish-" ++ version), base </> ("maven-" ++ version)]
  let worktree = case existing of
        w : _ -> w
        [] -> base </> ("publish-" ++ version)
  created <-
    if null existing
      then do
        createDirectoryIfMissing True base
        fmap (const ()) <$> runChecked (Just repository) "git" ["worktree", "add", "--detach", worktree, "v" ++ version]
      else pure (Right ())
  case created of
    Left e -> pure (Left ("WORKTREE_FAILED", e))
    Right () -> do
      head' <- runChecked (Just worktree) "git" ["rev-parse", "HEAD"]
      tag <- runChecked (Just repository) "git" ["rev-parse", "v" ++ version ++ "^{commit}"]
      pure $ case (head', tag) of
        (Right h, Right t) | trim h == trim t -> Right worktree
        _ -> Left ("WORKTREE_NOT_TAG", worktree ++ " is not at v" ++ version)
  where
    filterM' p = fmap concat . mapM (\x -> (\ok -> [x | ok]) <$> p x)

-- | Put a file at a path under the worktree: a hard link when the two are on
-- one file system, else a copy.
placeFile :: FilePath -> FilePath -> IO ()
placeFile source destination = do
  createDirectoryIfMissing True (takeDirectory destination)
  removePathForcibly destination
  linked <- try (createLink source destination) :: IO (Either IOException ())
  either (const (copyFile source destination)) pure linked

-- | The tag's @assayxport.toml@ (or the file @LAWSPEC_PUBLISH_AX_CONFIG@
-- names, for a release whose tag predates schema 2) and whether it was
-- overridden.
data AxSetup = AxSetup
  { axVersion :: String,
    axBase :: String,
    axOverridden :: Bool
  }

-- | Run @ax publish <flag>@ in the worktree with the terminal attached (npm's
-- web login and ax's progress), after the config says this version. The
-- npm and PyPI lists are the bundle's (see the module comment).
axPublish :: AxSetup -> FilePath -> String -> [String] -> [String] -> [String] -> IO (Either (String, String) String)
axPublish setup worktree flag npm pypi extra
  | versionLine (axBase setup) /= Just (axVersion setup) =
      pure (Left ("AX_CONFIG_VERSION", "assayxport.toml states version " ++ maybe "none" id (versionLine (axBase setup)) ++ ", not " ++ axVersion setup ++ "; bump it with lawspec-dev bump, or name a config with LAWSPEC_PUBLISH_AX_CONFIG"))
  | otherwise = do
      let text = syncConfig npm pypi (axBase setup)
          derived = text /= axBase setup
      if derived && not (axOverridden setup)
        then putStrLn "note: assayxport.toml lists other files than the bundle holds; ax runs on a copy that lists the bundle's"
        else pure ()
      ax <- maybe "ax" id <$> lookupEnv "AX"
      withScratch "lawspec-ax-config" $ \dir -> do
        let config = dir </> "assayxport.toml"
        if derived || axOverridden setup then writeFile config text else pure ()
        let arguments = ["publish", flag] ++ (if derived || axOverridden setup then ["--config", config] else []) ++ extra
        started <- try (runInherited (Just worktree) [] ax arguments) :: IO (Either IOException ExitCode)
        pure $ case started of
          Left _ -> Left ("AX_MISSING", "cannot run " ++ ax ++ ": install ax v0.27.0 or newer (it adds the npm, PyPI and Go targets), or name it with AX")
          Right ExitSuccess -> Right ("ax publish " ++ flag ++ " finished")
          Right (ExitFailure n) -> Left ("AX_PUBLISH_FAILED", "ax publish " ++ flag ++ " exited " ++ show n ++ "; rerun to continue (it keeps its state in .assayxport/releases/ of " ++ worktree ++ ")")
