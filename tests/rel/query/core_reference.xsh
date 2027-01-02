##! Reference comparison of the select-core executor with SQLite 3.54.1 over synthetic databases, views, VALUES and no-FROM queries, fixed error and refusal cases, a lazy page-read proof and seeded random queries.

use src.contracts.ast
use src.contracts.connection
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.catalog.catalog
use src.rel.query.core as query
use src.rel.query.functions as query_functions
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Tally = {comparisons: Int, fixed_queries: Int, random_queries: Int, mismatches: Int, reported: Int, refusals: Int}
type DrawInt = {value: Int, state: Int}
type GenOut = {sql: Str, state: Int}
type RandQuery = {sql: Str, ordered: Bool, state: Int}
type FixedCase = {sql: Str, parameters: List[value.Value], ordered: Bool}
type ErrorCase = {sql: Str, parameters: List[value.Value]}
type RefusalCase = {sql: Str, feature: Str}
type SourceSpec = {name: Str, width: Int, columns: List[Str]}
type Projection = {sql: Str, aliases: List[Str], width: Int, state: Int}
type NativeOutcome = {ok: Bool, columns: List[Str], rows: List[List[value.Value]], error: failure.DbError?}
type ErrorView = {kind: Str, message: Str}

const LITERALS: List[Str] = [
  "NULL", "TRUE", "FALSE", "0", "1", "2", "3", "5", "7", "-1", "-2", "100",
  "9223372036854775807", "0.0", "1.5", "-0.5", "2.25", "0.25",
  "'a'", "'Ab'", "'alice'", "'x'", "'X'", "'x '", "''", "'1'", "'2.5'",
  "x'6162'", "x''",
]

const CONST_EXPRS: List[Str] = [
  "sqlite_version()", "changes()", "total_changes()", "last_insert_rowid()",
  "date('2024-02-29')", "time('12:34:56')", "datetime('2024-01-01 01:02:03')",
  "julianday('2024-01-01')", "unixepoch('2024-01-01')", "strftime('%Y-%m-%d','2024-01-02')",
  "char(65,66)", "zeroblob(2)", "abs(-3)", "hex('ab')",
]

pure limits(sort_rows: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: sort_rows)
}

pure text_cell(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  ""
}

pure int_cell(cell: SqlCell) -> Int {
  let dynamic: Any = cell
  if dynamic is Int { return dynamic }
  0
}

pure cell_to_value(cell: SqlCell) -> value.Value {
  if cell == null { return value.SqlNull }
  let dynamic: Any = cell
  if dynamic is Int { return value.SqlInt(dynamic) }
  if dynamic is Float { return value.SqlReal(dynamic) }
  if dynamic is Str { return value.SqlText(bytes.from_text(dynamic)) }
  if dynamic is Bytes { return value.SqlBlob(dynamic) }
  value.SqlNull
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

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false },
    value.SqlInt(left_integer) => match right { value.SqlInt(right_integer) => left_integer == right_integer, else => false },
    value.SqlReal(left_real) => match right { value.SqlReal(right_real) => real_bits(left_real) == real_bits(right_real), else => false },
    value.SqlText(left_text) => match right { value.SqlText(right_text) => left_text == right_text, else => false },
    value.SqlBlob(left_blob) => match right { value.SqlBlob(right_blob) => left_blob == right_blob, else => false },
  }
}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(integer) => f"I:{integer}",
    value.SqlReal(real_value) => "R:" + real_bits(real_value).hex(),
    value.SqlText(data) => "T:" + data.hex(),
    value.SqlBlob(data) => "B:" + data.hex(),
  }
}

pure show_value_rows(rows: List[List[value.Value]]) -> Str {
  var parts: List[Str] = []
  for row in rows {
    var cells: List[Str] = []
    for item in row { cells += [show_value(item)] }
    parts += [cells.join(",")]
  }
  parts.join(";")
}

pure show_native(outcome: NativeOutcome) -> Str {
  if outcome.ok {
    var parts: List[Str] = []
    for row in outcome.rows {
      var cells: List[Str] = []
      for item in row { cells += [show_value(item)] }
      parts += [cells.join(",")]
    }
    let joined = parts.join(";")
    return "rows=" + joined
  }
  let error = outcome.error ?? failure.DbError.Sql(message: "?")
  match error {
    failure.DbError.Sql {message} => "Sql:" + message,
    failure.DbError.Mismatch {message} => "Mismatch:" + message,
    failure.DbError.Unsupported {feature, message} => "Unsupported:" + feature + ":" + message,
    failure.DbError.ResourceLimit {limit, message} => "ResourceLimit:" + limit + ":" + message,
    else => "other error",
  }
}

pure error_view(error: failure.DbError) -> ErrorView {
  match error {
    failure.DbError.Sql {message} => ErrorView(kind: "sql", message: message),
    failure.DbError.Mismatch {message} => ErrorView(kind: "mismatch", message: message),
    failure.DbError.Unsupported {feature, message} => ErrorView(kind: "unsupported", message: feature),
    failure.DbError.ResourceLimit {limit, message} => ErrorView(kind: "resource", message: limit),
    failure.DbError.Corrupt {message, ..} => ErrorView(kind: "corrupt", message: message),
    else => ErrorView(kind: "other", message: "other"),
  }
}

pure sqlite_core(message: Str) -> Str {
  let logic = "SQL logic error: "
  let logic_at = message.find(logic)
  if logic_at != null {
    let start = (logic_at ?? 0) + logic.byte_len()
    return message.byte_slice(offset: start)
  }
  let datatype = "datatype mismatch: "
  let datatype_at = message.find(datatype)
  if datatype_at != null { return "datatype mismatch" }
  message
}

pure row_values_same(left: List[value.Value], right: List[value.Value]) -> Bool {
  if left.len() != right.len() { return false }
  var index = 0
  while index < left.len() {
    if !same_value(left[index], right[index]) { return false }
    index += 1
  }
  true
}

pure rows_match_ordered(expected: List[List[value.Value]], actual: List[List[value.Value]]) -> Bool {
  if expected.len() != actual.len() { return false }
  var index = 0
  while index < expected.len() {
    if !row_values_same(expected[index], actual[index]) { return false }
    index += 1
  }
  true
}

