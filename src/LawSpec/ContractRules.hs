-- | Record rules, validators and masking. A record's rules are the
-- restrictions its fields already carry (ranges, regexes, lists, lengths,
-- named formats, any checked definition) and its named whole-record rules.
-- Each has a stable id, `<field>.<suffix>` or the rule's name. From them this
-- module generates, as ordinary checked definitions and laws that every
-- target then compiles like the user's own:
--
--   * `<Record>Draft`: the record's fields at their base types, which can
--     hold a value that breaks the rules;
--   * `violationsOf<Record>`: every rule a draft breaks, in declaration
--     order, as `Violation`s (rule id, field, message);
--   * `validate<Record>`: the record, or those violations;
--   * `draftOf<Record>`: a record's draft;
--   * for each field rule, a law that breaking it alone is reported as it
--     alone; for the record, a law that every value passes;
--   * for a record with a masking block, `masked<Record>` and
--     `masked<Record>Draft`, and a law per masked field that what the mask
--     hides shows in no rendering and no violation message.
--
-- They are generated for a record that a source of the program names them
-- for, or that has a masking block; a record nobody validates costs nothing.
--
-- Precedent. Jakarta Bean Validation's `validate` returns every violation,
-- identified by property path and constraint type; Zod's issues are
-- `{code, path, message}`. LawSpec's id is explicit and names-only, so it
-- survives reordering and a rename is a visible change. The validator takes a
-- draft and gives the refined record ("parse, don't validate"), and its
-- construction is proved by the totality audit like any definition's: the
-- record is built under one condition per rule. "Breaking one rule alone" has
-- no library precedent found (Hypothesis and jetCheck generate from one
-- description); it is a generated law whose guard the vacuity check reads, so
-- a rule that cannot be broken alone is reported, never passed silently.
-- ref:DEC-record-rules ref:DEC-masking
module LawSpec.ContractRules
  ( rulesUnit, rulesAlias, rulesTypes, rulesSource, usesRules, programUsesRules, ruleOperation, ruleOperations
  , contractDemand, contractNames, draftName, validatorName, violationsName, draftOfName, maskedName, maskedDraftName, maskedWithName, maskedDraftWithName
  , Rule(..), recordRules, maskSentinel, elaborateContracts, digestContextPrefix
  ) where

import Control.Monad (forM, forM_, unless, when)
import Data.Char (isAlphaNum, isLower, isUpper, toUpper)
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, nub, stripPrefix, tails)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, listToMaybe)
import LawSpec.Formats (formatDescription, formatNames)
import LawSpec.Model
import LawSpec.RuleNames (rulesAlias, rulesUnit)
import LawSpec.Scalar (isInteger)
import LawSpec.SourceTokens (Token(..), TokenKind(..), sourceTokens)

-- | The unit's types, imported by every source that uses rules.
rulesTypes :: [String]
rulesTypes = ["Violation"]

-- | prelude.<op> and the definition implementing it.
ruleOperations :: [(String, String)]
ruleOperations =
  [ ("violatedRules", "rulesViolated"), ("failsWithRule", "rulesFailsWith")
  , ("messagesHide", "rulesMessagesHide"), ("maskEmail", "rulesMaskEmail"), ("maskLast", "rulesMaskLast")
  , ("maskStar", "rulesMaskStar")
  -- maskHash and maskDigest are the default algorithm's functions: BLAKE3
  -- in this version. A later default is a breaking change. ref:DEC-masking
  , ("hex", "rulesHexOf")
  , ("maskHash", "rulesMaskHashBlake3"), ("maskHashBlake3", "rulesMaskHashBlake3")
  , ("maskDigest", "rulesMaskDigestBlake3"), ("maskDigestBlake3", "rulesMaskDigestBlake3")
  , ("maskDigestIn", "rulesMaskDigestBlake3In"), ("maskDigestBlake3In", "rulesMaskDigestBlake3In") ]

-- | What a scoped digest's context is prefixed with before it becomes a
-- BLAKE3 key-derivation context: the application, when the construction
-- was fixed, and its purpose, as the BLAKE3 specification asks of a
-- context. ref:DEC-masking
digestContextPrefix :: String
digestContextPrefix = "lawspec 0.34 mask "

ruleOperation :: String -> Maybe String
ruleOperation name = lookup name ruleOperations

draftName, validatorName, violationsName, draftOfName, maskedName, maskedDraftName, maskedWithName, maskedDraftWithName :: String -> String
draftName record = record ++ "Draft"
validatorName record = "validate" ++ record

-- | The draft of a record with one field replaced: draftOfOrderWithQuantity.
replacerName :: String -> String -> String
replacerName record label = draftOfName record ++ "With" ++ case label of
  first : rest -> toUpper first : rest
  [] -> []
violationsName record = "violationsOf" ++ record
draftOfName record = "draftOf" ++ record
maskedName record = "masked" ++ record
maskedDraftName record = "masked" ++ record ++ "Draft"
-- The renderings that take the hash key: in them a hashed field shows its
-- hash. ref:DEC-masking
maskedWithName record = "masked" ++ record ++ "With"
maskedDraftWithName record = "masked" ++ record ++ "DraftWith"

-- | Every name generated for a record.
contractNames :: String -> [String]
contractNames record = map ($ record)
  [draftName, validatorName, violationsName, draftOfName, maskedName, maskedDraftName, maskedWithName, maskedDraftWithName]

-- | The names a record's contract may add to its unit: the renderings are
-- a masked record's, and the keyed ones are reserved for it whether or not
-- a program names one yet.
generatedNames :: RecordContract -> [String]
generatedNames contract = map ($ contractRecord contract)
  ([draftName, validatorName, violationsName, draftOfName] ++
    if null (contractMasks contract) then [] else [maskedName, maskedDraftName, maskedWithName, maskedDraftWithName]) ++
  -- The draft builders of the fields its rules restrict.
  [replacerName (contractRecord contract) label | label <- nub [label | rule <- contractRules contract, Just label <- [contractRuleField rule]]]

-- | Whether a program names a rendering that takes the hash key. Every
-- masked record then has one, so that a record inside another is rendered
-- under the same key.
keyedDemand :: [String] -> Bool
keyedDemand = any (\word -> "masked" `isPrefixOf` word && "With" `isSuffixOf` word)

-- | The words of a source outside its comments, texts and phrase names.
codeWords :: String -> [String]
codeWords text =
  words (map (\c -> if isAlphaNum c || c `elem` ("._" :: String) then c else ' ')
    (concat [if tokenKind token `elem` [LiteralToken, PhraseToken, CommentToken] then " " else tokenText token ++ " " | token <- sourceTokens text]))

-- | The generated names a source asks for: a word shaped like one. Whether a
-- record of that name exists is decided where the record is declared.
contractDemand :: String -> [String]
contractDemand text = nub (filter shaped (map unqualified (codeWords text)))
  where
    unqualified word = reverse (takeWhile (/= '.') (reverse word))
    shaped word = any (\prefix -> maybe False startsUpperCase (stripPrefix prefix word)) ["validate", "violationsOf", "draftOf", "masked"] ||
      (startsUpperCase word && "Draft" `isSuffixOf` word && word /= "Draft")
    startsUpperCase word = case word of
      first : _ -> isUpper first
      [] -> False

