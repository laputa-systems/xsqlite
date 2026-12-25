##! SQLite 3.54.1 aggregate accumulators for count, sum, total, avg, min, max, group_concat, string_agg, json_group_array and json_group_object.
##! start selects an accumulator by case-insensitive name and argument count; step folds one row of operands into the state; finish produces the SQL result or the error SQLite reports.
##! sum over integers fails with "integer overflow" unless a later non-integer input clears the overflow flag; floating sums use SQLite's Kahan-Babuska-Neumaier algorithm.
##! min and max keep the first extreme value under the argument operand's collation. json_group_array and json_group_object quote SqlText as JSON strings because value.Value carries no JSON subtype; valid JSONB SqlBlob inputs are translated to JSON text and other blobs fail with "JSON cannot hold BLOB values".

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.value.compare as value_order
use src.rel.value.number

const MIN_INT = -9223372036854775807 - 1
const MAX_INT = 9223372036854775807
const BIG_INT_BOUND = 4503599627370496

type CountAcc = {arity: Int, n: Int}
type SumAcc = {r_sum: Float, r_err: Float, i_sum: Int, count: Int, approx: Bool, overflowed: Bool}
type MinMaxAcc = {is_max: Bool, best: value.Value?, collation: value.Collation}
type ConcatAcc = {arity: Int, pieces: List[Bytes], count: Int}
type JsonAcc = {items: List[Bytes]}
type IntOutcome = {ok: Bool, value: Int}
type JsonbSize = {n: Int, sz: Int}
type JsonbPiece = {next: Int, text: Bytes}
type Unescape = {valid: Bool, length: Int}

## One aggregate call's running state. Variants are produced by start and consumed by step and finish; payloads are private.
export enum AggregateState {
  Count(CountAcc),
  Sum(SumAcc),
  Total(SumAcc),
  Avg(SumAcc),
  MinMax(MinMaxAcc),
  Concat(ConcatAcc),
  JsonArray(JsonAcc),
  JsonObject(JsonAcc),
}

pure sql_null_or_nan(item: value.Value) -> value.Value {
  match item {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { item }
    else => item
  }
}

pure is_sql_null(item: value.Value) -> Bool {
  match sql_null_or_nan(item) {
    value.SqlNull => true
    else => false
  }
}

pure checked_add(left: Int, right: Int) -> IntOutcome {
  if right > 0 and left > MAX_INT - right { return IntOutcome(ok: false, value: 0) }
  if right < 0 and left < MIN_INT - right { return IntOutcome(ok: false, value: 0) }
  IntOutcome(ok: true, value: left + right)
}

pure numeric_type(input: value.Value) -> value.Value {
  let normalized = sql_null_or_nan(input)
  match normalized {
    value.SqlText(data) => {
      let scan = number.parse_real_text(data)
      if scan.code <= 0 { return normalized }
      if scan.code.word_and(2) == 0 {
        let candidate = number.real_to_integer(scan.value)
        if number.real_same_as_integer(scan.value, candidate) { return value.SqlInt(candidate) }
        let integer_scan = number.parse_integer_text(data)
        if integer_scan.code == 0 { return value.SqlInt(integer_scan.value) }
      }
      value.SqlReal(scan.value)
    }
    else => normalized
  }
}

pure to_double(input: value.Value) -> Float {
  match input {
    value.SqlInt(integer) => integer.float()
    value.SqlReal(real_value) => real_value
    value.SqlText(data) => number.parse_real_text(data).value
    value.SqlBlob(data) => number.parse_real_text(data).value
    value.SqlNull => 0.0
  }
}

pure is_overflow(real_value: Float) -> Bool {
  if number.real_is_nan(real_value) { return true }
  real_value.abs() > 1.7976931348623157e308
}

pure real_sql_result(real_value: Float) -> value.Value {
  if number.real_is_nan(real_value) { return value.SqlNull }
  value.SqlReal(real_value)
}

pure kahan_step(acc: SumAcc, r: Float) -> SumAcc {
  var next = acc
  let s = next.r_sum
  let t = s + r
  if s.abs() > r.abs() {
    next.r_err = next.r_err + ((s - t) + r)
  } else {
    next.r_err = next.r_err + ((r - t) + s)
  }
  next.r_sum = t
  next
}

pure kahan_step_int(acc: SumAcc, integer: Int) -> SumAcc {
  if integer <= -BIG_INT_BOUND or integer >= BIG_INT_BOUND {
    let small = integer % 16384
    let big = integer - small
    let after_big = kahan_step(acc, big.float())
    kahan_step(after_big, small.float())
  } else {
    kahan_step(acc, integer.float())
  }
}

pure kahan_init(acc: SumAcc, integer: Int) -> SumAcc {
  var next = acc
  if integer <= -BIG_INT_BOUND or integer >= BIG_INT_BOUND {
    let small = integer % 16384
    next.r_sum = (integer - small).float()
    next.r_err = small.float()
  } else {
    next.r_sum = integer.float()
    next.r_err = 0.0
  }
  next
}

