##! Microbenchmark for the 1000-row slt:index ORDER BY, rowsort, IN and indexed
##! probe shapes. Builds tab0 and a four-index tab1 like the commute/orderby corpus
##! and times each representative query in microseconds.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser as sql_parser

type ExecResult = {connection: conn.Connection, rows: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000000)
}

proc parse_one(sql_text: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = sql_parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Sql(message: "empty statement")) }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc exec_sql(connection: conn.Connection, sql_text: Str) -> Result[ExecResult, failure.DbError] {
  let parsed = parse_one(sql_text)?
  let called = engine.execute(connection, parsed, [])?
  var count = 0
  let attempt = try {
    for _row in called.cursor.rows { count += 1 }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(ExecResult(connection: called.connection, rows: count)),
    Err(error) => Err(failure.DbError.Misuse(message: f"{error.message}")),
  }
}

proc build_setup(rows: Int) -> List[Str] {
  var out: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
  var batch: List[Str] = []
  var seed = 12345
  var index = 0
  while index < rows {
    seed = (seed * 1103515245 + 12345) % 2147483648
    let col0 = seed % 10000
    let col3 = (seed / 7) % 10000
    seed = (seed * 1103515245 + 12345) % 2147483648
    let col1 = f"{seed % 10000}.{(seed / 11) % 100}"
    let col4 = f"{(seed / 13) % 10000}.{(seed / 17) % 100}"
    let col2 = f"t{index % 131}"
    let col5 = f"s{index % 37}"
    batch += [f"({index},{col0},{col1},'{col2}',{col3},{col4},'{col5}')"]
    index += 1
  }
  out += ["INSERT INTO tab0 VALUES" + batch.join(",")]
  out += [
    "CREATE TABLE tab1(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab1_0 ON tab1 (col0)",
    "CREATE INDEX idx_tab1_1 ON tab1 (col1)",
    "CREATE INDEX idx_tab1_3 ON tab1 (col3)",
    "CREATE INDEX idx_tab1_4 ON tab1 (col4)",
    "INSERT INTO tab1 SELECT * FROM tab0"
  ]
  out
}

proc queries() -> List[Str] {
  [
    "SELECT pk FROM tab0 WHERE col0 > 5727",
    "SELECT pk FROM tab1 WHERE col0 > 5727",
    "SELECT pk FROM tab1 WHERE col0 < 3000",
    "SELECT pk, col0 FROM tab0 WHERE col0 > 4508 ORDER BY 2 DESC",
    "SELECT pk, col0 FROM tab1 WHERE col0 > 4508 ORDER BY 2",
    "SELECT pk FROM tab0 WHERE col1 < 7419.48 OR col4 < 5914.38 OR ((col4 <= 8272.22)) OR ((col0 BETWEEN 9610 AND 837 OR ((((col0 IN (615,4227,6578) AND col1 IS NULL))))) OR col3 BETWEEN 3220 AND 8440) OR ((col4 = 8802.85 OR col4 IN (8693.40,3244.26) AND col0 >= 4248)) AND col1 < 6939.48 OR (col3 > 1080)",
    "SELECT ALL + 74 FROM tab0 WHERE NOT NULL IS NOT NULL",
    "SELECT * FROM tab0 WHERE NOT NULL IS NOT NULL"
  ]
}

proc main() {
  var rows = 1000
  var budget_ms = -1
  var index = 0
  while index < args.len() {
    if args[index] == "--rows" and index + 1 < args.len() {
      rows = args[index + 1].parse_int() ?? 1000
      index += 2
    } else if args[index] == "--budget-ms" and index + 1 < args.len() {
      budget_ms = args[index + 1].parse_int() ?? -1
      index += 2
    } else {
      index += 1
    }
  }
  let started = time.monotonic() ?? 0
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let setup = build_setup(rows)
  var statement_index = 0
  while statement_index < setup.len() {
    let done = exec_sql(connection, setup[statement_index])?
    connection = done.connection
    statement_index += 1
  }
  let setup_done = time.monotonic() ?? 0
  let shapes = queries()
  var query_index = 0
  while query_index < shapes.len() {
    let before = time.monotonic() ?? 0
    let done = exec_sql(connection, shapes[query_index])?
    connection = done.connection
    let after = time.monotonic() ?? 0
    let elapsed_us = (after - before) / 1000
    print f"shape{query_index} us={elapsed_us} rows={done.rows} sql={shapes[query_index]}"
    query_index += 1
  }
  let finished = time.monotonic() ?? 0
  let total_ms = (finished - started) / 1000000
  let setup_ms = (setup_done - started) / 1000000
  var status = "PASS"
  if budget_ms >= 0 and total_ms > budget_ms { status = "FAIL" }
  print f"bench_shapes rows={rows} total_ms={total_ms} setup_ms={setup_ms} budget_ms={budget_ms} status={status}"
  if status == "FAIL" { exit 1 }
  exit 0
}

main()
