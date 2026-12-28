##! Microbenchmark for the delete/10000 corpus shape: builds tab0..tab4 with the
##! corpus schema and indexes, runs DELETE ... WHERE col3 <= cut and the NOT-inverse
##! and empty-result SELECT queries, and prints milliseconds per statement.
##! Options: --rows N (default 1000), --single-inserts (insert tab0 one row per
##! statement like the corpus instead of chunked), --repeat N (default 1).

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser as sql_parser

const COL3_CUT = 78747

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000000)
}

pure to_db_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

proc parse_one(sql_text: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = sql_parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty statement"))
  }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

type ExecResult = {connection: conn.Connection, rows: Int}

proc exec_sql(connection: conn.Connection, sql_text: Str) -> Result[ExecResult, failure.DbError] {
  let parsed = parse_one(sql_text)?
  let called = engine.execute(connection, parsed, [])?
  var count = 0
  let attempt = try {
    for row in called.cursor.rows { count += 1 }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(ExecResult(connection: called.connection, rows: count)),
    Err(error) => Err(to_db_error(error)),
  }
}

proc timed_sql(connection: conn.Connection, sql_text: Str) -> Result[ExecResult, failure.DbError] {
  let started = time.monotonic() ?? 0
  let done = exec_sql(connection, sql_text)?
  let elapsed_us = ((time.monotonic() ?? 0) - started) / 1000
  print f"stmt us={elapsed_us} rows={done.rows} sql={sql_text}"
  Ok(done)
}

pure next_seed(seed_in: Int) -> Int {
  var seed = (seed_in * 1103515245 + 12345) % 2147483648
  if seed < 0 { seed += 2147483648 }
  seed
}

pure row_literal(index: Int, seed: Int) -> Str {
  let col0 = seed % 100000
  let col3 = (seed / 7) % 100000
  let col4 = (seed / 13) % 100000
  let col1 = f"{seed % 100000}.{(seed / 11) % 100}"
  let col4_text = f"{col4}.{(seed / 17) % 100}"
  let col2 = f"t{index % 131}dv{seed % 97}"
  let col5 = f"s{index % 37}zz"
  f"({index},{col0},{col1},'{col2}',{col3},{col4_text},'{col5}')"
}

proc build_tab0(rows: Int, single_inserts: Bool) -> List[Str] {
  var out: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
  var seed = 987654321
  if single_inserts {
    var index = 0
    while index < rows {
      out += [f"INSERT INTO tab0 VALUES" + row_literal(index, seed)]
      seed = next_seed(seed)
      index += 1
    }
    return out
  }
  let chunk = 500
  var start = 0
  while start < rows {
    var end = start + chunk
    if end > rows { end = rows }
    var parts: List[Str] = []
    var index = start
    while index < end {
      if index > start { parts += [","] }
      parts += [row_literal(index, seed)]
      seed = next_seed(seed)
      index += 1
    }
    out += ["INSERT INTO tab0 VALUES" + parts.join("")]
    start = end
  }
  out
}

proc build_indexed_tables() -> List[Str] {
  [
    "CREATE TABLE tab1(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab1_0 on tab1 (col0)",
    "CREATE INDEX idx_tab1_1 on tab1 (col1)",
    "CREATE INDEX idx_tab1_3 on tab1 (col3)",
    "CREATE INDEX idx_tab1_4 on tab1 (col4)",
    "INSERT INTO tab1 SELECT * FROM tab0",
    "CREATE TABLE tab2(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab2_2 ON tab2 (col1,col4 DESC)",
    "CREATE UNIQUE INDEX idx_tab2_3 ON tab2 (col4)",
    "INSERT INTO tab2 SELECT * FROM tab0",
    "CREATE TABLE tab3(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab3_0 on tab3 (col3 DESC)",
    "CREATE INDEX idx_tab3_3 on tab3 (col1 DESC)",
    "INSERT INTO tab3 SELECT * FROM tab0",
    "CREATE TABLE tab4(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE UNIQUE INDEX idx_tab4_0 ON tab4 (col4 DESC)",
    "CREATE INDEX idx_tab4_5 ON tab4 (col0)",
    "INSERT INTO tab4 SELECT * FROM tab0"
  ]
}

proc delete_queries() -> List[Str] {
  var out: List[Str] = []
  for name in ["tab0", "tab1", "tab2", "tab3", "tab4"] {
    out += [f"DELETE FROM {name} WHERE col3 <= {COL3_CUT}"]
    out += [f"SELECT pk FROM {name} WHERE col3 <= {COL3_CUT}"]
    out += [f"SELECT pk FROM {name} WHERE NOT (col3 <= {COL3_CUT})"]
  }
  out
}

proc main() {
  var rows = 1000
  var single_inserts = false
  var repeat = 1
  var budget_ms = -1
  var index = 0
  while index < args.len() {
    if args[index] == "--rows" and index + 1 < args.len() {
      rows = args[index + 1].parse_int() ?? 1000
      index += 2
    } else if args[index] == "--repeat" and index + 1 < args.len() {
      repeat = args[index + 1].parse_int() ?? 1
      index += 2
    } else if args[index] == "--budget-ms" and index + 1 < args.len() {
      budget_ms = args[index + 1].parse_int() ?? -1
      index += 2
    } else if args[index] == "--single-inserts" {
      single_inserts = true
      index += 1
    } else {
      index += 1
    }
  }
  var rep = 0
  while rep < repeat {
    let started = time.monotonic() ?? 0
    var connection = engine.open_memory(conn.OpenCreate, limits())?
    var setup = build_tab0(rows, single_inserts)
    setup += build_indexed_tables()
    var statement_index = 0
    while statement_index < setup.len() {
      let done = exec_sql(connection, setup[statement_index])?
      connection = done.connection
      statement_index += 1
    }
    let setup_us = ((time.monotonic() ?? 0) - started) / 1000
    print f"setup rows={rows} single_inserts={single_inserts} statements={setup.len()} us={setup_us}"
    let queries = delete_queries()
    var qi = 0
    while qi < queries.len() {
      let done = timed_sql(connection, queries[qi])?
      connection = done.connection
      qi += 1
    }
    let total_us = ((time.monotonic() ?? 0) - started) / 1000
    var status = "PASS"
    if budget_ms >= 0 and total_us > budget_ms * 1000 { status = "FAIL" }
    print f"total rows={rows} repeat={rep} us={total_us} budget_ms={budget_ms} status={status}"
    if status == "FAIL" { exit 1 }
    rep += 1
  }
  exit 0
}

main()
