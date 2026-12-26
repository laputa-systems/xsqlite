##! SQLite 3.54.1 JSON functions over raw values, including JSON5 text, JSONB inputs, JSON paths, json_each rows and subtype-aware calls. The parser and renderer work over bytes with SQLite's depth limit and preserve number text, duplicate keys and escape spelling. call matches relation.FunctionCaller; subtyped_call carries the JSON subtype between nested JSON calls because relation.FunctionCaller has no subtype field; each yields json_each rows [key, value, type, atom, id, parent, fullkey, path]. json_insert, json_replace, json_array_insert, json_quote, json_error_position, json_pretty, jsonb and the jsonb_* functions fail Unsupported.

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.value.number

const MAX_DEPTH = 1000
const INVALID_CHAR = 629145
const SMALLEST_INT = -9223372036854775807 - 1

enum TextKind { CanonicalText, Json5Text, SqlRawText }
enum NumberKind { DecimalInt, HexInt, DecimalFloat, Json5Float }
enum JsonNode {
  JNull,
  JTrue,
  JFalse,
  JNumber(JsonNumber),
  JString(JText),
  JArray(List[JsonNode]),
  JObject(List[JsonField]),
}

type JsonNumber = {kind: NumberKind, payload: Bytes}
type JText = {content: Bytes, raw: Bytes, payload: Bytes}
type JsonField = {key: JText, value: JsonNode}

type SkipWs = {pos: Int, nonstd: Bool}
type UnescapeStep = {valid: Bool, next: Int, code: Int}
type ParseValue = {ok: Bool, node: JsonNode?, next: Int, nonstd: Bool}
type ParsedDoc = {ok: Bool, node: JsonNode?, nonstd: Bool}

pure malformed_failure() -> failure.DbError {
  failure.DbError.Sql(message: "malformed JSON")
}

pure too_many_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: "too many arguments on function " + name)
}

pure wrong_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

pure unsupported_function(name: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "JSON function " + name, message: name + " is not supported")
}

pure byte_at_or_zero(data: Bytes, index: Int) -> Int {
  if index < 0 or index >= data.len() { return 0 }
  data.byte_at(index) ?? 0
}

pure c_string_bytes(data: Bytes) -> Bytes {
  var i = 0
  let n = data.len()
  while i < n and (data.byte_at(i) ?? 0) != 0 { i += 1 }
  data[..i]
}

pure is_digit_byte(byte: Int) -> Bool {
  byte >= 48 and byte <= 57
}

pure is_hex_byte(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102)
}

