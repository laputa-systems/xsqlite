##! Reference comparison of GROUP BY, HAVING and aggregates with SQLite 3.54.1 over synthetic tables and views: fixed success, error and refusal cases, min/max bare-column selection, FILTER, DISTINCT arguments, ORDER BY inside aggregates, empty groups, resource limits and seeded random grouped and global aggregate queries.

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
  connection.Connection(mode: connection.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: bounds, foreign_keys: false, savepoints: [], last_rowid: last_rowid, changes: changes, total_changes: total_changes, pragmas: "")
}

proc build_schema(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let statements: List[Str] = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE NOCASE, grp INTEGER, v INTEGER, s TEXT)",
    "INSERT INTO t VALUES (1,'a',1,10,'x'),(2,'b',1,20,'y'),(3,'c',1,5,'z'),(4,'d',2,7,'q'),(5,'e',2,NULL,'r'),(6,'f',3,10,'s')",
    "CREATE TABLE sales(id INTEGER PRIMARY KEY, region TEXT COLLATE NOCASE, product TEXT, amount INTEGER, price REAL, qty INTEGER, note TEXT)",
    "INSERT INTO sales VALUES (1,'North','widget',10,1.5,2,'a'),(2,'north','widget',20,2.5,1,NULL),(3,'SOUTH','gadget',NULL,3.0,4,'b'),(4,'south','gadget',40,NULL,2,''),(5,'East','widget',10,1.0,3,'a'),(6,NULL,'gadget',7,4.5,NULL,NULL),(7,'East',NULL,3,0.5,5,'c')",
    "CREATE TABLE m(grp INT, val INT, name TEXT)",
    "INSERT INTO m VALUES (1,1,'a'),(1,5,'b'),(1,5,'c'),(1,NULL,'d'),(2,NULL,'e'),(2,NULL,'f'),(3,4,'g'),(3,2,'h')",
    "CREATE TABLE pick(grp TEXT, name TEXT, val INTEGER)",
    "INSERT INTO pick VALUES ('a','one',10),('a','two',30),('a','three',20),('b','four',5),('b','five',9),('c','six',NULL)",
    "CREATE TABLE ty(x, y TEXT COLLATE NOCASE)",
    "INSERT INTO ty VALUES (1,'A'),(1.0,'a'),(2,'B'),(2.5,'b'),('1','A'),('x',NULL),(NULL,NULL)",
    "CREATE TABLE mixed(x)",
    "INSERT INTO mixed VALUES (1),(1.5),('abc'),(NULL),(x'00ff')",
    "CREATE TABLE all_null(grp TEXT, v INTEGER)",
    "INSERT INTO all_null VALUES ('x',NULL),('x',NULL),('y',1)",
    "CREATE TABLE empty_t(a INTEGER, b TEXT COLLATE NOCASE)",
    "CREATE TABLE overflow_t(k INTEGER)",
    "INSERT INTO overflow_t VALUES (9223372036854775807),(9223372036854775807)",
    "CREATE TABLE big(k INTEGER)",
    "INSERT INTO big VALUES (9223372036854775807),(-9223372036854775808),(0),(NULL)",
    "CREATE TABLE coll_names(name TEXT COLLATE NOCASE)",
    "INSERT INTO coll_names VALUES ('a'),('B'),('c')",
    "CREATE TABLE grp_t(grp INTEGER, k TEXT COLLATE NOCASE, v INTEGER, w REAL, tag TEXT)",
    "INSERT INTO grp_t VALUES (1,'a',10,1.5,'r1'),(1,'A',20,NULL,'r2'),(1,'b',5,2.5,'r3'),(2,'b',5,2.5,'r4'),(2,NULL,NULL,0.0,'r5'),(3,'c',10,-0.5,'r6'),(3,'a',NULL,1.5,'r7')",
    "CREATE TABLE jt1(a INTEGER, g TEXT)",
    "INSERT INTO jt1 VALUES (1,'x'),(2,'y'),(3,'x')",
    "CREATE TABLE jt2(b INTEGER, h TEXT)",
    "INSERT INTO jt2 VALUES (1,'x'),(1,'y'),(2,'x')",
    "CREATE VIEW v_group AS SELECT grp, count(*) AS n, max(val) AS hi FROM m GROUP BY grp",
    "CREATE VIEW v_agg AS SELECT count(*) AS c, sum(val) AS s, group_concat(name) AS names FROM m",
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

pure pick_text(state_in: Int, items: List[Str]) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

pure starts_with(text: Str, prefix: Str) -> Bool {
  if text.byte_len() < prefix.byte_len() { return false }
  var index = 0
  while index < prefix.byte_len() {
    if text.byte_at(index) != prefix.byte_at(index) { return false }
    index += 1
  }
  true
}

pure random_table(state_in: Int) -> TablePick {
  let tables: List[TableGen] = [
    TableGen(name: "t", cols: ["id", "g", "grp", "v", "s"], texts: ["g", "s"], nums: ["id", "grp", "v"]),
    TableGen(name: "sales", cols: ["id", "region", "product", "amount", "price", "qty", "note"], texts: ["region", "product", "note"], nums: ["id", "amount", "price", "qty"]),
    TableGen(name: "m", cols: ["grp", "val", "name"], texts: ["name"], nums: ["grp", "val"]),
    TableGen(name: "grp_t", cols: ["grp", "k", "v", "w", "tag"], texts: ["k", "tag"], nums: ["grp", "v", "w"]),
    TableGen(name: "pick", cols: ["grp", "name", "val"], texts: ["grp", "name"], nums: ["val"]),
    TableGen(name: "ty", cols: ["x", "y"], texts: ["y"], nums: ["x"]),
    TableGen(name: "all_null", cols: ["grp", "v"], texts: ["grp"], nums: ["v"]),
    TableGen(name: "coll_names", cols: ["name"], texts: ["name"], nums: ["name"]),
    TableGen(name: "empty_t", cols: ["a", "b"], texts: ["b"], nums: ["a"]),
  ]
  let draw = draw_below(state_in, tables.len())
  TablePick(table: tables[draw.value], state: draw.state)
}

pure gen_atom(state_in: Int, table: TableGen) -> GenOut {
  let kind = draw_below(state_in, 2)
  if kind.value == 0 {
    let col = pick_text(kind.state, table.cols)
    return col
  }
  pick_text(kind.state, LITERALS)
}

