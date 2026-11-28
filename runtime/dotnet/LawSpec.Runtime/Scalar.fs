/// LawSpec's scalar domain on .NET. Exact arithmetic never goes through a
/// native float, and IEEE values are rounded once, from an exact ratio, to
/// nearest with ties to even. Every generated law and dynamic definition uses
/// these operations, so F# and C# agree with each other and with the other
/// targets. ref:DEC-portable-exact-arithmetic ref:ieee-754
/// ref:DEC-explicit-machine-profile
module LawSpec.Runtime.Scalar

open System
open System.Collections.Concurrent
open System.Numerics
open System.Text

let private fail code detail : 'a = Fail.raiseWith code detail

// ---------------------------------------------------------------------------
// Type keys

let private tokenize (text: string) =
    let tokens = ResizeArray<string>()
    let word = StringBuilder()

    let flush () =
        if word.Length > 0 then
            tokens.Add(word.ToString())
            word.Clear() |> ignore

    for c in text do
        match c with
        | '('
        | ')' ->
            flush ()
            tokens.Add(string c)
        | ' '
        | '\t' -> flush ()
        | c -> word.Append(c) |> ignore

    flush ()
    List.ofSeq tokens

let rec private application parts =
    match parts with
    | [ Named(name, []) ] -> Named(name, [])
    | Named(name, []) :: args when List.contains name [ "List"; "Maybe"; "Optional"; "Nullable" ] ->
        Named(name, [ application args ])
    | Named(name, []) :: args -> Named(name, args)
    | [ t ] -> t
    | _ -> fail "InvalidTypeKey" ""

let rec private parts tokens acc =
    match tokens with
    | [] -> List.rev acc, []
    | ")" :: _ -> List.rev acc, tokens
    | "(" :: rest ->
        let inner, after = parts rest []

        match after with
        | ")" :: next -> parts next (application inner :: acc)
        | _ -> fail "InvalidTypeKey" ""
    | word :: rest when word.StartsWith "$" -> parts rest (Parameter(int (word.Substring 1)) :: acc)
    | word :: rest -> parts rest (Named(word, []) :: acc)

let private typeCache = ConcurrentDictionary<string, TypeRef>()

/// The type a key names: `Either (Int8) (Text)`, `List Int8`, `Maybe (List Text)`.
/// Parentheses keep nested Either and presence arguments apart.
[<CompiledName("TypeOf")>]
let typeOf (key: string) : TypeRef =
    typeCache.GetOrAdd(
        key,
        fun key ->
            let found, rest = parts (tokenize key) []

            if not (List.isEmpty rest) then
                fail "InvalidTypeKey" key

            application found
    )

/// The key of a type, as typeOf reads it.
[<CompiledName("TypeKey")>]
let rec typeKey (t: TypeRef) =
    match t with
    | Named(name, []) -> name
    | Named(name, args) -> name + String.Join("", args |> List.map (fun a -> " (" + typeKey a + ")"))
    | Parameter i -> sprintf "$%d" i

let private nameOf (t: TypeRef) =
    match t with
    | Named(name, _) -> name
    | Parameter _ -> ""

// ---------------------------------------------------------------------------
// Integers

let private integerTypes =
    set
        [
            "Int8"
            "Int16"
            "Int32"
            "Int64"
            "UInt8"
            "UInt16"
            "UInt32"
            "UInt64"
            "IntSize"
            "UIntSize"
            "UIntPtr"
            "Integer"
            "BigInt"
            "BigUInt"
        ]

/// Whether a scalar name is one of LawSpec's integer types.
[<CompiledName("IsIntegerType")>]
let isIntegerType name = integerTypes.Contains name

let private pow2 (n: int) = BigInteger.One <<< n

let private signed (width: int) =
    Some(-(pow2 (width - 1))), Some(pow2 (width - 1) - BigInteger.One)

/// An integer type's inclusive bounds under a machine profile (32 or 64 bits).
[<CompiledName("Bounds")>]
let bounds (name: string) (bits: int) : BigInteger option * BigInteger option =
    if bits <> 32 && bits <> 64 then
        fail "InvalidMachineBits" (string bits)

    match name with
    | "Integer"
    | "BigInt" -> None, None
    | "BigUInt" -> Some BigInteger.Zero, None
    | "IntSize" -> signed bits
    | "UIntSize"
    | "UIntPtr" -> Some BigInteger.Zero, Some(pow2 bits - BigInteger.One)
    | _ when name.StartsWith "UInt" -> Some BigInteger.Zero, Some(pow2 (int (name.Substring 4)) - BigInteger.One)
    | _ when name.StartsWith "Int" -> signed (int (name.Substring 3))
    | _ -> fail "UnknownInteger" name

let private checkBounds (value: BigInteger) name bits =
    let lo, hi = bounds name bits

    let below =
        match lo with
        | Some l -> value < l
        | None -> false

    let above =
        match hi with
        | Some h -> value > h
        | None -> false

    if below || above then
        fail "IntegerOutOfRange" (sprintf "%s %O" name value)

    Int value

// ---------------------------------------------------------------------------
// Exact numbers

/// A normalized fraction.
[<CompiledName("Ratio")>]
let ratio (n: BigInteger) (d: BigInteger) =
    if d.IsZero then
        fail "InvalidRational" "zero denominator"

    let g = BigInteger.GreatestCommonDivisor(n, d)
    let s = if d.Sign < 0 then BigInteger.MinusOne else BigInteger.One
    Ratio(s * n / g, BigInteger.Abs d / g)

let private pow10 (n: int) = BigInteger.Pow(BigInteger(10), n)

let private normalized n d =
    match ratio n d with
    | Ratio(a, b) -> a, b
    | _ -> failwith "unreachable"

// IEEE layouts: fraction bits, exponent bits, bias.
let private format width =
    match width with
    | 32 -> 23, 8, 127
    | 64 -> 52, 11, 1023
    | _ -> fail "InvalidIeeeWidth" (string width)

type private Decoded =
    | Finite of sign: int * mantissa: BigInteger * exponent: int
    | Infinity of sign: int
    | NaN

let private decode width (bits: uint64) =
    let p, e, bias = format width
    let sign = int (bits >>> (width - 1)) &&& 1
    let exponent = int ((bits >>> p) &&& ((1UL <<< e) - 1UL))
    let fraction = bits &&& ((1UL <<< p) - 1UL)
    let top = (1 <<< e) - 1

    if exponent = top then
        (if fraction = 0UL then Infinity sign else NaN)
    elif exponent = 0 then
        Finite(sign, BigInteger(fraction), 1 - bias - p)
    else
        Finite(sign, BigInteger((1UL <<< p) + fraction), exponent - bias - p)

/// The exact ratio of an exact number or a finite float.
[<CompiledName("Exact")>]
let exact (value: Value) : BigInteger * BigInteger =
    match value with
    | Int n -> n, BigInteger.One
    | Ratio(n, d) -> n, d
    | Decimal(c, _) when c.IsZero -> BigInteger.Zero, BigInteger.One
    | Decimal(c, e) when e >= 0 -> c * pow10 e, BigInteger.One
    | Decimal(c, e) -> normalized c (pow10 -e)
    | Float(w, b) ->
        match decode w b with
        | Finite(sign, m, e) ->
            let signedM = if sign = 0 then m else -m

            if e >= 0 then
                signedM <<< e, BigInteger.One
            else
                normalized signedM (pow2 -e)
        | _ -> fail "NonFiniteExactConversion" ""
    | _ -> fail "ExactNumberRequired" (sprintf "%A" value)

let private isExact value =
    match value with
    | Int _
    | Ratio _
    | Decimal _ -> true
    | _ -> false

let rec private factors (n: BigInteger) (factor: BigInteger) count =
    if (n % factor).IsZero then
        factors (n / factor) factor (count + 1)
    else
        n, count

/// A decimal for an exact ratio, when its expansion terminates in base ten.
let private finiteDecimal n d =
    let rn, rd = normalized n d
    let d2, twos = factors rd (BigInteger 2) 0
    let d5, fives = factors d2 (BigInteger 5) 0

    if not d5.IsOne then
        fail "NonTerminatingDecimal" ""

    let scale = max twos fives

    Value.Decimal(
        rn
        * BigInteger.Pow(BigInteger 2, scale - twos)
        * BigInteger.Pow(BigInteger 5, scale - fives),
        -scale
    )

// ---------------------------------------------------------------------------
// IEEE floats

let private floatValue width (bits: uint64) =
    if width = 32 && bits > 0xFFFFFFFFUL then
        fail "InvalidIeeeBits" ""

    Float(width, bits)

let private zero width sign =
    Float(width, uint64 sign <<< (width - 1))

let private infinity width sign =
    let p, e, _ = format width
    Float(width, (uint64 sign <<< (width - 1)) ||| (((1UL <<< e) - 1UL) <<< p))

let private nan width =
    let p, _, _ = format width

    match infinity width 0 with
    | Float(_, inf) -> Float(width, inf ||| (1UL <<< (p - 1)))
    | _ -> failwith "unreachable"

let private floorLog2 (n: BigInteger) (d: BigInteger) =
    let guess = int (n.GetBitLength()) - int (d.GetBitLength())
    let below = if guess >= 0 then n < (d <<< guess) else (n <<< -guess) < d
    if below then guess - 1 else guess

let private roundRatio (n: BigInteger) (d: BigInteger) =
    let q = BigInteger.Divide(n, d)
    let r = n - q * d

    if BigInteger 2 * r > d || (BigInteger 2 * r = d && not q.IsEven) then
        q + BigInteger.One
    else
        q

/// The float of a width nearest an exact ratio; a zero takes the given sign.
[<CompiledName("FloatFromRatio")>]
let floatFromRatio width (n: BigInteger) (d: BigInteger) zeroSign =
    if d.IsZero then
        fail "ZeroDenominator" ""

    if n.IsZero then
        zero width zeroSign
    else
        let p, _, bias = format width
        let s = if (n.Sign < 0) <> (d.Sign < 0) then 1 else 0
        let an, ad = BigInteger.Abs n, BigInteger.Abs d
        let exponent = max (1 - bias) (floorLog2 an ad)
        let shift = p - exponent

        let mantissa =
            if shift >= 0 then
                roundRatio (an <<< shift) ad
            else
                roundRatio an (ad <<< -shift)

        let m, e =
            if mantissa >= pow2 (p + 1) then
                mantissa >>> 1, exponent + 1
            else
                mantissa, exponent

        if e > bias then
            infinity width s
        else
            let encoded = if m < pow2 p then 0UL else uint64 (e + bias)
            let fraction = uint64 (m &&& (pow2 p - BigInteger.One))
            Float(width, (uint64 s <<< (width - 1)) ||| (encoded <<< p) ||| fraction)