pure hex_value(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 65 and byte <= 70 { return byte - 55 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  -1
}

pure ascii_alpha(byte: Int) -> Bool {
  (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
}

pure ascii_alnum(byte: Int) -> Bool {
  ascii_alpha(byte) or is_digit_byte(byte)
}

pure ascii_lower(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { return byte + 32 }
  byte
}

pure json_id1(byte: Int) -> Bool {
  byte >= 128 or byte == 36 or byte == 95 or ascii_alpha(byte)
}

pure json_id2(byte: Int) -> Bool {
  json_id1(byte) or is_digit_byte(byte)
}

pure json_is_space(byte: Int) -> Bool {
  byte == 9 or byte == 10 or byte == 13 or byte == 32
}

pure json_is_ok(byte: Int) -> Bool {
  !(byte < 32 or byte == 34 or byte == 39 or byte == 92)
}

pure append_control(out_in: List[Int], byte: Int) -> List[Int] {
  var out = out_in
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
    out += [92, 117, 48, 48, hex_digit_byte(byte / 16), hex_digit_byte(byte % 16)]
  }
  out
}

pure hex_digit_byte(nibble: Int) -> Int {
  if nibble < 10 { 48 + nibble } else { 87 + nibble }
}

pure json_escape_interior(data: Bytes) -> Bytes {
  var out: List[Int] = []
  var i = 0
  let n = data.len()
  while i < n {
    let byte = data.byte_at(i) ?? 0
    if byte == 34 {
      out += [92, 34]
    } else if byte == 92 {
      out += [92, 92]
    } else if byte < 32 {
      out = append_control(out, byte)
    } else {
      out += [byte]
    }
    i += 1
  }
  bytes.from_ints(out) ?? b""
}

pure append_code_point(out_in: List[Int], code: Int) -> List[Int] {
  var out = out_in
  if code == INVALID_CHAR { return out }
  if code <= 127 {
    out += [code]
  } else if code <= 2047 {
    out += [192 + code.word_shr(6), 128 + code.word_and(63)]
  } else if code < 65536 {
    out += [224 + code.word_shr(12), 128 + code.word_shr(6).word_and(63), 128 + code.word_and(63)]
  } else {
    out += [240 + code.word_shr(18), 128 + code.word_shr(12).word_and(63), 128 + code.word_shr(6).word_and(63), 128 + code.word_and(63)]
  }
  out
}

pure hex4_at(data: Bytes, start: Int, limit: Int) -> Int {
  if start + 4 > limit { return -1 }
  var value = 0
  var i = 0
  while i < 4 {
    let digit = hex_value(data.byte_at(start + i) ?? 0)
    if digit < 0 { return -1 }
    value = value * 16 + digit
    i += 1
  }
  value
}

pure utf8_char_at(data: Bytes, start: Int, limit: Int) -> Int {
  let first = data.byte_at(start) ?? 0
  if first < 128 { return 1 }
  if first >= 240 and start + 4 <= limit { return 4 }
  if first >= 224 and start + 3 <= limit { return 3 }
  if first >= 192 and start + 2 <= limit { return 2 }
  1
}

pure bytes_to_bypass(data: Bytes, start: Int, end: Int) -> Int {
  let n = end - start
  var i = 0
  while i + 1 < n {
    if (data.byte_at(start + i) ?? 0) != 92 { return i }
    let next = data.byte_at(start + i + 1) ?? 0
    if next == 10 {
      i += 2
    } else if next == 13 {
      if i + 2 < n and (data.byte_at(start + i + 2) ?? 0) == 10 {
        i += 3
      } else {
        i += 2
      }
    } else if next == 226 and i + 3 < n and (data.byte_at(start + i + 2) ?? 0) == 128 and ((data.byte_at(start + i + 3) ?? 0) == 168 or (data.byte_at(start + i + 3) ?? 0) == 169) {
      i += 4
    } else {
      break
    }
  }
  i
}

pure unescape_one(data: Bytes, start: Int, end: Int) -> UnescapeStep {
  let n = end - start
  if n < 2 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
  let c = data.byte_at(start + 1) ?? 0
  if c == 117 {
    if n < 6 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
    let value = hex4_at(data, start + 2, end)
    if value < 0 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
    if (value.word_and(64512)) == 55296 and n >= 12 and (data.byte_at(start + 6) ?? 0) == 92 and (data.byte_at(start + 7) ?? 0) == 117 {
      let low = hex4_at(data, start + 8, end)
      if low >= 0 and (low.word_and(64512)) == 56320 {
        return UnescapeStep(valid: true, next: start + 12, code: ((value.word_and(1023)).word_shl(10)) + (low.word_and(1023)) + 65536)
      }
    }
    return UnescapeStep(valid: true, next: start + 6, code: value)
  }
  if c == 98 { return UnescapeStep(valid: true, next: start + 2, code: 8) }
  if c == 102 { return UnescapeStep(valid: true, next: start + 2, code: 12) }
  if c == 110 { return UnescapeStep(valid: true, next: start + 2, code: 10) }
  if c == 114 { return UnescapeStep(valid: true, next: start + 2, code: 13) }
  if c == 116 { return UnescapeStep(valid: true, next: start + 2, code: 9) }
  if c == 118 { return UnescapeStep(valid: true, next: start + 2, code: 11) }
  if c == 48 {
    if start + 2 < end and is_digit_byte(data.byte_at(start + 2) ?? 0) {
      return UnescapeStep(valid: true, next: start + 2, code: INVALID_CHAR)
    }
    return UnescapeStep(valid: true, next: start + 2, code: 0)
  }
  if c == 39 or c == 34 or c == 47 or c == 92 {
    return UnescapeStep(valid: true, next: start + 2, code: c)
  }
  if c == 120 {
    if n < 4 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
    let high = hex_value(data.byte_at(start + 2) ?? 0)
    let low = hex_value(data.byte_at(start + 3) ?? 0)
    if high < 0 or low < 0 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
    return UnescapeStep(valid: true, next: start + 4, code: high * 16 + low)
  }
  if c == 226 or c == 13 or c == 10 {
    let skip = bytes_to_bypass(data, start, end)
    if skip == 0 { return UnescapeStep(valid: false, next: end, code: INVALID_CHAR) }
    if skip == n { return UnescapeStep(valid: true, next: end, code: 0) }
    if (data.byte_at(start + skip) ?? 0) == 92 {
      return unescape_one(data, start + skip, end)
    }
    let width = utf8_char_at(data, start + skip, end)
    let first = data.byte_at(start + skip) ?? 0
    var code = 0
    if width == 1 {
      code = first
    } else if width == 2 {
      code = (first.word_and(31)).word_shl(6).word_or((data.byte_at(start + skip + 1) ?? 0).word_and(63))
    } else if width == 3 {
      code = (first.word_and(15)).word_shl(12).word_or((data.byte_at(start + skip + 1) ?? 0).word_and(63).word_shl(6)).word_or((data.byte_at(start + skip + 2) ?? 0).word_and(63))
    } else {
      code = (first.word_and(7)).word_shl(18).word_or((data.byte_at(start + skip + 1) ?? 0).word_and(63).word_shl(12)).word_or((data.byte_at(start + skip + 2) ?? 0).word_and(63).word_shl(6)).word_or((data.byte_at(start + skip + 3) ?? 0).word_and(63))
    }
    return UnescapeStep(valid: true, next: start + skip + width, code: code)
  }
  UnescapeStep(valid: false, next: end, code: INVALID_CHAR)
}

pure decode_json_string(payload: Bytes) -> Bytes {
  var out: List[Int] = []
  var i = 0
  let n = payload.len()
  while i < n {
    let byte = payload.byte_at(i) ?? 0
    if byte == 92 {
      let step = unescape_one(payload, i, n)
      if step.valid {
        out = append_code_point(out, step.code)
        i = step.next
      } else {
        i = step.next
      }
    } else {
      out += [byte]
      i += 1
    }
  }
  bytes.from_ints(out) ?? b""
}

pure text5_to_canonical(payload: Bytes) -> Bytes {
  var out: List[Int] = []
  var i = 0
  let n = payload.len()
  while i < n {
    let byte = payload.byte_at(i) ?? 0
    if json_is_ok(byte) or byte == 39 {
      out += [byte]
      i += 1
    } else if byte == 34 {
      out += [92, 34]
      i += 1
    } else if byte <= 31 {
      out = append_control(out, byte)
      i += 1
    } else if byte == 92 and i + 1 < n {
      let c = payload.byte_at(i + 1) ?? 0
      if c == 39 {
        out += [39]
        i += 2
      } else if c == 118 {
        out += [92, 117, 48, 48, 48, 98]
        i += 2
      } else if c == 120 and i + 3 < n {
        out += [92, 117, 48, 48, payload.byte_at(i + 2) ?? 0, payload.byte_at(i + 3) ?? 0]
        i += 4
      } else if c == 48 {
        out += [92, 117, 48, 48, 48, 48]
        i += 2
      } else if c == 13 {
        if i + 2 < n and (payload.byte_at(i + 2) ?? 0) == 10 {
          i += 3
        } else {
          i += 2
        }
      } else if c == 10 {
        i += 2
      } else if c == 226 and i + 3 < n and (payload.byte_at(i + 2) ?? 0) == 128 and ((payload.byte_at(i + 3) ?? 0) == 168 or (payload.byte_at(i + 3) ?? 0) == 169) {
        i += 4
      } else {
        out += [92, c]
        i += 2
      }
    } else {
      out += [byte]
      i += 1
    }
  }
  bytes.from_ints(out) ?? b""
}

pure skip_json5_ws(data: Bytes, start: Int) -> SkipWs {
  var pos = start
  var nonstd = false
  let n = data.len()
  var going = true
  while going {
    if pos >= n {
      going = false
    } else {
      let byte = data.byte_at(pos) ?? 0
      if json_is_space(byte) {
        pos += 1
      } else if byte == 11 or byte == 12 {
        pos += 1
        nonstd = true
      } else if byte == 47 {
        let next = byte_at_or_zero(data, pos + 1)
        if next == 42 and pos + 2 < n and (data.byte_at(pos + 2) ?? 0) != 0 {
          var j = pos + 3
          var closed = false
          while j < n {
            if (data.byte_at(j) ?? 0) == 47 and j > pos + 2 and (data.byte_at(j - 1) ?? 0) == 42 {
              closed = true
              break
            }
            j += 1
          }
          if closed {
            pos = j + 1
            nonstd = true
          } else {
            going = false
          }
        } else if next == 47 {
          var j = pos + 2
          var finished = false
          while j < n and !finished {
            let c = data.byte_at(j) ?? 0
            if c == 10 or c == 13 {
              pos = j + 1
              finished = true
            } else if c == 226 and j + 2 < n and (data.byte_at(j + 1) ?? 0) == 128 and ((data.byte_at(j + 2) ?? 0) == 168 or (data.byte_at(j + 2) ?? 0) == 169) {
              pos = j + 3
              finished = true
            } else {
              j += 1
            }
          }
          if !finished {
            pos = n
          }
          nonstd = true
        } else {
          going = false
        }
      } else if byte == 194 and byte_at_or_zero(data, pos + 1) == 160 {
        pos += 2
        nonstd = true
      } else if byte == 225 and byte_at_or_zero(data, pos + 1) == 154 and byte_at_or_zero(data, pos + 2) == 128 {
        pos += 3
        nonstd = true
      } else if byte == 226 and byte_at_or_zero(data, pos + 1) == 128 {
        let third = byte_at_or_zero(data, pos + 2)
        if third >= 128 and (third <= 138 or third == 168 or third == 169 or third == 175) {
          pos += 3
          nonstd = true
        } else {
          going = false
        }
      } else if byte == 226 and byte_at_or_zero(data, pos + 1) == 129 and byte_at_or_zero(data, pos + 2) == 159 {
        pos += 3
        nonstd = true
      } else if byte == 227 and byte_at_or_zero(data, pos + 1) == 128 and byte_at_or_zero(data, pos + 2) == 128 {
        pos += 3
        nonstd = true
      } else if byte == 239 and byte_at_or_zero(data, pos + 1) == 187 and byte_at_or_zero(data, pos + 2) == 191 {
        pos += 3
        nonstd = true
      } else {
        going = false
      }
    }
  }
  SkipWs(pos: pos, nonstd: nonstd)
}

type StringParse = {ok: Bool, text: JText?, next: Int, nonstd: Bool}
type KeyParse = {ok: Bool, key: JText?, next: Int}

pure make_jtext(kind: TextKind, payload: Bytes) -> JText {
  match kind {
    CanonicalText => JText(content: decode_json_string(payload), raw: payload, payload: payload),
    Json5Text => JText(content: decode_json_string(payload), raw: text5_to_canonical(payload), payload: payload),
    SqlRawText => JText(content: payload, raw: json_escape_interior(payload), payload: payload),
  }
}

pure parse_string_at(data: Bytes, start: Int) -> StringParse {
  let n = data.len()
  if start >= n { return StringParse(ok: false, text: null, next: start, nonstd: false) }
  let delim = data.byte_at(start) ?? 0
  if delim != 34 and delim != 39 { return StringParse(ok: false, text: null, next: start, nonstd: false) }
  var json5 = delim == 39
  var j = start + 1
  var closed = false
  while j < n and !closed {
    let byte = data.byte_at(j) ?? 0
    if byte == delim {
      closed = true
    } else if byte == 92 {
      if j + 1 >= n { return StringParse(ok: false, text: null, next: start, nonstd: false) }
      let c = data.byte_at(j + 1) ?? 0
      if c == 34 or c == 92 or c == 47 or c == 98 or c == 102 or c == 110 or c == 114 or c == 116 {
        j += 2
      } else if c == 117 {
        if hex4_at(data, j + 2, n) < 0 { return StringParse(ok: false, text: null, next: start, nonstd: false) }
        j += 6
      } else if c == 39 {
        json5 = true
        j += 2
      } else if c == 118 {
        json5 = true
        j += 2
      } else if c == 48 {
        if j + 2 < n and is_digit_byte(data.byte_at(j + 2) ?? 0) { return StringParse(ok: false, text: null, next: start, nonstd: false) }
        json5 = true
        j += 2
      } else if c == 120 {
        if j + 3 >= n or !is_hex_byte(data.byte_at(j + 2) ?? 0) or !is_hex_byte(data.byte_at(j + 3) ?? 0) { return StringParse(ok: false, text: null, next: start, nonstd: false) }
        json5 = true
        j += 4
      } else if c == 13 {
        if j + 2 < n and (data.byte_at(j + 2) ?? 0) == 10 {
          j += 3
        } else {
          j += 2
        }
        json5 = true
      } else if c == 10 {
        json5 = true
        j += 2
      } else if c == 226 and j + 3 < n and (data.byte_at(j + 2) ?? 0) == 128 and ((data.byte_at(j + 3) ?? 0) == 168 or (data.byte_at(j + 3) ?? 0) == 169) {
        json5 = true
        j += 4
      } else {
        return StringParse(ok: false, text: null, next: start, nonstd: false)
      }
    } else if byte == 34 {
      json5 = true
      j += 1
    } else if byte <= 31 {
      if byte == 0 { return StringParse(ok: false, text: null, next: start, nonstd: false) }
      json5 = true
      j += 1
    } else {
      j += 1
    }
  }
  if !closed { return StringParse(ok: false, text: null, next: start, nonstd: false) }
  let payload = data[start + 1..j]
  let kind = if json5 { Json5Text } else { CanonicalText }
  StringParse(ok: true, text: make_jtext(kind, payload), next: j + 1, nonstd: json5 or delim == 39)
}

pure parse_unquoted_key(data: Bytes, start: Int) -> KeyParse {
  let n = data.len()
  if start >= n { return KeyParse(ok: false, key: null, next: start) }
  let first = data.byte_at(start) ?? 0
  var start_ok = json_id1(first)
  if !start_ok and first == 92 and start + 6 <= n and (data.byte_at(start + 1) ?? 0) == 117 and hex4_at(data, start + 2, n) >= 0 {
    start_ok = true
  }
  if !start_ok { return KeyParse(ok: false, key: null, next: start) }
  var k = start + 1
  var going = true
  while k < n and going {
    let byte = data.byte_at(k) ?? 0
    var accepted = false
    if json_id2(byte) {
      if skip_json5_ws(data, k).pos == k { accepted = true }
    }
    if !accepted and byte == 92 and k + 6 <= n and (data.byte_at(k + 1) ?? 0) == 117 and hex4_at(data, k + 2, n) >= 0 {
      accepted = true
    }
    if accepted {
      k += 1
    } else {
      going = false
    }
  }
  let payload = data[start..k]
  KeyParse(ok: true, key: make_jtext(CanonicalText, payload), next: k)
}

pure matches_ci(data: Bytes, start: Int, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  if start < 0 or start + lit.len() > data.len() { return false }
  var i = 0
  while i < lit.len() {
    if ascii_lower(data.byte_at(start + i) ?? 0) != ascii_lower(lit.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure parse_fail_value() -> ParseValue {
  ParseValue(ok: false, node: null, next: 0, nonstd: false)
}

pure parse_infinity(data: Bytes, start: Int, negative: Bool, nonstd: Bool) -> ParseValue {
  let n = data.len()
  if start + 4 > n or !matches_ci(data, start + 1, "inf") { return parse_fail_value() }
  let length = if start + 9 <= n and matches_ci(data, start + 4, "inity") { 9 } else { 4 }
  let payload = if negative { bytes.from_text("-9e999") } else { bytes.from_text("9e999") }
  ParseValue(ok: true, node: JNumber(JsonNumber(kind: DecimalFloat, payload: payload)), next: start + length, nonstd: true or nonstd)
}

pure parse_number_at(data: Bytes, start: Int) -> ParseValue {
  let n = data.len()
  if start >= n { return parse_fail_value() }
  let first = data.byte_at(start) ?? 0
  var nonstd = first == 43
  var t = 0
  var seen_e = false
  var j = start + 1
  if first == 43 or first == 45 {
    let next = byte_at_or_zero(data, start + 1)
    if !is_digit_byte(next) {
      if (next == 73 or next == 105) and start + 4 <= n and matches_ci(data, start + 1, "inf") {
        return parse_infinity(data, start, first == 45, nonstd)
      }
      if next == 46 {
        nonstd = true
        t = t.word_or(1)
      } else {
        return parse_fail_value()
      }
    } else if next == 48 {
      let after = byte_at_or_zero(data, start + 2)
      if is_digit_byte(after) { return parse_fail_value() }
      if (after == 120 or after == 88) and is_hex_byte(byte_at_or_zero(data, start + 3)) {
        var k = start + 4
        while k < n and is_hex_byte(data.byte_at(k) ?? 0) { k += 1 }
        return ParseValue(ok: true, node: JNumber(JsonNumber(kind: HexInt, payload: data[start..k])), next: k, nonstd: true or nonstd)
      }
    }
  } else if first == 46 {
    if !is_digit_byte(byte_at_or_zero(data, start + 1)) { return parse_fail_value() }
    nonstd = true
    t = 3
  } else if is_digit_byte(first) {
    if first == 48 {
      let next = byte_at_or_zero(data, start + 1)
      if (next == 120 or next == 88) and is_hex_byte(byte_at_or_zero(data, start + 2)) {
        var k = start + 3
        while k < n and is_hex_byte(data.byte_at(k) ?? 0) { k += 1 }
        return ParseValue(ok: true, node: JNumber(JsonNumber(kind: HexInt, payload: data[start..k])), next: k, nonstd: true or nonstd)
      } else if is_digit_byte(next) {
        return parse_fail_value()
      }
    }
  } else {
    return parse_fail_value()
  }
  var going = true
  while going {
    let c = byte_at_or_zero(data, j)
    if j < n and is_digit_byte(c) {
      j += 1
    } else if j < n and c == 46 {
      if t.word_and(2) != 0 { return parse_fail_value() }
      t = t.word_or(2)
      j += 1
    } else if j < n and (c == 101 or c == 69) {
      let prev = byte_at_or_zero(data, j - 1)
      if prev < 48 {
        if prev == 46 and j - 2 >= start and is_digit_byte(byte_at_or_zero(data, j - 2)) {
          nonstd = true
          t = t.word_or(1)
        } else {
          return parse_fail_value()
        }
      }
      if seen_e { return parse_fail_value() }
      t = t.word_or(2)
      seen_e = true
      var after = byte_at_or_zero(data, j + 1)
      if after == 43 or after == 45 {
        j += 1
        after = byte_at_or_zero(data, j + 1)
      }
      if after < 48 or after > 57 { return parse_fail_value() }
      j += 1
    } else {
      going = false
    }
  }
  let prev = byte_at_or_zero(data, j - 1)
  if prev < 48 {
    if prev == 46 and j - 2 >= start and is_digit_byte(byte_at_or_zero(data, j - 2)) {
      nonstd = true
      t = t.word_or(1)
    } else {
      return parse_fail_value()
    }
  }
  let payload_start = if first == 43 { start + 1 } else { start }
  let payload = data[payload_start..j]
  var kind = DecimalInt
  if t.word_and(2) != 0 {
    if t.word_and(1) != 0 {
      kind = Json5Float
    } else {
      kind = DecimalFloat
    }
  }
  ParseValue(ok: true, node: JNumber(JsonNumber(kind: kind, payload: payload)), next: j, nonstd: nonstd)
}

pure parse_named_literal(data: Bytes, start: Int) -> ParseValue {
  let n = data.len()
  if start + 4 <= n and matches_ci_exact_lower(data, start, "null") and !is_alnum_at(data, start + 4) {
    return ParseValue(ok: true, node: JNull, next: start + 4, nonstd: false)
  }
  if start + 4 <= n and matches_ci_exact_lower(data, start, "true") and !is_alnum_at(data, start + 4) {
    return ParseValue(ok: true, node: JTrue, next: start + 4, nonstd: false)
  }
  if start + 5 <= n and matches_ci_exact_lower(data, start, "false") and !is_alnum_at(data, start + 5) {
    return ParseValue(ok: true, node: JFalse, next: start + 5, nonstd: false)
  }
  let names: List[Str] = ["inf", "infinity", "NaN", "QNaN", "SNaN"]
  let kinds: List[Int] = [1, 1, 0, 0, 0]
  var index = 0
  while index < names.len() {
    let name = names[index]
    let len = name.byte_len()
    if start + len <= n and matches_ci(data, start, name) and !is_alnum_at(data, start + len) {
      if kinds[index] == 1 {
        return ParseValue(ok: true, node: JNumber(JsonNumber(kind: DecimalFloat, payload: bytes.from_text("9e999"))), next: start + len, nonstd: true)
      }
      return ParseValue(ok: true, node: JNull, next: start + len, nonstd: true)
    }
    index += 1
  }
  parse_fail_value()
}

pure matches_ci_exact_lower(data: Bytes, start: Int, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  if start + lit.len() > data.len() { return false }
  var i = 0
  while i < lit.len() {
    if (data.byte_at(start + i) ?? 0) != (lit.byte_at(i) ?? 0) { return false }
    i += 1
  }
  true
}

pure is_alnum_at(data: Bytes, index: Int) -> Bool {
  if index >= data.len() { return false }
  ascii_alnum(data.byte_at(index) ?? 0)
}

pure parse_value_at(data: Bytes, start: Int, depth: Int) -> ParseValue {
  let skip = skip_json5_ws(data, start)
  let pos = skip.pos
  let n = data.len()
  if pos >= n { return parse_fail_value() }
  let byte = data.byte_at(pos) ?? 0
  if byte == 123 {
    return parse_object_at(data, pos, depth, skip.nonstd)
  }
  if byte == 91 {
    return parse_array_at(data, pos, depth, skip.nonstd)
  }
  if byte == 34 or byte == 39 {
    let parsed = parse_string_at(data, pos)
    if !parsed.ok { return parse_fail_value() }
    let text_node = parsed.text ?? make_jtext(CanonicalText, b"")
    return ParseValue(ok: true, node: JString(text_node), next: parsed.next, nonstd: skip.nonstd or parsed.nonstd)
  }
  if byte == 45 or byte == 43 or byte == 46 or is_digit_byte(byte) {
    let numeric = parse_number_at(data, pos)
    if !numeric.ok { return numeric }
    return ParseValue(ok: true, node: numeric.node, next: numeric.next, nonstd: skip.nonstd or numeric.nonstd)
  }
  if byte == 116 or byte == 102 or byte == 110 or byte == 78 or byte == 73 or byte == 105 or byte == 81 or byte == 113 or byte == 83 or byte == 115 {
    let named = parse_named_literal(data, pos)
    if !named.ok { return named }
    return ParseValue(ok: true, node: named.node, next: named.next, nonstd: skip.nonstd or named.nonstd)
  }
  parse_fail_value()
}

pure parse_object_at(data: Bytes, start: Int, depth: Int, incoming_nonstd: Bool) -> ParseValue {
  let newdepth = depth + 1
  if newdepth > MAX_DEPTH { return parse_fail_value() }
  let n = data.len()
  var nonstd = incoming_nonstd
  var j = start + 1
  let initial = skip_json5_ws(data, j)
  j = initial.pos
  nonstd = nonstd or initial.nonstd
  if j < n and (data.byte_at(j) ?? 0) == 125 {
    return ParseValue(ok: true, node: JObject([]), next: j + 1, nonstd: nonstd)
  }
  var fields: List[JsonField] = []
  var going = true
  while going {
    if j >= n { return parse_fail_value() }
    let key_byte = data.byte_at(j) ?? 0
    var key_text: JText? = null
    if key_byte == 34 or key_byte == 39 {
      let parsed_key = parse_string_at(data, j)
      if !parsed_key.ok { return parse_fail_value() }
      key_text = parsed_key.text
      j = parsed_key.next
      nonstd = nonstd or parsed_key.nonstd
    } else {
      let unquoted = parse_unquoted_key(data, j)
      if !unquoted.ok { return parse_fail_value() }
      key_text = unquoted.key
      j = unquoted.next
      nonstd = true
    }
    let after_key = skip_json5_ws(data, j)
    j = after_key.pos
    nonstd = nonstd or after_key.nonstd
    if j >= n or (data.byte_at(j) ?? 0) != 58 { return parse_fail_value() }
    j += 1
    let value = parse_value_at(data, j, newdepth)
    if !value.ok or value.node == null { return parse_fail_value() }
    nonstd = nonstd or value.nonstd
    let value_node = value.node ?? JNull
    fields += [JsonField(key: key_text ?? make_jtext(CanonicalText, b""), value: value_node)]
    j = value.next
    let after_value = skip_json5_ws(data, j)
    j = after_value.pos
    nonstd = nonstd or after_value.nonstd
    if j >= n { return parse_fail_value() }
    let delimiter = data.byte_at(j) ?? 0
    if delimiter == 44 {
      j += 1
      let after_comma = skip_json5_ws(data, j)
      j = after_comma.pos
      nonstd = nonstd or after_comma.nonstd
      if j < n and (data.byte_at(j) ?? 0) == 125 {
        nonstd = true
        return ParseValue(ok: true, node: JObject(fields), next: j + 1, nonstd: nonstd)
      }
    } else if delimiter == 125 {
      return ParseValue(ok: true, node: JObject(fields), next: j + 1, nonstd: nonstd)
    } else {
      return parse_fail_value()
    }
  }
  parse_fail_value()
}

pure parse_array_at(data: Bytes, start: Int, depth: Int, incoming_nonstd: Bool) -> ParseValue {
  let newdepth = depth + 1
  if newdepth > MAX_DEPTH { return parse_fail_value() }
  let n = data.len()
  var nonstd = incoming_nonstd
  var j = start + 1
  let initial = skip_json5_ws(data, j)
  j = initial.pos
  nonstd = nonstd or initial.nonstd
  if j < n and (data.byte_at(j) ?? 0) == 93 {
    return ParseValue(ok: true, node: JArray([]), next: j + 1, nonstd: nonstd)
  }
  var items: List[JsonNode] = []
  var going = true
  while going {
    let value = parse_value_at(data, j, newdepth)
    if !value.ok or value.node == null { return parse_fail_value() }
    nonstd = nonstd or value.nonstd
    items += [value.node ?? JNull]
    j = value.next
    let after_value = skip_json5_ws(data, j)
    j = after_value.pos
    nonstd = nonstd or after_value.nonstd
    if j >= n { return parse_fail_value() }
    let delimiter = data.byte_at(j) ?? 0
    if delimiter == 44 {
      j += 1
      let after_comma = skip_json5_ws(data, j)
      j = after_comma.pos
      nonstd = nonstd or after_comma.nonstd
      if j < n and (data.byte_at(j) ?? 0) == 93 {
        nonstd = true
        return ParseValue(ok: true, node: JArray(items), next: j + 1, nonstd: nonstd)
      }
    } else if delimiter == 93 {
      return ParseValue(ok: true, node: JArray(items), next: j + 1, nonstd: nonstd)
    } else {
      return parse_fail_value()
    }
  }
  parse_fail_value()
}

pure parse_document(input: Bytes) -> ParsedDoc {
  let data = c_string_bytes(input)
  if data.len() == 0 { return ParsedDoc(ok: false, node: null, nonstd: false) }
  let parsed = parse_value_at(data, 0, 0)
  if !parsed.ok or parsed.node == null { return ParsedDoc(ok: false, node: null, nonstd: false) }
  let trailing = skip_json5_ws(data, parsed.next)
  if trailing.pos < data.len() { return ParsedDoc(ok: false, node: null, nonstd: false) }
  ParsedDoc(ok: true, node: parsed.node, nonstd: parsed.nonstd or trailing.nonstd)
}

type JbSize = {ok: Bool, n: Int, sz: Int}
type JbDecode = {ok: Bool, node: JsonNode?, next: Int}

pure header_len(payload_size: Int) -> Int {
  if payload_size <= 11 { 1 } else if payload_size <= 255 { 2 } else if payload_size <= 65535 { 3 } else { 5 }
}

pure jb_payload(data: Bytes, index: Int) -> JbSize {
  let length = data.len()
  if index < 0 or index >= length { return JbSize(ok: false, n: 0, sz: 0) }
  let first = data.byte_at(index) ?? 0
  let high = first.word_shr(4)
  var n = 0
  var sz = 0
  if high <= 11 {
    n = 1
    sz = high
  } else if high == 12 {
    if index + 1 >= length { return JbSize(ok: false, n: 0, sz: 0) }
    n = 2
    sz = data.byte_at(index + 1) ?? 0
  } else if high == 13 {
    if index + 2 >= length { return JbSize(ok: false, n: 0, sz: 0) }
    n = 3
    sz = (data.byte_at(index + 1) ?? 0) * 256 + (data.byte_at(index + 2) ?? 0)
  } else if high == 14 {
    if index + 4 >= length { return JbSize(ok: false, n: 0, sz: 0) }
    n = 5
    sz = (((data.byte_at(index + 1) ?? 0) * 256 + (data.byte_at(index + 2) ?? 0)) * 256 + (data.byte_at(index + 3) ?? 0)) * 256 + (data.byte_at(index + 4) ?? 0)
  } else {
    if index + 8 >= length { return JbSize(ok: false, n: 0, sz: 0) }
    if (data.byte_at(index + 1) ?? 0) != 0 or (data.byte_at(index + 2) ?? 0) != 0 or (data.byte_at(index + 3) ?? 0) != 0 or (data.byte_at(index + 4) ?? 0) != 0 {
      return JbSize(ok: false, n: 0, sz: 0)
    }
    n = 9
    sz = (((data.byte_at(index + 5) ?? 0) * 256 + (data.byte_at(index + 6) ?? 0)) * 256 + (data.byte_at(index + 7) ?? 0)) * 256 + (data.byte_at(index + 8) ?? 0)
  }
  if index + n + sz > length { return JbSize(ok: false, n: 0, sz: 0) }
  JbSize(ok: true, n: n, sz: sz)
}

pure jb_validity(data: Bytes, start: Int, end: Int, depth: Int) -> Bool {
  if depth > MAX_DEPTH { return false }
  if start < 0 or start >= end or end > data.len() { return false }
  let size = jb_payload(data, start)
  if !size.ok { return false }
  if start + size.n + size.sz != end { return false }
  let x = (data.byte_at(start) ?? 0).word_and(15)
  let payload_start = start + size.n
  if x == 0 or x == 1 or x == 2 {
    return size.n + size.sz == 1
  }
  if x == 3 {
    if size.sz < 1 { return false }
    var j = payload_start
    if (data.byte_at(j) ?? 0) == 45 {
      j += 1
      if size.sz < 2 { return false }
    }
    while j < end {
      if !is_digit_byte(data.byte_at(j) ?? 0) { return false }
      j += 1
    }
    return true
  }
  if x == 4 {
    if size.sz < 3 { return false }
    var j = payload_start
    if (data.byte_at(j) ?? 0) == 45 {
      if size.sz < 4 { return false }
      j += 1
    }
    if (data.byte_at(j) ?? 0) != 48 { return false }
    if (data.byte_at(j + 1) ?? 0) != 120 and (data.byte_at(j + 1) ?? 0) != 88 { return false }
    j += 2
    while j < end {
      if !is_hex_byte(data.byte_at(j) ?? 0) { return false }
      j += 1
    }
    return true
  }
  if x == 5 or x == 6 {
    if size.sz < 2 { return false }
    var seen = 0
    var j = payload_start
    if (data.byte_at(j) ?? 0) == 45 {
      j += 1
      if size.sz < 3 { return false }
    }
    if (data.byte_at(j) ?? 0) == 46 {
      if x == 5 { return false }
      if j + 1 >= end or !is_digit_byte(data.byte_at(j + 1) ?? 0) { return false }
      j += 2
      seen = 1
    } else if (data.byte_at(j) ?? 0) == 48 and x == 5 {
      if j + 3 > end { return false }
      let next = data.byte_at(j + 1) ?? 0
      if next != 46 and next != 101 and next != 69 { return false }
      j += 1
    }
    while j < end {
      let c = data.byte_at(j) ?? 0
      if is_digit_byte(c) {
        j += 1
      } else if c == 46 {
        if seen > 0 { return false }
        if x == 5 and (j == end - 1 or !is_digit_byte(data.byte_at(j + 1) ?? 0)) { return false }
        seen = 1
        j += 1
      } else if c == 101 or c == 69 {
        if seen == 2 { return false }
        if j == end - 1 { return false }
        if (data.byte_at(j + 1) ?? 0) == 43 or (data.byte_at(j + 1) ?? 0) == 45 {
          j += 1
          if j == end - 1 { return false }
        }
        seen = 2
        j += 1
      } else {
        return false
      }
    }
    return seen != 0
  }
  if x == 7 or x == 8 or x == 9 {
    var j = payload_start
    while j < end {
      let byte = data.byte_at(j) ?? 0
      if !json_is_ok(byte) and byte != 39 {
        if byte == 34 {
          if x == 8 { return false }
        } else if byte <= 31 {
          if x == 8 { return false }
        } else if byte != 92 or j + 1 >= end {
          return false
        } else {
          let next = data.byte_at(j + 1) ?? 0
          if next == 34 or next == 92 or next == 47 or next == 98 or next == 102 or next == 110 or next == 114 or next == 116 {
            j += 1
          } else if next == 117 {
            if j + 5 >= end { return false }
            if hex4_at(data, j + 2, end) < 0 { return false }
            j += 1
          } else if x != 9 {
            return false
          } else {
            let step = unescape_one(data, j, end)
            if !step.valid or step.code == INVALID_CHAR { return false }
            j = step.next - 1
          }
        }
      }
      j += 1
    }
    return true
  }
  if x == 10 { return true }
  if x == 11 {
    var j = payload_start
    while j < end {
      let child = jb_payload(data, j)
      if !child.ok { return false }
      let child_end = j + child.n + child.sz
      if child_end > end { return false }
      if !jb_validity(data, j, child_end, depth + 1) { return false }
      j = child_end
    }
    return j == end
  }
  if x == 12 {
    var j = payload_start
    var count = 0
    while j < end {
      let child = jb_payload(data, j)
      if !child.ok { return false }
      let child_end = j + child.n + child.sz
      if child_end > end { return false }
      if (count.word_and(1)) == 0 {
        let label_x = (data.byte_at(j) ?? 0).word_and(15)
        if label_x < 7 or label_x > 10 { return false }
      }
      if !jb_validity(data, j, child_end, depth + 1) { return false }
      count += 1
      j = child_end
    }
    return j == end and (count.word_and(1)) == 0
  }
  false
}

pure json_arg_is_jsonb(data: Bytes) -> Bool {
  let length = data.len()
  if length == 0 { return false }
  let first = data.byte_at(0) ?? 0
  if first.word_and(15) > 12 { return false }
  let size = jb_payload(data, 0)
  if !size.ok { return false }
  if size.sz + size.n != length { return false }
  if (first.word_and(15)) <= 2 and size.sz != 0 { return false }
  if size.sz > 7 { return true }
  if first == 123 or first == 91 or is_digit_byte(first) {
    return jb_validity(data, 0, length, 1)
  }
  true
}

pure decode_jsonb_node(data: Bytes, start: Int, end: Int, depth: Int) -> JbDecode {
  if depth > MAX_DEPTH { return JbDecode(ok: false, node: null, next: start) }
  let size = jb_payload(data, start)
  if !size.ok { return JbDecode(ok: false, node: null, next: start) }
  let node_end = start + size.n + size.sz
  if node_end != end { return JbDecode(ok: false, node: null, next: start) }
  let payload_start = start + size.n
  let payload = data[payload_start..node_end]
  let x = (data.byte_at(start) ?? 0).word_and(15)
  if x == 0 {
    if size.sz != 0 { return JbDecode(ok: false, node: null, next: start) }
    return JbDecode(ok: true, node: JNull, next: node_end)
  }
  if x == 1 {
    if size.sz != 0 { return JbDecode(ok: false, node: null, next: start) }
    return JbDecode(ok: true, node: JTrue, next: node_end)
  }
  if x == 2 {
    if size.sz != 0 { return JbDecode(ok: false, node: null, next: start) }
    return JbDecode(ok: true, node: JFalse, next: node_end)
  }
  if x == 3 { return JbDecode(ok: true, node: JNumber(JsonNumber(kind: DecimalInt, payload: payload)), next: node_end) }
  if x == 4 { return JbDecode(ok: true, node: JNumber(JsonNumber(kind: HexInt, payload: payload)), next: node_end) }
  if x == 5 { return JbDecode(ok: true, node: JNumber(JsonNumber(kind: DecimalFloat, payload: payload)), next: node_end) }
  if x == 6 { return JbDecode(ok: true, node: JNumber(JsonNumber(kind: Json5Float, payload: payload)), next: node_end) }
  if x == 7 or x == 8 { return JbDecode(ok: true, node: JString(make_jtext(CanonicalText, payload)), next: node_end) }
  if x == 9 { return JbDecode(ok: true, node: JString(make_jtext(Json5Text, payload)), next: node_end) }
  if x == 10 { return JbDecode(ok: true, node: JString(make_jtext(SqlRawText, payload)), next: node_end) }
  if x == 11 {
    var items: List[JsonNode] = []
    var j = payload_start
    while j < node_end {
      let child_size = jb_payload(data, j)
      if !child_size.ok { return JbDecode(ok: false, node: null, next: start) }
      let child_end = j + child_size.n + child_size.sz
      if child_end > node_end { return JbDecode(ok: false, node: null, next: start) }
      let child = decode_jsonb_node(data, j, child_end, depth + 1)
      if !child.ok or child.node == null { return JbDecode(ok: false, node: null, next: start) }
      items += [child.node ?? JNull]
      j = child_end
    }
    return JbDecode(ok: true, node: JArray(items), next: node_end)
  }
  if x == 12 {
    var fields: List[JsonField] = []
    var j = payload_start
    while j < node_end {
      let label_size = jb_payload(data, j)
      if !label_size.ok { return JbDecode(ok: false, node: null, next: start) }
      let label_end = j + label_size.n + label_size.sz
      if label_end > node_end { return JbDecode(ok: false, node: null, next: start) }
      let label = decode_jsonb_node(data, j, label_end, depth + 1)
      if !label.ok or label.node == null { return JbDecode(ok: false, node: null, next: start) }
      var key_text: JText? = null
      match label.node {
        JString(text) => key_text = text,
        else => return JbDecode(ok: false, node: null, next: start),
      }
      let value_size = jb_payload(data, label_end)
      if !value_size.ok { return JbDecode(ok: false, node: null, next: start) }
      let value_end = label_end + value_size.n + value_size.sz
      if value_end > node_end { return JbDecode(ok: false, node: null, next: start) }
      let value = decode_jsonb_node(data, label_end, value_end, depth + 1)
      if !value.ok or value.node == null { return JbDecode(ok: false, node: null, next: start) }
      fields += [JsonField(key: key_text ?? make_jtext(CanonicalText, b""), value: value.node ?? JNull)]
      j = value_end
    }
    return JbDecode(ok: true, node: JObject(fields), next: node_end)
  }
  JbDecode(ok: false, node: null, next: start)
}

pure decode_jsonb(data: Bytes) -> Result[JsonNode, failure.DbError] {
  if data.len() == 0 or !jb_validity(data, 0, data.len(), 1) { return Err(malformed_failure()) }
  let decoded = decode_jsonb_node(data, 0, data.len(), 1)
  if !decoded.ok or decoded.node == null { return Err(malformed_failure()) }
  Ok(decoded.node ?? JNull)
}

pure parse_json_arg(input: value.Value) -> Result[JsonNode?, failure.DbError] {
  match input {
    value.SqlNull => Ok(null),
    value.SqlInt(integer) => {
      let doc = parse_document(number.integer_text(integer))
      if !doc.ok or doc.node == null { return Err(malformed_failure()) }
      Ok(doc.node)
    }
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return Ok(null) }
      let rendered = number.real_to_text(real_value) ?? value.SqlText(b"")
      let text = match rendered {
        value.SqlText(data) => data,
        else => b"",
      }
      let doc = parse_document(text)
      if !doc.ok or doc.node == null { return Err(malformed_failure()) }
      Ok(doc.node)
    }
    value.SqlText(data) => {
      let doc = parse_document(data)
      if !doc.ok or doc.node == null { return Err(malformed_failure()) }
      Ok(doc.node)
    }
    value.SqlBlob(data) => {
      if json_arg_is_jsonb(data) {
        let node = decode_jsonb(data)?
        return Ok(node)
      }
      let doc = parse_document(data)
      if !doc.ok or doc.node == null { return Err(malformed_failure()) }
      Ok(doc.node)
    }
  }
}

pure uint64_to_double(bits: Int) -> Float {
  if bits >= 0 { return bits.float() }
  let mantissa = bits.word_shr(11).word_and(9007199254740991)
  let remainder = bits.word_and(2047)
  var m = mantissa
  if remainder > 1024 or (remainder == 1024 and m.word_and(1) != 0) { m += 1 }
  var exponent = 1086
  if m >= 9007199254740992 {
    m = m.word_shr(1)
    exponent += 1
  }
  let fraction = m.word_and(4503599627370495)
  let double_bits = exponent.word_shl(52).word_or(fraction)
  let bytes_value = bytes.from_ints([
    double_bits.word_shr(56).word_and(255), double_bits.word_shr(48).word_and(255),
    double_bits.word_shr(40).word_and(255), double_bits.word_shr(32).word_and(255),
    double_bits.word_shr(24).word_and(255), double_bits.word_shr(16).word_and(255),
    double_bits.word_shr(8).word_and(255), double_bits.word_and(255),
  ]) ?? b""
  bytes.unpack_float(bytes_value, 0, "binary64", "big") ?? 0.0
}

pure uint64_text(bits: Int) -> Bytes {
  if bits >= 0 { return number.integer_text(bits) }
  var high = bits.word_shr(32).word_and(4294967295)
  var low = bits.word_and(4294967295)
  if high == 0 and low == 0 { return b"0" }
  var digits: List[Int] = []
  while high > 0 or low > 0 {
    let high_quotient = high / 10
    let high_remainder = high % 10
    let combined = high_remainder * 4294967296 + low
    let low_quotient = combined / 10
    let low_remainder = combined % 10
    digits += [48 + low_remainder]
    high = high_quotient
    low = low_quotient
  }
  var out: List[Int] = []
  var i = digits.len() - 1
  while i >= 0 {
    out += [digits[i]]
    i -= 1
  }
  bytes.from_ints(out) ?? b""
}

pure render_float5(payload: Bytes) -> Result[Bytes, failure.DbError] {
  let n = payload.len()
  if n == 0 { return Err(malformed_failure()) }
  var out: List[Int] = []
  var k = 0
  if (payload.byte_at(0) ?? 0) == 45 {
    out += [45]
    if n <= 1 { return Err(malformed_failure()) }
    k = 1
  }
  if k < n and (payload.byte_at(k) ?? 0) == 46 { out += [48] }
  while k < n {
    let c = payload.byte_at(k) ?? 0
    out += [c]
    if c == 46 and (k + 1 == n or !is_digit_byte(byte_at_or_zero(payload, k + 1))) { out += [48] }
    k += 1
  }
  Ok(bytes.from_ints(out) ?? b"")
}

pure render_hexint(payload: Bytes) -> Result[Bytes, failure.DbError] {
  let n = payload.len()
  if n == 0 { return Err(malformed_failure()) }
  var negative = false
  var k = 2
  if (payload.byte_at(0) ?? 0) == 45 {
    negative = true
    k = 3
  } else if (payload.byte_at(0) ?? 0) == 43 {
    k = 3
  }
  if k > n { return Err(malformed_failure()) }
  var u = 0
  var overflow = false
  var i = k
  while i < n {
    let digit = hex_value(payload.byte_at(i) ?? 0)
    if digit < 0 { return Err(malformed_failure()) }
    if u.word_shr(60) != 0 {
      overflow = true
    } else {
      u = u.word_shl(4).word_or(digit)
    }
    i += 1
  }
  if overflow {
    if negative { return Ok(bytes.from_text("-9.0e999")) }
    return Ok(bytes.from_text("9.0e999"))
  }
  let decimal = uint64_text(u)
  if negative { return Ok(bytes.concat([b"-", decimal])) }
  Ok(decimal)
}

pure render_number(num: JsonNumber) -> Result[Bytes, failure.DbError] {
  match num.kind {
    DecimalInt => Ok(num.payload),
    DecimalFloat => Ok(num.payload),
    Json5Float => render_float5(num.payload),
    HexInt => render_hexint(num.payload),
  }
}

pure too_deep_failure() -> failure.DbError {
  failure.DbError.Sql(message: "JSON nested too deep")
}

pure render_node(node: JsonNode, depth: Int) -> Result[Bytes, failure.DbError] {
  match node {
    JNull => Ok(bytes.from_text("null")),
    JTrue => Ok(bytes.from_text("true")),
    JFalse => Ok(bytes.from_text("false")),
    JNumber(num) => render_number(num),
    JString(text) => Ok(bytes.concat([b"\"", text.raw, b"\""])),
    JArray(items) => {
      let next_depth = depth + 1
      if next_depth > MAX_DEPTH { return Err(too_deep_failure()) }
      var parts: List[Bytes] = [b"["]
      var index = 0
      while index < items.len() {
        if index > 0 { parts += [b","] }
        let child = render_node(items[index], next_depth)?
        parts += [child]
        index += 1
      }
      parts += [b"]"]
      Ok(bytes.concat(parts))
    }
    JObject(fields) => {
      let next_depth = depth + 1
      if next_depth > MAX_DEPTH { return Err(too_deep_failure()) }
      var parts: List[Bytes] = [b"{"]
      var index = 0
      while index < fields.len() {
        if index > 0 { parts += [b","] }
        let field = fields[index]
        let value_bytes = render_node(field.value, next_depth)?
        parts += [b"\"", field.key.raw, b"\":", value_bytes]
        index += 1
      }
      parts += [b"}"]
      Ok(bytes.concat(parts))
    }
  }
}

pure text_total_size(text: JText) -> Int {
  let payload_size = text.payload.len()
  header_len(payload_size) + payload_size
}

pure node_payload_size(node: JsonNode) -> Int {
  match node {
    JNull => 0,
    JTrue => 0,
    JFalse => 0,
    JNumber(num) => num.payload.len(),
    JString(text) => text.payload.len(),
    JArray(items) => {
      var size = 0
      for item in items { size += node_total_size(item) }
      size
    },
    JObject(fields) => {
      var size = 0
      for field in fields { size += text_total_size(field.key) + node_total_size(field.value) }
      size
    },
  }
}

pure node_total_size(node: JsonNode) -> Int {
  let payload_size = node_payload_size(node)
  header_len(payload_size) + payload_size
}

pure node_type_name(node: JsonNode) -> Str {
  match node {
    JNull => "null",
    JTrue => "true",
    JFalse => "false",
    JNumber(num) => match num.kind {
      DecimalInt => "integer",
      HexInt => "integer",
      DecimalFloat => "real",
      Json5Float => "real",
    },
    JString(_) => "text",
    JArray(_) => "array",
    JObject(_) => "object",
  }
}

pure node_is_container(node: JsonNode) -> Bool {
  match node {
    JArray(_) => true,
    JObject(_) => true,
    else => false,
  }
}

pure parse_decimal_json_int(payload: Bytes) -> Result[value.Value, failure.DbError] {
  let n = payload.len()
  if n == 0 { return Err(malformed_failure()) }
  let negative = (payload.byte_at(0) ?? 0) == 45
  let digits = if negative { payload[1..n] } else { payload }
  let scan = number.parse_integer_text(digits)
  if scan.code == 0 {
    if negative {
      if scan.value == 0 { return Ok(value.SqlInt(0)) }
      return Ok(value.SqlInt(0 - scan.value))
    }
    return Ok(value.SqlInt(scan.value))
  }
  if scan.code == 3 and negative { return Ok(value.SqlInt(SMALLEST_INT)) }
  if scan.code == 1 { return Err(malformed_failure()) }
  let full = if negative { bytes.concat([b"-", digits]) } else { digits }
  let real_scan = number.parse_real_text(full)
  if real_scan.code <= 0 { return Err(malformed_failure()) }
  Ok(value.SqlReal(real_scan.value))
}

pure parse_hex_json_int(payload: Bytes) -> Result[value.Value, failure.DbError] {
  let n = payload.len()
  if n < 3 { return Err(malformed_failure()) }
  let negative = (payload.byte_at(0) ?? 0) == 45
  let base = if negative { 1 } else { 0 }
  if base + 2 > n { return Err(malformed_failure()) }
  if (payload.byte_at(base) ?? 0) != 48 { return Err(malformed_failure()) }
  let marker = payload.byte_at(base + 1) ?? 0
  if marker != 120 and marker != 88 { return Err(malformed_failure()) }
  var i = base + 2
  while i < n and (payload.byte_at(i) ?? 0) == 48 { i += 1 }
  let digit_start = i
  var u = 0
  while i < n {
    let digit = hex_value(payload.byte_at(i) ?? 0)
    if digit < 0 { break }
    u = u.word_shl(4).word_or(digit)
    i += 1
  }
  let count = i - digit_start
  if count > 16 or i < n {
    let real_scan = number.parse_real_text(payload)
    if real_scan.code <= 0 { return Err(malformed_failure()) }
    return Ok(value.SqlReal(real_scan.value))
  }
  if u < 0 {
    let positive = uint64_to_double(u)
    if negative { return Ok(value.SqlReal(0.0 - positive)) }
    return Ok(value.SqlReal(positive))
  }
  if negative { return Ok(value.SqlInt(0 - u)) }
  Ok(value.SqlInt(u))
}

pure parse_float_json(payload: Bytes) -> Result[value.Value, failure.DbError] {
  let scan = number.parse_real_text(payload)
  if scan.code <= 0 { return Err(malformed_failure()) }
  Ok(value.SqlReal(scan.value))
}

pure number_to_sql(num: JsonNumber) -> Result[value.Value, failure.DbError] {
  match num.kind {
    DecimalInt => parse_decimal_json_int(num.payload),
    HexInt => parse_hex_json_int(num.payload),
    DecimalFloat => parse_float_json(num.payload),
    Json5Float => parse_float_json(num.payload),
  }
}

pure node_to_sql_primitive(node: JsonNode) -> Result[value.Value, failure.DbError] {
  match node {
    JNull => Ok(value.SqlNull),
    JTrue => Ok(value.SqlInt(1)),
    JFalse => Ok(value.SqlInt(0)),
    JNumber(num) => number_to_sql(num),
    JString(text) => Ok(value.SqlText(text.content)),
    JArray(_) => Ok(value.SqlNull),
    JObject(_) => Ok(value.SqlNull),
  }
}

pure node_value_column(node: JsonNode) -> Result[value.Value, failure.DbError] {
  if node_is_container(node) {
    let rendered = render_node(node, 0)?
    return Ok(value.SqlText(rendered))
  }
  node_to_sql_primitive(node)
}

pure node_atom_column(node: JsonNode) -> Result[value.Value, failure.DbError] {
  if node_is_container(node) { return Ok(value.SqlNull) }
  node_to_sql_primitive(node)
}

enum LookupKind { LookupFound, LookupNotFound, LookupPathError, LookupTooDeep }

type LookupResult = {kind: LookupKind, node: JsonNode?, offset: Int, label_offset: Int?}
type PathKey = {ok: Bool, content: Bytes, raw: Bytes, next: Int, raw_key: Bool}

enum IndexStatus { IndexOk, IndexNotFound, IndexError }
type IndexParse = {status: IndexStatus, index: Int, next: Int}

pure not_found_lookup() -> LookupResult {
  LookupResult(kind: LookupNotFound, node: null, offset: 0, label_offset: null)
}

pure path_error_lookup() -> LookupResult {
  LookupResult(kind: LookupPathError, node: null, offset: 0, label_offset: null)
}

pure too_deep_lookup() -> LookupResult {
  LookupResult(kind: LookupTooDeep, node: null, offset: 0, label_offset: null)
}

pure parse_path_key(path: Bytes, dot_pos: Int) -> PathKey {
  let n = path.len()
  let first = byte_at_or_zero(path, dot_pos + 1)
  if first == 34 {
    let start = dot_pos + 2
    var i = start
    var raw_key = true
    while i < n and (path.byte_at(i) ?? 0) != 34 {
      if (path.byte_at(i) ?? 0) == 92 {
        raw_key = false
        if i + 1 >= n { return PathKey(ok: false, content: b"", raw: b"", next: i, raw_key: false) }
        i += 2
      } else {
        i += 1
      }
    }
    if i >= n { return PathKey(ok: false, content: b"", raw: b"", next: i, raw_key: false) }
    let key_raw = path[start..i]
    let content = if raw_key { key_raw } else { decode_json_string(key_raw) }
    return PathKey(ok: true, content: content, raw: key_raw, next: i + 1, raw_key: raw_key)
  }
  if first == 0 { return PathKey(ok: false, content: b"", raw: b"", next: dot_pos + 1, raw_key: true) }
  let start = dot_pos + 1
  var i = start
  while i < n {
    let c = path.byte_at(i) ?? 0
    if c == 46 or c == 91 { break }
    i += 1
  }
  if i == start { return PathKey(ok: false, content: b"", raw: b"", next: start, raw_key: true) }
  let key_raw = path[start..i]
  PathKey(ok: true, content: key_raw, raw: key_raw, next: i, raw_key: true)
}

pure parse_array_index(path: Bytes, bracket_pos: Int, array_len: Int) -> IndexParse {
  let n = path.len()
  var i = bracket_pos + 1
  var kk = 0
  while i < n and is_digit_byte(path.byte_at(i) ?? 0) {
    if kk < 1000000000 { kk = kk * 10 + ((path.byte_at(i) ?? 0) - 48) }
    i += 1
  }
  if i > bracket_pos + 1 and i < n and (path.byte_at(i) ?? 0) == 93 {
    return IndexParse(status: IndexOk, index: kk, next: i + 1)
  }
  if bracket_pos + 1 < n and (path.byte_at(bracket_pos + 1) ?? 0) == 35 {
    i = bracket_pos + 2
    if i < n and (path.byte_at(i) ?? 0) == 45 and i + 1 < n and is_digit_byte(path.byte_at(i + 1) ?? 0) {
      i += 1
      var nn = 0
      while i < n and is_digit_byte(path.byte_at(i) ?? 0) {
        if nn < 1000000000 { nn = nn * 10 + ((path.byte_at(i) ?? 0) - 48) }
        i += 1
      }
      if nn > array_len { return IndexParse(status: IndexNotFound, index: 0, next: i) }
      kk = array_len - nn
    } else {
      kk = array_len
    }
    if i >= n or (path.byte_at(i) ?? 0) != 93 {
      return IndexParse(status: IndexError, index: 0, next: i)
    }
    return IndexParse(status: IndexOk, index: kk, next: i + 1)
  }
  IndexParse(status: IndexError, index: 0, next: i)
}

pure lookup_offset(node: JsonNode, path: Bytes, pos: Int, base_offset: Int, label_offset: Int?, depth: Int) -> LookupResult {
  if pos >= path.len() {
    return LookupResult(kind: LookupFound, node: node, offset: base_offset, label_offset: label_offset)
  }
  let marker = path.byte_at(pos) ?? 0
  if marker == 46 {
    let key = parse_path_key(path, pos)
    if !key.ok { return path_error_lookup() }
    match node {
      JObject(fields) => {
        var label_pos = base_offset + header_len(node_payload_size(node))
        for field in fields {
          let label_size = text_total_size(field.key)
          let value_pos = label_pos + label_size
          if field.key.content == key.content {
            let next_depth = depth + 1
            if next_depth >= MAX_DEPTH { return too_deep_lookup() }
            return lookup_offset(field.value, path, key.next, value_pos, label_pos, next_depth)
          }
          label_pos = value_pos + node_total_size(field.value)
        }
        not_found_lookup()
      },
      else => not_found_lookup(),
    }
  } else if marker == 91 {
    match node {
      JArray(items) => {
        let parsed = parse_array_index(path, pos, items.len())
        if parsed.status == IndexError { return path_error_lookup() }
        if parsed.status == IndexNotFound { return not_found_lookup() }
        if parsed.index >= items.len() { return not_found_lookup() }
        let next_depth = depth + 1
        if next_depth >= MAX_DEPTH { return too_deep_lookup() }
        var element_pos = base_offset + header_len(node_payload_size(node))
        var index = 0
        while index < parsed.index {
          element_pos += node_total_size(items[index])
          index += 1
        }
        lookup_offset(items[parsed.index], path, parsed.next, element_pos, null, next_depth)
      },
      else => not_found_lookup(),
    }
  } else {
    path_error_lookup()
  }
}

enum MutateKind { MutateDelete, MutateSet }
enum MutateStatus { MutateDone, MutateNotFound, MutateDeleted, MutatePathError, MutateTooDeep }

type MutateResult = {status: MutateStatus, node: JsonNode?}

pure mutate_done(node: JsonNode) -> MutateResult {
  MutateResult(status: MutateDone, node: node)
}

pure mutate_error(status: MutateStatus) -> MutateResult {
  MutateResult(status: status, node: null)
}

pure key_for_insert(key: PathKey) -> JText {
  if key.raw_key {
    make_jtext(SqlRawText, key.raw)
  } else {
    make_jtext(Json5Text, key.raw)
  }
}

pure mutate_node(node: JsonNode, path: Bytes, pos: Int, depth: Int, kind: MutateKind, replacement: JsonNode) -> MutateResult {
  if pos >= path.len() {
    match kind {
      MutateDelete => MutateResult(status: MutateDeleted, node: null),
      MutateSet => mutate_done(replacement),
    }
  } else {
    let marker = path.byte_at(pos) ?? 0
    if marker == 46 {
      let key = parse_path_key(path, pos)
      if !key.ok { return mutate_error(MutatePathError) }
      match node {
        JObject(fields) => {
          var found = -1
          var index = 0
          while index < fields.len() {
            if fields[index].key.content == key.content {
              found = index
              break
            }
            index += 1
          }
          if found >= 0 {
            let next_depth = depth + 1
            if next_depth >= MAX_DEPTH { return mutate_error(MutateTooDeep) }
            let child = mutate_node(fields[found].value, path, key.next, next_depth, kind, replacement)
            match child.status {
              MutateNotFound => mutate_error(MutateNotFound),
              MutatePathError => mutate_error(MutatePathError),
              MutateTooDeep => mutate_error(MutateTooDeep),
              MutateDone => {
                var updated: List[JsonField] = []
                var i = 0
                while i < fields.len() {
                  if i == found {
                    updated += [JsonField(key: fields[i].key, value: child.node ?? JNull)]
                  } else {
                    updated += [fields[i]]
                  }
                  i += 1
                }
                mutate_done(JObject(updated))
              },
              MutateDeleted => {
                var updated: List[JsonField] = []
                var i = 0
                while i < fields.len() {
                  if i != found { updated += [fields[i]] }
                  i += 1
                }
                mutate_done(JObject(updated))
              },
            }
          } else if kind == MutateDelete {
            mutate_error(MutateNotFound)
          } else {
            let built = build_subtree(path, key.next, depth, kind, replacement)
            match built.status {
              MutateDone => {
                let key_text = key_for_insert(key)
                var updated: List[JsonField] = []
                for field in fields { updated += [field] }
                updated += [JsonField(key: key_text, value: built.node ?? JNull)]
                mutate_done(JObject(updated))
              },
              MutateNotFound => mutate_error(MutateNotFound),
              MutatePathError => mutate_error(MutatePathError),
              MutateTooDeep => mutate_error(MutateTooDeep),
              MutateDeleted => mutate_error(MutateNotFound),
            }
          }
        },
        else => mutate_error(MutateNotFound),
      }
    } else if marker == 91 {
      match node {
        JArray(items) => {
          let parsed = parse_array_index(path, pos, items.len())
          if parsed.status == IndexError { return mutate_error(MutatePathError) }
          if parsed.status == IndexNotFound { return mutate_error(MutateNotFound) }
          if parsed.index < items.len() {
            let next_depth = depth + 1
            if next_depth >= MAX_DEPTH { return mutate_error(MutateTooDeep) }
            let child = mutate_node(items[parsed.index], path, parsed.next, next_depth, kind, replacement)
            match child.status {
              MutateNotFound => mutate_error(MutateNotFound),
              MutatePathError => mutate_error(MutatePathError),
              MutateTooDeep => mutate_error(MutateTooDeep),
              MutateDone => {
                var updated: List[JsonNode] = []
                var i = 0
                while i < items.len() {
                  if i == parsed.index {
                    updated += [child.node ?? JNull]
                  } else {
                    updated += [items[i]]
                  }
                  i += 1
                }
                mutate_done(JArray(updated))
              },
              MutateDeleted => {
                var updated: List[JsonNode] = []
                var i = 0
                while i < items.len() {
                  if i != parsed.index { updated += [items[i]] }
                  i += 1
                }
                mutate_done(JArray(updated))
              },
            }
          } else if kind == MutateSet and parsed.index == items.len() {
            let built = build_subtree(path, parsed.next, depth, kind, replacement)
            match built.status {
              MutateDone => {
                var updated: List[JsonNode] = []
                for item in items { updated += [item] }
                updated += [built.node ?? JNull]
                mutate_done(JArray(updated))
              },
              MutateNotFound => mutate_error(MutateNotFound),
              MutatePathError => mutate_error(MutatePathError),
              MutateTooDeep => mutate_error(MutateTooDeep),
              MutateDeleted => mutate_error(MutateNotFound),
            }
          } else {
            mutate_error(MutateNotFound)
          }
        },
        else => mutate_error(MutateNotFound),
      }
    } else {
      mutate_error(MutatePathError)
    }
  }
}

pure build_subtree(path: Bytes, tail_pos: Int, depth: Int, kind: MutateKind, replacement: JsonNode) -> MutateResult {
  if tail_pos >= path.len() { return mutate_done(replacement) }
  if depth + 1 >= MAX_DEPTH { return mutate_error(MutateTooDeep) }
  let marker = path.byte_at(tail_pos) ?? 0
  let container = if marker == 46 { JObject([]) } else { JArray([]) }
  mutate_node(container, path, tail_pos, depth + 1, kind, replacement)
}

pure sql_quote_bytes(data: Bytes) -> Bytes {
  var out: List[Int] = [39]
  var i = 0
  while i < data.len() {
    let byte = data.byte_at(i) ?? 0
    out += [byte]
    if byte == 39 { out += [39] }
    i += 1
  }
  out += [39]
  bytes.from_ints(out) ?? b""
}

pure bytes_to_str(data: Bytes) -> Str {
  data.utf8() ?? ""
}

pure bad_path_failure(path: Bytes) -> failure.DbError {
  let quoted = sql_quote_bytes(path)
  failure.DbError.Sql(message: "bad JSON path: " + bytes_to_str(quoted))
}

pure value_to_text_for_path(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => number.integer_text(integer),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data,
      else => b"",
    },
    value.SqlText(data) => data,
    value.SqlBlob(data) => data,
  }
}

