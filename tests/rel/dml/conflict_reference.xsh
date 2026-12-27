##! Reference comparison of conflict resolution for INSERT and UPDATE against SQLite 3.54.1: OR IGNORE/REPLACE/ABORT/FAIL/ROLLBACK, constraint-level ON CONFLICT clauses, REPLACE deletion choices and deferred deletes, NOT NULL default replacement, upsert DO NOTHING and DO UPDATE with WHERE, excluded, several targets and target errors, WITHOUT ROWID, STRICT, AUTOINCREMENT sequence effects, RETURNING, snapshot and field preservation, seeded random statements, refusals by name and a negative control.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.dml.conflict as dml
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
type RefusalCase = {sql: Str, feature: Str, part: Str}
type ParamStmt = {sql: Str, parameters: List[value.Value]}
type GenText = {text: Str, state: Int}
type RandomDraw = {value: Int, state: Int, text: Str}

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
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, refusals: stats.refusals, negative_checks: stats.negative_checks)
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure cell_key(cell) -> Str {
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

proc oracle_step(odb, sql_text: Str, has_returning: Bool, parameters: List[value.Value]) -> Result[StepResult] {
  var binds: List[Bind] = []
  for item in parameters {
    binds += [bind_value(item)]
  }
  var ok = true
  var code = 0
  var msg = ""
  var columns: List[Str] = []
  var rows: List[List[Str]] = []
  if has_returning {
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
      Ok(_changed) => {},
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

pure parsed_has_returning(parsed: ast.Parsed) -> Bool {
  match parsed.statement {
    ast.InsertRows(insert) => insert.returning.len() > 0,
    ast.UpdateRows(update) => update.returning.len() > 0,
    else => false,
  }
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[NativeStep] {
  match parsed.statement {
    ast.InsertRows(insert) => {
      match dml.run_insert(connection, insert, parameters) {
        Ok(execution) => {
          var rows: List[List[Str]] = []
          for row in execution.cursor.rows {
            var cells: List[Str] = []
            for item in row { cells += [value_key(item)] }
            rows += [cells]
          }
          let next = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows)
          Ok(NativeStep(result: result, connection: next))
        },
        Err(error) => {
          match error {
            dml.DmlFailure.Failed {connection: next, cause} => {
              let code = failure.result_code(cause).extended
              let result = StepResult(ok: false, code: code, message: native_message(cause), fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: next))
            },
          }
        },
      }
    },
    ast.UpdateRows(update) => {
      match dml.run_update(connection, update, parameters) {
        Ok(execution) => {
          var rows: List[List[Str]] = []
          for row in execution.cursor.rows {
            var cells: List[Str] = []
            for item in row { cells += [value_key(item)] }
            rows += [cells]
          }
          let next = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows)
          Ok(NativeStep(result: result, connection: next))
        },
        Err(error) => {
          match error {
            dml.DmlFailure.Failed {connection: next, cause} => {
              let code = failure.result_code(cause).extended
              let result = StepResult(ok: false, code: code, message: native_message(cause), fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: next))
            },
          }
        },
      }
    },
    else => {
      let result = StepResult(ok: false, code: 1, message: "unsupported statement in conflict reference", fields: [], columns: [], rows: [])
      Ok(NativeStep(result: result, connection: connection))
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

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str, parameters: List[value.Value]) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let has_returning = parsed_has_returning(parsed)
  let oracle = oracle_step(odb, sql_text, has_returning, parameters)?
  let native = native_step(connection, parsed, parameters)?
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
    let step = compare_statement(stats, label + f" op{index}", odb, connection, statements[index], [])?
    stats = step.stats
    connection = step.connection
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc run_param_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[ParamStmt]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  while index < statements.len() {
    let item = statements[index]
    let step = compare_statement(stats, label + f" p{index}", odb, connection, item.sql, item.parameters)?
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

proc scenario_core(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 7, c INT CHECK(c > 0) DEFAULT 1)",
    "CREATE INDEX t_n ON t(n)",
    "INSERT INTO t VALUES(1,'a',10,1),(2,'b',20,2),(3,'c',30,3)",
    "CREATE TABLE src(id INTEGER PRIMARY KEY, u TEXT, n INT, c INT)",
    "INSERT INTO src VALUES(4,'d',40,4),(5,'a',50,5),(6,'f',60,6),(7,'g',NULL,7),(8,'h',80,0)",
    "CREATE TABLE comp(a TEXT, b TEXT, v INT, UNIQUE(a, b))",
    "INSERT INTO comp VALUES('a','1',10),('a','2',20),('b','1',30)",
    "CREATE TABLE cc(a INT UNIQUE ON CONFLICT IGNORE, b INT NOT NULL ON CONFLICT REPLACE DEFAULT 9, c INT UNIQUE ON CONFLICT FAIL)",
    "INSERT INTO cc VALUES(1,1,1),(2,2,2)",
    "CREATE TABLE ci(a INT UNIQUE ON CONFLICT REPLACE, b INT NOT NULL ON CONFLICT IGNORE, c INT)",
    "INSERT INTO ci VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE cx(a INT UNIQUE ON CONFLICT REPLACE, b INT UNIQUE ON CONFLICT IGNORE, c INT)",
    "INSERT INTO cx VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE cy(a INT UNIQUE ON CONFLICT REPLACE, b INT UNIQUE ON CONFLICT FAIL, c INT)",
    "INSERT INTO cy VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE cz(a INT UNIQUE ON CONFLICT IGNORE, b INT UNIQUE ON CONFLICT ABORT, c INT)",
    "INSERT INTO cz VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE st(id INTEGER PRIMARY KEY, i INT, b BLOB) STRICT",
    "INSERT INTO st VALUES(1,1,x'00')",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO wr VALUES('a',1,'u1'),('b',2,'u2'),('c',3,'u3')",
    "CREATE TABLE ai(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, n INT NOT NULL DEFAULT 5 CHECK(n > 0))",
    "INSERT INTO ai(id, k, n) VALUES(5,'a',1)",
    "CREATE TABLE defs(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT NOT NULL DEFAULT 7, b TEXT UNIQUE DEFAULT 'dflt')",
  ]
  prepare_images(dir, "core", setup, 4096)?
  let odb = sqlite.open(dir / "core_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "core_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT OR IGNORE INTO t VALUES(1,'z',99,9)",
    "INSERT OR IGNORE INTO t VALUES(4,'b',40,4)",
    "INSERT OR IGNORE INTO t VALUES(4,'d',NULL,4)",
    "INSERT OR IGNORE INTO t VALUES(4,'d',40,0)",
    "INSERT OR IGNORE INTO t VALUES(4,'d',40,4),(5,'e',50,5),(6,'a',60,6),(7,'f',70,7)",
    "INSERT OR IGNORE INTO t SELECT id, u, n, c FROM src",
    "INSERT OR ABORT INTO t VALUES(9,'i',90,9),(10,'a',100,10)",
    "INSERT OR FAIL INTO t VALUES(11,'j',110,11),(12,'a',120,12),(13,'k',130,13)",
    "INSERT OR FAIL INTO t VALUES(12,'a',120,12)",
    "INSERT OR IGNORE INTO t VALUES(14,'l',140,14),(15,'m',150,0)",
    "INSERT INTO t VALUES(15,'m',150,15),(17,'n',170,17),(18,'o',180,18)",
    "INSERT OR IGNORE INTO t VALUES(15,'p',150,150),(19,'p',190,19)",
    "INSERT OR REPLACE INTO t VALUES(1,'A',11,2)",
    "INSERT OR REPLACE INTO t VALUES(19,'b',22,2)",
    "INSERT OR REPLACE INTO t VALUES(20,NULL,40,4)",
    "INSERT OR REPLACE INTO t VALUES(21,'q',120,0)",
    "INSERT OR REPLACE INTO t VALUES(22,'r',1,1),(23,'s',2,2),(22,'t',3,3) RETURNING id, u, n, c",
    "INSERT OR REPLACE INTO t VALUES(22,'u',4,4) RETURNING id, u",
    "INSERT OR ABORT INTO t VALUES(24,'v',10,1),(25,'a',10,1)",
    "INSERT OR ABORT INTO t VALUES(24,'v',10,1)",
    "INSERT OR ROLLBACK INTO t VALUES(26,'w',10,1),(27,'a',10,1)",
    "INSERT INTO t VALUES(28,'x',10,1)",
    "INSERT INTO comp VALUES('a','1',11)",
    "INSERT INTO comp VALUES('a','1',12) RETURNING a, b, v",
    "INSERT OR REPLACE INTO comp VALUES('a','1',13),('a','2',14),('b','2',15) RETURNING a, b, v",
    "INSERT OR IGNORE INTO comp VALUES('a','2',99),('c','3',33),('b','1',98) RETURNING a, b, v",
    "INSERT INTO comp VALUES('c','3',34) ON CONFLICT(a, b) DO NOTHING RETURNING a, b, v",
    "INSERT INTO comp VALUES('c','3',35) ON CONFLICT(b, a) DO UPDATE SET v = excluded.v + comp.v RETURNING a, b, v",
    "INSERT INTO comp VALUES('d','4',40) ON CONFLICT(a, b) DO UPDATE SET v = excluded.v RETURNING a, b, v",
    "INSERT INTO cc VALUES(1,3,3)",
    "INSERT INTO cc VALUES(4,5,1)",
    "INSERT INTO cc VALUES(3,NULL,3) RETURNING rowid, a, b, c",
    "INSERT INTO cc VALUES(1,1,1)",
    "INSERT OR IGNORE INTO cc VALUES(5,6,3)",
    "INSERT OR REPLACE INTO cc VALUES(1,3,3)",
    "INSERT OR FAIL INTO cc VALUES(6,6,6),(1,7,7)",
    "INSERT INTO ci VALUES(1,4,4) RETURNING rowid, a, b, c",
    "INSERT INTO ci VALUES(4,NULL,4) RETURNING rowid, a, b, c",
    "INSERT INTO ci VALUES(4,4,4)",
    "INSERT INTO ci VALUES(1,1,1)",
    "INSERT INTO cx VALUES(3,3,9)",
    "INSERT INTO cx VALUES(4,1,9)",
    "INSERT OR IGNORE INTO cx VALUES(1,2,9)",
    "INSERT INTO cx VALUES(1,2,9)",
    "INSERT INTO cy VALUES(4,4,9),(1,1,9)",
    "INSERT INTO cy VALUES(5,2,9)",
    "INSERT INTO cz VALUES(4,2,9)",
    "INSERT INTO cz VALUES(1,1,9)",
    "INSERT OR IGNORE INTO st VALUES(2,'bad',x'')",
    "INSERT OR REPLACE INTO st VALUES(2,'bad',x'')",
    "INSERT OR FAIL INTO st VALUES(2,'bad',x'')",
    "INSERT OR IGNORE INTO st VALUES(2,2,x'')",
    "INSERT INTO wr VALUES('a',9,'u9')",
    "INSERT OR IGNORE INTO wr VALUES('a',9,'u9')",
    "INSERT OR IGNORE INTO wr VALUES('d',4,NULL)",
    "INSERT OR REPLACE INTO wr VALUES('b',9,'u3') RETURNING k, v, u",
    "INSERT OR IGNORE INTO wr VALUES('c',9,'u1')",
    "INSERT OR FAIL INTO wr VALUES('d',4,'u4'),('a',9,'u9')",
    "INSERT INTO wr VALUES('e',5,'u1') ON CONFLICT(u) DO UPDATE SET v = excluded.v + wr.v RETURNING k, v, u",
    "INSERT INTO wr VALUES('f',6,'u2') ON CONFLICT(k) DO NOTHING RETURNING k",
    "INSERT OR REPLACE INTO ai(k, n) VALUES('a', 2)",
    "INSERT OR IGNORE INTO ai(k, n) VALUES('b', NULL)",
    "INSERT OR IGNORE INTO ai(k, n) VALUES('b', -1)",
    "INSERT OR IGNORE INTO ai(id, k, n) VALUES(5, 'c', 2)",
    "INSERT OR FAIL INTO ai(k, n) VALUES('d', 4), ('a', 5)",
    "INSERT INTO ai(k, n) VALUES('e', 6) RETURNING id, k, n",
    "INSERT INTO ai(k, n) VALUES('a', 7) ON CONFLICT(k) DO UPDATE SET n = excluded.n RETURNING id, k, n",
    "INSERT INTO ai(k, n) VALUES('f', 8) ON CONFLICT(k) DO NOTHING RETURNING id",
    "UPDATE OR IGNORE t SET u = 'b' WHERE id = 1",
    "UPDATE OR IGNORE t SET n = CASE WHEN id = 2 THEN 0 ELSE n + 1 END WHERE id IN (1, 2)",
    "UPDATE OR IGNORE t SET u = 'b' WHERE id = 23",
    "UPDATE OR REPLACE t SET u = 'A' WHERE id = 23 RETURNING id, u",
    "UPDATE OR REPLACE t SET u = 'U1', u = 'U2' WHERE id = 22 RETURNING id, u",
    "UPDATE OR REPLACE t SET n = 0 WHERE id = 2",
    "UPDATE OR ABORT t SET n = n + 100 WHERE id IN (2, 3)",
    "UPDATE OR ABORT t SET c = CASE WHEN id = 2 THEN 0 ELSE c END WHERE id IN (2, 3)",
    "UPDATE OR FAIL t SET c = CASE WHEN id = 2 THEN 0 ELSE c + 1 END WHERE id IN (2, 3)",
    "UPDATE OR ROLLBACK t SET c = 0 WHERE id = 2",
    "UPDATE cc SET a = 2 WHERE a = 1",
    "UPDATE cc SET b = NULL WHERE a = 2 RETURNING rowid, a, b",
    "UPDATE ci SET b = NULL WHERE a = 2",
    "UPDATE cx SET b = 1 WHERE a = 2",
    "UPDATE cy SET b = 1 WHERE a = 2",
    "UPDATE cz SET b = 2 WHERE a = 1",
    "UPDATE wr SET u = 'u2' WHERE k = 'a'",
    "UPDATE OR IGNORE wr SET u = 'u2' WHERE k = 'a'",
    "UPDATE OR REPLACE wr SET u = 'u2' WHERE k = 'a' RETURNING k, v, u",
    "UPDATE OR REPLACE wr SET k = 'z' WHERE k = 'b' RETURNING k, v, u",
    "UPDATE OR FAIL wr SET v = v + 1, k = CASE WHEN k = 'z' THEN 'c' ELSE k END WHERE k IN ('a', 'z')",
    "UPDATE OR REPLACE st SET i = 'bad' WHERE id = 1",
    "UPDATE OR IGNORE st SET i = 'bad' WHERE id = 1",
    "UPDATE OR IGNORE ai SET n = NULL WHERE id = 5",
    "UPDATE OR REPLACE ai SET n = NULL WHERE id = 5",
    "INSERT OR IGNORE INTO defs DEFAULT VALUES RETURNING id, a, b",
    "INSERT OR REPLACE INTO defs DEFAULT VALUES RETURNING id, a, b",
    "INSERT OR FAIL INTO defs DEFAULT VALUES RETURNING id, a, b",
    "INSERT OR ABORT INTO defs DEFAULT VALUES",
    "INSERT OR ROLLBACK INTO defs DEFAULT VALUES",
    "INSERT INTO defs DEFAULT VALUES ON CONFLICT DO NOTHING",
    "INSERT OR IGNORE INTO defs(a, b) VALUES(NULL, 'x') RETURNING id, a, b",
    "INSERT INTO defs(a, b) VALUES(3, 'y') ON CONFLICT(b) DO UPDATE SET a = excluded.a RETURNING id, a, b",
  ]
  let ran = run_statements(stats, "core", odb, connection, statements)?
  stats = ran.stats
  let params = [
    ParamStmt(sql: "INSERT OR IGNORE INTO t VALUES(?1, ?2, ?3, ?4)", parameters: [value.SqlInt(1), value.SqlText(bytes.from_text("dup")), value.SqlInt(1), value.SqlInt(1)]),
    ParamStmt(sql: "INSERT INTO t VALUES(?1, ?2, ?3, ?4) ON CONFLICT(id) DO UPDATE SET n = excluded.n RETURNING id, n", parameters: [value.SqlInt(1), value.SqlText(bytes.from_text("q")), value.SqlInt(77), value.SqlInt(1)]),
    ParamStmt(sql: "INSERT INTO comp VALUES(?1, ?2, ?3) ON CONFLICT(a, b) DO UPDATE SET v = ?4 RETURNING a, b, v", parameters: [value.SqlText(bytes.from_text("a")), value.SqlText(bytes.from_text("1")), value.SqlInt(1), value.SqlInt(88)]),
    ParamStmt(sql: "UPDATE OR IGNORE t SET u = ?1 WHERE id = ?2 RETURNING id, u", parameters: [value.SqlText(bytes.from_text("b")), value.SqlInt(2)]),
    ParamStmt(sql: "UPDATE OR FAIL t SET n = ?1 WHERE id = ?2", parameters: [value.SqlInt(500), value.SqlInt(3)]),
    ParamStmt(sql: "INSERT INTO t VALUES(?1, ?2, ?3, ?4) ON CONFLICT(id) DO UPDATE SET u = excluded.u WHERE excluded.n > t.n RETURNING id, u, n", parameters: [value.SqlInt(1), value.SqlText(bytes.from_text("new")), value.SqlInt(999), value.SqlInt(1)]),
  ]
  let ran_params = run_param_statements(stats, "core", odb, ran.connection, params)?
  stats = ran_params.stats
  var specs: List[TableSpec] = []
  for name in ["t", "src", "comp", "cc", "ci", "cx", "cy", "cz", "st", "wr", "ai", "defs"] {
    specs += [TableSpec(name: name, without_rowid: name == "wr")]
  }
  var queries = table_queries(specs)
  queries += ["SELECT name, seq FROM sqlite_sequence ORDER BY name", "SELECT id, u FROM t WHERE u IS NOT NULL ORDER BY id", "SELECT k, v FROM wr WHERE u = 'u2' ORDER BY k"]
  stats = verify_database(stats, "core", odb, ran_params.connection.snapshot, dir / "core_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_error_precedence(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 7)",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, j INT, v TEXT, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO t VALUES(1,'a',10)",
    "INSERT INTO wr VALUES('a',1,'u1','x1')",
  ]
  prepare_images(dir, "prec", setup, 4096)?
  let odb = sqlite.open(dir / "prec_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "prec_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT INTO wr VALUES('f',1,'dup') RETURNING rowid",
    "INSERT INTO wr VALUES('f',1,'dup') RETURNING nope",
    "INSERT INTO t(id, u) VALUES(2) RETURNING nope",
    "INSERT INTO t(id) VALUES(2, 'b') RETURNING nope",
    "INSERT INTO t(id) DEFAULT VALUES RETURNING nope",
    "INSERT INTO t DEFAULT VALUES RETURNING nope",
    "INSERT INTO t(nope) VALUES(2, 3) RETURNING nope2",
    "INSERT INTO t(id, u) SELECT id FROM t RETURNING nope",
    "INSERT INTO t SELECT id FROM t RETURNING nope",
    "INSERT INTO t(id) SELECT id FROM t RETURNING nope",
    "INSERT INTO t(id, u) SELECT id, u FROM t WHERE 1 ON CONFLICT(nope) DO NOTHING",
    "INSERT INTO t(id, u) SELECT 9, 'z' ON CONFLICT(nope) DO NOTHING RETURNING nope2",
    "INSERT INTO t(id, u) VALUES(9) ON CONFLICT(nope) DO NOTHING",
    "INSERT INTO t(id, u) VALUES(9, 'z') ON CONFLICT(nope) DO NOTHING RETURNING nope2",
    "INSERT INTO t(id, u) VALUES(9, 'z') ON CONFLICT(id) DO UPDATE SET nope = 1 RETURNING nope2",
    "INSERT INTO t(id) SELECT nope RETURNING nope2",
    "INSERT INTO t(id) SELECT abs(-9223372036854775808) RETURNING nope",
    "INSERT INTO t(id, u) VALUES(2, 'b') RETURNING id, u",
    "INSERT INTO wr VALUES('f',1,'dup','x2') RETURNING k, j",
    "INSERT INTO t(id) SELECT id FROM t WHERE id = 1 RETURNING id",
    "INSERT INTO t DEFAULT VALUES RETURNING *",
  ]
  let ran = run_statements(stats, "prec", odb, connection, statements)?
  stats = ran.stats
  let specs = [TableSpec(name: "t", without_rowid: false), TableSpec(name: "wr", without_rowid: true)]
  let queries = table_queries(specs)
  stats = verify_database(stats, "prec", odb, ran.connection.snapshot, dir / "prec_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_upsert(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE u(id INTEGER PRIMARY KEY, k TEXT UNIQUE, v INT NOT NULL DEFAULT 5, tag TEXT DEFAULT 'd', r REAL, n INT)",
    "INSERT INTO u VALUES(1,'a',10,'x',1.5,3),(2,'b',20,'y',2.5,4)",
    "CREATE TABLE m(id INTEGER PRIMARY KEY, a TEXT UNIQUE, b TEXT UNIQUE)",
    "INSERT INTO m VALUES(1,'a1','b1'),(2,'a2','b2')",
    "CREATE TABLE col(a TEXT COLLATE NOCASE, b TEXT, c TEXT, UNIQUE(c COLLATE RTRIM, b DESC))",
    "INSERT INTO col VALUES('aa','bb','cc  ')",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO wr VALUES('a',1,'u1'),('b',2,'u2')",
    "CREATE TABLE ai(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, v INT)",
    "INSERT INTO ai(id, k, v) VALUES(5,'a',1)",
    "CREATE TABLE ac(id INTEGER PRIMARY KEY, k TEXT UNIQUE, n INT NOT NULL DEFAULT 7 CHECK(n > 0))",
    "INSERT INTO ac VALUES(1,'a',10),(2,'b',20)",
  ]
  prepare_images(dir, "ups", setup, 4096)?
  let odb = sqlite.open(dir / "ups_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "ups_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT INTO u VALUES(1,'z',99,'q',0,0) ON CONFLICT DO NOTHING",
    "INSERT INTO u VALUES(1,'z',99,'q',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING *",
    "INSERT INTO u(id) VALUES(1) ON CONFLICT(id) DO UPDATE SET v = excluded.v, tag = excluded.tag || '!' RETURNING id, k, v, tag",
    "INSERT INTO u VALUES(2,'b',20,'y',2.5,4) ON CONFLICT(id) DO UPDATE SET tag = excluded.tag RETURNING id, k, v, tag",
    "INSERT INTO u(id, k, v, tag) VALUES(3,'c',30,'z') ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, k, v, tag",
    "INSERT INTO u VALUES(1,'a',1,'small',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v WHERE excluded.v > u.v RETURNING id, v",
    "INSERT INTO u VALUES(1,'a',1,'small',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v + u.v, tag = 'added' RETURNING id, k, v, tag",
    "INSERT INTO u VALUES(1,'a2',2,'u',0,0) ON CONFLICT(id) DO UPDATE SET k = excluded.k RETURNING id, k",
    "INSERT INTO u VALUES(1,'b',2,'u',0,0) ON CONFLICT(id) DO UPDATE SET k = excluded.k",
    "INSERT INTO u VALUES(2,'b',NULL,'n',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v",
    "INSERT INTO u VALUES(1,'a',NULL,'c',0,0) ON CONFLICT(id) DO UPDATE SET v = 50 RETURNING id, v",
    "INSERT OR IGNORE INTO u VALUES(1,'a',NULL,'c',0,0) ON CONFLICT(id) DO UPDATE SET v = 50 RETURNING id, v",
    "INSERT INTO u VALUES(1,'a',1,'u1',0,0) ON CONFLICT(id) DO UPDATE SET v = NULL",
    "INSERT OR IGNORE INTO u VALUES(1,'a',1,'u2',0,0) ON CONFLICT(id) DO UPDATE SET k = 'b'",
    "INSERT OR REPLACE INTO u VALUES(1,'a',1,'u3',0,0) ON CONFLICT(id) DO UPDATE SET k = 'b'",
    "INSERT INTO u VALUES(4,'d',40,'w',0,0),(2,'b',222,'upd',0,0),(5,'e',50,'w',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v, tag = excluded.tag RETURNING id, k, v, tag",
    "INSERT INTO u VALUES(1,'a',7,'r',0,0),(6,'f',60,'r',0,0) ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, k, v, tag",
    "INSERT INTO u VALUES(2,'c',2,'u',0,0) ON CONFLICT(id) DO UPDATE SET k = excluded.k RETURNING id, k",
    "INSERT INTO u VALUES(100,NULL,5,'n',0,0) ON CONFLICT(k) DO UPDATE SET v = 1 RETURNING id, k, v",
    "INSERT INTO u VALUES(101,NULL,6,'n2',0,0) ON CONFLICT(k) DO NOTHING RETURNING id, k, v",
    "INSERT INTO u(id, k, v, tag) VALUES(7,'g',70,'s') ON CONFLICT(k) DO UPDATE SET v = excluded.v RETURNING id, k, v, tag",
    "INSERT INTO u SELECT 8, 'h', 80, 'sel', 0, 0 ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, k, v",
    "INSERT INTO u SELECT 1, 'i', 99, 'sel', 0, 0 ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, k, v",
    "INSERT INTO u(k, v, r, n) VALUES('a', '7', 8, '9.5') ON CONFLICT(k) DO UPDATE SET v = typeof(excluded.v) || '/' || excluded.v, r = typeof(excluded.r) || '/' || excluded.r, n = typeof(excluded.n) || '/' || excluded.n RETURNING v, r, n",
    "INSERT INTO u(id, k, v, r, n, tag) VALUES(1, 'b', '7', '8', '9.5', '11') ON CONFLICT(id) DO UPDATE SET v = typeof(excluded.v) || '/' || excluded.v, r = typeof(excluded.r) || '/' || excluded.r, n = typeof(excluded.n) || '/' || excluded.n RETURNING v, r, n, tag",
    "INSERT INTO u(id, k) VALUES(1, 'a') ON CONFLICT(id) DO UPDATE SET v = coalesce(excluded.id, 99) RETURNING id, v",
    "INSERT INTO u(k) VALUES('a') ON CONFLICT(k) DO UPDATE SET v = coalesce(excluded.rowid, 99) RETURNING id, v",
    "INSERT INTO u(id) VALUES(1) ON CONFLICT(id) DO UPDATE SET v = typeof(excluded.v) || ':' || excluded.v || ':' || excluded.tag RETURNING id, v",
    "INSERT INTO u(k, v) VALUES('a', 20) ON CONFLICT(k) DO UPDATE SET v = excluded.v + u.v, k = excluded.k RETURNING id, k, v",
    "INSERT INTO u AS p(id, k, v) VALUES(1, 'a', 9) ON CONFLICT(id) DO UPDATE SET v = p.v + excluded.v RETURNING id, k, v",
    "INSERT INTO u AS p(id, k, v) VALUES(1, 'a', 9) ON CONFLICT(id) DO UPDATE SET v = t.v + excluded.v",
    "INSERT INTO u AS p(id, k, v) VALUES(1, 'a', 9) ON CONFLICT(id) DO UPDATE SET v = excluded.v WHERE excluded.v > p.v RETURNING id, v",
    "INSERT INTO u AS p(id, k, v) VALUES(1, 'a', 5) ON CONFLICT(id) DO UPDATE SET v = 9 RETURNING p.id",
    "INSERT INTO u(id, k, v) VALUES(1, 'a', 5) ON CONFLICT(id) DO UPDATE SET v = q.v",
    "INSERT INTO u(id, k, v) VALUES(1, 'a', 5) ON CONFLICT(id) DO UPDATE SET v = excluded.nope",
    "INSERT INTO u(id, k, v) VALUES(1, 'a', 5) ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, excluded.v",
    "INSERT INTO u DEFAULT VALUES ON CONFLICT DO NOTHING",
    "INSERT INTO u VALUES(1,'a',1,'z',0,0) ON CONFLICT(nope) DO NOTHING",
    "INSERT INTO u VALUES(1,'a',1,'z',0,0) ON CONFLICT(lower(k)) DO NOTHING",
    "INSERT INTO u VALUES(1,'a',1,'z',0,0) ON CONFLICT(v) DO NOTHING",
    "INSERT INTO u VALUES(9,'j',9,'j',0,0) ON CONFLICT(k) DO NOTHING",
    "INSERT INTO u VALUES(1,'z',99,'q',0,0) ON CONFLICT(k) DO UPDATE SET v = 1 ON CONFLICT(id) DO UPDATE SET v = 2",
    "INSERT INTO u VALUES(1,'a',9,'q',0,0) ON CONFLICT(k) DO UPDATE SET v = 1 ON CONFLICT(id) DO UPDATE SET v = 2 RETURNING id, v",
    "INSERT INTO m VALUES(3,'a1','b2') ON CONFLICT(a) DO UPDATE SET b = 'x1' ON CONFLICT(b) DO UPDATE SET a = 'x2' RETURNING *",
    "INSERT INTO m VALUES(4,'a1','b2') ON CONFLICT(b) DO UPDATE SET a = 'y2' ON CONFLICT(a) DO UPDATE SET b = 'y1' RETURNING *",
    "INSERT INTO m VALUES(5,'a1','b2') ON CONFLICT DO UPDATE SET a = 'x' RETURNING *",
    "INSERT INTO m VALUES(6,'a3','b2') ON CONFLICT(a) DO UPDATE SET b = 'x' RETURNING *",
    "INSERT INTO m VALUES(7,'a4','b2') ON CONFLICT(b) DO UPDATE SET a = 'x' RETURNING *",
    "INSERT OR IGNORE INTO m VALUES(8,'a5','b2') ON CONFLICT(a) DO UPDATE SET b = 'y' RETURNING *",
    "INSERT OR REPLACE INTO m VALUES(3,'a3','b1') ON CONFLICT(a) DO NOTHING RETURNING id, a, b",
    "INSERT OR REPLACE INTO m VALUES(3,'a1','b9') ON CONFLICT(a) DO NOTHING RETURNING id, a, b",
    "INSERT OR REPLACE INTO m VALUES(3,'a1','b9') ON CONFLICT(a) DO UPDATE SET b = 'upd' RETURNING id, a, b",
    "INSERT INTO m VALUES(1,'a1','b1'),(2,'a2','b2') ON CONFLICT(id) DO UPDATE SET b = excluded.b RETURNING id, a, b",
    "INSERT INTO m VALUES(1,'a1','b1'),(1,'b9','c9') ON CONFLICT(a) DO UPDATE SET b = excluded.b",
    "INSERT INTO m VALUES(2,'a1','b2') ON CONFLICT(id) DO UPDATE SET a = excluded.a",
    "INSERT INTO m VALUES(10,'a7','b7'),(11,'a7','b8') ON CONFLICT(a) DO UPDATE SET b = excluded.b RETURNING id, a, b",
    "INSERT INTO col VALUES('AA','x','y') ON CONFLICT(a) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('AA','q','w') ON CONFLICT(a COLLATE NOCASE) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('AA','q','w') ON CONFLICT(a COLLATE BINARY) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(b, c) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(b, c COLLATE RTRIM) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(c COLLATE BINARY, b) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(c COLLATE RTRIM, b COLLATE NOCASE) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(c COLLATE RTRIM, b DESC) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(a, a) DO NOTHING RETURNING a",
    "INSERT INTO col VALUES('z','b','c') ON CONFLICT(c) WHERE 1 DO NOTHING RETURNING a",
    "INSERT INTO wr VALUES('a',9,'u3') ON CONFLICT(k) DO UPDATE SET k = 'c', u = excluded.u RETURNING k, v, u",
    "INSERT INTO wr VALUES('b',2,'u2') ON CONFLICT(k) DO NOTHING RETURNING k",
    "INSERT INTO wr VALUES('d',4,'u1') ON CONFLICT(u) DO UPDATE SET v = excluded.v + wr.v RETURNING k, v, u",
    "INSERT INTO wr VALUES('e',5,'u2') ON CONFLICT(k) DO UPDATE SET k = 'f' RETURNING k, v, u",
    "INSERT INTO wr VALUES('a',1,'u1') ON CONFLICT(rowid) DO NOTHING",
    "INSERT INTO wr VALUES('a',1,'u1') ON CONFLICT(nope) DO NOTHING",
    "INSERT INTO ai(k, v) VALUES('a', 2) ON CONFLICT(k) DO UPDATE SET v = excluded.v RETURNING id, k, v",
    "INSERT INTO ai(k, v) VALUES('b', 3) ON CONFLICT(k) DO NOTHING RETURNING id, k, v",
    "INSERT INTO ai(k, v) VALUES('a', 4) ON CONFLICT(k) DO UPDATE SET v = excluded.v WHERE excluded.v > ai.v RETURNING id, k, v",
    "INSERT INTO ai(k, v) VALUES('a', 1) ON CONFLICT(k) DO UPDATE SET v = 9 WHERE excluded.v > ai.v RETURNING id, k, v",
    "INSERT INTO ai(k, v) VALUES('c', 5) RETURNING id, k, v",
    "INSERT INTO ac(id, k, n) VALUES(1, 'a', 9) ON CONFLICT(id) DO UPDATE SET n = excluded.n RETURNING id, k, n",
    "INSERT INTO ac(id, k, n) VALUES(1, 'a', 1) ON CONFLICT(id) DO UPDATE SET n = excluded.n WHERE excluded.n > ac.n RETURNING id, k, n",
    "INSERT INTO ac(id, k, n) VALUES(3, 'c', 30) ON CONFLICT(k) DO UPDATE SET n = excluded.n + ac.n RETURNING id, k, n",
    "INSERT INTO ac(id, k, n) VALUES(4, 'd', 1) ON CONFLICT(id) DO UPDATE SET n = 0 RETURNING id, n",
    "INSERT INTO ac(id, k, n) VALUES(5, 'e', 1) ON CONFLICT(id) DO UPDATE SET k = 'b' RETURNING id, k, n",
    "INSERT INTO ac(id, k, n) VALUES(3, 'c', 3), (1, 'a', 1) ON CONFLICT(id) DO UPDATE SET n = excluded.n RETURNING id, k, n",
    "INSERT INTO ac(id, k, n) VALUES(6, 'f', 6), (1, 'a', 1) ON CONFLICT(id) DO UPDATE SET k = 'b'",
    "INSERT OR FAIL INTO ac(id, k, n) VALUES(7, 'g', 7), (1, 'a', 1) ON CONFLICT(id) DO UPDATE SET k = 'b'",
  ]
  let ran = run_statements(stats, "ups", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT rowid, id, k, v, tag, typeof(v), r, n FROM u ORDER BY id",
    "SELECT rowid, id, a, b FROM m ORDER BY rowid",
    "SELECT rowid, a, b, c FROM col ORDER BY rowid",
    "SELECT k, v, u FROM wr ORDER BY k",
    "SELECT id, k, v FROM ai ORDER BY id",
    "SELECT name, seq FROM sqlite_sequence ORDER BY name",
    "SELECT rowid, id, k, n FROM ac ORDER BY rowid",
  ]
  stats = verify_database(stats, "ups", odb, ran.connection.snapshot, dir / "ups_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_update(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT UNIQUE, b TEXT)",
    "INSERT INTO t VALUES(1,1,'one'),(2,2,'two'),(3,3,'three'),(4,4,'four')",
    "CREATE TABLE t2(id INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO t2 VALUES(1,'a'),(2,'b'),(3,'c')",
    "CREATE TABLE t3(id INTEGER PRIMARY KEY, a INT UNIQUE, b INT UNIQUE)",
    "INSERT INTO t3 VALUES(1,1,10),(2,2,20),(3,3,30)",
    "CREATE TABLE t4(id INTEGER PRIMARY KEY, a INT NOT NULL DEFAULT 9, b INT CHECK(b > 0))",
    "INSERT INTO t4 VALUES(1,1,1),(2,2,2)",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO wr VALUES('a',1,'u1'),('b',2,'u2'),('c',3,'u3')",
    "CREATE TABLE wr2(k TEXT PRIMARY KEY, v TEXT) WITHOUT ROWID",
    "INSERT INTO wr2 VALUES('a','one'),('b','two'),('c','three')",
    "CREATE TABLE cc(a INT UNIQUE ON CONFLICT IGNORE, b INT NOT NULL ON CONFLICT REPLACE DEFAULT 8, c INT UNIQUE ON CONFLICT FAIL)",
    "INSERT INTO cc VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE ci(a INT UNIQUE ON CONFLICT REPLACE, b INT UNIQUE ON CONFLICT IGNORE, c INT)",
    "INSERT INTO ci VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE cf(a INT UNIQUE ON CONFLICT FAIL, b INT UNIQUE ON CONFLICT REPLACE, c INT)",
    "INSERT INTO cf VALUES(1,1,1),(2,2,2),(3,3,3)",
    "CREATE TABLE st(id INTEGER PRIMARY KEY, i INT) STRICT",
    "INSERT INTO st VALUES(1,1),(2,2)",
    "CREATE TABLE s(id INTEGER PRIMARY KEY, delta INT, label TEXT)",
    "INSERT INTO s VALUES(1,5,'s1'),(2,NULL,'s2'),(4,99,'s4')",
    "CREATE TABLE uf(id INTEGER PRIMARY KEY, v INT, u TEXT UNIQUE)",
    "INSERT INTO uf VALUES(1,10,'a'),(2,20,'b'),(3,30,'c')",
  ]
  prepare_images(dir, "upd", setup, 4096)?
  let odb = sqlite.open(dir / "upd_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "upd_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "UPDATE t SET a = CASE WHEN a = 1 THEN 2 WHEN a = 2 THEN 1 ELSE a END RETURNING id, a, b",
    "UPDATE OR REPLACE t SET a = CASE WHEN a = 1 THEN 2 WHEN a = 2 THEN 1 ELSE a END RETURNING id, a, b",
    "UPDATE OR REPLACE t SET a = CASE WHEN id = 2 THEN 1 ELSE a END RETURNING id, a, b",
    "UPDATE OR REPLACE t SET a = 1 RETURNING id, a, b",
    "UPDATE OR REPLACE t SET id = CASE WHEN id = 1 THEN 3 WHEN id = 3 THEN 1 ELSE id END RETURNING id, a, b",
    "UPDATE OR REPLACE t SET a = 2, id = 99 WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR IGNORE t SET a = 1 RETURNING id, a, b",
    "UPDATE OR REPLACE t SET id = id + 1 RETURNING id, a, b",
    "UPDATE OR REPLACE t SET a = 2 WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR FAIL t SET a = CASE WHEN id = 1 THEN 11 WHEN id = 2 THEN 11 ELSE a END RETURNING id, a, b",
    "UPDATE OR FAIL t2 SET v = CASE WHEN id = 1 THEN 'X' WHEN id = 2 THEN 'Y' ELSE v END, id = CASE WHEN id = 1 THEN 2 WHEN id = 2 THEN 3 ELSE id END WHERE id IN (1, 2) RETURNING id, v",
    "UPDATE OR REPLACE t2 SET id = CASE WHEN id = 1 THEN 2 WHEN id = 2 THEN 3 WHEN id = 3 THEN 4 ELSE id END RETURNING id, v",
    "UPDATE OR REPLACE t2 SET id = CASE WHEN id = 1 THEN 3 WHEN id = 3 THEN 1 ELSE id END RETURNING id, v",
    "UPDATE OR REPLACE t2 SET id = CASE WHEN id = 1 THEN 3 WHEN id = 3 THEN 4 WHEN id = 4 THEN 5 ELSE id END RETURNING id, v",
    "UPDATE OR REPLACE t2 SET id = CASE WHEN id = 1 THEN 4 WHEN id = 4 THEN 5 WHEN id = 5 THEN 6 ELSE id END RETURNING id, v",
    "UPDATE OR REPLACE t2 SET id = CASE WHEN id = 3 THEN 1 ELSE id END RETURNING id, v",
    "UPDATE OR REPLACE t2 SET v = 'moved', id = CASE WHEN id = 1 THEN 3 ELSE id END WHERE v = 'a' RETURNING id, v",
    "UPDATE OR REPLACE t3 SET a = 2, b = 20 WHERE id = 3 RETURNING id, a, b",
    "UPDATE OR REPLACE t3 SET a = 2 WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR REPLACE t3 SET b = 10 WHERE id = 2 RETURNING id, a, b",
    "UPDATE OR IGNORE t3 SET a = 2, b = 20 WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR FAIL t3 SET a = CASE WHEN id = 1 THEN 10 ELSE a END, b = CASE WHEN id = 2 THEN 10 ELSE b END WHERE id IN (1, 2) RETURNING id, a, b",
    "UPDATE OR ABORT t3 SET a = 10 WHERE id = 1",
    "UPDATE OR ROLLBACK t3 SET a = 10 WHERE id = 1",
    "UPDATE OR REPLACE t3 SET id = CASE WHEN id = 1 THEN 3 WHEN id = 3 THEN 1 ELSE id END RETURNING id, a, b",
    "UPDATE OR REPLACE t4 SET a = NULL WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR IGNORE t4 SET b = 0 WHERE id = 1 RETURNING id, a, b",
    "UPDATE OR IGNORE t4 SET b = CASE WHEN id = 1 THEN 10 ELSE 0 END RETURNING id, a, b",
    "UPDATE OR FAIL t4 SET b = CASE WHEN id = 1 THEN 10 ELSE 0 END RETURNING id, a, b",
    "UPDATE OR REPLACE t4 SET b = CASE WHEN id = 1 THEN 10 ELSE 0 END RETURNING id, a, b",
    "UPDATE OR IGNORE wr SET u = 'u2' WHERE k = 'a' RETURNING k, v, u",
    "UPDATE OR REPLACE wr SET u = 'u2' WHERE k = 'a' RETURNING k, v, u",
    "UPDATE OR REPLACE wr SET k = 'a' WHERE k = 'b' RETURNING k, v, u",
    "UPDATE OR REPLACE wr SET k = CASE WHEN k = 'a' THEN 'b' WHEN k = 'b' THEN 'c' WHEN k = 'c' THEN 'd' ELSE k END RETURNING k, v, u",
    "UPDATE OR REPLACE wr2 SET k = CASE WHEN k = 'c' THEN 'b' WHEN k = 'b' THEN 'a' WHEN k = 'a' THEN 'z' ELSE k END RETURNING k, v",
    "UPDATE OR FAIL wr SET v = v + 1, k = CASE WHEN k = 'a' THEN 'b' ELSE k END WHERE k IN ('a', 'b') RETURNING k, v",
    "UPDATE OR ABORT wr SET u = 'u1' WHERE k = 'b'",
    "UPDATE OR ROLLBACK wr SET u = 'u1' WHERE k = 'a'",
    "UPDATE cc SET a = 2 WHERE a = 1 RETURNING rowid, a, b, c",
    "UPDATE cc SET b = NULL WHERE a = 1 RETURNING rowid, a, b, c",
    "UPDATE cc SET c = 1 WHERE a = 2",
    "UPDATE ci SET b = 1 WHERE a = 2 RETURNING rowid, a, b, c",
    "UPDATE ci SET b = NULL WHERE a = 1 RETURNING rowid, a, b, c",
    "UPDATE cf SET a = 1 WHERE a = 2",
    "UPDATE cf SET a = 3 WHERE a = 2 RETURNING rowid, a, b, c",
    "UPDATE OR FAIL ci SET a = CASE WHEN a = 1 THEN 9 ELSE a END, b = CASE WHEN a = 2 THEN 1 ELSE b END WHERE a IN (1, 2) RETURNING rowid, a, b, c",
    "UPDATE OR FAIL st SET i = 'bad' WHERE id = 1",
    "UPDATE OR IGNORE st SET i = 'bad' WHERE id = 1",
    "UPDATE OR REPLACE st SET i = 'bad' WHERE id = 1",
    "UPDATE uf SET v = uf.v + s.delta, u = s.label FROM s WHERE s.id = uf.id RETURNING id, v, u",
    "UPDATE OR IGNORE uf SET u = s.label FROM s WHERE s.id = uf.id RETURNING id, u",
    "UPDATE OR REPLACE uf SET u = CASE WHEN s.id = 2 THEN 's1' ELSE u END FROM s WHERE s.id = uf.id RETURNING id, v, u",
    "UPDATE OR FAIL uf SET v = CASE WHEN uf.id = 1 THEN 111 ELSE v END, u = CASE WHEN uf.id = 2 THEN 's2' ELSE u END FROM s WHERE s.id = uf.id RETURNING id, v, u",
    "UPDATE OR ABORT uf SET v = s.delta FROM s WHERE s.id = uf.id",
    "UPDATE OR ROLLBACK uf SET u = 'a' WHERE id = 2",
    "UPDATE uf AS z SET v = q.delta, u = CASE WHEN q.id = 2 THEN 'x' ELSE z.u END FROM s AS q WHERE q.id = z.id RETURNING id, v, u",
    "UPDATE uf SET u = q.label FROM s AS q WHERE q.id = uf.id AND q.id = 2",
    "UPDATE OR REPLACE uf SET u = (uf.u) FROM s WHERE s.id = uf.id",
  ]
  let ran = run_statements(stats, "upd", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["t", "t2", "t3", "t4", "cc", "ci", "cf", "st", "s", "uf"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  specs += [TableSpec(name: "wr", without_rowid: true), TableSpec(name: "wr2", without_rowid: true)]
  var queries = table_queries(specs)
  queries += ["SELECT id, a FROM t WHERE a IS NOT NULL ORDER BY id", "SELECT rowid, a, b FROM t3 ORDER BY rowid"]
  stats = verify_database(stats, "upd", odb, ran.connection.snapshot, dir / "upd_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc check_bool(stats: Stats, label: Str, expected: Bool, actual: Bool) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

type TxPair = {connection: conn.Connection}

proc begin_tx(odb, connection: conn.Connection) -> Result[TxPair] {
  let _ = odb.execute("BEGIN")?
  let frame = conn.SavepointFrame(name: "", base: true, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)
  var next = connection
  next.state = transaction.ReadTransaction
  next.savepoints = [frame]
  Ok(TxPair(connection: next))
}

proc commit_tx(odb, connection: conn.Connection) -> Result[TxPair] {
  let _ = odb.execute("COMMIT")?
  var next = connection
  next.state = transaction.AutoCommit
  next.savepoints = []
  Ok(TxPair(connection: next))
}

proc check_tx_state(stats: Stats, label: Str, odb, connection: conn.Connection) -> Stats {
  let oracle_in_tx = odb.in_transaction() ?? false
  let native_in_tx = connection.state != transaction.AutoCommit
  var next = check_bool(stats, label + " transaction state", oracle_in_tx, native_in_tx)
  if !oracle_in_tx {
    next = check_int(next, label + " savepoint count", 0, connection.savepoints.len())
  }
  next
}

proc repeat_unit(unit: Str, times: Int) -> Str {
  var out = ""
  var index = 0
  while index < times {
    out = out + unit
    index += 1
  }
  out
}

proc scenario_transactions(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 0)",
    "INSERT INTO t VALUES(1,'a',10),(2,'b',20),(3,'c',30)",
    "CREATE TABLE ai(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, v INT NOT NULL)",
    "INSERT INTO ai(id, k, v) VALUES(5,'a',1)",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, k TEXT UNIQUE, v INT NOT NULL)",
    "INSERT INTO u VALUES(1,'a',1),(2,'b',2)",
  ]
  prepare_images(dir, "tx", setup, 4096)?
  let odb = sqlite.open(dir / "tx_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "tx_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  var connection = new_connection(start_snapshot, loaded, false)
  let begun = begin_tx(odb, connection)?
  connection = begun.connection
  stats = check_tx_state(stats, "tx begin", odb, connection)
  let step1 = compare_statement(stats, "tx op1", odb, connection, "INSERT INTO t VALUES(4,'d',40)", [])?
  stats = step1.stats
  connection = step1.connection
  let step2 = compare_statement(stats, "tx op2", odb, connection, "UPDATE t SET n = n + 1 WHERE id = 1", [])?
  stats = step2.stats
  connection = step2.connection
  let step3 = compare_statement(stats, "tx op3", odb, connection, "INSERT OR ROLLBACK INTO t VALUES(5,'e',50),(6,'a',60)", [])?
  stats = step3.stats
  connection = step3.connection
  stats = check_tx_state(stats, "tx after rollback", odb, connection)
  let step4 = compare_statement(stats, "tx op4", odb, connection, "INSERT INTO t VALUES(7,'g',70) RETURNING id, u, n", [])?
  stats = step4.stats
  connection = step4.connection
  let begun2 = begin_tx(odb, connection)?
  connection = begun2.connection
  let step5 = compare_statement(stats, "tx op5", odb, connection, "INSERT INTO t VALUES(8,'h',80)", [])?
  stats = step5.stats
  connection = step5.connection
  let step6 = compare_statement(stats, "tx op6", odb, connection, "INSERT OR ABORT INTO t VALUES(9,'i',90),(10,'a',100)", [])?
  stats = step6.stats
  connection = step6.connection
  stats = check_tx_state(stats, "tx after abort", odb, connection)
  let step7 = compare_statement(stats, "tx op7", odb, connection, "INSERT INTO t VALUES(11,'j',110) RETURNING id", [])?
  stats = step7.stats
  connection = step7.connection
  let committed = commit_tx(odb, connection)?
  connection = committed.connection
  stats = check_tx_state(stats, "tx after commit", odb, connection)
  let begun3 = begin_tx(odb, connection)?
  connection = begun3.connection
  let step8 = compare_statement(stats, "tx op8", odb, connection, "INSERT OR FAIL INTO t VALUES(12,'k',120),(13,'a',130),(14,'l',140)", [])?
  stats = step8.stats
  connection = step8.connection
  let step9 = compare_statement(stats, "tx op9", odb, connection, "INSERT OR FAIL INTO ai(k, v) VALUES('b', 2), ('a', 3)", [])?
  stats = step9.stats
  connection = step9.connection
  let committed2 = commit_tx(odb, connection)?
  connection = committed2.connection
  stats = check_tx_state(stats, "tx after fail commit", odb, connection)
  let begun4 = begin_tx(odb, connection)?
  connection = begun4.connection
  let step10 = compare_statement(stats, "tx op10", odb, connection, "INSERT INTO t VALUES(15,'m',150)", [])?
  stats = step10.stats
  connection = step10.connection
  let step11 = compare_statement(stats, "tx op11", odb, connection, "UPDATE OR ROLLBACK t SET u = 'a' WHERE id = 2", [])?
  stats = step11.stats
  connection = step11.connection
  stats = check_tx_state(stats, "tx after update rollback", odb, connection)
  let step12 = compare_statement(stats, "tx op12", odb, connection, "INSERT INTO t VALUES(16,'n',160)", [])?
  stats = step12.stats
  connection = step12.connection
  let begun5 = begin_tx(odb, connection)?
  connection = begun5.connection
  let step13 = compare_statement(stats, "tx op13", odb, connection, "INSERT INTO u VALUES(3,'c',3)", [])?
  stats = step13.stats
  connection = step13.connection
  let step14 = compare_statement(stats, "tx op14", odb, connection, "INSERT INTO u VALUES(1,'a',9) ON CONFLICT(id) DO UPDATE SET k = 'b'", [])?
  stats = step14.stats
  connection = step14.connection
  stats = check_tx_state(stats, "tx after upsert abort", odb, connection)
  let step15 = compare_statement(stats, "tx op15", odb, connection, "INSERT INTO u VALUES(1,'a',5) ON CONFLICT(id) DO UPDATE SET v = excluded.v RETURNING id, v", [])?
  stats = step15.stats
  connection = step15.connection
  let committed3 = commit_tx(odb, connection)?
  connection = committed3.connection
  let step16 = compare_statement(stats, "tx op16", odb, connection, "INSERT INTO t VALUES(17,'o',170)", [])?
  stats = step16.stats
  connection = step16.connection
  let queries = [
    "SELECT rowid, id, u, n FROM t ORDER BY rowid",
    "SELECT rowid, id, k, v FROM ai ORDER BY rowid",
    "SELECT rowid, id, k, v FROM u ORDER BY rowid",
  ]
  stats = verify_database(stats, "tx", odb, connection.snapshot, dir / "tx_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_large(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let b2 = repeat_unit("abcdefghij0123456789", 20)
  let b3 = repeat_unit("The quick brown fox jumps over the lazy dog. ", 40)
  let setup = [
    "CREATE TABLE big(id INTEGER PRIMARY KEY, u TEXT UNIQUE, body TEXT)",
    "CREATE INDEX big_u ON big(u)",
    f"INSERT INTO big VALUES(1, 'u1', '{b2}'), (2, 'u2', '{b3}'), (3, 'u3', zeroblob(4000)), (4, 'u4', zeroblob(9000))",
    "CREATE TABLE wrbig(k TEXT PRIMARY KEY, u TEXT UNIQUE, body BLOB, n INT) WITHOUT ROWID",
    "CREATE INDEX wrbig_n ON wrbig(n)",
    "INSERT INTO wrbig VALUES('k1','v1',zeroblob(3000),1),('k2','v2',zeroblob(9000),2),('k3','v3',x'',3),('k4','v4',NULL,4)",
  ]
  prepare_images(dir, "large", setup, 512)?
  let odb = sqlite.open(dir / "large_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "large_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT OR REPLACE INTO big VALUES(1, 'u9', zeroblob(5000)) RETURNING id, u, length(body), typeof(body)",
    "INSERT OR REPLACE INTO big VALUES(5, 'u2', zeroblob(7000)) RETURNING id, u, length(body)",
    "INSERT OR REPLACE INTO big VALUES(6, 'u1', 'small') RETURNING id, u, length(body)",
    "INSERT INTO big VALUES(7, 'u7', zeroblob(6000)) ON CONFLICT(id) DO UPDATE SET body = zeroblob(4500) RETURNING id, length(body)",
    "INSERT INTO big VALUES(2, 'u2', zeroblob(100)) ON CONFLICT(u) DO UPDATE SET body = excluded.body || 'tail' RETURNING id, u, length(body)",
    "INSERT OR IGNORE INTO big VALUES(8, 'u4', zeroblob(10))",
    "UPDATE OR REPLACE big SET u = 'u4', body = zeroblob(8000) WHERE id = 1 RETURNING id, u, length(body)",
    "UPDATE OR REPLACE big SET u = 'u3' WHERE id = 2 RETURNING id, u, length(body)",
    "UPDATE OR FAIL big SET body = zeroblob(500), u = CASE WHEN id = 3 THEN 'u9' ELSE u END WHERE id IN (2, 3)",
    "INSERT OR REPLACE INTO wrbig VALUES('k1','v2',zeroblob(6000),9) RETURNING k, u, length(body), n",
    "INSERT OR IGNORE INTO wrbig VALUES('k1','v9',x'aa',10) RETURNING k",
    "INSERT INTO wrbig VALUES('k2','v9',x'bb',11) ON CONFLICT(u) DO UPDATE SET body = excluded.body || zeroblob(100), n = excluded.n RETURNING k, u, length(body), n",
    "INSERT INTO wrbig VALUES('k1','v1',x'cc',12) ON CONFLICT(k) DO UPDATE SET k = 'k5', body = zeroblob(4200) RETURNING k, u, length(body), n",
    "UPDATE OR REPLACE wrbig SET u = 'v1', body = zeroblob(700), n = n + 1 WHERE k = 'k3' RETURNING k, u, length(body), n",
    "UPDATE OR FAIL wrbig SET k = CASE WHEN k = 'k4' THEN 'k3' ELSE k END, n = CASE WHEN k = 'k4' THEN 1 ELSE n END WHERE k IN ('k3', 'k4')",
    "UPDATE OR IGNORE wrbig SET u = 'v2' WHERE k = 'k1' RETURNING k, u",
    "UPDATE OR REPLACE wrbig SET n = n * 2 RETURNING k, n",
  ]
  let ran = run_statements(stats, "large", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id, typeof(body), length(body), hex(body), u FROM big ORDER BY id",
    "SELECT id, u FROM big WHERE u IS NOT NULL ORDER BY id",
    "SELECT k, typeof(body), length(body), hex(body), u, n FROM wrbig ORDER BY k",
    "SELECT k, n FROM wrbig WHERE n > 4 ORDER BY k",
  ]
  stats = verify_database(stats, "large", odb, ran.connection.snapshot, dir / "large_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc check_refusal(stats_in: Stats, label: Str, connection: conn.Connection, saved_pages: Bytes, sql_text: Str, feature: Str, part: Str) -> Result[RefusalReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  var outcome: Result[conn.Execution, dml.DmlFailure] = Err(dml.DmlFailure.Failed(connection: connection, cause: failure.DbError.Misuse(message: "unparsed statement")))
  match parsed.statement {
    ast.InsertRows(insert) => { outcome = dml.run_insert(connection, insert, []) },
    ast.UpdateRows(update) => { outcome = dml.run_update(connection, update, []) },
    else => { return Err(failure.DbError.Misuse(message: "refusal statement is not INSERT or UPDATE")) },
  }
  match outcome {
    Err(error) => {
      match error {
        dml.DmlFailure.Failed {connection: next, cause} => {
          match cause {
            failure.DbError.Unsupported {feature: actual_feature, message} => {
              stats = check_text(stats, label + " feature " + sql_text, feature, actual_feature)
              stats = note_bool(stats, label + " message names clause " + sql_text, message.find(part) != null, part, message)
              stats = note_scenario(stats)
              let after_pages = snapshot_pages(next.snapshot)?
              stats = note_bool(stats, label + " snapshot unchanged " + sql_text, after_pages == saved_pages, "same pages", "changed pages")
              let counted = Stats(scenarios: stats.scenarios, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, refusals: stats.refusals + 1, negative_checks: stats.negative_checks)
              Ok(RefusalReturn(stats: counted, connection: next))
            },
            else => {
              stats = note_bool(stats, label + " refusal kind " + sql_text, false, "Unsupported " + feature, native_message(cause))
              Ok(RefusalReturn(stats: stats, connection: connection))
            },
          }
        },
      }
    },
    Ok(_) => {
      stats = note_bool(stats, label + " refusal " + sql_text, false, "Unsupported " + feature, "succeeded")
      Ok(RefusalReturn(stats: stats, connection: connection))
    },
  }
}

proc scenario_refusals(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE base(id INTEGER PRIMARY KEY, a INT, b TEXT, u TEXT UNIQUE)",
    "CREATE INDEX base_a ON base(a)",
    "INSERT INTO base VALUES(1,10,'x','u1'),(2,20,'y','u2')",
    "CREATE TABLE partial(id INTEGER PRIMARY KEY, a INT, b INT)",
    "CREATE INDEX partial_a ON partial(a) WHERE a IS NOT NULL",
    "CREATE TABLE expr_idx(id INTEGER PRIMARY KEY, a INT, b INT)",
    "CREATE INDEX expr_idx_ab ON expr_idx(a + b)",
    "CREATE TABLE gen(id INTEGER PRIMARY KEY, a INT, b INT GENERATED ALWAYS AS (a * 2) STORED)",
    "CREATE VIRTUAL TABLE rt USING rtree(id, minx, maxx, miny, maxy)",
    "CREATE TABLE trig_ins(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_ins_i AFTER INSERT ON trig_ins BEGIN SELECT 1; END",
    "INSERT INTO trig_ins VALUES(1,10)",
    "CREATE TABLE trig_upd(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_upd_u AFTER UPDATE ON trig_upd BEGIN SELECT 1; END",
    "INSERT INTO trig_upd VALUES(1,10)",
    "CREATE TABLE trig_del(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_del_d BEFORE DELETE ON trig_del BEGIN SELECT 1; END",
    "INSERT INTO trig_del VALUES(1,10)",
    "CREATE TABLE parent(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE child(id INTEGER PRIMARY KEY, p INT REFERENCES parent(id))",
    "INSERT INTO parent VALUES(1,'p1')",
    "INSERT INTO child VALUES(1,1)",
  ]
  prepare_images(dir, "ref", setup, 4096)?
  let odb = sqlite.open(dir / "ref_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "ref_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  var connection = new_connection(start_snapshot, loaded, false)
  var saved = snapshot_pages(connection.snapshot)?
  let refusals = [
    RefusalCase(sql: "INSERT INTO gen VALUES(1,2)", feature: "generated column", part: "generated"),
    RefusalCase(sql: "UPDATE gen SET a = 1", feature: "generated column", part: "generated"),
    RefusalCase(sql: "INSERT INTO rt VALUES(1, 0.0, 1.0, 0.0, 1.0)", feature: "virtual table", part: "virtual table"),
    RefusalCase(sql: "UPDATE rt SET minx = 2.0 WHERE id = 1", feature: "virtual table", part: "virtual table"),
    RefusalCase(sql: "UPDATE base INDEXED BY base_a SET a = 1 WHERE id = 1", feature: "index hint", part: "index hint"),
  ]
  for item in refusals {
    let refused = check_refusal(stats, "ref", connection, saved, item.sql, item.feature, item.part)?
    stats = refused.stats
    connection = refused.connection
    saved = snapshot_pages(connection.snapshot)?
  }
  let partial_statements = [
    "INSERT INTO partial VALUES(1,2)",
    "INSERT INTO partial VALUES(2,3)",
    "UPDATE partial SET a = NULL WHERE id = 1",
    "UPDATE partial SET a = 5 WHERE id = 2",
    "INSERT INTO partial VALUES(3,4) ON CONFLICT(a) DO NOTHING",
    "UPDATE OR REPLACE partial SET a = 5",
    "INSERT INTO expr_idx VALUES(1,2)",
    "INSERT INTO expr_idx VALUES(2,3)",
    "INSERT INTO expr_idx VALUES(3,4) ON CONFLICT DO NOTHING",
    "UPDATE expr_idx SET a = 10 WHERE id = 1",
    "WITH c AS (SELECT 1 AS a) INSERT INTO base(a) SELECT a FROM c",
    "INSERT INTO base(id, a) VALUES(5, 50) ON CONFLICT(id) DO UPDATE SET a = (SELECT 77)",
    "INSERT INTO base(id, a) VALUES(6, 60) ON CONFLICT(id) DO UPDATE SET a = 1 WHERE id IN (SELECT id FROM base WHERE id = 6)",
    "UPDATE base SET a = 1 WHERE id IN (SELECT id FROM base WHERE id = 5)",
    "UPDATE base SET a = 2 WHERE id = 6 RETURNING (SELECT a FROM base WHERE id = 6)",
  ]
  for sql_text in partial_statements {
    let step = compare_statement(stats, "ref partial", odb, connection, sql_text, [])?
    stats = step.stats
    connection = step.connection
  }
  let trigger_statements = [
    "INSERT INTO trig_ins VALUES(2,20)",
    "INSERT INTO trig_ins VALUES(1,20) ON CONFLICT(id) DO NOTHING",
    "UPDATE trig_upd SET x = 20",
    "UPDATE OR IGNORE trig_upd SET x = 20",
    "INSERT INTO trig_upd VALUES(1,20) ON CONFLICT(id) DO UPDATE SET x = excluded.x",
  ]
  for sql_text in trigger_statements {
    let step = compare_statement(stats, "ref trig", odb, connection, sql_text, [])?
    stats = step.stats
    connection = step.connection
  }
  let fk_conn = conn.Connection(mode: connection.mode, snapshot: connection.snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: true, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, pragmas: connection.pragmas, attached: [])
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  var fk_c = fk_conn
  var fk_saved = snapshot_pages(fk_c.snapshot)?
  let fk_statements = [
    "UPDATE parent SET name = 'q' WHERE id = 1",
    "INSERT INTO parent(id, name) VALUES(1, 'p2') ON CONFLICT(id) DO UPDATE SET name = excluded.name",
    "INSERT INTO child VALUES(2,1)",
    "UPDATE child SET p = 2 WHERE id = 1",
    "INSERT INTO child VALUES(1,1) ON CONFLICT(id) DO NOTHING",
  ]
  for sql_text in fk_statements {
    let step = compare_statement(stats, "ref fk", odb, fk_c, sql_text, [])?
    stats = step.stats
    fk_c = step.connection
    fk_saved = snapshot_pages(fk_c.snapshot)?
  }
  let queries = [
    "SELECT rowid, id, a, b, u FROM base ORDER BY rowid",
    "SELECT rowid, id, a, b FROM partial ORDER BY rowid",
    "SELECT rowid, id, a, b FROM expr_idx ORDER BY rowid",
    "SELECT rowid, id, x FROM trig_ins ORDER BY rowid",
    "SELECT rowid, id, x FROM trig_upd ORDER BY rowid",
  ]
  stats = verify_database(stats, "ref", odb, fk_c.snapshot, dir / "ref_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

const RANDOM_ACTIONS: List[Str] = ["", " OR IGNORE", " OR REPLACE", " OR ABORT", " OR FAIL", " OR ROLLBACK"]
const RANDOM_ID_LITS: List[Str] = ["NULL", "0", "1", "2", "3", "4", "5", "6", "'1'", "'2'"]
const RANDOM_U_LITS: List[Str] = ["NULL", "'a'", "'b'", "'c'", "'A'", "'d'", "'e'", "'1'"]
const RANDOM_N_LITS: List[Str] = ["1", "2", "3", "7", "NULL", "0", "-1", "'5'"]
const RANDOM_C_LITS: List[Str] = ["1", "2", "3", "0", "NULL"]

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

proc draw_below_random(state_in: Int, bound: Int) -> RandomDraw {
  let state = next_random(state_in)
  RandomDraw(value: state % bound, state: state, text: "")
}

proc pick_text(state: Int, options: List[Str]) -> GenText {
  let draw = draw_below_random(state, options.len())
  GenText(text: options[draw.value], state: draw.state)
}

proc random_t0_insert(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let id = pick_text(action.state, RANDOM_ID_LITS)
  let u = pick_text(id.state, RANDOM_U_LITS)
  let n = pick_text(u.state, RANDOM_N_LITS)
  let c = pick_text(n.state, RANDOM_C_LITS)
  let upsert_form = draw_below_random(c.state, 3)
  var state = upsert_form.state
  var upsert = ""
  if upsert_form.value == 1 {
    let target = pick_text(state, ["", "(id)", "(u)"])
    state = target.state
    let kind = draw_below_random(state, 2)
    state = kind.state
    if kind.value == 0 {
      if target.text == "" {
        upsert = " ON CONFLICT DO NOTHING"
      } else {
        upsert = " ON CONFLICT" + target.text + " DO NOTHING"
      }
    } else {
      let assignment = pick_text(state, ["n = excluded.n", "n = excluded.n + t0.n", "u = excluded.u", "c = excluded.c", "n = 77", "n = t0.n + excluded.n, c = excluded.c"])
      state = assignment.state
      let where = pick_text(state, ["", " WHERE excluded.n > t0.n", " WHERE excluded.u IS NOT NULL", " WHERE t0.n > 0"])
      state = where.state
      if target.text == "" {
        upsert = " ON CONFLICT DO UPDATE SET " + assignment.text + where.text
      } else {
        upsert = " ON CONFLICT" + target.text + " DO UPDATE SET " + assignment.text + where.text
      }
    }
  } else if upsert_form.value == 2 {
    let assignment = pick_text(state, ["n = excluded.n", "c = excluded.c", "n = t0.n + excluded.n"])
    state = assignment.state
    let where = pick_text(state, ["", " WHERE excluded.n > t0.n"])
    state = where.state
    upsert = " ON CONFLICT(id) DO NOTHING ON CONFLICT(u) DO UPDATE SET " + assignment.text + where.text
  }
  let returning = pick_text(state, ["", " RETURNING id, u, n, c", " RETURNING id, n"])
  state = returning.state
  GenText(text: "INSERT" + action.text + " INTO t0 VALUES(" + id.text + ", " + u.text + ", " + n.text + ", " + c.text + ")" + upsert + returning.text, state: state)
}

proc random_t0_update(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let assignment = pick_text(action.state, ["id = 1", "id = 2", "id = 3", "id = NULL", "id = id + 1", "u = 'a'", "u = 'b'", "u = NULL", "u = upper(u)", "n = n + 1", "n = 2", "n = NULL", "n = 0", "c = 1", "c = 0", "c = NULL", "u = excluded.u"])
  let where = pick_text(assignment.state, ["", " WHERE id = 1", " WHERE id IN (1, 2)", " WHERE u = 'a'", " WHERE n > 0", " WHERE id >= 1"])
  let returning = pick_text(where.state, ["", " RETURNING id, u, n, c"])
  var assignment_text = assignment.text
  if assignment_text == "u = excluded.u" { assignment_text = "u = 'c'" }
  GenText(text: "UPDATE" + action.text + " t0 SET " + assignment_text + where.text + returning.text, state: returning.state)
}

proc random_t1_insert(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let k = pick_text(action.state, ["'a'", "'b'", "'c'", "'d'", "'A'", "NULL", "'x'"])
  let u = pick_text(k.state, ["'u1'", "'u2'", "'u3'", "'u4'", "NULL", "'U1'"])
  let v = pick_text(u.state, ["1", "2", "3", "NULL", "-1"])
  let form = draw_below_random(v.state, 3)
  var state = form.state
  var upsert = ""
  if form.value == 1 {
    let target = pick_text(state, ["", "(k)", "(u)"])
    state = target.state
    let kind = draw_below_random(state, 2)
    state = kind.state
    if kind.value == 0 {
      if target.text == "" { upsert = " ON CONFLICT DO NOTHING" } else { upsert = " ON CONFLICT" + target.text + " DO NOTHING" }
    } else {
      let assignment = pick_text(state, ["v = excluded.v", "v = t1.v + excluded.v", "k = excluded.k", "u = excluded.u, v = 9", "v = NULL"])
      state = assignment.state
      if target.text == "" { upsert = " ON CONFLICT DO UPDATE SET " + assignment.text } else { upsert = " ON CONFLICT" + target.text + " DO UPDATE SET " + assignment.text }
    }
  } else if form.value == 2 {
    let assignment = pick_text(state, ["v = excluded.v", "k = excluded.k", "u = excluded.u"])
    state = assignment.state
    upsert = " ON CONFLICT(k) DO NOTHING ON CONFLICT(u) DO UPDATE SET " + assignment.text
  }
  let returning = pick_text(state, ["", " RETURNING k, u, v"])
  state = returning.state
  GenText(text: "INSERT" + action.text + " INTO t1 VALUES(" + k.text + ", " + u.text + ", " + v.text + ")" + upsert + returning.text, state: state)
}

proc random_t1_update(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let assignment = pick_text(action.state, ["k = 'a'", "k = 'b'", "k = 'z'", "k = NULL", "u = 'u1'", "u = 'u2'", "u = NULL", "v = 9", "v = v + 1", "v = NULL", "u = 'u2', v = 7"])
  let where = pick_text(assignment.state, ["", " WHERE k = 'a'", " WHERE u IS NOT NULL", " WHERE k IN ('a', 'b')", " WHERE v > 0"])
  let returning = pick_text(where.state, ["", " RETURNING k, u, v"])
  GenText(text: "UPDATE" + action.text + " t1 SET " + assignment.text + where.text + returning.text, state: returning.state)
}

proc random_t2_insert(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let a = pick_text(action.state, ["0", "1", "2", "3", "4", "NULL", "'a'", "'b'"])
  let b = pick_text(a.state, ["0", "1", "2", "3", "4", "NULL", "'a'", "'b'"])
  let v = pick_text(b.state, ["1", "2", "NULL", "-1"])
  let form = draw_below_random(v.state, 3)
  var state = form.state
  var upsert = ""
  if form.value == 1 {
    let target = pick_text(state, ["", "(a)", "(b)"])
    state = target.state
    let kind = draw_below_random(state, 2)
    state = kind.state
    if kind.value == 0 {
      if target.text == "" { upsert = " ON CONFLICT DO NOTHING" } else { upsert = " ON CONFLICT" + target.text + " DO NOTHING" }
    } else {
      let assignment = pick_text(state, ["v = excluded.v", "a = excluded.a", "b = excluded.b", "v = t2.v + excluded.v"])
      state = assignment.state
      if target.text == "" { upsert = " ON CONFLICT DO UPDATE SET " + assignment.text } else { upsert = " ON CONFLICT" + target.text + " DO UPDATE SET " + assignment.text }
    }
  } else if form.value == 2 {
    let assignment = pick_text(state, ["v = excluded.v", "a = excluded.a"])
    state = assignment.state
    upsert = " ON CONFLICT(b) DO NOTHING ON CONFLICT(a) DO UPDATE SET " + assignment.text
  }
  let returning = pick_text(state, ["", " RETURNING rowid, a, b, v"])
  state = returning.state
  GenText(text: "INSERT" + action.text + " INTO t2 VALUES(" + a.text + ", " + b.text + ", " + v.text + ")" + upsert + returning.text, state: state)
}

proc random_t2_update(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let assignment = pick_text(action.state, ["a = 1", "a = 2", "a = 3", "a = NULL", "b = 1", "b = 2", "b = NULL", "v = v + 1", "v = NULL", "a = b", "b = a"])
  let where = pick_text(assignment.state, ["", " WHERE a = 1", " WHERE b = 2", " WHERE a IS NULL", " WHERE rowid = 1", " WHERE a IN (1, 2)"])
  let returning = pick_text(where.state, ["", " RETURNING rowid, a, b, v"])
  GenText(text: "UPDATE" + action.text + " t2 SET " + assignment.text + where.text + returning.text, state: returning.state)
}

proc random_t3_insert(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let id = pick_text(action.state, ["NULL", "1", "2", "3", "5", "10"])
  let k = pick_text(id.state, ["'a'", "'b'", "'c'", "'d'", "NULL", "'A'"])
  let v = pick_text(k.state, ["1", "2", "3", "NULL", "-1"])
  let form = draw_below_random(v.state, 3)
  var state = form.state
  var upsert = ""
  if form.value == 1 {
    let target = pick_text(state, ["", "(id)", "(k)"])
    state = target.state
    let kind = draw_below_random(state, 2)
    state = kind.state
    if kind.value == 0 {
      if target.text == "" { upsert = " ON CONFLICT DO NOTHING" } else { upsert = " ON CONFLICT" + target.text + " DO NOTHING" }
    } else {
      let assignment = pick_text(state, ["v = excluded.v", "k = excluded.k", "v = t3.v + excluded.v", "v = 99"])
      state = assignment.state
      let where = pick_text(state, ["", " WHERE excluded.v > t3.v"])
      state = where.state
      if target.text == "" { upsert = " ON CONFLICT DO UPDATE SET " + assignment.text + where.text } else { upsert = " ON CONFLICT" + target.text + " DO UPDATE SET " + assignment.text + where.text }
    }
  }
  let returning = pick_text(state, ["", " RETURNING id, k, v"])
  state = returning.state
  GenText(text: "INSERT" + action.text + " INTO t3(id, k, v) VALUES(" + id.text + ", " + k.text + ", " + v.text + ")" + upsert + returning.text, state: state)
}

proc random_t3_update(state_in: Int) -> GenText {
  let action = pick_text(state_in, RANDOM_ACTIONS)
  let assignment = pick_text(action.state, ["k = 'a'", "k = 'b'", "k = 'c'", "k = NULL", "v = v + 1", "v = NULL", "v = 5", "k = 'b', v = 8"])
  let where = pick_text(assignment.state, ["", " WHERE id = 1", " WHERE k = 'a'", " WHERE v > 0", " WHERE id IN (1, 2)"])
  let returning = pick_text(where.state, ["", " RETURNING id, k, v"])
  GenText(text: "UPDATE" + action.text + " t3 SET " + assignment.text + where.text + returning.text, state: returning.state)
}

proc random_statement(state_in: Int) -> GenText {
  let table_draw = draw_below_random(state_in, 4)
  let form_draw = draw_below_random(table_draw.state, 2)
  if table_draw.value == 0 {
    if form_draw.value == 0 { return random_t0_insert(form_draw.state) }
    return random_t0_update(form_draw.state)
  }
  if table_draw.value == 1 {
    if form_draw.value == 0 { return random_t1_insert(form_draw.state) }
    return random_t1_update(form_draw.state)
  }
  if table_draw.value == 2 {
    if form_draw.value == 0 { return random_t2_insert(form_draw.state) }
    return random_t2_update(form_draw.state)
  }
  if form_draw.value == 0 { return random_t3_insert(form_draw.state) }
  random_t3_update(form_draw.state)
}

proc random_setup() -> List[Str] {
  [
    "CREATE TABLE t0(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 7 CHECK(n > 0), c INT DEFAULT 1)",
    "CREATE INDEX t0_n ON t0(n)",
    "INSERT INTO t0 VALUES(1,'a',1,1),(2,'b',2,2),(3,NULL,3,3)",
    "CREATE TABLE t1(k TEXT PRIMARY KEY, u TEXT UNIQUE, v INT) WITHOUT ROWID",
    "INSERT INTO t1 VALUES('a','u1',1),('b','u2',2)",
    "CREATE TABLE t2(a INT UNIQUE, b INT UNIQUE, v INT)",
    "INSERT INTO t2 VALUES(1,1,1),(2,2,2)",
    "CREATE TABLE t3(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, v INT)",
    "INSERT INTO t3 VALUES(1,'a',1),(2,'b',2)",
  ]
}

proc scenario_random(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let specs = [
    TableSpec(name: "t0", without_rowid: false),
    TableSpec(name: "t1", without_rowid: true),
    TableSpec(name: "t2", without_rowid: false),
    TableSpec(name: "t3", without_rowid: false),
  ]
  var seed_index = 0
  for seed in [101, 202, 303, 404] {
    let label = f"rand{seed}"
    let page_size = if seed_index >= 2 { 512 } else { 4096 }
    prepare_images(dir, label, random_setup(), page_size)?
    let odb = sqlite.open(dir / (label + "_oracle.db"))?
    let start_snapshot = source.open_quiescent(dir / (label + "_native.db"))?
    let loaded = catalog.load(start_snapshot, limits())?
    let connection = new_connection(start_snapshot, loaded, false)
    var gen_state = next_random(seed)
    var statements: List[Str] = []
    var count = 0
    while count < 35 {
      let generated = random_statement(gen_state)
      gen_state = generated.state
      statements += [generated.text]
      count += 1
    }
    let ran = run_statements(stats, label, odb, connection, statements)?
    stats = ran.stats
    var queries = table_queries(specs)
    queries += [
      "SELECT name, seq FROM sqlite_sequence ORDER BY name",
      "SELECT id, u FROM t0 WHERE u IS NOT NULL ORDER BY id",
      "SELECT k, v FROM t1 WHERE v IS NOT NULL ORDER BY k",
      "SELECT rowid, a, b FROM t2 ORDER BY rowid",
    ]
    stats = verify_database(stats, label, odb, ran.connection.snapshot, dir / (label + "_verify.db"), queries)?
    let _ = odb.close()?
    seed_index += 1
  }
  Ok(stats)
}

proc scenario_sequence(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE sq(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, n INT NOT NULL DEFAULT 5 CHECK(n > 0))",
    "INSERT INTO sq(id, k, n) VALUES(5, 'a', 1)",
    "CREATE TABLE sq2(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, n INT NOT NULL DEFAULT 5 CHECK(n > 0))",
    "INSERT INTO sq2(id, k, n) VALUES(5, 'a', 1)",
    "CREATE TABLE sq3(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE, v INT)",
    "INSERT INTO sq3(id, k, v) VALUES(5, 'a', 1)",
    "CREATE TABLE sq4(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE)",
  ]
  prepare_images(dir, "seq", setup, 4096)?
  let odb = sqlite.open(dir / "seq_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "seq_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT OR FAIL INTO sq(k, n) VALUES('b', 2), ('a', 3)",
    "INSERT OR IGNORE INTO sq2(k, n) VALUES('a', 9)",
    "INSERT OR IGNORE INTO sq2(k, n) VALUES('b', 0)",
    "INSERT INTO sq3(k, v) VALUES('a', 2) ON CONFLICT(k) DO UPDATE SET v = excluded.v",
    "INSERT INTO sq4(k) SELECT k FROM sq WHERE 0",
    "INSERT OR IGNORE INTO sq4(k) VALUES('z')",
    "INSERT OR FAIL INTO sq4(k) VALUES('y'), ('y')",
    "INSERT INTO sq3(k, v) VALUES('b', 3) ON CONFLICT(k) DO NOTHING",
    "INSERT INTO sq2(k, n) VALUES('c', 3) ON CONFLICT(k) DO NOTHING",
  ]
  let ran = run_statements(stats, "seq", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT name, seq FROM sqlite_sequence ORDER BY name",
    "SELECT id, k, n FROM sq ORDER BY id",
    "SELECT id, k, n FROM sq2 ORDER BY id",
    "SELECT id, k, v FROM sq3 ORDER BY id",
    "SELECT id, k FROM sq4 ORDER BY id",
  ]
  stats = verify_database(stats, "seq", odb, ran.connection.snapshot, dir / "seq_verify.db", queries)?
  let _ = odb.close()?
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

proc scenario_partial_targets(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE part(id INTEGER PRIMARY KEY, email TEXT, active INTEGER)",
    "CREATE UNIQUE INDEX part_email ON part(email) WHERE active = 1",
    "INSERT INTO part VALUES(1,'a@x',1),(2,'a@x',0),(3,'b@x',1)",
    "CREATE TABLE full_t(a INT UNIQUE, b INT)",
    "CREATE INDEX full_t_b ON full_t(b)",
    "INSERT INTO full_t VALUES(1,10),(2,20)",
  ]
  prepare_images(dir, "part", setup, 4096)?
  let odb = sqlite.open(dir / "part_oracle.db")?
  let start_snapshot = source.open_quiescent(dir / "part_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, false)
  let statements = [
    "INSERT INTO part VALUES(4,'b@x',1) ON CONFLICT(email) WHERE active = 1 DO UPDATE SET active = 0 RETURNING id, email, active",
    "INSERT INTO part VALUES(4,'b@x',1) ON CONFLICT(email) WHERE active = 1 DO UPDATE SET active = excluded.active RETURNING id, email, active",
    "INSERT INTO part VALUES(5,'a@x',0) ON CONFLICT(email) WHERE active = 1 DO NOTHING RETURNING id, email, active",
    "INSERT INTO part VALUES(6,'a@x',1) ON CONFLICT(email) WHERE active = 1 DO NOTHING RETURNING id, email, active",
    "INSERT INTO part VALUES(7,'a@x',1) ON CONFLICT(email) WHERE active = 1 DO UPDATE SET active = 2 RETURNING id, email, active",
    "INSERT INTO part VALUES(8,'a@x',1) ON CONFLICT(email) WHERE part.active = 1 DO NOTHING RETURNING id, email, active",
    "INSERT INTO part AS p VALUES(9,'c@x',1) ON CONFLICT(email) WHERE p.active = 1 DO UPDATE SET active = 3 RETURNING id, email, active",
    "INSERT INTO part VALUES(10,'d@x',1) ON CONFLICT(email) WHERE (active = 1) DO UPDATE SET active = 4 RETURNING id, email, active",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE 1 = active DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE active = 2 DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE active = TRUE DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE active = 1.0 DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE nope = 1 DO NOTHING",
    "INSERT INTO part VALUES(11,'e@x',1) ON CONFLICT(email) WHERE excluded.active = 1 DO NOTHING",
    "INSERT INTO full_t VALUES(1,99) ON CONFLICT(a) WHERE 1 DO UPDATE SET b = 50 RETURNING a, b",
    "INSERT INTO full_t VALUES(3,30) ON CONFLICT(a) WHERE a = 1 DO UPDATE SET b = 60 RETURNING a, b",
    "INSERT INTO full_t VALUES(4,40) ON CONFLICT(a) WHERE nope = 1 DO NOTHING",
    "INSERT INTO full_t VALUES(5,50) ON CONFLICT(b) WHERE 1 DO NOTHING",
  ]
  let ran = run_statements(stats, "part", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id, email, active FROM part ORDER BY id",
    "SELECT a, b FROM full_t ORDER BY a",
  ]
  stats = verify_database(stats, "part", odb, ran.connection.snapshot, dir / "part_verify.db", queries)?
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
  stats = scenario_error_precedence(stats, dir)?
  stats = scenario_upsert(stats, dir)?
  stats = scenario_partial_targets(stats, dir)?
  stats = scenario_update(stats, dir)?
  stats = scenario_transactions(stats, dir)?
  stats = scenario_large(stats, dir)?
  stats = scenario_refusals(stats, dir)?
  stats = scenario_sequence(stats, dir)?
  stats = scenario_random(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} refusals={stats.refusals} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
