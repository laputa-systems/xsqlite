##! Reference tests for WAL-mode file connections and VACUUM wiring against SQLite 3.54.1: opening and reading WAL databases created by SQLite, PRAGMA journal_mode switching between WAL and DELETE in both directions, engine writes and SQLite reads and writes on the same database, reader snapshot stability across the same process and across child processes, checkpoints in PASSIVE/FULL/RESTART/TRUNCATE modes and autocheckpoint, SQLite readers, writers and checkpointers over engine-written WAL files, VACUUM INTO through AST dispatch for file, read-only and memory connections, plain VACUUM compaction on file connections, fail-closed unsupported WAL and VACUUM forms, and a negative control.

use bytes
use sqlite
use src.api.engine as engine
use src.api.file as file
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
type Trial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type SqlFacts = {integrity: Str, page_count: Int, freelist: Int, schema_version: Int, count: Int, rows: Str}
type HeaderVersions = {read: Int, write: Int, change: Int, page_count: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, refusals: 0, negative_checks: 0)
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

proc check_bytes(stats: Stats, label: Str, expected: Bytes, actual: Bytes) -> Stats {
  if expected.hex() == actual.hex() {
    return note_bool(stats, label, true, "", "")
  }
  note_bool(stats, label, false, f"{expected.len()} bytes", f"{actual.len()} bytes")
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

proc sqlite_integer(sqlite_db: SqliteDb, sql: Str) -> Result[Int] {
  let rows = sqlite_query_rows(sqlite_db, sql, [])?
  if rows.len() == 0 or rows[0].len() == 0 {
    return Err(failure.DbError.Misuse(message: "SQLite integer query returned no rows"))
  }
  match rows[0][0] {
    value.SqlInt(number) => Ok(number),
    else => Err(failure.DbError.Misuse(message: "SQLite integer query returned a non-integer"))
  }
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

pure sqlite_core_message(message: Str) -> Str {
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
    return tail.byte_slice(offset: 0, length: sep ?? 0)
  }
  tail
}

proc error_text(error: failure.DbError) -> Str {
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

pure error_feature(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Unsupported {feature, ..} => feature,
    else => ""
  }
}

proc expect_db_error(stats_in: Stats, label: Str, error: failure.DbError, code: Int, message: Str) -> Stats {
  var stats = check_int(stats_in, label + ".code", code, failure.result_code(error).extended)
  stats = check_text(stats, label + ".message", message, error_text(error))
  stats
}

proc expect_unsupported(stats_in: Stats, label: Str, error: failure.DbError, feature: Str) -> Stats {
  var stats = check_text(stats_in, label + ".feature", feature, error_feature(error))
  stats = note_bool(stats, label + ".message_named", error_text(error).find(feature) != null or error_text(error).find("WAL") != null, feature, error_text(error))
  stats.refusals += 1
  stats
}

proc clean_db(path: Path) {
  for suffix in ["", "-journal", "-wal", "-shm"] {
    let target = path.parent() ?? p"."
    let side = target / (path.name() + suffix)
    if (side.exists() ?? false) {
      let _ = side.unlink()
    }
  }
}

proc sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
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

proc child_step(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let parsed = parse_one(sql)?
  var current = db
  var attempt = 0
  while attempt < 5000 {
    let call = file.step(current, parsed, params)
    current = call.database
    match call.result {
      Ok(value) => return Ok(Trial(db: current, result: Ok(value))),
      Err(error) => match error {
        failure.DbError.Busy {..} => {
          time.sleep(5ms)?
          attempt += 1
        },
        else => return Ok(Trial(db: current, result: Err(error)))
      }
    }
  }
  Ok(Trial(db: current, result: Err(failure.DbError.Busy(message: "busy retries exhausted"))))
}

proc must_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let trial = run_sql(db, sql, params)?
  match trial.result {
    Ok(step) => Ok(Trial(db: trial.db, result: Ok(step))),
    Err(error) => fail f"statement failed: {sql}: {error_text(error)}"
  }
}

proc must_engine(connection: conn.Connection, sql: Str, params: List[value.Value]) -> Result[conn.Connection] {
  let parsed = parse_one(sql)?
  let execution = engine.execute(connection, parsed, params)?
  Ok(execution.connection)
}

proc sqlite_open_rw(path: Path) -> Result[SqliteDb] {
  sqlite.open(path, mode: .ReadWrite, busy_timeout: 5000ms)
}

proc sqlite_open_ro(path: Path) -> Result[SqliteDb] {
  sqlite.open(path, mode: .ReadOnly, busy_timeout: 5000ms)
}

proc sqlite_facts(stats_in: Stats, label: Str, sqlite_db: SqliteDb) -> Result[Stats] {
  var stats = stats_in
  let rows = sqlite_query_rows(sqlite_db, "PRAGMA integrity_check", [])?
  var integrity = ""
  if rows.len() > 0 and rows[0].len() > 0 {
    integrity = value_text(rows[0][0])
  }
  stats = check_int(stats, label + ".integrity_rows", 1, rows.len())
  stats = check_text(stats, label + ".integrity", "ok", integrity)
  Ok(stats)
}

proc sqlite_summary(path: Path) -> Result[SqlFacts] {
  let db = sqlite_open_ro(path)?
  let integrity_rows = sqlite_query_rows(db, "PRAGMA integrity_check", [])?
  var integrity = ""
  if integrity_rows.len() > 0 and integrity_rows[0].len() > 0 {
    integrity = value_text(integrity_rows[0][0])
  }
  let count = sqlite_integer(db, "SELECT count(*) FROM t")?
  let page_count = sqlite_integer(db, "PRAGMA page_count")?
  let freelist = sqlite_integer(db, "PRAGMA freelist_count")?
  let schema_version = sqlite_integer(db, "PRAGMA schema_version")?
  let rows = sqlite_query_rows(db, "SELECT id, v FROM t ORDER BY id", [])?
  var row_parts: List[Str] = []
  for row in rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [value_text(cell)]
    }
    row_parts += [cells.join(":")]
  }
  let _ = db.close()?
  Ok(SqlFacts(integrity: integrity, page_count: page_count, freelist: freelist, schema_version: schema_version, count: count, rows: row_parts.join(";")))
}

proc header_versions(path: Path) -> Result[HeaderVersions] {
  let data = path.read_bytes()?
  let decoded = dbheader.decode(data[..100])?
  Ok(HeaderVersions(read: decoded.read_version, write: decoded.write_version, change: decoded.change_counter, page_count: decoded.page_count))
}

proc row_int(step: file.StepResult, row: Int, column: Int) -> Int {
  if row >= step.rows.len() or column >= step.rows[row].len() { return -999999 }
  match step.rows[row][column] {
    value.SqlInt(number) => number,
    else => -999999
  }
}

proc row_text(step: file.StepResult, row: Int, column: Int) -> Str {
  if row >= step.rows.len() or column >= step.rows[row].len() { return "<missing>" }
  value_text(step.rows[row][column])
}

proc sqlite_make_wal(path: Path, page_size: Int, row_count: Int) -> Result[Unit] {
  clean_db(path)
  let db = sqlite.open(path, mode: .Create, busy_timeout: 5000ms)?
  let _ = db.execute(f"PRAGMA page_size = {page_size}")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
  var id = 1
  while id <= row_count {
    let _ = db.execute("INSERT INTO t VALUES(?, ?)", params: [id, f"sqlite-{id}"])?
    id += 1
  }
  let _ = db.query("PRAGMA journal_mode = WAL")?
  let _ = db.close()?
  Ok(())
}

