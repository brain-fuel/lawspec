-- | Versioned wire views. Field names and discriminators are selected explicitly;
-- no internal AST or IR datatype is serialized with genericToJSON.
module LawSpec.Public (programView, typeView, expressionView, valueView, obligationView) where
import qualified LawSpec.Unification as U
import Data.Aeson
import Data.Aeson.Types (Pair)
import Data.List (intercalate, intersperse)
import qualified Data.Text as T
import qualified Data.Text.Lazy as TL
import qualified Data.Text.Lazy.Builder as B
import LawSpec.IndexTerm (indexGuardText)
import qualified LawSpec.Core as C
import qualified Data.Map.Strict as M
import qualified LawSpec.Core.Eval as Eval
import qualified LawSpec.Core.Types as Types
import qualified LawSpec.Core.Value as Values
import LawSpec.Core.Positional (positionalItems)
import qualified LawSpec.Core.RecordViewFunctions as RecordViews
import LawSpec.Core.Evidence (Obligation(..), statusName)
import qualified LawSpec.Model as S
import LawSpec.Common
import LawSpec.Scalar (prettyScalar)
import LawSpec.Backend (declarationName, prettyType)
import LawSpec.Collections (collectionsUnit,canonicalCollectionValues,collectionOperations,canonicalCollectionOperation)
import LawSpec.CaseFoldNames (caseFoldUnit,caseFoldOperation)
import LawSpec.Discharge (budgeted)
import qualified LawSpec.Typed.Plan as Typed
import LawSpec.Core.Quantification (SampledQuantifier(..), sampledQuantifiers)
import LawSpec.Core.QuantifierDomain (finiteQuantifierCandidates)
import LawSpec.Testing (finiteValuesWithRegistry)

type Names = [(C.Id,String)]

-- Shared typed evidence presentation for compiler and authoring consumers.
-- Its status remains the existing runtime/assumption/proof classification.
obligationView :: Names -> Obligation -> Value
obligationView names = object . obligationFields names

obligationFields :: Names -> Obligation -> [Pair]
obligationFields names o =
  [ "owner" .= C.idText (obligationUnit o), "declaration" .= C.idText (obligationDeclaration o)
  , "stage" .= obligationStage o, "status" .= statusName (obligationStatus o)
  , "reason" .= obligationReason o, "claim" .= fmap (expressionView names) (obligationClaim o) ]

-- | The compiler API exposes types as JSON in one stable shape.
typeView :: C.Type -> Value
typeView (C.Constructor name args) = object ["kind" .= str "constructor", "name" .= name, "arguments" .= map argument args] where
  argument (C.TypeArgument t) = object ["kind" .= str "type", "type" .= typeView t]
  argument (C.IndexArgument (C.Natural n)) = object ["kind" .= str "natural", "value" .= show n]
  argument (C.IndexArgument (C.IndexVariable n)) = object ["kind" .= str "indexVariable", "id" .= C.idText n]
typeView (C.TypeVariable n) = object ["kind" .= str "variable", "id" .= C.idText n]
typeView (C.Arrow a b) = object ["kind" .= str "function", "parameter" .= typeView a, "result" .= typeView b]
str :: String -> String
str = id

-- | The same lossless wire value for examples and domain witnesses. Callers
-- retain responsibility for validating its type and intrinsic restrictions.
valueView :: Values.Value -> Either String Value
valueView value = case value of
  Values.DataValue ty tag fields -> do
    payload <- mapM valueView fields
    pure (object ["kind" .= str "data","type" .= typeView ty,"constructor" .= C.idText tag,"fields" .= payload])
  _ -> toJSON <$> Values.toScalarValue value

originView :: C.Origin -> Value
originView (C.SourceSpan range) = object ["kind" .= str "source", "span" .= object ["start" .= spanStart range,"end" .= spanEnd range]]
originView (C.GeneratedFrom n) = object ["kind" .= str "generated", "declaration" .= C.idText n]
evidenceView :: C.Evidence -> Value
evidenceView evidence = case evidence of
  C.Numeric t -> object ["kind" .= str "numeric", "type" .= typeView t]
  C.Structural t -> object ["kind" .= str "structural", "type" .= typeView t]

-- | Expressions are exposed with their types and origins, so tools can point at
-- source.
expressionView :: Names -> C.Expr -> Value
expressionView names = viewIn (M.fromList (reverse names))

