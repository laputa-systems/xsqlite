##! Reference comparison of PRAGMA defer_foreign_keys and PRAGMA recursive_triggers against SQLite 3.54.1 through the engine: flag reads and writes, SQLite boolean conversions, transaction commit, rollback and savepoint release resets, failed commit and release keeping the flag, switching the flag off forgetting pending deferred violations, autocommit statements that reach the database clearing the flag, recursive trigger programs, and a negative control.

use src.api.engine as engine
use src.api.pragma as pragma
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
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, refusals: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}
type TableSpec = {name: Str, without_rowid: Bool}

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

pure quote_ident(name: Str) -> Str {
  "\"" + name.replace("\"", with: "\"\"") + "\""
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



proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, foreign_keys: Bool) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: foreign_keys, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: pragma.encode(pragma.defaults()), attached: [])
}

proc parse_any(sql_text: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "empty statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  Ok(parsed)
}

pure parsed_returns_rows(parsed: ast.Parsed) -> Bool {
  match parsed.statement {
    ast.Query(_) => true,
    ast.RunPragma(item) => item.argument == null,
    else => false,
  }
}

proc oracle_step(odb, sql_text: Str, returns_rows: Bool, parameters: List[value.Value]) -> Result[StepResult] {
  let _ = returns_rows
  var binds: List[Bind] = []
  for item in parameters {
    binds += [bind_value(item)]
  }
  match odb.query(sql_text, binds) {
    Ok(answer) => {
      let fields = oracle_fields(odb)?
      let rows = keys_from_sqlite_rows(answer.rows)
      Ok(StepResult(ok: true, code: 0, message: "", fields: fields, columns: answer.columns, rows: rows))
    },
    Err(error) => {
      if error.message.find("query requires a statement with result columns") != null {
        match odb.execute(sql_text, binds) {
          Ok(_changed) => {
            let fields = oracle_fields(odb)?
            Ok(StepResult(ok: true, code: 0, message: "", fields: fields, columns: [], rows: []))
          },
          Err(execute_error) => Ok(StepResult(ok: false, code: oracle_error_code(execute_error.message), message: oracle_error_message(execute_error.message), fields: [], columns: [], rows: [])),
        }
      } else {
        Ok(StepResult(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message), fields: [], columns: [], rows: []))
      }
    },
  }
}

