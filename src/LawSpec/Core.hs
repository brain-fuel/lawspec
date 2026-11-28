{-# LANGUAGE PatternSynonyms #-}
-- | Authoritative typed terms shared by evaluators and backends. This module has
-- no dependency on the surface syntax, inference, or a testing framework.
module LawSpec.Core where

import LawSpec.Core.Policy (StagePolicy)
import LawSpec.Core.Machine (Machine, Supervisor)
import GHC.Generics (Generic)
import LawSpec.IndexTerm (FamilyIndex(..),ConstructorIndex(..),IndexGuard)
import LawSpec.Common
import LawSpec.Scalar (Scalar)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set

-- | Core names everything by a resolved identity rather than by its spelling, so
-- two units' declarations of the same name never meet and an emitter never
-- resolves a name again. ref:DEC-typed-core-boundary
newtype Id = Id { idText :: String } deriving (Eq, Ord, Show, Generic)

-- Escape declaration-name contents independently of the qualified identity's
-- separators. Kept here so source elaboration and typed projections agree.
escapeIdentity :: String -> String
escapeIdentity=concatMap (\c -> case c of ':' -> "%3A"; '%' -> "%25"; _ -> [c])
-- | Type parameters of indexed families take values as well as types, so Core
-- records which a parameter expects. ref:DEC-indexed-families-as-evidence
data Kind = ValueKind | TypeKind | KindArrow Kind Kind deriving (Eq, Show, Generic)
-- | One type language for every target: a constructor applied to type and index
-- arguments, a variable, or a function. Targets map it, they never extend it.
-- ref:DEC-typed-core-boundary
data Type = Constructor String [Argument] | TypeVariable Id | Arrow Type Type deriving (Eq, Ord, Show, Generic)
-- | A type may be indexed by a value as well as a type, as Vec n a is, so an
-- argument is either. ref:DEC-indexed-families-as-evidence
data Argument = TypeArgument Type | IndexArgument Index deriving (Eq, Ord, Show, Generic)
-- | Indices are natural numbers or variables only; richer index arithmetic is
-- elaborated into these before Core. ref:DEC-gadts-and-index-arithmetic
data Index = Natural Integer | IndexVariable Id deriving (Eq, Ord, Show, Generic)
-- | Most types in generated code are primitives with no arguments.
scalarType :: String -> Type
scalarType n = Constructor n []
-- | Core types are curried, while every target declares an adapter with all its
-- arguments at once, so emitters need the arguments and result apart.
functionType :: Type -> ([Type], Type)
functionType (Arrow a b) = let (as,r) = functionType b in (a:as,r)
functionType t = ([],t)

-- | The names a signature gives its parameters, by position: add ::
-- (a :: Int32) -> Int32 -> Int32 declares a for the first and none for the
-- second, which generated code then names from its type (LawSpec.Naming).
-- The result's name is not kept: it is the spec's alone.
-- PositionalParameters asks for the names every release before 0.34 wrote
-- (value0, value1). The compiler emits an adapter's canonical reference
-- with them, so the digest a host compares never depends on a parameter's
-- name. ref:DEC-generated-parameter-names
data ParameterNames = DeclaredParameters [Maybe String] | PositionalParameters deriving (Eq, Ord, Show, Generic)

-- | No parameter is named.
unnamedParameters :: ParameterNames
unnamedParameters = DeclaredParameters []

-- | A bound variable keeps both its resolved identity, for evaluation, and its
-- written name, so generated code and messages use what the user wrote.
data Binder = Binder { binderId :: Id, binderName :: String, binderType :: Type } deriving (Eq, Show, Generic)
-- | An async declaration is an adapter whose result arrives later, as each
-- target's task; Declaration builds a synchronous one.
-- declarationUses is its ability row: the abilities it needs a handler for,
-- declared on an adapter and inferred for a definition. A native adapter
-- receives one handler per ability, in this order, before its arguments.
-- declarationParameters is how generated code names its parameters: the
-- names its signature declares. They are presentation, never identity.
data Declaration = MkDeclaration { declarationId :: Id, declarationName :: String, declarationType :: Type, declarationOrigin :: Origin, declarationAsync :: Bool, declarationUses :: [AbilityRef], declarationSource :: Maybe (String,String), declarationTemplate :: Maybe (Id,String), declarationParameters :: ParameterNames } deriving (Eq, Show, Generic)
pattern Declaration :: Id -> String -> Type -> Origin -> Declaration
pattern Declaration identity name ty origin <- MkDeclaration identity name ty origin _ _ _ _ _
  where Declaration identity name ty origin = MkDeclaration identity name ty origin False [] Nothing Nothing unnamedParameters
{-# COMPLETE Declaration #-}
-- | A definition supplies a checked body rather than a user-owned adapter.
-- Calls retain resolved declaration identities; the total-definition audit
-- determines which declaration bodies may be invoked within this closed set.
-- An orchestration is a definition that may call adapters: a workflow, whose
-- composition LawSpec generates. It is run natively, never evaluated by the
-- compiler. Definition builds an ordinary one.
data Definition = MkDefinition
  { definitionDeclaration :: Declaration, definitionArguments :: [Binder]
  , definitionBody :: Expr, definitionOrchestrates :: Bool
  -- A workflow stage's policies, which the target's workflow runtime applies.
  , definitionPolicy :: Maybe (StagePolicy Id)
  } deriving (Eq, Show, Generic)
pattern Definition :: Declaration -> [Binder] -> Expr -> Definition
pattern Definition declaration arguments body <- MkDefinition declaration arguments body _ _
  where Definition declaration arguments body = MkDefinition declaration arguments body False Nothing
{-# COMPLETE Definition #-}
-- | Products are single-constructor declarations; sums retain the identity of
-- each constructor even when their payloads have identical representations.
data DataDeclaration = MkDataDeclaration
  { dataId :: Id, dataName :: String, dataParameters :: [Id]
  , dataConstructors :: [DataConstructor], dataOrigin :: Origin
  -- An indexed family's erased index table, keyed by constructor identity.
  , dataIndex :: Maybe FamilyIndex
  -- A handle: a type whose values only adapters create. LawSpec passes them
  -- along unopened; it never generates, builds or inspects one, and two are
  -- equal only when they are the same value.
  , dataHandle :: Bool
  -- A bound handle's native type, written for the target being emitted
  -- (set from the target's type binding when it names the type in full).
  , dataNative :: Maybe String
  -- Closed structural products keep their canonical descriptor separately
  -- from nominal declarations and dependency/cache fingerprints.
  , dataStructural :: Maybe StructuralRecord
  -- The fields a masking block says to show masked, by name, for the record
  -- and for its generated draft. Targets read it to mask what they render
  -- for people: failure output and native renderings. The checked renderer
  -- (maskedR) is an ordinary definition and does not depend on it.
  -- ref:DEC-masking
  , dataMasks :: Masking
  } deriving (Eq, Show, Generic)

-- | A record's masked fields. Its own type so that a record without a
-- masking block keeps the identity it had (LawSpec.Core.Identity).
newtype Masking = Masking [(String, Mask)]
  deriving (Eq, Show, Generic)

dataMasking :: DataDeclaration -> [(String, Mask)]
dataMasking declaration = let Masking fields = dataMasks declaration in fields

-- | A record or a wrapper: its one constructor bears the type's own name,
-- so targets declare it as one product. A `one of` with a single case is
-- still a sum, and targets keep its case. The type's own name is read from
-- its identity, because a target may display the type under another name.
-- ref:DEC-one-case-sums
productDeclaration :: DataDeclaration -> Bool
productDeclaration declaration = case dataConstructors declaration of
  [constructor] ->
    dataStructural declaration /= Nothing
      || constructorName constructor == lastSegment (idText (dataId declaration))
      -- The built-in collections (Set, KeyVal, Queue and so on) are declared
      -- with one hidden constructor and are each target's native collection.
      || take (length collections) (idText (dataId declaration)) == collections
  _ -> False
  where
    collections = "lawspec.collections::type::"
    lastSegment text = case breakSegment text of
      (_, rest@(_ : _)) -> lastSegment rest
      (segment, []) -> segment
    breakSegment (':' : ':' : rest) = ([], rest)
    breakSegment (c : rest) = let (segment, after) = breakSegment rest in (c : segment, after)
    breakSegment [] = ([], [])

-- | How a masked field is shown.
data Mask = MaskHidden | MaskLast Integer | MaskEmail
  -- A keyed hash: by the named algorithm, or by the default one.
  | MaskHash (Maybe String)
  -- A digest by the named or the default algorithm, which needs no key,
  -- and the context that separates this field's digests from every other
  -- field's: <unit>.<Record>.<field>.
  | MaskDigest (Maybe String) String
  deriving (Eq, Show, Generic)
pattern DataDeclaration :: Id -> String -> [Id] -> [DataConstructor] -> Origin -> Maybe FamilyIndex -> DataDeclaration
pattern DataDeclaration identity name parameters constructors origin index <- MkDataDeclaration identity name parameters constructors origin index _ _ _ _
  where DataDeclaration identity name parameters constructors origin index = MkDataDeclaration identity name parameters constructors origin index False Nothing Nothing (Masking [])
{-# COMPLETE DataDeclaration #-}
-- Predicate indexes refer to the constructor's authoritative typed terms.
-- Grouping retains the field each restriction belongs to without duplicating
-- expressions or imposing the source's field order on type identity.
data StructuralRecord = StructuralRecord
  { structuralDescriptor :: String, structuralPredicates :: [(String,[Int])] }
  | RecordWithIndexGuards
  { structuralDescriptor :: String, structuralPredicates :: [(String,[Int])]
  , storedStructuralIndexGuards :: [IndexGuard] }
  deriving (Eq, Show, Generic)

-- Intrinsic relationships belong to the product, independently of any nominal
-- constructor that stores it. Unconstrained products retain their v1 identity.
structuralIndexGuards :: StructuralRecord -> [IndexGuard]
structuralIndexGuards (RecordWithIndexGuards _ _ guards) = guards
structuralIndexGuards _ = []

-- The same admitted guards feed reference evaluation, proof facts and schemas.
declarationIndexGuards :: DataDeclaration -> Id -> [IndexGuard]
declarationIndexGuards declaration tag =
  maybe [] (maybe [] constructorIndexGuards . lookup (idText tag) . familyIndexConstructors) (dataIndex declaration) ++
  [guard | Just structure <- [dataStructural declaration]
         , tag `elem` map constructorId (dataConstructors declaration)
         , guard <- structuralIndexGuards structure]
-- | A GADT constructor's equations fix declaration parameters to types over its
-- existentials: a value of T args uses the constructor only where each
-- equation matches its argument, which also determines the existentials.
data DataConstructor = DataConstructor
  { constructorId :: Id, constructorName :: String
  , constructorFields :: [Binder], constructorPredicates :: [Expr]
  , constructorOrigin :: Origin
  , constructorEquations :: [(Id, Type)]
  , constructorExistentials :: [Id]
  } deriving (Eq, Show, Generic)
-- | Synthetic nodes explicitly have no source span; elaboration never fabricates
-- expression ranges from the containing law's location.
data Origin = SourceSpan Span | GeneratedFrom Id deriving (Eq, Show, Generic)
-- | Every expression carries its type and origin, so an emitter never infers a
-- type and every diagnostic can point at source. ref:DEC-typed-core-boundary
data Expr = Expr { expressionType :: Type, expressionNode :: Node, expressionOrigin :: Origin } deriving (Eq, Show, Generic)
-- | The unit without its definitions' `decreases` measures. A measure is a
-- binding at the head of a body that only the totality audit reads; once a
-- program is admitted, generated code has no use for it.
unitWithoutMeasures :: Unit -> Unit
unitWithoutMeasures u = u { unitDefinitions = [d { definitionBody = body (definitionBody d) } | d <- unitDefinitions u] }
  where
    body expression = case expressionNode expression of
      Let binder _ rest | isDecreasesBinder (binderName binder) -> body rest
      _ -> expression

-- | The closed set of operations a law or definition may perform; each target
-- must implement every one. Source operations enter through the front end;
-- checked execution planning may introduce its finite-search operation.
-- ref:DEC-elaborate-before-core
data Node
  = Constant Scalar
  | Construct Id [Expr]
  | Match Expr [MatchCase]
  | AllElements Expr Binder Expr
  -- | A list of the body's value for each element, in order; and the
  -- elements the Bool body accepts, in order. ref:DEC-list-map-filter
  | MapElements Expr Binder Expr
  | FilterElements Expr Binder Expr
  -- | The list's elements folded into the initial value by the body, which
  -- sees the accumulator and one element: from the first element when the
  -- flag is set, from the last otherwise. ref:DEC-capability-instances
  | FoldElements Bool Expr Expr Binder Binder Expr
  -- Execution-only finite search. The body returns -1 (false), 0 (unknown)
  -- or 1 (true); each item is evaluated once, stopping at a decisive result.
  | SearchElements Bool Expr Binder Expr
  | AllPayloads Expr [(Binder, Expr)]
  | Local Id
  | ExternalCall Id [Expr]
  | Binary BinaryOp Evidence Expr Expr
  | Unary UnaryOp Expr
  | ShortCircuit LogicalOp Expr Expr
  -- if c then a else b: only the branch c selects is evaluated.
  | If Expr Expr Expr
  | Convert Conversion Type Expr
  | Helper Builtin [Expr]
  -- An ability operation: the handler its ability has where it runs answers
  -- it (evidence passing; see docs/explanation/abilities.md).
  | Perform Operation [Expr]
  -- The body, with one ability handled here: so far, catching a Fail E
  -- ability's failure as Left (prelude.attempt), giving Either E A.
  | Handle Handling Expr
  -- In a law: how many times the recording handler of the operation's
  -- ability has been called for it, with these arguments when given.
  | Calls Operation (Maybe [Expr])
  -- let x = e in body: e is evaluated first, then body with x bound to its
  -- value; `a; b` is a let whose binder is unused. This is what orders the
  -- operations a definition performs.
  | Let Binder Expr Expr
  -- b.f: the field at a position of a value of a single-constructor type
  -- (the constructor). Checking reads it directly; a backend sees the match
  -- it stands for (lowerFieldNodes), so a record of many fields costs one
  -- node per access, not one binder per field.
  | Project Id Int Expr
  -- b with f = v: the value with the field at a position replaced; v is
  -- evaluated first, then b.
  | Update Id Int Expr Expr
  deriving (Eq, Show, Generic)

-- An ability at type arguments: Gateway, or Fail SignupError.
data AbilityRef = AbilityRef { abilityRefId :: Id, abilityRefArguments :: [Type] }
  deriving (Eq, Ord, Show, Generic)
data Operation = Operation { operationAbility :: AbilityRef, operationName :: String }
  deriving (Eq, Ord, Show, Generic)
-- How Handle treats its body: catching a Fail ability's failure as Left, or
-- running it with a handler installed for an ability (`handle e with h end`).
-- Handlers are tail-resumptive or aborting, so neither needs a continuation.
data Handling = CatchFailure AbilityRef | WithHandler AbilityRef HandlerRef deriving (Eq, Show, Generic)

-- ability Name params is op :: T ... end. Operation types range over the
-- ability's parameters; an operation's other type variables (raise's result)
-- are instantiated where it is used.
data Ability = Ability
  { abilityId :: Id, abilityName :: String, abilityParameters :: [Id]
  , abilityOperations :: [(String, Type)], abilityOrigin :: Origin
  -- The type arguments the unit uses the ability at (its operation types
  -- are already instantiated at them).
  , abilityArguments :: [Type]
  -- The production handler's native constructor when lawspec.edn binds
  -- one (handlers), set for the target being emitted; otherwise the tests
  -- use the hand-written <Ability>Handler in the unit's adapter module.
  , abilityNative :: Maybe [String]
  -- What each operation that `fails with E` fails with: Fail E, by
  -- operation. A native handler fails by raising the runtime's Fail.
  , abilityFailures :: [(String, AbilityRef)]
  -- ability A with T: each case that runs A's native handler makes it with
  -- the case's T, a resource every such handler of the case shares.
  , abilityResource :: Maybe Type
  -- The names each operation's signature gives its parameters, by
  -- operation: presentation, as a declaration's are.
  , abilityOperationParameters :: [(String, ParameterNames)]
  } deriving (Eq, Show, Generic)

-- | The names an ability's operation declares for its parameters.
operationParameters :: Ability -> String -> ParameterNames
operationParameters ability operation = maybe unnamedParameters id (lookup operation (abilityOperationParameters ability))

-- A unit's ability, as its operations refer to it.
abilityInstance :: Ability -> AbilityRef
abilityInstance a = AbilityRef (abilityId a) (abilityArguments a)

-- The unit that declares an ability: <unit>::ability::<Name>. A unit that
-- imports an ability refers to the same ability, so its native pieces (the
-- interface, the production handler and the recording) live with the owner.
abilityOwner :: Ability -> Id
abilityOwner = Id . ownerOf . idText . abilityId
  where
    ownerOf text = case text of
      ':' : ':' : rest | take 9 rest == "ability::" -> ""
      c : rest -> c : ownerOf rest
      [] -> []

-- The instance a reference names, with the unit that owns it when that unit
-- is among these, and otherwise the first unit that uses it.
findAbility :: [Unit] -> AbilityRef -> Maybe (Unit, Ability)
findAbility units ref = case [(u, a) | (u, a) <- found, unitId u == abilityOwner a] ++ found of
  x : _ -> Just x
  [] -> Nothing
  where found = [(u, a) | u <- units, a <- unitAbilities u, abilityInstance a == ref]

-- Whether a unit needs an ability's handler: it owns the ability, a law runs
-- under one of its handlers, a declaration's row names it, or a spec handler
-- answers it. Importing a unit copies its abilities, so membership of
-- unitAbilities alone does not show use.
unitUsesAbility :: Unit -> Ability -> Bool
unitUsesAbility u a = abilityOwner a == unitId u || abilityInstance a `elem` used
  where
    used = concatMap (map fst . propertyHandlers) (unitProperties u) ++
      concatMap declarationUses (unitDeclarations u) ++
      concatMap handlerAbilities (unitHandlers u)

-- The abilities a unit owns, at every type any unit uses them at, so each
-- target generates every instance's pieces once, with the owner.
ownedAbilities :: [Unit] -> Unit -> [Ability]
ownedAbilities units u = distinct [] [a | v <- u : units, a <- unitAbilities v, abilityOwner a == unitId u]
  where
    distinct seen (a : rest)
      | abilityInstance a `elem` seen = distinct seen rest
      | otherwise = a : distinct (abilityInstance a : seen) rest
    distinct _ [] = []
-- A spec handler: a checked definition per operation (its clause), taking
-- the handler's state first when it has one and then returning Pair result
-- state; handlerState is the state's type and starting value.
data Handler = Handler
  { handlerId :: Id, handlerName :: String, handlerAbility :: AbilityRef
  , handlerClauses :: [(String, Id)], handlerState :: Maybe (Type, Expr)
  , handlerOrigin :: Origin
  -- handler h for A, B: the abilities after the first, answered from the
  -- same state. A law that runs h for several makes one h and installs it
  -- for each.
  , handlerAlso :: [AbilityRef]
  } deriving (Eq, Show, Generic)

-- Every ability a handler answers.
handlerAbilities :: Handler -> [AbilityRef]
handlerAbilities h = handlerAbility h : handlerAlso h
-- Which handler a law runs under for one ability.
data HandlerRef = ProductionHandler | SpecHandler Id | RecordingHandler HandlerRef
  deriving (Eq, Ord, Show, Generic)

-- | A caller relies on an ability operation's refined result only after a
-- check at the call: `let r = op ... in if p r then r else unreachable m`,
-- where m is this message. Admission reads the check as the fact p r, and
-- evidence reports it as runtime-checked. ref:DEC-operation-result-checks
operationResultCheck :: String -> String
operationResultCheck operation = operationResultCheckPrefix ++ operation

-- | The operation a check's message names, if it is one.
operationResultChecked :: String -> Maybe String
operationResultChecked message
  | take (length operationResultCheckPrefix) message == operationResultCheckPrefix =
      Just (drop (length operationResultCheckPrefix) message)
  | otherwise = Nothing

operationResultCheckPrefix :: String
operationResultCheckPrefix = "a handler's result is outside the type of "

-- The built-in Fail E ability: raise :: E -> a aborts to the nearest handler.
failAbilityId :: Id
failAbilityId = Id "lawspec::ability::Fail"
failAbility :: Ability
failAbility = Ability failAbilityId "Fail" [Id "Fail::e"]
  [("raise", Arrow (TypeVariable (Id "Fail::e")) (TypeVariable (Id "Fail::raise::a")))]
  (GeneratedFrom failAbilityId) [] Nothing [] Nothing []

-- A stable key for an ability instance, the same on every target: its
-- identity, then its type arguments' keys in parentheses.
abilityKey :: AbilityRef -> String
abilityKey (AbilityRef identity arguments) = idText identity ++ concatMap (\t -> "(" ++ typeKey t ++ ")") arguments
  where
    typeKey (Constructor n []) = n
    typeKey (Constructor n args) = n ++ "(" ++ concatMap argumentKey args ++ ")"
    typeKey (TypeVariable v) = idText v
    typeKey (Arrow a b) = typeKey a ++ "->" ++ typeKey b
    argumentKey (TypeArgument t) = typeKey t ++ ";"
    argumentKey (IndexArgument (Natural n)) = show n ++ ";"
    argumentKey (IndexArgument (IndexVariable v)) = idText v ++ ";"

-- An operation's parameter and result types at its ability's arguments.
operationSignature :: Ability -> AbilityRef -> String -> Maybe ([Type], Type)
operationSignature ability (AbilityRef _ arguments) name = do
  ty <- lookup name (abilityOperations ability)
  let table = zip (abilityParameters ability) arguments
      go t = case t of
        TypeVariable v -> maybe t id (lookup v table)
        Arrow a b -> Arrow (go a) (go b)
        Constructor n args -> Constructor n (map argument args)
      argument a = case a of
        TypeArgument x -> TypeArgument (go x)
        _ -> a
  pure (functionType (go ty))

-- The identity an evaluator or emitter calls an operation by.
operationId :: Operation -> Id
operationId (Operation ability name) = Id (abilityKey ability ++ "::" ++ name)

-- Whether an ability is the built-in Fail.
isFail :: AbilityRef -> Bool
isFail = (== failAbilityId) . abilityRefId
-- | A match names the constructor by identity, so sums whose payloads look alike
-- are still told apart.
data MatchCase = MatchCase
  { caseConstructor :: Id, caseBinders :: [Binder], caseBody :: Expr
  } deriving (Eq, Show, Generic)

-- | Arithmetic and comparison are Core operations, not calls to a target's
-- operators, because their meaning must be LawSpec's on every target.
-- ref:DEC-portable-exact-arithmetic
data BinaryOp = Add | Subtract | Multiply | Divide | Quotient | Remainder | Power
  | Equal | NotEqual | Less | LessEqual | Greater | GreaterEqual deriving (Eq, Ord, Show, Generic)
-- | As for BinaryOp, negation and not have LawSpec's meaning on every target.
data UnaryOp = Negate | Not deriving (Eq, Show, Generic)
-- | And and or short-circuit, so a guard can protect the operand after it on
-- every target alike.
data LogicalOp = And | Or deriving (Eq, Ord, Show, Generic)
-- | A conversion records whether the user wrote it or the compiler inserted it
-- to check an argument, so diagnostics blame the right place.
data Conversion = Explicit | CheckedArgument deriving (Eq, Show, Generic)
-- | Evidence fixes the arithmetic domain before code generation. Backends must
-- neither choose a promotion nor infer a capability from surface syntax.
data Evidence = Numeric Type | Structural Type deriving (Eq, Show, Generic)
-- | Operations every runtime must provide with identical semantics, such as IEEE
-- classification and half-even rounding, rather than leave to each language's
-- library. ref:ieee-754
data Builtin = Length | IsPresent | PresentValue | RealPart | ImaginaryPart
  | IsNaN | IsInfinite | IsFinite | IsNegativeZero | RoundHalfEven | Checked | Compare | Select
  -- A branch the indices rule out: the totality audit proves it is never
  -- reached; reaching it anyway fails.
  | Unreachable
  -- An undecided verification search is a diagnostic, never Boolean false.
  -- Only the execution planner introduces this helper; source definitions
  -- cannot use it to evade their intrinsic totality checks.
  | IncompleteSearch
  -- concurrently (C a b ...) is C a b ...; matched at once, as an all
  -- group's steps are, its fields are evaluated at the same time.
  | Concurrently
  -- Matchers over Text (LawSpec.Matchers): a prefix, a suffix, a part, and a
  -- whole-text match of a portable regex (LawSpec.Regex), pattern first.
  | StartsWith | EndsWith | TextContains | RegexMatches
  -- recorded key value: whether value's portable rendering equals the
  -- recording stored under recorded/<key>. It reads the project when the
  -- law runs, so it is not pure.
  | Recorded
  -- Built-in resources (LawSpec.Resources): acquireResource kind gives a
  -- path or a saved environment, releaseResource kind value frees it, and
  -- freePort kind gives a port number. They act on the world, so they are
  -- not pure.
  | AcquireResource | ReleaseResource | FreePort
  -- Sequences (Text, Bytes and List): two joined, the items from one index
  -- to another, the item at an index (a Maybe), the integers from one to
  -- another, a Bytes' octets and back, a Text's UTF-8 encoding, an integer
  -- in decimal, and texts joined by a separator.
  | Append | Slice | At | Range | Octets | BytesOf | Utf8 | TextOf | Join
  -- Text into pieces and without surrounding white space (see textWhiteSpace).
  | Split | Trim | Words | Lines
  -- Text tests and trims named for exactly what they do: whether every code
  -- point is Unicode white space (textWhiteSpace), and the text without the
  -- code points up to U+0020 at its two ends. ref:DEC-text-pieces
  | IsUnicodeWhitespace | TrimAsciiControl
  -- An RFC 822 address without its comments, as Mail::RFC822::Address's
  -- valid() removes them before it matches (LawSpec.Formats): what the
  -- rfc822Address format matches. ref:DEC-email-format
  | Rfc822Uncommented
  -- A Text's UTF-16 encoding, as Utf16Text: what a host whose strings are
  -- UTF-16 (Java, JavaScript, .NET) counts and indexes. ref:DEC-text-utf16
  | Utf16
  -- BLAKE3-256 in its three modes, each 32 bytes: blake3 bytes; blake3Keyed
  -- key bytes, whose key is 32 bytes (the audit of a definition requires
  -- that proved where it is called); blake3DeriveKey context material. The
  -- hash and digest masks are checked definitions over them
  -- (LawSpec.ContractRules). ref:DEC-masking
  | Blake3 | Blake3Keyed | Blake3DeriveKey deriving (Eq, Show, Generic)
-- | What a law asserts: equations, implications and conjunctions, each equation
-- with the evidence of how its sides are compared.
data Proposition = Equation Evidence Expr Expr | Implication Expr Proposition | Conjunction [Proposition]
  | Quantified Quantification Quantifier Proposition | Negation Proposition deriving (Eq, Show, Generic)
-- | A quantified input carries its refinements and bounds, so generation draws
-- only values inside the domain instead of filtering most away.
-- ref:DEC-shrink-within-domain
data Quantifier = Quantifier { quantifiedBinder :: Binder, quantifiedPredicates :: [Expr], quantifiedBounds :: [(BinaryOp,Expr)] } deriving (Eq, Show, Generic)
-- | Examples pin a law to concrete expected values, so a law that is true of a
-- wrong implementation still fails. ref:DEC-examples-pin-laws
data Example = Example { exampleName :: String, exampleBindings :: [(Id,Expr)], exampleExpectations :: [Proposition] } deriving (Eq, Show, Generic)
-- | A definition's runtime postconditions are claims the prover could not
-- establish because they involve non-linear index arithmetic; each result is
-- checked against them instead.
data Contract = Contract { contractDeclaration :: Id, contractArguments :: [Binder], contractResult :: Binder, contractPreconditions :: [Expr], contractPostconditions :: [Expr], contractRuntimePostconditions :: [Expr] } deriving (Eq, Show, Generic)
-- | A law or contract as the tests need it, with the description, rationale,
-- references and expansion trace emitted into each test's header, so a failing
-- test explains itself.
data Property = MkProperty
  { propertyId :: Id, propertyName :: String, propertyLocation :: Location
  , propertyInputs :: [Quantifier], propertyBody :: Proposition
  , propertyExamples :: [Example], propertyGeneration :: Generation
  , propertyDescription :: String, propertyRationale :: String
  , propertyReferences :: [DocumentaryReference DocumentaryTarget], propertyTrace :: [String]
  -- The handler the law runs under for each ability it uses.
  , propertyHandlers :: [(AbilityRef, HandlerRef)]
  -- The resources the law takes, in order: each case acquires them first
  -- and releases them, last first, after it, even when it fails.
  , propertyResources :: [Resource]
  -- How the law's tests run: the harness plane, which never changes what
  -- the law means (LawSpec.Harness).
  , propertyHarness :: LawHarness
  , propertyInputDomain :: InputDomain
  , propertyMetadata :: LawMetadata
  -- Universally scoped formal values of an uninstantiated law template.
  -- Each admissible parameter tuple has its own input-domain obligation;
  -- these are not extra sampled inputs or zero-argument adapters.
  , propertyParameters :: [Quantifier]
  } deriving (Eq, Show, Generic)

pattern Property :: Id -> String -> Location -> [Quantifier] -> Proposition
  -> [Example] -> Generation -> String -> String
  -> [DocumentaryReference DocumentaryTarget] -> [String]
  -> [(AbilityRef,HandlerRef)] -> [Resource] -> LawHarness -> InputDomain -> LawMetadata -> Property
pattern Property identity name location inputs body examples generation description rationale references trace handlers resources harness domain metadata
  <- MkProperty identity name location inputs body examples generation description rationale references trace handlers resources harness domain metadata _
  where Property identity name location inputs body examples generation description rationale references trace handlers resources harness domain metadata =
          MkProperty identity name location inputs body examples generation description rationale references trace handlers resources harness domain metadata []
{-# COMPLETE Property #-}

-- A law's harness. Every expression is over the law's inputs (or a
-- strategy's bound values) and calls checked definitions only.
data LawHarness = LawHarness
  { harnessUnit :: Maybe String
  , harnessTags :: [String]
  -- A skipped law runs no tests; it stays an obligation, reported skipped.
  , harnessSkip :: Maybe String
  -- An acknowledged discrepancy must reproduce; a passing run requires review.
  , harnessKnownDiscrepancy :: Maybe String
  , harnessTimeout :: Maybe Integer        -- milliseconds, per test
  , harnessRepeat :: Integer               -- runs of each test
  , harnessRetries :: Integer              -- reruns of a failing test (flaky)
  , harnessCover :: [Cover]
  , harnessClassify :: [(Expr, String)]
  , harnessLabels :: [Expr]
  , harnessTarget :: Maybe Expr            -- maximized by targeted search
  -- The strategy each input is drawn with, instead of the default.
  , harnessDraws :: [(Id, String, Draw)]
  , harnessGroup :: Maybe String
  , harnessWitnesses :: [WitnessChoice]
  -- Scoped strategies select search candidates, separately from the root
  -- input draws composed by each target's property framework.
  , harnessSearches :: [(Id, [String], String, Draw)]
  } deriving (Eq, Show, Generic)

data WitnessChoice = WitnessChoice
  { witnessTarget :: Id, witnessLexicalPath :: [String], witnessValue :: Expr }
  deriving (Eq, Show, Generic)

-- cover p% "label" when e: at least p% of generated cases must satisfy e.
data Cover = Cover { coverPercent :: Integer, coverLabel :: String, coverWhen :: Expr }
  deriving (Eq, Show, Generic)

-- How a strategy draws a value of its type.
data Draw
  -- The refinement-directed default. A refined strategy's (strategy s ::
  -- (n :: T where p)) any aims at that refinement, as a law input's
  -- generator aims at the input's: the quantifier holds its binder and p.
  = DrawAny Type (Maybe Quantifier)
  | DrawOneOf Type [Expr]
  | DrawFrequency [(Integer, Draw)]
  | DrawSuchThat Draw Binder Expr Integer   -- keep values with p, at most n discards
  | DrawBind Binder Draw Draw               -- draw x, then the rest knowing x
  deriving (Eq, Show, Generic)

noHarness :: LawHarness
noHarness = LawHarness Nothing [] Nothing Nothing Nothing 1 0 [] [] [] Nothing [] Nothing [] []

-- A unit's harness settings that are not about one law.
data UnitHarness = UnitHarness
  { unitHarnessName :: String, harnessOrderRandom :: Bool, harnessParallel :: Bool
  -- share R per group | unit | run, for resources that declare reset.
  , harnessShares :: [(String, String)]
  -- benchmark `name` is e end: measured, never asserted.
  , harnessBenchmarks :: [(String, Expr)]
  } deriving (Eq, Show, Generic)
-- A resource a law takes: acquire gives its value, bound to the binder for
-- the case; release, which refers to the binder, frees it, and reset (if
-- declared), which also refers to it, readies it for another case.
-- resourceShared is set by the harness (share R per group | unit | run): the
-- key of the scope whose cases share one value. Its first use acquires it,
-- every later use resets it first, and it is released when the test process
-- ends. Only a resource with reset may be shared.
data Resource = Resource
  { resourceBinder :: Binder, resourceAcquire :: Expr, resourceRelease :: Expr
  , resourceReset :: Maybe Expr, resourceShared :: Maybe String
  -- Cases may use a shared one at the same time (resource T is concurrent):
  -- it is reset only when no case holds it.
  , resourceConcurrent :: Bool
  -- A compiler-generated runtime key carries validated scope provenance.
  -- Without provenance, an explicit key remains a semantic literal.
  , resourceSharedScope :: Maybe ResourceSharingScope }
  deriving (Eq, Show, Generic)

-- | Scope is meaning; the generated key's law/unit spellings are display.
data ResourceSharingScope = ResourcePerLaw | ResourcePerUnit | ResourcePerRun | ResourceGroup String
  deriving (Eq, Show, Generic)
-- | unitMachines are the unit's stateful models, which each target's model
-- runtime runs against its adapters.
data Unit = MkUnit { unitId :: Id, unitDeclarations :: [Declaration], unitContracts :: [Contract], unitProperties :: [Property], unitDefinitions :: [Definition], unitMachines :: [Machine Id]
  -- The unit's protocols, from which each target generates typed channel ends.
  , unitSessions :: [Session]
  -- The unit's supervisors, which each target generates beside its actors.
  , unitSupervisors :: [Supervisor]
  -- The unit's mailboxes (mailbox jobs of Job): typed queues with many
  -- senders and one receiver, generated on each target.
  , unitMailboxes :: [Mailbox]
  -- The unit's abilities, and its spec handlers for them.
  , unitAbilities :: [Ability], unitHandlers :: [Handler]
  -- The native exceptions lawspec.edn maps to failures, for the target
  -- being emitted (set by LawSpec.CoreEmit; empty otherwise).
  , unitFailureBindings :: [FailureBinding]
  -- The unit's harness settings beyond its laws', if it has a harness.
  , unitHarnessSettings :: Maybe UnitHarness } deriving (Eq, Show, Generic)

-- failures: [{"native": [...], "failure": "<unit>::<Type>::<Constructor>"}]:
-- an adapter that fails with the type turns the native exception into that
-- constructor. A message may be carried through explicitly typed products;
-- each target uses its existing construction and boundary validation.
data FailureBinding = FailureBinding
  { failureNative :: [String], failureConstructor :: Id, failureType :: Type
  , failurePayload :: Maybe FailurePayload }
  deriving (Eq, Show, Generic)

data FailurePayload = ExceptionMessage | MessageProduct Type Id FailurePayload
  deriving (Eq, Show, Generic)

failureMessage :: FailureBinding -> Bool
failureMessage = maybe False (const True) . failurePayload

-- This is a construction plan, not an evaluator: only the exception's Text
-- and resolved single-field products can appear. Target constructors retain
-- responsibility for validating the complete value and its restrictions.
mapFailureFields :: (Type -> Id -> [a] -> a) -> a -> FailureBinding -> [a]
mapFailureFields construct message = maybe [] ((:[]) . build) . failurePayload
  where
    build ExceptionMessage = message
    build (MessageProduct ty tag payload) = construct ty tag [build payload]

-- | A mailbox is a typed queue with many senders and one receiver, generated on
-- each target from this declaration alone. ref:DEC-actors-otp-supervision
data Mailbox = Mailbox { mailboxName :: String, mailboxType :: Type } deriving (Eq, Show, Generic)
pattern Unit :: Id -> [Declaration] -> [Contract] -> [Property] -> [Definition] -> [Machine Id] -> Unit
pattern Unit identity declarations contracts properties definitions machines <- MkUnit identity declarations contracts properties definitions machines _ _ _ _ _ _ _
  where Unit identity declarations contracts properties definitions machines = MkUnit identity declarations contracts properties definitions machines [] [] [] [] [] [] Nothing
{-# COMPLETE Unit #-}

-- | A protocol: what its first end sends (True) and receives (False), in
-- order; the second end does the reverse. A step's type naming another
-- protocol (a Constructor with no arguments whose name is a session) sends
-- that protocol's first end, unused.
data Session = Session { sessionId :: Id, sessionName :: String, sessionSteps :: [(Bool, Type)] }
  deriving (Eq, Show, Generic)
-- | The whole input to the backends: the machine profile, every data
-- declaration and every unit, so an emitter needs nothing else.
-- ref:DEC-explicit-machine-profile
data Program = Program
  { programMachineBits :: Int, programDataDeclarations :: [DataDeclaration]
  , programUnits :: [Unit]
  } deriving (Eq, Show, Generic)

-- | Diagnostics and the evidence report show operators as they are written.
binaryName :: BinaryOp -> String
binaryName Add = "+"
binaryName Subtract = "-"
binaryName Multiply = "*"
binaryName Divide = "/"
binaryName Quotient = "quot"
binaryName Remainder = "rem"
binaryName Power = "pow"
binaryName Equal = "=="
binaryName NotEqual = "!="
binaryName Less = "<"
binaryName LessEqual = "<="
binaryName Greater = ">"
binaryName GreaterEqual = ">="
-- | Comparisons yield Bool whatever their operands, so typing treats them apart
-- from arithmetic.
isComparison :: BinaryOp -> Bool
isComparison op = op `elem` [Equal,NotEqual,Less,LessEqual,Greater,GreaterEqual]
-- | One traversal that knows every node, so analyses do not each repeat the
-- list and miss a constructor added later.
children :: Expr -> [Expr]
children Expr{expressionNode=node} = case node of
  Match value cases -> value : map caseBody cases
  AllElements value _ predicate -> [value,predicate]
  MapElements value _ body -> [value,body]
  FilterElements value _ predicate -> [value,predicate]
  FoldElements _ value initial _ _ body -> [value,initial,body]
  SearchElements _ value _ predicate -> [value,predicate]
  AllPayloads value predicates -> value : map snd predicates
  Construct _ es -> es
  ExternalCall _ es -> es
  Binary _ _ a b -> [a,b]
  Unary _ a -> [a]
  ShortCircuit _ a b -> [a,b]
  If c a b -> [c,a,b]
  Convert _ _ a -> [a]
  Helper _ es -> es
  Perform _ es -> es
  Handle _ a -> [a]
  Calls _ es -> maybe [] id es
  Let _ value body -> [value, body]
  Project _ _ value -> [value]
  Update _ _ value field -> [value, field]
  _ -> []

-- Rebuild an expression with f applied to each child, in children's order.
-- An expression with every use of one local renamed (no binder in Core
-- rebinds an id, so no capture is possible).
renameLocal :: Id -> Id -> Expr -> Expr
renameLocal from to e = case expressionNode e of
  Local i | i == from -> e { expressionNode = Local to }
  _ -> mapChildren (renameLocal from to) e

mapChildren :: (Expr -> Expr) -> Expr -> Expr
mapChildren f e = e { expressionNode = case expressionNode e of
  Construct n args -> Construct n (map f args)
  Match value cases -> Match (f value) [c { caseBody = f (caseBody c) } | c <- cases]
  AllElements value binder body -> AllElements (f value) binder (f body)
  MapElements value binder body -> MapElements (f value) binder (f body)
  FilterElements value binder body -> FilterElements (f value) binder (f body)
  FoldElements fromLeft value initial accumulator binder body -> FoldElements fromLeft (f value) (f initial) accumulator binder (f body)
  SearchElements universal value binder body -> SearchElements universal (f value) binder (f body)
  AllPayloads value predicates -> AllPayloads (f value) [(b, f x) | (b, x) <- predicates]
  ExternalCall n args -> ExternalCall n (map f args)
  Binary op evidence a b -> Binary op evidence (f a) (f b)
  Unary op a -> Unary op (f a)
  ShortCircuit op a b -> ShortCircuit op (f a) (f b)
  If c a b -> If (f c) (f a) (f b)
  Convert conversion ty a -> Convert conversion ty (f a)
  Helper name args -> Helper name (map f args)
  Perform op args -> Perform op (map f args)
  Handle handling body -> Handle handling (f body)
  Calls op args -> Calls op (map f <$> args)
  Let binder value body -> Let binder (f value) (f body)
  Project tag index value -> Project tag index (f value)
  Update tag index value field -> Update tag index (f value) (f field)
  other@(Constant _) -> other
  other@(Local _) -> other }

-- | Each b.f and b with f = v as the match it stands for: a backend (and
-- anything that expects only matches) sees Core as it was before the
-- projection nodes. Binders are named prefix::field::n, fresh in the
-- expression.
lowerFieldNodes :: [DataDeclaration] -> String -> Expr -> Expr
lowerFieldNodes declarations prefix expression = fst (go expression 0)
  where
    constructors = Map.fromList [ (constructorId c, (d, c)) | d <- declarations, c <- dataConstructors d ]
    go e n = case expressionNode e of
      Project tag index value ->
        let (value', n') = go value n
            (binders, n'') = fieldBinders tag (expressionType value') n'
        in case drop index binders of
             chosen : _ -> (e { expressionNode = Match value' [MatchCase tag binders (Expr (binderType chosen) (Local (binderId chosen)) (expressionOrigin e))] }, n'')
             [] -> (e { expressionNode = Project tag index value' }, n'')
      Update tag index value field ->
        let (field', n1) = go field n
            (value', n2) = go value n1
            (binders, n3) = fieldBinders tag (expressionType value') n2
            replacement = Binder (Id (prefix ++ "::let::field" ++ show n3 ++ "::replacement")) "replacement" (expressionType field')
            local b = Expr (binderType b) (Local (binderId b)) (expressionOrigin e)
            rebuilt = Expr (expressionType e) (Construct tag [if k == index then local replacement else local b | (k, b) <- zip [0 ..] binders]) (expressionOrigin e)
            matched = Expr (expressionType e) (Match value' [MatchCase tag binders rebuilt]) (expressionOrigin e)
        in (e { expressionNode = Let replacement field' matched }, n3 + 1)
      _ -> runCounting (traverseChildren (\c -> Counting (go c)) e) n
    fieldBinders tag subjectType n = case Map.lookup tag constructors of
      Just (d, c) ->
        let arguments = case subjectType of
              Constructor _ args -> [t | TypeArgument t <- args]
              _ -> []
            table = zip (dataParameters d) arguments
            -- Named lawspecField..., as the field syntax's matches always were,
            -- so the totality audit reads one as the field it projects.
            -- The ids are match binders' (Backend.localName), so every backend
            -- names them as it names a match's.
            binders = [ Binder (Id (prefix ++ "::match::field" ++ show (n + k) ++ "::" ++ binderName f)) ("lawspecField" ++ binderName f) (substituteType table (binderType f))
                      | (k, f) <- zip [0 ..] (constructorFields c) ]
        in (binders, n + length binders)
      Nothing -> ([], n)
    substituteType table t = case t of
      TypeVariable v -> maybe t id (lookup v table)
      Constructor name args -> Constructor name [case a of TypeArgument x -> TypeArgument (substituteType table x); other -> other | a <- args]
      Arrow a b -> Arrow (substituteType table a) (substituteType table b)

-- | Rebuild an expression with an effectful f applied to each child, in
-- children's order.
traverseChildren :: Applicative f => (Expr -> f Expr) -> Expr -> f Expr
traverseChildren f e = (\node -> e { expressionNode = node }) <$> case expressionNode e of
  Construct n args -> Construct n <$> traverse f args
  Match value cases -> Match <$> f value <*> traverse (\c -> (\b -> c { caseBody = b }) <$> f (caseBody c)) cases
  AllElements value binder body -> AllElements <$> f value <*> pure binder <*> f body
  MapElements value binder body -> MapElements <$> f value <*> pure binder <*> f body
  FilterElements value binder body -> FilterElements <$> f value <*> pure binder <*> f body
  FoldElements fromLeft value initial accumulator binder body -> FoldElements fromLeft <$> f value <*> f initial <*> pure accumulator <*> pure binder <*> f body
  SearchElements universal value binder body -> SearchElements universal <$> f value <*> pure binder <*> f body
  AllPayloads value predicates -> AllPayloads <$> f value <*> traverse (\(b, x) -> (,) b <$> f x) predicates
  ExternalCall n args -> ExternalCall n <$> traverse f args
  Binary op evidence a b -> Binary op evidence <$> f a <*> f b
  Unary op a -> Unary op <$> f a
  ShortCircuit op a b -> ShortCircuit op <$> f a <*> f b
  If c a b -> If <$> f c <*> f a <*> f b
  Convert conversion ty a -> Convert conversion ty <$> f a
  Helper name args -> Helper name <$> traverse f args
  Perform op args -> Perform op <$> traverse f args
  Handle handling body -> Handle handling <$> f body
  Calls op args -> Calls op <$> traverse (traverse f) args
  Let binder value body -> Let binder <$> f value <*> f body
  Project tag index value -> Project tag index <$> f value
  Update tag index value field -> Update tag index <$> f value <*> f field
  other@(Constant _) -> pure other
  other@(Local _) -> pure other

-- | A counter threaded through a traversal.
newtype Counting a = Counting { runCounting :: Int -> (a, Int) }

instance Functor Counting where
  fmap f (Counting g) = Counting (\n -> let (a, n') = g n in (f a, n'))

instance Applicative Counting where
  pure a = Counting (\n -> (a, n))
  Counting f <*> Counting g = Counting (\n -> let (h, n1) = f n; (a, n2) = g n1 in (h a, n2))

-- The operations an expression performs or counts.
performed :: Expr -> [Operation]
performed e = case expressionNode e of
  Perform op args -> op : concatMap performed args
  Calls op args -> op : concatMap performed (maybe [] id args)
  _ -> concatMap performed (children e)

-- | A predicate can be checked on its own only when it depends on nothing but
-- its own inputs.
freeBinders :: Expr -> [Id]
freeBinders e = case expressionNode e of
  AllElements value binder predicate -> freeBinders value ++
    filter (/= binderId binder) (freeBinders predicate)
  MapElements value binder body -> freeBinders value ++
    filter (/= binderId binder) (freeBinders body)
  FilterElements value binder predicate -> freeBinders value ++
    filter (/= binderId binder) (freeBinders predicate)
  FoldElements _ value initial accumulator binder body -> freeBinders value ++ freeBinders initial ++
    filter (`notElem` [binderId accumulator,binderId binder]) (freeBinders body)
  SearchElements _ value binder predicate -> freeBinders value ++
    filter (/= binderId binder) (freeBinders predicate)
  AllPayloads value predicates -> freeBinders value ++ concat
    [filter (/= binderId binder) (freeBinders predicate) | (binder,predicate) <- predicates]
  Local n -> [n]
  Let binder value body -> freeBinders value ++ filter (/= binderId binder) (freeBinders body)
  Match value cases -> freeBinders value ++ concat
    [[n | n <- freeBinders (caseBody branch), n `notElem` map binderId (caseBinders branch)]
      | branch <- cases]
  _ -> concatMap freeBinders (children e)
-- | An expression that calls no adapter can be evaluated by the compiler itself,
-- which is what proving and exhaustive checking need.
isPure :: Expr -> Bool
isPure e = case expressionNode e of
  ExternalCall _ _ -> False
  Perform _ _ -> False
  Calls _ _ -> False
  Helper b _ | b `elem` [Recorded, AcquireResource, ReleaseResource, FreePort] -> False
  _ -> all isPure (children e)

-- | Runtimes expose each builtin under one name on every target.
builtinName :: Builtin -> String
builtinName Length = "length"
builtinName IsPresent = "isPresent"
builtinName PresentValue = "presentValue"
builtinName RealPart = "real"
builtinName ImaginaryPart = "imag"
builtinName IsNaN = "isNaN"
builtinName IsInfinite = "isInfinite"
builtinName IsFinite = "isFinite"
builtinName IsNegativeZero = "isNegativeZero"
builtinName RoundHalfEven = "round"
builtinName Checked = "checked"
builtinName Compare = "compare"
builtinName Select = "select"
builtinName Unreachable = "unreachable"
builtinName IncompleteSearch = "incompleteSearch"
builtinName Concurrently = "concurrently"
builtinName StartsWith = "startsWith"
builtinName EndsWith = "endsWith"
builtinName TextContains = "textContains"
builtinName RegexMatches = "regexMatches"
builtinName Recorded = "recorded"
builtinName AcquireResource = "acquireResource"
builtinName ReleaseResource = "releaseResource"
builtinName FreePort = "freePort"
builtinName Append = "append"
builtinName Slice = "slice"
builtinName At = "at"
builtinName Range = "range"
builtinName Octets = "octets"
builtinName BytesOf = "bytesOf"
builtinName Utf8 = "utf8"
builtinName Utf16 = "utf16"
builtinName TextOf = "textOf"
builtinName Join = "join"
builtinName Split = "split"
builtinName Trim = "trim"
builtinName IsUnicodeWhitespace = "isUnicodeWhitespace"
builtinName TrimAsciiControl = "trimAsciiControl"
builtinName Rfc822Uncommented = "rfc822Uncommented"
builtinName Blake3 = "blake3"
builtinName Blake3Keyed = "blake3Keyed"
builtinName Blake3DeriveKey = "blake3DeriveKey"
builtinName Words = "words"
builtinName Lines = "lines"

-- | Example bindings are closed data, never computations or adapter invocations.
isConcrete :: Expr -> Bool
isConcrete = dataOnly Set.empty
  where
    dataOnly scope Expr{expressionNode=node} = case node of
      Constant _ -> True
      Construct _ fields -> all (dataOnly scope) fields
      -- Record literals preserve author order with lexical lets. Closed
      -- bindings of data to data are still literals; arithmetic, calls and
      -- references outside this expression remain excluded.
      Let binder value body -> dataOnly scope value && dataOnly (Set.insert (binderId binder) scope) body
      Local identity -> identity `Set.member` scope
      -- Compiler-generated structural views only destructure closed data and
      -- rebuild data. Calls, arithmetic and free locals remain excluded.
      Match value [branch] -> dataOnly scope value &&
        dataOnly (Set.union scope (Set.fromList (map binderId (caseBinders branch)))) (caseBody branch)
      _ -> False

-- | Root expressions, without repeated descendants, for backend capability and
-- dependency checks. Include fixtures and generator bounds as well as laws.
propositionExpressions :: Proposition -> [Expr]
propositionExpressions (Equation _ a b) = [a,b]
propositionExpressions (Implication guard body) = guard : propositionExpressions body
propositionExpressions (Conjunction bodies) = concatMap propositionExpressions bodies
propositionExpressions (Quantified _ q body) = quantifiedPredicates q ++ map snd (quantifiedBounds q) ++ propositionExpressions body
propositionExpressions (Negation body) = propositionExpressions body

mapPropositionExpressions :: (Expr -> Expr) -> Proposition -> Proposition
mapPropositionExpressions f proposition = case proposition of
  Equation ev a b -> Equation ev (f a) (f b)
  Implication guard body -> Implication (f guard) (go body)
  Conjunction bodies -> Conjunction (map go bodies)
  Negation body -> Negation (go body)
  Quantified kind q body -> Quantified kind (q { quantifiedPredicates = map f (quantifiedPredicates q)
    , quantifiedBounds = [(op,f value) | (op,value) <- quantifiedBounds q] }) (go body)
  where go = mapPropositionExpressions f

hasLogicalQuantifier :: Proposition -> Bool
hasLogicalQuantifier (Quantified _ _ _) = True
hasLogicalQuantifier (Negation body) = hasLogicalQuantifier body
hasLogicalQuantifier (Implication _ body) = hasLogicalQuantifier body
hasLogicalQuantifier (Conjunction bodies) = any hasLogicalQuantifier bodies
hasLogicalQuantifier _ = False

-- | Dependency analysis needs every expression a law mentions, its inputs'
-- refinements and its examples included. ref:DEC-incremental-compilation
propertyExpressions :: Property -> [Expr]
propertyExpressions property =
  propositionExpressions (propertyBody property) ++
  map witnessValue (harnessWitnesses (propertyHarness property)) ++
  concatMap (drawExpressions . third) (harnessDraws (propertyHarness property)) ++
  concatMap (drawExpressions . fourth) (harnessSearches (propertyHarness property)) ++
  concat [[resourceAcquire r, resourceRelease r] ++ maybe [] pure (resourceReset r) | r <- propertyResources property] ++
  concat [quantifiedPredicates q ++ map snd (quantifiedBounds q) | q <- propertyParameters property ++ propertyInputs property] ++
  concat [map snd (exampleBindings example) ++ concatMap propositionExpressions (exampleExpectations example)
    | example <- propertyExamples property]
  where
    third (_,_,value) = value
    fourth (_,_,_,value) = value

drawExpressions :: Draw -> [Expr]
drawExpressions draw = case draw of
  DrawAny _ aim -> maybe [] (\q -> quantifiedPredicates q ++ map snd (quantifiedBounds q)) aim
  DrawOneOf _ values -> values
  DrawFrequency alternatives -> concatMap (drawExpressions . snd) alternatives
  DrawSuchThat inner _ predicate _ -> predicate : drawExpressions inner
  DrawBind _ from body -> drawExpressions from ++ drawExpressions body

-- | As propertyExpressions, for a contract's conditions.
contractExpressions :: Contract -> [Expr]
contractExpressions contract = contractPreconditions contract ++ contractPostconditions contract

-- | An all group whose steps run at the same time: match concurrently (C a b
-- ...) with | C x y ... -> body. Backends evaluate the fields side by side,
-- bind them in declaration order, then evaluate the body.
concurrentGroup :: Expr -> Maybe ([Expr], [Binder], Expr)
concurrentGroup Expr{expressionNode = Match Expr{expressionNode = Helper Concurrently [Expr{expressionNode = Construct tag fields}]} [MatchCase tag' binders body]}
  | tag == tag', length binders == length fields = Just (fields, binders, body)
concurrentGroup _ = Nothing

-- | A program whose definitions' field nodes are the matches they stand for:
-- what the testing plan and every backend see (LawSpec.Testing).
lowerProgramFields :: Program -> Program
lowerProgramFields program = program { programUnits = map unit (programUnits program) }
  where
    declarations = programDataDeclarations program
    unit u = u { unitDefinitions = [ d { definitionBody = lowerFieldNodes declarations (idText (declarationId (definitionDeclaration d))) (definitionBody d) }
                                   | d <- unitDefinitions u ] }

