##! SQLite scalar functions over raw values.

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.printf as printf_fn
use src.rel.value.number
use src.rel.value.compare

const MAX_LENGTH = 1000000000
const LIKE_PATTERN_LIMIT = 50000
const LARGEST_INT = 9223372036854775807
const SMALLEST_INT = -9223372036854775807 - 1

type FpPair = {hi: Int, lo: Int}
type Fp18 = {value: Int, exponent: Int}
type Utf8Step = {code: Int, next: Int}

enum ScalarName {
  Abs, Char, Coalesce, Ifnull, Hex, Instr, Length, Lower, Upper, Ltrim, Rtrim, Trim,
  Max, Min, Nullif, OctetLength, Quote, Randomblob, Replace, Round, Substr, Substring,
  Typeof, Zeroblob, SqliteVersion, Changes, TotalChanges, LastInsertRowid, Like, Glob,
  Printf, Format, Unknown
}

pure parse_scalar_name(name: Str) -> ScalarName {
  if name == "abs" { return Abs }
  if name == "char" { return Char }
  if name == "coalesce" { return Coalesce }
  if name == "ifnull" { return Ifnull }
  if name == "hex" { return Hex }
  if name == "instr" { return Instr }
  if name == "length" { return Length }
  if name == "lower" { return Lower }
  if name == "upper" { return Upper }
  if name == "ltrim" { return Ltrim }
  if name == "rtrim" { return Rtrim }
  if name == "trim" { return Trim }
  if name == "max" { return Max }
  if name == "min" { return Min }
  if name == "nullif" { return Nullif }
  if name == "octet_length" { return OctetLength }
  if name == "quote" { return Quote }
  if name == "randomblob" { return Randomblob }
  if name == "replace" { return Replace }
  if name == "round" { return Round }
  if name == "substr" { return Substr }
  if name == "substring" { return Substring }
  if name == "typeof" { return Typeof }
  if name == "zeroblob" { return Zeroblob }
  if name == "sqlite_version" { return SqliteVersion }
  if name == "changes" { return Changes }
  if name == "total_changes" { return TotalChanges }
  if name == "last_insert_rowid" { return LastInsertRowid }
  if name == "like" { return Like }
  if name == "glob" { return Glob }
  if name == "printf" { return Printf }
  if name == "format" { return Format }
  Unknown
}

const FP_BASE_HI = [
  2147483648, 2684354560, 3355443200, 4194304000, 2621440000, 3276800000,
  4096000000, 2560000000, 3200000000, 4000000000, 2500000000, 3125000000,
  3906250000, 2441406250, 3051757812, 3814697265, 2384185791, 2980232238,
  3725290298, 2328306436, 2910383045, 3637978807, 2273736754, 2842170943,
  3552713678, 2220446049, 2775557561,
]
const FP_BASE_LO = [
  0, 0, 0, 0, 0, 0,
  0, 0, 0, 0, 0, 0,
  0, 0, 2147483648, 2684354560, 67108864, 3305111552,
  1983905792, 2313682944, 2892103680, 393904128, 1856802816, 173519872,
  3438125312, 1075086496, 2417599944,
]
const FP_SCALE_HI = [
  2152309932, 3477244234, 2808895523, 2269007733, 3665779701, 2961193260,
  2392032866, 3864537523, 3121748550, 2521728396, 4074071952, 3291009114,
  2658455991, 3435973836, 3469446951, 2802596928, 2263919769, 3657559652,
  2954553157, 2386669033, 3855871784, 3114748422, 2516073738, 4064936359,
  3283629441, 2652494738,
]
const FP_SCALE_LO = [
  207098286, 1573795306, 955065889, 3793899112, 2425776200, 3291782636,
  2284516670, 74124026, 1357176299, 2444895829, 2873213602, 2759138892,
  2447408712, 3435973836, 4095741754, 2790157393, 3035159293, 443583977,
  2969692644, 4226531965, 707014273, 936259297, 532061401, 1022549199,
  166219527, 3034782633,
]
const FP_SCALE_TAIL = [
  542869869, 1376144557, 2938827448, 1517765799, 2939790453, 3180165454,
  1417589883, 213165475, 2465418594, 980027385, 4209144473, 2862080332,
  2002690661, 3435973836, 0, 2576388278, 1772103867, 3893260104,
  1589665232, 341348116, 2400615005, 1838497324, 1253945104, 3160619833,
  176566145, 1812439746,
]

pure join64(high: Int, low: Int) -> Int {
  high.word_shl(32).word_or(low.word_and(4294967295))
}

pure upper32(value: Int) -> Int { value.word_shr(32) }

pure lower32(value: Int) -> Int { value.word_and(4294967295) }

pure limb16(value: Int, index: Int) -> Int {
  value.word_shr(index * 16).word_and(65535)
}

pure multiply128(a: Int, b: Int) -> FpPair {
  let al = [limb16(a, 0), limb16(a, 1), limb16(a, 2), limb16(a, 3)]
  let bl = [limb16(b, 0), limb16(b, 1), limb16(b, 2), limb16(b, 3)]
  var prod = [0, 0, 0, 0, 0, 0, 0, 0]
  for i in range(4) {
    var j = 0
    while j < 4 {
      prod[i + j] = prod[i + j] + al[i] * bl[j]
      j += 1
    }
  }
  var k = 0
  while k < 7 {
    let carry = prod[k] / 65536
    prod[k] = prod[k] % 65536
    prod[k + 1] = prod[k + 1] + carry
    k += 1
  }
  let low = prod[0].word_or(prod[1].word_shl(16)).word_or(prod[2].word_shl(32)).word_or(prod[3].word_shl(48))
  let high = prod[4].word_or(prod[5].word_shl(16)).word_or(prod[6].word_shl(32)).word_or(prod[7].word_shl(48))
  FpPair(hi: high, lo: low)
}

