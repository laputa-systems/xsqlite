##! Reference tests for DROP TABLE, INDEX, VIEW and TRIGGER and ALTER TABLE RENAME TO, RENAME COLUMN, ADD COLUMN and DROP COLUMN against SQLite 3.54.1: materialized snapshots pass integrity_check and queries, match sqlite_schema rows, schema versions and error messages, reject unsupported objects before changing anything, and survive fixed and random change sequences.

use src.catalog.change
use src.catalog.create
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.sql.parser
use src.storage.space
use src.storage.tree.source
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int}
type SchemaRow = {rowid: Int, kind: Str, name: Str, tbl_name: Str, sql: Str}
type OracleOutcome = {ok: Bool, message: Str}
type UnsupportedCase = {sql: Str, feature: Str}
type Gen = {changes: List[Str], mutations: List[Str], queries: List[Str]}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0)
}

pure count_scenario(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements)
}

proc note_bool(stats: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var next = Stats(scenarios: stats.scenarios, comparisons: stats.comparisons + 1, disagreements: stats.disagreements)
  if !ok {
    next.disagreements += 1
    print f"mismatch {label}: expected [{expected}] actual [{actual}]"
  }
  next
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, expected == actual, expected, actual)
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

pure text_cell(cell: SqlCell) -> Str {
  let anycell: Any = cell
  if anycell is Str { anycell } else { "" }
}

pure int_cell(cell: SqlCell) -> Int {
  let anycell: Any = cell
  if anycell is Int { anycell } else { -1 }
}

type OptText = {present: Bool, text: Str}

pure opt_text_cell(cell: SqlCell) -> OptText {
  let anycell: Any = cell
  if anycell == null {
    OptText(present: false, text: "")
  } else if anycell is Str {
    OptText(present: true, text: anycell)
  } else if anycell is Bytes {
    OptText(present: true, text: anycell.decode_lossy())
  } else {
    OptText(present: false, text: "")
  }
}

pure cell_key(cell: SqlCell) -> Str {
  let anycell: Any = cell
  if anycell == null {
    "NULL"
  } else if anycell is Int {
    "i:" + f"{anycell}"
  } else if anycell is Float {
    "r:" + f"{anycell}"
  } else if anycell is Str {
    "t:" + anycell
  } else if anycell is Bytes {
    "b:" + anycell.hex()
  } else {
    "?"
  }
}

pure shown_native_error(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {feature, message} => "UNSUPPORTED " + feature + ": " + message,
    failure.DbError.Corrupt {message, ..} => "CORRUPT " + message,
    failure.DbError.Misuse {message} => "MISUSE " + message,
    failure.DbError.Constraint {kind, message} => "CONSTRAINT " + message,
    failure.DbError.ResourceLimit {limit, message} => "LIMIT " + limit + ": " + message,
    else => "OTHER ERROR",
  }
}

pure unsupported_feature(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Unsupported {feature, ..} => feature,
    failure.DbError.Sql {message} => "Sql " + message,
    else => "other error",
  }
}

pure sqlite_message(text: Str) -> Str {
  let logic_marker = "SQL logic error: "
  let logic_pos = text.find(logic_marker)
  if logic_pos != null {
    let offset = (logic_pos ?? 0) + logic_marker.byte_len()
    return text.byte_slice(offset: offset, length: text.byte_len() - offset)
  }
  let constraint_marker = "constraint failed: "
  let constraint_pos = text.find(constraint_marker)
  if constraint_pos != null {
    let offset = (constraint_pos ?? 0) + constraint_marker.byte_len()
    return text.byte_slice(offset: offset, length: text.byte_len() - offset)
  }
  text
}

pure deferred_message(column_name: Str) -> Str {
  let marker = "raise(ABORT,'"
  let start_pos = column_name.find(marker)
  if start_pos == null {
    return column_name
  }
  let start = (start_pos ?? 0) + marker.byte_len()
  let end_marker = "')"
  let end_rel = column_name.byte_slice(offset: start, length: column_name.byte_len() - start).find(end_marker)
  if end_rel == null {
    column_name.byte_slice(offset: start, length: column_name.byte_len() - start)
  } else {
    let end = start + (end_rel ?? 0)
    column_name.byte_slice(offset: start, length: end - start)
  }
}

proc parse_statement(sql_text: Str) -> Result[ast.Parsed] {
  let maybe = parser.parse_next(sql_text, lim())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "test statement is empty"))
  }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  var parts: List[Bytes] = []
  for number in range(1, snapshot.page_count + 1) {
    parts += [source.read_page(snapshot, number)?]
  }
  match path.write(bytes.concat(parts)) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message)),
  }
}

