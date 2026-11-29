-- | The SHA-256 of each @goforgedev/canon-<platform> npm tarball
-- (tools/package-canon.sh) for this LawSpec release, which a host that ships
-- no Canon of its own (the Go host) has the core download and verify
-- ("LawSpec.App.CanonDownload"). The owner publishes those tarballs as they
-- are packed, so these are the registry's bytes. An empty digest is not
-- recorded yet, and the core then refuses to download that platform's
-- Canon rather than run bytes it cannot check.
--
-- lawspec-dev canon-packages --record writes this file from the tarballs in
-- .artifacts/canon-npm, and integrity checks any tarball found there
-- against it. Only those two edit it.
-- ref:DEC-native-canon
module LawSpec.App.CanonPackages
  ( canonPackagesVersion,
    canonPackageDigests,
  )
where

-- | The LawSpec version the tarballs below were packed for.
canonPackagesVersion :: String
canonPackagesVersion = "0.37.0"

-- | Each platform's tarball digest, in lowercase hexadecimal.
canonPackageDigests :: [(String, String)]
canonPackageDigests =
  [ ("darwin-arm64", "9ece106fab53496b56cd17f5dfdb753ea9282a1229c87bc8687bc8461af8795d"),
    ("darwin-x64", "cf89bde3c79e3deb17da9b609acb2caaae50ea894cd1790686357312674fb1ae"),
    ("linux-arm64", "95df76c25e235ec599b0da243a812bfe11521b82b61e15d0d0a9587ea454f872"),
    ("linux-x64", "1f411ef5db8a251550b23856c26922acb9b6b38747f6fbb92c2b684c78e64623")
  ]