pure add64(a: Int, b: Int) -> FpPair {
  let a0 = lower32(a)
  let a1 = upper32(a)
  let b0 = lower32(b)
  let b1 = upper32(b)
  let s0 = a0 + b0
  let c0 = s0.word_shr(32)
  let low = join64(0, s0.word_and(4294967295))
  let s1 = a1 + b1 + c0
  FpPair(hi: join64(0, s1.word_shr(32)), lo: join64(s1.word_and(4294967295), low))
}

pure decrement64(value: Int) -> Int {
  let low = lower32(value)
  let high = upper32(value)
  if low > 0 { return join64(high, low - 1) }
  join64((high - 1).word_and(4294967295), 4294967295)
}

pure compare64(a: Int, b: Int) -> Int {
  if a == b { return 0 }
  let sa = a.word_shr(63)
  let sb = b.word_shr(63)
  if sa != sb {
    if sa == 1 { return 1 }
    return -1
  }
  if a < b { return -1 }
  1
}

pure leading_zeros64(value: Int) -> Int {
  var x = value
  var count = 0
  if x.word_shr(32) == 0 { count += 32; x = x.word_shl(32) }
  if x.word_shr(48) == 0 { count += 16; x = x.word_shl(16) }
  if x.word_shr(56) == 0 { count += 8; x = x.word_shl(8) }
  if x.word_shr(60) == 0 { count += 4; x = x.word_shl(4) }
  if x.word_shr(62) == 0 { count += 2; x = x.word_shl(2) }
  if x.word_shr(63) == 0 { count += 1 }
  count
}

pure multiply160(a: Int, a_low: Int, b: Int) -> FpPair {
  let product = multiply128(a, b)
  let tail = multiply128(join64(0, a_low), b)
  let addend = join64(lower32(tail.hi), upper32(tail.lo))
  let sum = add64(product.lo, addend)
  let high = add64(product.hi, sum.hi)
  FpPair(hi: high.lo, lo: upper32(sum.lo))
}

pure power_of_ten(p: Int) -> FpPair {
  if p < 0 {
    if p == -1 {
      return FpPair(hi: join64(FP_SCALE_HI[13], FP_SCALE_LO[13]), lo: FP_SCALE_TAIL[13])
    }
    let positive = 0 - p
    let g = 0 - ((positive + 26) / 27)
    let n = p - 27 * g
    let index = g + 13
    let scale = join64(FP_SCALE_HI[index], FP_SCALE_LO[index])
    if n == 0 { return FpPair(hi: scale, lo: FP_SCALE_TAIL[index]) }
    let base = join64(FP_BASE_HI[n], FP_BASE_LO[n])
    var x = multiply160(scale, FP_SCALE_TAIL[index], base)
    if x.hi.word_shr(63) == 0 {
      let carry = x.lo.word_shr(31).word_and(1)
      x = FpPair(hi: x.hi.word_shl(1).word_or(carry), lo: x.lo.word_shl(1).word_and(4294967295).word_or(1))
    }
    return x
  }
  if p < 27 {
    return FpPair(hi: join64(FP_BASE_HI[p], FP_BASE_LO[p]), lo: 0)
  }
  let g = p / 27
  let n = p % 27
  let index = g + 13
  let scale = join64(FP_SCALE_HI[index], FP_SCALE_LO[index])
  if n == 0 { return FpPair(hi: scale, lo: FP_SCALE_TAIL[index]) }
  let base = join64(FP_BASE_HI[n], FP_BASE_LO[n])
  var y = multiply160(scale, FP_SCALE_TAIL[index], base)
  if y.hi.word_shr(63) == 0 {
    let carry = y.lo.word_shr(31).word_and(1)
    y = FpPair(hi: y.hi.word_shl(1).word_or(carry), lo: y.lo.word_shl(1).word_and(4294967295).word_or(1))
  }
  y
}

pure pwr10to2(p: Int) -> Int { (p * 108853).word_sar(15) }

pure pwr2to10(y: Int) -> Int { (y * 78913).word_sar(18) }

pure float_from_bits(bits: Int) -> Float {
  let data = bytes.from_ints([
    bits.word_shr(56).word_and(255), bits.word_shr(48).word_and(255),
    bits.word_shr(40).word_and(255), bits.word_shr(32).word_and(255),
    bits.word_shr(24).word_and(255), bits.word_shr(16).word_and(255),
    bits.word_shr(8).word_and(255), bits.word_and(255),
  ]) ?? b""
  bytes.unpack_float(data, 0, "binary64", "big") ?? 0.0
}

pure float_bits(value: Float) -> Int {
  let data = bytes.pack_float(value, "binary64", "big") ?? b""
  var bits = 0
  var i = 0
  while i < 8 {
    bits = bits.word_shl(8).word_or(data.byte_at(i) ?? 0)
    i += 1
  }
  bits
}

pure infinity_float() -> Float { float_from_bits(join64(2146435072, 0)) }

pure fp2_convert18(m: Int, e: Int) -> Fp18 {
  let p = 17 - pwr2to10(e + 63)
  let power = power_of_ten(p)
  let product = multiply128(m, power.hi)
  let shift = 0 - (e + pwr10to2(p) + 2)
  var h = product.hi
  if shift > 0 { h = h.word_shr(shift) } else if shift < 0 { h = h.word_shl(0 - shift) }
  let rounded = h + h.word_shl(1).word_and(2)
  Fp18(value: rounded.word_shr(1), exponent: 0 - p)
}