pure gen_value_expr(state_in: Int, table: TableGen, depth: Int) -> GenOut {
  if depth <= 0 { return gen_atom(state_in, table) }
  let shape = draw_below(state_in, 8)
  var state = shape.state
  if shape.value == 0 { return gen_atom(state, table) }
  if shape.value == 1 {
    let op = pick_text(state, ["+", "-", "*", "%"])
    state = op.state
    let left = gen_atom(state, table)
    state = left.state
    let right = pick_text(state, ["0", "1", "2", "3", "-1"])
    state = right.state
    return GenOut(sql: "(" + left.sql + " " + op.sql + " " + right.sql + ")", state: state)
  }
  if shape.value == 2 {
    let op = pick_text(state, ["abs", "length", "typeof"])
    state = op.state
    let inner = gen_atom(state, table)
    state = inner.state
    return GenOut(sql: op.sql + "(" + inner.sql + ")", state: state)
  }
  if shape.value == 3 {
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let col = pick_text(state, texts)
    state = col.state
    let op = pick_text(state, ["lower", "upper"])
    state = op.state
    return GenOut(sql: op.sql + "(" + col.sql + ")", state: state)
  }
  if shape.value == 4 {
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let col = pick_text(state, texts)
    state = col.state
    let begin = pick_text(state, ["1", "2"])
    state = begin.state
    let span = pick_text(state, ["1", "2"])
    state = span.state
    return GenOut(sql: "substr(" + col.sql + ", " + begin.sql + ", " + span.sql + ")", state: state)
  }
  if shape.value == 5 {
    let inner = gen_atom(state, table)
    state = inner.state
    let fallback = pick_text(state, ["0", "1", "''", "'z'", "NULL"])
    state = fallback.state
    return GenOut(sql: "coalesce(" + inner.sql + ", " + fallback.sql + ")", state: state)
  }
  if shape.value == 6 {
    let inner = gen_atom(state, table)
    state = inner.state
    let target = pick_text(state, ["INTEGER", "REAL", "TEXT", "NUMERIC"])
    state = target.state
    return GenOut(sql: "CAST(" + inner.sql + " AS " + target.sql + ")", state: state)
  }
  let col = pick_text(state, table.cols)
  state = col.state
  let coll = pick_text(state, ["BINARY", "NOCASE", "RTRIM"])
  state = coll.state
  GenOut(sql: "(" + col.sql + " COLLATE " + coll.sql + ")", state: state)
}

pure gen_group_key(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 8)
  var state = shape.state
  if shape.value == 0 {
    return pick_text(state, table.cols)
  }
  if shape.value == 1 {
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let col = pick_text(state, texts)
    state = col.state
    let coll = pick_text(state, ["BINARY", "NOCASE"])
    state = coll.state
    return GenOut(sql: col.sql + " COLLATE " + coll.sql, state: state)
  }
  if shape.value == 2 {
    let col = pick_text(state, table.cols)
    state = col.state
    return GenOut(sql: col.sql + " IS NULL", state: state)
  }
  if shape.value == 3 {
    let nums = if table.nums.len() > 0 { table.nums } else { table.cols }
    let col = pick_text(state, nums)
    state = col.state
    return GenOut(sql: col.sql + " % 2", state: state)
  }
  if shape.value == 4 {
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let col = pick_text(state, texts)
    state = col.state
    return GenOut(sql: "lower(" + col.sql + ")", state: state)
  }
  if shape.value == 5 {
    let col = pick_text(state, table.cols)
    state = col.state
    return GenOut(sql: "length(" + col.sql + ")", state: state)
  }
  if shape.value == 6 {
    let nums = if table.nums.len() > 0 { table.nums } else { table.cols }
    let col = pick_text(state, nums)
    state = col.state
    return GenOut(sql: "abs(" + col.sql + ")", state: state)
  }
  let col = pick_text(state, table.cols)
  state = col.state
  return GenOut(sql: "coalesce(" + col.sql + ", 0)", state: state)
}

pure gen_simple_pred(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 10)
  var state = shape.state
  let col = pick_text(state, table.cols)
  state = col.state
  if shape.value == 0 { return GenOut(sql: col.sql + " IS NULL", state: state) }
  if shape.value == 1 { return GenOut(sql: col.sql + " IS NOT NULL", state: state) }
  let lit = pick_text(state, LITERALS)
  state = lit.state
  if shape.value == 2 { return GenOut(sql: col.sql + " > " + lit.sql, state: state) }
  if shape.value == 3 { return GenOut(sql: col.sql + " <= " + lit.sql, state: state) }
  if shape.value == 4 { return GenOut(sql: col.sql + " = " + lit.sql, state: state) }
  if shape.value == 5 { return GenOut(sql: col.sql + " <> " + lit.sql, state: state) }
  if shape.value == 6 { return GenOut(sql: col.sql + " BETWEEN " + lit.sql + " AND 3", state: state) }
  if shape.value == 7 { return GenOut(sql: col.sql + " IN (" + lit.sql + ", 1, NULL)", state: state) }
  if shape.value == 8 {
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let text_col = pick_text(state, texts)
    state = text_col.state
    let pattern = pick_text(state, ["'a%'", "'%b%'", "'A%'", "'_'", "'%'"])
    state = pattern.state
    return GenOut(sql: text_col.sql + " LIKE " + pattern.sql, state: state)
  }
  return GenOut(sql: "NOT (" + col.sql + " = " + lit.sql + ")", state: state)
}

pure gen_pred(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 4)
  var state = shape.state
  if shape.value < 2 {
    return gen_simple_pred(state, table)
  }
  if shape.value == 2 {
    let left = gen_simple_pred(state, table)
    state = left.state
    let right = gen_simple_pred(state, table)
    state = right.state
    return GenOut(sql: "(" + left.sql + " AND " + right.sql + ")", state: state)
  }
  let left = gen_simple_pred(state, table)
  state = left.state
  let right = gen_simple_pred(state, table)
  state = right.state
  GenOut(sql: "(" + left.sql + " OR " + right.sql + ")", state: state)
}