pure sum_step(acc: SumAcc, input: value.Value) -> Result[SumAcc, failure.DbError] {
  let typed = numeric_type(input)
  match typed {
    value.SqlNull => Ok(acc),
    else => {
      var next = acc
      next.count += 1
      if !next.approx {
        match typed {
          value.SqlInt(integer) => {
            let added = checked_add(next.i_sum, integer)
            if added.ok {
              next.i_sum = added.value
            } else {
              let previous_sum = next.i_sum
              next.overflowed = true
              next = kahan_init(next, previous_sum)
              next.approx = true
              next = kahan_step_int(next, integer)
            }
          }
          else => {
            let previous_sum = next.i_sum
            next = kahan_init(next, previous_sum)
            next.approx = true
            next = kahan_step(next, to_double(typed))
          }
        }
      } else {
        match typed {
          value.SqlInt(integer) => next = kahan_step_int(next, integer)
          else => {
            next.overflowed = false
            next = kahan_step(next, to_double(typed))
          }
        }
      }
      Ok(next)
    }
  }
}

pure combined_sum(acc: SumAcc) -> Float {
  if !acc.approx { return acc.i_sum.float() }
  if is_overflow(acc.r_err) { return acc.r_sum }
  acc.r_sum + acc.r_err
}

pure sum_finish(acc: SumAcc) -> Result[value.Value, failure.DbError] {
  if acc.count == 0 { return Ok(value.SqlNull) }
  if !acc.approx { return Ok(value.SqlInt(acc.i_sum)) }
  if acc.overflowed { return Err(failure.DbError.Sql(message: "integer overflow")) }
  Ok(real_sql_result(combined_sum(acc)))
}

pure avg_finish(acc: SumAcc) -> Result[value.Value, failure.DbError] {
  if acc.count == 0 { return Ok(value.SqlNull) }
  let total = combined_sum(acc)
  Ok(real_sql_result(total / acc.count.float()))
}

pure minmax_step(acc: MinMaxAcc, operand: relation.Operand) -> MinMaxAcc {
  var next = acc
  next.collation = operand.collation ?? value.Binary
  let candidate = sql_null_or_nan(operand.value)
  match candidate {
    value.SqlNull => next,
    else => {
      match next.best {
        null => {
          next.best = candidate
          next
        }
        else => {
          let previous = next.best ?? value.SqlNull
          let order = value_order.compare_values(previous, candidate, next.collation)
          if next.is_max {
            if order < 0 { next.best = candidate }
          } else {
            if order > 0 { next.best = candidate }
          }
          next
        }
      }
    }
  }
}

pure concat_text_bytes(item: value.Value) -> Bytes {
  match sql_null_or_nan(item) {
    value.SqlNull => b""
    value.SqlInt(integer) => number.integer_text(integer)
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data
      else => b""
    }
    value.SqlText(data) => data
    value.SqlBlob(data) => data
  }
}

pure concat_step(acc: ConcatAcc, args: List[relation.Operand]) -> Result[ConcatAcc, failure.DbError] {
  check_arg_count(args, acc.arity)?
  let item = sql_null_or_nan(args[0].value)
  match item {
    value.SqlNull => Ok(acc),
    else => {
      var pieces: List[Bytes] = []
      var index = 0
      while index < acc.pieces.len() {
        pieces += [acc.pieces[index]]
        index += 1
      }
      if acc.count > 0 {
        if acc.arity == 1 {
          pieces += [b","]
        } else {
          let separator = sql_null_or_nan(args[1].value)
          if separator != value.SqlNull {
            pieces += [concat_text_bytes(separator)]
          }
        }
      }
      pieces += [concat_text_bytes(item)]
      Ok(ConcatAcc(arity: acc.arity, pieces: pieces, count: acc.count + 1))
    }
  }
}

pure hex_nibble_ascii(nibble: Int) -> Int {
  if nibble < 10 { 48 + nibble } else { 97 + nibble - 10 }
}

pure json_append_control(target: List[Int], byte: Int) -> List[Int] {
  var out = target
  if byte == 8 {
    out += [92, 98]
  } else if byte == 9 {
    out += [92, 116]
  } else if byte == 10 {
    out += [92, 110]
  } else if byte == 12 {
    out += [92, 102]
  } else if byte == 13 {
    out += [92, 114]
  } else {
    out += [92, 117, 48, 48, hex_nibble_ascii(byte / 16), hex_nibble_ascii(byte % 16)]
  }
  out
}

pure json_quote_bytes(raw: Bytes) -> Bytes {
  var out: List[Int] = [34]
  var index = 0
  while index < raw.len() {
    let byte = raw.byte_at(index) ?? 0
    if byte == 34 {
      out += [92, 34]
    } else if byte == 92 {
      out += [92, 92]
    } else if byte < 32 {
      out = json_append_control(out, byte)
    } else {
      out += [byte]
    }
    index += 1
  }
  out += [34]
  bytes.from_ints(out) ?? b""
}

