use src.contracts.ast
use src.contracts.failure
use src.contracts.page
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value

pure column(name: Str) -> ast.Expr {
  ast.Column(ast.ColumnRef(schema: null, table: null, name:, double_quoted: false))
}

pure depth(expr: ast.Expr) -> Int {
  match expr {
    ast.Unary(_, inner) => 1 + depth(inner)
    ast.Binary(_, left, right) => {
      let a = depth(left)
      let b = depth(right)
      if a > b { a + 1 } else { b + 1 }
    }
    else => 1
  }
}

test nested_expressions_keep_their_shape { |_|
  let leaf = ast.Literal(value.SqlInt(1))
  let sum = ast.Binary(ast.Add, column("a"), ast.Unary(ast.Negate, leaf))
  assert depth(sum) == 3, "a binary over a unary over a literal is three deep"
}

test snapshots_keep_earlier_pages { |_|
  let format = page.PageFormat(page_size: 4096, usable_size: 4096)
  let base = page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 0)
  var current = page.Snapshot(path: null, base:, format:, page_count: 1, overlay: {}, frames: {}, wal_path: null)
  current.overlay["1"] = bytes.from_text("before")
  let savepoint = current
  current.overlay["1"] = bytes.from_text("after")
  current.page_count = 2
  assert savepoint.overlay["1"] == bytes.from_text("before"), "a savepoint sees its own page image"
  assert savepoint.page_count == 1, "a savepoint keeps its page count"
  assert current.overlay["1"] == bytes.from_text("after"), "the later snapshot sees the change"
}

test failures_map_to_sqlite_codes { |_|
  let unique = failure.result_code(failure.DbError.Constraint(kind: failure.UniqueConstraint, message: "UNIQUE constraint failed: t.a"))
  assert unique.primary == 19 and unique.extended == 2067, "unique violations use SQLITE_CONSTRAINT_UNIQUE"
  let stale = failure.result_code(failure.DbError.BusySnapshot(message: "stale snapshot"))
  assert stale.primary == 5 and stale.extended == 517, "a stale WAL snapshot is SQLITE_BUSY_SNAPSHOT"
  let refused = failure.result_code(failure.DbError.Unsupported(feature: "attach", message: "ATTACH is not supported"))
  assert refused.primary == 1, "an unsupported feature is a plain error"
}