proc statement_failure_cause(failed: engine.StatementFailure) -> failure.DbError {
  match failed {
    engine.StatementFailure.Failed {connection: _, cause} => cause,
  }
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[NativeStep] {
  match engine.step(connection, parsed, parameters) {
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

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let parsed = parse_any(sql_text)?
  let returns_rows = parsed_returns_rows(parsed)
  let oracle = oracle_step(odb, sql_text, returns_rows, [])?
  let native = native_step(connection, parsed, [])?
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
  Ok(PairReturn(stats: stats, connection: native.connection))
}

proc run_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[Str]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  while index < statements.len() {
    let sql_text = statements[index]
    let step = compare_statement(stats, label + f" op{index}", odb, connection, sql_text)?
    stats = step.stats
    connection = step.connection
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc scenario_defer_lifecycle(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE dp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE dc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) DEFERRABLE INITIALLY DEFERRED)",
    "INSERT INTO p VALUES(1),(2),(3)",
    "INSERT INTO c VALUES(10,1)",
    "INSERT INTO dp VALUES(1),(2)",
    "INSERT INTO dc VALUES(20,1)",
  ]
  prepare_images(dir, "defer", setup, 4096)?
  let odb = sqlite.open(dir / "defer_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys = ON")?
  let start_snapshot = source.open_quiescent(dir / "defer_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers = ON",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers",
    "PRAGMA defer_foreign_keys = OFF",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = ON",
    "DELETE FROM p WHERE id = 2",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "SELECT id FROM p ORDER BY id",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA table_info(p)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "SELECT 1",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "WITH c AS (SELECT 1 AS x) SELECT x FROM c",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "SELECT * FROM missing",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "INSERT INTO p VALUES(4)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "CREATE TABLE IF NOT EXISTS p(id INTEGER PRIMARY KEY)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA recursive_triggers(x)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA defer_foreign_keys(x)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "BEGIN",
    "PRAGMA defer_foreign_keys",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "DELETE FROM p WHERE id = 1",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "DELETE FROM p WHERE id = 1",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "SELECT count(*) FROM p",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "SELECT count(*) FROM p",
    "BEGIN",
    "PRAGMA defer_foreign_keys = ON",
    "DELETE FROM p WHERE id = 1",
    "PRAGMA defer_foreign_keys = OFF",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "SELECT count(*) FROM p",
    "BEGIN",
    "SAVEPOINT s1",
    "PRAGMA defer_foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "RELEASE s1",
    "PRAGMA defer_foreign_keys",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "SAVEPOINT s2",
    "PRAGMA defer_foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "ROLLBACK TO s2",
    "PRAGMA defer_foreign_keys",
    "RELEASE s2",
    "PRAGMA defer_foreign_keys",
    "SAVEPOINT s3",
    "PRAGMA defer_foreign_keys = ON",
    "DELETE FROM dp WHERE id = 1",
    "RELEASE s3",
    "PRAGMA defer_foreign_keys",
    "SELECT count(*) FROM dp",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "SELECT count(*) FROM dp",
    "BEGIN",
    "DELETE FROM dp WHERE id = 2",
    "COMMIT",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = 1",
    "DELETE FROM dp WHERE id = 1",
    "COMMIT",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA recursive_triggers",
  ]
  let ran = run_statements(stats, "defer", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id FROM p ORDER BY id",
    "SELECT id, pid FROM c ORDER BY id",
    "SELECT id FROM dp ORDER BY id",
    "SELECT id, pid FROM dc ORDER BY id",
  ]
  stats = verify_database(stats, "defer", odb, ran.connection.snapshot, dir / "defer_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = sorted_rows([["i1", "ta"], ["i2", "tb"]])
  let equal = sorted_rows([["i2", "tb"], ["i1", "ta"]])
  let changed_value = sorted_rows([["i1", "ta"], ["i2", "tc"]])
  let short = sorted_rows([["i1", "ta"]])
  let caught = rows_match_keys(expected, equal) and !rows_match_keys(expected, changed_value) and !rows_match_keys(expected, short)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, refusals: next.refusals, negative_checks: stats_in.negative_checks + 1)
}

proc scenario_recursive_persistence(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE cnt(id INTEGER PRIMARY KEY, n INTEGER)",
    "INSERT INTO cnt VALUES(1, 0)",
    "CREATE TRIGGER cnt_up AFTER UPDATE ON cnt WHEN NEW.n < 5 BEGIN UPDATE cnt SET n = n + 1 WHERE id = NEW.id; END",
  ]
  prepare_images(dir, "rec", setup, 4096)?
  let odb = sqlite.open(dir / "rec_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "rec_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "PRAGMA recursive_triggers",
    "BEGIN",
    "PRAGMA recursive_triggers = ON",
    "PRAGMA recursive_triggers",
    "ROLLBACK",
    "PRAGMA recursive_triggers",
    "UPDATE cnt SET n = 2 WHERE id = 1",
    "SELECT id, n FROM cnt ORDER BY id",
    "BEGIN",
    "PRAGMA recursive_triggers = OFF",
    "COMMIT",
    "PRAGMA recursive_triggers",
    "UPDATE cnt SET n = 0 WHERE id = 1",
    "SELECT id, n FROM cnt ORDER BY id",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA recursive_triggers",
  ]
  let ran = run_statements(stats, "rec", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id, n FROM cnt ORDER BY id",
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
  stats = scenario_defer_lifecycle(stats, dir)?
  stats = scenario_recursive_persistence(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
