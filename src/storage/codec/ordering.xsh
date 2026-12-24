##! SQLite value ordering, collations and index key comparison.

use src.contracts.failure
use src.contracts.value

## The ordering rule of one index key part.
export type KeyPart = {collation: value.Collation, descending: Bool}

## Compares two text byte strings using the selected SQLite collation.
export pure compare_text(left: Bytes, right: Bytes, collation: value.Collation) -> Int {
  match collation {
    value.Binary => compare_raw(left, right)
    value.NoCase => compare_nocase(left, right)
    value.RTrim => compare_rtrim(left, right)
  }
}

## Compares two SQL values using SQLite's cross-class order and exact numeric comparison.
export pure compare_values(left: value.Value, right: value.Value, collation: value.Collation) -> Int {
  let left_rank = class_rank(left)
  let right_rank = class_rank(right)
  if left_rank < right_rank { return -1 }
  if left_rank > right_rank { return 1 }
  match left {
    value.SqlNull => 0
    value.SqlInt(a) => match right {
      value.SqlInt(b) => compare_ints(a, b)
      value.SqlReal(b) => int_float_compare(a, b)
      else => 0
    }
    value.SqlReal(a) => match right {
      value.SqlInt(b) => 0 - int_float_compare(b, a)
      value.SqlReal(b) => compare_reals(a, b)
      else => 0
    }
    value.SqlText(a) => match right {
      value.SqlText(b) => compare_text(a, b, collation)
      else => 0
    }
    value.SqlBlob(a) => match right {
      value.SqlBlob(b) => compare_raw(a, b)
      else => 0
    }
  }
}

## Compares index keys over the first prefix key parts, honoring collations and descending flags.
export pure compare_index(left: List[value.Value], right: List[value.Value], keys: List[KeyPart], prefix: Int) -> Result[Int, failure.DbError] {
  if prefix < 0 or prefix > keys.len() {
    return Err(failure.DbError.Mismatch(message: "index comparison prefix is outside the key count"))
  }
  if left.len() < prefix or right.len() < prefix {
    return Err(failure.DbError.Mismatch(message: "index key values are shorter than the comparison prefix"))
  }
  for i in range(prefix) {
    let part = keys[i]
    let order = compare_values(left[i], right[i], part.collation)
    if order != 0 {
      if part.descending {
        return Ok(0 - order)
      }
      return Ok(order)
    }
  }
  Ok(0)
}

pure class_rank(item: value.Value) -> Int {
  match item {
    value.SqlNull => 0
    value.SqlInt(_) => 1
    value.SqlReal(_) => 1
    value.SqlText(_) => 2
    value.SqlBlob(_) => 3
  }
}

pure compare_ints(a: Int, b: Int) -> Int {
  if a < b { -1 } else if a > b { 1 } else { 0 }
}

pure compare_reals(a: Float, b: Float) -> Int {
  if a < b { -1 } else if a > b { 1 } else { 0 }
}

pure int_float_compare(integer: Int, real: Float) -> Int {
  if real != real { return 0 }
  if real < -9223372036854775808.0 { return 1 }
  if real >= 9223372036854775808.0 { return -1 }
  let floored = match real.floor() {
    Ok(number) => number
    Err(_) => { if real < 0.0 { return 1 } else { return -1 } }
  }
  let truncated = if real < 0.0 {
    if floored.float() == real { floored } else { floored + 1 }
  } else {
    floored
  }
  if integer < truncated { return -1 }
  if integer > truncated { return 1 }
  let approx = truncated.float()
  if real > approx { return -1 }
  if real < approx { return 1 }
  0
}

pure compare_raw(left: Bytes, right: Bytes) -> Int {
  let left_len = left.len()
  let right_len = right.len()
  let common = if left_len < right_len { left_len } else { right_len }
  for i in range(common) {
    let a = left.byte_at(i) ?? 0
    let b = right.byte_at(i) ?? 0
    if a < b { return -1 }
    if a > b { return 1 }
  }
  if left_len < right_len { -1 } else if left_len > right_len { 1 } else { 0 }
}

pure compare_nocase(left: Bytes, right: Bytes) -> Int {
  let left_len = left.len()
  let right_len = right.len()
  let common = if left_len < right_len { left_len } else { right_len }
  for i in range(common) {
    let a = fold_ascii(left.byte_at(i) ?? 0)
    let b = fold_ascii(right.byte_at(i) ?? 0)
    if a < b { return -1 }
    if a > b { return 1 }
  }
  if left_len < right_len { -1 } else if left_len > right_len { 1 } else { 0 }
}

pure fold_ascii(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { byte + 32 } else { byte }
}

pure compare_rtrim(left: Bytes, right: Bytes) -> Int {
  let left_len = rtrim_length(left)
  let right_len = rtrim_length(right)
  let common = if left_len < right_len { left_len } else { right_len }
  for i in range(common) {
    let a = left.byte_at(i) ?? 0
    let b = right.byte_at(i) ?? 0
    if a < b { return -1 }
    if a > b { return 1 }
  }
  if left_len < right_len { -1 } else if left_len > right_len { 1 } else { 0 }
}

pure rtrim_length(data: Bytes) -> Int {
  var length = data.len()
  loop {
    if length == 0 { break }
    if (data.byte_at(length - 1) ?? -1) == 32 {
      length -= 1
    } else {
      break
    }
  }
  length
}