pure json_real_bytes(real_value: Float) -> Bytes {
  match number.real_to_text(real_value) {
    value.SqlText(data) => {
      if data == b"Inf" { return b"9.0e+999" }
      if data == b"-Inf" { return b"-9.0e+999" }
      data
    }
    else => b"null"
  }
}

pure c_string_prefix(data: Bytes) -> Bytes {
  var index = 0
  while index < data.len() and (data.byte_at(index) ?? 0) != 0 { index += 1 }
  data[..index]
}

pure json_key_bytes(item: value.Value) -> Bytes? {
  match sql_null_or_nan(item) {
    value.SqlNull => null
    value.SqlInt(integer) => c_string_prefix(number.integer_text(integer))
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => c_string_prefix(data)
      else => null
    }
    value.SqlText(data) => c_string_prefix(data)
    value.SqlBlob(data) => c_string_prefix(data)
  }
}

pure is_digit_byte(byte: Int) -> Bool {
  byte >= 48 and byte <= 57
}

pure is_hex_byte(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102)
}

pure json_hex_value(byte: Int) -> Int {
  var value_in = byte
  if value_in >= 64 { value_in += 9 }
  value_in.word_and(15)
}

pure json_hex4(data: Bytes, start: Int) -> Int {
  let high = json_hex_value(data.byte_at(start) ?? 0).word_shl(12)
  let second = json_hex_value(data.byte_at(start + 1) ?? 0).word_shl(8)
  let third = json_hex_value(data.byte_at(start + 2) ?? 0).word_shl(4)
  let low = json_hex_value(data.byte_at(start + 3) ?? 0)
  high.word_or(second).word_or(third).word_or(low)
}

pure hex_byte_value(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 65 and byte <= 70 { return byte - 55 }
  byte - 87
}

pure json_safe_byte(byte: Int) -> Bool {
  byte >= 32 and byte != 34 and byte != 92
}

pure jsonb_payload_size(data: Bytes, index: Int) -> JsonbSize {
  if index >= data.len() { return JsonbSize(n: 0, sz: 0) }
  let head = data.byte_at(index) ?? 0
  let kind = head / 16
  var size_value = 0
  var header_size = 0
  if kind <= 11 {
    size_value = kind
    header_size = 1
  } else if kind == 12 {
    if index + 1 >= data.len() { return JsonbSize(n: 0, sz: 0) }
    size_value = data.byte_at(index + 1) ?? 0
    header_size = 2
  } else if kind == 13 {
    if index + 2 >= data.len() { return JsonbSize(n: 0, sz: 0) }
    size_value = (data.byte_at(index + 1) ?? 0) * 256 + (data.byte_at(index + 2) ?? 0)
    header_size = 3
  } else if kind == 14 {
    if index + 4 >= data.len() { return JsonbSize(n: 0, sz: 0) }
    size_value = (((data.byte_at(index + 1) ?? 0) * 256 + (data.byte_at(index + 2) ?? 0)) * 256 + (data.byte_at(index + 3) ?? 0)) * 256 + (data.byte_at(index + 4) ?? 0)
    header_size = 5
  } else {
    if index + 8 >= data.len() { return JsonbSize(n: 0, sz: 0) }
    if (data.byte_at(index + 1) ?? 0) != 0 or (data.byte_at(index + 2) ?? 0) != 0 or (data.byte_at(index + 3) ?? 0) != 0 or (data.byte_at(index + 4) ?? 0) != 0 {
      return JsonbSize(n: 0, sz: 0)
    }
    size_value = (((data.byte_at(index + 5) ?? 0) * 256 + (data.byte_at(index + 6) ?? 0)) * 256 + (data.byte_at(index + 7) ?? 0)) * 256 + (data.byte_at(index + 8) ?? 0)
    header_size = 9
  }
  if index + size_value + header_size > data.len() { return JsonbSize(n: 0, sz: 0) }
  JsonbSize(n: header_size, sz: size_value)
}

pure json_bypass_bytes(data: Bytes, start: Int, count: Int) -> Int {
  var index = 0
  while index + 1 < count {
    if (data.byte_at(start + index) ?? 0) != 92 { return index }
    let next_byte = data.byte_at(start + index + 1) ?? 0
    if next_byte == 10 {
      index += 2
      continue
    }
    if next_byte == 13 {
      if index + 2 < count and (data.byte_at(start + index + 2) ?? 0) == 10 {
        index += 3
      } else {
        index += 2
      }
      continue
    }
    if next_byte == 226 and index + 3 < count {
      let second = data.byte_at(start + index + 2) ?? 0
      let third = data.byte_at(start + index + 3) ?? 0
      if second == 128 and (third == 168 or third == 169) {
        index += 4
        continue
      }
    }
    break
  }
  index
}

