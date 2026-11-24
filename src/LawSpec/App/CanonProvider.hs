-- | Which Canon a host runs, decided here, the same way for every host.
-- A host only reports what it found (a 'CanonFound': the bundle
-- LAWSPEC_CANON names, a native @goforgedev/canon-<platform>@ package or
-- the platform to download one for, the @node@ on its PATH with its
-- version, a ricestax package or the cache to download one into); 'chooseCanon'
-- picks one 'CanonProvider':
--
-- 1. 'NativeBundle': an explicit bundle, else an installed native package,
--    else this release's native package for the platform, when this build
--    records its digest.
-- 2. 'NodeHosted': the ricestax npm package (the WASM form of Canon with
--    GHC JS-FFI glue) run through Node 22 or newer, installed or
--    downloaded.
-- 3. 'Unavailable', with the reason (a platform with no native Canon and no
--    Node 22+ is told so in words that name the fix).
--
-- The choice is pure and holds no I/O; "LawSpec.App.CanonDownload" fetches
-- what the plan says is missing, and lawspec doctor prints the choice and
-- its reason. Trust boundary: both downloaded packages are checked against
-- SHA-256 digests this build records (native in "LawSpec.App.CanonPackages",
-- ricestax here); an installed package or explicit bundle is the host's and
-- the user's to vouch for.
-- ref:DEC-native-canon
module LawSpec.App.CanonProvider
  ( CanonFound (..),
    NativeOffer (..),
    RicestaxOffer (..),
    CanonProvider (..),
    CanonPlan (..),
    chooseCanon,
    providerName,
    planProvider,
    planReason,
    nodeMajor,
    minimumNode,
    nativeExecutable,
    ricestaxVersion,
    ricestaxDigest,
    ricestaxPackageUrl,
  )
where

import Data.Char (isDigit)

-- | Everything a host reports about Canon. @foundOs@ is the host's
-- operating system as Node names it (@darwin@, @linux@, @win32@) or as Go
-- does (@windows@).
data CanonFound = CanonFound
  { foundOs :: String,
    foundExplicit :: Maybe FilePath,
    foundNative :: NativeOffer,
    foundNode :: Maybe (FilePath, String),
    foundRicestax :: RicestaxOffer
  }
  deriving (Eq, Show)

-- | The native package a host can offer: none for its platform, the
-- directory of one it has installed, or the platform (and the cache) to
-- download it for.
data NativeOffer
  = NoNative
  | NativeInstalled FilePath
  | NativeDownloadable String FilePath
  deriving (Eq, Show)

-- | The ricestax package a host can offer: none, an installed package
-- directory, or the cache to download this release's package into.
data RicestaxOffer
  = NoRicestax
  | RicestaxInstalled FilePath
  | RicestaxDownloadable FilePath
  deriving (Eq, Show)

-- | The Canon a project command runs. The bundle's directory holds
-- @canon@ (@canon.exe@ on Windows) and @presets@; the Node-hosted form
-- names the ricestax package directory and the node program.
data CanonProvider
  = NativeBundle FilePath
  | NodeHosted FilePath FilePath
  | Unavailable String
  deriving (Eq, Show)

-- | The choice, before anything is fetched: a provider that is ready, or
-- one whose package the core must download first.
data CanonPlan
  = Ready CanonProvider String
  | FetchNative String FilePath String
  | FetchRicestax FilePath FilePath String
  deriving (Eq, Show)

-- | The oldest Node that runs ricestax.
minimumNode :: Integer
minimumNode = 22

-- | The major version of a version string such as @v22.3.0@.
nodeMajor :: String -> Maybe Integer
nodeMajor text = case span isDigit (dropV text) of
  (digits@(_ : _), _) -> Just (read digits)
  _ -> Nothing
  where
    dropV ('v' : rest) = rest
    dropV other = other

-- | The name of the native executable in a bundle.
nativeExecutable :: String -> String
nativeExecutable os = if windows os then "canon.exe" else "canon"

windows :: String -> Bool
windows os = os `elem` ["win32", "windows"]

-- | Choose a provider. The first argument says whether this build records a
-- usable digest to download the native package for a platform.
chooseCanon :: (String -> Bool) -> CanonFound -> CanonPlan
chooseCanon recorded found = case (foundExplicit found, foundNative found) of
  (Just bundle, _) -> Ready (NativeBundle bundle) "the bundle LAWSPEC_CANON names"
  (_, NativeInstalled bundle) -> Ready (NativeBundle bundle) "the installed @goforgedev/canon package for this platform"
  (_, NativeDownloadable platform cache)
    | recorded platform ->
        FetchNative platform cache ("this release's @goforgedev/canon-" ++ platform ++ " package, downloaded on first use")
  _ -> nodeHosted
  where
    nodeHosted = case foundNode found of
      Nothing -> unavailable "node is not on PATH"
      Just (program, version) -> case nodeMajor version of
        Just major
          | major >= minimumNode -> case foundRicestax found of
              RicestaxInstalled directory ->
                Ready (NodeHosted directory program) ("no native Canon for this platform; the installed ricestax package through node " ++ version)
              RicestaxDownloadable cache ->
                FetchRicestax cache program ("no native Canon for this platform; ricestax " ++ ricestaxVersion ++ " downloaded on first use, through node " ++ version)
              NoRicestax -> unavailable "no ricestax package is installed and there is no cache to download it into"
          | otherwise -> unavailable ("node " ++ version ++ " is older than " ++ show minimumNode)
        Nothing -> unavailable ("node reported the version " ++ show version)
    unavailable why
      | windows (foundOs found) = Ready (Unavailable ("Canon on Windows needs Node " ++ show minimumNode ++ "+ (or WSL): " ++ why)) why
      | otherwise = Ready (Unavailable ("No native Canon for this platform, and Canon through ricestax needs Node " ++ show minimumNode ++ "+: " ++ why ++ ". Set LAWSPEC_CANON to a Canon bundle, or CANON to a canon executable.")) why

-- | The provider a plan leads to; a fetch plan's package paths are known
-- only once fetched, so these name the provider's kind.
planProvider :: CanonPlan -> String
planProvider (Ready provider _) = providerName provider
planProvider (FetchNative {}) = "native"
planProvider (FetchRicestax {}) = "node"

providerName :: CanonProvider -> String
providerName (NativeBundle _) = "native"
providerName (NodeHosted _ _) = "node"
providerName (Unavailable _) = "unavailable"

-- | Why the plan is what it is.
planReason :: CanonPlan -> String
planReason (Ready (Unavailable message) _) = message
planReason (Ready _ why) = why
planReason (FetchNative _ _ why) = why
planReason (FetchRicestax _ _ why) = why

-- | The ricestax release Canon is run from where there is no native
-- package, and its npm tarball's SHA-256 (the registry's bytes, as for the
-- native packages).
ricestaxVersion :: String
ricestaxVersion = "0.4.3"

ricestaxDigest :: String
ricestaxDigest = "7ef05d46ccba746b22abe7c16cb39be45e04e0ddcf16e93cc6caac87a9993c84"

-- | The tarball URL npm gives the unscoped package's version.
ricestaxPackageUrl :: String -> String
ricestaxPackageUrl registry = stripSlashes registry ++ "/ricestax/-/ricestax-" ++ ricestaxVersion ++ ".tgz"
  where
    stripSlashes = reverse . dropWhile (== '/') . reverse
