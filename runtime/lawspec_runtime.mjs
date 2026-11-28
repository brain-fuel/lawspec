/**
 * LawSpec's runtime for JavaScript and TypeScript: the portable scalar domain,
 * seeded generation, models, actors, sessions and nodes, with no test-framework
 * dependency.
 *
 * A law must mean the same thing on every target, so this module implements
 * LawSpec's own arithmetic, equality and conversions instead of JavaScript's
 * doubles: integers are exact BigInts that reach a bounded type only through a
 * checked conversion, exact division gives a Rational, decimals are exact, and
 * floats follow IEEE 754 at their declared precision.
 * ref:DEC-portable-exact-arithmetic ref:ieee-754 ref:decimal-arithmetic
 *
 * It is emitted unchanged into every generated JavaScript and TypeScript
 * project, so the generated tests and the adapters share one definition of the
 * domain. ref:DEC-typed-core-boundary
 */

// A finite cover is either a terminal repetition count or ordered pairs of
// [domain, suffix]. A domain holds explicit values (tag 0) or inclusive integer
// endpoints (tag 1). Every target walks this planner-owned data in the same order.
function* finiteCoverRows(cover, prefix)
{
  if (typeof cover === 'number')
  {
    for (let repeat = 0; repeat < cover; repeat++) yield prefix;
    return;
  }
  for (const [domain, suffix] of cover)
  {
    if (domain[0] === 0)
    {
      for (const value of domain[1])
      {
        yield* finiteCoverRows(suffix, [...prefix, value]);
      }
    }
    else
    {
      for (let value = domain[1]; value <= domain[2]; value++)
      {
        yield* finiteCoverRows(suffix, [...prefix, () => value]);
      }
    }
  }
}

// Values are factories, invoked inside each test's fresh context. Registration
// must not share mutable structural values or a symbol table between cases.
export function* finiteCases(cover)
{
  let index = 0;
  for (const values of finiteCoverRows(cover, [])) yield [index++, values];
}

// Three-valued finite search: a miss in an incomplete inner search stays
// unknown unless a later item decides the aggregate. No item is evaluated twice.
export function searchElements(universal, values, evaluate)
{
  const decisive = universal ? -1 : 1;
  let result = -decisive;
  for (const value of values)
  {
    const code = evaluate(value);
    if (code === decisive) return code;
    if (code === 0) result = 0;
    else if (code !== -decisive)
      throw new Error('invalid finite search outcome');
  }
  return result;
}

export async function allElementsAsync(values, evaluate)
{
  for (const value of values)
  {
    if (!truth(await evaluate(value))) return false;
  }
  return true;
}

export async function mapElementsAsync(values, evaluate)
{
  const results = [];
  for (const value of values)
  {
    results.push(await evaluate(value));
  }
  return results;
}

export async function filterElementsAsync(values, evaluate)
{
  const kept = [];
  for (const value of values)
  {
    if (truth(await evaluate(value))) kept.push(value);
  }
  return kept;
}

export async function foldLeftElementsAsync(values, initial, step)
{
  let total = initial;
  for (const value of values)
  {
    total = await step(total, value);
  }
  return total;
}

export async function foldRightElementsAsync(values, initial, step)
{
  let total = initial;
  for (let index = values.length - 1; index >= 0; index--)
  {
    total = await step(total, values[index]);
  }
  return total;
}

export async function searchElementsAsync(universal, values, evaluate)
{
  const decisive = universal ? -1 : 1;
  let result = -decisive;
  for (const value of values)
  {
    const code = await evaluate(value);
    if (code === decisive) return code;
    if (code === 0) result = 0;
    else if (code !== -decisive)
      throw new Error('invalid finite search outcome');
  }
  return result;
}

export class Rational
{
  constructor(n, d = 1n)
  {
    n = BigInt(n);
    d = BigInt(d);
    if (!d) throw new RangeError('exact division by zero');
    if (d < 0n)
    {
      n = -n;
      d = -d;
    }
    let a = n < 0n ? -n : n,
      b = d;
    while (b) [a, b] = [b, a % b];
    this.n = n / a;
    this.d = d / a;
    Object.freeze(this);
  }
  toString()
  {
    return `${this.n}/${this.d}`;
  }
}
export class Decimal
{
  constructor(coefficient, exponent = 0n)
  {
    this.coefficient = BigInt(coefficient);
    this.exponent = BigInt(exponent);
    Object.freeze(this);
  }
  toString()
  {
    return `${this.coefficient}e${this.exponent}`;
  }
}
export class Complex
{
  constructor(real, imaginary)
  {
    this.real = real;
    this.imaginary = imaginary;
    Object.freeze(this);
  }
}
export class Raw
{
  constructor(kind, units)
  {
    this.kind = kind;
    this.units = Object.freeze([...units]);
    Object.freeze(this);
  }
}
export class Presence
{
  constructor(kind, present, value)
  {
    this.kind = kind;
    this.present = present;
    this.value = value;
    Object.freeze(this);
  }
}

export class DataValue
{
  constructor(tag, fields)
  {
    this.tag = tag;
    this.fields = Object.freeze([...fields]);
    Object.freeze(this);
  }

  // fast-check prints a counterexample with this method when a value has
  // one, so a masked field is not printed there either.
  [Symbol.for('fast-check/toStringMethod')]()
  {
    return shown(this);
  }
}

// The fields a masking block hides, by constructor tag and position. The
// generated data module registers them (maskFields); everything this runtime
// prints about a failure shows such a field as ***, whatever its mask. A
// counterexample is replayed by its seed, never by what was printed.
const MASKED_FIELDS = new Map();
const CONCEALED = Object.freeze({
  toString()
  {
    return '***';
  },
});

export function maskFields(tag, positions)
{
  MASKED_FIELDS.set(tag, new Set(positions));
}

// The fields a masking block shows as digest, by constructor tag and
// position, each with its context: a failure shows such a field's digest,
// which is what the record's own rendering shows.
const DIGEST_FIELDS = new Map();

export function digestFields(tag, contexts)
{
  DIGEST_FIELDS.set(tag, new Map(contexts));
}

/** What a failure shows of a masked field: its digest, or three stars. */
function concealedField(tag, position, field)
{
  const context = DIGEST_FIELDS.get(tag)?.get(position);
  if (context !== undefined && typeof field === 'string')
  {
    const text = maskDigestIn(context, field);
    return Object.freeze({toString: () => text});
  }
  return MASKED_FIELDS.get(tag)?.has(position) ? CONCEALED : null;
}

/**
 * Three stars and the last characters; a text no longer than that is not
 * shown at all. As rulesMaskLast of lawspec.rules.
 */
export function maskLast(count, value)
{
  const points = Array.from(String(value));
  return points.length <= count
    ? '***'
    : '***' + points.slice(points.length - count).join('');
}

/**
 * The first character before the first at sign, three stars, and what
 * follows the last at sign; a text without one is not shown at all. As
 * rulesMaskEmail of lawspec.rules.
 */
export function maskEmail(value)
{
  const text = String(value);
  const first = text.indexOf('@');
  if (first < 0) return '***';
  const name = Array.from(text.slice(0, first));
  return (name[0] ?? '') + '***@' + text.slice(text.lastIndexOf('@') + 1);
}

const BLAKE3_IV = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c,
  0x1f83d9ab, 0x5be0cd19,
];
const BLAKE3_SCHEDULE = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8];
const BLAKE3_CHUNK_START = 1;
const BLAKE3_CHUNK_END = 2;
const BLAKE3_PARENT = 4;
const BLAKE3_ROOT = 8;
const BLAKE3_KEYED_HASH = 16;
const BLAKE3_DERIVE_KEY_CONTEXT = 32;
const BLAKE3_DERIVE_KEY_MATERIAL = 64;

/** Sixteen little-endian words of a block, zero padded past its length. */
function blake3Words(bytes, offset, length)
{
  const words = new Uint32Array(16);
  for (let i = 0; i < length; i++)
    words[i >>> 2] |= bytes[offset + i] << (8 * (i & 3));
  return words;
}

/** The first eight words of BLAKE3's compression: a chaining value. */
function blake3Compress(node, extra)
{
  const state = new Uint32Array(16);
  state.set(node.cv);
  state.set(BLAKE3_IV.slice(0, 4), 8);
  state[12] = node.counter;
  state[13] = Math.floor(node.counter / 4294967296);
  state[14] = node.length;
  state[15] = node.flags | extra;
  let m = node.words;
  const g = (a, b, c, d, x, y) =>
  {
    state[a] = state[a] + state[b] + x;
    state[d] = ((state[d] ^ state[a]) >>> 16) | ((state[d] ^ state[a]) << 16);
    state[c] = state[c] + state[d];
    state[b] = ((state[b] ^ state[c]) >>> 12) | ((state[b] ^ state[c]) << 20);
    state[a] = state[a] + state[b] + y;
    state[d] = ((state[d] ^ state[a]) >>> 8) | ((state[d] ^ state[a]) << 24);
    state[c] = state[c] + state[d];
    state[b] = ((state[b] ^ state[c]) >>> 7) | ((state[b] ^ state[c]) << 25);
  };
  for (let round = 0; round < 7; round++)
  {
    g(0, 4, 8, 12, m[0], m[1]);
    g(1, 5, 9, 13, m[2], m[3]);
    g(2, 6, 10, 14, m[4], m[5]);
    g(3, 7, 11, 15, m[6], m[7]);
    g(0, 5, 10, 15, m[8], m[9]);
    g(1, 6, 11, 12, m[10], m[11]);
    g(2, 7, 8, 13, m[12], m[13]);
    g(3, 4, 9, 14, m[14], m[15]);
    m = Uint32Array.from(BLAKE3_SCHEDULE, from => m[from]);
  }
  return Uint32Array.from({length: 8}, (_, i) => state[i] ^ state[i + 8]);
}

/**
 * The 32-byte BLAKE3 output of some bytes from a key of eight words and a
 * mode's flag (the BLAKE3 specification, section 2: the initial value and
 * no flag hash, a key and KEYED_HASH hash under the key, and the two
 * DERIVE_KEY flags derive a key). The chunks are merged as the reference
 * implementation merges them: a stack of subtree chaining values, one
 * subtree closed per trailing zero of the chunk count. One thread, no SIMD;
 * the official test vectors check it for every mode (the contracts-digest
 * acceptance suite). Source: https://github.com/BLAKE3-team/BLAKE3, vectors
 * at commit ae3e8e6b3a5ae3190ca5d62820789b17886a0038; CC0 1.0 or Apache-2.0.
 * ref:DEC-blake3-port
 */
function blake3Digest(key, mode, bytes)
{
  const parent = (left, right) =>
  {
    const words = new Uint32Array(16);
    words.set(left);
    words.set(right, 8);
    return {
      cv: key,
      words,
      counter: 0,
      length: 64,
      flags: mode | BLAKE3_PARENT,
    };
  };
  const chunk = index =>
  {
    const end = Math.min(bytes.length, index * 1024 + 1024);
    let offset = index * 1024;
    let cv = key;
    let flags = mode | BLAKE3_CHUNK_START;
    while (end - offset > 64)
    {
      const words = blake3Words(bytes, offset, 64);
      cv = blake3Compress({cv, words, counter: index, length: 64, flags}, 0);
      flags = mode;
      offset += 64;
    }
    return {
      cv,
      words: blake3Words(bytes, offset, end - offset),
      counter: index,
      length: end - offset,
      flags: flags | BLAKE3_CHUNK_END,
    };
  };
  const chunks = Math.max(1, Math.ceil(bytes.length / 1024));
  const stack = [];
  let node = chunk(chunks - 1);
  for (let index = 0; index < chunks - 1; index++)
  {
    let cv = blake3Compress(chunk(index), 0);
    for (let total = index + 1; total % 2 === 0; total /= 2)
      cv = blake3Compress(parent(stack.pop(), cv), 0);
    stack.push(cv);
  }
  while (stack.length > 0) node = parent(stack.pop(), blake3Compress(node, 0));
  const out = new Uint8Array(32);
  const view = new DataView(out.buffer);
  blake3Compress(node, BLAKE3_ROOT).forEach((word, i) =>
    view.setUint32(4 * i, word, true),
  );
  return out;
}

const blake3Key = bytes => blake3Words(bytes, 0, 32).slice(0, 8);

/** The 32-byte BLAKE3 hash of some bytes: LawSpec's `blake3`. */
export function blake3(bytes)
{
  return blake3Digest(Uint32Array.from(BLAKE3_IV), 0, bytes);
}

/**
 * The 32-byte BLAKE3 keyed hash of some bytes under a key of 32 bytes:
 * LawSpec's `blake3Keyed`.
 */
export function blake3Keyed(key, bytes)
{
  if (!(key instanceof Uint8Array) || key.length !== 32)
    throw new TypeError('blake3Keyed: the key is a Uint8Array of 32 bytes');
  return blake3Digest(blake3Key(key), BLAKE3_KEYED_HASH, bytes);
}

/**
 * The 32 bytes BLAKE3 derives from some key material in a context, which is
 * a text: LawSpec's `blake3DeriveKey`.
 */
export function blake3DeriveKey(context, material)
{
  const contextKey = blake3Digest(
    Uint32Array.from(BLAKE3_IV),
    BLAKE3_DERIVE_KEY_CONTEXT,
    new TextEncoder().encode(String(context)),
  );
  return blake3Digest(
    blake3Key(contextKey),
    BLAKE3_DERIVE_KEY_MATERIAL,
    material,
  );
}

/** The key of the hash mask: set by the application, never generated. */
let MASK_HASH_KEY = null;

/**
 * Sets the key of the `hash` mask: 32 secret bytes the application loads
 * when it starts. LawSpec never writes a key into generated code, and has
 * no default.
 */
export function setMaskHashKey(key)
{
  if (!(key instanceof Uint8Array) || key.length !== 32)
    throw new TypeError(
      'LawSpec masking: the hash key is a Uint8Array of 32 bytes',
    );
  MASK_HASH_KEY = Uint8Array.from(key);
}

/** What a hidden value shows: three stars, whatever the value. */
export function maskStar(_value)
{
  return '***';
}

/**
 * `hash:` and the BLAKE3 keyed hash of the text's UTF-8 bytes, under the
 * key the application set: equal values show alike, and the value cannot be
 * found without the key, even by trying candidates. Without a key it
 * throws; it never falls back to showing or hiding. A lone surrogate is
 * hashed as U+FFFD.
 */
export function maskHashBlake3(value)
{
  if (MASK_HASH_KEY === null)
    throw new Error(
      'LawSpec masking: a field is shown as hash and no key is set; call' +
        ' setMaskHashKey with 32 secret bytes when the application starts',
    );
  return maskHashBlake3With(MASK_HASH_KEY, value);
}

/**
 * The hash mask of this version's default algorithm, BLAKE3. A version that
 * changes the default says so as a breaking change; name the algorithm
 * (maskHashBlake3) where the digests must stay comparable.
 */
export const maskHash = maskHashBlake3;

/**
 * `digest:` and the BLAKE3 hash of the text's UTF-8 bytes: LawSpec's
 * `maskDigestBlake3 text`, and what b3sum prints for the same bytes. It
 * needs no key, so whoever can guess the text can check the guess. A lone
 * surrogate is hashed as U+FFFD.
 */
export function maskDigestBlake3(value)
{
  return 'digest:' + hex(blake3(new TextEncoder().encode(String(value))));
}

/**
 * The digest of a text within a context, by BLAKE3's key derivation:
 * LawSpec's `maskDigestBlake3In context text`. A field shown as digest is
 * rendered in the context `<unit>.<Record>.<field>`, so one text has
 * unrelated digests in two fields.
 */
export function maskDigestBlake3In(context, value)
{
  const bytes = new TextEncoder().encode(String(value));
  return (
    'digest:' + hex(blake3DeriveKey('lawspec 0.34 mask ' + context, bytes))
  );
}

/** The digest masks of this version's default algorithm, BLAKE3. */
export const maskDigest = maskDigestBlake3;
export const maskDigestIn = maskDigestBlake3In;

/**
 * maskHashBlake3 under a key given with the call: LawSpec's own
 * `maskHashBlake3 key text`, which is pure. The key is 32 bytes.
 */
export function maskHashBlake3With(key, value)
{
  if (!(key instanceof Uint8Array) || key.length !== 32)
    throw new TypeError(
      'LawSpec masking: the hash key is a Uint8Array of 32 bytes',
    );
  const bytes = new TextEncoder().encode(String(value));
  return 'hash:' + hex(blake3Keyed(key, bytes));
}

/** As maskHash, under a key given with the call. */
export const maskHashWith = maskHashBlake3With;

/**
 * An RFC 822 address without its comments, as Mail::RFC822::Address's
 * valid() removes them before it matches: while a comment with no comment
 * inside it starts where the quoted strings before it are closed, the last
 * such comment becomes one space. A backslash quotes the next character.
 * The rfc822Address format matches the result (LawSpec.Formats).
 */
export function rfc822Uncommented(text)
{
  let source = String(text);
  for (;;)
  {
    const next = withoutLastComment(source);
    if (next === null) return source;
    source = next;
  }
}

function withoutLastComment(source)
{
  // Whether a comment may start at each position: outside quoted strings
  // and not straight after a backslash.
  const outside = [];
  let quoted = false;
  let at = 0;
  for (;;)
  {
    outside[at] = !quoted;
    if (at >= source.length) break;
    if (source[at] === '\\')
    {
      if (at + 1 >= source.length) break;
      outside[at + 1] = false;
      at += 2;
      continue;
    }
    if (source[at] === '"') quoted = !quoted;
    at++;
  }
  for (let start = outside.length - 1; start >= 0; start--)
  {
    if (!outside[start] || source[start] !== '(') continue;
    let end = start + 1;
    while (end < source.length && source[end] !== ')' && source[end] !== '(')
      end += source[end] === '\\' ? 2 : 1;
    if (end < source.length && source[end] === ')')
      return source.slice(0, start) + ' ' + source.slice(end + 1);
  }
  return null;
}

/** A value with every masked field replaced by a marker that prints as ***. */
export function concealed(v)
{
  if (MASKED_FIELDS.size === 0) return v;
  if (Array.isArray(v)) return v.map(concealed);
  if (v instanceof DataValue && !isHandle(v))
  {
    return new DataValue(
      v.tag,
      v.fields.map(
        (field, i) => concealedField(v.tag, i, field) ?? concealed(field),
      ),
    );
  }
  return v;
}
export const UNIT = Object.freeze({kind: 'Unit'});
export const integerType = t =>
  /^(U?Int(8|16|32|64|Size)|UIntPtr|BigU?Int|Integer)$/.test(t);
export const exactType = t =>
  integerType(t) || ['Decimal', 'Rational'].includes(t);
export function ratio(x)
{
  if (x instanceof Rational) return x;
  if (x instanceof Decimal)
    return x.exponent >= 0n
      ? new Rational(x.coefficient * 10n ** x.exponent)
      : new Rational(x.coefficient, 10n ** -x.exponent);
  if (typeof x === 'bigint') return new Rational(x);
  if (typeof x === 'number' && Number.isInteger(x))
    return new Rational(BigInt(x));
  throw new TypeError('exact numeric value required');
}
export function bounds(t, bits = 64)
{
  if (t === 'BigInt' || t === 'Integer') return [null, null];
  if (t === 'BigUInt') return [0n, null];
  const w = BigInt(
    ['IntSize', 'UIntSize', 'UIntPtr'].includes(t) ? bits : t.match(/\d+/)[0],
  );
  return t.startsWith('U')
    ? [0n, 2n ** w - 1n]
    : [-(2n ** (w - 1n)), 2n ** (w - 1n) - 1n];
}
function decimal(x)
{
  const r = ratio(x);
  let d = r.d,
    a = 0n,
    b = 0n;
  while (d % 2n === 0n)
  {
    d /= 2n;
    a++;
  }
  while (d % 5n === 0n)
  {
    d /= 5n;
    b++;
  }
  if (d !== 1n)
    throw new RangeError('Decimal conversion is not finite; use round');
  const scale = a > b ? a : b;
  return new Decimal(r.n * 2n ** (scale - a) * 5n ** (scale - b), -scale);
}
/**
 * Moves a value into the declared type, failing instead of wrapping or rounding
 * silently, because a bounded type is only ever reached through a checked
 * conversion. ref:DEC-portable-exact-arithmetic
 */
export function convert(x, t, bits = 64)
{
  if (integerType(t))
  {
    const r =
      typeof x === 'number' && Number.isFinite(x) ? floatRatio(x) : ratio(x);
    if (r.d !== 1n) throw new RangeError('fractional conversion to ' + t);
    const [lo, hi] = bounds(t, bits);
    if ((lo !== null && r.n < lo) || (hi !== null && r.n > hi))
      throw new RangeError('integer outside ' + t + ' range');
    return ['Int8', 'Int16', 'Int32', 'UInt8', 'UInt16', 'UInt32'].includes(t)
      ? Number(r.n)
      : r.n;
  }
  if (t === 'Rational') return typeof x === 'number' ? floatRatio(x) : ratio(x);
  if (t === 'Decimal')
    return decimal(typeof x === 'number' ? floatRatio(x) : x);
  if (t === 'Float32' || t === 'Float64')
  {
    let v;
    if (typeof x === 'number') v = x;
    else v = exactFloat(ratio(x), t);
    return t === 'Float32' ? Math.fround(v) : v;
  }
  if (t === 'Complex64' || t === 'Complex128')
  {
    const z =
      x instanceof Complex
        ? x
        : new Complex(convert(x, t === 'Complex64' ? 'Float32' : 'Float64'), 0);
    return t === 'Complex64'
      ? new Complex(Math.fround(z.real), Math.fround(z.imaginary))
      : z;
  }
  return validate(x, t, bits);
}
function floatRatio(x)
{
  if (!Number.isFinite(x)) throw new RangeError('non-finite exact conversion');
  if (x === 0) return new Rational(0n);
  const a = new DataView(new ArrayBuffer(8));
  a.setFloat64(0, x);
  const bits = a.getBigUint64(0),
    sign = bits >> 63n ? -1n : 1n;
  const exp = (bits >> 52n) & 2047n,
    mant = (bits & ((1n << 52n) - 1n)) + (exp ? 1n << 52n : 0n),
    shift = (exp || 1n) - 1075n;
  return shift >= 0
    ? new Rational(sign * mant * 2n ** shift)
    : new Rational(sign * mant, 2n ** -shift);
}
function validUnit(t, c)
{
  return (
    Number.isInteger(c) &&
    c >= 0 &&
    c <=
      (t === 'Bytes'
        ? 255
        : ['Utf16Text', 'CodeUnit16'].includes(t)
          ? 65535
          : 1114111) &&
    (!['Text', 'Char'].includes(t) || c < 55296 || c > 57343)
  );
}
/**
 * Checks a value an adapter produced against its declared domain: native code
 * may return anything its own type allows, and a law quantifies only over the
 * declared domain. ref:DEC-portable-exact-arithmetic
 */
export function validate(x, t, bits = 64)
{
  if (t.startsWith('Either '))
  {
    const types = eitherArguments(t);
    if (
      !(x instanceof DataValue) ||
      x.fields.length !== 1 ||
      !['Either::Left', 'Either::Right'].includes(x.tag)
    )
    {
      throw new TypeError('invalid Either constructor or arity');
    }
    const inner = types[x.tag === 'Either::Left' ? 0 : 1];
    return new DataValue(x.tag, [validate(x.fields[0], inner, bits)]);
  }
  if (t.startsWith('Maybe '))
  {
    if (!(x instanceof DataValue)) throw new TypeError('expected Maybe');
    if (x.tag === 'Maybe::Absent' && x.fields.length === 0) return x;
    if (x.tag === 'Maybe::Present' && x.fields.length === 1)
    {
      return new DataValue(x.tag, [validate(x.fields[0], t.slice(6), bits)]);
    }
    throw new TypeError('invalid Maybe constructor or arity');
  }
  if (t.startsWith('List '))
  {
    if (!Array.isArray(x)) throw new TypeError('expected List');
    return Array.from(x, (value, index) =>
    {
      if (!Object.hasOwn(x, index))
        throw new TypeError('List cannot contain array holes');
      return validate(value, t.slice(5), bits);
    });
  }
  const fail = () =>
  {
    throw new TypeError('invalid ' + t + ' value');
  };
  if (t.startsWith('Nullable ') || t.startsWith('Optional '))
  {
    const i = t.indexOf(' '),
      kind = t.slice(0, i);
    if (
      !(x instanceof Presence) ||
      x.kind !== kind ||
      typeof x.present !== 'boolean'
    )
      fail();
    if (x.present)
      return new Presence(kind, true, validate(x.value, t.slice(i + 1), bits));
  }
  else if (integerType(t))
  {
    if (
      !['number', 'bigint'].includes(typeof x) ||
      (typeof x === 'number' && !Number.isSafeInteger(x))
    )
      fail();
    return convert(x, t, bits);
  }
  else if (t === 'Bool')
  {
    if (typeof x !== 'boolean') fail();
  }
  else if (t === 'Text' || t === 'Char')
  {
    if (
      typeof x !== 'string' ||
      (t === 'Char' && [...x].length !== 1) ||
      ![...x].every(c => validUnit(t, c.codePointAt(0)))
    )
      fail();
  }
  else if (t === 'CodePoint' || t === 'CodeUnit16')
  {
    if (!validUnit(t, x)) fail();
  }
  else if (t === 'Bytes')
  {
    if (!(x instanceof Uint8Array)) fail();
    return new Uint8Array(x);
  }
  else if (['Utf16Text', 'CodePointText'].includes(t))
  {
    if (
      !(x instanceof Raw) ||
      x.kind !== t ||
      !x.units.every(c => validUnit(t, c))
    )
      fail();
  }
  else if (t === 'Symbol')
  {
    if (typeof x !== 'symbol') fail();
  }
  else if (t === 'Unit')
  {
    if (x !== UNIT) fail();
  }
  else if (t === 'Null')
  {
    if (x !== null) fail();
  }
  else if (t === 'Undefined')
  {
    if (x !== undefined) fail();
  }
  else if (t === 'Decimal')
  {
    if (!(x instanceof Decimal)) fail();
  }
  else if (t === 'Rational')
  {
    if (!(x instanceof Rational)) fail();
  }
  else if (t.startsWith('Float'))
  {
    if (
      typeof x !== 'number' ||
      (t === 'Float32' && !Number.isNaN(x) && Math.fround(x) !== x)
    )
      fail();
  }
  else if (t.startsWith('Complex'))
  {
    if (!(x instanceof Complex)) fail();
    validate(x.real, t === 'Complex64' ? 'Float32' : 'Float64');
    validate(x.imaginary, t === 'Complex64' ? 'Float32' : 'Float64');
  }
  else fail();
  return x;
}
export function literal(v, symbols = new Map())
{
  const t = v.type;
  if (integerType(t)) return convert(BigInt(v.value), t);
  if (t === 'Bool') return v.value;
  if (t === 'Decimal') return new Decimal(v.coefficient, v.exponent);
  if (t === 'Rational') return new Rational(v.numerator, v.denominator);
  if (t.startsWith('Float'))
  {
    const a = new DataView(new ArrayBuffer(8));
    if (t === 'Float32')
    {
      a.setUint32(0, Number.parseInt(v.bits, 16));
      return a.getFloat32(0);
    }
    a.setBigUint64(0, BigInt('0x' + v.bits));
    return a.getFloat64(0);
  }
  if (t.startsWith('Complex'))
    return new Complex(literal(v.real), literal(v.imaginary));
  if (t === 'Text') return v.units.map(c => String.fromCodePoint(c)).join('');
  if (t === 'Char') return String.fromCodePoint(v.value);
  if (t === 'CodePoint' || t === 'CodeUnit16') return v.value;
  if (t === 'Bytes')
  {
    if (!v.units.every(c => validUnit(t, c)))
      throw new RangeError('invalid Bytes');
    return new Uint8Array(v.units);
  }
  if (['CodePointText', 'Utf16Text'].includes(t)) return new Raw(t, v.units);
  if (t === 'Symbol')
  {
    if (!symbols.has(v.id)) symbols.set(v.id, Symbol(v.description));
    return symbols.get(v.id);
  }
  if (t === 'Nullable' || t === 'Optional')
    return new Presence(
      t,
      v.value !== null,
      v.value === null ? undefined : literal(v.value, symbols),
    );
  if (t === 'Null') return null;
  if (t === 'Undefined') return undefined;
  return UNIT;
}
export function promote(a, b, op)
{
  if (exactType(a) !== exactType(b))
    throw new TypeError('exact/inexact mixing requires explicit conversion');
  if (exactType(a))
    return op === '/' || [a, b].includes('Rational')
      ? 'Rational'
      : [a, b].includes('Decimal')
        ? 'Decimal'
        : 'Integer';
  if (a.startsWith('Complex') || b.startsWith('Complex'))
    return [a, b].some(t => ['Float64', 'Complex128'].includes(t))
      ? 'Complex128'
      : 'Complex64';
  return [a, b].includes('Float64') ? 'Float64' : 'Float32';
}
/**
 * Applies a LawSpec operator with LawSpec's semantics rather than JavaScript's,
 * so a law computes the same result on every target.
 * ref:DEC-portable-exact-arithmetic ref:ieee-754
 */
export function binary(op, a, b, ta, tb)
{
  if (
    (op === '==' || op === '!=') &&
    !exactType(ta) &&
    !['Float32', 'Float64', 'Complex64', 'Complex128'].includes(ta)
  )
  {
    const result = equal(a, b, ta, tb);
    return op === '==' ? result : !result;
  }
  const t = promote(ta, tb, op);
  if (exactType(ta))
  {
    a = ratio(a);
    b = ratio(b);
    const x = a.n * b.d,
      y = b.n * a.d;
    if (['==', '!=', '<', '<=', '>', '>='].includes(op))
      return compare(op, x, y);
    let r;
    if (op === '+') r = new Rational(x + y, a.d * b.d);
    else if (op === '-') r = new Rational(x - y, a.d * b.d);
    else if (op === '*') r = new Rational(a.n * b.n, a.d * b.d);
    else if (op === '/') r = new Rational(a.n * b.d, a.d * b.n);
    else if (op === 'pow')
    {
      if (a.d !== 1n || b.d !== 1n)
        throw new TypeError('integer operands required');
      if (b.n < 0n) throw new RangeError('negative exponent');
      return a.n ** b.n;
    }
    else if (op === 'quot' || op === 'rem')
    {
      if (a.d !== 1n || b.d !== 1n)
        throw new TypeError('integer operands required');
      return op === 'quot' ? a.n / b.n : a.n % b.n;
    }
    else throw new Error('unknown operator ' + op);
    return convert(r, t);
  }
  if (t.startsWith('Complex'))
  {
    a = convert(a, t);
    b = convert(b, t);
    const r = t === 'Complex64' ? Math.fround : x => x;
    if (op === '==' || op === '!=')
    {
      const e = a.real === b.real && a.imaginary === b.imaginary;
      return op === '==' ? e : !e;
    }
    if (op === '+')
      return new Complex(r(a.real + b.real), r(a.imaginary + b.imaginary));
    if (op === '-')
      return new Complex(r(a.real - b.real), r(a.imaginary - b.imaginary));
    if (op === '*')
      return new Complex(
        r(r(a.real * b.real) - r(a.imaginary * b.imaginary)),
        r(r(a.real * b.imaginary) + r(a.imaginary * b.real)),
      );
    if (op === '/')
    {
      const d = r(r(b.real * b.real) + r(b.imaginary * b.imaginary));
      return new Complex(
        r(r(r(a.real * b.real) + r(a.imaginary * b.imaginary)) / d),
        r(r(r(a.imaginary * b.real) - r(a.real * b.imaginary)) / d),
      );
    }
  }
  if (['==', '!=', '<', '<=', '>', '>='].includes(op)) return compare(op, a, b);
  const v =
    op === '+' ? a + b : op === '-' ? a - b : op === '*' ? a * b : a / b;
  return t === 'Float32' ? Math.fround(v) : v;
}
function compare(op, a, b)
{
  return op === '=='
    ? a === b
    : op === '!='
      ? a !== b
      : op === '<'
        ? a < b
        : op === '<='
          ? a <= b
          : op === '>'
            ? a > b
            : a >= b;
}
// Handles are values only adapters create, passed along unopened. The schema
// registers each one as it crosses into LawSpec, so the runtime knows it: it
// is equal only to itself, has no portable order, and renders as a stable
// label numbered by first appearance in the process (Jobs#1).
const handleLabels = new WeakMap();
const primitiveHandleLabels = new Map();
const handleCounts = new Map();
const handleTable = value =>
  (typeof value === 'object' && value !== null) || typeof value === 'function'
    ? handleLabels
    : primitiveHandleLabels;

/** Registers a handle of the named type; returns it unchanged. */
export function handle(value, name)
{
  const table = handleTable(value);
  if (!table.has(value))
  {
    const short = name.split('::').pop();
    const count = (handleCounts.get(short) ?? 0) + 1;
    handleCounts.set(short, count);
    table.set(value, short + '#' + count);
  }
  return value;
}

export function isHandle(value)
{
  return handleTable(value).has(value);
}

// Membership always invokes language equality, even for aliased values.
export function sameMembers(left, right, equal)
{
  return (
    left.every(value => right.some(candidate => equal(value, candidate))) &&
    right.every(value => left.some(candidate => equal(value, candidate)))
  );
}

export function distinctMembers(items, equal)
{
  return items.every(
    (value, index) =>
      !items.slice(0, index).some(candidate => equal(value, candidate)),
  );
}

/**
 * Equality defined once for all targets instead of borrowed from each
 * language's: NaN differs from itself, signed zeros are equal, handles and
 * symbols compare by identity, and data compares field by field.
 * ref:DEC-portable-exact-arithmetic
 */
export function equal(a, b, ta, tb)
{
  if (isHandle(a) || isHandle(b)) return a === b;
  if (ta.startsWith('Either ') && tb.startsWith('Either '))
  {
    if (a.tag !== b.tag) return false;
    const index = a.tag === 'Either::Left' ? 0 : 1;
    return equal(
      a.fields[0],
      b.fields[0],
      eitherArguments(ta)[index],
      eitherArguments(tb)[index],
    );
  }
  if (ta.startsWith('Maybe ') && tb.startsWith('Maybe '))
  {
    return (
      a.tag === b.tag &&
      (a.tag === 'Maybe::Absent' ||
        equal(a.fields[0], b.fields[0], ta.slice(6), tb.slice(6)))
    );
  }
  if (ta.startsWith('List ') && tb.startsWith('List '))
  {
    return (
      a.length === b.length &&
      a.every((value, index) =>
        equal(value, b[index], ta.slice(5), tb.slice(5)),
      )
    );
  }
  if (ta === 'Bytes' && tb === 'Bytes')
    return a.length === b.length && a.every((c, i) => c === b[i]);
  if (
    ['Float32', 'Float64', 'Complex64', 'Complex128'].includes(ta) &&
    ['Float32', 'Float64', 'Complex64', 'Complex128'].includes(tb)
  )
    return binary('==', a, b, ta, tb);
  if (exactType(ta) && exactType(tb))
  {
    a = ratio(a);
    b = ratio(b);
    return a.n === b.n && a.d === b.d;
  }
  if (a instanceof Complex && b instanceof Complex)
    return a.real === b.real && a.imaginary === b.imaginary;
  if (a instanceof Presence && b instanceof Presence)
    return (
      a.kind === b.kind &&
      a.present === b.present &&
      (!a.present ||
        equal(
          a.value,
          b.value,
          ta.slice(ta.indexOf(' ') + 1),
          tb.slice(tb.indexOf(' ') + 1),
        ))
    );
  if (a instanceof Raw && b instanceof Raw)
    return (
      a.kind === b.kind &&
      a.units.length === b.units.length &&
      a.units.every((c, i) => c === b.units[i])
    );
  return a === b;
}
const ORDERING = 'lawspec.collections::type::Ordering::';
const sign = x => (x > 0 ? 1 : x < 0 ? -1 : 0);

// The portable total order: -1, 0 or 1. Exact numbers by value, text by code
// point, raw sequences by unit, false before true, absence before presence,
// lists element by element, Absent before Present, and other data by
// constructor identity, then fields left to right.
export function compareValues(a, b)
{
  // Handles have no order: one equals only itself.
  if (isHandle(a) && isHandle(b))
  {
    if (a === b) return 0;
    throw new TypeError('handles have no portable order');
  }
  if (typeof a === 'boolean' && typeof b === 'boolean')
    return sign(Number(a) - Number(b));
  if (typeof a === 'string' && typeof b === 'string')
  {
    const x = [...a],
      y = [...b];
    for (let i = 0; i < Math.min(x.length, y.length); ++i)
    {
      const order = sign(x[i].codePointAt(0) - y[i].codePointAt(0));
      if (order) return order;
    }
    return sign(x.length - y.length);
  }
  if (a instanceof Raw && b instanceof Raw)
    return compareValues([...a.units], [...b.units]);
  if (a === UNIT && b === UNIT) return 0;
  if (a instanceof Presence && b instanceof Presence)
  {
    if (a.present !== b.present) return a.present ? 1 : -1;
    return a.present ? compareValues(a.value, b.value) : 0;
  }
  if (Array.isArray(a) && Array.isArray(b))
  {
    for (let i = 0; i < Math.min(a.length, b.length); ++i)
    {
      const order = compareValues(a[i], b[i]);
      if (order) return order;
    }
    return sign(a.length - b.length);
  }
  if (a instanceof DataValue && b instanceof DataValue)
  {
    if (a.tag !== b.tag)
    {
      if (a.tag === 'Maybe::Absent' && b.tag === 'Maybe::Present') return -1;
      if (a.tag === 'Maybe::Present' && b.tag === 'Maybe::Absent') return 1;
      return a.tag < b.tag ? -1 : 1;
    }
    return compareValues([...a.fields], [...b.fields]);
  }
  if (typeof a === 'number' && typeof b === 'number') return sign(a - b);
  const x = ratio(a),
    y = ratio(b);
  const difference = x.n * y.d - y.n * x.d;
  return difference > 0n ? 1 : difference < 0n ? -1 : 0;
}

