-- | Native declarations and bridges consume resolved Core, never surface syntax.
module LawSpec.RustData (namesFor, emitRustData, rustDataType, rustDataTypeWithParameters, rustFieldBoxed) where

import System.IO.Unsafe (unsafePerformIO)
import LawSpec.Memo (newPersistentTableByShow, Table, memoized)
import qualified LawSpec.Dependencies as Identity
import qualified LawSpec.Typed.EmissionContext as EmissionContext
import LawSpec.DataNames (qualifiedDataName, caseInsensitiveCounts, ambiguous, fieldClosed)
import Control.Monad (unless, forM)
import Data.Char (isAscii, isAlphaNum, isLetter, isUpper, toLower, ord)
import Data.List (nub, intercalate, find)
import Numeric (showHex)
import qualified LawSpec.Core as C
import LawSpec.Core.Types (makeRegistry, checkType, freeExistentials, keyedRequirements)
import LawSpec.Collections (collectionContainer)
import LawSpec.Time (isDurationType)
import qualified LawSpec.Core.Schema as S
import LawSpec.Scalar (nativeRepresentation)
import qualified LawSpec.Code.Doc as D
import qualified LawSpec.RustExpr as E
import qualified LawSpec.RustLayout as L
import qualified Data.Map.Strict as M
import LawSpec.RecordNames (recordDisplayNames)
import LawSpec.Naming (NameKind(..), claimAll, scopeWith, nativeIdentifier)