-- | Whether a source needs the unit: it names a generated definition or
-- Violation, has a masking block, or asks which rule a validation fails with.
usesRules :: String -> Bool
usesRules text =
  let tokens = codeWords text
      triples = zip3 tokens (drop 1 tokens) (drop 2 tokens)
  in any (`elem` tokens) ("Violation" : "masking" : ["prelude." ++ operation | (operation, _) <- ruleOperations]) ||
     or [a == "fails" && b == "with" && maybe False isLower (firstOf c) | (a, b, c) <- triples] ||
     or [a == "prelude" && b == "." && c `elem` map fst ruleOperations | (a, b, c) <- triples]
  where firstOf word = case word of first : _ -> Just first; [] -> Nothing

-- | Whether a program needs the rules unit: a source uses rules in so many
-- words, or names what is generated for a type some source declares. A
-- program whose own step is called validateOrder, with no type Order, does
-- not.
programUsesRules :: [String] -> Bool
programUsesRules texts = any usesRules texts || any (`elem` declared) (concatMap (concatMap records . contractDemand) texts)
  where
    declared = concat [[name | (keyword, name) <- zip tokens (drop 1 tokens), keyword == "type"] | text <- texts, let tokens = codeWords text]
    records name = [rest | prefix <- ["validate", "violationsOf", "draftOf", "masked"], Just rest <- [stripPrefix prefix name]] ++
      [reverse rest | Just rest <- [stripPrefix (reverse "Draft") (reverse name)]] ++
      [reverse rest | Just masked <- [stripPrefix "masked" name], suffix <- ["Draft", "With", "DraftWith"], Just rest <- [stripPrefix (reverse suffix) (reverse masked)]]

-- | The marker a no-leak law hides in a masked field. No rendering or
-- message may show it.
maskSentinel :: String
maskSentinel = "<lawspec-masked-sentinel>"

rulesSource :: String
rulesSource = unlines
  [ "unit " ++ rulesUnit
  , ""
  , "-- One broken rule: its stable id, the field it restricts (Absent for a rule"
  , "-- of the whole record) and what to tell a person."
  , "type Violation is a record{"
  , "  rule :: Text,"
  , "  field :: Maybe Text,"
  , "  message :: Text}"
  , "end type"
  , ""
  , "-- The ids of the broken rules, in order."
  , "function rulesViolated (violations :: List Violation) -> List Text is"
  , "  first matching case of violations :"
  , "  when Nil then Nil"
  , "  when Cons violation rest then Cons violation.rule (rulesViolated rest)"
  , "  end case"
  , "end function"
  , ""
  , "-- A validation that fails with exactly this rule."
  , "function rulesFailsWith (rule :: Text) (result :: Either (List Violation) a) -> Bool is"
  , "  first matching case of result :"
  , "  when Left violations then rulesViolated violations = [rule]"
  , "  when Right value then false"
  , "  end case"
  , "end function"
  , ""
  , "-- No message shows the marker."
  , "function rulesMessagesHide (marker :: Text) (violations :: List Violation) -> Bool is"
  , "  first matching case of violations :"
  , "  when Nil then true"
  , "  when Cons violation rest then"
  , "    if violation.message contains marker then false else rulesMessagesHide marker rest end if"
  , "  end case"
  , "end function"
  , ""
  , "function rulesLastPiece (pieces :: List Text) (fallback :: Text) -> Text is"
  , "  first matching case of pieces :"
  , "  when Nil then fallback"
  , "  when Cons piece rest then rulesLastPiece rest piece"
  , "  end case"
  , "end function"
  , ""
  , "-- An address shown as the first character before its first at sign, three"
  , "-- stars, and what follows its last at sign. A text without an at sign is"
  , "-- not shown at all."
  , "function rulesMaskEmail (value :: Text) -> Text is"
  , "  first matching case of prelude.split \"@\" value :"
  , "  when Nil then \"***\""
  , "  when Cons name rest then"
  , "    (first matching case of rest :"
  , "     when Nil then \"***\""
  , "     when Cons next more then prelude.take 1 name ++ \"***@\" ++ rulesLastPiece more next"
  , "     end case)"
  , "  end case"
  , "end function"
  , ""
  , "-- A value not shown at all: three stars, whatever it is."
  , "function rulesMaskStar (value :: Text) -> Text is"
  , "  \"***\""
  , "end function"
  , ""
  , "-- Bytes in lowercase hexadecimal."
  , "function rulesHexDigit (value :: UInt8) -> Text is"
  , "  prelude.take 1 (prelude.drop value \"0123456789abcdef\")"
  , "end function"
  , ""
  , "function rulesHex (octets :: List UInt8) -> Text is"
  , "  first matching case of octets :"
  , "  when Nil then \"\""
  , "  when Cons octet rest then"
  , "    rulesHexDigit (prelude.quot octet 16) ++ rulesHexDigit (prelude.rem octet 16) ++ rulesHex rest"
  , "  end case"
  , "end function"
  , ""
  , "function rulesHexOf (value :: Bytes) -> Text is"
  , "  rulesHex (prelude.octets value)"
  , "end function"
  , ""
  , "-- A text shown as the keyed BLAKE3 hash of its UTF-8 bytes: equal texts"
  , "-- show alike, and without the key a text cannot be found from its hash,"
  , "-- even by trying candidates."
  , "function rulesMaskHashBlake3 (key :: (k :: Bytes where prelude.length k = 32)) (value :: Text) -> Text is"
  , "  \"hash:\" ++ rulesHexOf (prelude.blake3Keyed key (prelude.utf8 value))"
  , "end function"
  , ""
  , "-- A text shown as the BLAKE3 hash of its UTF-8 bytes, which needs no key"
  , "-- and which b3sum gives for the same bytes. Whoever can guess the text can"
  , "-- check the guess."
  , "function rulesMaskDigestBlake3 (value :: Text) -> Text is"
  , "  \"digest:\" ++ rulesHexOf (prelude.blake3 (prelude.utf8 value))"
  , "end function"
  , ""
  , "-- The same within a context, by BLAKE3's key derivation: one text has"
  , "-- unrelated digests in two contexts, so the digests of one field say"
  , "-- nothing about another's."
  , "function rulesMaskDigestBlake3In (context :: Text) (value :: Text) -> Text is"
  , "  \"digest:\" ++ rulesHexOf (prelude.blake3DeriveKey (\"" ++ digestContextPrefix ++ "\" ++ context) (prelude.utf8 value))"
  , "end function"
  , ""
  , "law \"|the digest of no text is BLAKE3's published hash of no bytes| is"
  , "  definition :"
  , "    rulesMaskDigestBlake3 \"\" = \"digest:af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262\""
  , "  end definition"
  , "end law"
  , ""
  , "-- A text shown as three stars and its last characters. A text no longer"
  , "-- than that is not shown at all."
  , "function rulesMaskLast (count :: Integer) (value :: Text) -> Text is"
  , "  if prelude.length value <= count then \"***\""
  , "  else \"***\" ++ prelude.drop (prelude.length value - count) value end if"
  , "end function"
  , ""
  , "law \"|a mask of the last characters shows only them| is"
  , "  definition :"
  , "    for all (hidden :: Text) (other :: Text) (shown :: Text) =>"
  , "      rulesMaskLast (prelude.length shown) (\"a\" ++ hidden ++ shown) ="
  , "        rulesMaskLast (prelude.length shown) (\"b\" ++ other ++ shown) end for all"
  , "  end definition"
  , "end law"
  , ""
  , "law \"|an address mask shows only the first character and the domain| is"
  , "  definition :"
  , "    for all (hidden :: Text) (other :: Text) =>"
  , "      rulesMaskEmail (\"a\" ++ hidden ++ \"@example.org\") = rulesMaskEmail (\"a\" ++ other ++ \"@example.org\")"
  , "      and rulesMaskEmail (\"a\" ++ hidden ++ \"@example.org\") = \"a***@example.org\" end for all"
  , "  end definition"
  , "end law"
  , ""
  , "end unit" ]