export function helper(n, args, types, bits = 64)
{
  if (n === 'incompleteSearch') throw new Error(args[0]);
  const x = args[0];
  if (Object.hasOwn(sequenceHelpers, n)) return sequenceHelpers[n](args, types);
  if (n === 'startsWith') return args[0].startsWith(args[1]);
  if (n === 'endsWith') return args[0].endsWith(args[1]);
  if (n === 'textContains') return args[0].includes(args[1]);
  if (n === 'regexMatches') return regexMatches(args[0], args[1]);
  if (n === 'recorded')
    return recorded(
      args[0],
      args[1],
      types.length > 1 ? value => recordedText(value, types[1]) : render,
    );
  if (n === 'acquireResource') return acquireResource(args[0]);
  if (n === 'releaseResource') return releaseResource(args[0], args[1]);
  if (n === 'freePort') return freePort();
  if (n === 'checked') return true;
  if (n === 'select') return args[0] ? args[1] : args[2];
  if (n === 'compare')
    return new DataValue(
      ORDERING +
        ['Less', 'Equal', 'Greater'][compareValues(args[0], args[1]) + 1],
      [],
    );
  if (n === 'length')
    return BigInt(
      typeof x === 'string'
        ? [...x].length
        : x instanceof Raw
          ? x.units.length
          : x.length,
    );
  if (n === 'isPresent') return x.present;
  if (n === 'presentValue')
  {
    if (!x.present) throw new Error('absent presence value');
    return x.value;
  }

  if (n === 'real') return x.real;
  if (n === 'imag') return x.imaginary;
  if (n === 'negate')
  {
    if (exactType(types[0])) return binary('-', 0n, x, 'BigInt', types[0]);
    return x instanceof Complex ? new Complex(-x.real, -x.imaginary) : -x;
  }
  if (n === 'quot' || n === 'rem' || n === 'pow')
    return binary(n, ...args, ...types);
  if (n === 'isNaN') return Number.isNaN(x);
  if (n === 'isInfinite') return x === Infinity || x === -Infinity;
  if (n === 'isFinite') return Number.isFinite(x);
  if (n === 'isNegativeZero') return Object.is(x, -0);
  if (n === 'round')
  {
    const scale = BigInt(convert(args[1], 'Int32', bits)),
      factor =
        scale >= 0n
          ? new Rational(10n ** scale)
          : new Rational(1n, 10n ** -scale),
      v = ratio(x),
      a = new Rational(v.n * factor.n, v.d * factor.d);
    let q = a.n / a.d,
      r = a.n % a.d;
    const abs = r < 0n ? -r : r;
    if (abs * 2n > a.d || (abs * 2n === a.d && q % 2n !== 0n))
      q += a.n < 0n ? -1n : 1n;
    return decimal(new Rational(q * factor.d, factor.n));
  }
  return convert(x, n, bits);
}

// Sequences: Text (string, indexed by code point), Bytes (Uint8Array) and
// List (array). A slice is clamped to the sequence.
function sequenceItems(x)
{
  return typeof x === 'string' ? [...x] : x instanceof Raw ? x.units : x;
}
function sequenceLike(x, items)
{
  if (typeof x === 'string') return items.join('');
  if (x instanceof Uint8Array) return Uint8Array.from(items);
  if (x instanceof Raw) return new Raw(x.kind, items);
  return items;
}
const sequenceHelpers = {
  append: ([a, b]) =>
    sequenceLike(a, [...sequenceItems(a), ...sequenceItems(b)]),
  slice: ([x, start, end]) =>
  {
    const items = [...sequenceItems(x)],
      count = BigInt(items.length),
      clamp = n =>
        BigInt(n) < 0n ? 0n : BigInt(n) > count ? count : BigInt(n),
      i = clamp(start),
      j = clamp(end) < i ? i : clamp(end);
    return sequenceLike(x, items.slice(Number(i), Number(j)));
  },
  at: ([x, i]) =>
  {
    const index = BigInt(i);
    if (index < 0n || index >= BigInt(x.length))
      return construct('Maybe::Absent', []);
    return construct('Maybe::Present', [x[Number(index)]]);
  },
  range: ([lo, hi], types) =>
  {
    const out = [];
    for (let n = BigInt(lo); n < BigInt(hi); n++)
      out.push(convert(n, types[0]));
    return out;
  },
  octets: ([b]) => Array.from(b),
  bytesOf: ([xs]) => Uint8Array.from(xs, o => Number(o)),
  utf8: ([t]) => new TextEncoder().encode(t),
  utf16: ([t]) => new Raw('Utf16Text', utf16Units(t)),
  textOf: ([n]) => String(n),
  join: ([separator, parts]) => parts.join(separator),
  split: ([separator, text]) => splitText(separator, text),
  trim: ([text]) => trimText(text),
  isUnicodeWhitespace: ([text]) => isUnicodeWhitespaceText(text),
  trimAsciiControl: ([text]) => trimAsciiControlText(text),
  caseFold: ([text]) => caseFoldText(text),
  rfc822Uncommented: ([text]) => rfc822Uncommented(text),
  blake3: ([bytes]) => blake3(bytes),
  blake3Keyed: ([key, bytes]) => blake3Keyed(key, bytes),
  blake3DeriveKey: ([context, bytes]) => blake3DeriveKey(context, bytes),
  words: ([text]) => wordsOfText(text),
  lines: ([text]) => linesOfText(text),
};

// Unicode White_Space, the same set on every target.
function isWhiteSpace(point)
{
  return (
    (point >= 0x09 && point <= 0x0d) ||
    point === 0x20 ||
    point === 0x85 ||
    point === 0xa0 ||
    point === 0x1680 ||
    (point >= 0x2000 && point <= 0x200a) ||
    point === 0x2028 ||
    point === 0x2029 ||
    point === 0x202f ||
    point === 0x205f ||
    point === 0x3000
  );
}

function splitText(separator, text)
{
  return separator === '' ? [text] : text.split(separator);
}

function trimText(text)
{
  const points = Array.from(text);
  let start = 0;
  let end = points.length;
  while (start < end && isWhiteSpace(points[start].codePointAt(0))) start++;
  while (end > start && isWhiteSpace(points[end - 1].codePointAt(0))) end--;
  return points.slice(start, end).join('');
}

// Whether every code point is Unicode White_Space; the empty text is.
function isUnicodeWhitespaceText(text)
{
  for (const character of text)
  {
    if (!isWhiteSpace(character.codePointAt(0))) return false;
  }
  return true;
}

// The text without the code points up to U+0020 at its two ends.
// A JavaScript string is already UTF-16: its units are its char codes.
function utf16Units(text)
{
  const units = [];
  for (let i = 0; i < text.length; i++) units.push(text.charCodeAt(i));
  return units;
}

function trimAsciiControlText(text)
{
  let start = 0;
  let end = text.length;
  while (start < end && text.charCodeAt(start) <= 0x20) start++;
  while (end > start && text.charCodeAt(end - 1) <= 0x20) end--;
  return text.slice(start, end);
}

// Unicode 17.0.0 full default case folding (CaseFolding.txt, statuses C and
// F), the mapping prelude.caseFold applies: "code:folded" pairs in hex, the
// folded code points separated by spaces. test/RestrictionCaseFoldSpec.hs checks
// that every runtime's copy is the pinned file's. ref:DEC-restriction-case-fold
const CASE_FOLD_TABLE = [
  '41:61;42:62;43:63;44:64;45:65;46:66;47:67;48:68;49:69;4a:6a;4b:6b;',
  '4c:6c;4d:6d;4e:6e;4f:6f;50:70;51:71;52:72;53:73;54:74;55:75;56:76;',
  '57:77;58:78;59:79;5a:7a;b5:3bc;c0:e0;c1:e1;c2:e2;c3:e3;c4:e4;c5:e5;',
  'c6:e6;c7:e7;c8:e8;c9:e9;ca:ea;cb:eb;cc:ec;cd:ed;ce:ee;cf:ef;d0:f0;',
  'd1:f1;d2:f2;d3:f3;d4:f4;d5:f5;d6:f6;d8:f8;d9:f9;da:fa;db:fb;dc:fc;',
  'dd:fd;de:fe;df:73 73;100:101;102:103;104:105;106:107;108:109;10a:10b;',
  '10c:10d;10e:10f;110:111;112:113;114:115;116:117;118:119;11a:11b;',
  '11c:11d;11e:11f;120:121;122:123;124:125;126:127;128:129;12a:12b;',
  '12c:12d;12e:12f;130:69 307;132:133;134:135;136:137;139:13a;13b:13c;',
  '13d:13e;13f:140;141:142;143:144;145:146;147:148;149:2bc 6e;14a:14b;',
  '14c:14d;14e:14f;150:151;152:153;154:155;156:157;158:159;15a:15b;',
  '15c:15d;15e:15f;160:161;162:163;164:165;166:167;168:169;16a:16b;',
  '16c:16d;16e:16f;170:171;172:173;174:175;176:177;178:ff;179:17a;',
  '17b:17c;17d:17e;17f:73;181:253;182:183;184:185;186:254;187:188;',
  '189:256;18a:257;18b:18c;18e:1dd;18f:259;190:25b;191:192;193:260;',
  '194:263;196:269;197:268;198:199;19c:26f;19d:272;19f:275;1a0:1a1;',
  '1a2:1a3;1a4:1a5;1a6:280;1a7:1a8;1a9:283;1ac:1ad;1ae:288;1af:1b0;',
  '1b1:28a;1b2:28b;1b3:1b4;1b5:1b6;1b7:292;1b8:1b9;1bc:1bd;1c4:1c6;',
  '1c5:1c6;1c7:1c9;1c8:1c9;1ca:1cc;1cb:1cc;1cd:1ce;1cf:1d0;1d1:1d2;',
  '1d3:1d4;1d5:1d6;1d7:1d8;1d9:1da;1db:1dc;1de:1df;1e0:1e1;1e2:1e3;',
  '1e4:1e5;1e6:1e7;1e8:1e9;1ea:1eb;1ec:1ed;1ee:1ef;1f0:6a 30c;1f1:1f3;',
  '1f2:1f3;1f4:1f5;1f6:195;1f7:1bf;1f8:1f9;1fa:1fb;1fc:1fd;1fe:1ff;',
  '200:201;202:203;204:205;206:207;208:209;20a:20b;20c:20d;20e:20f;',
  '210:211;212:213;214:215;216:217;218:219;21a:21b;21c:21d;21e:21f;',
  '220:19e;222:223;224:225;226:227;228:229;22a:22b;22c:22d;22e:22f;',
  '230:231;232:233;23a:2c65;23b:23c;23d:19a;23e:2c66;241:242;243:180;',
  '244:289;245:28c;246:247;248:249;24a:24b;24c:24d;24e:24f;345:3b9;',
  '370:371;372:373;376:377;37f:3f3;386:3ac;388:3ad;389:3ae;38a:3af;',
  '38c:3cc;38e:3cd;38f:3ce;390:3b9 308 301;391:3b1;392:3b2;393:3b3;',
  '394:3b4;395:3b5;396:3b6;397:3b7;398:3b8;399:3b9;39a:3ba;39b:3bb;',
  '39c:3bc;39d:3bd;39e:3be;39f:3bf;3a0:3c0;3a1:3c1;3a3:3c3;3a4:3c4;',
  '3a5:3c5;3a6:3c6;3a7:3c7;3a8:3c8;3a9:3c9;3aa:3ca;3ab:3cb;',
  '3b0:3c5 308 301;3c2:3c3;3cf:3d7;3d0:3b2;3d1:3b8;3d5:3c6;3d6:3c0;',
  '3d8:3d9;3da:3db;3dc:3dd;3de:3df;3e0:3e1;3e2:3e3;3e4:3e5;3e6:3e7;',
  '3e8:3e9;3ea:3eb;3ec:3ed;3ee:3ef;3f0:3ba;3f1:3c1;3f4:3b8;3f5:3b5;',
  '3f7:3f8;3f9:3f2;3fa:3fb;3fd:37b;3fe:37c;3ff:37d;400:450;401:451;',
  '402:452;403:453;404:454;405:455;406:456;407:457;408:458;409:459;',
  '40a:45a;40b:45b;40c:45c;40d:45d;40e:45e;40f:45f;410:430;411:431;',
  '412:432;413:433;414:434;415:435;416:436;417:437;418:438;419:439;',
  '41a:43a;41b:43b;41c:43c;41d:43d;41e:43e;41f:43f;420:440;421:441;',
  '422:442;423:443;424:444;425:445;426:446;427:447;428:448;429:449;',
  '42a:44a;42b:44b;42c:44c;42d:44d;42e:44e;42f:44f;460:461;462:463;',
  '464:465;466:467;468:469;46a:46b;46c:46d;46e:46f;470:471;472:473;',
  '474:475;476:477;478:479;47a:47b;47c:47d;47e:47f;480:481;48a:48b;',
  '48c:48d;48e:48f;490:491;492:493;494:495;496:497;498:499;49a:49b;',
  '49c:49d;49e:49f;4a0:4a1;4a2:4a3;4a4:4a5;4a6:4a7;4a8:4a9;4aa:4ab;',
  '4ac:4ad;4ae:4af;4b0:4b1;4b2:4b3;4b4:4b5;4b6:4b7;4b8:4b9;4ba:4bb;',
  '4bc:4bd;4be:4bf;4c0:4cf;4c1:4c2;4c3:4c4;4c5:4c6;4c7:4c8;4c9:4ca;',
  '4cb:4cc;4cd:4ce;4d0:4d1;4d2:4d3;4d4:4d5;4d6:4d7;4d8:4d9;4da:4db;',
  '4dc:4dd;4de:4df;4e0:4e1;4e2:4e3;4e4:4e5;4e6:4e7;4e8:4e9;4ea:4eb;',
  '4ec:4ed;4ee:4ef;4f0:4f1;4f2:4f3;4f4:4f5;4f6:4f7;4f8:4f9;4fa:4fb;',
  '4fc:4fd;4fe:4ff;500:501;502:503;504:505;506:507;508:509;50a:50b;',
  '50c:50d;50e:50f;510:511;512:513;514:515;516:517;518:519;51a:51b;',
  '51c:51d;51e:51f;520:521;522:523;524:525;526:527;528:529;52a:52b;',
  '52c:52d;52e:52f;531:561;532:562;533:563;534:564;535:565;536:566;',
  '537:567;538:568;539:569;53a:56a;53b:56b;53c:56c;53d:56d;53e:56e;',
  '53f:56f;540:570;541:571;542:572;543:573;544:574;545:575;546:576;',
  '547:577;548:578;549:579;54a:57a;54b:57b;54c:57c;54d:57d;54e:57e;',
  '54f:57f;550:580;551:581;552:582;553:583;554:584;555:585;556:586;',
  '587:565 582;10a0:2d00;10a1:2d01;10a2:2d02;10a3:2d03;10a4:2d04;',
  '10a5:2d05;10a6:2d06;10a7:2d07;10a8:2d08;10a9:2d09;10aa:2d0a;',
  '10ab:2d0b;10ac:2d0c;10ad:2d0d;10ae:2d0e;10af:2d0f;10b0:2d10;',
  '10b1:2d11;10b2:2d12;10b3:2d13;10b4:2d14;10b5:2d15;10b6:2d16;',
  '10b7:2d17;10b8:2d18;10b9:2d19;10ba:2d1a;10bb:2d1b;10bc:2d1c;',
  '10bd:2d1d;10be:2d1e;10bf:2d1f;10c0:2d20;10c1:2d21;10c2:2d22;',
  '10c3:2d23;10c4:2d24;10c5:2d25;10c7:2d27;10cd:2d2d;13f8:13f0;',
  '13f9:13f1;13fa:13f2;13fb:13f3;13fc:13f4;13fd:13f5;1c80:432;1c81:434;',
  '1c82:43e;1c83:441;1c84:442;1c85:442;1c86:44a;1c87:463;1c88:a64b;',
  '1c89:1c8a;1c90:10d0;1c91:10d1;1c92:10d2;1c93:10d3;1c94:10d4;',
  '1c95:10d5;1c96:10d6;1c97:10d7;1c98:10d8;1c99:10d9;1c9a:10da;',
  '1c9b:10db;1c9c:10dc;1c9d:10dd;1c9e:10de;1c9f:10df;1ca0:10e0;',
  '1ca1:10e1;1ca2:10e2;1ca3:10e3;1ca4:10e4;1ca5:10e5;1ca6:10e6;',
  '1ca7:10e7;1ca8:10e8;1ca9:10e9;1caa:10ea;1cab:10eb;1cac:10ec;',
  '1cad:10ed;1cae:10ee;1caf:10ef;1cb0:10f0;1cb1:10f1;1cb2:10f2;',
  '1cb3:10f3;1cb4:10f4;1cb5:10f5;1cb6:10f6;1cb7:10f7;1cb8:10f8;',
  '1cb9:10f9;1cba:10fa;1cbd:10fd;1cbe:10fe;1cbf:10ff;1e00:1e01;',
  '1e02:1e03;1e04:1e05;1e06:1e07;1e08:1e09;1e0a:1e0b;1e0c:1e0d;',
  '1e0e:1e0f;1e10:1e11;1e12:1e13;1e14:1e15;1e16:1e17;1e18:1e19;',
  '1e1a:1e1b;1e1c:1e1d;1e1e:1e1f;1e20:1e21;1e22:1e23;1e24:1e25;',
  '1e26:1e27;1e28:1e29;1e2a:1e2b;1e2c:1e2d;1e2e:1e2f;1e30:1e31;',
  '1e32:1e33;1e34:1e35;1e36:1e37;1e38:1e39;1e3a:1e3b;1e3c:1e3d;',
  '1e3e:1e3f;1e40:1e41;1e42:1e43;1e44:1e45;1e46:1e47;1e48:1e49;',
  '1e4a:1e4b;1e4c:1e4d;1e4e:1e4f;1e50:1e51;1e52:1e53;1e54:1e55;',
  '1e56:1e57;1e58:1e59;1e5a:1e5b;1e5c:1e5d;1e5e:1e5f;1e60:1e61;',
  '1e62:1e63;1e64:1e65;1e66:1e67;1e68:1e69;1e6a:1e6b;1e6c:1e6d;',
  '1e6e:1e6f;1e70:1e71;1e72:1e73;1e74:1e75;1e76:1e77;1e78:1e79;',
  '1e7a:1e7b;1e7c:1e7d;1e7e:1e7f;1e80:1e81;1e82:1e83;1e84:1e85;',
  '1e86:1e87;1e88:1e89;1e8a:1e8b;1e8c:1e8d;1e8e:1e8f;1e90:1e91;',
  '1e92:1e93;1e94:1e95;1e96:68 331;1e97:74 308;1e98:77 30a;1e99:79 30a;',
  '1e9a:61 2be;1e9b:1e61;1e9e:73 73;1ea0:1ea1;1ea2:1ea3;1ea4:1ea5;',
  '1ea6:1ea7;1ea8:1ea9;1eaa:1eab;1eac:1ead;1eae:1eaf;1eb0:1eb1;',
  '1eb2:1eb3;1eb4:1eb5;1eb6:1eb7;1eb8:1eb9;1eba:1ebb;1ebc:1ebd;',
  '1ebe:1ebf;1ec0:1ec1;1ec2:1ec3;1ec4:1ec5;1ec6:1ec7;1ec8:1ec9;',
  '1eca:1ecb;1ecc:1ecd;1ece:1ecf;1ed0:1ed1;1ed2:1ed3;1ed4:1ed5;',
  '1ed6:1ed7;1ed8:1ed9;1eda:1edb;1edc:1edd;1ede:1edf;1ee0:1ee1;',
  '1ee2:1ee3;1ee4:1ee5;1ee6:1ee7;1ee8:1ee9;1eea:1eeb;1eec:1eed;',
  '1eee:1eef;1ef0:1ef1;1ef2:1ef3;1ef4:1ef5;1ef6:1ef7;1ef8:1ef9;',
  '1efa:1efb;1efc:1efd;1efe:1eff;1f08:1f00;1f09:1f01;1f0a:1f02;',
  '1f0b:1f03;1f0c:1f04;1f0d:1f05;1f0e:1f06;1f0f:1f07;1f18:1f10;',
  '1f19:1f11;1f1a:1f12;1f1b:1f13;1f1c:1f14;1f1d:1f15;1f28:1f20;',
  '1f29:1f21;1f2a:1f22;1f2b:1f23;1f2c:1f24;1f2d:1f25;1f2e:1f26;',
  '1f2f:1f27;1f38:1f30;1f39:1f31;1f3a:1f32;1f3b:1f33;1f3c:1f34;',
  '1f3d:1f35;1f3e:1f36;1f3f:1f37;1f48:1f40;1f49:1f41;1f4a:1f42;',
  '1f4b:1f43;1f4c:1f44;1f4d:1f45;1f50:3c5 313;1f52:3c5 313 300;',
  '1f54:3c5 313 301;1f56:3c5 313 342;1f59:1f51;1f5b:1f53;1f5d:1f55;',
  '1f5f:1f57;1f68:1f60;1f69:1f61;1f6a:1f62;1f6b:1f63;1f6c:1f64;',
  '1f6d:1f65;1f6e:1f66;1f6f:1f67;1f80:1f00 3b9;1f81:1f01 3b9;',
  '1f82:1f02 3b9;1f83:1f03 3b9;1f84:1f04 3b9;1f85:1f05 3b9;',
  '1f86:1f06 3b9;1f87:1f07 3b9;1f88:1f00 3b9;1f89:1f01 3b9;',
  '1f8a:1f02 3b9;1f8b:1f03 3b9;1f8c:1f04 3b9;1f8d:1f05 3b9;',
  '1f8e:1f06 3b9;1f8f:1f07 3b9;1f90:1f20 3b9;1f91:1f21 3b9;',
  '1f92:1f22 3b9;1f93:1f23 3b9;1f94:1f24 3b9;1f95:1f25 3b9;',
  '1f96:1f26 3b9;1f97:1f27 3b9;1f98:1f20 3b9;1f99:1f21 3b9;',
  '1f9a:1f22 3b9;1f9b:1f23 3b9;1f9c:1f24 3b9;1f9d:1f25 3b9;',
  '1f9e:1f26 3b9;1f9f:1f27 3b9;1fa0:1f60 3b9;1fa1:1f61 3b9;',
  '1fa2:1f62 3b9;1fa3:1f63 3b9;1fa4:1f64 3b9;1fa5:1f65 3b9;',
  '1fa6:1f66 3b9;1fa7:1f67 3b9;1fa8:1f60 3b9;1fa9:1f61 3b9;',
  '1faa:1f62 3b9;1fab:1f63 3b9;1fac:1f64 3b9;1fad:1f65 3b9;',
  '1fae:1f66 3b9;1faf:1f67 3b9;1fb2:1f70 3b9;1fb3:3b1 3b9;1fb4:3ac 3b9;',
  '1fb6:3b1 342;1fb7:3b1 342 3b9;1fb8:1fb0;1fb9:1fb1;1fba:1f70;',
  '1fbb:1f71;1fbc:3b1 3b9;1fbe:3b9;1fc2:1f74 3b9;1fc3:3b7 3b9;',
  '1fc4:3ae 3b9;1fc6:3b7 342;1fc7:3b7 342 3b9;1fc8:1f72;1fc9:1f73;',
  '1fca:1f74;1fcb:1f75;1fcc:3b7 3b9;1fd2:3b9 308 300;1fd3:3b9 308 301;',
  '1fd6:3b9 342;1fd7:3b9 308 342;1fd8:1fd0;1fd9:1fd1;1fda:1f76;',
  '1fdb:1f77;1fe2:3c5 308 300;1fe3:3c5 308 301;1fe4:3c1 313;',
  '1fe6:3c5 342;1fe7:3c5 308 342;1fe8:1fe0;1fe9:1fe1;1fea:1f7a;',
  '1feb:1f7b;1fec:1fe5;1ff2:1f7c 3b9;1ff3:3c9 3b9;1ff4:3ce 3b9;',
  '1ff6:3c9 342;1ff7:3c9 342 3b9;1ff8:1f78;1ff9:1f79;1ffa:1f7c;',
  '1ffb:1f7d;1ffc:3c9 3b9;2126:3c9;212a:6b;212b:e5;2132:214e;2160:2170;',
  '2161:2171;2162:2172;2163:2173;2164:2174;2165:2175;2166:2176;',
  '2167:2177;2168:2178;2169:2179;216a:217a;216b:217b;216c:217c;',
  '216d:217d;216e:217e;216f:217f;2183:2184;24b6:24d0;24b7:24d1;',
  '24b8:24d2;24b9:24d3;24ba:24d4;24bb:24d5;24bc:24d6;24bd:24d7;',
  '24be:24d8;24bf:24d9;24c0:24da;24c1:24db;24c2:24dc;24c3:24dd;',
  '24c4:24de;24c5:24df;24c6:24e0;24c7:24e1;24c8:24e2;24c9:24e3;',
  '24ca:24e4;24cb:24e5;24cc:24e6;24cd:24e7;24ce:24e8;24cf:24e9;',
  '2c00:2c30;2c01:2c31;2c02:2c32;2c03:2c33;2c04:2c34;2c05:2c35;',
  '2c06:2c36;2c07:2c37;2c08:2c38;2c09:2c39;2c0a:2c3a;2c0b:2c3b;',
  '2c0c:2c3c;2c0d:2c3d;2c0e:2c3e;2c0f:2c3f;2c10:2c40;2c11:2c41;',
  '2c12:2c42;2c13:2c43;2c14:2c44;2c15:2c45;2c16:2c46;2c17:2c47;',
  '2c18:2c48;2c19:2c49;2c1a:2c4a;2c1b:2c4b;2c1c:2c4c;2c1d:2c4d;',
  '2c1e:2c4e;2c1f:2c4f;2c20:2c50;2c21:2c51;2c22:2c52;2c23:2c53;',
  '2c24:2c54;2c25:2c55;2c26:2c56;2c27:2c57;2c28:2c58;2c29:2c59;',
  '2c2a:2c5a;2c2b:2c5b;2c2c:2c5c;2c2d:2c5d;2c2e:2c5e;2c2f:2c5f;',
  '2c60:2c61;2c62:26b;2c63:1d7d;2c64:27d;2c67:2c68;2c69:2c6a;2c6b:2c6c;',
  '2c6d:251;2c6e:271;2c6f:250;2c70:252;2c72:2c73;2c75:2c76;2c7e:23f;',
  '2c7f:240;2c80:2c81;2c82:2c83;2c84:2c85;2c86:2c87;2c88:2c89;2c8a:2c8b;',
  '2c8c:2c8d;2c8e:2c8f;2c90:2c91;2c92:2c93;2c94:2c95;2c96:2c97;',
  '2c98:2c99;2c9a:2c9b;2c9c:2c9d;2c9e:2c9f;2ca0:2ca1;2ca2:2ca3;',
  '2ca4:2ca5;2ca6:2ca7;2ca8:2ca9;2caa:2cab;2cac:2cad;2cae:2caf;',
  '2cb0:2cb1;2cb2:2cb3;2cb4:2cb5;2cb6:2cb7;2cb8:2cb9;2cba:2cbb;',
  '2cbc:2cbd;2cbe:2cbf;2cc0:2cc1;2cc2:2cc3;2cc4:2cc5;2cc6:2cc7;',
  '2cc8:2cc9;2cca:2ccb;2ccc:2ccd;2cce:2ccf;2cd0:2cd1;2cd2:2cd3;',
  '2cd4:2cd5;2cd6:2cd7;2cd8:2cd9;2cda:2cdb;2cdc:2cdd;2cde:2cdf;',
  '2ce0:2ce1;2ce2:2ce3;2ceb:2cec;2ced:2cee;2cf2:2cf3;a640:a641;',
  'a642:a643;a644:a645;a646:a647;a648:a649;a64a:a64b;a64c:a64d;',
  'a64e:a64f;a650:a651;a652:a653;a654:a655;a656:a657;a658:a659;',
  'a65a:a65b;a65c:a65d;a65e:a65f;a660:a661;a662:a663;a664:a665;',
  'a666:a667;a668:a669;a66a:a66b;a66c:a66d;a680:a681;a682:a683;',
  'a684:a685;a686:a687;a688:a689;a68a:a68b;a68c:a68d;a68e:a68f;',
  'a690:a691;a692:a693;a694:a695;a696:a697;a698:a699;a69a:a69b;',
  'a722:a723;a724:a725;a726:a727;a728:a729;a72a:a72b;a72c:a72d;',
  'a72e:a72f;a732:a733;a734:a735;a736:a737;a738:a739;a73a:a73b;',
  'a73c:a73d;a73e:a73f;a740:a741;a742:a743;a744:a745;a746:a747;',
  'a748:a749;a74a:a74b;a74c:a74d;a74e:a74f;a750:a751;a752:a753;',
  'a754:a755;a756:a757;a758:a759;a75a:a75b;a75c:a75d;a75e:a75f;',
  'a760:a761;a762:a763;a764:a765;a766:a767;a768:a769;a76a:a76b;',
  'a76c:a76d;a76e:a76f;a779:a77a;a77b:a77c;a77d:1d79;a77e:a77f;',
  'a780:a781;a782:a783;a784:a785;a786:a787;a78b:a78c;a78d:265;a790:a791;',
  'a792:a793;a796:a797;a798:a799;a79a:a79b;a79c:a79d;a79e:a79f;',
  'a7a0:a7a1;a7a2:a7a3;a7a4:a7a5;a7a6:a7a7;a7a8:a7a9;a7aa:266;a7ab:25c;',
  'a7ac:261;a7ad:26c;a7ae:26a;a7b0:29e;a7b1:287;a7b2:29d;a7b3:ab53;',
  'a7b4:a7b5;a7b6:a7b7;a7b8:a7b9;a7ba:a7bb;a7bc:a7bd;a7be:a7bf;',
  'a7c0:a7c1;a7c2:a7c3;a7c4:a794;a7c5:282;a7c6:1d8e;a7c7:a7c8;a7c9:a7ca;',
  'a7cb:264;a7cc:a7cd;a7ce:a7cf;a7d0:a7d1;a7d2:a7d3;a7d4:a7d5;a7d6:a7d7;',
  'a7d8:a7d9;a7da:a7db;a7dc:19b;a7f5:a7f6;ab70:13a0;ab71:13a1;ab72:13a2;',
  'ab73:13a3;ab74:13a4;ab75:13a5;ab76:13a6;ab77:13a7;ab78:13a8;',
  'ab79:13a9;ab7a:13aa;ab7b:13ab;ab7c:13ac;ab7d:13ad;ab7e:13ae;',
  'ab7f:13af;ab80:13b0;ab81:13b1;ab82:13b2;ab83:13b3;ab84:13b4;',
  'ab85:13b5;ab86:13b6;ab87:13b7;ab88:13b8;ab89:13b9;ab8a:13ba;',
  'ab8b:13bb;ab8c:13bc;ab8d:13bd;ab8e:13be;ab8f:13bf;ab90:13c0;',
  'ab91:13c1;ab92:13c2;ab93:13c3;ab94:13c4;ab95:13c5;ab96:13c6;',
  'ab97:13c7;ab98:13c8;ab99:13c9;ab9a:13ca;ab9b:13cb;ab9c:13cc;',
  'ab9d:13cd;ab9e:13ce;ab9f:13cf;aba0:13d0;aba1:13d1;aba2:13d2;',
  'aba3:13d3;aba4:13d4;aba5:13d5;aba6:13d6;aba7:13d7;aba8:13d8;',
  'aba9:13d9;abaa:13da;abab:13db;abac:13dc;abad:13dd;abae:13de;',
  'abaf:13df;abb0:13e0;abb1:13e1;abb2:13e2;abb3:13e3;abb4:13e4;',
  'abb5:13e5;abb6:13e6;abb7:13e7;abb8:13e8;abb9:13e9;abba:13ea;',
  'abbb:13eb;abbc:13ec;abbd:13ed;abbe:13ee;abbf:13ef;fb00:66 66;',
  'fb01:66 69;fb02:66 6c;fb03:66 66 69;fb04:66 66 6c;fb05:73 74;',
  'fb06:73 74;fb13:574 576;fb14:574 565;fb15:574 56b;fb16:57e 576;',
  'fb17:574 56d;ff21:ff41;ff22:ff42;ff23:ff43;ff24:ff44;ff25:ff45;',
  'ff26:ff46;ff27:ff47;ff28:ff48;ff29:ff49;ff2a:ff4a;ff2b:ff4b;',
  'ff2c:ff4c;ff2d:ff4d;ff2e:ff4e;ff2f:ff4f;ff30:ff50;ff31:ff51;',
  'ff32:ff52;ff33:ff53;ff34:ff54;ff35:ff55;ff36:ff56;ff37:ff57;',
  'ff38:ff58;ff39:ff59;ff3a:ff5a;10400:10428;10401:10429;10402:1042a;',
  '10403:1042b;10404:1042c;10405:1042d;10406:1042e;10407:1042f;',
  '10408:10430;10409:10431;1040a:10432;1040b:10433;1040c:10434;',
  '1040d:10435;1040e:10436;1040f:10437;10410:10438;10411:10439;',
  '10412:1043a;10413:1043b;10414:1043c;10415:1043d;10416:1043e;',
  '10417:1043f;10418:10440;10419:10441;1041a:10442;1041b:10443;',
  '1041c:10444;1041d:10445;1041e:10446;1041f:10447;10420:10448;',
  '10421:10449;10422:1044a;10423:1044b;10424:1044c;10425:1044d;',
  '10426:1044e;10427:1044f;104b0:104d8;104b1:104d9;104b2:104da;',
  '104b3:104db;104b4:104dc;104b5:104dd;104b6:104de;104b7:104df;',
  '104b8:104e0;104b9:104e1;104ba:104e2;104bb:104e3;104bc:104e4;',
  '104bd:104e5;104be:104e6;104bf:104e7;104c0:104e8;104c1:104e9;',
  '104c2:104ea;104c3:104eb;104c4:104ec;104c5:104ed;104c6:104ee;',
  '104c7:104ef;104c8:104f0;104c9:104f1;104ca:104f2;104cb:104f3;',
  '104cc:104f4;104cd:104f5;104ce:104f6;104cf:104f7;104d0:104f8;',
  '104d1:104f9;104d2:104fa;104d3:104fb;10570:10597;10571:10598;',
  '10572:10599;10573:1059a;10574:1059b;10575:1059c;10576:1059d;',
  '10577:1059e;10578:1059f;10579:105a0;1057a:105a1;1057c:105a3;',
  '1057d:105a4;1057e:105a5;1057f:105a6;10580:105a7;10581:105a8;',
  '10582:105a9;10583:105aa;10584:105ab;10585:105ac;10586:105ad;',
  '10587:105ae;10588:105af;10589:105b0;1058a:105b1;1058c:105b3;',
  '1058d:105b4;1058e:105b5;1058f:105b6;10590:105b7;10591:105b8;',
  '10592:105b9;10594:105bb;10595:105bc;10c80:10cc0;10c81:10cc1;',
  '10c82:10cc2;10c83:10cc3;10c84:10cc4;10c85:10cc5;10c86:10cc6;',
  '10c87:10cc7;10c88:10cc8;10c89:10cc9;10c8a:10cca;10c8b:10ccb;',
  '10c8c:10ccc;10c8d:10ccd;10c8e:10cce;10c8f:10ccf;10c90:10cd0;',
  '10c91:10cd1;10c92:10cd2;10c93:10cd3;10c94:10cd4;10c95:10cd5;',
  '10c96:10cd6;10c97:10cd7;10c98:10cd8;10c99:10cd9;10c9a:10cda;',
  '10c9b:10cdb;10c9c:10cdc;10c9d:10cdd;10c9e:10cde;10c9f:10cdf;',
  '10ca0:10ce0;10ca1:10ce1;10ca2:10ce2;10ca3:10ce3;10ca4:10ce4;',
  '10ca5:10ce5;10ca6:10ce6;10ca7:10ce7;10ca8:10ce8;10ca9:10ce9;',
  '10caa:10cea;10cab:10ceb;10cac:10cec;10cad:10ced;10cae:10cee;',
  '10caf:10cef;10cb0:10cf0;10cb1:10cf1;10cb2:10cf2;10d50:10d70;',
  '10d51:10d71;10d52:10d72;10d53:10d73;10d54:10d74;10d55:10d75;',
  '10d56:10d76;10d57:10d77;10d58:10d78;10d59:10d79;10d5a:10d7a;',
  '10d5b:10d7b;10d5c:10d7c;10d5d:10d7d;10d5e:10d7e;10d5f:10d7f;',
  '10d60:10d80;10d61:10d81;10d62:10d82;10d63:10d83;10d64:10d84;',
  '10d65:10d85;118a0:118c0;118a1:118c1;118a2:118c2;118a3:118c3;',
  '118a4:118c4;118a5:118c5;118a6:118c6;118a7:118c7;118a8:118c8;',
  '118a9:118c9;118aa:118ca;118ab:118cb;118ac:118cc;118ad:118cd;',
  '118ae:118ce;118af:118cf;118b0:118d0;118b1:118d1;118b2:118d2;',
  '118b3:118d3;118b4:118d4;118b5:118d5;118b6:118d6;118b7:118d7;',
  '118b8:118d8;118b9:118d9;118ba:118da;118bb:118db;118bc:118dc;',
  '118bd:118dd;118be:118de;118bf:118df;16e40:16e60;16e41:16e61;',
  '16e42:16e62;16e43:16e63;16e44:16e64;16e45:16e65;16e46:16e66;',
  '16e47:16e67;16e48:16e68;16e49:16e69;16e4a:16e6a;16e4b:16e6b;',
  '16e4c:16e6c;16e4d:16e6d;16e4e:16e6e;16e4f:16e6f;16e50:16e70;',
  '16e51:16e71;16e52:16e72;16e53:16e73;16e54:16e74;16e55:16e75;',
  '16e56:16e76;16e57:16e77;16e58:16e78;16e59:16e79;16e5a:16e7a;',
  '16e5b:16e7b;16e5c:16e7c;16e5d:16e7d;16e5e:16e7e;16e5f:16e7f;',
  '16ea0:16ebb;16ea1:16ebc;16ea2:16ebd;16ea3:16ebe;16ea4:16ebf;',
  '16ea5:16ec0;16ea6:16ec1;16ea7:16ec2;16ea8:16ec3;16ea9:16ec4;',
  '16eaa:16ec5;16eab:16ec6;16eac:16ec7;16ead:16ec8;16eae:16ec9;',
  '16eaf:16eca;16eb0:16ecb;16eb1:16ecc;16eb2:16ecd;16eb3:16ece;',
  '16eb4:16ecf;16eb5:16ed0;16eb6:16ed1;16eb7:16ed2;16eb8:16ed3;',
  '1e900:1e922;1e901:1e923;1e902:1e924;1e903:1e925;1e904:1e926;',
  '1e905:1e927;1e906:1e928;1e907:1e929;1e908:1e92a;1e909:1e92b;',
  '1e90a:1e92c;1e90b:1e92d;1e90c:1e92e;1e90d:1e92f;1e90e:1e930;',
  '1e90f:1e931;1e910:1e932;1e911:1e933;1e912:1e934;1e913:1e935;',
  '1e914:1e936;1e915:1e937;1e916:1e938;1e917:1e939;1e918:1e93a;',
  '1e919:1e93b;1e91a:1e93c;1e91b:1e93d;1e91c:1e93e;1e91d:1e93f;',
  '1e91e:1e940;1e91f:1e941;1e920:1e942;1e921:1e943',
].join('');
let caseFoldPoints = null;