-- | With the names in a map, as textIn.
viewIn :: M.Map C.Id String -> C.Expr -> Value
viewIn names e = object ["type" .= typeView (C.expressionType e),"origin" .= originView (C.expressionOrigin e),"text" .= textIn names e,"node" .= node] where
  expr = viewIn names
  node = case C.expressionNode e of
    C.Constant v -> object ["kind" .= str "constant", "value" .= v]
    C.Project tag index value -> object ["kind" .= str "field", "constructor" .= C.idText tag, "index" .= index, "value" .= expr value]
    C.Update tag index value field -> object ["kind" .= str "update", "constructor" .= C.idText tag, "index" .= index, "value" .= expr value, "field" .= expr field]
    C.Construct tag args -> object ["kind" .= str "construct", "constructor" .= C.idText tag, "arguments" .= map expr args]
    C.Match value cases -> object ["kind" .= str "match", "value" .= expr value, "cases" .=
      [object ["constructor" .= C.idText (C.caseConstructor branch),
        "binders" .= map binderView (C.caseBinders branch),
        "body" .= viewIn (M.union (M.fromList [(C.binderId b, C.binderName b) | b <- C.caseBinders branch]) names) (C.caseBody branch)]
        | branch <- cases]]
    C.AllElements value binder predicate -> object
      ["kind" .= str "allElements", "value" .= expr value, "binder" .= binderView binder,
       "predicate" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) predicate]
    C.MapElements value binder predicate -> object
      ["kind" .= str "mapElements", "value" .= expr value, "binder" .= binderView binder,
       "predicate" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) predicate]
    C.FilterElements value binder predicate -> object
      ["kind" .= str "filterElements", "value" .= expr value, "binder" .= binderView binder,
       "predicate" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) predicate]
    C.FoldElements fromLeft value initial accumulator binder body -> object
      ["kind" .= str "foldElements", "direction" .= str (if fromLeft then "left" else "right"), "value" .= expr value,
       "initial" .= expr initial, "accumulator" .= binderView accumulator, "binder" .= binderView binder,
       "body" .= viewIn (M.insert (C.binderId accumulator) (C.binderName accumulator) (M.insert (C.binderId binder) (C.binderName binder) names)) body]
    C.SearchElements universal value binder predicate -> object
      ["kind" .= str "searchElements", "universal" .= universal, "value" .= expr value, "binder" .= binderView binder,
       "predicate" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) predicate]
    C.AllPayloads value predicates -> object
      ["kind" .= str "allPayloads", "value" .= expr value, "predicates" .=
       [object ["binder" .= binderView binder,
         "predicate" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) predicate]
         | (binder,predicate) <- predicates]]
    C.Local n -> object ["kind" .= str "local", "id" .= C.idText n]
    C.ExternalCall n args -> object ["kind" .= str "call", "declaration" .= C.idText n, "arguments" .= map expr args]
    C.Binary op ev a b -> object ["kind" .= str "binary", "operator" .= C.binaryName op, "evidence" .= evidenceView ev, "left" .= expr a, "right" .= expr b]
    C.Unary op a -> object ["kind" .= str "unary", "operator" .= unary op, "argument" .= expr a]
    C.ShortCircuit op a b -> object ["kind" .= str "shortCircuit", "operator" .= logical op, "left" .= expr a, "right" .= expr b]
    C.If c a b -> object ["kind" .= str "if", "condition" .= expr c, "then" .= expr a, "else" .= expr b]
    C.Convert mode _ a -> object ["kind" .= str "convert", "conversion" .= (if mode == C.Explicit then str "explicit" else "checked"), "argument" .= expr a]
    C.Helper name args -> object ["kind" .= str "helper", "name" .= ("prelude." ++ C.builtinName name), "arguments" .= map expr args]
    C.Perform op args -> object ["kind" .= str "perform", "ability" .= C.abilityKey (C.operationAbility op), "operation" .= C.operationName op, "arguments" .= map expr args]
    C.Handle (C.CatchFailure ability) body -> object ["kind" .= str "handle", "handling" .= str "catchFailure", "ability" .= C.abilityKey ability, "body" .= expr body]
    C.Handle (C.WithHandler ability h) body -> object ["kind" .= str "handle", "handling" .= str "withHandler", "ability" .= C.abilityKey ability, "handler" .= handlerText h, "body" .= expr body]
    C.Let binder value body -> object ["kind" .= str "let", "binder" .= binderView binder, "value" .= expr value,
      "body" .= viewIn (M.insert (C.binderId binder) (C.binderName binder) names) body]
    C.Calls op args -> object ["kind" .= str "calls", "ability" .= C.abilityKey (C.operationAbility op), "operation" .= C.operationName op, "arguments" .= fmap (map expr) args]
