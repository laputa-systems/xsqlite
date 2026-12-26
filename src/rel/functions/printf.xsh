##! SQLite's printf() and format() over SQL values, following sqlite3_str_vappendf: flags -, +, space, #, !, 0 and ,; widths and precisions including *; conversions d i u o x X p c s z q Q w j J r % e E f g G n. A missing argument reads as NULL, a format string or text argument stops at its first NUL byte, an unrecognized conversion ends the output there, and results beyond SQLite's string limit fail TooBig.

use src.contracts.failure
use src.contracts.value
use src.rel.value.number

const MAX_OUTPUT = 1000000000
const FP_PRECISION_LIMIT = 100000000
const SPACE = 32
const ZERO = 48
const PERCENT = 37
const MINUS = 45
const PLUS = 43
const DOT = 46
const QUOTE = 39
const DOUBLE_QUOTE = 34
const BACKSLASH = 92

enum PrintKind {
  KInvalid, KDecimal, KRadix, KOrdinal, KPointer, KExp, KFloat, KGeneric,
  KChar, KString, KEscapeQ, KEscapeQQuoted, KEscapeW, KEscapeJson, KEscapeJsonQuoted, KPercent, KSize,
}

type SpecInfo = {kind: PrintKind, base: Int, signed: Bool, upper: Bool, prefix_kind: Int}
type U64 = {hi: Int, lo: Int}
type ArgInt = {value: Int, used: Int}
type ArgReal = {value: Float, used: Int}
type ArgText = {value: Bytes?, used: Int}