proc schema_rows(db) -> Result[List[SchemaRow]] {
  let answer = db.query("SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
  var rows: List[SchemaRow] = []
  for row in answer.rows {
    let sql_opt = opt_text_cell(row[4])
    rows += [SchemaRow(rowid: int_cell(row[0]), kind: text_cell(row[1]), name: text_cell(row[2]), tbl_name: text_cell(row[3]), sql: if sql_opt.present { sql_opt.text } else { "NULL" })]
  }
  Ok(rows)
}

pure schema_row_equal(expected: SchemaRow, actual: SchemaRow) -> Bool {
  if expected.rowid != actual.rowid { return false }
  if expected.kind != actual.kind { return false }
  if expected.name != actual.name { return false }
  if expected.tbl_name != actual.tbl_name { return false }
  expected.sql == actual.sql
}

pure shown_schema_row(row: SchemaRow) -> Str {
  f"{row.rowid}|{row.kind}|{row.name}|{row.tbl_name}|" + row.sql
}

proc compare_schema_rows(stats: Stats, label: Str, expected: List[SchemaRow], actual: List[SchemaRow]) -> Stats {
  var next = check_int(stats, label + " schema row count", expected.len(), actual.len())
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(n) {
    let e = expected[i]
    let a = actual[i]
    next = note_bool(next, label + f" schema row {i}", schema_row_equal(e, a), shown_schema_row(e), shown_schema_row(a))
  }
  next
}

proc check_integrity(stats: Stats, label: Str, db) -> Result[Stats] {
  let answer = db.query("PRAGMA integrity_check")?
  var first = ""
  if answer.rows.len() > 0 {
    first = text_cell(answer.rows[0][0])
  }
  let ok = answer.rows.len() == 1 and first == "ok"
  Ok(note_bool(stats, label + " integrity_check", ok, "ok (1 row)", f"{answer.rows.len()} rows first " + first))
}

proc compare_header(stats: Stats, label: Str, native_db, oracle_db) -> Result[Stats] {
  let native_version = native_db.query("PRAGMA schema_version")?
  let oracle_version = oracle_db.query("PRAGMA schema_version")?
  var next = stats
  if native_version.rows.len() == 1 and oracle_version.rows.len() == 1 {
    next = check_int(next, label + " schema_version", int_cell(oracle_version.rows[0][0]), int_cell(native_version.rows[0][0]))
  } else {
    next = note_bool(next, label + " schema_version row count", false, "1", f"{native_version.rows.len()} vs {oracle_version.rows.len()}")
  }
  let native_encoding = native_db.query("PRAGMA encoding")?
  let oracle_encoding = oracle_db.query("PRAGMA encoding")?
  if native_encoding.rows.len() == 1 and oracle_encoding.rows.len() == 1 {
    next = check_text(next, label + " encoding", text_cell(oracle_encoding.rows[0][0]), text_cell(native_encoding.rows[0][0]))
  } else {
    next = note_bool(next, label + " encoding row count", false, "1", f"{native_encoding.rows.len()} vs {oracle_encoding.rows.len()}")
  }
  Ok(next)
}

proc compare_query(stats: Stats, label: Str, native_db, oracle_db, sql_text: Str) -> Result[Stats] {
  let left = oracle_db.query(sql_text)?
  let right = native_db.query(sql_text)?
  var next = check_int(stats, label + " columns", left.columns.len(), right.columns.len())
  next = check_int(next, label + " rows", left.rows.len(), right.rows.len())
  let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
  for j in range(nc) {
    next = check_text(next, label + f" column name {j}", left.columns[j], right.columns[j])
  }
  let nr = if left.rows.len() < right.rows.len() { left.rows.len() } else { right.rows.len() }
  for i in range(nr) {
    for j in range(nc) {
      next = check_text(next, label + f" cell {i},{j}", cell_key(left.rows[i][j]), cell_key(right.rows[i][j]))
    }
  }
  Ok(next)
}

proc oracle_failure_message(oracle_path: Path, dir: Path, tag: Str, sql_text: Str) -> Result[Str] {
  let probe_path = dir / (tag + ".probe.db")
  if probe_path.exists()? {
    probe_path.remove()?
  }
  probe_path.write(oracle_path.read_bytes()?)?
  let db = sqlite.open(probe_path)?
  var out = ""
  match db.execute(sql_text) {
    Ok(_) => { out = "" },
    Err(error) => {
      if error.message.find("result columns") != null {
        match db.query(sql_text) {
          Ok(result) => {
            if result.columns.len() > 0 {
              out = deferred_message(result.columns[0])
            } else {
              out = "deferred error"
            }
          },
          Err(query_error) => { out = sqlite_message(query_error.message) },
        }
      } else {
        out = sqlite_message(error.message)
      }
    },
  }
  db.close()
  Ok(out)
}

proc run_change_scenario(dir: Path, name: Str, page_size: Int, base: List[Str], changes: List[Str], mutations: List[Str], queries: List[Str], stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let label = name + "_" + f"{page_size}"
  let base_path = dir / (label + "_base.db")
  let oracle_path = dir / (label + "_oracle.db")
  let native_path = dir / (label + "_native.db")
  let maker = sqlite.open(base_path)?
  let _ = maker.execute("PRAGMA page_size=" + f"{page_size}")?
  let _ = maker.execute("VACUUM")?
  for sql_text in base {
    let _ = maker.execute(sql_text)?
  }
  maker.close()
  oracle_path.write(base_path.read_bytes()?)?
  let oracle = sqlite.open(oracle_path)?
  var snapshot = source.open_quiescent(base_path)?
  var step = 0
  for sql_text in changes {
    step += 1
    let tag = label + "_step" + f"{step}"
    var oracle_outcome = OracleOutcome(ok: true, message: "")
    match oracle.execute(sql_text) {
      Ok(_) => {},
      Err(error) => {
        if error.message.find("result columns") != null {
          let expected = oracle_failure_message(oracle_path, dir, tag, sql_text)?
          oracle_outcome = OracleOutcome(ok: false, message: expected)
        } else {
          oracle_outcome = OracleOutcome(ok: false, message: sqlite_message(error.message))
        }
      },
    }
    let parsed = parse_statement(sql_text)?
    var native_outcome = OracleOutcome(ok: true, message: "")
    match change.change(snapshot, parsed, lim()) {
      Ok(made) => { snapshot = made.snapshot },
      Err(error) => { native_outcome = OracleOutcome(ok: false, message: shown_native_error(error)) },
    }
    s = note_bool(s, label + " outcome " + sql_text, oracle_outcome.ok == native_outcome.ok, if oracle_outcome.ok { "ok" } else { "error: " + oracle_outcome.message }, if native_outcome.ok { "ok" } else { "error: " + native_outcome.message })
    if !oracle_outcome.ok and !native_outcome.ok {
      s = check_text(s, label + " error " + sql_text, oracle_outcome.message, native_outcome.message)
    }
  }
  materialize(snapshot, native_path)?
  let native = sqlite.open(native_path)?
  s = check_integrity(s, label, native)?
  let oracle_rows = schema_rows(oracle)?
  let native_rows = schema_rows(native)?
  s = compare_schema_rows(s, label, oracle_rows, native_rows)
  s = compare_header(s, label, native, oracle)?
  for sql_text in mutations {
    var oracle_ok = true
    var native_ok = true
    match oracle.execute(sql_text) {
      Ok(_) => {},
      Err(error) => { oracle_ok = false },
    }
    match native.execute(sql_text) {
      Ok(_) => {},
      Err(error) => { native_ok = false },
    }
    s = note_bool(s, label + " mutation " + sql_text, oracle_ok == native_ok, if oracle_ok { "ok" } else { "error" }, if native_ok { "ok" } else { "error" })
  }
  s = check_integrity(s, label + " after mutations", native)?
  for sql_text in queries {
    s = compare_query(s, label + " query", native, oracle, sql_text)?
  }
  native.close()
  oracle.close()
  Ok(s)
}

proc run_create_scenario(dir: Path, name: Str, page_size: Int, creates: List[Str], changes: List[Str], stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let label = name + "_" + f"{page_size}"
  let oracle_path = dir / (label + "_oracle.db")
  let native_path = dir / (label + "_native.db")
  let oracle = sqlite.open(oracle_path)?
  let _ = oracle.execute("PRAGMA page_size=" + f"{page_size}")?
  let _ = oracle.execute("VACUUM")?
  var snapshot = space.new_database(page_size)?
  for sql_text in creates {
    let _ = oracle.execute(sql_text)?
    let parsed = parse_statement(sql_text)?
    let made = create.create(snapshot, parsed, lim())?
    snapshot = made.snapshot
  }
  var step = 0
  for sql_text in changes {
    step += 1
    let tag = label + "_step" + f"{step}"
    var oracle_outcome = OracleOutcome(ok: true, message: "")
    match oracle.execute(sql_text) {
      Ok(_) => {},
      Err(error) => {
        if error.message.find("result columns") != null {
          let expected = oracle_failure_message(oracle_path, dir, tag, sql_text)?
          oracle_outcome = OracleOutcome(ok: false, message: expected)
        } else {
          oracle_outcome = OracleOutcome(ok: false, message: sqlite_message(error.message))
        }
      },
    }
    let parsed = parse_statement(sql_text)?
    var native_outcome = OracleOutcome(ok: true, message: "")
    match change.change(snapshot, parsed, lim()) {
      Ok(made) => { snapshot = made.snapshot },
      Err(error) => { native_outcome = OracleOutcome(ok: false, message: shown_native_error(error)) },
    }
    s = note_bool(s, label + " outcome " + sql_text, oracle_outcome.ok == native_outcome.ok, if oracle_outcome.ok { "ok" } else { "error: " + oracle_outcome.message }, if native_outcome.ok { "ok" } else { "error: " + native_outcome.message })
    if !oracle_outcome.ok and !native_outcome.ok {
      s = check_text(s, label + " error " + sql_text, oracle_outcome.message, native_outcome.message)
    }
  }
  materialize(snapshot, native_path)?
  let native = sqlite.open(native_path)?
  s = check_integrity(s, label, native)?
  let oracle_rows = schema_rows(oracle)?
  let native_rows = schema_rows(native)?
  s = compare_schema_rows(s, label, oracle_rows, native_rows)
  s = compare_header(s, label, native, oracle)?
  native.close()
  oracle.close()
  Ok(s)
}

proc run_unsupported_scenario(dir: Path, stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let base_path = dir / "unsupported_base.db"
  let oracle_path = dir / "unsupported_oracle.db"
  let native_path = dir / "unsupported_native.db"
  let maker = sqlite.open(base_path)?
  let _ = maker.execute("PRAGMA page_size=4096")?
  let _ = maker.execute("VACUUM")?
  let _ = maker.execute("CREATE TABLE t(a INT, b TEXT)")?
  let _ = maker.execute("INSERT INTO t VALUES(1, 'x')")?
  let _ = maker.execute("CREATE TABLE gen(a INT, b INT GENERATED ALWAYS AS (a + 1) VIRTUAL)")?
  let _ = maker.execute("CREATE TABLE ctas AS SELECT 1 AS x")?
  let _ = maker.execute("CREATE VIRTUAL TABLE vt USING fts5(x)")?
  maker.close()
  oracle_path.write(base_path.read_bytes()?)?
  let base_snapshot = source.open_quiescent(base_path)?
  let before = space.read_header(base_snapshot)?
  let cases = [
    UnsupportedCase(sql: "ALTER TABLE vt RENAME TO vt2", feature: "virtual table"),
    UnsupportedCase(sql: "DROP TABLE vt", feature: "virtual table"),
    UnsupportedCase(sql: "ALTER TABLE vt RENAME COLUMN x TO y", feature: "virtual table"),
    UnsupportedCase(sql: "ALTER TABLE gen ADD COLUMN c INT", feature: "generated column"),
    UnsupportedCase(sql: "ALTER TABLE gen RENAME TO gen2", feature: "generated column"),
    UnsupportedCase(sql: "ALTER TABLE gen DROP COLUMN a", feature: "generated column"),
    UnsupportedCase(sql: "DROP TABLE gen", feature: "generated column"),
    UnsupportedCase(sql: "ALTER TABLE t ADD COLUMN g INT GENERATED ALWAYS AS (a + 1) VIRTUAL", feature: "generated column"),
    UnsupportedCase(sql: "ALTER TABLE t ADD COLUMN cc TEXT COLLATE CUSTOM", feature: "custom collation"),
  ]
  for item in cases {
    let parsed = parse_statement(item.sql)?
    match change.change(base_snapshot, parsed, lim()) {
      Ok(_) => {
        s = note_bool(s, "unsupported should fail " + item.sql, false, "Unsupported " + item.feature, "ok")
      },
      Err(error) => {
        s = check_text(s, "unsupported feature " + item.sql, item.feature, unsupported_feature(error))
      },
    }
    let after_fail = space.read_header(base_snapshot)?
    s = check_int(s, "unsupported keeps cookie " + item.sql, before.schema_cookie, after_fail.schema_cookie)
    s = check_int(s, "unsupported keeps page count " + item.sql, before.page_count, after_fail.page_count)
  }
  let oracle = sqlite.open(oracle_path)?
  var snapshot = base_snapshot
  let supported_ops = [
    "DROP TABLE ctas",
    "ALTER TABLE t RENAME TO t2",
    "ALTER TABLE t2 ADD COLUMN c INT",
    "ALTER TABLE t2 DROP COLUMN c",
  ]
  for sql_text in supported_ops {
    let _ = oracle.execute(sql_text)?
    let parsed = parse_statement(sql_text)?
    let made = change.change(snapshot, parsed, lim())?
    snapshot = made.snapshot
    s = note_bool(s, "supported beside unsupported " + sql_text, true, "ok", "ok")
  }
  materialize(snapshot, native_path)?
  let native = sqlite.open(native_path)?
  s = check_integrity(s, "unsupported_normal_ops", native)?
  let oracle_rows = schema_rows(oracle)?
  let native_rows = schema_rows(native)?
  s = compare_schema_rows(s, "unsupported_normal_ops", oracle_rows, native_rows)
  s = compare_header(s, "unsupported_normal_ops", native, oracle)?
  native.close()
  oracle.close()
  Ok(s)
}

proc run_using_scenario(dir: Path, page_size: Int, stats: Stats) -> Result[Stats] {
  let base = [
    "CREATE TABLE t(a INT, b TEXT)",
    "CREATE TABLE u(a INT, b TEXT)",
    "CREATE VIEW v AS SELECT a FROM t JOIN u USING(a)",
    "CREATE VIEW v2 AS SELECT b FROM t JOIN u USING(b)",
    "INSERT INTO t VALUES(1, 'x')",
    "INSERT INTO u VALUES(1, 'y')",
  ]
  let changes = [
    "ALTER TABLE t RENAME COLUMN a TO aa",
    "ALTER TABLE t RENAME COLUMN b TO bb",
    "ALTER TABLE t DROP COLUMN a",
    "ALTER TABLE t DROP COLUMN b",
  ]
  let queries = [
    "SELECT rowid, name FROM sqlite_schema ORDER BY rowid",
  ]
  var s = stats
  s = run_change_scenario(dir, "using", page_size, base, changes, [], queries, s)?
  Ok(s)
}

proc run_drop_dependents(dir: Path, page_size: Int, stats: Stats) -> Result[Stats] {
  var s = stats
  s = run_change_scenario(dir, "drop_dep_index", page_size, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c INT)",
    "CREATE TRIGGER tr AFTER UPDATE OF b ON t BEGIN SELECT new.b; END",
    "CREATE INDEX ix ON t(b)",
    "CREATE VIEW v AS SELECT t.b FROM t",
  ], [
    "ALTER TABLE t DROP COLUMN b",
  ], [], [], s)?
  s = run_change_scenario(dir, "drop_dep_trigger", page_size, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)",
    "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT NEW.B; END",
    "CREATE VIEW v AS SELECT T.B FROM t",
  ], [
    "ALTER TABLE t DROP COLUMN b",
  ], [], [], s)?
  s = run_change_scenario(dir, "drop_dep_view", page_size, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)",
    "CREATE VIEW v AS SELECT b FROM t",
    "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT new.b; END",
  ], [
    "ALTER TABLE t DROP COLUMN b",
  ], [], [], s)?
  s = run_change_scenario(dir, "drop_dep_table", page_size, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b INT, c TEXT, UNIQUE(b))",
    "CREATE TABLE fk(a INT, b INT, FOREIGN KEY(b) REFERENCES t(b))",
    "CREATE TABLE ck(a INT, b INT, CHECK(b > 0))",
  ], [
    "ALTER TABLE t DROP COLUMN b",
    "ALTER TABLE fk DROP COLUMN b",
    "ALTER TABLE ck DROP COLUMN b",
  ], [], [], s)?
  Ok(s)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  for page_size in [512, 4096, 65536] {
    stats = run_change_scenario(dir, "drops", page_size, [
      "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT UNIQUE, b TEXT)",
      "INSERT INTO t(a,b) VALUES(1,'one'),(2,'two')",
      "CREATE INDEX ix_t ON t(b)",
      "CREATE VIEW v AS SELECT a, b FROM t",
      "CREATE TRIGGER tr_t AFTER INSERT ON t BEGIN SELECT 1; END",
      "CREATE TRIGGER tv INSTEAD OF INSERT ON v BEGIN SELECT 1; END",
      "CREATE TABLE log(m TEXT)",
      "INSERT INTO log VALUES('seed')",
      "CREATE TRIGGER tr_log AFTER INSERT ON log BEGIN SELECT 1; END",
      "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, z TEXT UNIQUE) WITHOUT ROWID",
      "INSERT INTO wr VALUES('a',1,'u1'),('b',2,'u2')",
      "CREATE TABLE big(id INTEGER PRIMARY KEY, data BLOB)",
      "INSERT INTO big VALUES(1, zeroblob(3000)), (2, X'0102')",
      "CREATE INDEX ix_big ON big(data)",
    ], [
      "DROP VIEW v",
      "DROP TRIGGER tr_log",
      "DROP INDEX ix_t",
      "DROP TABLE t",
      "DROP TABLE big",
      "DROP TABLE wr",
      "DROP TABLE IF EXISTS missing",
    ], [
      "INSERT INTO log VALUES('after')",
    ], [
      "SELECT m FROM log ORDER BY rowid",
      "SELECT name, seq FROM sqlite_sequence ORDER BY name",
    ], stats)?
  }
  for page_size in [512, 4096, 65536] {
    stats = run_change_scenario(dir, "rename_table", page_size, [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT UNIQUE)",
      "INSERT INTO t VALUES(1, 10, 'x'), (2, 20, 'y'), (3, NULL, NULL)",
      "CREATE INDEX ix ON t(b DESC, a)",
      "CREATE VIEW v AS SELECT t.b, a FROM t WHERE t.b > '' ORDER BY t.b",
      "CREATE TABLE log(m TEXT)",
      "CREATE TRIGGER tr AFTER UPDATE OF b ON t WHEN new.b IS NOT NULL BEGIN INSERT INTO log VALUES(new.b); END",
      "CREATE TABLE u(id INTEGER PRIMARY KEY, ref INT REFERENCES t(id))",
      "INSERT INTO u VALUES(1,1),(2,2)",
      "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, z TEXT UNIQUE) WITHOUT ROWID",
      "INSERT INTO wr VALUES('a',1,'u1'),('b',2,'u2')",
    ], [
      "ALTER TABLE t RENAME TO t2",
      "ALTER TABLE t2 RENAME TO [new t]",
      "ALTER TABLE wr RENAME TO wr2",
      "ALTER TABLE u RENAME TO u2",
    ], [
      "INSERT INTO \"new t\"(a, b) VALUES(30, 'z')",
      "UPDATE \"new t\" SET b = 'q' WHERE id = 1",
      "INSERT INTO wr2 VALUES('c', 3, 'u3')",
      "INSERT INTO u2 VALUES(3, 3)",
    ], [
      "SELECT id, a, b FROM \"new t\" ORDER BY id",
      "SELECT * FROM v ORDER BY 1",
      "SELECT k, v FROM wr2 ORDER BY k",
      "SELECT id, ref FROM u2 ORDER BY id",
      "SELECT m FROM log ORDER BY rowid",
    ], stats)?
  }
  for page_size in [512, 4096, 65536] {
    stats = run_change_scenario(dir, "rename_column", page_size, [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT UNIQUE, c REAL)",
      "INSERT INTO t VALUES(1, 10, 'x', 1.5), (2, 20, 'Y', 2.5), (3, NULL, NULL, NULL)",
      "CREATE INDEX ix ON t(b COLLATE NOCASE DESC, a)",
      "CREATE INDEX ix_expr ON t(lower(b)) WHERE c > 0",
      "CREATE TABLE u(id INTEGER PRIMARY KEY, a INT, b TEXT)",
      "INSERT INTO u VALUES(1, 5, 'x'), (2, 6, 'z')",
      "CREATE VIEW v1 AS SELECT x.b, x.a AS b FROM t AS x WHERE x.b = 'q' ORDER BY b",
      "CREATE VIEW v2 AS SELECT (SELECT b FROM t WHERE t.b = 'x') AS z FROM t",
      "CREATE VIEW v3 AS SELECT a AS b FROM t WHERE b > '' GROUP BY b HAVING b > 0 ORDER BY b",
      "CREATE VIEW v4 AS WITH t AS (SELECT 1 AS a) SELECT a FROM t",
      "CREATE VIEW v5 AS SELECT CAST(b AS INT), b COLLATE NOCASE, max(b), b || 'b' FROM t WHERE b LIKE 'b%' GROUP BY b ORDER BY b",
      "CREATE TRIGGER tr AFTER UPDATE OF b ON t WHEN new.b <> old.b BEGIN INSERT INTO t(a, b) VALUES(new.a, new.b); END",
      "CREATE TRIGGER tr2 AFTER INSERT ON u BEGIN SELECT t.b, u.b FROM t, u WHERE t.a = new.a; END",
      "CREATE TABLE log(m TEXT)",
      "CREATE VIEW v6 AS SELECT b FROM t NATURAL JOIN u",
    ], [
      "ALTER TABLE t RENAME COLUMN b TO \"Bee Two\"",
      "ALTER TABLE t RENAME COLUMN a TO x",
      "ALTER TABLE u RENAME COLUMN b TO ub",
      "ALTER TABLE t RENAME COLUMN x TO a",
      "ALTER TABLE t RENAME COLUMN \"Bee Two\" TO B",
    ], [
      "UPDATE t SET B = 'Q' WHERE id = 1",
      "INSERT INTO u VALUES(3, 7, 'w')",
    ], [
      "SELECT id, a, B, c FROM t ORDER BY id",
      "SELECT * FROM v1 ORDER BY 1",
      "SELECT * FROM v2 ORDER BY 1",
      "SELECT * FROM v3 ORDER BY 1",
      "SELECT * FROM v4",
      "SELECT * FROM v5 ORDER BY 1, 2",
      "SELECT * FROM v6 ORDER BY 1",
      "SELECT id, a, ub FROM u ORDER BY id",
    ], stats)?
  }
  for page_size in [512, 4096, 65536] {
    stats = run_change_scenario(dir, "add_drop_column", page_size, [
      "CREATE TABLE t(a INT, b TEXT, c REAL)",
      "INSERT INTO t VALUES(1, 'x', 1.5), (NULL, NULL, NULL), (2, 'y', 2.5)",
      "CREATE TABLE tpk(id INTEGER PRIMARY KEY, x TEXT)",
      "INSERT INTO tpk VALUES(1, 'p'), (2, 'q')",
      "CREATE TABLE w(k TEXT PRIMARY KEY, v INT, z TEXT) WITHOUT ROWID",
      "INSERT INTO w VALUES('k1', 1, 'a'), ('k2', NULL, NULL), ('k3', 3, 'c')",
      "CREATE TABLE strt(i INT, t TEXT) STRICT",
      "INSERT INTO strt VALUES(1, 's'), (2, 't')",
      "CREATE TABLE tc(a INT, b TEXT, CHECK(a >= 0))",
      "INSERT INTO tc VALUES(1, 'm'), (0, NULL)",
      "CREATE TABLE seq(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
      "INSERT INTO seq(x) VALUES('s1')",
    ], [
      "ALTER TABLE t ADD COLUMN d TEXT DEFAULT 'd'",
      "ALTER TABLE t ADD COLUMN e REAL DEFAULT 2.5",
      "ALTER TABLE t DROP COLUMN b",
      "ALTER TABLE t DROP COLUMN a",
      "ALTER TABLE t ADD COLUMN f INT NOT NULL DEFAULT 9",
      "ALTER TABLE tpk ADD COLUMN y INT NOT NULL DEFAULT 7",
      "ALTER TABLE tpk DROP COLUMN x",
      "ALTER TABLE w ADD COLUMN extra TEXT DEFAULT 'q'",
      "ALTER TABLE w DROP COLUMN v",
      "ALTER TABLE strt ADD COLUMN n INT DEFAULT 0",
      "ALTER TABLE tc ADD COLUMN z TEXT",
      "ALTER TABLE tc DROP COLUMN b",
      "ALTER TABLE seq ADD COLUMN more TEXT DEFAULT 'm'",
    ], [
      "INSERT INTO t(c, d, f) VALUES(3.5, 'w', 1)",
      "INSERT INTO tpk(y) VALUES(8)",
      "INSERT INTO w(k, z, extra) VALUES('k4', 'd', NULL)",
      "INSERT INTO strt(i, t, n) VALUES(3, 'u', 2)",
      "INSERT INTO tc(a, z) VALUES(1, 'q')",
    ], [
      "SELECT c, typeof(c), d, e, f FROM t ORDER BY rowid",
      "SELECT id, y FROM tpk ORDER BY id",
      "SELECT k, z, extra FROM w ORDER BY k",
      "SELECT i, t, n FROM strt ORDER BY rowid",
      "SELECT a, z FROM tc ORDER BY rowid",
      "SELECT id, x, more FROM seq ORDER BY id",
    ], stats)?
  }
  stats = run_change_scenario(dir, "negative_errors", 4096, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT UNIQUE, c INT CHECK(c > 0))",
    "CREATE INDEX ix ON t(c)",
    "CREATE VIEW v AS SELECT t.c FROM t",
    "CREATE TRIGGER tr AFTER UPDATE OF c ON t BEGIN SELECT new.c; END",
    "CREATE TABLE u(a INT, b INT, FOREIGN KEY(b) REFERENCES t(a))",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, z TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE seq(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE st(i INT) STRICT",
  ], [
    "DROP TABLE missing",
    "DROP TABLE IF EXISTS missing",
    "DROP VIEW missing",
    "DROP VIEW t",
    "DROP INDEX missing",
    "DROP INDEX sqlite_autoindex_t_1",
    "DROP TRIGGER missing",
    "DROP TABLE sqlite_sequence",
    "ALTER TABLE missing RENAME TO x",
    "ALTER TABLE t RENAME TO t",
    "ALTER TABLE t RENAME TO v",
    "ALTER TABLE t RENAME TO sqlite_x",
    "ALTER TABLE v RENAME TO x",
    "ALTER TABLE sqlite_sequence RENAME TO s2",
    "ALTER TABLE t RENAME COLUMN z TO y",
    "ALTER TABLE t RENAME COLUMN b TO a",
    "ALTER TABLE t RENAME COLUMN b TO rowid",
    "ALTER TABLE v RENAME COLUMN a TO b",
    "ALTER TABLE t ADD COLUMN a TEXT",
    "ALTER TABLE t ADD COLUMN p INT PRIMARY KEY",
    "ALTER TABLE t ADD COLUMN q INT UNIQUE",
    "ALTER TABLE t ADD COLUMN r INT NOT NULL",
    "ALTER TABLE t ADD COLUMN s INT NOT NULL DEFAULT NULL",
    "ALTER TABLE t ADD COLUMN s2 TEXT DEFAULT (lower('X'))",
    "ALTER TABLE t ADD COLUMN s3 INT REFERENCES t(a) DEFAULT 1",
    "ALTER TABLE t ADD COLUMN s4 INT CHECK(nope > 0)",
    "ALTER TABLE st ADD COLUMN bad VARCHAR",
    "ALTER TABLE t DROP COLUMN a",
    "ALTER TABLE t DROP COLUMN b",
    "ALTER TABLE t DROP COLUMN c",
    "ALTER TABLE u DROP COLUMN b",
    "ALTER TABLE oops DROP COLUMN a",
    "ALTER TABLE t DROP COLUMN nope",
    "ALTER TABLE wr DROP COLUMN k",
    "ALTER TABLE t DROP COLUMN [b]",
  ], [], [], stats)?
  stats = run_change_scenario(dir, "ifexists_noops", 4096, [
    "CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT UNIQUE)",
    "CREATE INDEX ix ON t(a)",
    "CREATE VIEW v AS SELECT a FROM t",
    "CREATE TRIGGER tr AFTER INSERT ON t BEGIN SELECT 1; END",
  ], [
    "DROP TABLE IF EXISTS missing",
    "DROP INDEX IF EXISTS missing",
    "DROP VIEW IF EXISTS missing",
    "DROP TRIGGER IF EXISTS missing",
    "DROP TABLE IF EXISTS v",
    "DROP TABLE IF EXISTS ix",
    "DROP INDEX IF EXISTS sqlite_autoindex_t_1",
    "DROP VIEW IF EXISTS t",
    "DROP VIEW IF EXISTS ix",
    "DROP INDEX IF EXISTS v",
    "DROP TRIGGER IF EXISTS ix",
    "DROP TABLE IF EXISTS sqlite_sequence",
  ], [], [
    "SELECT name, sql FROM sqlite_schema ORDER BY rowid",
  ], stats)?
  stats = run_using_scenario(dir, 4096, stats)?
  stats = run_drop_dependents(dir, 4096, stats)?
  stats = run_change_scenario(dir, "create_origin", 4096, [], [
    "DROP TABLE missing",
    "DROP INDEX missing",
    "DROP VIEW missing",
    "DROP TRIGGER missing",
  ], [], [], stats)?
  stats = run_create_scenario(dir, "created_then_changed", 4096, [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT UNIQUE, c REAL)",
    "CREATE INDEX ix ON t(b DESC, a)",
    "CREATE VIEW v AS SELECT t.b, a FROM t WHERE t.b > ''",
    "CREATE TABLE log(m TEXT)",
    "CREATE TRIGGER tr AFTER UPDATE OF b ON t WHEN new.b IS NOT NULL BEGIN INSERT INTO log VALUES(new.b); END",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, r INT REFERENCES t(a))",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, z TEXT UNIQUE) WITHOUT ROWID",
  ], [
    "ALTER TABLE t RENAME TO t2",
    "ALTER TABLE t2 RENAME COLUMN b TO bee",
    "ALTER TABLE t2 ADD COLUMN d TEXT DEFAULT 'd'",
    "ALTER TABLE wr RENAME TO wr2",
    "ALTER TABLE wr2 ADD COLUMN extra TEXT DEFAULT 'e'",
    "ALTER TABLE wr2 DROP COLUMN v",
    "ALTER TABLE log RENAME TO events",
    "DROP INDEX ix",
    "DROP VIEW v",
    "DROP TABLE u",
  ], stats)?
  stats = run_unsupported_scenario(dir, stats)?
  let rbase = random_base()
  for seed in [7, 13, 29, 43, 61, 79] {
    let plan = generate_changes(seed)
    stats = run_change_scenario(dir, "random_" + f"{seed}", 4096, rbase, plan.changes, plan.mutations, plan.queries, stats)?
  }
  let negative = check_negative_control()
  assert negative, "deliberately wrong schema expectation must be detected"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={negative} disagreements={stats.disagreements}"
  print "reference ok"
}

