##! Reference comparison of online backup and VACUUM INTO against SQLite 3.54.1: committed snapshots of engine and SQLite databases, integrity_check and typed contents, schema table order and header settings, empty and read-only sources, existing, zero-length, unwritable and missing targets, busy and active writers, concurrent writer processes, fault-model interruptions that must leave no complete-looking target, fault-model short writes and crash recovery, transaction and non-text refusals, snapshot APIs for engine connections, and a negative control.

use bytes
use sqlite
use src.api.backup as backup
use src.api.engine as engine
use src.api.file as file
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.io.model as model
use src.sql.parser

const SEED = 20261226

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int, negative_checks: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type OracleParam = Union[Int, Float, Str, Bytes, Bool]?
type Trial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type ChildTrial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type SimCheck = {store: model.Store, exists: Bool}
type HolderOutcome = {stats: Stats, db: file.Database}
type EngineStepResult = {connection: conn.Connection, result: Result[conn.Execution, failure.DbError]}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, negative_checks: 0)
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

proc note_case(stats_in: Stats) -> Stats {
  var stats = stats_in
  stats.cases += 1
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

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure value_key(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(number) => "i" + f"{number}",
    value.SqlReal(number) => "r" + real_bits(number).hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex()
  }
}

pure value_text(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(number) => f"{number}",
    value.SqlReal(number) => f"{number}",
    value.SqlText(data) => data.decode_lossy(),
    value.SqlBlob(data) => data.hex()
  }
}

pure cell_to_value(cell: SqlCell) -> value.Value {
  let any: Any = cell
  if any == null { return value.SqlNull }
  if any is Int { return value.SqlInt(any) }
  if any is Float { return value.SqlReal(any) }
  if any is Str { return value.SqlText(bytes.from_text(any)) }
  if any is Bytes { return value.SqlBlob(any) }
  value.SqlNull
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
    failure.DbError.ResourceLimit {message, ..} => message
  }
}

proc expect_db_error(stats_in: Stats, label: Str, error: failure.DbError, code: Int, message: Str) -> Stats {
  var stats = check_int(stats_in, label + ".code", code, failure.result_code(error).extended)
  stats = check_text(stats, label + ".message", message, error_text(error))
  stats
}

pure sqlite_error_code(message: Str) -> Int {
  let marker = "Error code "
  let at = message.find(marker)
  if at == null { return 0 }
  let rest = message.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return 0 }
  rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
}

proc sqlite_query_rows(sqlite_db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[List[List[value.Value]]] {
  let answer = sqlite_db.query(sql, params)?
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

proc compare_rows(stats_in: Stats, label: Str, expected: List[List[value.Value]], actual: List[List[value.Value]]) -> Stats {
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

proc sqlite_rows_key(db: SqliteDb, sql: Str) -> Result[Str] {
  let rows = sqlite_query_rows(db, sql, [])?
  var lines: List[Str] = []
  for row in rows {
    var parts: List[Str] = []
    for cell in row {
      parts += [value_key(cell)]
    }
    lines += [parts.join("|")]
  }
  Ok(lines.join("\n"))
}

proc sqlite_integer(db: SqliteDb, sql: Str) -> Result[Int] {
  let rows = sqlite_query_rows(db, sql, [])?
  if rows.len() != 1 or rows[0].len() != 1 {
    return Err(failure.DbError.Misuse(message: "scalar query did not return one value: " + sql))
  }
  match rows[0][0] {
    value.SqlInt(number) => Ok(number),
    value.SqlNull => Ok(-999999),
    value.SqlText(data) => Ok(data.decode_lossy().parse_int() ?? -999998),
    else => Ok(-999997)
  }
}

proc sqlite_integrity(stats_in: Stats, label: Str, sqlite_db: SqliteDb) -> Result[Stats] {
  let rows = sqlite_query_rows(sqlite_db, "PRAGMA integrity_check", [])?
  var stats = check_int(stats_in, label + ".rows", 1, rows.len())
  var actual = ""
  if rows.len() > 0 and rows[0].len() > 0 {
    actual = value_text(rows[0][0])
  }
  stats = check_text(stats, label + ".ok", "ok", actual)
  Ok(stats)
}

proc expect_sqlite_error(stats_in: Stats, label: Str, sqlite_db: SqliteDb, sql: Str, code: Int, needle: Str) -> Result[Stats] {
  let attempted = try { sqlite_db.execute(sql)? }
  match attempted {
    Ok(_) => {
      let stats = note_bool(stats_in, label + ".refused", false, "error", "ok")
      Ok(stats)
    },
    Err(error) => {
      let message = error.message
      var stats = check_int(stats_in, label + ".code", code, sqlite_error_code(message))
      let found = message.find(needle) != null
      stats = note_bool(stats, label + ".message_has", found, needle, message)
      Ok(stats)
    }
  }
}

proc parse_one(sql: Str) -> Result[ast.Parsed] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null { fail "empty test statement" }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc run_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let parsed = parse_one(sql)?
  let call = file.step(db, parsed, params)
  Ok(Trial(db: call.database, result: call.result))
}

proc child_step(db: file.Database, sql: Str, params: List[value.Value]) -> Result[ChildTrial] {
  let parsed = parse_one(sql)?
  var current = db
  var attempt = 0
  while attempt < 5000 {
    let call = file.step(current, parsed, params)
    current = call.database
    match call.result {
      Ok(value) => return Ok(ChildTrial(db: current, result: Ok(value))),
      Err(error) => match error {
        failure.DbError.Busy {..} => {
          time.sleep(5ms)?
          attempt += 1
        },
        else => return Ok(ChildTrial(db: current, result: Err(error)))
      }
    }
  }
  Ok(ChildTrial(db: current, result: Err(failure.DbError.Busy(message: "busy retries exhausted"))))
}

proc run_engine(connection: conn.Connection, sql: Str, params: List[value.Value]) -> Result[EngineStepResult] {
  let parsed = parse_one(sql)?
  let called = engine.execute(connection, parsed, params)
  Ok(EngineStepResult(connection: connection, result: called))
}

proc must_engine(connection: conn.Connection, sql: Str, params: List[value.Value]) -> Result[conn.Connection] {
  let stepped = run_engine(connection, sql, params)?
  match stepped.result {
    Ok(execution) => Ok(execution.connection),
    Err(error) => Err(error)
  }
}

proc wait_for_path(target: Path, timeout_ms: Int) -> Result[Unit] {
  let started = time.monotonic()?
  var waited = 0
  while waited < timeout_ms {
    if target.exists() ?? false { return Ok(()) }
    time.sleep(10ms)?
    let now = time.monotonic()?
    waited = (now - started) / 1000000
  }
  fail f"timed out waiting for {target.display()}"
}

proc write_file_bytes(path: Path, data: Bytes) -> Result[Unit] {
  match path.write(data) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write file", message: error.message))
  }
}

proc make_engine_source(dir: Path, path: Path) -> Result[Unit] {
  if (path.exists() ?? false) { let _ = path.unlink() }
  var db = file.open(path, conn.OpenCreate, limits())?
  var stepped = run_sql(db, "PRAGMA busy_timeout = 10000", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, r REAL, b BLOB)", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "CREATE INDEX idx_t_v ON t(v)", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "CREATE TABLE u(k TEXT PRIMARY KEY, n INTEGER) WITHOUT ROWID", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "CREATE VIEW vw AS SELECT id, v FROM t", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "CREATE TABLE seq(id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT)", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "PRAGMA user_version = 7", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "PRAGMA application_id = 9", [])?
  db = stepped.db
  let _ = stepped.result?
  var i = 0
  while i < 40 {
    let text = if i % 5 == 0 { "héllo ☃" } else { f"value-{i}-abcdefghijklmnopqrstuvwxyz" }
    let blob = bytes.from_ints([i % 256, 1, 2, 3, 4, 5, 6, 7, 8, 9])?
    stepped = run_sql(db, "INSERT INTO t VALUES(?, ?, ?, ?)", [value.SqlInt(i), value.SqlText(bytes.from_text(text)), value.SqlReal(i.float() + 0.25), value.SqlBlob(blob)])?
    db = stepped.db
    let _ = stepped.result?
    i += 1
  }
  stepped = run_sql(db, "INSERT INTO t VALUES(?, ?, ?, ?)", [value.SqlInt(100), value.SqlNull, value.SqlReal(-0.5), value.SqlBlob(bytes.from_ints([255, 0, 128])?)])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "INSERT INTO u VALUES('alpha', 1)", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "INSERT INTO u VALUES('beta', 2)", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "INSERT INTO seq(label) VALUES('first')", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "DELETE FROM t WHERE id % 4 = 0", [])?
  db = stepped.db
  let _ = stepped.result?
  stepped = run_sql(db, "DELETE FROM t WHERE id % 7 = 0", [])?
  db = stepped.db
  let _ = stepped.result?
  let closed = file.close(db)?
  Ok(closed)
}

