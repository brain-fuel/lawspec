-- | The release bundle (tools/release-bundle.sh): its manifest, and the
-- verification publish performs before it uses any byte. A bundle is
-- untrusted data until every file matches manifest.json and every file with
-- a record committed at the release tag matches that record.
module Publish.Bundle
  ( Entry (..),
    Manifest (..),
    Actual (..),
    Bundle (..),
    Records (..),
    RecFile (..),
    parseManifest,
    encodeManifest,
    verifyManifest,
    manifestShapeProblems,
    assetNameOf,
    entryFor,
    parseRecords,
    verifyRecords,
    loadRecords,
    scanFiles,
    verifyBundle,
    channelOfPath,
  )
where

import Control.Monad (forM)
import qualified Data.Aeson as A
import qualified Data.Aeson.Key as K
import qualified Data.Aeson.KeyMap as KM
import qualified Data.Aeson.Types as A
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Char8 as BC
import Data.List (isPrefixOf, isSuffixOf, sort)
import qualified Data.Map.Strict as M
import Publish.Exec
import System.Directory (doesDirectoryExist, doesFileExist, getFileSize, listDirectory)
import System.FilePath (takeFileName, (</>))

data Entry = Entry
  { entryPath :: FilePath,
    entrySha256 :: String,
    entrySize :: Integer,
    entryChannel :: String,
    -- | the file's name as a release asset: flat and unique, derived from
    -- the path (see 'assetNameOf')
    entryAsset :: String
  }
  deriving (Eq, Show)

-- | A release asset's name for a bundle path: GitHub assets are flat, so
-- the directory separators become dots (@npm/a.tgz@ is @npm.a.tgz@).
assetNameOf :: FilePath -> String
assetNameOf = map (\c -> if c == '/' then '.' else c)

-- | The manifest entry of a file.
entryFor :: FilePath -> String -> Integer -> Entry
entryFor path sha size = Entry path sha size (channelOfPath path) (assetNameOf path)

data Manifest = Manifest
  { manifestVersion :: String,
    manifestCommit :: String,
    manifestFiles :: [Entry]
  }
  deriving (Eq, Show)

-- | What is actually on disk for one bundle file.
data Actual = Actual
  { actualSha256 :: String,
    actualSize :: Integer,
    -- | npm's @sha512-@ value, for the npm packages
    actualIntegrity :: Maybe String,
    -- | host-core.wasm's SHA-256, for @goforgedev/core
    actualCoreSha256 :: Maybe String
  }
  deriving (Eq, Show)

-- | A verified bundle directory: its root, manifest and the files' digests.
data Bundle = Bundle
  { bundleRoot :: FilePath,
    bundleManifest :: Manifest,
    bundleActuals :: M.Map FilePath Actual
  }
  deriving (Show)

parseManifest :: B.ByteString -> Either String Manifest
parseManifest bytes = A.eitherDecodeStrict bytes >>= A.parseEither parser
  where
    parser = A.withObject "manifest" $ \o -> do
      version <- o A..: "version"
      commit <- o A..: "commit"
      files <- o A..: "files" >>= mapM entry
      pure (Manifest version commit files)
    -- A manifest from before release assets were per file names none; the
    -- name is then the derived one.
    entry = A.withObject "file" $ \o -> do
      path <- o A..: "path"
      Entry path <$> o A..: "sha256" <*> o A..: "size" <*> o A..: "channel" <*> (o A..:? "asset" A..!= assetNameOf path)

encodeManifest :: Manifest -> BL.ByteString
encodeManifest m =
  A.encode $
    A.object
      [ "version" A..= manifestVersion m,
        "commit" A..= manifestCommit m,
        "files"
          A..= [ A.object ["path" A..= entryPath e, "sha256" A..= entrySha256 e, "size" A..= entrySize e, "channel" A..= entryChannel e, "asset" A..= entryAsset e]
               | e <- manifestFiles m
               ]
      ]

