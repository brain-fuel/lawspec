// LawSpec's scalar domain in Swift. Exact arithmetic never goes through a
// native float, and IEEE values are rounded once, from an exact ratio, to
// nearest with ties to even. Every generated law and dynamic definition uses
// these operations, so Swift agrees with the other targets.
// ref:DEC-portable-exact-arithmetic ref:ieee-754 ref:DEC-explicit-machine-profile

import Foundation

/// A value guarded by a lock, for the runtime's few shared caches.
public final class Locked<State>: @unchecked Sendable {
  private var state: State
  private let lock = NSLock()
  public init(_ state: State) { self.state = state }
  /// Run a body with the state, under the lock.
  public func with<R>(_ body: (inout State) throws -> R) rethrows -> R {
    lock.lock()
    defer { lock.unlock() }
    return try body(&state)
  }
}

public enum Scalar {
  // MARK: Type keys

  private static func tokenize(_ text: String) -> [String] {
    var tokens = [String]()
    var word = ""
    for c in text {
      switch c {
      case "(", ")":
        if !word.isEmpty {
          tokens.append(word)
          word = ""
        }
        tokens.append(String(c))
      case " ", "\t":
        if !word.isEmpty {
          tokens.append(word)
          word = ""
        }
      default:
        word.append(c)
      }
    }
    if !word.isEmpty { tokens.append(word) }
    return tokens
  }

  private static func application(_ parts: [TypeRef]) throws -> TypeRef {
    guard let first = parts.first else { throw Fail.with("InvalidTypeKey") }
    if parts.count == 1 { return first }
    guard case .named(let name, let args) = first, args.isEmpty else {
      throw Fail.with("InvalidTypeKey")
    }
    if ["List", "Maybe", "Optional", "Nullable"].contains(name) {
      return .named(name, [try application(Array(parts.dropFirst()))])
    }
    return .named(name, Array(parts.dropFirst()))
  }

  private static func parts(_ tokens: [String], _ start: Int) throws -> ([TypeRef], Int) {
    var acc = [TypeRef]()
    var i = start
    while i < tokens.count {
      let token = tokens[i]
      if token == ")" { return (acc, i) }
      if token == "(" {
        let (inner, after) = try parts(tokens, i + 1)
        guard after < tokens.count, tokens[after] == ")" else { throw Fail.with("InvalidTypeKey") }
        acc.append(try application(inner))
        i = after + 1
      } else if token.hasPrefix("$") {
        guard let index = Int(token.dropFirst()) else { throw Fail.with("InvalidTypeKey", token) }
        acc.append(.parameter(index))
        i += 1
      } else {
        acc.append(.named(token, []))
        i += 1
      }
    }
    return (acc, i)
  }

  private static let typeCache = Locked([String: TypeRef]())

  /// The type a key names: `Either (Int8) (Text)`, `List Int8`, `Maybe (List Text)`.
  /// Parentheses keep nested Either and presence arguments apart.
  public static func typeOf(_ key: String) throws -> TypeRef {
    if let known = typeCache.with({ $0[key] }) { return known }
    let tokens = tokenize(key)
    let (found, rest) = try parts(tokens, 0)
    if rest != tokens.count { throw Fail.with("InvalidTypeKey", key) }
    let t = try application(found)
    typeCache.with { $0[key] = t }
    return t
  }

  /// The key of a type, as typeOf reads it.
  public static func typeKey(_ t: TypeRef) -> String {
    switch t {
    case .named(let name, let args) where args.isEmpty: return name
    case .named(let name, let args): return name + args.map { " (" + typeKey($0) + ")" }.joined()
    case .parameter(let i): return "$\(i)"
    }
  }

  // MARK: Integers

  private static let integerTypes: Set<String> = [
    "Int8", "Int16", "Int32", "Int64", "UInt8", "UInt16", "UInt32", "UInt64",
    "IntSize", "UIntSize", "UIntPtr", "Integer", "BigInt", "BigUInt",
  ]

  /// Whether a scalar name is one of LawSpec's integer types.
  public static func isIntegerType(_ name: String) -> Bool { integerTypes.contains(name) }

  static func pow2(_ n: Int) -> BigInt { BigInt.one << n }

  private static func signed(_ width: Int) -> (BigInt?, BigInt?) {
    (-pow2(width - 1), pow2(width - 1) - .one)
  }

  /// An integer type's inclusive bounds under a machine profile (32 or 64 bits).
  public static func bounds(_ name: String, _ bits: Int) throws -> (BigInt?, BigInt?) {
    if bits != 32 && bits != 64 { throw Fail.with("InvalidMachineBits", "\(bits)") }
    switch name {
    case "Integer", "BigInt": return (nil, nil)
    case "BigUInt": return (.zero, nil)
    case "IntSize": return signed(bits)
    case "UIntSize", "UIntPtr": return (.zero, pow2(bits) - .one)
    default:
      if name.hasPrefix("UInt"), let width = Int(name.dropFirst(4)) {
        return (.zero, pow2(width) - .one)
      }
      if name.hasPrefix("Int"), let width = Int(name.dropFirst(3)) { return signed(width) }
      throw Fail.with("UnknownInteger", name)
    }
  }

  private static func checkBounds(_ value: BigInt, _ name: String, _ bits: Int) throws -> Value {
    let (lo, hi) = try bounds(name, bits)
    if let l = lo, value < l { throw Fail.with("IntegerOutOfRange", "\(name) \(value)") }
    if let h = hi, value > h { throw Fail.with("IntegerOutOfRange", "\(name) \(value)") }
    return .int(value)
  }

  // MARK: Exact numbers

  /// A normalized fraction.
  public static func ratio(_ n: BigInt, _ d: BigInt) throws -> Value {
    if d.isZero { throw Fail.with("InvalidRational", "zero denominator") }
    let (a, b) = normalized(n, d)
    return .ratio(a, b)
  }

  static func normalized(_ n: BigInt, _ d: BigInt) -> (BigInt, BigInt) {
    let g = BigInt.gcd(n, d)
    let s: BigInt = d.isNegative ? -1 : 1
    return (s * n / g, d.magnitude / g)
  }

  static func pow10(_ n: Int) -> BigInt { BigInt(10).power(n) }

  // IEEE layouts: fraction bits, exponent bits, bias.
  private static func format(_ width: Int) throws -> (Int, Int, Int) {
    switch width {
    case 32: return (23, 8, 127)
    case 64: return (52, 11, 1023)
    default: throw Fail.with("InvalidIeeeWidth", "\(width)")
    }
  }

  private enum Decoded {
    case finite(sign: Int, mantissa: BigInt, exponent: Int)
    case infinity(sign: Int)
    case nan
  }

  private static func decode(_ width: Int, _ bits: UInt64) throws -> Decoded {
    let (p, e, bias) = try format(width)
    let sign = Int((bits >> UInt64(width - 1)) & 1)
    let exponent = Int((bits >> UInt64(p)) & ((1 << UInt64(e)) - 1))
    let fraction = bits & ((1 << UInt64(p)) - 1)
    let top = (1 << e) - 1
    if exponent == top { return fraction == 0 ? .infinity(sign: sign) : .nan }
    if exponent == 0 {
      return .finite(sign: sign, mantissa: BigInt(fraction), exponent: 1 - bias - p)
    }
    return .finite(
      sign: sign, mantissa: BigInt((1 << UInt64(p)) + fraction), exponent: exponent - bias - p)
  }

  /// The exact ratio of an exact number or a finite float.
  public static func exact(_ value: Value) throws -> (BigInt, BigInt) {
    switch value {
    case .int(let n): return (n, .one)
    case .ratio(let n, let d): return (n, d)
    case .decimal(let c, _) where c.isZero: return (.zero, .one)
    case .decimal(let c, let e) where e >= 0: return (c * pow10(e), .one)
    case .decimal(let c, let e): return normalized(c, pow10(-e))
    case .float(let w, let b):
      switch try decode(w, b) {
      case .finite(let sign, let m, let e):
        let signedM = sign == 0 ? m : -m
        return e >= 0 ? (signedM << e, .one) : normalized(signedM, pow2(-e))
      default:
        throw Fail.with("NonFiniteExactConversion")
      }
    default:
      throw Fail.with("ExactNumberRequired", "\(value)")
    }
  }

  static func isExact(_ value: Value) -> Bool {
    switch value {
    case .int, .ratio, .decimal: return true
    default: return false
    }
  }

  private static func factors(_ n: BigInt, _ factor: BigInt) -> (BigInt, Int) {
    var rest = n
    var count = 0
    while true {
      let (q, r) = rest.quotientAndRemainder(dividingBy: factor)
      if !r.isZero { return (rest, count) }
      rest = q
      count += 1
    }
  }

  /// A decimal for an exact ratio, when its expansion terminates in base ten.
  static func finiteDecimal(_ n: BigInt, _ d: BigInt) throws -> Value {
    let (rn, rd) = normalized(n, d)
    let (d2, twos) = factors(rd, 2)
    let (d5, fives) = factors(d2, 5)
    if d5 != .one { throw Fail.with("NonTerminatingDecimal") }
    let scale = Swift.max(twos, fives)
    return .decimal(rn * BigInt(2).power(scale - twos) * BigInt(5).power(scale - fives), -scale)
  }

  // MARK: IEEE floats

  private static func floatValue(_ width: Int, _ bits: UInt64) throws -> Value {
    if width == 32 && bits > 0xFFFF_FFFF { throw Fail.with("InvalidIeeeBits") }
    return .float(width: width, bits: bits)
  }

  private static func zero(_ width: Int, _ sign: Int) -> Value {
    .float(width: width, bits: UInt64(sign) << UInt64(width - 1))
  }

  private static func infinity(_ width: Int, _ sign: Int) -> Value {
    let (p, e) = width == 32 ? (23, 8) : (52, 11)
    return .float(
      width: width,
      bits: (UInt64(sign) << UInt64(width - 1)) | (((1 << UInt64(e)) - 1) << UInt64(p)))
  }