pure value_to_text_full(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => number.integer_text(integer),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data,
      else => b"",
    },
    value.SqlText(data) => data,
    value.SqlBlob(data) => data,
  }
}

## One JSON function argument; JsonValue marks a value carrying SQLite's JSON subtype.
export enum JsonArgument { SqlValue(value.Value), JsonValue(value.Value) }

## A JSON function result and whether the returned text carries the JSON subtype.
export type JsonCallResult = {value: value.Value, json: Bool}

pure argument_value(argument: JsonArgument) -> value.Value {
  match argument {
    SqlValue(item) => item,
    JsonValue(item) => item,
  }
}

pure argument_is_json(argument: JsonArgument) -> Bool {
  match argument {
    SqlValue(_) => false,
    JsonValue(_) => true,
  }
}

pure json_real_json_text(real_value: Float) -> Bytes {
  if number.real_is_nan(real_value) { return b"null" }
  let rendered = number.real_to_text(real_value) ?? value.SqlText(b"null")
  let data = match rendered {
    value.SqlText(text) => text,
    else => b"null",
  }
  if data == b"Inf" { return b"9.0e+999" }
  if data == b"-Inf" { return b"-9.0e+999" }
  data
}

pure sql_value_json(item: value.Value, json_subtype: Bool) -> Result[Bytes, failure.DbError] {
  match item {
    value.SqlNull => Ok(bytes.from_text("null")),
    value.SqlInt(integer) => Ok(number.integer_text(integer)),
    value.SqlReal(real_value) => Ok(json_real_json_text(real_value)),
    value.SqlText(data) => {
      if json_subtype {
        Ok(data)
      } else {
        Ok(bytes.concat([b"\"", json_escape_interior(data), b"\""]))
      }
    },
    value.SqlBlob(data) => {
      if json_arg_is_jsonb(data) {
        let node = decode_jsonb(data)?
        render_node(node, 0)
      } else {
        Err(failure.DbError.Sql(message: "JSON cannot hold BLOB values"))
      }
    },
  }
}

