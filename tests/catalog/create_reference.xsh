##! Reference tests for CREATE TABLE, INDEX, VIEW and TRIGGER against SQLite 3.54.1: materialized snapshots pass integrity_check, match sqlite_schema rows except rootpage, keep schema cookies and encoding, reject unsupported forms by name before changes, fill indexes from existing rows through SQLite-built base databases, and work for inserts and queries.

use src.catalog.catalog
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
type OptText = {present: Bool, text: Str}
type SchemaRow = {rowid: Int, kind: Str, name: Str, tbl_name: Str, sql_present: Bool, sql: Str}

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

pure empty_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

proc parse_statement(sql: Str) -> Result[ast.Parsed] {
  let maybe = parser.parse_next(sql, lim())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "test statement is empty"))
  }
  Ok(maybe ?? empty_parsed())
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
    rows += [SchemaRow(rowid: int_cell(row[0]), kind: text_cell(row[1]), name: text_cell(row[2]), tbl_name: text_cell(row[3]), sql_present: sql_opt.present, sql: sql_opt.text)]
  }
  Ok(rows)
}

pure schema_row_equal(expected: SchemaRow, actual: SchemaRow) -> Bool {
  if expected.rowid != actual.rowid { return false }
  if expected.kind != actual.kind { return false }
  if expected.name != actual.name { return false }
  if expected.tbl_name != actual.tbl_name { return false }
  if expected.sql_present != actual.sql_present { return false }
  expected.sql == actual.sql
}

pure shown_schema_row(row: SchemaRow) -> Str {
  let sql_text = if row.sql_present { row.sql } else { "NULL" }
  f"{row.rowid}|{row.kind}|{row.name}|{row.tbl_name}|" + sql_text
}