proc check_backup_basic(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let src = dir / "basic_src.db"
  make_engine_source(dir, src)?
  let source_bytes = src.read_bytes()?
  let target = dir / "basic_backup.db"
  match backup.backup_file(src, target, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.basic.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "backup.basic.ok", false, "ok", error_text(error)) }
  }
  let target_bytes = target.read_bytes()?
  stats = check_bool(stats, "backup.basic.bytes_equal_source", target_bytes == source_bytes, true)

  {
    let live = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let copy = sqlite.open(target, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "backup.basic.integrity", copy)?
    let queries = [
      "SELECT id, v, r, b FROM t ORDER BY id",
      "SELECT k, n FROM u ORDER BY k",
      "SELECT id, label FROM seq ORDER BY id",
      "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid",
      "SELECT id, v FROM vw ORDER BY id"
    ]
    for query in queries {
      let original = sqlite_rows_to_key(live, query)?
      let copied = sqlite_rows_to_key(copy, query)?
      stats = check_text(stats, "backup.basic.rows." + query, original, copied)
    }
    let size_a = sqlite_integer(live, "PRAGMA page_size")?
    let size_b = sqlite_integer(copy, "PRAGMA page_size")?
    stats = check_int(stats, "backup.basic.page_size", size_a, size_b)
    live.close()?
    copy.close()?
  }

  let existing = dir / "basic_existing.db"
  {
    if (existing.exists() ?? false) { let _ = existing.unlink() }
    let old = sqlite.open(existing, mode: .Create, busy_timeout: 0ms)?
    let _ = old.execute("CREATE TABLE old_table(x TEXT)")?
    let _ = old.execute("INSERT INTO old_table VALUES('stale')")?
    old.close()?
  }
  match backup.backup_file(src, existing, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.existing.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "backup.existing.ok", false, "ok", error_text(error)) }
  }
  let replaced_bytes = existing.read_bytes()?
  stats = check_bool(stats, "backup.existing.replaced", replaced_bytes == source_bytes, true)
  {
    let copy = sqlite.open(existing, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "backup.existing.integrity", copy)?
    let has_old = sqlite_query_rows(copy, "SELECT count(*) FROM sqlite_schema WHERE name = 'old_table'", [])?
    stats = compare_rows(stats, "backup.existing.old_gone", [[value.SqlInt(0)]], has_old)
    copy.close()?
  }

  let ro_src = dir / "basic_ro.db"
  let _ = run sh -c f"cp {src.display()} {ro_src.display()}"
  let ro_target = dir / "basic_ro_backup.db"
  let _ = run sh -c f"chmod 444 {ro_src.display()}"
  match backup.backup_file(ro_src, ro_target, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.readonly_source.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "backup.readonly_source.ok", false, "ok", error_text(error)) }
  }
  stats = check_bool(stats, "backup.readonly_source.bytes", (ro_target.exists() ?? false) and ro_target.read_bytes()? == source_bytes, true)
  let ro_vac = dir / "basic_ro_vacuum.db"
  match backup.vacuum_into_file(ro_src, ro_vac, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.readonly_source.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "vacuum.readonly_source.ok", false, "ok", error_text(error)) }
  }
  {
    let copy = sqlite.open(ro_vac, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "vacuum.readonly_source.integrity", copy)?
    copy.close()?
  }
  let _ = run sh -c f"chmod 644 {ro_src.display()}"

  let missing = dir / "definitely_missing_input.db"
  if (missing.exists() ?? false) { let _ = missing.unlink() }
  let missing_target = dir / "missing_target.db"
  if (missing_target.exists() ?? false) { let _ = missing_target.unlink() }
  match backup.backup_file(missing, missing_target, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.missing_source.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "backup.missing_source", error, 14, "unable to open database file") }
  }
  stats = check_bool(stats, "backup.missing_source.no_target", !(missing_target.exists() ?? false), true)
  match try { sqlite.open(missing, mode: .ReadOnly, busy_timeout: 0ms)? } {
    Ok(db) => {
      stats = note_bool(stats, "backup.missing_source.sqlite_open", false, "error", "ok")
      let _ = db.close()
    },
    Err(error) => {
      stats = check_int(stats, "backup.missing_source.sqlite_code", 14, sqlite_error_code(error.message))
      stats = note_bool(stats, "backup.missing_source.sqlite_message", error.message.find("unable to open database file") != null, "unable to open database file", error.message)
    }
  }

  let same = dir / "same_target.db"
  if (same.exists() ?? false) { let _ = same.unlink() }
  let _ = run sh -c f"cp {src.display()} {same.display()}"
  match backup.backup_file(same, same, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.same_path.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "backup.same_path", error, 1, "source and destination must be distinct") }
  }

  let bad = dir / "basic_bad.db"
  bad.write(b"not a database file at all, longer than one hundred bytes.......................................................................")?
  let bad_target = dir / "bad_target.db"
  if (bad_target.exists() ?? false) { let _ = bad_target.unlink() }
  match backup.backup_file(bad, bad_target, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.not_database.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "backup.not_database", error, 26, "file is not a database") }
  }
  stats = check_bool(stats, "backup.not_database.no_target", !(bad_target.exists() ?? false), true)
  {
    let db = sqlite.open(bad, mode: .ReadOnly, busy_timeout: 0ms)?
    match try { db.query("SELECT count(*) FROM sqlite_schema", [])? } {
      Ok(_) => { stats = note_bool(stats, "backup.not_database.sqlite_query", false, "error", "ok") },
      Err(error) => {
        stats = check_int(stats, "backup.not_database.sqlite_code", 26, sqlite_error_code(error.message))
        stats = note_bool(stats, "backup.not_database.sqlite_message", error.message.find("file is not a database") != null, "file is not a database", error.message)
      }
    }
    let _ = db.close()
  }

  let wal = dir / "basic_wal.db"
  if (wal.exists() ?? false) { let _ = wal.unlink() }
  {
    let w = sqlite.open(wal, mode: .Create, busy_timeout: 0ms)?
    let _ = w.query("PRAGMA journal_mode = WAL", [])?
    let _ = w.execute("CREATE TABLE t(x)")?
    let _ = w.execute("INSERT INTO t VALUES(1)")?
    w.close()?
  }
  let wal_target = dir / "wal_target.db"
  if (wal_target.exists() ?? false) { let _ = wal_target.unlink() }
  match backup.backup_file(wal, wal_target, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.wal_source.refused", false, "error", "ok") },
    Err(error) => {
      let code = failure.result_code(error).extended
      stats = check_int(stats, "backup.wal_source.code", 1, code)
      match error {
        failure.DbError.Unsupported {feature, message} => {
          stats = check_text(stats, "backup.wal_source.feature", "WAL mode", feature)
          stats = check_text(stats, "backup.wal_source.message", "WAL-mode databases are not supported", message)
        },
        else => { stats = note_bool(stats, "backup.wal_source.unsupported", false, "Unsupported", error_text(error)) }
      }
    }
  }
  stats = check_bool(stats, "backup.wal_source.no_target", !(wal_target.exists() ?? false), true)
  Ok(stats)
}

proc sqlite_rows_to_key(db: SqliteDb, sql: Str) -> Result[Str] {
  sqlite_rows_key(db, sql)
}

