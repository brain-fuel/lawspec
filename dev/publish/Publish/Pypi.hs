-- | The PyPI channel: the wheels and the sdist in the bundle, compared with
-- the files PyPI lists for the release by SHA-256, uploaded with twine.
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
import Publish.Bundle
import Publish.Exec
import Publish.Types
import System.Directory (doesFileExist, getHomeDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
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

uploadUrl :: IO String
uploadUrl = envOr "LAWSPEC_PUBLISH_PYPI_UPLOAD_URL" "https://upload.pypi.org/legacy/"

pypiChannel :: String -> Maybe Bundle -> Channel
pypiChannel version bundle = Channel Pypi decide publish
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
            case s of
              Left e -> pure (Refused "PYPI_ERROR" e)
              Right ss -> case decidePypi ss of
                NeedsPublish note -> do
                  problem <- uploadProblem
                  pure (maybe (NeedsPublish note) (\(c, r) -> Refused c r) problem)
                other -> pure other
    -- twine and credentials, which only an upload needs.
    uploadProblem = do
      (code, _, _) <- run Nothing "python3" ["-m", "twine", "--version"]
      token <- lookupEnv "PYPI_API_TOKEN"
      home <- getHomeDirectory
      rc <- doesFileExist (home </> ".pypirc")
      pure $
        if code /= ExitSuccess
          then Just ("TWINE_MISSING", "twine is not installed: pip install twine")
          else
            if maybe True null token && not rc
              then Just ("PYPI_CREDENTIALS_MISSING", "set PYPI_API_TOKEN or write ~/.pypirc")
              else Nothing
    publish = case bundle of
      Nothing -> pure (Left ("NO_BUNDLE", "no bundle with the PyPI files"))
      Just b -> do
        s <- states b
        problem <- uploadProblem
        case (s, problem) of
          (Left e, _) -> pure (Left ("PYPI_ERROR", e))
          (_, Just p) -> pure (Left p)
          (Right ss, Nothing) -> do
            let todo = [bundleRoot b </> p | (n, NotUploaded) <- ss, (n', p, _) <- files b, n == n']
            url <- uploadUrl
            token <- lookupEnv "PYPI_API_TOKEN"
            let credentials = case token of
                  Just t | not (null t) -> [("TWINE_USERNAME", "__token__"), ("TWINE_PASSWORD", t)]
                  _ -> []
            code <- runInherited Nothing credentials "python3" (["-m", "twine", "upload", "--non-interactive", "--repository-url", url] ++ todo)
            pure $ case code of
              ExitSuccess -> Right ("uploaded " ++ show (length todo) ++ " file(s)")
              ExitFailure n -> Left ("TWINE_FAILED", "twine upload exited " ++ show n ++ "; rerun to continue")
