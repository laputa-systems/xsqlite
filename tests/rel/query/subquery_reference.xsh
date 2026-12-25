##! Reference comparison of subquery execution with SQLite 3.54.1 over synthetic databases: scalar, EXISTS, IN, row-value and FROM subqueries, correlated or not, fixed error cases, limits and seeded random queries.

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
type RandQuery = {sql: Str, ordered: Bool, state: Int}
type FixedCase = {sql: Str, parameters: List[value.Value], ordered: Bool}
type ErrorCase = {sql: Str, parameters: List[value.Value]}
type RefusalCase = {sql: Str, feature: Str}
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
  connection.Connection(mode: connection.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: bounds, foreign_keys: false, savepoints: [], last_rowid: last_rowid, changes: changes, total_changes: total_changes, pragmas: "")
}


proc build_schema(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let statements: List[Str] = [
    "CREATE TABLE nums(id INTEGER PRIMARY KEY, v INTEGER, label TEXT COLLATE NOCASE, grp TEXT)",
    "INSERT INTO nums VALUES (1,1,'alpha','a'),(2,2,'Alpha','a'),(3,NULL,'beta','b'),(4,5,'BETA',NULL),(5,5,'gamma','b'),(6,-1,NULL,'c'),(7,0,'delta','a'),(8,2,'epsilon',NULL)",
    "CREATE TABLE pairs(a INTEGER, b TEXT COLLATE NOCASE)",
    "INSERT INTO pairs VALUES (1,'x'),(1,'X'),(2,'y'),(2,NULL),(NULL,'z'),(3,'w'),(4,'v'),(5,'X')",
    "CREATE TABLE mix(id INTEGER PRIMARY KEY, x, t TEXT COLLATE NOCASE)",
    "INSERT INTO mix VALUES (1,1,'one'),(2,'1','ONE'),(3,1.0,'One'),(4,NULL,NULL),(5,x'31','two'),(6,'abc','ABC'),(7,2,'three'),(8,'2',NULL)",
    "CREATE TABLE empty_t(a INTEGER, b TEXT COLLATE NOCASE)",
    "CREATE TABLE single(k INTEGER)",
    "INSERT INTO single VALUES (1),(2),(NULL)",
    "CREATE TABLE extra(p INTEGER, q TEXT COLLATE NOCASE)",
    "INSERT INTO extra VALUES (1,'x'),(2,'y'),(3,'X')",
    "CREATE VIEW v_scalar AS SELECT id, (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) AS matches FROM nums",
    "CREATE VIEW v_from AS SELECT * FROM (SELECT id, label FROM nums WHERE v IS NOT NULL) WHERE id > 1",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  db.close()?
  Ok(())
}


const GEN_INTS: List[Str] = ["-1", "0", "1", "2", "3", "5", "8", "99"]
const GEN_LITS: List[Str] = ["NULL", "0", "1", "2", "3", "5", "-1", "'a'", "'x'", "'alpha'", "'ABC'", "'beta'", "1.0", "'2'"]
const GEN_TEXTS: List[Str] = ["'a'", "'x'", "'X'", "'alpha'", "'Beta'", "'one'", "'abc'", "''", "NULL"]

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

pure gen_table(state_in: Int) -> GenOut {
  pick(state_in, ["nums", "pairs", "mix", "extra", "empty_t"])
}

pure table_key(table: Str) -> Str {
  if table == "nums" or table == "mix" { "id" } else { "rowid" }
}

pure table_columns(table: Str) -> List[Str] {
  if table == "nums" { ["id", "v", "label", "grp"] } else if table == "pairs" { ["a", "b", "rowid"] } else if table == "mix" { ["id", "x", "t"] } else if table == "extra" { ["p", "q", "rowid"] } else { ["a", "b", "rowid"] }
}

pure table_text_column(table: Str) -> Str {
  if table == "nums" { "label" } else if table == "pairs" { "b" } else if table == "mix" { "t" } else if table == "extra" { "q" } else { "b" }
}

pure gen_scalar_for(state_in: Int, outer_table: Str, outer_key: Str) -> GenOut {
  let choice = draw_below(state_in, 14)
  var state = choice.state
  match choice.value {
    0 => GenOut(sql: "(SELECT 42)", state: state),
    1 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT v FROM nums WHERE id = " + n.sql + ")", state: n.state)
    },
    2 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT label FROM nums ORDER BY id LIMIT 1 OFFSET 1 + " + n.sql + ")", state: n.state)
    },
    3 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT max(v) FROM nums WHERE v > " + n.sql + ")", state: n.state)
    },
    4 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT count(*) FROM pairs WHERE a > " + n.sql + ")", state: n.state)
    },
    5 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT x FROM mix WHERE id = " + n.sql + ")", state: n.state)
    },
    6 => GenOut(sql: "(SELECT a FROM pairs ORDER BY a NULLS FIRST, b NULLS LAST LIMIT 1)", state: state),
    7 => GenOut(sql: "(SELECT v FROM nums WHERE 0)", state: state),
    8 => GenOut(sql: f"(SELECT count(*) FROM pairs WHERE pairs.a = {outer_table}.{outer_key})", state: state),
    9 => GenOut(sql: f"(SELECT max(b) FROM pairs WHERE pairs.a = {outer_table}.{outer_key})", state: state),
    10 => {
      let lit = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT coalesce((SELECT 1 WHERE 0), " + lit.sql + "))", state: lit.state)
    },
    11 => GenOut(sql: f"(SELECT (SELECT count(*) FROM extra WHERE extra.p <= {outer_table}.{outer_key}))", state: state),
    12 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT v FROM nums WHERE id = (SELECT min(id) FROM nums WHERE v > " + n.sql + "))", state: n.state)
    },
    else => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT count(*) FROM pairs WHERE pairs.b = CAST(" + n.sql + " AS TEXT))", state: n.state)
    },
  }
}