  private static func nan(_ width: Int) -> Value {
    let p = width == 32 ? 23 : 52
    guard case .float(_, let inf) = infinity(width, 0) else { return .float(width: width, bits: 0) }
    return .float(width: width, bits: inf | (1 << UInt64(p - 1)))
  }

  private static func floorLog2(_ n: BigInt, _ d: BigInt) -> Int {
    let guess = n.bitLength - d.bitLength
    let below = guess >= 0 ? n < (d << guess) : (n << -guess) < d
    return below ? guess - 1 : guess
  }

  static func roundRatio(_ n: BigInt, _ d: BigInt) -> BigInt {
    let (q, r) = n.quotientAndRemainder(dividingBy: d)
    let twice = BigInt(2) * r
    if twice > d || (twice == d && !q.isEven) { return q + .one }
    return q
  }

  /// The float of a width nearest an exact ratio; a zero takes the given sign.
  public static func floatFromRatio(_ width: Int, _ n: BigInt, _ d: BigInt, _ zeroSign: Int) throws
    -> Value
  {
    if d.isZero { throw Fail.with("ZeroDenominator") }
    if n.isZero { return zero(width, zeroSign) }
    let (p, _, bias) = try format(width)
    let s = (n.isNegative != d.isNegative) ? 1 : 0
    let an = n.magnitude
    let ad = d.magnitude
    let exponent = Swift.max(1 - bias, floorLog2(an, ad))
    let shift = p - exponent
    let mantissa = shift >= 0 ? roundRatio(an << shift, ad) : roundRatio(an, ad << -shift)
    var m = mantissa
    var e = exponent
    if mantissa >= pow2(p + 1) {
      m = mantissa >> 1
      e = exponent + 1
    }
    if e > bias { return infinity(width, s) }
    let encoded: UInt64 = m < pow2(p) ? 0 : UInt64(e + bias)
    let fraction = (m & (pow2(p) - .one)).exactly(UInt64.self) ?? 0
    return .float(
      width: width, bits: (UInt64(s) << UInt64(width - 1)) | (encoded << UInt64(p)) | fraction)
  }

  /// A float's class: "nan", "infinity", "zero" or "finite".
  public static func floatClass(_ value: Value) throws -> String {
    guard case .float(let w, let b) = value else { throw Fail.with("FloatRequired") }
    switch try decode(w, b) {
    case .nan: return "nan"
    case .infinity: return "infinity"
    case .finite(_, let m, _) where m.isZero: return "zero"
    case .finite: return "finite"
    }
  }

  static func floatSign(_ value: Value) -> Int {
    guard case .float(let w, let b) = value else { return 0 }
    return Int((b >> UInt64(w - 1)) & 1)
  }

  /// A value as a float of a width: exact numbers round once, floats keep NaN
  /// and infinity and otherwise round their exact value.
  public static func toFloat(_ value: Value, _ width: Int) throws -> Value {
    if case .float(let w, let b) = value {
      if w == width { return value }
      switch try decode(w, b) {
      case .nan: return nan(width)
      case .infinity(let s): return infinity(width, s)
      default:
        let (n, d) = try exact(value)
        return try floatFromRatio(width, n, d, floatSign(value))
      }
    }
    let (n, d) = try exact(value)
    return try floatFromRatio(width, n, d, 0)
  }

  /// A complex literal of two floats of a width.
  public static func complexOf(_ width: Int, _ real: Value, _ imaginary: Value) -> Value {
    .complex(width: width, real: real, imaginary: imaginary)
  }

  public static func floatFromSingle(_ value: Float) -> Value {
    .float(width: 32, bits: UInt64(value.bitPattern))
  }
  public static func floatFromDouble(_ value: Double) -> Value {
    .float(width: 64, bits: value.bitPattern)
  }

  public static func toSingle(_ value: Value) throws -> Float {
    guard case .float(_, let b) = try toFloat(value, 32) else { return 0 }
    return Float(bitPattern: UInt32(truncatingIfNeeded: b))
  }

  public static func toDouble(_ value: Value) throws -> Double {
    guard case .float(_, let b) = try toFloat(value, 64) else { return 0 }
    return Double(bitPattern: b)
  }

  private static func negateFloat(_ value: Value) -> Value {
    guard case .float(let w, let b) = value else { return value }
    return .float(width: w, bits: b ^ (1 << UInt64(w - 1)))
  }

  private static func floatOp(_ op: String, _ width: Int, _ a: Value, _ b: Value) throws -> Value {
    let ca = try floatClass(a)
    let cb = try floatClass(b)
    if ca == "nan" || cb == "nan" { return nan(width) }
    switch op {
    case "-": return try floatOp("+", width, a, negateFloat(b))
    case "+" where ca == "infinity" && cb == "infinity":
      return floatSign(a) == floatSign(b) ? a : nan(width)
    case "+" where ca == "infinity": return a
    case "+" where cb == "infinity": return b
    case "*" where (ca == "infinity" && cb == "zero") || (ca == "zero" && cb == "infinity"):
      return nan(width)
    case "*" where ca == "infinity" || cb == "infinity":
      return infinity(width, floatSign(a) ^ floatSign(b))
    case "/" where ca == "infinity" && cb == "infinity": return nan(width)
    case "/" where ca == "zero" && cb == "zero": return nan(width)
    case "/" where ca == "infinity": return infinity(width, floatSign(a) ^ floatSign(b))
    case "/" where cb == "zero": return infinity(width, floatSign(a) ^ floatSign(b))
    case "/" where cb == "infinity": return zero(width, floatSign(a) ^ floatSign(b))
    default:
      let (an, ad) = try exact(a)
      let (bn, bd) = try exact(b)
      switch op {
      case "+":
        return try floatFromRatio(width, an * bd + bn * ad, ad * bd, floatSign(a) & floatSign(b))
      case "*": return try floatFromRatio(width, an * bn, ad * bd, floatSign(a) ^ floatSign(b))
      case "/": return try floatFromRatio(width, an * bd, ad * bn, floatSign(a) ^ floatSign(b))
      default: throw Fail.with("UnknownFloatOperation", op)
      }
    }
  }

  /// IEEE arithmetic at the wider of the two widths.
  public static func floatBinary(_ op: String, _ a: Value, _ b: Value) throws -> Value {
    guard case .float(let wa, _) = a, case .float(let wb, _) = b else {
      throw Fail.with("FloatRequired", op)
    }
    let w = Swift.max(wa, wb)
    return try floatOp(op, w, toFloat(a, w), toFloat(b, w))
  }

  private static func compareRatios(_ x: (BigInt, BigInt), _ y: (BigInt, BigInt)) -> Int {
    BigInt.compare(x.0 * y.1, y.0 * x.1)
  }

  /// The order of two floats, or nil when one is NaN.
  public static func floatCompare(_ a: Value, _ b: Value) throws -> Int? {
    guard case .float(let wa, let ba) = a, case .float(let wb, let bb) = b else {
      throw Fail.with("FloatRequired")
    }
    switch (try decode(wa, ba), try decode(wb, bb)) {
    case (.nan, _), (_, .nan): return nil
    case (.infinity(let s), .infinity(let t)) where s == t: return 0
    case (.infinity(1), _): return -1
    case (_, .infinity(1)): return 1
    case (.infinity, _): return 1
    case (_, .infinity): return -1
    default: return compareRatios(try exact(a), try exact(b))
    }
  }

  private static func toComplex(_ value: Value, _ width: Int) throws -> Value {
    if case .complex(_, let r, let i) = value {
      return .complex(width: width, real: try toFloat(r, width), imaginary: try toFloat(i, width))
    }
    return .complex(width: width, real: try toFloat(value, width), imaginary: zero(width, 0))
  }

  // MARK: Text

  /// Whether a string is well-formed: a Swift String always is.
  public static func isWellFormed(_ text: String) -> Bool { true }

  /// A text's Unicode scalar values.
  public static func codePoints(_ text: String) -> [Int] {
    text.unicodeScalars.map { Int($0.value) }
  }

  private static func validUnit(_ kind: String, _ n: Int) -> Bool {
    switch kind {
    case "Bytes": return n >= 0 && n <= 255
    case "CodeUnit16", "Utf16Text": return n >= 0 && n <= 65535
    case "CodePoint", "CodePointText": return n >= 0 && n <= 0x10FFFF
    default: return n >= 0 && n <= 0x10FFFF && (n < 0xD800 || n > 0xDFFF)
    }
  }

  private static func checkedUnit(_ kind: String, _ n: Int) throws -> Int {
    if !validUnit(kind, n) { throw Fail.with("InvalidCharacter", kind) }
    return n
  }

  /// The text of Unicode scalar values.
  public static func textOfPoints<S: Sequence>(_ points: S) throws -> String
  where S.Element == Int {
    var scalars = String.UnicodeScalarView()
    for p in points {
      guard let scalar = Unicode.Scalar(UInt32(try checkedUnit("Text", p))) else {
        throw Fail.with("InvalidCharacter", "Text")
      }
      scalars.append(scalar)
    }
    return String(scalars)
  }

  /// Compare two strings by code point, which is UTF-8's byte order and
  /// LawSpec's text order.
  public static func compareText(_ a: String, _ b: String) -> Int {
    var x = a.utf8.makeIterator()
    var y = b.utf8.makeIterator()
    while true {
      switch (x.next(), y.next()) {
      case (nil, nil): return 0
      case (nil, _): return -1
      case (_, nil): return 1
      case (let p?, let q?): if p != q { return p < q ? -1 : 1 }
      }
    }
  }