pure sql_argument_to_node(argument: JsonArgument) -> Result[JsonNode, failure.DbError] {
  let item = argument_value(argument)
  match item {
    value.SqlNull => Ok(JNull),
    value.SqlInt(integer) => Ok(JNumber(JsonNumber(kind: DecimalInt, payload: number.integer_text(integer)))),
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return Ok(JNull) }
      let rendered = number.real_to_text(real_value) ?? value.SqlText(b"0.0")
      let data = match rendered {
        value.SqlText(text) => text,
        else => b"0.0",
      }
      if data == b"Inf" { return Ok(JNumber(JsonNumber(kind: DecimalFloat, payload: b"9e999"))) }
      if data == b"-Inf" { return Ok(JNumber(JsonNumber(kind: DecimalFloat, payload: b"-9e999"))) }
      Ok(JNumber(JsonNumber(kind: DecimalFloat, payload: data)))
    },
    value.SqlText(data) => {
      if argument_is_json(argument) {
        let doc = parse_document(data)
        if !doc.ok or doc.node == null { return Err(malformed_failure()) }
        return Ok(doc.node ?? JNull)
      }
      Ok(JString(make_jtext(SqlRawText, data)))
    },
    value.SqlBlob(data) => {
      if json_arg_is_jsonb(data) {
        let node = decode_jsonb(data)?
        return Ok(node)
      }
      Err(failure.DbError.Sql(message: "JSON cannot hold BLOB values"))
    },
  }
}

