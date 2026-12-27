##! Reference comparison of window functions with SQLite 3.54.1 over synthetic tables and views: fixed queries for built-in and aggregate windows, ROWS/RANGE/GROUPS frames with EXCLUDE, named windows and windows over grouped queries, SQLite error cases, resource limits and seeded random window queries.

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
type FixedCase = {sql: Str, parameters: List[value.Value], ordered: Bool}
type ErrorCase = {sql: Str, parameters: List[value.Value]}
type RefusalCase = {sql: Str, feature: Str}
type NativeOutcome = {ok: Bool, columns: List[Str], rows: List[List[value.Value]], error: failure.DbError?}
type ErrorView = {kind: Str, message: Str}
type DrawInt = {value: Int, state: Int}
type GenOut = {sql: Str, state: Int}
type AggGen = {sql: Str, uses_minmax: Bool, state: Int}
type TableGen = {name: Str, cols: List[Str], texts: List[Str], nums: List[Str]}
type RandQuery = {sql: Str, ordered: Bool, state: Int}
type TablePick = {table: TableGen, state: Int}

const LITERALS: List[Str] = [
  "NULL", "0", "1", "2", "3", "-1", "5", "10", "0.5", "1.5", "-0.5",
  "'a'", "'A'", "'b'", "'B'", "'x'", "''", "'1'", "'2.5'",
]

pure limits(sort_rows: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: sort_rows)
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
    return "rows=" + show_value_rows(outcome.rows)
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

proc to_db_error(error: Error) -> failure.DbError {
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
        return Ok(report_mismatch(tally, sql_text, "native failed [" + show_native(native) + "] sqlite rows=" + f"{oracle.rows.len()}"))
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
          if native.columns[col_index] != oracle.columns[col_index] { names_ok = false }
          col_index += 1
        }
        if !names_ok {
          tally = report_mismatch(tally, sql_text, "column names native=[" + native.columns.join("|") + "] sqlite=[" + oracle.columns.join("|") + "]")
        }
      }
      let matched = if ordered {
        rows_match_ordered(expected_rows, native.rows)
      } else {
        rows_match_unordered(expected_rows, native.rows)
      }
      if !matched {
        let detail = "rows differ ordered=" + f"{ordered}" + " native=" + show_native(native) + " sqlite=" + show_value_rows(expected_rows)
        tally = report_mismatch(tally, sql_text, detail)
      }
    },
  }
  Ok(tally)
}

