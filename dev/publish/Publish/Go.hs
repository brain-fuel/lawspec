-- | The Go channel: the module tag @hosts/go/v<version>@ must name the same
-- commit as @v<version>@. @ax publish --go@ (with @[go] tag_prefix@) creates
-- and pushes only that annotated tag from a worktree of the tag and waits for
-- the module proxy and pkg.go.dev to serve the version.
module Publish.Go
  ( remoteTagCommit,
    decideGoTag,
    goChannel,
  )
where

import Publish.Ax
import Publish.Exec
import Publish.Maven (worktreeBase)
import Publish.Types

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
goChannel :: FilePath -> String -> String -> AxSetup -> Channel
goChannel repository version commit setup = Channel Go decide publish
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
      base <- worktreeBase repository
      tree <- tagWorktree repository base version
      case tree of
        Left e -> pure (Left e)
        Right worktree -> axPublish setup worktree "--go" [] [] []
