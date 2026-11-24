-- | The Go channel: the module tag @hosts/go/v<version>@ must name the same
-- commit as @v<version>@. The annotated tag is created and pushed (only that
-- tag), then the Go module proxy is polled until it serves the version.
module Publish.Go
  ( remoteTagCommit,
    decideGoTag,
    goChannel,
  )
where

import Control.Concurrent (threadDelay)
import Data.Char (isSpace)
import Publish.Exec
import Publish.Types
import Text.Read (readMaybe)

-- | The commit a remote ref names, from @git ls-remote@ output for the ref
-- and its peeled form: the peeled line wins.
remoteTagCommit :: String -> String -> Maybe String
remoteTagCommit ref output =
  case [sha | [sha, r] <- map words (lines output), r == ref ++ "^{}"] of
    sha : _ -> Just sha
    [] -> case [sha | [sha, r] <- map words (lines output), r == ref] of
      sha : _ -> Just sha
      [] -> Nothing

decideGoTag :: String -> String -> Maybe String -> Decision
decideGoTag version commit remote = case remote of
  Nothing -> NeedsPublish ("create tag hosts/go/v" ++ version ++ " at " ++ take 12 commit ++ " and push it")
  Just r
    | r == commit -> AlreadyPublished ("hosts/go/v" ++ version ++ " names " ++ take 12 commit)
    | otherwise -> Refused "GO_TAG_MISMATCH" ("origin's hosts/go/v" ++ version ++ " names " ++ r ++ ", v" ++ version ++ " names " ++ commit)

proxyBase :: IO String
proxyBase = envOr "LAWSPEC_PUBLISH_GO_PROXY" "https://proxy.golang.org"

proxyUrl :: String -> String -> String
proxyUrl base version = base ++ "/goforge.dev/lawspec/@v/v" ++ version ++ ".info"

proxyHas :: String -> IO Bool
proxyHas url = do
  response <- httpRequest "GET" ["User-Agent: lawspec-dev"] [] url Nothing Nothing
  pure (either (const False) ((== 200) . responseStatus) response)

-- | @repository@ is this checkout; @commit@ is v<version>'s commit.
goChannel :: FilePath -> String -> String -> Channel
goChannel repository version commit = Channel Go decide publish
  where
    ref = "refs/tags/hosts/go/v" ++ version
    remote = do
      r <- runChecked (Just repository) "git" ["ls-remote", "origin", ref, ref ++ "^{}"]
      pure (fmap (remoteTagCommit ref) r)
    decide = do
      r <- remote
      case r of
        Left e -> pure (Refused "GO_REMOTE_ERROR" e)
        Right commitOnRemote -> do
          base <- proxyBase
          cached <- proxyHas (proxyUrl base version)
          pure $ case decideGoTag version commit commitOnRemote of
            AlreadyPublished note -> AlreadyPublished (note ++ if cached then "; the module proxy serves it" else "; the module proxy does not serve it yet")
            other -> other
    publish = do
      local <- runChecked (Just repository) "git" ["rev-parse", "-q", "--verify", ref ++ "^{commit}"]
      case local of
        Right existing | trim existing /= commit -> pure (Left ("GO_TAG_MISMATCH", "the local tag hosts/go/v" ++ version ++ " names " ++ trim existing))
        Right _ -> push
        Left _ -> do
          created <- runChecked (Just repository) "git" ["tag", "-a", "hosts/go/v" ++ version, "-m", "LawSpec Go host " ++ version, commit]
          case created of
            Left e -> pure (Left ("GO_TAG_FAILED", e))
            Right _ -> push
    push = do
      pushed <- runChecked (Just repository) "git" ["push", "origin", ref]
      case pushed of
        Left e -> pure (Left ("GO_PUSH_FAILED", e))
        Right _ -> do
          base <- proxyBase
          seconds <- (\s -> maybe 600 id (readMaybe s)) <$> envOr "LAWSPEC_PUBLISH_GO_POLL_SECONDS" "600"
          ok <- poll (proxyUrl base version) (seconds :: Int)
          pure $
            if ok
              then Right ("pushed hosts/go/v" ++ version ++ "; the module proxy serves it")
              else Left ("GO_PROXY_TIMEOUT", "pushed hosts/go/v" ++ version ++ " but the module proxy does not serve it yet; rerun to wait again")
    poll url remaining = do
      ok <- proxyHas url
      if ok
        then pure True
        else
          if remaining <= 0
            then pure False
            else threadDelay 15000000 >> poll url (remaining - 15)
    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace
