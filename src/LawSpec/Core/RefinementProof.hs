-- | Exact linear implication checking for refinement obligations. Variables range
-- over rationals: this is sound (but deliberately incomplete) for integer inputs
-- too. Floating expressions must never be lowered to this proof language.
module LawSpec.Core.RefinementProof
  ( Linear, constant, variable, plus, scale, evaluateLinear
  , Relation(..), Predicate(..), Verdict(..), prove, evaluatePredicate
  , proofBudget, independentProblems
  ) where

import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Data.Graph (flattenSCC, stronglyConnComp)
import Data.List (nub, minimumBy)
import Data.Ord (comparing)
import Control.Monad.State.Strict
import Control.Monad (foldM)
import LawSpec.Core (Id)

-- | Obligations are kept linear, a constant plus rational multiples of
-- variables, because linear implication over the rationals is decidable and
-- cheap, and that covers the index and bound arithmetic laws use.
-- ref:DEC-proof-producing-index-layer
data Linear = Linear Rational (M.Map Id Rational) deriving (Eq, Ord, Show)

-- | A term with no variables.
constant :: Rational -> Linear
constant n = Linear n M.empty

-- | A term that is one variable with coefficient one.
variable :: Id -> Linear
variable name = Linear 0 (M.singleton name 1)

-- | Zero coefficients are dropped, so equal terms have one representation.
plus :: Linear -> Linear -> Linear
plus (Linear a xs) (Linear b ys) =
  Linear (a + b) (M.filter (/= 0) (M.unionWith (+) xs ys))

-- | As plus, scaling keeps the representation normal.
scale :: Rational -> Linear -> Linear
scale n (Linear a xs) = Linear (n * a) (M.filter (/= 0) (M.map (n *) xs))

-- | A counterexample search evaluates terms at concrete values; a missing value
-- means the term cannot be judged there.
evaluateLinear :: M.Map Id Rational -> Linear -> Maybe Rational
evaluateLinear values (Linear n xs) =
  (n +) . sum <$> mapM (\(name,k) -> (k *) <$> M.lookup name values) (M.toList xs)

-- | The six comparisons a refinement may state between linear terms.
data Relation = EqualTo | NotEqualTo | LessThan | AtMost | GreaterThan | AtLeast
  deriving (Eq, Ord, Show)

-- | Refinements are lowered into this small language, so the prover never sees
-- floating arithmetic, which has no exact identities. ref:ieee-754
data Predicate
  = Truth Bool
  | Atom Id
  | Compare Relation Linear Linear
  -- Typed lowering must establish that both values are integral.
  | IntegerCompare Relation Linear Linear
  | Not Predicate
  | All [Predicate]
  | Any [Predicate]
  deriving (Eq, Ord, Show)

-- | Neither Unknown nor Exhausted is a counterexample. Exhausted says the
-- search ran out of its work budget on one independent sub-problem before it
-- decided it; Unknown says the search finished without a proof.
data Verdict = Proven | Unknown | Exhausted deriving (Eq, Show)

-- | The work one independent sub-problem may spend (see prove). Splitting a
-- problem into independent sub-problems makes this a bound per sub-problem,
-- so it does not shrink as unrelated facts accumulate: the refinements of a
-- record's other fields never count against a field's obligation.
-- ref:DEC-independent-refinement-obligations
proofBudget :: Int
proofBudget = 10000

-- | A candidate counterexample is checked against the predicate exactly.
evaluatePredicate :: M.Map Id Rational -> M.Map Id Bool -> Predicate -> Maybe Bool
evaluatePredicate numbers booleans predicate = case predicate of
  Truth b -> Just b
  Atom name -> M.lookup name booleans
  Compare relation a b -> relationFunction relation <$> evaluateLinear numbers a <*> evaluateLinear numbers b
  IntegerCompare relation a b -> relationFunction relation <$> evaluateLinear numbers a <*> evaluateLinear numbers b
  Not p -> not <$> evaluatePredicate numbers booleans p
  All ps -> conjunction ps
  Any ps -> disjunction ps
  where
    recur = evaluatePredicate numbers booleans
    conjunction [] = Just True
    conjunction (p:ps) = do b <- recur p; if b then conjunction ps else Just False
    disjunction [] = Just False
    disjunction (p:ps) = do b <- recur p; if b then Just True else disjunction ps