pure gen_having(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 10)
  var state = shape.state
  let col = pick_text(state, table.cols)
  state = col.state
  let nums = if table.nums.len() > 0 { table.nums } else { table.cols }
  let num = pick_text(state, nums)
  state = num.state
  let bound = pick_text(state, ["0", "1", "2", "3"])
  state = bound.state
  if shape.value == 0 { return GenOut(sql: "count(*) > " + bound.sql, state: state) }
  if shape.value == 1 { return GenOut(sql: "count(*) <= " + bound.sql, state: state) }
  if shape.value == 2 { return GenOut(sql: "count(*) = 0", state: state) }
  if shape.value == 3 { return GenOut(sql: "count(" + col.sql + ") > 0", state: state) }
  if shape.value == 4 { return GenOut(sql: "sum(" + num.sql + ") > " + bound.sql, state: state) }
  if shape.value == 5 { return GenOut(sql: "avg(" + num.sql + ") IS NOT NULL", state: state) }
  if shape.value == 6 { return GenOut(sql: "min(" + col.sql + ") IS NOT NULL", state: state) }
  if shape.value == 7 { return GenOut(sql: "count(DISTINCT " + col.sql + ") > 0", state: state) }
  if shape.value == 8 { return GenOut(sql: "max(" + col.sql + ") IS NULL", state: state) }
  GenOut(sql: "count(*) <> " + bound.sql, state: state)
}

pure gen_inner_order(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 100)
  var state = shape.state
  if shape.value >= 50 {
    return GenOut(sql: "", state: state)
  }
  var terms: List[Str] = []
  let count_draw = draw_below(state, 2)
  state = count_draw.state
  let term_count = count_draw.value + 1
  var index = 0
  while index < term_count {
    let expr = gen_value_expr(state, table, 1)
    state = expr.state
    var term = expr.sql
    let desc_draw = draw_below(state, 100)
    state = desc_draw.state
    if desc_draw.value < 35 { term += " DESC" }
    let nulls_draw = draw_below(state, 100)
    state = nulls_draw.state
    if nulls_draw.value < 25 {
      if nulls_draw.value < 12 { term += " NULLS FIRST" } else { term += " NULLS LAST" }
    }
    terms += [term]
    index += 1
  }
  GenOut(sql: " ORDER BY " + terms.join(", "), state: state)
}

pure gen_agg_call(state_in: Int, table: TableGen, name: Str, arg_sql: Str, arg2: Str?, uses_minmax: Bool) -> AggGen {
  var state = state_in
  var distinct = false
  let distinct_draw = draw_below(state, 100)
  state = distinct_draw.state
  if distinct_draw.value < 35 and arg2 == null {
    distinct = true
  }
  var order_suffix = ""
  if arg_sql.byte_len() > 0 {
    let order = gen_inner_order(state, table)
    state = order.state
    order_suffix = order.sql
  }
  var filter_suffix = ""
  let filter_draw = draw_below(state, 100)
  state = filter_draw.state
  if filter_draw.value < 35 {
    let pred = gen_pred(state, table)
    state = pred.state
    filter_suffix = " FILTER (WHERE " + pred.sql + ")"
  }
  var prefix = if distinct { "DISTINCT " } else { "" }
  var argument_list = arg_sql
  if arg2 != null { argument_list += ", " + (arg2 ?? "") }
  let sql = name + "(" + prefix + argument_list + order_suffix + ")" + filter_suffix
  AggGen(sql: sql, uses_minmax: uses_minmax, state: state)
}

pure gen_agg(state_in: Int, table: TableGen) -> AggGen {
  let kind = draw_below(state_in, 13)
  var state = kind.state
  if kind.value == 0 {
    var filter_suffix = ""
    let filter_draw = draw_below(state, 100)
    state = filter_draw.state
    if filter_draw.value < 35 {
      let pred = gen_pred(state, table)
      state = pred.state
      filter_suffix = " FILTER (WHERE " + pred.sql + ")"
    }
    return AggGen(sql: "count(*)" + filter_suffix, uses_minmax: false, state: state)
  }
  if kind.value == 1 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "count", arg.sql, null, false)
  }
  if kind.value == 2 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "sum", arg.sql, null, false)
  }
  if kind.value == 3 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "total", arg.sql, null, false)
  }
  if kind.value == 4 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "avg", arg.sql, null, false)
  }
  if kind.value == 5 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "min", arg.sql, null, true)
  }
  if kind.value == 6 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "max", arg.sql, null, true)
  }
  if kind.value == 7 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "group_concat", arg.sql, null, false)
  }
  if kind.value == 8 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    let sep = pick_text(state, ["'-'", "','", "'|'", "' '", "''"])
    state = sep.state
    return gen_agg_call(state, table, "group_concat", arg.sql, sep.sql, false)
  }
  if kind.value == 9 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    let sep = pick_text(state, ["'-'", "','", "'|'", "' '", "''"])
    state = sep.state
    return gen_agg_call(state, table, "string_agg", arg.sql, sep.sql, false)
  }
  if kind.value == 10 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    return gen_agg_call(state, table, "json_group_array", arg.sql, null, false)
  }
  if kind.value == 11 {
    let arg = gen_value_expr(state, table, 1)
    state = arg.state
    let texts = if table.texts.len() > 0 { table.texts } else { table.cols }
    let key = pick_text(state, texts)
    state = key.state
    return gen_agg_call(state, table, "json_group_object", key.sql, arg.sql, false)
  }
  let arg = gen_value_expr(state, table, 1)
  state = arg.state
  let other = gen_value_expr(state, table, 1)
  state = other.state
  let minmax_name = pick_text(state, ["min", "max"])
  state = minmax_name.state
  return gen_agg_call(state, table, minmax_name.sql, arg.sql, null, true)
}

pure gen_bare_expr(state_in: Int, table: TableGen) -> GenOut {
  let shape = draw_below(state_in, 4)
  var state = shape.state
  if shape.value == 0 { return pick_text(state, table.cols) }
  if shape.value == 1 {
    let col = pick_text(state, table.cols)
    state = col.state
    return GenOut(sql: "(" + col.sql + " + 1)", state: state)
  }
  if shape.value == 2 {
    let col = pick_text(state, table.cols)
    state = col.state
    return GenOut(sql: "length(" + col.sql + ")", state: state)
  }
  let col = pick_text(state, table.cols)
  GenOut(sql: "coalesce(" + col.sql + ", 0)", state: col.state)
}