pure utf8_limited_length(data: Bytes, start: Int, count: Int) -> Int {
  let first = data.byte_at(start) ?? 0
  if first < 192 { return 1 }
  var limit = count
  if limit > 4 { limit = 4 }
  var size = 1
  while size < limit {
    if (data.byte_at(start + size) ?? 0).word_and(192) != 128 { break }
    size += 1
  }
  size
}

pure json_unescape_one(data: Bytes, start: Int, remaining: Int) -> Unescape {
  if remaining < 2 { return Unescape(valid: false, length: remaining) }
  let escape_byte = data.byte_at(start + 1) ?? 0
  if escape_byte == 117 {
    if remaining < 6 { return Unescape(valid: false, length: remaining) }
    if remaining >= 12 and (data.byte_at(start + 6) ?? 0) == 92 and (data.byte_at(start + 7) ?? 0) == 117 {
      let high = json_hex4(data, start + 2)
      let low = json_hex4(data, start + 8)
      if high.word_and(64512) == 55296 and low.word_and(64512) == 56320 {
        return Unescape(valid: true, length: 12)
      }
    }
    return Unescape(valid: true, length: 6)
  }
  if escape_byte == 98 or escape_byte == 102 or escape_byte == 110 or escape_byte == 114 or escape_byte == 116 or escape_byte == 118 {
    return Unescape(valid: true, length: 2)
  }
  if escape_byte == 48 {
    if remaining > 2 and is_digit_byte(data.byte_at(start + 2) ?? 0) { return Unescape(valid: false, length: 2) }
    return Unescape(valid: true, length: 2)
  }
  if escape_byte == 39 or escape_byte == 34 or escape_byte == 47 or escape_byte == 92 {
    return Unescape(valid: true, length: 2)
  }
  if escape_byte == 120 {
    if remaining < 4 { return Unescape(valid: false, length: remaining) }
    return Unescape(valid: true, length: 4)
  }
  if escape_byte == 226 or escape_byte == 13 or escape_byte == 10 {
    let skipped = json_bypass_bytes(data, start, remaining)
    if skipped == 0 { return Unescape(valid: false, length: remaining) }
    if skipped == remaining { return Unescape(valid: true, length: remaining) }
    if (data.byte_at(start + skipped) ?? 0) == 92 {
      let tail = json_unescape_one(data, start + skipped, remaining - skipped)
      if !tail.valid { return Unescape(valid: false, length: 0) }
      return Unescape(valid: true, length: skipped + tail.length)
    }
    let size = utf8_limited_length(data, start + skipped, remaining - skipped)
    return Unescape(valid: true, length: skipped + size)
  }
  Unescape(valid: false, length: 2)
}

