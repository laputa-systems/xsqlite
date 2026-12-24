use src.rel.value.number

test integer_text_parses_sqlite_boundaries { |_|
  let max = number.parse_integer_text(bytes.from_text("9223372036854775807"))
  assert max.value == 9223372036854775807 and max.code == 0, "int64 max is exact"
  let over = number.parse_integer_text(bytes.from_text("9223372036854775808"))
  assert over.value == 9223372036854775807 and over.code == 3, "2^63 is the special positive overflow"
  let min = number.parse_integer_text(bytes.from_text("-9223372036854775808"))
  assert min.value == -9223372036854775807 - 1 and min.code == 0, "int64 min is exact"
  let under = number.parse_integer_text(bytes.from_text("-9223372036854775809"))
  assert under.value == -9223372036854775807 - 1 and under.code == 2, "below int64 min saturates"
}

test integer_text_handles_prefix_and_whitespace { |_|
  let prefix = number.parse_integer_text(bytes.from_text("12abc"))
  assert prefix.value == 12 and prefix.code == 1, "cast parsing stops at the first non-digit"
  let padded = number.parse_integer_text(bytes.from_ints([32, 9, 10, 11, 12, 13, 45, 49, 55, 32, 32])?)
  assert padded.value == -17 and padded.code == 0, "whitespace surrounds a signed integer"
  let blank = number.parse_integer_text(bytes.from_text("   "))
  assert blank.value == 0 and blank.code == -1, "whitespace alone has no digits"
  let zeroes = number.parse_integer_text(bytes.from_text("00012"))
  assert zeroes.value == 12 and zeroes.code == 0, "leading zeros are skipped"
  let hex = number.parse_integer_text(bytes.from_text("0x10"))
  assert hex.value == 0 and hex.code == 1, "hex is not accepted by Atoi64"
  let nul = number.parse_integer_text(bytes.from_ints([49, 50, 0, 51])?)
  assert nul.value == 12 and nul.code == 1, "an embedded NUL is trailing text"
}

test integer_text_renders_canonical_digits { |_|
  assert number.integer_text(0) == b"0", "zero renders as one digit"
  assert number.integer_text(-9223372036854775807 - 1) == b"-9223372036854775808", "min int64 renders exactly"
  assert number.integer_text(9223372036854775807) == b"9223372036854775807", "max int64 renders exactly"
}
