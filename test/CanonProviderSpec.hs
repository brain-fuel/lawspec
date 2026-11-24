-- | The Canon provider a host's report leads to: native first, then Node
-- 22+ with ricestax, else unavailable with a reason; lawspec doctor says
-- which and why.
-- ref:DEC-native-canon
module CanonProviderSpec (spec) where

import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as BC
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import LawSpec.App.CanonDownload (canonDoctorRow, downloadRicestaxFrom)
import LawSpec.App.CanonProvider
import LawSpec.App.Command
import LawSpec.App.Json (Json (..))
import LawSpec.App.Main
import LawSpec.Archive.Deflate (gzip)
import LawSpec.Archive.Tar (writeTar)
import LawSpec.Digest (digest, digestHex)
import LawSpec.Host.Effect
import LawSpec.Host.Fake
import Test.Hspec

found :: String -> CanonFound
found os = CanonFound os Nothing NoNative Nothing NoRicestax

node :: FilePath -> String -> Maybe (FilePath, String)
node path version = Just (path, version)

recordedAll, recordedNone :: String -> Bool
recordedAll = const True
recordedNone = const False

ready :: CanonPlan -> Maybe CanonProvider
ready (Ready provider _) = Just provider
ready _ = Nothing

ricestaxTarball :: B.ByteString
ricestaxTarball =
  gzip
    ( writeTar
        [ ("package/bin/ricestax.mjs", 0o644, BC.pack "// ricestax\n"),
          ("package/presets/languages.json", 0o644, BC.pack "{}\n"),
          ("package/package.json", 0o644, BC.pack "{\"name\": \"ricestax\"}\n")
        ]
    )

sha :: B.ByteString -> String
sha = digestHex . digest

