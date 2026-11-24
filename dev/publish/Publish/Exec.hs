-- | Running programs and talking HTTP for the publish channels. HTTP goes
-- through curl, with credentials passed on its standard input (never in the
-- argument list), and every endpoint is overridable by the environment so
-- tests and dry runs can point at fakes.
module Publish.Exec
  ( run,
    runChecked,
    runInherited,
    envOr,
    Response (..),
    httpRequest,
    sha256File,
    sha256Bytes,
    sha1File,
    integrityFile,
    base64,
    hexBytes,
    tarMember,
    unsafeTarEntry,
    extractTarSafely,
    withScratch,
  )
where

import Control.Exception (bracket)
import Control.Monad (forM_, unless, when)
import qualified Crypto.Hash.SHA256 as SHA256
import qualified Data.Bits as Bits
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import Data.Char (digitToInt, isHexDigit)
import Data.List (isPrefixOf)
import Data.Word (Word8)
import System.Directory (createDirectoryIfMissing, getTemporaryDirectory, listDirectory, pathIsSymbolicLink, doesDirectoryExist, removePathForcibly)
import System.Environment (getEnvironment, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>), splitDirectories)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Temp (mkdtemp)
import System.Process

-- | The environment variable's value when set and non-empty, else the default.
envOr :: String -> String -> IO String
envOr name fallback = do
  value <- lookupEnv name
  pure $ case value of
    Just v | not (null v) -> v
    _ -> fallback

-- | A program's exit code, standard output and standard error.
run :: Maybe FilePath -> String -> [String] -> IO (ExitCode, String, String)
run cwd program arguments =
  readCreateProcessWithExitCode ((proc program arguments) {cwd = cwd}) ""

-- | The standard output of a program that must succeed.
runChecked :: Maybe FilePath -> String -> [String] -> IO (Either String String)
runChecked cwd program arguments = do
  (code, out, err) <- run cwd program arguments
  pure $ case code of
    ExitSuccess -> Right out
    ExitFailure n -> Left (unwords (program : arguments) ++ " failed (" ++ show n ++ "): " ++ trim err)
  where
    trim = reverse . dropWhile (== '\n') . reverse

-- | A program that talks to the terminal (npm's web login, ax's progress):
-- its standard streams are ours.
runInherited :: Maybe FilePath -> [(String, String)] -> String -> [String] -> IO ExitCode
runInherited cwd extraEnv program arguments = do
  environment <- if null extraEnv then pure Nothing else Just . (extraEnv ++) <$> getEnvironment
  (_, _, _, handle) <-
    createProcess ((proc program arguments) {cwd = cwd, env = environment, std_in = Inherit, std_out = Inherit, std_err = Inherit})
  waitForProcess handle

data Response = Response
  { responseStatus :: Int,
    responseBody :: B.ByteString
  }
  deriving (Show)

-- | One HTTP request through curl. @headers@ are not secret; @secretHeaders@
-- travel on curl's standard input. A body is a file's bytes. @download@
-- writes the response to a file instead of returning it.
httpRequest ::
  String ->
  [String] ->
  [String] ->
  String ->
  Maybe FilePath ->
  Maybe FilePath ->
  IO (Either String Response)
httpRequest method headers secretHeaders url body download = do
  tmp <- getTemporaryDirectory
  bracket (openBinaryTempFile tmp "lawspec-http") (\(path, handle) -> hClose handle >> removePathForcibly path) $ \(outPath, outHandle) -> do
    hClose outHandle
    let target = maybe outPath id download
        config = unlines ["header = " ++ show h | h <- secretHeaders]
        arguments =
          ["-sS", "--max-time", "1800", "-X", method, "-o", target, "-w", "%{http_code}", "--config", "-"]
            ++ concat [["-H", h] | h <- headers]
            ++ maybe [] (\f -> ["--data-binary", "@" ++ f]) body
            ++ (if method == "GET" then ["-L"] else [])
            ++ [url]
    forM_ secretHeaders $ \h ->
      when (any (`elem` ("\"\n\r" :: String)) h) (ioError (userError "a credential has characters that cannot be sent"))
    (code, out, err) <- readCreateProcessWithExitCode (proc "curl" arguments) config
    case code of
      ExitFailure n -> pure (Left ("curl failed (" ++ show n ++ ") for " ++ url ++ ": " ++ filter (/= '\n') err))
      ExitSuccess -> do
        content <- if download == Nothing then B.readFile outPath else pure B.empty
        pure (Right (Response (readStatus out) content))
  where
    readStatus s = case reads s of
      [(n, "")] -> n
      _ -> 0

-- | SHA-256 of a file, in lowercase hexadecimal.
sha256File :: FilePath -> IO String
sha256File path = hex . SHA256.hashlazy <$> BL.readFile path

-- | SHA-256 of bytes, in lowercase hexadecimal.
sha256Bytes :: B.ByteString -> String
sha256Bytes = hex . SHA256.hash

hex :: B.ByteString -> String
hex = concatMap byte . B.unpack
  where
    byte w = [digit (w `Bits.shiftR` 4), digit (w Bits..&. 15)]
    digit n = "0123456789abcdef" !! fromIntegral n

-- | SHA-1 of a file (what Maven repositories publish next to a POM).
sha1File :: FilePath -> IO String
sha1File path = digestWith ["-a", "1"] path

