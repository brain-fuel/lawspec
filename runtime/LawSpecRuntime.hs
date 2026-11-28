{-# LANGUAGE ExistentialQuantification #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE FunctionalDependencies #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeSynonymInstances #-}

-- | The portable scalar domain. No test framework or target runtime dependencies.
--
-- A law must mean the same thing on every target, so this module implements
-- LawSpec's own arithmetic, equality and conversions instead of the Prelude's:
-- integers reach a bounded type only through a checked conversion, never
-- wrapping as Int does, exact division gives a Rational, decimals are exact,
-- and floats follow IEEE 754 at their declared precision. It is emitted
-- unchanged into every generated Haskell project, so the generated tests and
-- the adapters share one definition of the domain.
-- ref:DEC-portable-exact-arithmetic ref:ieee-754 ref:decimal-arithmetic
-- ref:DEC-typed-core-boundary
module LawSpecRuntime where

import Control.Concurrent (Chan, MVar, forkIO, killThread, modifyMVar, newChan, newEmptyMVar, newMVar, putMVar, readChan, readMVar, takeMVar, threadDelay, tryPutMVar, writeChan, yield)
import Control.Exception (ErrorCall (..), Exception, SomeException (..), catch, displayException, evaluate, finally, fromException, throwIO, toException, try)
import Control.Monad (filterM, foldM, forM, forM_, replicateM)
import Data.Bits (bit, finiteBitSize, rotateR, setBit, shiftL, shiftR, testBit, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Builder as BB
import qualified Data.ByteString.Lazy as BL
import Data.Char (chr, isDigit, ord, toLower)
import Data.Complex (Complex ((:+)))
import Data.Dynamic (Dynamic, dynTypeRep, fromDynamic, toDyn)
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef, writeIORef)
import Data.Int
import qualified Data.IntMap.Strict as IM
import Data.List (find, intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, sort, sortBy, stripPrefix)
import Data.Ratio
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Typeable (Proxy (..), Typeable, cast, typeRep)
import Data.Unique (Unique, hashUnique, newUnique)
import Data.Word
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Float
  ( castDoubleToWord64,
    castFloatToWord32,
    castWord32ToFloat,
    castWord64ToDouble,
    double2Float,
    float2Double,
  )
import qualified Network.Socket as Socket
import Numeric (readHex, showHex)
import qualified System.Directory as Directory
import System.Environment (lookupEnv)
import qualified System.Environment as Environment
import System.IO (IOMode (ReadMode), withBinaryFile)
import System.IO.Unsafe (unsafePerformIO)
import System.Timeout (timeout)

data Family
  = Boolean
  | IntegerFamily
  | Exact
  | Floating
  | Complex
  | Character
  | Sequence
  | Identity
  | Absence
  deriving (Eq, Show)

data Primitive = Primitive
  { primitiveName :: String,
    family :: Family,
    width :: Maybe Int,
    signed :: Bool
  }
  deriving (Eq, Show)

primitives :: [Primitive]
primitives =
  [Primitive "Bool" Boolean Nothing False]
    ++ [ Primitive (p ++ show w) IntegerFamily (Just w) s
       | (p, s) <- [("Int", True), ("UInt", False)],
         w <- [8, 16, 32, 64]
       ]
    ++ [ Primitive n IntegerFamily Nothing s
       | (n, s) <-
           [ ("IntSize", True),
             ("UIntSize", False),
             ("UIntPtr", False),
             ("Integer", True),
             ("BigInt", True),
             ("BigUInt", False)
           ]
       ]
    ++ [ Primitive n f w False
       | (n, f, w) <-
           [ ("Decimal", Exact, Nothing),
             ("Rational", Exact, Nothing),
             ("Float32", Floating, Just 32),
             ("Float64", Floating, Just 64),
             ("Complex64", Complex, Just 32),
             ("Complex128", Complex, Just 64)
           ]
       ]
    ++ [ Primitive n f Nothing False
       | (f, ns) <-
           [ (Character, ["Char", "CodePoint", "CodeUnit16"]),
             (Sequence, ["Text", "CodePointText", "Utf16Text", "Bytes"]),
             (Identity, ["Symbol"]),
             (Absence, ["Unit", "Null", "Undefined"])
           ],
         n <- ns
       ]

primitive :: String -> Maybe Primitive
primitive n = find ((== n) . primitiveName) primitives

isInteger, isExact, isInexact, isNumeric :: String -> Bool
isInteger n = maybe False ((== IntegerFamily) . family) (primitive n)
isExact n = isInteger n || n `elem` ["Decimal", "Rational"]
isInexact n = n `elem` ["Float32", "Float64", "Complex64", "Complex128"]
isNumeric n = isExact n || isInexact n

integerBounds :: Int -> String -> Maybe (Integer, Integer)
integerBounds machine n = do
  p <- primitive n
  w <-
    if n `elem` ["IntSize", "UIntSize", "UIntPtr"]
      then Just machine
      else width p
  if family p /= IntegerFamily
    then Nothing
    else
      pure $
        if signed p then (negate (2 ^ (w - 1)), 2 ^ (w - 1) - 1) else (0, 2 ^ w - 1)

-- | Ordered finite rows retain factories, so each test attempt materializes
-- values in its own symbol context. Shared suffixes and inclusive integer
-- ranges remain lazy; no expanded Cartesian table is retained.
-- ref:DEC-planned-generation
data FiniteCover value
  = FiniteCopies Integer
  | FiniteBranches [(FiniteDomain value, FiniteCover value)]

data FiniteDomain value
  = FiniteValues [value]
  | FiniteRange Integer Integer (Integer -> value)

finiteCases :: FiniteCover value -> [(Integer, [value])]
finiteCases cover = zip [0 ..] (walk [] cover)
  where
    walk prefix (FiniteCopies count)
      | count < 0 = error "invalid finite cover"
      | otherwise = [reverse prefix | _ <- [1 .. count]]
    walk prefix (FiniteBranches branches) =
      [row | (domain, suffix) <- branches, value <- values domain, row <- walk (value : prefix) suffix]
    values (FiniteValues entries) = entries
    values (FiniteRange first last factory) = map factory [first .. last]

-- | Raw strings travel as numeric code points/units,
-- never JSON surrogate strings.
data Scalar
  = SInteger String Integer
  | SBool Bool
  | SDecimal Integer Integer
  | SRational Integer Integer
  | SFloat String String
  | SComplex String Scalar Scalar
  | SSequence String [Int]
  | SCharacter String Int
  | SSymbol String String
  | SScopedSymbol SymbolContext String String
  | SAbsent String
  | SPresent String (Maybe Scalar)
  | SList [Scalar]
  | SData String [Scalar]
  | -- A handle: a value only adapters create, passed along unopened. Its
    -- label is the handle type's identity; equality is the handle's identity.
    SHandle String Handle
  deriving (Eq, Show)

-- | A handle's value is the adapter's own, kept with a Unique that is its
-- identity. LawSpec never builds, inspects or orders one.
data Handle = Handle Unique Dynamic

instance Eq Handle where
  Handle a _ == Handle b _ = a == b

instance Show Handle where
  show h = "<handle #" ++ show (handleNumber h) ++ ">"

-- | Wraps an adapter's value as a new handle, distinct from every other.
handle :: (Typeable a) => a -> IO Handle
handle value = do
  identity <- newUnique
  pure (Handle identity (toDyn value))

-- | The value a handle wraps, at the type it was made with.
fromHandle :: forall a. (Typeable a) => Handle -> a
fromHandle (Handle _ value) = case fromDynamic value of
  Just native -> native
  Nothing ->
    error
      ( "handle holds a "
          ++ show (dynTypeRep value)
          ++ ", not a "
          ++ show (typeRep (Proxy :: Proxy a))
      )

-- | A new handle around a native value, for codecs of bound handle types.
wrapHandle :: (Typeable a) => a -> Handle
wrapHandle value = unsafePerformIO (value `seq` handle value)
{-# NOINLINE wrapHandle #-}

handleNumber :: Handle -> Int
handleNumber (Handle identity _) = hashUnique identity

scalarName :: Scalar -> String
scalarName (SInteger t _) = t
scalarName (SBool _) = "Bool"
scalarName (SDecimal _ _) = "Decimal"
scalarName (SRational _ _) = "Rational"
scalarName (SFloat t _) = t
scalarName (SComplex t _ _) = t
scalarName (SSequence t _) = t
scalarName (SCharacter t _) = t
scalarName (SSymbol _ _) = "Symbol"
scalarName (SScopedSymbol _ _ _) = "Symbol"
scalarName (SAbsent t) = t
scalarName (SPresent t _) = t
scalarName (SList _) = "List"
scalarName (SData tag _) = takeWhile (/= ':') tag
scalarName (SHandle t _) = t

floatScalar :: String -> Double -> Scalar
floatScalar t x =
  SFloat t
    $ pad (if t == "Float32" then 8 else 16)
    $ if t == "Float32"
      then showHex (castFloatToWord32 (double2Float x)) ""
      else showHex (castDoubleToWord64 x) ""
  where
    pad n s = replicate (n - length s) '0' ++ s

floatValue :: Scalar -> Double
floatValue (SFloat t bits) = case readHex bits of
  [(n, "")] ->
    if t == "Float32"
      then float2Double (castWord32ToFloat (fromInteger n))
      else castWord64ToDouble (fromInteger n)
  _ -> error "invalid internal float bits"
floatValue _ = error "not a float"

exactValue :: Scalar -> Either String Rational
exactValue (SInteger _ n) = Right (n % 1)
exactValue (SRational n d) | d /= 0 = Right (n % d)
exactValue (SDecimal c e) = Right (if e >= 0 then c * 10 ^ e % 1 else c % 10 ^ (-e))
exactValue _ = Left "requires an exact numeric value"

reduced :: Rational -> Scalar
reduced r = SRational (numerator r) (denominator r)

decimal :: Rational -> Either String Scalar
decimal r = go (denominator r) 0 0
  where
    go d a b
      | d `mod` 2 == 0 = go (d `div` 2) (a + 1) b
      | d `mod` 5 == 0 = go (d `div` 5) a (b + 1)
      | d /= 1 =
          Left "conversion to Decimal is not finite; use prelude.round"
      | otherwise =
          let scale = max a b
           in Right
                ( SDecimal
                    (numerator r * 2 ^ (scale - a) * 5 ^ (scale - b))
                    (-scale)
                )

validateScalar :: Int -> Scalar -> Either String Scalar
validateScalar machine s = case s of
  SInteger t n
    | not (isInteger t) -> Left "unknown integer type"
    | t == "BigUInt" && n < 0 -> Left "BigUInt cannot be negative"
    | Just (lo, hi) <- integerBounds machine t,
      n < lo || n > hi ->
        Left ("integer outside " ++ t ++ " range")
    | otherwise -> Right s
  SRational n d
    | d == 0 -> Left "Rational denominator cannot be zero"
    | otherwise -> Right (reduced (n % d))
  SCharacter t c
    | validUnit t c -> Right s
    | otherwise -> Left ("invalid " ++ t ++ " representation")
  SSequence t xs
    | t `elem` ["Text", "CodePointText", "Utf16Text", "Bytes"],
      all (validUnit t) xs ->
        Right s
    | otherwise -> Left ("invalid " ++ t ++ " representation")
  SFloat t bits
    | t `elem` ["Float32", "Float64"],
      length bits == (if t == "Float32" then 8 else 16),
      [(_, "")] <- (readHex bits :: [(Integer, String)]) ->
        Right s
    | otherwise -> Left "invalid IEEE bit representation"
  SComplex t r i
    | t `elem` ["Complex64", "Complex128"],
      all
        ( (== if t == "Complex64" then "Float32" else "Float64")
            . scalarName
        )
        [r, i] ->
        SComplex t
          <$> validateScalar machine r
          <*> validateScalar machine i
    | otherwise -> Left "complex component precision mismatch"
  SScopedSymbol _ i d
    | all (validUnit "Text" . ord) (i ++ d) -> Right s
    | otherwise ->
        Left
          "Symbol IDs and descriptions must contain Unicode scalars"
  SSymbol i d
    | all (validUnit "Text" . ord) (i ++ d) -> Right s
    | otherwise ->
        Left
          "Symbol IDs and descriptions must contain Unicode scalars"
  SAbsent t
    | t `elem` ["Unit", "Null", "Undefined"] -> Right s
    | otherwise -> Left "unknown absence value"
  SPresent t v
    | t `elem` ["Nullable", "Optional"] ->
        SPresent t <$> traverse (validateScalar machine) v
    | otherwise -> Left "unknown presence type"
  _ -> Right s

validUnit :: String -> Int -> Bool
validUnit t c
  | t == "Bytes" = c >= 0 && c <= 255
  | t `elem` ["CodeUnit16", "Utf16Text"] = c >= 0 && c <= 65535
  | t `elem` ["CodePoint", "CodePointText"] = c >= 0 && c <= 1114111
  | t `elem` ["Char", "Text"] =
      c >= 0 && c <= 1114111 && (c < 55296 || c > 57343)
  | otherwise = False

promote :: String -> String -> String -> Either String String
promote op a b
  | not (isNumeric a && isNumeric b) =
      Left "arithmetic requires numeric operands (Bool is not an integer)"
  | isExact a /= isExact b =
      Left "exact/inexact mixing requires an explicit conversion"
  | op `elem` ["quot", "rem", "pow"] =
      if isInteger a && isInteger b
        then Right "Integer"
        else Left "quot/rem/pow require integer operands"
  | isExact a =
      Right $
        if op == "/" || "Rational" `elem` [a, b]
          then "Rational"
          else if "Decimal" `elem` [a, b] then "Decimal" else "Integer"
  | otherwise =
      Right $
        if any (`elem` ["Complex64", "Complex128"]) [a, b]
          then
            if any (`elem` ["Float64", "Complex128"]) [a, b]
              then "Complex128"
              else "Complex64"
          else if "Float64" `elem` [a, b] then "Float64" else "Float32"

-- | A value moved into a scalar type, or an error saying why it cannot be.
converted :: Int -> String -> Scalar -> Scalar
converted bits t = either error id . convertScalar bits t

convertScalar :: Int -> String -> Scalar -> Either String Scalar
convertScalar machine t s
  | t == scalarName s = validateScalar machine s
  | isInteger t = do
      r <- exactValue s
      if denominator r /= 1
        then Left ("fractional conversion to " ++ t)
        else validateScalar machine (SInteger t (numerator r))
  | t == "Rational" = reduced <$> exactValue s
  | t == "Decimal" = exactValue s >>= decimal
  | t `elem` ["Float32", "Float64"] =
      if isExact (scalarName s)
        then
          ( \r ->
              if t == "Float32"
                then SFloat t (pad8 (showHex (castFloatToWord32 (fromRational r)) ""))
                else floatScalar t (fromRational r)
          )
            <$> exactValue s
        else case s of
          SFloat _ _ -> Right (floatScalar t (floatValue s))
          _ -> Left "conversion requires a real number"
  | t `elem` ["Complex64", "Complex128"] =
      let component = if t == "Complex64" then "Float32" else "Float64"
       in case s of
            SComplex _ r i ->
              SComplex t
                <$> convertScalar machine component r
                <*> convertScalar machine component i
            _ ->
              SComplex t
                <$> convertScalar machine component s
                <*> pure (floatScalar component 0)
  | otherwise = Left ("cannot convert " ++ scalarName s ++ " to " ++ t)

scalarBoundaries :: Int -> String -> [Scalar]
scalarBoundaries machine t
  | isInteger t = map (SInteger t) $ case integerBounds machine t of
      Just (lo, hi) -> [lo, max lo (-1), 0, hi]
      Nothing ->
        if t == "BigUInt"
          then [0, 1, 2 ^ (128 :: Int)]
          else [-2 ^ (128 :: Int), -1, 0, 2 ^ (128 :: Int)]
  | otherwise = case t of
      "Bool" -> map SBool [False, True]
      "Decimal" -> [SDecimal 0 0, SDecimal 1 (-1), SDecimal (-123) 100]
      "Rational" -> [SRational 0 1, SRational 1 2, SRational (-2) 3]
      "Float32" -> floats t
      "Float64" -> floats t
      "Complex64" ->
        [ SComplex t x y
        | (x, y) <- zip (floats "Float32") (reverse (floats "Float32"))
        ]
      "Complex128" ->
        [ SComplex t x y
        | (x, y) <- zip (floats "Float64") (reverse (floats "Float64"))
        ]
      "Symbol" -> [SSymbol "a" "same", SSymbol "b" "same"]
      _
        | Just p <- primitive t,
          family p == Character ->
            map (SCharacter t) (units t)
        | Just p <- primitive t,
          family p == Sequence ->
            map (SSequence t) [[], units t]
        | otherwise -> [SAbsent t]
  where
    floats n =
      map (SFloat n) $
        if n == "Float32"
          then
            [ "00000000",
              "80000000",
              "3f800000",
              "bf800000",
              "7f800000",
              "ff800000",
              "7fc00000",
              "00000001",
              "007fffff",
              "00800000",
              "7f7fffff",
              "ff7fffff"
            ]
          else
            [ "0000000000000000",
              "8000000000000000",
              "3ff0000000000000",
              "bff0000000000000",
              "7ff0000000000000",
              "fff0000000000000",
              "7ff8000000000000",
              "0000000000000001",
              "000fffffffffffff",
              "0010000000000000",
              "7fefffffffffffff",
              "ffefffffffffffff"
            ]
    units n
      | n == "Bytes" = [0, 127, 128, 255]
      | n `elem` ["Utf16Text", "CodeUnit16"] = [0, 55296, 56320, 65535]
      | n `elem` ["CodePointText", "CodePoint"] =
          [0, 55296, 128512, 1114111]
      | otherwise = [0, 97, 955, 128512, 1114111]

-- | The items from one index to another, clamped to the sequence.
sliceItems :: [a] -> Integer -> Integer -> [a]
sliceItems xs i j =
  let count = fromIntegral (length xs)
      start = max 0 (min count i)
      end = max start (min count j)
   in take (fromIntegral (end - start)) (drop (fromIntegral start) xs)

maybeItem :: Maybe Scalar -> Scalar
maybeItem (Just v) = SData "Maybe::Present" [v]
maybeItem Nothing = SData "Maybe::Absent" []

textScalar :: String -> Scalar
textScalar = SSequence "Text" . map ord

type Value = Scalar

allElements :: Scalar -> (Scalar -> Scalar) -> Scalar
allElements (SList values) predicate = SBool (all (truth . predicate) values)
allElements _ _ = error "expected List in element predicate"

mapElements :: Scalar -> (Scalar -> Scalar) -> Scalar
mapElements (SList values) body = SList (map body values)
mapElements _ _ = error "expected List in map"

filterElements :: Scalar -> (Scalar -> Scalar) -> Scalar
filterElements (SList values) predicate = SList (filter (truth . predicate) values)
filterElements _ _ = error "expected List in filter"

-- | A left fold takes the elements first to last; the step takes the
-- accumulator, then the element.
foldLeftElements :: Scalar -> Scalar -> (Scalar -> Scalar -> Scalar) -> Scalar
foldLeftElements (SList values) initial step = foldl step initial values
foldLeftElements _ _ _ = error "expected List in fold"

-- | A right fold takes the elements last to first, with the same step.
foldRightElements :: Scalar -> Scalar -> (Scalar -> Scalar -> Scalar) -> Scalar
foldRightElements (SList values) initial step = foldl step initial (reverse values)
foldRightElements _ _ _ = error "expected List in fold"

-- | Ordered three-valued search. Unknown is retained unless an item decides
-- the aggregate; a failed bounded inner search never proves absence.
searchElements :: Bool -> Scalar -> (Scalar -> Scalar) -> Scalar
searchElements universal (SList values) predicate = search (negate decisive) values
  where
    decisive = if universal then -1 else 1
    search result [] = SInteger "Int8" result
    search result (value : rest) = case predicate value of
      SInteger _ code
        | code == decisive -> SInteger "Int8" code
        | code == 0 -> search 0 rest
        | code == negate decisive -> search result rest
      _ -> error "invalid finite search outcome"
searchElements _ _ _ = error "finite search requires a List"

construct :: String -> [Scalar] -> Scalar
construct "List::Nil" [] = SList []
construct "List::Cons" [headValue, SList tailValues] =
  SList (headValue : tailValues)
construct "Maybe::Absent" [] = SData "Maybe::Absent" []
construct tag [value]
  | tag `elem` ["Maybe::Present", "Either::Left", "Either::Right"] =
      SData tag [value]
construct tag _ = error ("invalid constructor or arity: " ++ tag)

-- | Decode the compiler's parenthesized two-argument runtime type key.
eitherArguments :: String -> (String, String)
eitherArguments t = case stripPrefix "Either " t of
  Just body -> case arguments body of
    [a, b] | not (null a), not (null b) -> (a, b)
    _ -> error "invalid Either type key"
  Nothing -> error "Either type required"
  where
    arguments [] = []
    arguments (' ' : rest) = arguments rest
    arguments ('(' : rest) =
      let (value, remaining) = consume (1 :: Int) [] rest
       in value : arguments remaining
    arguments _ = error "invalid Either type key"
    consume 1 value (')' : rest) = (reverse value, rest)
    consume depth value ('(' : rest) = consume (depth + 1) ('(' : value) rest
    consume depth value (')' : rest) = consume (depth - 1) (')' : value) rest
    consume depth value (c : rest) = consume depth (c : value) rest
    consume _ _ [] = error "invalid Either type key"

mapSumFields :: (String -> Scalar -> Scalar) -> String -> Scalar -> Scalar
mapSumFields field t value = forceScalar result `seq` result
  where
    result
      | Just inner <- stripPrefix "Maybe " t = case value of
          SData "Maybe::Absent" [] -> value
          SData "Maybe::Present" [payload] ->
            SData "Maybe::Present" [field inner payload]
          _ -> error "invalid Maybe constructor or arity"
      | otherwise =
          let (left, right) = eitherArguments t
           in case value of
                SData "Either::Left" [payload] ->
                  SData "Either::Left" [field left payload]
                SData "Either::Right" [payload] ->
                  SData "Either::Right" [field right payload]
                _ -> error "invalid Either constructor or arity"

-- | Moves a value into the declared type, failing instead of wrapping or rounding
-- silently, because a bounded type is only ever reached through a checked
-- conversion. ref:DEC-portable-exact-arithmetic
convert :: String -> Scalar -> Int -> Scalar
convert t s bits
  | take 6 t == "Maybe " || take 7 t == "Either " =
      mapSumFields (\inner value -> convert inner value bits) t s
  | Just inner <- stripPrefix "List " t = case s of
      SList xs ->
        let result = SList (map (\x -> convert inner x bits) xs)
         in forceScalar result `seq` result
      _ -> error "List required"
  | Just inner <- strip "Nullable " t = presence "Nullable" "Null" inner
  | Just inner <- strip "Optional " t = presence "Optional" "Undefined" inner
  | isExact t,
    SFloat _ _ <- s =
      let x = floatValue s
       in if isNaN x || isInfinite x
            then error "non-finite exact conversion"
            else either error id (convertScalar bits t (reduced (toRational x)))
  | otherwise = either error id (convertScalar bits t s)
  where
    presence n absent inner = case s of
      SAbsent a | a == absent -> SPresent n Nothing
      SPresent k v
        | k == n ->
            SPresent n (fmap (\x -> convert inner x bits) v)
      _ -> error "tagged presence required"
    strip [] xs = Just xs
    strip (a : as) (b : bs) | a == b = strip as bs
    strip _ _ = Nothing

-- | Checks a value an adapter produced against its declared domain: native code
-- may return anything its own type allows, and a law quantifies only over the
-- declared domain. ref:DEC-portable-exact-arithmetic
validate :: String -> Scalar -> Int -> Scalar
validate t s bits
  | take 6 t == "Maybe " || take 7 t == "Either " =
      mapSumFields (\inner value -> validate inner value bits) t s
  | Just inner <- stripPrefix "List " t = case s of
      SList xs ->
        let result = SList (map (\x -> validate inner x bits) xs)
         in forceScalar result `seq` result
      _ -> error "List required"
  | take 9 t == "Nullable " || take 9 t == "Optional " = convert t s bits
  | scalarName s /= t = error ("invalid " ++ t ++ " representation")
  | otherwise = either error id (validateScalar bits s)

truth :: Scalar -> Bool
truth (SBool b) = b
truth _ = error "Bool required"

-- | Equality defined once for all targets instead of derived Eq: NaN differs from
-- itself, signed zeros are equal, handles and symbols compare by identity, and
-- data compares field by field. ref:DEC-portable-exact-arithmetic
eqSetTag :: String
eqSetTag = "lawspec.collections::type::EqSet::EqSetItems"

sameMembers :: [Scalar] -> [Scalar] -> Bool
sameMembers left right =
  all (\value -> any (equal value) right) left
    && all (\value -> any (equal value) left) right

distinctMembers :: [Scalar] -> Bool
distinctMembers = go []
  where
    go _ [] = True
    go previous (value : rest) = not (any (equal value) previous) && go (value : previous) rest

equal :: Scalar -> Scalar -> Bool
equal a b
  | SData tag [SList xs] <- a,
    SData other [SList ys] <- b,
    tag == eqSetTag && other == eqSetTag =
      sameMembers xs ys
  | SData tag xs <- a,
    SData other ys <- b =
      tag == other && length xs == length ys && and (zipWith equal xs ys)
  | SList xs <- a,
    SList ys <- b =
      length xs == length ys && and (zipWith equal xs ys)
  | isInexact (scalarName a) && isInexact (scalarName b) =
      truth (binary "==" a b)
  | isExact (scalarName a) && isExact (scalarName b) =
      exactValue a == exactValue b
  | SFloat _ _ <- a, SFloat _ _ <- b = floatValue a == floatValue b
  | SComplex _ r i <- a, SComplex _ s j <- b = equal r s && equal i j
  | SPresent n x <- a,
    SPresent m y <- b =
      n == m && case (x, y) of
        (Nothing, Nothing) -> True
        (Just p, Just q) -> equal p q
        _ -> False
  | SSymbol i _ <- a, SSymbol j _ <- b = i == j
  | SScopedSymbol scope i _ <- a,
    SScopedSymbol other j _ <- b =
      scope == other && i == j
  | otherwise = a == b

-- | Applies a LawSpec operator with LawSpec's semantics rather than the
-- Prelude's, so a law computes the same result on every target.
-- ref:DEC-portable-exact-arithmetic ref:ieee-754
binary :: String -> Scalar -> Scalar -> Scalar
binary op a b
  | op `elem` ["==", "!="],
    not (isNumeric (scalarName a)) =
      SBool (if op == "==" then equal a b else not (equal a b))
binary op a b = either error run (promote op (scalarName a) (scalarName b))
  where
    run t
      | isExact (scalarName a) =
          let x = either error id (exactValue a)
              y = either error id (exactValue b)
              result = case op of
                "+" -> x + y
                "-" -> x - y
                "*" -> x * y
                "/" -> x / y
                _ -> error "unknown arithmetic operator"
           in if op `elem` ["<", "<=", ">", ">=", "==", "!="]
                then SBool (compareWith op x y)
                else
                  if op == "quot"
                    then SInteger "Integer" (numerator x `quot` numerator y)
                    else
                      if op == "rem"
                        then SInteger "Integer" (numerator x `rem` numerator y)
                        else
                          if op == "pow"
                            then
                              if numerator y < 0
                                then error "negative exponent"
                                else SInteger "Integer" (numerator x ^ numerator y)
                            else convert t (reduced result) 64
      | t `elem` ["Complex64", "Complex128"] =
          let component = if t == "Complex64" then "Float32" else "Float64"
              pair (SComplex _ r i) = (floatValue r, floatValue i)
              pair s = (floatValue s, 0)
              (ar, ai) = pair a
              (br, bi) = pair b
              rnd = floatValue . floatScalar component
              d = rnd (rnd (br * br) + rnd (bi * bi))
              (re, im) = case op of
                "+" -> (ar + br, ai + bi)
                "-" -> (ar - br, ai - bi)
                "*" -> (rnd (ar * br) - rnd (ai * bi), rnd (ar * bi) + rnd (ai * br))
                "/" ->
                  ( rnd (rnd (ar * br) + rnd (ai * bi)) / d,
                    rnd (rnd (ai * br) - rnd (ar * bi)) / d
                  )
                _ -> error "complex values are not ordered"
           in if op == "=="
                then SBool (ar == br && ai == bi)
                else
                  if op == "!="
                    then SBool (ar /= br || ai /= bi)
                    else SComplex t (floatScalar component re) (floatScalar component im)
      | otherwise =
          let x = floatValue a
              y = floatValue b
              result = case op of
                "+" -> x + y
                "-" -> x - y
                "*" -> x * y
                "/" -> x / y
                _ -> error "unknown operator"
           in if op `elem` ["<", "<=", ">", ">=", "==", "!="]
                then SBool (compareWith op x y)
                else floatScalar t result
    compareWith "<" x y = x < y
    compareWith "<=" x y = x <= y
    compareWith ">" x y = x > y
    compareWith ">=" x y = x >= y
    compareWith "==" x y = x == y
    compareWith "!=" x y = x /= y
    compareWith _ _ _ = error "unknown comparison"

-- An async adapter's IO result, awaited where it is called. Adapters are
-- functions of their arguments, so running the action in place is safe.
awaitTask :: IO a -> a
awaitTask action = unsafePerformIO action
{-# NOINLINE awaitTask #-}

-- | The portable total order. Exact numbers by value, sequences by unit, False
-- before True, absence before presence, lists element by element, Nothing
-- before Just, and other data by constructor identity, then fields left to
-- right.
compareValues :: Scalar -> Scalar -> Either String Ordering
compareValues a b = case (a, b) of
  (SBool x, SBool y) -> Right (compare x y)
  (SSequence _ x, SSequence _ y) -> Right (compare x y)
  (SCharacter _ x, SCharacter _ y) -> Right (compare x y)
  (SAbsent _, SAbsent _) -> Right EQ
  (SHandle _ x, SHandle _ y)
    | x == y -> Right EQ
    | otherwise -> Left "handles have no portable order"
  (SPresent _ x, SPresent _ y) -> optional x y
  (SList xs, SList ys) -> items xs ys
  (SData s xs, SData t ys)
    | s == t -> items xs ys
    | s == "Maybe::Absent" && t == "Maybe::Present" -> Right LT
    | s == "Maybe::Present" && t == "Maybe::Absent" -> Right GT
    | otherwise -> Right (compare s t)
  _ | isExact (scalarName a) && isExact (scalarName b) -> compare <$> exactRatio a <*> exactRatio b
  _ -> Left "values have no portable order"
  where
    optional Nothing Nothing = Right EQ
    optional Nothing (Just _) = Right LT
    optional (Just _) Nothing = Right GT
    optional (Just x) (Just y) = compareValues x y
    items [] [] = Right EQ
    items [] _ = Right LT
    items _ [] = Right GT
    items (x : xs) (y : ys) = compareValues x y >>= \order -> if order == EQ then items xs ys else Right order
    exactRatio value = case value of
      SInteger _ n -> Right (fromInteger n :: Rational)
      SDecimal c e -> Right (fromInteger c * (10 ^^ e))
      SRational n d -> Right (n % d)
      _ -> Left "exact value required"

-- | A Set's items or a KeyVal's entries sorted by key, keeping the last of
-- equal keys.
canonicalItems :: Bool -> [Scalar] -> [Scalar]
canonicalItems keyed values = foldr keepLast [] (sortBy order values)
  where
    key value = case (keyed, value) of
      (True, SData _ (k : _)) -> k
      _ -> value
    order x y = either (const EQ) id (compareValues (key x) (key y))
    keepLast item rest = case rest of
      next : others | order item next == EQ -> next : others
      _ -> item : rest

helper :: String -> [Scalar] -> Int -> Scalar
helper n args bits = case (n, args) of
  ("incompleteSearch", [SSequence "Text" reason]) -> error (map chr reason)
  -- Sequences: Text and Bytes hold their units, a List its values; a slice
  -- is clamped.
  ("append", [SSequence t a, SSequence _ b]) -> SSequence t (a ++ b)
  ("append", [SList a, SList b]) -> SList (a ++ b)
  ("slice", [SSequence t xs, SInteger _ i, SInteger _ j]) -> SSequence t (sliceItems xs i j)
  ("slice", [SList xs, SInteger _ i, SInteger _ j]) -> SList (sliceItems xs i j)
  ("at", [SList xs, SInteger _ i]) -> maybeItem (if i >= 0 && i < fromIntegral (length xs) then Just (xs !! fromIntegral i) else Nothing)
  ("at", [SSequence "Bytes" xs, SInteger _ i]) -> maybeItem (if i >= 0 && i < fromIntegral (length xs) then Just (SInteger "UInt8" (fromIntegral (xs !! fromIntegral i))) else Nothing)
  ("range", [SInteger t lo, SInteger _ hi]) -> SList [SInteger t k | k <- [lo .. hi - 1]]
  ("octets", [SSequence "Bytes" xs]) -> SList [SInteger "UInt8" (fromIntegral x) | x <- xs]
  ("bytesOf", [SList xs]) -> SSequence "Bytes" [fromIntegral k | SInteger _ k <- xs]
  ("utf8", [SSequence _ t]) -> SSequence "Bytes" (map fromIntegral (B.unpack (TE.encodeUtf8 (T.pack (map chr t)))))
  ("utf16", [SSequence _ t]) -> SSequence "Utf16Text" (concatMap utf16Units t)
  ("textOf", [SInteger _ k]) -> textScalar (show k)
  ("join", [SSequence _ separator, SList parts]) -> SSequence "Text" (intercalate separator [p | SSequence _ p <- parts])
  ("split", [SSequence _ separator, SSequence _ text]) -> SList (map (SSequence "Text") (splitText separator text))
  ("trim", [SSequence _ text]) -> SSequence "Text" (trimText text)
  ("isUnicodeWhitespace", [SSequence _ text]) -> SBool (all textWhiteSpace text)
  ("trimAsciiControl", [SSequence _ text]) -> SSequence "Text" (trimAsciiControlText text)
  ("caseFold", [SSequence _ text]) -> SSequence "Text" (caseFoldText text)
  ("blake3", [SSequence _ octets]) -> blake3Scalar (blake3 (map fromIntegral octets))
  ("blake3Keyed", [SSequence _ key, SSequence _ octets])
    | length key == 32 -> blake3Scalar (blake3Keyed (map fromIntegral key) (map fromIntegral octets))
    | otherwise -> error "blake3Keyed: the key is 32 bytes"
  ("blake3DeriveKey", [SSequence _ context, SSequence _ octets]) ->
    blake3Scalar (blake3DeriveKey (B.unpack (TE.encodeUtf8 (T.pack (map chr context)))) (map fromIntegral octets))
  ("words", [SSequence _ text]) -> SList (map (SSequence "Text") (wordsOfText text))
  ("lines", [SSequence _ text]) -> SList (map (SSequence "Text") (linesOfText text))
  ("startsWith", [SSequence _ t, SSequence _ p]) -> SBool (p `isPrefixOf` t)
  ("endsWith", [SSequence _ t, SSequence _ p]) -> SBool (p `isSuffixOf` t)
  ("textContains", [SSequence _ t, SSequence _ p]) -> SBool (p `isInfixOf` t)
  ("regexMatches", [SSequence _ p, SSequence _ t]) -> SBool (either error id (regexMatches (map chr p) t))
  ("recorded", [SSequence _ key, value]) -> unsafePerformIO (recorded (map chr key) value)
  ("acquireResource", [SSequence _ kind]) -> unsafePerformIO (textScalar <$> acquireResource (map chr kind))
  ("releaseResource", [SSequence _ kind, SSequence _ value]) ->
    unsafePerformIO (releaseResource (map chr kind) (map chr value) >> pure (SBool True))
  ("freePort", [_]) -> unsafePerformIO (SInteger "Int32" . fromIntegral <$> freePort)
  ("checked", [v]) -> forceScalar v `seq` SBool True
  ("select", [c, a, b]) -> if truth c then a else b
  ("compare", [x, y]) -> case compareValues x y of
    Right order ->
      SData
        ( "lawspec.collections::type::Ordering::"
            ++ case order of LT -> "Less"; EQ -> "Equal"; GT -> "Greater"
        )
        []
    Left message -> error message
  ("length", [SSequence _ xs]) -> SInteger "Integer" (fromIntegral (length xs))
  ("length", [SList xs]) -> SInteger "Integer" (fromIntegral (length xs))
  ("isPresent", [SPresent _ v]) -> SBool (case v of Just _ -> True; _ -> False)
  ("presentValue", [SPresent _ (Just v)]) -> v
  ("real", [SComplex _ r _]) -> r
  ("imag", [SComplex _ _ i]) -> i
  ("quot", [a, b]) -> binary "quot" a b
  ("pow", [a, b]) -> binary "pow" a b
  ("rem", [a, b]) -> binary "rem" a b
  ("negate", [a]) | isExact (scalarName a) -> binary "-" (SInteger "BigInt" 0) a
  ("negate", [SComplex t r i]) ->
    SComplex t (helper "negate" [r] bits) (helper "negate" [i] bits)
  ("negate", [a]) -> floatScalar (scalarName a) (negate (floatValue a))
  ("isNaN", [a]) -> SBool (isNaN (floatValue a))
  ("isInfinite", [a]) -> SBool (isInfinite (floatValue a))
  ("isFinite", [a]) ->
    SBool (not (isNaN (floatValue a) || isInfinite (floatValue a)))
  ("isNegativeZero", [a]) -> SBool (isNegativeZero (floatValue a))
  ("round", [a, b]) ->
    let x = either error id (exactValue a)
        scale = either error numerator (exactValue (convert "Int32" b bits))
        factor = if scale >= 0 then 10 ^ scale % 1 else 1 % 10 ^ (-scale)
     in either error id (decimal (fromInteger (round (x * factor)) / factor))
  (_, [a]) -> convert n a bits
  _ -> error "unknown helper or wrong arity"

sample :: String -> Int -> Int -> Scalar
sample t seed bits
  | take 9 t == "Nullable " || take 9 t == "Optional " =
      SPresent
        (take 8 t)
        ( if even seed
            then Nothing
            else Just (sample (drop 9 t) (seed `div` 2) bits)
        )
  | isInteger t =
      let bounds = integerBounds bits t
          n = case bounds of
            Just (lo, hi) -> lo + randomN `mod` (hi - lo + 1)
            Nothing ->
              if t == "BigUInt"
                then randomN
                else randomN - 2 ^ (255 :: Int)
       in SInteger t n
  | t == "Bool" = SBool (even seed)
  | t == "Decimal" =
      SDecimal (randomN - 2 ^ (255 :: Int)) (fromIntegral (seed `mod` 41 - 20))
  | t == "Rational" =
      reduced ((randomN - 2 ^ (255 :: Int)) % (randomN `mod` 2 ^ (128 :: Int) + 1))
  | t == "Float32" = SFloat t (pad 8 (showHex (randomN `mod` 2 ^ (32 :: Int)) ""))
  | t == "Float64" = SFloat t (pad 16 (showHex (randomN `mod` 2 ^ (64 :: Int)) ""))
  | t == "Complex64" || t == "Complex128" =
      let c = if t == "Complex64" then "Float32" else "Float64"
       in SComplex t (sample c seed bits) (sample c (seed `div` 7) bits)
  | t == "Symbol" = SSymbol (show seed) "same"
  | t `elem` ["Unit", "Null", "Undefined"] = SAbsent t
  | t `elem` ["Char", "CodePoint", "CodeUnit16"] = SCharacter t (unit randomN)
  | otherwise = SSequence t (map unit (take (seed `mod` 40) stream))
  where
    stream =
      drop
        1
        ( iterate
            (\n -> (n * 6364136223846793005 + 1442695040888963407) `mod` 2 ^ (256 :: Int))
            (fromIntegral seed)
        )
    randomN = stream !! 7
    maximumUnit =
      if t == "Bytes"
        then 256
        else if t `elem` ["CodeUnit16", "Utf16Text"] then 65536 else 1114112
    unit n =
      let c = fromInteger (n `mod` maximumUnit)
       in if validUnit t c then c else 0
    pad n s = replicate (n - length s) '0' ++ s

-- | Native support types preserve domains that lack a faithful Prelude type.
newtype Decimal = Decimal Rational deriving (Eq, Ord, Show)

newtype CodePointText = CodePointText [Char] deriving (Eq, Ord, Show)

newtype Utf16Text = Utf16Text [Word16] deriving (Eq, Ord, Show)

-- Context creation is the only effect needed for fixture Symbol identity.
-- Equality uses Unique directly, never a potentially colliding hash or label.
newtype SymbolContext = SymbolContext Unique deriving (Eq)

instance Show SymbolContext where
  show _ = "<SymbolContext>"

newSymbolContext :: IO SymbolContext
newSymbolContext = SymbolContext <$> newUnique

scopeSymbols :: SymbolContext -> Scalar -> Scalar
scopeSymbols scope value = case value of
  SSymbol identity description -> SScopedSymbol scope identity description
  SPresent name payload -> SPresent name (fmap (scopeSymbols scope) payload)
  SList values -> SList (map (scopeSymbols scope) values)
  SData tag fields -> SData tag (map (scopeSymbols scope) fields)
  _ -> value

data Symbol = Symbol String String | ScopedSymbol SymbolContext String String
  deriving (Show)

instance Eq Symbol where
  Symbol identity _ == Symbol other _ = identity == other
  ScopedSymbol scope identity _ == ScopedSymbol otherScope other _ =
    scope == otherScope && identity == other
  _ == _ = False

data Null = Null deriving (Eq, Ord, Show)

data Undefined = Undefined deriving (Eq, Ord, Show)

data Nullable a = NullValue | NullableValue a deriving (Eq, Ord, Show)

data Optional a = UndefinedValue | OptionalValue a deriving (Eq, Ord, Show)

class Native a where
  toNative :: String -> Scalar -> Int -> a
  fromNative :: String -> a -> Int -> Scalar

checkMachineBits :: Int -> ()
checkMachineBits bits
  | bits == finiteBitSize (0 :: Int) = ()
  | otherwise = error "machineBits does not match native architecture"

-- | A value that needs the machine profile's width to be the native one.
onMachine :: Int -> a -> a
onMachine bits value = checkMachineBits bits `seq` value

instance (Native a) => Native [a] where
  toNative t s bits = case (stripPrefix "List " t, validate t s bits) of
    (Just inner, SList xs) -> map (\x -> toNative inner x bits) xs
    _ -> error "List required"
  fromNative t xs bits = case stripPrefix "List " t of
    Just inner ->
      let result = SList (map (\x -> fromNative inner x bits) xs)
       in forceScalar result `seq` result
    Nothing -> error "List required"

instance (Native a) => Native (Maybe a) where
  toNative t s bits = case (stripPrefix "Maybe " t, validate t s bits) of
    (Just _, SData "Maybe::Absent" []) -> Nothing
    (Just inner, SData "Maybe::Present" [value]) ->
      Just (toNative inner value bits)
    _ -> error "Maybe required"
  fromNative t value bits = case stripPrefix "Maybe " t of
    Just inner ->
      let result = case value of
            Nothing -> SData "Maybe::Absent" []
            Just payload ->
              SData "Maybe::Present" [fromNative inner payload bits]
       in forceScalar result `seq` result
    Nothing -> error "Maybe required"

instance (Native a, Native b) => Native (Either a b) where
  toNative t s bits =
    let (left, right) = eitherArguments t
     in case validate t s bits of
          SData "Either::Left" [value] -> Left (toNative left value bits)
          SData "Either::Right" [value] -> Right (toNative right value bits)
          _ -> error "Either required"
  fromNative t value bits =
    let (left, right) = eitherArguments t
        result = case value of
          Left payload -> SData "Either::Left" [fromNative left payload bits]
          Right payload -> SData "Either::Right" [fromNative right payload bits]
     in forceScalar result `seq` result

instance Native Scalar where
  toNative = convert
  fromNative = validate

instance Native Bool where
  toNative t s bits = truth (validate t s bits)
  fromNative t x bits = validate t (SBool x) bits

instance Native Text where
  toNative t s bits = case validate t s bits of
    SSequence _ xs -> T.pack (map chr xs)
    _ -> error "Text required"
  fromNative t x bits = validate t (textScalar (T.unpack x)) bits

instance Native Rational where
  toNative t s bits = either error id (exactValue (convert t s bits))
  fromNative t x bits = validate t (reduced x) bits

instance Native Float where
  toNative t s bits = double2Float (floatValue (convert t s bits))
  fromNative t x bits = validate t (floatScalar t (float2Double x)) bits

instance Native Double where
  toNative t s bits = floatValue (convert t s bits)
  fromNative t x bits = validate t (floatScalar t x) bits

instance Native Int8 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Int16 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Int32 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Int64 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Word8 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Word16 where
  toNative "CodeUnit16" s bits = case validate "CodeUnit16" s bits of
    SCharacter _ c -> fromIntegral c
    _ -> error "CodeUnit16 required"
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    SCharacter "CodeUnit16" c -> fromIntegral c
    _ -> error "Word16 required"
  fromNative "CodeUnit16" x bits =
    validate "CodeUnit16" (SCharacter "CodeUnit16" (fromIntegral x)) bits
  fromNative t x bits =
    validate
      t
      ( if t == "CodeUnit16"
          then SCharacter t (fromIntegral x)
          else SInteger t (toInteger x)
      )
      bits

instance Native Word32 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Word64 where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Integer where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> fromInteger n
    _ -> error "integer required"
  fromNative t x bits = validate t (SInteger t (toInteger x)) bits

instance Native Int where
  toNative t s bits =
    if bits /= finiteBitSize (0 :: Int)
      then error "machineBits does not match native architecture"
      else case convert t s bits of
        SInteger _ n -> fromInteger n
        _ -> error "integer required"
  fromNative t x bits =
    if bits /= finiteBitSize (0 :: Int)
      then error "machineBits does not match native architecture"
      else validate t (SInteger t (toInteger x)) bits

instance Native Word where
  toNative t s bits =
    if bits /= finiteBitSize (0 :: Word)
      then error "machineBits does not match native architecture"
      else case convert t s bits of
        SInteger _ n -> fromInteger n
        _ -> error "integer required"
  fromNative t x bits =
    if bits /= finiteBitSize (0 :: Word)
      then error "machineBits does not match native architecture"
      else validate t (SInteger t (toInteger x)) bits

instance Native () where
  toNative t s bits = validate t s bits `seq` ()
  fromNative t x bits = x `seq` validate t (SAbsent "Unit") bits

pad8 :: String -> String
pad8 s = replicate (8 - length s) '0' ++ s

instance Native Char where
  toNative t s bits = case validate t s bits of
    SCharacter _ c -> chr c
    _ -> error "character required"
  fromNative t c bits = validate t (SCharacter t (ord c)) bits

instance Native (Complex Float) where
  toNative t s bits = case convert t s bits of
    SComplex _ r i -> double2Float (floatValue r) :+ double2Float (floatValue i)
    _ -> error "complex required"
  fromNative t (r :+ i) bits =
    validate
      t
      ( SComplex
          t
          (floatScalar "Float32" (float2Double r))
          (floatScalar "Float32" (float2Double i))
      )
      bits

instance Native (Complex Double) where
  toNative t s bits = case convert t s bits of
    SComplex _ r i -> floatValue r :+ floatValue i
    _ -> error "complex required"
  fromNative t (r :+ i) bits =
    validate
      t
      (SComplex t (floatScalar "Float64" r) (floatScalar "Float64" i))
      bits

instance Native ByteString where
  toNative t s bits = case validate t s bits of
    SSequence "Bytes" xs -> B.pack (map fromIntegral xs)
    _ -> error "Bytes required"
  fromNative t x bits =
    validate t (SSequence "Bytes" (map fromIntegral (B.unpack x))) bits

instance Native Decimal where
  toNative t value bits =
    Decimal (either error id (exactValue (validate t value bits)))
  fromNative t (Decimal value) bits =
    validate t (either error id (decimal value)) bits

instance Native CodePointText where
  toNative t value bits = case validate t value bits of
    SSequence "CodePointText" units -> CodePointText (map chr units)
    _ -> error "CodePointText required"
  fromNative t (CodePointText value) bits =
    validate t (SSequence "CodePointText" (map ord value)) bits

instance Native Utf16Text where
  toNative t value bits = case validate t value bits of
    SSequence "Utf16Text" units -> Utf16Text (map fromIntegral units)
    _ -> error "Utf16Text required"
  fromNative t (Utf16Text value) bits =
    validate t (SSequence "Utf16Text" (map fromIntegral value)) bits

instance Native Symbol where
  toNative t value bits = case validate t value bits of
    SSymbol identity description -> Symbol identity description
    SScopedSymbol scope identity description ->
      ScopedSymbol scope identity description
    _ -> error "Symbol required"
  fromNative t (Symbol identity description) bits =
    validate t (SSymbol identity description) bits
  fromNative t (ScopedSymbol scope identity description) bits =
    validate t (SScopedSymbol scope identity description) bits

instance Native Null where
  toNative t value bits = validate t value bits `seq` Null
  fromNative t value bits = value `seq` validate t (SAbsent "Null") bits

instance Native Undefined where
  toNative t value bits = validate t value bits `seq` Undefined
  fromNative t value bits = value `seq` validate t (SAbsent "Undefined") bits

instance (Native a) => Native (Nullable a) where
  toNative t value bits = case (stripPrefix "Nullable " t, validate t value bits) of
    (Just _, SPresent "Nullable" Nothing) -> NullValue
    (Just inner, SPresent "Nullable" (Just payload)) ->
      NullableValue (toNative inner payload bits)
    _ -> error "Nullable required"
  fromNative t value bits = case stripPrefix "Nullable " t of
    Just inner ->
      let result = case value of
            NullValue -> SPresent "Nullable" Nothing
            NullableValue payload ->
              SPresent
                "Nullable"
                (Just (fromNative inner payload bits))
       in forceScalar result `seq` result
    _ -> error "Nullable required"

instance (Native a) => Native (Optional a) where
  toNative t value bits = case (stripPrefix "Optional " t, validate t value bits) of
    (Just _, SPresent "Optional" Nothing) -> UndefinedValue
    (Just inner, SPresent "Optional" (Just payload)) ->
      OptionalValue (toNative inner payload bits)
    _ -> error "Optional required"
  fromNative t value bits = case stripPrefix "Optional " t of
    Just inner ->
      let result = case value of
            UndefinedValue -> SPresent "Optional" Nothing
            OptionalValue payload ->
              SPresent
                "Optional"
                (Just (fromNative inner payload bits))
       in forceScalar result `seq` result
    _ -> error "Optional required"

-- | An abstract integer result erases the native width without losing its value.
newtype IntegerValue = IntegerValue Integer deriving (Eq, Show)

integerValue :: (Integral a) => a -> IntegerValue
integerValue = IntegerValue . toInteger

instance Native IntegerValue where
  toNative t s bits = case convert t s bits of
    SInteger _ n -> IntegerValue n
    _ -> error "integer required"
  fromNative t (IntegerValue n) bits = validate t (SInteger t n) bits

data Domain = Domain ([Scalar] -> Int -> [Scalar]) ([Scalar] -> Bool)

domainCandidates ::
  String ->
  Int ->
  Int ->
  [(String, Scalar)] ->
  [Scalar] ->
  [Scalar]
domainCandidates t seed bits restrictions hints = rotate values
  where
    rotate [] = []
    rotate xs =
      let offset = seed `mod` length xs
       in drop offset xs ++ take offset xs
    values
      | isInteger t = case limits of
          (Just lo, Just hi) | lo > hi -> []
          (lo, hi) ->
            let lower = maybe (min 0 (maybe 0 id hi) - 2 ^ (256 :: Int)) id lo
                upper = maybe (max 0 (maybe 0 id lo) + 2 ^ (256 :: Int)) id hi
                ns =
                  [lower, upper, 0, 1, -1, lower + 1, upper - 1]
                    ++ [lower + random j `mod` (upper - lower + 1) | j <- [0 .. 7]]
             in [ SInteger t n
                | SInteger _ n <- hints ++ map (SInteger t) ns,
                  n >= lower,
                  n <= upper
                ]
      | otherwise =
          [v | hint <- hints, Right v <- [convertScalar bits t hint]]
            ++ [sample t (seed + j * 7919) bits | j <- [0 .. 7]]
    initial = case integerBounds bits t of
      Just (lo, hi) -> (Just lo, Just hi)
      Nothing -> (if t == "BigUInt" then Just 0 else Nothing, Nothing)
    limits = foldl restrict initial restrictions
    restrict (lo, hi) (op, v) =
      let r = either error id (exactValue v)
          lower = if op == ">" then floor r + 1 else ceiling r
          upper = if op == "<" then ceiling r - 1 else floor r
       in ( if op `elem` [">", ">=", "=="]
              then Just (maybe lower (max lower) lo)
              else lo,
            if op `elem` ["<", "<=", "=="]
              then Just (maybe upper (min upper) hi)
              else hi
          )
    random j =
      ( fromIntegral seed * 6364136223846793005
          + fromIntegral j * 1442695040888963407
      )
        ^ (8 :: Int)

generateTuple :: [Domain] -> Int -> Int -> [Scalar] -> Either String [Scalar]
generateTuple domains seed attempts prefix = retry 0
  where
    retry used
      | used >= attempts =
          Left
            ( "refinement-generation-exhausted after "
                ++ show used
                ++ " attempts; prefix="
                ++ show prefix
                ++ "; seed="
                ++ show seed
            )
      | otherwise = case search used prefix of
          (Just result, _) -> Right result
          (Nothing, next) -> retry next
    search used values
      | length values == length domains = (Just values, used)
      | used >= attempts = (Nothing, used)
      | otherwise =
          let Domain candidates accept = domains !! length values
           in walk
                accept
                (used + 1)
                values
                (candidates values (seed + (used + 1) * 7919))
    walk _ used _ [] = (Nothing, used)
    walk accept used values (v : vs)
      | used >= attempts = (Nothing, used)
      | not (accept (values ++ [v])) = walk accept (used + 1) values vs
      | otherwise = case search (used + 1) (values ++ [v]) of
          (Just result, next) -> (Just result, next)
          (Nothing, next) -> walk accept next values vs

contract :: String -> Bool -> Scalar -> Scalar
contract context condition result = if condition then result else error context

refinedCase ::
  [Domain] ->
  Int ->
  Int ->
  Int ->
  ([Scalar] -> IO ()) ->
  String ->
  IO ()
refinedCase domains seed attempts shrinks check context = do
  let values =
        either
          (error . ((context ++ ": ") ++))
          id
          (generateTuple domains seed attempts [])
  outcome <- capture check values
  case outcome of
    Nothing -> pure ()
    Just original -> do
      (best, _) <- foldM shrinkAt (values, shrinks) [0 .. length values - 1]
      ioError
        ( userError
            ( context
                ++ ": "
                ++ original
                ++ "; refined counterexample="
                ++ show best
                ++ "; seed="
                ++ show seed
            )
        )
  where
    capture f xs =
      (f xs >> pure Nothing)
        `catch` (\e -> pure (Just (displayException (e :: SomeException))))
    shrinkAt state@(best, _) i =
      let Domain candidates _ = domains !! i
          additional = case best !! i of
            SInteger t n ->
              map
                (SInteger t)
                ( 0
                    : signum n
                    : takeWhile
                      ((> 1) . abs)
                      (drop 1 (iterate (`quot` 2) n))
                )
            _ -> []
       in foldM
            (tryCandidate i)
            state
            (additional ++ candidates (take i best) 0)
    tryCandidate i state@(best, budget) candidate
      | budget <= 0 = pure state
      | complexity candidate >= complexity (best !! i) = pure (best, budget - 1)
      | otherwise = do
          let prefix = take i best ++ [candidate]
              Domain _ accept = domains !! i
          if not (accept prefix)
            then pure (best, budget - 1)
            else case generateTuple domains seed (min attempts 100) prefix of
              Left _ -> pure (best, budget - 1)
              Right trial -> do
                failed <- capture check trial
                pure ((case failed of Just _ -> trial; Nothing -> best), budget - 1)

complexity :: Scalar -> Integer
complexity (SInteger _ n) = abs n
complexity (SBool b) = if b then 1 else 0
complexity (SPresent _ Nothing) = 0
complexity (SPresent _ (Just v)) = 1 + complexity v
complexity (SSequence _ xs) = fromIntegral (length xs)
complexity (SCharacter _ c) = fromIntegral c
complexity v@(SFloat _ _) = toInteger (castDoubleToWord64 (abs (floatValue v)))
complexity (SComplex _ r i) = complexity r + complexity i
complexity (SAbsent _) = 0
complexity (SSymbol _ _) = 1
complexity (SScopedSymbol _ _ _) = 1
complexity (SHandle _ _) = 0
complexity v =
  let r = either error id (exactValue v)
   in abs (numerator r) + denominator r - 1

bool :: Bool -> Scalar
bool = SBool

-- | Where a structured actual value first differs from the expected one, by
-- the portable rendering: "" when they agree or neither has parts.
difference :: Scalar -> Scalar -> String
difference actual expected = case go actual expected of
  ([], _) -> ""
  (path, (a, b)) -> " | first difference at " ++ intercalate ", " path ++ ": expected " ++ b ++ ", actual " ++ a
  where
    go a b = case (a, b) of
      (SList xs, SList ys) -> case [i | (i, x, y) <- zip3 [1 :: Int ..] xs ys, renderValue x /= renderValue y] of
        i : _ -> step ("item " ++ show i) (xs !! (i - 1)) (ys !! (i - 1))
        []
          | length xs == length ys -> ([], ("", ""))
          | otherwise -> (["length"], (show (length xs), show (length ys)))
      (SData ta xs, SData tb ys) | ta == tb && length xs == length ys ->
        case [i | (i, x, y) <- zip3 [1 :: Int ..] xs ys, renderValue x /= renderValue y] of
          i : _ ->
            step
              ("field " ++ show i ++ " of " ++ T.unpack (last (T.splitOn (T.pack "::") (T.pack ta))))
              (xs !! (i - 1))
              (ys !! (i - 1))
          [] -> ([], ("", ""))
      _ -> ([], (renderValue a, renderValue b))
    step segment a b = case go a b of
      (path, shown)
        | null path -> ([segment], (renderValue a, renderValue b))
        | otherwise -> (segment : path, shown)

-- Portable regular expressions (see LawSpec.Regex): the subset of RE2 and
-- ECMAScript that means the same in both, matched against a whole text, code
-- point by code point. The compiler has checked every pattern; a pattern
-- that is not portable is an error here too.
data RegexNode
  = RegexSet Bool [(Bool, [(Int, Int)])]
  | RegexSequence [RegexNode]
  | RegexAlternatives [RegexNode]
  | RegexRepeat RegexNode Int (Maybe Int)

regexParse :: String -> Either String RegexNode
regexParse source = do
  (r, rest) <- alternatives (map ord source)
  if null rest then Right r else failure "a ) has no ( before it"
  where
    failure message = Left ("regex " ++ show source ++ " is not portable: " ++ message)
    alternatives input = do
      (first, rest) <- sequenceOf input []
      case rest of
        c : more | c == ord '|' -> do
          (others, rest') <- alternatives more
          pure (RegexAlternatives (first : case others of RegexAlternatives xs -> xs; other -> [other]), rest')
        _ -> pure (first, rest)
    sequenceOf input acc = case input of
      c : _ | c == ord '|' || c == ord ')' -> pure (RegexSequence (reverse acc), input)
      [] -> pure (RegexSequence (reverse acc), [])
      _ -> do
        (a, rest) <- atom input
        (q, rest') <- quantified a rest
        sequenceOf rest' (q : acc)
    atom input = case input of
      c : rest
        | c == ord '(' -> do
            body <- case rest of
              q : colon : more | q == ord '?' && colon == ord ':' -> Right more
              q : _ | q == ord '?' -> failure "only (?: ...) groups are portable"
              _ -> Right rest
            (r, after) <- alternatives body
            case after of
              close : more | close == ord ')' -> pure (r, more)
              _ -> failure "a ( is never closed"
        | c == ord '[' -> characterClass rest
        | c == ord '.' -> pure (RegexSet True [(False, [(10, 10)])], rest)
        | c == ord '\\' -> do
            (item, rest') <- escape rest
            pure (RegexSet False [item], rest')
        | chr c `elem` "*+?{^$]}" -> failure ("unexpected " ++ [chr c])
        | otherwise -> pure (RegexSet False [(False, [(c, c)])], rest)
      [] -> failure "unexpected end of the regex"
    quantifier c = chr c `elem` "*+?{"
    quantified r input = case input of
      c : rest | quantifier c -> do
        (node, rest') <- case chr c of
          '*' -> pure (RegexRepeat r 0 Nothing, rest)
          '+' -> pure (RegexRepeat r 1 Nothing, rest)
          '?' -> pure (RegexRepeat r 0 (Just 1), rest)
          _ -> do
            let (lowDigits, afterLow) = span (isDigit . chr) rest
            (high, afterHigh) <- case afterLow of
              close : more | close == ord '}' -> pure (Just lowDigits, more)
              comma : more
                | comma == ord ',' ->
                    let (highDigits, afterDigits) = span (isDigit . chr) more
                     in case afterDigits of
                          close : more' | close == ord '}' -> pure (if null highDigits then Nothing else Just highDigits, more')
                          _ -> failure "a repetition is {n}, {n,} or {n,m}"
              _ -> failure "a repetition is {n}, {n,} or {n,m}"
            if null lowDigits then failure "a repetition is {n}, {n,} or {n,m}" else pure ()
            let low = read (map chr lowDigits) :: Integer
                highValue = fmap (\ds -> read (map chr ds) :: Integer) high
            if low > 1000 || maybe False (\h -> h > 1000 || h < low) highValue
              then failure "a repetition count is at most 1000, and n must not exceed m"
              else pure (RegexRepeat r (fromInteger low) (fromInteger <$> highValue), afterHigh)
        case rest' of
          c' : _ | quantifier c' -> failure "a repetition cannot itself be repeated"
          _ -> pure (node, rest')
      _ -> pure (r, input)
    escape input = case input of
      c : rest -> case chr c of
        'd' -> pure ((False, digits), rest)
        'D' -> pure ((True, digits), rest)
        'w' -> pure ((False, word), rest)
        'W' -> pure ((True, word), rest)
        's' -> pure ((False, space), rest)
        'S' -> pure ((True, space), rest)
        'n' -> pure ((False, [(10, 10)]), rest)
        't' -> pure ((False, [(9, 9)]), rest)
        'r' -> pure ((False, [(13, 13)]), rest)
        'f' -> pure ((False, [(12, 12)]), rest)
        'v' -> pure ((False, [(11, 11)]), rest)
        ch
          | ch `elem` "\\.^$|?*+()[]{}-/" -> pure ((False, [(c, c)]), rest)
          | otherwise -> failure ("\\" ++ [ch] ++ " is not a portable escape")
      [] -> failure "the regex ends with a lone \\"
    single (False, [(lo, hi)]) = lo == hi
    single _ = False
    classAtom input = case input of
      c : rest
        | c == ord '\\' -> escape rest
        | c == ord '[' -> failure "write \\[ for the character inside a class"
        | otherwise -> pure ((False, [(c, c)]), rest)
      [] -> failure "a [ is never closed"
    characterClass input = do
      let (negated, body) = case input of
            c : rest | c == ord '^' -> (True, rest)
            _ -> (False, input)
          items acc first inp = case inp of
            [] -> failure "a [ is never closed"
            c : rest | c == ord ']' -> if first then failure "an empty class is not portable" else pure (reverse acc, rest)
            _ -> do
              (item, rest) <- classAtom inp
              case rest of
                dash : next : _ | single item && dash == ord '-' && next /= ord ']' -> do
                  (high, rest') <- classAtom (drop 1 rest)
                  if not (single high) then failure "a range ends with one character" else pure ()
                  let low = case snd item of (c, _) : _ -> c; [] -> 0
                      top = case snd high of (c, _) : _ -> c; [] -> 0
                  if top < low then failure "a range must run from low to high" else pure ()
                  items ((False, [(low, top)]) : acc) False rest'
                _ -> items (item : acc) False rest
      (classItems, rest) <- items [] True body
      pure (RegexSet negated classItems, rest)
    digits = [(48, 57)]
    word = [(48, 57), (65, 90), (95, 95), (97, 122)]
    space = [(9, 13), (32, 32)]

-- | Whether the portable regex matches all of the code points.
regexMatches :: String -> [Int] -> Either String Bool
regexMatches pattern text = do
  node <- regexParse pattern
  pure (length text `elem` reach node [0])
  where
    n = length text
    indexed = zip [0 ..] text
    at p = lookup p indexed
    normal = sort . nub
    reach node positions = case node of
      RegexSet negated items ->
        normal
          [ p + 1
          | p <- positions,
            p < n,
            Just c <- [at p],
            negated /= any (\(itemNegated, ranges) -> itemNegated /= any (\(lo, hi) -> lo <= c && c <= hi) ranges) items
          ]
      RegexSequence rs -> foldl (flip reach) positions rs
      RegexAlternatives rs -> normal (concatMap (`reach` positions) rs)
      RegexRepeat body low high ->
        let required = iterate (reach body) positions !! low
            more seen frontier limit
              | null frontier || limit == Just 0 = seen
              | otherwise =
                  let next = [p | p <- reach body frontier, p `notElem` seen]
                   in more (normal (seen ++ next)) next (subtract 1 <$> limit)
         in more (normal required) required (subtract low <$> high)

-- Recorded values: a law compares a value's portable rendering with the
-- text stored under recorded/<unit>/<name> in the project. LAWSPEC_RECORDED
-- names the folder; otherwise it is recorded/ in the nearest folder, from
-- the working one up, that holds lawspec.edn or recorded/. With
-- LAWSPEC_UPDATE_RECORDED=1 (lawspec test --update-recorded) a law records
-- the value instead.
recordedRoot :: IO FilePath
recordedRoot = do
  given <- lookupEnv "LAWSPEC_RECORDED"
  case given of
    Just folder | not (null folder) -> pure folder
    _ -> do
      start <- Directory.getCurrentDirectory
      let search folder = do
            config <- Directory.doesFileExist (folder ++ "/lawspec.edn")
            recordings <- Directory.doesDirectoryExist (folder ++ "/recorded")
            let parent = reverse (drop 1 (dropWhile (/= '/') (reverse folder)))
            if config || recordings
              then pure (folder ++ "/recorded")
              else
                if null parent || parent == folder
                  then pure (start ++ "/recorded")
                  else search parent
      search start

recorded :: String -> Scalar -> IO Scalar
recorded key value = do
  let text = renderRecorded value
  root <- recordedRoot
  let path = root ++ "/" ++ key
  update <- lookupEnv "LAWSPEC_UPDATE_RECORDED"
  if update == Just "1"
    then do
      Directory.createDirectoryIfMissing True (reverse (drop 1 (dropWhile (/= '/') (reverse path))))
      B.writeFile path (TE.encodeUtf8 (T.pack (text ++ "\n")))
      pure (SBool True)
    else do
      exists <- Directory.doesFileExist path
      if not exists
        then throwIO (ErrorCall ("no recording recorded/" ++ key ++ "; run lawspec test --update-recorded to record " ++ text))
        else do
          contents <- T.unpack . TE.decodeUtf8 <$> B.readFile path
          let stored = if not (null contents) && last contents == '\n' then init contents else contents
          if stored /= text
            then
              throwIO
                ( ErrorCall
                    ( "recorded/"
                        ++ key
                        ++ " differs: expected "
                        ++ stored
                        ++ ", actual "
                        ++ text
                        ++ " (lawspec test --update-recorded records the new value)"
                    )
                )
            else pure (SBool True)

-- Built-in resources (see LawSpec.Resources): a law acquires them before
-- each case and releases them after it.
{-# NOINLINE temporaryCount #-}
temporaryCount :: IORef Int
temporaryCount = unsafePerformIO (newIORef 0)

acquireResource :: String -> IO String
acquireResource kind = case kind of
  _ | kind `elem` ["temporaryDirectory", "temporaryFile"] -> do
    folder <- Directory.getTemporaryDirectory
    unique <- atomicModifyIORef' temporaryCount (\n -> (n + 1, n))
    now <- getMonotonicTimeNSec
    let path = folder ++ "/lawspec-" ++ show now ++ "-" ++ show unique
    if kind == "temporaryDirectory" then Directory.createDirectory path else writeFile path ""
    pure path
  "environment" -> do
    saved <- Environment.getEnvironment
    pure (concat [name ++ "\0" ++ value ++ "\0" | (name, value) <- sort saved])
  _ -> throwIO (ErrorCall ("unknown resource kind " ++ kind))

releaseResource :: String -> String -> IO ()
releaseResource kind value = case kind of
  "temporaryDirectory" -> Directory.removePathForcibly value
  "temporaryFile" -> Directory.removePathForcibly value
  "environment" -> do
    let pairs xs = case break (== '\0') xs of
          (name, '\0' : rest) -> case break (== '\0') rest of
            (text, '\0' : more) -> (name, text) : pairs more
            _ -> []
          _ -> []
        saved = pairs value
    current <- Environment.getEnvironment
    forM_ current $ \(name, _) -> case lookup name saved of
      Nothing -> Environment.unsetEnv name
      Just _ -> pure ()
    forM_ saved $ \(name, text) -> do
      now <- lookupEnv name
      if now == Just text then pure () else Environment.setEnv name text
  _ -> throwIO (ErrorCall ("unknown resource kind " ++ kind))

-- | A TCP port on the local host that is free now.
freePort :: IO Int
freePort = do
  let hints = Socket.defaultHints {Socket.addrSocketType = Socket.Stream}
  address : _ <- Socket.getAddrInfo (Just hints) (Just "127.0.0.1") (Just "0")
  socket <- Socket.openSocket address
  Socket.bind socket (Socket.addrAddress address)
  port <- Socket.socketPort socket
  Socket.close socket
  pure (fromIntegral port)

-- | A law's resource: acquire it, run the case with it, and release it,
-- even when the case fails.
withResource :: IO Scalar -> (Scalar -> IO ()) -> (Scalar -> IO a) -> IO a
withResource acquire release body = do
  resource <- acquire >>= \value -> evaluate (forceScalar value `seq` value)
  body resource `finally` release resource

-- | Shared resources (share R per group | unit | run, in a harness): one
-- value per scope key. The first use acquires it; every later use resets it
-- first, so no case sees what another left. One case holds it at a time,
-- and releaseShared (after the unit's spec) releases every one.
data SharedEntry = SharedEntry (MVar (Maybe Scalar)) (IORef Int) (Scalar -> IO ())

{-# NOINLINE sharedResources #-}
sharedResources :: IORef [(String, SharedEntry)]
sharedResources = unsafePerformIO (newIORef [])

-- | A concurrent resource (resource T is concurrent) is held by any number
-- of cases at once, and reset only when none holds it.
withShared :: String -> Bool -> IO Scalar -> (Scalar -> IO ()) -> (Scalar -> IO ()) -> (Scalar -> IO a) -> IO a
withShared key concurrent acquire reset release body = do
  fresh <- newMVar Nothing
  users <- newIORef 0
  SharedEntry slot holders _ <- atomicModifyIORef' sharedResources $ \entries -> case lookup key entries of
    Just entry -> (entries, entry)
    Nothing -> let entry = SharedEntry fresh users release in (entries ++ [(key, entry)], entry)
  if concurrent
    then do
      value <- modifyMVar slot $ \held -> do
        count <- readIORef holders
        v <- case held of
          Just v -> v <$ (if count == 0 then reset v else pure ())
          Nothing -> acquire >>= \v -> evaluate (forceScalar v `seq` v)
        atomicModifyIORef' holders (\n -> (n + 1, ()))
        pure (Just v, v)
      body value `finally` atomicModifyIORef' holders (\n -> (n - 1, ()))
    else do
      held <- takeMVar slot
      value <-
        ( case held of
            Just value -> value <$ reset value
            Nothing -> acquire >>= \value -> evaluate (forceScalar value `seq` value)
        )
          `onFailure` putMVar slot held
      body value `finally` putMVar slot (Just value)
  where
    onFailure action handler = action `catch` \e -> handler >> throwIO (e :: SomeException)

releaseShared :: IO ()
releaseShared = do
  entries <- atomicModifyIORef' sharedResources (\entries -> ([], entries))
  forM_ (reverse entries) $ \(_, SharedEntry slot _ release) ->
    takeMVar slot >>= maybe (pure ()) release

-- | A built-in resource of the kind, built by its constructor.
acquireBuiltin :: String -> String -> IO Scalar
acquireBuiltin kind tag
  | kind == "freePort" = (\port -> SData tag [SInteger "Int32" (fromIntegral port)]) <$> freePort
  | otherwise = (\value -> SData tag [textScalar value]) <$> acquireResource kind

releaseBuiltin :: String -> Scalar -> IO ()
releaseBuiltin kind resource = case (kind, resource) of
  ("freePort", _) -> pure ()
  (_, SData _ [SSequence _ value]) -> releaseResource kind (map chr value)
  _ -> throwIO (ErrorCall ("not a " ++ kind ++ " resource"))

-- | Standalone contracts must observe their result even when
-- the predicate is true.
forceScalar :: Scalar -> ()
forceScalar (SInteger _ n) = n `seq` ()
forceScalar (SBool b) = b `seq` ()
forceScalar (SDecimal c e) = c `seq` e `seq` ()
forceScalar (SRational n d) = n `seq` d `seq` ()
forceScalar (SFloat _ bs) = foldr seq () bs
forceScalar (SComplex _ r i) = forceScalar r `seq` forceScalar i
forceScalar (SSequence _ xs) = foldr seq () xs
forceScalar (SList xs) =
  foldr (\value rest -> forceScalar value `seq` rest) () xs
forceScalar (SData tag xs) =
  foldr seq () tag `seq`
    foldr (\value rest -> forceScalar value `seq` rest) () xs
forceScalar (SCharacter _ c) = c `seq` ()
forceScalar (SSymbol ident description) =
  foldr seq () ident `seq` foldr seq () description
forceScalar (SScopedSymbol scope ident description) =
  scope `seq` foldr seq () ident `seq` foldr seq () description
forceScalar (SPresent _ (Just v)) = forceScalar v
forceScalar (SHandle t h) = foldr seq () t `seq` h `seq` ()
forceScalar _ = ()

-- Workflow runtime. A workflow runs under a runtime: a clock, a seeded
-- random source, a trace of what happened, and the state of stateful
-- stages. A runtime is attached to a symbol context (workflowContext);
-- without one, the default runtime applies (real time, unless the tests
-- installed a virtual clock). Durations are Integer microseconds. Workflow
-- bodies are pure, so a stage's waits run through unsafePerformIO.

-- | Tells the time and waits, in microseconds. A clock is virtual unless it
-- is real time: on a virtual clock waits pass at once, and timeouts and
-- hedges count only the time it reports.
data Clock = Clock {clockNow :: IO Integer, clockSleep :: Integer -> IO (), clockVirtual :: Bool}

realClock :: Clock
realClock =
  Clock
    { clockNow = (`div` 1000) . toInteger <$> getMonotonicTimeNSec,
      clockSleep = \micros -> threadDelay (fromInteger micros),
      clockVirtual = False
    }

-- | Advances when slept on and returns at once.
virtualClock :: IO (Clock, IORef Integer)
virtualClock = do
  time <- newIORef 0
  pure (Clock (readIORef time) (\micros -> modifyIORef' time (+ micros)) True, time)

-- | The same sequence on every target for the same seed: (output, next state).
--
-- SplitMix64 is small, fast and specified exactly, so every runtime implements
-- the same generator and a seed names the same case everywhere. ref:splitmix
-- ref:DEC-portable-seeded-generation
splitMix64 :: Word64 -> (Word64, Word64)
splitMix64 state =
  let next = state + 0x9E3779B97F4A7C15
      z1 = (next `xor` (next `shiftR` 30)) * 0xBF58476D1CE4E5B9
      z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94D049BB133111EB
   in (z2 `xor` (z2 `shiftR` 31), next)

-- | A stage starting or finishing an attempt, or a wait.
data TraceEvent = TraceEvent {traceKind :: String, traceStage :: String, traceNumber :: Integer, traceSucceeded :: Bool}
  deriving (Eq, Show)

-- | runtimeGates: whether rate limits, breakers, bulkheads and caches apply.
-- The runtime generated tests install has them off: a workflow law calls the
-- workflow and its composition, which would see each other's state.
data WorkflowRuntime = WorkflowRuntime
  { runtimeClock :: Clock,
    runtimeRandom :: IORef Word64,
    runtimeTrace :: IORef [TraceEvent],
    runtimeState :: IORef [(String, Scalar)],
    runtimeGates :: Bool,
    runtimeCache :: IORef [(String, [(Scalar, Scalar, Integer)])],
    -- A frame per running workflow: the undos of its completed stages.
    runtimeFrames :: IORef [[(String, IO ())]],
    -- The running attempt's hedge.
    runtimeHedge :: IORef (Maybe Hedge)
  }

-- | A running attempt's hedge: its stage, delay and most attempts. A
-- virtual hedge (on a virtual clock) runs its attempts one after another.
data Hedge = Hedge {hedgeStage :: String, hedgeDelay :: Integer, hedgeMost :: Integer, hedgeVirtual :: Bool}

newWorkflowRuntime :: Clock -> Word64 -> IO WorkflowRuntime
newWorkflowRuntime clock seed = do
  random <- newIORef seed
  trace <- newIORef []
  state <- newIORef []
  cache <- newIORef []
  frames <- newIORef []
  hedge <- newIORef Nothing
  pure (WorkflowRuntime clock random trace state True cache frames hedge)

-- | Uniform in [0, bound); 0 when bound is 0.
randomBelow :: WorkflowRuntime -> Integer -> IO Integer
randomBelow runtime bound
  | bound <= 0 = pure 0
  | otherwise = do
      (value, next) <- splitMix64 <$> readIORef (runtimeRandom runtime)
      writeIORef (runtimeRandom runtime) next
      pure (toInteger value `mod` bound)

{-# NOINLINE workflowTable #-}
workflowTable :: IORef [(Unique, WorkflowRuntime)]
workflowTable = unsafePerformIO (newIORef [])

{-# NOINLINE defaultWorkflow #-}
defaultWorkflow :: IORef (Maybe WorkflowRuntime)
defaultWorkflow = unsafePerformIO (newIORef Nothing)

-- | A symbol context whose workflows run under the runtime.
workflowContext :: WorkflowRuntime -> IO SymbolContext
workflowContext runtime = do
  unique <- newUnique
  modifyIORef' workflowTable ((unique, runtime) :)
  pure (SymbolContext unique)

-- | Makes the default runtime virtual, as generated tests do. Timeouts and
-- hedges stay on: they count virtual time (see runStage).
useVirtualClock :: Word64 -> IO ()
useVirtualClock seed = do
  (clock, _) <- virtualClock
  runtime <- newWorkflowRuntime clock seed
  writeIORef defaultWorkflow (Just runtime {runtimeGates = False})

-- | The runtime a context's workflows run under: the one attached to it
-- (workflowContext), which keeps its own clock, or else the default one.
-- Workflow time is the Clock ability's: where a law has installed a Clock
-- handler, the default runtime waits and times out on it. That view shares
-- the default runtime's state (trace, gates, hedge), so runStage and
-- awaitStep, which look it up separately, see the same runtime.
workflowRuntime :: SymbolContext -> IO WorkflowRuntime
workflowRuntime symbols@(SymbolContext unique) = do
  table <- readIORef workflowTable
  case lookup unique table of
    Just runtime -> pure runtime
    Nothing -> do
      runtime <-
        readIORef defaultWorkflow >>= \current -> case current of
          Just runtime -> pure runtime
          Nothing -> do
            runtime <- newWorkflowRuntime realClock 0
            writeIORef defaultWorkflow (Just runtime)
            pure runtime
      clock <- abilityClock symbols
      pure (maybe runtime (\c -> runtime {runtimeClock = c}) clock)

-- The Clock ability's key, as every target names it.
clockAbilityKey :: String
clockAbilityKey = "lawspec.time::ability::Clock"

-- | How to read an installed Clock handler (the generated record, held as a
-- Dynamic) as a workflow Clock: its now (Instant microseconds) and sleep
-- (microseconds). The runtime cannot name the record's type, so
-- lawspec.time's registerClock registers it (registerClockAbility; the
-- generated tests of laws that install a Clock handler call it); until then
-- workflows and mailboxes keep the runtime's clock.
{-# NOINLINE clockAbilityReader #-}
clockAbilityReader :: IORef (Maybe (Dynamic -> Bool -> Maybe Clock))
clockAbilityReader = unsafePerformIO (newIORef Nothing)

-- | Registers how to read a Clock handler of type h. Whether a handler is
-- real time is not the record's to say: it is the installation's
-- (installedRealClock, which the generated tests use for lawspec.time's
-- default handler). Every other Clock handler is virtual.
registerClockAbility :: forall h. (Typeable h) => (h -> IO Integer) -> (h -> Integer -> IO ()) -> IO ()
registerClockAbility now sleep = writeIORef clockAbilityReader (Just reader)
  where
    reader dynamic real = case fromDynamic dynamic :: Maybe h of
      Just handler -> Just (Clock (now handler) (sleep handler) (not real))
      Nothing -> Nothing

-- | The workflow clock of the Clock handler installed with a context, if
-- its reader is registered.
abilityClock :: SymbolContext -> IO (Maybe Clock)
abilityClock (SymbolContext unique) = do
  table <- readIORef handlerTable
  case [(value, real) | Just handlers <- [lookup unique table], Installed k value _ real <- handlers, k == clockAbilityKey] of
    [] -> pure Nothing
    (value, real) : _ -> (\reader -> reader >>= \r -> r value real) <$> readIORef clockAbilityReader

-- | retryStrategy is immediate, fixed, linear, exponential, fibonacci or
-- custom; delay, step, factor and cap (negative for none) are its parameters.
data Retry = Retry
  { retryStrategy :: String,
    retryDelayOf :: Integer,
    retryStep :: Integer,
    retryFactor :: Integer,
    retryCap :: Integer,
    retryAttempts :: Integer,
    retryJitter :: String,
    retryWhen :: Maybe (Scalar -> Bool),
    retryDecide :: Maybe (Integer -> Scalar -> Integer -> Maybe Integer)
  }

-- | A stateful policy: gateStart gives its state, gateAdmit a Step of the
-- next state and a Gate (Admit, WaitFor or Reject), and gateFinish (when
-- set) the state after the call. gateWait is -2 to fail at once when not
-- admitted, -1 to wait without bound, or the most it waits.
data Gate = Gate
  { gateKind :: String,
    gateStart :: Integer -> Scalar,
    gateAdmit :: Scalar -> Integer -> Scalar,
    gateFinish :: Maybe (Scalar -> Integer -> Bool -> Scalar),
    gateWait :: Integer
  }

-- | policyKey names the stage's state; policyCache is how long a success is
-- reused (0 or less for none); policyWraps says failures are StageFailures.
data StagePolicy = StagePolicy
  { policyStage :: String,
    policyRetry :: Maybe Retry,
    policyTimeout :: Integer,
    policyKey :: String,
    policyGates :: [Gate],
    policyCache :: Integer,
    policyWraps :: Bool,
    policyCompensate :: Maybe (Scalar -> Scalar),
    -- (delay, most): when an attempt has not succeeded after delay, another
    -- starts beside it, up to most in all; the first success wins.
    policyHedge :: Maybe (Integer, Integer)
  }

-- | A policy with only a stage name and retries, as built by hand.
retryPolicy :: String -> Maybe Retry -> StagePolicy
retryPolicy stage retry = StagePolicy stage retry (-1) stage [] (-1) False Nothing Nothing

-- | Runs a workflow whose stages compensate: when it fails, the undos of its
-- completed stages run, last first.
{-# NOINLINE runWorkflow #-}
runWorkflow :: SymbolContext -> (() -> Scalar) -> Scalar
runWorkflow symbols attempt = unsafePerformIO $ do
  runtime <- workflowRuntime symbols
  modifyIORef' (runtimeFrames runtime) ([] :)
  result <- evaluate (attempt ())
  frames <- readIORef (runtimeFrames runtime)
  let (frame, rest) = case frames of
        top : others -> (top, others)
        [] -> ([], [])
  writeIORef (runtimeFrames runtime) rest
  case result of
    SData "Either::Left" _ ->
      mapM_
        ( \(stage, undo) -> do
            modifyIORef' (runtimeTrace runtime) (++ [TraceEvent "compensate" stage 0 True])
            undo
        )
        frame
    _ -> pure ()
  pure result

-- | The delay before attempt (2 or more), before jitter.
retryDelay :: Retry -> Integer -> Integer
retryDelay retry attempt = case retryStrategy retry of
  "immediate" -> 0
  "fixed" -> retryDelayOf retry
  "linear" -> retryDelayOf retry + retryStep retry * (n - 1)
  "exponential" ->
    let delay = retryDelayOf retry * retryFactor retry ^ (n - 1)
     in if retryCap retry >= 0 && delay > retryCap retry then retryCap retry else delay
  "fibonacci" -> retryDelayOf retry * fibonacci n
  other -> error ("unknown retry strategy: " ++ other)
  where
    n = attempt - 1
    fibonacci k = fst (foldl (\(a, b) _ -> (b, a + b)) (1, 1) [2 .. k])

-- | Full: [0, delay]; equal: delay/2 + [0, delay/2]; decorrelated:
-- [base, previous * 3], capped at delay.
jittered :: WorkflowRuntime -> String -> Integer -> Integer -> Integer -> IO Integer
jittered runtime jitter delay previous base = case jitter of
  "full" -> randomBelow runtime (delay + 1)
  "equal" -> let half = delay `div` 2 in (half +) <$> randomBelow runtime (delay - half + 1)
  "decorrelated" -> do
    let high = max base (previous * 3)
    value <- (base +) <$> randomBelow runtime (high - base + 1)
    pure (min delay value)
  _ -> pure delay

stageFailurePrefix :: String
stageFailurePrefix = "lawspec.resilience::type::StageFailure::"

gatePrefix :: String
gatePrefix = "lawspec.resilience::type::Gate::"

-- | Admits the call (Nothing) or gives the failure to return instead.
passGate :: WorkflowRuntime -> StagePolicy -> Gate -> IO (Maybe String)
passGate runtime policy gate = go 0
  where
    key = policyKey policy ++ "/" ++ gateKind gate
    failure = case gateKind gate of
      "breaker" -> "CircuitOpen"
      "limit" -> "RateLimited"
      _ -> "Saturated"
    go waited = do
      now <- clockNow (runtimeClock runtime)
      states <- readIORef (runtimeState runtime)
      let state = maybe (gateStart gate now) id (lookup key states)
      step <- evaluate (gateAdmit gate state now)
      case step of
        SData _ [next, SData decision fields] -> do
          modifyIORef' (runtimeState runtime) (((key, next) :) . filter ((/= key) . fst))
          case (decision, fields) of
            _
              | decision == gatePrefix ++ "Admit" -> pure Nothing
              | decision == gatePrefix ++ "Reject" || gateWait gate == -2 -> pure (Just failure)
            (_, [SInteger _ delay])
              | gateWait gate >= 0 && waited + delay > gateWait gate -> pure (Just failure)
              | otherwise -> do
                  modifyIORef' (runtimeTrace runtime) (++ [TraceEvent "wait" (policyStage policy) delay True])
                  clockSleep (runtimeClock runtime) delay
                  go (waited + delay)
            _ -> error "expected a Gate"
        _ -> error "expected a Step"

finishGate :: WorkflowRuntime -> StagePolicy -> Bool -> Gate -> IO ()
finishGate runtime policy succeeded gate = case gateFinish gate of
  Nothing -> pure ()
  Just finish -> do
    let key = policyKey policy ++ "/" ++ gateKind gate
    now <- clockNow (runtimeClock runtime)
    states <- readIORef (runtimeState runtime)
    case lookup key states of
      Just state -> do
        next <- evaluate (finish state now succeeded)
        modifyIORef' (runtimeState runtime) (((key, next) :) . filter ((/= key) . fst))
      Nothing -> pure ()

-- | Runs a stage's attempts under its policy; a Left is a failure. key is the
-- stage's input, for the cache.
{-# NOINLINE runStage #-}
runStage :: SymbolContext -> StagePolicy -> (() -> Scalar) -> Scalar -> Scalar
runStage symbols policy attempt key = unsafePerformIO $ do
  runtime <- workflowRuntime symbols
  let gates = if runtimeGates runtime then policyGates policy else []
      cacheKey = policyKey policy ++ "/cache"
      caching = policyCache policy > 0 && runtimeGates runtime
  now <- clockNow (runtimeClock runtime)
  entries <- maybe [] id . lookup cacheKey <$> readIORef (runtimeCache runtime)
  case [value | caching, (entry, value, expires) <- entries, now < expires, entry == key] of
    value : _ -> do
      modifyIORef' (runtimeTrace runtime) (++ [TraceEvent "cached" (policyStage policy) 0 True])
      pure value
    [] -> gated runtime gates [] caching cacheKey
  where
    gated runtime (gate : rest) passed caching cacheKey = do
      outcome <- passGate runtime policy gate
      case outcome of
        Just failure -> do
          mapM_ (finishGate runtime policy False) passed
          pure (SData "Either::Left" [SData (stageFailurePrefix ++ failure) []])
        Nothing -> gated runtime rest (passed ++ [gate]) caching cacheKey
    gated runtime [] passed caching cacheKey = do
      result <- attempts runtime 1 0
      let succeeded = case result of
            SData "Either::Left" _ -> False
            _ -> True
      mapM_ (finishGate runtime policy succeeded) passed
      case (result, policyCompensate policy) of
        (SData "Either::Right" [value], Just undo) ->
          -- The newest undo first, so a frame runs last-completed first.
          modifyIORef' (runtimeFrames runtime) $ \frames -> case frames of
            top : others -> ((policyStage policy, () <$ evaluate (undo value)) : top) : others
            [] -> []
        _ -> pure ()
      when' (caching && succeeded) $ do
        now <- clockNow (runtimeClock runtime)
        modifyIORef' (runtimeCache runtime) $ \caches ->
          let kept = [entry | entry@(entryKey, _, _) <- maybe [] id (lookup cacheKey caches), entryKey /= key]
           in (cacheKey, kept ++ [(key, result, now + policyCache policy)]) : filter ((/= cacheKey) . fst) caches
      pure result
    when' condition action = if condition then action else pure ()
    timedOut = SData "Either::Left" [SData (stageFailurePrefix ++ "TimedOut") []]
    -- An attempt, evaluated in full under its stage's timeout (failing
    -- with TimedOut when it outlives it) and hedge: the Timeout and Hedge
    -- transformers of the Async ability, measured on the runtime's Clock.
    -- On a virtual clock (generated tests, or a law using virtual clock)
    -- an attempt takes the virtual time that passes while it runs, so both
    -- are deterministic. On a real clock with gates off, both are off.
    timed runtime
      | policyTimeout policy <= 0 && policyHedge policy == Nothing = evaluate (attempt ())
      | clockVirtual (runtimeClock runtime) = virtuallyTimed runtime
      | not (runtimeGates runtime) = evaluate (attempt ())
      | otherwise = do
          outer <- readIORef (runtimeHedge runtime)
          writeIORef (runtimeHedge runtime) ((\(delay, most) -> Hedge (policyStage policy) delay most False) <$> policyHedge policy)
          let full = do
                result <- evaluate (attempt ())
                result <$ evaluate (deepScalar result)
              limited = if policyTimeout policy > 0 then timeout (fromInteger (policyTimeout policy)) full else Just <$> full
          outcome <- limited `finally` writeIORef (runtimeHedge runtime) outer
          pure (maybe timedOut id outcome)
    virtuallyTimed runtime = do
      outer <- readIORef (runtimeHedge runtime)
      began <- clockNow (runtimeClock runtime)
      writeIORef (runtimeHedge runtime) ((\(delay, most) -> Hedge (policyStage policy) delay most True) <$> policyHedge policy)
      result <-
        ( do
            value <- evaluate (attempt ())
            value <$ evaluate (deepScalar value)
        )
          `finally` writeIORef (runtimeHedge runtime) outer
      ended <- clockNow (runtimeClock runtime)
      pure (if policyTimeout policy > 0 && ended - began > policyTimeout policy then timedOut else result)
    event runtime kind number succeeded =
      modifyIORef' (runtimeTrace runtime) (++ [TraceEvent kind (policyStage policy) number succeeded])
    attempts runtime number previous = do
      event runtime "start" number False
      result <- timed runtime
      let failure = case result of
            SData "Either::Left" [value] -> Just value
            _ -> Nothing
      event runtime "finish" number (failure == Nothing)
      -- Only the step's own failures and timeouts are retried.
      let retried = case failure of
            Just value | policyWraps policy -> case value of
              SData tag [inner] | tag == stageFailurePrefix ++ "StepFailed" -> Just inner
              SData tag [] | tag == stageFailurePrefix ++ "TimedOut" -> Just value
              _ -> Nothing
            other -> other
      case (retried, policyRetry policy) of
        (Just value, Just retry)
          | retryAttempts retry > 0 && number >= retryAttempts retry -> pure result
          | maybe False (\when -> not (when value)) (retryWhen retry) -> pure result
          | otherwise -> do
              let next = number + 1
              wait <- case retryStrategy retry of
                "custom" -> pure (maybe Nothing (\decide -> decide next value previous) (retryDecide retry))
                _ -> do
                  let base = if retryStrategy retry == "immediate" then 0 else retryDelay retry 2
                  Just <$> jittered runtime (retryJitter retry) (retryDelay retry next) previous base
              case wait of
                Nothing -> pure result
                Just delay -> do
                  event runtime "sleep" delay True
                  clockSleep (runtimeClock runtime) delay
                  attempts runtime next delay
        _ -> pure result

-- | An asynchronous step's logical result: start runs the step and convert
-- turns its native result into a logical value. Under a hedge, attempts run
-- on threads of their own; the first success wins. Under a virtual hedge
-- they run one after another, the next starting when one fails, so the
-- first success wins as it would in real time when no attempt outlives the
-- delay.
{-# NOINLINE awaitStep #-}
awaitStep :: SymbolContext -> IO a -> (a -> Scalar) -> Scalar
awaitStep symbols start convert = unsafePerformIO $ do
  runtime <- workflowRuntime symbols
  hedge <- readIORef (runtimeHedge runtime)
  case hedge of
    Nothing -> convert <$> start
    Just (Hedge stage _ most True) -> do
      let run = start >>= \native -> let value = convert native in value <$ evaluate (deepScalar value)
          loop started value = case value of
            SData "Either::Left" _ | started < most -> do
              modifyIORef' (runtimeTrace runtime) (++ [TraceEvent "hedge" stage (started + 1) True])
              run >>= loop (started + 1)
            _ -> pure value
      run >>= loop 1
    Just (Hedge stage delay most False) -> do
      results <- newChan
      threads <- newIORef []
      let launch number = do
            if number > 1 then modifyIORef' (runtimeTrace runtime) (++ [TraceEvent "hedge" stage number True]) else pure ()
            thread <- forkIO $ do
              outcome <- try (start >>= \native -> let value = convert native in value <$ evaluate (deepScalar value))
              writeChan results (outcome :: Either SomeException Scalar)
            modifyIORef' threads (thread :)
          loop started pending = do
            outcome <- if started < most then timeout (fromInteger delay) (readChan results) else Just <$> readChan results
            case outcome of
              Nothing -> launch (started + 1) >> loop (started + 1) (pending + 1)
              Just (Left failure) -> throwIO failure
              Just (Right value@(SData "Either::Left" _))
                | pending > (1 :: Integer) -> loop started (pending - 1)
                | started >= most -> pure value
                | otherwise -> launch (started + 1) >> loop (started + 1) 1
              Just (Right value) -> pure value
      (launch 1 >> loop 1 1) `finally` (readIORef threads >>= mapM_ killThread)

-- | The Async ability's default handler, natively: GHC's threads. LawSpec
-- code performs pause; workflows reach the rest natively: asyncSpawn starts
-- an action as a task, asyncWait gives a task's result (rethrowing what it
-- threw), and asyncAll runs actions side by side and gives their results in
-- order. lawspec.concurrent's default handler is this one.
data NativeAsync = NativeAsync
  { asyncPause :: IO (),
    asyncSpawn :: forall a. IO a -> IO (Process a),
    asyncWait :: forall a. Process a -> IO a,
    -- Every action's result, in order; all finish before the first
    -- exception (in order) is thrown.
    asyncAll :: forall a. [IO a] -> IO [a]
  }

nativeAsync :: NativeAsync
nativeAsync =
  NativeAsync
    { asyncPause = yield,
      asyncSpawn = spawn,
      asyncWait = join,
      asyncAll = \actions -> do
        tasks <- mapM spawn actions
        outcomes <- mapM (\(Process result) -> readMVar result) tasks
        mapM (either throwIO pure) outcomes
    }

-- | An all group's step results, in declaration order. The steps run side
-- by side as tasks of the Async ability's default handler (nativeAsync),
-- each evaluated in full. Every step finishes before a step's exception
-- (the first, in declaration order) is thrown.
{-# NOINLINE concurrently #-}
concurrently :: [Scalar] -> [Scalar]
concurrently steps =
  unsafePerformIO $
    asyncAll nativeAsync [step <$ evaluate (deepScalar step) | step <- steps]

-- | Evaluates a value in full.
deepScalar :: Scalar -> ()
deepScalar value = case value of
  SComplex _ a b -> deepScalar a `seq` deepScalar b
  SPresent _ (Just inner) -> deepScalar inner
  SList items -> foldr (seq . deepScalar) () items
  SData tag fields -> length tag `seq` foldr (seq . deepScalar) () fields
  SHandle t h -> length t `seq` h `seq` ()
  other -> other `seq` ()

-- | A logical Duration of whole microseconds.
durationScalar :: Integer -> Scalar
durationScalar micros = SData "lawspec.time::type::Duration::Duration" [SInteger "Integer" micros]

-- | A RetryDecision's delay, or Nothing to stop.
retryDecision :: Scalar -> Maybe Integer
retryDecision decision = case decision of
  SData "lawspec.time::type::RetryDecision::RetryAfter" [SData _ [SInteger _ micros]] -> Just micros
  _ -> Nothing

-- Portable generation for stateful models. A type descriptor is an
-- s-expression: (int T lo hi) with _ for no bound, (bool), (text), (unit),
-- (list D), (maybe D), (either L R), (data NAME (ctor TAG D...) ...) and
-- (ref NAME) for a data type declared in the model's table. Every target
-- generates, shrinks and renders the same values for the same seed.

-- | A descriptor form: a list, an integer, a symbol or string, or _.
data Descriptor = DescList [Descriptor] | DescInteger Integer | DescAtom String | DescNone
  deriving (Eq, Show)

-- | Parses s-expressions: lists, integers, strings, symbols and _.
readDescriptor :: String -> [Descriptor]
readDescriptor = forms . skipBlank
  where
    skipBlank = dropWhile (`elem` " \t\r\n")
    forms "" = []
    forms text = let (form, rest) = item text in form : forms (skipBlank rest)
    item ('(' : rest) = list [] (skipBlank rest)
    item ('"' : rest) = quoted [] rest
    item text =
      let (atom, rest) = break (`elem` " \t\r\n()") text
          digits = dropWhile (== '-') atom
       in ( if atom == "_"
              then DescNone
              else
                if not (null digits) && all isDigit digits
                  then DescInteger (read (if take 1 atom == "-" then '-' : digits else digits))
                  else DescAtom atom,
            rest
          )
    list acc (')' : rest) = (DescList (reverse acc), rest)
    list acc text = let (form, rest) = item text in list (form : acc) (skipBlank rest)
    quoted acc ('"' : rest) = (DescAtom (reverse acc), rest)
    quoted acc ('\\' : c : rest) = quoted (c : acc) rest
    quoted acc (c : rest) = quoted (c : acc) rest
    quoted _ [] = error "unterminated descriptor string"

-- | A descriptor atom's text.
descriptorName :: Descriptor -> String
descriptorName (DescAtom s) = s
descriptorName (DescInteger n) = show n
descriptorName DescNone = "None"
descriptorName (DescList _) = error "descriptor name expected"

-- | The data types of a descriptor text, by name.
type DataTable = [(String, Descriptor)]

-- | SplitMix64 draws threaded through a generation.
newtype Draw a = Draw {runDraw :: Word64 -> (a, Word64)}

instance Functor Draw where
  fmap f (Draw g) = Draw (\s -> let (a, s') = g s in (f a, s'))

instance Applicative Draw where
  pure a = Draw (\s -> (a, s))
  Draw f <*> Draw g = Draw (\s -> let (h, s1) = f s; (a, s2) = g s1 in (h a, s2))

instance Monad Draw where
  Draw g >>= k = Draw (\s -> let (a, s1) = g s in runDraw (k a) s1)

-- | Uniform in [0, bound); 0, with no draw, when bound is 0.
drawBelow :: Integer -> Draw Integer
drawBelow bound
  | bound <= 0 = pure 0
  | otherwise = Draw (\s -> let (value, next) = splitMix64 s in (toInteger value `mod` bound, next))

resolveDescriptor :: DataTable -> Descriptor -> Descriptor
resolveDescriptor table (DescList [DescAtom "ref", name]) =
  case lookup (descriptorName name) (reverse table) of
    Just d -> d
    Nothing -> error ("unknown data type " ++ descriptorName name)
resolveDescriptor _ d = d

unboundedRange :: Integer
unboundedRange = 1000000

-- | An integer's range: a missing bound is 1,000,000 from zero, or
-- 2,000,000 from the other bound when that is beyond it.
descriptorBounds :: Descriptor -> (Integer, Integer)
descriptorBounds (DescList (_ : _ : lo : hi : _)) = case (lo, hi) of
  (DescNone, DescNone) -> (negate unboundedRange, unboundedRange)
  (DescNone, DescInteger h) -> (min (negate unboundedRange) (h - 2 * unboundedRange), h)
  (DescInteger l, DescNone) -> (l, max unboundedRange (l + 2 * unboundedRange))
  (DescInteger l, DescInteger h) -> (l, h)
  _ -> error "invalid integer bounds"
descriptorBounds d = error ("invalid integer descriptor " ++ show d)

-- | The constructors of a data descriptor.
constructorsOf :: Descriptor -> [Descriptor]
constructorsOf (DescList (_ : _ : ctors)) = ctors
constructorsOf d = error ("invalid data descriptor " ++ show d)

-- | A constructor's tag and field descriptors.
constructorParts :: Descriptor -> (String, [Descriptor])
constructorParts (DescList (_ : tag : fields)) = (descriptorName tag, fields)
constructorParts d = error ("invalid constructor descriptor " ++ show d)

-- | The constructors whose fields mention no data type.
baseConstructors :: Descriptor -> [Descriptor]
baseConstructors d =
  let ctors = constructorsOf d
      found = [c | c <- ctors, not (any mentionsData (snd (constructorParts c)))]
   in if null found then ctors else found

mentionsData :: Descriptor -> Bool
mentionsData (DescList (kind : rest)) = kind `elem` [DescAtom "ref", DescAtom "data"] || any mentionsData rest
mentionsData _ = False

descriptorKind :: Descriptor -> String
descriptorKind (DescList (DescAtom kind : _)) = kind
descriptorKind d = error ("unknown descriptor " ++ show d)

descriptorArgument :: Int -> Descriptor -> Descriptor
descriptorArgument i (DescList xs) | i < length xs = xs !! i
descriptorArgument _ d = error ("invalid descriptor " ++ show d)

-- | A oneof descriptor's choices, after its base descriptor.
oneofOptions :: Descriptor -> [Descriptor]
oneofOptions (DescList (_ : _ : options)) = options
oneofOptions d = error ("invalid oneof descriptor " ++ show d)

-- | One of a oneof descriptor's choices: an integer, or a text's code
-- points (codes c ...).
choiceValue :: Descriptor -> Descriptor -> Scalar
choiceValue base (DescInteger n) = SInteger (descriptorName (descriptorArgument 1 base)) n
choiceValue _ (DescList (DescAtom "codes" : codes)) = SSequence "Text" [fromInteger c | DescInteger c <- codes]
choiceValue _ d = error ("invalid oneof choice " ++ show d)

-- | Every value of a descriptor, in a fixed order, when there are at most
-- limit of them; Nothing when there are more, or infinitely many. Integers
-- ascend, false comes before true, and constructors come in their declared
-- order with their fields' values varying last field fastest.
finiteValues :: DataTable -> Int -> Descriptor -> Maybe [Scalar]
finiteValues table limit = go []
  where
    go open ref@(DescList [DescAtom "ref", name])
      | descriptorName name `elem` open = Nothing
      | otherwise = go (descriptorName name : open) (resolveDescriptor table ref)
    go open d = do
      out <- case descriptorKind d of
        "int" -> case d of
          DescList (_ : t : DescInteger lo : DescInteger hi : _)
            | hi - lo < toInteger limit -> Just [SInteger (descriptorName t) n | n <- [lo .. hi]]
          _ -> Nothing
        "bool" -> Just [SBool False, SBool True]
        "unit" -> Just [SAbsent "Unit"]
        "oneof" -> Just (map (choiceValue (arg 1)) (oneofOptions d))
        "maybe" -> do
          inner <- go open (arg 1)
          Just (SData "Maybe::Absent" [] : [SData "Maybe::Present" [v] | v <- inner])
        "either" -> do
          left <- go open (arg 1)
          right <- go open (arg 2)
          Just ([SData "Either::Left" [v] | v <- left] ++ [SData "Either::Right" [v] | v <- right])
        "data" ->
          concat
            <$> mapM
              ( \ctor -> do
                  let (tag, fields) = constructorParts ctor
                  domains <- mapM (go open) fields
                  tuples <- productWithin limit domains
                  Just (map (SData tag) tuples)
              )
              (constructorsOf d)
        _ -> Nothing
      if length out > limit then Nothing else Just out
      where
        arg i = descriptorArgument i d

-- | Every tuple of one value from each domain, the last varying fastest;
-- Nothing past limit.
productWithin :: Int -> [[a]] -> Maybe [[a]]
productWithin limit = go [[]]
  where
    go out [] = Just out
    go out (domain : rest) =
      let next = [prefix ++ [v] | prefix <- out, v <- domain]
       in if length (take (limit + 1) next) > limit then Nothing else go next rest

generateValue :: DataTable -> Descriptor -> Integer -> Draw Scalar
generateValue table d0 size = case descriptorKind d of
  "int" -> do
    let (lo, hi) = descriptorBounds d
    special <- drawBelow 10
    if special < 2
      then do
        i <- drawBelow 4
        pure (SInteger t ([lo, hi, min (max 0 lo) hi, min (max 1 lo) hi] !! fromInteger i))
      else SInteger t . (lo +) <$> drawBelow (hi - lo + 1)
  "bool" -> SBool . (== 1) <$> drawBelow 2
  "text" -> do
    n <- drawBelow (size + 1)
    SSequence "Text" <$> replicateM (fromInteger n) ((fromInteger . (32 +)) <$> drawBelow 95)
  "unit" -> pure (SAbsent "Unit")
  "list" -> do
    n <- drawBelow (size + 1)
    SList <$> replicateM (fromInteger n) (generateValue table (arg 1) size)
  "maybe" -> do
    r <- drawBelow 4
    if r == 0
      then pure (SData "Maybe::Absent" [])
      else (\v -> SData "Maybe::Present" [v]) <$> generateValue table (arg 1) size
  "either" -> do
    r <- drawBelow 2
    if r == 0
      then (\v -> SData "Either::Left" [v]) <$> generateValue table (arg 1) size
      else (\v -> SData "Either::Right" [v]) <$> generateValue table (arg 2) size
  "oneof" -> do
    let options = oneofOptions d
    i <- drawBelow (toInteger (length options))
    pure (choiceValue (arg 1) (options !! fromInteger i))
  "data" -> do
    let choices = if size <= 0 then baseConstructors d else constructorsOf d
    i <- drawBelow (toInteger (length choices))
    let (tag, fields) = constructorParts (choices !! fromInteger i)
    SData tag <$> mapM (\f -> generateValue table f (max (size - 1) 0)) fields
  _ -> error ("unknown descriptor " ++ show d)
  where
    d = resolveDescriptor table d0
    t = descriptorName (arg 1)
    arg i = descriptorArgument i d

minimalValue :: DataTable -> Descriptor -> Scalar
minimalValue table d0 = case descriptorKind d of
  "int" -> let (lo, hi) = descriptorBounds d in SInteger (descriptorName (arg 1)) (min (max 0 lo) hi)
  "bool" -> SBool False
  "text" -> SSequence "Text" []
  "unit" -> SAbsent "Unit"
  "list" -> SList []
  "maybe" -> SData "Maybe::Absent" []
  "either" -> SData "Either::Left" [minimalValue table (arg 1)]
  "oneof" -> case oneofOptions d of
    option : _ -> choiceValue (arg 1) option
    [] -> error ("oneof without choices " ++ show d)
  _ -> case baseConstructors d of
    ctor : _ -> let (tag, fields) = constructorParts ctor in SData tag (map (minimalValue table) fields)
    [] -> error ("data type without constructors " ++ show d)
  where
    d = resolveDescriptor table d0
    arg i = descriptorArgument i d

-- | Toward zero integer division.
towardZero :: Integer -> Integer -> Integer
towardZero n divisor = let q = abs n `div` divisor in if n >= 0 then q else negate q

-- | The empty sequence, the first half, then each with one item removed.
halfAndRemovals :: [a] -> [[a]]
halfAndRemovals xs = [] : take (length xs `div` 2) xs : [take i xs ++ drop (i + 1) xs | i <- [0 .. length xs - 1]]

-- | Smaller candidates for a value, most aggressive first.
shrinkValue :: DataTable -> Descriptor -> Scalar -> [Scalar]
shrinkValue table d0 v = uniqueRendered $ case (descriptorKind d, v) of
  ("int", SInteger t n) -> case minimalValue table d of
    SInteger _ target
      | n /= target ->
          map (SInteger t) [target, n - towardZero (n - target) 2, n - (if n > target then 1 else -1)]
    _ -> []
  ("bool", SBool True) -> [SBool False]
  ("text", SSequence t xs) | not (null xs) -> map (SSequence t) (halfAndRemovals xs)
  ("list", SList xs)
    | not (null xs) ->
        map SList (halfAndRemovals xs)
          ++ concat
            [ [SList (take i xs ++ [c] ++ drop (i + 1) xs) | c <- shrinkValue table (arg 1) x]
            | (i, x) <- zip [0 ..] xs
            ]
  ("maybe", SData "Maybe::Present" [x]) ->
    SData "Maybe::Absent" [] : [SData "Maybe::Present" [c] | c <- shrinkValue table (arg 1) x]
  ("either", SData tag [x]) ->
    [SData tag [c] | c <- shrinkValue table (arg (if tag == "Either::Left" then 1 else 2)) x]
  -- The choices before this one, first first.
  ("oneof", _) -> takeWhile ((/= renderValue v) . renderValue) (map (choiceValue (arg 1)) (oneofOptions d))
  ("data", SData tag fields) ->
    let ctorFields = case find ((== tag) . fst) (map constructorParts (constructorsOf d)) of
          Just (_, fs) -> fs
          Nothing -> error ("unknown constructor " ++ tag)
        pairs = zip fields ctorFields
     in minimalValue table d
          -- A field of the same type is a smaller value of it.
          : [f | (f, fd) <- pairs, fd == DescList [DescAtom "ref", arg 1]]
          ++ concat
            [ [SData tag (take i fields ++ [c] ++ drop (i + 1) fields) | c <- shrinkValue table fd field]
            | (i, (field, fd)) <- zip [0 ..] pairs
            ]
  _ -> []
  where
    d = resolveDescriptor table d0
    arg i = descriptorArgument i d
    uniqueRendered candidates = go [renderValue v] candidates
    go _ [] = []
    go seen (c : cs) =
      let r = renderValue c
       in if r `elem` seen then go seen cs else c : go (r : seen) cs

-- | A value's canonical text, the same on every target.
renderValue :: Scalar -> String
renderValue value = case value of
  SBool b -> if b then "true" else "false"
  SInteger _ n -> show n
  SSequence _ xs -> '"' : concatMap escape (map chr xs) ++ "\""
  SAbsent _ -> "()"
  SList xs -> "[" ++ commas xs ++ "]"
  SData tag fields ->
    let name = T.unpack (last (T.splitOn (T.pack "::") (T.pack tag)))
     in if null fields then name else name ++ "(" ++ commas fields ++ ")"
  SHandle t h -> T.unpack (last (T.splitOn (T.pack "::") (T.pack t))) ++ "#" ++ show (handleNumber h)
  other -> show other
  where
    escape c = if c == '\\' || c == '"' then ['\\', c] else [c]
    commas xs = foldr1' (map renderValue xs)
    foldr1' [] = ""
    foldr1' parts = foldr1 (\a b -> a ++ ", " ++ b) parts

-- | Typed snapshot text; identity numbering starts again for each recording.
-- Keep the established text/list/constructor forms, with explicit extended
-- scalars instead of the host's derived Show representation.
-- ref:REQ-law-primitives ref:DEC-portable-exact-arithmetic
renderRecorded :: Scalar -> String
renderRecorded value = fst (go value [])
  where
    quote s = renderValue (SSequence "Text" (map ord s))
    short = T.unpack . last . T.splitOn (T.pack "::") . T.pack
    decimalText 0 _ = "0e0"
    decimalText c e
      | c `rem` 10 == 0 = decimalText (c `quot` 10) (e + 1)
      | otherwise = show c ++ "e" ++ show e
    floating s@(SFloat t bits)
      | isNaN (floatValue s) = prefix ++ "NaN"
      | otherwise = prefix ++ "Bits(\"" ++ map toLower bits ++ "\")"
      where
        prefix = if t == "Float32" then "float32" else "float64"
    floating _ = error "invalid recorded float"
    numbered kind v ids =
      let known = maybe [] id (lookup kind ids)
       in case [number | (number, other) <- zip [1 :: Int ..] known, equal v other] of
            number : _ -> (number, ids)
            [] -> (length known + 1, (kind, known ++ [v]) : filter ((/= kind) . fst) ids)
    parts [] ids = ([], ids)
    parts (v : vs) ids =
      let (part, next) = go v ids; (rest, final) = parts vs next
       in (part : rest, final)
    wrapped before after vs ids =
      let (shown, next) = parts vs ids
       in (before ++ intercalate ", " shown ++ after, next)
    symbol v description ids =
      let (number, next) = numbered "symbol" v ids
       in ("symbol(" ++ show number ++ ", " ++ quote description ++ ")", next)
    go v ids = case v of
      SBool b -> (if b then "true" else "false", ids)
      SInteger _ n -> (show n, ids)
      SDecimal c e -> (decimalText c e, ids)
      SRational n d ->
        let r = n % d
         in ("rational(" ++ show (numerator r) ++ ", " ++ show (denominator r) ++ ")", ids)
      SFloat _ _ -> (floating v, ids)
      SComplex t r i -> (t ++ "(" ++ floating r ++ ", " ++ floating i ++ ")", ids)
      SSequence "Text" xs -> (quote (map chr xs), ids)
      SSequence t xs ->
        let name = case t of "Bytes" -> "bytes"; "Utf16Text" -> "utf16"; _ -> "codePoints"
         in (name ++ "([" ++ intercalate ", " (map show xs) ++ "])", ids)
      SCharacter "Char" c -> (quote [chr c], ids)
      SCharacter _ c -> (show c, ids)
      SSymbol _ description -> symbol v description ids
      SScopedSymbol _ _ description -> symbol v description ids
      SAbsent t -> (case t of "Unit" -> "()"; "Null" -> "null"; _ -> "undefined", ids)
      SPresent t Nothing -> (if t == "Nullable" then "null" else "undefined", ids)
      SPresent t (Just inner) -> wrapped (if t == "Nullable" then "nullable(" else "optional(") ")" [inner] ids
      SList xs -> wrapped "[" "]" xs ids
      SData tag [] -> (short tag, ids)
      SData tag xs -> wrapped (short tag ++ "(") ")" xs ids
      SHandle t _ ->
        let (number, next) = numbered ("handle:" ++ t) v ids
         in (short t ++ "#" ++ show number, next)

-- | A descriptor text's data types and its last form, the one generated.
valuesFrom :: String -> (DataTable, Descriptor)
valuesFrom text =
  let forms = readDescriptor text
      table = [(descriptorName name, f) | f@(DescList (DescAtom "data" : name : _)) <- forms]
   in (table, last forms)

-- | count values generated from one SplitMix64 seed, rendered.
generatedValues :: String -> Word64 -> Integer -> Integer -> [String]
generatedValues text seed size count =
  let (table, d) = valuesFrom text
   in map renderValue (fst (runDraw (replicateM (fromInteger count) (generateValue table d size)) seed))

-- | The shrink candidates of the first value generated, rendered.
shrunkValues :: String -> Word64 -> Integer -> [String]
shrunkValues text seed size =
  let (table, d) = valuesFrom text
      first = fst (runDraw (generateValue table d size) seed)
   in map renderValue (shrinkValue table d first)

-- Stateful models. A model's spec (see LawSpec.MachineSpec) lists its data
-- types, start and commands; the callbacks beside it are the generated
-- definitions that call the adapters, the references over the model state,
-- preconditions, the abstraction and invariants, each taking symbols first.
-- A run is generated by simulating the pure model, so every command in it is
-- allowed by typestate, its precondition and its reference; it is then
-- executed against the adapters and every result, abstracted state and
-- invariant is checked. A failing run is shrunk by dropping commands and
-- shrinking arguments, replaying the model to keep each candidate valid.
-- Draws, shrink candidates and messages match every other target.

-- | A generated definition: symbols, then its arguments in order.
type ModelCallback = SymbolContext -> [Scalar] -> Either String Scalar

-- | A function of a symbol context and its arguments, taking the arguments
-- as a list, as model callbacks and remote definitions take them.
class Uncurried f where
  appliedTo :: f -> [Scalar] -> Either String Scalar

instance Uncurried (Either String Scalar) where
  appliedTo result [] = result
  appliedTo _ _ = Left "wrong number of arguments"

instance (Uncurried f) => Uncurried (Scalar -> f) where
  appliedTo f (x : xs) = appliedTo (f x) xs
  appliedTo _ [] = Left "wrong number of arguments"

uncurried :: (Uncurried f) => (SymbolContext -> f) -> SymbolContext -> [Scalar] -> Either String Scalar
uncurried f symbols = appliedTo (f symbols)

-- | A model: its spec, (start system, start model), each command's (system,
-- reference, precondition), the abstraction and the invariants, in the
-- spec's order.
data Model = Model
  { modelSpec :: String,
    modelStart :: (ModelCallback, ModelCallback),
    modelCommands :: [(ModelCallback, ModelCallback, Maybe ModelCallback)],
    modelAbstract :: Maybe ModelCallback,
    modelInvariants :: [ModelCallback]
  }

data ModelCommand = ModelCommand
  { mcName :: String,
    mcArguments :: [Descriptor],
    mcState :: Int,
    mcUnit :: Bool,
    mcNeeds :: [(String, Integer)],
    mcShifts :: [(String, Integer)],
    -- The argument naming the key the command touches, for per-key checks.
    mcKey :: Maybe Int,
    mcRun :: ModelCallback,
    mcReference :: ModelCallback,
    mcWhen :: Maybe ModelCallback,
    -- An actor's restart: never a generated step; injected crashes run it.
    mcRestart :: Bool
  }

-- | An injected crash of an actor model, given the run's start arguments:
-- restarting the system's actor, and the model state after the restart.
data CrashStep = CrashStep
  { crashSystem :: [Scalar] -> SymbolContext -> Scalar -> IO (),
    crashModel :: [Scalar] -> SymbolContext -> Scalar -> IO Scalar
  }

data ModelPlan = ModelPlan
  { planName :: String,
    planShared :: Bool,
    planTable :: DataTable,
    planStartIndices :: [Integer],
    planStartArguments :: [Descriptor],
    planStartRun :: ModelCallback,
    planStartModel :: ModelCallback,
    planCommands :: [ModelCommand],
    planAbstract :: Maybe ModelCallback,
    planInvariants :: [(String, ModelCallback)],
    planPerKey :: Bool,
    -- An actor model's crash step, numbered after the commands.
    planCrash :: Maybe CrashStep,
    -- linearizable, sequential, causal or eventual.
    planConsistency :: String
  }

-- | Start arguments, then each step's command index and arguments.
type ModelRun = ([Scalar], [(Int, [Scalar])])

-- | A command the model does not allow here, or a callback's failure.
data ModelStop = ModelInvalid | ModelRaised String deriving (Show)

instance Exception ModelStop

modelPlan :: Model -> ModelPlan
modelPlan model =
  asActor $
    ModelPlan
      { planName = name,
        planShared = kind == "shared",
        planTable = [(descriptorName n, f) | f@(DescList (DescAtom "data" : n : _)) <- forms],
        planStartIndices = integers (field "indices" startFields),
        planStartArguments = field "arguments" startFields,
        planStartRun = fst (modelStart model),
        planStartModel = snd (modelStart model),
        planCommands = filter (not . mcRestart) allCommands,
        planAbstract = modelAbstract model,
        planInvariants = zip kinds (modelInvariants model),
        planPerKey = not (null [() | DescList [DescAtom "perkey", DescAtom "true"] <- forms]),
        planCrash = Nothing,
        planConsistency = case [descriptorName c | DescList [DescAtom "consistency", c] <- forms] of
          c : _ -> c
          [] -> "linearizable"
      }
  where
    allCommands = zipWith command [rest | DescList (DescAtom "command" : rest) <- forms] (modelCommands model)
    restart = find mcRestart allCommands
    -- An actor model's start and handlers run inside an actor; the
    -- abstraction and state invariants read its state between messages.
    actor = not (null [() | DescList [DescAtom "actor", DescAtom "true"] <- forms])
    asActor plan
      | not actor = plan
      | otherwise =
          plan
            { planStartRun = actorStartCallback (planStartRun plan),
              planCrash = Just (actorCrashStep (planStartRun plan) (planStartModel plan) restart),
              planCommands = [c {mcRun = actorCommandCallback (mcUnit c) (mcRun c)} | c <- planCommands plan],
              planAbstract = fmap actorStateCallback (planAbstract plan),
              planInvariants = [(k, if k == "model" then p else actorStateCallback p) | (k, p) <- planInvariants plan]
            }
    forms = readDescriptor (modelSpec model)
    (name, kind) = case forms of
      DescList (_ : n : k : _) : _ -> (descriptorName n, descriptorName k)
      _ -> error "invalid model spec"
    startFields = case [rest | DescList (DescAtom "start" : rest) <- forms] of
      rest : _ -> rest
      [] -> error "model spec without a start"
    kinds = case [map descriptorName rest | DescList (DescAtom "invariants" : rest) <- forms] of
      ks : _ -> ks
      [] -> []
    field key fs = case [rest | DescList (k : rest) <- reverse fs, k == DescAtom key] of
      rest : _ -> rest
      [] -> []
    integers = map (\d -> case d of DescInteger k -> k; _ -> error "integer expected in model spec")
    pair d = case d of
      DescList [DescAtom k, DescInteger v] -> (k, v)
      _ -> error ("invalid model typestate " ++ show d)
    command (nameForm : fs) (run, reference, precondition) =
      ModelCommand
        { mcName = descriptorName nameForm,
          mcArguments = field "arguments" fs,
          mcState = case field "state" fs of
            [DescInteger p] -> fromInteger p
            _ -> error "invalid command state position",
          mcUnit = field "unit" fs == [DescAtom "true"],
          mcNeeds = map pair (field "needs" fs),
          mcShifts = map pair (field "shifts" fs),
          mcKey = case field "key" fs of
            [DescInteger k] -> Just (fromInteger k)
            _ -> Nothing,
          mcRun = run,
          mcReference = reference,
          mcWhen = precondition,
          mcRestart = field "restart" fs == [DescAtom "true"]
        }
    command [] _ = error "invalid command form"

-- | Whether a step index is an actor's injected crash.
isCrashStep :: ModelPlan -> Int -> Bool
isCrashStep plan index = index >= length (planCommands plan)

stepName :: ModelPlan -> Int -> String
stepName plan index = if isCrashStep plan index then "crash" else mcName (planCommands plan !! index)

stepArguments :: ModelPlan -> Int -> [Descriptor]
stepArguments plan index = if isCrashStep plan index then [] else mcArguments (planCommands plan !! index)

-- | The model state after an injected crash, or ModelInvalid.
crashModelState :: ModelPlan -> [Scalar] -> SymbolContext -> Scalar -> IO Scalar
crashModelState plan startArgs symbols state = case planCrash plan of
  Just crash -> crashModel crash startArgs symbols state
  Nothing -> throwIO ModelInvalid

admits :: ModelCommand -> [Integer] -> Bool
admits command indices = and (zipWith needs (mcNeeds command) indices)
  where
    needs (kind, k) i = if kind == "atleast" then i >= k else i == k

shifted :: ModelCommand -> [Integer] -> [Integer]
shifted command = zipWith shift (mcShifts command)
  where
    shift (kind, d) i = if kind == "by" then i + d else d

-- | An exception's message, without the location or context GHC adds.
exceptionText :: SomeException -> String
exceptionText e = case fromException e of
  Just (ErrorCall message) -> message
  Nothing -> case e of SomeException inner -> displayException inner

-- | Calls a callback, evaluating its result in full; a thrown exception is
-- a Left like any other failure.
callModel :: ModelCallback -> SymbolContext -> [Scalar] -> IO (Either String Scalar)
callModel f symbols args = do
  outcome <-
    try
      ( evaluate
          ( case f symbols args of
              Left message -> length message `seq` Left message
              Right value -> deepScalar value `seq` Right value
          )
      )
  pure (either (Left . exceptionText) id outcome)

-- | A callback's result, or ModelRaised.
callOrRaise :: ModelCallback -> SymbolContext -> [Scalar] -> IO Scalar
callOrRaise f symbols args = callModel f symbols args >>= either (throwIO . ModelRaised) pure

productField :: Bool -> Scalar -> Scalar
productField lastField value = case value of
  SData _ fields@(first : _) -> if lastField then last fields else first
  _ -> error ("expected a product, got " ++ renderValue value)

-- | The model state and result after a command, or ModelInvalid.
stepModel :: ModelCommand -> SymbolContext -> [Scalar] -> Scalar -> IO (Scalar, Scalar)
stepModel command symbols args state = do
  case mcWhen command of
    Nothing -> pure ()
    Just precondition -> do
      allowed <- callModel precondition symbols [state]
      case allowed of
        Right (SBool True) -> pure ()
        _ -> throwIO ModelInvalid
  out <- callModel (mcReference command) symbols (args ++ [state])
  case out of
    Left _ -> throwIO ModelInvalid
    Right value
      | mcUnit command -> pure (value, SAbsent "Unit")
      | otherwise -> case value of
          SData _ (result : next : _) -> pure (next, result)
          _ -> throwIO (ErrorCall ("expected a product, got " ++ renderValue value))

-- | Narrow an integer descriptor with the current abstract-state indices.
modelArgument :: [Integer] -> Descriptor -> Descriptor
modelArgument indices (DescList (DescAtom "dependent" : base : conditions)) =
  case base of
    DescList [DescAtom "int", name, low, high] ->
      let tighten (lo, hi) (DescList [DescAtom op, expression]) =
            let n = modelBound indices expression
                lower = n + if op == ">" then 1 else 0
                upper = n - if op == "<" then 1 else 0
                l = if op `elem` [">", ">=", "=="] then Just (maybe lower (max lower) lo) else lo
                h = if op `elem` ["<", "<=", "=="] then Just (maybe upper (min upper) hi) else hi
             in (l, h)
          tighten _ _ = error "unsupported model argument condition"
          bound (DescInteger n) = Just n
          bound _ = Nothing
          (lo, hi) = foldl tighten (bound low, bound high) conditions
       in DescList [DescAtom "int", name, maybe DescNone DescInteger lo, maybe DescNone DescInteger hi]
    _ -> error "unsupported dependent model argument type"
modelArgument _ d = d

modelBound :: [Integer] -> Descriptor -> Integer
modelBound _ (DescInteger n) = n
modelBound indices (DescList [DescAtom "index", DescInteger k]) = indices !! fromInteger k
modelBound indices (DescList [DescAtom op, a, b]) =
  let x = modelBound indices a; y = modelBound indices b
   in case op of "+" -> x + y; "-" -> x - y; "*" -> x * y; _ -> error "unsupported model argument bound"
modelBound _ _ = error "unsupported model argument bound"

modelBase :: Descriptor -> Descriptor
modelBase (DescList (DescAtom "dependent" : base : _)) = base
modelBase d = d

emptyModelArguments :: [Descriptor] -> Bool
emptyModelArguments =
  any
    ( \d -> case d of
        DescList [DescAtom "int", _, DescInteger lo, DescInteger hi] -> lo > hi
        DescList [DescAtom "oneof", _] -> True
        _ -> False
    )

validModelArguments :: [Descriptor] -> [Scalar] -> Bool
validModelArguments ds values = and (zipWith valid ds values)
  where
    valid (DescList [DescAtom "int", _, lo, hi]) (SInteger _ n) =
      (case lo of DescInteger l -> n >= l; _ -> True) && (case hi of DescInteger h -> n <= h; _ -> True)
    valid _ _ = True

-- | Whether the model allows every step of a run.
simulateRun :: ModelPlan -> ModelRun -> IO Bool
simulateRun plan run = do
  symbols <- newSymbolContext
  maybe False (const True) <$> simulateFinal plan symbols run

-- | The model state after a run, or Nothing when the model does not allow
-- every step of it.
simulateFinal :: ModelPlan -> SymbolContext -> ModelRun -> IO (Maybe Scalar)
simulateFinal plan symbols (startArgs, steps) = do
  started <- callModel (planStartModel plan) symbols startArgs
  case started of
    Left _ -> pure Nothing
    Right state0 -> do
      let go state _ [] = pure (Just state)
          go state indices ((index, _) : rest) | isCrashStep plan index = do
            stepped <- try (crashModelState plan startArgs symbols state)
            case stepped of
              Left (_ :: ModelStop) -> pure Nothing
              Right next -> go next indices rest
          go state indices ((index, args) : rest) = do
            let command = planCommands plan !! index
            if not (admits command indices) || not (validModelArguments (map (modelArgument indices) (mcArguments command)) args)
              then pure Nothing
              else do
                stepped <- try (stepModel command symbols args state)
                case stepped of
                  Left ModelInvalid -> pure Nothing
                  Left (ModelRaised _) -> pure Nothing
                  Right (next, _) -> go next (shifted command indices) rest
      go state0 (planStartIndices plan) steps

drawIO :: IORef Word64 -> Draw a -> IO a
drawIO source draw = do
  seed <- readIORef source
  let (value, next) = runDraw draw seed
  writeIORef source next
  pure value

-- Generation honours the reference. A step is drawn among the commands
-- enabled at the model state: typestate admits them, their precondition
-- holds, and some arguments are inside the reference's refinements. When a
-- command's argument tuples are few (finiteSteps), each is tried against
-- the reference and one valid tuple is chosen, as QuickCheck state machines
-- generate from a precondition. Otherwise arguments are drawn and checked
-- again, up to stepAttempts times, and every draw the reference rejects is
-- counted. A run where the reference rejected more draws than it accepted
-- shows little, so its check is incomplete, never passed.
-- ref:DEC-honest-model-steps

-- | The most argument tuples of one step that are enumerated instead of drawn.
finiteSteps :: Int
finiteSteps = 64

-- | How many times a step's arguments are drawn before the step is given up.
stepAttempts :: Int
stepAttempts = 8

-- | The commands enabled at a state, each with its valid argument tuples,
-- or Nothing to draw them.
enabledSteps :: ModelPlan -> SymbolContext -> Scalar -> [Integer] -> IO [(Int, Maybe [[Scalar]])]
enabledSteps plan symbols state indices = concat <$> mapM enabled (zip [0 ..] (planCommands plan))
  where
    enabled (i, command) = do
      let descriptors = map (modelArgument indices) (mcArguments command)
      holds <-
        if not (admits command indices) || emptyModelArguments descriptors
          then pure False
          else case mcWhen command of
            Nothing -> pure True
            Just guard -> either (const False) (== SBool True) <$> callModel guard symbols [state]
      if not holds
        then pure []
        else case mapM (finiteValues (planTable plan) finiteSteps) descriptors >>= productWithin finiteSteps of
          Nothing -> pure [(i, Nothing)]
          Just tuples -> do
            valid <- filterM (accepts command) tuples
            pure [(i, Just valid) | not (null valid)]
    -- Outside the reference: not a step here.
    accepts command args = do
      stepped <- try (stepModel command symbols args state)
      pure (either (\(_ :: ModelStop) -> False) (const True) stepped)

-- | A generated step and the model state after it; NoStep when every draw
-- was rejected, NoneEnabled when no command is enabled.
data Taken = NoneEnabled | NoStep | Taken (Int, [Scalar]) Scalar

-- | The next step of a run; rejected counts the draws the reference rejects.
nextStep :: ModelPlan -> SymbolContext -> IORef Word64 -> [Scalar] -> Scalar -> [Integer] -> Integer -> Bool -> IORef Int -> IO Taken
nextStep plan symbols source startArgs state indices size crashes rejected = do
  enabled <- enabledSteps plan symbols state indices
  if null enabled
    then pure NoneEnabled
    else do
      pick <- drawIO source (drawBelow (toInteger (length enabled)))
      -- One step in eight of an actor's run is a crash.
      crash <- case planCrash plan of
        Just _ | crashes -> (== 0) <$> drawIO source (drawBelow 8)
        _ -> pure False
      let (index, choices) = enabled !! fromInteger pick
          command = planCommands plan !! index
          descriptors = map (modelArgument indices) (mcArguments command)
          attempt 0 = pure NoStep
          attempt k = do
            args <- mapM (\d -> drawIO source (generateValue (planTable plan) d size)) descriptors
            stepped <- try (stepModel command symbols args state)
            case stepped of
              Left (_ :: ModelStop) -> modifyIORef' rejected (+ 1) >> attempt (k - 1)
              Right (next, _) -> pure (Taken (index, args) next)
      if crash
        then do
          stepped <- try (crashModelState plan startArgs symbols state)
          case stepped of
            Left (_ :: ModelStop) -> pure NoStep
            Right next -> pure (Taken (length (planCommands plan), []) next)
        else case choices of
          Just tuples -> do
            args <- case tuples of
              [only] -> pure only
              _ -> (tuples !!) . fromInteger <$> drawIO source (drawBelow (toInteger (length tuples)))
            (next, _) <- stepModel command symbols args state
            pure (Taken (index, args) next)
          Nothing -> attempt stepAttempts

generateRun :: ModelPlan -> IORef Word64 -> Integer -> Integer -> IO (ModelRun, Int)
generateRun plan = generateRunWith False plan

-- | A generated run, and how many of its drawn steps the reference rejected;
-- with crashes, one step in eight of an actor's run is an injected crash
-- (drawn right after the command, as on every target).
generateRunWith :: Bool -> ModelPlan -> IORef Word64 -> Integer -> Integer -> IO (ModelRun, Int)
generateRunWith crashes plan source len size = do
  symbols <- newSymbolContext
  startArgs <- mapM (\d -> drawIO source (generateValue (planTable plan) d size)) (planStartArguments plan)
  started <- callModel (planStartModel plan) symbols startArgs
  case started of
    Left _ -> pure ((startArgs, []), 0)
    Right state0 -> do
      rejected <- newIORef 0
      let go 0 _ _ acc = pure (reverse acc)
          go n state indices acc = do
            taken <- nextStep plan symbols source startArgs state indices size crashes rejected
            case taken of
              NoneEnabled -> pure (reverse acc)
              NoStep -> go (n - 1) state indices acc
              Taken step@(index, _) next
                | isCrashStep plan index -> go (n - 1) next indices (step : acc)
                | otherwise -> go (n - 1) next (shifted (planCommands plan !! index) indices) (step : acc)
      steps <- go len state0 (planStartIndices plan) []
      count <- readIORef rejected
      pure ((startArgs, steps), count)

-- | Whether the reference rejected more of a run's drawn steps than it accepted.
mostlyRejected :: Int -> Int -> Bool
mostlyRejected accepted rejected = rejected > accepted

incompleteRun :: ModelPlan -> String -> Int -> Int -> String
incompleteRun plan run accepted rejected =
  "incomplete model generation: model "
    ++ planName plan
    ++ "'s "
    ++ run
    ++ " drew "
    ++ show rejected
    ++ " steps its reference rejected and "
    ++ show accepted
    ++ " it accepted; fewer than half of its steps are valid, so it shows little of the system"

-- | How a failing run's rejected draws read after its failure.
rejectedNote :: Int -> String
rejectedNote 0 = ""
rejectedNote rejected = " (the reference rejected " ++ show rejected ++ " drawn steps of this run)"

-- | One line of JSON per model check, appended to the file
-- LAWSPEC_MODEL_REPORT names: how many runs and steps it checked, and how
-- many drawn steps the reference rejected.
reportModel :: ModelPlan -> String -> Int -> Int -> Int -> String -> IO ()
reportModel plan check runs steps rejected outcome = do
  path <- lookupEnv "LAWSPEC_MODEL_REPORT"
  case path of
    Just file | not (null file) -> do
      let line =
            "{\"model\":\""
              ++ planName plan
              ++ "\",\"check\":\""
              ++ check
              ++ "\",\"runs\":"
              ++ show runs
              ++ ",\"steps\":"
              ++ show steps
              ++ ",\"rejected\":"
              ++ show rejected
              ++ ",\"outcome\":\""
              ++ outcome
              ++ "\"}\n"
      -- The report is a side channel; the check's own result stands.
      written <- try (appendFile file line)
      either (\(_ :: SomeException) -> pure ()) pure written
    _ -> pure ()

-- | Nothing when the system agrees with the model along the run; otherwise
-- the failing step's number and what went wrong.
executeRun :: ModelPlan -> ModelRun -> IO (Maybe (Int, String))
executeRun plan (startArgs, steps) = do
  symbols <- newSymbolContext
  stepRef <- newIORef 0
  outcome <-
    try
      ( do
          state0 <- callOrRaise (planStartRun plan) symbols startArgs
          expected0 <- callOrRaise (planStartModel plan) symbols startArgs
          failure0 <- checkModelState plan symbols state0 expected0
          case failure0 of
            Just failure -> pure (Just failure)
            Nothing -> do
              let go _ _ [] = pure Nothing
                  go state expected ((index, _) : rest) | isCrashStep plan index = do
                    modifyIORef' stepRef (+ 1)
                    forM_ (planCrash plan) (\crash -> crashSystem crash startArgs symbols state)
                    expected' <- crashModelState plan startArgs symbols expected
                    failure <- checkModelState plan symbols state expected'
                    case failure of
                      Just _ -> pure failure
                      Nothing -> go state expected' rest
                  go state expected ((index, args) : rest) = do
                    modifyIORef' stepRef (+ 1)
                    let command = planCommands plan !! index
                        position = mcState command
                    out <- callOrRaise (mcRun command) symbols (take position args ++ [state] ++ drop position args)
                    let (result, state') =
                          if planShared plan
                            then (out, state)
                            else (if mcUnit command then SAbsent "Unit" else productField False out, productField True out)
                    _ <- evaluate (deepScalar result `seq` deepScalar state')
                    (expected', wanted) <- stepModel command symbols args expected
                    order <-
                      if mcUnit command
                        then pure EQ
                        else either (throwIO . ModelRaised) pure (compareValues result wanted)
                    if order /= EQ
                      then pure (Just ("returned " ++ renderValue result ++ "; the model returns " ++ renderValue wanted))
                      else do
                        failure <- checkModelState plan symbols state' expected'
                        case failure of
                          Just _ -> pure failure
                          Nothing -> go state' expected' rest
              go state0 expected0 steps
      )
  step <- readIORef stepRef
  pure $ case outcome of
    Right Nothing -> Nothing
    Right (Just message) -> Just (step, message)
    Left e ->
      Just
        ( step,
          case fromException e of
            Just ModelInvalid -> "the model does not allow this step"
            Just (ModelRaised message) -> "raised error: " ++ message
            Nothing -> "raised error: " ++ exceptionText e
        )

checkModelState :: ModelPlan -> SymbolContext -> Scalar -> Scalar -> IO (Maybe String)
checkModelState plan symbols state expected = do
  abstracted <- case planAbstract plan of
    Nothing -> pure Nothing
    Just abstract -> do
      actual <- callOrRaise abstract symbols [state]
      order <- either (throwIO . ModelRaised) pure (compareValues actual expected)
      pure
        ( if order /= EQ
            then Just ("the state is " ++ renderValue actual ++ "; the model is " ++ renderValue expected)
            else Nothing
        )
  case abstracted of
    Just _ -> pure abstracted
    Nothing -> invariants (planInvariants plan)
  where
    invariants [] = pure Nothing
    invariants ((kind, invariant) : rest) = do
      holds <- callOrRaise invariant symbols [if kind == "model" then expected else state]
      case holds of
        SBool True -> invariants rest
        SBool False -> pure (Just ("an invariant on the " ++ kind ++ " fails"))
        _ -> throwIO (ModelRaised "Bool required")

-- | Smaller runs: dropping halves, quarters and so on of the steps, then
-- shrinking each step's arguments, then the start's.
runCandidates :: ModelPlan -> ModelRun -> [ModelRun]
runCandidates plan (startArgs, steps) =
  [ (startArgs, take begin steps ++ drop (begin + size) steps)
  | size <- takeWhile (>= 1) (iterate (`div` 2) (n `div` 2)),
    begin <- [0, size .. n - 1]
  ]
    ++ [ (startArgs, take k steps ++ [(index, replace j c args)] ++ drop (k + 1) steps)
       | (k, (index, args)) <- zip [0 ..] steps,
         (j, (d, arg)) <- zip [0 ..] (zip (stepArguments plan index) args),
         c <- shrinkValue (planTable plan) (modelBase d) arg
       ]
    ++ [ (replace j c startArgs, steps)
       | (j, (d, arg)) <- zip [0 ..] (zip (planStartArguments plan) startArgs),
         c <- shrinkValue (planTable plan) d arg
       ]
  where
    n = length steps
    replace j c xs = take j xs ++ [c] ++ drop (j + 1) xs

shrinkRun :: ModelPlan -> ModelRun -> (Int, String) -> Int -> IO (ModelRun, (Int, String))
shrinkRun plan run failure budget
  | budget <= 0 = pure (run, failure)
  | otherwise = go (runCandidates plan run) budget
  where
    go [] _ = pure (run, failure)
    go (candidate : rest) b = do
      let b' = b - 1
      if b' <= 0
        then pure (run, failure)
        else do
          valid <- simulateRun plan candidate
          if not valid
            then go rest b'
            else do
              found <- executeRun plan candidate
              case found of
                Just failure' -> shrinkRun plan candidate failure' b'
                Nothing -> go rest b'

describeRun :: ModelPlan -> ModelRun -> String
describeRun plan (startArgs, steps) =
  let call name args = name ++ "(" ++ joinComma (map renderValue args) ++ ")"
      joinComma [] = ""
      joinComma texts = foldr1 (\a b -> a ++ ", " ++ b) texts
      parts = call "start" startArgs : [call (stepName plan i) args | (i, args) <- steps]
   in foldr1 (\a b -> a ++ "; " ++ b) parts

-- | Checks the system against its model on generated runs: Nothing, or the
-- failure naming the shortest failing run found. 100 cases of up to 20
-- steps, 2000 shrinks, seeded from LAWSPEC_SEED or 0.
--
-- A stateful model is checked by running generated command sequences against
-- the system and the model side by side, then shrinking a failing run.
-- ref:DEC-stateful-models-linearizability
checkModel :: Model -> IO (Maybe String)
checkModel = checkModelWith 100 20 2000 Nothing

-- | checkModel with the number of cases, the longest run, the shrink
-- budget and the seed (Nothing: LAWSPEC_SEED, else 0).
checkModelWith :: Int -> Int -> Int -> Maybe Word64 -> Model -> IO (Maybe String)
checkModelWith cases maxLength maxShrinks seedOverride model = do
  seed <- case seedOverride of
    Just s -> pure s
    Nothing -> maybe 0 (fromInteger . read) <$> lookupEnv "LAWSPEC_SEED"
  source <- newIORef seed
  let plan = modelPlan model
      loop c steps rejected
        | c >= cases = do
            reportModel plan "sequential" cases steps rejected "passed"
            pure Nothing
        | otherwise = do
            len <- drawIO source (drawBelow (toInteger maxLength + 1))
            (run, runRejected) <- generateRunWith True plan source len (1 + toInteger (c `mod` 8))
            let accepted = length (snd run)
                steps' = steps + accepted
                rejected' = rejected + runRejected
            if mostlyRejected accepted runRejected
              then do
                reportModel plan "sequential" (c + 1) steps' rejected' "incomplete"
                throwIO (ErrorCall (incompleteRun plan ("run " ++ show (c + 1) ++ " of " ++ show cases) accepted runRejected))
              else do
                failure <- executeRun plan run
                case failure of
                  Nothing -> loop (c + 1) steps' rejected'
                  Just found -> do
                    reportModel plan "sequential" (c + 1) steps' rejected' "failed"
                    (run', (step, message)) <- shrinkRun plan run found maxShrinks
                    pure
                      ( Just
                          ( "model "
                              ++ planName plan
                              ++ " fails at step "
                              ++ show step
                              ++ " of "
                              ++ describeRun plan run'
                              ++ ": "
                              ++ message
                              ++ rejectedNote runRejected
                          )
                      )
  loop 0 0 0

-- Parallel runs of a shared model. A case is a sequential prefix and one
-- branch per thread, generated so that the model allows every interleaving
-- of the branches (a search over each thread's position and the model state,
-- memoized). The system runs the branches at the same time, each call's start
-- and return recorded on one counter, with random yields and short sleeps
-- around calls to shake out rare schedules. The history must be
-- linearizable: some interleaving that keeps every call after those that
-- returned before it started must give every result the model gives and
-- leave the state it leaves (a Wing-Gong search, memoized on the same
-- positions and model state). Each case runs several times.

-- | A sequential prefix, then each thread's branch of steps.
type ParallelCase = (ModelRun, [[(Int, [Scalar])]])

-- | The default number of threads and the longest branch.
parallelThreads, parallelBranch :: Int
parallelThreads = 3
parallelBranch = 5

allM :: (a -> IO Bool) -> [a] -> IO Bool
allM _ [] = pure True
allM p (x : xs) = p x >>= \ok -> if ok then allM p xs else pure False

anyM :: (a -> IO Bool) -> [a] -> IO Bool
anyM _ [] = pure False
anyM p (x : xs) = p x >>= \ok -> if ok then pure True else anyM p xs

-- | Whether a search key was seen before; records it if not.
seenBefore :: IORef [([Int], String)] -> ([Int], String) -> IO Bool
seenBefore seen key = do
  keys <- readIORef seen
  if key `elem` keys then pure True else writeIORef seen (key : keys) >> pure False

-- | The positions with thread i one step further.
advanceAt :: Int -> [Int] -> [Int]
advanceAt i positions = [if j == i then k + 1 else k | (j, k) <- zip [0 ..] positions]

-- | Whether the model allows the prefix then every interleaving.
parallelAllowed :: ModelPlan -> ParallelCase -> IO Bool
parallelAllowed plan (prefix, branches) = do
  symbols <- newSymbolContext
  final <- simulateFinal plan symbols prefix
  case final of
    Nothing -> pure False
    Just state0 -> do
      seen <- newIORef []
      let visit positions state = do
            old <- seenBefore seen (positions, renderValue state)
            if old then pure True else allM (stepFrom positions state) (zip [0 ..] branches)
          stepFrom positions state (i, branch) = do
            let k = positions !! i
            if k >= length branch
              then pure True
              else do
                let (index, args) = branch !! k
                stepped <- try (stepModel (planCommands plan !! index) symbols args state)
                case stepped of
                  Left ModelInvalid -> pure False
                  Left (ModelRaised _) -> pure False
                  Right (next, _) -> visit (advanceAt i positions) next
      visit (map (const 0) branches) state0

generateBranch :: ModelPlan -> IORef Word64 -> Scalar -> Integer -> Integer -> IORef Int -> IO [(Int, [Scalar])]
generateBranch plan source state0 len size rejected = do
  symbols <- newSymbolContext
  let go 0 _ acc = pure (reverse acc)
      go n state acc = do
        taken <- nextStep plan symbols source [] state (planStartIndices plan) size False rejected
        case taken of
          NoneEnabled -> pure (reverse acc)
          NoStep -> go (n - 1) state acc
          Taken step next -> go (n - 1) next (step : acc)
  go len state0 []

generateParallel :: ModelPlan -> IORef Word64 -> Integer -> Int -> Int -> IORef Int -> IO ParallelCase
generateParallel plan source size threads branchLength rejected = do
  prefixLength <- drawIO source (drawBelow 4)
  (prefix, prefixRejected) <- generateRun plan source prefixLength size
  modifyIORef' rejected (+ prefixRejected)
  symbols <- newSymbolContext
  final <- simulateFinal plan symbols prefix
  case final of
    Nothing -> pure (prefix, replicate threads [])
    Just state -> do
      branches <- forM [1 .. threads] $ \_ -> do
        n <- drawIO source (drawBelow (toInteger branchLength))
        generateBranch plan source state (1 + n) size rejected
      -- Drop the last step of the longest branch (the first, among equals)
      -- until every interleaving is allowed.
      let trim bs = do
            allowed <- parallelAllowed plan (prefix, bs)
            if allowed
              then pure (prefix, bs)
              else do
                let longest = maximum (map length bs)
                    i = length (takeWhile ((/= longest) . length) bs)
                trim [if j == i then init b else b | (j, b) <- zip [0 :: Int ..] bs]
      trim branches

-- | Nothing, a yield, or a sleep of 10 or 100 microseconds.
perturb :: IORef Word64 -> IO ()
perturb source = do
  choice <- drawIO source (drawBelow 4)
  case choice of
    0 -> pure ()
    1 -> yield
    2 -> threadDelay 10
    _ -> threadDelay 100

branchName :: Int -> String
branchName i = [chr (ord 'A' + i)]

-- | Nothing when the history is linearizable; otherwise what went wrong.
executeParallel :: ModelPlan -> ParallelCase -> Word64 -> IO (Maybe String)
executeParallel plan (prefix@(startArgs, steps), branches) shake = do
  symbols <- newSymbolContext
  let withState command state args = take (mcState command) args ++ [state] ++ drop (mcState command) args
  prepared <-
    try
      ( do
          state <- callOrRaise (planStartRun plan) symbols startArgs
          mapM_
            ( \(index, args) ->
                let command = planCommands plan !! index
                 in callOrRaise (mcRun command) symbols (withState command state args)
            )
            steps
          pure state
      )
  case prepared of
    Left e ->
      pure
        ( Just
            ( "the prefix raised error: " ++ case fromException e of
                Just (ModelRaised message) -> message
                _ -> exceptionText e
            )
        )
    Right state -> do
      clock <- newIORef (0 :: Int)
      errors <- newIORef []
      let tick = atomicModifyIORef' clock (\c -> (c + 1, c + 1))
          branch i steps' = do
            own <- newSymbolContext
            source <- newIORef (shake `xor` (fromIntegral (i + 1) * 0x9E3779B97F4A7C15))
            forM steps' $ \(index, args) -> do
              let command = planCommands plan !! index
              perturb source
              called <- tick
              -- callModel forces the result in full, so the effect happens here.
              out <- callModel (mcRun command) own (withState command state args)
              result <- case out of
                Left message -> do
                  atomicModifyIORef' errors (\es -> (es ++ [mcName command ++ " raised error: " ++ message], ()))
                  pure (SAbsent "Unit")
                Right value -> pure value
              returned <- tick
              perturb source
              pure (called, returned, result)
      dones <- forM (zip [0 :: Int ..] branches) $ \(i, steps') -> do
        done <- newEmptyMVar
        _ <- forkIO (try (branch i steps') >>= putMVar done)
        pure done
      outcomes <- mapM takeMVar dones
      raised <- readIORef errors
      case (raised, [e | Left e <- outcomes]) of
        (message : _, _) -> pure (Just message)
        ([], e : _) -> pure (Just ("raised error: " ++ exceptionText e))
        ([], []) -> do
          let history = [h | Right h <- outcomes]
          expectedFinal <- simulateFinal plan symbols prefix
          final <- case planAbstract plan of
            Nothing -> pure (Right Nothing)
            Just abstract -> fmap Just <$> callModel abstract symbols [state]
          case (expectedFinal, final) of
            (Nothing, _) -> pure (Just "the model does not allow this step")
            (_, Left message) -> pure (Just ("raised error: " ++ message))
            (Just expected, Right actual) -> do
              found <- linearizable plan symbols branches history expected actual state
              let observed =
                    intercalate
                      "; "
                      [ branchName i
                          ++ ": "
                          ++ mcName (planCommands plan !! fst (branches !! i !! k))
                          ++ "() returned "
                          ++ renderValue result
                      | (i, h) <- zip [0 ..] history,
                        (k, (_, _, result)) <- zip [0 ..] h
                      ]
              pure
                ( if found
                    then Nothing
                    else Just ("no order of the parallel calls agrees with the model (" ++ observed ++ ")")
                )

-- | Whether the history linearizes, with the final state and invariants the
-- model gives. For a set or map whose every call touches one key, each key's
-- calls are linearized separately (the keys are independent), one group
-- after another; otherwise all calls at once.
linearizable ::
  ModelPlan ->
  SymbolContext ->
  [[(Int, [Scalar])]] ->
  [[(Int, Int, Scalar)]] ->
  Scalar ->
  Maybe Scalar ->
  Scalar ->
  IO Bool
linearizable plan symbols branches history expected0 final state
  | not (planPerKey plan) = linearize plan symbols branches history expected0 finish
  | otherwise = groups keys expected0
  where
    finish modelState =
      if maybe False (\actual -> compareValues actual modelState /= Right EQ) final
        then pure False
        else
          allM
            ( \(kind, invariant) -> do
                holds <- callModel invariant symbols [if kind == "model" then modelState else state]
                pure (case holds of Right (SBool True) -> True; _ -> False)
            )
            (planInvariants plan)
    keyOf (index, args) = case mcKey (planCommands plan !! index) of
      Just a -> renderValue (args !! a)
      Nothing -> error "per-key model command without a key"
    calls = [zip branch h | (branch, h) <- zip branches history]
    keys = sort (nub [keyOf step | branch <- branches, step <- branch])
    groups [] modelState = finish modelState
    groups (key : rest) modelState = do
      let parts = [[c | c@(step, _) <- branch, keyOf step == key] | branch <- calls]
      ends <- newIORef Nothing
      found <-
        linearize
          plan
          symbols
          (map (map fst) parts)
          (map (map snd) parts)
          modelState
          (\end -> writeIORef ends (Just end) >> pure True)
      if not found
        then pure False
        else do
          end <- readIORef ends
          maybe (pure False) (groups rest) end

-- | A Wing-Gong search: linearize, next, a call no pending call on another
-- thread returned before; memoized on positions and the model state. The
-- last argument judges each complete order's final model state.
--
-- ref:wing-gong-linearizability
linearize ::
  ModelPlan ->
  SymbolContext ->
  [[(Int, [Scalar])]] ->
  [[(Int, Int, Scalar)]] ->
  Scalar ->
  (Scalar -> IO Bool) ->
  IO Bool
linearize plan symbols branches history expected0 finish
  -- Threads that never message each other see only their own calls.
  | mode == "causal" = allM replay (zip branches history)
  | otherwise = search
  where
    mode = planConsistency plan
    replay (branch, calls) = go expected0 (zip branch calls)
      where
        go _ [] = pure True
        go state (((index, args), (_, _, result)) : rest) = do
          let command = planCommands plan !! index
          stepped <- try (stepModel command symbols args state)
          case stepped of
            Left (_ :: ModelStop) -> pure False
            Right (after, wanted)
              | not (mcUnit command) && compareValues result wanted /= Right EQ -> pure False
              | otherwise -> go after rest
    search = searchOrders plan symbols branches history expected0 finish

-- | The Wing-Gong search itself, by the plan's consistency: sequential
-- drops real time, eventual checks no results.
searchOrders ::
  ModelPlan ->
  SymbolContext ->
  [[(Int, [Scalar])]] ->
  [[(Int, Int, Scalar)]] ->
  Scalar ->
  (Scalar -> IO Bool) ->
  IO Bool
searchOrders plan symbols branches history expected0 finish = do
  seen <- newIORef []
  let threads = length branches
      lengths = map length branches
      returnedAt j k = let (_, r, _) = history !! j !! k in r
      visit positions modelState = do
        old <- seenBefore seen (positions, renderValue modelState)
        if old
          then pure False
          else
            if and (zipWith (==) positions lengths)
              then finish modelState
              else anyM (next positions modelState) [0 .. threads - 1]
      next positions modelState i = do
        let k = positions !! i
        if k == lengths !! i
          then pure False
          else do
            let (called, _, result) = history !! i !! k
                blocked =
                  planConsistency plan == "linearizable"
                    && or
                      [ positions !! j < lengths !! j && returnedAt j (positions !! j) < called
                      | j <- [0 .. threads - 1],
                        j /= i
                      ]
            if blocked
              then pure False
              else do
                let (index, args) = branches !! i !! k
                    command = planCommands plan !! index
                stepped <- try (stepModel command symbols args modelState)
                case stepped of
                  Left ModelInvalid -> pure False
                  Left (ModelRaised _) -> pure False
                  Right (after, wanted)
                    | planConsistency plan /= "eventual" && not (mcUnit command) && compareValues result wanted /= Right EQ -> pure False
                    | otherwise -> visit (advanceAt i positions) after
  visit (map (const 0) branches) expected0

-- | How a failure names a consistency model.
consistentWord :: String -> String
consistentWord mode = case mode of
  "sequential" -> "sequentially consistent"
  "causal" -> "causally consistent"
  "eventual" -> "eventually consistent"
  _ -> "linearizable"

-- | The first failure of repeated runs, run k shaken with shake + k.
parallelFails :: ModelPlan -> ParallelCase -> Int -> Word64 -> IO (Maybe String)
parallelFails plan parallelCase repeats shake = go 0
  where
    go attempt
      | attempt >= repeats = pure Nothing
      | otherwise = do
          failure <- executeParallel plan parallelCase (shake + fromIntegral attempt)
          case failure of
            Just _ -> pure failure
            Nothing -> go (attempt + 1)

-- | Smaller cases: dropping each prefix step, then each branch step, then
-- smaller arguments, branch by branch, step by step.
parallelCandidates :: ModelPlan -> ParallelCase -> [ParallelCase]
parallelCandidates plan (prefix@(startArgs, steps), branches) =
  [((startArgs, dropAt k steps), branches) | k <- [0 .. length steps - 1]]
    ++ [ (prefix, [if j == i then dropAt k b else b | (j, b) <- zip [0 :: Int ..] branches])
       | (i, branch) <- zip [0 ..] branches,
         k <- [0 .. length branch - 1]
       ]
    ++ [ (prefix, [if j == i then replace k (index, replace a c args) b else b | (j, b) <- zip [0 :: Int ..] branches])
       | (i, branch) <- zip [0 ..] branches,
         (k, (index, args)) <- zip [0 ..] branch,
         (a, (d, arg)) <- zip [0 ..] (zip (mcArguments (planCommands plan !! index)) args),
         c <- shrinkValue (planTable plan) d arg
       ]
  where
    dropAt k xs = take k xs ++ drop (k + 1) xs
    replace k x xs = take k xs ++ [x] ++ drop (k + 1) xs

shrinkParallel :: ModelPlan -> ParallelCase -> String -> Int -> Int -> Word64 -> IO (ParallelCase, String)
shrinkParallel plan parallelCase failure repeats budget shake
  | budget <= 0 = pure (parallelCase, failure)
  | otherwise = go (parallelCandidates plan parallelCase) budget
  where
    go [] _ = pure (parallelCase, failure)
    go (candidate : rest) b = do
      let b' = b - 1
      if b' <= 0
        then pure (parallelCase, failure)
        else do
          allowed <- parallelAllowed plan candidate
          if not allowed
            then go rest b'
            else do
              found <- parallelFails plan candidate repeats shake
              case found of
                Just failure' -> shrinkParallel plan candidate failure' repeats b' shake
                Nothing -> go rest b'

describeParallel :: ModelPlan -> ParallelCase -> String
describeParallel plan (prefix, branches) =
  let call (i, args) = mcName (planCommands plan !! i) ++ "(" ++ intercalate ", " (map renderValue args) ++ ")"
      describe steps = if null steps then "nothing" else intercalate "; " (map call steps)
      parts = [branchName i ++ ": " ++ describe b | (i, b) <- zip [0 ..] branches]
   in describeRun plan prefix
        ++ ", then "
        ++ intercalate ", " (init parts)
        ++ " and "
        ++ last parts
        ++ " at the same time"

-- | Checks a shared model's histories under concurrency: Nothing, or the
-- failure naming the smallest failing case found. 50 cases, each run 10
-- times, 300 shrinks, 3 threads of up to 5 steps, seeded from LAWSPEC_SEED
-- or 0.
--
-- A shared model promises linearizability unless it names a weaker consistency,
-- so concurrent histories are judged against some sequential order of the
-- calls. ref:herlihy-wing-linearizability
-- ref:DEC-stateful-models-linearizability
checkModelParallel :: Model -> IO (Maybe String)
checkModelParallel = checkModelParallelWith 50 10 300 parallelThreads parallelBranch Nothing

-- | checkModelParallel with the number of cases, the runs of each case, the
-- shrink budget, the threads, the longest branch and the seed (Nothing:
-- LAWSPEC_SEED, else 0).
checkModelParallelWith :: Int -> Int -> Int -> Int -> Int -> Maybe Word64 -> Model -> IO (Maybe String)
checkModelParallelWith cases repeats maxShrinks threads branchLength seedOverride model = do
  seed <- case seedOverride of
    Just s -> pure s
    Nothing -> maybe 0 (fromInteger . read) <$> lookupEnv "LAWSPEC_SEED"
  source <- newIORef (seed `xor` 0x5BD1E995)
  let plan = modelPlan model
      loop c steps rejectedTotal
        | c >= cases = do
            reportModel plan "parallel" cases steps rejectedTotal "passed"
            pure Nothing
        | otherwise = do
            rejectedRef <- newIORef 0
            parallelCase@((_, prefixSteps), branches) <- generateParallel plan source (1 + toInteger (c `mod` 8)) threads branchLength rejectedRef
            rejected <- readIORef rejectedRef
            let accepted = length prefixSteps + sum (map length branches)
                steps' = steps + accepted
                rejectedTotal' = rejectedTotal + rejected
            if mostlyRejected accepted rejected
              then do
                reportModel plan "parallel" (c + 1) steps' rejectedTotal' "incomplete"
                throwIO (ErrorCall (incompleteRun plan ("parallel case " ++ show (c + 1) ++ " of " ++ show cases) accepted rejected))
              else do
                shake <- drawIO source (Draw splitMix64)
                failure <- parallelFails plan parallelCase repeats shake
                case failure of
                  Nothing -> loop (c + 1) steps' rejectedTotal'
                  Just found -> do
                    reportModel plan "parallel" (c + 1) steps' rejectedTotal' "failed"
                    (parallelCase', message) <- shrinkParallel plan parallelCase found (max 2 (repeats `div` 2)) maxShrinks shake
                    pure
                      ( Just
                          ( "model "
                              ++ planName plan
                              ++ " is not "
                              ++ consistentWord (planConsistency plan)
                              ++ ": "
                              ++ describeParallel plan parallelCase'
                              ++ ": "
                              ++ message
                              ++ rejectedNote rejected
                          )
                      )
  loop 0 0 0

-- Scenarios: processes that drive a shared model's commands at the same time
-- and talk over channels (see LawSpec.Core.Program for the spec). Each
-- channel has a queue per direction; a process holds an end of a channel as
-- (channel, side), the first branch of a par to use a channel taking side 0.
-- A channel end sent over a channel moves to the receiver. Every command's
-- call and return are stamped on one counter; the history must linearize
-- against the model, and every expect must hold, on each of many schedules.
-- A process that ends, or fails, gives up the ends it still holds (and ends
-- on their way to it): the other side's receives then fail instead of
-- waiting, unless written with or else. Every third run crashes one
-- process of a par at a random point.

-- | A blocking queue with one reader at a time.
data ScenarioQueue = ScenarioQueue (MVar ([ScenarioItem], [ScenarioItem])) (MVar ())

newScenarioQueue :: IO ScenarioQueue
newScenarioQueue = ScenarioQueue <$> newMVar ([], []) <*> newEmptyMVar

pushQueue :: ScenarioQueue -> ScenarioItem -> IO ()
pushQueue (ScenarioQueue items signal) item = do
  modifyMVar items (\(front, back) -> pure ((front, item : back), ()))
  _ <- tryPutMVar signal ()
  pure ()

tryPopQueue :: ScenarioQueue -> IO (Maybe ScenarioItem)
tryPopQueue (ScenarioQueue items _) =
  modifyMVar
    items
    ( \(front, back) ->
        pure
          ( case front of
              x : rest -> ((rest, back), Just x)
              [] -> case reverse back of
                x : rest -> ((rest, []), Just x)
                [] -> (([], []), Nothing)
          )
    )

-- | The next item, waiting up to the given microseconds.
popQueue :: ScenarioQueue -> Int -> IO (Maybe ScenarioItem)
popQueue queue@(ScenarioQueue _ signal) micros = do
  item <- tryPopQueue queue
  case item of
    Just x -> pure (Just x)
    Nothing -> do
      woke <- timeout micros (takeMVar signal)
      case woke of
        Nothing -> tryPopQueue queue
        Just () -> popQueue queue micros

-- | A scenario channel: its number and name, then either two queues (side
-- s sends on queue s and receives from queue 1 - s) and whether each side's
-- process has ended, or, in a network run, an end per side on two nodes of
-- a faulty in-memory network, with the run's channels by name (a channel end
-- sent over the network travels as "<name>#<side>").
data ScenarioChannel = ScenarioChannel
  { channelNumber :: Int,
    channelName :: String,
    channelKind :: ChannelKind
  }

data ChannelKind
  = LocalChannel ScenarioQueue ScenarioQueue (MVar (Bool, Bool))
  | NetChannel [Node] [NetEndpoint] (MVar (Bool, Bool)) (IORef [(String, ScenarioChannel)])

-- | A value, a channel end in transit, or the mark that the sender ended.
data ScenarioItem = ScenarioValue Scalar | ScenarioEnd (ScenarioChannel, Int) | ScenarioGone

newScenarioChannel :: Int -> String -> IO ScenarioChannel
newScenarioChannel n name = ScenarioChannel n name <$> (LocalChannel <$> newScenarioQueue <*> newScenarioQueue <*> newMVar (False, False))

-- | A channel whose sides are ends on two nodes of the network.
newNetScenarioChannel ::
  MemoryNetwork ->
  IORef [(String, ScenarioChannel)] ->
  DataTable ->
  [(Bool, Descriptor)] ->
  Int ->
  String ->
  IO ScenarioChannel
newNetScenarioChannel network registry table steps n name = do
  let wire (sends, d) = (sends, if d == DescList [DescAtom "end"] then DescList [DescAtom "text"] else d)
  first <- newNode (insecureTransportForTests network (name ++ "-0"))
  second <- newNode (insecureTransportForTests network (name ++ "-1"))
  listener <- listenOn first name (map wire steps) table
  dialer <- dialTo second (nodeAddress first ++ "/" ++ name) [wire (not s, d) | (s, d) <- steps] table
  channel <- ScenarioChannel n name <$> (NetChannel [first, second] [listener, dialer] <$> newMVar (False, False) <*> pure registry)
  atomicModifyIORef' registry (\r -> ((name, channel) : r, ()))
  pure channel

closeScenarioChannel :: ScenarioChannel -> IO ()
closeScenarioChannel channel = case channelKind channel of
  NetChannel nodes _ _ _ -> mapM_ closeNode nodes
  _ -> pure ()

scenarioQueue :: ScenarioChannel -> Int -> ScenarioQueue
scenarioQueue channel side = case channelKind channel of
  LocalChannel first second _ -> if side == 0 then first else second
  _ -> error "a network channel has no queues"

sideEnded :: (Bool, Bool) -> Int -> Bool
sideEnded (a, b) side = if side == 0 then a else b

-- | Sends from side; a channel end sent to a process that has ended is
-- given up.
scenarioSend :: ScenarioChannel -> Int -> ScenarioItem -> IO ()
scenarioSend channel side item = case channelKind channel of
  LocalChannel _ _ ended -> do
    stranded <-
      modifyMVar
        ended
        ( \flags -> case item of
            ScenarioEnd end | sideEnded flags (1 - side) -> pure (flags, Just end)
            _ -> pushQueue (scenarioQueue channel side) item >> pure (flags, Nothing)
        )
    forM_ stranded (\(c, s) -> scenarioGone c s)
  NetChannel _ ends _ _ -> case item of
    ScenarioValue v -> endpointSend (ends !! side) v
    ScenarioEnd (c, s) -> endpointSend (ends !! side) (textScalar (channelName c ++ "#" ++ show s))
    ScenarioGone -> pure ()

-- | The next item for side, waiting up to the given microseconds (Nothing
-- when none arrives); once the other side has ended, ScenarioGone, again
-- and again.
scenarioReceive :: ScenarioChannel -> Int -> Int -> IO (Maybe ScenarioItem)
scenarioReceive channel side micros = case channelKind channel of
  LocalChannel {} -> do
    let queue = scenarioQueue channel (1 - side)
    got <- popQueue queue micros
    case got of
      Just ScenarioGone -> pushQueue queue ScenarioGone >> pure (Just ScenarioGone)
      other -> pure other
  NetChannel _ ends _ registry -> do
    got <- try (endpointReceiveValue (ends !! side) (Just micros))
    case got of
      Left e
        | Just PeerFailed <- fromException e -> pure (Just ScenarioGone)
        | otherwise -> pure Nothing
      Right value@(SSequence _ cps) -> do
        let text = map chr cps
            (sideRev, rest) = break (== '#') (reverse text)
            owner = reverse (drop 1 rest)
        known <- lookup owner <$> readIORef registry
        pure
          ( Just
              ( case known of
                  Just c | not (null rest), all isDigit sideRev, not (null sideRev) -> ScenarioEnd (c, read (reverse sideRev))
                  _ -> ScenarioValue value
              )
          )
      Right value -> pure (Just (ScenarioValue value))

-- | side's process has ended: the other side's receives that find nothing
-- more fail instead of waiting, and channel ends on their way to side are
-- given up too.
scenarioGone :: ScenarioChannel -> Int -> IO ()
scenarioGone channel side = case channelKind channel of
  LocalChannel _ _ ended -> do
    stranded <-
      modifyMVar
        ended
        ( \flags ->
            if sideEnded flags side
              then pure (flags, [])
              else do
                pushQueue (scenarioQueue channel side) ScenarioGone
                let drain acc = do
                      item <- tryPopQueue (scenarioQueue channel (1 - side))
                      case item of
                        Nothing -> pure acc
                        Just (ScenarioEnd end) -> drain (end : acc)
                        Just ScenarioGone -> pushQueue (scenarioQueue channel (1 - side)) ScenarioGone >> pure acc
                        Just _ -> drain acc
                found <- drain []
                pure (if side == 0 then (True, snd flags) else (fst flags, True), reverse found)
        )
    mapM_ (\(c, s) -> scenarioGone c s) stranded
  NetChannel _ ends ended _ -> do
    first <-
      modifyMVar
        ended
        ( \flags ->
            pure
              ( if sideEnded flags side
                  then (flags, False)
                  else (if side == 0 then (True, snd flags) else (fst flags, True), True)
              )
        )
    if first then endpointAbandon (ends !! side) else pure ()

-- | A scenario's mailbox: any process sends, one receives. expected is how
-- many sends the scenario makes; a process that ends gives up the sends it
-- did not make, and a receive with nothing left to come is ScenarioGone
-- instead of waiting. Over a network, messages go from a sender node to the
-- receiver's node, each send waiting until it is delivered; the senders'
-- clocks travel beside the network, in send order.
data ScenarioMailbox = ScenarioMailbox
  { boxExpected :: Int,
    -- (received, abandoned)
    boxCounts :: MVar (Int, Int),
    boxItems :: MVar [(ScenarioItem, VectorClock)],
    boxSignal :: MVar (),
    boxNet :: Maybe ([Node], Mailbox Scalar, RemoteMailbox, IORef [(String, ScenarioChannel)])
  }

newScenarioMailbox :: Int -> IO ScenarioMailbox
newScenarioMailbox expected = ScenarioMailbox expected <$> newMVar (0, 0) <*> newMVar [] <*> newEmptyMVar <*> pure Nothing

newNetScenarioMailbox :: MemoryNetwork -> IORef [(String, ScenarioChannel)] -> DataTable -> Descriptor -> String -> Int -> IO ScenarioMailbox
newNetScenarioMailbox network registry table d0 name expected = do
  let d = if d0 == DescList [DescAtom "end"] then DescList [DescAtom "text"] else d0
  owner <- newNode (insecureTransportForTests network (name ++ "-owner"))
  senders <- newNode (insecureTransportForTests network (name ++ "-senders"))
  inbox <- nodeMailbox owner name table d
  let remote = remoteMailboxWithin senders (nodeAddress owner ++ "/" ++ name) table d 5
  box <- newScenarioMailbox expected
  pure box {boxNet = Just ([owner, senders], inbox, remote, registry)}

closeScenarioMailbox :: ScenarioMailbox -> IO ()
closeScenarioMailbox box = forM_ (boxNet box) (\(nodes, _, _, _) -> mapM_ closeNode nodes)

mailboxSend :: ScenarioMailbox -> ScenarioItem -> VectorClock -> IO ()
mailboxSend box item clock = case boxNet box of
  Nothing -> do
    modifyMVar (boxItems box) (\items -> pure (items ++ [(item, clock)], ()))
    () <$ tryPutMVar (boxSignal box) ()
  Just (_, _, remote, _) -> do
    modifyMVar (boxItems box) (\items -> pure (items ++ [(ScenarioGone, clock)], ()))
    sendRemote
      remote
      ( case item of
          ScenarioEnd (c, s) -> textScalar (channelName c ++ "#" ++ show s)
          ScenarioValue v -> v
          ScenarioGone -> textScalar ""
      )
    () <$ tryPutMVar (boxSignal box) ()

mailboxGiveUp :: ScenarioMailbox -> Int -> IO ()
mailboxGiveUp box count = do
  modifyMVar (boxCounts box) (\(r, a) -> pure ((r, a + count), ()))
  () <$ tryPutMVar (boxSignal box) ()

-- | The next message with its sender's clock, or ScenarioGone; Nothing after
-- the given microseconds.
mailboxReceive :: ScenarioMailbox -> Int -> IO (Maybe (ScenarioItem, VectorClock))
mailboxReceive box micros = do
  start <- getMonotonicTimeNSec
  let deadline = start + fromIntegral micros * 1000
      loop = do
        (received, abandoned) <- readMVar (boxCounts box)
        items <- readMVar (boxItems box)
        case boxNet box of
          Nothing -> case items of
            first : _ -> do
              modifyMVar (boxItems box) (\is -> pure (drop 1 is, ()))
              modifyMVar (boxCounts box) (\(r, a) -> pure ((r + 1, a), ()))
              pure (Just first)
            []
              | received + abandoned >= boxExpected box -> pure (Just (ScenarioGone, []))
              | otherwise -> wait
          Just (_, inbox, _, registry)
            | received + abandoned >= boxExpected box && null items -> pure (Just (ScenarioGone, []))
            | otherwise -> do
                got <- receiveMailboxWithin 20000 inbox
                case got of
                  Nothing -> again
                  Just value -> do
                    modifyMVar (boxCounts box) (\(r, a) -> pure ((r + 1, a), ()))
                    clock <-
                      modifyMVar
                        (boxItems box)
                        ( \is ->
                            pure
                              ( case is of
                                  (_, c) : rest -> (rest, c)
                                  [] -> ([], [])
                              )
                        )
                    item <- case value of
                      SSequence _ cps -> do
                        let text = map chr cps
                            (sideRev, rest) = break (== '#') (reverse text)
                            owner = reverse (drop 1 rest)
                        known <- lookup owner <$> readIORef registry
                        pure
                          ( case known of
                              Just c | not (null rest), all isDigit sideRev, not (null sideRev) -> ScenarioEnd (c, read (reverse sideRev))
                              _ -> ScenarioValue value
                          )
                      _ -> pure (ScenarioValue value)
                    pure (Just (item, clock))
      wait = do
        now <- getMonotonicTimeNSec
        if now >= deadline
          then pure Nothing
          else do
            _ <- timeout (max 1 (min 20000 (fromIntegral ((deadline - now) `div` 1000)))) (takeMVar (boxSignal box))
            loop
      again = do
        now <- getMonotonicTimeNSec
        if now >= deadline then pure Nothing else loop
  loop

-- | How many times these acts (not nested pars) send to name.
scenarioSends :: [Descriptor] -> String -> Int
scenarioSends acts name = length [() | DescList [DescAtom "send", c, _] <- acts, descriptorName c == name]

-- | How many sends to name the whole program makes.
allSends :: [Descriptor] -> String -> Int
allSends acts name = sum (map one acts)
  where
    one act = case act of
      DescList [DescAtom "send", c, _] | descriptorName c == name -> 1
      DescList (DescAtom "par" : branches) -> sum [allSends (branchActs b) name | b <- branches]
      _ -> 0

-- | The names an act list sends, receives or sends away, with nested pars.
actsChannels :: [Descriptor] -> [String]
actsChannels = concatMap names
  where
    names act = case act of
      DescList [DescAtom "send", c, operand] ->
        descriptorName c : case operand of
          DescList [DescAtom "var", x] -> [descriptorName x]
          _ -> []
      DescList (DescAtom "receive" : c : _) -> [descriptorName c]
      DescList [DescAtom "receiveor", c, _, DescList (_ : handler)] -> descriptorName c : actsChannels handler
      DescList (DescAtom "par" : branches) -> concat [actsChannels (branchActs b) | b <- branches]
      _ -> []

-- | A par branch's acts (numbered branches carry their number first).
branchActs :: Descriptor -> [Descriptor]
branchActs form = case form of
  DescList (_ : DescInteger _ : acts) -> acts
  DescList (_ : acts) -> acts
  _ -> []

-- | Numbers every par branch, outermost and first first (not inside or
-- else), as (process n acts...); and how many acts each has.
numberBranches :: [Descriptor] -> ([Descriptor], [Int])
numberBranches body = let (acts, (_, lengths)) = goActs body (0, []) in (acts, reverse lengths)
  where
    goActs [] st = ([], st)
    goActs (act : rest) st =
      let (act', st') = goAct act st
          (rest', st'') = goActs rest st'
       in (act' : rest', st'')
    goAct (DescList (DescAtom "par" : branches)) st =
      let step (acc, s) (DescList (h : acts)) =
            let (n, ls) = s
                (acts', s') = goActs acts (n + 1, length acts : ls)
             in (acc ++ [DescList (h : DescInteger (toInteger n) : acts')], s')
          step (acc, s) other = (acc ++ [other], s)
          (branches', st') = foldl step ([], st) branches
       in (DescList (DescAtom "par" : branches'), st')
    goAct other st = (other, st)

scenarioConstant :: Descriptor -> Scalar
scenarioConstant form = case form of
  DescList [DescAtom "int", DescInteger n] -> SInteger "Integer" n
  DescList [DescAtom "text", t] -> textScalar (descriptorName t)
  DescList [DescAtom "bool", b] -> SBool (descriptorName b == "true")
  DescList [_, t] -> SData (descriptorName t) []
  _ -> error ("invalid scenario constant " ++ show form)

-- | A call in a scenario's history: command, arguments, result, called,
-- returned, its process, and the process's vector clock at the call and at
-- the return.
type ScenarioCall = (ModelCommand, [Scalar], Scalar, Int, Int, String, VectorClock, VectorClock)

-- | Each process's count of its events, as far as this process knows.
type VectorClock = [(String, Int)]

tickClock :: String -> VectorClock -> VectorClock
tickClock me clock = (me, maybe 1 (+ 1) (lookup me clock)) : filter ((/= me) . fst) clock

mergeClock :: VectorClock -> VectorClock -> VectorClock
mergeClock a b = [(p, max (maybe 0 id (lookup p a)) (maybe 0 id (lookup p b))) | p <- nub (map fst a ++ map fst b)]

-- | The scenario's title and its failure on one schedule, if any.
runScenario :: Model -> String -> Word64 -> IO (String, Maybe String)
runScenario model spec shake = runScenarioWith False False model spec shake

-- | runScenario, with crash: one process of a par crashes before a random act.
-- With network, each channel's two sides are ends on two nodes of a
-- faulty in-memory network (when the spec gives the channels' types).
runScenarioWith :: Bool -> Bool -> Model -> String -> Word64 -> IO (String, Maybe String)
runScenarioWith crash network model spec shake = do
  let forms = readDescriptor spec
      title = case forms of
        DescList (_ : t : _) : _ -> descriptorName t
        _ -> error "invalid scenario spec"
      names = concat (take 1 [map descriptorName rest | DescList (DescAtom "channels" : rest) <- forms])
      (body, lengths) = numberBranches (concat (take 1 [rest | DescList (DescAtom "process" : rest) <- forms]))
      plan = modelPlan model
      commandNamed n = case find ((== n) . mcName) (planCommands plan) of
        Just command -> command
        Nothing -> error ("unknown command " ++ n)
  victim <-
    if crash && not (null lengths)
      then do
        chooser <- newIORef (shake `xor` 0xC3A5C85C97CB3127)
        branch <- drawIO chooser (drawBelow (toInteger (length lengths)))
        at <- drawIO chooser (drawBelow (toInteger (lengths !! fromInteger branch) + 1))
        pure (Just (fromInteger branch :: Int, fromInteger at :: Int))
      else pure Nothing
  let wire = concat (take 1 [rest | DescList (DescAtom "wire" : rest) <- forms])
      wireTable = [(descriptorName n, f) | f@(DescList (DescAtom "data" : n : _)) <- wire]
      wireSteps =
        [ (descriptorName c, [(descriptorName k == "send", d) | DescList [k, d] <- steps])
        | DescList (DescAtom "channel" : c : steps) <- wire
        ]
  let boxNames = concat (take 1 [map descriptorName rest | DescList (DescAtom "mailboxes" : rest) <- forms])
      wireBoxes = [(descriptorName m, d) | DescList [DescAtom "mailbox", m, d] <- wire]
  (channels, mailboxes) <-
    if network && not (null [() | DescList (DescAtom "wire" : _) <- forms])
      then do
        -- Loss, duplication and delay (which reorders); the channels'
        -- numbered, acknowledged frames must hide them all.
        net <- newMemoryNetwork (shake `xor` 0x7F4A7C159E3779B9) 0.1 0.1 0.002
        registry <- newIORef []
        cs <- forM (zip [0 ..] names) $ \(i, n) ->
          (,) n <$> newNetScenarioChannel net registry wireTable (maybe [] id (lookup n wireSteps)) i n
        bs <- forM boxNames $ \m ->
          (,) m <$> case lookup m wireBoxes of
            Just d -> newNetScenarioMailbox net registry wireTable d m (allSends body m)
            Nothing -> newScenarioMailbox (allSends body m)
        pure (cs, bs)
      else do
        cs <- forM (zip [0 ..] names) $ \(i, n) -> (,) n <$> newScenarioChannel i n
        bs <- forM boxNames $ \m -> (,) m <$> newScenarioMailbox (allSends body m)
        pure (cs, bs)
  symbols <- newSymbolContext
  let startArgs = map (minimalValue (planTable plan)) (planStartArguments plan)
  outcome <- try $ do
    state <- callOrRaise (planStartRun plan) symbols startArgs
    expected <- callOrRaise (planStartModel plan) symbols startArgs
    clock <- newIORef (0 :: Int)
    history <- newIORef ([] :: [ScenarioCall])
    stamps <- newIORef ([] :: [((Int, Int), [VectorClock])])
    failures <- newIORef ([] :: [String])
    let tick = atomicModifyIORef' clock (\c -> (c + 1, c + 1))
        failWith message = atomicModifyIORef' failures (\fs -> (fs ++ [message], ())) >> pure False
        bind name value pairs = (name, value) : filter ((/= name) . fst) pairs
        valueOf env operand = case operand of
          DescList [DescAtom "var", x] -> case lookup (descriptorName x) env of
            Just value -> value
            Nothing -> error ("unbound scenario variable " ++ descriptorName x)
          _ -> scenarioConstant operand
        endOf ends c = case lookup (descriptorName c) ends of
          Just end -> end
          Nothing -> error ("no end of channel " ++ descriptorName c)
        -- True when the process finished, False when it failed; either way
        -- the ends it still holds are given up.
        -- Vector clocks: each value sent carries its sender's clock (kept
        -- here, in order per channel direction), so calls can be ordered by
        -- what happened before what.
        stamp channel side clock =
          atomicModifyIORef'
            stamps
            ( \st ->
                let key = (channelNumber channel, side) in ((key, maybe [] id (lookup key st) ++ [clock]) : filter ((/= key) . fst) st, ())
            )
        unstamp channel side clockRef me = do
          sent <-
            atomicModifyIORef'
              stamps
              ( \st ->
                  let key = (channelNumber channel, 1 - side)
                   in case lookup key st of
                        Just (c : rest) -> ((key, rest) : filter ((/= key) . fst) st, c)
                        _ -> (st, [])
              )
          modifyIORef' clockRef (tickClock me . mergeClock sent)
        process acts env0 ends0 source identity clockRef = do
          held <- newIORef ends0
          sentRef <- newIORef ([] :: [(String, Int)])
          let me = maybe "root" show identity
              -- Sends this process will never make.
              giveUp = forM_ mailboxes $ \(m, box) -> do
                made <- maybe 0 id . lookup m <$> readIORef sentRef
                let missing = scenarioSends acts m - made
                if missing > 0 then mailboxGiveUp box missing else pure ()
          done <-
            ( steps acts env0 ends0 source identity held clockRef me sentRef
                `catch` \(e :: SomeException) -> failWith ("raised error: " ++ exceptionText e)
            )
              `finally` (readIORef held >>= mapM_ (\(_, (c, s)) -> scenarioGone c s))
              `finally` giveUp
          pure done
        steps acts env0 ends0 source identity held clockRef me sentRef = do
          own <- newSymbolContext
          let crashesAt index = case (victim, identity) of
                (Just v, Just i) -> v == (i, index)
                _ -> False
              go index [] _ ends = writeIORef held ends >> pure (not (crashesAt index))
              go index (act : rest) env ends = do
                writeIORef held ends
                failed <- not . null <$> readIORef failures
                if failed || crashesAt index
                  then pure False
                  else case act of
                    DescList (DescAtom "call" : nameForm : bound : operands) -> do
                      let command = commandNamed (descriptorName nameForm)
                          -- An integer constant takes the argument's own type.
                          typed d value = case (d, value) of
                            (DescList (DescAtom "int" : t : _), SInteger _ n) -> SInteger (descriptorName t) n
                            _ -> value
                          args = zipWith typed (mcArguments command ++ repeat DescNone) (map (valueOf env) operands)
                          position = mcState command
                          full = take position args ++ [state] ++ drop position args
                      perturb source
                      modifyIORef' clockRef (tickClock me)
                      atCall <- readIORef clockRef
                      called <- tick
                      -- The result is forced in full here, so the effect (or its
                      -- error) happens between the call and return stamps.
                      let run symbols' args' = case mcRun command symbols' args' of
                            Right value -> forceScalar value `seq` Right value
                            failure -> failure
                      out <- callModel run own full
                      case out of
                        Left message -> failWith (mcName command ++ " raised error: " ++ message)
                        Right result -> do
                          returned <- tick
                          modifyIORef' clockRef (tickClock me)
                          atReturn <- readIORef clockRef
                          atomicModifyIORef' history (\h -> (h ++ [(command, args, result, called, returned, me, atCall, atReturn)], ()))
                          let env' = case bound of
                                DescNone -> env
                                DescAtom "_" -> env
                                _ -> bind (descriptorName bound) result env
                          go (index + 1) rest env' ends
                    DescList [DescAtom "send", c, operand] | Just box <- lookup (descriptorName c) mailboxes -> do
                      let (item, ends') = case operand of
                            DescList [DescAtom "var", x]
                              | Just end <- lookup (descriptorName x) ends ->
                                  (ScenarioEnd end, filter ((/= descriptorName x) . fst) ends)
                            _ -> (ScenarioValue (valueOf env operand), ends)
                      perturb source
                      writeIORef held ends'
                      modifyIORef' clockRef (tickClock me)
                      sentClock <- readIORef clockRef
                      outcome <- try (mailboxSend box item sentClock)
                      case outcome of
                        Left (e :: SomeException) -> failWith ("a send to mailbox " ++ descriptorName c ++ " failed: " ++ exceptionText e)
                        Right () -> do
                          modifyIORef'
                            sentRef
                            ( \counts ->
                                (descriptorName c, maybe 1 (+ 1) (lookup (descriptorName c) counts))
                                  : filter ((/= descriptorName c) . fst) counts
                            )
                          go (index + 1) rest env ends'
                    DescList (DescAtom kind : c : x : handler)
                      | kind == "receive" || kind == "receiveor",
                        Just box <- lookup (descriptorName c) mailboxes -> do
                          got <- mailboxReceive box 5000000
                          case got of
                            Nothing ->
                              failWith
                                ( "a receive on mailbox "
                                    ++ descriptorName c
                                    ++ " waited too long: the processes are blocked"
                                )
                            Just (ScenarioGone, _) -> case handler of
                              [DescList (_ : handlerActs)]
                                | kind == "receiveor" ->
                                    steps handlerActs env ends source Nothing held clockRef me sentRef
                              _ -> pure False
                            Just (item, carried) -> do
                              modifyIORef' clockRef (tickClock me . mergeClock carried)
                              case item of
                                ScenarioEnd end -> go (index + 1) rest env (bind (descriptorName x) end ends)
                                ScenarioValue value -> go (index + 1) rest (bind (descriptorName x) value env) ends
                    DescList [DescAtom "send", c, operand] -> do
                      let (channel, side) = endOf ends c
                          (item, ends') = case operand of
                            DescList [DescAtom "var", x]
                              | Just end <- lookup (descriptorName x) ends ->
                                  (ScenarioEnd end, filter ((/= descriptorName x) . fst) ends)
                            _ -> (ScenarioValue (valueOf env operand), ends)
                      perturb source
                      writeIORef held ends'
                      modifyIORef' clockRef (tickClock me)
                      readIORef clockRef >>= stamp channel side
                      scenarioSend channel side item
                      go (index + 1) rest env ends'
                    DescList (DescAtom kind : c : x : handler) | kind == "receive" || kind == "receiveor" -> do
                      let (channel, side) = endOf ends c
                      got <- scenarioReceive channel side 5000000
                      case got of
                        Nothing ->
                          failWith
                            ( "a receive on "
                                ++ descriptorName c
                                ++ " waited too long: the processes are blocked"
                            )
                        -- The other process ended: or else runs instead of the
                        -- rest; without it, this process fails too.
                        Just ScenarioGone ->
                          case handler of
                            [DescList (_ : handlerActs)] | kind == "receiveor" -> do
                              let ends' = filter ((/= descriptorName c) . fst) ends
                              writeIORef held ends'
                              steps handlerActs env ends' source Nothing held clockRef me sentRef
                            _ -> pure False
                        Just (ScenarioEnd end) -> do
                          unstamp channel side clockRef me
                          go (index + 1) rest env (bind (descriptorName x) end ends)
                        Just (ScenarioValue value) -> do
                          unstamp channel side clockRef me
                          go (index + 1) rest (bind (descriptorName x) value env) ends
                    DescList (DescAtom "par" : branchForms) -> do
                      let branches =
                            [ case form of
                                DescList (_ : DescInteger n : acts) -> (Just (fromInteger n), acts)
                                _ -> (Nothing, branchActs form)
                            | form <- branchForms
                            ]
                          addUser owned (name, i) = case lookup name owned of
                            Nothing -> owned ++ [(name, [i])]
                            Just users
                              | i `elem` users -> owned
                              | otherwise -> [(n, if n == name then us ++ [i] else us) | (n, us) <- owned]
                          owned = foldl addUser [] [(name, i) | (i, (_, b)) <- zip [0 :: Int ..] branches, name <- actsChannels b]
                          mine i =
                            [ (name, end)
                            | (name, users) <- owned,
                              i `elem` users,
                              end <- case lookup name ends of
                                Just held' -> [held']
                                Nothing -> case lookup name channels of
                                  Just channel -> [(channel, length (takeWhile (/= i) users))]
                                  Nothing -> []
                            ]
                          -- Ends handed to the branches are theirs now.
                          ends' = filter ((`notElem` map fst owned) . fst) ends
                      writeIORef held ends'
                      parent <- readIORef clockRef
                      clocks <- mapM (const (newIORef parent)) branches
                      dones <- forM (zip3 [0 :: Int ..] branches clocks) $ \(i, (n, b), branchClock) -> do
                        finished <- newEmptyMVar
                        branchSource <- newIORef (shake `xor` (fromIntegral (i + 1) * 0x9E3779B97F4A7C15))
                        _ <-
                          forkIO
                            ( do
                                ok <- process b env (mine i) branchSource n branchClock `catch` \(_ :: SomeException) -> pure False
                                putMVar finished ok
                            )
                        pure finished
                      results <- mapM takeMVar dones
                      children <- mapM readIORef clocks
                      writeIORef clockRef (tickClock me (foldr mergeClock parent children))
                      -- A failed branch fails the process that ran the par.
                      if and results then go (index + 1) rest env ends' else pure False
                    DescList [DescAtom "expect", x, c] -> do
                      let name = descriptorName x
                          wanted = scenarioConstant c
                          actual = lookup name env
                      if maybe True (\a -> compareValues a wanted /= Right EQ) actual
                        then
                          failWith
                            ( "expect "
                                ++ name
                                ++ " = "
                                ++ renderValue wanted
                                ++ " failed: "
                                ++ name
                                ++ " is "
                                ++ maybe "None" renderValue actual
                            )
                        else go (index + 1) rest env ends
                    _ -> error ("unknown scenario act " ++ show act)
          go (0 :: Int) acts env0 ends0
    root <- newIORef shake
    rootClock <- newIORef []
    finished <-
      process body [] [] root Nothing rootClock
        `finally` mapM_ (closeScenarioChannel . snd) channels
        `finally` mapM_ (closeScenarioMailbox . snd) mailboxes
    found <- readIORef failures
    case found of
      failure : _ -> pure (Just (failure ++ (if victim /= Nothing then " (with a process crashed)" else "")))
      [] | not finished && victim == Nothing -> pure (Just "a process failed")
      [] -> do
        final <- case planAbstract plan of
          Nothing -> pure Nothing
          Just abstract -> Just <$> callOrRaise abstract symbols [state]
        calls <- readIORef history
        linearizes <- linearizesHistory plan symbols calls expected final state
        let calledAt (_, _, _, c, _, _, _, _) = c
            observed =
              intercalate
                "; "
                [ mcName command ++ "(" ++ intercalate ", " (map renderValue args) ++ ") returned " ++ renderValue result
                | (command, args, result, _, _, _, _, _) <- sortBy (\a b -> compare (calledAt a) (calledAt b)) calls
                ]
        pure
          ( if linearizes
              then Nothing
              else Just ("the calls are not " ++ consistentWord (planConsistency plan) ++ " with the model (" ++ observed ++ ")")
          )
  pure
    ( title,
      case outcome of
        Right failure -> failure
        Left e ->
          Just
            ( "raised error: " ++ case fromException e of
                Just (ModelRaised message) -> message
                _ -> exceptionText e
            )
    )

-- | Whether call a returned before call b began, as far as messages tell:
-- a's return clock is at or below b's call clock everywhere.
happenedBefore :: ScenarioCall -> ScenarioCall -> Bool
happenedBefore (_, _, _, _, _, _, _, returnedA) (_, _, _, _, _, _, calledB, _) =
  and [maybe 0 id (lookup p calledB) >= n | (p, n) <- returnedA]

-- | A Wing-Gong search over the scenario's calls, memoized on the calls done
-- and the state. Linearizable: next, a call no pending call returned before
-- (real time). Sequential: next, a call every call that happened before it
-- (its process's order, and messages) is done. Causal: each process's
-- results from an order of what happened before them. Eventual: no
-- results, only the final state.
linearizesHistory :: ModelPlan -> SymbolContext -> [ScenarioCall] -> Scalar -> Maybe Scalar -> Scalar -> IO Bool
linearizesHistory plan symbols calls expected final state = case mode of
  "causal" ->
    allM
      ( \process -> do
          let own = [i | (i, c) <- indexed, processOf c == process]
              seenBy = nub (sort (own ++ [j | (j, cj) <- indexed, i <- own, j /= i, happenedBefore cj (calls !! i)]))
          search seenBy own False
      )
      (nub (map processOf calls))
  "eventual" -> search everything [] True
  _ -> search everything everything True
  where
    mode = planConsistency plan
    indexed = zip [0 :: Int ..] calls
    everything = map fst indexed
    processOf (_, _, _, _, _, p, _, _) = p
    before j i
      | mode == "linearizable" =
          let (_, _, _, _, returned, _, _, _) = calls !! j
              (_, _, _, called, _, _, _, _) = calls !! i
           in returned < called
      | otherwise = happenedBefore (calls !! j) (calls !! i)
    search members checked judgeFinal = do
      seen <- newIORef ([] :: [(Integer, String)])
      let complete = foldl setBit (0 :: Integer) members
          visit done modelState = do
            let key = (done, renderValue modelState)
            keys <- readIORef seen
            if key `elem` keys
              then pure False
              else do
                writeIORef seen (key : keys)
                if done == complete
                  then (if judgeFinal then finish modelState else pure True)
                  else anyM (next done modelState) members
          next done modelState i
            | testBit done i = pure False
            | or [not (testBit done j) && before j i | j <- members, j /= i] = pure False
            | otherwise = do
                let (command, args, result, _, _, _, _, _) = calls !! i
                stepped <- try (stepModel command symbols args modelState)
                case stepped of
                  Left (_ :: ModelStop) -> pure False
                  Right (after, wanted)
                    | i `elem` checked && not (mcUnit command) && compareValues result wanted /= Right EQ -> pure False
                    | otherwise -> visit (setBit done i) after
      visit 0 expected
    finish modelState
      | maybe False (\actual -> compareValues actual modelState /= Right EQ) final = pure False
      | otherwise =
          allM
            ( \(kind, invariant) -> do
                holds <- callModel invariant symbols [if kind == "model" then modelState else state]
                pure (case holds of Right (SBool True) -> True; _ -> False)
            )
            (planInvariants plan)

-- | Runs a scenario on 30 schedules, seeded from LAWSPEC_SEED or 0: Nothing,
-- or the first failure.
checkScenario :: Model -> String -> IO (Maybe String)
checkScenario model spec = do
  seed <- maybe 0 (fromInteger . read) <$> lookupEnv "LAWSPEC_SEED"
  source <- newIORef (seed `xor` 0x2545F4914F6CDD1D)
  let loop :: Int -> IO (Maybe String)
      loop run
        | run >= 30 = pure Nothing
        | otherwise = do
            shake <- drawIO source (Draw splitMix64)
            -- Every third run crashes one process of a par at a random
            -- point, and every third other one sends each channel over a
            -- faulty network.
            (title, failure) <- runScenarioWith (run `mod` 3 == 2) (run `mod` 3 == 1) model spec shake
            case failure of
              Just message -> pure (Just ("scenario " ++ title ++ " fails: " ++ message))
              Nothing -> loop (run + 1)
  loop 0

-- Actors. An actor owns a state and handles one message at a time, in the
-- order they arrive. It is not a thread: a message sent to an idle actor
-- forks a short-lived worker that drains its mailbox and then stops, so an
-- idle actor costs only its state and queue. A handler that throws crashes
-- the actor: the caller gets ActorCrashed, and a supervised actor restarts
-- in place (keeping its address and the messages waiting for it) while any
-- other stops.

-- | A message sent to an actor (or mailbox) that has stopped.
data ActorStopped = ActorStopped deriving (Show)

instance Exception ActorStopped

-- | A handler failed, so the actor crashed; the cause is what it threw.
newtype ActorCrashed = ActorCrashed SomeException deriving (Show)

instance Exception ActorCrashed

-- | Why an actor or supervisor exited, as its monitors hear it.
data Exit = Crashed String | Stopped deriving (Eq, Show)

-- | What a message does to the actor: the next state, or a crash with its
-- cause and the crash it started from (so a crash crosses each link once).
data Outcome s = Next s | Crash String Integer

-- | A queued message, and how to refuse it once the actor has stopped.
data Message s = Message (s -> IO (Outcome s)) (IO ())

data Actor s = Actor
  { actorRef :: IORef s,
    actorBox :: MVar (ActorBox s),
    actorRestartWith :: Maybe (s -> IO s),
    actorSupervisor :: IORef (Maybe Supervisor),
    actorMonitors :: IORef [Exit -> IO ()],
    actorLinks :: IORef [String -> Integer -> IO ()],
    actorSeen :: IORef [Integer],
    actorKey :: Unique
  }

-- | Queued messages (front, then back reversed), whether a worker is
-- draining them, and whether the actor has stopped.
data ActorBox s = ActorBox [Message s] [Message s] Bool Bool

crashCounter :: IORef Integer
crashCounter = unsafePerformIO (newIORef 0)
{-# NOINLINE crashCounter #-}

nextCrash :: IO Integer
nextCrash = atomicModifyIORef' crashCounter (\n -> (n + 1, n + 1))

-- | An actor owning the given state; a crash stops it.
newActor :: s -> IO (Actor s)
newActor = newActorWith Nothing

-- | An actor whose state after a crash is restart (last state), so a
-- supervisor can restart it.
newRestartableActor :: (s -> IO s) -> s -> IO (Actor s)
newRestartableActor restart = newActorWith (Just restart)

newActorWith :: Maybe (s -> IO s) -> s -> IO (Actor s)
newActorWith restart state =
  Actor
    <$> newIORef state
    <*> newMVar (ActorBox [] [] False False)
    <*> pure restart
    <*> newIORef Nothing
    <*> newIORef []
    <*> newIORef []
    <*> newIORef []
    <*> newUnique

postActor :: Actor s -> Message s -> IO ()
postActor actor message = do
  start <-
    modifyMVar
      (actorBox actor)
      ( \(ActorBox front back draining stopped) ->
          if stopped
            then throwIO ActorStopped
            else pure (ActorBox front (message : back) True stopped, not draining)
      )
  if start then () <$ forkIO (drainActor actor) else pure ()

-- | Posts a message, ignoring an actor that has stopped.
postQuietly :: Actor s -> Message s -> IO ()
postQuietly actor message = postActor actor message `catch` \ActorStopped -> pure ()

drainActor :: Actor s -> IO ()
drainActor actor = loop
  where
    loop = do
      next <-
        modifyMVar
          (actorBox actor)
          ( \(ActorBox front back _ stopped) ->
              pure
                ( case front of
                    m : rest -> (ActorBox rest back True stopped, Just m)
                    [] -> case reverse back of
                      m : rest -> (ActorBox rest [] True stopped, Just m)
                      [] -> (ActorBox [] [] False stopped, Nothing)
                )
          )
      case next of
        Nothing -> pure ()
        Just (Message run _) -> do
          outcome <- readIORef (actorRef actor) >>= run
          case outcome of
            Next state -> writeIORef (actorRef actor) state
            Crash cause origin -> actorCrashed actor cause origin
          loop

-- | On the actor's turn: restart or stop, then tell monitors and links.
actorCrashed :: Actor s -> String -> Integer -> IO ()
actorCrashed actor cause origin = do
  modifyIORef' (actorSeen actor) (origin :)
  supervisor <- readIORef (actorSupervisor actor)
  restarted <- case (supervisor, actorRestartWith actor) of
    (Just s, Just _) -> supervisorChildCrashed s (actorChild actor) cause
    _ -> pure False
  if restarted then pure () else haltActor actor
  readIORef (actorMonitors actor) >>= mapM_ ($ Crashed cause)
  readIORef (actorLinks actor) >>= mapM_ (\crash -> crash cause origin)

-- | On the actor's turn: the restarted state from the last one; a restart
-- that throws stops the actor.
restartNow :: Actor s -> IO ()
restartNow actor = case actorRestartWith actor of
  Nothing -> haltActor actor
  Just restart -> do
    outcome <- try (readIORef (actorRef actor) >>= restart >>= evaluate)
    case outcome of
      Right state -> writeIORef (actorRef actor) state
      Left (_ :: SomeException) -> haltActor actor

-- | A restart a supervisor asks of a sibling, in mailbox order.
restartLater :: Actor s -> IO ()
restartLater actor = case actorRestartWith actor of
  Nothing -> pure ()
  Just restart ->
    postQuietly
      actor
      ( Message
          ( \state -> do
              outcome <- try (restart state >>= evaluate)
              pure (either (\e -> Crash (exceptionText e) 0) Next outcome)
          )
          (pure ())
      )

-- | Stops the actor; messages still waiting fail with ActorStopped.
haltActor :: Actor s -> IO ()
haltActor actor = do
  waiting <-
    modifyMVar
      (actorBox actor)
      ( \(ActorBox front back draining _) ->
          pure (ActorBox [] [] draining True, front ++ reverse back)
      )
  mapM_ (\(Message _ refuse) -> refuse) waiting

-- | Runs handler state -> (reply, next state) in turn and returns the
-- reply. A handler that throws crashes the actor, and callActor throws
-- ActorCrashed.
callActor :: Actor s -> (s -> IO (r, s)) -> IO r
callActor actor handler = do
  reply <- newEmptyMVar
  postActor
    actor
    ( Message
        ( \state -> do
            outcome <- try (handler state >>= \(r, next) -> next `seq` pure (r, next))
            case outcome of
              Left e -> do
                origin <- nextCrash
                putMVar reply (Left (toException (ActorCrashed e)))
                pure (Crash (exceptionText e) origin)
              Right (r, next) -> putMVar reply (Right r) >> pure (Next next)
        )
        (putMVar reply (Left (toException ActorStopped)))
    )
  takeMVar reply >>= either throwIO pure

-- | Queues handler state -> (reply, next state) without waiting; a handler
-- that throws crashes the actor.
castActor :: Actor s -> (s -> IO (r, s)) -> IO ()
castActor actor handler =
  postActor
    actor
    ( Message
        ( \state -> do
            outcome <- try (handler state >>= \(r, next) -> next `seq` pure (r, next))
            case outcome of
              Left e -> Crash (exceptionText (e :: SomeException)) <$> nextCrash
              Right (_, next) -> pure (Next next)
        )
        (pure ())
    )

-- | Crashes the actor once the messages before this one are handled, as a
-- failing handler would: for testing supervision.
crashActor :: Actor s -> String -> IO ()
crashActor actor cause = do
  origin <- nextCrash
  reply <- newEmptyMVar
  postActor
    actor
    ( Message
        (\_ -> putMVar reply (Right ()) >> pure (Crash cause origin))
        (putMVar reply (Left (toException ActorStopped)))
    )
  takeMVar reply >>= either throwIO pure

-- | Replaces the state by restart (last state) between messages, as a
-- supervised restart does (crash injection in model runs).
restartActor :: Actor s -> (s -> IO s) -> IO ()
restartActor actor restart = callActor actor (\state -> (,) () <$> restart state)

-- | The state after every message sent before this call.
actorState :: Actor s -> IO s
actorState actor = callActor actor (\s -> pure (s, s))

-- | Calls notify with Crashed cause after each crash, and Stopped once the
-- actor stops.
monitorActor :: Actor s -> (Exit -> IO ()) -> IO ()
monitorActor actor notify = modifyIORef' (actorMonitors actor) (++ [notify])

-- | Links two actors: when either crashes, the other crashes too.
linkActors :: Actor a -> Actor b -> IO ()
linkActors = link

linkCrash :: Actor s -> String -> Integer -> IO ()
linkCrash actor cause origin = do
  seen <- readIORef (actorSeen actor)
  if origin `elem` seen
    then pure ()
    -- Checked again on the actor's turn: another link may have brought the
    -- same crash first.
    else
      postQuietly
        actor
        ( Message
            ( \state -> do
                again <- readIORef (actorSeen actor)
                pure (if origin `elem` again then Next state else Crash cause origin)
            )
            (pure ())
        )

-- | Refuses further messages; those already queued still run. A permanent
-- child of a supervisor restarts instead.
stopActor :: Actor s -> IO ()
stopActor actor = do
  supervisor <- readIORef (actorSupervisor actor)
  restarted <- maybe (pure False) (\s -> supervisorChildStopped s (actorChild actor)) supervisor
  if restarted
    then pure ()
    else do
      already <-
        modifyMVar
          (actorBox actor)
          ( \(ActorBox front back draining stopped) ->
              pure (ActorBox front back draining True, stopped)
          )
      if already then pure () else readIORef (actorMonitors actor) >>= mapM_ ($ Stopped)

-- Supervision.

data SupervisionStrategy = OneForOne | OneForAll | RestForOne deriving (Eq, Show)

data Lifetime = Permanent | Transient | Temporary deriving (Eq, Show)

-- | What a supervisor needs of a child, actor or supervisor.
data SupervisedChild = SupervisedChild
  { childKey :: Unique,
    childRestartNow :: IO (),
    childRestartLater :: IO (),
    childHalt :: IO (),
    childStop :: IO (),
    childAdopt :: Maybe Supervisor -> IO ()
  }

actorChild :: Actor s -> SupervisedChild
actorChild actor =
  SupervisedChild
    (actorKey actor)
    (restartNow actor)
    (restartLater actor)
    (haltActor actor)
    (stopActor actor)
    (writeIORef (actorSupervisor actor))

supervisorChild :: Supervisor -> SupervisedChild
supervisorChild s =
  SupervisedChild
    (supervisorKey s)
    (pure ())
    (supervisorRestartLater s)
    (stopSupervisor s)
    (stopSupervisor s)
    (writeIORef (supervisorParent s))

-- | Starts children (actors or supervisors) and restarts them after a
-- crash. OneForOne restarts the child that crashed, OneForAll every child,
-- RestForOne it and those added after it. A Permanent child restarts after
-- a crash or a stop, a Transient one only after a crash, a Temporary one
-- never. More restarts than allowed within the period is the supervisor's
-- own crash: its supervisor restarts all of its children, or, at the top,
-- every child stops.
--
-- Supervision follows OTP's strategies and restart types, so a supervision tree
-- means what an Erlang programmer expects on every target.
-- ref:DEC-actors-otp-supervision ref:erlang-otp-supervisors
data Supervisor = Supervisor
  { supervisorStrategy :: SupervisionStrategy,
    supervisorMaxRestarts :: Int,
    supervisorPeriodMicros :: Integer,
    supervisorLock :: MVar (),
    supervisorChildren :: IORef [(SupervisedChild, Lifetime)],
    supervisorRestarts :: IORef [Word64],
    supervisorParent :: IORef (Maybe Supervisor),
    supervisorStopped :: IORef Bool,
    supervisorMonitors :: IORef [Exit -> IO ()],
    supervisorKey :: Unique
  }

-- | A supervisor with a strategy, allowing at most so many restarts within
-- a period in microseconds.
newSupervisor :: SupervisionStrategy -> Int -> Integer -> IO Supervisor
newSupervisor strategy maxRestarts period =
  Supervisor strategy maxRestarts period
    <$> newMVar ()
    <*> newIORef []
    <*> newIORef []
    <*> newIORef Nothing
    <*> newIORef False
    <*> newIORef []
    <*> newUnique

-- | Adds a started child.
supervise :: Supervisor -> SupervisedChild -> Lifetime -> IO ()
supervise s child lifetime = withMVar' (supervisorLock s) $ do
  childAdopt child (Just s)
  modifyIORef' (supervisorChildren s) (++ [(child, lifetime)])

-- | Adds a started actor.
superviseActor :: Supervisor -> Actor a -> Lifetime -> IO ()
superviseActor s actor = supervise s (actorChild actor)

-- | Adds a started supervisor.
superviseSupervisor :: Supervisor -> Supervisor -> Lifetime -> IO ()
superviseSupervisor s child = supervise s (supervisorChild child)

withMVar' :: MVar () -> IO a -> IO a
withMVar' lock action = modifyMVar lock (\() -> (,) () <$> action)

allowRestart :: Supervisor -> IO Bool
allowRestart s = do
  now <- getMonotonicTimeNSec
  let window = fromInteger (supervisorPeriodMicros s * 1000)
  recent <- filter (\t -> now - t <= window) <$> readIORef (supervisorRestarts s)
  if length recent >= supervisorMaxRestarts s
    then writeIORef (supervisorRestarts s) recent >> pure False
    else writeIORef (supervisorRestarts s) (recent ++ [now]) >> pure True

-- | Under the lock: the children to restart for a child's crash, or
-- Nothing when the supervisor gives up.
restarting :: Supervisor -> Unique -> String -> IO (Maybe [SupervisedChild])
restarting s key cause = do
  allowed <- allowRestart s
  children <- readIORef (supervisorChildren s)
  if allowed
    then
      pure
        ( Just
            ( case supervisorStrategy s of
                OneForOne -> [c | (c, _) <- children, childKey c == key]
                OneForAll -> map fst children
                RestForOne -> map fst (dropWhile ((/= key) . childKey . fst) children)
            )
        )
    else do
      parent <- readIORef (supervisorParent s)
      escalated <- maybe (pure False) (\p -> supervisorChildFailed p (supervisorChild s) cause) parent
      if escalated
        then writeIORef (supervisorRestarts s) [] >> pure (Just (map fst children))
        else failSupervisor s key cause >> pure Nothing

-- | The child's entry, unless the supervisor stopped; a Temporary child is
-- dropped and gets nothing.
entryOf :: Supervisor -> Unique -> IO (Maybe Lifetime)
entryOf s key = do
  stopped <- readIORef (supervisorStopped s)
  children <- readIORef (supervisorChildren s)
  case lookup key [(childKey c, l) | (c, l) <- children] of
    Just lifetime | not stopped -> pure (Just lifetime)
    _ -> pure Nothing

dropChild :: Supervisor -> Unique -> IO ()
dropChild s key = modifyIORef' (supervisorChildren s) (filter ((/= key) . childKey . fst))

-- | On the child's turn: True when it restarts now.
supervisorChildCrashed :: Supervisor -> SupervisedChild -> String -> IO Bool
supervisorChildCrashed s child cause = do
  group <- withMVar' (supervisorLock s) $ do
    entry <- entryOf s (childKey child)
    case entry of
      Nothing -> pure Nothing
      Just Temporary -> dropChild s (childKey child) >> pure Nothing
      Just _ -> restarting s (childKey child) cause
  case group of
    Nothing -> pure False
    Just children -> do
      mapM_ childRestartLater [c | c <- children, childKey c /= childKey child]
      childRestartNow child
      pure True

-- | A child supervisor gave up: True when it may restart its children.
supervisorChildFailed :: Supervisor -> SupervisedChild -> String -> IO Bool
supervisorChildFailed s child cause = do
  group <- withMVar' (supervisorLock s) $ do
    entry <- entryOf s (childKey child)
    case entry of
      Nothing -> pure Nothing
      Just Temporary -> dropChild s (childKey child) >> pure Nothing
      Just _ -> restarting s (childKey child) cause
  case group of
    Nothing -> pure False
    Just children -> do
      mapM_ childRestartLater [c | c <- children, childKey c /= childKey child]
      pure True

-- | True when a stopped child is Permanent and restarts instead.
supervisorChildStopped :: Supervisor -> SupervisedChild -> IO Bool
supervisorChildStopped s child = do
  group <- withMVar' (supervisorLock s) $ do
    entry <- entryOf s (childKey child)
    case entry of
      Just Permanent -> restarting s (childKey child) "stopped"
      Just _ -> dropChild s (childKey child) >> pure Nothing
      Nothing -> pure Nothing
  case group of
    Nothing -> pure False
    Just children -> mapM_ childRestartLater children >> pure True

-- | Under the lock: every child but the one crashing (which stops itself)
-- stops, and so does the supervisor.
failSupervisor :: Supervisor -> Unique -> String -> IO ()
failSupervisor s crashed cause = do
  children <- readIORef (supervisorChildren s)
  writeIORef (supervisorChildren s) []
  writeIORef (supervisorStopped s) True
  forM_ (reverse children) $ \(c, _) -> do
    childAdopt c Nothing
    if childKey c == crashed then pure () else childHalt c
  readIORef (supervisorMonitors s) >>= mapM_ ($ Crashed cause)

-- | Restarted by its own supervisor: every child restarts.
supervisorRestartLater :: Supervisor -> IO ()
supervisorRestartLater s = do
  children <- withMVar' (supervisorLock s) $ do
    writeIORef (supervisorRestarts s) []
    readIORef (supervisorChildren s)
  mapM_ (childRestartLater . fst) children

-- | Calls notify with Crashed cause when it passes its restart limit, and
-- Stopped once stopped.
monitorSupervisor :: Supervisor -> (Exit -> IO ()) -> IO ()
monitorSupervisor s notify = modifyIORef' (supervisorMonitors s) (++ [notify])

-- | Stops every child, last added first, without restarting them.
stopSupervisor :: Supervisor -> IO ()
stopSupervisor s = do
  children <- withMVar' (supervisorLock s) $ do
    stopped <- readIORef (supervisorStopped s)
    if stopped
      then pure Nothing
      else do
        writeIORef (supervisorStopped s) True
        children <- readIORef (supervisorChildren s)
        writeIORef (supervisorChildren s) []
        pure (Just children)
  case children of
    Nothing -> pure ()
    Just cs -> do
      forM_ (reverse cs) $ \(c, _) -> childAdopt c Nothing >> childStop c
      readIORef (supervisorMonitors s) >>= mapM_ ($ Stopped)

-- | Anything a supervisor can supervise: actors, supervisors, and the
-- generated typed actors and supervisors.
class Supervisable t where
  asChild :: t -> SupervisedChild

instance Supervisable (Actor s) where
  asChild = actorChild

instance Supervisable Supervisor where
  asChild = supervisorChild

-- | Adds a started child (an actor or a supervisor) to a supervisor.
superviseChild :: (Supervisable t) => Supervisor -> t -> Lifetime -> IO ()
superviseChild s child = supervise s (asChild child)

-- | Where a crash arrives for an actor that is linked to: its links, and
-- how to crash it.
data LinkPoint = LinkPoint (IORef [String -> Integer -> IO ()]) (String -> Integer -> IO ())

-- | Anything that can be linked: actors and the generated typed actors.
class Linkable t where
  linkPoint :: t -> LinkPoint

instance Linkable (Actor s) where
  linkPoint actor = LinkPoint (actorLinks actor) (linkCrash actor)

-- | Links two actors: when either crashes, the other crashes too.
link :: (Linkable a, Linkable b) => a -> b -> IO ()
link a b = do
  let LinkPoint linksA crashA = linkPoint a
      LinkPoint linksB crashB = linkPoint b
  modifyIORef' linksA (++ [crashB])
  modifyIORef' linksB (++ [crashA])

-- | Anything whose exits can be watched.
class Monitorable t where
  -- | Calls notify with Crashed cause after each crash (for a supervisor,
  -- when it passes its restart limit), and Stopped once it stops.
  monitor :: t -> (Exit -> IO ()) -> IO ()

instance Monitorable (Actor s) where
  monitor = monitorActor

instance Monitorable Supervisor where
  monitor = monitorSupervisor

-- | The runtime's own check of crashes, links, monitors and supervision:
-- every strategy, lifetime, the restart limit and escalation. Nothing, or
-- the first behaviour that differs.
checkSupervision :: IO (Maybe String)
checkSupervision = do
  outcome <- try checks
  pure
    ( case outcome of
        Right () -> Nothing
        Left (ErrorCall message) -> Just message
    )
  where
    counter = newRestartableActor (\_ -> pure (0 :: Int)) 0
    bump a = callActor a (\s -> pure (s + 1, s + 1))
    failing a = do
      outcome <- try (callActor a (\s -> if s >= 0 then throwIO (ErrorCall "a failing handler") else pure ((), s)))
      case outcome of
        Left (ActorCrashed _) -> pure ()
        Right () -> throwIO (ErrorCall "a failing handler did not throw ActorCrashed")
    stopped a what = do
      outcome <- try (actorState a)
      case outcome of
        Left ActorStopped -> pure ()
        Right _ -> throwIO (ErrorCall (what ++ " should have stopped"))
    expect :: (Eq a, Show a) => a -> a -> String -> IO ()
    expect actual wanted what =
      if actual == wanted
        then pure ()
        else throwIO (ErrorCall (what ++ ": got " ++ show actual ++ ", expected " ++ show wanted))
    under s lifetime = do
      a <- counter
      superviseActor s a lifetime
      pure a
    waitFor condition = loop (100 :: Int)
      where
        loop n = do
          ok <- condition
          if ok || n <= 0 then pure () else threadDelay 10000 >> loop (n - 1)
    checks = do
      a <- counter
      _ <- bump a
      failing a
      stopped a "an unsupervised actor that crashed"
      s1 <- newSupervisor OneForOne 3 5000000
      x1 <- under s1 Permanent
      y1 <- under s1 Permanent
      _ <- bump x1 >> bump y1 >> bump y1
      failing x1
      states1 <- (,) <$> actorState x1 <*> actorState y1
      expect states1 (0, 2) "one for one restarts only the crashed child"
      s2 <- newSupervisor OneForAll 3 5000000
      x2 <- under s2 Permanent
      y2 <- under s2 Permanent
      _ <- bump x2 >> bump y2
      failing x2
      states2 <- (,) <$> actorState x2 <*> actorState y2
      expect states2 (0, 0) "one for all restarts every child"
      s3 <- newSupervisor RestForOne 3 5000000
      x3 <- under s3 Permanent
      y3 <- under s3 Permanent
      z3 <- under s3 Permanent
      _ <- bump x3 >> bump y3 >> bump z3
      failing y3
      states3 <- (,,) <$> actorState x3 <*> actorState y3 <*> actorState z3
      expect states3 (1, 0, 0) "rest for one restarts the child and later ones"
      s4 <- newSupervisor OneForOne 3 5000000
      t4 <- under s4 Temporary
      failing t4
      stopped t4 "a temporary child that crashed"
      s5 <- newSupervisor OneForOne 3 5000000
      p5 <- under s5 Permanent
      q5 <- under s5 Transient
      _ <- bump p5
      stopActor p5
      state5 <- actorState p5
      expect state5 0 "a permanent child restarts after a stop"
      stopActor q5
      stopped q5 "a transient child that was stopped"
      events <- newIORef []
      s6 <- newSupervisor OneForOne 2 10000000
      monitorSupervisor s6 (\e -> modifyIORef' events (++ [e]))
      x6 <- under s6 Permanent
      y6 <- under s6 Permanent
      failing x6 >> failing x6 >> failing x6
      stopped y6 "a child of a supervisor past its restart limit"
      heard <- map (\e -> case e of Crashed _ -> "crashed"; Stopped -> "stopped") <$> readIORef events
      expect heard ["crashed"] "a supervisor past its limit tells its monitors"
      outer <- newSupervisor OneForOne 5 10000000
      inner <- newSupervisor OneForOne 1 10000000
      superviseSupervisor outer inner Permanent
      x7 <- under inner Permanent
      y7 <- under inner Permanent
      _ <- bump y7
      failing x7 >> failing x7
      states7 <- (,) <$> actorState x7 <*> actorState y7
      expect states7 (0, 0) "a supervisor past its limit is restarted by its own"
      seen <- newIORef []
      a8 <- counter
      b8 <- counter
      linkActors a8 b8
      monitorActor b8 (\e -> modifyIORef' seen (++ [e]))
      failing a8
      waitFor (not . null <$> readIORef seen)
      stopped b8 "an unsupervised actor linked to one that crashed"
      heard8 <- map (\e -> case e of Crashed _ -> "crashed"; Stopped -> "stopped") <$> readIORef seen
      expect heard8 ["crashed"] "a monitor hears of a crash"
      s9 <- newSupervisor OneForOne 10 5000000
      a9 <- under s9 Permanent
      b9 <- under s9 Permanent
      c9 <- under s9 Permanent
      linkActors a9 b9 >> linkActors b9 c9 >> linkActors c9 a9
      _ <- bump a9 >> bump b9 >> bump c9
      failing a9
      waitFor ((>= 3) . length <$> readIORef (supervisorRestarts s9))
      threadDelay 50000
      states9 <- (,,) <$> actorState a9 <*> actorState b9 <*> actorState c9
      restarts9 <- length <$> readIORef (supervisorRestarts s9)
      expect (states9, restarts9) ((0, 0, 0), 3) "a crash crosses each link once"

-- | A queue with many senders and one receiver: the channel form of an
-- actor. A process that loops over receiveMailbox and answers each message
-- is an actor written by hand; sendMailbox never waits. The queue (front,
-- then back reversed) and whether it is closed are kept together; the
-- signal wakes a waiting receiver after a send or the close.
data Mailbox a = Mailbox (MVar ([a], [a], Bool)) (MVar ())

-- | What a receive found without waiting.
data MailTaken a = MailTook a | MailEmpty | MailClosed

newMailbox :: IO (Mailbox a)
newMailbox = Mailbox <$> newMVar ([], [], False) <*> newEmptyMVar

sendMailbox :: Mailbox a -> a -> IO ()
sendMailbox (Mailbox state signal) value = do
  sent <-
    modifyMVar
      state
      ( \(front, back, closed) ->
          pure (if closed then ((front, back, closed), False) else ((front, value : back, closed), True))
      )
  if sent then () <$ tryPutMVar signal () else throwIO ActorStopped

-- | The next message without waiting. Another waiting receiver is woken
-- while messages remain (or the mailbox is closed), so no wakeup is lost.
takeMailbox :: Mailbox a -> IO (MailTaken a)
takeMailbox (Mailbox state signal) = do
  (taken, more) <-
    modifyMVar
      state
      ( \(front, back, closed) ->
          pure
            ( case (front, reverse back) of
                (x : rest, _) -> ((rest, back, closed), (MailTook x, not (null rest) || not (null back) || closed))
                ([], x : rest) -> ((rest, [], closed), (MailTook x, not (null rest) || closed))
                ([], []) -> ((front, back, closed), (if closed then MailClosed else MailEmpty, closed))
            )
      )
  if more then () <$ tryPutMVar signal () else pure ()
  pure taken

-- | The next message, waiting for it; throws ActorStopped once the mailbox
-- is closed and empty.
receiveMailbox :: Mailbox a -> IO a
receiveMailbox mailbox@(Mailbox _ signal) = do
  taken <- takeMailbox mailbox
  case taken of
    MailTook value -> pure value
    MailClosed -> throwIO ActorStopped
    MailEmpty -> takeMVar signal >> receiveMailbox mailbox

-- | The next message, waiting up to the given microseconds of real time
-- (Nothing when none arrives in time); throws ActorStopped once the mailbox
-- is closed and empty.
receiveMailboxWithin :: Int -> Mailbox a -> IO (Maybe a)
receiveMailboxWithin micros mailbox@(Mailbox _ signal) = do
  start <- getMonotonicTimeNSec
  let deadline = start + fromIntegral (max 0 micros) * 1000
      loop = do
        taken <- takeMailbox mailbox
        case taken of
          MailTook value -> pure (Just value)
          MailClosed -> throwIO ActorStopped
          MailEmpty -> do
            now <- getMonotonicTimeNSec
            if now >= deadline
              then pure Nothing
              else do
                -- A message that arrives as this times out is found by the
                -- take that follows.
                _ <- timeout (max 1 (fromIntegral ((deadline - now) `div` 1000))) (takeMVar signal)
                loop
  loop

-- | The Mailbox ability's receive ... within d, on the Clock handler
-- installed with the context: on a virtual clock (any Clock handler but
-- lawspec.time's default real one) it waits no real time: it takes a
-- message already sent, or lets the time pass on that clock and gives
-- Nothing. Otherwise (the real clock, or none installed) it waits in real
-- time, as receiveMailboxWithin.
receiveMailboxWithinOn :: SymbolContext -> Int -> Mailbox a -> IO (Maybe a)
receiveMailboxWithinOn symbols micros mailbox = do
  clock <- abilityClock symbols
  case clock of
    Just c | clockVirtual c -> do
      taken <- takeMailbox mailbox
      case taken of
        MailTook value -> pure (Just value)
        MailClosed -> throwIO ActorStopped
        MailEmpty -> Nothing <$ clockSleep c (toInteger (max 0 micros))
    _ -> receiveMailboxWithin micros mailbox

-- | Refuses further messages; those already sent can still be received.
closeMailbox :: Mailbox a -> IO ()
closeMailbox (Mailbox state signal) = do
  modifyMVar state (\(front, back, _) -> pure ((front, back, True), ()))
  () <$ tryPutMVar signal ()

-- | Actor models: the generated callbacks are pure, so these run the actor's
-- IO inside them, each call its own effect.
actorStartCallback :: ModelCallback -> ModelCallback
actorStartCallback run symbols args = case run symbols args of
  Left message -> Left message
  Right state ->
    Right
      ( unsafePerformIO
          ( do
              _ <- evaluate (deepScalar state)
              actor <- newActor state
              SHandle "lawspec::actor" <$> handle actor
          )
      )
{-# NOINLINE actorStartCallback #-}

actorCommandCallback :: Bool -> ModelCallback -> ModelCallback
actorCommandCallback unit run symbols args = case args of
  SHandle _ h : rest ->
    unsafePerformIO
      ( do
          outcome <-
            try
              ( callActor
                  (fromHandle h :: Actor Scalar)
                  ( \state -> case run symbols (state : rest) of
                      Left message -> throwIO (ModelRaised message)
                      Right out -> do
                        _ <- evaluate (deepScalar out)
                        pure (if unit then (SAbsent "Unit", out) else (productField False out, productField True out))
                  )
              )
          pure
            ( case outcome of
                Right reply -> Right reply
                Left e ->
                  Left
                    ( case fromException e of
                        Just (ActorCrashed cause) -> case fromException cause of
                          Just (ModelRaised message) -> message
                          _ -> exceptionText cause
                        _ -> exceptionText e
                    )
            )
      )
  _ -> Left "an actor command needs its actor first"
{-# NOINLINE actorCommandCallback #-}

-- | An actor model's crash step: the actor restarts from the restart
-- command (its run on the system, its reference on the model) or, without
-- one, from the start with the run's start arguments.
actorCrashStep :: ModelCallback -> ModelCallback -> Maybe ModelCommand -> CrashStep
actorCrashStep startRun startModel restart = CrashStep system model
  where
    system startArgs symbols handleValue = case handleValue of
      SHandle _ h ->
        restartActor
          (fromHandle h :: Actor Scalar)
          ( \state ->
              either
                (throwIO . ModelRaised)
                (\v -> evaluate (deepScalar v) >> pure v)
                ( case restart of
                    Just r -> mcRun r symbols [state]
                    Nothing -> startRun symbols startArgs
                )
          )
      _ -> throwIO (ModelRaised "an actor crash needs its actor")
    model startArgs symbols state = do
      out <- callModel (maybe (\s _ -> startModel s startArgs) mcReference restart) symbols [state]
      either (const (throwIO ModelInvalid)) pure out

actorStateCallback :: ModelCallback -> ModelCallback
actorStateCallback f symbols args = case args of
  [SHandle _ h] -> f symbols [unsafePerformIO (actorState (fromHandle h :: Actor Scalar))]
  _ -> f symbols args
{-# NOINLINE actorStateCallback #-}

-- Sessions: typed channel ends for implementation code. Each generated
-- protocol module (LawSpecSessions.*) wraps a SessionEnd in a type per step
-- and makes it an instance of Send or Receive, so steps out of order do not
-- compile; a SessionEnd is single use, so a stale end fails when used.

-- | One side of a channel, as a transport implements it: sending a value to
-- the other side and receiving the next value from it. localChannel joins two
-- sides in process; a network transport could implement the same record.
data ChannelSide = ChannelSide
  { sideSend :: Dynamic -> IO (),
    -- The next value; throws PeerFailed once the other side has given up
    -- and nothing it sent is left.
    sideReceive :: IO Dynamic,
    -- Gives up: the other side's receives fail after the values already sent.
    sideAbandon :: IO (),
    -- For an unused end between nodes, the address another node takes it
    -- over from; Nothing for a local end.
    sideHandOver :: IO (Maybe String)
  }

-- | A receive whose other end gave up: its process failed, or it called
-- abandon. Catch it (or use tryReceive) to handle the failure; otherwise
-- this process fails too.
data PeerFailed = PeerFailed deriving (Show)

instance Exception PeerFailed

-- | The mark a side that gave up leaves for the other.
data Abandoned = Abandoned

-- | Two connected sides, with one queue per direction.
localChannel :: IO (ChannelSide, ChannelSide)
localChannel = do
  forward <- newChan
  backward <- newChan
  let receiving chan = do
        message <- readChan chan
        case fromDynamic message of
          Just Abandoned -> writeChan chan message >> throwIO PeerFailed
          Nothing -> pure message
  pure
    ( ChannelSide (writeChan forward) (receiving backward) (writeChan forward (toDyn Abandoned)) (pure Nothing),
      ChannelSide (writeChan backward) (receiving forward) (writeChan backward (toDyn Abandoned)) (pure Nothing)
    )

-- | A channel side at one step of a protocol, usable once: each step returns
-- a fresh end for the next.
--
-- Using an end exactly once is what makes a session follow its protocol; with
-- channels joined in a tree, scenarios are deadlock-free by construction.
-- ref:DEC-sessions-by-construction ref:caires-pfenning-session-types
-- ref:wadler-propositions-as-sessions
data SessionEnd = SessionEnd ChannelSide (IORef Bool)

-- | A channel's two ends, at their first step.
openSession :: IO (SessionEnd, SessionEnd)
openSession = do
  (first, second) <- localChannel
  (,) <$> sessionEnd first <*> sessionEnd second

sessionEnd :: ChannelSide -> IO SessionEnd
sessionEnd side = SessionEnd side <$> newIORef False

-- | Marks an end used, failing if it already was, and returns its side.
useEnd :: SessionEnd -> IO ChannelSide
useEnd (SessionEnd side used) = do
  already <- atomicModifyIORef' used (\was -> (True, was))
  if already
    then throwIO (ErrorCall "this end was already used; use the end its last step returned")
    else pure side

-- | Sends a value on an end, wrapping the side's fresh end as the next step.
sendOn :: (Typeable a) => (SessionEnd -> next) -> SessionEnd -> a -> IO next
sendOn next end value = do
  side <- useEnd end
  sideSend side (toDyn value)
  next <$> sessionEnd side

-- | Receives a value on an end, with the side's fresh end as the next step.
receiveOn :: forall a next. (Typeable a) => (SessionEnd -> next) -> SessionEnd -> IO (a, next)
receiveOn next end = do
  side <- useEnd end
  message <- sideReceive side
  value <-
    maybe
      ( throwIO
          ( ErrorCall
              ( "a session received "
                  ++ show (dynTypeRep message)
                  ++ " where it expected "
                  ++ show (typeRep (Proxy :: Proxy a))
              )
          )
      )
      pure
      (fromDynamic message)
  (,) value . next <$> sessionEnd side

-- | An end whose next step sends a message; the end type determines what it
-- sends and the end that follows.
class Send end message next | end -> message next where
  send :: end -> message -> IO next

-- | An end whose next step receives a message, returned with the end that
-- follows. receive throws PeerFailed when the other end gave up and nothing
-- it sent is left.
class Receive end message next | end -> message next where
  receive :: end -> IO (message, next)

-- | receive, with the other end's failure as a Left.
tryReceive :: (Receive end message next) => end -> IO (Either PeerFailed (message, next))
tryReceive end = try (receive end)

-- | An end that can give up its conversation: the other end's receives then
-- fail with PeerFailed, after the values already sent. A process that fails
-- while holding an end should abandon it (with finally or bracket), so the
-- other process does not wait for ever.
class Abandon end where
  abandon :: end -> IO ()

-- | Gives up the channel an end belongs to.
abandonEnd :: SessionEnd -> IO ()
abandonEnd end = useEnd end >>= sideAbandon

-- | A running thread whose result join waits for.
newtype Process a = Process (MVar (Either SomeException a))

-- | Runs an action in its own thread.
spawn :: IO a -> IO (Process a)
spawn action = do
  result <- newEmptyMVar
  _ <- forkIO (try action >>= putMVar result)
  pure (Process result)

-- | Waits for a process, rethrowing what it threw.
join :: Process a -> IO a
join (Process result) = readMVar result >>= either throwIO pure

-- | Runs actions in parallel and waits for all of them, rethrowing the first
-- failure in list order.
par :: [IO ()] -> IO ()
par actions = mapM spawn actions >>= mapM_ join

-- Distribution. Values cross the network in a canonical binary encoding
-- driven by their type descriptor (the same descriptors as generation), so
-- no tags are sent and every target writes the same bytes:
--   int: zigzag LEB128 of the integer (any size)      bool: 0 or 1
--   text, bytes: LEB128 length, then UTF-8 or raw     unit: nothing
--   list: LEB128 count, then items                     maybe: 0, or 1 then the value
--   either: 0 then left, or 1 then right               data: LEB128 constructor index, then fields
-- A node sends frames over a Transport (in memory, TCP or HTTP; TCP and
-- HTTP are in LawSpecTransports): kind, entity name, the sender's address,
-- an id and a payload.

-- | Bytes that are not an encoding of a value of the expected type.
newtype WireError = WireError String deriving (Show)

instance Exception WireError

-- | A node could not be reached, or did not answer in time.
newtype Unreachable = Unreachable String deriving (Show)

instance Exception Unreachable

putVarint :: Integer -> BB.Builder
putVarint n =
  let low = fromInteger (n .&. 0x7F) :: Word8
      rest = n `shiftR` 7
   in if rest /= 0 then BB.word8 (low .|. 0x80) <> putVarint rest else BB.word8 low

getVarint :: ByteString -> Int -> Either String (Integer, Int)
getVarint buf = go 0 0
  where
    go acc shift pos
      | pos >= B.length buf = Left "the bytes end in the middle of a value"
      | otherwise =
          let byte = B.index buf pos
              acc' = acc .|. (toInteger (byte .&. 0x7F) `shiftL` shift)
           in if byte < 0x80 then Right (acc', pos + 1) else go acc' (shift + 7) (pos + 1)

zigzag :: Integer -> Integer
zigzag v = if v >= 0 then v * 2 else negate v * 2 - 1

unzigzag :: Integer -> Integer
unzigzag z = if even z then z `div` 2 else negate ((z + 1) `div` 2)

putBytes :: ByteString -> BB.Builder
putBytes raw = putVarint (toInteger (B.length raw)) <> BB.byteString raw

getBytes :: ByteString -> Int -> Either String (ByteString, Int)
getBytes buf pos = do
  (n, pos') <- getVarint buf pos
  let end = pos' + fromInteger n
  if end > B.length buf
    then Left "the bytes end in the middle of a value"
    else Right (B.take (fromInteger n) (B.drop pos' buf), end)

-- | An integer descriptor's declared bounds (None: no bound).
declaredBounds :: Descriptor -> (Maybe Integer, Maybe Integer)
declaredBounds (DescList (_ : _ : lo : hi : _)) = (bound lo, bound hi)
  where
    bound b = case b of DescInteger k -> Just k; _ -> Nothing
declaredBounds _ = (Nothing, Nothing)

utf8Of :: [Int] -> ByteString
utf8Of = TE.encodeUtf8 . T.pack . map chr

wirePut :: DataTable -> Descriptor -> Scalar -> Either String BB.Builder
wirePut table d0 v = case (descriptorKind d, v) of
  ("int", SInteger _ n) -> do
    let (lo, hi) = declaredBounds d
    if maybe False (n <) lo || maybe False (n >) hi
      then Left (show n ++ " is not a " ++ descriptorName (arg 1))
      else Right (putVarint (zigzag n))
  ("bool", SBool b) -> Right (BB.word8 (if b then 1 else 0))
  (kind, SSequence _ cps) | kind `elem` ["text", "end"] -> Right (putBytes (utf8Of cps))
  ("unit", _) -> Right mempty
  ("list", SList xs) -> (putVarint (toInteger (length xs)) <>) . mconcat <$> mapM (wirePut table (arg 1)) xs
  ("maybe", SData "Maybe::Absent" []) -> Right (BB.word8 0)
  ("maybe", SData "Maybe::Present" [x]) -> (BB.word8 1 <>) <$> wirePut table (arg 1) x
  ("either", SData "Either::Left" [x]) -> (BB.word8 0 <>) <$> wirePut table (arg 1) x
  ("either", SData "Either::Right" [x]) -> (BB.word8 1 <>) <$> wirePut table (arg 2) x
  ("data", SData tag fields) ->
    case [(i, fs) | (i, c) <- zip [0 :: Integer ..] (constructorsOf d), let (t, fs) = constructorParts c, t == tag] of
      (i, fs) : _ -> (putVarint i <>) . mconcat <$> sequence (zipWith (wirePut table) fs fields)
      [] -> Left (tag ++ " is not a constructor of " ++ descriptorName (arg 1))
  (kind, _) -> Left (renderValue v ++ " is not a value of " ++ kind)
  where
    d = resolveDescriptor table d0
    arg i = descriptorArgument i d

wireGet :: DataTable -> Descriptor -> ByteString -> Int -> Either String (Scalar, Int)
wireGet table d0 buf pos = case descriptorKind d of
  "int" -> do
    (z, pos') <- getVarint buf pos
    let n = unzigzag z
        (lo, hi) = declaredBounds d
    if maybe False (n <) lo || maybe False (n >) hi
      then Left (show n ++ " is out of range for " ++ descriptorName (arg 1))
      else Right (SInteger (descriptorName (arg 1)) n, pos')
  "bool" -> case byteAt pos of
    Just b | b <= 1 -> Right (SBool (b == 1), pos + 1)
    _ -> Left "not a Bool"
  kind | kind `elem` ["text", "end"] -> do
    (raw, pos') <- getBytes buf pos
    case TE.decodeUtf8' raw of
      Right t -> Right (SSequence "Text" (map ord (T.unpack t)), pos')
      Left _ -> Left "text that is not UTF-8"
  "unit" -> Right (SAbsent "Unit", pos)
  "list" -> do
    (n, pos') <- getVarint buf pos
    let items 0 p acc = Right (SList (reverse acc), p)
        items k p acc = do
          (x, p') <- wireGet table (arg 1) buf p
          items (k - 1 :: Integer) p' (x : acc)
    items n pos' []
  "maybe" -> case byteAt pos of
    Just 0 -> Right (SData "Maybe::Absent" [], pos + 1)
    Just 1 -> (\(x, p) -> (SData "Maybe::Present" [x], p)) <$> wireGet table (arg 1) buf (pos + 1)
    _ -> Left "not a Maybe"
  "either" -> case byteAt pos of
    Just 0 -> (\(x, p) -> (SData "Either::Left" [x], p)) <$> wireGet table (arg 1) buf (pos + 1)
    Just 1 -> (\(x, p) -> (SData "Either::Right" [x], p)) <$> wireGet table (arg 2) buf (pos + 1)
    _ -> Left "not an Either"
  "data" -> do
    (i, pos') <- getVarint buf pos
    let ctors = constructorsOf d
    if i >= toInteger (length ctors)
      then Left ("no constructor " ++ show i ++ " in " ++ descriptorName (arg 1))
      else do
        let (tag, fs) = constructorParts (ctors !! fromInteger i)
            fields [] p acc = Right (SData tag (reverse acc), p)
            fields (f : rest) p acc = do
              (x, p') <- wireGet table f buf p
              fields rest p' (x : acc)
        fields fs pos' []
  kind -> Left ("unknown descriptor " ++ kind)
  where
    d = resolveDescriptor table d0
    arg i = descriptorArgument i d
    byteAt p = if p < B.length buf then Just (B.index buf p) else Nothing

-- | The value's canonical bytes.
--
-- Every target encodes a value to the same bytes, so nodes written in different
-- languages talk to each other. ref:DEC-distribution-canonical-wire
wireEncode :: DataTable -> Descriptor -> Scalar -> Either String ByteString
wireEncode table d v = BL.toStrict . BB.toLazyByteString <$> wirePut table d v

-- | The value encoded by exactly these bytes.
wireDecode :: DataTable -> Descriptor -> ByteString -> Either String Scalar
wireDecode table d bytes = do
  (v, pos) <- wireGet table d bytes 0
  if pos /= B.length bytes then Left "extra bytes after the value" else Right v

hexOf :: ByteString -> String
hexOf = concatMap (\w -> let h = showHex w "" in if length h < 2 then '0' : h else h) . B.unpack

-- | LawSpec's own search over a law's inputs (see LawSpec.Search). The
-- failure database keeps a failing case's inputs in the wire encoding,
-- under LAWSPEC_FAILURES/inputs, and they are replayed before the law's
-- next generated cases. target maximize climbs: it generates inputs from
-- seeds, keeps the best-scoring case, and moves its integers (one step,
-- doubling, halving the distance to a bound), keeping the best move while
-- the score rises and drawing afresh when it does not, checking the law on
-- every case it tries (at most 400). A case gives its score, or Nothing
-- when its inputs fall outside the law's refinements.
searchFile :: String -> IO (Maybe FilePath)
searchFile law = do
  directory <- lookupEnv "LAWSPEC_FAILURES"
  let safe = map (\c -> if c `elem` (['a' .. 'z'] ++ ['A' .. 'Z'] ++ ['0' .. '9'] ++ "-_") then c else '_') law
  pure
    ( case directory of
        Just d | not (null d) -> Just (d ++ "/inputs/" ++ safe ++ ".json")
        _ -> Nothing
    )

searchRemember :: String -> [String] -> [Scalar] -> IO ()
searchRemember law descriptors values = do
  file <- searchFile law
  case (file, mapM encode (zip descriptors values)) of
    (Just path, Right inputs) -> do
      Directory.createDirectoryIfMissing True (reverse (dropWhile (/= '/') (reverse path)))
      writeFile path ("{\"law\": " ++ show law ++ ", \"inputs\": [" ++ intercalate ", " (map show inputs) ++ "]}")
    _ -> pure ()
  where
    encode (text, v) = let (table, d) = valuesFrom text in hexOf <$> wireEncode table d v

-- | Runs a law's check while remembering its inputs if it fails.
searchGuard :: String -> [String] -> [Scalar] -> IO a -> IO a
searchGuard law descriptors values action =
  action `catch` \(e :: SomeException) -> searchRemember law descriptors values >> throwIO e

searchReplay :: String -> [String] -> ([Scalar] -> IO (Maybe Double)) -> IO ()
searchReplay law descriptors check = do
  file <- searchFile law
  case file of
    Nothing -> pure ()
    Just path -> do
      present <- Directory.doesFileExist path
      if not present
        then pure ()
        else do
          text <- readFile path
          length text `seq` pure ()
          let after = snd (breakOn "\"inputs\"" text)
              encoded = everyOther (drop 1 (splitQuotes (drop 8 after)))
              decode (descriptor, hex) = do
                bytes <- maybe (Left "bad hex") Right (unhex hex)
                let (table, d) = valuesFrom descriptor
                wireDecode table d (B.pack bytes)
          case mapM decode (zip descriptors encoded) of
            Right values | length values == length descriptors -> do
              putStrLn (law ++ ": replaying the failing inputs kept in .lawspec/failures")
              _ <- check values
              pure ()
            _ -> pure ()
          Directory.removeFile path
  where
    breakOn needle haystack = case haystack of
      [] -> ([], [])
      _ | needle `isPrefixOf` haystack -> ([], haystack)
      c : rest -> let (a, b) = breakOn needle rest in (c : a, b)
    splitQuotes t = case break (== '"') t of
      (a, []) -> [a]
      (a, _ : rest) -> a : splitQuotes rest
    everyOther (x : _ : rest) = x : everyOther rest
    everyOther xs = xs
    unhex (a : b : rest) = case readHex [a, b] of
      [(w, "")] -> (fromInteger w :) <$> unhex rest
      _ -> Nothing
    unhex [] = Just []
    unhex _ = Nothing

-- | Each value with one integer moved, wherever it sits in the value.
searchMoves :: DataTable -> Descriptor -> Scalar -> [Scalar]
searchMoves table d0 v = case (descriptorKind d, v) of
  ("int", SInteger t x) ->
    let (lo, hi) = descriptorBounds d
     in [SInteger t c | c <- nub [x + 1, x - 1, x * 2, x `quot` 2, x + (hi - x) `quot` 2, x - (x - lo) `quot` 2], c /= x, c >= lo, c <= hi]
  ("list", SList xs) -> [SList (replace i m xs) | (i, item) <- zip [0 ..] xs, m <- searchMoves table (descriptorArgument 1 d) item]
  ("maybe", SData tag [inner]) -> [SData tag [m] | m <- searchMoves table (descriptorArgument 1 d) inner]
  ("either", SData tag [inner]) -> [SData tag [m] | m <- searchMoves table (descriptorArgument (if tag == "Either::Left" then 1 else 2) d) inner]
  ("data", SData tag fields) -> case [fs | c <- constructorsOf d, let (t', fs) = constructorParts c, t' == tag] of
    forms : _ -> [SData tag (replace i m fields) | (i, (f, field)) <- zip [0 ..] (zip forms fields), m <- searchMoves table f field]
    [] -> []
  _ -> []
  where
    d = resolveDescriptor table d0
    replace :: Int -> a -> [a] -> [a]
    replace i m xs = take i xs ++ [m] ++ drop (i + 1) xs

-- | The kept-values store (docs/reference/cli.md, "Kept values"). A run that
-- draws a case holding a value of a restricted type records the case's
-- inputs in the wire encoding under .lawspec/found, in a file named by a hash
-- of the definitions its inputs reach, so a changed restriction makes the old
-- values unreachable. A later run replays them as extra cases of the law
-- after checking each against the current definitions; one that no longer
-- meets them is dropped. A spec is "KEY CAP TAG...": the cap is how many
-- values a key keeps (0 keeps none), the tags are the constructors of the
-- restricted types.
keptRecorded :: IORef [String]
keptRecorded = unsafePerformIO (newIORef [])
{-# NOINLINE keptRecorded #-}

keptFile :: String -> IO (Maybe FilePath)
keptFile spec = do
  found <- lookupEnv "LAWSPEC_FOUND"
  let key = takeWhile (/= ' ') spec
      file directory = directory ++ "/" ++ key ++ ".json"
      parentOf path = case reverse (dropWhile (/= '/') (reverse path)) of
        "" -> "/"
        "/" -> "/"
        up -> init up
      -- Without the variable: .lawspec/found beside the nearest lawspec.edn
      -- above the working directory, or no store.
      search directory = do
        here <- Directory.doesFileExist (directory ++ "/lawspec.edn")
        let parent = parentOf directory
        if here
          then pure (Just (file (directory ++ "/.lawspec/found")))
          else if parent == directory then pure Nothing else search parent
  case found of
    Just d | not (null d) -> pure (Just (file d))
    _ -> Directory.getCurrentDirectory >>= search

keptCap :: String -> Int
keptCap spec = case words spec of
  _ : cap : _ -> case reads cap of [(n, "")] -> n; _ -> 0
  _ -> 0

-- | The entries of a kept file: each entry's inputs and its use count.
keptRead :: FilePath -> IO [([String], Int)]
keptRead path = do
  present <- Directory.doesFileExist path
  if not present
    then pure []
    else do
      text <- readFile path
      length text `seq` pure ()
      pure (entries (drop 1 (splitOn "{\"inputs\":[" text)))
  where
    entries chunks = [(quoted inputs, used rest) | chunk <- chunks, let (inputs, rest) = breakOn "],\"used\":" chunk, not (null rest)]
    quoted t = everyOther (drop 1 (splitQuotes t))
    used rest = case reads (takeWhile isDigit (drop 9 rest)) of [(n, "")] -> n; _ -> 0
    everyOther (x : _ : more) = x : everyOther more
    everyOther xs = xs
    splitQuotes t = case break (== '"') t of
      (a, []) -> [a]
      (a, _ : more) -> a : splitQuotes more
    breakOn needle haystack = case haystack of
      [] -> ([], [])
      _ | needle `isPrefixOf` haystack -> ([], haystack)
      c : more -> let (a, b) = breakOn needle more in (c : a, b)
    splitOn needle haystack = case breakOn needle haystack of
      (a, []) -> [a]
      (a, rest) -> a : splitOn needle (drop (length needle) rest)

-- | Merge into what is on disk now, since another target's run may have
-- written since this one read: write a temporary file, then rename it.
keptUpdate :: FilePath -> String -> ([([String], Int)] -> [([String], Int)]) -> IO ()
keptUpdate path spec change = do
  current <- keptRead path
  let changed = change current
      kept = drop (length changed - keptCap spec) changed
      directory = reverse (drop 1 (dropWhile (/= '/') (reverse path)))
  fresh <- not <$> Directory.doesDirectoryExist directory
  Directory.createDirectoryIfMissing True directory
  if fresh then writeFile (directory ++ "/.gitignore") "*\n" else pure ()
  let entry (inputs, n) = "{\"inputs\":[" ++ intercalate "," (map show inputs) ++ "],\"used\":" ++ show n ++ "}"
      temporary = path ++ ".tmp"
  writeFile temporary ("{\"key\":" ++ show (takeWhile (/= ' ') spec) ++ ",\"values\":[" ++ intercalate "," (map entry kept) ++ "]}\n")
  Directory.renameFile temporary path

keptHolds :: [String] -> Scalar -> Bool
keptHolds tags v = case v of
  SData tag fields -> tag `elem` tags || any (keptHolds tags) fields
  SList items -> any (keptHolds tags) items
  SPresent _ (Just inner) -> keptHolds tags inner
  _ -> False

keptRecord :: String -> [String] -> [Scalar] -> IO ()
keptRecord spec descriptors values = do
  done <- readIORef keptRecorded
  if spec `elem` done
    then pure ()
    else do
      file <- keptFile spec
      case file of
        Just path
          | keptCap spec > 0 ->
              if any (keptHolds (drop 2 (words spec))) values
                then do
                  modifyIORef' keptRecorded (spec :)
                  case mapM encode (zip descriptors values) of
                    Right inputs ->
                      keptUpdate path spec (\entries -> [e | e <- entries, fst e /= inputs] ++ [(inputs, maybe 0 id (lookup inputs entries))])
                    Left _ -> pure ()
                else pure ()
        _ -> modifyIORef' keptRecorded (spec :)
  where
    encode (text, v) = let (table, d) = valuesFrom text in hexOf <$> wireEncode table d v

-- | Runs the law on the cases earlier runs kept, after checking each against
-- the current definitions (the validate function and a reference to each
-- input's type); one that no longer meets them is dropped. The case answers
-- Nothing for inputs outside the law's own refinements.
keptReplay :: String -> String -> [String] -> [r] -> (r -> Int -> Scalar -> Either String Scalar) -> Int -> ([Scalar] -> IO (Maybe Double)) -> IO ()
keptReplay law spec descriptors references validate bits check = do
  file <- keptFile spec
  case file of
    Just path | keptCap spec > 0 -> do
      entries <- keptRead path
      outcomes <- newIORef []
      let finish = do
            done <- reverse <$> readIORef outcomes
            let dropped = [inputs | (inputs, False) <- done]
                used = [inputs | (inputs, True) <- done]
            if null dropped && null used
              then pure ()
              else keptUpdate path spec (\current -> [(i, if i `elem` used then n + 1 else n) | (i, n) <- current, i `notElem` dropped])
            if null used then pure () else putStrLn (law ++ ": ran " ++ show (length used) ++ " kept value(s) found by earlier runs in .lawspec/found")
      -- A case that fails the law counts as used: the update runs as the
      -- failure passes through.
      mapM_ (run outcomes) (drop (length entries - keptCap spec) entries) `finally` finish
    _ -> pure ()
  where
    run outcomes (inputs, _) = case decoded inputs of
      Nothing -> modifyIORef' outcomes ((inputs, False) :)
      Just values -> do
        modifyIORef' outcomes ((inputs, True) :)
        answer <- check values
        if answer == Nothing then modifyIORef' outcomes (\rest -> (inputs, False) : drop 1 rest) else pure ()
    decoded inputs
      | length inputs /= length descriptors = Nothing
      | otherwise = mapM decode (zip3 descriptors references inputs)
    decode (descriptor, reference, hex) = do
      bytes <- unhex hex
      let (table, d) = valuesFrom descriptor
      value <- either (const Nothing) Just (wireDecode table d (B.pack bytes))
      either (const Nothing) Just (validate reference bits value)
    unhex (a : b : rest) = case readHex [a, b] of
      [(w, "")] -> (fromInteger w :) <$> unhex rest
      _ -> Nothing
    unhex [] = Just []
    unhex _ = Nothing

searchClimb :: String -> [String] -> ([Scalar] -> IO (Maybe Double)) -> IO ()
searchClimb law descriptors check = do
  seedText <- lookupEnv "LAWSPEC_SEED"
  let tables = map valuesFrom descriptors
      base = maybe 0 (\t -> case reads t of [(n, "")] -> n; _ -> 0) seedText :: Word64
      generate seed = fst (runDraw (mapM (\(table, d) -> generateValue table d 8) tables) seed)
  best <- newIORef (Nothing :: Maybe (Double, [Scalar]))
  tried <- newIORef (0 :: Int)
  let attempt values = do
        n <- readIORef tried
        if n >= 400
          then pure False
          else do
            writeIORef tried (n + 1)
            score <- check values `catch` \(e :: SomeException) -> searchRemember law descriptors values >> throwIO e
            current <- readIORef best
            case (score, current) of
              (Just s, Just (b, _)) | not (s > b) -> pure False
              (Just s, _) -> writeIORef best (Just (s, values)) >> pure True
              (Nothing, _) -> pure False
  forM_ [0 .. 9] $ \k -> attempt (generate (base + k))
  forM_ [0 .. 59 :: Word64] $ \step -> do
    n <- readIORef tried
    if n >= 400
      then pure ()
      else do
        current <- readIORef best
        rose <- case current of
          Nothing -> pure False
          Just (_, values) -> do
            let moves =
                  take
                    24
                    [ take i values ++ [m] ++ drop (i + 1) values
                    | (i, ((table, d), v)) <- zip [0 ..] (zip tables values),
                      m <- searchMoves table d v
                    ]
            or <$> mapM attempt moves
        if rose then pure () else () <$ attempt (generate (base + 1000 + step))
  n <- readIORef tried
  final <- readIORef best
  putStrLn (law ++ ": targeted search tried " ++ show n ++ " case(s)" ++ maybe "" (\(s, _) -> "; best score " ++ show s) final)

-- | A score as a Double: the targeted search maximizes it.
searchNumber :: Scalar -> Double
searchNumber v = case v of
  SInteger _ n -> fromInteger n
  _ -> case reads (renderValue v) of
    [(d, "")] -> d
    _ -> 0 / 0

-- | count values generated from one seed, encoded, in hexadecimal.
wireEncoded :: String -> Word64 -> Integer -> Integer -> [String]
wireEncoded text seed size count =
  let (table, d) = valuesFrom text
      values = fst (runDraw (replicateM (fromInteger count) (generateValue table d size)) seed)
   in map (either error hexOf . wireEncode table d) values

-- | Whether count generated values decode to themselves.
wireRoundTrips :: String -> Word64 -> Integer -> Integer -> Bool
wireRoundTrips text seed size count =
  let (table, d) = valuesFrom text
      values = fst (runDraw (replicateM (fromInteger count) (generateValue table d size)) seed)
   in all (\v -> fmap renderValue (wireEncode table d v >>= wireDecode table d) == Right (renderValue v)) values

orWire :: Either String a -> IO a
orWire = either (throwIO . WireError) pure

textOf :: String -> BB.Builder
textOf = putBytes . TE.encodeUtf8 . T.pack

getText :: ByteString -> Int -> Either String (String, Int)
getText buf pos = do
  (raw, pos') <- getBytes buf pos
  either (const (Left "text that is not UTF-8")) (\t -> Right (T.unpack t, pos')) (TE.decodeUtf8' raw)

build :: BB.Builder -> ByteString
build = BL.toStrict . BB.toLazyByteString

-- | A frame: kind, entity name, the sender's address, an id, a payload.
encodeFrame :: String -> String -> String -> Integer -> ByteString -> ByteString
encodeFrame kind to source ident payload =
  build (textOf kind <> textOf to <> textOf source <> putVarint (zigzag ident) <> putBytes payload)

decodeFrame :: ByteString -> Either String (String, String, String, Integer, ByteString)
decodeFrame buf = do
  (kind, p1) <- getText buf 0
  (to, p2) <- getText buf p1
  (source, p3) <- getText buf p2
  (z, p4) <- getVarint buf p3
  (payload, p5) <- getBytes buf p4
  if p5 /= B.length buf then Left "extra bytes after a frame" else Right (kind, to, source, unzigzag z, payload)

-- | 'tcp://host:port/name' as ('tcp://host:port', 'name').
splitAddress :: String -> IO (String, String)
splitAddress address =
  let (nameRev, rest) = break (== '/') (reverse address)
      node = reverse (drop 1 rest)
   in if null rest || not (T.isInfixOf (T.pack "://") (T.pack node))
        then throwIO (ErrorCall (show address ++ " is not an address such as tcp://127.0.0.1:7000/name"))
        else pure (node, reverse nameRev)

-- | Moves frames between nodes: start begins delivering every frame that
-- arrives; send sends one to the node at an address, best effort (throwing
-- Unreachable when it cannot); close stops.
data Transport = Transport
  { transportAddress :: String,
    transportStart :: (ByteString -> IO ()) -> IO (),
    transportSend :: String -> ByteString -> IO (),
    transportClose :: IO ()
  }

-- | Nodes in one process, with faults for testing: each frame may be lost
-- or duplicated, and is delayed by up to the delay (so frames overtake each
-- other); partitionNetwork cuts nodes off until healNetwork.
data MemoryNetwork = MemoryNetwork
  { networkState :: MVar (Word64, [(String, ByteString -> IO ())], Maybe [[String]]),
    networkLoss :: Double,
    networkDuplicate :: Double,
    -- The longest delay, in seconds.
    networkDelay :: Double,
    -- Every record sent, newest first, when the network records them.
    networkRecording :: Maybe (IORef [ByteString])
  }

newMemoryNetwork :: Word64 -> Double -> Double -> Double -> IO MemoryNetwork
newMemoryNetwork seed loss duplicate delay = do
  state <- newMVar (seed, [], Nothing)
  pure (MemoryNetwork state loss duplicate delay Nothing)

-- | A memory network that records every record sent, as it saw them
-- (networkRecorded).
newRecordingMemoryNetwork :: Word64 -> Double -> Double -> Double -> IO MemoryNetwork
newRecordingMemoryNetwork seed loss duplicate delay = do
  network <- newMemoryNetwork seed loss duplicate delay
  recording <- newIORef []
  pure network {networkRecording = Just recording}

-- | Every record sent so far, in order (none when the network does not
-- record).
networkRecorded :: MemoryNetwork -> IO [ByteString]
networkRecorded network = maybe (pure []) (fmap reverse . readIORef) (networkRecording network)

memoryTransport :: MemoryNetwork -> String -> Transport
memoryTransport network name =
  Transport
    { transportAddress = address,
      transportStart = \deliver ->
        modifyMVar
          (networkState network)
          ( \(r, nodes, groups) ->
              pure ((r, (address, deliver) : filter ((/= address) . fst) nodes, groups), ())
          ),
      transportSend = memorySend network address,
      transportClose =
        modifyMVar
          (networkState network)
          ( \(r, nodes, groups) ->
              pure ((r, filter ((/= address) . fst) nodes, groups), ())
          )
    }
  where
    address = "mem://" ++ name

-- | Only nodes named in the same group reach each other.
partitionNetwork :: MemoryNetwork -> [[String]] -> IO ()
partitionNetwork network groups =
  modifyMVar
    (networkState network)
    ( \(r, nodes, _) ->
        pure ((r, nodes, Just (map (map ("mem://" ++)) groups)), ())
    )

healNetwork :: MemoryNetwork -> IO ()
healNetwork network = modifyMVar (networkState network) (\(r, nodes, _) -> pure ((r, nodes, Nothing), ()))

memorySend :: MemoryNetwork -> String -> String -> ByteString -> IO ()
memorySend network source node frame = do
  plan <- modifyMVar (networkState network) $ \(r0, nodes, groups) -> do
    forM_ (networkRecording network) (\recording -> modifyIORef' recording (frame :))
    case lookup node nodes of
      Nothing -> pure ((r0, nodes, groups), Left ())
      Just deliver
        | maybe False (\gs -> not (any (\g -> source `elem` g && node `elem` g) gs)) groups -> pure ((r0, nodes, groups), Right [])
        | otherwise -> do
            let below k r = let (x, r') = splitMix64 r in (toInteger x `mod` k, r')
                chance p r =
                  if p <= 0
                    then (False, r)
                    else
                      let (x, r') = below (bit 30) r in (fromInteger x < p * 2 ^ (30 :: Int), r')
                (lost, r1) = chance (networkLoss network) r0
                (twice, r2) = chance (networkDuplicate network) r1
                copies = if twice then 2 else 1 :: Int
                (delays, r3) = foldl (\(acc, r) _ -> let (k, r') = below 1001 r in (acc ++ [k], r')) ([], r2) [1 .. copies]
            pure ((r3, nodes, groups), Right (if lost then [] else [(deliver, k) | k <- delays]))
  case plan of
    Left () -> throwIO (Unreachable ("no node at " ++ node))
    Right sends -> forM_ sends $ \(deliver, k) ->
      forkIO
        ( do
            let micros = round (fromInteger k * networkDelay network * 1000) :: Int
            if micros > 0 then threadDelay micros else yield
            deliver frame `catch` \(_ :: SomeException) -> pure ()
        )

-- The secure network handler lives in LawSpecNetwork, which the compiler
-- writes beside this runtime when a program imports lawspec.network: it
-- needs the crypto libraries (crypton and the ML-KEM and ML-DSA packages), which programs without
-- nodes do without. LawSpecNetwork.install registers it here (the generated
-- tests call it); a node on any transport but the insecure one made for
-- tests asks it for its layer.

-- | A node's secure layer: send seals a frame to the node at an address
-- (after a handshake), receive gives the frame a record carries, or Nothing
-- (a handshake record, or one that fails to verify or open), and identity
-- is the node's identity (a LawSpecNetwork.NodeIdentity).
data NodeLayer = NodeLayer
  { layerSend :: String -> ByteString -> IO (),
    layerReceive :: ByteString -> IO (Maybe ByteString),
    layerIdentity :: Dynamic
  }

-- | The secure network handler: a node's layer, from its transport and the
-- flag closeNode sets; and one-time tokens from the secure generator.
data SecureNetwork = SecureNetwork
  { secureLayerFor :: Transport -> IORef Bool -> IO NodeLayer,
    secureNetworkToken :: IO String
  }

{-# NOINLINE secureNetworkSlot #-}
secureNetworkSlot :: IORef (Maybe SecureNetwork)
secureNetworkSlot = unsafePerformIO (newIORef Nothing)

-- | Installs the secure network handler (LawSpecNetwork.install does).
registerSecureNetwork :: SecureNetwork -> IO ()
registerSecureNetwork = writeIORef secureNetworkSlot . Just

-- | The installed secure network handler, or a clear failure.
secureNetwork :: IO SecureNetwork
secureNetwork =
  readIORef secureNetworkSlot
    >>= maybe
      ( throwIO
          ( ErrorCall
              ( "a node needs the secure network handler: add `import lawspec.network` to a unit of the program, "
                  ++ "and call LawSpecNetwork.install"
              )
          )
      )
      pure

-- | A one-time token from a secure generator: 32 bytes as 64 hexadecimal
-- digits, as SecureRandom's secureToken gives. From the secure network
-- handler when one is installed, else from /dev/urandom (base has no secure
-- generator of its own).
secureToken :: IO String
secureToken =
  readIORef secureNetworkSlot >>= \installed -> case installed of
    Just network -> secureNetworkToken network
    Nothing -> do
      bytes <- try (withBinaryFile "/dev/urandom" ReadMode (\h -> B.hGet h 32))
      case bytes of
        Right raw | B.length raw == 32 -> pure (hexOf raw)
        Right _ -> failed "it gave too few bytes"
        Left (e :: SomeException) -> failed (displayException e)
  where
    failed why =
      throwIO
        ( ErrorCall
            ( "no secure generator for a one-time token: /dev/urandom failed ("
                ++ why
                ++ "); add `import lawspec.network` to a unit of the program and call LawSpecNetwork.install"
            )
        )

-- | A transport whose node skips the handshake and sends frames in the
-- clear: for tests of the frame layer only. Only an in-memory network makes
-- one (insecureTransportForTests), and no configuration selects it.
data InsecureMemoryTransport = InsecureMemoryTransport MemoryNetwork String

insecureTransportForTests :: MemoryNetwork -> String -> InsecureMemoryTransport
insecureTransportForTests = InsecureMemoryTransport

-- | What a node can be made on: a Transport (secure), or the in-memory
-- transport made for tests only (insecure).
class NodeTransport t where
  nodeLink :: t -> Either InsecureMemoryTransport Transport

instance NodeTransport Transport where
  nodeLink = Right

instance NodeTransport InsecureMemoryTransport where
  nodeLink = Left

-- | A process's presence on a network: it names local mailboxes, actors,
-- channel ends and definitions, so other nodes reach them at
-- <node address>/<name>, and sends to theirs. Order is kept within one
-- channel; an actor call or an evaluation is sent again until answered
-- (the receiver runs it once), failing with Unreachable after its timeout.
--
-- Every target's node speaks the same frames, so nodes written in different
-- languages talk to each other. ref:DEC-distribution-canonical-wire
-- Frames cross sealed, after a handshake (the secure network handler's
-- NodeLayer), unless the node is on the in-memory transport made for tests
-- only.
data Node = Node
  { nodeTransport :: Transport,
    nodeAddress :: String,
    nodeEntities :: IORef [(String, Entity)],
    nodePending :: IORef [(Integer, MVar ByteString)],
    -- Requests already seen, by sender and id, with the reply once sent.
    nodeSeen :: IORef [((String, Integer), Maybe ByteString)],
    nodeIds :: IORef Integer,
    nodeClosed :: IORef Bool,
    -- Nothing on the insecure transport made for tests.
    nodeSecure :: Maybe NodeLayer
  }

-- | What a registered name does with a frame: kind, source, id, payload.
newtype Entity = Entity (Node -> String -> String -> Integer -> ByteString -> IO ())

-- | A node on a transport, with the identity lawspec.edn binds (or a fresh
-- one), talking to any peer: its layer comes from the installed secure
-- network handler (LawSpecNetwork.install). LawSpecNetwork.newNodeWith
-- takes an identity and trusted peers.
newNode :: (NodeTransport t) => t -> IO Node
newNode = newNodeLayered (\transport closed -> secureNetwork >>= \network -> secureLayerFor network transport closed)

-- | A node whose layer the function makes from its transport and closed
-- flag. The in-memory transport made for tests only
-- (insecureTransportForTests) skips the layer, and so the handshake; no
-- other transport can.
newNodeLayered :: (NodeTransport t) => (Transport -> IORef Bool -> IO NodeLayer) -> t -> IO Node
newNodeLayered layered made = do
  closed <- newIORef False
  (transport, secure) <- case nodeLink made of
    Left (InsecureMemoryTransport network name) -> pure (memoryTransport network name, Nothing)
    Right transport -> (\layer -> (transport, Just layer)) <$> layered transport closed
  node <-
    Node transport (transportAddress transport)
      <$> newIORef []
      <*> newIORef []
      <*> newIORef []
      <*> newIORef 0
      <*> pure closed
      <*> pure secure
  transportStart transport (arriveRecord node)
  pure node

arriveRecord :: Node -> ByteString -> IO ()
arriveRecord node record = case nodeSecure node of
  Nothing -> deliverFrame node record
  Just layer -> layerReceive layer record >>= maybe (pure ()) (deliverFrame node)

-- | Sends a frame to the node at target: sealed, or in the clear on the
-- insecure transport made for tests.
transmitFrame :: Node -> String -> ByteString -> IO ()
transmitFrame node target frame = case nodeSecure node of
  Nothing -> transportSend (nodeTransport node) target frame
  Just layer -> layerSend layer target frame

closeNode :: Node -> IO ()
closeNode node = writeIORef (nodeClosed node) True >> transportClose (nodeTransport node)

-- | Passes a frame on to address unchanged, keeping its source.
forwardFrame :: Node -> String -> String -> String -> Integer -> ByteString -> IO ()
forwardFrame node address kind source ident payload =
  ( do
      (target, name) <- splitAddress address
      transmitFrame node target (encodeFrame kind name source ident payload)
  )
    `catch` \(_ :: SomeException) -> pure ()

nextId :: Node -> IO Integer
nextId node = atomicModifyIORef' (nodeIds node) (\i -> (i + 1, i + 1))

sendFrame :: Node -> String -> String -> ByteString -> Integer -> IO ()
sendFrame node address kind payload ident = do
  (target, name) <- splitAddress address
  transmitFrame node target (encodeFrame kind name (nodeAddress node) ident payload)

register :: Node -> String -> Entity -> IO String
register node name entity = do
  if null name || '/' `elem` name then throwIO (ErrorCall (show name ++ " is not a name: use letters, digits and dashes")) else pure ()
  taken <-
    atomicModifyIORef'
      (nodeEntities node)
      ( \es -> case lookup name es of
          Just _ -> (es, True)
          Nothing -> ((name, entity) : es, False)
      )
  if taken then throwIO (ErrorCall (name ++ " is already registered on " ++ nodeAddress node)) else pure ()
  pure (nodeAddress node ++ "/" ++ name)

deliverFrame :: Node -> ByteString -> IO ()
deliverFrame node frame = case decodeFrame frame of
  Left _ -> pure ()
  Right (kind, to, source, ident, payload)
    | kind == "reply" -> do
        slot <- atomicModifyIORef' (nodePending node) (\ps -> (filter ((/= ident) . fst) ps, lookup ident ps))
        forM_ slot (\s -> tryPutMVar s payload)
    | otherwise -> do
        entities <- readIORef (nodeEntities node)
        case lookup to entities of
          Nothing -> if ident /= 0 then replyTo node source ident 3 (utf8Of (map ord ("nothing is registered as " ++ to ++ " on " ++ nodeAddress node))) else pure ()
          Just (Entity receive) -> do
            fresh <-
              if ident == 0
                then pure True
                else do
                  let key = (source, ident)
                  found <-
                    atomicModifyIORef'
                      (nodeSeen node)
                      ( \seen -> case lookup key seen of
                          Just answer -> (seen, Just answer)
                          Nothing -> (take 4000 ((key, Nothing) : seen), Nothing)
                      )
                  case found of
                    Just (Just answer) ->
                      forkIO
                        ( sendFrame node (source ++ "/") "reply" answer ident
                            `catch` \(_ :: SomeException) -> pure ()
                        )
                        >> pure False
                    Just Nothing -> pure False
                    Nothing -> pure True
            -- Handled off the transport's thread, so a slow handler does
            -- not hold up other frames.
            if fresh then () <$ forkIO (receive node kind source ident payload `catch` \(_ :: SomeException) -> pure ()) else pure ()

replyTo :: Node -> String -> Integer -> Word8 -> ByteString -> IO ()
replyTo node source ident status body = do
  let payload = B.cons status body
  atomicModifyIORef' (nodeSeen node) (\seen -> ([(k, if k == (source, ident) then Just payload else a) | (k, a) <- seen], ()))
  sendFrame node (source ++ "/") "reply" payload ident `catch` \(_ :: SomeException) -> pure ()

-- | Sends a request until its reply arrives: (status, body).
request :: Node -> String -> String -> ByteString -> Double -> IO (Word8, ByteString)
request node address kind payload seconds = do
  ident <- nextId node
  slot <- newEmptyMVar
  atomicModifyIORef' (nodePending node) (\ps -> ((ident, slot) : ps, ()))
  start <- getMonotonicTimeNSec
  let deadline = start + round (seconds * 1e9)
      loop = do
        sendFrame node address kind payload ident `catch` \(_ :: SomeException) -> pure ()
        now <- getMonotonicTimeNSec
        let left = if deadline > now then fromIntegral ((deadline - now) `div` 1000) else 0
        got <- timeout (max 1 (min 100000 left)) (readMVar slot)
        case got of
          Just answer -> pure (B.head answer, B.tail answer)
          Nothing -> do
            now' <- getMonotonicTimeNSec
            if now' >= deadline
              then do
                atomicModifyIORef' (nodePending node) (\ps -> (filter ((/= ident) . fst) ps, ()))
                throwIO (Unreachable (address ++ " did not answer within " ++ show seconds ++ "s"))
              else loop
  loop

replyValue :: DataTable -> Descriptor -> (Word8, ByteString) -> IO Scalar
replyValue table d (status, body) = case status of
  0 -> orWire (wireDecode table d body)
  1 -> throwIO (ActorCrashed (toException (ErrorCall message)))
  2 -> throwIO ActorStopped
  _ -> throwIO (Unreachable message)
  where
    message = either (const "") T.unpack (TE.decodeUtf8' body)

encodeAll :: DataTable -> [Descriptor] -> [Scalar] -> Either String BB.Builder
encodeAll table ds vs
  | length ds /= length vs = Left "wrong number of arguments"
  | otherwise = mconcat <$> sequence (zipWith (wirePut table) ds vs)

decodeAll :: DataTable -> [Descriptor] -> ByteString -> Int -> Either String [Scalar]
decodeAll table ds buf pos0 = go ds pos0 []
  where
    go [] p acc = if p /= B.length buf then Left "extra bytes after the arguments" else Right (reverse acc)
    go (d : rest) p acc = do
      (v, p') <- wireGet table d buf p
      go rest p' (v : acc)

-- | A local mailbox that other nodes send to at <address>/name. Each
-- message is acknowledged once it is in the mailbox.
nodeMailbox :: Node -> String -> DataTable -> Descriptor -> IO (Mailbox Scalar)
nodeMailbox node name table d = do
  box <- newMailbox
  _ <-
    register
      node
      name
      ( Entity
          ( \_ kind source ident payload ->
              if kind /= "mail"
                then pure ()
                else do
                  outcome <- case wireDecode table d payload of
                    Left e -> pure (3, "not a message of this mailbox: " ++ e)
                    Right v -> (sendMailbox box v >> pure (0, "")) `catch` \ActorStopped -> pure (2, "the mailbox is closed")
                  if ident /= 0 then replyTo node source ident (fst outcome) (utf8Of (map ord (snd outcome))) else pure ()
          )
      )
  pure box

-- | Sends to a mailbox on another node. A send waits until the mailbox has
-- the message (resending a lost one; the mailbox takes it once), and throws
-- Unreachable after the timeout (seconds), or ActorStopped if it is closed.
data RemoteMailbox = RemoteMailbox Node String DataTable Descriptor Double

remoteMailbox :: Node -> String -> DataTable -> Descriptor -> RemoteMailbox
remoteMailbox node address table d = RemoteMailbox node address table d 5

remoteMailboxWithin :: Node -> String -> DataTable -> Descriptor -> Double -> RemoteMailbox
remoteMailboxWithin = RemoteMailbox

sendRemote :: RemoteMailbox -> Scalar -> IO ()
sendRemote (RemoteMailbox node address table d seconds) v = do
  payload <- orWire (wireEncode table d v)
  answer <- request node address "mail" payload seconds
  if fst answer == 0 then pure () else () <$ replyValue table (DescList [DescAtom "unit"]) answer

-- | A message an actor serves to other nodes: its name, argument and reply
-- descriptors, and the handler on logical values (state first).
type ServedMessage s = (String, [Descriptor], Descriptor, s -> [Scalar] -> IO (Scalar, s))

-- | Lets other nodes call an actor at <address>/name; returns that address.
serveActor :: Node -> String -> Actor s -> DataTable -> [ServedMessage s] -> IO String
serveActor node name actor table messages = register node name (Entity receive)
  where
    receive _ kind source ident payload
      | kind /= "call" = pure ()
      | otherwise = case getText payload 0 of
          Left e -> replyTo node source ident 3 (utf8Of (map ord e))
          Right (message, pos) -> case [m | m@(n, _, _, _) <- messages, n == message] of
            [] -> replyTo node source ident 3 (utf8Of (map ord ("not a message this actor handles: " ++ message)))
            (_, ds, r, handler) : _ -> case decodeAll table ds payload pos of
              Left e -> replyTo node source ident 3 (utf8Of (map ord ("not a message this actor handles: " ++ e)))
              Right args -> do
                outcome <- try (callActor actor (\state -> handler state args))
                case outcome of
                  Right value -> case wireEncode table r value of
                    Right bytes -> replyTo node source ident 0 bytes
                    Left e -> replyTo node source ident 1 (utf8Of (map ord e))
                  Left e -> case fromException e of
                    Just ActorStopped -> replyTo node source ident 2 (utf8Of (map ord "the actor has stopped"))
                    Nothing -> replyTo node source ident 1 (utf8Of (map ord (exceptionText e)))

-- | An actor on another node: each call sends its message and waits for the
-- reply, throwing Unreachable after the timeout (seconds), or what the
-- actor's call threw (ActorCrashed, ActorStopped).
data RemoteActor = RemoteActor Node String DataTable [(String, ([Descriptor], Descriptor))] Double

remoteActor :: Node -> String -> DataTable -> [(String, ([Descriptor], Descriptor))] -> Double -> RemoteActor
remoteActor = RemoteActor

callRemote :: RemoteActor -> String -> [Scalar] -> IO Scalar
callRemote (RemoteActor node address table signatures seconds) message args = case lookup message signatures of
  Nothing -> throwIO (ErrorCall ("no message " ++ message))
  Just (ds, r) -> do
    payload <- build . (textOf message <>) <$> orWire (encodeAll table ds args)
    request node address "call" payload seconds >>= replyValue table r

-- | Lets other nodes evaluate definitions, each by its content hash:
-- (hash, function, argument descriptors, result descriptor).
serveDefinitions :: Node -> DataTable -> [(String, [Scalar] -> IO Scalar, [Descriptor], Descriptor)] -> IO String
serveDefinitions node table definitions = register node "definitions" (Entity receive)
  where
    receive _ kind source ident payload
      | kind /= "eval" = pure ()
      | otherwise = case getText payload 0 of
          Right (digest, pos)
            | ((_, f, ds, r) : _) <- [x | x@(h, _, _, _) <- definitions, h == digest],
              Right args <- decodeAll table ds payload pos -> do
                outcome <- try (f args >>= \v -> evaluate (deepScalar v) >> pure v)
                case outcome of
                  Right value -> either (\e -> replyTo node source ident 1 (utf8Of (map ord e))) (replyTo node source ident 0) (wireEncode table r value)
                  Left e -> replyTo node source ident 1 (utf8Of (map ord (exceptionText e)))
          _ -> replyTo node source ident 3 (utf8Of (map ord "this node has no definition with that content hash"))

-- | Evaluates the definition with this content hash on another node.
evaluateRemote :: Node -> String -> String -> [Scalar] -> [Descriptor] -> Descriptor -> DataTable -> Double -> IO Scalar
evaluateRemote node target digest args ds r table seconds = do
  payload <- build . (textOf digest <>) <$> orWire (encodeAll table ds args)
  request node (target ++ "/definitions") "eval" payload seconds >>= replyValue table r

-- | One end of a channel between nodes. Each value travels in a numbered
-- frame sent again until acknowledged, so loss, duplication and reordering
-- are repaired; a peer silent past the deadline fails the end (PeerFailed).
-- Order is kept within the channel.
--
-- An unused end can move to another node: offerEndpoint gives the address
-- the new node takes it over from (<address>?take=<token>). On a take frame
-- with that token, this end hands its state over (a state frame) and from
-- then on forwards every frame it gets to the new end; the new end tells
-- the peer (a moved frame) so the peer sends to it directly.
data NetEndpoint = NetEndpoint
  { endpointNode :: Node,
    endpointSteps :: [(Bool, Descriptor)],
    endpointTable :: DataTable,
    endpointDeadline :: Double,
    endpointAddress :: IORef String,
    endpointState :: MVar EndpointState,
    endpointInbox :: Chan (Either String ByteString),
    endpointStep :: IORef Int,
    endpointTaken :: MVar (),
    endpointConfirmed :: MVar ()
  }

data EndpointState = EndpointState
  { esPeer :: Maybe String,
    esOut :: Integer,
    -- seq -> (payload, first sent, last sent, body), monotonic nanoseconds.
    esUnacked :: [(Integer, (ByteString, Word64, Word64, ByteString))],
    esExpected :: Integer,
    esEarly :: [(Integer, ByteString)],
    esGone :: Bool,
    esFailure :: String,
    -- Values delivered before the first receive, newest first: what an
    -- unused end hands over when it moves.
    esDelivered :: [ByteString],
    -- Moving: the addresses this end had before (oldest first), the token a
    -- taker must show, where the end went and the state frame it was given,
    -- and, on the new node, the token of the takeover in progress.
    esHistory :: [String],
    esToken :: Maybe String,
    esMovedTo :: Maybe String,
    esHanded :: ByteString,
    esTaking :: Maybe String,
    esTaken :: Bool,
    esAnnouncing :: Bool,
    esAnnouncedAt :: Word64,
    esConfirmed :: Bool
  }

newEndpoint :: Node -> [(Bool, Descriptor)] -> DataTable -> Double -> IO NetEndpoint
newEndpoint node steps table deadline = do
  endpoint <-
    NetEndpoint node steps table deadline
      <$> newIORef ""
      <*> newMVar (EndpointState Nothing 0 [] 0 [] False "" [] [] Nothing Nothing B.empty Nothing False False 0 False)
      <*> newChan
      <*> newIORef 0
      <*> newEmptyMVar
      <*> newEmptyMVar
  _ <- forkIO (resendLoop endpoint deadline)
  pure endpoint

-- | The first end of a channel named name here; its other end is dialed
-- from any node. steps: (sends, descriptor) per step, from this end's side.
listenOn :: Node -> String -> [(Bool, Descriptor)] -> DataTable -> IO NetEndpoint
listenOn node name steps table = do
  endpoint <- newEndpoint node steps table 5
  address <- register node name (Entity (endpointReceive endpoint))
  writeIORef (endpointAddress endpoint) address
  pure endpoint

-- | The second end of the channel listening at address; steps are from
-- this end's side.
dialTo :: Node -> String -> [(Bool, Descriptor)] -> DataTable -> IO NetEndpoint
dialTo node address steps table = do
  endpoint <- newEndpoint node steps table 5
  n <- nextId node
  own <- register node ("end-" ++ show n) (Entity (endpointReceive endpoint))
  writeIORef (endpointAddress endpoint) own
  modifyMVar (endpointState endpoint) (\st -> pure (st {esPeer = Just address}, ()))
  transmit endpoint (-1) (utf8Of (map ord "hello"))
  pure endpoint

-- | Takes over a channel end another node moves here: address is
-- <old address>?take=<token>, as that node offered it. Returns once the
-- end's state has arrived and its peer has been told (or after the
-- deadline; the old node then forwards to the end).
takeFrom :: Node -> String -> [(Bool, Descriptor)] -> DataTable -> IO NetEndpoint
takeFrom node address steps table = do
  endpoint <- newEndpoint node steps table 5
  n <- nextId node
  own <- register node ("end-" ++ show n) (Entity (endpointReceive endpoint))
  writeIORef (endpointAddress endpoint) own
  let (old, query) = break (== '?') address
      token = drop (length "?take=") query
  modifyMVar (endpointState endpoint) (\st -> pure (st {esTaking = Just token}, ()))
  let asking = build (textOf token <> textOf own)
      micros = round (endpointDeadline endpoint * 1e6) :: Int
  start <- getMonotonicTimeNSec
  let giveUp = start + round (endpointDeadline endpoint * 1e9)
      left = do
        now <- getMonotonicTimeNSec
        pure (if giveUp > now then fromIntegral ((giveUp - now) `div` 1000) else 0)
      ask = do
        sendFrame node old "take" asking 0 `catch` \(_ :: SomeException) -> pure ()
        got <- timeout 50000 (readMVar (endpointTaken endpoint))
        case got of
          Just () -> do
            wait <- left
            _ <- timeout (max 0 (min micros wait)) (readMVar (endpointConfirmed endpoint))
            pure ()
          Nothing -> do
            wait <- left
            if wait <= 0
              then do
                modifyMVar (endpointState endpoint) (\st -> pure (st {esTaking = Nothing}, ()))
                failEndpoint endpoint "the node the end came from did not hand it over in time (unreachable)"
              else ask
  ask
  pure endpoint

-- | The address another node takes this unused end over from.
offerEndpoint :: NetEndpoint -> IO String
offerEndpoint endpoint = do
  address <- readIORef (endpointAddress endpoint)
  fresh <- secureToken
  token <-
    modifyMVar
      (endpointState endpoint)
      ( \st -> case esToken st of
          Just t -> pure (st, t)
          Nothing -> pure (st {esToken = Just fresh}, fresh)
      )
  pure (address ++ "?take=" ++ token)

seqBytes :: Integer -> BB.Builder
seqBytes = putVarint . zigzag

getSeq :: ByteString -> Int -> Either String (Integer, Int)
getSeq buf pos = (\(z, p) -> (unzigzag z, p)) <$> getVarint buf pos

putTexts :: [String] -> BB.Builder
putTexts texts = putVarint (toInteger (length texts)) <> foldMap textOf texts

getMany :: (ByteString -> Int -> Either String (a, Int)) -> ByteString -> Int -> Either String ([a], Int)
getMany one buf pos0 = do
  (count, pos1) <- getVarint buf pos0
  let go 0 p acc = Right (reverse acc, p)
      go k p acc = one buf p >>= \(x, p') -> go (k - 1 :: Integer) p' (x : acc)
  go count pos1 []

putNumbered :: [(Integer, ByteString)] -> BB.Builder
putNumbered items =
  let sorted = sortBy (\x y -> compare (fst x) (fst y)) items
   in putVarint (toInteger (length sorted)) <> foldMap (\(s, b) -> seqBytes s <> putBytes b) sorted

getNumbered :: ByteString -> Int -> Either String ([(Integer, ByteString)], Int)
getNumbered =
  getMany
    ( \buf p -> do
        (s, p1) <- getSeq buf p
        (b, p2) <- getBytes buf p1
        pure ((s, b), p2)
    )

framePayload :: NetEndpoint -> Integer -> ByteString -> IO ByteString
framePayload endpoint seqNo body = do
  address <- readIORef (endpointAddress endpoint)
  pure (build (seqBytes seqNo <> textOf address <> BB.byteString body))

transmit :: NetEndpoint -> Integer -> ByteString -> IO ()
transmit endpoint seqNo body = do
  payload <- framePayload endpoint seqNo body
  now <- getMonotonicTimeNSec
  peer <-
    modifyMVar
      (endpointState endpoint)
      ( \st ->
          pure (st {esUnacked = (seqNo, (payload, now, now, body)) : filter ((/= seqNo) . fst) (esUnacked st)}, esPeer st)
      )
  forM_ peer (\p -> sendFrame (endpointNode endpoint) p "chan" payload 0 `catch` \(_ :: SomeException) -> pure ())

resendLoop :: NetEndpoint -> Double -> IO ()
resendLoop endpoint deadline = do
  threadDelay 20000
  closed <- readIORef (nodeClosed (endpointNode endpoint))
  address <- readIORef (endpointAddress endpoint)
  now <- getMonotonicTimeNSec
  (stop, waiting, stale, peer, due, moved) <- modifyMVar (endpointState endpoint) $ \st -> do
    let due = [(s, payload) | (s, (payload, _, lastSent, _)) <- esUnacked st, now - lastSent > 50000000]
        stale = or [now - first > round (deadline * 1e9) | (_, (_, first, lastSent, _)) <- esUnacked st, now - lastSent > 50000000]
        touched = [(s, (payload, first, if any ((== s) . fst) due then now else lastSent, body)) | (s, (payload, first, lastSent, body)) <- esUnacked st]
        announce = esAnnouncing st && esPeer st /= Nothing && not (esConfirmed st) && now - esAnnouncedAt st > 50000000
        moved = if announce then Just (build (putTexts (esHistory st) <> textOf address)) else Nothing
        waiting = esTaking st /= Nothing && not (esTaken st)
        stop = closed || esGone st || esMovedTo st /= Nothing
    if stop || waiting
      then pure (st, (stop, waiting, False, Nothing, [], Nothing))
      else pure (st {esUnacked = touched, esAnnouncedAt = if announce then now else esAnnouncedAt st}, (False, False, stale, esPeer st, due, moved))
  if stop
    then pure ()
    else
      if waiting
        then resendLoop endpoint deadline
        else
          if stale
            then failEndpoint endpoint "the other end did not answer in time (unreachable)"
            else do
              let quietly action = action `catch` \(_ :: SomeException) -> pure ()
              forM_
                peer
                ( \p -> do
                    forM_ moved (\payload -> quietly (sendFrame (endpointNode endpoint) p "moved" payload 0))
                    forM_ due (\(_, payload) -> quietly (sendFrame (endpointNode endpoint) p "chan" payload 0))
                )
              resendLoop endpoint deadline

failEndpoint :: NetEndpoint -> String -> IO ()
failEndpoint endpoint reason = do
  first <-
    modifyMVar
      (endpointState endpoint)
      ( \st ->
          pure (if esGone st then (st, False) else (st {esGone = True, esFailure = reason, esUnacked = []}, True))
      )
  if first then writeChan (endpointInbox endpoint) (Left reason) else pure ()

endpointReceive :: NetEndpoint -> Node -> String -> String -> Integer -> ByteString -> IO ()
endpointReceive endpoint node kind source ident payload
  | kind == "take" = giveEndpoint endpoint payload
  | otherwise = do
      st0 <- readMVar (endpointState endpoint)
      case esMovedTo st0 of
        Just to -> forwardFrame node to kind source ident payload
        Nothing
          | esTaking st0 /= Nothing && not (esTaken st0) ->
              -- Until the state arrives, frames are dropped: their senders
              -- send them again.
              if kind == "state" then installEndpoint endpoint payload else pure ()
          | kind == "ack" -> case getSeq payload 0 of
              Right (seqNo, _) ->
                modifyMVar
                  (endpointState endpoint)
                  ( \st ->
                      pure (st {esUnacked = filter ((/= seqNo) . fst) (esUnacked st)}, ())
                  )
              Left _ -> pure ()
          | kind == "moved" -> peerMoved endpoint payload
          | kind == "moved-ack" -> do
              address <- readIORef (endpointAddress endpoint)
              case getText payload 0 of
                Right (to, _) | to == address -> do
                  modifyMVar (endpointState endpoint) (\st -> pure (st {esConfirmed = True}, ()))
                  () <$ tryPutMVar (endpointConfirmed endpoint) ()
                _ -> pure ()
          | kind /= "chan" -> pure ()
          | otherwise -> case parsed of
              Left _ -> pure ()
              Right (seqNo, sender, body) -> do
                unused <- (== 0) <$> readIORef (endpointStep endpoint)
                forward <- modifyMVar (endpointState endpoint) $ \st -> case esMovedTo st of
                  Just to -> pure (st, Just to)
                  Nothing
                    | seqNo == -1 -> pure (st {esPeer = maybe (Just sender) Just (esPeer st)}, Nothing)
                    | seqNo < esExpected st || any ((== seqNo) . fst) (esEarly st) -> pure (st, Nothing)
                    | otherwise -> do
                        let early = (seqNo, body) : esEarly st
                            collect expected held acc = case lookup expected held of
                              Just b -> collect (expected + 1) (filter ((/= expected) . fst) held) (b : acc)
                              Nothing -> (expected, held, reverse acc)
                            (expected', held', out) = collect (esExpected st) early []
                        mapM_ (writeChan (endpointInbox endpoint) . Right) out
                        pure
                          ( st
                              { esExpected = expected',
                                esEarly = held',
                                esDelivered = if unused then reverse out ++ esDelivered st else []
                              },
                            Nothing
                          )
                case forward of
                  -- Moved meanwhile: the new end acknowledges it.
                  Just to -> forwardFrame node to kind source ident payload
                  Nothing -> sendFrame node sender "ack" (build (seqBytes seqNo)) 0 `catch` \(_ :: SomeException) -> pure ()
  where
    parsed = do
      (seqNo, p1) <- getSeq payload 0
      (sender, p2) <- getText payload p1
      pure (seqNo, sender, B.drop p2 payload)

-- | A take frame: hands the state over once, to the first taker with the
-- token, and answers that taker's repeats with the same state.
giveEndpoint :: NetEndpoint -> ByteString -> IO ()
giveEndpoint endpoint payload = case parsed of
  Left _ -> pure ()
  Right (token, taker) -> do
    address <- readIORef (endpointAddress endpoint)
    handed <- modifyMVar (endpointState endpoint) $ \st ->
      if esToken st /= Just token
        then pure (st, Nothing)
        else case esMovedTo st of
          Just to
            | to /= taker -> pure (st, Nothing)
            | otherwise -> pure (st, Just (esHanded st))
          Nothing -> do
            let state =
                  build
                    ( textOf token
                        <> textOf (esFailure st)
                        <> textOf (maybe "" id (esPeer st))
                        <> putTexts (esHistory st ++ [address])
                        <> seqBytes (esOut st)
                        <> seqBytes (esExpected st)
                        <> putNumbered [(s, body) | (s, (_, _, _, body)) <- esUnacked st]
                        <> putNumbered (esEarly st)
                        <> putVarint (toInteger (length (esDelivered st)))
                        <> foldMap putBytes (reverse (esDelivered st))
                    )
            pure (st {esMovedTo = Just taker, esHanded = state, esUnacked = [], esEarly = []}, Just state)
    forM_ handed (\state -> sendFrame (endpointNode endpoint) taker "state" state 0 `catch` \(_ :: SomeException) -> pure ())
  where
    parsed = do
      (token, p1) <- getText payload 0
      (taker, _) <- getText payload p1
      pure (token, taker)

installEndpoint :: NetEndpoint -> ByteString -> IO ()
installEndpoint endpoint payload = case parsed of
  Left _ -> pure ()
  Right (token, failure, peer, history, out, expected, unacked, early, received) -> do
    now <- getMonotonicTimeNSec
    frames <- mapM (\(s, body) -> (\p -> (s, (p, now, 0, body))) <$> framePayload endpoint s body) unacked
    installed <- modifyMVar (endpointState endpoint) $ \st ->
      if esTaking st /= Just token || esTaken st
        then pure (st, False)
        else do
          mapM_ (writeChan (endpointInbox endpoint) . Right) received
          pure
            ( st
                { esPeer = if null peer then Nothing else Just peer,
                  esHistory = history,
                  esOut = out,
                  esExpected = expected,
                  esUnacked = frames,
                  esEarly = early,
                  esDelivered = reverse received,
                  esAnnouncing = True,
                  esTaken = True
                },
              True
            )
    if installed
      then do
        _ <- tryPutMVar (endpointTaken endpoint) ()
        if null failure then pure () else failEndpoint endpoint failure
      else pure ()
  where
    parsed = do
      (token, p1) <- getText payload 0
      (failure, p2) <- getText payload p1
      (peer, p3) <- getText payload p2
      (history, p4) <- getMany getText payload p3
      (out, p5) <- getSeq payload p4
      (expected, p6) <- getSeq payload p5
      (unacked, p7) <- getNumbered payload p6
      (early, p8) <- getNumbered payload p7
      (received, _) <- getMany getBytes payload p8
      pure (token, failure, peer, history, out, expected, unacked, early, received)

-- | The peer moved: from now on send to its new address.
peerMoved :: NetEndpoint -> ByteString -> IO ()
peerMoved endpoint payload = case parsed of
  Left _ -> pure ()
  Right (history, to) -> do
    known <- modifyMVar (endpointState endpoint) $ \st -> do
      let peer = case esPeer st of
            Nothing -> Just to
            Just p
              | p `elem` history -> Just to
              | otherwise -> Just p
      pure (st {esPeer = peer}, peer == Just to)
    if known
      then sendFrame (endpointNode endpoint) to "moved-ack" (build (textOf to)) 0 `catch` \(_ :: SomeException) -> pure ()
      else pure ()
  where
    parsed = do
      (history, p1) <- getMany getText payload 0
      (to, _) <- getText payload p1
      pure (history, to)

stepDescriptor :: NetEndpoint -> Bool -> IO Descriptor
stepDescriptor endpoint sends = do
  k <- readIORef (endpointStep endpoint)
  if k >= length (endpointSteps endpoint)
    then throwIO (ErrorCall "this channel's protocol has ended")
    else do
      let (stepSends, d) = endpointSteps endpoint !! k
      if stepSends /= sends
        then throwIO (ErrorCall (if stepSends then "this step sends" else "this step receives"))
        else do
          writeIORef (endpointStep endpoint) (k + 1)
          pure d

-- | Sends the next step's value.
endpointSend :: NetEndpoint -> Scalar -> IO ()
endpointSend endpoint value = do
  gone <- esGone <$> readMVar (endpointState endpoint)
  if gone
    then throwIO PeerFailed
    else do
      d <- stepDescriptor endpoint True
      bytes <- orWire (wireEncode (endpointTable endpoint) d value)
      seqNo <- modifyMVar (endpointState endpoint) (\st -> pure (st {esOut = esOut st + 1}, esOut st))
      transmit endpoint seqNo (B.cons 0 bytes)

-- | Receives the next step's value, waiting up to the given microseconds
-- (forever when Nothing); throws PeerFailed when the other end gave up or
-- failed, after what it sent.
endpointReceiveValue :: NetEndpoint -> Maybe Int -> IO Scalar
endpointReceiveValue endpoint micros = do
  d <- stepDescriptor endpoint False
  item <- maybe (Just <$> readChan (endpointInbox endpoint)) (\m -> timeout m (readChan (endpointInbox endpoint))) micros
  case item of
    Nothing -> throwIO (ErrorCall "no message arrived in time")
    Just (Left reason) -> writeChan (endpointInbox endpoint) (Left reason) >> throwIO PeerFailed
    Just (Right body)
      | B.null body || B.head body == 1 -> do
          failEndpoint endpoint "the other end gave up the conversation"
          throwIO PeerFailed
      | otherwise -> orWire (wireDecode (endpointTable endpoint) d (B.tail body))

-- | Gives up: the other end's receives fail after what was sent.
endpointAbandon :: NetEndpoint -> IO ()
endpointAbandon endpoint = do
  seqNo <- modifyMVar (endpointState endpoint) (\st -> pure (st {esOut = esOut st + 1}, esOut st))
  transmit endpoint seqNo (B.singleton 1)

-- | How one step's native value crosses the network: to its logical value
-- and back, given the network end it travels on. A step that sends a channel
-- end moves or relays it (endConversion); any other converts with its codec.
type Conversion = (NetEndpoint -> Dynamic -> IO Scalar, NetEndpoint -> Scalar -> IO Dynamic)

-- | A channel side over a network end, converting each step's native value
-- (in order) with the given conversions, for typed sessions.
netChannelSide :: NetEndpoint -> [Conversion] -> IO ChannelSide
netChannelSide endpoint conversions = do
  step <- newIORef (0 :: Int)
  let conversionAt = do
        k <- atomicModifyIORef' step (\i -> (i + 1, i))
        if k < length conversions then pure (conversions !! k) else throwIO (ErrorCall "this channel's protocol has ended")
  pure
    ChannelSide
      { sideSend = \dynamic -> do
          (toLogical, _) <- conversionAt
          toLogical endpoint dynamic >>= endpointSend endpoint,
        sideReceive = do
          (_, toNative') <- conversionAt
          value <- endpointReceiveValue endpoint Nothing
          toNative' endpoint value,
        sideAbandon = endpointAbandon endpoint,
        sideHandOver = do
          k <- readIORef step
          if k == 0 then Just <$> offerEndpoint endpoint else pure Nothing
      }

-- | A step's conversion for netChannelSide, from its codec's encode and
-- decode.
conversion :: forall a. (Typeable a) => (a -> Either String Scalar) -> (Scalar -> Either String a) -> Conversion
conversion toLogical fromLogical =
  ( \_ dynamic ->
      either
        (throwIO . ErrorCall)
        pure
        ( maybe
            ( Left
                ( "a session sent "
                    ++ show (dynTypeRep dynamic)
                    ++ " where it expected "
                    ++ show (typeRep (Proxy :: Proxy a))
                )
            )
            toLogical
            (fromDynamic dynamic)
        ),
    \_ value -> either (throwIO . ErrorCall) (pure . toDyn) (fromLogical value)
  )

-- | A step that sends another protocol's first end between nodes. An end
-- that is itself between nodes moves to the receiver, which takes it over
-- (the text sent is <address>?take=<token>). A local end stays on the
-- sending node, and a relay there (named relay-<n>) passes each of its
-- steps between it and the receiver, which dials the relay's address; a
-- failure on either side gives up the other. wire is that protocol's steps
-- and conversions, from its first end; unwrap and wrap convert between its
-- start type and a SessionEnd.
endConversion ::
  forall end.
  (Typeable end) =>
  (end -> SessionEnd) ->
  (SessionEnd -> end) ->
  ([(Bool, Descriptor)], [Conversion]) ->
  Conversion
endConversion unwrap wrap (steps, conversions) = (sending, receiving)
  where
    sending endpoint dynamic = case fromDynamic dynamic of
      Nothing ->
        throwIO
          ( ErrorCall
              ( "a session sent "
                  ++ show (dynTypeRep dynamic)
                  ++ " where it expected "
                  ++ show (typeRep (Proxy :: Proxy end))
              )
          )
      Just end -> do
        side <- useEnd (unwrap end)
        handed <- sideHandOver side
        maybe (relayFrom endpoint side) (pure . textScalar) handed
    relayFrom endpoint side = do
      let node = endpointNode endpoint
      n <- nextId node
      relay <- listenOn node ("relay-" ++ show n) [(not s, d) | (s, d) <- steps] (endpointTable endpoint)
      relayed <- netChannelSide relay conversions
      let pump =
            forM_
              steps
              ( \(sends, _) ->
                  if sends then sideReceive relayed >>= sideSend side else sideReceive side >>= sideSend relayed
              )
          quietly action = action `catch` \(_ :: SomeException) -> pure ()
      _ <- forkIO (pump `catch` \(_ :: SomeException) -> quietly (sideAbandon side) >> quietly (sideAbandon relayed))
      textScalar <$> readIORef (endpointAddress relay)
    receiving endpoint value = case value of
      SSequence _ cps -> do
        let address = map chr cps
            open = if "?take=" `isInfixOf` address then takeFrom else dialTo
        remote <- open (endpointNode endpoint) address steps (endpointTable endpoint)
        side <- netChannelSide remote conversions
        toDyn . wrap <$> sessionEnd side
      _ -> throwIO (ErrorCall "a channel end's address is not text")

-- Abilities (docs/explanation/abilities.md). Handlers travel with the symbol
-- context that generated code passes to every definition: that context is
-- the evidence of evidence-passing compilation. A law installs one handler
-- per ability (a record of IO operations); a performed operation finds the
-- handler of its ability with handlerOf and runs with performIO. The Fail
-- ability's handlers abort, so raise throws a Failure and attempt catches it.

-- | A handler installed for an ability, with its calls when it records
-- them, and whether it is the real clock (lawspec.time's default Clock
-- handler: workflows and mailboxes then wait in real time under it).
data Installed = Installed String Dynamic (Maybe Calls) Bool

-- | The calls a recording handler has seen.
newtype Calls = Calls (IORef [(String, [Scalar])])

newCalls :: IO Calls
newCalls = Calls <$> newIORef []

recordCall :: Calls -> String -> [Scalar] -> IO ()
recordCall (Calls ref) operation arguments = atomicModifyIORef' ref (\calls -> (calls ++ [(operation, arguments)], ()))

-- | A handler clause's codec and evaluation errors, as IO errors.
runClause :: Either String a -> IO a
runClause = either (throwIO . ErrorCall) pure

installed :: (Typeable h) => String -> h -> Installed
installed key handler = Installed key (toDyn handler) Nothing False

-- | lawspec.time's default Clock handler, installed as the real clock: the
-- generated tests install it so. Every other Clock handler is virtual.
installedRealClock :: (Typeable h) => String -> h -> Installed
installedRealClock key handler = Installed key (toDyn handler) Nothing True

installedRecording :: (Typeable h) => String -> (h, Calls) -> Installed
installedRecording key (handler, calls) = Installed key (toDyn handler) (Just calls) False

{-# NOINLINE handlerTable #-}
handlerTable :: IORef [(Unique, [Installed])]
handlerTable = unsafePerformIO (newIORef [])

installHandlers :: SymbolContext -> [Installed] -> IO ()
installHandlers (SymbolContext unique) handlers =
  atomicModifyIORef'
    handlerTable
    (\table -> ((unique, handlers ++ maybe [] id (lookup unique table)) : filter ((/= unique) . fst) table, ()))

installedFor :: SymbolContext -> String -> Installed
installedFor (SymbolContext unique) key = unsafePerformIO $ do
  table <- readIORef handlerTable
  case [i | Just handlers <- [lookup unique table], i@(Installed k _ _ _) <- handlers, k == key] of
    i : _ -> pure i
    [] -> throwIO (ErrorCall ("no handler for the ability " ++ key ++ ": a law names one with `using`, or runs under each lawful handler"))
{-# NOINLINE installedFor #-}

-- | The handler installed for an ability, at the type its operation needs.
handlerOf :: forall h. (Typeable h) => SymbolContext -> String -> h
handlerOf symbols key = case installedFor symbols key of
  Installed _ value _ _ -> maybe (error ("the handler for " ++ key ++ " is a " ++ show (dynTypeRep value) ++ ", not a " ++ show (typeRep (Proxy :: Proxy h)))) id (fromDynamic value)

-- | An operation's result, where generated code needs a value.
performIO :: IO a -> a
performIO = unsafePerformIO
{-# NOINLINE performIO #-}

-- | A failure raised with the Fail ability.
data Failure = Failure String Scalar deriving (Show)

instance Exception Failure

raiseFailure :: String -> Scalar -> a
raiseFailure ability value = throw' (Failure ability value)
  where
    throw' failure = unsafePerformIO (throwIO failure)

-- | Right of the body, or Left of the failure it raised with this ability.
attempt :: String -> Scalar -> (Scalar -> Scalar) -> (Scalar -> Scalar) -> Scalar
attempt ability body right left = unsafePerformIO $ do
  outcome <- try (evaluate (forceScalar body `seq` body))
  case outcome of
    Right value -> pure (right value)
    Left failure@(Failure raised value)
      | raised == ability -> pure (left value)
      | otherwise -> throwIO failure
{-# NOINLINE attempt #-}

-- | How many times a recording handler saw an operation (with arguments).
countCalls :: SymbolContext -> String -> String -> Maybe ([Scalar] -> Bool) -> Scalar
countCalls symbols key operation matches = unsafePerformIO $ case installedFor symbols key of
  Installed _ _ (Just (Calls ref)) _ -> do
    calls <- readIORef ref
    pure (SInteger "Int64" (fromIntegral (length [() | (name, arguments) <- calls, name == operation, maybe True ($ arguments) matches])))
  _ -> throwIO (ErrorCall "calls of needs a recording handler: `using recording`")
{-# NOINLINE countCalls #-}

-- | A result once its arguments are evaluated in full: a native call's
-- arguments are checked before it runs, whether or not it reads them.
forcing :: [Scalar] -> a -> a
forcing values result = foldr (seq . forceScalar) result values

-- | let x = e in body: e runs first, once.
letIn :: Scalar -> (Scalar -> Scalar) -> Scalar
letIn value body = forceScalar value `seq` body value

-- | handle e with h end: the body runs with these handlers installed, then
-- the ones they replaced come back.
withHandlers :: SymbolContext -> IO [Installed] -> (() -> Scalar) -> Scalar
withHandlers symbols@(SymbolContext unique) make body = unsafePerformIO $ do
  before <- readIORef handlerTable
  handlers <- make
  installHandlers symbols handlers
  let restore =
        atomicModifyIORef'
          handlerTable
          ( \table ->
              (maybe id (\previous -> ((unique, previous) :)) (lookup unique before) (filter ((/= unique) . fst) table), ())
          )
  ( do
      value <- evaluate (body ())
      _ <- evaluate (forceScalar value)
      pure value
    )
    `finally` restore
{-# NOINLINE withHandlers #-}

-- | What native code (an adapter, or a production handler) throws to fail
-- with a value of the failure type its signature names: throwIO (LS.Fail v)
-- for `fails with E`, v a native E.
data Fail = forall a. (Typeable a, Show a) => Fail a

instance Show Fail where
  show (Fail value) = "failed with " ++ show value

instance Exception Fail

-- | A native exception lawspec.edn maps to a failure.
newtype MappedFailure = MappedFailure (SomeException -> Maybe Scalar)

mappedFailure :: (Exception e) => (e -> Scalar) -> MappedFailure
mappedFailure make = MappedFailure (fmap make . fromException)

-- | Native code that may fail: a Fail it throws (with a native E), or an
-- exception lawspec.edn maps, becomes a failure of the ability.
nativeFailures :: forall e. (Typeable e) => String -> (e -> Scalar) -> (() -> Scalar) -> [MappedFailure] -> Scalar
nativeFailures ability convert body mapped = unsafePerformIO $ do
  outcome <- try (do value <- evaluate (body ()); _ <- evaluate (forceScalar value); pure value)
  case outcome of
    Right value -> pure value
    Left problem -> case fromException problem of
      Just (Fail native) | Just value <- cast native -> throwIO (Failure ability (convert (value :: e)))
      _ -> case [scalar | MappedFailure make <- mapped, Just scalar <- [make problem]] of
        scalar : _ -> throwIO (Failure ability scalar)
        [] -> throwIO problem
{-# NOINLINE nativeFailures #-}

-- | A Pair's two fields: a stateful handler clause's result and next state.
pairFields :: Scalar -> (Scalar, Scalar)
pairFields (SData _ [result, next]) = (result, next)
pairFields _ = error "a handler clause must give Pair result state"

-- | Unicode White_Space, the same set on every target.
textWhiteSpace :: Int -> Bool
textWhiteSpace point =
  (point >= 0x09 && point <= 0x0D)
    || point == 0x20
    || point == 0x85
    || point == 0xA0
    || point == 0x1680
    || (point >= 0x2000 && point <= 0x200A)
    || point == 0x2028
    || point == 0x2029
    || point == 0x202F
    || point == 0x205F
    || point == 0x3000

splitText :: [Int] -> [Int] -> [[Int]]
splitText [] text = [text]
splitText separator text = go [] text
  where
    size = length separator
    go piece rest
      | length rest >= size && take size rest == separator = reverse piece : go [] (drop size rest)
      | otherwise = case rest of
          [] -> [reverse piece]
          point : more -> go (point : piece) more

trimText :: [Int] -> [Int]
trimText = reverse . dropWhile textWhiteSpace . reverse . dropWhile textWhiteSpace

-- BLAKE3 (the BLAKE3 specification, section 2) with its default 32-byte
-- output: the hash, the keyed hash and key derivation, written from the
-- specification and its reference implementation (CC0 1.0 or Apache-2.0).
-- One thread, no SIMD; the official test vectors check every mode (the
-- contracts-digest acceptance suite).
-- Source: https://github.com/BLAKE3-team/BLAKE3, vectors at commit
-- ae3e8e6b3a5ae3190ca5d62820789b17886a0038; CC0 1.0 or Apache-2.0. ref:DEC-blake3-port
blake3Iv :: [Word32]
blake3Iv = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]

blake3ChunkStart, blake3ChunkEnd, blake3Parent, blake3Root, blake3KeyedHash, blake3DeriveKeyContext, blake3DeriveKeyMaterial :: Word32
blake3ChunkStart = 1
blake3ChunkEnd = 2
blake3Parent = 4
blake3Root = 8
blake3KeyedHash = 16
blake3DeriveKeyContext = 32
blake3DeriveKeyMaterial = 64

-- | Sixteen little-endian words of a block, zero padded to 64 bytes.
blake3Words :: [Word8] -> [Word32]
blake3Words block = go (take 64 (block ++ replicate 64 0))
  where
    go (a : b : c : d : rest) =
      (fromIntegral a .|. (fromIntegral b `shiftL` 8) .|. (fromIntegral c `shiftL` 16) .|. (fromIntegral d `shiftL` 24)) : go rest
    go _ = []

-- | The first eight words of BLAKE3's compression: a chaining value.
blake3Compress :: [Word32] -> [Word32] -> Word64 -> Word32 -> Word32 -> [Word32]
blake3Compress cv block counter size flags =
  zipWith xor (take 8 final) (drop 8 final)
  where
    start = cv ++ take 4 blake3Iv ++ [fromIntegral counter, fromIntegral (counter `shiftR` 32), size, flags]
    final = fst (foldl (\(state, m) _ -> (blake3Round state m, map (m !!) schedule)) (start, block) [1 .. 7 :: Int])
    schedule = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8]

-- | One round: the four columns, then the four diagonals.
blake3Round :: [Word32] -> [Word32] -> [Word32]
blake3Round state m = case state of
  [s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11, s12, s13, s14, s15] ->
    let (a0, a4, a8, a12) = blake3Mix s0 s4 s8 s12 (m !! 0) (m !! 1)
        (a1, a5, a9, a13) = blake3Mix s1 s5 s9 s13 (m !! 2) (m !! 3)
        (a2, a6, a10, a14) = blake3Mix s2 s6 s10 s14 (m !! 4) (m !! 5)
        (a3, a7, a11, a15) = blake3Mix s3 s7 s11 s15 (m !! 6) (m !! 7)
        (b0, b5, b10, b15) = blake3Mix a0 a5 a10 a15 (m !! 8) (m !! 9)
        (b1, b6, b11, b12) = blake3Mix a1 a6 a11 a12 (m !! 10) (m !! 11)
        (b2, b7, b8, b13) = blake3Mix a2 a7 a8 a13 (m !! 12) (m !! 13)
        (b3, b4, b9, b14) = blake3Mix a3 a4 a9 a14 (m !! 14) (m !! 15)
     in b0 `seq` [b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15]
  _ -> state

blake3Mix :: Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> Word32 -> (Word32, Word32, Word32, Word32)
blake3Mix a0 b0 c0 d0 x y =
  let a1 = a0 + b0 + x
      d1 = rotateR (d0 `xor` a1) 16
      c1 = c0 + d1
      b1 = rotateR (b0 `xor` c1) 12
      a2 = a1 + b1 + y
      d2 = rotateR (d1 `xor` a2) 8
      c2 = c1 + d2
      b2 = rotateR (b1 `xor` c2) 7
   in a2 `seq` b2 `seq` c2 `seq` d2 `seq` (a2, b2, c2, d2)

-- | A chunk's chaining value; its last block carries the extra flags.
blake3Chunk :: [Word32] -> Word32 -> [Word8] -> Word64 -> Word32 -> [Word32]
blake3Chunk key mode chunk index lastFlags = go key chunk (mode .|. blake3ChunkStart)
  where
    go cv rest flags
      | length (take 65 rest) > 64 =
          let next = blake3Compress cv (blake3Words (take 64 rest)) index 64 flags
           in sum next `seq` go next (drop 64 rest) mode
      | otherwise = blake3Compress cv (blake3Words rest) index (fromIntegral (length rest)) (flags .|. blake3ChunkEnd .|. lastFlags)

-- | The 32-byte output from a key of eight words and a mode's flag: the
-- initial value and no flag hash, a key and KEYED_HASH hash under the key,
-- and the two DERIVE_KEY flags derive a key. The chunks are merged as the
-- reference implementation merges them: a stack of subtree chaining values,
-- one subtree closed per trailing zero of the chunk count.
blake3Digest :: [Word32] -> Word32 -> [Word8] -> [Word8]
blake3Digest key mode octets = concatMap littleEndian (go [] 0 octets)
  where
    parent left right flags = blake3Compress key (left ++ right) 0 64 (mode .|. blake3Parent .|. flags)
    go stack index rest
      | length (take 1025 rest) > 1024 =
          let cv = blake3Chunk key mode (take 1024 rest) index 0
           in go (merge stack cv (index + 1)) (index + 1) (drop 1024 rest)
      | otherwise = case stack of
          [] -> blake3Chunk key mode rest index blake3Root
          _ -> finish stack (blake3Chunk key mode rest index 0)
    merge (left : below) cv total | even total = merge below (parent left cv 0) (total `div` 2)
    merge stack cv _ = cv : stack
    finish [left] cv = parent left cv blake3Root
    finish (left : below) cv = finish below (parent left cv 0)
    finish [] cv = cv
    littleEndian word = [fromIntegral (word `shiftR` shift) | shift <- [0, 8, 16, 24]]

-- | The 32-byte BLAKE3 hash of some bytes: LawSpec's blake3.
blake3 :: [Word8] -> [Word8]
blake3 = blake3Digest blake3Iv 0

-- | The 32-byte BLAKE3 keyed hash under a key of 32 bytes: LawSpec's
-- blake3Keyed.
blake3Keyed :: [Word8] -> [Word8] -> [Word8]
blake3Keyed key = blake3Digest (take 8 (blake3Words key)) blake3KeyedHash

-- | The 32 bytes BLAKE3 derives from some key material in a context, whose
-- bytes are a text's UTF-8: LawSpec's blake3DeriveKey.
blake3DeriveKey :: [Word8] -> [Word8] -> [Word8]
blake3DeriveKey context =
  blake3Digest (take 8 (blake3Words (blake3Digest blake3Iv blake3DeriveKeyContext context))) blake3DeriveKeyMaterial

blake3Scalar :: [Word8] -> Scalar
blake3Scalar octets = SSequence "Bytes" (map fromIntegral octets)

-- | The text without the code points up to U+0020 at its two ends.
-- | The UTF-16 units of a code point: two, a surrogate pair, above U+FFFF.
utf16Units :: Int -> [Int]
utf16Units c
  | c < 0x10000 = [c]
  | otherwise = let p = c - 0x10000 in [0xD800 + p `div` 0x400, 0xDC00 + p `mod` 0x400]

trimAsciiControlText :: [Int] -> [Int]
trimAsciiControlText = reverse . dropWhile (<= 0x20) . reverse . dropWhile (<= 0x20)

-- | Unicode 17.0.0 full default case folding (CaseFolding.txt, statuses C and F), the
-- mapping prelude.caseFold applies: "code:folded" pairs in hex, the folded code points
-- separated by spaces. test/RestrictionCaseFoldSpec.hs checks that every runtime's copy
-- is the pinned file's. ref:DEC-restriction-case-fold
caseFoldTable :: String
caseFoldTable =
  concat
    [ "41:61;42:62;43:63;44:64;45:65;46:66;47:67;48:68;49:69;4a:6a;",
      "4b:6b;4c:6c;4d:6d;4e:6e;4f:6f;50:70;51:71;52:72;53:73;54:74;",
      "55:75;56:76;57:77;58:78;59:79;5a:7a;b5:3bc;c0:e0;c1:e1;c2:e2;",
      "c3:e3;c4:e4;c5:e5;c6:e6;c7:e7;c8:e8;c9:e9;ca:ea;cb:eb;cc:ec;",
      "cd:ed;ce:ee;cf:ef;d0:f0;d1:f1;d2:f2;d3:f3;d4:f4;d5:f5;d6:f6;",
      "d8:f8;d9:f9;da:fa;db:fb;dc:fc;dd:fd;de:fe;df:73 73;100:101;",
      "102:103;104:105;106:107;108:109;10a:10b;10c:10d;10e:10f;110:111;",
      "112:113;114:115;116:117;118:119;11a:11b;11c:11d;11e:11f;120:121;",
      "122:123;124:125;126:127;128:129;12a:12b;12c:12d;12e:12f;",
      "130:69 307;132:133;134:135;136:137;139:13a;13b:13c;13d:13e;",
      "13f:140;141:142;143:144;145:146;147:148;149:2bc 6e;14a:14b;",
      "14c:14d;14e:14f;150:151;152:153;154:155;156:157;158:159;15a:15b;",
      "15c:15d;15e:15f;160:161;162:163;164:165;166:167;168:169;16a:16b;",
      "16c:16d;16e:16f;170:171;172:173;174:175;176:177;178:ff;179:17a;",
      "17b:17c;17d:17e;17f:73;181:253;182:183;184:185;186:254;187:188;",
      "189:256;18a:257;18b:18c;18e:1dd;18f:259;190:25b;191:192;193:260;",
      "194:263;196:269;197:268;198:199;19c:26f;19d:272;19f:275;1a0:1a1;",
      "1a2:1a3;1a4:1a5;1a6:280;1a7:1a8;1a9:283;1ac:1ad;1ae:288;1af:1b0;",
      "1b1:28a;1b2:28b;1b3:1b4;1b5:1b6;1b7:292;1b8:1b9;1bc:1bd;1c4:1c6;",
      "1c5:1c6;1c7:1c9;1c8:1c9;1ca:1cc;1cb:1cc;1cd:1ce;1cf:1d0;1d1:1d2;",
      "1d3:1d4;1d5:1d6;1d7:1d8;1d9:1da;1db:1dc;1de:1df;1e0:1e1;1e2:1e3;",
      "1e4:1e5;1e6:1e7;1e8:1e9;1ea:1eb;1ec:1ed;1ee:1ef;1f0:6a 30c;",
      "1f1:1f3;1f2:1f3;1f4:1f5;1f6:195;1f7:1bf;1f8:1f9;1fa:1fb;1fc:1fd;",
      "1fe:1ff;200:201;202:203;204:205;206:207;208:209;20a:20b;20c:20d;",
      "20e:20f;210:211;212:213;214:215;216:217;218:219;21a:21b;21c:21d;",
      "21e:21f;220:19e;222:223;224:225;226:227;228:229;22a:22b;22c:22d;",
      "22e:22f;230:231;232:233;23a:2c65;23b:23c;23d:19a;23e:2c66;",
      "241:242;243:180;244:289;245:28c;246:247;248:249;24a:24b;24c:24d;",
      "24e:24f;345:3b9;370:371;372:373;376:377;37f:3f3;386:3ac;388:3ad;",
      "389:3ae;38a:3af;38c:3cc;38e:3cd;38f:3ce;390:3b9 308 301;391:3b1;",
      "392:3b2;393:3b3;394:3b4;395:3b5;396:3b6;397:3b7;398:3b8;399:3b9;",
      "39a:3ba;39b:3bb;39c:3bc;39d:3bd;39e:3be;39f:3bf;3a0:3c0;3a1:3c1;",
      "3a3:3c3;3a4:3c4;3a5:3c5;3a6:3c6;3a7:3c7;3a8:3c8;3a9:3c9;3aa:3ca;",
      "3ab:3cb;3b0:3c5 308 301;3c2:3c3;3cf:3d7;3d0:3b2;3d1:3b8;3d5:3c6;",
      "3d6:3c0;3d8:3d9;3da:3db;3dc:3dd;3de:3df;3e0:3e1;3e2:3e3;3e4:3e5;",
      "3e6:3e7;3e8:3e9;3ea:3eb;3ec:3ed;3ee:3ef;3f0:3ba;3f1:3c1;3f4:3b8;",
      "3f5:3b5;3f7:3f8;3f9:3f2;3fa:3fb;3fd:37b;3fe:37c;3ff:37d;400:450;",
      "401:451;402:452;403:453;404:454;405:455;406:456;407:457;408:458;",
      "409:459;40a:45a;40b:45b;40c:45c;40d:45d;40e:45e;40f:45f;410:430;",
      "411:431;412:432;413:433;414:434;415:435;416:436;417:437;418:438;",
      "419:439;41a:43a;41b:43b;41c:43c;41d:43d;41e:43e;41f:43f;420:440;",
      "421:441;422:442;423:443;424:444;425:445;426:446;427:447;428:448;",
      "429:449;42a:44a;42b:44b;42c:44c;42d:44d;42e:44e;42f:44f;460:461;",
      "462:463;464:465;466:467;468:469;46a:46b;46c:46d;46e:46f;470:471;",
      "472:473;474:475;476:477;478:479;47a:47b;47c:47d;47e:47f;480:481;",
      "48a:48b;48c:48d;48e:48f;490:491;492:493;494:495;496:497;498:499;",
      "49a:49b;49c:49d;49e:49f;4a0:4a1;4a2:4a3;4a4:4a5;4a6:4a7;4a8:4a9;",
      "4aa:4ab;4ac:4ad;4ae:4af;4b0:4b1;4b2:4b3;4b4:4b5;4b6:4b7;4b8:4b9;",
      "4ba:4bb;4bc:4bd;4be:4bf;4c0:4cf;4c1:4c2;4c3:4c4;4c5:4c6;4c7:4c8;",
      "4c9:4ca;4cb:4cc;4cd:4ce;4d0:4d1;4d2:4d3;4d4:4d5;4d6:4d7;4d8:4d9;",
      "4da:4db;4dc:4dd;4de:4df;4e0:4e1;4e2:4e3;4e4:4e5;4e6:4e7;4e8:4e9;",
      "4ea:4eb;4ec:4ed;4ee:4ef;4f0:4f1;4f2:4f3;4f4:4f5;4f6:4f7;4f8:4f9;",
      "4fa:4fb;4fc:4fd;4fe:4ff;500:501;502:503;504:505;506:507;508:509;",
      "50a:50b;50c:50d;50e:50f;510:511;512:513;514:515;516:517;518:519;",
      "51a:51b;51c:51d;51e:51f;520:521;522:523;524:525;526:527;528:529;",
      "52a:52b;52c:52d;52e:52f;531:561;532:562;533:563;534:564;535:565;",
      "536:566;537:567;538:568;539:569;53a:56a;53b:56b;53c:56c;53d:56d;",
      "53e:56e;53f:56f;540:570;541:571;542:572;543:573;544:574;545:575;",
      "546:576;547:577;548:578;549:579;54a:57a;54b:57b;54c:57c;54d:57d;",
      "54e:57e;54f:57f;550:580;551:581;552:582;553:583;554:584;555:585;",
      "556:586;587:565 582;10a0:2d00;10a1:2d01;10a2:2d02;10a3:2d03;",
      "10a4:2d04;10a5:2d05;10a6:2d06;10a7:2d07;10a8:2d08;10a9:2d09;",
      "10aa:2d0a;10ab:2d0b;10ac:2d0c;10ad:2d0d;10ae:2d0e;10af:2d0f;",
      "10b0:2d10;10b1:2d11;10b2:2d12;10b3:2d13;10b4:2d14;10b5:2d15;",
      "10b6:2d16;10b7:2d17;10b8:2d18;10b9:2d19;10ba:2d1a;10bb:2d1b;",
      "10bc:2d1c;10bd:2d1d;10be:2d1e;10bf:2d1f;10c0:2d20;10c1:2d21;",
      "10c2:2d22;10c3:2d23;10c4:2d24;10c5:2d25;10c7:2d27;10cd:2d2d;",
      "13f8:13f0;13f9:13f1;13fa:13f2;13fb:13f3;13fc:13f4;13fd:13f5;",
      "1c80:432;1c81:434;1c82:43e;1c83:441;1c84:442;1c85:442;1c86:44a;",
      "1c87:463;1c88:a64b;1c89:1c8a;1c90:10d0;1c91:10d1;1c92:10d2;",
      "1c93:10d3;1c94:10d4;1c95:10d5;1c96:10d6;1c97:10d7;1c98:10d8;",
      "1c99:10d9;1c9a:10da;1c9b:10db;1c9c:10dc;1c9d:10dd;1c9e:10de;",
      "1c9f:10df;1ca0:10e0;1ca1:10e1;1ca2:10e2;1ca3:10e3;1ca4:10e4;",
      "1ca5:10e5;1ca6:10e6;1ca7:10e7;1ca8:10e8;1ca9:10e9;1caa:10ea;",
      "1cab:10eb;1cac:10ec;1cad:10ed;1cae:10ee;1caf:10ef;1cb0:10f0;",
      "1cb1:10f1;1cb2:10f2;1cb3:10f3;1cb4:10f4;1cb5:10f5;1cb6:10f6;",
      "1cb7:10f7;1cb8:10f8;1cb9:10f9;1cba:10fa;1cbd:10fd;1cbe:10fe;",
      "1cbf:10ff;1e00:1e01;1e02:1e03;1e04:1e05;1e06:1e07;1e08:1e09;",
      "1e0a:1e0b;1e0c:1e0d;1e0e:1e0f;1e10:1e11;1e12:1e13;1e14:1e15;",
      "1e16:1e17;1e18:1e19;1e1a:1e1b;1e1c:1e1d;1e1e:1e1f;1e20:1e21;",
      "1e22:1e23;1e24:1e25;1e26:1e27;1e28:1e29;1e2a:1e2b;1e2c:1e2d;",
      "1e2e:1e2f;1e30:1e31;1e32:1e33;1e34:1e35;1e36:1e37;1e38:1e39;",
      "1e3a:1e3b;1e3c:1e3d;1e3e:1e3f;1e40:1e41;1e42:1e43;1e44:1e45;",
      "1e46:1e47;1e48:1e49;1e4a:1e4b;1e4c:1e4d;1e4e:1e4f;1e50:1e51;",
      "1e52:1e53;1e54:1e55;1e56:1e57;1e58:1e59;1e5a:1e5b;1e5c:1e5d;",
      "1e5e:1e5f;1e60:1e61;1e62:1e63;1e64:1e65;1e66:1e67;1e68:1e69;",
      "1e6a:1e6b;1e6c:1e6d;1e6e:1e6f;1e70:1e71;1e72:1e73;1e74:1e75;",
      "1e76:1e77;1e78:1e79;1e7a:1e7b;1e7c:1e7d;1e7e:1e7f;1e80:1e81;",
      "1e82:1e83;1e84:1e85;1e86:1e87;1e88:1e89;1e8a:1e8b;1e8c:1e8d;",
      "1e8e:1e8f;1e90:1e91;1e92:1e93;1e94:1e95;1e96:68 331;1e97:74 308;",
      "1e98:77 30a;1e99:79 30a;1e9a:61 2be;1e9b:1e61;1e9e:73 73;",
      "1ea0:1ea1;1ea2:1ea3;1ea4:1ea5;1ea6:1ea7;1ea8:1ea9;1eaa:1eab;",
      "1eac:1ead;1eae:1eaf;1eb0:1eb1;1eb2:1eb3;1eb4:1eb5;1eb6:1eb7;",
      "1eb8:1eb9;1eba:1ebb;1ebc:1ebd;1ebe:1ebf;1ec0:1ec1;1ec2:1ec3;",
      "1ec4:1ec5;1ec6:1ec7;1ec8:1ec9;1eca:1ecb;1ecc:1ecd;1ece:1ecf;",
      "1ed0:1ed1;1ed2:1ed3;1ed4:1ed5;1ed6:1ed7;1ed8:1ed9;1eda:1edb;",
      "1edc:1edd;1ede:1edf;1ee0:1ee1;1ee2:1ee3;1ee4:1ee5;1ee6:1ee7;",
      "1ee8:1ee9;1eea:1eeb;1eec:1eed;1eee:1eef;1ef0:1ef1;1ef2:1ef3;",
      "1ef4:1ef5;1ef6:1ef7;1ef8:1ef9;1efa:1efb;1efc:1efd;1efe:1eff;",
      "1f08:1f00;1f09:1f01;1f0a:1f02;1f0b:1f03;1f0c:1f04;1f0d:1f05;",
      "1f0e:1f06;1f0f:1f07;1f18:1f10;1f19:1f11;1f1a:1f12;1f1b:1f13;",
      "1f1c:1f14;1f1d:1f15;1f28:1f20;1f29:1f21;1f2a:1f22;1f2b:1f23;",
      "1f2c:1f24;1f2d:1f25;1f2e:1f26;1f2f:1f27;1f38:1f30;1f39:1f31;",
      "1f3a:1f32;1f3b:1f33;1f3c:1f34;1f3d:1f35;1f3e:1f36;1f3f:1f37;",
      "1f48:1f40;1f49:1f41;1f4a:1f42;1f4b:1f43;1f4c:1f44;1f4d:1f45;",
      "1f50:3c5 313;1f52:3c5 313 300;1f54:3c5 313 301;1f56:3c5 313 342;",
      "1f59:1f51;1f5b:1f53;1f5d:1f55;1f5f:1f57;1f68:1f60;1f69:1f61;",
      "1f6a:1f62;1f6b:1f63;1f6c:1f64;1f6d:1f65;1f6e:1f66;1f6f:1f67;",
      "1f80:1f00 3b9;1f81:1f01 3b9;1f82:1f02 3b9;1f83:1f03 3b9;",
      "1f84:1f04 3b9;1f85:1f05 3b9;1f86:1f06 3b9;1f87:1f07 3b9;",
      "1f88:1f00 3b9;1f89:1f01 3b9;1f8a:1f02 3b9;1f8b:1f03 3b9;",
      "1f8c:1f04 3b9;1f8d:1f05 3b9;1f8e:1f06 3b9;1f8f:1f07 3b9;",
      "1f90:1f20 3b9;1f91:1f21 3b9;1f92:1f22 3b9;1f93:1f23 3b9;",
      "1f94:1f24 3b9;1f95:1f25 3b9;1f96:1f26 3b9;1f97:1f27 3b9;",
      "1f98:1f20 3b9;1f99:1f21 3b9;1f9a:1f22 3b9;1f9b:1f23 3b9;",
      "1f9c:1f24 3b9;1f9d:1f25 3b9;1f9e:1f26 3b9;1f9f:1f27 3b9;",
      "1fa0:1f60 3b9;1fa1:1f61 3b9;1fa2:1f62 3b9;1fa3:1f63 3b9;",
      "1fa4:1f64 3b9;1fa5:1f65 3b9;1fa6:1f66 3b9;1fa7:1f67 3b9;",
      "1fa8:1f60 3b9;1fa9:1f61 3b9;1faa:1f62 3b9;1fab:1f63 3b9;",
      "1fac:1f64 3b9;1fad:1f65 3b9;1fae:1f66 3b9;1faf:1f67 3b9;",
      "1fb2:1f70 3b9;1fb3:3b1 3b9;1fb4:3ac 3b9;1fb6:3b1 342;",
      "1fb7:3b1 342 3b9;1fb8:1fb0;1fb9:1fb1;1fba:1f70;1fbb:1f71;",
      "1fbc:3b1 3b9;1fbe:3b9;1fc2:1f74 3b9;1fc3:3b7 3b9;1fc4:3ae 3b9;",
      "1fc6:3b7 342;1fc7:3b7 342 3b9;1fc8:1f72;1fc9:1f73;1fca:1f74;",
      "1fcb:1f75;1fcc:3b7 3b9;1fd2:3b9 308 300;1fd3:3b9 308 301;",
      "1fd6:3b9 342;1fd7:3b9 308 342;1fd8:1fd0;1fd9:1fd1;1fda:1f76;",
      "1fdb:1f77;1fe2:3c5 308 300;1fe3:3c5 308 301;1fe4:3c1 313;",
      "1fe6:3c5 342;1fe7:3c5 308 342;1fe8:1fe0;1fe9:1fe1;1fea:1f7a;",
      "1feb:1f7b;1fec:1fe5;1ff2:1f7c 3b9;1ff3:3c9 3b9;1ff4:3ce 3b9;",
      "1ff6:3c9 342;1ff7:3c9 342 3b9;1ff8:1f78;1ff9:1f79;1ffa:1f7c;",
      "1ffb:1f7d;1ffc:3c9 3b9;2126:3c9;212a:6b;212b:e5;2132:214e;",
      "2160:2170;2161:2171;2162:2172;2163:2173;2164:2174;2165:2175;",
      "2166:2176;2167:2177;2168:2178;2169:2179;216a:217a;216b:217b;",
      "216c:217c;216d:217d;216e:217e;216f:217f;2183:2184;24b6:24d0;",
      "24b7:24d1;24b8:24d2;24b9:24d3;24ba:24d4;24bb:24d5;24bc:24d6;",
      "24bd:24d7;24be:24d8;24bf:24d9;24c0:24da;24c1:24db;24c2:24dc;",
      "24c3:24dd;24c4:24de;24c5:24df;24c6:24e0;24c7:24e1;24c8:24e2;",
      "24c9:24e3;24ca:24e4;24cb:24e5;24cc:24e6;24cd:24e7;24ce:24e8;",
      "24cf:24e9;2c00:2c30;2c01:2c31;2c02:2c32;2c03:2c33;2c04:2c34;",
      "2c05:2c35;2c06:2c36;2c07:2c37;2c08:2c38;2c09:2c39;2c0a:2c3a;",
      "2c0b:2c3b;2c0c:2c3c;2c0d:2c3d;2c0e:2c3e;2c0f:2c3f;2c10:2c40;",
      "2c11:2c41;2c12:2c42;2c13:2c43;2c14:2c44;2c15:2c45;2c16:2c46;",
      "2c17:2c47;2c18:2c48;2c19:2c49;2c1a:2c4a;2c1b:2c4b;2c1c:2c4c;",
      "2c1d:2c4d;2c1e:2c4e;2c1f:2c4f;2c20:2c50;2c21:2c51;2c22:2c52;",
      "2c23:2c53;2c24:2c54;2c25:2c55;2c26:2c56;2c27:2c57;2c28:2c58;",
      "2c29:2c59;2c2a:2c5a;2c2b:2c5b;2c2c:2c5c;2c2d:2c5d;2c2e:2c5e;",
      "2c2f:2c5f;2c60:2c61;2c62:26b;2c63:1d7d;2c64:27d;2c67:2c68;",
      "2c69:2c6a;2c6b:2c6c;2c6d:251;2c6e:271;2c6f:250;2c70:252;",
      "2c72:2c73;2c75:2c76;2c7e:23f;2c7f:240;2c80:2c81;2c82:2c83;",
      "2c84:2c85;2c86:2c87;2c88:2c89;2c8a:2c8b;2c8c:2c8d;2c8e:2c8f;",
      "2c90:2c91;2c92:2c93;2c94:2c95;2c96:2c97;2c98:2c99;2c9a:2c9b;",
      "2c9c:2c9d;2c9e:2c9f;2ca0:2ca1;2ca2:2ca3;2ca4:2ca5;2ca6:2ca7;",
      "2ca8:2ca9;2caa:2cab;2cac:2cad;2cae:2caf;2cb0:2cb1;2cb2:2cb3;",
      "2cb4:2cb5;2cb6:2cb7;2cb8:2cb9;2cba:2cbb;2cbc:2cbd;2cbe:2cbf;",
      "2cc0:2cc1;2cc2:2cc3;2cc4:2cc5;2cc6:2cc7;2cc8:2cc9;2cca:2ccb;",
      "2ccc:2ccd;2cce:2ccf;2cd0:2cd1;2cd2:2cd3;2cd4:2cd5;2cd6:2cd7;",
      "2cd8:2cd9;2cda:2cdb;2cdc:2cdd;2cde:2cdf;2ce0:2ce1;2ce2:2ce3;",
      "2ceb:2cec;2ced:2cee;2cf2:2cf3;a640:a641;a642:a643;a644:a645;",
      "a646:a647;a648:a649;a64a:a64b;a64c:a64d;a64e:a64f;a650:a651;",
      "a652:a653;a654:a655;a656:a657;a658:a659;a65a:a65b;a65c:a65d;",
      "a65e:a65f;a660:a661;a662:a663;a664:a665;a666:a667;a668:a669;",
      "a66a:a66b;a66c:a66d;a680:a681;a682:a683;a684:a685;a686:a687;",
      "a688:a689;a68a:a68b;a68c:a68d;a68e:a68f;a690:a691;a692:a693;",
      "a694:a695;a696:a697;a698:a699;a69a:a69b;a722:a723;a724:a725;",
      "a726:a727;a728:a729;a72a:a72b;a72c:a72d;a72e:a72f;a732:a733;",
      "a734:a735;a736:a737;a738:a739;a73a:a73b;a73c:a73d;a73e:a73f;",
      "a740:a741;a742:a743;a744:a745;a746:a747;a748:a749;a74a:a74b;",
      "a74c:a74d;a74e:a74f;a750:a751;a752:a753;a754:a755;a756:a757;",
      "a758:a759;a75a:a75b;a75c:a75d;a75e:a75f;a760:a761;a762:a763;",
      "a764:a765;a766:a767;a768:a769;a76a:a76b;a76c:a76d;a76e:a76f;",
      "a779:a77a;a77b:a77c;a77d:1d79;a77e:a77f;a780:a781;a782:a783;",
      "a784:a785;a786:a787;a78b:a78c;a78d:265;a790:a791;a792:a793;",
      "a796:a797;a798:a799;a79a:a79b;a79c:a79d;a79e:a79f;a7a0:a7a1;",
      "a7a2:a7a3;a7a4:a7a5;a7a6:a7a7;a7a8:a7a9;a7aa:266;a7ab:25c;",
      "a7ac:261;a7ad:26c;a7ae:26a;a7b0:29e;a7b1:287;a7b2:29d;a7b3:ab53;",
      "a7b4:a7b5;a7b6:a7b7;a7b8:a7b9;a7ba:a7bb;a7bc:a7bd;a7be:a7bf;",
      "a7c0:a7c1;a7c2:a7c3;a7c4:a794;a7c5:282;a7c6:1d8e;a7c7:a7c8;",
      "a7c9:a7ca;a7cb:264;a7cc:a7cd;a7ce:a7cf;a7d0:a7d1;a7d2:a7d3;",
      "a7d4:a7d5;a7d6:a7d7;a7d8:a7d9;a7da:a7db;a7dc:19b;a7f5:a7f6;",
      "ab70:13a0;ab71:13a1;ab72:13a2;ab73:13a3;ab74:13a4;ab75:13a5;",
      "ab76:13a6;ab77:13a7;ab78:13a8;ab79:13a9;ab7a:13aa;ab7b:13ab;",
      "ab7c:13ac;ab7d:13ad;ab7e:13ae;ab7f:13af;ab80:13b0;ab81:13b1;",
      "ab82:13b2;ab83:13b3;ab84:13b4;ab85:13b5;ab86:13b6;ab87:13b7;",
      "ab88:13b8;ab89:13b9;ab8a:13ba;ab8b:13bb;ab8c:13bc;ab8d:13bd;",
      "ab8e:13be;ab8f:13bf;ab90:13c0;ab91:13c1;ab92:13c2;ab93:13c3;",
      "ab94:13c4;ab95:13c5;ab96:13c6;ab97:13c7;ab98:13c8;ab99:13c9;",
      "ab9a:13ca;ab9b:13cb;ab9c:13cc;ab9d:13cd;ab9e:13ce;ab9f:13cf;",
      "aba0:13d0;aba1:13d1;aba2:13d2;aba3:13d3;aba4:13d4;aba5:13d5;",
      "aba6:13d6;aba7:13d7;aba8:13d8;aba9:13d9;abaa:13da;abab:13db;",
      "abac:13dc;abad:13dd;abae:13de;abaf:13df;abb0:13e0;abb1:13e1;",
      "abb2:13e2;abb3:13e3;abb4:13e4;abb5:13e5;abb6:13e6;abb7:13e7;",
      "abb8:13e8;abb9:13e9;abba:13ea;abbb:13eb;abbc:13ec;abbd:13ed;",
      "abbe:13ee;abbf:13ef;fb00:66 66;fb01:66 69;fb02:66 6c;",
      "fb03:66 66 69;fb04:66 66 6c;fb05:73 74;fb06:73 74;fb13:574 576;",
      "fb14:574 565;fb15:574 56b;fb16:57e 576;fb17:574 56d;ff21:ff41;",
      "ff22:ff42;ff23:ff43;ff24:ff44;ff25:ff45;ff26:ff46;ff27:ff47;",
      "ff28:ff48;ff29:ff49;ff2a:ff4a;ff2b:ff4b;ff2c:ff4c;ff2d:ff4d;",
      "ff2e:ff4e;ff2f:ff4f;ff30:ff50;ff31:ff51;ff32:ff52;ff33:ff53;",
      "ff34:ff54;ff35:ff55;ff36:ff56;ff37:ff57;ff38:ff58;ff39:ff59;",
      "ff3a:ff5a;10400:10428;10401:10429;10402:1042a;10403:1042b;",
      "10404:1042c;10405:1042d;10406:1042e;10407:1042f;10408:10430;",
      "10409:10431;1040a:10432;1040b:10433;1040c:10434;1040d:10435;",
      "1040e:10436;1040f:10437;10410:10438;10411:10439;10412:1043a;",
      "10413:1043b;10414:1043c;10415:1043d;10416:1043e;10417:1043f;",
      "10418:10440;10419:10441;1041a:10442;1041b:10443;1041c:10444;",
      "1041d:10445;1041e:10446;1041f:10447;10420:10448;10421:10449;",
      "10422:1044a;10423:1044b;10424:1044c;10425:1044d;10426:1044e;",
      "10427:1044f;104b0:104d8;104b1:104d9;104b2:104da;104b3:104db;",
      "104b4:104dc;104b5:104dd;104b6:104de;104b7:104df;104b8:104e0;",
      "104b9:104e1;104ba:104e2;104bb:104e3;104bc:104e4;104bd:104e5;",
      "104be:104e6;104bf:104e7;104c0:104e8;104c1:104e9;104c2:104ea;",
      "104c3:104eb;104c4:104ec;104c5:104ed;104c6:104ee;104c7:104ef;",
      "104c8:104f0;104c9:104f1;104ca:104f2;104cb:104f3;104cc:104f4;",
      "104cd:104f5;104ce:104f6;104cf:104f7;104d0:104f8;104d1:104f9;",
      "104d2:104fa;104d3:104fb;10570:10597;10571:10598;10572:10599;",
      "10573:1059a;10574:1059b;10575:1059c;10576:1059d;10577:1059e;",
      "10578:1059f;10579:105a0;1057a:105a1;1057c:105a3;1057d:105a4;",
      "1057e:105a5;1057f:105a6;10580:105a7;10581:105a8;10582:105a9;",
      "10583:105aa;10584:105ab;10585:105ac;10586:105ad;10587:105ae;",
      "10588:105af;10589:105b0;1058a:105b1;1058c:105b3;1058d:105b4;",
      "1058e:105b5;1058f:105b6;10590:105b7;10591:105b8;10592:105b9;",
      "10594:105bb;10595:105bc;10c80:10cc0;10c81:10cc1;10c82:10cc2;",
      "10c83:10cc3;10c84:10cc4;10c85:10cc5;10c86:10cc6;10c87:10cc7;",
      "10c88:10cc8;10c89:10cc9;10c8a:10cca;10c8b:10ccb;10c8c:10ccc;",
      "10c8d:10ccd;10c8e:10cce;10c8f:10ccf;10c90:10cd0;10c91:10cd1;",
      "10c92:10cd2;10c93:10cd3;10c94:10cd4;10c95:10cd5;10c96:10cd6;",
      "10c97:10cd7;10c98:10cd8;10c99:10cd9;10c9a:10cda;10c9b:10cdb;",
      "10c9c:10cdc;10c9d:10cdd;10c9e:10cde;10c9f:10cdf;10ca0:10ce0;",
      "10ca1:10ce1;10ca2:10ce2;10ca3:10ce3;10ca4:10ce4;10ca5:10ce5;",
      "10ca6:10ce6;10ca7:10ce7;10ca8:10ce8;10ca9:10ce9;10caa:10cea;",
      "10cab:10ceb;10cac:10cec;10cad:10ced;10cae:10cee;10caf:10cef;",
      "10cb0:10cf0;10cb1:10cf1;10cb2:10cf2;10d50:10d70;10d51:10d71;",
      "10d52:10d72;10d53:10d73;10d54:10d74;10d55:10d75;10d56:10d76;",
      "10d57:10d77;10d58:10d78;10d59:10d79;10d5a:10d7a;10d5b:10d7b;",
      "10d5c:10d7c;10d5d:10d7d;10d5e:10d7e;10d5f:10d7f;10d60:10d80;",
      "10d61:10d81;10d62:10d82;10d63:10d83;10d64:10d84;10d65:10d85;",
      "118a0:118c0;118a1:118c1;118a2:118c2;118a3:118c3;118a4:118c4;",
      "118a5:118c5;118a6:118c6;118a7:118c7;118a8:118c8;118a9:118c9;",
      "118aa:118ca;118ab:118cb;118ac:118cc;118ad:118cd;118ae:118ce;",
      "118af:118cf;118b0:118d0;118b1:118d1;118b2:118d2;118b3:118d3;",
      "118b4:118d4;118b5:118d5;118b6:118d6;118b7:118d7;118b8:118d8;",
      "118b9:118d9;118ba:118da;118bb:118db;118bc:118dc;118bd:118dd;",
      "118be:118de;118bf:118df;16e40:16e60;16e41:16e61;16e42:16e62;",
      "16e43:16e63;16e44:16e64;16e45:16e65;16e46:16e66;16e47:16e67;",
      "16e48:16e68;16e49:16e69;16e4a:16e6a;16e4b:16e6b;16e4c:16e6c;",
      "16e4d:16e6d;16e4e:16e6e;16e4f:16e6f;16e50:16e70;16e51:16e71;",
      "16e52:16e72;16e53:16e73;16e54:16e74;16e55:16e75;16e56:16e76;",
      "16e57:16e77;16e58:16e78;16e59:16e79;16e5a:16e7a;16e5b:16e7b;",
      "16e5c:16e7c;16e5d:16e7d;16e5e:16e7e;16e5f:16e7f;16ea0:16ebb;",
      "16ea1:16ebc;16ea2:16ebd;16ea3:16ebe;16ea4:16ebf;16ea5:16ec0;",
      "16ea6:16ec1;16ea7:16ec2;16ea8:16ec3;16ea9:16ec4;16eaa:16ec5;",
      "16eab:16ec6;16eac:16ec7;16ead:16ec8;16eae:16ec9;16eaf:16eca;",
      "16eb0:16ecb;16eb1:16ecc;16eb2:16ecd;16eb3:16ece;16eb4:16ecf;",
      "16eb5:16ed0;16eb6:16ed1;16eb7:16ed2;16eb8:16ed3;1e900:1e922;",
      "1e901:1e923;1e902:1e924;1e903:1e925;1e904:1e926;1e905:1e927;",
      "1e906:1e928;1e907:1e929;1e908:1e92a;1e909:1e92b;1e90a:1e92c;",
      "1e90b:1e92d;1e90c:1e92e;1e90d:1e92f;1e90e:1e930;1e90f:1e931;",
      "1e910:1e932;1e911:1e933;1e912:1e934;1e913:1e935;1e914:1e936;",
      "1e915:1e937;1e916:1e938;1e917:1e939;1e918:1e93a;1e919:1e93b;",
      "1e91a:1e93c;1e91b:1e93d;1e91c:1e93e;1e91d:1e93f;1e91e:1e940;",
      "1e91f:1e941;1e920:1e942;1e921:1e943"
    ]

-- | The text with each code point replaced by its full case folding.
caseFoldText :: [Int] -> [Int]
caseFoldText = concatMap (\point -> IM.findWithDefault [point] point caseFoldPoints)

caseFoldPoints :: IM.IntMap [Int]
caseFoldPoints =
  IM.fromList
    [ (hexPoint key, map hexPoint (words folded))
    | entry <- pieces caseFoldTable,
      let (key, folded) = fmap (drop 1) (break (== ':') entry)
    ]
  where
    hexPoint digits = case readHex digits of
      [(value, "")] -> value
      _ -> error ("caseFold: a malformed table entry " ++ digits)
    pieces text = case break (== ';') text of
      (entry, _ : rest) -> entry : pieces rest
      (entry, []) -> [entry]
{-# NOINLINE caseFoldPoints #-}

wordsOfText :: [Int] -> [[Int]]
wordsOfText text = case dropWhile textWhiteSpace text of
  [] -> []
  rest -> let (word, more) = break textWhiteSpace rest in word : wordsOfText more

linesOfText :: [Int] -> [[Int]]
linesOfText [] = []
linesOfText text = case break (== 0x0A) text of
  (line, []) -> [line]
  (line, _ : rest) -> line : linesOfText rest

-- | Reach: how many generated cases satisfied each guard of a law's claim
-- (docs/reference/refinements.md, "Guards and reach"). A generated test
-- passes each guard's value through 'reach', which counts it and returns it
-- unchanged, so a guard, and any adapter it calls, is evaluated exactly once.
-- hspec-discover owns the test program's main, so the counts of a law are
-- rewritten as one JSON file under LAWSPEC_STATS each time they change, which
-- lawspec test reads. Example tests are not generated cases and are not
-- counted.
reachCounts :: IORef [(String, [(Int, Int)])]
reachCounts = unsafePerformIO (newIORef [])
{-# NOINLINE reachCounts #-}

-- | Distinguishes this run's files from another process's.
reachRun :: Word64
reachRun = unsafePerformIO getMonotonicTimeNSec
{-# NOINLINE reachRun #-}

reach :: String -> Int -> Bool -> Bool -> IO Bool
reach law site held generated = do
  directory <- lookupEnv "LAWSPEC_STATS"
  case directory of
    Just d
      | generated,
        not (null d) -> do
          let bump sites =
                [ if i == site then (evaluated + 1, if held then kept + 1 else kept) else (evaluated, kept)
                | (i, (evaluated, kept)) <- zip [0 ..] (sites ++ replicate (site + 1 - length sites) (0, 0))
                ]
          sites <- atomicModifyIORef' reachCounts $ \counts ->
            let updated = bump (maybe [] id (lookup law counts))
             in ((law, updated) : filter ((/= law) . fst) counts, updated)
          let safe = map (\c -> if c `elem` (['a' .. 'z'] ++ ['A' .. 'Z'] ++ ['0' .. '9'] ++ "-_") then c else '_') law
              counts = intercalate "," ["{\"evaluated\":" ++ show e ++ ",\"held\":" ++ show h ++ "}" | (e, h) <- sites]
              file = d ++ "/reach_" ++ safe ++ "_" ++ show reachRun ++ ".json"
          -- Statistics are a convenience; a run never fails for want of them.
          _ <-
            try
              ( do
                  Directory.createDirectoryIfMissing True d
                  writeFile file ("{\"law\":" ++ reachJsonString law ++ ",\"reach\":[" ++ counts ++ "]}")
              ) ::
              IO (Either SomeException ())
          pure held
    _ -> pure held

-- | A JSON string, with every character outside printable ASCII escaped as
-- UTF-16 code units.
reachJsonString :: String -> String
reachJsonString text = "\"" ++ concatMap escape text ++ "\""
  where
    escape c
      | c == '"' = "\\\""
      | c == '\\' = "\\\\"
      | ord c >= 0x20 && ord c < 0x7f = [c]
      | ord c < 0x10000 = unit (ord c)
      | otherwise = let v = ord c - 0x10000 in unit (0xD800 + v `div` 0x400) ++ unit (0xDC00 + v `mod` 0x400)
    unit n = "\\u" ++ replicate (4 - length (showHex n "")) '0' ++ showHex n ""
