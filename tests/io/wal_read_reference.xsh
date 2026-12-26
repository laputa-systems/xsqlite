##! Reference tests for WAL read transactions against SQLite 3.54.1: mapped wal-index header protocol, hash lookup across wal-index pages, read-mark selection, snapshot lifetime against live writers and checkpointers, dead-man switch recovery compared with SQLite on submitted crash artifacts, cross-process lock contention returning Busy and BusyRecovery, and fail-closed refusals.

use src.contracts.failure
use src.contracts.transaction
use src.io.file as hostfile
use src.io.lock
use src.io.model as model
use src.io.wal_format
use src.io.wal_read
use sqlite

type Stats = {comparisons: Int, disagreements: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type Summary = {count: Int, total: Int}
type RefResult = {shm: Bytes, summary: Summary, final_db: Bytes}
type CrashInput = {name: Str, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes}
type FrameScan = {pages: List[Int], last_commit: Int, database_size: Int}
type SqlCheck = {integrity: Str, summary: Summary}

pure zero_stats() -> Stats {
  Stats(comparisons: 0, disagreements: 0)
}

pure merge_stats(left: Stats, right: Stats) -> Stats {
  Stats(comparisons: left.comparisons + right.comparisons, disagreements: left.disagreements + right.disagreements)
}

proc note(stats: Stats, ok: Bool, label: Str, detail: Str) -> Stats {
  var next = Stats(comparisons: stats.comparisons + 1, disagreements: stats.disagreements)
  if !ok {
    next.disagreements += 1
    print f"mismatch {label}: {detail}"
  }
  next
}

proc check_bool(stats: Stats, label: Str, expected: Bool, actual: Bool) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

proc check_str(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, expected == actual, label, f"expected [{expected}] actual [{actual}]")
}

proc check_bytes(stats: Stats, label: Str, expected: Bytes, actual: Bytes) -> Stats {
  if expected.hex() == actual.hex() {
    return note(stats, true, label, "")
  }
  var first = -1
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(n) {
    if first < 0 and (expected.byte_at(i) ?? -1) != (actual.byte_at(i) ?? -2) {
      first = i
    }
  }
  note(stats, false, label, f"lengths {expected.len()} {actual.len()} first byte diff {first}")
}

proc check_summary(stats: Stats, label: Str, expected: Summary, actual: Summary) -> Stats {
  let next = check_int(stats, label + ".count", expected.count, actual.count)
  check_int(next, label + ".total", expected.total, actual.total)
}

pure lim(value_bytes: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: value_bytes, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: 0, sort_rows: 0)
}

pure db_kind(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {..} => "sql"
    failure.DbError.Unsupported {..} => "unsupported"
    failure.DbError.Constraint {..} => "constraint"
    failure.DbError.Mismatch {..} => "mismatch"
    failure.DbError.TooBig {..} => "toobig"
    failure.DbError.Range {..} => "range"
    failure.DbError.Misuse {..} => "misuse"
    failure.DbError.Busy {..} => "busy"
    failure.DbError.BusyRecovery {..} => "busyrecovery"
    failure.DbError.BusySnapshot {..} => "busysnapshot"
    failure.DbError.Locked {..} => "locked"
    failure.DbError.ReadOnly {..} => "readonly"
    failure.DbError.Interrupted {..} => "interrupted"
    failure.DbError.SchemaChanged {..} => "schemachanged"
    failure.DbError.CantOpen {..} => "cantopen"
    failure.DbError.NotADatabase {..} => "notadatabase"
    failure.DbError.Corrupt {..} => "corrupt"
    failure.DbError.Full {..} => "full"
    failure.DbError.Io {..} => "io"
    failure.DbError.ResourceLimit {..} => "resourcelimit"
  }
}

pure result_kind(result: Result[Unit, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok"
    Err(error) => db_kind(error)
  }
}

proc error_kind(result: Result[wal_read.Snapshot, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok"
    Err(error) => db_kind(error)
  }
}

proc bytes_error_kind(result: Result[Bytes, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok"
    Err(error) => db_kind(error)
  }
}

proc int_cell(cell: SqlCell) -> Int {
  let any: Any = cell
  if any is Int { any } else { -1 }
}

proc text_cell(cell: SqlCell) -> Str {
  let any: Any = cell
  if any is Str { any } else { "" }
}

proc remove_path(target: Path) {
  match target.unlink() {
    Ok(_) => {}
    Err(_) => {}
  }
}

proc wait_for_path(target: Path, timeout_ms: Int) -> Result[Unit] {
  var seen = false
  let rounds = timeout_ms / 10 + 1
  for i in range(rounds) {
    if target.exists() ?? false {
      seen = true
      break
    }
    time.sleep(10ms)?
  }
  if !seen {
    fail f"timed out waiting for {target.display()}"
  }
  Ok(())
}

proc sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc clean_db(path: Path) {
  remove_path(path)
  remove_path(sidecar(path, "-journal"))
  remove_path(sidecar(path, "-wal"))
  remove_path(sidecar(path, "-shm"))
}

proc open_wal_db(path: Path, page_size: Int) -> Result[SqliteDb] {
  clean_db(path)
  let db = sqlite.open(path)?
  let _ = db.execute(f"PRAGMA page_size={page_size}")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
  let _ = db.query("PRAGMA journal_mode=WAL")?
  let _ = db.query("PRAGMA wal_autocheckpoint=0")?
  Ok(db)
}

proc db_summary(db: SqliteDb) -> Result[Summary] {
  let out = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
  Ok(Summary(count: int_cell(out.rows[0][0]), total: int_cell(out.rows[0][1])))
}

proc summary_from_file(path: Path) -> Result[SqlCheck] {
  let db = sqlite.open(path, mode: .ReadOnly)?
  let integrity = db.query("PRAGMA integrity_check")?
  let summary = db_summary(db)?
  let integrity_text = text_cell(integrity.rows[0][0])
  let _ = db.close()?
  Ok(SqlCheck(integrity: integrity_text, summary: summary))
}

proc write_image(dir: Path, name: Str, image: Bytes) -> Result[SqlCheck] {
  let path = dir / name
  path.write(image)?
  summary_from_file(path)
}

proc image_from(snapshot: wal_read.Snapshot) -> Result[Bytes] {
  var pieces: List[Bytes] = []
  var number = 1
  while number <= snapshot.page_count {
    let data = wal_read.read_page(snapshot, number)?
    pieces += [data]
    number += 1
  }
  Ok(bytes.concat(pieces))
}

proc must_snapshot(call: wal_read.BeginCall, label: Str) -> Result[wal_read.Snapshot] {
  match call.result {
    Ok(_) => {}
    Err(error) => fail f"{label}: begin_read failed {db_kind(error)}: {error.message}"
  }
  if call.snapshot == null {
    fail f"{label}: begin_read returned no snapshot"
  }
  let snapshot = call.snapshot
  Ok(snapshot)
}

proc unlock_and_close(ops: model.Ops, state: lock.State, db_file: FsFile, wal_file: FsFile, shm_file: FsFile) -> Result[Unit] {
  let _ = lock.unlock(ops, state, transaction.Unlocked)?
  let _ = shm_file.close()?
  let _ = wal_file.close()?
  let _ = db_file.close()?
  Ok(())
}

proc reference_checkpoint(dir: Path, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes) -> Result[RefResult] {
  let work = dir
  work.mkdir() ?? { |_| () }
  let db_path = work / "ref.db"
  clean_db(db_path)
  db_path.write(db_bytes)?
  if wal_bytes.len() > 0 {
    sidecar(db_path, "-wal").write(wal_bytes)?
  }
  if shm_bytes.len() > 0 {
    sidecar(db_path, "-shm").write(shm_bytes)?
  }
  let db = sqlite.open(db_path)?
  let summary = db_summary(db)?
  let shm_captured = match sidecar(db_path, "-shm").read_bytes() {
    Ok(value) => value
    Err(_) => bytes.from_text("")
  }
  let _ = db.close()?
  let final_db = db_path.read_bytes()?
  clean_db(db_path)
  Ok(RefResult(shm: shm_captured, summary: summary, final_db: final_db))
}

proc reference_query_fails(dir: Path, db_bytes: Bytes, wal_bytes: Bytes) -> Result[Bool] {
  let work = dir
  work.mkdir() ?? { |_| () }
  let db_path = work / "ref.db"
  clean_db(db_path)
  db_path.write(db_bytes)?
  if wal_bytes.len() > 0 {
    sidecar(db_path, "-wal").write(wal_bytes)?
  }
  let opened = sqlite.open(db_path)
  match opened {
    Err(_) => { return Ok(true) }
    Ok(db) => {
      let queried = db.query("SELECT count(*) FROM t")
      var failed = false
      match queried {
        Ok(_) => {}
        Err(_) => { failed = true }
      }
      let _ = db.close()
      clean_db(db_path)
      return Ok(failed)
    }
  }
}

proc patched_byte(data: Bytes, offset: Int, replacement: Int) -> Result[Bytes] {
  var values: List[Int] = []
  var i = 0
  while i < data.len() {
    if i == offset { values += [replacement] } else { values += [data.byte_at(i) ?? 0] }
    i += 1
  }
  Ok(bytes.from_ints(values)?)
}

proc patched_bytes(data: Bytes, offset: Int, replacement: Bytes) -> Result[Bytes] {
  Ok(bytes.concat([data[..offset], replacement, data[offset + replacement.len()..]]))
}

proc fill_byte(length: Int, value: Int) -> Result[Bytes] {
  var values: List[Int] = []
  for i in range(length) {
    values += [value]
  }
  Ok(bytes.from_ints(values)?)
}