pure jsonb_validity_check(data: Bytes, start: Int, end: Int, depth: Int) -> Int {
  if depth > 1000 { return start + 1 }
  let node = jsonb_payload_size(data, start)
  if node.n == 0 { return start + 1 }
  if start + node.n + node.sz != end { return start + 1 }
  let kind = (data.byte_at(start) ?? 0) % 16
  if kind <= 2 {
    if node.n + node.sz == 1 { return 0 }
    return start + 1
  }
  if kind == 3 {
    if node.sz < 1 { return start + 1 }
    var index = start + node.n
    if (data.byte_at(index) ?? 0) == 45 {
      index += 1
      if node.sz < 2 { return start + 1 }
    }
    let limit = start + node.n + node.sz
    while index < limit {
      if !is_digit_byte(data.byte_at(index) ?? 0) { return index + 1 }
      index += 1
    }
    return 0
  }
  if kind == 4 {
    if node.sz < 3 { return start + 1 }
    var index = start + node.n
    if (data.byte_at(index) ?? 0) == 45 {
      if node.sz < 4 { return start + 1 }
      index += 1
    }
    if (data.byte_at(index) ?? 0) != 48 { return start + 1 }
    let prefix = data.byte_at(index + 1) ?? 0
    if prefix != 120 and prefix != 88 { return index + 2 }
    index += 2
    let limit = start + node.n + node.sz
    while index < limit {
      if !is_hex_byte(data.byte_at(index) ?? 0) { return index + 1 }
      index += 1
    }
    return 0
  }
  if kind == 5 or kind == 6 {
    if node.sz < 2 { return start + 1 }
    var seen = 0
    let limit = start + node.n + node.sz
    var index = start + node.n
    if (data.byte_at(index) ?? 0) == 45 {
      index += 1
      if node.sz < 3 { return start + 1 }
    }
    if (data.byte_at(index) ?? 0) == 46 {
      if kind == 5 { return index + 1 }
      if !is_digit_byte(data.byte_at(index + 1) ?? 0) { return index + 1 }
      index += 2
      seen = 1
    } else if (data.byte_at(index) ?? 0) == 48 and kind == 5 {
      if index + 3 > limit { return index + 1 }
      let after = data.byte_at(index + 1) ?? 0
      if after != 46 and after != 101 and after != 69 { return index + 1 }
      index += 1
    }
    while index < limit {
      let byte = data.byte_at(index) ?? 0
      if is_digit_byte(byte) {
        index += 1
        continue
      }
      if byte == 46 {
        if seen > 0 { return index + 1 }
        if kind == 5 and (index == limit - 1 or !is_digit_byte(data.byte_at(index + 1) ?? 0)) { return index + 1 }
        seen = 1
        index += 1
        continue
      }
      if byte == 101 or byte == 69 {
        if seen == 2 { return index + 1 }
        if index == limit - 1 { return index + 1 }
        let sign_byte = data.byte_at(index + 1) ?? 0
        if sign_byte == 43 or sign_byte == 45 {
          index += 1
          if index == limit - 1 { return index + 1 }
        }
        seen = 2
        index += 1
        continue
      }
      return index + 1
    }
    if seen == 0 { return start + 1 }
    return 0
  }
  if kind == 7 {
    var index = start + node.n
    let limit = index + node.sz
    while index < limit {
      if !json_safe_byte(data.byte_at(index) ?? 0) { return index + 1 }
      index += 1
    }
    return 0
  }
  if kind == 8 or kind == 9 {
    let is_text5 = kind == 9
    var index = start + node.n
    let limit = index + node.sz
    while index < limit {
      let byte = data.byte_at(index) ?? 0
      if !json_safe_byte(byte) {
        if byte == 34 {
          if !is_text5 { return index + 1 }
        } else if byte < 32 {
          if !is_text5 { return index + 1 }
        } else if byte != 92 {
          return index + 1
        } else {
          if index + 1 >= limit { return index + 1 }
          let escape_byte = data.byte_at(index + 1) ?? 0
          if escape_byte == 34 or escape_byte == 92 or escape_byte == 47 or escape_byte == 98 or escape_byte == 102 or escape_byte == 110 or escape_byte == 114 or escape_byte == 116 {
            index += 1
          } else if escape_byte == 117 {
            if index + 5 >= limit { return index + 1 }
            if !is_hex_byte(data.byte_at(index + 2) ?? 0) or !is_hex_byte(data.byte_at(index + 3) ?? 0) or !is_hex_byte(data.byte_at(index + 4) ?? 0) or !is_hex_byte(data.byte_at(index + 5) ?? 0) {
              return index + 1
            }
            index += 1
          } else if !is_text5 {
            return index + 1
          } else {
            let decoded = json_unescape_one(data, index, limit - index)
            if !decoded.valid { return index + 1 }
            index += decoded.length - 1
          }
        }
      }
      index += 1
    }
    return 0
  }
  if kind == 10 { return 0 }
  if kind == 11 {
    var index = start + node.n
    let limit = index + node.sz
    while index < limit {
      let child = jsonb_payload_size(data, index)
      if child.n == 0 { return index + 1 }
      if index + child.n + child.sz > limit { return index + 1 }
      let problem = jsonb_validity_check(data, index, index + child.n + child.sz, depth + 1)
      if problem != 0 { return problem }
      index += child.n + child.sz
    }
    return 0
  }
  if kind == 12 {
    var index = start + node.n
    let limit = index + node.sz
    var count = 0
    while index < limit {
      let child = jsonb_payload_size(data, index)
      if child.n == 0 { return index + 1 }
      if index + child.n + child.sz > limit { return index + 1 }
      if count % 2 == 0 {
        let child_kind = (data.byte_at(index) ?? 0) % 16
        if child_kind < 7 or child_kind > 10 { return index + 1 }
      }
      let problem = jsonb_validity_check(data, index, index + child.n + child.sz, depth + 1)
      if problem != 0 { return problem }
      count += 1
      index += child.n + child.sz
    }
    if count % 2 != 0 { return index + 1 }
    return 0
  }
  start + 1
}

pure json_arg_is_jsonb(data: Bytes) -> Bool {
  if data.len() == 0 { return false }
  let head = data.byte_at(0) ?? 0
  let kind = head % 16
  if kind > 12 { return false }
  let node = jsonb_payload_size(data, 0)
  if node.n == 0 { return false }
  if node.n + node.sz != data.len() { return false }
  if kind <= 2 and node.sz != 0 { return false }
  if node.sz > 7 { return true }
  if head != 123 and head != 91 and !(head >= 48 and head <= 57) { return true }
  jsonb_validity_check(data, 0, data.len(), 1) == 0
}

pure malformed_json() -> failure.DbError {
  failure.DbError.Sql(message: "malformed JSON")
}

