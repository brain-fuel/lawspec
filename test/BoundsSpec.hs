-- | Generators honour refinement bounds on every target.
module BoundsSpec (test_generationStaysWithinRefinedBoundsOnEveryTarget, test_constructorFieldsCarryTheirRanges) where

import Data.List (isInfixOf)
import Test.Hspec
import qualified LawSpec.Core as C
import LawSpec.Bounds (fieldRanges)
import LawSpec.Common
import LawSpec.CoreEmit (emitPlan)
import LawSpec.Frontend (compileCore)
import LawSpec.Model (Source(..), defaultGeneration)
import LawSpec.Testing (planTesting)

-- | A law over a data value and an integer refined to 1..1000: the
-- generators must draw the integer from that range.
purse :: String
purse = unlines
  [ "unit example.purse"
   ++ "\n", ""
  , "type Purse is a record{  coins :: Int64} end type\n"
  , "function spend (p :: Purse) (amount :: Int32 where amount >= 1 && amount <= 1000) -> Int32 is amount end function\n"
  , "law \"|spending| is definition : for all (p :: Purse) (amount :: Int32 where amount >= 1 && amount <= 1000) => spend p amount >= 1 end for all end definition end law"
  , "\nend unit" ]

tests :: String -> Either [Diagnostic] String
tests target = do
  files <- compileCore 64 defaultGeneration [Source "purse.lawspec" purse] >>= planTesting >>= emitPlan target
  pure (concat [artifactContent f | f <- files, artifactPlacement f == "test"])

-- | A generator that strays outside a refined range either discards most cases
-- or tests inputs the law never promised to accept, so each target must narrow
-- generation to the declared bounds. ref:DEC-planned-generation
-- ref:REQ-refined-generation-bounds
test_generationStaysWithinRefinedBoundsOnEveryTarget :: Spec
test_generationStaysWithinRefinedBoundsOnEveryTarget = describe "refinement bounds" $
  mapM_ (\(target, range) -> it ("narrow generation on " ++ target) $
    fmap (range `isInfixOf`) (tests target) `shouldBe` Right True)
    [ ("python", "st.integers(min_value=1, max_value=1000)")
    , ("javascript", "{min: 1n, max: 1000n}")
    , ("go", "Range(1, 1000)")
    , ("java", "integers(1, 1000)")
    , ("kotlin", "1..1000")
    , ("haskell", "1 1000") ]

-- | The adopter's nested status: a wrapper bounded to 100..599 out of Int32.
statuses :: String
statuses = unlines
  [ "unit example.statuses", ""
  , "wrapper HttpStatus is Int32 where value >= 100 and value <= 599 end wrapper"
  , "wrapper Floor is Int32 where value >= 7 end wrapper"
  , "wrapper Name is Text where prelude.length value > 0 end wrapper"
  , "type Plain is a record{ count :: Int32 label :: Text } end type"
  , "end unit" ]

rangesOf :: String -> Either [Diagnostic] [(String, [(Int, (Integer, Integer))])]
rangesOf source = do
  program <- compileCore 64 defaultGeneration [Source "statuses.lawspec" source]
  pure [ (C.constructorName constructor, fieldRanges 64 constructor)
       | declaration <- C.programDataDeclarations program
       , constructor <- C.dataConstructors declaration
       , C.constructorName constructor `elem` ["HttpStatus", "Floor", "Name", "Plain"] ]

-- | A constructor's predicates bound its integer fields, intersected with the
-- field type's own range; other fields draw as before.
-- ref:DEC-nested-refinement-draws
test_constructorFieldsCarryTheirRanges :: Spec
test_constructorFieldsCarryTheirRanges = describe "constructor field ranges" $
  it "reads the range a wrapper's restriction leaves its field" $
    fmap (filter (not . null . snd)) (rangesOf statuses) `shouldBe`
      Right [("HttpStatus", [(0, (100, 599))]), ("Floor", [(0, (7, 2147483647))])]
