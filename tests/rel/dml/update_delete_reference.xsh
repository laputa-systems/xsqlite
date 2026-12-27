##! Reference comparison of UPDATE and DELETE with SQLite 3.54.1: fixed WHERE, assignments, row values, aliases, UPDATE FROM, primary key and rowid changes, RETURNING, WITHOUT ROWID, STRICT, constraints, indexes, refusals by name, snapshot preservation on failure, seeded random statements, and a negative control.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.api.engine as engine
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, refusals: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}
type RefusalReturn = {stats: Stats, connection: conn.Connection}
type TableSpec = {name: Str, without_rowid: Bool}
enum Prepared { PreparedUpdate(ast.Update), PreparedDelete(ast.Delete) }
type RefusalCase = {sql: Str, feature: Str, part: Str}
type ParamStmt = {sql: Str, parameters: List[value.Value]}
type GenText = {text: Str, state: Int}
type RandomTable = {name: Str, columns: List[Str], without_rowid: Bool, rowid: Bool}
type RandomDraw = {value: Int, state: Int, text: Str}

const RANDOM_LITERALS: List[Str] = [
  "NULL", "0", "1", "-1", "2", "3", "5", "-5", "1.5", "-0.5", "2.0", "9223372036854775807",
  "'1'", "'5'", "'5.5'", "'abc'", "'A'", "'a'", "'b'", "''", "x'00ff'", "x''", "true", "false",
]

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0, reported: 0, refusals: 0, negative_checks: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(scenarios: stats_in.scenarios, comparisons: stats_in.comparisons + 1, disagreements: stats_in.disagreements, reported: stats_in.reported, refusals: stats_in.refusals, negative_checks: stats_in.negative_checks)
  if !ok {
    stats.disagreements += 1
    if stats.reported < 32 {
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
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, refusals: stats.refusals, negative_checks: stats.negative_checks)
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

proc parse_prepared(sql_text: Str) -> Result[Prepared, failure.DbError] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "empty statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match parsed.statement {
    ast.UpdateRows(update) => Ok(PreparedUpdate(update)),
    ast.DeleteRows(deletion) => Ok(PreparedDelete(deletion)),
    else => Err(failure.DbError.Misuse(message: "not UPDATE or DELETE")),
  }
}

pure prepared_has_returning(prepared: Prepared) -> Bool {
  match prepared {
    PreparedUpdate(update) => update.returning.len() > 0,
    PreparedDelete(deletion) => deletion.returning.len() > 0,
  }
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

proc oracle_step(odb, sql_text: Str, has_returning: Bool, parameters: List[value.Value]) -> Result[StepResult] {
  var binds: List[Bind] = []
  for item in parameters {
    binds += [bind_value(item)]
  }
  if has_returning {
    match odb.query(sql_text, binds) {
      Ok(answer) => {
        let fields = oracle_fields(odb)?
        let rows = keys_from_sqlite_rows(answer.rows)
        Ok(StepResult(ok: true, code: 0, message: "", fields: fields, columns: answer.columns, rows: rows))
      },
      Err(error) => Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), fields: [], columns: [], rows: [])),
    }
  } else {
    match odb.execute(sql_text, binds) {
      Ok(_changed) => {
        let fields = oracle_fields(odb)?
        Ok(StepResult(ok: true, code: 0, message: "", fields: fields, columns: [], rows: []))
      },
      Err(error) => Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), fields: [], columns: [], rows: [])),
    }
  }
}

pure prepared_parsed(prepared: Prepared) -> ast.Parsed {
  match prepared {
    PreparedUpdate(update) => ast.Parsed(statement: ast.UpdateRows(update), text: "", parameter_names: [], tail: ""),
    PreparedDelete(deletion) => ast.Parsed(statement: ast.DeleteRows(deletion), text: "", parameter_names: [], tail: ""),
  }
}

proc statement_failure_cause(failed: engine.StatementFailure) -> failure.DbError {
  match failed {
    engine.StatementFailure.Failed {connection: _, cause} => cause,
  }
}

proc refusal_error(connection: conn.Connection, prepared: Prepared, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  match engine.step(connection, prepared_parsed(prepared), parameters) {
    Ok(execution) => Ok(execution),
    Err(failed) => Err(statement_failure_cause(failed)),
  }
}

proc native_step(connection: conn.Connection, prepared: Prepared, parameters: List[value.Value]) -> Result[NativeStep] {
  match engine.step(connection, prepared_parsed(prepared), parameters) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause: error} => {
        let code = failure.result_code(error).extended
        let result = StepResult(ok: false, code: code, message: native_message(error), fields: [], columns: [], rows: [])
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
      let result = StepResult(ok: true, code: 0, message: "", fields: [updated.changes, updated.last_rowid, updated.total_changes], columns: execution.cursor.columns, rows: rows)
      Ok(NativeStep(result: result, connection: updated))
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
    for cell in row {
      copy += [cell]
    }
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

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, saved_pages: Bytes, sql_text: Str, parameters: List[value.Value]) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let prepared = parse_prepared(sql_text)?
  let has_returning = prepared_has_returning(prepared)
  let oracle = oracle_step(odb, sql_text, has_returning, parameters)?
  let native = native_step(connection, prepared, parameters)?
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
    stats = compare_row_keys(stats, label + " rows " + sql_text, sorted_rows(left.rows), sorted_rows(right.rows))
    stats = check_int(stats, label + " fields count " + sql_text, left.fields.len(), right.fields.len())
    let nf = if left.fields.len() < right.fields.len() { left.fields.len() } else { right.fields.len() }
    var f = 0
    while f < nf {
      stats = check_int(stats, label + f" field {f} " + sql_text, left.fields[f], right.fields[f])
      f += 1
    }
  } else if !left.ok and !right.ok {
    stats = check_int(stats, label + " error code " + sql_text, left.code, right.code)
    stats = check_text(stats, label + " error message " + sql_text, left.message, right.message)
  }
  if !right.ok {
    let after_pages = snapshot_pages(connection.snapshot)?
    stats = note_bool(stats, label + " snapshot unchanged " + sql_text, after_pages == saved_pages, "same pages", "changed pages")
  }
  Ok(PairReturn(stats: stats, connection: native.connection))
}

proc count_refusal(stats_in: Stats) -> Stats {
  Stats(scenarios: stats_in.scenarios, comparisons: stats_in.comparisons, disagreements: stats_in.disagreements, reported: stats_in.reported, refusals: stats_in.refusals + 1, negative_checks: stats_in.negative_checks)
}

proc check_refusal(stats_in: Stats, label: Str, connection: conn.Connection, saved_pages: Bytes, sql_text: Str, feature: Str, message_part: Str) -> Result[RefusalReturn] {
  var stats = note_scenario(stats_in)
  let prepared = parse_prepared(sql_text)?
  match refusal_error(connection, prepared, []) {
    Err(error) => {
      match error {
        failure.DbError.Unsupported {feature: actual_feature, message} => {
          stats = check_text(stats, label + " feature " + sql_text, feature, actual_feature)
          stats = note_bool(stats, label + " message names clause " + sql_text, message.find(message_part) != null, message_part, message)
          stats = count_refusal(stats)
          let after_pages = snapshot_pages(connection.snapshot)?
          stats = note_bool(stats, label + " snapshot unchanged " + sql_text, after_pages == saved_pages, "same pages", "changed pages")
          Ok(RefusalReturn(stats: stats, connection: connection))
        },
        else => {
          stats = note_bool(stats, label + " refusal kind " + sql_text, false, "Unsupported " + feature, native_message(error))
          Ok(RefusalReturn(stats: stats, connection: connection))
        },
      }
    },
    Ok(_) => {
      stats = note_bool(stats, label + " refusal " + sql_text, false, "Unsupported " + feature, "succeeded")
      Ok(RefusalReturn(stats: stats, connection: connection))
    },
  }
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
  ndb.close()?
  Ok(stats)
}

pure quote_ident(name: Str) -> Str {
  "\"" + name.replace("\"", with: "\"\"") + "\""
}

proc table_queries(specs: List[TableSpec]) -> List[Str] {
  var out: List[Str] = []
  for spec in specs {
    let quoted = quote_ident(spec.name)
    if spec.without_rowid {
      out += ["SELECT * FROM " + quoted]
    } else {
      out += ["SELECT rowid, * FROM " + quoted + " ORDER BY rowid"]
    }
  }
  out
}

proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, foreign_keys: Bool) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: foreign_keys, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
}