pure spec_for(code: Int) -> SpecInfo {
  if code == 100 or code == 105 { return SpecInfo(kind: KDecimal, base: 10, signed: true, upper: false, prefix_kind: 0) }
  if code == 117 { return SpecInfo(kind: KDecimal, base: 10, signed: false, upper: false, prefix_kind: 0) }
  if code == 111 { return SpecInfo(kind: KRadix, base: 8, signed: false, upper: false, prefix_kind: 2) }
  if code == 120 { return SpecInfo(kind: KRadix, base: 16, signed: false, upper: false, prefix_kind: 1) }
  if code == 88 { return SpecInfo(kind: KRadix, base: 16, signed: false, upper: true, prefix_kind: 3) }
  if code == 112 { return SpecInfo(kind: KPointer, base: 16, signed: false, upper: true, prefix_kind: 1) }
  if code == 114 { return SpecInfo(kind: KOrdinal, base: 10, signed: true, upper: false, prefix_kind: 0) }
  if code == 101 { return SpecInfo(kind: KExp, base: 0, signed: true, upper: false, prefix_kind: 0) }
  if code == 69 { return SpecInfo(kind: KExp, base: 0, signed: true, upper: true, prefix_kind: 0) }
  if code == 102 { return SpecInfo(kind: KFloat, base: 0, signed: true, upper: false, prefix_kind: 0) }
  if code == 103 { return SpecInfo(kind: KGeneric, base: 0, signed: true, upper: false, prefix_kind: 0) }
  if code == 71 { return SpecInfo(kind: KGeneric, base: 0, signed: true, upper: true, prefix_kind: 0) }
  if code == 99 { return SpecInfo(kind: KChar, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 115 or code == 122 { return SpecInfo(kind: KString, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 113 { return SpecInfo(kind: KEscapeQ, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 81 { return SpecInfo(kind: KEscapeQQuoted, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 119 { return SpecInfo(kind: KEscapeW, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 106 { return SpecInfo(kind: KEscapeJson, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 74 { return SpecInfo(kind: KEscapeJsonQuoted, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 37 { return SpecInfo(kind: KPercent, base: 0, signed: false, upper: false, prefix_kind: 0) }
  if code == 110 { return SpecInfo(kind: KSize, base: 0, signed: false, upper: false, prefix_kind: 0) }
  SpecInfo(kind: KInvalid, base: 0, signed: false, upper: false, prefix_kind: 0)
}

pure value_to_int(item: value.Value) -> Int {
  match item {
    value.SqlNull => 0
    value.SqlInt(integer) => integer
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return -9223372036854775807 - 1 }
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

pure truncate_nul(data: Bytes) -> Bytes {
  var i = 0
  while i < data.len() and (data.byte_at(i) ?? 0) != 0 { i += 1 }
  data[..i]
}

pure value_to_text(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => truncate_nul(number.integer_text(integer)),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => truncate_nul(data),
      else => null,
    },
    value.SqlText(data) => truncate_nul(data),
    value.SqlBlob(data) => truncate_nul(data),
  }
}

pure next_int(items: List[value.Value], used: Int) -> ArgInt {
  if used >= items.len() { return ArgInt(value: 0, used: used) }
  ArgInt(value: value_to_int(items[used]), used: used + 1)
}

pure next_real(items: List[value.Value], used: Int) -> ArgReal {
  if used >= items.len() { return ArgReal(value: 0.0, used: used) }
  ArgReal(value: value_to_double(items[used]), used: used + 1)
}

pure next_text(items: List[value.Value], used: Int) -> ArgText {
  if used >= items.len() { return ArgText(value: null, used: used) }
  ArgText(value: value_to_text(items[used]), used: used + 1)
}

pure byte_at(data: Bytes, pos: Int) -> Int {
  if pos < 0 or pos >= data.len() { return 0 }
  data.byte_at(pos) ?? 0
}

pure bytes_to_ints(data: Bytes) -> List[Int] {
  var out: List[Int] = []
  var i = 0
  while i < data.len() {
    out += [data.byte_at(i) ?? 0]
    i += 1
  }
  out
}

pure append_repeat(out_in: List[Int], byte: Int, count: Int) -> List[Int] {
  var out = out_in
  var i = 0
  while i < count {
    out += [byte]
    i += 1
  }
  out
}

pure digit_char(digit: Int, upper: Bool) -> Int {
  if digit < 10 { return 48 + digit }
  if upper { return 55 + digit }
  87 + digit
}

pure unsigned_bits(item: Int) -> U64 {
  U64(hi: item.word_shr(32).word_and(4294967295), lo: item.word_and(4294967295))
}

pure negated_bits(item: Int) -> U64 {
  let inverted = item.word_xor(-1)
  let lo = inverted.word_and(4294967295)
  let hi = inverted.word_shr(32).word_and(4294967295)
  var new_lo = lo + 1
  var new_hi = hi
  if new_lo > 4294967295 {
    new_lo = new_lo - 4294967296
    new_hi = hi + 1
  }
  U64(hi: new_hi, lo: new_lo)
}

pure u64_digits(item: U64, base: Int, upper: Bool) -> List[Int] {
  var hi = item.hi
  var lo = item.lo
  if hi == 0 and lo == 0 { return [ZERO] }
  var reversed: List[Int] = []
  while hi != 0 or lo != 0 {
    let hi_q = hi / base
    let hi_r = hi % base
    let combined = hi_r * 4294967296 + lo
    let lo_q = combined / base
    let rem = combined % base
    reversed += [digit_char(rem, upper)]
    hi = hi_q
    lo = lo_q
  }
  var out: List[Int] = []
  var i = reversed.len()
  while i > 0 {
    i -= 1
    out += [reversed[i]]
  }
  out
}

pure u64_is_zero(item: U64) -> Bool {
  item.hi == 0 and item.lo == 0
}

pure u64_mod(item: U64, divisor: Int) -> Int {
  if item.hi == 0 { return item.lo % divisor }
  let hi_mod = (item.hi % divisor) * (4294967296 % divisor)
  (hi_mod + item.lo % divisor) % divisor
}

pure ordinal_suffix(magnitude: U64) -> List[Int] {
  let rem10 = u64_mod(magnitude, 10)
  let rem100 = u64_mod(magnitude, 100)
  var x = rem10
  if x >= 4 or (rem100 / 10) == 1 { x = 0 }
  if x == 0 { return [116, 104] }
  if x == 1 { return [115, 116] }
  if x == 2 { return [110, 100] }
  [114, 100]
}

pure insert_thousands(digits: List[Int], separator: Int) -> List[Int] {
  var out: List[Int] = []
  let length = digits.len()
  var i = 0
  while i < length {
    if i > 0 and (length - i) % 3 == 0 {
      out += [separator]
    }
    out += [digits[i]]
    i += 1
  }
  out
}

pure prefix_bytes(prefix_kind: Int) -> List[Int] {
  if prefix_kind == 1 { return [48, 120] }
  if prefix_kind == 2 { return [48] }
  if prefix_kind == 3 { return [48, 88] }
  []
}

pure pad_field(field: List[Int], width: Int, leftjustify: Bool, zeropad: Bool, has_sign: Bool) -> Result[List[Int], failure.DbError] {
  if width > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
  if field.len() >= width { return Ok(field) }
  let pad = width - field.len()
  var out: List[Int] = []
  if leftjustify {
    out = field
    out = append_repeat(out, SPACE, pad)
    return Ok(out)
  }
  if !zeropad {
    out = append_repeat(out, SPACE, pad)
    out += field
    return Ok(out)
  }
  let adjust = if has_sign and field.len() > 0 { 1 } else { 0 }
  var i = 0
  while i < adjust {
    out += [field[i]]
    i += 1
  }
  out = append_repeat(out, ZERO, pad)
  while i < field.len() {
    out += [field[i]]
    i += 1
  }
  Ok(out)
}

pure skip_utf8(data: Bytes, pos: Int) -> Int {
  let first = data.byte_at(pos) ?? 0
  var step = 1
  if first.word_and(240) == 240 { step = 4 } else if first.word_and(224) == 224 { step = 3 } else if first.word_and(192) == 192 { step = 2 }
  if pos + step > data.len() { return data.len() }
  pos + step
}

pure json_control_escape(ch: Int) -> List[Int] {
  if ch == 8 { return [98] }
  if ch == 9 { return [116] }
  if ch == 10 { return [110] }
  if ch == 12 { return [102] }
  if ch == 13 { return [114] }
  [117, 48, 48, digit_char(ch.word_shr(4).word_and(15), false), digit_char(ch.word_and(15), false)]
}

pure limit_utf8_chars(data: Bytes, chars: Int) -> Int {
  var idx = 0
  var count = 0
  while count < chars and idx < data.len() {
    idx = skip_utf8(data, idx)
    count += 1
  }
  idx
}

pure width_extra_bytes(data: List[Int]) -> Int {
  var extra = 0
  var i = 0
  while i < data.len() {
    if ((data[i] ?? 0).word_and(192)) == 128 { extra += 1 }
    i += 1
  }
  extra
}

pure append_utf8_width(out: List[Int], field: List[Int], width_in: Int, leftjustify: Bool) -> Result[List[Int], failure.DbError] {
  var width = width_in
  if width > 0 { width += width_extra_bytes(field) }
  let padded = pad_field(field, width, leftjustify, false, false)?
  if out.len() + padded.len() > MAX_OUTPUT {
    return Err(failure.DbError.TooBig(message: "string or blob too big"))
  }
  var result = out
  result += padded
  Ok(result)
}

## Formats values through SQLite's printf rules, returning text, or null when the format argument is NULL.
export proc printf_function(values: List[value.Value], name: Str) -> Result[value.Value?, failure.DbError] {
  if values.len() == 0 {
    if name == "printf" {
      let absent: value.Value? = value.SqlNull
      return Ok(absent)
    }
    return Err(failure.DbError.Sql(message: f"wrong number of arguments to function {name}()"))
  }
  let format_opt = value_to_text(values[0])
  if format_opt == null {
    let absent: value.Value? = value.SqlNull
    return Ok(absent)
  }
  let fmt = format_opt ?? b""
  let n = fmt.len()
  var out: List[Int] = []
  var used = 1
  var i = 0
  var stop = false
  while i < n and !stop {
    let byte = fmt.byte_at(i) ?? 0
    if byte != PERCENT {
      out += [byte]
      i += 1
      continue
    }
    i += 1
    if i >= n {
      out += [PERCENT]
      break
    }
    var leftjustify = false
    var prefix_byte = 0
    var altform = false
    var altform2 = false
    var zeropad = false
    var thousand = 0
    var width = 0
    var precision = -1
    var done = false
    var c = byte_at(fmt, i)
    while !done {
      if c == MINUS {
        leftjustify = true
        i += 1
        c = byte_at(fmt, i)
      } else if c == PLUS {
        prefix_byte = PLUS
        i += 1
        c = byte_at(fmt, i)
      } else if c == SPACE {
        prefix_byte = SPACE
        i += 1
        c = byte_at(fmt, i)
      } else if c == 35 {
        altform = true
        i += 1
        c = byte_at(fmt, i)
      } else if c == 33 {
        altform2 = true
        i += 1
        c = byte_at(fmt, i)
      } else if c == ZERO {
        zeropad = true
        i += 1
        c = byte_at(fmt, i)
      } else if c == 44 {
        thousand = 44
        i += 1
        c = byte_at(fmt, i)
      } else if c == 108 {
        i += 1
        c = byte_at(fmt, i)
        if c == 108 {
          i += 1
          c = byte_at(fmt, i)
        }
        done = true
      } else if c >= 49 and c <= 57 {
        var wx = c - 48
        i += 1
        c = byte_at(fmt, i)
        while c >= 48 and c <= 57 {
          wx = (wx * 10 + c - 48).word_and(4294967295)
          i += 1
          c = byte_at(fmt, i)
        }
        width = wx.word_and(2147483647)
        if c != DOT and c != 108 {
          done = true
        }
      } else if c == 42 {
        let got = next_int(values, used)
        used = got.used
        width = got.value
        if width < 0 {
          leftjustify = true
          width = if width >= -2147483647 { 0 - width } else { 0 }
        }
        i += 1
        c = byte_at(fmt, i)
        if c != DOT and c != 108 {
          done = true
        }
      } else if c == DOT {
        i += 1
        c = byte_at(fmt, i)
        if c == 42 {
          let got = next_int(values, used)
          used = got.used
          var p = got.value
          if p < 0 { p = if p >= -2147483647 { 0 - p } else { -1 } }
          precision = p
          i += 1
          c = byte_at(fmt, i)
          if c != 108 { done = true }
        } else {
          var px = 0
          while c >= 48 and c <= 57 {
            px = (px * 10 + c - 48).word_and(4294967295)
            i += 1
            c = byte_at(fmt, i)
          }
          precision = px.word_and(2147483647)
          if c != 108 { done = true }
        }
      } else {
        done = true
      }
    }
    let info = spec_for(c)
    if info.kind == KInvalid {
      break
    }
    var field: List[Int] = []
    var sign_present = false
    var handled = false
    if info.kind == KDecimal or info.kind == KRadix or info.kind == KOrdinal or info.kind == KPointer {
      if info.kind != KDecimal and info.kind != KOrdinal {
        thousand = 0
      }
      var magnitude = U64(hi: 0, lo: 0)
      var sign = 0
      if info.signed {
        let got = next_int(values, used)
        used = got.used
        if got.value < 0 {
          magnitude = negated_bits(got.value)
          sign = MINUS
        } else {
          magnitude = unsigned_bits(got.value)
          sign = prefix_byte
        }
      } else {
        let got = next_int(values, used)
        used = got.used
        magnitude = unsigned_bits(got.value)
      }
      if u64_is_zero(magnitude) {
        altform = false
      }
      if zeropad and precision < width - (if sign != 0 { 1 } else { 0 }) {
        precision = width - (if sign != 0 { 1 } else { 0 })
      }
      if precision > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
      var digits = u64_digits(magnitude, info.base, info.upper)
      if info.kind == KOrdinal {
        let suffix = ordinal_suffix(magnitude)
        for piece in suffix {
          digits += [piece]
        }
      }
      let digit_len = digits.len()
      var body: List[Int] = []
      if precision > digit_len {
        body = append_repeat(body, ZERO, precision - digit_len)
      }
      if thousand != 0 {
        body += insert_thousands(digits, thousand)
      } else {
        body += digits
      }
      field = []
      if sign != 0 {
        field += [sign]
        sign_present = true
      }
      if altform and info.prefix_kind != 0 {
        field += prefix_bytes(info.prefix_kind)
      }
      field += body
    } else if info.kind == KExp or info.kind == KFloat or info.kind == KGeneric {
      let got = next_real(values, used)
      used = got.used
      let realvalue = got.value
      var prec = if precision < 0 { 6 } else { precision }
      if prec > FP_PRECISION_LIMIT { prec = FP_PRECISION_LIMIT }
      var i_round = 0
      if info.kind == KFloat {
        i_round = 0 - prec
      } else if info.kind == KGeneric {
        if prec == 0 { prec = 1 }
        i_round = prec
      } else {
        i_round = prec + 1
      }
      var decoded = number.decode_fp(realvalue, i_round, if altform2 { 20 } else { 16 })
      var special_text: List[Int] = []
      var is_special_text = false
      if decoded.special != 0 {
        if decoded.special == 2 {
          if zeropad {
            special_text = [110, 117, 108, 108]
          } else {
            special_text = [78, 97, 78]
          }
          is_special_text = true
        } else if zeropad {
          decoded = number.DecodedReal(negative: decoded.negative, special: 0, digits: [9], count: 1, point: 1000)
        } else {
          if decoded.negative {
            special_text = [MINUS, 73, 110, 102]
          } else if prefix_byte != 0 {
            special_text = [prefix_byte, 73, 110, 102]
          } else {
            special_text = [73, 110, 102]
          }
          is_special_text = true
        }
      }
      if is_special_text {
        let padded = pad_field(special_text, width, leftjustify, false, false)?
        if out.len() + padded.len() > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
        out += padded
        i += 1
        continue
      }
      let sign_zero_suppressed = decoded.negative and altform and prefix_byte == 0 and info.kind == KFloat and decoded.point <= i_round
      var prefix = 0
      if decoded.negative and !sign_zero_suppressed {
        prefix = MINUS
      } else if !decoded.negative {
        prefix = prefix_byte
      }
      let exp = decoded.point - 1
      var kind_now = info.kind
      var flag_rtz = false
      var remaining = prec
      if info.kind == KGeneric {
        remaining = prec - 1
        flag_rtz = !altform
        if exp < -4 or exp > remaining {
          kind_now = KExp
        } else {
          remaining = remaining - exp
          kind_now = KFloat
        }
      } else {
        flag_rtz = altform2
      }
      var e2 = if kind_now == KExp { 0 } else { decoded.point - 1 }
      if remaining > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
      let flag_dp = remaining > 0 or altform or altform2
      var acc: List[Int] = []
      if prefix != 0 {
        acc += [prefix]
        sign_present = true
      }
      var j = 0
      if e2 < 0 {
        acc += [ZERO]
      } else if thousand != 0 {
        while e2 >= 0 {
          let digit = if j < decoded.count { decoded.digits[j] ?? 0 } else { 0 }
          acc += [digit + 48]
          j += 1
          if e2 % 3 == 0 and e2 > 1 {
            acc += [thousand]
          }
          e2 -= 1
        }
      } else {
        j = e2 + 1
        if j > decoded.count { j = decoded.count }
        var k = 0
        while k < j {
          acc += [(decoded.digits[k] ?? 0) + 48]
          k += 1
        }
        e2 = e2 - j
        if e2 >= 0 {
          acc = append_repeat(acc, ZERO, e2 + 1)
          e2 = -1
        }
      }
      if flag_dp {
        acc += [DOT]
      }
      if e2 < -1 and remaining > 0 {
        var nn = -1 - e2
        if nn > remaining { nn = remaining }
        acc = append_repeat(acc, ZERO, nn)
        remaining = remaining - nn
      }
      if remaining > 0 {
        var nn = decoded.count - j
        if nn > remaining { nn = remaining }
        if nn > 0 {
          var k = j
          var taken = 0
          while taken < nn {
            acc += [(decoded.digits[k] ?? 0) + 48]
            k += 1
            taken += 1
          }
          remaining = remaining - nn
        }
        if remaining > 0 and !flag_rtz {
          acc = append_repeat(acc, ZERO, remaining)
        }
      }
      if flag_rtz and flag_dp {
        while acc.len() > 0 and (acc[acc.len() - 1] ?? 0) == ZERO {
          acc = acc[..acc.len() - 1]
        }
        if acc.len() > 0 and (acc[acc.len() - 1] ?? 0) == DOT {
          if altform2 {
            acc[acc.len() - 1] = ZERO
          } else {
            acc = acc[..acc.len() - 1]
          }
        }
      }
      if kind_now == KExp {
        var magnitude = exp
        if info.upper { acc += [69] } else { acc += [101] }
        if magnitude < 0 {
          acc += [MINUS]
          magnitude = 0 - magnitude
        } else {
          acc += [PLUS]
        }
        if magnitude >= 100 {
          acc += [48 + (magnitude / 100)]
          magnitude = magnitude % 100
        }
        acc += [48 + (magnitude / 10), 48 + (magnitude % 10)]
      }
      field = acc
    } else if info.kind == KPercent {
      field = [PERCENT]
    } else if info.kind == KSize {
      field = []
    } else if info.kind == KChar {
      let got = next_text(values, used)
      used = got.used
      var chbuf: List[Int] = []
      if got.value == null {
        chbuf = [0]
      } else {
        let text = got.value ?? b""
        let first = if text.len() > 0 { text.byte_at(0) ?? 0 } else { 0 }
        chbuf = [first]
        if first.word_and(192) == 192 {
          var idx = 1
          while chbuf.len() < 4 and idx < text.len() and ((text.byte_at(idx) ?? 0).word_and(192) == 128) {
            chbuf += [text.byte_at(idx) ?? 0]
            idx += 1
          }
        }
      }
      let length = chbuf.len()
      var width_now = width
      if precision > 1 {
        var n_prior = 1
        width_now = width_now - (precision - 1)
        if width_now > 1 and !leftjustify {
          out = append_repeat(out, SPACE, width_now - 1)
          width_now = 0
        }
        out += chbuf
        var remaining = precision - 1
        while remaining > 1 {
          if n_prior > remaining - 1 { n_prior = remaining - 1 }
          let copy_bytes = length * n_prior
          var copy: List[Int] = []
          var k = out.len() - copy_bytes
          while k < out.len() {
            copy += [out[k] ?? 0]
            k += 1
          }
          out += copy
          remaining = remaining - n_prior
          n_prior = n_prior * 2
        }
      }
      var padded_width = width_now
      if padded_width > 0 { padded_width += width_extra_bytes(chbuf) }
      let padded = pad_field(chbuf, padded_width, leftjustify, false, false)?
      if out.len() + padded.len() > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
      out += padded
      i += 1
      continue
    } else if info.kind == KString {
      let got = next_text(values, used)
      used = got.used
      let text = got.value ?? b""
      var length = text.len()
      if precision >= 0 {
        if altform2 {
          length = limit_utf8_chars(text, precision)
        } else if precision < length {
          length = precision
        }
      }
      let part = bytes_to_ints(text[..length])
      out = append_utf8_width(out, part, width, leftjustify)?
      i += 1
      continue
    } else if info.kind == KEscapeQ or info.kind == KEscapeQQuoted or info.kind == KEscapeW or info.kind == KEscapeJson or info.kind == KEscapeJsonQuoted {
      let got = next_text(values, used)
      used = got.used
      if info.kind == KEscapeJson or info.kind == KEscapeJsonQuoted {
        if got.value == null {
          if info.kind == KEscapeJsonQuoted {
            let empty_field: List[Int] = [110, 117, 108, 108]
            let padded = pad_field(empty_field, width, leftjustify, false, false)?
            if out.len() + padded.len() > MAX_OUTPUT { return Err(failure.DbError.TooBig(message: "string or blob too big")) }
            out += padded
          }
          i += 1
          continue
        }
        let text = got.value ?? b""
        var limit = if precision < 0 { text.len() } else if altform2 { limit_utf8_chars(text, precision) } else { precision }
        if limit > text.len() { limit = text.len() }
        var json_out: List[Int] = []
        if info.kind == KEscapeJsonQuoted { json_out += [DOUBLE_QUOTE] }
        var k = 0
        while k < limit {
          let ch = text.byte_at(k) ?? 0
          if ch <= 31 or ch == DOUBLE_QUOTE or ch == BACKSLASH {
            json_out += [BACKSLASH]
            if ch > 31 { json_out += [ch] } else { json_out += json_control_escape(ch) }
          } else {
            json_out += [ch]
          }
          k += 1
        }
        if info.kind == KEscapeJsonQuoted { json_out += [DOUBLE_QUOTE] }
        out = append_utf8_width(out, json_out, width, leftjustify)?
        i += 1
        continue
      }
      let is_quoted = info.kind == KEscapeQQuoted
      var real_q = QUOTE
      if info.kind == KEscapeW {
        real_q = DOUBLE_QUOTE
        altform = false
      }
      var need_quote = 0
      var text = b""
      if got.value == null {
        if is_quoted {
          text = bytes.from_text("NULL")
        } else {
          text = bytes.from_text("(NULL)")
        }
      } else {
        text = got.value ?? b""
        if is_quoted { need_quote = 1 }
      }
      var char_limit = text.len()
      if precision >= 0 {
        if altform2 {
          char_limit = limit_utf8_chars(text, precision)
        } else if precision < char_limit {
          char_limit = precision
        }
      } else if altform2 {
        char_limit = limit_utf8_chars(text, text.len())
      }
      var use_alt = altform
      if altform {
        var n_ctrl = 0
        var scan = 0
        while scan < char_limit {
          let ch = text.byte_at(scan) ?? 0
          if ch <= 31 { n_ctrl += 1 }
          scan += 1
        }
        if n_ctrl > 0 or info.kind == KEscapeQ {
          if info.kind == KEscapeQQuoted { need_quote = 2 }
        } else {
          use_alt = false
        }
      }
      var built: List[Int] = []
      if need_quote == 2 {
        built += [117, 110, 105, 115, 116, 114, 40, 39]
      } else if need_quote == 1 {
        built += [QUOTE]
      }
      var scan = 0
      while scan < char_limit {
        let ch = text.byte_at(scan) ?? 0
        if use_alt {
          if ch == real_q {
            built += [ch, ch]
          } else if ch == BACKSLASH {
            built += [BACKSLASH, BACKSLASH]
          } else if ch <= 31 {
            built += [BACKSLASH, 117, 48, 48, if ch >= 16 { 49 } else { ZERO }, digit_char(ch.word_and(15), false)]
          } else {
            built += [ch]
          }
        } else {
          built += [ch]
          if ch == real_q { built += [ch] }
        }
        scan += 1
      }
      if need_quote == 2 {
        built += [QUOTE, 41]
      } else if need_quote == 1 {
        built += [QUOTE]
      }
      out = append_utf8_width(out, built, width, leftjustify)?
      i += 1
      continue
    } else {
      handled = true
    }
    let _ = handled
    if out.len() + field.len() > MAX_OUTPUT {
      return Err(failure.DbError.TooBig(message: "string or blob too big"))
    }
    let padded = pad_field(field, width, leftjustify, zeropad, sign_present)?
    if out.len() + padded.len() > MAX_OUTPUT {
      return Err(failure.DbError.TooBig(message: "string or blob too big"))
    }
    out += padded
    i += 1
  }
  let _ = stop
  if out.len() > MAX_OUTPUT {
    return Err(failure.DbError.TooBig(message: "string or blob too big"))
  }
  let data = match bytes.from_ints(out) {
    Ok(found) => found,
    Err(error) => { return Err(failure.DbError.Misuse(message: error.message)) },
  }
  let rendered: value.Value? = value.SqlText(data)
  Ok(rendered)
}