/// A float's class: "nan", "infinity", "zero" or "finite".
[<CompiledName("FloatClass")>]
let floatClass value =
    match value with
    | Float(w, b) ->
        match decode w b with
        | NaN -> "nan"
        | Infinity _ -> "infinity"
        | Finite(_, m, _) when m.IsZero -> "zero"
        | Finite _ -> "finite"
    | _ -> fail "FloatRequired" ""

let private floatSign value =
    match value with
    | Float(w, b) -> int (b >>> (w - 1)) &&& 1
    | _ -> 0

/// A value as a float of a width: exact numbers round once, floats keep NaN
/// and infinity and otherwise round their exact value.
[<CompiledName("ToFloat")>]
let toFloat value width =
    match value with
    | Float(w, _) when w = width -> value
    | Float(w, b) ->
        match decode w b with
        | NaN -> nan width
        | Infinity s -> infinity width s
        | _ ->
            let n, d = exact value
            floatFromRatio width n d (floatSign value)
    | _ ->
        let n, d = exact value
        floatFromRatio width n d 0

/// A .NET double as a float of a width.
[<CompiledName("FloatFromNative")>]
let floatFromNative width (value: float) =
    toFloat (Float(64, uint64 (BitConverter.DoubleToInt64Bits value))) width

/// A float32 or float64's bits as LawSpec's float of that width.
[<CompiledName("FloatFromSingle")>]
let floatFromSingle (value: float32) =
    Float(32, uint64 (BitConverter.SingleToUInt32Bits value))

[<CompiledName("FloatFromDouble")>]
let floatFromDouble (value: float) =
    Float(64, BitConverter.DoubleToUInt64Bits value)

[<CompiledName("ToSingle")>]
let toSingle value =
    match toFloat value 32 with
    | Float(_, b) -> BitConverter.UInt32BitsToSingle(uint32 b)
    | _ -> failwith "unreachable"

[<CompiledName("ToDouble")>]
let toDouble value =
    match toFloat value 64 with
    | Float(_, b) -> BitConverter.UInt64BitsToDouble b
    | _ -> failwith "unreachable"

let private negateFloat value =
    match value with
    | Float(w, b) -> Float(w, b ^^^ (1UL <<< (w - 1)))
    | _ -> value

let rec private floatOp op width a b =
    let ca, cb = floatClass a, floatClass b

    match op with
    | _ when ca = "nan" || cb = "nan" -> nan width
    | "-" -> floatOp "+" width a (negateFloat b)
    | "+" when ca = "infinity" && cb = "infinity" -> if floatSign a = floatSign b then a else nan width
    | "+" when ca = "infinity" -> a
    | "+" when cb = "infinity" -> b
    | "*" when (ca = "infinity" && cb = "zero") || (ca = "zero" && cb = "infinity") -> nan width
    | "*" when ca = "infinity" || cb = "infinity" -> infinity width (floatSign a ^^^ floatSign b)
    | "/" when ca = "infinity" && cb = "infinity" -> nan width
    | "/" when ca = "zero" && cb = "zero" -> nan width
    | "/" when ca = "infinity" -> infinity width (floatSign a ^^^ floatSign b)
    | "/" when cb = "zero" -> infinity width (floatSign a ^^^ floatSign b)
    | "/" when cb = "infinity" -> zero width (floatSign a ^^^ floatSign b)
    | _ ->
        let an, ad = exact a
        let bn, bd = exact b

        let n, d, zeroSign =
            match op with
            | "+" -> an * bd + bn * ad, ad * bd, floatSign a &&& floatSign b
            | "*" -> an * bn, ad * bd, floatSign a ^^^ floatSign b
            | "/" -> an * bd, ad * bn, floatSign a ^^^ floatSign b
            | _ -> fail "UnknownFloatOperation" op

        floatFromRatio width n d zeroSign

/// IEEE arithmetic at the wider of the two widths.
[<CompiledName("FloatBinary")>]
let floatBinary op a b =
    match a, b with
    | Float(wa, _), Float(wb, _) ->
        let w = max wa wb
        floatOp op w (toFloat a w) (toFloat b w)
    | _ -> fail "FloatRequired" op

let private order (a: BigInteger) (b: BigInteger) = compare a b |> sign

let private compareRatios (a: BigInteger, b: BigInteger) (c: BigInteger, d: BigInteger) = order (a * d) (c * b)

/// The order of two floats, or None when one is NaN.
[<CompiledName("FloatCompare")>]
let floatCompare a b : int option =
    match a, b with
    | Float(wa, ba), Float(wb, bb) ->
        match decode wa ba, decode wb bb with
        | NaN, _
        | _, NaN -> None
        | Infinity s, Infinity t when s = t -> Some 0
        | Infinity 1, _ -> Some -1
        | _, Infinity 1 -> Some 1
        | Infinity _, _ -> Some 1
        | _, Infinity _ -> Some -1
        | _ -> Some(compareRatios (exact a) (exact b))
    | _ -> fail "FloatRequired" ""

let private toComplex value width =
    match value with
    | Value.Complex(_, r, i) -> Value.Complex(width, toFloat r width, toFloat i width)
    | _ -> Value.Complex(width, toFloat value width, zero width 0)

// ---------------------------------------------------------------------------
// Text

/// Whether a string is well-formed UTF-16: no lone surrogate.
[<CompiledName("IsWellFormed")>]
let isWellFormed (text: string) =
    let mutable i = 0
    let mutable ok = true

    while ok && i < text.Length do
        let c = text.[i]

        if Char.IsHighSurrogate c then
            if i + 1 < text.Length && Char.IsLowSurrogate text.[i + 1] then
                i <- i + 2
            else
                ok <- false
        elif Char.IsLowSurrogate c then
            ok <- false
        else
            i <- i + 1

    ok

/// A text's Unicode scalar values.
[<CompiledName("CodePoints")>]
let codePoints (text: string) : int list =
    [ for rune in text.EnumerateRunes() -> rune.Value ]

let private validUnit kind (n: int) =
    match kind with
    | "Bytes" -> n >= 0 && n <= 255
    | "CodeUnit16"
    | "Utf16Text" -> n >= 0 && n <= 65535
    | "CodePoint"
    | "CodePointText" -> n >= 0 && n <= 0x10FFFF
    | _ -> n >= 0 && n <= 0x10FFFF && (n < 0xD800 || n > 0xDFFF)

let private checkedUnit kind n =
    if not (validUnit kind n) then
        fail "InvalidCharacter" kind

    n

/// The text of Unicode scalar values.
[<CompiledName("TextOf")>]
let textOfPoints (points: int seq) =
    let builder = StringBuilder()

    for p in points do
        builder.Append(Rune(checkedUnit "Text" p).ToString()) |> ignore

    builder.ToString()

/// Compare two well-formed strings by code point, which is UTF-8's byte order
/// and LawSpec's text order (String.CompareOrdinal orders by UTF-16 units).
[<CompiledName("CompareText")>]
let compareText (a: string) (b: string) =
    let fix (c: char) =
        let n = int c

        if n >= 0xD800 then
            (if n >= 0xE000 then n - 0x800 else n + 0x2000)
        else
            n

    let n = min a.Length b.Length
    let mutable i = 0
    let mutable result = 0

    while result = 0 && i < n do
        result <- compare (fix a.[i]) (fix b.[i])
        i <- i + 1

    if result <> 0 then
        sign result
    else
        compare a.Length b.Length

/// Compare two byte arrays as unsigned octets.
[<CompiledName("CompareBytes")>]
let compareBytes (a: byte[]) (b: byte[]) =
    let c = ReadOnlySpan<byte>(a).SequenceCompareTo(ReadOnlySpan<byte>(b))
    sign c

// ---------------------------------------------------------------------------
// Validation and conversion

let private floatType width =
    if width = 32 then "Float32" else "Float64"

/// Check that a value belongs to a scalar or built-in container type under a
/// machine profile, and return it.
[<CompiledName("Validate")>]
let rec validate (value: Value) (t: TypeRef) (bits: int) : Value =
    match t, value with
    | Named("Bool", []), Bool _ -> value
    | Named("Text", []), Text s ->
        (if not (isWellFormed s) then
             fail "InvalidUnicode" "")

        value
    | Named("Bytes", []), Bytes _ -> value
    | Named(("Char" | "CodePoint" | "CodeUnit16") as kind, []), Int n ->
        if n < BigInteger.Zero || n > BigInteger(0x10FFFF) then
            fail "InvalidCharacter" kind

        checkedUnit kind (int n) |> ignore
        value
    | Named(("CodePointText" | "Utf16Text") as kind, []), Raw(k, units) when k = kind ->
        units |> List.iter (checkedUnit kind >> ignore)
        value
    | Named("Decimal", []), Decimal _ -> value
    | Named("Rational", []), Ratio(n, d) -> ratio n d
    | Named("Float32", []), Float(32, _) -> value
    | Named("Float64", []), Float(64, _) -> value
    | Named("Complex64", []), Value.Complex(32, r, i) ->
        Value.Complex(32, validate r (Named("Float32", [])) bits, validate i (Named("Float32", [])) bits)
    | Named("Complex128", []), Value.Complex(64, r, i) ->
        Value.Complex(64, validate r (Named("Float64", [])) bits, validate i (Named("Float64", [])) bits)
    | Named("Symbol", []), Symbol _ -> value
    | Named("Unit", []), Unit -> value
    | Named("Null", []), Null -> value
    | Named("Undefined", []), Undefined -> value
    | Named(name, []), Int n when isIntegerType name -> checkBounds n name bits
    | Named("List", [ element ]), List items -> List(items |> List.map (fun v -> validate v element bits))
    | Named("Maybe", [ _ ]), Data("Maybe::Absent", []) -> value
    | Named("Maybe", [ inner ]), Data("Maybe::Present", [ v ]) -> Data("Maybe::Present", [ validate v inner bits ])
    | Named("Either", [ l; _ ]), Data("Either::Left", [ v ]) -> Data("Either::Left", [ validate v l bits ])
    | Named("Either", [ _; r ]), Data("Either::Right", [ v ]) -> Data("Either::Right", [ validate v r bits ])
    | Named(("Nullable" | "Optional") as kind, [ inner ]), Presence(k, present) when k = kind ->
        Presence(kind, present |> Option.map (fun v -> validate v inner bits))
    | _ -> fail "InvalidValue" (typeKey t)

