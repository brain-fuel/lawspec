-- | Which release to publish: @--version@, or the highest @vX.Y.Z@ tag on
-- origin, which must also exist locally at the same commit.
module Publish.Version
  ( parseSemver,
    normalizeVersion,
    remoteTags,
    parseLocalTags,
    resolveVersion,
  )
where

import Data.Char (isDigit)
import Data.List (sortOn)
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..))
import qualified Data.Map.Strict as M

-- | @X.Y.Z@ with plain decimal numbers.
parseSemver :: String -> Maybe (Int, Int, Int)
parseSemver text = case splitDots text of
  [a, b, c] | all number [a, b, c] -> Just (read a, read b, read c)
  _ -> Nothing
  where
    number s = not (null s) && all isDigit s && length s < 9
    splitDots s = case break (== '.') s of
      (x, []) -> [x]
      (x, _ : rest) -> x : splitDots rest

-- | @vX.Y.Z@ or @X.Y.Z@ to @X.Y.Z@.
normalizeVersion :: String -> Either String String
normalizeVersion text =
  let bare = case text of
        'v' : rest -> rest
        _ -> text
   in maybe (Left ("VERSION_INVALID: " ++ show text ++ " is not vX.Y.Z or X.Y.Z")) (const (Right bare)) (parseSemver bare)

-- | Each @vX.Y.Z@ tag in @git ls-remote --tags@ output with the commit it
-- names: the peeled (@^{}@) object of an annotated tag, else the object.
remoteTags :: String -> [(String, String)]
remoteTags output =
  [ (v, fromMaybe direct (M.lookup v peeled))
  | (v, direct) <- M.toList objects
  ]
  where
    entries =
      [ (sha, name)
      | line <- lines output,
        [sha, ref] <- [words line],
        Just name <- [stripPrefixS "refs/tags/v" ref]
      ]
    objects = M.fromList [(name, sha) | (sha, name) <- entries, Just _ <- [parseSemver name]]
    peeled =
      M.fromList
        [ (core, sha)
        | (sha, name) <- entries,
          Just core <- [stripSuffixS "^{}" name],
          Just _ <- [parseSemver core]
        ]

-- | Local tags from @git for-each-ref --format='%(refname) %(objectname)
-- %(*objectname)'@: the version and the commit (the dereferenced object of
-- an annotated tag).
parseLocalTags :: String -> [(String, String)]
parseLocalTags output =
  [ (v, commit)
  | line <- lines output,
    ref : objects <- [words line],
    Just v <- [stripPrefixS "refs/tags/v" ref],
    Just _ <- [parseSemver v],
    commit <- take 1 (reverse objects)
  ]

stripPrefixS :: String -> String -> Maybe String
stripPrefixS [] s = Just s
stripPrefixS (p : ps) (c : cs) | p == c = stripPrefixS ps cs
stripPrefixS _ _ = Nothing

stripSuffixS :: String -> String -> Maybe String
stripSuffixS suffix s = reverse <$> stripPrefixS (reverse suffix) (reverse s)

-- | The version to publish and its commit. @requested@ is the normalised
-- @--version@; @lsRemote@ is origin's tag listing; @local@ gives a version's
-- local tag commit.
resolveVersion :: Maybe String -> String -> (String -> Maybe String) -> Either String (String, String)
resolveVersion requested lsRemote local = do
  let tags = remoteTags lsRemote
  (version, remoteCommit) <- case requested of
    Just v -> case lookup v tags of
      Just commit -> Right (v, commit)
      Nothing -> Left ("TAG_NOT_ON_ORIGIN: origin has no tag v" ++ v)
    Nothing -> case sortOn (Down . parseSemver . fst) tags of
      [] -> Left "NO_RELEASE_TAG: origin has no vX.Y.Z tag"
      newest : _ -> Right newest
  case local version of
    Nothing -> Left ("TAG_NOT_LOCAL: tag v" ++ version ++ " is not in this repository; run git fetch --tags")
    Just commit
      | commit == remoteCommit -> Right (version, commit)
      | otherwise ->
          Left ("TAG_COMMIT_DIFFERS: local v" ++ version ++ " is " ++ commit ++ " but origin's is " ++ remoteCommit)
