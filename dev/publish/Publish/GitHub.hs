-- | The GitHub channel: the release @v<version>@ with one asset per bundle
-- file (named by the manifest's @asset@ field) and manifest.json, through the
-- REST API (never the gh CLI). Also the first place a bundle is looked for:
-- manifest.json first, then each file it lists. GitHub caps an asset at
-- 2 GiB, which is why the bundle is not one archive.
module Publish.GitHub
  ( Release (..),
    Asset (..),
    LocalAsset (..),
    Plan (..),
    parseRepo,
    parseRelease,
    decideAssets,
    changelogSection,
    tokenFileOk,
    loadToken,
    githubChannel,
    githubBundle,
    fetchAssets,
    bundleAssets,
  )
where

import Control.Monad (forM, unless)
import qualified Data.Aeson as A
import qualified Data.Aeson.Types as A
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import qualified Data.ByteString.Lazy as BL
import Data.Bits ((.&.))
import Data.Char (isSpace)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Maybe (listToMaybe)
import Publish.Bundle
import Publish.Exec
import Publish.Types
import System.Directory (createDirectoryIfMissing, doesFileExist, getFileSize, getHomeDirectory, listDirectory)
import System.Environment (lookupEnv)
import System.FilePath (takeDirectory, (</>))
import System.Posix.Files (fileMode, getFileStatus)
import System.Posix.Types (FileMode)

data Asset = Asset
  { assetName :: String,
    assetSize :: Integer,
    -- | the API's @sha256:<hex>@ digest, when it reports one
    assetDigest :: Maybe String,
    assetUrl :: String
  }
  deriving (Eq, Show)

data Release = Release
  { releaseUploadUrl :: String,
    releaseAssets :: [Asset]
  }
  deriving (Eq, Show)

-- | A file that should be attached to the release.
data LocalAsset = LocalAsset
  { localName :: String,
    localPath :: FilePath,
    localSize :: Integer,
    localSha256 :: String
  }
  deriving (Eq, Show)

-- | What the release needs.
data Plan
  = PlanCreate [LocalAsset]
  | PlanUpload [LocalAsset]
  | PlanDone
  | PlanMismatch [String]
  deriving (Eq, Show)

-- | @owner/repo@ of origin: @git\@github.com:owner/repo.git@ or an https URL.
parseRepo :: String -> Maybe (String, String)
parseRepo url = case break (== '/') (afterHost (trim url)) of
  (owner, '/' : rest)
    | not (null owner),
      let repo = stripGit (takeWhile (/= '/') rest),
      not (null repo) ->
        Just (owner, repo)
  _ -> Nothing
  where
    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace
    afterHost u
      | Just rest <- dropPrefix "git@github.com:" u = rest
      | Just rest <- dropPrefix "ssh://git@github.com/" u = rest
      | Just rest <- dropPrefix "https://github.com/" u = rest
      | otherwise = ""
    dropPrefix p u = if p `isPrefixOf` u then Just (drop (length p) u) else Nothing
    stripGit r = if ".git" `isSuffixOf` r then take (length r - 4) r else r

parseRelease :: B.ByteString -> Either String Release
parseRelease bytes = A.eitherDecodeStrict bytes >>= A.parseEither parser
  where
    parser = A.withObject "release" $ \o -> do
      upload <- o A..: "upload_url"
      assets <- o A..:? "assets" A..!= [] >>= mapM asset
      pure (Release upload assets)
    asset = A.withObject "asset" $ \o ->
      Asset <$> o A..: "name" <*> o A..: "size" <*> o A..:? "digest" <*> o A..: "url"

-- | Compare the release's assets with the local ones by name, size and, when
-- the API reports one, SHA-256.
decideAssets :: Maybe Release -> [LocalAsset] -> Plan
decideAssets Nothing local = PlanCreate local
decideAssets (Just release) local
  | not (null mismatches) = PlanMismatch mismatches
  | null missing = PlanDone
  | otherwise = PlanUpload missing
  where
    remote name = listToMaybe [a | a <- releaseAssets release, assetName a == name]
    missing = [l | l <- local, Nothing <- [remote (localName l)]]
    mismatches =
      [ localName l ++ ": " ++ why
      | l <- local,
        Just a <- [remote (localName l)],
        Just why <- [differs l a]
      ]
    differs l a
      | assetSize a /= localSize l = Just ("release has " ++ show (assetSize a) ++ " bytes, local has " ++ show (localSize l))
      | Just d <- assetDigest a,
        d /= "sha256:" ++ localSha256 l =
          Just ("release digest " ++ d ++ ", local sha256:" ++ localSha256 l)
      | otherwise = Nothing

-- | The text under @## [version]@ up to the next version heading.
changelogSection :: String -> String -> Maybe String
changelogSection version changelog =
  case dropWhile (not . heading) (lines changelog) of
    [] -> Nothing
    _ : rest ->
      let body = takeWhile (not . ("## [" `isPrefixOf`)) rest
       in Just (trimBlank (unlines body))
  where
    heading l = ("## [" ++ version ++ "]") `isPrefixOf` l
    trimBlank = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- | A token file must not be readable by anyone but its owner.
tokenFileOk :: FileMode -> Bool
tokenFileOk mode = mode .&. 0o077 == 0

-- | The token from GITHUB_TOKEN, else ~/.config/lawspec/github-token (mode
-- 0600). Left says why there is none; the token is never printed.
loadToken :: IO (Either String String)
loadToken = do
  fromEnv <- lookupEnv "GITHUB_TOKEN"
  case fromEnv of
    Just t | not (null t) -> pure (Right t)
    _ -> do
      home <- getHomeDirectory
      let path = home </> ".config/lawspec/github-token"
      exists <- doesFileExist path
      if not exists
        then pure (Left "GITHUB_TOKEN_MISSING: set GITHUB_TOKEN or write the token to ~/.config/lawspec/github-token (mode 0600)")
        else do
          status <- getFileStatus path
          if not (tokenFileOk (fileMode status))
            then pure (Left "GITHUB_TOKEN_FILE_MODE: ~/.config/lawspec/github-token must be mode 0600 (chmod 600)")
            else do
              content <- B.readFile path
              let token = takeWhile (not . isSpace) (dropWhile isSpace (BC.unpack content))
              pure (if null token then Left "GITHUB_TOKEN_MISSING: ~/.config/lawspec/github-token is empty" else Right token)

apiHeaders :: [String]
apiHeaders = ["Accept: application/vnd.github+json", "X-GitHub-Api-Version: 2022-11-28", "User-Agent: lawspec-dev"]

authHeader :: Either String String -> [String]
authHeader (Right token) = ["Authorization: Bearer " ++ token]
authHeader (Left _) = []

-- | The release for a tag; Nothing when there is none.
fetchRelease :: String -> (String, String) -> String -> Either String String -> IO (Either String (Maybe Release))
fetchRelease api (owner, repo) version token = do
  response <- httpRequest "GET" apiHeaders (authHeader token) (api ++ "/repos/" ++ owner ++ "/" ++ repo ++ "/releases/tags/v" ++ version) Nothing Nothing
  pure $ case response of
    Left e -> Left e
    Right r -> case responseStatus r of
      200 -> Just <$> parseRelease (responseBody r)
      404 -> Right Nothing
      s -> Left ("GITHUB_API_ERROR: GET release returned " ++ show s ++ " (" ++ hintFor s ++ ")")
  where
    hintFor 401 = "the token was refused"
    hintFor 403 = "forbidden or rate limited"
    hintFor _ = "unexpected"

githubApi :: IO String
githubApi = envOr "LAWSPEC_PUBLISH_GITHUB_API" "https://api.github.com"

-- | The assets of a verified bundle: one per file, under the manifest's
-- asset names, and manifest.json.
bundleAssets :: Bundle -> IO [LocalAsset]
bundleAssets bundle = do
  let manifest = bundleRoot bundle </> "manifest.json"
  first <- LocalAsset "manifest.json" manifest <$> getFileSize manifest <*> sha256File manifest
  pure (first : [LocalAsset (entryAsset e) (bundleRoot bundle </> entryPath e) (entrySize e) (entrySha256 e) | e <- manifestFiles (bundleManifest bundle)])

githubChannel :: String -> String -> Maybe Bundle -> String -> Channel
githubChannel version originUrl bundle changelog =
  Channel GitHub decide publish
  where
    repoOf = maybe (Left ("GITHUB_REPO: cannot read owner/repo from origin " ++ originUrl)) Right (parseRepo originUrl)
    decide = case (repoOf, bundle) of
      (Left e, _) -> pure (Refused "GITHUB_REPO" e)
      (_, Nothing) -> pure (Refused "NO_BUNDLE" "no bundle to attach")
      (Right repo, Just b) -> do
        api <- githubApi
        token <- loadToken
        existing <- fetchRelease api repo version token
        assets <- bundleAssets b
        pure $ case existing of
          Left e -> Refused "GITHUB_API_ERROR" e
          Right release -> case decideAssets release assets of
            PlanDone -> AlreadyPublished ("release v" ++ version ++ " exists, assets match")
            PlanMismatch ms -> Refused "GITHUB_ASSET_MISMATCH" (unwords ms)
            PlanCreate _ -> needsToken token ("create release v" ++ version ++ " with " ++ show (length assets) ++ " assets")
            PlanUpload missing -> needsToken token ("upload " ++ unwords (map localName missing) ++ " to release v" ++ version)
    needsToken (Left e) _ = Refused "GITHUB_TOKEN_MISSING" e
    needsToken (Right _) note = NeedsPublish note
    publish = case (repoOf, bundle) of
      (Left e, _) -> pure (Left ("GITHUB_REPO", e))
      (_, Nothing) -> pure (Left ("NO_BUNDLE", "no bundle to attach"))
      (Right repo@(owner, name), Just b) -> do
        api <- githubApi
        tokenResult <- loadToken
        case tokenResult of
          Left e -> pure (Left ("GITHUB_TOKEN_MISSING", e))
          Right token -> do
            existing <- fetchRelease api repo version (Right token)
            assets <- bundleAssets b
            case existing of
              Left e -> pure (Left ("GITHUB_API_ERROR", e))
              Right release -> do
                made <- case release of
                  Just r -> pure (Right r)
                  Nothing -> createRelease api owner name token
                case made of
                  Left e -> pure (Left ("GITHUB_API_ERROR", e))
                  Right r -> do
                    let todo = case decideAssets (Just r) assets of
                          PlanUpload missing -> missing
                          _ -> []
                    results <- forM todo (uploadAsset token r)
                    pure $ case [e | Left e <- results] of
                      e : _ -> Left ("GITHUB_API_ERROR", e)
                      [] -> Right ("release v" ++ version ++ ": uploaded " ++ show (length todo) ++ " asset(s)")
    createRelease api owner name token = do
      let notes = maybe ("LawSpec " ++ version) id (changelogSection version changelog)
          payload =
            BL.toStrict $
              A.encode (A.object ["tag_name" A..= ("v" ++ version), "name" A..= ("LawSpec " ++ version), "body" A..= notes, "draft" A..= False, "prerelease" A..= False])
      response <-
        withPayload payload $ \file ->
          httpRequest "POST" (apiHeaders ++ ["Content-Type: application/json"]) ["Authorization: Bearer " ++ token] (api ++ "/repos/" ++ owner ++ "/" ++ name ++ "/releases") (Just file) Nothing
      pure $ case response of
        Left e -> Left e
        Right r
          | responseStatus r == 201 -> parseRelease (responseBody r)
          | otherwise -> Left ("POST release returned " ++ show (responseStatus r))
    uploadAsset token release asset = do
      let base = takeWhile (/= '{') (releaseUploadUrl release)
          url = base ++ "?name=" ++ localName asset
      response <- httpRequest "POST" (apiHeaders ++ ["Content-Type: application/octet-stream"]) ["Authorization: Bearer " ++ token] url (Just (localPath asset)) Nothing
      pure $ case response of
        Left e -> Left e
        Right r
          | responseStatus r == 201 -> Right ()
          | otherwise -> Left ("uploading " ++ localName asset ++ " returned " ++ show (responseStatus r))

withPayload :: B.ByteString -> (FilePath -> IO a) -> IO a
withPayload bytes action = withScratch "lawspec-payload" $ \dir -> do
  let file = dir </> "payload.json"
  B.writeFile file bytes
  action file

-- | Download the release's manifest.json and then each file it lists into a
-- fresh empty directory, and return that directory. Every file is checked
-- against the manifest (and the release's own size and digest) as it
-- arrives; the result is not yet verified against the committed records.
githubBundle :: String -> String -> String -> FilePath -> IO (Either String FilePath)
githubBundle version commit originUrl scratch = case parseRepo originUrl of
  Nothing -> pure (Left ("cannot read owner/repo from origin " ++ originUrl))
  Just repo -> do
    api <- githubApi
    token <- loadToken
    existing <- fetchRelease api repo version token
    case existing of
      Left e -> pure (Left e)
      Right Nothing -> pure (Left ("GitHub has no release v" ++ version))
      Right (Just release) -> do
        let fetch asset file = do
              response <- httpRequest "GET" ["Accept: application/octet-stream", "User-Agent: lawspec-dev"] (authHeader token) (assetUrl asset) Nothing (Just file)
              pure $ case response of
                Left e -> Left e
                Right r
                  | responseStatus r == 200 -> Right ()
                  | otherwise -> Left ("downloading " ++ assetName asset ++ " returned " ++ show (responseStatus r))
        fetchAssets fetch release version commit (scratch </> "bundle")

-- | The download, given the function that fetches one asset to a file: the
-- manifest first (its shape checked before anything else is written), then
-- every listed file to its manifest path under the directory, which must be
-- new or empty.
fetchAssets :: (Asset -> FilePath -> IO (Either String ())) -> Release -> String -> String -> FilePath -> IO (Either String FilePath)
fetchAssets fetch release version commit root = do
  createDirectoryIfMissing True root
  existing <- listDirectory root
  unless (null existing) (ioError (userError (root ++ " is not empty")))
  case find "manifest.json" of
    Nothing -> pure (Left ("release v" ++ version ++ " has no manifest.json asset"))
    Just manifestAsset -> do
      got <- fetch manifestAsset (root </> "manifest.json")
      case got of
        Left e -> pure (Left e)
        Right () -> do
          bytes <- B.readFile (root </> "manifest.json")
          checked <- checkDownloaded manifestAsset (root </> "manifest.json") Nothing
          case (checked, parseManifest bytes) of
            (Just why, _) -> pure (Left why)
            (_, Left e) -> pure (Left ("manifest.json: " ++ e))
            (_, Right manifest) -> case manifestShapeProblems version commit manifest of
              problems@(_ : _) -> pure (Left ("the release's manifest.json is unusable: " ++ unwords problems))
              [] -> files manifest (manifestFiles manifest)
  where
    find name = listToMaybe [a | a <- releaseAssets release, assetName a == name]
    files _ [] = pure (Right root)
    files manifest (e : rest) = case find (entryAsset e) of
      Nothing -> pure (Left ("release v" ++ version ++ " has no asset " ++ entryAsset e ++ " (for " ++ entryPath e ++ ")"))
      Just asset -> do
        let target = root </> entryPath e
        createDirectoryIfMissing True (takeDirectory target)
        got <- fetch asset target
        case got of
          Left err -> pure (Left err)
          Right () -> do
            problem <- checkDownloaded asset target (Just e)
            case problem of
              Just why -> pure (Left why)
              Nothing -> files manifest rest

-- | Why a downloaded file is not the one expected: the size and SHA-256 the
-- manifest records for it, and the release's own size and digest for the
-- asset.
checkDownloaded :: Asset -> FilePath -> Maybe Entry -> IO (Maybe String)
checkDownloaded asset file entry = do
  size <- getFileSize file
  sha <- sha256File file
  pure $ case () of
    _
      | size /= assetSize asset -> Just (assetName asset ++ " has " ++ show size ++ " bytes, the release says " ++ show (assetSize asset))
      | Just d <- assetDigest asset, d /= "sha256:" ++ sha -> Just (assetName asset ++ " does not match the release's digest " ++ d)
      | Just e <- entry, size /= entrySize e -> Just (assetName asset ++ " has " ++ show size ++ " bytes, manifest.json says " ++ show (entrySize e))
      | Just e <- entry, sha /= entrySha256 e -> Just (assetName asset ++ " has SHA-256 " ++ sha ++ ", manifest.json says " ++ entrySha256 e)
      | otherwise -> Nothing
