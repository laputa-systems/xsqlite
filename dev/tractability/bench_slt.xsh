##! Microbenchmark for the 1000-row slt:index shapes. Builds tab0..tab4 like
##! index/commute/1000 and times each representative query shape in milliseconds.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser as sql_parser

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
type TimedExec = {connection: conn.Connection, rows: Int, parse_us: Int, compile_us: Int, rows_us: Int}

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

proc timed_sql(connection: conn.Connection, sql_text: Str) -> Result[TimedExec, failure.DbError] {
  let t0 = time.monotonic() ?? 0
  let parsed = parse_one(sql_text)?
  let t1 = time.monotonic() ?? 0
  let called = engine.execute(connection, parsed, [])?
  let t2 = time.monotonic() ?? 0
  var count = 0
  let attempt = try {
    for row in called.cursor.rows { count += 1 }
    Ok(())
  }
  match attempt {
    Ok(_) => {
      let t3 = time.monotonic() ?? 0
      Ok(TimedExec(connection: called.connection, rows: count, parse_us: (t1 - t0) / 1000, compile_us: (t2 - t1) / 1000, rows_us: (t3 - t2) / 1000))
    },
    Err(error) => Err(to_db_error(error)),
  }
}

proc build_setup(rows: Int, minimal: Bool) -> List[Str] {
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
  if minimal { return out }
  out += [
    "CREATE TABLE tab1(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab1_0 on tab1 (col0)",
    "CREATE INDEX idx_tab1_1 on tab1 (col1)",
    "CREATE INDEX idx_tab1_3 on tab1 (col3)",
    "CREATE INDEX idx_tab1_4 on tab1 (col4)",
    "INSERT INTO tab1 SELECT * FROM tab0",
    "CREATE TABLE tab2(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab2_1 ON tab2 (col1,col3,col0 DESC)",
    "CREATE INDEX idx_tab2_4 ON tab2 (col3 DESC)",
    "INSERT INTO tab2 SELECT * FROM tab0",
    "CREATE TABLE tab3(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab3_0 ON tab3 (col0 DESC)",
    "CREATE INDEX idx_tab3_2 ON tab3 (col1)",
    "INSERT INTO tab3 SELECT * FROM tab0",
    "CREATE TABLE tab4(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab4_2 ON tab4 (col3 DESC,col1 DESC)",
    "CREATE INDEX idx_tab4_4 ON tab4 (col1,col3)",
    "INSERT INTO tab4 SELECT * FROM tab0"
  ]
  out
}

proc bench_queries() -> List[Str] {
  [
    "SELECT pk FROM tab0 WHERE col0 > 5727",
    "SELECT pk FROM tab0 WHERE col3 BETWEEN 7745 AND 6992 AND col4 > 1302.84",
    "SELECT pk FROM tab1 WHERE col3 BETWEEN 7745 AND 6992 AND col4 > 1302.84",
    "SELECT pk FROM tab1 WHERE col3 BETWEEN 7745 AND 6992 AND 1302.84 < col4",
    "SELECT pk FROM tab2 WHERE col3 <= 6378 OR (col0 > 313 AND col0 >= 4245) AND col1 < 7687.21",
    "SELECT pk FROM tab3 WHERE col3 <= 6378 OR (col0 > 313 AND col0 >= 4245) AND col1 < 7687.21",
    "SELECT pk FROM tab0 WHERE col3 IS NULL AND (col0 < 5054)",
    "SELECT pk FROM tab0 WHERE col4 >= 3530.80",
    "SELECT pk FROM tab0 WHERE col0 IN (1, 2, 3, 4, 5, 6, 7, 8)",
    "SELECT pk FROM tab0 WHERE col3 IN (SELECT col3 FROM tab1 WHERE col0 < 500)",
    "SELECT pk FROM tab0 WHERE col0 >= 100 AND col0 <= 200",
    "SELECT pk FROM tab4 WHERE col1 > 5000 AND col3 < 9000",
    "SELECT pk FROM tab3 WHERE col0 BETWEEN 100 AND 200",
    "SELECT pk FROM tab0 WHERE col0 = 1234",
    "SELECT pk FROM tab1 WHERE col0 = 1234",
    "SELECT pk FROM tab0 WHERE col1 < 5000.5",
    "SELECT pk FROM tab2 WHERE col1 > 5000 AND col3 < 9000",
    "SELECT pk FROM tab0 WHERE col2 = 't50'",
    "SELECT pk FROM tab0 ORDER BY pk DESC LIMIT 20",
    "SELECT pk FROM tab0 WHERE col4 > 1000 OR col0 < 3000 ORDER BY pk",
    "SELECT pk FROM tab0 WHERE (col3 > 2496)",
    "SELECT pk FROM tab1 WHERE (col3 > 2496)",
    "SELECT pk FROM tab1 WHERE (2496 < col3)",
    "SELECT pk FROM tab4 WHERE (col3 > 2496)",
    "SELECT pk FROM tab0 WHERE col0 >= 2726 AND ((col3 IN (690,9017,4592,4569,4408,951) OR col0 IN (6247) AND col3 < 8213)) AND col4 > 4627.13 OR (((col3 < 638) AND col0 > 7878 AND ((col4 = 2928.4) AND (col3 > 6683)) OR col4 >= 5401.40 AND col0 >= 6105 OR (col0 <= 7031) OR ((col0 < 1582)) OR ((((col4 BETWEEN 2867.61 AND 4594.55)))) OR (col3 IN (4776,4243,6182,3796)) OR (col0 >= 5199)) AND col0 > 5373 AND col3 < 6226)",
    "SELECT pk FROM tab1 WHERE col0 >= 2726 AND ((col3 IN (690,9017,4592,4569,4408,951) OR col0 IN (6247) AND col3 < 8213)) AND col4 > 4627.13 OR (((col3 < 638) AND col0 > 7878 AND ((col4 = 2928.4) AND (col3 > 6683)) OR col4 >= 5401.40 AND col0 >= 6105 OR (col0 <= 7031) OR ((col0 < 1582)) OR ((((col4 BETWEEN 2867.61 AND 4594.55)))) OR (col3 IN (4776,4243,6182,3796)) OR (col0 >= 5199)) AND col0 > 5373 AND col3 < 6226)",
    "SELECT pk FROM tab4 WHERE col1 > 5000 AND col3 < 9000",
    "SELECT pk FROM tab2 WHERE col1 > 5000 AND col3 < 9000",
    "SELECT pk FROM tab3 WHERE col0 BETWEEN 100 AND 200",
    "SELECT pk FROM tab2 WHERE col3 BETWEEN 7745 AND 6992 AND col4 > 1302.84",
    "SELECT pk FROM tab0 WHERE (col3 <= 3961 AND (col0 BETWEEN 8922 AND 3608) OR col0 IS NULL) AND (col0 < 73) OR col1 < 813.97 AND col3 <= 1216 OR col3 = 3536 OR col0 BETWEEN 4665 AND 1139"
  ]
}