proc compare_error(tally_in: Tally, connection_in: connection.Connection, db, sql_text: Str, parameters: List[value.Value]) -> Result[Tally] {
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
    Ok(oracle) => {
      return Ok(report_mismatch(tally, sql_text, "sqlite succeeded with " + f"{oracle.rows.len()}" + " rows but error expected"))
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
  let cell: SqlCell = rows[0][0]
  let dynamic: Any = cell
  let version = if dynamic is Str { dynamic } else { "" }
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
    "CREATE TABLE emp(id INTEGER PRIMARY KEY, dept TEXT COLLATE NOCASE, name TEXT, salary INTEGER, hired INTEGER)",
    "INSERT INTO emp VALUES (1,'eng','Alice',100,2019),(2,'ENG','bob',80,2020),(3,'sales','Carol',90,2018),(4,'sales','dave',80,2021),(5,'eng','Eve',NULL,2020),(6,'ops','frank',60,NULL),(7,'sales','grace',80,2019),(8,NULL,'heidi',90,2022)",
    "CREATE TABLE ties(id INTEGER PRIMARY KEY, v INTEGER)",
    "INSERT INTO ties VALUES (1,1),(2,1),(3,1),(4,2),(5,2),(6,3)",
    "CREATE TABLE nums(id INTEGER PRIMARY KEY, n INTEGER, r REAL)",
    "INSERT INTO nums VALUES (1,1,0.5),(2,2,1.5),(3,3,2.5),(4,4,3.5),(5,5,4.5)",
    "CREATE TABLE grp(id INTEGER PRIMARY KEY, grp INTEGER, v INTEGER, s TEXT COLLATE NOCASE, w REAL)",
    "INSERT INTO grp VALUES (1,1,10,'a',1.5),(2,1,20,'A',NULL),(3,1,5,'b',2.5),(4,2,5,'b',2.5),(5,2,NULL,NULL,0.0),(6,3,10,'c',-0.5),(7,3,NULL,'a',1.5)",
    "CREATE TABLE mixed(id INTEGER PRIMARY KEY, x)",
    "INSERT INTO mixed VALUES (1,1),(2,1.5),(3,'abc'),(4,NULL),(5,x'00ff')",
    "CREATE TABLE all_null(grp TEXT, v INTEGER)",
    "INSERT INTO all_null VALUES ('x',NULL),('x',NULL),('y',1)",
    "CREATE TABLE empty_t(a INTEGER, b TEXT COLLATE NOCASE)",
    "CREATE TABLE overflow_t(k INTEGER)",
    "INSERT INTO overflow_t VALUES (9223372036854775807),(9223372036854775807)",
    "CREATE TABLE big(k INTEGER)",
    "INSERT INTO big VALUES (9223372036854775807),(-9223372036854775808),(0),(NULL)",
    "CREATE VIEW v_emp AS SELECT id, dept, name, salary FROM emp",
    "CREATE VIEW v_win AS SELECT id, row_number() OVER (ORDER BY id) AS rn, sum(salary) OVER (PARTITION BY dept) AS total FROM emp",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  db.close()?
  Ok(())
}

pure draw_below(state_in: Int, bound: Int) -> DrawInt {
  var state = (state_in * 1103515245 + 12345) % 2147483647
  if state < 0 { state += 2147483647 }
  DrawInt(value: state % bound, state: state)
}

pure pick_from(state_in: Int, items: List[Str]) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

pure window_call_sql(kind: Int, state_in: Int, cols: List[Str], texts: List[Str], nums: List[Str], has_id: Bool) -> GenOut {
  let state = state_in
  if kind == 0 { return GenOut(sql: "row_number()", state: state) }
  if kind == 1 { return GenOut(sql: "rank()", state: state) }
  if kind == 2 { return GenOut(sql: "dense_rank()", state: state) }
  if kind == 3 { return GenOut(sql: "percent_rank()", state: state) }
  if kind == 4 { return GenOut(sql: "cume_dist()", state: state) }
  if kind == 5 {
    let draw = draw_below(state, 4)
    return GenOut(sql: f"ntile({draw.value + 1})", state: draw.state)
  }
  if kind == 6 or kind == 7 {
    let name = if kind == 6 { "lag" } else { "lead" }
    let col = pick_from(state, cols)
    let off = draw_below(col.state, 4)
    if off.value == 0 { return GenOut(sql: f"{name}({col.sql})", state: off.state) }
    let offset = off.value - 1
    let default_draw = draw_below(off.state, 3)
    if default_draw.value == 0 { return GenOut(sql: f"{name}({col.sql}, {offset})", state: default_draw.state) }
    if default_draw.value == 1 { return GenOut(sql: f"{name}({col.sql}, {offset}, -1)", state: default_draw.state) }
    return GenOut(sql: f"{name}({col.sql}, {offset}, 'none')", state: default_draw.state)
  }
  if kind == 8 or kind == 9 {
    let name = if kind == 8 { "first_value" } else { "last_value" }
    let col = pick_from(state, cols)
    return GenOut(sql: f"{name}({col.sql})", state: col.state)
  }
  if kind == 10 {
    let col = pick_from(state, cols)
    let pos = draw_below(col.state, 3)
    return GenOut(sql: f"nth_value({col.sql}, {pos.value + 1})", state: pos.state)
  }
  if kind == 11 { return GenOut(sql: "count(*)", state: state) }
  if kind == 12 {
    let col = pick_from(state, cols)
    return GenOut(sql: f"count({col.sql})", state: col.state)
  }
  if kind == 13 {
    let col = pick_from(state, nums)
    return GenOut(sql: f"sum({col.sql})", state: col.state)
  }
  if kind == 14 {
    let col = pick_from(state, nums)
    return GenOut(sql: f"total({col.sql})", state: col.state)
  }
  if kind == 15 {
    let col = pick_from(state, nums)
    return GenOut(sql: f"avg({col.sql})", state: col.state)
  }
  if kind == 16 or kind == 17 {
    let name = if kind == 16 { "min" } else { "max" }
    let col = pick_from(state, cols)
    return GenOut(sql: f"{name}({col.sql})", state: col.state)
  }
  if kind == 18 {
    let col = pick_from(state, texts)
    return GenOut(sql: f"group_concat({col.sql}, ',')", state: col.state)
  }
  let col = pick_from(state, texts)
  return GenOut(sql: f"string_agg({col.sql}, '-')", state: col.state)
}

pure over_sql(state_in: Int, cols: List[Str], text_cols: List[Str], num_cols: List[Str], allow_range: Bool) -> GenOut {
  var sql = ""
  var state = state_in
  let partition_draw = draw_below(state, 3)
  state = partition_draw.state
  if partition_draw.value > 0 {
    var parts: List[Str] = []
    var count = partition_draw.value
    while count > 0 {
      let pick = pick_from(state, cols)
      state = pick.state
      parts += [pick.sql]
      count -= 1
    }
    sql += "PARTITION BY " + parts.join(", ")
  }
  let order_draw = draw_below(state, 4)
  state = order_draw.state
  var primary_count = 0
  if order_draw.value == 1 or order_draw.value == 2 { primary_count = 1 } else if order_draw.value == 3 { primary_count = 2 }
  var order_terms: List[Str] = []
  var cursor = 0
  while cursor < primary_count {
    let col = pick_from(state, cols)
    state = col.state
    let dir = draw_below(state, 2)
    state = dir.state
    let nulls = draw_below(state, 3)
    state = nulls.state
    var term = col.sql
    if dir.value == 1 { term += " DESC" }
    if nulls.value == 1 { term += " NULLS FIRST" } else if nulls.value == 2 { term += " NULLS LAST" }
    order_terms += [term]
    cursor += 1
  }
  order_terms += ["id ASC"]
  sql += " ORDER BY " + order_terms.join(", ")
  let frame_draw = draw_below(state, 4)
  state = frame_draw.state
  if frame_draw.value > 0 {
    let unit_pick = draw_below(state, 3)
    state = unit_pick.state
    var unit = "ROWS"
    if unit_pick.value == 1 { unit = "GROUPS" } else if unit_pick.value == 2 { unit = "RANGE" }
    let start_rank = draw_below(state, 4)
    state = start_rank.state
    let end_rank_draw = draw_below(state, 5 - start_rank.value)
    state = end_rank_draw.state
    let end_rank = start_rank.value + end_rank_draw.value
    let offset_ok = allow_range and order_terms.len() == 1
    let use_offsets = unit == "RANGE" and offset_ok
    var start_bound = "UNBOUNDED PRECEDING"
    if start_rank.value == 1 { start_bound = if unit == "RANGE" and !use_offsets { "CURRENT ROW" } else { "1 PRECEDING" } } else if start_rank.value == 2 { start_bound = "CURRENT ROW" } else if start_rank.value == 3 { start_bound = if unit == "RANGE" and !use_offsets { "CURRENT ROW" } else { "1 FOLLOWING" } }
    var end_bound = "UNBOUNDED FOLLOWING"
    if end_rank == 1 { end_bound = if unit == "RANGE" and !use_offsets { "CURRENT ROW" } else { "1 PRECEDING" } } else if end_rank == 2 { end_bound = "CURRENT ROW" } else if end_rank == 3 { end_bound = if unit == "RANGE" and !use_offsets { "CURRENT ROW" } else { "1 FOLLOWING" } }
    let exclude_pick = draw_below(state, 4)
    state = exclude_pick.state
    var exclude = ""
    if exclude_pick.value == 1 { exclude = " EXCLUDE CURRENT ROW" } else if exclude_pick.value == 2 { exclude = " EXCLUDE GROUP" } else if exclude_pick.value == 3 { exclude = " EXCLUDE TIES" }
    sql += " " + unit + " BETWEEN " + start_bound + " AND " + end_bound + exclude
  }
  return GenOut(sql: sql, state: state)
}

pure pick_table(state_in: Int) -> TablePick {
  let tables: List[TableGen] = [
    TableGen(name: "emp", cols: ["id", "dept", "name", "salary", "hired"], texts: ["dept", "name"], nums: ["id", "salary", "hired"]),
    TableGen(name: "ties", cols: ["id", "v"], texts: [], nums: ["id", "v"]),
    TableGen(name: "nums", cols: ["id", "n", "r"], texts: [], nums: ["id", "n", "r"]),
    TableGen(name: "grp", cols: ["id", "grp", "v", "s", "w"], texts: ["s"], nums: ["id", "grp", "v", "w"]),
  ]
  let draw = draw_below(state_in, tables.len())
  TablePick(table: tables[draw.value], state: draw.state)
}

pure gen_random_window(state_in: Int) -> RandQuery {
  let table_pick = pick_table(state_in)
  let table = table_pick.table
  var state = table_pick.state
  let kind_draw = draw_below(state, 20)
  state = kind_draw.state
  let call = window_call_sql(kind_draw.value, state, table.cols, if table.texts.len() > 0 { table.texts } else { table.cols }, table.nums, true)
  state = call.state
  let over = over_sql(state, table.cols, table.texts, table.nums, true)
  state = over.state
  var sql = f"SELECT id, {call.sql} OVER ({over.sql}) AS w FROM {table.name} ORDER BY id"
  let second_draw = draw_below(state, 100)
  state = second_draw.state
  if second_draw.value < 35 {
    let kind_two = draw_below(state, 20)
    state = kind_two.state
    let call_two = window_call_sql(kind_two.value, state, table.cols, if table.texts.len() > 0 { table.texts } else { table.cols }, table.nums, true)
    state = call_two.state
    let over_two = over_sql(state, table.cols, table.texts, table.nums, true)
    state = over_two.state
    sql = f"SELECT id, {call.sql} OVER ({over.sql}) AS w1, {call_two.sql} OVER ({over_two.sql}) AS w2 FROM {table.name} ORDER BY id"
  }
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_grouped_window(state_in: Int) -> RandQuery {
  var state = state_in
  let agg_draw = draw_below(state, 5)
  state = agg_draw.state
  var agg = "count(*)"
  if agg_draw.value == 1 { agg = "sum(v)" } else if agg_draw.value == 2 { agg = "min(v)" } else if agg_draw.value == 3 { agg = "max(v)" } else if agg_draw.value == 4 { agg = "avg(v)" }
  let partition_draw = draw_below(state, 2)
  state = partition_draw.state
  var partition = ""
  if partition_draw.value == 1 { partition = "PARTITION BY grp " }
  let order_draw = draw_below(state, 3)
  state = order_draw.state
  var order = "ORDER BY grp"
  if order_draw.value == 1 { order = "ORDER BY " + agg + ", grp" }
  if order_draw.value == 2 { order = "ORDER BY " + agg + " DESC, grp" }
  let call_draw = draw_below(state, 4)
  state = call_draw.state
  var call = "rank()"
  if call_draw.value == 1 { call = "row_number()" } else if call_draw.value == 2 { call = "dense_rank()" } else if call_draw.value == 3 { call = "sum(" + agg + ")" }
  let over_body = partition + order
  let trimmed = over_body.trim()
  let sql = f"SELECT grp, {agg}, {call} OVER ({trimmed}) AS w FROM grp GROUP BY grp ORDER BY grp"
  RandQuery(sql: sql, ordered: true, state: state)
}

pure gen_named_window(state_in: Int) -> RandQuery {
  var state = state_in
  let spec_draw = draw_below(state, 2)
  state = spec_draw.state
  let base = over_sql(state, ["id", "v"], [], ["id", "v"], true)
  state = base.state
  let call_pick = draw_below(state, 6)
  state = call_pick.state
  var call = "row_number()"
  if call_pick.value == 1 { call = "rank()" } else if call_pick.value == 2 { call = "sum(v)" } else if call_pick.value == 3 { call = "avg(v)" } else if call_pick.value == 4 { call = "lag(v, 1, -1)" } else if call_pick.value == 5 { call = "count(*)" }
  if spec_draw.value == 1 {
    let inner_draw = draw_below(state, 2)
    state = inner_draw.state
    var inner = "ORDER BY id"
    if inner_draw.value == 1 { inner = "ORDER BY v DESC, id" }
    let sql2 = f"SELECT id, {call} OVER (w {inner}) AS w2 FROM ties WINDOW w AS (PARTITION BY v) ORDER BY id"
    return RandQuery(sql: sql2, ordered: true, state: state)
  }
  let sql = f"SELECT id, {call} OVER w FROM ties WINDOW w AS ({base.sql}) ORDER BY id"
  RandQuery(sql: sql, ordered: true, state: state)
}

proc main() {
  let base = p".work/tmp"
  let _ = base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let root_path = root.host_path()?
  let main_path = root_path / "windows.db"
  build_schema(main_path)?

  let snapshot = source.open_quiescent(main_path)?
  let loaded = catalog.load(snapshot, limits(1000))?
  let db = sqlite.open(main_path)?
  check_sqlite_version(db)?
  let state_rows = db.query("SELECT changes(), total_changes(), last_insert_rowid()", [])?.rows
  let last_cell: SqlCell = state_rows[0][2]
  let changes_cell: SqlCell = state_rows[0][0]
  let total_cell: SqlCell = state_rows[0][1]
  let last_rowid = if last_cell == null { 0 } else { let d: Any = last_cell; if d is Int { d } else { 0 } }
  let changes = if changes_cell == null { 0 } else { let d: Any = changes_cell; if d is Int { d } else { 0 } }
  let total_changes = if total_cell == null { 0 } else { let d: Any = total_cell; if d is Int { d } else { 0 } }
  let bounds = limits(1000)
  let connection_in = make_connection(snapshot, loaded, bounds, last_rowid, changes, total_changes)
  var tally = Tally(comparisons: 0, fixed_queries: 0, random_queries: 0, mismatches: 0, reported: 0, refusals: 0)

  let fixed: List[FixedCase] = [
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY v) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, dense_rank() OVER (ORDER BY v) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, percent_rank() OVER (ORDER BY v) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, cume_dist() OVER (ORDER BY v) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY v DESC) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, ntile(2) OVER (ORDER BY v, id) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, ntile(4) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, ntile(8) OVER (PARTITION BY dept ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(salary) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lead(salary) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(salary, 2, -1) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lead(salary, 2, 0) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(salary, -1) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(salary, 0) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(name, 1, 'none') OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, first_value(salary) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, last_value(name) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, last_value(salary) OVER (ORDER BY salary, id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, nth_value(salary, 2) OVER (ORDER BY salary, id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, nth_value(salary, 2) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, nth_value(salary, 99) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, first_value(name) OVER (PARTITION BY dept ORDER BY salary NULLS LAST, id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (PARTITION BY dept ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(*) OVER () FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(salary) OVER () FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, avg(salary) OVER (PARTITION BY dept) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, min(salary) OVER (PARTITION BY dept), max(salary) OVER (PARTITION BY dept) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, total(salary) OVER () FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, group_concat(name, ',') OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, string_agg(name, '-') OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) FILTER (WHERE salary > 80) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(*) OVER (PARTITION BY dept COLLATE BINARY) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(*) OVER (PARTITION BY dept COLLATE NOCASE) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY name COLLATE NOCASE, id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, dense_rank() OVER (ORDER BY name) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (PARTITION BY dept ORDER BY salary DESC, id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY hired NULLS FIRST, id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY NULL) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY id ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY id ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v RANGE BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(n) OVER (ORDER BY n RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, avg(r) OVER (ORDER BY n RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM nums ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v GROUPS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE CURRENT ROW) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE GROUP) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE TIES) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE NO OTHERS) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (ORDER BY v GROUPS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE GROUP) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, total(v) OVER (ORDER BY id ROWS BETWEEN 1 FOLLOWING AND 1 FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (PARTITION BY v IS NULL ORDER BY id) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (PARTITION BY NULL) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER () FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT row_number() OVER (ORDER BY a) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rank() OVER (ORDER BY a) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(a) OVER () FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), row_number() OVER () FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(sum(a)) OVER () FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(row_number() OVER ()), typeof(rank() OVER ()), typeof(percent_rank() OVER ()), typeof(cume_dist() OVER ()), typeof(ntile(2) OVER ()) FROM emp LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(sum(salary) OVER ()), typeof(avg(salary) OVER ()), typeof(total(salary) OVER ()) FROM emp LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT percent_rank() OVER (ORDER BY a), cume_dist() OVER (ORDER BY a) FROM (SELECT 1 AS a)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT row_number() OVER ()", parameters: [], ordered: true),
    FixedCase(sql: "SELECT rank() OVER (ORDER BY sum(salary)) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT row_number() OVER w FROM emp WHERE 0 WINDOW w AS (ORDER BY id)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER w FROM emp WINDOW w AS (ORDER BY id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER w FROM emp WINDOW w AS (PARTITION BY dept ORDER BY id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER w, count(*) OVER w FROM emp WINDOW w AS (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER w2 FROM ties WINDOW w1 AS (ORDER BY v, id), w2 AS (w1 ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (w ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM emp WINDOW w AS (PARTITION BY dept ORDER BY id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER (w ORDER BY id) FROM ties WINDOW w AS (PARTITION BY v) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER w FROM ties WINDOW w AS (ORDER BY v GROUPS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, lag(v) OVER w FROM ties WINDOW w AS (PARTITION BY v ORDER BY id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER w FROM ties WINDOW w AS (ORDER BY v) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(*) OVER w FROM emp WINDOW w AS (PARTITION BY dept) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER empty_w FROM emp WINDOW empty_w AS () ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER w FROM emp WINDOW w AS (ORDER BY id), W AS (ORDER BY id DESC) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER w FROM ties WINDOW w AS (PARTITION BY v), w AS (ORDER BY id) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER X FROM emp WINDOW x AS (ORDER BY id DESC) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER w2 FROM ties WINDOW w1 AS (ORDER BY v), w2 AS (w1 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (w ORDER BY salary) FROM emp WINDOW w AS (PARTITION BY dept) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (w ORDER BY salary DESC ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM emp WINDOW w AS (PARTITION BY dept) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT dept, sum(salary), rank() OVER (ORDER BY sum(salary)) FROM emp GROUP BY dept ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "SELECT dept, count(*), row_number() OVER (ORDER BY count(*), dept) FROM emp GROUP BY dept ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "SELECT dept, sum(salary), sum(sum(salary)) OVER () FROM emp GROUP BY dept ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "SELECT dept, sum(salary) AS s, rank() OVER (ORDER BY sum(salary) DESC) FROM emp GROUP BY dept ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*), min(v), rank() OVER (ORDER BY min(v), grp) FROM grp GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v) OVER (ORDER BY grp) FROM grp GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(sum(v)) OVER (ORDER BY grp) FROM grp GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v) AS s FROM grp GROUP BY grp HAVING count(*) > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM grp GROUP BY grp HAVING count(*) > 1 ORDER BY rank() OVER (ORDER BY count(*)), grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM grp GROUP BY grp ORDER BY rank() OVER (ORDER BY count(*), grp)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM grp GROUP BY grp ORDER BY count(*) DESC, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM grp GROUP BY grp ORDER BY count(*), grp", parameters: [], ordered: false),
    FixedCase(sql: "SELECT DISTINCT v, dense_rank() OVER (ORDER BY v) FROM (SELECT DISTINCT v FROM ties) ORDER BY v", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT dept, count(*) OVER () FROM emp ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER () FROM emp WHERE id > 100 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp ORDER BY id LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp ORDER BY id LIMIT 3 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY salary) AS r FROM emp WHERE salary IS NOT NULL ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) AS r FROM emp ORDER BY id DESC LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER () FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, abs(row_number() OVER (ORDER BY id)) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) + original_row FROM (SELECT id, row_number() OVER (ORDER BY id) AS original_row FROM emp) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY v) FROM (SELECT id, v FROM ties) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rn FROM (SELECT id, row_number() OVER (ORDER BY id) AS rn FROM emp) WHERE rn <= 2 ORDER BY rn", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM (SELECT row_number() OVER (ORDER BY id) AS rn FROM emp) WHERE rn > 6", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rn, total FROM v_win ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, rank() OVER (ORDER BY salary) FROM v_emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, (SELECT count(*) FROM ties) AS c, row_number() OVER (ORDER BY id) FROM emp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT k, rank() OVER (ORDER BY k) FROM big ORDER BY id", parameters: [], ordered: false),
    FixedCase(sql: "SELECT quote(x), rank() OVER (ORDER BY x) FROM mixed ORDER BY rank() OVER (ORDER BY x), id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) FILTER (WHERE v > 1) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, count(*) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM ties ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v), sum(v) OVER (PARTITION BY grp) FROM grp GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, min(v), count(*), row_number() OVER (PARTITION BY v IS NULL ORDER BY count(*), grp) FROM grp GROUP BY grp, v IS NULL ORDER BY grp, v IS NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) AS r FROM emp ORDER BY r + 0, id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER () FROM ties UNION ALL SELECT 99, NULL ORDER BY 1, 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM ties UNION ALL SELECT 99, 5 ORDER BY 1, 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(v) OVER w FROM ties WINDOW w AS (x ORDER BY v, id), x AS (PARTITION BY v) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id DESC) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (PARTITION BY dept ORDER BY id) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (PARTITION BY dept ORDER BY salary DESC, id) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id), row_number() OVER (ORDER BY salary DESC, id) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY salary DESC, id), row_number() OVER (ORDER BY id) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (ORDER BY id), row_number() OVER (ORDER BY id DESC) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (), row_number() OVER (ORDER BY id DESC) FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id), row_number() OVER () FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id DESC) FROM emp LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp LIMIT 2 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT dept, row_number() OVER (ORDER BY id) > 0 FROM emp", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id, v, row_number() OVER (ORDER BY v, id) FROM ties", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, row_number() OVER (PARTITION BY v ORDER BY id) FROM ties", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, rank() OVER (ORDER BY v DESC), row_number() OVER (ORDER BY id) FROM ties", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, row_number() OVER (ORDER BY id) FROM emp WHERE id <= 3", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, sum(salary) OVER (ORDER BY salary, id) FROM emp", parameters: [], ordered: true),
  ]
  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let error_cases: List[ErrorCase] = [
    ErrorCase(sql: "SELECT name FROM emp WHERE row_number() OVER () = 1", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM emp GROUP BY row_number() OVER ()", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM emp GROUP BY 1 ORDER BY 1", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER () FROM emp GROUP BY 1", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM emp GROUP BY dept HAVING row_number() OVER () > 0", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER () AS r FROM emp WHERE r = 1", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER () AS r FROM emp GROUP BY r", parameters: []),
    ErrorCase(sql: "SELECT sum(row_number() OVER ()) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(row_number() OVER ()) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (ORDER BY row_number() OVER ()) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY sum(salary) OVER ()) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT id FROM emp ORDER BY rank() OVER (ORDER BY sum(salary))", parameters: []),
    ErrorCase(sql: "SELECT sum(DISTINCT salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT count(DISTINCT salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary ORDER BY salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT group_concat(name, ',' ORDER BY name) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() FILTER (WHERE 1) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number(1) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number(1) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() FROM emp", parameters: []),
    ErrorCase(sql: "SELECT rank() FROM emp", parameters: []),
    ErrorCase(sql: "SELECT lag() OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT lag(salary, 1, 2, 3) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT nth_value(salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT nth_value(salary, 0) OVER (ORDER BY id) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT nth_value(salary, 2.5) OVER (ORDER BY id) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT ntile(0) OVER (ORDER BY id) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT ntile('a') OVER (ORDER BY id) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT min(salary, 1) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT max(salary, 1) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT abs(salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT foo(salary) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary, 1) OVER () FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id, salary RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT count(*) OVER (ROWS BETWEEN 2 FOLLOWING AND 1 PRECEDING) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id ROWS BETWEEN -1 PRECEDING AND CURRENT ROW) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id ROWS BETWEEN 1.5 PRECEDING AND CURRENT ROW) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND NULL FOLLOWING) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id RANGE BETWEEN -1 PRECEDING AND CURRENT ROW) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id RANGE BETWEEN CURRENT ROW AND 'x' FOLLOWING) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (GROUPS BETWEEN -1 PRECEDING AND CURRENT ROW) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id ROWS BETWEEN salary PRECEDING AND CURRENT ROW) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT sum(k) OVER () FROM overflow_t", parameters: []),
    ErrorCase(sql: "SELECT count(*), row_number() OVER () AS r FROM emp HAVING r = 1", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER missing_window FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (missing_window) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (missing_window ORDER BY id) FROM emp", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (w PARTITION BY dept) FROM emp WINDOW w AS (ORDER BY id)", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (w PARTITION BY dept) FROM emp WINDOW w AS ()", parameters: []),
    ErrorCase(sql: "SELECT row_number() OVER (w ORDER BY id) FROM emp WINDOW w AS (ORDER BY id)", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (w ORDER BY id) FROM emp WINDOW w AS (ROWS BETWEEN CURRENT ROW AND CURRENT ROW)", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (w ROWS BETWEEN CURRENT ROW AND CURRENT ROW) FROM emp WINDOW w AS (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)", parameters: []),
    ErrorCase(sql: "SELECT 1 FROM emp WINDOW w AS (ORDER BY id), x AS (w ORDER BY salary)", parameters: []),
    ErrorCase(sql: "SELECT 1 FROM emp WINDOW w AS (ORDER BY id), x AS (w PARTITION BY salary)", parameters: []),
    ErrorCase(sql: "SELECT rank() OVER (ORDER BY a ROWS BETWEEN CURRENT ROW AND 1 PRECEDING) FROM empty_t", parameters: []),
    ErrorCase(sql: "SELECT sum(salary) OVER (ORDER BY id) FROM emp LIMIT row_number() OVER ()", parameters: []),
  ]
  for item in error_cases {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let fixed_count = 0
  var seed = 20261227
  let random_total = 420
  var index = 0
  while index < random_total {
    var generated = RandQuery(sql: "", ordered: true, state: seed)
    if index % 7 == 0 {
      generated = gen_grouped_window(seed)?
    } else if index % 7 == 1 {
      generated = gen_named_window(seed)?
    } else {
      generated = gen_random_window(seed)?
    }
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    index += 1
  }

  let tight_connection = make_connection(snapshot, loaded, limits(3), last_rowid, changes, total_changes)
  let tight_select = parse_select("SELECT id, sum(v) OVER (ORDER BY id) FROM ties ORDER BY id")?
  let tight_outcome = run_native(tight_connection, tight_select, [])
  var limit_refused = false
  if !tight_outcome.ok {
    let err = tight_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { limit_refused = true },
      else => {},
    }
  }
  assert limit_refused, "window over limits.sort_rows fails ResourceLimit"
  let allowed_connection = make_connection(snapshot, loaded, limits(6), last_rowid, changes, total_changes)
  let allowed_select = parse_select("SELECT id, row_number() OVER (PARTITION BY v ORDER BY id) FROM ties ORDER BY id")?
  let allowed_outcome = run_native(allowed_connection, allowed_select, [])
  assert allowed_outcome.ok, "partitions within the row limit are computed"
  assert allowed_outcome.rows.len() == 6, "window preserves row count"
  print f"window_limit_refusal={limit_refused} allowed={allowed_outcome.rows.len()}"
  tally.comparisons += 2

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 300 {
    print "WINDOW REFERENCE FAILED: fewer than 300 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "WINDOW REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "WINDOW REFERENCE FAILED"
    exit 1
  }
  print "WINDOW REFERENCE PASSED"
  exit 0
}
