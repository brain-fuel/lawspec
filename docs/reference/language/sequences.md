---
id: lawspec.reference.language.sequences
kind: reference
title: Sequences
---
# Sequences

`Text`, `Bytes` and `List` are sequences. Code joins them, takes parts of
them, reads items by index, and turns octets and texts into each other.

```lawspec
unit guide.sequences

-- Kafka's member ids: a client id and a counter.
function memberId (client :: Text) (n :: Int32) -> Text is client ++ "-" ++
  prelude.textOf n end function

-- The octets of a key, summed.
function checksum (key :: Bytes) -> Integer is total (prelude.octets key)
end function

function total (xs :: List UInt8) -> Integer is
  first matching case of xs :
    when Nil then 0
    when Cons o rest then o + total rest
  end case
end function

law "|sequences| is
  definition :
    memberId "consumer" 3 = "consumer-3"
    and checksum (prelude.utf8 "ab") = 195
    and prelude.slice 1 3 "kafka" = "af"
    and prelude.at 1 [10, 20, 30] = Present 20
    and prelude.range 0 3 = [0, 1, 2]
  end definition
end law
end unit
```

| Operation | Gives |
| --- | --- |
| `a ++ b`, `prelude.append a b` | `a` then `b`: two texts, two `Bytes` or two lists of one type |
| `prelude.slice from to x` | the items of `x` from index `from` up to, not including, `to` |
| `prelude.take n x`, `prelude.drop n x` | the first `n` items, and the rest |
| `prelude.at i x` | `Present item` for the item at index `i` of a list, or of `Bytes` as a `UInt8`; `Absent` outside it |
| `prelude.length x` | how many items: code points of a text, octets of `Bytes` |
| `prelude.range from to` | the integers from `from` up to, not including, `to`, of their type |
| `prelude.octets b` | the octets of `Bytes`, a `List UInt8` |
| `prelude.bytesOf xs` | `Bytes` of a `List UInt8` |
| `prelude.utf8 t` | the UTF-8 encoding of a text, as `Bytes` |
| `prelude.utf16 t` | the UTF-16 encoding of a text, as `Utf16Text`: one unit for each code point up to U+FFFF, two above it |
| `prelude.hex b` | `Bytes` written as text, two lowercase hexadecimal digits for each octet |
| `prelude.blake3 b`, `prelude.blake3Keyed key b`, `prelude.blake3DeriveKey context b` | the 32-octet BLAKE3 hash, keyed hash (under a key shown to have 32 octets) and derived key of `Bytes`; see [masking](record-rules.md#the-masks-as-functions) |
| `prelude.textOf n` | an integer, written in decimal |
| `prelude.join separator texts` | a list of texts joined, the separator between each two |
| `prelude.split separator text` | the pieces of a text between occurrences of the separator, a `List Text` |
| `prelude.trim text` | the text without white space at its start and end |
| `prelude.isUnicodeWhitespace text` | whether every code point of the text is white space; true of the empty text |
| `prelude.trimAsciiControl text` | the text without the code points up to U+0020 at its start and end |
| `prelude.words text` | the runs of a text without white space, a `List Text` |
| `prelude.lines text` | the pieces of a text between line feeds, a `List Text` |
| `prelude.map function items` | the list of `function item` for each item of a list, in order |
| `prelude.filter predicate items` | the items of a list the predicate accepts, in order |
| `prelude.foldLeft step initial items` | the items of a list folded into `initial`, first to last: each step is `step total item` |
| `prelude.foldRight step initial items` | the items of a list folded into `initial`, last to first: each step is `step item total` |
| `prelude.concat lists` | the lists of a list joined in order, as `++` would join them |

- Indices count from 0: code points of a text, octets of `Bytes`, items of a
  list.
- `slice`, `take` and `drop` are clamped to the sequence: an index before its
  start or past its end stands for the start or the end, so they never fail.
- Every operation is total, and means the same on every target.

## Pieces of a text

```lawspec
unit guide.pieces

-- A setting is a name, an equals sign and a value.
function settingName (line :: Text) -> Text is
  first matching case of prelude.split "=" line :
    when Nil then ""
    when Cons name rest then prelude.trim name
  end case
end function

law "|pieces| is
  definition :
    settingName " retries = 3" = "retries"
    and prelude.split "," "a,,b," = ["a", "", "b", ""]
    and prelude.words " one  two\tthree\n" = ["one", "two", "three"]
    and prelude.lines "a\n\nb\n" = ["a", "", "b"]
  end definition
end law
end unit
```

- `split` finds the separator from left to right and keeps empty pieces, so
  `prelude.join separator (prelude.split separator text)` is always `text`.
  An empty separator divides nothing: the result is the one text.
- `words` never gives an empty word. A text of white space only has none.
- `lines` ends a line at each line feed and gives no empty last line, so the
  empty text has no lines. A carriage return stays in its line; `trim`
  removes it.
- White space is the 25 code points of Unicode 17.0.0's `White_Space`
  property: tab to carriage return, space, U+0085, no-break space, and the
  spaces and separators U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F,
  U+205F and U+3000. Every target uses this set, not its own library's.
- A proof does not look inside these built-ins: a law about them is
  evaluated and tested, and a solver result for one is "unsupported".

### Modelling a host's trim and blank tests

Two built-ins are named for exactly what they do, for laws about code that
uses a host's own text functions. Neither is a portable `trim`; `prelude.trim`
is.

- `prelude.trimAsciiControl text` removes every code point up to U+0020 (the
  C0 controls and the space) from both ends. That is what Java's
  `String.trim()` removes. It differs from `prelude.trim`: U+0000 to U+0008
  and U+000E to U+001F go, and U+0085, the no-break space and the other
  Unicode spaces stay.
- `prelude.isUnicodeWhitespace text` holds when every code point has the
  `White_Space` property, the set `trim` and `words` use, so
  `prelude.isUnicodeWhitespace text = (prelude.trim text == "")` for every
  text. It is close to Java's `String.isBlank()` and differs on eight code
  points, because `isBlank` follows `Character.isWhitespace`: U+0085, U+00A0,
  U+2007 and U+202F are white space here and not for `isBlank`; U+001C to
  U+001F are white space for `isBlank` and not here. A law that must agree
  with `isBlank` on those states them, or restricts its inputs.

```lawspec fragment
law "|host trims| is
  definition :
    prelude.trimAsciiControl "\0\31 a\tb \n" = "a\tb"
    and prelude.trimAsciiControl "\160a\160" = "\160a\160"
    and prelude.trim "\160a\160" = "a"
    and prelude.isUnicodeWhitespace " \t\160"
    and not prelude.isUnicodeWhitespace "\31"
  end definition
end law
```

### Modelling a host's length

`prelude.length` counts the code points of a text. Java's `String.length()`,
JavaScript's `length` and .NET's `Length` count UTF-16 units, and they
differ on every code point above U+FFFF, which is two units. A law about
such a length states it with `prelude.utf16`:

```lawspec fragment
law "|host lengths| is
  definition :
    prelude.length "a\128512" = 2
    and prelude.length (prelude.utf16 "a\128512") = 3
    and prelude.utf16 "\128512" = utf16([55357, 56832])
  end definition
end law
```

## Mapping and filtering a list

```lawspec
unit guide.mapping

function double (n :: Integer) -> Integer is n * 2 end function

function isEven (n :: Integer) -> Bool is prelude.rem n 2 = 0 end function

function scaled (factor :: Integer) (n :: Integer) -> Integer is factor * n end function

law "|mapping and filtering| is
  definition :
    prelude.map double [1, 2, 3] = [2, 4, 6]
    and prelude.map (scaled 3) [1, 2] = [3, 6]
    and prelude.filter isEven [1, 2, 3, 4] = [2, 4]
    and prelude.map prelude.length (prelude.words "one three") = [3, 5]
  end definition
end law
end unit
```

- The function is a definition, a built-in, or either with its first
  arguments given, as for `prelude.any`. Arguments given this way are
  evaluated once, before any item.
- There is one `map`. Over a list it gives the list of results; over an
  `Either` it maps the success value, as on the
  [railway combinators](expressions-and-arithmetic.md#railway-combinators). The operand's type decides which. `f <$> xs`
  is the same `map`.
- `map` and `filter` take a `List`. Use `prelude.toList` first for another
  collection.
- A recursive definition may map itself over the parts of its argument, such
  as the children of a tree: each element is smaller than the list it is in.
- A proof does not look inside a `map` or `filter`: a law about one is
  evaluated and tested, and a solver result for one is "unsupported". The
  function's own definedness is still checked for every item.


## Folding a list

```lawspec
unit guide.folding

function add (a :: Integer) (b :: Integer) -> Integer is a + b end function

function minus (a :: Integer) (b :: Integer) -> Integer is a - b end function

function before (x :: Integer) (xs :: List Integer) -> List Integer is Cons x xs end function

law "|folding| is
  definition :
    prelude.foldLeft add 0 [1, 2, 3] = 6
    and prelude.foldLeft minus 10 [1, 2, 3] = 4
    and prelude.foldRight minus 10 [1, 2, 3] = -8
    and prelude.foldRight before [] [1, 2, 3] = [1, 2, 3]
    and prelude.concat [[1, 2], [], [3]] = [1, 2, 3]
  end definition
end law
end unit
```

- A left fold starts from the first item and gives its step the running
  result, then the item: `((10 - 1) - 2) - 3`. A right fold starts from the
  last item and gives its step the item, then the running result:
  `1 - (2 - (3 - 10))`.
- The running result may have a type other than the items'.
- An empty list gives the initial value.
- The step is written as for `prelude.map`: a definition, a built-in, or
  either with its first arguments given.
- Each target runs a fold with its own loop or fold, never by recursion.

## What the list operations mean

Each target runs `map`, `filter`, the folds, `all`, `any`, `length`, `++`
and `concat` with its own loops. What each one means is an ordinary
recursive definition in the built-in unit `lawspec.instances`:

| Operation | Definition |
| --- | --- |
| `prelude.map f xs` | `mapList f xs`; over an `Either`, `mapEither f value` |
| `prelude.filter keep xs` | `filterList keep xs` |
| `prelude.foldLeft step initial xs` | `foldLeftList step initial xs` |
| `prelude.foldRight step initial xs` | `foldRightList step initial xs` |
| `prelude.all holds xs`, `prelude.any holds xs` | `allList holds xs`, `anyList holds xs` |
| `prelude.length xs` | `lengthList xs` |
| `xs ++ ys` | `appendList xs ys` |
| `prelude.concat xss` | `concatList xss` |

```lawspec
unit guide.meaning

import lawspec.instances (filterList)

function isEven (n :: Integer) -> Bool is prelude.rem n 2 = 0 end function

law "|filter agrees with its definition| is
  definition :
    for all (xs :: List Integer) =>
      prelude.filter isEven xs = filterList isEven xs
    end for all
  end definition
end law
end unit
```

- A target's own loop is tested against the definition, on every target; it
  is not proved equal to it.

## Case folding and substring predicates

`prelude.caseFold text` applies Unicode 17.0.0 full default case folding.
It uses the pinned C and F mappings, including expansions such as `ß` to `ss`.
It excludes Turkic overrides: `I` becomes `i`, and `İ` becomes `i` followed by
a combining dot. Unlisted code points retain their value. It adds no Unicode
normalization or word boundaries. Every target uses the same checked definitions
and [pinned upstream table](../../../vendor/unicode/README.md). In a record
field's restriction, the runtime applies its own copy of the same table, on
the targets listed in
[calls in a field restriction](../refinements.md#calls-in-a-field-restriction).

`prelude.textContains whole fragment` is a checked Boolean function with the
haystack first. It supports ordinary partial application:

```lawspec
unit guide.filename

function prohibited (name of type Text) -> Bool is
  let folded = prelude.caseFold name in
    prelude.any (prelude.textContains folded) ["shit", "piss", "fuck"] end let
end function
end unit
```

The [banner filename example](../../../examples/rc1/banner-filenames.lawspec)
returns an explicit rejection before checking dimensions. A prohibited name
remains a valid `Picture` value. The companion
[tuple](../../../examples/rc1/picture-tuples.lawspec) and
[anonymous record](../../../examples/rc1/picture-records.lawspec) examples
retain the two dimension representations from examples 48 and 49.
- A fold over `Bytes` is a recursion over its octets, as `total` is above.

### Modelling Java's `equalsIgnoreCase`

`prelude.caseFold a = prelude.caseFold b` is not Java's
`a.equalsIgnoreCase(b)`. Java compares two texts of the same length code point
by code point, and two code points match when the lower case of their upper
case is equal. On JDK 25 that differs from comparing folds in exactly these
places:

| Texts | `equalsIgnoreCase` | Folds equal |
| --- | --- | --- |
| a text and the expansion of one of its characters: `ß` and `ss`, `ﬁ` and `fi`, `İ` and `i̇` (the 104 status F entries of CaseFolding.txt) | no | yes |
| `I`, `i`, `İ` (U+0130) and `ı` (U+0131) with each other | yes | only `I` with `i` |
| `ΐ` (U+0390) and `ΐ` (U+1FD3); `ΰ` (U+03B0) and `ΰ` (U+1FE3); `ﬅ` (U+FB05) and `ﬆ` (U+FB06) | no | yes |
| a letter Unicode 17.0 added and its other case: U+A7CE, U+A7D2, U+A7D4 and U+16EA0 to U+16EB8 | no (JDK 25 implements Unicode 16.0) | yes |

Everywhere else, two code points match under `equalsIgnoreCase` exactly when
their folds are equal. A law that must state Java's comparison writes it with
`prelude.caseFold` and these exceptions, one code point at a time:

```lawspec
unit guide.javacase

function javaKeptAsIs (c :: Text) -> Bool is
  c in ["\x390", "\x1FD3", "\x3B0", "\x1FE3", "\xFB05", "\xFB06", "\xA7CE", "\xA7D2", "\xA7D4",
        "\x16EA0", "\x16EA1", "\x16EA2", "\x16EA3", "\x16EA4", "\x16EA5", "\x16EA6", "\x16EA7", "\x16EA8",
        "\x16EA9", "\x16EAA", "\x16EAB", "\x16EAC", "\x16EAD", "\x16EAE", "\x16EAF", "\x16EB0", "\x16EB1",
        "\x16EB2", "\x16EB3", "\x16EB4", "\x16EB5", "\x16EB6", "\x16EB7", "\x16EB8"]
end function

function javaCaseKey (c :: Text) -> Text is
  if c in ["\x130", "\x131"] then "i"
  else (if javaKeptAsIs c then c else prelude.caseFold c end if) end if
end function

function sameCodePointAt (a :: Text) (b :: Text) (i :: Integer) -> Bool is
  javaCaseKey (prelude.slice i (i + 1) a) = javaCaseKey (prelude.slice i (i + 1) b)
end function

function javaEqualsIgnoreCase (a :: Text) (b :: Text) -> Bool is
  prelude.length a = prelude.length b
  && prelude.all (sameCodePointAt a b) (prelude.range 0 (prelude.length a))
end function

law "|as Java compares| is
  definition :
    javaEqualsIgnoreCase "bus\x131ness" "BUSINESS"
    and not (javaEqualsIgnoreCase ("stra" ++ "\xDF" ++ "e") "STRASSE")
  end definition
end law
end unit
```

No two code points that Java matches differ in UTF-16 length, so comparing
code point counts is comparing Java's lengths. The key above gives the same
classes as `Character.toLowerCase(Character.toUpperCase(c))` on JDK 25.0.4.1
for every code point, and `javaEqualsIgnoreCase` agreed with
`String.equalsIgnoreCase` on 50,000 pairs of texts drawn from those classes.
Another JDK may implement another Unicode version: the last row changes with
it. [The full example](../../../examples/specs/java_ignore_case.lawspec) has
more cases.

## Limits

- A text is read by code point; there is no operation on grapheme clusters.
- `Bytes` cannot be decoded back into a text, for now.

## The laws of the list operations

The built-in unit `lawspec.instances.laws` states the laws of the list
operations once. Each is about types and functions of which nothing is known
(elements of type `Element`; functions `first`, `second`, `accepts`,
`alsoAccepts`, `combineLeft`, `combineRight`), so a proof of one holds for
whatever type and function a spec writes in their place.

| Operations | Laws |
| --- | --- |
| map | map of the identity changes nothing; map of a composition is two maps (for a list, and for an `Either`) |
| filter | filter keeps only what is accepted; never lengthens; two filters commute; filtering what is all accepted changes nothing |
| all, any, length | all and any are dual; length is never negative |
| `++` | appending nothing changes nothing; append associates; the length of an append is the sum |
| together | map keeps the length; map, filter and all distribute over `++`; each fold of an append folds one list then the other; filter after map is map after filter |

LawSpec's own checks prove every one of these with Z3, by induction over the
list. They also test each law on sample functions over integers and text,
among them a map that sends every element to one value, steps whose result
depends on order, and a function that fails on some elements. The tests run
the list operations both as LawSpec's evaluator runs them and through the
definitions above, which are what the proofs are about. The tests add
confidence and nothing more: a law holds because it is proved.
The solver treats the types and functions as unknown only in this unit.
A handle or an adapter of your own is native, and a law over it stays
unsupported by the solver.

Your own proof by induction can assume any of these laws by name, with
`using`, and no import. See
[the harness's proof settings](harness.md#proof-settings).