proc engine_make_wal(path: Path) -> Result[file.Database] {
  clean_db(path)
  var db = file.open(path, conn.OpenCreate, limits())?
  var trial = must_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(1, 'one'), (2, 'two'), (3, 'three')", [])?
  db = trial.db
  trial = must_sql(db, "PRAGMA journal_mode = WAL", [])?
  db = trial.db
  let mode_step = trial.result?
  if row_text(mode_step, 0, 0) != "wal" { fail "engine could not switch to WAL" }
  Ok(db)
}

proc copy_db_file(source: Path, target: Path) -> Result[Unit] {
  clean_db(target)
  let data = source.read_bytes()?
  target.write(data)?
  Ok(())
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

proc check_wal_roundtrip(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  for page_size in [512, 1024, 4096] {
    let tag = f"roundtrip_{page_size}"
    let path = dir / f"{tag}.db"
    sqlite_make_wal(path, page_size, 3)?
    let header = header_versions(path)?
    stats = check_int(stats, tag + ".sqlite_header.read", 2, header.read)
    stats = check_int(stats, tag + ".sqlite_header.write", 2, header.write)
    stats = check_bool(stats, tag + ".sqlite_wal_absent", sidecar(path, "-wal").exists() ?? true, false)
    var db = file.open(path, conn.OpenReadWrite, limits())?
    stats = check_bool(stats, tag + ".open.journal", db.connection.journal == transaction.WalJournal, true)
    let read_trial = must_sql(db, "SELECT id, v FROM t ORDER BY id", [])?
    db = read_trial.db
    stats = check_rows(stats, tag + ".read_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("sqlite-1"))], [value.SqlInt(2), value.SqlText(bytes.from_text("sqlite-2"))], [value.SqlInt(3), value.SqlText(bytes.from_text("sqlite-3"))]], read_trial.result?.rows)
    let mode_trial = must_sql(db, "PRAGMA journal_mode", [])?
    db = mode_trial.db
    let mode_step = mode_trial.result?
    stats = check_text(stats, tag + ".mode_read_text", "wal", row_text(mode_step, 0, 0))
    stats = check_text(stats, tag + ".mode_read_column", "journal_mode", if mode_step.columns.len() == 1 { mode_step.columns[0] } else { "<columns>" })
    let insert_trial = must_sql(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(4), value.SqlText(bytes.from_text("engine-4"))])?
    db = insert_trial.db
    stats = check_int(stats, tag + ".insert_changes", 1, insert_trial.result?.connection.changes)
    stats = check_bool(stats, tag + ".wal_created", sidecar(path, "-wal").exists() ?? false, true)
    stats = check_bool(stats, tag + ".shm_created", sidecar(path, "-shm").exists() ?? false, true)
    let integrity_trial = must_sql(db, "PRAGMA integrity_check", [])?
    db = integrity_trial.db
    let integrity_rows = integrity_trial.result?.rows
    stats = check_rows(stats, tag + ".engine_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity_rows)
    {
      let sq = sqlite_open_ro(path)?
      stats = sqlite_facts(stats, tag + ".sqlite", sq)?
      let mode_rows = sqlite_query_rows(sq, "PRAGMA journal_mode", [])?
      stats = check_rows(stats, tag + ".sqlite_mode", [[value.SqlText(bytes.from_text("wal"))]], mode_rows)
      let row_rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
      stats = check_int(stats, tag + ".sqlite_rows", 4, row_rows.len())
      let _ = sq.close()?
    }
    let create_trial = must_sql(db, "CREATE TABLE u(x TEXT)", [])?
    db = create_trial.db
    let u_insert = must_sql(db, "INSERT INTO u VALUES('wal-ddl')", [])?
    db = u_insert.db
    {
      let sq = sqlite_open_ro(path)?
      let schema_rows = sqlite_query_rows(sq, "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name", [])?
      stats = check_rows(stats, tag + ".sqlite_schema", [[value.SqlText(bytes.from_text("t"))], [value.SqlText(bytes.from_text("u"))]], schema_rows)
      let u_rows = sqlite_query_rows(sq, "SELECT x FROM u", [])?
      stats = check_rows(stats, tag + ".sqlite_ddl_rows", [[value.SqlText(bytes.from_text("wal-ddl"))]], u_rows)
      let sq_integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
      stats = check_rows(stats, tag + ".sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], sq_integrity)
      let _ = sq.close()?
    }
    let ro = file.open(path, conn.OpenReadOnly, limits())?
    stats = check_bool(stats, tag + ".ro.journal", ro.connection.journal == transaction.WalJournal, true)
    let ro_trial = must_sql(ro, "SELECT count(*) FROM t", [])?
    let ro_count = row_int(ro_trial.result?, 0, 0)
    stats = check_int(stats, tag + ".ro.count", 4, ro_count)
    let ro_write = run_sql(ro_trial.db, "INSERT INTO t VALUES(5, 'no')", [])?
    match ro_write.result {
      Ok(_) => { stats = note_bool(stats, tag + ".ro.write_refused", false, "error", "ok") },
      Err(error) => { stats = expect_db_error(stats, tag + ".ro.write", error, 8, "attempt to write a readonly database") }
    }
    let _ = file.close(ro_trial.db)?
    let _ = file.close(db)?
    let final_header = header_versions(path)?
    stats = check_int(stats, tag + ".final_header.read", 2, final_header.read)
    stats = check_int(stats, tag + ".final_header.write", 2, final_header.write)
    let _ = sqlite_summary(path)?
  }
  Ok(stats)
}

proc check_journal_mode_switches(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "switch.db"
  clean_db(path)
  var db = file.open(path, conn.OpenCreate, limits())?
  var trial = must_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(1, 'one'), (2, 'two'), (3, 'three')", [])?
  db = trial.db
  stats = check_bool(stats, "switch.initial_journal", db.connection.journal == transaction.DeleteJournal, true)
  let initial_mode = must_sql(db, "PRAGMA journal_mode", [])?
  db = initial_mode.db
  stats = check_text(stats, "switch.initial_mode", "delete", row_text(initial_mode.result?, 0, 0))
  let initial_header = header_versions(path)?
  stats = check_int(stats, "switch.initial_header.read", 1, initial_header.read)
  stats = check_int(stats, "switch.initial_header.write", 1, initial_header.write)
  let to_wal = must_sql(db, "PRAGMA journal_mode = WAL", [])?
  db = to_wal.db
  let to_wal_step = to_wal.result?
  stats = check_text(stats, "switch.to_wal.text", "wal", row_text(to_wal_step, 0, 0))
  stats = check_bool(stats, "switch.to_wal.journal", db.connection.journal == transaction.WalJournal, true)
  let wal_header = header_versions(path)?
  stats = check_int(stats, "switch.to_wal.header.read", 2, wal_header.read)
  stats = check_int(stats, "switch.to_wal.header.write", 2, wal_header.write)
  let mode_after_wal = must_sql(db, "PRAGMA journal_mode", [])?
  db = mode_after_wal.db
  stats = check_text(stats, "switch.mode_after_wal", "wal", row_text(mode_after_wal.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(4, 'four')", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(5, 'five')", [])?
  db = trial.db
  {
    let sq = sqlite_open_ro(path)?
    stats = stats
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "switch.sqlite_after_engine_wal", [[value.SqlInt(5)]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "switch.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let begin = must_sql(db, "BEGIN", [])?
  db = begin.db
  let tx1 = must_sql(db, "INSERT INTO t VALUES(6, 'six')", [])?
  db = tx1.db
  let tx2 = must_sql(db, "INSERT INTO t VALUES(7, 'seven')", [])?
  db = tx2.db
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "switch.sqlite_before_commit", [[value.SqlInt(5)]], rows)
    let _ = sq.close()?
  }
  let commit = must_sql(db, "COMMIT", [])?
  db = commit.db
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "switch.sqlite_after_commit", [[value.SqlInt(7)]], rows)
    let _ = sq.close()?
  }
  let back_to_delete = must_sql(db, "PRAGMA journal_mode = DELETE", [])?
  db = back_to_delete.db
  let back_step = back_to_delete.result?
  stats = check_text(stats, "switch.to_delete.text", "delete", row_text(back_step, 0, 0))
  stats = check_bool(stats, "switch.to_delete.journal", db.connection.journal == transaction.DeleteJournal, true)
  let delete_header = header_versions(path)?
  stats = check_int(stats, "switch.to_delete.header.read", 1, delete_header.read)
  stats = check_int(stats, "switch.to_delete.header.write", 1, delete_header.write)
  stats = check_bool(stats, "switch.to_delete.wal_absent", sidecar(path, "-wal").exists() ?? true, false)
  stats = check_bool(stats, "switch.to_delete.shm_absent", sidecar(path, "-shm").exists() ?? true, false)
  stats = check_bool(stats, "switch.to_delete.journal_absent", sidecar(path, "-journal").exists() ?? true, false)
  let mode_after_delete = must_sql(db, "PRAGMA journal_mode", [])?
  db = mode_after_delete.db
  stats = check_text(stats, "switch.mode_after_delete", "delete", row_text(mode_after_delete.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(8, 'eight')", [])?
  db = trial.db
  stats = check_bool(stats, "switch.delete.journal_absent", sidecar(path, "-journal").exists() ?? true, false)
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "switch.sqlite_after_delete_insert", [[value.SqlInt(8)]], rows)
    let mode = sqlite_query_rows(sq, "PRAGMA journal_mode", [])?
    stats = check_rows(stats, "switch.sqlite_delete_mode", [[value.SqlText(bytes.from_text("delete"))]], mode)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "switch.sqlite_delete_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let to_wal_again = must_sql(db, "PRAGMA journal_mode = WAL", [])?
  db = to_wal_again.db
  stats = check_text(stats, "switch.to_wal_again.text", "wal", row_text(to_wal_again.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(9, 'nine')", [])?
  db = trial.db
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "switch.sqlite_after_second_wal", [[value.SqlInt(9)]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "switch.sqlite_second_wal_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  Ok(stats)
}

proc file_size(path: Path) -> Result[Int] {
  let present = path.exists() ?? false
  if !present { return Ok(0) }
  let data = path.read_bytes()?
  Ok(data.len())
}

proc check_fresh_wal_switch(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let nonexistent = dir / "fresh_nonexistent.db"
  clean_db(nonexistent)
  stats = check_bool(stats, "fresh.nonexistent.path_absent", nonexistent.exists() ?? true, false)
  var db = file.open(nonexistent, conn.OpenCreate, limits())?
  stats = check_int(stats, "fresh.nonexistent.size_before", 0, file_size(nonexistent)?)
  let to_wal = must_sql(db, "PRAGMA journal_mode = WAL", [])?
  db = to_wal.db
  let to_wal_step = to_wal.result?
  stats = check_text(stats, "fresh.nonexistent.text", "wal", row_text(to_wal_step, 0, 0))
  stats = check_text(stats, "fresh.nonexistent.columns", "journal_mode", if to_wal_step.columns.len() == 1 { to_wal_step.columns[0] } else { "<columns>" })
  stats = check_bool(stats, "fresh.nonexistent.journal", db.connection.journal == transaction.WalJournal, true)
  let written_size = file_size(nonexistent)?
  stats = check_bool(stats, "fresh.nonexistent.size_at_least_page", written_size >= 4096, true)
  let written_header = header_versions(nonexistent)?
  stats = check_int(stats, "fresh.nonexistent.header.read", 2, written_header.read)
  stats = check_int(stats, "fresh.nonexistent.header.write", 2, written_header.write)
  stats = check_int(stats, "fresh.nonexistent.header.pages", 1, written_header.page_count)
  {
    let sq = sqlite_open_ro(nonexistent)?
    stats = sqlite_facts(stats, "fresh.nonexistent.sqlite", sq)?
    let mode_rows = sqlite_query_rows(sq, "PRAGMA journal_mode", [])?
    stats = check_rows(stats, "fresh.nonexistent.sqlite_mode", [[value.SqlText(bytes.from_text("wal"))]], mode_rows)
    let _ = sq.close()?
  }
  let mode_after = must_sql(db, "PRAGMA journal_mode", [])?
  db = mode_after.db
  stats = check_text(stats, "fresh.nonexistent.mode_after", "wal", row_text(mode_after.result?, 0, 0))
  var trial = must_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(1, 'one')", [])?
  db = trial.db
  trial = must_sql(db, "SELECT id, v FROM t ORDER BY id", [])?
  db = trial.db
  stats = check_rows(stats, "fresh.nonexistent.select", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], trial.result?.rows)
  let mode_after_ddl = must_sql(db, "PRAGMA journal_mode", [])?
  db = mode_after_ddl.db
  stats = check_text(stats, "fresh.nonexistent.mode_after_ddl", "wal", row_text(mode_after_ddl.result?, 0, 0))
  {
    let sq = sqlite_open_ro(nonexistent)?
    let rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
    stats = check_rows(stats, "fresh.nonexistent.sqlite_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "fresh.nonexistent.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  let closed = sqlite_summary(nonexistent)?
  stats = check_text(stats, "fresh.nonexistent.closed_integrity", "ok", closed.integrity)
  stats = check_int(stats, "fresh.nonexistent.closed_count", 1, closed.count)

  let zero_file = dir / "fresh_zero_length.db"
  clean_db(zero_file)
  zero_file.write(b"")?
  stats = check_int(stats, "fresh.zero_length.size_before", 0, file_size(zero_file)?)
  var zero_db = file.open(zero_file, conn.OpenReadWrite, limits())?
  let zero_wal = must_sql(zero_db, "PRAGMA journal_mode = WAL", [])?
  zero_db = zero_wal.db
  let zero_step = zero_wal.result?
  stats = check_text(stats, "fresh.zero_length.text", "wal", row_text(zero_step, 0, 0))
  stats = check_bool(stats, "fresh.zero_length.journal", zero_db.connection.journal == transaction.WalJournal, true)
  stats = check_bool(stats, "fresh.zero_length.size_at_least_page", file_size(zero_file)? >= 4096, true)
  let zero_header = header_versions(zero_file)?
  stats = check_int(stats, "fresh.zero_length.header.read", 2, zero_header.read)
  stats = check_int(stats, "fresh.zero_length.header.write", 2, zero_header.write)
  {
    let sq = sqlite_open_ro(zero_file)?
    stats = sqlite_facts(stats, "fresh.zero_length.sqlite", sq)?
    let _ = sq.close()?
  }
  let zero_trial = must_sql(zero_db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  zero_db = zero_trial.db
  let zero_insert = must_sql(zero_db, "INSERT INTO t VALUES(1, 'one')", [])?
  zero_db = zero_insert.db
  let zero_select = must_sql(zero_db, "SELECT id, v FROM t ORDER BY id", [])?
  zero_db = zero_select.db
  stats = check_rows(stats, "fresh.zero_length.select", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], zero_select.result?.rows)
  let zero_mode = must_sql(zero_db, "PRAGMA journal_mode", [])?
  zero_db = zero_mode.db
  stats = check_text(stats, "fresh.zero_length.mode_after", "wal", row_text(zero_mode.result?, 0, 0))
  {
    let sq = sqlite_open_ro(zero_file)?
    let rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
    stats = check_rows(stats, "fresh.zero_length.sqlite_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], rows)
    let _ = sq.close()?
  }
  let _ = file.close(zero_db)?

  let sized_file = dir / "fresh_page_size.db"
  clean_db(sized_file)
  var sized_db = file.open(sized_file, conn.OpenCreate, limits())?
  let sized_refusal = run_sql(sized_db, "PRAGMA page_size = 1024", [])?
  sized_db = sized_refusal.db
  match sized_refusal.result {
    Ok(_) => { stats = note_bool(stats, "fresh.page_size.refused", false, "error", "ok") },
    Err(error) => {
      stats = check_text(stats, "fresh.page_size.feature", "PRAGMA page_size", error_feature(error))
      stats = note_bool(stats, "fresh.page_size.message_named", error_text(error).find("page_size") != null, "page_size", error_text(error))
      stats.refusals += 1
    }
  }
  stats = check_bool(stats, "fresh.page_size.journal_unchanged", sized_db.connection.journal == transaction.DeleteJournal, true)
  stats = check_int(stats, "fresh.page_size.file_still_empty", 0, file_size(sized_file)?)
  let sized_fk = must_sql(sized_db, "PRAGMA foreign_keys = ON", [])?
  sized_db = sized_fk.db
  let sized_busy = must_sql(sized_db, "PRAGMA busy_timeout = 5000", [])?
  sized_db = sized_busy.db
  let sized_wal = must_sql(sized_db, "PRAGMA journal_mode = WAL", [])?
  sized_db = sized_wal.db
  let sized_step = sized_wal.result?
  stats = check_text(stats, "fresh.page_size.text", "wal", row_text(sized_step, 0, 0))
  stats = check_bool(stats, "fresh.page_size.journal", sized_db.connection.journal == transaction.WalJournal, true)
  stats = check_bool(stats, "fresh.page_size.size_at_least_page", file_size(sized_file)? >= 4096, true)
  let sized_header = header_versions(sized_file)?
  stats = check_int(stats, "fresh.page_size.header.read", 2, sized_header.read)
  stats = check_int(stats, "fresh.page_size.header.write", 2, sized_header.write)
  {
    let sq = sqlite_open_ro(sized_file)?
    stats = sqlite_facts(stats, "fresh.page_size.sqlite", sq)?
    let _ = sq.close()?
  }
  let sized_create = must_sql(sized_db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  sized_db = sized_create.db
  let sized_insert = must_sql(sized_db, "INSERT INTO t VALUES(1, 'one')", [])?
  sized_db = sized_insert.db
  let sized_select = must_sql(sized_db, "SELECT id, v FROM t ORDER BY id", [])?
  sized_db = sized_select.db
  stats = check_rows(stats, "fresh.page_size.select", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], sized_select.result?.rows)
  let sized_mode = must_sql(sized_db, "PRAGMA journal_mode", [])?
  sized_db = sized_mode.db
  stats = check_text(stats, "fresh.page_size.mode_after", "wal", row_text(sized_mode.result?, 0, 0))
  {
    let sq = sqlite_open_ro(sized_file)?
    let rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
    stats = check_rows(stats, "fresh.page_size.sqlite_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], rows)
    let _ = sq.close()?
  }
  let _ = file.close(sized_db)?

  let ro_file = dir / "fresh_zero_length_ro.db"
  clean_db(ro_file)
  ro_file.write(b"")?
  let ro = file.open(ro_file, conn.OpenReadOnly, limits())?
  let ro_trial = run_sql(ro, "PRAGMA journal_mode = WAL", [])?
  match ro_trial.result {
    Ok(_) => { stats = note_bool(stats, "fresh.readonly.refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "fresh.readonly", error, 8, "attempt to write a readonly database") }
  }
  let ro_mode = must_sql(ro_trial.db, "PRAGMA journal_mode", [])?
  stats = check_text(stats, "fresh.readonly.mode_after", "delete", row_text(ro_mode.result?, 0, 0))
  stats = check_int(stats, "fresh.readonly.file_unchanged", 0, file_size(ro_file)?)
  let _ = file.close(ro_mode.db)?
  Ok(stats)
}

proc check_checkpoints(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "checkpoints.db"
  var db = engine_make_wal(path)?
  var trial = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = trial.db
  let off_step = trial.result?
  stats = check_int(stats, "checkpoint.autocheckpoint_off", 0, row_int(off_step, 0, 0))
  let insert = must_sql(db, "INSERT INTO t VALUES(4, 'four')", [])?
  db = insert.db
  let passive = must_sql(db, "PRAGMA wal_checkpoint(PASSIVE)", [])?
  db = passive.db
  let passive_step = passive.result?
  stats = check_text(stats, "checkpoint.columns", "busy,log,checkpointed", passive_step.columns.join(","))
  stats = check_int(stats, "checkpoint.passive.rows", 1, passive_step.rows.len())
  stats = check_int(stats, "checkpoint.passive.busy", 0, row_int(passive_step, 0, 0))
  let passive_log = row_int(passive_step, 0, 1)
  stats = check_bool(stats, "checkpoint.passive.log_positive", passive_log > 0, true)
  stats = check_int(stats, "checkpoint.passive.checkpointed", passive_log, row_int(passive_step, 0, 2))
  let insert2 = must_sql(db, "INSERT INTO t VALUES(5, 'five')", [])?
  db = insert2.db
  let full = must_sql(db, "PRAGMA wal_checkpoint(FULL)", [])?
  db = full.db
  let full_step = full.result?
  stats = check_int(stats, "checkpoint.full.busy", 0, row_int(full_step, 0, 0))
  let full_log = row_int(full_step, 0, 1)
  stats = check_bool(stats, "checkpoint.full.log_advances", full_log > passive_log, true)
  stats = check_int(stats, "checkpoint.full.checkpointed", full_log, row_int(full_step, 0, 2))
  let insert3 = must_sql(db, "INSERT INTO t VALUES(6, 'six')", [])?
  db = insert3.db
  let restart = must_sql(db, "PRAGMA wal_checkpoint(RESTART)", [])?
  db = restart.db
  let restart_step = restart.result?
  stats = check_int(stats, "checkpoint.restart.busy", 0, row_int(restart_step, 0, 0))
  let restart_log = row_int(restart_step, 0, 1)
  stats = check_bool(stats, "checkpoint.restart.log_advances", restart_log > full_log, true)
  stats = check_int(stats, "checkpoint.restart.checkpointed", restart_log, row_int(restart_step, 0, 2))
  let insert4 = must_sql(db, "INSERT INTO t VALUES(7, 'seven')", [])?
  db = insert4.db
  let truncate = must_sql(db, "PRAGMA wal_checkpoint(TRUNCATE)", [])?
  db = truncate.db
  let truncate_step = truncate.result?
  stats = check_int(stats, "checkpoint.truncate.busy", 0, row_int(truncate_step, 0, 0))
  stats = check_int(stats, "checkpoint.truncate.log", 0, row_int(truncate_step, 0, 1))
  stats = check_int(stats, "checkpoint.truncate.checkpointed", 0, row_int(truncate_step, 0, 2))
  let wal_data = sidecar(path, "-wal").read_bytes()?
  stats = check_int(stats, "checkpoint.truncate.wal_bytes", 0, wal_data.len())
  let unknown = must_sql(db, "PRAGMA wal_checkpoint(XYZ)", [])?
  db = unknown.db
  let unknown_step = unknown.result?
  stats = check_int(stats, "checkpoint.unknown.busy", 0, row_int(unknown_step, 0, 0))
  stats = check_bool(stats, "checkpoint.unknown.log_nonnegative", row_int(unknown_step, 0, 1) >= 0, true)
  let insert5 = must_sql(db, "INSERT INTO t VALUES(8, 'eight')", [])?
  db = insert5.db
  {
    let sq = sqlite_open_ro(path)?
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "checkpoint.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "checkpoint.sqlite_count", [[value.SqlInt(8)]], count)
    let _ = sq.close()?
  }
  let integrity_trial = must_sql(db, "PRAGMA integrity_check", [])?
  db = integrity_trial.db
  stats = check_rows(stats, "checkpoint.engine_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity_trial.result?.rows)
  let _ = file.close(db)?
  let rollback_path = dir / "checkpoint_rollback.db"
  clean_db(rollback_path)
  var rdb = file.open(rollback_path, conn.OpenCreate, limits())?
  let rcreate = must_sql(rdb, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  rdb = rcreate.db
  let rwc = must_sql(rdb, "PRAGMA wal_checkpoint(FULL)", [])?
  rdb = rwc.db
  let rwc_step = rwc.result?
  stats = check_int(stats, "checkpoint.rollback.busy", 0, row_int(rwc_step, 0, 0))
  stats = check_int(stats, "checkpoint.rollback.log", -1, row_int(rwc_step, 0, 1))
  stats = check_int(stats, "checkpoint.rollback.checkpointed", -1, row_int(rwc_step, 0, 2))
  let _ = file.close(rdb)?
  Ok(stats)
}

proc check_autocheckpoint(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "autocheckpoint.db"
  clean_db(path)
  var db = file.open(path, conn.OpenCreate, limits())?
  var trial = must_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(1, 'one'), (2, 'two'), (3, 'three')", [])?
  db = trial.db
  trial = must_sql(db, "PRAGMA journal_mode = WAL", [])?
  db = trial.db
  let default_setting = must_sql(db, "PRAGMA wal_autocheckpoint", [])?
  db = default_setting.db
  stats = check_int(stats, "autocheckpoint.default", 1000, row_int(default_setting.result?, 0, 0))
  let off = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = off.db
  stats = check_int(stats, "autocheckpoint.set_off", 0, row_int(off.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(4, 'four')", [])?
  db = trial.db
  let before_copy = dir / "autocheckpoint_before.db"
  copy_db_file(path, before_copy)?
  {
    let sq = sqlite_open_ro(before_copy)?
    let all = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "autocheckpoint.before.integrity", [[value.SqlText(bytes.from_text("ok"))]], all)
    let count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "autocheckpoint.before.count_unbackfilled", [[value.SqlInt(3)]], count)
    let _ = sq.close()?
  }
  let passive = must_sql(db, "PRAGMA wal_checkpoint(PASSIVE)", [])?
  db = passive.db
  let after_copy = dir / "autocheckpoint_after.db"
  copy_db_file(path, after_copy)?
  {
    let sq = sqlite_open_ro(after_copy)?
    let all = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "autocheckpoint.after.integrity", [[value.SqlText(bytes.from_text("ok"))]], all)
    let count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "autocheckpoint.after.count_backfilled", [[value.SqlInt(4)]], count)
    let _ = sq.close()?
  }
  let on = must_sql(db, "PRAGMA wal_autocheckpoint = 1", [])?
  db = on.db
  stats = check_int(stats, "autocheckpoint.set_one", 1, row_int(on.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(5, 'five')", [])?
  db = trial.db
  stats = check_bool(stats, "autocheckpoint.wal_present", sidecar(path, "-wal").exists() ?? false, true)
  let auto_copy = dir / "autocheckpoint_auto.db"
  copy_db_file(path, auto_copy)?
  {
    let sq = sqlite_open_ro(auto_copy)?
    let all = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "autocheckpoint.auto.integrity", [[value.SqlText(bytes.from_text("ok"))]], all)
    let count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "autocheckpoint.auto.count_backfilled", [[value.SqlInt(5)]], count)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  Ok(stats)
}

proc check_reader_snapshots(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "snapshots.db"
  var db = engine_make_wal(path)?
  var trial = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = trial.db
  let begin = must_sql(db, "BEGIN", [])?
  db = begin.db
  let first = must_sql(db, "SELECT count(*) FROM t", [])?
  db = first.db
  stats = check_int(stats, "snapshot.tx.first", 3, row_int(first.result?, 0, 0))
  {
    let sq = sqlite_open_rw(path)?
    let _ = sq.execute("INSERT INTO t VALUES(4, 'sqlite-four')")?
    let _ = sq.close()?
  }
  let second = must_sql(db, "SELECT count(*) FROM t", [])?
  db = second.db
  stats = check_int(stats, "snapshot.tx.stable_across_sqlite_write", 3, row_int(second.result?, 0, 0))
  let rollback = must_sql(db, "ROLLBACK", [])?
  db = rollback.db
  let third = must_sql(db, "SELECT count(*) FROM t", [])?
  db = third.db
  stats = check_int(stats, "snapshot.after_rollback", 4, row_int(third.result?, 0, 0))
  let begin2 = must_sql(db, "BEGIN", [])?
  db = begin2.db
  let read2 = must_sql(db, "SELECT count(*) FROM t", [])?
  db = read2.db
  stats = check_int(stats, "snapshot.tx2.first", 4, row_int(read2.result?, 0, 0))
  {
    let sq = sqlite_open_rw(path)?
    let _ = sq.execute("INSERT INTO t VALUES(5, 'sqlite-five')")?
    let _ = sq.close()?
  }
  let read3 = must_sql(db, "SELECT count(*) FROM t", [])?
  db = read3.db
  stats = check_int(stats, "snapshot.tx2.stable", 4, row_int(read3.result?, 0, 0))
  let write_stale = must_sql(db, "INSERT INTO t VALUES(6, 'engine-six')", [])?
  db = write_stale.db
  let commit_stale = run_sql(db, "COMMIT", [])?
  db = commit_stale.db
  match commit_stale.result {
    Ok(_) => { stats = note_bool(stats, "snapshot.stale_commit_refused", false, "error", "ok") },
    Err(error) => {
      stats = check_int(stats, "snapshot.stale_commit.code", 517, failure.result_code(error).extended)
      stats = check_bool(stats, "snapshot.stale_commit.message", error_text(error).find("snapshot base") != null, true)
    }
  }
  let rollback_stale = must_sql(db, "ROLLBACK", [])?
  db = rollback_stale.db
  let after_stale = must_sql(db, "SELECT count(*) FROM t", [])?
  db = after_stale.db
  stats = check_int(stats, "snapshot.after_stale_rollback", 5, row_int(after_stale.result?, 0, 0))
  let row6 = must_sql(db, "SELECT count(*) FROM t WHERE id = 6", [])?
  db = row6.db
  stats = check_int(stats, "snapshot.stale_row_absent", 0, row_int(row6.result?, 0, 0))
  let begin3 = must_sql(db, "BEGIN", [])?
  db = begin3.db
  let tx_a = must_sql(db, "INSERT INTO t VALUES(6, 'engine-six')", [])?
  db = tx_a.db
  let tx_b = must_sql(db, "INSERT INTO t VALUES(7, 'engine-seven')", [])?
  db = tx_b.db
  let commit3 = must_sql(db, "COMMIT", [])?
  db = commit3.db
  let final_count = must_sql(db, "SELECT count(*) FROM t", [])?
  db = final_count.db
  stats = check_int(stats, "snapshot.tx3.count", 7, row_int(final_count.result?, 0, 0))
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "snapshot.sqlite_final_count", [[value.SqlInt(7)]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "snapshot.sqlite_final_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  Ok(stats)
}

proc check_wal_recovery(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "recovery.db"
  var db = engine_make_wal(path)?
  var trial = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(4, 'four')", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(5, 'five')", [])?
  db = trial.db
  let _ = file.close(db)?
  let wal_path = sidecar(path, "-wal")
  let shm_path = sidecar(path, "-shm")
  stats = check_bool(stats, "recovery.wal_present", wal_path.exists() ?? false, true)
  let db_only = dir / "recovery_db_only.db"
  copy_db_file(path, db_only)?
  {
    let sq = sqlite_open_ro(db_only)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "recovery.db_file_stale", [[value.SqlInt(3)]], rows)
    let _ = sq.close()?
  }
  if (shm_path.exists() ?? false) { let _ = shm_path.unlink() }
  var db2 = file.open(path, conn.OpenReadWrite, limits())?
  let count = must_sql(db2, "SELECT count(*) FROM t", [])?
  db2 = count.db
  stats = check_int(stats, "recovery.missing_shm_count", 5, row_int(count.result?, 0, 0))
  let rows = must_sql(db2, "SELECT id, v FROM t ORDER BY id", [])?
  db2 = rows.db
  stats = check_int(stats, "recovery.missing_shm_rows", 5, rows.result?.rows.len())
  let _ = file.close(db2)?
  let shm_data = shm_path.read_bytes()?
  let dirty_prefix = bytes.from_ints([7, 6, 5, 4, 3, 2, 1, 0])?
  shm_path.write(bytes.concat([dirty_prefix, shm_data[8..]]))?
  var db3 = file.open(path, conn.OpenReadWrite, limits())?
  let count2 = must_sql(db3, "SELECT count(*) FROM t", [])?
  db3 = count2.db
  stats = check_int(stats, "recovery.dirty_shm_count", 5, row_int(count2.result?, 0, 0))
  trial = must_sql(db3, "INSERT INTO t VALUES(6, 'six')", [])?
  db3 = trial.db
  let ckpt = must_sql(db3, "PRAGMA wal_checkpoint(PASSIVE)", [])?
  db3 = ckpt.db
  stats = check_int(stats, "recovery.checkpoint_busy", 0, row_int(ckpt.result?, 0, 0))
  let _ = file.close(db3)?
  let shm_data2 = shm_path.read_bytes()?
  let dirty_prefix2 = bytes.from_ints([1, 2, 3, 4, 5, 6, 7, 8])?
  shm_path.write(bytes.concat([dirty_prefix2, shm_data2[8..]]))?
  var db4 = file.open(path, conn.OpenReadWrite, limits())?
  let ckpt2 = must_sql(db4, "PRAGMA wal_checkpoint(RESTART)", [])?
  db4 = ckpt2.db
  stats = check_int(stats, "recovery.checkpoint_dirty_shm_busy", 0, row_int(ckpt2.result?, 0, 0))
  {
    let sq = sqlite_open_ro(path)?
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "recovery.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let sql_count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "recovery.sqlite_count", [[value.SqlInt(6)]], sql_count)
    let _ = sq.close()?
  }
  let _ = file.close(db4)?
  Ok(stats)
}

proc check_vacuum_wiring(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  var memory = engine.open_memory(conn.OpenCreate, limits())?
  memory = must_engine(memory, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  memory = must_engine(memory, "INSERT INTO t VALUES(1, 'one'), (2, 'two')", [])?
  let mem_target = dir / "memory_vacuum_into.db"
  clean_db(mem_target)
  let parsed_param = parse_one("VACUUM INTO ?")?
  let mem_vacuum = engine.execute(memory, parsed_param, [value.SqlText(bytes.from_text(mem_target.display()))])
  match mem_vacuum {
    Ok(execution) => {
      stats = check_int(stats, "vacuum.memory_into.columns", 0, execution.cursor.columns.len())
    },
    Err(error) => { stats = note_bool(stats, "vacuum.memory_into.ok", false, "ok", error_text(error)) }
  }
  let mem_after = must_engine(memory, "SELECT count(*) FROM t", [])?
  let mem_rows = must_engine(mem_after, "SELECT id, v FROM t ORDER BY id", [])?
  let mem_check_parsed = parse_one("SELECT count(*) FROM t")?
  let mem_count = engine.execute(mem_rows, mem_check_parsed, [])?
  var mem_count_rows: List[List[value.Value]] = []
  for row in mem_count.cursor.rows {
    mem_count_rows += [row]
  }
  stats = check_rows(stats, "vacuum.memory_source_unchanged", [[value.SqlInt(2)]], mem_count_rows)
  {
    let sq = sqlite_open_ro(mem_target)?
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "vacuum.memory_target_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
    stats = check_rows(stats, "vacuum.memory_target_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))], [value.SqlInt(2), value.SqlText(bytes.from_text("two"))]], rows)
    let _ = sq.close()?
  }
  let mem_literal_target = dir / "memory_vacuum_literal.db"
  clean_db(mem_literal_target)
  let mem_literal = engine.execute(memory, parse_one(f"VACUUM INTO '{mem_literal_target.display()}'")?, [])
  match mem_literal {
    Ok(_) => { stats = check_bool(stats, "vacuum.memory_literal", mem_literal_target.exists() ?? false, true) },
    Err(error) => { stats = note_bool(stats, "vacuum.memory_literal", false, "ok", error_text(error)) }
  }
  let existing_attempt = engine.execute(memory, parsed_param, [value.SqlText(bytes.from_text(mem_target.display()))])
  match existing_attempt {
    Ok(_) => { stats = note_bool(stats, "vacuum.memory_existing_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.memory_existing", error, 1, "output file already exists") }
  }
  let non_text_attempt = engine.execute(memory, parse_one("VACUUM INTO 123")?, [])
  match non_text_attempt {
    Ok(_) => { stats = note_bool(stats, "vacuum.memory_non_text_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.memory_non_text", error, 1, "non-text filename") }
  }
  let tx_memory = must_engine(memory, "BEGIN", [])?
  let tx_target = dir / "memory_vacuum_tx.db"
  clean_db(tx_target)
  let tx_attempt = engine.execute(tx_memory, parsed_param, [value.SqlText(bytes.from_text(tx_target.display()))])
  match tx_attempt {
    Ok(_) => { stats = note_bool(stats, "vacuum.memory_tx_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.memory_tx", error, 1, "cannot VACUUM from within a transaction") }
  }
  stats = check_bool(stats, "vacuum.memory_tx_no_target", tx_target.exists() ?? true, false)
  let memory_plain = engine.execute(memory, parse_one("VACUUM")?, [])
  match memory_plain {
    Ok(_) => { stats = note_bool(stats, "vacuum.memory_plain_refused", false, "error", "ok") },
    Err(error) => { stats = expect_unsupported(stats, "vacuum.memory_plain", error, "VACUUM") }
  }
  let file_plain_source = dir / "vacuum_plain.db"
  clean_db(file_plain_source)
  var db = file.open(file_plain_source, conn.OpenCreate, limits())?
  var trial = must_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = trial.db
  var row = 1
  while row <= 120 {
    let payload = f"payload-{row}-" + ("x".repeat(200) ?? "")
    let inserted = must_sql(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(row), value.SqlText(bytes.from_text(payload))])?
    db = inserted.db
    row += 1
  }
  trial = must_sql(db, "DELETE FROM t WHERE id > 12", [])?
  db = trial.db
  let before = sqlite_summary(file_plain_source)?
  stats = check_text(stats, "vacuum.plain.before_integrity", "ok", before.integrity)
  stats = check_bool(stats, "vacuum.plain.before_freelist_positive", before.freelist > 0, true)
  let vacuum_plain = must_sql(db, "VACUUM", [])?
  db = vacuum_plain.db
  let after = sqlite_summary(file_plain_source)?
  stats = check_text(stats, "vacuum.plain.after_integrity", "ok", after.integrity)
  stats = check_int(stats, "vacuum.plain.after_count", 12, after.count)
  stats = check_text(stats, "vacuum.plain.rows_preserved", before.rows, after.rows)
  stats = check_int(stats, "vacuum.plain.freelist_zero", 0, after.freelist)
  stats = check_bool(stats, "vacuum.plain.page_count_not_grown", after.page_count <= before.page_count, true)
  stats = check_int(stats, "vacuum.plain.schema_cookie_bumped", before.schema_version + 1, after.schema_version)
  let after_select = must_sql(db, "SELECT count(*) FROM t", [])?
  db = after_select.db
  stats = check_int(stats, "vacuum.plain.engine_select", 12, row_int(after_select.result?, 0, 0))
  let after_insert = must_sql(db, "INSERT INTO t VALUES(13, 'thirteen')", [])?
  db = after_insert.db
  {
    let sq = sqlite_open_ro(file_plain_source)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "vacuum.plain.sqlite_after_insert", [[value.SqlInt(13)]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "vacuum.plain.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  let plain_ro = file.open(file_plain_source, conn.OpenReadOnly, limits())?
  let ro_vacuum = run_sql(plain_ro, "VACUUM", [])?
  match ro_vacuum.result {
    Ok(_) => { stats = note_bool(stats, "vacuum.plain.readonly_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.plain.readonly", error, 8, "attempt to write a readonly database") }
  }
  let _ = file.close(ro_vacuum.db)?
  let tx_source = file.open(file_plain_source, conn.OpenReadWrite, limits())?
  let tx_begin = must_sql(tx_source, "BEGIN", [])?
  let tx_vacuum = run_sql(tx_begin.db, "VACUUM", [])?
  match tx_vacuum.result {
    Ok(_) => { stats = note_bool(stats, "vacuum.plain.tx_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "vacuum.plain.tx", error, 1, "cannot VACUUM from within a transaction") }
  }
  let tx_rb = must_sql(tx_vacuum.db, "ROLLBACK", [])?
  let _ = file.close(tx_rb.db)?
  let wal_source = dir / "vacuum_wal.db"
  var wal_db = engine_make_wal(wal_source)?
  let wal_target = dir / "vacuum_wal_into.db"
  clean_db(wal_target)
  let wal_before_db = wal_source.read_bytes()?
  let wal_before_side = sidecar(wal_source, "-wal").read_bytes()?
  let wal_into = run_sql(wal_db, f"VACUUM INTO '{wal_target.display()}'", [])?
  wal_db = wal_into.db
  match wal_into.result {
    Ok(_) => { stats = note_bool(stats, "vacuum.wal_into_refused", false, "error", "ok") },
    Err(error) => { stats = expect_unsupported(stats, "vacuum.wal_into", error, "WAL mode") }
  }
  stats = check_bool(stats, "vacuum.wal_into_no_target", wal_target.exists() ?? true, false)
  let wal_plain = run_sql(wal_db, "VACUUM", [])?
  wal_db = wal_plain.db
  match wal_plain.result {
    Ok(_) => { stats = note_bool(stats, "vacuum.wal_plain_refused", false, "error", "ok") },
    Err(error) => { stats = expect_unsupported(stats, "vacuum.wal_plain", error, "WAL mode") }
  }
  stats = check_bytes(stats, "vacuum.wal_plain.db_unchanged", wal_before_db, wal_source.read_bytes()?)
  stats = check_bytes(stats, "vacuum.wal_plain.wal_unchanged", wal_before_side, sidecar(wal_source, "-wal").read_bytes()?)
  let wal_integrity = must_sql(wal_db, "PRAGMA integrity_check", [])?
  wal_db = wal_integrity.db
  stats = check_rows(stats, "vacuum.wal.integrity", [[value.SqlText(bytes.from_text("ok"))]], wal_integrity.result?.rows)
  let schema_vacuum = run_sql(wal_db, "VACUUM temp", [])?
  wal_db = schema_vacuum.db
  match schema_vacuum.result {
    Ok(_) => { stats = note_bool(stats, "vacuum.schema_refused", false, "error", "ok") },
    Err(error) => { stats = expect_unsupported(stats, "vacuum.schema", error, "VACUUM schema") }
  }
  let _ = file.close(wal_db)?
  let ro_source = dir / "vacuum_into_source.db"
  clean_db(ro_source)
  var sdb = file.open(ro_source, conn.OpenCreate, limits())?
  let sc = must_sql(sdb, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  sdb = sc.db
  let si = must_sql(sdb, "INSERT INTO t VALUES(1, 'one'), (2, 'two')", [])?
  sdb = si.db
  let _ = file.close(sdb)?
  let ro_source_bytes = ro_source.read_bytes()?
  let ro_source_conn = file.open(ro_source, conn.OpenReadOnly, limits())?
  let ro_target = dir / "vacuum_into_readonly.db"
  clean_db(ro_target)
  let ro_into = must_sql(ro_source_conn, f"VACUUM INTO '{ro_target.display()}'", [])?
  stats = check_bool(stats, "vacuum.readonly_into.target_exists", ro_target.exists() ?? false, true)
  let _ = file.close(ro_into.db)?
  stats = check_bytes(stats, "vacuum.readonly_into.source_unchanged", ro_source_bytes, ro_source.read_bytes()?)
  {
    let sq = sqlite_open_ro(ro_target)?
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "vacuum.readonly_into.integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let rows = sqlite_query_rows(sq, "SELECT id, v FROM t ORDER BY id", [])?
    stats = check_rows(stats, "vacuum.readonly_into.rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))], [value.SqlInt(2), value.SqlText(bytes.from_text("two"))]], rows)
    let _ = sq.close()?
  }
  Ok(stats)
}

proc check_unsupported(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "unsupported.db"
  var db = engine_make_wal(path)?
  let before_header = header_versions(path)?
  for mode in ["TRUNCATE", "PERSIST", "OFF", "MEMORY"] {
    let attempted = run_sql(db, f"PRAGMA journal_mode = {mode}", [])?
    db = attempted.db
    match attempted.result {
      Ok(_) => { stats = note_bool(stats, "unsupported.mode_" + mode, false, "error", "ok") },
      Err(error) => {
        stats = expect_unsupported(stats, "unsupported.mode_" + mode, error, "journal mode")
      }
    }
    stats = check_bool(stats, "unsupported.mode_" + mode + ".journal", db.connection.journal == transaction.WalJournal, true)
  }
  let after_header = header_versions(path)?
  stats = check_int(stats, "unsupported.header_read", before_header.read, after_header.read)
  stats = check_int(stats, "unsupported.header_write", before_header.write, after_header.write)
  {
    let sq = sqlite_open_ro(path)?
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "unsupported.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let tx = must_sql(db, "BEGIN", [])?
  db = tx.db
  let in_tx = run_sql(db, "PRAGMA journal_mode = DELETE", [])?
  db = in_tx.db
  match in_tx.result {
    Ok(_) => { stats = note_bool(stats, "unsupported.tx_out_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "unsupported.tx_out", error, 1, "cannot change out of wal mode from within a transaction") }
  }
  let tx_rb = must_sql(db, "ROLLBACK", [])?
  db = tx_rb.db
  let _ = file.close(db)?
  let delete_path = dir / "unsupported_delete.db"
  clean_db(delete_path)
  var ddb = file.open(delete_path, conn.OpenCreate, limits())?
  let dcreate = must_sql(ddb, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  ddb = dcreate.db
  let dbegin = must_sql(ddb, "BEGIN", [])?
  ddb = dbegin.db
  let dtx = run_sql(ddb, "PRAGMA journal_mode = WAL", [])?
  ddb = dtx.db
  match dtx.result {
    Ok(_) => { stats = note_bool(stats, "unsupported.tx_into_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "unsupported.tx_into", error, 1, "cannot change into wal mode from within a transaction") }
  }
  let drb = must_sql(ddb, "ROLLBACK", [])?
  ddb = drb.db
  stats = check_bool(stats, "unsupported.tx_into_journal", ddb.connection.journal == transaction.DeleteJournal, true)
  let dheader = header_versions(delete_path)?
  stats = check_int(stats, "unsupported.tx_into_header", 1, dheader.read)
  let _ = file.close(ddb)?
  let dro = file.open(delete_path, conn.OpenReadOnly, limits())?
  let row_attempt = run_sql(dro, "PRAGMA journal_mode = WAL", [])?
  match row_attempt.result {
    Ok(_) => { stats = note_bool(stats, "unsupported.readonly_mode_refused", false, "error", "ok") },
    Err(error) => { stats = expect_db_error(stats, "unsupported.readonly_mode", error, 8, "attempt to write a readonly database") }
  }
  let _ = file.close(row_attempt.db)?
  Ok(stats)
}

proc run_child_sqlite_reader() -> Result[Unit] {
  let db_path = fp"{env.get_or("WF_DB", "")?}"
  let out_path = fp"{env.get_or("WF_OUT", "")?}"
  let db = sqlite_open_ro(db_path)?
  let integrity = sqlite_query_rows(db, "PRAGMA integrity_check", [])?
  let count = sqlite_query_rows(db, "SELECT count(*) FROM t", [])?
  var parts: List[Str] = []
  for row in integrity {
    for cell in row { parts += [value_text(cell)] }
  }
  var counts: List[Str] = []
  for row in count {
    for cell in row { counts += [value_text(cell)] }
  }
  let _ = db.close()?
  out_path.write(f"{parts.join(",")}|{counts.join(",")}")?
  Ok(())
}

proc run_child_sqlite_writer() -> Result[Unit] {
  let db_path = fp"{env.get_or("WF_DB", "")?}"
  let row_id = env.int("WF_ID", 0)?
  let db = sqlite_open_rw(db_path)?
  let _ = db.execute("INSERT INTO t VALUES(?, ?)", params: [row_id, "sqlite-child"])?
  let _ = db.close()?
  Ok(())
}

proc run_child_sqlite_checkpoint() -> Result[Unit] {
  let db_path = fp"{env.get_or("WF_DB", "")?}"
  let out_path = fp"{env.get_or("WF_OUT", "")?}"
  let mode = env.get_or("WF_MODE", "PASSIVE")?
  let db = sqlite_open_rw(db_path)?
  let answer = db.query(f"PRAGMA wal_checkpoint({mode})")?
  var cells: List[Str] = []
  for row in answer.rows {
    for cell in row {
      var item = "<cell>"
      let any: Any = cell
      if any == null {
        item = "null"
      } else if any is Int {
        item = f"{any}"
      } else if any is Str {
        item = any
      } else if any is Float {
        item = f"{any}"
      } else if any is Bytes {
        item = f"blob:{any.len()}"
      }
      cells += [item]
    }
  }
  let _ = db.close()?
  out_path.write(cells.join("|"))?
  Ok(())
}

proc run_child_env(exe: Path, script: Path, vars: Map[Str]) -> Result[Bool] {
  let ok = env (vars) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    let status = wait child?
    reaped = true
    status.ok
  }?
  Ok(ok)
}

proc check_child_interop(exe: Path, script: Path, dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "children.db"
  var db = engine_make_wal(path)?
  var trial = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = trial.db
  trial = must_sql(db, "INSERT INTO t VALUES(4, 'engine-four')", [])?
  db = trial.db
  let reader_out = dir / "child_reader.out"
  if (reader_out.exists() ?? false) { let _ = reader_out.unlink() }
  let reader_vars: Map[Str] = {WF_CHILD: "sqlite_reader", WF_DB: path.display(), WF_OUT: reader_out.display()}
  let reader_ok = run_child_env(exe, script, reader_vars)?
  stats = check_bool(stats, "child.reader.ok", reader_ok, true)
  let reader_text = reader_out.read_text()?
  stats = check_text(stats, "child.reader.text", "ok|4", reader_text)
  let begin = must_sql(db, "BEGIN", [])?
  db = begin.db
  let before = must_sql(db, "SELECT count(*) FROM t", [])?
  db = before.db
  stats = check_int(stats, "child.tx.before", 4, row_int(before.result?, 0, 0))
  let writer_vars: Map[Str] = {WF_CHILD: "sqlite_writer", WF_DB: path.display(), WF_ID: "5"}
  let writer_ok = run_child_env(exe, script, writer_vars)?
  stats = check_bool(stats, "child.writer.ok", writer_ok, true)
  let during = must_sql(db, "SELECT count(*) FROM t", [])?
  db = during.db
  stats = check_int(stats, "child.tx.stable", 4, row_int(during.result?, 0, 0))
  let rollback = must_sql(db, "ROLLBACK", [])?
  db = rollback.db
  let after = must_sql(db, "SELECT count(*) FROM t", [])?
  db = after.db
  stats = check_int(stats, "child.after_writer_visible", 5, row_int(after.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(6, 'engine-six')", [])?
  db = trial.db
  let ckpt_out = dir / "child_checkpoint.out"
  if (ckpt_out.exists() ?? false) { let _ = ckpt_out.unlink() }
  let ckpt_vars: Map[Str] = {WF_CHILD: "sqlite_checkpoint", WF_DB: path.display(), WF_MODE: "TRUNCATE", WF_OUT: ckpt_out.display()}
  let ckpt_ok = run_child_env(exe, script, ckpt_vars)?
  stats = check_bool(stats, "child.checkpoint.ok", ckpt_ok, true)
  let ckpt_text = ckpt_out.read_text()?
  stats = check_bool(stats, "child.checkpoint.busy_zero", ckpt_text.starts_with("0|"), true)
  let count_after_ckpt = must_sql(db, "SELECT count(*) FROM t", [])?
  db = count_after_ckpt.db
  stats = check_int(stats, "child.after_sqlite_truncate", 6, row_int(count_after_ckpt.result?, 0, 0))
  trial = must_sql(db, "INSERT INTO t VALUES(7, 'engine-seven')", [])?
  db = trial.db
  {
    let sq = sqlite_open_ro(path)?
    let rows = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
    stats = check_rows(stats, "child.sqlite_final_count", [[value.SqlInt(7)]], rows)
    let integrity = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = check_rows(stats, "child.sqlite_final_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity)
    let _ = sq.close()?
  }
  let _ = file.close(db)?
  Ok(stats)
}

proc negative_control() -> Stats {
  var stats = zero_stats()
  stats = check_text(stats, "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  stats.negative_checks += 1
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  let child_mode = env.get_or("WF_CHILD", "")?
  if child_mode == "sqlite_reader" {
    run_child_sqlite_reader()?
    return
  }
  if child_mode == "sqlite_writer" {
    run_child_sqlite_writer()?
    return
  }
  if child_mode == "sqlite_checkpoint" {
    run_child_sqlite_checkpoint()?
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
  stats = check_wal_roundtrip(dir, stats)?
  stats = check_journal_mode_switches(dir, stats)?
  stats = check_fresh_wal_switch(dir, stats)?
  stats = check_checkpoints(dir, stats)?
  stats = check_autocheckpoint(dir, stats)?
  stats = check_reader_snapshots(dir, stats)?
  stats = check_wal_recovery(dir, stats)?
  stats = check_vacuum_wiring(dir, stats)?
  stats = check_unsupported(dir, stats)?
  stats = check_child_interop(exe, script, dir, stats)?
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"wal file reference cases={stats.cases} comparisons={stats.comparisons} refusals={stats.refusals} mismatches={stats.mismatches} negative_controls={negative.negative_checks}"
  print "wal file reference ok"
}