nativeDocumentTable :: Table (Either String D.Doc)
nativeDocumentTable = unsafePerformIO (newPersistentTableByShow "public-rust-data" (4 * 1024 * 1024))
{-# NOINLINE nativeDocumentTable #-}

type Names = [(String, String)]

namesFor :: [C.DataDeclaration] -> Either String Names
namesFor declarations = do
  -- An anonymous record is named from where it is used (LawSpec.RecordNames).
  let display = recordDisplayNames declarations
      original = [(C.idText (C.dataId d), M.findWithDefault (C.dataName d) (C.dataId d) display) | d <- declarations]
      originalCounts = caseInsensitiveCounts original
      qualifiedCounts = caseInsensitiveCounts qualified
      qualified = [(identity, if ambiguous originalCounts name then qualifiedDataName identity else name) | (identity,name) <- original]
      names = [(identity, if ambiguous qualifiedCounts name then name ++ "_" ++ concatMap (\c -> showHex (ord c) "_") identity else name) | (identity,name) <- qualified]
  mapM_ (identifier . snd) names
  unless (length names == length (nub (map (map toLower . snd) names))) (Left "conflicting Rust data identities")
  mapM (\(identity,name) -> do native <- identifier name; pure (identity,native)) names

identifier :: String -> Either String String
identifier name = do
  let valid = case name of
        c:cs -> isAscii c && (isLetter c || c == '_') && all (\x -> isAscii x && (isAlphaNum x || x == '_')) cs
        [] -> False
      keywords = words "as async await break const continue dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return static struct trait true type unsafe use where while abstract become box do final macro override priv typeof unsized virtual yield try gen union"
  unless (valid && name `notElem` ["_", "Self", "self", "super", "crate"]) (Left ("invalid Rust data identifier: " ++ name))
  pure (if name `elem` keywords then "r#" ++ name else name)

-- | Types are checked against the registry before rendering, so an unknown type
-- is a compiler error rather than uncompilable Rust.
rustDataType :: [C.DataDeclaration] -> C.Type -> Either String String
rustDataType declarations ty = do
  registry <- makeRegistry declarations
  checkType registry ty
  names <- namesFor declarations
  typeText names [] ty

-- | Native boundary converters reuse the canonical representation and recursive
-- indirection choices rather than guessing target field storage independently.
rustDataTypeWithParameters :: [C.DataDeclaration] -> [(C.Id,String)] -> C.Type -> Either String String
rustDataTypeWithParameters declarations parameters ty = do
  names <- namesFor declarations
  typeText names parameters ty

-- | A recursive field must be boxed, or the Rust type would have infinite size.
rustFieldBoxed :: [C.DataDeclaration] -> C.Id -> C.Type -> Bool
rustFieldBoxed declarations owner ty = case ty of
  C.Constructor name _ -> name `elem` map (C.idText . C.dataId) declarations &&
    any (reaches []) (inlineNames ty)
  _ -> False
  where
    reaches visited name
      | name == C.idText owner = True
      | name `elem` visited = False
      | otherwise = any (reaches (name:visited))
          [dependency | declaration <- declarations, C.dataId declaration == C.Id name,
            constructor <- C.dataConstructors declaration, field <- C.constructorFields constructor,
            dependency <- inlineNames (C.binderType field)]

typeText :: Names -> [(C.Id,String)] -> C.Type -> Either String String
typeText = typeTextScoped "crate::lawspec_data::"

typeTextScoped :: String -> Names -> [(C.Id,String)] -> C.Type -> Either String String
typeTextScoped scope names parameters ty = case ty of
  C.TypeVariable variable -> maybe (Left "unbound Rust data parameter") Right (lookup variable parameters)
  -- A Duration is a std::time::Duration.
  C.Constructor name [] | isDurationType name -> pure "std::time::Duration"
  -- Built-in collections are native; a Stack is a Vec whose top is last.
  C.Constructor name arguments | Just short <- collectionContainer name -> do
    args <- mapM argument arguments
    pure $ case short of
      "Set" -> applied "std::collections::BTreeSet" args
      "KeyVal" -> applied "std::collections::BTreeMap" args
      "Stack" -> applied "std::vec::Vec" args
      _ -> applied "std::collections::VecDeque" args
  C.Constructor name arguments -> do
    args <- mapM argument arguments
    case lookup name names of
      Just native -> pure (applied (scope ++ native) args)
      Nothing -> case (name,args) of
        ("List",[_]) -> pure (applied "std::vec::Vec" args)
        ("Maybe",[_]) -> pure (applied "std::option::Option" args)
        ("Either",[_,_]) -> pure (applied "ls::Either" args)
        (n,[_]) | n `elem` ["Nullable", "Optional"] -> pure (applied ("ls::" ++ n) args)
        (_,[]) -> maybe (Left ("no Rust representation for " ++ name)) (Right . qualifyNative) (nativeRepresentation "rust" name)
        _ -> Left ("no Rust data representation for " ++ show ty)
  _ -> Left ("no Rust data representation for " ++ show ty)
  where
    qualifyNative "String" = "std::string::String"
    qualifyNative "Vec<u8>" = "std::vec::Vec<u8>"
    qualifyNative other = other
    argument (C.TypeArgument t) = typeTextScoped scope names parameters t
    argument _ = Left "indexed Rust data is not supported"

applied :: String -> [String] -> String
applied name [] = name
applied name args = name ++ "<" ++ intercalate ", " args ++ ">"

-- | Vec provides indirection. Other containers have inline payloads; record the
-- dependencies they expose so mutually recursive declarations are boxed too.
inlineNames :: C.Type -> [String]
inlineNames (C.Constructor "List" _) = []
inlineNames (C.Constructor name _) | collectionContainer name /= Nothing || isDurationType name = []
inlineNames (C.Constructor name arguments) = name : concat [inlineNames t | C.TypeArgument t <- arguments]
inlineNames _ = []

-- | LawSpec data become Rust structs and enums. ref:DEC-idiomatic-generated-types
emitRustData :: D.Layout -> [C.DataDeclaration] -> Either String String
emitRustData layout declarations = do
  registry <- makeRegistry declarations
  names <- namesFor declarations
  -- Keyed data can be a BTreeSet element or BTreeMap key, so it is ordered
  -- natively too (existential fields are dynamic values, which are not).
  let keyed declaration = fieldClosed (all (null . C.constructorExistentials) . C.dataConstructors) declarations declaration &&
        either (const False) (const True) (keyedRequirements registry
          (C.Constructor (C.idText (C.dataId declaration)) [C.TypeArgument (C.TypeVariable p) | p <- C.dataParameters declaration]))
  let graph = Identity.dependencyGraph declarations []
      allocated = [(C.Id identity,name) | (identity,name) <- names]
      cachedDefinition declaration =
        let context = show (keyed declaration) ++ EmissionContext.declarationContext graph declarations allocated declaration
            selected = [(C.idText identity,name) | (identity,name) <- EmissionContext.selectedDeclarationNames graph declarations allocated declaration]
        in memoized nativeDocumentTable (Identity.fullKey graph ("public-rust-data:" ++ context) declaration)
          (definition selected (keyed declaration) declaration)
  definitions <- mapM cachedDefinition [d | d <- declarations, collectionContainer (C.idText (C.dataId d)) == Nothing,
    not (isDurationType (C.idText (C.dataId d)))]
  pure (D.render layout (D.text "// Generated by LawSpec. Do not edit." <> D.hardline <>
    D.text "use crate::lawspec_runtime as ls;" <> D.hardline <> D.hardline <>
    D.joinWith (D.hardline <> D.hardline) definitions <> D.hardline))
  where
    dependencies name = maybe [] (concatMap (concatMap (inlineNames . C.binderType) . C.constructorFields) . C.dataConstructors)
      (find ((== C.Id name) . C.dataId) declarations)
    reaches owner visited name
      | owner == name = True
      | name `elem` visited = False
      | otherwise = any (reaches owner (name:visited)) (dependencies name)
    -- A handle type is the runtime's handle: adapters make one around their
    -- own native value, and LawSpec never builds or opens it.
    definition names _ declaration | C.dataHandle declaration = do
      name <- maybe (Left "unplanned Rust declaration") Right (lookup (C.idText (C.dataId declaration)) names)
      pure (D.text ("/// A handle: only adapters create one, with ls::Handle::new.") <> D.hardline <>
        D.text ("pub type " ++ name ++ " = ls::Handle;"))
    definition names ordered declaration = do
      name <- maybe (Left "unplanned Rust declaration") Right (lookup (C.idText (C.dataId declaration)) names)
      let parameters = zip (C.dataParameters declaration) [candidate | n <- [0::Int ..], let candidate = "T" ++ show n, candidate `notElem` map snd names]
          parameterNames = map snd parameters
          owner = C.idText (C.dataId declaration)
          variants = C.dataConstructors declaration
          product = C.productDeclaration declaration
          -- A product is a struct named after its type; its constructor
          -- path is Self rather than Self::Tag.
          path tag = if product then "Self" else "Self::" ++ tag
          -- Rust requires each generic parameter to occur outside a recursive
          -- cycle. PhantomData records parameters which have no such field.
          independent variable ty = case ty of
            C.TypeVariable v -> v == variable
            C.Constructor n args | not (reaches owner [] n) -> any (\a -> case a of C.TypeArgument t -> independent variable t; _ -> False) args
            _ -> False
          phantom = [n | (v,n) <- parameters, not (any (any (independent v . C.binderType) . C.constructorFields) variants)]
          markerType = "std::marker::PhantomData<" ++ tupleType phantom ++ ">"
          generic = applied name parameterNames
          implHead bound = "impl" ++ (if null parameters then "" else "<" ++ intercalate ", " [n ++ ": ls::" ++ bound | n <- parameterNames] ++ ">") ++ " ls::" ++ bound ++ " for " ++ generic
          existentials = concatMap C.constructorExistentials variants
          mentionsExistential ty = case ty of
            C.TypeVariable v -> v `elem` existentials
            C.Constructor _ args -> or [mentionsExistential t | C.TypeArgument t <- args]
            C.Arrow a b -> mentionsExistential a || mentionsExistential b
          -- A GADT case's existential fields hold checked dynamic values: an
          -- enum cannot introduce types of its own per variant.
          fieldType ty | mentionsExistential ty = Right "ls::Value"
          fieldType ty = case ty of
            C.Constructor n _ | n `elem` map fst names && any (reaches owner []) (inlineNames ty) ->
              (\t -> "std::boxed::Box<" ++ t ++ ">") <$> typeTextScoped "" names parameters ty
            C.Constructor n args | n `elem` ["Maybe", "Either", "Nullable", "Optional"] -> do
              children <- forM args $ \a -> case a of C.TypeArgument t -> fieldType t; _ -> Left "indexed Rust field"
              pure (applied (if n == "Maybe" then "std::option::Option" else "ls::" ++ n) children)
            _ -> typeTextScoped "" names parameters ty
      let hasUnitVariant = null phantom && any (\variant -> null (C.constructorFields variant) &&
            null (freeExistentials declaration variant)) variants
      rendered <- forM variants $ \variant -> do
        tag <- identifier (C.constructorName variant)
        declaredFields <- forM (C.constructorFields variant) $ \field -> do
          fieldName <- identifier (C.binderName field)
          ty <- fieldType (C.binderType field)
          pure (fieldName,ty)
        -- Each field-only existential's type travels as a witness string.
        let free = length (freeExistentials declaration variant)
            fields = declaredFields ++ [(S.witnessFieldName free k, "String") | k <- [0 .. free - 1]]
        unless (length fields == length (nub (map fst fields)) && all ((/= "_lawspec_marker") . fst) fields)
          (Left "conflicting Rust data fields")
        let marker = [("_lawspec_marker",markerType) | not (null phantom)]
            recordFields = fields ++ marker
            patternFields = [if local == f then f else f ++ ": " ++ local | ((f,_), local) <- zip fields locals] ++ ["_lawspec_marker: _" | not (null phantom)]
            record limit prefix fs = D.text prefix <> (if null fs then mempty else if length (intercalate ", " fs) > limit then D.text " " <> D.block 4 (D.joinWith D.hardline [D.text (f ++ ",") | f <- fs]) else D.text " " <>
              D.group (D.text "{" <> D.nest 4 (D.softline <> D.commaSep (map D.text fs) <> D.whenBroken (D.text ",")) <> D.softline <> D.text "}"))
            flatFields = intercalate ", " [f ++ ": " ++ t | (f,t) <- recordFields]
            variantDoc = if null recordFields then D.text (tag ++ ",") else
              D.text tag <> D.hardline <> D.block 4
                (if not hasUnitVariant && D.displayWidth flatFields <= 35 then D.text flatFields else
                  D.joinWith D.hardline [L.fieldDoc f t <> D.text "," | (f,t) <- recordFields]) <> D.text ","
            call function arguments = D.text function <>
              (if length (intercalate ", " (map (D.render D.Compact) arguments)) > 60
              then D.text "(" <> D.nest 4 (D.hardline <> D.joinWith D.hardline [a <> D.text "," | a <- arguments]) <> D.hardline <> D.text ")"
              else D.delimitTrailing 4 "(" ")" arguments)
            encodePattern = record 18 (path tag) patternFields
            encodeBody =
              L.stmts [L.Let "fields" (L.vecOf [L.call "ls::IntoValue::into_value" [L.atom local] | local <- locals])]
                (Just (L.call "ls::Value::Data" [L.method (L.atom (show (C.idText (C.constructorId variant)))) "into" [], L.atom "fields"]))
            encode = if product
              then (if null patternFields then mempty else D.text "let " <> encodePattern <> D.text " = self;" <> D.hardline) <> encodeBody
              else encodePattern <> D.text " =>" <> D.hardline <> D.block 4 encodeBody
            -- Each field is read into a local of its own name, unless that
            -- name is one the decoder uses.
            locals = fst (claimAll (scopeWith ["fields"]) [if all (\c -> not (isUpper c)) f then f else nativeIdentifier "rust" ValueName f | (f,_) <- fields])
            decoded = [if local == f then f else f ++ ": " ++ local | ((f,_), local) <- zip fields locals] ++ ["_lawspec_marker: std::marker::PhantomData" | not (null phantom)]
            resultRecord = if null phantom then record 18 (path tag) decoded else
              D.text (path tag ++ " ") <> D.block 4 (D.joinWith D.hardline [D.text (f ++ ",") | f <- decoded])
            -- The arm reads each field into its local, then makes the value.
            decode = L.armDoc (L.ArmOf (L.atom (show (C.idText (C.constructorId variant))))
              (Just (L.infixOp "==" (L.method (L.atom "fields") "len" []) (L.atom (show (length fields)))))
              (L.letIn ([L.Let "mut fields" (L.method (L.atom "fields") "into_iter" []) | not (null fields)] ++
                        [L.Let (local ++ ": " ++ t) (L.try' (L.call "ls::FromValue::from_value" [L.method (L.method (L.atom "fields") "next" []) "expect" [L.atom (show "constructor arity checked before consuming fields")]]))
                        | (local,(_,t)) <- zip locals fields])
                (L.call "Ok" [resultValue])))
            resultValue = L.struct (path tag) ([(f, L.atom local) | ((f,_), local) <- zip fields locals] ++
              [("_lawspec_marker", L.atom "std::marker::PhantomData") | not (null phantom)])
        pure (variantDoc,encode,decode,recordFields)
      let structFields = [L.fieldDoc ((if f == "_lawspec_marker" then "" else "pub ") ++ f) t <> D.text "," | (_,_,_,fs) <- rendered, (f,t) <- fs]
          -- Fields keep their LawSpec names, which Rust's lint may not call
          -- snake case.
          camelFields = or [any isUpper f | (_,_,_,fs) <- rendered, (f,_) <- fs]
          -- Two units' types of one name are told apart by a number after
          -- an underscore (Label_2), which the lint does not call camel case.
          numbered = '_' `elem` takeWhile (/= '<') generic
          declarationDoc = (if camelFields then D.text "#[allow(non_snake_case)]" <> D.hardline else mempty) <>
            (if numbered then D.text "#[allow(non_camel_case_types)]" <> D.hardline else mempty) <>
            D.text (if ordered then "#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]" else "#[derive(Clone, Debug)]") <> D.hardline <>
            if product then (if null structFields then D.text ("pub struct " ++ generic ++ ";")
              else D.text ("pub struct " ++ generic) <> D.hardline <> D.block 4 (D.joinWith D.hardline structFields)) else
            D.text ((if null variants then "pub struct " else "pub enum ") ++ generic) <> D.hardline <>
            D.block 4 (if null variants then D.text "_never: std::convert::Infallible," <>
              (if null parameters then mempty else D.hardline <> D.text ("_marker: std::marker::PhantomData<" ++ tupleType parameterNames ++ ">,"))
              else D.joinWith D.hardline [a | (a,_,_,_) <- rendered])
          encodeDoc = D.text (implHead "IntoValue") <> D.hardline <> D.block 4
            (D.text "fn into_value(self) -> ls::Value" <> D.hardline <> D.block 4
              (if null variants then D.text "match self._never {}" else
                if product then D.joinWith D.hardline [a | (_,a,_,_) <- rendered] else
                D.text "match self" <> D.hardline <> D.block 4 (D.joinWith D.hardline [a | (_,a,_,_) <- rendered])))
          decodeDoc = D.text (implHead "FromValue") <> D.hardline <> D.block 4
            (D.text "fn from_value(value: ls::Value) -> ls::Result<Self>" <> D.hardline <> D.block 4
              (D.text "let ls::Value::Data(tag, fields) = value" <> D.hardline <> D.text "else" <> D.hardline <> D.text "{" <> D.nest 4
                (D.hardline <> L.stmt (L.Semi (L.Return (Just (L.call "Err" [L.method (L.atom (show ("expected " ++ owner))) "into" []]))))) <> D.hardline <> D.text "};" <> D.hardline <>
                D.text "match tag.as_str()" <> D.hardline <> D.block 4 (D.joinWith D.hardline
                  ([a | (_,_,a,_) <- rendered] ++ [L.armDoc (L.Arm "_" Nothing (L.Block
                    [L.Let "message" (L.atom (show ("invalid constructor or fields for " ++ owner)))]
                    (Just (L.call "Err" [L.method (L.atom "message") "into" []]))))]))))
      pure (D.joinWith (D.hardline <> D.hardline) [declarationDoc,encodeDoc,decodeDoc])

-- | A tuple type of these types, as rustfmt writes it: (T,) for one.
tupleType :: [String] -> String
tupleType ts = case ts of
  [t] -> "(" ++ t ++ ",)"
  _ -> "(" ++ intercalate ", " ts ++ ")"