proc check_vacuum_matches_sqlite(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let src = dir / "vac_src.db"
  if (src.exists() ?? false) { let _ = src.unlink() }
  {
    let db = sqlite.open(src, mode: .Create, busy_timeout: 0ms)?
    let _ = db.execute("PRAGMA page_size = 1024")?
    let _ = db.execute("PRAGMA user_version = 99")?
    let _ = db.execute("PRAGMA application_id = 1234")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT, b BLOB, r REAL)")?
    let _ = db.execute("CREATE UNIQUE INDEX u_v ON t(v) WHERE v IS NOT NULL")?
    let _ = db.execute("CREATE INDEX idx_expr ON t(lower(v))")?
    let _ = db.execute("CREATE INDEX idx_b ON t(b)")?
    let _ = db.execute("CREATE TABLE u(k TEXT, n INTEGER, PRIMARY KEY(k)) WITHOUT ROWID")?
    let _ = db.execute("CREATE TABLE m(a, b, UNIQUE(a,b))")?
    let _ = db.execute("CREATE VIEW v AS SELECT id, v FROM t")?
    let _ = db.execute("CREATE TRIGGER tr AFTER INSERT ON m BEGIN UPDATE m SET b = b WHERE rowid = NEW.rowid; END")?
    var i = 0
    while i < 180 {
      var pattern: List[Int] = []
      var j = 0
      while j < 40 {
        pattern += [(i * 13 + j * 29 + SEED % 251) % 256]
        j += 1
      }
      let blob = bytes.from_ints(pattern)?
      let real_value: Float = i.float() * 0.5
      if i % 7 == 0 {
        let params: List[OracleParam] = [blob, real_value]
        let _ = db.execute("INSERT INTO t(v, b, r) VALUES(NULL, ?, ?)", params)?
      } else {
        let params: List[OracleParam] = [f"value-{i}-abcdefghij", blob, real_value]
        let _ = db.execute("INSERT INTO t(v, b, r) VALUES(?, ?, ?)", params)?
      }
      i += 1
    }
    let _ = db.execute("INSERT INTO u VALUES('alpha', 1), ('beta', 2), ('gamma', 3)")?
    let _ = db.execute("INSERT INTO m VALUES(1,2),(2,3),(1,3)")?
    let _ = db.execute("DELETE FROM t WHERE id % 4 = 0")?
    let _ = db.execute("DELETE FROM t WHERE id % 9 = 0")?
    db.close()?
  }
  let sq_out = dir / "vac_sqlite.db"
  if (sq_out.exists() ?? false) { let _ = sq_out.unlink() }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let _ = db.execute(f"VACUUM INTO '{sq_out.display()}'")?
    db.close()?
  }
  let our_out = dir / "vac_ours.db"
  if (our_out.exists() ?? false) { let _ = our_out.unlink() }
  match backup.vacuum_into_file(src, our_out, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "vacuum.ok", false, "ok", error_text(error)) }
  }
  let source_bytes = src.read_bytes()?
  let bak_out = dir / "vac_backup.db"
  if (bak_out.exists() ?? false) { let _ = bak_out.unlink() }
  match backup.backup_file(src, bak_out, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.backup_fixture.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "vacuum.backup_fixture.ok", false, "ok", error_text(error)) }
  }
  stats = check_bool(stats, "vacuum.backup_fixture.bytes", bak_out.read_bytes()? == source_bytes, true)
  {
    let live = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let oracle = sqlite.open(sq_out, mode: .ReadOnly, busy_timeout: 0ms)?
    let ours = sqlite.open(our_out, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "vacuum.source.integrity", live)?
    stats = sqlite_integrity(stats, "vacuum.sqlite.integrity", oracle)?
    stats = sqlite_integrity(stats, "vacuum.ours.integrity", ours)?
    let queries = [
      "SELECT id, v, typeof(v), b, typeof(b), r, typeof(r) FROM t ORDER BY id",
      "SELECT k, n FROM u ORDER BY k",
      "SELECT a, b FROM m ORDER BY a, b",
      "SELECT id, v FROM v ORDER BY id"
    ]
    for query in queries {
      let expected = sqlite_rows_to_key(live, query)?
      let from_oracle = sqlite_rows_to_key(oracle, query)?
      let from_ours = sqlite_rows_to_key(ours, query)?
      stats = check_text(stats, "vacuum.rows.sqlite." + query, expected, from_oracle)
      stats = check_text(stats, "vacuum.rows.ours." + query, expected, from_ours)
    }
    let schema_oracle = sqlite_rows_to_key(oracle, "SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
    let schema_ours = sqlite_rows_to_key(ours, "SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
    stats = check_text(stats, "vacuum.schema_matches_sqlite", schema_oracle, schema_ours)
    let head_checks = ["PRAGMA page_size", "PRAGMA schema_version", "PRAGMA user_version", "PRAGMA application_id", "PRAGMA freelist_count"]
    for check in head_checks {
      let a = sqlite_integer(oracle, check)?
      let b = sqlite_integer(ours, check)?
      stats = check_int(stats, "vacuum.header." + check, a, b)
    }
    let source_pages = sqlite_integer(live, "PRAGMA page_count")?
    let oracle_pages = sqlite_integer(oracle, "PRAGMA page_count")?
    let our_pages = sqlite_integer(ours, "PRAGMA page_count")?
    stats = check_bool(stats, "vacuum.ours.shrinks", our_pages <= source_pages, true)
    stats = check_bool(stats, "vacuum.sqlite.shrinks", oracle_pages <= source_pages, true)
    stats = check_bool(stats, "vacuum.ours.nonempty", our_pages > 0, true)
    stats = check_int(stats, "vacuum.ours.freelist_zero", 0, sqlite_integer(ours, "PRAGMA freelist_count")?)
    let schema_version = sqlite_integer(live, "PRAGMA schema_version")?
    stats = check_int(stats, "vacuum.ours.schema_cookie_bumped", schema_version + 1, sqlite_integer(ours, "PRAGMA schema_version")?)
    let our_header = our_out.read_bytes()?
    stats = check_text(stats, "vacuum.ours.change_counter_reset", "00000001", our_header[24..28].hex())
    live.close()?
    oracle.close()?
    ours.close()?
  }

  let exists = dir / "vac_exists.db"
  if (exists.exists() ?? false) { let _ = exists.unlink() }
  {
    let old = sqlite.open(exists, mode: .Create, busy_timeout: 0ms)?
    let _ = old.execute("CREATE TABLE keep(x)")?
    let _ = old.execute("INSERT INTO keep VALUES(1)")?
    old.close()?
  }
  let before_exists = exists.read_bytes()?
  match backup.vacuum_into_file(src, exists, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.target_exists.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.target_exists", error, 1, "output file already exists") }
  }
  stats = check_bool(stats, "vacuum.target_exists.unchanged", exists.read_bytes()? == before_exists, true)
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = expect_sqlite_error(stats, "vacuum.target_exists.sqlite", db, f"VACUUM INTO '{exists.display()}'", 1, "output file already exists")?
    db.close()?
  }

  let zero = dir / "vac_zero.db"
  zero.write(b"")?
  let zero_sq = dir / "vac_zero_sq.db"
  zero_sq.write(b"")?
  let zero_ok = match backup.vacuum_into_file(src, zero, limits(), 0) {
    Ok(_) => true,
    Err(_) => false
  }
  stats = check_bool(stats, "vacuum.target_zero.ok", zero_ok, true)
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let sq_ok = try { db.execute(f"VACUUM INTO '{zero_sq.display()}'")? }
    match sq_ok {
      Ok(_) => { stats = note_bool(stats, "vacuum.target_zero.sqlite_ok", true, "ok", "ok") },
      Err(error) => { stats = note_bool(stats, "vacuum.target_zero.sqlite_ok", false, "ok", error.message) }
    }
    db.close()?
  }
  {
    let ours = sqlite.open(zero, mode: .ReadOnly, busy_timeout: 0ms)?
    let oracle = sqlite.open(zero_sq, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "vacuum.target_zero.ours_integrity", ours)?
    stats = sqlite_integrity(stats, "vacuum.target_zero.sqlite_integrity", oracle)?
    let q = "SELECT id, v, b FROM t ORDER BY id"
    stats = check_text(stats, "vacuum.target_zero.contents", sqlite_rows_to_key(oracle, q)?, sqlite_rows_to_key(ours, q)?)
    ours.close()?
    oracle.close()?
  }

  let adir = dir / "vac_dir_target"
  adir.mkdir()?
  match backup.vacuum_into_file(src, adir, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.target_dir.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.target_dir", error, 14, "unable to open database file") }
  }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = expect_sqlite_error(stats, "vacuum.target_dir.sqlite", db, f"VACUUM INTO '{adir.display()}'", 14, "unable to open database file")?
    db.close()?
  }

  let missing_parent = dir / "nope" / "out.db"
  match backup.vacuum_into_file(src, missing_parent, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.missing_parent.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.missing_parent", error, 14, "unable to open database file") }
  }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = expect_sqlite_error(stats, "vacuum.missing_parent.sqlite", db, f"VACUUM INTO '{missing_parent.display()}'", 14, "unable to open database file")?
    db.close()?
  }

  let ro_dir = dir / "vac_readonly_dir"
  ro_dir.mkdir()?
  let _ = run sh -c f"chmod 555 {ro_dir.display()}"
  let unwritable = ro_dir / "out.db"
  match backup.vacuum_into_file(src, unwritable, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.unwritable.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.unwritable", error, 14, "unable to open database file") }
  }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = expect_sqlite_error(stats, "vacuum.unwritable.sqlite", db, f"VACUUM INTO '{unwritable.display()}'", 14, "unable to open database file")?
    db.close()?
  }
  let unwritable_backup = ro_dir / "backup.db"
  match backup.backup_file(src, unwritable_backup, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "backup.unwritable.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "backup.unwritable", error, 14, "unable to open database file") }
  }
  let _ = run sh -c f"chmod 755 {ro_dir.display()}"

  let bad_target = dir / "vac_nontext.db"
  match backup.target_path(value.SqlInt(123)) {
    Ok(_) => { stats = note_bool(stats, "vacuum.non_text_int.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.non_text_int", error, 1, "non-text filename") }
  }
  match backup.target_path(value.SqlNull) {
    Ok(_) => { stats = note_bool(stats, "vacuum.non_text_null.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.non_text_null", error, 1, "non-text filename") }
  }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = expect_sqlite_error(stats, "vacuum.non_text_int.sqlite", db, "VACUUM INTO 123", 1, "non-text filename")?
    stats = expect_sqlite_error(stats, "vacuum.non_text_null.sqlite", db, "VACUUM INTO NULL", 1, "non-text filename")?
    db.close()?
  }

  let av_src = dir / "vac_av_src.db"
  if (av_src.exists() ?? false) { let _ = av_src.unlink() }
  {
    let db = sqlite.open(av_src, mode: .Create, busy_timeout: 0ms)?
    let _ = db.execute("PRAGMA auto_vacuum = FULL")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
    let _ = db.execute("INSERT INTO t VALUES(1, 'a')")?
    let _ = db.execute("INSERT INTO t VALUES(2, 'b')")?
    let _ = db.execute("DELETE FROM t WHERE id = 1")?
    db.close()?
  }
  let av_ours = dir / "vac_av_ours.db"
  if (av_ours.exists() ?? false) { let _ = av_ours.unlink() }
  match backup.vacuum_into_file(av_src, av_ours, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.auto_vacuum.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "vacuum.auto_vacuum.ok", false, "ok", error_text(error)) }
  }
  stats = check_bool(stats, "vacuum.auto_vacuum.target", av_ours.exists() ?? false, true)
  let av_sq = dir / "vac_av_sqlite.db"
  if (av_sq.exists() ?? false) { let _ = av_sq.unlink() }
  {
    let db = sqlite.open(av_src, mode: .ReadOnly, busy_timeout: 0ms)?
    let attempted = try { db.execute(f"VACUUM INTO '{av_sq.display()}'")? }
    match attempted {
      Ok(_) => {
        let out = sqlite.open(av_sq, mode: .ReadOnly, busy_timeout: 0ms)?
        stats = sqlite_integrity(stats, "vacuum.auto_vacuum.sqlite_integrity", out)?
        out.close()?
      },
      Err(error) => { stats = note_bool(stats, "vacuum.auto_vacuum.sqlite_ok", false, "ok", error.message) }
    }
    db.close()?
  }
  {
    let live = sqlite.open(av_src, mode: .ReadOnly, busy_timeout: 0ms)?
    let ours = sqlite.open(av_ours, mode: .ReadOnly, busy_timeout: 0ms)?
    let oracle = sqlite.open(av_sq, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "vacuum.auto_vacuum.ours_integrity", ours)?
    let query = "SELECT id, v FROM t ORDER BY id"
    let expected = sqlite_rows_to_key(live, query)?
    let from_oracle = sqlite_rows_to_key(oracle, query)?
    let from_ours = sqlite_rows_to_key(ours, query)?
    stats = check_text(stats, "vacuum.auto_vacuum.rows.sqlite", expected, from_oracle)
    stats = check_text(stats, "vacuum.auto_vacuum.rows.ours", expected, from_ours)
    live.close()?
    ours.close()?
    oracle.close()?
  }

  let empty_src = dir / "vac_empty_src.db"
  empty_src.write(b"")?
  let empty_ours = dir / "vac_empty_ours.db"
  if (empty_ours.exists() ?? false) { let _ = empty_ours.unlink() }
  let empty_sq = dir / "vac_empty_sq.db"
  if (empty_sq.exists() ?? false) { let _ = empty_sq.unlink() }
  match backup.vacuum_into_file(empty_src, empty_ours, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "vacuum.empty.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "vacuum.empty.ok", false, "ok", error_text(error)) }
  }
  {
    let db = sqlite.open(empty_src, mode: .ReadOnly, busy_timeout: 0ms)?
    let _ = db.execute(f"VACUUM INTO '{empty_sq.display()}'")?
    db.close()?
  }
  {
    let ours = sqlite.open(empty_ours, mode: .ReadOnly, busy_timeout: 0ms)?
    let oracle = sqlite.open(empty_sq, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "vacuum.empty.ours_integrity", ours)?
    stats = sqlite_integrity(stats, "vacuum.empty.sqlite_integrity", oracle)?
    let checks = ["PRAGMA page_size", "PRAGMA page_count", "PRAGMA schema_version"]
    for check in checks {
      stats = check_int(stats, "vacuum.empty." + check, sqlite_integer(oracle, check)?, sqlite_integer(ours, check)?)
    }
    ours.close()?
    oracle.close()?
  }
  Ok(stats)
}