proc compare_schema_rows(stats: Stats, label: Str, expected: List[SchemaRow], actual: List[SchemaRow]) -> Stats {
  var next = check_int(stats, label + " schema row count", expected.len(), actual.len())
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(n) {
    let e = expected[i]
    let a = actual[i]
    let ok = schema_row_equal(e, a)
    next = note_bool(next, label + f" schema row {i}", ok, shown_schema_row(e), shown_schema_row(a))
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
  let shown = f"{answer.rows.len()} rows first " + first
  Ok(note_bool(stats, label + " integrity_check", ok, "ok (1 row)", shown))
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

proc run_basic(dir: Path, page_size: Int, stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let native_path = dir / f"basic_native_{page_size}.db"
  let oracle_path = dir / f"basic_oracle_{page_size}.db"
  let oracle_db = sqlite.open(oracle_path)?
  let _ = oracle_db.execute("PRAGMA page_size=" + f"{page_size}")?
  let _ = oracle_db.execute("VACUUM")?
  var snapshot = space.new_database(page_size)?
  var last_cookie = 0
  let statements = [
    "CREATE TABLE plain(id INTEGER PRIMARY KEY, name TEXT, score REAL, note BLOB)",
    "CREATE TABLE auto(id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT UNIQUE)",
    "CREATE TABLE composite(a INT, b TEXT, UNIQUE(a,b))",
    "CREATE TABLE uq(name TEXT UNIQUE COLLATE NOCASE, v INT UNIQUE)",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, extra TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE wr_solo(k TEXT PRIMARY KEY, v INT) WITHOUT ROWID",
    "CREATE TABLE wr_int(k INTEGER PRIMARY KEY, v TEXT) WITHOUT ROWID",
    "CREATE TABLE wr_int_uniq(k INTEGER PRIMARY KEY, u TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE wr_int_desc(k INTEGER PRIMARY KEY DESC, u TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE uqpk(a INT UNIQUE PRIMARY KEY, b TEXT UNIQUE)",
    "CREATE TABLE strt(i INT, n INTEGER, r REAL, t TEXT, b BLOB, a ANY) STRICT",
    "CREATE TABLE sw(id INT PRIMARY KEY, t TEXT) STRICT, WITHOUT ROWID",
    "CREATE TABLE \"space name\"(\"col one\" INT UNIQUE, z TEXT)",
    "CREATE TABLE quoted(\"q\"\"x\" INT, [b] TEXT, `c` INT)",
    "CREATE TABLE coll(c TEXT PRIMARY KEY COLLATE NOCASE, r TEXT COLLATE RTRIM)",
    "CREATE TABLE fk(id INTEGER PRIMARY KEY, parent INT REFERENCES plain(id) ON DELETE CASCADE, CHECK(parent IS NULL OR parent >= 0))",
    "CREATE TABLE slot(a INTEGER PRIMARY KEY, b UNIQUE)",
    "CREATE TABLE dupunique(a INT, b INT, UNIQUE(a), UNIQUE(a))",
    "CREATE TABLE rowid_desc(a INTEGER PRIMARY KEY DESC, b TEXT UNIQUE)",
    "CREATE TABLE intpk(a INTEGER, b TEXT, PRIMARY KEY(a DESC))",
    "CREATE TABLE \"pk mix\"(a INTEGER UNIQUE PRIMARY KEY, b TEXT)",
    "CREATE TABLE auto2(x INTEGER PRIMARY KEY AUTOINCREMENT)",
    "CREATE TABLE IF NOT EXISTS plain(x, x)",
    "CREATE TABLE IF NOT EXISTS main.plain(a)",
    "CREATE TABLE \"quote\"\"d\"(a)",
    "create   table   spaced_t ( a  INT )  ",
    "CREATE TABLE IF NOT EXISTS main.qual_t(a UNIQUE)",
    "CREATE TABLE trailing_t(a) /* trailing comment */ ",
    "CREATE TABLE comment_t(a /* inner */)",
    "CREATE TABLE log(msg TEXT)",
    "CREATE VIEW v_plain AS SELECT id, upper(name) AS up FROM plain WHERE score > 0",
    "CREATE VIEW \"v quoted\" (x, y) AS SELECT a, a FROM composite",
    "CREATE VIEW IF NOT EXISTS main.v_plain AS SELECT 1",
    "CREATE VIEW IF NOT EXISTS plain AS SELECT 1",
    "CREATE VIEW main.v_main AS SELECT 4 AS four",
    "create view lower_v as select id from plain where id > 0",
    "CREATE TRIGGER tr_ai AFTER INSERT ON plain BEGIN INSERT INTO log VALUES ('ins ' || new.name); END",
    "CREATE TRIGGER IF NOT EXISTS main.tr_ai AFTER INSERT ON plain BEGIN SELECT 2; END",
    "CREATE TRIGGER tr_bu BEFORE UPDATE OF name ON plain WHEN new.name IS NOT NULL BEGIN SELECT 1; END",
    "CREATE TRIGGER tr_bd BEFORE DELETE ON plain BEGIN SELECT 1; END",
    "CREATE TRIGGER tr_instead INSTEAD OF INSERT ON v_plain BEGIN SELECT 1; END",
    "CREATE TRIGGER main.tr_main AFTER UPDATE ON main.plain BEGIN SELECT 1; END",
    "create trigger lower_tr after insert on plain begin select 1; end",
    "CREATE INDEX idx_plain_score ON plain(score DESC, name COLLATE NOCASE)",
    "CREATE UNIQUE INDEX idx_uq_v ON uq(v)",
    "CREATE INDEX IF NOT EXISTS idx_plain_score ON plain(id)",
    "create unique index lower_i ON plain(name)",
    "CREATE INDEX main.qual_i ON spaced_t(a)",
    "CREATE UNIQUE INDEX IF NOT EXISTS main.qual_i ON spaced_t(a)",
    "CREATE INDEX \"ix space\" ON plain(note /* c */)",
  ]
  for sql_text in statements {
    let _ = oracle_db.execute(sql_text)?
    let parsed = parse_statement(sql_text)?
    let made = create.create(snapshot, parsed, lim())?
    snapshot = made.snapshot
    last_cookie = made.schema.cookie
  }
  materialize(snapshot, native_path)?
  let native_db = sqlite.open(native_path)?
  s = check_integrity(s, "basic", native_db)?
  let oracle_rows = schema_rows(oracle_db)?
  let native_rows = schema_rows(native_db)?
  s = compare_schema_rows(s, "basic", oracle_rows, native_rows)
  s = compare_header(s, "basic", native_db, oracle_db)?
  let oracle_version = oracle_db.query("PRAGMA schema_version")?
  s = check_int(s, "basic returned schema cookie", int_cell(oracle_version.rows[0][0]), last_cookie)
  let inserts = [
    "INSERT INTO log VALUES ('seed')",
    "INSERT INTO plain VALUES (1,'alice',1.5,NULL)",
    "INSERT INTO plain VALUES (2,'bob',-2.0,X'0102')",
    "INSERT INTO plain VALUES (3,'carol',3.0,X'')",
    "INSERT INTO auto(label) VALUES ('one'),('two')",
    "INSERT INTO composite VALUES (1,'x'),(1,'y')",
    "INSERT INTO uq VALUES ('Alpha',10),('beta',NULL),('gamma',NULL)",
    "INSERT INTO wr VALUES ('k1',5,'u1'),('k2',NULL,'u2')",
    "INSERT INTO wr_solo VALUES ('a',1)",
    "INSERT INTO wr_int VALUES (1,'x'),(2,'y')",
    "INSERT INTO wr_int_uniq VALUES (1,'a'),(2,'b')",
    "INSERT INTO wr_int_desc VALUES (5,'m'),(4,'n')",
    "INSERT INTO uqpk VALUES (1,'a'),(2,'b')",
    "INSERT INTO strt VALUES (1,2,3.0,'t',X'00','any')",
    "INSERT INTO sw VALUES (1,'a'),(2,'b')",
    "INSERT INTO \"space name\" VALUES (7,'z'),(8,'y')",
    "INSERT INTO quoted VALUES (1,'b','c')",
    "INSERT INTO coll VALUES ('a','r '),('b','x')",
    "INSERT INTO fk VALUES (1,NULL),(2,1)",
    "INSERT INTO slot VALUES (10,'ten')",
    "INSERT INTO dupunique VALUES (1,1)",
    "INSERT INTO rowid_desc VALUES (5,'a'),(4,'b')",
    "INSERT INTO intpk VALUES (1,'x'),(2,'y')",
    "INSERT INTO \"pk mix\" VALUES (1,'x'),(2,'y')",
    "INSERT INTO auto2 VALUES (100)",
    "INSERT INTO spaced_t VALUES (4)",
    "INSERT INTO qual_t VALUES (5)",
    "INSERT INTO trailing_t VALUES (6)",
    "INSERT INTO comment_t VALUES (7)",
    "INSERT INTO \"quote\"\"d\" VALUES (8)",
    "UPDATE plain SET name = 'alice2' WHERE id = 1",
    "DELETE FROM plain WHERE id = 2",
  ]
  for sql_text in inserts {
    let _ = oracle_db.execute(sql_text)?
    let _ = native_db.execute(sql_text)?
  }
  let queries = [
    "SELECT id, name, typeof(score), typeof(note), score FROM plain ORDER BY id",
    "SELECT id, label FROM auto ORDER BY id",
    "SELECT x FROM auto2 ORDER BY x",
    "SELECT name, seq FROM sqlite_sequence ORDER BY name",
    "SELECT a, b FROM composite ORDER BY a, b",
    "SELECT name, v, typeof(v) FROM uq ORDER BY name",
    "SELECT k, v, extra FROM wr ORDER BY k",
    "SELECT * FROM wr_solo",
    "SELECT * FROM wr_int ORDER BY k",
    "SELECT * FROM wr_int_uniq ORDER BY k",
    "SELECT * FROM wr_int_desc ORDER BY k",
    "SELECT * FROM uqpk ORDER BY a",
    "SELECT * FROM strt",
    "SELECT * FROM sw ORDER BY id",
    "SELECT z, \"col one\" FROM \"space name\" ORDER BY z",
    "SELECT * FROM quoted ORDER BY 1",
    "SELECT c, r FROM coll ORDER BY c",
    "SELECT id, parent FROM fk ORDER BY id",
    "SELECT * FROM slot ORDER BY a",
    "SELECT * FROM dupunique",
    "SELECT * FROM rowid_desc ORDER BY a",
    "SELECT * FROM intpk ORDER BY a",
    "SELECT * FROM \"pk mix\" ORDER BY a",
    "SELECT * FROM v_plain ORDER BY id",
    "SELECT * FROM v_main",
    "SELECT * FROM lower_v ORDER BY id",
    "SELECT * FROM \"v quoted\" ORDER BY 1",
    "SELECT msg FROM log ORDER BY rowid",
    "SELECT id FROM plain WHERE score = 1.5 ORDER BY id",
    "SELECT id FROM plain WHERE name = 'alice2' COLLATE NOCASE ORDER BY id",
    "SELECT * FROM spaced_t",
    "SELECT * FROM qual_t",
    "SELECT * FROM trailing_t",
    "SELECT * FROM comment_t",
    "SELECT * FROM \"quote\"\"d\"",
  ]
  for sql_text in queries {
    s = compare_query(s, "basic query", native_db, oracle_db, sql_text)?
  }
  native_db.close()
  oracle_db.close()
  Ok(s)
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

proc run_index_fill(dir: Path, page_size: Int, stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let base_path = dir / f"index_base_{page_size}.db"
  let native_path = dir / f"index_native_{page_size}.db"
  let oracle_path = dir / f"index_oracle_{page_size}.db"
  let db = sqlite.open(base_path)?
  let _ = db.execute("PRAGMA page_size=" + f"{page_size}")?
  let _ = db.execute("VACUUM")?
  let base_steps = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c TEXT, r REAL)",
    "INSERT INTO t VALUES (1, 5, 'alpha', 'x', 1.5), (2, 5, 'Beta', 'y', 4.0), (3, NULL, 'gamma', 'x', 0.5), (4, -1, 'ALPHA', 'z', 1e20), (5, 5, 'delta', NULL, NULL), (6, NULL, NULL, 'w', 2.0)",
    "CREATE TABLE u(a INT, b INT)",
    "INSERT INTO u VALUES (1,10),(2,20),(NULL,30),(NULL,40)",
    "CREATE TABLE dup(a INT)",
    "INSERT INTO dup VALUES (1),(1)",
    "CREATE TABLE w(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
    "INSERT INTO w VALUES ('b',2,'u2'),('a',1,'u1'),('c',NULL,NULL),('d',1,'u3')",
    "CREATE TABLE intpk(a INTEGER PRIMARY KEY, b TEXT)",
    "INSERT INTO intpk VALUES (10,'x'),(20,'y')",
    "CREATE TABLE real_t(r REAL)",
    "INSERT INTO real_t VALUES (4), (4.5), (1e20), (4.0)",
  ]
  for sql_text in base_steps {
    let _ = db.execute(sql_text)?
  }
  db.close()
  oracle_path.write(base_path.read_bytes()?)?
  let base_snap = source.open_quiescent(base_path)?
  let base_cookie = space.read_header(base_snap)?.schema_cookie
  let oracle_db = sqlite.open(oracle_path)?
  var snapshot = base_snap
  let index_statements = [
    "CREATE INDEX ix_t_a ON t(a)",
    "CREATE INDEX ix_t_b_nocase_desc ON t(b COLLATE NOCASE DESC, a)",
    "CREATE INDEX ix_t_r ON t(r)",
    "CREATE UNIQUE INDEX ix_u_a ON u(a)",
    "CREATE INDEX ix_w_v ON w(v)",
    "CREATE INDEX ix_w_v_u ON w(v, u)",
    "CREATE INDEX ix_w_k ON w(k)",
    "CREATE INDEX ix_intpk_a ON intpk(a)",
    "CREATE UNIQUE INDEX ix_t_id_bc ON t(id, b)",
    "CREATE UNIQUE INDEX ix_w_u ON w(u)",
    "CREATE INDEX ix_real_t_r ON real_t(r)",
    "CREATE INDEX IF NOT EXISTS ix_t_a ON t(c)",
    "CREATE INDEX ix_t_part ON t(b) WHERE a > 0",
    "CREATE INDEX ix_t_expr ON t(lower(b))",
    "CREATE INDEX ix_t_expr_part ON t(a + 1) WHERE b IS NOT NULL",
    "CREATE UNIQUE INDEX ix_u_part ON u(b) WHERE a IS NOT NULL",
    "CREATE UNIQUE INDEX ix_w_expr ON w(v * 2) WHERE v IS NOT NULL",
  ]
  for sql_text in index_statements {
    let _ = oracle_db.execute(sql_text)?
    let parsed = parse_statement(sql_text)?
    let made = create.create(snapshot, parsed, lim())?
    snapshot = made.snapshot
  }
  let dup_parsed = parse_statement("CREATE UNIQUE INDEX ux_dup ON dup(a)")?
  match create.create(base_snap, dup_parsed, lim()) {
    Ok(_) => { s = note_bool(s, "duplicate unique index should fail", false, "error", "ok") },
    Err(error) => {
      let native_msg = match error {
        failure.DbError.Constraint {kind, message} => message,
        else => "not a constraint error",
      }
      match oracle_db.execute("CREATE UNIQUE INDEX ux_dup ON dup(a)") {
        Ok(_) => { s = note_bool(s, "oracle duplicate unique index should fail", false, "error", "ok") },
        Err(oracle_error) => {
          let oracle_msg = sqlite_message(oracle_error.message)
          s = check_text(s, "duplicate unique index message", oracle_msg, native_msg)
        },
      }
    },
  }
  let dup_w_parsed = parse_statement("CREATE UNIQUE INDEX ux_w_v ON w(v)")?
  match create.create(base_snap, dup_w_parsed, lim()) {
    Ok(_) => { s = note_bool(s, "duplicate without rowid unique index should fail", false, "error", "ok") },
    Err(error) => {
      let native_msg = match error {
        failure.DbError.Constraint {kind, message} => message,
        else => "not a constraint error",
      }
      match oracle_db.execute("CREATE UNIQUE INDEX ux_w_v ON w(v)") {
        Ok(_) => { s = note_bool(s, "oracle duplicate without rowid unique index should fail", false, "error", "ok") },
        Err(oracle_error) => {
          let oracle_msg = sqlite_message(oracle_error.message)
          s = check_text(s, "duplicate without rowid unique index message", oracle_msg, native_msg)
        },
      }
    },
  }
  let dup_expr_parsed = parse_statement("CREATE UNIQUE INDEX ux_dup_expr ON dup(a + 1)")?
  match create.create(base_snap, dup_expr_parsed, lim()) {
    Ok(_) => { s = note_bool(s, "duplicate expression unique index should fail", false, "error", "ok") },
    Err(error) => {
      let native_msg = match error {
        failure.DbError.Constraint {kind, message} => message,
        else => "not a constraint error",
      }
      match oracle_db.execute("CREATE UNIQUE INDEX ux_dup_expr ON dup(a + 1)") {
        Ok(_) => { s = note_bool(s, "oracle duplicate expression unique index should fail", false, "error", "ok") },
        Err(oracle_error) => {
          let oracle_msg = sqlite_message(oracle_error.message)
          s = check_text(s, "duplicate expression unique index message", oracle_msg, native_msg)
        },
      }
    },
  }
  let dup_part_parsed = parse_statement("CREATE UNIQUE INDEX ux_dup_part ON dup(a) WHERE a > 0")?
  match create.create(base_snap, dup_part_parsed, lim()) {
    Ok(_) => { s = note_bool(s, "duplicate partial unique index should fail", false, "error", "ok") },
    Err(error) => {
      let native_msg = match error {
        failure.DbError.Constraint {kind, message} => message,
        else => "not a constraint error",
      }
      match oracle_db.execute("CREATE UNIQUE INDEX ux_dup_part ON dup(a) WHERE a > 0") {
        Ok(_) => { s = note_bool(s, "oracle duplicate partial unique index should fail", false, "error", "ok") },
        Err(oracle_error) => {
          let oracle_msg = sqlite_message(oracle_error.message)
          s = check_text(s, "duplicate partial unique index message", oracle_msg, native_msg)
        },
      }
    },
  }
  let unchanged_cookie = space.read_header(base_snap)?.schema_cookie
  s = check_int(s, "base snapshot cookie unchanged after failed index", base_cookie, unchanged_cookie)
  materialize(snapshot, native_path)?
  let native_db = sqlite.open(native_path)?
  s = check_integrity(s, "index fill", native_db)?
  let oracle_rows = schema_rows(oracle_db)?
  let native_rows = schema_rows(native_db)?
  s = compare_schema_rows(s, "index fill", oracle_rows, native_rows)
  s = compare_header(s, "index fill", native_db, oracle_db)?
  let inserts = [
    "INSERT INTO t VALUES (7, 5, 'epsilon', 'q', 3.0)",
    "INSERT INTO u VALUES (3,50),(NULL,60)",
    "INSERT INTO w VALUES ('e',1,'u4')",
    "INSERT INTO intpk VALUES (30,'z')",
    "INSERT INTO real_t VALUES (4)",
  ]
  for sql_text in inserts {
    let _ = oracle_db.execute(sql_text)?
    let _ = native_db.execute(sql_text)?
  }
  let queries = [
    "SELECT id FROM t WHERE a = 5 ORDER BY id",
    "SELECT id FROM t WHERE b = 'alpha' COLLATE NOCASE ORDER BY b DESC, a",
    "SELECT id FROM t WHERE r = 4 ORDER BY id",
    "SELECT id FROM t WHERE id = 5 AND b = 'delta' ORDER BY id",
    "SELECT a, b FROM u WHERE a IS NULL ORDER BY b",
    "SELECT a, b FROM u ORDER BY a, b",
    "SELECT k FROM w WHERE v IS NULL ORDER BY k",
    "SELECT k FROM w WHERE v = 1 ORDER BY v, u",
    "SELECT k FROM w WHERE u = 'u2'",
    "SELECT k FROM w WHERE k = 'b'",
    "SELECT k, v, u FROM w ORDER BY v, u, k",
    "SELECT a, b FROM intpk WHERE a = 20",
    "SELECT a, b FROM intpk ORDER BY a",
    "SELECT r, typeof(r) FROM real_t ORDER BY r, rowid",
    "SELECT id, b FROM t WHERE b = 'ALPHA' COLLATE NOCASE ORDER BY id",
  ]
  for sql_text in queries {
    s = compare_query(s, "index fill query", native_db, oracle_db, sql_text)?
  }
  native_db.close()
  oracle_db.close()
  Ok(s)
}

type FeatureCase = {sql: Str, feature: Str}

proc run_negative(dir: Path, stats: Stats) -> Result[Stats] {
  var s = count_scenario(stats)
  let native_path = dir / "negative_native.db"
  let oracle_path = dir / "negative_oracle.db"
  let oracle_db = sqlite.open(oracle_path)?
  let _ = oracle_db.execute("VACUUM")?
  var snapshot = space.new_database(4096)?
  let base_ddl = [
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT UNIQUE)",
    "CREATE VIEW v AS SELECT a FROM t",
    "CREATE TABLE dup(a INT)",
    "CREATE INDEX idx_base ON t(a)",
  ]
  for sql_text in base_ddl {
    let _ = oracle_db.execute(sql_text)?
    let parsed = parse_statement(sql_text)?
    let made = create.create(snapshot, parsed, lim())?
    snapshot = made.snapshot
  }
  let before_header = space.read_header(snapshot)?
  let before_catalog = catalog.load_catalog(snapshot, lim())?
  let unsupported = [
    FeatureCase(sql: "CREATE TEMP TABLE tt(a)", feature: "temporary table"),
    FeatureCase(sql: "CREATE TEMPORARY VIEW tv AS SELECT 1", feature: "temporary view"),
    FeatureCase(sql: "CREATE TEMP TRIGGER ttr AFTER INSERT ON t BEGIN SELECT 1; END", feature: "temporary trigger"),
    FeatureCase(sql: "CREATE INDEX temp.idx_tmp ON t(a)", feature: "temporary index"),
    FeatureCase(sql: "CREATE TABLE ct AS SELECT 1", feature: "create table as select"),
    FeatureCase(sql: "CREATE VIRTUAL TABLE vt USING rtree(id, minx, maxx, miny, maxy)", feature: "virtual table"),
    FeatureCase(sql: "CREATE TABLE gen(a INT, b INT GENERATED ALWAYS AS (a + 1) VIRTUAL)", feature: "generated column"),
    FeatureCase(sql: "CREATE TABLE ccol(a TEXT COLLATE CUSTOM)", feature: "custom collation"),
  ]
  for item in unsupported {
    let parsed = parse_statement(item.sql)?
    match create.create(snapshot, parsed, lim()) {
      Ok(_) => { s = note_bool(s, "unsupported should fail " + item.sql, false, "Unsupported " + item.feature, "ok") },
      Err(error) => {
        let actual = match error {
          failure.DbError.Unsupported {feature, ..} => feature,
          failure.DbError.Sql {message} => "Sql " + message,
          else => "other error",
        }
        s = check_text(s, "unsupported feature " + item.sql, item.feature, actual)
      },
    }
  }
  let invalid = [
    "CREATE TABLE t(a)",
    "CREATE VIEW t AS SELECT 1",
    "CREATE INDEX t ON t(a)",
    "CREATE TABLE sqlite_bad(a)",
    "CREATE INDEX sqlite_bad2 ON t(a)",
    "CREATE INDEX IF NOT EXISTS t ON t(a)",
    "CREATE TABLE IF NOT EXISTS idx_base(x)",
    "CREATE TABLE dupcol(a, a)",
    "CREATE TABLE bad_ai(a INT PRIMARY KEY AUTOINCREMENT)",
    "CREATE TABLE bad_ai2(a INTEGER PRIMARY KEY DESC AUTOINCREMENT)",
    "CREATE TABLE nopk(a INT) WITHOUT ROWID",
    "CREATE TABLE wr_ai(a INTEGER PRIMARY KEY AUTOINCREMENT) WITHOUT ROWID",
    "CREATE TABLE strict_bad(a VARCHAR(10)) STRICT",
    "CREATE TABLE strict_missing(a INT, b) STRICT",
    "CREATE TABLE badpk(a INT, PRIMARY KEY(b))",
    "CREATE TABLE badunique(a INT, UNIQUE(nope))",
    "CREATE TABLE multi(a INTEGER PRIMARY KEY, b INT PRIMARY KEY)",
    "CREATE TABLE badcheck(a INT, CHECK(nope))",
    "CREATE TABLE badcheck2(a INT, CHECK((SELECT 1)))",
    "CREATE TABLE badcheck3(a INT, CHECK(a > (SELECT 1)))",
    "CREATE TABLE badcheck4(a INT, CHECK(?))",
    "CREATE INDEX idx_nope ON t(nope)",
    "CREATE INDEX idx_missing ON missing(a)",
    "CREATE INDEX idx_view ON v(a)",
    "CREATE TRIGGER tr_missing AFTER INSERT ON missing BEGIN SELECT 1; END",
    "CREATE TRIGGER tr_view BEFORE INSERT ON v BEGIN SELECT 1; END",
    "CREATE TRIGGER tr_table INSTEAD OF INSERT ON t BEGIN SELECT 1; END",
    "CREATE VIEW vp AS SELECT ?",
    "CREATE INDEX idx_part_sub ON t(a) WHERE a IN (SELECT a FROM t)",
    "CREATE INDEX idx_expr_sub ON t((SELECT 1))",
    "CREATE INDEX idx_part_param ON t(a) WHERE a = ?",
    "CREATE INDEX idx_expr_param ON t(a + ?)",
    "CREATE INDEX idx_part_nd ON t(a) WHERE random() > 0",
    "CREATE INDEX idx_expr_nd ON t(date('now'))",
    "CREATE INDEX idx_part_agg ON t(a) WHERE count(*) > 0",
    "CREATE INDEX idx_expr_agg ON t(count(*))",
    "CREATE INDEX idx_expr_fn ON t(nosuchfn(a))",
  ]
  for sql_text in invalid {
    let parsed = parse_statement(sql_text)?
    match create.create(snapshot, parsed, lim()) {
      Ok(_) => { s = note_bool(s, "invalid should fail " + sql_text, false, "Sql error", "ok") },
      Err(error) => {
        let native_msg = match error {
          failure.DbError.Sql {message} => message,
          failure.DbError.Unsupported {message, ..} => "UNSUPPORTED " + message,
          else => "other error",
        }
        match oracle_db.execute(sql_text) {
          Ok(_) => { s = note_bool(s, "oracle accepted " + sql_text, false, "Sql error", "ok") },
          Err(oracle_error) => {
            let oracle_msg = sqlite_message(oracle_error.message)
            s = check_text(s, "error message " + sql_text, oracle_msg, native_msg)
          },
        }
      },
    }
  }
  let after_header = space.read_header(snapshot)?
  let after_catalog = catalog.load_catalog(snapshot, lim())?
  s = check_int(s, "failed creates keep cookie", before_header.schema_cookie, after_header.schema_cookie)
  s = check_int(s, "failed creates keep page count", before_header.page_count, after_header.page_count)
  s = check_int(s, "failed creates keep table count", before_catalog.schema.tables.len(), after_catalog.schema.tables.len())
  s = check_int(s, "failed creates keep view count", before_catalog.schema.views.len(), after_catalog.schema.views.len())
  materialize(snapshot, native_path)?
  let native_db = sqlite.open(native_path)?
  let oracle_rows = schema_rows(oracle_db)?
  let native_rows = schema_rows(native_db)?
  s = compare_schema_rows(s, "negative base", oracle_rows, native_rows)
  s = check_integrity(s, "negative base", native_db)?
  native_db.close()
  oracle_db.close()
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
    stats = run_basic(dir, page_size, stats)?
  }
  for page_size in [512, 4096, 65536] {
    stats = run_index_fill(dir, page_size, stats)?
  }
  stats = run_negative(dir, stats)?
  let negative = check_negative_control()
  assert negative, "deliberately wrong schema expectation must be detected"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={negative} disagreements={stats.disagreements}"
  print "reference ok"
}

proc check_negative_control() -> Bool {
  let expected = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql_present: true, sql: "CREATE TABLE t(a)")
  let actual = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql_present: true, sql: "CREATE TABLE t(a)")
  let altered = SchemaRow(rowid: 1, kind: "table", name: "t", tbl_name: "t", sql_present: true, sql: "CREATE TABLE t(a INTEGER)")
  assert schema_row_equal(expected, actual), "comparator accepts equal schema rows"
  !schema_row_equal(altered, actual)
}