handlerText :: C.HandlerRef -> String
handlerText h = case h of
  C.ProductionHandler -> "native"
  C.SpecHandler i -> reverse (takeWhile (/= ':') (reverse (C.idText i)))
  C.RecordingHandler inner -> "recording " ++ handlerText inner
unary :: C.UnaryOp -> String
unary C.Negate = "-"
unary C.Not = "!"
logical :: C.LogicalOp -> String
logical C.And = "&&"
logical C.Or = "||"
expressionText :: Names -> C.Expr -> String
expressionText names = T.unpack . textIn (M.fromList (reverse names))

-- | With the names in a map: a match on a record of hundreds of fields binds
-- hundreds of names. Every node of a view carries the text of its whole
-- subtree, so the text is built from pieces rather than characters: a deep
-- definition (a record validator binds each of its rules in turn) renders
-- each piece once for every node above it.
-- ref:DEC-independent-refinement-obligations
textIn :: M.Map C.Id String -> C.Expr -> T.Text
textIn names e = TL.toStrict (B.toLazyText (textBuilder names e))

textBuilder :: M.Map C.Id String -> C.Expr -> B.Builder
textBuilder names e = case C.expressionNode e of
  C.Constant v -> s (prettyScalar v)
  C.Construct tag args -> spaced (s (C.idText tag) : map parenthesised args)
  C.Project _ index value -> "(" <> go value <> ")." <> s (show index)
  C.Update _ index value field -> "(" <> go value <> ") with " <> s (show index) <> " = (" <> go field <> ")"
  C.Match value cases -> "first matching case of (" <> go value <> "): " <> spaced
    ["when " <> s (C.idText (C.caseConstructor branch)) <> " " <> s (unwords (map C.binderName (C.caseBinders branch))) <>
     " then " <> textBuilder (M.union (M.fromList [(C.binderId b, C.binderName b) | b <- C.caseBinders branch]) names) (C.caseBody branch)
      | branch <- cases] <> " end case"
  C.AllElements value binder predicate -> "allElements (" <> go value <> ") (" <> s (C.binderName binder) <>
    " -> " <> under binder predicate <> ")"
  C.MapElements value binder predicate -> "mapElements (" <> go value <> ") (" <> s (C.binderName binder) <>
    " -> " <> under binder predicate <> ")"
  C.FilterElements value binder predicate -> "filterElements (" <> go value <> ") (" <> s (C.binderName binder) <>
    " -> " <> under binder predicate <> ")"
  C.FoldElements fromLeft value initial accumulator binder body -> (if fromLeft then "foldLeftElements" else "foldRightElements") <>
    " (" <> go value <> ") (" <> go initial <> ") (" <> s (C.binderName accumulator) <> " " <> s (C.binderName binder) <>
    " -> " <> textBuilder (M.insert (C.binderId accumulator) (C.binderName accumulator) (M.insert (C.binderId binder) (C.binderName binder) names)) body <> ")"
  C.SearchElements universal value binder predicate -> "searchElements " <> s (show universal) <> " (" <> go value <> ") (" <> s (C.binderName binder) <>
    " -> " <> under binder predicate <> ")"
  C.AllPayloads value predicates -> "allPayloads (" <> go value <> ") [" <> spaced
    [s (C.binderName binder) <> " -> " <> under binder predicate <> ";" | (binder,predicate) <- predicates] <> "]"
  C.Local n -> s (maybe (C.idText n) id (M.lookup n names))
  C.ExternalCall n args -> spaced (s (declarationName n) : map parenthesised args)
  C.Binary op _ a b -> "(" <> go a <> " " <> s (C.binaryName op) <> " " <> go b <> ")"
  C.Unary op a -> s (unary op) <> "(" <> go a <> ")"
  C.ShortCircuit op a b -> "(" <> go a <> " " <> s (logical op) <> " " <> go b <> ")"
  C.If c a b -> "(if " <> go c <> " then " <> go a <> " else " <> go b <> " end if)"
  C.Convert _ t a -> "(" <> go a <> " :: " <> s (prettyType t) <> ")"
  C.Helper name args -> "prelude." <> s (C.builtinName name) <> mconcat [" (" <> go v <> ")" | v <- args]
  C.Perform op args -> spaced (s (C.operationName op) : map parenthesised args)
  C.Handle (C.CatchFailure _) body -> "prelude.attempt (" <> go body <> ")"
  C.Handle (C.WithHandler _ h) body -> "handle " <> go body <> " with " <> s (handlerText h) <> " end handle"
  C.Let binder value body -> "let " <> s (C.binderName binder) <> " = " <> go value <> " in " <> under binder body <> " end let"
  C.Calls op args -> "calls of " <> s (C.operationName op) <> maybe "" (\xs -> " with (" <> mconcat (intersperse ", " (map go xs)) <> ")") args
  where
    go = textBuilder names
    s = B.fromString
    parenthesised v = "(" <> go v <> ")"
    under binder = textBuilder (M.insert (C.binderId binder) (C.binderName binder) names)
    -- (as unwords: the pieces with one space between)
    spaced = mconcat . intersperse " "