pure merge_patch(target: JsonNode, patch: JsonNode, depth: Int) -> Result[JsonNode, failure.DbError] {
  match patch {
    JObject(patch_fields) => {
      var fields: List[JsonField] = []
      match target {
        JObject(existing) => {
          for field in existing { fields += [field] }
        },
        else => (),
      }
      for patch_field in patch_fields {
        var found = -1
        var index = 0
        while index < fields.len() {
          if fields[index].key.content == patch_field.key.content {
            found = index
            break
          }
          index += 1
        }
        if found >= 0 {
          match patch_field.value {
            JNull => {
              var updated: List[JsonField] = []
              var i = 0
              while i < fields.len() {
                if i != found { updated += [fields[i]] }
                i += 1
              }
              fields = updated
            },
            else => {
              if depth >= MAX_DEPTH { return Err(too_deep_failure()) }
              let merged = merge_patch(fields[found].value, patch_field.value, depth + 1)?
              var updated: List[JsonField] = []
              var i = 0
              while i < fields.len() {
                if i == found {
                  updated += [JsonField(key: fields[i].key, value: merged)]
                } else {
                  updated += [fields[i]]
                }
                i += 1
              }
              fields = updated
            },
          }
        } else {
          match patch_field.value {
            JNull => (),
            JObject(_) => {
              if depth >= MAX_DEPTH { return Err(too_deep_failure()) }
              let merged = merge_patch(JObject([]), patch_field.value, depth + 1)?
              fields += [JsonField(key: patch_field.key, value: merged)]
            },
            else => {
              fields += [JsonField(key: patch_field.key, value: patch_field.value)]
            },
          }
        }
      }
      Ok(JObject(fields))
    },
    else => Ok(patch),
  }
}

