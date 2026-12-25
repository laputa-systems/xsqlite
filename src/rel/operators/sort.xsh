##! Row ordering and duplicate removal over pulled rows. sort orders rows by key columns with per-key collation, direction and NULL placement, keeping the input order of rows whose keys compare equal. sort_limit keeps only the first N rows of that order while reading every input row. distinct drops rows that compare equal to an earlier row and keeps first occurrences in input order. sort and sort_limit hold every kept row, and distinct holds every distinct row, up to limits.sort_rows; exceeding it fails with ResourceLimit. A key column outside a row or a distinct collation count that differs from the row width fails with Mismatch.

use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.rel.value.compare as value_order
use src.rel.value.number

## Direction of one ORDER BY key.
export enum Direction { Ascending, Descending }

## Where NULL values appear relative to non-NULL values in one key, independent of direction.
export enum NullsOrder { NullsFirst, NullsLast }

## One ORDER BY key: a zero-based column index in every row, its collation, its direction and its NULL placement.
export type SortKey = {column: Int, collation: value.Collation, direction: Direction, nulls: NullsOrder}

## SQLite's default NULL placement: first for ascending and last for descending.
export pure default_nulls(direction: Direction) -> NullsOrder {
  match direction {
    Ascending => NullsFirst
    Descending => NullsLast
  }
}

type Entry = {keys: List[value.Value], row: List[value.Value]}

pure is_null_value(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true
    value.SqlReal(real_value) => number.real_is_nan(real_value)
    else => false
  }
}

pure compare_key(left: value.Value, right: value.Value, key: SortKey) -> Int {
  let left_null = is_null_value(left)
  let right_null = is_null_value(right)
  if left_null or right_null {
    if left_null and right_null {
      return 0
    }
    let nulls_first = match key.nulls {
      NullsFirst => true
      NullsLast => false
    }
    if left_null {
      if nulls_first { return -1 }
      return 1
    }
    if nulls_first { return 1 }
    return -1
  }
  let order = value_order.compare_values(left, right, key.collation)
  if order == 0 {
    return 0
  }
  let signed = if order < 0 { -1 } else { 1 }
  match key.direction {
    Ascending => signed
    Descending => 0 - signed
  }
}

pure compare_entries(left: Entry, right: Entry, keys: List[SortKey]) -> Int {
  var index = 0
  while index < keys.len() {
    let order = compare_key(left.keys[index], right.keys[index], keys[index])
    if order != 0 {
      return order
    }
    index += 1
  }
  0
}

pure make_entry(row: List[value.Value], keys: List[SortKey]) -> Result[Entry, failure.DbError] {
  var key_values: List[value.Value] = []
  for key in keys {
    if key.column < 0 or key.column >= row.len() {
      return Err(failure.DbError.Mismatch(message: f"sort key column {key.column} is outside a row of {row.len()} values"))
    }
    key_values += [row[key.column]]
  }
  Ok(Entry(keys: key_values, row: row))
}

pure merge_entries(left: List[Entry], right: List[Entry], keys: List[SortKey]) -> List[Entry] {
  var merged: List[Entry] = []
  var i = 0
  var j = 0
  while i < left.len() and j < right.len() {
    if compare_entries(left[i], right[j], keys) <= 0 {
      merged += [left[i]]
      i += 1
    } else {
      merged += [right[j]]
      j += 1
    }
  }
  while i < left.len() {
    merged += [left[i]]
    i += 1
  }
  while j < right.len() {
    merged += [right[j]]
    j += 1
  }
  merged
}

pure merge_sort(entries: List[Entry], keys: List[SortKey]) -> List[Entry] {
  let count = entries.len()
  if count <= 1 {
    return entries
  }
  let middle = count / 2
  let left = merge_sort(entries[..middle], keys)
  let right = merge_sort(entries[middle..], keys)
  merge_entries(left, right, keys)
}

pure check_sort_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"sort would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

pure check_top_capacity(held: Int, limit: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let after = if held + 1 < limit { held + 1 } else { limit }
  if after > limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"top-N sort of {limit} rows would hold {after} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

## Orders the rows of a stream stably by keys. Rows whose keys compare equal keep their input order.
export stream sort(rows: Stream[List[value.Value]], keys: List[SortKey], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var entries: List[Entry] = []
  for row in rows {
    let entry = make_entry(row, keys)?
    let _capacity = check_sort_capacity(entries.len(), limits)?
    entries += [entry]
  }
  let ordered = merge_sort(entries, keys)
  for entry in ordered {
    yield entry.row
  }
}

## Keeps the first limit rows of the stable order of sort, reading every input row. A negative limit means no limit and behaves like sort.
export stream sort_limit(rows: Stream[List[value.Value]], keys: List[SortKey], limit: Int, limits: transaction.Limits) -> Stream[List[value.Value]] {
  if limit < 0 {
    yield @sort(rows, keys, limits)
  } else {
    var entries: List[Entry] = []
    for row in rows {
      let entry = make_entry(row, keys)?
      if limit > 0 {
        var low = 0
        var high = entries.len()
        while low < high {
          let middle = (low + high) / 2
          if compare_entries(entries[middle], entry, keys) <= 0 {
            low = middle + 1
          } else {
            high = middle
          }
        }
        if low < limit {
          let _capacity = check_top_capacity(entries.len(), limit, limits)?
          if entries.len() == limit {
            entries = entries[..entries.len() - 1]
          }
          entries = entries[..low] + [entry] + entries[low..]
        }
      }
    }
    for entry in entries {
      yield entry.row
    }
  }
}

pure row_equal(left: List[value.Value], right: List[value.Value], collations: List[value.Collation]) -> Bool {
  var index = 0
  while index < collations.len() {
    if value_order.compare_values(left[index], right[index], collations[index]) != 0 {
      return false
    }
    index += 1
  }
  true
}

pure check_distinct_row(row: List[value.Value], collations: List[value.Collation]) -> Result[Unit, failure.DbError] {
  if row.len() != collations.len() {
    return Err(failure.DbError.Mismatch(message: f"distinct row has {row.len()} values for {collations.len()} collations"))
  }
  Ok(())
}

pure check_distinct_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"distinct would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

## Yields each row whose values are not all equal under collations to an earlier yielded row, in first-occurrence order. NULL equals NULL and numbers compare numerically across integer and real.
export stream distinct(rows: Stream[List[value.Value]], collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var seen: List[List[value.Value]] = []
  for row in rows {
    let _width = check_distinct_row(row, collations)?
    var duplicate = false
    for previous in seen {
      if row_equal(previous, row, collations) {
        duplicate = true
        break
      }
    }
    if !duplicate {
      let _capacity = check_distinct_capacity(seen.len(), limits)?
      seen += [row]
      yield row
    }
  }
}
