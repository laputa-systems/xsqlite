##! Reference tests for INSERT against SQLite 3.54.1: fixed constraint, affinity, default, RETURNING, AUTOINCREMENT, STRICT and WITHOUT ROWID cases, refusals by name, snapshot preservation on failure, seeded random schemas and rows written out and checked with SQLite integrity_check and SELECT, and a negative control.

use src.catalog.catalog
use src.catalog.create
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.dml.insert as ins
use src.sql.parser
use src.storage.space
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, refusals: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}
type RefusalReturn = {stats: Stats, connection: conn.Connection}
type TableSpec = {name: Str, without_rowid: Bool}
type ParsedOutcome = {parsed: ast.Parsed, insert: ast.Insert}
type SourceDraw = {value: Int, state: Int}
type RefusalCase = {sql: Str, feature: Str, part: Str}
type RandomTable = {name: Str, columns: List[Str], without_rowid: Bool}
type GenText = {text: Str, state: Int}

const RANDOM_LITERALS: List[Str] = [
  "NULL", "0", "1", "-1", "2", "3", "5", "-5", "1.5", "-0.0", "9223372036854775807",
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
    if stats.reported < 24 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

pure text_matches(left: Str, right: Str) -> Bool {
  left == right
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, text_matches(expected, actual), expected, actual)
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

proc parse_insert(sql_text: Str) -> Result[ParsedOutcome] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "empty statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match parsed.statement {
    ast.InsertRows(insert) => Ok(ParsedOutcome(parsed: parsed, insert: insert)),
    else => Err(failure.DbError.Misuse(message: "not an INSERT")),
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

proc native_step(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value]) -> Result[NativeStep] {
  match ins.run_insert(connection, insert, parameters) {
    Err(error) => {
      let code = failure.result_code(error).extended
      let result = StepResult(ok: false, code: code, message: native_message(error), fields: [], columns: [], rows: [])
      Ok(NativeStep(result: result, connection: connection))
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
  let parsed = parse_insert(sql_text)?
  let has_returning = parsed.insert.returning.len() > 0
  let oracle = oracle_step(odb, sql_text, has_returning, parameters)?
  let native = native_step(connection, parsed.insert, parameters)?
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
  let parsed = parse_insert(sql_text)?
  match ins.run_insert(connection, parsed.insert, []) {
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

proc table_queries(specs: List[TableSpec], include_sequence: Bool) -> List[Str] {
  var out: List[Str] = []
  for spec in specs {
    let quoted = quote_ident(spec.name)
    if spec.without_rowid {
      out += ["SELECT * FROM " + quoted]
    } else {
      out += ["SELECT rowid, * FROM " + quoted + " ORDER BY rowid"]
    }
  }
  if include_sequence {
    out += ["SELECT rowid, name, seq FROM sqlite_sequence ORDER BY rowid"]
  }
  out
}

proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, foreign_keys: Bool) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: foreign_keys, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "")
}


proc native_schema(ddl: List[Str], page_size: Int) -> Result[conn.Connection] {
  var snapshot = space.new_database(page_size)?
  for sql_text in ddl {
    let maybe = parser.parse_next(sql_text, limits())?
    if maybe == null {
      return Err(failure.DbError.Misuse(message: "empty DDL"))
    }
    let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
    let made = create.create(snapshot, parsed, limits())?
    snapshot = made.snapshot
  }
  let loaded = catalog.load(snapshot, limits())?
  Ok(new_connection(snapshot, loaded, false))
}

proc open_odb(path: Path) -> Result[Any] {
  Ok(sqlite.open(path)?)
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

proc setup_ddl(odb, dir: Path, label: Str, page_size: Int, ddl: List[Str]) -> Result[conn.Connection] {
  for sql_text in ddl {
    let _ = odb.execute(sql_text)?
  }
  native_schema(ddl, page_size)?
}

proc scenario_basic(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE plain(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT 0, r REAL DEFAULT 1.5, s TEXT DEFAULT 'd', b BLOB)",
    "CREATE TABLE ipk(id INTEGER PRIMARY KEY, x TEXT)",
    "CREATE TABLE comp(a INT, b TEXT, c INT, PRIMARY KEY(a, b))",
    "CREATE TABLE ck(id INTEGER PRIMARY KEY, age INT CHECK(age >= 0), score INT CONSTRAINT cap CHECK(score <= 10), code TEXT CHECK(code IN ('a', 'b')), lo INT, hi INT, CHECK(lo <= hi), CONSTRAINT named_ck CHECK(id < 100))",
    "CREATE TABLE nocase(a INT, t TEXT UNIQUE COLLATE NOCASE)",
    "CREATE TABLE dup(a INT, b INT, UNIQUE(a), UNIQUE(b), UNIQUE(a, b))",
    "CREATE TABLE ck_multi(a INT, b INT, CHECK(a > 0), CHECK(b > 0), CONSTRAINT sum_ck CHECK(a + b > 10))",
    "CREATE TABLE rec(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TABLE ix(id INTEGER PRIMARY KEY, a INT, b TEXT COLLATE NOCASE, c REAL)",
    "CREATE INDEX ix_a_b ON ix(a DESC, b COLLATE NOCASE DESC)",
    "CREATE UNIQUE INDEX ix_b_c ON ix(b, c)",
    "CREATE INDEX plain_u ON plain(u DESC)",
    "CREATE INDEX plain_id ON plain(id DESC)",
    "CREATE TABLE desc_pk(a INTEGER PRIMARY KEY DESC, b TEXT)",
    "CREATE VIEW pv AS SELECT id, n FROM plain",
  ]
  let odb_path = dir / "basic_oracle.db"
  let native_path = dir / "basic_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "basic", 4096, ddl)?
  let statements = [
    "INSERT INTO plain VALUES(1,'a',5,2.5,'s1',x'00ff')",
    "INSERT INTO plain(id) VALUES(2)",
    "INSERT INTO plain(id,n,s) VALUES(3,NULL,'')",
    "INSERT INTO plain(id,u,n) VALUES(4,'b',7)",
    "INSERT INTO plain(id,u,n) VALUES(5,'a',7)",
    "INSERT INTO plain VALUES(1,'z',0,0,'',NULL)",
    "INSERT INTO plain(id,u) VALUES(6,'c')",
    "INSERT INTO plain(rowid,id,u) VALUES(7,8,'d')",
    "INSERT INTO plain(id,rowid,u) VALUES(9,10,'e')",
    "INSERT INTO plain(rowid,u) VALUES(11,'f')",
    "INSERT INTO plain(rowid,u) VALUES(0,'zero')",
    "INSERT INTO plain(rowid,u) VALUES(-5,'neg')",
    "INSERT INTO plain(u,n) VALUES('auto1',1)",
    "INSERT INTO plain(id,id,u) VALUES(13,14,'dupcol')",
    "INSERT INTO plain(u,u,n) VALUES('g','h',1)",
    "INSERT INTO plain(u,u) VALUES('i','j')",
    "INSERT INTO plain(id,n) VALUES(16,'5')",
    "INSERT INTO plain(id,n) VALUES(17,5.0)",
    "INSERT INTO plain(id,n) VALUES(18,5.5)",
    "INSERT INTO plain(id,r) VALUES(19,'4')",
    "INSERT INTO plain(id,r) VALUES(20,'abc')",
    "INSERT INTO plain(id,s) VALUES(21,123)",
    "INSERT INTO plain(id,s) VALUES(22,x'61')",
    "INSERT INTO plain(id,b) VALUES(23,'text')",
    "INSERT INTO plain(id,b) VALUES(24,x'0102')",
    "INSERT INTO plain(id,r) VALUES(25,1e20)",
    "INSERT INTO plain(id,r,n) VALUES(26,-0.0,-0)",
    "INSERT INTO plain VALUES(NULL,'auto2',1,1.5,'x',NULL)",
    "INSERT INTO plain(id,u,n) VALUES(NULL,'auto3',1)",
    "INSERT INTO plain(id,u) VALUES(28,'a')",
    "INSERT INTO plain(id,n) VALUES(29,NULL)",
    "INSERT INTO plain(id) VALUES(30),(31)",
    "INSERT INTO plain(id,n) VALUES(32,1),(33,NULL)",
    "INSERT INTO plain(id,n) VALUES(34,1) RETURNING id, n, rowid, u, r, s, b",
    "INSERT INTO plain(id,u,n) VALUES(35,'ret',2) RETURNING *",
    "INSERT INTO plain(id) VALUES(36) RETURNING id, n, r, s, last_insert_rowid(), changes(), total_changes()",
    "INSERT INTO plain(id,n) VALUES(37,1),(38,2) RETURNING id, last_insert_rowid(), changes()",
    "INSERT INTO plain(id,n) VALUES(39,3) RETURNING nope",
    "INSERT INTO plain(id,n) VALUES(39,3) RETURNING plain.*",
    "INSERT INTO plain(id,n) VALUES(39,3) RETURNING -1, (id), id AS alias, 'lit', \"quoted\"",
    "INSERT INTO plain(zzz) VALUES(1)",
    "INSERT INTO plain(id,zzz) VALUES(1,2,3)",
    "INSERT INTO plain VALUES(50,'x')",
    "INSERT INTO plain(id,n) VALUES(40)",
    "INSERT INTO plain(id,n) VALUES(41,1,2)",
    "INSERT INTO plain(id,n) VALUES(42,1),(43)",
    "INSERT INTO plain(id,n) SELECT 44, 1",
    "INSERT INTO plain(id,n) SELECT 45, 2 WHERE 0",
    "INSERT INTO plain(id,n) SELECT 46, 3 RETURNING id, n",
    "INSERT INTO plain(id,n) SELECT 47, 4 WHERE 0 RETURNING id",
    "INSERT INTO plain(id,n) SELECT 50 RETURNING id",
    "INSERT INTO plain(id,n) SELECT 50, 5, 6",
    "INSERT INTO plain DEFAULT VALUES",
    "INSERT INTO plain(id) DEFAULT VALUES",
    "INSERT INTO missing VALUES(1)",
    "INSERT INTO main.missing VALUES(1)",
    "INSERT INTO temp.plain VALUES(1)",
    "INSERT INTO plain(id,n) VALUES(61,1) RETURNING rowid, _rowid_, oid",
    "INSERT INTO plain AS p (id,u) VALUES(62,'aliasret') RETURNING id, p.id",
    "INSERT INTO plain AS p (id,u) VALUES(63,'aliasok') RETURNING plain.id",
    "INSERT INTO rec VALUES(1,10),(2,20)",
    "INSERT INTO rec SELECT id + 10, x + 1 FROM rec",
    "INSERT INTO plain(id,n) SELECT id + 100, x FROM rec WHERE id = 1",
    "INSERT INTO comp(a,b,c) VALUES(1,'a',1),(1,'a',2)",
    "INSERT INTO comp(a,b,c) VALUES(NULL,NULL,1),(NULL,NULL,2)",
    "INSERT INTO comp(a,b,c) VALUES(2,'b',1)",
    "INSERT INTO ipk(id,x) VALUES('5','text5')",
    "INSERT INTO ipk(id,x) VALUES('6.0','real6')",
    "INSERT INTO ipk(id,x) VALUES(7.0,'seven')",
    "INSERT INTO ipk(id,x) VALUES(7.5,'bad')",
    "INSERT INTO ipk(id,x) VALUES('abc','bad')",
    "INSERT INTO ipk(id,x) VALUES(x'37','bad')",
    "INSERT INTO ipk(id,x) VALUES(NULL,'auto8')",
    "INSERT INTO ipk(id,rowid,x) VALUES(1,2,'wins')",
    "INSERT INTO ipk(id,x) VALUES(9,'nine')",
    "INSERT INTO ipk(rowid,x) VALUES(9,'dup')",
    "INSERT INTO ipk(rowid,x) VALUES(NULL,'auto')",
    "INSERT INTO ck VALUES(1,0,10,'a',1,1)",
    "INSERT INTO ck VALUES(2,-1,50,'a',1,2)",
    "INSERT INTO ck VALUES(2,10,11,'a',1,2)",
    "INSERT INTO ck VALUES(2,10,5,'c',1,2)",
    "INSERT INTO ck VALUES(2,10,5,'a',5,2)",
    "INSERT INTO ck VALUES(102,10,5,'a',1,2)",
    "INSERT INTO ck VALUES(3,10,5,'a',NULL,2)",
    "INSERT INTO ck VALUES(4,10,5,'a',1,NULL)",
    "INSERT INTO ck VALUES(1,10,5,'a',1,2)",
    "INSERT INTO ck_multi VALUES(-1,-1)",
    "INSERT INTO ck_multi VALUES(1,-1)",
    "INSERT INTO ck_multi VALUES(1,1)",
    "INSERT INTO ck_multi VALUES(10,10)",
    "INSERT INTO nocase VALUES(1,'A')",
    "INSERT INTO nocase VALUES(2,'a')",
    "INSERT INTO nocase VALUES(3,NULL)",
    "INSERT INTO nocase VALUES(4,NULL)",
    "INSERT INTO dup VALUES(1,1,1)",
    "INSERT INTO dup VALUES(1,1,1)",
    "INSERT INTO dup VALUES(1,2,2)",
    "INSERT INTO dup VALUES(3,1,2)",
    "INSERT INTO dup VALUES(4,4,4)",
    "INSERT INTO ix VALUES(1,5,'Alpha',1.5)",
    "INSERT INTO ix VALUES(2,5,'alpha',2.5)",
    "INSERT INTO ix VALUES(3,5,'ALPHA',1.5)",
    "INSERT INTO ix(id,a,b,c) VALUES(4,NULL,NULL,NULL)",
    "INSERT INTO ix(id,a,b,c) VALUES(5,NULL,NULL,NULL)",
    "INSERT INTO ix VALUES(6,10,'Beta',-1.0)",
    "INSERT INTO ix VALUES(7,-5,'beta',NULL)",
    "INSERT INTO ix VALUES(1,0,'x',0)",
    "INSERT INTO ix(a,b,c) VALUES(8,'gamma',3) RETURNING id, a, b, c",
    "INSERT INTO ix DEFAULT VALUES RETURNING *",
    "INSERT INTO ix(a,b,c) SELECT a + 100, lower(b), c + 10 FROM ix ORDER BY id LIMIT 2",
    "INSERT INTO main.plain(id,u) VALUES(64,'mainok')",
    "INSERT INTO plain(ID,U) VALUES(65,'cases')",
    "INSERT INTO desc_pk(b) VALUES('x')",
    "INSERT INTO desc_pk VALUES(5,'y')",
    "INSERT INTO desc_pk VALUES(5,'z')",
    "INSERT INTO desc_pk VALUES(NULL,'w')",
    "INSERT INTO desc_pk(a,b) VALUES('7','q')",
    "INSERT INTO desc_pk DEFAULT VALUES RETURNING *",
    "INSERT INTO plain(id,u) VALUES(66,'viaview') RETURNING main.plain.id, plain.u",
    "INSERT INTO rec SELECT id + 300, n FROM pv WHERE id = 1",
  ]
  let ran = run_statements(stats, "basic", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["plain", "ipk", "comp", "ck", "nocase", "dup", "ck_multi", "rec", "ix", "desc_pk"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  stats = verify_database(stats, "basic", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_without_rowid(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE wr(k TEXT COLLATE NOCASE, j INT, v TEXT, r REAL DEFAULT 2, PRIMARY KEY(k DESC, j)) WITHOUT ROWID",
    "CREATE TABLE wru(a INT, b TEXT, u TEXT UNIQUE, v TEXT, PRIMARY KEY(a, b), UNIQUE(u)) WITHOUT ROWID",
    "CREATE TABLE wr_int(k INTEGER PRIMARY KEY, x TEXT, y TEXT UNIQUE) WITHOUT ROWID",
    "CREATE TABLE wr_def(k TEXT PRIMARY KEY DEFAULT 'z', v INT) WITHOUT ROWID",
    "CREATE TABLE wr_def2(k TEXT PRIMARY KEY DEFAULT 'y', v INT) WITHOUT ROWID",
    "CREATE INDEX wr_v ON wr(v)",
    "CREATE INDEX wru_u_comp ON wru(u, v)",
    "CREATE UNIQUE INDEX wru_v ON wru(v)",
    "CREATE TABLE wrd(k TEXT PRIMARY KEY DESC, u TEXT UNIQUE) WITHOUT ROWID",
    "CREATE INDEX wr_k ON wr(k COLLATE BINARY)",
  ]
  let odb_path = dir / "wr_oracle.db"
  let native_path = dir / "wr_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "wr", 4096, ddl)?
  let statements = [
    "INSERT INTO wr VALUES('a',1,'v1',1.5)",
    "INSERT INTO wr VALUES('A',1,'dup',2.5)",
    "INSERT INTO wr VALUES('A',2,'v2',2.5)",
    "INSERT INTO wr VALUES('b',1,'v1',NULL)",
    "INSERT INTO wr(k,j) VALUES('c',3)",
    "INSERT INTO wr VALUES('C',3,NULL,2)",
    "INSERT INTO wr VALUES('d',1,'d1',1)",
    "INSERT INTO wr DEFAULT VALUES",
    "INSERT INTO wr(k,j,v) VALUES(NULL,9,'n')",
    "INSERT INTO wr(k,v) VALUES('e','x')",
    "INSERT INTO wr(k,j,v) VALUES('f',1,'f') RETURNING *",
    "INSERT INTO wr VALUES('f',1,'dup') RETURNING rowid",
    "INSERT INTO wr(k,j) VALUES('g',1) RETURNING k, j, v, r, last_insert_rowid(), changes()",
    "INSERT INTO wru VALUES(1,'a','u1','v1')",
    "INSERT INTO wru VALUES(1,'a','u1','v1')",
    "INSERT INTO wru VALUES(1,'a','u2','v2')",
    "INSERT INTO wru VALUES(2,'b','u1','v9')",
    "INSERT INTO wru VALUES(2,'b','u2',NULL)",
    "INSERT INTO wru VALUES(2,'b','u3',NULL)",
    "INSERT INTO wru VALUES(3,'c',NULL,NULL)",
    "INSERT INTO wru VALUES(3,'d',NULL,NULL)",
    "INSERT INTO wru VALUES(NULL,'e','u9','v9')",
    "INSERT INTO wru VALUES(4,NULL,'u10','v10')",
    "INSERT INTO wru(a,b,u,v) VALUES(5,'f','u11','v11') RETURNING *, last_insert_rowid()",
    "INSERT INTO wr_int VALUES(1,'x','y1')",
    "INSERT INTO wr_int VALUES(NULL,'n','y2')",
    "INSERT INTO wr_int VALUES('2','t','y3')",
    "INSERT INTO wr_int VALUES(2,'dup','y4')",
    "INSERT INTO wr_int VALUES(3,'z','y1')",
    "INSERT INTO wr_int VALUES(4,'z',NULL)",
    "INSERT INTO wr_int VALUES(5,'z',NULL)",
    "INSERT INTO wr_int(k,x) VALUES(6,'r') RETURNING *",
    "INSERT INTO wr_def(v) VALUES(1)",
    "INSERT INTO wr_def DEFAULT VALUES",
    "INSERT INTO wr_def(v) VALUES(2) RETURNING *",
    "INSERT INTO wr_def(k,v) VALUES(NULL,3)",
    "INSERT INTO wr_def2 DEFAULT VALUES RETURNING *",
    "INSERT INTO wru(a,b,u,v) SELECT 10,'x','su','sv'",
    "INSERT INTO wr(k,j,v) SELECT 's1',20,'sv'",
    "INSERT INTO wr(k,j,v) SELECT 's2',j,'sv' FROM wr WHERE j = 1 LIMIT 1",
    "INSERT INTO wrd VALUES('a','u1')",
    "INSERT INTO wrd VALUES('b','u1')",
    "INSERT INTO wrd VALUES('b','u2')",
    "INSERT INTO wrd VALUES('a','u3')",
    "INSERT INTO wrd VALUES('c',NULL)",
    "INSERT INTO wrd VALUES('d',NULL)",
    "INSERT INTO wrd(k) VALUES('e') RETURNING *",
    "INSERT INTO wrd VALUES(NULL,'u9')",
  ]
  let ran = run_statements(stats, "wr", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["wr", "wru", "wr_int", "wr_def", "wr_def2", "wrd"] {
    specs += [TableSpec(name: name, without_rowid: true)]
  }
  stats = verify_database(stats, "wr", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_strict(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE st(id INTEGER PRIMARY KEY, i INT, n INTEGER, r REAL, t TEXT, b BLOB, a ANY) STRICT",
    "CREATE TABLE stp(a INT, b TEXT, c INT, PRIMARY KEY(a, b)) STRICT",
    "CREATE TABLE stpk(id INT PRIMARY KEY, v TEXT UNIQUE) STRICT",
    "CREATE TABLE stu(a INT UNIQUE) STRICT",
    "CREATE TABLE stdef(a INT DEFAULT 'bad', b INT DEFAULT 3) STRICT",
    "CREATE TABLE stmix(a INT NOT NULL, b INT NOT NULL, c INT CHECK(c > 0)) STRICT",
  ]
  let odb_path = dir / "strict_oracle.db"
  let native_path = dir / "strict_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "strict", 4096, ddl)?
  let statements = [
    "INSERT INTO st VALUES(1,'12',3,4,5,x'00','x')",
    "INSERT INTO st VALUES(1,'abc',NULL,NULL,NULL,NULL)",
    "INSERT INTO st(n) VALUES('abc')",
    "INSERT INTO st(n) VALUES(3.5)",
    "INSERT INTO st(i) VALUES(2.0)",
    "INSERT INTO st(i) VALUES(2.5)",
    "INSERT INTO st(i) VALUES(-2.0)",
    "INSERT INTO st(i) VALUES(1e20)",
    "INSERT INTO st(i) VALUES('5')",
    "INSERT INTO st(i) VALUES('5.5')",
    "INSERT INTO st(i) VALUES('abc')",
    "INSERT INTO st(i) VALUES(x'3132')",
    "INSERT INTO st(i) VALUES(x'')",
    "INSERT INTO st(i) VALUES('')",
    "INSERT INTO st(i) VALUES(-0.0)",
    "INSERT INTO st(i) VALUES(9223372036854775807)",
    "INSERT INTO st(i) VALUES(9.223372036854776e18)",
    "INSERT INTO st(i) VALUES(true)",
    "INSERT INTO st(i) VALUES(false)",
    "INSERT INTO st(r) VALUES(2.0)",
    "INSERT INTO st(r) VALUES(2.5)",
    "INSERT INTO st(r) VALUES(1e20)",
    "INSERT INTO st(r) VALUES('5')",
    "INSERT INTO st(r) VALUES('5.5')",
    "INSERT INTO st(r) VALUES('abc')",
    "INSERT INTO st(r) VALUES(x'3132')",
    "INSERT INTO st(r) VALUES(x'')",
    "INSERT INTO st(r) VALUES('')",
    "INSERT INTO st(r) VALUES(1)",
    "INSERT INTO st(r) VALUES(-0.0)",
    "INSERT INTO st(r) VALUES(true)",
    "INSERT INTO st(t) VALUES(2.0)",
    "INSERT INTO st(t) VALUES(2.5)",
    "INSERT INTO st(t) VALUES(1e20)",
    "INSERT INTO st(t) VALUES('abc')",
    "INSERT INTO st(t) VALUES(x'3132')",
    "INSERT INTO st(t) VALUES(x'')",
    "INSERT INTO st(t) VALUES('')",
    "INSERT INTO st(t) VALUES(1)",
    "INSERT INTO st(t) VALUES(-0.0)",
    "INSERT INTO st(t) VALUES(true)",
    "INSERT INTO st(b) VALUES(2.0)",
    "INSERT INTO st(b) VALUES(x'3132')",
    "INSERT INTO st(b) VALUES(x'')",
    "INSERT INTO st(b) VALUES('')",
    "INSERT INTO st(b) VALUES(1)",
    "INSERT INTO st(b) VALUES(true)",
    "INSERT INTO st(a) VALUES(2.0)",
    "INSERT INTO st(a) VALUES(2.5)",
    "INSERT INTO st(a) VALUES('5')",
    "INSERT INTO st(a) VALUES('abc')",
    "INSERT INTO st(a) VALUES(x'3132')",
    "INSERT INTO st(a) VALUES(1)",
    "INSERT INTO st(a) VALUES(true)",
    "INSERT INTO st(a) VALUES(9223372036854775807)",
    "INSERT INTO st(id) VALUES('5')",
    "INSERT INTO st(id) VALUES('abc')",
    "INSERT INTO st(id) VALUES(4.0)",
    "INSERT INTO st(id) VALUES(4.5)",
    "INSERT INTO st DEFAULT VALUES RETURNING *",
    "INSERT INTO stp VALUES(1,'a',1)",
    "INSERT INTO stp VALUES(NULL,'a',2)",
    "INSERT INTO stp VALUES(1,NULL,3)",
    "INSERT INTO stp VALUES(1,'a',4)",
    "INSERT INTO stpk(v) VALUES('a')",
    "INSERT INTO stpk VALUES(NULL,'b')",
    "INSERT INTO stpk(v) VALUES('c')",
    "INSERT INTO stpk(v) VALUES('a')",
    "INSERT INTO stpk(id,v) VALUES(5,'d')",
    "INSERT INTO stu VALUES(NULL)",
    "INSERT INTO stu VALUES(NULL)",
    "INSERT INTO stu VALUES(1)",
    "INSERT INTO stu VALUES(1)",
    "INSERT INTO stdef(b) VALUES(4)",
    "INSERT INTO stdef(a) VALUES(5)",
    "INSERT INTO stdef DEFAULT VALUES",
    "INSERT INTO stdef(a,b) VALUES(6,NULL)",
    "INSERT INTO stmix VALUES(NULL,'bad',1)",
    "INSERT INTO stmix VALUES('bad',NULL,1)",
    "INSERT INTO stmix VALUES(1,2,0)",
    "INSERT INTO stmix VALUES(1,'bad',0)",
    "INSERT INTO stmix VALUES(2,3,4)",
  ]
  let ran = run_statements(stats, "strict", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["st", "stp", "stpk", "stu", "stdef", "stmix"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  stats = verify_database(stats, "strict", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_autoincrement(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE a1(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE a2(id INTEGER PRIMARY KEY AUTOINCREMENT, u TEXT UNIQUE)",
    "CREATE TABLE a3(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE a4(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE a5(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE a6(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "CREATE TABLE neg(x INT)",
  ]
  let odb_path = dir / "auto_oracle.db"
  let native_path = dir / "auto_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "auto", 4096, ddl)?
  let statements = [
    "INSERT INTO a1(x) VALUES('a')",
    "INSERT INTO a1(id,x) VALUES(100,'b')",
    "INSERT INTO a1(x) VALUES('c')",
    "INSERT INTO a1(id,x) VALUES(3,'low')",
    "INSERT INTO a1(x) VALUES('d')",
    "INSERT INTO a1(id,x) VALUES(50,'mid')",
    "INSERT INTO a1(x) VALUES('e') RETURNING id, last_insert_rowid(), changes()",
    "INSERT INTO a1(x) VALUES('f') RETURNING id, last_insert_rowid(), changes()",
    "INSERT INTO a1(x) VALUES('g'),('h') RETURNING id, last_insert_rowid(), changes()",
    "INSERT INTO a1(id,x) VALUES(200,'ex'),(NULL,'auto') RETURNING id",
    "INSERT INTO a1(id,x) VALUES(300,'ex2'),(NULL,'auto2') RETURNING id",
    "INSERT INTO a1(id,x) VALUES(500,'ok'),(100,'dup')",
    "INSERT INTO a1(x) VALUES('afterfail')",
    "INSERT INTO a1(id,x) VALUES(NULL,'nullauto')",
    "INSERT INTO a1(id,x) VALUES(-5,'neg')",
    "INSERT INTO a1(x) VALUES('nextneg')",
    "INSERT INTO a1(x) SELECT 'z' WHERE 0",
    "INSERT INTO a1 DEFAULT VALUES RETURNING id, x",
    "INSERT INTO a2(u) VALUES('u1')",
    "INSERT INTO a2(id,u) VALUES(50,'u2')",
    "INSERT INTO a2(u) VALUES('u3')",
    "INSERT INTO a2(id,u) VALUES(51,'dup')",
    "INSERT INTO a2(id,u) VALUES(60,'u1')",
    "INSERT INTO a2(u) VALUES('u4')",
    "INSERT INTO a2(id,u) VALUES(9223372036854775807,'max')",
    "INSERT INTO a2(u) VALUES('full')",
    "INSERT INTO a2(id,u) VALUES(9223372036854775807,'maxdup')",
    "INSERT INTO a2(id,u) VALUES(9223372036854775806,'less')",
    "INSERT INTO a2 SELECT NULL, 'zero' WHERE 0",
    "INSERT INTO a3 SELECT 1, 'x' WHERE 0",
    "INSERT INTO a3(x) VALUES('first')",
    "INSERT INTO a4(id,x) VALUES(-5,'neg')",
    "INSERT INTO a4(x) VALUES('auto')",
    "INSERT INTO a5(id,x) VALUES(0,'zero')",
    "INSERT INTO a5(x) VALUES('auto')",
    "INSERT INTO a6(id,x) VALUES(9223372036854775807,'max')",
    "INSERT INTO a6(x) VALUES('full')",
    "INSERT INTO neg(rowid,x) VALUES(-5,'n')",
    "INSERT INTO neg(x) VALUES('a')",
    "INSERT INTO neg(x) VALUES('b')",
  ]
  let ran = run_statements(stats, "auto", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["a1", "a2", "a3", "a4", "a5", "a6", "neg"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  stats = verify_database(stats, "auto", odb, ran.connection.snapshot, native_path, table_queries(specs, true))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_defaults(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE defs(id INTEGER PRIMARY KEY, a INT DEFAULT 5, b TEXT DEFAULT 'hi', c REAL DEFAULT 2, e INT DEFAULT -3, f TEXT DEFAULT (1+2), g INT DEFAULT (CAST('7' AS INT)))",
    "CREATE TABLE defret(id INTEGER PRIMARY KEY, x TEXT DEFAULT 'z')",
    "CREATE TABLE aliasdef(id INTEGER PRIMARY KEY DEFAULT 42, x TEXT DEFAULT 'z')",
    "CREATE TABLE defnull(a INT DEFAULT NULL, b TEXT DEFAULT 'q')",
    "CREATE TABLE defblob(a BLOB DEFAULT x'00ff')",
    "CREATE TABLE deflast(a INT DEFAULT (last_insert_rowid()))",
  ]
  let odb_path = dir / "defaults_oracle.db"
  let native_path = dir / "defaults_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "defaults", 4096, ddl)?
  let statements = [
    "INSERT INTO defs DEFAULT VALUES RETURNING *",
    "INSERT INTO defs(id,a) VALUES(2,NULL)",
    "INSERT INTO defs(id) VALUES(3)",
    "INSERT INTO defs(id,a,b) VALUES(4,20,'x'),(5,NULL,NULL)",
    "INSERT INTO defs(id,a) VALUES(6,'12')",
    "INSERT INTO defs(id,a) VALUES(7,'bad')",
    "INSERT INTO defret DEFAULT VALUES RETURNING *",
    "INSERT INTO defret(id) VALUES(2) RETURNING x",
    "INSERT INTO defret(id,x) VALUES(3,NULL)",
    "INSERT INTO aliasdef(x) VALUES('one') RETURNING id, x",
    "INSERT INTO aliasdef DEFAULT VALUES RETURNING *",
    "INSERT INTO aliasdef(id,x) VALUES(NULL,'n') RETURNING id, x",
    "INSERT INTO aliasdef(id,x) VALUES(50,'e')",
    "INSERT INTO defnull DEFAULT VALUES RETURNING *",
    "INSERT INTO defnull(b) VALUES('r')",
    "INSERT INTO defnull(a) VALUES(1)",
    "INSERT INTO defblob DEFAULT VALUES RETURNING typeof(a), a",
    "INSERT INTO defblob(a) VALUES(NULL)",
    "INSERT INTO deflast DEFAULT VALUES RETURNING *",
    "INSERT INTO deflast DEFAULT VALUES RETURNING a, last_insert_rowid()",
  ]
  let ran = run_statements(stats, "defaults", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["defs", "defret", "aliasdef", "defnull", "defblob", "deflast"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  stats = verify_database(stats, "defaults", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

type ParamStmt = {sql: Str, parameters: List[value.Value]}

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

proc scenario_parameters(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = ["CREATE TABLE p(id INTEGER PRIMARY KEY, x TEXT, n INT)"]
  let odb_path = dir / "param_oracle.db"
  let native_path = dir / "param_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "param", 4096, ddl)?
  let statements = [
    ParamStmt(sql: "INSERT INTO p VALUES(?1, ?2, ?3)", parameters: [value.SqlInt(1), value.SqlText(bytes.from_text("alpha")), value.SqlInt(5)]),
    ParamStmt(sql: "INSERT INTO p(x,n) VALUES(?1, ?2)", parameters: [value.SqlText(bytes.from_text("beta")), value.SqlNull]),
    ParamStmt(sql: "INSERT INTO p(id,x) SELECT ?1, ?2 WHERE ?3", parameters: [value.SqlInt(3), value.SqlText(bytes.from_text("gamma")), value.SqlInt(1)]),
    ParamStmt(sql: "INSERT INTO p(id,x) SELECT ?1, ?2 WHERE ?3", parameters: [value.SqlInt(4), value.SqlText(bytes.from_text("delta")), value.SqlInt(0)]),
    ParamStmt(sql: "INSERT INTO p(x,n) VALUES(?1, ?2) RETURNING id, x, n, changes(), last_insert_rowid()", parameters: [value.SqlText(bytes.from_text("eps")), value.SqlNull]),
    ParamStmt(sql: "INSERT INTO p(id,x) VALUES(?1, ?2) RETURNING id, x, ?3", parameters: [value.SqlInt(5), value.SqlText(bytes.from_text("zeta")), value.SqlText(bytes.from_text("lit"))]),
    ParamStmt(sql: "INSERT INTO p VALUES(?1, ?2, ?3)", parameters: [value.SqlInt(1), value.SqlText(bytes.from_text("dup")), value.SqlInt(1)]),
    ParamStmt(sql: "INSERT INTO p(id,x) VALUES(?2, ?1)", parameters: [value.SqlText(bytes.from_text("swapped")), value.SqlInt(6)]),
    ParamStmt(sql: "INSERT INTO p(id,x) VALUES(?1, ?2) RETURNING typeof(x), x", parameters: [value.SqlInt(7), value.SqlBlob(b"blob")]),
  ]
  let ran = run_param_statements(stats, "param", odb, connection, statements)?
  stats = ran.stats
  let specs = [TableSpec(name: "p", without_rowid: false)]
  stats = verify_database(stats, "param", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_refusals(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE r(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT UNIQUE, b TEXT NOT NULL DEFAULT 'x')",
    "CREATE TABLE rc(a INT UNIQUE ON CONFLICT IGNORE, b INT NOT NULL ON CONFLICT REPLACE)",
    "CREATE TABLE rk(a INT, b INT, UNIQUE(a) ON CONFLICT REPLACE)",
    "CREATE TABLE rpk(a INTEGER PRIMARY KEY ON CONFLICT FAIL, b TEXT UNIQUE ON CONFLICT ABORT)",
    "CREATE TABLE rnn(a INT NOT NULL ON CONFLICT REPLACE)",
  ]
  let connection = native_schema(ddl, 4096)?
  let saved = snapshot_pages(connection.snapshot)?
  var c = connection
  var s = saved
  let refusals = [
    RefusalCase(sql: "INSERT OR IGNORE INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR IGNORE"),
    RefusalCase(sql: "INSERT OR REPLACE INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR REPLACE"),
    RefusalCase(sql: "INSERT OR ABORT INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR ABORT"),
    RefusalCase(sql: "INSERT OR FAIL INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR FAIL"),
    RefusalCase(sql: "INSERT OR ROLLBACK INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR ROLLBACK"),
    RefusalCase(sql: "REPLACE INTO r(a) VALUES(1)", feature: "conflict clause", part: "OR REPLACE"),
    RefusalCase(sql: "INSERT INTO r(a) VALUES(1) ON CONFLICT DO NOTHING", feature: "upsert", part: "DO NOTHING"),
    RefusalCase(sql: "INSERT INTO r(a) VALUES(1) ON CONFLICT(a) DO UPDATE SET b = 'y'", feature: "upsert", part: "DO UPDATE"),
    RefusalCase(sql: "WITH c AS (SELECT 1 AS a) INSERT INTO r(a) SELECT a FROM c", feature: "common table expression", part: "WITH"),
    RefusalCase(sql: "INSERT INTO rc(a,b) VALUES(1,2)", feature: "conflict clause", part: "IGNORE"),
    RefusalCase(sql: "INSERT INTO rk(a,b) VALUES(1,2)", feature: "conflict clause", part: "REPLACE"),
    RefusalCase(sql: "INSERT INTO rpk(a,b) VALUES(1,'x')", feature: "conflict clause", part: "FAIL"),
    RefusalCase(sql: "INSERT INTO rnn(a) VALUES(1)", feature: "conflict clause", part: "REPLACE"),
    RefusalCase(sql: "INSERT INTO r(b) SELECT b FROM r WHERE id IN (SELECT id FROM r)", feature: "subquery", part: "subqueries"),
    RefusalCase(sql: "INSERT INTO r(b) SELECT b FROM r UNION ALL SELECT b FROM r", feature: "compound select", part: "compound"),
    RefusalCase(sql: "INSERT INTO r(b) VALUES('x') RETURNING count(*)", feature: "aggregate function", part: "count"),
    RefusalCase(sql: "INSERT INTO r(b) VALUES('x') RETURNING row_number() OVER ()", feature: "window function", part: "row_number"),
    RefusalCase(sql: "INSERT INTO r(b) VALUES('x') RETURNING json(1)", feature: "json function", part: "json"),
    RefusalCase(sql: "INSERT INTO r(b) VALUES('x') RETURNING (SELECT 1)", feature: "subquery", part: "subqueries"),
  ]
  for item in refusals {
    let refused = check_refusal(stats, "refuse", c, s, item.sql, item.feature, item.part)?
    stats = refused.stats
    c = refused.connection
    s = snapshot_pages(c.snapshot)?
  }
  var odb_path = dir / "refusals_oracle.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  var n = setup_ddl(odb, dir, "select_sources", 4096, [ddl[0]])?
  let seeds = [
    "INSERT INTO r(a, b) VALUES(1, 'one')",
    "INSERT INTO r(a, b) VALUES(2, 'two')",
    "INSERT INTO r(a, b) VALUES(3, 'two')",
  ]
  for statement in seeds {
    let outcome = compare_statement(stats, "seed", odb, n, s, statement, [])?
    stats = outcome.stats
    n = outcome.connection
  }
  let sources = [
    "INSERT INTO r(b) SELECT r.b FROM r JOIN r AS r2 ON r.id = r2.id WHERE r.id < 3",
    "INSERT INTO r(b) SELECT 'count' || count(*) FROM r",
    "INSERT INTO r(b) SELECT b || '!' FROM r GROUP BY b HAVING count(*) > 1",
  ]
  for statement in sources {
    let outcome = compare_statement(stats, "select source", odb, n, s, statement, [])?
    stats = outcome.stats
    n = outcome.connection
  }
  odb.close()
  Ok(stats)
}

proc scenario_built_base(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let base_path = dir / "built_base.db"
  let oracle_path = dir / "built_oracle.db"
  let native_path = dir / "built_native.db"
  let verify_path = dir / "built_verify.db"
  let _ = base_path.remove()
  let _ = oracle_path.remove()
  let _ = native_path.remove()
  let maker = sqlite.open(base_path)?
  let setup = [
    "CREATE TABLE plain(id INTEGER PRIMARY KEY, a INT, b TEXT)",
    "INSERT INTO plain VALUES(1,10,'one'),(2,20,'two'),(3,30,'three')",
    "CREATE VIEW v AS SELECT id, a FROM plain",
    "CREATE TABLE trig(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER trig_ai AFTER INSERT ON trig BEGIN UPDATE plain SET a = a + 1 WHERE id = NEW.id; END",
    "CREATE TABLE upd_only(id INTEGER PRIMARY KEY, x INT)",
    "CREATE TRIGGER upd_only_u AFTER UPDATE ON upd_only BEGIN SELECT 1; END",
    "CREATE TABLE fkparent(id INTEGER PRIMARY KEY, name TEXT)",
    "INSERT INTO fkparent VALUES(1,'p1')",
    "CREATE TABLE fkchild(id INTEGER PRIMARY KEY, p INT REFERENCES fkparent(id))",
    "CREATE TABLE pidx(a INT, b INT)",
    "CREATE INDEX pidx_a ON pidx(a) WHERE a IS NOT NULL",
    "CREATE TABLE eidx(a INT, b INT)",
    "CREATE INDEX eidx_ab ON eidx(a + b)",
    "CREATE TABLE gen(a INT, b INT GENERATED ALWAYS AS (a * 2) STORED)",
    "CREATE TABLE auto_del(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "INSERT INTO auto_del(x) VALUES('a'),('b'),('c')",
    "DELETE FROM auto_del",
    "CREATE TABLE seq_low(id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)",
    "INSERT INTO seq_low(x) VALUES('a'),('b'),('c'),('d'),('e')",
    "UPDATE sqlite_sequence SET seq = 2 WHERE name = 'seq_low'",
    "CREATE VIEW v2 AS SELECT id, a FROM plain",
    "CREATE TRIGGER v2_ins INSTEAD OF INSERT ON v2 BEGIN INSERT INTO plain VALUES (NEW.id, NEW.a, 'via_view'); END",
    "CREATE VIRTUAL TABLE ft USING fts5(x)",
    "CREATE TABLE junk(b BLOB)",
    "INSERT INTO junk VALUES(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900)),(zeroblob(900))",
    "DELETE FROM junk",
    "CREATE TABLE ck_rowid(a INT CHECK(rowid > 0), b INT CHECK(b IS NULL OR b > a))",
    "INSERT INTO ck_rowid VALUES(1, 5)",
  ]
  for sql_text in setup {
    let _ = maker.execute(sql_text)?
  }
  let _ = maker.close()?
  let image = base_path.read_bytes()?
  let _ = oracle_path.write(image)?
  let _ = native_path.write(image)?
  let odb = sqlite.open(oracle_path)?
  let _ = odb.execute("PRAGMA foreign_keys=OFF")?
  let snapshot = source.open_quiescent(native_path)?
  let loaded = catalog.load(snapshot, limits())?
  var connection = new_connection(snapshot, loaded, false)
  let statements = [
    "INSERT INTO plain VALUES(4,40,'four')",
    "INSERT INTO plain VALUES(2,99,'dup')",
    "INSERT INTO plain(id,a) VALUES(5,50)",
    "INSERT INTO upd_only VALUES(1,11),(2,22)",
    "INSERT INTO upd_only VALUES(1,33)",
    "INSERT INTO fkchild VALUES(1,999)",
    "INSERT INTO fkchild VALUES(2,1)",
    "INSERT INTO plain(id,a,b) VALUES(7,70,zeroblob(900))",
    "INSERT INTO auto_del(x) VALUES('afterdelete') RETURNING id",
    "INSERT INTO seq_low(x) VALUES('six') RETURNING id",
    "INSERT INTO sqlite_schema VALUES('table','x','x',0,'x')",
    "INSERT INTO v VALUES(5,50)",
    "INSERT INTO ck_rowid VALUES(2, 6)",
    "INSERT INTO ck_rowid VALUES(-1, 0)",
  ]
  let ran = run_statements(stats, "built", odb, connection, statements)?
  stats = ran.stats
  connection = ran.connection
  var saved = snapshot_pages(connection.snapshot)?
  let refusals = [
    RefusalCase(sql: "INSERT INTO trig VALUES(1,1)", feature: "trigger", part: "trig_ai"),
    RefusalCase(sql: "INSERT INTO v2 VALUES(6,60)", feature: "trigger", part: "v2_ins"),
    RefusalCase(sql: "INSERT INTO pidx VALUES(1,2)", feature: "partial index", part: "partial"),
    RefusalCase(sql: "INSERT INTO eidx VALUES(1,2)", feature: "expression index", part: "expression"),
    RefusalCase(sql: "INSERT INTO gen VALUES(1,2)", feature: "generated column", part: "generated"),
    RefusalCase(sql: "INSERT INTO ft VALUES('x')", feature: "virtual table", part: "virtual table"),
  ]
  for item in refusals {
    let refused = check_refusal(stats, "built", connection, saved, item.sql, item.feature, item.part)?
    stats = refused.stats
    connection = refused.connection
    saved = snapshot_pages(connection.snapshot)?
  }
  let fk_conn = conn.Connection(mode: connection.mode, snapshot: connection.snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: true, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, pragmas: connection.pragmas)
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let fk_pair = compare_statement(stats, "built fk on", odb, fk_conn, saved, "INSERT INTO plain(id,a) VALUES(6,60)", [])?
  stats = fk_pair.stats
  let fk_saved = snapshot_pages(fk_pair.connection.snapshot)?
  let fk_refused = check_refusal(stats, "built fk on", fk_pair.connection, fk_saved, "INSERT INTO fkchild VALUES(3,999)", "foreign key", "foreign key")?
  stats = fk_refused.stats
  connection = fk_refused.connection
  var specs: List[TableSpec] = []
  for name in ["plain", "trig", "upd_only", "fkchild", "pidx", "eidx", "gen", "auto_del", "seq_low", "fkparent", "ck_rowid"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  let queries = table_queries(specs, true) + ["SELECT * FROM v"]
  stats = verify_database(stats, "built", odb, connection.snapshot, verify_path, queries)?
  let _ = odb.close()?
  Ok(stats)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> SourceDraw {
  let state = next_random(state_in)
  SourceDraw(value: state % bound, state: state)
}

pure draw_text(state_in: Int, items: List[Str]) -> GenText {
  let draw = draw_below(state_in, items.len())
  GenText(text: items[draw.value], state: draw.state)
}

proc random_literals(state_in: Int, count: Int) -> GenText {
  var state = state_in
  var parts: List[Str] = []
  var index = 0
  while index < count {
    let picked = draw_text(state, RANDOM_LITERALS)
    parts += [picked.text]
    state = picked.state
    index += 1
  }
  GenText(text: parts.join(", "), state: state)
}

proc random_statement(state_in: Int, tables: List[RandomTable]) -> GenText {
  var state = state_in
  let table_draw = draw_below(state, tables.len())
  state = table_draw.state
  let table = tables[table_draw.value]
  let width = table.columns.len()
  let form_draw = draw_below(state, 10)
  state = form_draw.state
  let form = form_draw.value
  if form == 0 {
    let lits = random_literals(state, width)
    return GenText(text: f"INSERT INTO {table.name} VALUES({lits.text})", state: lits.state)
  }
  if form == 1 {
    let column_draw = draw_below(state, width)
    state = column_draw.state
    let literal = draw_text(state, RANDOM_LITERALS)
    return GenText(text: f"INSERT INTO {table.name}({table.columns[column_draw.value]}) VALUES({literal.text})", state: literal.state)
  }
  if form == 2 {
    return GenText(text: f"INSERT INTO {table.name} DEFAULT VALUES", state: state)
  }
  if form == 3 {
    let first = random_literals(state, width)
    let second = random_literals(first.state, width)
    return GenText(text: f"INSERT INTO {table.name} VALUES({first.text}), ({second.text})", state: second.state)
  }
  if form == 4 {
    let column_draw = draw_below(state, width)
    state = column_draw.state
    let first = draw_text(state, RANDOM_LITERALS)
    let second = draw_text(first.state, RANDOM_LITERALS)
    let column = table.columns[column_draw.value]
    return GenText(text: f"INSERT INTO {table.name}({column},{column}) VALUES({first.text}, {second.text})", state: second.state)
  }
  if form == 5 {
    let pseudo = draw_text(state, ["rowid", "_rowid_", "oid"])
    let lits = random_literals(pseudo.state, 2)
    return GenText(text: f"INSERT INTO {table.name}({pseudo.text},{table.columns[0]}) VALUES({lits.text})", state: lits.state)
  }
  if form == 6 {
    let column_draw = draw_below(state, width)
    state = column_draw.state
    let literal = draw_text(state, RANDOM_LITERALS)
    return GenText(text: f"INSERT INTO {table.name}({table.columns[column_draw.value]}) SELECT {literal.text}", state: literal.state)
  }
  if form == 7 {
    let other_draw = draw_below(state, tables.len() - 1)
    state = other_draw.state
    var other_index = other_draw.value
    let self_index = table_draw.value
    if other_index >= self_index {
      other_index += 1
    }
    let source = tables[other_index]
    let column_draw = draw_below(state, width)
    state = column_draw.state
    let source_column_draw = draw_below(state, source.columns.len())
    state = source_column_draw.state
    let limit_draw = draw_below(state, 3)
    state = limit_draw.state
    let limit = limit_draw.value
    let selected = source.columns[source_column_draw.value]
    return GenText(text: f"INSERT INTO {table.name}({table.columns[column_draw.value]}) SELECT {selected} FROM {source.name} ORDER BY {selected} LIMIT {limit}", state: state)
  }
  if form == 8 {
    let column_draw = draw_below(state, width)
    state = column_draw.state
    let literal = draw_text(state, RANDOM_LITERALS)
    return GenText(text: f"INSERT INTO {table.name}({table.columns[column_draw.value]}) VALUES({literal.text}) RETURNING *", state: literal.state)
  }
  let pseudo = draw_text(state, ["rowid", "_rowid_", "oid"])
  let lits = random_literals(pseudo.state, 2)
  GenText(text: f"INSERT INTO {table.name}({pseudo.text},{table.columns[0]}) VALUES({lits.text}) RETURNING *", state: lits.state)
}

proc scenario_shadow(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let ddl = [
    "CREATE TABLE shadow(rowid TEXT, x INT)",
    "CREATE TABLE shadow2(_rowid_ TEXT, x INT)",
    "CREATE TABLE ipkrowid(id INTEGER PRIMARY KEY, rowid TEXT)",
  ]
  let odb_path = dir / "shadow_oracle.db"
  let native_path = dir / "shadow_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "shadow", 4096, ddl)?
  let statements = [
    "INSERT INTO shadow(rowid, x) VALUES('r', 1)",
    "INSERT INTO shadow(_rowid_, x) VALUES(2, 2)",
    "INSERT INTO shadow(_rowid_, x) VALUES('s', 3)",
    "INSERT INTO shadow(rowid, x) VALUES('t', NULL)",
    "INSERT INTO shadow(_rowid_, rowid, x) VALUES(4, 'u', 5)",
    "INSERT INTO shadow(_rowid_, x) VALUES(4, 6)",
    "INSERT INTO shadow2(_rowid_, x) VALUES('a', 1)",
    "INSERT INTO shadow2(_rowid_, rowid, oid, x) VALUES('b', 5, 6, 2)",
    "INSERT INTO shadow2(rowid, x) VALUES('bad', 3)",
    "INSERT INTO shadow2(oid, x) VALUES(5, 4)",
    "INSERT INTO ipkrowid(id, rowid) VALUES(1, 'a')",
    "INSERT INTO ipkrowid(rowid, id) VALUES('b', 2)",
    "INSERT INTO ipkrowid(rowid, _rowid_) VALUES('c', 3)",
    "INSERT INTO ipkrowid(id, _rowid_) VALUES(4, 5)",
    "INSERT INTO ipkrowid(id, rowid) VALUES(5, 'dup')",
    "INSERT INTO ipkrowid DEFAULT VALUES",
    "INSERT INTO shadow(rowid, x) VALUES('r', 9) RETURNING _rowid_, rowid, x",
    "INSERT INTO ipkrowid(id, rowid) VALUES(6, 'f') RETURNING id, rowid, _rowid_",
  ]
  let ran = run_statements(stats, "shadow", odb, connection, statements)?
  stats = ran.stats
  let specs: List[TableSpec] = []
  let queries = [
    "SELECT _rowid_, * FROM shadow ORDER BY _rowid_",
    "SELECT rowid, * FROM shadow2 ORDER BY rowid",
    "SELECT _rowid_, id, rowid FROM ipkrowid ORDER BY _rowid_",
  ]
  stats = verify_database(stats, "shadow", odb, ran.connection.snapshot, native_path, queries)?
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
  let ddl = [
    "CREATE TABLE big(id INTEGER PRIMARY KEY, body TEXT, u TEXT UNIQUE)",
    "CREATE INDEX big_body ON big(body)",
    "CREATE TABLE wrbig(k TEXT PRIMARY KEY, body BLOB, n INT) WITHOUT ROWID",
    "CREATE INDEX wrbig_n ON wrbig(n)",
  ]
  let odb_path = dir / "large_oracle.db"
  let native_path = dir / "large_native.db"
  let _ = odb_path.remove()
  let odb = sqlite.open(odb_path)?
  let connection = setup_ddl(odb, dir, "large", 512, ddl)?
  let b1 = repeat_unit("0123456789abcdef", 3)
  let b2 = repeat_unit("abcdefghij0123456789", 20)
  let b3 = repeat_unit("The quick brown fox jumps over the lazy dog. ", 40)
  let b4 = repeat_unit("0123456789abcdef", 300)
  let b5 = repeat_unit("abcdefghij0123456789", 600)
  let statements = [
    f"INSERT INTO big VALUES(1, '{b1}', 'u1')",
    f"INSERT INTO big VALUES(2, '{b2}', 'u2')",
    f"INSERT INTO big VALUES(3, '{b3}', 'u3')",
    f"INSERT INTO big VALUES(4, '{b4}', 'u4')",
    f"INSERT INTO big VALUES(5, '{b5}', 'u5')",
    f"INSERT INTO big VALUES(1, '{b1}', 'dup')",
    f"INSERT INTO big VALUES(6, '{b1}', 'u1')",
    f"INSERT INTO big(body, u) VALUES('{b2}', 'u6') RETURNING id, u, length(body)",
    "INSERT INTO big(body, u) VALUES(zeroblob(3000), 'u7')",
    f"INSERT INTO big VALUES(8, '{b2}', 'u8')",
    "INSERT INTO big(body) VALUES(zeroblob(9000))",
    "INSERT INTO wrbig VALUES('k1', zeroblob(3000), 1)",
    "INSERT INTO wrbig VALUES('k2', zeroblob(9000), 2)",
    f"INSERT INTO wrbig VALUES('k3', x'{bytes.from_text(b4).hex()}', 3)",
    "INSERT INTO wrbig VALUES('k1', zeroblob(10), 1)",
    "INSERT INTO wrbig VALUES('k4', x'', 4)",
    f"INSERT INTO wrbig(k, body, n) VALUES('k5', x'{bytes.from_text(b2).hex()}', 5) RETURNING k, n, length(body)",
    "INSERT INTO wrbig(k, body, n) SELECT 'k' || cast(n AS TEXT), x'', n + 10 FROM wrbig ORDER BY n LIMIT 2",
    "INSERT INTO wrbig(k, body, n) SELECT 'k' || cast(n AS TEXT), x'', n + 10 FROM wrbig ORDER BY n LIMIT 2",
  ]
  let ran = run_statements(stats, "large", odb, connection, statements)?
  stats = ran.stats
  let specs = [
    TableSpec(name: "big", without_rowid: false),
    TableSpec(name: "wrbig", without_rowid: true),
  ]
  stats = verify_database(stats, "large", odb, ran.connection.snapshot, native_path, table_queries(specs, false))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_random(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  for seed in [101, 202, 303, 404, 505, 606, 707, 808] {
    var state = next_random(seed)
    let c0 = draw_text(state, ["0", "1", "-5"])
    state = c0.state
    let c1 = draw_text(state, ["1.5", "2", "-0.5"])
    state = c1.state
    let c2 = draw_text(state, ["'a'", "''", "'x'"])
    state = c2.state
    let coll2 = draw_text(state, ["BINARY", "NOCASE", "RTRIM"])
    state = coll2.state
    let bound2 = draw_text(state, ["-5", "-2", "0"])
    state = bound2.state
    let coll3 = draw_text(state, ["NOCASE", "BINARY", "RTRIM"])
    state = coll3.state
    let dir3 = draw_text(state, ["DESC", "ASC"])
    state = dir3.state
    let ddl = [
      f"CREATE TABLE t0(id INTEGER PRIMARY KEY, u TEXT UNIQUE, n INT NOT NULL DEFAULT {c0.text}, r REAL DEFAULT {c1.text}, s TEXT DEFAULT {c2.text})",
      "CREATE TABLE t1(id INTEGER PRIMARY KEY AUTOINCREMENT, a INT UNIQUE, b TEXT NOT NULL DEFAULT 'b', c REAL)",
      f"CREATE TABLE t2(a INT, b TEXT COLLATE {coll2.text} UNIQUE, c INT, d REAL, UNIQUE(c), CHECK(a IS NULL OR a >= {bound2.text}))",
      f"CREATE TABLE t3(k TEXT COLLATE {coll3.text}, j INT, v TEXT, r REAL DEFAULT 2, PRIMARY KEY(k {dir3.text}, j)) WITHOUT ROWID",
      "CREATE UNIQUE INDEX t3_v ON t3(v)",
      "CREATE TABLE t4(id INTEGER PRIMARY KEY, i INT, r REAL, t TEXT, b BLOB, a ANY) STRICT",
      "CREATE TABLE t5(a INT, b TEXT, c INT, PRIMARY KEY(a, b), UNIQUE(c))",
    ]
    let tables = [
      RandomTable(name: "t0", columns: ["id", "u", "n", "r", "s"], without_rowid: false),
      RandomTable(name: "t1", columns: ["id", "a", "b", "c"], without_rowid: false),
      RandomTable(name: "t2", columns: ["a", "b", "c", "d"], without_rowid: false),
      RandomTable(name: "t3", columns: ["k", "j", "v", "r"], without_rowid: true),
      RandomTable(name: "t4", columns: ["id", "i", "r", "t", "b", "a"], without_rowid: false),
      RandomTable(name: "t5", columns: ["a", "b", "c"], without_rowid: false),
    ]
    let label = f"random{seed}"
    let odb_path = dir / (label + "_oracle.db")
    let native_path = dir / (label + "_native.db")
    let _ = odb_path.remove()
    let odb = sqlite.open(odb_path)?
    for ddl_text in ddl {
      let _ = odb.execute(ddl_text)?
    }
    let page_size = if seed == 505 or seed == 808 { 512 } else { 4096 }
    let connection = native_schema(ddl, page_size)?
    var statements: List[Str] = []
    var gen_state = next_random(seed + 777)
    var count = 0
    while count < 40 {
      let generated = random_statement(gen_state, tables)
      gen_state = generated.state
      statements += [generated.text]
      count += 1
    }
    let ran = run_statements(stats, label, odb, connection, statements)?
    stats = ran.stats
    var specs: List[TableSpec] = []
    for table in tables {
      specs += [TableSpec(name: table.name, without_rowid: table.without_rowid)]
    }
    stats = verify_database(stats, label, odb, ran.connection.snapshot, native_path, table_queries(specs, true))?
    let _ = odb.close()?
  }
  Ok(stats)
}

proc native_step_sql(connection: conn.Connection, sql_text: Str) -> Result[NativeStep] {
  let parsed = parse_insert(sql_text)?
  native_step(connection, parsed.insert, [])
}

proc scenario_random_rowid(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = note_scenario(stats_in)
  var connection = native_schema(["CREATE TABLE m(x INT)"], 4096)?
  let steps = [
    "INSERT INTO m(rowid,x) VALUES(9223372036854775807,'max')",
    "INSERT INTO m(rowid,x) VALUES(1,'one')",
  ]
  for sql_text in steps {
    let step = native_step_sql(connection, sql_text)?
    stats = note_bool(stats, "random rowid setup " + sql_text, step.result.ok, "ok", step.result.message)
    connection = step.connection
  }
  let first = native_step_sql(connection, "INSERT INTO m(x) VALUES('auto1')")?
  stats = note_bool(stats, "random rowid first succeeds", first.result.ok, "ok", first.result.message)
  connection = first.connection
  let first_rowid = connection.last_rowid
  stats = note_bool(stats, "random rowid positive", first_rowid > 0, "positive", f"{first_rowid}")
  stats = note_bool(stats, "random rowid avoids maximum", first_rowid != 9223372036854775807, "not maximum", f"{first_rowid}")
  stats = note_bool(stats, "random rowid avoids existing", first_rowid != 1, "not 1", f"{first_rowid}")
  let second = native_step_sql(connection, "INSERT INTO m(x) VALUES('auto2')")?
  stats = note_bool(stats, "random rowid second succeeds", second.result.ok, "ok", second.result.message)
  connection = second.connection
  let second_rowid = connection.last_rowid
  stats = note_bool(stats, "random rowid distinct", second_rowid != first_rowid and second_rowid > 0, "distinct positive", f"{second_rowid}")
  let duplicate = native_step_sql(connection, "INSERT INTO m(rowid,x) VALUES(9223372036854775807,'dup')")?
  stats = check_int(stats, "random rowid duplicate code", 2579, duplicate.result.code)
  stats = check_text(stats, "random rowid duplicate message", "UNIQUE constraint failed: m.rowid", duplicate.result.message)
  let verify_path = dir / "random_rowid_verify.db"
  materialize(connection.snapshot, verify_path)?
  let ndb = sqlite.open(verify_path)?
  let integrity = ndb.query("PRAGMA integrity_check")?
  var first_text = ""
  if integrity.rows.len() > 0 {
    let dynamic: Any = integrity.rows[0][0]
    if dynamic is Str { first_text = dynamic }
  }
  stats = note_bool(stats, "random rowid integrity_check", integrity.rows.len() == 1 and first_text == "ok", "ok (1 row)", f"{integrity.rows.len()} rows first {first_text}")
  let count_answer = ndb.query("SELECT count(*), count(DISTINCT rowid) FROM m")?
  stats = check_int(stats, "random rowid row count", 4, int_cell(count_answer.rows[0][0]))
  stats = check_int(stats, "random rowid distinct count", 4, int_cell(count_answer.rows[0][1]))
  let first_answer = ndb.query(f"SELECT x FROM m WHERE rowid = {first_rowid}")?
  stats = check_int(stats, "random rowid first stored", 1, first_answer.rows.len())
  if first_answer.rows.len() == 1 {
    stats = check_text(stats, "random rowid first value", "auto1", text_cell(first_answer.rows[0][0]))
  }
  let second_answer = ndb.query(f"SELECT x FROM m WHERE rowid = {second_rowid}")?
  stats = check_int(stats, "random rowid second stored", 1, second_answer.rows.len())
  if second_answer.rows.len() == 1 {
    stats = check_text(stats, "random rowid second value", "auto2", text_cell(second_answer.rows[0][0]))
  }
  let max_answer = ndb.query("SELECT x FROM m WHERE rowid = 9223372036854775807")?
  stats = check_int(stats, "random rowid max stored", 1, max_answer.rows.len())
  if max_answer.rows.len() == 1 {
    stats = check_text(stats, "random rowid max value", "max", text_cell(max_answer.rows[0][0]))
  }
  let one_answer = ndb.query("SELECT x FROM m WHERE rowid = 1")?
  stats = check_int(stats, "random rowid one stored", 1, one_answer.rows.len())
  if one_answer.rows.len() == 1 {
    stats = check_text(stats, "random rowid one value", "one", text_cell(one_answer.rows[0][0]))
  }
  ndb.close()?
  Ok(stats)
}

pure int_cell(cell) -> Int {
  let dynamic: Any = cell
  if dynamic is Int { dynamic } else { -1 }
}

pure text_cell(cell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { dynamic } else { "" }
}

pure rows_match_keys(left: List[List[Str]], right: List[List[Str]]) -> Bool {
  if left.len() != right.len() { return false }
  var i = 0
  while i < left.len() {
    if left[i].len() != right[i].len() { return false }
    var j = 0
    while j < left[i].len() {
      if !text_matches(left[i][j], right[i][j]) { return false }
      j += 1
    }
    i += 1
  }
  true
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = [["i1", "ta"], ["i2", "tb"]]
  let equal = [["i1", "ta"], ["i2", "tb"]]
  let changed_value = [["i1", "ta"], ["i2", "tc"]]
  let changed_type = [["i1", "ta"], ["r2", "tb"]]
  let reordered = [["i2", "tb"], ["i1", "ta"]]
  let short = [["i1", "ta"]]
  let caught = rows_match_keys(expected, equal) and !rows_match_keys(expected, changed_value) and !rows_match_keys(expected, changed_type) and !rows_match_keys(expected, reordered) and !rows_match_keys(expected, short)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, refusals: next.refusals, negative_checks: stats_in.negative_checks + 1)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = scenario_basic(stats, dir)?
  stats = scenario_without_rowid(stats, dir)?
  stats = scenario_strict(stats, dir)?
  stats = scenario_autoincrement(stats, dir)?
  stats = scenario_defaults(stats, dir)?
  stats = scenario_parameters(stats, dir)?
  stats = scenario_refusals(stats, dir)?
  stats = scenario_built_base(stats, dir)?
  stats = scenario_shadow(stats, dir)?
  stats = scenario_large(stats, dir)?
  stats = scenario_random(stats, dir)?
  stats = scenario_random_rowid(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} refusals={stats.refusals} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