// The text with each code point replaced by its full case folding.
function caseFoldText(text)
{
  if (caseFoldPoints === null)
  {
    caseFoldPoints = new Map();
    for (const entry of CASE_FOLD_TABLE.split(';'))
    {
      const [key, folded] = entry.split(':');
      caseFoldPoints.set(
        parseInt(key, 16),
        String.fromCodePoint(...folded.split(' ').map(p => parseInt(p, 16))),
      );
    }
  }
  let out = '';
  for (const character of text)
  {
    out += caseFoldPoints.get(character.codePointAt(0)) ?? character;
  }
  return out;
}

function wordsOfText(text)
{
  const out = [];
  let word = '';
  for (const character of text)
  {
    if (isWhiteSpace(character.codePointAt(0)))
    {
      if (word !== '') out.push(word);
      word = '';
    }
    else word += character;
  }
  if (word !== '') out.push(word);
  return out;
}

function linesOfText(text)
{
  const pieces = text.split('\n');
  if (pieces[pieces.length - 1] === '') pieces.pop();
  return pieces;
}

// Round an exact rational directly to IEEE precision, including subnormal ties.
function exactFloat(r, t)
{
  if (r.n === 0n) return 0;
  const negative = r.n < 0n,
    n = negative ? -r.n : r.n,
    d = r.d,
    single = t === 'Float32';
  const p = single ? 24 : 53,
    bias = single ? 127 : 1023,
    emin = 1 - bias,
    emax = bias;
  let e = n.toString(2).length - d.toString(2).length;
  if (e >= 0 ? n < d << BigInt(e) : n << BigInt(-e) < d) e--;
  if (e > emax) return negative ? -Infinity : Infinity;
  const scale = Math.max(e, emin) - (p - 1);
  const num = scale < 0 ? n << BigInt(-scale) : n,
    den = scale > 0 ? d << BigInt(scale) : d;
  let q = num / den,
    rem = num % den;
  if (rem * 2n > den || (rem * 2n === den && q % 2n !== 0n)) q++;
  e = Math.max(e, emin);
  if (q === 1n << BigInt(p))
  {
    q >>= 1n;
    e++;
  }
  if (e > emax) return negative ? -Infinity : Infinity;
  const hidden = 1n << BigInt(p - 1),
    exponent = q < hidden ? 0 : e + bias,
    mantissa = q < hidden ? q : q - hidden;
  const bits =
    (BigInt(negative ? 1 : 0) << BigInt(single ? 31 : 63)) |
    (BigInt(exponent) << BigInt(p - 1)) |
    mantissa;
  const view = new DataView(new ArrayBuffer(8));
  if (single)
  {
    view.setUint32(0, Number(bits));
    return view.getFloat32(0);
  }
  view.setBigUint64(0, bits);
  return view.getFloat64(0);
}

// Abilities (docs/explanation/abilities.md). Handlers travel in the symbols
// Map generated code passes to every definition: that Map is the evidence of
// evidence-passing compilation. A law installs one handler per ability; an
// operation finds the handler of its ability there. The Fail ability's
// handlers abort, so raise throws a Failure and attempt catches it.
const HANDLERS = '_lawspec_handlers';

export class Failure extends Error
{
  constructor(ability, value)
  {
    super(`failed with ${String(value)} (${ability})`);
    this.ability = ability;
    this.value = value;
  }
}

export function installHandlers(symbols, handlers)
{
  const table = new Map(symbols.get(HANDLERS) ?? []);
  for (const [key, value] of Object.entries(handlers)) table.set(key, value);
  symbols.set(HANDLERS, table);
  return symbols;
}

export function handler(symbols, ability)
{
  const table = symbols instanceof Map ? symbols.get(HANDLERS) : undefined;
  if (table === undefined || !table.has(ability))
    throw new Error(
      `no handler for the ability ${ability}: a law names one with \`using\`, or runs under each lawful handler`,
    );
  return table.get(ability);
}

export function raiseFailure(ability, value)
{
  throw new Failure(ability, value);
}

export function attempt(ability, body, right, left)
{
  let value;
  try
  {
    value = body();
  }
  catch (error)
  {
    if (error instanceof Failure && error.ability === ability)
      return left(error.value);
    throw error;
  }
  return right(value);
}

export async function attemptAsync(ability, body, right, left)
{
  let value;
  try
  {
    value = await body();
  }
  catch (error)
  {
    if (error instanceof Failure && error.ability === ability)
      return left(error.value);
    throw error;
  }
  return right(value);
}

// The schema a handler's values cross with: the bound native types when
// lawspec.edn binds them (the native bindings module sets it).
let boundHandlerSchema = null;
export function setHandlerSchema(schema)
{
  boundHandlerSchema = schema;
}
export function handlerSchema(fallback)
{
  return boundHandlerSchema ?? fallback;
}
export function handlerSchemaBound()
{
  return boundHandlerSchema !== null;
}

// handle e with h end: runs body with these handlers installed, then puts
// back the ones they replaced.
export function withHandlers(symbols, handlers, body)
{
  const previous = symbols.get(HANDLERS);
  const table = new Map(previous ?? []);
  for (const [key, value] of Object.entries(handlers)) table.set(key, value);
  symbols.set(HANDLERS, table);
  try
  {
    return body();
  }
  finally
  {
    if (previous === undefined) symbols.delete(HANDLERS);
    else symbols.set(HANDLERS, previous);
  }
}

// Native code (an adapter, or a production handler) throws Fail to fail
// with a value of the failure type its signature names: `fails with E`.
export class Fail extends Error
{
  constructor(value)
  {
    super(`failed with ${String(value)}`);
    this.value = value;
  }
}

// Calls native code that may fail: a Fail it throws, or an error
// lawspec.edn maps to a failure ([class, make] pairs), becomes a failure of
// the ability.
export function nativeFailures(ability, convert, body, mapped = [])
{
  try
  {
    return body();
  }
  catch (error)
  {
    if (error instanceof Fail) throw new Failure(ability, convert(error.value));
    for (const [kind, make] of mapped)
    {
      if (error instanceof kind) throw new Failure(ability, make(error));
    }
    throw error;
  }
}

// The same for async native code: a rejected promise fails the same way.
export async function nativeFailuresAsync(ability, convert, body, mapped = [])
{
  try
  {
    return await body();
  }
  catch (error)
  {
    if (error instanceof Fail) throw new Failure(ability, convert(error.value));
    for (const [kind, make] of mapped)
    {
      if (error instanceof kind) throw new Failure(ability, make(error));
    }
    throw error;
  }
}

export function countCalls(recording, operation, matches = null)
{
  if (
    recording === null ||
    typeof recording !== 'object' ||
    !Array.isArray(recording.calls)
  )
    throw new TypeError(
      'calls of needs a recording handler: `using recording`',
    );
  return recording.calls.filter(
    ([name, args]) => name === operation && (matches === null || matches(args)),
  ).length;
}

export function unitResult(value)
{
  return value === undefined ? UNIT : validate(value, 'Unit');
}

/**
 * Domain generation operates on exact values independently of test frameworks.
 * It draws the same value every target draws for a seed, so a failing seed
 * reproduces anywhere. ref:DEC-portable-seeded-generation
 */
export function sample(t, seed, bits = 64)
{
  let n = BigInt(seed);
  const next = () =>
    (n = BigInt.asUintN(256, n * 6364136223846793005n + 1442695040888963407n));
  for (let j = 0; j < 8; j++) next();
  if (t.startsWith('Nullable ') || t.startsWith('Optional '))
  {
    const [kind, ...rest] = t.split(' ');
    return new Presence(
      kind,
      !!(seed % 2),
      seed % 2 ? sample(rest.join(' '), Math.trunc(seed / 2), bits) : undefined,
    );
  }
  if (integerType(t))
  {
    let [lo, hi] = bounds(t, bits);
    lo ??= -(2n ** 256n);
    hi ??= 2n ** 256n;
    return convert(lo + (n % (hi - lo + 1n)), t, bits);
  }
  if (t === 'Bool') return !!(seed % 2);
  if (t === 'Decimal')
    return new Decimal(n - 2n ** 255n, BigInt((seed % 41) - 20));
  if (t === 'Rational')
    return new Rational(n - 2n ** 255n, (next() % 2n ** 128n) + 1n);
  if (t.startsWith('Float'))
    return literal({
      type: t,
      bits: BigInt.asUintN(t === 'Float32' ? 32 : 64, n)
        .toString(16)
        .padStart(t === 'Float32' ? 8 : 16, '0'),
    });
  if (t.startsWith('Complex'))
  {
    const c = t === 'Complex64' ? 'Float32' : 'Float64';
    return new Complex(sample(c, seed, bits), sample(c, seed + 1, bits));
  }
  if (t === 'Unit') return UNIT;
  if (t === 'Null') return null;
  if (t === 'Undefined') return undefined;
  if (t === 'Symbol') return Symbol('same');
  const maximum =
    t === 'Bytes'
      ? 256
      : ['Utf16Text', 'CodeUnit16'].includes(t)
        ? 65536
        : 1114112;
  const unit = () =>
  {
    let c;
    do
    {
      c = Number(next() % BigInt(maximum));
    } while (['Char', 'Text'].includes(t) && c >= 55296 && c <= 57343);
    return c;
  };
  if (t === 'Char') return String.fromCodePoint(unit());
  if (['CodePoint', 'CodeUnit16'].includes(t)) return unit();
  const xs = Array.from({length: Number(n % 40n)}, unit);
  if (t === 'Text') return String.fromCodePoint(...xs);
  if (t === 'Bytes') return new Uint8Array(xs);
  return new Raw(t, xs);
}
const floorRatio = r => r.n / r.d - (r.n < 0n && r.n % r.d !== 0n ? 1n : 0n);
const ceilRatio = r => -floorRatio(new Rational(-r.n, r.d));
export function domainCandidates(t, seed, bits, restrictions, hints)
{
  let candidates = [];
  for (const hint of hints)
  {
    try
    {
      candidates.push(convert(hint, t, bits));
    }
    catch
    {}
  }
  if (integerType(t))
  {
    let [lo, hi] = bounds(t, bits);
    for (const [op, value] of restrictions)
    {
      const r = ratio(value);
      if (['>', '>=', '=='].includes(op))
      {
        const v = op === '>' ? floorRatio(r) + 1n : ceilRatio(r);
        lo = lo === null || v > lo ? v : lo;
      }
      if (['<', '<=', '=='].includes(op))
      {
        const v = op === '<' ? ceilRatio(r) - 1n : floorRatio(r);
        hi = hi === null || v < hi ? v : hi;
      }
    }
    if (lo !== null && hi !== null && lo > hi) return [];
    const lower =
        lo ?? ((hi ?? 0n) < 0n ? (hi ?? 0n) - 2n ** 256n : -(2n ** 256n)),
      upper = hi ?? ((lo ?? 0n) > 0n ? (lo ?? 0n) + 2n ** 256n : 2n ** 256n);
    candidates.push(lower, upper, 0n, 1n, -1n, lower + 1n, upper - 1n);
    let n = BigInt(seed);
    for (let j = 0; j < 8; j++)
    {
      n = BigInt.asUintN(256, n * 6364136223846793005n + 1442695040888963407n);
      candidates.push(lower + (n % (upper - lower + 1n)));
    }
    candidates = candidates
      .filter(
        v =>
          ['number', 'bigint'].includes(typeof v) &&
          BigInt(v) >= lower &&
          BigInt(v) <= upper,
      )
      .map(v => convert(v, t, bits));
  }
  else
    for (let j = 0; j < 8; j++)
      candidates.push(sample(t, seed + j * 7919, bits));
  if (candidates.length)
  {
    const offset =
      ((seed % candidates.length) + candidates.length) % candidates.length;
    candidates = [...candidates.slice(offset), ...candidates.slice(0, offset)];
  }
  return candidates;
}
export function generateTuple(domains, seed, attempts, prefix = [])
{
  let used = 0,
    lastPrefix = prefix;
  const search = values =>
  {
    lastPrefix = values;
    if (values.length === domains.length) return values;
    if (used >= attempts) return null;
    used++;
    const [candidates, accept] = domains[values.length];
    for (const value of candidates(values, seed + used * 7919))
    {
      if (used >= attempts) break;
      used++;
      const next = [...values, value];
      if (accept(next))
      {
        const result = search(next);
        if (result !== null) return result;
      }
    }
    return null;
  };
  while (used < attempts)
  {
    const result = search([...prefix]);
    if (result !== null) return result;
  }
  throw new Error(
    `refinement-generation-exhausted after ${used} attempts; ` +
      `prefix=${lastPrefix.map(String)}; seed=${seed}`,
  );
}
// A refinement as a fast-check filter that gives up. fast-check's filter
// draws until a value passes, so a refinement random values never meet would
// run forever; after `attempts` rejections in a row this throws instead, with
// `exhausted` as the message when the caller has a better one (a strategy's
// `such that`).
export function accepting(attempts, accept, exhausted)
{
  let rejected = 0;
  return value =>
  {
    if (accept(value))
    {
      rejected = 0;
      return true;
    }
    rejected++;
    if (rejected >= attempts)
    {
      rejected = 0;
      throw new Error(
        exhausted ??
          `refinement-generation-exhausted after ${attempts} attempts; ` +
            'no generated value satisfied the refinement',
      );
    }
    return false;
  };
}
export function requireContract(condition, context, names = [], values = [])
{
  if (condition === true) return;
  const given = names.map((name, i) => `${name} = ${shown(values[i])}`);
  throw new Error(given.length ? `${context} | ${given.join(', ')}` : context);
}
export function refinedCase(
  domains,
  seed,
  attempts,
  shrinks,
  check,
  context = 'refinement',
)
{
  let values;
  try
  {
    values = generateTuple(domains, seed, attempts);
  }
  catch (error)
  {
    throw new Error(`${context}: ${error.message}`, {cause: error});
  }
  try
  {
    check(values);
  }
  catch (original)
  {
    let best = values,
      budget = shrinks;
    for (let i = 0; i < best.length; i++)
    {
      const current = best[i],
        integer =
          typeof current === 'bigint' ||
          (typeof current === 'number' && Number.isSafeInteger(current));
      const candidates = domains[i][0](best.slice(0, i), 0);
      if (integer)
      {
        const initial = BigInt(current);
        let reduced = initial;
        candidates.unshift(
          typeof current === 'number' ? 0 : 0n,
          typeof current === 'number'
            ? Math.sign(current)
            : initial > 0n
              ? 1n
              : -1n,
        );
        while (reduced > 1n || reduced < -1n)
        {
          reduced /= 2n;
          candidates.splice(
            2,
            0,
            typeof current === 'number' ? Number(reduced) : reduced,
          );
        }
      }
      for (const candidate of candidates)
      {
        if (budget-- <= 0) break;
        if (complexity(candidate) >= complexity(best[i])) continue;
        const prefix = [...best.slice(0, i), candidate];
        if (!domains[i][1](prefix)) continue;
        let trial;
        try
        {
          trial = generateTuple(domains, seed, Math.min(attempts, 100), prefix);
        }
        catch (error)
        {
          if (error.message.startsWith('refinement-generation-exhausted'))
            continue;
          throw error;
        }
        try
        {
          check(trial);
        }
        catch
        {
          best = trial;
        }
      }
    }
    throw new Error(
      `${context}: ${original.message}; ` +
        `refined counterexample=${best.map(String)}; seed=${seed}`,
      {cause: original},
    );
  }
}

// refinedCase for checks that await async adapters.
export async function refinedCaseAsync(
  domains,
  seed,
  attempts,
  shrinks,
  check,
  context = 'refinement',
)
{
  let values;
  try
  {
    values = generateTuple(domains, seed, attempts);
  }
  catch (error)
  {
    throw new Error(`${context}: ${error.message}`, {cause: error});
  }
  try
  {
    await check(values);
  }
  catch (original)
  {
    let best = values,
      budget = shrinks;
    for (let i = 0; i < best.length; i++)
    {
      const current = best[i],
        integer =
          typeof current === 'bigint' ||
          (typeof current === 'number' && Number.isSafeInteger(current));
      const candidates = domains[i][0](best.slice(0, i), 0);
      if (integer)
      {
        const initial = BigInt(current);
        let reduced = initial;
        candidates.unshift(
          typeof current === 'number' ? 0 : 0n,
          typeof current === 'number'
            ? Math.sign(current)
            : initial > 0n
              ? 1n
              : -1n,
        );
        while (reduced > 1n || reduced < -1n)
        {
          reduced /= 2n;
          candidates.splice(
            2,
            0,
            typeof current === 'number' ? Number(reduced) : reduced,
          );
        }
      }
      for (const candidate of candidates)
      {
        if (budget-- <= 0) break;
        if (complexity(candidate) >= complexity(best[i])) continue;
        const prefix = [...best.slice(0, i), candidate];
        if (!domains[i][1](prefix)) continue;
        let trial;
        try
        {
          trial = generateTuple(domains, seed, Math.min(attempts, 100), prefix);
        }
        catch (error)
        {
          if (error.message.startsWith('refinement-generation-exhausted'))
            continue;
          throw error;
        }
        try
        {
          await check(trial);
        }
        catch
        {
          best = trial;
        }
      }
    }
    throw new Error(
      `${context}: ${original.message}; ` +
        `refined counterexample=${best.map(String)}; seed=${seed}`,
      {cause: original},
    );
  }
}

function complexity(value)
{
  if (value instanceof Presence)
    return value.present ? 1n + complexity(value.value) : 0n;
  if (value instanceof Raw) return BigInt(value.units.length);
  if (value instanceof Uint8Array) return BigInt(value.length);
  if (typeof value === 'string') return BigInt([...value].length);
  if (typeof value === 'bigint') return value < 0n ? -value : value;
  if (typeof value === 'number')
  {
    if (Number.isSafeInteger(value)) return BigInt(Math.abs(value));
    const view = new DataView(new ArrayBuffer(8));
    view.setFloat64(0, Math.abs(value));
    return view.getBigUint64(0);
  }
  if (typeof value === 'boolean') return value ? 1n : 0n;
  if (value instanceof Decimal || value instanceof Rational)
  {
    const r = ratio(value);
    return (r.n < 0n ? -r.n : r.n) + r.d - 1n;
  }
  if (value instanceof Complex)
    return complexity(value.real) + complexity(value.imaginary);
  if (typeof value === 'symbol') return 1n;
  return 0n;
}

export function construct(tag, fields)
{
  if (
    (tag === 'Maybe::Absent' && fields.length === 0) ||
    (['Maybe::Present', 'Either::Left', 'Either::Right'].includes(tag) &&
      fields.length === 1)
  )
  {
    return new DataValue(tag, fields);
  }
  if (tag === 'List::Nil' && fields.length === 0) return [];
  if (tag === 'List::Cons' && fields.length === 2 && Array.isArray(fields[1]))
  {
    return [fields[0], ...fields[1]];
  }
  throw new TypeError('invalid constructor or arity: ' + tag);
}

export function allElements(value, predicate)
{
  if (!Array.isArray(value))
    throw new TypeError('expected List in element predicate');
  for (let index = 0; index < value.length; index++)
  {
    try
    {
      const accepted = predicate(value[index]);
      if (typeof accepted !== 'boolean')
      {
        throw new TypeError('element predicate must return Bool');
      }
      if (!accepted) return false;
    }
    catch (error)
    {
      throw new Error(`List element ${index}: ${error.message}`, {
        cause: error,
      });
    }
  }
  return true;
}

export function mapElements(value, body)
{
  if (!Array.isArray(value)) throw new TypeError('expected List in map');
  return value.map((item, index) =>
  {
    try
    {
      return body(item);
    }
    catch (error)
    {
      throw new Error(`List element ${index}: ${error.message}`, {
        cause: error,
      });
    }
  });
}

export function filterElements(value, predicate)
{
  if (!Array.isArray(value)) throw new TypeError('expected List in filter');
  return value.filter((item, index) =>
  {
    try
    {
      const accepted = predicate(item);
      if (typeof accepted !== 'boolean')
      {
        throw new TypeError('element predicate must return Bool');
      }
      return accepted;
    }
    catch (error)
    {
      throw new Error(`List element ${index}: ${error.message}`, {
        cause: error,
      });
    }
  });
}

function foldStep(step, total, item, index)
{
  try
  {
    return step(total, item);
  }
  catch (error)
  {
    throw new Error(`List element ${index}: ${error.message}`, {
      cause: error,
    });
  }
}

export function foldLeftElements(value, initial, step)
{
  if (!Array.isArray(value)) throw new TypeError('expected List in fold');
  return value.reduce(
    (total, item, index) => foldStep(step, total, item, index),
    initial,
  );
}

export function foldRightElements(value, initial, step)
{
  if (!Array.isArray(value)) throw new TypeError('expected List in fold');
  return value.reduceRight(
    (total, item, index) => foldStep(step, total, item, index),
    initial,
  );
}

export function matchList(value, branches)
{
  if (!Array.isArray(value)) throw new TypeError('expected List in match');
  for (let index = 0; index < value.length; index++)
  {
    if (!Object.hasOwn(value, index))
    {
      throw new TypeError('List cannot contain array holes');
    }
  }
  const tag = value.length === 0 ? 'List::Nil' : 'List::Cons';
  const branch = branches.find(([candidate]) => candidate === tag);
  if (!branch) throw new TypeError('missing match branch: ' + tag);
  return value.length === 0 ? branch[1]() : branch[1](value[0], value.slice(1));
}

export function matchValue(value, branches)
{
  if (Array.isArray(value)) return matchList(value, branches);
  if (!(value instanceof DataValue))
    throw new TypeError('expected data in match');
  const arity =
    value.tag === 'Maybe::Absent'
      ? 0
      : ['Maybe::Present', 'Either::Left', 'Either::Right'].includes(value.tag)
        ? 1
        : -1;
  if (value.fields.length !== arity)
  {
    throw new TypeError('invalid match constructor or arity');
  }
  const branch = branches.find(([tag]) => tag === value.tag);
  if (!branch) throw new TypeError('missing match branch: ' + value.tag);
  return branch[1](...value.fields);
}

// Decode the compiler's parenthesized two-argument runtime type key.
function eitherArguments(type)
{
  const args = [];
  let depth = 0;
  let start = 0;
  for (let index = 7; index < type.length; index++)
  {
    const char = type[index];
    if (char === '(')
    {
      if (depth === 0) start = index + 1;
      depth++;
    }
    else if (char === ')')
    {
      if (--depth < 0) throw new TypeError('invalid Either type key');
      if (depth === 0) args.push(type.slice(start, index));
    }
    else if (depth === 0 && char !== ' ')
    {
      throw new TypeError('invalid Either type key');
    }
  }
  if (depth !== 0 || args.length !== 2 || args.some(arg => !arg.trim()))
  {
    throw new TypeError('invalid Either type key');
  }
  return args;
}

// Workflow runtime. A workflow runs under a runtime: a clock, a seeded
// random source, a trace of what happened, and the state of stateful stages.
// The runtime travels in the symbols Map every generated function takes;
// without one, the default runtime applies (real time, unless the tests
// installed a virtual clock). Durations are bigint microseconds.

const WORKFLOW = '\0lawspec.workflow';
const MASK64 = (1n << 64n) - 1n;

export class RealClock
{
  virtual = false;
  now()
  {
    return BigInt(Math.round(performance.now() * 1000));
  }
  /** Waits without blocking, for asynchronous workflows. */
  sleepAsync(micros)
  {
    return new Promise(resolve => setTimeout(resolve, Number(micros) / 1000));
  }
  sleep(micros)
  {
    const until = performance.now() + Number(micros) / 1000;
    while (performance.now() < until)
    {
      /* synchronous workflows block */
    }
  }
}

/** Sleeping advances the clock and returns at once. */
export class VirtualClock
{
  virtual = true;
  time;
  constructor(start = 0n)
  {
    this.time = BigInt(start);
  }
  now()
  {
    return this.time;
  }
  sleep(micros)
  {
    this.time += BigInt(micros);
  }
  sleepAsync(micros)
  {
    this.sleep(micros);
    return Promise.resolve();
  }
}

/**
 * The same sequence on every target for the same seed.
 *
 * SplitMix64 is small, fast and specified exactly, so every runtime implements
 * the same generator and a seed names the same case everywhere. ref:splitmix
 * ref:DEC-portable-seeded-generation
 */
export class SplitMix64
{
  state;
  constructor(seed = 0n)
  {
    this.state = BigInt(seed) & MASK64;
  }
  next()
  {
    this.state = (this.state + 0x9e3779b97f4a7c15n) & MASK64;
    let z = this.state;
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & MASK64;
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & MASK64;
    return z ^ (z >> 31n);
  }
  /** Uniform in [0, bound); 0 when bound is 0. */
  below(bound)
  {
    return bound > 0n ? this.next() % bound : 0n;
  }
}

/**
 * gates: whether rate limits, breakers, bulkheads and caches apply. The
 * runtime generated tests install has them off: a workflow law calls the
 * workflow and its composition, which would see each other's state.
 */
export class WorkflowRuntime
{
  clock;
  random;
  trace;
  state;
  gates;
  frames;
  constructor(clock = new RealClock(), seed = 0n, gates = true)
  {
    this.clock = clock;
    this.random = new SplitMix64(seed);
    this.trace = [];
    this.state = new Map();
    this.gates = gates;
    // A frame per running workflow: the undos of its completed stages.
    this.frames = [];
  }
  /** A symbols Map that runs workflows under this runtime. */
  context(symbols = new Map())
  {
    symbols.set(WORKFLOW, this);
    return symbols;
  }
}

let defaultRuntime = null;
const CLOCK_KEY = 'lawspec.time::ability::Clock';
const CLOCK_VIEW = '\0lawspec.workflow.clock';

// How the runtime reads a Clock handler, registered by lawspec.time's
// registerClock (the generated tests of laws that install a Clock handler
// call it): now(handler) gives microseconds, sleep(handler, micros) waits,
// and realTime(handler) says whether the handler is the default real clock.
let clockReader = null;

export function registerClockAbility(now, sleep, realTime)
{
  clockReader = {now, sleep, realTime};
}

/** The handler read as a clock, or null (no handler, or no reader registered). */
function abilityClock(handler)
{
  return clockReader === null || handler === null || handler === undefined
    ? null
    : new AbilityClock(handler, clockReader);
}

/**
 * A workflow runtime's clock read through the Clock ability: the handler a
 * law installs (the virtual clock, or the default real one). Every handler
 * but the default real clock is virtual: waits pass at once, and timeouts
 * and hedges count only the time it reports.
 */
