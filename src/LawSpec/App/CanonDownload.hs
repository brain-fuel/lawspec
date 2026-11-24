-- | The Canon for a host that ships none (the Go host, whose module would
-- otherwise carry four executables of some 45 MB each): the core downloads
-- this release's @goforgedev/canon-<platform> npm tarball, the package
-- tools/package-canon.sh packs from the Canon bundle and the Node host
-- installs, checks it against the SHA-256 this build records
-- ("LawSpec.App.CanonPackages"), and unpacks it into the host's cache
-- directory, where later runs find it. The host only names its platform and
-- cache directory; the URL, the digest, the check and the unpacking are
-- here.
--
-- Nothing is downloaded until a command needs Canon: lawspec project init or
-- adopt in a project without canon.yaml, and status or validate without
-- CANON. A tarball whose digest differs from the recorded one, or a
-- platform this build records no digest for, is refused before anything is
-- unpacked. LAWSPEC_CANON_REGISTRY names another HTTPS registry (a mirror);
-- the recorded digest still applies, so it
-- changes where the bytes come from, never which bytes run.
--
-- Trust boundary: the cache entry is checked on reuse by its marker (the
-- tarball digest it was unpacked from, which must be this build's) and the
-- executable's size, not by hashing the executable again; an entry that
-- fails either is downloaded again. The cache directory is the user's, as
-- Go's module cache is.
-- ref:DEC-native-canon
module LawSpec.App.CanonDownload
  ( resolveCanon,
    downloadCanon,
    canonPackageUrl,
    defaultRegistry,
    downloadRicestaxFrom,
    reportedProvider,
    canonDoctorRow,
  )
where

import Control.Monad (unless, when)
import Data.Maybe (listToMaybe)
import Data.Version (showVersion)
import LawSpec.App.CanonPackages (canonPackageDigests, canonPackagesVersion)
import LawSpec.App.CanonProvider
import LawSpec.App.Command
import LawSpec.App.Json (Json (..))
import LawSpec.App.Files (atomicWrite, readOptional)
import LawSpec.App.Packages (archiveEntries, download, freshDirectory, renameInto)
import LawSpec.App.Project (environment)
import LawSpec.Archive.Tar (Unpacked (..))
import LawSpec.Digest (digest, digestHex)
import LawSpec.Host.Effect
import LawSpec.Host.Path (join, takeDirectory)
import Paths_lawspec (version)

-- | The Canon a project command runs: the one the host ships, or this
-- release's package, downloaded into the host's cache when it is not there
-- already.
resolveCanon :: (Monad m) => CanonSource -> Command m CanonTool
resolveCanon (CanonShipped tool) = pure tool
resolveCanon (CanonDownload platform cache) =
  downloadCanon (canonPackagesVersion, canonPackageDigests) (showVersion version) platform cache
resolveCanon (CanonReported found) = resolveReported found

-- | The npm registry the packages are published to.
defaultRegistry :: String
defaultRegistry = "https://registry.npmjs.org"

-- | The tarball URL npm gives a scoped package's version.
canonPackageUrl :: String -> String -> String -> String
canonPackageUrl registry platform release =
  stripSlashes registry ++ "/@goforgedev/canon-" ++ platform ++ "/-/canon-" ++ platform ++ "-" ++ release ++ ".tgz"
  where
    stripSlashes = reverse . dropWhile (== '/') . reverse

-- | 'resolveCanon' with the recorded digests (the version they were packed
-- for and each platform's) and the running release given, so tests can
-- name their own.
downloadCanon :: (Monad m) => (String, [(String, String)]) -> String -> String -> FilePath -> Command m CanonTool
downloadCanon (recordedVersion, digests) release platform cache = do
  unless (platform `elem` map fst digests) $
    failWith ("No Canon is published for " ++ platform ++ "; set CANON to a canon executable, or give the host a Canon bundle.")
  expected <- case lookup platform digests of
    Just value | recordedVersion == release, hex64 value -> pure value
    _ ->
      failWith
        ( "This build of LawSpec "
            ++ release
            ++ " records no digest for @goforgedev/canon-"
            ++ platform
            ++ ", so it does not download Canon; set CANON to a canon executable, or give the host a Canon bundle."
        )
  registry <- registryFor
  let root = join cache "canon"
      parent = join root release
      directory = join parent platform
      executable = join directory "canon"
      tool = CanonTool [executable] (join directory "presets")
  grantWrite [root]
  fetchPackage
    Package
      { packageName = "Canon",
        packageItem = "canon executable",
        packageUrl = canonPackageUrl registry platform release,
        packageDigest = expected,
        packageParent = parent,
        packageDirectory = directory,
        packageExecutable = executable,
        packagePrefix = ".canon-" ++ platform ++ "-"
      }
  grantRead [directory]
  pure tool
  where
    hex64 text = length text == 64 && all (`elem` ("0123456789abcdef" :: String)) text

-- | The registry LAWSPEC_CANON_REGISTRY names, else npm's.
registryFor :: (Monad m) => Command m String
registryFor = maybe defaultRegistry (\value -> if null value then defaultRegistry else value) <$> environment "LAWSPEC_CANON_REGISTRY"

-- | An npm tarball to unpack into the cache: what it is called in
-- messages, its URL and the digest it must have, where it goes, and the
-- file whose presence and size the cache entry is checked by.
data Package = Package
  { packageName :: String,
    packageItem :: String,
    packageUrl :: String,
    packageDigest :: String,
    packageParent :: FilePath,
    packageDirectory :: FilePath,
    packageExecutable :: FilePath,
    packagePrefix :: String
  }

-- | Make sure the package is unpacked in the cache, downloading and
-- verifying it when the entry is missing or fails its marker.
fetchPackage :: (Monad m) => Package -> Command m ()
fetchPackage package = do
  let Package {packageName = name, packageItem = item, packageUrl = url, packageDigest = expected, packageParent = parent, packageDirectory = directory, packageExecutable = executable} = package
      marker = directory ++ ".sha256"
  reusable <- verified marker executable expected
  unless reusable $ do
    -- A stale or damaged entry goes first; the marker with it, so a failure
    -- below never leaves an entry that looks verified.
    _ <- effectOr (Remove NotRecursive marker)
    _ <- effectOr (Remove Recursive directory)
    bytes <- download url
    let actual = digestHex (digest bytes)
    when (actual /= expected) $
      failWith (name ++ " package SHA-256 mismatch: " ++ url ++ " is " ++ actual ++ ", but this build of LawSpec records " ++ expected)
    effect (nodeFailure "mkdir" parent) (MakeDirectories Nothing parent)
    staging <- freshDirectory parent (packagePrefix package)
    outcome <-
      recover
        ( Right <$> do
            archiveEntries bytes staging >>= mapM_ place
            -- npm packs a package's files under package/.
            renameInto [AlreadyExists, DirectoryNotEmpty] (join staging "package") directory
        )
        (pure . Left)
    _ <- removeCreated Recursive staging
    either abort pure outcome
    size <- executableSize executable
    case size of
      Just bytes' -> atomicWrite marker (expected ++ " " ++ show bytes' ++ "\n") False
      Nothing -> failWith ("The " ++ name ++ " package from " ++ url ++ " holds no " ++ item)
    placed <- verified marker executable expected
    unless placed (failWith ("The " ++ name ++ " unpacked from " ++ url ++ " does not match its marker"))
  where
    place = \case
      MakeDirectory path' bits -> effect (nodeFailure "mkdir" path') (MakeDirectories (Just bits) path')
      MakeFile path' bits bytes -> effect (nodeFailure "open" path') (WriteFile Replace (Just bits) path' bytes)

-- | The ricestax package for the Node-hosted provider: this release's
-- npm tarball, unpacked under @<cache>/ricestax/<version>@. Returns the
-- package directory.
downloadRicestax :: (Monad m) => String -> FilePath -> Command m FilePath
downloadRicestax = downloadRicestaxFrom ricestaxDigest

-- | 'downloadRicestax' with the recorded digest given, so tests can name
-- their own.
downloadRicestaxFrom :: (Monad m) => String -> String -> FilePath -> Command m FilePath
downloadRicestaxFrom expected registry' cache = do
  registry <- if null registry' then registryFor else pure registry'
  let root = join cache "ricestax"
      directory = join root ricestaxVersion
  grantWrite [root]
  fetchPackage
    Package
      { packageName = "ricestax",
        packageItem = "ricestax command",
        packageUrl = ricestaxPackageUrl registry,
        packageDigest = expected,
        packageParent = root,
        packageDirectory = directory,
        packageExecutable = join directory "bin/ricestax.mjs",
        packagePrefix = ".ricestax-"
      }
  grantRead [directory]
  pure directory

-- | The Canon a host's report leads to: the plan "LawSpec.App.CanonProvider"
-- chose, with what it needs downloaded, as a runnable tool.
resolveReported :: (Monad m) => CanonFound -> Command m CanonTool
resolveReported found = do
  provider <- reportedProvider found
  case provider of
    NativeBundle directory -> pure (CanonTool [join directory (nativeExecutable (foundOs found))] (join directory "presets"))
    NodeHosted ricestax node -> pure (CanonTool [node, join ricestax "bin/ricestax.mjs", "canon"] (join ricestax "presets"))
    Unavailable message -> failWith message

-- | The provider for a report, downloading the package its plan names.
reportedProvider :: (Monad m) => CanonFound -> Command m CanonProvider
reportedProvider found = case chooseCanon recordedNative found of
  Ready provider _ -> pure provider
  FetchNative platform cache _ -> do
    tool <- downloadCanon (canonPackagesVersion, canonPackageDigests) (showVersion version) platform cache
    pure (NativeBundle (maybe cache takeDirectory (listToMaybe (canonCommand tool))))
  FetchRicestax cache node _ -> (`NodeHosted` node) <$> downloadRicestax "" cache

-- | Whether this build records a digest it will download a platform's
-- native package against.
recordedNative :: String -> Bool
recordedNative platform = canonPackagesVersion == showVersion version && maybe False hex64 (lookup platform canonPackageDigests)
  where
    hex64 text = length text == 64 && all (`elem` ("0123456789abcdef" :: String)) text

-- | A cache entry this build may run: its marker names the expected tarball
-- digest and the size the executable had when it was unpacked.
verified :: (Monad m) => FilePath -> FilePath -> String -> Command m Bool
verified marker executable expected = do
  recorded <- readOptional marker
  case words <$> recorded of
    Just [digest', size] | digest' == expected -> do
      actual <- executableSize executable
      pure (fmap show actual == Just size)
    _ -> pure False

-- | The size of a regular file, if there is one.
executableSize :: (Monad m) => FilePath -> Command m (Maybe Integer)
executableSize path' =
  effectOr (Stat NoFollow path') >>= \case
    Right status | statusKind status == FileKind -> pure (Just (statusSize status))
    _ -> pure Nothing

-- | The Canon row of lawspec doctor: the provider the core chose from what
-- the host reported, and why. Nothing is downloaded to say so; a provider
-- that is still to be fetched says that. Unavailable is reported as a
-- fact, not a failure, since Canon is only needed by lawspec project.
canonDoctorRow :: CanonSource -> Json
canonDoctorRow source = JObject [("target", JString "canon"), ("ok", JBool True), ("provider", JString name), ("detail", JString ("Canon provider: " ++ name ++ " (" ++ why ++ ")"))]
  where
    (name, why) = case source of
      CanonShipped tool -> (if length (canonCommand tool) > 1 then "node" else "native", "reported by the host: " ++ unwords (canonCommand tool))
      CanonDownload platform _ -> ("native", "this release's @goforgedev/canon-" ++ platform ++ " package, downloaded on first use")
      CanonReported found ->
        let plan = chooseCanon recordedNative found
         in (planProvider plan, planReason plan)
