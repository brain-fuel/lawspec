-- | The PyPI channel: the wheels and the sdist in the bundle, compared with
-- the files PyPI lists for the release by SHA-256, uploaded by
-- @ax publish --pypi@ from a worktree of the tag.
module Publish.Pypi
  ( FileState (..),
    parseRemoteFiles,
    decideFile,
    decidePypi,
    pypiChannel,
  )
where

import qualified Data.Aeson as A
import qualified Data.Aeson.Types as A
import qualified Data.ByteString as B
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import Publish.Ax
import Publish.Bundle
import Publish.Maven (worktreeBase)
import Publish.Exec
import Publish.Types
import System.FilePath (takeFileName, (</>))

data FileState = NotUploaded | Identical | Changed String
  deriving (Eq, Show)

-- | File name to SHA-256 from the JSON API's @urls@.
parseRemoteFiles :: B.ByteString -> Either String (M.Map String String)
parseRemoteFiles bytes = A.eitherDecodeStrict bytes >>= A.parseEither parser
  where
    parser = A.withObject "release" $ \o -> do
      urls <- o A..: "urls"
      M.fromList <$> mapM file urls
    file = A.withObject "file" $ \o -> do
      name <- o A..: "filename"
      digests <- o A..: "digests"
      sha <- A.withObject "digests" (A..: "sha256") digests
      pure (name, sha)

decideFile :: String -> String -> M.Map String String -> FileState
decideFile name localSha remote = case M.lookup name remote of
  Nothing -> NotUploaded
  Just sha
    | sha == localSha -> Identical
    | otherwise -> Changed sha

-- | Per-file states (in bundle order) to a decision.
decidePypi :: [(String, FileState)] -> Decision
decidePypi states
  | not (null changed) =
      Refused "PYPI_FILE_MISMATCH" (unwords [n ++ " is on PyPI with SHA-256 " ++ s | (n, Changed s) <- states])
  | null todo = AlreadyPublished ("all " ++ show (length states) ++ " files on PyPI, SHA-256 matches")
  | otherwise = NeedsPublish ("upload " ++ unwords todo)
  where
    changed = [() | (_, Changed _) <- states]
    todo = [n | (n, NotUploaded) <- states]

pypiBase :: IO String
pypiBase = envOr "LAWSPEC_PUBLISH_PYPI_URL" "https://pypi.org"

pypiChannel :: FilePath -> String -> AxSetup -> Maybe Bundle -> Channel
pypiChannel repository version setup bundle = Channel Pypi decide publish
  where
    files b = [(takeFileName p, p, actualSha256 a) | (p, a) <- M.toList (bundleActuals b), "pypi/" `isPrefixOf` p]
    states b = do
      base <- pypiBase
      response <- httpRequest "GET" ["Accept: application/json", "User-Agent: lawspec-dev"] [] (base ++ "/pypi/lawspec/" ++ version ++ "/json") Nothing Nothing
      pure $ case response of
        Left e -> Left e
        Right r -> case responseStatus r of
          404 -> Right [(n, NotUploaded) | (n, _, _) <- files b]
          200 -> do
            remote <- parseRemoteFiles (responseBody r)
            Right [(n, decideFile n sha remote) | (n, _, sha) <- files b]
          s -> Left ("PyPI returned " ++ show s)
    decide = case bundle of
      Nothing -> pure (Refused "NO_BUNDLE" "no bundle with the PyPI files")
      Just b
        | null (files b) -> pure (Refused "BUNDLE_HAS_NO_PYPI_FILES" "this bundle has no pypi/ files")
        | otherwise -> do
            s <- states b
            pure $ case s of
              Left e -> Refused "PYPI_ERROR" e
              Right ss -> decidePypi ss
    publish = case bundle of
      Nothing -> pure (Left ("NO_BUNDLE", "no bundle with the PyPI files"))
      Just b -> do
        base <- worktreeBase repository
        tree <- tagWorktree repository base version
        case tree of
          Left e -> pure (Left e)
          Right worktree -> do
            let paths = [p | (_, p, _) <- files b]
            mapM_ (\p -> placeFile (bundleRoot b </> p) (worktree </> pypiEntry version p)) paths
            axPublish setup worktree "--pypi" [] (map (pypiEntry version) paths) []
