-- | Code layout is independent of syntax, inference and target runtimes.
-- Emitters supply tokens and legal break points; the renderer never reparses
-- code or rewrites whitespace inside tokens (including string literals).
-- Rendering is pure; internal persistence observes sharing only to avoid work.
module LawSpec.Code.Doc
  ( Doc, Layout(..), text, utf8Text, utf8Length, displayWidth, hardline, softline, softbreak
  , nest, group, multiline, prefixChoice, layoutChoice, hang, firstLineWidth, whenBroken, joinWith, flow, commaSep, delimit, delimitTrailing, block, render, selectLayout, lineComment, lineCommentUnits, mapText
  , parens, unparen, bestFit, operation, argument, prefixed, lambdaBody, statementValue, flatReserve
  , Style(..), Braces(..), Measure(..), ImportOrder(..), styleFor, styleLayout, styleBlock, styleDelimit, styleImports, blankLines, topLevel
  , fitsIndented, fitsIndentedTwice, Preference(..), prefer, narrow, fullWidth
  ) where

import Data.List (intersperse, sort)
import Data.Binary (Binary(..))
import qualified Data.Binary.Get as BG
import qualified Data.Binary.Put as BP
import GHC.Generics (Generic)
import Data.Char (ord)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as M
import qualified Control.Monad.State.Strict as ST
import Control.Monad (replicateM, when)
import Control.Exception (evaluate)
import System.IO.Unsafe (unsafePerformIO)
import System.Mem.StableName (StableName, makeStableName, hashStableName)
import LawSpec.DisplayWidthData (displayWidthRanges)

-- | Generated code is laid out by the compiler itself, never by an external
-- formatter, so output is identical on every machine and in the WASM build.
-- ref:DEC-readable-output-default
data Doc
  = Empty
  | Text String
  | Utf8Text String
  | Append Doc Doc
  | Break (Maybe String)
  | Nest Int Doc
  | Group Doc
  | PrefixChoice String Doc Doc
  | LayoutChoice Doc Doc
  | Multiline Doc
  | Flow [Doc]
  | FlowTail [Doc]
  | FirstLineWidth Int Doc
  | Hang Int Doc Doc
  | WhenBroken Doc
  | Parens Doc
  | BestFit [Doc]
  | Operation [Doc] [String]
  | Prefixed String Doc
  | ParenthesiseIfFits Doc
  | Omittable [Doc] String Doc
  | FlatReserve Int
  | FitsIndented Int Int Doc Doc
  | Prefer Preference Doc Doc Doc Doc
  | Narrow Int Doc
  -- The page's whole width again, inside a narrowed document.
  | FullWidth Doc
  | FitsIndentedTwice Int Doc Doc
  | StopHere
  deriving (Eq, Show, Generic)

-- Persistence must preserve sharing between layout alternatives. Generic tree
-- encoding expands the same subtree at every use, and hydration then retains
-- every copy. The cache instead stores exact structural nodes in postorder.
-- First-encounter numbering is independent of addresses and runtime sharing.
-- Stable names only avoid walking a physically shared subtree a second time;
-- the structural map decides equality, so hash collisions cannot merge nodes.
-- This internal cache format changes neither proof nor content identities.
instance Binary Doc where
  put document = do
    let (nodes, root) = documentGraph document
    BP.putWord32be 0x4c534447 -- LSDG
    BP.putWord8 1
    putCount nodes
    mapM_ putDocNode nodes
    BP.putWord32be (fromIntegral root)
  get = do
    marker <- BG.getWord32be
    version <- BG.getWord8
    when (marker /= 0x4c534447 || version /= 1) (fail "unsupported document cache encoding")
    count <- getCount 13
    when (count == 0) (fail "empty document cache graph")
    let readNodes index table
          | index == count = pure table
          | otherwise = do
              node@(DocNode _ _ _ refs) <- getDocNode
              children <- mapM (\ref -> case IM.lookup ref table of
                Just child -> pure child
                Nothing -> fail "document cache has a forward, cyclic or missing reference") refs
              document <- either fail pure (restoreDocNode node children)
              readNodes (index + 1) (IM.insert index document table)
    table <- readNodes 0 IM.empty
    root <- getReference
    maybe (fail "document cache root is missing") pure (IM.lookup root table)

-- Exact, shallow keys: a constructor, its payload, and earlier child indices.
-- No rendered source or probabilistic digest participates in interning.
data DocNode = DocNode !Int [String] [Int] [Int] deriving (Eq, Ord)
data DocGraph = DocGraph
  { graphNodes :: [DocNode], graphNext :: !Int, graphStructural :: M.Map DocNode Int
  , graphPhysical :: IM.IntMap [(StableName Doc, Int)] }