pure unsigned_decimal(high_in: Int, low_in: Int) -> Bytes {
  var high = high_in
  var low = low_in
  if high == 0 and low == 0 { return b"0" }
  var digits: List[Int] = []
  while high != 0 or low != 0 {
    let quotient_high = high / 10
    let remainder = high % 10
    let combined = remainder * 4294967296 + low
    let quotient_low = combined / 10
    let digit = combined % 10
    digits = [48 + digit, @digits]
    high = quotient_high
    low = quotient_low
  }
  bytes.from_ints(digits) ?? b""
}

pure join_pieces(items: List[Bytes]) -> Bytes {
  var pieces: List[Bytes] = []
  var index = 0
  while index < items.len() {
    if index > 0 { pieces += [b","] }
    pieces += [items[index]]
    index += 1
  }
  bytes.concat(pieces)
}

pure jsonb_translate(data: Bytes, start: Int, depth: Int) -> Result[JsonbPiece, failure.DbError] {
  let node = jsonb_payload_size(data, start)
  if node.n == 0 { return Err(malformed_json()) }
  let kind = (data.byte_at(start) ?? 0) % 16
  let payload_start = start + node.n
  let after = start + node.n + node.sz
  if kind == 0 { return Ok(JsonbPiece(next: start + 1, text: b"null")) }
  if kind == 1 { return Ok(JsonbPiece(next: start + 1, text: b"true")) }
  if kind == 2 { return Ok(JsonbPiece(next: start + 1, text: b"false")) }
  if kind == 3 or kind == 5 {
    if node.sz == 0 { return Err(malformed_json()) }
    return Ok(JsonbPiece(next: after, text: data[payload_start..after]))
  }
  if kind == 4 {
    if node.sz == 0 { return Err(malformed_json()) }
    var prefix: List[Int] = []
    var position = 2
    let first = data.byte_at(payload_start) ?? 0
    if first == 45 {
      prefix += [45]
      position += 1
    } else if first == 43 {
      position += 1
    }
    var high = 0
    var low = 0
    var overflowed = false
    while position < node.sz {
      let byte = data.byte_at(payload_start + position) ?? 0
      if !is_hex_byte(byte) { return Err(malformed_json()) }
      if high.word_shr(28) != 0 {
        overflowed = true
      } else {
        let carry = low.word_shr(28)
        low = low.word_shl(4).word_and(4294967295).word_or(hex_byte_value(byte))
        high = high * 16 + carry
      }
      position += 1
    }
    let magnitude = if overflowed { b"9.0e999" } else { unsigned_decimal(high, low) }
    if prefix.len() > 0 {
      return Ok(JsonbPiece(next: after, text: bytes.concat([bytes.from_ints(prefix) ?? b"", magnitude])))
    }
    return Ok(JsonbPiece(next: after, text: magnitude))
  }
  if kind == 6 {
    if node.sz == 0 { return Err(malformed_json()) }
    var out: List[Int] = []
    var position = 0
    if (data.byte_at(payload_start) ?? 0) == 45 {
      out += [45]
      if node.sz <= 1 { return Err(malformed_json()) }
      position = 1
    }
    if (data.byte_at(payload_start + position) ?? 0) == 46 {
      out += [48]
    }
    while position < node.sz {
      let byte = data.byte_at(payload_start + position) ?? 0
      out += [byte]
      if byte == 46 {
        if position + 1 == node.sz {
          out += [48]
        } else if !is_digit_byte(data.byte_at(payload_start + position + 1) ?? 0) {
          out += [48]
        }
      }
      position += 1
    }
    return Ok(JsonbPiece(next: after, text: bytes.from_ints(out) ?? b""))
  }
  if kind == 7 or kind == 8 {
    return Ok(JsonbPiece(next: after, text: bytes.concat([b"\"", data[payload_start..after], b"\""])))
  }
  if kind == 9 {
    var out: List[Int] = [34]
    var position = payload_start
    var remaining = node.sz
    while remaining > 0 {
      var safe_count = 0
      while safe_count < remaining {
        if !json_safe_byte(data.byte_at(position + safe_count) ?? 0) { break }
        safe_count += 1
      }
      if safe_count > 0 {
        var copied = 0
        while copied < safe_count {
          out += [data.byte_at(position + copied) ?? 0]
          copied += 1
        }
        position += safe_count
        remaining -= safe_count
        if remaining == 0 { break }
      }
      let byte = data.byte_at(position) ?? 0
      if byte == 34 {
        out += [92, 34]
        position += 1
        remaining -= 1
        continue
      }
      if byte <= 31 {
        out = json_append_control(out, byte)
        position += 1
        remaining -= 1
        continue
      }
      if remaining < 2 { return Err(malformed_json()) }
      let escape_byte = data.byte_at(position + 1) ?? 0
      if escape_byte == 39 { out += [39] }
      if escape_byte == 118 { out += [92, 117, 48, 48, 48, 98] }
      if escape_byte == 120 {
        if remaining < 4 { return Err(malformed_json()) }
        out += [92, 117, 48, 48, data.byte_at(position + 2) ?? 0, data.byte_at(position + 3) ?? 0]
        position += 2
        remaining -= 2
      }
      if escape_byte == 48 { out += [92, 117, 48, 48, 48, 48] }
      if escape_byte == 13 {
        if remaining > 2 and (data.byte_at(position + 2) ?? 0) == 10 {
          position += 1
          remaining -= 1
        }
      }
      if escape_byte == 226 {
        if remaining < 4 { return Err(malformed_json()) }
        let second = data.byte_at(position + 2) ?? 0
        let third = data.byte_at(position + 3) ?? 0
        if second != 128 or (third != 168 and third != 169) { return Err(malformed_json()) }
        position += 2
        remaining -= 2
      }
      if escape_byte != 39 and escape_byte != 118 and escape_byte != 120 and escape_byte != 48 and escape_byte != 13 and escape_byte != 10 and escape_byte != 226 {
        out += [92, escape_byte]
      }
      position += 2
      remaining -= 2
    }
    out += [34]
    return Ok(JsonbPiece(next: after, text: bytes.from_ints(out) ?? b""))
  }
  if kind == 10 {
    return Ok(JsonbPiece(next: after, text: json_quote_bytes(data[payload_start..after])))
  }
  if kind == 11 {
    let next_depth = depth + 1
    if next_depth > 1000 { return Err(failure.DbError.Sql(message: "JSON nested too deep")) }
    var position = payload_start
    let limit = payload_start + node.sz
    var children: List[Bytes] = []
    while position < limit {
      let child = jsonb_translate(data, position, next_depth)?
      children += [child.text]
      position = child.next
    }
    if position > limit { return Err(malformed_json()) }
    return Ok(JsonbPiece(next: limit, text: bytes.concat([b"[", join_pieces(children), b"]"])))
  }
  if kind == 12 {
    let next_depth = depth + 1
    if next_depth > 1000 { return Err(failure.DbError.Sql(message: "JSON nested too deep")) }
    var position = payload_start
    let limit = payload_start + node.sz
    var children: List[Bytes] = []
    while position < limit {
      let child = jsonb_translate(data, position, next_depth)?
      children += [child.text]
      position = child.next
    }
    if position > limit or children.len() % 2 != 0 { return Err(malformed_json()) }
    var pieces: List[Bytes] = [b"{"]
    var index = 0
    while index < children.len() {
      if index > 0 {
        if index % 2 == 1 { pieces += [b":"] } else { pieces += [b","] }
      }
      pieces += [children[index]]
      index += 1
    }
    pieces += [b"}"]
    return Ok(JsonbPiece(next: limit, text: bytes.concat(pieces)))
  }
  Err(malformed_json())
}

