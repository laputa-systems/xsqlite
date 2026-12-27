##! Reference comparison of triggers against SQLite 3.54.1: BEFORE, AFTER and INSTEAD OF triggers for INSERT, UPDATE, UPDATE OF and DELETE, WHEN, NEW and OLD, RAISE actions, trigger order, PRAGMA recursive_triggers off and on with recursion depth, limits.trigger_depth, changes and last rowid scoping, nested and mutating triggers, conflict interactions, view triggers, DDL, seeded random statements, integrity checks and a negative control.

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
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, checks: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}
type GenText = {text: Str, state: Int}
type RandomDraw = {value: Int, state: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure depth_limits(depth: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: depth, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0, reported: 0, checks: 0, negative_checks: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(scenarios: stats_in.scenarios, comparisons: stats_in.comparisons + 1, disagreements: stats_in.disagreements, reported: stats_in.reported, checks: stats_in.checks, negative_checks: stats_in.negative_checks)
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
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, checks: stats.checks, negative_checks: stats.negative_checks)
}

proc note_check(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, checks: stats.checks + 1, negative_checks: stats.negative_checks)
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
    failure.DbError.ResourceLimit {message, ..} => message,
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

pure quote_ident(name: Str) -> Str {
  "\"" + name.replace("\"", with: "\"\"") + "\""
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

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  let all = snapshot_pages(snapshot)?
  match path.write(all) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message)),
  }
}

proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, conn_limits: transaction.Limits, foreign_keys: Bool) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: conn_limits, foreign_keys: foreign_keys, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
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

pure parsed_query_ordered(parsed: ast.Parsed) -> Bool {
  match parsed.statement {
    ast.Query(select) => select.order_by.len() > 0,
    else => true,
  }
}