pure value_to_flag_int(item: value.Value) -> Int {
  match item {
    value.SqlNull => 0,
    value.SqlInt(integer) => integer,
    value.SqlReal(real_value) => number.real_to_integer(real_value),
    value.SqlText(data) => number.parse_integer_text(data).value,
    value.SqlBlob(data) => number.parse_integer_text(data).value,
  }
}

pure json_valid_status(item: value.Value, flags: Int) -> Result[value.Value, failure.DbError] {
  match item {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlBlob(data) => {
      if json_arg_is_jsonb(data) {
        var valid = false
        if flags.word_and(4) != 0 {
          valid = true
        } else if flags.word_and(8) != 0 {
          valid = jb_validity(data, 0, data.len(), 1)
        }
        if valid { return Ok(value.SqlInt(1)) }
        return Ok(value.SqlInt(0))
      }
      if flags.word_and(3) == 0 { return Ok(value.SqlInt(0)) }
      let doc = parse_document(data)
      let valid = doc.ok and (flags.word_and(2) != 0 or !doc.nonstd)
      if valid { return Ok(value.SqlInt(1)) }
      Ok(value.SqlInt(0))
    },
    else => {
      if flags.word_and(3) == 0 { return Ok(value.SqlInt(0)) }
      let text = value_to_text_full(item) ?? b""
      let doc = parse_document(text)
      let valid = doc.ok and (flags.word_and(2) != 0 or !doc.nonstd)
      if valid { return Ok(value.SqlInt(1)) }
      Ok(value.SqlInt(0))
    },
  }
}