pure rows_match_unordered(expected: List[List[value.Value]], actual: List[List[value.Value]]) -> Bool {
  if expected.len() != actual.len() { return false }
  var used: List[Bool] = []
  for _ in actual { used += [false] }
  var row_index = 0
  while row_index < expected.len() {
    var found = false
    var actual_index = 0
    while actual_index < actual.len() and !found {
      if !used[actual_index] and row_values_same(expected[row_index], actual[actual_index]) {
        used[actual_index] = true
        found = true
      }
      actual_index += 1
    }
    if !found { return false }
    row_index += 1
  }
  true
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

proc collect_rows(cursor: connection.Cursor) -> Result[List[List[value.Value]], failure.DbError] {
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in cursor.rows {
      rows += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(rows),
    Err(error) => Err(to_db_error(error)),
  }
}

proc run_native(connection_in: connection.Connection, select: ast.Select, parameters: List[value.Value]) -> NativeOutcome {
  match query.run_select(connection_in, select, parameters) {
    Err(error) => NativeOutcome(ok: false, columns: [], rows: [], error: error),
    Ok(cursor) => match collect_rows(cursor) {
      Err(error) => NativeOutcome(ok: false, columns: [], rows: [], error: error),
      Ok(rows) => NativeOutcome(ok: true, columns: cursor.columns, rows: rows, error: null),
    },
  }
}

proc parse_select(sql_text: Str) -> Result[ast.Select, failure.DbError] {
  let parsed = match parser.parse_next(sql_text, limits(1000)) {
    Err(error) => { return Err(error) },
    Ok(value) => value,
  }
  if parsed == null {
    return Err(failure.DbError.Sql(message: "empty statement"))
  }
  let statement = (parsed ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")).statement
  match statement {
    ast.Query(select) => Ok(select),
    else => Err(failure.DbError.Sql(message: "not a SELECT")),
  }
}


proc report_mismatch(tally_in: Tally, label: Str, detail: Str) -> Tally {
  var tally = tally_in
  tally.mismatches += 1
  if tally.reported < 24 {
    tally.reported += 1
    print f"MISMATCH {label}: {detail}"
  }
  tally
}

proc compare_query(tally_in: Tally, connection_in: connection.Connection, db, sql_text: Str, parameters: List[value.Value], ordered: Bool) -> Result[Tally] {
  var tally = tally_in
  let select = match parse_select(sql_text) {
    Err(error) => { return Ok(report_mismatch(tally, sql_text, "test SQL did not parse")) },
    Ok(value) => value,
  }
  var binds: List[Bind] = []
  for item in parameters { binds += [bind_value(item)] }
  let oracle_result = db.query(sql_text, binds)
  let native = run_native(connection_in, select, parameters)
  match oracle_result {
    Err(oracle_error) => {
      if native.ok {
        return Ok(report_mismatch(tally, sql_text, "sqlite errored [" + oracle_error.message + "] but native returned rows"))
      }
      tally.comparisons += 1
      let native_error = native.error ?? failure.DbError.Sql(message: "?")
      let view = error_view(native_error)
      let expected = sqlite_core(oracle_error.message)
      if view.kind == "sql" or view.kind == "mismatch" {
        if view.message != expected {
          tally = report_mismatch(tally, sql_text, "error message native=[" + view.message + "] sqlite=[" + expected + "]")
        }
      } else {
        tally = report_mismatch(tally, sql_text, "native error kind=[" + view.kind + "] sqlite=[" + expected + "]")
      }
    },
    Ok(oracle) => {
      if !native.ok {
        let native_error = native.error ?? failure.DbError.Sql(message: "?")
        let detail = show_native(native)
        return Ok(report_mismatch(tally, sql_text, "native failed [" + detail + "] sqlite rows=" + f"{oracle.rows.len()}"))
      }
      var expected_rows: List[List[value.Value]] = []
      var expected_cells = 0
      for row in oracle.rows {
        var values: List[value.Value] = []
        for cell in row { values += [cell_to_value(cell)] }
        expected_rows += [values]
        expected_cells += values.len()
      }
      tally.comparisons += 1 + expected_cells
      if native.columns.len() != oracle.columns.len() {
        tally = report_mismatch(tally, sql_text, "column count native=" + f"{native.columns.len()}" + " sqlite=" + f"{oracle.columns.len()}")
      } else {
        var col_index = 0
        var names_ok = true
        while col_index < oracle.columns.len() {
          if native.columns[col_index] != oracle.columns[col_index] {
            names_ok = false
          }
          col_index += 1
        }
        if !names_ok {
          let expected_names = oracle.columns.join("|")
          let actual_names = native.columns.join("|")
          tally = report_mismatch(tally, sql_text, "column names native=[" + actual_names + "] sqlite=[" + expected_names + "]")
        }
      }
      let matched = if ordered {
        rows_match_ordered(expected_rows, native.rows)
      } else {
        rows_match_unordered(expected_rows, native.rows)
      }
      if !matched {
        let expected_text = show_value_rows(expected_rows)
        let detail = "rows differ ordered=" + f"{ordered}" + " native=" + show_native(native) + " sqlite=" + expected_text
        tally = report_mismatch(tally, sql_text, detail)
      }
    },
  }
  Ok(tally)
}

proc compare_error(tally_in: Tally, connection_in: connection.Connection, db, sql_text: Str, parameters: List[value.Value]) -> Result[Tally] {
  var tally = tally_in
  let select = match parse_select(sql_text) {
    Err(error) => {
      let detail = "test SQL did not parse"
      return Ok(report_mismatch(tally, sql_text, detail))
    },
    Ok(value) => value,
  }
  var binds: List[Bind] = []
  for item in parameters { binds += [bind_value(item)] }
  let oracle_result = db.query(sql_text, binds)
  let native = run_native(connection_in, select, parameters)
  match oracle_result {
    Ok(oracle) => {
      let detail = "sqlite succeeded with " + f"{oracle.rows.len()}" + " rows but error expected"
      return Ok(report_mismatch(tally, sql_text, detail))
    },
    Err(oracle_error) => {
      tally.comparisons += 1
      if native.ok {
        return Ok(report_mismatch(tally, sql_text, "native succeeded but sqlite errored [" + oracle_error.message + "]"))
      }
      let native_error = native.error ?? failure.DbError.Sql(message: "?")
      let view = error_view(native_error)
      let expected = sqlite_core(oracle_error.message)
      if view.kind != "sql" and view.kind != "mismatch" {
        tally = report_mismatch(tally, sql_text, "native error kind=[" + view.kind + "] message=[" + view.message + "] sqlite=[" + expected + "]")
      } else if view.message != expected {
        tally = report_mismatch(tally, sql_text, "error message native=[" + view.message + "] sqlite=[" + expected + "]")
      }
    },
  }
  Ok(tally)
}

proc expect_refusal(tally_in: Tally, connection_in: connection.Connection, sql_text: Str, expected_feature: Str) -> Result[Tally] {
  var tally = tally_in
  let select = match parse_select(sql_text) {
    Err(error) => { return Ok(report_mismatch(tally, sql_text, "refusal SQL did not parse")) },
    Ok(value) => value,
  }
  let native = run_native(connection_in, select, [])
  if native.ok {
    return Ok(report_mismatch(tally, sql_text, "expected Unsupported " + expected_feature + " but succeeded"))
  }
  let native_error = native.error ?? failure.DbError.Sql(message: "?")
  match native_error {
    failure.DbError.Unsupported {feature, message} => {
      tally.comparisons += 1
      if feature != expected_feature {
        tally = report_mismatch(tally, sql_text, "unsupported feature [" + feature + "] expected [" + expected_feature + "]")
      } else {
        tally.refusals += 1
      }
    },
    else => {
      let view = error_view(native_error)
      tally = report_mismatch(tally, sql_text, "expected Unsupported [" + expected_feature + "] got " + view.kind + ":" + view.message)
    },
  }
  Ok(tally)
}


proc check_sqlite_version(db) -> Result[Unit] {
  let rows = db.query("SELECT sqlite_version()", [])?.rows
  let version = text_cell(rows[0][0])
  print f"sqlite_version={version}"
  assert version == "3.54.1", "SQLite 3.54.1 is the reference"
  Ok(())
}

proc make_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, bounds: transaction.Limits, last_rowid: Int, changes: Int, total_changes: Int) -> connection.Connection {
  connection.Connection(mode: connection.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: bounds, foreign_keys: false, savepoints: [], last_rowid: last_rowid, changes: changes, total_changes: total_changes, pragmas: "", attached: [])
}

proc build_schema(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let statements: List[Str] = [
    "CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT COLLATE NOCASE, category TEXT, qty INTEGER, price REAL, note TEXT, raw BLOB)",
    "INSERT INTO items VALUES (1,'Alice','a',5,1.5,'first',x'00ff'),(2,'alice','a',3,2.25,NULL,x'6162'),(3,'Bob','b',NULL,0.5,'third',NULL),(4,'bob',NULL,5,NULL,'first',x''),(5,'Carol','c',-2,3.0,NULL,x'6263'),(6,'dave','a',0,NULL,'',NULL),(7,NULL,'a',10,1.5,'nullname',x'00'),(8,'Eve',NULL,NULL,NULL,'  ',x'6162'),(9,'alice','b',3,2.25,NULL,x'61'),(10,'Zoe','c',7,-0.5,'z',x''),(11,'ALICE','a',5,1.5,'first',NULL),(12,'Mia','a',-2,4.0,'',x'00ff')",
    "CREATE TABLE empty_t(a INTEGER, b TEXT COLLATE NOCASE)",
    "CREATE TABLE wr(k TEXT COLLATE NOCASE, v INTEGER, w REAL, extra TEXT, PRIMARY KEY(k DESC, v)) WITHOUT ROWID",
    "INSERT INTO wr VALUES ('a',1,1.5,'x'),('A',2,NULL,''),('b',1,-0.5,NULL),('c',3,2.5,'z'),('C',1,0.0,NULL)",
    "CREATE TABLE shadow(a INTEGER, rowid TEXT, oid TEXT)",
    "INSERT INTO shadow VALUES (1,'one','o1'),(2,'two',NULL),(3,NULL,'o3')",
    "CREATE TABLE defs(id INTEGER PRIMARY KEY, x INTEGER DEFAULT 7, y TEXT DEFAULT 'd', z REAL DEFAULT 2, note TEXT)",
    "INSERT INTO defs VALUES (1,10,'a',1.5,'n1')",
    "INSERT INTO defs(id) VALUES (2)",
    "INSERT INTO defs(id,x) VALUES (3,20)",
    "INSERT INTO defs(id,note) VALUES (4,'only')",
    "CREATE TABLE colls(a TEXT COLLATE NOCASE, b TEXT COLLATE RTRIM, c TEXT)",
    "INSERT INTO colls VALUES ('x','x','A'),('X','x ','b'),('y','x  ','B'),('Y','y','b'),(NULL,NULL,NULL)",
    "CREATE TABLE cased(CamelCase INTEGER, \"Space Name\" TEXT)",
    "INSERT INTO cased VALUES (1,'v'),(2,'w')",
    "CREATE VIEW v_items AS SELECT id AS item_id, name, qty * 2 AS doubled, note FROM items",
    "CREATE VIEW v_filter AS SELECT id, name FROM items WHERE qty IS NOT NULL AND qty > 0",
    "CREATE VIEW v_nested AS SELECT * FROM v_items WHERE doubled >= 4",
    "CREATE VIEW v_ordered AS SELECT id, name FROM items ORDER BY id DESC LIMIT 5",
    "CREATE VIEW v_cols(p, q) AS SELECT name, qty FROM items",
    "CREATE VIEW v_dup AS SELECT name AS x, category AS x, qty FROM items",
    "CREATE VIEW v_aff AS SELECT id AS vid, name AS vname, lower(name) AS low, CAST(qty AS TEXT) AS qtext, raw FROM items",
    "CREATE VIEW v_empty AS SELECT a, b FROM empty_t",
    "CREATE VIEW v_rtrim AS SELECT b FROM colls",
    "CREATE VIEW v_schema AS SELECT name, rootpage, sql FROM sqlite_schema",
    "CREATE VIEW v_bad(x, y) AS SELECT id FROM items",
    "CREATE VIEW v_self AS SELECT * FROM v_self",
    "CREATE TABLE indexed_t(id INTEGER PRIMARY KEY, k INTEGER, tag TEXT)",
    "INSERT INTO indexed_t VALUES (1,2,'a'),(2,1,'b'),(3,2,'c'),(4,3,'d'),(5,1,'e')",
    "CREATE INDEX indexed_k ON indexed_t(k)",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  db.close()?
  Ok(())
}

proc build_large(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE big(id INTEGER PRIMARY KEY, payload TEXT, n INTEGER)")?
  let _ = db.execute("BEGIN")?
  var index = 1
  let padding = "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz"
  while index <= 200 {
    let marker = index % 10
    let payload = f"{index}:" + padding + f"{marker}"
    let binds: List[Bind] = [payload, index]
    let _ = db.execute("INSERT INTO big(payload, n) VALUES (?1, ?2)", binds)?
    index += 1
  }
  let _ = db.execute("COMMIT")?
  db.close()?
  Ok(())
}

pure overlay_without(overlay: Map[Bytes], skip: Int) -> Map[Bytes] {
  let skip_key = f"{skip}"
  var result: Map[Bytes] = {}
  for {key: key, value: data} in overlay {
    if key != skip_key {
      result[key] = data
    }
  }
  result
}

pure snapshot_with_overlay(original: cpage.Snapshot, overlay: Map[Bytes]) -> cpage.Snapshot {
  cpage.Snapshot(path: null, base: original.base, format: original.format, page_count: original.page_count, overlay: overlay, frames: {}, wal_path: null)
}

proc load_overlay(path: Path, original: cpage.Snapshot) -> Result[Map[Bytes]] {
  var overlay: Map[Bytes] = {}
  var page = 1
  while page <= original.page_count {
    let offset = (page - 1) * original.format.page_size
    let data = bytes.read_at(path, offset: offset, length: original.format.page_size, regular: true)?
    overlay[f"{page}"] = data
    page += 1
  }
  Ok(overlay)
}

proc pages_read(original: cpage.Snapshot, overlay: Map[Bytes], loaded: schema.Schema, select: ast.Select, pull_limit: Int, bounds: transaction.Limits) -> Result[Int] {
  var count = 0
  var page = 1
  while page <= original.page_count {
    let partial = overlay_without(overlay, page)
    let snapshot = snapshot_with_overlay(original, partial)
    let connection_in = make_connection(snapshot, loaded, bounds, 0, 0, 0)
    var failed = false
    match query.run_select(connection_in, select, []) {
      Err(_) => failed = true,
      Ok(cursor) => {
        let attempt = try {
          var seen = 0
          for _row in cursor.rows {
            seen += 1
            if pull_limit > 0 and seen >= pull_limit { break }
          }
          Ok(())
        }
        if let Err(_) = attempt { failed = true }
      },
    }
    if failed { count += 1 }
    page += 1
  }
  Ok(count)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> DrawInt {
  let state = next_random(state_in)
  DrawInt(value: state % bound, state: state)
}

pure pick(state_in: Int, items: List[Str]) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

pure make_sources() -> List[SourceSpec] {
  [
    SourceSpec(name: "items", width: 7, columns: ["id", "name", "category", "qty", "price", "note", "rowid", "_rowid_", "oid"]),
    SourceSpec(name: "items", width: 7, columns: ["id", "name", "qty", "note"]),
    SourceSpec(name: "empty_t", width: 2, columns: ["a", "b", "rowid", "_rowid_", "oid"]),
    SourceSpec(name: "wr", width: 4, columns: ["k", "v", "w", "extra"]),
    SourceSpec(name: "shadow", width: 3, columns: ["a", "rowid", "oid", "_rowid_"]),
    SourceSpec(name: "defs", width: 5, columns: ["id", "x", "y", "z", "note", "rowid", "_rowid_", "oid"]),
    SourceSpec(name: "colls", width: 3, columns: ["a", "b", "c", "rowid", "_rowid_", "oid"]),
    SourceSpec(name: "cased", width: 2, columns: ["CamelCase", "\"Space Name\"", "rowid"]),
    SourceSpec(name: "sqlite_schema", width: 5, columns: ["type", "name", "tbl_name", "rootpage", "sql", "rowid", "_rowid_", "oid"]),
    SourceSpec(name: "v_items", width: 4, columns: ["item_id", "name", "doubled", "note"]),
    SourceSpec(name: "v_filter", width: 2, columns: ["id", "name"]),
    SourceSpec(name: "v_nested", width: 4, columns: ["item_id", "name", "doubled", "note"]),
    SourceSpec(name: "v_cols", width: 2, columns: ["p", "q"]),
    SourceSpec(name: "v_dup", width: 3, columns: ["x", "\"x:1\"", "qty"]),
    SourceSpec(name: "v_aff", width: 5, columns: ["vid", "vname", "low", "qtext"]),
    SourceSpec(name: "v_empty", width: 2, columns: ["a", "b"]),
    SourceSpec(name: "v_rtrim", width: 1, columns: ["b"]),
    SourceSpec(name: "v_schema", width: 3, columns: ["name", "rootpage", "sql"]),
  ]
}

pure join_strings(items: List[Str], separator: Str) -> Str {
  items.join(separator)
}

pure gen_atom(state_in: Int, columns: List[Str]) -> GenOut {
  let kind = draw_below(state_in, 5)
  var state = kind.state
  if kind.value == 0 and columns.len() > 0 {
    return pick(state, columns)
  }
  if kind.value == 1 or kind.value == 2 {
    return pick(state, LITERALS)
  }
  pick(state, CONST_EXPRS)
}

pure gen_expr(state_in: Int, depth: Int, columns: List[Str]) -> GenOut {
  if depth <= 0 {
    return gen_atom(state_in, columns)
  }
  let shape = draw_below(state_in, 13)
  var state = shape.state
  if shape.value == 0 {
    return gen_atom(state, columns)
  }
  if shape.value == 1 {
    let op_draw = draw_below(state, 5)
    state = op_draw.state
    let ops: List[Str] = ["-", "+", "~", "NOT ", "POST_IS_NULL", "POST_IS_NOT_NULL"]
    let chosen = ops[op_draw.value]
    let inner = gen_expr(state, depth - 1, columns)
    state = inner.state
    if chosen == "POST_IS_NULL" {
      return GenOut(sql: "(" + inner.sql + " IS NULL)", state: state)
    }
    if chosen == "POST_IS_NOT_NULL" {
      return GenOut(sql: "(" + inner.sql + " IS NOT NULL)", state: state)
    }
    return GenOut(sql: "(" + chosen + " " + inner.sql + ")", state: state)
  }
  if shape.value == 2 {
    let op = pick(state, ["+", "-", "*", "/", "%", "||", "&", "|", "<<", ">>"])
    state = op.state
    let left = gen_expr(state, depth - 1, columns)
    state = left.state
    let right = gen_expr(state, depth - 1, columns)
    state = right.state
    return GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
  }
  if shape.value == 3 {
    let op = pick(state, ["=", "<>", "<", "<=", ">", ">=", "IS", "IS NOT"])
    state = op.state
    let left = gen_expr(state, depth - 1, columns)
    state = left.state
    let right = gen_expr(state, depth - 1, columns)
    state = right.state
    return GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
  }
  if shape.value == 4 {
    let op = pick(state, [" AND ", " OR "])
    state = op.state
    let left = gen_expr(state, depth - 1, columns)
    state = left.state
    let right = gen_expr(state, depth - 1, columns)
    state = right.state
    return GenOut(sql: "(" + left.sql + op.sql + right.sql + ")", state: state)
  }
  if shape.value == 5 {
    let subject = gen_expr(state, depth - 1, columns)
    state = subject.state
    let low = gen_expr(state, depth - 1, columns)
    state = low.state
    let high = gen_expr(state, depth - 1, columns)
    state = high.state
    return GenOut(sql: "(" + subject.sql + " BETWEEN " + low.sql + " AND " + high.sql + ")", state: state)
  }
  if shape.value == 6 {
    let subject = gen_expr(state, depth - 1, columns)
    state = subject.state
    let first = gen_expr(state, depth - 1, columns)
    state = first.state
    let second = gen_expr(state, depth - 1, columns)
    state = second.state
    return GenOut(sql: "(" + subject.sql + " IN (" + first.sql + ", " + second.sql + "))", state: state)
  }
  if shape.value == 7 {
    let condition = gen_expr(state, depth - 1, columns)
    state = condition.state
    let yes = gen_expr(state, depth - 1, columns)
    state = yes.state
    let no = gen_expr(state, depth - 1, columns)
    state = no.state
    return GenOut(sql: "(CASE WHEN " + condition.sql + " THEN " + yes.sql + " ELSE " + no.sql + " END)", state: state)
  }
  if shape.value == 8 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let type_draw = draw_below(state, 6)
    state = type_draw.state
    let types: List[Str] = ["TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB", "VARCHAR(10)"]
    return GenOut(sql: "CAST(" + target.sql + " AS " + types[type_draw.value] + ")", state: state)
  }
  if shape.value == 9 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let coll = pick(state, ["BINARY", "NOCASE", "RTRIM"])
    state = coll.state
    return GenOut(sql: "(" + target.sql + " COLLATE " + coll.sql + ")", state: state)
  }
  if shape.value == 10 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let op = pick(state, [" LIKE ", " GLOB ", " NOT LIKE "])
    state = op.state
    let pattern = pick(state, ["'a%'", "'%b%'", "'A*'", "'?'"])
    state = pattern.state
    return GenOut(sql: "(" + target.sql + op.sql + pattern.sql + ")", state: state)
  }
  let function_choice = draw_below(state, 9)
  state = function_choice.state
  if function_choice.value == 0 {
    let name = pick(state, ["abs", "length", "lower", "upper", "typeof", "quote", "hex", "trim", "ltrim", "rtrim"])
    state = name.state
    let arg = gen_expr(state, depth - 1, columns)
    state = arg.state
    return GenOut(sql: name.sql + "(" + arg.sql + ")", state: state)
  }
  if function_choice.value == 1 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let two = draw_below(state, 2)
    state = two.state
    if two.value == 0 {
      return GenOut(sql: "round(" + target.sql + ")", state: state)
    }
    return GenOut(sql: "round(" + target.sql + ", 1)", state: state)
  }
  if function_choice.value == 2 {
    let name = pick(state, ["substr", "substring"])
    state = name.state
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let start_draw = pick(state, ["1", "2", "-1"])
    state = start_draw.state
    let three = draw_below(state, 2)
    state = three.state
    if three.value == 0 {
      return GenOut(sql: name.sql + "(" + target.sql + ", " + start_draw.sql + ")", state: state)
    }
    return GenOut(sql: name.sql + "(" + target.sql + ", " + start_draw.sql + ", 2)", state: state)
  }
  if function_choice.value == 3 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    let find = pick(state, ["'a'", "'b'", "''"])
    state = find.state
    let replacement = pick(state, ["'x'", "''", "'AB'"])
    state = replacement.state
    return GenOut(sql: "replace(" + target.sql + ", " + find.sql + ", " + replacement.sql + ")", state: state)
  }
  if function_choice.value == 4 {
    let name = pick(state, ["nullif", "min", "max", "instr"])
    state = name.state
    let left = gen_expr(state, depth - 1, columns)
    state = left.state
    let right = gen_expr(state, depth - 1, columns)
    state = right.state
    return GenOut(sql: name.sql + "(" + left.sql + ", " + right.sql + ")", state: state)
  }
  if function_choice.value == 5 {
    let name = pick(state, ["coalesce", "ifnull"])
    state = name.state
    let left = gen_expr(state, depth - 1, columns)
    state = left.state
    let right = gen_expr(state, depth - 1, columns)
    state = right.state
    return GenOut(sql: name.sql + "(" + left.sql + ", " + right.sql + ")", state: state)
  }
  if function_choice.value == 6 {
    let condition = gen_expr(state, depth - 1, columns)
    state = condition.state
    let yes = gen_expr(state, depth - 1, columns)
    state = yes.state
    let no = gen_expr(state, depth - 1, columns)
    state = no.state
    return GenOut(sql: "iif(" + condition.sql + ", " + yes.sql + ", " + no.sql + ")", state: state)
  }
  if function_choice.value == 7 {
    let target = gen_expr(state, depth - 1, columns)
    state = target.state
    return GenOut(sql: "if(" + target.sql + ", 1, 2)", state: state)
  }
  pick(state, ["char(65,66)", "sqlite_version()"])
}