pure json_value_bytes(item: value.Value) -> Result[Bytes, failure.DbError] {
  match sql_null_or_nan(item) {
    value.SqlNull => Ok(b"null"),
    value.SqlInt(integer) => Ok(number.integer_text(integer)),
    value.SqlReal(real_value) => Ok(json_real_bytes(real_value)),
    value.SqlText(data) => Ok(json_quote_bytes(data)),
    value.SqlBlob(data) => {
      if !json_arg_is_jsonb(data) {
        return Err(failure.DbError.Sql(message: "JSON cannot hold BLOB values"))
      }
      let translated = jsonb_translate(data, 0, 0)?
      Ok(translated.text)
    }
  }
}

pure json_array_step(acc: JsonAcc, input: value.Value) -> Result[JsonAcc, failure.DbError] {
  let encoded = json_value_bytes(input)?
  var items: List[Bytes] = []
  var index = 0
  while index < acc.items.len() {
    items += [acc.items[index]]
    index += 1
  }
  items += [encoded]
  Ok(JsonAcc(items: items))
}

pure json_object_step(acc: JsonAcc, key_input: value.Value, value_input: value.Value) -> Result[JsonAcc, failure.DbError] {
  let key = json_key_bytes(key_input)
  match key {
    null => Ok(acc),
    else => {
      let key_data = key ?? b""
      let encoded = json_value_bytes(value_input)?
      let entry = bytes.concat([json_quote_bytes(key_data), b":", encoded])
      var items: List[Bytes] = []
      var index = 0
      while index < acc.items.len() {
        items += [acc.items[index]]
        index += 1
      }
      items += [entry]
      Ok(JsonAcc(items: items))
    }
  }
}

pure check_arg_count(args: List[relation.Operand], expected: Int) -> Result[Unit, failure.DbError] {
  if args.len() != expected {
    return Err(failure.DbError.Mismatch(message: f"aggregate step received {args.len()} arguments, expected {expected}"))
  }
  Ok(())
}

