##! Reference tests for file-backed engine connections against SQLite 3.54.1: read-only, read-write and create opens, error codes and messages, typed row roundtrips in both directions, schema and generation changes made by another process, rollback-journal commits, transactions and savepoints, locks and busy timeout with connections and child processes, close releasing locks and rolling back, 200 alternating write rounds with integrity_check after each, and 200 concurrent write rounds from two processes with integrity_check after each.

use bytes
use sqlite
use src.api.file as file
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser

const ROUNDS = 200
const SEED = 20261225

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type OracleParam = Union[Int, Float, Str, Bytes, Bool]?
type Trial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type ChildTrial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type BusyOutcome = {stats: Stats, db: file.Database}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0)
}

pure add_stats(left: Stats, right: Stats) -> Stats {
  Stats(cases: left.cases + right.cases, comparisons: left.comparisons + right.comparisons, mismatches: left.mismatches + right.mismatches, reported: left.reported + right.reported)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.mismatches += 1
    if stats.reported < 24 {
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

proc run_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null { fail "empty test statement" }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, params)
  Ok(Trial(db: call.database, result: call.result))
}

proc child_step(db: file.Database, sql: Str, params: List[value.Value]) -> Result[ChildTrial] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null { fail "empty child statement" }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  var current = db
  var attempt = 0
  while attempt < 1000 {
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

proc sqlite_exec_retry(sqlite_db: SqliteDb, sql: Str, params: List[OracleParam]) {
  var attempt = 0
  while attempt < 1000 {
    match try { sqlite_db.execute(sql, params)? } {
      Ok(_) => { return },
      Err(error) => {
        if sqlite_error_code(error.message) == 5 {
          time.sleep(5ms)?
          attempt += 1
        } else {
          fail f"SQLite execute failed: {error.message}"
        }
      }
    }
  }
  fail "SQLite busy retries exhausted"
}

proc sqlite_query_retry(sqlite_db: SqliteDb, sql: Str, params: List[OracleParam]) -> Result[List[List[value.Value]]] {
  var attempt = 0
  while attempt < 1000 {
    match try { sqlite_query_rows(sqlite_db, sql, params)? } {
      Ok(rows) => { return Ok(rows) },
      Err(error) => {
        if sqlite_error_code(error.message) == 5 {
          time.sleep(5ms)?
          attempt += 1
        } else {
          fail f"SQLite query failed: {error.message}"
        }
      }
    }
  }
  fail "SQLite busy query retries exhausted"
}

proc sqlite_integrity(stats_in: Stats, label: Str, sqlite_db: SqliteDb) -> Result[Stats] {
  let rows = sqlite_query_retry(sqlite_db, "PRAGMA integrity_check", [])?
  var stats = check_int(stats_in, label + ".rows", 1, rows.len())
  var actual = ""
  if rows.len() > 0 and rows[0].len() > 0 {
    actual = value_text(rows[0][0])
  }
  stats = check_text(stats, label + ".ok", "ok", actual)
  Ok(stats)
}

pure next_random(state_in: Int) -> Int {
  let product = (state_in * 1103515245 + 12345) % 2147483648
  if product < 0 { product + 2147483648 } else { product }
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

proc check_modes(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let missing = dir / "missing.db"
  let missing_rw = try { file.open(missing, conn.OpenReadWrite, limits())? }
  match missing_rw {
    Ok(db) => {
      stats = note_bool(stats, "open.rw_missing.refused", false, "error", "ok")
      let _ = file.close(db)
    },
    Err(error) => {
      stats = expect_db_error(stats, "open.rw_missing", error, 14, "unable to open database file")
    }
  }
  match try { sqlite.open(missing, mode: .ReadWrite, busy_timeout: 0ms)? } {
    Ok(db) => {
      stats = note_bool(stats, "open.sqlite.rw_missing", false, "error", "ok")
      let _ = db.close()
    },
    Err(error) => {
      stats = check_int(stats, "open.sqlite.rw_missing.code", 14, sqlite_error_code(error.message))
      stats = check_text(stats, "open.sqlite.rw_missing.message", "unable to open database file", sqlite_core_message(error.message))
    }
  }
  match try { file.open(missing, conn.OpenReadOnly, limits())? } {
    Ok(db) => {
      stats = note_bool(stats, "open.ro_missing.refused", false, "error", "ok")
      let _ = file.close(db)
    },
    Err(error) => {
      stats = expect_db_error(stats, "open.ro_missing", error, 14, "unable to open database file")
    }
  }
  let created = dir / "created.db"
  let created_db = file.open(created, conn.OpenCreate, limits())?
  stats = check_bool(stats, "open.create.makes_file", created.exists() ?? false, true)
  let empty_trial = run_sql(created_db, "SELECT count(*) FROM sqlite_schema", [])?
  let empty_step = empty_trial.result?
  stats = compare_rows(stats, "open.create.empty_schema", [[value.SqlInt(0)]], empty_step.rows)
  let empty_engine = empty_trial.db
  {
    let db = sqlite.open(created, mode: .ReadOnly, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(db, "SELECT count(*) FROM sqlite_schema", [])?
    stats = compare_rows(stats, "open.create.sqlite_empty_schema", rows, [[value.SqlInt(0)]])
    db.close()?
  }
  let setup_trial = run_sql(empty_engine, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  var seed_db = setup_trial.db
  let _ = setup_trial.result?
  let insert_trial = run_sql(seed_db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(1), value.SqlText(bytes.from_text("one"))])?
  seed_db = insert_trial.db
  let insert_step = insert_trial.result?
  stats = check_int(stats, "open.create.insert_changes", 1, insert_step.connection.changes)
  let jp = dir / "created.db-journal"
  stats = check_bool(stats, "open.create.journal_absent", jp.exists() ?? true, false)
  let _ = file.close(seed_db)?

  let before_bytes = created.read_bytes()?
  let ro = file.open(created, conn.OpenReadOnly, limits())?
  let ro_query = run_sql(ro, "SELECT id, v FROM t ORDER BY id", [])?
  let ro_step = ro_query.result?
  {
    let db = sqlite.open(created, mode: .ReadOnly, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(db, "SELECT id, v FROM t ORDER BY id", [])?
    stats = compare_rows(stats, "open.ro.rows", rows, ro_step.rows)
    match try { db.execute("INSERT INTO t VALUES(2, 'no')")? } {
      Ok(_) => stats = note_bool(stats, "open.ro.sqlite_write", false, "error", "ok"),
      Err(error) => {
        stats = check_int(stats, "open.ro.sqlite_write.code", 8, sqlite_error_code(error.message))
        stats = check_text(stats, "open.ro.sqlite_write.message", "attempt to write a readonly database", sqlite_core_message(error.message))
      }
    }
    db.close()?
  }
  let ro_write = run_sql(ro_query.db, "INSERT INTO t VALUES(2, 'no')", [])?
  match ro_write.result {
    Ok(_) => stats = note_bool(stats, "open.ro.engine_write", false, "error", "ok"),
    Err(error) => {
      stats = expect_db_error(stats, "open.ro.engine_write", error, 8, "attempt to write a readonly database")
    }
  }
  let after_bytes = created.read_bytes()?
  stats = check_bool(stats, "open.ro.bytes_unchanged", after_bytes == before_bytes, true)
  stats = check_bool(stats, "open.ro.no_journal", jp.exists() ?? true, false)
  stats = check_bool(stats, "open.ro.no_wal", (dir / "created.db-wal").exists() ?? true, false)
  let _ = file.close(ro_query.db)?

  let bad = dir / "bad.db"
  bad.write(b"not a database file at all, longer than one hundred bytes.......................................................................")?
  match try { file.open(bad, conn.OpenReadOnly, limits())? } {
    Ok(db) => {
      stats = note_bool(stats, "open.bad.refused", false, "error", "ok")
      let _ = file.close(db)
    },
    Err(error) => {
      stats = expect_db_error(stats, "open.bad", error, 26, "file is not a database")
    }
  }
  {
    let db = sqlite.open(bad, mode: .ReadOnly, busy_timeout: 0ms)?
    match try { db.query("SELECT count(*) FROM sqlite_schema")? } {
      Ok(_) => stats = note_bool(stats, "open.bad.sqlite_query", false, "error", "ok"),
      Err(error) => {
        stats = check_int(stats, "open.bad.sqlite_query.code", 26, sqlite_error_code(error.message))
        stats = check_text(stats, "open.bad.sqlite_query.message", "file is not a database", sqlite_core_message(error.message))
      }
    }
    let _ = db.close()
  }
  Ok(stats)
}

proc check_typed_roundtrip(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "typed.db"
  var db = file.open(pth, conn.OpenCreate, limits())?
  let create = run_sql(db, "CREATE TABLE vals(id INTEGER PRIMARY KEY, i INTEGER, r REAL, t TEXT, b BLOB, n TEXT)", [])?
  db = create.db
  let _ = create.result?
  let blob = bytes.from_ints([0, 1, 255, 128])?
  let text = bytes.from_text("héllo ☃")
  let first = run_sql(db, "INSERT INTO vals VALUES(?, ?, ?, ?, ?, ?)", [value.SqlInt(1), value.SqlInt(-42), value.SqlReal(1.5), value.SqlText(text), value.SqlBlob(blob), value.SqlNull])?
  db = first.db
  stats = check_int(stats, "typed.insert1.changes", 1, first.result?.connection.changes)
  let second = run_sql(db, "INSERT INTO vals VALUES(?, ?, ?, ?, ?, ?)", [value.SqlInt(2), value.SqlInt(7), value.SqlReal(-2.25), value.SqlText(b""), value.SqlBlob(b""), value.SqlText(bytes.from_text("x"))])?
  db = second.db
  stats = check_int(stats, "typed.insert2.changes", 1, second.result?.connection.changes)
  let engine_query = run_sql(db, "SELECT id, i, r, t, b, n FROM vals ORDER BY id", [])?
  db = engine_query.db
  let engine_rows = engine_query.result?.rows
  let engine_types = run_sql(db, "SELECT id, typeof(i), typeof(r), typeof(t), typeof(b), typeof(n) FROM vals ORDER BY id", [])?
  db = engine_types.db
  let type_rows = engine_types.result?.rows
  let _ = file.close(db)?
  {
    let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(sq, "SELECT id, i, r, t, b, n FROM vals ORDER BY id", [])?
    stats = compare_rows(stats, "typed.engine_to_sqlite", rows, engine_rows)
    let types = sqlite_query_rows(sq, "SELECT id, typeof(i), typeof(r), typeof(t), typeof(b), typeof(n) FROM vals ORDER BY id", [])?
    stats = compare_rows(stats, "typed.engine_types", types, type_rows)
    let _ = sq.execute("INSERT INTO vals VALUES(?, ?, ?, ?, ?, ?)", [3, 9223372036854775807, -0.0, "sqlite", bytes.from_ints([255, 0])?, null])?
    let _ = sq.execute("INSERT INTO vals VALUES(?, ?, ?, ?, ?, ?)", [4, -9223372036854775807 - 1, 1e300, "", bytes.from_ints([1, 2, 3])?, "end"])?
    let after_sql = sqlite_query_rows(sq, "SELECT id, i, r, t, b, n FROM vals ORDER BY id", [])?
    sq.close()?
    db = file.open(pth, conn.OpenReadWrite, limits())?
    let reread = run_sql(db, "SELECT id, i, r, t, b, n FROM vals ORDER BY id", [])?
    db = reread.db
    stats = compare_rows(stats, "typed.sqlite_to_engine", after_sql, reread.result?.rows)
    let engine_integrity_check = run_sql(db, "PRAGMA integrity_check", [])?
    db = engine_integrity_check.db
    let integrity_step = engine_integrity_check.result?
    stats = compare_rows(stats, "typed.engine_integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity_step.rows)
    let _ = file.close(db)?
  }
  {
    let sq = sqlite.open(pth, mode: .ReadOnly, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(sq, "PRAGMA integrity_check", [])?
    stats = compare_rows(stats, "typed.sqlite_integrity", [[value.SqlText(bytes.from_text("ok"))]], rows)
    sq.close()?
  }
  Ok(stats)
}

proc check_schema_refresh(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "refresh.db"
  var db = file.open(pth, conn.OpenCreate, limits())?
  let create = run_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = create.db
  let _ = create.result?
  let seed = run_sql(db, "INSERT INTO t VALUES(1, 'one')", [])?
  db = seed.db
  let _ = seed.result?
  {
    let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 0ms)?
    let _ = sq.execute("CREATE TABLE t2(x INTEGER, y TEXT)")?
    let _ = sq.execute("INSERT INTO t2 VALUES(10, 'ten')")?
    let _ = sq.execute("ALTER TABLE t ADD COLUMN extra TEXT DEFAULT 'd'")?
    let _ = sq.execute("INSERT INTO t(id, v, extra) VALUES(2, 'two', 'E')")?
    sq.close()?
  }
  let t2_query = run_sql(db, "SELECT x, y FROM t2 ORDER BY x", [])?
  db = t2_query.db
  stats = compare_rows(stats, "refresh.engine_reads_new_table", [[value.SqlInt(10), value.SqlText(bytes.from_text("ten"))]], t2_query.result?.rows)
  let altered = run_sql(db, "SELECT id, v, extra FROM t ORDER BY id", [])?
  db = altered.db
  let _ = altered.result?
  let eng_insert = run_sql(db, "INSERT INTO t2 VALUES(11, 'engine')", [])?
  db = eng_insert.db
  let _ = eng_insert.result?
  let update = run_sql(db, "UPDATE t SET v = 'changed' WHERE id = 1", [])?
  db = update.db
  let _ = update.result?
  let altered_after = run_sql(db, "SELECT id, v, extra FROM t ORDER BY id", [])?
  db = altered_after.db
  {
    let sq = sqlite.open(pth, mode: .ReadOnly, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(sq, "SELECT id, v, extra FROM t ORDER BY id", [])?
    stats = compare_rows(stats, "refresh.altered_rows", rows, altered_after.result?.rows)
    let t2_rows = sqlite_query_rows(sq, "SELECT x, y FROM t2 ORDER BY x", [])?
    let engine_t2 = run_sql(db, "SELECT x, y FROM t2 ORDER BY x", [])?
    db = engine_t2.db
    stats = compare_rows(stats, "refresh.t2_after_engine_write", t2_rows, engine_t2.result?.rows)
    sq.close()?
  }
  {
    let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 0ms)?
    let _ = sq.execute("INSERT INTO t2 VALUES(12, 'sqlite')")?
    sq.close()?
  }
  let direct_write = run_sql(db, "INSERT INTO t2 VALUES(13, 'direct')", [])?
  db = direct_write.db
  let _ = direct_write.result?
  let integrity = run_sql(db, "PRAGMA integrity_check", [])?
  db = integrity.db
  stats = compare_rows(stats, "refresh.integrity", [[value.SqlText(bytes.from_text("ok"))]], integrity.result?.rows)
  let _ = file.close(db)?
  {
    let sq = sqlite.open(pth, mode: .ReadOnly, busy_timeout: 0ms)?
    let rows = sqlite_query_rows(sq, "SELECT x, y FROM t2 ORDER BY x", [])?
    var opened = file.open(pth, conn.OpenReadOnly, limits())?
    let reopened = run_sql(opened, "SELECT x, y FROM t2 ORDER BY x", [])?
    opened = reopened.db
    stats = compare_rows(stats, "refresh.final_t2", rows, reopened.result?.rows)
    let count = sqlite_query_rows(sq, "SELECT count(*) FROM t2", [])?
    stats = compare_rows(stats, "refresh.final_count", count, [[value.SqlInt(4)]])
    sq.close()?
    let _ = file.close(opened)?
  }
  Ok(stats)
}

proc check_transactions_and_locks(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "locks.db"
  var db = file.open(pth, conn.OpenCreate, limits())?
  let create = run_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = create.db
  let _ = create.result?
  let seed = run_sql(db, "INSERT INTO t VALUES(1, 'one')", [])?
  db = seed.db
  let _ = seed.result?
  let _ = file.close(db)?
  var a = file.open(pth, conn.OpenReadWrite, limits())?
  var b = file.open(pth, conn.OpenReadWrite, limits())?
  let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 0ms)?
  let sequence = run_sql(a, "PRAGMA busy_timeout = 0", [])?
  a = sequence.db
  let _ = sequence.result?
  let begin_a = run_sql(a, "BEGIN", [])?
  a = begin_a.db
  let _ = begin_a.result?
  let insert_a = run_sql(a, "INSERT INTO t VALUES(2, 'two')", [])?
  a = insert_a.db
  let _ = insert_a.result?
  let visible_b = run_sql(b, "SELECT count(*) FROM t", [])?
  b = visible_b.db
  stats = compare_rows(stats, "locks.uncommitted_old_reader", [[value.SqlInt(1)]], visible_b.result?.rows)
  let sql_uncommitted = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
  stats = compare_rows(stats, "locks.uncommitted_sqlite_reader", [[value.SqlInt(1)]], sql_uncommitted)
  let b_write = run_sql(b, "INSERT INTO t VALUES(3, 'three')", [])?
  b = b_write.db
  match b_write.result {
    Ok(_) => stats = note_bool(stats, "locks.b_write_busy", false, "error", "ok"),
    Err(error) => {
      stats = expect_db_error(stats, "locks.b_write_busy", error, 5, "database is locked")
    }
  }
  match try { sq.execute("INSERT INTO t VALUES(9, 'sqlite_busy')")? } {
    Ok(_) => stats = note_bool(stats, "locks.sqlite_write_busy", false, "error", "ok"),
    Err(error) => {
      stats = check_int(stats, "locks.sqlite_write_busy.code", 5, sqlite_error_code(error.message))
      stats = check_text(stats, "locks.sqlite_write_busy.message", "database is locked", sqlite_core_message(error.message))
    }
  }
  let rollback_a = run_sql(a, "ROLLBACK", [])?
  a = rollback_a.db
  let _ = rollback_a.result?
  let b_after = run_sql(b, "INSERT INTO t VALUES(3, 'three')", [])?
  b = b_after.db
  stats = check_int(stats, "locks.b_write_after_rollback", 1, b_after.result?.connection.changes)
  let count_b = run_sql(b, "SELECT count(*) FROM t", [])?
  b = count_b.db
  stats = compare_rows(stats, "locks.count_after_b", [[value.SqlInt(2)]], count_b.result?.rows)
  let sql_count = sqlite_query_rows(sq, "SELECT count(*) FROM t", [])?
  stats = compare_rows(stats, "locks.sqlite_count_after_b", [[value.SqlInt(2)]], sql_count)

  let tx1 = run_sql(a, "BEGIN IMMEDIATE", [])?
  a = tx1.db
  let _ = tx1.result?
  let ins1 = run_sql(a, "INSERT INTO t VALUES(4, 'four')", [])?
  a = ins1.db
  let _ = ins1.result?
  let sp = run_sql(a, "SAVEPOINT s", [])?
  a = sp.db
  let _ = sp.result?
  let ins5 = run_sql(a, "INSERT INTO t VALUES(5, 'five')", [])?
  a = ins5.db
  let _ = ins5.result?
  let to_s = run_sql(a, "ROLLBACK TO s", [])?
  a = to_s.db
  let _ = to_s.result?
  let release = run_sql(a, "RELEASE s", [])?
  a = release.db
  let _ = release.result?
  let commit1 = run_sql(a, "COMMIT", [])?
  a = commit1.db
  let _ = commit1.result?
  let ids = run_sql(b, "SELECT id FROM t ORDER BY id", [])?
  b = ids.db
  stats = compare_rows(stats, "locks.savepoint_commit_ids", [[value.SqlInt(1)], [value.SqlInt(3)], [value.SqlInt(4)]], ids.result?.rows)

  let tx2 = run_sql(a, "BEGIN", [])?
  a = tx2.db
  let _ = tx2.result?
  let ins6 = run_sql(a, "INSERT INTO t VALUES(6, 'six')", [])?
  a = ins6.db
  let _ = ins6.result?
  let _ = file.close(a)?
  let recount = run_sql(b, "SELECT count(*) FROM t", [])?
  b = recount.db
  stats = compare_rows(stats, "locks.close_rolls_back", [[value.SqlInt(3)]], recount.result?.rows)
  let integrity_b = run_sql(b, "PRAGMA integrity_check", [])?
  b = integrity_b.db
  stats = compare_rows(stats, "locks.integrity_after_close", [[value.SqlText(bytes.from_text("ok"))]], integrity_b.result?.rows)

  let sql_begin = try { sq.begin(mode: .Immediate)? }
  match sql_begin {
    Ok(_) => {
      let b_busy = run_sql(b, "INSERT INTO t VALUES(7, 'seven')", [])?
      b = b_busy.db
      match b_busy.result {
        Ok(_) => stats = note_bool(stats, "locks.engine_busy_on_sqlite", false, "error", "ok"),
        Err(error) => stats = expect_db_error(stats, "locks.engine_busy_on_sqlite", error, 5, "database is locked")
      }
      let _ = sq.rollback()?
    },
    Err(error) => { fail f"SQLite begin immediate failed: {error.message}" }
  }
  let b_after_sqlite = run_sql(b, "INSERT INTO t VALUES(7, 'seven')", [])?
  b = b_after_sqlite.db
  stats = check_int(stats, "locks.engine_after_sqlite_release", 1, b_after_sqlite.result?.connection.changes)

  var a2 = file.open(pth, conn.OpenReadWrite, limits())?
  let a2_begin = run_sql(a2, "BEGIN IMMEDIATE", [])?
  a2 = a2_begin.db
  let _ = a2_begin.result?
  match try { sq.execute("INSERT INTO t VALUES(8, 'eight')")? } {
    Ok(_) => stats = note_bool(stats, "locks.sqlite_busy_on_engine", false, "error", "ok"),
    Err(error) => stats = check_int(stats, "locks.sqlite_busy_on_engine.code", 5, sqlite_error_code(error.message))
  }
  let _ = file.close(a2)?
  match try { sq.execute("INSERT INTO t VALUES(8, 'eight')")? } {
    Ok(_) => stats = check_bool(stats, "locks.sqlite_after_engine_close", true, true),
    Err(error) => stats = note_bool(stats, "locks.sqlite_after_engine_close", false, "ok", error.message)
  }
  let final_ids = run_sql(b, "SELECT id FROM t ORDER BY id", [])?
  b = final_ids.db
  stats = compare_rows(stats, "locks.final_ids", [[value.SqlInt(1)], [value.SqlInt(3)], [value.SqlInt(4)], [value.SqlInt(7)], [value.SqlInt(8)]], final_ids.result?.rows)
  let _ = file.close(b)?
  sq.close()?
  Ok(stats)
}

proc check_busy_timeout(exe: Path, script: Path, dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "busy.db"
  var db = file.open(pth, conn.OpenCreate, limits())?
  let create = run_sql(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = create.db
  let _ = create.result?
  let _ = file.close(db)?

  let ready1 = dir / "busy_engine.ready"
  let _ = ready1.unlink()
  var parent = file.open(pth, conn.OpenReadWrite, limits())?
  let outcome1 = env ({ FR_CHILD: "holder", FR_HOLDER: "engine", FR_DB: pth.display(), FR_READY: ready1.display(), FR_HOLD_MS: "900" }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready1, 120000)?
    var inner = zero_stats()
    var current = parent
    let busy = run_sql(current, "INSERT INTO t VALUES(100, 'wait')", [])?
    current = busy.db
    match busy.result {
      Ok(_) => inner = note_bool(inner, "busy.engine.zero_timeout", false, "error", "ok"),
      Err(error) => inner = expect_db_error(inner, "busy.engine.zero_timeout", error, 5, "database is locked")
    }
    let set_timeout = run_sql(current, "PRAGMA busy_timeout = 3000", [])?
    current = set_timeout.db
    inner = compare_rows(inner, "busy.engine.set_timeout", [[value.SqlInt(3000)]], set_timeout.result?.rows)
    let started = time.monotonic()?
    let waited = run_sql(current, "INSERT INTO t VALUES(100, 'wait')", [])?
    current = waited.db
    let finished = time.monotonic()?
    match waited.result {
      Ok(step) => inner = check_int(inner, "busy.engine.waited_changes", 1, step.connection.changes),
      Err(error) => inner = note_bool(inner, "busy.engine.waited", false, "ok", error_text(error))
    }
    inner = check_bool(inner, "busy.engine.waited_at_least_once", (finished - started) / 1000000 >= 50, true)
    let status = wait child?
    reaped = true
    inner = check_bool(inner, "busy.engine.child_ok", status.ok, true)
    BusyOutcome(stats: inner, db: current)
  }?
  stats = add_stats(stats, outcome1.stats)
  parent = outcome1.db

  let ready2 = dir / "busy_sqlite.ready"
  let _ = ready2.unlink()
  let outcome2 = env ({ FR_CHILD: "holder", FR_HOLDER: "sqlite", FR_DB: pth.display(), FR_READY: ready2.display(), FR_HOLD_MS: "900" }) {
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
    var current = parent
    let started = time.monotonic()?
    let waited = run_sql(current, "INSERT INTO t VALUES(101, 'sqwait')", [])?
    current = waited.db
    let finished = time.monotonic()?
    match waited.result {
      Ok(step) => inner = check_int(inner, "busy.sqlite.waited_changes", 1, step.connection.changes),
      Err(error) => inner = note_bool(inner, "busy.sqlite.waited", false, "ok", error_text(error))
    }
    inner = check_bool(inner, "busy.sqlite.waited_at_least_once", (finished - started) / 1000000 >= 50, true)
    let status = wait child?
    reaped = true
    inner = check_bool(inner, "busy.sqlite.child_ok", status.ok, true)
    BusyOutcome(stats: inner, db: current)
  }?
  stats = add_stats(stats, outcome2.stats)
  parent = outcome2.db
  let count = run_sql(parent, "SELECT count(*) FROM t", [])?
  parent = count.db
  stats = compare_rows(stats, "busy.final_count", [[value.SqlInt(2)]], count.result?.rows)
  let _ = file.close(parent)?
  Ok(stats)
}

proc check_alternating(dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "turns.db"
  let jp = dir / "turns.db-journal"
  {
    let sq = sqlite.open(pth, mode: .Create, busy_timeout: 5000ms)?
    let _ = sq.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, writer TEXT, round INTEGER, payload TEXT)")?
    sq.close()?
  }
  var db = file.open(pth, conn.OpenReadWrite, limits(), conn.UnsafeNonDurable)?
  let set_sync = run_sql(db, "PRAGMA synchronous = OFF", [])?
  db = set_sync.db
  let _ = set_sync.result?
  let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 5000ms)?
  let _ = sq.execute("PRAGMA synchronous = OFF")?
  var random_state = SEED
  var round = 0
  while round < ROUNDS {
    random_state = next_random(random_state)
    let payload = f"p{(random_state % 9973)}r{round}"
    let sql_id = round * 2 + 1
    let engine_id = round * 2 + 2
    sqlite_exec_retry(sq, "INSERT INTO t VALUES(?, ?, ?, ?)", [sql_id, "sqlite", round, payload])
    stats = sqlite_integrity(stats, f"turns.{round}.sqlite_integrity", sq)?
    let engine_insert = run_sql(db, "INSERT INTO t VALUES(?, ?, ?, ?)", [value.SqlInt(engine_id), value.SqlText(bytes.from_text("engine")), value.SqlInt(round), value.SqlText(bytes.from_text(payload))])?
    db = engine_insert.db
    match engine_insert.result {
      Ok(step) => stats = check_int(stats, f"turns.{round}.engine_changes", 1, step.connection.changes),
      Err(error) => stats = note_bool(stats, f"turns.{round}.engine_insert", false, "ok", error_text(error))
    }
    let engine_check = run_sql(db, "PRAGMA integrity_check", [])?
    db = engine_check.db
    stats = compare_rows(stats, f"turns.{round}.engine_integrity", [[value.SqlText(bytes.from_text("ok"))]], engine_check.result?.rows)
    stats = check_bool(stats, f"turns.{round}.journal_absent", jp.exists() ?? true, false)
    let engine_count = run_sql(db, "SELECT count(*) FROM t", [])?
    db = engine_count.db
    let sql_count = sqlite_query_retry(sq, "SELECT count(*) FROM t", [])?
    stats = compare_rows(stats, f"turns.{round}.count", sql_count, engine_count.result?.rows)
    round += 1
  }
  let sql_all = sqlite_query_rows(sq, "SELECT id, writer, round, payload FROM t ORDER BY id", [])?
  let engine_all = run_sql(db, "SELECT id, writer, round, payload FROM t ORDER BY id", [])?
  db = engine_all.db
  stats = compare_rows(stats, "turns.final_rows", sql_all, engine_all.result?.rows)
  let final_check = run_sql(db, "PRAGMA integrity_check", [])?
  db = final_check.db
  stats = compare_rows(stats, "turns.final_integrity", [[value.SqlText(bytes.from_text("ok"))]], final_check.result?.rows)
  stats = sqlite_integrity(stats, "turns.final_sqlite_integrity", sq)?
  let _ = file.close(db)?
  sq.close()?
  Ok(stats)
}

proc check_concurrent(exe: Path, script: Path, dir: Path, stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let pth = dir / "concurrent.db"
  let jp = dir / "concurrent.db-journal"
  let ready = dir / "concurrent.ready"
  let start = dir / "concurrent.start"
  let result_path = dir / "concurrent.result"
  let _ = ready.unlink()
  let _ = start.unlink()
  let _ = result_path.unlink()
  {
    let setup = sqlite.open(pth, mode: .Create, busy_timeout: 0ms)?
    let _ = setup.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, writer TEXT, round INTEGER, payload TEXT)")?
    setup.close()?
  }
  let parent_stats = env ({ FR_CHILD: "writer", FR_DB: pth.display(), FR_READY: ready.display(), FR_START: start.display(), FR_RESULT: result_path.display(), FR_ROUNDS: f"{ROUNDS}" }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready, 120000)?
    let sq = sqlite.open(pth, mode: .ReadWrite, busy_timeout: 10000ms)?
    let _ = sq.execute("PRAGMA synchronous = OFF")?
    start.write("go")?
    var inner = zero_stats()
    var random_state = SEED + 7
    var round = 0
    while round < ROUNDS {
      random_state = next_random(random_state)
      let id = round + 1
      sqlite_exec_retry(sq, "INSERT INTO t VALUES(?, ?, ?, ?)", [id, "sqlite-parent", round, f"sp{(random_state % 7919)}"])
      let check_rows = sqlite_query_retry(sq, "PRAGMA integrity_check", [])?
      inner = check_int(inner, "concurrent.parent." + f"{round}" + ".integrity_rows", 1, check_rows.len())
      var ok_text = ""
      if check_rows.len() > 0 and check_rows[0].len() > 0 {
        ok_text = value_text(check_rows[0][0])
      }
      inner = check_text(inner, "concurrent.parent." + f"{round}" + ".integrity_ok", "ok", ok_text)
      round += 1
    }
    let status = wait child?
    reaped = true
    inner = check_bool(inner, "concurrent.child_ok", status.ok, true)
    let receipt = result_path.read_text()?
    let child_comparisons = parse_int_after(receipt, "comparisons=")
    let child_rows = parse_int_after(receipt, "rows=")
    inner = check_bool(inner, "concurrent.child_receipt_ok", receipt.starts_with("ok"), true)
    inner = check_int(inner, "concurrent.child_rows", ROUNDS, child_rows)
    var with_child = inner
    with_child.comparisons += child_comparisons
    sq.close()?
    with_child
  }?
  stats = add_stats(stats, parent_stats)
  let sq = sqlite.open(pth, mode: .ReadOnly, busy_timeout: 0ms)?
  let sql_all = sqlite_query_rows(sq, "SELECT id, writer, round, payload FROM t ORDER BY id", [])?
  var db = file.open(pth, conn.OpenReadOnly, limits())?
  let engine_all = run_sql(db, "SELECT id, writer, round, payload FROM t ORDER BY id", [])?
  db = engine_all.db
  stats = compare_rows(stats, "concurrent.final_rows", sql_all, engine_all.result?.rows)
  stats = check_int(stats, "concurrent.final_count", ROUNDS * 2, sql_all.len())
  let count_engine = run_sql(db, "SELECT count(*) FROM t", [])?
  db = count_engine.db
  stats = compare_rows(stats, "concurrent.final_count_engine", [[value.SqlInt(ROUNDS * 2)]], count_engine.result?.rows)
  let by_writer = sqlite_query_rows(sq, "SELECT writer, count(*) FROM t GROUP BY writer ORDER BY writer", [])?
  let grouped = run_sql(db, "SELECT writer, count(*) FROM t GROUP BY writer ORDER BY writer", [])?
  db = grouped.db
  stats = compare_rows(stats, "concurrent.writer_counts", by_writer, grouped.result?.rows)
  stats = sqlite_integrity(stats, "concurrent.final_sqlite_integrity", sq)?
  let final_engine = run_sql(db, "PRAGMA integrity_check", [])?
  db = final_engine.db
  stats = compare_rows(stats, "concurrent.final_engine_integrity", [[value.SqlText(bytes.from_text("ok"))]], final_engine.result?.rows)
  stats = check_bool(stats, "concurrent.journal_absent", jp.exists() ?? true, false)
  let _ = file.close(db)?
  sq.close()?
  Ok(stats)
}

