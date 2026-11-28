-- | Structural termination and definedness auditing over typed Core only.
module LawSpec.Core.Total (resultBounds, validateDefinitions, validateDefinitionContracts, validateDefinitionContractsWithScopes, validateErasedDefinitionContracts, deferNonlinearPostconditions, deferProgramPostconditions, deferProgramPostconditionsWithScopes, constructorProofContracts, safeConversionTypes, proofExpression, definitionProof) where

import LawSpec.IndexTerm (FamilyIndex(..), ConstructorIndex(..), IndexGuard(..), termFields)
import Control.Monad (unless, forM_, forM, foldM)
import Data.List (nub,foldl',isSuffixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Control.Exception (evaluate)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import System.IO.Unsafe (unsafePerformIO)
import System.Mem.StableName (StableName, makeStableName)
import LawSpec.Common
import LawSpec.Core
import qualified LawSpec.Core.Types as Types
import LawSpec.Core.CapabilityScope (CapabilityScopes,scopedRegistry)
import qualified LawSpec.Core.Totality as T
import qualified LawSpec.Core.PayloadPlan as Payload
import LawSpec.Digest (digestHex, digestString)
import LawSpec.Core.Expression (validateExpressionWithRegistry)
import LawSpec.Core.Semantics (convertValue)
import LawSpec.CaseFoldNames (caseFoldCallName,caseFoldIdentity)
import LawSpec.Scalar (Scalar(..), isInteger, isExact, isNumeric, integerBounds)

-- | Definitions without contracts take the same audit with none.
-- ref:DEC-total-definitions
validateDefinitions :: Int -> [DataDeclaration] -> [Definition] -> Either [Diagnostic] ()
validateDefinitions bits dataDeclarations definitions = validateDefinitionContracts bits dataDeclarations definitions []

-- | The shared admission audit verifies definedness and termination under checked
-- preconditions, proves result contracts, and checks closed call obligations.
-- Native bridges enforce these domains on every entry point.
validateDefinitionContracts :: Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] ()
validateDefinitionContracts = validateDefinitionContractsWithScopes M.empty

validateDefinitionContractsWithScopes :: CapabilityScopes -> Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] ()
validateDefinitionContractsWithScopes scopes bits dataDeclarations definitions contracts =
  -- Every remaining postcondition must be proved; only the frontend defers.
  undeferred (auditDefinitionContractsWithScopes scopes bits dataDeclarations definitions contracts)

-- | The same audit for definitions whose `decreases` measures were erased
-- after 'validateDefinitionContracts' admitted them: everything is checked
-- again except termination, which was judged with the measures present.
validateErasedDefinitionContracts :: Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] ()
validateErasedDefinitionContracts bits dataDeclarations definitions contracts =
  undeferred (auditDefinitionContractsUncached False M.empty bits dataDeclarations definitions contracts)

undeferred :: Either [Diagnostic] [(Id, Int)] -> Either [Diagnostic] ()
undeferred audited = do
  deferred <- audited
  case deferred of
    [] -> pure ()
    (owner, _) : _ -> Left [Diagnostic "total" (idText owner ++ ": definition result refinement could not be proved") Nothing]

-- | Moves each postcondition the prover defers (non-linear index arithmetic)
-- into the contract's runtime postconditions; every other claim stays proved.
deferNonlinearPostconditions :: Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] [Contract]
deferNonlinearPostconditions = deferNonlinearPostconditionsWithScopes M.empty

deferNonlinearPostconditionsWithScopes :: CapabilityScopes -> Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] [Contract]
deferNonlinearPostconditionsWithScopes scopes bits dataDeclarations definitions contracts = do
  deferred <- auditDefinitionContractsWithScopes scopes bits dataDeclarations definitions contracts
  pure [ contract { contractPostconditions = [p | (i, p) <- numbered, (owner, i) `notElem` deferred]
                  , contractRuntimePostconditions = contractRuntimePostconditions contract ++
                      [p | (i, p) <- numbered, (owner, i) `elem` deferred] }
       | contract <- contracts
       , let owner = contractDeclaration contract
             numbered = zip [0..] (contractPostconditions contract) ]