/// An explicit conversion (`x :: T`): exact numbers convert exactly or fail,
/// floats round once, and anything else is validated.
[<CompiledName("Convert")>]
let rec convert (value: Value) (t: TypeRef) (bits: int) : Value =
    match t with
    | Named("Rational", []) -> exact value ||> ratio
    | Named("Decimal", []) -> exact value ||> finiteDecimal
    | Named("Float32", []) -> toFloat value 32
    | Named("Float64", []) -> toFloat value 64
    | Named("Complex64", []) -> toComplex value 32
    | Named("Complex128", []) -> toComplex value 64
    | Named(name, []) when isIntegerType name ->
        let n, d = exact value

        if not (n % d).IsZero then
            fail "FractionalConversion" name

        checkBounds (n / d) name bits
    | Named("Nullable", [ _ ]) when value = Null -> Presence("Nullable", None)
    | Named("Optional", [ _ ]) when value = Undefined -> Presence("Optional", None)
    | Named(("Nullable" | "Optional") as kind, [ inner ]) ->
        match value with
        | Presence(k, present) when k = kind -> Presence(kind, present |> Option.map (fun v -> convert v inner bits))
        | _ -> validate value t bits
    | _ -> validate value t bits

// ---------------------------------------------------------------------------
// Equality, order and arithmetic

/// LawSpec equality: structural, exact across exact numbers, and false for a
/// NaN, even inside a container.
[<CompiledName("Equal")>]
let rec equal (a: Value) (b: Value) : bool =
    match a, b with
    | Float _, Float _ -> floatCompare a b = Some 0
    | Value.Complex(_, r1, i1), Value.Complex(_, r2, i2) -> equal r1 r2 && equal i1 i2
    | Value.Complex(w, r, i), Float _ -> equal r b && equal i (zero w 0)
    | Float _, Complex _ -> equal b a
    | Symbol(x, _), Symbol(y, _) -> Object.ReferenceEquals(x, y) || x.Equals y
    | Presence(k1, Some x), Presence(k2, Some y) -> k1 = k2 && equal x y
    | Presence(k1, None), Presence(k2, None) -> k1 = k2
    | Data("lawspec.collections::type::EqSet::EqSetItems", [ List x ]),
      Data("lawspec.collections::type::EqSet::EqSetItems", [ List y ]) -> sameMembers x y
    | Data(t1, f1), Data(t2, f2) -> t1 = t2 && equalLists f1 f2
    | List x, List y -> equalLists x y
    | _ when isExact a && isExact b -> compareRatios (exact a) (exact b) = 0
    | Bytes x, Bytes y -> compareBytes x y = 0
    | Raw(k1, u1), Raw(k2, u2) -> k1 = k2 && u1 = u2
    | Handle(n1, i1), Handle(n2, i2) -> n1 = n2 && (Object.ReferenceEquals(i1, i2) || i1.Equals i2)
    | _ -> a = b

and private sameMembers xs ys =
    (xs |> List.forall (fun value -> ys |> List.exists (equal value)))
    && (ys |> List.forall (fun value -> xs |> List.exists (equal value)))

and private equalLists xs ys =
    match xs, ys with
    | [], [] -> true
    | x :: xs, y :: ys -> equal x y && equalLists xs ys
    | _ -> false

[<CompiledName("DistinctMembers")>]
let distinctMembers (items: Value list) =
    let rec loop previous values =
        match values with
        | [] -> true
        | value :: rest -> not (previous |> List.exists (equal value)) && loop (value :: previous) rest

    loop [] items

/// LawSpec's portable total order of keys. Floats, symbols and distinct
/// handles have no portable order.
[<CompiledName("Compare")>]
let rec compareValues (a: Value) (b: Value) : int =
    match a, b with
    | Bool x, Bool y -> compare x y |> sign
    | Text x, Text y -> compareText x y
    | Bytes x, Bytes y -> compareBytes x y
    | Raw(k1, x), Raw(k2, y) when k1 = k2 -> compare x y |> sign
    | Presence(k1, None), Presence(k2, None) when k1 = k2 -> 0
    | Presence(k1, None), Presence(k2, Some _) when k1 = k2 -> -1
    | Presence(k1, Some _), Presence(k2, None) when k1 = k2 -> 1
    | Presence(k1, Some x), Presence(k2, Some y) when k1 = k2 -> compareValues x y
    | Data("Maybe::Absent", []), Data("Maybe::Present", _) -> -1
    | Data("Maybe::Present", _), Data("Maybe::Absent", []) -> 1
    | Data(t1, f1), Data(t2, f2) when t1 = t2 -> compareLists f1 f2
    | Data(t1, _), Data(t2, _) -> compareText t1 t2
    | List x, List y -> compareLists x y
    | Handle(n1, i1), Handle(n2, i2) when n1 = n2 && Object.ReferenceEquals(i1, i2) -> 0
    | Unit, Unit
    | Null, Null
    | Undefined, Undefined -> 0
    | _ when isExact a && isExact b -> compareRatios (exact a) (exact b)
    | _ -> fail "NoPortableOrder" ""

and private compareLists xs ys =
    match xs, ys with
    | [], [] -> 0
    | [], _ -> -1
    | _, [] -> 1
    | x :: xs, y :: ys ->
        match compareValues x y with
        | 0 -> compareLists xs ys
        | c -> c

/// A value's negation.
[<CompiledName("Negate")>]
let rec negate value =
    match value with
    | Int n -> Int(-n)
    | Ratio(n, d) -> ratio (-n) d
    | Decimal(c, e) -> Value.Decimal(-c, e)
    | Float _ -> negateFloat value
    | Value.Complex(w, r, i) -> Value.Complex(w, negate r, negate i)
    | _ -> fail "NumberRequired" "negate"

let private inexactWidth (key: string) =
    match key with
    | "Float32"
    | "Complex64" -> 32
    | "Float64"
    | "Complex128" -> 64
    | _ -> 0

let private isComplexType (key: string) = key = "Complex64" || key = "Complex128"

let private relation op (ordering: int option) =
    match ordering with
    | None -> false
    | Some n ->
        match op with
        | "<" -> n < 0
        | "<=" -> n <= 0
        | ">" -> n > 0
        | ">=" -> n >= 0
        | _ -> fail "UnknownRelation" op

let private exactBinary op a b (ta: string) (tb: string) =
    match op, a, b with
    | "pow", Int x, Int y when y.Sign >= 0 -> Int(BigInteger.Pow(x, int y))
    | "quot", Int x, Int y when not y.IsZero -> Int(BigInteger.Divide(x, y))
    | "rem", Int x, Int y when not y.IsZero -> Int(BigInteger.Remainder(x, y))
    | _ ->
        let an, ad = exact a
        let bn, bd = exact b

        let n, d =
            match op with
            | "+" -> an * bd + bn * ad, ad * bd
            | "-" -> an * bd - bn * ad, ad * bd
            | "*" -> an * bn, ad * bd
            | "/" -> an * bd, ad * bn
            | _ -> fail "InvalidExactOperation" op

        let r = ratio n d

        if op = "/" || ta = "Rational" || tb = "Rational" then
            r
        elif ta = "Decimal" || tb = "Decimal" then
            finiteDecimal n d
        else
            match r with
            | Ratio(i, _) -> Int i
            | _ -> r

let private complexBinary op a b =
    match a, b with
    | Value.Complex(w, x, y), Value.Complex(_, u, v) ->
        let f = floatBinary

        let r, i =
            match op with
            | "+"
            | "-" -> f op x u, f op y v
            | "*" -> f "-" (f "*" x u) (f "*" y v), f "+" (f "*" x v) (f "*" y u)
            | "/" ->
                let den = f "+" (f "*" u u) (f "*" v v)
                f "/" (f "+" (f "*" x u) (f "*" y v)) den, f "/" (f "-" (f "*" y u) (f "*" x v)) den
            | _ -> fail "UnknownComplexOperation" op

        Value.Complex(w, r, i)
    | _ -> fail "ComplexRequired" op

/// A binary operator on two values of the given types (by key).
[<CompiledName("Binary")>]
let binary (op: string) (a: Value) (b: Value) (ta: string) (tb: string) : Value =
    match op with
    | "==" -> Bool(equal a b)
    | "!=" -> Bool(not (equal a b))
    | "<"
    | "<="
    | ">"
    | ">=" ->
        let ordering =
            if inexactWidth ta > 0 || inexactWidth tb > 0 then
                floatCompare a b
            else
                Some(compareValues a b)

        Bool(relation op ordering)
    | _ ->
        if (inexactWidth ta > 0) <> (inexactWidth tb > 0) then
            fail "ExactInexactMixing" op

        match max (inexactWidth ta) (inexactWidth tb) with
        | 0 -> exactBinary op a b ta tb
        | width when isComplexType ta || isComplexType tb -> complexBinary op (toComplex a width) (toComplex b width)
        | _ -> floatBinary op a b

// ---------------------------------------------------------------------------
// Helpers

let private sequenceItems value (kind: string) =
    match value with
    | List items -> items
    | Text s when kind = "Text" -> codePoints s |> List.map (BigInteger >> Int)
    | Text s -> Encoding.UTF8.GetBytes s |> Seq.map (int >> BigInteger >> Int) |> List.ofSeq
    | Bytes b -> b |> Seq.map (int >> BigInteger >> Int) |> List.ofSeq
    | _ -> fail "SequenceRequired" kind

let private sequenceLike value (kind: string) (items: Value list) =
    // Only text and bytes are made of integers; a list keeps its items.
    let ints () =
        items
        |> List.map (function
            | Int n -> int n
            | _ -> fail "SequenceRequired" kind)

    match value with
    | List _ -> List items
    | Text _ when kind = "Text" -> Text(textOfPoints (ints ()))
    | _ -> Bytes(ints () |> List.map byte |> Array.ofList)

