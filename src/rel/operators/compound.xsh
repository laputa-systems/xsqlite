##! Compound operators over two row streams of equal width: UNION ALL streams the left rows followed by the right rows, and the other operators compare rows under the left collations. A row whose width differs from the collation count fails with Mismatch.

use src.contracts.failure
use src.contracts.transaction
use src.contracts.value

pure check_row(row: List[value.Value], collations: List[value.Collation]) -> Result[Unit, failure.DbError] {
  if row.len() != collations.len() {
    return Err(failure.DbError.Mismatch(message: f"compound row has {row.len()} values for {collations.len()} collations"))
  }
  Ok(())
}

## Yields every row of the left stream followed by every row of the right stream without holding rows. Rows must match the collation count in width.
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