proc check_negative_control() -> Bool {
  let expected = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql: "CREATE TABLE t(a)")
  let actual = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql: "CREATE TABLE t(a)")
  let altered = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql: "CREATE TABLE t(a INT)")
  assert schema_row_equal(expected, actual), "comparator accepts equal schema rows"
  assert !schema_row_equal(altered, actual), "comparator rejects a changed schema row"
  let int_value: SqlCell = 1
  let float_value: SqlCell = 1.0
  assert cell_key(int_value) == "i:1", "cell key keeps integer type"
  cell_key(int_value) != cell_key(float_value) and schema_row_equal(expected, altered) == false
}

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

pure remove_at(items: List[Str], index: Int) -> List[Str] {
  var out: List[Str] = []
  for i in range(items.len()) {
    if i != index {
      out += [items[i]]
    }
  }
  out
}

proc random_base() -> List[Str] {
  [
    "CREATE TABLE t0(id INTEGER PRIMARY KEY, c0 TEXT, c1 INT, c2 REAL)",
    "CREATE INDEX ix0 ON t0(c0, c1 DESC)",
    "CREATE TABLE t1(k TEXT PRIMARY KEY, v INT, w TEXT) WITHOUT ROWID",
    "CREATE TABLE t2(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT, y INT)",
    "CREATE TABLE log(msg TEXT)",
    "CREATE TABLE u(ref INT REFERENCES t0(id), note TEXT)",
    "CREATE VIEW v0 AS SELECT id, c0, c1, c2 FROM t0 WHERE c1 > 0 ORDER BY c0",
    "CREATE VIEW v1 AS SELECT t0.c0, t1.w FROM t0 JOIN t1 ON t0.id = t1.v",
    "CREATE TRIGGER tr0 AFTER UPDATE OF c0 ON t0 WHEN new.c0 <> old.c0 BEGIN INSERT INTO log VALUES(new.c0); END",
    "CREATE TRIGGER tr1 AFTER INSERT ON t1 BEGIN UPDATE t0 SET c2 = new.v WHERE id = new.v; INSERT INTO u(ref, note) VALUES(new.v, new.w); END",
    "CREATE TABLE gone(id INTEGER PRIMARY KEY, payload TEXT)",
    "CREATE INDEX ix_gone ON gone(payload)",
    "CREATE TRIGGER tr_gone AFTER INSERT ON gone BEGIN INSERT INTO log VALUES(new.payload); END",
    "INSERT INTO t0 VALUES(1, 'a', 5, 1.5), (2, 'b', 0, 2.5), (3, 'c', -1, NULL), (4, NULL, 7, 3.0)",
    "INSERT INTO t1 VALUES('k1', 1, 'w1'), ('k2', 2, 'w2'), ('k3', 3, 'w3')",
    "INSERT INTO t2(x, y) VALUES('x1', 1), ('x2', NULL)",
    "INSERT INTO log VALUES('start')",
    "INSERT INTO u VALUES(1, 'n1')",
    "INSERT INTO gone VALUES(1, 'g1'), (2, zeroblob(3000))",
  ]
}

