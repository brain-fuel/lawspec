---
id: lawspec.how-to.targets.python
kind: how-to
title: Set up Python
---
# Set up Python

## Requirements

- Python 3.13 or later. The runtime checks recognize 3.13 and 3.14.
- pytest 8.4.x and Hypothesis 6.x (6.135.26 or later). The generated `pyproject.toml` asks for pytest `>=8.4.2,<8.5` and Hypothesis `>=6.135.26,<7`.

## Create the project

```sh
npx lawspec init --target python
npx lawspec generate
.venv/bin/python -m pytest
```

In a directory without build files, `init` creates a `pyproject.toml` with
`requires-python = ">=3.13"`, a `test` extra with pytest and Hypothesis, and
pytest settings `pythonpath = ["src"]` and `testpaths = ["tests"]`.

`init` creates a virtual environment in `.venv` with the first Python 3.13 or
later on `PATH`, installs the `test` extra into it and sets the target's
`python` field in `lawspec.edn` to `.venv/bin/python`. `doctor` and the printed
test command use that field. To use another interpreter, set the field yourself
and install the test dependencies with
`<interpreter> -m pip install -e ".[test]"`; `init` leaves a `python` field that
is already set alone.

## Layout

| Files | Directory |
| --- | --- |
| Adapters (yours): one module per unit, such as `example/atoi_codec.py` | `src` |
| `lawspec_runtime.py`, `lawspec_data.py`, `lawspec_schema.py` | `src` |
| Checked definitions: `lawspec_definitions/`, `lawspec_definition_bodies.py` | `src` |
| Tests and `lawspec_data_strategies.py` | `tests` |

With a custom `sourceDir` or `testDir`, update pytest's `pythonpath` and
`testpaths` to match. Unit names cannot shadow the generated support modules.
A unit whose name begins another unit's (`shop.tax` beside `shop.tax.rates`)
is its package's `__init__.py`: `shop/tax/__init__.py`, beside
`shop/tax/rates.py`, in `src`, `lawspec_definitions` and `lawspec_abilities`
alike.

## Native representations

| LawSpec | Python |
| --- | --- |
| Integers, `CodePoint`, `CodeUnit16` | `int` (never `bool`) |
| `Bool` | `bool` |
| `Text`, `Char` | `str` |
| `Bytes` | `bytes` |
| `Decimal`, `Rational` | `Decimal`, `Fraction` |
| `Duration` | `datetime.timedelta` of whole microseconds |
| `Float32`, `Float64` | `float` |
| `Complex64`, `Complex128` | `complex` |
| `List a` | `list[A]` |
| `Maybe a` | `lawspec_schema.Maybe[A]`, with `Absent` and `Present` variants |
| `Either a b` | `lawspec_schema.Either[A, B]`, with `Left` and `Right` variants |
| Products and sums | Named generic dataclasses in `lawspec_data` |
| `Nullable a`, `Optional a` | Tagged `lawspec_runtime.Presence` values |
| `Symbol`, `Unit`, `Null`, `Undefined`, raw text | `Symbol`, absence and `Raw` support values |

An adapter whose result is the abstract `Integer` returns any `int`.

`Absent()` differs from `Present(Absent())`, and `Left(value)` from
`Right(value)`. These algebraic variants are separate from the interoperability
states of `Nullable`, `Optional`, `Null` and `Undefined`.

A declaration such as:

```lawspec fragment
type Tree (a :: Type) is one of
  Leaf  of type a
  Branch  of type List (Tree a)
end type
```

produces a generic `Tree` base with `TreeLeaf` and `TreeBranch` dataclasses. A
product, a record or wrapper, is a single dataclass named after the
type: `type Pair is Pair first :: Int8 second :: Int8 end` produces `Pair`.
When names collide across units, the compiler qualifies them; the emitted
declarations and adapter annotations are authoritative. Match on the variants
natively:

```python
import lawspec_data as data


def count_leaves(tree: data.Tree[int]) -> int:
    match tree:
        case data.TreeLeaf():
            return 1
        case data.TreeBranch(children=children):
            return sum(count_leaves(child) for child in children)
    raise TypeError("unknown Tree variant")
```

Classes are frozen and use slots. Containers are copied at adapter boundaries,
so mutating a list in one place cannot change another use of the same test
input. Generated dataclasses do not use Python field equality; LawSpec equality
is schema-directed.

Generated calls validate every argument and result. Diagnostics name
constructor fields and list indices. Checks distinguish `bool` from integers,
enforce ranges under the selected `machineBits`, reject invalid text, and
preserve raw code units, code points and bytes. Python integers have no native
machine width, so the profile is enforced by validation.

## Checked definitions

```lawspec
unit example.total

function increment (x :: Int8) -> Integer is x + 1 end function
end unit
```

```python
from lawspec_definitions.example import total

symbols = {}
assert total.increment(symbols, 127) == 128
```

The first argument is the Symbol context shared within one example. Errors
name the definition. Definition modules have no pytest or Hypothesis
dependency. Decimal arithmetic is exact and ignores Python's decimal context.

## Generation and shrinking

Tests use Hypothesis strategies, composed for tuples, alternatives, lists and
dependent inputs. Shrinking is Hypothesis's own and keeps values within their
domain and size budget.

## Formatting

Output is what `ruff format` writes with its default settings: four-space
indentation, 88 columns, double quotes unless single quotes need fewer
escapes, and two blank lines between top-level definitions. LawSpec lays it
out itself, so generation needs no formatter, and LawSpec's own acceptance
checks every generated project with `ruff format --check`. `--minify` allows
a compact layout that keeps Python's required indentation.

## Names

Generated code uses the specification's names. Locals keep their source
names; a checked definition is a function named after it in snake case
(`feeModel` is `fee_model`), with `_2` only when two would share a name. A
test is named after its law and example:
`test_normalizers_agree__spaces_become_hyphens_punctuation_is_preserved`, and
`__boundary_1`, `__property`. An anonymous record is a class named from where
it is used: the payload of a `Declined` case is `DeclinedDetails`. Each test
and definition has a comment linking it to its source line, and text is
written as Python string literals.
