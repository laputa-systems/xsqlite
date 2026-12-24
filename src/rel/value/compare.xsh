##! SQLite 3.54.1 storage-class comparison, exact integer/real comparison, built-in collations and three-valued logic.

use src.contracts.value
use src.rel.value.number
use src.rel.value.affinity

## The six SQL comparison operators over two values.
export enum Comparison { Less, LessEqual, Greater, GreaterEqual, Equal, NotEqual }

pure ascii_lower(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { byte + 32 } else { byte }
}

pure normalize_null(v: value.Value) -> value.Value {
  match v {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { v }
    else => v
  }
}

pure binary_bytes(left: Bytes, right: Bytes) -> Int {
  let n = left.len()
  let m = right.len()
  let limit = if n < m { n } else { m }
  var i = 0
  while i < limit {
    let a = left.byte_at(i) ?? 0
    let b = right.byte_at(i) ?? 0
    if a < b { return -1 }
    if a > b { return 1 }
    i += 1
  }
  if n < m { return -1 }
  if n > m { return 1 }
  0
}

pure nocase_bytes(left: Bytes, right: Bytes) -> Int {
  let n = left.len()
  let m = right.len()
  let limit = if n < m { n } else { m }
  var i = 0
  var result = 0
  while i < limit {
    let a = left.byte_at(i) ?? 0
    let b = right.byte_at(i) ?? 0
    if a == 0 {
      result = 0 - ascii_lower(b)
      break
    }
    let la = ascii_lower(a)
    let lb = ascii_lower(b)
    if la != lb {
      result = la - lb
      break
    }
    i += 1
  }
  if result != 0 { return result }
  n - m
}

pure trim_right_spaces(data: Bytes) -> Bytes {
  var end = data.len()
  while end > 0 and (data.byte_at(end - 1) ?? 0) == 32 { end -= 1 }
  data[..end]
}

## Compares two byte strings under a built-in collation, returning negative, zero or positive.
export pure collate(collation: value.Collation, left: Bytes, right: Bytes) -> Int {
  match collation {
    value.Binary => binary_bytes(left, right)
    value.NoCase => nocase_bytes(left, right)
    value.RTrim => binary_bytes(trim_right_spaces(left), trim_right_spaces(right))
  }
}

pure integer_real_compare(integer: Int, real_value: Float) -> Int {
  if number.real_is_nan(real_value) { return 1 }
  if real_value < -9223372036854775808.0 { return 1 }
  if real_value >= 9223372036854775808.0 { return -1 }
  let truncated = number.real_to_integer(real_value)
  if integer < truncated { return -1 }
  if integer > truncated { return 1 }
  let as_real = integer.float()
  if as_real < real_value { return -1 }
  if as_real > real_value { return 1 }
  0
}

## Compares two values by SQLite's storage classes: NULL, numbers, text, then blob. Numbers compare numerically exact across integer and real; text uses the given collation; blobs use raw byte order.
export pure compare_values(left: value.Value, right: value.Value, collation: value.Collation) -> Int {
  let l = normalize_null(left)
  let r = normalize_null(right)
  match l {
    value.SqlNull => match r {
      value.SqlNull => 0
      else => -1
    }
    value.SqlInt(li) => match r {
      value.SqlNull => 1
      value.SqlInt(ri) => if li < ri { -1 } else if li > ri { 1 } else { 0 }
      value.SqlReal(rr) => integer_real_compare(li, rr)
      else => -1
    }
    value.SqlReal(lr) => match r {
      value.SqlNull => 1
      value.SqlInt(ri) => 0 - integer_real_compare(ri, lr)
      value.SqlReal(rr) => if lr < rr { -1 } else if lr > rr { 1 } else { 0 }
      else => -1
    }
    value.SqlText(ld) => match r {
      value.SqlNull => 1
      value.SqlInt(_) => 1
      value.SqlReal(_) => 1
      value.SqlText(rd) => collate(collation, ld, rd)
      value.SqlBlob(_) => -1
    }
    value.SqlBlob(ld) => match r {
      value.SqlNull => 1
      value.SqlInt(_) => 1
      value.SqlReal(_) => 1
      value.SqlText(_) => 1
      value.SqlBlob(rd) => binary_bytes(ld, rd)
    }
  }
}

## Compares two values after applying a comparison affinity to both operands.
export pure compare_with_affinity(affinity_kind: value.Affinity, left: value.Value, right: value.Value, collation: value.Collation) -> Int {
  let operands = affinity.comparison_pair(affinity_kind, left, right)
  compare_values(operands.left, operands.right, collation)
}

## Evaluates a comparison operator with three-valued logic: either NULL operand yields IsUnknown.
export pure compare_truth(operator: Comparison, left: value.Value, right: value.Value, collation: value.Collation) -> value.Truth {
  let l = normalize_null(left)
  let r = normalize_null(right)
  match l {
    value.SqlNull => return value.IsUnknown
    else => match r {
      value.SqlNull => return value.IsUnknown
      else => ()
    }
  }
  compare_truth_ordered(operator, compare_values(l, r, collation))
}

## Evaluates a comparison operator after applying a comparison affinity; NULL still yields IsUnknown.
export pure compare_truth_with_affinity(affinity_kind: value.Affinity, operator: Comparison, left: value.Value, right: value.Value, collation: value.Collation) -> value.Truth {
  let operands = affinity.comparison_pair(affinity_kind, left, right)
  compare_truth(operator, operands.left, operands.right, collation)
}

pure compare_truth_ordered(operator: Comparison, order: Int) -> value.Truth {
  let holds = match operator {
    Less => order < 0
    LessEqual => order <= 0
    Greater => order > 0
    GreaterEqual => order >= 0
    Equal => order == 0
    NotEqual => order != 0
  }
  if holds { value.IsTrue } else { value.IsFalse }
}

## Evaluates IS: true when both operands are NULL or compare equal; always true or false, never unknown.
export pure is_equal(left: value.Value, right: value.Value, collation: value.Collation) -> Bool {
  compare_values(left, right, collation) == 0
}

## Evaluates IS after applying a comparison affinity to both operands, matching SQLite's IS with column affinity.
export pure is_equal_with_affinity(affinity_kind: value.Affinity, left: value.Value, right: value.Value, collation: value.Collation) -> Bool {
  compare_with_affinity(affinity_kind, left, right, collation) == 0
}

## Evaluates IS NOT: the negation of IS, never unknown.
export pure is_not_equal(left: value.Value, right: value.Value, collation: value.Collation) -> Bool {
  !is_equal(left, right, collation)
}