proc wal_frame_scan(wal_bytes: Bytes, page_size: Int) -> Result[FrameScan] {
  var pages: List[Int] = []
  var last_commit = 0
  var database_size = 0
  if wal_bytes.len() <= wal_format.WAL_HEADER_SIZE {
    return Ok(FrameScan(pages: pages, last_commit: 0, database_size: 0))
  }
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  let count = (wal_bytes.len() - wal_format.WAL_HEADER_SIZE) / stride
  var frame = 1
  while frame <= count {
    let offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * stride
    let page_number = bytes.unpack_be(wal_bytes, 4, offset as UInt) ?? 0
    let truncate_size = bytes.unpack_be(wal_bytes, 4, (offset + 4) as UInt) ?? 0
    pages += [page_number]
    if truncate_size != 0 {
      last_commit = frame
      database_size = truncate_size
    }
    frame += 1
  }
  Ok(FrameScan(pages: pages, last_commit: last_commit, database_size: database_size))
}

proc expected_frame_map(pages: List[Int], from: Int, to: Int) -> Map[Int] {
  var expected: Map[Int] = {}
  var frame = from
  while frame <= to and frame <= pages.len() {
    expected[f"{pages[frame - 1]}"] = frame
    frame += 1
  }
  expected
}

proc check_lookup_window(stats: Stats, label: Str, snapshot: wal_read.Snapshot, pages: List[Int], from: Int, to: Int) -> Result[Stats] {
  var s = stats
  let expected = expected_frame_map(pages, from, to)
  let base_header = snapshot.header
  let header = wal_format.WalIndexHeader(
    version: base_header.version,
    unused: base_header.unused,
    change_counter: base_header.change_counter,
    initialized: base_header.initialized,
    big_endian_checksums: base_header.big_endian_checksums,
    page_size: base_header.page_size,
    max_frame: to,
    database_size: base_header.database_size,
    frame_checksum: base_header.frame_checksum,
    salt: base_header.salt,
    checksum: base_header.checksum,
  )
  var page = 1
  while page <= snapshot.page_count {
    let found = wal_read.lookup_frame(snapshot.mapping, header, from, page)?
    let actual = found ?? 0
    let wanted = expected.get(f"{page}") ?? 0
    s = check_int(s, f"{label}.page{page}", wanted, actual)
    page += 1
  }
  Ok(s)
}

proc check_live_wal(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  for page_size in [512, 4096, 65536] {
    let tag = f"live_{page_size}"
    let db_path = dir / f"{tag}.db"
    let wal_path = sidecar(db_path, "-wal")
    let shm_path = sidecar(db_path, "-shm")
    let db = open_wal_db(db_path, page_size)?
    let _ = db.execute("INSERT INTO t VALUES (1, 'base')")?
    let _ = db.execute("BEGIN IMMEDIATE")?
    let _ = db.execute("INSERT INTO t VALUES (2, 'two'), (3, 'three')")?
    let _ = db.execute("UPDATE t SET v = 'ONE' WHERE id = 1")?
    let _ = db.execute("COMMIT")?
    let expected_before = db_summary(db)?

    let db_file = fs.open_file(db_path)?
    let wal_file = fs.open_file(wal_path)?
    let shm_file = fs.open_file(shm_path)?
    let ops = hostfile.host_operations()
    let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
    let begin = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0), 0)
    let snapshot = must_snapshot(begin, tag)?
    stats = check_bool(stats, f"{tag}.header_initialized", true, snapshot.header.initialized)
    stats = check_int(stats, f"{tag}.header_page_size", page_size, snapshot.header.page_size)
    stats = check_int(stats, f"{tag}.page_size", page_size, snapshot.page_size)
    stats = check_bool(stats, f"{tag}.wal_visible", true, snapshot.base.wal_salt != null and snapshot.base.wal_frame > 0)
    stats = check_int(stats, f"{tag}.read_mark", snapshot.header.max_frame, snapshot.read_mark)
    stats = check_bool(stats, f"{tag}.read_slot_uses_wal", true, snapshot.read_slot > 0)
    stats = check_int(stats, f"{tag}.min_frame", 1, snapshot.min_frame)
    let page_one_header = wal_read.read_page(snapshot, 1)?
    let page_one_change = bytes.unpack_be(page_one_header, 4, 24 as UInt) ?? -1
    stats = check_int(stats, f"{tag}.base_change_counter", page_one_change, snapshot.base.change_counter)
    stats = check_int(stats, f"{tag}.base_page_count", snapshot.page_count, snapshot.base.page_count)
    let image_before = image_from(snapshot)?
    let image_before_check = write_image(dir, f"{tag}_before.db", image_before)?
    stats = check_str(stats, f"{tag}.image_integrity", "ok", image_before_check.integrity)
    stats = check_summary(stats, f"{tag}.image_summary", expected_before, image_before_check.summary)
    let db_copy = db_path.read_bytes()?
    let wal_copy = wal_path.read_bytes()?
    let ref_before = reference_checkpoint(dir / f"{tag}_ref", db_copy, wal_copy, bytes.from_text(""))?
    stats = check_bytes(stats, f"{tag}.image_matches_sqlite", ref_before.final_db, image_before)

    let _ = db.execute("INSERT INTO t VALUES (4, 'four')")?
    let _ = db.execute("UPDATE t SET v = 'TWO' WHERE id = 2")?
    let expected_after = db_summary(db)?
    stats = check_bool(stats, f"{tag}.snapshot_mark_stable", true, snapshot.read_mark == snapshot.header.max_frame)
    let page_one_before = wal_read.read_page(snapshot, 1)?
    let page_one_after = wal_read.read_page(snapshot, 1)?
    stats = check_bytes(stats, f"{tag}.snapshot_page_stable", page_one_before, page_one_after)
    let image_after = image_from(snapshot)?
    stats = check_bytes(stats, f"{tag}.snapshot_image_stable", image_before, image_after)

    let db_file2 = fs.open_file(db_path)?
    let wal_file2 = fs.open_file(wal_path)?
    let shm_file2 = fs.open_file(shm_path)?
    let state2 = lock.State(store: model.HostStore, handle: model.HostHandle(db_file2), level: transaction.Unlocked)
    let begin2 = wal_read.begin_read(ops, state2, wal_file2, shm_file2, lim(0), 0)
    let snapshot2 = must_snapshot(begin2, tag + "_2")?
    stats = check_bool(stats, f"{tag}.new_snapshot_advances", true, snapshot2.header.max_frame > snapshot.header.max_frame)
    stats = check_int(stats, f"{tag}.new_snapshot_mark", snapshot2.header.max_frame, snapshot2.read_mark)
    let image_new = image_from(snapshot2)?
    let image_new_check = write_image(dir, f"{tag}_after.db", image_new)?
    stats = check_summary(stats, f"{tag}.new_summary", expected_after, image_new_check.summary)
    stats = check_bool(stats, f"{tag}.new_image_differs", true, image_new.hex() != image_before.hex())

    let end2 = wal_read.end_read(snapshot2)
    stats = check_str(stats, f"{tag}.end2", "ok", result_kind(end2))
    stats = check_str(stats, f"{tag}.unlock2", "ok", result_kind(lock.unlock(ops, begin2.state, transaction.Unlocked).result))
    let _ = shm_file2.close()?
    let _ = wal_file2.close()?
    let _ = db_file2.close()?

    stats = check_str(stats, f"{tag}.out_of_range", "corrupt", bytes_error_kind(wal_read.read_page(snapshot, snapshot.page_count + 1)))
    stats = check_str(stats, f"{tag}.page_zero", "corrupt", bytes_error_kind(wal_read.read_page(snapshot, 0)))
    if page_size == 512 {
      let extended = wal_read.Snapshot(
        header: snapshot.header,
        raw_header: snapshot.raw_header,
        base: snapshot.base,
        min_frame: snapshot.min_frame,
        read_slot: snapshot.read_slot,
        read_mark: snapshot.read_mark,
        page_size: snapshot.page_size,
        page_count: 2097153,
        format: snapshot.format,
        mapping: snapshot.mapping,
        mapping_length: snapshot.mapping_length,
        shm: snapshot.shm,
        wal: snapshot.wal,
        database: snapshot.database,
      )
      stats = check_str(stats, f"{tag}.lock_byte_page", "corrupt", bytes_error_kind(wal_read.read_page(extended, 2097153)))
    }
    let end = wal_read.end_read(snapshot)
    stats = check_str(stats, f"{tag}.end", "ok", result_kind(end))
    stats = check_str(stats, f"{tag}.unlock", "ok", result_kind(lock.unlock(ops, begin.state, transaction.Unlocked).result))
    let _ = shm_file.close()?
    let _ = wal_file.close()?
    let _ = db_file.close()?
    let _ = db.close()?
    clean_db(db_path)
  }
  Ok(stats)
}