  /// Compare two byte arrays as unsigned octets.
  public static func compareBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
    for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
    return order(a.count, b.count)
  }

  // MARK: Validation and conversion

  /// Check that a value belongs to a scalar or built-in container type under a
  /// machine profile, and return it.
  public static func validate(_ value: Value, _ t: TypeRef, _ bits: Int) throws -> Value {
    guard case .named(let name, let args) = t else { throw Fail.with("InvalidValue", typeKey(t)) }
    switch (name, args.count, value) {
    case ("Bool", 0, .bool), ("Text", 0, .text), ("Bytes", 0, .bytes), ("Decimal", 0, .decimal),
      ("Symbol", 0, .symbol), ("Unit", 0, .unit), ("Null", 0, .null), ("Undefined", 0, .undefined):
      return value
    case ("Char", 0, .int(let n)), ("CodePoint", 0, .int(let n)), ("CodeUnit16", 0, .int(let n)):
      guard let small = n.exactly(Int.self), small >= 0, small <= 0x10FFFF else {
        throw Fail.with("InvalidCharacter", name)
      }
      _ = try checkedUnit(name, small)
      return value
    case ("CodePointText", 0, .raw(let kind, let units)),
      ("Utf16Text", 0, .raw(let kind, let units)):
      guard kind == name else { break }
      for u in units { _ = try checkedUnit(name, u) }
      return value
    case ("Rational", 0, .ratio(let n, let d)):
      return try ratio(n, d)
    case ("Float32", 0, .float(32, _)), ("Float64", 0, .float(64, _)):
      return value
    case ("Complex64", 0, .complex(32, let r, let i)):
      return .complex(
        width: 32, real: try validate(r, .named("Float32", []), bits),
        imaginary: try validate(i, .named("Float32", []), bits))
    case ("Complex128", 0, .complex(64, let r, let i)):
      return .complex(
        width: 64, real: try validate(r, .named("Float64", []), bits),
        imaginary: try validate(i, .named("Float64", []), bits))
    case (_, 0, .int(let n)) where isIntegerType(name):
      return try checkBounds(n, name, bits)
    case ("List", 1, .list(let items)):
      return .list(try items.map { try validate($0, args[0], bits) })
    case ("Maybe", 1, .data("Maybe::Absent", let fields)) where fields.isEmpty:
      return value
    case ("Maybe", 1, .data("Maybe::Present", let fields)) where fields.count == 1:
      return .data("Maybe::Present", [try validate(fields[0], args[0], bits)])
    case ("Either", 2, .data("Either::Left", let fields)) where fields.count == 1:
      return .data("Either::Left", [try validate(fields[0], args[0], bits)])
    case ("Either", 2, .data("Either::Right", let fields)) where fields.count == 1:
      return .data("Either::Right", [try validate(fields[0], args[1], bits)])
    case ("Nullable", 1, .presence(let kind, let present)),
      ("Optional", 1, .presence(let kind, let present)):
      guard kind == name else { break }
      return .presence(kind: kind, value: try present.map { try validate($0, args[0], bits) })
    default:
      break
    }
    throw Fail.with("InvalidValue", typeKey(t))
  }

  /// An explicit conversion (`x :: T`): exact numbers convert exactly or fail,
  /// floats round once, and anything else is validated.
  public static func convert(_ value: Value, _ t: TypeRef, _ bits: Int) throws -> Value {
    guard case .named(let name, let args) = t else { return try validate(value, t, bits) }
    switch (name, args.count) {
    case ("Rational", 0):
      let (n, d) = try exact(value)
      return try ratio(n, d)
    case ("Decimal", 0):
      let (n, d) = try exact(value)
      return try finiteDecimal(n, d)
    case ("Float32", 0): return try toFloat(value, 32)
    case ("Float64", 0): return try toFloat(value, 64)
    case ("Complex64", 0): return try toComplex(value, 32)
    case ("Complex128", 0): return try toComplex(value, 64)
    case (_, 0) where isIntegerType(name):
      let (n, d) = try exact(value)
      let (q, r) = n.quotientAndRemainder(dividingBy: d)
      if !r.isZero { throw Fail.with("FractionalConversion", name) }
      return try checkBounds(q, name, bits)
    case ("Nullable", 1), ("Optional", 1):
      if name == "Nullable", case .null = value { return .presence(kind: "Nullable", value: nil) }
      if name == "Optional", case .undefined = value {
        return .presence(kind: "Optional", value: nil)
      }
      if case .presence(let kind, let present) = value, kind == name {
        return .presence(kind: kind, value: try present.map { try convert($0, args[0], bits) })
      }
      return try validate(value, t, bits)
    default:
      return try validate(value, t, bits)
    }
  }

  // MARK: Equality, order and arithmetic

  /// LawSpec equality: structural, exact across exact numbers, and false for a
  /// NaN, even inside a container.
  public static func equal(_ a: Value, _ b: Value) -> Bool {
    switch (a, b) {
    case (.float, .float): return ((try? floatCompare(a, b)) ?? nil) == 0
    case (.complex(_, let r1, let i1), .complex(_, let r2, let i2)):
      return equal(r1, r2) && equal(i1, i2)
    case (.complex(let w, let r, let i), .float): return equal(r, b) && equal(i, zero(w, 0))
    case (.float, .complex): return equal(b, a)
    case (.symbol(let x, _), .symbol(let y, _)): return x === y
    case (.presence(let k1, let x?), .presence(let k2, let y?)): return k1 == k2 && equal(x, y)
    case (.presence(let k1, nil), .presence(let k2, nil)): return k1 == k2
    case (.data(let t1, let f1), .data(let t2, let f2))
    where t1 == "lawspec.collections::type::EqSet::EqSetItems" && t2 == t1:
      guard f1.count == 1, f2.count == 1, case .list(let x) = f1[0], case .list(let y) = f2[0]
      else { return false }
      return x.allSatisfy { value in y.contains { equal(value, $0) } }
        && y.allSatisfy { value in x.contains { equal(value, $0) } }
    case (.data(let t1, let f1), .data(let t2, let f2)): return t1 == t2 && equalLists(f1, f2)
    case (.list(let x), .list(let y)): return equalLists(x, y)
    case _ where isExact(a) && isExact(b):
      guard let x = try? exact(a), let y = try? exact(b) else { return false }
      return compareRatios(x, y) == 0
    case (.bytes(let x), .bytes(let y)): return x == y
    case (.raw(let k1, let u1), .raw(let k2, let u2)): return k1 == k2 && u1 == u2
    case (.handle(let n1, let i1), .handle(let n2, let i2)):
      return n1 == n2 && HandleIdentity.same(i1, i2)
    case (.bool(let x), .bool(let y)): return x == y
    case (.text(let x), .text(let y)): return String.portableEqual(x, y)
    case (.unit, .unit), (.null, .null), (.undefined, .undefined): return true
    default: return false
    }
  }

  public static func distinctMembers(_ items: [Value]) -> Bool {
    for (index, value) in items.enumerated() {
      if items[..<index].contains(where: { equal(value, $0) }) { return false }
    }
    return true
  }

  private static func equalLists(_ xs: [Value], _ ys: [Value]) -> Bool {
    xs.count == ys.count && zip(xs, ys).allSatisfy { equal($0, $1) }
  }

  /// LawSpec's portable total order of keys. Floats, symbols and distinct
  /// handles have no portable order.
  public static func compareValues(_ a: Value, _ b: Value) throws -> Int {
    switch (a, b) {
    case (.bool(let x), .bool(let y)): return x == y ? 0 : (x ? 1 : -1)
    case (.text(let x), .text(let y)): return compareText(x, y)
    case (.bytes(let x), .bytes(let y)): return compareBytes(x, y)
    case (.raw(let k1, let x), .raw(let k2, let y)) where k1 == k2:
      return [Int].portableCompare(x, y)
    case (.presence(let k1, nil), .presence(let k2, nil)) where k1 == k2: return 0
    case (.presence(let k1, nil), .presence(let k2, _?)) where k1 == k2: return -1
    case (.presence(let k1, _?), .presence(let k2, nil)) where k1 == k2: return 1
    case (.presence(let k1, let x?), .presence(let k2, let y?)) where k1 == k2:
      return try compareValues(x, y)
    case (.data("Maybe::Absent", let f), .data("Maybe::Present", _)) where f.isEmpty: return -1
    case (.data("Maybe::Present", _), .data("Maybe::Absent", let f)) where f.isEmpty: return 1
    case (.data(let t1, let f1), .data(let t2, let f2)) where t1 == t2:
      return try compareLists(f1, f2)
    case (.data(let t1, _), .data(let t2, _)): return compareText(t1, t2)
    case (.list(let x), .list(let y)): return try compareLists(x, y)
    case (.handle(let n1, let i1), .handle(let n2, let i2))
    where n1 == n2 && HandleIdentity.same(i1, i2): return 0
    case (.unit, .unit), (.null, .null), (.undefined, .undefined): return 0
    case _ where isExact(a) && isExact(b): return compareRatios(try exact(a), try exact(b))
    default: throw Fail.with("NoPortableOrder")
    }
  }

  private static func compareLists(_ xs: [Value], _ ys: [Value]) throws -> Int {
    for (x, y) in zip(xs, ys) {
      let c = try compareValues(x, y)
      if c != 0 { return c }
    }
    return order(xs.count, ys.count)
  }

  /// A value's negation.
  public static func negate(_ value: Value) throws -> Value {
    switch value {
    case .int(let n): return .int(-n)
    case .ratio(let n, let d): return try ratio(-n, d)
    case .decimal(let c, let e): return .decimal(-c, e)
    case .float: return negateFloat(value)
    case .complex(let w, let r, let i):
      return .complex(width: w, real: try negate(r), imaginary: try negate(i))
    default: throw Fail.with("NumberRequired", "negate")
    }
  }

  private static func inexactWidth(_ key: String) -> Int {
    switch key {
    case "Float32", "Complex64": return 32
    case "Float64", "Complex128": return 64
    default: return 0
    }
  }

  private static func isComplexType(_ key: String) -> Bool {
    key == "Complex64" || key == "Complex128"
  }

  private static func relation(_ op: String, _ ordering: Int?) throws -> Bool {
    guard let n = ordering else { return false }
    switch op {
    case "<": return n < 0
    case "<=": return n <= 0
    case ">": return n > 0
    case ">=": return n >= 0
    default: throw Fail.with("UnknownRelation", op)
    }
  }

  private static func exactBinary(_ op: String, _ a: Value, _ b: Value, _ ta: String, _ tb: String)
    throws -> Value
  {
    if case .int(let x) = a, case .int(let y) = b {
      switch op {
      case "pow" where !y.isNegative:
        guard let e = y.exactly(Int.self), e <= Int(Int32.max) else {
          throw Fail.with("InvalidExactOperation", op)
        }
        return .int(x.power(e))
      case "quot" where !y.isZero: return .int(x / y)
      case "rem" where !y.isZero: return .int(x % y)
      default: break
      }
    }
    let (an, ad) = try exact(a)
    let (bn, bd) = try exact(b)
    let n: BigInt
    let d: BigInt
    switch op {
    case "+": (n, d) = (an * bd + bn * ad, ad * bd)
    case "-": (n, d) = (an * bd - bn * ad, ad * bd)
    case "*": (n, d) = (an * bn, ad * bd)
    case "/": (n, d) = (an * bd, ad * bn)
    default: throw Fail.with("InvalidExactOperation", op)
    }
    let r = try ratio(n, d)
    if op == "/" || ta == "Rational" || tb == "Rational" { return r }
    if ta == "Decimal" || tb == "Decimal" { return try finiteDecimal(n, d) }
    if case .ratio(let i, _) = r { return .int(i) }
    return r
  }

  private static func complexBinary(_ op: String, _ a: Value, _ b: Value) throws -> Value {
    guard case .complex(let w, let x, let y) = a, case .complex(_, let u, let v) = b else {
      throw Fail.with("ComplexRequired", op)
    }
    let f = floatBinary
    let r: Value
    let i: Value
    switch op {
    case "+", "-":
      r = try f(op, x, u)
      i = try f(op, y, v)
    case "*":
      r = try f("-", f("*", x, u), f("*", y, v))
      i = try f("+", f("*", x, v), f("*", y, u))
    case "/":
      let den = try f("+", f("*", u, u), f("*", v, v))
      r = try f("/", f("+", f("*", x, u), f("*", y, v)), den)
      i = try f("/", f("-", f("*", y, u), f("*", x, v)), den)
    default:
      throw Fail.with("UnknownComplexOperation", op)
    }
    return .complex(width: w, real: r, imaginary: i)
  }

  /// A binary operator on two values of the given types (by key).
  public static func binary(_ op: String, _ a: Value, _ b: Value, _ ta: String, _ tb: String) throws
    -> Value
  {
    switch op {
    case "==": return .bool(equal(a, b))
    case "!=": return .bool(!equal(a, b))
    case "<", "<=", ">", ">=":
      let ordering =
        (inexactWidth(ta) > 0 || inexactWidth(tb) > 0)
        ? try floatCompare(a, b) : try compareValues(a, b)
      return .bool(try relation(op, ordering))
    default:
      if (inexactWidth(ta) > 0) != (inexactWidth(tb) > 0) {
        throw Fail.with("ExactInexactMixing", op)
      }
      let width = Swift.max(inexactWidth(ta), inexactWidth(tb))
      if width == 0 { return try exactBinary(op, a, b, ta, tb) }
      if isComplexType(ta) || isComplexType(tb) {
        return try complexBinary(op, toComplex(a, width), toComplex(b, width))
      }
      return try floatBinary(op, a, b)
    }
  }

  // MARK: Helpers

  private static func sequenceItems(_ value: Value, _ kind: String) throws -> [Value] {
    switch value {
    case .list(let items): return items
    case .text(let s) where kind == "Text":
      return s.unicodeScalars.map { .int(BigInt(Int($0.value))) }
    case .text(let s): return s.utf8.map { .int(BigInt(Int($0))) }
    case .bytes(let b): return b.map { .int(BigInt(Int($0))) }
    default: throw Fail.with("SequenceRequired", kind)
    }
  }

  private static func sequenceLike(_ value: Value, _ kind: String, _ items: [Value]) throws -> Value
  {
    // Only text and bytes are made of integers; a list keeps its items.
    func ints() throws -> [Int] {
      try items.map { item in
        guard case .int(let n) = item, let small = n.exactly(Int.self) else {
          throw Fail.with("SequenceRequired", kind)
        }
        return small
      }
    }
    switch value {
    case .list: return .list(items)
    case .text where kind == "Text": return .text(try textOfPoints(ints()))
    default: return .bytes(try ints().map { UInt8(truncatingIfNeeded: $0) })
    }
  }

  private static func integer(_ value: Value) throws -> BigInt {
    guard case .int(let n) = value else { throw Fail.with("IntegerRequired") }
    return n
  }

  private static func text(_ value: Value) throws -> String {
    guard case .text(let s) = value else { throw Fail.with("TextRequired") }
    return s
  }

  private static func clamp(_ n: BigInt, _ lo: BigInt, _ hi: BigInt) -> BigInt {
    n < lo ? lo : (n > hi ? hi : n)
  }

  /// A built-in helper by name, with its arguments and their type keys.
  public static func helper(_ name: String, _ values: [Value], _ types: [String], _ bits: Int)
    throws -> Value
  {
    switch (name, values.count) {
    case ("isNaN", 1): return .bool(try floatClass(values[0]) == "nan")
    case ("isInfinite", 1): return .bool(try floatClass(values[0]) == "infinity")
    case ("isFinite", 1):
      let c = try floatClass(values[0])
      return .bool(c == "finite" || c == "zero")
    case ("isNegativeZero", 1):
      return .bool(try floatClass(values[0]) == "zero" && floatSign(values[0]) == 1)
    case ("length", 1):
      switch values[0] {
      case .list(let items): return .int(BigInt(items.count))
      case .bytes(let b): return .int(BigInt(b.count))
      case .text(let s): return .int(BigInt(s.unicodeScalars.count))
      case .raw(_, let units): return .int(BigInt(units.count))
      default: break
      }
    case ("real", 1):
      if case .complex(_, let r, _) = values[0] { return r }
    case ("imag", 1), ("imaginary", 1):
      if case .complex(_, _, let i) = values[0] { return i }
    case ("conjugate", 1):
      if case .complex(let w, let r, let i) = values[0] {
        return .complex(width: w, real: r, imaginary: try negate(i))
      }
    case ("abs", 1):
      if isExact(values[0]) {
        return try exact(values[0]).0.isNegative ? try negate(values[0]) : values[0]
      }
      if case .float(let w, let b) = values[0] {
        return .float(width: w, bits: b & ((1 << UInt64(w - 1)) - 1))
      }
    case ("round", 2):
      if case .int(let placesValue) = values[1], let places = placesValue.exactly(Int.self) {
        let (n, d) = try exact(values[0])
        let (sn, sd) = places >= 0 ? (n * pow10(places), d) : (n, d * pow10(-places))
        let q = roundRatio(sn.magnitude, sd)
        return .decimal(sn.isNegative ? -q : q, -places)
      }
    case ("startsWith", 2):
      if case .text(let t) = values[0], case .text(let p) = values[1] {
        return .bool(t.unicodeScalars.starts(with: p.unicodeScalars))
      }
    case ("endsWith", 2):
      if case .text(let t) = values[0], case .text(let s) = values[1] {
        return .bool(t.unicodeScalars.reversed().starts(with: s.unicodeScalars.reversed()))
      }
    case ("textContains", 2):
      if case .text(let t) = values[0], case .text(let p) = values[1] {
        return .bool(Typed.contains(t, p))
      }
    case ("checked", 1): return .bool(true)
    case ("select", 3):
      if case .bool(let c) = values[0] { return c ? values[1] : values[2] }
    case ("compare", 2):
      let c = try compareValues(values[0], values[1])
      let tag = c < 0 ? "Less" : (c == 0 ? "Equal" : "Greater")
      return .data("lawspec.collections::type::Ordering::" + tag, [])
    case ("isPresent", 1):
      if case .presence(_, let p) = values[0] { return .bool(p != nil) }
    case ("presentValue", 1):
      if case .presence(_, let p) = values[0] {
        guard let v = p else { throw Fail.with("AbsentPresenceValue") }
        return v
      }
    case ("negate", 1): return try negate(values[0])
    case ("append", 2):
      switch (values[0], values[1]) {
      case (.list(let a), .list(let b)): return .list(a + b)
      case (.text(let a), .text(let b)): return .text(a + b)
      case (.bytes(let a), .bytes(let b)): return .bytes(a + b)
      default: break
      }
    case ("slice", 3):
      if case .int(let from) = values[1], case .int(let until) = values[2] {
        let kind = types.first ?? ""
        let items = try sequenceItems(values[0], kind)
        let count = BigInt(items.count)
        let i = clamp(from, .zero, count)
        let j = clamp(until, i, count)
        let lo = i.exactly(Int.self) ?? 0
        let hi = j.exactly(Int.self) ?? 0
        return try sequenceLike(values[0], kind, Array(items[lo..<hi]))
      }
    case ("at", 2):
      if case .int(let i) = values[1] {
        let items = try sequenceItems(values[0], types.first ?? "")
        if !i.isNegative, let k = i.exactly(Int.self), k < items.count {
          return .data("Maybe::Present", [items[k]])
        }
        return .data("Maybe::Absent", [])
      }
    case ("range", 2):
      if case .int(let lo) = values[0], case .int(let hi) = values[1] {
        var result = [Value]()
        var n = lo
        while n < hi {
          result.append(.int(n))
          n += .one
        }
        return .list(result)
      }
    case ("octets", 1):
      if case .bytes(let b) = values[0] { return .list(b.map { .int(BigInt(Int($0))) }) }
    case ("bytesOf", 1):
      if case .list(let items) = values[0] {
        return .bytes(
          try items.map { UInt8(truncatingIfNeeded: try integer($0).truncated(Int.self)) })
      }
    case ("utf8", 1):
      if case .text(let t) = values[0] { return .bytes(Array(t.utf8)) }
    case ("utf16", 1):
      if case .text(let t) = values[0] {
        return .raw(kind: "Utf16Text", units: t.utf16.map { Int($0) })
      }
    case ("textOf", 1):
      if case .int(let n) = values[0] { return .text(n.description) }
    case ("join", 2):
      if case .text(let separator) = values[0], case .list(let parts) = values[1] {
        return .text(try parts.map(text).joined(separator: separator))
      }
    case ("split", 2):
      if case .text(let separator) = values[0], case .text(let t) = values[1] {
        return .list(textSplit(separator, t).map { .text($0) })
      }
    case ("trim", 1):
      if case .text(let t) = values[0] { return .text(textTrim(t)) }
    case ("isUnicodeWhitespace", 1):
      if case .text(let t) = values[0] { return .bool(textIsUnicodeWhitespace(t)) }
    case ("trimAsciiControl", 1):
      if case .text(let t) = values[0] { return .text(textTrimAsciiControl(t)) }
    case ("caseFold", 1):
      if case .text(let t) = values[0] { return .text(textCaseFold(t)) }
    case ("blake3", 1):
      if case .bytes(let data) = values[0] { return .bytes(Blake3.hash(data)) }
    case ("blake3Keyed", 2):
      if case .bytes(let key) = values[0], case .bytes(let data) = values[1] {
        return .bytes(try Blake3.keyedHash(key, data))
      }
    case ("blake3DeriveKey", 2):
      if case .text(let context) = values[0], case .bytes(let data) = values[1] {
        return .bytes(Blake3.deriveKey(context, data))
      }
    case ("words", 1):
      if case .text(let t) = values[0] { return .list(textWords(t).map { .text($0) }) }
    case ("lines", 1):
      if case .text(let t) = values[0] { return .list(textLines(t).map { .text($0) }) }
    case ("quot", 2), ("rem", 2), ("pow", 2):
      return try binary(name, values[0], values[1], types[0], types[1])
    default:
      break
    }
    if values.count == 1 { return try convert(values[0], typeOf(name), bits) }
    throw Fail.with("UnknownHelper", name)
  }

  /// Unicode White_Space, the same set on every target.
  public static func textWhiteSpace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
      0x3000:
      return true
    default:
      return false
    }
  }

  private static func textOf(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
    var view = String.UnicodeScalarView()
    view.append(contentsOf: scalars)
    return String(view)
  }

  /// The pieces between occurrences of a separator; an empty separator divides
  /// nothing.
  public static func textSplit(_ separator: String, _ text: String) -> [String] {
    let mark = Array(separator.unicodeScalars)
    if mark.isEmpty { return [text] }
    let scalars = Array(text.unicodeScalars)
    var pieces: [String] = []
    var start = 0
    var at = 0
    while at + mark.count <= scalars.count {
      if scalars[at..<(at + mark.count)].elementsEqual(mark) {
        pieces.append(textOf(scalars[start..<at]))
        at += mark.count
        start = at
      } else {
        at += 1
      }
    }
    pieces.append(textOf(scalars[start...]))
    return pieces
  }

  public static func textTrim(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    var first = 0
    var last = scalars.count
    while first < last && textWhiteSpace(scalars[first]) { first += 1 }
    while last > first && textWhiteSpace(scalars[last - 1]) { last -= 1 }
    return textOf(scalars[first..<last])
  }

  /// Whether every code point is Unicode White_Space; the empty text is.
  public static func textIsUnicodeWhitespace(_ text: String) -> Bool {
    text.unicodeScalars.allSatisfy(textWhiteSpace)
  }

  /// The text without the code points up to U+0020 at its two ends.
  public static func textTrimAsciiControl(_ text: String) -> String {
    let scalars = Array(text.unicodeScalars)
    var first = 0
    var last = scalars.count
    while first < last && scalars[first].value <= 0x20 { first += 1 }
    while last > first && scalars[last - 1].value <= 0x20 { last -= 1 }
    return textOf(scalars[first..<last])
  }

  /// Unicode 17.0.0 full default case folding (CaseFolding.txt, statuses C and F), the
  /// mapping prelude.caseFold applies: "code:folded" pairs in hex, the folded code
  /// points separated by spaces. test/RestrictionCaseFoldSpec.hs checks that every
  /// runtime's copy is the pinned file's. ref:DEC-restriction-case-fold
  static let caseFoldTable = [
    "41:61;42:62;43:63;44:64;45:65;46:66;47:67;48:68;49:69;4a:6a;",
    "4b:6b;4c:6c;4d:6d;4e:6e;4f:6f;50:70;51:71;52:72;53:73;54:74;",
    "55:75;56:76;57:77;58:78;59:79;5a:7a;b5:3bc;c0:e0;c1:e1;c2:e2;",
    "c3:e3;c4:e4;c5:e5;c6:e6;c7:e7;c8:e8;c9:e9;ca:ea;cb:eb;cc:ec;",
    "cd:ed;ce:ee;cf:ef;d0:f0;d1:f1;d2:f2;d3:f3;d4:f4;d5:f5;d6:f6;",
    "d8:f8;d9:f9;da:fa;db:fb;dc:fc;dd:fd;de:fe;df:73 73;100:101;",
    "102:103;104:105;106:107;108:109;10a:10b;10c:10d;10e:10f;110:111;",
    "112:113;114:115;116:117;118:119;11a:11b;11c:11d;11e:11f;120:121;",
    "122:123;124:125;126:127;128:129;12a:12b;12c:12d;12e:12f;",
    "130:69 307;132:133;134:135;136:137;139:13a;13b:13c;13d:13e;",
    "13f:140;141:142;143:144;145:146;147:148;149:2bc 6e;14a:14b;",
    "14c:14d;14e:14f;150:151;152:153;154:155;156:157;158:159;15a:15b;",
    "15c:15d;15e:15f;160:161;162:163;164:165;166:167;168:169;16a:16b;",
    "16c:16d;16e:16f;170:171;172:173;174:175;176:177;178:ff;179:17a;",
    "17b:17c;17d:17e;17f:73;181:253;182:183;184:185;186:254;187:188;",
    "189:256;18a:257;18b:18c;18e:1dd;18f:259;190:25b;191:192;193:260;",
    "194:263;196:269;197:268;198:199;19c:26f;19d:272;19f:275;1a0:1a1;",
    "1a2:1a3;1a4:1a5;1a6:280;1a7:1a8;1a9:283;1ac:1ad;1ae:288;1af:1b0;",
    "1b1:28a;1b2:28b;1b3:1b4;1b5:1b6;1b7:292;1b8:1b9;1bc:1bd;1c4:1c6;",
    "1c5:1c6;1c7:1c9;1c8:1c9;1ca:1cc;1cb:1cc;1cd:1ce;1cf:1d0;1d1:1d2;",
    "1d3:1d4;1d5:1d6;1d7:1d8;1d9:1da;1db:1dc;1de:1df;1e0:1e1;1e2:1e3;",
    "1e4:1e5;1e6:1e7;1e8:1e9;1ea:1eb;1ec:1ed;1ee:1ef;1f0:6a 30c;",
    "1f1:1f3;1f2:1f3;1f4:1f5;1f6:195;1f7:1bf;1f8:1f9;1fa:1fb;1fc:1fd;",
    "1fe:1ff;200:201;202:203;204:205;206:207;208:209;20a:20b;20c:20d;",
    "20e:20f;210:211;212:213;214:215;216:217;218:219;21a:21b;21c:21d;",
    "21e:21f;220:19e;222:223;224:225;226:227;228:229;22a:22b;22c:22d;",
    "22e:22f;230:231;232:233;23a:2c65;23b:23c;23d:19a;23e:2c66;",
    "241:242;243:180;244:289;245:28c;246:247;248:249;24a:24b;24c:24d;",
    "24e:24f;345:3b9;370:371;372:373;376:377;37f:3f3;386:3ac;388:3ad;",
    "389:3ae;38a:3af;38c:3cc;38e:3cd;38f:3ce;390:3b9 308 301;391:3b1;",
    "392:3b2;393:3b3;394:3b4;395:3b5;396:3b6;397:3b7;398:3b8;399:3b9;",
    "39a:3ba;39b:3bb;39c:3bc;39d:3bd;39e:3be;39f:3bf;3a0:3c0;3a1:3c1;",
    "3a3:3c3;3a4:3c4;3a5:3c5;3a6:3c6;3a7:3c7;3a8:3c8;3a9:3c9;3aa:3ca;",
    "3ab:3cb;3b0:3c5 308 301;3c2:3c3;3cf:3d7;3d0:3b2;3d1:3b8;3d5:3c6;",
    "3d6:3c0;3d8:3d9;3da:3db;3dc:3dd;3de:3df;3e0:3e1;3e2:3e3;3e4:3e5;",
    "3e6:3e7;3e8:3e9;3ea:3eb;3ec:3ed;3ee:3ef;3f0:3ba;3f1:3c1;3f4:3b8;",
    "3f5:3b5;3f7:3f8;3f9:3f2;3fa:3fb;3fd:37b;3fe:37c;3ff:37d;400:450;",
    "401:451;402:452;403:453;404:454;405:455;406:456;407:457;408:458;",
    "409:459;40a:45a;40b:45b;40c:45c;40d:45d;40e:45e;40f:45f;410:430;",
    "411:431;412:432;413:433;414:434;415:435;416:436;417:437;418:438;",
    "419:439;41a:43a;41b:43b;41c:43c;41d:43d;41e:43e;41f:43f;420:440;",
    "421:441;422:442;423:443;424:444;425:445;426:446;427:447;428:448;",
    "429:449;42a:44a;42b:44b;42c:44c;42d:44d;42e:44e;42f:44f;460:461;",
    "462:463;464:465;466:467;468:469;46a:46b;46c:46d;46e:46f;470:471;",
    "472:473;474:475;476:477;478:479;47a:47b;47c:47d;47e:47f;480:481;",
    "48a:48b;48c:48d;48e:48f;490:491;492:493;494:495;496:497;498:499;",
    "49a:49b;49c:49d;49e:49f;4a0:4a1;4a2:4a3;4a4:4a5;4a6:4a7;4a8:4a9;",
    "4aa:4ab;4ac:4ad;4ae:4af;4b0:4b1;4b2:4b3;4b4:4b5;4b6:4b7;4b8:4b9;",
    "4ba:4bb;4bc:4bd;4be:4bf;4c0:4cf;4c1:4c2;4c3:4c4;4c5:4c6;4c7:4c8;",
    "4c9:4ca;4cb:4cc;4cd:4ce;4d0:4d1;4d2:4d3;4d4:4d5;4d6:4d7;4d8:4d9;",
    "4da:4db;4dc:4dd;4de:4df;4e0:4e1;4e2:4e3;4e4:4e5;4e6:4e7;4e8:4e9;",
    "4ea:4eb;4ec:4ed;4ee:4ef;4f0:4f1;4f2:4f3;4f4:4f5;4f6:4f7;4f8:4f9;",
    "4fa:4fb;4fc:4fd;4fe:4ff;500:501;502:503;504:505;506:507;508:509;",
    "50a:50b;50c:50d;50e:50f;510:511;512:513;514:515;516:517;518:519;",
    "51a:51b;51c:51d;51e:51f;520:521;522:523;524:525;526:527;528:529;",
    "52a:52b;52c:52d;52e:52f;531:561;532:562;533:563;534:564;535:565;",
    "536:566;537:567;538:568;539:569;53a:56a;53b:56b;53c:56c;53d:56d;",
    "53e:56e;53f:56f;540:570;541:571;542:572;543:573;544:574;545:575;",
    "546:576;547:577;548:578;549:579;54a:57a;54b:57b;54c:57c;54d:57d;",
    "54e:57e;54f:57f;550:580;551:581;552:582;553:583;554:584;555:585;",
    "556:586;587:565 582;10a0:2d00;10a1:2d01;10a2:2d02;10a3:2d03;",
    "10a4:2d04;10a5:2d05;10a6:2d06;10a7:2d07;10a8:2d08;10a9:2d09;",
    "10aa:2d0a;10ab:2d0b;10ac:2d0c;10ad:2d0d;10ae:2d0e;10af:2d0f;",
    "10b0:2d10;10b1:2d11;10b2:2d12;10b3:2d13;10b4:2d14;10b5:2d15;",
    "10b6:2d16;10b7:2d17;10b8:2d18;10b9:2d19;10ba:2d1a;10bb:2d1b;",
    "10bc:2d1c;10bd:2d1d;10be:2d1e;10bf:2d1f;10c0:2d20;10c1:2d21;",
    "10c2:2d22;10c3:2d23;10c4:2d24;10c5:2d25;10c7:2d27;10cd:2d2d;",
    "13f8:13f0;13f9:13f1;13fa:13f2;13fb:13f3;13fc:13f4;13fd:13f5;",
    "1c80:432;1c81:434;1c82:43e;1c83:441;1c84:442;1c85:442;1c86:44a;",
    "1c87:463;1c88:a64b;1c89:1c8a;1c90:10d0;1c91:10d1;1c92:10d2;",
    "1c93:10d3;1c94:10d4;1c95:10d5;1c96:10d6;1c97:10d7;1c98:10d8;",
    "1c99:10d9;1c9a:10da;1c9b:10db;1c9c:10dc;1c9d:10dd;1c9e:10de;",
    "1c9f:10df;1ca0:10e0;1ca1:10e1;1ca2:10e2;1ca3:10e3;1ca4:10e4;",
    "1ca5:10e5;1ca6:10e6;1ca7:10e7;1ca8:10e8;1ca9:10e9;1caa:10ea;",
    "1cab:10eb;1cac:10ec;1cad:10ed;1cae:10ee;1caf:10ef;1cb0:10f0;",
    "1cb1:10f1;1cb2:10f2;1cb3:10f3;1cb4:10f4;1cb5:10f5;1cb6:10f6;",
    "1cb7:10f7;1cb8:10f8;1cb9:10f9;1cba:10fa;1cbd:10fd;1cbe:10fe;",
    "1cbf:10ff;1e00:1e01;1e02:1e03;1e04:1e05;1e06:1e07;1e08:1e09;",
    "1e0a:1e0b;1e0c:1e0d;1e0e:1e0f;1e10:1e11;1e12:1e13;1e14:1e15;",
    "1e16:1e17;1e18:1e19;1e1a:1e1b;1e1c:1e1d;1e1e:1e1f;1e20:1e21;",
    "1e22:1e23;1e24:1e25;1e26:1e27;1e28:1e29;1e2a:1e2b;1e2c:1e2d;",
    "1e2e:1e2f;1e30:1e31;1e32:1e33;1e34:1e35;1e36:1e37;1e38:1e39;",
    "1e3a:1e3b;1e3c:1e3d;1e3e:1e3f;1e40:1e41;1e42:1e43;1e44:1e45;",
    "1e46:1e47;1e48:1e49;1e4a:1e4b;1e4c:1e4d;1e4e:1e4f;1e50:1e51;",
    "1e52:1e53;1e54:1e55;1e56:1e57;1e58:1e59;1e5a:1e5b;1e5c:1e5d;",
    "1e5e:1e5f;1e60:1e61;1e62:1e63;1e64:1e65;1e66:1e67;1e68:1e69;",
    "1e6a:1e6b;1e6c:1e6d;1e6e:1e6f;1e70:1e71;1e72:1e73;1e74:1e75;",
    "1e76:1e77;1e78:1e79;1e7a:1e7b;1e7c:1e7d;1e7e:1e7f;1e80:1e81;",
    "1e82:1e83;1e84:1e85;1e86:1e87;1e88:1e89;1e8a:1e8b;1e8c:1e8d;",
    "1e8e:1e8f;1e90:1e91;1e92:1e93;1e94:1e95;1e96:68 331;1e97:74 308;",
    "1e98:77 30a;1e99:79 30a;1e9a:61 2be;1e9b:1e61;1e9e:73 73;",
    "1ea0:1ea1;1ea2:1ea3;1ea4:1ea5;1ea6:1ea7;1ea8:1ea9;1eaa:1eab;",
    "1eac:1ead;1eae:1eaf;1eb0:1eb1;1eb2:1eb3;1eb4:1eb5;1eb6:1eb7;",
    "1eb8:1eb9;1eba:1ebb;1ebc:1ebd;1ebe:1ebf;1ec0:1ec1;1ec2:1ec3;",
    "1ec4:1ec5;1ec6:1ec7;1ec8:1ec9;1eca:1ecb;1ecc:1ecd;1ece:1ecf;",
    "1ed0:1ed1;1ed2:1ed3;1ed4:1ed5;1ed6:1ed7;1ed8:1ed9;1eda:1edb;",
    "1edc:1edd;1ede:1edf;1ee0:1ee1;1ee2:1ee3;1ee4:1ee5;1ee6:1ee7;",
    "1ee8:1ee9;1eea:1eeb;1eec:1eed;1eee:1eef;1ef0:1ef1;1ef2:1ef3;",
    "1ef4:1ef5;1ef6:1ef7;1ef8:1ef9;1efa:1efb;1efc:1efd;1efe:1eff;",
    "1f08:1f00;1f09:1f01;1f0a:1f02;1f0b:1f03;1f0c:1f04;1f0d:1f05;",
    "1f0e:1f06;1f0f:1f07;1f18:1f10;1f19:1f11;1f1a:1f12;1f1b:1f13;",
    "1f1c:1f14;1f1d:1f15;1f28:1f20;1f29:1f21;1f2a:1f22;1f2b:1f23;",
    "1f2c:1f24;1f2d:1f25;1f2e:1f26;1f2f:1f27;1f38:1f30;1f39:1f31;",
    "1f3a:1f32;1f3b:1f33;1f3c:1f34;1f3d:1f35;1f3e:1f36;1f3f:1f37;",
    "1f48:1f40;1f49:1f41;1f4a:1f42;1f4b:1f43;1f4c:1f44;1f4d:1f45;",
    "1f50:3c5 313;1f52:3c5 313 300;1f54:3c5 313 301;1f56:3c5 313 342;",
    "1f59:1f51;1f5b:1f53;1f5d:1f55;1f5f:1f57;1f68:1f60;1f69:1f61;",
    "1f6a:1f62;1f6b:1f63;1f6c:1f64;1f6d:1f65;1f6e:1f66;1f6f:1f67;",
    "1f80:1f00 3b9;1f81:1f01 3b9;1f82:1f02 3b9;1f83:1f03 3b9;",
    "1f84:1f04 3b9;1f85:1f05 3b9;1f86:1f06 3b9;1f87:1f07 3b9;",
    "1f88:1f00 3b9;1f89:1f01 3b9;1f8a:1f02 3b9;1f8b:1f03 3b9;",
    "1f8c:1f04 3b9;1f8d:1f05 3b9;1f8e:1f06 3b9;1f8f:1f07 3b9;",
    "1f90:1f20 3b9;1f91:1f21 3b9;1f92:1f22 3b9;1f93:1f23 3b9;",
    "1f94:1f24 3b9;1f95:1f25 3b9;1f96:1f26 3b9;1f97:1f27 3b9;",
    "1f98:1f20 3b9;1f99:1f21 3b9;1f9a:1f22 3b9;1f9b:1f23 3b9;",
    "1f9c:1f24 3b9;1f9d:1f25 3b9;1f9e:1f26 3b9;1f9f:1f27 3b9;",
    "1fa0:1f60 3b9;1fa1:1f61 3b9;1fa2:1f62 3b9;1fa3:1f63 3b9;",
    "1fa4:1f64 3b9;1fa5:1f65 3b9;1fa6:1f66 3b9;1fa7:1f67 3b9;",
    "1fa8:1f60 3b9;1fa9:1f61 3b9;1faa:1f62 3b9;1fab:1f63 3b9;",
    "1fac:1f64 3b9;1fad:1f65 3b9;1fae:1f66 3b9;1faf:1f67 3b9;",
    "1fb2:1f70 3b9;1fb3:3b1 3b9;1fb4:3ac 3b9;1fb6:3b1 342;",
    "1fb7:3b1 342 3b9;1fb8:1fb0;1fb9:1fb1;1fba:1f70;1fbb:1f71;",
    "1fbc:3b1 3b9;1fbe:3b9;1fc2:1f74 3b9;1fc3:3b7 3b9;1fc4:3ae 3b9;",
    "1fc6:3b7 342;1fc7:3b7 342 3b9;1fc8:1f72;1fc9:1f73;1fca:1f74;",
    "1fcb:1f75;1fcc:3b7 3b9;1fd2:3b9 308 300;1fd3:3b9 308 301;",
    "1fd6:3b9 342;1fd7:3b9 308 342;1fd8:1fd0;1fd9:1fd1;1fda:1f76;",
    "1fdb:1f77;1fe2:3c5 308 300;1fe3:3c5 308 301;1fe4:3c1 313;",
    "1fe6:3c5 342;1fe7:3c5 308 342;1fe8:1fe0;1fe9:1fe1;1fea:1f7a;",
    "1feb:1f7b;1fec:1fe5;1ff2:1f7c 3b9;1ff3:3c9 3b9;1ff4:3ce 3b9;",
    "1ff6:3c9 342;1ff7:3c9 342 3b9;1ff8:1f78;1ff9:1f79;1ffa:1f7c;",
    "1ffb:1f7d;1ffc:3c9 3b9;2126:3c9;212a:6b;212b:e5;2132:214e;",
    "2160:2170;2161:2171;2162:2172;2163:2173;2164:2174;2165:2175;",
    "2166:2176;2167:2177;2168:2178;2169:2179;216a:217a;216b:217b;",
    "216c:217c;216d:217d;216e:217e;216f:217f;2183:2184;24b6:24d0;",
    "24b7:24d1;24b8:24d2;24b9:24d3;24ba:24d4;24bb:24d5;24bc:24d6;",
    "24bd:24d7;24be:24d8;24bf:24d9;24c0:24da;24c1:24db;24c2:24dc;",
    "24c3:24dd;24c4:24de;24c5:24df;24c6:24e0;24c7:24e1;24c8:24e2;",
    "24c9:24e3;24ca:24e4;24cb:24e5;24cc:24e6;24cd:24e7;24ce:24e8;",
    "24cf:24e9;2c00:2c30;2c01:2c31;2c02:2c32;2c03:2c33;2c04:2c34;",
    "2c05:2c35;2c06:2c36;2c07:2c37;2c08:2c38;2c09:2c39;2c0a:2c3a;",
    "2c0b:2c3b;2c0c:2c3c;2c0d:2c3d;2c0e:2c3e;2c0f:2c3f;2c10:2c40;",
    "2c11:2c41;2c12:2c42;2c13:2c43;2c14:2c44;2c15:2c45;2c16:2c46;",
    "2c17:2c47;2c18:2c48;2c19:2c49;2c1a:2c4a;2c1b:2c4b;2c1c:2c4c;",
    "2c1d:2c4d;2c1e:2c4e;2c1f:2c4f;2c20:2c50;2c21:2c51;2c22:2c52;",
    "2c23:2c53;2c24:2c54;2c25:2c55;2c26:2c56;2c27:2c57;2c28:2c58;",
    "2c29:2c59;2c2a:2c5a;2c2b:2c5b;2c2c:2c5c;2c2d:2c5d;2c2e:2c5e;",
    "2c2f:2c5f;2c60:2c61;2c62:26b;2c63:1d7d;2c64:27d;2c67:2c68;",
    "2c69:2c6a;2c6b:2c6c;2c6d:251;2c6e:271;2c6f:250;2c70:252;",
    "2c72:2c73;2c75:2c76;2c7e:23f;2c7f:240;2c80:2c81;2c82:2c83;",
    "2c84:2c85;2c86:2c87;2c88:2c89;2c8a:2c8b;2c8c:2c8d;2c8e:2c8f;",
    "2c90:2c91;2c92:2c93;2c94:2c95;2c96:2c97;2c98:2c99;2c9a:2c9b;",
    "2c9c:2c9d;2c9e:2c9f;2ca0:2ca1;2ca2:2ca3;2ca4:2ca5;2ca6:2ca7;",
    "2ca8:2ca9;2caa:2cab;2cac:2cad;2cae:2caf;2cb0:2cb1;2cb2:2cb3;",
    "2cb4:2cb5;2cb6:2cb7;2cb8:2cb9;2cba:2cbb;2cbc:2cbd;2cbe:2cbf;",
    "2cc0:2cc1;2cc2:2cc3;2cc4:2cc5;2cc6:2cc7;2cc8:2cc9;2cca:2ccb;",
    "2ccc:2ccd;2cce:2ccf;2cd0:2cd1;2cd2:2cd3;2cd4:2cd5;2cd6:2cd7;",
    "2cd8:2cd9;2cda:2cdb;2cdc:2cdd;2cde:2cdf;2ce0:2ce1;2ce2:2ce3;",
    "2ceb:2cec;2ced:2cee;2cf2:2cf3;a640:a641;a642:a643;a644:a645;",
    "a646:a647;a648:a649;a64a:a64b;a64c:a64d;a64e:a64f;a650:a651;",
    "a652:a653;a654:a655;a656:a657;a658:a659;a65a:a65b;a65c:a65d;",
    "a65e:a65f;a660:a661;a662:a663;a664:a665;a666:a667;a668:a669;",
    "a66a:a66b;a66c:a66d;a680:a681;a682:a683;a684:a685;a686:a687;",
    "a688:a689;a68a:a68b;a68c:a68d;a68e:a68f;a690:a691;a692:a693;",
    "a694:a695;a696:a697;a698:a699;a69a:a69b;a722:a723;a724:a725;",
    "a726:a727;a728:a729;a72a:a72b;a72c:a72d;a72e:a72f;a732:a733;",
    "a734:a735;a736:a737;a738:a739;a73a:a73b;a73c:a73d;a73e:a73f;",
    "a740:a741;a742:a743;a744:a745;a746:a747;a748:a749;a74a:a74b;",
    "a74c:a74d;a74e:a74f;a750:a751;a752:a753;a754:a755;a756:a757;",
    "a758:a759;a75a:a75b;a75c:a75d;a75e:a75f;a760:a761;a762:a763;",
    "a764:a765;a766:a767;a768:a769;a76a:a76b;a76c:a76d;a76e:a76f;",
    "a779:a77a;a77b:a77c;a77d:1d79;a77e:a77f;a780:a781;a782:a783;",
    "a784:a785;a786:a787;a78b:a78c;a78d:265;a790:a791;a792:a793;",
    "a796:a797;a798:a799;a79a:a79b;a79c:a79d;a79e:a79f;a7a0:a7a1;",
    "a7a2:a7a3;a7a4:a7a5;a7a6:a7a7;a7a8:a7a9;a7aa:266;a7ab:25c;",
    "a7ac:261;a7ad:26c;a7ae:26a;a7b0:29e;a7b1:287;a7b2:29d;a7b3:ab53;",
    "a7b4:a7b5;a7b6:a7b7;a7b8:a7b9;a7ba:a7bb;a7bc:a7bd;a7be:a7bf;",
    "a7c0:a7c1;a7c2:a7c3;a7c4:a794;a7c5:282;a7c6:1d8e;a7c7:a7c8;",
    "a7c9:a7ca;a7cb:264;a7cc:a7cd;a7ce:a7cf;a7d0:a7d1;a7d2:a7d3;",
    "a7d4:a7d5;a7d6:a7d7;a7d8:a7d9;a7da:a7db;a7dc:19b;a7f5:a7f6;",
    "ab70:13a0;ab71:13a1;ab72:13a2;ab73:13a3;ab74:13a4;ab75:13a5;",
    "ab76:13a6;ab77:13a7;ab78:13a8;ab79:13a9;ab7a:13aa;ab7b:13ab;",
    "ab7c:13ac;ab7d:13ad;ab7e:13ae;ab7f:13af;ab80:13b0;ab81:13b1;",
    "ab82:13b2;ab83:13b3;ab84:13b4;ab85:13b5;ab86:13b6;ab87:13b7;",
    "ab88:13b8;ab89:13b9;ab8a:13ba;ab8b:13bb;ab8c:13bc;ab8d:13bd;",
    "ab8e:13be;ab8f:13bf;ab90:13c0;ab91:13c1;ab92:13c2;ab93:13c3;",
    "ab94:13c4;ab95:13c5;ab96:13c6;ab97:13c7;ab98:13c8;ab99:13c9;",
    "ab9a:13ca;ab9b:13cb;ab9c:13cc;ab9d:13cd;ab9e:13ce;ab9f:13cf;",
    "aba0:13d0;aba1:13d1;aba2:13d2;aba3:13d3;aba4:13d4;aba5:13d5;",
    "aba6:13d6;aba7:13d7;aba8:13d8;aba9:13d9;abaa:13da;abab:13db;",
    "abac:13dc;abad:13dd;abae:13de;abaf:13df;abb0:13e0;abb1:13e1;",
    "abb2:13e2;abb3:13e3;abb4:13e4;abb5:13e5;abb6:13e6;abb7:13e7;",
    "abb8:13e8;abb9:13e9;abba:13ea;abbb:13eb;abbc:13ec;abbd:13ed;",
    "abbe:13ee;abbf:13ef;fb00:66 66;fb01:66 69;fb02:66 6c;",
    "fb03:66 66 69;fb04:66 66 6c;fb05:73 74;fb06:73 74;fb13:574 576;",
    "fb14:574 565;fb15:574 56b;fb16:57e 576;fb17:574 56d;ff21:ff41;",
    "ff22:ff42;ff23:ff43;ff24:ff44;ff25:ff45;ff26:ff46;ff27:ff47;",
    "ff28:ff48;ff29:ff49;ff2a:ff4a;ff2b:ff4b;ff2c:ff4c;ff2d:ff4d;",
    "ff2e:ff4e;ff2f:ff4f;ff30:ff50;ff31:ff51;ff32:ff52;ff33:ff53;",
    "ff34:ff54;ff35:ff55;ff36:ff56;ff37:ff57;ff38:ff58;ff39:ff59;",
    "ff3a:ff5a;10400:10428;10401:10429;10402:1042a;10403:1042b;",
    "10404:1042c;10405:1042d;10406:1042e;10407:1042f;10408:10430;",
    "10409:10431;1040a:10432;1040b:10433;1040c:10434;1040d:10435;",
    "1040e:10436;1040f:10437;10410:10438;10411:10439;10412:1043a;",
    "10413:1043b;10414:1043c;10415:1043d;10416:1043e;10417:1043f;",
    "10418:10440;10419:10441;1041a:10442;1041b:10443;1041c:10444;",
    "1041d:10445;1041e:10446;1041f:10447;10420:10448;10421:10449;",
    "10422:1044a;10423:1044b;10424:1044c;10425:1044d;10426:1044e;",
    "10427:1044f;104b0:104d8;104b1:104d9;104b2:104da;104b3:104db;",
    "104b4:104dc;104b5:104dd;104b6:104de;104b7:104df;104b8:104e0;",
    "104b9:104e1;104ba:104e2;104bb:104e3;104bc:104e4;104bd:104e5;",
    "104be:104e6;104bf:104e7;104c0:104e8;104c1:104e9;104c2:104ea;",
    "104c3:104eb;104c4:104ec;104c5:104ed;104c6:104ee;104c7:104ef;",
    "104c8:104f0;104c9:104f1;104ca:104f2;104cb:104f3;104cc:104f4;",
    "104cd:104f5;104ce:104f6;104cf:104f7;104d0:104f8;104d1:104f9;",
    "104d2:104fa;104d3:104fb;10570:10597;10571:10598;10572:10599;",
    "10573:1059a;10574:1059b;10575:1059c;10576:1059d;10577:1059e;",
    "10578:1059f;10579:105a0;1057a:105a1;1057c:105a3;1057d:105a4;",
    "1057e:105a5;1057f:105a6;10580:105a7;10581:105a8;10582:105a9;",
    "10583:105aa;10584:105ab;10585:105ac;10586:105ad;10587:105ae;",
    "10588:105af;10589:105b0;1058a:105b1;1058c:105b3;1058d:105b4;",
    "1058e:105b5;1058f:105b6;10590:105b7;10591:105b8;10592:105b9;",
    "10594:105bb;10595:105bc;10c80:10cc0;10c81:10cc1;10c82:10cc2;",
    "10c83:10cc3;10c84:10cc4;10c85:10cc5;10c86:10cc6;10c87:10cc7;",
    "10c88:10cc8;10c89:10cc9;10c8a:10cca;10c8b:10ccb;10c8c:10ccc;",
    "10c8d:10ccd;10c8e:10cce;10c8f:10ccf;10c90:10cd0;10c91:10cd1;",
    "10c92:10cd2;10c93:10cd3;10c94:10cd4;10c95:10cd5;10c96:10cd6;",
    "10c97:10cd7;10c98:10cd8;10c99:10cd9;10c9a:10cda;10c9b:10cdb;",
    "10c9c:10cdc;10c9d:10cdd;10c9e:10cde;10c9f:10cdf;10ca0:10ce0;",
    "10ca1:10ce1;10ca2:10ce2;10ca3:10ce3;10ca4:10ce4;10ca5:10ce5;",
    "10ca6:10ce6;10ca7:10ce7;10ca8:10ce8;10ca9:10ce9;10caa:10cea;",
    "10cab:10ceb;10cac:10cec;10cad:10ced;10cae:10cee;10caf:10cef;",
    "10cb0:10cf0;10cb1:10cf1;10cb2:10cf2;10d50:10d70;10d51:10d71;",
    "10d52:10d72;10d53:10d73;10d54:10d74;10d55:10d75;10d56:10d76;",
    "10d57:10d77;10d58:10d78;10d59:10d79;10d5a:10d7a;10d5b:10d7b;",
    "10d5c:10d7c;10d5d:10d7d;10d5e:10d7e;10d5f:10d7f;10d60:10d80;",
    "10d61:10d81;10d62:10d82;10d63:10d83;10d64:10d84;10d65:10d85;",
    "118a0:118c0;118a1:118c1;118a2:118c2;118a3:118c3;118a4:118c4;",
    "118a5:118c5;118a6:118c6;118a7:118c7;118a8:118c8;118a9:118c9;",
    "118aa:118ca;118ab:118cb;118ac:118cc;118ad:118cd;118ae:118ce;",
    "118af:118cf;118b0:118d0;118b1:118d1;118b2:118d2;118b3:118d3;",
    "118b4:118d4;118b5:118d5;118b6:118d6;118b7:118d7;118b8:118d8;",
    "118b9:118d9;118ba:118da;118bb:118db;118bc:118dc;118bd:118dd;",
    "118be:118de;118bf:118df;16e40:16e60;16e41:16e61;16e42:16e62;",
    "16e43:16e63;16e44:16e64;16e45:16e65;16e46:16e66;16e47:16e67;",
    "16e48:16e68;16e49:16e69;16e4a:16e6a;16e4b:16e6b;16e4c:16e6c;",
    "16e4d:16e6d;16e4e:16e6e;16e4f:16e6f;16e50:16e70;16e51:16e71;",
    "16e52:16e72;16e53:16e73;16e54:16e74;16e55:16e75;16e56:16e76;",
    "16e57:16e77;16e58:16e78;16e59:16e79;16e5a:16e7a;16e5b:16e7b;",
    "16e5c:16e7c;16e5d:16e7d;16e5e:16e7e;16e5f:16e7f;16ea0:16ebb;",
    "16ea1:16ebc;16ea2:16ebd;16ea3:16ebe;16ea4:16ebf;16ea5:16ec0;",
    "16ea6:16ec1;16ea7:16ec2;16ea8:16ec3;16ea9:16ec4;16eaa:16ec5;",
    "16eab:16ec6;16eac:16ec7;16ead:16ec8;16eae:16ec9;16eaf:16eca;",
    "16eb0:16ecb;16eb1:16ecc;16eb2:16ecd;16eb3:16ece;16eb4:16ecf;",
    "16eb5:16ed0;16eb6:16ed1;16eb7:16ed2;16eb8:16ed3;1e900:1e922;",
    "1e901:1e923;1e902:1e924;1e903:1e925;1e904:1e926;1e905:1e927;",
    "1e906:1e928;1e907:1e929;1e908:1e92a;1e909:1e92b;1e90a:1e92c;",
    "1e90b:1e92d;1e90c:1e92e;1e90d:1e92f;1e90e:1e930;1e90f:1e931;",
    "1e910:1e932;1e911:1e933;1e912:1e934;1e913:1e935;1e914:1e936;",
    "1e915:1e937;1e916:1e938;1e917:1e939;1e918:1e93a;1e919:1e93b;",
    "1e91a:1e93c;1e91b:1e93d;1e91c:1e93e;1e91d:1e93f;1e91e:1e940;",
    "1e91f:1e941;1e920:1e942;1e921:1e943",
  ].joined()

  static let caseFoldPoints: [UInt32: String] = {
    var folds: [UInt32: String] = [:]
    for entry in caseFoldTable.split(separator: ";") {
      let parts = entry.split(separator: ":")
      var folded = ""
      for point in parts[1].split(separator: " ") {
        folded.unicodeScalars.append(Unicode.Scalar(UInt32(point, radix: 16)!)!)
      }
      folds[UInt32(parts[0], radix: 16)!] = folded
    }
    return folds
  }()

  /// The text with each code point replaced by its full case folding.
  public static func textCaseFold(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
      if let folded = caseFoldPoints[scalar.value] {
        out += folded
      } else {
        out.unicodeScalars.append(scalar)
      }
    }
    return out
  }

  public static func textWords(_ text: String) -> [String] {
    Array(text.unicodeScalars).split(whereSeparator: textWhiteSpace).map(textOf)
  }

  /// The pieces between line feeds, without a last empty piece.
  public static func textLines(_ text: String) -> [String] {
    var pieces = Array(text.unicodeScalars)
      .split(separator: "\n", omittingEmptySubsequences: false).map(textOf)
    if pieces.last == "" { pieces.removeLast() }
    return pieces
  }

  // MARK: Symbols

  /// A fresh symbol with a description.
  public static func newSymbol(_ description: String) -> Value {
    .symbol(SymbolIdentity(), description)
  }

  /// A literal symbol, interned in its context.
  public static func symbol(_ context: SymbolContext, _ id: String, _ description: String) -> Value
  {
    .symbol(context.identity(id), description)
  }

  // MARK: Literals, as the generated code writes them

  public static func integerLiteral(_ digits: String) throws -> Value {
    guard let n = BigInt(digits) else { throw Fail.with("InvalidIntegerLiteral", digits) }
    return .int(n)
  }

  public static func decimalOf(_ coefficient: String, _ exponent: Int) throws -> Value {
    guard let c = BigInt(coefficient) else { throw Fail.with("InvalidDecimalLiteral", coefficient) }
    return .decimal(c, exponent)
  }

  public static func rationalOf(_ numerator: String, _ denominator: String) throws -> Value {
    guard let n = BigInt(numerator), let d = BigInt(denominator) else {
      throw Fail.with("InvalidRationalLiteral")
    }
    return try ratio(n, d)
  }

  public static func floatBits(_ width: Int, _ hex: String) throws -> Value {
    guard let bits = UInt64(hex, radix: 16) else { throw Fail.with("InvalidIeeeBits", hex) }
    return try floatValue(width, bits)
  }

  public static func textUnits(_ points: [Int]) throws -> Value { .text(try textOfPoints(points)) }

  public static func bytesOf(_ units: [Int]) throws -> Value {
    .bytes(try units.map { UInt8(try checkedUnit("Bytes", $0)) })
  }

  public static func rawOf(_ kind: String, _ units: [Int]) throws -> Value {
    .raw(kind: kind, units: try units.map { try checkedUnit(kind, $0) })
  }
}

/// Literal symbols share identities within one context (a law's run).
public final class SymbolContext: Sendable {
  private let symbols = Locked([String: SymbolIdentity]())
  public init() {}
  public func identity(_ id: String) -> SymbolIdentity {
    symbols.with { table in
      if let known = table[id] { return known }
      let made = SymbolIdentity()
      table[id] = made
      return made
    }
  }
}
