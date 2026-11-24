-- | The npm channel: the ten packages in the bundle, platform packages
-- first, then @goforgedev/core, then @lawspec@ with @--tag latest@. Each is
-- compared with the registry's @dist.integrity@ before anything is
-- published, and published with the npm CLI on the owner's terminal so web
-- login works.
module Publish.Npm
  ( Pkg (..),
    PkgState (..),
    packagesIn,
    orderPackages,
    decidePackage,
    decideNpm,
    npmChannel,
  )
where

import Control.Monad (forM)
import qualified Data.Aeson as A
import qualified Data.Aeson.Types as A
import qualified Data.ByteString as B
import Data.Char (isSpace)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, sortOn)
import qualified Data.Map.Strict as M
import Publish.Bundle
import Publish.Exec
import Publish.Types
import System.Exit (ExitCode (..))
import System.FilePath ((</>))

data Pkg = Pkg
  { pkgName :: String,
    pkgVersion :: String,
    -- | path inside the bundle
    pkgPath :: FilePath,
    pkgIntegrity :: String
  }
  deriving (Eq, Show)

-- | What the registry holds for a package version.
data PkgState = NotPublished | Same | Different String
  deriving (Eq, Show)

-- | The npm packages of a bundle, named by their package.json.
packagesIn :: Bundle -> IO (Either String [Pkg])
packagesIn bundle = do
  results <- forM [(p, a) | (p, a) <- M.toList (bundleActuals bundle), "npm/" `isPrefixOf` p, ".tgz" `isSuffixOf` p] $ \(path, actual) -> do
    member <- tarMember (bundleRoot bundle </> path) "package/package.json"
    pure $ do
      bytes <- member
      (name, version) <- parseNameVersion bytes
      integrity <- maybe (Left (path ++ " has no integrity")) Right (actualIntegrity actual)
      Right (Pkg name version path integrity)
  pure (sequence results >>= \ps -> Right (orderPackages ps))

parseNameVersion :: B.ByteString -> Either String (String, String)
parseNameVersion bytes = A.eitherDecodeStrict bytes >>= A.parseEither (A.withObject "package.json" (\o -> (,) <$> o A..: "name" <*> o A..: "version"))

-- | Platform packages first, then the core, then lawspec itself.
orderPackages :: [Pkg] -> [Pkg]
orderPackages = sortOn (\p -> (rank (pkgName p), pkgName p))
  where
    rank :: String -> Int
    rank n
      | n == "lawspec" = 2
      | n == "@goforgedev/core" = 1
      | otherwise = 0

-- | The registry's integrity for the version (Nothing when unpublished)
-- against the local one.
decidePackage :: Pkg -> Maybe String -> PkgState
decidePackage _ Nothing = NotPublished
decidePackage pkg (Just remote)
  | remote == pkgIntegrity pkg = Same
  | otherwise = Different remote

decideNpm :: [(Pkg, PkgState)] -> Decision
decideNpm states
  | not (null different) =
      Refused "NPM_VERSION_MISMATCH" (unwords [pkgName p ++ "@" ++ pkgVersion p ++ " is published with " ++ r ++ ", the bundle has " ++ pkgIntegrity p | (p, Different r) <- states])
  | null todo = AlreadyPublished ("all " ++ show (length states) ++ " packages published, integrity matches")
  | otherwise =
      NeedsPublish ("publish " ++ unwords (map (\p -> pkgName p ++ "@" ++ pkgVersion p) todo) ++ (if null states' then "" else "; " ++ show (length states') ++ " already published"))
  where
    different = [() | (_, Different _) <- states]
    todo = [p | (p, NotPublished) <- states]
    states' = [p | (p, Same) <- states]

registry :: IO String
registry = envOr "LAWSPEC_PUBLISH_NPM_REGISTRY" "https://registry.npmjs.org"

-- | @npm view name\@version dist.integrity@: Nothing when the registry has
-- no such version.
viewIntegrity :: String -> Pkg -> IO (Either String (Maybe String))
viewIntegrity reg pkg = do
  (code, out, err) <- run Nothing "npm" ["view", pkgName pkg ++ "@" ++ pkgVersion pkg, "dist.integrity", "--registry", reg]
  pure $ case code of
    ExitSuccess -> Right (case filter (not . null) (map (filter (not . isSpace)) (lines out)) of
      v : _ -> Just v
      [] -> Nothing)
    ExitFailure _
      | "E404" `isInfixOf` err || "404" `isInfixOf` err -> Right Nothing
      | otherwise -> Left ("npm view " ++ pkgName pkg ++ "@" ++ pkgVersion pkg ++ " failed: " ++ filter (/= '\n') (take 300 err))

npmChannel :: Maybe Bundle -> Channel
npmChannel bundle = Channel Npm decide publish
  where
    states = case bundle of
      Nothing -> pure (Left "no bundle")
      Just b -> do
        reg <- registry
        found <- packagesIn b
        case found of
          Left e -> pure (Left e)
          Right pkgs -> do
            rs <- forM pkgs $ \p -> do
              v <- viewIntegrity reg p
              pure (fmap (\r -> (p, decidePackage p r)) v)
            pure (sequence rs)
    decide = do
      s <- states
      pure $ case (bundle, s) of
        (Nothing, _) -> Refused "NO_BUNDLE" "no bundle with the npm packages"
        (_, Left e) -> Refused "NPM_REGISTRY_ERROR" e
        (_, Right ss)
          | length ss < 10 -> Refused "NPM_PACKAGES_MISSING" ("the bundle has " ++ show (length ss) ++ " npm packages, a release has 10")
          | otherwise -> decideNpm ss
    publish = case bundle of
      Nothing -> pure (Left ("NO_BUNDLE", "no bundle with the npm packages"))
      Just b -> do
        reg <- registry
        s <- states
        case s of
          Left e -> pure (Left ("NPM_REGISTRY_ERROR", e))
          Right ss -> go b reg [p | (p, NotPublished) <- ss] (0 :: Int)
    go _ _ [] n = pure (Right ("published " ++ show n ++ " package(s)"))
    go b reg (p : rest) n = do
      let tag = if pkgName p == "lawspec" then ["--tag", "latest"] else []
      putStrLn ("npm publish " ++ pkgName p ++ "@" ++ pkgVersion p)
      code <- runInherited Nothing [] "npm" (["publish", bundleRoot b </> pkgPath p, "--access", "public", "--registry", reg] ++ tag)
      case code of
        ExitSuccess -> go b reg rest (n + 1)
        ExitFailure c -> pure (Left ("NPM_PUBLISH_FAILED", "npm publish " ++ pkgName p ++ "@" ++ pkgVersion p ++ " exited " ++ show c ++ "; rerun to continue"))