export class AbilityClock
{
  handler;
  virtual;
  #reader;
  constructor(handler, reader)
  {
    this.handler = handler;
    this.#reader = reader;
    this.virtual = !reader.realTime(handler);
  }
  now()
  {
    return BigInt(this.#reader.now(this.handler));
  }
  sleep(micros)
  {
    this.#reader.sleep(this.handler, BigInt(micros));
  }
  /** Waits without blocking on the real clock; at once on a virtual one. */
  sleepAsync(micros)
  {
    if (this.virtual)
    {
      this.sleep(micros);
      return Promise.resolve();
    }
    return new Promise(resolve => setTimeout(resolve, Number(micros) / 1000));
  }
}

/**
 * Make the default runtime virtual, as generated tests do. Timeouts and
 * hedges stay on: they count virtual time (see scoped, timed and hedged).
 */
export function useVirtualClock(seed = 0n)
{
  defaultRuntime = new WorkflowRuntime(new VirtualClock(), seed, false);
}

export function workflowRuntime(symbols)
{
  const runtime = symbols instanceof Map ? symbols.get(WORKFLOW) : undefined;
  if (runtime !== undefined) return runtime;
  if (defaultRuntime === null) defaultRuntime = new WorkflowRuntime();
  // Workflow time is the Clock ability's: where a law has installed a Clock
  // handler, the default runtime waits and times out on it. The view shares
  // the runtime's state and trace, and is the same object for the same
  // context and handler.
  const table = symbols instanceof Map ? symbols.get(HANDLERS) : undefined;
  const clock = abilityClock(
    table === undefined ? undefined : table.get(CLOCK_KEY),
  );
  if (clock === null) return defaultRuntime;
  let view = symbols.get(CLOCK_VIEW);
  if (
    view === undefined ||
    view[0] !== clock.handler ||
    view[1] !== defaultRuntime
  )
  {
    const under = Object.assign(
      Object.create(Object.getPrototypeOf(defaultRuntime)),
      defaultRuntime,
    );
    under.clock = clock;
    view = [clock.handler, defaultRuntime, under];
    symbols.set(CLOCK_VIEW, view);
  }
  return view[2];
}

function fibonacci(n)
{
  let a = 1n,
    b = 1n;
  for (let i = 1n; i < n; i++) [a, b] = [b, a + b];
  return a;
}

/**
 * The delay before attempt (2 or more), before jitter. A strategy is
 * ['immediate'], ['fixed', d], ['linear', d, step],
 * ['exponential', d, factor, cap or null], ['fibonacci', d] or
 * ['custom', decide], where decide(attempt, error, previous) returns a delay
 * or null to stop.
 */
export function retryDelay(strategy, attempt)
{
  const n = BigInt(attempt) - 1n;
  switch (strategy[0])
  {
    case 'immediate':
      return 0n;
    case 'fixed':
      return strategy[1];
    case 'linear':
      return strategy[1] + strategy[2] * (n - 1n);
    case 'exponential':
    {
      const delay = strategy[1] * strategy[2] ** (n - 1n);
      return strategy[3] === null || delay < strategy[3] ? delay : strategy[3];
    }
    case 'fibonacci':
      return strategy[1] * fibonacci(n);
    default:
      throw new Error('unknown retry strategy: ' + strategy[0]);
  }
}

/**
 * Full: [0, delay]; equal: delay/2 + [0, delay/2]; decorrelated:
 * [base, previous * 3], capped at delay.
 */
export function jittered(jitter, delay, previous, base, random)
{
  if (jitter === 'full') return random.below(delay + 1n);
  if (jitter === 'equal')
  {
    const half = delay / 2n;
    return half + random.below(delay - half + 1n);
  }
  if (jitter === 'decorrelated')
  {
    const high = previous * 3n > base ? previous * 3n : base;
    const value = base + random.below(high - base + 1n);
    return value < delay ? value : delay;
  }
  return delay;
}

const STAGE_FAILURE = 'lawspec.resilience::type::StageFailure::';
const GATE = 'lawspec.resilience::type::Gate::';
const FAILURES = {
  breaker: 'CircuitOpen',
  limit: 'RateLimited',
  bulkhead: 'Saturated',
};

export function stageFailure(kind)
{
  return new DataValue('Either::Left', [
    new DataValue(STAGE_FAILURE + kind, []),
  ]);
}

/**
 * A gate is a stateful policy: start(now) gives its state, admit(state, now)
 * a Step of the next state and a Gate (Admit, WaitFor or Reject), and
 * finish(state, now, succeeded) the state after the call. wait is null to
 * fail at once when not admitted, or the most it waits (-1n for no bound).
 * Returns null when admitted, or the failure to give instead.
 */
function passGate(runtime, policy, gate)
{
  const key = policy.key + '/' + gate.kind;
  let waited = 0n;
  for (;;)
  {
    const now = runtime.clock.now();
    const state = runtime.state.has(key)
      ? runtime.state.get(key)
      : gate.start(now);
    const step = gate.admit(state, now);
    runtime.state.set(key, step.fields[0]);
    const decision = step.fields[1];
    if (decision.tag === GATE + 'Admit') return null;
    if (decision.tag === GATE + 'Reject' || gate.wait === null)
      return FAILURES[gate.kind];
    const delay = decision.fields[0];
    if (gate.wait >= 0n && waited + delay > gate.wait)
      return FAILURES[gate.kind];
    runtime.trace.push(['wait', policy.stage, delay]);
    runtime.clock.sleep(delay);
    waited += delay;
  }
}

function finishGate(runtime, policy, gate, succeeded)
{
  if (gate.finish === null) return;
  const key = policy.key + '/' + gate.kind;
  runtime.state.set(
    key,
    gate.finish(runtime.state.get(key), runtime.clock.now(), succeeded),
  );
}

/**
 * Runs a stage's attempts under its policy; a Left is a failure. attempt()
 * returns the stage's Either; key is its input, for the cache.
 */
export function runStage(symbols, given, attempt, ...input)
{
  // The key is optional (a rest parameter keeps it so for TypeScript), and a
  // policy built by hand may leave out what it does not use.
  const key = input[0];
  const policy = {
    key: given.stage,
    gates: [],
    cache: null,
    wraps: false,
    timeout: null,
    compensate: null,
    hedge: null,
    ...given,
  };
  const runtime = workflowRuntime(symbols);
  const gates = runtime.gates ? policy.gates : [];
  let cached = null;
  if (policy.cache !== null && runtime.gates)
  {
    const cacheKey = policy.key + '/cache';
    if (!runtime.state.has(cacheKey)) runtime.state.set(cacheKey, []);
    cached = runtime.state.get(cacheKey);
    const now = runtime.clock.now();
    for (const [entry, value, expires] of cached)
    {
      if (now < expires && equalValues(entry, key))
      {
        runtime.trace.push(['cached', policy.stage, 0n]);
        return value;
      }
    }
  }
  for (let i = 0; i < gates.length; i++)
  {
    const failure = passGate(runtime, policy, gates[i]);
    if (failure !== null)
    {
      for (const passed of gates.slice(0, i))
        finishGate(runtime, policy, passed, false);
      return stageFailure(failure);
    }
  }
  const result = attempts(runtime, policy, attempt);
  const succeeded = !(
    result instanceof DataValue && result.tag === 'Either::Left'
  );
  for (const gate of gates) finishGate(runtime, policy, gate, succeeded);
  if (succeeded && policy.compensate !== null && runtime.frames.length > 0)
  {
    const value = result.fields[0];
    runtime.frames[runtime.frames.length - 1].push([
      policy.stage,
      () => policy.compensate(value),
    ]);
  }
  if (cached !== null && succeeded)
  {
    const kept = cached.filter(([entry]) => !equalValues(entry, key));
    cached.length = 0;
    cached.push(...kept, [key, result, runtime.clock.now() + policy.cache]);
  }
  return result;
}

/**
 * Runs a workflow whose stages compensate: when it fails, the undos of its
 * completed stages run, last first.
 */
export function runWorkflow(symbols, attempt)
{
  const runtime = workflowRuntime(symbols);
  const frame = [];
  runtime.frames.push(frame);
  let result;
  try
  {
    result = attempt();
  }
  finally
  {
    runtime.frames.pop();
  }
  if (result instanceof DataValue && result.tag === 'Either::Left')
  {
    for (const [stage, undo] of [...frame].reverse())
    {
      runtime.trace.push(['compensate', stage, 0n]);
      undo();
    }
  }
  return result;
}

function equalValues(a, b)
{
  if (a === b) return true;
  if (a instanceof DataValue && b instanceof DataValue)
  {
    return (
      a.tag === b.tag &&
      a.fields.length === b.fields.length &&
      a.fields.every((field, i) => equalValues(field, b.fields[i]))
    );
  }
  if (Array.isArray(a) && Array.isArray(b))
  {
    return (
      a.length === b.length && a.every((item, i) => equalValues(item, b[i]))
    );
  }
  return false;
}

function attempts(runtime, policy, attempt)
{
  const retry = policy.retry;
  let number = 1n,
    previous = 0n;
  for (;;)
  {
    runtime.trace.push(['start', policy.stage, number]);
    const result = scoped(runtime, policy, attempt);
    const failed = result instanceof DataValue && result.tag === 'Either::Left';
    runtime.trace.push(['finish', policy.stage, number, !failed]);
    if (!failed || retry === null) return result;
    if (retry.attempts > 0n && number >= retry.attempts) return result;
    let error = result.fields[0];
    if (policy.wraps)
    {
      // Only the step's own failures and timeouts are retried.
      if (error.tag === STAGE_FAILURE + 'StepFailed') error = error.fields[0];
      else if (error.tag !== STAGE_FAILURE + 'TimedOut') return result;
    }
    if (retry.when !== null && !retry.when(error)) return result;
    number += 1n;
    let delay;
    if (retry.strategy[0] === 'custom')
    {
      delay = retry.strategy[1](number, error, previous);
      if (delay === null) return result;
    }
    else
    {
      const base =
        retry.strategy[0] === 'immediate' ? 0n : retryDelay(retry.strategy, 2n);
      delay = jittered(
        retry.jitter,
        retryDelay(retry.strategy, number),
        previous,
        base,
        runtime.random,
      );
    }
    runtime.trace.push(['sleep', policy.stage, delay]);
    runtime.clock.sleep(delay);
    previous = delay;
  }
}

/**
 * A synchronous attempt under its stage's timeout. On a virtual clock it
 * fails with TimedOut when more virtual time than the timeout passed while it
 * ran; a synchronous step cannot be interrupted, so on a real clock it runs
 * as it is. A hedge needs asynchronous steps (see hedged).
 */
function scoped(runtime, policy, attempt)
{
  const timeout = policy.timeout !== null && policy.timeout > 0n;
  if (!timeout || !runtime.clock.virtual) return attempt();
  const began = runtime.clock.now();
  const result = attempt();
  if (runtime.clock.now() - began > policy.timeout)
    return stageFailure('TimedOut');
  return result;
}

/** A RetryDecision's delay in microseconds, or null to stop. */
export function retryDecision(decision)
{
  if (decision.tag !== 'lawspec.time::type::RetryDecision::RetryAfter')
    return null;
  return decision.fields[0].fields[0];
}

// Asynchronous workflows: the same, with stages that await their steps. A
// stage's timeout and hedge are the Timeout and Hedge transformers of the
// Async ability, measured on the runtime's Clock. On a real clock a timeout
// races each attempt against a timer; on a virtual clock (generated tests,
// or a law using virtual clock) an attempt takes the virtual time that
// passes while it runs, so both are deterministic.

async function sleepFor(clock, delay)
{
  await clock.sleepAsync(delay);
}

const TIMED_OUT = Symbol('timed out');

async function timed(runtime, policy, attempt, control)
{
  if (policy.timeout === null || policy.timeout <= 0n) return attempt();
  if (runtime.clock.virtual)
  {
    const began = runtime.clock.now();
    const result = await attempt();
    if (runtime.clock.now() - began > policy.timeout)
      return stageFailure('TimedOut');
    return result;
  }
  if (!runtime.gates) return attempt();
  let timer;
  const expiry = new Promise(resolve =>
  {
    timer = setTimeout(() => resolve(TIMED_OUT), Number(policy.timeout) / 1000);
  });
  try
  {
    const result = await Promise.race([attempt(), expiry]);
    if (result !== TIMED_OUT) return result;
    control.stopped = true;
    return stageFailure('TimedOut');
  }
  finally
  {
    clearTimeout(timer);
  }
}

/**
 * A stage's hedge, [delay, most]: when an attempt has not succeeded after
 * delay, another starts beside it, up to most in all. The first success
 * wins; when every attempt fails, the last failure. On a virtual clock the
 * attempts run one after another (virtualHedge). On a real clock, off where
 * gates are.
 */
function hedged(runtime, policy, attempt, control)
{
  if (policy.hedge === null) return attempt();
  if (runtime.clock.virtual) return virtualHedge(runtime, policy, attempt);
  if (!runtime.gates) return attempt();
  const [delay, most] = policy.hedge;
  return new Promise((resolve, reject) =>
  {
    let started = 0n,
      pending = 0,
      timer;
    let finished = false;
    const finish = (settle, value) =>
    {
      finished = true;
      clearTimeout(timer);
      settle(value);
    };
    const launch = () =>
    {
      if (finished || control.stopped) return;
      started += 1n;
      pending += 1;
      if (started > 1n) runtime.trace.push(['hedge', policy.stage, started]);
      clearTimeout(timer);
      if (started < most) timer = setTimeout(launch, Number(delay) / 1000);
      Promise.resolve()
        .then(attempt)
        .then(
          result =>
          {
            pending -= 1;
            if (finished) return;
            if (!(result instanceof DataValue && result.tag === 'Either::Left'))
              finish(resolve, result);
            else if (pending === 0 && started >= most) finish(resolve, result);
            else if (pending === 0) launch();
          },
          error =>
          {
            if (!finished) finish(reject, error);
          },
        );
    };
    launch();
  });
}

/**
 * A hedge on a virtual clock: attempts run one after another, and the next
 * starts when one fails, so the first success wins as it would in real time
 * when no attempt outlives the delay.
 */
async function virtualHedge(runtime, policy, attempt)
{
  const most = BigInt(policy.hedge[1]);
  let started = 1n;
  let result = await attempt();
  while (
    result instanceof DataValue &&
    result.tag === 'Either::Left' &&
    started < most
  )
  {
    started += 1n;
    runtime.trace.push(['hedge', policy.stage, started]);
    result = await attempt();
  }
  return result;
}

async function attemptsAsync(runtime, policy, attempt)
{
  const retry = policy.retry;
  let number = 1n,
    previous = 0n;
  for (;;)
  {
    runtime.trace.push(['start', policy.stage, number]);
    const control = {stopped: false};
    const result = await timed(
      runtime,
      policy,
      () => hedged(runtime, policy, attempt, control),
      control,
    );
    const failed = result instanceof DataValue && result.tag === 'Either::Left';
    runtime.trace.push(['finish', policy.stage, number, !failed]);
    if (!failed || retry === null) return result;
    if (retry.attempts > 0n && number >= retry.attempts) return result;
    let error = result.fields[0];
    if (policy.wraps)
    {
      if (error.tag === STAGE_FAILURE + 'StepFailed') error = error.fields[0];
      else if (error.tag !== STAGE_FAILURE + 'TimedOut') return result;
    }
    if (retry.when !== null && !retry.when(error)) return result;
    number += 1n;
    let delay;
    if (retry.strategy[0] === 'custom')
    {
      delay = retry.strategy[1](number, error, previous);
      if (delay === null) return result;
    }
    else
    {
      const base =
        retry.strategy[0] === 'immediate' ? 0n : retryDelay(retry.strategy, 2n);
      delay = jittered(
        retry.jitter,
        retryDelay(retry.strategy, number),
        previous,
        base,
        runtime.random,
      );
    }
    runtime.trace.push(['sleep', policy.stage, delay]);
    await sleepFor(runtime.clock, delay);
    previous = delay;
  }
}

/** runStage for an asynchronous stage: attempt() returns a promise. */
export async function runStageAsync(symbols, given, attempt, ...input)
{
  const key = input[0];
  const policy = {
    key: given.stage,
    gates: [],
    cache: null,
    wraps: false,
    timeout: null,
    compensate: null,
    hedge: null,
    ...given,
  };
  const runtime = workflowRuntime(symbols);
  const gates = runtime.gates ? policy.gates : [];
  let cached = null;
  if (policy.cache !== null && runtime.gates)
  {
    const cacheKey = policy.key + '/cache';
    if (!runtime.state.has(cacheKey)) runtime.state.set(cacheKey, []);
    cached = runtime.state.get(cacheKey);
    const now = runtime.clock.now();
    for (const [entry, value, expires] of cached)
    {
      if (now < expires && equalValues(entry, key))
      {
        runtime.trace.push(['cached', policy.stage, 0n]);
        return value;
      }
    }
  }
  for (let i = 0; i < gates.length; i++)
  {
    const failure = passGate(runtime, policy, gates[i]);
    if (failure !== null)
    {
      for (const passed of gates.slice(0, i))
        finishGate(runtime, policy, passed, false);
      return stageFailure(failure);
    }
  }
  const result = await attemptsAsync(runtime, policy, attempt);
  const succeeded = !(
    result instanceof DataValue && result.tag === 'Either::Left'
  );
  for (const gate of gates) finishGate(runtime, policy, gate, succeeded);
  if (succeeded && policy.compensate !== null && runtime.frames.length > 0)
  {
    const value = result.fields[0];
    runtime.frames[runtime.frames.length - 1].push([
      policy.stage,
      () => policy.compensate(value),
    ]);
  }
  if (cached !== null && succeeded)
  {
    const kept = cached.filter(([entry]) => !equalValues(entry, key));
    cached.length = 0;
    cached.push(...kept, [key, result, runtime.clock.now() + policy.cache]);
  }
  return result;
}

/**
 * The Async ability's default handler: the event loop. LawSpec code performs
 * pause; workflows reach the rest natively: spawn starts a function as a
 * task (a promise), wait gives a task's result, and all runs functions side
 * by side and gives their results in order. An `async` adapter is an adapter
 * that uses Async, so its promise is awaited as wait does.
 */
export class NativeAsync
{
  /** A handler's operations run synchronously, so a pause returns at once. */
  pause()
  {}
  spawn(fn)
  {
    try
    {
      return Promise.resolve(fn());
    }
    catch (error)
    {
      return Promise.reject(error);
    }
  }
  wait(task)
  {
    return Promise.resolve(task);
  }
  /**
   * Every function's result, in order; all settle before the first error
   * (in order) is thrown.
   */
  async all(fns)
  {
    const outcomes = await Promise.allSettled(fns.map(fn => this.spawn(fn)));
    const failed = outcomes.find(outcome => outcome.status === 'rejected');
    if (failed) throw failed.reason;
    return outcomes.map(outcome => outcome.value);
  }
}

export const ASYNC = new NativeAsync();

/**
 * An all group's step results, in declaration order. The steps run side by
 * side as tasks of the Async ability's default handler; every step settles
 * before a step's error (the first, in declaration order) is thrown.
 */
export function concurrently(steps)
{
  return ASYNC.all(steps);
}

/** runWorkflow for an asynchronous workflow; undos may be asynchronous. */
export async function runWorkflowAsync(symbols, attempt)
{
  const runtime = workflowRuntime(symbols);
  const frame = [];
  runtime.frames.push(frame);
  let result;
  try
  {
    result = await attempt();
  }
  finally
  {
    runtime.frames.splice(runtime.frames.indexOf(frame), 1);
  }
  if (result instanceof DataValue && result.tag === 'Either::Left')
  {
    for (const [stage, undo] of [...frame].reverse())
    {
      runtime.trace.push(['compensate', stage, 0n]);
      await undo();
    }
  }
  return result;
}

// Portable generation for stateful models. A type descriptor is an
// s-expression: (int T lo hi) with _ for no bound, (bool), (text), (unit),
// (list D), (maybe D), (either L R), (data NAME (ctor TAG D...) ...) and
// (ref NAME) for a data type declared in the model's table. Every target
// generates, shrinks and renders the same values for the same seed.

/** Parses s-expressions: lists, integers (bigint), strings, symbols and _ (null). */
export function readDescriptor(text)
{
  let position = 0;
  const skip = () =>
  {
    while (position < text.length && ' \t\r\n'.includes(text[position]))
      position++;
  };
  const item = () =>
  {
    skip();
    const c = text[position];
    if (c === '(')
    {
      position++;
      const items = [];
      skip();
      while (text[position] !== ')')
      {
        items.push(item());
        skip();
      }
      position++;
      return items;
    }
    if (c === '"')
    {
      position++;
      let out = '';
      while (text[position] !== '"')
      {
        if (text[position] === '\\') position++;
        out += text[position];
        position++;
      }
      position++;
      return out;
    }
    const start = position;
    while (position < text.length && !' \t\r\n()'.includes(text[position]))
      position++;
    const atom = text.slice(start, position);
    if (atom === '_') return null;
    if (/^-*[0-9]+$/.test(atom)) return BigInt(atom);
    return atom;
  };
  const items = [];
  skip();
  while (position < text.length)
  {
    items.push(item());
    skip();
  }
  return items;
}

const UNBOUNDED = 1000000n;
const bigMin = (a, b) => (a < b ? a : b);
const bigMax = (a, b) => (a > b ? a : b);
const isRef = (fd, name) =>
  Array.isArray(fd) && fd.length === 2 && fd[0] === 'ref' && fd[1] === name;

function mentionsData(d)
{
  return (
    Array.isArray(d) &&
    (d[0] === 'ref' || d[0] === 'data' || d.slice(1).some(mentionsData))
  );
}

/**
 * Generation, shrinking and rendering over a table of data types.
 *
 * Shrinking stays inside the declared domain, so a reported counterexample is
 * always a value the law quantifies over. ref:DEC-shrink-within-domain
 * ref:DEC-structural-size-budget
 */
export class Values
{
  table;
  constructor(table)
  {
    this.table = table;
  }
  resolve(d)
  {
    return d[0] === 'ref' ? this.table.get(d[1]) : d;
  }
  /**
   * An integer's range: a missing bound is 1,000,000 from zero, or
   * 2,000,000 from the other bound when that is beyond it.
   */
  bounds(d)
  {
    const lo = d[2],
      hi = d[3];
    if (lo === null && hi === null) return [-UNBOUNDED, UNBOUNDED];
    if (lo === null) return [bigMin(-UNBOUNDED, hi - 2n * UNBOUNDED), hi];
    if (hi === null) return [lo, bigMax(UNBOUNDED, lo + 2n * UNBOUNDED)];
    return [lo, hi];
  }
  /** The constructors whose fields mention no data type. */
  base(d)
  {
    const found = d.slice(2).filter(c => !c.slice(2).some(mentionsData));
    return found.length ? found : d.slice(2);
  }
  /**
   * One of a oneof descriptor's choices: an integer, or a text's code points
   * (codes c ...).
   */
  choice(base, option)
  {
    if (!Array.isArray(option)) return BigInt(option);
    return String.fromCodePoint(...option.slice(1).map(Number));
  }
  /**
   * Every value of a descriptor, in a fixed order, when there are at most
   * limit of them; null when there are more, or infinitely many. Integers
   * ascend, false comes before true, and constructors come in their declared
   * order with their fields' values varying last field fastest.
   */
  finite(d, limit, open = new Set())
  {
    if (d[0] === 'ref')
    {
      const name = d[1];
      if (open.has(name)) return null;
      open.add(name);
      const out = this.finite(this.table.get(name), limit, open);
      open.delete(name);
      return out;
    }
    let out = [];
    switch (d[0])
    {
      case 'int':
      {
        const lo = d[2],
          hi = d[3];
        if (lo === null || hi === null || hi - lo >= BigInt(limit)) return null;
        for (let n = lo; n <= hi; n++) out.push(n);
        break;
      }
      case 'bool':
        out = [false, true];
        break;
      case 'unit':
        out = [UNIT];
        break;
      case 'oneof':
        out = d.slice(2).map(option => this.choice(d[1], option));
        break;
      case 'maybe':
      {
        const inner = this.finite(d[1], limit, open);
        if (inner === null) return null;
        out = [
          new DataValue('Maybe::Absent', []),
          ...inner.map(v => new DataValue('Maybe::Present', [v])),
        ];
        break;
      }
      case 'either':
      {
        const left = this.finite(d[1], limit, open);
        const right = this.finite(d[2], limit, open);
        if (left === null || right === null) return null;
        out = [
          ...left.map(v => new DataValue('Either::Left', [v])),
          ...right.map(v => new DataValue('Either::Right', [v])),
        ];
        break;
      }
      case 'data':
        for (const ctor of d.slice(2))
        {
          const fields = [];
          for (const field of ctor.slice(2))
          {
            const values = this.finite(field, limit, open);
            if (values === null) return null;
            fields.push(values);
          }
          const tuples = product(fields, limit);
          if (tuples === null) return null;
          for (const t of tuples) out.push(new DataValue(String(ctor[1]), t));
        }
        break;
      default:
        return null;
    }
    return out.length > limit ? null : out;
  }
  generate(d, random, size)
  {
    d = this.resolve(d);
    const n = BigInt(size);
    switch (d[0])
    {
      case 'int':
      {
        const [lo, hi] = this.bounds(d);
        if (random.below(10n) < 2n)
        {
          const specials = [
            lo,
            hi,
            bigMin(bigMax(0n, lo), hi),
            bigMin(bigMax(1n, lo), hi),
          ];
          return specials[Number(random.below(4n))];
        }
        return lo + random.below(hi - lo + 1n);
      }
      case 'bool':
        return random.below(2n) === 1n;
      case 'text':
      {
        let out = '';
        for (let i = random.below(n + 1n); i > 0n; i--)
          out += String.fromCharCode(32 + Number(random.below(95n)));
        return out;
      }
      case 'unit':
        return UNIT;
      case 'list':
      {
        const out = [];
        for (let i = random.below(n + 1n); i > 0n; i--)
          out.push(this.generate(d[1], random, n));
        return out;
      }
      case 'maybe':
        if (random.below(4n) === 0n) return new DataValue('Maybe::Absent', []);
        return new DataValue('Maybe::Present', [
          this.generate(d[1], random, n),
        ]);
      case 'either':
        if (random.below(2n) === 0n)
          return new DataValue('Either::Left', [
            this.generate(d[1], random, n),
          ]);
        return new DataValue('Either::Right', [this.generate(d[2], random, n)]);
      case 'oneof':
      {
        const options = d.slice(2);
        return this.choice(
          d[1],
          options[Number(random.below(BigInt(options.length)))],
        );
      }
      case 'data':
      {
        const choices = n <= 0n ? this.base(d) : d.slice(2);
        const ctor = choices[Number(random.below(BigInt(choices.length)))];
        const smaller = bigMax(n - 1n, 0n);
        return new DataValue(
          String(ctor[1]),
          ctor.slice(2).map(f => this.generate(f, random, smaller)),
        );
      }
    }
    throw new TypeError('unknown descriptor ' + render(d));
  }
  minimal(d)
  {
    d = this.resolve(d);
    switch (d[0])
    {
      case 'int':
      {
        const [lo, hi] = this.bounds(d);
        return bigMin(bigMax(0n, lo), hi);
      }
      case 'bool':
        return false;
      case 'text':
        return '';
      case 'unit':
        return UNIT;
      case 'list':
        return [];
      case 'maybe':
        return new DataValue('Maybe::Absent', []);
      case 'either':
        return new DataValue('Either::Left', [this.minimal(d[1])]);
      case 'oneof':
        return this.choice(d[1], d[2]);
    }
    const ctor = this.base(d)[0];
    return new DataValue(
      String(ctor[1]),
      ctor.slice(2).map(f => this.minimal(f)),
    );
  }
  /** Smaller candidates for v, most aggressive first. */
  shrink(d, v)
  {
    d = this.resolve(d);
    let out = [];
    // Removals and halvings of a sequence, as arrays of its elements.
    const smaller = items => [
      [],
      items.slice(0, Math.floor(items.length / 2)),
      ...items.map((_, i) => [...items.slice(0, i), ...items.slice(i + 1)]),
    ];
    switch (d[0])
    {
      case 'int':
      {
        const target = this.minimal(d);
        // bigint division truncates toward zero.
        if (v !== target)
          out = [target, v - (v - target) / 2n, v - (v > target ? 1n : -1n)];
        break;
      }
      case 'bool':
        out = v ? [false] : [];
        break;
      case 'oneof':
        // The choices before this one, first first.
        for (const option of d.slice(2))
        {
          const c = this.choice(d[1], option);
          if (render(c) === render(v)) break;
          out.push(c);
        }
        break;
      case 'text':
        if (v) out = smaller([...v]).map(cs => cs.join(''));
        break;
      case 'list':
        if (v.length)
        {
          out = smaller(v);
          v.forEach((item, i) =>
          {
            for (const c of this.shrink(d[1], item))
              out.push([...v.slice(0, i), c, ...v.slice(i + 1)]);
          });
        }
        break;
      case 'maybe':
        if (v.tag === 'Maybe::Present')
          out = [
            new DataValue('Maybe::Absent', []),
            ...this.shrink(d[1], v.fields[0]).map(
              c => new DataValue('Maybe::Present', [c]),
            ),
          ];
        break;
      case 'either':
      {
        const inner = v.tag === 'Either::Left' ? d[1] : d[2];
        out = this.shrink(inner, v.fields[0]).map(
          c => new DataValue(v.tag, [c]),
        );
        break;
      }
      case 'data':
      {
        const fields = d
          .slice(2)
          .find(c => String(c[1]) === v.tag)
          .slice(2);
        out = [this.minimal(d)];
        // A field of the same type is a smaller value of it.
        v.fields.forEach((f, i) =>
        {
          if (i < fields.length && isRef(fields[i], d[1])) out.push(f);
        });
        v.fields.forEach((field, i) =>
        {
          if (i >= fields.length) return;
          for (const c of this.shrink(fields[i], field))
            out.push(
              new DataValue(v.tag, [
                ...v.fields.slice(0, i),
                c,
                ...v.fields.slice(i + 1),
              ]),
            );
        });
        break;
      }
    }
    const seen = new Set([render(v)]);
    return out.filter(c =>
    {
      const text = render(c);
      if (seen.has(text)) return false;
      seen.add(text);
      return true;
    });
  }
}

/**
 * Every tuple of one value from each domain, the last varying fastest; null
 * past limit.
 */
function product(domains, limit)
{
  let out = [[]];
  for (const domain of domains)
  {
    const next = [];
    for (const prefix of out)
    {
      for (const v of domain) next.push([...prefix, v]);
      if (next.length > limit) return null;
    }
    out = next;
  }
  return out;
}

/** A value's canonical text, the same on every target. */
export function render(v)
{
  if (isHandle(v)) return handleTable(v).get(v);
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  if (typeof v === 'bigint' || typeof v === 'number') return String(v);
  if (typeof v === 'string')
    return '"' + v.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
  if (v === UNIT) return '()';
  if (Array.isArray(v)) return '[' + v.map(render).join(', ') + ']';
  if (v instanceof DataValue)
  {
    const name = v.tag.split('::').pop();
    return v.fields.length
      ? name + '(' + v.fields.map(render).join(', ') + ')'
      : name;
  }
  return String(v);
}

/**
 * A value as a failure message shows it. A text is a quoted literal in which a
 * character that would not be seen is an escape: a quote or backslash, a
 * control, a lone surrogate (\uD800), a format character or a separator other
 * than the space.
 */
export function shown(v)
{
  if (v === CONCEALED) return '***';
  if (typeof v === 'string')
  {
    let out = '"';
    for (const character of v)
    {
      const point = character.codePointAt(0);
      if (character === '"' || character === '\\') out += '\\' + character;
      else if (character === '\n') out += '\\n';
      else if (character === '\t') out += '\\t';
      else if (character === '\r') out += '\\r';
      else if (character === ' ' || !/[\p{C}\p{Z}]/u.test(character))
        out += character;
      else if (point <= 0xffff)
        out += '\\u' + point.toString(16).toUpperCase().padStart(4, '0');
      else out += '\\u{' + point.toString(16).toUpperCase() + '}';
    }
    return out + '"';
  }
  if (Array.isArray(v)) return '[' + v.map(shown).join(', ') + ']';
  if (v instanceof DataValue && !isHandle(v))
  {
    const name = v.tag.split('::').pop();
    return v.fields.length
      ? name +
          '(' +
          v.fields
            .map((field, i) =>
              String(concealedField(v.tag, i, field) ?? shown(field)),
            )
            .join(', ') +
          ')'
      : name;
  }
  return render(v);
}

/**
 * A law's failure with the inputs of the failing case by name, so a boundary
 * or generated case shows what it was given and not only its index. A failure
 * that already carries them is kept.
 */
export function withInputs(failure, names, values)
{
  const message = String(failure?.message ?? failure);
  if (names.length === 0 || message.includes(' | inputs: ')) return failure;
  const inputs = names
    .map((name, i) => `${name} = ${shown(values[i])}`)
    .join(', ');
  const described = new Error(`${message} | inputs: ${inputs}`, {
    cause: failure?.cause ?? failure,
  });
  if (failure?.stack)
    described.stack = failure.stack.replace(message, described.message);
  return described;
}

// Portable regular expressions (see LawSpec.Regex): the subset of RE2 and
// ECMAScript that means the same in both, matched against a whole text, code
// point by code point. The compiler has checked every pattern; a pattern
// that is not portable throws here too.
const REGEX_DIGITS = [[48, 57]];
const REGEX_WORD = [
  [48, 57],
  [65, 90],
  [95, 95],
  [97, 122],
];
const REGEX_SPACE = [
  [9, 13],
  [32, 32],
];
const regexCache = new Map();

function regexParse(pattern)
{
  const cs = [...pattern].map(c => c.codePointAt(0));
  const n = cs.length;
  let pos = 0;
  const peek = () => (pos < n ? cs[pos] : undefined);
  const fail = message =>
  {
    throw new Error(
      `regex ${JSON.stringify(pattern)} is not portable: ${message}`,
    );
  };
  const code = c => c.codePointAt(0);
  const escape = () =>
  {
    pos += 1;
    const c = peek();
    if (c === undefined) fail('the regex ends with a lone \\');
    pos += 1;
    const ch = String.fromCodePoint(c);
    const classes = {
      d: [false, REGEX_DIGITS],
      D: [true, REGEX_DIGITS],
      w: [false, REGEX_WORD],
      W: [true, REGEX_WORD],
      s: [false, REGEX_SPACE],
      S: [true, REGEX_SPACE],
    };
    if (ch in classes) return classes[ch];
    const controls = {n: 10, t: 9, r: 13, f: 12, v: 11};
    if (ch in controls) return [false, [[controls[ch], controls[ch]]]];
    if ('\\.^$|?*+()[]{}-/'.includes(ch)) return [false, [[c, c]]];
    return fail(`\\${ch} is not a portable escape`);
  };
  const literal = () =>
  {
    const c = peek();
    if (c === code('[')) fail('write \\[ for the character inside a class');
    pos += 1;
    return [false, [[c, c]]];
  };
  const single = item =>
    !item[0] && item[1].length === 1 && item[1][0][0] === item[1][0][1];
  const charClass = () =>
  {
    pos += 1;
    const negated = peek() === code('^');
    if (negated) pos += 1;
    const items = [];
    let first = true;
    for (;;)
    {
      const c = peek();
      if (c === undefined) fail('a [ is never closed');
      if (c === code(']'))
      {
        if (first) fail('an empty class is not portable');
        pos += 1;
        return ['set', negated, items];
      }
      first = false;
      const item = c === code('\\') ? escape() : literal();
      if (
        single(item) &&
        peek() === code('-') &&
        pos + 1 < n &&
        cs[pos + 1] !== code(']')
      )
      {
        pos += 1;
        const high = peek() === code('\\') ? escape() : literal();
        if (!single(high)) fail('a range ends with one character');
        if (high[1][0][0] < item[1][0][0])
          fail('a range must run from low to high');
        items.push([false, [[item[1][0][0], high[1][0][0]]]]);
      }
      else items.push(item);
    }
  };
  const digits = () =>
  {
    const start = pos;
    while (peek() !== undefined && peek() >= 48 && peek() <= 57) pos += 1;
    return cs
      .slice(start, pos)
      .map(c => String.fromCodePoint(c))
      .join('');
  };
  let alternatives;
  const atom = () =>
  {
    const c = peek();
    if (c === code('('))
    {
      pos += 1;
      if (peek() === code('?'))
      {
        if (pos + 1 < n && cs[pos + 1] === code(':')) pos += 2;
        else fail('only (?: ...) groups are portable');
      }
      const node = alternatives();
      if (peek() !== code(')')) fail('a ( is never closed');
      pos += 1;
      return node;
    }
    if (c === code('[')) return charClass();
    if (c === code('.'))
    {
      pos += 1;
      return ['set', true, [[false, [[10, 10]]]]];
    }
    if (c === code('\\')) return ['set', false, [escape()]];
    if ('*+?{^$]}'.includes(String.fromCodePoint(c)))
      fail(`unexpected ${String.fromCodePoint(c)}`);
    pos += 1;
    return ['set', false, [[false, [[c, c]]]]];
  };
  const quantifier = c =>
    c !== undefined && '*+?{'.includes(String.fromCodePoint(c));
  const quantified = node =>
  {
    const c = peek();
    if (!quantifier(c)) return node;
    pos += 1;
    if (c === code('*')) node = ['repeat', node, 0, null];
    else if (c === code('+')) node = ['repeat', node, 1, null];
    else if (c === code('?')) node = ['repeat', node, 0, 1];
    else
    {
      const lowText = digits();
      let highText = null;
      if (peek() === code('}')) highText = lowText;
      else if (peek() === code(','))
      {
        pos += 1;
        highText = digits() || null;
        if (peek() !== code('}')) fail('a repetition is {n}, {n,} or {n,m}');
      }
      else fail('a repetition is {n}, {n,} or {n,m}');
      pos += 1;
      if (!lowText) fail('a repetition is {n}, {n,} or {n,m}');
      const low = Number(lowText);
      const high = highText === null ? null : Number(highText);
      if (low > 1000 || (high !== null && (high > 1000 || high < low)))
        fail('a repetition count is at most 1000, and n must not exceed m');
      node = ['repeat', node, low, high];
    }
    if (quantifier(peek())) fail('a repetition cannot itself be repeated');
    return node;
  };
  const sequence = () =>
  {
    const items = [];
    while (peek() !== undefined && peek() !== code('|') && peek() !== code(')'))
      items.push(quantified(atom()));
    return ['seq', items];
  };
  alternatives = () =>
  {
    const branches = [sequence()];
    while (peek() === code('|'))
    {
      pos += 1;
      branches.push(sequence());
    }
    return branches.length === 1 ? branches[0] : ['alt', branches];
  };
  const node = alternatives();
  if (pos !== n) fail('a ) has no ( before it');
  return node;
}

function regexReach(node, text, positions)
{
  const kind = node[0];
  if (kind === 'set')
  {
    const [, negated, items] = node;
    const result = new Set();
    for (const p of positions)
    {
      if (p < text.length)
      {
        const c = text[p];
        const inside = items.some(
          ([itemNegated, ranges]) =>
            itemNegated !== ranges.some(([lo, hi]) => lo <= c && c <= hi),
        );
        if (inside !== negated) result.add(p + 1);
      }
    }
    return result;
  }
  if (kind === 'seq')
  {
    for (const item of node[1]) positions = regexReach(item, text, positions);
    return positions;
  }
  if (kind === 'alt')
  {
    const result = new Set();
    for (const branch of node[1])
      for (const p of regexReach(branch, text, positions)) result.add(p);
    return result;
  }
  const [, body, low, high] = node;
  for (let i = 0; i < low; i++) positions = regexReach(body, text, positions);
  const seen = new Set(positions);
  let frontier = new Set(positions);
  let limit = high === null ? null : high - low;
  while (frontier.size && limit !== 0)
  {
    frontier = new Set(
      [...regexReach(body, text, frontier)].filter(p => !seen.has(p)),
    );
    for (const p of frontier) seen.add(p);
    if (limit !== null) limit -= 1;
  }
  return seen;
}

/** Whether the portable regex matches the whole text. */
export function regexMatches(pattern, text)
{
  let node = regexCache.get(pattern);
  if (node === undefined)
  {
    node = regexParse(pattern);
    regexCache.set(pattern, node);
  }
  const points = [...text].map(c => c.codePointAt(0));
  return regexReach(node, points, new Set([0])).has(points.length);
}

const nodeModule = name => globalThis.process.getBuiltinModule(name);

// Recorded values: a law compares a value's portable rendering with the
// text stored under recorded/<unit>/<name> in the project. LAWSPEC_RECORDED
// names the folder; otherwise it is recorded/ in the nearest folder, from
// the working one up, that holds lawspec.edn or recorded/. With
// LAWSPEC_UPDATE_RECORDED=1 (lawspec test --update-recorded) a law records
// the value instead.
export function recordedRoot()
{
  const fs = nodeModule('node:fs');
  const path = nodeModule('node:path');
  const given = globalThis.process.env.LAWSPEC_RECORDED;
  if (given) return given;
  let folder = path.resolve(globalThis.process.cwd());
  for (;;)
  {
    if (
      fs.existsSync(path.join(folder, 'lawspec.edn')) ||
      fs.existsSync(path.join(folder, 'recorded'))
    )
      return path.join(folder, 'recorded');
    const parent = path.dirname(folder);
    if (parent === folder)
      return path.join(path.resolve(globalThis.process.cwd()), 'recorded');
    folder = parent;
  }
}

export function recorded(key, value, renderValue = render)
{
  const fs = nodeModule('node:fs');
  const path = nodeModule('node:path');
  const text = renderValue(value);
  const file = path.join(recordedRoot(), ...key.split('/'));
  if (globalThis.process.env.LAWSPEC_UPDATE_RECORDED === '1')
  {
    fs.mkdirSync(path.dirname(file), {recursive: true});
    fs.writeFileSync(file, text + '\n', 'utf8');
    return true;
  }
  if (!fs.existsSync(file))
    throw new Error(
      `no recording recorded/${key}; run lawspec test --update-recorded to record ${text}`,
    );
  let stored = fs.readFileSync(file, 'utf8');
  if (stored.endsWith('\n')) stored = stored.slice(0, -1);
  if (stored !== text)
    throw new Error(
      `recorded/${key} differs: expected ${stored}, actual ${text} (lawspec test --update-recorded records the new value)`,
    );
  return true;
}

/** Typed rendering for recorded values. A schema supplies instantiated field
 * types for data; no adapter, predicate or native codec is called again.
 * ref:REQ-law-primitives ref:DEC-portable-exact-arithmetic */
export function recordedText(value, type, fieldTypes = null)
{
  const identities = new Map();
  const quote = text =>
    '"' + text.replaceAll('\\', '\\\\').replaceAll('"', '\\"') + '"';
  const identity = (kind, v) =>
  {
    if (!identities.has(kind)) identities.set(kind, new Map());
    const known = identities.get(kind);
    if (!known.has(v)) known.set(v, known.size + 1);
    return known.get(v);
  };
  const reference = t =>
  {
    if (typeof t !== 'string') return t;
    const match = /^(List|Maybe|Nullable|Optional)\s+(.+)$/.exec(t);
    if (match) return {name: match[1], args: [reference(unwrap(match[2]))]};
    if (t.startsWith('Either '))
      return {name: 'Either', args: eitherArguments(t).map(reference)};
    return {name: t, args: []};
  };
  const unwrap = t =>
    t.startsWith('(') && t.endsWith(')') ? t.slice(1, -1) : t;
  const float = (v, width) =>
  {
    const name = `float${width}`;
    if (Number.isNaN(v)) return `${name}NaN`;
    const buffer = new ArrayBuffer(width / 8),
      view = new DataView(buffer);
    if (width === 32) view.setFloat32(0, v);
    else view.setFloat64(0, v);
    const hex = Array.from(new Uint8Array(buffer), byte =>
      byte.toString(16).padStart(2, '0'),
    ).join('');
    return `${name}Bits("${hex}")`;
  };
  const units = (name, values) => `${name}([${[...values].join(', ')}])`;
  const visit = (v, inputType) =>
  {
    const t = reference(inputType),
      name = t.name;
    if (name === 'List')
      return '[' + v.map(x => visit(x, t.args[0])).join(', ') + ']';
    if (name === 'Nullable' || name === 'Optional')
      return v.present
        ? `${name.toLowerCase()}(${visit(v.value, t.args[0])})`
        : name === 'Nullable'
          ? 'null'
          : 'undefined';
    if (v instanceof DataValue)
    {
      let types;
      if (name === 'Maybe') types = v.fields.length ? [t.args[0]] : [];
      else if (name === 'Either')
        types = [t.args[v.tag === 'Either::Left' ? 0 : 1]];
      else
      {
        if (fieldTypes === null)
          throw new TypeError('recording data requires its schema');
        types = fieldTypes(t, v);
      }
      const parts = v.fields.map((item, i) => visit(item, types[i]));
      const tag = v.tag.split('::').pop();
      return parts.length ? `${tag}(${parts.join(', ')})` : tag;
    }
    if (name === 'Symbol')
      return `symbol(${identity('symbol', v)}, ${quote(v.description ?? '')})`;
    if (name === 'Unit') return '()';
    if (name === 'Null') return 'null';
    if (name === 'Undefined') return 'undefined';
    if (name === 'Text' || name === 'Char') return quote(v);
    if (name === 'Bytes') return units('bytes', v);
    if (name === 'CodePointText' || name === 'Utf16Text')
      return units(name === 'CodePointText' ? 'codePoints' : 'utf16', v.units);
    if (name === 'Decimal')
    {
      let c = v.coefficient,
        e = v.exponent;
      if (c === 0n) return '0e0';
      while (c % 10n === 0n)
      {
        c /= 10n;
        e += 1n;
      }
      return `${c}e${e}`;
    }
    if (name === 'Rational') return `rational(${v.n}, ${v.d})`;
    if (name === 'Float32' || name === 'Float64')
      return float(v, name === 'Float32' ? 32 : 64);
    if (name === 'Complex64' || name === 'Complex128')
    {
      const width = name === 'Complex64' ? 32 : 64;
      return `${name}(${float(v.real, width)}, ${float(v.imaginary, width)})`;
    }
    if (
      name === 'Bool' ||
      name === 'CodePoint' ||
      name === 'CodeUnit16' ||
      integerType(name)
    )
      return String(v);
    if (isHandle(v))
      return `${name.split('::').pop()}#${identity('handle:' + name, v)}`;
    throw new TypeError(`unsupported recorded type: ${name}`);
  };
  return visit(value, type);
}

// Built-in resources (see LawSpec.Resources): a law acquires them before
// each case and releases them after it.
export function acquireResource(kind)
{
  const fs = nodeModule('node:fs');
  const os = nodeModule('node:os');
  const path = nodeModule('node:path');
  if (kind === 'temporaryDirectory')
    return fs.mkdtempSync(path.join(os.tmpdir(), 'lawspec-'));
  if (kind === 'temporaryFile')
  {
    const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'lawspec-'));
    const file = path.join(folder, 'file');
    fs.writeFileSync(file, '');
    return file;
  }
  if (kind === 'environment')
  {
    const env = globalThis.process.env;
    return JSON.stringify(
      Object.fromEntries(
        Object.keys(env)
          .sort()
          .map(k => [k, env[k]]),
      ),
    );
  }
  throw new Error(`unknown resource kind ${kind}`);
}

export function releaseResource(kind, value)
{
  const fs = nodeModule('node:fs');
  const path = nodeModule('node:path');
  if (kind === 'temporaryDirectory')
    fs.rmSync(value, {recursive: true, force: true});
  else if (kind === 'temporaryFile')
    fs.rmSync(path.dirname(value), {recursive: true, force: true});
  else if (kind === 'environment')
  {
    const saved = JSON.parse(value);
    const env = globalThis.process.env;
    for (const name of Object.keys(env)) if (!(name in saved)) delete env[name];
    for (const [name, text] of Object.entries(saved))
      if (env[name] !== text) env[name] = text;
  }
  else throw new Error(`unknown resource kind ${kind}`);
  return true;
}

/** A TCP port on the local host that is free now. */
// Shared resources (share R per group | unit | run, in a harness): one value
// per scope key. The first use acquires it; every later use resets it first,
// so no case sees what another left. One case holds it at a time, and it is
// released when the test process ends.
const sharedResources = new Map();
export function share(key, acquire, reset, release, concurrent = false)
{
  let entry = sharedResources.get(key);
  if (entry)
  {
    // A synchronous case never overlaps another, concurrent or not.
    reset(entry.value);
    return entry.value;
  }
  entry = {value: acquire()};
  sharedResources.set(key, entry);
  globalThis.process.once('exit', () => release(entry.value));
  return entry.value;
}
export async function shareAsync(
  key,
  acquire,
  reset,
  release,
  concurrent = false,
)
{
  let entry = sharedResources.get(key);
  if (!entry)
  {
    entry = {turn: Promise.resolve(), held: false, users: 0, concurrent};
    sharedResources.set(key, entry);
  }
  // A concurrent resource is held by any number of cases at once, and reset
  // only when none holds it; acquiring it still takes a turn.
  if (concurrent)
  {
    const previous = entry.turn;
    let done;
    entry.turn = new Promise(resolve =>
    {
      done = resolve;
    });
    await previous;
    try
    {
      if (entry.held && entry.users === 0) await reset(entry.value);
      else if (!entry.held)
      {
        entry.value = await acquire();
        entry.held = true;
        let released = false;
        globalThis.process.on('beforeExit', async () =>
        {
          if (!released)
          {
            released = true;
            await release(entry.value);
          }
        });
      }
      entry.users += 1;
    }
    finally
    {
      done();
    }
    return entry.value;
  }
  // Wait for the case that holds it, then hold it.
  const previous = entry.turn;
  let done;
  entry.turn = new Promise(resolve =>
  {
    done = resolve;
  });
  await previous;
  entry.release = done;
  try
  {
    if (entry.held) await reset(entry.value);
    else
    {
      entry.value = await acquire();
      entry.held = true;
      let released = false;
      globalThis.process.on('beforeExit', async () =>
      {
        if (!released)
        {
          released = true;
          await release(entry.value);
        }
      });
    }
  }
  catch (error)
  {
    done();
    throw error;
  }
  return entry.value;
}
export function unshare(key)
{
  const entry = sharedResources.get(key);
  if (entry?.concurrent)
  {
    entry.users -= 1;
    return;
  }
  if (entry && entry.release)
  {
    const done = entry.release;
    entry.release = null;
    done();
  }
}
export function freePort()
{
  const {execFileSync} = nodeModule('node:child_process');
  const script =
    "const s=require('net').createServer();s.listen(0,'127.0.0.1',()=>{process.stdout.write(String(s.address().port));s.close();});";
  return Number(
    execFileSync(globalThis.process.execPath, ['-e', script], {
      encoding: 'utf8',
    }),
  );
}