spec :: Spec
spec = describe "the Canon provider" $ do
  describe "choice" $ do
    it "prefers an explicit bundle over everything else" $ do
      let report = (found "linux") {foundExplicit = Just "/b", foundNative = NativeInstalled "/n", foundNode = node "/bin/node" "v22.0.0", foundRicestax = RicestaxInstalled "/r"}
      ready (chooseCanon recordedAll report) `shouldBe` Just (NativeBundle "/b")
    it "uses an installed native package before Node" $ do
      let report = (found "darwin") {foundNative = NativeInstalled "/n", foundNode = node "/bin/node" "v24.1.0", foundRicestax = RicestaxInstalled "/r"}
      ready (chooseCanon recordedAll report) `shouldBe` Just (NativeBundle "/n")
    it "downloads the native package when this build records its digest" $ do
      let report = (found "linux") {foundNative = NativeDownloadable "linux-x64" "/cache"}
      chooseCanon (== "linux-x64") report `shouldSatisfy` (\plan -> case plan of FetchNative "linux-x64" "/cache" _ -> True; _ -> False)
    it "falls to Node when the native digest is not recorded" $ do
      let report = (found "linux") {foundNative = NativeDownloadable "linux-x64" "/cache", foundNode = node "/bin/node" "v22.4.1", foundRicestax = RicestaxInstalled "/r"}
      ready (chooseCanon recordedNone report) `shouldBe` Just (NodeHosted "/r" "/bin/node")
    it "runs the installed ricestax package through Node 22+ on Windows" $ do
      let report = (found "win32") {foundNode = node "C:/node" "v22.0.0", foundRicestax = RicestaxInstalled "/r"}
      ready (chooseCanon recordedAll report) `shouldBe` Just (NodeHosted "/r" "C:/node")
    it "downloads ricestax when only a cache is offered" $ do
      let report = (found "windows") {foundNode = node "/n" "v23.1.0", foundRicestax = RicestaxDownloadable "/cache"}
      chooseCanon recordedAll report `shouldSatisfy` (\plan -> case plan of FetchRicestax "/cache" "/n" _ -> True; _ -> False)
    it "is unavailable on Windows without node, saying what is needed" $ do
      let plan = chooseCanon recordedAll (found "windows")
      ready plan `shouldSatisfy` (\provider -> case provider of Just (Unavailable message) -> "Canon on Windows needs Node 22+ (or WSL)" `isInfixOf` message; _ -> False)
    it "is unavailable with a Node older than 22" $ do
      let plan = chooseCanon recordedAll (found "win32") {foundNode = node "/n" "v20.11.0", foundRicestax = RicestaxInstalled "/r"}
      planReason plan `shouldSatisfy` ("older than 22" `isInfixOf`)
      planProvider plan `shouldBe` "unavailable"
    it "is unavailable with an unreadable Node version, or with Node but no ricestax" $ do
      planReason (chooseCanon recordedAll (found "win32") {foundNode = node "/n" "nonsense"}) `shouldSatisfy` ("nonsense" `isInfixOf`)
      planReason (chooseCanon recordedAll (found "win32") {foundNode = node "/n" "v22.0.0"}) `shouldSatisfy` ("no ricestax" `isInfixOf`)
    it "is unavailable on other platforms with the generic advice" $
      planReason (chooseCanon recordedAll (found "linux")) `shouldSatisfy` (\reason -> "LAWSPEC_CANON" `isInfixOf` reason && "Node 22+" `isInfixOf` reason)
    it "reads Node's major version" $ do
      map nodeMajor ["v22.1.0", "22", "v9.0.0", "", "v"] `shouldBe` [Just 22, Just 22, Just 9, Nothing, Nothing]
    it "adds .exe to the native executable only on Windows" $
      map nativeExecutable ["linux", "darwin", "win32", "windows"] `shouldBe` ["canon", "canon", "canon.exe", "canon.exe"]
  describe "the host's report" $ do
    it "decodes every part" $
      decodeInvocation (BC.pack "{\"abi\":2,\"argv\":[],\"cwd\":\"/w\",\"tools\":{\"canon\":{\"found\":{\"os\":\"win32\",\"explicit\":\"/b/\",\"native\":{\"download\":{\"platform\":\"linux-x64\",\"cache\":\"/c\"}},\"node\":{\"path\":\"/n/./node\",\"version\":\"v22.0.0\"},\"ricestax\":{\"download\":{\"cache\":\"/c\"}}}}}}")
        `shouldBe` Right (Invocation [] "/w" Nothing Nothing Nothing (Just (CanonReported (CanonFound "win32" (Just "/b") (NativeDownloadable "linux-x64" "/c") (Just ("/n/node", "v22.0.0")) (RicestaxDownloadable "/c")))))
    it "decodes an installed bundle and ricestax, and a report with only an os" $ do
      decodeInvocation (BC.pack "{\"abi\":2,\"argv\":[],\"cwd\":\"/w\",\"tools\":{\"canon\":{\"found\":{\"os\":\"linux\",\"native\":{\"bundle\":\"/p\"},\"ricestax\":{\"path\":\"/r\"}}}}}")
        `shouldBe` Right (Invocation [] "/w" Nothing Nothing Nothing (Just (CanonReported (CanonFound "linux" Nothing (NativeInstalled "/p") Nothing (RicestaxInstalled "/r")))))
      decodeInvocation (BC.pack "{\"abi\":2,\"argv\":[],\"cwd\":\"/w\",\"tools\":{\"canon\":{\"found\":{\"os\":\"darwin\"}}}}")
        `shouldBe` Right (Invocation [] "/w" Nothing Nothing Nothing (Just (CanonReported (found "darwin"))))
    it "refuses a report with no os or a relative path" $
      mapM_
        ( \tools -> decodeInvocation (BC.pack ("{\"abi\":2,\"argv\":[],\"cwd\":\"/w\",\"tools\":{\"canon\":{\"found\":" ++ tools ++ "}}}")) `shouldSatisfy` either (const True) (const False)
        )
        ["{}", "{\"os\":\"linux\",\"explicit\":\"rel\"}", "{\"os\":\"linux\",\"node\":{\"path\":\"/n\"}}", "{\"os\":\"linux\",\"native\":{\"bundle\":\"b\"}}", "{\"os\":3}"]
  describe "lawspec doctor" $ do
    it "names the provider and why" $ do
      canonDoctorRow (CanonReported ((found "win32") {foundNode = node "/n" "v22.0.0", foundRicestax = RicestaxInstalled "/r"}))
        `shouldSatisfy` rowSays "node" "node v22.0.0"
      canonDoctorRow (CanonReported (found "win32")) `shouldSatisfy` rowSays "unavailable" "Canon on Windows needs Node 22+ (or WSL)"
      canonDoctorRow (CanonReported ((found "linux") {foundExplicit = Just "/b"})) `shouldSatisfy` rowSays "native" "LAWSPEC_CANON"
  describe "ricestax download" $ do
    let url = ricestaxPackageUrl "https://registry.npmjs.org"
        directory = "/c/ricestax/" ++ ricestaxVersion
        world = withDirectory "/c" emptyWorld {worldResponses = [(url, FetchResponse 200 [] ricestaxTarball)]}
        run expected world0 =
          let ((result, _), world1) = runFake (runCommand (newSession fakeHost pureCompiler) (downloadRicestaxFrom expected "" "/c")) world0
           in (either (Left . show) Right result, world1)
        fetches :: World -> [String]
        fetches world' = [fetchUrl request | SomeEffect (Fetch request) <- worldTrace world']
    it "names the unscoped package's tarball and records a digest" $ do
      url `shouldBe` "https://registry.npmjs.org/ricestax/-/ricestax-0.4.3.tgz"
      length ricestaxDigest `shouldBe` 64
    it "downloads, verifies and unpacks it, then reuses it" $ do
      let (result, placed) = run (sha ricestaxTarball) world
      result `shouldBe` Right directory
      M.member (directory ++ "/bin/ricestax.mjs") (worldFiles placed) `shouldBe` True
      fetches placed `shouldBe` [url]
      let (again, replaced) = run (sha ricestaxTarball) placed {worldTrace = []}
      again `shouldBe` Right directory
      fetches replaced `shouldBe` []
    it "refuses a tarball whose digest is not the recorded one" $ do
      let (result, placed) = run (sha (B.drop 1 ricestaxTarball)) world
      either id (const "") result `shouldSatisfy` ("ricestax package SHA-256 mismatch" `isInfixOf`)
      M.member directory (worldFiles placed) `shouldBe` False
  where
    rowSays name reason row = case row of
      JObject fields -> lookup "provider" fields == Just (JString name) && any (isDetail reason) fields
      _ -> False
    isDetail reason (key, value) = key == "detail" && case value of
      JString text -> reason `isInfixOf` text
      _ -> False