let private bool value =
    match value with
    | Bool b -> b
    | _ -> fail "BoolRequired" ""

let private integer value =
    match value with
    | Int n -> n
    | _ -> fail "IntegerRequired" ""

let private text value =
    match value with
    | Text s -> s
    | _ -> fail "TextRequired" ""

let private clamp (n: BigInteger) (lo: BigInteger) (hi: BigInteger) =
    if n < lo then lo
    elif n > hi then hi
    else n

/// Unicode White_Space, the same set on every target.
[<CompiledName("TextWhiteSpace")>]
let textWhiteSpace (c: char) =
    let point = int c

    (point >= 0x09 && point <= 0x0D)
    || point = 0x20
    || point = 0x85
    || point = 0xA0
    || point = 0x1680
    || (point >= 0x2000 && point <= 0x200A)
    || point = 0x2028
    || point = 0x2029
    || point = 0x202F
    || point = 0x205F
    || point = 0x3000

/// The pieces between occurrences of a separator; an empty separator divides
/// nothing.
[<CompiledName("TextSplit")>]
let textSplit (separator: string) (text: string) : string list =
    if separator = "" then
        [ text ]
    else
        text.Split([| separator |], StringSplitOptions.None) |> List.ofArray

[<CompiledName("TextTrim")>]
let textTrim (text: string) : string =
    let mutable first = 0
    let mutable last = text.Length

    while first < last && textWhiteSpace text[first] do
        first <- first + 1

    while last > first && textWhiteSpace text[last - 1] do
        last <- last - 1

    text.Substring(first, last - first)

/// Whether every code point is Unicode White_Space; the empty text is.
[<CompiledName("TextIsUnicodeWhitespace")>]
let textIsUnicodeWhitespace (text: string) : bool = text |> Seq.forall textWhiteSpace

/// The text without the code points up to U+0020 at its two ends.
[<CompiledName("TextTrimAsciiControl")>]
let textTrimAsciiControl (text: string) : string =
    let mutable first = 0
    let mutable last = text.Length

    while first < last && text[first] <= '\u0020' do
        first <- first + 1

    while last > first && text[last - 1] <= '\u0020' do
        last <- last - 1

    text.Substring(first, last - first)