pure fp10_convert2(d: Int, p: Int) -> Float {
  if p < -348 { return 0.0 }
  if p > 347 { return infinity_float() }
  let b = 64 - leading_zeros64(d)
  let lp = pwr10to2(p)
  var e = 53 - b - lp
  if e > 1074 {
    if e >= 1130 { return 0.0 }
    e = 1074
  }
  let s = 0 - (e - (64 - b) + lp + 3)
  let power = power_of_ten(p)
  var pwr10h = power.hi
  var pwr10l = power.lo
  if pwr10l != 0 {
    let raised = add64(pwr10h, 1)
    pwr10h = raised.lo
    pwr10l = pwr10l.word_xor(4294967295)
  }
  let x = d.word_shl(64 - b)
  let product = multiply128(x, pwr10h)
  var hi = product.hi
  let mid1 = upper32(product.lo)
  var sticky = 1
  var low_zero = true
  if s > 0 {
    if s < 64 {
      low_zero = hi.word_shl(64 - s).word_shr(64 - s) == 0
    } else {
      low_zero = hi == 0
    }
  }
  if low_zero {
    let low_product = multiply128(x, pwr10l.word_shl(32))
    let mid2 = upper32(low_product.hi)
    let difference = if mid1 >= mid2 { mid1 - mid2 } else { 4294967296 - (mid2 - mid1) }
    sticky = if difference > 1 { 1 } else { 0 }
    if mid1 < mid2 { hi = decrement64(hi) }
  }
  var u = hi.word_shr(s).word_or(sticky)
  if compare64(u, 36028797018963966) >= 0 {
    u = u.word_shr(1).word_or(u.word_and(1))
    e -= 1
  }
  var mantissa = (u + 1 + u.word_shr(2).word_and(1)).word_shr(2)
  if e <= -972 { return infinity_float() }
  if mantissa.word_and(4503599627370496) != 0 {
    mantissa = mantissa.word_xor(4503599627370496).word_or((1075 - e).word_shl(52))
  }
  float_from_bits(mantissa)
}

pure digit_value(digits: List[Int], index: Int, count: Int) -> Int {
  if index < 0 or index >= count or index >= digits.len() { return 0 }
  digits[index]
}

pure digits_of_int(value: Int) -> List[Int] {
  let encoded = number.integer_text(value)
  var result: List[Int] = []
  var i = 0
  while i < encoded.len() {
    result += [(encoded.byte_at(i) ?? 0) - 48]
    i += 1
  }
  result
}

pure prefix_value(digits: List[Int], count: Int) -> Int {
  var value = 0
  var i = 0
  while i < count {
    value = value * 10 + digits[i]
    i += 1
  }
  value
}

pure round_fixed(real_value: Float, precision: Int) -> Float {
  if real_value == 0.0 { return 0.0 }
  let negative = real_value < 0.0
  let positive = if negative { 0.0 - real_value } else { real_value }
  let bits = float_bits(positive)
  let exponent_field = bits.word_shr(52).word_and(2047)
  let fraction = bits.word_and(4503599627370495)
  var mantissa = 0
  var exponent = 0
  if exponent_field == 0 {
    let shift = leading_zeros64(fraction)
    mantissa = fraction.word_shl(shift)
    exponent = -1074 - shift
  } else {
    mantissa = fraction.word_shl(11).word_or(SMALLEST_INT)
    exponent = exponent_field - 1086
  }
  let converted = fp2_convert18(mantissa, exponent)
  var digits = digits_of_int(converted.value)
  var count = digits.len()
  var point = count + converted.exponent
  var i_round = point + precision
  if i_round == 0 and digits[0] >= 5 {
    digits = [0, @digits]
    count += 1
    point += 1
    i_round = 1
  }
  if i_round > 0 and (i_round < count or count > 20) {
    if i_round > 20 { i_round = 20 }
    if i_round == 17 {
      let d15 = digit_value(digits, 15, count)
      let d14 = digit_value(digits, 14, count)
      let d13 = digit_value(digits, 13, count)
      if d15 == 9 and d14 == 9 {
        var jj = 14
        while jj > 0 and digit_value(digits, jj - 1, count) == 9 { jj -= 1 }
        var v2 = 1
        if jj > 0 { v2 = prefix_value(digits, jj) + 1 }
        if positive == fp10_convert2(v2, converted.exponent + count - jj) { i_round = jj + 1 }
      } else if point >= count or (d15 == 0 and d14 == 0 and d13 == 0) {
        var jj = 13
        while jj > 0 and digit_value(digits, jj - 1, count) == 0 { jj -= 1 }
        let v2 = prefix_value(digits, jj)
        if positive == fp10_convert2(v2, converted.exponent + count - jj) { i_round = jj + 1 }
      }
    }
    let rounding_digit = digit_value(digits, i_round, count)
    count = i_round
    if rounding_digit >= 5 {
      var j = i_round - 1
      var done = false
      while !done {
        let raised = digits[j] + 1
        if raised <= 9 {
          digits[j] = raised
          done = true
        } else {
          digits[j] = 0
          if j == 0 {
            digits = [1, @digits]
            count += 1
            point += 1
            done = true
          } else {
            j -= 1
          }
        }
      }
    }
  }
  while count > 0 and digit_value(digits, count - 1, count) == 0 { count -= 1 }
  var text = ""
  if negative { text += "-" }
  if point <= 0 {
    text += "0"
  } else {
    var k = 0
    while k < point {
      if k < count { text += f"{digits[k]}" } else { text += "0" }
      k += 1
    }
  }
  text += "."
  var q = 0
  while q < precision {
    let idx = point + q
    if idx >= 0 and idx < count { text += f"{digits[idx]}" } else { text += "0" }
    q += 1
  }
  number.parse_real_text(bytes.from_text(text)).value
}

