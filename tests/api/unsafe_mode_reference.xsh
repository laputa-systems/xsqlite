##! Reference tests for the explicit unsafe non-durable profile against SQLite 3.54.1: default refusal of journal_mode=OFF and synchronous=OFF before any change, the opt-in returning off with no -journal sidecar and persisted rows, rollback not restoring after writes in OFF mode matched by SQLite's spilled rollback behavior, synchronous=OFF accepted only under opt-in, durable default rollback still restoring, direct no-journal commits honoring the profile and sync levels on the deterministic fault model, CLI profile receipts, and a negative control.

use bytes
use process
use sqlite
use src.api.file as file
use src.api.pragma as pragma
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.contracts.value
use src.io.journal as journal
use src.io.lock
use src.io.model as model
use src.sql.parser
use src.storage.codec.header
use src.storage.space

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int, refusals: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type OracleParam = Union[Int, Float, Str, Bytes, Bool]?
type Trial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type Held = {db: file.Database, columns: List[Str], rows: List[List[value.Value]]}
type ModelCommit = {ok: Bool, feature: Str, message: Str, code: Int, ops: List[model.Operation], syncs: Int, dir_syncs: Int, journal_touched: Bool, bytes: Bytes}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, refusals: 0)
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

proc expect_unsupported(stats_in: Stats, label: Str, error: failure.DbError, feature: Str, needle: Str) -> Stats {
  var stats = check_text(stats_in, label + ".feature", feature, error_feature(error))
  stats = check_contains(stats, label + ".message", needle, error_text(error))
  stats = check_int(stats, label + ".code", 1, failure.result_code(error).primary)
  var next = stats
  next.refusals += 1
  next
}

proc pattern_bytes(length: Int, seed: Int) -> Result[Bytes] {
  var values: List[Int] = []
  var index = 0
  while index < length {
    values += [(seed * 31 + index * 37 + (index / 7) * 11) % 256]
    index += 1
  }
  bytes.from_ints(values)
}

pure ascii_upper(text: Str) -> Str {
  var codes: List[Int] = []
  var index = 0
  while index < text.byte_len() {
    let byte = text.byte_at(index) ?? 0
    if byte >= 97 and byte <= 122 { codes += [byte - 32] } else { codes += [byte] }
    index += 1
  }
  match bytes.from_ints(codes) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text,
  }
}

proc sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc clean_database(path: Path) {
  for suffix in ["", "-journal", "-wal", "-shm"] {
    let _ = sidecar(path, suffix).unlink()
  }
  Ok(())
}

proc run_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null { fail "empty test statement" }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, params)
  Ok(Trial(db: call.database, result: call.result))
}

