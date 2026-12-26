##! Reference comparison of the statement engine against SQLite 3.54.1 over in-memory connections: DDL, INSERT, SELECT, bindings, autocommit, explicit transactions, nested and implicit savepoints, statement atomicity, changes counters, error codes and messages, a seeded random statement sequence, unsupported-statement refusals and a negative control.

use bytes
use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int, refusals: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, columns: List[Str], rows: List[List[Str]], changes: Int, last_rowid: Int, total_changes: Int}
type NativeStep = {result: StepResult, connection: conn.Connection}
type SqlCase = {sql: Str, params: List[value.Value]}
type RefusalCase = {sql: Str, feature: Str}
type PairOutcome = {stats: Stats, connection: conn.Connection}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 1000, sort_rows: 200)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, refusals: 0, negative_checks: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.mismatches += 1
    if stats.reported < 24 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc note_case(stats_in: Stats) -> Stats {
  var stats = stats_in
  stats.cases += 1
  stats
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, expected == actual, expected, actual)
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

proc cell_key(cell) -> Str {
  let dynamic: Any = cell
  if dynamic == null {
    "n"
  } else if dynamic is Int {
    "i" + f"{dynamic}"
  } else if dynamic is Float {
    "r" + real_bits(dynamic).hex()
  } else if dynamic is Str {
    "t" + bytes.from_text(dynamic).hex()
  } else if dynamic is Bytes {
    "b" + dynamic.hex()
  } else {
    "?"
  }
}

pure value_key(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(number) => "i" + f"{number}",
    value.SqlReal(number) => "r" + real_bits(number).hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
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
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

pure error_text(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {feature, ..} => "unsupported: " + feature,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.TooBig {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.Busy {message} => message,
    failure.DbError.BusyRecovery {message} => message,
    failure.DbError.BusySnapshot {message} => message,
    failure.DbError.Locked {message} => message,
    failure.DbError.ReadOnly {message} => message,
    failure.DbError.Interrupted {message} => message,
    failure.DbError.SchemaChanged {message} => message,
    failure.DbError.CantOpen {message} => message,
    failure.DbError.NotADatabase {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Io {message, ..} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
  }
}

pure oracle_error_code(message_in: Str) -> Int {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return 0 }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return 0 }
  rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
}

proc oracle_error_message(message_in: Str) -> Str {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return message_in }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return rest }
  var tail = rest.byte_slice(offset: (colon ?? 0) + 1)
  if tail.starts_with(" ") { tail = tail.byte_slice(offset: 1) }
  let sep = tail.find(": ")
  if sep != null {
    tail = tail.byte_slice(offset: (sep ?? 0) + 2)
  }
  tail
}

pure bind_value(item: value.Value) -> Bind {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => integer,
    value.SqlReal(real_value) => real_value,
    value.SqlText(data) => data.utf8() ?? "",
    value.SqlBlob(data) => data,
  }
}

proc oracle_fields(odb) -> Result[List[Int]] {
  let answer = odb.query("SELECT changes(), last_insert_rowid(), total_changes()")?
  var out: List[Int] = []
  for cell in answer.rows[0] {
    let dynamic: Any = cell
    if dynamic is Int {
      out += [dynamic]
    } else {
      out += [0]
    }
  }
  Ok(out)
}

proc keys_from_sqlite_rows(rows) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [cell_key(cell)]
    }
    out += [cells]
  }
  out
}

