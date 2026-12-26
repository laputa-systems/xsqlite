##! Reference tests for WAL crash recovery through the engine's file connections against SQLite 3.54.1: WAL images truncated at every header, frame and mid-frame boundary, missing, empty, zeroed, mismatched, checksum-damaged and truncated wal-index files are reopened through src/api/file.xsh WAL connections and by SQLite with equal rows and PRAGMA integrity_check ok. Acknowledged commits survive every truncated prefix, engine writes after recovery interoperate with SQLite, checkpoints in all four modes run over recovered WAL images, and a negative control catches a wrong expectation.

use bytes
use sqlite
use src.api.file as file
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.io.wal_format
use src.sql.parser

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int}
type Trial = {db: file.Database, result: Result[file.StepResult, failure.DbError]}
type RowCheck = {integrity: Str, rows: List[Str]}
type QueryRows = {db: file.Database, rows: List[Str]}
type WalImage = {db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes, states: List[List[Str]], commit_frames: List[Int]}
type ShmCase = {label: Str, data: Bytes?}
type SqlCell = Union[Int, Float, Str, Bytes]?

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0)
}

proc note(stats_in: Stats, label: Str, ok: Bool, detail: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.mismatches += 1
    if stats.reported < 32 {
      stats.reported += 1
      print f"MISMATCH {label}: {detail}"
    }
  }
  stats
}

proc check_bool(stats: Stats, label: Str, expected: Bool, actual: Bool) -> Stats {
  note(stats, label, expected == actual, f"expected {expected} actual {actual}")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, label, expected == actual, f"expected {expected} actual {actual}")
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, label, expected == actual, f"expected [{expected}] actual [{actual}]")
}

