-- | What every publish channel reports, and the one place that decides
-- whether a channel publishes: it checks first, and under @--check@ it never
-- calls the channel's publishing action.
module Publish.Types
  ( ChannelName (..),
    channelText,
    parseChannels,
    Decision (..),
    Outcome (..),
    Channel (..),
    runChannel,
    outcomeFailed,
  )
where

import Control.Exception (SomeException, try)
import Data.Char (toLower)
import Data.List (intercalate)

-- | The channels, in the order they publish.
data ChannelName = GitHub | Npm | Maven | Pypi | Go
  deriving (Eq, Ord, Show, Enum, Bounded)

channelText :: ChannelName -> String
channelText = \case
  GitHub -> "github"
  Npm -> "npm"
  Maven -> "maven"
  Pypi -> "pypi"
  Go -> "go"

-- | A comma-separated @--targets@ value, in publishing order and without
-- repeats; every channel when it is empty.
parseChannels :: String -> Either String [ChannelName]
parseChannels text
  | null names = Right [minBound .. maxBound]
  | otherwise = do
      chosen <- mapM one names
      Right [c | c <- [minBound .. maxBound], c `elem` chosen]
  where
    names = filter (not . null) (splitOn ',' text)
    one name = case [c | c <- [minBound .. maxBound], channelText c == map toLower name] of
      [c] -> Right c
      _ -> Left ("unknown target " ++ name ++ " (one of " ++ intercalate ", " (map channelText [minBound .. maxBound :: ChannelName]) ++ ")")

splitOn :: Char -> String -> [String]
splitOn c s = case break (== c) s of
  (a, []) -> [a]
  (a, _ : rest) -> a : splitOn c rest

-- | What a channel's read-only check found.
data Decision
  = -- | published and identical: nothing to do
    AlreadyPublished String
  | -- | not (completely) published: the channel has work to do
    NeedsPublish String
  | -- | published but different, or otherwise unfit: a failure with a code
    Refused String String
  deriving (Eq, Show)

-- | A channel's line in the summary.
data Outcome
  = Published String
  | Already String
  | Would String
  | Failed String String
  deriving (Eq, Show)

outcomeFailed :: Outcome -> Bool
outcomeFailed = \case
  Failed _ _ -> True
  _ -> False

-- | A channel: a read-only check and the action that publishes.
data Channel = Channel
  { channelName :: ChannelName,
    channelDecide :: IO Decision,
    -- | Left (code, reason) on failure; Right a note on success.
    channelPublish :: IO (Either (String, String) String)
  }

-- | Check, then publish only when the check says so and @check@ is false.
runChannel :: Bool -> Channel -> IO Outcome
runChannel check channel = do
  decided <- try (channelDecide channel)
  case decided of
    Left e -> pure (Failed "CHECK_ERROR" (show (e :: SomeException)))
    Right (AlreadyPublished note) -> pure (Already note)
    Right (Refused code reason) -> pure (Failed code reason)
    Right (NeedsPublish note)
      | check -> pure (Would note)
      | otherwise -> do
          done <- try (channelPublish channel)
          pure $ case done of
            Left e -> Failed "PUBLISH_ERROR" (show (e :: SomeException))
            Right (Left (code, reason)) -> Failed code reason
            Right (Right result) -> Published result