pure sql_failure(message: Str) -> failure.DbError {
  failure.DbError.Sql(message: message)
}

pure wrong_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

pure too_big_failure() -> failure.DbError {
  failure.DbError.TooBig(message: "string or blob too big")
}

pure is_null_value(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true
    else => false
  }
}

pure is_blob_value(item: value.Value) -> Bool {
  match item {
    value.SqlBlob(_) => true
    else => false
  }
}

pure blob_bytes(item: value.Value) -> Bytes {
  match item {
    value.SqlBlob(data) => data
    else => b""
  }
}

pure value_to_int(item: value.Value) -> Int {
  match item {
    value.SqlNull => 0
    value.SqlInt(integer) => integer
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return SMALLEST_INT }
      number.real_to_integer(real_value)
    }
    value.SqlText(data) => number.parse_integer_text(data).value
    value.SqlBlob(data) => number.parse_integer_text(data).value
  }
}

pure value_to_double(item: value.Value) -> Float {
  match item {
    value.SqlNull => 0.0
    value.SqlInt(integer) => integer.float()
    value.SqlReal(real_value) => real_value
    value.SqlText(data) => number.parse_real_text(data).value
    value.SqlBlob(data) => number.parse_real_text(data).value
  }
}

pure value_to_text(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null
    value.SqlInt(integer) => number.integer_text(integer)
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data
      else => null
    }
    value.SqlText(data) => data
    value.SqlBlob(data) => data
  }
}

pure bytes_or_empty(item: value.Value) -> Bytes {
  let chosen = value_to_text(item)
  if chosen == null { return b"" }
  chosen ?? b""
}

pure text_character_count(data: Bytes) -> Int {
  var count = 0
  var skipping = false
  for octet in data {
    if skipping {
      if (octet.word_and(192)) == 128 { continue }
      skipping = false
    }
    if octet >= 1 and octet <= 127 {
      count += 1
    } else if octet == 0 {
      break
    } else {
      count += 1
      skipping = true
    }
  }
  count
}

pure skip_utf8_character_count(data: Bytes) -> Int {
  var i = 0
  let n = data.len()
  var count = 0
  while i < n and (data.byte_at(i) ?? 0) != 0 {
    let b = data.byte_at(i) ?? 0
    i += 1
    if b >= 192 {
      while i < n and ((data.byte_at(i) ?? 0).word_and(192)) == 128 { i += 1 }
    }
    count += 1
  }
  count
}

pure charset_characters(data: Bytes) -> List[Bytes] {
  var chars: List[Bytes] = []
  var i = 0
  let n = data.len()
  while i < n and (data.byte_at(i) ?? 0) != 0 {
    let start = i
    let b = data.byte_at(i) ?? 0
    i += 1
    if b >= 192 {
      while i < n and ((data.byte_at(i) ?? 0).word_and(192)) == 128 { i += 1 }
    }
    chars += [data[start..i]]
  }
  chars
}