pure arity_error(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

## Starts the aggregate named name with arg_count arguments. Returns null when the name is not an aggregate or, for min and max with two or more arguments, when the call is the scalar form. Unknown argument counts fail with SQLite's wrong-number-of-arguments message.
export pure start(name: Str, arg_count: Int) -> Result[AggregateState?, failure.DbError] {
  let key = name.lower()
  if key == "count" {
    if arg_count == 0 or arg_count == 1 {
      return Ok(Count(CountAcc(arity: arg_count, n: 0)))
    }
    return Err(arity_error(name))
  }
  if key == "sum" {
    if arg_count == 1 {
      return Ok(Sum(SumAcc(r_sum: 0.0, r_err: 0.0, i_sum: 0, count: 0, approx: false, overflowed: false)))
    }
    return Err(arity_error(name))
  }
  if key == "total" {
    if arg_count == 1 {
      return Ok(Total(SumAcc(r_sum: 0.0, r_err: 0.0, i_sum: 0, count: 0, approx: false, overflowed: false)))
    }
    return Err(arity_error(name))
  }
  if key == "avg" {
    if arg_count == 1 {
      return Ok(Avg(SumAcc(r_sum: 0.0, r_err: 0.0, i_sum: 0, count: 0, approx: false, overflowed: false)))
    }
    return Err(arity_error(name))
  }
  if key == "min" or key == "max" {
    if arg_count < 1 { return Err(arity_error(name)) }
    if arg_count >= 2 { return Ok(null) }
    return Ok(MinMax(MinMaxAcc(is_max: key == "max", best: null, collation: value.Binary)))
  }
  if key == "group_concat" {
    if arg_count == 1 or arg_count == 2 {
      return Ok(Concat(ConcatAcc(arity: arg_count, pieces: [], count: 0)))
    }
    return Err(arity_error(name))
  }
  if key == "string_agg" {
    if arg_count == 2 {
      return Ok(Concat(ConcatAcc(arity: 2, pieces: [], count: 0)))
    }
    return Err(arity_error(name))
  }
  if key == "json_group_array" {
    if arg_count == 1 {
      return Ok(JsonArray(JsonAcc(items: [])))
    }
    return Err(arity_error(name))
  }
  if key == "json_group_object" {
    if arg_count == 2 {
      return Ok(JsonObject(JsonAcc(items: [])))
    }
    return Err(arity_error(name))
  }
  Ok(null)
}

## Folds one row of operands into state. The operand count must match the aggregate's arity; a mismatch fails with Mismatch. Null arguments follow each aggregate's rules, and min and max use the argument operand's collation.
export pure step(state: AggregateState, args: List[relation.Operand]) -> Result[AggregateState, failure.DbError] {
  match state {
    Count(acc) => {
      check_arg_count(args, acc.arity)?
      if acc.arity == 0 {
        return Ok(Count(CountAcc(arity: 0, n: acc.n + 1)))
      }
      if is_sql_null(args[0].value) {
        return Ok(Count(acc))
      }
      Ok(Count(CountAcc(arity: 1, n: acc.n + 1)))
    }
    Sum(acc) => {
      check_arg_count(args, 1)?
      let next = sum_step(acc, args[0].value)?
      Ok(Sum(next))
    }
    Total(acc) => {
      check_arg_count(args, 1)?
      let next = sum_step(acc, args[0].value)?
      Ok(Total(next))
    }
    Avg(acc) => {
      check_arg_count(args, 1)?
      let next = sum_step(acc, args[0].value)?
      Ok(Avg(next))
    }
    MinMax(acc) => {
      check_arg_count(args, 1)?
      Ok(MinMax(minmax_step(acc, args[0])))
    }
    Concat(acc) => {
      let next = concat_step(acc, args)?
      Ok(Concat(next))
    }
    JsonArray(acc) => {
      check_arg_count(args, 1)?
      let next = json_array_step(acc, args[0].value)?
      Ok(JsonArray(next))
    }
    JsonObject(acc) => {
      check_arg_count(args, 2)?
      let next = json_object_step(acc, args[0].value, args[1].value)?
      Ok(JsonObject(next))
    }
  }
}

## Finishes state and returns the SQL value or the error SQLite reports, including "integer overflow" for sum, "JSON cannot hold BLOB values" for non-JSONB blobs and "malformed JSON" for invalid JSONB payloads.
export pure finish(state: AggregateState) -> Result[value.Value, failure.DbError] {
  match state {
    Count(acc) => Ok(value.SqlInt(acc.n)),
    Sum(acc) => sum_finish(acc),
    Total(acc) => Ok(real_sql_result(combined_sum(acc))),
    Avg(acc) => avg_finish(acc),
    MinMax(acc) => Ok(acc.best ?? value.SqlNull),
    Concat(acc) => if acc.count == 0 { Ok(value.SqlNull) } else { Ok(value.SqlText(bytes.concat(acc.pieces))) },
    JsonArray(acc) => Ok(value.SqlText(bytes.concat([b"[", join_pieces(acc.items), b"]"]))),
    JsonObject(acc) => Ok(value.SqlText(bytes.concat([b"{", join_pieces(acc.items), b"}"]))),
  }
}