relationFunction :: Ord a => Relation -> a -> a -> Bool
relationFunction relation = case relation of
  EqualTo -> (==)
  NotEqualTo -> (/=)
  LessThan -> (<)
  AtMost -> (<=)
  GreaterThan -> (>)
  AtLeast -> (>=)

-- | An inequality represents linear <= 0, or linear < 0 when strict is True.
data Inequality = Inequality Linear Bool deriving (Eq, Ord, Show)
data Conjunct = Numeric Inequality | Boolean Id Bool deriving (Eq, Ord, Show)
type Work = StateT Int Maybe

spend :: Int -> Work ()
spend n = do
  available <- get
  if n > available then lift Nothing else put (available - n)

-- | The search is bounded by a budget, so compilation always terminates; running
-- out of budget gives Exhausted, which is as safe as Unknown.
-- ref:DEC-evidence-statuses
--
-- The implication is decided as the unsatisfiability of the assumptions with
-- the negated conclusion, split twice before any search, as Why3's split_vc
-- and SPARK's one-check-per-VC do:
--
-- * A conclusion that is a conjunction is proved one conjunct at a time.
-- * The conjuncts of that problem are grouped by the names (atoms and
--   variables) they share. Groups that share no name are independent: a
--   conjunction of them is unsatisfiable exactly when one group is, since
--   models of the groups combine (rationals and Booleans, disjoint names;
--   the separation Nelson-Oppen combination rests on). Each group is then
--   searched alone, the groups holding the negated conclusion first.
--
-- Without the split, the disjunctive normal form of the whole problem is the
-- product of every assumption's alternatives: a record whose fields each
-- allow two or three cases (a membership, a `||`, a `!=`) multiplied out past
-- the budget at about nine fields, though each field's obligation needs only
-- its own refinement. With it the work for a field is the work of the group
-- its refinement belongs to, and the work for a record grows linearly with
-- its fields. ref:DEC-independent-refinement-obligations
prove :: Int -> [Predicate] -> Predicate -> Verdict
prove budget assumptions conclusion
  | budget <= 0 = Exhausted
  | otherwise = combine (map one (goals conclusion))
  where
    combine verdicts
      | all (== Proven) verdicts = Proven
      | Exhausted `elem` verdicts = Exhausted
      | otherwise = Unknown
    -- A conjunction assumed whole and part by part (a && (b && c), then
    -- b && c, then c) flattens to the same part several times; a repeated
    -- disjunction would multiply the normal form for nothing.
    -- The assumptions are flattened, grouped and their own groups decided
    -- once for the whole conclusion, not once for each of its conjuncts: a
    -- record's construction proves one conjunct a field from the same
    -- assumptions, one a field, so redoing that work for every conjunct grew
    -- with the square of the record's width.
    -- ref:DEC-independent-refinement-obligations
    groups = assumptionGroups (distinct (concatMap conjuncts assumptions))
    groupOf = M.fromList [(name, index) | (index, (names, _)) <- zip [0 :: Int ..] groups, name <- S.toList names]
    -- (each group's own verdict, decided when first asked, then shared)
    alone = M.fromList [(index, decide budget parts) | (index, (_, parts)) <- zip [0 :: Int ..] groups]
    -- One conjunct of the conclusion: proved when one independent group of
    -- the assumptions with its negation is inconsistent. The groups that
    -- share a name with the negation join it; the others are decided alone.
    one goal =
      let negated = distinct (conjuncts (Not goal))
          touched = S.fromList [index | part <- negated, name <- mentioned part, Just index <- [M.lookup name groupOf]]
          joined = concat [parts | (index, (_, parts)) <- zip [0 :: Int ..] groups, index `S.member` touched]
          problems = filter (any fst) (independentProblemsMarked joined negated)
          verdicts = map (decide budget . map snd) problems ++
            [verdict | (index, verdict) <- M.toList alone, not (index `S.member` touched)]
      in if Proven `elem` verdicts then Proven
         else if Exhausted `elem` verdicts then Exhausted else Unknown

-- | The predicates in their first order, each once.
distinct :: [Predicate] -> [Predicate]
distinct = go S.empty
  where
    go _ [] = []
    go seen (p:ps)
      | p `S.member` seen = go seen ps
      | otherwise = p : go (S.insert p seen) ps

-- | Whether one conjunction is inconsistent, within the budget.
decide :: Int -> [Predicate] -> Verdict
decide budget parts = case evalStateT obligation budget of
  Just True -> Proven
  Just False -> Unknown
  Nothing -> Exhausted
  where
    obligation = do
      alternatives <- normalForm True (All parts)
      and <$> mapM inconsistent alternatives

-- | The parts of a conclusion that are proved separately.
goals :: Predicate -> [Predicate]
goals predicate = case predicate of
  All ps -> concatMap goals ps
  Not (Any ps) -> concatMap (goals . Not) ps
  Not (Not p) -> goals p
  Truth True -> []
  _ -> [predicate]

-- | The parts of an assumed conjunction.
conjuncts :: Predicate -> [Predicate]
conjuncts predicate = case predicate of
  All ps -> concatMap conjuncts ps
  Not (Any ps) -> concatMap (conjuncts . Not) ps
  Not (Not p) -> conjuncts p
  Truth True -> []
  _ -> [predicate]

-- | The names a predicate mentions: its atoms and its variables.
mentioned :: Predicate -> [Id]
mentioned predicate = case predicate of
  Truth _ -> []
  Atom name -> [name]
  Compare _ a b -> linearNames a ++ linearNames b
  IntegerCompare _ a b -> linearNames a ++ linearNames b
  Not p -> mentioned p
  All ps -> concatMap mentioned ps
  Any ps -> concatMap mentioned ps
  where linearNames (Linear _ coefficients) = M.keys coefficients

-- | The assumptions and the negated goal's parts, split into groups that
-- share no name, the groups holding a goal part first. A part that mentions
-- no name is a group of its own. Grouping is a connected-components pass
-- over the graph linking each part to its names, linear in their number.
independentProblems :: [Predicate] -> [Predicate] -> [[Predicate]]
independentProblems assumptions negatedGoal =
  let problems = independentProblemsMarked assumptions negatedGoal
  in map (map snd) (filter (any fst) problems ++ filter (not . any fst) problems)

-- | As independentProblems, each part marked whether it is the goal's.
independentProblemsMarked :: [Predicate] -> [Predicate] -> [[(Bool, Predicate)]]
independentProblemsMarked assumptions negatedGoal =
  let parts = zip [0 :: Int ..] (map ((,) True) negatedGoal ++ map ((,) False) assumptions)
      partNodes = [ (Just part, Left index, map Right (nub (mentioned (snd part))))
                  | (index, part) <- parts ]
      nameEdges = M.fromListWith (++) [ (name, [Left index]) | (index, part) <- parts, name <- nub (mentioned (snd part)) ]
      nameNodes = [ (Nothing, Right name, indices) | (name, indices) <- M.toList nameEdges ]
      groups = [ [part | Just part <- group] | group <- map flattenSCC (stronglyConnComp (partNodes ++ nameNodes)) ]
  in filter (not . null) groups

-- | The assumptions split into groups that share no name, each with the
-- names it mentions (a part that mentions none is a group of its own).
assumptionGroups :: [Predicate] -> [(S.Set Id, [Predicate])]
assumptionGroups assumptions =
  [ (S.fromList (concatMap mentioned parts), parts)
  | group <- independentProblemsMarked assumptions [], let parts = map snd group ]

-- | Bounded disjunctive normalization keeps Boolean reasoning explicit. Every
-- resulting branch must be inconsistent to prove the original implication.
normalForm :: Bool -> Predicate -> Work [[Conjunct]]
normalForm truth predicate = do
  spend 1
  case predicate of
    Truth b -> pure (if b == truth then [[]] else [])
    Atom name -> pure [[Boolean name truth]]
    Not p -> normalForm (not truth) p
    All ps | truth -> conjunction ps
           | otherwise -> disjunction ps
    Any ps | truth -> disjunction ps
           | otherwise -> conjunction ps
    Compare relation a b -> comparison (if truth then relation else complement relation) (plus a (scale (-1) b))
    IntegerCompare relation a b ->
      let value = plus a (scale (-1) b)
      in case if truth then relation else complement relation of
        LessThan -> comparison AtMost (plus value (constant 1))
        GreaterThan -> comparison AtLeast (plus value (constant (-1)))
        NotEqualTo -> do
          lower <- comparison AtMost (plus value (constant 1))
          upper <- comparison AtLeast (plus value (constant (-1)))
          pure (lower ++ upper)
        other -> comparison other value
  where
    disjunction ps = do
      parts <- mapM (normalForm truth) ps
      spend (sum (map length parts))
      pure (concat parts)
    conjunction ps = foldM combine [[]] ps
    combine branches p = do
      next <- normalForm truth p
      -- Check multiplication without overflowing the bounded Int work counter.
      remaining <- get
      if toInteger (length branches) * toInteger (length next) > toInteger remaining
        then lift Nothing
        else do
          spend (length branches * length next)
          pure [a ++ b | a <- branches, b <- next]
    comparison relation value = pure $ case relation of
      EqualTo -> [[bound False value, bound False (scale (-1) value)]]
      NotEqualTo -> [[bound True value], [bound True (scale (-1) value)]]
      LessThan -> [[bound True value]]
      AtMost -> [[bound False value]]
      GreaterThan -> [[bound True (scale (-1) value)]]
      AtLeast -> [[bound False (scale (-1) value)]]
    bound strict value = Numeric (Inequality value strict)

complement :: Relation -> Relation
complement relation = case relation of
  EqualTo -> NotEqualTo
  NotEqualTo -> EqualTo
  LessThan -> AtLeast
  AtMost -> GreaterThan
  GreaterThan -> AtMost
  AtLeast -> LessThan

inconsistent :: [Conjunct] -> Work Bool
inconsistent conjuncts = do
  spend (length conjuncts)
  let booleans = [(name,b) | Boolean name b <- conjuncts]
  if any (\(name,b) -> (name,not b) `elem` booleans) booleans
    then pure True
    else eliminate (nub [inequality | Numeric inequality <- conjuncts])

-- | Fourier-Motzkin elimination combines each lower bound with each upper bound.
-- Positive scaling preserves order. A combined bound is strict if either input
-- is strict; dropping that distinction would mishandle boundary equalities.
eliminate :: [Inequality] -> Work Bool
eliminate inequalities = do
  spend (length inequalities + 1)
  if any contradiction inequalities then pure True
  else case nub (concat [M.keys coefficients | Inequality (Linear _ coefficients) _ <- inequalities]) of
    [] -> pure False
    variables -> do
      let coefficient name (Inequality (Linear _ coefficients) _) = M.findWithDefault 0 name coefficients
          cost name = toInteger (length (filter ((> 0) . coefficient name) inequalities)) *
            toInteger (length (filter ((< 0) . coefficient name) inequalities))
          name = minimumBy (comparing cost) variables
          positive = filter ((> 0) . coefficient name) inequalities
          negative = filter ((< 0) . coefficient name) inequalities
          independent = filter ((== 0) . coefficient name) inequalities
      remaining <- get
      if cost name > toInteger remaining then lift Nothing
      else do
        spend (fromInteger (cost name))
        let combine upper@(Inequality a strictA) lower@(Inequality b strictB) =
              Inequality (plus (scale (negate (coefficient name lower)) a)
                (scale (coefficient name upper) b)) (strictA || strictB)
        eliminate (nub (independent ++ [combine upper lower | upper <- positive, lower <- negative]))
  where
    contradiction (Inequality (Linear n coefficients) strict) =
      M.null coefficients && if strict then n >= 0 else n > 0