pure bytes_match_at(data: Bytes, at: Int, piece: Bytes) -> Bool {
  if at < 0 or at + piece.len() > data.len() { return false }
  var i = 0
  while i < piece.len() {
    if (data.byte_at(at + i) ?? 0) != (piece.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure bytes_equal_at(data: Bytes, at: Int, piece: Bytes) -> Bool {
  if at < 0 or at + piece.len() > data.len() { return false }
  var i = 0
  while i < piece.len() {
    if (data.byte_at(at + i) ?? 0) != (piece.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure byte_at_or(data: Bytes, index: Int) -> Int {
  if index < 0 or index >= data.len() { return 0 }
  data.byte_at(index) ?? 0
}

pure ascii_lower_byte(b: Int) -> Int {
  if b >= 65 and b <= 90 { return b + 32 }
  b
}

pure ascii_upper_byte(b: Int) -> Int {
  if b >= 97 and b <= 122 { return b - 32 }
  b
}

pure utf8_transition(b: Int) -> Int {
  if b < 224 { return b - 192 }
  if b < 240 { return b - 224 }
  if b < 248 { return b - 240 }
  if b < 252 { return b - 248 }
  if b < 254 { return b - 252 }
  0
}

pure utf8_read(data: Bytes, pos: Int) -> Utf8Step {
  let n = data.len()
  if pos >= n { return Utf8Step(code: 0, next: pos) }
  let b = data.byte_at(pos) ?? 0
  if b == 0 { return Utf8Step(code: 0, next: pos + 1) }
  if b < 192 { return Utf8Step(code: b, next: pos + 1) }
  var code = utf8_transition(b)
  var i = pos + 1
  while i < n and ((data.byte_at(i) ?? 0).word_and(192)) == 128 {
    let low = (data.byte_at(i) ?? 0).word_and(63)
    code = code.word_shl(6).word_or(low).word_and(4294967295)
    i += 1
  }
  if code < 128 or code.word_and(4294965248) == 55296 { code = 65533 }
  Utf8Step(code: code, next: i)
}

pure skip_utf8_step(data: Bytes, pos: Int) -> Int {
  let n = data.len()
  if pos >= n { return pos }
  let b = data.byte_at(pos) ?? 0
  var i = pos + 1
  if b >= 192 {
    while i < n and ((data.byte_at(i) ?? 0).word_and(192)) == 128 { i += 1 }
  }
  i
}

pure utf8_char_count_c(data: Bytes) -> Int {
  var i = 0
  let n = data.len()
  var count = 0
  while i < n {
    let b = data.byte_at(i) ?? 0
    if b == 0 { break }
    i += 1
    if b >= 192 {
      while i < n and ((data.byte_at(i) ?? 0).word_and(192)) == 128 { i += 1 }
    }
    count += 1
  }
  count
}

pure pattern_compare(
  pattern: Bytes,
  p_start: Int,
  text: Bytes,
  s_start: Int,
  match_all: Int,
  match_one: Int,
  no_case: Bool,
  match_other: Int,
  has_set: Bool
) -> Int {
  var p = p_start
  var s = s_start
  while true {
    var escaped = false
    let step = utf8_read(pattern, p)
    p = step.next
    let c = step.code
    if c == 0 { break }
    if c == match_all {
      var next_c = 0
      var c_start = p
      while true {
        c_start = p
        let read = utf8_read(pattern, p)
        next_c = read.code
        p = read.next
        if next_c == match_all { continue }
        if next_c == match_one and match_one != 0 {
          let consumed = utf8_read(text, s)
          s = consumed.next
          if consumed.code == 0 { return 2 }
          continue
        }
        break
      }
      if next_c == 0 { return 0 }
      var search_c = next_c
      if next_c == match_other {
        if !has_set {
          let read = utf8_read(pattern, p)
          c_start = p
          p = read.next
          if read.code == 0 { return 2 }
          search_c = read.code
        } else {
          while byte_at_or(text, s) != 0 {
            let found = pattern_compare(pattern, c_start, text, s, match_all, match_one, no_case, match_other, has_set)
            if found != 1 { return found }
            s = skip_utf8_step(text, s)
          }
          return 2
        }
      }
      if search_c < 128 {
        let stop1 = if no_case { ascii_upper_byte(search_c) } else { search_c }
        let stop2 = if no_case { ascii_lower_byte(search_c) } else { search_c }
        while true {
          while byte_at_or(text, s) != 0 and byte_at_or(text, s) != stop1 and byte_at_or(text, s) != stop2 { s += 1 }
          if byte_at_or(text, s) == 0 { break }
          s += 1
          let found = pattern_compare(pattern, p, text, s, match_all, match_one, no_case, match_other, has_set)
          if found != 1 { return found }
        }
      } else {
        while true {
          let read = utf8_read(text, s)
          s = read.next
          if read.code == 0 { break }
          if read.code != search_c { continue }
          let found = pattern_compare(pattern, p, text, s, match_all, match_one, no_case, match_other, has_set)
          if found != 1 { return found }
        }
      }
      return 2
    }
    var ch = c
    if c == match_other {
      if !has_set {
        let read = utf8_read(pattern, p)
        p = read.next
        if read.code == 0 { return 1 }
        escaped = true
        ch = read.code
      } else {
        let consumed = utf8_read(text, s)
        s = consumed.next
        let target = consumed.code
        if target == 0 { return 1 }
        var prior = 0
        var seen = false
        var invert = false
        let first = utf8_read(pattern, p)
        p = first.next
        var cls = first.code
        if cls == 94 {
          invert = true
          let second = utf8_read(pattern, p)
          p = second.next
          cls = second.code
        }
        if cls == 93 {
          if target == 93 { seen = true }
          let third = utf8_read(pattern, p)
          p = third.next
          cls = third.code
        }
        while cls != 0 and cls != 93 {
          let peek = byte_at_or(pattern, p)
          if cls == 45 and peek != 93 and peek != 0 and prior > 0 {
            let range = utf8_read(pattern, p)
            p = range.next
            cls = range.code
            if target >= prior and target <= cls { seen = true }
            prior = 0
          } else {
            if target == cls { seen = true }
            prior = cls
          }
          let next_char = utf8_read(pattern, p)
          p = next_char.next
          cls = next_char.code
        }
        if cls == 0 or seen == invert { return 1 }
        continue
      }
    }
    let consumed = utf8_read(text, s)
    s = consumed.next
    let c2 = consumed.code
    if ch == c2 { continue }
    if no_case and ch < 128 and c2 < 128 and ascii_lower_byte(ch) == ascii_lower_byte(c2) { continue }
    if ch == match_one and !escaped and c2 != 0 { continue }
    return 1
  }
  if byte_at_or(text, s) == 0 { return 0 }
  1
}

pure abs_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("abs")) }
  match values[0] {
    value.SqlNull => Ok(value.SqlNull)
    value.SqlInt(integer) => {
      if integer == SMALLEST_INT { return Err(sql_failure("integer overflow")) }
      if integer < 0 { return Ok(value.SqlInt(0 - integer)) }
      Ok(value.SqlInt(integer))
    }
    else => {
      let real_value = value_to_double(values[0])
      if real_value < 0.0 { return Ok(value.SqlReal(0.0 - real_value)) }
      Ok(value.SqlReal(real_value))
    }
  }
}

pure char_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  var out: List[Int] = []
  for item in values {
    var code = value_to_int(item)
    if code < 0 or code > 1114111 { code = 65533 }
    if code < 128 {
      out += [code]
    } else if code < 2048 {
      out += [192 + code.word_shr(6), 128 + code.word_and(63)]
    } else if code < 65536 {
      out += [224 + code.word_shr(12), 128 + code.word_shr(6).word_and(63), 128 + code.word_and(63)]
    } else {
      out += [240 + code.word_shr(18), 128 + code.word_shr(12).word_and(63), 128 + code.word_shr(6).word_and(63), 128 + code.word_and(63)]
    }
  }
  Ok(value.SqlText(bytes.from_ints(out) ?? b""))
}

pure coalesce_function(values: List[value.Value], name: Str) -> Result[value.Value?, failure.DbError] {
  if name == "coalesce" {
    if values.len() < 2 { return Err(wrong_arguments(name)) }
  } else if values.len() != 2 {
    return Err(wrong_arguments(name))
  }
  for item in values {
    if !is_null_value(item) { return Ok(item) }
  }
  Ok(value.SqlNull)
}

pure hex_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("hex")) }
  let data = bytes_or_empty(values[0])
  if data.len() >= 500000000 { return Err(too_big_failure()) }
  Ok(value.SqlText(bytes.from_text(data.hex().upper())))
}