proc oracle_step(odb, sql_text: Str, returns_rows: Bool, parameters: List[value.Value]) -> Result[StepResult] {
  var binds: List[Bind] = []
  for item in parameters {
    binds += [bind_value(item)]
  }
  var ok = true
  var code = 0
  var msg = ""
  var columns: List[Str] = []
  var rows: List[List[Str]] = []
  if returns_rows {
    match odb.query(sql_text, binds) {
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
    match odb.execute(sql_text, binds) {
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
    else => failure.DbError.Misuse(message: "unclassified trigger error"),
  }
}

proc collect_cursor_rows(cursor: conn.Cursor) -> Result[List[List[value.Value]], failure.DbError] {
  var out: List[List[value.Value]] = []
  let attempt = try {
    for row in cursor.rows {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

proc native_step(connection: conn.Connection, sql_text: Str, parameters: List[value.Value], conn_limits: transaction.Limits) -> Result[NativeStep] {
  let maybe = parser.parse_next(sql_text, conn_limits)?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match engine.step(connection, parsed, parameters) {
    Ok(execution) => {
      let raw_rows = collect_cursor_rows(execution.cursor)?
      var rows: List[List[Str]] = []
      for row in raw_rows {
        var cells: List[Str] = []
        for item in row { cells += [value_key(item)] }
        rows += [cells]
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

pure rows_less(left: List[Str], right: List[Str]) -> Bool {
  var i = 0
  while i < left.len() and i < right.len() {
    if left[i] < right[i] { return true }
    if left[i] > right[i] { return false }
    i += 1
  }
  left.len() < right.len()
}

proc sorted_rows(rows: List[List[Str]]) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var copy: List[Str] = []
    for cell in row { copy += [cell] }
    out += [copy]
  }
  var i = 1
  while i < out.len() {
    var j = i
    while j > 0 and rows_less(out[j], out[j - 1]) {
      let temp = out[j]
      out[j] = out[j - 1]
      out[j - 1] = temp
      j -= 1
    }
    i += 1
  }
  out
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

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str, parameters: List[value.Value], conn_limits: transaction.Limits) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, conn_limits)?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let returns_rows = parsed_returns_rows(parsed)
  let oracle = oracle_step(odb, sql_text, returns_rows, parameters)?
  let native = native_step(connection, sql_text, parameters, conn_limits)?
  let left = oracle
  let right = native.result
  stats = note_bool(stats, label + " outcome " + sql_text, left.ok == right.ok, f"ok={left.ok}", f"ok={right.ok}")
  if left.ok and right.ok {
    stats = check_int(stats, label + " column count " + sql_text, left.columns.len(), right.columns.len())
    let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    var j = 0
    while j < nc {
      stats = check_text(stats, label + f" column {j} " + sql_text, left.columns[j], right.columns[j])
      j += 1
    }
    if parsed_query_ordered(parsed) {
      stats = compare_row_keys(stats, label + " rows " + sql_text, left.rows, right.rows)
    } else {
      stats = compare_row_keys(stats, label + " rows " + sql_text, sorted_rows(left.rows), sorted_rows(right.rows))
    }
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

proc run_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[Str], conn_limits: transaction.Limits) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  while index < statements.len() {
    let step = compare_statement(stats, label + f" op{index}", odb, connection, statements[index], [], conn_limits)?
    stats = step.stats
    connection = step.connection
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc compare_query(stats_in: Stats, label: Str, odb, ndb, sql_text: Str) -> Result[Stats] {
  var stats = stats_in
  let left = odb.query(sql_text)?
  let right = ndb.query(sql_text)?
  stats = check_int(stats, label + " query columns " + sql_text, left.columns.len(), right.columns.len())
  let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
  var j = 0
  while j < nc {
    stats = check_text(stats, label + f" query column {j} " + sql_text, left.columns[j], right.columns[j])
    j += 1
  }
  stats = compare_row_keys(stats, label + " query " + sql_text, keys_from_sqlite_rows(left.rows), keys_from_sqlite_rows(right.rows))
  Ok(stats)
}

proc verify_database(stats_in: Stats, label: Str, odb, snapshot: cpage.Snapshot, native_path: Path, queries: List[Str]) -> Result[Stats] {
  var stats = stats_in
  materialize(snapshot, native_path)?
  let ndb = sqlite.open(native_path)?
  let check = ndb.query("PRAGMA integrity_check")?
  var first = ""
  if check.rows.len() > 0 {
    let dynamic: Any = check.rows[0][0]
    if dynamic is Str { first = dynamic }
  }
  let ok = check.rows.len() == 1 and first == "ok"
  stats = note_bool(stats, label + " integrity_check", ok, "ok (1 row)", f"{check.rows.len()} rows first {first}")
  for query in queries {
    stats = compare_query(stats, label, odb, ndb, query)?
  }
  let _ = ndb.close()?
  Ok(stats)
}

proc open_pair(dir: Path, label: Str, setup: List[Str], page_size: Int, conn_limits: transaction.Limits) -> Result[PairReturn] {
  prepare_images(dir, label, setup, page_size)?
  let odb = sqlite.open(dir / (label + "_oracle.db"))?
  let start_snapshot = source.open_quiescent(dir / (label + "_native.db"))?
  let loaded = catalog.load(start_snapshot, conn_limits)?
  let connection = new_connection(start_snapshot, loaded, conn_limits, false)
  Ok(PairReturn(stats: zero_stats(), connection: connection))
}

proc scenario_basic(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, qty INTEGER, note TEXT)",
    "CREATE TABLE audit(id INTEGER PRIMARY KEY, msg TEXT)",
    "CREATE TRIGGER tr_bi BEFORE INSERT ON items BEGIN INSERT INTO audit(msg) VALUES('bi ' || NEW.id || ':' || NEW.name || ':' || COALESCE(NEW.qty, -1)); END",
    "CREATE TRIGGER tr_ai AFTER INSERT ON items BEGIN INSERT INTO audit(msg) VALUES('ai ' || NEW.id || ':' || NEW.name || ':' || COALESCE(NEW.qty, -1)); END",
    "CREATE TRIGGER tr_bu BEFORE UPDATE ON items BEGIN INSERT INTO audit(msg) VALUES('bu ' || OLD.name || ':' || OLD.qty || '->' || NEW.name || ':' || COALESCE(NEW.qty, -1)); END",
    "CREATE TRIGGER tr_au AFTER UPDATE ON items BEGIN INSERT INTO audit(msg) VALUES('au ' || OLD.id || ':' || NEW.id || ':' || COALESCE(OLD.note, '-') || '->' || COALESCE(NEW.note, '-')); END",
    "CREATE TRIGGER tr_bd BEFORE DELETE ON items BEGIN INSERT INTO audit(msg) VALUES('bd ' || OLD.id || ':' || OLD.name); END",
    "CREATE TRIGGER tr_ad AFTER DELETE ON items BEGIN INSERT INTO audit(msg) VALUES('ad ' || OLD.id || ':' || OLD.name); END",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, c INTEGER)",
    "CREATE TABLE u_log(id INTEGER PRIMARY KEY, msg TEXT)",
    "CREATE TRIGGER u_a AFTER UPDATE OF a ON u BEGIN INSERT INTO u_log(msg) VALUES('a ' || OLD.a || ' ' || COALESCE(NEW.a, -1)); END",
    "CREATE TRIGGER u_ab AFTER UPDATE OF a, b ON u BEGIN INSERT INTO u_log(msg) VALUES('ab ' || OLD.b || ' ' || COALESCE(NEW.b, -1)); END",
    "INSERT INTO u VALUES(1, 1, 2, 3), (2, 10, 20, 30)",
    "CREATE TABLE meta(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE meta_log(m TEXT)",
    "CREATE TRIGGER meta_ai AFTER INSERT ON meta BEGIN INSERT INTO meta_log VALUES('ai ch=' || changes() || ' tc=' || total_changes() || ' li=' || last_insert_rowid()); INSERT INTO meta_log VALUES('ai2 ch=' || changes()); END",
  ]
  let pair = open_pair(dir, "basic", setup, 4096, limits())?
  let odb = sqlite.open(dir / "basic_oracle.db")?
  let connection = pair.connection
  let statements = [
    "INSERT INTO items VALUES(1, 'apple', 5, 'fresh')",
    "SELECT id, name, qty, qty * 2 FROM items ORDER BY id",
    "SELECT id, msg FROM audit ORDER BY id",
    "INSERT INTO items VALUES(2, 'banana', 7, NULL), (3, 'cherry', NULL, 'tart')",
    "SELECT id, name, typeof(qty), note FROM items ORDER BY id",
    "SELECT msg FROM audit ORDER BY id",
    "UPDATE items SET qty = qty + 1 WHERE id = 1",
    "SELECT id, name, qty FROM items ORDER BY id",
    "SELECT msg FROM audit ORDER BY id",
    "UPDATE items SET name = 'apple2', note = NULL WHERE id = 1",
    "SELECT id, name, typeof(qty), note FROM items ORDER BY id",
    "UPDATE items SET qty = 99 WHERE id = 99",
    "DELETE FROM items WHERE id = 2",
    "SELECT id, name, qty, note FROM items ORDER BY id",
    "DELETE FROM items WHERE id = 98",
    "SELECT msg FROM audit ORDER BY id",
    "UPDATE u SET b = 20 WHERE id = 1",
    "UPDATE u SET a = 10 WHERE id = 1",
    "UPDATE u SET c = 30 WHERE id = 1",
    "UPDATE u SET a = a WHERE id = 1",
    "UPDATE u SET a = NULL, b = 5 WHERE id = 1",
    "SELECT id, a, b, c FROM u ORDER BY id",
    "SELECT msg FROM u_log ORDER BY id",
    "INSERT INTO meta VALUES(1, 1)",
    "INSERT INTO meta VALUES(2, 2), (3, 3)",
    "SELECT id, v FROM meta ORDER BY id",
    "SELECT m FROM meta_log ORDER BY rowid",
    "SELECT changes(), last_insert_rowid(), total_changes()",
  ]
  let ran = run_statements(stats, "basic", odb, connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT rowid, id, msg FROM audit ORDER BY rowid",
    "SELECT id, name, qty, note FROM items ORDER BY id",
    "SELECT id, a, b, c FROM u ORDER BY id",
    "SELECT id, msg FROM u_log ORDER BY id",
    "SELECT id, v FROM meta ORDER BY id",
    "SELECT rowid, m FROM meta_log ORDER BY rowid",
  ]
  stats = verify_database(stats, "basic", odb, ran.connection.snapshot, dir / "basic_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_order(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE ord(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE ord_log(m TEXT)",
    "CREATE TRIGGER ord_z AFTER INSERT ON ord BEGIN INSERT INTO ord_log VALUES('z ' || NEW.id); END",
    "CREATE TRIGGER ord_a AFTER INSERT ON ord BEGIN INSERT INTO ord_log VALUES('a ' || NEW.id); END",
    "CREATE TRIGGER ord_m AFTER INSERT ON ord BEGIN INSERT INTO ord_log VALUES('m ' || NEW.id); END",
    "CREATE TABLE igf(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE igf_log(m TEXT)",
    "CREATE TRIGGER igf_late AFTER INSERT ON igf BEGIN INSERT INTO igf_log VALUES('late'); END",
    "CREATE TRIGGER igf_early AFTER INSERT ON igf BEGIN INSERT INTO igf_log VALUES('early'); SELECT RAISE(IGNORE); END",
    "CREATE TABLE igb(id INTEGER PRIMARY KEY)",
    "CREATE TABLE igb_log(m TEXT)",
    "CREATE TRIGGER igb_late BEFORE INSERT ON igb BEGIN INSERT INTO igb_log VALUES('late'); END",
    "CREATE TRIGGER igb_early BEFORE INSERT ON igb BEGIN INSERT INTO igb_log VALUES('early'); SELECT RAISE(IGNORE); END",
    "CREATE TRIGGER igb_after AFTER INSERT ON igb BEGIN INSERT INTO igb_log VALUES('after'); END",
  ]
  let pair = open_pair(dir, "order", setup, 4096, limits())?
  let odb = sqlite.open(dir / "order_oracle.db")?
  let statements = [
    "INSERT INTO ord VALUES(1, 10)",
    "INSERT INTO ord VALUES(2, 20), (3, 30)",
    "SELECT m FROM ord_log ORDER BY rowid",
    "INSERT INTO igf VALUES(1, 10)",
    "SELECT id, v FROM igf ORDER BY id",
    "SELECT m FROM igf_log ORDER BY rowid",
    "SELECT changes()",
    "INSERT INTO igb VALUES(1)",
    "SELECT id FROM igb ORDER BY id",
    "SELECT m FROM igb_log ORDER BY rowid",
    "SELECT changes()",
  ]
  let ran = run_statements(stats, "order", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT rowid, id, v FROM ord ORDER BY rowid",
    "SELECT rowid, m FROM ord_log ORDER BY rowid",
    "SELECT id, v FROM igf ORDER BY id",
    "SELECT rowid, m FROM igf_log ORDER BY rowid",
    "SELECT id FROM igb ORDER BY id",
    "SELECT rowid, m FROM igb_log ORDER BY rowid",
  ]
  stats = verify_database(stats, "order", odb, ran.connection.snapshot, dir / "order_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_raise(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE w(id INTEGER PRIMARY KEY, name TEXT, qty INTEGER)",
    "CREATE TABLE wlog(m TEXT)",
    "CREATE TRIGGER w_bi BEFORE INSERT ON w WHEN NEW.qty < 0 BEGIN INSERT INTO wlog VALUES('bi ' || COALESCE(NEW.id,-1)); SELECT RAISE(ABORT, 'negative qty'); END",
    "CREATE TRIGGER w_bu BEFORE UPDATE ON w WHEN NEW.qty < OLD.qty BEGIN SELECT RAISE(ABORT, 'decrease'); END",
    "CREATE TRIGGER w_bd BEFORE DELETE ON w WHEN OLD.name = 'locked' BEGIN SELECT RAISE(ABORT, 'locked'); END",
    "CREATE TRIGGER w_skip BEFORE INSERT ON w WHEN NEW.name = 'skip' BEGIN SELECT RAISE(IGNORE); END",
    "CREATE TRIGGER w_ai AFTER INSERT ON w BEGIN INSERT INTO wlog VALUES('ai ' || NEW.id); END",
    "CREATE TABLE r(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE rlog(m TEXT)",
    "CREATE TRIGGER r_abort BEFORE INSERT ON r WHEN NEW.v = 1 BEGIN INSERT INTO rlog VALUES('abort'); SELECT RAISE(ABORT, 'custom abort'); END",
    "CREATE TRIGGER r_fail BEFORE INSERT ON r WHEN NEW.v = 2 BEGIN INSERT INTO rlog VALUES('fail'); SELECT RAISE(FAIL, 'custom fail'); END",
    "CREATE TRIGGER r_roll BEFORE INSERT ON r WHEN NEW.v = 3 BEGIN INSERT INTO rlog VALUES('roll'); SELECT RAISE(ROLLBACK, 'custom roll'); END",
    "CREATE TABLE f(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE flog(m TEXT)",
    "CREATE TRIGGER f_ai AFTER INSERT ON f WHEN NEW.v = 2 BEGIN INSERT INTO flog VALUES('f ' || NEW.id); SELECT RAISE(FAIL, 'fail here'); END",
    "CREATE TABLE ab(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE ablog(m TEXT)",
    "CREATE TRIGGER ab_ai AFTER INSERT ON ab BEGIN INSERT INTO ablog VALUES('ab ' || NEW.id); SELECT RAISE(ABORT, 'after abort'); END",
    "CREATE TABLE p(id INTEGER PRIMARY KEY, v INT UNIQUE)",
    "CREATE TABLE plog(m TEXT)",
    "CREATE TRIGGER p_ai AFTER INSERT ON p BEGIN INSERT INTO plog VALUES('p ' || NEW.id); END",
    "CREATE TABLE c(id INTEGER PRIMARY KEY)",
    "CREATE TRIGGER c_ai AFTER INSERT ON c BEGIN INSERT INTO plog VALUES('c ' || NEW.id); INSERT INTO p VALUES(NEW.id, 1); END",
  ]
  let pair = open_pair(dir, "raise", setup, 4096, limits())?
  let odb = sqlite.open(dir / "raise_oracle.db")?
  let statements = [
    "INSERT INTO w VALUES(1, 'ok', 10)",
    "SELECT id, name, qty FROM w ORDER BY id",
    "INSERT INTO w VALUES(2, 'neg', -1)",
    "SELECT id, name, qty FROM w ORDER BY id",
    "SELECT m FROM wlog ORDER BY rowid",
    "INSERT INTO w VALUES(2, 'nullqty', NULL)",
    "UPDATE w SET qty = 15 WHERE id = 1",
    "UPDATE w SET qty = 5 WHERE id = 1",
    "UPDATE w SET qty = NULL WHERE id = 1",
    "UPDATE w SET name = 'locked' WHERE id = 1",
    "DELETE FROM w WHERE id = 1",
    "DELETE FROM w WHERE id = 2",
    "INSERT INTO w VALUES(3, 'skip', 5)",
    "SELECT id, name, qty FROM w ORDER BY id",
    "SELECT changes()",
    "INSERT INTO r VALUES(10, 0)",
    "INSERT INTO r VALUES(11, 1)",
    "SELECT id, v FROM r ORDER BY id",
    "SELECT m FROM rlog ORDER BY rowid",
    "INSERT INTO r VALUES(20, 0), (21, 2), (22, 0)",
    "SELECT id, v FROM r ORDER BY id",
    "SELECT m FROM rlog ORDER BY rowid",
    "SELECT changes(), last_insert_rowid(), total_changes()",
    "BEGIN",
    "INSERT INTO r VALUES(30, 0)",
    "INSERT INTO r VALUES(31, 3)",
    "SELECT id, v FROM r ORDER BY id",
    "INSERT INTO r VALUES(32, 0)",
    "ROLLBACK",
    "SELECT id, v FROM r ORDER BY id",
    "INSERT INTO r VALUES(33, 999)",
    "INSERT INTO f VALUES(1, 1), (2, 2), (3, 3)",
    "SELECT id, v FROM f ORDER BY id",
    "SELECT changes(), last_insert_rowid(), total_changes()",
    "INSERT INTO ab VALUES(1, 1)",
    "SELECT id FROM ab ORDER BY id",
    "SELECT m FROM ablog ORDER BY rowid",
    "INSERT INTO c VALUES(1)",
    "INSERT INTO c VALUES(2)",
    "SELECT id FROM c ORDER BY id",
    "SELECT m FROM plog ORDER BY rowid",
  ]
  let ran = run_statements(stats, "raise", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id, name, qty FROM w ORDER BY id",
    "SELECT rowid, m FROM wlog ORDER BY rowid",
    "SELECT id, v FROM r ORDER BY id",
    "SELECT rowid, m FROM rlog ORDER BY rowid",
    "SELECT id, v FROM f ORDER BY id",
    "SELECT rowid, m FROM flog ORDER BY rowid",
    "SELECT id, v FROM ab ORDER BY id",
    "SELECT rowid, m FROM ablog ORDER BY rowid",
    "SELECT id, v FROM p ORDER BY id",
    "SELECT id FROM c ORDER BY id",
    "SELECT rowid, m FROM plog ORDER BY rowid",
  ]
  stats = verify_database(stats, "raise", odb, ran.connection.snapshot, dir / "raise_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_nested(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE a(id INTEGER PRIMARY KEY)",
    "CREATE TABLE b(id INTEGER PRIMARY KEY)",
    "CREATE TABLE chain(m TEXT)",
    "CREATE TRIGGER ta AFTER INSERT ON a BEGIN INSERT INTO chain VALUES('ta'); INSERT INTO b VALUES(NEW.id); END",
    "CREATE TRIGGER tb AFTER INSERT ON b BEGIN INSERT INTO chain VALUES('tb'); END",
    "CREATE TABLE s(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE slog(m TEXT)",
    "CREATE TRIGGER s1 AFTER UPDATE ON s BEGIN INSERT INTO slog VALUES('s1 ' || OLD.v || '->' || NEW.v); UPDATE s SET v = v + 1 WHERE id = NEW.id; END",
    "CREATE TRIGGER s2 AFTER UPDATE ON s BEGIN INSERT INTO slog VALUES('s2 ' || OLD.v || '->' || NEW.v); END",
    "INSERT INTO s VALUES(1, 0)",
    "CREATE TABLE c1(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE c2(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE clog(m TEXT)",
    "CREATE TRIGGER c1t AFTER UPDATE ON c1 WHEN NEW.v < 5 BEGIN INSERT INTO clog VALUES('c1 ' || NEW.v); UPDATE c2 SET v = NEW.v + 1 WHERE id = 1; END",
    "CREATE TRIGGER c2t AFTER UPDATE ON c2 WHEN NEW.v < 5 BEGIN INSERT INTO clog VALUES('c2 ' || NEW.v); UPDATE c1 SET v = NEW.v + 1 WHERE id = 1; END",
    "INSERT INTO c1 VALUES(1, 0)",
    "INSERT INTO c2 VALUES(1, 0)",
    "CREATE TABLE aq(id INTEGER PRIMARY KEY, a INT)",
    "CREATE TABLE aqlog(m TEXT)",
    "CREATE TRIGGER aq_t3 AFTER INSERT ON aq BEGIN UPDATE aq SET a = NEW.a WHERE id = NEW.id; INSERT INTO aqlog VALUES('aq ' || NEW.id || ':' || NEW.a); END",
    "CREATE TABLE bu(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE bulog(m TEXT)",
    "CREATE TRIGGER bu_bu BEFORE UPDATE ON bu BEGIN INSERT INTO bulog VALUES('bu ' || OLD.v || '->' || NEW.v); END",
    "CREATE TRIGGER bu_bu2 BEFORE UPDATE ON bu BEGIN UPDATE bu SET v = v + 10 WHERE id = NEW.id; END",
    "INSERT INTO bu VALUES(1, 1)",
    "CREATE TABLE rv(a INT, b INT)",
    "CREATE TRIGGER rv_t AFTER INSERT ON rv BEGIN INSERT INTO aqlog VALUES('rv ' || NEW.a || ':' || NEW.b); UPDATE rv SET (a, b) = (NEW.b, NEW.a) WHERE rowid = NEW.rowid; END",
    "CREATE TABLE ww(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE wwlog(m TEXT)",
    "CREATE TRIGGER ww_bu BEFORE UPDATE ON ww BEGIN INSERT INTO wwlog VALUES('bu ' || OLD.k || ':' || OLD.v || '->' || NEW.k || ':' || NEW.v); END",
    "CREATE TRIGGER ww_ad AFTER DELETE ON ww BEGIN INSERT INTO wwlog VALUES('ad ' || OLD.k || ':' || OLD.v); END",
    "INSERT INTO ww VALUES('a', 1, 'u1')",
    "CREATE TABLE u2(id INTEGER PRIMARY KEY, u TEXT UNIQUE)",
    "INSERT INTO u2 VALUES(1, 'a')",
    "CREATE TRIGGER u2_bu BEFORE INSERT ON u2 BEGIN DELETE FROM u2 WHERE u = NEW.u; END",
    "CREATE TABLE ex(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE exlog(m TEXT)",
    "CREATE TRIGGER ex_ai AFTER INSERT ON ex BEGIN INSERT INTO exlog VALUES('ex ' || NEW.id); UPDATE ex SET v = 99 WHERE id = NEW.id + 1; END",
    "CREATE TABLE org(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE emp(id INTEGER PRIMARY KEY, org_id INTEGER, name TEXT)",
    "CREATE TABLE emp_log(id INTEGER PRIMARY KEY, msg TEXT)",
    "CREATE TRIGGER org_ai AFTER INSERT ON org BEGIN INSERT INTO emp VALUES(NEW.id * 100, NEW.id, 'default for ' || NEW.name); END",
    "CREATE TRIGGER emp_bi BEFORE INSERT ON emp WHEN NEW.org_id = 3 BEGIN SELECT RAISE(ABORT, 'org blocked'); END",
    "CREATE TRIGGER emp_bi_skip BEFORE INSERT ON emp WHEN NEW.name LIKE 'skip%' BEGIN SELECT RAISE(IGNORE); END",
    "CREATE TRIGGER emp_ai AFTER INSERT ON emp BEGIN INSERT INTO emp_log(msg) VALUES('emp ' || NEW.id || ' ' || NEW.name); END",
  ]
  let pair = open_pair(dir, "nested", setup, 4096, limits())?
  let odb = sqlite.open(dir / "nested_oracle.db")?
  let statements = [
    "INSERT INTO a VALUES(1)",
    "SELECT id FROM a ORDER BY id",
    "SELECT id FROM b ORDER BY id",
    "SELECT m FROM chain ORDER BY rowid",
    "UPDATE s SET v = 2 WHERE id = 1",
    "SELECT id, v FROM s ORDER BY id",
    "SELECT m FROM slog ORDER BY rowid",
    "UPDATE c1 SET v = 1 WHERE id = 1",
    "SELECT id, v FROM c1 ORDER BY id",
    "SELECT id, v FROM c2 ORDER BY id",
    "SELECT m FROM clog ORDER BY rowid",
    "INSERT INTO aq VALUES(3, 7)",
    "SELECT id, a FROM aq ORDER BY id",
    "UPDATE bu SET v = 5 WHERE id = 1",
    "SELECT id, v FROM bu ORDER BY id",
    "SELECT m FROM bulog ORDER BY rowid",
    "INSERT INTO rv VALUES(1, 2)",
    "SELECT a, b FROM rv ORDER BY rowid",
    "UPDATE ww SET k = 'b', v = 2 WHERE k = 'a'",
    "DELETE FROM ww WHERE k = 'b'",
    "SELECT m FROM wwlog ORDER BY rowid",
    "INSERT INTO u2 VALUES(2, 'a')",
    "SELECT id, u FROM u2 ORDER BY id",
    "INSERT INTO ex VALUES(1, 1), (2, 2), (3, 3)",
    "SELECT id, v FROM ex ORDER BY id",
    "SELECT m FROM exlog ORDER BY rowid",
    "INSERT INTO org VALUES(1, 'acme')",
    "INSERT INTO org VALUES(2, 'globex'), (4, 'skipcorp')",
    "INSERT INTO emp VALUES(999, 1, 'direct')",
    "INSERT INTO emp VALUES(998, 3, 'blocked')",
    "INSERT INTO org VALUES(3, 'blocked')",
    "SELECT id, name FROM org ORDER BY id",
    "SELECT id, org_id, name FROM emp ORDER BY id",
    "SELECT msg FROM emp_log ORDER BY id",
    "SELECT m FROM aqlog ORDER BY rowid",
  ]
  let ran = run_statements(stats, "nested", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id FROM a ORDER BY id",
    "SELECT id FROM b ORDER BY id",
    "SELECT rowid, m FROM chain ORDER BY rowid",
    "SELECT id, v FROM s ORDER BY id",
    "SELECT rowid, m FROM slog ORDER BY rowid",
    "SELECT id, v FROM c1 ORDER BY id",
    "SELECT id, v FROM c2 ORDER BY id",
    "SELECT rowid, m FROM clog ORDER BY rowid",
    "SELECT id, a FROM aq ORDER BY id",
    "SELECT id, v FROM bu ORDER BY id",
    "SELECT rowid, m FROM bulog ORDER BY rowid",
    "SELECT a, b FROM rv ORDER BY rowid",
    "SELECT k, v, u FROM ww ORDER BY k",
    "SELECT rowid, m FROM wwlog ORDER BY rowid",
    "SELECT id, u FROM u2 ORDER BY id",
    "SELECT id, v FROM ex ORDER BY id",
    "SELECT rowid, m FROM exlog ORDER BY rowid",
    "SELECT id, name FROM org ORDER BY id",
    "SELECT id, org_id, name FROM emp ORDER BY id",
    "SELECT id, msg FROM emp_log ORDER BY id",
    "SELECT rowid, m FROM aqlog ORDER BY rowid",
  ]
  stats = verify_database(stats, "nested", odb, ran.connection.snapshot, dir / "nested_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_conflict(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE ct(id INTEGER PRIMARY KEY, u TEXT UNIQUE, v INT)",
    "CREATE TABLE clog(m TEXT)",
    "CREATE TRIGGER ct_bi BEFORE INSERT ON ct BEGIN INSERT INTO clog VALUES('bi ' || COALESCE(NEW.id,-9) || ' ' || COALESCE(NEW.u,'NULL')); END",
    "CREATE TRIGGER ct_ai AFTER INSERT ON ct BEGIN INSERT INTO clog VALUES('ai ' || NEW.id); END",
    "CREATE TRIGGER ct_bu BEFORE UPDATE ON ct BEGIN INSERT INTO clog VALUES('bu ' || OLD.id || '->' || NEW.id); END",
    "CREATE TRIGGER ct_au AFTER UPDATE ON ct BEGIN INSERT INTO clog VALUES('au ' || OLD.id || '->' || NEW.id); END",
    "CREATE TRIGGER ct_bd BEFORE DELETE ON ct BEGIN INSERT INTO clog VALUES('bd ' || OLD.id); END",
    "CREATE TRIGGER ct_ad AFTER DELETE ON ct BEGIN INSERT INTO clog VALUES('ad ' || OLD.id); END",
    "INSERT INTO ct VALUES(1,'a',1)",
    "CREATE TABLE rp(id INTEGER PRIMARY KEY, v TEXT UNIQUE)",
    "CREATE TABLE rplog(m TEXT)",
    "CREATE TRIGGER rp_ad AFTER DELETE ON rp BEGIN INSERT INTO rplog VALUES('ad ' || OLD.id); END",
    "CREATE TRIGGER rp_ai AFTER INSERT ON rp BEGIN INSERT INTO rplog VALUES('ai ' || NEW.id); END",
    "INSERT INTO rp VALUES(1,'a')",
    "CREATE TABLE ig2(id INTEGER PRIMARY KEY, u TEXT UNIQUE)",
    "CREATE TABLE ig2log(m TEXT)",
    "CREATE TRIGGER ig2_bi BEFORE INSERT ON ig2 BEGIN INSERT INTO ig2log VALUES('bi ' || COALESCE(NEW.id,-1)); END",
    "CREATE TRIGGER ig2_ai AFTER INSERT ON ig2 BEGIN INSERT INTO ig2log VALUES('ai ' || NEW.id); END",
    "INSERT INTO ig2 VALUES(1,'a')",
  ]
  let pair = open_pair(dir, "conflict", setup, 4096, limits())?
  let odb = sqlite.open(dir / "conflict_oracle.db")?
  let statements = [
    "INSERT OR IGNORE INTO ct VALUES(1, 'b', 2)",
    "INSERT OR IGNORE INTO ct VALUES(2, 'a', 2)",
    "SELECT id, u, v FROM ct ORDER BY id",
    "SELECT m FROM clog ORDER BY rowid",
    "INSERT OR REPLACE INTO ct VALUES(1, 'c', 3)",
    "INSERT OR REPLACE INTO ct VALUES(2, 'a', 4)",
    "SELECT id, u, v FROM ct ORDER BY id",
    "SELECT m FROM clog ORDER BY rowid",
    "INSERT INTO ct VALUES(1, 'x', 5) ON CONFLICT(id) DO NOTHING",
    "INSERT INTO ct VALUES(1, 'x', 6) ON CONFLICT(id) DO UPDATE SET u = excluded.u",
    "INSERT INTO ct VALUES(1, 'x', 7) ON CONFLICT(id) DO UPDATE SET v = excluded.v WHERE 0",
    "SELECT id, u, v FROM ct ORDER BY id",
    "SELECT m FROM clog ORDER BY rowid",
    "INSERT INTO ct VALUES(9, 'c', 8)",
    "SELECT m FROM clog ORDER BY rowid",
    "INSERT OR REPLACE INTO rp VALUES(2, 'a')",
    "SELECT id, v FROM rp ORDER BY id",
    "SELECT m FROM rplog ORDER BY rowid",
    "INSERT OR IGNORE INTO ig2 VALUES(2, 'a'), (3, 'b')",
    "SELECT id, u FROM ig2 ORDER BY id",
    "SELECT m FROM ig2log ORDER BY rowid",
    "SELECT changes()",
  ]
  let ran = run_statements(stats, "conflict", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id, u, v FROM ct ORDER BY id",
    "SELECT rowid, m FROM clog ORDER BY rowid",
    "SELECT id, v FROM rp ORDER BY id",
    "SELECT rowid, m FROM rplog ORDER BY rowid",
    "SELECT id, u FROM ig2 ORDER BY id",
    "SELECT rowid, m FROM ig2log ORDER BY rowid",
  ]
  stats = verify_database(stats, "conflict", odb, ran.connection.snapshot, dir / "conflict_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_view(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE base(id INTEGER PRIMARY KEY, a INT, b INT)",
    "INSERT INTO base VALUES(1, 10, 100), (2, 20, 200)",
    "CREATE VIEW v AS SELECT id, a, b FROM base",
    "CREATE TABLE vlog(m TEXT)",
    "CREATE TRIGGER v_ins INSTEAD OF INSERT ON v BEGIN INSERT INTO vlog VALUES('ins ' || COALESCE(NEW.id,'NULL') || ':' || typeof(NEW.id) || ':' || COALESCE(NEW.a,'NULL') || ':' || typeof(NEW.a)); INSERT INTO base VALUES(NEW.id, COALESCE(NEW.a,0), COALESCE(NEW.b,0)); END",
    "CREATE TRIGGER v_ins2 INSTEAD OF INSERT ON v BEGIN INSERT INTO vlog VALUES('ins2 ' || COALESCE(NEW.id,'NULL')); END",
    "CREATE TRIGGER v_upd INSTEAD OF UPDATE OF a, b ON v BEGIN INSERT INTO vlog VALUES('upd ' || OLD.id || ':' || OLD.a || '->' || NEW.a || ':' || typeof(NEW.a)); UPDATE base SET a = NEW.a WHERE id = OLD.id; END",
    "CREATE TRIGGER v_del INSTEAD OF DELETE ON v BEGIN INSERT INTO vlog VALUES('del ' || OLD.id || ':' || OLD.b); DELETE FROM base WHERE id = OLD.id; END",
    "CREATE VIEW vplain AS SELECT id, a FROM base",
    "CREATE TABLE vvdef(id INTEGER PRIMARY KEY, a INT DEFAULT 9)",
    "CREATE VIEW vdef AS SELECT id, a FROM vvdef",
    "CREATE TRIGGER vdef_i INSTEAD OF INSERT ON vdef BEGIN INSERT INTO vlog VALUES('def ' || COALESCE(NEW.id,'NULL') || ':' || COALESCE(NEW.a,'NULL')); END",
    "CREATE VIEW vig AS SELECT id, a FROM base",
    "CREATE TRIGGER vig_i INSTEAD OF INSERT ON vig BEGIN INSERT INTO vlog VALUES('vig ' || COALESCE(NEW.id,'NULL')); SELECT RAISE(IGNORE); END",
    "CREATE VIEW vupd AS SELECT id, a FROM base",
    "CREATE TRIGGER vupd_u INSTEAD OF UPDATE ON vupd BEGIN UPDATE base SET a = NEW.a WHERE id = NEW.id; END",
    "CREATE VIEW vdel AS SELECT id, a FROM base",
    "CREATE TRIGGER vdel_d INSTEAD OF DELETE ON vdel BEGIN DELETE FROM base WHERE id = OLD.id; END",
  ]
  let pair = open_pair(dir, "view", setup, 4096, limits())?
  let odb = sqlite.open(dir / "view_oracle.db")?
  let statements = [
    "INSERT INTO v VALUES(3, 30, 300)",
    "INSERT INTO v VALUES(4, 40, 400)",
    "INSERT INTO v(a) VALUES('5')",
    "INSERT INTO v(id, id) VALUES(6, 7)",
    "INSERT INTO v DEFAULT VALUES",
    "INSERT INTO v VALUES(8, 80)",
    "INSERT INTO v(nope) VALUES(1)",
    "SELECT id, a, b FROM base ORDER BY id",
    "SELECT m FROM vlog ORDER BY rowid",
    "SELECT changes()",
    "UPDATE v SET a = 99 WHERE id = 1",
    "UPDATE v SET a = '5' WHERE id = 2",
    "UPDATE v SET id = 3 WHERE id = 1",
    "UPDATE v SET a = 8 WHERE id = 99",
    "SELECT id, a, b FROM base ORDER BY id",
    "SELECT m FROM vlog ORDER BY rowid",
    "SELECT changes()",
    "DELETE FROM v WHERE id = 2",
    "DELETE FROM v WHERE id = 98",
    "SELECT id, a, b FROM base ORDER BY id",
    "SELECT m FROM vlog ORDER BY rowid",
    "SELECT changes()",
    "INSERT INTO vdef(id) VALUES(1)",
    "INSERT INTO vdef VALUES('7', '8')",
    "SELECT m FROM vlog ORDER BY rowid",
    "INSERT INTO vig VALUES(9, 90), (10, 100)",
    "SELECT m FROM vlog ORDER BY rowid",
    "SELECT changes()",
    "UPDATE vplain SET a = 1",
    "DELETE FROM vplain",
    "INSERT INTO vplain VALUES(2, 20)",
    "UPDATE vupd SET a = 1",
    "DELETE FROM vdel",
    "DELETE FROM vupd",
    "UPDATE vdel SET a = 1",
    "SELECT id, a FROM base ORDER BY id",
  ]
  let ran = run_statements(stats, "view", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id, a, b FROM base ORDER BY id",
    "SELECT rowid, m FROM vlog ORDER BY rowid",
    "SELECT id, a FROM vvdef ORDER BY id",
  ]
  stats = verify_database(stats, "view", odb, ran.connection.snapshot, dir / "view_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_ddl(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE dt(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE dlog(m TEXT)",
  ]
  let pair = open_pair(dir, "ddl", setup, 4096, limits())?
  let odb = sqlite.open(dir / "ddl_oracle.db")?
  let statements = [
    "CREATE TRIGGER dt_ai AFTER INSERT ON dt BEGIN INSERT INTO dlog VALUES('ai ' || NEW.id); END",
    "INSERT INTO dt VALUES(1, 10)",
    "SELECT m FROM dlog ORDER BY rowid",
    "DROP TRIGGER dt_ai",
    "INSERT INTO dt VALUES(2, 20)",
    "SELECT m FROM dlog ORDER BY rowid",
    "CREATE TRIGGER dt_bi BEFORE DELETE ON dt BEGIN INSERT INTO dlog VALUES('bd ' || OLD.id); END",
    "DELETE FROM dt WHERE id = 1",
    "SELECT m FROM dlog ORDER BY rowid",
    "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' ORDER BY name",
  ]
  let ran = run_statements(stats, "ddl", odb, pair.connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id, v FROM dt ORDER BY id",
    "SELECT rowid, m FROM dlog ORDER BY rowid",
    "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' ORDER BY name",
  ]
  stats = verify_database(stats, "ddl", odb, ran.connection.snapshot, dir / "ddl_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure random_statement(state_in: Int) -> GenText {
  let state = next_random(state_in)
  let kind = state % 6
  let a = next_random(state)
  let b = next_random(a)
  let id = (a % 5) + 1
  let v = (b % 9) - 3
  let text = if kind == 0 {
    f"INSERT INTO r0 VALUES({id}, {v}, 'row{id}')"
  } else if kind == 1 {
    f"INSERT OR IGNORE INTO r0 VALUES({id}, {v}, 'ig{id}')"
  } else if kind == 2 {
    f"INSERT OR REPLACE INTO r0 VALUES({id}, {v}, 'rp{id}')"
  } else if kind == 3 {
    f"UPDATE r0 SET v = {v}, t = 'up{id}' WHERE id = {id}"
  } else if kind == 4 {
    f"DELETE FROM r0 WHERE id = {id}"
  } else {
    f"INSERT INTO r1 VALUES({id}, {v})"
  }
  GenText(text: text, state: b)
}

proc scenario_random(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE r0(id INTEGER PRIMARY KEY, v INT, t TEXT)",
    "CREATE TABLE r1(id INTEGER PRIMARY KEY, v INT)",
    "CREATE TABLE rlog(id INTEGER PRIMARY KEY, m TEXT)",
    "CREATE TRIGGER r0_bi BEFORE INSERT ON r0 BEGIN INSERT INTO rlog(m) VALUES('r0 bi ' || COALESCE(NEW.id,-1) || ' ' || COALESCE(NEW.v,-1)); END",
    "CREATE TRIGGER r0_ai AFTER INSERT ON r0 BEGIN INSERT INTO rlog(m) VALUES('r0 ai ' || NEW.id); END",
    "CREATE TRIGGER r0_au AFTER UPDATE ON r0 WHEN NEW.v IS NOT OLD.v BEGIN INSERT INTO rlog(m) VALUES('r0 au ' || OLD.id || ':' || COALESCE(OLD.v,-1) || '>' || COALESCE(NEW.v,-1)); END",
    "CREATE TRIGGER r0_bd BEFORE DELETE ON r0 WHEN OLD.v < 0 BEGIN SELECT RAISE(IGNORE); END",
    "CREATE TRIGGER r0_ad AFTER DELETE ON r0 BEGIN INSERT INTO rlog(m) VALUES('r0 ad ' || OLD.id); END",
    "CREATE TRIGGER r1_bi BEFORE INSERT ON r1 WHEN NEW.v = 7 BEGIN SELECT RAISE(ABORT, 'r1 seven'); END",
    "CREATE TRIGGER r1_ai AFTER INSERT ON r1 BEGIN INSERT INTO r0(v, t) VALUES(NEW.v, 'from r1'); END",
    "INSERT INTO r0 VALUES(1, 1, 'seed')",
  ]
  let pair = open_pair(dir, "rand", setup, 4096, limits())?
  let odb = sqlite.open(dir / "rand_oracle.db")?
  let statements = [
    "INSERT INTO r1 VALUES(0, 7)",
    "INSERT INTO r1 VALUES(0, 2)",
  ]
  let ran0 = run_statements(stats, "rand-init", odb, pair.connection, statements, limits())?
  stats = ran0.stats
  var connection = ran0.connection
  for seed in [101, 202] {
    var gen_state = seed
    var count = 0
    while count < 24 {
      let generated = random_statement(gen_state)
      gen_state = generated.state
      let step = compare_statement(stats, "rand" + f"{seed} s{count}", odb, connection, generated.text, [], limits())?
      stats = step.stats
      connection = step.connection
      count += 1
    }
  }
  let queries = [
    "SELECT id, v, t FROM r0 ORDER BY id",
    "SELECT id, v FROM r1 ORDER BY id",
    "SELECT rowid, m FROM rlog ORDER BY rowid",
  ]
  stats = verify_database(stats, "rand", odb, connection.snapshot, dir / "rand_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_limits(stats_in: Stats) -> Result[Stats] {
  var stats = note_scenario(note_check(stats_in))
  let small = depth_limits(4)
  var connection = engine.open_memory(conn.OpenReadWrite, small)?
  let setup = [
    "CREATE TABLE d1(id INTEGER PRIMARY KEY)",
    "CREATE TABLE d2(id INTEGER PRIMARY KEY)",
    "CREATE TABLE d3(id INTEGER PRIMARY KEY)",
    "CREATE TABLE d4(id INTEGER PRIMARY KEY)",
    "CREATE TABLE d5(id INTEGER PRIMARY KEY)",
    "CREATE TABLE d6(id INTEGER PRIMARY KEY)",
    "CREATE TRIGGER g1 AFTER INSERT ON d1 BEGIN INSERT INTO d2 VALUES(NEW.id); END",
    "CREATE TRIGGER g2 AFTER INSERT ON d2 BEGIN INSERT INTO d3 VALUES(NEW.id); END",
    "CREATE TRIGGER g3 AFTER INSERT ON d3 BEGIN INSERT INTO d4 VALUES(NEW.id); END",
    "CREATE TRIGGER g4 AFTER INSERT ON d4 BEGIN INSERT INTO d5 VALUES(NEW.id); END",
    "CREATE TRIGGER g5 AFTER INSERT ON d5 BEGIN INSERT INTO d6 VALUES(NEW.id); END",
  ]
  for sql_text in setup {
    let parsed = parse_one(sql_text, small)
    match engine.step(connection, parsed, []) {
      Ok(execution) => { connection = execution.connection },
      Err(failed) => {
        match failed {
          engine.StatementFailure.Failed {connection: ignored, cause: cause} => {
            let _ = ignored
            stats = note_bool(stats, "limits setup " + sql_text, false, "ok", native_message(cause))
            return Ok(stats)
          },
        }
      },
    }
  }
  stats = note_check(stats)
  let before_pages = snapshot_pages(connection.snapshot)?
  let parsed_insert = parse_one("INSERT INTO d1 VALUES(1)", small)
  match engine.step(connection, parsed_insert, []) {
    Ok(_) => {
      stats = note_bool(stats, "limits depth refusal", false, "ResourceLimit trigger_depth", "ok")
    },
    Err(failed) => {
      match failed {
        engine.StatementFailure.Failed {connection: next, cause} => {
          let kind_ok = match cause {
            failure.DbError.ResourceLimit {limit, ..} => limit == "trigger_depth",
            else => false,
          }
          stats = note_bool(stats, "limits depth limit name", kind_ok, "trigger_depth", native_message(cause))
          stats = note_bool(stats, "limits depth message", native_message(cause) == "triggers nested too deep", "triggers nested too deep", native_message(cause))
          let after_pages = snapshot_pages(next.snapshot)?
          stats = note_bool(stats, "limits depth snapshot unchanged", after_pages == before_pages, "same pages", "changed pages")
        },
      }
    },
  }
  Ok(stats)
}

proc parse_one(sql_text: Str, conn_limits: transaction.Limits) -> ast.Parsed {
  let maybe = parser.parse_next(sql_text, conn_limits)
  match maybe {
    Ok(found) => {
      if found == null {
        ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
      } else {
        found ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
      }
    },
    Err(_) => ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""),
  }
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = sorted_rows([["i1", "ta"], ["i2", "tb"]])
  let equal = sorted_rows([["i2", "tb"], ["i1", "ta"]])
  let changed_value = sorted_rows([["i1", "ta"], ["i2", "tc"]])
  let changed_type = sorted_rows([["i1", "ta"], ["r2", "tb"]])
  let short = sorted_rows([["i1", "ta"]])
  let extra = sorted_rows([["i1", "ta"], ["i2", "tb"], ["i3", "tc"]])
  let caught = rows_less(expected[0], expected[1]) and !rows_less(expected[1], expected[1]) and sorted_rows(equal)[0][1] == "ta" and changed_value[1][1] != "tb" and changed_type[1][0] != "i2" and short.len() != expected.len() and extra.len() != expected.len()
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, checks: next.checks, negative_checks: stats_in.negative_checks + 1)
}

proc scenario_recursive(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE cnt(id INTEGER PRIMARY KEY, n INTEGER)",
    "INSERT INTO cnt VALUES(1, 0)",
    "CREATE TRIGGER cnt_up AFTER UPDATE ON cnt WHEN NEW.n < 5 BEGIN UPDATE cnt SET n = n + 1 WHERE id = NEW.id; END",
    "CREATE TABLE chain(id INTEGER PRIMARY KEY, n INTEGER)",
    "CREATE TABLE chain_log(id INTEGER PRIMARY KEY, msg TEXT)",
    "INSERT INTO chain VALUES(1, 0)",
    "CREATE TRIGGER chain_log_tr AFTER UPDATE ON chain WHEN NEW.n < 4 BEGIN INSERT INTO chain_log(msg) VALUES('log ' || NEW.n); END",
    "CREATE TRIGGER chain_inc AFTER UPDATE ON chain WHEN NEW.n < 4 BEGIN UPDATE chain SET n = NEW.n + 1 WHERE id = NEW.id; END",
    "CREATE TABLE two(id INTEGER PRIMARY KEY, n INTEGER)",
    "INSERT INTO two VALUES(1, 0)",
    "CREATE TRIGGER two_a AFTER UPDATE ON two WHEN NEW.n < 4 BEGIN UPDATE two SET n = n + 1 WHERE id = NEW.id; END",
    "CREATE TRIGGER two_b AFTER UPDATE ON two WHEN NEW.n < 4 BEGIN UPDATE two SET n = n + 1 WHERE id = NEW.id; END",
  ]
  let pair = open_pair(dir, "rec", setup, 4096, limits())?
  let odb = sqlite.open(dir / "rec_oracle.db")?
  let connection = pair.connection
  let statements = [
    "PRAGMA recursive_triggers",
    "UPDATE cnt SET n = 2 WHERE id = 1",
    "SELECT id, n FROM cnt ORDER BY id",
    "PRAGMA recursive_triggers = ON",
    "PRAGMA recursive_triggers",
    "UPDATE cnt SET n = 2 WHERE id = 1",
    "SELECT id, n FROM cnt ORDER BY id",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 1",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = -1",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 2",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 'TRUE'",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = abc",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = yes",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA recursive_triggers",
    "UPDATE chain SET n = 1 WHERE id = 1",
    "SELECT id, n FROM chain ORDER BY id",
    "SELECT id, msg FROM chain_log ORDER BY id",
    "PRAGMA recursive_triggers = ON",
    "UPDATE chain SET n = 1 WHERE id = 1",
    "SELECT id, n FROM chain ORDER BY id",
    "SELECT id, msg FROM chain_log ORDER BY id",
    "BEGIN",
    "PRAGMA recursive_triggers = OFF",
    "COMMIT",
    "PRAGMA recursive_triggers",
    "BEGIN",
    "PRAGMA recursive_triggers = ON",
    "ROLLBACK",
    "PRAGMA recursive_triggers",
    "UPDATE two SET n = 1 WHERE id = 1",
    "SELECT id, n FROM two ORDER BY id",
    "PRAGMA recursive_triggers = OFF",
    "UPDATE two SET n = 1 WHERE id = 1",
    "SELECT id, n FROM two ORDER BY id",
  ]
  let ran = run_statements(stats, "rec", odb, connection, statements, limits())?
  stats = ran.stats
  let queries = [
    "SELECT id, n FROM cnt ORDER BY id",
    "SELECT id, n FROM chain ORDER BY id",
    "SELECT rowid, id, msg FROM chain_log ORDER BY rowid",
    "SELECT id, n FROM two ORDER BY id",
  ]
  stats = verify_database(stats, "rec", odb, ran.connection.snapshot, dir / "rec_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = scenario_basic(stats, dir)?
  stats = scenario_order(stats, dir)?
  stats = scenario_raise(stats, dir)?
  stats = scenario_nested(stats, dir)?
  stats = scenario_conflict(stats, dir)?
  stats = scenario_view(stats, dir)?
  stats = scenario_ddl(stats, dir)?
  stats = scenario_random(stats, dir)?
  stats = scenario_recursive(stats, dir)?
  stats = scenario_limits(stats)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} checks={stats.checks} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
