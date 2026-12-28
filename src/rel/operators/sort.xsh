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

type Entry = {row: List[value.Value]}

type PairKey = {a: Bool, b: Int}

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

pure validate_row(row: List[value.Value], keys: List[SortKey]) -> Result[Unit, failure.DbError] {
  for key in keys {
    if key.column < 0 or key.column >= row.len() {
      return Err(failure.DbError.Mismatch(message: f"sort key column {key.column} is outside a row of {row.len()} values"))
    }
  }
  Ok(())
}

pure compare_entries(left: Entry, right: Entry, keys: List[SortKey]) -> Int {
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    let order = compare_key(left.row[key.column], right.row[key.column], key)
    if order != 0 {
      return order
    }
    index += 1
  }
  0
}

pure make_entry(row: List[value.Value], keys: List[SortKey]) -> Result[Entry, failure.DbError] {
  validate_row(row, keys)?
  Ok(Entry(row: row))
}

pure int_key_null_marker(key: SortKey) -> Bool {
  let nulls_first = match key.nulls {
    NullsFirst => true,
    NullsLast => false,
  }
  match key.direction {
    Ascending => !nulls_first,
    Descending => nulls_first,
  }
}

pure is_int_sort_key(item: value.Value) -> Bool {
  match item {
    value.SqlInt(_) => true,
    value.SqlNull => true,
    else => false,
  }
}

pure all_int_keys(entries: List[Entry], keys: List[SortKey]) -> Bool {
  for entry in entries {
    for key in keys {
      if !is_int_sort_key(entry.row[key.column]) {
        return false
      }
    }
  }
  true
}

pure fast_int_sort(entries: List[Entry], keys: List[SortKey]) -> List[Entry] {
  var ordered = entries
  var key_index = keys.len()
  while key_index > 0 {
    key_index -= 1
    let key = keys[key_index]
    let column = key.column
    let null_marker = int_key_null_marker(key)
    let nonnull_marker = !null_marker
    let descending = match key.direction {
      Ascending => false,
      Descending => true,
    }
    ordered = ordered |> sort-by(desc: descending) { |entry|
      let projected: PairKey = match entry.row[column] {
        value.SqlInt(number) => PairKey(a: nonnull_marker, b: number),
        else => PairKey(a: null_marker, b: 0),
      }
      projected
    }
  }
  ordered
}

pure order_entries(entries: List[Entry], keys: List[SortKey]) -> List[Entry] {
  if keys.len() > 0 and keys.len() <= 4 and entries.len() > 1 and all_int_keys(entries, keys) {
    return fast_int_sort(entries, keys)
  }
  merge_sort(entries, keys)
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

## Rejects a held row count at or beyond limits.sort_rows for a sort that keeps every input row.
export pure check_sort_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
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

## Orders already validated rows stably by keys without further capacity or key-column checks.
export pure sort_prepared_rows(rows: List[List[value.Value]], keys: List[SortKey]) -> List[List[value.Value]] {
  var entries: List[Entry] = []
  for row in rows {
    entries += [Entry(row: row)]
  }
  let ordered = order_entries(entries, keys)
  var out: List[List[value.Value]] = []
  for entry in ordered {
    out += [entry.row]
  }
  out
}

## Orders the rows of a stream stably by keys. Rows whose keys compare equal keep their input order.
export stream sort(rows: Stream[List[value.Value]], keys: List[SortKey], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var entries: List[Entry] = []
  for row in rows {
    let entry = make_entry(row, keys)?
    let _capacity = check_sort_capacity(entries.len(), limits)?
    entries += [entry]
  }
  let ordered = order_entries(entries, keys)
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

pure text_key(data: Bytes, collation: value.Collation) -> Str {
  match collation {
    value.Binary => "t" + f"{data.len()}:" + data.hex(),
    value.RTrim => {
      var end = data.len()
      while end > 0 and (data.byte_at(end - 1) ?? 0) == 32 { end -= 1 }
      let trimmed = data[..end]
      "t" + f"{trimmed.len()}:" + trimmed.hex()
    },
    value.NoCase => {
      var end = 0
      var has_zero = false
      let total = data.len()
      while end < total {
        let byte = data.byte_at(end) ?? 0
        if byte == 0 {
          has_zero = true
          break
        }
        end += 1
      }
      var codes: List[Int] = []
      var index = 0
      while index < end {
        var byte = data.byte_at(index) ?? 0
        if byte >= 65 and byte <= 90 { byte += 32 }
        codes += [byte]
        index += 1
      }
      let prefix = bytes.from_ints(codes) ?? b""
      if has_zero {
        "c" + f"{prefix.len()}:" + prefix.hex() + "z" + f"{total}"
      } else {
        "c" + f"{prefix.len()}:" + prefix.hex() + "f"
      }
    },
  }
}

## Encodes one value as a string whose equality matches compare_values equality under collation.
export pure value_key(item: value.Value, collation: value.Collation) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(integer) => "d" + f"{integer}",
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return "n" }
      if real_value >= -9223372036854775808.0 and real_value < 9223372036854775808.0 {
        let candidate = number.real_to_integer(real_value)
        if number.real_same_as_integer(real_value, candidate) { return "d" + f"{candidate}" }
      }
      "r" + (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex()
    },
    value.SqlText(data) => text_key(data, collation),
    value.SqlBlob(data) => "b" + f"{data.len()}:" + data.hex(),
  }
}

## Encodes a row as a string whose equality matches element-wise compare_values equality.
export pure row_key(values: List[value.Value], collations: List[value.Collation]) -> Str {
  var out = ""
  var index = 0
  while index < values.len() and index < collations.len() {
    if index > 0 { out += "|" }
    out += value_key(values[index], collations[index])
    index += 1
  }
  out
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
  var seen: Map[Bool] = {}
  var held = 0
  for row in rows {
    let _width = check_distinct_row(row, collations)?
    let key = row_key(row, collations)
    match seen.get(key) {
      Ok(_) => {},
      Err(_) => {
        let _capacity = check_distinct_capacity(held, limits)?
        seen[key] = true
        held += 1
        yield row
      },
    }
  }
}

## Passes rows through while enforcing the same sort_rows capacity failure sort would apply to the same input, without holding rows.
export stream order_capacity(rows: Stream[List[value.Value]], limit: Int, limits: transaction.Limits) -> Stream[List[value.Value]] {
  if limit < 0 {
    var held = 0
    for row in rows {
      let _capacity = check_sort_capacity(held, limits)?
      held += 1
      yield row
    }
  } else {
    var held = 0
    for row in rows {
      if held < limit {
        let _capacity = check_top_capacity(held, limit, limits)?
        held += 1
      }
      yield row
    }
  }
}
