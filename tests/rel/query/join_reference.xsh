##! Reference comparison of the join executor with SQLite 3.54.1 over synthetic databases, views, inner/cross/left/right/full/NATURAL/USING/comma joins, table-valued json_each, fixed error and refusal cases, and seeded random joins including empty sides and NULL keys.

use src.contracts.ast
use src.contracts.connection
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.catalog.catalog
use src.rel.query.core as query
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Tally = {comparisons: Int, fixed_queries: Int, random_queries: Int, mismatches: Int, reported: Int, refusals: Int}
type DrawInt = {value: Int, state: Int}
type GenOut = {sql: Str, state: Int}
type RandJoin = {sql: Str, ordered: Bool, state: Int, uses_empty: Bool, uses_null: Bool}
type FixedCase = {sql: Str, parameters: List[value.Value], ordered: Bool}
type ErrorCase = {sql: Str, parameters: List[value.Value]}
type RefusalCase = {sql: Str, feature: Str}
type JoinTable = {name: Str, columns: List[Str], alias: Str}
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
  connection.Connection(mode: connection.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: bounds, foreign_keys: false, savepoints: [], last_rowid: last_rowid, changes: changes, total_changes: total_changes)
}


proc build_schema(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let statements: List[Str] = [
    "CREATE TABLE ja(id INTEGER, k TEXT COLLATE NOCASE, x TEXT, n INTEGER)",
    "INSERT INTO ja VALUES (1,'k1','a1',10),(2,'K2','a2',NULL),(3,NULL,NULL,0),(3,'k3','a3',-2),(NULL,'k1','an',5)",
    "CREATE TABLE jb(id INTEGER, k TEXT, y TEXT, n INTEGER)",
    "INSERT INTO jb VALUES (1,'k1','b1',2),(2,'k2','b2',3),(2,'k2','b2x',NULL),(4,NULL,NULL,4),(NULL,'K1','bn',6)",
    "CREATE TABLE jc(k TEXT COLLATE NOCASE, m TEXT, z INTEGER)",
    "INSERT INTO jc VALUES ('k1','c1',7),('K2','c2',NULL),(NULL,'c3',1),('k4','c4',0)",
    "CREATE TABLE jempty(a INTEGER, b TEXT)",
    "CREATE TABLE jmean(id INTEGER PRIMARY KEY, v REAL, t TEXT COLLATE RTRIM)",
    "INSERT INTO jmean VALUES (1,1.0,'x'),(2,NULL,'x '),(3,2.5,'y')",
    "CREATE TABLE jmix(x, v TEXT)",
    "INSERT INTO jmix VALUES (1,'l1'),(1.0,'l2'),('1','l3'),(NULL,'ln'),(2,'l4')",
    "CREATE TABLE jmix2(x, v TEXT)",
    "INSERT INTO jmix2 VALUES (1,'r1'),(1.0,'r2'),('1','r3'),(NULL,'rn'),(3,'r4')",
    "CREATE TABLE jonly(k TEXT)",
    "INSERT INTO jonly VALUES ('a'),('b'),(NULL)",
    "CREATE TABLE jonly2(k TEXT)",
    "INSERT INTO jonly2 VALUES ('a'),('b'),(NULL)",
    "CREATE TABLE jwr(k TEXT, v INTEGER, w TEXT, PRIMARY KEY(k, v)) WITHOUT ROWID",
    "INSERT INTO jwr VALUES ('a',1,NULL),('b',2,'x')",
    "CREATE TABLE jindexed(k INTEGER, v TEXT)",
    "INSERT INTO jindexed VALUES (1,'a'),(2,'b'),(2,'c'),(3,'d')",
    "CREATE INDEX jindexed_k ON jindexed(k)",
    "CREATE TABLE jtags(uid INTEGER, tag TEXT)",
    "INSERT INTO jtags VALUES (1,'x'),(1,'y'),(2,'x'),(NULL,'q')",
    "CREATE VIEW vj AS SELECT a.id AS aid, a.x AS ax, b.id AS bid, b.y AS by FROM ja AS a JOIN jb AS b USING(id)",
    "CREATE VIEW vjf AS SELECT a.id AS aid, b.id AS bid, a.k AS ak, b.k AS bk FROM ja AS a LEFT JOIN jb AS b ON b.id = a.id",
    "CREATE VIEW vjn AS SELECT id, k, x FROM ja WHERE n IS NOT NULL",
    "CREATE VIEW vw AS SELECT * FROM jonly JOIN jonly2 USING(k)",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  db.close()?
  Ok(())
}

pure order_all(width: Int) -> Str {
  var terms: List[Str] = []
  var index = 1
  while index <= width {
    terms += [f"{index} COLLATE BINARY"]
    index += 1
  }
  " ORDER BY " + terms.join(", ")
}

pure order_all_desc(width: Int) -> Str {
  var terms: List[Str] = []
  var index = 1
  while index <= width {
    let suffix = if index % 2 == 1 { " DESC" } else { "" }
    terms += [f"{index} COLLATE BINARY" + suffix]
    index += 1
  }
  " ORDER BY " + terms.join(", ")
}

pure join_strings(items: List[Str], separator: Str) -> Str {
  items.join(separator)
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

const JOIN_TABLE_POOL: List[Str] = ["ja", "jb", "jc", "jmean", "jtags", "jonly", "jonly2", "jempty", "jindexed", "ja"]

const JSON_ARGS: List[Str] = [
  "'[1,2,3]'", "'[]'", "'{}'", "'{\"a\":1,\"b\":[2,3]}'", "'null'", "'42'",
  "'\"x\"'", "'[{\"k\":1},2]'", "'true'", "'[1,1,2]'", "'{\"a\":null,\"b\":2}'",
  "'{\"a\":[7,8]}', '$.a'", "'[{\"x\":1}]', '$[0]'",
]

type JoinSource = {table: Str, columns: List[Str], alias: Str, kind: Str, arg: Str, correlated: Bool}
type DrawSource = {source: JoinSource, state: Int, is_empty: Bool, is_nullable: Bool}
type JsonDraw = {source: JoinSource, state: Int, is_empty: Bool, is_nullable: Bool}
type JoinStep = {sql: Str, state: Int}
type SelectDraw = {sql: Str, state: Int, width: Int, aliases: List[Str]}
type QueryDraft = {sql: Str, state: Int, uses_empty: Bool, uses_null: Bool}

pure table_columns(name: Str) -> List[Str] {
  if name == "ja" { return ["id", "k", "x", "n"] }
  if name == "jb" { return ["id", "k", "y", "n"] }
  if name == "jc" { return ["k", "m", "z"] }
  if name == "jmean" { return ["id", "v", "t"] }
  if name == "jtags" { return ["uid", "tag"] }
  if name == "jonly" { return ["k"] }
  if name == "jonly2" { return ["k"] }
  if name == "jindexed" { return ["k", "v"] }
  if name == "jempty" { return ["a", "b"] }
  []
}

pure table_is_nullable(name: Str) -> Bool {
  name != "jempty" and name != "jindexed"
}

pure json_columns() -> List[Str] {
  ["key", "value", "type", "atom", "id", "parent", "fullkey", "path", "rowid"]
}

pure real_columns(source: JoinSource) -> List[Str] {
  var out: List[Str] = []
  for column in source.columns {
    if column != "rowid" {
      out += [column]
    }
  }
  out
}

pure source_sql(source: JoinSource) -> Str {
  if source.kind == "json" {
    "json_each(" + source.arg + ") AS " + source.alias
  } else {
    source.table + " AS " + source.alias
  }
}

pure from_clause(sources: List[JoinSource]) -> Str {
  var parts: List[Str] = []
  for source in sources {
    parts += [source_sql(source)]
  }
  join_strings(parts, ", ")
}

proc draw_table_source(state_in: Int, alias: Str) -> DrawSource {
  let draw = draw_below(state_in, JOIN_TABLE_POOL.len())
  let name = JOIN_TABLE_POOL[draw.value]
  let source = JoinSource(table: name, columns: table_columns(name), alias: alias, kind: "table", arg: "", correlated: false)
  DrawSource(source: source, state: draw.state, is_empty: name == "jempty", is_nullable: table_is_nullable(name))
}

proc draw_json_source(state_in: Int, alias: Str, left_sources: List[JoinSource]) -> JsonDraw {
  var state = state_in
  var arg = ""
  var correlated = false
  let use_left = left_sources.len() > 0
  let mode = draw_below(state, 10)
  state = mode.state
  if use_left and mode.value < 4 {
    let pick_left = draw_below(state, left_sources.len())
    state = pick_left.state
    let left = left_sources[pick_left.value]
    let cols = real_columns(left)
    let pick_col = draw_below(state, cols.len())
    state = pick_col.state
    let column_name = cols[pick_col.value]
    arg = "CASE WHEN " + left.alias + "." + column_name + " IS NULL THEN '[1,2]' ELSE '[3,4,5]' END"
    correlated = true
  } else {
    let pick_arg = draw_below(state, JSON_ARGS.len())
    state = pick_arg.state
    arg = JSON_ARGS[pick_arg.value]
  }
  let source = JoinSource(table: "json_each", columns: json_columns(), alias: alias, kind: "json", arg: arg, correlated: correlated)
  JsonDraw(source: source, state: state, is_empty: false, is_nullable: true)
}

pure source_ref_sql(source: JoinSource) -> List[Str] {
  var refs: List[Str] = []
  for column in source.columns {
    refs += [source.alias + "." + column]
  }
  refs
}

pure all_refs(sources: List[JoinSource]) -> List[Str] {
  var refs: List[Str] = []
  for source in sources {
    refs = refs + source_ref_sql(source)
  }
  refs
}

pure pick_ref(state_in: Int, refs: List[Str]) -> GenOut {
  let draw = draw_below(state_in, refs.len())
  GenOut(sql: refs[draw.value], state: draw.state)
}

pure gen_join_atom(state_in: Int, refs: List[Str]) -> GenOut {
  let kind = draw_below(state_in, 6)
  var state = kind.state
  if kind.value < 3 and refs.len() > 0 {
    return pick_ref(state, refs)
  }
  if kind.value < 5 {
    let literal = pick(state, LITERALS)
    return GenOut(sql: literal.sql, state: literal.state)
  }
  let constant = pick(state, ["sqlite_version()", "abs(-3)", "char(65,66)", "date('2024-01-02')", "typeof(1)", "quote('a')"])
  GenOut(sql: constant.sql, state: constant.state)
}

pure gen_join_expr(state_in: Int, depth: Int, refs: List[Str]) -> GenOut {
  if depth <= 0 {
    return gen_join_atom(state_in, refs)
  }
  let shape = draw_below(state_in, 14)
  var state = shape.state
  if shape.value == 0 {
    return gen_join_atom(state, refs)
  }
  if shape.value == 1 {
    let op_draw = draw_below(state, 5)
    state = op_draw.state
    let ops: List[Str] = ["-", "+", "~", "NOT "]
    let inner = gen_join_expr(state, depth - 1, refs)
    state = inner.state
    if op_draw.value == 4 {
      return GenOut(sql: "(" + inner.sql + " IS NULL)", state: state)
    }
    return GenOut(sql: "(" + ops[op_draw.value] + " " + inner.sql + ")", state: state)
  }
  if shape.value == 2 {
    let op = pick(state, ["+", "-", "*", "/", "%", "||", "&", "|", "<<", ">>"])
    state = op.state
    let left = gen_join_expr(state, depth - 1, refs)
    state = left.state
    let right = gen_join_expr(state, depth - 1, refs)
    state = right.state
    return GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
  }
  if shape.value == 3 {
    let op = pick(state, ["=", "<>", "<", "<=", ">", ">=", "IS", "IS NOT"])
    state = op.state
    let left = gen_join_expr(state, depth - 1, refs)
    state = left.state
    let right = gen_join_expr(state, depth - 1, refs)
    state = right.state
    return GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
  }
  if shape.value == 4 {
    let op = pick(state, [" AND ", " OR "])
    state = op.state
    let left = gen_join_expr(state, depth - 1, refs)
    state = left.state
    let right = gen_join_expr(state, depth - 1, refs)
    state = right.state
    return GenOut(sql: "(" + left.sql + op.sql + right.sql + ")", state: state)
  }
  if shape.value == 5 {
    let subject = gen_join_expr(state, depth - 1, refs)
    state = subject.state
    let low = gen_join_expr(state, depth - 1, refs)
    state = low.state
    let high = gen_join_expr(state, depth - 1, refs)
    state = high.state
    return GenOut(sql: "(" + subject.sql + " BETWEEN " + low.sql + " AND " + high.sql + ")", state: state)
  }
  if shape.value == 6 {
    let subject = gen_join_expr(state, depth - 1, refs)
    state = subject.state
    let first = gen_join_expr(state, depth - 1, refs)
    state = first.state
    let second = gen_join_expr(state, depth - 1, refs)
    state = second.state
    return GenOut(sql: "(" + subject.sql + " IN (" + first.sql + ", " + second.sql + "))", state: state)
  }
  if shape.value == 7 {
    let condition = gen_join_expr(state, depth - 1, refs)
    state = condition.state
    let yes = gen_join_expr(state, depth - 1, refs)
    state = yes.state
    let no = gen_join_expr(state, depth - 1, refs)
    state = no.state
    return GenOut(sql: "(CASE WHEN " + condition.sql + " THEN " + yes.sql + " ELSE " + no.sql + " END)", state: state)
  }
  if shape.value == 8 {
    let target = gen_join_expr(state, depth - 1, refs)
    state = target.state
    let type_draw = draw_below(state, 6)
    state = type_draw.state
    let types: List[Str] = ["TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB", "VARCHAR(10)"]
    return GenOut(sql: "CAST(" + target.sql + " AS " + types[type_draw.value] + ")", state: state)
  }
  if shape.value == 9 {
    let target = gen_join_expr(state, depth - 1, refs)
    state = target.state
    let coll = pick(state, ["BINARY", "NOCASE", "RTRIM"])
    state = coll.state
    return GenOut(sql: "(" + target.sql + " COLLATE " + coll.sql + ")", state: state)
  }
  if shape.value == 10 {
    let target = gen_join_expr(state, depth - 1, refs)
    state = target.state
    let op = pick(state, [" LIKE ", " GLOB ", " NOT LIKE "])
    state = op.state
    let pattern = pick(state, ["'a%'", "'%b%'", "'K%'", "'?'"])
    state = pattern.state
    return GenOut(sql: "(" + target.sql + op.sql + pattern.sql + ")", state: state)
  }
  if shape.value == 11 {
    let target = gen_join_expr(state, depth - 1, refs)
    state = target.state
    let name = pick(state, ["abs", "length", "lower", "upper", "typeof", "quote", "hex", "trim"])
    state = name.state
    return GenOut(sql: name.sql + "(" + target.sql + ")", state: state)
  }
  if shape.value == 12 {
    let name = pick(state, ["nullif", "coalesce", "ifnull", "instr", "min", "max", "substr", "replace"])
    state = name.state
    let left = gen_join_expr(state, depth - 1, refs)
    state = left.state
    let right = gen_join_expr(state, depth - 1, refs)
    state = right.state
    return GenOut(sql: name.sql + "(" + left.sql + ", " + right.sql + ")", state: state)
  }
  let condition = gen_join_expr(state, depth - 1, refs)
  state = condition.state
  let yes = gen_join_expr(state, depth - 1, refs)
  state = yes.state
  let no = gen_join_expr(state, depth - 1, refs)
  state = no.state
  GenOut(sql: "iif(" + condition.sql + ", " + yes.sql + ", " + no.sql + ")", state: state)
}

type FromDraw = {sources: List[JoinSource], sql: Str, state: Int, uses_empty: Bool, uses_null: Bool}

pure gen_where_atom(state_in: Int, refs: List[Str]) -> GenOut {
  var state = state_in
  let shape = draw_below(state, 10)
  state = shape.state
  if shape.value == 0 or shape.value == 1 {
    let ref = pick_ref(state, refs)
    state = ref.state
    if shape.value == 0 { return GenOut(sql: "(" + ref.sql + " IS NULL)", state: state) }
    return GenOut(sql: "(" + ref.sql + " IS NOT NULL)", state: state)
  }
  if shape.value == 6 {
    let pick_constant = draw_below(state, 3)
    state = pick_constant.state
    if pick_constant.value == 0 { return GenOut(sql: "1", state: state) }
    if pick_constant.value == 1 { return GenOut(sql: "0", state: state) }
    return GenOut(sql: "NULL", state: state)
  }
  if shape.value == 7 {
    let ref = pick_ref(state, refs)
    state = ref.state
    let lit = pick(state, LITERALS)
    state = lit.state
    return GenOut(sql: "(NOT (" + ref.sql + " = " + lit.sql + "))", state: state)
  }
  if shape.value == 8 {
    let ref = pick_ref(state, refs)
    state = ref.state
    let low = pick(state, ["-1", "0", "1", "2", "'a'", "NULL"])
    state = low.state
    let high = pick(state, ["3", "5", "10", "'k'", "'z'", "NULL"])
    state = high.state
    return GenOut(sql: "(" + ref.sql + " BETWEEN " + low.sql + " AND " + high.sql + ")", state: state)
  }
  if shape.value == 9 {
    let ref = pick_ref(state, refs)
    state = ref.state
    let first = pick(state, LITERALS)
    state = first.state
    let second = pick(state, LITERALS)
    state = second.state
    return GenOut(sql: "(" + ref.sql + " IN (" + first.sql + ", " + second.sql + "))", state: state)
  }
  if shape.value == 2 or shape.value == 3 or shape.value == 4 {
    let ref = pick_ref(state, refs)
    state = ref.state
    let ops: List[Str] = ["=", "<>", "<", "<=", ">", ">="]
    let op_draw = draw_below(state, ops.len())
    state = op_draw.state
    let lit = pick(state, LITERALS)
    state = lit.state
    return GenOut(sql: "(" + ref.sql + " " + ops[op_draw.value] + " " + lit.sql + ")", state: state)
  }
  let left = pick_ref(state, refs)
  state = left.state
  let right = pick_ref(state, refs)
  state = right.state
  let op = pick(state, ["=", "<>", "<", ">", "IS", "IS NOT"])
  state = op.state
  GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
}

pure gen_join_where(state_in: Int, depth: Int, refs: List[Str]) -> GenOut {
  if depth <= 0 or refs.len() == 0 {
    return gen_where_atom(state_in, refs)
  }
  let shape = draw_below(state_in, 10)
  var state = shape.state
  if shape.value < 5 {
    return gen_where_atom(state, refs)
  }
  if shape.value == 5 {
    let inner = gen_join_where(state, depth - 1, refs)
    state = inner.state
    return GenOut(sql: "(NOT (" + inner.sql + "))", state: state)
  }
  if shape.value == 6 or shape.value == 7 {
    let left = gen_join_where(state, depth - 1, refs)
    state = left.state
    let right = gen_join_where(state, depth - 1, refs)
    state = right.state
    let op = if shape.value == 6 { " AND " } else { " OR " }
    return GenOut(sql: "(" + left.sql + op + right.sql + ")", state: state)
  }
  let ref = pick_ref(state, refs)
  state = ref.state
  if shape.value == 8 {
    let pattern = pick(state, ["'a%'", "'%1%'", "'k%'", "'K%'", "'*'", "'?'"])
    state = pattern.state
    return GenOut(sql: "(" + ref.sql + " LIKE " + pattern.sql + ")", state: state)
  }
  let pattern = pick(state, ["'*'", "'K*'", "'?'", "'a*'"])
  state = pattern.state
  GenOut(sql: "(" + ref.sql + " GLOB " + pattern.sql + ")", state: state)
}

pure pick_source_index(state_in: Int, sources: List[JoinSource]) -> DrawInt {
  draw_below(state_in, sources.len())
}

pure gen_condition_between(state_in: Int, left_sources: List[JoinSource], right_sources: List[JoinSource]) -> GenOut {
  var state = state_in
  let shape = draw_below(state, 16)
  state = shape.state
  let left_pick = pick_source_index(state, left_sources)
  state = left_pick.state
  let left_source = left_sources[left_pick.value]
  let left_cols = real_columns(left_source)
  let right_pick = pick_source_index(state, right_sources)
  state = right_pick.state
  let right_source = right_sources[right_pick.value]
  let right_cols = real_columns(right_source)
  let left_col_draw = draw_below(state, left_cols.len())
  state = left_col_draw.state
  let right_col_draw = draw_below(state, right_cols.len())
  state = right_col_draw.state
  let lref = left_source.alias + "." + left_cols[left_col_draw.value]
  let rref = right_source.alias + "." + right_cols[right_col_draw.value]
  if shape.value < 4 {
    return GenOut(sql: lref + " = " + rref, state: state)
  }
  if shape.value == 4 {
    return GenOut(sql: lref + " < " + rref, state: state)
  }
  if shape.value == 5 {
    return GenOut(sql: lref + " <= " + rref, state: state)
  }
  if shape.value == 6 {
    return GenOut(sql: lref + " > " + rref, state: state)
  }
  if shape.value == 7 {
    return GenOut(sql: lref + " >= " + rref, state: state)
  }
  if shape.value == 8 {
    return GenOut(sql: lref + " IS " + rref, state: state)
  }
  if shape.value == 9 {
    return GenOut(sql: lref + " <> " + rref, state: state)
  }
  if shape.value == 10 {
    let lit = pick(state, LITERALS)
    state = lit.state
    return GenOut(sql: lref + " = " + lit.sql, state: state)
  }
  if shape.value == 11 {
    return GenOut(sql: rref + " IS NULL", state: state)
  }
  if shape.value == 12 {
    return GenOut(sql: "(" + lref + " = " + rref + " OR " + lref + " IS NULL)", state: state)
  }
  if shape.value == 13 {
    return GenOut(sql: "(" + lref + " = " + rref + " AND " + rref + " IS NOT NULL)", state: state)
  }
  if shape.value == 14 {
    return GenOut(sql: "abs(" + lref + ") = " + rref, state: state)
  }
  if shape.value == 15 {
    let constant = draw_below(state, 2)
    state = constant.state
    if constant.value == 0 { return GenOut(sql: "1", state: state) }
    return GenOut(sql: "0", state: state)
  }
  GenOut(sql: "CAST(" + lref + " AS TEXT) = CAST(" + rref + " AS TEXT)", state: state)
}

pure column_in_left(name: Str, left_sources: List[JoinSource]) -> Bool {
  for source in left_sources {
    for column in real_columns(source) {
      if column == name { return true }
    }
  }
  false
}

pure common_column(left_sources: List[JoinSource], right: JoinSource) -> Str {
  for column in real_columns(right) {
    if column_in_left(column, left_sources) {
      return column
    }
  }
  ""
}

proc gen_join_step(state_in: Int, left_sources: List[JoinSource], right: JoinSource) -> JoinStep {
  var state = state_in
  let roll = draw_below(state, 100)
  state = roll.state
  if right.kind == "json" {
    if roll.value < 25 {
      let cond = gen_condition_between(state, left_sources, [right])
      return JoinStep(sql: " JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
    }
    if roll.value < 40 {
      return JoinStep(sql: " JOIN " + source_sql(right), state: state)
    }
    if roll.value < 55 {
      return JoinStep(sql: " CROSS JOIN " + source_sql(right), state: state)
    }
    if roll.value < 65 {
      return JoinStep(sql: ", " + source_sql(right), state: state)
    }
    if roll.value < 85 {
      let cond = gen_condition_between(state, left_sources, [right])
      return JoinStep(sql: " LEFT JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
    }
    if roll.value < 90 {
      return JoinStep(sql: " LEFT JOIN " + source_sql(right) + " ON 0", state: state)
    }
    if roll.value < 95 {
      return JoinStep(sql: " JOIN " + source_sql(right) + " ON 1", state: state)
    }
    return JoinStep(sql: " LEFT JOIN " + source_sql(right), state: state)
  }
  if roll.value < 22 {
    let cond = gen_condition_between(state, left_sources, [right])
    return JoinStep(sql: " JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
  }
  if roll.value < 34 {
    return JoinStep(sql: " CROSS JOIN " + source_sql(right), state: state)
  }
  if roll.value < 44 {
    return JoinStep(sql: " JOIN " + source_sql(right), state: state)
  }
  if roll.value < 50 {
    return JoinStep(sql: ", " + source_sql(right), state: state)
  }
  if roll.value < 60 {
    let cond = gen_condition_between(state, left_sources, [right])
    return JoinStep(sql: " LEFT JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
  }
  if roll.value < 68 {
    let cond = gen_condition_between(state, left_sources, [right])
    return JoinStep(sql: " RIGHT JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
  }
  if roll.value < 76 {
    let cond = gen_condition_between(state, left_sources, [right])
    return JoinStep(sql: " FULL JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
  }
  if roll.value < 81 {
    let constant = draw_below(state, 2)
    state = constant.state
    let value = if constant.value == 0 { "0" } else { "1" }
    return JoinStep(sql: " LEFT JOIN " + source_sql(right) + " ON " + value, state: state)
  }
  if roll.value < 85 {
    return JoinStep(sql: " NATURAL JOIN " + source_sql(right), state: state)
  }
  if roll.value < 87 {
    return JoinStep(sql: " NATURAL LEFT JOIN " + source_sql(right), state: state)
  }
  if roll.value < 89 {
    return JoinStep(sql: " NATURAL RIGHT JOIN " + source_sql(right), state: state)
  }
  if roll.value < 91 {
    return JoinStep(sql: " NATURAL FULL JOIN " + source_sql(right), state: state)
  }
  if roll.value < 93 {
    return JoinStep(sql: " NATURAL CROSS JOIN " + source_sql(right), state: state)
  }
  let common = common_column(left_sources, right)
  if roll.value < 97 and common != "" {
    let kinds = ["JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN"]
    let kind_draw = draw_below(state, kinds.len())
    return JoinStep(sql: " " + kinds[kind_draw.value] + " " + source_sql(right) + " USING(" + common + ")", state: kind_draw.state)
  }
  let cond = gen_condition_between(state, left_sources, [right])
  JoinStep(sql: " JOIN " + source_sql(right) + " ON " + cond.sql, state: cond.state)
}

proc gen_from_two(state_in: Int, json_mode: Bool, self_mode: Bool) -> FromDraw {
  var state = state_in
  if json_mode {
    let side = draw_below(state, 2)
    state = side.state
    if side.value == 0 {
      let left = draw_table_source(state, "t0")
      state = left.state
      let jd = draw_json_source(state, "t1", [left.source])
      state = jd.state
      let step = gen_join_step(state, [left.source], jd.source)
      state = step.state
      let sources = [left.source, jd.source]
      return FromDraw(sources: sources, sql: source_sql(left.source) + step.sql, state: state, uses_empty: left.is_empty, uses_null: left.is_nullable or jd.is_nullable)
    }
    let jd = draw_json_source(state, "t0", [])
    state = jd.state
    let right = draw_table_source(state, "t1")
    state = right.state
    let step = gen_join_step(state, [jd.source], right.source)
    state = step.state
    let sources = [jd.source, right.source]
    return FromDraw(sources: sources, sql: source_sql(jd.source) + step.sql, state: state, uses_empty: right.is_empty, uses_null: right.is_nullable or jd.is_nullable)
  }
  let left = draw_table_source(state, "t0")
  state = left.state
  if self_mode {
    let right = draw_table_source(state, "t1")
    state = right.state
    let second = JoinSource(table: left.source.table, columns: left.source.columns, alias: "t1", kind: "table", arg: "", correlated: false)
    let step = gen_join_step(state, [left.source], second)
    state = step.state
    let sources = [left.source, second]
    return FromDraw(sources: sources, sql: source_sql(left.source) + step.sql, state: state, uses_empty: left.is_empty, uses_null: left.is_nullable)
  }
  let right = draw_table_source(state, "t1")
  state = right.state
  let step = gen_join_step(state, [left.source], right.source)
  state = step.state
  let sources = [left.source, right.source]
  return FromDraw(sources: sources, sql: source_sql(left.source) + step.sql, state: state, uses_empty: left.is_empty or right.is_empty, uses_null: left.is_nullable or right.is_nullable)
}

proc gen_from_three_left(state_in: Int) -> FromDraw {
  var state = state_in
  let s0 = draw_table_source(state, "t0")
  state = s0.state
  let s1 = draw_table_source(state, "t1")
  state = s1.state
  let step1 = gen_join_step(state, [s0.source], s1.source)
  state = step1.state
  let s2 = draw_table_source(state, "t2")
  state = s2.state
  let step2 = gen_join_step(state, [s0.source, s1.source], s2.source)
  state = step2.state
  let sources = [s0.source, s1.source, s2.source]
  return FromDraw(sources: sources, sql: source_sql(s0.source) + step1.sql + step2.sql, state: state, uses_empty: s0.is_empty or s1.is_empty or s2.is_empty, uses_null: s0.is_nullable or s1.is_nullable or s2.is_nullable)
}

proc gen_from_three_nested(state_in: Int) -> FromDraw {
  var state = state_in
  let s0 = draw_table_source(state, "t0")
  state = s0.state
  let s1 = draw_table_source(state, "t1")
  state = s1.state
  let s2 = draw_table_source(state, "t2")
  state = s2.state
  let inner_roll = draw_below(state, 10)
  state = inner_roll.state
  var inner_sql = ""
  var inner_op = " JOIN "
  var inner_cons = ""
  if inner_roll.value < 5 {
    let cond = gen_condition_between(state, [s1.source], [s2.source])
    state = cond.state
    inner_sql = "(" + source_sql(s1.source) + " JOIN " + source_sql(s2.source) + " ON " + cond.sql + ")"
  } else if inner_roll.value < 7 {
    inner_sql = "(" + source_sql(s1.source) + " CROSS JOIN " + source_sql(s2.source) + ")"
  } else if inner_roll.value < 9 {
    inner_sql = "(" + source_sql(s1.source) + " JOIN " + source_sql(s2.source) + ")"
  } else {
    let cond = gen_condition_between(state, [s1.source], [s2.source])
    state = cond.state
    inner_sql = "(" + source_sql(s1.source) + " LEFT JOIN " + source_sql(s2.source) + " ON " + cond.sql + ")"
  }
  let outer_roll = draw_below(state, 100)
  state = outer_roll.state
  var outer_tail = ""
  if outer_roll.value < 20 {
    let cond = gen_condition_between(state, [s0.source], [s1.source, s2.source])
    state = cond.state
    outer_tail = " JOIN " + inner_sql + " ON " + cond.sql
  } else if outer_roll.value < 32 {
    outer_tail = " CROSS JOIN " + inner_sql
  } else if outer_roll.value < 44 {
    outer_tail = " JOIN " + inner_sql
  } else if outer_roll.value < 50 {
    outer_tail = ", " + inner_sql
  } else if outer_roll.value < 66 {
    let cond = gen_condition_between(state, [s0.source], [s1.source, s2.source])
    state = cond.state
    outer_tail = " LEFT JOIN " + inner_sql + " ON " + cond.sql
  } else if outer_roll.value < 78 {
    let cond = gen_condition_between(state, [s0.source], [s1.source, s2.source])
    state = cond.state
    outer_tail = " RIGHT JOIN " + inner_sql + " ON " + cond.sql
  } else if outer_roll.value < 90 {
    let cond = gen_condition_between(state, [s0.source], [s1.source, s2.source])
    state = cond.state
    outer_tail = " FULL JOIN " + inner_sql + " ON " + cond.sql
  } else {
    var common = ""
    for column in real_columns(s1.source) {
      if common == "" and column_in_left(column, [s0.source]) { common = column }
    }
    for column in real_columns(s2.source) {
      if common == "" and column_in_left(column, [s0.source]) { common = column }
    }
    if common != "" {
      outer_tail = " JOIN " + inner_sql + " USING(" + common + ")"
    } else {
      let cond = gen_condition_between(state, [s0.source], [s1.source, s2.source])
      state = cond.state
      outer_tail = " JOIN " + inner_sql + " ON " + cond.sql
    }
  }
  let sources = [s0.source, s1.source, s2.source]
  return FromDraw(sources: sources, sql: source_sql(s0.source) + outer_tail, state: state, uses_empty: s0.is_empty or s1.is_empty or s2.is_empty, uses_null: s0.is_nullable or s1.is_nullable or s2.is_nullable)
}

proc gen_select_draw(state_in: Int, sources: List[JoinSource], ordered: Bool) -> SelectDraw {
  var state = state_in
  let refs = all_refs(sources)
  if !ordered {
    let star = draw_below(state, 10)
    state = star.state
    if star.value < 4 {
      return SelectDraw(sql: "*", state: state, width: 0, aliases: [])
    }
    if star.value < 6 {
      let source_draw = draw_below(state, sources.len())
      state = source_draw.state
      return SelectDraw(sql: sources[source_draw.value].alias + ".*", state: state, width: 0, aliases: [])
    }
  }
  let count_draw = draw_below(state, 4)
  state = count_draw.state
  let count = count_draw.value + 1
  var items: List[Str] = []
  var aliases: List[Str] = []
  var index = 0
  while index < count {
    let choose = draw_below(state, 10)
    state = choose.state
    var item = ""
    if ordered or choose.value < 6 {
      let ref = pick_ref(state, refs)
      state = ref.state
      item = ref.sql
    } else {
      let depth_draw = draw_below(state, 2)
      state = depth_draw.state
      let expr = gen_join_expr(state, 1 + depth_draw.value, refs)
      state = expr.state
      let alias = f"c{index}"
      item = expr.sql + " AS " + alias
      aliases += [alias]
    }
    items += [item]
    index += 1
  }
  SelectDraw(sql: items.join(", "), state: state, width: count, aliases: aliases)
}

pure gen_order_terms(state_in: Int, width: Int) -> GenOut {
  var state = state_in
  var terms: List[Str] = []
  var position = 1
  while position <= width {
    let dir_draw = draw_below(state, 3)
    state = dir_draw.state
    let null_draw = draw_below(state, 3)
    state = null_draw.state
    var term = f"{position} COLLATE BINARY"
    if dir_draw.value == 1 { term = term + " DESC" }
    if null_draw.value == 1 { term = term + " NULLS FIRST" }
    if null_draw.value == 2 { term = term + " NULLS LAST" }
    terms += [term]
    position += 1
  }
  GenOut(sql: " ORDER BY " + terms.join(", "), state: state)
}

pure gen_limit_sql(state_in: Int) -> GenOut {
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

proc gen_join_query(state_in: Int) -> RandJoin {
  var state = state_in
  let ordered_draw = draw_below(state, 10)
  state = ordered_draw.state
  let ordered = ordered_draw.value < 4
  let shape = draw_below(state, 100)
  state = shape.state
  var from_draw = FromDraw(sources: [], sql: "", state: state, uses_empty: false, uses_null: false)
  if shape.value < 30 {
    from_draw = gen_from_two(state, false, false)
  } else if shape.value < 50 {
    from_draw = gen_from_three_left(state)
  } else if shape.value < 60 {
    from_draw = gen_from_three_nested(state)
  } else if shape.value < 68 {
    from_draw = gen_from_two(state, false, true)
  } else {
    from_draw = gen_from_two(state, true, false)
  }
  state = from_draw.state
  let selected = gen_select_draw(state, from_draw.sources, ordered)
  state = selected.state
  let distinct_draw = draw_below(state, 5)
  state = distinct_draw.state
  var sql = "SELECT "
  if distinct_draw.value == 0 { sql = sql + "DISTINCT " }
  sql = sql + selected.sql + " FROM " + from_draw.sql
  let refs = all_refs(from_draw.sources)
  let where_draw = draw_below(state, 10)
  state = where_draw.state
  if where_draw.value < 6 {
    let condition = gen_join_where(state, 2, refs)
    state = condition.state
    sql = sql + " WHERE " + condition.sql
  }
  if ordered {
    let order = gen_order_terms(state, selected.width)
    state = order.state
    sql = sql + order.sql
    let limit_draw = draw_below(state, 10)
    state = limit_draw.state
    if limit_draw.value < 4 {
      let limit = gen_limit_sql(state)
      state = limit.state
      sql = sql + limit.sql
    }
  }
  RandJoin(sql: sql, ordered: ordered, state: state, uses_empty: from_draw.uses_empty, uses_null: from_draw.uses_null)
}


pure oc(sql: Str, width: Int) -> FixedCase {
  FixedCase(sql: sql + order_all(width), parameters: [], ordered: true)
}

pure oct(sql: Str, width: Int, tail: Str) -> FixedCase {
  FixedCase(sql: sql + order_all(width) + tail, parameters: [], ordered: true)
}

pure fc(sql: Str) -> FixedCase {
  FixedCase(sql: sql, parameters: [], ordered: false)
}

proc main() {
  let base = p".work/tmp"
  let _ = base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let root_path = root.host_path()?
  let main_path = root_path / "joins.db"
  build_schema(main_path)?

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
    oc("SELECT * FROM ja JOIN jb ON ja.id = jb.id", 8),
    oc("SELECT * FROM ja INNER JOIN jb ON ja.id = jb.id", 8),
    oc("SELECT * FROM ja JOIN jb ON ja.id = jb.id AND jb.n IS NOT NULL", 8),
    oc("SELECT * FROM ja JOIN jb ON ja.id < jb.id", 8),
    oc("SELECT * FROM ja JOIN jb ON 0", 8),
    oc("SELECT * FROM ja JOIN jb ON 1", 8),
    oc("SELECT * FROM ja CROSS JOIN jb", 8),
    oc("SELECT * FROM ja, jb", 8),
    oc("SELECT * FROM ja JOIN jb", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON ja.id = jb.id", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON ja.id < jb.id", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON 0", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON 1", 8),
    oc("SELECT * FROM ja RIGHT JOIN jb ON ja.id = jb.id", 8),
    oc("SELECT * FROM ja RIGHT JOIN jb ON ja.id < jb.id", 8),
    oc("SELECT * FROM ja RIGHT JOIN jb ON 0", 8),
    oc("SELECT * FROM ja RIGHT JOIN jb ON 1", 8),
    oc("SELECT * FROM ja FULL JOIN jb ON ja.id = jb.id", 8),
    oc("SELECT * FROM ja FULL JOIN jb ON ja.id < jb.id", 8),
    oc("SELECT * FROM ja FULL JOIN jb ON 0", 8),
    oc("SELECT * FROM ja FULL JOIN jb ON 1", 8),
    oc("SELECT * FROM ja JOIN jb ON ja.id IS jb.id", 8),
    oc("SELECT * FROM ja JOIN jb ON ja.id = jb.id OR ja.x IS NULL", 8),
    oc("SELECT * FROM ja JOIN jb ON abs(ja.id) = jb.id", 8),
    oc("SELECT * FROM ja JOIN jb ON length(ja.x) = jb.n", 8),
    oc("SELECT * FROM ja JOIN jc ON ja.k = jc.k", 7),
    oc("SELECT * FROM ja LEFT JOIN jc ON ja.k = jc.k", 7),
    oc("SELECT * FROM ja RIGHT JOIN jc ON ja.k = jc.k", 7),
    oc("SELECT * FROM ja FULL JOIN jc ON ja.k = jc.k", 7),
    oc("SELECT * FROM ja JOIN jb ON ja.k = jb.k", 8),
    oc("SELECT * FROM ja JOIN jb ON ja.k = jb.k COLLATE NOCASE", 8),
    oc("SELECT ja.id, jb.id, ja.x, jb.y FROM ja LEFT JOIN jb ON jb.id = ja.id", 4),
    oc("SELECT ja.id, jb.id, ja.x, jb.y FROM ja RIGHT JOIN jb ON jb.id = ja.id", 4),
    oc("SELECT * FROM ja AS a JOIN jb AS b ON b.id = a.id", 8),
    oc("SELECT a.id, b.id, a.x, b.x FROM ja AS a JOIN ja AS b ON a.id = b.id AND a.x IS NOT b.x", 4),
    oc("SELECT a.*, b.k FROM ja AS a LEFT JOIN ja AS b ON b.id = a.id AND b.x <> a.x", 5),
    oc("SELECT * FROM ja AS p CROSS JOIN jb AS q", 8),
    oc("SELECT a.id, b.id FROM ja AS a LEFT JOIN ja AS b ON b.n = a.n AND b.id <> a.id", 2),
    oc("SELECT * FROM ja JOIN jb USING(id)", 7),
    oc("SELECT * FROM ja LEFT JOIN jb USING(id)", 7),
    oc("SELECT * FROM ja RIGHT JOIN jb USING(id)", 7),
    oc("SELECT * FROM ja FULL JOIN jb USING(id)", 7),
    oc("SELECT * FROM ja JOIN jb USING(k)", 7),
    oc("SELECT * FROM ja LEFT JOIN jb USING(k)", 7),
    oc("SELECT * FROM ja RIGHT JOIN jb USING(k)", 7),
    oc("SELECT * FROM ja FULL JOIN jb USING(k)", 7),
    oc("SELECT * FROM ja JOIN jb USING(id, k)", 6),
    oc("SELECT * FROM ja JOIN jb USING(k, id)", 6),
    oc("SELECT * FROM ja JOIN jb USING(id, id)", 7),
    oc("SELECT * FROM ja JOIN jb USING(K)", 7),
    oc("SELECT * FROM ja NATURAL JOIN jb", 6),
    oc("SELECT * FROM ja NATURAL LEFT JOIN jb", 6),
    oc("SELECT * FROM ja NATURAL RIGHT JOIN jb", 6),
    oc("SELECT * FROM ja NATURAL FULL JOIN jb", 6),
    oc("SELECT * FROM ja NATURAL CROSS JOIN jb", 6),
    oc("SELECT * FROM ja CROSS JOIN jb USING(id)", 7),
    oc("SELECT * FROM ja NATURAL JOIN ja", 4),
    oc("SELECT * FROM ja NATURAL JOIN jb AS q", 6),
    oc("SELECT * FROM ja AS p NATURAL JOIN jb AS q", 6),
    oc("SELECT * FROM jmean NATURAL JOIN jc", 6),
    oc("SELECT * FROM jmean NATURAL LEFT JOIN jc", 6),
    oc("SELECT * FROM jmean NATURAL RIGHT JOIN jc", 6),
    oc("SELECT * FROM jmean NATURAL FULL JOIN jc", 6),
    oc("SELECT * FROM jmean NATURAL JOIN jempty", 5),
    oc("SELECT * FROM jmean NATURAL LEFT JOIN jempty", 5),
    oc("SELECT * FROM jempty NATURAL RIGHT JOIN jmean", 5),
    oc("SELECT * FROM jempty NATURAL FULL JOIN jmean", 5),
    oc("SELECT * FROM jempty NATURAL JOIN ja", 6),
    oc("SELECT * FROM jempty NATURAL LEFT JOIN ja", 6),
    oc("SELECT * FROM jonly JOIN jonly2 USING(k)", 1),
    oc("SELECT * FROM jonly FULL JOIN jonly2 USING(k)", 1),
    oc("SELECT * FROM jonly NATURAL JOIN jonly2", 1),
    oc("SELECT * FROM jmix JOIN jmix2 USING(x)", 3),
    oc("SELECT * FROM jmix LEFT JOIN jmix2 USING(x)", 3),
    oc("SELECT * FROM jmix RIGHT JOIN jmix2 USING(x)", 3),
    oc("SELECT * FROM jmix FULL JOIN jmix2 USING(x)", 3),
    oc("SELECT x, typeof(x), l.v, r.v FROM jmix AS l FULL JOIN jmix2 AS r USING(x)", 4),
    oc("SELECT l.x, r.x, typeof(l.x), typeof(r.x), l.v, r.v FROM jmix AS l FULL JOIN jmix2 AS r USING(x)", 6),
    oc("SELECT * FROM (ja JOIN jb USING(id)) JOIN jc USING(k)", 9),
    oc("SELECT * FROM ja JOIN jb USING(id) JOIN jc USING(k)", 9),
    oc("SELECT * FROM ja JOIN jb USING(id) NATURAL JOIN jc", 9),
    oc("SELECT * FROM ja NATURAL JOIN (jb JOIN jc USING(k))", 7),
    oc("SELECT * FROM (ja LEFT JOIN jb ON ja.id = jb.id) RIGHT JOIN jc ON jb.id = jc.z", 9),
    oc("SELECT * FROM ja RIGHT JOIN (jb RIGHT JOIN jc ON jb.id = jc.z) ON ja.id = jb.id", 9),
    oc("SELECT * FROM ja LEFT JOIN (jb JOIN jc ON jb.id = jc.z) ON ja.id = jb.id", 9),
    oc("SELECT * FROM ja FULL JOIN (jb FULL JOIN jc ON jb.id = jc.z) ON ja.id = jb.id", 9),
    oc("SELECT * FROM ja JOIN (jb JOIN jc USING(k)) ON 1", 10),
    oc("SELECT jb.k, jc.k FROM ja JOIN (jb JOIN jc USING(k)) ON 1", 2),
    oc("SELECT jc.k FROM ja JOIN (jb JOIN jc USING(k)) ON 1", 1),
    oc("SELECT * FROM ja JOIN (jb JOIN jc ON jb.id = jc.z) ON 1", 11),
    oc("SELECT jc.k FROM ja JOIN (jb JOIN jc ON jb.id = jc.z) ON 1", 1),
    oc("SELECT * FROM (ja JOIN jb ON 1) NATURAL JOIN jc", 10),
    oc("SELECT * FROM (ja JOIN jb ON 1) JOIN jc USING(k)", 10),
    oc("SELECT * FROM (ja JOIN jb ON 1) LEFT JOIN jc USING(k)", 10),
    oc("SELECT x FROM ja JOIN jb ON 1", 1),
    oc("SELECT * FROM vj JOIN jb ON 1 WHERE id = 1", 8),
    oc("SELECT ja.* FROM ja FULL JOIN jb USING(id)", 4),
    oc("SELECT jb.* FROM ja FULL JOIN jb USING(id)", 4),
    oc("SELECT ja.* FROM ja RIGHT JOIN jb USING(id)", 4),
    oc("SELECT jb.* FROM ja LEFT JOIN jb USING(id)", 4),
    oc("SELECT ja.*, jb.* FROM ja JOIN jb USING(id)", 8),
    oc("SELECT id, x, y FROM ja JOIN jb USING(id)", 3),
    oc("SELECT ja.id, jb.id, typeof(ja.id), typeof(jb.id) FROM ja FULL JOIN jb USING(id)", 4),
    oc("SELECT id, typeof(id) FROM ja FULL JOIN jb USING(id)", 2),
    oc("SELECT id, typeof(id) FROM ja RIGHT JOIN jb USING(id)", 2),
    oc("SELECT id, typeof(id) FROM ja LEFT JOIN jb USING(id)", 2),
    oc("SELECT * FROM ja AS p JOIN jc AS p USING(k)", 6),
    oc("SELECT * FROM jempty JOIN ja ON jempty.a = ja.id", 6),
    oc("SELECT * FROM jempty JOIN ja ON 1", 6),
    oc("SELECT * FROM jempty LEFT JOIN ja ON jempty.a = ja.id", 6),
    oc("SELECT * FROM jempty LEFT JOIN ja ON 1", 6),
    oc("SELECT * FROM ja LEFT JOIN jempty ON ja.id = jempty.a", 6),
    oc("SELECT * FROM ja LEFT JOIN jempty ON 1", 6),
    oc("SELECT * FROM ja RIGHT JOIN jempty ON ja.id = jempty.a", 6),
    oc("SELECT * FROM ja RIGHT JOIN jempty ON 1", 6),
    oc("SELECT * FROM ja FULL JOIN jempty ON ja.id = jempty.a", 6),
    oc("SELECT * FROM ja FULL JOIN jempty ON 1", 6),
    oc("SELECT * FROM jempty FULL JOIN ja ON ja.id = jempty.a", 6),
    oc("SELECT * FROM jempty RIGHT JOIN ja ON ja.id = jempty.a", 6),
    oc("SELECT * FROM jempty CROSS JOIN ja", 6),
    oc("SELECT * FROM jempty FULL JOIN jempty AS e2 ON 1", 4),
    oc("SELECT * FROM jempty NATURAL RIGHT JOIN ja", 6),
    oc("SELECT * FROM jempty NATURAL FULL JOIN ja", 6),
    oc("SELECT ja.rowid, jb.rowid FROM ja JOIN jb ON ja.id = jb.id", 2),
    oc("SELECT ja.rowid, ja.id, jb.rowid, jb.id FROM ja LEFT JOIN jb ON ja.id = jb.id", 4),
    oc("SELECT a.rowid, b.rowid FROM ja AS a JOIN ja AS b ON a.n = b.n AND a.id IS b.id", 2),
    oc("SELECT * FROM jwr JOIN ja ON jwr.v = ja.id", 7),
    oc("SELECT * FROM ja JOIN jindexed ON ja.id = jindexed.k", 8),
    oc("SELECT * FROM ja JOIN jindexed NOT INDEXED ON ja.id = jindexed.k", 8),
    oc("SELECT * FROM jindexed INDEXED BY jindexed_k JOIN ja ON jindexed.k = ja.id", 8),
    oc("SELECT ja.id, jindexed.v FROM jindexed JOIN ja ON jindexed.k = ja.id", 2),
    oc("SELECT * FROM sqlite_schema AS s JOIN ja ON s.name = 'ja'", 9),
    oc("SELECT s.name, ja.id FROM sqlite_schema AS s JOIN ja ON s.name = 'ja'", 2),
    oc("SELECT * FROM vj", 4),
    oc("SELECT * FROM vjf", 4),
    oc("SELECT * FROM vjn", 3),
    oc("SELECT * FROM vw", 1),
    oc("SELECT * FROM vj JOIN jc ON vj.aid = jc.z", 7),
    oc("SELECT * FROM vj JOIN jb ON vj.aid = jb.id", 8),
    oc("SELECT * FROM vjn JOIN jb ON vjn.id = jb.id", 7),
    oc("SELECT vj.aid, jc.m FROM vj LEFT JOIN jc ON vj.aid = jc.z", 2),
    oc("SELECT * FROM ja JOIN jb ON ja.id = jb.id WHERE ja.id > 0", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON ja.id = jb.id WHERE jb.id IS NULL", 8),
    oc("SELECT * FROM ja LEFT JOIN jb ON ja.id = jb.id WHERE jb.id IS NOT NULL", 8),
    oc("SELECT * FROM ja FULL JOIN jb USING(id) WHERE id IS NOT NULL", 7),
    oc("SELECT * FROM ja FULL JOIN jb USING(id) WHERE ja.id IS NULL", 7),
    oc("SELECT * FROM ja JOIN jb USING(id) WHERE id > 1", 7),
    oc("SELECT * FROM ja JOIN jb USING(k) WHERE k = 'k1'", 7),
    oc("SELECT * FROM ja JOIN jb USING(id) WHERE jb.y <> 'b2'", 7),
    oc("SELECT DISTINCT ja.k FROM ja JOIN jb USING(id)", 1),
    oc("SELECT DISTINCT id FROM ja FULL JOIN jb USING(id)", 1),
    oct("SELECT * FROM ja JOIN jb ON ja.id = jb.id", 8, " LIMIT 3 OFFSET 1"),
    oct("SELECT * FROM ja FULL JOIN jb USING(id)", 7, " LIMIT 4 OFFSET 1"),
    oct("SELECT * FROM ja LEFT JOIN jb USING(id)", 7, " LIMIT 2"),
    FixedCase(sql: "SELECT ja.id FROM ja JOIN jb ON ja.id = jb.id ORDER BY 1 LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT ja.id FROM ja JOIN jb ON ja.id = jb.id ORDER BY 1 COLLATE BINARY DESC NULLS LAST LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY id, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY id DESC, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY ja.id, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY (id), 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY \"id\", 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY id COLLATE BINARY, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT ja.x AS id FROM ja JOIN jb ON 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT ja.id AS x, jb.id FROM ja JOIN jb ON 1 ORDER BY x, 2 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT ja.id AS id, jb.id FROM ja JOIN jb ON 1 ORDER BY id, 2 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b.* FROM ja JOIN jb AS b ON 1 ORDER BY id, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT ja.*, jb.* FROM ja JOIN jb ON 1 ORDER BY id, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY, 8 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb USING(id) ORDER BY id, 2 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM ja JOIN jb USING(id) ORDER BY x, 1 COLLATE BINARY, 3 COLLATE BINARY, 4 COLLATE BINARY, 5 COLLATE BINARY, 6 COLLATE BINARY, 7 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM ja JOIN jb USING(id) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT ja.id, jb.id FROM ja JOIN jb ON 1 ORDER BY ja.id, jb.id, ja.k COLLATE BINARY, ja.x COLLATE BINARY, ja.n, jb.k COLLATE BINARY, jb.y COLLATE BINARY, jb.n", parameters: [], ordered: true),
    oc("SELECT * FROM json_each('[10,null,\"x\",true,{\"k\":1}]')", 8),
    oc("SELECT * FROM json_each('{\"a\":1,\"b\":[2,3]}')", 8),
    oc("SELECT * FROM json_each('{\"a\":1,\"b\":[2,3]}', '$.b')", 8),
    oc("SELECT j.key, j.value, j.type, j.atom, j.id, j.parent, j.fullkey, j.path, j.rowid FROM json_each('{\"a\":1,\"b\":[2,3]}') AS j", 9),
    oc("SELECT * FROM json_each('[]')", 8),
    oc("SELECT * FROM json_each('{}')", 8),
    oc("SELECT * FROM json_each(NULL)", 8),
    oc("SELECT * FROM json_each()", 8),
    oc("SELECT 1 FROM json_each()", 1),
    oc("SELECT * FROM json_each('{\"a\":1}', NULL)", 8),
    oc("SELECT * FROM json_each('{\"a\":1}', '$.missing')", 8),
    oc("SELECT * FROM json_each('42')", 8),
    oc("SELECT rowid, key FROM json_each('[10,20]')", 2),
    oc("SELECT j.key, j.value, j.type, j.atom, j.id, j.parent, j.fullkey, j.path, j.rowid FROM json_each('[9223372036854775807,-9223372036854775808,1e308,\"😀\"]') AS j", 9),
    oc("SELECT j.key, j.value, j.type, j.atom, j.id, j.parent, j.fullkey, j.path, j.rowid FROM json_each('[1.5,2.0,1e2]') AS j", 9),
    oc("SELECT json_each.key, json_each.value FROM json_each('[1,2]')", 2),
    oc("SELECT main.json_each.key FROM main.json_each('{\"a\":1}')", 1),
    oc("SELECT * FROM other.json_each('[1,2]')", 8),
    oc("SELECT j.* FROM json_each('[1]') AS j", 8),
    oc("SELECT * FROM json_each('[1,1,2]')", 8),
    oc("SELECT * FROM ja JOIN json_each('[1,2]') j ON j.value = ja.id", 12),
    oc("SELECT ja.id, j.value, j.type, j.fullkey FROM ja JOIN json_each('[1,2,3]') AS j ON j.value = ja.id", 4),
    oc("SELECT * FROM ja LEFT JOIN json_each('[1]') AS j ON j.value = ja.id", 12),
    oc("SELECT * FROM ja RIGHT JOIN json_each('[1,2,99]') AS j ON j.value = ja.id", 12),
    oc("SELECT * FROM ja FULL JOIN json_each('[1,99]') AS j ON j.value = ja.id", 12),
    oc("SELECT * FROM jempty JOIN json_each('[1]') j ON j.value = jempty.a", 10),
    oc("SELECT * FROM jempty LEFT JOIN json_each('[1,2]') j ON j.value = jempty.a", 10),
    oc("SELECT * FROM ja CROSS JOIN json_each('[1,2]') j", 12),
    oc("SELECT * FROM ja, json_each('[7,8]') j", 12),
    oc("SELECT * FROM ja JOIN json_each('[1]') ON 1", 12),
    oc("SELECT * FROM json_each('{\"a\":1}') j JOIN json_each('[2]') k ON 1", 16),
    oc("SELECT * FROM json_each('{}') j JOIN json_each('[]') k ON j.key = k.key", 16),
    oc("SELECT * FROM ja JOIN json_each(CASE WHEN ja.id = 1 THEN '[1,2]' ELSE '[2,3]' END) AS j ON j.value = ja.id", 12),
    oc("SELECT ja.id, j.value FROM ja LEFT JOIN json_each(CASE WHEN ja.id = 1 THEN '[1]' ELSE '[2,3]' END) AS j ON j.value = ja.id", 2),
    oc("SELECT ja.id, j.key, j.rowid FROM ja JOIN json_each('{\"10\":1,\"20\":2}') j ON j.value = ja.id", 3),
    oc("SELECT * FROM json_each('[1]') NATURAL JOIN json_each('[2]')", 8),
    oc("SELECT * FROM json_each('[1]') NATURAL JOIN json_each('[1]')", 8),
    oc("SELECT * FROM json_each('[1,2]') j JOIN json_each('[2,2]') k USING(value)", 15),
    oc("SELECT j.key, k.value FROM json_each('[1,2]') j JOIN json_each('[2,3]') k USING(value)", 2),
  ]

  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let errors: List[ErrorCase] = [
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON ja.missing = jb.id", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN missing_table ON 1", parameters: []),
    ErrorCase(sql: "SELECT missing FROM ja JOIN jb ON 1", parameters: []),
    ErrorCase(sql: "SELECT ja.missing FROM ja JOIN jb ON 1", parameters: []),
    ErrorCase(sql: "SELECT id FROM ja JOIN jb ON ja.id = jb.id", parameters: []),
    ErrorCase(sql: "SELECT id FROM ja, jb", parameters: []),
    ErrorCase(sql: "SELECT ja.id FROM ja JOIN ja ON ja.id = ja.id", parameters: []),
    ErrorCase(sql: "SELECT id FROM (ja JOIN jb ON ja.id = jb.id) JOIN jc USING(id)", parameters: []),
    ErrorCase(sql: "SELECT rowid FROM ja JOIN jb ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 WHERE id = 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY missing", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY id + 0", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY +id", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY rowid", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja NATURAL JOIN jb ON ja.id = jb.id", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja NATURAL JOIN jb USING(id)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja NATURAL CROSS JOIN jb ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb USING(x)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb USING(z)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb USING(rowid)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb USING(id, nope)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb USING(Y)", parameters: []),
    ErrorCase(sql: "SELECT * FROM jempty JOIN ja USING(id)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jindexed INDEXED BY nope ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja, ja", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN ja ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN ja USING(id)", parameters: []),
    ErrorCase(sql: "SELECT ja.* FROM ja JOIN ja USING(id)", parameters: []),
    ErrorCase(sql: "SELECT ja.* FROM ja JOIN ja ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja AS p JOIN jb AS p ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja AS p JOIN jb AS p USING(id)", parameters: []),
    ErrorCase(sql: "SELECT x.* FROM ja JOIN jb ON 1", parameters: []),
    ErrorCase(sql: "SELECT ja.* FROM ja AS p JOIN jb AS q ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') JOIN json_each('[2]') ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') JOIN json_each('[2]') USING(key)", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') JOIN json_each('[2]') USING(value)", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') j JOIN json_each('[2]') k ON j.key = k.key WHERE key = 0", parameters: []),
    ErrorCase(sql: "SELECT * FROM vj JOIN jc USING(aid)", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 ORDER BY 9", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 LIMIT 'bad'", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN jb ON 1 LIMIT 1.5", parameters: []),
    ErrorCase(sql: "SELECT * FROM (ja JOIN jb ON 1) NATURAL RIGHT JOIN jc", parameters: []),
    ErrorCase(sql: "SELECT * FROM (ja JOIN jb ON 1) NATURAL FULL JOIN jc", parameters: []),
    ErrorCase(sql: "SELECT * FROM (ja JOIN jb ON 1) RIGHT JOIN jc USING(k)", parameters: []),
    ErrorCase(sql: "SELECT * FROM (ja JOIN jb ON 1) FULL JOIN jc USING(k)", parameters: []),
    ErrorCase(sql: "SELECT * FROM jb AS t0 RIGHT JOIN ja AS t1 USING(id) JOIN jb AS t2 ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM jb AS t0 FULL JOIN ja AS t1 USING(id) JOIN jb AS t2 ON 1", parameters: []),
    ErrorCase(sql: "SELECT * FROM jb AS t0 RIGHT JOIN ja AS t1 ON t0.id = t1.id JOIN jb AS t2 USING(id)", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('notjson')", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('{\"a\":1}', 'bad')", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]', '$', 'x')", parameters: []),
    ErrorCase(sql: "SELECT json_each('[1]')", parameters: []),
    ErrorCase(sql: "SELECT * FROM no_such_tvf(1)", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each(ja.id) AS j", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') j WHERE j.nope = 1", parameters: []),
    ErrorCase(sql: "SELECT x.key FROM json_each('[1]')", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each('[1]') AS j ORDER BY nope", parameters: []),
    ErrorCase(sql: "SELECT * FROM ja JOIN (jb JOIN json_each(ja.id) j ON 1) ON 1", parameters: []),
  ]
  for item in errors {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let refusals: List[RefusalCase] = [
    RefusalCase(sql: "SELECT count(*) FROM ja JOIN jb ON 1", feature: "aggregate function"),
    RefusalCase(sql: "SELECT sum(ja.n) FROM ja LEFT JOIN jb ON 1", feature: "aggregate function"),
    RefusalCase(sql: "SELECT min(ja.id) FROM ja JOIN jb USING(id)", feature: "aggregate function"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 GROUP BY ja.id", feature: "group by"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 HAVING ja.id > 0", feature: "having"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 WINDOW w AS (ORDER BY ja.id)", feature: "named window"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 UNION SELECT ja.id FROM ja", feature: "compound select"),
    RefusalCase(sql: "WITH c AS (SELECT 1 AS id) SELECT * FROM c JOIN ja ON 1", feature: "common table expression"),
    RefusalCase(sql: "SELECT * FROM ja JOIN jb ON ja.id = (SELECT 1)", feature: "subquery"),
    RefusalCase(sql: "SELECT * FROM ja JOIN (SELECT 1 AS id) AS s ON 1", feature: "subquery"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 WHERE EXISTS (SELECT 1)", feature: "subquery"),
    RefusalCase(sql: "SELECT ja.id FROM ja JOIN jb ON 1 WHERE ja.id IN (SELECT id FROM jb)", feature: "subquery"),
    RefusalCase(sql: "SELECT row_number() OVER () FROM ja JOIN jb ON 1", feature: "window function"),
    RefusalCase(sql: "SELECT sum(ja.n) OVER () FROM ja JOIN jb ON 1", feature: "window function"),
    RefusalCase(sql: "SELECT json_extract(ja.x, '$') FROM ja JOIN jb ON 1", feature: "json function"),
    RefusalCase(sql: "SELECT * FROM ja JOIN jb ON json_valid(ja.x)", feature: "json function"),
    RefusalCase(sql: "SELECT * FROM json_tree('{}')", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM pragma_table_info('ja')", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM jsonb_each('{}')", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM generate_series(1,2)", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM ja RIGHT JOIN json_each(ja.id) AS j ON 1", feature: "lateral table-valued function"),
    RefusalCase(sql: "SELECT * FROM ja FULL JOIN json_each(CASE WHEN ja.id = 1 THEN '[1]' ELSE '[2]' END) AS j ON 1", feature: "lateral table-valued function"),
  ]
  for item in refusals {
    tally.fixed_queries += 1
    tally = expect_refusal(tally, connection_in, item.sql, item.feature)?
  }

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999), value.SqlInt(1)], [value.SqlInt(2), value.SqlInt(3)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1), value.SqlInt(1)], [value.SqlInt(2), value.SqlInt(3)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let tight_connection = make_connection(snapshot, loaded, limits(2), 0, 0, 0)
  let tight_select = parse_select("SELECT * FROM ja RIGHT JOIN jb ON 1")?
  let tight_outcome = run_native(tight_connection, tight_select, [])
  var join_limit_refused = false
  if !tight_outcome.ok {
    let err = tight_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { join_limit_refused = true },
      else => {},
    }
  }
  assert join_limit_refused, "RIGHT JOIN right-side materialization fails at limits.sort_rows"
  print f"join_sort_limit_refusal={join_limit_refused}"
  tally.comparisons += 1

  let random_count = 1100
  var seed = 20261226
  var random_index = 0
  var random_empty = 0
  var random_null = 0
  while random_index < random_count {
    let generated = gen_join_query(seed)
    seed = generated.state
    if generated.uses_empty { random_empty += 1 }
    if generated.uses_null { random_null += 1 }
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_joins={tally.random_queries} random_empty={random_empty} random_null={random_null}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 1000 {
    print "JOIN REFERENCE FAILED: fewer than 1000 random joins"
    exit 1
  }
  if random_empty == 0 or random_null == 0 {
    print "JOIN REFERENCE FAILED: random joins missed empty sides or NULL keys"
    exit 1
  }
  if tally.comparisons == 0 {
    print "JOIN REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "JOIN REFERENCE FAILED"
    exit 1
  }
  print "JOIN REFERENCE PASSED"
  exit 0
}