pure gen_scalar_unspecific(state_in: Int) -> GenOut {
  let choice = draw_below(state_in, 10)
  var state = choice.state
  match choice.value {
    0 => GenOut(sql: "(SELECT 42)", state: state),
    1 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT v FROM nums WHERE id = " + n.sql + ")", state: n.state)
    },
    2 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT label FROM nums ORDER BY id LIMIT 1 OFFSET 1 + " + n.sql + ")", state: n.state)
    },
    3 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT max(v) FROM nums WHERE v > " + n.sql + ")", state: n.state)
    },
    4 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT count(*) FROM pairs WHERE a > " + n.sql + ")", state: n.state)
    },
    5 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT x FROM mix WHERE id = " + n.sql + ")", state: n.state)
    },
    6 => GenOut(sql: "(SELECT a FROM pairs ORDER BY a NULLS FIRST, b NULLS LAST LIMIT 1)", state: state),
    7 => GenOut(sql: "(SELECT v FROM nums WHERE 0)", state: state),
    8 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "(SELECT v FROM nums WHERE id = (SELECT min(id) FROM nums WHERE v > " + n.sql + "))", state: n.state)
    },
    else => GenOut(sql: "(SELECT coalesce((SELECT 1 WHERE 0), 4))", state: state),
  }
}

pure gen_exists_for(state_in: Int, outer_table: Str, outer_key: Str) -> GenOut {
  let choice = draw_below(state_in, 12)
  var state = choice.state
  match choice.value {
    0 => GenOut(sql: "EXISTS (SELECT 1)", state: state),
    1 => GenOut(sql: "EXISTS (SELECT 1 WHERE 0)", state: state),
    2 => GenOut(sql: f"EXISTS (SELECT 1 FROM pairs WHERE pairs.a = {outer_table}.{outer_key})", state: state),
    3 => GenOut(sql: f"NOT EXISTS (SELECT 1 FROM pairs WHERE pairs.a = {outer_table}.{outer_key})", state: state),
    4 => {
      let text = pick(state, GEN_TEXTS)
      GenOut(sql: "EXISTS (SELECT 1 FROM pairs WHERE pairs.b = " + text.sql + ")", state: text.state)
    },
    5 => GenOut(sql: "EXISTS (SELECT a, b FROM pairs WHERE a IS NULL)", state: state),
    6 => GenOut(sql: f"EXISTS (SELECT 1 FROM empty_t WHERE empty_t.b = {outer_table}.{outer_key})", state: state),
    7 => {
      let n = pick(state, GEN_INTS)
      let limit = pick(n.state, ["0", "1", "2", "5"])
      GenOut(sql: "EXISTS (SELECT 1 FROM nums WHERE v > " + n.sql + " LIMIT " + limit.sql + ")", state: limit.state)
    },
    8 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: "EXISTS (SELECT 1 FROM pairs GROUP BY a HAVING count(*) > " + n.sql + ")", state: n.state)
    },
    9 => GenOut(sql: f"EXISTS (SELECT 1 FROM pairs WHERE pairs.a IN (SELECT v FROM nums WHERE nums.id = {outer_table}.{outer_key}))", state: state),
    10 => GenOut(sql: "EXISTS (SELECT 1 FROM pairs WHERE pairs.a > 2 AND pairs.b IS NOT NULL)", state: state),
    else => GenOut(sql: "EXISTS (SELECT abs(-9223372036854775808))", state: state),
  }
}

pure gen_in_for(state_in: Int, outer_table: Str, outer_key: Str) -> GenOut {
  let columns = table_columns(outer_table)
  let col_draw = draw_below(state_in, columns.len())
  var state = col_draw.state
  let col = columns[col_draw.value]
  let choice = draw_below(state, 13)
  state = choice.state
  let prefix = col
  match choice.value {
    0 => GenOut(sql: prefix + " IN (SELECT a FROM pairs)", state: state),
    1 => GenOut(sql: prefix + " NOT IN (SELECT a FROM pairs)", state: state),
    2 => {
      let text = pick(state, GEN_TEXTS)
      GenOut(sql: prefix + " IN (SELECT a FROM pairs WHERE pairs.b = " + text.sql + ")", state: text.state)
    },
    3 => GenOut(sql: prefix + " IN (SELECT v FROM nums WHERE v IS NOT NULL)", state: state),
    4 => {
      let grp = pick(state, ["'a'", "'b'", "'c'", "NULL"])
      GenOut(sql: prefix + " IN (SELECT id FROM nums WHERE grp = " + grp.sql + ")", state: grp.state)
    },
    5 => GenOut(sql: prefix + " IN (SELECT x FROM mix)", state: state),
    6 => GenOut(sql: prefix + " IN (SELECT k FROM single)", state: state),
    7 => GenOut(sql: prefix + " IN single", state: state),
    8 => GenOut(sql: f"{prefix} IN (SELECT a FROM pairs WHERE pairs.a = {outer_table}.{outer_key})", state: state),
    9 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: prefix + " NOT IN (SELECT x FROM mix WHERE id > " + n.sql + ")", state: n.state)
    },
    10 => {
      let n = pick(state, GEN_INTS)
      GenOut(sql: prefix + " IN (SELECT CAST(" + n.sql + " AS INTEGER))", state: n.state)
    },
    11 => GenOut(sql: prefix + " IN (SELECT a FROM pairs WHERE a IS NULL)", state: state),
    else => GenOut(sql: "(" + prefix + ", 1) IN (SELECT a, 1 FROM pairs)", state: state),
  }
}

