{-# LANGUAGE PatternSynonyms #-}
-- | Shared totality obligations after typing. This proof view contains no surface
-- syntax, runtime representation choices, or executable code-generation nodes.
module LawSpec.Core.Totality (literalHelpers, Proof(..), ProofDefinition(.., ProofDefinition), ProofContract(..), ProofConstructorContract(..), audit, auditWithContracts, auditWithConstructorContracts, auditDeferring, auditDeferringWithResults, auditDeferringWithTemplates, auditWithRecordInstances, auditErasedWithRecordInstances, strictLet, operationLet, substituteProof, keyedBy, integerAssumptions, integerConversion, payloadPredicate) where

import LawSpec.IndexTerm (IndexGuard(..), IndexRelation(..), IndexTerm(..), IndexOperation(..))
import Control.Monad (unless, when, forM_, foldM, forM)
import Control.Monad.State.Strict (State, evalState, get, put)
import Data.Graph (SCC(..), stronglyConnComp)
import Data.List (intercalate, isPrefixOf, nub, sortOn, stripPrefix)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import LawSpec.Common
import LawSpec.Core (Id(..), Type(..), BinaryOp(..), LogicalOp(..))
import LawSpec.Scalar (Scalar(..), exactValue, integerBounds, isInteger)
import qualified LawSpec.Core.RefinementProof as R
import LawSpec.Core.Semantics (helperValue, scalarEqual)
import Data.Ratio (denominator)
import qualified LawSpec.Core.PayloadPlan as P
import qualified LawSpec.Core.RecordInstances as Records
import LawSpec.Core.SizeChange (Relation, Verdict(..), sizeChange)

-- | Definitions are audited in a small proof language of their own, so the
-- totality audit never depends on how a target would run the code.
-- ref:DEC-total-definitions
data Proof
  = Literal Scalar
  | Variable Id
  | Sequence [Proof]
  | Call Id [Proof]
  | LetCall Id Id [Proof] Proof
  | Match Proof [([Id], Proof)]
  | Construct Id [Proof]
  | DataMatch Proof [(Id,[Id],Proof)]
  | ListMatch Proof Proof Id Id Proof
  | AllElements Proof Id Proof
  | AllPayloads P.Schema String Proof [(Id,Proof)]
  | ListNil
  | ListCons Proof Proof
  | Logical LogicalOp Proof Proof
  -- if c then a else b: a is checked knowing c, and b knowing not c.
  | Conditional Proof Proof Proof
  -- A branch the facts rule out (a constructor whose index contradicts the
  -- scrutinee's): it is total only when the facts are contradictory.
  | Absurd String
  | Negated Proof
  | Comparison BinaryOp Proof Proof
  | ExactComparison BinaryOp Proof Proof
  | ExactArithmetic BinaryOp Proof Proof
  | Division Bool BinaryOp Proof Proof
  | Conversion Bool Proof
  | NarrowInteger (Maybe Integer) (Maybe Integer) Proof
  | Integral Proof
  | TypedDomain [Proof] Proof
  -- A product's checked type, retained through branch binder freshening.
  -- This is type evidence, not an authored Boolean predicate.
  | RecordType Id Proof
  | IsPresent Proof
  | PresentValue Proof
  -- A built-in pure function of its values, such as length: total, and an
  -- atom of the arithmetic, so a guard on it is a fact about it.
  | Opaque String [Proof]
  -- b.f, as the field syntax wrote it: the field of a value's single
  -- constructor at a position, with the range of its integer type. It is
  -- an atom of the arithmetic, so a guard on b.f is a fact about it.
  | Field Id Int (Maybe Integer, Maybe Integer) Proof
  deriving (Eq, Ord, Show)

-- | A call that needs a key of 32 bytes: it is checked where the facts say
-- the key has that length, and nowhere else.
keyedBy :: Proof -> Proof -> Proof
keyedBy key call = Conditional
  (ExactComparison Equal (Opaque "length" [key]) (Literal (SInteger "Integer" 32)))
  call (Absurd unknownKeyLength)

-- | What the audit names where a keyed hash is called and nothing says its
-- key has 32 bytes.
unknownKeyLength :: String
unknownKeyLength = "a hash key that is not known to be 32 bytes"

-- | Each definition with the domains of its arguments, since a call is safe only
-- inside them.
data ProofDefinition = MeasuredDefinition
  { proofId :: Id, proofName :: String, proofLocation :: Maybe Location
  , proofArguments :: [Id], proofBody :: Proof, proofArgumentDomains :: [Proof]
  -- The definition's stated `decreases` measures over its arguments, most
  -- significant first. They are proof obligations at each recursive call,
  -- never assumptions.
  , proofMeasures :: [Proof]
  } deriving (Eq, Show)

-- | A definition that states no measure.
pattern ProofDefinition :: Id -> String -> Maybe Location -> [Id] -> Proof -> [Proof] -> ProofDefinition
pattern ProofDefinition identity name location arguments body domains <- MeasuredDefinition identity name location arguments body domains _
  where ProofDefinition identity name location arguments body domains = MeasuredDefinition identity name location arguments body domains []
{-# COMPLETE ProofDefinition #-}

-- | Contract argument identities are the definition's argument identities. The
-- result binder is fresh and visible only in postconditions. Typed lowering is
-- responsible for Boolean types; this audit checks scope, totality, and truth.
data ProofContract = ProofContract
  { contractOwner :: Id, contractResult :: Id
  , preconditions :: [Proof], postconditions :: [Proof]
  } deriving (Eq, Show)

-- | Ordered field predicates are checked before becoming constructor invariants.
-- Identities belong to the declaration, and are substituted at construction and
-- freshly renamed at each pattern. These primitive predicates cannot call user
-- definitions until constructor/definition dependency cycles are audited.
-- An indexed family's guards (sibling fields share an index; a subtraction
-- never underflows) relate its fields' index measures, named by template for
-- each (field, index) reference. Matching assumes them; construction inside a
-- checked definition proves them.
data ProofConstructorContract = ProofConstructorContract
  { constructorOwner :: Id, constructorParameters :: [Id]
  , constructorConditions :: [Proof]
  , constructorIndexGuards :: [(IndexGuard, [(([Int], Int), (String, [(Id, Int)]))])]
  } deriving (Eq, Show)

-- | The audit for programs with no contracts.
audit :: [ProofDefinition] -> Either [Diagnostic] ()
audit = auditWithContracts []

-- | The audit for programs whose constructors carry no predicates.
auditWithContracts :: [ProofContract] -> [ProofDefinition] -> Either [Diagnostic] ()
auditWithContracts = auditWithConstructorContracts []

-- | Every partial operation in a definition, a division or a narrowing, must be
-- proved safe from its guards, its contracts and its constructors' invariants,
-- or the definition is rejected. ref:DEC-total-definitions
auditWithConstructorContracts :: [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> Either [Diagnostic] ()
auditWithConstructorContracts constructors contracts definitions =
  () <$ auditDeferring constructors contracts definitions

-- | A postcondition the linear prover cannot establish is an error, unless it
-- involves non-linear index arithmetic (products of variables, powers,
-- quotients): those are returned, by definition and postcondition position,
-- to be checked on each result at runtime instead.
auditDeferring :: [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> Either [Diagnostic] [(Id, Int)]
auditDeferring constructors contracts definitions = auditDeferringWithResults constructors contracts definitions M.empty

-- | As auditDeferring, knowing the range of each definition's integer result
-- type: a call's result lies in it, since every target checks the result's
-- conversion.
auditDeferringWithResults :: [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> M.Map Id (Maybe Integer, Maybe Integer) -> Either [Diagnostic] [(Id, Int)]
auditDeferringWithResults = auditDeferringWithTemplates M.empty

-- Compiler-provided template identities survive specialization. Never infer
-- semantic identity or recursion from an executable name's prefix or suffix.
auditDeferringWithTemplates :: M.Map Id (Id,String) -> [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> M.Map Id (Maybe Integer, Maybe Integer) -> Either [Diagnostic] [(Id,Int)]
auditDeferringWithTemplates = auditWithRecordInstances Records.emptyInstances

auditWithRecordInstances :: Records.RecordInstances -> M.Map Id (Id,String) -> [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> M.Map Id (Maybe Integer,Maybe Integer) -> Either [Diagnostic] [(Id,Int)]
auditWithRecordInstances = auditTermination True

-- | The audit of definitions whose `decreases` measures have been erased for
-- code generation. Their termination was judged with the measures present,
-- by 'auditWithRecordInstances' on the same plan, and cannot be judged again
-- without them; definedness, preconditions and result contracts are all
-- checked again here. Verification conditions are discharged before ghost
-- code is erased in SPARK and Why3 alike. ref:DEC-size-change-termination
auditErasedWithRecordInstances :: Records.RecordInstances -> M.Map Id (Id,String) -> [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> M.Map Id (Maybe Integer,Maybe Integer) -> Either [Diagnostic] [(Id,Int)]
auditErasedWithRecordInstances = auditTermination False

auditTermination :: Bool -> Records.RecordInstances -> M.Map Id (Id,String) -> [ProofConstructorContract] -> [ProofContract]
  -> [ProofDefinition] -> M.Map Id (Maybe Integer,Maybe Integer) -> Either [Diagnostic] [(Id,Int)]
auditTermination judged instances templates constructors contracts definitions results = do
  let ids = map proofId definitions
      known = S.fromList ids
      signatures = M.fromList [(proofId d,proofArguments d) | d <- definitions]
      constructorTable = M.fromList [(constructorOwner c,c) | c <- constructors]
      unfoldable = M.fromList [(proofId d,(argument,branches)) | d <- definitions,
        [argument] <- [proofArguments d], DataMatch (Variable subject) branches <- [stripDomains (proofBody d)],
        subject == argument]
      template d = M.findWithDefault (proofId d,proofName d) (proofId d) templates
      components = stronglyConnComp [(d, proofId d,filter (/= proofId d) (concatMap calls (expressions d))) | d <- definitions]
      -- Each definition's group: the definitions it reaches that reach it back.
      cycles = M.fromList [(proofId d,S.fromList (map proofId group)) | CyclicSCC group <- components, d <- group]
      initialFacts = emptyFacts{constructorContracts=constructorTable,unfoldings=unfoldable,recordInstances=instances,
        definitionTemplates=M.fromList [(proofId d,fst (template d)) | d <- definitions],
        resultBounds=results,
        naturalMeasures=naturalFixpoint S.empty,
        measureIds=M.fromListWith (++) [(snd (template d),[proofId d]) | d <- definitions],
        guarantees=M.fromList [(contractOwner c,(parameters,contractResult c,postconditions c)) | c <- contracts,
          not (null (postconditions c)), Just parameters <- [M.lookup (contractOwner c) signatures]]}
      -- A measure is natural when every branch is built from natural values:
      -- literals, its own calls, and calls of measures already known natural.
      naturalFixpoint known =
        let next = S.fromList [name | (name,(_,branches)) <- M.toList unfoldable,
              all (naturalBranch (\callee -> callee == name || callee `S.member` known) . (\(_,_,body) -> body)) branches]
        in if next == known then known else naturalFixpoint next
      contractTable = M.fromList [(contractOwner c,c) | c <- contracts]
      expressions d = proofBody d : proofArgumentDomains d ++ case M.lookup (proofId d) contractTable of
        Nothing -> []
        Just c -> preconditions c ++ postconditions c
  diagnostic Nothing $ do
    unless (length constructors == M.size constructorTable) (Left "duplicate constructor contract")
    forM_ (stronglyConnComp [(c,constructorOwner c,
      concatMap constructorReferences (constructorConditions c)) | c <- constructors]) $ \component ->
        case component of
          AcyclicSCC _ -> pure ()
          CyclicSCC _ -> Left "cyclic constructor predicates require an inductive proof"
    forM_ constructors $ \c -> do
      let parameters = constructorParameters c
          conditions = constructorConditions c
          roots = M.fromList [(name,(index,False)) | (index,name) <- zip [0..] parameters]
      unless (length parameters == S.size (S.fromList parameters)) (Left "duplicate constructor field identity")
      unless (all (`S.member` S.fromList parameters) (concatMap freeVariables conditions))
        (Left "constructor predicate has an out-of-scope variable")
      unless (null (concatMap calls conditions))
        (Left "constructor predicate calls require dependency auditing")
      -- Cycles were rejected above: matching may use another constructor's
      -- invariant, but cannot circularly establish this constructor's own one.
      -- Within a declaration, only earlier predicates establish definedness.
      _ <- foldM (\facts condition -> do
        _ <- walk M.empty M.empty (constructorOwner c) roots facts condition
        pure (assume True condition facts)) initialFacts conditions
      pure ()
    unless (length ids == S.size known) (Left "duplicate total definition identity")
    unless (length contracts == M.size contractTable) (Left "duplicate definition contract")
    forM_ contracts $ \c -> do
      arguments <- maybe (Left "contract names an unknown definition") Right (M.lookup (contractOwner c) signatures)
      unless (contractResult c `notElem` arguments) (Left "contract result must have a fresh identity")
      unless (all (`elem` arguments) (concatMap freeVariables (preconditions c)))
        (Left "definition precondition has an out-of-scope variable")
      unless (all (`elem` (contractResult c : arguments)) (concatMap freeVariables (postconditions c)))
        (Left "definition postcondition has an out-of-scope variable")
      unless (contractOwner c `notElem` concatMap calls (preconditions c ++ postconditions c))
        (Left "a definition contract cannot call its own definition")
  -- Each definition is audited on its own, against signatures and contracts
  -- alone, so one rejected definition does not hide the others' diagnostics.
  audited <- collect $ flip map definitions $ \d -> diagnostic (proofLocation d) $ prefix (proofName d) $ do
    unless (length (proofArguments d) == length (nub (proofArguments d)))
      (Left "duplicate definition argument identity")
    unless (all (`elem` proofArguments d) (concatMap freeVariables (proofArgumentDomains d)))
      (Left "argument domain contains an out-of-scope variable")
    forM_ (concatMap calls (expressions d)) $ \callee -> unless (callee `S.member` known)
      (Left ("total definition calls an adapter or unknown definition: " ++ idText callee ++ "; expose native work as an ability operation and call it from an effectful procedure; total functions require checked definitions"))
    let roots = M.fromList [(name, (index, False)) | (index,name) <- zip [0..] (proofArguments d)]
        bounded = initialFacts{parameterBounds=M.fromList [(name, domainBounds name (proofArgumentDomains d)) | name <- proofArguments d],
          cycleMembers=M.findWithDefault (S.singleton (proofId d)) (proofId d) cycles,
          terminationJudged=judged,
          statedMeasures=M.fromList [(proofId other,(proofArguments other,proofMeasures other)) | other <- definitions, not (null (proofMeasures other))]}
        visit facts expression = walk signatures contractTable (proofId d) roots facts
          (normalizeCalls (M.keys roots ++ S.toList (usedVariables facts)) expression)
        contract = M.lookup (proofId d) contractTable
    unless (all (`elem` proofArguments d) (concatMap freeVariables (proofMeasures d)))
      (Left "a decreases measure may use only the definition's arguments")
    (domains,domainCalls) <- foldM (\(facts,scans) condition -> do
      more <- visit facts condition
      pure (assume True condition facts,scans ++ more)) (bounded,[]) (proofArgumentDomains d)
    (facts,preCalls) <- foldM (\(facts,scans) condition -> do
      more <- visit facts condition
      pure (assume True condition facts,scans ++ more)) (domains,[]) (maybe [] preconditions contract)
    let body = normalizeCalls (M.keys roots ++ S.toList (usedVariables facts)) (proofBody d)
    bodyCalls <- walk signatures contractTable (proofId d) roots facts body
    let decreases = domainCalls ++ preCalls ++ bodyCalls
    postAudits <- fmap concat $ forM (maybe [] pure contract) $ \c ->
      fmap concat $ forM (resultCases signatures contractTable roots facts body) $ \(scope,branchFacts,result) ->
        forM (zip [0..] (postconditions c)) $ \(position,condition) -> do
          -- Definedness is checked with each possible result substituted. Local
          -- field domains stay in their branch and never strengthen a sibling.
          let substituted = substituteProof (M.singleton (contractResult c) result) condition
              checked = normalizeCalls (M.keys scope ++ S.toList (usedVariables branchFacts)) substituted
          postCalls <- walk signatures contractTable (proofId d) scope branchFacts checked
          deferred <- if provesResult signatures contractTable scope branchFacts checked then pure []
            else if nonlinear checked then pure [(proofId d, position)]
            else Left "definition result refinement could not be proved"
          pure (postCalls,deferred)
    pure (proofId d,decreases ++ concatMap fst postAudits,nub (concatMap snd postAudits))
  -- Termination is judged for each group of definitions that call each other,
  -- from the size changes of all its calls together (LawSpec.Core.SizeChange).
  -- One definition calling itself is a group of one. Mutual recursion, a
  -- lexicographic order and arguments that change places need no annotation.
  collect_ $ flip map components $ \component -> do
    let group = case component of
          AcyclicSCC d -> [d]
          CyclicSCC ds -> ds
        members = S.fromList (map proofId group)
        edges = [(caller,callee,relation) | (caller,calls',_) <- audited, caller `S.member` members,
          (callee,relation) <- calls', callee `S.member` members]
        named identity = maybe (idText identity) proofName (M.lookup identity byId)
        at = case group of
          d : _ -> proofLocation d
          [] -> Nothing
    diagnostic at $ case if judged then sizeChange sizeChangeLimit edges else Terminates of
      Terminates -> Right ()
      Loops start path -> Left (named start ++ ": recursion could not be shown to end: no argument is kept and made strictly smaller around the call cycle " ++
        unwords (concatMap (\step -> ["->",named step]) path `startingAt` named start) ++
        "; make one argument smaller on every cycle, or reorder the arguments so one is smaller before any other grows" ++
        concat ["; the measure " ++ named caller ++ " states was not proved to decrease at its call of " ++ named callee
          | (caller,callee,relation) <- take 1 [edge | edge@(caller,_,relation) <- edges,
              maybe False (not . null . proofMeasures) (M.lookup caller byId), not (statedDescent relation)]])
      Exhausted -> Left (unwords (map proofName group) ++ ": recursion could not be shown to end: these definitions call each other in too many different ways to analyse; this is a limit of the analysis, not a counterexample")
  pure (concat [deferred | (_,_,deferred) <- audited])
  where
    diagnostic at = either (Left . pure . (\message -> Diagnostic "total" message at)) Right
    prefix name = either (Left . ((name ++ ": ") ++)) Right
    collect results = case concat [problems | Left problems <- results] of
      [] -> Right [value | Right value <- results]
      problems -> Left problems
    collect_ results = () <$ collect results
    -- The stated measures get lexicographically smaller: the first place
    -- that is not merely kept is strictly smaller.
    statedDescent relation = go (0 :: Int)
      where go place = case M.lookup (negate place - 1,negate place - 1) relation of
              Just True -> True
              Just False -> go (place + 1)
              Nothing -> False
    startingAt steps start = start : steps
    byId = M.fromList [(proofId d,d) | d <- definitions]
    -- Definitions whose bodies use non-linear arithmetic, directly or through
    -- calls, such as the measure of a family indexed by a product.
    bodies = M.fromList [(proofId d, proofBody d) | d <- definitions]
    nonlinearDefinitions = grow S.empty
    grow known =
      let next = S.fromList [name | (name, body) <- M.toList bodies, nonlinearWith known body]
      in if next == known then known else grow next
    nonlinear = nonlinearWith nonlinearDefinitions
    nonlinearWith known expression = case expression of
      ExactArithmetic Multiply a b | constantFactor a == Nothing && constantFactor b == Nothing -> True
      ExactArithmetic Power _ _ -> True
      Division False _ _ _ -> True
      Call callee arguments -> callee `S.member` known || any (nonlinearWith known) arguments
      LetCall _ callee arguments body -> callee `S.member` known || any (nonlinearWith known) (body : arguments)
      _ -> any (nonlinearWith known) (children expression)

-- | These facts come from validated argument types, not executable user
-- preconditions. Callers need not restate a primitive's range in a signature.
integerAssumptions :: Int -> Id -> String -> [Proof]
integerAssumptions bits name primitive = case integerBounds bits primitive of
  Just (lo,hi) -> [bound GreaterEqual lo,bound LessEqual hi]
  Nothing | primitive == "BigUInt" -> [bound GreaterEqual 0]
          | otherwise -> []
  where bound op value = ExactComparison op (Variable name) (Literal (SInteger "Integer" value))

-- | Integer-to-integer conversions need range evidence but never a fractional
-- check. Exact fractions and IEEE inputs must keep their separate obligations.
integerConversion :: Int -> String -> String -> Proof -> Maybe Proof
integerConversion bits target source value
  | not (isInteger source && isInteger target) = Nothing
  | Just (lo,hi) <- integerBounds bits target = Just (NarrowInteger (Just lo) (Just hi) value)
  | target == "BigUInt" = Just (NarrowInteger (Just 0) Nothing value)
  | target `elem` ["Integer","BigInt"] = Just (NarrowInteger Nothing Nothing value)
  | otherwise = Nothing

children :: Proof -> [Proof]
children expression = case expression of
  ListNil -> []
  ListCons first rest -> [first,rest]
  Construct _ fields -> fields
  DataMatch value branches -> value : [body | (_,_,body) <- branches]
  Literal _ -> []
  Variable _ -> []
  Sequence values -> values
  Call _ arguments -> arguments
  LetCall _ _ arguments body -> arguments ++ [body]
  AllElements value _ body -> [value,body]
  AllPayloads _ _ value predicates -> value : map snd predicates
  ListMatch value nil _ _ cons -> [value,nil,cons]
  Match value branches -> value : map snd branches
  Logical _ a b -> [a,b]
  Conditional c a b -> [c,a,b]
  Absurd _ -> []
  Negated value -> [value]
  Comparison _ a b -> [a,b]
  ExactComparison _ a b -> [a,b]
  ExactArithmetic _ a b -> [a,b]
  Division _ _ a b -> [a,b]
  Conversion _ value -> [value]
  NarrowInteger _ _ value -> [value]
  Integral value -> [value]
  TypedDomain facts value -> facts ++ [value]
  RecordType _ value -> [value]
  IsPresent value -> [value]
  PresentValue value -> [value]
  Opaque _ values -> values
  Field _ _ _ value -> [value]

constructorReferences :: Proof -> [Id]
-- Traversal itself inspects stored fields, without borrowing their constructor
-- invariants. Callback matches and constructions do borrow invariants and must
-- remain dependency edges, including when nested under a payload quantifier.
constructorReferences expression = local ++ concatMap constructorReferences (children expression)
  where local = case expression of
          Construct tag _ -> [tag]
          DataMatch _ branches -> [tag | (tag,_,_) <- branches]
          _ -> []

calls :: Proof -> [Id]
calls expression = case expression of
  Call identity arguments -> identity : concatMap calls arguments
  LetCall _ identity arguments body -> identity : concatMap calls (body:arguments)
  _ -> concatMap calls (children expression)

type Provenance = M.Map Id (Int, Bool)
data Facts = Facts
  { nonzero :: S.Set Id, present :: S.Set Id, constraints :: [R.Predicate]
  , universal :: [(Proof,Id,Proof)], truths :: [Proof], usedVariables :: S.Set Id
  , payloads :: [(P.Schema,String,Proof,[(Id,Proof)])]
  , presenceConditions :: [(Proof,Proof)]
  , constructorValues :: M.Map Id (Id,[Proof])
  -- By the matched value's identity: what each of its constructors implies.
  , constructorPredicates :: M.Map Id [(Id,[Id],Proof)]
  , constructorContracts :: M.Map Id ProofConstructorContract
  , emptyLists :: S.Set Id
  -- Single-argument definitions that match on their argument. A call whose
  -- argument has a known constructor equals the selected branch (unfolding).
  , unfoldings :: M.Map Id (Id,[(Id,[Id],Proof)])
  -- Definitions whose every branch is a non-negative constant plus calls of
  -- the same definition: their results are natural numbers (index measures).
  , naturalMeasures :: S.Set Id
  -- Definition identities by template name, so a sibling fact reaches every
  -- specialized instance of a family's index measure.
  , measureIds :: M.Map String [Id]
  -- Each definition's parameters, result binder and postconditions: a call
  -- a goal mentions satisfies its definition's postconditions.
  , guarantees :: M.Map Id ([Id],Id,[Proof])
  -- Each definition's integer result range (see proofResultBounds).
  , resultBounds :: M.Map Id (Maybe Integer, Maybe Integer)
  , definitionTemplates :: M.Map Id Id
  -- The bounds of the audited definition's integer parameters, which a
  -- recursive call on a smaller integer must stay within.
  , parameterBounds :: M.Map Id (Maybe Integer, Maybe Integer)
  -- truths and constraints as sets, for membership: a large record
  -- brings thousands of facts.
  , truthSet :: S.Set Proof
  , constraintSet :: S.Set R.Predicate
  , recordInstances :: Records.RecordInstances
  , recordTypes :: M.Map Id Id
  -- The audited definition and the definitions mutually recursive with it:
  -- a call of one of them is a recursive call, and its size change is kept.
  , cycleMembers :: S.Set Id
  -- Each definition's arguments and stated `decreases` measures.
  , statedMeasures :: M.Map Id ([Id],[Proof])
  -- False when the measures were erased after an audit that judged
  -- termination; see auditErasedWithRecordInstances.
  , terminationJudged :: Bool
  }
emptyFacts :: Facts
emptyFacts = Facts S.empty S.empty [] [] [] S.empty [] [] M.empty M.empty M.empty S.empty M.empty S.empty M.empty M.empty M.empty M.empty M.empty S.empty S.empty Records.emptyInstances M.empty S.empty M.empty True

-- | Only explicit template identities may share a recursion check.
sameDefinition :: Facts -> Id -> Id -> Bool
sameDefinition facts a b = M.findWithDefault a a (definitionTemplates facts) ==
  M.findWithDefault b b (definitionTemplates facts)

-- | Index guards over a constructor's fields, with every choice of measure
-- instance per name; the flag says each name had exactly one instance.
indexGuardConditions :: Facts -> ProofConstructorContract -> [Proof] -> [(Bool, Proof)]
indexGuardConditions facts contract fields =
  [ (all ((== 1) . length) choices, condition)
  | (IndexGuard relation left right, measures) <- constructorIndexGuards contract
  , let names = nub (map (fst . snd) measures)
        choices = [M.findWithDefault [] name (measureIds facts) | name <- names]
  , chosen <- sequence choices
  , let instance' = M.fromList (zip names chosen)
        field path index = do
          (name, steps) <- lookup (path, index) measures
          measure <- M.lookup name instance'
          position <- case path of p : _ -> Just p; [] -> Nothing
          value <- if position < 0 then Nothing else case drop position fields of v : _ -> Just v; [] -> Nothing
          let projected = foldl (\value (tag, offset) -> Field tag offset (Nothing, Nothing) value) value steps
          Just (Call measure [projected])
  , Just a <- [indexProof field left], Just b <- [indexProof field right]
  , let condition = ExactComparison (case relation of IndexEqual -> Equal; IndexAtLeast -> GreaterEqual) a b ]

indexProof :: ([Int] -> Int -> Maybe Proof) -> IndexTerm -> Maybe Proof
indexProof field term = case term of
  IndexConstant n -> Just (Literal (SInteger "Integer" n))
  IndexField position index -> field [position] index
  IndexPath path index -> field path index
  IndexApply op a b -> do
    x <- indexProof field a
    y <- indexProof field b
    case op of
      IndexAdd -> Just (ExactArithmetic Add x y)
      IndexSubtract -> Just (ExactArithmetic Subtract x y)
      IndexMultiply -> Just (ExactArithmetic Multiply x y)
      IndexPower -> Just (ExactArithmetic Power x y)
      _ -> Nothing

-- | Matching a constructor assumes its index guards.
siblingFacts :: Facts -> Id -> [Proof] -> Facts
siblingFacts facts tag fields = case M.lookup tag (constructorContracts facts) of
  Nothing -> facts
  Just contract -> foldl (flip (assume True)) facts (map snd (indexGuardConditions facts contract fields))

walk :: M.Map Id [Id] -> M.Map Id ProofContract -> Id -> Provenance -> Facts -> Proof -> Either String [(Id,Relation)]
walk signatures contracts self provenance facts expression = case expression of
  Construct tag fields -> do
    nested <- concat <$> mapM recur fields
    -- Index guards are proved where every measure has one instance; generic
    -- instances stay runtime-checked at construction.
    indexCalls <- fmap concat $ forM (M.lookup tag (constructorContracts facts)) $ \contract -> do
      let conditions=indexGuardConditions facts contract fields
          intrinsic="lawspec::structural::record::" `isPrefixOf` idText tag
      -- A product's intrinsic constraints must be proved before a checked
      -- definition constructs it. Missing/ambiguous measures are unsupported,
      -- rather than a new class of unchecked product constructors.
      when intrinsic $
        unless (length conditions==length (constructorIndexGuards contract) && all fst conditions)
          (Left ("record index guards require unambiguous checked measures: " ++ idText tag))
      fmap concat $ forM [condition | (True, condition) <- conditions] $ \condition -> do
        scans <- if intrinsic then recur condition else pure []
        unless (provesResult signatures contracts provenance facts condition)
          (Left ("constructor index guard could not be proved: " ++ idText tag))
        pure scans
    forM_ (M.lookup tag (constructorContracts facts)) $ \contract -> do
      unless (length fields == length (constructorParameters contract))
        (Left "constructor contract arity mismatch")
      -- Each condition is its own obligation, proved from what is known and
      -- the conditions before it; the prover splits that into independent
      -- sub-problems, so a field's other fields cost it nothing and a wide
      -- record costs linearly in its fields.
      -- ref:DEC-independent-refinement-obligations
      _ <- foldM (\known (stated, condition) -> do
        let subject = idText tag ++ constructorSubject contract stated
        -- What is known may settle the restriction the other way (a literal
        -- that breaks it): that is a refusal of the value, not a missing proof.
        unless (provesResult signatures contracts provenance known condition)
          (Left (if provesResult signatures contracts provenance known (Negated condition)
            then "constructor field refinement does not hold for the value given: " ++ subject
            else if exhaustsProofBudget known condition
              then "constructor field refinement ran out of proof work before it was decided: " ++ subject
                ++ " (each independent obligation may take " ++ show R.proofBudget
                ++ " steps; this one joins too many alternatives over the same fields, so split the condition into rules over fewer fields)"
            else "constructor field refinement could not be proved: " ++ subject))
        pure (assume True condition known)) facts
          (zip (constructorConditions contract) (instantiateConstructor contract fields))
      pure ()
    pure (nested ++ indexCalls)
  LetCall result callee arguments body -> do
    unless (result `M.notMember` provenance && result `S.notMember` usedVariables facts)
      (Left "call result binder must be fresh")
    before <- recur (Call callee arguments)
    let known = callResultFacts signatures contracts facts result callee arguments
    after <- walk signatures contracts self (M.delete result provenance) known body
    pure (before ++ after)
  TypedDomain domains body -> do
    scoped <- foldM (\current domain -> do
      _ <- walk signatures contracts self provenance current domain
      pure (assume True domain current)) facts domains
    walk signatures contracts self provenance scoped body
  AllPayloads schema name value predicates -> do
    count <- P.arity schema name
    unless (count == length predicates && length predicates == length (nub (map fst predicates)))
      (Left "invalid payload predicate arity or binders")
    before <- recur value
    positions <- P.storedParameters schema name
    after <- concat <$> mapM (\index -> do
      let (binder,body) = predicates !! index
          (fresh,renamed) = freshElement (M.keys provenance) facts value binder body
          scoped = payloadMemberFacts facts schema name value index fresh
      walk signatures contracts self (branchProvenance provenance value [fresh]) scoped renamed) positions
    pure (before ++ after)
  AllElements value _ _ | knownEmpty facts value -> pure []
  AllElements value binder body -> do
    before <- recur value
    let (fresh,renamed) = freshElement (M.keys provenance) facts value binder body
        scoped = elementFacts facts value fresh
    after <- walk signatures contracts self
      (branchProvenance provenance value [fresh]) scoped renamed
    pure (before ++ after)
  ListMatch value nil headName tailName cons -> do
    unless (headName /= tailName) (Left "duplicate List pattern binder")
    before <- recur value
    empty <- walk signatures contracts self provenance (nilFacts facts value) nil
    let (headFresh,tailFresh,renamed) = freshListPattern (M.keys provenance) facts value headName tailName cons
        scoped = consFacts facts value headFresh tailFresh
    nonempty <- walk signatures contracts self
      (branchProvenance provenance value [headFresh,tailFresh]) scoped renamed
    pure (before ++ empty ++ nonempty)
  DataMatch value branches -> do
    unless (not (null branches) && length branches == length (nub [tag | (tag,_,_) <- branches]))
      (Left "invalid constructor match alternatives")
    forM_ branches $ \(tag,binders,_) -> do
      unless (length binders == length (nub binders))
        (Left "duplicate constructor pattern binder")
      forM_ (M.lookup tag (constructorContracts facts)) $ \contract ->
        unless (length binders == length (constructorParameters contract))
          (Left "constructor pattern contract arity mismatch")
    before <- recur value
    let choices = dataBranches provenance facts value branches
    unless (not (null choices)) (Left "known constructor has no matching branch")
    after <- concat <$> mapM (\(scope,known,body) -> walk signatures contracts self scope known body) choices
    pure (before ++ after)
  -- A shared binding (strictLet). Its fact is the value over again, leaf by
  -- leaf, and the value is audited as the prefix; auditing the fact as well
  -- would audit a chain of such bindings twice at every level.
  Match value [([binder], TypedDomain [fact] body)] | fact == bindingFact binder (bindingResult value) -> do
    before <- recur value
    after <- walk signatures contracts self (branchProvenance provenance value [binder]) (assume True fact facts) body
    pure (before ++ after)
  Match value branches -> do
    before <- recur value
    after <- concat <$> mapM (branch value) branches
    pure (before ++ after)
  Call callee arguments -> do
    nested <- concat <$> mapM recur arguments
    parameters <- maybe (Left "unknown definition call") Right (M.lookup callee signatures)
    unless (length parameters == length arguments) (Left "definition call arity mismatch")
    forM_ (M.lookup callee contracts) $ \contract ->
      forM_ (preconditions contract) $ \condition ->
        unless (entails facts (substituteProof (M.fromList (zip parameters arguments)) condition))
          (Left ("definition call precondition could not be proved: " ++ idText callee))
    let relation = M.union (sizeChanges provenance facts arguments) (measureChanges facts self callee arguments)
    if callee /= self && callee `S.notMember` cycleMembers facts then pure nested
    -- A call of the definition itself that makes nothing smaller repeats
    -- for ever whatever the other calls do.
    else if terminationJudged facts && callee == self && not (or (M.elems relation)) then Left
      (if M.member self (statedMeasures facts)
        then "the decreases measure was not proved to get smaller and stay at least 0 at a recursive call, and no argument gets smaller there either"
        else "recursive call has no strict structural descent, and no integer argument moves strictly toward a bound")
    else pure ((callee,relation) : nested)
  Logical op left right -> do
    before <- recur left
    after <- concat <$> mapM (\(scope,known) -> walk signatures contracts self scope known right)
      (conditionBranches signatures contracts provenance facts (op==And) left)
    pure (before ++ after)
  Absurd name -> do
    -- What follows from everything known (a measure of a value whose
    -- constructor is known, a call's guarantees) must contradict.
    let saturated = foldl (\known fact -> foldl (flip (assumeOnce True)) known
          [derived | derived <- derivedFacts known fact, faithful derived, derived `S.notMember` truthSet known]) facts (truths facts)
    unless (entails saturated (Literal (SBool False)))
      (Left (if name == unknownKeyLength
        then "a keyed hash is given a key that is not known to be 32 bytes; say so where the key comes from: (key :: Bytes where prelude.length key = 32)"
        else "a match leaves out " ++ name ++ ", which its value's index allows; add a branch for " ++ name))
    pure []
  Conditional condition yes no -> do
    before <- recur condition
    whenYes <- concat <$> mapM (\(scope,known) -> walk signatures contracts self scope known yes)
      (conditionBranches signatures contracts provenance facts True condition)
    whenNo <- concat <$> mapM (\(scope,known) -> walk signatures contracts self scope known no)
      (conditionBranches signatures contracts provenance facts False condition)
    pure (before ++ whenYes ++ whenNo)
  ExactArithmetic Power base exponent -> do
    unless (entails facts (ExactComparison GreaterEqual exponent (Literal (SInteger "Integer" 0))))
      (Left "pow requires a proven non-negative exponent")
    (++) <$> recur base <*> recur exponent
  Division ieee _ left denominator -> do
    unless (ieee || knownNonzero facts denominator)
      (Left "exact division/quotient/remainder requires a proven nonzero denominator")
    (++) <$> recur left <*> recur denominator
  Conversion total value -> do
    unless total (Left "conversion may fail for values in the declared domain")
    recur value
  NarrowInteger lower upper value -> do
    before <- recur value
    let bound op n = entails facts (ExactComparison op value (Literal (SInteger "Integer" n)))
    unless (maybe True (bound GreaterEqual) lower && maybe True (bound LessEqual) upper)
      (Left "integer conversion range could not be proved")
    pure before
  PresentValue value -> do
    unless (knownPresent facts value) (Left "presentValue requires proven presence")
    recur value
  _ -> concat <$> mapM recur (children expression)
  where
    recur = walk signatures contracts self provenance facts
    branch value (binders, body) =
      walk signatures contracts self (branchProvenance provenance value binders) facts body

-- | How the arguments of a recursive call relate to the caller's parameters,
-- as a size-change relation from the caller's measures to the callee's.
--
-- A parameter has four kinds of measure, each well founded on its own:
--
-- * its structural size: an argument taken from inside the parameter's value
--   (a field, a matched binder) is strictly smaller, the parameter itself is
--   no larger;
-- * its integer value going down: the argument is smaller and still at least
--   the parameter's lower bound (0 for a natural, the type's least value for
--   a bounded integer) or a proven 0;
-- * its integer value going up to its type's upper bound;
-- * its distance below another parameter (a counter rising to a limit): the
--   argument is larger, at most the limit, and the limit is passed on
--   unchanged.
--
-- An integer measure never leaves a finite set of bounds while it strictly
-- decreases, so no call path decreases it for ever. Each strict entry is a
-- proved entailment from the facts at the call; none is assumed.
sizeChanges :: Provenance -> Facts -> [Proof] -> Relation
sizeChanges provenance facts arguments = M.fromListWith (||) (structural ++ numeric ++ limited)
  where
    roots = [(index, name) | (name, (index, False)) <- M.toList provenance]
    rootNames = S.fromList (map snd roots)
    positioned = zip [0..] arguments
    structural =
      [ ((structuralMeasure from, structuralMeasure to), strict)
      | (to, argument) <- positioned, Just (from, strict) <- [valueProvenance provenance argument] ]
    holds op a b = entails facts (ExactComparison op a b)
    constant n = Literal (SInteger "Integer" n)
    unchanged parameter argument = stripDomains argument == Variable parameter || argument == Variable parameter
    -- Comparing every argument with every parameter would ask many pointless
    -- questions: an argument is compared with the parameter in its own
    -- position, the parameters it mentions, and all of them when it mentions
    -- a local binding, whose value the facts relate to the parameters.
    related from parameter to argument =
      from == to || any (\name -> name == parameter || name `S.notMember` rootNames) (freeVariables argument)
    comparisons =
      [ (from, parameter, to, argument, same)
      | (to, argument) <- positioned, (from, parameter) <- roots
      , let same = unchanged parameter argument
      , same || related from parameter to argument ]
    numeric = concat
      [ [((downMeasure from, downMeasure to), down) | down || same || holds LessEqual argument (Variable parameter)] ++
        [((upMeasure from, upMeasure to), up) | up || same || holds GreaterEqual argument (Variable parameter)]
      | (from, parameter, to, argument, same) <- comparisons
      , let (lower, upper) = M.findWithDefault (Nothing, Nothing) parameter (parameterBounds facts)
            down = not same && holds Less argument (Variable parameter) &&
              (maybe False (holds GreaterEqual argument . constant) lower || holds GreaterEqual argument (constant 0))
            up = not same && holds Greater argument (Variable parameter) && maybe False (holds LessEqual argument . constant) upper ]
    limited =
      [ ((limitMeasure limitFrom from, limitMeasure limitTo to), strict)
      | (limitTo, other) <- positioned, (limitFrom, limit) <- roots, unchanged limit other
      , (from, parameter, to, argument, same) <- comparisons, to /= limitTo, from /= limitFrom
      , let strict = not same && holds Greater argument (Variable parameter) && holds LessEqual argument (Variable limit)
      , strict || same || holds GreaterEqual argument (Variable parameter) ]

-- | How a call changes the stated `decreases` measures, compared place by
-- place: the callee's measure at its arguments against the caller's at its
-- parameters. A place is strictly smaller when that is proved and the new
-- value is proved to be at least 0, and no larger when that is proved. The
-- closure over call paths then gives the lexicographic reading: an earlier
-- place gets smaller, or stays and a later one gets smaller.
measureChanges :: Facts -> Id -> Id -> [Proof] -> Relation
measureChanges facts caller callee arguments = M.fromList
  [ ((statedMeasure place, statedMeasure place), strict)
  | Just (_, before) <- [M.lookup caller (statedMeasures facts)]
  , Just (parameters, after) <- [M.lookup callee (statedMeasures facts)]
  , length parameters == length arguments
  , (place, (old, template)) <- zip [0..] (zip before after)
  , let new = substituteProof (M.fromList (zip parameters arguments)) template
        holds op a b = entails facts (ExactComparison op a b)
        strict = holds Less new old && holds GreaterEqual new (Literal (SInteger "Integer" 0))
  , strict || holds LessEqual new old ]

-- | Measure numbers: four kinds for each parameter position, and one for
-- each ordered pair of positions.
-- Stated measures are numbered below zero, apart from every inferred one.
statedMeasure :: Int -> Int
statedMeasure place = negate place - 1

structuralMeasure, downMeasure, upMeasure :: Int -> Int
structuralMeasure index = 4 * index
downMeasure index = 4 * index + 1
upMeasure index = 4 * index + 2

limitMeasure :: Int -> Int -> Int
limitMeasure limit index = 4 * (1048576 * (limit + 1) + index) + 3

-- | Distinct composed relations a group's analysis may reach. Ordinary
-- recursion needs a handful; the bound keeps a pathological group from
-- taking exponential time, and reaching it is reported as incomplete.
sizeChangeLimit :: Int
sizeChangeLimit = 4096

-- | The constant bounds a parameter's domain facts give it.
domainBounds :: Id -> [Proof] -> (Maybe Integer, Maybe Integer)
domainBounds name domains =
  ( maximumMaybe [n | ExactComparison GreaterEqual (Variable v) (Literal (SInteger _ n)) <- domains, v == name]
  , minimumMaybe [n | ExactComparison LessEqual (Variable v) (Literal (SInteger _ n)) <- domains, v == name] )
  where
    maximumMaybe xs = if null xs then Nothing else Just (maximum xs)
    minimumMaybe xs = if null xs then Nothing else Just (minimum xs)

-- | Checked record fields and guarded presentValue projections are strict
-- subterms. Results of calls still have no argument provenance.
valueProvenance :: Provenance -> Proof -> Maybe (Int,Bool)
valueProvenance scope value = case knownResult value of
  Variable name -> M.lookup name scope
  Integral inner -> valueProvenance scope inner
  Field _ _ _ inner -> (\(index,_) -> (index,True)) <$> valueProvenance scope inner
  PresentValue inner -> (\(index,_) -> (index,True)) <$> valueProvenance scope inner
  _ -> Nothing

branchProvenance :: Provenance -> Proof -> [Id] -> Provenance
branchProvenance provenance value binders = foldl extend provenance binders
  where
    source = valueProvenance provenance value
    extend scope name = case source of
      Just (index, _) -> M.insert name (index, True) scope
      Nothing -> M.delete name scope

-- | The body has already passed definedness and termination auditing. Enumerate
-- its explicit result branches for postconditions without pretending that a
-- match is an affine expression, or losing the domains of its bound fields.
resultCases :: M.Map Id [Id] -> M.Map Id ProofContract -> Provenance -> Facts -> Proof -> [(Provenance,Facts,Proof)]
resultCases signatures contracts scope facts expression = case expression of
  LetCall result callee arguments body ->
    recur (M.delete result scope) (callResultFacts signatures contracts facts result callee arguments) body
  ListMatch value nil headName tailName cons ->
    let (headFresh,tailFresh,renamed) = freshListPattern (M.keys scope) facts value headName tailName cons
    in recur scope (nilFacts facts value) nil ++
       recur (branchProvenance scope value [headFresh,tailFresh])
         (consFacts facts value headFresh tailFresh) renamed
  DataMatch value branches -> concat
    [recur local known body | (local,known,body) <- dataBranches scope facts value branches]
  Match value branches -> concat
    [recur (branchProvenance scope value binders) facts body | (binders,body) <- branches]
  TypedDomain domains body -> recur scope (foldl (flip (assume True)) facts domains) body
  Integral body -> [(s,f,Integral value) | (s,f,value) <- recur scope facts body]
  Negated body | hasCallBindings body -> [(s,f,Negated value) | (s,f,value) <- recur scope facts body]
  Logical op left right -> concat
    [ [(s,assume (op /= And) value known,Literal (SBool (op /= And)))
        | possible (op /= And) value] ++
      [ branch | possible (op == And) value,
        branch <- recur s (assume (op == And) value known) right]
    | (s,known,value) <- recur scope (projectionPayloadFacts facts left) left]
  -- Each branch is entered under the paths that give the condition that
  -- truth (conditionBranches), not under every result of the condition: a
  -- conjunction of n calls, such as a generated validator's test of its
  -- rules, has n + 1 results but 2^n paths, of which only one makes it
  -- true. ref:DEC-independent-refinement-obligations
  Conditional condition yes no ->
    concat [recur s known yes | (s,known) <- conditionBranches signatures contracts scope facts True condition] ++
    concat [recur s known no | (s,known) <- conditionBranches signatures contracts scope facts False condition]
  _ -> [(scope,facts,expression)]
  where
    recur = resultCases signatures contracts
    -- A previous short circuit may already have returned a Boolean literal.
    -- Following its opposite path both invents an unevaluated RHS and doubles
    -- every prefix of a left-associated chain. Unknown values keep both paths.
    possible expected value = maybe True (== expected) (literalTruth value)

-- The condition has already passed the strict walk. Preserve only the calls
-- and predicates evaluated on the selected Boolean path, including nested
-- short-circuit RHS calls. A fact from a skipped branch must never escape.
conditionBranches :: M.Map Id [Id] -> M.Map Id ProofContract -> Provenance -> Facts -> Bool -> Proof -> [(Provenance,Facts)]
conditionBranches signatures contracts scope facts truth condition
  | Just value <- literalTruth condition, value /= truth = []
  -- Keep ordinary predicates symbolic. Only evaluated call binders add
  -- contracts that must follow the selected short-circuit path.
  | not (hasCallBindings condition) = [(scope,assume truth condition (projectionPayloadFacts facts condition))]
  | otherwise = case condition of
      LetCall result callee arguments body ->
        recur (M.delete result scope) (callResultFacts signatures contracts facts result callee arguments) truth body
      Negated body -> recur scope facts (not truth) body
      Logical op left right
        -- To make a conjunction true, or a disjunction false, both operands
        -- have the requested truth. Do not enumerate the discarded paths.
        | truth == (op==And) -> concat
            [recur local known truth right | (local,known)<-recur scope facts truth left]
        | otherwise -> recur scope facts truth left ++ concat
            [recur local known truth right | (local,known)<-recur scope facts (not truth) left]
      Conditional selected yes no -> concat
        [recur local known truth yes | (local,known)<-recur scope facts True selected] ++ concat
        [recur local known truth no | (local,known)<-recur scope facts False selected]
      TypedDomain domains body -> recur scope (foldl (flip (assume True)) facts domains) truth body
      Match value branches -> concat
        [recur (branchProvenance scope value binders) facts truth body | (binders,body)<-branches]
      DataMatch value branches -> concat
        [recur local known truth body | (local,known,body)<-dataBranches scope facts value branches]
      _ -> [(local,assume truth value known)
        | (local,known,value)<-resultCases signatures contracts scope facts condition,
          maybe True (==truth) (literalTruth value)]
  where
    recur=conditionBranches signatures contracts

literalTruth :: Proof -> Maybe Bool
literalTruth (Literal (SBool value)) = Just value
literalTruth (Negated value) = not <$> literalTruth value
literalTruth _ = Nothing

-- Only evaluated call binders add result contracts to a Boolean path.
-- Branchless predicates keep the established symbolic entailment path.
hasCallBindings :: Proof -> Bool
hasCallBindings (LetCall _ _ _ _) = True
hasCallBindings expression = any hasCallBindings (children expression)

-- | Definedness has already been audited. Each result branch supplies only the
-- guarantees of calls evaluated in that branch. Universal predicates introduce
-- a hypothetical member, without claiming that the List is inhabited.
provesResult :: M.Map Id [Id] -> M.Map Id ProofContract -> Provenance -> Facts -> Proof -> Bool
provesResult signatures contracts scope facts expression =
  all prove (resultCases signatures contracts scope facts expression)
  where
    prove (local,before,value) = let known = projectionPayloadFacts before value in case value of
      AllPayloads schema name source predicates ->
        provePayload (\facts body -> provesResult signatures contracts local facts body)
          (M.keys local) known schema name source predicates
      AllElements list _ _ | knownEmpty known list -> True
      AllElements (ListCons first rest) binder body ->
        provesResult signatures contracts local known
          (substituteProof (M.singleton binder first) body) &&
        provesResult signatures contracts local known (AllElements rest binder body)
      AllElements list binder body ->
        let (fresh,renamed) = freshElement (M.keys local) known list binder body
        in provesResult signatures contracts local (elementFacts known list fresh) renamed
      _ -> entails known value

-- | The fields a stated constructor condition reads, for a diagnostic: the
-- fields' names (a binder's identity ends with its name).
constructorSubject :: ProofConstructorContract -> Proof -> String
constructorSubject contract stated =
  case [fieldName parameter | parameter <- constructorParameters contract, parameter `elem` freeVariables stated] of
    [] -> ""
    [name] -> ", field " ++ name
    several -> ", fields " ++ intercalate ", " several
  where
    fieldName parameter = lastSegment (idText parameter)
    lastSegment text = case breakOn text of
      (_, Just rest) -> lastSegment rest
      (name, Nothing) -> name
    breakOn text = case text of
      ':' : ':' : rest -> ("", Just rest)
      c : rest -> let (name, after) = breakOn rest in (c : name, after)
      [] -> ("", Nothing)

instantiateConstructor :: ProofConstructorContract -> [Proof] -> [Proof]
instantiateConstructor contract fields =
  map (substituteProof (M.fromList (zip (constructorParameters contract) fields)))
    (constructorConditions contract)

constructorFacts :: Facts -> Id -> [Proof] -> Facts
constructorFacts facts tag fields = case M.lookup tag (constructorContracts facts) of
  Just contract | length fields == length (constructorParameters contract) ->
    foldl (flip (assume True)) facts (instantiateConstructor contract fields)
  _ -> facts

-- | Bind only fields of the selected constructor. Stored refinement matches are
-- instantiated with fresh branch binders and remain local to this alternative.
dataBranches :: Provenance -> Facts -> Proof -> [(Id,[Id],Proof)] -> [(Provenance,Facts,Proof)]
dataBranches scope facts value branches = case known of
  Just (tag,fields) ->
    [(scope,siblingFacts (payloadConstructorFacts (constructorFacts facts tag fields) value tag fields) tag fields,substituteProof (M.fromList (zip binders fields)) body)
      | (candidate,binders,body) <- branches, candidate == tag, length fields == length binders]
  Nothing -> map unknown branches
  where
    -- A source record literal evaluates its fields with strict lets. Their
    -- proof is a sequence of single-result matches whose final body is the
    -- constructed product. walk has audited the entire selected value before
    -- using these branch facts; this normalization never skips that audit.
    known = case knownResult value of
      Construct tag fields -> Just (tag,fields)
      other -> matchIdentity other >>= (`M.lookup` constructorValues facts)
    unknown (tag,binders,body) =
      -- What the branch already uses, computed once: a constructor of a
      -- large record has hundreds of binders. The body's own names are Core
      -- binders, never ::member:: names, and the names freshened before are
      -- all in usedVariables, so the body (the rest of the definition) is
      -- not walked for each match.
      let local0 = S.fromList (binders ++ allVariables value)
          used name taken = name `S.member` taken || name `S.member` usedVariables facts || name `M.member` scope
          allocate (fresh,aliases,taken) binder =
            let name = head [candidate | n <- [0::Int ..], let candidate = Id (idText binder ++ "::member::" ++ show n), not (used candidate taken)]
            in (name : fresh,M.insert binder (Variable name) aliases,S.insert name taken)
          (namesReversed,aliases,_) = foldl allocate ([],M.empty,local0) binders
          names = reverse namesReversed
          renamed = substituteProof aliases body
          fields = map Variable names
          -- Each field is what reading it from the value gives (b.f), so a
          -- guard on b.f is a fact about the field in this branch.
          -- Only for fields a known fact reads, so matches on values no
          -- guard reads add nothing for the solver to carry.
          mentioned = S.fromList [ projectionAtom (unwrapped v) t i | fact <- truths facts, term <- universe fact
                                 , Field t i _ v <- [term] ]
          universe term = term : concatMap universe (children term)
          projected = [ ExactComparison Equal (Variable name) (Variable atom)
                      | faithful value, (index, name) <- zip [0..] names
                      , let atom = projectionAtom (unwrapped value) tag index, atom `S.member` mentioned ]
          local = branchProvenance scope value names
          selected = case matchIdentity value of
            Just identity -> facts{constructorValues=M.insert identity (tag,fields) (constructorValues facts)}
            Nothing -> facts
          tracked = selected{usedVariables=S.union (S.fromList names) (usedVariables selected)}
          conditions = [substituteProof (M.fromList (zip parameters fields)) predicate
            | Just identity <- [matchIdentity value], (candidate,parameters,predicate) <- M.findWithDefault [] identity (constructorPredicates facts),
              candidate == tag, length parameters == length fields]
      in (local,siblingFacts (foldl (flip (assume True)) (payloadConstructorFacts (constructorFacts tracked tag fields) value tag fields) (conditions ++ projected)) tag fields,renamed)

-- Use the common entailment path so a denominator receives the same admitted
-- field domains, constructor predicates and checked-call guarantees as other
-- obligations. The walk still audits the denominator itself independently.
knownNonzero :: Facts -> Proof -> Bool
knownNonzero facts expression = direct || entails facts
  (ExactComparison NotEqual expression (Literal (SInteger "Integer" 0)))
  where
    direct = case expression of
      Integral value -> knownNonzero facts value
      Variable name -> name `S.member` nonzero facts
      Literal scalar -> either (const False) (/= 0) (exactValue scalar)
      _ -> False

knownPresent :: Facts -> Proof -> Bool
knownPresent facts expression =
  (faithful expression && IsPresent expression `S.member` truthSet facts) || case expression of
    Variable name -> name `S.member` present facts
    Literal (SPresent _ (Just _)) -> True
    _ -> False

-- | Assuming a fact also assumes what its calls and quotients guarantee (see
-- derivedFacts). Assuming a fact derives from its parts too, so a derived
-- fact already known is not assumed again; only faithful facts, which are
-- remembered as known, are derived.
assume :: Bool -> Proof -> Facts -> Facts
assume truth expression facts =
  foldl (flip (assumeOnce True)) (assumeOnce truth expression facts)
    [fact | fact <- derivedFacts facts expression, faithful fact, fact `S.notMember` truthSet facts]

assumeOnce :: Bool -> Proof -> Facts -> Facts
assumeOnce truth expression facts =
  let tracked = facts{usedVariables=S.union (usedVariables facts) (S.fromList (allVariables expression))}
      remembered = if truth && faithful expression
        then (if expression `S.member` truthSet tracked then tracked else tracked{truths=expression : truths tracked, truthSet=S.insert expression (truthSet tracked)}) else tracked
      result = assumeSimple truth expression remembered
      -- A conjunction assumed true (a disjunction assumed false) is
      -- assumed part by part below, each part a constraint of its own, so
      -- the whole is not one too: a chain of n conjunctions, nested one a
      -- part, would otherwise keep every prefix, about n * n parts for the
      -- prover to flatten. ref:DEC-independent-refinement-obligations
      decomposed = case expression of
        Logical And _ _ -> truth
        Logical Or _ _ -> not truth
        _ -> False
      constrained = case predicate expression of
        _ | decomposed -> result
        Just p -> let c = if truth then p else R.Not p in if c `S.member` constraintSet result then result else result{constraints=c : constraints result, constraintSet=S.insert c (constraintSet result)}
        Nothing -> result
  in activatePresence constrained

-- | Presence guards are implications, not unconditional payload facts. Consume
-- each pending implication only after its exact subject is known present.
activatePresence :: Facts -> Facts
activatePresence facts =
  let active = [(value,body) | (value,body) <- presenceConditions facts, knownPresent facts value]
      pending = filter (`notElem` active) (presenceConditions facts)
  in foldl (flip (assume True)) facts{presenceConditions=pending} (map snd active)

assumeSimple :: Bool -> Proof -> Facts -> Facts
assumeSimple truth expression facts = case expression of
  RecordType tag value | truth, Just identity <- variableIdentity value ->
    let keep actual = if Records.projects (recordInstances facts) tag actual then actual
          else if Records.projects (recordInstances facts) actual tag then tag else actual
    in facts{recordTypes=M.alter (Just . maybe tag keep) identity (recordTypes facts)}
  -- A capture-avoiding let substitution leaves one binder-free result branch.
  -- Its Boolean result is its body's result. Definedness of the selected
  -- expression remains audited by Match; this only propagates an assumed
  -- input predicate into the constructor facts it already contains.
  Match _ [([],body)] -> assume truth body facts
  DataMatch value branches | Just identity <- matchIdentity value ->
    facts{constructorPredicates=M.insert identity (foldl (flip appendNew) (M.findWithDefault [] identity (constructorPredicates facts))
      [(tag,binders,if truth then body else Negated body) | (tag,binders,body) <- branches]) (constructorPredicates facts)}
  AllPayloads schema name value predicates | truth ->
    facts{payloads=consNew (schema,name,value,predicates) (payloads facts)}
  AllElements value binder body | truth ->
    facts{universal=consNew (value,binder,body) (universal facts)}
  TypedDomain domains body -> assume truth body (foldl (flip (assume True)) facts domains)
  Negated value -> assume (not truth) value facts
  Logical Or (Negated (IsPresent value)) body | truth ->
    facts{presenceConditions=consNew (value,body) (presenceConditions facts)}
  Logical Or body (Negated (IsPresent value)) | truth ->
    facts{presenceConditions=consNew (value,body) (presenceConditions facts)}
  Logical And left right | truth -> assume True right (assume True left facts)
  Logical Or left right | not truth -> assume False right (assume False left facts)
  IsPresent (Variable name) | truth -> facts { present = S.insert name (present facts) }
  ExactComparison op left right -> assumeSimple truth (Comparison op left right) facts
  Comparison op left right
    | (truth && op `elem` [NotEqual,Less,Greater]) ||
      (not truth && op `elem` [Equal,LessEqual,GreaterEqual]) ->
        case nonzeroVariable left right of
          Just name -> facts { nonzero = S.insert name (nonzero facts) }
          Nothing -> facts
  _ -> facts
  where
    nonzeroVariable (Variable name) (Literal scalar)
      | either (const False) (== 0) (exactValue scalar) = Just name
    nonzeroVariable left@(Literal _) right@(Variable _) = nonzeroVariable right left
    nonzeroVariable (Integral left) right = nonzeroVariable left right
    nonzeroVariable left (Integral right) = nonzeroVariable left right
    nonzeroVariable _ _ = Nothing

-- | Only the exact arithmetic constructors enter rational proof normalization.
-- IEEE comparisons deliberately retain Comparison and cannot acquire rational
-- identities such as x - x = 0 or x == x in the presence of NaN/infinity.
linear :: Proof -> Maybe R.Linear
linear expression = case expression of
  Variable name -> Just (R.variable name)
  Literal scalar -> either (const Nothing) (Just . R.constant) (exactValue scalar)
  ExactArithmetic Add a b -> R.plus <$> linear a <*> linear b
  ExactArithmetic Subtract a b -> R.plus <$> linear a <*> (R.scale (-1) <$> linear b)
  -- A constant factor may carry its integer typing: Integral (Literal 2).
  ExactArithmetic Multiply a b
    | Just coefficient <- constantFactor a -> R.scale coefficient <$> linear b
    | Just coefficient <- constantFactor b -> R.scale coefficient <$> linear a
    -- A product of variables is an uninterpreted atom; sorting its factors
    -- makes x * y and y * x the same atom.
    | otherwise -> Just (R.variable (nonlinearAtom "*" (sortOn show (map unwrapped [a, b]))))
  ExactArithmetic Power a b -> Just (R.variable (nonlinearAtom "^" (map unwrapped [a, b])))
  -- An exact quotient, integer quotient or remainder is a pure function of
  -- its operands, so it is an atom too, named by its operator.
  Division False op a b -> Just (R.variable (nonlinearAtom (show op) (map unwrapped [a, b])))
  NarrowInteger _ _ value -> linear value
  Integral value -> linear value
  -- Core lets are strict, single-result sequences. Definedness checks their
  -- prefixes before any arithmetic relation of the result is used.
  Match _ [([],body)] -> linear body
  Call callee arguments -> Just (R.variable (callAtom callee arguments))
  -- The length of a literal is the number the reference semantics gives it
  -- (helperValue), as a text matcher of literals is decided in textPredicate.
  Opaque "length" [value]
    | Just scalar@(SSequence _ _) <- literalScalar value
    , Right count <- helperValue 64 "length" [scalar] >>= exactValue -> Just (R.constant count)
  Opaque name values -> Just (R.variable (Id ("::opaque::" ++ name ++ show (map unwrapped values))))
  -- This is proof normalization only. walk still audits the complete strict
  -- constructor, including fields the projection does not select. General
  -- IEEE comparisons never enter this exact-arithmetic representation.
  Field tag index _ value
    | Construct actual fields <- knownResult value,actual == tag,index >= 0,
      selected:_ <- drop index fields -> linear (knownResult selected)
    | otherwise -> Just (R.variable (projectionAtom (unwrapped value) tag index))
  _ -> Nothing

projectionAtom :: Proof -> Id -> Int -> Id
projectionAtom value tag index = Id ("::field::" ++ idText tag ++ "::" ++ show index ++ "::" ++ show value)

constantFactor :: Proof -> Maybe Rational
constantFactor expression = case expression of
  Literal scalar -> either (const Nothing) Just (exactValue scalar)
  Integral value -> constantFactor value
  _ -> Nothing

predicate :: Proof -> Maybe R.Predicate
predicate expression = case expression of
  -- The proof projection has already substituted a strict let's binding.
  -- Its value remains in the walk, so undefined prefixes are still rejected.
  Match _ [([],body)] -> predicate body
  Literal (SBool value) -> Just (R.Truth value)
  Variable name -> Just (R.Atom name)
  Field tag index _ value
    | Construct actual fields <- knownResult value,actual==tag,index>=0,
      selected:_ <- drop index fields -> predicate (knownResult selected)
    | faithful value -> Just (R.Atom (projectionAtom (unwrapped value) tag index))
  ExactComparison op a b -> do
    relation <- lookup op [(Equal,R.EqualTo),(NotEqual,R.NotEqualTo),(Less,R.LessThan),
      (LessEqual,R.AtMost),(Greater,R.GreaterThan),(GreaterEqual,R.AtLeast)]
    (if integral a && integral b then R.IntegerCompare else R.Compare) relation <$> linear a <*> linear b
  Logical And a b -> R.All <$> mapM predicate [a,b]
  Logical Or a b -> R.Any <$> mapM predicate [a,b]
  -- A Boolean conditional is (c && a) || (not c && b).
  Conditional c a b -> predicate (Logical Or (Logical And c a) (Logical And (Negated c) b))
  Negated a -> R.Not <$> predicate a
  Opaque name values | name `elem` textPredicates -> textPredicate name values
  -- A typed scope assumes its domain facts: it claims they imply its body.
  TypedDomain domains body -> do
    assumed <- mapM predicate domains
    claim <- predicate body
    pure (if null assumed then claim else R.Any [R.Not (R.All assumed), claim])
  -- Every item of a list built from known items: one claim per item, so
  -- x in ["a", "b"] reads as x == "a" or x == "b".
  AllElements value binder body | Just items <- finiteItems value ->
    R.All <$> mapM (\item -> predicate (substituteProof (M.singleton binder item) body)) items
  -- Equality with literal text or bytes is a propositional atom, decided
  -- when both sides are literals. It never enters the arithmetic.
  Comparison op a b | op `elem` [Equal, NotEqual], sequenceLiteral a || sequenceLiteral b, faithful a, faithful b ->
    let equal = case (literalScalar a, literalScalar b) of
          (Just x, Just y) -> R.Truth (scalarEqual x y)
          _ -> R.Atom (Id ("::equal::" ++ show (sortOn show (map unwrapped [a, b]))))
    in Just (if op == Equal then equal else R.Not equal)
  _ -> Nothing

-- | The items of a list whose spine is known.
finiteItems :: Proof -> Maybe [Proof]
finiteItems expression = case expression of
  ListNil -> Just []
  ListCons first rest -> (first :) <$> finiteItems rest
  _ -> Nothing

sequenceLiteral :: Proof -> Bool
sequenceLiteral value = case literalScalar value of
  Just (SSequence _ _) -> True
  _ -> False

-- | The text matchers (LawSpec.Matchers) the Core lowering keeps as atoms.
textPredicates :: [String]
textPredicates = ["startsWith", "endsWith", "textContains", "regexMatches"]

-- | A text matcher is a pure Boolean function of its values: a propositional
-- atom, never a number, so a guard or refinement that tests it is a fact
-- about the same test, alone or joined with others. On literal values it is
-- decided by the reference semantics every runtime matches.
textPredicate :: String -> [Proof] -> Maybe R.Predicate
textPredicate name values = case mapM literalScalar values of
  Just scalars | Right (SBool truth) <- helperValue 64 name scalars -> Just (R.Truth truth)
  _ | all faithful values -> Just (R.Atom (Id ("::predicate::" ++ name ++ show (map unwrapped values))))
    | otherwise -> Nothing

-- | The text helpers whose value on literal text is the text the reference
-- semantics gives (helperValue), whatever the machine profile.
literalHelpers :: [String]
literalHelpers = ["trim", "trimAsciiControl", "caseFold", "rfc822Uncommented", "append", "utf8", "utf16"]

-- | A closed term's value: a literal, or a text helper of literals (a
-- trimmed literal, a literal address without its comments). The audit then
-- decides a restriction on it by evaluation, as a law does, where a helper
-- of anything else stays an atom.
literalScalar :: Proof -> Maybe Scalar
literalScalar expression = case unwrapped expression of
  Literal scalar -> Just scalar
  Opaque name values
    | name `elem` literalHelpers
    , Just scalars <- mapM literalScalar values
    , Right value <- helperValue 64 name scalars -> Just value
  _ -> Nothing

integral :: Proof -> Bool
integral expression = case expression of
  Integral _ -> True
  NarrowInteger _ _ _ -> True
  Literal scalar -> either (const False) ((== 1) . denominator) (exactValue scalar)
  ExactArithmetic _ a b -> integral a && integral b
  _ -> False

variableIdentity :: Proof -> Maybe Id
variableIdentity (Variable name) = Just name
variableIdentity (Integral value) = variableIdentity value
variableIdentity _ = Nothing

-- | What a match is known by: a variable, or a field read from a value the
-- audit can name (d.note). Reading a field is pure, so a match on d.note
-- that is assumed (a validator's condition) and one that must be proved (the
-- record's restriction on note) are about one value: the branches of the
-- goal take the facts assumed of the same branch, Absent and Present alike,
-- as they do for a match on a variable. ref:DEC-match-on-a-field
matchIdentity :: Proof -> Maybe Id
matchIdentity value = case unwrapped value of
  Field tag index _ record | faithful record -> Just (projectionAtom (unwrapped record) tag index)
  other -> variableIdentity other


entails :: Facts -> Proof -> Bool
entails initial expression
  | faithful expression && expression `S.member` truthSet facts = True
  | otherwise = case expression of
    AllPayloads schema name value predicates ->
      provePayload entails [] facts schema name value predicates
    AllElements value _ _ | knownEmpty facts value -> True
    AllElements (ListCons first rest) binder body ->
      entails facts (substituteProof (M.singleton binder first) body) &&
        entails facts (AllElements rest binder body)
    AllElements value binder body ->
      let (fresh,renamed) = freshElement [] facts value binder body
      in entails (elementFacts facts value fresh) renamed
    DataMatch value branches -> all (\(_,known,body) -> entails known body)
      (dataBranches M.empty facts value branches)
    TypedDomain domains body -> entails (foldl (flip (assume True)) facts domains) body
    IsPresent value -> knownPresent facts value
    Logical And a b -> entails facts a && entails facts b
    _ -> case predicate expression of
      Just condition -> R.prove R.proofBudget (constraints (foldl (flip (assumeOnce True)) facts (derivedFacts facts expression))) condition == R.Proven
      Nothing -> False

  where facts = projectionPayloadFacts initial expression

-- | Whether the arithmetic proof of an expression ran out of work, as entails
-- would attempt it; a diagnostic tells that apart from a finished search.
exhaustsProofBudget :: Facts -> Proof -> Bool
exhaustsProofBudget initial expression = case predicate expression of
  Just condition -> R.prove R.proofBudget (constraints (foldl (flip (assumeOnce True)) facts (derivedFacts facts expression))) condition == R.Exhausted
  Nothing -> False
  where facts = projectionPayloadFacts initial expression

-- | Facts that hold of the terms an expression mentions, whatever it asserts:
-- a call satisfies its definition's postconditions (checked definitions are
-- pure, so the call stands for its result) and, on a known constructor,
-- equals the selected branch; and an integer quotient of a
-- non-negative dividend by a positive divisor lies between zero and the
-- dividend.
derivedFacts :: Facts -> Proof -> [Proof]
derivedFacts facts expression = concatMap guarantee (nub calls') ++ concatMap unfolded (nub calls') ++ concatMap bound (nub quotients)
  ++ concatMap productBounds (nub products) ++ concatMap remainderBounds (nub remainders) ++ concatMap measureBounds (nub measures)
  ++ nub fieldDomains ++ nub fieldGuarantees
  where
    terms = universe expression
    remainders = [(a, b) | Division False Remainder a b <- terms]
    measures = [term | term@(Opaque name _) <- terms, name `elem` ["length", "size"]]
    -- A field read from a value lies in its field's domain.
    fieldDomains = concat [ [ExactComparison GreaterEqual term (integer n) | Just n <- [lo]] ++ [ExactComparison LessEqual term (integer n) | Just n <- [hi]]
                          | term@(Field _ _ (lo, hi) _) <- terms ]
    -- A well-typed projection reads a stored constructor field. Instantiate
    -- its admitted contract over projections of the same value, so refined
    -- fields and dependencies survive projection without nominal unwrapping.
    fieldGuarantees = concat
      [ let fields=[Field tag index (Nothing, Nothing) value | index <- [0 .. length (constructorParameters contract) - 1]]
        in instantiateConstructor contract fields ++
           [condition | "lawspec::structural::record::" `isPrefixOf` idText tag,
            (_,condition)<-indexGuardConditions facts contract fields]
      | Field tag _ _ value <- terms, faithful value
      , Just contract <- [M.lookup tag (constructorContracts facts)] ]
    -- A length or a size is never negative, and fits a 64-bit count.
    measureBounds term = [ExactComparison GreaterEqual term (integer 0), ExactComparison LessEqual term (integer (2 ^ (63 :: Int) - 1))]
    -- A remainder takes the dividend's sign and is smaller than the divisor
    -- in magnitude: rem a b lies between 0 and b - 1 when a >= 0 and b > 0.
    remainderBounds (a, b) =
      let r = Division False Remainder a b
          -- Only what is already known, so nested remainders stay cheap.
          holds op x y = maybe False (\c -> R.prove R.proofBudget (constraints facts) c == R.Proven) (predicate (ExactComparison op x y))
          minus x n = ExactArithmetic Subtract x (integer n)
          plus x n = ExactArithmetic Add x (integer n)
          negative x = ExactArithmetic Subtract (integer 0) x
          nonnegative = holds GreaterEqual a (integer 0)
          nonpositive = holds LessEqual a (integer 0)
          sign = [ExactComparison GreaterEqual r (integer 0) | nonnegative] ++ [ExactComparison LessEqual r (integer 0) | nonpositive] ++
                 [ExactComparison LessEqual r a | nonnegative] ++ [ExactComparison GreaterEqual r a | nonpositive]
      in if holds Greater b (integer 0)
           then sign ++ [ExactComparison LessEqual r (minus b 1), ExactComparison GreaterEqual r (negative (minus b 1))]
         else if holds Less b (integer 0)
           then sign ++ [ExactComparison LessEqual r (negative (plus b 1)), ExactComparison GreaterEqual r (plus b 1)]
         else []
    products = [term | term@(ExactArithmetic Multiply _ _) <- terms]
    -- A product of bounded factors lies between the least and greatest of
    -- the products of their bounds (interval arithmetic), which the linear
    -- prover cannot see for itself.
    productBounds term = case interval facts term of
      Just (lo, hi) -> [ExactComparison GreaterEqual term (integer lo), ExactComparison LessEqual term (integer hi)]
      Nothing -> []
    universe term = term : concatMap universe (children term)
    calls' = [(callee, arguments) | Call callee arguments <- terms]
    quotients = [(a, b) | Division False Quotient a b <- terms]
    guarantee (callee, arguments) = case M.lookup callee (guarantees facts) of
      Just (parameters, result, conditions) | length parameters == length arguments ->
        let substitution = M.fromList ((result, Call callee arguments) : zip parameters arguments)
        in map (substituteProof substitution) conditions
      _ -> []
    -- A checked projection may select a field from a constructed product or
    -- a constructor already matched in this branch. Pure calls on those same
    -- fields denote the same result, including when the leaf is still unknown.
    -- The strict walk audits every field before these equations are used.
    unfolded (callee, arguments) =
      [ExactComparison Equal (Call callee arguments) (Call callee projected)
        | let projected = map (expandKnown facts) arguments, projected /= arguments] ++
      [ExactComparison Equal (Call callee arguments) value | Just value <- [unfold facts callee arguments]]
    integer n = Literal (SInteger "Integer" n)
    -- Quotient operands are integers, so a positive divisor is at least one.
    bound (a, b)
      | entails facts (ExactComparison GreaterEqual a (integer 0)) && entails facts (ExactComparison Greater b (integer 0)) =
          let q = Division False Quotient a b
          in [ExactComparison GreaterEqual q (integer 0), ExactComparison LessEqual q a] ++
             -- Halving a positive number makes it smaller.
             [ExactComparison Less q a | entails facts (ExactComparison GreaterEqual b (integer 2)), entails facts (ExactComparison Greater a (integer 0))]
      | otherwise = []

-- | The closed range an integer term lies in, from its constants, the
-- constant bounds known of its variables, and interval arithmetic for +, -
-- and *. Nothing when a bound is unknown.
interval :: Facts -> Proof -> Maybe (Integer, Integer)
interval facts term = case term of
  Literal (SInteger _ n) -> Just (n, n)
  Integral value -> interval facts value
  Conversion _ value -> interval facts value
  NarrowInteger lower upper value ->
    let known = interval facts value
        lo = maximum (concat [[l | Just l <- [lower]], [l | Just (l, _) <- [known]]])
        hi = minimum (concat [[h | Just h <- [upper]], [h | Just (_, h) <- [known]]])
    in if (lower /= Nothing || known /= Nothing) && (upper /= Nothing || known /= Nothing) then Just (lo, hi) else Nothing
  ExactArithmetic Add a b -> do
    (al, ah) <- interval facts a
    (bl, bh) <- interval facts b
    pure (al + bl, ah + bh)
  ExactArithmetic Subtract a b -> do
    (al, ah) <- interval facts a
    (bl, bh) <- interval facts b
    pure (al - bh, ah - bl)
  ExactArithmetic Multiply a b -> do
    (al, ah) <- interval facts a
    (bl, bh) <- interval facts b
    let corners = [al * bl, al * bh, ah * bl, ah * bh]
    pure (minimum corners, maximum corners)
  _ -> do
    let known = concatMap conjuncts (truths facts)
        lows = [n | t <- known, Just (n, True) <- [boundOf t]]
        highs = [n | t <- known, Just (n, False) <- [boundOf t]]
    if null lows || null highs then Nothing else Just (maximum lows, minimum highs)
  where
    conjuncts fact = case fact of
      Logical And a b -> conjuncts a ++ conjuncts b
      TypedDomain domains body -> concatMap conjuncts domains ++ conjuncts body
      _ -> [fact]
    -- A known comparison of exactly this term with a constant: (n, True)
    -- for a lower bound, (n, False) for an upper one.
    boundOf fact = case fact of
      ExactComparison op a b -> compareWith op a b
      Comparison op a b -> compareWith op a b
      _ -> Nothing
    compareWith op a b
      | same a, Just n <- constant b = side op n
      | same b, Just n <- constant a = side (flipped op) n
      | otherwise = Nothing
    -- A side that is one constant, however converted.
    constant t = case strip t of
      Literal (SInteger _ n) -> Just n
      NarrowInteger _ _ inner -> constant inner
      _ -> Nothing
    same t = strip t == strip term
    strip t = case t of
      Integral inner -> strip inner
      Conversion _ inner -> strip inner
      NarrowInteger _ _ inner -> strip inner
      _ -> t
    side op n = case op of
      GreaterEqual -> Just (n, True)
      Greater -> Just (n + 1, True)
      LessEqual -> Just (n, False)
      Less -> Just (n - 1, False)
      _ -> Nothing
    flipped op = case op of
      GreaterEqual -> LessEqual
      Greater -> Less
      LessEqual -> GreaterEqual
      Less -> Greater
      other -> other

freeVariables :: Proof -> [Id]
freeVariables expression = case expression of
  Variable name -> [name]
  LetCall result _ arguments body -> concatMap freeVariables arguments ++ filter (/= result) (freeVariables body)
  AllElements value binder body -> freeVariables value ++ filter (/= binder) (freeVariables body)
  AllPayloads _ _ value predicates -> freeVariables value ++ concat
    [filter (/= binder) (freeVariables body) | (binder,body) <- predicates]
  ListMatch value nil headName tailName cons -> freeVariables value ++ freeVariables nil ++
    filter (`notElem` [headName,tailName]) (freeVariables cons)
  DataMatch value branches -> freeVariables value ++ concat
    [[name | name <- freeVariables body, name `notElem` binders] | (_,binders,body) <- branches]
  Match value branches -> freeVariables value ++ concat
    [[name | name <- freeVariables body, name `notElem` binders] | (binders,body) <- branches]
  _ -> concatMap freeVariables (children expression)

-- | Zeta reduction of a variable alias needs no additional definedness check.
-- Every other strict binding retains its prefix, even when the body ignores it.
-- See Lean's local-definition reduction; unlike total kernel terms, this proof
-- language also represents computations whose definedness must be established.
strictLet :: Id -> Proof -> Proof -> Proof
strictLet binder value body = case value of
  Variable _ -> substituted
  -- let x = (let y = v in e) in body is let y = v in let x = e in body: the
  -- inner binding moves out, so a chain of bindings in a value becomes a
  -- chain in the body. Left where it is, each shared binding's fact would
  -- repeat the whole chain below it and the proof would double per binding
  -- (let floating: Peyton Jones, Partain and Santos, "Let-floating: moving
  -- bindings to give faster programs", ICFP 1996). The value is still
  -- evaluated first, and y's facts are about y alone.
  Match prefix [([name], TypedDomain facts inner)] | floats name ->
    Match prefix [([name], TypedDomain facts (strictLet binder inner body))]
  Match prefix [([], inner)] | chained inner -> Match prefix [([], strictLet binder inner body)]
  _ | shared -> Match value [([binder], TypedDomain [bindingFact binder result] body)]
    | otherwise -> Match value [([], substituted)]
  where
    -- The strict prefix above is audited once. A product's result can be
    -- substituted without copying that prefix into every enclosing product;
    -- otherwise nested record literals double the proof tree at each level.
    -- Only a known constructor is reduced: opaque calls retain their original
    -- proof, and no constructor contract or strict prefix is discarded.
    result = bindingResult value
    -- The inner binder must mean nothing in the body it comes to enclose.
    floats name = name /= binder && name `notElem` allVariables body
    chained expression = case expression of
      Match _ [([name], TypedDomain _ _)] -> floats name
      Match _ [([], inner)] -> chained inner
      _ -> False
    -- A field read off the product the binder stands for is that field: the
    -- product itself is audited once, as the strict prefix, and the prover
    -- reads the same field through knownResult. Copying the whole product
    -- into every read would make a record's proof quadratic in its fields.
    substituted = case result of
      Construct _ _ -> substituteProduct binder result body
      _ -> substituteProof (M.singleton binder result) body
    -- A branching or arithmetic value used more than once keeps its binder. Copying it into
    -- each use multiplies the proof by the number of uses at every dependent
    -- binding, as substitution does in verification-condition generation
    -- (Flanagan and Saxe, "Avoiding exponential explosion", POPL 2001; Why3's
    -- VC sharing). The body instead assumes what the binder equals on each
    -- branch, which the strict prefix has already shown to be defined.
    shared = (branching result || arithmetic result) && length (filter (== binder) (freeVariables body)) > 1
    -- An arithmetic value doubles the same way when a binding uses the
    -- previous binder twice. Its equation is exactly what substitution gave
    -- the linear prover.
    arithmetic expression = case expression of
      ExactArithmetic {} -> True
      Division {} -> True
      NarrowInteger _ _ inner -> arithmetic inner
      Integral inner -> arithmetic inner
      Match _ [([], inner)] -> arithmetic inner
      TypedDomain _ inner -> arithmetic inner
      _ -> False
    branching expression = case expression of
      Conditional {} -> True
      DataMatch {} -> True
      ListMatch {} -> True
      Match _ [([], inner)] -> branching inner
      -- A shared binding (below) whose body branches: the value of a
      -- binding that is itself a chain of bindings.
      Match _ [([_], inner)] -> branching inner
      Match _ (_ : _ : _) -> True
      TypedDomain _ inner -> branching inner
      Integral inner -> branching inner
      _ -> False

-- | What a binder stands for: its value, or the product the value is known
-- to build.
bindingResult :: Proof -> Proof
bindingResult value = case knownResult value of
  product@(Construct _ _) -> product
  _ -> value

-- | What a shared binder equals, branch by branch. A Boolean leaf is an
-- equivalence, so a later guard on the binder still decides the leaf.
bindingFact :: Id -> Proof -> Proof
bindingFact binder = equalTo
  where
    equalTo expression = case expression of
      Conditional condition yes no -> Conditional condition (equalTo yes) (equalTo no)
      DataMatch scrutinee branches | all (\(_, names, _) -> binder `notElem` names) branches ->
        DataMatch scrutinee [(tag, names, equalTo inner) | (tag, names, inner) <- branches]
      Match prefix [([], inner)] -> Match prefix [([], equalTo inner)]
      TypedDomain domains inner -> TypedDomain domains (equalTo inner)
      Integral inner -> equalTo inner
      leaf | truthValued leaf -> Logical Or (Logical And (Variable binder) leaf)
               (Logical And (Negated (Variable binder)) (Negated leaf))
           | otherwise -> ExactComparison Equal (Variable binder) leaf
    truthValued expression = case expression of
      Literal (SBool _) -> True
      Comparison {} -> True
      ExactComparison {} -> True
      Logical {} -> True
      Negated _ -> True
      IsPresent _ -> True
      _ -> False

-- | let x = e in body, where e may be an ability operation's call. Its result
-- is a value of its own: x names it, rather than standing for the opaque
-- call. Past an operation's result check (LawSpec.OperationChecks), which
-- lowers to a typed scope assuming the check, the body knows what the check
-- established about x. Integer marks may wrap either layer.
operationLet :: Bool -> Id -> Proof -> Proof -> Proof
operationLet operation binder bound body = case checked bound of
  Just (value, facts, result) ->
    Match value [([], TypedDomain facts (substituteProof (M.singleton binder (Variable result)) body))]
  Nothing | operation -> Match bound [([], body)]
          | otherwise -> strictLet binder bound body
  where
    checked expression = case expression of
      Integral inner -> checked inner
      Match value [([], inner)] | Just (facts, result) <- scoped inner -> Just (value, facts, result)
      _ -> Nothing
    scoped expression = case expression of
      Integral inner -> scoped inner
      TypedDomain facts@(_ : _) value | Just result <- variable value -> Just (facts, result)
      _ -> Nothing
    variable expression = case expression of
      Integral inner -> variable inner
      Variable result -> Just result
      _ -> Nothing

-- | A binder replaced by the product it names, each field read off the binder
-- becoming the product's field.
substituteProduct :: Id -> Proof -> Proof -> Proof
substituteProduct binder product = substituteProofWith (Just binder) (M.singleton binder product)

-- | Capture-avoiding substitution is required even though ordinary compiler IDs
-- are unique: independently supplied Core may reuse binder IDs across scopes.
substituteProof :: M.Map Id Proof -> Proof -> Proof
substituteProof = substituteProofWith Nothing

-- | Substitution that, for the binder named, also reads fields off the
-- product replacing it. A binder the body binds again is another value: it
-- has left the replacements by then.
substituteProofWith :: Maybe Id -> M.Map Id Proof -> Proof -> Proof
substituteProofWith projecting replacements = substituteCapturing projecting replacements (replacementVariables replacements)

-- | The variables free in what a substitution writes: a binder of one of
-- these names would capture it.
replacementVariables :: M.Map Id Proof -> S.Set Id
replacementVariables = S.fromList . concatMap freeVariables . M.elems

-- | The substitution, with the free variables of its replacements carried
-- along. They change only under a binder that hides a replaced name or is
-- renamed, so they are not collected again at every binder: for a record
-- written into a long chain of bindings that was the square of its size.
substituteCapturing :: Maybe Id -> M.Map Id Proof -> S.Set Id -> Proof -> Proof
substituteCapturing projecting replacements captured expression = case expression of
  Variable name -> M.findWithDefault expression name replacements
  AllElements value binder body -> case branch ([binder],body) of
    ([renamed],result) -> AllElements (recur value) renamed result
    _ -> error "invalid universal binder substitution"
  AllPayloads schema name value predicates -> AllPayloads schema name (recur value)
    [(fresh,renamed) | (binder,body) <- predicates,
      let ([fresh],renamed) = branch ([binder],body)]
  ListMatch value nil headName tailName cons -> case branch ([headName,tailName],cons) of
    ([headFresh,tailFresh],body) -> ListMatch (recur value) (recur nil) headFresh tailFresh body
    _ -> error "invalid List pattern substitution"
  Construct tag fields -> Construct tag (map recur fields)
  DataMatch value branches -> DataMatch (recur value)
    [(tag,names,body') | (tag,binders,body) <- branches, let (names,body') = branch (binders,body)]
  Match value branches -> Match (recur value) (map branch branches)
  ListNil -> ListNil
  ListCons first rest -> ListCons (recur first) (recur rest)
  Literal _ -> expression
  Sequence values -> Sequence (map recur values)
  Call name values -> Call name (map recur values)
  LetCall result callee arguments body -> case branch ([result],body) of
    ([fresh],renamed) -> LetCall fresh callee (map recur arguments) renamed
    _ -> error "invalid call result substitution"
  Logical op a b -> Logical op (recur a) (recur b)
  Conditional c a b -> Conditional (recur c) (recur a) (recur b)
  Absurd name -> Absurd name
  Negated value -> Negated (recur value)
  Comparison op a b -> Comparison op (recur a) (recur b)
  ExactComparison op a b -> ExactComparison op (recur a) (recur b)
  ExactArithmetic op a b -> ExactArithmetic op (recur a) (recur b)
  Division ieee op a b -> Division ieee op (recur a) (recur b)
  Conversion total value -> Conversion total (recur value)
  NarrowInteger lower upper value -> NarrowInteger lower upper (recur value)
  Integral value -> Integral (recur value)
  TypedDomain domains value -> TypedDomain (map recur domains) (recur value)
  RecordType tag value -> RecordType tag (recur value)
  IsPresent value -> IsPresent (recur value)
  PresentValue value -> PresentValue (recur value)
  Opaque name values -> Opaque name (map recur values)
  Field tag index _ (Variable name)
    | Just name == projecting, Just (Construct actual fields) <- M.lookup name replacements
    , actual == tag, index >= 0, selected : _ <- drop index fields -> selected
  Field tag index bounds value -> Field tag index bounds (recur value)
  where
    recur = substituteCapturing projecting replacements captured
    branch (binders,body) =
      let hidden = any (`M.member` replacements) binders
          visible = if hidden then foldr M.delete replacements binders else replacements
          capturing = if hidden then replacementVariables visible else captured
          used = S.fromList (allVariables body ++ binders ++ M.keys replacements ++
            concatMap allVariables (M.elems replacements))
          rename (names,aliases,taken) name
            | name `S.notMember` capturing = (names ++ [name],aliases,taken)
            | otherwise =
                let fresh = head [Id (idText name ++ "::proof::" ++ show n) | n <- [0::Int ..],
                      Id (idText name ++ "::proof::" ++ show n) `S.notMember` taken]
                in (names ++ [fresh],M.insert name (Variable fresh) aliases,S.insert fresh taken)
          (names,aliases,_) = foldl rename ([],M.empty,used) binders
          inner = M.union aliases visible
      in (names, substituteCapturing projecting inner
           (if M.null aliases then capturing else replacementVariables inner) body)

allVariables :: Proof -> [Id]
allVariables term = case term of
  Variable name -> [name]
  LetCall result _ arguments body -> result : concatMap allVariables (body:arguments)
  AllElements value binder body -> allVariables value ++ binder : allVariables body
  AllPayloads _ _ value predicates -> allVariables value ++ concat
    [binder : allVariables body | (binder,body) <- predicates]
  ListMatch value nil headName tailName cons -> allVariables value ++ allVariables nil ++
    [headName,tailName] ++ allVariables cons
  DataMatch value branches -> allVariables value ++ concat
    [binders ++ allVariables body | (_,binders,body) <- branches]
  Match value branches -> allVariables value ++ concat
    [binders ++ allVariables body | (binders,body) <- branches]
  _ -> concatMap allVariables (children term)

-- | A universal fact says nothing about an arbitrary outer value, nor that the
-- list is inhabited. Instantiate it only while proving a property of a fresh,
-- hypothetical member of that same stored list.
freshElement :: [Id] -> Facts -> Proof -> Id -> Proof -> (Id,Proof)
freshElement scope facts value binder body =
  let used = S.unions [usedVariables facts,S.fromList (scope ++ allVariables value ++ allVariables body)]
      fresh = head [Id (idText binder ++ "::member::" ++ show n) | n <- [0::Int ..],
        Id (idText binder ++ "::member::" ++ show n) `S.notMember` used]
  in (fresh,substituteProof (M.singleton binder (Variable fresh)) body)

elementFacts :: Facts -> Proof -> Id -> Facts
elementFacts facts value member = foldl (flip (assume True)) facts
  [substituteProof (M.singleton binder (Variable member)) body
    | (source,binder,body) <- universal facts,
      samePayloadSource (knownResult (expandKnown facts value)) (knownResult (expandKnown facts source))]

-- | Only remember Boolean expressions whose proof view preserves their identity.
-- Sequence/Match and IEEE division are deliberately excluded: the proof
-- extraction erases runtime distinctions there. Exact division keeps its
-- operator, so a quotient is not confused with an exact division.
faithful :: Proof -> Bool
faithful expression = case expression of
  ListNil -> True
  ListCons first rest -> faithful first && faithful rest
  Literal _ -> True
  Variable _ -> True
  Construct _ fields -> all faithful fields
  Call _ arguments -> all faithful arguments
  Logical _ a b -> faithful a && faithful b
  Conditional c a b -> faithful c && faithful a && faithful b
  Absurd _ -> True
  Negated value -> faithful value
  Comparison _ a b -> faithful a && faithful b
  ExactComparison _ a b -> faithful a && faithful b
  ExactArithmetic _ a b -> faithful a && faithful b
  Division False _ a b -> faithful a && faithful b
  Integral value -> faithful value
  IsPresent value -> faithful value
  PresentValue value -> faithful value
  Opaque _ values -> all faithful values
  Field _ _ _ value -> faithful value
  _ -> False


freshListPattern :: [Id] -> Facts -> Proof -> Id -> Id -> Proof -> (Id,Id,Proof)
freshListPattern scope facts value headName tailName body =
  let bound = headName : tailName : scope
      (headFresh,withHead) = freshElement bound facts value headName body
      (tailFresh,renamed) = freshElement (headFresh:bound) facts value tailName withHead
  in (headFresh,tailFresh,renamed)

knownEmpty :: Facts -> Proof -> Bool
knownEmpty facts value = case value of
  ListNil -> True
  Variable name -> name `S.member` emptyLists facts
  _ -> False

nilFacts :: Facts -> Proof -> Facts
nilFacts facts value = case variableIdentity value of
  Just name -> facts{emptyLists=S.insert name (emptyLists facts),
    usedVariables=S.insert name (usedVariables facts)}
  Nothing -> facts

consFacts :: Facts -> Proof -> Id -> Id -> Facts
consFacts facts value headName tailName = foldl (flip (assume True))
  (elementFacts facts value headName)
  [AllElements (Variable tailName) binder body
    | (source,binder,body) <- universal facts,
      samePayloadSource (knownResult (expandKnown facts value)) (knownResult (expandKnown facts source))]


-- | Calls are evaluated before the enclosing strict operation. Branch-local and
-- short-circuited calls stay in their branch. This is a proof-only A-normal form:
-- it neither rewrites executable Core nor assumes a callee's postconditions.
normalizeCalls :: [Id] -> Proof -> Proof
normalizeCalls scope expression = evalState (go expression pure)
  (0,S.fromList (scope ++ allVariables expression))
  where
    fresh :: State (Int,S.Set Id) Id
    fresh = do
      (next,used) <- get
      let choices = [(n,Id ("::call-result::" ++ show n)) | n <- [next..]]
          (index,name) = head [(n,name) | (n,name) <- choices, name `S.notMember` used]
      put (index + 1,S.insert name used)
      pure name
    values [] continuation = continuation []
    values (first:rest) continuation = go first $ \value ->
      values rest (continuation . (value:))
    pair constructor left right continuation = go left $ \a -> go right $ \b -> continuation (constructor a b)
    go term continuation = case term of
      Call callee arguments -> values arguments $ \arguments' -> do
        name <- fresh
        body <- continuation (Variable name)
        pure (LetCall name callee arguments' body)
      LetCall name callee arguments body -> values arguments $ \arguments' -> do
        body' <- go body continuation
        pure (LetCall name callee arguments' body')
      Construct tag fields -> values fields (continuation . Construct tag)
      -- A product conversion's consumer stays in its single constructor
      -- branch, retaining strict evaluation and the fields' provenance.
      -- Fresh names prevent the consumer's free variables being captured.
      DataMatch value [(tag,binders,body)] -> go value $ \value' -> do
        names <- mapM (const fresh) binders
        let renamed = substituteProof (M.fromList (zip binders (map Variable names))) body
        body' <- go renamed continuation
        pure (DataMatch value' [(tag,names,body')])
      DataMatch value branches -> go value $ \value' -> do
        branches' <- mapM (\(tag,binders,body) -> (\body' -> (tag,binders,body')) <$> go body pure) branches
        continuation (DataMatch value' branches')
      -- A strict let/sequence has one result, whose evaluated calls must
      -- remain in scope for its consumer (a projection or constructor guard).
      -- Moving the continuation inside preserves the audited strict prefix.
      Match value [([],body)] -> go value $ \value' -> do
        body' <- go body continuation
        pure (Match value' [([],body')])
      Match value branches -> go value $ \value' -> do
        branches' <- mapM (\(binders,body) -> (,) binders <$> go body pure) branches
        continuation (Match value' branches')
      ListMatch value nil first rest cons -> go value $ \value' -> do
        nil' <- go nil pure
        cons' <- go cons pure
        continuation (ListMatch value' nil' first rest cons')
      AllPayloads schema name value predicates -> go value $ \value' -> do
        predicates' <- mapM (\(binder,body) -> (,) binder <$> go body pure) predicates
        continuation (AllPayloads schema name value' predicates')
      AllElements value binder body -> go value $ \value' -> do
        body' <- go body pure
        continuation (AllElements value' binder body')
      Logical op left right -> go left $ \left' -> do
        right' <- go right pure
        continuation (Logical op left' right')
      Absurd name -> continuation (Absurd name)
      Conditional condition yes no -> go condition $ \condition' -> do
        yes' <- go yes pure
        no' <- go no pure
        continuation (Conditional condition' yes' no')
      TypedDomain domains body -> do
        domains' <- mapM (\value -> go value pure) domains
        body' <- go body continuation
        pure (TypedDomain domains' body')
      RecordType tag value -> go value (continuation . RecordType tag)
      Sequence terms -> values terms (continuation . Sequence)
      ListCons first rest -> pair ListCons first rest continuation
      Comparison op a b -> pair (Comparison op) a b continuation
      ExactComparison op a b -> pair (ExactComparison op) a b continuation
      ExactArithmetic op a b -> pair (ExactArithmetic op) a b continuation
      Division ieee op a b -> pair (Division ieee op) a b continuation
      Negated value -> go value (continuation . Negated)
      Conversion total value -> go value (continuation . Conversion total)
      NarrowInteger lo hi value -> go value (continuation . NarrowInteger lo hi)
      Integral value -> go value (continuation . Integral)
      IsPresent value -> go value (continuation . IsPresent)
      PresentValue value -> go value (continuation . PresentValue)
      Opaque name terms -> values terms (continuation . Opaque name)
      Field tag index bounds value -> go value (continuation . Field tag index bounds)
      _ -> continuation term

-- | Only walk's successful call case may make these guarantees available. A
-- recursive call has already proved strict descent, so this is induction on
-- the same structural measure checked for the entire definition. The new result
-- never inherits argument provenance: an arbitrary returned List is not a
-- structural subterm merely because its producer took one as input.
callResultFacts :: M.Map Id [Id] -> M.Map Id ProofContract -> Facts -> Id -> Id -> [Proof] -> Facts
callResultFacts signatures contracts facts result callee arguments =
  let parameters = M.findWithDefault [] callee signatures
      substitutions = M.fromList (zip parameters arguments)
      guarantees = case M.lookup callee contracts of
        Nothing -> []
        Just contract -> map (substituteProof
          (M.insert (contractResult contract) (Variable result) substitutions)) (postconditions contract)
      existing = Call callee arguments
      remembered | entails facts existing = assume True (Variable result) facts
                 | entails facts (Negated existing) = assume False (Variable result) facts
                 | otherwise = facts
      -- A test such as shortNote d.note, whose definition is one match on
      -- its parameter, says on each branch what that branch's body says when
      -- the result is true, and the opposite when it is false. Kept as an
      -- implication on the matched value, so a later match on d.note (the
      -- restriction a construction must prove) splits into the same
      -- branches, Absent and Present, and each takes its own.
      -- ref:DEC-match-on-a-field
      implied = case (M.lookup callee (unfoldings facts), arguments) of
        (Just (parameter, branches), [argument]) | Just identity <- matchIdentity argument
          , bodies <- [(tag, binders, substituteProof (M.singleton parameter argument) (stripDomains body)) | (tag, binders, body) <- branches]
          , all (\(_, _, body) -> isJust (predicate body)) bodies ->
            M.insert identity (foldl (flip appendNew) (M.findWithDefault [] identity (constructorPredicates remembered))
              (concat [ [(tag, binders, Logical Or (Negated (Variable result)) body), (tag, binders, Logical Or (Variable result) (Negated body))]
                      | (tag, binders, body) <- bodies ]))
              (constructorPredicates remembered)
        _ -> constructorPredicates remembered
      initial = remembered{usedVariables=S.insert result (usedVariables remembered),constructorPredicates=implied}
      -- Checked definitions are pure: equal calls have equal results, and a call
      -- on a known constructor equals the selected branch of its definition.
      equal value = ExactComparison Equal (Variable result) value
      (low, high) = M.findWithDefault (Nothing, Nothing) callee (resultBounds facts)
      evidence = equal existing : [equal unfolded | Just unfolded <- [unfold facts callee arguments]] ++
        [ExactComparison GreaterEqual (Variable result) (Literal (SInteger "Integer" 0))
          | callee `S.member` naturalMeasures facts] ++
        [ExactComparison GreaterEqual (Variable result) (Literal (SInteger "Integer" n)) | Just n <- [low]] ++
        [ExactComparison LessEqual (Variable result) (Literal (SInteger "Integer" n)) | Just n <- [high]]
      -- A fact about the call is also a fact about its named result. The
      -- linear solver relates the two through the equation above, but a
      -- non-linear atom such as call * k is matched by its text, so facts are
      -- restated with the result in place of the call.
      restated = [abstractCall existing (Variable result) fact | fact <- truths facts, fact /= abstractCall existing (Variable result) fact]
  in foldl (flip (assume True)) initial (map (expandKnown facts) guarantees ++ evidence ++ restated)

-- | Replaces a call in the arithmetic, comparison and logical structure of a
-- fact. Calls are pure, so the replacement denotes the same value.
abstractCall :: Proof -> Proof -> Proof -> Proof
abstractCall call replacement = go
  where
    go term | term == call = replacement
    go term = case term of
      Logical op a b -> Logical op (go a) (go b)
      Conditional c a b -> Conditional (go c) (go a) (go b)
      Negated a -> Negated (go a)
      Comparison op a b -> Comparison op (go a) (go b)
      ExactComparison op a b -> ExactComparison op (go a) (go b)
      ExactArithmetic op a b -> ExactArithmetic op (go a) (go b)
      Division ieee op a b -> Division ieee op (go a) (go b)
      Conversion exact a -> Conversion exact (go a)
      NarrowInteger lo hi a -> NarrowInteger lo hi (go a)
      Integral a -> Integral (go a)
      _ -> term

-- | Expanding is bounded by the finite constructor terms and known constructor
-- values it follows; each step removes one known constructor from an argument.
unfold :: Facts -> Id -> [Proof] -> Maybe Proof
unfold facts callee arguments = do
  (parameter,branches) <- M.lookup callee (unfoldings facts)
  [source] <- pure arguments
  let argument = expandKnown facts source
  (tag,fields) <- case argument of
    Construct tag fields -> Just (tag,fields)
    _ -> variableIdentity argument >>= (`M.lookup` constructorValues facts)
  (binders,body) <- case [(binders,body) | (candidate,binders,body) <- branches, candidate == tag] of
    found:_ -> Just found
    [] -> Nothing
  if length binders /= length fields then Nothing
  else Just (expandKnown facts (substituteProof (M.fromList ((parameter,argument) : zip binders fields)) (stripDomains body)))

-- | Replace calls on known constructors by their unfolded branches, through the
-- arithmetic and logic that the linear prover reads.
expandKnown :: Facts -> Proof -> Proof
expandKnown facts term = case term of
  Construct tag fields -> Construct tag (map expand fields)
  DataMatch value branches ->
    let selected = expand value
        known = case knownResult selected of
          Construct tag fields -> Just (tag,fields)
          other -> variableIdentity other >>= (`M.lookup` constructorValues facts)
    in case known of
      Just (tag,fields) | (names,body):_ <- [(names,body) | (candidate,names,body) <- branches,
          candidate == tag,length names == length fields] ->
        expand (substituteProof (M.fromList (zip names fields)) (stripDomains body))
      _ -> DataMatch selected branches
  Field tag position bounds value ->
    let expanded = expand value
        known = knownResult expanded
        constructor = case known of
          Construct actual fields -> Just (actual,fields)
          _ -> variableIdentity known >>= (`M.lookup` constructorValues facts)
        typed = variableIdentity known >>= (`M.lookup` recordTypes facts)
        actualTag = case constructor of Just (actual,_) -> Just actual; _ -> typed
        projectedTag = case actualTag of
          Just actual | Records.projects (recordInstances facts) tag actual -> actual
          _ -> tag
    in case constructor of
      Just (actual,fields) | actual == projectedTag,position >= 0,selected:_ <- drop position fields -> expand selected
      _ -> Field projectedTag position bounds expanded
  Call name values | Just unfolded <- unfold facts name (map expand values) -> unfolded
  Call name values -> Call name (map expand values)
  ExactArithmetic op a b -> ExactArithmetic op (expand a) (expand b)
  ExactComparison op a b -> ExactComparison op (expand a) (expand b)
  Logical op a b -> Logical op (expand a) (expand b)
  Conditional c a b -> Conditional (expand c) (expand a) (expand b)
  Negated value -> Negated (expand value)
  NarrowInteger lower upper value -> NarrowInteger lower upper (expand value)
  Integral value -> Integral (expand value)
  Conversion total value -> Conversion total (expand value)
  _ -> term
  where expand = expandKnown facts

-- | Proof bodies carry typed domains and integral evidence around the match.
-- Neither changes the value, so both are transparent when unfolding.
stripDomains :: Proof -> Proof
stripDomains (TypedDomain _ body) = stripDomains body
stripDomains (Integral body) = stripDomains body
stripDomains body = body

-- A projection or a strict, single-result sequence has a known final value
-- when its selected constructor does. This only normalizes proof terms: walk
-- still checks every strict prefix and every field before using the result.
-- General IEEE comparisons never acquire an exact-arithmetic equality here.
knownResult :: Proof -> Proof
knownResult expression = case stripDomains expression of
  Match _ [([],body)] -> knownResult body
  DataMatch value branches
    | Construct tag fields <- knownResult value
    , [(binders,body)] <- [(names,result) | (candidate,names,result)<-branches,
        candidate==tag,length names==length fields] ->
        knownResult (substituteProof (M.fromList (zip binders fields)) body)
  Field tag index _ value
    | Construct actual fields <- knownResult value,actual == tag,index >= 0,
      selected:_ <- drop index fields -> knownResult selected
  other -> other

naturalBranch :: (Id -> Bool) -> Proof -> Bool
naturalBranch natural body = case stripDomains body of
  Literal scalar -> either (const False) (>= 0) (exactValue scalar)
  Call name _ -> natural name
  ExactArithmetic op a b | op `elem` [Add, Multiply, Power] -> naturalBranch natural a && naturalBranch natural b
  NarrowInteger _ _ value -> naturalBranch natural value
  Integral value -> naturalBranch natural value
  Conversion _ value -> naturalBranch natural value
  _ -> False

nonlinearAtom :: String -> [Proof] -> Id
nonlinearAtom operator operands = Id ("::" ++ operator ++ "::" ++ show operands)

-- | Numeric wrappers do not change a value, so they do not distinguish atoms.
unwrapped :: Proof -> Proof
unwrapped expression = case expression of
  Integral value -> unwrapped value
  NarrowInteger _ _ value -> unwrapped value
  _ -> expression

-- | Calls of checked definitions are pure, so a call is a linear atom: equal
-- callee and arguments denote the same value in every fact.
callAtom :: Id -> [Proof] -> Id
callAtom callee arguments = Id ("::call::" ++ idText callee ++ show arguments)

-- | Canonicalize every named step to one predicate per current type argument.
-- Composed recipes become scoped List/presence/named predicates, allowing a
-- growing recursive application to match its callee's ordinary contract.
payloadPredicate :: P.Schema -> P.Plan -> [(Id,Proof)] -> Proof -> Proof
payloadPredicate schema plan predicates value = case plan of
  P.Ignore -> Literal (SBool True)
  P.Parameter index -> case drop index predicates of
    (binder,body):_ | index >= 0 -> substituteProof (M.singleton binder value) body
    _ -> Conversion False (Sequence [])
  P.Applied "List" [element] ->
    let binder = fresh "element"
    in AllElements value binder (payloadPredicate schema element predicates (Variable binder))
  P.Applied name [element] | name `elem` ["Nullable","Optional"] ->
    Logical Or (Negated (IsPresent value))
      (payloadPredicate schema element predicates (PresentValue value))
  P.Applied name arguments -> AllPayloads schema name value
    [(binder,payloadPredicate schema argument predicates (Variable binder))
      | (index,argument) <- zip [0::Int ..] arguments, let binder = fresh (show index)]
  where
    used = allVariables value ++ concat [binder : allVariables body | (binder,body) <- predicates]
    fresh label = head [Id ("::payload::" ++ label ++ "::" ++ show n) | n <- [0::Int ..],
      Id ("::payload::" ++ label ++ "::" ++ show n) `notElem` used]

samePayloadSource :: Proof -> Proof -> Bool
samePayloadSource left right = case (variableIdentity left,variableIdentity right) of
  (Just a,Just b) -> a == b
  _ -> faithful left && left == right

payloadMemberFacts :: Facts -> P.Schema -> String -> Proof -> Int -> Id -> Facts
payloadMemberFacts facts schema name value index member = foldl (flip (assume True)) facts
  [substituteProof (M.singleton binder (Variable member)) body
    | (other,candidate,source,predicates) <- payloads facts,
      other == schema, candidate == name, samePayloadSource value source,
      (binder,body) <- take 1 (drop index predicates)]

payloadConditions :: P.Schema -> String -> Id -> [Proof] -> [(Id,Proof)]
  -> Either String [Proof]
payloadConditions schema name tag values predicates = do
  let expected = case P.recordTag schema (Constructor name []) of
        Just generic | Records.projects (P.recordInstances schema) generic tag -> generic
        _ -> tag
  plans <- P.fields schema name expected (map P.Parameter [0 .. length predicates - 1])
  unless (length plans == length values) (Left "payload constructor field arity mismatch")
  pure (zipWith (\plan value -> payloadPredicate schema plan predicates value) plans values)

payloadConstructorFacts :: Facts -> Proof -> Id -> [Proof] -> Facts
payloadConstructorFacts facts value tag values = foldl (flip (assume True)) facts
  (concat [either (const []) id (payloadConditions schema name tag values predicates)
    | (schema,name,source,predicates) <- payloads facts, samePayloadSource value source])

-- Eliminate an already assumed payload predicate through a checked product
-- projection. The shared recipe chooses the parameter positions; full record
-- instantiation must agree before a generic recipe can read a concrete tag.
-- This does not borrow constructor contracts or assert that a domain is
-- inhabited. Visit inner fields first so nested projections retain their facts.
projectionPayloadFacts :: Facts -> Proof -> Facts
projectionPayloadFacts initial expression
  | null (payloads initial) = initial
  | otherwise = foldl project initial (reverse (fields expression))
  where
    fields term = [term | Field _ _ _ _ <- [term]] ++ case term of
      -- Derive branch/member facts only after their binders are fresh and
      -- their own premises are in scope, never while visiting an outer goal.
      AllElements value _ _ -> fields value
      AllPayloads _ _ value _ -> fields value
      DataMatch value _ -> fields value
      ListMatch value nil _ _ _ -> fields value ++ fields nil
      Match value branches -> fields value ++ concat [fields body | ([],body)<-branches]
      LetCall _ _ arguments _ -> concatMap fields arguments
      _ -> concatMap fields (children term)
    project known field@(Field actual index _ value) = foldl (flip (assume True)) known
      [payloadPredicate schema plan predicates field
        | (schema,name,source,predicates) <- payloads known, samePayloadSource value source,
          Just expected <- [P.recordTag schema (Constructor name [])],
          Records.projects (P.recordInstances schema) expected actual,
          Right plans <- [P.fields schema name expected (map P.Parameter [0 .. length predicates - 1])],
          index >= 0, plan <- take 1 (drop index plans)]
    project known _ = known

provePayload :: (Facts -> Proof -> Bool) -> [Id] -> Facts -> P.Schema -> String
  -> Proof -> [(Id,Proof)] -> Bool
provePayload prove scope facts schema name original predicates =
  case P.arity schema name of
    Right count | count == length predicates -> case known of
      Just (tag,values) -> either (const False) (all (prove facts))
        (payloadConditions schema name tag values predicates)
      Nothing -> case P.storedParameters schema name of
        Left _ -> False
        Right positions -> all (\index ->
          let (binder,body) = predicates !! index
              (fresh,renamed) = freshElement scope facts value binder body
          in prove (payloadMemberFacts facts schema name value index fresh) renamed) positions
    _ -> False
  where
    value = knownResult (expandKnown facts original)
    known = case value of
      Construct tag values -> Just (tag,values)
      _ -> variableIdentity value >>= (`M.lookup` constructorValues facts)

-- | A fact added to facts already free of duplicates: linear, where nub
-- of the whole list was quadratic in the facts a large record brings.
consNew :: Eq a => a -> [a] -> [a]
consNew x xs = if x `elem` xs then xs else x : xs

appendNew :: Eq a => a -> [a] -> [a]
appendNew x xs = if x `elem` xs then xs else xs ++ [x]