proc check_multipage(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let db_path = dir / "multi.db"
  let wal_path = sidecar(db_path, "-wal")
  let shm_path = sidecar(db_path, "-shm")
  let db = open_wal_db(db_path, 512)?
  let blob = bytes.zero(800)?
  let _ = db.execute("WITH RECURSIVE c(x) AS (VALUES(1) UNION ALL SELECT x + 1 FROM c WHERE x < 300) INSERT INTO t(id, v) SELECT x, ? FROM c", params: [blob])?
  var rounds = 0
  var frames = 0
  while rounds < 20 and frames <= 4200 {
    let _ = db.execute("BEGIN IMMEDIATE")?
    let _ = db.execute("UPDATE t SET v = v || X'01'")?
    let _ = db.execute("COMMIT")?
    rounds += 1
    let size = fs.stat(wal_path)?.size ?? 0
    frames = (size - wal_format.WAL_HEADER_SIZE) / (512 + wal_format.WAL_FRAME_HEADER_SIZE)
  }
  stats = check_bool(stats, "multipage.spans_two_shm_pages", true, frames > wal_format.WAL_INDEX_FRAMES_FIRST_PAGE)
  let scan = wal_frame_scan(wal_path.read_bytes()?, 512)?
  stats = check_int(stats, "multipage.last_commit", frames, scan.last_commit)
  stats = check_bool(stats, "multipage.blob_was_touched", true, rounds > 0)

  let db_copy = db_path.read_bytes()?
  let wal_copy = wal_path.read_bytes()?
  let db_file = fs.open_file(db_path)?
  let wal_file = fs.open_file(wal_path)?
  let shm_file = fs.open_file(shm_path)?
  let ops = hostfile.host_operations()
  let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
  let begin = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0), 0)
  let snapshot = must_snapshot(begin, "multipage")?
  stats = check_int(stats, "multipage.snapshot_max_frame", scan.last_commit, snapshot.header.max_frame)
  stats = check_int(stats, "multipage.mapping_length", 2 * wal_format.WAL_INDEX_PAGE_SIZE, snapshot.mapping_length)
  stats = check_bool(stats, "multipage.page_count", true, snapshot.page_count > 100)
  stats = check_int(stats, "multipage.database_size", scan.database_size, snapshot.page_count)

  stats = check_lookup_window(stats, "multipage.full", snapshot, scan.pages, 1, scan.last_commit)?
  let third = scan.last_commit / 3
  let half = scan.last_commit / 2
  stats = check_lookup_window(stats, "multipage.truncated", snapshot, scan.pages, 1, third)?
  stats = check_lookup_window(stats, "multipage.above_min", snapshot, scan.pages, half + 1, scan.last_commit)?

  let image = image_from(snapshot)?
  let image_check = write_image(dir, "multi_image.db", image)?
  stats = check_str(stats, "multipage.integrity", "ok", image_check.integrity)
  let ref = reference_checkpoint(dir / "multi_ref", db_copy, wal_copy, bytes.from_text(""))?
  stats = check_bytes(stats, "multipage.image_matches_sqlite", ref.final_db, image)
  stats = check_summary(stats, "multipage.summary", ref.summary, image_check.summary)
  let end = wal_read.end_read(snapshot)
  stats = check_str(stats, "multipage.end", "ok", result_kind(end))
  let _ = unlock_and_close(ops, begin.state, db_file, wal_file, shm_file)?
  let _ = db.close()?
  clean_db(db_path)
  Ok(stats)
}

proc check_shared_slot_and_lifetime(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let db_path = dir / "life.db"
  let wal_path = sidecar(db_path, "-wal")
  let shm_path = sidecar(db_path, "-shm")
  let db = open_wal_db(db_path, 512)?
  let _ = db.execute("INSERT INTO t VALUES (1, 'one')")?
  let ops = hostfile.host_operations()

  let db_a = fs.open_file(db_path)?
  let wal_a = fs.open_file(wal_path)?
  let shm_a = fs.open_file(shm_path)?
  let state_a = lock.State(store: model.HostStore, handle: model.HostHandle(db_a), level: transaction.Unlocked)
  let begin_a = wal_read.begin_read(ops, state_a, wal_a, shm_a, lim(0), 0)
  let snap_a = must_snapshot(begin_a, "shared_a")?
  let db_b = fs.open_file(db_path)?
  let wal_b = fs.open_file(wal_path)?
  let shm_b = fs.open_file(shm_path)?
  let state_b = lock.State(store: model.HostStore, handle: model.HostHandle(db_b), level: transaction.Unlocked)
  let begin_b = wal_read.begin_read(ops, state_b, wal_b, shm_b, lim(0), 0)
  let snap_b = must_snapshot(begin_b, "shared_b")?
  stats = check_int(stats, "shared.slot_a", snap_a.read_slot, snap_b.read_slot)
  stats = check_int(stats, "shared.mark_a", snap_a.read_mark, snap_b.read_mark)
  stats = check_bool(stats, "shared.slot_is_reader", true, snap_a.read_slot >= 1 and snap_a.read_slot < wal_format.WAL_READ_MARK_COUNT)
  let info_shared = wal_read.checkpoint_info(snap_a.mapping)?
  stats = check_int(stats, "shared.mark_in_shm", snap_a.read_mark, info_shared.read_marks[snap_a.read_slot])
  let end_b = wal_read.end_read(snap_b)
  stats = check_str(stats, "shared.end_b", "ok", result_kind(end_b))
  stats = check_str(stats, "shared.unlock_b", "ok", result_kind(lock.unlock(ops, begin_b.state, transaction.Unlocked).result))
  let _ = wal_b.close()?
  let _ = shm_b.close()?
  let _ = db_b.close()?

  let old_summary = db_summary(db)?
  let old_image = image_from(snap_a)?
  let old_header_frame = snap_a.header.max_frame
  let _ = db.execute("BEGIN IMMEDIATE")?
  let _ = db.execute("INSERT INTO t VALUES (2, 'two'), (3, 'three')")?
  let _ = db.execute("UPDATE t SET v = 'ONE' WHERE id = 1")?
  let _ = db.execute("COMMIT")?
  let new_summary = db_summary(db)?
  stats = check_bool(stats, "life.summary_changed", true, new_summary.total > old_summary.total)
  let stable_image = image_from(snap_a)?
  stats = check_bytes(stats, "life.old_snapshot_isolated", old_image, stable_image)
  stats = check_int(stats, "life.old_header_frame", old_header_frame, snap_a.header.max_frame)

  let ckpt_row = db.query("PRAGMA wal_checkpoint(PASSIVE)")?
  let busy = int_cell(ckpt_row.rows[0][0])
  let log_frames = int_cell(ckpt_row.rows[0][1])
  let checkpointed = int_cell(ckpt_row.rows[0][2])
  stats = check_int(stats, "life.ckpt_busy", 0, busy)
  stats = check_bool(stats, "life.ckpt_limited_by_mark", true, checkpointed <= snap_a.read_mark and checkpointed < log_frames)
  stats = check_int(stats, "life.ckpt_frame", snap_a.read_mark, checkpointed)
  let info_mid = wal_read.checkpoint_info(snap_a.mapping)?
  stats = check_int(stats, "life.nbackfill_limited", snap_a.read_mark, info_mid.n_backfill)

  let db_c = fs.open_file(db_path)?
  let wal_c = fs.open_file(wal_path)?
  let shm_c = fs.open_file(shm_path)?
  let state_c = lock.State(store: model.HostStore, handle: model.HostHandle(db_c), level: transaction.Unlocked)
  let begin_c = wal_read.begin_read(ops, state_c, wal_c, shm_c, lim(0), 0)
  let snap_c = must_snapshot(begin_c, "life_c")?
  stats = check_bool(stats, "life.second_snapshot_newer", true, snap_c.header.max_frame > snap_a.header.max_frame)
  stats = check_int(stats, "life.second_mark", snap_c.header.max_frame, snap_c.read_mark)
  stats = check_int(stats, "life.second_min_frame", snap_a.read_mark + 1, snap_c.min_frame)
  stats = check_bool(stats, "life.second_slot_differs", true, snap_c.read_slot != snap_a.read_slot)
  let info_two = wal_read.checkpoint_info(snap_c.mapping)?
  var found_old = false
  var found_new = false
  var mark_index = 0
  while mark_index < info_two.read_marks.len() {
    if info_two.read_marks[mark_index] == snap_a.read_mark { found_old = true }
    if info_two.read_marks[mark_index] == snap_c.read_mark { found_new = true }
    mark_index += 1
  }
  stats = check_bool(stats, "life.both_marks_visible", true, found_old and found_new)
  let new_image = image_from(snap_c)?
  let new_check = write_image(dir, "life_new.db", new_image)?
  stats = check_summary(stats, "life.new_summary", new_summary, new_check.summary)
  stats = check_bytes(stats, "life.old_after_checkpoint", old_image, image_from(snap_a)?)

  let wal_size_before_truncate = fs.stat(wal_path)?.size ?? 0
  let trunc_row = db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  stats = check_int(stats, "life.truncate_busy_with_readers", 1, int_cell(trunc_row.rows[0][0]))
  stats = check_int(stats, "life.wal_kept_with_readers", wal_size_before_truncate, fs.stat(wal_path)?.size ?? -1)

  let end_a = wal_read.end_read(snap_a)
  stats = check_str(stats, "life.end_a", "ok", result_kind(end_a))
  let passive_after = db.query("PRAGMA wal_checkpoint(PASSIVE)")?
  stats = check_int(stats, "life.ckpt_after_old_reader", snap_c.header.max_frame, int_cell(passive_after.rows[0][2]))
  let info_after = wal_read.checkpoint_info(snap_c.mapping)?
  stats = check_int(stats, "life.nbackfill_after_old_reader", snap_c.header.max_frame, info_after.n_backfill)
  stats = check_bytes(stats, "life.second_after_checkpoint", new_image, image_from(snap_c)?)
  let end_c = wal_read.end_read(snap_c)
  stats = check_str(stats, "life.end_c", "ok", result_kind(end_c))
  stats = check_str(stats, "life.unlock_c", "ok", result_kind(lock.unlock(ops, begin_c.state, transaction.Unlocked).result))
  let _ = wal_c.close()?
  let _ = shm_c.close()?
  let _ = db_c.close()?

  let trunc_ok = db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  stats = check_int(stats, "life.truncate_ok", 0, int_cell(trunc_ok.rows[0][0]))
  stats = check_int(stats, "life.wal_truncated", 0, fs.stat(wal_path)?.size ?? -1)

  let db_file_d = fs.open_file(db_path)?
  let wal_file_d = fs.open_file(wal_path)?
  let shm_file_d = fs.open_file(shm_path)?
  let state_d = lock.State(store: model.HostStore, handle: model.HostHandle(db_file_d), level: transaction.Unlocked)
  let begin_d = wal_read.begin_read(ops, state_d, wal_file_d, shm_file_d, lim(0), 0)
  let snap_d = must_snapshot(begin_d, "life_d")?
  stats = check_int(stats, "life.fully_backfilled_max_frame", 0, snap_d.header.max_frame)
  stats = check_int(stats, "life.fully_backfilled_slot", 0, snap_d.read_slot)
  stats = check_int(stats, "life.fully_backfilled_mark", 0, snap_d.read_mark)
  stats = check_bool(stats, "life.fully_backfilled_base", true, snap_d.base.wal_salt == null and snap_d.base.wal_frame == 0)
  let db_bytes = db_path.read_bytes()?
  let db_image = image_from(snap_d)?
  stats = check_bytes(stats, "life.backfilled_image_matches_db", db_bytes, db_image)
  let final_check = write_image(dir, "life_final.db", db_image)?
  stats = check_str(stats, "life.final_integrity", "ok", final_check.integrity)
  stats = check_summary(stats, "life.final_summary", new_summary, final_check.summary)
  let end_d = wal_read.end_read(snap_d)
  stats = check_str(stats, "life.end_d", "ok", result_kind(end_d))
  let _ = unlock_and_close(ops, begin_d.state, db_file_d, wal_file_d, shm_file_d)?
  let _ = unlock_and_close(ops, begin_a.state, db_a, wal_a, shm_a)?
  let _ = db.close()?
  clean_db(db_path)
  Ok(stats)
}

