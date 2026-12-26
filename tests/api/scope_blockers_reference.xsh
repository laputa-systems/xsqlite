##! Reference tests for the scope-freeze blockers against SQLite 3.54.1: loadable-extension refusal for the SQL function and open option, ANALYZE writing sqlite_stat1 rows for tables and indexes, the prepared-statement cache with schema-cookie invalidation, and opening file databases without initializing or changing journal mode.

use bytes
use sqlite
use src.api.engine as engine
use src.api.file as file
use src.api.prepared as prepared
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.codec.header as dbheader

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int, refusals: Int, negative_checks: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type OracleParam = Union[Int, Float, Str, Bytes, Bool]?
type Attempt = {ok: Bool, connection: conn.Connection, columns: List[Str], rows: List[List[value.Value]], error: failure.DbError?}
type ExecStep = {stats: Stats, connection: conn.Connection}
type QueryStep = {stats: Stats, connection: conn.Connection}
type OracleOutcome = {ok: Bool, code: Int, message: Str, columns: List[Str], rows: List[List[value.Value]]}
type FileHeld = {database: file.Database, columns: List[Str], rows: List[List[value.Value]], changes: Int, last_rowid: Int}
type HeaderVersions = {read: Int, write: Int}
type PreparedState = {stats: Stats, uncached: conn.Connection, cached: conn.Connection, cache: prepared.Cache}
type CachedAttempt = {ok: Bool, connection: conn.Connection, cache: prepared.Cache, columns: List[Str], rows: List[List[value.Value]], error: failure.DbError?}
type PreparedProcess = {stats: Stats, uncached: conn.Connection, cached: conn.Connection, cache: prepared.Cache, cached_rows: List[List[value.Value]], cached_columns: List[Str], cached_ok: Bool, cached_error: failure.DbError?}
pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, refusals: 0, negative_checks: 0)
}

proc note_case(stats_in: Stats) -> Stats {
  var stats = stats_in
  stats.cases += 1
  stats
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.mismatches += 1
    if stats.reported < 32 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, expected == actual, expected, actual)
}

proc check_bool(stats: Stats, label: Str, actual: Bool, expected: Bool) -> Stats {
  note_bool(stats, label, actual == expected, f"{expected}", f"{actual}")
}

proc check_contains(stats: Stats, label: Str, needle: Str, actual: Str) -> Stats {
  note_bool(stats, label, actual.find(needle) != null, "contains " + needle, actual)
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure value_key(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(number) => "i" + f"{number}",
    value.SqlReal(number) => "r" + real_bits(number).hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
}

pure value_text(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(number) => f"{number}",
    value.SqlReal(number) => f"{number}",
    value.SqlText(data) => data.decode_lossy(),
    value.SqlBlob(data) => data.hex(),
  }
}

proc cell_to_value(cell: SqlCell) -> value.Value {
  let any: Any = cell
  if any == null { return value.SqlNull }
  if any is Int { return value.SqlInt(any) }
  if any is Float { return value.SqlReal(any) }
  if any is Str { return value.SqlText(bytes.from_text(any)) }
  if any is Bytes { return value.SqlBlob(any) }
  value.SqlNull
}

pure bind_value(item: value.Value) -> OracleParam {
  match item {
    value.SqlNull => null,
    value.SqlInt(number) => number,
    value.SqlReal(real_value) => real_value,
    value.SqlText(data) => data.utf8() ?? "",
    value.SqlBlob(data) => data,
  }
}

pure oracle_params(params: List[value.Value]) -> List[OracleParam] {
  var out: List[OracleParam] = []
  for item in params {
    out += [bind_value(item)]
  }
  out
}

proc check_rows(stats_in: Stats, label: Str, expected: List[List[value.Value]], actual: List[List[value.Value]]) -> Stats {
  var stats = check_int(stats_in, label + ".row_count", expected.len(), actual.len())
  let count = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  var row_index = 0
  while row_index < count {
    let left = expected[row_index]
    let right = actual[row_index]
    stats = check_int(stats, label + f".row{row_index}.width", left.len(), right.len())
    let width = if left.len() < right.len() { left.len() } else { right.len() }
    var column_index = 0
    while column_index < width {
      stats = check_text(stats, label + f".row{row_index}.cell{column_index}", value_key(left[column_index]), value_key(right[column_index]))
      column_index += 1
    }
    row_index += 1
  }
  stats
}

