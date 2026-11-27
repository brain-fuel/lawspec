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
canonPackagesVersion = "0.36.5"

-- | Each platform's tarball digest, in lowercase hexadecimal.
canonPackageDigests :: [(String, String)]
canonPackageDigests =
  [ ("darwin-arm64", "b78554774b1ff7f6ba0f73ff9cf1976fb0f742c6f70f26bd38c92578c2b9499f"),
    ("darwin-x64", "2498532b951b9bba6019849590c32fa1ff18f648681d90eb1bc1e17bcd8e8a67"),
    ("linux-arm64", "71d186b4391ece4801d1dfc590c29c72e3a1a654fe792f91a8c006d426708d73"),
    ("linux-x64", "a714e521ca4776a2d0483c470d5e7144f51964033925eebc8dd3ed2c89356863")
  ]