pure gen_order_term(state_in: Int, columns: List[Str], aliases: List[Str], width: Int, distinct: Bool) -> GenOut {
  var state = state_in
  var base = ""
  if distinct {
    let choice = draw_below(state, 5)
    state = choice.state
    if choice.value == 0 and aliases.len() > 0 {
      let alias = pick(state, aliases)
      state = alias.state
      base = alias.sql
    } else {
      let number_draw = draw_below(state, width)
      state = number_draw.state
      let number = number_draw.value + 1
      base = f"{number}"
    }
  } else {
    let choice = draw_below(state, 10)
    state = choice.state
    if choice.value <= 1 and aliases.len() > 0 {
      let alias = pick(state, aliases)
      state = alias.state
      base = alias.sql
    } else if choice.value <= 3 {
      let number_draw = draw_below(state, width)
      state = number_draw.state
      let number = number_draw.value + 1
      base = f"{number}"
    } else {
      let all_columns = columns + aliases
      let expr = gen_expr(state, 2, all_columns)
      state = expr.state
      base = expr.sql
    }
  }
  let collate_draw = draw_below(state, 5)
  state = collate_draw.state
  if collate_draw.value == 0 {
    let coll = pick(state, ["BINARY", "NOCASE", "RTRIM"])
    state = coll.state
    base = base + " COLLATE " + coll.sql
  }
  let direction_draw = draw_below(state, 3)
  state = direction_draw.state
  if direction_draw.value == 1 { base = base + " ASC" }
  if direction_draw.value == 2 { base = base + " DESC" }
  let nulls_draw = draw_below(state, 5)
  state = nulls_draw.state
  if nulls_draw.value == 0 { base = base + " NULLS FIRST" }
  if nulls_draw.value == 1 { base = base + " NULLS LAST" }
  GenOut(sql: base, state: state)
}