proc check_recovery_cases(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let base_path = dir / "recover_base.db"
  let db = open_wal_db(base_path, 512)?
  let _ = db.execute("INSERT INTO t VALUES (1, 'zero')")?
  let db_after_base = base_path.read_bytes()?
  let wal_after_base = sidecar(base_path, "-wal").read_bytes()?
  let shm_after_base = sidecar(base_path, "-shm").read_bytes()?
  let _ = db.execute("BEGIN IMMEDIATE")?
  let _ = db.execute("INSERT INTO t VALUES (2, 'two'), (3, 'three')")?
  let _ = db.execute("UPDATE t SET v = 'ONE' WHERE id = 1")?
  let _ = db.execute("COMMIT")?
  let _ = db.execute("INSERT INTO t VALUES (4, 'four')")?
  let _ = db.execute("UPDATE t SET v = 'TWO' WHERE id = 2")?
  let db_final = base_path.read_bytes()?
  let wal_final = sidecar(base_path, "-wal").read_bytes()?
  let shm_final = sidecar(base_path, "-shm").read_bytes()?
  let _ = db.close()?

  let db_empty_path = dir / "empty_base.db"
  let empty_db = open_wal_db(db_empty_path, 1024)?
  let _ = empty_db.execute("CREATE TABLE IF NOT EXISTS u(x)")?
  let _ = empty_db.execute("INSERT INTO t VALUES (1, 'only')")?
  let _ = empty_db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
  let db_empty = db_empty_path.read_bytes()?
  let wal_empty = match sidecar(db_empty_path, "-wal").read_bytes() {
    Ok(value) => value
    Err(_) => bytes.from_text("")
  }
  let _ = empty_db.close()?

  let empty_bytes = bytes.from_text("")
  var cases: List[CrashInput] = [
    CrashInput(name: "valid_no_shm", db_bytes: db_final, wal_bytes: wal_final, shm_bytes: empty_bytes),
    CrashInput(name: "stale_shm", db_bytes: db_final, wal_bytes: wal_final, shm_bytes: shm_after_base),
    CrashInput(name: "empty_wal", db_bytes: db_empty, wal_bytes: wal_empty, shm_bytes: empty_bytes),
  ]
  let corrupt_header_wal = patched_byte(wal_final, 24, (wal_final.byte_at(24) ?? 0).word_xor(1))?
  cases += [CrashInput(name: "bad_wal_header_checksum", db_bytes: db_final, wal_bytes: corrupt_header_wal, shm_bytes: empty_bytes)]
  let truncated_wal = wal_final[..wal_final.len() - 100]
  cases += [CrashInput(name: "truncated_wal_tail", db_bytes: db_final, wal_bytes: truncated_wal, shm_bytes: empty_bytes)]
  let last_frame_start = wal_final.len() - (512 + 24)
  let bad_frame_wal = patched_byte(wal_final, last_frame_start + 40, (wal_final.byte_at(last_frame_start + 40) ?? 0).word_xor(1))?
  cases += [CrashInput(name: "bad_frame_checksum", db_bytes: db_final, wal_bytes: bad_frame_wal, shm_bytes: empty_bytes)]

  for item in cases {
    let our_dir = dir / f"our_{item.name}"
    our_dir.mkdir() ?? { |_| () }
    let our_db = our_dir / "c.db"
    let our_wal = sidecar(our_db, "-wal")
    let our_shm = sidecar(our_db, "-shm")
    clean_db(our_db)
    our_db.write(item.db_bytes)?
    our_wal.write(item.wal_bytes)?
    if item.shm_bytes.len() > 0 {
      our_shm.write(item.shm_bytes)?
    }
    let db_file = fs.open_file(our_db)?
    let wal_file = fs.open_file(our_wal)?
    let shm_file = fs.open_file(our_shm, create: true)?
    let ops = hostfile.host_operations()
    let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
    let begin = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0), 0)
    let snapshot = must_snapshot(begin, item.name)?
    let our_shm_captured = our_shm.read_bytes()?
    let image = image_from(snapshot)?
    let our_check = write_image(dir, f"{item.name}_image.db", image)?
    stats = check_str(stats, f"{item.name}.our_integrity", "ok", our_check.integrity)
    let end = wal_read.end_read(snapshot)
    stats = check_str(stats, f"{item.name}.end", "ok", result_kind(end))
    stats = check_str(stats, f"{item.name}.unlock", "ok", result_kind(lock.unlock(ops, begin.state, transaction.Unlocked).result))
    let _ = shm_file.close()?
    let _ = wal_file.close()?
    let _ = db_file.close()?

    let ref_dir = dir / f"ref_{item.name}"
    let ref = reference_checkpoint(ref_dir, item.db_bytes, item.wal_bytes, item.shm_bytes)?
    stats = check_int(stats, f"{item.name}.shm_length", ref.shm.len(), our_shm_captured.len())
    stats = check_bytes(stats, f"{item.name}.shm_header_area", ref.shm[..136], our_shm_captured[..136])
    stats = check_bytes(stats, f"{item.name}.image_matches_sqlite", ref.final_db, image)
    stats = check_summary(stats, f"{item.name}.summary", ref.summary, our_check.summary)
  }

  let unsupported_wal = patched_bytes(wal_final, 4, bytes.pack_be(3007001, 4)?)?
  let fixed_checksum = wal_format.checksum(unsupported_wal[..24], false, wal_format.Checksum(s1: 0, s2: 0))?
  let unsupported_signed = patched_bytes(unsupported_wal, 24, bytes.concat([bytes.pack_be(fixed_checksum.s1, 4)?, bytes.pack_be(fixed_checksum.s2, 4)?]))?
  let bad_dir = dir / "unsupported_wal_version"
  bad_dir.mkdir() ?? { |_| () }
  let bad_db = bad_dir / "c.db"
  let bad_wal = sidecar(bad_db, "-wal")
  let bad_shm = sidecar(bad_db, "-shm")
  clean_db(bad_db)
  bad_db.write(db_final)?
  bad_wal.write(unsupported_signed)?
  let bad_db_file = fs.open_file(bad_db)?
  let bad_wal_file = fs.open_file(bad_wal)?
  let bad_shm_file = fs.open_file(bad_shm, create: true)?
  let ops = hostfile.host_operations()
  let bad_state = lock.State(store: model.HostStore, handle: model.HostHandle(bad_db_file), level: transaction.Unlocked)
  let bad_begin = wal_read.begin_read(ops, bad_state, bad_wal_file, bad_shm_file, lim(0), 0)
  stats = check_str(stats, "unsupported_wal_version.kind", "cantopen", result_kind(bad_begin.result))
  stats = check_bool(stats, "unsupported_wal_version.no_snapshot", true, bad_begin.snapshot == null)
  let bad_shm_bytes = bad_shm.read_bytes()?
  let bad_initialized = if bad_shm_bytes.len() > 12 { bad_shm_bytes.byte_at(12) ?? 1 } else { 1 }
  stats = check_int(stats, "unsupported_wal_version.shm_not_initialized", 0, bad_initialized)
  let _ = lock.unlock(ops, bad_begin.state, transaction.Unlocked)?
  let _ = bad_shm_file.close()?
  let _ = bad_wal_file.close()?
  let _ = bad_db_file.close()?
  let ref_failed = reference_query_fails(dir / "ref_unsupported_wal_version", db_final, unsupported_signed)?
  stats = check_bool(stats, "unsupported_wal_version.sqlite_fails", true, ref_failed)

  let res_dir = dir / "resource_limit"
  res_dir.mkdir() ?? { |_| () }
  let res_db = res_dir / "c.db"
  let res_wal = sidecar(res_db, "-wal")
  let res_shm = sidecar(res_db, "-shm")
  clean_db(res_db)
  res_db.write(db_final)?
  res_wal.write(wal_final)?
  let res_db_file = fs.open_file(res_db)?
  let res_wal_file = fs.open_file(res_wal)?
  let res_shm_file = fs.open_file(res_shm, create: true)?
  let res_state = lock.State(store: model.HostStore, handle: model.HostHandle(res_db_file), level: transaction.Unlocked)
  let res_begin = wal_read.begin_read(ops, res_state, res_wal_file, res_shm_file, lim(100), 0)
  stats = check_str(stats, "resource_limit.kind", "resourcelimit", result_kind(res_begin.result))
  let res_shm_bytes = res_shm.read_bytes()?
  let res_init = if res_shm_bytes.len() > 12 { res_shm_bytes.byte_at(12) ?? 1 } else { 0 }
  stats = check_int(stats, "resource_limit.no_header", 0, res_init)
  let _ = lock.unlock(ops, res_begin.state, transaction.Unlocked)?
  let _ = res_shm_file.close()?
  let _ = res_wal_file.close()?
  let _ = res_db_file.close()?
  clean_db(base_path)
  clean_db(db_empty_path)
  Ok(stats)
}

