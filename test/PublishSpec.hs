-- | The publish orchestrator (lawspec-dev publish): version resolution, the
-- bundle source order, manifest and record verification, each channel's
-- published / skip / mismatch decision against fake responses, and that
-- --check never publishes.
-- ref:DEC-local-ci-only
module PublishSpec (spec) where

import Control.Exception (throwIO)
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import qualified Data.ByteString.Lazy as BL
import qualified Data.Map.Strict as M
import Publish (Options (..), parseOptions, summaryTable)
import Publish.Ax
import Publish.Bundle
import Publish.Exec
import Publish.GitHub
import Publish.Go
import Publish.Maven
import Publish.Npm
import Publish.Pypi
import Publish.Source
import Publish.Types
import Publish.Version
import System.Directory (createDirectoryIfMissing)
import System.Environment (lookupEnv, setEnv, unsetEnv)
import Control.Exception (finally)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)
import Test.Hspec

lsRemote :: String
lsRemote =
  unlines
    [ "aaa\trefs/tags/v0.9.0",
      "bbb\trefs/tags/v0.36.2",
      "ccc\trefs/tags/v0.36.3",
      "ddd\trefs/tags/v0.36.3^{}",
      "eee\trefs/tags/hosts/go/v0.37.0",
      "fff\trefs/tags/hosts/go/v0.37.0^{}",
      "123\trefs/tags/v0.37.0-rc1",
      "999\trefs/tags/latest"
    ]

localTagsText :: String
localTagsText = "refs/tags/v0.36.3 ccc ddd\nrefs/tags/v0.36.2 bbb\nrefs/tags/v0.9.0 aaa\n"

emptyActual :: String -> Actual
emptyActual sha = Actual sha 3 Nothing Nothing

records :: Records
records =
  Records
    { recCanon = M.fromList [("linux-x64", RecFile "1.0.0" "goforgedev-canon-linux-x64-1.0.0.tgz" "sha512-canon")],
      recNative = M.fromList [("linux-x64", RecFile "1.0.0" "goforgedev-compiler-linux-x64-1.0.0-abc.tgz" "sha512-compiler")],
      recCanonVersion = "1.0.0",
      recCanonSha256 = M.fromList [("linux-x64", "canonsha")],
      recPinVersion = "1.0.0",
      recPinSha256 = "coresha"
    }

goodActuals :: M.Map FilePath Actual
goodActuals =
  M.fromList
    [ ("npm/goforgedev-canon-linux-x64-1.0.0.tgz", (emptyActual "canonsha") {actualIntegrity = Just "sha512-canon"}),
      ("npm/goforgedev-compiler-linux-x64-1.0.0-abc.tgz", (emptyActual "x") {actualIntegrity = Just "sha512-compiler"}),
      ("npm/goforgedev-core-1.0.0.tgz", (emptyActual "y") {actualIntegrity = Just "sha512-core", actualCoreSha256 = Just "coresha"}),
      ("pypi/lawspec-1.0.0.tar.gz", emptyActual "pysha")
    ]

manifestFor :: M.Map FilePath Actual -> Manifest
manifestFor actuals =
  Manifest "1.0.0" "c0ffee" [entryFor p (actualSha256 a) (actualSize a) | (p, a) <- M.toList actuals]

pkg :: String -> String -> Pkg
pkg name integrity = Pkg name "1.0.0" ("npm/" ++ name ++ ".tgz") integrity

fakeBundle :: Bundle
fakeBundle = Bundle "/nowhere" (manifestFor goodActuals) goodActuals