proc generate_changes(seed: Int) -> Gen {
  var t0 = "t0"
  var t1 = "t1"
  var t2 = "t2"
  var log_name = "log"
  var gone_name = "gone"
  var gone_alive = true
  var ix_alive = true
  var v1_alive = true
  var tr0_alive = true
  var tr1_alive = true
  var c0 = "c0"
  var c1 = "c1"
  var c2 = "c2"
  var vcol = "v"
  var wcol = "w"
  var xcol = "x"
  var ycol = "y"
  var t0_added: List[Str] = []
  var t1_added: List[Str] = []
  var t2_added: List[Str] = []
  var add_counter = 0
  var name_counter = 0
  var changes: List[Str] = []
  var rng = seed * 7919 + 12345
  for step in range(12) {
    rng = advance(rng)
    let choice = rng % 7
    if choice == 0 {
      rng = advance(rng)
      let pick = rng % 4
      var old_tbl = t0
      if pick == 1 {
        old_tbl = t1
      } else if pick == 2 {
        old_tbl = t2
      } else if pick == 3 {
        old_tbl = log_name
      }
      let new_name = f"tb_{seed}_{name_counter}"
      name_counter += 1
      changes += [f"ALTER TABLE {old_tbl} RENAME TO {new_name}"]
      if pick == 0 {
        t0 = new_name
      } else if pick == 1 {
        t1 = new_name
      } else if pick == 2 {
        t2 = new_name
      } else {
        log_name = new_name
      }
    } else if choice == 1 {
      rng = advance(rng)
      let pick = rng % 3
      rng = advance(rng)
      let new_name = f"c_{seed}_{name_counter}"
      name_counter += 1
      if pick == 0 {
        let which = rng % 3
        var old_col = c0
        if which == 0 {
          old_col = c0
          c0 = new_name
        } else if which == 1 {
          old_col = c1
          c1 = new_name
        } else {
          old_col = c2
          c2 = new_name
        }
        changes += [f"ALTER TABLE {t0} RENAME COLUMN {old_col} TO {new_name}"]
      } else if pick == 1 {
        let which = rng % 2
        var old_col = vcol
        if which == 0 {
          old_col = vcol
          vcol = new_name
        } else {
          old_col = wcol
          wcol = new_name
        }
        changes += [f"ALTER TABLE {t1} RENAME COLUMN {old_col} TO {new_name}"]
      } else {
        let which = rng % 2
        var old_col = xcol
        if which == 0 {
          old_col = xcol
          xcol = new_name
        } else {
          old_col = ycol
          ycol = new_name
        }
        changes += [f"ALTER TABLE {t2} RENAME COLUMN {old_col} TO {new_name}"]
      }
    } else if choice == 2 {
      rng = advance(rng)
      let pick = rng % 3
      let new_name = f"a_{seed}_{add_counter}"
      let variant = rng % 4
      var decl = "INT"
      if variant == 1 {
        decl = f"TEXT DEFAULT 'd{add_counter}'"
      } else if variant == 2 {
        decl = f"REAL DEFAULT {add_counter}.5"
      } else if variant == 3 {
        decl = f"INT NOT NULL DEFAULT {add_counter}"
      }
      add_counter += 1
      if pick == 0 {
        changes += [f"ALTER TABLE {t0} ADD COLUMN {new_name} {decl}"]
        t0_added += [new_name]
      } else if pick == 1 {
        changes += [f"ALTER TABLE {t1} ADD COLUMN {new_name} {decl}"]
        t1_added += [new_name]
      } else {
        changes += [f"ALTER TABLE {t2} ADD COLUMN {new_name} {decl}"]
        t2_added += [new_name]
      }
    } else if choice == 3 {
      let total = t0_added.len() + t1_added.len() + t2_added.len()
      if total > 0 {
        rng = advance(rng)
        let which = rng % total
        if which < t0_added.len() {
          let col = t0_added[which]
          changes += [f"ALTER TABLE {t0} DROP COLUMN {col}"]
          t0_added = remove_at(t0_added, which)
        } else if which < t0_added.len() + t1_added.len() {
          let index = which - t0_added.len()
          let col = t1_added[index]
          changes += [f"ALTER TABLE {t1} DROP COLUMN {col}"]
          t1_added = remove_at(t1_added, index)
        } else {
          let index = which - t0_added.len() - t1_added.len()
          let col = t2_added[index]
          changes += [f"ALTER TABLE {t2} DROP COLUMN {col}"]
          t2_added = remove_at(t2_added, index)
        }
      } else {
        let new_name = f"a_{seed}_{add_counter}"
        add_counter += 1
        changes += [f"ALTER TABLE {t0} ADD COLUMN {new_name} INT"]
        t0_added += [new_name]
      }
    } else if choice == 4 {
      rng = advance(rng)
      let pick = rng % 4
      if pick == 0 {
        if ix_alive {
          changes += ["DROP INDEX ix0"]
          ix_alive = false
        }
      } else if pick == 1 {
        if v1_alive {
          changes += ["DROP VIEW v1"]
          v1_alive = false
        }
      } else if pick == 2 {
        if tr0_alive {
          changes += ["DROP TRIGGER tr0"]
          tr0_alive = false
        }
      } else {
        if tr1_alive {
          changes += ["DROP TRIGGER tr1"]
          tr1_alive = false
        }
      }
    } else if choice == 5 {
      if gone_alive {
        changes += [f"DROP TABLE {gone_name}"]
        gone_alive = false
      }
    } else {
      rng = advance(rng)
      let pick = rng % 4
      var old_tbl = t0
      if pick == 1 {
        old_tbl = t1
      } else if pick == 2 {
        old_tbl = t2
      } else if pick == 3 {
        old_tbl = log_name
      }
      let new_name = f"tb_{seed}_{name_counter}"
      name_counter += 1
      changes += [f"ALTER TABLE {old_tbl} RENAME TO {new_name}"]
      if pick == 0 {
        t0 = new_name
      } else if pick == 1 {
        t1 = new_name
      } else if pick == 2 {
        t2 = new_name
      } else {
        log_name = new_name
      }
    }
  }
  var mutations: List[Str] = []
  mutations += [f"INSERT INTO {t0}({c0}, {c1}, {c2}) VALUES('new', 3, 4.5)"]
  mutations += [f"UPDATE {t0} SET {c0} = 'upd' WHERE id = 1"]
  mutations += [f"UPDATE {t0} SET {c2} = 8.5 WHERE id = 2"]
  mutations += [f"INSERT INTO {t1}(k, {vcol}, {wcol}) VALUES('kn', 2, 'wn')"]
  mutations += [f"INSERT INTO {t2}({xcol}, {ycol}) VALUES('xn', 5)"]
  var queries: List[Str] = []
  var q0 = f"SELECT id, {c0}, {c1}, {c2}"
  for item in t0_added {
    q0 = q0 + ", " + item
  }
  q0 = q0 + f" FROM {t0} ORDER BY id"
  queries += [q0]
  var q1 = f"SELECT k, {vcol}, {wcol}"
  for item in t1_added {
    q1 = q1 + ", " + item
  }
  q1 = q1 + f" FROM {t1} ORDER BY k"
  queries += [q1]
  var q2 = f"SELECT id, {xcol}, {ycol}"
  for item in t2_added {
    q2 = q2 + ", " + item
  }
  q2 = q2 + f" FROM {t2} ORDER BY id"
  queries += [q2]
  queries += ["SELECT * FROM v0 ORDER BY 1, 2, 3, 4"]
  if v1_alive {
    queries += ["SELECT * FROM v1 ORDER BY 1, 2"]
  }
  queries += [f"SELECT ref, note FROM u ORDER BY rowid"]
  queries += [f"SELECT msg FROM {log_name} ORDER BY rowid"]
  if gone_alive {
    queries += [f"SELECT id, typeof(payload), length(payload) FROM {gone_name} ORDER BY id"]
  }
  Gen(changes: changes, mutations: mutations, queries: queries)
}