/// Unicode 17.0.0 full default case folding (CaseFolding.txt, statuses C and F), the
/// mapping prelude.caseFold applies: "code:folded" pairs in hex, the folded code points
/// separated by spaces. test/RestrictionCaseFoldSpec.hs checks that every runtime's
/// copy is the pinned file's. ref:DEC-restriction-case-fold
let private caseFoldTable =
    [
        "41:61;42:62;43:63;44:64;45:65;46:66;47:67;48:68;49:69;4a:6a;"
        "4b:6b;4c:6c;4d:6d;4e:6e;4f:6f;50:70;51:71;52:72;53:73;54:74;"
        "55:75;56:76;57:77;58:78;59:79;5a:7a;b5:3bc;c0:e0;c1:e1;c2:e2;"
        "c3:e3;c4:e4;c5:e5;c6:e6;c7:e7;c8:e8;c9:e9;ca:ea;cb:eb;cc:ec;"
        "cd:ed;ce:ee;cf:ef;d0:f0;d1:f1;d2:f2;d3:f3;d4:f4;d5:f5;d6:f6;"
        "d8:f8;d9:f9;da:fa;db:fb;dc:fc;dd:fd;de:fe;df:73 73;100:101;"
        "102:103;104:105;106:107;108:109;10a:10b;10c:10d;10e:10f;110:111;"
        "112:113;114:115;116:117;118:119;11a:11b;11c:11d;11e:11f;120:121;"
        "122:123;124:125;126:127;128:129;12a:12b;12c:12d;12e:12f;"
        "130:69 307;132:133;134:135;136:137;139:13a;13b:13c;13d:13e;"
        "13f:140;141:142;143:144;145:146;147:148;149:2bc 6e;14a:14b;"
        "14c:14d;14e:14f;150:151;152:153;154:155;156:157;158:159;15a:15b;"
        "15c:15d;15e:15f;160:161;162:163;164:165;166:167;168:169;16a:16b;"
        "16c:16d;16e:16f;170:171;172:173;174:175;176:177;178:ff;179:17a;"
        "17b:17c;17d:17e;17f:73;181:253;182:183;184:185;186:254;187:188;"
        "189:256;18a:257;18b:18c;18e:1dd;18f:259;190:25b;191:192;193:260;"
        "194:263;196:269;197:268;198:199;19c:26f;19d:272;19f:275;1a0:1a1;"
        "1a2:1a3;1a4:1a5;1a6:280;1a7:1a8;1a9:283;1ac:1ad;1ae:288;1af:1b0;"
        "1b1:28a;1b2:28b;1b3:1b4;1b5:1b6;1b7:292;1b8:1b9;1bc:1bd;1c4:1c6;"
        "1c5:1c6;1c7:1c9;1c8:1c9;1ca:1cc;1cb:1cc;1cd:1ce;1cf:1d0;1d1:1d2;"
        "1d3:1d4;1d5:1d6;1d7:1d8;1d9:1da;1db:1dc;1de:1df;1e0:1e1;1e2:1e3;"
        "1e4:1e5;1e6:1e7;1e8:1e9;1ea:1eb;1ec:1ed;1ee:1ef;1f0:6a 30c;"
        "1f1:1f3;1f2:1f3;1f4:1f5;1f6:195;1f7:1bf;1f8:1f9;1fa:1fb;1fc:1fd;"
        "1fe:1ff;200:201;202:203;204:205;206:207;208:209;20a:20b;20c:20d;"
        "20e:20f;210:211;212:213;214:215;216:217;218:219;21a:21b;21c:21d;"
        "21e:21f;220:19e;222:223;224:225;226:227;228:229;22a:22b;22c:22d;"
        "22e:22f;230:231;232:233;23a:2c65;23b:23c;23d:19a;23e:2c66;"
        "241:242;243:180;244:289;245:28c;246:247;248:249;24a:24b;24c:24d;"
        "24e:24f;345:3b9;370:371;372:373;376:377;37f:3f3;386:3ac;388:3ad;"
        "389:3ae;38a:3af;38c:3cc;38e:3cd;38f:3ce;390:3b9 308 301;391:3b1;"
        "392:3b2;393:3b3;394:3b4;395:3b5;396:3b6;397:3b7;398:3b8;399:3b9;"
        "39a:3ba;39b:3bb;39c:3bc;39d:3bd;39e:3be;39f:3bf;3a0:3c0;3a1:3c1;"
        "3a3:3c3;3a4:3c4;3a5:3c5;3a6:3c6;3a7:3c7;3a8:3c8;3a9:3c9;3aa:3ca;"
        "3ab:3cb;3b0:3c5 308 301;3c2:3c3;3cf:3d7;3d0:3b2;3d1:3b8;3d5:3c6;"
        "3d6:3c0;3d8:3d9;3da:3db;3dc:3dd;3de:3df;3e0:3e1;3e2:3e3;3e4:3e5;"
        "3e6:3e7;3e8:3e9;3ea:3eb;3ec:3ed;3ee:3ef;3f0:3ba;3f1:3c1;3f4:3b8;"
        "3f5:3b5;3f7:3f8;3f9:3f2;3fa:3fb;3fd:37b;3fe:37c;3ff:37d;400:450;"
        "401:451;402:452;403:453;404:454;405:455;406:456;407:457;408:458;"
        "409:459;40a:45a;40b:45b;40c:45c;40d:45d;40e:45e;40f:45f;410:430;"
        "411:431;412:432;413:433;414:434;415:435;416:436;417:437;418:438;"
        "419:439;41a:43a;41b:43b;41c:43c;41d:43d;41e:43e;41f:43f;420:440;"
        "421:441;422:442;423:443;424:444;425:445;426:446;427:447;428:448;"
        "429:449;42a:44a;42b:44b;42c:44c;42d:44d;42e:44e;42f:44f;460:461;"
        "462:463;464:465;466:467;468:469;46a:46b;46c:46d;46e:46f;470:471;"
        "472:473;474:475;476:477;478:479;47a:47b;47c:47d;47e:47f;480:481;"
        "48a:48b;48c:48d;48e:48f;490:491;492:493;494:495;496:497;498:499;"
        "49a:49b;49c:49d;49e:49f;4a0:4a1;4a2:4a3;4a4:4a5;4a6:4a7;4a8:4a9;"
        "4aa:4ab;4ac:4ad;4ae:4af;4b0:4b1;4b2:4b3;4b4:4b5;4b6:4b7;4b8:4b9;"
        "4ba:4bb;4bc:4bd;4be:4bf;4c0:4cf;4c1:4c2;4c3:4c4;4c5:4c6;4c7:4c8;"
        "4c9:4ca;4cb:4cc;4cd:4ce;4d0:4d1;4d2:4d3;4d4:4d5;4d6:4d7;4d8:4d9;"
        "4da:4db;4dc:4dd;4de:4df;4e0:4e1;4e2:4e3;4e4:4e5;4e6:4e7;4e8:4e9;"
        "4ea:4eb;4ec:4ed;4ee:4ef;4f0:4f1;4f2:4f3;4f4:4f5;4f6:4f7;4f8:4f9;"
        "4fa:4fb;4fc:4fd;4fe:4ff;500:501;502:503;504:505;506:507;508:509;"
        "50a:50b;50c:50d;50e:50f;510:511;512:513;514:515;516:517;518:519;"
        "51a:51b;51c:51d;51e:51f;520:521;522:523;524:525;526:527;528:529;"
        "52a:52b;52c:52d;52e:52f;531:561;532:562;533:563;534:564;535:565;"
        "536:566;537:567;538:568;539:569;53a:56a;53b:56b;53c:56c;53d:56d;"
        "53e:56e;53f:56f;540:570;541:571;542:572;543:573;544:574;545:575;"
        "546:576;547:577;548:578;549:579;54a:57a;54b:57b;54c:57c;54d:57d;"
        "54e:57e;54f:57f;550:580;551:581;552:582;553:583;554:584;555:585;"
        "556:586;587:565 582;10a0:2d00;10a1:2d01;10a2:2d02;10a3:2d03;"
        "10a4:2d04;10a5:2d05;10a6:2d06;10a7:2d07;10a8:2d08;10a9:2d09;"
        "10aa:2d0a;10ab:2d0b;10ac:2d0c;10ad:2d0d;10ae:2d0e;10af:2d0f;"
        "10b0:2d10;10b1:2d11;10b2:2d12;10b3:2d13;10b4:2d14;10b5:2d15;"
        "10b6:2d16;10b7:2d17;10b8:2d18;10b9:2d19;10ba:2d1a;10bb:2d1b;"
        "10bc:2d1c;10bd:2d1d;10be:2d1e;10bf:2d1f;10c0:2d20;10c1:2d21;"
        "10c2:2d22;10c3:2d23;10c4:2d24;10c5:2d25;10c7:2d27;10cd:2d2d;"
        "13f8:13f0;13f9:13f1;13fa:13f2;13fb:13f3;13fc:13f4;13fd:13f5;"
        "1c80:432;1c81:434;1c82:43e;1c83:441;1c84:442;1c85:442;1c86:44a;"
        "1c87:463;1c88:a64b;1c89:1c8a;1c90:10d0;1c91:10d1;1c92:10d2;"
        "1c93:10d3;1c94:10d4;1c95:10d5;1c96:10d6;1c97:10d7;1c98:10d8;"
        "1c99:10d9;1c9a:10da;1c9b:10db;1c9c:10dc;1c9d:10dd;1c9e:10de;"
        "1c9f:10df;1ca0:10e0;1ca1:10e1;1ca2:10e2;1ca3:10e3;1ca4:10e4;"
        "1ca5:10e5;1ca6:10e6;1ca7:10e7;1ca8:10e8;1ca9:10e9;1caa:10ea;"
        "1cab:10eb;1cac:10ec;1cad:10ed;1cae:10ee;1caf:10ef;1cb0:10f0;"
        "1cb1:10f1;1cb2:10f2;1cb3:10f3;1cb4:10f4;1cb5:10f5;1cb6:10f6;"
        "1cb7:10f7;1cb8:10f8;1cb9:10f9;1cba:10fa;1cbd:10fd;1cbe:10fe;"
        "1cbf:10ff;1e00:1e01;1e02:1e03;1e04:1e05;1e06:1e07;1e08:1e09;"
        "1e0a:1e0b;1e0c:1e0d;1e0e:1e0f;1e10:1e11;1e12:1e13;1e14:1e15;"
        "1e16:1e17;1e18:1e19;1e1a:1e1b;1e1c:1e1d;1e1e:1e1f;1e20:1e21;"
        "1e22:1e23;1e24:1e25;1e26:1e27;1e28:1e29;1e2a:1e2b;1e2c:1e2d;"
        "1e2e:1e2f;1e30:1e31;1e32:1e33;1e34:1e35;1e36:1e37;1e38:1e39;"
        "1e3a:1e3b;1e3c:1e3d;1e3e:1e3f;1e40:1e41;1e42:1e43;1e44:1e45;"
        "1e46:1e47;1e48:1e49;1e4a:1e4b;1e4c:1e4d;1e4e:1e4f;1e50:1e51;"
        "1e52:1e53;1e54:1e55;1e56:1e57;1e58:1e59;1e5a:1e5b;1e5c:1e5d;"
        "1e5e:1e5f;1e60:1e61;1e62:1e63;1e64:1e65;1e66:1e67;1e68:1e69;"
        "1e6a:1e6b;1e6c:1e6d;1e6e:1e6f;1e70:1e71;1e72:1e73;1e74:1e75;"
        "1e76:1e77;1e78:1e79;1e7a:1e7b;1e7c:1e7d;1e7e:1e7f;1e80:1e81;"
        "1e82:1e83;1e84:1e85;1e86:1e87;1e88:1e89;1e8a:1e8b;1e8c:1e8d;"
        "1e8e:1e8f;1e90:1e91;1e92:1e93;1e94:1e95;1e96:68 331;1e97:74 308;"
        "1e98:77 30a;1e99:79 30a;1e9a:61 2be;1e9b:1e61;1e9e:73 73;"
        "1ea0:1ea1;1ea2:1ea3;1ea4:1ea5;1ea6:1ea7;1ea8:1ea9;1eaa:1eab;"
        "1eac:1ead;1eae:1eaf;1eb0:1eb1;1eb2:1eb3;1eb4:1eb5;1eb6:1eb7;"
        "1eb8:1eb9;1eba:1ebb;1ebc:1ebd;1ebe:1ebf;1ec0:1ec1;1ec2:1ec3;"
        "1ec4:1ec5;1ec6:1ec7;1ec8:1ec9;1eca:1ecb;1ecc:1ecd;1ece:1ecf;"
        "1ed0:1ed1;1ed2:1ed3;1ed4:1ed5;1ed6:1ed7;1ed8:1ed9;1eda:1edb;"
        "1edc:1edd;1ede:1edf;1ee0:1ee1;1ee2:1ee3;1ee4:1ee5;1ee6:1ee7;"
        "1ee8:1ee9;1eea:1eeb;1eec:1eed;1eee:1eef;1ef0:1ef1;1ef2:1ef3;"
        "1ef4:1ef5;1ef6:1ef7;1ef8:1ef9;1efa:1efb;1efc:1efd;1efe:1eff;"
        "1f08:1f00;1f09:1f01;1f0a:1f02;1f0b:1f03;1f0c:1f04;1f0d:1f05;"
        "1f0e:1f06;1f0f:1f07;1f18:1f10;1f19:1f11;1f1a:1f12;1f1b:1f13;"
        "1f1c:1f14;1f1d:1f15;1f28:1f20;1f29:1f21;1f2a:1f22;1f2b:1f23;"
        "1f2c:1f24;1f2d:1f25;1f2e:1f26;1f2f:1f27;1f38:1f30;1f39:1f31;"
        "1f3a:1f32;1f3b:1f33;1f3c:1f34;1f3d:1f35;1f3e:1f36;1f3f:1f37;"
        "1f48:1f40;1f49:1f41;1f4a:1f42;1f4b:1f43;1f4c:1f44;1f4d:1f45;"
        "1f50:3c5 313;1f52:3c5 313 300;1f54:3c5 313 301;1f56:3c5 313 342;"
        "1f59:1f51;1f5b:1f53;1f5d:1f55;1f5f:1f57;1f68:1f60;1f69:1f61;"
        "1f6a:1f62;1f6b:1f63;1f6c:1f64;1f6d:1f65;1f6e:1f66;1f6f:1f67;"
        "1f80:1f00 3b9;1f81:1f01 3b9;1f82:1f02 3b9;1f83:1f03 3b9;"
        "1f84:1f04 3b9;1f85:1f05 3b9;1f86:1f06 3b9;1f87:1f07 3b9;"
        "1f88:1f00 3b9;1f89:1f01 3b9;1f8a:1f02 3b9;1f8b:1f03 3b9;"
        "1f8c:1f04 3b9;1f8d:1f05 3b9;1f8e:1f06 3b9;1f8f:1f07 3b9;"
        "1f90:1f20 3b9;1f91:1f21 3b9;1f92:1f22 3b9;1f93:1f23 3b9;"
        "1f94:1f24 3b9;1f95:1f25 3b9;1f96:1f26 3b9;1f97:1f27 3b9;"
        "1f98:1f20 3b9;1f99:1f21 3b9;1f9a:1f22 3b9;1f9b:1f23 3b9;"
        "1f9c:1f24 3b9;1f9d:1f25 3b9;1f9e:1f26 3b9;1f9f:1f27 3b9;"
        "1fa0:1f60 3b9;1fa1:1f61 3b9;1fa2:1f62 3b9;1fa3:1f63 3b9;"
        "1fa4:1f64 3b9;1fa5:1f65 3b9;1fa6:1f66 3b9;1fa7:1f67 3b9;"
        "1fa8:1f60 3b9;1fa9:1f61 3b9;1faa:1f62 3b9;1fab:1f63 3b9;"
        "1fac:1f64 3b9;1fad:1f65 3b9;1fae:1f66 3b9;1faf:1f67 3b9;"
        "1fb2:1f70 3b9;1fb3:3b1 3b9;1fb4:3ac 3b9;1fb6:3b1 342;"
        "1fb7:3b1 342 3b9;1fb8:1fb0;1fb9:1fb1;1fba:1f70;1fbb:1f71;"
        "1fbc:3b1 3b9;1fbe:3b9;1fc2:1f74 3b9;1fc3:3b7 3b9;1fc4:3ae 3b9;"
        "1fc6:3b7 342;1fc7:3b7 342 3b9;1fc8:1f72;1fc9:1f73;1fca:1f74;"
        "1fcb:1f75;1fcc:3b7 3b9;1fd2:3b9 308 300;1fd3:3b9 308 301;"
        "1fd6:3b9 342;1fd7:3b9 308 342;1fd8:1fd0;1fd9:1fd1;1fda:1f76;"
        "1fdb:1f77;1fe2:3c5 308 300;1fe3:3c5 308 301;1fe4:3c1 313;"
        "1fe6:3c5 342;1fe7:3c5 308 342;1fe8:1fe0;1fe9:1fe1;1fea:1f7a;"
        "1feb:1f7b;1fec:1fe5;1ff2:1f7c 3b9;1ff3:3c9 3b9;1ff4:3ce 3b9;"
        "1ff6:3c9 342;1ff7:3c9 342 3b9;1ff8:1f78;1ff9:1f79;1ffa:1f7c;"
        "1ffb:1f7d;1ffc:3c9 3b9;2126:3c9;212a:6b;212b:e5;2132:214e;"
        "2160:2170;2161:2171;2162:2172;2163:2173;2164:2174;2165:2175;"
        "2166:2176;2167:2177;2168:2178;2169:2179;216a:217a;216b:217b;"
        "216c:217c;216d:217d;216e:217e;216f:217f;2183:2184;24b6:24d0;"
        "24b7:24d1;24b8:24d2;24b9:24d3;24ba:24d4;24bb:24d5;24bc:24d6;"
        "24bd:24d7;24be:24d8;24bf:24d9;24c0:24da;24c1:24db;24c2:24dc;"
        "24c3:24dd;24c4:24de;24c5:24df;24c6:24e0;24c7:24e1;24c8:24e2;"
        "24c9:24e3;24ca:24e4;24cb:24e5;24cc:24e6;24cd:24e7;24ce:24e8;"
        "24cf:24e9;2c00:2c30;2c01:2c31;2c02:2c32;2c03:2c33;2c04:2c34;"
        "2c05:2c35;2c06:2c36;2c07:2c37;2c08:2c38;2c09:2c39;2c0a:2c3a;"
        "2c0b:2c3b;2c0c:2c3c;2c0d:2c3d;2c0e:2c3e;2c0f:2c3f;2c10:2c40;"
        "2c11:2c41;2c12:2c42;2c13:2c43;2c14:2c44;2c15:2c45;2c16:2c46;"
        "2c17:2c47;2c18:2c48;2c19:2c49;2c1a:2c4a;2c1b:2c4b;2c1c:2c4c;"
        "2c1d:2c4d;2c1e:2c4e;2c1f:2c4f;2c20:2c50;2c21:2c51;2c22:2c52;"
        "2c23:2c53;2c24:2c54;2c25:2c55;2c26:2c56;2c27:2c57;2c28:2c58;"
        "2c29:2c59;2c2a:2c5a;2c2b:2c5b;2c2c:2c5c;2c2d:2c5d;2c2e:2c5e;"
        "2c2f:2c5f;2c60:2c61;2c62:26b;2c63:1d7d;2c64:27d;2c67:2c68;"
        "2c69:2c6a;2c6b:2c6c;2c6d:251;2c6e:271;2c6f:250;2c70:252;"
        "2c72:2c73;2c75:2c76;2c7e:23f;2c7f:240;2c80:2c81;2c82:2c83;"
        "2c84:2c85;2c86:2c87;2c88:2c89;2c8a:2c8b;2c8c:2c8d;2c8e:2c8f;"
        "2c90:2c91;2c92:2c93;2c94:2c95;2c96:2c97;2c98:2c99;2c9a:2c9b;"
        "2c9c:2c9d;2c9e:2c9f;2ca0:2ca1;2ca2:2ca3;2ca4:2ca5;2ca6:2ca7;"
        "2ca8:2ca9;2caa:2cab;2cac:2cad;2cae:2caf;2cb0:2cb1;2cb2:2cb3;"
        "2cb4:2cb5;2cb6:2cb7;2cb8:2cb9;2cba:2cbb;2cbc:2cbd;2cbe:2cbf;"
        "2cc0:2cc1;2cc2:2cc3;2cc4:2cc5;2cc6:2cc7;2cc8:2cc9;2cca:2ccb;"
        "2ccc:2ccd;2cce:2ccf;2cd0:2cd1;2cd2:2cd3;2cd4:2cd5;2cd6:2cd7;"
        "2cd8:2cd9;2cda:2cdb;2cdc:2cdd;2cde:2cdf;2ce0:2ce1;2ce2:2ce3;"
        "2ceb:2cec;2ced:2cee;2cf2:2cf3;a640:a641;a642:a643;a644:a645;"
        "a646:a647;a648:a649;a64a:a64b;a64c:a64d;a64e:a64f;a650:a651;"
        "a652:a653;a654:a655;a656:a657;a658:a659;a65a:a65b;a65c:a65d;"
        "a65e:a65f;a660:a661;a662:a663;a664:a665;a666:a667;a668:a669;"
        "a66a:a66b;a66c:a66d;a680:a681;a682:a683;a684:a685;a686:a687;"
        "a688:a689;a68a:a68b;a68c:a68d;a68e:a68f;a690:a691;a692:a693;"
        "a694:a695;a696:a697;a698:a699;a69a:a69b;a722:a723;a724:a725;"
        "a726:a727;a728:a729;a72a:a72b;a72c:a72d;a72e:a72f;a732:a733;"
        "a734:a735;a736:a737;a738:a739;a73a:a73b;a73c:a73d;a73e:a73f;"
        "a740:a741;a742:a743;a744:a745;a746:a747;a748:a749;a74a:a74b;"
        "a74c:a74d;a74e:a74f;a750:a751;a752:a753;a754:a755;a756:a757;"
        "a758:a759;a75a:a75b;a75c:a75d;a75e:a75f;a760:a761;a762:a763;"
        "a764:a765;a766:a767;a768:a769;a76a:a76b;a76c:a76d;a76e:a76f;"
        "a779:a77a;a77b:a77c;a77d:1d79;a77e:a77f;a780:a781;a782:a783;"
        "a784:a785;a786:a787;a78b:a78c;a78d:265;a790:a791;a792:a793;"
        "a796:a797;a798:a799;a79a:a79b;a79c:a79d;a79e:a79f;a7a0:a7a1;"
        "a7a2:a7a3;a7a4:a7a5;a7a6:a7a7;a7a8:a7a9;a7aa:266;a7ab:25c;"
        "a7ac:261;a7ad:26c;a7ae:26a;a7b0:29e;a7b1:287;a7b2:29d;a7b3:ab53;"
        "a7b4:a7b5;a7b6:a7b7;a7b8:a7b9;a7ba:a7bb;a7bc:a7bd;a7be:a7bf;"
        "a7c0:a7c1;a7c2:a7c3;a7c4:a794;a7c5:282;a7c6:1d8e;a7c7:a7c8;"
        "a7c9:a7ca;a7cb:264;a7cc:a7cd;a7ce:a7cf;a7d0:a7d1;a7d2:a7d3;"
        "a7d4:a7d5;a7d6:a7d7;a7d8:a7d9;a7da:a7db;a7dc:19b;a7f5:a7f6;"
        "ab70:13a0;ab71:13a1;ab72:13a2;ab73:13a3;ab74:13a4;ab75:13a5;"
        "ab76:13a6;ab77:13a7;ab78:13a8;ab79:13a9;ab7a:13aa;ab7b:13ab;"
        "ab7c:13ac;ab7d:13ad;ab7e:13ae;ab7f:13af;ab80:13b0;ab81:13b1;"
        "ab82:13b2;ab83:13b3;ab84:13b4;ab85:13b5;ab86:13b6;ab87:13b7;"
        "ab88:13b8;ab89:13b9;ab8a:13ba;ab8b:13bb;ab8c:13bc;ab8d:13bd;"
        "ab8e:13be;ab8f:13bf;ab90:13c0;ab91:13c1;ab92:13c2;ab93:13c3;"
        "ab94:13c4;ab95:13c5;ab96:13c6;ab97:13c7;ab98:13c8;ab99:13c9;"
        "ab9a:13ca;ab9b:13cb;ab9c:13cc;ab9d:13cd;ab9e:13ce;ab9f:13cf;"
        "aba0:13d0;aba1:13d1;aba2:13d2;aba3:13d3;aba4:13d4;aba5:13d5;"
        "aba6:13d6;aba7:13d7;aba8:13d8;aba9:13d9;abaa:13da;abab:13db;"
        "abac:13dc;abad:13dd;abae:13de;abaf:13df;abb0:13e0;abb1:13e1;"
        "abb2:13e2;abb3:13e3;abb4:13e4;abb5:13e5;abb6:13e6;abb7:13e7;"
        "abb8:13e8;abb9:13e9;abba:13ea;abbb:13eb;abbc:13ec;abbd:13ed;"
        "abbe:13ee;abbf:13ef;fb00:66 66;fb01:66 69;fb02:66 6c;"
        "fb03:66 66 69;fb04:66 66 6c;fb05:73 74;fb06:73 74;fb13:574 576;"
        "fb14:574 565;fb15:574 56b;fb16:57e 576;fb17:574 56d;ff21:ff41;"
        "ff22:ff42;ff23:ff43;ff24:ff44;ff25:ff45;ff26:ff46;ff27:ff47;"
        "ff28:ff48;ff29:ff49;ff2a:ff4a;ff2b:ff4b;ff2c:ff4c;ff2d:ff4d;"
        "ff2e:ff4e;ff2f:ff4f;ff30:ff50;ff31:ff51;ff32:ff52;ff33:ff53;"
        "ff34:ff54;ff35:ff55;ff36:ff56;ff37:ff57;ff38:ff58;ff39:ff59;"
        "ff3a:ff5a;10400:10428;10401:10429;10402:1042a;10403:1042b;"
        "10404:1042c;10405:1042d;10406:1042e;10407:1042f;10408:10430;"
        "10409:10431;1040a:10432;1040b:10433;1040c:10434;1040d:10435;"
        "1040e:10436;1040f:10437;10410:10438;10411:10439;10412:1043a;"
        "10413:1043b;10414:1043c;10415:1043d;10416:1043e;10417:1043f;"
        "10418:10440;10419:10441;1041a:10442;1041b:10443;1041c:10444;"
        "1041d:10445;1041e:10446;1041f:10447;10420:10448;10421:10449;"
        "10422:1044a;10423:1044b;10424:1044c;10425:1044d;10426:1044e;"
        "10427:1044f;104b0:104d8;104b1:104d9;104b2:104da;104b3:104db;"
        "104b4:104dc;104b5:104dd;104b6:104de;104b7:104df;104b8:104e0;"
        "104b9:104e1;104ba:104e2;104bb:104e3;104bc:104e4;104bd:104e5;"
        "104be:104e6;104bf:104e7;104c0:104e8;104c1:104e9;104c2:104ea;"
        "104c3:104eb;104c4:104ec;104c5:104ed;104c6:104ee;104c7:104ef;"
        "104c8:104f0;104c9:104f1;104ca:104f2;104cb:104f3;104cc:104f4;"
        "104cd:104f5;104ce:104f6;104cf:104f7;104d0:104f8;104d1:104f9;"
        "104d2:104fa;104d3:104fb;10570:10597;10571:10598;10572:10599;"
        "10573:1059a;10574:1059b;10575:1059c;10576:1059d;10577:1059e;"
        "10578:1059f;10579:105a0;1057a:105a1;1057c:105a3;1057d:105a4;"
        "1057e:105a5;1057f:105a6;10580:105a7;10581:105a8;10582:105a9;"
        "10583:105aa;10584:105ab;10585:105ac;10586:105ad;10587:105ae;"
        "10588:105af;10589:105b0;1058a:105b1;1058c:105b3;1058d:105b4;"
        "1058e:105b5;1058f:105b6;10590:105b7;10591:105b8;10592:105b9;"
        "10594:105bb;10595:105bc;10c80:10cc0;10c81:10cc1;10c82:10cc2;"
        "10c83:10cc3;10c84:10cc4;10c85:10cc5;10c86:10cc6;10c87:10cc7;"
        "10c88:10cc8;10c89:10cc9;10c8a:10cca;10c8b:10ccb;10c8c:10ccc;"
        "10c8d:10ccd;10c8e:10cce;10c8f:10ccf;10c90:10cd0;10c91:10cd1;"
        "10c92:10cd2;10c93:10cd3;10c94:10cd4;10c95:10cd5;10c96:10cd6;"
        "10c97:10cd7;10c98:10cd8;10c99:10cd9;10c9a:10cda;10c9b:10cdb;"
        "10c9c:10cdc;10c9d:10cdd;10c9e:10cde;10c9f:10cdf;10ca0:10ce0;"
        "10ca1:10ce1;10ca2:10ce2;10ca3:10ce3;10ca4:10ce4;10ca5:10ce5;"
        "10ca6:10ce6;10ca7:10ce7;10ca8:10ce8;10ca9:10ce9;10caa:10cea;"
        "10cab:10ceb;10cac:10cec;10cad:10ced;10cae:10cee;10caf:10cef;"
        "10cb0:10cf0;10cb1:10cf1;10cb2:10cf2;10d50:10d70;10d51:10d71;"
        "10d52:10d72;10d53:10d73;10d54:10d74;10d55:10d75;10d56:10d76;"
        "10d57:10d77;10d58:10d78;10d59:10d79;10d5a:10d7a;10d5b:10d7b;"
        "10d5c:10d7c;10d5d:10d7d;10d5e:10d7e;10d5f:10d7f;10d60:10d80;"
        "10d61:10d81;10d62:10d82;10d63:10d83;10d64:10d84;10d65:10d85;"
        "118a0:118c0;118a1:118c1;118a2:118c2;118a3:118c3;118a4:118c4;"
        "118a5:118c5;118a6:118c6;118a7:118c7;118a8:118c8;118a9:118c9;"
        "118aa:118ca;118ab:118cb;118ac:118cc;118ad:118cd;118ae:118ce;"
        "118af:118cf;118b0:118d0;118b1:118d1;118b2:118d2;118b3:118d3;"
        "118b4:118d4;118b5:118d5;118b6:118d6;118b7:118d7;118b8:118d8;"
        "118b9:118d9;118ba:118da;118bb:118db;118bc:118dc;118bd:118dd;"
        "118be:118de;118bf:118df;16e40:16e60;16e41:16e61;16e42:16e62;"
        "16e43:16e63;16e44:16e64;16e45:16e65;16e46:16e66;16e47:16e67;"
        "16e48:16e68;16e49:16e69;16e4a:16e6a;16e4b:16e6b;16e4c:16e6c;"
        "16e4d:16e6d;16e4e:16e6e;16e4f:16e6f;16e50:16e70;16e51:16e71;"
        "16e52:16e72;16e53:16e73;16e54:16e74;16e55:16e75;16e56:16e76;"
        "16e57:16e77;16e58:16e78;16e59:16e79;16e5a:16e7a;16e5b:16e7b;"
        "16e5c:16e7c;16e5d:16e7d;16e5e:16e7e;16e5f:16e7f;16ea0:16ebb;"
        "16ea1:16ebc;16ea2:16ebd;16ea3:16ebe;16ea4:16ebf;16ea5:16ec0;"
        "16ea6:16ec1;16ea7:16ec2;16ea8:16ec3;16ea9:16ec4;16eaa:16ec5;"
        "16eab:16ec6;16eac:16ec7;16ead:16ec8;16eae:16ec9;16eaf:16eca;"
        "16eb0:16ecb;16eb1:16ecc;16eb2:16ecd;16eb3:16ece;16eb4:16ecf;"
        "16eb5:16ed0;16eb6:16ed1;16eb7:16ed2;16eb8:16ed3;1e900:1e922;"
        "1e901:1e923;1e902:1e924;1e903:1e925;1e904:1e926;1e905:1e927;"
        "1e906:1e928;1e907:1e929;1e908:1e92a;1e909:1e92b;1e90a:1e92c;"
        "1e90b:1e92d;1e90c:1e92e;1e90d:1e92f;1e90e:1e930;1e90f:1e931;"
        "1e910:1e932;1e911:1e933;1e912:1e934;1e913:1e935;1e914:1e936;"
        "1e915:1e937;1e916:1e938;1e917:1e939;1e918:1e93a;1e919:1e93b;"
        "1e91a:1e93c;1e91b:1e93d;1e91c:1e93e;1e91d:1e93f;1e91e:1e940;"
        "1e91f:1e941;1e920:1e942;1e921:1e943"
    ]
    |> String.concat ""

