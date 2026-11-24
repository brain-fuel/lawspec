-- | The Maven channel: the artifacts assayxport.toml lists, compared with
-- Central by the SHA-1 of each POM, published by @ax publish@ from a clean
-- worktree of the tag with the bundle's staging repository untarred into
-- hosts/jvm/target/central-staging (ignored, so the checkout stays clean).
module Publish.Maven
  ( Artifact (..),
    ArtifactState (..),
    parseArtifacts,
    pomPath,
    decideArtifact,
    decideMaven,
    mavenChannel,
    worktreeBase,
  )
where

import Control.Monad (forM, unless)
import Data.Char (isSpace)
import qualified Data.Map.Strict as M
import qualified Data.ByteString.Char8 as BC
import Publish.Bundle
import Publish.Exec
import Publish.Types
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getHomeDirectory, removePathForcibly)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))

data Artifact = Artifact
  { artifactGroup :: String,
    artifactId :: String
  }
  deriving (Eq, Ord, Show)

-- | What Central holds for an artifact's POM compared with the staged one.
data ArtifactState = Missing | Matches | Differs String
  deriving (Eq, Show)

-- | The artifacts of an assayxport.toml: @group_id@ and the comma-separated
-- @artifacts@, where @group:artifact@ names another group (the Gradle plugin
-- marker).
parseArtifacts :: String -> Either String [Artifact]
parseArtifacts toml = do
  group <- maybe (Left "assayxport.toml has no group_id") Right (value "group_id")
  list <- maybe (Left "assayxport.toml has no artifacts") Right (value "artifacts")
  pure [entry group name | name <- splitComma list, not (null name)]
  where
    value key = case [v | l <- lines toml, (k, '=' : rest) <- [break (== '=') l], trim k == key, v <- [unquote (trim rest)]] of
      v : _ -> Just v
      [] -> Nothing
    trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse
    unquote s = case s of
      '"' : rest -> takeWhile (/= '"') rest
      _ -> s
    splitComma s = case break (== ',') s of
      (a, []) -> [trim a]
      (a, _ : rest) -> trim a : splitComma rest
    entry group name = case break (== ':') name of
      (g, ':' : a) -> Artifact g a
      _ -> Artifact group name

-- | The POM's path under a Maven repository root.
pomPath :: String -> Artifact -> String
pomPath version (Artifact group artifact) =
  map (\c -> if c == '.' then '/' else c) group ++ "/" ++ artifact ++ "/" ++ version ++ "/" ++ artifact ++ "-" ++ version ++ ".pom"

-- | The remote SHA-1 (Nothing when Central has no such POM) against the
-- staged one.
decideArtifact :: String -> Maybe String -> ArtifactState
decideArtifact _ Nothing = Missing
decideArtifact staged (Just remote)
  | remote == staged = Matches
  | otherwise = Differs remote

decideMaven :: [(Artifact, ArtifactState)] -> Decision
decideMaven states
  | not (null different) =
      Refused "MAVEN_VERSION_MISMATCH" (unwords [artifactId a ++ " differs from Central's POM (" ++ r ++ ")" | (a, Differs r) <- states])
  | null missing = AlreadyPublished ("all " ++ show (length states) ++ " artifacts on Central, POM SHA-1 matches")
  | otherwise =
      NeedsPublish ("ax publish: missing on Central: " ++ unwords (map artifactId missing))
  where
    different = [() | (_, Differs _) <- states]
    missing = [a | (a, Missing) <- states]

centralBase :: IO String
centralBase = envOr "LAWSPEC_PUBLISH_MAVEN_REPO" "https://repo1.maven.org/maven2"

-- | Where sibling worktrees live: @../lawspec-wt@ beside the main checkout.
worktreeBase :: FilePath -> IO FilePath
worktreeBase repository = do
  common <- runChecked (Just repository) "git" ["rev-parse", "--path-format=absolute", "--git-common-dir"]
  pure $ case common of
    Right path -> takeDirectory (takeDirectory (stripNewline path)) </> "lawspec-wt"
    Left _ -> repository </> ".." </> "lawspec-wt"
  where
    stripNewline = reverse . dropWhile (`elem` ("\n\r" :: String)) . reverse