proc check_rows(stats: Stats, label: Str, expected: List[Str], actual: List[Str]) -> Stats {
  if expected.len() != actual.len() {
    return note(stats, label, false, f"row count expected={expected.len()} actual={actual.len()}")
  }
  var index = 0
  while index < expected.len() {
    if expected[index] != actual[index] {
      return note(stats, label, false, f"row {index} expected={expected[index]} actual={actual[index]}")
    }
    index += 1
  }
  note(stats, label, true, "")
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

pure sqlite_cell_key(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic == null { return "n" }
  if dynamic is Int { return "i" + f"{dynamic}" }
  if dynamic is Float { return "r" + real_bits(dynamic).hex() }
  if dynamic is Str { return "t" + bytes.from_text(dynamic).hex() }
  if dynamic is Bytes { return "b" + dynamic.hex() }
  "?"
}

proc pattern_bytes(length: Int, seed: Int) -> Result[Bytes] {
  if length <= 0 { return Ok(bytes.from_text("")) }
  var values: List[Int] = []
  var index = 0
  while index < length {
    values += [(seed * 31 + index * 37 + (index / 7) * 11) % 256]
    index += 1
  }
  bytes.from_ints(values)
}

proc sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc remove_path(path: Path) {
  match path.unlink() {
    Ok(_) => {}
    Err(_) => {}
  }
}

proc clean_db(path: Path) {
  remove_path(path)
  for suffix in ["-wal", "-shm", "-journal"] {
    remove_path(fp"{path.display()}{suffix}")
  }
}

proc clean_sidecars(path: Path) {
  for suffix in ["-wal", "-shm", "-journal"] {
    remove_path(fp"{path.display()}{suffix}")
  }
}

proc parse_one(sql: Str) -> Result[ast.Parsed] {
  let maybe = parser.parse_next(sql, lim())?
  if maybe == null { fail "empty test statement" }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc run_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let parsed = parse_one(sql)?
  let call = file.step(db, parsed, params)
  Ok(Trial(db: call.database, result: call.result))
}

proc must_sql(db: file.Database, sql: Str, params: List[value.Value]) -> Result[Trial] {
  let trial = run_sql(db, sql, params)?
  match trial.result {
    Ok(_) => Ok(trial),
    Err(error) => Err(error)
  }
}

proc rows_from_step(rows: List[List[value.Value]]) -> List[Str] {
  var keys: List[Str] = []
  for row in rows {
    var key = ""
    for cell in row {
      if key != "" { key = key + "|" }
      key = key + value_key(cell)
    }
    keys += [key]
  }
  keys
}

proc query_engine_rows(db: file.Database, sql: Str) -> Result[QueryRows] {
  let trial = must_sql(db, sql, [])?
  let step = match trial.result {
    Ok(value) => value,
    Err(_) => { fail "query failed" }
  }
  Ok(QueryRows(db: trial.db, rows: rows_from_step(step.rows)))
}

proc query_engine_integrity(db: file.Database) -> Result[Str] {
  let trial = must_sql(db, "PRAGMA integrity_check", [])?
  let step = match trial.result {
    Ok(value) => value,
    Err(_) => { fail "integrity query failed" }
  }
  if step.rows.len() != 1 or step.rows[0].len() != 1 {
    return Ok("unexpected integrity rows")
  }
  match step.rows[0][0] {
    value.SqlText(data) => Ok(data.decode_lossy()),
    else => Ok("unexpected integrity type")
  }
}

proc engine_check(path: Path) -> Result[RowCheck] {
  let db = file.open(path, conn.OpenReadWrite, lim())?
  let rows_call = query_engine_rows(db, "SELECT id, v, b FROM t ORDER BY id")?
  let integrity = query_engine_integrity(rows_call.db)?
  let closed = file.close(rows_call.db)
  match closed {
    Err(error) => Err(error),
    Ok(_) => Ok(RowCheck(integrity: integrity, rows: rows_call.rows))
  }
}

proc sqlite_rows_keys(sqlite_db: SqliteDb, sql: Str) -> Result[List[Str]] {
  let answer = sqlite_db.query(sql, [])?
  var rows: List[Str] = []
  for row in answer.rows {
    var key = ""
    for cell in row {
      if key != "" { key = key + "|" }
      key = key + sqlite_cell_key(cell)
    }
    rows += [key]
  }
  Ok(rows)
}

proc sqlite_integrity(sqlite_db: SqliteDb) -> Result[Str] {
  let answer = sqlite_db.query("PRAGMA integrity_check", [])?
  if answer.rows.len() != 1 or answer.rows[0].len() != 1 {
    return Ok("unexpected integrity rows")
  }
  let cell: Any = answer.rows[0][0]
  if cell is Str { return Ok(cell) }
  Ok("unexpected integrity type")
}

proc sqlite_check(path: Path) -> Result[RowCheck] {
  let db = sqlite.open(path, mode: .ReadWrite, busy_timeout: 0ms)?
  let integrity = sqlite_integrity(db)?
  let rows = sqlite_rows_keys(db, "SELECT id, v, b FROM t ORDER BY id")?
  db.close()?
  Ok(RowCheck(integrity: integrity, rows: rows))
}

proc write_image(path: Path, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes?) {
  clean_db(path)
  path.write(db_bytes)?
  if wal_bytes.len() > 0 {
    sidecar(path, "-wal").write(wal_bytes)?
  }
  if shm_bytes != null {
    let shm = shm_bytes ?? b""
    sidecar(path, "-shm").write(shm)?
  }
  Ok(())
}

proc check_image(stats_in: Stats, dir: Path, label: Str, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes?, expected_rows: List[Str]) -> Result[Stats] {
  var stats = stats_in
  stats.cases += 1
  let eng_path = dir / f"{label}_engine.db"
  let sql_path = dir / f"{label}_sqlite.db"
  write_image(eng_path, db_bytes, wal_bytes, shm_bytes)?
  write_image(sql_path, db_bytes, wal_bytes, shm_bytes)?
  var eng_ok = false
  var eng_integrity = ""
  var eng_rows: List[Str] = []
  match try { engine_check(eng_path)? } {
    Ok(value) => {
      eng_ok = true
      eng_integrity = value.integrity
      eng_rows = value.rows
    },
    Err(error) => { stats = note(stats, label + ".engine_open", false, error.message) }
  }
  var sql_ok = false
  var sql_integrity = ""
  var sql_rows: List[Str] = []
  match try { sqlite_check(sql_path)? } {
    Ok(value) => {
      sql_ok = true
      sql_integrity = value.integrity
      sql_rows = value.rows
    },
    Err(error) => { stats = note(stats, label + ".sqlite_open", false, error.message) }
  }
  if eng_ok {
    stats = check_text(stats, label + ".engine_integrity", "ok", eng_integrity)
    stats = check_rows(stats, label + ".engine_rows", expected_rows, eng_rows)
  }
  if sql_ok {
    stats = check_text(stats, label + ".sqlite_integrity", "ok", sql_integrity)
    stats = check_rows(stats, label + ".sqlite_rows", expected_rows, sql_rows)
  }
  if eng_ok and sql_ok {
    stats = check_rows(stats, label + ".engine_vs_sqlite", sql_rows, eng_rows)
  }
  Ok(stats)
}

proc sqlite_wal_base(path: Path, page_size: Int, rows: Int) -> Result[Unit] {
  clean_db(path)
  let db = sqlite.open(path, mode: .Create, busy_timeout: 5000ms)?
  let _ = db.execute(f"PRAGMA page_size = {page_size}")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB)")?
  var index = 1
  while index <= rows {
    let blob = pattern_bytes(24 + index * 8, index)?
    let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [index, f"base-{index}", blob])?
    index += 1
  }
  let _ = db.query("PRAGMA journal_mode = WAL")?
  let _ = db.close()?
  clean_sidecars(path)
  Ok(())
}

