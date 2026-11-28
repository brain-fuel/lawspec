-- | Shared identities for the compiler-owned portable text provider. Backends
-- depend on these names without importing source syntax or inference.
-- ref:DEC-typed-core-boundary
module LawSpec.CaseFoldNames
  (caseFoldUnit,caseFoldAlias,caseFoldOperation,caseFoldCallName,caseFoldIdentity,restrictionCaseFold) where

caseFoldUnit, caseFoldAlias :: String
caseFoldUnit = "lawspec.text"
caseFoldAlias = "lawspecText"

caseFoldOperation :: String -> Maybe String
caseFoldOperation "caseFold" = Just "textCaseFold"
caseFoldOperation "textContains" = Just "textContains"
caseFoldOperation _ = Nothing

-- | prelude.caseFold as a unit calls it (through the alias the provider is
-- imported under), and the definition's Core identity.
caseFoldCallName, caseFoldIdentity :: String
caseFoldCallName = caseFoldAlias ++ "TextCaseFold"
caseFoldIdentity = caseFoldUnit ++ "::textCaseFold"

-- | The prelude helper a field restriction's call of caseFold becomes: the
-- Core builtin CaseFold, which a runtime's schema evaluates with no
-- definitions in scope. Not a public name: sources write prelude.caseFold.
-- ref:DEC-restriction-case-fold
restrictionCaseFold :: String
restrictionCaseFold = "restrictionCaseFold"