proc sqlite_query_rows(db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[List[List[value.Value]]] {
  let answer = db.query(sql, params)?
  var rows: List[List[value.Value]] = []
  for row in answer.rows {
    var cells: List[value.Value] = []
    for cell in row {
      cells += [cell_to_value(cell)]
    }
    rows += [cells]
  }
  Ok(rows)
}

proc sqlite_exec(db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[Unit] {
  let _ = db.execute(sql, params)?
  Ok(())
}

proc sqlite_value_int(db: SqliteDb, sql: Str) -> Result[Int] {
  let rows = sqlite_query_rows(db, sql, [])?
  if rows.len() != 1 or rows[0].len() != 1 {
    return Err(failure.DbError.Misuse(message: "oracle integer query returned wrong shape"))
  }
  match rows[0][0] {
    value.SqlInt(number) => Ok(number),
    else => Err(failure.DbError.Misuse(message: "oracle integer query returned a non-integer")),
  }
}

pure oracle_code(message: Str) -> Int {
  let marker = "Error code "
  let at = message.find(marker)
  if at == null { return 0 }
  let rest = message.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return 0 }
  rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
}

pure oracle_core(message: Str) -> Str {
  let marker = "Error code "
  let at = message.find(marker)
  if at == null { return message }
  let rest = message.byte_slice(offset: (at ?? 0) + marker.byte_len())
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

proc oracle_query_outcome(db: SqliteDb, sql: Str, params: List[OracleParam]) -> OracleOutcome {
  match db.query(sql, params) {
    Ok(answer) => {
      var rows: List[List[value.Value]] = []
      for row in answer.rows {
        var cells: List[value.Value] = []
        for cell in row {
          cells += [cell_to_value(cell)]
        }
        rows += [cells]
      }
      OracleOutcome(ok: true, code: 0, message: "", columns: answer.columns, rows: rows)
    },
    Err(error) => OracleOutcome(ok: false, code: oracle_code(error.message), message: oracle_core(error.message), columns: [], rows: []),
  }
}

proc oracle_exec_outcome(db: SqliteDb, sql: Str, params: List[OracleParam]) -> OracleOutcome {
  match db.execute(sql, params) {
    Ok(_) => OracleOutcome(ok: true, code: 0, message: "", columns: [], rows: []),
    Err(error) => OracleOutcome(ok: false, code: oracle_code(error.message), message: oracle_core(error.message), columns: [], rows: []),
  }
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

pure error_text(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {message, ..} => message,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.TooBig {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.Busy {message} => message,
    failure.DbError.BusyRecovery {message} => message,
    failure.DbError.BusySnapshot {message} => message,
    failure.DbError.Locked {message} => message,
    failure.DbError.ReadOnly {message} => message,
    failure.DbError.Interrupted {message} => message,
    failure.DbError.SchemaChanged {message} => message,
    failure.DbError.CantOpen {message} => message,
    failure.DbError.NotADatabase {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Io {message, ..} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
  }
}

pure error_feature(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Unsupported {feature, ..} => feature,
    else => "",
  }
}

proc parse_one(sql: Str, limits: transaction.Limits) -> Result[ast.Parsed, failure.DbError] {
  let maybe = parser.parse_next(sql, limits)?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "incomplete input"))
  }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc engine_attempt(connection: conn.Connection, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[Attempt, failure.DbError] {
  match parser.parse_next(sql, limits) {
    Err(error) => Ok(Attempt(ok: false, connection: connection, columns: [], rows: [], error: error)),
    Ok(maybe) => {
      if maybe == null {
        return Ok(Attempt(ok: false, connection: connection, columns: [], rows: [], error: failure.DbError.Sql(message: "incomplete input")))
      }
      let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
      match engine.execute(connection, parsed, params) {
        Err(error) => Ok(Attempt(ok: false, connection: connection, columns: [], rows: [], error: error)),
        Ok(execution) => {
          var rows: List[List[value.Value]] = []
          let attempt = try {
            for row in execution.cursor.rows {
              rows += [row]
            }
            Ok(())
          }
          match attempt {
            Ok(_) => Ok(Attempt(ok: true, connection: execution.connection, columns: execution.cursor.columns, rows: rows, error: null)),
            Err(error) => Ok(Attempt(ok: false, connection: connection, columns: [], rows: [], error: to_db_error(error))),
          }
        },
      }
    },
  }
}

proc cached_execute_attempt(cache: prepared.Cache, connection: conn.Connection, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[CachedAttempt, failure.DbError] {
  match prepared.prepare_cached(cache, sql, connection.schema.cookie, limits) {
    Err(error) => Ok(CachedAttempt(ok: false, connection: connection, cache: cache, columns: [], rows: [], error: error)),
    Ok(preparation) => {
      match engine.execute(connection, preparation.prepared, params) {
        Err(error) => Ok(CachedAttempt(ok: false, connection: connection, cache: preparation.cache, columns: [], rows: [], error: error)),
        Ok(execution) => {
          var rows: List[List[value.Value]] = []
          let attempt = try {
            for row in execution.cursor.rows {
              rows += [row]
            }
            Ok(())
          }
          match attempt {
            Ok(_) => Ok(CachedAttempt(ok: true, connection: execution.connection, cache: preparation.cache, columns: execution.cursor.columns, rows: rows, error: null)),
            Err(error) => Ok(CachedAttempt(ok: false, connection: connection, cache: preparation.cache, columns: [], rows: [], error: to_db_error(error))),
          }
        },
      }
    },
  }
}

proc file_run(db: file.Database, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[FileHeld, failure.DbError] {
  let parsed = parse_one(sql, limits)?
  let call = file.step(db, parsed, params)
  match call.result {
    Err(error) => Err(error),
    Ok(step) => Ok(FileHeld(database: call.database, columns: step.columns, rows: step.rows, changes: step.connection.changes, last_rowid: step.connection.last_rowid)),
  }
}

proc sidecar(path: Path, suffix: Str) -> Path {
  (path.parent() ?? p".") / (path.name() + suffix)
}

proc clean_db(path: Path) {
  for suffix in ["", "-journal", "-wal", "-shm"] {
    let _ = sidecar(path, suffix).unlink()
  }
}

proc header_versions(path: Path) -> Result[HeaderVersions] {
  let data = path.read_bytes()?
  let decoded = dbheader.decode(data[..100])?
  Ok(HeaderVersions(read: decoded.read_version, write: decoded.write_version))
}

proc check_headers(stats: Stats, label: Str, path: Path, read_version: Int, write_version: Int) -> Result[Stats] {
  let header = header_versions(path)?
  var next = check_int(stats, label + ".header_read", read_version, header.read)
  next = check_int(next, label + ".header_write", write_version, header.write)
  Ok(next)
}

pure int_cell(item: value.Value) -> Int {
  match item {
    value.SqlInt(number) => number,
    else => -1,
  }
}

proc run_both_exec(stats_in: Stats, connection: conn.Connection, db: SqliteDb, label: Str, sql: Str, limits: transaction.Limits) -> Result[ExecStep, failure.DbError] {
  var stats = note_case(stats_in)
  let oracle = oracle_exec_outcome(db, sql, [])
  let native = engine_attempt(connection, sql, [], limits)?
  stats = check_bool(stats, label + ".ok", native.ok, oracle.ok)
  if oracle.ok and native.ok {
    return Ok(ExecStep(stats: stats, connection: native.connection))
  }
  if !oracle.ok and !native.ok {
    let error = native.error ?? failure.DbError.Misuse(message: "missing engine refusal")
    stats = check_int(stats, label + ".code", oracle.code, failure.result_code(error).extended)
    stats = check_text(stats, label + ".message", oracle.message, error_text(error))
    return Ok(ExecStep(stats: stats, connection: connection))
  }
  Ok(ExecStep(stats: stats, connection: native.connection))
}

proc run_both_query(stats_in: Stats, connection: conn.Connection, db: SqliteDb, label: Str, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[QueryStep, failure.DbError] {
  var stats = note_case(stats_in)
  let oracle = oracle_query_outcome(db, sql, oracle_params(params))
  let native = engine_attempt(connection, sql, params, limits)?
  stats = check_bool(stats, label + ".ok", native.ok, oracle.ok)
  if oracle.ok and native.ok {
    stats = check_text(stats, label + ".columns", oracle.columns.join(","), native.columns.join(","))
    stats = check_rows(stats, label + ".rows", oracle.rows, native.rows)
    return Ok(QueryStep(stats: stats, connection: native.connection))
  }
  if !oracle.ok and !native.ok {
    let error = native.error ?? failure.DbError.Misuse(message: "missing engine refusal")
    stats = check_int(stats, label + ".code", oracle.code, failure.result_code(error).extended)
    stats = check_text(stats, label + ".message", oracle.message, error_text(error))
    return Ok(QueryStep(stats: stats, connection: connection))
  }
  Ok(QueryStep(stats: stats, connection: native.connection))
}

proc scenario_extensions(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let db = sqlite.memory()?
  let oracle_outcome = oracle_query_outcome(db, "SELECT load_extension('x')", [])
  stats = check_bool(stats, "extension.oracle.refused", !oracle_outcome.ok, true)
  stats = check_int(stats, "extension.oracle.code", 1, oracle_outcome.code)
  stats = check_text(stats, "extension.oracle.message", "not authorized", oracle_outcome.message)

  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let refusal = engine_attempt(connection, "SELECT load_extension('x')", [], limits())?
  stats = check_bool(stats, "extension.sql.refused", !refusal.ok, true)
  if !refusal.ok {
    let error = refusal.error ?? failure.DbError.Misuse(message: "missing refusal")
    stats = check_text(stats, "extension.sql.feature", "load_extension", error_feature(error))
    stats = check_text(stats, "extension.sql.message", oracle_outcome.message, error_text(error))
    stats = check_int(stats, "extension.sql.code", oracle_outcome.code, failure.result_code(error).extended)
    stats.refusals += 1
  }
  let lowercase = engine_attempt(connection, "SELECT LOAD_EXTENSION('x')", [], limits())?
  stats = check_bool(stats, "extension.sql.lowercase_refused", !lowercase.ok, true)
  if !lowercase.ok {
    let error = lowercase.error ?? failure.DbError.Misuse(message: "missing lowercase refusal")
    stats = check_text(stats, "extension.sql.lowercase_feature", "load_extension", error_feature(error))
    stats = check_text(stats, "extension.sql.lowercase_message", "not authorized", error_text(error))
  }
  let wrapped = engine_attempt(connection, "CREATE TABLE ext_probe(a DEFAULT (load_extension('x')))", [], limits())?
  stats = check_bool(stats, "extension.sql.in_ddl_refused", !wrapped.ok, true)
  let empty_schema = engine_attempt(connection, "SELECT name FROM sqlite_schema ORDER BY name", [], limits())?
  stats = check_bool(stats, "extension.sql.ddl_unchanged", empty_schema.ok, true)
  if empty_schema.ok {
    stats = check_int(stats, "extension.sql.ddl_no_rows", 0, empty_schema.rows.len())
  }

  let oracle_zero = oracle_query_outcome(db, "SELECT load_extension()", [])
  let zero = engine_attempt(connection, "SELECT load_extension()", [], limits())?
  stats = check_bool(stats, "extension.arity.refused", !zero.ok, true)
  if !zero.ok {
    let error = zero.error ?? failure.DbError.Misuse(message: "missing arity refusal")
    stats = check_int(stats, "extension.arity.code", oracle_zero.code, failure.result_code(error).extended)
    stats = check_text(stats, "extension.arity.message", oracle_zero.message, error_text(error))
  }

  let column_ok = engine_attempt(connection, "CREATE TABLE le(load_extension)", [], limits())?
  stats = check_bool(stats, "extension.column.create", column_ok.ok, true)
  connection = column_ok.connection
  let column_insert = engine_attempt(connection, "INSERT INTO le VALUES(7)", [], limits())?
  stats = check_bool(stats, "extension.column.insert", column_insert.ok, true)
  connection = column_insert.connection
  let _ = sqlite_exec(db, "CREATE TABLE le(load_extension)", [])?
  let _ = sqlite_exec(db, "INSERT INTO le VALUES(7)", [])?
  let column_select = run_both_query(stats, connection, db, "extension.column.select", "SELECT load_extension FROM le", [], limits())?
  stats = column_select.stats
  connection = column_select.connection

  let missing_file = dir / "extension_open.db"
  clean_db(missing_file)
  let oracle_created = dir / "extension_oracle.db"
  clean_db(oracle_created)
  let oracle_db = sqlite.open(oracle_created, mode: .Create, busy_timeout: 1000ms)?
  let oracle_db_refusal = oracle_query_outcome(oracle_db, "SELECT load_extension('x')", [])
  let _ = oracle_db.close()?
  stats = check_text(stats, "extension.open.oracle_message", "not authorized", oracle_db_refusal.message)

  match file.open(missing_file, conn.OpenCreate, limits(), conn.Durable, conn.ExtensionEnabled) {
    Ok(_) => { stats = check_bool(stats, "extension.open.refused", false, true) },
    Err(error) => {
      stats = check_bool(stats, "extension.open.refused", true, true)
      stats = check_text(stats, "extension.open.feature", "load_extension", error_feature(error))
      stats = check_text(stats, "extension.open.message", oracle_db_refusal.message, error_text(error))
      stats = check_int(stats, "extension.open.code", oracle_db_refusal.code, failure.result_code(error).extended)
      stats.refusals += 1
    },
  }
  let file_exists = missing_file.exists() ?? true
  stats = check_bool(stats, "extension.open.no_file", file_exists, false)

  match engine.open_memory(conn.OpenCreate, limits(), conn.Durable, conn.ExtensionEnabled) {
    Ok(_) => { stats = check_bool(stats, "extension.memory_open.refused", false, true) },
    Err(error) => {
      stats = check_bool(stats, "extension.memory_open.refused", true, true)
      stats = check_text(stats, "extension.memory_open.feature", "load_extension", error_feature(error))
      stats = check_text(stats, "extension.memory_open.message", "not authorized", error_text(error))
      stats.refusals += 1
    },
  }

  var default_file = file.open(missing_file, conn.OpenCreate, limits(), conn.Durable, conn.ExtensionDisabled)?
  let default_held = file_run(default_file, "CREATE TABLE t(a)", [], limits())?
  default_file = default_held.database
  let default_select = file_run(default_file, "SELECT load_extension('x')", [], limits())
  match default_select {
    Ok(_) => { stats = check_bool(stats, "extension.file.sql_refused", false, true) },
    Err(error) => {
      stats = check_bool(stats, "extension.file.sql_refused", true, true)
      stats = check_text(stats, "extension.file.sql_feature", "load_extension", error_feature(error))
      stats = check_text(stats, "extension.file.sql_message", "not authorized", error_text(error))
      stats.refusals += 1
    },
  }
  let _ = file.close(default_file)?
  let _ = db.close()?
  Ok(stats)
}

proc setup_analyze(schema_sql: List[Str], connection_in: conn.Connection, db: SqliteDb, prefix: Str, stats_in: Stats) -> Result[QueryStep, failure.DbError] {
  var stats = stats_in
  var connection = connection_in
  var index = 0
  for sql in schema_sql {
    let step = run_both_exec(stats, connection, db, f"{prefix}.{index}", sql, limits())?
    stats = step.stats
    connection = step.connection
    index += 1
  }
  Ok(QueryStep(stats: stats, connection: connection))
}

proc query_stat1(stats_in: Stats, connection: conn.Connection, db: SqliteDb, label: Str) -> Result[QueryStep, failure.DbError] {
  run_both_query(stats_in, connection, db, label, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [], limits())
}

proc analyze_setup_sql() -> List[Str] {
  let items: List[Str] = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, c TEXT)",
    "INSERT INTO t VALUES(1,1,1,'x'),(2,1,2,'y'),(3,2,1,'z'),(4,2,2,NULL),(5,3,1,NULL),(6,NULL,1,'w'),(7,NULL,2,'v')",
    "CREATE INDEX t_a ON t(a)",
    "CREATE INDEX t_ab ON t(a, b DESC)",
    "CREATE UNIQUE INDEX t_c ON t(c)",
    "CREATE TABLE no_index(x)",
    "INSERT INTO no_index VALUES(1),(2)",
    "CREATE TABLE empty_indexed(x, y)",
    "CREATE INDEX empty_indexed_i ON empty_indexed(x)",
    "CREATE TABLE partial(a, b)",
    "CREATE INDEX partial_i ON partial(a) WHERE b > 0",
    "INSERT INTO partial VALUES(1,1),(1,0),(2,1),(2,2)",
    "CREATE TABLE empty_partial(a, b)",
    "CREATE INDEX empty_partial_i ON empty_partial(a) WHERE b > 0",
    "CREATE TABLE only_partial(a, b)",
    "CREATE INDEX only_partial_i ON only_partial(a) WHERE b > 0",
    "INSERT INTO only_partial VALUES(1,1),(2,0),(3,2)",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, v INT, w INT) WITHOUT ROWID",
    "INSERT INTO wr VALUES('a',1,1),('b',1,2),('c',2,1),('d',2,2)",
    "CREATE INDEX wr_v ON wr(v, w)",
    "CREATE TABLE coll(a TEXT COLLATE NOCASE)",
    "CREATE INDEX coll_i ON coll(a)",
    "INSERT INTO coll VALUES('a'),('A'),('b'),('a')",
    "CREATE TABLE uniq(a NOT NULL UNIQUE, b NOT NULL, UNIQUE(a,b))",
    "INSERT INTO uniq VALUES(1,1),(1,2),(2,1),(2,2),(3,1)",
    "CREATE TABLE le_view_source(a)",
    "CREATE VIEW vw AS SELECT a FROM le_view_source"
  ]
  items
}

proc analyze_file_setup_sql() -> List[Str] {
  let items: List[Str] = [
    "CREATE TABLE ft(id INTEGER PRIMARY KEY, a, b)",
    "INSERT INTO ft VALUES(1,1,2),(2,1,3),(3,2,2),(4,2,4),(5,3,3)",
    "CREATE INDEX ft_a ON ft(a)",
    "CREATE INDEX ft_ab ON ft(a, b DESC)",
    "CREATE TABLE no_index(x)",
    "INSERT INTO no_index VALUES(1),(2)"
  ]
  items
}

proc scenario_analyze(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let odb = sqlite.memory()?
  var conn = engine.open_memory(conn.OpenCreate, limits())?
  let setup = setup_analyze(analyze_setup_sql(), conn, odb, "analyze.setup", stats)?
  stats = setup.stats
  conn = setup.connection
  let oracle_version_before = sqlite_value_int(odb, "PRAGMA schema_version")?
  let engine_version_before = conn.schema.cookie

  let initial = run_both_exec(stats, conn, odb, "analyze.initial", "ANALYZE", limits())?
  stats = initial.stats
  conn = initial.connection
  let schema1 = query_stat1(stats, conn, odb, "analyze.initial.stat1")?
  stats = schema1.stats
  conn = schema1.connection
  let sql1 = run_both_query(stats, conn, odb, "analyze.initial.sql", "SELECT sql FROM sqlite_schema WHERE name = 'sqlite_stat1'", [], limits())?
  stats = sql1.stats
  conn = sql1.connection
  let oracle_version_after = sqlite_value_int(odb, "PRAGMA schema_version")?
  let engine_version_after = conn.schema.cookie
  stats = check_int(stats, "analyze.delta.oracle", 1, oracle_version_after - oracle_version_before)
  stats = check_int(stats, "analyze.delta.engine", 1, engine_version_after - engine_version_before)
  stats = check_int(stats, "analyze.delta.match", oracle_version_after - oracle_version_before, engine_version_after - engine_version_before)
  let integrity1 = run_both_query(stats, conn, odb, "analyze.initial.integrity", "PRAGMA integrity_check", [], limits())?
  stats = integrity1.stats
  conn = integrity1.connection
  let stat_table = run_both_query(stats, conn, odb, "analyze.initial.table_count", "SELECT count(*) FROM sqlite_schema WHERE name = 'sqlite_stat1'", [], limits())?
  stats = stat_table.stats
  conn = stat_table.connection

  let t_only = run_both_exec(stats, conn, odb, "analyze.table_t", "ANALYZE t", limits())?
  stats = t_only.stats
  conn = t_only.connection
  let t_only_rows = query_stat1(stats, conn, odb, "analyze.table_t.stat1")?
  stats = t_only_rows.stats
  conn = t_only_rows.connection
  let t_index = run_both_exec(stats, conn, odb, "analyze.index_t_a", "ANALYZE t_a", limits())?
  stats = t_index.stats
  conn = t_index.connection
  let t_index_rows = query_stat1(stats, conn, odb, "analyze.index_t_a.stat1")?
  stats = t_index_rows.stats
  conn = t_index_rows.connection
  let insert_extra = run_both_exec(stats, conn, odb, "analyze.insert_extra", "INSERT INTO t VALUES(8, 3, 2, 'u')", limits())?
  stats = insert_extra.stats
  conn = insert_extra.connection
  let update_stats = run_both_exec(stats, conn, odb, "analyze.update_t", "ANALYZE t", limits())?
  stats = update_stats.stats
  conn = update_stats.connection
  let update_rows = query_stat1(stats, conn, odb, "analyze.update_t.stat1")?
  stats = update_rows.stats
  conn = update_rows.connection
  let main_query = run_both_exec(stats, conn, odb, "analyze.main_qualified", "ANALYZE main.t", limits())?
  stats = main_query.stats
  conn = main_query.connection
  let main_rows = query_stat1(stats, conn, odb, "analyze.main_qualified.stat1")?
  stats = main_rows.stats
  conn = main_rows.connection
  let bare_main = run_both_exec(stats, conn, odb, "analyze.bare_main", "ANALYZE main", limits())?
  stats = bare_main.stats
  conn = bare_main.connection
  let bare_main_rows = query_stat1(stats, conn, odb, "analyze.bare_main.stat1")?
  stats = bare_main_rows.stats
  conn = bare_main_rows.connection
  let empty_table = run_both_exec(stats, conn, odb, "analyze.empty_table", "ANALYZE empty_indexed", limits())?
  stats = empty_table.stats
  conn = empty_table.connection
  let empty_table_rows = query_stat1(stats, conn, odb, "analyze.empty_table.stat1")?
  stats = empty_table_rows.stats
  conn = empty_table_rows.connection
  let empty_partial = run_both_exec(stats, conn, odb, "analyze.empty_partial", "ANALYZE empty_partial", limits())?
  stats = empty_partial.stats
  conn = empty_partial.connection
  let empty_partial_rows = query_stat1(stats, conn, odb, "analyze.empty_partial.stat1")?
  stats = empty_partial_rows.stats
  conn = empty_partial_rows.connection
  let only_partial = run_both_exec(stats, conn, odb, "analyze.only_partial", "ANALYZE only_partial", limits())?
  stats = only_partial.stats
  conn = only_partial.connection
  let only_partial_rows = query_stat1(stats, conn, odb, "analyze.only_partial.stat1")?
  stats = only_partial_rows.stats
  conn = only_partial_rows.connection
  let view_analyze = run_both_exec(stats, conn, odb, "analyze.view", "ANALYZE vw", limits())?
  stats = view_analyze.stats
  conn = view_analyze.connection
  let view_rows = query_stat1(stats, conn, odb, "analyze.view.stat1")?
  stats = view_rows.stats
  conn = view_rows.connection

  let missing = run_both_exec(stats, conn, odb, "analyze.missing", "ANALYZE missing_table", limits())?
  stats = missing.stats
  conn = missing.connection
  let missing_qualified = run_both_exec(stats, conn, odb, "analyze.missing_qualified", "ANALYZE main.missing_table", limits())?
  stats = missing_qualified.stats
  conn = missing_qualified.connection
  let after_missing = query_stat1(stats, conn, odb, "analyze.missing.stat1_unchanged")?
  stats = after_missing.stats
  conn = after_missing.connection

  let changes_before = run_both_query(stats, conn, odb, "analyze.counters.before", "SELECT changes(), total_changes(), last_insert_rowid()", [], limits())?
  stats = changes_before.stats
  conn = changes_before.connection
  let counted = run_both_exec(stats, conn, odb, "analyze.counters.analyze", "ANALYZE", limits())?
  stats = counted.stats
  conn = counted.connection
  let changes_after = run_both_query(stats, conn, odb, "analyze.counters.after", "SELECT changes(), total_changes(), last_insert_rowid()", [], limits())?
  stats = changes_after.stats
  conn = changes_after.connection

  let query_only_on = run_both_exec(stats, conn, odb, "analyze.readonly.on", "PRAGMA query_only = ON", limits())?
  stats = query_only_on.stats
  conn = query_only_on.connection
  let query_only_analyze = run_both_exec(stats, conn, odb, "analyze.readonly.refused", "ANALYZE", limits())?
  stats = query_only_analyze.stats
  conn = query_only_analyze.connection
  let query_only_off = run_both_exec(stats, conn, odb, "analyze.readonly.off", "PRAGMA query_only = OFF", limits())?
  stats = query_only_off.stats
  conn = query_only_off.connection

  let readonly_connection = conn.Connection(mode: conn.OpenReadOnly, snapshot: conn.snapshot, schema: conn.schema, state: conn.state, journal: conn.journal, sync: conn.sync, limits: conn.limits, foreign_keys: conn.foreign_keys, savepoints: conn.savepoints, last_rowid: conn.last_rowid, changes: conn.changes, total_changes: conn.total_changes, pragmas: conn.pragmas, attached: conn.attached)
  let readonly_attempt = engine_attempt(readonly_connection, "ANALYZE", [], limits())?
  stats = check_bool(stats, "analyze.readonly_connection.refused", !readonly_attempt.ok, true)
  if !readonly_attempt.ok {
    let error = readonly_attempt.error ?? failure.DbError.Misuse(message: "missing readonly refusal")
    stats = check_int(stats, "analyze.readonly_connection.code", 8, failure.result_code(error).primary)
    stats = check_text(stats, "analyze.readonly_connection.message", "attempt to write a readonly database", error_text(error))
    stats.refusals += 1
  }

  let odb_tx = sqlite.memory()?
  var conn_tx = engine.open_memory(conn.OpenCreate, limits())?
  let tx_setup = setup_analyze(["CREATE TABLE tt(a)", "CREATE INDEX tti ON tt(a)", "INSERT INTO tt VALUES(1),(1),(2)"], conn_tx, odb_tx, "analyze.tx_setup", stats)?
  stats = tx_setup.stats
  conn_tx = tx_setup.connection
  let tx_oracle_before = sqlite_value_int(odb_tx, "PRAGMA schema_version")?
  let tx_engine_before = conn_tx.schema.cookie
  let tx_begin = run_both_exec(stats, conn_tx, odb_tx, "analyze.tx_begin", "BEGIN", limits())?
  stats = tx_begin.stats
  conn_tx = tx_begin.connection
  let tx_analyze = run_both_exec(stats, conn_tx, odb_tx, "analyze.tx_analyze", "ANALYZE", limits())?
  stats = tx_analyze.stats
  conn_tx = tx_analyze.connection
  let tx_rollback = run_both_exec(stats, conn_tx, odb_tx, "analyze.tx_rollback", "ROLLBACK", limits())?
  stats = tx_rollback.stats
  conn_tx = tx_rollback.connection
  let tx_schema = run_both_query(stats, conn_tx, odb_tx, "analyze.tx_schema", "SELECT count(*) FROM sqlite_schema WHERE name = 'sqlite_stat1'", [], limits())?
  stats = tx_schema.stats
  conn_tx = tx_schema.connection
  let tx_oracle_after = sqlite_value_int(odb_tx, "PRAGMA schema_version")?
  let tx_engine_after = conn_tx.schema.cookie
  stats = check_int(stats, "analyze.tx.oracle_unchanged", 0, tx_oracle_after - tx_oracle_before)
  stats = check_int(stats, "analyze.tx.engine_unchanged", 0, tx_engine_after - tx_engine_before)

  let engine_file = dir / "analyze_engine.db"
  let oracle_file = dir / "analyze_oracle.db"
  clean_db(engine_file)
  clean_db(oracle_file)
  var fdb = file.open(engine_file, conn.OpenCreate, limits())?
  for sql in analyze_file_setup_sql() {
    let held = file_run(fdb, sql, [], limits())?
    fdb = held.database
  }
  let engine_file_before = fdb.connection.schema.cookie
  let analyze_file_held = file_run(fdb, "ANALYZE", [], limits())?
  fdb = analyze_file_held.database
  let engine_file_after = fdb.connection.schema.cookie
  let _ = file.close(fdb)?
  let ofdb = sqlite.open(oracle_file, mode: .Create, busy_timeout: 5000ms)?
  for sql in analyze_file_setup_sql() {
    let _ = sqlite_exec(ofdb, sql, [])?
  }
  let oracle_file_before = sqlite_value_int(ofdb, "PRAGMA schema_version")?
  let _ = sqlite_exec(ofdb, "ANALYZE", [])?
  let _ = ofdb.close()?
  let sq_engine = sqlite.open(engine_file, mode: .ReadOnly, busy_timeout: 5000ms)?
  let sq_oracle = sqlite.open(oracle_file, mode: .ReadOnly, busy_timeout: 5000ms)?
  let file_expected = sqlite_query_rows(sq_oracle, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [])?
  let file_actual = sqlite_query_rows(sq_engine, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [])?
  stats = check_rows(stats, "analyze.file.stat1", file_expected, file_actual)
  let file_integrity = sqlite_query_rows(sq_engine, "PRAGMA integrity_check", [])?
  stats = check_rows(stats, "analyze.file.integrity", [[value.SqlText(bytes.from_text("ok"))]], file_integrity)
  let file_version_expected = sqlite_value_int(sq_oracle, "PRAGMA schema_version")?
  stats = check_int(stats, "analyze.file.delta_oracle", 1, file_version_expected - oracle_file_before)
  stats = check_int(stats, "analyze.file.delta_engine", 1, engine_file_after - engine_file_before)
  stats = check_int(stats, "analyze.file.schema_delta_match", file_version_expected - oracle_file_before, engine_file_after - engine_file_before)
  let _ = sq_engine.close()?
  let _ = sq_oracle.close()?

  let ro_file = file.open(engine_file, conn.OpenReadOnly, limits())?
  let ro_stat = file_run(ro_file, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [], limits())?
  stats = check_rows(stats, "analyze.file.engine_ro_stat1", file_expected, ro_stat.rows)
  let _ = file.close(ro_stat.database)?

  var fdb2 = file.open(engine_file, conn.OpenReadWrite, limits())?
  let update_file = file_run(fdb2, "INSERT INTO ft VALUES(6, 3, 5)", [], limits())?
  fdb2 = update_file.database
  let reanalyze_file = file_run(fdb2, "ANALYZE ft", [], limits())?
  fdb2 = reanalyze_file.database
  let _ = file.close(fdb2)?
  let ofdb2 = sqlite.open(oracle_file, mode: .ReadWrite, busy_timeout: 5000ms)?
  let _ = sqlite_exec(ofdb2, "INSERT INTO ft VALUES(6, 3, 5)", [])?
  let _ = sqlite_exec(ofdb2, "ANALYZE ft", [])?
  let _ = ofdb2.close()?
  let sq_e2 = sqlite.open(engine_file, mode: .ReadOnly, busy_timeout: 5000ms)?
  let sq_o2 = sqlite.open(oracle_file, mode: .ReadOnly, busy_timeout: 5000ms)?
  let expected2 = sqlite_query_rows(sq_o2, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [])?
  let actual2 = sqlite_query_rows(sq_e2, "SELECT tbl, idx, stat FROM sqlite_stat1 ORDER BY tbl, idx", [])?
  stats = check_rows(stats, "analyze.file.updated_stat1", expected2, actual2)
  let _ = sq_e2.close()?
  let _ = sq_o2.close()?
  let _ = odb.close()?
  Ok(stats)
}

proc prep_exec_inner(state_in: PreparedState, db: SqliteDb, label: Str, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[PreparedState] {
  var stats = note_case(state_in.stats)
  let lower = sql.lower()
  let is_ddl = lower.starts_with("create ") or lower.starts_with("alter ") or lower.starts_with("drop ") or lower.starts_with("analyze")
  var oracle_before = 0
  var uncached_before = 0
  var cached_before = 0
  if is_ddl {
    oracle_before = sqlite_value_int(db, "PRAGMA schema_version")?
    uncached_before = state_in.uncached.schema.cookie
    cached_before = state_in.cached.schema.cookie
  }
  let oracle = oracle_exec_outcome(db, sql, oracle_params(params))
  let uncached = engine_attempt(state_in.uncached, sql, params, limits)?
  let cached = cached_execute_attempt(state_in.cache, state_in.cached, sql, params, limits)?
  stats = check_bool(stats, label + ".uncached_ok", uncached.ok, oracle.ok)
  stats = check_bool(stats, label + ".cached_ok", cached.ok, oracle.ok)
  if oracle.ok and uncached.ok and cached.ok {
    if !is_ddl {
      let counters = sqlite_query_rows(db, "SELECT changes(), last_insert_rowid(), total_changes()", [])?
      let changes = int_cell(counters[0][0])
      let last_rowid = int_cell(counters[0][1])
      let total_changes = int_cell(counters[0][2])
      stats = check_int(stats, label + ".uncached_changes", changes, uncached.connection.changes)
      stats = check_int(stats, label + ".uncached_last_rowid", last_rowid, uncached.connection.last_rowid)
      stats = check_int(stats, label + ".uncached_total", total_changes, uncached.connection.total_changes)
      stats = check_int(stats, label + ".cached_changes", changes, cached.connection.changes)
      stats = check_int(stats, label + ".cached_last_rowid", last_rowid, cached.connection.last_rowid)
      stats = check_int(stats, label + ".cached_total", total_changes, cached.connection.total_changes)
    }
    stats = check_int(stats, label + ".cookie_uncached", uncached.connection.schema.cookie, cached.connection.schema.cookie)
    if is_ddl {
      let version = sqlite_value_int(db, "PRAGMA schema_version")?
      stats = check_int(stats, label + ".schema_delta_uncached", version - oracle_before, uncached.connection.schema.cookie - uncached_before)
      stats = check_int(stats, label + ".schema_delta_cached", version - oracle_before, cached.connection.schema.cookie - cached_before)
    }
    return Ok(PreparedState(stats: stats, uncached: uncached.connection, cached: cached.connection, cache: cached.cache))
  }
  if !oracle.ok and !uncached.ok and !cached.ok {
    let eu = uncached.error ?? failure.DbError.Misuse(message: "missing uncached error")
    let ec = cached.error ?? failure.DbError.Misuse(message: "missing cached error")
    stats = check_int(stats, label + ".uncached_code", oracle.code, failure.result_code(eu).extended)
    stats = check_text(stats, label + ".uncached_message", oracle.message, error_text(eu))
    stats = check_int(stats, label + ".cached_code", oracle.code, failure.result_code(ec).extended)
    stats = check_text(stats, label + ".cached_message", oracle.message, error_text(ec))
    return Ok(PreparedState(stats: stats, uncached: state_in.uncached, cached: state_in.cached, cache: cached.cache))
  }
  Ok(PreparedState(stats: stats, uncached: uncached.connection, cached: cached.connection, cache: cached.cache))
}

proc prep_query_inner(state_in: PreparedState, db: SqliteDb, label: Str, sql: Str, params: List[value.Value], limits: transaction.Limits) -> Result[PreparedProcess] {
  var stats = note_case(state_in.stats)
  let oracle = oracle_query_outcome(db, sql, oracle_params(params))
  let uncached = engine_attempt(state_in.uncached, sql, params, limits)?
  let cached = cached_execute_attempt(state_in.cache, state_in.cached, sql, params, limits)?
  stats = check_bool(stats, label + ".uncached_ok", uncached.ok, oracle.ok)
  stats = check_bool(stats, label + ".cached_ok", cached.ok, oracle.ok)
  if oracle.ok and uncached.ok and cached.ok {
    stats = check_text(stats, label + ".uncached_columns", oracle.columns.join(","), uncached.columns.join(","))
    stats = check_text(stats, label + ".cached_columns", oracle.columns.join(","), cached.columns.join(","))
    stats = check_rows(stats, label + ".uncached_rows", oracle.rows, uncached.rows)
    stats = check_rows(stats, label + ".cached_rows", oracle.rows, cached.rows)
    stats = check_rows(stats, label + ".cached_vs_uncached", uncached.rows, cached.rows)
    return Ok(PreparedProcess(stats: stats, uncached: uncached.connection, cached: cached.connection, cache: cached.cache, cached_rows: cached.rows, cached_columns: cached.columns, cached_ok: true, cached_error: null))
  }
  if !oracle.ok and !uncached.ok and !cached.ok {
    let eu = uncached.error ?? failure.DbError.Misuse(message: "missing uncached error")
    let ec = cached.error ?? failure.DbError.Misuse(message: "missing cached error")
    stats = check_int(stats, label + ".uncached_code", oracle.code, failure.result_code(eu).extended)
    stats = check_text(stats, label + ".uncached_message", oracle.message, error_text(eu))
    stats = check_int(stats, label + ".cached_code", oracle.code, failure.result_code(ec).extended)
    stats = check_text(stats, label + ".cached_message", oracle.message, error_text(ec))
    return Ok(PreparedProcess(stats: stats, uncached: state_in.uncached, cached: state_in.cached, cache: cached.cache, cached_rows: [], cached_columns: [], cached_ok: false, cached_error: cached.error))
  }
  Ok(PreparedProcess(stats: stats, uncached: uncached.connection, cached: cached.connection, cache: cached.cache, cached_rows: cached.rows, cached_columns: cached.columns, cached_ok: cached.ok, cached_error: cached.error))
}

proc scenario_prepared(stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let odb = sqlite.memory()?
  let uncached_conn = engine.open_memory(conn.OpenCreate, limits())?
  let cached_conn = engine.open_memory(conn.OpenCreate, limits())?
  var state = PreparedState(stats: stats, uncached: uncached_conn, cached: cached_conn, cache: prepared.empty(8))
  let setup: List[Str] = [
    "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT, token TEXT)",
    "CREATE INDEX users_name ON users(name)",
    "INSERT INTO users VALUES(1, 'alice', 't1'), (2, 'bob', 't2'), (3, 'carol', 't3')"
  ]
  for sql in setup {
    let next = prep_exec_inner(state, odb, "prepared.setup", sql, [], limits())?
    state = next
  }
  stats = state.stats
  state = PreparedState(stats: stats, uncached: state.uncached, cached: state.cached, cache: prepared.empty(8))

  let select_sql = "SELECT id, name FROM users WHERE name = ? ORDER BY id"
  let alice = [value.SqlText(bytes.from_text("alice"))]
  let bob = [value.SqlText(bytes.from_text("bob"))]
  let first = prep_query_inner(state, odb, "prepared.select_alice_1", select_sql, alice, limits())?
  state = PreparedState(stats: first.stats, uncached: first.uncached, cached: first.cached, cache: first.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.select.first_misses", 1, state.cache.misses)
  stats = check_int(stats, "prepared.select.first_compilations", 1, state.cache.compilations)
  stats = check_int(stats, "prepared.select.first_hits", 0, state.cache.hits)
  let second = prep_query_inner(state, odb, "prepared.select_bob", select_sql, bob, limits())?
  state = PreparedState(stats: second.stats, uncached: second.uncached, cached: second.cached, cache: second.cache)
  stats = state.stats
  let third = prep_query_inner(state, odb, "prepared.select_alice_2", select_sql, alice, limits())?
  state = PreparedState(stats: third.stats, uncached: third.uncached, cached: third.cached, cache: third.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.select.hits", 2, state.cache.hits)
  stats = check_int(stats, "prepared.select.misses", 1, state.cache.misses)
  stats = check_int(stats, "prepared.select.compilations", 1, state.cache.compilations)
  stats = check_int(stats, "prepared.select.entries", 1, state.cache.entries.len())

  let insert_sql = "INSERT INTO users(name, token) VALUES (?, ?)"
  let insert_carol = prep_exec_inner(state, odb, "prepared.insert_dave", insert_sql, [value.SqlText(bytes.from_text("dave")), value.SqlText(bytes.from_text("t4"))], limits())?
  state = insert_carol
  stats = state.stats
  let insert_second = prep_exec_inner(state, odb, "prepared.insert_eve", insert_sql, [value.SqlText(bytes.from_text("eve")), value.SqlText(bytes.from_text("t5"))], limits())?
  state = insert_second
  stats = state.stats
  stats = check_int(stats, "prepared.insert.hits", 3, state.cache.hits)
  stats = check_int(stats, "prepared.insert.misses", 2, state.cache.misses)
  let update_sql = "UPDATE users SET token = ? WHERE name = ?"
  let update_step = prep_exec_inner(state, odb, "prepared.update", update_sql, [value.SqlText(bytes.from_text("t44")), value.SqlText(bytes.from_text("dave"))], limits())?
  state = update_step
  stats = state.stats
  let delete_sql = "DELETE FROM users WHERE name = ?"
  let delete_step = prep_exec_inner(state, odb, "prepared.delete", delete_sql, [value.SqlText(bytes.from_text("eve"))], limits())?
  state = delete_step
  stats = state.stats
  let verify = prep_query_inner(state, odb, "prepared.verify_rows", "SELECT id, name, token FROM users ORDER BY id", [], limits())?
  state = PreparedState(stats: verify.stats, uncached: verify.uncached, cached: verify.cached, cache: verify.cache)
  stats = state.stats

  let error_sql = "SELECT missing_column FROM users"
  let error_hits_before = state.cache.hits
  let error_compilations_before = state.cache.compilations
  let error_first = prep_query_inner(state, odb, "prepared.error_1", error_sql, [], limits())?
  state = PreparedState(stats: error_first.stats, uncached: error_first.uncached, cached: error_first.cached, cache: error_first.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.error.first_compilations", error_compilations_before + 1, state.cache.compilations)
  let error_second = prep_query_inner(state, odb, "prepared.error_2", error_sql, [], limits())?
  state = PreparedState(stats: error_second.stats, uncached: error_second.uncached, cached: error_second.cached, cache: error_second.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.error.second_hits", error_hits_before + 1, state.cache.hits)
  stats = check_int(stats, "prepared.error.second_compilations_unchanged", error_compilations_before + 1, state.cache.compilations)
  let before_syntax_compilations = state.cache.compilations
  let before_syntax_entries = state.cache.entries.len()
  let syntax_error = prep_query_inner(state, odb, "prepared.syntax_error", "SELECT FROM", [], limits())?
  state = PreparedState(stats: syntax_error.stats, uncached: syntax_error.uncached, cached: syntax_error.cached, cache: syntax_error.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.syntax.cache_compilations_unchanged", before_syntax_compilations, state.cache.compilations)
  stats = check_int(stats, "prepared.syntax.cache_entries_unchanged", before_syntax_entries, state.cache.entries.len())

  let duplicate = prep_exec_inner(state, odb, "prepared.duplicate_key", "INSERT INTO users VALUES (1, 'dup', 'x')", [], limits())?
  state = duplicate
  stats = state.stats

  let alter = prep_exec_inner(state, odb, "prepared.alter", "ALTER TABLE users ADD COLUMN active INTEGER DEFAULT 0", [], limits())?
  state = alter
  stats = state.stats
  let before_invalidation_compilations = state.cache.compilations
  let before_invalidation_misses = state.cache.misses
  let active = prep_query_inner(state, odb, "prepared.after_schema_change", "SELECT id, name, active FROM users WHERE name = ? ORDER BY id", alice, limits())?
  state = PreparedState(stats: active.stats, uncached: active.uncached, cached: active.cached, cache: active.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.schema_change.invalidations", 1, state.cache.invalidations)
  stats = check_int(stats, "prepared.schema_change.compilations", before_invalidation_compilations + 1, state.cache.compilations)
  stats = check_int(stats, "prepared.schema_change.misses", before_invalidation_misses + 1, state.cache.misses)
  stats = check_int(stats, "prepared.schema_change.entries_after_invalidation", 1, state.cache.entries.len())
  if active.cached_ok and active.cached_rows.len() == 1 and active.cached_rows[0].len() == 3 {
    stats = check_int(stats, "prepared.schema_change.active_value", 0, match active.cached_rows[0][2] { value.SqlInt(n) => n, else => -1 })
  }
  let recompile_old = prep_query_inner(state, odb, "prepared.after_schema_change_old_sql", select_sql, alice, limits())?
  state = PreparedState(stats: recompile_old.stats, uncached: recompile_old.uncached, cached: recompile_old.cached, cache: recompile_old.cache)
  stats = state.stats
  stats = check_int(stats, "prepared.schema_change.old_sql_recompiled", before_invalidation_compilations + 2, state.cache.compilations)
  stats = check_int(stats, "prepared.schema_change.entries_two", 2, state.cache.entries.len())

  state = PreparedState(stats: stats, uncached: state.uncached, cached: state.cached, cache: prepared.empty(2))
  let cap_calls: List[Str] = ["SELECT 1", "SELECT 42", "SELECT 1", "SELECT 99", "SELECT 1"]
  var cap_i = 0
  for sql in cap_calls {
    let step = prep_query_inner(state, odb, f"prepared.capacity.{cap_i}", sql, [], limits())?
    state = PreparedState(stats: step.stats, uncached: step.uncached, cached: step.cached, cache: step.cache)
    stats = state.stats
    cap_i += 1
  }
  stats = check_int(stats, "prepared.capacity.evictions", 2, state.cache.evictions)
  stats = check_int(stats, "prepared.capacity.compilations", 4, state.cache.compilations)
  stats = check_int(stats, "prepared.capacity.hits", 1, state.cache.hits)
  stats = check_int(stats, "prepared.capacity.misses", 4, state.cache.misses)
  stats = check_bool(stats, "prepared.capacity.bounded", state.cache.entries.len() <= 2, true)
  if state.cache.entries.len() != 2 {
    stats = note_bool(stats, "prepared.capacity.entry_count", state.cache.entries.len() == 2, "2", f"{state.cache.entries.len()}")
  }
  let _ = odb.close()?
  Ok(stats)
}

proc sqlite_journal_mode(db: SqliteDb) -> Result[Str] {
  let rows = sqlite_query_rows(db, "PRAGMA journal_mode", [])?
  if rows.len() != 1 or rows[0].len() != 1 {
    return Err(failure.DbError.Misuse(message: "oracle journal_mode returned wrong shape"))
  }
  Ok(value_text(rows[0][0]))
}

proc scenario_disable_wal(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let engine_delete = dir / "wal_policy_engine_delete.db"
  let oracle_delete = dir / "wal_policy_oracle_delete.db"
  let engine_delete_foreign = dir / "wal_policy_engine_delete_foreign.db"
  clean_db(engine_delete)
  clean_db(oracle_delete)
  clean_db(engine_delete_foreign)

  var edb = file.open(engine_delete, conn.OpenCreate, limits())?
  var edb_step = file_run(edb, "CREATE TABLE t(a INTEGER PRIMARY KEY, v TEXT)", [], limits())?
  edb = edb_step.database
  edb_step = file_run(edb, "INSERT INTO t VALUES(1, 'one')", [], limits())?
  edb = edb_step.database
  let _ = file.close(edb)?
  stats = check_int(stats, "wal.delete.initial_journal", 0, if edb_step.database.connection.journal == transaction.DeleteJournal { 0 } else { 1 })
  stats = check_headers(stats, "wal.delete.engine_created", engine_delete, 1, 1)?
  stats = check_bool(stats, "wal.delete.engine_created_no_wal", sidecar(engine_delete, "-wal").exists() ?? true, false)
  stats = check_bool(stats, "wal.delete.engine_created_no_journal", sidecar(engine_delete, "-journal").exists() ?? true, false)

  let odb = sqlite.open(oracle_delete, mode: .Create, busy_timeout: 5000ms)?
  let _ = sqlite_exec(odb, "CREATE TABLE t(a INTEGER PRIMARY KEY, v TEXT)", [])?
  let _ = sqlite_exec(odb, "INSERT INTO t VALUES(1, 'one')", [])?
  let oracle_mode_created = sqlite_journal_mode(odb)?
  let _ = odb.close()?
  stats = check_text(stats, "wal.delete.oracle_created_mode", "delete", oracle_mode_created)
  stats = check_headers(stats, "wal.delete.oracle_created", oracle_delete, 1, 1)?
  stats = check_bool(stats, "wal.delete.oracle_created_no_wal", sidecar(oracle_delete, "-wal").exists() ?? true, false)

  let foreign_bytes = oracle_delete.read_bytes()?
  engine_delete_foreign.write(foreign_bytes)?

  var reopen = file.open(engine_delete, conn.OpenReadWrite, limits())?
  stats = check_bool(stats, "wal.delete.open_rw_journal", reopen.connection.journal == transaction.DeleteJournal, true)
  stats = check_headers(stats, "wal.delete.after_open_rw", engine_delete, 1, 1)?
  stats = check_bool(stats, "wal.delete.after_open_no_wal", sidecar(engine_delete, "-wal").exists() ?? true, false)
  let mode_step = file_run(reopen, "PRAGMA journal_mode", [], limits())?
  reopen = mode_step.database
  stats = check_rows(stats, "wal.delete.mode_rw", [[value.SqlText(bytes.from_text("delete"))]], mode_step.rows)
  stats = check_text(stats, "wal.delete.mode_rw_column", "journal_mode", if mode_step.columns.len() == 1 { mode_step.columns[0] } else { "<columns>" })
  let write_step = file_run(reopen, "INSERT INTO t VALUES(2, 'two')", [], limits())?
  reopen = write_step.database
  stats = check_bool(stats, "wal.delete.after_write_no_wal", sidecar(engine_delete, "-wal").exists() ?? true, false)
  stats = check_bool(stats, "wal.delete.after_write_no_journal", sidecar(engine_delete, "-journal").exists() ?? true, false)
  let _ = file.close(reopen)?
  stats = check_headers(stats, "wal.delete.after_write_close", engine_delete, 1, 1)?

  let sq_engine_delete = sqlite.open(engine_delete, mode: .ReadOnly, busy_timeout: 5000ms)?
  let engine_delete_mode = sqlite_journal_mode(sq_engine_delete)?
  stats = check_text(stats, "wal.delete.sqlite_reopen_mode", "delete", engine_delete_mode)
  let engine_delete_rows = sqlite_query_rows(sq_engine_delete, "SELECT a, v FROM t ORDER BY a", [])?
  stats = check_rows(stats, "wal.delete.rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))], [value.SqlInt(2), value.SqlText(bytes.from_text("two"))]], engine_delete_rows)
  let engine_delete_integrity = sqlite_query_rows(sq_engine_delete, "PRAGMA integrity_check", [])?
  stats = check_rows(stats, "wal.delete.integrity", [[value.SqlText(bytes.from_text("ok"))]], engine_delete_integrity)
  let _ = sq_engine_delete.close()?

  var foreign = file.open(engine_delete_foreign, conn.OpenReadWrite, limits())?
  stats = check_bool(stats, "wal.delete.foreign_journal", foreign.connection.journal == transaction.DeleteJournal, true)
  stats = check_headers(stats, "wal.delete.foreign_after_open", engine_delete_foreign, 1, 1)?
  stats = check_bool(stats, "wal.delete.foreign_no_wal", sidecar(engine_delete_foreign, "-wal").exists() ?? true, false)
  let foreign_mode = file_run(foreign, "PRAGMA journal_mode", [], limits())?
  foreign = foreign_mode.database
  stats = check_rows(stats, "wal.delete.foreign_mode", [[value.SqlText(bytes.from_text("delete"))]], foreign_mode.rows)
  let foreign_write = file_run(foreign, "INSERT INTO t VALUES(2, 'two')", [], limits())?
  foreign = foreign_write.database
  stats = check_bool(stats, "wal.delete.foreign_write_no_wal", sidecar(engine_delete_foreign, "-wal").exists() ?? true, false)
  let _ = file.close(foreign)?
  stats = check_headers(stats, "wal.delete.foreign_after_write", engine_delete_foreign, 1, 1)?

  let wal_sqlite = dir / "wal_policy_sqlite_wal.db"
  let wal_engine = dir / "wal_policy_engine_wal.db"
  clean_db(wal_sqlite)
  clean_db(wal_engine)
  let wdb = sqlite.open(wal_sqlite, mode: .Create, busy_timeout: 5000ms)?
  let _ = sqlite_exec(wdb, "CREATE TABLE t(a INTEGER PRIMARY KEY, v TEXT)", [])?
  let _ = sqlite_exec(wdb, "INSERT INTO t VALUES(1, 'one')", [])?
  let _ = sqlite_query_rows(wdb, "PRAGMA journal_mode = WAL", [])?
  let wal_mode_oracle = sqlite_journal_mode(wdb)?
  stats = check_text(stats, "wal.wal.oracle_set_mode", "wal", wal_mode_oracle)
  let _ = wdb.close()?
  stats = check_headers(stats, "wal.wal.sqlite_created", wal_sqlite, 2, 2)?
  stats = check_bool(stats, "wal.wal.sqlite_created_no_wal", sidecar(wal_sqlite, "-wal").exists() ?? true, false)
  let wal_bytes = wal_sqlite.read_bytes()?
  wal_engine.write(wal_bytes)?

  var wedb = file.open(wal_engine, conn.OpenReadWrite, limits())?
  stats = check_bool(stats, "wal.wal.open_rw_journal", wedb.connection.journal == transaction.WalJournal, true)
  stats = check_headers(stats, "wal.wal.after_open_rw", wal_engine, 2, 2)?
  let wedb_mode = file_run(wedb, "PRAGMA journal_mode", [], limits())?
  wedb = wedb_mode.database
  stats = check_rows(stats, "wal.wal.mode", [[value.SqlText(bytes.from_text("wal"))]], wedb_mode.rows)
  let wedb_read = file_run(wedb, "SELECT a, v FROM t ORDER BY a", [], limits())?
  wedb = wedb_read.database
  stats = check_rows(stats, "wal.wal.read", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], wedb_read.rows)
  let wedb_write = file_run(wedb, "INSERT INTO t VALUES(2, 'two')", [], limits())?
  wedb = wedb_write.database
  let _ = file.close(wedb)?
  stats = check_headers(stats, "wal.wal.after_write_close", wal_engine, 2, 2)?
  stats = check_bool(stats, "wal.wal.no_journal_sidecar", sidecar(wal_engine, "-journal").exists() ?? true, false)
  let sq_wal_engine = sqlite.open(wal_engine, mode: .ReadOnly, busy_timeout: 5000ms)?
  let wedb_sqlite_mode = sqlite_journal_mode(sq_wal_engine)?
  stats = check_text(stats, "wal.wal.sqlite_reopen_mode", "wal", wedb_sqlite_mode)
  let wedb_rows = sqlite_query_rows(sq_wal_engine, "SELECT a, v FROM t ORDER BY a", [])?
  stats = check_rows(stats, "wal.wal.rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))], [value.SqlInt(2), value.SqlText(bytes.from_text("two"))]], wedb_rows)
  let wedb_integrity = sqlite_query_rows(sq_wal_engine, "PRAGMA integrity_check", [])?
  stats = check_rows(stats, "wal.wal.integrity", [[value.SqlText(bytes.from_text("ok"))]], wedb_integrity)
  let _ = sq_wal_engine.close()?

  let wal_ro = file.open(wal_sqlite, conn.OpenReadOnly, limits())?
  stats = check_bool(stats, "wal.wal.ro_journal", wal_ro.connection.journal == transaction.WalJournal, true)
  stats = check_headers(stats, "wal.wal.ro_header", wal_sqlite, 2, 2)?
  let wal_ro_mode = file_run(wal_ro, "PRAGMA journal_mode", [], limits())?
  stats = check_rows(stats, "wal.wal.ro_mode", [[value.SqlText(bytes.from_text("wal"))]], wal_ro_mode.rows)
  let wal_ro_read = file_run(wal_ro_mode.database, "SELECT a, v FROM t ORDER BY a", [], limits())?
  stats = check_rows(stats, "wal.wal.ro_read", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], wal_ro_read.rows)
  let wal_ro_write = file_run(wal_ro_read.database, "INSERT INTO t VALUES(3, 'three')", [], limits())
  let ro_write_refused = match wal_ro_write {
    Ok(_) => false,
    Err(error) => {
      let primary = failure.result_code(error).primary
      let message = error_text(error)
      let ok = primary == 8 and message == "attempt to write a readonly database"
      ok
    },
  }
  stats = check_bool(stats, "wal.wal.ro_write_refused", ro_write_refused, true)
  if ro_write_refused { stats.refusals += 1 }
  let _ = file.close(wal_ro_mode.database)?
  stats = check_headers(stats, "wal.wal.ro_after_close", wal_sqlite, 2, 2)?

  let engine_make_wal = dir / "wal_policy_engine_created_wal.db"
  clean_db(engine_make_wal)
  var made = file.open(engine_make_wal, conn.OpenCreate, limits())?
  let made_table = file_run(made, "CREATE TABLE t(a)", [], limits())?
  made = made_table.database
  let made_insert = file_run(made, "INSERT INTO t VALUES(1)", [], limits())?
  made = made_insert.database
  let made_mode = file_run(made, "PRAGMA journal_mode = WAL", [], limits())?
  made = made_mode.database
  stats = check_rows(stats, "wal.created.enter_mode", [[value.SqlText(bytes.from_text("wal"))]], made_mode.rows)
  let _ = file.close(made)?
  stats = check_headers(stats, "wal.created.after_close", engine_make_wal, 2, 2)?
  var made_reopen = file.open(engine_make_wal, conn.OpenReadWrite, limits())?
  stats = check_bool(stats, "wal.created.reopen_journal", made_reopen.connection.journal == transaction.WalJournal, true)
  let made_reopen_mode = file_run(made_reopen, "PRAGMA journal_mode", [], limits())?
  made_reopen = made_reopen_mode.database
  stats = check_rows(stats, "wal.created.reopen_mode", [[value.SqlText(bytes.from_text("wal"))]], made_reopen_mode.rows)
  let made_write = file_run(made_reopen, "INSERT INTO t VALUES(2)", [], limits())?
  made_reopen = made_write.database
  let _ = file.close(made_reopen)?
  stats = check_headers(stats, "wal.created.after_reopen_write", engine_make_wal, 2, 2)?
  let sq_made = sqlite.open(engine_make_wal, mode: .ReadOnly, busy_timeout: 5000ms)?
  let made_sqlite_mode = sqlite_journal_mode(sq_made)?
  stats = check_text(stats, "wal.created.sqlite_mode", "wal", made_sqlite_mode)
  let made_rows = sqlite_query_rows(sq_made, "SELECT a FROM t ORDER BY a", [])?
  stats = check_rows(stats, "wal.created.sqlite_rows", [[value.SqlInt(1)], [value.SqlInt(2)]], made_rows)
  let made_integrity = sqlite_query_rows(sq_made, "PRAGMA integrity_check", [])?
  stats = check_rows(stats, "wal.created.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], made_integrity)
  let _ = sq_made.close()?
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_text(zero_stats(), "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  var next = stats
  next.negative_checks += 1
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  next
}

proc main() {
  let probe = sqlite.memory()?
  let version_rows = sqlite_query_rows(probe, "SELECT sqlite_version()", [])?
  var version_text = ""
  if version_rows.len() > 0 and version_rows[0].len() > 0 { version_text = value_text(version_rows[0][0]) }
  assert version_text == "3.54.1", f"SQLite 3.54.1 is the oracle, got {version_text}"
  let _ = probe.close()?

  let dir = p".work/tmp/scope_blockers_reference"
  dir.mkdir() ?? { |_| () }
  var stats = zero_stats()
  stats = scenario_extensions(dir, stats)?
  stats = scenario_analyze(dir, stats)?
  stats = scenario_prepared(stats)?
  stats = scenario_disable_wal(dir, stats)?
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  assert stats.refusals >= 6, f"reference expected refusals, got {stats.refusals}"
  print f"scope blockers reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches} refusals={stats.refusals} negative_controls={negative.negative_checks}"
  print "scope blockers reference ok"
  exit 0
}