proc build_engine_wal(dir: Path, page_size: Int) -> Result[WalImage] {
  let path = dir / f"engine_wal_{page_size}.db"
  sqlite_wal_base(path, page_size, 3)?
  let base_copy = dir / f"engine_wal_basecopy_{page_size}.db"
  write_image(base_copy, path.read_bytes()?, b"", null)?
  let base_check = sqlite_check(base_copy)?
  if base_check.integrity != "ok" {
    return Err(failure.DbError.Misuse(message: "SQLite WAL base integrity is not ok"))
  }
  var states: List[List[Str]] = [base_check.rows]
  var db = file.open(path, conn.OpenReadWrite, lim())?
  let auto = must_sql(db, "PRAGMA wal_autocheckpoint = 0", [])?
  db = auto.db
  let insert4 = must_sql(db, "INSERT INTO t VALUES(?, ?, ?)", [value.SqlInt(4), value.SqlText(bytes.from_text("four")), value.SqlBlob(pattern_bytes(200, 4)?)])?
  db = insert4.db
  let rows1 = query_engine_rows(db, "SELECT id, v, b FROM t ORDER BY id")?
  db = rows1.db
  states += [rows1.rows]
  let begin2 = must_sql(db, "BEGIN", [])?
  db = begin2.db
  let insert5 = must_sql(db, "INSERT INTO t VALUES(?, ?, ?)", [value.SqlInt(5), value.SqlText(bytes.from_text("five")), value.SqlBlob(pattern_bytes(900, 5)?)])?
  db = insert5.db
  let update1 = must_sql(db, "UPDATE t SET v = ? WHERE id = ?", [value.SqlText(bytes.from_text("one-updated")), value.SqlInt(1)])?
  db = update1.db
  let commit2 = must_sql(db, "COMMIT", [])?
  db = commit2.db
  let rows2 = query_engine_rows(db, "SELECT id, v, b FROM t ORDER BY id")?
  db = rows2.db
  states += [rows2.rows]
  let begin3 = must_sql(db, "BEGIN", [])?
  db = begin3.db
  let delete2 = must_sql(db, "DELETE FROM t WHERE id = ?", [value.SqlInt(2)])?
  db = delete2.db
  let insert6 = must_sql(db, "INSERT INTO t VALUES(?, ?, ?)", [value.SqlInt(6), value.SqlText(bytes.from_text("six")), value.SqlBlob(pattern_bytes(1200, 6)?)])?
  db = insert6.db
  let commit3 = must_sql(db, "COMMIT", [])?
  db = commit3.db
  let rows3 = query_engine_rows(db, "SELECT id, v, b FROM t ORDER BY id")?
  db = rows3.db
  states += [rows3.rows]
  let wal_bytes = sidecar(path, "-wal").read_bytes()?
  let db_bytes = path.read_bytes()?
  let shm_path = sidecar(path, "-shm")
  var shm_bytes = b""
  if shm_path.exists() ?? false {
    shm_bytes = shm_path.read_bytes()?
  }
  let _ = file.close(db)?
  let scan = wal_format.recover(wal_bytes)?
  var commit_frames: List[Int] = []
  for frame in scan.frames {
    if frame.commit { commit_frames += [frame.index] }
  }
  if commit_frames.len() != 3 {
    return Err(failure.DbError.Misuse(message: f"engine WAL has {commit_frames.len()} commit frames, expected 3"))
  }
  Ok(WalImage(db_bytes: db_bytes, wal_bytes: wal_bytes, shm_bytes: shm_bytes, states: states, commit_frames: commit_frames))
}

