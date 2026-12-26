##! SQLite 3.54.1 numeric text parsing and rendering over raw value bytes.

use src.contracts.value

## The result of SQLite's text-to-integer scan. code is sqlite3Atoi64's status: -1 no digits, 0 exact integer with optional trailing whitespace, 1 trailing non-space text, 2 out-of-range or malformed, 3 the positive value 9223372036854775808. value is the saturating integer SQLite assigns in every case.
export type IntegerScan = {value: Int, code: Int}

## Reports whether a byte is whitespace under SQLite's isspace test.
export pure is_space(byte: Int) -> Bool {
  byte == 32 or byte == 9 or byte == 10 or byte == 11 or byte == 12 or byte == 13
}

## Parses decimal text byte-for-byte as sqlite3Atoi64 does. The scan uses the whole byte string, so an embedded NUL is trailing non-space text.
export pure parse_integer_text(text: Bytes) -> IntegerScan {
  let n = text.len()
  var i = 0
  while i < n and is_space(text.byte_at(i) ?? 0) { i += 1 }
  var negative = false
  if i < n {
    let sign = text.byte_at(i) ?? 0
    if sign == 45 {
      negative = true
      i += 1
    } else if sign == 43 {
      i += 1
    }
  }
  let sign_at = i
  while i < n and (text.byte_at(i) ?? 0) == 48 { i += 1 }
  let digits_at = i
  var prefix = 0
  var count = 0
  var digit19 = 0
  while i < n {
    let digit = (text.byte_at(i) ?? 0) - 48
    if digit < 0 or digit > 9 { break }
    count += 1
    if count <= 18 {
      prefix = prefix * 10 + digit
    } else if count == 19 {
      digit19 = digit
    }
    i += 1
  }
  var code = 0
  if count == 0 and sign_at == digits_at {
    code = -1
  } else if i < n {
    var j = i
    while j < n {
      if !is_space(text.byte_at(j) ?? 0) {
        code = 1
        break
      }
      j += 1
    }
  }
  if count <= 18 {
    if negative {
      return IntegerScan(value: 0 - prefix, code: code)
    }
    return IntegerScan(value: prefix, code: code)
  }
  if count > 19 {
    if negative { return IntegerScan(value: -9223372036854775807 - 1, code: 2) }
    return IntegerScan(value: 9223372036854775807, code: 2)
  }
  let limit_prefix = 922337203685477580
  if prefix < limit_prefix or (prefix == limit_prefix and digit19 < 8) {
    let magnitude = prefix * 10 + digit19
    if negative { return IntegerScan(value: 0 - magnitude, code: code) }
    return IntegerScan(value: magnitude, code: code)
  }
  if negative and prefix == limit_prefix and digit19 == 8 {
    return IntegerScan(value: -9223372036854775807 - 1, code: code)
  }
  if !negative and prefix == limit_prefix and digit19 == 8 {
    return IntegerScan(value: 9223372036854775807, code: 3)
  }
  if negative { return IntegerScan(value: -9223372036854775807 - 1, code: 2) }
  IntegerScan(value: 9223372036854775807, code: 2)
}

## Renders an integer as SQLite's canonical decimal text.
export pure integer_text(number: Int) -> Bytes {
  if number == 0 { return bytes.from_text("0") }
  var magnitude = number
  var prefix = b""
  if number < 0 {
    prefix = b"-"
    if number == -9223372036854775807 - 1 {
      return bytes.from_text("-9223372036854775808")
    }
    magnitude = 0 - number
  }
  var digits = b""
  while magnitude > 0 {
    let digit = magnitude % 10
    magnitude /= 10
    digits = bytes.concat([bytes.from_text(f"{digit}"), digits])
    }
  bytes.concat([prefix, digits])
}

type U128 = {hi: Int, lo: Int}

