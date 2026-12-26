##! Reference comparison of common table expression execution with SQLite 3.54.1 over synthetic databases: ordinary and chained CTEs, shadowing, column lists, MATERIALIZED hints, nested and correlated scopes, recursive UNION and UNION ALL with ORDER BY and LIMIT, fixed errors, resource limits and seeded random CTE queries.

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
  connection.Connection(mode: connection.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: bounds, foreign_keys: false, savepoints: [], last_rowid: last_rowid, changes: changes, total_changes: total_changes, pragmas: "", attached: [])
}

proc build_schema(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let statements: List[Str] = [
    "CREATE TABLE emp(id INTEGER PRIMARY KEY, name TEXT, mgr INTEGER, dept TEXT COLLATE NOCASE, salary INTEGER)",
    "INSERT INTO emp VALUES (1,'Alice',NULL,'eng',100),(2,'bob',1,'eng',80),(3,'Carol',1,'sales',90),(4,'dave',3,'sales',70),(5,'Eve',2,'eng',NULL),(6,'frank',5,'ops',50)",
    "CREATE TABLE empty_t(a INTEGER, b TEXT)",
    "CREATE TABLE t(a INTEGER, b TEXT)",
    "INSERT INTO t VALUES (1,'x'),(2,'y'),(3,NULL)",
    "CREATE TABLE big(k INTEGER)",
    "INSERT INTO big VALUES (9223372036854775807),(-9223372036854775808),(0),(NULL)",
    "CREATE TABLE mixed(x)",
    "INSERT INTO mixed VALUES (1),(1.5),('abc'),(NULL),(x'00ff')",
    "CREATE TABLE ci(name TEXT COLLATE NOCASE)",
    "INSERT INTO ci VALUES ('Alpha'),('BETA')",
    "CREATE VIEW v_t AS SELECT 99 AS x, 'v' AS y",
    "CREATE VIEW v_emp AS SELECT id, name, dept FROM emp WHERE salary IS NOT NULL",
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

pure pick(state_in: Int, items: List[Str]) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

pure gen_cte_query(state_in: Int) -> RandQuery {
  let shape = draw_below(state_in, 8)
  var state = shape.state
  if shape.value == 0 {
    let dept = pick(state, ["'eng'", "'sales'", "'ops'", "'none'"])
    state = dept.state
    let limit = pick(state, ["", " LIMIT 3", " LIMIT 2 OFFSET 1"])
    state = limit.state
    let dir = pick(state, ["", " DESC"])
    state = dir.state
    let materialize = pick(state, ["", " MATERIALIZED", " NOT MATERIALIZED"])
    state = materialize.state
    let sql = "WITH c AS" + materialize.sql + " (SELECT id AS a, name AS b, salary AS s FROM emp WHERE dept = " + dept.sql + " ORDER BY id" + dir.sql + limit.sql + ") SELECT a, b, s FROM c ORDER BY a"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 1 {
    let offset = draw_below(state, 4).value
    let bound = offset + 2
    let op = pick(state, [" UNION ALL ", " UNION "])
    state = op.state
    let limit = pick(state, ["", " LIMIT 2", " LIMIT 3 OFFSET 1"])
    state = limit.state
    let sql = "WITH RECURSIVE c(x) AS (SELECT 1" + op.sql + "SELECT x + 1 FROM c WHERE x < " + f"{bound}" + ") SELECT x FROM c ORDER BY x" + limit.sql
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 2 {
    let extra = pick(state, ["1", "2", "3", "10"])
    state = extra.state
    let sql = "WITH a AS (SELECT 1 AS x), b AS (SELECT x + " + extra.sql + " AS y FROM a), c AS (SELECT x * y AS z FROM a, b) SELECT x, y, z FROM b, c ORDER BY x"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 3 {
    let shadow = pick(state, ["emp", "t", "v_t"])
    state = shadow.state
    let sql = "WITH " + shadow.sql + " AS (SELECT 7 AS id, 8 AS a, 9 AS b) SELECT * FROM " + shadow.sql + " ORDER BY 1, 2"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 4 {
    let sql = "WITH c(p, q, r) AS (SELECT id, name, salary FROM emp WHERE salary IS NOT NULL) SELECT p, q, r FROM c WHERE p > 1 ORDER BY p"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 5 {
    let dept = pick(state, ["'eng'", "'sales'", "'ops'"])
    state = dept.state
    let sql = "WITH c AS (SELECT id, name FROM emp WHERE dept = " + dept.sql + ") SELECT count(*), max(id), min(name) FROM c"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  if shape.value == 6 {
    let target = pick(state, ["'eng'", "'sales'", "'ops'"])
    state = target.state
    let sql = "WITH c AS (SELECT salary AS s FROM emp WHERE dept = " + target.sql + " AND salary IS NOT NULL) SELECT name, salary FROM emp WHERE salary IN (SELECT s FROM c) ORDER BY id"
    return RandQuery(sql: sql, ordered: true, state: state)
  }
  let seed = pick(state, ["1", "2", "3", "5"])
  state = seed.state
  let bound = pick(state, ["3", "5", "7"])
  state = bound.state
  let mode = pick(state, [" ORDER BY x", " ORDER BY x DESC", " LIMIT 2", " ORDER BY x LIMIT 3 OFFSET 1"])
  state = mode.state
  let sql = "WITH RECURSIVE c(x) AS (SELECT " + seed.sql + " UNION ALL SELECT x + 1 FROM c WHERE x < " + seed.sql + " + " + bound.sql + ") SELECT x, x * 2 AS d FROM c" + mode.sql
  let ordered = match mode.sql { "" => false, else => true }
  RandQuery(sql: sql, ordered: ordered, state: state)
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
    FixedCase(sql: "WITH one AS (SELECT 1 AS x) SELECT x FROM one", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT * FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(x, y) AS (SELECT 1) SELECT 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(a,b) AS (SELECT id, name FROM emp WHERE dept = 'sales') SELECT a, b FROM c ORDER BY a", parameters: [], ordered: true),
    FixedCase(sql: "WITH high AS (SELECT name FROM emp WHERE salary > 80) SELECT name FROM high ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS a, 2 AS a) SELECT * FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(x,x) AS (SELECT 1, 2) SELECT * FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(x,x) AS (SELECT 1, 2) SELECT * FROM c ORDER BY 1, 2", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(x, x) AS (SELECT 1, 2) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT x, x + 1 FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT count(*) AS n FROM emp) SELECT n FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH totals AS (SELECT dept, sum(salary) AS total FROM emp GROUP BY dept) SELECT dept, total FROM totals ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT dept, count(*) AS n, max(salary) AS top FROM emp GROUP BY dept) SELECT dept, n FROM c WHERE n > 1 ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "WITH s AS (SELECT dept, sum(salary) AS total FROM emp GROUP BY dept HAVING sum(salary) > 0) SELECT dept, total FROM s ORDER BY total DESC", parameters: [], ordered: true),
    FixedCase(sql: "WITH top2 AS (SELECT name, salary FROM emp WHERE salary IS NOT NULL ORDER BY salary DESC LIMIT 2) SELECT name, salary FROM top2", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT name FROM emp ORDER BY salary DESC NULLS LAST LIMIT 3) SELECT name FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x WHERE 0) SELECT count(*) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT a, b FROM empty_t) SELECT a, b FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT a FROM empty_t) SELECT count(*) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT NULL AS x) SELECT x IS NULL FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x UNION SELECT 2) SELECT x FROM c ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(x, y) AS (VALUES (1, 'a'), (2, 'b')) SELECT x, y FROM c ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (VALUES (2), (1)) SELECT * FROM c ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT name FROM ci) SELECT name FROM c WHERE name = 'alpha'", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT name FROM emp) SELECT count(*) FROM c WHERE name COLLATE NOCASE = 'ALICE'", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 'a' AS x) SELECT x FROM c WHERE x = 'A' COLLATE NOCASE", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT k, typeof(k) FROM big) SELECT k, typeof(k) FROM c ORDER BY k", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT max(k) AS m FROM big) SELECT m FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT min(k) AS m FROM big) SELECT m FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT count(*) AS n FROM mixed GROUP BY typeof(x)) SELECT n FROM c ORDER BY n", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT quote(x) AS q, typeof(x) AS t FROM mixed) SELECT q, t FROM c ORDER BY t, q", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT DISTINCT dept FROM emp) SELECT count(*) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT dept, count(*) AS n FROM emp GROUP BY dept) SELECT dept, count(*) FROM c GROUP BY dept ORDER BY dept", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT dept, count(*) AS n FROM emp GROUP BY dept) SELECT (SELECT max(n) FROM c), (SELECT count(*) FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH emp AS (SELECT 42 AS id) SELECT id FROM emp", parameters: [], ordered: true),
    FixedCase(sql: "WITH t AS (SELECT 42 AS a) SELECT a FROM t", parameters: [], ordered: true),
    FixedCase(sql: "WITH t AS (SELECT 42 AS a) SELECT * FROM main.t ORDER BY a", parameters: [], ordered: true),
    FixedCase(sql: "WITH v_t AS (SELECT 1 AS x, 2 AS y) SELECT x, y FROM v_t", parameters: [], ordered: true),
    FixedCase(sql: "WITH v_t AS (SELECT 1 AS x, 2 AS y) SELECT * FROM main.v_t", parameters: [], ordered: true),
    FixedCase(sql: "WITH v_emp AS (SELECT 1 AS id) SELECT * FROM v_emp ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT c.x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH C AS (SELECT 1 AS x) SELECT c.x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT d.x FROM c AS d", parameters: [], ordered: true),
    FixedCase(sql: "WITH c(a) AS (SELECT 1 AS x) SELECT a FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH a AS (SELECT 1 AS x), b AS (SELECT x + 1 AS y FROM a) SELECT x, y FROM a, b", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x), d AS (SELECT x + 1 AS x FROM c), e AS (SELECT x + 2 AS x FROM d) SELECT x FROM e", parameters: [], ordered: true),
    FixedCase(sql: "WITH a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT x FROM a", parameters: [], ordered: true),
    FixedCase(sql: "WITH a AS (SELECT x FROM b), b AS (SELECT x FROM cc), cc AS (SELECT 3 AS x) SELECT * FROM a", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT * FROM (WITH c AS (SELECT 2 AS x) SELECT * FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT * FROM (WITH c AS (SELECT 2 AS x) SELECT * FROM c) UNION ALL SELECT * FROM c ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT * FROM (WITH d AS (SELECT x FROM c) SELECT * FROM d)", parameters: [], ordered: true),
    FixedCase(sql: "WITH a AS (SELECT 1 AS x), b AS (SELECT x + 1 AS y FROM a) SELECT * FROM (WITH b AS (SELECT 9 AS y) SELECT * FROM a)", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS MATERIALIZED (SELECT 1 AS x UNION ALL SELECT 2) SELECT x FROM c ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS NOT MATERIALIZED (SELECT 1 AS x UNION ALL SELECT 2) SELECT x FROM c ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS MATERIALIZED (SELECT 1 AS x), d AS NOT MATERIALIZED (SELECT x + 1 AS y FROM c) SELECT x, y FROM c, d", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 5 AS x) SELECT (SELECT x FROM c) + (SELECT x FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH t AS (SELECT 5 AS x) SELECT (SELECT count(*) FROM t), (SELECT sum(x) FROM t)", parameters: [], ordered: true),
    FixedCase(sql: "WITH e AS (SELECT id, name FROM emp) SELECT e1.id, e2.id FROM e e1, e e2 WHERE e1.id = 1 AND e2.id = e1.id + 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH e AS (SELECT id, mgr FROM emp WHERE mgr IS NOT NULL) SELECT a.id, b.id FROM e a JOIN e b ON a.id = b.id ORDER BY a.id", parameters: [], ordered: true),
    FixedCase(sql: "WITH o AS (SELECT id, mgr FROM emp WHERE mgr IS NOT NULL) SELECT o.id, e.name FROM o JOIN emp e ON e.id = o.mgr ORDER BY o.id", parameters: [], ordered: true),
    FixedCase(sql: "WITH a AS (SELECT id FROM emp WHERE dept = 'eng'), b AS (SELECT id FROM emp WHERE dept = 'sales') SELECT a.id, b.id FROM a JOIN b ON a.id < b.id ORDER BY a.id, b.id", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT name FROM emp WHERE id IN (SELECT x FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT salary FROM emp WHERE dept = 'eng') SELECT name FROM emp WHERE salary IN (SELECT salary FROM c) ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT id FROM emp WHERE dept = 'sales') SELECT count(*) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM (WITH c AS (SELECT 1 AS x) SELECT x FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 10 AS x) SELECT (SELECT x FROM c) * 2", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x) SELECT x FROM c UNION ALL SELECT x + 1 FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 5 AS x) SELECT x FROM c WHERE x IN (SELECT salary FROM emp WHERE dept = 'eng')", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (WITH c AS (SELECT 3 AS x) SELECT x FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (WITH c AS (SELECT emp.id AS v) SELECT v FROM c) FROM emp ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT (WITH c AS (SELECT o.id AS v) SELECT count(*) FROM c) FROM emp o ORDER BY o.id", parameters: [], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT 1 AS x UNION ALL SELECT 2) SELECT * FROM c WHERE x > ?", parameters: [value.SqlInt(1)], ordered: true),
    FixedCase(sql: "WITH c AS (SELECT id FROM emp WHERE salary > ?1) SELECT count(*) FROM c", parameters: [value.SqlInt(60)], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT ? UNION ALL SELECT x + 1 FROM c WHERE x < ? + 2) SELECT x FROM c", parameters: [value.SqlInt(1), value.SqlInt(3)], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT x FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT x FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT count(*), sum(x) FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT max(x) FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 10) SELECT x FROM cnt ORDER BY x DESC LIMIT 4", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt WHERE x <= 3 LIMIT 3", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION SELECT x + 1 FROM cnt WHERE x < 4) SELECT x FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 10 UNION ALL SELECT x - 1 FROM cnt WHERE x > 7) SELECT x FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x * 2 FROM cnt WHERE x < 10) SELECT x FROM cnt", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x, y) AS (SELECT 1, 'a' UNION ALL SELECT x + 1, y || 'a' FROM c WHERE x < 4) SELECT x, y FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(s) AS (SELECT 'a' UNION ALL SELECT s || 'b' FROM c WHERE length(s) < 4) SELECT s FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE tree(id, name, depth) AS (SELECT id, name, 0 FROM emp WHERE mgr IS NULL UNION ALL SELECT e.id, e.name, t.depth + 1 FROM emp e JOIN tree t ON e.mgr = t.id) SELECT id, depth FROM tree ORDER BY depth, id", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE tree(id, name, depth) AS (SELECT id, name, 0 FROM emp WHERE mgr IS NULL UNION ALL SELECT e.id, e.name, t.depth + 1 FROM emp e JOIN tree t ON e.mgr = t.id) SELECT name FROM tree WHERE depth = 1 ORDER BY name", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE tree(id, depth) AS (SELECT id, 0 FROM emp WHERE mgr IS NULL UNION ALL SELECT e.id, t.depth + 1 FROM emp e JOIN tree t ON e.mgr = t.id WHERE t.depth < 1) SELECT count(*) FROM tree", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE path(id, trail) AS (SELECT id, ',' || id || ',' FROM emp WHERE mgr IS NULL UNION ALL SELECT e.id, p.trail || e.id || ',' FROM emp e JOIN path p ON e.mgr = p.id WHERE instr(p.trail, ',' || e.id || ',') = 0) SELECT count(*) FROM path", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x, typeof(x) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 2.5 UNION ALL SELECT x + 0.5 FROM c WHERE x < 4) SELECT CAST(x AS TEXT) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x, 'r' FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT -9223372036854775808 UNION ALL SELECT x + 1 FROM c WHERE x < -9223372036854775805) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100) SELECT count(*) FROM c WHERE x % 10 = 0", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 4) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 3 OFFSET 1) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 0) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 ORDER BY x DESC) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 AS x UNION ALL SELECT x + 1 FROM c WHERE x < 5 ORDER BY 1 LIMIT 2) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c ORDER BY x DESC", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x, y) AS (SELECT 1, 2 UNION ALL SELECT x + 1, y + 2 FROM c WHERE x < 3) SELECT * FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE fib(a, b) AS (SELECT 0, 1 UNION ALL SELECT b, a + b FROM fib WHERE b < 100) SELECT a FROM fib", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT NULL FROM c WHERE x IS NOT NULL) SELECT count(*), count(x) FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT (SELECT max(x) FROM c), (SELECT min(x) FROM c)", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT x FROM c WHERE x IN (SELECT x FROM c WHERE x > 1) ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE a(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM a WHERE x < 3), b(y) AS (SELECT 10 UNION ALL SELECT y + 10 FROM b WHERE y < 30) SELECT a.x, b.y FROM a, b ORDER BY a.x, b.y", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE nums(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM nums WHERE x < 3), labels(n, l) AS (SELECT x, CASE x WHEN 1 THEN 'one' WHEN 2 THEN 'two' ELSE 'three' END FROM nums) SELECT n, l FROM labels ORDER BY n", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 4) SELECT x * 2 AS doubled FROM c ORDER BY doubled DESC", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 6) SELECT x FROM cnt LIMIT 2 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 2 UNION ALL SELECT x + 10 FROM c WHERE x < 2) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT x + 10 FROM c WHERE x < 3) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT 2 UNION SELECT x + 10 FROM c WHERE x < 25) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 2) SELECT * FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt LIMIT 3 OFFSET 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM (WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt LIMIT 5)", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT * FROM c LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c AS d WHERE d.x < 3) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT c.x + 1 FROM c WHERE c.x < 3) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < (SELECT 3)) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT DISTINCT x + 1 FROM c WHERE x < 3) SELECT x FROM c", parameters: [], ordered: true),
    FixedCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT c.x + 1 FROM c LEFT JOIN (SELECT 1 AS y) d ON 1 WHERE c.x < 3) SELECT x FROM c", parameters: [], ordered: true),
  ]
  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let error_cases: List[ErrorCase] = [
    ErrorCase(sql: "WITH c AS (SELECT 1) SELECT * FROM d", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1), c AS (SELECT 2) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1), C AS (SELECT 2) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1), c AS (SELECT 2) SELECT 1", parameters: []),
    ErrorCase(sql: "WITH a AS (SELECT * FROM b), b AS (SELECT * FROM a) SELECT * FROM a", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE a AS (SELECT 1 AS x UNION ALL SELECT x + 1 FROM b WHERE x < 3), b AS (SELECT x FROM a) SELECT * FROM b", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1) SELECT * FROM c WHERE rowid = 1", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3) SELECT rowid FROM c", parameters: []),
    ErrorCase(sql: "WITH c(a, b) AS (SELECT 1) SELECT a FROM c", parameters: []),
    ErrorCase(sql: "WITH c(a, b, c) AS (VALUES (1, 2)) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT * FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT x + 1 FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3 UNION ALL SELECT 99) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT x + 1 FROM c UNION ALL SELECT 1) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION SELECT x + 1 FROM c WHERE x < 3 UNION ALL SELECT x + 10 FROM c WHERE x < 3) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 INTERSECT SELECT x + 1 FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT max(x) + 1 FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c GROUP BY x) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT row_number() OVER () FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE row_number() OVER () < 3) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c, c AS c2) SELECT * FROM c LIMIT 1", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM (SELECT * FROM c)) SELECT * FROM c LIMIT 1", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3 AND EXISTS (SELECT 1 FROM c)) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < (SELECT max(x) FROM c)) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 AS x UNION ALL SELECT x + 1 FROM c WHERE x < 3 ORDER BY missing) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c(x) AS (SELECT 1 AS x UNION ALL SELECT x + 1 FROM c WHERE x < 3 ORDER BY 2) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT nonexistent FROM emp) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1 AS x) SELECT y FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT nonexistent FROM cnt) SELECT * FROM cnt", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT count(*) FROM emp GROUP BY missing) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT * FROM cnt WHERE missing = 1", parameters: []),
    ErrorCase(sql: "WITH RECURSIVE c AS (SELECT 1 UNION ALL SELECT 1, 2 FROM c) SELECT * FROM c", parameters: []),
    ErrorCase(sql: "WITH c AS (SELECT 1 AS x UNION ALL SELECT 2) SELECT * FROM c UNION SELECT 1, 2", parameters: []),
  ]
  for item in error_cases {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let endless_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT * FROM cnt")?
  let endless_count = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT count(*) FROM cnt")?
  let endless_out = run_native(connection_in, endless_select, [])
  var endless_refused = false
  if !endless_out.ok {
    match endless_out.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "compound_terms" { endless_refused = true },
      else => {},
    }
  }
  assert endless_refused, "endless recursion stops with a compound_terms ResourceLimit"
  let endless_count_out = run_native(connection_in, endless_count, [])
  var endless_count_refused = false
  if !endless_count_out.ok {
    match endless_count_out.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "compound_terms" { endless_count_refused = true },
      else => {},
    }
  }
  assert endless_count_refused, "endless recursion under an aggregate stops with ResourceLimit"
  let tiny = make_connection(snapshot, loaded, bounds_with(6, 1000), last_rowid, changes, total_changes)
  let bounded_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 5) SELECT x FROM cnt")?
  let bounded_out = run_native(tiny, bounded_select, [])
  assert bounded_out.ok and bounded_out.rows.len() == 5, "bounded recursion fits limits.compound_terms"
  let over_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 10) SELECT x FROM cnt")?
  let over_out = run_native(tiny, over_select, [])
  var over_refused = false
  if !over_out.ok {
    match over_out.error ?? failure.DbError.Sql(message: "?") {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "compound_terms" { over_refused = true },
      else => {},
    }
  }
  assert over_refused, "recursion beyond limits.compound_terms fails with ResourceLimit"
  let lazy_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt LIMIT 6")?
  let lazy_out = run_native(tiny, lazy_select, [])
  assert lazy_out.ok and lazy_out.rows.len() == 6, "outer LIMIT pulls only within limits.compound_terms"
  let lazy_limit_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt) SELECT x FROM cnt LIMIT 3")?
  let lazy_limit_out = run_native(tiny, lazy_limit_select, [])
  assert lazy_limit_out.ok and lazy_limit_out.rows.len() == 3, "outer LIMIT stops an endless recursion early"
  let inner_limit_select = parse_select("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt LIMIT 4) SELECT x FROM cnt")?
  let inner_limit_out = run_native(tiny, inner_limit_select, [])
  assert inner_limit_out.ok and inner_limit_out.rows.len() == 4, "CTE body LIMIT bounds an endless recursion"
  print f"recursive_limits=refused lazy_limit={lazy_limit_out.rows.len()} inner_limit={inner_limit_out.rows.len()}"
  tally.comparisons += 8

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999)], [value.SqlInt(2)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let random_count = 180
  var seed = 20261230
  var random_index = 0
  while random_index < random_count {
    let generated = gen_cte_query(seed)
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 180 {
    print "CTE REFERENCE FAILED: fewer than 180 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "CTE REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "CTE REFERENCE FAILED"
    exit 1
  }
  print "CTE REFERENCE PASSED"
  exit 0
}