pure gen_limit(state_in: Int) -> GenOut {
  let values = ["0", "1", "2", "3", "5", "10", "25", "-1", "-2", "2+1"]
  let draw = draw_below(state_in, values.len())
  var state = draw.state
  var sql = " LIMIT " + values[draw.value]
  let offset_draw = draw_below(state, 3)
  state = offset_draw.state
  if offset_draw.value == 0 {
    let offsets = ["0", "1", "2", "5", "-1"]
    let offset = draw_below(state, offsets.len())
    state = offset.state
    sql = sql + " OFFSET " + offsets[offset.value]
  }
  GenOut(sql: sql, state: state)
}

pure gen_projection(state_in: Int, source: SourceSpec, use_alias: Bool) -> Projection {
  let star_draw = draw_below(state_in, 8)
  var state = star_draw.state
  if star_draw.value == 0 {
    var sql = "*"
    let qualified = draw_below(state, 2)
    state = qualified.state
    if qualified.value == 0 {
      if use_alias {
        sql = "src.*"
      } else {
        sql = source.name + ".*"
      }
    }
    return Projection(sql: sql, aliases: [], width: source.width, state: state)
  }
  let count_draw = draw_below(state, 3)
  state = count_draw.state
  let count = count_draw.value + 1
  var outputs: List[Str] = []
  var aliases: List[Str] = []
  var index = 0
  while index < count {
    let choose = draw_below(state, 3)
    state = choose.state
    var item = ""
    if choose.value == 0 and source.columns.len() > 0 {
      let column = pick(state, source.columns)
      state = column.state
      item = column.sql
    } else {
      let depth_draw = draw_below(state, 2)
      state = depth_draw.state
      let expr = gen_expr(state, 1 + depth_draw.value, source.columns)
      state = expr.state
      item = expr.sql
    }
    let alias_draw = draw_below(state, 4)
    state = alias_draw.state
    if alias_draw.value == 0 {
      let alias = f"out{index}"
      item = item + " AS " + alias
      aliases += [alias]
    }
    outputs += [item]
    index += 1
  }
  let sql = join_strings(outputs, ", ")
  Projection(sql: sql, aliases: aliases, width: count, state: state)
}