pure gen_leaf_condition(state_in: Int, table: Str) -> GenOut {
  let columns = table_columns(table)
  let col_draw = draw_below(state_in, columns.len())
  var state = col_draw.state
  let col = columns[col_draw.value]
  let shape = draw_below(state, 6)
  state = shape.state
  match shape.value {
    0 => GenOut(sql: col + " IS NULL", state: state),
    1 => GenOut(sql: col + " IS NOT NULL", state: state),
    2 => {
      let lit = pick(state, GEN_LITS)
      GenOut(sql: col + " = " + lit.sql, state: lit.state)
    },
    3 => {
      let op = pick(state, ["<", "<=", ">", ">=", "!="])
      let lit = pick(op.state, GEN_LITS)
      GenOut(sql: col + " " + op.sql + " " + lit.sql, state: lit.state)
    },
    4 => {
      let low = pick(state, GEN_LITS)
      let high = pick(low.state, GEN_LITS)
      GenOut(sql: col + " BETWEEN " + low.sql + " AND " + high.sql, state: high.state)
    },
    else => {
      let text_col = table_text_column(table)
      let text = pick(state, GEN_TEXTS)
      GenOut(sql: text_col + " = " + text.sql, state: text.state)
    },
  }
}

pure gen_condition(state_in: Int, table: Str, depth: Int) -> GenOut {
  if depth <= 0 {
    return gen_leaf_condition(state_in, table)
  }
  let key = table_key(table)
  let shape = draw_below(state_in, 10)
  var state = shape.state
  if shape.value <= 2 {
    let left = gen_condition(state, table, depth - 1)
    state = left.state
    let right = gen_leaf_condition(state, table)
    state = right.state
    let op = if shape.value == 0 { " AND " } else { " OR " }
    if shape.value < 2 { return GenOut(sql: "(" + left.sql + op + right.sql + ")", state: state) }
    return GenOut(sql: "(NOT (" + left.sql + "))", state: state)
  }
  if shape.value == 3 {
    let exists = gen_exists_for(state, table, key)
    return exists
  }
  if shape.value == 4 {
    let in_part = gen_in_for(state, table, key)
    return in_part
  }
  if shape.value == 5 or shape.value == 6 {
    let columns = table_columns(table)
    let col = columns[draw_below(state, columns.len()).value]
    state = draw_below(state, 1).state
    let scalar = gen_scalar_for(state, table, key)
    state = scalar.state
    let op = pick(state, ["=", "!=", "<", "<=", ">", ">=", "IS", "IS NOT"])
    state = op.state
    return GenOut(sql: col + " " + op.sql + " " + scalar.sql, state: state)
  }
  if shape.value == 7 {
    let low = gen_scalar_for(state, table, key)
    state = low.state
    let high = gen_scalar_for(state, table, key)
    state = high.state
    let col = table_columns(table)[0]
    return GenOut(sql: col + " BETWEEN " + low.sql + " AND " + high.sql, state: state)
  }
  if shape.value == 8 and table == "pairs" {
    let op = pick(state, ["=", "!=", "<", "<=", ">", ">=", "IS", "IS NOT"])
    state = op.state
    let inner = gen_leaf_condition(state, "pairs")
    return GenOut(sql: "(a, b) " + op.sql + " (SELECT a, b FROM pairs WHERE " + inner.sql + " ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1)", state: inner.state)
  }
  let first = gen_leaf_condition(state, table)
  state = first.state
  let second = gen_leaf_condition(state, table)
  GenOut(sql: "(" + first.sql + " AND " + second.sql + ")", state: second.state)
}

pure gen_row_query(state_in: Int) -> RandQuery {
  let op = pick(state_in, ["=", "!=", "<", "<=", ">", ">=", "IS", "IS NOT"])
  var state = op.state
  let condition = pick(state, ["", " WHERE a IS NOT NULL", " WHERE b IS NOT NULL", " WHERE a >= 2"])
  state = condition.state
  let mode_draw = draw_below(state, 3)
  state = mode_draw.state
  if mode_draw.value == 0 {
    let sql = "SELECT a, b, (a, b) " + op.sql + " (SELECT a, b FROM pairs" + condition.sql + " ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1) FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if mode_draw.value == 1 {
    let neg = pick(state, [" IN ", " NOT IN "])
    state = neg.state
    let inner = gen_leaf_condition(state, "pairs")
    let sql = "SELECT a, b FROM pairs WHERE (a, b)" + neg.sql + "(SELECT a, b FROM pairs WHERE " + inner.sql + ") ORDER BY a NULLS FIRST, b NULLS FIRST"
    return RandQuery(sql: sql, ordered: true, state: inner.state)
  }
  let inner = gen_leaf_condition(state, "extra")
  let sql = "SELECT a, b FROM pairs WHERE (a, b) " + op.sql + " (SELECT p, q FROM extra WHERE " + inner.sql + " ORDER BY p LIMIT 1) ORDER BY a NULLS FIRST, b NULLS FIRST"
  RandQuery(sql: sql, ordered: true, state: inner.state)
}