propositionView :: Names -> C.Proposition -> Value
propositionView names p = case p of
  C.Equation ev a b -> object ["kind" .= str "equal", "evidence" .= evidenceView ev, "left" .= expr a, "right" .= expr b]
  C.Implication g body -> object ["kind" .= str "implies", "guard" .= expr g, "body" .= propositionView names body]
  C.Conjunction ps -> object ["kind" .= str "all", "items" .= map (propositionView names) ps]
  C.Negation body -> object ["kind" .= str "not", "body" .= propositionView names body]
  C.Quantified kind q body ->
    let binder = C.quantifiedBinder q
        scoped = (C.binderId binder,C.binderName binder) : names
    in object ["kind" .= str (if kind == ForEvery then "forall" else "exists"),
      "binder" .= binderView binder, "predicates" .= map (expressionView scoped) (C.quantifiedPredicates q),
      "body" .= propositionView scoped body]
  where expr = expressionView names
binderView :: C.Binder -> Value
binderView b = object ["id" .= C.idText (C.binderId b), "name" .= C.binderName b, "type" .= typeView (C.binderType b)]

drawView :: Names -> C.Draw -> Value
drawView names draw = case draw of
  C.DrawAny ty aim -> object ["kind" .= str "any","type" .= typeView ty,"aim" .= fmap quantifier aim]
  C.DrawOneOf ty values -> object ["kind" .= str "one-of","type" .= typeView ty,"values" .= map expr values]
  C.DrawFrequency alternatives -> object ["kind" .= str "frequency","alternatives" .=
    [object ["weight" .= weight,"draw" .= drawView names inner] | (weight,inner) <- alternatives]]
  C.DrawSuchThat inner binder predicate limit -> object ["kind" .= str "such-that",
    "draw" .= drawView names inner,"binder" .= binderView binder,
    "predicate" .= expressionView (scoped binder) predicate,"maxDiscards" .= limit]
  C.DrawBind binder from body -> object ["kind" .= str "bind","binder" .= binderView binder,
    "from" .= drawView names from,"body" .= drawView (scoped binder) body]
  where
    expr = expressionView names
    scoped binder = (C.binderId binder,C.binderName binder) : names
    quantifier q = let binder = C.quantifiedBinder q in object
      ["id" .= C.idText (C.binderId binder),"name" .= C.binderName binder,"type" .= typeView (C.binderType binder),
       "predicates" .= map (expressionView (scoped binder)) (C.quantifiedPredicates q),
       "bounds" .= [object ["operator" .= C.binaryName op,"value" .= expressionView (scoped binder) value] |
         (op,value) <- C.quantifiedBounds q]]

