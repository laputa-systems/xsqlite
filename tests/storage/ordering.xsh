use src.contracts.value
use src.storage.codec.ordering

test ordering_cross_class { |_|
  let positive_inf = bytes.unpack_float(bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  let negative_inf = bytes.unpack_float(bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  let ordered: List[value.Value] = [
    value.SqlNull,
    value.SqlReal(negative_inf),
    value.SqlInt(-9223372036854775807 - 1),
    value.SqlReal(-1.5),
    value.SqlInt(-1),
    value.SqlReal(-0.5),
    value.SqlInt(0),
    value.SqlReal(0.5),
    value.SqlInt(1),
    value.SqlReal(1.5),
    value.SqlInt(2),
    value.SqlReal(positive_inf),
    value.SqlText(bytes.from_text("")),
    value.SqlText(bytes.from_text("A")),
    value.SqlText(bytes.from_text("a")),
    value.SqlBlob(bytes.from_text("")),
    value.SqlBlob(bytes.from_ints([0])?),
  ]
  for i in range(ordered.len()) {
    for j in range(ordered.len()) {
      let result = ordering.compare_values(ordered[i], ordered[j], value.Binary)
      if i < j {
        assert result == -1, f"ordered value {i} is less than {j}"
      } else if i == j {
        assert result == 0, f"ordered value {i} equals itself"
      } else {
        assert result == 1, f"ordered value {i} is greater than {j}"
      }
    }
  }
  assert ordering.compare_values(value.SqlInt(1), value.SqlReal(1.0), value.Binary) == 0, "equal integer and real compare equal"
  assert ordering.compare_values(value.SqlNull, value.SqlInt(0), value.Binary) == -1, "NULL sorts before integers"
  assert ordering.compare_values(value.SqlInt(9223372036854775807), value.SqlText(bytes.from_text("")), value.Binary) == -1, "integers sort before text"
  assert ordering.compare_values(value.SqlText(bytes.from_text("")), value.SqlBlob(bytes.from_text("")), value.Binary) == -1, "text sorts before blobs"
}

test ordering_exact_numeric_bounds { |_|
  assert ordering.compare_values(value.SqlInt(9007199254740993), value.SqlReal(9007199254740992.0), value.Binary) == 1, "2^53+1 is above the rounded double"
  assert ordering.compare_values(value.SqlReal(9007199254740992.0), value.SqlInt(9007199254740993), value.Binary) == -1, "reverse 2^53 comparison"
  assert ordering.compare_values(value.SqlInt(9007199254740993), value.SqlReal(9007199254740994.0), value.Binary) == -1, "2^53+1 is below the next double"
  assert ordering.compare_values(value.SqlInt(9223372036854775807), value.SqlReal(9223372036854775808.0), value.Binary) == -1, "max int is below 2^63 as a double"
  assert ordering.compare_values(value.SqlInt(9223372036854775807), value.SqlReal(9223372036854774784.0), value.Binary) == 1, "max int is above the largest double below 2^63"
  assert ordering.compare_values(value.SqlInt(-9223372036854775807 - 1), value.SqlReal(-9223372036854775808.0), value.Binary) == 0, "min int equals the exact double -2^63"
  assert ordering.compare_values(value.SqlInt(-9223372036854775807 - 1), value.SqlReal(-9223372036854774784.0), value.Binary) == -1, "min int is below the next double"
  assert ordering.compare_values(value.SqlInt(0), value.SqlReal(-0.5), value.Binary) == 1, "zero is above negative fraction"
  assert ordering.compare_values(value.SqlInt(0), value.SqlReal(0.5), value.Binary) == -1, "zero is below positive fraction"
  assert ordering.compare_values(value.SqlInt(1), value.SqlReal(1.5), value.Binary) == -1, "one is below 1.5"
  assert ordering.compare_values(value.SqlInt(-1), value.SqlReal(-1.5), value.Binary) == 1, "minus one is above negative 1.5"
  let positive_inf = bytes.unpack_float(bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  let negative_inf = bytes.unpack_float(bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  assert ordering.compare_values(value.SqlInt(9223372036854775807), value.SqlReal(positive_inf), value.Binary) == -1, "every int is below positive infinity"
  assert ordering.compare_values(value.SqlInt(-9223372036854775807 - 1), value.SqlReal(negative_inf), value.Binary) == 1, "every int is above negative infinity"
}

test ordering_collations { |_|
  let upper_a = bytes.from_text("A")
  let lower_a = bytes.from_text("a")
  let abc = bytes.from_text("abc")
  let upper_abc = bytes.from_text("ABC")
  let accented_lower = bytes.from_text("é")
  let accented_upper = bytes.from_text("É")
  let trailing = bytes.from_text("a   ")
  let plain = bytes.from_text("a")
  let tabbed = bytes.from_text("a\t")
  let padded = bytes.from_text("a  b  ")
  let unpadded = bytes.from_text("a  b")
  assert ordering.compare_text(upper_a, lower_a, value.Binary) == -1, "binary compares byte values"
  assert ordering.compare_text(upper_a, lower_a, value.NoCase) == 0, "NOCASE folds ASCII case"
  assert ordering.compare_text(abc, upper_abc, value.NoCase) == 0, "NOCASE folds whole strings"
  assert ordering.compare_text(lower_a, bytes.from_text("B"), value.NoCase) == -1, "NOCASE folds both operands"
  assert ordering.compare_text(accented_lower, accented_upper, value.NoCase) == 1, "NOCASE does not fold non-ASCII"
  assert ordering.compare_text(plain, trailing, value.RTrim) == 0, "RTRIM ignores trailing spaces"
  assert ordering.compare_text(plain, tabbed, value.RTrim) == -1, "RTRIM keeps trailing tabs"
  assert ordering.compare_text(padded, unpadded, value.RTrim) == 0, "RTRIM ignores only trailing spaces"
  assert ordering.compare_text(bytes.from_text("ab"), abc, value.Binary) == -1, "shorter prefix sorts first"
  assert ordering.compare_values(value.SqlText(upper_a), value.SqlText(lower_a), value.NoCase) == 0, "value comparison uses the collation"
  assert ordering.compare_values(value.SqlText(plain), value.SqlText(trailing), value.RTrim) == 0, "RTRIM applies to text values"
}

test ordering_index_keys { |_|
  let keys: List[ordering.KeyPart] = [
    ordering.KeyPart(collation: value.Binary, descending: false),
    ordering.KeyPart(collation: value.NoCase, descending: true),
    ordering.KeyPart(collation: value.Binary, descending: false),
  ]
  let left: List[value.Value] = [value.SqlInt(1), value.SqlText(bytes.from_text("A")), value.SqlInt(9)]
  let right: List[value.Value] = [value.SqlInt(1), value.SqlText(bytes.from_text("a")), value.SqlInt(8)]
  assert ordering.compare_index(left, right, keys, 3)? == 1, "third key compares after equal descending NOCASE key"
  assert ordering.compare_index(left, right, keys, 2)? == 0, "prefix two ignores the third key"
  assert ordering.compare_index(left, right, keys, 1)? == 0, "prefix one compares only the first key"
  assert ordering.compare_index(left, right, keys, 0)? == 0, "empty prefix compares equal"
  let b_right: List[value.Value] = [value.SqlInt(1), value.SqlText(bytes.from_text("b")), value.SqlInt(0)]
  assert ordering.compare_index(left, b_right, keys, 2)? == 1, "descending key inverts the NoCase order"
  let desc_keys: List[ordering.KeyPart] = [ordering.KeyPart(collation: value.Binary, descending: true)]
  assert ordering.compare_index([value.SqlInt(1)], [value.SqlInt(2)], desc_keys, 1)? == 1, "descending first key reverses ordering"
  assert ordering.compare_index([value.SqlInt(1), value.SqlInt(99)], [value.SqlInt(2), value.SqlInt(0)], desc_keys, 1)? == 1, "prefix one ignores trailing rowid values"
  assert ordering.compare_index(left, right, keys, 4) is Err(_), "prefix above key count fails"
  assert ordering.compare_index(left, right, keys, -1) is Err(_), "negative prefix fails"
  assert ordering.compare_index([value.SqlInt(1)], right, keys, 2) is Err(_), "short key values fail"
  let trailing_left: List[value.Value] = [value.SqlInt(1), value.SqlText(bytes.from_text("a")), value.SqlInt(9), value.SqlInt(100)]
  let trailing_right: List[value.Value] = [value.SqlInt(1), value.SqlText(bytes.from_text("a")), value.SqlInt(8), value.SqlInt(0)]
  assert ordering.compare_index(trailing_left, trailing_right, keys, 2)? == 0, "trailing index rowid is ignored by a key prefix"
}

test ordering_is_a_total_order { |_|
  let values: List[value.Value] = [
    value.SqlNull,
    value.SqlInt(-9223372036854775807 - 1),
    value.SqlInt(-1),
    value.SqlInt(0),
    value.SqlInt(9007199254740993),
    value.SqlInt(9223372036854775807),
    value.SqlReal(-2.5),
    value.SqlReal(-0.0),
    value.SqlReal(1.5),
    value.SqlReal(9007199254740992.0),
    value.SqlText(bytes.from_text("A")),
    value.SqlText(bytes.from_text("a")),
    value.SqlText(bytes.from_text("b")),
    value.SqlBlob(bytes.from_ints([0, 1])?),
    value.SqlBlob(bytes.from_ints([1])?),
  ]
  for i in range(values.len()) {
    for j in range(values.len()) {
      let forward = ordering.compare_values(values[i], values[j], value.Binary)
      let backward = ordering.compare_values(values[j], values[i], value.Binary)
      assert forward == 0 - backward, "comparison is antisymmetric"
    }
  }
  for i in range(values.len()) {
    for j in range(values.len()) {
      if ordering.compare_values(values[i], values[j], value.Binary) <= 0 {
        for k in range(values.len()) {
          if ordering.compare_values(values[j], values[k], value.Binary) <= 0 {
            assert ordering.compare_values(values[i], values[k], value.Binary) <= 0, "comparison is transitive"
          }
        }
      }
    }
  }
}
