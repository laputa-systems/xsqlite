##! Oracle regression tests through the statement engine for the review's correctness fixes: query_only refusals, deferred foreign key checks on RELEASE, case-insensitive and empty savepoint names, changes after a failed DELETE, last_insert_rowid after an FK-rejected multi-row INSERT, and PRAGMA integrity_check and quick_check table and numeric arguments.

use bytes
use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int}
type StepResult = {ok: Bool, code: Int, message: Str, columns: List[Str], rows: List[List[Str]], changes: Int, last_rowid: Int, total_changes: Int}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairOutcome = {stats: Stats, connection: conn.Connection}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 1000, sort_rows: 200)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.mismatches += 1
    if stats.reported < 32 {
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

proc oracle_step(odb, sql_text: Str) -> Result[StepResult] {
  match odb.query(sql_text) {
    Ok(answer) => {
      let fields = oracle_fields(odb)?
      Ok(StepResult(ok: true, code: 0, message: "", columns: answer.columns, rows: keys_from_sqlite_rows(answer.rows), changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
    },
    Err(error) => {
      if error.message.find("query requires a statement with result columns") != null {
        match odb.execute(sql_text) {
          Ok(_) => {
            let fields = oracle_fields(odb)?
            Ok(StepResult(ok: true, code: 0, message: "", columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
          },
          Err(execute_error) => {
            let fields = oracle_fields(odb)?
            Ok(StepResult(ok: false, code: oracle_error_code(execute_error.message), message: oracle_error_message(execute_error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
          },
        }
      } else {
        let fields = oracle_fields(odb)?
        Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1], total_changes: fields[2]))
      }
    },
  }
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed) -> Result[NativeStep] {
  match engine.step(connection, parsed, []) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause: error} => {
        let result = StepResult(ok: false, code: failure.result_code(error).extended, message: error_text(error), columns: [], rows: [], changes: next.changes, last_rowid: next.last_rowid, total_changes: next.total_changes)
        Ok(NativeStep(result: result, connection: next))
      }
    },
    Ok(execution) => {
      var rows: List[List[Str]] = []
      for row in execution.cursor.rows {
        var cells: List[Str] = []
        for item in row {
          cells += [value_key(item)]
        }
        rows += [cells]
      }
      let updated = execution.connection
      let result = StepResult(ok: true, code: 0, message: "", columns: execution.cursor.columns, rows: rows, changes: updated.changes, last_rowid: updated.last_rowid, total_changes: updated.total_changes)
      Ok(NativeStep(result: result, connection: updated))
    },
  }
}

proc compare_row_keys(stats_in: Stats, label: Str, expected: List[List[Str]], actual: List[List[Str]]) -> Stats {
  var stats = check_int(stats_in, label + " row count", expected.len(), actual.len())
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

proc compare_step(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str) -> Result[PairOutcome] {
  var stats = note_case(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty test statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let oracle = oracle_step(odb, sql_text)?
  let native = native_step(connection, parsed)?
  let left = oracle
  let right = native.result
  stats = note_bool(stats, label + " outcome " + sql_text, left.ok == right.ok, f"ok={left.ok} code={left.code} msg={left.message}", f"ok={right.ok} code={right.code} msg={right.message}")
  if left.ok and right.ok {
    stats = check_int(stats, label + " column count " + sql_text, left.columns.len(), right.columns.len())
    let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    var j = 0
    while j < nc {
      stats = check_text(stats, label + f" column {j} " + sql_text, left.columns[j], right.columns[j])
      j += 1
    }
    stats = compare_row_keys(stats, label + " rows " + sql_text, left.rows, right.rows)
  } else if !left.ok and !right.ok {
    stats = check_int(stats, label + " error code " + sql_text, left.code, right.code)
    stats = check_text(stats, label + " error message " + sql_text, left.message, right.message)
  }
  stats = check_int(stats, label + " changes " + sql_text, left.changes, right.changes)
  stats = check_int(stats, label + " last_rowid " + sql_text, left.last_rowid, right.last_rowid)
  stats = check_int(stats, label + " total_changes " + sql_text, left.total_changes, right.total_changes)
  Ok(PairOutcome(stats: stats, connection: native.connection))
}

proc run_sequence(stats_in: Stats, connection_in: conn.Connection, odb, prefix: Str, statements: List[Str]) -> Result[PairOutcome] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  for sql_text in statements {
    let outcome = compare_step(stats, f"{prefix}.{index}", odb, connection, sql_text)?
    stats = outcome.stats
    connection = outcome.connection
    index += 1
  }
  Ok(PairOutcome(stats: stats, connection: connection))
}

proc fresh() -> Result[conn.Connection] {
  engine.open_memory(conn.OpenCreate, limits())
}

proc scenario_query_only(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)",
    "INSERT INTO t VALUES(1, 'one'), (2, 'two')",
    "SELECT changes(), total_changes(), last_insert_rowid()",
    "PRAGMA query_only = ON",
    "SELECT changes(), total_changes()",
    "INSERT INTO t VALUES(3, 'three')",
    "SELECT changes(), total_changes()",
    "UPDATE t SET b = 'x' WHERE a = 1",
    "SELECT changes(), total_changes()",
    "DELETE FROM t WHERE a = 2",
    "SELECT changes(), total_changes()",
    "CREATE TABLE u(x)",
    "SELECT changes(), total_changes()",
    "DROP TABLE t",
    "SELECT changes(), total_changes()",
    "SELECT a, b FROM t ORDER BY a",
    "PRAGMA query_only = OFF",
    "DELETE FROM t",
    "SELECT changes(), total_changes()",
    "PRAGMA query_only = ON",
    "CREATE INDEX t_a ON t(a)",
    "SELECT changes(), total_changes()",
    "PRAGMA query_only = OFF",
    "INSERT INTO t VALUES(3, 'three')",
    "SELECT changes(), total_changes()",
  ]
  let ran = run_sequence(stats_in, connection, odb, "query_only", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc scenario_deferred_fk(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE parent(id INTEGER PRIMARY KEY)",
    "CREATE TABLE child(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)",
    "INSERT INTO parent VALUES(1)",
    "SAVEPOINT s",
    "INSERT INTO child VALUES(1, 99)",
    "RELEASE s",
    "SELECT changes(), last_insert_rowid(), total_changes()",
    "SELECT count(*) FROM child",
    "BEGIN",
    "INSERT INTO child VALUES(2, 98)",
    "SAVEPOINT inner",
    "RELEASE inner",
    "COMMIT",
    "SELECT count(*) FROM child",
    "SAVEPOINT a",
    "SAVEPOINT b",
    "INSERT INTO child VALUES(3, 97)",
    "RELEASE a",
    "SELECT count(*) FROM child",
    "ROLLBACK",
    "SELECT count(*) FROM child",
    "SAVEPOINT ok",
    "INSERT INTO child VALUES(4, 1)",
    "RELEASE ok",
    "SELECT changes(), last_insert_rowid()",
    "BEGIN",
    "INSERT INTO child VALUES(5, 1)",
    "COMMIT",
    "SELECT count(*) FROM child",
  ]
  let ran = run_sequence(stats_in, connection, odb, "deferred_fk", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc scenario_savepoints(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "CREATE TABLE t(a)",
    "INSERT INTO t VALUES(1)",
    "SAVEPOINT Sp",
    "INSERT INTO t VALUES(2)",
    "ROLLBACK TO sp",
    "SELECT count(*) FROM t",
    "INSERT INTO t VALUES(3)",
    "RELEASE SP",
    "SELECT count(*) FROM t",
    "BEGIN",
    "INSERT INTO t VALUES(4)",
    "ROLLBACK TO ''",
    "SELECT count(*) FROM t",
    "SAVEPOINT ''",
    "INSERT INTO t VALUES(5)",
    "ROLLBACK TO ''",
    "SELECT count(*) FROM t",
    "RELEASE ''",
    "SELECT count(*) FROM t",
    "COMMIT",
    "SELECT count(*) FROM t",
    "SAVEPOINT ''",
    "INSERT INTO t VALUES(6)",
    "RELEASE ''",
    "SELECT count(*) FROM t",
    "ROLLBACK TO ''",
    "SELECT count(*) FROM t",
  ]
  let ran = run_sequence(stats_in, connection, odb, "savepoints", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc scenario_failed_delete(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INT REFERENCES p(id))",
    "INSERT INTO p VALUES(1), (2)",
    "INSERT INTO c VALUES(1, 1)",
    "DELETE FROM p WHERE id = 2",
    "SELECT changes(), total_changes(), last_insert_rowid()",
    "DELETE FROM missing",
    "SELECT changes(), total_changes()",
    "DELETE FROM p WHERE nope = 1",
    "SELECT changes(), total_changes()",
    "DELETE FROM p WHERE id = 1",
    "SELECT changes(), total_changes()",
    "SELECT count(*) FROM p",
    "DELETE FROM p WHERE id = 99",
    "SELECT changes(), total_changes()",
  ]
  let ran = run_sequence(stats_in, connection, odb, "failed_delete", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc scenario_fk_rowid(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "PRAGMA foreign_keys = ON",
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INT REFERENCES p(id))",
    "INSERT INTO p VALUES(1)",
    "INSERT INTO c VALUES(10, 1)",
    "SELECT last_insert_rowid(), changes(), total_changes()",
    "INSERT INTO c VALUES(11, 1), (12, 99)",
    "SELECT last_insert_rowid(), changes(), total_changes()",
    "SELECT count(*) FROM c",
    "INSERT INTO c VALUES(13, 99)",
    "SELECT last_insert_rowid(), changes(), total_changes()",
    "INSERT INTO c VALUES(14, 1) RETURNING id",
    "SELECT last_insert_rowid(), changes(), total_changes()",
    "SELECT count(*) FROM c",
  ]
  let ran = run_sequence(stats_in, connection, odb, "fk_rowid", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc scenario_integrity_arguments(stats_in: Stats) -> Result[Stats] {
  let odb = sqlite.memory()?
  let connection = fresh()?
  let statements = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, x TEXT NOT NULL, u TEXT UNIQUE)",
    "CREATE INDEX t_x ON t(x)",
    "INSERT INTO t VALUES(1, 'a', 'u1'), (2, 'b', 'u2')",
    "CREATE TABLE u(k TEXT PRIMARY KEY, v INT CHECK(v > 0)) WITHOUT ROWID",
    "INSERT INTO u VALUES('k1', 1), ('k2', 2)",
    "CREATE VIEW v AS SELECT id, x FROM t",
    "PRAGMA integrity_check",
    "PRAGMA quick_check",
    "PRAGMA integrity_check(t)",
    "PRAGMA quick_check(t)",
    "PRAGMA integrity_check(T)",
    "PRAGMA integrity_check(u)",
    "PRAGMA quick_check(u)",
    "PRAGMA integrity_check(v)",
    "PRAGMA quick_check(v)",
    "PRAGMA integrity_check(5)",
    "PRAGMA quick_check(5)",
    "PRAGMA integrity_check(0)",
    "PRAGMA quick_check(0)",
    "PRAGMA integrity_check(-3)",
    "PRAGMA quick_check(-3)",
    "PRAGMA integrity_check(nope)",
    "PRAGMA quick_check(nope)",
    "PRAGMA integrity_check(sqlite_schema)",
    "PRAGMA quick_check(sqlite_schema)",
    "PRAGMA integrity_check(sqlite_master)",
    "PRAGMA quick_check(sqlite_master)",
    "PRAGMA integrity_check('t')",
    "PRAGMA quick_check(\"t\")",
    "PRAGMA integrity_check('5')",
  ]
  let ran = run_sequence(stats_in, connection, odb, "integrity_arguments", statements)?
  let _ = odb.close()?
  Ok(ran.stats)
}

proc main() {
  var stats = zero_stats()
  stats = scenario_query_only(stats)?
  stats = scenario_deferred_fk(stats)?
  stats = scenario_savepoints(stats)?
  stats = scenario_failed_delete(stats)?
  stats = scenario_fk_rowid(stats)?
  stats = scenario_integrity_arguments(stats)?
  assert stats.cases >= 80, f"expected at least 80 cases, got {stats.cases}"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches}"
  print "reference ok"
}