documentGraph :: Doc -> ([DocNode], Int)
documentGraph document = unsafePerformIO $ do
  (root, graph) <- ST.runStateT (intern document) (DocGraph [] 0 M.empty IM.empty)
  pure (reverse (graphNodes graph), root)
  where
    intern :: Doc -> ST.StateT DocGraph IO Int
    intern original = do
      value <- ST.liftIO (evaluate original)
      stable <- ST.liftIO (makeStableName value)
      previous <- ST.gets (lookup stable . IM.findWithDefault [] (hashStableName stable) . graphPhysical)
      case previous of
        Just index -> pure index
        Nothing -> do
          node <- case value of
            Empty -> pure (DocNode 0 [] [] [])
            Text s -> pure (DocNode 1 [s] [] [])
            Utf8Text s -> pure (DocNode 2 [s] [] [])
            Append a b -> DocNode 3 [] [] <$> mapM intern [a,b]
            Break s -> pure (DocNode 4 (maybe [] pure s) [] [])
            Nest n a -> DocNode 5 [] [n] <$> mapM intern [a]
            Group a -> DocNode 6 [] [] <$> mapM intern [a]
            PrefixChoice s a b -> DocNode 7 [s] [] <$> mapM intern [a,b]
            LayoutChoice a b -> DocNode 8 [] [] <$> mapM intern [a,b]
            Multiline a -> DocNode 9 [] [] <$> mapM intern [a]
            Flow xs -> DocNode 10 [] [] <$> mapM intern xs
            FlowTail xs -> DocNode 11 [] [] <$> mapM intern xs
            FirstLineWidth n a -> DocNode 12 [] [n] <$> mapM intern [a]
            Hang n a b -> DocNode 13 [] [n] <$> mapM intern [a,b]
            WhenBroken a -> DocNode 14 [] [] <$> mapM intern [a]
            Parens a -> DocNode 15 [] [] <$> mapM intern [a]
            BestFit xs -> DocNode 16 [] [] <$> mapM intern xs
            Operation xs ops -> DocNode 17 ops [] <$> mapM intern xs
            Prefixed s a -> DocNode 18 [s] [] <$> mapM intern [a]
            ParenthesiseIfFits a -> DocNode 19 [] [] <$> mapM intern [a]
            Omittable xs s a -> DocNode 20 [s] [] <$> mapM intern (xs ++ [a])
            FlatReserve n -> pure (DocNode 21 [] [n] [])
            FitsIndented n m a b -> DocNode 22 [] [n,m] <$> mapM intern [a,b]
            Prefer p a b c d -> DocNode 23 [] (preferenceNumbers p) <$> mapM intern [a,b,c,d]
            Narrow n a -> DocNode 24 [] [n] <$> mapM intern [a]
            FullWidth a -> DocNode 25 [] [] <$> mapM intern [a]
            FitsIndentedTwice n a b -> DocNode 26 [] [n] <$> mapM intern [a,b]
            StopHere -> pure (DocNode 27 [] [] [])
          known <- ST.gets (M.lookup node . graphStructural)
          index <- case known of
            Just old -> pure old
            Nothing -> do
              next <- ST.gets graphNext
              ST.modify' (\s -> s { graphNodes = node : graphNodes s, graphNext = next + 1
                                  , graphStructural = M.insert node next (graphStructural s) })
              pure next
          ST.modify' (\s -> s { graphPhysical = IM.insertWith (++) (hashStableName stable) [(stable,index)] (graphPhysical s) })
          pure index
{-# NOINLINE documentGraph #-}

preferenceNumbers :: Preference -> [Int]
preferenceNumbers preference = case preference of
  NextLineValue chain tried -> [0, if chain then 1 else 0, tried]
  ArmBody extended -> [1, if extended then 1 else 0]
  ChainLast Nothing -> [2,0]
  ChainLast (Just n) -> [2,1,n]

restoreDocNode :: DocNode -> [Doc] -> Either String Doc
restoreDocNode (DocNode tag strings numbers _) children = case (tag,strings,numbers,children) of
  (0,[],[],[]) -> pure Empty
  (1,[s],[],[]) -> pure (Text s)
  (2,[s],[],[]) -> pure (Utf8Text s)
  (3,[],[],[a,b]) -> pure (Append a b)
  (4,[],[],[]) -> pure (Break Nothing)
  (4,[s],[],[]) -> pure (Break (Just s))
  (5,[],[n],[a]) -> pure (Nest n a)
  (6,[],[],[a]) -> pure (Group a)
  (7,[s],[],[a,b]) -> pure (PrefixChoice s a b)
  (8,[],[],[a,b]) -> pure (LayoutChoice a b)
  (9,[],[],[a]) -> pure (Multiline a)
  (10,[],[],xs) -> pure (Flow xs)
  (11,[],[],xs) -> pure (FlowTail xs)
  (12,[],[n],[a]) -> pure (FirstLineWidth n a)
  (13,[],[n],[a,b]) -> pure (Hang n a b)
  (14,[],[],[a]) -> pure (WhenBroken a)
  (15,[],[],[a]) -> pure (Parens a)
  (16,[],[],xs) -> pure (BestFit xs)
  (17,ops,[],xs) -> pure (Operation xs ops)
  (18,[s],[],[a]) -> pure (Prefixed s a)
  (19,[],[],[a]) -> pure (ParenthesiseIfFits a)
  (20,[s],[],xs) | a:rest <- reverse xs -> pure (Omittable (reverse rest) s a)
  (21,[],[n],[]) -> pure (FlatReserve n)
  (22,[],[n,m],[a,b]) -> pure (FitsIndented n m a b)
  (23,[],[0,chain,tried],[a,b,c,d]) | chain `elem` [0,1] -> pure (Prefer (NextLineValue (chain == 1) tried) a b c d)
  (23,[],[1,extended],[a,b,c,d]) | extended `elem` [0,1] -> pure (Prefer (ArmBody (extended == 1)) a b c d)
  (23,[],[2,0],[a,b,c,d]) -> pure (Prefer (ChainLast Nothing) a b c d)
  (23,[],[2,1,n],[a,b,c,d]) -> pure (Prefer (ChainLast (Just n)) a b c d)
  (24,[],[n],[a]) -> pure (Narrow n a)
  (25,[],[],[a]) -> pure (FullWidth a)
  (26,[],[n],[a,b]) -> pure (FitsIndentedTwice n a b)
  (27,[],[],[]) -> pure StopHere
  _ -> Left "invalid document cache node"

-- Every count is checked against remaining bytes before allocating a list.
-- Explicit fixed-width fields keep the cache deterministic on native/WASM.
putCount :: [a] -> BP.Put
putCount = BP.putWord32be . fromIntegral . length

getCount :: Integer -> BG.Get Int
getCount minimumBytes = do
  count <- BG.getWord32be
  available <- BG.remaining
  when (toInteger count > toInteger (maxBound :: Int) || toInteger count * minimumBytes > toInteger available)
    (fail "document cache length exceeds its input")
  pure (fromIntegral count)

getReference :: BG.Get Int
getReference = do
  value <- BG.getWord32be
  when (toInteger value > toInteger (maxBound :: Int)) (fail "document cache reference exceeds this machine")
  pure (fromIntegral value)

putDocNode :: DocNode -> BP.Put
putDocNode (DocNode tag strings numbers refs) = do
  BP.putWord8 (fromIntegral tag)
  putCount strings
  mapM_ (\s -> putCount s >> mapM_ (BP.putWord32be . fromIntegral . ord) s) strings
  putCount numbers
  mapM_ (BP.putInt64be . fromIntegral) numbers
  putCount refs
  mapM_ (BP.putWord32be . fromIntegral) refs

getDocNode :: BG.Get DocNode
getDocNode = do
  tag <- BG.getWord8
  when (tag > 27) (fail "unknown document cache node")
  stringCount <- getCount 4
  strings <- replicateM stringCount $ do
    count <- getCount 4
    replicateM count $ do
      point <- BG.getWord32be
      when (point > 0x10ffff) (fail "invalid document cache character")
      pure (toEnum (fromIntegral point))
  numberCount <- getCount 8
  numbers <- replicateM numberCount $ do
    value <- BG.getInt64be
    when (toInteger value < toInteger (minBound :: Int) || toInteger value > toInteger (maxBound :: Int))
      (fail "document cache number exceeds this machine")
    pure (fromIntegral value)
  refCount <- getCount 4
  refs <- replicateM refCount getReference
  pure (DocNode (fromIntegral tag) strings numbers refs)

-- | How rustfmt chooses between a right-hand side on the same line and on
-- the next: for a let's value, and for a match arm's body (which stays on
-- the arm's line when it can be extended there).
data Preference = NextLineValue Bool Int | ArmBody Bool | ChainLast (Maybe Int) deriving (Eq, Show, Generic)

instance Binary Preference

-- | Compact removes optional layout only. Mandatory newlines and nesting remain
-- meaningful for Python, Haskell, Go, line comments, and preprocessor directives.
-- PrettyDisplay measures width in display columns, as ruff and rustfmt do:
-- an East Asian wide character takes two, a combining mark none.
-- PrettyPoints fits groups as PrettyDisplay does but counts UTF-16 code
-- units, as JVM formatters (ktfmt, scalafmt) measure a line.
data Layout = Pretty Int | PrettyTabs Int | PrettyDisplay Int | PrettyPoints Int | Compact | CompactTabs deriving (Eq, Show)

-- | Keep target-required indentation when explicitly flattening optional breaks.
selectLayout :: Bool -> Layout -> Layout
selectLayout False layout = layout
selectLayout True (PrettyTabs _) = CompactTabs
selectLayout True CompactTabs = CompactTabs
selectLayout True _ = Compact

-- | Brace placement: K&R keeps the opening brace on its line, Allman puts it
-- on a line of its own.
data Braces = KAndR | Allman deriving (Eq, Show)

-- | How a formatter counts a line's width.
data Measure = CodePoints | DisplayColumns | Utf8Bytes deriving (Eq, Show)

-- | How imports are grouped: standard library, third party, then the
-- project's own, each group sorted (isort and goimports); or as written.
data ImportOrder = GroupedImports | SortedImports | WrittenImports deriving (Eq, Show)

-- | A target's layout, from its canonical formatter's default configuration
-- or, where it has none, Allman braces with Google's other rules. Generated
-- code must be a fixed point of that formatter. ref:DEC-readable-output-default
data Style = Style
  { styleTarget :: String
  , styleFormatter :: String
  , styleBraces :: Braces
  , styleIndent :: Int
  , styleTabs :: Bool
  , styleWidth :: Int
  , styleMeasure :: Measure
    -- A wrapped list ends with a comma.
  , styleTrailingCommas :: Bool
    -- Blank lines between top-level definitions, and between nested ones.
  , styleTopLevelBlankLines :: Int
  , styleNestedBlankLines :: Int
  , styleImportOrder :: ImportOrder
  } deriving (Eq, Show)

-- | The owner's Allman override precedes Google language guidance, followed
-- by the established formatter's layout where Allman is unsupported. Compiler
-- printing stays pure and native/WASM identical; acceptance checks pinned tools.
-- ref:DEC-google-style-allman
styleFor :: String -> Style
styleFor target = case target of
  "python" -> profile "ruff format (Google, 80 columns)" KAndR 4 False 80 DisplayColumns True 2 1 GroupedImports
  "go" -> profile "gofmt" KAndR 8 True 100 CodePoints True 1 1 GroupedImports
  "rust" -> profile "rustfmt (Google, Allman)" Allman 4 False 100 DisplayColumns True 1 1 SortedImports
  "javascript" -> profile "Prettier (Google/gts, Allman plugin)" Allman 2 False 80 DisplayColumns True 1 1 WrittenImports
  "typescript" -> profile "Prettier (Google/gts, Allman plugin)" Allman 2 False 80 DisplayColumns True 1 1 WrittenImports
  "kotlin" -> profile "ktfmt (kotlinlang)" KAndR 4 False 100 CodePoints True 1 1 SortedImports
  "java" -> profile "checkstyle (Allman, Google)" Allman 2 False 100 CodePoints False 1 1 SortedImports
  "groovy" -> profile "CodeNarc (Groovy, Allman)" Allman 4 False 100 CodePoints False 1 1 SortedImports
  "scala" -> profile "scalafmt" KAndR 2 False 80 CodePoints False 1 1 SortedImports
  "clojure" -> profile "cljfmt" KAndR 2 False 80 CodePoints False 1 1 SortedImports
  "haskell" -> profile "ormolu" KAndR 2 False 80 CodePoints False 1 1 SortedImports
  "erlang" -> profile "erlfmt" KAndR 4 False 100 CodePoints False 1 1 WrittenImports
  "elixir" -> profile "mix format" KAndR 2 False 98 CodePoints False 1 1 WrittenImports
  "gleam" -> profile "gleam format" KAndR 2 False 80 CodePoints True 1 1 SortedImports
  "fsharp" -> profile "fantomas" KAndR 4 False 120 CodePoints False 1 1 WrittenImports
  "csharp" -> profile "dotnet format (Google, Allman)" Allman 2 False 100 CodePoints True 1 1 SortedImports
  "swift" -> profile "swift-format" KAndR 2 False 100 CodePoints True 1 1 SortedImports
  "hcl" -> profile "tofu fmt" KAndR 2 False 100 CodePoints False 1 1 WrittenImports
  _ -> profile "" KAndR 2 False 100 CodePoints False 1 1 WrittenImports
  where profile = Style target

-- | The renderer's layout for a profile.
styleLayout :: Style -> Layout
styleLayout style
  | styleTabs style = PrettyTabs (styleWidth style)
  | styleMeasure style == DisplayColumns = PrettyDisplay (styleWidth style)
  | otherwise = Pretty (styleWidth style)

-- | A braced block placed as the profile asks.
styleBlock :: Style -> Doc -> Doc
styleBlock style body = case styleBraces style of
  KAndR -> text " " <> block (styleIndent style) body
  Allman -> hardline <> block (styleIndent style) body

-- | A delimited list, with the profile's trailing comma when it wraps.
styleDelimit :: Style -> String -> String -> [Doc] -> Doc
styleDelimit style
  | styleTrailingCommas style = delimitTrailing (styleIndent style)
  | otherwise = delimit (styleIndent style)

-- | Import lines grouped and ordered as the profile asks. Each group is a
-- list of complete import lines; groups are separated by a blank line.
styleImports :: Style -> [[String]] -> Doc
styleImports style groups = joinWith (hardline <> hardline)
  [joinWith hardline (map text (order lines')) | lines' <- groups, not (null lines')]
  where order = if styleImportOrder style == WrittenImports then id else sort

-- | n blank lines.
blankLines :: Int -> Doc
blankLines n = mconcat (replicate (n + 1) hardline)

-- | Top-level definitions separated as the profile asks.
topLevel :: Style -> [Doc] -> Doc
topLevel style = joinWith (blankLines (styleTopLevelBlankLines style))

instance Semigroup Doc where
  Empty <> b = b
  a <> Empty = a
  a <> b = Append a b

instance Monoid Doc where
  mempty = Empty

-- | Empty text is no document, so joins never leave stray separators.
text :: String -> Doc
text "" = Empty
text s = Text s

-- | Some native formatters measure literal tokens in UTF-8 bytes. This changes
-- layout measurement only; the rendered Unicode text is preserved verbatim.
utf8Text :: String -> Doc
utf8Text "" = Empty
utf8Text s = Utf8Text s

-- | Some targets measure line width in bytes, so a line's UTF-8 length decides
-- where it breaks.
utf8Length :: String -> Int
utf8Length = sum . map (\c -> let n = ord c in
  if n < 0x80 then 1 else if n < 0x800 then 2 else if n < 0x10000 then 3 else 4)

-- | Display columns, as the unicode-width crate counts them for ruff and
-- rustfmt, from LawSpec's pinned Unicode tables rather than the host's.
displayWidth :: String -> Int
displayWidth = sum . map columns
  where
    columns c
      | ord c < 0x300 = 1
      | otherwise = case IM.lookupLE (ord c) widthTable of
          Just (_, (hi, w)) | ord c <= hi -> w
          _ -> 1

widthTable :: IM.IntMap (Int, Int)
widthTable = IM.fromList [(lo, (hi, w)) | (lo, hi, w) <- displayWidthRanges]

-- | A hard line always breaks; a soft line is a space and a soft break nothing
-- when their group fits on one line.
hardline, softline, softbreak :: Doc
hardline = Break Nothing
softline = Break (Just " ")
softbreak = Break (Just "")

-- | Negative indentation would move code left of its block, so it is clamped.
nest :: Int -> Doc -> Doc
nest amount = Nest (max 0 amount)

-- | A group is laid out flat when it fits the width, broken otherwise, as in
-- Wadler's prettier printer.
group :: Doc -> Doc
group = Group

-- | Prevent enclosing pretty groups from flattening a block-valued argument.
-- Nested groups still choose their own layout; compact mode retains its normal
-- optional-break behavior, and mandatory line breaks are never removed.
multiline :: Doc -> Doc
multiline = Multiline

-- | Prefer a layout while its opening token fits. Qualified calls can wrap
-- arguments first, moving the member name only when the opening itself is long.
prefixChoice :: String -> Doc -> Doc -> Doc
prefixChoice = PrefixChoice

-- | The document with each token's text transformed (qualifying a target's
-- names, say) before layout, so line widths count the final text. Breaks
-- and structure are unchanged.
mapText :: (String -> String) -> Doc -> Doc
mapText f doc = case doc of
  Empty -> Empty
  Text s -> Text (f s)
  Utf8Text s -> Utf8Text (f s)
  Append a b -> Append (mapText f a) (mapText f b)
  Break replacement -> Break replacement
  Nest n a -> Nest n (mapText f a)
  Group a -> Group (mapText f a)
  PrefixChoice prefix a b -> PrefixChoice (f prefix) (mapText f a) (mapText f b)
  LayoutChoice pretty compact -> LayoutChoice (mapText f pretty) (mapText f compact)
  Multiline a -> Multiline (mapText f a)
  Flow items -> Flow (map (mapText f) items)
  FlowTail items -> FlowTail (map (mapText f) items)
  FirstLineWidth n a -> FirstLineWidth n (mapText f a)
  Hang n a b -> Hang n (mapText f a) (mapText f b)
  WhenBroken a -> WhenBroken (mapText f a)
  Parens a -> Parens (mapText f a)
  BestFit alternatives -> BestFit (map (mapText f) alternatives)
  Operation operands operators -> Operation (map (mapText f) operands) operators
  Prefixed operator a -> Prefixed operator (mapText f a)
  ParenthesiseIfFits a -> ParenthesiseIfFits (mapText f a)
  Omittable operands operator a -> Omittable (map (mapText f) operands) operator (mapText f a)
  FlatReserve n -> FlatReserve n
  FitsIndented offset width a b -> FitsIndented offset width (mapText f a) (mapText f b)
  Prefer preference a b c d -> Prefer preference (mapText f a) (mapText f b) (mapText f c) (mapText f d)
  Narrow n a -> Narrow n (mapText f a)
  FullWidth a -> FullWidth (mapText f a)
  FitsIndentedTwice width a b -> FitsIndentedTwice width (mapText f a) (mapText f b)
  StopHere -> StopHere

-- | Select syntax for the requested output layout. Layout-sensitive
-- languages can use explicit delimiters in compact output without changing
-- their readable layout or inspecting printed text.
layoutChoice :: Doc -> Doc -> Doc
layoutChoice = LayoutChoice

-- | Move a short right-hand side onto its own line when necessary. If it must
-- wrap internally anyway, keep its opening on the same line as the prefix.
hang :: Int -> Doc -> Doc -> Doc
hang amount = Hang (max 0 amount)

-- | Limit a subdocument's first line relative to its starting column. After a
-- break, nested groups can use the full page width. Tokens remain unchanged.
-- Compact layout ignores optional width constraints.
firstLineWidth :: Int -> Doc -> Doc
firstLineWidth width = FirstLineWidth (max 1 width)

-- | Some punctuation, such as a trailing comma, belongs only to the broken
-- layout of its group.
whenBroken :: Doc -> Doc
whenBroken = WhenBroken

-- | Parentheses whose contents break inside them. Where a formatter drops
-- redundant parentheses (Python's return, assignment and if, a lambda's
-- body), unparen turns them into parentheses that appear only when the
-- contents break, as ruff writes them.
parens :: Doc -> Doc
parens d@(Parens _) = d
parens d@(Operation _ _) = d
parens (Group d@(Parens _)) = d
parens d = Parens d

unparen :: Doc -> Doc
-- not f(...) at a statement's top: ruff breaks inside the call's own
-- brackets and leaves out the parentheses, as for a one-operator operation.
unparen (Parens a@(Prefixed _ _)) = unparen a
unparen (Parens a) = optionalParens a
unparen (Group (Parens a)) = unparen (Parens a)
-- ruff leaves out the optional parentheses of an expression with one
-- operator when its last operand ends with brackets of its own (or its
-- first starts with them): the operand breaks inside them instead.
unparen (Operation operands operators)
  | [operator] <- operators, bracketedEnd (last operands) || bracketedStart (head operands) =
      Omittable operands operator (optionalParens (operationBody operands operators))
  | otherwise = optionalParens (operationBody operands operators)
unparen (Prefixed operator operand)
  | bracketedEnd operand = text (operator ++ " ") <> operand
  | otherwise = optionalParens (text (operator ++ " ") <> operand)
unparen d = d

-- | An assignment's or a return's value: as unparen, except that a call
-- whose opening does not fit is parenthesised, as ruff's best fitting
-- layout for a statement's last expression does.
statementValue :: Doc -> Doc
statementValue d = case d of
  Parens _ -> unparen d
  Group (Parens _) -> unparen d
  Operation _ _ -> unparen d
  Prefixed _ _ -> unparen d
  _ -> ParenthesiseIfFits d

-- | A prefix operator (Python's not) and its operand.
prefixed :: String -> Doc -> Doc
prefixed = Prefixed

-- | A lambda's body: an operation or a parenthesised expression has its
-- parentheses only when it breaks; a call breaks inside its own, or is
-- parenthesised when its opening does not fit.
lambdaBody :: Doc -> Doc
lambdaBody d = case d of
  Parens a -> optionalParens a
  Group (Parens a) -> optionalParens a
  Operation operands operators -> optionalParens (operationBody operands operators)
  Prefixed operator operand -> optionalParens (text (operator ++ " ") <> operand)
  _ -> bestFit [d, parens d]

-- | An operation as a call's argument needs no parentheses of its own: it
-- breaks before its operators inside the call's.
argument :: Doc -> Doc
argument (Operation operands operators) = group (operationBody operands operators)
argument d = d

-- | Operands joined by operators, parenthesised and broken before each
-- operator, as ruff writes a binary or boolean expression.
operation :: [Doc] -> [String] -> Doc
operation [operand] [] = operand
operation operands operators = Operation operands operators

operationBody :: [Doc] -> [String] -> Doc
operationBody operands operators = case operands of
  first : rest -> first <> mconcat [softline <> text (o ++ " ") <> d | (o, d) <- zip operators rest]
  [] -> Empty

operationLine :: [Doc] -> [String] -> Doc
operationLine operands operators = case operands of
  first : rest -> first <> mconcat [text (" " ++ o ++ " ") <> d | (o, d) <- zip operators rest]
  [] -> Empty

optionalParens :: Doc -> Doc
optionalParens a = group (whenBroken (text "(") <> nest 4 (softbreak <> group a) <> softbreak <> whenBroken (text ")"))

-- | Whether a document ends with non-empty brackets of its own (a call, a
-- list) or starts with brackets.
bracketedEnd, bracketedStart :: Doc -> Bool
bracketedEnd d = case lastText d of
  Just t -> any (`isSuffixOf'` t) [")", "]", "}"] && not (any (`isSuffixOf'` t) ["()", "[]", "{}"])
  Nothing -> False
  where isSuffixOf' a b = reverse a == take (length a) (reverse b)
bracketedStart d = case firstText d of
  Just (c : _) -> c `elem` ("([{" :: String)
  _ -> False

lastText, firstText :: Doc -> Maybe String
lastText d = case d of
  Text s -> Just s
  Utf8Text s -> Just s
  Append a b -> maybe (lastText a) Just (lastText b)
  Nest _ a -> lastText a
  Group a -> lastText a
  Multiline a -> lastText a
  FirstLineWidth _ a -> lastText a
  Parens _ -> Just ")"
  Operation _ _ -> Just ")"
  Prefixed _ operand -> lastText operand
  _ -> Nothing
firstText d = case d of
  Text s -> Just s
  Utf8Text s -> Just s
  Append a b -> maybe (firstText b) Just (firstText a)
  Nest _ a -> firstText a
  Group a -> firstText a
  Multiline a -> firstText a
  FirstLineWidth _ a -> firstText a
  Parens _ -> Just "("
  Operation _ _ -> Just "("
  Prefixed operator _ -> Just operator
  _ -> Nothing

-- | The first alternative whose first line fits, else the last, as ruff's
-- best fitting layouts choose (a lambda's body breaks inside its call, or
-- is parenthesised when the call's opening does not fit).
bestFit :: [Doc] -> Doc
bestFit [] = Empty
bestFit [d] = d
bestFit ds = BestFit ds

parenthesised :: Doc -> Doc
parenthesised a = group (text "(" <> nest 4 (softbreak <> group a) <> softbreak <> text ")")

-- | Columns a flat layout keeps free without printing anything, as
-- swift-format keeps one for the trailing comma a collection literal gains
-- when it breaks. Only measuring sees it; a broken layout ignores it.
flatReserve :: Int -> Doc
flatReserve = FlatReserve . max 0
-- | rustfmt: the first layout when a line of the given width fits at the
-- current block's indentation plus an offset, else the second. rustfmt
-- lays an argument out on a line of its own when it fits there.
fitsIndented :: Int -> Int -> Doc -> Doc -> Doc
fitsIndented = FitsIndented

-- | rustfmt's choice of a right-hand side's line: the measured documents
-- are the value itself after the same-line and next-line openings; the
-- others are the complete layouts. The next line is preferred when the
-- value fits on it alone, when it saves more than one line, or when the
-- same line would end with an opening bracket the next line does not.
prefer :: Preference -> Doc -> Doc -> Doc -> Doc -> Doc
prefer = Prefer

-- | rustfmt: a document whose first line has a few columns less (rustfmt
-- keeps one column back after `return`).
narrow :: Int -> Doc -> Doc
narrow = Narrow

-- | A document with the page's whole width, whatever narrows around it.
fullWidth :: Doc -> Doc
fullWidth = FullWidth

-- | rustfmt: the first layout when a line of the given width, after the
-- current indentation counted twice, fits (as rustfmt measures a long
-- signature's closing line before its brace), else the second.
fitsIndentedTwice :: Int -> Doc -> Doc -> Doc
fitsIndentedTwice = FitsIndentedTwice

-- | The separator goes between documents, never after the last.
joinWith :: Doc -> [Doc] -> Doc
joinWith separator = mconcat . intersperse separator

-- | Greedily pack independent tokens (for example numeric array elements).
-- Unlike commaSep, a wrapped sequence may retain several items on each line.
flow :: [Doc] -> Doc
flow = Flow

-- | Comma-separated lists break after the comma, as every target's style asks.
commaSep :: [Doc] -> Doc
commaSep = joinWith (text "," <> softline)

-- | Closing delimiters return to the surrounding indentation when a group wraps.
delimit :: Int -> String -> String -> [Doc] -> Doc
delimit _ opening closing [] = text (opening ++ closing)
delimit indentation opening closing items = group $
  text opening <> nest indentation (softbreak <> commaSep items)
    <> softbreak <> text closing

-- | Languages such as Rust require a trailing comma in a wrapped argument list
-- to match their standard formatter, but omit it in a one-line list.
delimitTrailing :: Int -> String -> String -> [Doc] -> Doc
delimitTrailing _ opening closing [] = text (opening ++ closing)
delimitTrailing indentation opening closing items = group $
  text opening <> nest indentation (softbreak <> commaSep items <> whenBroken (text ","))
    <> softbreak <> text closing

-- | Braced blocks put the closing brace on its own line, as the brace languages'
-- styles ask. ref:google-style-guides
block :: Int -> Doc -> Doc
block indentation body =
  text "{" <> nest indentation (hardline <> body) <> hardline <> text "}"

-- | Wrap explanatory comment words, never executable source or literal text.
lineComment :: Int -> String -> String -> Doc
lineComment = lineCommentWith length

-- | lineComment for a formatter that rewraps comments by UTF-16 units, as
-- ktfmt does: a code point above U+FFFF is two units wide (PrettyPoints).
lineCommentUnits :: Int -> String -> String -> Doc
lineCommentUnits = lineCommentWith (sum . map (\c -> if ord c > 0xFFFF then 2 else 1))

lineCommentWith :: (String -> Int) -> Int -> String -> String -> Doc
lineCommentWith measure width prefix content = mconcat
  [text (prefix ++ line) <> hardline | line <- wrap [] (concatMap pieces (words content))]
  where
    capacity = max 1 (width - measure prefix)
    pieces word
      | measure word <= capacity = [word]
      | otherwise = let (part,rest) = splitFitting 0 word
                    in part : pieces rest
    -- The longest prefix within capacity, and at least one character.
    splitFitting _ [] = ([], [])
    splitFitting used (c:cs)
      | used > 0 && used + measure [c] > capacity = ([], c:cs)
      | otherwise = let (part,rest) = splitFitting (used + measure [c]) cs in (c:part, rest)
    wrap current [] = [unwords current | not (null current)]
    wrap current (word:rest)
      | not (null current) && measure (prefix ++ unwords (current ++ [word])) > width =
          unwords current : wrap [word] rest
      | otherwise = wrap (current ++ [word]) rest

data Mode = Flat | Broken deriving (Eq)
type Work = [(Int, Mode, Int, Doc)]

-- | One renderer for readable and compact output, so the two layouts differ only
-- in width, never in content. ref:DEC-readable-output-default
render :: Layout -> Doc -> String
render layout doc = layoutWork 0 [(0, initialMode, pageWidth, doc)]
  where
    pageWidth = case layout of Pretty width -> max 1 width; PrettyTabs width -> max 1 width; PrettyDisplay width -> max 1 width; PrettyPoints width -> max 1 width; _ -> maxBound
    measure = case layout of
      PrettyDisplay _ -> displayWidth
      PrettyPoints _ -> sum . map (\c -> if ord c > 0xFFFF then 2 else 1)
      _ -> length
    prettierFits = case layout of PrettyDisplay _ -> True; PrettyPoints _ -> True; _ -> False
    initialMode = case layout of Compact -> Flat; CompactTabs -> Flat; _ -> Broken
    chooseLayout pretty compact = case layout of Compact -> compact; CompactTabs -> compact; _ -> pretty
    indentationText amount = case layout of
      PrettyTabs _ -> tabs amount
      CompactTabs -> tabs amount
      _ -> replicate amount ' '
    tabs amount = replicate (amount `div` 8) '\t' ++ replicate (amount `mod` 8) ' '
    layoutWork :: Int -> Work -> String
    layoutWork _ [] = ""
    layoutWork column ((indentation, mode, margin, current):rest) = case current of
      Empty -> layoutWork column rest
      LayoutChoice pretty compact -> layoutWork column ((indentation, mode, margin, chooseLayout pretty compact):rest)
      FlatReserve _ -> layoutWork column rest
      StopHere -> ""
      Text s -> s ++ layoutWork (lastColumnWith measure column s) rest
      Utf8Text s -> s ++ layoutWork (lastColumnWith utf8Length column s) rest
      Append a b -> layoutWork column ((indentation, mode, margin, a):(indentation, mode, margin, b):rest)
      Nest amount a -> layoutWork column ((indentation + amount, mode, margin, a):rest)
      WhenBroken a -> layoutWork column (if mode == Broken then (indentation, mode, margin, a):rest else rest)
      Parens a -> layoutWork column ((indentation, mode, margin, parenthesised a):rest)
      Operation operands operators -> layoutWork column ((indentation, mode, margin, parenthesised (operationBody operands operators)):rest)
      Prefixed operator operand -> layoutWork column ((indentation, mode, margin, text (operator ++ " ") <> operand):rest)
      -- Ruff's parenthesised alternative must fit every line. An opaque
      -- literal that still overflows makes the unparenthesised form preferable.
      ParenthesiseIfFits a ->
        let asIs = mode == Flat || fits column ((indentation, Broken, margin, a):rest)
            inner = layoutWork (indentation + 4)
              [(indentation + 4, Broken, margin, a), (indentation + 4, Broken, margin, StopHere)]
            inside = and [ (if index == (0 :: Int) then indentation + 4 else 0) + measure line <= margin
                         | (index, line) <- zip [0 ..] (lines inner) ]
            chosen = case layout of
              Compact -> a
              CompactTabs -> a
              _ | asIs || not inside -> a
                | otherwise -> parens a
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      -- ruff leaves the parentheses out when the line up to the last
      -- operand's opening fits (or, with a bracketed first operand, the
      -- line from its closing on); otherwise it keeps them.
      Omittable operands operator withParens ->
        let operandsFlat = map (text . render Compact) operands
            line' = operationLine operands [operator]
            -- The line holding the last operand's opening must fit, with
            -- the operands before it on one line or broken inside their own
            -- brackets.
            lastFits = bracketedEnd (last operands) &&
              (fits column ((indentation, Broken, margin, operationLine (init operandsFlat ++ [last operands]) [operator]):rest) ||
               bracketedEnd (head operands) &&
                 fits indentation [(indentation, Broken, margin, text (") " ++ operator ++ " ") <> last operands)])
            firstFits = bracketedStart (head operands) &&
              (fits column ((indentation, Flat, margin, line'):rest) ||
               fits indentation [(indentation, Broken, margin, text (") " ++ operator ++ " ") <> operationLine (tail operands) [])])
            chosen = case layout of
              Compact -> line'
              CompactTabs -> line'
              _ | mode == Flat || lastFits || firstFits -> line'
                | otherwise -> withParens
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      FitsIndentedTwice width first second ->
        let chosen = case layout of
              Compact -> first
              CompactTabs -> first
              _ -> if 2 * indentation + width <= margin then first else second
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      FullWidth a -> layoutWork column ((indentation, mode, pageWidth, a):rest)
      Narrow n a -> case layout of
        Compact -> layoutWork column ((indentation, mode, margin, a):rest)
        CompactTabs -> layoutWork column ((indentation, mode, margin, a):rest)
        _ -> layoutWork column ((indentation, mode, max 1 (margin - n), a):rest)
      Prefer preference sameValue nextValue sameLayout nextLayout ->
        -- Each value laid out on its own, but with what follows it on the
        -- line in view, as rustfmt measures it.
        let standalone d = layoutWork column ((indentation, Broken, margin, d) : (indentation, Broken, margin, StopHere) : rest)
            sameText = standalone sameValue
            nextText = dropWhile (== '\n') (standalone nextValue)
            linesOf t = lines t
            fitsAll startColumn t = and [ (if i == (0 :: Int) then startColumn else 0) + measure l <= margin | (i, l) <- zip [0 ..] (linesOf t) ]
            sameFits = fitsAll column sameText
            nextFits = fitsAll 0 nextText
            nextFitsNarrow = and [ measure l < margin | l <- linesOf nextText ]
            newlines t = length (filter (== '\n') t)
            firstEnds c t = case linesOf t of
              l : _ -> not (null l) && last l == c
              [] -> False
            preferNext = '\n' `notElem` nextText || newlines sameText > newlines nextText + 1 ||
              any (\c -> firstEnds c sameText && not (firstEnds c nextText)) ("({[" :: String)
            -- (an arm's broken body keeps a column for its comma)
            firstFits = case linesOf sameText of
              l : _ -> column + measure l + 1 <= margin
              [] -> True
            chosen = case layout of
              Compact -> sameLayout
              CompactTabs -> sameLayout
              _ -> case preference of
                -- rustfmt keeps a column back for a chain moved to the
                -- next line.
                NextLineValue chained kept
                  | '\n' `notElem` sameText && sameFits && column + measure sameText + kept <= margin -> sameLayout
                  | (if chained then nextFitsNarrow else nextFits) && (not sameFits || preferNext || '\n' `notElem` sameText) -> nextLayout
                  | otherwise -> sameLayout
                -- A chain's last call stays on the chain's line when its
                -- first line fits (within the chain's budget) and it then
                -- takes at least five lines, or no more than on its own line.
                ChainLast budget ->
                  let firstWidth = case linesOf sameText of
                        l : _ -> measure l
                        [] -> 0
                      -- The first line fits with what follows it on the line.
                      couldFit = (if '\n' `elem` sameText then column + firstWidth <= margin
                                  else fits column ((indentation, Broken, margin, Text sameText):rest)) && maybe True (firstWidth <=) budget
                      sameLines = length (linesOf sameText)
                      nextLines = length (linesOf nextText)
                  in if couldFit && sameLines >= 5 then sameLayout
                     else if not couldFit then nextLayout
                     else if nextLines >= sameLines then sameLayout
                     else nextLayout
                ArmBody extend
                  | '\n' `notElem` sameText && sameFits -> sameLayout
                  | nextFits && preferNext -> nextLayout
                  | extend && firstFits -> sameLayout
                  | '\n' `elem` sameText -> nextLayout
                  | not sameFits -> nextLayout
                  | otherwise -> sameLayout
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      FitsIndented offset width first second ->
        let chosen = case layout of
              Compact -> first
              CompactTabs -> first
              _ -> if indentation + offset + width <= margin then first else second
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      BestFit alternatives ->
        let chosen = case layout of
              Compact -> head alternatives
              CompactTabs -> head alternatives
              _ -> if mode == Flat then head alternatives else
                case [a | a <- init alternatives, fits column ((indentation, Broken, margin, a):rest)] of
                  a : _ -> a
                  [] -> last alternatives
        in layoutWork column ((indentation, mode, margin, chosen):rest)
      -- Compact layout already fixes optional breaks to spaces. Hanging can
      -- therefore neither change a line choice nor add block indentation;
      -- avoid rescanning the remaining flat expression at each assignment.
      Hang _ left right | initialMode == Flat ->
        layoutWork column ((indentation, mode, margin, left <> text " " <> right):rest)
      Hang amount left right ->
        let canHang = singleLine right && fits (indentation + amount)
              ((indentation + amount, Flat, margin, right):rest)
            contents = if canHang then group (left <> nest amount (softline <> right))
              else left <> text " " <> right
        in layoutWork column ((indentation, mode, margin, contents):rest)
      PrefixChoice prefix first second ->
        let selected = case layout of
              Compact -> first
              CompactTabs -> first
              _ -> if column + length prefix <= margin &&
                (not (opaqueToken first) ||
                  fits column ((indentation, mode, margin, first):rest))
                then first else second
        in layoutWork column ((indentation, mode, margin, selected):rest)
      Flow [] -> layoutWork column rest
      Flow (a:as) -> layoutWork column ((indentation, mode, margin, a):(indentation, mode, margin, FlowTail as):rest)
      FlowTail [] -> layoutWork column rest
      FlowTail (a:as) ->
        let separator = if mode == Flat || fits (column + 1) [(indentation, Flat, margin, a)]
              then text " " else hardline
        in layoutWork column ((indentation, mode, margin, separator):(indentation, mode, margin, a):
          (indentation, mode, margin, FlowTail as):rest)
      Multiline a -> layoutWork column ((indentation,
        case layout of Compact -> Flat; CompactTabs -> Flat; _ -> Broken, margin, a):rest)
      FirstLineWidth width a -> case layout of
        Compact -> layoutWork column ((indentation, mode, margin, a):rest)
        CompactTabs -> layoutWork column ((indentation, mode, margin, a):rest)
        _ -> layoutWork column ((indentation, Broken, min margin (column + width), a):rest)
      Break replacement -> case (mode, replacement) of
        (Flat, Just s) -> s ++ layoutWork (column + length s) rest
        _ -> let afterBreak = if margin < pageWidth then [(i,m,pageWidth,d) | (i,m,_,d) <- rest] else rest
                 remaining = layoutWork indentation afterBreak
             in '\n' : (if null remaining || head remaining == '\n' then "" else indentationText indentation) ++ remaining
      Group a ->
        let flat = (indentation, Flat, margin, a):rest
            useFlat = case layout of
              Compact -> True
              CompactTabs -> True
              _ -> mode == Flat || fits column flat
        in layoutWork column (if useFlat then flat else (indentation, Broken, margin, a):rest)

    -- Inspect the next physical line, including local width constraints and
    -- following suffixes. Literal contents remain opaque to the renderer.
    fits :: Int -> Work -> Bool
    fits _ [] = True
    -- (each text is measured against its own margin: a line that fills a
    -- full-width block ends at its line break, whatever narrower margin
    -- the block's closing line has)
    fits column ((indentation, mode, margin, current):rest) = case current of
      Empty -> fits column rest
      LayoutChoice pretty compact -> fits column ((indentation, mode, margin, chooseLayout pretty compact):rest)
      FlatReserve n | mode == Flat -> column + n <= margin && fits (column + n) rest
      FlatReserve _ -> fits column rest
      StopHere -> fits column rest
      Text s -> case break (== '\n') s of
        (prefix, []) -> column + measure prefix <= margin && fits (column + measure prefix) rest
        (prefix, _) -> column + measure prefix <= margin
      Utf8Text s -> case break (== '\n') s of
        (prefix, []) -> column + utf8Length prefix <= margin && fits (column + utf8Length prefix) rest
        (prefix, _) -> column + utf8Length prefix <= margin
      Append a b -> fits column ((indentation, mode, margin, a):(indentation, mode, margin, b):rest)
      Nest amount a -> fits column ((indentation + amount, mode, margin, a):rest)
      WhenBroken a -> fits column (if mode == Broken then (indentation, mode, margin, a):rest else rest)
      Parens a -> fits column ((indentation, mode, margin, parenthesised a):rest)
      BestFit alternatives -> fits column ((indentation, mode, margin, head alternatives):rest)
      Prefer _ _ _ sameLayout _ -> fits column ((indentation, mode, margin, sameLayout):rest)
      Narrow n a -> fits column ((indentation, mode, max 1 (margin - n), a):rest)
      FullWidth a -> fits column ((indentation, mode, pageWidth, a):rest)
      FitsIndentedTwice width first second -> fits column ((indentation, mode, margin,
        if 2 * indentation + width <= margin then first else second):rest)
      FitsIndented offset width first second -> fits column ((indentation, mode, margin,
        if indentation + offset + width <= margin then first else second):rest)
      Operation operands operators -> fits column ((indentation, mode, margin, parenthesised (operationBody operands operators)):rest)
      Prefixed operator operand -> fits column ((indentation, mode, margin, text (operator ++ " ") <> operand):rest)
      ParenthesiseIfFits a -> fits column ((indentation, mode, margin, a):rest)
      Omittable operands operator _ -> fits column ((indentation, mode, margin, operationLine operands [operator]):rest)
      Hang _ left right -> fits column ((indentation, mode, margin, left <> text " " <> right):rest)
      FirstLineWidth width a -> fits column ((indentation, Flat, min margin (column + width), a):rest)
      Break (Just s) | mode == Flat -> column + length s <= margin && fits (column + length s) rest
      Break _ -> True
      PrefixChoice prefix first second -> fits column ((indentation, mode, margin,
        if column + length prefix <= margin &&
          (not (opaqueToken first) ||
            fits column ((indentation, mode, margin, first):rest))
          then first else second):rest)
      Flow items -> fits column ((indentation, mode, margin, joinWith (text " ") items):rest)
      FlowTail items -> fits column ((indentation, mode, margin, mconcat [text " " <> item | item <- items]):rest)
      Multiline _ -> False
      -- Prettier and ruff measure a later group in its enclosing mode, so a
      -- following call's arguments may still break; the other layouts
      -- measure every later group flat.
      Group a -> fits column ((indentation, if prettierFits then mode else Flat, margin, a):rest)

    -- An opaque token cannot wrap internally; its following comma or closing
    -- delimiter must fit too. Compound call layouts still test only the prefix.
    opaqueToken (Text _) = True
    opaqueToken (Utf8Text _) = True
    opaqueToken _ = False

    singleLine = line False
      where
        line flat current = case current of
          Empty -> True
          LayoutChoice pretty compact -> line flat (chooseLayout pretty compact)
          FlatReserve _ -> True
          Text s -> '\n' `notElem` s
          Utf8Text s -> '\n' `notElem` s
          Append a b -> line flat a && line flat b
          Break replacement -> case replacement of Just _ -> flat; Nothing -> False
          Nest _ a -> line flat a
          PrefixChoice _ first second -> line flat first && line flat second
          Flow items -> all (line flat) items
          FlowTail items -> all (line flat) items
          Multiline _ -> False
          Group a -> line True a
          FirstLineWidth _ a -> line False a
          Hang _ a b -> line flat a && line flat b
          WhenBroken a -> flat || line flat a
          Parens a -> line flat (parenthesised a)
          BestFit alternatives -> all (line flat) alternatives
          FitsIndented _ _ first second -> line flat first && line flat second
          Prefer _ _ _ first second -> line flat first && line flat second
          Narrow _ a -> line flat a
          FullWidth a -> line flat a
          StopHere -> True
          FitsIndentedTwice _ first second -> line flat first && line flat second
          Operation operands operators -> line flat (parenthesised (operationBody operands operators))
          Prefixed _ operand -> line flat operand
          ParenthesiseIfFits a -> line flat a
          Omittable operands _ _ -> all (line flat) operands

    lastColumnWith measured column s = case break (== '\n') s of
      (_, []) -> column + measured s
      (_, _:rest) -> lastColumnWith measured 0 rest
