use src.rel.value.number
use src.contracts.value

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

test real_text_parses_sqlite_boundaries { |_|
  let one = number.parse_real_text(bytes.from_text("1.0"))
  assert one.value == 1.0 and one.code == 3, "a decimal point sets the fraction bit"
  let tiny = number.parse_real_text(bytes.from_text("4.9406564584124654e-324"))
  assert bytes.pack_float(tiny.value, "binary64", "big")? == bytes.from_ints([0, 0, 0, 0, 0, 0, 0, 1])?, "the smallest subnormal rounds exactly"
  let huge = number.parse_real_text(bytes.from_text("1.7976931348623157e308"))
  assert bytes.pack_float(huge.value, "binary64", "big")? == bytes.from_ints([127, 239, 255, 255, 255, 255, 255, 255])?, "the largest finite double rounds exactly"
  let prefix = number.parse_real_text(bytes.from_text("12abc"))
  assert prefix.value == 12.0 and prefix.code == -15, "a valid prefix returns a negative status"
  let hex = number.parse_real_text(bytes.from_text("0x10"))
  assert hex.value == 0.0 and hex.code == -11, "hex text parses only the leading zero"
  let negative_zero = number.parse_real_text(bytes.from_text("-0"))
  assert bytes.pack_float(negative_zero.value, "binary64", "big")? == bytes.from_ints([128, 0, 0, 0, 0, 0, 0, 0])?, "negative zero keeps its sign"
}

test real_is_nan_classifies_specials { |_|
  let nan = bytes.unpack_float(bytes.from_ints([127, 248, 0, 0, 0, 0, 0, 0])?, 0, "binary64", "big")?
  let neg_nan = bytes.unpack_float(bytes.from_ints([255, 248, 0, 0, 0, 0, 0, 1])?, 0, "binary64", "big")?
  assert number.real_is_nan(nan), "quiet NaN is NaN"
  assert number.real_is_nan(neg_nan), "negative NaN is NaN"
  let inf = number.parse_real_text(bytes.from_text("1e400")).value
  let neg_inf = number.parse_real_text(bytes.from_text("-1e400")).value
  assert !number.real_is_nan(inf), "positive infinity is not NaN"
  assert !number.real_is_nan(neg_inf), "negative infinity is not NaN"
  assert !number.real_is_nan(0.0), "positive zero is not NaN"
  assert !number.real_is_nan(-0.0), "negative zero is not NaN"
  let subnormal = number.parse_real_text(bytes.from_text("4.9406564584124654e-324")).value
  assert !number.real_is_nan(subnormal), "the smallest subnormal is not NaN"
  let max_finite = number.parse_real_text(bytes.from_text("1.7976931348623157e308")).value
  assert !number.real_is_nan(max_finite), "the largest finite double is not NaN"
}

test real_to_text_matches_sqlite_rendering { |_|
  let one = number.parse_real_text(bytes.from_text("1"))
  assert number.real_to_text(one.value) == value.SqlText(b"1.0"), "an integer real keeps a decimal part"
  let big = number.parse_real_text(bytes.from_text("1e100"))
  assert number.real_to_text(big.value) == value.SqlText(b"1.0e+100"), "large magnitudes use a signed exponent"
  let negative = number.parse_real_text(bytes.from_text("-1e100"))
  assert number.real_to_text(negative.value) == value.SqlText(b"-1.0e+100"), "negative large magnitudes keep their sign"
  let inf = number.parse_real_text(bytes.from_text("1e400"))
  assert number.real_to_text(inf.value) == value.SqlText(b"Inf"), "overflow renders as Inf"
  let neg_inf = number.parse_real_text(bytes.from_text("-1e400"))
  assert number.real_to_text(neg_inf.value) == value.SqlText(b"-Inf"), "negative overflow renders as -Inf"
  let nan = bytes.unpack_float(bytes.from_ints([127, 248, 0, 0, 0, 0, 0, 0])?, 0, "binary64", "big")?
  assert number.real_to_text(nan) == value.SqlNull, "NaN renders as NULL"
  let negative_zero = number.parse_real_text(bytes.from_text("-0.0"))
  assert number.real_to_text(negative_zero.value) == value.SqlText(b"0.0"), "negative zero renders without a sign"
}