pure path_bytes_from(value_item: value.Value) -> Bytes? {
  let raw = value_to_text_for_path(value_item)
  if raw == null { return null }
  c_string_bytes(raw ?? b"")
}

pure arrow_alphanum(data: Bytes) -> Bool {
  var i = 0
  while i < data.len() {
    let byte = data.byte_at(i) ?? 0
    if !ascii_alnum(byte) and byte != 95 { return false }
    i += 1
  }
  true
}

pure arrow_path_suffix(path_bytes: Bytes, original: value.Value) -> Bytes {
  match original {
    value.SqlInt(_) => {
      let prefix = if path_bytes.len() > 0 and (path_bytes.byte_at(0) ?? 0) == 45 { b"[#" } else { b"[" }
      bytes.concat([prefix, path_bytes, b"]"])
    },
    else => {
      if arrow_alphanum(path_bytes) {
        bytes.concat([b".", path_bytes])
      } else if path_bytes.len() >= 3 and (path_bytes.byte_at(0) ?? 0) == 91 and (path_bytes.byte_at(path_bytes.len() - 1) ?? 0) == 93 {
        path_bytes
      } else {
        bytes.concat([b".\"", path_bytes, b"\""])
      }
    },
  }
}

enum JsonFunctionName {
  JJson,
  JJsonArray,
  JJsonArrayLength,
  JJsonExtract,
  JJsonObject,
  JJsonPatch,
  JJsonRemove,
  JJsonSet,
  JJsonType,
  JJsonValid,
  JArrow,
  JArrowText,
  JUnsupported,
  JUnknown,
}

pure parse_json_function(name: Str) -> JsonFunctionName {
  if name == "json" { return JJson }
  if name == "json_array" { return JJsonArray }
  if name == "json_array_length" { return JJsonArrayLength }
  if name == "json_extract" { return JJsonExtract }
  if name == "json_object" { return JJsonObject }
  if name == "json_patch" { return JJsonPatch }
  if name == "json_remove" { return JJsonRemove }
  if name == "json_set" { return JJsonSet }
  if name == "json_type" { return JJsonType }
  if name == "json_valid" { return JJsonValid }
  if name == "->" { return JArrow }
  if name == "->>" { return JArrowText }
  if name == "json_insert" or name == "json_replace" or name == "json_array_insert" or name == "json_quote" or name == "json_error_position" or name == "json_pretty" {
    return JUnsupported
  }
  if name == "json_tree" or name == "jsonb_group_array" or name == "jsonb_group_object" {
    return JUnsupported
  }
  if name == "jsonb" or name == "jsonb_array" or name == "jsonb_extract" or name == "jsonb_insert" or name == "jsonb_object" or name == "jsonb_patch" or name == "jsonb_remove" or name == "jsonb_replace" or name == "jsonb_set" {
    return JUnsupported
  }
  JUnknown
}

## Checks a JSON function's name and argument count where a value never decides it: unimplemented JSON functions fail Unsupported and the counts SQLite rejects at prepare time fail with SQLite's message.
export pure check_arguments(name: Str, argc: Int) -> Result[Unit, failure.DbError] {
  let kind = parse_json_function(name)
  if kind == JUnknown { return Ok(()) }
  if kind == JUnsupported { return Err(unsupported_function(name)) }
  if argc > 1000 { return Err(too_many_arguments(name)) }
  if kind == JJson {
    if argc != 1 { return Err(wrong_arguments("json")) }
  } else if kind == JJsonArrayLength {
    if argc != 1 and argc != 2 { return Err(wrong_arguments("json_array_length")) }
  } else if kind == JJsonObject {
    if argc.word_and(1) != 0 { return Err(failure.DbError.Sql(message: "json_object() requires an even number of arguments")) }
  } else if kind == JJsonPatch {
    if argc != 2 { return Err(wrong_arguments("json_patch")) }
  } else if kind == JJsonSet {
    if argc > 0 and argc.word_and(1) == 0 { return Err(failure.DbError.Sql(message: "json_set() needs an odd number of arguments")) }
  } else if kind == JJsonType {
    if argc != 1 and argc != 2 { return Err(wrong_arguments("json_type")) }
  } else if kind == JJsonValid {
    if argc != 1 and argc != 2 { return Err(wrong_arguments("json_valid")) }
  } else if kind == JArrow {
    if argc != 2 { return Err(wrong_arguments("->")) }
  } else if kind == JArrowText {
    if argc != 2 { return Err(wrong_arguments("->>")) }
  }
  Ok(())
}

pure json_call_json(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() != 1 { return Err(wrong_arguments("json")) }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let rendered = render_node(node ?? JNull, 0)?
  Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
}

pure json_call_array(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  var parts: List[Bytes] = [b"["]
  var index = 0
  while index < args.len() {
    if index > 0 { parts += [b","] }
    let item = sql_value_json(argument_value(args[index]), argument_is_json(args[index]))?
    parts += [item]
    index += 1
  }
  parts += [b"]"]
  Ok(JsonCallResult(value: value.SqlText(bytes.concat(parts)), json: true))
}

pure json_call_array_length(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() != 1 and args.len() != 2 { return Err(wrong_arguments("json_array_length")) }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let root = node ?? JNull
  if args.len() == 1 {
    match root {
      JArray(items) => return Ok(JsonCallResult(value: value.SqlInt(items.len()), json: false)),
      else => return Ok(JsonCallResult(value: value.SqlInt(0), json: false)),
    }
  }
  let path_bytes_opt = path_bytes_from(argument_value(args[1]))
  if path_bytes_opt == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let path_bytes = path_bytes_opt ?? b""
  if path_bytes.len() == 0 or (path_bytes.byte_at(0) ?? 0) != 36 {
    return Err(bad_path_failure(path_bytes))
  }
  let suffix = path_bytes[1..]
  let found = lookup_offset(root, suffix, 0, 0, null, 0)
  match found.kind {
    LookupNotFound => return Ok(JsonCallResult(value: value.SqlNull, json: false)),
    LookupPathError => return Err(bad_path_failure(path_bytes)),
    LookupTooDeep => return Err(failure.DbError.Sql(message: "JSON path too deep")),
    LookupFound => {
      match found.node ?? JNull {
        JArray(items) => Ok(JsonCallResult(value: value.SqlInt(items.len()), json: false)),
        else => Ok(JsonCallResult(value: value.SqlInt(0), json: false)),
      }
    },
  }
}

pure extract_single_result(node: JsonNode, mode: Int) -> Result[JsonCallResult, failure.DbError] {
  if mode == 1 {
    let rendered = render_node(node, 0)?
    return Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
  }
  if mode == 2 {
    if node_is_container(node) {
      let rendered = render_node(node, 0)?
      return Ok(JsonCallResult(value: value.SqlText(rendered), json: false))
    }
    let primitive = node_to_sql_primitive(node)?
    return Ok(JsonCallResult(value: primitive, json: false))
  }
  if node_is_container(node) {
    let rendered = render_node(node, 0)?
    return Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
  }
  let primitive = node_to_sql_primitive(node)?
  Ok(JsonCallResult(value: primitive, json: false))
}

pure json_call_extract(name: Str, args: List[JsonArgument], mode: Int) -> Result[JsonCallResult?, failure.DbError] {
  let is_arrow = mode != 0
  if is_arrow {
    if args.len() != 2 { return Err(wrong_arguments(name)) }
  } else if args.len() < 2 {
    return Ok(JsonCallResult(value: value.SqlNull, json: false))
  }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let root = node ?? JNull
  if args.len() == 2 {
    let path_item = argument_value(args[1])
    let path_bytes_opt = path_bytes_from(path_item)
    if path_bytes_opt == null {
      return Ok(JsonCallResult(value: value.SqlNull, json: false))
    }
    let path_bytes = path_bytes_opt ?? b""
    var suffix = b""
    if path_bytes.len() > 0 and (path_bytes.byte_at(0) ?? 0) == 36 {
      suffix = path_bytes[1..]
    } else if is_arrow {
      suffix = arrow_path_suffix(path_bytes, path_item)
    } else {
      return Err(bad_path_failure(path_bytes))
    }
    let found = lookup_offset(root, suffix, 0, 0, null, 0)
    match found.kind {
      LookupFound => {
        let result = extract_single_result(found.node ?? JNull, mode)?
        return Ok(result)
      },
      LookupNotFound => return Ok(JsonCallResult(value: value.SqlNull, json: false)),
      LookupPathError => return Err(bad_path_failure(path_bytes)),
      LookupTooDeep => return Err(failure.DbError.Sql(message: "JSON path too deep")),
    }
  }
  var parts: List[Bytes] = [b"["]
  var i = 1
  while i < args.len() {
    if i > 1 { parts += [b","] }
    let path_item = argument_value(args[i])
    let path_bytes_opt = path_bytes_from(path_item)
    if path_bytes_opt == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
    let path_bytes = path_bytes_opt ?? b""
    if path_bytes.len() == 0 or (path_bytes.byte_at(0) ?? 0) != 36 {
      return Err(bad_path_failure(path_bytes))
    }
    let suffix = path_bytes[1..]
    let found = lookup_offset(root, suffix, 0, 0, null, 0)
    match found.kind {
      LookupNotFound => parts += [b"null"],
      LookupPathError => return Err(bad_path_failure(path_bytes)),
      LookupTooDeep => return Err(failure.DbError.Sql(message: "JSON path too deep")),
      LookupFound => {
        let rendered = render_node(found.node ?? JNull, 0)?
        parts += [rendered]
      },
    }
    i += 1
  }
  parts += [b"]"]
  Ok(JsonCallResult(value: value.SqlText(bytes.concat(parts)), json: true))
}