let private caseFoldPoints =
    lazy
        (caseFoldTable.Split ';'
         |> Array.map (fun entry ->
             let parts = entry.Split ':'

             let folded =
                 parts[1].Split ' '
                 |> Array.map (fun point -> Rune(Convert.ToInt32(point, 16)).ToString())
                 |> String.concat ""

             Convert.ToInt32(parts[0], 16), folded)
         |> dict)

/// The text with each code point replaced by its full case folding.
[<CompiledName("TextCaseFold")>]
let textCaseFold (text: string) : string =
    let folds = caseFoldPoints.Force()
    let out = StringBuilder()

    for rune in text.EnumerateRunes() do
        match folds.TryGetValue rune.Value with
        | true, folded -> out.Append(folded) |> ignore
        | _ -> out.Append(rune.ToString()) |> ignore

    out.ToString()

[<CompiledName("TextWords")>]
let textWords (text: string) : string list =
    let words = ResizeArray<string>()
    let mutable start = -1

    for i in 0 .. text.Length - 1 do
        if textWhiteSpace text[i] then
            if start >= 0 then
                words.Add(text.Substring(start, i - start))
                start <- -1
        elif start < 0 then
            start <- i

    if start >= 0 then
        words.Add(text.Substring start)

    List.ofSeq words

