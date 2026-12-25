##! Compound operators over two row streams of equal width, with collations taken from the left side. UNION ALL streams the left rows then the right rows without holding them. UNION, INTERSECT and EXCEPT hold the rows of both sides, up to limits.sort_rows in total, and yield distinct rows in ascending row order under the collations; equal rows keep the first row of a side, and UNION keeps the right row when both sides hold an equal row while INTERSECT and EXCEPT keep the left row. A row whose width differs from the collation count fails with Mismatch; exceeding limits.sort_rows fails with ResourceLimit.

use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.rel.value.compare

enum MergeKind { UnionDistinct, Intersect, Except }

pure check_row(row: List[value.Value], collations: List[value.Collation]) -> Result[Unit, failure.DbError] {
  if row.len() != collations.len() {
    return Err(failure.DbError.Mismatch(message: f"compound row has {row.len()} values for {collations.len()} collations"))
  }
  Ok(())
}

pure check_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"compound would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

pure compare_row(left: List[value.Value], right: List[value.Value], collations: List[value.Collation]) -> Int {
  var column = 0
  while column < collations.len() {
    let order = compare.compare_values(left[column], right[column], collations[column])
    if order < 0 { return -1 }
    if order > 0 { return 1 }
    column += 1
  }
  0
}

pure merge_sorted(left: List[List[value.Value]], right: List[List[value.Value]], collations: List[value.Collation]) -> List[List[value.Value]] {
  var merged: List[List[value.Value]] = []
  var i = 0
  var j = 0
  while i < left.len() and j < right.len() {
    if compare_row(left[i], right[j], collations) <= 0 {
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

pure merge_sort_rows(rows: List[List[value.Value]], collations: List[value.Collation]) -> List[List[value.Value]] {
  let count = rows.len()
  if count <= 1 {
    return rows
  }
  let middle = count / 2
  let left = merge_sort_rows(rows[..middle], collations)
  let right = merge_sort_rows(rows[middle..], collations)
  merge_sorted(left, right, collations)
}

## Yields every row of the left stream followed by every row of the right stream without holding rows.
export stream union_all(left: Stream[List[value.Value]], right: Stream[List[value.Value]], collations: List[value.Collation]) -> Stream[List[value.Value]] {
  for row in left {
    let _width = check_row(row, collations)?
    yield row
  }
  for row in right {
    let _width = check_row(row, collations)?
    yield row
  }
}

stream merge_rows(kind: MergeKind, left: Stream[List[value.Value]], right: Stream[List[value.Value]], collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var left_rows: List[List[value.Value]] = []
  for row in left {
    let _width = check_row(row, collations)?
    let _capacity = check_capacity(left_rows.len(), limits)?
    left_rows += [row]
  }
  var right_rows: List[List[value.Value]] = []
  for row in right {
    let _width = check_row(row, collations)?
    let _capacity = check_capacity(left_rows.len() + right_rows.len(), limits)?
    right_rows += [row]
  }
  let sorted_left = merge_sort_rows(left_rows, collations)
  let sorted_right = merge_sort_rows(right_rows, collations)
  var predecessor: List[value.Value] = []
  var have_predecessor = false
  var i = 0
  var j = 0
  match kind {
    UnionDistinct => {
      while i < sorted_left.len() and j < sorted_right.len() {
        let order = compare_row(sorted_left[i], sorted_right[j], collations)
        if order < 0 {
          let row = sorted_left[i]
          if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
            predecessor = row
            have_predecessor = true
            yield row
          }
          i += 1
        } else if order > 0 {
          let row = sorted_right[j]
          if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
            predecessor = row
            have_predecessor = true
            yield row
          }
          j += 1
        } else {
          i += 1
        }
      }
      while i < sorted_left.len() {
        let row = sorted_left[i]
        if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
          predecessor = row
          have_predecessor = true
          yield row
        }
        i += 1
      }
      while j < sorted_right.len() {
        let row = sorted_right[j]
        if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
          predecessor = row
          have_predecessor = true
          yield row
        }
        j += 1
      }
    }
    Intersect => {
      while i < sorted_left.len() and j < sorted_right.len() {
        let order = compare_row(sorted_left[i], sorted_right[j], collations)
        if order < 0 {
          i += 1
        } else if order > 0 {
          j += 1
        } else {
          let row = sorted_left[i]
          if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
            predecessor = row
            have_predecessor = true
            yield row
          }
          i += 1
        }
      }
    }
    Except => {
      while i < sorted_left.len() and j < sorted_right.len() {
        let order = compare_row(sorted_left[i], sorted_right[j], collations)
        if order < 0 {
          let row = sorted_left[i]
          if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
            predecessor = row
            have_predecessor = true
            yield row
          }
          i += 1
        } else if order > 0 {
          j += 1
        } else {
          i += 1
        }
      }
      while i < sorted_left.len() {
        let row = sorted_left[i]
        if !have_predecessor or compare_row(predecessor, row, collations) != 0 {
          predecessor = row
          have_predecessor = true
          yield row
        }
        i += 1
      }
    }
  }
}

## Yields each distinct row of either stream once, in ascending row order under collations, with equal rows represented by the right row when both sides hold one.
export stream union(left: Stream[List[value.Value]], right: Stream[List[value.Value]], collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  yield @merge_rows(UnionDistinct, left, right, collations, limits)
}

## Yields each distinct row present in both streams once, in ascending row order under collations, represented by the left row.
export stream intersect(left: Stream[List[value.Value]], right: Stream[List[value.Value]], collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  yield @merge_rows(Intersect, left, right, collations, limits)
}

## Yields each distinct row of the left stream that has no equal row in the right stream, in ascending row order under collations.
export stream except(left: Stream[List[value.Value]], right: Stream[List[value.Value]], collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  yield @merge_rows(Except, left, right, collations, limits)
}