/**
 * Where a structured actual value first differs from the expected one, by
 * the portable rendering: '' when they agree or neither has parts.
 */
export function difference(actual, expected)
{
  // Masked fields are compared as equal: a difference only in them is
  // reported without saying where or what.
  const a = concealed(actual);
  const b = concealed(expected);
  const found = differenceBetween(a, b);
  if (
    found === '' &&
    MASKED_FIELDS.size > 0 &&
    render(a) === render(b) &&
    render(actual) !== render(expected)
  )
    return ' | the values differ only in masked fields';
  return found;
}

function differenceBetween(actual, expected)
{
  const path = [];
  let a = actual;
  let b = expected;
  for (;;)
  {
    if (Array.isArray(a) && Array.isArray(b))
    {
      const i = a.findIndex(
        (x, j) => j < b.length && render(x) !== render(b[j]),
      );
      if (i >= 0 && i < b.length)
      {
        path.push(`item ${i + 1}`);
        [a, b] = [a[i], b[i]];
        continue;
      }
      if (a.length === b.length) return '';
      path.push('length');
      [a, b] = [a.length, b.length];
      break;
    }
    if (
      a instanceof DataValue &&
      b instanceof DataValue &&
      a.tag === b.tag &&
      a.fields.length === b.fields.length
    )
    {
      const i = a.fields.findIndex((x, j) => render(x) !== render(b.fields[j]));
      if (i < 0) return '';
      path.push(`field ${i + 1} of ${a.tag.split('::').pop()}`);
      [a, b] = [a.fields[i], b.fields[i]];
      continue;
    }
    break;
  }
  if (!path.length) return '';
  const shown = path.at(-1) === 'length' ? String : render;
  return ` | first difference at ${path.join(', ')}: expected ${shown(b)}, actual ${shown(a)}`;
}

/** A descriptor text's data types and its last form, the one generated. */
export function valuesFrom(text)
{
  const forms = readDescriptor(text);
  const table = new Map(
    forms
      .filter(f => Array.isArray(f) && f[0] === 'data')
      .map(f => [String(f[1]), f]),
  );
  return [new Values(table), forms[forms.length - 1]];
}

/** count values generated from one SplitMix64 seed, rendered. */
export function generated(text, seed, size, count)
{
  const [values, d] = valuesFrom(text);
  const random = new SplitMix64(BigInt(seed));
  return Array.from({length: Number(count)}, () =>
    render(values.generate(d, random, size)),
  );
}

/** The shrink candidates of the first value generated, rendered. */
export function shrunk(text, seed, size)
{
  const [values, d] = valuesFrom(text);
  return values
    .shrink(d, values.generate(d, new SplitMix64(BigInt(seed)), size))
    .map(render);
}

// Stateful models. A model's spec (see LawSpec.MachineSpec) lists its data
// types, start and commands; the callbacks beside it are the generated
// definitions that call the adapters, the references over the model state,
// preconditions, the abstraction and invariants, each taking symbols first
// and each awaited. A run is generated by simulating the pure model, so
// every command in it is allowed by typestate, its precondition and its
// reference; it is then executed against the adapters and every result,
// abstracted state and invariant is checked. A failing run is shrunk by
// dropping commands and shrinking arguments, replaying the model to keep
// each candidate valid.

const fieldsOf = forms => new Map(forms.map(f => [f[0], f.slice(1)]));

// Actors. An actor owns a state and handles one message at a time, in the
// order they arrive: each message runs after the previous one settles, on a
// promise chain, so an idle actor costs only its state.

/** A message sent to an actor or mailbox that has stopped. */
export class ActorStopped extends Error
{
  constructor(message)
  {
    super(message);
    this.name = 'ActorStopped';
  }
}

/**
 * A handler failed, so the actor crashed; cause is what the handler threw.
 * A supervised actor restarts; any other stops.
 */
export class ActorCrashed extends Error
{
  constructor(cause)
  {
    super(
      `the actor crashed: ${cause instanceof Error ? cause.message : String(cause)}`,
    );
    this.name = 'ActorCrashed';
    this.cause = cause;
  }
}

/** A message that crashes the actor on purpose (crash, links). */
class RestartSignal
{
  constructor(cause, origin)
  {
    this.cause = cause;
    this.origin = origin;
  }
}

let crashIds = 0;
const nextCrash = () => ++crashIds;

/**
 * An actor: a state, a mailbox, and one message handled at a time. Each
 * message runs after the previous one settles, on a promise chain, so an
 * idle actor costs only its state. options.restart(last state) gives the
 * state after a crash; without it, a crash stops the actor even under a
 * supervisor. A supervised actor restarts in place: it keeps its address and
 * the messages waiting for it.
 */