-- | One rule of a record. The predicate is over the record's field names.
-- The field is the record's own name for it, the one a violation reports
-- may be another (`reported as`). A rule of the whole record may still be
-- reported as one field's (`rule phone.needed is ...`).
data Rule = Rule
  { ruleId :: String, ruleField :: Maybe String, ruleKind :: String
  , ruleMessage :: String, rulePredicate :: Expr
  , ruleReported :: Maybe String, ruleWhole :: Bool
  -- A message the rule was given (`with message`), shown as it is.
  , ruleVerbatim :: Bool
  } deriving (Eq, Show)

-- | What absent means, in so many words, for messages and diagnostics.
-- ref:DEC-rule-names-and-absence
absentMeaning :: String
absentMeaning = absentMeaningFor False

-- | The same, for the record's choice of blank: ASCII only, or the default.
absentMeaningFor :: Bool -> String
absentMeaningFor ascii
  | ascii = "absent means a Maybe that is Absent, or a text that is empty or holds only spaces and ASCII control characters (U+0000 to U+001F, U+007F)"
  | otherwise = "absent means a Maybe that is Absent, or a text that is empty or holds only white space and control characters"

-- | The characters a blank text holds: the ASCII controls (U+0000 to
-- U+001F, U+007F), the space, and the other characters Unicode gives the
-- White_Space property (U+0085, U+00A0, U+1680, U+2000 to U+200A, U+2028,
-- U+2029, U+202F, U+205F, U+3000). A text is blank when it holds no other
-- character, so the empty text is blank. The regex is LawSpec's portable
-- dialect, which every runtime matches alike and generation samples.
-- ref:DEC-rule-names-and-absence
blankRegex :: String
blankRegex = "[" ++ ['\0'] ++ "- \x7F\x85\xA0\x1680\x2000-\x200A\x2028\x2029\x202F\x205F\x3000]*"

-- | The ASCII-only blank of `blank ASCII means absent`: the ASCII controls
-- (U+0000 to U+001F, tab among them, and U+007F) and the space, nothing
-- else; U+00A0 is not blank here. ref:DEC-rule-names-and-absence
blankAsciiRegex :: String
blankAsciiRegex = "[" ++ ['\0'] ++ "- \x7F]*"

blankRegexFor :: Bool -> String
blankRegexFor ascii = if ascii then blankAsciiRegex else blankRegex

-- | Whether a value of the type can be absent: a text, or a Maybe.
canBeAbsent :: Type -> Bool
canBeAbsent ty = case baseType ty of
  Named "Text" -> True
  Applied "Maybe" _ -> True
  _ -> False

-- | The test that a value of the type is absent: a Maybe that is Absent, or
-- whose payload is absent; a text that is blank.
absentAt :: Bool -> Type -> Expr -> Expr
absentAt ascii ty subject = case baseType ty of
  Named "Text" -> call "prelude.regexMatches" [StringLit (blankRegexFor ascii), subject]
  -- A Maybe of a type that is never absent is absent when it is Absent.
  Applied "Maybe" inner | not (canBeAbsent inner) -> Binary "==" subject (ConstructLit "Absent" [])
  Applied "Maybe" inner ->
    let payload = head [candidate | n <- [0 :: Int ..], let candidate = "lawspecPayload" ++ replicate n '_', candidate `notElem` exprVars subject]
    in MatchExpr subject
      [ MatchBranch "Maybe::Absent" [] (BoolLit True)
      , MatchBranch "Maybe::Present" [payload] (absentAt ascii inner (Var payload)) ]
  _ -> BoolLit False

-- | A restriction's markers of name and message, and what they mark.
peeled :: Expr -> (Maybe String, Maybe String, Expr)
peeled expression = case unlocated expression of
  Apply (Var marker) inner | Just name <- stripPrefix ruleLabelPrefix marker ->
    let (_, message, core) = peeled inner in (Just name, message, core)
  Apply (Apply (Var marker) text) inner | marker == ruleMessageMarker, StringLit message <- unlocated text ->
    let (name, _, core) = peeled inner in (name, Just message, core)
  other -> (Nothing, Nothing, other)

-- | A restriction with its core replaced, its markers kept.
underMarkers :: (Expr -> Expr) -> Expr -> Expr
underMarkers change expression = case unlocated expression of
  Apply (Var marker) inner | ruleLabelPrefix `isPrefixOf` marker -> Apply (Var marker) (underMarkers change inner)
  Apply (Apply (Var marker) text) inner | marker == ruleMessageMarker -> Apply (Apply (Var marker) text) (underMarkers change inner)
  other -> change other

-- | Absence written out for a record: `x is absent` and `x is required` as
-- tests at x's type, `p unless absent` as a disjunction (kept marked, so
-- that its id is p's), `blank means absent` as `unless absent` on each of
-- the restrictions it covers, and `reported as` taken off its field. The
-- names a restriction or rule may read are the fields and the restricted
-- value. ref:DEC-rule-names-and-absence
resolveRecord :: DataTypeDeclaration -> Either String (DataTypeDeclaration, [(String, String)])
resolveRecord declaration = do
  let fields = concat [dataConstructorFields constructor | constructor <- dataTypeConstructors declaration]
      reported = [(label, wire) | (label, ty) <- fields, Just wire <- [reportedName ty]]
      ascii = blankAsciiMeansAbsentMarker `isInfixOf` show declaration
      blank = ascii || blankMeansAbsentMarker `isInfixOf` show declaration
      environment = [(label, baseType ty) | (label, ty) <- fields]
  constructors <- forM (dataTypeConstructors declaration) $ \constructor -> do
    resolved <- forM (dataConstructorFields constructor) $ \(label, ty) ->
      (,) label <$> either (\problem -> Left (dataTypeName declaration ++ ": the field " ++ label ++ ": " ++ problem)) Right
        (resolveType ascii blank environment (unreported ty))
    pure constructor { dataConstructorFields = resolved }
  pure (declaration { dataTypeConstructors = constructors }, reported)
  where
    reportedName ty = case ty of
      Refined binder _ (Just predicate) | binder == reportedBinder, Apply (Var marker) _ <- unlocated predicate -> stripPrefix reportedPrefix marker
      Refined binder inner _ | binder == recordRuleBinder -> reportedName inner
      _ -> Nothing
    unreported ty = case ty of
      Refined binder inner _ | binder == reportedBinder -> unreported inner
      Refined binder inner predicate | binder == recordRuleBinder -> Refined binder (unreported inner) predicate
      other -> other

