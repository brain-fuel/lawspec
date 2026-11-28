---
id: lawspec.reference.refinements
kind: reference
title: Refinements
---
# Refinements

A refinement restricts a type with a pure Boolean predicate. LawSpec checks
concrete examples against it, generates only inputs that satisfy it, and turns
refined signatures into executable contracts. Refinements on adapters are
checked by testing; they do not prove the adapter correct. Refinements on
checked definitions are proved.

## Exact integers without a storage width

`Integer` is the mathematical integers. Integer literals default to it, and
integer `+`, `-`, `*`, negation, `prelude.quot` and `prelude.rem` produce it.
Arithmetic is arbitrary-precision. Use `BigInt` when you want an
arbitrary-precision native representation specifically.

```lawspec
unit example.increment
successor :: (x :: Int8) -> (result :: Integer where result == x + 1)
end unit
```

This signature generates contract tests with no separate law. For the maximum
input, `127`, the result must be `128`; returning a wrapped `-128` fails.
`Integer` does not say which storage width the implementation uses.

An adapter whose result is `Integer` may return:

| Target | Accepted results |
| --- | --- |
| Python | `int`, but not `bool` |
| JavaScript, TypeScript | `bigint`, or a safe integral `number` |
| Java, Kotlin | Any standard signed integral wrapper or `BigInteger`, as `Number` |
| Go | Any signed or unsigned integer, or a `big.Int` value or pointer, as `any` |
| Haskell | `IntegerValue`, built with `integerValue :: Integral a => a -> IntegerValue` |
| Rust | `Integer`, built with `.into()` from any native integer |

Floating representations are rejected even when their value is integral.
`Integer` arguments use the target's arbitrary-precision integer type.

## Inline refinements

Add `where` to a quantified input, function argument or function result:

```lawspec fragment
for all (x :: Int8) (y :: Int8 where y > Int8.max - x) =>
  add x y must be x + y
end for all
```

A predicate can refer to its own value and to earlier inputs. A result
predicate can also refer to the function's named arguments. Referring to a later
input is an error. `Int8.min` and `Int8.max` are representation bounds;
machine-sized bounds follow the `machineBits` profile.

## Named refinements

A named refinement declares type parameters and value parameters separately:

```lawspec
unit guide.overflow

refinement AdditionOverflows
(T :: Type) (left :: T)
requires Integer T Bounded T is
(right :: T where left + right > T.max)
end refinement

add :: (x :: Int8)
-> (y :: AdditionOverflows Int8 x)
-> (result :: Integer where result == x + y)
end unit
```

```lawspec
unit guide.between

refinement Between
(T :: Type) (minimum :: T) (maximum :: T)
requires Ordered T is
(value :: T where minimum <= value && value <= maximum)
end refinement

refinement PositiveInt8 is (value :: Int8 where value > 0) end refinement

clamp :: (x :: Between Int8 1 10) -> PositiveInt8

law "|clamped values are positive| is
  definition :
    for all (x :: Between Int8 1 10) (y :: Int8) (z :: Int8 where z > Int8.max -
      y) => clamp x > 0 end for all
  end definition
end law
end unit
```

- Apply a refinement like a type: `(x :: Between Int8 1 10)`. Parenthesize
  compound arguments: `Between Int8 (-10) (5 + 5)`.
- Later value parameters can use earlier ones in their types. Value arguments
  must satisfy their declared domains, including refinements.
- Substitution avoids capturing names from the call site.
- Declarations can appear in any order; recursive refinements are errors.
- A refinement with no parameters, such as `PositiveInt8`, is a fixed alias.

Refinements keep their underlying native representation. They can be nested in
`Nullable` and `Optional`, where the inner predicate applies only to present
values. Type parameters range over every supported value type, including
structural types; their capabilities determine the operations available.

### Capabilities

- `Integer T` provides integer operations and entails `Eq` and `Ordered`.
- `Ordered T` covers exact real numbers and floats, with IEEE comparisons.
- `Bounded T` covers fixed and machine-sized integers. `T.min` and `T.max` are
  the representation bounds, not a tighter interval implied by a predicate.

Capabilities are checked on generic declarations and on each specialization.

## Predicates