proc run_locker_child() -> Result[Unit] {
  let shm_path = fp"{env.get_or("LC_SHM", "")?}"
  let ready_path = fp"{env.get_or("LC_READY", "")?}"
  let release_path = fp"{env.get_or("LC_RELEASE", "")?}"
  let locks_text = env.get_or("LC_LOCKS", "")?
  let auto_ms = (env.get_or("LC_AUTO_MS", "0")?).parse_int_decimal()?
  let file = fs.open_file(shm_path, create: true)?
  var offsets: List[Int] = []
  let specs = locks_text.split(separator: ",")
  for spec in specs {
    let trimmed = spec.trim()
    if trimmed.byte_len() > 0 {
      let parts = trimmed.split(separator: ":")
      if parts.len() != 2 {
        fail f"bad lock spec {trimmed}"
      }
      let offset = parts[0].parse_int_decimal()?
      var mode: fs.RangeMode = .Shared
      if parts[1] == "excl" {
        mode = .Exclusive
      } else if parts[1] != "shared" {
        fail f"bad lock mode {parts[1]}"
      }
      fs.set_range(file, offset as UInt, 1 as UInt, mode)?
      offsets += [offset]
    }
  }
  ready_path.write("ready")?
  if auto_ms > 0 {
    time.sleep(time.millis(auto_ms))?
  } else {
    wait_for_path(release_path, 60000)?
  }
  var index = 0
  while index < offsets.len() {
    fs.set_range(file, offsets[index] as UInt, 1 as UInt, .Unlocked)?
    index += 1
  }
  let _ = file.close()?
  Ok(())
}

proc run_writer_child() -> Result[Unit] {
  let db_path = fp"{env.get_or("LC_DB", "")?}"
  let ready_path = fp"{env.get_or("LC_READY", "")?}"
  let stop_path = fp"{env.get_or("LC_STOP", "")?}"
  let summary_path = fp"{env.get_or("LC_SUMMARY", "")?}"
  let db = sqlite.open(db_path, busy_timeout: 5000ms)?
  let _ = db.query("PRAGMA wal_autocheckpoint=0")?
  let started = time.monotonic()?
  var row = 1
  var commits = 0
  while commits < 100000 {
    let _ = db.execute("INSERT INTO t(v) VALUES(?)", params: [f"writer-{row}"])?
    commits += 1
    if commits == 1 {
      ready_path.write("ready")?
    }
    if commits % 10 == 0 {
      let _ = db.query("PRAGMA wal_checkpoint(PASSIVE)")
    }
    if stop_path.exists() ?? false {
      break
    }
    let now = time.monotonic()?
    if (now - started) / 1000000 >= 2000 {
      break
    }
    time.sleep(1ms)?
    row += 1
  }
  summary_path.write(f"commits={commits}")?
  let _ = db.close()
  Ok(())
}

proc run_child() -> Result[Unit] {
  let mode = env.get_or("LC_MODE", "")?
  if mode == "locker" {
    run_locker_child()?
    return Ok(())
  }
  if mode == "writer" {
    run_writer_child()?
    return Ok(())
  }
  fail f"unknown child mode {mode}"
}

proc locker_command(exe: Path, script: Path, dir: Path, tag: Str, shm_path: Path, locks: Str, auto_ms: Int) -> Command {
  let ready = dir / f"{tag}.ready"
  let release = dir / f"{tag}.release"
  remove_path(ready)
  remove_path(release)
  process.command_argv(exe, [exe.display(), script.display()], env: {
    LC_CHILD: "true",
    LC_MODE: "locker",
    LC_SHM: shm_path.display(),
    LC_READY: ready.display(),
    LC_RELEASE: release.display(),
    LC_LOCKS: locks,
    LC_AUTO_MS: f"{auto_ms}",
  })
}

proc writer_command(exe: Path, script: Path, db_path: Path, ready: Path, stop: Path, summary: Path) -> Command {
  process.command_argv(exe, [exe.display(), script.display()], env: {
    LC_CHILD: "true",
    LC_MODE: "writer",
    LC_DB: db_path.display(),
    LC_READY: ready.display(),
    LC_STOP: stop.display(),
    LC_SUMMARY: summary.display(),
  })
}

proc prepare_case(dir: Path, tag: Str, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes) -> Result[Path] {
  let case_dir = dir / f"case_{tag}"
  case_dir.mkdir() ?? { |_| () }
  let db_path = case_dir / "c.db"
  clean_db(db_path)
  db_path.write(db_bytes)?
  sidecar(db_path, "-wal").write(wal_bytes)?
  sidecar(db_path, "-shm").write(shm_bytes)?
  Ok(db_path)
}

proc wait_ready(dir: Path, tag: Str) -> Result[Unit] {
  let ready = dir / f"{tag}.ready"
  wait_for_path(ready, 45000)?
  let text = ready.read_text()?.trim()
  if text != "ready" {
    fail f"locker {tag} reported {text}"
  }
  Ok(())
}

proc release_locker(dir: Path, tag: Str, child: ProcessHandle) -> Result[Unit] {
  let release = dir / f"{tag}.release"
  release.write("go")?
  let status = wait child?
  if !status.ok {
    fail f"locker {tag} exited with failure"
  }
  Ok(())
}

