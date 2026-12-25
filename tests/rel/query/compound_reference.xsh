##! Reference comparison of compound SELECT execution with SQLite 3.54.1 over synthetic databases: UNION, UNION ALL, INTERSECT, EXCEPT, multi-term precedence, collations, mixed storage classes, VALUES terms, compound ORDER BY and LIMIT/OFFSET, subqueries and views containing compounds, fixed error messages, resource limits and seeded random queries.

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
type RandQuery = {sql: Str, ordered: Bool, state: Int}

pure limits(sort_rows: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: sort_rows)
}

pure bounds_with(compound_terms: Int, sort_rows: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: compound_terms, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: sort_rows)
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
      return Ok(report_mismatch(tally, sql_text, "test SQL did not parse"))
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
    "CREATE TABLE t1(id INTEGER PRIMARY KEY, n INTEGER, s TEXT COLLATE NOCASE, b TEXT COLLATE RTRIM, x)",
    "INSERT INTO t1 VALUES (1,2,'Alpha','a ',1),(2,3,'alpha','a','1'),(3,NULL,'beta','b',2.0),(4,5,'BETA','b ',NULL),(5,0,NULL,'c',x'31'),(6,-1,'gamma','g','abc')",
    "CREATE TABLE t2(id INTEGER, n INTEGER, s TEXT COLLATE BINARY, b TEXT COLLATE NOCASE, x)",
    "INSERT INTO t2 VALUES (1,2,'Alpha','a ','1'),(2,4,'ALPHA','a',2),(3,NULL,'delta','d ',3.5),(7,5,'beta','B',NULL),(1,2,'Alpha','a ','1')",
    "CREATE TABLE empty_t(a INTEGER, b TEXT COLLATE NOCASE)",
    "CREATE TABLE g(k TEXT COLLATE NOCASE, n INTEGER)",
    "INSERT INTO g VALUES ('a',1),('A',2),('b',3),('B',4),('c',5)",
    "CREATE VIEW v_compound AS SELECT id, s FROM t1 WHERE n IS NOT NULL UNION ALL SELECT id, s FROM t2 WHERE n IS NOT NULL",
    "CREATE VIEW v_top AS SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 DESC LIMIT 4",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  db.close()?
  Ok(())
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> DrawInt {
  let state = next_random(state_in)
  DrawInt(value: state % bound, state: state)
}

pure pick_str(state_in: Int, items: List[Str]) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

const TABLE_EXPRS: List[Str] = [
  "id", "n", "s", "b", "x", "id + 0", "n * 2", "coalesce(n, 0)", "s COLLATE BINARY", "b COLLATE NOCASE", "abs(n)", "lower(s)", "NULL", "1", "2.0", "'a'", "'A'",
]

const CONST_EXPRS: List[Str] = ["1", "2", "3", "0", "-1", "1.0", "2.5", "NULL", "'a'", "'A'", "'b'", "'1'", "x'31'"]

pure gen_term(state_in: Int, width: Int) -> GenOut {
  let kind_draw = draw_below(state_in, 4)
  var state = kind_draw.state
  let constant = kind_draw.value == 3
  let exprs = if constant { CONST_EXPRS } else { TABLE_EXPRS }
  let first_draw = draw_below(state, exprs.len())
  state = first_draw.state
  var projection = exprs[first_draw.value] + " AS c1"
  if width == 2 {
    let second_draw = draw_below(state, exprs.len())
    state = second_draw.state
    projection = projection + ", " + exprs[second_draw.value] + " AS c2"
  }
  if constant {
    return GenOut(sql: "SELECT " + projection, state: state)
  }
  let table = if kind_draw.value == 0 { "t1" } else { "t2" }
  var where = ""
  let where_draw = draw_below(state, 5)
  state = where_draw.state
  if where_draw.value == 0 {
    where = " WHERE n IS NOT NULL"
  } else if where_draw.value == 1 {
    where = " WHERE n IS NULL"
  } else if where_draw.value == 2 {
    where = " WHERE n > 0"
  } else if where_draw.value == 3 {
    where = " WHERE id >= 1"
  }
  GenOut(sql: "SELECT " + projection + " FROM " + table + where, state: state)
}