-- | The SHA-1 of the POM on the repository, from its @.sha1@ file.
remoteSha1 :: String -> String -> Artifact -> IO (Either String (Maybe String))
remoteSha1 base version artifact = do
  response <- httpRequest "GET" ["User-Agent: lawspec-dev"] [] (base ++ "/" ++ pomPath version artifact ++ ".sha1") Nothing Nothing
  pure $ case response of
    Left e -> Left e
    Right r -> case responseStatus r of
      200 -> case words (BC.unpack (responseBody r)) of
        digest : _ -> Right (Just digest)
        [] -> Left ("empty .sha1 for " ++ artifactId artifact)
      404 -> Right Nothing
      s -> Left ("MAVEN_REPO_ERROR: " ++ artifactId artifact ++ " returned " ++ show s)

-- | The Maven channel. @repository@ is this checkout (for worktrees);
-- @tomlText@ is assayxport.toml at the tag.
mavenChannel :: FilePath -> String -> String -> Maybe Bundle -> Channel
mavenChannel repository version tomlText bundle = Channel Maven decide publish
  where
    artifacts = parseArtifacts tomlText
    withStaging action = case bundle of
      Nothing -> pure (Left ("NO_BUNDLE", "no bundle with the Maven staging repository"))
      Just b
        | M.notMember "maven/central-staging.tar" (bundleActuals b) ->
            pure (Left ("BUNDLE_HAS_NO_MAVEN_STAGING", "this bundle has no maven/central-staging.tar"))
        | otherwise -> withScratch "lawspec-staging" $ \dir -> do
            let staging = dir </> "central-staging"
            extracted <- extractTarSafely (bundleRoot b </> "maven/central-staging.tar") staging
            case extracted of
              Left e -> pure (Left ("BUNDLE_UNSAFE", e))
              Right () -> action staging
    states staging = case artifacts of
      Left e -> pure (Left ("MAVEN_CONFIG", e))
      Right as -> do
        base <- centralBase
        rs <- forM as $ \a -> do
          let pom = staging </> pomPath version a
          present <- doesFileExist pom
          if not present
            then pure (Left ("BUNDLE_HAS_NO_POM", "the staging repository has no " ++ pomPath version a))
            else do
              staged <- sha1File pom
              remote <- remoteSha1 base version a
              pure (either (\e -> Left ("MAVEN_REPO_ERROR", e)) (\r -> Right (a, decideArtifact staged r)) remote)
        pure (sequence rs)
    decide = do
      r <- withStaging states
      pure $ case r of
        Left (code, reason) -> Refused code reason
        Right ss -> decideMaven ss
    publish = do
      home <- getHomeDirectory
      settings <- maybe (home </> "para/projects/goforge/maven_settings.xml") id <$> lookupEnv "LAWSPEC_MAVEN_SETTINGS"
      haveSettings <- doesFileExist settings
      axPath <- maybe "ax" id <$> lookupEnv "AX"
      if not haveSettings
        then pure (Left ("MAVEN_SETTINGS_MISSING", "no Maven settings file at " ++ settings ++ "; set LAWSPEC_MAVEN_SETTINGS"))
        else do
          base <- worktreeBase repository
          let worktree = base </> ("maven-" ++ version)
          exists <- doesDirectoryExist worktree
          created <-
            if exists
              then pure (Right ())
              else do
                createDirectoryIfMissing True base
                fmap (const ()) <$> runChecked (Just repository) "git" ["worktree", "add", "--detach", worktree, "v" ++ version]
          case created of
            Left e -> pure (Left ("WORKTREE_FAILED", e))
            Right () -> do
              head' <- runChecked (Just worktree) "git" ["rev-parse", "HEAD"]
              tag <- runChecked (Just repository) "git" ["rev-parse", "v" ++ version ++ "^{commit}"]
              case (head', tag) of
                (Right h, Right t) | trim h == trim t -> stage worktree settings axPath
                _ -> pure (Left ("WORKTREE_NOT_TAG", worktree ++ " is not at v" ++ version))
    trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse
    stage worktree settings axPath = withStaging $ \extracted -> do
      let target = worktree </> "hosts/jvm/target/central-staging"
      removePathForcibly target
      createDirectoryIfMissing True (takeDirectory target)
      (c, _, e) <- run Nothing "cp" ["-R", extracted, target]
      unless (c == ExitSuccess) (ioError (userError ("cannot place the staging repository: " ++ e)))
      code <- runInherited (Just worktree) [] axPath ["publish", "--maven-settings-path", settings]
      pure $ case code of
        ExitSuccess -> Right "ax publish finished"
        ExitFailure n -> Left ("AX_PUBLISH_FAILED", "ax publish exited " ++ show n ++ "; it resumes from .assayxport/releases/" ++ version ++ ".json on a rerun")