pure instr_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 2 { return Err(wrong_arguments("instr")) }
  if is_null_value(values[0]) or is_null_value(values[1]) { return Ok(value.SqlNull) }
  let haystack = bytes_or_empty(values[0])
  let needle = bytes_or_empty(values[1])
  if needle.len() == 0 { return Ok(value.SqlInt(1)) }
  let both_blob = is_blob_value(values[0]) and is_blob_value(values[1])
  if both_blob {
    let found = haystack.find(needle)
    if found == null { return Ok(value.SqlInt(0)) }
    return Ok(value.SqlInt((found ?? 0) + 1))
  }
  var pos = 0
  var number_found = 1
  while pos <= haystack.len() {
    let found = haystack.find(needle, pos)
    if found == null { return Ok(value.SqlInt(0)) }
    let at = found ?? 0
    while pos < at {
      pos += 1
      while pos < haystack.len() and ((haystack.byte_at(pos) ?? 0).word_and(192)) == 128 { pos += 1 }
      number_found += 1
    }
    if pos == at { return Ok(value.SqlInt(number_found)) }
  }
  Ok(value.SqlInt(0))
}

pure state_function(values: List[value.Value], field: Int, name: Str) -> Result[value.Value?, failure.DbError] {
  if values.len() != 0 { return Err(wrong_arguments(name)) }
  Ok(value.SqlInt(field))
}

pure length_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("length")) }
  match values[0] {
    value.SqlNull => Ok(value.SqlNull)
    value.SqlText(data) => Ok(value.SqlInt(text_character_count(data)))
    value.SqlBlob(data) => Ok(value.SqlInt(data.len()))
    else => {
      let data = value_to_text(values[0])
      if data == null { return Ok(value.SqlNull) }
      Ok(value.SqlInt((data ?? b"").len()))
    }
  }
}

pure octet_length_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("octet_length")) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  Ok(value.SqlInt(bytes_or_empty(values[0]).len()))
}

pure lower_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("lower")) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  Ok(value.SqlText(bytes_or_empty(values[0]).lower()))
}

pure upper_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("upper")) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  let data = bytes_or_empty(values[0])
  var out: List[Int] = []
  var i = 0
  while i < data.len() {
    let b = data.byte_at(i) ?? 0
    if b >= 97 and b <= 122 {
      out += [b - 32]
    } else {
      out += [b]
    }
    i += 1
  }
  Ok(value.SqlText(bytes.from_ints(out) ?? b""))
}

pure minmax_function(values: List[value.Value], is_max: Bool, collation: value.Collation, name: Str) -> Result[value.Value?, failure.DbError] {
  if values.len() < 2 { return Err(wrong_arguments(name)) }
  for item in values {
    if is_null_value(item) { return Ok(value.SqlNull) }
  }
  var best = 0
  var i = 1
  while i < values.len() {
    let order = compare.compare_values(values[best], values[i], collation)
    if is_max {
      if order < 0 { best = i }
    } else {
      if order >= 0 { best = i }
    }
    i += 1
  }
  Ok(values[best])
}

pure nullif_function(values: List[value.Value], collation: value.Collation) -> Result[value.Value?, failure.DbError] {
  if values.len() != 2 { return Err(wrong_arguments("nullif")) }
  if compare.compare_values(values[0], values[1], collation) != 0 { return Ok(values[0]) }
  Ok(value.SqlNull)
}

pure quote_text(data: Bytes) -> Bytes {
  var out: List[Int] = [39]
  var i = 0
  while i < data.len() {
    let b = data.byte_at(i) ?? 0
    if b == 0 { break }
    if b == 39 {
      out += [39, 39]
    } else {
      out += [b]
    }
    i += 1
  }
  out += [39]
  bytes.from_ints(out) ?? b""
}

pure quote_real_bytes(real_value: Float) -> Bytes {
  if number.real_is_nan(real_value) { return bytes.from_text("null") }
  let bits = float_bits(real_value)
  if bits.word_shr(52).word_and(2047) == 2047 {
    if real_value < 0.0 { return bytes.from_text("-9.0e+999") }
    return bytes.from_text("9.0e+999")
  }
  match number.real_to_text(real_value) {
    value.SqlText(data) => data
    else => bytes.from_text("null")
  }
}

pure quote_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("quote")) }
  match values[0] {
    value.SqlNull => Ok(value.SqlText(bytes.from_text("NULL")))
    value.SqlInt(integer) => Ok(value.SqlText(number.integer_text(integer)))
    value.SqlReal(real_value) => Ok(value.SqlText(quote_real_bytes(real_value)))
    value.SqlText(data) => Ok(value.SqlText(quote_text(data)))
    value.SqlBlob(data) => Ok(value.SqlText(bytes.concat([bytes.from_text("X'"), bytes.from_text(data.hex().upper()), bytes.from_text("'")])))
  }
}

proc randomblob_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("randomblob")) }
  var size = value_to_int(values[0])
  if size < 1 { size = 1 }
  if size > MAX_LENGTH { return Err(too_big_failure()) }
  match random.bytes(size) {
    Ok(data) => Ok(value.SqlBlob(data))
    Err(_) => Err(failure.DbError.ResourceLimit(limit: "memory", message: "out of memory"))
  }
}