export class Actor
{
  #state;
  #restartState;
  #tail = Promise.resolve();
  #pending = 0;
  #stopped = false;
  #halted = false;
  #monitors = [];
  #links = [];
  #seen = new Set();
  _supervisor = null;
  constructor(state, options = {})
  {
    this.#state = state;
    this.#restartState = options.restart ?? null;
  }
  get _restartable()
  {
    return this.#restartState !== null;
  }
  #post(handler)
  {
    if (this.#stopped || this.#halted)
      throw new ActorStopped('the actor has stopped');
    this.#pending += 1;
    const reply = this.#tail.then(async () =>
    {
      try
      {
        if (this.#halted) throw new ActorStopped('the actor has stopped');
        let out;
        try
        {
          out = await handler(this.#state);
        }
        catch (error)
        {
          if (error instanceof RestartSignal)
          {
            await this.#crashed(error.cause, error.origin);
            return undefined;
          }
          await this.#crashed(error, nextCrash());
          throw new ActorCrashed(error);
        }
        this.#state = out[1];
        return out[0];
      }
      finally
      {
        this.#pending -= 1;
      }
    });
    this.#tail = reply.catch(() =>
    {});
    return reply;
  }
  /**
   * On the actor's turn: restart or stop, then tell monitors and links.
   * origin names the first crash, so a crash crosses each link once. With a
   * synchronous restart function it completes synchronously.
   */
  async #crashed(cause, origin)
  {
    this.#seen.add(origin);
    const restarted =
      this._supervisor !== null &&
      this.#restartState !== null &&
      this._supervisor._childCrashed(this, cause);
    if (restarted)
    {
      const pending = this._restartNow();
      if (pending !== undefined) await pending;
    }
    else
    {
      this._halt();
    }
    for (const monitor of [...this.#monitors]) monitor(['crashed', cause]);
    for (const other of [...this.#links]) other._linkCrash(cause, origin);
  }
  /** On the actor's turn: the restarted state from the last one. */
  _restartNow()
  {
    const next = this.#restartState(this.#state);
    if (next instanceof Promise)
      return next.then(s =>
      {
        this.#state = s;
      });
    this.#state = next;
    return undefined;
  }
  /** A restart a supervisor asks of a sibling, in mailbox order. */
  _restartLater()
  {
    try
    {
      this.#post(async s => [undefined, await this.#restartState(s)]).catch(
        () =>
        {},
      );
    }
    catch (error)
    {
      if (!(error instanceof ActorStopped)) throw error;
    }
  }
  _linkCrash(cause, origin)
  {
    if (this.#seen.has(origin)) return;
    try
    {
      // Checked again on its turn: the same crash may arrive by two links.
      this.#post(s =>
      {
        if (this.#seen.has(origin)) return [undefined, s];
        throw new RestartSignal(cause, origin);
      }).catch(() =>
      {});
    }
    catch (error)
    {
      if (!(error instanceof ActorStopped)) throw error;
    }
  }
  /** Stops the actor; messages still waiting fail with ActorStopped. */
  _halt()
  {
    this.#stopped = true;
    this.#halted = true;
  }
  /**
   * Synchronous code's fast path: runs a synchronous handler at once and
   * returns its result. The actor must be idle, with no message waiting;
   * otherwise this throws, and the caller should await call instead. A
   * handler that throws crashes the actor, as with call.
   */
  callNow(handler)
  {
    if (this.#stopped || this.#halted)
      throw new ActorStopped('the actor has stopped');
    if (this.#pending > 0)
      throw new Error('the actor has messages waiting; await the call instead');
    let out;
    try
    {
      out = handler(this.#state);
    }
    catch (error)
    {
      if (error instanceof RestartSignal)
      {
        this.#crashed(error.cause, error.origin);
        return undefined;
      }
      this.#crashed(error, nextCrash());
      throw new ActorCrashed(error);
    }
    this.#state = out[1];
    return out[0];
  }
  /**
   * Runs handler(state) -> [result, next state] (or a promise of it) in turn;
   * resolves to the result. A handler that throws crashes the actor, and the
   * call rejects with ActorCrashed.
   */
  call(handler)
  {
    try
    {
      return this.#post(handler);
    }
    catch (error)
    {
      return Promise.reject(error);
    }
  }
  /** Queues handler(state) -> [result, next state] without waiting. */
  cast(handler)
  {
    this.#post(handler).catch(() =>
    {});
  }
  /**
   * Crashes the actor once the messages before this one are handled, as a
   * failing handler would: for testing supervision.
   */
  crash(cause = 'crashed on purpose')
  {
    const origin = nextCrash();
    return this.call(() =>
    {
      throw new RestartSignal(cause, origin);
    });
  }
  /** crash for synchronous code: the actor must have no messages waiting. */
  crashNow(cause = 'crashed on purpose')
  {
    const origin = nextCrash();
    this.callNow(() =>
    {
      throw new RestartSignal(cause, origin);
    });
  }
  /**
   * Replaces the state by restart(last state) between messages, as a
   * supervised restart does (crash injection in model runs).
   */
  restart(restart)
  {
    return this.call(async s => [undefined, await restart(s)]);
  }
  /** The state after every message sent before this call. */
  state()
  {
    return this.call(s => [s, s]);
  }
  /** notify(['crashed', cause]) after each crash, and notify(['stopped', null]) once it stops. */
  monitor(notify)
  {
    this.#monitors.push(notify);
  }
  /** Links two actors: when either crashes, the other crashes too. */
  link(other)
  {
    this.#links.push(other);
    other.#links.push(this);
  }
  /**
   * Refuses further messages; those already queued still run. A permanent
   * child of a supervisor restarts instead.
   */
  stop()
  {
    if (this._supervisor !== null && this._supervisor._childStopped(this))
      return;
    const already = this.#stopped;
    this.#stopped = true;
    if (!already)
      for (const monitor of [...this.#monitors]) monitor(['stopped', null]);
  }
}

const STRATEGIES = ['one_for_one', 'one_for_all', 'rest_for_one'];
const LIFETIMES = ['permanent', 'transient', 'temporary'];

/**
 * Starts children (actors or supervisors) and restarts them after a crash.
 * strategy 'one_for_one' restarts the child that crashed, 'one_for_all'
 * every child, 'rest_for_one' it and those added after it. A child's
 * lifetime: 'permanent' restarts after a crash or a stop, 'transient' only
 * after a crash, 'temporary' never. More than maxRestarts within period
 * seconds is the supervisor's own crash: its supervisor restarts all of its
 * children, or, at the top, every child stops.
 *
 * Supervision follows OTP's strategies and restart types, so a supervision tree
 * means what an Erlang programmer expects on every target.
 * ref:DEC-actors-otp-supervision ref:erlang-otp-supervisors
 */
export class Supervisor
{
  _supervisor = null;
  #children = [];
  #restarts = [];
  #stopped = false;
  #monitors = [];
  constructor(strategy = 'one_for_one', maxRestarts = 3, period = 5)
  {
    if (!STRATEGIES.includes(strategy))
      throw new Error(`unknown strategy ${strategy}`);
    this.strategy = strategy;
    this.maxRestarts = maxRestarts;
    this.period = period;
  }
  /** Adds a started child, and returns it. */
  supervise(child, lifetime = 'permanent')
  {
    if (!LIFETIMES.includes(lifetime))
      throw new Error(`unknown lifetime ${lifetime}`);
    child._supervisor = this;
    this.#children.push([child, lifetime]);
    return child;
  }
  children()
  {
    return this.#children.map(([c]) => c);
  }
  get _restartCount()
  {
    return this.#restarts.length;
  }
  #allowRestart()
  {
    const now = (globalThis.performance?.now?.() ?? Date.now()) / 1000;
    while (this.#restarts.length && now - this.#restarts[0] > this.period)
      this.#restarts.shift();
    if (this.#restarts.length >= this.maxRestarts) return false;
    this.#restarts.push(now);
    return true;
  }
  #entry(child)
  {
    return this.#children.find(e => e[0] === child);
  }
  /** The children to restart for entry's crash, or null when it gives up. */
  #restarting(entry, cause, crashed)
  {
    if (this.#allowRestart())
    {
      const index = this.#children.indexOf(entry);
      if (this.strategy === 'one_for_one') return [entry];
      if (this.strategy === 'one_for_all') return [...this.#children];
      return this.#children.slice(index);
    }
    const parent = this._supervisor;
    if (parent !== null && parent._childFailed(this, cause))
    {
      this.#restarts = [];
      return [...this.#children];
    }
    this.#fail(crashed, cause);
    return null;
  }
  #removeTemporary(entry)
  {
    if (entry[1] !== 'temporary') return false;
    this.#children.splice(this.#children.indexOf(entry), 1);
    return true;
  }
  /** On child's turn: true when it restarts now. */
  _childCrashed(child, cause)
  {
    const entry = this.#entry(child);
    if (this.#stopped || entry === undefined || this.#removeTemporary(entry))
      return false;
    const group = this.#restarting(entry, cause, child);
    if (group === null) return false;
    for (const [other] of group) if (other !== child) other._restartLater();
    return true;
  }
  /** A child supervisor gave up: true when it may restart its children. */
  _childFailed(child, cause)
  {
    const entry = this.#entry(child);
    if (this.#stopped || entry === undefined || this.#removeTemporary(entry))
      return false;
    const group = this.#restarting(entry, cause, child);
    if (group === null) return false;
    for (const [other] of group) if (other !== child) other._restartLater();
    return true;
  }
  /** True when a stopped child is permanent and restarts instead. */
  _childStopped(child)
  {
    const entry = this.#entry(child);
    if (entry === undefined || this.#stopped) return false;
    if (entry[1] !== 'permanent')
    {
      this.#children.splice(this.#children.indexOf(entry), 1);
      return false;
    }
    const group = this.#restarting(entry, 'stopped', child);
    if (group === null) return false;
    for (const [other] of group) other._restartLater();
    return true;
  }
  /** Every child but the one crashing (which stops itself) stops, and so does the supervisor. */
  #fail(crashed, cause)
  {
    const children = this.#children;
    this.#children = [];
    this.#stopped = true;
    for (const [other] of [...children].reverse())
    {
      other._supervisor = null;
      if (other !== crashed) other._halt();
    }
    for (const monitor of [...this.#monitors]) monitor(['crashed', cause]);
  }
  /** Restarted by its own supervisor: every child restarts. */
  _restartLater()
  {
    this.#restarts = [];
    for (const [child] of [...this.#children]) child._restartLater();
  }
  _halt()
  {
    this.stop();
  }
  /** notify(['crashed', cause]) when it gives up, and notify(['stopped', null]) once stopped. */
  monitor(notify)
  {
    this.#monitors.push(notify);
  }
  /** Stops every child, last added first, without restarting them. */
  stop()
  {
    if (this.#stopped) return;
    this.#stopped = true;
    const children = this.#children;
    this.#children = [];
    for (const [child] of [...children].reverse())
    {
      child._supervisor = null;
      child.stop();
    }
    for (const monitor of [...this.#monitors]) monitor(['stopped', null]);
  }
}

/**
 * The runtime's own check of crashes, links, monitors and supervision:
 * every strategy, lifetime, the restart limit and escalation. Rejects with
 * an Error naming the first behaviour that differs.
 */
export async function checkSupervisionAsync()
{
  const pause = () => new Promise(resolve => setTimeout(resolve, 10));
  const counter = () => new Actor(0, {restart: () => 0});
  const bump = a => a.call(s => [s + 1, s + 1]);
  const fail = async a =>
  {
    try
    {
      await a.call(() =>
      {
        throw new Error('division by zero');
      });
    }
    catch (error)
    {
      if (error instanceof ActorCrashed) return;
      throw error;
    }
    throw new Error('a failing handler did not reject with ActorCrashed');
  };
  const stopped = async (a, what) =>
  {
    try
    {
      await a.state();
    }
    catch (error)
    {
      if (error instanceof ActorStopped) return;
      throw error;
    }
    throw new Error(`${what} should have stopped`);
  };
  const expect = (actual, wanted, what) =>
  {
    if (JSON.stringify(actual) !== JSON.stringify(wanted))
      throw new Error(
        `${what}: got ${JSON.stringify(actual)}, expected ${JSON.stringify(wanted)}`,
      );
  };
  const states = (...actors) => Promise.all(actors.map(a => a.state()));

  let a = counter();
  await bump(a);
  await fail(a);
  await stopped(a, 'an unsupervised actor that crashed');
  let sup = new Supervisor('one_for_one');
  let x = sup.supervise(counter()),
    y = sup.supervise(counter());
  await bump(x);
  await bump(y);
  await bump(y);
  await fail(x);
  expect(
    await states(x, y),
    [0, 2],
    'one for one restarts only the crashed child',
  );
  sup = new Supervisor('one_for_all');
  x = sup.supervise(counter());
  y = sup.supervise(counter());
  await bump(x);
  await bump(y);
  await fail(x);
  expect(await states(x, y), [0, 0], 'one for all restarts every child');
  sup = new Supervisor('rest_for_one');
  let z;
  [x, y, z] = [
    sup.supervise(counter()),
    sup.supervise(counter()),
    sup.supervise(counter()),
  ];
  await bump(x);
  await bump(y);
  await bump(z);
  await fail(y);
  expect(
    await states(x, y, z),
    [1, 0, 0],
    'rest for one restarts the child and later ones',
  );
  sup = new Supervisor();
  const t = sup.supervise(counter(), 'temporary');
  await fail(t);
  await stopped(t, 'a temporary child that crashed');
  sup = new Supervisor();
  const p = sup.supervise(counter(), 'permanent'),
    q = sup.supervise(counter(), 'transient');
  await bump(p);
  p.stop();
  expect(await p.state(), 0, 'a permanent child restarts after a stop');
  q.stop();
  await stopped(q, 'a transient child that was stopped');
  const events = [];
  sup = new Supervisor('one_for_one', 2, 10);
  sup.monitor(e => events.push(e));
  x = sup.supervise(counter());
  y = sup.supervise(counter());
  await fail(x);
  await fail(x);
  await fail(x);
  await stopped(y, 'a child of a supervisor past its restart limit');
  expect(
    events.map(e => e[0]),
    ['crashed'],
    'a supervisor past its limit tells its monitors',
  );
  const outer = new Supervisor('one_for_one', 5, 10);
  const inner = outer.supervise(new Supervisor('one_for_one', 1, 10));
  x = inner.supervise(counter());
  y = inner.supervise(counter());
  await bump(y);
  await fail(x);
  await fail(x);
  expect(
    await states(x, y),
    [0, 0],
    'a supervisor past its limit is restarted by its own',
  );
  const seen = [];
  a = counter();
  let b = counter();
  a.link(b);
  b.monitor(e => seen.push(e));
  await fail(a);
  for (let i = 0; i < 100 && !seen.length; i++) await pause();
  await stopped(b, 'an unsupervised actor linked to one that crashed');
  expect(
    seen.map(e => e[0]),
    ['crashed'],
    'a monitor hears of a crash',
  );
  sup = new Supervisor('one_for_one', 10);
  let c;
  [a, b, c] = [
    sup.supervise(counter()),
    sup.supervise(counter()),
    sup.supervise(counter()),
  ];
  a.link(b);
  b.link(c);
  c.link(a);
  await bump(a);
  await bump(b);
  await bump(c);
  await fail(a);
  for (let i = 0; i < 100 && sup._restartCount < 3; i++) await pause();
  await pause();
  expect(
    [...(await states(a, b, c)), sup._restartCount],
    [0, 0, 0, 3],
    'a crash crosses each link once',
  );
}

/**
 * A queue with many senders and one receiver: the channel form of an actor.
 * A process that loops over receiveAsync() and answers each message is an
 * actor written by hand; send() never waits.
 */
export class Mailbox
{
  #items = [];
  #waiters = [];
  #closed = false;
  send(value)
  {
    if (this.#closed) throw new ActorStopped('the mailbox is closed');
    const waiter = this.#waiters.shift();
    if (waiter) waiter.resolve(value);
    else this.#items.push(value);
  }
  /**
   * The next message; waits up to timeoutMs (forever when omitted) and
   * rejects with a timeout error, or ActorStopped once closed and empty.
   */
  receiveAsync(timeoutMs)
  {
    if (this.#items.length > 0) return Promise.resolve(this.#items.shift());
    if (this.#closed)
      return Promise.reject(new ActorStopped('the mailbox is closed'));
    return new Promise((resolve, reject) =>
    {
      const waiter = {resolve, reject};
      if (timeoutMs !== undefined)
      {
        const timer = setTimeout(() =>
        {
          const at = this.#waiters.indexOf(waiter);
          if (at >= 0) this.#waiters.splice(at, 1);
          reject(new Error('no message arrived in time'));
        }, timeoutMs);
        waiter.resolve = value =>
        {
          clearTimeout(timer);
          resolve(value);
        };
        waiter.reject = error =>
        {
          clearTimeout(timer);
          reject(error);
        };
      }
      this.#waiters.push(waiter);
    });
  }
  /**
   * The Mailbox ability's receive ... within d: resolves to the next
   * message, or null when none arrives within micros microseconds. On a
   * virtual clock (any Clock handler but the default real one) it waits no real
   * time: it takes a message already sent, or lets the time pass on that
   * clock and gives null. Rejects with ActorStopped once closed and empty.
   * Which handlers are virtual, lawspec.time's registerClock tells.
   */
  async receiveWithin(micros, clock = null)
  {
    const read = abilityClock(clock);
    if (read !== null && read.virtual)
    {
      if (this.#items.length > 0) return this.#items.shift();
      if (this.#closed) throw new ActorStopped('the mailbox is closed');
      read.sleep(micros);
      return null;
    }
    const wait = Math.max(0, Number(micros) / 1000);
    try
    {
      return await this.receiveAsync(wait);
    }
    catch (error)
    {
      if (error instanceof ActorStopped) throw error;
      return null;
    }
  }
  /** Refuses further messages; those already sent can still be received. */
  close()
  {
    this.#closed = true;
    for (const waiter of this.#waiters.splice(0))
      waiter.reject(new ActorStopped('the mailbox is closed'));
  }
}

/**
 * A handler bridge (state first, returning Pair result state, or the state
 * alone for a Unit result) as a command on an actor.
 */
function actorCommand(run, unit)
{
  if (unit)
    return (symbols, actor, ...args) =>
      actor.call(async s => [UNIT, await run(symbols, s, ...args)]);
  return (symbols, actor, ...args) =>
    actor.call(async s =>
    {
      const out = await run(symbols, s, ...args);
      return [out.fields[0], out.fields[1]];
    });
}

class ModelCommand
{
  name;
  arguments;
  state;
  unit;
  needs;
  shifts;
  key;
  run;
  reference;
  when;
  constructor(form, callbacks)
  {
    const fields = fieldsOf(form.slice(2));
    this.name = String(form[1]);
    this.arguments = fields.get('arguments');
    this.state = Number(fields.get('state')[0]);
    this.unit = fields.get('unit')[0] === 'true';
    this.needs = fields.get('needs');
    this.shifts = fields.get('shifts');
    // The argument naming the key the command touches, for per-key checks.
    const key = (fields.get('key') ?? ['none'])[0];
    this.key = key === 'none' ? null : Number(key);
    this.restart = (fields.get('restart') ?? ['false'])[0] === 'true';
    [this.run, this.reference, this.when] = callbacks;
  }
  admits(indices)
  {
    const n = Math.min(this.needs.length, indices.length);
    for (let k = 0; k < n; k++)
    {
      const [kind, bound] = this.needs[k],
        i = indices[k];
      if (kind === 'atleast' ? !(i >= bound) : i !== bound) return false;
    }
    return true;
  }
  shifted(indices)
  {
    const n = Math.min(this.shifts.length, indices.length);
    return Array.from({length: n}, (_, k) =>
    {
      const [kind, by] = this.shifts[k];
      return kind === 'by' ? indices[k] + by : by;
    });
  }
}

export class Model
{
  name;
  shared;
  values;
  startIndices;
  startArguments;
  startRun;
  startModel;
  commands;
  abstract;
  invariants;
  perKey;
  constructor(spec, start, commands, abstract = null, invariants = [])
  {
    const forms = readDescriptor(spec).filter(Array.isArray);
    this.name = String(forms[0][1]);
    this.shared = forms[0][2] === 'shared';
    this.values = new Values(
      new Map(forms.filter(f => f[0] === 'data').map(f => [String(f[1]), f])),
    );
    const startFields = fieldsOf(forms.find(f => f[0] === 'start').slice(1));
    this.startIndices = startFields.get('indices') ?? [];
    this.startArguments = startFields.get('arguments') ?? [];
    [this.startRun, this.startModel] = start;
    const commandForms = forms.filter(f => f[0] === 'command');
    const n = Math.min(commandForms.length, commands.length);
    this.commands = Array.from(
      {length: n},
      (_, i) => new ModelCommand(commandForms[i], commands[i]),
    );
    this.abstract = abstract ?? null;
    const kinds = forms.find(f => f[0] === 'invariants').slice(1);
    this.invariants = kinds
      .slice(0, invariants.length)
      .map((k, i) => [k, invariants[i]]);
    this.perKey = forms.some(f => f[0] === 'perkey' && f[1] === 'true');
    this.consistency = String(
      forms.find(f => f[0] === 'consistency')?.[1] ?? 'linearizable',
    );
    // Sequential runs of an actor also inject crashes: the actor restarts
    // from its last state (restart from) or its start, and the model follows
    // the restart's reference (or the start's model state).
    const restarts = this.commands.filter(c => c.restart);
    this.commands = this.commands.filter(c => !c.restart);
    this.steps = this.commands;
    // An actor model's start and handlers run inside an actor; the
    // abstraction and state invariants read its state between messages.
    if (forms.some(f => f[0] === 'actor' && f[1] === 'true'))
    {
      const run = this.startRun,
        begin = this.startModel;
      this.startRun = async (symbols, ...args) =>
      {
        symbols.set('_lawspec_start', args);
        return new Actor(await run(symbols, ...args));
      };
      this.startModel = async (symbols, ...args) =>
      {
        symbols.set('_lawspec_start', args);
        return begin(symbols, ...args);
      };
      for (const c of this.commands) c.run = actorCommand(c.run, c.unit);
      this.steps = [
        ...this.commands,
        new Crash(run, begin, restarts[0] ?? null),
      ];
      if (abstract != null)
        this.abstract = async (symbols, actor) =>
          abstract(symbols, await actor.state());
      this.invariants = this.invariants.map(([k, p]) => [
        k,
        k === 'state'
          ? async (symbols, actor) => p(symbols, await actor.state())
          : p,
      ]);
    }
  }
}

/** An injected crash of an actor model, as a step with no arguments. */
class Crash
{
  name = 'crash';
  arguments = [];
  state = 0;
  unit = true;
  when = null;
  key = null;
  restart = false;
  #startRun;
  #startModel;
  #restart;
  constructor(startRun, startModel, restart)
  {
    this.#startRun = startRun;
    this.#startModel = startModel;
    this.#restart = restart;
  }
  admits()
  {
    return true;
  }
  shifted(indices)
  {
    return indices;
  }
  async run(symbols, actor)
  {
    if (this.#restart !== null)
      await actor.restart(s => this.#restart.run(symbols, s));
    else
      await actor.restart(() =>
        this.#startRun(symbols, ...symbols.get('_lawspec_start')),
      );
    return UNIT;
  }
  reference(symbols, state)
  {
    if (this.#restart !== null) return this.#restart.reference(symbols, state);
    return this.#startModel(symbols, ...symbols.get('_lawspec_start'));
  }
}

/** A command the model does not allow here. */
class Invalid extends Error
{}

// Private dependent descriptors reuse integer generators after narrowing their
// range with the abstract run's current indices. No system callback is read.
function modelArgument(d, indices)
{
  if (d[0] !== 'dependent') return d;
  const value = e =>
  {
    if (!Array.isArray(e)) return BigInt(e);
    if (e[0] === 'index') return BigInt(indices[Number(e[1])]);
    const a = value(e[1]),
      b = value(e[2]);
    if (e[0] === '+') return a + b;
    if (e[0] === '-') return a - b;
    if (e[0] === '*') return a * b;
    throw new Error('unsupported model argument bound');
  };
  const base = [...d[1]];
  if (base[0] !== 'int')
    throw new Error('unsupported dependent model argument type');
  let [, , lo, hi] = base;
  for (const [op, expression] of d.slice(2))
  {
    const n = value(expression);
    if (['>', '>=', '=='].includes(op))
    {
      const low = n + (op === '>' ? 1n : 0n);
      lo = lo === null ? low : bigMax(lo, low);
    }
    if (['<', '<=', '=='].includes(op))
    {
      const high = n - (op === '<' ? 1n : 0n);
      hi = hi === null ? high : bigMin(hi, high);
    }
    if (!['>', '>=', '<', '<=', '=='].includes(op))
      throw new Error('unsupported dependent model argument comparison');
  }
  return [base[0], base[1], lo, hi];
}
function modelArguments(command, indices)
{
  return command.arguments.map(d => modelArgument(d, indices));
}
function emptyArguments(ds)
{
  return ds.some(
    d =>
      (d[0] === 'int' && d[2] !== null && d[3] !== null && d[2] > d[3]) ||
      (d[0] === 'oneof' && d.length === 2),
  );
}
function validArguments(command, indices, args)
{
  return modelArguments(command, indices).every(
    (d, i) =>
      d[0] !== 'int' ||
      ((d[2] === null || args[i] >= d[2]) &&
        (d[3] === null || args[i] <= d[3])),
  );
}

/** The model states along a run, or throws Invalid. */
async function simulate(model, symbols, run)
{
  const [startArgs, steps] = run;
  let state;
  try
  {
    state = await model.startModel(symbols, ...startArgs);
  }
  catch
  {
    throw new Invalid();
  }
  let indices = [...model.startIndices];
  const states = [state];
  for (const [index, args] of steps)
  {
    const command = model.steps[index];
    if (!command.admits(indices) || !validArguments(command, indices, args))
      throw new Invalid();
    [state] = await stepModel(command, symbols, args, state);
    indices = command.shifted(indices);
    states.push(state);
  }
  return states;
}

/** The next model state and the result the model returns. */
async function stepModel(command, symbols, args, state)
{
  let out;
  try
  {
    if (
      command.when !== null &&
      command.when !== undefined &&
      !(await command.when(symbols, state))
    )
      throw new Invalid();
    out = await command.reference(symbols, ...args, state);
  }
  catch
  {
    throw new Invalid();
  }
  if (command.unit) return [out, UNIT];
  return [out.fields[1], out.fields[0]];
}

// Generation honours the reference. A step is drawn among the commands
// enabled at the model state: typestate admits them, their precondition
// holds, and some arguments are inside the reference's refinements. When a
// command's argument tuples are few (FINITE_STEPS), each is tried against
// the reference and one valid tuple is chosen, as QuickCheck state machines
// generate from a precondition. Otherwise arguments are drawn and checked
// again, up to STEP_ATTEMPTS times, and every draw the reference rejects is
// counted. A run where the reference rejected more draws than it accepted
// shows little, so its check is incomplete, never passed.
// ref:DEC-honest-model-steps

// The most argument tuples of one step that are enumerated instead of drawn.
const FINITE_STEPS = 64;

// How many times a step's arguments are drawn before the step is given up.
const STEP_ATTEMPTS = 8;

/**
 * The commands enabled at a state, each as [index, tuples]: its valid
 * argument tuples, or null to draw them.
 */
async function enabledSteps(model, symbols, state, indices)
{
  const out = [];
  for (let i = 0; i < model.commands.length; i++)
  {
    const command = model.commands[i];
    if (!command.admits(indices)) continue;
    const descriptors = modelArguments(command, indices);
    if (emptyArguments(descriptors)) continue;
    if (command.when !== null && command.when !== undefined)
    {
      let holds;
      try
      {
        holds = await command.when(symbols, state);
      }
      catch
      {
        holds = false;
      }
      if (!holds) continue;
    }
    let domains = [];
    for (const d of descriptors)
    {
      const values = model.values.finite(d, FINITE_STEPS);
      if (values === null)
      {
        domains = null;
        break;
      }
      domains.push(values);
    }
    const tuples = domains === null ? null : product(domains, FINITE_STEPS);
    if (tuples === null)
    {
      out.push([i, null]);
      continue;
    }
    const valid = [];
    for (const t of tuples)
    {
      try
      {
        await stepModel(command, symbols, t, state);
        valid.push(t);
      }
      catch (error)
      {
        // Outside the reference: not a step here.
        if (!(error instanceof Invalid)) throw error;
      }
    }
    if (valid.length) out.push([i, valid]);
  }
  return out;
}

/**
 * Null when no command is enabled; otherwise [step, state after it], the
 * step null when every draw was rejected. rejected[0] counts the draws the
 * reference rejects.
 */
async function nextStep(
  model,
  symbols,
  random,
  state,
  indices,
  size,
  crashes,
  rejected,
)
{
  const enabled = await enabledSteps(model, symbols, state, indices);
  if (!enabled.length) return null;
  const [index, tuples] = enabled[Number(random.below(BigInt(enabled.length)))];
  // One step in eight of an actor's run is a crash.
  if (
    crashes &&
    model.steps.length > model.commands.length &&
    random.below(8n) === 0n
  )
  {
    const crash = model.steps[model.commands.length];
    const [after] = await stepModel(crash, symbols, [], state);
    return [[model.commands.length, []], after];
  }
  const command = model.steps[index];
  if (tuples !== null)
  {
    const args =
      tuples.length === 1
        ? tuples[0]
        : tuples[Number(random.below(BigInt(tuples.length)))];
    const [after] = await stepModel(command, symbols, args, state);
    return [[index, args], after];
  }
  for (let attempt = 0; attempt < STEP_ATTEMPTS; attempt++)
  {
    const args = modelArguments(command, indices).map(d =>
      model.values.generate(d, random, size),
    );
    try
    {
      const [after] = await stepModel(command, symbols, args, state);
      return [[index, args], after];
    }
    catch (error)
    {
      if (!(error instanceof Invalid)) throw error;
      rejected[0]++;
    }
  }
  return [null, state];
}

/** A generated run, and how many of its drawn steps the reference rejected. */
async function generateRun(model, random, length, size, crashes = false)
{
  const symbols = new Map();
  const startArgs = model.startArguments.map(d =>
    model.values.generate(d, random, size),
  );
  let state;
  try
  {
    state = await model.startModel(symbols, ...startArgs);
  }
  catch
  {
    return [[startArgs, []], 0];
  }
  let indices = [...model.startIndices];
  const steps = [];
  const rejected = [0];
  for (let n = 0; n < length; n++)
  {
    const taken = await nextStep(
      model,
      symbols,
      random,
      state,
      indices,
      size,
      crashes,
      rejected,
    );
    if (taken === null) break;
    const [step, after] = taken;
    if (step !== null)
    {
      steps.push(step);
      state = after;
      indices = model.steps[step[0]].shifted(indices);
    }
  }
  return [[startArgs, steps], rejected[0]];
}

/**
 * Whether the reference rejected more of a run's drawn steps than it
 * accepted.
 */
const mostlyRejected = (accepted, rejected) => rejected > accepted;

const incompleteRun = (model, run, accepted, rejected) =>
  `incomplete model generation: model ${model.name}'s ${run} drew ` +
  `${rejected} steps its reference rejected and ${accepted} it accepted; ` +
  'fewer than half of its steps are valid, so it shows little of the system';

/** How a failing run's rejected draws read after its failure. */
const rejectedNote = rejected =>
  rejected === 0
    ? ''
    : ` (the reference rejected ${rejected} drawn steps of this run)`;

/**
 * One line of JSON per model check, appended to the file LAWSPEC_MODEL_REPORT
 * names: how many runs and steps it checked, and how many drawn steps the
 * reference rejected.
 */
function reportModel(model, check, runs, steps, rejected, outcome)
{
  const path = globalThis.process?.env?.LAWSPEC_MODEL_REPORT;
  if (!path) return;
  const line =
    `{"model":"${model.name}","check":"${check}","runs":${runs},` +
    `"steps":${steps},"rejected":${rejected},"outcome":"${outcome}"}\n`;
  try
  {
    nodeModule('node:fs').appendFileSync(path, line);
  }
  catch
  {
    // The report is a side channel; the check's own result stands.
  }
}

const errorName = error =>
  (error !== null &&
    typeof error === 'object' &&
    (error.name || error.constructor?.name)) ||
  typeof error;
const errorMessage = error =>
  error instanceof Error ? error.message : String(error);

/**
 * null when the system agrees with the model along the run; otherwise the
 * failing step's number and what went wrong.
 */
async function execute(model, run)
{
  const [startArgs, steps] = run;
  const symbols = new Map();
  let step = 0;
  try
  {
    let state = await model.startRun(symbols, ...startArgs);
    let expected = await model.startModel(symbols, ...startArgs);
    let failure = await checkState(model, symbols, state, expected);
    if (failure) return [step, failure];
    for (const [index, args] of steps)
    {
      step += 1;
      const command = model.steps[index];
      const full = [...args];
      full.splice(command.state, 0, state);
      const out = await command.run(symbols, ...full);
      let result;
      if (model.shared)
      {
        result = out;
      }
      else
      {
        result = command.unit ? UNIT : out.fields[0];
        state = out.fields[out.fields.length - 1];
      }
      let wanted;
      [expected, wanted] = await stepModel(command, symbols, args, expected);
      if (!command.unit && compareValues(result, wanted) !== 0)
        return [
          step,
          `returned ${render(concealed(result))}; the model returns ${render(concealed(wanted))}`,
        ];
      failure = await checkState(model, symbols, state, expected);
      if (failure) return [step, failure];
    }
  }
  catch (error)
  {
    if (error instanceof Invalid)
      return [step, 'the model does not allow this step'];
    return [step, `raised ${errorName(error)}: ${errorMessage(error)}`];
  }
  return null;
}

async function checkState(model, symbols, state, expected)
{
  if (model.abstract !== null)
  {
    const actual = await model.abstract(symbols, state);
    if (compareValues(actual, expected) !== 0)
      return `the state is ${render(concealed(actual))}; the model is ${render(concealed(expected))}`;
  }
  for (const [kind, invariant] of model.invariants)
    if (!(await invariant(symbols, kind === 'model' ? expected : state)))
      return `an invariant on the ${kind} fails`;
  return null;
}

function* shrinkCandidates(model, run)
{
  const [startArgs, steps] = run;
  const n = steps.length;
  for (let size = Math.floor(n / 2); size >= 1; size = Math.floor(size / 2))
    for (let begin = 0; begin < n; begin += size)
      yield [
        startArgs,
        [...steps.slice(0, begin), ...steps.slice(begin + size)],
      ];
  for (let k = 0; k < n; k++)
  {
    const [index, args] = steps[k];
    const command = model.steps[index];
    const m = Math.min(command.arguments.length, args.length);
    for (let j = 0; j < m; j++)
      for (const c of model.values.shrink(
        command.arguments[j][0] === 'dependent'
          ? command.arguments[j][1]
          : command.arguments[j],
        args[j],
      ))
        yield [
          startArgs,
          [
            ...steps.slice(0, k),
            [index, [...args.slice(0, j), c, ...args.slice(j + 1)]],
            ...steps.slice(k + 1),
          ],
        ];
  }
  const m = Math.min(model.startArguments.length, startArgs.length);
  for (let j = 0; j < m; j++)
    for (const c of model.values.shrink(model.startArguments[j], startArgs[j]))
      yield [[...startArgs.slice(0, j), c, ...startArgs.slice(j + 1)], steps];
}

async function shrinkRun(model, run, failure, budget)
{
  while (budget > 0)
  {
    let improved = false;
    for (const candidate of shrinkCandidates(model, run))
    {
      budget -= 1;
      if (budget <= 0)
      {
        improved = true; // stops like Python's break out of for-else
        break;
      }
      try
      {
        await simulate(model, new Map(), candidate);
      }
      catch (error)
      {
        if (error instanceof Invalid) continue;
        throw error;
      }
      const found = await execute(model, candidate);
      if (found !== null)
      {
        run = candidate;
        failure = found;
        improved = true;
        break;
      }
    }
    if (!improved) break;
  }
  return [run, failure];
}

function describeRun(model, run)
{
  const [startArgs, steps] = run;
  const parts = [
    'start(' + startArgs.map(render).join(', ') + ')',
    ...steps.map(
      ([i, args]) =>
        model.steps[i].name + '(' + args.map(render).join(', ') + ')',
    ),
  ];
  return parts.join('; ');
}

/**
 * Checks the system against its model on generated runs; a failure throws
 * an Error naming the shortest failing run found.
 *
 * A stateful model is checked by running generated command sequences against
 * the system and the model side by side, then shrinking a failing run.
 * ref:DEC-stateful-models-linearizability
 */
export async function checkModelAsync(model, options = {})
{
  const {cases = 100, maxLength = 20, maxShrinks = 2000} = options;
  let seed = options.seed;
  if (seed === undefined || seed === null)
    seed = BigInt(globalThis.process?.env?.LAWSPEC_SEED ?? '0');
  const random = new SplitMix64(BigInt(seed));
  let steps = 0;
  let rejectedTotal = 0;
  for (let c = 0; c < cases; c++)
  {
    const length = Number(random.below(BigInt(maxLength) + 1n));
    let [run, rejected] = await generateRun(
      model,
      random,
      length,
      1 + (c % 8),
      true,
    );
    const accepted = run[1].length;
    steps += accepted;
    rejectedTotal += rejected;
    if (mostlyRejected(accepted, rejected))
    {
      reportModel(
        model,
        'sequential',
        c + 1,
        steps,
        rejectedTotal,
        'incomplete',
      );
      throw new Error(
        incompleteRun(model, `run ${c + 1} of ${cases}`, accepted, rejected),
      );
    }
    const failure = await execute(model, run);
    if (failure !== null)
    {
      reportModel(model, 'sequential', c + 1, steps, rejectedTotal, 'failed');
      let step, message;
      [run, [step, message]] = await shrinkRun(model, run, failure, maxShrinks);
      throw new Error(
        `model ${model.name} fails at step ${step} of ${describeRun(model, run)}: ${message}` +
          rejectedNote(rejected),
      );
    }
  }
  reportModel(model, 'sequential', cases, steps, rejectedTotal, 'passed');
}

// Parallel runs of a shared model. A case is a sequential prefix and one
// branch per thread, generated so that the model allows every interleaving
// of the branches (a search over each thread's position and the model state,
// memoized). The system runs the branches at the same time, as concurrent
// async calls that interleave where they await, each call's start and
// return recorded on one counter, with random yields around calls to shake
// out rare schedules. The history must be linearizable: some interleaving
// that keeps every call after those that returned before it started must
// give every result the model gives and leave the state it leaves (a
// Wing-Gong search, memoized on the same positions and model state). Each
// case runs several times.

const THREADS = 3;
const BRANCH = 5;

const positionKey = (positions, state) =>
  positions.join(',') + '|' + render(state);
const advanced = (positions, i) =>
  positions.map((k, j) => (j === i ? k + 1 : k));

/** Whether the model allows the prefix then every interleaving. */
async function parallelAllowed(model, prefix, branches)
{
  const symbols = new Map();
  let state;
  try
  {
    const states = await simulate(model, symbols, prefix);
    state = states[states.length - 1];
  }
  catch (error)
  {
    if (error instanceof Invalid) return false;
    throw error;
  }
  const seen = new Set();
  const visit = async (positions, state) =>
  {
    const key = positionKey(positions, state);
    if (seen.has(key)) return true;
    seen.add(key);
    for (let i = 0; i < branches.length; i++)
    {
      const k = positions[i];
      if (k < branches[i].length)
      {
        const [index, args] = branches[i][k];
        let after;
        try
        {
          [after] = await stepModel(
            model.commands[index],
            symbols,
            args,
            state,
          );
        }
        catch (error)
        {
          if (error instanceof Invalid) return false;
          throw error;
        }
        if (!(await visit(advanced(positions, i), after))) return false;
      }
    }
    return true;
  };
  return visit(
    branches.map(() => 0),
    state,
  );
}

async function generateBranch(model, random, state, length, size, rejected)
{
  const symbols = new Map();
  const steps = [];
  for (let n = 0; n < length; n++)
  {
    const taken = await nextStep(
      model,
      symbols,
      random,
      state,
      model.startIndices,
      size,
      false,
      rejected,
    );
    if (taken === null) break;
    const [step, after] = taken;
    if (step !== null)
    {
      steps.push(step);
      state = after;
    }
  }
  return steps;
}

async function generateParallel(
  model,
  random,
  size,
  threads = THREADS,
  branchLength = BRANCH,
  rejected = [0],
)
{
  const [prefix, prefixRejected] = await generateRun(
    model,
    random,
    Number(random.below(4n)),
    size,
  );
  rejected[0] += prefixRejected;
  let state;
  try
  {
    const states = await simulate(model, new Map(), prefix);
    state = states[states.length - 1];
  }
  catch (error)
  {
    if (error instanceof Invalid)
      return [prefix, Array.from({length: threads}, () => [])];
    throw error;
  }
  const branches = [];
  for (let b = 0; b < threads; b++)
    branches.push(
      await generateBranch(
        model,
        random,
        state,
        1 + Number(random.below(BigInt(branchLength))),
        size,
        rejected,
      ),
    );
  // Drop the last step of the longest branch (the first, among equals)
  // until every interleaving is allowed.
  while (!(await parallelAllowed(model, prefix, branches)))
  {
    let longest = 0;
    for (let i = 1; i < threads; i++)
      if (branches[i].length > branches[longest].length) longest = i;
    branches[longest] = branches[longest].slice(0, -1);
  }
  return [prefix, branches];
}

const nextTask = () => new Promise(resolve => setTimeout(resolve, 0));

/**
 * Nothing, a microtask yield, or one or two macrotask yields (JavaScript
 * has no microsecond sleep; the draw matches the other targets). Nothing
 * returns null, so the caller does not await at all.
 */
function perturb(random)
{
  const choice = random.below(4n);
  if (choice === 0n) return null;
  if (choice === 1n) return Promise.resolve();
  if (choice === 2n) return nextTask();
  return nextTask().then(nextTask);
}

/** null when the history is linearizable; otherwise what went wrong. */
async function executeParallel(model, testCase, shake)
{
  const [prefix, branches] = testCase;
  const [startArgs, steps] = prefix;
  const symbols = new Map();
  let state;
  try
  {
    state = await model.startRun(symbols, ...startArgs);
    for (const [index, args] of steps)
    {
      const command = model.commands[index];
      const full = [...args];
      full.splice(command.state, 0, state);
      await command.run(symbols, ...full);
    }
  }
  catch (error)
  {
    return `the prefix raised ${errorName(error)}: ${errorMessage(error)}`;
  }
  let clock = 0;
  const tick = () => ++clock;
  const history = branches.map(b => b.map(() => null));
  const errors = [];
  const branch = async i =>
  {
    const own = new Map();
    const random = new SplitMix64(
      shake ^ (BigInt(i + 1) * 0x9e3779b97f4a7c15n),
    );
    for (let k = 0; k < branches[i].length; k++)
    {
      const [index, args] = branches[i][k];
      const command = model.commands[index];
      const full = [...args];
      full.splice(command.state, 0, state);
      let pause = perturb(random);
      if (pause !== null) await pause;
      const called = tick();
      let result;
      try
      {
        result = await command.run(own, ...full);
      }
      catch (error)
      {
        errors.push(
          `${command.name} raised ${errorName(error)}: ${errorMessage(error)}`,
        );
        result = null;
      }
      history[i][k] = [called, tick(), result];
      pause = perturb(random);
      if (pause !== null) await pause;
    }
  };
  await Promise.all(branches.map((_, i) => branch(i)));
  if (errors.length) return errors[0];
  const states = await simulate(model, symbols, prefix);
  const expected = states[states.length - 1];
  const final =
    model.abstract !== null ? await model.abstract(symbols, state) : null;
  if (
    await linearizable(
      model,
      symbols,
      branches,
      history,
      expected,
      final,
      state,
    )
  )
    return null;
  const observed = [];
  branches.forEach((b, i) =>
    b.forEach(([index], k) =>
      observed.push(
        `${branchName(i)}: ${model.commands[index].name}() returned ${render(concealed(history[i][k][2]))}`,
      ),
    ),
  );
  return `no order of the parallel calls agrees with the model (${observed.join('; ')})`;
}

const branchName = i => String.fromCharCode(65 + i);

/**
 * Whether the history linearizes, with the final state and invariants the
 * model gives. For a set or map whose every call touches one key, each
 * key's calls are linearized separately (the keys are independent), one
 * group after another; otherwise all calls at once.
 */
async function linearizable(
  model,
  symbols,
  branches,
  history,
  expected,
  final,
  state,
)
{
  const finish = async modelState =>
  {
    if (final !== null && compareValues(final, modelState) !== 0) return false;
    for (const [kind, invariant] of model.invariants)
      if (!(await invariant(symbols, kind === 'model' ? modelState : state)))
        return false;
    return true;
  };
  if (!model.perKey)
    return linearize(model, symbols, branches, history, expected, finish);
  const groups = new Map();
  branches.forEach((branch, i) =>
    branch.forEach(([index, args], k) =>
    {
      const key = render(args[model.commands[index].key]);
      if (!groups.has(key))
        groups.set(
          key,
          branches.map(() => []),
        );
      groups.get(key)[i].push([branch[k], history[i][k]]);
    }),
  );
  let modelState = expected;
  const keys = [...groups.keys()].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  for (const key of keys)
  {
    const parts = groups.get(key);
    const ends = [];
    const found = await linearize(
      model,
      symbols,
      parts.map(p => p.map(([s]) => s)),
      parts.map(p => p.map(([, h]) => h)),
      modelState,
      async end =>
      {
        ends.push(end);
        return true;
      },
    );
    if (!found) return false;
    modelState = ends[0];
  }
  return finish(modelState);
}

const CONSISTENT = {
  linearizable: 'linearizable',
  sequential: 'sequentially consistent',
  causal: 'causally consistent',
  eventual: 'eventually consistent',
};

/**
 * A Wing-Gong search: linearize, next, a call no pending call on another
 * thread returned before; memoized on positions and the model state.
 * finish judges each complete order's final model state.
 *
 * With weaker consistency: sequential drops real time (each thread's own
 * order remains); causal checks each thread's results alone, since threads
 * that never message each other see only their own calls; eventual checks
 * no results, only the final state.
 */
async function linearize(model, symbols, branches, history, expected, finish)
{
  const mode = model.consistency;
  if (mode === 'causal')
  {
    for (let i = 0; i < branches.length; i++)
    {
      let state = expected;
      for (let k = 0; k < branches[i].length; k++)
      {
        const [index, args] = branches[i][k];
        const command = model.commands[index];
        let wanted;
        try
        {
          [state, wanted] = await stepModel(command, symbols, args, state);
        }
        catch (error)
        {
          if (error instanceof Invalid) return false;
          throw error;
        }
        if (!command.unit && compareValues(history[i][k][2], wanted) !== 0)
          return false;
      }
    }
    return true;
  }
  const seen = new Set();
  const visit = async (positions, modelState) =>
  {
    const key = positionKey(positions, modelState);
    if (seen.has(key)) return false;
    seen.add(key);
    if (positions.every((k, i) => k === branches[i].length))
      return finish(modelState);
    for (let i = 0; i < branches.length; i++)
    {
      const k = positions[i];
      if (k === branches[i].length) continue;
      const called = history[i][k][0];
      let blocked = false;
      if (mode === 'linearizable')
        for (let j = 0; j < branches.length; j++)
          if (
            j !== i &&
            positions[j] < branches[j].length &&
            history[j][positions[j]][1] < called
          )
          {
            blocked = true;
            break;
          }
      if (blocked) continue;
      const [index, args] = branches[i][k];
      const command = model.commands[index];
      let after, wanted;
      try
      {
        [after, wanted] = await stepModel(command, symbols, args, modelState);
      }
      catch (error)
      {
        if (error instanceof Invalid) continue;
        throw error;
      }
      if (
        mode !== 'eventual' &&
        !command.unit &&
        compareValues(history[i][k][2], wanted) !== 0
      )
        continue;
      if (await visit(advanced(positions, i), after)) return true;
    }
    return false;
  };
  return visit(
    branches.map(() => 0),
    expected,
  );
}

async function parallelFails(model, testCase, repeats, shake)
{
  for (let attempt = 0; attempt < repeats; attempt++)
  {
    const failure = await executeParallel(
      model,
      testCase,
      shake + BigInt(attempt),
    );
    if (failure !== null) return failure;
  }
  return null;
}

async function shrinkParallel(
  model,
  testCase,
  failure,
  repeats,
  budget,
  shake,
)
{
  while (budget > 0)
  {
    const [prefix, branches] = testCase;
    const [startArgs, steps] = prefix;
    const candidates = [];
    for (let k = 0; k < steps.length; k++)
      candidates.push([
        [startArgs, [...steps.slice(0, k), ...steps.slice(k + 1)]],
        branches,
      ]);
    for (let i = 0; i < branches.length; i++)
      for (let k = 0; k < branches[i].length; k++)
        candidates.push([
          prefix,
          branches.map((b, j) =>
            j !== i ? b : [...b.slice(0, k), ...b.slice(k + 1)],
          ),
        ]);
    // Then smaller arguments, branch by branch, step by step.
    for (let i = 0; i < branches.length; i++)
      branches[i].forEach(([index, args], k) =>
      {
        const command = model.commands[index];
        const n = Math.min(command.arguments.length, args.length);
        for (let a = 0; a < n; a++)
          for (const c of model.values.shrink(command.arguments[a], args[a]))
          {
            const step = [
              index,
              [...args.slice(0, a), c, ...args.slice(a + 1)],
            ];
            candidates.push([
              prefix,
              branches.map((b, j) =>
                j !== i ? b : [...b.slice(0, k), step, ...b.slice(k + 1)],
              ),
            ]);
          }
      });
    let improved = false;
    for (const candidate of candidates)
    {
      budget -= 1;
      if (budget <= 0)
      {
        improved = true; // stops like Python's break out of for-else
        break;
      }
      if (!(await parallelAllowed(model, ...candidate))) continue;
      const found = await parallelFails(model, candidate, repeats, shake);
      if (found !== null)
      {
        testCase = candidate;
        failure = found;
        improved = true;
        break;
      }
    }
    if (!improved) break;
  }
  return [testCase, failure];
}

function describeParallel(model, testCase)
{
  const [prefix, branches] = testCase;
  const describe = steps =>
    steps
      .map(
        ([i, args]) =>
          model.commands[i].name + '(' + args.map(render).join(', ') + ')',
      )
      .join('; ');
  const parts = branches.map(
    (b, i) => `${branchName(i)}: ${describe(b) || 'nothing'}`,
  );
  return (
    `${describeRun(model, prefix)}, then ${parts.slice(0, -1).join(', ')} and ` +
    `${parts[parts.length - 1]} at the same time`
  );
}

/**
 * Checks a shared model's histories under concurrency; a failure throws an
 * Error naming the smallest failing case found.
 *
 * A shared model promises linearizability unless it names a weaker consistency,
 * so concurrent histories are judged against some sequential order of the
 * calls, found by a Wing-Gong search. ref:herlihy-wing-linearizability
 * ref:wing-gong-linearizability ref:DEC-stateful-models-linearizability
 */
export async function checkModelParallelAsync(model, options = {})
{
  const {
    cases = 50,
    repeats = 10,
    maxShrinks = 300,
    threads = THREADS,
    branchLength = BRANCH,
  } = options;
  let seed = options.seed;
  if (seed === undefined || seed === null)
    seed = BigInt(globalThis.process?.env?.LAWSPEC_SEED ?? '0');
  const random = new SplitMix64(BigInt(seed) ^ 0x5bd1e995n);
  let steps = 0;
  let rejectedTotal = 0;
  for (let c = 0; c < cases; c++)
  {
    const rejected = [0];
    let testCase = await generateParallel(
      model,
      random,
      1 + (c % 8),
      threads,
      branchLength,
      rejected,
    );
    const [prefix, branches] = testCase;
    const accepted =
      prefix[1].length + branches.reduce((n, b) => n + b.length, 0);
    steps += accepted;
    rejectedTotal += rejected[0];
    if (mostlyRejected(accepted, rejected[0]))
    {
      reportModel(model, 'parallel', c + 1, steps, rejectedTotal, 'incomplete');
      throw new Error(
        incompleteRun(
          model,
          `parallel case ${c + 1} of ${cases}`,
          accepted,
          rejected[0],
        ),
      );
    }
    const shake = random.next();
    let failure = await parallelFails(model, testCase, repeats, shake);
    if (failure !== null)
    {
      reportModel(model, 'parallel', c + 1, steps, rejectedTotal, 'failed');
      [testCase, failure] = await shrinkParallel(
        model,
        testCase,
        failure,
        Math.max(2, Math.floor(repeats / 2)),
        maxShrinks,
        shake,
      );
      throw new Error(
        `model ${model.name} is not ${CONSISTENT[model.consistency]}: ${describeParallel(model, testCase)}: ${failure}` +
          rejectedNote(rejected[0]),
      );
    }
  }
  reportModel(model, 'parallel', cases, steps, rejectedTotal, 'passed');
}

// Scenarios: processes that drive a shared model's commands at the same time
// and talk over channels (see LawSpec.Core.Program for the spec). Each
// channel has a queue per direction; a process holds an end of a channel as
// [channel, side], the first branch of a par to use a channel taking side 0.
// A channel end sent over a channel moves to the receiver. Every command's
// call and return are stamped on one counter; the history must linearize
// against the model, and every expect must hold, on each of many schedules.
// Processes are async functions run together; a receive awaits the send.

const RECEIVE_TIMEOUT = 5000;
const TIMED_OUT_RECEIVE = Symbol('receive timed out');

/** A queue whose get awaits a put, or gives up after a timeout. */
class AsyncQueue
{
  items = [];
  waiters = [];
  put(value)
  {
    const waiter = this.waiters.shift();
    if (waiter !== undefined) waiter(value);
    else this.items.push(value);
  }
  get(timeout)
  {
    if (this.items.length) return Promise.resolve(this.items.shift());
    return new Promise(resolve =>
    {
      const waiter = value =>
      {
        clearTimeout(timer);
        resolve(value);
      };
      const timer = setTimeout(() =>
      {
        const at = this.waiters.indexOf(waiter);
        if (at >= 0) this.waiters.splice(at, 1);
        resolve(TIMED_OUT_RECEIVE);
      }, timeout);
      this.waiters.push(waiter);
    });
  }
}

const GONE = Symbol('the other process ended');

class Channel
{
  queues = [new AsyncQueue(), new AsyncQueue()];
  ended = [false, false];
  /** The next value for side: GONE once the other side has ended, or TIMED_OUT_RECEIVE. */
  async receive(side)
  {
    const value = await this.queues[1 - side].get(RECEIVE_TIMEOUT);
    if (value === GONE) this.queues[1 - side].put(GONE);
    return value;
  }
  /** A channel end sent to a process that has ended is given up. */
  send(side, value)
  {
    if (this.ended[1 - side] && value instanceof End)
      value.channel.gone(value.side);
    else this.queues[side].put(value);
  }
  /**
   * side's process has ended: the other side's receives that find nothing
   * more fail instead of waiting, and channel ends on their way to side are
   * given up too.
   */
  gone(side)
  {
    if (this.ended[side]) return;
    this.ended[side] = true;
    this.queues[side].put(GONE);
    const incoming = this.queues[1 - side].items;
    const stranded = [];
    while (incoming.length)
    {
      const value = incoming.shift();
      if (value instanceof End) stranded.push(value);
      else if (value === GONE)
      {
        incoming.unshift(value);
        break;
      }
    }
    for (const end of stranded) end.channel.gone(end.side);
  }
}

/**
 * A scenario channel whose two sides are endpoints on two nodes of a faulty
 * in-memory network. A channel end sent over it travels as its name, and
 * the receiver uses the end where it is (its owner).
 */
class NetScenarioChannel
{
  name;
  registry;
  nodes;
  ends;
  done;
  constructor(network, name, steps, values, registry)
  {
    this.name = name;
    this.registry = registry;
    this.nodes = [0, 1].map(
      side => new Node(network.insecureTransportForTests(`${name}-${side}`)),
    );
    const wire = (sends, d) => [sends, d[0] === 'end' ? ['text'] : d];
    this.ends = [
      this.nodes[0].listen(
        name,
        steps.map(([s, d]) => wire(s, d)),
        values,
      ),
    ];
    this.ends.push(
      this.nodes[1].dial(
        `${this.nodes[0].address}/${name}`,
        steps.map(([s, d]) => wire(!s, d)),
        values,
      ),
    );
    this.done = [false, false];
    registry.set(name, this);
  }
  send(side, value)
  {
    if (value instanceof End) value = `${value.channel.name}#${value.side}`;
    this.ends[side].send(side, value);
  }
  async receive(side)
  {
    let value;
    try
    {
      value = await this.ends[side].receive(side, RECEIVE_TIMEOUT);
    }
    catch (error)
    {
      if (error instanceof PeerFailed) return GONE;
      return TIMED_OUT_RECEIVE;
    }
    if (typeof value === 'string' && value.includes('#'))
    {
      const at = value.lastIndexOf('#');
      const owner = this.registry.get(value.slice(0, at));
      if (owner !== undefined)
        return new End(owner, Number(value.slice(at + 1)));
    }
    return value;
  }
  gone(side)
  {
    if (this.done[side]) return;
    this.done[side] = true;
    this.ends[side].abandon(side);
  }
  async close()
  {
    for (const node of this.nodes) await node.close();
  }
}

/**
 * A scenario's mailbox: any process sends, one receives. expected is how
 * many sends the scenario makes; a process that ends gives up the sends it
 * did not make, and a receive with nothing left to come resolves to GONE
 * instead of waiting. Over a network, messages go from a sender node to the
 * receiver's node, each send waiting until it is delivered.
 */
class ScenarioMailbox
{
  name;
  expected;
  received = 0;
  abandoned = 0;
  items = [];
  clocks = [];
  waiters = [];
  nodes = [];
  inbox = null;
  remote = null;
  registry;
  constructor(
    name,
    expected,
    network = null,
    descriptor = null,
    values = null,
    registry = null,
  )
  {
    this.name = name;
    this.expected = expected;
    this.registry = registry;
    if (network !== null)
    {
      const owner = new Node(
        network.insecureTransportForTests(`${name}-owner`),
      );
      const senders = new Node(
        network.insecureTransportForTests(`${name}-senders`),
      );
      this.nodes = [owner, senders];
      const d = descriptor[0] === 'end' ? ['text'] : descriptor;
      this.inbox = owner.mailbox(name, d, values);
      this.remote = senders.remoteMailbox(
        `${owner.address}/${name}`,
        d,
        values,
        5,
      );
    }
  }
  wake()
  {
    for (const waiter of this.waiters.splice(0)) waiter();
  }
  async send(value, clock)
  {
    if (this.inbox === null)
    {
      this.items.push([value, clock]);
      this.wake();
      return;
    }
    if (value instanceof End) value = `${value.channel.name}#${value.side}`;
    // The clock travels beside the network, in send order.
    this.clocks.push(clock);
    await this.remote.send(value);
    this.wake();
  }
  giveUp(count)
  {
    this.abandoned += count;
    this.wake();
  }
  /** [value, sender's clock], [GONE, empty clock], or TIMED_OUT_RECEIVE. */
  async receive()
  {
    const giveUp = Date.now() + RECEIVE_TIMEOUT;
    for (;;)
    {
      if (this.inbox === null)
      {
        if (this.items.length)
        {
          this.received++;
          return this.items.shift();
        }
        if (this.received + this.abandoned >= this.expected)
          return [GONE, new Map()];
        const left = giveUp - Date.now();
        if (left <= 0) return TIMED_OUT_RECEIVE;
        await Promise.race([
          new Promise(resolve => this.waiters.push(resolve)),
          sleep(left),
        ]);
        continue;
      }
      if (this.received + this.abandoned >= this.expected)
        return [GONE, new Map()];
      let value;
      try
      {
        value = await this.inbox.receiveAsync(20);
      }
      catch
      {
        if (Date.now() > giveUp) return TIMED_OUT_RECEIVE;
        continue;
      }
      this.received++;
      const clock = this.clocks.shift() ?? new Map();
      if (typeof value === 'string' && value.includes('#'))
      {
        const at = value.lastIndexOf('#');
        const owner = this.registry.get(value.slice(0, at));
        if (owner !== undefined)
          value = new End(owner, Number(value.slice(at + 1)));
      }
      return [value, clock];
    }
  }
  async close()
  {
    for (const node of this.nodes) await node.close();
  }
}

/** How many times these acts (not nested pars) send to name. */
function scenarioSends(acts, name)
{
  return acts.filter(act => act[0] === 'send' && String(act[1]) === name)
    .length;
}

/** How many sends to name the whole program makes. */
function allSends(acts, name)
{
  let total = 0;
  for (const act of acts)
  {
    if (act[0] === 'send' && String(act[1]) === name) total++;
    else if (act[0] === 'par')
      for (const branch of act.slice(1))
        total += allSends(branch.slice(1), name);
  }
  return total;
}

/** Every process of a par, outermost and first first (not or else). */
function scenarioProcesses(acts, found)
{
  for (const act of acts)
    if (act[0] === 'par')
      for (const branch of act.slice(1))
      {
        found.push(branch);
        scenarioProcesses(branch.slice(1), found);
      }
  return found;
}

/** A channel end in transit or held by a process. */
class End
{
  channel;
  side;
  constructor(channel, side)
  {
    this.channel = channel;
    this.side = side;
  }
}

/** The names an act list sends, receives or sends away, with nested pars. */
function actsChannels(acts)
{
  const names = [];
  for (const act of acts)
  {
    if (act[0] === 'send')
    {
      names.push(String(act[1]));
      if (act[2][0] === 'var') names.push(String(act[2][1]));
    }
    else if (act[0] === 'receive')
    {
      names.push(String(act[1]));
    }
    else if (act[0] === 'receiveor')
    {
      names.push(String(act[1]));
      names.push(...actsChannels(act[3].slice(1)));
    }
    else if (act[0] === 'par')
    {
      for (const branch of act.slice(1))
        names.push(...actsChannels(branch.slice(1)));
    }
  }
  return names;
}

function constant(form)
{
  const kind = form[0];
  if (kind === 'int') return form[1];
  if (kind === 'text') return String(form[1]);
  if (kind === 'bool') return form[1] === 'true';
  return new DataValue(String(form[1]), []);
}

async function runScenario(model, spec, shake, crash = false, network = false)
{
  const forms = readDescriptor(spec);
  const title = String(forms[0][1]);
  const names = forms
    .find(f => f[0] === 'channels')
    .slice(1)
    .map(String);
  const body = forms.find(f => f[0] === 'process').slice(1);
  const wire = forms.find(f => f[0] === 'wire');
  const boxes = forms
    .filter(f => f[0] === 'mailboxes')
    .flatMap(f => f.slice(1).map(String));
  let channels, mailboxes;
  if (network && wire !== undefined)
  {
    // Loss, duplication and delay (which reorders); the channels' numbered,
    // acknowledged frames must hide them all.
    const net = new MemoryNetwork({
      seed: (BigInt(shake) ^ 0x7f4a7c159e3779b9n) & MASK64,
      loss: 0.1,
      duplicate: 0.1,
      delay: 0.002,
    });
    const types = new Values(
      new Map(
        wire
          .slice(1)
          .filter(f => f[0] === 'data')
          .map(f => [String(f[1]), f]),
      ),
    );
    const steps = new Map(
      wire
        .slice(1)
        .filter(f => f[0] === 'channel')
        .map(f => [String(f[1]), f.slice(2).map(s => [s[0] === 'send', s[1]])]),
    );
    const registry = new Map();
    channels = new Map(
      names.map(name => [
        name,
        new NetScenarioChannel(net, name, steps.get(name), types, registry),
      ]),
    );
    const kinds = new Map(
      wire
        .slice(1)
        .filter(f => f[0] === 'mailbox')
        .map(f => [String(f[1]), f[2]]),
    );
    mailboxes = new Map(
      boxes.map(m => [
        m,
        kinds.has(m)
          ? new ScenarioMailbox(
              m,
              allSends(body, m),
              net,
              kinds.get(m),
              types,
              registry,
            )
          : new ScenarioMailbox(m, allSends(body, m)),
      ]),
    );
  }
  else
  {
    channels = new Map(names.map(name => [name, new Channel()]));
    mailboxes = new Map(
      boxes.map(m => [m, new ScenarioMailbox(m, allSends(body, m))]),
    );
  }
  const commands = new Map(model.commands.map(c => [c.name, c]));
  const symbols = new Map();
  const startArgs = model.startArguments.map(d => model.values.minimal(d));
  const state = await model.startRun(symbols, ...startArgs);
  const expected = await model.startModel(symbols, ...startArgs);
  let clock = 0;
  const tick = () => ++clock;
  const history = [];
  const failures = [];
  // The crashed process (a par's branch) and the act it crashes before.
  const processes = scenarioProcesses(body, []);
  let victim = null;
  if (crash && processes.length)
  {
    const chooser = new SplitMix64(shake ^ 0xc3a5c85c97cb3127n);
    const branch = processes[Number(chooser.below(BigInt(processes.length)))];
    victim = [branch, Number(chooser.below(BigInt(branch.length - 1 + 1)))];
  }
  const crashesAt = (identity, index) =>
    victim !== null && victim[0] === identity && victim[1] === index;

  // Vector clocks: each value sent carries its sender's clock (kept here, in
  // order per channel direction), so calls can be ordered by what happened
  // before what. A process is named by its par branch (the root is 'root').
  const stamps = new Map();
  const processNames = new Map();
  const nameOf = identity =>
  {
    if (identity === null) return 'root';
    if (!processNames.has(identity))
      processNames.set(identity, `p${processNames.size}`);
    return processNames.get(identity);
  };
  const bump = (clock, me) => clock.set(me, (clock.get(me) ?? 0) + 1);
  const stampFor = (channel, side) =>
  {
    if (!stamps.has(channel)) stamps.set(channel, [[], []]);
    return stamps.get(channel)[side];
  };
  const merge = (clock, other) =>
  {
    for (const [p, n] of other) clock.set(p, Math.max(clock.get(p) ?? 0, n));
  };

  // 'done' or 'failed'; either way, the ends still held are given up.
  const runProcess = async (
    acts,
    env,
    ends,
    random,
    identity = null,
    clock = new Map(),
  ) =>
  {
    const sent = new Map([...mailboxes.keys()].map(m => [m, 0]));
    try
    {
      return await steps(
        acts,
        env,
        ends,
        random,
        identity,
        clock,
        nameOf(identity),
        sent,
      );
    }
    finally
    {
      for (const [channel, side] of ends.values()) channel.gone(side);
      // Sends this process will never make.
      for (const [m, box] of mailboxes)
      {
        const missing = scenarioSends(acts, m) - sent.get(m);
        if (missing > 0) box.giveUp(missing);
      }
    }
  };

  const steps = async (acts, env, ends, random, identity, clock, me, sent) =>
  {
    const own = new Map();
    for (let index = 0; index < acts.length; index++)
    {
      const act = acts[index];
      if (failures.length) return 'failed';
      if (crashesAt(identity, index)) return 'failed';
      const kind = act[0];
      if (kind === 'call')
      {
        const command = commands.get(String(act[1]));
        const args = act
          .slice(3)
          .map(o => (o[0] === 'var' ? env.get(String(o[1])) : constant(o)));
        const full = [...args];
        full.splice(command.state, 0, state);
        const pause = perturb(random);
        if (pause !== null) await pause;
        bump(clock, me);
        const atCall = new Map(clock);
        const called = tick();
        let result;
        try
        {
          result = await command.run(own, ...full);
        }
        catch (error)
        {
          failures.push(
            `${command.name} raised ${errorName(error)}: ${errorMessage(error)}`,
          );
          return 'failed';
        }
        const returned = tick();
        bump(clock, me);
        history.push([
          command,
          args,
          result,
          called,
          returned,
          me,
          atCall,
          new Map(clock),
        ]);
        if (act[2] !== null && act[2] !== '_') env.set(String(act[2]), result);
      }
      else if (kind === 'send' && mailboxes.has(String(act[1])))
      {
        const operand = act[2];
        let value;
        if (operand[0] === 'var' && ends.has(String(operand[1])))
        {
          const name = String(operand[1]);
          value = new End(...ends.get(name));
          ends.delete(name);
        }
        else
        {
          value =
            operand[0] === 'var'
              ? env.get(String(operand[1]))
              : constant(operand);
        }
        const pause = perturb(random);
        if (pause !== null) await pause;
        bump(clock, me);
        try
        {
          await mailboxes.get(String(act[1])).send(value, new Map(clock));
        }
        catch (error)
        {
          failures.push(
            `a send to mailbox ${act[1]} failed: ${errorMessage(error)}`,
          );
          return 'failed';
        }
        sent.set(String(act[1]), sent.get(String(act[1])) + 1);
      }
      else if (
        (kind === 'receive' || kind === 'receiveor') &&
        mailboxes.has(String(act[1]))
      )
      {
        const got = await mailboxes.get(String(act[1])).receive();
        if (got === TIMED_OUT_RECEIVE)
        {
          failures.push(
            `a receive on mailbox ${act[1]} waited too long: the processes are blocked`,
          );
          return 'failed';
        }
        const [value, carried] = got;
        if (value === GONE)
        {
          if (kind === 'receive') return 'failed';
          return steps(
            act[3].slice(1),
            env,
            ends,
            random,
            null,
            clock,
            me,
            sent,
          );
        }
        merge(clock, carried);
        bump(clock, me);
        if (value instanceof End)
          ends.set(String(act[2]), [value.channel, value.side]);
        else env.set(String(act[2]), value);
      }
      else if (kind === 'send')
      {
        const [channel, side] = ends.get(String(act[1]));
        const operand = act[2];
        let value;
        if (operand[0] === 'var' && ends.has(String(operand[1])))
        {
          const name = String(operand[1]);
          value = new End(...ends.get(name));
          ends.delete(name);
        }
        else
        {
          value =
            operand[0] === 'var'
              ? env.get(String(operand[1]))
              : constant(operand);
        }
        const pause = perturb(random);
        if (pause !== null) await pause;
        bump(clock, me);
        stampFor(channel, side).push(new Map(clock));
        channel.send(side, value);
      }
      else if (kind === 'receive' || kind === 'receiveor')
      {
        const [channel, side] = ends.get(String(act[1]));
        const value = await channel.receive(side);
        if (value === TIMED_OUT_RECEIVE)
        {
          failures.push(
            `a receive on ${act[1]} waited too long: the processes are blocked`,
          );
          return 'failed';
        }
        if (value === GONE)
        {
          // The other process ended: or else runs instead of the rest;
          // without it, this process fails too.
          if (kind === 'receive') return 'failed';
          ends.delete(String(act[1]));
          return steps(
            act[3].slice(1),
            env,
            ends,
            random,
            null,
            clock,
            me,
            sent,
          );
        }
        const stamped = stampFor(channel, 1 - side).shift();
        if (stamped !== undefined) merge(clock, stamped);
        bump(clock, me);
        if (value instanceof End)
          ends.set(String(act[2]), [value.channel, value.side]);
        else env.set(String(act[2]), value);
      }
      else if (kind === 'par')
      {
        const branches = act.slice(1);
        const owned = new Map();
        branches.forEach((branch, i) =>
        {
          for (const name of actsChannels(branch.slice(1)))
          {
            if (!owned.has(name)) owned.set(name, []);
            if (!owned.get(name).includes(i)) owned.get(name).push(i);
          }
        });
        const clocks = branches.map(() => new Map(clock));
        const running = branches.map((branch, i) =>
        {
          const mine = new Map();
          for (const [name, users] of owned)
          {
            if (!users.includes(i)) continue;
            if (ends.has(name))
            {
              mine.set(name, ends.get(name));
              ends.delete(name);
            }
            else if (channels.has(name))
            {
              mine.set(name, [channels.get(name), users.indexOf(i)]);
            }
          }
          return runProcess(
            branch.slice(1),
            new Map(env),
            mine,
            new SplitMix64(
              shake ^ ((BigInt(i + 1) * 0x9e3779b97f4a7c15n) & MASK64),
            ),
            branch,
            clocks[i],
          );
        });
        const settled = await Promise.allSettled(running);
        for (const child of clocks) merge(clock, child);
        bump(clock, me);
        const rejected = settled.find(s => s.status === 'rejected');
        if (rejected !== undefined) throw rejected.reason;
        // A failed branch fails the process that ran the par.
        if (settled.some(s => s.value === 'failed')) return 'failed';
      }
      else if (kind === 'expect')
      {
        const name = String(act[1]);
        const actual = env.get(name),
          wanted = constant(act[2]);
        if (
          actual === undefined ||
          actual === null ||
          compareValues(actual, wanted) !== 0
        )
        {
          failures.push(
            `expect ${name} = ${render(concealed(wanted))} failed: ${name} is ${render(concealed(actual))}`,
          );
          return 'failed';
        }
      }
    }
    if (crashesAt(identity, acts.length)) return 'failed';
    return 'done';
  };

  const outcome = await runProcess(
    body,
    new Map(),
    new Map(),
    new SplitMix64(shake),
  );
  for (const channel of channels.values())
    if (channel instanceof NetScenarioChannel) await channel.close();
  for (const box of mailboxes.values()) await box.close();
  if (failures.length)
    return [
      title,
      failures[0] + (victim !== null ? ' (with a process crashed)' : ''),
    ];
  if (outcome === 'failed' && victim === null)
    return [title, 'a process failed'];
  const final =
    model.abstract !== null ? await model.abstract(symbols, state) : null;
  if (
    !(await linearizesHistory(model, symbols, history, expected, final, state))
  )
  {
    const observed = [...history]
      .sort((a, b) => a[3] - b[3])
      .map(
        ([c, args, r]) =>
          `${c.name}(${args.map(x => render(concealed(x))).join(', ')}) returned ${render(concealed(r))}`,
      )
      .join('; ');
    return [
      title,
      `the calls are not ${CONSISTENT[model.consistency]} with the model (${observed})`,
    ];
  }
  return [title, null];
}

/**
 * Whether call a returned before call b began, as far as messages tell: a's
 * return clock is at or below b's call clock everywhere.
 */
function happenedBefore(a, b)
{
  for (const [p, n] of a[7]) if ((b[6].get(p) ?? 0) < n) return false;
  return true;
}

/**
 * A Wing-Gong search over the scenario's calls, memoized on the calls done
 * and the state. Each call is [command, args, result, called, returned,
 * process, call clock, return clock]. Linearizable: next, a call no pending
 * call returned before (real time). Sequential: next, a call every call that
 * happened before it (its process's order, and messages) is done. Causal:
 * each process's results from an order of what happened before them.
 * Eventual: no results, only the final state.
 */
async function linearizesHistory(
  model,
  symbols,
  history,
  expected,
  final,
  state,
)
{
  const mode = model.consistency;
  const count = history.length;
  const before = (j, i) =>
    mode === 'linearizable'
      ? history[j][4] < history[i][3]
      : happenedBefore(history[j], history[i]);
  const bit = i => 1n << BigInt(i);
  const search = async (members, checked, judgeFinal) =>
  {
    const seen = new Set();
    let full = 0n;
    for (const i of members) full |= bit(i);
    const visit = async (done, modelState) =>
    {
      const key = `${done}|${render(modelState)}`;
      if (seen.has(key)) return false;
      seen.add(key);
      if (done === full)
      {
        if (!judgeFinal) return true;
        if (final !== null && compareValues(final, modelState) !== 0)
          return false;
        for (const [kind, invariant] of model.invariants)
          if (
            !(await invariant(symbols, kind === 'model' ? modelState : state))
          )
            return false;
        return true;
      }
      for (const i of members)
      {
        if (done & bit(i)) continue;
        if (members.some(j => j !== i && !(done & bit(j)) && before(j, i)))
          continue;
        const [command, args, result] = history[i];
        let after, wanted;
        try
        {
          [after, wanted] = await stepModel(command, symbols, args, modelState);
        }
        catch (error)
        {
          if (error instanceof Invalid) continue;
          throw error;
        }
        if (
          checked.has(i) &&
          !command.unit &&
          compareValues(result, wanted) !== 0
        )
          continue;
        if (await visit(done | bit(i), after)) return true;
      }
      return false;
    };
    return visit(0n, expected);
  };
  const everything = history.map((_, i) => i);
  if (mode === 'causal')
  {
    for (const process of new Set(history.map(h => h[5])))
    {
      const own = everything.filter(i => history[i][5] === process);
      const seenBy = everything.filter(
        j =>
          own.includes(j) ||
          own.some(i => i !== j && happenedBefore(history[j], history[i])),
      );
      if (!(await search(seenBy, new Set(own), false))) return false;
    }
    return true;
  }
  return search(
    everything,
    mode === 'eventual' ? new Set() : new Set(everything),
    true,
  );
}

/** Runs a scenario on many schedules; a failure throws an Error. */
export async function checkScenarioAsync(model, spec, options = {})
{
  const {runs = 30} = options;
  let seed = options.seed;
  if (seed === undefined || seed === null)
    seed = BigInt(globalThis.process?.env?.LAWSPEC_SEED ?? '0');
  const random = new SplitMix64(BigInt(seed) ^ 0x2545f4914f6cdd1dn);
  for (let r = 0; r < runs; r++)
  {
    // Every third run crashes one process of a par at a random point, and
    // every third other one sends each channel over a faulty network.
    const [title, failure] = await runScenario(
      model,
      spec,
      random.next(),
      r % 3 === 2,
      r % 3 === 1,
    );
    if (failure !== null)
      throw new Error(`scenario ${title} fails: ${failure}`);
  }
}

// Sessions: the runtime behind the typed channel ends generated for
// implementation code (src/lawspec_sessions.*, see LawSpec.Sessions). A
// channel carries values both ways between its two ends, side 0 (a
// protocol's first end) and side 1 (its second). Generated ends talk to a
// channel only through send(side, value), receive(side) and
// receiveNow(side), so a networked transport can stand in for it.

const SPENT_END =
  'this end was already used; use the end its last step returned';

/**
 * A receive whose other end gave up: its process failed, or it called
 * abandon(). Catch it to handle the failure (or else); otherwise this
 * process fails too.
 */
export class PeerFailed extends Error
{
  constructor(
    message = 'the other end gave up the conversation (its process failed or abandoned it)',
  )
  {
    super(message);
    this.name = 'PeerFailed';
  }
}

const ABANDONED = Symbol('abandoned');

/** An in-process channel: one queue per direction; a receive awaits a send. */
export class SessionChannel
{
  #queues = [[], []];
  #waiters = [[], []];

  /** Sends a value from the given side to the other side. */
  send(side, value)
  {
    const to = 1 - side;
    const waiter = this.#waiters[to].shift();
    if (waiter !== undefined) waiter(value);
    else this.#queues[to].push(value);
  }

  /**
   * Resolves to the next value sent to the given side, waiting for it;
   * rejects with PeerFailed once the other side has given up and nothing
   * is left.
   */
  receive(side)
  {
    const take = value =>
    {
      if (value !== ABANDONED) return value;
      this.#queues[side].unshift(ABANDONED);
      throw new PeerFailed();
    };
    if (this.#queues[side].length)
    {
      try
      {
        return Promise.resolve(take(this.#queues[side].shift()));
      }
      catch (error)
      {
        return Promise.reject(error);
      }
    }
    return new Promise(resolve => this.#waiters[side].push(resolve)).then(take);
  }

  /** The next value already sent to the given side, without waiting. */
  receiveNow(side)
  {
    if (!this.#queues[side].length)
      throw new Error(
        'nothing has been sent to this end yet; await receive() instead',
      );
    const value = this.#queues[side].shift();
    if (value === ABANDONED)
    {
      this.#queues[side].unshift(ABANDONED);
      throw new PeerFailed();
    }
    return value;
  }

  /** side gives up: the other side's receives fail after the values already sent. */
  abandon(side)
  {
    this.send(side, ABANDONED);
  }
}

/** A fresh in-process channel. */
export function channel()
{
  return new SessionChannel();
}

/**
 * One end of a channel at one step of a protocol. Each end is used once:
 * its send or receive returns the end for the next step.
 *
 * Using an end exactly once is what makes a session follow its protocol; with
 * channels joined in a tree, scenarios are deadlock-free by construction.
 * ref:DEC-sessions-by-construction ref:caires-pfenning-session-types
 * ref:wadler-propositions-as-sessions
 */
export class SessionEnd
{
  #channel;
  #side;
  #used = false;

  constructor(channel, side)
  {
    this.#channel = channel;
    this.#side = side;
  }

  /** Marks this end used, giving its channel and side. */
  use()
  {
    if (this.#used) throw new Error(SPENT_END);
    this.#used = true;
    return [this.#channel, this.#side];
  }

  /**
   * Gives up the conversation: the other end's receives fail with
   * PeerFailed once it has received what was already sent.
   */
  abandon()
  {
    const [channel, side] = this.use();
    channel.abandon(side);
  }

  /** A failed process gives up the ends it was given, used or not. */
  _giveUp()
  {
    this.#channel.abandon(this.#side);
  }
}

/** A value to send: an end sent over a channel moves to the receiver. */
function sendable(value)
{
  if (!(value instanceof SessionEnd)) return value;
  const [channel, side] = value.use();
  return new value.constructor(channel, side);
}

/** Sends value on end, returning the next end, an instance of Next. */
export function sendOn(end, value, Next)
{
  const [channel, side] = end.use();
  channel.send(side, sendable(value));
  return new Next(channel, side);
}

/** Resolves to [value, next end] once the other end has sent the value. */
export async function receiveOn(end, Next)
{
  const [channel, side] = end.use();
  const value = await channel.receive(side);
  return [value, new Next(channel, side)];
}

/** [value, next end] for a value already sent; throws if none was sent yet. */
export function receiveNowOn(end, Next)
{
  const [channel, side] = end.use();
  return [channel.receiveNow(side), new Next(channel, side)];
}

/** A new channel's two ends, of the protocol's First and Second start classes. */
export function openSession(First, Second, transport = channel())
{
  return [new First(transport, 0), new Second(transport, 1)];
}

/**
 * Starts fn(...args) as its own process. join() resolves to its result or
 * rejects with its error; a failure not joined is not reported.
 */
export function spawn(fn, ...args)
{
  const result = Promise.resolve().then(() => fn(...args));
  // A failed process gives up the channel ends it was given.
  result.catch(() =>
  {
    for (const arg of args) if (arg instanceof SessionEnd) arg._giveUp();
  });
  return Object.freeze({join: () => result});
}

/** Runs async functions at once; resolves to their results, or rejects with the first failure. */
export function par(...fns)
{
  return Promise.all(fns.map(fn => Promise.resolve().then(fn)));
}

// Distribution. Values cross the network in a canonical binary encoding
// driven by their type descriptor (the same descriptors as generation), so
// no tags are sent and every target writes the same bytes:
//   int: zigzag LEB128 of the integer (any size)      bool: 0 or 1
//   text, bytes: LEB128 length, then UTF-8 or raw     unit: nothing
//   list: LEB128 count, then items                     maybe: 0, or 1 then the value
//   either: 0 then left, or 1 then right               data: LEB128 constructor index, then fields
// A node sends frames over a Transport (in memory, TCP or HTTP): kind,
// entity name, the sender's address, an id and a payload. Everything that
// waits on the network returns a Promise.

/** Bytes that are not an encoding of a value of the expected type. */
export class WireError extends Error
{
  constructor(message)
  {
    super(message);
    this.name = 'WireError';
  }
}

/** A node could not be reached, or did not answer in time. */
export class Unreachable extends Error
{
  constructor(message)
  {
    super(message);
    this.name = 'Unreachable';
  }
}

const UTF8 = new TextEncoder();
const STRICT_UTF8 = new TextDecoder('utf-8', {fatal: true});

function putVarint(out, n)
{
  for (;;)
  {
    const byte = Number(n & 0x7fn);
    n >>= 7n;
    if (n) out.push(byte | 0x80);
    else
    {
      out.push(byte);
      return;
    }
  }
}

function getVarint(buf, pos)
{
  let result = 0n,
    shift = 0n;
  for (;;)
  {
    if (pos >= buf.length)
      throw new WireError('the bytes end in the middle of a value');
    const byte = buf[pos++];
    result |= BigInt(byte & 0x7f) << shift;
    if (byte < 0x80) return [result, pos];
    shift += 7n;
  }
}

const asBig = v =>
  typeof v === 'number' && Number.isInteger(v) ? BigInt(v) : v;

function wirePut(values, d, v, out)
{
  d = values.resolve(d);
  switch (d[0])
  {
    case 'int':
    {
      v = asBig(v);
      const lo = d[2],
        hi = d[3];
      if (
        typeof v !== 'bigint' ||
        (lo !== null && lo !== undefined && v < lo) ||
        (hi !== null && hi !== undefined && v > hi)
      )
        throw new WireError(`${render(v)} is not a ${d[1]}`);
      putVarint(out, v >= 0n ? v * 2n : -v * 2n - 1n);
      return;
    }
    case 'bool':
      out.push(v ? 1 : 0);
      return;
    case 'text':
    case 'end':
    case 'bytes':
    {
      const raw = d[0] === 'bytes' ? v : UTF8.encode(v);
      putVarint(out, BigInt(raw.length));
      for (const b of raw) out.push(b);
      return;
    }
    case 'unit':
      return;
    case 'list':
      putVarint(out, BigInt(v.length));
      for (const item of v) wirePut(values, d[1], item, out);
      return;
    case 'maybe':
      if (v.tag.endsWith('Absent')) out.push(0);
      else
      {
        out.push(1);
        wirePut(values, d[1], v.fields[0], out);
      }
      return;
    case 'either':
    {
      const left = v.tag.endsWith('Left');
      out.push(left ? 0 : 1);
      wirePut(values, left ? d[1] : d[2], v.fields[0], out);
      return;
    }
    case 'data':
    {
      const ctors = d.slice(2);
      const index = ctors.findIndex(c => String(c[1]) === v.tag);
      if (index < 0)
        throw new WireError(`${v.tag} is not a constructor of ${d[1]}`);
      putVarint(out, BigInt(index));
      ctors[index]
        .slice(2)
        .forEach((fd, i) => wirePut(values, fd, v.fields[i], out));
      return;
    }
  }
  throw new WireError('unknown descriptor ' + render(d));
}

function wireGet(values, d, buf, pos)
{
  d = values.resolve(d);
  switch (d[0])
  {
    case 'int':
    {
      let z;
      [z, pos] = getVarint(buf, pos);
      const v = z % 2n === 0n ? z / 2n : -(z + 1n) / 2n;
      const lo = d[2],
        hi = d[3];
      if (
        (lo !== null && lo !== undefined && v < lo) ||
        (hi !== null && hi !== undefined && v > hi)
      )
        throw new WireError(`${v} is out of range for ${d[1]}`);
      return [v, pos];
    }
    case 'bool':
      if (pos >= buf.length || buf[pos] > 1) throw new WireError('not a Bool');
      return [buf[pos] === 1, pos + 1];
    case 'text':
    case 'end':
    case 'bytes':
    {
      let n;
      [n, pos] = getVarint(buf, pos);
      const end = pos + Number(n);
      if (end > buf.length)
        throw new WireError('the bytes end in the middle of a value');
      const raw = buf.slice(pos, end);
      if (d[0] === 'bytes') return [raw, end];
      try
      {
        return [STRICT_UTF8.decode(raw), end];
      }
      catch
      {
        throw new WireError('text that is not UTF-8');
      }
    }
    case 'unit':
      return [UNIT, pos];
    case 'list':
    {
      let n;
      [n, pos] = getVarint(buf, pos);
      const items = [];
      for (let i = 0n; i < n; i++)
      {
        let item;
        [item, pos] = wireGet(values, d[1], buf, pos);
        items.push(item);
      }
      return [items, pos];
    }
    case 'maybe':
    case 'either':
    {
      if (pos >= buf.length || buf[pos] > 1)
        throw new WireError(`not a ${d[0] === 'maybe' ? 'Maybe' : 'Either'}`);
      const which = buf[pos++];
      if (d[0] === 'maybe')
      {
        if (which === 0) return [new DataValue('Maybe::Absent', []), pos];
        const [v, next] = wireGet(values, d[1], buf, pos);
        return [new DataValue('Maybe::Present', [v]), next];
      }
      const [v, next] = wireGet(values, which === 0 ? d[1] : d[2], buf, pos);
      return [
        new DataValue(which === 0 ? 'Either::Left' : 'Either::Right', [v]),
        next,
      ];
    }
    case 'data':
    {
      let index;
      [index, pos] = getVarint(buf, pos);
      const ctors = d.slice(2);
      if (index >= BigInt(ctors.length))
        throw new WireError(`no constructor ${index} in ${d[1]}`);
      const fields = [];
      for (const fd of ctors[Number(index)].slice(2))
      {
        let v;
        [v, pos] = wireGet(values, fd, buf, pos);
        fields.push(v);
      }
      return [new DataValue(String(ctors[Number(index)][1]), fields), pos];
    }
  }
  throw new WireError('unknown descriptor ' + render(d));
}

/**
 * The value's canonical bytes.
 *
 * Every target encodes a value to the same bytes, so nodes written in different
 * languages talk to each other. ref:DEC-distribution-canonical-wire
 */
export function wireEncode(values, d, v)
{
  const out = [];
  wirePut(values, d, v, out);
  return Uint8Array.from(out);
}

/** The value encoded by exactly these bytes. */
export function wireDecode(values, d, data)
{
  const [v, pos] = wireGet(values, d, data, 0);
  if (pos !== data.length) throw new WireError('extra bytes after the value');
  return v;
}

const hex = bytes =>
  Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');

/** count values generated from one seed, encoded, in hexadecimal. */
export function wireEncoded(text, seed, size, count)
{
  const [values, d] = valuesFrom(text);
  const random = new SplitMix64(BigInt(seed));
  return Array.from({length: Number(count)}, () =>
    hex(wireEncode(values, d, values.generate(d, random, size))),
  );
}

// LawSpec's own search over a law's inputs (see LawSpec.Search). The
// failure database keeps a failing case's inputs in the wire encoding, under
// LAWSPEC_FAILURES/inputs, and they are replayed before the law's next
// generated cases. `target maximize` climbs: it generates inputs from seeds,
// keeps the best-scoring case, and moves its integers (one step, doubling,
// halving the distance to a bound), keeping the best move while the score
// rises and drawing afresh when it does not, checking the law on every case
// it tries (at most 400).
function searchFile(law)
{
  const directory = globalThis.process?.env?.LAWSPEC_FAILURES;
  if (!directory) return null;
  const path = nodeModule('node:path');
  return path.join(
    directory,
    'inputs',
    law.replace(/[^A-Za-z0-9_-]/g, '_') + '.json',
  );
}

// Reach: how many generated cases satisfied each guard of a law's claim
// (docs/reference/refinements.md, "Guards and reach"). A generated test
// passes each guard's value through reach, which counts it and returns it
// unchanged, so a guard, and any adapter it calls, is evaluated exactly once.
// The counts of each law are written when the process exits, as one JSON
// file under LAWSPEC_STATS, which lawspec test reads. Example tests are not
// generated cases and are not counted.
const reachCounts = new Map();

function writeReach()
{
  const directory = globalThis.process.env.LAWSPEC_STATS;
  try
  {
    const fs = nodeModule('node:fs');
    fs.mkdirSync(directory, {recursive: true});
    for (const [law, sites] of reachCounts)
    {
      const safe = law.replace(/[^A-Za-z0-9_-]/g, '_');
      fs.writeFileSync(
        nodeModule('node:path').join(
          directory,
          `reach_${safe}_${globalThis.process.pid}.json`,
        ),
        JSON.stringify({law, reach: sites}),
      );
    }
  }
  catch
  {
    // Statistics are a convenience; a run never fails for want of them.
  }
}

export function reach(law, site, held, generated)
{
  if (!generated || !globalThis.process?.env?.LAWSPEC_STATS) return held;
  if (reachCounts.size === 0) globalThis.process.once('exit', writeReach);
  const sites = reachCounts.get(law) ?? [];
  reachCounts.set(law, sites);
  while (sites.length <= site) sites.push({evaluated: 0, held: 0});
  sites[site].evaluated += 1;
  if (held) sites[site].held += 1;
  return held;
}

export function searchRemember(law, descriptors, values)
{
  const file = searchFile(law);
  if (file === null) return;
  let inputs;
  try
  {
    inputs = descriptors.map((text, i) =>
    {
      const [table, d] = valuesFrom(text);
      return hex(wireEncode(table, d, values[i]));
    });
  }
  catch
  {
    return;
  }
  const fs = nodeModule('node:fs');
  fs.mkdirSync(nodeModule('node:path').dirname(file), {recursive: true});
  fs.writeFileSync(file, JSON.stringify({law, inputs}));
}

export async function searchReplay(law, descriptors, check)
{
  const file = searchFile(law);
  const fs = file === null ? null : nodeModule('node:fs');
  if (file === null || !fs.existsSync(file)) return;
  let values = [];
  try
  {
    const entry = JSON.parse(fs.readFileSync(file, 'utf8'));
    values = descriptors.map((text, i) =>
    {
      const [table, d] = valuesFrom(text);
      const bytes = Uint8Array.from(
        (entry.inputs[i] ?? '').match(/../g) ?? [],
        b => parseInt(b, 16),
      );
      return wireDecode(table, d, bytes);
    });
  }
  catch
  {
    values = [];
  }
  if (values.length === descriptors.length)
  {
    console.log(
      `${law}: replaying the failing inputs kept in .lawspec/failures`,
    );
    await check(values);
  }
  fs.rmSync(file, {force: true});
}

// The kept-values store (docs/reference/cli.md, "Kept values"). A run that
// draws a case holding a value of a restricted type records the case's inputs
// in the wire encoding under .lawspec/found, in a file named by a hash of
// the definitions its inputs reach, so a changed restriction makes the old
// values unreachable. A later run replays them as extra cases of the law
// after checking each against the current definitions; one that no longer
// meets them is dropped. A spec is "KEY CAP TAG...": the cap is how many
// values a key keeps (0 keeps none), the tags are the constructors of the
// restricted types.
const keptRecorded = new Set();
const keptSpecs = new Map();

function keptSpec(text)
{
  let spec = keptSpecs.get(text);
  if (spec === undefined)
  {
    const [key, cap, ...tags] = text.split(' ');
    spec = {key, cap: Number(cap), tags: new Set(tags)};
    keptSpecs.set(text, spec);
  }
  return spec;
}

function keptFile(key)
{
  const env = globalThis.process?.env;
  // Outside Node (a browser, Learn's in-memory harness) there is no store.
  const builtin = globalThis.process?.getBuiltinModule;
  const path = builtin ? nodeModule('node:path') : undefined;
  const fs = builtin ? nodeModule('node:fs') : undefined;
  if (!path || !fs || !globalThis.process?.cwd) return null;
  let directory = env?.LAWSPEC_FOUND;
  if (!directory)
  {
    // Without the variable: .lawspec/found beside the nearest lawspec.edn
    // above the working directory, or no store.
    let here = path.resolve(globalThis.process?.cwd?.() ?? '.');
    while (!fs.existsSync(path.join(here, 'lawspec.edn')))
    {
      const parent = path.dirname(here);
      if (parent === here) return null;
      here = parent;
    }
    directory = path.join(here, '.lawspec', 'found');
  }
  return directory ? path.join(directory, `${key}.json`) : null;
}

function keptRead(file)
{
  try
  {
    const entries = JSON.parse(
      nodeModule('node:fs').readFileSync(file, 'utf8'),
    );
    return entries.values.filter(
      entry => Array.isArray(entry.inputs) && Number.isInteger(entry.used),
    );
  }
  catch
  {
    return [];
  }
}

// Merge into what is on disk now, since another target's run may have
// written since this one read: write a temporary file, then rename it.
function keptUpdate(file, key, cap, change)
{
  const fs = nodeModule('node:fs');
  const path = nodeModule('node:path');
  const entries = change(keptRead(file)).slice(-cap);
  const directory = path.dirname(file);
  if (!fs.existsSync(directory))
  {
    fs.mkdirSync(directory, {recursive: true});
    fs.writeFileSync(path.join(directory, '.gitignore'), '*\n');
  }
  const temporary = `${file}.${globalThis.process.pid}.tmp`;
  fs.writeFileSync(temporary, JSON.stringify({key, values: entries}) + '\n');
  fs.renameSync(temporary, file);
}

function keptHolds(value, tags)
{
  if (Array.isArray(value)) return value.some(item => keptHolds(item, tags));
  if (value instanceof DataValue)
    return (
      tags.has(value.tag) || value.fields.some(item => keptHolds(item, tags))
    );
  return false;
}

export function keptRecord(text, descriptors, values)
{
  if (keptRecorded.has(text)) return;
  const spec = keptSpec(text);
  const file = spec.cap > 0 ? keptFile(spec.key) : null;
  if (file === null)
  {
    keptRecorded.add(text);
    return;
  }
  if (!values.some(value => keptHolds(value, spec.tags))) return;
  keptRecorded.add(text);
  try
  {
    const inputs = descriptors.map((descriptor, i) =>
    {
      const [table, d] = valuesFrom(descriptor);
      return hex(wireEncode(table, d, values[i]));
    });
    keptUpdate(file, spec.key, spec.cap, entries =>
    {
      const same = entries.find(entry => entry.inputs.join() === inputs.join());
      return [
        ...entries.filter(entry => entry !== same),
        same ?? {inputs, used: 0},
      ];
    });
  }
  catch
  {
    // A value the wire cannot encode is not kept.
  }
}

export async function keptReplay(
  law,
  text,
  descriptors,
  schema,
  references,
  bits,
  check,
)
{
  const spec = keptSpec(text);
  const file = spec.cap > 0 ? keptFile(spec.key) : null;
  if (file === null) return;
  const dropped = new Set();
  const used = new Set();
  try
  {
    for (const entry of keptRead(file).slice(-spec.cap))
    {
      let values;
      try
      {
        values = descriptors.map((descriptor, i) =>
        {
          const [table, d] = valuesFrom(descriptor);
          const bytes = Uint8Array.from(
            (entry.inputs[i] ?? '').match(/../g) ?? [],
            b => parseInt(b, 16),
          );
          const value = wireDecode(table, d, bytes);
          schema.validate(references[i], value, bits, new Map());
          return value;
        });
      }
      catch
      {
        dropped.add(entry.inputs.join());
        continue;
      }
      // A case that fails the law counts as used: the update below runs as
      // the failure passes through.
      used.add(entry.inputs.join());
      if ((await check(values)) === null)
      {
        used.delete(entry.inputs.join());
        dropped.add(entry.inputs.join());
      }
    }
  }
  finally
  {
    if (dropped.size !== 0 || used.size !== 0)
      keptUpdate(file, spec.key, spec.cap, entries =>
        entries
          .filter(entry => !dropped.has(entry.inputs.join()))
          .map(entry =>
            used.has(entry.inputs.join())
              ? {...entry, used: entry.used + 1}
              : entry,
          ),
      );
  }
  if (used.size !== 0)
    console.log(
      `${law}: ran ${used.size} kept value(s) found by earlier runs in .lawspec/found`,
    );
}

// Each value with one integer moved, wherever it sits in the value.
function searchMoves(table, d, v)
{
  d = table.resolve(d);
  switch (d[0])
  {
    case 'int':
    {
      const [lo, hi] = table.bounds(d);
      const x = asBig(v);
      const out = [
        x + 1n,
        x - 1n,
        x * 2n,
        x / 2n,
        x + (hi - x) / 2n,
        x - (x - lo) / 2n,
      ];
      return [...new Set(out.filter(y => y >= lo && y <= hi && y !== x))];
    }
    case 'list':
      return v.flatMap((item, i) =>
        searchMoves(table, d[1], item).map(m =>
          v.map((old, j) => (j === i ? m : old)),
        ),
      );
    case 'maybe':
      return v.tag === 'Maybe::Present'
        ? searchMoves(table, d[1], v.fields[0]).map(
            m => new DataValue(v.tag, [m]),
          )
        : [];
    case 'either':
      return searchMoves(
        table,
        v.tag === 'Either::Left' ? d[1] : d[2],
        v.fields[0],
      ).map(m => new DataValue(v.tag, [m]));
    case 'data':
    {
      const ctor = d.slice(2).find(c => String(c[1]) === v.tag);
      if (!ctor) return [];
      return ctor.slice(2).flatMap((fd, i) =>
        searchMoves(table, fd, v.fields[i]).map(
          m =>
            new DataValue(
              v.tag,
              v.fields.map((old, j) => (j === i ? m : old)),
            ),
        ),
      );
    }
    default:
      return [];
  }
}

export async function searchClimb(law, descriptors, check)
{
  const tables = descriptors.map(valuesFrom);
  const base = BigInt(globalThis.process?.env?.LAWSPEC_SEED ?? '0');
  const generate = seed =>
  {
    const random = new SplitMix64(seed);
    return tables.map(([table, d]) => table.generate(d, random, 8));
  };
  let best = null;
  let tried = 0;
  const attempt = async values =>
  {
    if (tried >= 400) return false;
    tried += 1;
    let score;
    try
    {
      score = await check(values);
    }
    catch (error)
    {
      searchRemember(law, descriptors, values);
      throw error;
    }
    if (score === null || score === undefined) return false;
    score = Number(score);
    if (best !== null && !(score > best.score)) return false;
    best = {score, values};
    return true;
  };
  for (let k = 0n; k < 10n; k++) await attempt(generate(base + k));
  for (let step = 0; step < 60 && tried < 400; step++)
  {
    let rose = false;
    if (best !== null)
    {
      const moves = best.values.flatMap((v, i) =>
        searchMoves(tables[i][0], tables[i][1], v).map(m =>
          best.values.map((old, j) => (j === i ? m : old)),
        ),
      );
      // Steepest ascent: every move is tried, and the best one kept.
      for (const candidate of moves.slice(0, 24))
        if (await attempt(candidate)) rose = true;
    }
    if (!rose) await attempt(generate(base + 1000n + BigInt(step)));
  }
  console.log(
    `${law}: targeted search tried ${tried} case(s)` +
      (best === null ? '' : `; best score ${best.score}`),
  );
}

/** Whether count generated values decode to themselves. */
export function wireRoundTrips(text, seed, size, count)
{
  const [values, d] = valuesFrom(text);
  const random = new SplitMix64(BigInt(seed));
  for (let i = 0; i < Number(count); i++)
  {
    const v = values.generate(d, random, size);
    if (render(wireDecode(values, d, wireEncode(values, d, v))) !== render(v))
      return false;
  }
  return true;
}

const NO_TYPES = new Values(new Map());
const D_TEXT = ['text'];
const D_ID = ['int', 'UInt64', 0n, null];
const D_SEQ = ['int', 'Int64', null, null];
const FRAME = [D_TEXT, D_TEXT, D_TEXT, D_ID, ['bytes']];

function concatBytes(...parts)
{
  const total = parts.reduce((n, p) => n + p.length, 0);
  const out = new Uint8Array(total);
  let at = 0;
  for (const p of parts)
  {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

function frameEncode(kind, to, source, ident, payload)
{
  const out = [];
  [kind, to, source, BigInt(ident), payload].forEach((v, i) =>
    wirePut(NO_TYPES, FRAME[i], v, out),
  );
  return Uint8Array.from(out);
}

function frameDecode(data)
{
  let pos = 0;
  const fields = FRAME.map(d =>
  {
    let v;
    [v, pos] = wireGet(NO_TYPES, d, data, pos);
    return v;
  });
  if (pos !== data.length) throw new WireError('extra bytes after a frame');
  return fields;
}

/** 'tcp://host:port/name' as ['tcp://host:port', 'name']. */
function splitAddress(address)
{
  const at = address.lastIndexOf('/');
  const node = address.slice(0, at),
    name = address.slice(at + 1);
  if (at < 0 || !node.includes('://'))
    throw new Error(
      `${address} is not an address such as tcp://127.0.0.1:7000/name`,
    );
  return [node, name];
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

/**
 * Moves frames between nodes. start(deliver) begins calling deliver(frame)
 * for every frame that arrives; send(node, frame) sends one to the node at
 * that address, best effort (a Promise, rejecting with Unreachable); close()
 * stops.
 */
export class Transport
{
  address = null;
  start(deliver)
  {
    throw new Error('not implemented');
  }
  async send(node, frame)
  {
    throw new Error('not implemented');
  }
  async close()
  {}
}

/**
 * Nodes in one process, with faults for testing: each frame may be lost or
 * duplicated, and is delayed by up to delay seconds (so frames can overtake
 * each other); partition(...) cuts nodes off until heal().
 */
export class MemoryNetwork
{
  random;
  loss;
  duplicate;
  delay;
  nodes;
  groups;
  recorded;
  /** With record, every record sent is kept in recorded, as the network saw it. */
  constructor({
    seed = 0n,
    loss = 0,
    duplicate = 0,
    delay = 0,
    record = false,
  } = {})
  {
    this.random = new SplitMix64(BigInt(seed));
    this.loss = loss;
    this.duplicate = duplicate;
    this.delay = delay;
    this.nodes = new Map();
    this.groups = null;
    this.recorded = record ? [] : null;
  }
  transport(name)
  {
    return new MemoryTransport(this, 'mem://' + name);
  }
  /**
   * A transport whose node skips the handshake and sends frames in the
   * clear: for tests of the frame layer only. Only an in-memory network
   * makes one, and no configuration selects it.
   */
  insecureTransportForTests(name)
  {
    return new InsecureMemoryTransport(this, 'mem://' + name);
  }
  /** Only nodes named in the same group reach each other. */
  partition(...groups)
  {
    this.groups = groups.map(g => new Set(g.map(n => 'mem://' + n)));
  }
  heal()
  {
    this.groups = null;
  }
  chance(p)
  {
    return p > 0 && Number(this.random.below(1n << 30n)) < p * 2 ** 30;
  }
  async send(source, node, frame)
  {
    if (this.recorded !== null) this.recorded.push(Uint8Array.from(frame));
    const deliver = this.nodes.get(node);
    if (deliver === undefined) throw new Unreachable(`no node at ${node}`);
    if (
      this.groups !== null &&
      !this.groups.some(g => g.has(source) && g.has(node))
    )
      return;
    if (this.chance(this.loss)) return;
    const copies = this.chance(this.duplicate) ? 2 : 1;
    for (let i = 0; i < copies; i++)
    {
      const wait = Number(this.random.below(1001n)) * this.delay;
      setTimeout(() => deliver(frame), wait);
    }
  }
}

class MemoryTransport extends Transport
{
  network;
  constructor(network, address)
  {
    super();
    this.network = network;
    this.address = address;
  }
  start(deliver)
  {
    this.network.nodes.set(this.address, deliver);
  }
  send(node, frame)
  {
    return this.network.send(this.address, node, frame);
  }
  async close()
  {
    this.network.nodes.delete(this.address);
  }
}

/** In memory, without the handshake: tests only. */
export class InsecureMemoryTransport extends MemoryTransport
{}

/**
 * Frames over TCP, each a 4-byte big-endian length then the frame. port 0
 * picks a free port; the address is tcp://host:port. Create one with
 * `await TcpTransport.listen(host, port)`.
 */
export class TcpTransport extends Transport
{
  net;
  deliver;
  connections;
  sockets;
  server;
  static async listen(host = '127.0.0.1', port = 0)
  {
    const net = await import('node:net');
    const transport = new TcpTransport();
    transport.net = net;
    transport.deliver = null;
    transport.connections = new Map();
    transport.sockets = new Set();
    transport.server = net.createServer(socket => transport.read(socket));
    await new Promise((resolve, reject) =>
    {
      transport.server.once('error', reject);
      transport.server.listen(port, host, resolve);
    });
    transport.address = `tcp://${host}:${transport.server.address().port}`;
    return transport;
  }
  read(socket)
  {
    this.sockets.add(socket);
    let buffer = new Uint8Array(0);
    socket.on('data', chunk =>
    {
      buffer = concatBytes(buffer, chunk);
      while (buffer.length >= 4)
      {
        const n = new DataView(buffer.buffer, buffer.byteOffset, 4).getUint32(
          0,
        );
        if (buffer.length < 4 + n) break;
        const frame = buffer.slice(4, 4 + n);
        buffer = buffer.slice(4 + n);
        if (this.deliver !== null) this.deliver(frame);
      }
    });
    socket.on('error', () =>
    {});
    socket.on('close', () => this.sockets.delete(socket));
  }
  start(deliver)
  {
    this.deliver = deliver;
  }
  connect(node)
  {
    let pending = this.connections.get(node);
    if (pending === undefined)
    {
      const rest = node.slice('tcp://'.length);
      const at = rest.lastIndexOf(':');
      pending = new Promise((resolve, reject) =>
      {
        const socket = this.net.createConnection({
          host: rest.slice(0, at),
          port: Number(rest.slice(at + 1)),
        });
        const timer = setTimeout(() =>
        {
          socket.destroy();
          reject(
            new Unreachable(`cannot reach ${node}: no connection in time`),
          );
        }, 5000);
        timer.unref?.();
        socket.once('connect', () =>
        {
          clearTimeout(timer);
          this.sockets.add(socket);
          resolve(socket);
        });
        socket.on('error', error =>
        {
          clearTimeout(timer);
          this.connections.delete(node);
          reject(new Unreachable(`cannot reach ${node}: ${error.message}`));
        });
        socket.on('close', () => this.connections.delete(node));
      });
      pending.catch(() =>
      {});
      this.connections.set(node, pending);
    }
    return pending;
  }
  async send(node, frame)
  {
    const header = new Uint8Array(4);
    new DataView(header.buffer).setUint32(0, frame.length);
    const socket = await this.connect(node);
    socket.write(concatBytes(header, frame));
  }
  async close()
  {
    for (const socket of this.sockets) socket.destroy();
    await new Promise(resolve => this.server.close(() => resolve()));
  }
}

/**
 * Frames as HTTP POST bodies to /lawspec; the address is http://host:port.
 * Create one with `await HttpTransport.listen(host, port)`.
 */
export class HttpTransport extends Transport
{
  http;
  deliver;
  agent;
  server;
  static async listen(host = '127.0.0.1', port = 0)
  {
    const http = await import('node:http');
    const transport = new HttpTransport();
    transport.http = http;
    transport.deliver = null;
    transport.agent = new http.Agent({keepAlive: true});
    transport.server = http.createServer((request, response) =>
    {
      const chunks = [];
      request.on('data', chunk => chunks.push(chunk));
      request.on('end', () =>
      {
        const ok = request.method === 'POST' && request.url === '/lawspec';
        response.writeHead(ok ? 204 : 404);
        response.end();
        if (ok && transport.deliver !== null)
          transport.deliver(new Uint8Array(concatBytes(...chunks)));
      });
    });
    await new Promise((resolve, reject) =>
    {
      transport.server.once('error', reject);
      transport.server.listen(port, host, resolve);
    });
    transport.address = `http://${host}:${transport.server.address().port}`;
    return transport;
  }
  start(deliver)
  {
    this.deliver = deliver;
  }
  send(node, frame)
  {
    return new Promise((resolve, reject) =>
    {
      const request = this.http.request(
        node + '/lawspec',
        {
          method: 'POST',
          agent: this.agent,
          timeout: 5000,
          headers: {
            'Content-Type': 'application/octet-stream',
            'Content-Length': frame.length,
          },
        },
        response =>
        {
          response.resume();
          response.on('end', resolve);
        },
      );
      request.on('timeout', () =>
        request.destroy(new Error('no answer in time')),
      );
      request.on('error', error =>
        reject(new Unreachable(`cannot reach ${node}: ${error.message}`)),
      );
      request.end(frame);
    });
  }
  async close()
  {
    this.agent.destroy();
    this.server.closeAllConnections?.();
    await new Promise(resolve => this.server.close(() => resolve()));
  }
}

// The secure network handler lives in lawspec_network, which the compiler
// writes beside this runtime when a program imports lawspec.network: it needs
// the post-quantum library, which programs without nodes do without. A node loads
// it when it is made (or registerSecureNetwork names a provider).
let secureProvider = null;
let secureProviderLoad = null;

/**
 * provider.layer(node, identity, trusted) makes a node's secure layer:
 * send(peer, frame), a promise, and receive(record), the frame a record
 * carries or null; it may have identity and close().
 */
export function registerSecureNetwork(provider)
{
  secureProvider = provider;
}

function secureNetwork()
{
  if (secureProvider !== null) return Promise.resolve(secureProvider);
  if (secureProviderLoad === null)
  {
    const extension = String(import.meta.url).endsWith('.mjs') ? '.mjs' : '.js';
    secureProviderLoad = import('./lawspec_network' + extension).then(
      module =>
      {
        if (secureProvider === null) secureProvider = module;
        return secureProvider;
      },
      error =>
      {
        secureProviderLoad = null;
        const missing = String(error?.message ?? '').split(' imported from')[0];
        if (
          error?.code === 'ERR_MODULE_NOT_FOUND' &&
          missing.includes('lawspec_network')
        )
        {
          throw new Error(
            'a node needs the secure network handler: add `import lawspec.network` ' +
              'to a unit of the program, so lawspec_network is generated',
            {cause: error},
          );
        }
        throw error;
      },
    );
  }
  return secureProviderLoad;
}

/**
 * A one-time token from the operating system's secure generator: 32 bytes
 * as 64 hexadecimal digits, as SecureRandom's secureToken gives.
 */
export function secureToken()
{
  const random = new Uint8Array(32);
  globalThis.crypto.getRandomValues(random);
  return hex(random);
}

class ReplySlot
{
  promise;
  resolve;
  constructor()
  {
    this.promise = new Promise(resolve =>
    {
      this.resolve = resolve;
    });
  }
}

/**
 * A process's presence on a network: it names local mailboxes, actors,
 * channel ends and definitions, so other nodes can reach them at
 * <node address>/<name>, and it sends to theirs.
 *
 * Order is kept within one channel; a mailbox or an actor call is best
 * effort: a lost call fails with Unreachable after its timeout.
 *
 * Every target's node speaks the same frames, so nodes written in different
 * languages talk to each other. ref:DEC-distribution-canonical-wire
 */
export class Node
{
  transport;
  address;
  entities;
  pending;
  seen;
  ids;
  endpoints;
  identity;
  secure;
  securing;
  closed;
  arrivals;
  /**
   * identity: a NodeIdentity (by default the one lawspec.edn binds, or a
   * fresh one); trusted: the fingerprints of the only peers to talk to (by
   * default any peer, each address keeping the first identity it shows). A
   * transport made for tests only (InsecureMemoryTransport) skips the
   * handshake; no other transport can. The secure layer comes from
   * lawspec_network (import lawspec.network); the identity is set once it is
   * ready (await node.ready()).
   */
  constructor(transport, {identity = null, trusted = null} = {})
  {
    this.transport = transport;
    this.address = transport.address;
    this.closed = false;
    this.identity = null;
    this.secure = null;
    this.securing = null;
    if (!(transport instanceof InsecureMemoryTransport))
    {
      this.securing = secureNetwork().then(provider =>
      {
        this.secure = provider.layer(this, identity, trusted);
        this.identity = this.secure.identity ?? identity;
        if (this.closed) this.secure.close?.();
      });
      this.securing.catch(() =>
      {});
    }
    this.arrivals = Promise.resolve();
    this.entities = new Map();
    this.pending = new Map();
    // Requests already seen, by sender and id, with their reply once sent:
    // a request sent again (lost reply, duplicated frame) is answered again
    // without running twice.
    this.seen = new Map();
    this.ids = 0;
    this.endpoints = new Set();
    transport.start(record => this.arrive(record));
  }
  /** Resolves to this node's identity (null without the handshake) once it can send. */
  async ready()
  {
    if (this.securing !== null) await this.securing;
    return this.identity;
  }
  arrive(record)
  {
    if (this.securing === null)
    {
      this.deliver(record);
      return;
    }
    // In order of arrival, once the secure layer is ready.
    this.arrivals = this.arrivals
      .then(() => this.securing)
      .then(() =>
      {
        const frame = this.secure.receive(record);
        if (frame !== null && frame !== undefined) this.deliver(frame);
      })
      .catch(() =>
      {});
  }
  async transmit(node, frame)
  {
    if (this.securing === null) return this.transport.send(node, frame);
    await this.securing;
    return this.secure.send(node, frame);
  }
  async close()
  {
    this.closed = true;
    if (this.secure !== null) this.secure.close?.();
    for (const endpoint of this.endpoints) endpoint.stop();
    await this.transport.close();
  }
  nextId()
  {
    return ++this.ids;
  }
  async send(address, kind, payload, ident = 0)
  {
    const [node, name] = splitAddress(address);
    await this.transmit(
      node,
      frameEncode(kind, name, this.address, ident, payload),
    );
  }
  /** Passes a frame on to address unchanged, keeping its source. */
  forward(address, kind, source, ident, payload)
  {
    const [node, name] = splitAddress(address);
    this.quietly(
      this.transmit(node, frameEncode(kind, name, source, ident, payload)),
    );
  }
  quietly(promise)
  {
    promise.catch(() =>
    {});
  }
  register(name, entity)
  {
    if (!name || name.includes('/'))
      throw new Error(`${name} is not a name: use letters, digits and dashes`);
    if (this.entities.has(name))
      throw new Error(`${name} is already registered on ${this.address}`);
    this.entities.set(name, entity);
    return `${this.address}/${name}`;
  }
  deliver(frame)
  {
    let kind, to, source, ident, payload;
    try
    {
      [kind, to, source, ident, payload] = frameDecode(frame);
    }
    catch
    {
      return;
    }
    ident = Number(ident);
    if (kind === 'reply')
    {
      const slot = this.pending.get(ident);
      if (slot !== undefined)
      {
        this.pending.delete(ident);
        slot.resolve(payload);
      }
      return;
    }
    const entity = this.entities.get(to);
    if (entity === undefined)
    {
      if (ident)
        this.reply(
          source,
          ident,
          3,
          `nothing is registered as ${to} on ${this.address}`,
        );
      return;
    }
    if (ident)
    {
      const key = `${source}|${ident}`;
      if (this.seen.has(key))
      {
        const answer = this.seen.get(key);
        if (answer !== null)
          this.quietly(this.send(source + '/', 'reply', answer, ident));
        return;
      }
      this.seen.set(key, null);
      if (this.seen.size > 10000)
        for (const old of [...this.seen.keys()].slice(0, 5000))
          this.seen.delete(old);
    }
    Promise.resolve()
      .then(() => entity.onFrame(this, kind, source, ident, payload))
      .catch(() =>
      {});
  }
  reply(source, ident, status, body)
  {
    const payload = concatBytes(
      Uint8Array.of(status),
      typeof body === 'string' ? UTF8.encode(body) : body,
    );
    const key = `${source}|${ident}`;
    if (this.seen.has(key)) this.seen.set(key, payload);
    this.quietly(this.send(source + '/', 'reply', payload, ident));
  }
  /** Sends a request, again every 100ms until answered: [status, body]. */
  async request(address, kind, payload, timeout)
  {
    const ident = this.nextId();
    const slot = new ReplySlot();
    this.pending.set(ident, slot);
    const giveUp = Date.now() + timeout * 1000;
    let answered = null;
    slot.promise.then(p =>
    {
      answered = p;
    });
    for (;;)
    {
      this.quietly(this.send(address, kind, payload, ident));
      const wait = Math.max(0, Math.min(100, giveUp - Date.now()));
      await Promise.race([slot.promise, sleep(wait)]);
      if (answered !== null) return [answered[0], answered.slice(1)];
      if (Date.now() >= giveUp)
      {
        this.pending.delete(ident);
        throw new Unreachable(`${address} did not answer within ${timeout}s`);
      }
    }
  }

  /** A local Mailbox that other nodes send to at <address>/name. */
  mailbox(name, descriptor, values = NO_TYPES)
  {
    const box = new Mailbox();
    this.register(name, new MailEntity(box, values, descriptor));
    return box;
  }
  remoteMailbox(address, descriptor, values = NO_TYPES, timeout = 5)
  {
    return new RemoteMailbox(this, address, descriptor, values, timeout);
  }
  /**
   * Lets other nodes call actor at <address>/name. handlers maps a message
   * name to [handler(state, ...args) -> [reply, state], argument
   * descriptors, reply descriptor].
   */
  serve(name, actor, handlers, values = NO_TYPES)
  {
    return this.register(name, new ActorEntity(actor, handlers, values));
  }
  /** A proxy calling the actor at address; signatures maps a message name to [argument descriptors, reply descriptor]. */
  remoteActor(address, signatures, values = NO_TYPES, timeout = 5)
  {
    return new RemoteActor(this, address, signatures, values, timeout);
  }
  /** Lets other nodes evaluate definitions: table maps a content hash to [function, argument descriptors, result descriptor]. */
  serveDefinitions(table, values = NO_TYPES, name = 'definitions')
  {
    return this.register(name, new DefinitionEntity(table, values));
  }
  /** Evaluates the definition with this content hash on another node. */
  async evaluate(
    node,
    digest,
    args,
    argumentDescriptors,
    result,
    values = NO_TYPES,
    timeout = 5,
    name = 'definitions',
  )
  {
    const out = [];
    wirePut(NO_TYPES, D_TEXT, digest, out);
    argumentDescriptors.forEach((d, i) => wirePut(values, d, args[i], out));
    const [status, body] = await this.request(
      `${node}/${name}`,
      'eval',
      Uint8Array.from(out),
      timeout,
    );
    return replyValue(status, body, values, result);
  }
  /**
   * The first end of a channel named name here; its other end is dial(...)ed
   * from any node. steps: [sends, descriptor] per step, from this end's side.
   */
  listen(name, steps, values = NO_TYPES, deadline = 5)
  {
    const endpoint = new NetEndpoint(this, steps, values, 0, deadline);
    endpoint.address = this.register(name, endpoint);
    return endpoint;
  }
  /** The second end of the channel listening at address; steps are from this end's side. */
  dial(address, steps, values = NO_TYPES, deadline = 5)
  {
    const endpoint = new NetEndpoint(this, steps, values, 1, deadline);
    endpoint.address = this.register(`end-${this.nextId()}`, endpoint);
    endpoint.connect(address);
    return endpoint;
  }
  /**
   * Takes over a channel end another node moves here: address is <old
   * address>?take=<token>, as that node offered it. Resolves once the end's
   * state has arrived and its peer has been told (or after the deadline; the
   * old node then forwards to the end).
   */
  async take(address, steps, values = NO_TYPES, deadline = 5)
  {
    const endpoint = new NetEndpoint(this, steps, values, 0, deadline);
    endpoint.address = this.register(`end-${this.nextId()}`, endpoint);
    await endpoint.takeOver(address);
    return endpoint;
  }
}

function replyValue(status, body, values, d)
{
  if (status === 0) return wireDecode(values, d, body);
  const message = new TextDecoder().decode(body);
  if (status === 1)
  {
    const error = new ActorCrashed(message);
    error.message = message;
    throw error;
  }
  if (status === 2) throw new ActorStopped(message);
  throw new Unreachable(message);
}

class MailEntity
{
  box;
  values;
  descriptor;
  constructor(box, values, descriptor)
  {
    this.box = box;
    this.values = values;
    this.descriptor = descriptor;
  }
  onFrame(node, kind, source, ident, payload)
  {
    if (kind !== 'mail') return;
    let status = 0,
      body = new Uint8Array(0);
    try
    {
      this.box.send(wireDecode(this.values, this.descriptor, payload));
    }
    catch (error)
    {
      if (error instanceof ActorStopped) [status, body] = [2, error.message];
      else
        [status, body] = [3, `not a message of this mailbox: ${error.message}`];
    }
    if (ident) node.reply(source, ident, status, body);
  }
}

/**
 * Sends to a mailbox on another node. A send resolves once the mailbox has
 * the message (a lost one is sent again; the mailbox takes it once), and
 * rejects with Unreachable after the timeout, or ActorStopped if closed.
 */
export class RemoteMailbox
{
  node;
  address;
  descriptor;
  values;
  timeout;
  constructor(node, address, descriptor, values, timeout = 5)
  {
    this.node = node;
    this.address = address;
    this.descriptor = descriptor;
    this.values = values;
    this.timeout = timeout;
  }
  async send(value)
  {
    const [status, body] = await this.node.request(
      this.address,
      'mail',
      wireEncode(this.values, this.descriptor, value),
      this.timeout,
    );
    if (status !== 0) replyValue(status, body, this.values, ['unit']);
  }
}

class ActorEntity
{
  actor;
  handlers;
  values;
  constructor(actor, handlers, values)
  {
    this.actor = actor;
    this.handlers = handlers;
    this.values = values;
  }
  async onFrame(node, kind, source, ident, payload)
  {
    if (kind !== 'call') return;
    let handler, reply, args;
    try
    {
      let message, pos;
      [message, pos] = wireGet(NO_TYPES, D_TEXT, payload, 0);
      const entry = this.handlers[message];
      if (entry === undefined) throw new WireError(`no message ${message}`);
      let argumentDescriptors;
      [handler, argumentDescriptors, reply] = entry;
      args = argumentDescriptors.map(d =>
      {
        let v;
        [v, pos] = wireGet(this.values, d, payload, pos);
        return v;
      });
      if (pos !== payload.length)
        throw new WireError('extra bytes after the arguments');
    }
    catch (error)
    {
      node.reply(
        source,
        ident,
        3,
        `not a message this actor handles: ${error.message}`,
      );
      return;
    }
    try
    {
      const result = await this.actor.call(s => handler(s, ...args));
      node.reply(source, ident, 0, wireEncode(this.values, reply, result));
    }
    catch (error)
    {
      if (error instanceof ActorStopped)
        node.reply(source, ident, 2, error.message);
      else node.reply(source, ident, 1, error.message);
    }
  }
}

/**
 * Calls an actor on another node: call(message, ...args) sends the message
 * and resolves to the reply, rejecting with Unreachable after the timeout,
 * or with what the actor's call threw (ActorCrashed, ActorStopped).
 */
export class RemoteActor
{
  node;
  address;
  signatures;
  values;
  timeout;
  constructor(node, address, signatures, values, timeout)
  {
    this.node = node;
    this.address = address;
    this.signatures = signatures;
    this.values = values;
    this.timeout = timeout;
  }
  async call(message, ...args)
  {
    const [argumentDescriptors, reply] = this.signatures[message];
    const out = [];
    wirePut(NO_TYPES, D_TEXT, message, out);
    argumentDescriptors.forEach((d, i) =>
      wirePut(this.values, d, args[i], out),
    );
    const [status, body] = await this.node.request(
      this.address,
      'call',
      Uint8Array.from(out),
      this.timeout,
    );
    return replyValue(status, body, this.values, reply);
  }
}

class DefinitionEntity
{
  table;
  values;
  constructor(table, values)
  {
    this.table = table;
    this.values = values;
  }
  async onFrame(node, kind, source, ident, payload)
  {
    if (kind !== 'eval') return;
    let fn, result, args;
    try
    {
      let digest, pos;
      [digest, pos] = wireGet(NO_TYPES, D_TEXT, payload, 0);
      const entry = this.table[digest];
      if (entry === undefined) throw new WireError('unknown hash');
      let argumentDescriptors;
      [fn, argumentDescriptors, result] = entry;
      args = argumentDescriptors.map(d =>
      {
        let v;
        [v, pos] = wireGet(this.values, d, payload, pos);
        return v;
      });
    }
    catch
    {
      node.reply(
        source,
        ident,
        3,
        'this node has no definition with that content hash',
      );
      return;
    }
    try
    {
      node.reply(
        source,
        ident,
        0,
        wireEncode(this.values, result, await fn(...args)),
      );
    }
    catch (error)
    {
      node.reply(
        source,
        ident,
        1,
        `${errorName(error)}: ${errorMessage(error)}`,
      );
    }
  }
}

const NET_ABANDONED = Symbol('the other end gave up');
const D_BYTES = ['bytes'];

function putTexts(out, texts)
{
  putVarint(out, BigInt(texts.length));
  for (const t of texts) wirePut(NO_TYPES, D_TEXT, t, out);
}

function getTexts(buf, pos)
{
  let count;
  [count, pos] = getVarint(buf, pos);
  const texts = [];
  for (let i = 0n; i < count; i++)
  {
    let t;
    [t, pos] = wireGet(NO_TYPES, D_TEXT, buf, pos);
    texts.push(t);
  }
  return [texts, pos];
}

function putNumbered(out, items)
{
  putVarint(out, BigInt(items.length));
  for (const [seq, body] of items)
  {
    wirePut(NO_TYPES, D_SEQ, seq, out);
    wirePut(NO_TYPES, D_BYTES, body, out);
  }
}

function getNumbered(buf, pos)
{
  let count;
  [count, pos] = getVarint(buf, pos);
  const items = [];
  for (let i = 0n; i < count; i++)
  {
    let seq, body;
    [seq, pos] = wireGet(NO_TYPES, D_SEQ, buf, pos);
    [body, pos] = wireGet(NO_TYPES, D_BYTES, buf, pos);
    items.push([seq, Uint8Array.from(body)]);
  }
  return [items, pos];
}

const bySeq = (x, y) => (x[0] < y[0] ? -1 : x[0] > y[0] ? 1 : 0);

/**
 * One end of a channel between nodes, with the channel interface
 * (send(side, value), receive(side)). Each value travels in a numbered frame
 * that is sent again until acknowledged, so loss, duplication and
 * reordering are repaired; a peer silent for deadline seconds is treated as
 * failed (PeerFailed). Order is kept within the channel.
 *
 * An unused end can move to another node: offer() gives the address the new
 * node takes it over from (<address>?take=<token>). On a take frame with
 * that token, this end hands its state over (a state frame) and from then on
 * forwards every frame it gets to the new end; the new end tells the peer (a
 * moved frame) so the peer sends to it directly.
 */
class NetEndpoint
{
  node;
  steps;
  values;
  side;
  deadline;
  address;
  peer;
  out;
  unacked;
  expected;
  early;
  inbox;
  step;
  gone;
  failure;
  timer;
  // Moving: the addresses this end had before (oldest first), the token a
  // taker must show, where the end went and the state frame it was given,
  // and, on the new node, the takeover in progress.
  history;
  token;
  movedTo;
  state;
  taking;
  taken;
  announcing;
  announcedAt;
  confirmed;
  constructor(node, steps, values, side, deadline)
  {
    this.node = node;
    this.steps = steps;
    this.values = values;
    this.side = side;
    this.deadline = deadline * 1000;
    this.address = null;
    this.peer = null;
    this.out = 0n;
    this.unacked = new Map();
    this.expected = 0n;
    this.early = new Map();
    this.inbox = new AsyncQueue();
    this.step = 0;
    this.gone = false;
    this.failure = null;
    this.history = [];
    this.token = null;
    this.movedTo = null;
    this.state = null;
    this.taking = null;
    this.taken = new Signal();
    this.announcing = false;
    this.announcedAt = 0;
    this.confirmed = new Signal();
    node.endpoints.add(this);
    this.timer = setInterval(() => this.resend(), 20);
    this.timer.unref?.();
  }
  stop()
  {
    clearInterval(this.timer);
  }
  connect(address)
  {
    this.peer = address;
    this.transmit(-1n, UTF8.encode('hello'));
  }
  frame(seq, body)
  {
    const head = [];
    wirePut(NO_TYPES, D_SEQ, seq, head);
    wirePut(NO_TYPES, D_TEXT, this.address, head);
    return concatBytes(Uint8Array.from(head), body);
  }
  transmit(seq, body)
  {
    const payload = this.frame(seq, body);
    const now = Date.now();
    this.unacked.set(seq, [payload, now, now, body]);
    if (this.peer !== null)
      this.node.quietly(this.node.send(this.peer, 'chan', payload));
  }
  resend()
  {
    if (this.gone || this.movedTo !== null)
    {
      this.stop();
      return;
    }
    if (this.taking !== null && !this.taken.done) return;
    const now = Date.now();
    const due = [...this.unacked.values()].filter(entry => now - entry[2] > 50);
    if (due.some(entry => now - entry[1] > this.deadline))
    {
      this.fail('the other end did not answer in time (unreachable)');
      return;
    }
    if (this.peer === null) return;
    if (
      this.announcing &&
      !this.confirmed.done &&
      now - this.announcedAt > 50
    )
    {
      this.announcedAt = now;
      const moved = [];
      putTexts(moved, this.history);
      wirePut(NO_TYPES, D_TEXT, this.address, moved);
      this.node.quietly(
        this.node.send(this.peer, 'moved', Uint8Array.from(moved)),
      );
    }
    for (const entry of due)
    {
      entry[2] = now;
      this.node.quietly(this.node.send(this.peer, 'chan', entry[0]));
    }
  }
  fail(reason)
  {
    if (this.gone) return;
    this.gone = true;
    this.failure = reason;
    this.unacked.clear();
    this.stop();
    this.inbox.put([NET_ABANDONED, reason]);
  }
  onFrame(node, kind, source, ident, payload)
  {
    if (kind === 'take')
    {
      this.give(payload);
      return;
    }
    if (this.movedTo !== null)
    {
      node.forward(this.movedTo, kind, source, ident, payload);
      return;
    }
    if (this.taking !== null && !this.taken.done)
    {
      // Until the state arrives, frames are dropped: their senders send them again.
      if (kind === 'state') this.install(payload);
      return;
    }
    if (kind === 'ack')
    {
      const [seq] = wireGet(NO_TYPES, D_SEQ, payload, 0);
      this.unacked.delete(seq);
      return;
    }
    if (kind === 'moved')
    {
      this.peerMoved(payload);
      return;
    }
    if (kind === 'moved-ack')
    {
      const [to] = wireGet(NO_TYPES, D_TEXT, payload, 0);
      if (to === this.address) this.confirmed.set();
      return;
    }
    if (kind !== 'chan') return;
    let seq, sender, pos;
    [seq, pos] = wireGet(NO_TYPES, D_SEQ, payload, 0);
    [sender, pos] = wireGet(NO_TYPES, D_TEXT, payload, pos);
    const body = payload.slice(pos);
    const ack = [];
    wirePut(NO_TYPES, D_SEQ, seq, ack);
    node.quietly(node.send(sender, 'ack', Uint8Array.from(ack)));
    if (seq === -1n)
    {
      if (this.peer === null) this.peer = sender;
      return;
    }
    if (seq < this.expected || this.early.has(seq)) return;
    this.early.set(seq, body);
    while (this.early.has(this.expected))
    {
      this.inbox.put([null, this.early.get(this.expected)]);
      this.early.delete(this.expected);
      this.expected += 1n;
    }
  }
  /** The address another node takes this unused end over from. */
  offer()
  {
    if (this.token === null) this.token = secureToken();
    return `${this.address}?take=${this.token}`;
  }
  /**
   * A take frame: hands the state over once, to the first taker with the
   * token, and answers that taker's repeats with the same state.
   */
  give(payload)
  {
    let token, taker, pos;
    try
    {
      [token, pos] = wireGet(NO_TYPES, D_TEXT, payload, 0);
      [taker, pos] = wireGet(NO_TYPES, D_TEXT, payload, pos);
    }
    catch
    {
      return;
    }
    if (this.token === null || token !== this.token) return;
    if (this.movedTo === null)
    {
      const received = this.inbox.items
        .filter(([marker]) => marker === null)
        .map(([, body]) => body);
      const state = [];
      wirePut(NO_TYPES, D_TEXT, token, state);
      wirePut(NO_TYPES, D_TEXT, this.failure ?? '', state);
      wirePut(NO_TYPES, D_TEXT, this.peer ?? '', state);
      putTexts(state, [...this.history, this.address]);
      wirePut(NO_TYPES, D_SEQ, this.out, state);
      wirePut(NO_TYPES, D_SEQ, this.expected, state);
      putNumbered(
        state,
        [...this.unacked].map(([seq, entry]) => [seq, entry[3]]).sort(bySeq),
      );
      putNumbered(state, [...this.early].sort(bySeq));
      putVarint(state, BigInt(received.length));
      for (const body of received) wirePut(NO_TYPES, D_BYTES, body, state);
      this.movedTo = taker;
      this.state = Uint8Array.from(state);
      this.unacked.clear();
      this.early.clear();
      this.stop();
    }
    else if (this.movedTo !== taker)
    {
      return;
    }
    this.node.quietly(this.node.send(taker, 'state', this.state));
  }
  /**
   * Takes over the end offered at address (<old address>?take=<token>):
   * asks for its state until it comes, then tells the peer where the end is
   * now. Resolves once the peer knows, or after the deadline (the old node
   * then keeps forwarding to this end, as a relay would).
   */
  async takeOver(address)
  {
    const at = address.indexOf('?');
    const old = address.slice(0, at),
      token = address.slice(at + 1).slice('take='.length);
    this.taking = [old, token];
    const request = [];
    wirePut(NO_TYPES, D_TEXT, token, request);
    wirePut(NO_TYPES, D_TEXT, this.address, request);
    const giveUp = Date.now() + this.deadline;
    while (!this.taken.done)
    {
      this.node.quietly(this.node.send(old, 'take', Uint8Array.from(request)));
      await Promise.race([this.taken.promise, sleep(50)]);
      if (this.taken.done) break;
      if (Date.now() >= giveUp)
      {
        this.taking = null;
        this.fail(
          'the node the end came from did not hand it over in time (unreachable)',
        );
        return;
      }
    }
    const left = giveUp - Date.now();
    if (left > 0) await Promise.race([this.confirmed.promise, sleep(left)]);
  }
  install(payload)
  {
    let token,
      failure,
      peer,
      history,
      out,
      expected,
      unacked,
      early,
      count,
      pos;
    const received = [];
    try
    {
      [token, pos] = wireGet(NO_TYPES, D_TEXT, payload, 0);
      [failure, pos] = wireGet(NO_TYPES, D_TEXT, payload, pos);
      [peer, pos] = wireGet(NO_TYPES, D_TEXT, payload, pos);
      [history, pos] = getTexts(payload, pos);
      [out, pos] = wireGet(NO_TYPES, D_SEQ, payload, pos);
      [expected, pos] = wireGet(NO_TYPES, D_SEQ, payload, pos);
      [unacked, pos] = getNumbered(payload, pos);
      [early, pos] = getNumbered(payload, pos);
      [count, pos] = getVarint(payload, pos);
      for (let i = 0n; i < count; i++)
      {
        let body;
        [body, pos] = wireGet(NO_TYPES, D_BYTES, payload, pos);
        received.push(Uint8Array.from(body));
      }
    }
    catch
    {
      return;
    }
    if (this.taking === null || token !== this.taking[1] || this.taken.done)
      return;
    const now = Date.now();
    this.peer = peer === '' ? null : peer;
    this.history = history;
    this.out = out;
    this.expected = expected;
    // Sent again from here at once, under this end's address.
    this.unacked = new Map(
      unacked.map(([seq, body]) => [
        seq,
        [this.frame(seq, body), now, 0, body],
      ]),
    );
    this.early = new Map(early);
    for (const body of received) this.inbox.put([null, body]);
    this.announcing = true;
    this.taken.set();
    if (failure !== '') this.fail(failure);
  }
  /** The peer moved: from now on send to its new address. */
  peerMoved(payload)
  {
    let history, to, pos;
    try
    {
      [history, pos] = getTexts(payload, 0);
      [to, pos] = wireGet(NO_TYPES, D_TEXT, payload, pos);
    }
    catch
    {
      return;
    }
    if (this.peer === null || history.includes(this.peer)) this.peer = to;
    if (this.peer === to)
    {
      const answer = [];
      wirePut(NO_TYPES, D_TEXT, to, answer);
      this.node.quietly(
        this.node.send(to, 'moved-ack', Uint8Array.from(answer)),
      );
    }
  }
  stepDescriptor(sends)
  {
    if (this.step >= this.steps.length)
      throw new Error("this channel's protocol has ended");
    const [stepSends, d] = this.steps[this.step];
    if (Boolean(stepSends) !== sends)
      throw new Error('this step ' + (stepSends ? 'sends' : 'receives'));
    this.step += 1;
    return d;
  }
  send(side, value)
  {
    if (this.gone) throw new PeerFailed('the other end has failed');
    const d = this.stepDescriptor(true);
    const body = [0];
    wirePut(this.values, d, value, body);
    const seq = this.out;
    this.out += 1n;
    this.transmit(seq, Uint8Array.from(body));
  }
  /** Resolves to the next value; rejects with PeerFailed, or a timeout error after timeout ms. */
  async receive(side, timeout = undefined)
  {
    const d = this.stepDescriptor(false);
    const got = await this.inbox.get(
      timeout === undefined ? 2 ** 31 - 1 : timeout,
    );
    if (got === TIMED_OUT_RECEIVE)
      throw new Error('no message arrived in time');
    const [marker, body] = got;
    if (marker === NET_ABANDONED)
    {
      this.inbox.items.unshift(got);
      throw new PeerFailed(body);
    }
    if (body[0] === 1)
    {
      this.fail('the other end gave up the conversation');
      throw new PeerFailed();
    }
    return wireDecode(this.values, d, body.slice(1));
  }
  receiveNow()
  {
    throw new Error(
      'a channel between nodes has no immediate receive; await receive() instead',
    );
  }
  /** Gives up: the other end's receives fail after what was sent. */
  abandon(side)
  {
    const seq = this.out;
    this.out += 1n;
    this.transmit(seq, Uint8Array.of(1));
  }
}

/** A one-time event: set() resolves promise; done says whether it has. */
class Signal
{
  done = false;
  promise;
  resolve;
  constructor()
  {
    this.promise = new Promise(resolve =>
    {
      this.resolve = resolve;
    });
  }
  set()
  {
    this.done = true;
    this.resolve();
  }
}

const NUMBER_INTEGERS = new Set([
  'Int8',
  'Int16',
  'Int32',
  'UInt8',
  'UInt16',
  'UInt32',
  'CodePoint',
  'CodeUnit16',
]);

/**
 * A logical scalar as its native value: integers of 32 bits or fewer are
 * numbers in JavaScript, wider ones bigints. Other values are unchanged.
 */
export function nativeScalar(d, value)
{
  return d !== undefined &&
    d[0] === 'int' &&
    typeof value === 'bigint' &&
    NUMBER_INTEGERS.has(String(d[1]))
    ? Number(value)
    : value;
}

/**
 * A step that sends another protocol's first end: start() is that end's
 * start class, and wire() that protocol's [steps, parts] from it.
 */
export class EndPart
{
  start;
  wire;
  constructor(start, wire)
  {
    this.start = start;
    this.wire = wire;
  }
}

/**
 * A network channel end seen through native values: each step's part
 * converts its value with the schema (null needs no conversion), or, for an
 * EndPart, sends a channel end and receives one. A network end moves to the
 * receiving node (the value is <address>?take=<token>); a local end stays
 * here behind a relay (the value is the relay's address).
 */
export class NativeChannel
{
  endpoint;
  references;
  schema;
  step;
  address;
  constructor(endpoint, references, schema = null)
  {
    this.endpoint = endpoint;
    this.references = references;
    this.schema = schema;
    this.step = 0;
    this.address = endpoint.address;
  }
  reference()
  {
    const reference =
      this.step < this.references.length ? this.references[this.step] : null;
    this.step += 1;
    return reference;
  }
  send(side, value)
  {
    const reference = this.reference();
    if (reference instanceof EndPart)
    {
      this.endpoint.send(
        side,
        offerEnd(
          this.endpoint.node,
          this.endpoint.values,
          value,
          reference,
          this.schema,
        ),
      );
      return;
    }
    this.endpoint.send(
      side,
      reference === null ? value : this.schema.fromNative(reference, value),
    );
  }
  async receive(side)
  {
    const reference = this.reference();
    const value = await this.endpoint.receive(side);
    if (reference instanceof EndPart)
    {
      const [steps, parts] = reference.wire();
      const node = this.endpoint.node;
      const endpoint = value.includes('?take=')
        ? await node.take(value, steps, this.endpoint.values)
        : node.dial(value, steps, this.endpoint.values);
      const Start = reference.start();
      return new Start(new NativeChannel(endpoint, parts, this.schema), 0);
    }
    if (reference !== null) return this.schema.toNative(reference, value);
    return nativeScalar(
      this.endpoint.steps[this.endpoint.step - 1]?.[1],
      value,
    );
  }
  receiveNow()
  {
    return this.endpoint.receiveNow();
  }
  abandon(side)
  {
    this.endpoint.abandon(side);
  }
}

/**
 * The text that gives an unused channel end to another node. An end that is
 * itself between nodes moves there; a local end stays here and a relay on
 * node carries its conversation.
 */
function offerEnd(node, values, end, part, schema)
{
  const [channel, side] = end.use();
  if (channel instanceof NativeChannel && channel.step === 0)
    return channel.endpoint.offer();
  return relayEnd(node, values, channel, side, part, schema);
}

/**
 * Offers a local channel end to another node: a relay on node listens for
 * the receiver and passes each step between it and the end, which stays
 * here. Returns the relay's address. A failure on either side gives up the
 * other.
 */
function relayEnd(node, values, channel, side, part, schema)
{
  const [steps, parts] = part.wire();
  const relay = node.listen(
    `relay-${node.nextId()}`,
    steps.map(([s, d]) => [!s, d]),
    values,
  );
  const relayed = new NativeChannel(relay, parts, schema);
  (async () =>
  {
    try
    {
      for (const [sends] of steps)
      {
        if (sends) channel.send(side, await relayed.receive(0));
        else relayed.send(0, await channel.receive(side));
      }
    }
    catch
    {
      for (const giveUp of [
        () => channel.abandon(side),
        () => relay.abandon(0),
      ])
      {
        try
        {
          giveUp();
        }
        catch
        {
          // already failed
        }
      }
    }
  })();
  return relay.address;
}

/**
 * Checks one expectation of a generated test: the actual and expected sides,
 * as thunks, are equal at their types. A failure names the law and the case,
 * shows both sides and where they first differ.
 */
export function check(context, actual, expected, actualType, expectedType)
{
  let a;
  let b;
  try
  {
    a = actual();
    b = expected();
  }
  catch (error)
  {
    throw new Error(`${context} | ${error.message}`, {cause: error});
  }
  if (!equal(a, b, actualType, expectedType))
  {
    throw new Error(
      `${context} | actual=${shown(a)}, expected=${shown(b)}${difference(a, b)}`,
    );
  }
}

/** As check, for sides whose thunks are asynchronous. */
export async function checkAsync(
  context,
  actual,
  expected,
  actualType,
  expectedType,
)
{
  let a;
  let b;
  try
  {
    a = await actual();
    b = await expected();
  }
  catch (error)
  {
    throw new Error(`${context} | ${error.message}`, {cause: error});
  }
  if (!equal(a, b, actualType, expectedType))
  {
    throw new Error(
      `${context} | actual=${shown(a)}, expected=${shown(b)}${difference(a, b)}`,
    );
  }
}

/** As check, for data values compared through the program's schema. */
export function checkData(
  schema,
  context,
  actual,
  expected,
  type,
  bits,
  symbols,
)
{
  try
  {
    const a = actual();
    const b = expected();
    if (!schema.equal(type, a, b, bits, symbols))
    {
      throw new Error(`${context}${difference(a, b)}`);
    }
  }
  catch (error)
  {
    throw new Error(`${context}: ${error.message}`, {cause: error});
  }
}

/** As checkData, for sides whose thunks are asynchronous. */
export async function checkDataAsync(
  schema,
  context,
  actual,
  expected,
  type,
  bits,
  symbols,
)
{
  try
  {
    const a = await actual();
    const b = await expected();
    if (!schema.equal(type, a, b, bits, symbols))
    {
      throw new Error(`${context}${difference(a, b)}`);
    }
  }
  catch (error)
  {
    throw new Error(`${context}: ${error.message}`, {cause: error});
  }
}

/**
 * A property's fast-check options, with LAWSPEC_SEED's seed when it is set,
 * so a run can be repeated exactly (lawspec test records the seed of every
 * passing run).
 */
export function seeded(options)
{
  const seed = globalThis.process?.env?.LAWSPEC_SEED;
  return seed === undefined ? options : {...options, seed: Number(seed) | 0};
}
