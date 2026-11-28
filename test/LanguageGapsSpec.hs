-- | The language gaps a large dependency contract (LawTwin's Kafka contract)
-- found: fields, failing operations, handlers of several abilities, sets of
-- handlers, natives made with a resource, handler clause forms, sequences,
-- bounded arithmetic, integer recursion, the checker's facts, regex-shaped
-- generation and Python packages.
module LanguageGapsSpec (test_languageGapsClose) where

import FixtureSource (extendUnit)
import Data.Either (isLeft, isRight)
import Data.List (isInfixOf, isSuffixOf)
import Test.Hspec
import qualified LawSpec.Core as C
import LawSpec.Common
import LawSpec.CoreEmit (emitPlan)
import LawSpec.Discharge (dischargeEvidence)
import LawSpec.Frontend (compileCore)
import LawSpec.Model (Source(..), defaultGeneration)
import LawSpec.Regex (parseRegex, regexMatches, regexSamples)
import LawSpec.Testing (planTesting, plannedUnits, plannedUnit, plannedProperties, boundaryCases)
import qualified LawSpec.Core.Value as Value
import LawSpec.Scalar (Scalar(..))

program :: String -> Either [Diagnostic] C.Program
program source = compileCore 64 defaultGeneration [Source "gaps.lawspec" source]

programs :: [(String, String)] -> Either [Diagnostic] C.Program
programs sources = compileCore 64 defaultGeneration [Source path text | (path, text) <- sources]

failsWith :: String -> Either [Diagnostic] a -> Bool
failsWith needle = either (any ((needle `isInfixOf`) . message)) (const False)

-- A unit whose closed laws the compiler evaluates: a false one fails.
evaluated :: [String] -> Either [Diagnostic] [()]
evaluated body = program (unlines (["unit gaps.eval"] ++ body ++ ["end unit"])) >>= dischargeEvidence >>= \_ -> pure []

names :: C.Program -> [String]
names compiled = [C.propertyName p | u <- C.programUnits compiled, p <- C.unitProperties u]

handlersOf :: String -> C.Program -> Maybe [String]
handlersOf law compiled = lookup law
  [(C.propertyName p, map (show . snd) (C.propertyHandlers p)) | u <- C.programUnits compiled, p <- C.unitProperties u]

store :: String
store = unlines
  [ "unit gaps.store"
   ++ "\n", ""
  , "type Problem is one of | Missing end type\n"
  , "handle Disk"
  , "openDisk :: Unit -> Disk"
  , "closeDisk :: Disk -> Unit"
  , "resource Disk is acquire is openDisk unitValue end acquire release d is closeDisk d end release end resource"
  , "ability Logs with Disk is"
  , "  create :: Text -> Unit"
  , "  append :: Text -> Int32 -> Int64 fails with Problem"
  , "laws"
  , "  law \"|an unknown log refuses appends| is"
  , "    definition : for all (t :: Text) (v :: Int32) => append t v fails with Missing end for all end definition"
  , "  end law"
  , "\nend laws"
  , "end ability"
  , "ability Reader with Disk is"
  , "  size :: Text -> Maybe Int64"
  , "end ability"
  , "handler memory for Logs, Reader with state logs :: KeyVal Text (List Int32) start prelude.keyValOf [] is"
  , "   operation create t is ~logs := prelude.put t [] logs; unitValue end operation"
  , "   operation append t v is"
  , "    first matching case of prelude.lookup t logs :"
  , "    when Absent then raise Missing"
  , "    when Present l then ~logs := prelude.put t (Cons v l) logs; prelude.Int64 (prelude.length l)"
  , "    end case"
  , "  end operation"
  , "   operation size t is first matching case of prelude.lookup t logs : when Absent then Absent when Present l then Present (prelude.Int64 (prelude.length l)) end case end operation"
  , "end handler"
  , "\nend unit" ]

-- | Each gap LawTwin's Kafka contract reported closes, with its checks.
-- ref:REQ-language-gaps
test_languageGapsClose :: Spec
test_languageGapsClose = describe "the language gaps a dependency contract found" $ do
  describe "fields" $ do
    it "reads and replaces fields of a single-constructor type" $
      evaluated
        [ "type Point is a record{  x :: Int32 y :: Int32} end type\n"
        , "function moved (p :: Point) -> Point is if p.x < 100 then p with x = prelude.Int32 (p.x + 1) else p end if end function\n"
        , "law \"|moves| is definition : (moved (Point record{ x = 1 , y = 2})).x = 2 and (moved (Point record{ x = 1 , y = 2})).y = 2 end definition end law" ]
        `shouldSatisfy` isRight
    it "refuses a field of a sum" $
      program (unlines
        [ "unit gaps.sum"
         ++ "\n", ""
        , "type Shape is one of | Dot | Line  of type Int32 end type\n"
        , "function f (s :: Shape) -> Int32 is s.from end function\n"
        , "\nend unit" ])
        `shouldSatisfy` failsWith "more than one constructor"
    it "refuses a field a type does not have" $
      program (unlines
        [ "unit gaps.field"
         ++ "\n", ""
        , "type Point is a record{  x :: Int32} end type\n"
        , "function f (p :: Point) -> Int32 is p.z end function\n"
        , "\nend unit" ])
        `shouldSatisfy` failsWith "has no field called z"
  describe "literals" $
    it "gives a literal branch the type of the other branches" $
      evaluated
        [ "function first (g :: Maybe Int64) -> Int64 is let from = (first matching case of g : when Absent then 0 when Present x then x end case) in from end let  end function"
        , "law \"|zero| is definition : first Absent = 0 end definition end law" ]
        `shouldSatisfy` isRight
  describe "handlers" $ do
    it "lets an operation fail and a clause raise" $
      program store `shouldSatisfy` isRight
    it "refuses a clause that raises what its operation does not fail with" $
      program (unlines
        [ "unit gaps.raise"
         ++ "\n", ""
        , "type Problem is one of | Missing end type\n"
        , "ability Logs is"
        , "  size :: Int32"
        , "end ability"
        , "handler broken for Logs is  operation size is raise Missing end operation end handler"
        , "\nend unit" ])
        `shouldSatisfy` isLeft
    it "runs a handler of several abilities for each, once" $ do
      let Right compiled = program (extendUnit store $ "law \"|sizes count| is definition : for all (t :: Text) (v :: Int32) => (create t; append t v; size t) = Present 1 end for all end definition end law\n")
      names compiled `shouldSatisfy` elem "|sizes count| [memory]"
      handlersOf "|sizes count| [memory]" compiled `shouldSatisfy` maybe False (\hs -> length (filter ("memory" `isInfixOf`) hs) == 2)
    it "gives a law that runs a native made with a resource that resource" $ do
      let Right compiled = program (extendUnit store $ "law \"|sizes count| is definition : for all (t :: Text) => (create t; size t) = Present 0 end for all end definition end law\n")
          resources = [length (C.propertyResources p) | u <- C.programUnits compiled, p <- C.unitProperties u, "[native" `isInfixOf` C.propertyName p]
      resources `shouldSatisfy` (\rs -> not (null rs) && all (== 1) rs)
    it "runs every law of a set's abilities under the whole set" $ do
      let Right compiled = program (extendUnit store $ unlines
            [ "ability Writer is"
            , "  write :: Text -> Int32 -> Bool"
            , "laws"
            , "  law \"|a write is read| is"
            , "    definition : for all (t :: Text) (v :: Int32) => (create t; write t v; size t) = Present 1 end for all end definition"
            , "  end law"
            , "\nend laws"
            , "end ability"
            , "handler client for Writer is  operation write t v is prelude.isRight (prelude.attempt (append t v)) end operation end handler"
            , "handlers reference is memory, client end handlers" ])
      names compiled `shouldSatisfy` elem "Writer: |a write is read| [reference]"
    it "starts a handler from a computed value and writes clauses by definitions" $
      evaluated
        [ "ability Counter is"
        , "  bump :: Bool"
        , "  total :: Int64"
        , "end ability"
        , "function start (u :: Unit) -> Int64 is 0 end function"
        , ""
        , "function bumped (n :: Int64) -> Pair Bool Int64 is if n < 1000 && n >= 0 then Pair record{first = true, second = prelude.Int64 (n + 1)} else Pair record{first = false, second = n} end if end function"
        , "function totalOf (n :: Int64) -> Pair Int64 Int64 is Pair record{ first = n , second = n} end function"
        , ""
        , "handler counting for Counter with state n :: Int64 start start unitValue is"
        , "  operation bump by bumped end operation"
        , "  operation total by totalOf end operation"
        , "end handler"
        , "handler branching for Counter with state n :: Int64 start 0 is"
        , "  operation bump is if n < 1000 && n >= 0 then (~n := prelude.Int64 (n + 1); true) else false end if end operation"
        , "  operation total is n end operation"
        , "end handler"
        , "law \"|bumps count| using counting is definition : (bump; bump; total) = 2 end definition end law\n"
        , ""
        , "law \"|branches count| using branching is definition : (bump; bump; total) = 2 end definition end law\n"
        , "" ]
        `shouldSatisfy` isRight
  describe "prelude helpers in ability laws" $
    it "rewrites isRight inside an ability's laws" $
      program (unlines
        [ "unit gaps.railway"
         ++ "\n", ""
        , "type E is one of | Bad end type\n"
        , "ability Store is"
        , "  get :: Int32 -> Either E Int32"
        , "laws"
        , "  law \"|get succeeds| is definition : for all (x :: Int32) => prelude.isRight (get x) = true end for all end definition end law"
        , "\nend laws"
        , "end ability"
        , "handler ok for Store is  operation get x is Right x end operation end handler"
        , "\nend unit" ])
        `shouldSatisfy` isRight
  describe "sequences and bounded arithmetic" $ do
    it "joins, slices, indexes and encodes" $
      evaluated
        [ "law \"|sequences| is definition :"
        , "  \"a\" ++ \"b\" = \"ab\" and prelude.slice 1 3 \"kafka\" = \"af\" and prelude.at 1 [10, 20] = Present 20"
        , "    and prelude.range 0 3 = [0, 1, 2] and prelude.utf8 \"é\" = prelude.bytesOf [195, 169]"
        , "    and prelude.textOf 42 = \"42\" and prelude.join \", \" [\"a\", \"b\"] = \"a, b\""
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "splits, trims and divides a text into words and lines" $
      evaluated
        [ "law \"|pieces| is definition :"
        , "  prelude.split \",\" \"a,,b,\" = [\"a\", \"\", \"b\", \"\"] and prelude.split \"\" \"ab\" = [\"ab\"]"
        , "    and prelude.split \"ab\" \"cabab\" = [\"c\", \"\", \"\"] and prelude.split \",\" \"\" = [\"\"]"
        , "    and prelude.trim \" \\t a b\\n\" = \"a b\" and prelude.trim \"   \" = \"\""
        , "    and prelude.words \" one  two\\tthree\\n\" = [\"one\", \"two\", \"three\"] and prelude.words \"  \" = []"
        , "    and prelude.lines \"a\\n\\nb\\n\" = [\"a\", \"\", \"b\"] and prelude.lines \"a\\nb\" = [\"a\", \"b\"]"
        , "    and prelude.lines \"\" = [] and prelude.lines \"\\n\" = [\"\"]"
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "maps a function over a list and keeps the accepted elements" $
      evaluated
        [ "function double (n :: Integer) -> Integer is n * 2 end function"
        , "function isEven (n :: Integer) -> Bool is prelude.rem n 2 = 0 end function"
        , "function scaled (factor :: Integer) (n :: Integer) -> Integer is factor * n end function"
        , "law \"|mapping| is definition :"
        , "  prelude.map double [1, 2, 3] = [2, 4, 6] and prelude.map (scaled 3) [1, 2] = [3, 6]"
        , "    and prelude.filter isEven [1, 2, 3, 4] = [2, 4] and prelude.filter isEven [1] = []"
        , "    and prelude.map prelude.length (prelude.words \"one three\") = [3, 5]"
        , "    and (double <$> [4]) = [8]"
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "keeps map over an Either as the map of its success value" $
      evaluated
        [ "function double (n :: Integer) -> Integer is n * 2 end function"
        , "function half (n :: Integer) -> Either Text Integer is"
        , "  if prelude.rem n 2 = 0 then Right (prelude.quot n 2) else Left \"odd\" end if end function"
        , "law \"|either| is definition :"
        , "  prelude.map double (half 4) = Right 4 and prelude.map double (half 3) = Left \"odd\""
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "admits a definition that maps itself over the children of its argument" $
      evaluated
        [ "type Item is a record{ label :: Text, children :: List Item } end type"
        , "function total (xs :: List Integer) -> Integer is"
        , "  first matching case of xs: when Nil then 0 when Cons x rest then x + total rest end case end function"
        , "function size (item :: Item) -> Integer is"
        , "  first matching case of item: when record{children = children} then 1 + total (prelude.map size children) end case end function"
        , "law \"|size| is definition :"
        , "  size (Item record{label = \"a\", children = [Item record{label = \"b\", children = []}]}) = 2"
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "defines one function over every type map works on" $
      evaluated
        [ "function double (n :: Integer) -> Integer is n * 2 end function"
        , "function twice (values :: m Integer) -> m Integer requires Mappable m is"
        , "  prelude.map double (prelude.map double values) end function"
        , "function half (n :: Integer) -> Either Text Integer is"
        , "  if prelude.rem n 2 = 0 then Right (prelude.quot n 2) else Left \"odd\" end if end function"
        , "law \"|generic| is definition :"
        , "  twice [1, 2] = [4, 8] and twice (half 2) = Right 4 and twice (half 3) = Left \"odd\""
        , "end definition end law" ]
        `shouldSatisfy` isRight
    it "requires the Mappable capability of a type constructor variable" $
      evaluated
        [ "function double (n :: Integer) -> Integer is n * 2 end function"
        , "function twice (values :: m Integer) -> m Integer is prelude.map double values end function"
        , "law \"|generic| is definition : twice [1] = [2] end definition end law" ]
        `shouldSatisfy` isLeft
    it "rejects a type that is neither a List nor an Either for a Mappable variable" $
      evaluated
        [ "function double (n :: Integer) -> Integer is n * 2 end function"
        , "function twice (values :: m Integer) -> m Integer requires Mappable m is prelude.map double values end function"
        , "law \"|generic| is definition : twice (prelude.at 0 [1]) = Present 2 end definition end law" ]
        `shouldSatisfy` isLeft
    it "refutes a filter that keeps a rejected element" $
      evaluated
        [ "function isEven (n :: Integer) -> Bool is prelude.rem n 2 = 0 end function"
        , "law \"|wrong| is definition : prelude.filter isEven [1, 2] = [1, 2] end definition end law" ]
        `shouldSatisfy` isLeft
    it "encodes a text as UTF-16, so a law can count what a UTF-16 host counts" $ do
      evaluated
        [ "law \"|units| is definition :"
        , "  prelude.utf16 \"a\\128512\" = utf16([97, 55357, 56832])"
        , "    and prelude.length (prelude.utf16 \"a\\128512\") = 3 and prelude.length \"a\\128512\" = 2"
        , "    and prelude.utf16 \"\" = utf16([]) and prelude.length (prelude.utf16 \"\\65535\") = 1"
        , "end definition end law" ]
        `shouldSatisfy` isRight
      evaluated
        [ "law \"|never fewer units than code points| is definition : for all (text :: Text) =>"
        , "  prelude.length (prelude.utf16 text) >= prelude.length text end for all end definition end law" ]
        `shouldSatisfy` isRight
      evaluated [ "law \"|wrong| is definition : prelude.length (prelude.utf16 \"\\128512\") = 1 end definition end law" ]
        `shouldSatisfy` isLeft
    it "tests Unicode white space and trims ASCII controls, named for what they do" $ do
      evaluated
        [ "law \"|host text| is definition :"
        , "  prelude.isUnicodeWhitespace \" \\t\\n\\133\\160\\12288\" and prelude.isUnicodeWhitespace \"\""
        , "    and not prelude.isUnicodeWhitespace \" a \" and not prelude.isUnicodeWhitespace \"\\31\""
        , "    and prelude.trimAsciiControl \"\\0\\31 a\\tb \\n\" = \"a\\tb\" and prelude.trimAsciiControl \" \\t \" = \"\""
        , "    and prelude.trimAsciiControl \"\\160a\\160\" = \"\\160a\\160\" and prelude.trim \"\\160a\\160\" = \"a\""
        , "end definition end law" ]
        `shouldSatisfy` isRight
      evaluated
        [ "law \"|blank| is definition : for all (text :: Text) =>"
        , "  prelude.isUnicodeWhitespace text = (prelude.trim text == \"\") end for all end definition end law" ]
        `shouldSatisfy` isRight
      evaluated [ "law \"|wrong| is definition : prelude.trimAsciiControl \"\\160a\" = \"a\" end definition end law" ]
        `shouldSatisfy` isLeft
    it "joins the pieces of a split back into the text" $
      evaluated
        [ "law \"|inverse| is definition : for all (separator :: Text) (text :: Text) =>"
        , "  prelude.join separator (prelude.split separator text) = text end for all end definition end law" ]
        `shouldSatisfy` isRight
    it "refutes a split that drops an empty piece" $
      evaluated [ "law \"|wrong| is definition : prelude.split \",\" \"a,\" = [\"a\"] end definition end law" ]
        `shouldSatisfy` isLeft
    it "refutes a false sequence law" $
      evaluated [ "law \"|wrong| is definition : prelude.slice 0 2 \"abc\" = \"abc\" end definition end law" ]
        `shouldSatisfy` isLeft
    it "wraps, saturates and bounds into the type the context wants" $
      evaluated
        [ "function next (e :: Int16) -> Int16 is prelude.wrapping (e + 1) end function\n"
        , "function up (l :: UInt8) -> UInt8 is prelude.saturating (l + 10) end function\n"
        , "function sum (a :: Int32) (b :: Int32) -> Maybe Int32 is prelude.bounded (a + b) end function\n"
        , "law \"|bounded| is definition : next 32767 = -32768 and up 250 = 255 and sum 2147483647 1 = Absent and sum 1 2 = Present 3 end definition end law" ]
        `shouldSatisfy` isRight
  describe "totality" $ do
    it "accepts recursion that counts an integer down or up to a bound" $
      program (unlines
        [ "unit gaps.recursion"
         ++ "\n", ""
        , "function down (n :: Whole) -> List Whole is if n = 0 then [] else Cons n (down (n - 1)) end if end function\n"
        , "function up (i :: Int32) (n :: Int32) -> List Int32 is if i >= n || i < 0 then [] else Cons i (up (prelude.Int32 (i + 1)) n) end if end function\n"
        , "\nend unit" ])
        `shouldSatisfy` isRight
    it "rejects recursion that moves away from every bound" $
      program (unlines
        [ "unit gaps.forever"
         ++ "\n", ""
        , "function grow (n :: Integer) -> List Integer is if n = 0 then [] else Cons n (grow (n + 1)) end if end function\n"
        , "\nend unit" ])
        `shouldSatisfy` failsWith "no integer argument moves strictly toward a bound"
    it "uses guards on lengths, call results and remainders" $
      program (unlines
        [ "unit gaps.facts"
         ++ "\n", ""
        , "function dec (n :: Int32) -> Int32 is if n > Int32.min then prelude.Int32 (n - 1) else n end if end function\n"
        , "function clip (xs :: List Int32) -> Int32 is if prelude.length xs <= 100 then prelude.Int32 (prelude.length xs) else 100 end if end function\n"
        , "function clip2 (n :: Int32) -> Int32 is let m = dec n in if m >= 1 then prelude.Int32 (m - 1) else 0 end if end let  end function"
        , "function owner (p :: Int32) (k :: Int32) -> Int32 is if k >= 1 && p >= 0 then prelude.Int32 (prelude.rem p k) else 0 end if end function\n"
        , "\nend unit" ])
        `shouldSatisfy` isRight
  describe "generation" $ do
    it "samples texts a regex matches" $ do
      let Right regex = parseRegex "[a-zA-Z0-9._-]+"
          samples = regexSamples 24 regex
      length samples `shouldSatisfy` (> 10)
      samples `shouldSatisfy` all (regexMatches regex . map fromEnum)
    it "gives a text refined through a definition regex hints" $ do
      plan <- either (\ds -> fail (show ds)) pure (program (unlines
        [ "unit gaps.regex"
         ++ "\n", ""
        , "function valid (name :: Text) -> Bool is let n = prelude.length name in n >= 1 && name matches regex \"[a-z]+\" end let  end function"
        , "law \"|named| is definition : for all (t :: Text where valid t) => prelude.length t >= 1 end for all end definition end law"
        , "\nend unit" ])
        >>= planTesting)
      files <- either (\ds -> fail (show ds)) pure (emitPlan "python" plan)
      let tests = [artifactContent f | f <- files, "test_gaps_regex_lawspec.py" `isSuffixOf` artifactPath f]
          boundaries = concat [boundaryCases property | unit <- plannedUnits plan,
            C.idText (C.unitId (plannedUnit unit)) == "gaps.regex", property <- plannedProperties unit]
      -- The regex hint must remain an actual planned case and be carried as
      -- a Python value, whether the target writes bindings or a case table.
      boundaries `shouldContain` [[Value.ScalarValue (SSequence "Text" [fromEnum 'a'])]]
      tests `shouldSatisfy` any ("\"a\"" `isInfixOf`)
    it "mixes regex hints into laws that also draw records" $ do
      let source = unlines
            [ "unit gaps.mixed"
             ++ "\n", ""
            , "type Box is a record{  size :: Int32} end type\n"
            , "function valid (name :: Text) -> Bool is name matches regex \"id-[0-9]{3}\" end function\n"
            , "law \"|boxed| is definition : for all (b :: Box) (t :: Text where valid t) => valid t && b.size = b.size end for all end definition end law"
            , "\nend unit" ]
          emitted target = either (\ds -> fail (show ds)) pure (program source >>= planTesting >>= emitPlan target)
          -- Whitespace aside, so the checks do not depend on layout.
          contents files = filter (`notElem` (" \n" :: String)) (concatMap artifactContent files)
      python <- contents <$> emitted "python"
      python `shouldSatisfy` ("st.sampled_from((lambdasymbols:" `isInfixOf`)
      go <- contents <$> emitted "go"
      go `shouldSatisfy` ("rapid.OneOf(rapid.SampledFrom" `isInfixOf`)
      kotlin <- contents <$> emitted "kotlin"
      kotlin `shouldSatisfy` ("lawspecChoice(Arb.element(run{" `isInfixOf`)
      haskell <- contents <$> emitted "haskell"
      haskell `shouldSatisfy` ("Gen.choice[Gen.element" `isInfixOf`)
      java <- contents <$> emitted "java"
      java `shouldSatisfy` ("Generator.<Value>anyOf(Generator.<Value>sampledFrom" `isInfixOf`)
  describe "Python packages" $
    it "makes a unit with units inside it its package's __init__.py" $ do
      files <- either (\ds -> fail (show ds)) pure (programs
        [ ("a.lawspec", "unit gaps.pkg\nimport gaps.pkg.sub as sub\nfunction twice (x :: Int32) -> Integer is sub.base x * 2 end function\nend unit\n")
        , ("b.lawspec", "unit gaps.pkg.sub\n\nfunction base (x :: Int32) -> Int64 is prelude.Int64 x end function\nend unit\n") ]
        >>= planTesting >>= emitPlan "python")
      map artifactPath files `shouldSatisfy` (\ps -> "src/lawspec_definitions/gaps/pkg/__init__.py" `elem` ps && "src/lawspec_definitions/gaps/pkg/sub.py" `elem` ps)
  describe "the gaps LawTwin's contracts and importer found next" $ do
    it "brings bounded arithmetic with an import's copies (20)" $
      programs
        [ ("a.lawspec", "unit gaps.inner\n\nfunction bump (x :: Int64) -> Int64 is prelude.saturating (x + 1) end function\nend unit\n")
        , ("b.lawspec", "unit gaps.outer\nimport gaps.inner as inner\nfunction twice (x :: Int64) -> Int64 is inner.bump (inner.bump x) end function\nend unit\n") ]
        `shouldSatisfy` isRight
    it "generates Java and Kotlin for a field named record (21)" $ do
      let source = "unit gaps.rec\n\ntype Fetched is a record{  record :: Int64} end type\nfunction at (f :: Fetched) -> Int64 is f.record end function\nend unit\n"
      mapM_ (\target -> (program source >>= planTesting >>= emitPlan target) `shouldSatisfy` isRight) ["java", "kotlin"]
    it "proves a regex field through a record update (23)" $
      program (unlines
        [ "unit gaps.pet"
         ++ "\n", ""
        , "type Pet is a record{  id :: Maybe Int64 name :: (v :: Text where v matches regex \"[a-z]+\")} end type\n"
        , "function withId (body :: Pet) (key :: Int64) -> Pet is body with id = Present key end function\n"
        , "\nend unit" ])
        `shouldSatisfy` isRight
    it "takes a failing row from a signature that never raises (24)" $
      program (unlines
        [ "unit gaps.by"
        , ""
        , "type Refusal is one of | Negative end type\n"
        , "procedure peek (total :: Int64) -> Pair Int64 Int64 fails with Refusal is Pair record{ first = total , second = total} end procedure\n"
        , "ability Counter is"
        , "  current :: Int64 fails with Refusal"
        , "end ability"
        , "handler tally for Counter with state total :: Int64 start 0 is"
        , "  operation current by peek end operation"
        , "end handler"
        , "end unit" ])
        `shouldSatisfy` isRight
    it "lets a field refinement call a checked definition (25)" $
      program (unlines
        [ "unit gaps.tag"
         ++ "\n", ""
        , "function validName (name :: Text) -> Bool is name matches regex \"[a-z]+\" end function\n"
        , "type Tag is a record{  label :: (v :: Text where validName v)} end type\n"
        , "law \"|a tag keeps its label| is definition : for all (t :: Tag) => validName t.label = true end for all end definition end law"
        , "\nend unit" ])
        `shouldSatisfy` isRight
    it "names a spec handler apart from the ability it is named like (26)" $ do
      files <- either (\ds -> fail (show ds)) pure (program (unlines
        [ "unit gaps.counter"
         ++ "\n", ""
        , "ability Counter is"
        , "  add :: Int64 -> Int64"
        , "end ability"
        , "handler counter for Counter is"
        , "   operation add n is n end operation"
        , "end handler"
        , "\nend unit" ]) >>= planTesting >>= emitPlan "rust")
      concatMap artifactContent files `shouldSatisfy` isInfixOf "pub struct CounterSpec"
  describe "example inputs built by checked definitions (ref:DEC-examples-pin-laws)" $ do
    let consumers example = unlines
          [ "unit gaps.inputs"
          , "type Consumer is a record{ name of type Text offerCode of type Maybe Text retries of type Integer } end type"
          , "function usualConsumer (ignored :: Unit) -> Consumer is Consumer record{name = \"ada\", offerCode = Absent, retries = 3} end function"
          , "function hasOffer (consumer :: Consumer) -> Bool is"
          , "  first matching case of consumer.offerCode : when Absent then false when Present code then prelude.length code > 0 end case"
          , "end function"
          , "native :: Consumer -> Consumer"
          , "law \"|offers| is"
          , "  definition : for all (consumer :: Consumer) (limit :: Integer) => consumer.offerCode = Present \"\" implies hasOffer consumer = false end for all end definition"
          , example
          , "end law"
          , "end unit" ]
        bindingsOf source = [ (C.exampleName example, map snd (C.exampleBindings example))
                            | Right compiled <- [program source], unit <- C.programUnits compiled
                            , property <- C.unitProperties unit, example <- C.propertyExamples property ]
    it "evaluates a call and a record update to the closed value a literal would give" $ do
      let computed = consumers (unlines
            [ "  example \"|empty code| :"
            , "    consumer = usualConsumer () with offerCode = Present \"\""
            , "    limit = 3"
            , "    expect hasOffer consumer = false"
            , "  end example" ])
          literal = consumers (unlines
            [ "  example \"|empty code| :"
            , "    consumer = Consumer record{name = \"ada\", offerCode = Present \"\", retries = 3}"
            , "    limit = 3"
            , "    expect hasOffer consumer = false"
            , "  end example" ])
      program computed `shouldSatisfy` isRight
      let placed = C.GeneratedFrom (C.Id "")
          unplaced expression = C.mapChildren unplaced expression{C.expressionOrigin = placed}
      map (map unplaced . snd) (bindingsOf computed) `shouldBe` map (map unplaced . snd) (bindingsOf literal)
      all (all C.isConcrete . snd) (bindingsOf computed) `shouldBe` True
      (program computed >>= planTesting >>= emitPlan "java") `shouldSatisfy` isRight
      (program computed >>= planTesting >>= emitPlan "javascript") `shouldSatisfy` isRight
    it "ends a computed input at the next binding, and takes later bindings in any form" $
      program (consumers (unlines
        [ "  example \"|two computed| :"
        , "    limit = prelude.length [1, 2, 3]"
        , "    consumer = (usualConsumer ()"
        , "      with offerCode = Present \"\", retries = 4)"
        , "    expect hasOffer consumer = false"
        , "    expect consumer.retries = 4"
        , "  end example" ])) `shouldSatisfy` isRight
    it "rejects an input that calls an adapter, reads another input or cannot be typed" $ do
      let example binding = consumers (unlines
            [ "  example \"|bad| :", "    limit = 3", "    consumer = " ++ binding, "    expect hasOffer consumer = false", "  end example" ])
      program (example "native (usualConsumer ())") `shouldSatisfy` failsWith "bad"
      program (example "usualConsumer () with retries = limit") `shouldSatisfy` failsWith "unknown value: limit"
      program (example "usualConsumer () with retries = \"three\"") `shouldSatisfy` isLeft
    it "keeps expected results literal" $
      program (consumers (unlines
        [ "  example \"|computed answer| :", "    limit = 3", "    consumer = usualConsumer ()"
        , "    expect consumer = usualConsumer ()", "  end example" ])) `shouldSatisfy` isLeft
  describe "failures that name a law's inputs" $
    it "wraps each Java and JavaScript case so a failure ends with its inputs by name" $ do
      let source = unlines
            [ "unit gaps.named"
            , "function shorter (userId :: Text) (limit :: Integer) -> Bool is prelude.length userId <= limit end function"
            , "law \"|ids are short| is"
            , "  definition : for all (userId :: Text) (limit :: Integer) => shorter userId limit = true end for all end definition"
            , "end law"
            , "end unit" ]
          emitted target = either (\ds -> fail (show ds)) (pure . concatMap artifactContent)
            (program source >>= planTesting >>= emitPlan target)
      java <- emitted "java"
      java `shouldSatisfy` isInfixOf "LawSpecRuntime.withInputs(failure, new String[] {\"userId\", \"limit\"}, values)"
      javascript <- emitted "javascript"
      javascript `shouldSatisfy` isInfixOf "ls.withInputs(caseFailure, ['userId', 'limit'], [userId, limit])"
