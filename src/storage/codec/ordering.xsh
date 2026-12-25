##! SQLite index key ordering. Value and text comparison delegate to src.rel.value.compare; index comparison adds collations and descending flags.

use src.contracts.failure
use src.contracts.value
use src.rel.value.compare as value_order

## The ordering rule of one index key part.
export type KeyPart = {collation: value.Collation, descending: Bool}

## Compares two text byte strings using the selected SQLite collation, returning -1, 0 or 1.
export pure compare_text(left: Bytes, right: Bytes, collation: value.Collation) -> Int {
  sign(value_order.collate(collation, left, right))
}

## Compares two SQL values using SQLite's cross-class order and exact numeric comparison, returning -1, 0 or 1.
export pure compare_values(left: value.Value, right: value.Value, collation: value.Collation) -> Int {
  sign(value_order.compare_values(left, right, collation))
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

pure sign(order: Int) -> Int {
  if order < 0 { -1 } else if order > 0 { 1 } else { 0 }
}