/// The pieces between line feeds, without a last empty piece.
[<CompiledName("TextLines")>]
let textLines (text: string) : string list =
    let pieces = text.Split('\n') |> List.ofArray

    match List.rev pieces with
    | "" :: rest -> List.rev rest
    | _ -> pieces

// ---------------------------------------------------------------------------
// BLAKE3
// ---------------------------------------------------------------------------

// BLAKE3 (the BLAKE3 specification, section 2) with its default 32-byte
// output: the hash, the keyed hash and key derivation, written from the
// specification and its reference implementation (CC0 1.0 or Apache-2.0).
// One thread, no SIMD; the official test vectors check every mode (the
// contracts-digest acceptance suite).
// Source: https://github.com/BLAKE3-team/BLAKE3, vectors at commit
// ae3e8e6b3a5ae3190ca5d62820789b17886a0038; CC0 1.0 or Apache-2.0. ref:DEC-blake3-port
let private blake3Iv: uint32[] =
    [|
        0x6a09e667u
        0xbb67ae85u
        0x3c6ef372u
        0xa54ff53au
        0x510e527fu
        0x9b05688cu
        0x1f83d9abu
        0x5be0cd19u
    |]

let private blake3Schedule =
    [| 2; 6; 3; 10; 7; 0; 4; 13; 1; 11; 12; 5; 9; 14; 15; 8 |]

let private blake3ChunkStart = 1u
let private blake3ChunkEnd = 2u
let private blake3Parent = 4u
let private blake3Root = 8u
let private blake3KeyedHash = 16u
let private blake3DeriveKeyContext = 32u
let private blake3DeriveKeyMaterial = 64u

/// Sixteen little-endian words of a block, zero padded to 64 bytes.
let private blake3Words (data: byte[]) (offset: int) (length: int) : uint32[] =
    let words = Array.zeroCreate<uint32> 16

    for i in 0 .. length - 1 do
        words[i / 4] <- words[i / 4] ||| (uint32 data[offset + i] <<< (8 * (i % 4)))

    words

let private blake3Rotate (value: uint32) (count: int) : uint32 =
    (value >>> count) ||| (value <<< (32 - count))

let private blake3Mix (state: uint32[]) (a: int) (b: int) (c: int) (d: int) (x: uint32) (y: uint32) : unit =
    state[a] <- state[a] + state[b] + x
    state[d] <- blake3Rotate (state[d] ^^^ state[a]) 16
    state[c] <- state[c] + state[d]
    state[b] <- blake3Rotate (state[b] ^^^ state[c]) 12
    state[a] <- state[a] + state[b] + y
    state[d] <- blake3Rotate (state[d] ^^^ state[a]) 8
    state[c] <- state[c] + state[d]
    state[b] <- blake3Rotate (state[b] ^^^ state[c]) 7

/// The first eight words of BLAKE3's compression: a chaining value.
let private blake3Compress (cv: uint32[]) (block: uint32[]) (counter: uint64) (length: int) (flags: uint32) : uint32[] =
    let state = Array.zeroCreate<uint32> 16
    Array.blit cv 0 state 0 8
    Array.blit blake3Iv 0 state 8 4
    state[12] <- uint32 (counter &&& 0xffffffffUL)
    state[13] <- uint32 (counter >>> 32)
    state[14] <- uint32 length
    state[15] <- flags
    let mutable m = block

    for round in 0..6 do
        blake3Mix state 0 4 8 12 m[0] m[1]
        blake3Mix state 1 5 9 13 m[2] m[3]
        blake3Mix state 2 6 10 14 m[4] m[5]
        blake3Mix state 3 7 11 15 m[6] m[7]
        blake3Mix state 0 5 10 15 m[8] m[9]
        blake3Mix state 1 6 11 12 m[10] m[11]
        blake3Mix state 2 7 8 13 m[12] m[13]
        blake3Mix state 3 4 9 14 m[14] m[15]

        if round < 6 then
            let current = m
            m <- Array.init 16 (fun i -> current[blake3Schedule[i]])

    Array.init 8 (fun i -> state[i] ^^^ state[i + 8])

