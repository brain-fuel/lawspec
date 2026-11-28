-- | A regression guard for generated tests: both readable and compact output
-- must stay proportional to the specification and its registered obligations.
-- Fixed runtime libraries are separate artifacts, not copied per case.
-- ref:DEC-planned-generation ref:DEC-readable-output-default
module LawSpec.Testing.Size (SizeBudget(..), testSizeBudget, quantifiedFields, checkTestSize) where

import Data.Aeson (Value(..))
import Data.Foldable (toList)
import qualified Data.Aeson.KeyMap as K
import qualified Data.ByteString as B
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Data.Text.Encoding as T
import LawSpec.Common (Artifact(..), Source(..))

data SizeBudget = SizeBudget { maximumTestBytes :: Integer, maximumTestLines :: Integer }
  deriving (Eq, Show)

-- These are source-size regression limits, not startup or execution budgets.
-- Counting bytes also catches expanded code hidden on a single compact line.
-- A law over a record lists boundary values of the whole record, a field a
-- line, so each field a law quantifies over adds its own allowance; a wide
-- record's laws are proportional to the record, not to its source alone.
-- ref:DEC-independent-refinement-obligations
testSizeBudget :: [Source] -> Int -> Integer -> SizeBudget
testSizeBudget sources obligations fields = SizeBudget
  (32768 + 48 * sourceBytes + 4096 * toInteger obligations + 2048 * fields)
  (512 + 2 * sourceBytes + 128 * toInteger obligations + 48 * fields)
  where
    sourceBytes = sum [toInteger (B.length (T.encodeUtf8 (T.pack (content source)))) | source <- sources]

-- | The fields the laws of a planGeneration response quantify over: for each
-- input of each law whose type is a record, its fields, counted through
-- records nested in it once each. Inputs of other types count nothing.
quantifiedFields :: Value -> Integer
quantifiedFields response = sum [width [] (field "type" input) | law <- list "laws" response, input <- list "inputs" law]
  where
    list key value = case value of
      Object o | Just (Array items) <- K.lookup key o -> toList items
      _ -> []
    field key value = case value of
      Object o -> fromMaybe Null (K.lookup key o)
      _ -> Null
    text value = case value of String t -> Just (T.unpack t); _ -> Nothing
    records = M.fromList [ (name, [field "type" f | c <- list "constructors" d, f <- list "fields" c])
                         | d <- list "dataTypes" response, Just name <- [text (field "id" d)] ]
    width seen ty = case text (field "name" ty) of
      Just name | name `notElem` seen, Just fs <- M.lookup name records ->
        sum [1 + width (name : seen) f | f <- fs]
      _ -> 0

checkTestSize :: SizeBudget -> Artifact -> Either String ()
checkTestSize budget artifact
  | ownership artifact /= "generated" || artifactPlacement artifact /= "test" = Right ()
  | bytes <= maximumTestBytes budget && lineCount <= maximumTestLines budget = Right ()
  | otherwise = Left (artifactPath artifact ++ ": generated test exceeds the compact-code budget (" ++
      show bytes ++ " bytes, " ++ show lineCount ++ " lines; limits " ++
      show (maximumTestBytes budget) ++ " bytes, " ++ show (maximumTestLines budget) ++ " lines)")
  where
    bytes = toInteger (B.length (T.encodeUtf8 (T.pack (artifactContent artifact))))
    lineCount = toInteger (length (lines (artifactContent artifact)))