proc prepare_images(dir: Path, label: Str, setup: List[Str], page_size: Int) -> Result[Unit] {
  let base_path = dir / (label + "_setup.db")
  let oracle_path = dir / (label + "_oracle.db")
  let native_path = dir / (label + "_native.db")
  let _ = base_path.remove()
  let _ = oracle_path.remove()
  let _ = native_path.remove()
  let maker = sqlite.open(base_path)?
  let _ = maker.execute(f"PRAGMA page_size = {page_size}")?
  for sql_text in setup {
    let _ = maker.execute(sql_text)?
  }
  maker.close()?
  let image = base_path.read_bytes()?
  let _ = oracle_path.write(image)?
  let _ = native_path.write(image)?
  Ok(())
}

proc run_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[Str]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var saved_pages = snapshot_pages(connection.snapshot)?
  var index = 0
  while index < statements.len() {
    let sql_text = statements[index]
    let step = compare_statement(stats, label + f" op{index}", odb, connection, saved_pages, sql_text, [])?
    stats = step.stats
    connection = step.connection
    saved_pages = snapshot_pages(connection.snapshot)?
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc run_param_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[ParamStmt]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var saved_pages = snapshot_pages(connection.snapshot)?
  var index = 0
  while index < statements.len() {
    let item = statements[index]
    let step = compare_statement(stats, label + f" p{index}", odb, connection, saved_pages, item.sql, item.parameters)?
    stats = step.stats
    connection = step.connection
    saved_pages = snapshot_pages(connection.snapshot)?
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc scenario_core(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, grp TEXT COLLATE NOCASE, qty INTEGER, note TEXT)",
    "CREATE INDEX t_grp ON t(grp)",
    "CREATE INDEX t_qty ON t(qty DESC, id)",
    "INSERT INTO t VALUES(1,'a',10,'one'),(2,'A',20,'two'),(3,'b',30,NULL),(4,'b',40,'four'),(5,'c',50,'five'),(6,NULL,NULL,'six')",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, name TEXT UNIQUE, v INT NOT NULL DEFAULT 0, r REAL, b BLOB)",
    "CREATE UNIQUE INDEX u_name_ci ON u(name COLLATE NOCASE)",
    "CREATE INDEX u_v ON u(v)",
    "INSERT INTO u VALUES(1,'alice',1,1.5,x'00ff'),(2,'bob',2,2.5,NULL),(3,'Carol',3,NULL,x''),(4,'dave',4,0.0,x'0102'),(5,NULL,5,-1.5,NULL)",
    "CREATE TABLE pk(id INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO pk VALUES(1,'a'),(2,'b'),(3,'c')",
    "CREATE TABLE dup_pk(id INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO dup_pk VALUES(1,'a'),(2,'b'),(3,'c')",
    "CREATE TABLE tret(id INTEGER PRIMARY KEY, v INT)",
    "INSERT INTO tret VALUES(1,1),(2,2),(3,3)",
    "CREATE TABLE r(x TEXT)",
    "INSERT INTO r(rowid, x) VALUES(5,'five'),(6,'six')",
    "CREATE TABLE sh(rowid TEXT, x INT)",
    "INSERT INTO sh(rowid, x) VALUES('r',1),('A',2)",
    "CREATE TABLE ipkrowid(id INTEGER PRIMARY KEY, rowid TEXT)",
    "INSERT INTO ipkrowid(id, rowid) VALUES(1,'a'),(2,'b')",
    "CREATE TABLE ck(id INTEGER PRIMARY KEY, a INT CHECK(a > 0), b INT, c INT, CHECK(b IS NULL OR b >= 0), CHECK(c IS NULL OR c <= 10))",
    "INSERT INTO ck VALUES(1,1,1,1),(2,2,NULL,2)",
    "CREATE TABLE ckorder(a INT CHECK(a > 0), b INT CHECK(b > 0), c INT, d INT, CHECK(c > 0), CHECK(d > 0))",
    "INSERT INTO ckorder VALUES(1,1,1,1)",
    "CREATE TABLE st(id INTEGER PRIMARY KEY, i INT, r REAL, t TEXT, b BLOB, a ANY, CHECK(i IS NULL OR i >= -10)) STRICT",
    "INSERT INTO st VALUES(1,1,1.5,'x',x'00','any'),(2,NULL,NULL,NULL,NULL,NULL)",
    "CREATE TABLE empty_t(a INT, b TEXT)",
    "CREATE TABLE desc_pk(a INTEGER PRIMARY KEY DESC, b TEXT)",
    "INSERT INTO desc_pk VALUES(5,'y'),(7,'z')",
    "CREATE TABLE defs(id INTEGER PRIMARY KEY, a INT DEFAULT 5, b TEXT DEFAULT 'd')",
    "INSERT INTO defs VALUES(1,10,'one'),(2,20,'two')",
    "CREATE VIEW v AS SELECT id, qty FROM t",
    "CREATE TABLE trg(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trg_ai AFTER INSERT ON trg BEGIN UPDATE trg SET x = x + 1 WHERE id = NEW.id; END",
    "INSERT INTO trg VALUES(1,10)",
  ]
  prepare_images(dir, "core", setup, 4096)?
  let odb = sqlite.open(dir / "core_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "core_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "UPDATE t SET qty = qty + 5 WHERE grp = 'a'",
    "UPDATE t SET qty = qty * 2, note = NULL WHERE id = 3",
    "UPDATE t SET grp = note, note = grp WHERE id = 4",
    "UPDATE t SET qty = CASE WHEN grp = 'a' THEN qty + 100 WHEN grp = 'b' THEN qty - 1 ELSE qty END",
    "UPDATE t SET qty = COALESCE(qty, 0) + 1",
    "UPDATE t SET qty = qty + 1 WHERE qty IS NULL",
    "UPDATE t SET qty = qty + 1 WHERE qty IS NOT NULL AND id = 5",
    "UPDATE t SET note = upper(grp) WHERE qty >= 20",
    "UPDATE t SET qty = 1, qty = 2 WHERE id = 1 RETURNING qty",
    "UPDATE t SET (qty, note) = (99, 'rv') WHERE id = 2 RETURNING id, qty, note",
    "UPDATE t SET (qty, note) = (qty + 1, note) WHERE id = 3 RETURNING id, qty, note, typeof(qty), typeof(note)",
    "UPDATE t SET (qty, note) = (1, 2, 3) WHERE id = 1",
    "UPDATE t SET (qty, note) = (1) WHERE id = 1",
    "UPDATE t SET qty = (1, 2) WHERE id = 1",
    "UPDATE t SET (qty, nope) = (1, 2) WHERE id = 1",
    "UPDATE t SET nope = 1 WHERE id = 1",
    "UPDATE t AS z SET qty = z.qty + 1 WHERE z.id = 1 RETURNING id, qty",
    "UPDATE t AS z SET qty = t.qty + 1 WHERE id = 1",
    "UPDATE t AS z SET qty = 1 WHERE id = 1 RETURNING z.id",
    "UPDATE t AS z SET qty = 1 WHERE id = 1 RETURNING t.id, t.qty",
    "UPDATE t SET qty = 1 WHERE id = 1 RETURNING t.*",
    "UPDATE t SET qty = 2 WHERE id = 1 RETURNING qty AS renamed, qty + 1 AS next",
    "UPDATE tret SET v = v + 10 RETURNING id, v, changes(), total_changes()",
    "DELETE FROM tret RETURNING id, changes(), total_changes(), last_insert_rowid()",
    "UPDATE t SET note = 'UNKNOWN' WHERE id = 999",
    "UPDATE t SET qty = qty * 3 RETURNING id, qty",
    "UPDATE t SET note = 'nothing' WHERE id = 99 RETURNING id, note",
    "UPDATE t SET qty = NULL WHERE id = 2",
    "UPDATE t SET qty = qty + 1 WHERE qty IS NULL",
    "UPDATE t SET (grp, qty) = ('z', 7) WHERE id = 5",
    "UPDATE t SET qty = qty WHERE id = 1 RETURNING id, qty, changes(), total_changes(), last_insert_rowid()",
    "UPDATE t SET qty = 'abc' WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET qty = '5' WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET qty = 5.0 WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET qty = 5.5 WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET qty = -0.0 WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET qty = 1e20 WHERE id = 1 RETURNING typeof(qty), qty",
    "UPDATE t SET grp = 123 WHERE id = 1 RETURNING typeof(grp), grp",
    "UPDATE t SET grp = x'61' WHERE id = 1 RETURNING typeof(grp), grp",
    "UPDATE t SET qty = 0 WHERE id = 1 RETURNING id, qty, changes()",
    "DELETE FROM t WHERE id = 6 RETURNING id, grp, qty, note, changes(), total_changes(), last_insert_rowid()",
    "DELETE FROM t WHERE id = 999 RETURNING id",
    "DELETE FROM t WHERE grp = 'a' RETURNING id",
    "UPDATE u SET v = v + 10 WHERE v > 2",
    "UPDATE u SET name = 'ALICE' WHERE id = 1",
    "UPDATE u SET name = 'bob' WHERE id = 1",
    "UPDATE u SET r = '3.5' WHERE id = 2 RETURNING typeof(r), r",
    "UPDATE u SET b = 'text' WHERE id = 3",
    "UPDATE u SET v = v + 1 WHERE id = 5 RETURNING id, typeof(v), v",
    "UPDATE u SET (name, v) = ('new', 99) WHERE id = 2 RETURNING *",
    "DELETE FROM u WHERE id = 5",
    "DELETE FROM u WHERE id = 99 RETURNING *",
    "UPDATE pk SET id = 10 WHERE id = 1",
    "UPDATE pk SET id = 2 WHERE id = 3",
    "UPDATE pk SET id = NULL WHERE id = 2",
    "UPDATE pk SET id = 2 WHERE id = 2 RETURNING id, rowid, v",
    "UPDATE pk SET id = id + 10 WHERE id IN (2, 10) RETURNING id, v",
    "UPDATE pk SET rowid = 77 WHERE rowid = 10 RETURNING rowid, id, v",
    "UPDATE pk SET id = 5, rowid = 6 WHERE id = 77 RETURNING id, rowid, v",
    "UPDATE pk SET id = 7, id = 8 WHERE rowid = 6 RETURNING id, rowid, v",
    "UPDATE dup_pk SET id = x'', id = 1 WHERE id = 3",
    "UPDATE dup_pk SET id = x'', id = 4 WHERE id = 3 RETURNING id, v",
    "UPDATE dup_pk SET id = 5, id = x'' WHERE id = 4",
    "UPDATE dup_pk SET rowid = 'abc', id = 6 WHERE id = 4 RETURNING id, rowid",
    "UPDATE dup_pk SET rowid = 3, rowid = 'abc' WHERE id = 6",
    "UPDATE dup_pk SET id = NULL, id = 7 WHERE id = 6 RETURNING id",
    "UPDATE dup_pk SET id = x'' WHERE id = 7",
    "UPDATE dup_pk SET id = 9, id = 9 WHERE id = 7 RETURNING id, rowid",
    "DELETE FROM dup_pk WHERE id = 9 RETURNING id, v",
    "UPDATE r SET rowid = 50 WHERE rowid = 5",
    "UPDATE r SET rowid = 6 WHERE rowid = 50",
    "UPDATE r SET x = 'seven' WHERE rowid = 6 RETURNING x, rowid",
    "DELETE FROM r WHERE rowid = 6 RETURNING rowid, x",
    "UPDATE sh SET rowid = 'z' WHERE rowid = 'r' RETURNING rowid, x, _rowid_",
    "UPDATE sh SET _rowid_ = 6 WHERE _rowid_ = 1 RETURNING rowid, _rowid_, oid, x",
    "UPDATE sh SET oid = 8 WHERE oid = 2 RETURNING rowid, oid, x",
    "DELETE FROM sh WHERE rowid = 'A' RETURNING rowid, _rowid_, x",
    "UPDATE ipkrowid SET id = 5 WHERE id = 1 RETURNING id, rowid, _rowid_",
    "UPDATE ipkrowid SET rowid = 'z' WHERE rowid = 'a' RETURNING id, rowid",
    "DELETE FROM ipkrowid WHERE id = 2 RETURNING id, rowid",
    "UPDATE ck SET a = -1 WHERE id = 1",
    "UPDATE ck SET b = -1 WHERE id = 1",
    "UPDATE ck SET c = 11 WHERE id = 1",
    "UPDATE ck SET a = 0 WHERE id = 1",
    "UPDATE ck SET a = 2, b = NULL, c = NULL WHERE id = 1 RETURNING id, a, b, c",
    "UPDATE ckorder SET a = -1, b = -1, c = -1, d = -1",
    "UPDATE ckorder SET a = 1, b = -1, c = 1, d = 1",
    "UPDATE ckorder SET a = 1, b = 1, c = -1, d = 1",
    "UPDATE ckorder SET a = 1, b = 1, c = 1, d = -1",
    "UPDATE ckorder SET a = 1, b = 1, c = 1, d = 1",
    "UPDATE st SET i = '5' WHERE id = 1 RETURNING typeof(i), i",
    "UPDATE st SET i = 'abc' WHERE id = 1",
    "UPDATE st SET i = 2.5 WHERE id = 1",
    "UPDATE st SET i = -11 WHERE id = 1",
    "UPDATE st SET r = 5 WHERE id = 1 RETURNING typeof(r), r",
    "UPDATE st SET b = 'x' WHERE id = 1 RETURNING typeof(b)",
    "UPDATE st SET a = 5 WHERE id = 2 RETURNING typeof(a), a",
    "UPDATE desc_pk SET a = 5 WHERE a = 5 RETURNING a, rowid, b",
    "UPDATE desc_pk SET a = 7 WHERE a = 5 RETURNING a, rowid, b",
    "DELETE FROM desc_pk WHERE a = 7",
    "UPDATE empty_t SET a = 1",
    "DELETE FROM empty_t RETURNING *",
    "UPDATE defs SET a = a * 2 WHERE id = 1 RETURNING id, a, b",
    "DELETE FROM defs WHERE id = 2 RETURNING id, a, b",
    "UPDATE trg SET x = x + 1 WHERE id = 1 RETURNING id, x",
    "DELETE FROM trg WHERE id = 1 RETURNING id, x",
    "UPDATE main.t SET qty = 0 WHERE id = 1",
    "UPDATE missing SET a = 1",
    "DELETE FROM missing",
    "DELETE FROM main.missing",
    "UPDATE temp.t SET qty = 1",
    "UPDATE sqlite_master SET name = 'x'",
    "DELETE FROM sqlite_schema",
    "UPDATE v SET qty = 1",
    "DELETE FROM v",
  ]
  let ran = run_statements(stats, "core", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["t", "u", "pk", "dup_pk", "tret", "r", "sh", "ipkrowid", "ck", "ckorder", "st", "empty_t", "desc_pk", "defs", "trg"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  var queries = table_queries(specs)
  queries += ["SELECT id, grp, qty FROM t WHERE grp = 'a' ORDER BY id", "SELECT id, qty FROM t WHERE qty > 0 ORDER BY id", "SELECT id, name FROM u WHERE name = 'alice' ORDER BY id", "SELECT id, v FROM u WHERE v >= 2 ORDER BY id"]
  stats = verify_database(stats, "core", odb, ran.connection.snapshot, dir / "core_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_without_rowid(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE wr(k TEXT COLLATE NOCASE, j INT, v TEXT, r REAL DEFAULT 2, PRIMARY KEY(k DESC, j)) WITHOUT ROWID",
    "CREATE INDEX wr_v ON wr(v)",
    "INSERT INTO wr VALUES('a',1,'v1',1.5),('A',2,'v2',2.5),('b',1,'v1',NULL),('c',3,NULL,2),('C',4,'d',1)",
    "CREATE TABLE wru(a INT, b TEXT, u TEXT UNIQUE, v TEXT, PRIMARY KEY(a, b), UNIQUE(u)) WITHOUT ROWID",
    "CREATE INDEX wru_u_comp ON wru(u, v)",
    "CREATE UNIQUE INDEX wru_v ON wru(v)",
    "INSERT INTO wru VALUES(1,'a','u1','v1'),(1,'b','u2','v2'),(2,'a','u3',NULL),(3,'b',NULL,NULL)",
    "CREATE TABLE wr_int(k INTEGER PRIMARY KEY, x TEXT, y TEXT UNIQUE) WITHOUT ROWID",
    "CREATE INDEX wr_int_x ON wr_int(x)",
    "INSERT INTO wr_int VALUES(1,'x','y1'),(2,'y','y2'),(3,'z',NULL)",
    "CREATE TABLE wrd(k TEXT PRIMARY KEY DESC, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO wrd VALUES('a','u1'),('b','u2')",
    "CREATE TABLE wrswap(k TEXT PRIMARY KEY, n INT) WITHOUT ROWID",
    "INSERT INTO wrswap VALUES('a',1),('b',2)",
  ]
  prepare_images(dir, "wr", setup, 4096)?
  let odb = sqlite.open(dir / "wr_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "wr_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "UPDATE wr SET v = upper(v) WHERE v IS NOT NULL RETURNING k, j, v",
    "UPDATE wr SET k = 'zz' WHERE k = 'a' AND j = 1",
    "UPDATE wr SET k = NULL WHERE k = 'b'",
    "UPDATE wr SET rowid = 1 WHERE k = 'b'",
    "UPDATE wr SET j = j + 1 WHERE k = 'c' RETURNING *",
    "UPDATE wr SET r = r + 1 RETURNING k, j, r",
    "UPDATE wr SET j = j + 10 WHERE k = 'd' OR k = 'D' RETURNING k, j",
    "DELETE FROM wr WHERE k = 'd'",
    "DELETE FROM wr WHERE v = 'V1' RETURNING k, j, v",
    "UPDATE wru SET u = 'u9', v = 'v9' WHERE a = 1 AND b = 'a'",
    "UPDATE wru SET u = 'u2' WHERE a = 1 AND b = 'a'",
    "UPDATE wru SET (a, b) = (2, 'a') WHERE a = 1 AND b = 'a'",
    "UPDATE wru SET (a, b) = (5, 'z') WHERE a = 1 AND b = 'a' RETURNING *",
    "UPDATE wru SET v = NULL WHERE u IS NULL RETURNING *",
    "UPDATE wru SET u = NULL WHERE a = 1 AND b = 'a'",
    "UPDATE wru SET u = NULL WHERE a = 3 AND b = 'b'",
    "DELETE FROM wru WHERE a = 5 RETURNING *",
    "UPDATE wru SET (a, b) = (2, 'a') WHERE a = 2 AND b = 'a' RETURNING *",
    "UPDATE wr_int SET x = x || '!' WHERE k >= 1 RETURNING k, x, y",
    "UPDATE wr_int SET k = 3 WHERE k = 1",
    "UPDATE wr_int SET y = 'y2' WHERE k = 2",
    "UPDATE wr_int SET y = NULL WHERE k = 2",
    "UPDATE wr_int SET k = NULL WHERE k = 2",
    "UPDATE wr_int SET k = '5' WHERE k = 2 RETURNING typeof(k), k",
    "DELETE FROM wr_int WHERE k = 3 RETURNING *",
    "UPDATE wrd SET k = 'z' WHERE k = 'a' RETURNING k, u",
    "UPDATE wrd SET k = NULL WHERE k = 'b'",
    "UPDATE wrd SET u = 'u2' WHERE k = 'b'",
    "DELETE FROM wrd WHERE u = 'u2'",
    "UPDATE wr SET (k, j) = (k, j + 100) WHERE j = 1 RETURNING k, j",
    "UPDATE wrswap SET k = CASE WHEN k = 'a' THEN 'c' WHEN k = 'b' THEN 'a' END WHERE k IN ('a', 'b')",
    "UPDATE wrswap SET (k, n) = (k, n + 1) WHERE k = 'a' RETURNING k, n",
    "DELETE FROM wrswap WHERE k = 'a' RETURNING k, n",
    "DELETE FROM wru WHERE u = 'u9' RETURNING *",
  ]
  let ran = run_statements(stats, "wr", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["wr", "wru", "wr_int", "wrd", "wrswap"] {
    specs += [TableSpec(name: name, without_rowid: true)]
  }
  var queries = table_queries(specs)
  queries += ["SELECT k, j FROM wr WHERE v IS NOT NULL", "SELECT k, j FROM wr WHERE v = 'V1'", "SELECT a, b FROM wru WHERE u IS NOT NULL", "SELECT a, b FROM wru WHERE v = 'v9'", "SELECT k, x FROM wr_int WHERE x = 'x!'"]
  stats = verify_database(stats, "wr", odb, ran.connection.snapshot, dir / "wr_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_update_from(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, qty INTEGER, note TEXT)",
    "CREATE INDEX t_note ON t(note)",
    "CREATE TABLE s(id INTEGER PRIMARY KEY, delta INTEGER, label TEXT)",
    "CREATE TABLE adj(id INTEGER PRIMARY KEY, factor INTEGER)",
    "CREATE TABLE empty_s(id INTEGER PRIMARY KEY, delta INTEGER, label TEXT)",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT) WITHOUT ROWID",
    "CREATE TABLE ws(k TEXT, delta INT)",
    "INSERT INTO t VALUES(1,10,'one'),(2,20,'two'),(3,30,NULL),(4,40,'four')",
    "INSERT INTO s VALUES(1,5,'s1'),(2,NULL,'s2'),(6,99,'absent')",
    "INSERT INTO adj VALUES(4,10),(5,20)",
    "INSERT INTO wr VALUES('a',1),('b',2)",
    "INSERT INTO ws VALUES('a',5),('b',7)",
  ]
  prepare_images(dir, "uf", setup, 4096)?
  let odb = sqlite.open(dir / "uf_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "uf_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "UPDATE t SET qty = t.qty + s.delta, note = s.label FROM s WHERE s.id = t.id RETURNING id, qty, note",
    "UPDATE t SET qty = t.qty * adj.factor FROM adj WHERE t.id = adj.id",
    "UPDATE t SET qty = 0 FROM s WHERE s.id = t.id AND t.id = 99",
    "UPDATE t SET note = s.label FROM s",
    "UPDATE t SET qty = 7 FROM empty_s WHERE empty_s.id = t.id",
    "UPDATE t SET note = 'amb' FROM s WHERE id = 1",
    "UPDATE t SET note = 'miss' FROM missing WHERE missing.id = t.id",
    "UPDATE t SET note = 'bad' FROM main.missing WHERE 1",
    "UPDATE t SET note = 'temp' FROM temp.s WHERE 1",
    "UPDATE t AS z SET qty = z.qty + s.delta FROM s WHERE s.id = z.id RETURNING id, qty",
    "UPDATE t AS z SET qty = s.delta FROM s WHERE s.id = z.id AND z.id = 1 RETURNING z.id",
    "UPDATE t AS z SET qty = t.qty FROM s WHERE s.id = z.id",
    "UPDATE t SET note = x.label FROM s AS x WHERE x.id = t.id RETURNING id, note",
    "UPDATE t SET note = s.label FROM s AS x WHERE x.id = t.id",
    "UPDATE t SET qty = s.delta FROM s WHERE s.id = t.id RETURNING id, qty, changes()",
    "UPDATE t SET qty = s.delta FROM s WHERE s.id = t.id RETURNING s.delta",
    "UPDATE t SET qty = 5 FROM t AS y WHERE y.id = t.id RETURNING id, qty",
    "UPDATE t SET qty = qty + y.qty FROM t AS y WHERE y.id = t.id",
    "UPDATE t SET qty = t.qty + y.qty FROM t AS y WHERE y.id = t.id RETURNING id, qty",
    "UPDATE t SET qty = 9 FROM t AS y WHERE y.rowid = 3 RETURNING id, qty",
    "UPDATE t SET qty = 1 FROM s WHERE t.id = 1 AND s.id = 1 RETURNING id, qty",
    "UPDATE wr SET v = v + ws.delta FROM ws WHERE ws.k = wr.k RETURNING k, v",
    "UPDATE wr SET v = v + t.qty FROM t WHERE t.id = 1 RETURNING k, v",
    "DELETE FROM t AS z WHERE z.note = 'absent' RETURNING id",
    "DELETE FROM t WHERE id = 2 RETURNING id, qty, note",
    "UPDATE t SET qty = qty + 1 WHERE id = 1",
  ]
  let ran = run_statements(stats, "uf", odb, connection, statements)?
  stats = ran.stats
  let params = [
    ParamStmt(sql: "UPDATE t SET qty = qty + ?1, note = ?2 WHERE id = ?3", parameters: [value.SqlInt(5), value.SqlText(bytes.from_text("p")), value.SqlInt(1)]),
    ParamStmt(sql: "UPDATE t SET (qty, note) = (?1, ?2) WHERE id = ?3", parameters: [value.SqlInt(7), value.SqlText(bytes.from_text("rp")), value.SqlInt(3)]),
    ParamStmt(sql: "UPDATE t SET qty = ?1 WHERE ?2 = ?3 RETURNING id, qty", parameters: [value.SqlInt(3), value.SqlInt(1), value.SqlInt(1)]),
    ParamStmt(sql: "UPDATE t SET qty = ?1 WHERE id = ?2 RETURNING id, qty, ?3, changes()", parameters: [value.SqlInt(8), value.SqlInt(4), value.SqlText(bytes.from_text("lit"))]),
    ParamStmt(sql: "DELETE FROM t WHERE id = ?1 RETURNING id, qty", parameters: [value.SqlInt(4)]),
    ParamStmt(sql: "UPDATE t SET note = ?1 FROM s WHERE s.id = t.id AND s.id = ?2 RETURNING id, note", parameters: [value.SqlNull, value.SqlInt(1)]),
    ParamStmt(sql: "UPDATE t SET qty = ?1 WHERE id = ?2 AND note = ?3", parameters: [value.SqlInt(99), value.SqlInt(1), value.SqlBlob(b"blob")]),
    ParamStmt(sql: "UPDATE t SET note = ?1 WHERE id = ?2 RETURNING note", parameters: [value.SqlReal(2.5), value.SqlInt(1)]),
    ParamStmt(sql: "DELETE FROM t WHERE qty = ?1 RETURNING id", parameters: [value.SqlNull()]),
  ]
  let ran_params = run_param_statements(stats, "uf", odb, ran.connection, params)?
  stats = ran_params.stats
  var specs: List[TableSpec] = []
  for name in ["t", "s", "adj", "empty_s", "ws"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  specs += [TableSpec(name: "wr", without_rowid: true)]
  var queries = table_queries(specs)
  queries += ["SELECT id, note FROM t WHERE note = 'four' ORDER BY id", "SELECT id, qty FROM t WHERE qty >= 5 ORDER BY id"]
  stats = verify_database(stats, "uf", odb, ran_params.connection.snapshot, dir / "uf_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

pure repeat_unit(unit: Str, times: Int) -> Str {
  var out = ""
  var index = 0
  while index < times {
    out = out + unit
    index += 1
  }
  out
}

proc scenario_large(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let b2 = repeat_unit("abcdefghij0123456789", 20)
  let b3 = repeat_unit("The quick brown fox jumps over the lazy dog. ", 40)
  let setup = [
    "CREATE TABLE big(id INTEGER PRIMARY KEY, body TEXT, u TEXT UNIQUE)",
    "CREATE INDEX big_body ON big(body)",
    "CREATE TABLE wrbig(k TEXT PRIMARY KEY, body BLOB, n INT) WITHOUT ROWID",
    "CREATE INDEX wrbig_n ON wrbig(n)",
    f"INSERT INTO big VALUES(1, 'short', 'u1'), (2, '{b2}', 'u2'), (3, '{b3}', 'u3')",
    "INSERT INTO big VALUES(4, zeroblob(4000), 'u4')",
    "INSERT INTO big VALUES(5, zeroblob(9000), 'u5')",
    "INSERT INTO big VALUES(6, NULL, 'u6')",
    "INSERT INTO wrbig VALUES('k1', zeroblob(3000), 1)",
    "INSERT INTO wrbig VALUES('k2', zeroblob(9000), 2)",
    "INSERT INTO wrbig VALUES('k3', x'', 3)",
    "INSERT INTO wrbig VALUES('k4', NULL, 4)",
    "INSERT INTO wrbig VALUES('k5', zeroblob(2000), 5)",
  ]
  prepare_images(dir, "large", setup, 512)?
  let odb = sqlite.open(dir / "large_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "large_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "UPDATE big SET body = zeroblob(5000), u = 'u9' WHERE id = 1 RETURNING id, length(body), typeof(body), u",
    "UPDATE big SET body = zeroblob(7000) WHERE id = 4 RETURNING length(body), typeof(body)",
    "UPDATE big SET body = 'small' WHERE id = 5 RETURNING length(body), typeof(body)",
    "UPDATE big SET body = body || 'x' WHERE id = 2 RETURNING length(body), typeof(body)",
    "UPDATE big SET u = 'u2' WHERE id = 1",
    "UPDATE big SET u = 'u1' WHERE id = 1 RETURNING id, u",
    "UPDATE big SET body = zeroblob(10) WHERE id <= 3 RETURNING id, typeof(body), length(body)",
    "DELETE FROM big WHERE id IN (1, 6) RETURNING id, length(body)",
    "UPDATE wrbig SET body = zeroblob(6000), n = n + 10 WHERE k = 'k1' RETURNING k, length(body), typeof(body), n",
    "UPDATE wrbig SET k = 'k9' WHERE k = 'k2' RETURNING k, length(body), n",
    "UPDATE wrbig SET k = 'k3' WHERE k = 'k9'",
    "UPDATE wrbig SET k = 'k9b', n = 99 WHERE k = 'k9' RETURNING k, length(body), n",
    "DELETE FROM wrbig WHERE k = 'k9b' RETURNING k, n",
    "DELETE FROM wrbig WHERE n = 3 RETURNING k, n",
    "UPDATE wrbig SET n = n + 1 RETURNING k, n",
  ]
  let ran = run_statements(stats, "large", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id, typeof(body), length(body), hex(body), u FROM big ORDER BY id",
    "SELECT id, u FROM big WHERE u IS NOT NULL ORDER BY id",
    "SELECT id, length(body) FROM big WHERE body = zeroblob(10) ORDER BY id",
    "SELECT k, typeof(body), length(body), hex(body), n FROM wrbig",
    "SELECT k, n FROM wrbig WHERE n > 4",
  ]
  stats = verify_database(stats, "large", odb, ran.connection.snapshot, dir / "large_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_refusals(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE base(id INTEGER PRIMARY KEY, a INT, b TEXT, u TEXT UNIQUE)",
    "CREATE INDEX base_a ON base(a)",
    "INSERT INTO base VALUES(1,10,'x','u1'),(2,20,'y','u2')",
    "CREATE TABLE rc(a INT UNIQUE ON CONFLICT IGNORE, b INT NOT NULL ON CONFLICT REPLACE)",
    "CREATE TABLE rpk(a INTEGER PRIMARY KEY ON CONFLICT FAIL, b TEXT UNIQUE ON CONFLICT ABORT)",
    "CREATE TABLE rkey(a INT, b INT, UNIQUE(a) ON CONFLICT ROLLBACK)",
    "INSERT INTO rc VALUES(1, 10), (2, 20)",
    "INSERT INTO rpk VALUES(1, 'x'), (2, 'y')",
    "INSERT INTO rkey VALUES(1, 10), (2, 20)",
    "CREATE TABLE partial(id INTEGER PRIMARY KEY, a INT, b INT)",
    "CREATE INDEX partial_a ON partial(a) WHERE a IS NOT NULL",
    "CREATE TABLE expr_idx(id INTEGER PRIMARY KEY, a INT, b INT)",
    "CREATE INDEX expr_idx_ab ON expr_idx(a + b)",
    "CREATE TABLE gen(id INTEGER PRIMARY KEY, a INT, b INT GENERATED ALWAYS AS (a * 2) STORED)",
    "CREATE VIRTUAL TABLE ft USING rtree(id, minx, maxx, miny, maxy)",
    "CREATE TABLE trig_t(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_u AFTER UPDATE ON trig_t BEGIN SELECT 1; END",
    "CREATE TRIGGER trig_d BEFORE DELETE ON trig_t BEGIN SELECT 1; END",
    "INSERT INTO trig_t VALUES(1,10)",
    "CREATE TABLE trig_ins(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_ins_i AFTER INSERT ON trig_ins BEGIN SELECT 1; END",
    "INSERT INTO trig_ins VALUES(1,10)",
    "CREATE TABLE trig_upd_only(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_upd_only_u AFTER UPDATE OF x ON trig_upd_only BEGIN SELECT 1; END",
    "INSERT INTO trig_upd_only VALUES(1,10)",
    "CREATE TABLE trig_del_other(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_del_other_d BEFORE DELETE ON trig_del_other BEGIN SELECT 1; END",
    "INSERT INTO trig_del_other VALUES(1,10)",
    "CREATE VIEW vplain AS SELECT id, a FROM base",
    "CREATE VIEW vupd AS SELECT id, a FROM base",
    "CREATE TRIGGER vupd_u INSTEAD OF UPDATE ON vupd BEGIN UPDATE base SET a = NEW.a WHERE id = NEW.id; END",
    "CREATE VIEW vdel AS SELECT id, a FROM base",
    "CREATE TRIGGER vdel_d INSTEAD OF DELETE ON vdel BEGIN DELETE FROM base WHERE id = OLD.id; END",
    "CREATE VIEW v_src AS SELECT id, a FROM base",
    "CREATE TABLE parent(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE refchild(id INTEGER PRIMARY KEY, p INT REFERENCES parent(id))",
    "CREATE TABLE colref(id INTEGER PRIMARY KEY, p INT REFERENCES parent(id))",
    "INSERT INTO parent VALUES(1,'p1')",
    "INSERT INTO refchild VALUES(1,1)",
    "INSERT INTO colref VALUES(1,1)",
  ]
  prepare_images(dir, "ref", setup, 4096)?
  let odb = sqlite.open(dir / "ref_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "ref_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let compare_statements = [
    "UPDATE partial SET a = 4 WHERE id = 1",
    "UPDATE partial SET a = NULL WHERE id = 2",
    "UPDATE partial SET a = 7 WHERE id = 1",
    "UPDATE partial SET a = NULL WHERE id = 2",
    "DELETE FROM partial WHERE id = 2",
    "UPDATE expr_idx SET b = 2 WHERE id = 1",
    "UPDATE expr_idx SET b = 3 WHERE id = 2",
    "UPDATE expr_idx SET a = 9 WHERE id = 1",
    "DELETE FROM expr_idx WHERE id = 2",
    "UPDATE base SET a = 1 WHERE id IN (SELECT id FROM base WHERE id = 1)",
    "UPDATE base SET a = 2 WHERE id = 1",
    "UPDATE base SET a = (SELECT 3) WHERE id = 1",
    "UPDATE base SET a = 1 WHERE id = (SELECT 1)",
    "UPDATE base SET a = 4 WHERE id = 1 RETURNING (SELECT 5)",
    "DELETE FROM base WHERE id IN (SELECT id FROM base WHERE id = 99)",
    "DELETE FROM base WHERE EXISTS (SELECT 1 WHERE 0)",
    "DELETE FROM base WHERE id = (SELECT 99)",
    "UPDATE trig_ins SET x = x + 1 WHERE id = 1",
    "DELETE FROM trig_ins WHERE id = 1",
    "UPDATE trig_upd_only SET x = 1",
    "DELETE FROM trig_upd_only WHERE id = 1",
    "UPDATE trig_del_other SET x = x + 1 WHERE id = 1",
    "UPDATE OR IGNORE base SET a = 1 WHERE id = 1",
    "UPDATE OR REPLACE base SET a = 1 WHERE id = 1",
    "UPDATE OR ABORT base SET a = 1 WHERE id = 1",
    "UPDATE OR FAIL base SET a = 1 WHERE id = 1",
    "UPDATE OR ROLLBACK base SET a = 1 WHERE id = 1",
    "UPDATE rc SET a = 1 WHERE 1",
    "UPDATE rpk SET a = 1 WHERE 1",
    "UPDATE rkey SET a = 1 WHERE 1",
    "UPDATE vplain SET a = 1",
    "DELETE FROM vplain",
    "UPDATE vupd SET a = 1",
    "DELETE FROM vupd",
    "UPDATE vdel SET a = 1",
    "UPDATE parent SET name = 'p1x' WHERE id = 1",
    "UPDATE refchild SET p = 1 WHERE id = 1",
    "DELETE FROM colref WHERE id = 1",
    "UPDATE trig_t SET x = 1",
    "DELETE FROM trig_t",
    "DELETE FROM trig_del_other",
    "DELETE FROM vdel",
  ]
  let ran = run_statements(stats, "ref", odb, connection, compare_statements)?
  stats = ran.stats
  var c = ran.connection
  var saved = snapshot_pages(c.snapshot)?
  let refusals = [
    RefusalCase(sql: "UPDATE gen SET a = 1", feature: "generated column", part: "generated"),
    RefusalCase(sql: "DELETE FROM gen", feature: "generated column", part: "generated"),
    RefusalCase(sql: "UPDATE ft SET minx = 1.0", feature: "virtual table", part: "virtual table"),
    RefusalCase(sql: "DELETE FROM ft", feature: "virtual table", part: "virtual table"),
    RefusalCase(sql: "UPDATE base SET a = count(*)", feature: "aggregate function", part: "count"),
    RefusalCase(sql: "UPDATE base SET a = 1 WHERE count(*) > 0", feature: "aggregate function", part: "count"),
    RefusalCase(sql: "DELETE FROM base WHERE sum(a) > 0", feature: "aggregate function", part: "sum"),
    RefusalCase(sql: "UPDATE base SET a = row_number() OVER ()", feature: "window function", part: "row_number"),
    RefusalCase(sql: "UPDATE base SET a = 1 RETURNING row_number() OVER ()", feature: "window function", part: "row_number"),
    RefusalCase(sql: "UPDATE base SET a = json_insert('{}','$.a',1)", feature: "json function", part: "json"),
    RefusalCase(sql: "UPDATE base SET a = 1 WHERE json_quote(b) = 'y'", feature: "json function", part: "JSON function"),
    RefusalCase(sql: "DELETE FROM base RETURNING json_pretty('x')", feature: "json function", part: "json"),
    RefusalCase(sql: "UPDATE base SET a = 1 FROM base AS b JOIN base AS c ON b.id = c.id", feature: "join", part: "join"),
    RefusalCase(sql: "UPDATE base SET a = 1 FROM json_each('[]') AS j", feature: "table-valued function", part: "table-valued"),
    RefusalCase(sql: "UPDATE base SET a = 1 FROM v_src AS q WHERE q.id = base.id", feature: "view", part: "view"),
    RefusalCase(sql: "UPDATE base SET a = 1 FROM sqlite_schema WHERE 1", feature: "system table", part: "system table"),
    RefusalCase(sql: "UPDATE base INDEXED BY base_a SET a = 1 WHERE id = 1", feature: "index hint", part: "index hint"),
    RefusalCase(sql: "DELETE FROM base NOT INDEXED", feature: "index hint", part: "index hint"),
    RefusalCase(sql: "UPDATE base SET a = 1 FROM base AS b NOT INDEXED WHERE b.id = base.id", feature: "index hint", part: "index hint"),
  ]
  for item in refusals {
    let refused = check_refusal(stats, "ref", c, saved, item.sql, item.feature, item.part)?
    stats = refused.stats
    c = refused.connection
    saved = snapshot_pages(c.snapshot)?
  }
  let fk_conn = conn.Connection(mode: c.mode, snapshot: c.snapshot, schema: c.schema, state: c.state, journal: c.journal, sync: c.sync, limits: c.limits, foreign_keys: true, savepoints: c.savepoints, last_rowid: c.last_rowid, changes: c.changes, total_changes: c.total_changes, pragmas: "", attached: c.attached)
  let _ = odb.execute("PRAGMA foreign_keys = ON")?
  let fk_allowed = compare_statement(stats, "ref fk", odb, fk_conn, saved, "UPDATE base SET a = a + 1 WHERE id = 1", [])?
  stats = fk_allowed.stats
  let fk_base = fk_allowed.connection
  let fk_saved = snapshot_pages(fk_base.snapshot)?
  var fk_c = conn.Connection(mode: fk_base.mode, snapshot: fk_base.snapshot, schema: fk_base.schema, state: fk_base.state, journal: fk_base.journal, sync: fk_base.sync, limits: fk_base.limits, foreign_keys: true, savepoints: fk_base.savepoints, last_rowid: fk_base.last_rowid, changes: fk_base.changes, total_changes: fk_base.total_changes, pragmas: fk_base.pragmas, attached: fk_base.attached)
  var fk_pages = fk_saved
  let fk_statements = [
    "UPDATE parent SET name = 'q' WHERE id = 1",
    "DELETE FROM parent WHERE id = 1",
    "UPDATE refchild SET p = 1 WHERE id = 1",
    "DELETE FROM refchild WHERE id = 1",
    "UPDATE colref SET p = 1 WHERE id = 1",
    "DELETE FROM colref WHERE id = 1",
  ]
  for sql_text in fk_statements {
    let step = compare_statement(stats, "ref fk", odb, fk_c, fk_pages, sql_text, [])?
    stats = step.stats
    fk_c = step.connection
    fk_pages = snapshot_pages(fk_c.snapshot)?
  }
  var specs: List[TableSpec] = []
  for name in ["base", "parent", "refchild", "colref", "trig_ins", "trig_upd_only", "trig_del_other", "trig_t"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  let queries = table_queries(specs) + ["SELECT id, a FROM base WHERE a >= 10 ORDER BY id"]
  stats = verify_database(stats, "ref", odb, fk_c.snapshot, dir / "ref_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

proc draw_below(state_in: Int, bound: Int) -> RandomDraw {
  let state = next_random(state_in)
  RandomDraw(value: state % bound, state: state, text: "")
}

proc draw_literal(state_in: Int) -> GenText {
  let draw = draw_below(state_in, RANDOM_LITERALS.len())
  GenText(text: RANDOM_LITERALS[draw.value], state: draw.state)
}

proc pick_column(state_in: Int, table: RandomTable) -> RandomDraw {
  let draw = draw_below(state_in, table.columns.len())
  RandomDraw(value: draw.value, state: draw.state, text: table.columns[draw.value])
}

pure column_present(table: RandomTable, name: Str) -> Bool {
  for item in table.columns {
    if item == name { return true }
  }
  false
}

proc random_condition(state_in: Int, table: RandomTable) -> GenText {
  let form_draw = draw_below(state_in, 9)
  var state = form_draw.state
  let form = form_draw.value
  if form == 0 { return GenText(text: "1", state: state) }
  if form == 1 { return GenText(text: "0", state: state) }
  let col = pick_column(state, table)
  state = col.state
  if form == 2 { return GenText(text: f"{col.text} IS NULL", state: state) }
  if form == 3 { return GenText(text: f"{col.text} IS NOT NULL", state: state) }
  let lit = draw_literal(state)
  state = lit.state
  if form == 4 { return GenText(text: f"{col.text} = {lit.text}", state: state) }
  if form == 5 { return GenText(text: f"{col.text} > {lit.text}", state: state) }
  if form == 6 { return GenText(text: f"{col.text} <> {lit.text}", state: state) }
  if form == 7 {
    if table.rowid { return GenText(text: f"rowid = {lit.text}", state: state) }
    return GenText(text: f"{col.text} = {lit.text}", state: state)
  }
  let col2 = pick_column(state, table)
  state = col2.state
  let lit2 = draw_literal(state)
  state = lit2.state
  GenText(text: f"{col.text} = {lit.text} AND {col2.text} <> {lit2.text}", state: state)
}

pure find_random_table(tables: List[RandomTable], name: Str) -> RandomTable? {
  for table in tables {
    if table.name == name { return table }
  }
  null
}

proc random_source(state_in: Int, tables: List[RandomTable], target_name: Str) -> GenText {
  var candidates: List[Str] = []
  for table in tables {
    if table.rowid and column_present(table, "id") and table.name != target_name {
      candidates += [table.name]
    }
  }
  if candidates.len() == 0 { return GenText(text: "", state: state_in) }
  let draw = draw_below(state_in, candidates.len())
  GenText(text: candidates[draw.value], state: draw.state)
}

proc random_statement(state_in: Int, tables: List[RandomTable]) -> GenText {
  let table_draw = draw_below(state_in, tables.len())
  var state = table_draw.state
  let table = tables[table_draw.value]
  let form_draw = draw_below(state, 15)
  state = form_draw.state
  let form = form_draw.value
  let col1 = pick_column(state, table)
  state = col1.state
  if form == 0 {
    let lit = draw_literal(state)
    let cond = random_condition(lit.state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit.text} WHERE {cond.text}", state: cond.state)
  }
  if form == 1 {
    let col2 = pick_column(state, table)
    let lit1 = draw_literal(col2.state)
    let lit2 = draw_literal(lit1.state)
    let cond = random_condition(lit2.state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit1.text}, {col2.text} = {lit2.text} WHERE {cond.text}", state: cond.state)
  }
  if form == 2 {
    let col2 = pick_column(state, table)
    let lit1 = draw_literal(col2.state)
    let lit2 = draw_literal(lit1.state)
    let cond = random_condition(lit2.state, table)
    return GenText(text: f"UPDATE {table.name} SET ({col1.text}, {col2.text}) = ({lit1.text}, {lit2.text}) WHERE {cond.text}", state: cond.state)
  }
  if form == 3 {
    let cond = random_condition(state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {col1.text} + 1 WHERE {cond.text}", state: cond.state)
  }
  if form == 4 {
    let lit = draw_literal(state)
    let cond = random_condition(lit.state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit.text} WHERE {cond.text} RETURNING *", state: cond.state)
  }
  if form == 5 {
    let lit1 = draw_literal(state)
    let lit2 = draw_literal(lit1.state)
    let cond = random_condition(lit2.state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit1.text}, {col1.text} = {lit2.text} WHERE {cond.text}", state: cond.state)
  }
  if form == 6 {
    let col2 = pick_column(state, table)
    let lit = draw_literal(col2.state)
    let lit2 = draw_literal(lit.state)
    return GenText(text: f"UPDATE {table.name} AS z SET {col1.text} = {lit.text} WHERE z.{col2.text} = {lit2.text}", state: lit2.state)
  }
  if form == 7 {
    let cond = random_condition(state, table)
    return GenText(text: f"DELETE FROM {table.name} WHERE {cond.text} RETURNING *", state: cond.state)
  }
  if form == 8 {
    let cond = random_condition(state, table)
    return GenText(text: f"DELETE FROM {table.name} WHERE {cond.text}", state: cond.state)
  }
  if form == 9 {
    return GenText(text: f"DELETE FROM {table.name}", state: state)
  }
  if form == 10 {
    let lit = draw_literal(state)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit.text}", state: lit.state)
  }
  if form == 11 {
    if table.rowid {
      let lit1 = draw_literal(state)
      let lit2 = draw_literal(lit1.state)
      return GenText(text: f"UPDATE {table.name} SET rowid = {lit1.text} WHERE rowid = {lit2.text}", state: lit2.state)
    }
    let lit = draw_literal(state)
    let cond = random_condition(lit.state, table)
    return GenText(text: f"UPDATE {table.name} SET {col1.text} = {lit.text} WHERE {cond.text}", state: cond.state)
  }
  if form == 12 or form == 13 {
    if table.rowid and column_present(table, "id") {
      let source = random_source(state, tables, table.name)
      state = source.state
      if source.text != "" {
        let src_opt = find_random_table(tables, source.text)
        if src_opt != null {
          let src_table = src_opt ?? table
          let scol = pick_column(state, src_table)
          state = scol.state
          if form == 12 {
            return GenText(text: f"UPDATE {table.name} SET {col1.text} = {source.text}.{scol.text} FROM {source.text} WHERE {source.text}.id = {table.name}.id", state: state)
          }
          return GenText(text: f"UPDATE {table.name} AS z SET {col1.text} = {source.text}.{scol.text} FROM {source.text} WHERE {source.text}.id = z.id", state: state)
        }
      }
    }
    let cond = random_condition(state, table)
    return GenText(text: f"DELETE FROM {table.name} WHERE {cond.text}", state: cond.state)
  }
  let cond = random_condition(state, table)
  GenText(text: f"UPDATE {table.name} SET {col1.text} = {col1.text} * 2 + 1 WHERE {cond.text}", state: cond.state)
}

proc random_setup() -> List[Str] {
  [
    "CREATE TABLE t0(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 0, r REAL, s TEXT)",
    "CREATE INDEX t0_n ON t0(n)",
    "CREATE INDEX t0_s ON t0(s)",
    "INSERT INTO t0 VALUES(1,'u1',3,0.5,'s1'),(2,'u2',6,1.5,'s2'),(3,NULL,0,NULL,NULL),(4,'u4',12,-0.5,'s1'),(5,'u5',5,2.0,'s3'),(6,'u6',-3,0.0,'s2')",
    "CREATE TABLE t1(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT UNIQUE, b TEXT NOT NULL DEFAULT 'b', c REAL)",
    "CREATE INDEX t1_c ON t1(c)",
    "INSERT INTO t1 VALUES(1,10,'b1',1.5),(2,20,'b2',2.5),(3,NULL,'b3',NULL),(4,40,'b4',-0.5),(5,50,'b5',0.0)",
    "CREATE TABLE t2(a INT, b TEXT COLLATE NOCASE UNIQUE, c INT, d REAL, UNIQUE(c), CHECK(a IS NULL OR a >= -5))",
    "CREATE INDEX t2_d ON t2(d)",
    "INSERT INTO t2 VALUES(1,'alpha',10,1.5),(-2,'BETA',20,2.5),(NULL,'gamma',NULL,NULL),(3,'delta',30,-0.5),(NULL,'eps',40,0.0)",
    "CREATE TABLE t3(k TEXT COLLATE NOCASE, j INT, v TEXT, r REAL DEFAULT 2, PRIMARY KEY(k DESC, j)) WITHOUT ROWID",
    "CREATE UNIQUE INDEX t3_v ON t3(v)",
    "CREATE INDEX t3_r ON t3(r)",
    "INSERT INTO t3 VALUES('a',1,'v1',1.5),('A',2,'v2',NULL),('b',1,'v3',2.5),('c',3,NULL,0.0)",
    "CREATE TABLE t4(id INTEGER PRIMARY KEY, i INT, r REAL, t TEXT, b BLOB, a ANY) STRICT",
    "INSERT INTO t4 VALUES(1,10,1.5,'x',x'00ff','any'),(2,NULL,NULL,NULL,NULL,NULL),(3,30,3.5,'z',x'','txt'),(4,-4,-1.5,'',x'01',5)",
    "CREATE TABLE t5(a INT, b TEXT, c INT, PRIMARY KEY(a, b), UNIQUE(c))",
    "CREATE INDEX t5_b ON t5(b)",
    "INSERT INTO t5 VALUES(1,'a',1),(1,'b',2),(2,'a',3),(2,'b',NULL),(3,'c',5)",
  ]
}

proc scenario_random(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let tables = [
    RandomTable(name: "t0", columns: ["id", "u", "n", "r", "s"], without_rowid: false, rowid: true),
    RandomTable(name: "t1", columns: ["id", "a", "b", "c"], without_rowid: false, rowid: true),
    RandomTable(name: "t2", columns: ["a", "b", "c", "d"], without_rowid: false, rowid: false),
    RandomTable(name: "t3", columns: ["k", "j", "v", "r"], without_rowid: true, rowid: false),
    RandomTable(name: "t4", columns: ["id", "i", "r", "t", "b", "a"], without_rowid: false, rowid: true),
    RandomTable(name: "t5", columns: ["a", "b", "c"], without_rowid: false, rowid: false),
  ]
  var specs: List[TableSpec] = []
  for table in tables {
    specs += [TableSpec(name: table.name, without_rowid: table.without_rowid)]
  }
  for seed in [101, 202, 303, 404] {
    let label = f"rand{seed}"
    let setup = random_setup()
    let page_size = if seed == 303 or seed == 404 { 512 } else { 4096 }
    prepare_images(dir, label, setup, page_size)?
    let odb = sqlite.open(dir / (label + "_oracle.db"))?
    let start_snapshot = source.open_quiescent(dir / (label + "_native.db"))?
    let loaded = catalog.load(start_snapshot, limits())?
    let connection = new_connection(start_snapshot, loaded, false)
    var gen_state = next_random(seed)
    var statements: List[Str] = []
    var count = 0
    while count < 35 {
      let generated = random_statement(gen_state, tables)
      gen_state = generated.state
      statements += [generated.text]
      count += 1
    }
    let ran = run_statements(stats, label, odb, connection, statements)?
    stats = ran.stats
    var queries = table_queries(specs)
    queries += [
      "SELECT rowid, name, seq FROM sqlite_sequence ORDER BY rowid",
      "SELECT id, n FROM t0 WHERE n IS NOT NULL ORDER BY id",
      "SELECT id, u FROM t0 WHERE u = 'u4' ORDER BY id",
      "SELECT id, a FROM t1 WHERE a IS NOT NULL ORDER BY id",
      "SELECT a, b FROM t2 WHERE b = 'alpha' ORDER BY a",
      "SELECT k, j FROM t3 WHERE r IS NOT NULL",
      "SELECT a, b, c FROM t5 WHERE b = 'a' ORDER BY a",
    ]
    stats = verify_database(stats, label, odb, ran.connection.snapshot, dir / (label + "_verify.db"), queries)?
    let _ = odb.close()?
  }
  Ok(stats)
}

pure rows_match_keys(left: List[List[Str]], right: List[List[Str]]) -> Bool {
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

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = sorted_rows([["i1", "ta"], ["i2", "tb"]])
  let equal = sorted_rows([["i2", "tb"], ["i1", "ta"]])
  let changed_value = sorted_rows([["i1", "ta"], ["i2", "tc"]])
  let changed_type = sorted_rows([["i1", "ta"], ["r2", "tb"]])
  let short = sorted_rows([["i1", "ta"]])
  let extra = sorted_rows([["i1", "ta"], ["i2", "tb"], ["i3", "tc"]])
  let caught = rows_match_keys(expected, equal) and !rows_match_keys(expected, changed_value) and !rows_match_keys(expected, changed_type) and !rows_match_keys(expected, short) and !rows_match_keys(expected, extra)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, refusals: next.refusals, negative_checks: stats_in.negative_checks + 1)
}

proc scenario_cte_and_subqueries(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, grp TEXT, qty INTEGER, note TEXT)",
    "INSERT INTO t VALUES(1,'a',10,'one'),(2,'a',20,'two'),(3,'b',30,'three'),(4,'b',40,'four'),(5,'c',50,'five')",
    "CREATE TABLE src(id INTEGER PRIMARY KEY, delta INTEGER, label TEXT)",
    "INSERT INTO src VALUES(1,5,'s1'),(2,NULL,'s2'),(6,99,'absent')",
    "CREATE TABLE adj(id INTEGER PRIMARY KEY, factor INTEGER)",
    "INSERT INTO adj VALUES(4,10),(5,20)",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO u VALUES(1,'x'),(2,'y')",
  ]
  prepare_images(dir, "cte", setup, 4096)?
  let odb = sqlite.open(dir / "cte_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "cte_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "WITH inc AS (SELECT 2 AS delta) UPDATE t SET qty = qty + (SELECT delta FROM inc) WHERE id = 5 RETURNING id, qty",
    "WITH a AS (SELECT 3 AS d), b AS (SELECT d + 1 AS e FROM a) UPDATE t SET qty = qty + (SELECT e FROM b) WHERE id = 1 RETURNING id, qty",
    "WITH lim AS (SELECT 20 AS lo) UPDATE t SET note = 'above' WHERE qty >= (SELECT lo FROM lim) RETURNING id, note",
    "WITH bump(x) AS (VALUES(7)) UPDATE t SET qty = qty + (SELECT x FROM bump) WHERE id = 2 RETURNING id, qty",
    "WITH tag AS (SELECT 'tag' AS s) UPDATE t SET note = (SELECT s FROM tag) WHERE id = 1 RETURNING id, note, (SELECT s FROM tag)",
    "WITH unused AS (SELECT 1 AS x) UPDATE t SET qty = qty WHERE id = 999",
    "WITH q AS (SELECT 1 AS x), q AS (SELECT 2 AS x) UPDATE t SET qty = 1",
    "WITH low AS (SELECT id FROM t WHERE qty < 35) DELETE FROM t WHERE id IN (SELECT id FROM low) RETURNING id",
    "WITH cutoff AS (SELECT 4 AS id) DELETE FROM t WHERE id = (SELECT id FROM cutoff)",
    "WITH c(x) AS (VALUES(2)) UPDATE t SET qty = qty + x FROM c WHERE t.id = c.x RETURNING id, qty",
    "WITH c AS (SELECT id, delta FROM src WHERE delta IS NOT NULL) UPDATE t SET qty = t.qty + c.delta FROM c WHERE c.id = t.id RETURNING id, qty",
    "WITH c AS (SELECT id, delta FROM src) UPDATE t SET qty = qty + c.delta FROM c AS s WHERE s.id = t.id RETURNING id, qty",
    "WITH c AS (SELECT id, label FROM src) UPDATE t SET note = c.label FROM (SELECT id, label FROM c) AS c WHERE c.id = t.id RETURNING id, note",
    "UPDATE t SET qty = t.qty - s.total FROM (SELECT SUM(factor) AS total FROM adj) AS s WHERE t.id = 1 RETURNING id, qty",
    "UPDATE t SET note = s.label FROM (SELECT id, label FROM src) AS s WHERE s.id = t.id RETURNING id, note",
    "UPDATE t SET note = 'none' FROM (SELECT id FROM src WHERE 0) AS s WHERE s.id = t.id RETURNING id, note",
    "UPDATE t SET note = x FROM (SELECT 'lit' AS x, 1 AS k) AS s WHERE s.k = t.id RETURNING id, note",
    "UPDATE t SET (grp, qty) = (SELECT 'z', 99) WHERE id = 5 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT label, delta FROM src WHERE id = 2) WHERE id = 5 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT label, delta FROM src WHERE id = 6) WHERE id = 5 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT 'a', 1 WHERE 0) WHERE id = 5 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT 'a', 1, 2) WHERE id = 5",
    "UPDATE t SET (grp, qty) = (SELECT 'a') WHERE id = 5",
    "UPDATE t SET (grp, qty) = (SELECT 'a' WHERE 0) WHERE id = 5",
    "UPDATE t SET qty = (SELECT 1, 2) WHERE id = 5",
    "UPDATE t SET (grp, qty) = ((SELECT 'p'), (SELECT 8)) WHERE id = 4 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT a, b FROM (SELECT 'w' AS a, 11 AS b)) WHERE id = 3 RETURNING id, grp, qty",
    "WITH two AS (SELECT 'w' AS a, 11 AS b) UPDATE t SET (grp, qty) = (SELECT a, b FROM two) WHERE id = 2 RETURNING id, grp, qty",
    "UPDATE t SET (grp, qty) = (SELECT 'v', 7 FROM (SELECT 1) WHERE t.id = 5) WHERE id = 5 RETURNING id, grp, qty",
    "UPDATE t SET (note, qty) = (SELECT CASE WHEN t.id = 1 THEN 'one!' ELSE 'other' END, t.qty + 1) WHERE id IN (1,2) RETURNING id, note, qty",
    "UPDATE t SET (grp, qty) = (SELECT 'q', 77) FROM (SELECT 1 AS k) AS s WHERE s.k = t.id RETURNING id, grp, qty",
    "UPDATE t SET note = s.label FROM (SELECT id, label FROM src) AS s WHERE t.id = s.id AND s.id = 6",
    "UPDATE t SET note = 'miss' FROM (SELECT id, label FROM src) AS s WHERE s.id = t.id AND s.id = 999 RETURNING id, note",
  ]
  let ran = run_statements(stats, "cte", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id, grp, qty, note FROM t ORDER BY id",
    "SELECT id, delta, label FROM src ORDER BY id",
    "SELECT id, factor FROM adj ORDER BY id",
    "SELECT id, v FROM u ORDER BY id",
  ]
  stats = verify_database(stats, "cte", odb, ran.connection.snapshot, dir / "cte_verify.db", queries)?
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
  stats = scenario_core(stats, dir)?
  stats = scenario_without_rowid(stats, dir)?
  stats = scenario_update_from(stats, dir)?
  stats = scenario_cte_and_subqueries(stats, dir)?
  stats = scenario_large(stats, dir)?
  stats = scenario_refusals(stats, dir)?
  stats = scenario_random(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} refusals={stats.refusals} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