resolveType :: Bool -> Bool -> [(String, Type)] -> Type -> Either String Type
resolveType ascii blank environment ty = case ty of
  -- A record's rules: their conditions read the fields.
  Refined binder inner predicate | binder == recordRuleBinder -> do
    inner' <- resolveType ascii blank environment inner
    predicate' <- traverse (fmap rejoin . mapM (lowered ascii environment) . filter (`notElem` [Var blankMeansAbsentMarker, Var blankAsciiMeansAbsentMarker]) . conjuncts) predicate
    pure (case predicate' of
      Just Nothing -> inner'
      Just (Just joined') -> Refined binder inner' (Just joined')
      Nothing -> inner')
  Refined binder inner predicate -> do
    inner' <- resolveType ascii blank environment inner
    let subject = baseType inner
        scope = (binder, subject) : environment
    predicate' <- traverse (\p -> fmap (fromMaybe (BoolLit True) . rejoin) (mapM (restriction scope binder subject) (conjuncts p))) predicate
    pure (Refined binder inner' predicate')
  -- A Maybe's payload is the field's value when present, so blank means
  -- absent covers its restriction too; a list's items are not covered.
  Applied "Maybe" inner -> Applied "Maybe" <$> resolveType ascii blank environment inner
  Applied name inner -> Applied name <$> resolveType ascii False environment inner
  Application name arguments -> Application name <$> mapM (resolveType ascii False environment) arguments
  other -> pure other
  where
    rejoin parts = case parts of
      [] -> Nothing
      _ -> Just (foldr1 (Binary "&&") parts)
    restriction scope binder subject conjunct = do
      let (_, _, core) = peeled conjunct
          required = case unlocated core of
            Apply (Var marker) _ | marker == requiredMarker -> True
            Unary "!" inner | Apply (Var marker) _ <- unlocated inner, marker == absentMarker -> True
            _ -> False
          explicit = case unlocated core of
            Apply (Var marker) _ -> marker == unlessAbsentMarker
            _ -> False
          covered = if blank && canBeAbsent subject && not required && not explicit
            then underMarkers (Apply (Var unlessAbsentMarker)) conjunct else conjunct
      written <- unlessAt binder subject covered
      lowered ascii scope written
    -- p unless absent: an absent value meets it, whatever p says.
    unlessAt binder subject expression = case expression of
      Located range inner -> Located range <$> unlessAt binder subject inner
      -- p as name unless absent: the name stays outermost.
      Apply (Var marker) inner | marker == unlessAbsentMarker, (Just _, _, _) <- peeled inner ->
        unlessAt binder subject (underMarkers (Apply (Var marker)) inner)
      Apply (Var marker) inner | marker == unlessAbsentMarker, (_, Just _, _) <- peeled inner ->
        unlessAt binder subject (underMarkers (Apply (Var marker)) inner)
      Apply (Var marker) inner | marker == unlessAbsentMarker ->
        if canBeAbsent subject
          then Right (Apply (Var marker) (Binary "||" (absentAt ascii subject (Var binder)) inner))
          else Left ("`unless absent` restricts a value that can be absent, and a value of type " ++ prettyType subject ++ " never is: " ++ absentMeaningFor ascii)
      Apply function argument -> Apply <$> unlessAt binder subject function <*> unlessAt binder subject argument
      Binary op left right -> Binary op <$> unlessAt binder subject left <*> unlessAt binder subject right
      Unary op inner -> Unary op <$> unlessAt binder subject inner
      other -> Right other

-- | Each `is absent`, `is required` and `unless absent` written out.
lowered :: Bool -> [(String, Type)] -> Expr -> Either String Expr
lowered ascii environment = go Nothing
  where
    go subject expression = case expression of
      Located range inner -> Located range <$> go subject inner
      Apply (Var marker) value | marker == absentMarker -> test value
      Apply (Var marker) value | marker == requiredMarker -> Unary "!" <$> test value
      Var marker | marker `elem` [absentMarker, requiredMarker] -> Left "`is absent` and `is required` follow the value they test"
      Apply (Var marker) inner | marker == unlessAbsentMarker -> do
        inner' <- go subject inner
        pure (Apply (Var marker) inner')
      Apply function argument -> Apply <$> go subject function <*> go subject argument
      Binary op left right -> Binary op <$> go subject left <*> go subject right
      Unary op inner -> Unary op <$> go subject inner
      ListLit items -> ListLit <$> mapM (go subject) items
      ConstructLit name items -> ConstructLit name <$> mapM (go subject) items
      MatchExpr value branches -> MatchExpr <$> go subject value <*> mapM (\(MatchBranch tag names body) -> MatchBranch tag names <$> go subject body) branches
      other -> pure other
    test value = case unlocated value of
      Var name | Just ty <- lookup name environment ->
        if canBeAbsent ty then Right (absentAt ascii ty value)
        else Left (name ++ " is of type " ++ prettyType ty ++ ", which is never absent: " ++ absentMeaningFor ascii)
      _ -> Left ("`is absent` and `is required` test a field of the record or the restricted value, not " ++ prettyExpr value)

-- | The conjuncts of a restriction, each without its source span.
conjuncts :: Expr -> [Expr]
conjuncts expression = case unlocated expression of
  Binary "&&" left right -> conjuncts left ++ conjuncts right
  other -> [other]

-- | A record's rules, in declaration order, or why they cannot be named.
-- An id is the field's reported name (its own unless `reported as` gives
-- another), a dot and the rule's name: the one `as` gives, or else the
-- one the restriction's shape gives. ref:DEC-record-rules
-- ref:DEC-rule-names-and-absence
recordRules :: DataTypeDeclaration -> Either String [Rule]
recordRules original = do
  (declaration, reported) <- resolveRecord original
  fields <- case dataTypeConstructors declaration of
    [constructor] | dataConstructorName constructor == dataTypeName declaration -> Right (dataConstructorFields constructor)
    _ -> Left (dataTypeName declaration ++ " is not a record")
  let reportedOf label = fromMaybe label (lookup label reported)
      fieldRule label ty conjunct =
        let (named, custom, marked) = peeled conjunct
            -- p unless absent is named and described as p.
            (core, unlessAbsent) = case unlocated marked of
              Apply (Var marker) inner | marker == unlessAbsentMarker, Binary "||" _ restriction <- unlocated inner -> (unlocated restriction, True)
              other -> (other, False)
            predicate = if unlessAbsent then (case unlocated marked of Apply _ inner -> inner; other -> other) else core
            described' = case unlocated core of
              -- A named part of a Maybe's payload restriction is described
              -- as that part of the payload. ref:DEC-rule-names-and-absence
              MatchExpr _ [MatchBranch "Maybe::Absent" [] _, MatchBranch "Maybe::Present" [payload] body]
                | Just _ <- named, Applied "Maybe" inner <- baseType ty -> described payload inner (unlocated body)
              _ -> described label ty core
            suffix = case named of
              Just name -> Right name
              Nothing -> maybe (Left (dataTypeName declaration ++ ": the restriction " ++ prettyExpr core ++ " of " ++ label ++
                " has no name of its own; name the rule by writing `as <name>` after it")) (Right . fst) described'
            message = case custom of
              Just text -> text
              Nothing -> reportedOf label ++ " " ++ maybe ("must satisfy " ++ either (const "its rule") id suffix) snd described'
        in do
          name <- suffix
          let kind = case (named, described') of
                (Nothing, Just (shape, _)) -> shape
                (_, Just (shape, _)) | shape `elem` ["required"] -> shape
                _ -> "predicate"
          Right (Rule (reportedOf label ++ "." ++ name) (Just label) (kindOf kind) message (unmarked predicate) (Just (reportedOf label)) False (custom /= Nothing))
      wholeRule name conjunct = do
        let (_, custom, predicate) = peeled conjunct
        (identity, field) <- case break (== '.') name of
          (label, '.' : rule) | label `elem` map fst fields -> Right (reportedOf label ++ "." ++ rule, Just label)
                              | otherwise -> Left (dataTypeName declaration ++ ": the rule " ++ name ++ " names " ++ label ++ ", which is not a field of the record")
          _ -> Right (name, Nothing)
        Right (Rule identity field "record" (fromMaybe ("the rule " ++ identity ++ " must hold") custom) (unmarked predicate) (reportedOf <$> field) True (custom /= Nothing))
  rules <- fmap concat $ forM fields $ \(label, ty) ->
    forM (concatMap namedPayloadParts (formatRuns label (concatMap conjuncts (typePredicates (Var label) ty)))) $ \conjunct -> case conjunct of
      Apply (Var marker) predicate
        | Just name <- stripPrefix recordRulePrefix marker -> wholeRule name predicate
      _ -> fieldRule label ty conjunct
  let ids = map ruleId rules
  forM_ ids $ \identity -> when (length (filter (== identity) ids) > 1)
    (Left (dataTypeName declaration ++ ": two rules are both " ++ identity ++ "; name one of them by writing `as <name>` after it"))
  pure rules
  where
    kindOf suffix = if suffix `elem` ["min", "max", "equals", "notEquals", "pattern", "oneOf", "length", "minLength", "maxLength", "items", "required"] ++ formatNames
      then suffix else "predicate"

-- | A Maybe field's payload restriction with the parts named by `as` taken
-- out as rules of their own: each is the same match over the field with that
-- part alone as the payload's condition, so its id is the field and the name
-- given (`f.email`). The parts without a name stay one restriction, whose id
-- is `f.payload` as before. Any other restriction is kept as it is.
-- ref:DEC-rule-names-and-absence
namedPayloadParts :: Expr -> [Expr]
namedPayloadParts restriction = case unlocated restriction of
  MatchExpr value [absent@(MatchBranch "Maybe::Absent" [] _), MatchBranch "Maybe::Present" [payload] body]
    | named@(_ : _) <- filter isNamed parts ->
        let rest = [part | part <- parts, not (isNamed part), unlocated part /= BoolLit True]
            over condition = MatchExpr value [absent, MatchBranch "Maybe::Present" [payload] condition]
        in [underMarkers over part | part <- named] ++ [over (foldr1 (Binary "&&") rest) | not (null rest)]
    where
      parts = conjuncts body
      isNamed part = case peeled part of
        (Just _, _, _) -> True
        _ -> False
  _ -> [restriction]

-- | The format a restriction of a field is, when it is exactly the checks
-- `matches format` wrote (formatPredicate).
formatOf :: String -> [Expr] -> Maybe String
formatOf label parts = case [ name | name <- formatNames, Just expected <- [formatPredicate name (Var label)]
                                   , map stripLocations (conjuncts expected) == map stripLocations parts ] of
  name : _ -> Just name
  [] -> Nothing

-- | A field's conjuncts with the checks of one format put back together: a
-- format is one rule, whatever number of checks it makes.
formatRuns :: String -> [Expr] -> [Expr]
formatRuns label parts = case parts of
  [] -> []
  first : rest -> case [ count | count <- [length parts, length parts - 1 .. 2], Just _ <- [formatOf label (take count parts)] ] of
    count : _ -> foldr1 (Binary "&&") (take count parts) : formatRuns label (drop count parts)
    [] -> first : formatRuns label rest

-- | A restriction's default suffix and its message, from its shape.
described :: String -> Type -> Expr -> Maybe (String, String)
described label ty predicate = case predicate of
  _ | Just name <- formatOf label (conjuncts predicate) -> Just (name, "must be " ++ formatDescription name)
  -- x is required, and its spelling not (x is absent). ref:DEC-rule-names-and-absence
  Unary "!" inner | canBeAbsent ty, ascii : _ <- [ascii | ascii <- [False, True], stripLocations inner == stripLocations (absentAt ascii ty (Var label))] ->
    Just ("required", "is required (" ++ absentMeaningFor ascii ++ ")")
  Binary op left right
    | subject left -> comparison op (prettyExpr right)
    | subject right -> comparison (mirrored op) (prettyExpr left)
    | lengthOf left -> measured op (prettyExpr right)
    | lengthOf right -> measured (mirrored op) (prettyExpr left)
  Apply (Apply (Var "prelude.regexMatches") pattern) value | subject value, StringLit text <- unlocated pattern ->
    Just ("pattern", "must match the regex " ++ show text)
  Apply (Apply (Var "prelude.member") value) items | subject value -> Just ("oneOf", "must be one of " ++ prettyExpr items)
  AllElementsExpr value _ _ | subject value -> Just ("items", "must hold only items that meet its restriction")
  AllPayloadsExpr value _ | subject value -> Just ("payload", "must hold only a value that meets its restriction")
  -- A Maybe's payload restriction, as typePredicates writes it.
  MatchExpr value branches | subject value, map (\(MatchBranch tag _ _) -> tag) branches == ["Maybe::Absent", "Maybe::Present"] ->
    Just ("payload", "must hold only a value that meets its restriction")
  _ -> case spine predicate of
    Var name : arguments | any subject arguments, not ("prelude." `isPrefixOf` name), ':' `notElem` name ->
      let base = reverse (takeWhile (/= '.') (reverse name)) in Just (base, "must satisfy " ++ base)
    _ -> Nothing
  where
    subject value = unlocated value == Var label
    lengthOf value = case unlocated value of
      Apply function argument -> unlocated function == Var "prelude.length" && subject argument
      _ -> False
    spine expression = case unlocated expression of
      Apply function argument -> spine function ++ [argument]
      other -> [other]
    mirrored op = fromMaybe op (lookup op [("<", ">"), ("<=", ">="), (">", "<"), (">=", "<=")])
    comparison op bound = lookup op
      [ (">=", ("min", "must be at least " ++ bound)), (">", ("min", "must be greater than " ++ bound))
      , ("<=", ("max", "must be at most " ++ bound)), ("<", ("max", "must be less than " ++ bound))
      , ("==", ("equals", "must be " ++ bound)), ("!=", ("notEquals", "must not be " ++ bound)) ]
    measure = if baseType ty == Named "Text" then " characters" else " items"
    measured op bound = lookup op
      [ (">=", ("minLength", "must have at least " ++ bound ++ measure)), (">", ("minLength", "must have more than " ++ bound ++ measure))
      , ("<=", ("maxLength", "must have at most " ++ bound ++ measure)), ("<", ("maxLength", "must have fewer than " ++ bound ++ measure))
      , ("==", ("length", "must have exactly " ++ bound ++ measure)) ]

-- | A record's fields without the carriers of its labels and rule clauses:
-- the type every later stage sees.
plainDeclaration :: DataTypeDeclaration -> DataTypeDeclaration
plainDeclaration declaration = declaration { dataTypeConstructors =
  [constructor { dataConstructorFields = [(label, plainType ty) | (label, ty) <- dataConstructorFields constructor] }
  | constructor <- dataTypeConstructors declaration] }
  where
    plainType ty = case ty of
      Refined binder inner predicate -> Refined binder (plainType inner) (plain . unmarked <$> predicate)
      Applied name inner -> Applied name (plainType inner)
      Application name arguments -> Application name (map plainType arguments)
      other -> other
    plain expression = case expression of
      Located range inner -> Located range (plain inner)
      Binary "&&" left right -> Binary "&&" (plain left) (plain right)
      Apply (Var marker) inner | ruleLabelPrefix `isPrefixOf` marker || recordRulePrefix `isPrefixOf` marker || marker == unlessAbsentMarker -> plain inner
      Apply (Apply (Var marker) _) inner | marker == ruleMessageMarker -> plain inner
      other -> other

-- | An expression without `unless absent`, name and message markers,
-- wherever they are: inside a payload's or an item's restriction too.
unmarked :: Expr -> Expr
unmarked expression = case expression of
  Located range inner -> Located range (unmarked inner)
  Apply (Var marker) inner | marker == unlessAbsentMarker || ruleLabelPrefix `isPrefixOf` marker -> unmarked inner
  Apply (Apply (Var marker) _) inner | marker == ruleMessageMarker -> unmarked inner
  Apply function argument -> Apply (unmarked function) (unmarked argument)
  Binary op left right -> Binary op (unmarked left) (unmarked right)
  Unary op inner -> Unary op (unmarked inner)
  ListLit items -> ListLit (map unmarked items)
  ConstructLit name items -> ConstructLit name (map unmarked items)
  MatchExpr value branches -> MatchExpr (unmarked value) [MatchBranch tag names (unmarked body) | MatchBranch tag names body <- branches]
  AllElementsExpr value binder predicate -> AllElementsExpr (unmarked value) binder (unmarked predicate)
  AllPayloadsExpr value predicates -> AllPayloadsExpr (unmarked value) [(binder, unmarked body) | (binder, body) <- predicates]
  other -> other

-- | The markers the parser leaves for this module. ref:DEC-rule-names-and-absence
markers :: [String]
markers = [ruleLabelPrefix, recordRulePrefix, absentMarker, requiredMarker, unlessAbsentMarker, ruleMessageMarker, blankMeansAbsentMarker, blankAsciiMeansAbsentMarker, reportedPrefix]

-- | A declaration with absence written out, where it has a marker.
resolvedDeclaration :: DataTypeDeclaration -> Either (Maybe Location, String) DataTypeDeclaration
resolvedDeclaration declaration
  | any (`isInfixOf` show declaration) markers = either (\problem -> Left (Just (spanStart (dataTypeSpan declaration)), problem)) (Right . fst) (resolveRecord declaration)
  | otherwise = Right declaration

-- | Calls of the unit's own definitions replaced by their bodies, as a
-- field's restriction is where a value is built (LawSpec.Data), so the
-- totality audit sees the validator's conditions as the record's own.
unfolded :: M.Map String FunctionDefinition -> Expr -> Expr
unfolded definitions = go (3 :: Int)
  where
    go depth expression = case expression of
      Located range inner -> Located range (go depth inner)
      Binary op left right -> Binary op (go depth left) (go depth right)
      Unary op inner -> Unary op (go depth inner)
      ListLit items -> ListLit (map (go depth) items)
      ConstructLit name fields -> ConstructLit name (map (go depth) fields)
      AllElementsExpr value binder predicate -> AllElementsExpr (go depth value) binder (go depth predicate)
      Apply _ _ -> case spine expression of
        Var name : arguments
          | depth > 0, Just definition <- M.lookup name definitions
          , length arguments == length (functionArguments definition)
          , name `notElem` exprVars (functionBody definition) ->
              go (depth - 1) (replaceExprVars (zip (map fst (functionArguments definition)) (map (go depth) arguments)) (functionBody definition))
        function : arguments -> foldl Apply (go depth function) (map (go depth) arguments)
        [] -> expression
      other -> other
    spine expression = case expression of
      Apply function argument -> spine function ++ [argument]
      Located _ inner -> spine inner
      other -> [other]

-- Expression builders, in the shapes the parser gives the same source.
select :: Expr -> Expr -> Expr -> Expr
select condition yes no = foldl Apply (Var "prelude.select") [condition, yes, no]

access :: String -> Expr -> Expr
access label record = Apply (Var (fieldAccessPrefix ++ label)) record

updated :: Expr -> String -> Expr -> Expr
updated record label value = Apply (Apply (Var (fieldUpdatePrefix ++ label)) record) value

bound :: String -> Expr -> Expr -> Expr
bound name value body = MatchExpr value [MatchBranch letTag [name] body]

call :: String -> [Expr] -> Expr
call name = foldl Apply (Var name)

-- | Texts joined in order. The appends form a balanced tree, so a record of
-- many fields nests its rendering a few levels deep and not one per field.
joined :: [Expr] -> Expr
joined pieces = case pieces of
  [] -> StringLit ""
  [piece] -> piece
  _ -> let (front, back) = splitAt ((length pieces + 1) `div` 2) pieces
       in call "prelude.append" [joined front, joined back]

containsText :: Expr -> Expr -> Expr
containsText text part = call "prelude.contains" [text, part]

-- | Adds what the unit's records ask for. A failure names the record.
elaborateContracts :: [String] -> Unit -> Either (Maybe Location, String) Unit
elaborateContracts demand unit = do
  resolvedTypes <- mapM resolvedDeclaration (dataTypes unit)
  let maskings = maskingDeclarations unit
      declared name = [declaration | declaration <- dataTypes unit, dataTypeName declaration == name]
      definitions = M.fromList [(functionName definition, definition) | definition <- functionDefinitions unit]
      taken = map dataTypeName (dataTypes unit) ++ map fst (functions unit) ++ M.keys definitions
  forM_ maskings $ \masking -> do
    let failed message = Left (Just (spanStart (maskingSpan masking)), "masking " ++ maskingRecord masking ++ ": " ++ message)
    when (null (declared (maskingRecord masking))) (failed "this unit declares no such record")
    when (length [() | other <- maskings, maskingRecord other == maskingRecord masking] > 1) (failed "the record has more than one masking block")
    let labels = [label | (label, _) <- maskingFields masking]
    unless (length labels == length (nub labels)) (failed "a field is masked twice")
  contracts <- fmap concat $ forM (dataTypes unit) $ \declaration -> do
    let record = dataTypeName declaration
        at = Just (spanStart (dataTypeSpan declaration))
        failed message = Left (at, message)
        masks = concat [[(label, mask) | (label, mask) <- maskingFields masking] | masking <- maskings, maskingRecord masking == record]
        asked = not (null masks) || any (`elem` demand) (contractNames record)
        marked = any (`isInfixOf` show declaration) markers
        isRecord = case dataTypeConstructors declaration of
          [constructor] -> dataConstructorName constructor == record && null (dataConstructorEquations constructor)
          _ -> False
        own = [name | name <- contractNames record, name `elem` taken]
    if not (asked || marked) || not isRecord then
      if null masks then pure [] else failed ("masking " ++ record ++ ": only a record has fields to mask")
    -- A unit that declares one of the names itself (a workflow step called
    -- validateOrder, say) asked for nothing: its record is left as it is,
    -- whatever its restrictions look like.
    else if null masks && not marked && not (null own) then pure []
    else do
      rules <- either failed Right (recordRules declaration)
      let summary generated = RecordContract record
            [ContractRule (ruleId rule) (ruleReported rule) (ruleKind rule) (ruleMessage rule) | rule <- rules] masks generated
      -- A unit that declares one of the names itself keeps it.
      if not asked || (null masks && not (null own)) then pure [(summary False, Nothing)] else do
        forM_ (take 1 own) $ \name ->
          failed ("masking " ++ record ++ ": the unit already declares " ++ name ++ ", which masking generates")
        unless (null (dataTypeParameters declaration))
          (failed (record ++ " has type parameters; a validator is generated for a record without them"))
        generated <- either failed Right (generate (keyedDemand demand) unit definitions declaration rules masks)
        pure [(summary True, Just generated)]
  -- Two records whose generated names meet (Order and OrderWith both give
  -- maskedOrderWith; Order and OrderDraft both give maskedOrderDraft) would
  -- leave one name for two functions.
  let producing = [(contractRecord contract, generatedNames contract) | (contract, Just _) <- contracts]
  forM_ [(first, second, name) | (first, names) : later <- tails producing, (second, others) <- later, name <- names, name `elem` others] $
    \(first, second, name) ->
      Left ( listToMaybe [spanStart (dataTypeSpan declaration) | declaration <- dataTypes unit, dataTypeName declaration == second]
           , "the records " ++ first ++ " and " ++ second ++ " would both be given the name " ++ name ++
             ": rename one of them, since a name that ends in With or Draft after another record's name reads as that record's" )
  let additions = [generated | (_, Just generated) <- contracts]
      plain = unit { dataTypes = map plainDeclaration resolvedTypes }
      leftover = [prefix | prefix <- [ruleLabelPrefix, recordRulePrefix, ruleMessageMarker], prefix `isInfixOf` show (dataTypes plain)]
      elsewhere = [marker | marker <- [absentMarker, requiredMarker, unlessAbsentMarker], marker `isInfixOf` show (dataTypes plain, functionDefinitions unit, laws unit)]
  unless (null leftover)
    (Left (Nothing, "`as <name>` names one whole restriction of a record's field: write it after a restriction that `and` joins to the others, outside any parentheses"))
  unless (null elsewhere)
    (Left (Nothing, "`is absent`, `is required` and `unless absent` are written in a record's field restrictions and rules, where the field's type says what absent means (" ++ absentMeaning ++ ")"))
  let newDefinitions = concat [definitions' | Generated _ definitions' _ <- additions]
      signature definition = (functionName definition, foldr Arrow (functionResult definition) (map snd (functionArguments definition)))
  pure plain
    { dataTypes = dataTypes plain ++ concat [types | Generated types _ _ <- additions]
    , functions = functions plain ++ map signature newDefinitions
    , functionDefinitions = functionDefinitions plain ++ newDefinitions
    , declarationSpans = declarationSpans plain ++ [(functionName definition, functionSpan definition) | definition <- newDefinitions]
    , laws = laws plain ++ concat [laws' | Generated _ _ laws' <- additions]
    , recordContracts = map fst contracts
    }

-- | What one record adds to its unit.
data Generated = Generated [DataTypeDeclaration] [FunctionDefinition] [Law]

generate :: Bool -> Unit -> M.Map String FunctionDefinition -> DataTypeDeclaration -> [Rule] -> [(String, FieldMask)] -> Either String Generated
generate keyed unit definitions declaration rules masks = do
  forM_ fields $ \(label, ty) -> when (named ty)
    (Left (validatorName record ++ ": the field " ++ label ++ " has a named refinement, which is not validated yet; write its restriction in the record"))
  forM_ masks $ \(label, mask) -> do
    ty <- maybe (Left ("masking " ++ record ++ ": the record has no field " ++ label)) Right (lookup label drafted)
    case mask of
      MaskHash (Just algorithm) | algorithm `notElem` hashAlgorithms ->
        Left ("masking " ++ record ++ ": " ++ algorithm ++ " is not a hash this version has; write " ++ intercalate " or " (map ("hash " ++) hashAlgorithms))
      MaskDigest (Just algorithm) | algorithm `notElem` hashAlgorithms ->
        Left ("masking " ++ record ++ ": " ++ algorithm ++ " is not a digest this version has; write " ++ intercalate " or " (map ("digest " ++) hashAlgorithms))
      MaskLast count | count < 1 -> Left ("masking " ++ record ++ ": last " ++ show count ++ " shows nothing; write hidden")
      _ | mask /= MaskHidden && ty /= Named "Text" -> Left ("masking " ++ record ++ ": " ++ label ++ " is not a Text, so it can only be shown as hidden")
      _ -> Right ()
  forM_ [rule | rule <- rules, ruleWhole rule] $ \rule ->
    unless (exemplified (ruleId rule))
      (Left (record ++ ": the rule " ++ ruleId rule ++ " is of the whole record, so no draft that breaks it alone can be generated; give an example that ends `fails with " ++ ruleId rule ++ "`"))
  forM_ [name | name <- map functionName replacers, name `elem` map fst (functions unit)] $ \name ->
    Left (record ++ ": the unit already declares " ++ name ++ ", which the laws of its rules generate; rename it")
  pure (Generated [draftType] ([draftOf, violations, validator] ++ replacers ++ renderers) (passes : isolating ++ hiding))
  where
    record = dataTypeName declaration
    range = dataTypeSpan declaration
    Span start _ = range
    fields = concat [dataConstructorFields constructor | constructor <- dataTypeConstructors declaration]
    drafted = [(label, baseType ty) | (label, ty) <- fields]
    labels = map fst fields
    named ty = "RefinementApp" `isInfixOf` show ty
    draftType = DataTypeDeclaration (draftName record) [] [ConstructorDeclaration (draftName record) drafted range []] range Nothing
    violationType = Applied "List" (Named "Violation")
    -- Names no field has.
    fresh base = head [candidate | suffix <- [0 :: Int ..], let candidate = base ++ replicate suffix '_', candidate `notElem` labels]
    draft = fresh "draft"
    value = fresh "value"
    -- The body, with each field name it reads bound to the draft's value.
    withFields subject body = foldr (\label rest -> bound label (access label (Var subject)) rest) body
      [label | label <- labels, label `elem` exprVars body]
    draftOf = FunctionDefinition (draftOfName record) [(value, Named record)] (Named (draftName record)) []
      (ConstructLit (draftName record) [access label (Var value) | label <- labels]) range
    maskOf label = lookup label masks
    -- A field's value as a person may read it, where it has a text form.
    shown = shownUnder Nothing
    -- Under a key a hashed field shows its hash, and a record inside this
    -- one is rendered under the same key.
    shownUnder key label ty = case maskOf label of
      Just MaskHidden -> Just (StringLit "***")
      Just MaskEmail -> Just (call "prelude.maskEmail" [Var label])
      Just (MaskLast count) -> Just (call "prelude.maskLast" [Number count, Var label])
      -- A checked definition is pure and has no key, so maskedR hides a
      -- hashed field; a target's native rendering shows the keyed digest
      -- (Backend.maskedRenderingTargets). ref:DEC-masking
      Just (MaskHash algorithm) -> Just (case key of
        Nothing -> StringLit "***"
        Just secret -> call ("prelude.maskHash" ++ maybe "" capitalised algorithm) [Var secret, Var label])
      -- A digest needs no key, so every rendering shows it. Its context is
      -- the field's own, whichever of the record and its draft is rendered.
      Just (MaskDigest algorithm) -> Just (call ("prelude.maskDigest" ++ maybe "" capitalised algorithm ++ "In")
        [StringLit (digestContext (unitName unit) record label), Var label])
      Nothing -> case ty of
        Named "Text" -> Just (Var label)
        Named "Bool" -> Just (select (Var label) (StringLit "true") (StringLit "false"))
        Named name | isInteger name -> Just (call "prelude.textOf" [Var label])
                   | name `elem` [maskingRecord masking | masking <- maskingDeclarations unit] -> Just (case key of
                       Nothing -> call (maskedName name) [Var label]
                       Just secret -> call (maskedWithName name) [Var secret, Var label])
        _ -> Nothing
    violation rule = ConstructLit "Violation"
      [ StringLit (ruleId rule)
      , maybe (ConstructLit "Absent" []) (\label -> ConstructLit "Present" [StringLit label]) (ruleReported rule)
      , case (if ruleVerbatim rule || ruleWhole rule then Nothing else ruleField rule) >>= \label -> lookup label drafted >>= shown label of
          Just text -> joined [StringLit (ruleMessage rule ++ ", but was "), text]
          Nothing -> StringLit (ruleMessage rule) ]
    -- From the last rule to the first: the violations after a rule, then the
    -- rule's own before them when it is broken. Each rule is decided into a
    -- binding, and each list is a binding of its own that reads the one
    -- before it, in sequence, so the generated code stays
    -- flat however many rules there are (a binding whose value held the rest
    -- nested one level per rule, which F#'s parser refused past about twenty).
    -- ref:DEC-independent-refinement-obligations
    violations = FunctionDefinition (violationsName record) [(draft, Named (draftName record))] violationType []
      (withFields draft (foldr (\(index, rule) continue previous ->
          let after = fresh ("rest" ++ show index)
              holds = fresh ("holds" ++ show index)
          in bound holds (rulePredicate rule)
               (bound after (select (Var holds) previous (ConstructLit "Cons" [violation rule, previous])) (continue (Var after))))
        id (reverse (zip [1 :: Int ..] rules)) (ConstructLit "Nil" []))) range
    validator = FunctionDefinition (validatorName record) [(draft, Named (draftName record))]
      (Application "Either" [violationType, Named record]) []
      -- Each rule is decided into a binding of its own, then one condition
      -- joins the bindings, rather than one conditional per rule: the audit
      -- assumes each rule alike, and the generated code is a flat sequence
      -- and one chain of names however many rules there are (a nesting per
      -- rule broke the Java formatter's line limit past about fifteen rules).
      -- Rules are total, so deciding each before the condition changes no
      -- result. ref:DEC-independent-refinement-obligations
      (withFields draft (case zip [1 :: Int ..] (map (unfolded definitions . rulePredicate) rules) of
          [] -> valid
          conditions ->
            let names = [fresh ("holds" ++ show index) | (index, _) <- conditions]
            in foldr (\(name, (_, condition)) rest -> bound name condition rest)
                 (select (foldl1 (Binary "&&") (map Var names)) valid
                   (ConstructLit "Left" [call (violationsName record) [Var draft]]))
                 (zip names conditions))) range
    valid = ConstructLit "Right" [ConstructLit record (map Var labels)]
    law title description proposition = Law (record ++ " " ++ title) [] [] proposition description
      "LawSpec generates the validator; this law checks every target runs it as specified" [] [] start [] emptyLawMetadata
    passes = law "passes its own validator" ("every " ++ record ++ " is what " ++ validatorName record ++ " gives for its draft")
      (Forall [(value, Named record)] (Equal (call (validatorName record) [call (draftOfName record) [Var value]]) (ConstructLit "Right" [Var value])))
    -- Whether the unit already says, by an example, what a rule's failure is.
    exemplified identity = ("Apply (Apply (Var \"prelude.failsWithRule\") (StringLit " ++ show identity ++ "))") `isInfixOf` show (laws unit)
    -- For a field rule: a valid record, and another value for the field that
    -- breaks this rule and no other rule that reads the field.
    -- The rules each field's laws are generated for.
    isolated = [ (rule, label, ty) | rule <- rules, not (ruleWhole rule), Just label <- [ruleField rule], Just ty <- [lookup label drafted]
               , not (exemplified (ruleId rule)) ]
    -- One builder per field those laws replace: a record's draft with that
    -- field replaced. Each law calls it instead of spelling out the whole
    -- record again, so a law's generated test stays the same size however
    -- many fields the record has. ref:DEC-independent-refinement-obligations
    replacers =
      [ FunctionDefinition (replacerName record label) [(value, Named record), (replacement, ty)] (Named (draftName record)) []
          (updated (call (draftOfName record) [Var value]) label (Var replacement)) range
      | (label, ty) <- drafted, label `elem` [label' | (_, label', _) <- isolated] ]
    replacement = fresh "replacement"
    isolating =
      [ law ("reports " ++ ruleId rule ++ " alone") ("a draft that breaks only " ++ ruleId rule ++ " fails with it and nothing else")
          (Forall [(value, Named record), (candidate, ty)]
            (Implies (foldr1 (Binary "&&") (Unary "!" (moved (rulePredicate rule)) : map (moved . rulePredicate) others))
              (Equal (call "prelude.violatedRules" [call (violationsName record) [call (replacerName record label) [Var value, Var candidate]]])
                (ListLit [StringLit (ruleId rule)]))))
      | (rule, label, ty) <- isolated
      , let candidate = fresh "candidate"
            moved = replaceExprVars ((label, Var candidate) : [(other, access other (Var value)) | other <- labels, other /= label])
            others = [other | other <- rules, ruleId other /= ruleId rule, label `elem` exprVars (rulePredicate other)] ]
    rendering = renderingUnder Nothing
    renderingUnder key subject = withFields subject (joined ([StringLit (record ++ "{")] ++
      concat [[StringLit ((if index > 0 then ", " else "") ++ label ++ "="), fromMaybe (StringLit "_") (shownUnder key label ty)]
             | (index, (label, ty)) <- zip [0 :: Int ..] drafted] ++ [StringLit "}"]))
    renderers = if null masks then [] else
      [ FunctionDefinition (maskedDraftName record) [(draft, Named (draftName record))] (Named "Text") [] (rendering draft) range
      , FunctionDefinition (maskedName record) [(value, Named record)] (Named "Text") []
          (call (maskedDraftName record) [call (draftOfName record) [Var value]]) range ] ++
      if not keyed then [] else
        [ FunctionDefinition (maskedDraftWithName record) [(secret, keyType), (draft, Named (draftName record))] (Named "Text") []
            (renderingUnder (Just secret) draft) range
        , FunctionDefinition (maskedWithName record) [(secret, keyType), (value, Named record)] (Named "Text") []
            (call (maskedDraftWithName record) [Var secret, call (draftOfName record) [Var value]]) range ]
    secret = fresh "key"
    -- A hash key is 32 bytes; the definition asks it of its caller.
    keyType = Refined secret (Named "Bytes") (Just (Binary "==" (call "prelude.length" [Var secret]) (Number 32)))
    capitalised name = case name of
      first : rest -> toUpper first : rest
      [] -> []
    hiding =
      [ case (mask, ty) of
          (MaskHidden, other) | other /= Named "Text" ->
            law ("hides " ++ label) ("the rendering of a " ++ record ++ " does not depend on " ++ label)
              (Forall [(draft, Named (draftName record)), (another, Named (draftName record))]
                (Equal (call (maskedDraftName record) [updated (Var draft) label (access label (Var another))]) (call (maskedDraftName record) [Var draft])))
          _ ->
            let secret = case mask of
                  MaskLast count -> joined [StringLit maskSentinel, Var filler, StringLit (replicate (fromInteger count) '0')]
                  MaskEmail -> joined [StringLit ("a" ++ maskSentinel), Var filler, StringLit "@example.org"]
                  _ -> joined [Var filler, StringLit maskSentinel, Var filler]
                changed = updated (Var draft) label secret
            in law ("masks " ++ label) ("what the mask of " ++ label ++ " hides shows in no rendering of a " ++ record ++ " and in no violation message")
              (Forall [(draft, Named (draftName record)), (filler, Named "Text")]
                (Implies (Unary "!" (containsText (call (maskedDraftName record) [Var draft]) (StringLit maskSentinel)))
                  (Holds (Binary "&&" (Unary "!" (containsText (call (maskedDraftName record) [changed]) (StringLit maskSentinel)))
                    (call "prelude.messagesHide" [StringLit maskSentinel, call (violationsName record) [changed]])))))
      | (label, mask) <- masks, Just ty <- [lookup label drafted]
      , let another = fresh "another"
            filler = fresh "filler" ]