Predicates may use pure arithmetic, comparisons, scalar constructors,
conversions, built-in helpers, and calls to checked definitions (including
generic ones, specialized to the predicate's types):

```lawspec
unit guide.nonempty

function nonempty (xs :: List a) -> Bool is
  first matching case of xs :
    when Nil then false
    when Cons head tail then true
  end case
end function

refinement Nonempty (T :: Type) is
(xs :: List T where nonempty xs)
end refinement
end unit
```

- `&&`, `||` and `!` short-circuit. Comparisons bind more tightly than `&&`,
  which binds more tightly than `||`.
- Exact and inexact values still need explicit conversions, and floats keep
  their declared precision.
- `prelude.length` counts Unicode scalars for `Text`, code points for
  `CodePointText`, UTF-16 units for `Utf16Text` and octets for `Bytes`.
- `prelude.isPresent` and `prelude.presentValue` inspect `Nullable` and
  `Optional` values. Guard extraction with `isPresent`.
- Predicates cannot call adapters.

An error while evaluating a predicate, such as division by zero, is a test
failure, not a rejected input. Branches skipped by short-circuiting are never
evaluated.

The same closed definitions are used to evaluate example inputs, constant
refinement arguments, finite domains and boundaries, and they run in the
generated predicate and contract checks on every target.

## Contracts

Every refined adapter signature becomes a standalone property. In addition,
whenever a law calls a refined adapter, the generated test:

1. checks the argument preconditions, in order;
2. calls the adapter once;
3. validates its result against the declared type;
4. checks the postconditions against that same result.

Calling a function outside its precondition is a test failure, not a discarded
example. `implies` guards in laws keep their ordinary conditional meaning; see
[guards and reach](#guards-and-reach) for what the tests report about them.

## Dependent generation and shrinking

A quantified law ranges over tuples that satisfy every predicate. For
`AdditionOverflows Int8 x`, `x = 0` has no valid `y`. The generator goes back
and chooses another `x`; it does not count the dead end as a passing test. The
valid pairs are:

```text
1 <= x <= 127
128 - x <= y <= 127
```

Integer bounds derived from linear comparisons and conjunctions drive dependent
generators; other predicates use bounded sampling. Small finite domains are
enumerated, keeping only satisfying tuples. A refinement `m x == e`, where `m` is
a linear structural measure over declared data, is solved by construction; see
[indexed families](language/indexed-families.md#generation).

A text that must match a regex is built from samples of the regex, not
filtered from random texts. Under a disjunction each side gives its own
samples, so `v matches regex "\\s*" || v matches regex "[A-Z]{3}"` draws
from both; a record field that is `unless absent` draws absent texts and
matching ones alike ([record rules](language/record-rules.md#absent-values)).

Shrinking checks refinements again, and repairs later inputs when an earlier one
changes. An overflowing counterexample can shrink to `(1, 127)` but not to
`(0, 127)`, which is outside the domain.

Generation limits are set in `lawspec.edn` or the compiler request; see
[configuration](configuration.md#generation). An exhausted search reports an
error with reproduction information; it does not prove that the domain is
empty. A domain that is statically empty, and an example outside its domain,
are compile errors.

See the [refinement examples](../../examples/specs/refinements.lawspec) for
overflow, abstract integers, dependent bounds, optional refinements, float
classification and byte lengths. The design is discussed in
[generation and shrinking](../explanation/generation-and-shrinking.md).

## Guards and reach

A law can state its condition as a guard instead of a refinement:

```lawspec fragment
for all (name :: Text) => name matches regex "[A-Za-z]{2,40}" implies claim name end for all
for all (name :: Text where name matches regex "[A-Za-z]{2,40}") => claim name end for all
```

Both are true of the same programs, but they are tested differently. A
refinement is the input's domain: every generated case, boundary case, example
and shrunk counterexample satisfies it. A guard only skips the claim. A case
that fails the guard makes the implication true and says nothing about the
claim, so a law whose guard no generated case satisfies would pass without
testing anything. ref:DEC-vacuous-outcome

LawSpec handles guards in three ways.

**Generation reads them.** A part of a guard that speaks about one directly
quantified input alone gives that input's generator the hints its refinement
would: texts a `matches regex` guard accepts and the items of `x in [a, b, c]`.
A law aimed only by its guards draws each input among those hints and unbiased
values. Comparisons are left out: unbiased generation satisfies them often.
The guard is still evaluated on every case; hints only make matching values
likely.

A refinement that says `x in c` is stronger than a hint: every value of the
input is an item of `c`. When `c` does not name `x` and calls only checked
definitions, the items of `c` are the input's complete domain. `c` may be
written out, `(key :: Text where key in ["a", "b", "c"])`, or computed from
the inputs before it, `(kind :: Kind) (stage :: Stage where stage in stagesOf
kind)`, where `stagesOf` is a mapping or a function. With every other input
finite and the product within `exhaustiveLimit`, the law is checked on every
tuple instead of sampled, also when only the `property` layer is selected:
drawing from a membership domain means drawing its items, which a random value
of the type practically never equals. Each item is still checked against the
whole refinement. Nothing of the kind is inferred from a guard, from `or`, or for
floating-point items, and a list that calls an adapter is left to sampling.

**Tests count them.** At every guard of a law's claim (each `implies` reached
through `and` and other `implies`), the generated boundary and property tests
count the cases that satisfied it. The guard's value is passed through the
counter, so the guard, and any adapter it calls, runs once per case. `lawspec
test` prints one line per guarded law:

```text
Guarded laws:
  example.vacuity::a guarded name keeps its length: 67 of 113 generated cases reached the consequence
  example.vacuity::an accepted offer is described by its code: 0 of 108 generated cases reached the consequence — VACUOUS
    Consider a harness strategy that builds values of offer the guard accepts ...
```

With several guards the count is that of the least reached one. Example tests
are not generated cases: they are not counted, and they keep their own
results. The counts are kept with each attempt in `.lawspec/results/`
(`reach`), and `lawspec evidence` shows them.

**No reached case is not a pass.** When no generated case reached the
consequence, the law's outcome is `vacuous`. It is not recorded as passed, it
runs again on the next `lawspec test`, `lawspec evidence` lists it under
`VACUOUS`, and `lawspec test` exits with status 2 when nothing failed. The
native test itself does not fail: the meaning of `implies` is unchanged.

Reach is counted on every program target. A target that did not count it
would show `reach unknown` on a guarded law's line, with whatever outcome its
tests gave; reach is never reported as measured when it was not. An
implication under a nested
quantifier or `not` is part of a searched expression and is not counted.

`lawspec advise` reports guards before any test runs; see the
[`vacuous-guard` and `adapter-guard` rules](authoring-advisories.md#guards).
To require more than one reached case, state the share with the harness's
[`cover`](language/harness.md) setting, which fails the test when it is not
met; `cover` reads checked definitions only, so it cannot measure a guard that
calls an adapter. The [vacuity examples](../../examples/specs/vacuity.lawspec)
show each form.

## Refined definitions

```lawspec
unit guide.refined_increment

function increment (x :: Int8 where x < 127)
  -> (result :: Int8 where result > x)
  is
  prelude.Int8 (x + 1)
end function
end unit
```

The arithmetic promotes to `Integer` before the explicit conversion back to
`Int8`. The compiler proves that the precondition makes the conversion safe and
that the result exceeds `x`.

- Later parameters may depend on earlier ones. Result binders must differ from
  argument names.
- Generic definitions keep their contracts through specialization.
- Every call must satisfy its callee's preconditions.
- Contracts cannot depend cyclically on their own definitions or call adapters.
- A claim the checker cannot establish is rejected.

At runtime, every target's generated entry point validates the arguments,
checks the preconditions in order, evaluates the body, validates the result and
checks the postconditions. An invalid native call fails before any unsafe
arithmetic. Definitions are proved at compile time; adapter contracts are
instead tested, because their implementations are external.

The [refined definitions example](../../examples/specs/refined_definitions.lawspec)
covers generic reciprocals, checked narrowing and dependent bounds.

### Results of helpers

A helper's proved postcondition can be used after a call: to establish a
non-zero divisor, justify a narrowing, or satisfy the next helper's
precondition.

```lawspec
unit guide.helpers

function nonzero (value :: Int8 where value != 0)
  -> (result :: Int8 where result != 0)
  is value end function

function reciprocal (value :: Int8 where value != 0) -> Rational is
  1 / nonzero value
end function
end unit
```

The checker first proves the call's preconditions (and, for recursive calls,
structural descent), and only then uses its result guarantee. Guarantees stay
within the branch or short-circuit operand where the call is evaluated. More
complex implications, such as those requiring a callee's result contract to be
unfolded, are handled conservatively and may be rejected.

## Sum payloads

`Maybe (value :: Int8 where value > 0)` admits `Absent` and positive `Present`
payloads. `Either (value :: Int8 where value > 0) Bool` checks the bound only
for `Left`. Nested sums compose, and payload predicates may refer to earlier
inputs. Finite domains keep distinct absence and variant states.

In a total definition, a `Maybe` payload fact is available in the `Present`
branch, and an `Either` fact in its own `Left` or `Right` branch.

## List payloads

`List (value :: Int8 where value > 0)` constrains every element and admits the
empty list. Lists compose with other lists, `Maybe` and `Either`. An element
predicate can refer to an earlier input:

```lawspec
unit guide.list_payloads

law "|elements exceed the earlier bound| is
  definition : for all (floor :: Int8)
      (xs :: List (value :: Int8 where value > floor)) =>
      prelude.length xs >= 0 end for all
  end definition
end law
end unit
```

Elements are checked in order, stopping at the first failure. In a total
definition matching `Cons first rest`, `first` satisfies the element predicate
and `rest` keeps the list predicate; a `Nil` branch knows only that the list is
empty. An element predicate never implies that a list is non-empty, and facts
about one list never transfer to another. A definition over
`List (value :: Int8 where value != 0)` can therefore divide by each head and
recurse on the tail.

See the [List refinement](../../examples/specs/list_refinements.lawspec) and
[List contract](../../examples/specs/list_contracts.lawspec) examples.

## Whole-value refinements on products

A refinement on a whole product can relate its fields:

```lawspec
unit guide.range

type Range is a record{  lower :: Int8 upper :: Int8} end type

function gap
  (range :: Range where first matching case of range : when Range record{ lower
      = lo , upper = hi} then hi > lo end case)
  -> Rational
  is
  first matching case of range : when Range record{ lower = lo , upper = hi}
    then 1 / (hi - lo) end case
end function
end unit
```

The field relation justifies the non-zero denominator within that branch only.

## Named data payloads

A product or sum can receive refined type arguments. The predicate applies
wherever that parameter is stored, including recursive types, list elements and
`Maybe`/`Either` payloads:

```lawspec
unit example.positive_pair

type Pair (a :: Type) (b :: Type) is a record{
  first :: a second :: b}
end type

refinement Positive is (value :: Int8 where value > 0) end refinement

function reciprocal (pair :: Pair Positive Bool) -> Rational is
  first matching case of pair :
    when Pair record{ first = first , second = second} then 1 / first
  end case
end function

law "|half| is
  definition :
    for all (pair :: Pair Positive Bool) => reciprocal pair > 0 end for all
  end definition
  example "|two| :
    pair = Pair record{ first = 2 , second = false}
    expect reciprocal pair = rational(1, 2)
  end example
end law
end unit
```

The native representation stays `Pair Int8 Bool`; the refinement adds no wrapper
type. Generators, examples, adapter contracts and definition entry points all
check the predicate, and proofs can use it.

- Free names in a type argument keep the scope where the argument was written.
  In `Pair Int8 (n :: Int8 where n > first)`, `first` is an earlier outer input,
  not the constructor field of the same name.
- Recursive payloads such as `Tree Positive` follow stored parameter positions,
  including mutual recursion and changing arguments such as `Nest (List a)`.
- A fixed `Int8` field is not constrained just because another parameter is
  instantiated as `Int8`.
- Empty and phantom storage satisfies the predicate without evaluating it.

See the [recursive refinement example](../../examples/specs/recursive_refinements.lawspec).

## Constructor field contracts

A field can be refined directly, and may refer to earlier fields:

```lawspec
unit guide.gap

type Gap is a record{
  first :: Int8 second :: (n :: Int8 where n > first)}
end type

function inverseGap (gap :: Gap) -> Rational is
  first matching case of gap : when Gap record{ first = x , second = y} then 1 /
    (y - x) end case
end function
end unit
```

Construction in a total definition must prove the field predicates; matching
makes them available in the branch. Example inputs and expected values are
checked too. Every target enforces field contracts in its generated runtime
checks and native generators. The constraints appear in the evidence as
`construction` obligations.

Each field predicate is its own obligation. The prover decides an obligation
from the facts that share a name with it, through the field's own value or a
condition over several fields. Facts about other fields do not count, so a
record's width does not limit what can be proved. The search for one
obligation may take 10000 steps. A construction whose predicate needs more
is refused with `constructor field refinement ran out of proof work before
it was decided`. That happens only when one condition joins many
alternatives over the same fields; split it into conditions over fewer
fields. Every such refusal names the constructor and the fields the predicate
reads, for example `constructor field refinement could not be proved:
guide.gap::type::Gap::Gap, field second`.

A predicate that is a match, such as one on a `Maybe` field (`when Absent
then ... when Present t then ...`), is proved branch by branch: each branch
from what is known of the same branch of the value. A validator that tests
the field with a definition made of one such match (`if shortNote d.note
then ...`) supplies that knowledge for both branches. A test of another
field, or one whose result is not known, proves nothing about this one.

Test planning filters finite constructor domains through their field
predicates, and searches combinations of field boundaries and contract literals
for larger domains. The searches have finite budgets. Exhausting one reports
that no witness was found; it never declares the domain empty.

### Calls in a field restriction

A runtime checks a field's restriction wherever a value is built, with no
definitions in scope. A call in a restriction is therefore unfolded into the
callee's body, its arguments bound first, as deep as the calls go. A field
restriction may call:

- built-in helpers, including `prelude.length`, `prelude.trim`,
  `prelude.trimAsciiControl`, `prelude.isUnicodeWhitespace`, the text
  matchers and the formats;
- `prelude.caseFold`, which every target's runtime applies from its own copy
  of the case-fold table;
- the unit's own definitions that are not recursive, and the definitions they
  call, under the same rule.

A recursive definition is refused (`the restriction on field f calls g, which
is recursive`): state the restriction on a function parameter instead, where
any checked definition may be called.

A one-of ignoring case after trimming is the usual shape:

```lawspec
unit guide.carriers

function knownCarrier (v :: Text) -> Bool is
  prelude.caseFold (prelude.trimAsciiControl v) in ["dhl", "ups", "gls"]
end function

function atMost (v :: Text) (n :: Integer) -> Bool is prelude.length v <= n
end function

type Shipment is a record{
  carrier :: (v :: Text where knownCarrier v),
  reference :: (v :: Text where atMost (prelude.trim v) 8)}
end type
end unit
```

In a restriction, `prelude.caseFold` is the runtime's own fold, applied from a
copy of the same Unicode 17.0.0 table that the `lawspec.text` unit's
definition uses. The totality audit treats the two as one function. When a
validator checks `knownCarrier` and then builds a `Shipment`, the check proves
the restriction.

Generators build such a field instead of filtering random text. When a
restriction folds case or trims, each text literal in it is also tried in
upper case, capitalised, and surrounded by the characters that the trim
removes (`"DHL"`, `" Ups\t"`, `"\0gls\31"`). These are hints. Every candidate is
still checked against the whole restriction. A restriction no hint satisfies
falls back to the bounded search and sampling above.

## Target generation limits

Each framework applies the limits in its own way:

| Target | Refinement filtering |
| --- | --- |
| Java | JetCheck `suchThat`, at most the smaller of `maxAttempts` and 100 attempts per filter; one JetCheck session per constructor-contract case |
| Kotlin | Bounded sampling up to `maxAttempts`, keeping Kotest shrink trees |
| Go | Rapid filtering, at most the smaller of `maxAttempts` and Rapid's five attempts; structural minimization uses `-rapid.shrinktime` |
| Haskell | Hedgehog: `cases` as test limit, `maxAttempts` as discard limit, `maxShrinks` as shrink limit |
| JavaScript, TypeScript | fast-check preconditions; whole-value retries bounded by `maxAttempts` |
| Rust | Proptest; `maxAttempts` bounds local and global rejection |
| Python | Hypothesis strategies |

On every target, an error while evaluating a predicate fails the property
instead of rejecting the candidate. Sampled witnesses can limit shrinking, so
the reported counterexample is not guaranteed to be the smallest.
