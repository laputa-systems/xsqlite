use src.contracts.value
use src.rel.value.arithmetic

test integer_arithmetic_promotes_on_overflow { |_|
  let overflow = arithmetic.add(value.SqlInt(9223372036854775807), value.SqlInt(1))
  assert overflow == value.SqlReal(9223372036854775808.0), "int64 max plus one promotes to real 2^63"
  let product = arithmetic.multiply(value.SqlInt(9223372036854775807), value.SqlInt(2))
  assert product == value.SqlReal(18446744073709551616.0), "int64 max times two promotes to real"
  let minimum = -9223372036854775807 - 1
  let quotient = arithmetic.divide(value.SqlInt(minimum), value.SqlInt(-1))
  assert quotient == value.SqlReal(9223372036854775808.0), "int64 min divided by -1 promotes to real"
  assert arithmetic.add(value.SqlInt(2), value.SqlInt(3)) == value.SqlInt(5), "small integer addition stays integer"
}

test division_and_remainder_edge_cases { |_|
  assert arithmetic.divide(value.SqlInt(1), value.SqlInt(0)) == value.SqlNull, "integer division by zero is NULL"
  assert arithmetic.remainder(value.SqlInt(1), value.SqlInt(0)) == value.SqlNull, "integer remainder by zero is NULL"
  assert arithmetic.divide(value.SqlInt(-7), value.SqlInt(2)) == value.SqlInt(-3), "integer division truncates toward zero"
  assert arithmetic.remainder(value.SqlInt(-7), value.SqlInt(2)) == value.SqlInt(-1), "remainder keeps the dividend sign"
  assert arithmetic.remainder(value.SqlReal(5.5), value.SqlInt(2)) == value.SqlReal(1.0), "real remainder converts to integers and returns real"
  assert arithmetic.divide(value.SqlReal(1.5), value.SqlReal(0.0)) == value.SqlNull, "real division by zero is NULL"
  assert arithmetic.divide(value.SqlNull, value.SqlInt(2)) == value.SqlNull, "NULL divides to NULL"
}

test bit_operators_and_shifts { |_|
  assert arithmetic.bit_not(value.SqlInt(0)) == value.SqlInt(-1), "bitwise NOT of zero is all ones"
  assert arithmetic.bit_and(value.SqlInt(12), value.SqlInt(10)) == value.SqlInt(8), "bitwise AND uses words"
  assert arithmetic.bit_or(value.SqlText(b"12"), value.SqlInt(3)) == value.SqlInt(15), "bitwise OR converts text with Atoi64"
  assert arithmetic.shift_left(value.SqlInt(1), value.SqlInt(65)) == value.SqlInt(0), "large left shifts become zero"
  assert arithmetic.shift_right(value.SqlInt(-1), value.SqlInt(1)) == value.SqlInt(-1), "right shift sign extends"
  assert arithmetic.shift_right(value.SqlInt(-1), value.SqlInt(64)) == value.SqlInt(-1), "right shift by 64 keeps the sign"
  assert arithmetic.shift_right(value.SqlInt(1), value.SqlInt(-1)) == value.SqlInt(2), "negative right shift shifts left"
  assert arithmetic.shift_left(value.SqlInt(1), value.SqlInt(-1)) == value.SqlInt(0), "negative left shift shifts right"
}

test unary_and_concatenation { |_|
  let minimum = -9223372036854775807 - 1
  assert arithmetic.negate(value.SqlInt(minimum)) == value.SqlReal(9223372036854775808.0), "negating int64 min promotes to real"
  assert arithmetic.negate(value.SqlText(b"12abc")) == value.SqlInt(-12), "unary minus numeric-ifies text"
  assert arithmetic.plus(value.SqlText(b"12abc")) == value.SqlText(b"12abc"), "unary plus leaves text unchanged"
  assert arithmetic.concat(value.SqlInt(1), value.SqlText(b"x")) == value.SqlText(b"1x"), "concat stringifies integers"
  assert arithmetic.concat(value.SqlReal(1.5), value.SqlInt(2)) == value.SqlText(b"1.52"), "concat uses SQLite real text"
  assert arithmetic.concat(value.SqlBlob(b"ab"), value.SqlBlob(b"cd")) == value.SqlText(b"abcd"), "concat returns text for blobs"
  assert arithmetic.concat(value.SqlNull, value.SqlText(b"x")) == value.SqlNull, "concat with NULL is NULL"
}

test truth_tables_are_three_valued { |_|
  assert arithmetic.truth_of(value.SqlInt(0)) == value.IsFalse, "zero is false"
  assert arithmetic.truth_of(value.SqlText(b"12abc")) == value.IsTrue, "numeric-looking text is true"
  assert arithmetic.truth_of(value.SqlText(b"abc")) == value.IsFalse, "non-numeric text is false"
  assert arithmetic.truth_of(value.SqlNull) == value.IsUnknown, "NULL truth is unknown"
  assert arithmetic.not_truth(value.IsUnknown) == value.IsUnknown, "NOT unknown is unknown"
  assert arithmetic.and_truth(value.IsFalse, value.IsUnknown) == value.IsFalse, "FALSE AND unknown is FALSE"
  assert arithmetic.or_truth(value.IsTrue, value.IsUnknown) == value.IsTrue, "TRUE OR unknown is TRUE"
  assert arithmetic.and_truth(value.IsTrue, value.IsUnknown) == value.IsUnknown, "TRUE AND unknown is unknown"
  assert arithmetic.or_truth(value.IsFalse, value.IsUnknown) == value.IsUnknown, "FALSE OR unknown is unknown"
}