proc main() {
  var rows = 1000
  var only = -1
  var repeat = 1
  var minimal = false
  var budget_ms = -1
  var index = 0
  while index < args.len() {
    if args[index] == "--rows" and index + 1 < args.len() {
      rows = args[index + 1].parse_int() ?? 1000
      index += 2
    } else if args[index] == "--only" and index + 1 < args.len() {
      only = args[index + 1].parse_int() ?? -1
      index += 2
    } else if args[index] == "--repeat" and index + 1 < args.len() {
      repeat = args[index + 1].parse_int() ?? 1
      index += 2
    } else if args[index] == "--budget-ms" and index + 1 < args.len() {
      budget_ms = args[index + 1].parse_int() ?? -1
      index += 2
    } else if args[index] == "--minimal" {
      minimal = true
      index += 1
    } else {
      index += 1
    }
  }
  let connection_started = time.monotonic() ?? 0
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let setup = build_setup(rows, minimal)
  var statement_index = 0
  while statement_index < setup.len() {
    let started = time.monotonic() ?? 0
    let done = exec_sql(connection, setup[statement_index])?
    connection = done.connection
    let elapsed_us = ((time.monotonic() ?? 0) - started) / 1000
    if elapsed_us > 50000 or args.len() > 0 {
      print f"setup{statement_index} us={elapsed_us} sql={setup[statement_index][..60]}"
    }
    statement_index += 1
  }
  let setup_ms = ((time.monotonic() ?? 0) - connection_started) / 1000000
  print f"setup records={setup.len()} rows={rows} ms={setup_ms}"
  let queries = bench_queries()
  var qi = 0
  while qi < queries.len() {
    if only < 0 or only == qi {
      var rep = 0
      while rep < repeat {
        let done = timed_sql(connection, queries[qi])?
        connection = done.connection
        let total_us = done.parse_us + done.compile_us + done.rows_us
        print f"q{qi} total_us={total_us} parse_us={done.parse_us} compile_us={done.compile_us} rows_us={done.rows_us} rows={done.rows} sql={queries[qi]}"
        rep += 1
      }
    }
    qi += 1
  }
  let total_ms = ((time.monotonic() ?? 0) - connection_started) / 1000000
  var status = "PASS"
  if budget_ms >= 0 and total_ms > budget_ms { status = "FAIL" }
  print f"bench rows={rows} total_ms={total_ms} setup_ms={setup_ms} budget_ms={budget_ms} status={status}"
  if status == "FAIL" { exit 1 }
  exit 0
}

main()