pure gen_compound_query(state_in: Int) -> RandQuery {
  let width_draw = draw_below(state_in, 2)
  var state = width_draw.state
  let width = width_draw.value + 1
  let count_draw = draw_below(state, 2)
  state = count_draw.state
  let term_count = count_draw.value + 2
  var sql = ""
  var all_union_all = true
  var term_index = 0
  while term_index < term_count {
    let term = gen_term(state, width)
    state = term.state
    if term_index == 0 {
      sql = term.sql
    } else {
      let op_draw = draw_below(state, 4)
      state = op_draw.state
      var op_sql = " UNION "
      if op_draw.value == 1 {
        op_sql = " UNION ALL "
      } else if op_draw.value == 2 {
        op_sql = " INTERSECT "
        all_union_all = false
      } else if op_draw.value == 3 {
        op_sql = " EXCEPT "
        all_union_all = false
      } else {
        all_union_all = false
      }
      sql = sql + op_sql + term.sql
    }
    term_index += 1
  }
  let order_choice = draw_below(state, 3)
  state = order_choice.state
  var order_by = ""
  var ordered = false
  if order_choice.value != 0 {
    let key_count_draw = draw_below(state, 2)
    state = key_count_draw.state
    let key_count = if width == 2 and key_count_draw.value == 1 { 2 } else { 1 }
    var keys: List[Str] = []
    var key_index = 0
    while key_index < key_count {
      var key = "c1"
      if width == 2 and key_count == 2 and key_index == 1 {
        key = "c2"
      } else {
        let key_draw = draw_below(state, width + 1)
        state = key_draw.state
        if key_draw.value == width {
          key = "c" + f"{key_index + 1}"
        } else {
          key = f"{key_draw.value + 1}"
        }
      }
      let dir_draw = draw_below(state, 3)
      state = dir_draw.state
      let direction = if dir_draw.value == 0 { " DESC" } else { "" }
      let nulls_draw = draw_below(state, 3)
      state = nulls_draw.state
      var nulls = ""
      if nulls_draw.value == 1 {
        nulls = " NULLS FIRST"
      } else if nulls_draw.value == 2 {
        nulls = " NULLS LAST"
      }
      let coll_draw = draw_below(state, 4)
      state = coll_draw.state
      var collate = ""
      if coll_draw.value == 1 {
        collate = " COLLATE BINARY"
      } else if coll_draw.value == 2 {
        collate = " COLLATE NOCASE"
      }
      keys += [key + collate + direction + nulls]
      key_index += 1
    }
    order_by = " ORDER BY " + keys.join(", ")
    ordered = true
  }
  var limit_part = ""
  let limit_allowed = ordered or all_union_all
  if limit_allowed {
    let limit_draw = draw_below(state, 3)
    state = limit_draw.state
    if limit_draw.value != 0 {
      let limit_pick = pick_str(state, ["0", "1", "2", "3", "5", "-1"])
      state = limit_pick.state
      limit_part = " LIMIT " + limit_pick.sql
      let offset_draw = draw_below(state, 2)
      state = offset_draw.state
      if offset_draw.value == 1 {
        let offset_pick = pick_str(state, ["0", "1", "2"])
        state = offset_pick.state
        limit_part = limit_part + " OFFSET " + offset_pick.sql
      }
    }
  }
  if !ordered and all_union_all {
    ordered = true
  }
  RandQuery(sql: sql + order_by + limit_part, ordered: ordered, state: state)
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
  let connection_in = make_connection(snapshot, loaded, limits(1000), last_rowid, changes, total_changes)
  var tally = Tally(comparisons: 0, fixed_queries: 0, random_queries: 0, mismatches: 0, reported: 0, refusals: 0)

  let fixed: List[FixedCase] = [
    FixedCase(sql: "SELECT 1 UNION SELECT 2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 2 UNION SELECT 1", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1 UNION ALL SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1, 2 UNION SELECT 3, 4", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1, 2 UNION ALL SELECT 3, 4", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 INTERSECT SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 EXCEPT SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 1 UNION SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION ALL SELECT 2 UNION SELECT 2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1 UNION SELECT 1 UNION ALL SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 EXCEPT SELECT 1 UNION SELECT 2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 EXCEPT SELECT 1", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 INTERSECT SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 INTERSECT SELECT 1 UNION SELECT 2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT 1 UNION ALL SELECT 2 INTERSECT SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM t1 UNION ALL SELECT id FROM t2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 INTERSECT SELECT id FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM t1 EXCEPT SELECT id FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM empty_t", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM t1 INTERSECT SELECT id FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM empty_t UNION SELECT id FROM t1", parameters: [], ordered: false),
    FixedCase(sql: "SELECT id FROM empty_t UNION ALL SELECT id FROM t1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT n FROM t1 UNION SELECT n FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT n FROM t1 UNION ALL SELECT n FROM t2 ORDER BY 1 NULLS LAST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT n FROM t1 INTERSECT SELECT n FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT x FROM t1 UNION SELECT x FROM t2", parameters: [], ordered: false),
    FixedCase(sql: "SELECT x FROM t1 UNION ALL SELECT x FROM t2 ORDER BY 1 NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 1.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1.0 UNION SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2 INTERSECT SELECT 2.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2.0 INTERSECT SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2 EXCEPT SELECT 2.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2.0 EXCEPT SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2 UNION SELECT 2.0 UNION SELECT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 2.0 UNION SELECT 2 UNION SELECT '2'", parameters: [], ordered: false),
    FixedCase(sql: "SELECT '2' UNION SELECT 2 UNION SELECT 2.0", parameters: [], ordered: false),
    FixedCase(sql: "SELECT x'31' UNION SELECT '1'", parameters: [], ordered: false),
    FixedCase(sql: "SELECT NULL UNION SELECT NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s FROM t1 UNION SELECT s FROM t2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s FROM t2 UNION SELECT s FROM t1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b FROM t1 UNION SELECT b FROM t2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b FROM t2 UNION SELECT b FROM t1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s COLLATE BINARY FROM t1 UNION SELECT s FROM t2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b FROM t1 UNION ALL SELECT b FROM t2 ORDER BY 1 COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' COLLATE NOCASE UNION SELECT 'A'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' AS k UNION ALL SELECT 'B' COLLATE NOCASE AS z ORDER BY z", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' COLLATE NOCASE AS k UNION ALL SELECT 'B' AS z ORDER BY k", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' || '' UNION ALL SELECT 'A' ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' || '' COLLATE NOCASE UNION ALL SELECT 'A' ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 'a' COLLATE NOCASE UNION ALL SELECT 'A' ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY y", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY 1 COLLATE NOCASE", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY \"x\"", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY +1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY (x)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y UNION SELECT 3 AS z ORDER BY y DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY t1.id DESC", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY t2.id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id + 1 FROM t1 UNION SELECT id FROM t2 ORDER BY id + 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id + 1 AS id FROM t1 UNION ALL SELECT id FROM t2 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id + 1 AS q FROM t1 UNION ALL SELECT id FROM t2 ORDER BY t1.id + 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id + 1 AS q FROM t1 UNION ALL SELECT id FROM t2 ORDER BY t2.id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT -n FROM t1 UNION ALL SELECT n FROM t2 ORDER BY -n", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s COLLATE BINARY AS z FROM t1 UNION ALL SELECT 'Z' AS q ORDER BY s", parameters: [], ordered: true),
    FixedCase(sql: "SELECT s COLLATE BINARY AS z FROM t1 UNION ALL SELECT 'Z' AS q ORDER BY z COLLATE NOCASE", parameters: [], ordered: true),
    FixedCase(sql: "SELECT k, count(*) FROM g GROUP BY k UNION SELECT k, 0 FROM g ORDER BY count(*), k", parameters: [], ordered: true),
    FixedCase(sql: "SELECT k, count(*) FROM g GROUP BY k UNION SELECT k, 0 FROM g ORDER BY k, 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 WHERE id IN (SELECT id FROM t1 UNION SELECT id FROM t2) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 WHERE EXISTS (SELECT 1 UNION SELECT 0) ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT 1 UNION SELECT 2 ORDER BY 1 DESC LIMIT 1) AS top", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT 2 UNION SELECT t1.id ORDER BY 1) AS smallest FROM t1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (SELECT 2 UNION SELECT t1.id ORDER BY 1 DESC) AS largest FROM t1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, (SELECT n FROM t1 UNION SELECT n FROM t2 WHERE 0 ORDER BY 1) FROM t1 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM (SELECT id FROM t1 UNION SELECT id FROM t2) AS u WHERE u.id > 2 ORDER BY u.id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM (SELECT id FROM t1 UNION SELECT id FROM t2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_compound ORDER BY 1 NULLS FIRST, 2 NULLS FIRST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_top ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION ALL SELECT id FROM t2 ORDER BY 1 LIMIT 3 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 DESC LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1 LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION ALL SELECT id FROM t2 LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1 LIMIT -1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1 LIMIT 0 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1 LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 LIMIT 2.0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 LIMIT '2'", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (1) UNION SELECT 2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (2),(1) UNION ALL SELECT 3", parameters: [], ordered: true),
    FixedCase(sql: "VALUES (2),(1) UNION SELECT 3 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "VALUES ('a' COLLATE NOCASE) UNION SELECT 'A'", parameters: [], ordered: true),
    FixedCase(sql: "VALUES ('a' COLLATE NOCASE), ('b') UNION SELECT 'A'", parameters: [], ordered: false),
    FixedCase(sql: "VALUES ('a'), ('A' COLLATE NOCASE) UNION SELECT 'B'", parameters: [], ordered: false),
    FixedCase(sql: "VALUES (1) UNION VALUES (2)", parameters: [], ordered: false),
    FixedCase(sql: "VALUES (1 + 0) UNION SELECT 2 ORDER BY 1 + 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 FROM t1 UNION ALL SELECT 2 FROM t2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT 1 UNION ALL SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 UNION ALL SELECT DISTINCT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 UNION SELECT id FROM t2 ORDER BY 1 LIMIT ? OFFSET ?", parameters: [value.SqlInt(2), value.SqlInt(1)], ordered: true),
    FixedCase(sql: "SELECT ? UNION SELECT 2 ORDER BY 1", parameters: [value.SqlInt(3)], ordered: true),
    FixedCase(sql: "SELECT id FROM t1 WHERE n > ? UNION SELECT id FROM t2 WHERE n > ? ORDER BY 1", parameters: [value.SqlInt(1), value.SqlInt(2)], ordered: true),
  ]
  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let error_cases: List[ErrorCase] = [
    ErrorCase(sql: "SELECT 1 UNION SELECT 1, 2", parameters: []),
    ErrorCase(sql: "SELECT 1, 2 UNION SELECT 1", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION ALL SELECT 1, 2", parameters: []),
    ErrorCase(sql: "SELECT 1 INTERSECT SELECT 1, 2", parameters: []),
    ErrorCase(sql: "SELECT 1 EXCEPT SELECT 1, 2", parameters: []),
    ErrorCase(sql: "VALUES (1, 2) UNION VALUES (1)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION VALUES (1, 2)", parameters: []),
    ErrorCase(sql: "SELECT 1, 2 UNION VALUES (1)", parameters: []),
    ErrorCase(sql: "VALUES (1, 2) UNION SELECT 1", parameters: []),
    ErrorCase(sql: "VALUES (1) UNION VALUES (1, 2)", parameters: []),
    ErrorCase(sql: "VALUES (1) UNION SELECT 2 UNION VALUES (3, 4)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 UNION SELECT 3, 4", parameters: []),
    ErrorCase(sql: "VALUES (1), (2, 3)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT missing, 2", parameters: []),
    ErrorCase(sql: "SELECT missing UNION SELECT 1, 2", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2, 3 ORDER BY missing", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 2", parameters: []),
    ErrorCase(sql: "SELECT 1, 2 UNION SELECT 3, 4 ORDER BY 5, missing", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY missing, 5", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY x", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x + 1", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY lower('a')", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY z.y", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY '1'", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1.0", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY TRUE", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY (SELECT 1)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1+0", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY +0", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY -(1)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 UNION SELECT 3 ORDER BY 2", parameters: []),
    ErrorCase(sql: "VALUES (1) UNION SELECT 2 ORDER BY column1", parameters: []),
    ErrorCase(sql: "VALUES (1), (2) UNION SELECT 3 ORDER BY 1 + 0", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x COLLATE FOO", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x COLLATE FOO, 5", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x COLLATE FOO, missing", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY missing, x COLLATE FOO", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x COLLATE FOO, y COLLATE BAR", parameters: []),
    ErrorCase(sql: "SELECT 1 AS x UNION SELECT 2 AS y ORDER BY x COLLATE FOO, 1 COLLATE BAR", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY 1 COLLATE FOO", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT NULL", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT 1.5", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT 'abc'", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT x'31'", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT 1 OFFSET 1.5", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT missing", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2, 3 LIMIT missing", parameters: []),
    ErrorCase(sql: "SELECT 1, 2 UNION SELECT 3 LIMIT missing", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 LIMIT (SELECT m3)", parameters: []),
    ErrorCase(sql: "SELECT 1 UNION SELECT 2 ORDER BY missing LIMIT missing2", parameters: []),
  ]
  for item in error_cases {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let refusals: List[RefusalCase] = [
    RefusalCase(sql: "WITH c AS (SELECT 1) SELECT * FROM c UNION SELECT 2", feature: "common table expression"),
    RefusalCase(sql: "SELECT row_number() OVER () FROM t1 UNION SELECT 1", feature: "window function"),
    RefusalCase(sql: "SELECT json_extract('{}','$') UNION SELECT 1", feature: "json function"),
    RefusalCase(sql: "SELECT * FROM json_tree('{}') UNION SELECT 1", feature: "table-valued function"),
  ]
  for item in refusals {
    tally.fixed_queries += 1
    tally = expect_refusal(tally, connection_in, item.sql, item.feature)?
  }

  let parser_two = bounds_with(2, 1000)
  match parser.parse_next("SELECT 1 UNION SELECT 2", parser_two) {
    Err(_) => assert false, "two compound terms fit limits.compound_terms=2",
    Ok(_) => {},
  }
  match parser.parse_next("SELECT 1 UNION SELECT 2 UNION SELECT 3", parser_two) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "compound_terms", "parser compound_terms limit",
    else => assert false, "parser compound_terms limit",
  }
  let three_term_select = parse_select("SELECT 1 UNION SELECT 2 UNION SELECT 3")?
  let compound_limited = make_connection(snapshot, loaded, bounds_with(2, 1000), last_rowid, changes, total_changes)
  let compiled_limited = run_native(compound_limited, three_term_select, [])
  assert !compiled_limited.ok, "compile rejects compound beyond limits.compound_terms"
  match compiled_limited.error ?? failure.DbError.Sql(message: "?") {
    failure.DbError.ResourceLimit {limit, ..} => assert limit == "compound_terms", "compile compound_terms limit",
    else => assert false, "compile compound_terms limit",
  }

  let tiny = make_connection(snapshot, loaded, limits(1), last_rowid, changes, total_changes)
  let union_all_tiny = run_native(tiny, parse_select("SELECT 1 UNION ALL SELECT 2")?, [])
  assert union_all_tiny.ok and union_all_tiny.rows.len() == 2, "UNION ALL streams under limits.sort_rows=1"
  let union_tiny = run_native(tiny, parse_select("SELECT 1 UNION SELECT 2")?, [])
  var union_tiny_limit = false
  if !union_tiny.ok {
    match union_tiny.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { union_tiny_limit = true },
      else => {},
    }
  }
  assert union_tiny_limit, "UNION beyond limits.sort_rows fails with ResourceLimit"
  let two_rows = make_connection(snapshot, loaded, limits(2), last_rowid, changes, total_changes)
  let union_two = run_native(two_rows, parse_select("SELECT 1 UNION SELECT 2")?, [])
  assert union_two.ok and union_two.rows.len() == 2, "UNION within limits.sort_rows succeeds"
  let join_tight = make_connection(snapshot, loaded, limits(3), last_rowid, changes, total_changes)
  let union_src_tiny = run_native(join_tight, parse_select("SELECT id FROM t1 UNION SELECT id FROM t2")?, [])
  var source_tiny_limit = false
  if !union_src_tiny.ok {
    match union_src_tiny.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { source_tiny_limit = true },
      else => {},
    }
  }
  assert source_tiny_limit, "UNION terms beyond limits.sort_rows fail ResourceLimit"
  let ordered_tiny = run_native(join_tight, parse_select("SELECT id FROM t1 UNION ALL SELECT id FROM t2 ORDER BY 1")?, [])
  var ordered_tiny_limit = false
  if !ordered_tiny.ok {
    match ordered_tiny.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { ordered_tiny_limit = true },
      else => {},
    }
  }
  assert ordered_tiny_limit, "compound ORDER BY beyond limits.sort_rows fails ResourceLimit"
  print f"compound_terms_limit=refused sort_limits=streamed_then_refused"
  tally.comparisons += 9

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999)], [value.SqlInt(2)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let random_count = 650
  var seed = 20261228
  var random_index = 0
  while random_index < random_count {
    let generated = gen_compound_query(seed)
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 650 {
    print "COMPOUND REFERENCE FAILED: fewer than 650 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "COMPOUND REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "COMPOUND REFERENCE FAILED"
    exit 1
  }
  print "COMPOUND REFERENCE PASSED"
  exit 0
}