pure gen_source_query(state_in: Int, sources: List[SourceSpec]) -> RandQuery {
  let source_draw = draw_below(state_in, sources.len())
  var state = source_draw.state
  let source = sources[source_draw.value]
  let alias_draw = draw_below(state, 5)
  state = alias_draw.state
  let use_alias = alias_draw.value == 0
  let description = gen_projection(state, source, use_alias)
  state = description.state
  let distinct_draw = draw_below(state, 7)
  state = distinct_draw.state
  let is_distinct = distinct_draw.value == 0 and source.name != "wr"
  var sql = "SELECT "
  if is_distinct { sql = sql + "DISTINCT " }
  sql = sql + description.sql + " FROM " + source.name
  if use_alias { sql = sql + " AS src" }
  let where_draw = draw_below(state, 9)
  state = where_draw.state
  if where_draw.value < 5 {
    let condition = gen_expr(state, 2 + (draw_below(state, 2).value), source.columns)
    state = condition.state
    sql = sql + " WHERE " + condition.sql
  }
  var ordered = false
  let order_draw = draw_below(state, 10)
  state = order_draw.state
  if order_draw.value < 6 {
    var terms: List[Str] = []
    let term = gen_order_term(state, source.columns, description.aliases, description.width, is_distinct)
    state = term.state
    terms += [term.sql]
    let second_draw = draw_below(state, 4)
    state = second_draw.state
    if second_draw.value == 0 {
      let second = gen_order_term(state, source.columns, description.aliases, description.width, is_distinct)
      state = second.state
      terms += [second.sql]
    }
    let joined = join_strings(terms, ", ")
    sql = sql + " ORDER BY " + joined
    ordered = true
  }
  let limit_draw = draw_below(state, 10)
  state = limit_draw.state
  if limit_draw.value < 4 {
    let limit_part = gen_limit(state)
    state = limit_part.state
    sql = sql + limit_part.sql
  }
  RandQuery(sql: sql, ordered: ordered, state: state)
}

pure gen_no_from_query(state_in: Int) -> RandQuery {
  var state = state_in
  let count_draw = draw_below(state, 3)
  state = count_draw.state
  let count = count_draw.value + 1
  var outputs: List[Str] = []
  var aliases: List[Str] = []
  var index = 0
  while index < count {
    let expr = gen_expr(state, 2, [])
    state = expr.state
    var item = expr.sql
    let alias_draw = draw_below(state, 4)
    state = alias_draw.state
    if alias_draw.value == 0 {
      let alias = f"out{index}"
      item = item + " AS " + alias
      aliases += [alias]
    }
    outputs += [item]
    index += 1
  }
  let distinct_draw = draw_below(state, 8)
  state = distinct_draw.state
  let is_distinct = distinct_draw.value == 0
  var sql = "SELECT "
  if is_distinct { sql = sql + "DISTINCT " }
  sql = sql + join_strings(outputs, ", ")
  let where_draw = draw_below(state, 3)
  state = where_draw.state
  if where_draw.value == 0 {
    let condition = gen_expr(state, 2, [])
    state = condition.state
    sql = sql + " WHERE " + condition.sql
  }
  var ordered = false
  let order_draw = draw_below(state, 2)
  state = order_draw.state
  if order_draw.value == 0 {
    let term = gen_order_term(state, [], aliases, count, is_distinct)
    state = term.state
    sql = sql + " ORDER BY " + term.sql
    ordered = true
  }
  let limit_draw = draw_below(state, 10)
  state = limit_draw.state
  if limit_draw.value < 3 {
    let limit_part = gen_limit(state)
    state = limit_part.state
    sql = sql + limit_part.sql
  }
  RandQuery(sql: sql, ordered: ordered, state: state)
}

pure gen_values_query(state_in: Int) -> RandQuery {
  var state = state_in
  let width_draw = draw_below(state, 3)
  state = width_draw.state
  let width = width_draw.value + 1
  let row_draw = draw_below(state, 3)
  state = row_draw.state
  let row_count = row_draw.value + 1
  var rows: List[Str] = []
  var row_index = 0
  while row_index < row_count {
    var cells: List[Str] = []
    var cell_index = 0
    while cell_index < width {
      let expr = gen_expr(state, 1, [])
      state = expr.state
      cells += [expr.sql]
      cell_index += 1
    }
    rows += ["(" + join_strings(cells, ", ") + ")"]
    row_index += 1
  }
  RandQuery(sql: "VALUES " + join_strings(rows, ", "), ordered: true, state: state)
}

pure gen_query(state_in: Int) -> RandQuery {
  let kind = draw_below(state_in, 10)
  var state = kind.state
  if kind.value < 7 {
    let sources = make_sources()
    return gen_source_query(state, sources)
  }
  if kind.value < 9 {
    return gen_no_from_query(state)
  }
  gen_values_query(state)
}

