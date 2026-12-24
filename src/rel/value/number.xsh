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