/// A chunk's chaining value; its last block carries the extra flags.
let private blake3Chunk (key: uint32[]) (mode: uint32) (data: byte[]) (index: int) (last: uint32) : uint32[] =
    let finish = min data.Length (index * 1024 + 1024)
    let mutable offset = index * 1024
    let mutable cv = key
    let mutable flags = mode ||| blake3ChunkStart

    while finish - offset > 64 do
        cv <- blake3Compress cv (blake3Words data offset 64) (uint64 index) 64 flags
        flags <- mode
        offset <- offset + 64

    let length = finish - offset
    blake3Compress cv (blake3Words data offset length) (uint64 index) length (flags ||| blake3ChunkEnd ||| last)

/// The 32-byte output from a key of eight words and a mode's flag: the
/// initial value and no flag hash, a key and KEYED_HASH hash under the key,
/// and the two DERIVE_KEY flags derive a key. The chunks are merged as the
/// reference implementation merges them: a stack of subtree chaining
/// values, one subtree closed per trailing zero of the chunk count.
let private blake3Digest (key: uint32[]) (mode: uint32) (data: byte[]) : byte[] =
    let parent (left: uint32[]) (right: uint32[]) (flags: uint32) =
        blake3Compress key (Array.append left right) 0UL 64 (mode ||| blake3Parent ||| flags)

    let chunks = max 1 ((data.Length + 1023) / 1024)
    let mutable stack: uint32[] list = []

    for index in 0 .. chunks - 2 do
        let mutable cv = blake3Chunk key mode data index 0u
        let mutable total = index + 1

        while total % 2 = 0 do
            cv <- parent (List.head stack) cv 0u
            stack <- List.tail stack
            total <- total / 2

        stack <- cv :: stack

    let root =
        match stack with
        | [] -> blake3Chunk key mode data (chunks - 1) blake3Root
        | _ ->
            let mutable cv = blake3Chunk key mode data (chunks - 1) 0u

            while List.length stack > 1 do
                cv <- parent (List.head stack) cv 0u
                stack <- List.tail stack

            parent (List.head stack) cv blake3Root

    Array.init 32 (fun i -> byte ((root[i / 4] >>> (8 * (i % 4))) &&& 0xffu))

/// The 32-byte BLAKE3 hash of some bytes: LawSpec's `blake3`.
let blake3 (data: byte[]) : byte[] = blake3Digest blake3Iv 0u data

/// The 32-byte BLAKE3 keyed hash of some bytes under a key of 32 bytes:
/// LawSpec's `blake3Keyed`.
let blake3Keyed (key: byte[]) (data: byte[]) : byte[] =
    if key.Length <> 32 then
        fail "InvalidKey" "blake3Keyed: the key is 32 bytes"

    blake3Digest (Array.sub (blake3Words key 0 32) 0 8) blake3KeyedHash data

/// The 32 bytes BLAKE3 derives from some key material in a context, which
/// is a text: LawSpec's `blake3DeriveKey`.
let blake3DeriveKey (context: string) (material: byte[]) : byte[] =
    let contextKey =
        blake3Digest blake3Iv blake3DeriveKeyContext (Encoding.UTF8.GetBytes context)

    blake3Digest (Array.sub (blake3Words contextKey 0 32) 0 8) blake3DeriveKeyMaterial material

/// A built-in helper by name, with its arguments and their type keys.
[<CompiledName("Helper")>]
let helper (name: string) (values: Value list) (types: string list) (bits: int) : Value =
    match name, values with
    | "isNaN", [ f ] -> Bool(floatClass f = "nan")
    | "isInfinite", [ f ] -> Bool(floatClass f = "infinity")
    | "isFinite", [ f ] -> Bool(let c = floatClass f in c = "finite" || c = "zero")
    | "isNegativeZero", [ f ] -> Bool(floatClass f = "zero" && floatSign f = 1)
    | "length", [ List items ] -> Int(BigInteger(List.length items))
    | "length", [ Bytes b ] -> Int(BigInteger b.Length)
    | "length", [ Text s ] -> Int(BigInteger(List.length (codePoints s)))
    | "length", [ Raw(_, units) ] -> Int(BigInteger(List.length units))
    | ("real"), [ Value.Complex(_, r, _) ] -> r
    | ("imag" | "imaginary"), [ Value.Complex(_, _, i) ] -> i
    | "conjugate", [ Value.Complex(w, r, i) ] -> Value.Complex(w, r, negate i)
    | "abs", [ v ] when isExact v -> if fst (exact v) < BigInteger.Zero then negate v else v
    | "abs", [ Float(w, b) ] -> Float(w, b &&& ((1UL <<< (w - 1)) - 1UL))
    | "round", [ v; Int places ] ->
        let n, d = exact v
        let places = int places

        let sn, sd =
            if places >= 0 then
                n * pow10 places, d
            else
                n, d * pow10 -places

        let q = roundRatio (BigInteger.Abs sn) sd
        Value.Decimal((if sn.Sign < 0 then -q else q), -places)
    | "startsWith", [ Text t; Text p ] -> Bool(t.StartsWith(p, StringComparison.Ordinal))
    | "endsWith", [ Text t; Text s ] -> Bool(t.EndsWith(s, StringComparison.Ordinal))
    | "textContains", [ Text t; Text p ] -> Bool(p = "" || t.Contains(p, StringComparison.Ordinal))
    | "checked", [ _ ] -> Bool true
    | "select", [ Bool c; a; b ] -> if c then a else b
    | "compare", [ a; b ] ->
        let tag =
            match compareValues a b with
            | -1 -> "Less"
            | 0 -> "Equal"
            | _ -> "Greater"

        Data("lawspec.collections::type::Ordering::" + tag, [])
    | "isPresent", [ Presence(_, p) ] -> Bool(Option.isSome p)
    | "presentValue", [ Presence(_, Some v) ] -> v
    | "presentValue", [ Presence(_, None) ] -> fail "AbsentPresenceValue" ""
    | "negate", [ v ] -> negate v
    | "append", [ List a; List b ] -> List(a @ b)
    | "append", [ Text a; Text b ] -> Text(a + b)
    | "append", [ Bytes a; Bytes b ] -> Bytes(Array.append a b)
    | "slice", [ x; Int from; Int until ] ->
        let kind = List.head types
        let items = sequenceItems x kind
        let count = BigInteger(List.length items)
        let i = clamp from BigInteger.Zero count
        let j = clamp until i count
        sequenceLike x kind (items |> List.skip (int i) |> List.take (int (j - i)))
    | "at", [ x; Int i ] ->
        let items = sequenceItems x (List.head types)

        if i.Sign >= 0 && i < BigInteger(List.length items) then
            Data("Maybe::Present", [ List.item (int i) items ])
        else
            Data("Maybe::Absent", [])
    | "range", [ Int lo; Int hi ] ->
        List
            [
                let mutable n = lo

                while n < hi do
                    yield Int n
                    n <- n + BigInteger.One
            ]
    | "octets", [ Bytes b ] -> List(b |> Seq.map (int >> BigInteger >> Int) |> List.ofSeq)
    | "bytesOf", [ List items ] -> Bytes(items |> List.map (integer >> int >> byte) |> Array.ofList)
    | "utf8", [ Text t ] -> Bytes(Encoding.UTF8.GetBytes t)
    | "utf16", [ Text t ] -> Raw("Utf16Text", t |> Seq.map int |> List.ofSeq)
    | "textOf", [ Int n ] -> Text(n.ToString())
    | "join", [ Text separator; List parts ] -> Text(String.Join(separator, parts |> List.map text))
    | "split", [ Text separator; Text t ] -> List(textSplit separator t |> List.map Text)
    | "trim", [ Text t ] -> Text(textTrim t)
    | "isUnicodeWhitespace", [ Text t ] -> Bool(textIsUnicodeWhitespace t)
    | "trimAsciiControl", [ Text t ] -> Text(textTrimAsciiControl t)
    | "caseFold", [ Text t ] -> Text(textCaseFold t)
    | "blake3", [ Bytes data ] -> Bytes(blake3 data)
    | "blake3Keyed", [ Bytes key; Bytes data ] -> Bytes(blake3Keyed key data)
    | "blake3DeriveKey", [ Text context; Bytes data ] -> Bytes(blake3DeriveKey context data)
    | "words", [ Text t ] -> List(textWords t |> List.map Text)
    | "lines", [ Text t ] -> List(textLines t |> List.map Text)
    | ("quot" | "rem" | "pow"), [ a; b ] -> binary name a b (List.item 0 types) (List.item 1 types)
    | _, [ v ] -> convert v (typeOf name) bits
    | _ -> fail "UnknownHelper" name

// ---------------------------------------------------------------------------
// Symbols

/// A fresh symbol with a description.
[<CompiledName("NewSymbol")>]
let newSymbol (description: string) = Symbol(obj (), description)

/// Literal symbols share identities within one context (a law's run).
type SymbolContext() =
    let symbols = ConcurrentDictionary<string, obj>()
    member _.Identity(id: string) = symbols.GetOrAdd(id, fun _ -> obj ())

/// A literal symbol, interned in its context.
[<CompiledName("Symbol")>]
let symbol (context: SymbolContext) (id: string) (description: string) =
    Symbol(context.Identity id, description)

// ---------------------------------------------------------------------------
// Literals, as the generated code writes them

[<CompiledName("Integer")>]
let integerLiteral (digits: string) =
    Int(BigInteger.Parse(digits, Globalization.CultureInfo.InvariantCulture))

[<CompiledName("DecimalOf")>]
let decimalOf (coefficient: string) (exponent: int) =
    Value.Decimal(BigInteger.Parse(coefficient, Globalization.CultureInfo.InvariantCulture), exponent)

[<CompiledName("RationalOf")>]
let rationalOf (numerator: string) (denominator: string) =
    ratio
        (BigInteger.Parse(numerator, Globalization.CultureInfo.InvariantCulture))
        (BigInteger.Parse(denominator, Globalization.CultureInfo.InvariantCulture))

[<CompiledName("FloatBits")>]
let floatBits (width: int) (hex: string) =
    floatValue width (UInt64.Parse(hex, Globalization.NumberStyles.HexNumber))

[<CompiledName("TextUnits")>]
let textUnits (points: int list) = Text(textOfPoints points)

[<CompiledName("BytesOf")>]
let bytesOf (units: int list) =
    Bytes(units |> List.map (checkedUnit "Bytes" >> byte) |> Array.ofList)

[<CompiledName("RawOf")>]
let rawOf (kind: string) (units: int list) =
    Raw(kind, units |> List.map (checkedUnit kind))
