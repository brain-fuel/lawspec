-- | A program's data in Swift: its schema (what the runtime checks), its
-- native types (structs and enums with associated values, indirect where
-- recursive), and the codecs between them. Values compare and order as
-- LawSpec does, through the runtime's Portable protocol.
-- ref:DEC-idiomatic-generated-types ref:DEC-typed-core-boundary
-- ref:DEC-swift-runtime-from-scratch
module LawSpec.Swift.Data
  ( Names, nativeType, nativeTy, codec, emitData, emitSchema, isRecord, isStruct, caseName, fieldName
  , nativeCollection, recursiveTypes, comparedParameters, typeParameterDeclarations
  ) where

import LawSpec.Naming (fieldHelperNames)
import qualified LawSpec.Core as C
import qualified LawSpec.Core.Schema as S
import qualified LawSpec.Code.Doc as D
import LawSpec.CorePersist ()
import qualified LawSpec.Dependencies as Identity
import LawSpec.Memo (newPersistentTableByShow, Table, memoized)
import System.IO.Unsafe (unsafePerformIO)
import LawSpec.Core.Types (makeRegistry, freeExistentials)
import LawSpec.Core.Total (constructorProofContracts)
import LawSpec.Scalar (Scalar(..), primitive, primitives, primitiveName)
import LawSpec.Testing (GeneratorRequirement(..), domainHints, fieldRegexSamples)
import LawSpec.Common (Artifact(..))
import LawSpec.Swift.Code
import LawSpec.SourceLink (generatedHeader, unitSourceFile)
import LawSpec.Swift.Names
import LawSpec.RecordNames (isStructuralRecord)
import qualified LawSpec.Swift.Expr as X
import qualified LawSpec.BeamGenerators as BeamGenerators
import LawSpec.NativeBinding (NativeRef(..), ConstructorStyle(..), ResolvedTypeBinding(..), ResolvedConstructorBinding(..), NativeLayout(..), foldNativeLayoutM)
import Control.Monad (forM)
import Data.List (intercalate, nub, sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as Set

-- | Each data declaration's native name.
type Names = [(C.Id, String)]

-- | The native Swift type of a LawSpec type.
nativeType :: Int -> Names -> [(C.Id, String)] -> C.Type -> Either String String
nativeType bits names parameters ty = typeText <$> nativeTy bits names parameters ty

nativeTy :: Int -> Names -> [(C.Id, String)] -> C.Type -> Either String Ty
nativeTy bits names parameters ty = case ty of
  C.TypeVariable identity -> Right (Ty (maybe "Value" id (lookup identity parameters)))
  C.Constructor n args -> do
    ts <- mapM argument [t | C.TypeArgument t <- args]
    case (n,ts) of
      ("List",[t]) -> pure (AppliedTy "PersistentList" [t])
      ("Maybe",[t]) -> pure (OptionalTy t)
      ("Either",[a,b]) -> pure (AppliedTy "Either" [a,b])
      ("Nullable",[t]) -> pure (AppliedTy "Nullable" [t])
      ("Optional",[t]) -> pure (AppliedTy "Undefinable" [t])
      ("lawspec.time::type::Duration",[]) -> pure (Ty "Duration")
      ("lawspec.collections::type::Set",[t]) -> pure (AppliedTy "SortedSet" [t])
      ("lawspec.collections::type::KeyVal",[k,v]) -> pure (AppliedTy "SortedMap" [k,v])
      (_,[]) | Just _ <- primitive n -> pure (Ty (scalarType n))
      _ -> case lookup (C.Id n) names of
        Just name -> pure (if null ts then Ty name else AppliedTy name ts)
        Nothing -> Left ("no Swift native type for " ++ n)
  C.Arrow _ _ -> Left "function-valued data has no Swift native type"
  where argument = nativeTy bits names parameters

scalarType :: String -> String
scalarType n = case n of
  "Bool" -> "Bool"
  "Int8" -> "Int8"; "Int16" -> "Int16"; "Int32" -> "Int32"; "Int64" -> "Int64"
  "UInt8" -> "UInt8"; "UInt16" -> "UInt16"; "UInt32" -> "UInt32"; "UInt64" -> "UInt64"
  -- The machine-sized integers are Swift's own, checked against the
  -- profile's range by the schema.
  "IntSize" -> "Int"; "UIntSize" -> "UInt"; "UIntPtr" -> "UInt"
  "Unit" -> "Unit"; "Null" -> "Null"; "Undefined" -> "Undefined"
  "Text" -> "String"; "Bytes" -> "[UInt8]"
  "Char" -> "Unicode.Scalar"; "CodePoint" -> "UInt32"; "CodeUnit16" -> "UInt16"
  "CodePointText" -> "[UInt32]"; "Utf16Text" -> "[UInt16]"
  "Float32" -> "Float"; "Float64" -> "Double"
  "Complex64" -> "Complex64"; "Complex128" -> "Complex128"
  "Decimal" -> "ExactDecimal"; "Rational" -> "Rational"; "Symbol" -> "Symbol"
  _ -> "BigInt"

-- | The codec between a LawSpec type and its native type, as an expression.
codec :: Int -> Names -> [(C.Id, String)] -> C.Type -> Either String Codec
codec bits names parameters ty = case ty of
  C.TypeVariable identity -> Right (CodecName (maybe "Codecs.portable" id (lookup identity parameters)))
  C.Constructor n args -> do
    cs <- mapM argument [t | C.TypeArgument t <- args]
    case (n, cs) of
      ("List", [c]) -> pure (CodecFunction "Codecs.list" [c])
      ("Maybe", [c]) -> pure (CodecFunction "Codecs.maybe" [c])
      ("Either", [a, b]) -> pure (CodecFunction "Codecs.either" [a, b])
      ("Nullable", [c]) -> pure (CodecFunction "Codecs.nullable" [c])
      ("Optional", [c]) -> pure (CodecFunction "Codecs.optional" [c])
      ("lawspec.time::type::Duration", []) -> pure (CodecName "Codecs.duration")
      ("lawspec.collections::type::Set", [c]) -> pure (CodecFunction "Codecs.set" [c])
      ("lawspec.collections::type::KeyVal", [k, v]) -> pure (CodecFunction "Codecs.keyVal" [k, v])
      (_, []) | Just p <- primitive n -> pure (CodecName ("Codecs." ++ scalarCodec (primitiveName p)))
      _ -> case lookup (C.Id n) names of
        Just name -> pure (CodecFunction ("LawSpec.DataCodecs." ++ codecName name) cs)
        Nothing -> Left ("no Swift codec for " ++ n)
  C.Arrow _ _ -> Left "function-valued data has no Swift codec"
  where
    argument = codec bits names parameters

codecName :: String -> String
codecName = escape . camel

scalarCodec :: String -> String
scalarCodec n = case n of
  "Bool" -> "bool"; "Unit" -> "unit"; "Null" -> "null"; "Undefined" -> "undefined"
  "Text" -> "text"; "Bytes" -> "bytes"; "Char" -> "char"; "CodePoint" -> "codePoint"
  "CodeUnit16" -> "codeUnit16"; "CodePointText" -> "codePointText"; "Utf16Text" -> "utf16Text"
  "Float32" -> "float32"; "Float64" -> "float64"; "Complex64" -> "complex64"; "Complex128" -> "complex128"
  "Decimal" -> "decimal"; "Rational" -> "rational"; "Symbol" -> "symbol"
  "Int8" -> "int8"; "Int16" -> "int16"; "Int32" -> "int32"; "Int64" -> "int64"
  "UInt8" -> "uint8"; "UInt16" -> "uint16"; "UInt32" -> "uint32"; "UInt64" -> "uint64"
  "IntSize" -> "intSize"; "UIntSize" -> "uintSize"; "UIntPtr" -> "uintSize"
  _ -> "bigInt"

-- | Set, KeyVal and Duration are the runtime's SortedSet, SortedMap and
-- Swift's Duration, so they have no generated type.
nativeCollection :: C.DataDeclaration -> Bool
nativeCollection d = C.idText (C.dataId d) `elem` ["lawspec.collections::type::Set", "lawspec.collections::type::KeyVal", "lawspec.time::type::Duration"]

-- | A constructor's case: lowerCamelCase.
caseName :: C.DataConstructor -> String
caseName c = escape (camel (C.constructorName c))

-- | A field's label: lowerCamelCase.
fieldName :: String -> String
fieldName = escape . camel

-- | A record: a declared product (not a `one of` with one case) whose
-- constructor has fields and no existentials.
isRecord :: C.DataDeclaration -> Bool
isRecord d = case C.dataConstructors d of
  [c] -> C.productDeclaration d && not (null (C.constructorFields c)) && null (C.constructorExistentials c)
  _ -> False

-- | A record that is a struct: one not on a cycle of types stored inline
-- (a struct cannot hold itself; an indirect enum can).
isStruct :: Set.Set C.Id -> C.DataDeclaration -> Bool
isStruct recursive d = isRecord d && not (Set.member (C.dataId d) recursive)

-- | The types that reach themselves through fields stored inline: directly,
-- or through Maybe, Either, presence and other data, but not through a list
-- or a sorted collection, which store their items apart.
recursiveTypes :: [C.DataDeclaration] -> Set.Set C.Id
recursiveTypes declarations = Set.fromList [C.dataId d | d <- declarations, reaches (C.dataId d)]
  where
    table = M.fromList [(C.dataId d, d) | d <- declarations]
    direct identity = case M.lookup identity table of
      Just d -> nub (concatMap (inline . C.binderType) (concatMap C.constructorFields (C.dataConstructors d)))
      Nothing -> []
    inline t = case t of
      C.Constructor n args
        | n `elem` ["List", "lawspec.collections::type::Set", "lawspec.collections::type::KeyVal"] -> []
        | M.member (C.Id n) table -> C.Id n : concat [inline a | C.TypeArgument a <- args]
        | otherwise -> concat [inline a | C.TypeArgument a <- args]
      _ -> []
    reaches start = go Set.empty (direct start)
      where
        go _ [] = False
        go seen (x : rest)
          | x == start = True
          | Set.member x seen = go seen rest
          | otherwise = go (Set.insert x seen) (direct x ++ rest)

-- | The parameters of a data type that must be Portable where the type is
-- declared: those a Set holds or a KeyVal keys on, directly or through
-- another type's such parameter.
comparedParameters :: [C.DataDeclaration] -> C.Id -> [Int]
comparedParameters declarations = \identity -> maybe [] id (lookup identity final)
  where
    final = go [(C.dataId d, []) | d <- declarations]
    go known =
      let next = [(C.dataId d, [i | (i, p) <- zip [0 ..] (C.dataParameters d), any (needs known p . C.binderType) (concatMap C.constructorFields (C.dataConstructors d))]) | d <- declarations]
      in if next == known then known else go next
    needs known p ty = case ty of
      C.Constructor "lawspec.collections::type::Set" [C.TypeArgument t] -> mentions p t || needs known p t
      C.Constructor "lawspec.collections::type::KeyVal" [C.TypeArgument k, C.TypeArgument v] -> mentions p k || needs known p k || needs known p v
      C.Constructor n args -> or [ (i `elem` maybe [] id (lookup (C.Id n) known) && mentions p t) || needs known p t
                                 | (i, C.TypeArgument t) <- zip [0 :: Int ..] args ]
      _ -> False
    mentions p ty = case ty of
      C.TypeVariable v -> v == p
      C.Constructor _ args -> any (\a -> case a of C.TypeArgument t -> mentions p t; _ -> False) args
      C.Arrow a b -> mentions p a || mentions p b

-- | A data type's generic parameters as declared: <T0: Portable, T1>.
typeParameterDeclarations :: [C.DataDeclaration] -> C.DataDeclaration -> String
typeParameterDeclarations declarations d
  | null (C.dataParameters d) = ""
  | otherwise = "<" ++ intercalate ", " [typeParameter i ++ (if i `elem` compared then ": Portable" else "") | (i, _) <- zip [0 ..] (C.dataParameters d)] ++ ">"
  where compared = comparedParameters declarations (C.dataId d)

-- | The types that hold one of some types: directly, or through other data.
reaching :: [C.Id] -> [C.DataDeclaration] -> Set.Set C.Id
reaching targets declarations = go (Set.fromList targets)
  where
    go found =
      let next = Set.union found (Set.fromList [C.dataId d | d <- declarations, any (mentions found . C.binderType) (concatMap C.constructorFields (C.dataConstructors d))])
      in if Set.size next == Set.size found then found else go next
    mentions found t = case t of
      C.Constructor n args -> Set.member (C.Id n) found || any (\a -> case a of C.TypeArgument x -> mentions found x; _ -> False) args
      _ -> False

-- | What a data type is, as its documentation says: its identity, or an
-- anonymous record's fields.
dataLabel :: C.DataDeclaration -> String
dataLabel d
  | isStructuralRecord d = "A record of " ++ intercalate ", " [C.binderName f | c <- C.dataConstructors d, f <- C.constructorFields c]
  | otherwise = C.idText (C.dataId d)

-- | A conjunction, broken before each && when it does not fit, as
-- swift-format breaks it.
conjunction :: [D.Doc] -> D.Doc
conjunction [] = D.text "true"
conjunction (first : rest) = D.group (first <> D.nest indentation (mconcat [D.softline <> D.text "&& " <> d | d <- rest]))

-- | A codec's arm for a constructor's portable value.
dataCase :: String -> Int -> D.Doc
dataCase tag count = D.text "case " <> callDoc ".data" [D.text tag, D.text "let f"] <> D.text (" where f.count == " ++ show count ++ ":")

dataTable :: Table (Either String D.Doc)
dataTable = unsafePerformIO (newPersistentTableByShow "swift-data" (4 * 1024 * 1024))
{-# NOINLINE dataTable #-}

-- | The data types file and the codecs file.
emitData :: D.Layout -> Int -> [ResolvedTypeBinding] -> [C.DataDeclaration] -> Either String [Artifact]
emitData layout bits bound declarations
  | null declarations = pure []
  | otherwise = do
      names <- dataNames declarations
      let boundIds = map (C.dataId . resolvedDeclaration) bound
          shapes = [d | d <- declarations, not (C.dataHandle d), not (nativeCollection d), C.dataId d `notElem` boundIds]
          handles = [d | d <- declarations, C.dataHandle d]
          recursive = recursiveTypes declarations
          -- Types that hold an application's own type compare as it does:
          -- they get no portable order of their own.
          opaque = reaching boundIds declarations
      types <- mapM (\d -> cached "type" names recursive opaque d (dataType names recursive opaque d)) shapes
      codecs <- mapM (\d -> cached "codec" names recursive opaque d (dataCodec names recursive d)) shapes
      handleTypes <- forM handles $ \d -> cached "handle-type" names recursive opaque d $ do
        name <- named names d
        let native = maybe "AnyHandle" (refText . resolvedNativeType) (boundOf d)
        pure (D.text ("/// " ++ C.idText (C.dataId d) ++ ": a handle, a native object whose identity LawSpec keeps.") <> D.hardline <>
          D.text ("public typealias " ++ name ++ typeParams d ++ " = " ++ native))
      handleCodecs <- forM handles $ \d -> cached "handle-codec" names recursive opaque d $ do
        name <- named names d
        let ps = [(typeParameter i, "t" ++ show i) | (i, _) <- zip [0 :: Int ..] (C.dataParameters d)]
            tag = stringLiteral (C.idText (C.dataId d))
            (native, made) = case boundOf d of
              Just b -> (refText (resolvedNativeType b), callDoc "Codecs.handle" [D.text tag, D.text (refText (resolvedNativeType b) ++ ".self")])
              Nothing -> ("AnyHandle", callDoc "Codecs.anyHandle" [D.text tag])
        pure (sourceDoc (C.idText (C.dataId d)) (C.dataOrigin d) <>
          signature ("public static func " ++ codecName name ++ genericClause ps) ["_ " ++ v ++ ": Codec<" ++ p ++ ">" | (p, v) <- ps]
            (" -> Codec<" ++ native ++ ">") made)
      boundTypes <- forM [b | b <- bound, not (C.dataHandle (resolvedDeclaration b))] $ \b ->
        cached "bound-type" names recursive opaque (resolvedDeclaration b) $ do
          let d = resolvedDeclaration b
          name <- named names d
          pure (D.text ("/// " ++ C.idText (C.dataId d) ++ ": the application's own type, bound in lawspec.edn.") <> D.hardline <>
            D.text ("public typealias " ++ name ++ typeParams d ++ " = " ++ refText (resolvedNativeType b) ++ typeParams d))
      boundCodecs <- mapM (\b -> cached "bound-codec" names recursive opaque (resolvedDeclaration b) (boundCodec names b))
        [b | b <- bound, not (C.dataHandle (resolvedDeclaration b))]
      let typesDoc = fileHeader (generatedHeader Nothing) [["import LawSpecRuntime"]] <> D.hardline <>

            D.joinWith (D.hardline <> D.hardline) (handleTypes ++ boundTypes ++ types) <> D.hardline
          codecsDoc = fileHeader (generatedHeader Nothing) [["import LawSpecRuntime"]] <> D.hardline <>

            D.text "extension LawSpec {" <> D.nest 2 (D.hardline <>
              D.text "/// Conversions between portable values and the native data types." <> D.hardline <>
              D.text "public enum DataCodecs {" <> D.nest 2 (D.hardline <>
                D.joinWith (D.hardline <> D.hardline) (handleCodecs ++ boundCodecs ++ codecs)) <> D.hardline <> D.text "}") <> D.hardline <>
            D.text "}" <> D.hardline
      pure [ Artifact "src/LawSpec/LawSpecData.swift" (D.render layout typesDoc) "generated" "source"
           , Artifact "src/LawSpec/LawSpecDataCodecs.swift" (D.render layout codecsDoc) "generated" "source" ]
  where
    graph = Identity.dependencyGraphWithBits bits declarations []
    cached :: String -> Names -> Set.Set C.Id -> Set.Set C.Id -> C.DataDeclaration
      -> Either String D.Doc -> Either String D.Doc
    cached kind names recursive opaque declaration = memoized dataTable key
      where
        reached = Identity.closure graph [Identity.TypeNode (C.dataId declaration)]
        selected = [d | d <- declarations, Identity.TypeNode (C.dataId d) `Set.member` reached]
        interfaces = [(C.dataId d,lookup (C.dataId d) names,
          [(C.constructorId c,lookup (C.constructorId c) names) | c <- C.dataConstructors d],
          C.dataId d `Set.member` recursive,C.dataId d `Set.member` opaque) | d <- selected]
        bindings = [b | b <- bound, Identity.TypeNode (C.dataId (resolvedDeclaration b)) `Set.member` reached]
        key = Identity.fullKey graph ("swift-data:" ++ show (bits,kind,interfaces,bindings)) declaration
    named names d = maybe (Left ("unnamed data " ++ C.idText (C.dataId d))) Right (lookup (C.dataId d) names)
    typeParams d = if null (C.dataParameters d) then "" else "<" ++ intercalate ", " [typeParameter i | (i, _) <- zip [0 ..] (C.dataParameters d)] ++ ">"
    genericClause ps = if null ps then "" else "<" ++ intercalate ", " (map fst ps) ++ ">"
    -- Each constructor's rank: its position among the type's constructors
    -- ordered by identity, as LawSpec orders them.
    ranks d = zip (sortOn C.idText (map C.constructorId (C.dataConstructors d))) [0 :: Int ..]
    rankOf d c = maybe 0 id (lookup (C.constructorId c) (ranks d))
    witnessCount d c = length (freeExistentials d c)
    witnessLabels d c = [S.witnessFieldName (witnessCount d c) k | k <- [0 .. witnessCount d c - 1]]
    scopeOf d c = zip (C.dataParameters d) [typeParameter i | i <- [0 ..]] ++ [(e, "Value") | e <- C.constructorExistentials c]
    codecScope d c = [(p, "t" ++ show i) | (i, p) <- zip [0 :: Int ..] (C.dataParameters d)] ++ [(e, "Codecs.portable") | e <- C.constructorExistentials c]
    selfType names d = do
      name <- named names d
      pure (name ++ typeParams d)
    conformances d = if null (C.dataParameters d) then ": Sendable" else ""
    whereClause d = intercalate ", " [typeParameter i ++ ": Portable" | (i, _) <- zip [0 :: Int ..] (C.dataParameters d)]
    refText = intercalate "." . referenceParts
    boundOf d = case [b | b <- bound, C.dataId (resolvedDeclaration b) == C.dataId d] of
      b : _ -> Just b
      [] -> Nothing
    -- A bound type's codec builds and takes apart the application's values:
    -- a struct by its initializer and properties, an enum case, or a case
    -- without fields.
    boundCodec names b = do
      let d = resolvedDeclaration b
          native = refText (resolvedNativeType b) ++ typeParams d
          single = length (resolvedConstructors b) == 1
      name <- named names d
      arms <- forM (resolvedConstructors b) $ \rc -> do
        let c = resolvedConstructor rc
            tag = stringLiteral (C.idText (C.constructorId c))
            ctor = refText (resolvedNativeConstructor rc)
            nativeNames = map snd (resolvedFields rc)
        fieldCodecs <- forM (resolvedFields rc) $ \(binder, _) -> codec bits names (codecScope d c) (C.binderType binder)
        let converted = [D.text (n ++ ": ") <> codecCall cd "toNative" [D.text ("f[" ++ show i ++ "]")] | (i, (n, cd)) <- zip [0 :: Int ..] (zip nativeNames fieldCodecs)]
            caseName' = last (resolvedNativeConstructor rc `seq` referenceParts (resolvedNativeConstructor rc))
            vars = ["f" ++ show i | (i, _) <- zip [0 :: Int ..] fieldCodecs]
            arm opening statements = opening <> D.nest 2 (D.hardline <> D.joinWith D.hardline statements)
            made = if null converted then D.text ctor else callDoc ctor converted
            caseArm = D.text ("case ." ++ caseName' ++ (if null vars then "" else "(" ++ intercalate ", " ["let " ++ v | v <- vars] ++ ")") ++ ":")
            fromValues inputs = arrayDoc [codecCall cd "fromNative" [D.text v] | (cd, v) <- zip fieldCodecs inputs]
        case resolvedFieldLayout rc of
          Just tree -> do
            let project parent nodes = concat [case node of
                  NativeLeaf _ argument -> [D.text ("let f" ++ show argument ++ " = " ++ value)]
                  NativeRecord _ constructor children ->
                    (D.text "guard case " <> callDoc ".data" [D.text (stringLiteral (C.idText (C.constructorId constructor))), D.text ("let " ++ child)] <>
                      D.text (" = " ++ value ++ ", " ++ child ++ ".count == " ++ show (length children) ++ " else") <>
                      blockDoc (callDoc "throw Codecs.invalid" [D.text (stringLiteral name), D.text "value"])) : project child children
                  | (index,node) <- zip [0 :: Int ..] nodes,
                    let child = parent ++ "_" ++ show index,
                    let value = parent ++ "[" ++ show index ++ "]"]
                lets prefix expressions = [hangValue ("let " ++ prefix ++ show i ++ " =") expression | (i,expression) <- zip [0 :: Int ..] expressions]
                nativeValues = ["nativeField" ++ show i | (i,_) <- zip [0 :: Int ..] fieldCodecs]
                toValues = [codecCall cd "toNative" [D.text v] | (cd,v) <- zip fieldCodecs vars]
                toArm result = arm (dataCase tag (length tree)) (project "f" tree ++ lets "nativeField" toValues ++ [hangValue "return" result])
                leaf index = pure (D.text ("logicalField" ++ show index))
                record _ constructor children = pure (callDoc ".data" [D.text (stringLiteral (C.idText (C.constructorId constructor))), arrayDoc children])
            values <- foldNativeLayoutM leaf record tree
            let packed = callDoc ".data" [D.text tag, arrayDoc values]
                convertedFields = [D.text (n ++ ": " ++ v) | (n,v) <- zip nativeNames nativeValues]
                fromStatements inputs = lets "logicalField" [codecCall cd "fromNative" [D.text v] | (cd,v) <- zip fieldCodecs inputs] ++ [hangValue "return" packed]
            case resolvedConstructorStyle rc of
              RecordConstructor | not single -> Left ("Swift binds a record style only to a type with one constructor: " ++ C.idText (C.dataId d))
              RecordConstructor -> pure (toArm (callDoc ctor convertedFields), D.joinWith D.hardline (fromStatements ["native." ++ n | n <- nativeNames]))
              _ -> pure
                (toArm (if null nativeValues then D.text ctor else callDoc ctor convertedFields),
                 arm caseArm (fromStatements vars))
          Nothing -> case resolvedConstructorStyle rc of
            RecordConstructor | not single -> Left ("Swift binds a record style only to a type with one constructor: " ++ C.idText (C.dataId d))
            RecordConstructor -> pure
              ( arm (dataCase tag (length fieldCodecs)) [hangValue "return" made]
              , hangValue "return" (callDoc ".data" [D.text tag, fromValues ["native." ++ n | n <- nativeNames]]) )
            _ -> pure
              ( arm (dataCase tag (length fieldCodecs)) [hangValue "return" made]
              , arm caseArm [hangValue "return" (callDoc ".data" [D.text tag, fromValues vars])] )
      let params = [(typeParameter i, "t" ++ show i) | (i, _) <- zip [0 :: Int ..] (C.dataParameters d)]
          record = all (\rc -> resolvedConstructorStyle rc == RecordConstructor) (resolvedConstructors b)
          fromBody = if record then map snd arms
            else [D.text "switch native {", D.joinWith D.hardline (map snd arms), D.text "}"]
      pure (D.text ("/// " ++ C.idText (C.dataId d) ++ ", bound to " ++ native ++ ".") <> D.hardline <>
        signature ("public static func " ++ codecName name ++ genericClause params) ["_ " ++ v ++ ": Codec<" ++ p ++ ">" | (p,v) <- params] (" -> Codec<" ++ native ++ ">") (
          D.text ("Codec<" ++ native ++ ">(") <> D.nest 2 (D.hardline <>
            D.text ("toNative: { (value: Value) throws -> " ++ native ++ " in") <> D.nest 2 (D.hardline <>
              D.text "switch value {" <> D.hardline <> D.joinWith D.hardline (map fst arms) <> D.hardline <>
              D.text "default:" <> D.nest 2 (D.hardline <> callDoc "throw Codecs.invalid" [D.text (stringLiteral name), D.text "value"]) <> D.hardline <> D.text "}") <>
            D.hardline <> D.text "}," <> D.hardline <>
            D.text ("fromNative: { (native: " ++ native ++ ") throws -> Value in") <> D.nest 2 (D.hardline <> D.joinWith D.hardline fromBody) <>
            D.hardline <> D.text "})")))
    dataType names recursive opaque d = do
      name <- named names d
      self <- selfType names d
      let header = sourceDoc (dataLabel d) (C.dataOrigin d)
          portableWhere = if null (C.dataParameters d) then "" else " where " ++ whereClause d
          sendableWhere = intercalate ", " [typeParameter i ++ ": Sendable" | (i, _) <- zip [0 :: Int ..] (C.dataParameters d)]
          -- Any data type may be a failure (fails with E), thrown as E.
          sendableExtension = if null (C.dataParameters d) then [D.text ("extension " ++ name ++ ": Error {}")] else
            [ D.text ("extension " ++ name ++ ": Sendable where " ++ sendableWhere ++ " {}") ]
      if isStruct recursive d then do
        c <- case C.dataConstructors d of { [one] -> Right one; _ -> Left "a Swift struct has one constructor" }
        fields <- forM (C.constructorFields c) $ \b -> do
          t <- nativeType bits names (scopeOf d c) (C.binderType b)
          pure (fieldName (C.binderName b), t)
        let declaration = header <>
              D.text ("public struct " ++ name ++ typeParameterDeclarations declarations d ++ conformances d ++ " {") <> D.nest 2 (D.hardline <>
                D.joinWith D.hardline [D.text ("public var " ++ f ++ ": " ++ t) | (f, t) <- fields] <> D.hardline <> D.hardline <>
                signature "public init" [f ++ ": " ++ t | (f, t) <- fields] ""
                  (D.joinWith D.hardline [D.text ("self." ++ unescaped f ++ " = " ++ f) | (f, _) <- fields])) <> D.hardline <>
              D.text "}"
            access f = "a." ++ unescaped f
            other f = "b." ++ unescaped f
            portable = D.text ("extension " ++ name ++ ": Portable" ++ portableWhere ++ " {") <> D.nest 2 (D.hardline <>
              D.joinWith (D.hardline <> D.hardline)
                [ pairFunction "portableEqual" self "Bool"
                    (conjunction [ callDoc "Typed.equal" [D.text (access f), D.text (other f)] | (f, _) <- fields ])
                , pairFunction "portableCompare" self "Int" (
                    D.joinWith D.hardline (
                      [ hangValue ("let c" ++ show i ++ " =") (callDoc "Typed.compare" [D.text (access f), D.text (other f)]) <> D.hardline <>
                        D.text ("if c" ++ show i ++ " != 0 { return c" ++ show i ++ " }") | (i, (f, _)) <- zip [0 :: Int ..] fields ] ++
                      [ D.text "return 0" ]))
                , D.text "public func portableHash(into hasher: inout Hasher)" <> blockDoc (
                    D.joinWith D.hardline [D.text (unescaped f ++ ".portableHash(into: &hasher)") | (f, _) <- fields]) ]) <>
              D.hardline <> D.text "}"
        pure (D.joinWith (D.hardline <> D.hardline) ([declaration] ++ sendableExtension ++
          (if Set.member (C.dataId d) opaque then [] else [portable] ++ equatable name self portableWhere)))
      else do
        cases <- forM (C.dataConstructors d) $ \c -> do
          fields <- forM (C.constructorFields c) $ \b -> do
            t <- nativeType bits names (scopeOf d c) (C.binderType b)
            pure (fieldName (C.binderName b), t)
          let all' = fields ++ [(fieldName w, "String") | w <- witnessLabels d c]
          pure (c, all')
        let indirect = if Set.member (C.dataId d) recursive then "indirect " else ""
            declaration = header <>
              D.text ("public " ++ indirect ++ "enum " ++ name ++ typeParameterDeclarations declarations d ++ conformances d ++ " {") <> D.nest 2 (D.hardline <>
                D.joinWith D.hardline [ D.text ("case " ++ caseName c) <> (if null fs then mempty else argumentsDoc [D.text (f ++ ": " ++ t) | (f, t) <- fs])
                                      | (c, fs) <- cases ]) <> D.hardline <> D.text "}"
            binds prefix fs = if null fs then "" else "(" ++ intercalate ", " ["let " ++ prefix ++ show i | (i, _) <- zip [0 :: Int ..] fs] ++ ")"
            pattern prefix c fs = "." ++ unescaped (caseName c) ++ binds prefix fs
            single = length cases == 1
            equalArms = [ D.text ("case (" ++ pattern "x" c fs ++ ", " ++ pattern "y" c fs ++ "):") <> D.nest 2 (D.hardline <>
                            hangValue "return" (if null fs then D.text "true" else conjunction [D.text ("Typed.equal(x" ++ show i ++ ", y" ++ show i ++ ")") | (i, _) <- zip [0 :: Int ..] fs]))
                        | (c, fs) <- cases ] ++ [D.text "default:" <> D.nest 2 (D.hardline <> D.text "return false") | not single]
            compareArms = [ D.text ("case (" ++ pattern "x" c fs ++ ", " ++ pattern "y" c fs ++ "):") <> D.nest 2 (D.hardline <>
                              D.joinWith D.hardline (
                                [ D.text ("let c" ++ show i ++ " = Typed.compare(x" ++ show i ++ ", y" ++ show i ++ ")") <> D.hardline <>
                                  D.text ("if c" ++ show i ++ " != 0 { return c" ++ show i ++ " }") | (i, _) <- zip [0 :: Int ..] fs ] ++
                                [ D.text "return 0" ]))
                          | (c, fs) <- cases ] ++
                          [D.text "default:" <> D.nest 2 (D.hardline <> D.text "return a.lawSpecRank < b.lawSpecRank ? -1 : 1") | not single]
            casePattern c fs = "." ++ unescaped (caseName c) ++ (if null fs then "" else "(" ++ intercalate ", " ["let x" ++ show i | (i, _) <- zip [0 :: Int ..] fs] ++ ")")
            rankArms = [ D.text ("case ." ++ unescaped (caseName c) ++ ": return " ++ show (rankOf d c)) | (c, _) <- cases ]
            hashArms = [ D.text ("case " ++ casePattern c fs ++ ":") <> D.nest 2 (D.hardline <>
                           D.joinWith D.hardline (D.text ("hasher.combine(" ++ show (rankOf d c) ++ ")") :
                             [D.text ("x" ++ show i ++ ".portableHash(into: &hasher)") | (i, _) <- zip [0 :: Int ..] fs]))
                       | (c, fs) <- cases ]
            portable = D.text ("extension " ++ name ++ ": Portable" ++ portableWhere ++ " {") <> D.nest 2 (D.hardline <>
              D.joinWith (D.hardline <> D.hardline) (
                [ D.text "/// The constructor's rank: its place among the type's constructors by identity." <> D.hardline <>
                  D.text "var lawSpecRank: Int {" <> D.nest 2 (D.hardline <> D.text "switch self {" <> D.hardline <> D.joinWith D.hardline rankArms <> D.hardline <> D.text "}") <>
                  D.hardline <> D.text "}" | not single ] ++
                [ pairFunction "portableEqual" self "Bool"
                    (D.text "switch (a, b) {" <> D.hardline <> D.joinWith D.hardline equalArms <> D.hardline <> D.text "}")
                , pairFunction "portableCompare" self "Int"
                    (D.text "switch (a, b) {" <> D.hardline <> D.joinWith D.hardline compareArms <> D.hardline <> D.text "}")
                , D.text "public func portableHash(into hasher: inout Hasher)" <> blockDoc (
                    D.text "switch self {" <> D.hardline <> D.joinWith D.hardline hashArms <> D.hardline <> D.text "}") ])) <>
              D.hardline <> D.text "}"
        pure (D.joinWith (D.hardline <> D.hardline) ([declaration] ++ sendableExtension ++
          (if Set.member (C.dataId d) opaque then [] else [portable] ++ equatable name self portableWhere)))
    equatable name self portableWhere =
      [ D.text ("extension " ++ name ++ ": Equatable" ++ portableWhere) <> blockDoc (
          signature "public static func == " ["a: " ++ self, "b: " ++ self] " -> Bool" (D.text "portableEqual(a, b)"))
      , D.text ("extension " ++ name ++ ": Hashable" ++ portableWhere) <> blockDoc (
          D.text "public func hash(into hasher: inout Hasher)" <> blockDoc (D.text "portableHash(into: &hasher)")) ]
    -- A function of two values of a type: portableEqual(_ a: T, _ b: T).
    pairFunction function self result body =
      signature ("public static func " ++ function) ["_ a: " ++ self, "_ b: " ++ self] (" -> " ++ result) body
    unescaped f = filter (/= '`') f
    dataCodec names recursive d = do
      name <- named names d
      self <- selfType names d
      let params = [(typeParameter i, "t" ++ show i) | (i, _) <- zip [0 :: Int ..] (C.dataParameters d)]
          opening = "public static func " ++ codecName name ++ typeParameterDeclarations declarations d
          parameters = ["_ " ++ v ++ ": Codec<" ++ p ++ ">" | (p, v) <- params]
      arms <- forM (C.dataConstructors d) $ \c -> do
        fieldCodecs <- forM (C.constructorFields c) $ \b -> codec bits names (codecScope d c) (C.binderType b)
        let witnessCodecs = replicate (witnessCount d c) (CodecName "Codecs.text")
            allCodecs = fieldCodecs ++ witnessCodecs
            labels = map (fieldName . C.binderName) (C.constructorFields c) ++ map fieldName (witnessLabels d c)
            tag = stringLiteral (C.idText (C.constructorId c))
            converted = [codecCall cd "toNative" [D.text ("f[" ++ show i ++ "]")] | (i, cd) <- zip [0 :: Int ..] allCodecs]
            labelled' = [D.text (unescaped l ++ ": ") <> v | (l, v) <- zip labels converted]
            made = if isStruct recursive d
              then callDoc name labelled'
              else D.text ("." ++ unescaped (caseName c)) <> (if null converted then mempty else argumentsDoc labelled')
            toArm = dataCase tag (length allCodecs) <> D.nest 2 (D.hardline <> hangValue "return" made)
            fromValues vars = arrayDoc [codecCall cd "fromNative" [D.text v] | (cd, v) <- zip allCodecs vars]
            fromArm
              | isStruct recursive d = hangValue "return" (callDoc ".data" [D.text tag, fromValues ["native." ++ unescaped l | l <- labels]])
              | otherwise =
                  let vars = ["f" ++ show i | (i, _) <- zip [0 :: Int ..] allCodecs]
                  in D.text ("case ." ++ unescaped (caseName c) ++ (if null vars then "" else "(" ++ intercalate ", " ["let " ++ v | v <- vars] ++ ")") ++ ":") <>
                     D.nest 2 (D.hardline <> hangValue "return" (callDoc ".data" [D.text tag, fromValues vars]))
        pure (toArm, fromArm, null allCodecs)
      let allEmpty = all (\(_, _, e) -> e) arms
          toNative = D.text ("toNative: { (value: Value) throws -> " ++ self ++ " in") <> D.nest 2 (D.hardline <>
            D.text "switch value {" <> D.hardline <> D.joinWith D.hardline [a | (a, _, _) <- arms] <> D.hardline <>
            D.text "default:" <> D.nest 2 (D.hardline <> D.text ("throw Codecs.invalid(" ++ stringLiteral name ++ ", value)")) <> D.hardline <> D.text "}") <>
            D.hardline <> D.text "},"
          fromNative = if isStruct recursive d
            then D.text ("fromNative: { (native: " ++ self ++ ") throws -> Value in") <> D.nest 2 (D.hardline <> D.joinWith D.hardline [b | (_, b, _) <- arms]) <> D.hardline <> D.text "})"
            else D.text ("fromNative: { (native: " ++ self ++ ") " ++ (if allEmpty then "" else "throws ") ++ "-> Value in") <> D.nest 2 (D.hardline <>
              D.text "switch native {" <> D.hardline <> D.joinWith D.hardline [b | (_, b, _) <- arms] <> D.hardline <> D.text "}") <> D.hardline <> D.text "})"
      pure (sourceDoc (dataLabel d) (C.dataOrigin d) <> signature opening parameters (" -> Codec<" ++ self ++ ">")
        (D.text ("Codec<" ++ self ++ ">(") <> D.nest 2 (D.hardline <> toNative <> D.hardline <> fromNative)))

-- | The program's schema, built through the runtime: every constructor with
-- its field types, contracts, generation hints, index terms and witnesses.
emitSchema :: D.Layout -> Int -> Bool -> [C.DataDeclaration] -> Either String Artifact
emitSchema layout bits crypto declarations = do
  _ <- makeRegistry declarations
  _ <- either (Left . show) Right (constructorProofContracts bits declarations)
  (schemas, contracts) <- S.dataSchemasWithContracts declarations
  definitions <- forM schemas $ \definition -> do
    cs <- forM (S.constructors definition) $ \c -> do
      predicates <- sequence [predicate contract expression | contract <- contracts,
        S.contractTag contract == S.constructorTag c, expression <- S.contractPredicates contract]
      generators <- fmap concat $ mapM fieldGenerators
        [contract | contract <- contracts, S.contractTag contract == S.constructorTag c]
      accepts <- fmap concat $ mapM fieldAccepts
        [contract | contract <- contracts, S.contractTag contract == S.constructorTag c]
      let base = pure' "Schema" "constructor" [Str (S.constructorTag c), ListOf (Ty "[(String, TypeRef)]")
            [call "Schema" "field" [Str (S.fieldName f), Str (refKey (S.fieldType f))] | f <- S.fields c]]
          extras = [\acc -> pure' "Schema" "withPredicates" [ListOf (Ty "[FieldPredicate]") predicates, acc] | not (null predicates)] ++
            [\acc -> pure' "Schema" "withGenerators" [ListOf (Ty "[(Int, FieldGenerator)]") generators, acc] | not (null generators)] ++
            [\acc -> pure' "Schema" "withAccepts" [ListOf (Ty "[(Int, [FieldPredicate])]") accepts, acc] | not (null accepts)] ++
            [\acc -> pure' "Schema" "withIndices" [ListOf (Ty "[String]") (map Str (S.constructorIndex c)), acc] | not (null (S.constructorIndex c))] ++
            [\acc -> pure' "Schema" "withRefinements" [ListOf (Ty "[(Int, TypeRef)]") [call "Schema" "refinement" [IntLit (toInteger i), Str (refKey t)] | (i, t) <- S.constructorRefinements c], acc] | not (null (S.constructorRefinements c))] ++
            [\acc -> pure' "Schema" "withExistentials" [IntLit (toInteger (S.constructorExistentials c)), acc] | S.constructorExistentials c > 0] ++
            [\acc -> pure' "Schema" "withWitnesses" [ListOf (Ty "[Int]") (map (IntLit . toInteger) (S.constructorWitnesses c)), acc] | not (null (S.constructorWitnesses c))]
      pure (foldl (\acc extra -> extra acc) base extras)
    let handle = any (\d -> C.idText (C.dataId d) == S.typeName definition && C.dataHandle d) declarations
    pure (pure' "Schema" "definition" [Str (S.typeName definition), IntLit (toInteger (S.parameterCount definition)),
      ListOf (Ty "[Schema.Constructor]") cs, BoolLit handle])
  let names = ["definition" ++ show i | (i, _) <- zip [0 :: Int ..] definitions]
      schema = foldr (\(n, d) rest -> Let n (Ty "Schema.DataDefinition") d rest)
        (call "Schema" "create" [ListOf (Ty "[Schema.DataDefinition]") (map Var names),
          ListOf (Ty "[String]") (map (Str . primitiveName) primitives), Var "machineBits"]) (zip names definitions)
      body = renderBody tSchema schema
      doc = fileHeader (generatedHeader Nothing) [["import LawSpecRuntime"]] <> D.hardline <>

        D.text "/// The machine profile's integer width, which the program's checks use." <> D.hardline <>
        D.text ("let machineBits = " ++ show bits) <> D.hardline <> D.hardline <>
        D.text "extension LawSpec {" <> D.nest 2 (D.hardline <>
          D.text "/// The program's data, as the runtime checks it." <> D.hardline <>
          D.text "public enum Program {" <> D.nest 2 (D.hardline <>
            D.text "/// Every data type of the program, its constructors and their contracts." <> D.hardline <>
            D.text "public static let schema: Schema = {" <> D.nest 2 (D.hardline <>
              (if crypto then D.text "// lawspec.crypto's default handlers answer through the runtime's Defaults." <> D.hardline <>
                D.text "Crypto.install()" <> D.hardline else mempty) <>
              D.text "do {" <> D.nest 2 (D.hardline <> D.text "return try build()") <> D.hardline <>
              D.text "} catch {" <> D.nest 2 (D.hardline <> D.text "fatalError(\"the program's schema is invalid: \\(error)\")") <> D.hardline <>
              D.text "}") <> D.hardline <> D.text "}()" <> D.hardline <> D.hardline <>
            D.text "private static func build() throws -> Schema {" <> D.nest 2 (D.hardline <> body) <> D.hardline <> D.text "}") <>
            D.hardline <> D.text "}") <> D.hardline <>
        D.text "}" <> D.hardline
  pure (Artifact "src/LawSpec/LawSpecProgram.swift" (D.render layout doc) "generated" "source")
  where
    refKey (S.Parameter i) = "$" ++ show i
    refKey (S.Named n []) = n
    refKey (S.Named n args) = n ++ concat [" (" ++ refKey a ++ ")" | a <- args]
    contractRender contract = do
      let local identity = maybe (error "unbound Swift constructor field") id
            (lookup identity (zip (map C.binderId (S.contractFields contract)) (contractFieldNames contract)))
          ref ty = do
            raw <- S.typeReference (S.contractParameters contract) ty
            pure (pure' "Schema" "substitute" [X.typeOfKey (refKey raw), Var "known"])
          key ty = (\r -> pure' "Scalar" "typeKey" [r]) <$> ref ty
      pure (X.Context bits (Var "schema") (Var "symbols") local
        (\_ _ _ -> Left "external call in a Swift constructor predicate") ref key)
    withFields contract = withEarlier (length (S.contractFields contract)) contract
    withEarlier count contract inner = Let "known" (Ty "[Int: TypeRef]") (pure' "Schema" "known" [Var "types"])
      (Let "symbols" tSymbols (Raw "SymbolContext()")
        (foldr (\(i, name) rest -> Let name tValue (pure' "Runtime" "item" [IntLit i, Var "fields"]) rest)
          inner (zip [0 :: Integer ..] (take count (contractFieldNames contract)))))
    -- A constructor's fields in its predicate: each under its own name.
    contractFieldNames contract = fieldHelperNames "field" "swift" (words "known symbols fields types schema value result") (map C.binderName (S.contractFields contract))
    predicate contract expression = do
      context <- contractRender contract
      body <- X.render context expression
      pure (Lambda [("schema", tSchema), ("types", Ty "[TypeRef]"), ("fields", tValues)] tBool (withFields contract (X.truth body)))
    -- The predicates a field can be checked against as soon as it is drawn:
    -- those about it that read no later field. A generator keeps a drawn
    -- value they accept and otherwise takes a hint they accept, so a record
    -- of several narrow fields is built field by field and not filtered
    -- whole. ref:DEC-shrink-within-domain
    fieldAccepts contract = fmap concat $ forM (zip [0 :: Int ..] (S.contractFields contract)) $ \(i, binder) -> do
      let known = map C.binderId (take (i + 1) (S.contractFields contract))
          about expression = let free = C.freeBinders expression in C.binderId binder `elem` free && all (`elem` known) free
          mine = filter about (S.contractPredicates contract)
      if null mine then pure [] else do
        context <- contractRender contract
        checks <- forM mine $ \expression -> do
          body <- X.render context expression
          pure (Lambda [("schema", tSchema), ("types", Ty "[TypeRef]"), ("fields", tValues)] tBool (withEarlier (i + 1) contract (X.truth body)))
        pure [TupleOf [IntLit (toInteger (i + 1)), ListOf (Ty "[FieldPredicate]") checks]]
    -- Safe constructor-field bounds may depend on fields already drawn; the
    -- full predicate remains authoritative. ref:DEC-shrink-within-domain
    fieldGenerators contract = fmap concat $ forM (zip [0 :: Int ..] (S.contractFields contract)) $ \(i, binder) -> do
      let predicates = S.contractPredicates contract
          q = C.Quantifier binder predicates []
          requirement = GeneratorRequirement binder predicates [] [] (domainHints q) Nothing
          earlier = map C.binderId (take i (S.contractFields contract))
          available expression = all (`elem` earlier) (C.freeBinders expression)
          bounds = filter (available . snd) (BeamGenerators.directBounds requirement)
          lengths = filter (available . snd) (BeamGenerators.lengthBounds requirement ++ BeamGenerators.nonEmptyBounds requirement)
          hints = [hint | hint <- domainHints q ++ regexHints binder predicates, C.expressionType hint == C.binderType binder, available hint]
      if null bounds && null lengths && null hints then pure [] else do
        context <- contractRender contract
        let render = X.render context
        bs <- mapM (\(op, e) -> (\v -> TupleOf [Str (C.binaryName op), v]) <$> render e) bounds
        ls <- mapM (\(op, e) -> (\v -> TupleOf [Str (C.binaryName op), v]) <$> render e) lengths
        hs <- mapM render hints
        let pairTy = Ty "[(String, Value)]"
            hint = pure' "Schema" "hints" [ListOf pairTy bs, ListOf pairTy ls, ListOf tValues hs]
        pure [TupleOf [IntLit (toInteger (i + 1)), Lambda [("schema", tSchema), ("types", Ty "[TypeRef]"), ("fields", tValues)]
          (Ty "Schema.FieldHints") (withEarlier i contract hint)]]
    regexHints binder predicates =
      [ C.Expr (C.scalarType "Text") (C.Constant (SSequence "Text" (map fromEnum sample))) (C.GeneratedFrom (C.binderId binder))
      | sample <- fieldRegexSamples binder predicates ]