proc check_engine_snapshots(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  var memory = engine.open_memory(conn.OpenCreate, limits())?
  memory = must_engine(memory, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB)", [])?
  memory = must_engine(memory, "CREATE INDEX idx_t_v ON t(v)", [])?
  memory = must_engine(memory, "INSERT INTO t VALUES(1, 'one', NULL)", [])?
  memory = must_engine(memory, "INSERT INTO t VALUES(2, 'two', ?)", [value.SqlBlob(bytes.from_ints([0, 1, 255, 128])?)])?
  memory = must_engine(memory, "INSERT INTO t VALUES(3, 'three', ?)", [value.SqlBlob(bytes.from_ints([7, 8])?)])?
  let vac_target = dir / "memory_vacuum.db"
  if (vac_target.exists() ?? false) { let _ = vac_target.unlink() }
  match backup.vacuum_into(memory, vac_target) {
    Ok(_) => { stats = note_bool(stats, "engine_vacuum.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "engine_vacuum.ok", false, "ok", error_text(error)) }
  }
  let bak_target = dir / "memory_backup.db"
  if (bak_target.exists() ?? false) { let _ = bak_target.unlink() }
  match backup.backup_connection(memory, bak_target) {
    Ok(_) => { stats = note_bool(stats, "engine_backup.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "engine_backup.ok", false, "ok", error_text(error)) }
  }
  if (vac_target.exists() ?? false) and (bak_target.exists() ?? false) {
    let vac = sqlite.open(vac_target, mode: .ReadOnly, busy_timeout: 0ms)?
    let bak = sqlite.open(bak_target, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "engine_vacuum.integrity", vac)?
    stats = sqlite_integrity(stats, "engine_backup.integrity", bak)?
    let query = "SELECT id, v, b FROM t ORDER BY id"
    let q1 = sqlite_rows_to_key(vac, query)?
    let q2 = sqlite_rows_to_key(bak, query)?
    stats = check_text(stats, "engine_snapshots.rows_equal", q1, q2)
    let schema1 = sqlite_rows_to_key(vac, "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid")?
    let schema2 = sqlite_rows_to_key(bak, "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid")?
    stats = check_text(stats, "engine_snapshots.schema_equal", schema1, schema2)
    vac.close()?
    bak.close()?
  }
  match backup.vacuum_into(memory, vac_target) {
    Ok(_) => { stats = note_bool(stats, "engine_vacuum.existing_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "engine_vacuum.existing", error, 1, "output file already exists") }
  }
  let tx_conn = must_engine(memory, "BEGIN", [])?
  let tx_target = dir / "memory_tx_vacuum.db"
  if (tx_target.exists() ?? false) { let _ = tx_target.unlink() }
  match backup.vacuum_into(tx_conn, tx_target) {
    Ok(_) => { stats = note_bool(stats, "engine_vacuum.in_transaction_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "engine_vacuum.in_transaction", error, 1, "cannot VACUUM from within a transaction") }
  }
  stats = check_bool(stats, "engine_vacuum.in_transaction_no_target", !(tx_target.exists() ?? false), true)
  let helper_target = dir / "engine_path_helper.db"
  let text_path = backup.target_path(value.SqlText(bytes.from_text(helper_target.display())))
  match text_path {
    Ok(parsed_path) => {
      stats = check_text(stats, "engine_vacuum.target_path", helper_target.display(), parsed_path.display())
      let written = backup.vacuum_into_snapshot(memory.snapshot, parsed_path, limits())
      stats = check_bool(stats, "engine_vacuum.snapshot_export", written is Ok(_), true)
    },
    Err(error) => { stats = note_bool(stats, "engine_vacuum.target_path", false, "ok", error_text(error)) }
  }
  let writable = must_engine(memory, "BEGIN IMMEDIATE", [])?
  let writing = must_engine(writable, "INSERT INTO t VALUES(4, 'four', NULL)", [])?
  let write_backup = dir / "memory_write_backup.db"
  if (write_backup.exists() ?? false) { let _ = write_backup.unlink() }
  match backup.backup_connection(writing, write_backup) {
    Ok(_) => { stats = note_bool(stats, "engine_backup.write_txn_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "engine_backup.write_txn", error, 5, "database is locked") }
  }
  Ok(stats)
}

proc check_active_and_busy(dir: Path, exe: Path, script: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let src = dir / "active_src.db"
  if (src.exists() ?? false) { let _ = src.unlink() }
  {
    let db = sqlite.open(src, mode: .Create, busy_timeout: 0ms)?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
    var i = 1
    while i <= 10 {
      let params: List[OracleParam] = [i, f"committed-{i}"]
      let _ = db.execute("INSERT INTO t VALUES(?, ?)", params)?
      i += 1
    }
    db.close()?
  }
  var expected_committed = ""
  {
    let live = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    expected_committed = sqlite_rows_to_key(live, "SELECT id, v FROM t ORDER BY id")?
    stats = check_int(stats, "active.source_rows", 10, sqlite_integer(live, "SELECT count(*) FROM t")?)
    live.close()?
  }
  var writer = file.open(src, conn.OpenReadWrite, limits())?
  let timeout = run_sql(writer, "PRAGMA busy_timeout = 0", [])?
  writer = timeout.db
  let _ = timeout.result?
  let begun = run_sql(writer, "BEGIN IMMEDIATE", [])?
  writer = begun.db
  let _ = begun.result?
  let inserted = run_sql(writer, "INSERT INTO t VALUES(11, 'uncommitted')", [])?
  writer = inserted.db
  stats = check_int(stats, "active.writer_uncommitted_changes", 1, inserted.result?.connection.changes)

  let active_backup = dir / "active_backup.db"
  if (active_backup.exists() ?? false) { let _ = active_backup.unlink() }
  match backup.backup_file(src, active_backup, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "active.backup.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "active.backup.ok", false, "ok", error_text(error)) }
  }
  let active_vacuum = dir / "active_vacuum.db"
  if (active_vacuum.exists() ?? false) { let _ = active_vacuum.unlink() }
  match backup.vacuum_into_file(src, active_vacuum, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "active.vacuum.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "active.vacuum.ok", false, "ok", error_text(error)) }
  }
  let sq_active = dir / "active_sqlite_vacuum.db"
  if (sq_active.exists() ?? false) { let _ = sq_active.unlink() }
  {
    let sq = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let outcome = try { sq.execute(f"VACUUM INTO '{sq_active.display()}'")? }
    match outcome {
      Ok(_) => { stats = note_bool(stats, "active.sqlite_vacuum.ok", true, "ok", "ok") },
      Err(error) => { stats = note_bool(stats, "active.sqlite_vacuum.ok", false, "ok", error.message) }
    }
    sq.close()?
  }
  for target_path_value in [active_backup, active_vacuum, sq_active] {
    let copy = sqlite.open(target_path_value, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "active.integrity." + target_path_value.name(), copy)?
    let ids = sqlite_rows_to_key(copy, "SELECT id, v FROM t ORDER BY id")?
    stats = check_int(stats, "active.row_count." + target_path_value.name(), 10, sqlite_integer(copy, "SELECT count(*) FROM t")?)
    let has_eleven = sqlite_integer(copy, "SELECT count(*) FROM t WHERE id = 11")?
    stats = check_int(stats, "active.uncommitted_absent." + target_path_value.name(), 0, has_eleven)
    stats = check_text(stats, "active.rows_match." + target_path_value.name(), expected_committed, ids)
    copy.close()?
  }
  let rolled = run_sql(writer, "ROLLBACK", [])?
  writer = rolled.db
  let _ = rolled.result?
  let _ = file.close(writer)?

  let exclusive = file.open(src, conn.OpenReadWrite, limits())?
  let ex_begin = run_sql(exclusive, "BEGIN EXCLUSIVE", [])?
  let holder = ex_begin.db
  let _ = ex_begin.result?
  let busy_backup = dir / "busy_backup.db"
  if (busy_backup.exists() ?? false) { let _ = busy_backup.unlink() }
  match backup.backup_file(src, busy_backup, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "busy.backup_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "busy.backup", error, 5, "database is locked") }
  }
  stats = check_bool(stats, "busy.backup.no_target", !(busy_backup.exists() ?? false), true)
  let busy_vacuum = dir / "busy_vacuum.db"
  if (busy_vacuum.exists() ?? false) { let _ = busy_vacuum.unlink() }
  match backup.vacuum_into_file(src, busy_vacuum, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "busy.vacuum_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "busy.vacuum", error, 5, "database is locked") }
  }
  stats = check_bool(stats, "busy.vacuum.no_target", !(busy_vacuum.exists() ?? false), true)
  {
    let sq = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let sq_busy_target = dir / "busy_sqlite_vacuum.db"
    if (sq_busy_target.exists() ?? false) { let _ = sq_busy_target.unlink() }
    stats = expect_sqlite_error(stats, "busy.sqlite_vacuum", sq, f"VACUUM INTO '{sq_busy_target.display()}'", 5, "database is locked")?
    sq.close()?
  }
  let released = run_sql(holder, "ROLLBACK", [])?
  let _ = released.result?
  let _ = file.close(released.db)?

  let ready = dir / "active_holder.ready"
  if (ready.exists() ?? false) { let _ = ready.unlink() }
  let retry_target = dir / "retry_backup.db"
  if (retry_target.exists() ?? false) { let _ = retry_target.unlink() }
  let holder_outcome = env ({ FR_CHILD: "backup_holder", FR_DB: src.display(), FR_READY: ready.display(), FR_HOLD_MS: "400" }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready, 120000)?
    var inner = zero_stats()
    let started_at = time.monotonic()?
    match backup.backup_file(src, retry_target, limits(), 5000) {
      Ok(_) => { inner = note_bool(inner, "busy.retry_backup.ok", true, "ok", "ok") },
      Err(error) => { inner = note_bool(inner, "busy.retry_backup.ok", false, "ok", error_text(error)) }
    }
    let finished_at = time.monotonic()?
    inner = note_bool(inner, "busy.retry_backup.waited", (finished_at - started_at) / 1000000 >= 50, "waited", f"{(finished_at - started_at) / 1000000}")
    let status = wait child?
    reaped = true
    inner = check_bool(inner, "busy.retry_backup.child_ok", status.ok, true)
    inner
  }?
  stats = add_stats(stats, holder_outcome)
  if (retry_target.exists() ?? false) {
    let copy = sqlite.open(retry_target, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "busy.retry_backup.integrity", copy)?
    stats = check_int(stats, "busy.retry_backup.rows", 10, sqlite_integer(copy, "SELECT count(*) FROM t")?)
    copy.close()?
  }

  let ready2 = dir / "active_holder_vac.ready"
  if (ready2.exists() ?? false) { let _ = ready2.unlink() }
  let retry_vacuum = dir / "retry_vacuum.db"
  if (retry_vacuum.exists() ?? false) { let _ = retry_vacuum.unlink() }
  let vac_holder_outcome = env ({ FR_CHILD: "backup_holder", FR_DB: src.display(), FR_READY: ready2.display(), FR_HOLD_MS: "350" }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready2, 120000)?
    var inner = zero_stats()
    let started_at = time.monotonic()?
    match backup.vacuum_into_file(src, retry_vacuum, limits(), 5000) {
      Ok(_) => { inner = note_bool(inner, "busy.retry_vacuum.ok", true, "ok", "ok") },
      Err(error) => { inner = note_bool(inner, "busy.retry_vacuum.ok", false, "ok", error_text(error)) }
    }
    let finished_at = time.monotonic()?
    inner = note_bool(inner, "busy.retry_vacuum.waited", (finished_at - started_at) / 1000000 >= 50, "waited", f"{(finished_at - started_at) / 1000000}")
    let status = wait child?
    reaped = true
    inner = check_bool(inner, "busy.retry_vacuum.child_ok", status.ok, true)
    inner
  }?
  stats = add_stats(stats, vac_holder_outcome)
  if (retry_vacuum.exists() ?? false) {
    let copy = sqlite.open(retry_vacuum, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "busy.retry_vacuum.integrity", copy)?
    stats = check_int(stats, "busy.retry_vacuum.rows", 10, sqlite_integer(copy, "SELECT count(*) FROM t")?)
    copy.close()?
  }
  Ok(stats)
}

pure parse_receipt_rounds(text: Str) -> Int {
  let marker = "rounds="
  let at = text.find(marker)
  if at == null { return -1 }
  let rest = text.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let space = rest.find(" ")
  let newline = rest.find("\n")
  var end = rest.byte_len()
  if space != null and (space ?? 0) < end { end = space ?? end }
  if newline != null and (newline ?? 0) < end { end = newline ?? end }
  rest.byte_slice(offset: 0, length: end).parse_int() ?? -1
}

proc check_one_concurrent(exe: Path, script: Path, dir: Path, label: Str, mode: Str, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let src = dir / (label + "_src.db")
  let target = dir / (label + "_target.db")
  let ready = dir / (label + "_ready")
  let stop = dir / (label + "_stop")
  let receipt = dir / (label + "_receipt")
  for path in [src, target, ready, stop, receipt] {
    if (path.exists() ?? false) { let _ = path.unlink() }
  }
  {
    let setup = sqlite.open(src, mode: .Create, busy_timeout: 0ms)?
    let _ = setup.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
    let _ = setup.execute("CREATE TABLE meta(k TEXT PRIMARY KEY, count INTEGER)")?
    let _ = setup.execute("INSERT INTO meta VALUES('rows', 0)")?
    setup.close()?
  }
  let outcome = env ({ FR_CHILD: "backup_writer", FR_DB: src.display(), FR_READY: ready.display(), FR_STOP: stop.display(), FR_RESULT: receipt.display() }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready, 120000)?
    var inner = zero_stats()
    if mode == "our_backup" {
      match backup.backup_file(src, target, limits(), 15000) {
        Ok(_) => { inner = note_bool(inner, label + ".backup.ok", true, "ok", "ok") },
        Err(error) => { inner = note_bool(inner, label + ".backup.ok", false, "ok", error_text(error)) }
      }
    } else if mode == "our_vacuum" {
      match backup.vacuum_into_file(src, target, limits(), 15000) {
        Ok(_) => { inner = note_bool(inner, label + ".vacuum.ok", true, "ok", "ok") },
        Err(error) => { inner = note_bool(inner, label + ".vacuum.ok", false, "ok", error_text(error)) }
      }
    } else {
      let sq = sqlite.open(src, mode: .ReadOnly, busy_timeout: 15000ms)?
      let attempted = try { sq.execute(f"VACUUM INTO '{target.display()}'")? }
      match attempted {
        Ok(_) => { inner = note_bool(inner, label + ".sqlite_vacuum.ok", true, "ok", "ok") },
        Err(error) => { inner = note_bool(inner, label + ".sqlite_vacuum.ok", false, "ok", error.message) }
      }
      sq.close()?
    }
    stop.write("stop")?
    let status = wait child?
    reaped = true
    inner = check_bool(inner, label + ".child_ok", status.ok, true)
    let receipt_text = if (receipt.exists() ?? false) { receipt.read_text()? } else { "" }
    let rounds = parse_receipt_rounds(receipt_text)
    inner = note_bool(inner, label + ".child_rounds", rounds >= 1, ">=1", f"{rounds}")
    inner
  }?
  stats = add_stats(stats, outcome)
  if (target.exists() ?? false) {
    let copy = sqlite.open(target, mode: .ReadOnly, busy_timeout: 0ms)?
    let source = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, label + ".integrity", copy)?
    let count = sqlite_integer(copy, "SELECT count(*) FROM t")?
    let meta_count = sqlite_integer(copy, "SELECT count FROM meta WHERE k = 'rows'")?
    stats = check_bool(stats, label + ".rows_present", count >= 1, true)
    stats = check_int(stats, label + ".meta_matches_rows", count, meta_count)
    stats = check_int(stats, label + ".min_id", 1, sqlite_integer(copy, "SELECT min(id) FROM t")?)
    stats = check_int(stats, label + ".max_id", count, sqlite_integer(copy, "SELECT max(id) FROM t")?)
    stats = check_int(stats, label + ".payloads", count, sqlite_integer(copy, "SELECT count(*) FROM t WHERE v = 'row-' || id || '-' || ((id * 37) % 97)")?)
    let final_count = sqlite_integer(source, "SELECT count(*) FROM t")?
    stats = check_bool(stats, label + ".prefix_of_final", final_count >= count, true)
    let copy_rows = sqlite_rows_to_key(copy, "SELECT id, v FROM t ORDER BY id")?
    let prefix_sql = f"SELECT id, v FROM t WHERE id <= {count} ORDER BY id"
    let prefix_rows = sqlite_rows_to_key(source, prefix_sql)?
    stats = check_text(stats, label + ".matches_committed_prefix", prefix_rows, copy_rows)
    copy.close()?
    source.close()?
  }
  Ok(stats)
}

proc check_concurrent_writer(exe: Path, script: Path, dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  stats = check_one_concurrent(exe, script, dir, "concurrent_backup", "our_backup", stats)?
  stats = check_one_concurrent(exe, script, dir, "concurrent_vacuum", "our_vacuum", stats)?
  stats = check_one_concurrent(exe, script, dir, "concurrent_sqlite", "sqlite_vacuum", stats)?
  Ok(stats)
}

proc add_stats(left: Stats, right: Stats) -> Stats {
  Stats(cases: left.cases + right.cases, comparisons: left.comparisons + right.comparisons, mismatches: left.mismatches + right.mismatches, reported: left.reported + right.reported, negative_checks: left.negative_checks + right.negative_checks)
}

proc run_holder() -> Result[Unit] {
  let db_path = fp"{env.get_or("FR_DB", "")?}"
  let ready_path = fp"{env.get_or("FR_READY", "")?}"
  let hold_ms = env.int("FR_HOLD_MS", 0)?
  var db = file.open(db_path, conn.OpenReadWrite, limits())?
  let begun = child_step(db, "BEGIN EXCLUSIVE", [])?
  db = begun.db
  let _ = begun.result?
  ready_path.write("ready")?
  time.sleep(time.millis(hold_ms))?
  let rolled = child_step(db, "ROLLBACK", [])?
  db = rolled.db
  let _ = rolled.result?
  let _ = file.close(db)?
  Ok(())
}

proc run_backup_writer() -> Result[Unit] {
  let db_path = fp"{env.get_or("FR_DB", "")?}"
  let ready_path = fp"{env.get_or("FR_READY", "")?}"
  let stop_path = fp"{env.get_or("FR_STOP", "")?}"
  let result_path = fp"{env.get_or("FR_RESULT", "")?}"
  var db = file.open(db_path, conn.OpenReadWrite, limits(), conn.UnsafeNonDurable)?
  let set_timeout = child_step(db, "PRAGMA busy_timeout = 15000", [])?
  db = set_timeout.db
  let _ = set_timeout.result?
  let set_sync = child_step(db, "PRAGMA synchronous = OFF", [])?
  db = set_sync.db
  let _ = set_sync.result?
  var round = 0
  while round < 600 {
    if round > 0 and (stop_path.exists() ?? false) { break }
    let id = round + 1
    let begun = child_step(db, "BEGIN IMMEDIATE", [])?
    db = begun.db
    let _ = begun.result?
    let inserted = child_step(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(id), value.SqlText(bytes.from_text(f"row-{id}-{(id * 37) % 97}"))])?
    db = inserted.db
    let _ = inserted.result?
    let updated = child_step(db, "UPDATE meta SET count = ? WHERE k = 'rows'", [value.SqlInt(id)])?
    db = updated.db
    let _ = updated.result?
    let committed = child_step(db, "COMMIT", [])?
    db = committed.db
    let _ = committed.result?
    round += 1
    if round == 1 { ready_path.write("ready")? }
    time.sleep(2ms)?
  }
  let _ = file.close(db)?
  result_path.write(f"ok rounds={round}")?
  Ok(())
}

proc negative_control() -> Stats {
  let stats = check_text(zero_stats(), "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  let child_mode = env.get_or("FR_CHILD", "")?
  if child_mode == "backup_holder" {
    run_holder()?
    return
  }
  if child_mode == "backup_writer" {
    run_backup_writer()?
    return
  }
  if child_mode != "" { fail f"unknown child mode {child_mode}" }
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)? 
  let exe = applet.current_exe()?
  let script = path.absolute(process.script_path()?)? 
  var stats = zero_stats()
  stats = check_backup_basic(dir, stats)?
  stats = check_vacuum_matches_sqlite(dir, stats)?
  stats = check_vacuum_wide_schema(dir, stats)?
  stats = check_engine_snapshots(dir, stats)?
  stats = check_active_and_busy(dir, exe, script, stats)?
  stats = check_concurrent_writer(exe, script, dir, stats)?
  stats = check_faults(dir, stats)?
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"backup reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches} negative_controls={negative.comparisons}"
  print "backup reference ok"
}

type SimFile = {path: Path, data: Bytes}
type FaultSteps = {write: Int, sync: Int, rename: Int}
type FaultCall = {store: model.Store, result: Result[Unit, failure.DbError]}

proc sim_write_file(ops: model.Ops, store_in: model.Store, path: Path, data: Bytes) -> Result[model.Store, model.IoError] {
  let opened = ops.open(store_in, path, model.OpenOptions(writable: true, create: true))
  var store = opened.store
  let handle = opened.result?
  var offset = 0
  while offset < data.len() {
    let call = ops.write(store, handle, offset, data[offset..])
    store = call.store
    let count = call.result?
    if count <= 0 {
      return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "simulated write made no progress"))
    }
    offset += count
  }
  let synced = ops.sync(store, handle)
  store = synced.store
  let _ = synced.result?
  let closed = ops.close(store, handle)
  store = closed.store
  let _ = closed.result?
  let sd = ops.sync_dir(store, p".")
  let _ = sd.result?
  Ok(sd.store)
}

proc sim_build(ops: model.Ops, files: List[SimFile], plan: model.Plan) -> Result[model.Store, model.IoError] {
  var store = model.new_store(plan)
  for spec in files {
    store = sim_write_file(ops, store, spec.path, spec.data)?
  }
  Ok(store)
}

proc sim_read_file(ops: model.Ops, store_in: model.Store, path: Path) -> Result[Bytes, model.IoError] {
  let opened = ops.open(store_in, path, model.OpenOptions(writable: false, create: false))
  var store = opened.store
  let handle = opened.result?
  let sized = ops.size(store, handle)
  store = sized.store
  let size = sized.result?
  var chunks: List[Bytes] = []
  var offset = 0
  while offset < size {
    let call = ops.read(store, handle, offset, size - offset)
    store = call.store
    let chunk = call.result?
    if chunk.len() == 0 { break }
    chunks += [chunk]
    offset += chunk.len()
  }
  let closed = ops.close(store, handle)
  let _ = closed.result?
  Ok(bytes.concat(chunks))
}

proc sim_has(ops: model.Ops, store_in: model.Store, path: Path) -> SimCheck {
  let opened = ops.open(store_in, path, model.OpenOptions(writable: false, create: false))
  match opened.result {
    Ok(handle) => {
      let closed = ops.close(opened.store, handle)
      SimCheck(store: closed.store, exists: true)
    },
    Err(error) => SimCheck(store: opened.store, exists: false)
  }
}

proc backup_steps(trace: List[model.TraceEntry], start_index: Int) -> Result[FaultSteps] {
  var steps = FaultSteps(write: 0, sync: 0, rename: 0)
  var index = start_index
  while index < trace.len() {
    let entry = trace[index]
    match entry.operation {
      model.OpWrite => if steps.write == 0 {
        steps.write = entry.step
      },
      model.OpSync => if steps.sync == 0 {
        steps.sync = entry.step
      },
      model.OpRename => if steps.rename == 0 {
        steps.rename = entry.step
      },
      else => {}
    }
    index += 1
  }
  if steps.write == 0 or steps.sync == 0 or steps.rename == 0 {
    return Err(failure.DbError.Misuse(message: f"could not locate write/sync/rename steps: {steps.write}/{steps.sync}/{steps.rename}"))
  }
  Ok(steps)
}

pure fault_plan(step: Int, fault: model.Fault) -> model.Plan {
  model.Plan(seed: 11, chaos: false, injections: [model.Injection(step: step, fault: fault)])
}

pure plain_plan() -> model.Plan {
  model.Plan(seed: 11, chaos: false, injections: [])
}

proc crash_store(store_in: model.Store) -> Result[model.Store] {
  match model.crash(store_in) {
    Ok(store) => Ok(store),
    Err(error) => Err(failure.DbError.Io(operation: "crash recovery", message: "simulator crash failed"))
  }
}

proc check_sim_target_absent(stats_in: Stats, label: Str, ops: model.Ops, store_in: model.Store, path: Path) -> Result[Stats] {
  var stats = stats_in
  let checked = sim_has(ops, store_in, path)
  stats = check_bool(stats, label + ".absent", !checked.exists, true)
  Ok(stats)
}

proc check_faults(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let host_src = dir / "fault_host_src.db"
  if (host_src.exists() ?? false) { let _ = host_src.unlink() }
  {
    let db = sqlite.open(host_src, mode: .Create, busy_timeout: 0ms)?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
    var i = 0
    while i < 120 {
      let payload = f"row-{i}-abcdefghijklmnopqrstuvwxyz0123456789-abcdefghijklmnopqrstuvwxyz"
      let _ = db.execute("INSERT INTO t VALUES(?, ?)", [i, payload])?
      i += 1
    }
    let _ = db.execute("PRAGMA user_version = 5")?
    db.close()?
  }
  let source_bytes = host_src.read_bytes()?
  let ops = model.operations()
  let lim = limits()
  let source_file = SimFile(path: p"src.db", data: source_bytes)
  let baseline_store = sim_build(ops, [source_file], plain_plan())?
  let setup_len = model.trace(baseline_store).len()
  let baseline_call = backup.backup_with_ops(ops, baseline_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  let baseline_ok = baseline_call.result
  match baseline_ok {
    Ok(_) => { stats = note_bool(stats, "fault.baseline.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "fault.baseline.ok", false, "ok", error_text(error)) }
  }
  let base_store = baseline_call.store
  let base_bytes = sim_read_file(ops, base_store, p"dst.db")?
  stats = check_bool(stats, "fault.baseline.bytes", base_bytes == source_bytes, true)
  let base_trace = model.trace(base_store)
  let steps = backup_steps(base_trace, setup_len)?
  let sim_out = dir / "fault_sim_out.db"
  write_file_bytes(sim_out, base_bytes)?
  {
    let ours = sqlite.open(sim_out, mode: .ReadOnly, busy_timeout: 0ms)?
    let live = sqlite.open(host_src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "fault.sim_out.integrity", ours)?
    let q = "SELECT id, v FROM t ORDER BY id"
    stats = check_text(stats, "fault.sim_out.rows", sqlite_rows_to_key(live, q)?, sqlite_rows_to_key(ours, q)?)
    ours.close()?
    live.close()?
  }
  let fresh_store = sim_build(ops, [source_file], plain_plan())?
  stats = check_int(stats, "fault.setup_stable", setup_len, model.trace(fresh_store).len())

  let eio_store = sim_build(ops, [source_file], fault_plan(steps.write, model.FaultEio))?
  let eio_call = backup.backup_with_ops(ops, eio_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match eio_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.eio.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.eio.code", 10, failure.result_code(error).extended) }
  }
  var store_after = eio_call.store
  stats = check_sim_target_absent(stats, "fault.eio.target", ops, store_after, p"dst.db")?
  stats = check_sim_target_absent(stats, "fault.eio.temp", ops, store_after, p".dst.db.tmp")?
  stats = check_bool(stats, "fault.eio.source_intact", sim_read_file(ops, store_after, p"src.db")? == source_bytes, true)

  let full_store = sim_build(ops, [source_file], fault_plan(steps.write, model.FaultFull))?
  let full_call = backup.backup_with_ops(ops, full_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match full_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.full.refused", false, "error", "ok") },
    Err(error) => {
      stats = check_int(stats, "fault.full.code", 13, failure.result_code(error).extended)
      stats = check_text(stats, "fault.full.message", "database or disk is full", error_text(error))
    }
  }
  store_after = full_call.store
  stats = check_sim_target_absent(stats, "fault.full.target", ops, store_after, p"dst.db")?
  stats = check_sim_target_absent(stats, "fault.full.temp", ops, store_after, p".dst.db.tmp")?

  let short_store = sim_build(ops, [source_file], fault_plan(steps.write, model.FaultShort(5)))?
  let short_call = backup.backup_with_ops(ops, short_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match short_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.short_write.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "fault.short_write.ok", false, "ok", error_text(error)) }
  }
  store_after = short_call.store
  stats = check_bool(stats, "fault.short_write.bytes", sim_read_file(ops, store_after, p"dst.db")? == source_bytes, true)
  stats = check_sim_target_absent(stats, "fault.short_write.temp", ops, store_after, p".dst.db.tmp")?

  let crash_before_store = sim_build(ops, [source_file], fault_plan(steps.write, model.FaultCrashBefore))?
  let crash_before_call = backup.backup_with_ops(ops, crash_before_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match crash_before_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.crash_before.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.crash_before.code", 10, failure.result_code(error).extended) }
  }
  store_after = crash_store(crash_before_call.store)?
  stats = check_sim_target_absent(stats, "fault.crash_before.target", ops, store_after, p"dst.db")?
  stats = check_sim_target_absent(stats, "fault.crash_before.temp", ops, store_after, p".dst.db.tmp")?
  stats = check_bool(stats, "fault.crash_before.source_intact", sim_read_file(ops, store_after, p"src.db")? == source_bytes, true)

  let crash_sync_store = sim_build(ops, [source_file], fault_plan(steps.sync, model.FaultCrashAfter))?
  let crash_sync_call = backup.backup_with_ops(ops, crash_sync_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match crash_sync_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.crash_sync.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.crash_sync.code", 10, failure.result_code(error).extended) }
  }
  store_after = crash_store(crash_sync_call.store)?
  stats = check_sim_target_absent(stats, "fault.crash_sync.target", ops, store_after, p"dst.db")?
  stats = check_sim_target_absent(stats, "fault.crash_sync.temp", ops, store_after, p".dst.db.tmp")?
  stats = check_bool(stats, "fault.crash_sync.source_intact", sim_read_file(ops, store_after, p"src.db")? == source_bytes, true)

  let crash_rename_store = sim_build(ops, [source_file], fault_plan(steps.rename, model.FaultCrashBefore))?
  let crash_rename_call = backup.backup_with_ops(ops, crash_rename_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match crash_rename_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.crash_rename.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.crash_rename.code", 10, failure.result_code(error).extended) }
  }
  store_after = crash_store(crash_rename_call.store)?
  stats = check_sim_target_absent(stats, "fault.crash_rename.target", ops, store_after, p"dst.db")?

  let crash_after_rename_store = sim_build(ops, [source_file], fault_plan(steps.rename, model.FaultCrashAfter))?
  let crash_after_rename_call = backup.backup_with_ops(ops, crash_after_rename_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match crash_after_rename_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.crash_after_rename.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.crash_after_rename.code", 10, failure.result_code(error).extended) }
  }
  store_after = crash_store(crash_after_rename_call.store)?
  let has_after_rename = sim_has(ops, store_after, p"dst.db")
  store_after = has_after_rename.store
  if has_after_rename.exists {
    stats = check_bool(stats, "fault.crash_after_rename.complete", sim_read_file(ops, store_after, p"dst.db")? == source_bytes, true)
  } else {
    stats = check_bool(stats, "fault.crash_after_rename.absent_is_safe", true, true)
  }

  let old_host = dir / "fault_old.db"
  if (old_host.exists() ?? false) { let _ = old_host.unlink() }
  {
    let old = sqlite.open(old_host, mode: .Create, busy_timeout: 0ms)?
    let _ = old.execute("CREATE TABLE old(k TEXT)")?
    let _ = old.execute("INSERT INTO old VALUES('prior')")?
    old.close()?
  }
  let old_bytes = old_host.read_bytes()?
  let files_old = [source_file, SimFile(path: p"dst.db", data: old_bytes)]
  let baseline_old_store = sim_build(ops, files_old, plain_plan())?
  let old_setup_len = model.trace(baseline_old_store).len()
  let baseline_old_call = backup.backup_with_ops(ops, baseline_old_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  let _ = baseline_old_call.result?
  let old_steps = backup_steps(model.trace(baseline_old_call.store), old_setup_len)?
  let fault_old_store = sim_build(ops, files_old, fault_plan(old_steps.write, model.FaultFull))?
  let fault_old_call = backup.backup_with_ops(ops, fault_old_store, p"src.db", p"dst.db", p".dst.db.tmp", lim, 0)
  match fault_old_call.result {
    Err(_) => { stats = note_bool(stats, "fault.existing_target.refused", true, "error", "error") },
    Ok(_) => { stats = note_bool(stats, "fault.existing_target.refused", false, "error", "ok") }
  }
  store_after = fault_old_call.store
  stats = check_bool(stats, "fault.existing_target.unchanged", sim_read_file(ops, store_after, p"dst.db")? == old_bytes, true)
  stats = check_sim_target_absent(stats, "fault.existing_target.temp", ops, store_after, p".dst.db.tmp")?

  let baseline_vac_store = sim_build(ops, [source_file], plain_plan())?
  let vac_setup_len = model.trace(baseline_vac_store).len()
  let baseline_vac_call = backup.vacuum_into_with_ops(ops, baseline_vac_store, p"src.db", p"vdst.db", p".vdst.db.tmp", lim, 0)
  let vac_base = match baseline_vac_call.result {
    Ok(value) => value,
    Err(error) => {
      stats = note_bool(stats, "fault.vacuum_baseline.ok", false, "ok", error_text(error))
      return Ok(stats)
    }
  }
  stats = note_bool(stats, "fault.vacuum_baseline.ok", true, "ok", "ok")
  let vac_store = baseline_vac_call.store
  let vac_bytes = sim_read_file(ops, vac_store, p"vdst.db")?
  let vac_steps = backup_steps(model.trace(vac_store), vac_setup_len)?
  let vac_host = dir / "fault_sim_vacuum.db"
  write_file_bytes(vac_host, vac_bytes)?
  {
    let ours = sqlite.open(vac_host, mode: .ReadOnly, busy_timeout: 0ms)?
    let live = sqlite.open(host_src, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "fault.vacuum_sim.integrity", ours)?
    let q = "SELECT id, v FROM t ORDER BY id"
    stats = check_text(stats, "fault.vacuum_sim.rows", sqlite_rows_to_key(live, q)?, sqlite_rows_to_key(ours, q)?)
    stats = check_int(stats, "fault.vacuum_sim.user_version", 5, sqlite_integer(ours, "PRAGMA user_version")?)
    ours.close()?
    live.close()?
  }
  let vac_eio_store = sim_build(ops, [source_file], fault_plan(vac_steps.write, model.FaultEio))?
  let vac_eio_call = backup.vacuum_into_with_ops(ops, vac_eio_store, p"src.db", p"vdst.db", p".vdst.db.tmp", lim, 0)
  match vac_eio_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.vacuum_eio.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.vacuum_eio.code", 10, failure.result_code(error).extended) }
  }
  store_after = vac_eio_call.store
  stats = check_sim_target_absent(stats, "fault.vacuum_eio.target", ops, store_after, p"vdst.db")?
  stats = check_sim_target_absent(stats, "fault.vacuum_eio.temp", ops, store_after, p".vdst.db.tmp")?

  let vac_crash_store = sim_build(ops, [source_file], fault_plan(vac_steps.rename, model.FaultCrashBefore))?
  let vac_crash_call = backup.vacuum_into_with_ops(ops, vac_crash_store, p"src.db", p"vdst.db", p".vdst.db.tmp", lim, 0)
  match vac_crash_call.result {
    Ok(_) => { stats = note_bool(stats, "fault.vacuum_crash.refused", false, "error", "ok") },
    Err(error) => { stats = check_int(stats, "fault.vacuum_crash.code", 10, failure.result_code(error).extended) }
  }
  store_after = crash_store(vac_crash_call.store)?
  stats = check_sim_target_absent(stats, "fault.vacuum_crash.target", ops, store_after, p"vdst.db")?
  stats = check_sim_target_absent(stats, "fault.vacuum_crash.temp", ops, store_after, p".vdst.db.tmp")?

  let zero_file = SimFile(path: p"vdst.db", data: b"")
  let baseline_zero_store = sim_build(ops, [source_file, zero_file], plain_plan())?
  let zero_setup_len = model.trace(baseline_zero_store).len()
  let baseline_zero_call = backup.vacuum_into_with_ops(ops, baseline_zero_store, p"src.db", p"vdst.db", p".vdst.db.tmp", lim, 0)
  let _ = baseline_zero_call.result?
  let zero_steps = backup_steps(model.trace(baseline_zero_call.store), zero_setup_len)?
  let fault_zero_store = sim_build(ops, [source_file, zero_file], fault_plan(zero_steps.write, model.FaultEio))?
  let fault_zero_call = backup.vacuum_into_with_ops(ops, fault_zero_store, p"src.db", p"vdst.db", p".vdst.db.tmp", lim, 0)
  match fault_zero_call.result {
    Err(_) => { stats = note_bool(stats, "fault.vacuum_zero.refused", true, "error", "error") },
    Ok(_) => { stats = note_bool(stats, "fault.vacuum_zero.refused", false, "error", "ok") }
  }
  store_after = fault_zero_call.store
  stats = check_bool(stats, "fault.vacuum_zero.unchanged", sim_read_file(ops, store_after, p"vdst.db")? == b"", true)
  stats = check_sim_target_absent(stats, "fault.vacuum_zero.temp", ops, store_after, p".vdst.db.tmp")?
  Ok(stats)
}

proc check_vacuum_wide_schema(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let src = dir / "wide_src.db"
  if (src.exists() ?? false) { let _ = src.unlink() }
  {
    let db = sqlite.open(src, mode: .Create, busy_timeout: 0ms)?
    let _ = db.execute("PRAGMA page_size = 1024")?
    let _ = db.execute("PRAGMA user_version = 11")?
    var t = 0
    while t < 30 {
      let _ = db.execute(f"CREATE TABLE tab{t}(id INTEGER PRIMARY KEY, v TEXT)")?
      var r = 0
      while r < 3 {
        let params: List[OracleParam] = [r, f"t{t}-r{r}"]
        let _ = db.execute(f"INSERT INTO tab{t} VALUES(?, ?)", params)?
        r += 1
      }
      t += 1
    }
    var cols: List[Str] = []
    var c = 0
    while c < 120 {
      cols += [f"c{c} INTEGER"]
      c += 1
    }
    let column_text = cols.join(", ")
    let _ = db.execute("CREATE TABLE wide (" + column_text + ")")?
    let _ = db.execute("INSERT INTO wide(c0, c119) VALUES(1, 2)")?
    let _ = db.execute("DELETE FROM tab5 WHERE id = 0")?
    db.close()?
  }
  let sq_out = dir / "wide_sq.db"
  if (sq_out.exists() ?? false) { let _ = sq_out.unlink() }
  {
    let db = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let _ = db.execute(f"VACUUM INTO '{sq_out.display()}'")?
    db.close()?
  }
  let our_out = dir / "wide_ours.db"
  if (our_out.exists() ?? false) { let _ = our_out.unlink() }
  match backup.vacuum_into_file(src, our_out, limits(), 0) {
    Ok(_) => { stats = note_bool(stats, "wide.vacuum.ok", true, "ok", "ok") },
    Err(error) => { stats = note_bool(stats, "wide.vacuum.ok", false, "ok", error_text(error)) }
  }
  if (our_out.exists() ?? false) {
    let live = sqlite.open(src, mode: .ReadOnly, busy_timeout: 0ms)?
    let oracle = sqlite.open(sq_out, mode: .ReadOnly, busy_timeout: 0ms)?
    let ours = sqlite.open(our_out, mode: .ReadOnly, busy_timeout: 0ms)?
    stats = sqlite_integrity(stats, "wide.ours.integrity", ours)?
    stats = sqlite_integrity(stats, "wide.oracle.integrity", oracle)?
    let schema_oracle = sqlite_rows_to_key(oracle, "SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
    let schema_ours = sqlite_rows_to_key(ours, "SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
    stats = check_text(stats, "wide.schema_matches_sqlite", schema_oracle, schema_ours)
    let checks = ["SELECT id, v FROM tab0 ORDER BY id", "SELECT id, v FROM tab15 ORDER BY id", "SELECT id, v FROM tab29 ORDER BY id", "SELECT c0, c119 FROM wide ORDER BY c0"]
    for query in checks {
      let expected = sqlite_rows_to_key(live, query)?
      stats = check_text(stats, "wide.rows.oracle." + query, expected, sqlite_rows_to_key(oracle, query)?)
      stats = check_text(stats, "wide.rows.ours." + query, expected, sqlite_rows_to_key(ours, query)?)
    }
    let source_pages = sqlite_integer(live, "PRAGMA page_count")?
    let our_pages = sqlite_integer(ours, "PRAGMA page_count")?
    stats = check_bool(stats, "wide.ours.shrinks", our_pages <= source_pages, true)
    stats = check_int(stats, "wide.ours.freelist_zero", 0, sqlite_integer(ours, "PRAGMA freelist_count")?)
    stats = check_int(stats, "wide.ours.user_version", 11, sqlite_integer(ours, "PRAGMA user_version")?)
    stats = check_int(stats, "wide.ours.schema_cookie", sqlite_integer(live, "PRAGMA schema_version")? + 1, sqlite_integer(ours, "PRAGMA schema_version")?)
    live.close()?
    oracle.close()?
    ours.close()?
  }
  Ok(stats)
}