pure replace_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 3 { return Err(wrong_arguments("replace")) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  let input = bytes_or_empty(values[0])
  if is_null_value(values[1]) { return Ok(value.SqlNull) }
  let pattern = bytes_or_empty(values[1])
  if pattern.len() == 0 or (pattern.byte_at(0) ?? 0) == 0 { return Ok(value.SqlText(input)) }
  if is_null_value(values[2]) { return Ok(value.SqlNull) }
  let replacement = bytes_or_empty(values[2])
  let nstr = input.len()
  let npat = pattern.len()
  let nrep = replacement.len()
  var growth = 0
  var parts: List[Bytes] = []
  var search = 0
  var segment = 0
  while search <= nstr - npat {
    let found = input.find(pattern, search)
    if found == null { break }
    let at = found ?? 0
    if at > segment { parts += [input[segment..at]] }
    var repeat_count = 1
    var cursor = at + npat
    if cursor + npat <= nstr {
      match bytes.repeat_prefix_count(input[cursor..], pattern) {
        Ok(extra) => {
          repeat_count += extra
          cursor += extra * npat
        }
        Err(_) => ()
      }
    }
    if nrep > npat {
      growth += repeat_count * (nrep - npat)
      if nstr + growth > MAX_LENGTH { return Err(too_big_failure()) }
    }
    match replacement.repeat(repeat_count) {
      Ok(repeated) => parts += [repeated]
      Err(_) => return Err(too_big_failure())
    }
    segment = cursor
    search = cursor
  }
  if segment < nstr { parts += [input[segment..]] }
  Ok(value.SqlText(bytes.concat(parts)))
}

pure round_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  let argc = values.len()
  if argc != 1 and argc != 2 { return Err(wrong_arguments("round")) }
  var precision = 0
  if argc == 2 {
    if is_null_value(values[1]) { return Ok(value.SqlNull) }
    precision = value_to_int(values[1])
    if precision > 30 { precision = 30 }
    if precision < 0 { precision = 0 }
  }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  let real_value = value_to_double(values[0])
  if real_value < -4503599627370496.0 or real_value > 4503599627370496.0 {
    return Ok(value.SqlReal(real_value))
  }
  if precision == 0 {
    let shifted = if real_value < 0.0 { real_value - 0.5 } else { real_value + 0.5 }
    return Ok(value.SqlReal(number.real_to_integer(shifted).float()))
  }
  Ok(value.SqlReal(round_fixed(real_value, precision)))
}

pure substr_function(values: List[value.Value], name: Str) -> Result[value.Value?, failure.DbError] {
  let argc = values.len()
  if argc != 2 and argc != 3 { return Err(wrong_arguments(name)) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  let is_blob = is_blob_value(values[0])
  let data = bytes_or_empty(values[0])
  if is_blob and data.len() == 0 { return Ok(value.SqlNull) }
  var p1 = value_to_int(values[1])
  var length = 0
  if is_blob {
    length = data.len()
  } else if p1 < 0 {
    length = skip_utf8_character_count(data)
  }
  var p2 = LARGEST_INT
  if argc == 3 {
    p2 = value_to_int(values[2])
    if p2 == 0 and is_null_value(values[2]) { return Ok(value.SqlNull) }
  }
  if p1 == 0 and is_null_value(values[1]) { return Ok(value.SqlNull) }
  if p1 < 0 {
    p1 += length
    if p1 < 0 {
      if p2 < 0 {
        p2 = 0
      } else {
        p2 += p1
      }
      p1 = 0
    }
  } else if p1 > 0 {
    p1 -= 1
  } else if p2 > 0 {
    p2 -= 1
  }
  if p2 < 0 {
    if p2 < 0 - p1 {
      p2 = p1
    } else {
      p2 = 0 - p2
    }
    p1 -= p2
  }
  if is_blob {
    if p1 >= data.len() {
      return Ok(value.SqlBlob(b""))
    }
    if p2 > data.len() - p1 { p2 = data.len() - p1 }
    return Ok(value.SqlBlob(data[p1..p1 + p2]))
  }
  var pos = 0
  var remaining = p1
  while remaining > 0 and pos < data.len() {
    let b = data.byte_at(pos) ?? 0
    if b >= 1 and b <= 127 {
      pos += 1
    } else if b == 0 {
      break
    } else {
      pos += 1
      while pos < data.len() and ((data.byte_at(pos) ?? 0).word_and(192)) == 128 { pos += 1 }
    }
    remaining -= 1
  }
  var end = pos
  var count_left = p2
  while count_left > 0 and end < data.len() {
    let b = data.byte_at(end) ?? 0
    if b >= 1 and b <= 127 {
      end += 1
    } else if b == 0 {
      break
    } else {
      end += 1
      while end < data.len() and ((data.byte_at(end) ?? 0).word_and(192)) == 128 { end += 1 }
    }
    count_left -= 1
  }
  Ok(value.SqlText(data[pos..end]))
}

pure trim_function(values: List[value.Value], cut_left: Bool, cut_right: Bool, name: Str) -> Result[value.Value?, failure.DbError] {
  let argc = values.len()
  if argc != 1 and argc != 2 { return Err(wrong_arguments(name)) }
  if is_null_value(values[0]) { return Ok(value.SqlNull) }
  let input = bytes_or_empty(values[0])
  var chars: List[Bytes] = [bytes.from_text(" ")]
  if argc == 2 {
    if is_null_value(values[1]) { return Ok(value.SqlNull) }
    chars = charset_characters(bytes_or_empty(values[1]))
  }
  if chars.len() == 0 { return Ok(value.SqlText(input)) }
  var start = 0
  var end = input.len()
  if cut_left {
    var going = true
    while going and start < end {
      going = false
      for piece in chars {
        if piece.len() <= end - start and bytes_match_at(input, start, piece) {
          start += piece.len()
          going = true
          break
        }
      }
    }
  }
  if cut_right {
    var going = true
    while going and start < end {
      going = false
      for piece in chars {
        if piece.len() <= end - start and bytes_match_at(input, end - piece.len(), piece) {
          end -= piece.len()
          going = true
          break
        }
      }
    }
  }
  Ok(value.SqlText(input[start..end]))
}

pure like_glob_function(values: List[value.Value], is_glob: Bool) -> Result[value.Value?, failure.DbError] {
  let name = if is_glob { "glob" } else { "like" }
  let argc = values.len()
  if is_glob {
    if argc != 2 { return Err(wrong_arguments(name)) }
  } else {
    if argc != 2 and argc != 3 { return Err(wrong_arguments(name)) }
  }
  let pattern_text = value_to_text(values[0])
  let pattern_length = if pattern_text == null { 0 } else { (pattern_text ?? b"").len() }
  if pattern_length > LIKE_PATTERN_LIMIT { return Err(sql_failure("LIKE or GLOB pattern too complex")) }
  var match_all = if is_glob { 42 } else { 37 }
  var match_one = if is_glob { 63 } else { 95 }
  var match_other = if is_glob { 91 } else { 0 }
  let no_case = !is_glob
  let has_set = is_glob
  if !is_glob and argc == 3 {
    if is_null_value(values[2]) { return Ok(value.SqlNull) }
    let escape_text = value_to_text(values[2])
    if escape_text == null { return Ok(value.SqlNull) }
    let escape_bytes = escape_text ?? b""
    if utf8_char_count_c(escape_bytes) != 1 {
      return Err(sql_failure("ESCAPE expression must be a single character"))
    }
    let read = utf8_read(escape_bytes, 0)
    let escape = read.code
    match_other = escape
    if escape == match_all { match_all = 0 }
    if escape == match_one { match_one = 0 }
  }
  let string_text = value_to_text(values[1])
  if pattern_text == null or string_text == null { return Ok(value.SqlNull) }
  let pattern = pattern_text ?? b""
  let text = string_text ?? b""
  let outcome = pattern_compare(pattern, 0, text, 0, match_all, match_one, no_case, match_other, has_set)
  if outcome == 0 { return Ok(value.SqlInt(1)) }
  Ok(value.SqlInt(0))
}

pure typeof_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("typeof")) }
  let label = match values[0] {
    value.SqlNull => "null"
    value.SqlInt(_) => "integer"
    value.SqlReal(_) => "real"
    value.SqlText(_) => "text"
    value.SqlBlob(_) => "blob"
  }
  Ok(value.SqlText(bytes.from_text(label)))
}