pure gen_query(state_in: Int) -> RandQuery {
  let picked = random_table(state_in)
  let table = picked.table
  var state = picked.state
  let kind = draw_below(state, 10)
  state = kind.state
  var items: List[Str] = []
  var uses_minmax = false
  var ordered = false
  var sql = ""
  if kind.value < 6 {
    var group_keys: List[Str] = []
    let key_draw = draw_below(state, 2)
    state = key_draw.state
    var key_index = 0
    while key_index <= key_draw.value {
      let key = gen_group_key(state, table)
      state = key.state
      group_keys += [key.sql]
      items += [key.sql]
      key_index += 1
    }
    let agg_draw = draw_below(state, 3)
    state = agg_draw.state
    var agg_index = 0
    while agg_index <= agg_draw.value {
      let agg = gen_agg(state, table)
      state = agg.state
      items += [agg.sql]
      if agg.uses_minmax { uses_minmax = true }
      agg_index += 1
    }
    if uses_minmax {
      let bare_draw = draw_below(state, 2)
      state = bare_draw.state
      if bare_draw.value == 0 {
        let bare = gen_bare_expr(state, table)
        state = bare.state
        items += [bare.sql]
      }
    }
    var prefix = "SELECT "
    let distinct_draw = draw_below(state, 100)
    state = distinct_draw.state
    if distinct_draw.value < 20 { prefix = "SELECT DISTINCT " }
    var where_sql = ""
    let where_draw = draw_below(state, 100)
    state = where_draw.state
    if where_draw.value < 50 {
      let pred = gen_pred(state, table)
      state = pred.state
      where_sql = " WHERE " + pred.sql
    }
    var having_sql = ""
    let having_draw = draw_below(state, 100)
    state = having_draw.state
    if having_draw.value < 55 {
      let pred = gen_having(state, table)
      state = pred.state
      having_sql = " HAVING " + pred.sql
    }
    sql = prefix + items.join(", ") + " FROM " + table.name + where_sql + " GROUP BY " + group_keys.join(", ") + having_sql
    let order_draw = draw_below(state, 100)
    state = order_draw.state
    if order_draw.value < 75 {
      var terms: List[Str] = []
      let term_draw = draw_below(state, 3)
      state = term_draw.state
      var term_index = 0
      while term_index < term_draw.value {
        let choice = draw_below(state, 3)
        state = choice.state
        var term = ""
        if choice.value == 0 {
          let pick = draw_below(state, items.len())
          state = pick.state
          let number = pick.value + 1
          term = f"{number}"
        } else if choice.value == 1 {
          let agg = gen_agg(state, table)
          state = agg.state
          term = agg.sql
        } else {
          let bare = gen_bare_expr(state, table)
          state = bare.state
          term = bare.sql
        }
        let dir_draw = draw_below(state, 100)
        state = dir_draw.state
        if dir_draw.value < 30 { term += " DESC" }
        let nulls_draw = draw_below(state, 100)
        state = nulls_draw.state
        if nulls_draw.value < 20 {
          if nulls_draw.value < 10 { term += " NULLS FIRST" } else { term += " NULLS LAST" }
        }
        terms += [term]
        term_index += 1
      }
      var tie_index = 0
      while tie_index < group_keys.len() {
        let number = tie_index + 1
        terms += [f"{number}"]
        tie_index += 1
      }
      sql += " ORDER BY " + terms.join(", ")
      ordered = true
      let limit_draw = draw_below(state, 100)
      state = limit_draw.state
      if limit_draw.value < 35 {
        let limit_pick = draw_below(state, 5)
        state = limit_pick.state
        sql += " LIMIT " + f"{limit_pick.value}"
        let offset_draw = draw_below(state, 100)
        state = offset_draw.state
        if offset_draw.value < 25 {
          let offset_pick = draw_below(state, 3)
          state = offset_pick.state
          sql += " OFFSET " + f"{offset_pick.value}"
        }
      }
    }
  } else {
    let agg_draw = draw_below(state, 4)
    state = agg_draw.state
    var agg_index = 0
    while agg_index <= agg_draw.value {
      let agg = gen_agg(state, table)
      state = agg.state
      items += [agg.sql]
      if agg.uses_minmax { uses_minmax = true }
      agg_index += 1
    }
    if uses_minmax {
      let bare_draw = draw_below(state, 2)
      state = bare_draw.state
      if bare_draw.value == 0 {
        let bare = gen_bare_expr(state, table)
        state = bare.state
        items += [bare.sql]
      }
    }
    var prefix = "SELECT "
    let distinct_draw = draw_below(state, 100)
    state = distinct_draw.state
    if distinct_draw.value < 15 { prefix = "SELECT DISTINCT " }
    var where_sql = ""
    let where_draw = draw_below(state, 100)
    state = where_draw.state
    if where_draw.value < 45 {
      let pred = gen_pred(state, table)
      state = pred.state
      where_sql = " WHERE " + pred.sql
    }
    var having_sql = ""
    let having_draw = draw_below(state, 100)
    state = having_draw.state
    if having_draw.value < 50 {
      let pred = gen_having(state, table)
      state = pred.state
      having_sql = " HAVING " + pred.sql
    }
    sql = prefix + items.join(", ") + " FROM " + table.name + where_sql + having_sql
    let order_draw = draw_below(state, 100)
    state = order_draw.state
    if order_draw.value < 55 {
      var terms: List[Str] = []
      let term_draw = draw_below(state, 2)
      state = term_draw.state
      var term_index = 0
      while term_index <= term_draw.value {
        let choice = draw_below(state, 2)
        state = choice.state
        var term = ""
        if choice.value == 0 {
          let agg = gen_agg(state, table)
          state = agg.state
          term = agg.sql
        } else {
          let bare = gen_bare_expr(state, table)
          state = bare.state
          term = bare.sql
        }
        let dir_draw = draw_below(state, 100)
        state = dir_draw.state
        if dir_draw.value < 35 { term += " DESC" }
        terms += [term]
        term_index += 1
      }
      sql += " ORDER BY " + terms.join(", ")
      ordered = true
    }
    let limit_draw = draw_below(state, 100)
    state = limit_draw.state
    if limit_draw.value < 30 {
      let limit_pick = draw_below(state, 3)
      state = limit_pick.state
      sql += " LIMIT " + f"{limit_pick.value}"
      let offset_draw = draw_below(state, 100)
      state = offset_draw.state
      if offset_draw.value < 20 {
        let offset_pick = draw_below(state, 2)
        state = offset_pick.state
        sql += " OFFSET " + f"{offset_pick.value}"
      }
    }
  }
  RandQuery(sql: sql, ordered: ordered, state: state)
}