proc expected_for_prefix(states: List[List[Str]], wal_prefix: Bytes) -> Result[List[Str]] {
  let scan = wal_format.recover(wal_prefix)?
  var commits = 0
  for frame in scan.frames {
    if frame.commit { commits += 1 }
  }
  if commits >= states.len() {
    return Ok(states[states.len() - 1])
  }
  Ok(states[commits])
}

proc check_prefixes(stats_in: Stats, dir: Path, page_size: Int, image: WalImage) -> Result[Stats] {
  var stats = stats_in
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  let complete = (image.wal_bytes.len() - wal_format.WAL_HEADER_SIZE) / stride
  var lengths: List[Int] = [0, 1, 16, 31, wal_format.WAL_HEADER_SIZE]
  var frame = 1
  while frame <= complete {
    let before = wal_format.WAL_HEADER_SIZE + (frame - 1) * stride
    lengths += [before, before + 12, before + wal_format.WAL_FRAME_HEADER_SIZE + page_size / 2, before + stride]
    frame += 1
  }
  var seen: Map[Bool] = {}
  var index = 0
  while index < lengths.len() {
    let length = lengths[index]
    let key = f"{length}"
    if !(key in seen) {
      seen[key] = true
      let prefix = image.wal_bytes[..length]
      let expected = expected_for_prefix(image.states, prefix)?
      stats = check_image(stats, dir, f"prefix_{page_size}_{length}", image.db_bytes, prefix, null, expected)?
    }
    index += 1
  }
  Ok(stats)
}

proc flip_byte(data: Bytes, index: Int) -> Result[Bytes] {
  if index < 0 or index >= data.len() { return Ok(data) }
  let current = data.byte_at(index) ?? 0
  let next = if current == 255 { 0 } else { current + 1 }
  Ok(bytes.concat([data[..index], bytes.from_ints([next])?, data[index + 1..]]))
}

proc zero_prefix(data: Bytes, count: Int) -> Result[Bytes] {
  let take = if count > data.len() { data.len() } else { count }
  Ok(bytes.concat([bytes.zero(take)?, data[take..]]))
}