proc check_lock_contention(exe: Path, script: Path, dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = hostfile.host_operations()
  let base_path = dir / "locks_base.db"
  let base_db = open_wal_db(base_path, 512)?
  let _ = base_db.execute("INSERT INTO t VALUES (1, 'one')")?
  let _ = base_db.execute("INSERT INTO t VALUES (2, 'two')")?
  let artifact_db = base_path.read_bytes()?
  let artifact_wal = sidecar(base_path, "-wal").read_bytes()?
  let artifact_shm = sidecar(base_path, "-shm").read_bytes()?
  let expected = db_summary(base_db)?
  let _ = base_db.close()?
  clean_db(base_path)

  let dms_excl_db = prepare_case(dir, "dms_excl", artifact_db, artifact_wal, artifact_shm)?
  let dms_excl_child = process.spawn_duplex(locker_command(exe, script, dir, "dms_excl", sidecar(dms_excl_db, "-shm"), "128:excl", 0), 120s)?
  var dms_reaped = false
  defer {
    if !dms_reaped {
      let _ = process.kill(dms_excl_child.pid, signal: "KILL")
      let _ = wait dms_excl_child
    }
  }
  wait_ready(dir, "dms_excl")?
  let mutex_handle = fs.open_file(dms_excl_db)?
  let mutex_wal = fs.open_file(sidecar(dms_excl_db, "-wal"))?
  let mutex_shm = fs.open_file(sidecar(dms_excl_db, "-shm"))?
  let mutex_state = lock.State(store: model.HostStore, handle: model.HostHandle(mutex_handle), level: transaction.Unlocked)
  let mutex_begin = wal_read.begin_read(ops, mutex_state, mutex_wal, mutex_shm, lim(0), 0)
  stats = check_str(stats, "locks.dms_exclusive.busy", "busy", result_kind(mutex_begin.result))
  stats = check_str(stats, "locks.dms_exclusive.unlock", "ok", result_kind(lock.unlock(ops, mutex_begin.state, transaction.Unlocked).result))
  let _ = mutex_shm.close()?
  let _ = mutex_wal.close()?
  let _ = mutex_handle.close()?
  release_locker(dir, "dms_excl", dms_excl_child)?
  dms_reaped = true

  let dms_shared_db = prepare_case(dir, "dms_shared", artifact_db, artifact_wal, artifact_shm)?
  let dms_shared_child = process.spawn_duplex(locker_command(exe, script, dir, "dms_shared", sidecar(dms_shared_db, "-shm"), "128:shared", 0), 120s)?
  var shared_reaped = false
  defer {
    if !shared_reaped {
      let _ = process.kill(dms_shared_child.pid, signal: "KILL")
      let _ = wait dms_shared_child
    }
  }
  wait_ready(dir, "dms_shared")?
  let shared_handle = fs.open_file(dms_shared_db)?
  let shared_wal = fs.open_file(sidecar(dms_shared_db, "-wal"))?
  let shared_shm = fs.open_file(sidecar(dms_shared_db, "-shm"))?
  let shared_state = lock.State(store: model.HostStore, handle: model.HostHandle(shared_handle), level: transaction.Unlocked)
  let shared_begin = wal_read.begin_read(ops, shared_state, shared_wal, shared_shm, lim(0), 0)
  if shared_begin.snapshot != null {
    let snapshot = shared_begin.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "dms_shared.db", image)?
    stats = check_str(stats, "locks.dms_shared.integrity", "ok", check.integrity)
    stats = check_summary(stats, "locks.dms_shared.summary", expected, check.summary)
    stats = check_bool(stats, "locks.dms_shared.header_valid", true, snapshot.header.initialized and snapshot.header.max_frame > 0)
    stats = check_str(stats, "locks.dms_shared.end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.dms_shared.opened", "ok", result_kind(shared_begin.result))
  }
  stats = check_str(stats, "locks.dms_shared.unlock", "ok", result_kind(lock.unlock(ops, shared_begin.state, transaction.Unlocked).result))
  let _ = shared_shm.close()?
  let _ = shared_wal.close()?
  let _ = shared_handle.close()?
  release_locker(dir, "dms_shared", dms_shared_child)?
  shared_reaped = true

  let mark_shm_bytes = patched_bytes(artifact_shm, 104, fill_byte(16, 255)?)?
  let mark_db_path = prepare_case(dir, "mark_write", artifact_db, artifact_wal, mark_shm_bytes)?
  let mark_child = process.spawn_duplex(locker_command(exe, script, dir, "mark_write", sidecar(mark_db_path, "-shm"), "128:shared", 0), 120s)?
  var mark_reaped = false
  defer {
    if !mark_reaped {
      let _ = process.kill(mark_child.pid, signal: "KILL")
      let _ = wait mark_child
    }
  }
  wait_ready(dir, "mark_write")?
  let mark_handle = fs.open_file(mark_db_path)?
  let mark_wal = fs.open_file(sidecar(mark_db_path, "-wal"))?
  let mark_shm = fs.open_file(sidecar(mark_db_path, "-shm"))?
  let mark_state = lock.State(store: model.HostStore, handle: model.HostHandle(mark_handle), level: transaction.Unlocked)
  let mark_begin = wal_read.begin_read(ops, mark_state, mark_wal, mark_shm, lim(0), 0)
  if mark_begin.snapshot != null {
    let snapshot = mark_begin.snapshot
    stats = check_bool(stats, "locks.mark_write.reader_slot", true, snapshot.read_slot >= 1 and snapshot.read_slot < wal_format.WAL_READ_MARK_COUNT)
    stats = check_int(stats, "locks.mark_write.mark_set", snapshot.header.max_frame, snapshot.read_mark)
    let mark_info = wal_read.checkpoint_info(snapshot.mapping)?
    stats = check_int(stats, "locks.mark_write.mark_in_shm", snapshot.header.max_frame, mark_info.read_marks[snapshot.read_slot])
    stats = check_int(stats, "locks.mark_write.slot_zero_unchanged", 0, mark_info.read_marks[0])
    let image = image_from(snapshot)?
    let check = write_image(dir, "mark_write.db", image)?
    stats = check_summary(stats, "locks.mark_write.summary", expected, check.summary)
    stats = check_str(stats, "locks.mark_write.end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.mark_write.opened", "ok", result_kind(mark_begin.result))
  }
  let _ = lock.unlock(ops, mark_begin.state, transaction.Unlocked)?
  let _ = mark_shm.close()?
  let _ = mark_wal.close()?
  let _ = mark_handle.close()?
  release_locker(dir, "mark_write", mark_child)?
  mark_reaped = true

  let torn_shm_bytes = patched_byte(artifact_shm, 48 + 8, (artifact_shm.byte_at(56) ?? 0).word_xor(1))?
  let torn_db_path = prepare_case(dir, "torn_header", artifact_db, artifact_wal, torn_shm_bytes)?
  let torn_child = process.spawn_duplex(locker_command(exe, script, dir, "torn_header", sidecar(torn_db_path, "-shm"), "128:shared", 0), 120s)?
  var torn_reaped = false
  defer {
    if !torn_reaped {
      let _ = process.kill(torn_child.pid, signal: "KILL")
      let _ = wait torn_child
    }
  }
  wait_ready(dir, "torn_header")?
  let torn_handle = fs.open_file(torn_db_path)?
  let torn_wal = fs.open_file(sidecar(torn_db_path, "-wal"))?
  let torn_shm = fs.open_file(sidecar(torn_db_path, "-shm"))?
  let torn_state = lock.State(store: model.HostStore, handle: model.HostHandle(torn_handle), level: transaction.Unlocked)
  let torn_begin = wal_read.begin_read(ops, torn_state, torn_wal, torn_shm, lim(0), 0)
  if torn_begin.snapshot != null {
    let snapshot = torn_begin.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "torn_header.db", image)?
    stats = check_str(stats, "locks.torn_header.integrity", "ok", check.integrity)
    stats = check_summary(stats, "locks.torn_header.summary", expected, check.summary)
    stats = check_bool(stats, "locks.torn_header.recovered", true, snapshot.header.max_frame > 0)
    let recovered_shm = sidecar(torn_db_path, "-shm").read_bytes()?
    stats = check_bytes(stats, "locks.torn_header.copies_equal", recovered_shm[..48], recovered_shm.slice(48, 48))
    stats = check_str(stats, "locks.torn_header.end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.torn_header.opened", "ok", result_kind(torn_begin.result))
  }
  let _ = lock.unlock(ops, torn_begin.state, transaction.Unlocked)?
  let _ = torn_shm.close()?
  let _ = torn_wal.close()?
  let _ = torn_handle.close()?
  release_locker(dir, "torn_header", torn_child)?
  torn_reaped = true

  let foreign_path = dir / "foreign_base.db"
  let foreign_db = open_wal_db(foreign_path, 512)?
  let _ = foreign_db.execute("INSERT INTO t VALUES (100, 'alpha'), (200, 'beta'), (300, 'gamma')")?
  let _ = foreign_db.execute("UPDATE t SET v = v || 'xxxxxxxxxxxxxxxxxxxx'")?
  let foreign_shm = sidecar(foreign_path, "-shm").read_bytes()?
  let _ = foreign_db.close()?
  clean_db(foreign_path)
  let stale_index_shm = bytes.concat([bytes.zero(96)?, foreign_shm[96..]])
  let foreign_db_path = prepare_case(dir, "foreign_recovery", artifact_db, artifact_wal, stale_index_shm)?
  let foreign_child = process.spawn_duplex(locker_command(exe, script, dir, "foreign_recovery", sidecar(foreign_db_path, "-shm"), "128:shared", 0), 120s)?
  var foreign_reaped = false
  defer {
    if !foreign_reaped {
      let _ = process.kill(foreign_child.pid, signal: "KILL")
      let _ = wait foreign_child
    }
  }
  wait_ready(dir, "foreign_recovery")?
  let foreign_handle = fs.open_file(foreign_db_path)?
  let foreign_wal = fs.open_file(sidecar(foreign_db_path, "-wal"))?
  let foreign_shm_file = fs.open_file(sidecar(foreign_db_path, "-shm"))?
  let foreign_state = lock.State(store: model.HostStore, handle: model.HostHandle(foreign_handle), level: transaction.Unlocked)
  let foreign_begin = wal_read.begin_read(ops, foreign_state, foreign_wal, foreign_shm_file, lim(0), 0)
  if foreign_begin.snapshot != null {
    let snapshot = foreign_begin.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "foreign_recovery.db", image)?
    stats = check_str(stats, "locks.foreign_recovery.integrity", "ok", check.integrity)
    stats = check_summary(stats, "locks.foreign_recovery.summary", expected, check.summary)
    let recovered_shm = sidecar(foreign_db_path, "-shm").read_bytes()?
    stats = check_bytes(stats, "locks.foreign_recovery.copies_equal", recovered_shm[..48], recovered_shm.slice(48, 48))
    stats = check_str(stats, "locks.foreign_recovery.end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.foreign_recovery.opened", "ok", result_kind(foreign_begin.result))
  }
  let _ = lock.unlock(ops, foreign_begin.state, transaction.Unlocked)?
  let _ = foreign_shm_file.close()?
  let _ = foreign_wal.close()?
  let _ = foreign_handle.close()?
  release_locker(dir, "foreign_recovery", foreign_child)?
  foreign_reaped = true

  let write_db_path = prepare_case(dir, "write_lock", artifact_db, artifact_wal, artifact_shm)?
  let write_child = process.spawn_duplex(locker_command(exe, script, dir, "write_lock", sidecar(write_db_path, "-shm"), "120:excl", 0), 120s)?
  var write_reaped = false
  defer {
    if !write_reaped {
      let _ = process.kill(write_child.pid, signal: "KILL")
      let _ = wait write_child
    }
  }
  wait_ready(dir, "write_lock")?
  let write_handle = fs.open_file(write_db_path)?
  let write_wal = fs.open_file(sidecar(write_db_path, "-wal"))?
  let write_shm = fs.open_file(sidecar(write_db_path, "-shm"))?
  let write_state = lock.State(store: model.HostStore, handle: model.HostHandle(write_handle), level: transaction.Unlocked)
  let write_begin = wal_read.begin_read(ops, write_state, write_wal, write_shm, lim(0), 0)
  stats = check_str(stats, "locks.write_lock.busy", "busy", result_kind(write_begin.result))
  let write_unlocked = lock.unlock(ops, write_begin.state, transaction.Unlocked)
  stats = check_str(stats, "locks.write_lock.unlock", "ok", result_kind(write_unlocked.result))
  release_locker(dir, "write_lock", write_child)?
  write_reaped = true
  let retry_begin = wal_read.begin_read(ops, write_unlocked.state, write_wal, write_shm, lim(0), 0)
  if retry_begin.snapshot != null {
    let snapshot = retry_begin.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "write_lock_retry.db", image)?
    stats = check_summary(stats, "locks.write_lock.retry_summary", expected, check.summary)
    stats = check_str(stats, "locks.write_lock.retry_end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.write_lock.retry_opened", "ok", result_kind(retry_begin.result))
  }
  let _ = lock.unlock(ops, retry_begin.state, transaction.Unlocked)?
  let _ = write_shm.close()?
  let _ = write_wal.close()?
  let _ = write_handle.close()?

  let rec_db_path = prepare_case(dir, "recovery_lock", artifact_db, artifact_wal, artifact_shm)?
  let recovery_child = process.spawn_duplex(locker_command(exe, script, dir, "recovery_lock", sidecar(rec_db_path, "-shm"), "122:excl", 0), 120s)?
  var recovery_reaped = false
  defer {
    if !recovery_reaped {
      let _ = process.kill(recovery_child.pid, signal: "KILL")
      let _ = wait recovery_child
    }
  }
  wait_ready(dir, "recovery_lock")?
  let rec_handle = fs.open_file(rec_db_path)?
  let rec_wal = fs.open_file(sidecar(rec_db_path, "-wal"))?
  let rec_shm = fs.open_file(sidecar(rec_db_path, "-shm"))?
  let rec_state = lock.State(store: model.HostStore, handle: model.HostHandle(rec_handle), level: transaction.Unlocked)
  let rec_begin = wal_read.begin_read(ops, rec_state, rec_wal, rec_shm, lim(0), 0)
  stats = check_str(stats, "locks.recovery_lock.busyrecovery", "busyrecovery", result_kind(rec_begin.result))
  let rec_unlocked = lock.unlock(ops, rec_begin.state, transaction.Unlocked)
  stats = check_str(stats, "locks.recovery_lock.unlock", "ok", result_kind(rec_unlocked.result))
  release_locker(dir, "recovery_lock", recovery_child)?
  recovery_reaped = true
  let rec_retry = wal_read.begin_read(ops, rec_unlocked.state, rec_wal, rec_shm, lim(0), 0)
  if rec_retry.snapshot != null {
    let snapshot = rec_retry.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "recovery_lock_retry.db", image)?
    stats = check_summary(stats, "locks.recovery_lock.retry_summary", expected, check.summary)
    stats = check_str(stats, "locks.recovery_lock.retry_end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.recovery_lock.retry_opened", "ok", result_kind(rec_retry.result))
  }
  let _ = lock.unlock(ops, rec_retry.state, transaction.Unlocked)?
  let _ = rec_shm.close()?
  let _ = rec_wal.close()?
  let _ = rec_handle.close()?

  let slots_db_path = prepare_case(dir, "read_slots", artifact_db, artifact_wal, artifact_shm)?
  let slots_child = process.spawn_duplex(locker_command(exe, script, dir, "read_slots", sidecar(slots_db_path, "-shm"), "128:shared,123:excl,124:excl,125:excl,126:excl,127:excl", 0), 120s)?
  var slots_reaped = false
  defer {
    if !slots_reaped {
      let _ = process.kill(slots_child.pid, signal: "KILL")
      let _ = wait slots_child
    }
  }
  wait_ready(dir, "read_slots")?
  let slots_handle = fs.open_file(slots_db_path)?
  let slots_wal = fs.open_file(sidecar(slots_db_path, "-wal"))?
  let slots_shm = fs.open_file(sidecar(slots_db_path, "-shm"))?
  let slots_state = lock.State(store: model.HostStore, handle: model.HostHandle(slots_handle), level: transaction.Unlocked)
  let slots_begin = wal_read.begin_read(ops, slots_state, slots_wal, slots_shm, lim(0), 0)
  stats = check_str(stats, "locks.read_slots.busy", "busy", result_kind(slots_begin.result))
  let slots_unlocked = lock.unlock(ops, slots_begin.state, transaction.Unlocked)
  stats = check_str(stats, "locks.read_slots.unlock", "ok", result_kind(slots_unlocked.result))
  release_locker(dir, "read_slots", slots_child)?
  slots_reaped = true
  let slots_retry = wal_read.begin_read(ops, slots_unlocked.state, slots_wal, slots_shm, lim(0), 0)
  if slots_retry.snapshot != null {
    let snapshot = slots_retry.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "read_slots_retry.db", image)?
    stats = check_summary(stats, "locks.read_slots.retry_summary", expected, check.summary)
    stats = check_str(stats, "locks.read_slots.retry_end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.read_slots.retry_opened", "ok", result_kind(slots_retry.result))
  }
  let _ = lock.unlock(ops, slots_retry.state, transaction.Unlocked)?
  let _ = slots_shm.close()?
  let _ = slots_wal.close()?
  let _ = slots_handle.close()?

  let auto_db_path = prepare_case(dir, "auto_recovery", artifact_db, artifact_wal, artifact_shm)?
  let auto_child = process.spawn_duplex(locker_command(exe, script, dir, "auto_recovery", sidecar(auto_db_path, "-shm"), "122:excl", 250), 120s)?
  var auto_reaped = false
  defer {
    if !auto_reaped {
      let _ = process.kill(auto_child.pid, signal: "KILL")
      let _ = wait auto_child
    }
  }
  wait_ready(dir, "auto_recovery")?
  let auto_handle = fs.open_file(auto_db_path)?
  let auto_wal = fs.open_file(sidecar(auto_db_path, "-wal"))?
  let auto_shm = fs.open_file(sidecar(auto_db_path, "-shm"))?
  let auto_state = lock.State(store: model.HostStore, handle: model.HostHandle(auto_handle), level: transaction.Unlocked)
  let auto_begin = wal_read.begin_read(ops, auto_state, auto_wal, auto_shm, lim(0), 5000)
  if auto_begin.snapshot != null {
    let snapshot = auto_begin.snapshot
    let image = image_from(snapshot)?
    let check = write_image(dir, "auto_recovery.db", image)?
    stats = check_summary(stats, "locks.auto_recovery.summary", expected, check.summary)
    stats = check_str(stats, "locks.auto_recovery.end", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "locks.auto_recovery.opened", "ok", result_kind(auto_begin.result))
  }
  let _ = lock.unlock(ops, auto_begin.state, transaction.Unlocked)?
  let auto_status = wait auto_child?
  auto_reaped = true
  stats = check_bool(stats, "locks.auto_recovery.child_ok", true, auto_status.ok)
  let _ = auto_shm.close()?
  let _ = auto_wal.close()?
  let _ = auto_handle.close()?

  let timeout_db_path = prepare_case(dir, "timeout_lock", artifact_db, artifact_wal, artifact_shm)?
  let timeout_child = process.spawn_duplex(locker_command(exe, script, dir, "timeout_lock", sidecar(timeout_db_path, "-shm"), "120:excl", 300), 120s)?
  var timeout_reaped = false
  defer {
    if !timeout_reaped {
      let _ = process.kill(timeout_child.pid, signal: "KILL")
      let _ = wait timeout_child
    }
  }
  wait_ready(dir, "timeout_lock")?
  let timeout_handle = fs.open_file(timeout_db_path)?
  let timeout_wal = fs.open_file(sidecar(timeout_db_path, "-wal"))?
  let timeout_shm = fs.open_file(sidecar(timeout_db_path, "-shm"))?
  let timeout_state = lock.State(store: model.HostStore, handle: model.HostHandle(timeout_handle), level: transaction.Unlocked)
  let timeout_begin = wal_read.begin_read(ops, timeout_state, timeout_wal, timeout_shm, lim(0), 50)
  stats = check_str(stats, "locks.timeout.busy", "busy", result_kind(timeout_begin.result))
  let _ = lock.unlock(ops, timeout_begin.state, transaction.Unlocked)?
  let timeout_status = wait timeout_child?
  timeout_reaped = true
  stats = check_bool(stats, "locks.timeout.child_ok", true, timeout_status.ok)
  let _ = timeout_shm.close()?
  let _ = timeout_wal.close()?
  let _ = timeout_handle.close()?
  Ok(stats)
}