pure json_call_object(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len().word_and(1) != 0 {
    return Err(failure.DbError.Sql(message: "json_object() requires an even number of arguments"))
  }
  var parts: List[Bytes] = [b"{"]
  var index = 0
  while index < args.len() {
    let key_item = argument_value(args[index])
    var key_bytes = b""
    match key_item {
      value.SqlText(data) => key_bytes = data,
      else => return Err(failure.DbError.Sql(message: "json_object() labels must be TEXT")),
    }
    if index > 0 { parts += [b","] }
    let encoded = sql_value_json(argument_value(args[index + 1]), argument_is_json(args[index + 1]))?
    parts += [b"\"", json_escape_interior(key_bytes), b"\":", encoded]
    index += 2
  }
  parts += [b"}"]
  Ok(JsonCallResult(value: value.SqlText(bytes.concat(parts)), json: true))
}

pure json_call_patch(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() != 2 { return Err(wrong_arguments("json_patch")) }
  let target = parse_json_arg(argument_value(args[0]))?
  if target == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let patch = parse_json_arg(argument_value(args[1]))?
  if patch == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let merged = merge_patch(target ?? JNull, patch ?? JNull, 0)?
  let rendered = render_node(merged, 0)?
  Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
}

pure json_call_remove(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() == 0 { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  var current = node ?? JNull
  var index = 1
  while index < args.len() {
    let path_bytes_opt = path_bytes_from(argument_value(args[index]))
    if path_bytes_opt == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
    let path_bytes = path_bytes_opt ?? b""
    if path_bytes.len() == 0 or (path_bytes.byte_at(0) ?? 0) != 36 {
      return Err(bad_path_failure(path_bytes))
    }
    if path_bytes.len() == 1 { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
    let suffix = path_bytes[1..]
    let changed = mutate_node(current, suffix, 0, 0, MutateDelete, JNull)
    match changed.status {
      MutateDone => current = changed.node ?? current,
      MutateNotFound => (),
      MutatePathError => return Err(bad_path_failure(path_bytes)),
      MutateTooDeep => return Err(failure.DbError.Sql(message: "JSON path too deep")),
      MutateDeleted => (),
    }
    index += 1
  }
  let rendered = render_node(current, 0)?
  Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
}

pure json_call_set(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() == 0 { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  if args.len().word_and(1) == 0 {
    return Err(failure.DbError.Sql(message: "json_set() needs an odd number of arguments"))
  }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  var current = node ?? JNull
  var index = 1
  while index + 1 < args.len() {
    let path_bytes_opt = path_bytes_from(argument_value(args[index]))
    if path_bytes_opt == null {
      index += 2
      continue
    }
    let path_bytes = path_bytes_opt ?? b""
    if path_bytes.len() == 0 or (path_bytes.byte_at(0) ?? 0) != 36 {
      return Err(bad_path_failure(path_bytes))
    }
    let replacement = sql_argument_to_node(args[index + 1])?
    if path_bytes.len() == 1 {
      current = replacement
    } else {
      let suffix = path_bytes[1..]
      let changed = mutate_node(current, suffix, 0, 0, MutateSet, replacement)
      match changed.status {
        MutateDone => current = changed.node ?? current,
        MutateNotFound => (),
        MutatePathError => return Err(bad_path_failure(path_bytes)),
        MutateTooDeep => return Err(failure.DbError.Sql(message: "JSON path too deep")),
        MutateDeleted => (),
      }
    }
    index += 2
  }
  let rendered = render_node(current, 0)?
  Ok(JsonCallResult(value: value.SqlText(rendered), json: true))
}

pure json_call_type(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() != 1 and args.len() != 2 { return Err(wrong_arguments("json_type")) }
  let node = parse_json_arg(argument_value(args[0]))?
  if node == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let root = node ?? JNull
  if args.len() == 1 {
    return Ok(JsonCallResult(value: value.SqlText(bytes.from_text(node_type_name(root))), json: false))
  }
  let path_bytes_opt = path_bytes_from(argument_value(args[1]))
  if path_bytes_opt == null { return Ok(JsonCallResult(value: value.SqlNull, json: false)) }
  let path_bytes = path_bytes_opt ?? b""
  if path_bytes.len() == 0 or (path_bytes.byte_at(0) ?? 0) != 36 {
    return Err(bad_path_failure(path_bytes))
  }
  let suffix = path_bytes[1..]
  let found = lookup_offset(root, suffix, 0, 0, null, 0)
  match found.kind {
    LookupFound => Ok(JsonCallResult(value: value.SqlText(bytes.from_text(node_type_name(found.node ?? JNull))), json: false)),
    LookupNotFound => Ok(JsonCallResult(value: value.SqlNull, json: false)),
    LookupPathError => Err(bad_path_failure(path_bytes)),
    LookupTooDeep => Err(failure.DbError.Sql(message: "JSON path too deep")),
  }
}

pure json_call_valid(args: List[JsonArgument]) -> Result[JsonCallResult?, failure.DbError] {
  if args.len() != 1 and args.len() != 2 { return Err(wrong_arguments("json_valid")) }
  var flags = 1
  if args.len() == 2 {
    let value_flags = value_to_flag_int(argument_value(args[1]))
    if value_flags < 1 or value_flags > 15 {
      return Err(failure.DbError.Sql(message: "FLAGS parameter to json_valid() must be between 1 and 15"))
    }
    flags = value_flags
  }
  let outcome = json_valid_status(argument_value(args[0]), flags)?
  Ok(JsonCallResult(value: outcome, json: false))
}

## Calls a JSON function with an argument carrying JSON subtype, returning the SQLite result and whether it has JSON subtype.
export proc subtyped_call(name: Str, args: List[JsonArgument], facts: relation.Facts) -> Result[JsonCallResult?, failure.DbError] {
  let _facts = facts
  let kind = parse_json_function(name)
  if kind == JUnknown { return Ok(null) }
  if kind == JUnsupported { return Err(unsupported_function(name)) }
  if args.len() > 1000 { return Err(too_many_arguments(name)) }
  match kind {
    JJson => json_call_json(args),
    JJsonArray => json_call_array(args),
    JJsonArrayLength => json_call_array_length(args),
    JJsonExtract => json_call_extract("json_extract", args, 0),
    JJsonObject => json_call_object(args),
    JJsonPatch => json_call_patch(args),
    JJsonRemove => json_call_remove(args),
    JJsonSet => json_call_set(args),
    JJsonType => json_call_type(args),
    JJsonValid => json_call_valid(args),
    JArrow => json_call_extract("->", args, 1),
    JArrowText => json_call_extract("->>", args, 2),
    else => Ok(null),
  }
}

## Calls a JSON function with operands that carry the JSON subtype, returning the SQLite result and whether it has JSON subtype.
export proc operand_call(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[JsonCallResult?, failure.DbError] {
  var arguments: List[JsonArgument] = []
  for operand in args {
    if operand.json { arguments += [JsonValue(operand.value)] } else { arguments += [SqlValue(operand.value)] }
  }
  subtyped_call(name, arguments, facts)
}

## Calls a JSON function by its lowercase name, matching relation.FunctionCaller. Operand json marks the JSON subtype.
export proc call(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  match operand_call(name, args, facts) {
    Ok(optional) => match optional {
      null => Ok(null),
      else => Ok((optional ?? JsonCallResult(value: value.SqlNull, json: false)).value),
    },
    Err(error_value) => Err(error_value),
  }
}

pure fail_stream(error_value: failure.DbError) -> Result[Unit, failure.DbError] {
  Err(error_value)
}

pure key_path_component(text: JText) -> Bytes {
  let payload = text.payload
  var need_quote = payload.len() == 0 or !ascii_alpha(payload.byte_at(0) ?? 0)
  if !need_quote {
    var i = 0
    while i < payload.len() {
      if !ascii_alnum(payload.byte_at(i) ?? 0) {
        need_quote = true
        break
      }
      i += 1
    }
  }
  if need_quote { bytes.concat([b".\"", payload, b"\""]) } else { bytes.concat([b".", payload]) }
}

pure make_each_row(key: value.Value, node: JsonNode, id: Int, parent: value.Value, fullkey: Bytes, path_value: Bytes) -> Result[List[value.Value], failure.DbError] {
  let value_column = node_value_column(node)?
  let atom_column = node_atom_column(node)?
  let type_column = value.SqlText(bytes.from_text(node_type_name(node)))
  Ok([key, value_column, type_column, atom_column, value.SqlInt(id), parent, value.SqlText(fullkey), value.SqlText(path_value)])
}

## Yields json_each rows [key, value, type, atom, id, parent, fullkey, path] for the selected JSON container. A null input, a null path, or a path that matches nothing yields no rows; the caller passes $ as path when json_each omits it.
export stream each(input: value.Value?, path: value.Value?) -> Stream[List[value.Value]] {
  if input != null and path != null {
    let input_value = input ?? value.SqlNull
    let path_value = path ?? value.SqlNull
    match input_value {
      value.SqlNull => (),
      else => {
        match path_value {
          value.SqlNull => (),
          else => {
            let node_opt = parse_json_arg(input_value)?
            if node_opt != null {
              let root = node_opt ?? JNull
              let path_bytes_opt = path_bytes_from(path_value)
              if path_bytes_opt != null {
                let root_path = path_bytes_opt ?? b""
                if root_path.len() == 0 or (root_path.byte_at(0) ?? 0) != 36 {
                  let _error = fail_stream(bad_path_failure(root_path))?
                } else {
                  let suffix = root_path[1..]
                  let found = lookup_offset(root, suffix, 0, 0, null, 0)
                  match found.kind {
                    LookupNotFound => (),
                    LookupPathError => {
                      let _error = fail_stream(bad_path_failure(root_path))?
                    },
                    LookupTooDeep => {
                      let _error = fail_stream(failure.DbError.Sql(message: "JSON path too deep"))?
                    },
                    LookupFound => {
                      let target = found.node ?? JNull
                      match target {
                        JArray(items) => {
                          var offset = found.offset + header_len(node_payload_size(target))
                          var index = 0
                          while index < items.len() {
                            let fullkey = bytes.concat([root_path, b"[", number.integer_text(index), b"]"])
                            let row = make_each_row(value.SqlInt(index), items[index], offset, value.SqlNull, fullkey, root_path)?
                            yield row
                            offset += node_total_size(items[index])
                            index += 1
                          }
                        },
                        JObject(fields) => {
                          var label_offset = found.offset + header_len(node_payload_size(target))
                          for field in fields {
                            let value_offset = label_offset + text_total_size(field.key)
                            let fullkey = bytes.concat([root_path, key_path_component(field.key)])
                            let row = make_each_row(value.SqlText(field.key.content), field.value, label_offset, value.SqlNull, fullkey, root_path)?
                            yield row
                            label_offset = value_offset + node_total_size(field.value)
                          }
                        },
                        else => {
                          let id = found.label_offset ?? found.offset
                          let row = make_each_row(value.SqlNull, target, id, value.SqlNull, root_path, root_path)?
                          yield row
                        },
                      }
                    },
                  }
                }
              }
            }
          },
        }
      },
    }
  }
}