proc main() {
  let base = p".work/tmp"
  let _ = base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let root_path = root.host_path()?
  let main_path = root_path / "groups.db"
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
    FixedCase(sql: "SELECT count(*), sum(v), total(v), avg(v), min(v), max(v), group_concat(s) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), count(a), sum(a), total(a), avg(a), min(a), max(a), group_concat(b) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), sum(amount), sum(qty) FROM sales GROUP BY region ORDER BY count(*), sum(amount)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT product, count(*), sum(amount) FROM sales GROUP BY product ORDER BY product", parameters: [], ordered: true),
    FixedCase(sql: "SELECT region, count(*) FROM sales GROUP BY region COLLATE BINARY ORDER BY region COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT amount, count(*) FROM sales GROUP BY amount ORDER BY amount", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM sales GROUP BY region", parameters: [], ordered: false),
    FixedCase(sql: "SELECT count(*), sum(amount) FROM sales GROUP BY amount IS NULL ORDER BY count(*)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), sum(amount) FROM sales GROUP BY length(product) ORDER BY count(*)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v), count(v) FROM all_null GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v) FROM all_null GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT product, count(*) FROM sales GROUP BY product HAVING count(*) >= 3 ORDER BY product", parameters: [], ordered: true),
    FixedCase(sql: "SELECT product, count(*) FROM sales GROUP BY product HAVING sum(amount) > 44 ORDER BY product", parameters: [], ordered: true),
    FixedCase(sql: "SELECT product, count(*) FROM sales GROUP BY product HAVING count(DISTINCT amount) > 1 ORDER BY product", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM sales HAVING count(*) > 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM sales HAVING count(*) > 100", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, sum(v), count(v), count(*) FROM all_null GROUP BY grp HAVING sum(v) IS NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM empty_t GROUP BY a HAVING count(*) > 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM empty_t HAVING count(*) = 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), count(a) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(a), total(a), avg(a), min(a), max(a), group_concat(b) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT b, count(*), count(b) FROM empty_t GROUP BY b", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), sum(amount) FROM sales WHERE id > 100", parameters: [], ordered: true),
    FixedCase(sql: "SELECT total(amount) FROM sales WHERE id > 100", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(v), sum(v), avg(v), min(v), max(v), total(v) FROM all_null WHERE grp = 'x'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(amount), count(*), count(note) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(amount), total(amount), avg(amount) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT min(amount), max(amount), min(price), max(price), min(note), max(note) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(qty), count(qty), avg(qty) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), count(DISTINCT product) FROM sales WHERE product IS NOT NULL", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FILTER (WHERE amount > 10), sum(amount) FILTER (WHERE region LIKE 'E%') FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT amount), count(DISTINCT region), count(DISTINCT product) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(DISTINCT amount), sum(DISTINCT qty), avg(DISTINCT amount), avg(DISTINCT qty) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(DISTINCT product ORDER BY product) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(product, '|' ORDER BY product) FILTER (WHERE qty > 1) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT x), typeof(min(x)), typeof(max(x)), hex(min(x)), hex(max(x)) FROM mixed", parameters: [], ordered: true),
    FixedCase(sql: "SELECT min(name), max(name), min(name COLLATE BINARY), max(name COLLATE BINARY) FROM coll_names", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(k), total(k), min(k), max(k) FROM big", parameters: [], ordered: true),
    FixedCase(sql: "SELECT typeof(avg(k)), CAST(avg(k) AS TEXT) FROM big", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT note), group_concat(note, ':'), group_concat(DISTINCT product ORDER BY product DESC) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(DISTINCT x), sum(x), typeof(sum(x)) FROM mixed", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(1), count(NULL), count(*) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FILTER (WHERE 0), sum(amount) FILTER (WHERE 0), total(amount) FILTER (WHERE 0) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FILTER (WHERE amount IS NOT NULL), count(*) FILTER (WHERE amount IS NULL) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT total(v), sum(v) FROM all_null WHERE grp = 'x'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT a) FROM empty_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT product FROM sales GROUP BY product HAVING avg(amount) > 20 ORDER BY product", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*), count(v) FROM all_null GROUP BY grp HAVING count(v) < count(*) ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FROM pick GROUP BY grp HAVING max(val) IS NOT NULL ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT avg(k) > 0 FROM overflow_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(amount), sum(DISTINCT amount) FROM sales", parameters: [], ordered: true),
    FixedCase(sql: "SELECT region, count(*) FROM sales GROUP BY 1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT region, count(*) FROM sales GROUP BY region ORDER BY count(*) DESC, region COLLATE BINARY", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FROM pick GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val) FROM pick GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, min(val), max(val) FROM pick GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, max(val), min(val) FROM pick WHERE grp = 'a'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, min(val) FROM pick WHERE grp = 'b'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FROM pick WHERE grp = 'c'", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, id, count(*) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, id, min(v), max(v) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, min(v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, max(v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, min(v), count(*) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, max(v), count(*) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, min(v), max(v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id, v, max(v), min(v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, s, min(v) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, id, max(v) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val), max(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), min(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), min(val), MIN(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), min(val), MAX(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val), max(val), MIN(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, count(*), max(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), count(*) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) + 0 FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val) FILTER (WHERE val > 1) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FILTER (WHERE val < 5) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FILTER (WHERE val < 5), min(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val) FILTER (WHERE val > 1), max(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FILTER (WHERE val > 1), min(val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val), max(val) FILTER (WHERE val < 5) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), min(val) FILTER (WHERE val < 5) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val) FILTER (WHERE val > 100) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val) FILTER (WHERE val > 3) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val) FILTER (WHERE val IS NULL OR val > 0) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(DISTINCT val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(DISTINCT val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(DISTINCT val) FILTER (WHERE val > 1) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(DISTINCT val) FILTER (WHERE val > 1) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(val ORDER BY val DESC), max(val ORDER BY val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, min(DISTINCT val ORDER BY val DESC) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, val, min(val) FILTER (WHERE val IS NOT NULL) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, val, min(val) FILTER (WHERE val > 1) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, val, max(val) FILTER (WHERE val < 5) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, min(val), max(val) FILTER (WHERE val < 5) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, min(val) FILTER (WHERE val > 1), max(val) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, max(val) FILTER (WHERE val < 5), min(val) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT name, min(val) FILTER (WHERE 0) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name FROM m GROUP BY grp HAVING min(val) IS NOT NULL ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name FROM m GROUP BY grp ORDER BY max(val), grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name FROM m GROUP BY grp HAVING max(val) > 0 ORDER BY min(val), grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name FROM m GROUP BY grp HAVING max(val) IS NOT NULL ORDER BY max(val), grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name FROM m GROUP BY grp HAVING max(val) IS NOT NULL ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, name, max(val), count(*) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT *, count(*) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT t.*, max(v) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT grp FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT count(*) FROM t GROUP BY grp ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT grp, count(*) FROM t GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t WHERE v > 5 GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t WHERE 0 GROUP BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t WHERE 0 GROUP BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY grp NULLS LAST", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY max(v) NULLS LAST, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY max(g) COLLATE BINARY, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*), sum(v) FROM t GROUP BY grp HAVING count(*) > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY count(*) DESC, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY count(*) DESC, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY count(*) * 2, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp + 1, count(*) FROM t GROUP BY grp ORDER BY grp + 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) AS n FROM t GROUP BY grp ORDER BY n DESC, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY 2 DESC, 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp + 1 AS k, count(*) FROM t GROUP BY k ORDER BY k", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp + 1 AS k, count(*) FROM t GROUP BY k + 1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp AS k, count(*) FROM t GROUP BY k ORDER BY k", parameters: [], ordered: true),
    FixedCase(sql: "SELECT g COLLATE NOCASE AS k, count(*) FROM t GROUP BY k ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT g COLLATE NOCASE AS k, count(*) FROM t GROUP BY 1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT g AS k, count(*) FROM t GROUP BY k COLLATE BINARY ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT g COLLATE NOCASE AS k, count(*) FROM t GROUP BY k COLLATE BINARY ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT v % 2, v, count(*) FROM t GROUP BY v % 2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT v % 2, v, min(v), count(*) FROM t GROUP BY v % 2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT v % 2, v, max(v), count(*) FROM t GROUP BY v % 2 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT v % 2, count(*) FROM t GROUP BY v % 2 HAVING v % 2 = 0 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT y, count(*) FROM ty GROUP BY y ORDER BY y", parameters: [], ordered: true),
    FixedCase(sql: "SELECT coalesce(x,0), typeof(coalesce(x,0)), min(DISTINCT 'A') FROM ty GROUP BY coalesce(x,0) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT coalesce(x,0), typeof(coalesce(x,0)), min(DISTINCT 'A'), min(DISTINCT 2) FROM ty GROUP BY coalesce(x,0) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x, typeof(x), count(*) FROM ty GROUP BY x ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x, typeof(x), min(DISTINCT 'A') FROM ty GROUP BY x ORDER BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT coalesce(x,0), typeof(coalesce(x,0)), min(x) FROM ty GROUP BY coalesce(x,0) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT coalesce(x,0), coalesce(x,0), min(DISTINCT 'A') FROM ty GROUP BY coalesce(x,0) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x + 1, typeof(x + 1), min(DISTINCT 'A') FROM ty GROUP BY x + 1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT CAST(x AS TEXT), min(DISTINCT 'A') FROM ty GROUP BY CAST(x AS TEXT) ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) AS id FROM t HAVING id > 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) AS id FROM t GROUP BY grp HAVING id > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp AS id, count(*) FROM t GROUP BY grp HAVING id > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp AS id, count(*) FROM t GROUP BY grp ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp AS id, id AS orig FROM t ORDER BY id + 0, orig", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) AS c FROM t GROUP BY grp ORDER BY c", parameters: [], ordered: true),
    FixedCase(sql: "SELECT y COLLATE BINARY, count(*) FROM ty GROUP BY y COLLATE BINARY ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT x, count(*) FROM ty GROUP BY x ORDER BY count(*), x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT y, count(DISTINCT x) FROM ty GROUP BY y ORDER BY y", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(DISTINCT val) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT val), count(val), count(*) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, min(val, 1), max(val, 10) FROM m GROUP BY grp ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT min(2, 1), max(2, 1), min(DISTINCT 1, 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT abs(DISTINCT 1), upper(DISTINCT 'a'), coalesce(DISTINCT 1, 2), min(DISTINCT 1, 2)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(ALL v), sum(ALL v), abs(ALL -1) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(s ORDER BY v DESC), group_concat(s ORDER BY v DESC NULLS FIRST), group_concat(s ORDER BY v ASC NULLS LAST) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(s ORDER BY grp), group_concat(s ORDER BY 1), group_concat(s ORDER BY -1) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(s ORDER BY id COLLATE BINARY) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT group_concat(DISTINCT s ORDER BY v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(DISTINCT s ORDER BY v), count(s ORDER BY v), sum(v ORDER BY v), avg(v ORDER BY v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(v ORDER BY v), sum(v ORDER BY v), min(v ORDER BY s), max(v ORDER BY s) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT string_agg(name, '-'), string_agg(name, '-' ORDER BY val) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT json_group_array(s), json_group_object(s, v) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT json_group_array(name ORDER BY val) FILTER (WHERE val > 1) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT json_group_object(name, val ORDER BY val) FROM m", parameters: [], ordered: true),
    FixedCase(sql: "SELECT json_group_array(DISTINCT k ORDER BY v) FROM grp_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT json_group_object(k, v) FROM grp_t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count() FROM t", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), count(1), count(NULL), sum(1), total(1), avg(1), min(1), max(1), group_concat('a'), group_concat(NULL)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), sum(1), total(1), min(1), max(1), group_concat('a') FROM t WHERE 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 AS x, count(*) GROUP BY x", parameters: [], ordered: true),
    FixedCase(sql: "SELECT 1 GROUP BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY 1, 1 ORDER BY 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT id FROM t WHERE max(id, 2) > 3 ORDER BY id", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM t HAVING min(1, 2) = 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM t ORDER BY count(*)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*) FROM t ORDER BY max(v)", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY min(v), max(v), grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY v, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM t GROUP BY grp HAVING v > 5 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp HAVING grp > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY grp LIMIT 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY grp LIMIT 2 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY count(*) DESC LIMIT 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp HAVING count(*) > 1 ORDER BY count(*) DESC LIMIT 1 OFFSET 1", parameters: [], ordered: true),
    FixedCase(sql: "SELECT DISTINCT count(*) FROM t GROUP BY grp", parameters: [], ordered: false),
    FixedCase(sql: "SELECT * FROM v_group ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT sum(n), max(hi), group_concat(grp) FROM v_group", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp FROM v_group WHERE n > 1 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT * FROM v_agg", parameters: [], ordered: true),
    FixedCase(sql: "SELECT count(*), sum(n) FROM v_group WHERE n > 0", parameters: [], ordered: true),
    FixedCase(sql: "SELECT jt1.g, count(*), sum(jt1.a) FROM jt1 JOIN jt2 ON jt1.a = jt2.b GROUP BY jt1.g ORDER BY jt1.g", parameters: [], ordered: true),
    FixedCase(sql: "SELECT m.grp, count(*), max(t.v) FROM m LEFT JOIN t ON m.grp = t.grp GROUP BY m.grp ORDER BY m.grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT m.grp, t.grp, count(*) FROM m JOIN t ON m.grp = t.grp GROUP BY m.grp, t.grp ORDER BY 1, 2", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp HAVING max(v) > 5 ORDER BY grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY 2, grp", parameters: [], ordered: true),
    FixedCase(sql: "SELECT y, count(*) FROM ty GROUP BY y HAVING count(*) > 1 ORDER BY y", parameters: [], ordered: true),
    FixedCase(sql: "SELECT grp, min(val), max(val) FROM pick GROUP BY grp HAVING count(*) = 3 ORDER BY grp", parameters: [], ordered: true),
  ]
  for item in fixed {
    tally.fixed_queries += 1
    tally = compare_query(tally, connection_in, db, item.sql, item.parameters, item.ordered)?
  }

  let errors: List[ErrorCase] = [
    ErrorCase(sql: "SELECT count(*) FROM t GROUP BY nonexistent", parameters: []),
    ErrorCase(sql: "SELECT sum(*) FROM t", parameters: []),
    ErrorCase(sql: "SELECT min(*) FROM t", parameters: []),
    ErrorCase(sql: "SELECT min() FROM t", parameters: []),
    ErrorCase(sql: "SELECT count(DISTINCT) FROM t", parameters: []),
    ErrorCase(sql: "SELECT count(DISTINCT val, grp) FROM m", parameters: []),
    ErrorCase(sql: "SELECT sum(DISTINCT val, grp) FROM m", parameters: []),
    ErrorCase(sql: "SELECT group_concat(DISTINCT name, '-') FROM m", parameters: []),
    ErrorCase(sql: "SELECT string_agg(DISTINCT name, '-') FROM m", parameters: []),
    ErrorCase(sql: "SELECT group_concat(DISTINCT nope, '-') FROM m", parameters: []),
    ErrorCase(sql: "SELECT json_group_array() FROM t", parameters: []),
    ErrorCase(sql: "SELECT json_group_object(1) FROM t", parameters: []),
    ErrorCase(sql: "SELECT abs(1, 2) FROM t", parameters: []),
    ErrorCase(sql: "SELECT abs(1, nope) FROM t", parameters: []),
    ErrorCase(sql: "SELECT abs(nope ORDER BY 1)", parameters: []),
    ErrorCase(sql: "SELECT abs(1) FILTER (WHERE 1)", parameters: []),
    ErrorCase(sql: "SELECT abs(1) FILTER (WHERE nope)", parameters: []),
    ErrorCase(sql: "SELECT abs(1 ORDER BY 1)", parameters: []),
    ErrorCase(sql: "SELECT min(1, 2) FILTER (WHERE 1)", parameters: []),
    ErrorCase(sql: "SELECT upper(*) FROM t", parameters: []),
    ErrorCase(sql: "SELECT nope(missing, 1)", parameters: []),
    ErrorCase(sql: "SELECT min(v, nope) FROM t", parameters: []),
    ErrorCase(sql: "SELECT max(v, nope) FROM t", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t GROUP BY count(*)", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t GROUP BY count(*) + 1", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t GROUP BY count(nope)", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t GROUP BY count(*), nope", parameters: []),
    ErrorCase(sql: "SELECT count(*) AS c FROM t GROUP BY c", parameters: []),
    ErrorCase(sql: "SELECT * FROM t GROUP BY count(*)", parameters: []),
    ErrorCase(sql: "SELECT id FROM t WHERE count(*) > 0", parameters: []),
    ErrorCase(sql: "SELECT id FROM t WHERE count(nope) > 0", parameters: []),
    ErrorCase(sql: "SELECT id FROM t WHERE sum(count(*)) > 0", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t WHERE count(*) > 0 GROUP BY grp", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t WHERE count(*) + 1 > 0 GROUP BY grp", parameters: []),
    ErrorCase(sql: "SELECT id FROM t ORDER BY count(*)", parameters: []),
    ErrorCase(sql: "SELECT id FROM t ORDER BY count(*) + 1", parameters: []),
    ErrorCase(sql: "SELECT id FROM t ORDER BY count(nope)", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t ORDER BY nope", parameters: []),
    ErrorCase(sql: "SELECT grp FROM t GROUP BY grp ORDER BY count(nope)", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t HAVING sum(count(*)) > 1", parameters: []),
    ErrorCase(sql: "SELECT sum(count(*)) FROM t", parameters: []),
    ErrorCase(sql: "SELECT sum(max(v)) FROM t", parameters: []),
    ErrorCase(sql: "SELECT group_concat(s ORDER BY sum(v)) FROM t", parameters: []),
    ErrorCase(sql: "SELECT count(*) FILTER (WHERE count(*) > 0) FROM t", parameters: []),
    ErrorCase(sql: "SELECT sum(count(v)) FROM t", parameters: []),
    ErrorCase(sql: "SELECT id FROM t LIMIT count(*)", parameters: []),
    ErrorCase(sql: "SELECT id FROM t LIMIT max(v)", parameters: []),
    ErrorCase(sql: "SELECT count(*) AS c FROM t WHERE c > 0", parameters: []),
    ErrorCase(sql: "SELECT id FROM t HAVING id > 1", parameters: []),
    ErrorCase(sql: "SELECT 1 HAVING 1", parameters: []),
    ErrorCase(sql: "SELECT 1 HAVING count(*) = 1", parameters: []),
    ErrorCase(sql: "SELECT 1 HAVING sum(1) = 1", parameters: []),
    ErrorCase(sql: "SELECT id FROM t HAVING nope > 0", parameters: []),
    ErrorCase(sql: "SELECT id FROM t HAVING min(id, 2) > 0", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp HAVING nope > 1", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY nope", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY 3", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY 0", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY -1", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY 1, 5", parameters: []),
    ErrorCase(sql: "SELECT grp, count(*) FROM t GROUP BY grp ORDER BY 4", parameters: []),
    ErrorCase(sql: "SELECT * FROM t a JOIN t b ON a.id = b.id AND count(*) > 0", parameters: []),
    ErrorCase(sql: "SELECT a.grp FROM t a JOIN t b ON a.id = b.id AND count(*) > 0 GROUP BY a.grp", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t a JOIN t b ON a.id = b.id AND count(*) > 0", parameters: []),
    ErrorCase(sql: "SELECT * FROM json_each(count(*))", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM json_each(count(*))", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t GROUP BY grp HAVING count(nope) > 0", parameters: []),
    ErrorCase(sql: "SELECT sum(k) FROM overflow_t", parameters: []),
    ErrorCase(sql: "SELECT json_group_array(x) FROM mixed", parameters: []),
    ErrorCase(sql: "SELECT count(*) FILTER (WHERE nope) FROM t", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t GROUP BY no_such", parameters: []),
    ErrorCase(sql: "SELECT count(*) FROM t GROUP BY 1", parameters: []),
    ErrorCase(sql: "SELECT 1 GROUP BY 2", parameters: []),
  ]
  for item in errors {
    tally.fixed_queries += 1
    tally = compare_error(tally, connection_in, db, item.sql, item.parameters)?
  }

  let refusals: List[RefusalCase] = [
    RefusalCase(sql: "SELECT sum(qty) OVER () FROM sales", feature: "window function"),
    RefusalCase(sql: "SELECT row_number() OVER () FROM sales", feature: "window function"),
    RefusalCase(sql: "SELECT rank() OVER () FROM sales", feature: "window function"),
    RefusalCase(sql: "SELECT qty FROM sales WHERE row_number() OVER () = 1", feature: "window function"),
    RefusalCase(sql: "SELECT count(*) OVER () FROM t", feature: "window function"),
    RefusalCase(sql: "SELECT sum(v) FILTER (WHERE v > 0) OVER () FROM t", feature: "window function"),
    RefusalCase(sql: "SELECT grp FROM t GROUP BY grp WINDOW w AS (ORDER BY grp)", feature: "named window"),
    RefusalCase(sql: "SELECT json_extract('{}','$')", feature: "json function"),
    RefusalCase(sql: "SELECT json_array(1,2)", feature: "json function"),
    RefusalCase(sql: "SELECT json_object('a',1)", feature: "json function"),
    RefusalCase(sql: "SELECT json_valid('{}')", feature: "json function"),
    RefusalCase(sql: "SELECT '{\"a\":1}' -> '$.a'", feature: "json function"),
    RefusalCase(sql: "SELECT '{\"a\":1}' ->> '$.a'", feature: "json function"),
    RefusalCase(sql: "SELECT jsonb_group_array(qty) FROM sales", feature: "json function"),
    RefusalCase(sql: "SELECT jsonb_group_object(product, qty) FROM sales", feature: "json function"),
    RefusalCase(sql: "SELECT (SELECT 1)", feature: "subquery"),
    RefusalCase(sql: "SELECT * FROM t WHERE EXISTS (SELECT 1)", feature: "subquery"),
    RefusalCase(sql: "SELECT * FROM (SELECT 1)", feature: "subquery"),
    RefusalCase(sql: "SELECT * FROM t WHERE id IN (SELECT id FROM t)", feature: "subquery"),
    RefusalCase(sql: "SELECT 1 UNION SELECT 2", feature: "compound select"),
    RefusalCase(sql: "SELECT 1 UNION ALL SELECT 2", feature: "compound select"),
    RefusalCase(sql: "WITH c AS (SELECT 1) SELECT * FROM c", feature: "common table expression"),
    RefusalCase(sql: "SELECT * FROM json_tree('{}')", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM pragma_table_info('t')", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM generate_series(1,2)", feature: "table-valued function"),
    RefusalCase(sql: "SELECT * FROM jsonb_each('{}')", feature: "table-valued function"),
  ]
  for item in refusals {
    tally.fixed_queries += 1
    tally = expect_refusal(tally, connection_in, item.sql, item.feature)?
  }

  let wrong_order: List[List[value.Value]] = [[value.SqlInt(999)], [value.SqlInt(2)]]
  let actual_order: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let caught_order = !rows_match_ordered(wrong_order, actual_order)
  let caught_unordered = !rows_match_unordered(wrong_order, actual_order)
  assert caught_order and caught_unordered, "deliberately wrong expectation is rejected"
  print f"negative_control=caught ordered={caught_order} unordered={caught_unordered}"

  let tight = make_connection(snapshot, loaded, limits(2), last_rowid, changes, total_changes)
  let tight_group = parse_select("SELECT grp, count(*) FROM t GROUP BY grp ORDER BY grp")?
  let tight_group_outcome = run_native(tight, tight_group, [])
  var group_limit_refused = false
  if !tight_group_outcome.ok {
    let err = tight_group_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { group_limit_refused = true },
      else => {},
    }
  }
  assert group_limit_refused, "GROUP BY beyond limits.sort_rows fails ResourceLimit"
  let tight_distinct = parse_select("SELECT count(DISTINCT v) FROM t")?
  let tight_distinct_outcome = run_native(tight, tight_distinct, [])
  var distinct_limit_refused = false
  if !tight_distinct_outcome.ok {
    let err = tight_distinct_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { distinct_limit_refused = true },
      else => {},
    }
  }
  assert distinct_limit_refused, "distinct aggregate beyond limits.sort_rows fails ResourceLimit"
  let tight_order = parse_select("SELECT group_concat(s ORDER BY id) FROM t")?
  let tight_order_outcome = run_native(tight, tight_order, [])
  var order_limit_refused = false
  if !tight_order_outcome.ok {
    let err = tight_order_outcome.error ?? failure.DbError.Sql(message: "?")
    match err {
      failure.DbError.ResourceLimit {limit, ..} => if limit == "sort_rows" { order_limit_refused = true },
      else => {},
    }
  }
  assert order_limit_refused, "aggregate ORDER BY buffer beyond limits.sort_rows fails ResourceLimit"
  let allowed = make_connection(snapshot, loaded, limits(6), last_rowid, changes, total_changes)
  let allowed_group = parse_select("SELECT grp, count(*) FROM t GROUP BY grp ORDER BY grp")?
  let allowed_outcome = run_native(allowed, allowed_group, [])
  assert allowed_outcome.ok and allowed_outcome.rows.len() == 3, "three groups fit limits.sort_rows 6"
  print f"group_limit_refusal={group_limit_refused} distinct_limit_refusal={distinct_limit_refused} order_limit_refusal={order_limit_refused} allowed_groups={allowed_outcome.rows.len()}"
  tally.comparisons += 4

  let random_count = 1200
  var seed = 20261226
  var random_index = 0
  while random_index < random_count {
    let generated = gen_query(seed)
    seed = generated.state
    tally.random_queries += 1
    tally = compare_query(tally, connection_in, db, generated.sql, [], generated.ordered)?
    random_index += 1
  }

  db.close()?
  print f"fixed_queries={tally.fixed_queries} random_queries={tally.random_queries}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches} refusals={tally.refusals}"
  if tally.random_queries < 1000 {
    print "GROUP REFERENCE FAILED: fewer than 1000 random queries"
    exit 1
  }
  if tally.comparisons == 0 {
    print "GROUP REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "GROUP REFERENCE FAILED"
    exit 1
  }
  print "GROUP REFERENCE PASSED"
  exit 0
}