pure version_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 0 { return Err(wrong_arguments("sqlite_version")) }
  Ok(value.SqlText(bytes.from_text("3.54.1")))
}

pure zeroblob_function(values: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  if values.len() != 1 { return Err(wrong_arguments("zeroblob")) }
  var size = value_to_int(values[0])
  if size < 0 { size = 0 }
  if size > MAX_LENGTH { return Err(too_big_failure()) }
  match bytes.zero(size) {
    Ok(data) => Ok(value.SqlBlob(data))
    Err(_) => Err(failure.DbError.ResourceLimit(limit: "memory", message: "out of memory"))
  }
}

pure first_collation(args: List[relation.Operand]) -> value.Collation {
  for operand in args {
    if operand.collation != null { return operand.collation ?? value.Binary }
  }
  value.Binary
}

proc printf_function(values: List[value.Value], name: Str) -> Result[value.Value?, failure.DbError] {
  printf_fn.printf_function(values, name)
}

## Calls a scalar function by its lowercase name.
export proc call(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  var values: List[value.Value] = []
  for operand in args {
    values += [operand.value]
  }
  let kind = parse_scalar_name(name)
  if kind == Unknown { return Ok(null) }
  if values.len() > 1000 {
    return Err(failure.DbError.Sql(message: "too many arguments on function " + name))
  }
  match kind {
    Abs => return abs_function(values)
    Char => return char_function(values)
    Coalesce => return coalesce_function(values, name)
    Ifnull => return coalesce_function(values, name)
    Hex => return hex_function(values)
    Instr => return instr_function(values)
    Length => return length_function(values)
    Lower => return lower_function(values)
    Upper => return upper_function(values)
    Ltrim => return trim_function(values, true, false, name)
    Rtrim => return trim_function(values, false, true, name)
    Trim => return trim_function(values, true, true, name)
    Max => return minmax_function(values, true, first_collation(args), name)
    Min => return minmax_function(values, false, first_collation(args), name)
    Nullif => return nullif_function(values, first_collation(args))
    OctetLength => return octet_length_function(values)
    Quote => return quote_function(values)
    Randomblob => return randomblob_function(values)
    Replace => return replace_function(values)
    Round => return round_function(values)
    Substr => return substr_function(values, name)
    Substring => return substr_function(values, name)
    Typeof => return typeof_function(values)
    Zeroblob => return zeroblob_function(values)
    SqliteVersion => return version_function(values)
    Changes => return state_function(values, facts.changes, name)
    TotalChanges => return state_function(values, facts.total_changes, name)
    LastInsertRowid => return state_function(values, facts.last_rowid, name)
    Like => return like_glob_function(values, false)
    Glob => return like_glob_function(values, true)
    Printf => return printf_function(values, name)
    Format => return printf_function(values, name)
    Unknown => Ok(null)
  }
}