proc oracle_step(odb, parsed: ast.Parsed, sql_text: Str, parameters: List[value.Value]) -> Result[StepResult] {
  var binds: List[Bind] = []
  for item in parameters {
    binds += [bind_value(item)]
  }
  var has_rows = false
  match parsed.statement {
    ast.Query(_) => { has_rows = true },
    ast.InsertRows(insert) => { if insert.returning.len() > 0 { has_rows = true } },
    else => {}
  }
  if has_rows {
    match odb.query(sql_text, binds) {
      Ok(answer) => {
        let fields = oracle_fields(odb)?
        let rows = keys_from_sqlite_rows(answer.rows)
        Ok(StepResult(ok: true, code: 0, message: "", columns: answer.columns, rows: rows, changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
      },
      Err(error) => {
        let fields = oracle_fields(odb)?
        Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
      }
    }
  } else {
    match odb.execute(sql_text, binds) {
      Ok(_) => {
        let fields = oracle_fields(odb)?
        Ok(StepResult(ok: true, code: 0, message: "", columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
      },
      Err(error) => {
        let fields = oracle_fields(odb)?
        Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
      }
    }
  }
}

pure failure_result(error: failure.DbError) -> StepResult {
  StepResult(ok: false, code: failure.result_code(error).extended, message: error_text(error), columns: [], rows: [], changes: 0, last_rowid: 0, total_changes: 0)
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[NativeStep] {
  match engine.step(connection, parsed, parameters) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => {
        let base = failure_result(cause)
        let result = StepResult(ok: false, code: base.code, message: base.message, columns: [], rows: [], changes: next.changes, last_rowid: next.last_rowid, total_changes: next.total_changes)
        Ok(NativeStep(result: result, connection: next))
      }
    },
    Ok(execution) => {
      var rows: List[List[Str]] = []
      let attempt = try {
        for row in execution.cursor.rows {
          var cells: List[Str] = []
          for item in row {
            cells += [value_key(item)]
          }
          rows += [cells]
        }
        Ok(())
      }
      match attempt {
        Ok(_) => {
          let updated = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", columns: execution.cursor.columns, rows: rows, changes: updated.changes, last_rowid: updated.last_rowid, total_changes: updated.total_changes)
          Ok(NativeStep(result: result, connection: updated))
        },
        Err(error) => {
          let mapped = to_db_error(error)
          Ok(NativeStep(result: failure_result(mapped), connection: connection))
        }
      }
    }
  }
}

proc rows_match_keys(expected: List[List[Str]], actual: List[List[Str]]) -> Bool {
  if expected.len() != actual.len() { return false }
  var i = 0
  while i < expected.len() {
    if expected[i].len() != actual[i].len() { return false }
    var j = 0
    while j < expected[i].len() {
      if expected[i][j] != actual[i][j] { return false }
      j += 1
    }
    i += 1
  }
  true
}

proc compare_row_keys(stats_in: Stats, label: Str, expected: List[List[Str]], actual: List[List[Str]]) -> Stats {
  var stats = stats_in
  stats = check_int(stats, label + " row count", expected.len(), actual.len())
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  var i = 0
  while i < n {
    let left = expected[i]
    let right = actual[i]
    stats = check_int(stats, label + f" row {i} width", left.len(), right.len())
    let width = if left.len() < right.len() { left.len() } else { right.len() }
    var j = 0
    while j < width {
      stats = check_text(stats, label + f" cell {i},{j}", left[j], right[j])
      j += 1
    }
    i += 1
  }
  stats
}

proc compare_step(stats_in: Stats, label: Str, odb, connection: conn.Connection, item: SqlCase) -> Result[PairOutcome] {
  var stats = note_case(stats_in)
  let maybe = parser.parse_next(item.sql, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty test statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let oracle = oracle_step(odb, parsed, item.sql, item.params)?
  let native = native_step(connection, parsed, item.params)?
  let left = oracle
  let right = native.result
  stats = note_bool(stats, label + " outcome " + item.sql, left.ok == right.ok, f"ok={left.ok}", f"ok={right.ok}")
  if left.ok and right.ok {
    stats = check_int(stats, label + " column count " + item.sql, left.columns.len(), right.columns.len())
    let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    var j = 0
    while j < nc {
      stats = check_text(stats, label + f" column {j} " + item.sql, left.columns[j], right.columns[j])
      j += 1
    }
    stats = compare_row_keys(stats, label + " rows " + item.sql, left.rows, right.rows)
    stats = check_int(stats, label + " changes " + item.sql, left.changes, right.changes)
    stats = check_int(stats, label + " last_rowid " + item.sql, left.last_rowid, right.last_rowid)
    stats = check_int(stats, label + " total_changes " + item.sql, left.total_changes, right.total_changes)
  } else if !left.ok and !right.ok {
    stats = check_int(stats, label + " error code " + item.sql, left.code, right.code)
    stats = check_text(stats, label + " error message " + item.sql, left.message, right.message)
    stats = check_int(stats, label + " error changes " + item.sql, left.changes, right.changes)
    stats = check_int(stats, label + " error last_rowid " + item.sql, left.last_rowid, right.last_rowid)
    stats = check_int(stats, label + " error total_changes " + item.sql, left.total_changes, right.total_changes)
  }
  Ok(PairOutcome(stats: stats, connection: native.connection))
}

proc run_sequence(stats_in: Stats, connection_in: conn.Connection, odb, prefix: Str, items: List[SqlCase]) -> Result[PairOutcome] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  for item in items {
    let outcome = compare_step(stats, f"{prefix}.{index}", odb, connection, item)?
    stats = outcome.stats
    connection = outcome.connection
    index += 1
  }
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc snapshot_pages(snapshot: cpage.Snapshot) -> Result[Bytes] {
  var parts: List[Bytes] = []
  var number = 1
  while number <= snapshot.page_count {
    parts += [source.read_page(snapshot, number)?]
    number += 1
  }
  Ok(bytes.concat(parts))
}

proc fixed_cases() -> List[SqlCase] {
  var cases: List[SqlCase] = []
  cases += [SqlCase(sql: "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT UNIQUE, n INTEGER DEFAULT 7)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX t_n ON t(n)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(1, 'alpha', 10), (2, 'beta', 20), (3, 'gamma', NULL)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t(id, v) VALUES(4, 'delta')", params: [])]
  cases += [SqlCase(sql: "SELECT id, v, n, typeof(n) FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "SELECT id, v FROM t WHERE n IS NULL ORDER BY id", params: [])]
  cases += [SqlCase(sql: "SELECT id, id * 2 AS doubled, v || '!' AS loud FROM t ORDER BY id DESC LIMIT 2", params: [])]
  cases += [SqlCase(sql: "SELECT DISTINCT v FROM t ORDER BY v COLLATE NOCASE", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t WHERE id BETWEEN 2 AND 3 ORDER BY id", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t WHERE v LIKE 'a%' OR id IN (3, 4) ORDER BY id", params: [])]
  cases += [SqlCase(sql: "SELECT id, CASE WHEN n IS NULL THEN 'none' ELSE CAST(n AS TEXT) END AS label FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "SELECT changes(), last_insert_rowid(), total_changes()", params: [])]
  cases += [SqlCase(sql: "VALUES(1, 'one'), (2, 'two')", params: [])]
  cases += [SqlCase(sql: "SELECT id, v FROM t WHERE id = ?1 ORDER BY id", params: [value.SqlInt(2)])]
  cases += [SqlCase(sql: "SELECT ?1 + ?2 AS total, typeof(?1) AS kind, ?3 AS label", params: [value.SqlInt(5), value.SqlInt(7), value.SqlText(bytes.from_text("bound"))])]
  cases += [SqlCase(sql: "SELECT missing FROM t", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM missing_table", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(1, 'dup', 0)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(9, 'alpha', 0)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t(id, v) VALUES(9, 'nine'), (9, 'again')", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t(id) VALUES(9)", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE t(x)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX t_n ON t(n)", params: [])]
  cases += [SqlCase(sql: "SELECT id, v FROM t WHERE id IN (1, 2, 3) ORDER BY id", params: [])]
  cases += [SqlCase(sql: "UPDATE t SET n = n + 1 WHERE id = 2", params: [])]
  cases += [SqlCase(sql: "SELECT id, n FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "DELETE FROM t WHERE id = 3", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "UPDATE t SET v = 'alpha' WHERE id = 2", params: [])]
  cases += [SqlCase(sql: "DELETE FROM t WHERE id = 99", params: [])]
  cases += [SqlCase(sql: "SELECT changes()", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(2, 'beta2', 0) ON CONFLICT(id) DO NOTHING", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(2, 'beta3', 0) ON CONFLICT(id) DO UPDATE SET n = excluded.n", params: [])]
  cases += [SqlCase(sql: "SELECT id, v, n FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "INSERT OR IGNORE INTO t VALUES(1, 'ignored', 0)", params: [])]
  cases += [SqlCase(sql: "SELECT changes(), total_changes()", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(5, 'epsilon', 50)", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO nope", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT s1", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(6, 'zeta', 60)", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO s1", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "RELEASE s1", params: [])]
  cases += [SqlCase(sql: "COMMIT", params: [])]
  cases += [SqlCase(sql: "SELECT id, v FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "COMMIT", params: [])]
  cases += [SqlCase(sql: "COMMIT", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT solo", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(7, 'eta', 70)", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO solo", params: [])]
  cases += [SqlCase(sql: "RELEASE solo", params: [])]
  cases += [SqlCase(sql: "COMMIT", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT solo2", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(8, 'theta', 80)", params: [])]
  cases += [SqlCase(sql: "RELEASE solo2", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT dup", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(10, 'i1', 1)", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT dup", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(11, 'i2', 2)", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO dup", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "RELEASE dup", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t ORDER BY id", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE temp_t(x INTEGER)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO temp_t VALUES(1)", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM temp_t", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT * FROM temp_t", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE keep_t(x INTEGER)", params: [])]
  cases += [SqlCase(sql: "ALTER TABLE keep_t ADD COLUMN y TEXT DEFAULT 'z'", params: [])]
  cases += [SqlCase(sql: "INSERT INTO keep_t VALUES(1, 'a')", params: [])]
  cases += [SqlCase(sql: "SELECT x, y FROM keep_t ORDER BY x", params: [])]
  cases += [SqlCase(sql: "DROP TABLE keep_t", params: [])]
  cases += [SqlCase(sql: "SELECT * FROM keep_t", params: [])]
  cases += [SqlCase(sql: "CREATE VIEW tv AS SELECT id, v FROM t WHERE id > 1", params: [])]
  cases += [SqlCase(sql: "SELECT id, v FROM tv ORDER BY id", params: [])]
  cases += [SqlCase(sql: "DROP VIEW tv", params: [])]
  cases += [SqlCase(sql: "SELECT * FROM tv", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(12, 'iota', 12)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t VALUES(12, 'dupkey', 0)", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t WHERE id >= 12 ORDER BY id", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT id FROM t WHERE id >= 12 ORDER BY id", params: [])]
  cases += [SqlCase(sql: "DROP INDEX t_n", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX t_n ON t(n)", params: [])]
  cases += [SqlCase(sql: "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex%' ORDER BY type, name", params: [])]
  cases
}

pure next_random(state_in: Int) -> Int {
  (state_in * 1103515245 + 12345).word_and(2147483647)
}

proc random_cases(count: Int, seed_in: Int) -> List[SqlCase] {
  var cases: List[SqlCase] = []
  var state = seed_in
  var step = 0
  while step < count {
    state = next_random(state)
    let kind = state % 12
    let id = 100 + step
    let n = (state % 100) - 20
    let sp_name = "s" + f"{state % 3}"
    var item = SqlCase(sql: "BEGIN", params: [])
    if kind == 0 {
      item = SqlCase(sql: "BEGIN", params: [])
    } else if kind == 1 {
      item = SqlCase(sql: "BEGIN DEFERRED", params: [])
    } else if kind == 2 {
      item = SqlCase(sql: "COMMIT", params: [])
    } else if kind == 3 {
      item = SqlCase(sql: "ROLLBACK", params: [])
    } else if kind == 4 {
      item = SqlCase(sql: "SAVEPOINT " + sp_name, params: [])
    } else if kind == 5 {
      item = SqlCase(sql: "RELEASE " + sp_name, params: [])
    } else if kind == 6 {
      item = SqlCase(sql: "ROLLBACK TO " + sp_name, params: [])
    } else if kind == 7 {
      item = SqlCase(sql: "INSERT INTO t(id, v, n) VALUES(?1, ?2, ?3)", params: [value.SqlInt(id), value.SqlText(bytes.from_text(f"v{step}")), value.SqlInt(n)])
    } else if kind == 8 {
      let pick = state % 5
      item = SqlCase(sql: "INSERT INTO t VALUES(?1, ?2, ?3)", params: [value.SqlInt(pick), value.SqlText(bytes.from_text(f"v{pick}")), value.SqlInt(pick)])
    } else if kind == 9 {
      let seek = 100 + (state % 40)
      item = SqlCase(sql: "SELECT id, v, n FROM t WHERE id = ?1 ORDER BY id", params: [value.SqlInt(seek)])
    } else if kind == 10 {
      let low = 100 + (state % 30)
      item = SqlCase(sql: f"SELECT id, v FROM t WHERE id BETWEEN {low} AND {low + 8} ORDER BY id", params: [])
    } else {
      item = SqlCase(sql: "SELECT id, v, n, typeof(n) FROM t ORDER BY id LIMIT 6", params: [])
    }
    cases += [item]
    if step % 10 == 9 {
      cases += [SqlCase(sql: "SELECT id, v, n, typeof(n) FROM t ORDER BY id", params: [])]
    }
    step += 1
  }
  cases
}

proc check_atomicity(stats_in: Stats, connection: conn.Connection) -> Result[PairOutcome] {
  var stats = note_case(stats_in)
  let before = snapshot_pages(connection.snapshot)?
  let parsed_result = parser.parse_next("INSERT INTO t VALUES(1, 'atomic', 0)", limits())?
  if parsed_result == null {
    return Err(failure.DbError.Sql(message: "atomicity statement did not parse"))
  }
  let parsed = parsed_result ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let attempted = engine.step(connection, parsed, [])
  var refused = false
  var failed_connection = connection
  match attempted {
    Err(failed) => {
      refused = true
      match failed {
        engine.StatementFailure.Failed {connection: next, cause: ignored} => { failed_connection = next },
      }
    },
    Ok(_) => {}
  }
  stats = note_bool(stats, "atomicity duplicate refused", refused, "error", "no error")
  let after = snapshot_pages(connection.snapshot)?
  stats = note_bool(stats, "atomicity page image unchanged", before == after, "same", "changed")
  stats = check_int(stats, "atomicity changes reset", 0, failed_connection.changes)
  stats = check_int(stats, "atomicity last_rowid kept", connection.last_rowid, failed_connection.last_rowid)
  stats = check_int(stats, "atomicity total_changes kept", connection.total_changes, failed_connection.total_changes)
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc check_refusals(stats_in: Stats, connection: conn.Connection) -> Result[PairOutcome] {
  var stats = stats_in
  let before = snapshot_pages(connection.snapshot)?
  let cases = [
    RefusalCase(sql: "PRAGMA table_list", feature: "PRAGMA table_list"),
    RefusalCase(sql: "CREATE VIRTUAL TABLE vt USING rtree(id, minx, maxx, miny, maxy)", feature: "virtual table"),
    RefusalCase(sql: "CREATE VIRTUAL TABLE vt2 USING nosuchmod(x)", feature: "virtual table"),
    RefusalCase(sql: "VACUUM", feature: "VACUUM"),
    RefusalCase(sql: "SELECT load_extension('x')", feature: "load_extension"),
  ]
  var index = 0
  for item in cases {
    stats = note_case(stats)
    let maybe = parser.parse_next(item.sql, limits())?
    if maybe == null {
      return Err(failure.DbError.Sql(message: "refusal statement did not parse"))
    }
    let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
    let attempted = engine.execute(connection, parsed, [])
    var detail = "no error"
    var refused = false
    match attempted {
      Err(error) => {
        refused = true
        match error {
          failure.DbError.Unsupported {feature, ..} => { detail = feature },
          else => { detail = error_text(error) },
        }
      },
      Ok(_) => {}
    }
    stats = note_bool(stats, f"refusal.{index} refused", refused, "error", "no error")
    stats = check_text(stats, f"refusal.{index} feature", item.feature, detail)
    stats.refusals += 1
    index += 1
  }
  let after = snapshot_pages(connection.snapshot)?
  stats = note_bool(stats, "refusals leave snapshot unchanged", before == after, "same", "changed")
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc check_virtual_tables(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let statements = [
    "CREATE VIRTUAL TABLE ft USING fts5(title, body, tag UNINDEXED)",
    "INSERT INTO ft(rowid, title, body, tag) VALUES (1, 'hello world', 'quick brown fox', 'a'), (2, 'café', NULL, 'b')",
    "SELECT rowid, title, body, tag FROM ft ORDER BY rowid",
    "SELECT rowid FROM ft WHERE ft MATCH 'quick' ORDER BY rowid",
    "SELECT rowid FROM ft WHERE title MATCH 'café' ORDER BY rowid",
    "SELECT rowid FROM ft WHERE ft MATCH 'quick' ORDER BY bm25(ft), rowid",
    "SELECT rowid FROM ft WHERE tag MATCH 'a'",
    "UPDATE ft SET body = 'updated text' WHERE rowid = 1",
    "SELECT rowid FROM ft WHERE ft MATCH 'quick'",
    "SELECT rowid FROM ft WHERE ft MATCH 'updated'",
    "DELETE FROM ft WHERE rowid = 2",
    "SELECT rowid, title, typeof(body) FROM ft ORDER BY rowid",
    "INSERT INTO ft(ft) VALUES('rebuild')",
    "SELECT rowid FROM ft WHERE ft MATCH 'updated'",
    "INSERT INTO ft(ft) VALUES('bogus')",
  ]
  var index = 0
  for sql_text in statements {
    stats = note_case(stats)
    let maybe = parser.parse_next(sql_text, limits())?
    if maybe == null {
      return Err(failure.DbError.Sql(message: "empty virtual table statement"))
    }
    let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
    let oracle = oracle_step(odb, parsed, sql_text, [])?
    let native = native_step(connection, parsed, [])?
    connection = native.connection
    let left = oracle
    let right = native.result
    stats = note_bool(stats, f"fts5.{index} outcome " + sql_text, left.ok == right.ok, f"ok={left.ok}", f"ok={right.ok}")
    if left.ok and right.ok {
      stats = check_int(stats, f"fts5.{index} columns " + sql_text, left.columns.len(), right.columns.len())
      let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
      var j = 0
      while j < nc {
        stats = check_text(stats, f"fts5.{index} column {j} " + sql_text, left.columns[j], right.columns[j])
        j += 1
      }
      stats = compare_row_keys(stats, f"fts5.{index} rows " + sql_text, left.rows, right.rows)
      let counts_rows = sql_text.starts_with("INSERT INTO ft(rowid") or sql_text.starts_with("INSERT INTO ft VALUES") or sql_text.starts_with("UPDATE ") or sql_text.starts_with("DELETE ")
      if counts_rows {
        stats = check_int(stats, f"fts5.{index} changes " + sql_text, left.changes, right.changes)
      }
      let inserts_rows = sql_text.starts_with("INSERT INTO ft(rowid") or sql_text.starts_with("INSERT INTO ft VALUES")
      if inserts_rows {
        stats = check_int(stats, f"fts5.{index} last_rowid " + sql_text, left.last_rowid, right.last_rowid)
      }
    } else if !left.ok and !right.ok {
      stats = check_int(stats, f"fts5.{index} error code " + sql_text, left.code, right.code)
    }
    index += 1
  }
  let _ = odb.close()?
  Ok(stats)
}

proc check_readonly(stats_in: Stats, connection_in: conn.Connection) -> Result[PairOutcome] {
  var stats = note_case(stats_in)
  let read_only = conn.Connection(mode: conn.OpenReadOnly, snapshot: connection_in.snapshot, schema: connection_in.schema, state: connection_in.state, journal: connection_in.journal, sync: connection_in.sync, limits: connection_in.limits, foreign_keys: connection_in.foreign_keys, savepoints: connection_in.savepoints, last_rowid: connection_in.last_rowid, changes: connection_in.changes, total_changes: connection_in.total_changes, pragmas: connection_in.pragmas, attached: connection_in.attached)
  let maybe = parser.parse_next("INSERT INTO t VALUES(20, 'ro', 0)", limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "read-only statement did not parse"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let attempted = engine.execute(read_only, parsed, [])
  var code = 0
  var message = ""
  match attempted {
    Err(error) => {
      code = failure.result_code(error).extended
      message = error_text(error)
    },
    Ok(_) => {}
  }
  stats = check_int(stats, "readonly error code", 8, code)
  stats = check_text(stats, "readonly error message", "attempt to write a readonly database", message)
  let query_maybe = parser.parse_next("SELECT 1", limits())?
  if query_maybe == null {
    return Err(failure.DbError.Sql(message: "read-only query did not parse"))
  }
  let query_parsed = query_maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let native = native_step(read_only, query_parsed, [])?
  stats = note_bool(stats, "readonly select succeeds", native.result.ok, "ok", "error")
  stats = compare_row_keys(stats, "readonly select rows", [["i1"]], native.result.rows)
  Ok(PairOutcome(stats: stats, connection: connection_in))
}

proc verify_snapshot(stats_in: Stats, connection: conn.Connection, dir: Path) -> Result[PairOutcome] {
  var stats = stats_in
  let image = snapshot_pages(connection.snapshot)?
  let path = dir / "engine_reference.db"
  let _ = path.write(image)?
  let db = sqlite.open(path)?
  let check = db.query("PRAGMA integrity_check")?
  var first = ""
  if check.rows.len() > 0 {
    let dynamic: Any = check.rows[0][0]
    if dynamic is Str { first = dynamic }
  }
  let ok = check.rows.len() == 1 and first == "ok"
  stats = note_bool(stats, "snapshot integrity_check", ok, "ok", f"{check.rows.len()} rows first {first}")
  let rows = db.query("SELECT id, v, n, typeof(n) FROM t ORDER BY id")?
  let keys = keys_from_sqlite_rows(rows.rows)
  stats = note_bool(stats, "snapshot has rows", keys.len() > 0, "nonzero rows", f"{keys.len()} rows")
  let _ = db.close()?
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc reindex_cases() -> List[SqlCase] {
  var cases: List[SqlCase] = []
  cases += [SqlCase(sql: "CREATE TABLE t1(x INTEGER, y VARCHAR(8))", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t1 VALUES(1, 'true'), (0, 'false'), (NULL, 'NULL')", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX t1i1 ON t1(x)", params: [])]
  cases += [SqlCase(sql: "REINDEX t1i1", params: [])]
  cases += [SqlCase(sql: "REINDEX tXiX", params: [])]
  cases += [SqlCase(sql: "REINDEX t1", params: [])]
  cases += [SqlCase(sql: "REINDEX", params: [])]
  cases += [SqlCase(sql: "REINDEX main.t1", params: [])]
  cases += [SqlCase(sql: "REINDEX main.t1i1", params: [])]
  cases += [SqlCase(sql: "REINDEX main", params: [])]
  cases += [SqlCase(sql: "REINDEX sqlite_schema", params: [])]
  cases += [SqlCase(sql: "REINDEX sqlite_temp_schema", params: [])]
  cases += [SqlCase(sql: "REINDEX binary", params: [])]
  cases += [SqlCase(sql: "REINDEX nocase", params: [])]
  cases += [SqlCase(sql: "REINDEX rtrim", params: [])]
  cases += [SqlCase(sql: "REINDEX expressions", params: [])]
  cases += [SqlCase(sql: "REINDEX aux.t1", params: [])]
  cases += [SqlCase(sql: "SELECT x, y FROM t1 ORDER BY x, y", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM t1 WHERE x = 1", params: [])]
  cases += [SqlCase(sql: "SELECT type, name, tbl_name, rootpage, sql FROM sqlite_schema ORDER BY name", params: [])]
  cases += [SqlCase(sql: "SELECT changes(), last_insert_rowid(), total_changes()", params: [])]
  cases += [SqlCase(sql: "CREATE VIEW tv AS SELECT x FROM t1", params: [])]
  cases += [SqlCase(sql: "REINDEX tv", params: [])]
  cases += [SqlCase(sql: "REINDEX main.tv", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE uq(a TEXT UNIQUE, b INTEGER)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO uq VALUES('k2', 2), ('k1', 1)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX uq_b ON uq(b)", params: [])]
  cases += [SqlCase(sql: "REINDEX uq", params: [])]
  cases += [SqlCase(sql: "REINDEX sqlite_autoindex_uq_1", params: [])]
  cases += [SqlCase(sql: "REINDEX sqlite_autoindex_nope_1", params: [])]
  cases += [SqlCase(sql: "REINDEX uq_b", params: [])]
  cases += [SqlCase(sql: "SELECT a, b FROM uq ORDER BY b", params: [])]
  cases += [SqlCase(sql: "SELECT b FROM uq WHERE b = 2", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE wr(a TEXT PRIMARY KEY, b INTEGER) WITHOUT ROWID", params: [])]
  cases += [SqlCase(sql: "INSERT INTO wr VALUES('c', 3), ('a', 1), ('b', 2)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX wr_b ON wr(b)", params: [])]
  cases += [SqlCase(sql: "REINDEX wr", params: [])]
  cases += [SqlCase(sql: "REINDEX wr_b", params: [])]
  cases += [SqlCase(sql: "REINDEX sqlite_autoindex_wr_1", params: [])]
  cases += [SqlCase(sql: "REINDEX nocase", params: [])]
  cases += [SqlCase(sql: "SELECT a, b FROM wr ORDER BY a", params: [])]
  cases += [SqlCase(sql: "SELECT a FROM wr WHERE b = 3", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE ex(a INTEGER, b INTEGER)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO ex VALUES(1, 10), (2, 20), (3, 30)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX ex_expr ON ex(a + 1)", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX ex_b ON ex(b)", params: [])]
  cases += [SqlCase(sql: "REINDEX expressions", params: [])]
  cases += [SqlCase(sql: "SELECT a FROM ex WHERE a + 1 = 3", params: [])]
  cases += [SqlCase(sql: "REINDEX no_match", params: [])]
  cases += [SqlCase(sql: "REINDEX nope.x", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "REINDEX t1", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM t1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM t1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT s1", params: [])]
  cases += [SqlCase(sql: "REINDEX", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO s1", params: [])]
  cases += [SqlCase(sql: "RELEASE s1", params: [])]
  cases += [SqlCase(sql: "PRAGMA query_only = ON", params: [])]
  cases += [SqlCase(sql: "REINDEX t1i1", params: [])]
  cases += [SqlCase(sql: "REINDEX tXiX", params: [])]
  cases += [SqlCase(sql: "PRAGMA query_only = OFF", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM t1 WHERE x = 0", params: [])]
  cases += [SqlCase(sql: "ATTACH DATABASE ':memory:' AS aux", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE aux.at(x INTEGER, y TEXT)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO aux.at VALUES(1, 'a'), (2, 'b')", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX aux.ai ON at(x)", params: [])]
  cases += [SqlCase(sql: "REINDEX aux.at", params: [])]
  cases += [SqlCase(sql: "REINDEX aux.ai", params: [])]
  cases += [SqlCase(sql: "REINDEX aux.main_missing", params: [])]
  cases += [SqlCase(sql: "REINDEX aux", params: [])]
  cases += [SqlCase(sql: "REINDEX", params: [])]
  cases += [SqlCase(sql: "SELECT x, y FROM aux.at ORDER BY x", params: [])]
  cases += [SqlCase(sql: "DETACH DATABASE aux", params: [])]
  cases += [SqlCase(sql: "REINDEX aux.at", params: [])]
  cases
}

proc temp_view_cases() -> List[SqlCase] {
  var cases: List[SqlCase] = []
  cases += [SqlCase(sql: "CREATE TABLE t1(x INTEGER, y VARCHAR(8))", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t1 VALUES(1, 'true'), (0, 'false'), (NULL, 'NULL')", params: [])]
  cases += [SqlCase(sql: "CREATE INDEX t1i1 ON t1(x)", params: [])]
  cases += [SqlCase(sql: "CREATE VIEW view1 AS SELECT x FROM t1 WHERE x > 0", params: [])]
  cases += [SqlCase(sql: "CREATE VIEW view1 AS SELECT x FROM t1 WHERE x > 0", params: [])]
  cases += [SqlCase(sql: "CREATE VIEW IF NOT EXISTS view1 AS SELECT 1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW view2 AS SELECT x FROM t1 WHERE x > 0", params: [])]
  cases += [SqlCase(sql: "CREATE TEMPORARY VIEW view3 AS SELECT x FROM t1 WHERE x > 0", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW temp.view4 AS SELECT x FROM t1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW view2 AS SELECT x FROM t1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW IF NOT EXISTS view2 AS SELECT x FROM t1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW main.bad AS SELECT 1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW nope.bad AS SELECT 1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW \"sqlite_bad\" AS SELECT 1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW viewp AS SELECT ?1", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW main.bad2 AS SELECT ?1", params: [])]
  cases += [SqlCase(sql: "SELECT type, name, tbl_name, rootpage, sql FROM sqlite_temp_schema ORDER BY name", params: [])]
  cases += [SqlCase(sql: "SELECT type, name, tbl_name FROM sqlite_schema ORDER BY name", params: [])]
  cases += [SqlCase(sql: "SELECT name FROM temp.sqlite_schema ORDER BY name", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM view2 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM temp.view2 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM main.view1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM temp.view1", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM main.view2", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM temporary.view2", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM sqlite_temp_schema", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW t1 AS SELECT 42 AS x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM t1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM main.t1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM temp.t1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "DELETE FROM view2 WHERE x > 0", params: [])]
  cases += [SqlCase(sql: "INSERT INTO view2 VALUES(2, 'unknown')", params: [])]
  cases += [SqlCase(sql: "INSERT OR REPLACE INTO view2 VALUES(2, 'unknown')", params: [])]
  cases += [SqlCase(sql: "INSERT INTO temp.view2 VALUES(2, 'unknown')", params: [])]
  cases += [SqlCase(sql: "INSERT INTO DUP SELECT 1", params: [])]
  cases += [SqlCase(sql: "INSERT INTO t1 VALUES(5, 'new')", params: [])]
  cases += [SqlCase(sql: "DELETE FROM t1 WHERE x = 5", params: [])]
  cases += [SqlCase(sql: "DROP TABLE t1", params: [])]
  cases += [SqlCase(sql: "DROP INDEX view2", params: [])]
  cases += [SqlCase(sql: "DROP TRIGGER view2", params: [])]
  cases += [SqlCase(sql: "DROP VIEW temp.nope", params: [])]
  cases += [SqlCase(sql: "DROP VIEW IF EXISTS temp.nope", params: [])]
  cases += [SqlCase(sql: "DROP VIEW temporary.view2", params: [])]
  cases += [SqlCase(sql: "DROP VIEW view2", params: [])]
  cases += [SqlCase(sql: "DROP VIEW view2", params: [])]
  cases += [SqlCase(sql: "DROP VIEW view3", params: [])]
  cases += [SqlCase(sql: "DROP VIEW temp.view4", params: [])]
  cases += [SqlCase(sql: "SELECT name FROM sqlite_temp_schema ORDER BY name", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM view1 ORDER BY x", params: [])]
  cases += [SqlCase(sql: "DROP VIEW view1", params: [])]
  cases += [SqlCase(sql: "DROP VIEW view1", params: [])]
  cases += [SqlCase(sql: "DROP VIEW viewX", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW txv AS SELECT 7 AS x", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM txv", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM txv", params: [])]
  cases += [SqlCase(sql: "CREATE TEMP VIEW txv AS SELECT 7 AS x", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT sp", params: [])]
  cases += [SqlCase(sql: "DROP VIEW txv", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO sp", params: [])]
  cases += [SqlCase(sql: "SELECT x FROM txv", params: [])]
  cases += [SqlCase(sql: "RELEASE sp", params: [])]
  cases += [SqlCase(sql: "DROP VIEW txv", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM sqlite_temp_schema", params: [])]
  cases
}

proc verify_reindex_snapshot(stats_in: Stats, connection: conn.Connection, dir: Path) -> Result[PairOutcome] {
  var stats = stats_in
  let image = snapshot_pages(connection.snapshot)?
  let path = dir / "engine_reindex.db"
  let _ = path.write(image)?
  let db = sqlite.open(path)?
  let check = db.query("PRAGMA integrity_check")?
  var first = ""
  if check.rows.len() > 0 {
    let dynamic: Any = check.rows[0][0]
    if dynamic is Str { first = dynamic }
  }
  let ok = check.rows.len() == 1 and first == "ok"
  stats = note_bool(stats, "reindex snapshot integrity_check", ok, "ok", f"{check.rows.len()} rows first {first}")
  let _ = db.close()?
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected: List[List[Str]] = [["i1", "ta"], ["i2", "tb"]]
  let equal = expected
  let changed = [["i1", "ta"], ["i2", "tc"]]
  let reordered = [["i2", "tb"], ["i1", "ta"]]
  let short = [["i1", "ta"]]
  let caught = rows_match_keys(expected, equal) and !rows_match_keys(expected, changed) and !rows_match_keys(expected, reordered) and !rows_match_keys(expected, short)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  var stats = next
  stats.negative_checks += 1
  stats
}

proc extended_cases() -> List[SqlCase] {
  var cases: List[SqlCase] = []
  cases += [SqlCase(sql: "CREATE TABLE p(id INTEGER PRIMARY KEY, v TEXT)", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE ci(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))", params: [])]
  cases += [SqlCase(sql: "INSERT INTO p VALUES(50, 'fifty'), (99, 'ninety-nine')", params: [])]
  cases += [SqlCase(sql: "INSERT INTO ci VALUES(1, 777), (2, 888)", params: [])]
  cases += [SqlCase(sql: "SELECT last_insert_rowid(), changes(), total_changes()", params: [])]
  cases += [SqlCase(sql: "INSERT INTO ci VALUES(3, 99)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO ci VALUES(4, 555)", params: [])]
  cases += [SqlCase(sql: "SELECT last_insert_rowid(), changes()", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(1, 99)", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(2, 4321)", params: [])]
  cases += [SqlCase(sql: "SELECT changes(), total_changes()", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT s1", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(3, 4321)", params: [])]
  cases += [SqlCase(sql: "RELEASE s1", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO s1", params: [])]
  cases += [SqlCase(sql: "RELEASE s1", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM c", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(4, 4321)", params: [])]
  cases += [SqlCase(sql: "COMMIT", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM c", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT MixedCase", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(5, 99)", params: [])]
  cases += [SqlCase(sql: "ROLLBACK TO mixedcase", params: [])]
  cases += [SqlCase(sql: "RELEASE MIXEDCASE", params: [])]
  cases += [SqlCase(sql: "SAVEPOINT \"\"", params: [])]
  cases += [SqlCase(sql: "RELEASE \"\"", params: [])]
  cases += [SqlCase(sql: "BEGIN", params: [])]
  cases += [SqlCase(sql: "RELEASE \"\"", params: [])]
  cases += [SqlCase(sql: "ROLLBACK", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM c", params: [])]
  cases += [SqlCase(sql: "PRAGMA query_only = ON", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(6, 99)", params: [])]
  cases += [SqlCase(sql: "UPDATE c SET id = 7 WHERE id = 1", params: [])]
  cases += [SqlCase(sql: "DELETE FROM c WHERE id = 1", params: [])]
  cases += [SqlCase(sql: "CREATE TABLE q(x)", params: [])]
  cases += [SqlCase(sql: "PRAGMA query_only = OFF", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM c", params: [])]
  cases += [SqlCase(sql: "INSERT INTO c VALUES(6, 99)", params: [])]
  cases += [SqlCase(sql: "DELETE FROM missing_table", params: [])]
  cases += [SqlCase(sql: "DELETE FROM c WHERE nope = 1", params: [])]
  cases += [SqlCase(sql: "SELECT changes()", params: [])]
  cases += [SqlCase(sql: "DELETE FROM p WHERE id = 99", params: [])]
  cases += [SqlCase(sql: "SELECT changes(), last_insert_rowid()", params: [])]
  cases += [SqlCase(sql: "SELECT count(*) FROM c", params: [])]
  cases
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let odb = sqlite.memory()?
  let fixed = run_sequence(stats, connection, odb, "fixed", fixed_cases())?
  stats = fixed.stats
  connection = fixed.connection
  let random = run_sequence(stats, connection, odb, "random", random_cases(120, 20261225))?
  stats = random.stats
  connection = random.connection
  let tail_case = [SqlCase(sql: "SELECT id, v, n, typeof(n) FROM t ORDER BY id", params: []), SqlCase(sql: "SELECT type, name, tbl_name, sql FROM sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex%' ORDER BY type, name", params: [])]
  let tail = run_sequence(stats, connection, odb, "tail", tail_case)?
  stats = tail.stats
  connection = tail.connection
  let atomic = check_atomicity(stats, connection)?
  stats = atomic.stats
  connection = atomic.connection
  let refusals = check_refusals(stats, connection)?
  stats = refusals.stats
  connection = refusals.connection
  stats = check_virtual_tables(stats)?
  let readonly = check_readonly(stats, connection)?
  stats = readonly.stats
  connection = readonly.connection
  var extended_connection = engine.open_memory(conn.OpenCreate, limits())?
  let edb = sqlite.memory()?
  let extended = run_sequence(stats, extended_connection, edb, "extended", extended_cases())?
  stats = extended.stats
  extended_connection = extended.connection
  let _ = edb.close()?
  var reindex_connection = engine.open_memory(conn.OpenCreate, limits())?
  let rdb = sqlite.memory()?
  let reindexed = run_sequence(stats, reindex_connection, rdb, "reindex", reindex_cases())?
  stats = reindexed.stats
  reindex_connection = reindexed.connection
  let _ = rdb.close()?
  let reindex_image = verify_reindex_snapshot(stats, reindex_connection, dir)?
  stats = reindex_image.stats
  reindex_connection = reindex_image.connection
  var temp_view_connection = engine.open_memory(conn.OpenCreate, limits())?
  let vdb = sqlite.memory()?
  let views_seq = run_sequence(stats, temp_view_connection, vdb, "tempview", temp_view_cases())?
  stats = views_seq.stats
  temp_view_connection = views_seq.connection
  let _ = vdb.close()?
  let verified = verify_snapshot(stats, connection, dir)?
  stats = verified.stats
  connection = verified.connection
  stats = check_negative_control(stats)
  let _ = odb.close()?
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"reference cases={stats.cases} comparisons={stats.comparisons} refusals={stats.refusals} negative_control={stats.negative_checks} mismatches={stats.mismatches}"
  print "reference ok"
}