-- | Applies the deferral to every definition contract of a program; adapter
-- contracts are untouched.
deferProgramPostconditions :: Program -> Either [Diagnostic] Program
deferProgramPostconditions = deferProgramPostconditionsWithScopes M.empty

deferProgramPostconditionsWithScopes :: CapabilityScopes -> Program -> Either [Diagnostic] Program
deferProgramPostconditionsWithScopes scopes program = do
  let definitions = concatMap unitDefinitions (programUnits program)
      owned = S.fromList [declarationId (definitionDeclaration d) | d <- definitions]
      own = [c | u <- programUnits program, c <- unitContracts u, contractDeclaration c `S.member` owned]
  deferred <- deferNonlinearPostconditionsWithScopes scopes (programMachineBits program) (programDataDeclarations program) definitions own
  let table = M.fromList [(contractDeclaration d, d) | d <- deferred]
      replaced c = M.findWithDefault c (contractDeclaration c) table
  pure program { programUnits = [u { unitContracts = map replaced (unitContracts u) } | u <- programUnits program] }

auditDefinitionContractsWithScopes :: CapabilityScopes -> Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] [(Id, Int)]
auditDefinitionContractsWithScopes scopes bits dataDeclarations allDefinitions allContracts = unsafePerformIO $ do
  -- A program's definitions are audited by compilation, elaboration,
  -- validation and planning alike, the same definitions each time: the last
  -- few audits are kept, keyed by the definitions' identities in memory and
  -- the contracts' and data types' contents (compared in full) (a pure function, so this is
  -- only a cache). An audit of thousands of definitions is seconds.
  names <- mapM (\d -> evaluate d >>= makeStableName) allDefinitions
  let key = AuditKey scopes bits dataDeclarations names allContracts
  cached <- readIORef auditCache
  case lookup key cached of
    Just result -> pure result
    Nothing -> do
      let result = auditDefinitionContractsUncached True scopes bits dataDeclarations allDefinitions allContracts
      writeIORef auditCache (take 4 ((key, result) : cached))
      pure result
{-# NOINLINE auditDefinitionContractsWithScopes #-}

data AuditKey = AuditKey CapabilityScopes Int [DataDeclaration] [StableName Definition] [Contract] deriving Eq

auditCache :: IORef [(AuditKey, Either [Diagnostic] [(Id, Int)])]
auditCache = unsafePerformIO (newIORef [])
{-# NOINLINE auditCache #-}

auditDefinitionContractsUncached :: Bool -> CapabilityScopes -> Int -> [DataDeclaration] -> [Definition] -> [Contract] -> Either [Diagnostic] [(Id, Int)]
auditDefinitionContractsUncached judged scopes bits dataDeclarations allDefinitions allContracts = do
  -- Orchestrations call adapters; they are run natively, not proved.
  let definitions = filter (not . definitionOrchestrates) allDefinitions
      orchestrated = [declarationId (definitionDeclaration d) | d <- allDefinitions, definitionOrchestrates d]
      contracts = [c | c <- allContracts, contractDeclaration c `notElem` orchestrated]
  registry <- diagnostic Nothing (Types.makeRegistry dataDeclarations)
  diagnostic Nothing $ unless (bits `elem` [32,64]) (Left "machineBits must be 32 or 64")
  let signatures = M.fromList [(declarationId d, declarationType d) |
        definition <- definitions, let d = definitionDeclaration definition]
  forM_ definitions $ \definition -> do
    let declaration = definitionDeclaration definition
        arguments = definitionArguments definition
        body = definitionBody definition
        (parameters, resultType) = functionType (declarationType declaration)
        scope = M.fromList [(binderId b, binderType b) | b <- arguments]
    diagnostic (location declaration) $ prefix (declarationName declaration) $ do
      unless (map binderType arguments == parameters && expressionType body == resultType)
        (Left "definition arguments or result do not match its signature")
      validateExpressionWithRegistry (scopedRegistry scopes (declarationId declaration) registry) bits signatures scope body
  -- Proof extraction can inspect constant numeric values. Validate the complete
  -- typed Core first, including malformed values supplied through internal APIs.
  proofs <- forM contracts $ \contract -> diagnostic Nothing $ do
    definition <- maybe (Left "contract names an unknown definition") Right
      (lookup (contractDeclaration contract) [(declarationId (definitionDeclaration d),d) | d <- definitions])
    let arguments = contractArguments contract
        result = contractResult contract
        expected = definitionDeclaration definition
        (argumentTypes,resultType) = functionType (declarationType expected)
        ids = map binderId (arguments ++ [result])
        argumentScope = M.fromList [(binderId b,binderType b) | b <- arguments]
        resultScope = M.insert (binderId result) (binderType result) argumentScope
        check scope expression = do
          validateExpressionWithRegistry (scopedRegistry scopes (contractDeclaration contract) registry) bits signatures scope expression
          unless (expressionType expression == scalarType "Bool") (Left "definition refinement must be Bool")
    unless (length ids == length (nub ids)) (Left "duplicate definition contract binder")
    unless (map binderType arguments == argumentTypes && binderType result == resultType)
      (Left "definition contract signature mismatch")
    mapM_ (check argumentScope) (contractPreconditions contract)
    mapM_ (check resultScope) (contractPostconditions contract)
    let parameters = map binderId (definitionArguments definition)
        freshResult = head [Id (idText (contractDeclaration contract) ++ "::proofResult::" ++ show n)
          | n <- [0::Int ..], Id (idText (contractDeclaration contract) ++ "::proofResult::" ++ show n) `notElem` parameters]
        aliases = M.fromList (zip (map binderId arguments) (map T.Variable parameters) ++
          [(binderId result,T.Variable freshResult)])
        lower = T.substituteProof aliases . proofExpression (Payload.fromRegistry registry) bits
    pure (T.ProofContract (contractDeclaration contract) freshResult
      (map lower (contractPreconditions contract)) (map lower (contractPostconditions contract)))
  constructorProofs <- constructorProofContracts bits dataDeclarations
  (if judged then T.auditWithRecordInstances else T.auditErasedWithRecordInstances) (Payload.recordInstances (Payload.fromRegistry registry)) (M.fromList
    [(declarationId d,template) | definition <- definitions,let d=definitionDeclaration definition,Just template <- [declarationTemplate d]])
    constructorProofs proofs (map (definitionProof (Payload.fromRegistry registry) bits) definitions)
    (M.fromList [(declarationId d, resultBounds bits (snd (functionType (declarationType d)))) | d <- map definitionDeclaration definitions])
  where
    location declaration = case declarationOrigin declaration of
      SourceSpan span -> Just (spanStart span)
      GeneratedFrom _ -> Nothing
    diagnostic at = either (Left . pure . (\message -> Diagnostic "total" message at)) Right
    prefix name = either (Left . ((name ++ ": ") ++)) Right
-- | The same typed definition-to-proof projection for executable admission
-- and source-template obligations, including generated structural functions.
definitionProof :: Payload.Schema -> Int -> Definition -> T.ProofDefinition
definitionProof schema bits definition =
  let declaration = definitionDeclaration definition
      location = case declarationOrigin declaration of
        SourceSpan span -> Just (spanStart span)
        GeneratedFrom _ -> Nothing
      -- The `decreases` measures: the bindings that head the body.
      measures expression = case expressionNode expression of
        Let binder value rest | isDecreasesBinder (binderName binder) -> value : measures rest
        _ -> []
  in T.MeasuredDefinition (declarationId declaration) (declarationName declaration)
    location (map binderId (definitionArguments definition))
    (proofExpression schema bits (definitionBody definition))
    (concat [T.integerAssumptions bits (binderId argument) name
      | argument <- definitionArguments definition, Constructor name [] <- [binderType argument]] ++
     [T.RecordType tag (T.Variable (binderId argument)) | argument<-definitionArguments definition,
       Just tag<-[Payload.recordTag schema (binderType argument)]])
    (map (proofExpression schema bits) (measures (definitionBody definition)))

-- | Shared checked constructor guarantees for Core and typed source templates.
constructorProofContracts :: Int -> [DataDeclaration] -> Either [Diagnostic] [T.ProofConstructorContract]
constructorProofContracts bits dataDeclarations = do
  registry <- diagnostic Nothing (Types.makeRegistry dataDeclarations)
  diagnostic Nothing $ unless (bits `elem` [32,64]) (Left "machineBits must be 32 or 64")
  constructorProofs <- forM
    [(c, guards) | d <- dataDeclarations, c <- dataConstructors d, let guards = indexGuards d c
                 , not (null (constructorPredicates c)) || not (null guards)] $ \(c, guards) ->
      diagnostic (case constructorOrigin c of SourceSpan range -> Just (spanStart range); _ -> Nothing) $
      prefix (constructorName c) $ do
        let fields = constructorFields c
            scope = M.fromList [(binderId field,binderType field) | field <- fields]
        forM_ (constructorPredicates c) $ \predicate -> do
          validateExpressionWithRegistry registry bits M.empty scope predicate
          unless (expressionType predicate == scalarType "Bool")
            (Left "constructor field refinement must be Bool")
        let domains = concat [T.integerAssumptions bits (binderId field) name
              | field <- fields, Constructor name [] <- [binderType field]]
        pure (T.ProofConstructorContract (constructorId c) (map binderId fields)
          (domains ++ map (proofExpression (Payload.fromRegistry registry) bits) (constructorPredicates c)) guards)
  -- Structural occurrences can share an identity but retain different source
  -- orders. The proof environment needs unique identities; admission must still
  -- check every distinct ordering, replacing that identity's selected contract
  -- while retaining the other constructors it may depend on.
  let (defaults,reversed) = foldl' (\(known,kept) contract ->
        if M.member (T.constructorOwner contract) known then (known,kept)
        else (M.insert (T.constructorOwner contract) contract known,contract:kept)) (M.empty,[]) constructorProofs
      preferred = reverse reversed
  T.auditWithConstructorContracts preferred [] []
  _ <- foldM (\audited candidate -> do
    let owner=T.constructorOwner candidate
    if candidate `elem` M.findWithDefault [] owner audited then pure audited else do
      T.auditWithConstructorContracts
        [if T.constructorOwner contract == owner then candidate else contract | contract <- preferred] [] []
      pure (M.insertWith (++) owner [candidate] audited)) (M.map pure defaults) constructorProofs
  pure preferred
  where
    -- Index guards with each field reference's measure name (<index>Of<Family>).
    indexGuards d c =
      [ (guard, measures)
      | guard@(IndexGuard _ left right) <- declarationIndexGuards d (constructorId c)
      , let references = nub (termFields left ++ termFields right)
            measures = [((p, i), name) | (p, i) <- references, Just name <- [measureNameAt c p i]]
      , length measures == length references ]
    measureNameAt c p i = do
      registry <- either (const Nothing) Just (Types.makeRegistry dataDeclarations)
      (Constructor familyName _, steps) <- either (const Nothing) Just
        (Types.constructorFieldPath registry (constructorFields c) p)
      family <- case [f | f <- dataDeclarations, dataId f == Id familyName] of f : _ -> Just f; [] -> Nothing
      familyIndex <- dataIndex family
      indexName <- case drop i (familyIndexNames familyIndex) of n : _ -> Just n; [] -> Nothing
      Just (indexName ++ "Of" ++ dataName family, steps)
    diagnostic at = either (Left . pure . (\message -> Diagnostic "total" message at)) Right
    prefix name = either (Left . ((name ++ ": ") ++)) Right

proofExpression :: Payload.Schema -> Int -> Expr -> T.Proof
proofExpression schema bits = proof
  where
    substituteFieldType table t = case t of
      TypeVariable v -> maybe t id (lookup v table)
      Constructor name args -> Constructor name [case a of TypeArgument x -> TypeArgument (substituteFieldType table x); other -> other | a <- args]
      Arrow a b -> Arrow (substituteFieldType table a) (substituteFieldType table b)
    proof expression = mark expression $ case expressionNode expression of
      Constant value -> T.Literal value
      Local name -> T.Variable name
      Construct (Id "List::Nil") [] -> T.ListNil
      Construct (Id "List::Cons") [first,rest] -> T.ListCons (proof first) (proof rest)
      Construct tag fields -> T.Construct tag (map proof fields)
      -- b.f: the field, as an atom of the arithmetic.
      Project tag index value -> T.Field tag index (resultBounds bits (expressionType expression)) (proof value)
      -- b with f = v: the value built again from b's other fields and v.
      Update tag index value field ->
        let types = case expressionType value of
              Constructor name arguments | Right (parameters, constructors) <- Payload.entry schema name
                                         , Just fieldTypes <- lookup tag constructors ->
                let table = zip parameters [t | TypeArgument t <- arguments]
                in map (substituteFieldType table) fieldTypes
              _ -> []
            -- As the match it stands for: the other fields are bound, with
            -- what the constructor's contract says of them.
            site = take 16 (digestHex (digestString (show (expressionOrigin expression, tag, index, expressionType value))))
            names = [ Id ("::update::" ++ site ++ "::" ++ show k) | k <- [0 .. length types - 1] ]
            domains = concat [ T.integerAssumptions bits name primitive | (name, Constructor primitive []) <- zip names types ]
            rebuilt = T.Construct tag [ if k == index then proof field else T.Variable name | (k, name) <- zip [0 ..] names ]
        in T.DataMatch (proof value) [(tag, names, T.TypedDomain domains rebuilt)]
      -- b.f (the field syntax, as a match): the field, as an atom of the arithmetic.
      Match value [MatchCase tag binders (Expr _ (Local chosen) _)]
        | not (null binders), all ((== "lawspecField") . take 12 . binderName) binders
        , (index, field) : _ <- filter ((== chosen) . binderId . snd) (zip [0 ..] binders) ->
            T.Field tag index (resultBounds bits (binderType field)) (proof value)
      Match value branches ->
        let lowered = [(caseConstructor branch,map binderId (caseBinders branch), T.TypedDomain
              (concat [T.integerAssumptions bits (binderId field) name
                | field <- caseBinders branch, Constructor name [] <- [binderType field]] ++
               [T.RecordType tag (T.Variable (binderId field)) | field<-caseBinders branch,
                 Just tag<-[Payload.recordTag schema (binderType field)]])
              (proof (caseBody branch))) | branch <- branches]
        in case (expressionType value, [body | (_,[],body) <- lowered],
                 [(first,rest,body) | (_,[first,rest],body) <- lowered]) of
          (Constructor "List" _, [nil], [(first,rest,cons)]) -> T.ListMatch (proof value) nil first rest cons
          _ -> T.DataMatch (proof value) lowered
      AllPayloads value predicates ->
        let callbacks = [(binderId binder,T.TypedDomain (case binderType binder of
                Constructor name [] -> T.integerAssumptions bits (binderId binder) name
                _ -> []) (proof predicate)) | (binder,predicate) <- predicates]
        in case expressionType value of
          Constructor name _ -> T.payloadPredicate schema
            (Payload.Applied name (map Payload.Parameter [0 .. length callbacks - 1])) callbacks (proof value)
          _ -> T.Conversion False (T.Sequence [])
      -- A map or filter is an atom of its list and body; the body is checked
      -- for every element, as a predicate over the elements is.
      MapElements value binder body -> T.Opaque "map-elements" [elements value binder body]
      FilterElements value binder predicate -> T.Opaque "filter-elements" [elements value binder predicate]
      -- A fold is an atom of its list, initial value and body; the body is
      -- checked for every element and any accumulator of its type.
      FoldElements _ value initial accumulator binder body -> T.Opaque "fold-elements"
        [proof initial, T.AllElements (proof value) (binderId binder) (T.TypedDomain (concat
          [T.integerAssumptions bits (binderId bound) name | bound <- [accumulator,binder], Constructor name [] <- [binderType bound]])
          (proof body))]
      AllElements value binder predicate -> elements value binder predicate
      -- Search is introduced only in an execution plan. It is never an
      -- admission shortcut or an uninterpreted replacement in a proof goal.
      SearchElements {} -> T.Absurd "execution-only finite search"
      -- prelude.caseFold is the lawspec.text definition in a definition and
      -- the CaseFold helper in a field restriction (LawSpec.Data): one
      -- function, so one atom, and a check of the one is a fact about the
      -- other. ref:DEC-restriction-case-fold
      -- A unit holds the provider's definitions under its alias
      -- (unit::lawspecTextTextCaseFold), the provider under its own name.
      ExternalCall identity [value] | idText identity == caseFoldIdentity || ("::" ++ caseFoldCallName) `isSuffixOf` idText identity ->
        T.Opaque (builtinName CaseFold) [proof value]
      ExternalCall identity arguments -> T.Call identity (map proof arguments)
      ShortCircuit op left right -> T.Logical op (proof left) (proof right)
      -- An operation's checked result (LawSpec.OperationChecks): past the
      -- check, the result has its type's refinement.
      If c a (Expr _ (Helper Unreachable [Expr _ (Constant (SSequence _ points)) _]) _)
        | Just _ <- operationResultChecked (map toEnum points) -> T.TypedDomain [proof c] (proof a)
      If c a b -> T.Conditional (proof c) (proof a) (proof b)
      Unary Not value -> T.Negated (proof value)
      Binary op evidence left right | op `elem` [Divide, Quotient, Remainder] ->
        let ieee = case evidence of
              Numeric (Constructor name []) -> name `elem` ["Float32","Float64","Complex64","Complex128"]
              _ -> False
        in T.Division ieee op (proof left) (proof right)
      Binary op (Numeric (Constructor name [])) left right
        | isExact name, op `elem` [Equal,NotEqual,Less,LessEqual,Greater,GreaterEqual] ->
          T.ExactComparison op (proof left) (proof right)
        | isExact name, op `elem` [Add,Subtract,Multiply,Power] ->
          T.ExactArithmetic op (proof left) (proof right)
      Unary Negate value | exact (expressionType value) ->
        T.ExactArithmetic Subtract (T.Literal (SInteger "Integer" 0)) (proof value)
      Binary op _ left right | op `elem` [Equal,NotEqual,Less,LessEqual,Greater,GreaterEqual] ->
        T.Comparison op (proof left) (proof right)
      Convert _ target value | target == expressionType value -> proof value
                             | exact target && exact (expressionType value), safeConversion bits target value -> proof value
                             | Constructor destination [] <- target, Constructor source [] <- expressionType value
                             , Just conversion <- T.integerConversion bits destination source (proof value) -> conversion
                             | otherwise -> T.Conversion (safeConversion bits target value) (proof value)
      -- let x = e in body: e is checked, and the body knows x is e.
      -- An operation's result is a value of its own, named by the binder;
      -- past its result check the body knows what the check established.
      Let binder value body -> T.operationLet (performs value) (binderId binder) (proof value) (proof body)
      Helper Unreachable [Expr _ (Constant (SSequence _ points)) _] -> T.Absurd (map toEnum points)
      Helper Unreachable _ -> T.Absurd "a constructor"
      Helper IncompleteSearch _ -> T.Absurd "an incomplete witness search"
      Helper Length [value] -> T.Opaque "length" [proof value]
      -- Text tests and the sequence helpers are total functions of their
      -- values: atoms, so a field's regex is a fact a match knows and a
      -- rebuild of the same field proves.
      -- The key of a keyed hash is 32 bytes: the call is total only where
      -- that is a fact, as a branch the facts rule out is.
      Helper Blake3Keyed [key, bytes] -> T.keyedBy (proof key) (T.Opaque "blake3Keyed" [proof key, proof bytes])
      Helper builtin values | builtin `elem` [Blake3, Blake3DeriveKey] -> T.Opaque (builtinName builtin) (map proof values)
      Helper Rfc822Uncommented values -> T.Opaque "rfc822Uncommented" (map proof values)
      Helper builtin values | builtin `elem` [StartsWith, EndsWith, TextContains, RegexMatches, Append, Slice, At, Range, Octets, BytesOf, Utf8, Utf16, TextOf, Join, Split, Trim, Words, Lines, IsUnicodeWhitespace, TrimAsciiControl, CaseFold] ->
        T.Opaque (builtinName builtin) (map proof values)
      Helper IsPresent [value] -> T.IsPresent (proof value)
      Helper PresentValue [value] -> T.PresentValue (proof value)
      _ -> T.Sequence (map proof (children expression))
    elements value binder body = T.AllElements (proof value) (binderId binder)
      (T.TypedDomain (case binderType binder of
        Constructor name [] -> T.integerAssumptions bits (binderId binder) name
        _ -> []) (proof body))
    exact (Constructor name []) = isExact name
    exact _ = False
    performs value = case expressionNode value of
      Perform _ _ -> True
      _ -> False
    mark expression value = case expressionType expression of
      Constructor name [] | isInteger name -> T.Integral value
      _ -> value

-- | The range of an integer result type, which every call's result lies in.
resultBounds :: Int -> Type -> (Maybe Integer, Maybe Integer)
resultBounds bits ty = case ty of
  Constructor name [] | Just (lo, hi) <- integerBounds bits name -> (Just lo, Just hi)
                      | name `elem` ["BigUInt", "Natural"] -> (Just 0, Nothing)
  _ -> (Nothing, Nothing)

safeConversion :: Int -> Type -> Expr -> Bool
safeConversion bits target value = safeConversionTypes bits target (expressionType value)
  (case expressionNode value of Constant scalar -> Just scalar; _ -> Nothing)

-- | A conversion is safe when the target type holds every source value, or when
-- the converted literal fits, so it needs no runtime check.
safeConversionTypes :: Int -> Type -> Type -> Maybe Scalar -> Bool
safeConversionTypes bits target sourceType literal
  | target == sourceType = True
  | Just scalar <- literal = either (const False) (const True)
      (convertValue bits target scalar)
  | Constructor destination [] <- target, Constructor source [] <- sourceType =
      case destination of
        "Integer" -> isInteger source
        "BigInt" -> isInteger source
        "BigUInt" -> isInteger source && nonnegative source
        "Decimal" -> isInteger source
        "Rational" -> isExact source
        _ | destination `elem` ["Float32","Float64"] ->
              isExact source || source `elem` ["Float32","Float64"]
          | destination `elem` ["Complex64","Complex128"] -> isNumeric source
          | isInteger destination, Just (lo,hi) <- integerBounds bits destination,
            Just (from,to) <- integerBounds bits source -> lo <= from && to <= hi
          | otherwise -> False
  | otherwise = False
  where
    nonnegative source = source == "BigUInt" || maybe False ((>= 0) . fst) (integerBounds bits source)