-- | The versioned JSON view of a checked program, the contract between the
-- compiler and the CLI, editor and site. ref:DEC-wasm-distribution
programView :: Generation -> [S.Unit] -> [String] -> [Artifact] -> [Obligation] -> C.Program -> Value
programView settings surface expansions artifacts evidence C.Program{..} = object
  [ "schemaVersion" .= (3 :: Int), "machineBits" .= programMachineBits, "generation" .= settings
  , "diagnostics" .= ([] :: [Diagnostic]), "units" .= map unitView programUnits
  , "dataTypes" .= map dataView programDataDeclarations
  , "definitions" .= [definitionView u d | u <- programUnits, d <- C.unitDefinitions u]
  , "laws" .= [propertyView (C.idText (C.unitId u)) p | u <- programUnits,p <- C.unitProperties u]
  , "temporalLaws" .= concat
      [[temporalLawView owner "model" (S.modelLawName law) (S.modelLawModel law)
          (S.modelLawSpan law) (S.modelLawFormula law)
          ["every" .= S.modelLawEvery law, "fairness" .=
            [object ["command" .= command, "strong" .= strong] | (strong,command) <- S.modelLawFairness law]]
        | law <- S.modelLaws owner] ++
       [temporalLawView owner "history" (S.historyLawName law) (S.historySource law)
          (S.historySpan law) (S.historyFormula law) ["complete" .= S.historyComplete law]
        | law <- S.historyLaws owner] | owner <- surface]
  , "contracts" .= [object ["owner" .= C.idText (C.unitId u),"contract" .= contractView c] | u <- programUnits,c <- C.unitContracts u]
  , "refinements" .= [refinementView u r | u <- surface,r <- S.refinements u]
  , "evidence" .= map evidenceView evidence
  , "expansions" .= expansions, "files" .= artifacts
  ]
  where
    -- Temporal claims are not ordinary input/output assertions. Keep their
    -- family and scope explicit while exposing every checked law to tools.
    temporalLawView owner family name scope range formula extra = object
      (["id" .= (S.unitName owner ++ "::law::" ++ name), "owner" .= S.unitName owner,
        "name" .= name, "kind" .= (family :: String), "scope" .= scope,
        "location" .= spanStart range, "formula" .= temporalFormulaView formula,
        "description" .= ("A law over the " ++ family ++ " " ++ scope)] ++ extra)
    temporalFormulaView formula = case formula of
      S.TemporalAtom name _ -> object ["kind" .= ("atom" :: String), "name" .= name]
      S.TemporalNot body -> unary "not" body
      S.TemporalAlways body -> unary "always" body
      S.TemporalEventually body -> unary "eventually" body
      S.TemporalAnd left right -> binary "and" left right
      S.TemporalOr left right -> binary "or" left right
      S.TemporalImplies left right -> binary "implies" left right
      S.TemporalUntil left right -> binary "until" left right
      S.TemporalWhenever left right -> binary "whenever" left right
      S.TemporalNeverBefore left right -> binary "never-before" left right
      S.TemporalWithin body duration -> object
        ["kind" .= ("within" :: String), "body" .= temporalFormulaView body,
         "microseconds" .= show duration]
      S.TemporalReference parts _ -> object ["kind" .= ("reference" :: String),
        "parts" .= [either (\word -> object ["kind" .= ("word" :: String), "text" .= word])
          (\argument -> object ["kind" .= ("argument" :: String), "formula" .= temporalFormulaView argument]) part | part <- parts]]
      where
        unary name body = object ["kind" .= (name :: String), "body" .= temporalFormulaView body]
        binary name left right = object ["kind" .= (name :: String),
          "left" .= temporalFormulaView left, "right" .= temporalFormulaView right]
    definitionView u d = object
      ([ "owner" .= C.idText (C.unitId u)
      , "id" .= C.idText (C.declarationId (C.definitionDeclaration d))
      , "arguments" .= map binderView (C.definitionArguments d)
      ] ++ if omittedBody d then ["bodyOmitted" .= str "compiler-owned"] else
      [ "body" .= expressionView [(C.binderId b,C.binderName b) | b <- C.definitionArguments d] (C.definitionBody d) ])
    dataView declaration = object
      ([ "id" .= C.idText (C.dataId declaration), "name" .= C.dataName declaration
      , "parameters" .= map C.idText (C.dataParameters declaration)
      , "origin" .= originView (C.dataOrigin declaration)
      , "constructors" .= [object
          [ "id" .= C.idText (C.constructorId constructor), "name" .= C.constructorName constructor
          , "fields" .= map binderView (C.constructorFields constructor)
          , "origin" .= originView (C.constructorOrigin constructor)
          ] | constructor <- C.dataConstructors declaration]
      ] ++ ["structure" .= object
        ([ "kind" .= str "record", "digest" .= reverse (takeWhile (/= ':') (reverse (C.idText (C.dataId declaration))))
        , "descriptor" .= C.structuralDescriptor structure
        , "fields" .= [object ["name" .= label,"predicates" .=
            [expressionView [(C.binderId field,C.binderName field) | field <- C.constructorFields constructor] predicate
              | index <- indexes,Just predicate <- [M.lookup index predicates]]]
          | (label,indexes) <- C.structuralPredicates structure
          , let predicates = M.fromList (zip [0..] (C.constructorPredicates constructor))]
        ] ++ ["indexGuards" .= map indexGuardText guards | let guards=C.structuralIndexGuards structure,not (null guards)] ++
        ["positions" .= positions | Just positions <- [positionalItems [(C.binderName field,C.binderName field) | field <- C.constructorFields constructor]]])
        | Just structure <- [C.dataStructural declaration],constructor <- take 1 (C.dataConstructors declaration)])
    -- Source ownership comes from parsing the declaring unit, never from an
    -- origin filename or the spelling of a specialized generated identifier.
    sourceView owner name = object (["unit" .= owner,"name" .= name] ++
      ["canonicalName" .= ("prelude." ++ operation) | owner == collectionsUnit,
        Just operation <- [collectionName name]] ++
      ["canonicalName" .= ("prelude." ++ operation) | owner == caseFoldUnit,
        operation <- ["caseFold","textContains"],caseFoldOperation operation == Just name])
    collectionName name = case [operation | operation <- map fst collectionOperations ++ map fst canonicalCollectionValues,
      let public = case [alias | (alias,internal) <- canonicalCollectionValues,internal == name] of
            alias:_ -> alias
            _ -> name,
      Just (definition,_) <- [canonicalCollectionOperation operation],definition == public] of
        operation:_ -> Just operation
        _ -> Nothing
    handlerPlan = Typed.typedPlanPerforming Typed.scalarTypes programDataDeclarations programUnits
    unitView u = object (["id" .= C.idText (C.unitId u), "declarations" .= [object (["id" .= C.idText (C.declarationId d),"name" .= C.declarationName d,"type" .= typeView (C.declarationType d),"typeText" .= declarationTypeText u d,"origin" .= originView (C.declarationOrigin d)] ++
        ["source" .= sourceView owner name | Just (owner,name) <- [C.declarationSource d]] ++
        ["representation" .= str "structural-record-storage" | C.unitId u==RecordViews.viewUnitId,
          definition<-C.unitDefinitions u,C.definitionDeclaration definition==d,RecordViews.viewSignature definition/=Nothing] ++
        ["async" .= True | C.declarationAsync d] ++
        -- Its ability row, declared or inferred.
        ["uses" .= declarationRow d | not (null (declarationRow d))]) | d <- C.unitDeclarations u]] ++
      -- What each existing effect-like construct uses, as abilities
      -- (LawSpec.Unification).
      ["abilityRows" .= [object ["construct" .= U.rowConstruct r, "name" .= U.rowName r, "uses" .= U.rowUses r
          , "handler" .= U.rowHandler r] | r <- U.abilityRows u] | not (null (U.abilityRows u))] ++
      ["abilities" .= [object ["id" .= C.idText (C.abilityId a), "name" .= C.abilityName a
          , "operations" .= [object ["name" .= op, "type" .= typeView t] | (op, t) <- C.abilityOperations a]
          , "origin" .= originView (C.abilityOrigin a)] | a <- C.unitAbilities u] | not (null (C.unitAbilities u))] ++
      ["handlers" .= [object ["id" .= C.idText (C.handlerId h), "name" .= C.handlerName h
          , "ability" .= C.abilityKey (C.handlerAbility h)
          , "goEmbedding" .= object ["available" .= null (Typed.handlerFallbackReasons handlerPlan h)
              , "reasons" .= Typed.handlerFallbackReasons handlerPlan h
              , "runtime" .= str (if Typed.isTypedHandler handlerPlan h then "typed-native" else "checked-dynamic")]
          , "clauses" .= [object ["operation" .= op, "definition" .= C.idText d] | (op, d) <- C.handlerClauses h]
          , "state" .= fmap (typeView . fst) (C.handlerState h)
          , "origin" .= originView (C.handlerOrigin h)] | h <- C.unitHandlers u] | not (null (C.unitHandlers u))])
    -- Human tools use the checked source signature, which retains refinements,
    -- dependent indices and linear transitions erased from the runtime ABI.
    -- The structured Core type remains available to machine consumers.
    declarationTypeText owner declaration = case
      [ty | unit <- surface, S.unitName unit == C.idText (C.unitId owner),
            (name,ty) <- S.sourceSignatures unit ++ S.functions unit, name == C.declarationName declaration] of
      ty:_ -> S.prettySourceType ty
      [] -> prettyType (C.declarationType declaration)
    -- An async declaration uses Async, whose default handler is the
    -- target's native async (abilities-mapping.md).
    declarationRow d = [U.asyncAbility | C.declarationAsync d] ++ map C.abilityKey (C.declarationUses d)
    propertyView owner p =
      let names = [(C.binderId b,C.binderName b) | q <- C.propertyParameters p ++ C.propertyInputs p, let b = C.quantifiedBinder q]
          expr = expressionView names
          input q = let b = C.quantifiedBinder q in object
            ["id" .= C.idText (C.binderId b), "name" .= C.binderName b, "type" .= typeView (C.binderType b)
            ,"predicates" .= map expr (C.quantifiedPredicates q)
            ,"bounds" .= [object ["operator" .= C.binaryName op,"value" .= expr e] | (op,e) <- C.quantifiedBounds q]]
          example e = object
            ["name" .= C.exampleName e
            ,"bindings" .= [object ["id" .= C.idText n,"name" .= maybe (C.idText n) id (lookup n names),"type" .= typeView (C.expressionType v),"value" .= constant v] | (n,v) <- C.exampleBindings e]
            ,"expectations" .= map (propositionView names) (C.exampleExpectations e)]
      in object (["id" .= C.idText (C.propertyId p), "owner" .= owner,"name" .= C.propertyName p
        ,"inputs" .= map input (C.propertyInputs p), "assertion" .= propositionView names (C.propertyBody p)
        ,"examples" .= map example (C.propertyExamples p), "description" .= C.propertyDescription p
        ,"rationale" .= C.propertyRationale p, "references" .= C.propertyReferences p
        ,"location" .= C.propertyLocation p, "trace" .= C.propertyTrace p, "generation" .= C.propertyGeneration p
        ,"inputDomain" .= (case C.propertyInputDomain p of NonemptyDomain -> "nonempty" :: String; UniversalDomain -> "universal")
        ,"metadata" .= C.propertyMetadata p
        -- The handler the law runs under for each ability it uses.
        ,"handlers" .= [object ["ability" .= C.abilityKey a, "handler" .= handlerText h] | (a, h) <- C.propertyHandlers p]
        -- How its tests run: the harness plane, apart from the law itself.
        ,"harness" .= harnessView (names ++ logicalNames (C.propertyBody p)) (C.propertyHarness p)]++
        ["parameters" .= map input (C.propertyParameters p) | not (null (C.propertyParameters p))] ++
        -- Scoped quantifiers that generated tests decide by bounded sampling
        -- and can never establish (LawSpec.Core.Quantification). Advice for
        -- the author and for explain; no obligation or status reads it.
        ["sampledQuantifiers" .=
            [object ["kind" .= str (if sampledKind s == ForEvery then "forall" else "exists")
                    ,"negated" .= sampledNegated s, "binder" .= binderView (sampledBinder s)] | s <- sampled p]
          | not (null (sampled p))])
    sampled p
      | C.propertyInputDomain p /= UniversalDomain = []
      | otherwise = case Types.makeRegistry programDataDeclarations of
          Left _ -> []
          Right registry ->
            let limit = exhaustiveLimit (C.propertyGeneration p)
            in sampledQuantifiers (finiteQuantifierCandidates programMachineBits limit
                 (finiteValuesWithRegistry registry programMachineBits limit)) limit (C.propertyBody p)
    logicalNames claim = case claim of
      C.Quantified _ q body -> let b = C.quantifiedBinder q in (C.binderId b,C.binderName b) : logicalNames body
      C.Conjunction bodies -> concatMap logicalNames bodies
      C.Implication _ body -> logicalNames body
      C.Negation body -> logicalNames body
      _ -> []
    harnessView names h = object
      [ "unit" .= C.harnessUnit h, "tags" .= C.harnessTags h, "skip" .= C.harnessSkip h
      , "knownDiscrepancy" .= C.harnessKnownDiscrepancy h, "timeoutMilliseconds" .= C.harnessTimeout h
      , "repeat" .= C.harnessRepeat h, "retries" .= C.harnessRetries h
      , "cover" .= [object ["percent" .= percent, "label" .= label, "when" .= expressionView names e] | C.Cover percent label e <- C.harnessCover h]
      , "classify" .= [object ["label" .= label, "when" .= expressionView names e] | (e, label) <- C.harnessClassify h]
      , "labels" .= map (expressionView names) (C.harnessLabels h)
      , "target" .= fmap (expressionView names) (C.harnessTarget h)
      , "strategies" .= [object ["input" .= maybe (C.idText i) id (lookup i names), "strategy" .= n,
          "draw" .= drawView names draw] | (i, n, draw) <- C.harnessDraws h]
      , "witnesses" .= [object ["binder" .= C.idText (C.witnessTarget w), "path" .= C.witnessLexicalPath w,
          "expression" .= expressionView names (C.witnessValue w)] | w <- C.harnessWitnesses h]
      , "searches" .= [object ["binder" .= C.idText identity,"path" .= path,"strategy" .= strategy,
          "draw" .= drawView names draw] | (identity,path,strategy,draw) <- C.harnessSearches h]
      , "group" .= C.harnessGroup h
      -- The unit's run settings: its tests in a random order, at the same time.
      , "orderRandom" .= or [C.harnessOrderRandom s | Just s <- [unitSettingsOf h]]
      , "parallel" .= or [C.harnessParallel s | Just s <- [unitSettingsOf h]] ]
    unitSettingsOf h = case [s | u <- programUnits, Just s <- [C.unitHarnessSettings u], Just (C.unitHarnessName s) == C.harnessUnit h] of
      s : _ -> Just s
      [] -> Nothing
    evidenceView o = object (obligationFields (declarationBinders (obligationDeclaration o)) o ++
      ["executionKind" .= ("measurement" :: String)
      | obligationStage o == "law", u <- programUnits, p <- C.unitProperties u,
        C.propertyId p == obligationDeclaration o, budgeted p] ++
      -- A law's obligation comes from the law plane; how it is discharged,
      -- from the harness plane, which is reported beside it.
      [ "harness" .= harnessView (declarationBinders (obligationDeclaration o)) (C.propertyHarness p)
      | u <- programUnits, p <- C.unitProperties u, C.propertyId p == obligationDeclaration o
      , C.harnessUnit (C.propertyHarness p) /= Nothing ])
    declarationBinders declaration = concat
      [ [(C.binderId b,C.binderName b) | b <- C.contractArguments c ++ [C.contractResult c]]
      | u <- programUnits, c <- C.unitContracts u, C.contractDeclaration c == declaration ] ++ concat
      [ [(C.binderId b,C.binderName b) | b <- C.constructorFields c]
      | d <- programDataDeclarations, c <- C.dataConstructors d, C.constructorId c == declaration ] ++ concat
      [ [(C.binderId b,C.binderName b) | q <- C.propertyParameters p ++ C.propertyInputs p, let b = C.quantifiedBinder q]
      | u <- programUnits, p <- C.unitProperties u, C.propertyId p == declaration ]
    contractView c = let names = [(C.binderId b,C.binderName b) | b <- C.contractArguments c ++ [C.contractResult c]] in object
      ["id" .= C.idText (C.contractDeclaration c),"name" .= declarationName (C.contractDeclaration c)
      ,"arguments" .= map binderView (C.contractArguments c),"result" .= binderView (C.contractResult c)
      ,"preconditions" .= map (expressionView names) (C.contractPreconditions c)
      ,"postconditions" .= map (expressionView names) (C.contractPostconditions c)]
    refinementView u r = object ["owner" .= S.unitName u,"name" .= S.refinementName r
      ,"parameters" .= [object ["name" .= n,"kind" .= (if t == S.Named "Type" then str "type" else "value"),"type" .= S.prettyType t] | (n,t) <- S.refinementParameters r]
      ,"requirements" .= [object ["capability" .= n,"type" .= S.prettyType t] | S.Capability n t <- S.refinementRequirements r]
      ,"definition" .= S.prettyType (S.refinementBody r)]
    -- Closed record literals carry lexical lets to preserve source evaluation
    -- order. The validator admits only data here; retain that boundary while
    -- resolving the data bindings for the existing public value shape.
    constant expression
      | hasMatch expression = case Types.makeRegistry programDataDeclarations >>= \registry->Eval.evaluateValuePure registry programMachineBits [] expression of
          Right value -> concreteValue value
          Left message -> error ("invalid checked example binding: "++message)
      | otherwise = constantIn M.empty expression
    hasMatch expression = case C.expressionNode expression of
      C.Match _ _ -> True
      _ -> any hasMatch (C.children expression)
    concreteValue = either error id . valueView
    constantIn scope e = case C.expressionNode e of
      C.Constant v -> toJSON v
      C.Construct tag fields -> object ["kind" .= str "data", "type" .= typeView (C.expressionType e), "constructor" .= C.idText tag, "fields" .= map (constantIn scope) fields]
      C.Let binder value body -> constantIn (M.insert (C.binderId binder) (constantIn scope value) scope) body
      C.Local identity -> case M.lookup identity scope of
        Just value -> value
        Nothing -> error "core validator must reject unbound example locals"
      _ -> error "core validator must reject non-concrete example bindings"

-- | The case-fold provider's bodies are the Unicode table, about 17 MB of
-- view for any program that folds case. The view keeps each definition's
-- identity and arguments and says the body was left out. A user's own bodies,
-- and every other compiler-owned one, are always shown.
omittedBody :: C.Definition -> Bool
omittedBody d = case C.declarationOrigin (C.definitionDeclaration d) of
  C.SourceSpan range -> file (spanStart range) == "<" ++ caseFoldUnit ++ ">"
  C.GeneratedFrom _ -> False