-- | The channel a bundle path belongs to: its first directory.
channelOfPath :: FilePath -> String
channelOfPath = takeWhile (/= '/')

-- | Every manifest entry must be on disk with its digest and size, no file
-- may be on disk that the manifest does not list, and the manifest must be
-- for this version and the tag's commit, with safe, channel-consistent paths.
verifyManifest :: String -> String -> Manifest -> M.Map FilePath Actual -> [String]
verifyManifest version commit manifest actuals =
  manifestShapeProblems version commit manifest
    ++ concatMap actualProblems (manifestFiles manifest)
    ++ [ "file not in manifest.json: " ++ p
       | p <- M.keys actuals,
         p `notElem` map entryPath (manifestFiles manifest)
       ]
  where
    actualProblems e = case M.lookup (entryPath e) actuals of
      Nothing -> ["missing file " ++ entryPath e]
      Just a ->
        [ "size of " ++ entryPath e ++ " is " ++ show (actualSize a) ++ ", manifest says " ++ show (entrySize e)
        | actualSize a /= entrySize e
        ]
          ++ [ "SHA-256 of " ++ entryPath e ++ " is " ++ actualSha256 a ++ ", manifest says " ++ entrySha256 e
             | actualSha256 a /= entrySha256 e
             ]

-- | What a manifest must satisfy before any file is fetched or written: it
-- is for this version and the tag's commit, every path is safe and in its
-- channel's directory, and every asset name is the path's flat name, unique
-- and not the manifest's own.
manifestShapeProblems :: String -> String -> Manifest -> [String]
manifestShapeProblems version commit manifest =
  [ "manifest.json is for version " ++ manifestVersion manifest ++ ", not " ++ version
  | manifestVersion manifest /= version
  ]
    ++ [ "manifest.json was built at commit " ++ manifestCommit manifest ++ ", but v" ++ version ++ " is " ++ commit
       | manifestCommit manifest /= commit
       ]
    ++ concatMap entryProblems (manifestFiles manifest)
    ++ [ "duplicate manifest entry " ++ p
       | (p, n) <- M.toList (M.fromListWith (+) [(entryPath e, 1 :: Int) | e <- manifestFiles manifest]),
         n > 1
       ]
    ++ [ "duplicate asset name " ++ a
       | (a, n) <- M.toList (M.fromListWith (+) [(entryAsset e, 1 :: Int) | e <- manifestFiles manifest]),
         n > 1
       ]
  where
    entryProblems e =
      [ "unsafe manifest path " ++ entryPath e ++ " (" ++ why ++ ")"
      | Just why <- [unsafePath (entryPath e)]
      ]
        ++ [ "manifest channel " ++ entryChannel e ++ " does not match the directory of " ++ entryPath e
           | entryChannel e /= channelOfPath (entryPath e)
           ]
        ++ [ "asset name " ++ entryAsset e ++ " of " ++ entryPath e ++ " is not " ++ assetNameOf (entryPath e)
           | entryAsset e /= assetNameOf (entryPath e)
           ]
        ++ ["asset name manifest.json is reserved (" ++ entryPath e ++ ")" | entryAsset e == "manifest.json"]
    unsafePath p
      | null p = Just "empty"
      | "/" `isPrefixOf` p = Just "absolute"
      | ".." `elem` splitSlash p = Just "leaves the bundle"
      | otherwise = Nothing
    splitSlash s = case break (== '/') s of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitSlash rest

-- | One committed package record.
data RecFile = RecFile
  { recVersion :: String,
    recFile :: String,
    recIntegrity :: String
  }
  deriving (Eq, Show)

-- | The records committed at the release tag.
data Records = Records
  { -- | component/canon-packages.json, by platform
    recCanon :: M.Map String RecFile,
    -- | component/native-packages.json, by platform
    recNative :: M.Map String RecFile,
    -- | src/LawSpec/App/CanonPackages.hs: its version and SHA-256 by platform
    recCanonVersion :: String,
    recCanonSha256 :: M.Map String String,
    -- | hosts/go/internal/core/pin.go
    recPinVersion :: String,
    recPinSha256 :: String
  }
  deriving (Eq, Show)