proc shm_variants(image: WalImage) -> Result[List[ShmCase]] {
  var variants: List[ShmCase] = [
    ShmCase(label: "missing", data: null),
    ShmCase(label: "empty", data: b""),
    ShmCase(label: "zeros", data: bytes.zero(32)?),
  ]
  if image.shm_bytes.len() >= 100 {
    variants += [ShmCase(label: "valid", data: image.shm_bytes)]
    variants += [ShmCase(label: "dirty_header", data: zero_prefix(image.shm_bytes, 48)?)]
    variants += [ShmCase(label: "copy_mismatch", data: flip_byte(image.shm_bytes, 0)?)]
    variants += [ShmCase(label: "bad_checksum", data: flip_byte(image.shm_bytes, 40)?)]
    variants += [ShmCase(label: "truncated_shm", data: image.shm_bytes[..100])]
  }
  Ok(variants)
}

proc check_shm_and_writes(stats_in: Stats, dir: Path, page_size: Int, image: WalImage) -> Result[Stats] {
  var stats = stats_in
  let final_rows = image.states[image.states.len() - 1]
  let variants = shm_variants(image)?
  for variant in variants {
    stats = check_image(stats, dir, f"shm_{page_size}_{variant.label}", image.db_bytes, image.wal_bytes, variant.data, final_rows)?
  }
  let write_path = dir / f"write_after_recovery_{page_size}.db"
  write_image(write_path, image.db_bytes, image.wal_bytes, null)?
  let blob7 = pattern_bytes(300, 7)?
  {
    var db = file.open(write_path, conn.OpenReadWrite, lim())?
    let insert7 = must_sql(db, "INSERT INTO t VALUES(?, ?, ?)", [value.SqlInt(7), value.SqlText(bytes.from_text("after-recovery")), value.SqlBlob(blob7)])?
    db = insert7.db
    let _ = file.close(db)?
  }
  let row7 = value_key(value.SqlInt(7)) + "|" + value_key(value.SqlText(bytes.from_text("after-recovery"))) + "|" + value_key(value.SqlBlob(blob7))
  let expected_after = final_rows + [row7]
  stats = check_image(stats, dir, f"write_after_recovery_{page_size}", write_path.read_bytes()?, sidecar(write_path, "-wal").read_bytes()?, null, expected_after)?
  let modes = ["PASSIVE", "FULL", "RESTART", "TRUNCATE"]
  for mode in modes {
    let cp_path = dir / f"checkpoint_after_recovery_{page_size}_{mode}.db"
    write_image(cp_path, image.db_bytes, image.wal_bytes, null)?
    {
      var db = file.open(cp_path, conn.OpenReadWrite, lim())?
      let cp = must_sql(db, f"PRAGMA wal_checkpoint({mode})", [])?
      db = cp.db
      let _ = file.close(db)?
    }
    stats = check_image(stats, dir, f"checkpoint_{page_size}_{mode}", cp_path.read_bytes()?, sidecar(cp_path, "-wal").read_bytes()?, null, final_rows)?
  }
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_text(zero_stats(), "negative_control", "ok", "wrong")
  assert stats.comparisons == 1 and stats.mismatches == 1, "deliberate wrong expectation is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main(...argv: List[Str]) {
  let base = p".work/tmp"
  base.mkdir() ?? { |_| () }
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  var stats = zero_stats()
  let page_sizes = [512, 4096]
  for page_size in page_sizes {
    let image = build_engine_wal(dir, page_size)?
    stats.cases += 1
    stats = check_text(stats, f"full_{page_size}.commit_frames", "3", f"{image.commit_frames.len()}")
    stats = check_image(stats, dir, f"full_{page_size}", image.db_bytes, image.wal_bytes, null, image.states[image.states.len() - 1])?
    stats = check_prefixes(stats, dir, page_size, image)?
    stats = check_shm_and_writes(stats, dir, page_size, image)?
  }
  let negative = negative_control()
  assert stats.cases > 0, "reference ran cases"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"wal crash reference cases={stats.cases} comparisons={stats.comparisons} mismatches={stats.mismatches} negative_controls={negative.comparisons}"
  print "wal crash reference ok"
}
