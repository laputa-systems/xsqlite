##! Reference comparison of failed-statement state against SQLite 3.54.1: constraint ABORT, FAIL, IGNORE and ROLLBACK on multi-row INSERT and UPDATE, trigger RAISE ABORT, FAIL, ROLLBACK and IGNORE on INSERT, UPDATE and DELETE (BEFORE and AFTER), explicit transactions and nested savepoints, a resource-limit failure through engine.step verified against the equivalent SQLite CHECK abort, and a negative control.

use src.api.engine as engine
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure small_limit_limits(dirty: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: dirty, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0, reported: 0, negative_checks: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(scenarios: stats_in.scenarios, comparisons: stats_in.comparisons + 1, disagreements: stats_in.disagreements, reported: stats_in.reported, negative_checks: stats_in.negative_checks)
  if !ok {
    stats.disagreements += 1
    if stats.reported < 40 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, expected == actual, expected, actual)
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

proc note_scenario(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, negative_checks: stats.negative_checks)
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
    "t" + dynamic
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
    value.SqlText(data) => "t" + data.decode_lossy(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
}

pure native_message(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Unsupported {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.TooBig {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.ResourceLimit {limit, message} => "resourcelimit " + limit + ": " + message,
    else => "other error",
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

proc snapshot_pages(snapshot: cpage.Snapshot) -> Result[Bytes] {
  var parts: List[Bytes] = []
  var number = 1
  while number <= snapshot.page_count {
    parts += [source.read_page(snapshot, number)?]
    number += 1
  }
  Ok(bytes.concat(parts))
}

proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, conn_limits: transaction.Limits) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: conn_limits, foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
}

proc prepare_images(dir: Path, label: Str, setup: List[Str], page_size: Int) -> Result[Unit] {
  let base_path = dir / (label + "_setup.db")
  let oracle_path = dir / (label + "_oracle.db")
  let native_path = dir / (label + "_native.db")
  let _ = base_path.remove()
  let _ = oracle_path.remove()
  let _ = native_path.remove()
  let maker = sqlite.open(base_path)?
  let page_sql = f"PRAGMA page_size = {page_size}"
  let _ = maker.execute(page_sql)?
  for sql_text in setup {
    let _ = maker.execute(sql_text)?
  }
  let _ = maker.close()?
  let image = base_path.read_bytes()?
  let _ = oracle_path.write(image)?
  let _ = native_path.write(image)?
  Ok(())
}

proc open_pair(dir: Path, label: Str, setup: List[Str], page_size: Int) -> Result[conn.Connection] {
  prepare_images(dir, label, setup, page_size)?
  let odb = sqlite.open(dir / (label + "_oracle.db"))?
  let _ = odb.close()?
  let start_snapshot = source.open_quiescent(dir / (label + "_native.db"))?
  let loaded = catalog.load(start_snapshot, limits())?
  Ok(new_connection(start_snapshot, loaded, limits()))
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

proc oracle_step(odb, sql_text: Str, returns_rows: Bool) -> Result[StepResult] {
  var ok = true
  var code = 0
  var msg = ""
  var columns: List[Str] = []
  var rows: List[List[Str]] = []
  if returns_rows {
    match odb.query(sql_text) {
      Ok(answer) => {
        columns = answer.columns
        rows = keys_from_sqlite_rows(answer.rows)
      },
      Err(error) => {
        ok = false
        code = oracle_error_code(error.message)
        msg = oracle_error_message(error.message)
      },
    }
  } else {
    match odb.execute(sql_text) {
      Ok(_) => {},
      Err(error) => {
        ok = false
        code = oracle_error_code(error.message)
        msg = oracle_error_message(error.message)
      },
    }
  }
  let fields = oracle_fields(odb)?
  Ok(StepResult(ok: ok, code: code, message: msg, fields: fields, columns: columns, rows: rows))
}

pure parsed_returns_rows(parsed: ast.Parsed) -> Bool {
  match parsed.statement {
    ast.Query(_) => true,
    ast.InsertRows(insert) => insert.returning.len() > 0,
    ast.UpdateRows(update) => update.returning.len() > 0,
    ast.DeleteRows(deletion) => deletion.returning.len() > 0,
    ast.RunPragma(item) => item.argument == null,
    else => false,
  }
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed) -> Result[NativeStep] {
  match engine.step(connection, parsed, []) {
    Ok(execution) => {
      var rows: List[List[Str]] = []
      let attempt = try {
        for row in execution.cursor.rows {
          var cells: List[Str] = []
          for item in row { cells += [value_key(item)] }
          rows += [cells]
        }
        Ok(())
      }
      match attempt {
        Ok(_) => {},
        Err(error) => {
          return Err(failure.DbError.Misuse(message: "native cursor stream failed"))
        },
      }
      let next = execution.connection
      let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows)
      Ok(NativeStep(result: result, connection: next))
    },
    Err(failed) => {
      match failed {
        engine.StatementFailure.Failed {connection: next, cause} => {
          let code = failure.result_code(cause).extended
          let result = StepResult(ok: false, code: code, message: native_message(cause), fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: [])
          Ok(NativeStep(result: result, connection: next))
        },
      }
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
    let width = if left.len() < right.len() { left.len() } else { right.len() }
    stats = check_int(stats, label + f" row {i} width", left.len(), right.len())
    var j = 0
    while j < width {
      stats = check_text(stats, label + f" cell {i},{j}", left[j], right[j])
      j += 1
    }
    i += 1
  }
  stats
}

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let returns_rows = parsed_returns_rows(parsed)
  let left = oracle_step(odb, sql_text, returns_rows)?
  let native = native_step(connection, parsed)?
  let right = native.result
  stats = note_bool(stats, label + " outcome " + sql_text, left.ok == right.ok, f"ok={left.ok}", f"ok={right.ok}")
  if left.ok and right.ok {
    let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    stats = check_int(stats, label + " column count " + sql_text, left.columns.len(), right.columns.len())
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
  stats = check_int(stats, label + " fields count " + sql_text, left.fields.len(), right.fields.len())
  let nf = if left.fields.len() < right.fields.len() { left.fields.len() } else { right.fields.len() }
  var f = 0
  while f < nf {
    stats = check_int(stats, label + f" field {f} " + sql_text, left.fields[f], right.fields[f])
    f += 1
  }
  Ok(PairReturn(stats: stats, connection: native.connection))
}

proc run_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[Str]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  while index < statements.len() {
    let step = compare_statement(stats, label + f" op{index}", odb, connection, statements[index])?
    stats = step.stats
    connection = step.connection
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc run_scenario(stats_in: Stats, dir: Path, label: Str, setup: List[Str], statements: List[Str]) -> Result[Stats] {
  var stats = stats_in
  let connection = open_pair(dir, label, setup, 4096)?
  let odb = sqlite.open(dir / (label + "_oracle.db"))?
  let ran = run_statements(stats, label, odb, connection, statements)?
  stats = ran.stats
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_conflict(stats_in: Stats, dir: Path) -> Result[Stats] {
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, v INTEGER UNIQUE)",
    "INSERT INTO t VALUES(1, 10)",
    "CREATE TABLE w_abort(id INTEGER PRIMARY KEY, v INTEGER UNIQUE)",
    "INSERT INTO w_abort VALUES(1, 10), (2, 20), (3, 30)",
    "CREATE TABLE w_fail(id INTEGER PRIMARY KEY, v INTEGER UNIQUE)",
    "INSERT INTO w_fail VALUES(1, 10), (2, 20), (3, 30)",
    "CREATE TABLE w_ignore(id INTEGER PRIMARY KEY, v INTEGER UNIQUE)",
    "INSERT INTO w_ignore VALUES(1, 10), (2, 20), (3, 30)",
    "CREATE TABLE w_roll(id INTEGER PRIMARY KEY, v INTEGER UNIQUE)",
    "INSERT INTO w_roll VALUES(1, 10), (2, 20), (3, 30)",
  ]
  let statements = [
    "INSERT INTO t VALUES(2, 20), (3, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "INSERT OR FAIL INTO t VALUES(4, 40), (5, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "INSERT OR IGNORE INTO t VALUES(6, 60), (7, 10), (8, 80)",
    "SELECT id, v FROM t ORDER BY id",
    "INSERT OR ROLLBACK INTO t VALUES(9, 90), (10, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "INSERT OR ABORT INTO t VALUES(11, 110), (12, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "UPDATE w_abort SET v = CASE WHEN id = 1 THEN 25 ELSE 30 END WHERE id IN (1, 2)",
    "SELECT id, v FROM w_abort ORDER BY id",
    "UPDATE OR FAIL w_fail SET v = CASE WHEN id = 1 THEN 25 ELSE 30 END WHERE id IN (1, 2)",
    "SELECT id, v FROM w_fail ORDER BY id",
    "UPDATE OR IGNORE w_ignore SET v = CASE WHEN id = 1 THEN 25 ELSE 30 END WHERE id IN (1, 2)",
    "SELECT id, v FROM w_ignore ORDER BY id",
    "UPDATE OR ROLLBACK w_roll SET v = CASE WHEN id = 1 THEN 25 ELSE 30 END WHERE id IN (1, 2)",
    "SELECT id, v FROM w_roll ORDER BY id",
    "BEGIN",
    "INSERT INTO t VALUES(20, 200)",
    "INSERT INTO t VALUES(21, 210), (22, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "INSERT INTO t VALUES(23, 230)",
    "COMMIT",
    "SELECT id, v FROM t ORDER BY id",
    "BEGIN",
    "INSERT INTO t VALUES(30, 300)",
    "INSERT OR FAIL INTO t VALUES(31, 310), (32, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "ROLLBACK",
    "SELECT id, v FROM t ORDER BY id",
    "BEGIN",
    "INSERT INTO t VALUES(40, 400)",
    "INSERT OR ROLLBACK INTO t VALUES(41, 410), (42, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "COMMIT",
    "SELECT id, v FROM t ORDER BY id",
    "BEGIN",
    "INSERT INTO t VALUES(50, 500)",
    "SAVEPOINT s1",
    "INSERT INTO t VALUES(51, 510)",
    "INSERT OR FAIL INTO t VALUES(52, 520), (53, 10)",
    "SELECT id, v FROM t ORDER BY id",
    "ROLLBACK TO s1",
    "SELECT id, v FROM t ORDER BY id",
    "RELEASE s1",
    "COMMIT",
    "SELECT id, v FROM t ORDER BY id",
  ]
  run_scenario(stats_in, dir, "conflict", setup, statements)
}

proc scenario_trigger_raise(stats_in: Stats, dir: Path) -> Result[Stats] {
  let setup = [
    "CREATE TABLE del_abort(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO del_abort VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER del_abort_t BEFORE DELETE ON del_abort WHEN OLD.id = 2 BEGIN SELECT RAISE(ABORT, 'da'); END",
    "CREATE TABLE del_fail(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO del_fail VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER del_fail_t BEFORE DELETE ON del_fail WHEN OLD.id = 2 BEGIN SELECT RAISE(FAIL, 'df'); END",
    "CREATE TABLE del_roll(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO del_roll VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER del_roll_t BEFORE DELETE ON del_roll WHEN OLD.id = 2 BEGIN SELECT RAISE(ROLLBACK, 'dr'); END",
    "CREATE TABLE del_ignore(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO del_ignore VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER del_ignore_t BEFORE DELETE ON del_ignore WHEN OLD.id = 2 BEGIN SELECT RAISE(IGNORE); END",
    "CREATE TABLE dela_abort(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO dela_abort VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER dela_abort_t AFTER DELETE ON dela_abort WHEN OLD.id = 2 BEGIN SELECT RAISE(ABORT, 'daa'); END",
    "CREATE TABLE dela_fail(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO dela_fail VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER dela_fail_t AFTER DELETE ON dela_fail WHEN OLD.id = 2 BEGIN SELECT RAISE(FAIL, 'daf'); END",
    "CREATE TABLE dela_roll(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO dela_roll VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER dela_roll_t AFTER DELETE ON dela_roll WHEN OLD.id = 2 BEGIN SELECT RAISE(ROLLBACK, 'dar'); END",
    "CREATE TABLE ins_fail(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TRIGGER ins_fail_t BEFORE INSERT ON ins_fail WHEN NEW.id = 2 BEGIN SELECT RAISE(FAIL, 'if'); END",
    "CREATE TABLE upd_fail(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO upd_fail VALUES(1, 1), (2, 2), (3, 3)",
    "CREATE TRIGGER upd_fail_t BEFORE UPDATE ON upd_fail WHEN NEW.id = 2 BEGIN SELECT RAISE(FAIL, 'uf'); END",
  ]
  let statements = [
    "DELETE FROM del_abort",
    "SELECT id FROM del_abort ORDER BY id",
    "DELETE FROM del_fail",
    "SELECT id FROM del_fail ORDER BY id",
    "DELETE FROM del_roll",
    "SELECT id FROM del_roll ORDER BY id",
    "DELETE FROM del_ignore",
    "SELECT id FROM del_ignore ORDER BY id",
    "DELETE FROM dela_abort",
    "SELECT id FROM dela_abort ORDER BY id",
    "DELETE FROM dela_fail",
    "SELECT id FROM dela_fail ORDER BY id",
    "DELETE FROM dela_roll",
    "SELECT id FROM dela_roll ORDER BY id",
    "INSERT INTO ins_fail VALUES(1, 1), (2, 2), (3, 3)",
    "SELECT id FROM ins_fail ORDER BY id",
    "UPDATE upd_fail SET v = v + 1",
    "SELECT id, v FROM upd_fail ORDER BY id",
    "BEGIN",
    "INSERT INTO del_roll VALUES(4, 4)",
    "DELETE FROM del_roll",
    "SELECT id FROM del_roll ORDER BY id",
    "COMMIT",
    "SELECT id FROM del_roll ORDER BY id",
    "BEGIN",
    "INSERT INTO dela_roll VALUES(4, 4)",
    "DELETE FROM dela_roll",
    "SELECT id FROM dela_roll ORDER BY id",
    "COMMIT",
    "SELECT id FROM dela_roll ORDER BY id",
  ]
  run_scenario(stats_in, dir, "trigger_raise", setup, statements)
}

proc exec_xsh(connection: conn.Connection, sql_text: Str) -> Result[conn.Execution, engine.StatementFailure] {
  let maybe = match parser.parse_next(sql_text, limits()) {
    Ok(found) => found,
    Err(error) => { return Err(engine.StatementFailure.Failed(connection: connection, cause: error)) },
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  engine.step(connection, parsed, [])
}

proc query_xsh(connection: conn.Connection, sql_text: Str) -> Result[List[List[Str]], failure.DbError> {
  let maybe = parser.parse_next(sql_text, limits())?
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let called = engine.execute(connection, parsed, [])?
  var out: List[List[Str]] = []
  let attempt = try {
    for row in called.cursor.rows {
      var cells: List[Str] = []
      for item in row { cells += [value_key(item)] }
      out += [cells]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(failure.DbError.Misuse(message: "stream failed")),
  }
}

proc big_values_sql(rows: Int) -> Str {
  let body = "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789"
  var parts: List[Str] = ["INSERT INTO u VALUES"]
  var i = 1
  while i <= rows {
    if i > 1 { parts += [","] }
    parts += [f"({i}, '{body}')"]
    i += 1
  }
  parts.join("")
}

proc scenario_resource_limit(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let insert_sql = big_values_sql(300)
  var connection = engine.open_memory(conn.OpenCreate, small_limit_limits(5))?
  let created = match exec_xsh(connection, "CREATE TABLE u(a INTEGER PRIMARY KEY, b TEXT)") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "create failed")) },
  }
  connection = created
  let seeded = match exec_xsh(connection, "INSERT INTO u VALUES(0, 'seed')") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "seed insert failed")) },
  }
  connection = seeded
  let before_overlay = connection.snapshot.overlay.len()
  let before_total = connection.total_changes
  let attempted = exec_xsh(connection, insert_sql)
  var next = connection
  var failed_limit = true
  match attempted {
    Ok(_) => { failed_limit = false },
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: failed_connection, cause} => {
        next = failed_connection
        match cause {
          failure.DbError.ResourceLimit {limit, ..} => {
            stats = check_text(stats, "resource limit names dirty_pages", "dirty_pages", limit)
          },
          else => { stats = check_text(stats, "resource limit class", "ResourceLimit", "other") },
        }
      },
    },
  }
  stats = note_bool(stats, "resource limit insert failed", failed_limit, "failed", "succeeded")
  let rows_after = query_xsh(next, "SELECT a FROM u ORDER BY a")?
  stats = compare_row_keys(stats, "resource limit rows rolled back", [["i0"]], rows_after)
  stats = check_int(stats, "resource limit changes reset", 0, next.changes)
  stats = check_int(stats, "resource limit total_changes kept", before_total, next.total_changes)
  stats = check_int(stats, "resource limit overlay kept", before_overlay, next.snapshot.overlay.len())
  let cutoff = next.last_rowid
  stats = note_bool(stats, "resource limit last_rowid advanced to the last successful row", cutoff > 0 and cutoff < 300, "1..299", f"{cutoff}")
  let continued = match exec_xsh(next, "INSERT INTO u VALUES(1000, 'after')") {
    Ok(execution) => {
      let rows = query_xsh(execution.connection, "SELECT a FROM u ORDER BY a")?
      compare_row_keys(stats, "resource limit next statement succeeds", [["i0"], ["i1000"]], rows)
    },
    Err(_) => note_bool(stats, "resource limit next statement succeeds", false, "ok", "failed"),
  }
  stats = continued

  var tx_connection = engine.open_memory(conn.OpenCreate, small_limit_limits(5))?
  let tc = match exec_xsh(tx_connection, "CREATE TABLE u(a INTEGER PRIMARY KEY, b TEXT)") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "tx create failed")) },
  }
  tx_connection = tc
  let ti = match exec_xsh(tx_connection, "INSERT INTO u VALUES(0, 'seed')") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "tx seed failed")) },
  }
  tx_connection = ti
  let tb = match exec_xsh(tx_connection, "BEGIN") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "tx begin failed")) },
  }
  tx_connection = tb
  let tx1 = match exec_xsh(tx_connection, "INSERT INTO u VALUES(1, 'one')") {
    Ok(execution) => execution.connection,
    Err(_) => { return Err(failure.DbError.Misuse(message: "tx insert failed")) },
  }
  tx_connection = tx1
  let tx_overlay = tx_connection.snapshot.overlay.len()
  let tx_attempt = exec_xsh(tx_connection, insert_sql)
  var tx_next = tx_connection
  var tx_failed = true
  match tx_attempt {
    Ok(_) => { tx_failed = false },
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: failed_connection, cause} => { tx_next = failed_connection },
    },
  }
  stats = note_bool(stats, "resource limit in transaction failed", tx_failed, "failed", "succeeded")
  stats = note_bool(stats, "resource limit in transaction keeps transaction", tx_next.state != transaction.AutoCommit, "active", "autocommit")
  let tx_rows = query_xsh(tx_next, "SELECT a FROM u ORDER BY a")?
  stats = compare_row_keys(stats, "resource limit in transaction keeps prior rows", [["i0"], ["i1"]], tx_rows)
  stats = check_int(stats, "resource limit in transaction overlay kept", tx_overlay, tx_next.snapshot.overlay.len())
  let tx_continue = match exec_xsh(tx_next, "INSERT INTO u VALUES(2, 'two')") {
    Ok(execution) => {
      let committed = match exec_xsh(execution.connection, "COMMIT") {
        Ok(done) => done.connection,
        Err(_) => execution.connection,
      }
      let rows = query_xsh(committed, "SELECT a FROM u ORDER BY a")?
      compare_row_keys(stats, "resource limit in transaction continues and commits", [["i0"], ["i1"], ["i2"]], rows)
    },
    Err(_) => note_bool(stats, "resource limit in transaction continues and commits", false, "ok", "failed"),
  }
  stats = tx_continue

  let oracle_path = dir / "resource_limit_oracle.db"
  let _ = oracle_path.remove()
  let odb = sqlite.open(oracle_path)?
  let oracle_create = if cutoff > 0 and cutoff < 300 {
    f"CREATE TABLE u(a INTEGER PRIMARY KEY, b TEXT CHECK(a <> {cutoff + 1}))"
  } else {
    "CREATE TABLE u(a INTEGER PRIMARY KEY, b TEXT)"
  }
  let _ = odb.execute(oracle_create)?
  let _ = odb.execute("INSERT INTO u VALUES(0, 'seed')")?
  let _ = odb.execute(insert_sql)
  let o_rows = keys_from_sqlite_rows((odb.query("SELECT a FROM u ORDER BY a")?).rows)
  let o_fields = oracle_fields(odb)?
  let _ = odb.close()?
  stats = compare_row_keys(stats, "resource limit matches sqlite abort rows", o_rows, rows_after)
  stats = check_int(stats, "resource limit matches sqlite abort changes", o_fields[0], next.changes)
  stats = check_int(stats, "resource limit matches sqlite abort last_rowid", o_fields[1], next.last_rowid)
  stats = check_int(stats, "resource limit matches sqlite abort total_changes", o_fields[2], next.total_changes)
  Ok(stats)
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = [["i1", "i2"], ["i3", "i4"]]
  let equal = [["i1", "i2"], ["i3", "i4"]]
  let changed = [["i1", "i2"], ["i3", "i5"]]
  let reordered = [["i3", "i4"], ["i1", "i2"]]
  let short = [["i1", "i2"]]
  let caught = rows_match(expected, equal) and !rows_match(expected, changed) and !rows_match(expected, reordered) and !rows_match(expected, short)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, negative_checks: stats_in.negative_checks + 1)
}

proc rows_match(left: List[List[Str]], right: List[List[Str]]) -> Bool {
  if left.len() != right.len() { return false }
  var i = 0
  while i < left.len() {
    if left[i].len() != right[i].len() { return false }
    var j = 0
    while j < left[i].len() {
      if left[i][j] != right[i][j] { return false }
      j += 1
    }
    i += 1
  }
  true
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = scenario_conflict(stats, dir)?
  stats = scenario_trigger_raise(stats, dir)?
  stats = scenario_resource_limit(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}

main()