parseRecords :: B.ByteString -> B.ByteString -> String -> String -> Either String Records
parseRecords canonJson nativeJson haskell pin = do
  canon <- packages "component/canon-packages.json" canonJson
  native <- packages "component/native-packages.json" nativeJson
  version <- maybe (Left "src/LawSpec/App/CanonPackages.hs has no canonPackagesVersion") Right (quotedAfter "canonPackagesVersion =" (lines haskell))
  let digests = M.fromList [(p, d) | line <- dropWhile (not . ("canonPackageDigests =" `isPrefixOf`)) (lines haskell), [p, d] <- [quotes line]]
  pinVersion <- maybe (Left "hosts/go/internal/core/pin.go has no Version") Right (quotedAfter "const Version =" (lines pin))
  pinSha <- maybe (Left "hosts/go/internal/core/pin.go has no SHA256") Right (quotedAfter "const SHA256 =" (lines pin))
  pure (Records canon native version digests pinVersion pinSha)
  where
    packages what bytes = do
      value <- either (\e -> Left (what ++ ": " ++ e)) Right (A.eitherDecodeStrict bytes)
      case value of
        A.Object o -> fmap M.fromList $ forM (KM.toList o) $ \(k, v) ->
          case A.parseEither (A.withObject "package" (\p -> RecFile <$> p A..: "version" <*> p A..: "file" <*> p A..: "integrity")) v of
            Right r -> Right (K.toString k, r)
            Left e -> Left (what ++ ": " ++ K.toString k ++ ": " ++ e)
        _ -> Left (what ++ " is not an object")
    quotes line = case break (== '"') line of
      (_, []) -> []
      (_, _ : rest) -> let (q, after) = break (== '"') rest in q : quotes (drop 1 after)
    quotedAfter prefix ls = case [q | l <- ls, prefix `isPrefixOf` l, q : _ <- [quotes l]] of
      q : _ -> Just q
      [] -> Nothing

-- | Every npm package a record names must be in the bundle with the
-- recorded integrity (and SHA-256, for the Canon packages), and the core
-- package must hold the core the Go host pins.
verifyRecords :: String -> Records -> M.Map FilePath Actual -> [String]
verifyRecords version records actuals =
  concat [recordProblems "component/canon-packages.json" True p r | (p, r) <- M.toList (recCanon records)]
    ++ concat [recordProblems "component/native-packages.json" False p r | (p, r) <- M.toList (recNative records)]
    ++ [ "src/LawSpec/App/CanonPackages.hs is for " ++ recCanonVersion records ++ ", not " ++ version
       | recCanonVersion records /= version
       ]
    ++ [ "hosts/go/internal/core/pin.go is for " ++ recPinVersion records ++ ", not " ++ version
       | recPinVersion records /= version
       ]
    ++ coreProblems
    ++ [ "npm package not named by any committed record: " ++ p
       | p <- M.keys actuals,
         let name = takeFileName p,
         "npm/" `isPrefixOf` p,
         "goforgedev-canon-" `isPrefixOf` name || "goforgedev-compiler-" `isPrefixOf` name,
         p `notElem` recorded
       ]
  where
    recorded = ["npm/" ++ recFile r | r <- M.elems (recCanon records) ++ M.elems (recNative records)]
    recordProblems source withSha platform r =
      [source ++ ": " ++ platform ++ " is for " ++ recVersion r ++ ", not " ++ version | recVersion r /= version]
        ++ case M.lookup ("npm/" ++ recFile r) actuals of
          Nothing -> ["missing " ++ recFile r ++ " (recorded in " ++ source ++ ")"]
          Just a ->
            [ recFile r ++ " has integrity " ++ show (actualIntegrity a) ++ ", " ++ source ++ " records " ++ recIntegrity r
            | actualIntegrity a /= Just (recIntegrity r)
            ]
              ++ if withSha then shaProblems platform r a else []
    shaProblems platform r a = case M.lookup platform (recCanonSha256 records) of
      Nothing -> ["src/LawSpec/App/CanonPackages.hs records no digest for " ++ platform]
      Just "" -> ["src/LawSpec/App/CanonPackages.hs records an empty digest for " ++ platform]
      Just d
        | d /= actualSha256 a ->
            [recFile r ++ " has SHA-256 " ++ actualSha256 a ++ ", src/LawSpec/App/CanonPackages.hs records " ++ d]
        | otherwise -> []
    corePath = "npm/goforgedev-core-" ++ version ++ ".tgz"
    coreProblems = case M.lookup corePath actuals of
      Nothing -> ["missing goforgedev-core-" ++ version ++ ".tgz"]
      Just a -> case actualCoreSha256 a of
        Nothing -> ["goforgedev-core-" ++ version ++ ".tgz holds no package/host-core.wasm"]
        Just d
          | d /= recPinSha256 records ->
              ["the core in goforgedev-core-" ++ version ++ ".tgz has SHA-256 " ++ d ++ ", hosts/go/internal/core/pin.go pins " ++ recPinSha256 records]
          | otherwise -> []