pure gen_from_query(state_in: Int) -> RandQuery {
  let inner_table = gen_table(state_in)
  var state = inner_table.state
  let inner = inner_table.sql
  let inner_key = table_key(inner)
  let inner_cols = table_columns(inner)
  let col_draw = draw_below(state, inner_cols.len())
  state = col_draw.state
  let col = inner_cols[col_draw.value]
  let text_draw = draw_below(state, inner_cols.len())
  state = text_draw.state
  let text_col = inner_cols[text_draw.value]
  let use_where = draw_below(state, 2)
  state = use_where.state
  var filter = ""
  if use_where.value == 0 {
    let leaf = gen_leaf_condition(state, inner)
    state = leaf.state
    filter = " WHERE " + leaf.sql
  }
  let limit_draw = draw_below(state, 3)
  state = limit_draw.state
  var row_limit = "25"
  if limit_draw.value == 0 {
    let n = pick(state, ["0", "1", "2", "4", "10", "25"])
    state = n.state
    row_limit = n.sql
  }
  let alias_draw = draw_below(state, 2)
  state = alias_draw.state
  let use_alias = alias_draw.value == 0
  let projection = if use_alias { "s.c1, s.c2" } else { "c1, c2" }
  let source_alias = if use_alias { " AS s" } else { "" }
  let outer_where_draw = draw_below(state, 3)
  state = outer_where_draw.state
  var outer_filter = ""
  if outer_where_draw.value == 0 {
    let lit = pick(state, GEN_INTS)
    state = lit.state
    let qual = if use_alias { "s." } else { "" }
    outer_filter = " WHERE " + qual + "c1 IS NOT NULL OR " + qual + "c2 = " + lit.sql
  }
  let scalar_draw = draw_below(state, 4)
  state = scalar_draw.state
  var scalar_part = ""
  if scalar_draw.value == 0 {
    if use_alias {
      let scalar = gen_scalar_for(state, "s", "c1")
      state = scalar.state
      scalar_part = ", " + scalar.sql + " AS extra_value"
    } else {
      let scalar = gen_scalar_unspecific(state)
      state = scalar.state
      scalar_part = ", " + scalar.sql + " AS extra_value"
    }
  }
  let outer_order = if use_alias { " ORDER BY s.c1 NULLS FIRST, s.c2 NULLS FIRST" } else { " ORDER BY c1 NULLS FIRST, c2 NULLS FIRST" }
  let sql = "SELECT " + projection + scalar_part + " FROM (SELECT " + col + " AS c1, " + text_col + " AS c2 FROM " + inner + filter + " ORDER BY " + inner_key + " LIMIT " + row_limit + ")" + source_alias + outer_filter + outer_order
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_projection_query(state_in: Int) -> RandQuery {
  let table_draw = gen_table(state_in)
  var state = table_draw.state
  let table = table_draw.sql
  let key = table_key(table)
  let columns = table_columns(table)
  let other_draw = draw_below(state, columns.len())
  state = other_draw.state
  let other = columns[other_draw.value]
  let scalar = gen_scalar_for(state, table, key)
  state = scalar.state
  let scalar2 = gen_scalar_for(state, table, key)
  state = scalar2.state
  let condition_draw = draw_below(state, 2)
  state = condition_draw.state
  var where = ""
  if condition_draw.value == 0 {
    let cond = gen_condition(state, table, 2)
    state = cond.state
    where = " WHERE " + cond.sql
  }
  let prefix = if table == "empty_t" { "SELECT rowid, " + other } else { "SELECT " + key + ", " + other }
  let sql = prefix + ", " + scalar.sql + " AS s1, " + scalar2.sql + " AS s2 FROM " + table + where + " ORDER BY 1 NULLS FIRST"
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_exists_condition_query(state_in: Int) -> RandQuery {
  let table_draw = gen_table(state_in)
  var state = table_draw.state
  let table = table_draw.sql
  let key = table_key(table)
  let condition = gen_condition(state, table, 2)
  state = condition.state
  let exists = gen_exists_for(state, table, key)
  state = exists.state
  let in_part = gen_in_for(state, table, key)
  state = in_part.state
  let prefix = if table == "empty_t" { "SELECT rowid" } else { "SELECT " + key }
  let sql = prefix + " FROM " + table + " WHERE (" + condition.sql + ") AND (" + exists.sql + ") AND (" + in_part.sql + ") ORDER BY 1 NULLS FIRST"
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_aggregate_query(state_in: Int) -> RandQuery {
  let condition = gen_condition(state_in, "nums", 1)
  var state = condition.state
  let scalar = gen_scalar_for(state, "nums", "id")
  state = scalar.state
  let op = pick(state, [">", ">=", "<", "<=", "=", "!="])
  state = op.state
  let sql = "SELECT grp, count(*), sum(v) FROM nums WHERE " + condition.sql + " GROUP BY grp HAVING count(*) " + op.sql + " (SELECT 1) ORDER BY grp NULLS FIRST"
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_order_query(state_in: Int) -> RandQuery {
  let direction = pick(state_in, ["", " DESC"])
  var state = direction.state
  let choice = draw_below(state, 4)
  state = choice.state
  if choice.value == 0 {
    let sql = "SELECT id FROM nums ORDER BY (SELECT count(*) FROM pairs WHERE pairs.a = nums.id)" + direction.sql + ", id LIMIT 8"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if choice.value == 1 {
    let sql = "SELECT id FROM nums ORDER BY (SELECT v FROM nums WHERE id = nums.id + 1)" + direction.sql + ", id"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if choice.value == 2 {
    let cond = gen_leaf_condition(state, "nums")
    state = cond.state
    let sql = "SELECT id FROM nums ORDER BY CASE WHEN " + cond.sql + " THEN 1 ELSE 0 END, id LIMIT 6"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  let in_part = gen_in_for(state, "nums", "id")
  let sql = "SELECT id, " + in_part.sql + " FROM nums ORDER BY 2, 1"
  RandQuery(sql: sql, ordered: true, state: in_part.state)
}

pure gen_view_query(state_in: Int) -> RandQuery {
  let choice = draw_below(state_in, 5)
  var state = choice.state
  if choice.value == 0 {
    let n = pick(state, GEN_INTS)
    let sql = "SELECT id, matches FROM v_scalar WHERE matches > " + n.sql + " OR id IN (SELECT a FROM pairs) ORDER BY id LIMIT 6"
    return RandQuery(sql: sql, ordered: true, state: n.state)
  }
  if choice.value == 1 {
    let n = pick(state, GEN_INTS)
    let sql = "SELECT id, matches FROM v_scalar WHERE id = " + n.sql + " ORDER BY id"
    return RandQuery(sql: sql, ordered: true, state: n.state)
  }
  if choice.value == 2 {
    let sql = "SELECT id, matches FROM v_scalar WHERE matches = (SELECT count(*) FROM pairs WHERE pairs.a = v_scalar.id) ORDER BY id"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if choice.value == 3 {
    let n = pick(state, GEN_INTS)
    let sql = "SELECT id, label FROM v_from WHERE id > " + n.sql + " AND label IN (SELECT b FROM pairs) ORDER BY id"
    return RandQuery(sql: sql, ordered: true, state: n.state)
  }
  let sql = "SELECT * FROM (SELECT * FROM v_from WHERE id > (SELECT 1)) WHERE id IN (SELECT a FROM pairs) ORDER BY id"
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_subquery_query(state_in: Int) -> RandQuery {
  let kind = draw_below(state_in, 10)
  var state = kind.state
  if kind.value == 0 or kind.value == 1 {
    return gen_projection_query(state)
  }
  if kind.value == 2 or kind.value == 3 {
    return gen_exists_condition_query(state)
  }
  if kind.value == 4 {
    return gen_row_query(state)
  }
  if kind.value == 5 {
    return gen_from_query(state)
  }
  if kind.value == 6 {
    return gen_aggregate_query(state)
  }
  if kind.value == 7 {
    return gen_order_query(state)
  }
  if kind.value == 8 {
    return gen_view_query(state)
  }
  let text = pick(state, GEN_TEXTS)
  state = text.state
  let result = draw_below(state, 3)
  state = result.state
  if result.value == 0 {
    let sql = "SELECT id, EXISTS (SELECT 1 FROM pairs WHERE pairs.b = " + text.sql + "), id IN (SELECT a FROM pairs) FROM nums WHERE id IN (SELECT a FROM pairs) OR v = (SELECT max(v) FROM nums) ORDER BY id"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if result.value == 1 {
    let sql = "SELECT a, b FROM pairs WHERE a IN (SELECT v FROM nums WHERE nums.id = pairs.a) AND b IN (SELECT b FROM pairs WHERE b IS NOT NULL) ORDER BY a NULLS FIRST, b NULLS FIRST"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  let sql = "SELECT id, (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.b = nums.label) OR v IN single ORDER BY id"
  RandQuery(sql: sql, ordered: true, state: state)
}

proc main() {
  let base = p".work/tmp"
  let _ = base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let root_path = root.host_path()?
  let main_path = root_path / "main.db"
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
    FixedCase(sql: "SELECT (SELECT 1)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT v FROM nums WHERE id = 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT v FROM nums WHERE id = 99)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT v FROM nums ORDER BY v ASC NULLS LAST, id LIMIT 1 OFFSET 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT v FROM nums ORDER BY v DESC NULLS LAST)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT max(v) FROM nums), (SELECT count(*) FROM pairs WHERE b IS NULL), (SELECT sum(v) FROM nums WHERE grp = 'a')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT label FROM nums WHERE id = 1) = 'ALPHA', (SELECT label FROM nums WHERE id = 1) = 'alpha'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT (SELECT label FROM nums WHERE id = 1))", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT 1) + 2, coalesce((SELECT 1 WHERE 0), 9), CASE WHEN EXISTS (SELECT 1 FROM pairs) THEN (SELECT count(*) FROM pairs) ELSE 0 END", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) AS c FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, (SELECT max(p.b) FROM pairs p WHERE p.a = nums.id) AS m FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, (SELECT count(*) FROM pairs WHERE pairs.a = nums.id), (SELECT v FROM nums WHERE id = 2) FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE id = (SELECT max(a) FROM pairs) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE v = (SELECT min(v) FROM nums) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) > 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE v BETWEEN (SELECT min(a) FROM pairs) AND (SELECT max(a) FROM pairs) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) FROM nums WHERE nums.id = 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT 1)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT 1 WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT abs(-9223372036854775808))", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT 1 FROM pairs LIMIT 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT 1 FROM pairs LIMIT 1 OFFSET 100)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT a FROM pairs GROUP BY a HAVING count(*) > 1)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT a FROM pairs GROUP BY a HAVING count(*) > 5)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.a = nums.id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE NOT EXISTS (SELECT 1 FROM pairs WHERE pairs.a = nums.id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.b = nums.label) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT EXISTS (SELECT 1 FROM empty_t) FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 IN (SELECT a FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 0 IN (SELECT a FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT NULL IN (SELECT a FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 IN (SELECT a FROM pairs WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT NULL IN (SELECT a FROM pairs WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 NOT IN (SELECT a FROM pairs WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 7 NOT IN (SELECT a FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 IN (SELECT a FROM pairs WHERE a IS NULL)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (1, 'x') IN (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (1, 'X') IN (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (1, 'q') IN (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (1, 'x') NOT IN (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (1, NULL) IN (SELECT a, b FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (2, 'y') IN (SELECT a, b FROM pairs WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT '1' IN (SELECT id FROM nums), '1' IN (SELECT v FROM nums), 1 IN (SELECT x FROM mix), '1' IN (SELECT x FROM mix), 'abc' IN (SELECT x FROM mix), 1.0 IN (SELECT x FROM mix)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE id IN (SELECT a FROM pairs) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE v IN (SELECT a FROM pairs WHERE pairs.b = nums.label) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE v NOT IN (SELECT a FROM pairs) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 IN single, 4 IN single, NULL IN single", parameters: [], ordered: true),
    FixedCase(sql: "SELECT a, b, (a, b) = (SELECT 1, 'x') FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT a, b, (a, b) < (SELECT a, b FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1) FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT a, b, (a, b) IS (SELECT a, b FROM pairs WHERE 0) FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT a, b FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1) = (a, b) FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT a, b FROM pairs WHERE 0) IS (1, 2), (SELECT a, b FROM pairs WHERE 0) = (1, 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT v AS x FROM nums) WHERE x > 0 ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s.x FROM (SELECT v AS x FROM nums) AS s ORDER BY s.x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x FROM (SELECT v AS x FROM nums) ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT a, a, a + 1, 7 FROM pairs) ORDER BY 1 NULLS FIRST, 2 NULLS FIRST, 3 NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT 1, 2) WHERE 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (VALUES (1, 2), (3, 4)) ORDER BY column1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (VALUES (1, 'b'), (2, NULL), (NULL, 'a')) ORDER BY column1 NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_scalar ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_from ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT n.id, s.c FROM nums n JOIN (SELECT a, count(*) AS c FROM pairs GROUP BY a) s ON s.a = n.id ORDER BY n.id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT n.id, s.c FROM nums n LEFT JOIN (SELECT a, count(*) AS c FROM pairs GROUP BY a) s ON s.a = n.id ORDER BY n.id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT * FROM (SELECT id, v FROM nums WHERE v IS NOT NULL) WHERE v < 5) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT v FROM nums ORDER BY v DESC LIMIT 3) ORDER BY v", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT 1 AS x, 2 AS x)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM nums GROUP BY grp HAVING count(*) > (SELECT 0) ORDER BY grp NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM nums WHERE id IN (SELECT a FROM pairs) GROUP BY grp ORDER BY grp NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums ORDER BY (SELECT -id), id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums ORDER BY (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) DESC, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum((SELECT a FROM pairs WHERE pairs.a = nums.id)) FROM nums", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.a = nums.id)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat((SELECT label FROM nums WHERE id = 1)) FROM nums", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FILTER (WHERE id IN (SELECT a FROM pairs)) FROM nums", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, CASE WHEN v IN (SELECT a FROM pairs) THEN 'yes' ELSE 'no' END FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums WHERE EXISTS (SELECT 1 FROM pairs) AND v IN (SELECT a FROM pairs) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT count(*) FROM pairs WHERE pairs.a = nums.id) FROM nums ORDER BY 1, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 WHERE (SELECT 1, 2) IN (SELECT 1, 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT CASE WHEN 1 THEN 1 ELSE (SELECT abs(-9223372036854775808)) END", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 WHERE 1 OR EXISTS (SELECT abs(-9223372036854775808))", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT abs(-9223372036854775808)) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM empty_t WHERE EXISTS (SELECT abs(-9223372036854775808))", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 IN (SELECT abs(-9223372036854775808) WHERE 0)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums ORDER BY id LIMIT (SELECT 3)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums ORDER BY id LIMIT (SELECT 2) OFFSET (SELECT 1)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM nums ORDER BY id LIMIT (SELECT 1) OFFSET (SELECT 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT n.id, p.a FROM nums n JOIN pairs p ON p.a = (SELECT max(v) FROM nums WHERE id = n.id) ORDER BY n.id, p.a NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT a FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1) IN (SELECT a FROM pairs)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT CASE (SELECT a, b FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST LIMIT 1) WHEN (1, 'x') THEN 'yes' ELSE 'no' END", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (a, b) BETWEEN (SELECT 1, 'x') AND (SELECT 2, 'y') FROM pairs ORDER BY a NULLS FIRST, b NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT b FROM (SELECT nums.v AS b)) FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM nums GROUP BY grp HAVING count(*) IN (SELECT 1) ORDER BY grp NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM nums WHERE (SELECT x) = 1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM nums ORDER BY (SELECT x) LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.a = x) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS b FROM nums WHERE EXISTS (SELECT 1 FROM pairs WHERE pairs.b = b) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id AS x FROM nums WHERE id IN (SELECT x) ORDER BY id", parameters: [], ordered: true),
  ]
  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let error_cases: List[ErrorCase] = [
    ErrorCase(sql: "SELECT (SELECT a, b FROM pairs)", parameters: []),
    ErrorCase(sql: "SELECT (SELECT a, b FROM pairs WHERE 0)", parameters: []),
    ErrorCase(sql: "SELECT (SELECT missing FROM nums)", parameters: []),
    ErrorCase(sql: "SELECT * FROM (SELECT missing FROM nums)", parameters: []),
    ErrorCase(sql: "SELECT * FROM (SELECT * FROM missing_t)", parameters: []),
    ErrorCase(sql: "SELECT 1 IN missing_tbl", parameters: []),
    ErrorCase(sql: "SELECT * FROM nums WHERE (SELECT a, b FROM pairs)", parameters: []),
    ErrorCase(sql: "SELECT * FROM nums WHERE EXISTS (SELECT missing FROM nums)", parameters: []),
    ErrorCase(sql: "SELECT (SELECT a FROM nums ORDER BY missing)", parameters: []),
    ErrorCase(sql: "SELECT 1 WHERE EXISTS (SELECT abs(1, 2))", parameters: []),
    ErrorCase(sql: "SELECT (SELECT v FROM nums n1, nums n2)", parameters: []),
    ErrorCase(sql: "SELECT (a, b) = (SELECT a FROM pairs) FROM pairs", parameters: []),
    ErrorCase(sql: "SELECT (a, b) = (SELECT a, b, 3 FROM pairs) FROM pairs", parameters: []),
    ErrorCase(sql: "SELECT CAST((SELECT a, b FROM pairs) AS TEXT)", parameters: []),
    ErrorCase(sql: "SELECT 1 IN (SELECT a, b FROM pairs)", parameters: []),
    ErrorCase(sql: "SELECT (a, b) IN (SELECT a FROM pairs) FROM pairs", parameters: []),
    ErrorCase(sql: "SELECT (SELECT a, b FROM pairs) = 1", parameters: []),
    ErrorCase(sql: "SELECT 1 = (SELECT a, b FROM pairs)", parameters: []),
    ErrorCase(sql: "SELECT * FROM nums, (SELECT a FROM pairs WHERE pairs.a = nums.id)", parameters: []),
    ErrorCase(sql: "SELECT * FROM (SELECT 1) AS s WHERE s.missing = 1", parameters: []),
    ErrorCase(sql: "SELECT x.* FROM (SELECT 1 AS x)", parameters: []),
    ErrorCase(sql: "SELECT (SELECT a FROM pairs) FROM nums WHERE 1 IN (SELECT a, b FROM pairs)", parameters: []),
    ErrorCase(sql: "SELECT id FROM nums ORDER BY id LIMIT (SELECT abs(-9223372036854775808))", parameters: []),
    ErrorCase(sql: "SELECT 1 IN (SELECT abs(-9223372036854775808))", parameters: []),
    ErrorCase(sql: "SELECT 1 WHERE (SELECT a, b FROM pairs WHERE 0) IS NULL", parameters: []),
    ErrorCase(sql: "SELECT id AS x, (SELECT x) FROM nums", parameters: []),
    ErrorCase(sql: "SELECT 1 IN nums", parameters: []),
  ]
  for item in error_cases {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let refusals: List[RefusalCase] = [
    RefusalCase(sql: "SELECT 1 UNION SELECT 2", feature: "compound select"),
    RefusalCase(sql: "WITH c AS (SELECT 1) SELECT * FROM c", feature: "common table expression"),
    RefusalCase(sql: "SELECT row_number() OVER () FROM nums", feature: "window function"),
    RefusalCase(sql: "SELECT json_extract('{}','$')", feature: "json function"),
    RefusalCase(sql: "SELECT (SELECT 1 UNION SELECT 2)", feature: "compound select"),
    RefusalCase(sql: "SELECT (WITH c AS (SELECT 1) SELECT * FROM c)", feature: "common table expression"),
    RefusalCase(sql: "SELECT (SELECT row_number() OVER ())", feature: "window function"),
    RefusalCase(sql: "SELECT (SELECT json_extract('{}','$'))", feature: "json function"),
  ]
  for item in refusals {
    tally.fixed_queries += 1
    tally = expect_refusal(tally, connection_in, item.sql, item.feature)?
  }

  let depth_bounds = transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 2, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
  let depth_connection = make_connection(snapshot, loaded, depth_bounds, last_rowid, changes, total_changes)
  let depth_ok_select = parse_select("SELECT (SELECT (SELECT 1))")?
  let depth_ok_outcome = run_native(depth_connection, depth_ok_select, [])
  assert depth_ok_outcome.ok and depth_ok_outcome.rows.len() == 1, "subquery depth within limits.expression_depth succeeds"
  var depth_refused = false
  let depth_bad_select = parse_select("SELECT (SELECT (SELECT (SELECT 1)))")?
  let depth_bad_outcome = run_native(depth_connection, depth_bad_select, [])
  if !depth_bad_outcome.ok {
    let err = depth_bad_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "expression_depth" { depth_refused = true },
      else => {},
    }
  }
  assert depth_refused, "nested subqueries beyond limits.expression_depth fail ResourceLimit"
  var from_depth_refused = false
  let from_bad_select = parse_select("SELECT * FROM (SELECT * FROM (SELECT * FROM (SELECT 1)))")?
  let from_bad_outcome = run_native(depth_connection, from_bad_select, [])
  if !from_bad_outcome.ok {
    let err = from_bad_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "expression_depth" { from_depth_refused = true },
      else => {},
    }
  }
  assert from_depth_refused, "nested FROM subqueries beyond limits.expression_depth fail ResourceLimit"

  let tight_connection = make_connection(snapshot, loaded, limits(2), last_rowid, changes, total_changes)
  var in_limit_refused = false
  let in_tight = parse_select("SELECT 1 IN (SELECT a FROM pairs)")?
  let in_tight_outcome = run_native(tight_connection, in_tight, [])
  if !in_tight_outcome.ok {
    let err = in_tight_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { in_limit_refused = true },
      else => {},
    }
  }
  assert in_limit_refused, "IN subquery beyond limits.sort_rows fails ResourceLimit"
  var in_table_refused = false
  let in_table_tight = parse_select("SELECT 1 IN single")?
  let in_table_tight_outcome = run_native(tight_connection, in_table_tight, [])
  if !in_table_tight_outcome.ok {
    let err = in_table_tight_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { in_table_refused = true },
      else => {},
    }
  }
  assert in_table_refused, "IN table name beyond limits.sort_rows fails ResourceLimit"
  let scalar_tight = parse_select("SELECT (SELECT a FROM pairs)")?
  let scalar_tight_outcome = run_native(tight_connection, scalar_tight, [])
  assert scalar_tight_outcome.ok and scalar_tight_outcome.rows.len() == 1 and same_value(scalar_tight_outcome.rows[0][0], value.SqlInt(1)), "scalar subquery returns its first row within limits.sort_rows"
  let exists_tight = parse_select("SELECT EXISTS (SELECT a FROM pairs)")?
  let exists_tight_outcome = run_native(tight_connection, exists_tight, [])
  assert exists_tight_outcome.ok and same_value(exists_tight_outcome.rows[0][0], value.SqlInt(1)), "EXISTS stops at the first row within limits.sort_rows"
  let empty_in_tight = parse_select("SELECT 1 NOT IN (SELECT a FROM pairs WHERE a > 100)")?
  let empty_in_tight_outcome = run_native(tight_connection, empty_in_tight, [])
  assert empty_in_tight_outcome.ok and same_value(empty_in_tight_outcome.rows[0][0], value.SqlInt(1)), "empty IN subquery fits limits.sort_rows"
  print f"depth_limit_refusal={depth_refused} from_depth_refusal={from_depth_refused} in_sort_refusal={in_limit_refused} in_table_refusal={in_table_refused}"
  tally.comparisons += 5

  let random_select = parse_select("SELECT (SELECT randomblob(4)) FROM nums ORDER BY id")?
  let random_outcome = run_native(connection_in, random_select, [])
  assert random_outcome.ok and random_outcome.rows.len() == 8, "uncorrelated scalar subquery evaluates over every row"
  var first_blob = value.SqlNull
  var blob_ok = true
  var row_index = 0
  while row_index < random_outcome.rows.len() {
    let cell = random_outcome.rows[row_index][0]
    if row_index == 0 { first_blob = cell }
    if !same_value(cell, first_blob) { blob_ok = false }
    match cell {
      value.SqlBlob(data) => if data.len() != 4 { blob_ok = false },
      else => { blob_ok = false },
    }
    row_index += 1
  }
  assert blob_ok, "uncorrelated subquery with randomblob runs once per statement"
  let nested_random_select = parse_select("SELECT id, (SELECT (SELECT randomblob(4)) FROM pairs WHERE pairs.a = nums.id) FROM nums WHERE id <= 5 ORDER BY id")?
  let nested_random_outcome = run_native(connection_in, nested_random_select, [])
  assert nested_random_outcome.ok and nested_random_outcome.rows.len() == 5, "nested correlated subquery rows"
  var nested_first = nested_random_outcome.rows[0][1]
  var nested_ok = true
  for row in nested_random_outcome.rows {
    if !same_value(row[1], nested_first) { nested_ok = false }
    match row[1] {
      value.SqlBlob(data) => if data.len() != 4 { nested_ok = false },
      else => { nested_ok = false },
    }
  }
  assert nested_ok, "uncorrelated subquery nested in a correlated subquery runs once per statement"
  print f"uncorrelated_random_once={blob_ok} nested_once={nested_ok}"
  tally.comparisons += 2

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999)], [value.SqlInt(2)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let random_count = 1100
  var seed = 20261227
  var random_index = 0
  while random_index < random_count {
    let generated = gen_subquery_query(seed)
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 1000 {
    print "SUBQUERY REFERENCE FAILED: fewer than 1000 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "SUBQUERY REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "SUBQUERY REFERENCE FAILED"
    exit 1
  }
  print "SUBQUERY REFERENCE PASSED"
  exit 0
}