digestWith :: [String] -> FilePath -> IO String
digestWith algorithm path = do
  (code, out, err) <- run Nothing "shasum" (algorithm ++ [path])
  case (code, words out) of
    (ExitSuccess, digest : _) | all isHexDigit digest -> pure digest
    _ -> ioError (userError ("shasum failed for " ++ path ++ ": " ++ err))

-- | An npm @dist.integrity@ value: @sha512-@ and the base64 digest.
integrityFile :: FilePath -> IO String
integrityFile path = do
  digest <- digestWith ["-a", "512"] path
  pure ("sha512-" ++ base64 (hexBytes digest))

hexBytes :: String -> [Word8]
hexBytes (a : b : rest) = fromIntegral (digitToInt a * 16 + digitToInt b) : hexBytes rest
hexBytes _ = []

base64 :: [Word8] -> String
base64 = go
  where
    alphabet = ['A' .. 'Z'] ++ ['a' .. 'z'] ++ ['0' .. '9'] ++ "+/"
    sextet n = alphabet !! n
    go (a : b : c : rest) =
      let n = (fromIntegral a `Bits.shiftL` 16) Bits..|. (fromIntegral b `Bits.shiftL` 8) Bits..|. fromIntegral c :: Int
       in [sextet (n `Bits.shiftR` 18), sextet ((n `Bits.shiftR` 12) Bits..&. 63), sextet ((n `Bits.shiftR` 6) Bits..&. 63), sextet (n Bits..&. 63)] ++ go rest
    go [a, b] =
      let n = (fromIntegral a `Bits.shiftL` 16) Bits..|. (fromIntegral b `Bits.shiftL` 8) :: Int
       in [sextet (n `Bits.shiftR` 18), sextet ((n `Bits.shiftR` 12) Bits..&. 63), sextet ((n `Bits.shiftR` 6) Bits..&. 63), '=']
    go [a] =
      let n = fromIntegral a `Bits.shiftL` 16 :: Int
       in [sextet (n `Bits.shiftR` 18), sextet ((n `Bits.shiftR` 12) Bits..&. 63), '=', '=']
    go [] = []

-- | The bytes of one member of a gzip tarball.
tarMember :: FilePath -> String -> IO (Either String B.ByteString)
tarMember archive member = do
  (_, handleOut, _, process) <-
    createProcess (proc "tar" ["-xzOf", archive, member]) {std_out = CreatePipe, std_err = NoStream}
  case handleOut of
    Nothing -> pure (Left "tar gave no output")
    Just h -> do
      bytes <- B.hGetContents h
      exit <- waitForProcess process
      pure $ case exit of
        ExitSuccess | not (B.null bytes) -> Right bytes
        _ -> Left (archive ++ " has no " ++ member)

-- | Why an archive entry may not be extracted from an untrusted archive.
unsafeTarEntry :: String -> Maybe String
unsafeTarEntry name
  | null name = Just "empty name"
  | "/" `isPrefixOf` name = Just ("absolute path " ++ name)
  | ".." `elem` splitDirectories name = Just ("path leaves the directory: " ++ name)
  | '\\' `elem` name = Just ("backslash in " ++ name)
  | otherwise = Nothing

-- | Unpack an untrusted tar into an empty directory: refuse absolute or
-- escaping names and anything but regular files and directories.
extractTarSafely :: FilePath -> FilePath -> IO (Either String ())
extractTarSafely archive destination = do
  (c1, names, e1) <- run Nothing "tar" ["-tf", archive]
  (c2, details, e2) <- run Nothing "tar" ["-tvf", archive]
  case (c1, c2) of
    (ExitSuccess, ExitSuccess) -> do
      let bad = [why | n <- lines names, Just why <- [unsafeTarEntry n]]
          kinds = [l | l@(kind : _) <- lines details, kind `notElem` ("-d" :: String)]
      case (bad, kinds) of
        (why : _, _) -> pure (Left ("unsafe archive: " ++ why))
        (_, kind : _) -> pure (Left ("unsafe archive: not a regular file or directory: " ++ kind))
        _ -> do
          createDirectoryIfMissing True destination
          existing <- listDirectory destination
          unless (null existing) (ioError (userError (destination ++ " is not empty")))
          (c3, _, e3) <- run Nothing "tar" ["-xf", archive, "-C", destination]
          unsafeLinks <- findLinks destination
          pure $ case (c3, unsafeLinks) of
            (ExitSuccess, []) -> Right ()
            (ExitSuccess, l : _) -> Left ("unsafe archive: link " ++ l)
            _ -> Left ("tar failed: " ++ e3)
    _ -> pure (Left ("cannot list " ++ archive ++ ": " ++ e1 ++ e2))
  where
    findLinks dir = do
      entries <- listDirectory dir
      concat <$> mapM (check dir) entries
    check dir name = do
      let path = dir </> name
      link <- pathIsSymbolicLink path
      if link
        then pure [path]
        else do
          isDir <- doesDirectoryExist path
          if isDir then findLinks path else pure []

-- | A fresh empty directory, removed afterwards.
withScratch :: String -> (FilePath -> IO a) -> IO a
withScratch label action = do
  tmp <- getTemporaryDirectory
  bracket (mkdtemp (tmp </> label ++ "-")) removePathForcibly action