proc check_fail_closed(exe: Path, script: Path, dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = hostfile.host_operations()
  let non_wal = dir / "non_wal.db"
  clean_db(non_wal)
  let db = sqlite.open(non_wal)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.query("PRAGMA journal_mode=DELETE")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
  let _ = db.execute("INSERT INTO t VALUES (1, 'one')")?
  let _ = db.close()?
  let db_file = fs.open_file(non_wal)?
  let wal_file = fs.open_file(sidecar(non_wal, "-wal"), create: true)?
  let shm_file = fs.open_file(sidecar(non_wal, "-shm"), create: true)?
  let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
  let begin = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0), 0)
  stats = check_str(stats, "fail.non_wal.kind", "unsupported", result_kind(begin.result))
  stats = check_int(stats, "fail.non_wal.shm_untouched", 0, fs.stat(sidecar(non_wal, "-shm"))?.size ?? -1)
  let _ = lock.unlock(ops, begin.state, transaction.Unlocked)?
  let _ = shm_file.close()?
  let _ = wal_file.close()?
  let _ = db_file.close()?
  clean_db(non_wal)

  let bad_dir = dir / "bad_args"
  bad_dir.mkdir() ?? { |_| () }
  let bad_path = bad_dir / "w.db"
  let bad_db = open_wal_db(bad_path, 512)?
  let _ = bad_db.execute("INSERT INTO t VALUES (1, 'one')")?
  let bad_wal_path = sidecar(bad_path, "-wal")
  let bad_shm_path = sidecar(bad_path, "-shm")
  let size_before = fs.stat(bad_shm_path)?.size ?? -1
  let bad_handle = fs.open_file(bad_path)?
  let bad_wal = fs.open_file(bad_wal_path)?
  let bad_shm = fs.open_file(bad_shm_path)?
  let bad_state = lock.State(store: model.HostStore, handle: model.HostHandle(bad_handle), level: transaction.Unlocked)
  let neg_time = wal_read.begin_read(ops, bad_state, bad_wal, bad_shm, lim(0), -1)
  stats = check_str(stats, "fail.negative_timeout.kind", "misuse", result_kind(neg_time.result))
  stats = check_bool(stats, "fail.negative_timeout.level", true, bad_state.level == transaction.Unlocked)
  stats = check_int(stats, "fail.negative_timeout.no_mutation", size_before, fs.stat(bad_shm_path)?.size ?? -2)
  let neg_limit = wal_read.begin_read(ops, bad_state, bad_wal, bad_shm, lim(-5), 0)
  stats = check_str(stats, "fail.negative_limit.kind", "misuse", result_kind(neg_limit.result))
  stats = check_int(stats, "fail.negative_limit.no_mutation", size_before, fs.stat(bad_shm_path)?.size ?? -2)
  let ok_begin = wal_read.begin_read(ops, bad_state, bad_wal, bad_shm, lim(0), 0)
  if ok_begin.snapshot != null {
    let snapshot = ok_begin.snapshot
    stats = check_str(stats, "fail.lock_state_after_negative", "ok", result_kind(wal_read.end_read(snapshot)))
  } else {
    stats = check_str(stats, "fail.positive_control.opened", "ok", result_kind(ok_begin.result))
  }
  let _ = lock.unlock(ops, ok_begin.state, transaction.Unlocked)?
  let _ = bad_shm.close()?
  let _ = bad_wal.close()?
  let _ = bad_handle.close()?

  let mismatch_db_path = dir / "mismatch.db"
  clean_db(mismatch_db_path)
  let mismatch_db = open_wal_db(mismatch_db_path, 1024)?
  let _ = mismatch_db.execute("INSERT INTO t VALUES (1, 'one')")?
  let mismatch_db_bytes = mismatch_db_path.read_bytes()?
  let _ = mismatch_db.close()?
  let wrong_wal_header = wal_format.encode_header(512, 1, bytes.from_ints([1, 2, 3, 4, 5, 6, 7, 8])?, false)?
  let wrong_header_typed = wal_format.decode_header(wrong_wal_header)?
  let page_bytes = bytes.zero(512)?
  let wrong_frame = wal_format.encode_frame(wrong_header_typed, 1, 1, page_bytes, wrong_header_typed.checksum)?
  let wrong_wal_bytes = bytes.concat([wrong_wal_header, wrong_frame.bytes])
  let mismatch_dir = dir / "mismatch_case"
  mismatch_dir.mkdir() ?? { |_| () }
  let mismatch_db_file_path = mismatch_dir / "c.db"
  let mismatch_wal_path = sidecar(mismatch_db_file_path, "-wal")
  let mismatch_shm_path = sidecar(mismatch_db_file_path, "-shm")
  clean_db(mismatch_db_file_path)
  mismatch_db_file_path.write(mismatch_db_bytes)?
  mismatch_wal_path.write(wrong_wal_bytes)?
  let mm_handle = fs.open_file(mismatch_db_file_path)?
  let mm_wal = fs.open_file(mismatch_wal_path)?
  let mm_shm = fs.open_file(mismatch_shm_path, create: true)?
  let mm_state = lock.State(store: model.HostStore, handle: model.HostHandle(mm_handle), level: transaction.Unlocked)
  let mm_begin = wal_read.begin_read(ops, mm_state, mm_wal, mm_shm, lim(0), 0)
  stats = check_str(stats, "fail.page_size_mismatch.kind", "corrupt", result_kind(mm_begin.result))
  let _ = lock.unlock(ops, mm_begin.state, transaction.Unlocked)?
  let _ = mm_shm.close()?
  let _ = mm_wal.close()?
  let _ = mm_handle.close()?

  let version_dir = dir / "wal_index_version"
  version_dir.mkdir() ?? { |_| () }
  let version_shm_path = version_dir / "v.shm"
  version_shm_path.unlink() ?? { |_| () }
  let base_header = wal_format.WalIndexHeader(
    version: wal_format.WAL_INDEX_VERSION,
    unused: 0,
    change_counter: 0,
    initialized: true,
    big_endian_checksums: false,
    page_size: 512,
    max_frame: 0,
    database_size: 0,
    frame_checksum: wal_format.Checksum(s1: 0, s2: 0),
    salt: bytes.zero(8)?,
    checksum: wal_format.Checksum(s1: 0, s2: 0),
  )
  let raw_header = wal_format.encode_index_header(base_header)?
  let patched_header_raw = patched_bytes(raw_header, 0, bytes.pack_le(3007001, 4)?)?
  let new_sum = wal_format.checksum(patched_header_raw[..40], false, wal_format.Checksum(s1: 0, s2: 0))?
  let patched_header = bytes.concat([patched_header_raw[..40], bytes.pack_le(new_sum.s1, 4)?, bytes.pack_le(new_sum.s2, 4)?])
  let version_shm_bytes = bytes.concat([patched_header, patched_header, bytes.zero(wal_format.WAL_INDEX_PAGE_SIZE - 96)?])
  version_shm_path.write(version_shm_bytes)?
  let version_base_path = version_dir / "base.db"
  let version_base = open_wal_db(version_base_path, 512)?
  let _ = version_base.execute("INSERT INTO t VALUES (1, 'one')")?
  let _ = version_base.close()?
  let version_locker = process.spawn_duplex(locker_command(exe, script, dir, "version_dms", version_shm_path, "128:shared", 0), 120s)?
  var version_reaped = false
  defer {
    if !version_reaped {
      let _ = process.kill(version_locker.pid, signal: "KILL")
      let _ = wait version_locker
    }
  }
  wait_ready(dir, "version_dms")?
  let version_handle = fs.open_file(version_base_path)?
  let version_wal = fs.open_file(sidecar(version_base_path, "-wal"), create: true)?
  let version_shm = fs.open_file(version_shm_path)?
  let version_state = lock.State(store: model.HostStore, handle: model.HostHandle(version_handle), level: transaction.Unlocked)
  let version_begin = wal_read.begin_read(ops, version_state, version_wal, version_shm, lim(0), 0)
  stats = check_str(stats, "fail.wal_index_version.kind", "cantopen", result_kind(version_begin.result))
  let _ = lock.unlock(ops, version_begin.state, transaction.Unlocked)?
  let _ = version_shm.close()?
  let _ = version_wal.close()?
  let _ = version_handle.close()?
  release_locker(dir, "version_dms", version_locker)?
  version_reaped = true
  clean_db(mismatch_db_path)
  clean_db(bad_path)
  Ok(stats)
}

