use src.contracts.value
use src.rel.value.compare

test storage_class_order_is_sqlite_order { |_|
  assert compare.compare_values(value.SqlNull, value.SqlInt(-1), value.Binary) < 0, "NULL sorts before numbers"
  assert compare.compare_values(value.SqlInt(1), value.SqlText(b"0"), value.Binary) < 0, "numbers sort before text"
  assert compare.compare_values(value.SqlText(b"z"), value.SqlBlob(b"a"), value.Binary) < 0, "text sorts before blobs"
  assert compare.compare_values(value.SqlInt(1), value.SqlReal(1.0), value.Binary) == 0, "equal numbers compare equal across classes"
}

test integer_real_comparison_is_exact_beyond_2_53 { |_|
  let above = 9007199254740993
  let below = 9007199254740991
  let two53 = 9007199254740992.0
  assert compare.compare_values(value.SqlInt(above), value.SqlReal(two53), value.Binary) > 0, "2^53+1 is above the double 2^53"
  assert compare.compare_values(value.SqlInt(below), value.SqlReal(two53), value.Binary) < 0, "2^53-1 is below the double 2^53"
  assert compare.compare_values(value.SqlInt(9223372036854775807), value.SqlReal(9223372036854775808.0), value.Binary) < 0, "int64 max is below 2^63"
  assert compare.compare_values(value.SqlInt(-9223372036854775807 - 1), value.SqlReal(-9223372036854775808.0), value.Binary) == 0, "int64 min equals -2^63"
  assert compare.compare_values(value.SqlInt(9223372036854775807), value.SqlReal(9223372036854774784.0), value.Binary) > 0, "int64 max is above the largest double below 2^63"
}

test collations_use_raw_bytes { |_|
  assert compare.collate(value.Binary, b"A", b"a") < 0, "binary order is by byte value"
  assert compare.collate(value.NoCase, b"A", b"a") == 0, "nocase folds ASCII letters"
  assert compare.collate(value.NoCase, b"a", b"B") < 0, "nocase compares folded bytes"
  assert compare.collate(value.RTrim, b"a   ", b"a") == 0, "rtrim ignores trailing spaces"
  assert compare.collate(value.RTrim, b"a ", b"a\t") != 0, "rtrim ignores only spaces"
  let nul_left = bytes.from_ints([97, 0, 120])?
  let nul_right = bytes.from_ints([97, 0, 121])?
  assert compare.collate(value.NoCase, nul_left, nul_right) == 0, "nocase stops at an embedded NUL and equal lengths compare equal"
  assert compare.collate(value.Binary, nul_left, nul_right) < 0, "binary keeps comparing past the NUL"
}

test is_and_three_valued_logic { |_|
  assert compare.is_equal(value.SqlNull, value.SqlNull, value.Binary), "NULL IS NULL"
  assert !compare.is_equal(value.SqlNull, value.SqlInt(1), value.Binary), "NULL IS NOT a value"
  assert compare.compare_truth(compare.Equal, value.SqlNull, value.SqlInt(1), value.Binary) == value.IsUnknown, "a NULL comparison is unknown"
  assert compare.compare_truth(compare.NotEqual, value.SqlNull, value.SqlNull, value.Binary) == value.IsUnknown, "NULL != NULL is unknown"
  assert compare.compare_truth(compare.Less, value.SqlInt(1), value.SqlInt(2), value.Binary) == value.IsTrue, "1 < 2"
  assert compare.compare_truth(compare.GreaterEqual, value.SqlInt(1), value.SqlInt(2), value.Binary) == value.IsFalse, "1 >= 2 is false"
  assert compare.is_equal_with_affinity(value.TextAffinity, value.SqlText(b"1"), value.SqlInt(1), value.Binary), "text affinity makes '1' IS 1"
  assert !compare.is_equal(value.SqlText(b"1"), value.SqlInt(1), value.Binary), "without affinity text and integer differ"
}