const BASE_HI = [
  2147483648, 2684354560, 3355443200, 4194304000, 2621440000, 3276800000,
  4096000000, 2560000000, 3200000000, 4000000000, 2500000000, 3125000000,
  3906250000, 2441406250, 3051757812, 3814697265, 2384185791, 2980232238,
  3725290298, 2328306436, 2910383045, 3637978807, 2273736754, 2842170943,
  3552713678, 2220446049, 2775557561,
]
const BASE_LO = [
  0, 0, 0, 0, 0, 0,
  0, 0, 0, 0, 0, 0,
  0, 0, 2147483648, 2684354560, 67108864, 3305111552,
  1983905792, 2313682944, 2892103680, 393904128, 1856802816, 173519872,
  3438125312, 1075086496, 2417599944,
]
const SCALE_HI = [
  2152309932, 3477244234, 2808895523, 2269007733, 3665779701, 2961193260,
  2392032866, 3864537523, 3121748550, 2521728396, 4074071952, 3291009114,
  2658455991, 3435973836, 3469446951, 2802596928, 2263919769, 3657559652,
  2954553157, 2386669033, 3855871784, 3114748422, 2516073738, 4064936359,
  3283629441, 2652494738,
]
const SCALE_LO = [
  207098286, 1573795306, 955065889, 3793899112, 2425776200, 3291782636,
  2284516670, 74124026, 1357176299, 2444895829, 2873213602, 2759138892,
  2447408712, 3435973836, 4095741754, 2790157393, 3035159293, 443583977,
  2969692644, 4226531965, 707014273, 936259297, 532061401, 1022549199,
  166219527, 3034782633,
]
const SCALE_TAIL = [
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

pure multiply128(a: Int, b: Int) -> U128 {
  var al = [limb16(a, 0), limb16(a, 1), limb16(a, 2), limb16(a, 3)]
  var bl = [limb16(b, 0), limb16(b, 1), limb16(b, 2), limb16(b, 3)]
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
  U128(hi: high, lo: low)
}

pure add64(a: Int, b: Int) -> U128 {
  let a0 = lower32(a)
  let a1 = upper32(a)
  let b0 = lower32(b)
  let b1 = upper32(b)
  let s0 = a0 + b0
  let c0 = s0.word_shr(32)
  let low = join64(0, s0.word_and(4294967295))
  let s1 = a1 + b1 + c0
  U128(hi: join64(0, s1.word_shr(32)), lo: join64(s1.word_and(4294967295), low))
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

pure multiply160(a: Int, a_low: Int, b: Int) -> U128 {
  let product = multiply128(a, b)
  let tail = multiply128(join64(0, a_low), b)
  let addend = join64(lower32(tail.hi), upper32(tail.lo))
  let sum = add64(product.lo, addend)
  let high = add64(product.hi, sum.hi)
  U128(hi: high.lo, lo: upper32(sum.lo))
}

pure power_of_ten(p: Int) -> U128 {
  if p < 0 {
    if p == -1 {
      return U128(hi: join64(SCALE_HI[13], SCALE_LO[13]), lo: SCALE_TAIL[13])
    }
    let positive = 0 - p
    let g = 0 - ((positive + 26) / 27)
    let n = p - 27 * g
    let index = g + 13
    let scale = join64(SCALE_HI[index], SCALE_LO[index])
    if n == 0 { return U128(hi: scale, lo: SCALE_TAIL[index]) }
    let base = join64(BASE_HI[n], BASE_LO[n])
    var x = multiply160(scale, SCALE_TAIL[index], base)
    if x.hi.word_shr(63) == 0 {
      let carry = x.lo.word_shr(31).word_and(1)
      x = U128(hi: x.hi.word_shl(1).word_or(carry), lo: x.lo.word_shl(1).word_and(4294967295).word_or(1))
    }
    return x
  }
  if p < 27 {
    return U128(hi: join64(BASE_HI[p], BASE_LO[p]), lo: 0)
  }
  let g = p / 27
  let n = p % 27
  let index = g + 13
  let scale = join64(SCALE_HI[index], SCALE_LO[index])
  if n == 0 { return U128(hi: scale, lo: SCALE_TAIL[index]) }
  let base = join64(BASE_HI[n], BASE_LO[n])
  var y = multiply160(scale, SCALE_TAIL[index], base)
  if y.hi.word_shr(63) == 0 {
    let carry = y.lo.word_shr(31).word_and(1)
    y = U128(hi: y.hi.word_shl(1).word_or(carry), lo: y.lo.word_shl(1).word_and(4294967295).word_or(1))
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
  ])?
  bytes.unpack_float(data, 0, "binary64", "big") ?? 0.0
}

pure bits_from_float(value: Float) -> Int {
  let data = bytes.pack_float(value, "binary64", "big")?
  var bits = 0
  var i = 0
  while i < 8 {
    bits = bits.word_shl(8).word_or(data.byte_at(i) ?? 0)
    i += 1
  }
  bits
}

pure infinity_float() -> Float { float_from_bits(join64(2146435072, 0)) }

pure negate_float(value: Float) -> Float {
  float_from_bits(bits_from_float(value).word_xor(-9223372036854775807 - 1))
}

## Reports whether a real is NaN.
export pure real_is_nan(value: Float) -> Bool {
  let bits = bits_from_float(value)
  bits.word_shr(52).word_and(2047) == 2047 and bits.word_and(4503599627370495) != 0
}

## Converts a real to the integer SQLite's sqlite3RealToI64 returns, saturating at the int64 limits and truncating toward zero.
export pure real_to_integer(value: Float) -> Int {
  if value < -9223372036854774784.0 { return -9223372036854775807 - 1 }
  if value > 9223372036854774784.0 { return 9223372036854775807 }
  if value >= 0.0 { return value.floor() ?? 0 }
  value.ceil() ?? 0
}

## Reports whether SQLite's sqlite3RealSameAsInt holds for a real and the integer it converts to.
export pure real_same_as_integer(value: Float, integer: Int) -> Bool {
  value == 0.0 or (value == integer.float() and integer >= -2251799813685248 and integer < 2251799813685248)
}

## Converts text to the integer CAST(text AS INTEGER) yields, using the saturating Atoi64 result.
export pure cast_text_to_integer(text: Bytes) -> Int {
  parse_integer_text(text).value
}

## Converts text to the real CAST(text AS REAL) yields, using the AtoF prefix value.
export pure cast_text_to_real(text: Bytes) -> Float {
  parse_real_text(text).value
}

## Converts a real to the integer SQLite's sqlite3VdbeIntegerAffinity keeps, or returns the real unchanged when no lossless non-extreme integer exists.
export pure integer_affinity_real(real: Float) -> value.Value {
  if real_is_nan(real) { return value.SqlNull }
  let integer = real_to_integer(real)
  if real == integer.float() and integer > -9223372036854775807 - 1 and integer < 9223372036854775807 {
    return value.SqlInt(integer)
  }
  value.SqlReal(real)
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

type FpDigits = {value: Int, exponent: Int}

pure fp2_convert10(m: Int, e: Int) -> FpDigits {
  let p = 17 - pwr2to10(e + 63)
  let power = power_of_ten(p)
  let product = multiply128(m, power.hi)
  let shift = 0 - (e + pwr10to2(p) + 2)
  var h = product.hi
  if shift > 0 { h = h.word_shr(shift) } else if shift < 0 { h = h.word_shl(0 - shift) }
  let rounded = h + h.word_shl(1).word_and(2)
  FpDigits(value: rounded.word_shr(1), exponent: 0 - p)
}

## The result of SQLite's text-to-real scan. code is sqlite3AtoF's status: positive when the whole C string (up to the first NUL byte and trailing whitespace) is numeric, negative when only a prefix is numeric, and zero when no prefix is numeric. Low bits report whether a prefix exists (1), a decimal point or exponent appeared (2), the value is exactly zero (4), and the mantissa overflowed the accumulator (8).
export type RealScan = {value: Float, code: Int}

pure effective_length(text: Bytes) -> Int {
  var i = 0
  let n = text.len()
  while i < n and (text.byte_at(i) ?? 0) != 0 { i += 1 }
  i
}

pure byte_or_zero(text: Bytes, index: Int, limit: Int) -> Int {
  if index < limit { return text.byte_at(index) ?? 0 }
  0
}

pure times10_plus(value: Int, digit: Int) -> Int {
  if value <= 922337203685477579 {
    return value * 10 + digit
  }
  let product = multiply128(value, 10)
  add64(product.lo, digit).lo
}

## Parses text as sqlite3AtoF does, including its first-NUL termination and 19-digit mantissa truncation.
export pure parse_real_text(text: Bytes) -> RealScan {
  let n = effective_length(text)
  var i = 0
  var negative = false
  var s = 0
  var d = 0
  var state = 0
  let threshold = 1844674407370955160
  var starting = true
  while starting {
    starting = false
    var v = byte_or_zero(text, i, n) - 48
    if v >= 0 and v < 10 {
      state = 1
      s = v
      i += 1
      var continuing = true
      while continuing {
        let next = byte_or_zero(text, i, n) - 48
        if next < 0 or next > 9 { break }
        s = times10_plus(s, next)
        i += 1
        if compare64(s, threshold) >= 0 {
          state = 9
          while byte_or_zero(text, i, n) >= 48 and byte_or_zero(text, i, n) <= 57 {
            i += 1
            d += 1
          }
          continuing = false
        }
      }
    } else if byte_or_zero(text, i, n) == 45 {
      negative = true
      i += 1
      let next = byte_or_zero(text, i, n) - 48
      if next >= 0 and next < 10 {
        starting = true
        continue
      }
    } else if byte_or_zero(text, i, n) == 43 {
      i += 1
      let next = byte_or_zero(text, i, n) - 48
      if next >= 0 and next < 10 {
        starting = true
        continue
      }
    } else if is_space(byte_or_zero(text, i, n)) {
      while is_space(byte_or_zero(text, i, n)) { i += 1 }
      starting = true
      continue
    } else {
      s = 0
    }
  }
  if byte_or_zero(text, i, n) == 46 {
    i += 1
    let first = byte_or_zero(text, i, n) - 48
    if first >= 0 and first < 10 {
      state = state.word_or(1)
      var fraction_done = false
      while !fraction_done {
        let digit = byte_or_zero(text, i, n) - 48
        if compare64(s, threshold) < 0 {
          s = times10_plus(s, digit)
          d -= 1
        } else {
          state = 11
        }
        i += 1
        let following = byte_or_zero(text, i, n) - 48
        if following < 0 or following > 9 { fraction_done = true }
      }
    } else if state == 0 {
      return RealScan(value: 0.0, code: 0)
    }
    state = state.word_or(2)
  } else if state == 0 {
    return RealScan(value: 0.0, code: 0)
  }
  let exponent_char = byte_or_zero(text, i, n)
  if exponent_char == 101 or exponent_char == 69 {
    i += 1
    var exponent_negative = false
    if byte_or_zero(text, i, n) == 45 {
      exponent_negative = true
      i += 1
    } else if byte_or_zero(text, i, n) == 43 {
      i += 1
    }
    let exp_start = byte_or_zero(text, i, n) - 48
    if exp_start >= 0 and exp_start < 10 {
      var exponent = exp_start
      i += 1
      state = state.word_or(2)
      while byte_or_zero(text, i, n) >= 48 and byte_or_zero(text, i, n) <= 57 {
        let digit = byte_or_zero(text, i, n) - 48
        if exponent < 10000 { exponent = exponent * 10 + digit } else { exponent = 10000 }
        i += 1
      }
      if exponent_negative { d -= exponent } else { d += exponent }
    } else {
      i -= 1
    }
  }
  var result = 0.0
  if s == 0 {
    result = 0.0
    state = state.word_or(4)
  } else {
    result = fp10_convert2(s, d)
  }
  if negative { result = negate_float(result) }
  if i >= n { return RealScan(value: result, code: state) }
  if is_space(byte_or_zero(text, i, n)) {
    while is_space(byte_or_zero(text, i, n)) { i += 1 }
    if i >= n { return RealScan(value: result, code: state) }
  }
  RealScan(value: result, code: state - 16)
}

## The digits of a decoded real: negative marks the sign, special is 0 for finite, 1 for infinity and 2 for NaN, digits are the significant decimal digits most significant first, count is how many of them are significant, and point is the decimal point position relative to the first digit.
export type DecodedReal = {negative: Bool, special: Int, digits: List[Int], count: Int, point: Int}

pure digit_at(digits: List[Int], index: Int, count: Int) -> Int {
  if index < 0 or index >= count or index >= digits.len() { return 0 }
  digits[index]
}

pure digits_of_int(value: Int) -> List[Int] {
  let text = integer_text(value)
  var result: List[Int] = []
  var i = 0
  while i < text.len() {
    result += [(text.byte_at(i) ?? 0) - 48]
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

pure fp2_convert10_digits(m: Int, e: Int, n: Int) -> FpDigits {
  let p = n - 1 - pwr2to10(e + 63)
  let power = power_of_ten(p)
  let product = multiply128(m, power.hi)
  var h = product.hi
  if n == 18 {
    let shift = 0 - (e + pwr10to2(p) + 2)
    if shift > 0 { h = h.word_shr(shift) } else if shift < 0 { h = h.word_shl(0 - shift) }
    let rounded = h + h.word_shl(1).word_and(2)
    FpDigits(value: rounded.word_shr(1), exponent: 0 - p)
  } else {
    let shift = 0 - (e + pwr10to2(p) + 1)
    if shift > 0 { h = h.word_shr(shift) } else if shift < 0 { h = h.word_shl(0 - shift) }
    FpDigits(value: h, exponent: 0 - p)
  }
}

## Decodes a real into decimal digits the way SQLite's sqlite3FpDecode does, rounding to i_round_in significant digits within max_round.
export pure decode_fp(value: Float, i_round_in: Int, max_round: Int) -> DecodedReal {
  var negative = value < 0.0
  var positive = value
  if negative { positive = negate_float(positive) }
  if !negative and positive == 0.0 {
    return DecodedReal(negative: false, special: 0, digits: [0], count: 1, point: 1)
  }
  let bits = bits_from_float(positive)
  let exponent_field = bits.word_shr(52).word_and(2047)
  let fraction = bits.word_and(4503599627370495)
  if exponent_field == 2047 {
    if fraction != 0 {
      return DecodedReal(negative: false, special: 2, digits: [], count: 0, point: 0)
    }
    return DecodedReal(negative: negative, special: 1, digits: [], count: 0, point: 0)
  }
  var mantissa = 0
  var exponent = 0
  if exponent_field == 0 {
    let shift = leading_zeros64(fraction)
    mantissa = fraction.word_shl(shift)
    exponent = -1074 - shift
  } else {
    mantissa = fraction.word_shl(11).word_or(-9223372036854775807 - 1)
    exponent = exponent_field - 1086
  }
  let n_digits = if i_round_in <= 0 or i_round_in >= 18 { 18 } else { i_round_in + 1 }
  let converted = fp2_convert10_digits(mantissa, exponent, n_digits)
  var digits = digits_of_int(converted.value)
  var count = digits.len()
  var point = count + converted.exponent
  var i_round = i_round_in
  if i_round <= 0 {
    i_round = point - i_round
    if i_round == 0 and (digits[0] ?? 0) >= 5 {
      i_round = 1
      digits = [0] + digits
      count += 1
      point += 1
    }
  }
  if i_round > 0 and (i_round < count or count > max_round) {
    if i_round > max_round { i_round = max_round }
    if i_round == 17 {
      if digit_at(digits, 15, count) == 9 and digit_at(digits, 14, count) == 9 {
        var jj = 14
        while jj > 0 and digit_at(digits, jj - 1, count) == 9 { jj -= 1 }
        var v2 = 1
        if jj > 0 { v2 = prefix_value(digits, jj) + 1 }
        if positive == fp10_convert2(v2, converted.exponent + count - jj) {
          i_round = jj + 1
        }
      } else if point >= count or (digit_at(digits, 15, count) == 0 and digit_at(digits, 14, count) == 0 and digit_at(digits, 13, count) == 0) {
        var jj = 13
        while jj > 1 and digit_at(digits, jj - 1, count) == 0 { jj -= 1 }
        let v2 = prefix_value(digits, jj)
        if positive == fp10_convert2(v2, converted.exponent + count - jj) {
          i_round = jj + 1
        }
      }
    }
    var new_count = i_round
    if digit_at(digits, i_round, count) >= 5 {
      var j = i_round - 1
      var carrying = true
      while carrying {
        let raised = digits[j] + 1
        if raised <= 9 {
          digits[j] = raised
          carrying = false
        } else {
          digits[j] = 0
          if j == 0 {
            digits = [1] + digits
            new_count += 1
            point += 1
            carrying = false
          } else {
            j -= 1
          }
        }
      }
    }
    count = new_count
  }
  while count > 1 and digit_at(digits, count - 1, count) == 0 { count -= 1 }
  DecodedReal(negative: negative, special: 0, digits: digits, count: count, point: point)
}

pure decode_real(value: Float) -> DecodedReal {
  var negative = value < 0.0
  var positive = value
  if negative { positive = negate_float(positive) }
  let bits = bits_from_float(positive)
  let exponent_field = bits.word_shr(52).word_and(2047)
  let fraction = bits.word_and(4503599627370495)
  if exponent_field == 2047 {
    if fraction != 0 {
      return DecodedReal(negative: false, special: 2, digits: [], count: 0, point: 0)
    }
    return DecodedReal(negative: negative, special: 1, digits: [], count: 0, point: 0)
  }
  if positive == 0.0 {
    return DecodedReal(negative: false, special: 0, digits: [0], count: 1, point: 1)
  }
  var mantissa = 0
  var exponent = 0
  if exponent_field == 0 {
    let shift = leading_zeros64(fraction)
    mantissa = fraction.word_shl(shift)
    exponent = -1074 - shift
  } else {
    mantissa = fraction.word_shl(11).word_or(-9223372036854775807 - 1)
    exponent = exponent_field - 1086
  }
  let converted = fp2_convert10(mantissa, exponent)
  var digits = digits_of_int(converted.value)
  var count = digits.len()
  var point = count + converted.exponent
  if 17 < count or count > 20 {
    var round = 17
    let d15 = digit_at(digits, 15, count)
    let d14 = digit_at(digits, 14, count)
    let d13 = digit_at(digits, 13, count)
    if d15 == 9 and d14 == 9 {
      var jj = 14
      while jj > 0 and digit_at(digits, jj - 1, count) == 9 { jj -= 1 }
      var v2 = 1
      if jj > 0 { v2 = prefix_value(digits, jj) + 1 }
      if positive == fp10_convert2(v2, converted.exponent + count - jj) {
        round = jj + 1
      }
    } else if point >= count or (d15 == 0 and d14 == 0 and d13 == 0) {
      var jj = 13
      while jj > 0 and digit_at(digits, jj - 1, count) == 0 { jj -= 1 }
      let v2 = prefix_value(digits, jj)
      if positive == fp10_convert2(v2, converted.exponent + count - jj) {
        round = jj + 1
      }
    }
    let round_digit = digit_at(digits, round, count)
    count = round
    if round_digit >= 5 {
      var j = round - 1
      var carrying = true
      while carrying {
        let raised = digits[j] + 1
        if raised <= 9 {
          digits[j] = raised
          carrying = false
        } else {
          digits[j] = 0
          if j == 0 {
            digits = [1, @digits]
            count += 1
            point += 1
            carrying = false
          } else {
            j -= 1
          }
        }
      }
    }
  }
  while count > 0 and digit_at(digits, count - 1, count) == 0 { count -= 1 }
  DecodedReal(negative: negative, special: 0, digits:, count:, point:)
}

pure digit_byte(digit: Int) -> Int { 48 + digit }

pure trim_zeros(buffer: List[Int]) -> List[Int] {
  var end = buffer.len()
  while end > 0 and buffer[end - 1] == 48 { end -= 1 }
  if end > 0 and buffer[end - 1] == 46 {
    var result = buffer[..end]
    result += [48]
    return result
  }
  buffer[..end]
}

## Renders a real as SQLite 3.54.1 renders %!.17g text. NaN becomes Null, infinities render as Inf and -Inf, negative zero renders as 0.0, and the result is SqlText bytes.
export pure real_to_text(value: Float) -> value.Value {
  let decoded = decode_real(value)
  if decoded.special == 2 { return value.SqlNull }
  if decoded.special == 1 {
    if decoded.negative { return value.SqlText(b"-Inf") }
    return value.SqlText(b"Inf")
  }
  var buffer: List[Int] = []
  if decoded.negative { buffer += [45] }
  let point = decoded.point
  let exponent = point - 1
  if exponent < -4 or exponent > 16 {
    buffer += [digit_byte(decoded.digits[0]), 46]
    var i = 1
    while i < decoded.count {
      buffer += [digit_byte(decoded.digits[i])]
      i += 1
    }
    buffer = trim_zeros(buffer)
    buffer += [101]
    var magnitude = exponent
    if magnitude < 0 {
      buffer += [45]
      magnitude = 0 - magnitude
    } else {
      buffer += [43]
    }
    if magnitude >= 100 {
      buffer += [digit_byte(magnitude / 100)]
      magnitude = magnitude % 100
    }
    buffer += [digit_byte(magnitude / 10), digit_byte(magnitude % 10)]
    return value.SqlText(bytes.from_ints(buffer)?)
  }
  var precision = 16 - exponent
  var fractional_start = 0
  var after_point = exponent
  if exponent < 0 {
    buffer += [48]
  } else {
    fractional_start = exponent + 1
    if fractional_start > decoded.count { fractional_start = decoded.count }
    var i = 0
    while i < fractional_start {
      buffer += [digit_byte(decoded.digits[i])]
      i += 1
    }
    after_point = exponent - fractional_start
    if after_point >= 0 {
      var k = 0
      while k <= after_point {
        buffer += [48]
        k += 1
      }
      after_point = -1
    }
  }
  buffer += [46]
  if after_point < -1 and precision > 0 {
    var zeroes = -1 - after_point
    if zeroes > precision { zeroes = precision }
    var k = 0
    while k < zeroes {
      buffer += [48]
      k += 1
    }
    precision -= zeroes
  }
  if precision > 0 {
    var remaining = decoded.count - fractional_start
    if remaining < 0 { remaining = 0 }
    if remaining > precision { remaining = precision }
    var k = 0
    while k < remaining {
      buffer += [digit_byte(decoded.digits[fractional_start + k])]
      k += 1
    }
  }
  buffer = trim_zeros(buffer)
  value.SqlText(bytes.from_ints(buffer)?)
}