spec :: Spec
spec = describe "lawspec-dev publish" $ do
  describe "publish version resolution" $ do
    it "takes the highest vX.Y.Z tag by number, not by text, and ignores other tags" $
      resolveVersion Nothing lsRemote (`lookup` parseLocalTags localTagsText) `shouldBe` Right ("0.36.3", "ddd")
    it "uses an annotated tag's peeled commit" $
      lookup "0.36.3" (remoteTags lsRemote) `shouldBe` Just "ddd"
    it "accepts vX.Y.Z and X.Y.Z" $ do
      normalizeVersion "v0.36.3" `shouldBe` Right "0.36.3"
      normalizeVersion "0.36.3" `shouldBe` Right "0.36.3"
      normalizeVersion "0.36" `shouldSatisfy` either ("VERSION_INVALID" `isInfixOf`) (const False)
    it "resolves an explicit version that origin has" $
      resolveVersion (Just "0.36.2") lsRemote (`lookup` parseLocalTags localTagsText) `shouldBe` Right ("0.36.2", "bbb")
    it "refuses a version origin lacks, a tag missing locally, and a tag at another commit" $ do
      resolveVersion (Just "9.9.9") lsRemote (const Nothing) `shouldSatisfy` either ("TAG_NOT_ON_ORIGIN" `isInfixOf`) (const False)
      resolveVersion Nothing lsRemote (const Nothing) `shouldSatisfy` either ("TAG_NOT_LOCAL" `isInfixOf`) (const False)
      resolveVersion Nothing lsRemote (const (Just "other")) `shouldSatisfy` either ("TAG_COMMIT_DIFFERS" `isInfixOf`) (const False)
    it "reports a repository without release tags" $
      resolveVersion Nothing "" (const Nothing) `shouldSatisfy` either ("NO_RELEASE_TAG" `isInfixOf`) (const False)

  describe "publish options" $ do
    it "parses --version, --targets in publishing order, and --check" $
      parseOptions ["--version", "v1.2.3", "--targets", "go,npm", "--check"]
        `shouldBe` Right (Options (Just "1.2.3") [Npm, Go] True)
    it "defaults to every channel and rejects unknown ones" $ do
      fmap optTargets (parseOptions []) `shouldBe` Right [GitHub, Npm, Maven, Pypi, Go]
      parseOptions ["--targets", "cargo"] `shouldSatisfy` either ("unknown target" `isInfixOf`) (const False)
      parseOptions ["--frobnicate"] `shouldSatisfy` either ("usage" `isInfixOf`) (const False)

  describe "the Makefile's publish target" $ do
    let makeN args = do
          (code, out, _) <- readProcessWithExitCode "make" (["-n", "-s", "publish"] ++ args) ""
          pure (code, out)
    it "passes VERSION only when it is given on the command line" $ do
      (c1, o1) <- makeN ["VERSION=v1.2.3"]
      c1 `shouldBe` ExitSuccess
      o1 `shouldSatisfy` ("publish --version v1.2.3" `isInfixOf`)
      (c2, o2) <- makeN []
      c2 `shouldBe` ExitSuccess
      o2 `shouldSatisfy` ("publish" `isInfixOf`)
      o2 `shouldSatisfy` (not . ("--version" `isInfixOf`))
    it "passes TARGETS when set" $ do
      (_, o) <- makeN ["TARGETS=npm,go"]
      o `shouldSatisfy` ("--targets npm,go" `isInfixOf`)
      (_, none) <- makeN []
      none `shouldSatisfy` (not . ("--targets" `isInfixOf`))

  describe "publish bundle sources" $ do
    let source name result counter = Source name (modifyIORef counter (+ (1 :: Int)) >> pure result)
    it "uses the first source that yields a bundle and tries no later one" $ do
      counter <- newIORef 0
      chosen <-
        chooseBundle
          [ source "GitHub release" (Left "no release") counter,
            source "local" (Right fakeBundle) counter,
            source "rebuild" (Right fakeBundle) counter
          ]
      fmap fst chosen `shouldBe` Right "local"
      readIORef counter `shouldReturn` 2
    it "falls through to the rebuild when the earlier sources fail" $ do
      counter <- newIORef 0
      chosen <-
        chooseBundle
          [source "GitHub release" (Left "no release") counter, source "local" (Left "no worktree") counter, source "rebuild" (Right fakeBundle) counter]
      fmap fst chosen `shouldBe` Right "rebuild"
    it "lists every reason when no source works" $ do
      counter <- newIORef 0
      chosen <-
        chooseBundle
          [source "GitHub release" (Left "no release") counter, source "local" (Left "no worktree") counter, source "rebuild" (Left "would rebuild") counter]
      case chosen of
        Left reasons -> reasons `shouldBe` ["GitHub release: no release", "local: no worktree", "rebuild: would rebuild"]
        Right _ -> expectationFailure "expected failure"
    it "reads worktrees from the porcelain listing" $
      parseWorktrees "worktree /a\nHEAD abc\nbranch refs/heads/main\n\nworktree /b\nHEAD def\ndetached\n"
        `shouldBe` [Worktree "/a" "abc", Worktree "/b" "def"]

  describe "bundle manifest verification" $ do
    it "accepts a bundle whose files match" $
      verifyManifest "1.0.0" "c0ffee" (manifestFor goodActuals) goodActuals `shouldBe` []
    it "rejects a tampered file, a missing file, an extra file and a resized file" $ do
      let tampered = M.insert "pypi/lawspec-1.0.0.tar.gz" (emptyActual "evil") goodActuals
      verifyManifest "1.0.0" "c0ffee" (manifestFor goodActuals) tampered `shouldSatisfy` any ("SHA-256 of pypi/lawspec-1.0.0.tar.gz" `isInfixOf`)
      verifyManifest "1.0.0" "c0ffee" (manifestFor goodActuals) (M.delete "pypi/lawspec-1.0.0.tar.gz" goodActuals) `shouldSatisfy` any ("missing file" `isInfixOf`)
      verifyManifest "1.0.0" "c0ffee" (manifestFor goodActuals) (M.insert "go/extra.exe" (emptyActual "z") goodActuals) `shouldSatisfy` any ("not in manifest" `isInfixOf`)
      verifyManifest "1.0.0" "c0ffee" (manifestFor goodActuals) (M.insert "pypi/lawspec-1.0.0.tar.gz" ((emptyActual "pysha") {actualSize = 9}) goodActuals) `shouldSatisfy` any ("size of" `isInfixOf`)
    it "rejects a manifest for another version and unsafe paths" $ do
      verifyManifest "2.0.0" "c0ffee" (manifestFor goodActuals) goodActuals `shouldSatisfy` any ("manifest.json is for version" `isInfixOf`)
      let evil = (manifestFor goodActuals) {manifestFiles = [entryFor "../escape" "x" 3]}
      verifyManifest "1.0.0" "c0ffee" evil M.empty `shouldSatisfy` any ("unsafe manifest path" `isInfixOf`)
    it "rejects a bundle built at another commit than the tag" $
      verifyManifest "1.0.0" "deadbeef" (manifestFor goodActuals) goodActuals `shouldSatisfy` any ("built at commit" `isInfixOf`)
    it "names each release asset after its path, flat" $ do
      assetNameOf "npm/goforgedev-core-0.36.3.tgz" `shouldBe` "npm.goforgedev-core-0.36.3.tgz"
      assetNameOf "maven/central-staging.tar" `shouldBe` "maven.central-staging.tar"
      map entryAsset (manifestFiles (manifestFor goodActuals)) `shouldSatisfy` all (notElem '/')
    it "rejects an asset name that is not the path's, or is reused or reserved" $ do
      let entries = manifestFiles (manifestFor goodActuals)
          with changed = (manifestFor goodActuals) {manifestFiles = changed}
          renamed = [e {entryAsset = "other.tgz"} | e <- take 1 entries] ++ drop 1 entries
          reserved = [e {entryAsset = "manifest.json"} | e <- take 1 entries] ++ drop 1 entries
      manifestShapeProblems "1.0.0" "c0ffee" (with renamed) `shouldSatisfy` any ("is not npm." `isInfixOf`)
      manifestShapeProblems "1.0.0" "c0ffee" (with reserved) `shouldSatisfy` any ("reserved" `isInfixOf`)
      manifestShapeProblems "1.0.0" "c0ffee" (with (entries ++ take 1 entries)) `shouldSatisfy` any ("duplicate asset name" `isInfixOf`)
      manifestShapeProblems "1.0.0" "c0ffee" (manifestFor goodActuals) `shouldBe` []
    it "reads a manifest from before assets were named, by deriving the names" $
      parseManifest "{\"version\":\"1\",\"commit\":\"c\",\"files\":[{\"path\":\"npm/a.tgz\",\"sha256\":\"s\",\"size\":1,\"channel\":\"npm\"}]}"
        `shouldBe` Right (Manifest "1" "c" [entryFor "npm/a.tgz" "s" 1])
    it "round-trips the manifest as JSON" $
      parseManifest (BL.toStrict (encodeManifest (manifestFor goodActuals))) `shouldBe` Right (manifestFor goodActuals)
    it "verifies real files on disk and catches a byte changed after the manifest" $
      withScratch "publish-spec" $ \dir -> do
        createDirectoryIfMissing True (dir </> "pypi")
        writeFile (dir </> "pypi/a.whl") "abc"
        actuals <- scanFiles dir
        let manifest = Manifest "1.0.0" "c0ffee" [entryFor p (actualSha256 a) (actualSize a) | (p, a) <- M.toList actuals]
        verifyManifest "1.0.0" "c0ffee" manifest actuals `shouldBe` []
        writeFile (dir </> "pypi/a.whl") "abd"
        changed <- scanFiles dir
        verifyManifest "1.0.0" "c0ffee" manifest changed `shouldSatisfy` any ("SHA-256 of pypi/a.whl" `isInfixOf`)

  describe "bundle record verification" $ do
    it "accepts files that match the committed records" $
      verifyRecords "1.0.0" records goodActuals `shouldBe` []
    it "rejects a changed Canon package, a changed compiler package and a different core" $ do
      verifyRecords "1.0.0" records (M.adjust (\a -> a {actualIntegrity = Just "sha512-evil"}) "npm/goforgedev-canon-linux-x64-1.0.0.tgz" goodActuals)
        `shouldSatisfy` any ("integrity" `isInfixOf`)
      verifyRecords "1.0.0" records (M.adjust (\a -> a {actualSha256 = "evil"}) "npm/goforgedev-canon-linux-x64-1.0.0.tgz" goodActuals)
        `shouldSatisfy` any ("CanonPackages.hs records" `isInfixOf`)
      verifyRecords "1.0.0" records (M.adjust (\a -> a {actualIntegrity = Just "sha512-evil"}) "npm/goforgedev-compiler-linux-x64-1.0.0-abc.tgz" goodActuals)
        `shouldSatisfy` any ("native-packages.json" `isInfixOf`)
      verifyRecords "1.0.0" records (M.adjust (\a -> a {actualCoreSha256 = Just "other"}) "npm/goforgedev-core-1.0.0.tgz" goodActuals)
        `shouldSatisfy` any ("pin.go pins" `isInfixOf`)
    it "rejects a missing recorded package, an unrecorded one and a record for another version" $ do
      verifyRecords "1.0.0" records (M.delete "npm/goforgedev-canon-linux-x64-1.0.0.tgz" goodActuals) `shouldSatisfy` any ("missing goforgedev-canon" `isInfixOf`)
      verifyRecords "1.0.0" records (M.insert "npm/goforgedev-compiler-linux-arm64-1.0.0-zzz.tgz" (emptyActual "q") goodActuals)
        `shouldSatisfy` any ("not named by any committed record" `isInfixOf`)
      verifyRecords "2.0.0" records goodActuals `shouldSatisfy` any ("is for" `isInfixOf`)
    it "parses the committed record formats" $
      parseRecords
        "{\"linux-x64\":{\"name\":\"@goforgedev/canon-linux-x64\",\"version\":\"1.0.0\",\"file\":\"c.tgz\",\"integrity\":\"sha512-c\",\"shasum\":\"s\"}}"
        "{\"linux-x64\":{\"name\":\"@goforgedev/compiler-linux-x64\",\"version\":\"1.0.0\",\"file\":\"k.tgz\",\"integrity\":\"sha512-k\",\"shasum\":\"s\"}}"
        "canonPackagesVersion :: String\ncanonPackagesVersion = \"1.0.0\"\n\ncanonPackageDigests :: [(String, String)]\ncanonPackageDigests =\n  [ (\"linux-x64\", \"abc123\")\n  ]\n"
        "const Version = \"1.0.0\"\n\n// SHA256\nconst SHA256 = \"def456\"\n"
        `shouldBe` Right
          ( Records
              (M.fromList [("linux-x64", RecFile "1.0.0" "c.tgz" "sha512-c")])
              (M.fromList [("linux-x64", RecFile "1.0.0" "k.tgz" "sha512-k")])
              "1.0.0"
              (M.fromList [("linux-x64", "abc123")])
              "1.0.0"
              "def456"
          )

  describe "untrusted archives and digests" $ do
    it "refuses absolute, escaping and backslash entry names" $ do
      unsafeTarEntry "/etc/passwd" `shouldSatisfy` (/= Nothing)
      unsafeTarEntry "a/../../b" `shouldSatisfy` (/= Nothing)
      unsafeTarEntry "a\\b" `shouldSatisfy` (/= Nothing)
      unsafeTarEntry "npm/a.tgz" `shouldBe` Nothing
      unsafeTarEntry "./npm/a.tgz" `shouldBe` Nothing
    it "unpacks a plain archive and refuses one holding a symbolic link" $
      withScratch "publish-tar" $ \dir -> do
        createDirectoryIfMissing True (dir </> "src")
        writeFile (dir </> "src/a.txt") "a"
        _ <- readProcessWithExitCode "tar" ["-cf", dir </> "ok.tar", "-C", dir </> "src", "a.txt"] ""
        extractTarSafely (dir </> "ok.tar") (dir </> "ok") `shouldReturn` Right ()
        _ <- readProcessWithExitCode "ln" ["-s", "/etc/passwd", dir </> "src/l"] ""
        _ <- readProcessWithExitCode "tar" ["-cf", dir </> "bad.tar", "-C", dir </> "src", "l"] ""
        bad <- extractTarSafely (dir </> "bad.tar") (dir </> "bad")
        bad `shouldSatisfy` either ("unsafe archive" `isInfixOf`) (const False)
    it "encodes npm integrity like npm does" $ do
      base64 (hexBytes "00") `shouldBe` "AA=="
      base64 (hexBytes "0001") `shouldBe` "AAE="
      base64 (map (fromIntegral . fromEnum) "Man") `shouldBe` "TWFu"

  describe "npm channel decisions" $ do
    let core = pkg "@goforgedev/core" "sha512-core"
        top = pkg "lawspec" "sha512-top"
        platform = pkg "@goforgedev/canon-linux-x64" "sha512-canon"
    it "orders platform packages, then the core, then lawspec" $
      map pkgName (orderPackages [top, core, platform]) `shouldBe` ["@goforgedev/canon-linux-x64", "@goforgedev/core", "lawspec"]
    it "skips a package whose published integrity matches, publishes a missing one, refuses a different one" $ do
      decidePackage top (Just "sha512-top") `shouldBe` Same
      decidePackage top Nothing `shouldBe` NotPublished
      decidePackage top (Just "sha512-other") `shouldBe` Different "sha512-other"
    it "decides the whole channel" $ do
      decideNpm [(platform, Same), (core, Same), (top, Same)] `shouldSatisfy` isAlready
      decideNpm [(platform, Same), (core, NotPublished), (top, NotPublished)] `shouldSatisfy` isNeeds
      decideNpm [(platform, Same), (core, Different "sha512-x"), (top, NotPublished)] `shouldBe` Refused "NPM_VERSION_MISMATCH" "@goforgedev/core@1.0.0 is published with sha512-x, the bundle has sha512-core"

  describe "maven channel decisions" $ do
    let toml = "group_id = \"dev.goforge\"\nartifacts = \"lawspec-parent,lawspec,dev.goforge.lawspec:dev.goforge.lawspec.gradle.plugin\"\n"
    it "reads the artifacts and the plugin marker's own group from assayxport.toml" $
      parseArtifacts toml
        `shouldBe` Right
          [ Artifact "dev.goforge" "lawspec-parent",
            Artifact "dev.goforge" "lawspec",
            Artifact "dev.goforge.lawspec" "dev.goforge.lawspec.gradle.plugin"
          ]
    it "locates a POM on a repository" $ do
      pomPath "1.0.0" (Artifact "dev.goforge" "lawspec") `shouldBe` "dev/goforge/lawspec/1.0.0/lawspec-1.0.0.pom"
      pomPath "1.0.0" (Artifact "dev.goforge.lawspec" "dev.goforge.lawspec.gradle.plugin")
        `shouldBe` "dev/goforge/lawspec/dev.goforge.lawspec.gradle.plugin/1.0.0/dev.goforge.lawspec.gradle.plugin-1.0.0.pom"
    it "compares the POM's SHA-1" $ do
      decideArtifact "abc" (Just "abc") `shouldBe` Matches
      decideArtifact "abc" Nothing `shouldBe` Missing
      decideArtifact "abc" (Just "def") `shouldBe` Differs "def"
    it "skips when all match, publishes when any is missing, refuses a different POM" $ do
      let a = Artifact "g" "a"
          b = Artifact "g" "b"
      decideMaven [(a, Matches), (b, Matches)] `shouldSatisfy` isAlready
      decideMaven [(a, Matches), (b, Missing)] `shouldSatisfy` isNeeds
      decideMaven [(a, Differs "x"), (b, Missing)] `shouldSatisfy` isRefused "MAVEN_VERSION_MISMATCH"

  describe "pypi channel decisions" $ do
    let body = "{\"urls\":[{\"filename\":\"a.whl\",\"digests\":{\"sha256\":\"aaa\"}},{\"filename\":\"a.tar.gz\",\"digests\":{\"sha256\":\"bbb\"}}]}"
    it "reads the files PyPI lists" $
      parseRemoteFiles body `shouldBe` Right (M.fromList [("a.whl", "aaa"), ("a.tar.gz", "bbb")])
    it "compares each file's SHA-256" $ do
      let remote = M.fromList [("a.whl", "aaa")]
      decideFile "a.whl" "aaa" remote `shouldBe` Identical
      decideFile "a.whl" "zzz" remote `shouldBe` Changed "aaa"
      decideFile "b.whl" "zzz" remote `shouldBe` NotUploaded
    it "skips, uploads the missing files, or refuses a changed one" $ do
      decidePypi [("a.whl", Identical), ("b.whl", Identical)] `shouldSatisfy` isAlready
      decidePypi [("a.whl", Identical), ("b.whl", NotUploaded)] `shouldSatisfy` isNeeds
      decidePypi [("a.whl", Changed "x"), ("b.whl", NotUploaded)] `shouldSatisfy` isRefused "PYPI_FILE_MISMATCH"

  describe "go channel decisions" $ do
    let ref = "refs/tags/hosts/go/v1.0.0"
    it "reads the commit a remote tag names, preferring the peeled object" $ do
      remoteTagCommit ref ("t1\t" ++ ref ++ "\nc1\t" ++ ref ++ "^{}\n") `shouldBe` Just "c1"
      remoteTagCommit ref ("c2\t" ++ ref ++ "\n") `shouldBe` Just "c2"
      remoteTagCommit ref "" `shouldBe` Nothing
    it "skips when the tag names the release commit, creates it when absent, refuses another commit" $ do
      decideGoTag "1.0.0" "c1" (Just "c1") `shouldSatisfy` isAlready
      decideGoTag "1.0.0" "c1" Nothing `shouldSatisfy` isNeeds
      decideGoTag "1.0.0" "c1" (Just "c2") `shouldSatisfy` isRefused "GO_TAG_MISMATCH"

  describe "github channel decisions" $ do
    let local = [LocalAsset "lawspec-1.0.0-release.tar" "/x" 10 "aa", LocalAsset "manifest.json" "/y" 5 "bb"]
        asset n s d = Asset n s d "https://api/asset"
        release = Release "https://uploads/x{?name,label}"
    it "reads owner and repository from origin" $ do
      parseRepo "git@github.com:brain-fuel/lawspec.git" `shouldBe` Just ("brain-fuel", "lawspec")
      parseRepo "https://github.com/brain-fuel/lawspec" `shouldBe` Just ("brain-fuel", "lawspec")
      parseRepo "git@gitlab.com:a/b.git" `shouldBe` Nothing
    it "creates a missing release and uploads missing assets" $ do
      decideAssets Nothing local `shouldBe` PlanCreate local
      decideAssets (Just (release [asset "manifest.json" 5 (Just "sha256:bb")])) local `shouldBe` PlanUpload [head local]
    it "is done when name, size and digest match, and refuses a different asset" $ do
      decideAssets (Just (release [asset "lawspec-1.0.0-release.tar" 10 (Just "sha256:aa"), asset "manifest.json" 5 Nothing])) local `shouldBe` PlanDone
      decideAssets (Just (release [asset "lawspec-1.0.0-release.tar" 11 Nothing, asset "manifest.json" 5 Nothing])) local `shouldSatisfy` isMismatch
      decideAssets (Just (release [asset "lawspec-1.0.0-release.tar" 10 (Just "sha256:zz"), asset "manifest.json" 5 Nothing])) local `shouldSatisfy` isMismatch
    it "parses the API's release" $
      parseRelease "{\"upload_url\":\"u{?name}\",\"assets\":[{\"name\":\"a\",\"size\":3,\"digest\":\"sha256:ab\",\"url\":\"https://x\"}]}"
        `shouldBe` Right (Release "u{?name}" [Asset "a" 3 (Just "sha256:ab") "https://x"])
    it "takes release notes from that version's changelog section" $
      changelogSection "1.0.0" "# Changelog\n\n## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n### Added\n\n- a\n\n## [0.9.0] - 2025-01-01\n\n- b\n"
        `shouldBe` Just "### Added\n\n- a"
    it "demands a private token file" $ do
      tokenFileOk 0o600 `shouldBe` True
      tokenFileOk 0o640 `shouldBe` False
      tokenFileOk 0o644 `shouldBe` False

  describe "downloading the release's assets" $ do
    let bytesOf path = path ++ "\n"
        build = do
          let files = ["npm/a.tgz", "pypi/b.whl"]
              sha path = withScratch "publish-sha" $ \d -> writeFile (d </> "f") (bytesOf path) >> sha256File (d </> "f")
          entries <- mapM (\p -> (\h -> entryFor p h (fromIntegral (length (bytesOf p)))) <$> sha p) files
          pure (Manifest "1.0.0" "c0ffee" entries)
        -- A fake release: each asset's content is its name; fetching writes it.
        assetFor name size = Asset name size Nothing ("https://api/" ++ name)
        fetchFrom manifest target asset file
          | assetName asset == "manifest.json" = BL.writeFile file (encodeManifest manifest) >> pure (Right ())
          | assetName asset `elem` map entryAsset (manifestFiles manifest) = writeFile file (bytesOf (target asset)) >> pure (Right ())
          | otherwise = pure (Left "no such asset")
        wanted asset = [entryPath e | e <- [entryFor "npm/a.tgz" "" 0, entryFor "pypi/b.whl" "" 0], entryAsset e == assetName asset] !! 0
        release manifest = Release "u" (assetFor "manifest.json" (fromIntegral (BL.length (encodeManifest manifest))) : [assetFor (entryAsset e) (entrySize e) | e <- manifestFiles manifest])
    it "fetches manifest.json first, then each file to its manifest path" $
      withScratch "publish-dl" $ \dir -> do
        manifest <- build
        result <- fetchAssets (fetchFrom manifest wanted) (release manifest) "1.0.0" "c0ffee" (dir </> "bundle")
        result `shouldBe` Right (dir </> "bundle")
        readFile (dir </> "bundle/npm/a.tgz") `shouldReturn` bytesOf "npm/a.tgz"
        readFile (dir </> "bundle/pypi/b.whl") `shouldReturn` bytesOf "pypi/b.whl"
        actuals <- scanFiles (dir </> "bundle")
        verifyManifest "1.0.0" "c0ffee" manifest actuals `shouldBe` []
    it "refuses a release that lacks an asset, or whose file differs from the manifest" $
      withScratch "publish-dl" $ \dir -> do
        manifest <- build
        let short = (release manifest) {releaseAssets = filter ((/= "pypi.b.whl") . assetName) (releaseAssets (release manifest))}
        missing <- fetchAssets (fetchFrom manifest wanted) short "1.0.0" "c0ffee" (dir </> "one")
        missing `shouldSatisfy` either ("no asset pypi.b.whl" `isInfixOf`) (const False)
        let tampered asset file = if assetName asset == "npm.a.tgz" then writeFile file "evil!!\n" >> pure (Right ()) else fetchFrom manifest wanted asset file
        wrong <- fetchAssets tampered (release manifest) "1.0.0" "c0ffee" (dir </> "two")
        wrong `shouldSatisfy` either ("npm.a.tgz" `isInfixOf`) (const False)
    it "refuses a manifest for another version before downloading any file" $
      withScratch "publish-dl" $ \dir -> do
        manifest <- build
        calls <- newIORef (0 :: Int)
        let counting asset file = modifyIORef calls (+ 1) >> fetchFrom manifest wanted asset file
        result <- fetchAssets counting (release manifest) "2.0.0" "c0ffee" (dir </> "bundle")
        result `shouldSatisfy` either ("unusable" `isInfixOf`) (const False)
        readIORef calls `shouldReturn` 1
    it "needs an empty directory" $
      withScratch "publish-dl" $ \dir -> do
        manifest <- build
        createDirectoryIfMissing True (dir </> "bundle")
        writeFile (dir </> "bundle/old") "x"
        fetchAssets (fetchFrom manifest wanted) (release manifest) "1.0.0" "c0ffee" (dir </> "bundle") `shouldThrow` anyIOException

  describe "ax publishing" $ do
    let toml =
          unlines
            [ "schema_version = 2",
              "version = \"1.0.0\"",
              "targets = [\"npm\", \"mvn\"]",
              "[npm]",
              "registry = \"https://registry.npmjs.org\"",
              "packages = [\"old=old.tgz\"]",
              "[pypi]",
              "project = \"lawspec\"",
              "files = [\"old.whl\"]",
              "[go]",
              "tag_prefix = \"hosts/go/\""
            ]
    it "places npm packages under names assayxport.toml can state" $ do
      npmFileName "@goforgedev/compiler-darwin-arm64" "1.0.0" `shouldBe` "goforgedev-compiler-darwin-arm64-1.0.0.tgz"
      npmFileName "lawspec" "1.0.0" `shouldBe` "lawspec-1.0.0.tgz"
      npmEntry "1.0.0" "@goforgedev/core" `shouldBe` "@goforgedev/core=.artifacts/publish/1.0.0/npm/goforgedev-core-1.0.0.tgz"
      npmEntry "1.0.0" "lawspec" `shouldBe` "lawspec=.artifacts/publish/1.0.0/npm/lawspec-1.0.0.tgz@latest"
      pypiEntry "1.0.0" "pypi/lawspec-1.0.0.tar.gz" `shouldBe` ".artifacts/publish/1.0.0/pypi/lawspec-1.0.0.tar.gz"
    it "reads the lists and the version of the config" $ do
      listValue "" "targets" toml `shouldBe` Just ["npm", "mvn"]
      listValue "npm" "packages" toml `shouldBe` Just ["old=old.tgz"]
      listValue "pypi" "files" toml `shouldBe` Just ["old.whl"]
      listValue "go" "files" toml `shouldBe` Nothing
      versionLine toml `shouldBe` Just "1.0.0"
    it "replaces only the npm and pypi lists, each in its own section" $ do
      let synced = syncConfig ["a=x.tgz", "b=y.tgz"] ["z.whl"] toml
      listValue "npm" "packages" synced `shouldBe` Just ["a=x.tgz", "b=y.tgz"]
      listValue "pypi" "files" synced `shouldBe` Just ["z.whl"]
      listValue "" "targets" synced `shouldBe` listValue "" "targets" toml
      syncConfig [] [] toml `shouldBe` toml
    it "runs ax in the worktree with the target flag, once, on a config that lists the bundle" $
      withScratch "publish-ax" $ \dir -> do
        let fake = dir </> "ax"
            log' = dir </> "calls"
        writeFile fake ("#!/bin/sh\necho \"$PWD $*\" >> " ++ log' ++ "\n")
        _ <- readProcessWithExitCode "chmod" ["+x", fake] ""
        createDirectoryIfMissing True (dir </> "tree")
        withEnv "AX" fake $ do
          done <- axPublish (AxSetup "1.0.0" toml False) (dir </> "tree") "--npm" ["a=x.tgz"] [] []
          done `shouldBe` Right "ax publish --npm finished"
        calls <- readFile log'
        lines calls `shouldSatisfy` (\ls -> length ls == 1 && " publish --npm --config " `isInfixOf` head ls && "/tree publish" `isInfixOf` head ls)
    it "does not pass --config when the committed lists already match" $
      withScratch "publish-ax" $ \dir -> do
        let fake = dir </> "ax"
            log' = dir </> "calls"
        writeFile fake ("#!/bin/sh\necho \"$*\" >> " ++ log' ++ "\n")
        _ <- readProcessWithExitCode "chmod" ["+x", fake] ""
        createDirectoryIfMissing True (dir </> "tree")
        withEnv "AX" fake $ do
          done <- axPublish (AxSetup "1.0.0" toml False) (dir </> "tree") "--go" [] [] []
          done `shouldBe` Right "ax publish --go finished"
          _ <- axPublish (AxSetup "1.0.0" toml False) (dir </> "tree") "--mvn" [] [] ["--maven-settings-path", "/s.xml"]
          pure ()
        readFile log' `shouldReturn` "publish --go\npublish --mvn --maven-settings-path /s.xml\n"
    it "reports a failing ax, a missing ax and a config for another version" $
      withScratch "publish-ax" $ \dir -> do
        let fake = dir </> "ax"
        writeFile fake "#!/bin/sh\nexit 3\n"
        _ <- readProcessWithExitCode "chmod" ["+x", fake] ""
        createDirectoryIfMissing True (dir </> "tree")
        withEnv "AX" fake (axPublish (AxSetup "1.0.0" toml False) (dir </> "tree") "--npm" [] [] [])
          >>= (`shouldSatisfy` either ((== "AX_PUBLISH_FAILED") . fst) (const False))
        withEnv "AX" (dir </> "absent") (axPublish (AxSetup "1.0.0" toml False) (dir </> "tree") "--npm" [] [] [])
          >>= (`shouldSatisfy` either ((== "AX_MISSING") . fst) (const False))
        axPublish (AxSetup "2.0.0" toml False) (dir </> "tree") "--npm" [] [] []
          >>= (`shouldSatisfy` either ((== "AX_CONFIG_VERSION") . fst) (const False))
    it "hard-links or copies a file into the worktree and replaces what was there" $
      withScratch "publish-place" $ \dir -> do
        writeFile (dir </> "src") "one"
        placeFile (dir </> "src") (dir </> "tree/.artifacts/publish/1/npm/a.tgz")
        placeFile (dir </> "src") (dir </> "tree/.artifacts/publish/1/npm/a.tgz")
        readFile (dir </> "tree/.artifacts/publish/1/npm/a.tgz") `shouldReturn` "one"

  describe "running channels" $ do
    let fake counter decision = Channel Npm (pure decision) (modifyIORef counter (+ (1 :: Int)) >> pure (Right "done"))
    it "publishes once when the check says there is work" $ do
      counter <- newIORef 0
      outcome <- runChannel False (fake counter (NeedsPublish "two packages"))
      outcome `shouldBe` Published "done"
      readIORef counter `shouldReturn` 1
    it "under --check reports what it would do and has no side effect" $ do
      counter <- newIORef 0
      outcome <- runChannel True (fake counter (NeedsPublish "two packages"))
      outcome `shouldBe` Would "two packages"
      readIORef counter `shouldReturn` 0
    it "never publishes what is already published or refused, with or without --check" $ do
      counter <- newIORef 0
      mapM_
        ( \check -> do
            a <- runChannel check (fake counter (AlreadyPublished "same"))
            a `shouldBe` Already "same"
            r <- runChannel check (fake counter (Refused "NPM_VERSION_MISMATCH" "differs"))
            r `shouldBe` Failed "NPM_VERSION_MISMATCH" "differs"
        )
        [False, True]
      readIORef counter `shouldReturn` 0
    it "reports a failing check or publish as a failure" $ do
      broken <- runChannel False (Channel Go (throwIO (userError "boom")) (pure (Right "")))
      broken `shouldSatisfy` outcomeFailed
      failing <- runChannel False (Channel Go (pure (NeedsPublish "x")) (pure (Left ("GO_PUSH_FAILED", "rejected"))))
      failing `shouldBe` Failed "GO_PUSH_FAILED" "rejected"
    it "prints one summary line per channel" $
      lines (summaryTable [(Npm, Already "same"), (Go, Failed "GO_TAG_MISMATCH" "x")])
        `shouldSatisfy` (\ls -> length ls == 4 && any ("go" `isPrefixOf`) ls)
  where
    withEnv name value action = do
      old <- lookupEnv name
      setEnv name value
      action `finally` maybe (unsetEnv name) (setEnv name) old
    isAlready = \case AlreadyPublished _ -> True; _ -> False
    isNeeds = \case NeedsPublish _ -> True; _ -> False
    isRefused code = \case Refused c _ -> c == code; _ -> False
    isMismatch = \case PlanMismatch _ -> True; _ -> False