pure parse_int_after(text: Str, marker: Str) -> Int {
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

proc negative_control() -> Stats {
  let stats = check_text(zero_stats(), "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc run_holder() -> Result[Unit] {
  let holder = env.get_or("FR_HOLDER", "")?
  let db_path = fp"{env.get_or("FR_DB", "")?}"
  let ready_path = fp"{env.get_or("FR_READY", "")?}"
  let hold_ms = env.int("FR_HOLD_MS", 0)?
  if holder == "engine" {
    var db = file.open(db_path, conn.OpenReadWrite, limits())?
    let begin = child_step(db, "BEGIN IMMEDIATE", [])?
    db = begin.db
    let _ = begin.result?
    ready_path.write("ready")?
    time.sleep(time.millis(hold_ms))?
    let rollback = child_step(db, "ROLLBACK", [])?
    db = rollback.db
    let _ = rollback.result?
    let _ = file.close(db)?
    return Ok(())
  }
  if holder == "sqlite" {
    let db = sqlite.open(db_path, mode: .ReadWrite, busy_timeout: 0ms)?
    let _ = db.begin(mode: .Immediate)?
    ready_path.write("ready")?
    time.sleep(time.millis(hold_ms))?
    let _ = db.rollback()?
    db.close()?
    return Ok(())
  }
  fail f"unknown holder {holder}"
}

proc run_writer() -> Result[Unit] {
  let db_path = fp"{env.get_or("FR_DB", "")?}"
  let ready_path = fp"{env.get_or("FR_READY", "")?}"
  let start_path = fp"{env.get_or("FR_START", "")?}"
  let result_path = fp"{env.get_or("FR_RESULT", "")?}"
  let rounds = env.int("FR_ROUNDS", ROUNDS)?
  var db = file.open(db_path, conn.OpenReadWrite, limits(), conn.UnsafeNonDurable)?
  let set_timeout = child_step(db, "PRAGMA busy_timeout = 10000", [])?
  db = set_timeout.db
  let _ = set_timeout.result?
  let set_sync = child_step(db, "PRAGMA synchronous = OFF", [])?
  db = set_sync.db
  let _ = set_sync.result?
  ready_path.write("ready")?
  wait_for_path(start_path, 120000)?
  var comparisons = 0
  var inserted = 0
  var random_state = SEED + 13
  var round = 0
  while round < rounds {
    random_state = next_random(random_state)
    let id = 1000000 + round
    let payload = f"cp{(random_state % 6151)}"
    let ins = child_step(db, "INSERT INTO t VALUES(?, ?, ?, ?)", [value.SqlInt(id), value.SqlText(bytes.from_text("engine-child")), value.SqlInt(round), value.SqlText(bytes.from_text(payload))])?
    db = ins.db
    let _ = ins.result?
    comparisons += 1
    let check = child_step(db, "PRAGMA integrity_check", [])?
    db = check.db
    let checked = check.result?
    if checked.rows.len() != 1 or checked.rows[0].len() < 1 or value_key(checked.rows[0][0]) != value_key(value.SqlText(bytes.from_text("ok"))) {
      fail "child integrity_check did not return ok"
    }
    comparisons += 2
    let sel = child_step(db, "SELECT writer, round FROM t WHERE id = ?", [value.SqlInt(id)])?
    db = sel.db
    let selected = sel.result?
    if selected.rows.len() != 1 or selected.rows[0].len() != 2 or value_key(selected.rows[0][0]) != value_key(value.SqlText(bytes.from_text("engine-child"))) or value_key(selected.rows[0][1]) != value_key(value.SqlInt(round)) {
      fail "child row readback mismatch"
    }
    comparisons += 3
    inserted += 1
    round += 1
  }
  let _ = file.close(db)?
  result_path.write(f"ok comparisons={comparisons} rows={inserted}")?
  Ok(())
}

proc main() {
  let child_mode = env.get_or("FR_CHILD", "")?
  if child_mode == "holder" {
    run_holder()?
    return
  }
  if child_mode == "writer" {
    run_writer()?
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
  stats = check_modes(dir, stats)?
  stats = check_typed_roundtrip(dir, stats)?
  stats = check_schema_refresh(dir, stats)?
  stats = check_transactions_and_locks(dir, stats)?
  stats = check_busy_timeout(exe, script, dir, stats)?
  stats = check_alternating(dir, stats)?
  stats = check_concurrent(exe, script, dir, stats)?
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"file reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches} negative_controls={negative.comparisons}"
  print "file reference ok"
}