proc expect_ok(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Held] {
  let trial = run_sql(db, sql, params)?
  match trial.result {
    Ok(step) => Ok(Held(db: trial.db, columns: step.columns, rows: step.rows)),
    Err(error) => Err(failure.DbError.Misuse(message: "statement failed [" + sql + "]: " + error_text(error)))
  }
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

proc sqlite_rows(sqlite_db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[List[List[value.Value]]] {
  sqlite_query_rows(sqlite_db, sql, params)
}

proc sqlite_exec(sqlite_db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[Unit] {
  let _ = sqlite_db.execute(sql, params)?
  Ok(())
}

proc cli_line(handle: ProcessHandle, line: Str) -> Result[Unit] {
  let data = bytes.from_text(line + "\n")
  var offset = 0
  while offset < data.len() {
    let remaining = data.len() - offset
    let length = if remaining > 65536 { 65536 } else { remaining }
    let written = handle.write_stdin(data.slice(offset: offset, length: length))?
    if written <= 0 { fail "driver stdin accepted no bytes" }
    offset += written
  }
  Ok(())
}

proc cli_block(handle: ProcessHandle) -> Result[List[Str]] {
  var lines: List[Str] = []
  loop {
    let raw = handle.read_stdout_line(max_bytes: 1048576)?
    if raw == null { fail "driver closed output before end" }
    let text = (raw ?? b"").utf8()?
    if text == "end" { return Ok(lines) }
    lines += [text]
  }
  Ok(lines)
}

proc driver_exe() -> Result[Path] {
  match applet.current_exe() {
    Ok(path) => Ok(path),
    Err(_) => Ok(p".work/tools/xsh")
  }
}

proc spawn_driver() -> Result[ProcessHandle] {
  let exe = driver_exe()?
  let command = process.command_argv(exe, [exe.display(), "src/cli/main.xsh"])
  process.spawn_duplex(command, 60s)
}

proc scenario_default_refusals(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "default.db"
  clean_database(path)
  clean_database(dir / "oracle_default.db")
  var db = file.open(path, conn.OpenCreate, limits())?
  stats = check_text(stats, "default.profile", "durable", conn.durability_text(pragma.durability_of(db.connection)))
  let mode_before = db.connection.journal
  let sync_before = db.connection.sync
  var held = expect_ok(db, "PRAGMA journal_mode", [])?
  db = held.db
  stats = compare_rows(stats, "default.journal_mode", [[value.SqlText(bytes.from_text("delete"))]], held.rows)
  held = expect_ok(db, "PRAGMA synchronous", [])?
  db = held.db
  stats = compare_rows(stats, "default.synchronous", [[value.SqlInt(2)]], held.rows)
  let oracle = sqlite.open(dir / "oracle_default.db", mode: .Create, busy_timeout: 1000ms)?
  stats = compare_rows(stats, "default.oracle.journal_mode", [[value.SqlText(bytes.from_text("delete"))]], sqlite_query_rows(oracle, "PRAGMA journal_mode", [])?)
  stats = compare_rows(stats, "default.oracle.synchronous", [[value.SqlInt(2)]], sqlite_query_rows(oracle, "PRAGMA synchronous", [])?)
  let oracle_off = sqlite_query_rows(oracle, "PRAGMA journal_mode=OFF", [])?
  stats = compare_rows(stats, "default.oracle.accepts_off", [[value.SqlText(bytes.from_text("off"))]], oracle_off)
  let _ = oracle.execute("PRAGMA synchronous=OFF")?
  stats = compare_rows(stats, "default.oracle.accepts_sync_off", [[value.SqlInt(0)]], sqlite_query_rows(oracle, "PRAGMA synchronous", [])?)
  oracle.close()?

  let before_bytes = path.read_bytes()?
  let journal_path = sidecar(path, "-journal")
  let off_attempt = run_sql(db, "PRAGMA journal_mode = OFF", [])?
  db = off_attempt.db
  match off_attempt.result {
    Ok(_) => { stats = check_bool(stats, "default.off_refused", true, false) },
    Err(error) => {
      stats = expect_unsupported(stats, "default.off", error, "journal mode", "unsafe non-durable connection profile")
      stats = check_contains(stats, "default.off.names_pragma", "PRAGMA journal_mode = OFF", error_text(error))
    }
  }
  stats = check_bool(stats, "default.off.journal_unchanged", db.connection.journal == mode_before, true)
  stats = check_bool(stats, "default.off.file_unchanged", path.read_bytes()? == before_bytes, true)
  stats = check_bool(stats, "default.off.no_journal", journal_path.exists() ?? true, false)

  let sync_attempt = run_sql(db, "PRAGMA synchronous = OFF", [])?
  db = sync_attempt.db
  match sync_attempt.result {
    Ok(_) => { stats = check_bool(stats, "default.sync_off_refused", true, false) },
    Err(error) => {
      stats = expect_unsupported(stats, "default.sync_off", error, "synchronous OFF", "unsafe non-durable connection profile")
      stats = check_contains(stats, "default.sync_off.names_pragma", "PRAGMA synchronous = OFF", error_text(error))
    }
  }
  stats = check_bool(stats, "default.sync_off.unchanged", db.connection.sync == sync_before, true)
  let zero_attempt = run_sql(db, "PRAGMA synchronous = 0", [])?
  db = zero_attempt.db
  match zero_attempt.result {
    Ok(_) => { stats = check_bool(stats, "default.sync_zero_refused", true, false) },
    Err(error) => {
      stats = expect_unsupported(stats, "default.sync_zero", error, "synchronous OFF", "unsafe non-durable connection profile")
    }
  }
  stats = check_bool(stats, "default.sync_zero.unchanged", db.connection.sync == sync_before, true)
  held = expect_ok(db, "PRAGMA synchronous", [])?
  db = held.db
  stats = compare_rows(stats, "default.synchronous_after_refusal", [[value.SqlInt(2)]], held.rows)

  held = expect_ok(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = held.db
  held = expect_ok(db, "INSERT INTO t VALUES(1, 'one')", [])?
  db = held.db
  held = expect_ok(db, "SELECT id, v FROM t ORDER BY id", [])?
  db = held.db
  stats = compare_rows(stats, "default.durable_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], held.rows)
  let closed = file.close(db)?
  let _ = closed
  stats = check_bool(stats, "default.no_journal_after_commit", journal_path.exists() ?? true, false)
  let verify = sqlite.open(path, mode: .ReadOnly, busy_timeout: 1000ms)?
  stats = compare_rows(stats, "default.sqlite_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("one"))]], sqlite_query_rows(verify, "SELECT id, v FROM t ORDER BY id", [])?)
  stats = compare_rows(stats, "default.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], sqlite_query_rows(verify, "PRAGMA integrity_check", [])?)
  verify.close()?
  Ok(stats)
}

proc scenario_optin_off(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "optin_off.db"
  let oracle_path = dir / "optin_off_oracle.db"
  clean_database(path)
  clean_database(oracle_path)
  let journal_path = sidecar(path, "-journal")
  let oracle_journal = sidecar(oracle_path, "-journal")
  let oracle = sqlite.open(oracle_path, mode: .Create, busy_timeout: 1000ms)?
  let oracle_set = sqlite_query_rows(oracle, "PRAGMA journal_mode=OFF", [])?
  var db = file.open(path, conn.OpenCreate, limits(), conn.UnsafeNonDurable)?
  stats = check_text(stats, "optin.profile", "unsafe", conn.durability_text(pragma.durability_of(db.connection)))
  var held = expect_ok(db, "PRAGMA journal_mode = OFF", [])?
  db = held.db
  stats = compare_rows(stats, "optin.off_result", oracle_set, held.rows)
  stats = compare_rows(stats, "optin.off_result_text", [[value.SqlText(bytes.from_text("off"))]], held.rows)
  stats = check_bool(stats, "optin.off.no_journal", journal_path.exists() ?? true, false)
  stats = check_bool(stats, "optin.off.no_oracle_journal", oracle_journal.exists() ?? true, false)

  let _ = sqlite_exec(oracle, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  held = expect_ok(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = held.db
  stats = check_bool(stats, "optin.create.no_journal", journal_path.exists() ?? true, false)
  var id = 1
  while id <= 5 {
    let text = f"row-{id}"
    let _ = sqlite_exec(oracle, "INSERT INTO t VALUES(?, ?)", [id, text])?
    held = expect_ok(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(id), value.SqlText(bytes.from_text(text))])?
    db = held.db
    stats = check_bool(stats, f"optin.insert{id}.no_journal", journal_path.exists() ?? true, false)
    id += 1
  }
  stats = check_bool(stats, "optin.oracle.no_journal", oracle_journal.exists() ?? true, false)
  let oracle_rows = sqlite_query_rows(oracle, "SELECT id, v FROM t ORDER BY id", [])?
  held = expect_ok(db, "SELECT id, v FROM t ORDER BY id", [])?
  db = held.db
  stats = compare_rows(stats, "optin.rows", oracle_rows, held.rows)
  let oracle_mode = sqlite_query_rows(oracle, "PRAGMA journal_mode", [])?
  held = expect_ok(db, "PRAGMA journal_mode", [])?
  db = held.db
  stats = compare_rows(stats, "optin.mode_after_writes", oracle_mode, held.rows)
  stats = compare_rows(stats, "optin.mode_after_writes_text", [[value.SqlText(bytes.from_text("off"))]], held.rows)
  let _ = file.close(db)?
  oracle.close()?

  let reopened_oracle = sqlite.open(path, mode: .ReadOnly, busy_timeout: 1000ms)?
  stats = compare_rows(stats, "optin.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], sqlite_query_rows(reopened_oracle, "PRAGMA integrity_check", [])?)
  let sql_reopen_rows = sqlite_query_rows(reopened_oracle, "SELECT id, v FROM t ORDER BY id", [])?
  let sql_reopen_mode = sqlite_query_rows(reopened_oracle, "PRAGMA journal_mode", [])?
  reopened_oracle.close()?
  let durable = file.open(path, conn.OpenReadOnly, limits())?
  stats = check_text(stats, "optin.default_reopen.profile", "durable", conn.durability_text(pragma.durability_of(durable.connection)))
  let durable_rows = expect_ok(durable, "SELECT id, v FROM t ORDER BY id", [])?
  stats = compare_rows(stats, "optin.reopen_rows", sql_reopen_rows, durable_rows.rows)
  let durable_mode = expect_ok(durable_rows.db, "PRAGMA journal_mode", [])?
  stats = compare_rows(stats, "optin.reopen_mode", sql_reopen_mode, durable_mode.rows)
  stats = compare_rows(stats, "optin.reopen_mode_text", [[value.SqlText(bytes.from_text("delete"))]], durable_mode.rows)
  let _ = file.close(durable_mode.db)?

  let wal_path = dir / "optin_wal_off.db"
  clean_database(wal_path)
  var wal_db = file.open(wal_path, conn.OpenCreate, limits(), conn.UnsafeNonDurable)?
  let to_wal = expect_ok(wal_db, "PRAGMA journal_mode = WAL", [])?
  wal_db = to_wal.db
  stats = compare_rows(stats, "optin.wal.enter", [[value.SqlText(bytes.from_text("wal"))]], to_wal.rows)
  let created = expect_ok(wal_db, "CREATE TABLE t(a INTEGER PRIMARY KEY, v TEXT)", [])?
  wal_db = created.db
  let inserted = expect_ok(wal_db, "INSERT INTO t VALUES(1, 'kept')", [])?
  wal_db = inserted.db
  let to_off = expect_ok(wal_db, "PRAGMA journal_mode = OFF", [])?
  wal_db = to_off.db
  stats = compare_rows(stats, "optin.wal.leave_off", [[value.SqlText(bytes.from_text("off"))]], to_off.rows)
  stats = check_bool(stats, "optin.wal.wal_removed", sidecar(wal_path, "-wal").exists() ?? true, false)
  stats = check_bool(stats, "optin.wal.shm_removed", sidecar(wal_path, "-shm").exists() ?? true, false)
  stats = check_bool(stats, "optin.wal.no_journal", sidecar(wal_path, "-journal").exists() ?? true, false)
  let wal_rows = expect_ok(wal_db, "SELECT a, v FROM t", [])?
  stats = compare_rows(stats, "optin.wal.rows_preserved", [[value.SqlInt(1), value.SqlText(bytes.from_text("kept"))]], wal_rows.rows)
  let _ = file.close(wal_rows.db)?
  Ok(stats)
}

proc scenario_rollback_semantics(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pattern_a = pattern_bytes(3000, 11)?
  let pattern_b = pattern_bytes(3000, 23)?
  let updated_prefix = (pattern_b[0..16]).hex()
  let initial_prefix = (pattern_a[0..16]).hex()

  let engine_path = dir / "off_rollback_engine.db"
  let oracle_path = dir / "off_rollback_oracle.db"
  clean_database(engine_path)
  clean_database(oracle_path)
  let engine_journal = sidecar(engine_path, "-journal")
  let oracle = sqlite.open(oracle_path, mode: .Create, busy_timeout: 1000ms)?
  let _ = sqlite_query_rows(oracle, "PRAGMA journal_mode=OFF", [])?
  let _ = sqlite_exec(oracle, "CREATE TABLE t(a INTEGER PRIMARY KEY, b BLOB)", [])?
  let _ = sqlite_exec(oracle, "PRAGMA cache_size=1", [])?
  var db = file.open(engine_path, conn.OpenCreate, limits(), conn.UnsafeNonDurable)?
  let off = expect_ok(db, "PRAGMA journal_mode = OFF", [])?
  db = off.db
  let created = expect_ok(db, "CREATE TABLE t(a INTEGER PRIMARY KEY, b BLOB)", [])?
  db = created.db
  let cached = expect_ok(db, "PRAGMA cache_size=1", [])?
  db = cached.db
  var row = 0
  while row < 30 {
    let _ = sqlite_exec(oracle, "INSERT INTO t VALUES(?, ?)", [row, pattern_a])?
    let inserted = expect_ok(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(row), value.SqlBlob(pattern_a)])?
    db = inserted.db
    row += 1
  }
  stats = check_bool(stats, "off_rollback.setup_no_journal", engine_journal.exists() ?? true, false)
  let _ = sqlite_exec(oracle, "BEGIN", [])?
  let begun = expect_ok(db, "BEGIN", [])?
  db = begun.db
  let _ = sqlite_exec(oracle, "UPDATE t SET b = ?", [pattern_b])?
  let updated = expect_ok(db, "UPDATE t SET b = ?", [value.SqlBlob(pattern_b)])?
  db = updated.db
  stats = check_bool(stats, "off_rollback.update_no_journal", engine_journal.exists() ?? true, false)
  let oracle_updated = sqlite_query_rows(oracle, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  let engine_updated = expect_ok(db, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  db = engine_updated.db
  stats = compare_rows(stats, "off_rollback.updated_row", oracle_updated, engine_updated.rows)
  stats = compare_rows(stats, "off_rollback.updated_prefix", [[value.SqlInt(1), value.SqlText(bytes.from_text(ascii_upper(updated_prefix)))]], engine_updated.rows)
  stats = check_bool(stats, "off_rollback.prefixes_differ", updated_prefix != initial_prefix, true)
  let _ = sqlite_exec(oracle, "ROLLBACK", [])?
  let rolled = expect_ok(db, "ROLLBACK", [])?
  db = rolled.db
  let oracle_after = sqlite_query_rows(oracle, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  let engine_after = expect_ok(db, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  db = engine_after.db
  stats = compare_rows(stats, "off_rollback.after_rollback_oracle", oracle_after, engine_after.rows)
  stats = compare_rows(stats, "off_rollback.not_restored", [[value.SqlInt(1), value.SqlText(bytes.from_text(ascii_upper(updated_prefix)))]], engine_after.rows)
  stats = compare_rows(stats, "off_rollback.not_initial", [[value.SqlInt(1), value.SqlText(bytes.from_text(ascii_upper(updated_prefix)))]], engine_after.rows)
  stats = check_bool(stats, "off_rollback.no_journal_after", engine_journal.exists() ?? true, false)
  let _ = file.close(db)?
  oracle.close()?
  let reopened_oracle = sqlite.open(oracle_path, mode: .ReadWrite, busy_timeout: 1000ms)?
  let reopen_oracle_rows = sqlite_query_rows(reopened_oracle, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  let reopen_oracle_integrity = sqlite_query_rows(reopened_oracle, "PRAGMA integrity_check", [])?
  reopened_oracle.close()?
  let verify_engine = sqlite.open(engine_path, mode: .ReadOnly, busy_timeout: 1000ms)?
  let engine_disk_rows = sqlite_query_rows(verify_engine, "SELECT count(*), hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  let engine_disk_integrity = sqlite_query_rows(verify_engine, "PRAGMA integrity_check", [])?
  verify_engine.close()?
  stats = compare_rows(stats, "off_rollback.reopen_oracle_agrees", reopen_oracle_rows, engine_disk_rows)
  stats = compare_rows(stats, "off_rollback.reopen_integrity", [[value.SqlText(bytes.from_text("ok"))]], engine_disk_integrity)
  stats = compare_rows(stats, "off_rollback.oracle_reopen_integrity", [[value.SqlText(bytes.from_text("ok"))]], reopen_oracle_integrity)

  let durable_path = dir / "durable_rollback.db"
  let durable_oracle_path = dir / "durable_rollback_oracle.db"
  clean_database(durable_path)
  clean_database(durable_oracle_path)
  let durable_oracle = sqlite.open(durable_oracle_path, mode: .Create, busy_timeout: 1000ms)?
  let _ = sqlite_exec(durable_oracle, "CREATE TABLE t(a INTEGER PRIMARY KEY, b BLOB)", [])?
  let _ = sqlite_exec(durable_oracle, "INSERT INTO t VALUES(0, ?)", [pattern_a])?
  let _ = sqlite_exec(durable_oracle, "BEGIN", [])?
  let _ = sqlite_exec(durable_oracle, "UPDATE t SET b = ? WHERE a = 0", [pattern_b])?
  let _ = sqlite_exec(durable_oracle, "ROLLBACK", [])?
  let durable = file.open(durable_path, conn.OpenCreate, limits())?
  let dcreate = expect_ok(durable, "CREATE TABLE t(a INTEGER PRIMARY KEY, b BLOB)", [])?
  let dinsert = expect_ok(dcreate.db, "INSERT INTO t VALUES(0, ?)", [value.SqlBlob(pattern_a)])?
  let dbegin = expect_ok(dinsert.db, "BEGIN", [])?
  let dupdate = expect_ok(dbegin.db, "UPDATE t SET b = ? WHERE a = 0", [value.SqlBlob(pattern_b)])?
  let drollback = expect_ok(dupdate.db, "ROLLBACK", [])?
  let durable_row = expect_ok(drollback.db, "SELECT hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  let oracle_durable_row = sqlite_query_rows(durable_oracle, "SELECT hex(substr(b, 1, 16)) FROM t WHERE a = 0", [])?
  stats = compare_rows(stats, "durable.rollback_restores_oracle", oracle_durable_row, durable_row.rows)
  stats = compare_rows(stats, "durable.rollback_restores_initial", [[value.SqlText(bytes.from_text(ascii_upper(initial_prefix)))]], durable_row.rows)
  let durable_mode = expect_ok(durable_row.db, "PRAGMA journal_mode", [])?
  stats = compare_rows(stats, "durable.mode", [[value.SqlText(bytes.from_text("delete"))]], durable_mode.rows)
  let _ = file.close(durable_mode.db)?
  durable_oracle.close()?
  Ok(stats)
}

proc scenario_sync_off(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "sync_off.db"
  let oracle_path = dir / "sync_off_oracle.db"
  clean_database(path)
  clean_database(oracle_path)
  let journal_path = sidecar(path, "-journal")
  let oracle = sqlite.open(oracle_path, mode: .Create, busy_timeout: 1000ms)?
  stats = compare_rows(stats, "sync_off.oracle.default", [[value.SqlInt(2)]], sqlite_query_rows(oracle, "PRAGMA synchronous", [])?)
  var db = file.open(path, conn.OpenCreate, limits(), conn.UnsafeNonDurable)?
  var held = expect_ok(db, "PRAGMA synchronous", [])?
  db = held.db
  stats = compare_rows(stats, "sync_off.default", [[value.SqlInt(2)]], held.rows)
  let off = expect_ok(db, "PRAGMA synchronous = OFF", [])?
  db = off.db
  stats = check_bool(stats, "sync_off.connection", db.connection.sync == transaction.SyncOff, true)
  stats = check_text(stats, "sync_off.profile_persists", "unsafe", conn.durability_text(pragma.durability_of(db.connection)))
  let _ = sqlite_exec(oracle, "PRAGMA synchronous=OFF", [])?
  let oracle_after = sqlite_query_rows(oracle, "PRAGMA synchronous", [])?
  let engine_after = expect_ok(db, "PRAGMA synchronous", [])?
  db = engine_after.db
  stats = compare_rows(stats, "sync_off.value", [[value.SqlInt(0)]], engine_after.rows)
  stats = compare_rows(stats, "sync_off.oracle_value", oracle_after, engine_after.rows)
  let _ = sqlite_exec(oracle, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  let created = expect_ok(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = created.db
  var id = 1
  while id <= 3 {
    let text = f"v{id}"
    let _ = sqlite_exec(oracle, "INSERT INTO t VALUES(?, ?)", [id, text])?
    let inserted = expect_ok(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(id), value.SqlText(bytes.from_text(text))])?
    db = inserted.db
    id += 1
  }
  stats = check_bool(stats, "sync_off.no_journal", journal_path.exists() ?? true, false)
  let rows = expect_ok(db, "SELECT id, v FROM t ORDER BY id", [])?
  db = rows.db
  stats = compare_rows(stats, "sync_off.rows", sqlite_query_rows(oracle, "SELECT id, v FROM t ORDER BY id", [])?, rows.rows)
  let restored = expect_ok(db, "PRAGMA synchronous = FULL", [])?
  db = restored.db
  let restored_read = expect_ok(db, "PRAGMA synchronous", [])?
  db = restored_read.db
  stats = compare_rows(stats, "sync_off.restore_full", [[value.SqlInt(2)]], restored_read.rows)
  let _ = file.close(db)?
  oracle.close()?
  let verify = sqlite.open(path, mode: .ReadOnly, busy_timeout: 1000ms)?
  stats = compare_rows(stats, "sync_off.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], sqlite_query_rows(verify, "PRAGMA integrity_check", [])?)
  stats = compare_rows(stats, "sync_off.sqlite_rows", [[value.SqlInt(1), value.SqlText(bytes.from_text("v1"))], [value.SqlInt(2), value.SqlText(bytes.from_text("v2"))], [value.SqlInt(3), value.SqlText(bytes.from_text("v3"))]], sqlite_query_rows(verify, "SELECT id, v FROM t ORDER BY id", [])?)
  verify.close()?
  Ok(stats)
}

proc fresh_snapshot() -> Result[page.Snapshot] {
  let base = space.new_database(4096)?
  Ok(page.Snapshot(path: p"u.db", base: base.base, format: base.format, page_count: base.page_count, overlay: base.overlay, frames: base.frames, wal_path: null))
}

proc sim_bytes(io: model.Ops, store: model.Store, path: Path) -> Result[Bytes, model.IoError] {
  let opened = io.open(store, path, model.OpenOptions(writable: false))
  let handle = opened.result?
  let sized = io.size(opened.store, handle)
  let size = sized.result?
  let read = io.read(sized.store, handle, 0, size)
  let data = read.result?
  let closed = io.close(read.store, handle)
  let _ = closed.result?
  Ok(data)
}

proc run_model_commit(sync: transaction.SyncLevel, profile: conn.DurabilityProfile) -> Result[ModelCommit] {
  let io = model.operations()
  let store0 = model.new_store(model.Plan(seed: 19, chaos: false, injections: []))
  let opened = io.open(store0, p"u.db", model.OpenOptions(writable: true, create: true))
  let handle = opened.result?
  let base_state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let shared = lock.lock(io, base_state, transaction.Shared)
  let reserved = lock.lock(io, shared.state, transaction.Reserved)
  let snapshot = fresh_snapshot()?
  let start = model.trace(reserved.state.store).len()
  let call = journal.commit_no_journal(io, reserved.state, snapshot, limits(), sync, profile)
  let entries = model.trace(call.state.store)[start..]
  var ops: List[model.Operation] = []
  var syncs = 0
  var dir_syncs = 0
  var journal_touched = false
  for entry in entries {
    ops += [entry.operation]
    if entry.operation == model.OpSync { syncs += 1 }
    if entry.operation == model.OpSyncDir { dir_syncs += 1 }
    if entry.target.find("-journal") != null { journal_touched = true }
  }
  var ok = false
  var feature = ""
  var message = ""
  var code = 0
  match call.result {
    Ok(_) => { ok = true },
    Err(error) => {
      feature = error_feature(error)
      message = error_text(error)
      code = failure.result_code(error).primary
    },
  }
  let released = lock.unlock(io, call.state, transaction.Unlocked)
  let data = sim_bytes(io, released.state.store, p"u.db")?
  Ok(ModelCommit(ok: ok, feature: feature, message: message, code: code, ops: ops, syncs: syncs, dir_syncs: dir_syncs, journal_touched: journal_touched, bytes: data))
}

proc scenario_model_no_journal(stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let durable_refusal = run_model_commit(transaction.SyncOff, conn.Durable)?
  stats = check_bool(stats, "model.durable_refused", !durable_refusal.ok, true)
  stats = check_text(stats, "model.durable.feature", "journal mode", durable_refusal.feature)
  stats = check_contains(stats, "model.durable.message", "unsafe non-durable connection profile", durable_refusal.message)
  stats = check_int(stats, "model.durable.code", 1, durable_refusal.code)
  var refusal_stats = stats
  refusal_stats.refusals += 1
  stats = refusal_stats
  stats = check_int(stats, "model.durable.no_io", 0, durable_refusal.ops.len())
  stats = check_int(stats, "model.durable.empty_file", 0, durable_refusal.bytes.len())

  let sync_off = run_model_commit(transaction.SyncOff, conn.UnsafeNonDurable)?
  stats = check_bool(stats, "model.sync_off.ok", sync_off.ok, true)
  stats = check_int(stats, "model.sync_off.syncs", 0, sync_off.syncs)
  stats = check_int(stats, "model.sync_off.dir_syncs", 0, sync_off.dir_syncs)
  stats = check_bool(stats, "model.sync_off.no_journal_target", sync_off.journal_touched, false)
  stats = check_int(stats, "model.sync_off.bytes", 4096, sync_off.bytes.len())
  let decoded = header.decode(sync_off.bytes[..100])?
  stats = check_int(stats, "model.sync_off.change_counter", 2, decoded.change_counter)
  stats = check_int(stats, "model.sync_off.page_count", 1, decoded.page_count)
  stats = check_int(stats, "model.sync_off.version_valid", 2, decoded.version_valid_for)

  let sync_normal = run_model_commit(transaction.SyncNormal, conn.UnsafeNonDurable)?
  stats = check_bool(stats, "model.sync_normal.ok", sync_normal.ok, true)
  stats = check_bool(stats, "model.sync_normal.synced", sync_normal.syncs >= 1, true)
  stats = check_bool(stats, "model.sync_normal.no_journal_target", sync_normal.journal_touched, false)
  let sync_extra = run_model_commit(transaction.SyncExtra, conn.UnsafeNonDurable)?
  stats = check_bool(stats, "model.sync_extra.ok", sync_extra.ok, true)
  stats = check_bool(stats, "model.sync_extra.synced", sync_extra.syncs >= 1, true)
  stats = check_bool(stats, "model.sync_extra.dir_synced", sync_extra.dir_syncs >= 1, true)
  stats = check_bool(stats, "model.sync_extra.no_journal_target", sync_extra.journal_touched, false)
  Ok(stats)
}

proc scenario_cli_receipt(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let path = dir / "cli_profile.db"
  let durable_path = dir / "cli_durable.db"
  clean_database(path)
  clean_database(durable_path)
  let handle = spawn_driver()?
  let path_hex = bytes.from_text(path.display()).hex()
  let durable_hex = bytes.from_text(durable_path.display()).hex()
  cli_line(handle, f"open\tf\t{path_hex}\trwc\tunsafe")?
  let open_block = cli_block(handle)?
  stats = check_int(stats, "cli.unsafe_open.lines", 1, open_block.len())
  if open_block.len() > 0 {
    stats = check_text(stats, "cli.unsafe_open.receipt", "receipt\tdurability=unsafe", open_block[0])
  }
  let mode_sql_hex = bytes.from_text("PRAGMA journal_mode = OFF").hex()
  let sync_sql_hex = bytes.from_text("PRAGMA synchronous = OFF").hex()
  cli_line(handle, f"exec\tf\t{mode_sql_hex}")?
  let off_block = cli_block(handle)?
  var saw_off_row = false
  var saw_err = false
  for line in off_block {
    if line == "row\tt6f6666" { saw_off_row = true }
    if line.starts_with("err\t") { saw_err = true }
  }
  stats = check_bool(stats, "cli.unsafe_off.row", saw_off_row, true)
  stats = check_bool(stats, "cli.unsafe_off.no_err", saw_err, false)
  cli_line(handle, f"exec\tf\t{sync_sql_hex}")?
  let sync_block = cli_block(handle)?
  var saw_sync_err = false
  for line in sync_block {
    if line.starts_with("err\t") { saw_sync_err = true }
  }
  stats = check_bool(stats, "cli.unsafe_sync_off.no_err", saw_sync_err, false)
  cli_line(handle, "close\tf")?
  let close_block = cli_block(handle)?
  stats = check_int(stats, "cli.unsafe_close.lines", 0, close_block.len())

  cli_line(handle, f"open\td\t{durable_hex}\trwc")?
  let durable_open = cli_block(handle)?
  stats = check_int(stats, "cli.default_open.lines", 0, durable_open.len())
  cli_line(handle, f"exec\td\t{mode_sql_hex}")?
  let durable_off = cli_block(handle)?
  var saw_durable_err = false
  for line in durable_off {
    if line.starts_with("err\t1\t1\t") { saw_durable_err = true }
  }
  stats = check_bool(stats, "cli.default_off.refused", saw_durable_err, true)
  cli_line(handle, "close\td")?
  let durable_close = cli_block(handle)?
  stats = check_int(stats, "cli.default_close.lines", 0, durable_close.len())

  cli_line(handle, f"open\te\t{durable_hex}\trwc\tdurable")?
  let explicit_open = cli_block(handle)?
  stats = check_int(stats, "cli.explicit_durable.lines", 1, explicit_open.len())
  if explicit_open.len() > 0 {
    stats = check_text(stats, "cli.explicit_durable.receipt", "receipt\tdurability=durable", explicit_open[0])
  }
  cli_line(handle, "close\te")?
  let explicit_close = cli_block(handle)?
  stats = check_int(stats, "cli.explicit_close.lines", 0, explicit_close.len())
  let _ = handle.close_stdin()
  let trailing = handle.read_stdout_line(max_bytes: 1048576)?
  stats = check_bool(stats, "cli.trailing_output", trailing == null, true)
  match wait handle {
    Ok(status) => { stats = check_bool(stats, "cli.exit_ok", status.ok, true) },
    Err(error) => { stats = check_bool(stats, "cli.exit_ok", false, true) },
  }
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_text(zero_stats(), "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  let probe = sqlite.memory()?
  let version_rows = sqlite_query_rows(probe, "SELECT sqlite_version()", [])?
  var version_text = ""
  if version_rows.len() > 0 and version_rows[0].len() > 0 { version_text = value_text(version_rows[0][0]) }
  assert version_text == "3.54.1", f"SQLite 3.54.1 is the oracle, got {version_text}"
  let _ = probe.close()?

  let dir = p".work/tmp/unsafe_mode_reference"
  dir.mkdir() ?? { |_| () }
  var stats = zero_stats()
  stats = scenario_default_refusals(dir, stats)?
  stats = scenario_optin_off(dir, stats)?
  stats = scenario_rollback_semantics(dir, stats)?
  stats = scenario_sync_off(dir, stats)?
  stats = scenario_model_no_journal(stats)?
  stats = scenario_cli_receipt(dir, stats)?
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  assert stats.refusals >= 4, f"reference expected refusals, got {stats.refusals}"
  print f"unsafe mode reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches} refusals={stats.refusals} negative_controls={negative.comparisons}"
  print "unsafe mode reference ok"
  exit 0
}