proc main() {
  let base = p".work/tmp"
  let _ = base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let root_path = root.host_path()?
  let main_path = root_path / "main.db"
  let large_path = root_path / "large.db"
  build_schema(main_path)?
  build_large(large_path)?

  let snapshot = source.open_quiescent(main_path)?
  let loaded = catalog.load(snapshot, limits(1000))?
  let db = sqlite.open(main_path)?
  check_sqlite_version(db)?
  let state_rows = db.query("SELECT changes(), total_changes(), last_insert_rowid()", [])?.rows
  let last_rowid = int_cell(state_rows[0][2])
  let changes = int_cell(state_rows[0][0])
  let total_changes = int_cell(state_rows[0][1])
  let bounds = limits(1000)
  let connection_in = make_connection(snapshot, loaded, bounds, last_rowid, changes, total_changes)
  var tally = Tally(comparisons: 0, fixed_queries: 0, random_queries: 0, mismatches: 0, reported: 0, refusals: 0)

  let fixed: List[FixedCase] = [
    FixedCase(sql: "SELECT * FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT items.* FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT i.* FROM items AS i ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS item_id, name AS label FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty * 2 AS doubled, name || '!' AS loud FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name, note FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name AS \"display name\", category AS \"group\" FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, id FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1, 2.5, 'txt', NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(1), typeof(1.0), typeof('1'), typeof(NULL), typeof(x'00')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(1 + 1), typeof(1 / 2), typeof(1.0 / 2), typeof('a' || 'b'), typeof(NULL || 'a')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT '', 'a b'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' || NULL, 'a' || '', quote('a''b')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 9223372036854775807, -9223372036854775808", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(9223372036854775807), typeof(-9223372036854775808)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 9223372036854775807 + 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(-9223372036854775808 / -1)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT CAST('12abc' AS INTEGER), CAST('abc' AS INTEGER), CAST(1.9 AS INTEGER), CAST(-1.9 AS INTEGER)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE category = 'a' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE category IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE note IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty > 0 OR qty IS NULL) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE category IN ('a', 'b') ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty BETWEEN 0 AND 5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name = 'alice' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name = 'alice' COLLATE BINARY ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name LIKE 'a%' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name GLOB 'A*' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NULL OR note IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE note <> '' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (qty, category) = (5, 'a') ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (3, NULL, 5) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty NOT IN (3, 5) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name = 'alice' AND qty > 0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM items WHERE x = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name AS x FROM items WHERE x = 'alice' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name AS category FROM items WHERE category = 'a' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x, name AS x FROM items WHERE x = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x, name AS x FROM items WHERE x = 'alice'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM items WHERE \"x\" = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = ?1 ORDER BY id", parameters: [value.SqlInt(5)], ordered: true),
    FixedCase(sql: "SELECT ?1, ?2", parameters: [value.SqlText(bytes.from_text("Ab")), value.SqlInt(7)], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE id = ?1", parameters: [value.SqlInt(1)], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = ?1", parameters: [value.SqlInt(1)], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > ?1 ORDER BY id", parameters: [value.SqlReal(2.5)], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE raw = x'00ff' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT category FROM items ORDER BY category", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT category, qty FROM items ORDER BY 1, 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT note FROM items ORDER BY note", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT name FROM items ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT name COLLATE BINARY FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT +name FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT cast(name AS TEXT) FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT name || '' FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT upper(name) FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT category FROM empty_t ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT a, b FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT raw FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT b FROM colls ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT a FROM colls ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT b COLLATE BINARY FROM colls ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT a FROM colls ORDER BY a DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT name AS label FROM items ORDER BY label DESC NULLS LAST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT name FROM items ORDER BY 1 DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty FROM items ORDER BY qty DESC, id ASC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty FROM items ORDER BY qty NULLS FIRST, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty FROM items ORDER BY qty ASC NULLS LAST, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY name COLLATE NOCASE, name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY name COLLATE NOCASE DESC, name DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY name COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, qty FROM items ORDER BY 2 DESC, 1 LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, qty FROM items ORDER BY qty * -1, name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY id DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b FROM colls ORDER BY b COLLATE RTRIM, b", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b FROM colls ORDER BY b COLLATE RTRIM DESC, b DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS n FROM items ORDER BY n", parameters: [], ordered: true),
    FixedCase(sql: "SELECT qty AS q FROM items ORDER BY q + 1, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name FROM items ORDER BY name || 'x', id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY 1 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY 1 COLLATE BINARY DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM items ORDER BY 1 DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY +1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY '1'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY 1+0, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY 1, 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name FROM items ORDER BY (name)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name FROM items ORDER BY name COLLATE NOCASE NULLS FIRST, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, name FROM items ORDER BY name DESC NULLS LAST, id DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty FROM items ORDER BY CASE WHEN qty IS NULL THEN 1 ELSE 0 END, qty", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY typeof(qty), id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY -qty, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY upper(name), id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY cast(name AS TEXT), id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x, qty AS x FROM items ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, 100 - id AS id FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT item_id, doubled FROM v_items ORDER BY doubled DESC, item_id DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_nested", parameters: [], ordered: true),
    FixedCase(sql: "SELECT type, name FROM sqlite_schema ORDER BY rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM sqlite_schema ORDER BY type, name, rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT k, v, w, extra FROM wr ORDER BY k DESC, v ASC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 2 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT -1 OFFSET 4", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 5 OFFSET 10", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT -2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 2+1 OFFSET 1+1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 3 OFFSET 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 1 OFFSET -1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 2 OFFSET -5", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 9223372036854775807 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 2.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ' 2 '", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT '2.0'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 1e1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT true", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT false", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT abs(2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 2, 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ?1 OFFSET ?2", parameters: [value.SqlInt(2), value.SqlInt(1)], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ?1", parameters: [value.SqlReal(2.0)], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ?1", parameters: [value.SqlText(bytes.from_text("2"))], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ?1", parameters: [value.SqlInt(-1)], ordered: true),
    FixedCase(sql: "SELECT DISTINCT category FROM items ORDER BY category LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items LIMIT 2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM empty_t LIMIT 5", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1,2), (3,4)", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1), (2), (3)", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1+1, 'x'), (NULL, 'y')", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1, x'00ff', 2.5, NULL)", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (abs(-2), 'a' || 'b', coalesce(NULL, 3))", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1, ?1), (2, ?2)", parameters: [value.SqlText(bytes.from_text("a")), value.SqlInt(5)], ordered: true),
    FixedCase(sql: "SELECT * FROM v_items ORDER BY item_id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT item_id, name, doubled, note FROM v_items WHERE doubled > 4 ORDER BY item_id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_filter ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_cols ORDER BY p, q", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_dup ORDER BY qty", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x, \"x:1\" FROM v_dup ORDER BY qty", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_aff ORDER BY vid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT vid FROM v_aff WHERE vid = '1' ORDER BY vid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT vid FROM v_aff WHERE vname = 'alice' ORDER BY vid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT vid FROM v_aff WHERE low = 'alice' ORDER BY vid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT vid FROM v_aff WHERE qtext = 1 ORDER BY vid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT vname FROM v_aff ORDER BY vname", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY ?1, id", parameters: [value.SqlText(bytes.from_text("x"))], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t ORDER BY k DESC, id ASC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t ORDER BY k, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t WHERE k = 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t WHERE k = 1", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM indexed_t ORDER BY k DESC, id ASC LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_ordered", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM v_ordered ORDER BY name, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY 9223372036854775807", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY 2147483648, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1  +  2, (1 + 2), - 1, +1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT main.items.id FROM main.items ORDER BY id LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT T.NAME FROM main.items AS T ORDER BY id LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT qty * 2 AS x FROM items WHERE abs(x) > 6 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 3 OFFSET 1.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT ' 2 ' OFFSET '1'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items ORDER BY id LIMIT 9223372036854775807 OFFSET 9223372036854775807", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t INDEXED BY indexed_k ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM indexed_t NOT INDEXED ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_empty", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_rtrim ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_schema ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT v.* FROM v_items AS v ORDER BY item_id LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid, id, _rowid_, oid FROM items ORDER BY rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid AS r, _rowid_ AS r2, oid AS r3 FROM items ORDER BY rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid FROM items WHERE rowid = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE id = 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE _rowid_ = 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE oid = 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 2 AND qty IS NOT NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 2 OR rowid = 3 ORDER BY rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = '2'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 2.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 2.5", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = -1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 1 LIMIT 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE rowid = 999", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid, _rowid_, oid FROM shadow ORDER BY _rowid_", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid, _rowid_, oid FROM shadow WHERE _rowid_ = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid FROM shadow WHERE rowid = 'x'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid FROM shadow WHERE _rowid_ = 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM wr ORDER BY k COLLATE NOCASE, v", parameters: [], ordered: true),
    FixedCase(sql: "SELECT k, v FROM wr WHERE w > 1 ORDER BY k, v", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM wr WHERE k = 'a' ORDER BY v", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM defs ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, x, y, z, note FROM defs WHERE id = 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, x FROM defs WHERE rowid = 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(x), typeof(y), typeof(z) FROM defs ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT CAMELCASE FROM cased ORDER BY CamelCase", parameters: [], ordered: true),
    FixedCase(sql: "SELECT camelcase FROM cased ORDER BY CamelCase", parameters: [], ordered: true),
    FixedCase(sql: "SELECT \"Space Name\" FROM cased ORDER BY CamelCase", parameters: [], ordered: true),
    FixedCase(sql: "SELECT \"missing\" FROM items LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT \"a\"\"b\" FROM items LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT type, name, tbl_name, rootpage, sql FROM sqlite_schema ORDER BY rowid", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM sqlite_master ORDER BY name, rootpage", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s.name, s.rootpage FROM sqlite_schema AS s WHERE s.type = 'table' ORDER BY s.name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rowid FROM sqlite_schema ORDER BY rowid LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name FROM sqlite_schema WHERE type = 'view' ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sql FROM sqlite_schema WHERE name = 'items'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM main.sqlite_schema ORDER BY rowid LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT abs(-3), abs(3.5), abs('abc'), abs(NULL), char(65,66), hex(x'00ff'), instr('abc','b'), length('abc'), length(x'00ff'), lower('AbC'), upper('AbC'), octet_length('é'), quote('a''b'), replace('abc','b','x'), round(2.5), round(2.567, 2), substr('abcdef',2,3), substring('abcdef',2), trim('  x '), ltrim('  x '), rtrim('  x '), typeof(1), typeof(1.0), typeof('x'), typeof(x'00'), zeroblob(3), sqlite_version(), nullif(1,1), nullif(1,2), min(1,2), max(1,2), coalesce(NULL,2), ifnull(NULL,3), iif(1,'y','n'), if(0,'y','n')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT abs(-3.5), abs('-5'), length(NULL), lower(NULL), upper(NULL), trim(NULL), round(NULL), substr(NULL,1), replace(NULL,'a','b'), instr(NULL,'a'), instr('a',NULL), nullif(NULL,1), min(NULL,1), max(1,NULL), coalesce(NULL,NULL), ifnull(NULL,NULL)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT min('a' COLLATE NOCASE, 'B'), max('a' COLLATE NOCASE, 'B'), nullif('A' COLLATE NOCASE, 'a')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT hex(char(0)), hex(zeroblob(0)), typeof(zeroblob(2)), length(zeroblob(2))", parameters: [], ordered: true),
    FixedCase(sql: "SELECT date('2024-02-29'), time('12:34:56'), datetime('2024-01-01 01:02:03'), julianday('2024-01-01'), unixepoch('2024-01-01'), strftime('%Y-%m-%d %H:%M','2024-01-02 03:04:05')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT date('2024-01-31','+1 month'), datetime('2024-01-01','+1 day','-1 hour'), strftime('%j %w %s','2024-03-01')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT date(NULL), date('bad'), strftime(), date('2024-01-01','subsec')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE typeof(qty) = 'integer' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE length(name) > 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE quote(note) LIKE '''%' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT lower(upper(name)), abs(length(name) - 5) FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NULL <= CAST(NULL AS INTEGER)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT 98 IS NOT NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT -70 IS NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE 1 = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE 1 = 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE 1 = 1 AND 1 = 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NULL OR 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 5 AND qty < 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty >= 5 AND qty <= 5", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = 3 AND qty > 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty != 3 AND qty = 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty BETWEEN 5 AND 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (1, 2) AND qty > 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (1, 2) AND qty IN (3, 4)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (3, 5) AND qty = 5", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NULL AND qty > 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NULL AND qty IS NOT NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NOT NULL AND qty > 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price > 1 AND price < 1.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price >= 1.5 AND price <= 1.5", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price = 2 AND price != 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 3 AND (qty < 2 OR qty > 10)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty > 5 AND qty < 3)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty IS NULL AND qty > 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (1 = 0 AND qty > 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (1 = 1 AND qty > 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name > 9 AND name < 10", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name BETWEEN 10 AND 9", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 0 AND NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (qty > 100 OR qty IS NULL) AND qty < 4", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT qty FROM items WHERE qty > 5 AND qty < 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 5 AND qty < 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT qty - 9 * CAST(NULL AS INTEGER) FROM items", parameters: [], ordered: true),
    FixedCase(sql: "SELECT qty - 9 * + ( + + CAST(NULL AS INTEGER) ) * - 41 * + + 35 FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 / 0, 1 % 0, 0.0 / 0.0, CAST('12abc' AS INTEGER), CAST('abc' AS INTEGER)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 9223372036854775807 + 1, -9223372036854775807 - 2, 4611686018427387904 * 2, 1.5 * 2, 'a' || 'b'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT qty FROM items WHERE NOT (CAST(NULL AS INTEGER) = 1) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price > 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price = 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price < 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 1.5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = 3.0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty <= 1.9999999999999998 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 9223372036854775807.0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty < -9223372036854775808.0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price >= 1e19 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price < -1e19 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = 5e0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 1e18 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (price > 1) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty > 1.5) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty + (9223372036854775807 + 1) > 0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM items WHERE qty > 5 AND qty < 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty < 1.5 OR qty > 9.5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price > 1 OR qty < 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price < 0.5 OR price >= 2.25 OR qty IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (5, 3, 7) OR price IN (1.5, 2.25) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (1, 2.0, 3) OR qty IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name IN ('alice', 'bob') OR qty = 0 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NULL OR price IS NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IS NOT NULL AND price < 2.5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty IS NULL OR price > 2.0) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty > 3 AND qty <= 5) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty BETWEEN 1.5 AND 5.5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price BETWEEN 1 AND 2 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty NOT BETWEEN 0 AND 5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty BETWEEN 5 AND 5 OR qty = 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (qty > 3 OR qty IS NULL) AND (price < 2 OR name = 'Alice') ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (qty = 5 OR qty = 5) AND price = 1.5 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty > 1.5 AND qty < 4.5 AND qty != 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price = 2 OR price = 2.0 OR price = 2.00 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty IN (3, 5) OR price BETWEEN 0.4 AND 0.6 OR name = 'zoe' ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE NOT (qty IN (3, 5) OR price IS NULL) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (price > 0 AND price < 1) OR (price >= 2 AND price <= 2.25) OR qty = 10 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, qty IN (5, 7), price IN (1.5, NULL) FROM items ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT changes(), total_changes(), last_insert_rowid()", parameters: [], ordered: true),
    FixedCase(sql: "SELECT last_insert_rowid() FROM items ORDER BY id LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = (SELECT max(qty) FROM items) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty < (SELECT max(qty) FROM items) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE price < (SELECT avg(price) FROM items) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE name = (SELECT max(name) FROM items) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = (SELECT qty FROM empty_t) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = (SELECT max(qty) FROM items WHERE qty > 100) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE (SELECT max(qty) FROM items) = qty ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty + (SELECT count(*) FROM items) > 11 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = (SELECT name FROM items WHERE id = 1) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE qty = (SELECT qty FROM items WHERE id = 100) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM items WHERE category = (SELECT category FROM items WHERE id = 3) ORDER BY id", parameters: [], ordered: true),
  ]

  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let error_cases: List[ErrorCase] = [
    ErrorCase(sql: "SELECT *", parameters: []),
    ErrorCase(sql: "SELECT missing FROM items", parameters: []),
    ErrorCase(sql: "SELECT * FROM missing_table", parameters: []),
    ErrorCase(sql: "SELECT id FROM items ORDER BY 3", parameters: []),
    ErrorCase(sql: "SELECT id FROM items ORDER BY 0", parameters: []),
    ErrorCase(sql: "SELECT id FROM items ORDER BY 1, 3", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT NULL", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 1.5", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 'abc'", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT x'31'", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 9223372036854775808", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 1e100", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT ?1", parameters: [value.SqlNull]),
    ErrorCase(sql: "SELECT qty FROM items LIMIT ?1", parameters: [value.SqlReal(1.5)]),
    ErrorCase(sql: "VALUES (1,2), (3)", parameters: []),
    ErrorCase(sql: "SELECT rowid FROM wr", parameters: []),
    ErrorCase(sql: "SELECT * FROM v_bad", parameters: []),
    ErrorCase(sql: "SELECT * FROM v_self", parameters: []),
    ErrorCase(sql: "SELECT * FROM other.items", parameters: []),
    ErrorCase(sql: "SELECT * FROM temp.items", parameters: []),
    ErrorCase(sql: "SELECT * FROM other.sqlite_schema", parameters: []),
    ErrorCase(sql: "SELECT x.* FROM items", parameters: []),
    ErrorCase(sql: "SELECT items.* FROM items AS i", parameters: []),
    ErrorCase(sql: "SELECT nope(1) FROM items", parameters: []),
    ErrorCase(sql: "SELECT nope(1) FROM empty_t", parameters: []),
    ErrorCase(sql: "SELECT abs(1,2) FROM items", parameters: []),
    ErrorCase(sql: "SELECT ABS(1,2)", parameters: []),
    ErrorCase(sql: "SELECT LOWER(1,2)", parameters: []),
    ErrorCase(sql: "SELECT lower(1,2) FROM empty_t", parameters: []),
    ErrorCase(sql: "SELECT missing FROM empty_t", parameters: []),
    ErrorCase(sql: "SELECT id FROM items ORDER BY 1 COLLATE FOO", parameters: []),
    ErrorCase(sql: "SELECT id FROM items INDEXED BY nope", parameters: []),
    ErrorCase(sql: "SELECT id FROM items ORDER BY 4", parameters: []),
    ErrorCase(sql: "SELECT id AS x, name AS y FROM items ORDER BY 3", parameters: []),
    ErrorCase(sql: "SELECT id FROM items LIMIT id", parameters: []),
    ErrorCase(sql: "SELECT id AS x FROM items LIMIT x", parameters: []),
    ErrorCase(sql: "SELECT (1,2)", parameters: []),
    ErrorCase(sql: "SELECT id FROM items WHERE (qty, name) = (1, 'x', 3)", parameters: []),
    ErrorCase(sql: "VALUES (a)", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 1 OFFSET NULL", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT NULL OFFSET 1", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT 1 OFFSET 1.5", parameters: []),
    ErrorCase(sql: "SELECT qty FROM items LIMIT '2.5'", parameters: []),
  ]
  for item in error_cases {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let refusals: List[RefusalCase] = [
    RefusalCase(sql: "SELECT json_insert('{}','$.a',1)", feature: "json function"),
    RefusalCase(sql: "SELECT json_replace('{}','$.a',1)", feature: "json function"),
    RefusalCase(sql: "SELECT json_pretty('{}')", feature: "json function"),
    RefusalCase(sql: "SELECT jsonb('{}')", feature: "json function"),
    RefusalCase(sql: "SELECT jsonb_extract('{}','$')", feature: "json function"),
    RefusalCase(sql: "SELECT json_quote(1)", feature: "json function"),
  ]
  for item in refusals {
    tally.fixed_queries += 1
    tally = expect_refusal(tally, connection_in, item.sql, item.feature)?
  }

  let direct_facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 1700000000000)
  let abs_operand: List[relation.Operand] = [relation.Operand(value: value.SqlInt(-4), affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  let direct_abs = query_functions.call("abs", abs_operand, direct_facts)?
  assert direct_abs != null, "dispatcher returns abs result"
  let unknown_direct = query_functions.call("not_a_function", [], direct_facts)?
  assert unknown_direct == null, "dispatcher returns null for unknown names"
  let json_operand: List[relation.Operand] = [relation.Operand(value: value.SqlText(bytes.from_text("{}")), affinity: value.NoAffinity, collation: null, explicit: false, json: false), relation.Operand(value: value.SqlText(bytes.from_text("$")), affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  let direct_json = query_functions.call("json_extract", json_operand, direct_facts)?
  assert direct_json != null, "dispatcher routes JSON functions"
  match query_functions.call("jsonb", json_operand, direct_facts) {
    Err(failure.DbError.Unsupported {feature, ..}) => if feature == "json function" { tally.refusals += 1 } else { tally = report_mismatch(tally, "direct dispatcher json", "wrong feature") },
    else => { tally = report_mismatch(tally, "direct dispatcher json", "expected Unsupported") },
  }
  let date_operand: List[relation.Operand] = [relation.Operand(value: value.SqlText(bytes.from_text("2024-02-29")), affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  let direct_date = query_functions.call("date", date_operand, direct_facts)?
  assert direct_date != null, "dispatcher routes date functions"
  tally.comparisons += 4

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999)], [value.SqlInt(2)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let random_count = 1200
  var seed = 20261225
  var random_index = 0
  while random_index < random_count {
    let generated = gen_query(seed)
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  let large_snapshot = source.open_quiescent(large_path)?
  let large_schema = catalog.load(large_snapshot, limits(1000))?
  let overlay = load_overlay(large_path, large_snapshot)?
  assert large_snapshot.page_count > 25, "large table spans many pages"
  let scan_select = parse_select("SELECT * FROM big")?
  let lazy_pages = pages_read(large_snapshot, overlay, large_schema, scan_select, 10, limits(1000))?
  print f"lazy_scan_pages_read={lazy_pages} total_pages={large_snapshot.page_count}"
  assert lazy_pages > 0 and lazy_pages < large_snapshot.page_count / 2, "reading ten rows reads only the first pages"
  let seek_select = parse_select("SELECT id, payload FROM big WHERE id = 180")?
  let seek_pages = pages_read(large_snapshot, overlay, large_schema, seek_select, 10, limits(1000))?
  print f"rowid_seek_pages_read={seek_pages} total_pages={large_snapshot.page_count}"
  assert seek_pages > 0 and seek_pages <= 4, "rowid equality seek reads only the root-to-leaf path"
  let seek_connection = make_connection(snapshot_with_overlay(large_snapshot, overlay), large_schema, limits(1000), 0, 0, 0)
  let seek_rows = run_native(seek_connection, seek_select, [])
  assert seek_rows.ok and seek_rows.rows.len() == 1 and same_value(seek_rows.rows[0][0], value.SqlInt(180)), "rowid seek returns the matching row"
  let tight_bounds = limits(5)
  let tight_connection = make_connection(snapshot_with_overlay(large_snapshot, overlay), large_schema, tight_bounds, 0, 0, 0)
  let stream_select = parse_select("SELECT * FROM big")?
  let streamed = run_native(tight_connection, stream_select, [])
  assert streamed.ok and streamed.rows.len() >= 10, "plain scan streams beyond sort_rows"
  let ordered_select = parse_select("SELECT * FROM big ORDER BY id")?
  let ordered_outcome = run_native(tight_connection, ordered_select, [])
  var sort_refused = false
  if !ordered_outcome.ok {
    let err = ordered_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { sort_refused = true },
      else => {},
    }
  }
  assert sort_refused, "ORDER BY over limits.sort_rows fails ResourceLimit"
  print f"stream_plain_scan_rows={streamed.rows.len()} stream_sort_limit_refusal={sort_refused}"
  tally.comparisons += 3

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 1000 {
    print "CORE REFERENCE FAILED: fewer than 1000 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "CORE REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "CORE REFERENCE FAILED"
    exit 1
  }
  print "CORE REFERENCE PASSED"
  exit 0
}