proc check_writer_concurrency(exe: Path, script: Path, dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let db_path = dir / "concurrent.db"
  let db = open_wal_db(db_path, 512)?
  let _ = db.execute("INSERT INTO t VALUES (1, 'base')")?
  let ready = dir / "writer.ready"
  let stop = dir / "writer.stop"
  let summary_path = dir / "writer.summary"
  remove_path(ready)
  remove_path(stop)
  remove_path(summary_path)
  let child = process.spawn_duplex(writer_command(exe, script, db_path, ready, stop, summary_path), 120s)?
  var reaped = false
  defer {
    stop.write("stop") ?? { |_| () }
    if !reaped {
      let _ = process.kill(child.pid, signal: "KILL")
      let _ = wait child
    }
  }
  wait_for_path(ready, 45000)?
  let ops = hostfile.host_operations()
  var previous_salt = ""
  var previous_frame = 0
  var saw_change = false
  var rounds = 0
  let start = time.monotonic()?
  while rounds < 8 {
    let db_file = fs.open_file(db_path)?
    let wal_file = fs.open_file(sidecar(db_path, "-wal"))?
    let shm_file = fs.open_file(sidecar(db_path, "-shm"))?
    let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
    let begin = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0), 5000)
    let snapshot = must_snapshot(begin, f"concurrent_round_{rounds}")?
    let salt_hex = snapshot.header.salt.hex()
    if previous_salt != "" {
      if salt_hex == previous_salt {
        stats = check_bool(stats, f"concurrent.round{rounds}.advances", true, snapshot.header.max_frame >= previous_frame)
        if snapshot.header.max_frame != previous_frame {
          saw_change = true
        }
      } else {
        stats = check_bool(stats, f"concurrent.round{rounds}.restart_forward", true, snapshot.header.max_frame >= 1)
        saw_change = true
      }
    }
    previous_salt = salt_hex
    previous_frame = snapshot.header.max_frame
    let page_one_before = wal_read.read_page(snapshot, 1)?
    let last_before = wal_read.read_page(snapshot, snapshot.page_count)?
    time.sleep(15ms)?
    let page_one_after = wal_read.read_page(snapshot, 1)?
    let last_after = wal_read.read_page(snapshot, snapshot.page_count)?
    stats = check_bytes(stats, f"concurrent.round{rounds}.page1_stable", page_one_before, page_one_after)
    stats = check_bytes(stats, f"concurrent.round{rounds}.last_stable", last_before, last_after)
    if rounds == 0 or rounds == 7 {
      let image = image_from(snapshot)?
      let check = write_image(dir, f"concurrent_round_{rounds}.db", image)?
      stats = check_str(stats, f"concurrent.round{rounds}.integrity", "ok", check.integrity)
    }
    let end = wal_read.end_read(snapshot)
    stats = check_str(stats, f"concurrent.round{rounds}.end", "ok", result_kind(end))
    let _ = unlock_and_close(ops, begin.state, db_file, wal_file, shm_file)?
    rounds += 1
  }
  let elapsed = (time.monotonic()? - start) / 1000000
  stop.write("stop")?
  let status = wait child?
  reaped = true
  stats = check_bool(stats, "concurrent.writer_exited_ok", true, status.ok)
  let summary_text = summary_path.read_text()?.trim()
  let commit_text = summary_text.replace("commits=", with: "")
  let writer_commits = commit_text.parse_int_decimal() ?? 0
  stats = check_bool(stats, "concurrent.writer_committed", true, writer_commits > 1)
  stats = check_bool(stats, "concurrent.saw_change", true, saw_change)
  let _ = elapsed
  let _ = db.close()?
  clean_db(db_path)
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_str(zero_stats(), "negative_control", "ok", "busy")
  assert stats.comparisons == 1 and stats.disagreements == 1, "deliberate mismatch is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  let child_flag = env.bool("LC_CHILD", false)?
  if child_flag {
    run_child()?
    return
  }
  let base = p".work/tmp"
  base.mkdir() ?? { |_| () }
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let exe = path.absolute(applet.current_exe()?)?
  let script = path.absolute(process.script_path()?)?
  let live = check_live_wal(dir)?
  let multipage = check_multipage(dir)?
  let lifetime = check_shared_slot_and_lifetime(dir)?
  let recovery = check_recovery_cases(dir)?
  let contention = check_lock_contention(exe, script, dir)?
  let fail_closed = check_fail_closed(exe, script, dir)?
  let concurrent = check_writer_concurrency(exe, script, dir)?
  let negative = negative_control()
  let total = merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(zero_stats(), live), multipage), lifetime), recovery), contention), fail_closed), concurrent)
  assert negative.comparisons == 1 and negative.disagreements == 1, "negative control catches one wrong expectation"
  assert total.comparisons > 0, "reference made no comparisons"
  assert total.disagreements == 0, f"reference found {total.disagreements} disagreements"
  print f"comparisons={total.comparisons} disagreements={total.disagreements} live={live.comparisons} multipage={multipage.comparisons} lifetime={lifetime.comparisons} recovery={recovery.comparisons} contention={contention.comparisons} fail_closed={fail_closed.comparisons} concurrent={concurrent.comparisons} negative_controls={negative.comparisons}"
  print "wal_read reference ok"
}