-- | The records at tag @v<version>@, read with @git show@.
loadRecords :: FilePath -> String -> IO (Either String Records)
loadRecords repository version = do
  let tag = "v" ++ version
      show' path = runChecked (Just repository) "git" ["show", tag ++ ":" ++ path]
  canon <- show' "component/canon-packages.json"
  native <- show' "component/native-packages.json"
  haskell <- show' "src/LawSpec/App/CanonPackages.hs"
  pin <- show' "hosts/go/internal/core/pin.go"
  pure $ do
    c <- canon
    n <- native
    h <- haskell
    p <- pin
    parseRecords (BC.pack c) (BC.pack n) h p

-- | Every file under a directory except manifest.json, with its digests.
scanFiles :: FilePath -> IO (M.Map FilePath Actual)
scanFiles root = do
  files <- walk ""
  fmap M.fromList $ forM (sort files) $ \relative -> do
    let path = root </> relative
    sha <- sha256File path
    size <- getFileSize path
    integrity <-
      if "npm/" `isPrefixOf` relative && ".tgz" `isSuffixOf` relative
        then Just <$> integrityFile path
        else pure Nothing
    core <-
      if "npm/goforgedev-core-" `isPrefixOf` relative
        then do
          member <- tarMember path "package/host-core.wasm"
          pure (either (const Nothing) (Just . sha256Bytes) member)
        else pure Nothing
    pure (relative, Actual sha size integrity core)
  where
    walk prefix = do
      names <- listDirectory (root </> prefix)
      fmap concat $ forM (sort names) $ \name -> do
        let relative = if null prefix then name else prefix ++ "/" ++ name
        isDir <- doesDirectoryExist (root </> relative)
        if isDir
          then walk relative
          else do
            isFile <- doesFileExist (root </> relative)
            pure [relative | isFile, relative /= "manifest.json"]

-- | Read, scan and verify a bundle directory against its manifest and the
-- records. Every problem is reported.
verifyBundle :: String -> String -> Records -> FilePath -> IO (Either [String] Bundle)
verifyBundle version commit records root = do
  present <- doesFileExist (root </> "manifest.json")
  if not present
    then pure (Left ["no manifest.json in " ++ root])
    else do
      bytes <- B.readFile (root </> "manifest.json")
      case parseManifest bytes of
        Left e -> pure (Left ["manifest.json: " ++ e])
        Right manifest -> do
          actuals <- scanFiles root
          let problems = verifyManifest version commit manifest actuals ++ verifyRecords version records actuals
          pure (if null problems then Right (Bundle root manifest actuals) else Left problems)
