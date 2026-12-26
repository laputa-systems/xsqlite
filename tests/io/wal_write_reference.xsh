##! Reference tests for WAL writes against SQLite 3.54.1: commits appended to a SQLite WAL database and read back by real SQLite with and without the shm, stale snapshot refusal, PASSIVE/FULL/RESTART/TRUNCATE checkpoints and autocheckpoint, reader marks from SQLite and this engine never passed, journal-mode transitions matching SQLite byte for byte, crash sweeps over model.Ops with EIO/ENOSPC injection, and fail-closed validation.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.file as hostfile
use src.io.lock
use src.io.model as model
use src.io.wal_format
use src.io.wal_read
use src.io.wal_write
use src.storage.codec.header as dbheader
use src.storage.codec.page as pagecodec
use sqlite

type Cell = Union[Int, Float, Str, Bytes]?
type Stats = {comparisons: Int, disagreements: Int}
type Summary = {count: Int, total: Int}
type SqlCheck = {integrity: Str, summary: Summary, rows: Str}
type Session = {wal: wal_write.Wal, db_handle: model.Handle, wal_handle: model.Handle, shm_handle: model.Handle}
type ImageBytes = {ok: Bool, data: Bytes}
type FileSpec = {path: Path, data: Bytes}
type Recovered = {store: model.Store, outcome: ResumeOutcome}
type ResumeOutcome = {commit1_ok: Bool, commit2_ok: Bool, commit1_kind: Str, commit2_kind: Str}
type ChildSpec = {mode: Str, db: Str, ready: Str, release: Str, out: Str, shm: Str, locks: Str, row: Str}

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
  let limit = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(limit) {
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

pure lim(dp: Int, vb: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: vb, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: dp, sort_rows: 0)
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

pure commit_kind(result: Result[wal_write.CommitOutcome, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok"
    Err(error) => db_kind(error)
  }
}

pure checkpoint_kind(result: Result[wal_write.CheckpointOutcome, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok"
    Err(error) => db_kind(error)
  }
}

proc cell_text(cell: Cell) -> Str {
  let any: Any = cell
  if any is Int { return f"{any}" }
  if any is Str { return any }
  if any is Bytes { return f"blob:{any.len()}" }
  if any is Float { return f"{any}" }
  "null"
}

proc rows_text(rows: List[List[Cell]]) -> Str {
  var lines: List[Str] = []
  for row in rows {
    var parts: List[Str] = []
    for cell in row {
      parts += [cell_text(cell)]
    }
    lines += [parts.join("|")]
  }
  lines.join(";")
}

proc sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc remove_path(target: Path) {
  match target.unlink() {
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

proc clean_dir_case(path: Path) {
  let parent = path.parent() ?? p"."
  parent.mkdir() ?? { |_| () }
  clean_db(path)
}

proc salt_from(seed: Int) -> Result[Bytes] {
  var values: List[Int] = []
  for i in range(8) {
    values += [(seed * 37 + i * 53 + 11) % 256]
  }
  bytes.from_ints(values)
}

proc image_slice(data: Bytes, number: Int, page_size: Int) -> Bytes {
  let start = (number - 1) * page_size
  if start >= 0 and start + page_size <= data.len() {
    data[start..start + page_size]
  } else {
    bytes.from_text("")
  }
}

proc host_operations() -> model.Ops {
  hostfile.host_operations()
}

proc sqlite_make_base(path: Path, page_size: Int) -> Result[Unit] {
  clean_dir_case(path)
  let db = sqlite.open(path)?
  let _ = db.execute(f"PRAGMA page_size={page_size}")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
  var row = 1
  while row <= 40 {
    let blob = f"row-{row}-abcdefghijabcdefghijabcdefghijabcdefghijabcdefghijabcdefghij"
    let _ = db.execute("INSERT INTO t VALUES (?, ?)", params: [row, blob])?
    row += 1
  }
  let _ = db.query("PRAGMA journal_mode=WAL")?
  let _ = db.close()?
  Ok(())
}

proc sqlite_variant(source_bytes: Bytes, target_path: Path, statements: List[Str]) -> Result[Bytes] {
  clean_dir_case(target_path)
  target_path.write(source_bytes)?
  let db = sqlite.open(target_path)?
  for statement in statements {
    let _ = db.execute(statement)?
  }
  let _ = db.close()?
  Ok(target_path.read_bytes()?)
}

proc sqlite_probe_image(dir: Path, name: Str, db_bytes: Bytes, wal_bytes: Bytes, include_wal: Bool, include_shm: Bool, shm_bytes: Bytes) -> Result[SqlCheck] {
  let path = dir / f"{name}.db"
  clean_dir_case(path)
  path.write(db_bytes)?
  if include_wal {
    sidecar(path, "-wal").write(wal_bytes)?
  }
  if include_shm {
    sidecar(path, "-shm").write(shm_bytes)?
  }
  let db = sqlite.open(path)?
  let integrity = db.query("PRAGMA integrity_check")?
  let summary = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
  let rows = db.query("SELECT id, v FROM t ORDER BY id")?
  let integrity_text = rows_text(integrity.rows)
  var count = -1
  var total = -1
  if summary.rows.len() > 0 and summary.rows[0].len() >= 2 {
    let c: Any = summary.rows[0][0]
    let s: Any = summary.rows[0][1]
    if c is Int { count = c }
    if s is Int { total = s }
  }
  let rows_string = rows_text(rows.rows)
  let _ = db.close()?
  Ok(SqlCheck(integrity: integrity_text, summary: Summary(count: count, total: total), rows: rows_string))
}

proc sqlite_probe_image_only(dir: Path, name: Str, db_bytes: Bytes) -> Result[SqlCheck] {
  sqlite_probe_image(dir, name, db_bytes, bytes.from_text(""), false, false, bytes.from_text(""))
}

proc overlay_from_images(base: Bytes, target: Bytes, page_size: Int) -> Result[Map[Bytes]] {
  var pages: Map[Bytes] = {}
  let base_count = base.len() / page_size
  let target_count = target.len() / page_size
  var number = 1
  while number <= target_count {
    let target_page = image_slice(target, number, page_size)
    var same = false
    if number <= base_count {
      let base_page = image_slice(base, number, page_size)
      if base_page.hex() == target_page.hex() { same = true }
    }
    if !same {
      pages[f"{number}"] = target_page
    }
    number += 1
  }
  Ok(pages)
}

proc generation_for_image(image: Bytes, page_size: Int, salt: Bytes?, frame: Int) -> Result[page.Generation] {
  let decoded = dbheader.decode(image[..100])?
  Ok(page.Generation(change_counter: decoded.change_counter, page_count: image.len() / page_size, wal_salt: salt, wal_frame: frame))
}

proc snapshot_for(base_image: Bytes, target_image: Bytes, page_size: Int, base: page.Generation) -> Result[page.Snapshot] {
  let decoded = dbheader.decode(base_image[..100])?
  if decoded.page_size != page_size {
    return Err(failure.DbError.Misuse(message: f"base image page size {decoded.page_size} does not match {page_size}"))
  }
  let overlay = overlay_from_images(base_image, target_image, page_size)?
  Ok(page.Snapshot(
    path: null,
    base: base,
    format: page.PageFormat(page_size: page_size, usable_size: decoded.usable_size),
    page_count: target_image.len() / page_size,
    overlay: overlay,
    frames: {},
    wal_path: null,
  ))
}

proc host_session_open(ops: model.Ops, db_path: Path, limits: transaction.Limits, timeout_ms: Int) -> Result[Session, failure.DbError] {
  let db_call = ops.open(model.HostStore, db_path, model.OpenOptions(writable: true))
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(error) => { return Err(model_error(error)) },
  }
  let wal_call = ops.open(model.HostStore, sidecar(db_path, "-wal"), model.OpenOptions(writable: true, create: true))
  let wal_handle = match wal_call.result {
    Ok(value) => value
    Err(error) => {
      let _ = ops.close(model.HostStore, db_handle)
      return Err(model_error(error))
    }
  }
  let shm_call = ops.open(model.HostStore, sidecar(db_path, "-shm"), model.OpenOptions(writable: true, create: true))
  let shm_handle = match shm_call.result {
    Ok(value) => value
    Err(error) => {
      let _ = ops.close(model.HostStore, wal_handle)
      let _ = ops.close(model.HostStore, db_handle)
      return Err(model_error(error))
    }
  }
  let state = lock.State(store: model.HostStore, handle: db_handle, level: transaction.Unlocked)
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, sidecar(db_path, "-wal"), limits, timeout_ms)
  match opened.result {
    Ok(_) => Ok(Session(wal: opened.wal, db_handle: db_handle, wal_handle: wal_handle, shm_handle: shm_handle)),
    Err(error) => {
      let _ = wal_write.close_wal(ops, opened.wal)
      let _ = ops.close(model.HostStore, shm_handle)
      let _ = ops.close(model.HostStore, wal_handle)
      let _ = ops.close(model.HostStore, db_handle)
      Err(error)
    }
  }
}

pure model_error(error: model.IoError) -> failure.DbError {
  map_model_error(error)
}

pure map_model_error(error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked"),
    model.IoError.Full {message, ..} => failure.DbError.Full(message: message),
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message),
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message),
    model.IoError.NotFound {message, ..} => failure.DbError.CantOpen(message: message),
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: "open", message: message),
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: "open", message: message),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: "open", message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: "open", message: message),
  }
}

proc host_session_close(ops: model.Ops, session: Session) -> Result[Unit, failure.DbError] {
  var first: failure.DbError? = null
  let closed_wal = wal_write.close_wal(ops, session.wal)
  match closed_wal.result {
    Ok(_) => {}
    Err(error) => if first == null { first = error }
  }
  let unlocked = lock.unlock(ops, closed_wal.wal.state, transaction.Unlocked)
  match unlocked.result {
    Ok(_) => {}
    Err(error) => if first == null { first = error }
  }
  let closed_shm = ops.close(unlocked.state.store, session.shm_handle)
  match closed_shm.result {
    Ok(_) => {}
    Err(error) => if first == null { first = model_error(error) }
  }
  let closed_wal_handle = ops.close(unlocked.state.store, session.wal_handle)
  match closed_wal_handle.result {
    Ok(_) => {}
    Err(error) => if first == null { first = model_error(error) }
  }
  let closed_db = ops.close(unlocked.state.store, session.db_handle)
  match closed_db.result {
    Ok(_) => {}
    Err(error) => if first == null { first = model_error(error) }
  }
  if first != null {
    let reported = first ?? failure.DbError.Io(operation: "close session", message: "unknown cleanup failure")
    return Err(reported)
  }
  Ok(())
}

proc shm_header(file_bytes: Bytes) -> Result[wal_format.WalIndexHeader] {
  if file_bytes.len() < wal_format.WAL_INDEX_HEADER_AREA_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "shm image is shorter than the wal-index header area"))
  }
  wal_format.decode_index_header(file_bytes[..wal_format.WAL_INDEX_HEADER_SIZE])
}

proc shm_ckpt(file_bytes: Bytes) -> Result[wal_format.WalIndexCkptInfo] {
  if file_bytes.len() < wal_format.WAL_INDEX_HEADER_AREA_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "shm image is shorter than the wal-index header area"))
  }
  wal_format.decode_checkpoint_info(file_bytes.slice(96, wal_format.WAL_INDEX_CHECKPOINT_INFO_SIZE))
}

proc read_file_or_empty(path: Path) -> Bytes {
  match path.read_bytes() {
    Ok(data) => data,
    Err(_) => bytes.from_text(""),
  }
}

proc check_wal_file(db_path: Path) -> Result[wal_format.WalScan] {
  let wal_bytes = read_file_or_empty(sidecar(db_path, "-wal"))
  wal_format.recover(wal_bytes)
}

proc check_commit_and_stale(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(100, 1000000)
  for page_size in [512, 4096, 65536] {
    let tag = f"commit_{page_size}"
    let base_img = dir / f"{tag}_base.bin"
    clean_dir_case(base_img)
    sqlite_make_base(base_img, page_size)?
    let base_bytes = base_img.read_bytes()?
    let target1_bytes = sqlite_variant(base_bytes, dir / f"{tag}_target1.db", ["INSERT INTO t(id, v) VALUES (100, 'hundred'), (101, 'hundred-one')"])?
    let target2_bytes = sqlite_variant(target1_bytes, dir / f"{tag}_target2.db", ["UPDATE t SET v = 'changed' WHERE id <= 5", "DELETE FROM t WHERE id = 37"])?
    let work = dir / f"{tag}_work.db"
    clean_dir_case(work)
    work.write(base_bytes)?
    let opened = host_session_open(ops, work, limits, 5000)
    var session = match opened {
      Ok(value) => value,
      Err(error) => { return Err(error) },
    }
    let base_gen = generation_for_image(base_bytes, page_size, null, 0)?
    let snap1 = snapshot_for(base_bytes, target1_bytes, page_size, base_gen)?
    let salt1 = salt_from(1)?
    let c1 = wal_write.commit(ops, session.wal, snap1, limits, transaction.SyncFull, 0, salt1, 5000)
    session.wal = c1.wal
    stats = check_str(stats, f"{tag}.commit1", "ok", commit_kind(c1.result))
    var outcome1 = wal_write.CommitOutcome(frames: 0, header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0)), autocheckpoint: null)
    match c1.result {
      Ok(value) => { outcome1 = value }
      Err(_) => {}
    }
    stats = check_int(stats, f"{tag}.commit1.frames", outcome1.frames, outcome1.header.max_frame)
    stats = check_int(stats, f"{tag}.commit1.pages", target1_bytes.len() / page_size, outcome1.header.database_size)
    stats = check_bytes(stats, f"{tag}.commit1.salt", salt1, outcome1.header.salt)
    stats = check_int(stats, f"{tag}.commit1.change", 1, outcome1.header.change_counter)
    let db_after1 = work.read_bytes()?
    stats = check_bytes(stats, f"{tag}.commit1.db_untouched", base_bytes, db_after1)
    let wal_after1 = read_file_or_empty(sidecar(work, "-wal"))
    let shm_after1 = read_file_or_empty(sidecar(work, "-shm"))
    let expected1 = sqlite_probe_image_only(dir, f"{tag}_expected1", target1_bytes)?
    let live1 = sqlite_probe_image(dir, f"{tag}_live1", db_after1, wal_after1, true, true, shm_after1)?
    stats = check_str(stats, f"{tag}.sqlite1.integrity", "ok", live1.integrity)
    stats = check_summary(stats, f"{tag}.sqlite1.summary", expected1.summary, live1.summary)
    stats = check_str(stats, f"{tag}.sqlite1.rows", expected1.rows, live1.rows)
    let no_shm1 = sqlite_probe_image(dir, f"{tag}_norshm1", db_after1, wal_after1, true, false, bytes.from_text(""))?
    stats = check_str(stats, f"{tag}.sqlite1_norshm.integrity", "ok", no_shm1.integrity)
    stats = check_str(stats, f"{tag}.sqlite1_norshm.rows", expected1.rows, no_shm1.rows)
    let stale1 = wal_write.commit(ops, session.wal, snap1, limits, transaction.SyncFull, 0, salt_from(2)?, 5000)
    session.wal = stale1.wal
    stats = check_str(stats, f"{tag}.stale_null_salt", "busysnapshot", commit_kind(stale1.result))
    stats = check_bytes(stats, f"{tag}.stale_wal_unchanged", wal_after1, read_file_or_empty(sidecar(work, "-wal")))
    stats = check_bytes(stats, f"{tag}.stale_db_unchanged", db_after1, work.read_bytes()?)
    let base2 = generation_for_image(target1_bytes, page_size, outcome1.header.salt, outcome1.header.max_frame)?
    let snap2 = snapshot_for(target1_bytes, target2_bytes, page_size, base2)?
    let salt2 = salt_from(3)?
    let c2 = wal_write.commit(ops, session.wal, snap2, limits, transaction.SyncFull, 0, salt2, 5000)
    session.wal = c2.wal
    stats = check_str(stats, f"{tag}.commit2", "ok", commit_kind(c2.result))
    var outcome2 = outcome1
    match c2.result {
      Ok(value) => { outcome2 = value }
      Err(_) => {}
    }
    stats = check_bool(stats, f"{tag}.commit2.frame_advance", outcome2.header.max_frame > outcome1.header.max_frame, true)
    stats = check_bytes(stats, f"{tag}.commit2.salt", outcome1.header.salt, outcome2.header.salt)
    let db_after2 = work.read_bytes()?
    stats = check_bytes(stats, f"{tag}.commit2.db_untouched", base_bytes, db_after2)
    let wal_after2 = read_file_or_empty(sidecar(work, "-wal"))
    let shm_after2 = read_file_or_empty(sidecar(work, "-shm"))
    let expected2 = sqlite_probe_image_only(dir, f"{tag}_expected2", target2_bytes)?
    let live2 = sqlite_probe_image(dir, f"{tag}_live2", db_after2, wal_after2, true, true, shm_after2)?
    stats = check_str(stats, f"{tag}.sqlite2.integrity", "ok", live2.integrity)
    stats = check_summary(stats, f"{tag}.sqlite2.summary", expected2.summary, live2.summary)
    stats = check_str(stats, f"{tag}.sqlite2.rows", expected2.rows, live2.rows)
    let no_shm2 = sqlite_probe_image(dir, f"{tag}_norshm2", db_after2, wal_after2, true, false, bytes.from_text(""))?
    stats = check_str(stats, f"{tag}.sqlite2_norshm.integrity", "ok", no_shm2.integrity)
    stats = check_str(stats, f"{tag}.sqlite2_norshm.rows", expected2.rows, no_shm2.rows)
    let stale2 = wal_write.commit(ops, session.wal, snap2, limits, transaction.SyncFull, 0, salt_from(4)?, 5000)
    session.wal = stale2.wal
    stats = check_str(stats, f"{tag}.stale_salt", "busysnapshot", commit_kind(stale2.result))
    let closed = host_session_close(ops, session)
    stats = check_str(stats, f"{tag}.close", "ok", result_kind(closed))
    let shm_bytes = read_file_or_empty(sidecar(work, "-shm"))
    let header = shm_header(shm_bytes)?
    stats = check_int(stats, f"{tag}.shm.max_frame", outcome2.header.max_frame, header.max_frame)
    stats = check_int(stats, f"{tag}.shm.database_size", target2_bytes.len() / page_size, header.database_size)
    let rd_db = fs.open_file(work, writable: false)?
    let rd_wal = fs.open_file(sidecar(work, "-wal"), writable: false)?
    let rd_shm = fs.open_file(sidecar(work, "-shm"))?
    let rd_state = lock.State(store: model.HostStore, handle: model.HostHandle(rd_db), level: transaction.Unlocked)
    let began = wal_read.begin_read(ops, rd_state, rd_wal, rd_shm, limits, 5000)
    match began.result {
      Ok(_) => {}
      Err(error) => { stats = check_str(stats, f"{tag}.wal_read", "ok", db_kind(error)) }
    }
    if began.snapshot != null {
      let snap = began.snapshot
      stats = check_int(stats, f"{tag}.wal_read.max_frame", outcome2.header.max_frame, snap.header.max_frame)
      stats = check_int(stats, f"{tag}.wal_read.page_count", target2_bytes.len() / page_size, snap.page_count)
      stats = check_bytes(stats, f"{tag}.wal_read.salt", outcome2.header.salt, snap.header.salt)
      var logical = bytes.from_text("")
      var number = 1
      while number <= snap.page_count {
        let page_data = wal_read.read_page(snap, number)?
        logical = bytes.concat([logical, page_data])
        number += 1
      }
      stats = check_bytes(stats, f"{tag}.wal_read.image", target2_bytes, logical)
      stats = check_str(stats, f"{tag}.wal_read.end", "ok", result_kind(wal_read.end_read(snap)))
    }
    let _ = lock.unlock(ops, began.state, transaction.Unlocked)
    let _ = rd_shm.close()?
    let _ = rd_wal.close()?
    let _ = rd_db.close()?
    clean_dir_case(work)
  }
  Ok(stats)
}

proc check_checkpoint_modes(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(100, 1000000)
  let page_size = 512
  let base_img = dir / "ckpt_base.bin"
  clean_dir_case(base_img)
  sqlite_make_base(base_img, page_size)?
  let base_bytes = base_img.read_bytes()?
  let t1_bytes = sqlite_variant(base_bytes, dir / "ckpt_t1.db", ["INSERT INTO t(id, v) VALUES (200, 'two-hundred')"])?
  let t2_bytes = sqlite_variant(t1_bytes, dir / "ckpt_t2.db", ["UPDATE t SET v = 'second' WHERE id = 10"])?
  let t3_bytes = sqlite_variant(t2_bytes, dir / "ckpt_t3.db", ["DELETE FROM t WHERE id = 3"])?
  let t4_bytes = sqlite_variant(t3_bytes, dir / "ckpt_t4.db", ["INSERT INTO t(id, v) VALUES (300, 'three-hundred')"])?
  let work = dir / "ckpt_work.db"
  clean_dir_case(work)
  work.write(base_bytes)?
  let opened = host_session_open(ops, work, limits, 5000)
  var session = match opened {
    Ok(value) => value,
    Err(error) => { return Err(error) },
  }
  let salt1 = salt_from(11)?
  let c1 = wal_write.commit(ops, session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt1, 5000)
  session.wal = c1.wal
  stats = check_str(stats, "ckpt.commit1", "ok", commit_kind(c1.result))
  var o1 = wal_write.CommitOutcome(frames: 0, header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0)), autocheckpoint: null)
  match c1.result { Ok(value) => { o1 = value }, Err(_) => {} }
  let wal_before_cp = read_file_or_empty(sidecar(work, "-wal"))
  let cp1 = wal_write.checkpoint(ops, session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  session.wal = cp1.wal
  match cp1.result {
    Ok(value) => {
      stats = check_bool(stats, "ckpt.passive.busy", false, value.busy)
      stats = check_int(stats, "ckpt.passive.log", o1.header.max_frame, value.log)
      stats = check_int(stats, "ckpt.passive.checkpointed", o1.header.max_frame, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "ckpt.passive.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "ckpt.passive.db", t1_bytes, work.read_bytes()?)
  stats = check_bytes(stats, "ckpt.passive.wal_untouched", wal_before_cp, read_file_or_empty(sidecar(work, "-wal")))
  let shm_passive = read_file_or_empty(sidecar(work, "-shm"))
  let h_passive = shm_header(shm_passive)?
  stats = check_int(stats, "ckpt.passive.header_max", o1.header.max_frame, h_passive.max_frame)
  let info_passive = shm_ckpt(shm_passive)?
  stats = check_int(stats, "ckpt.passive.nbackfill", o1.header.max_frame, info_passive.n_backfill)
  let expected1 = sqlite_probe_image_only(dir, "ckpt_expected1", t1_bytes)?
  let check_passive = sqlite_probe_image(dir, "ckpt_check_passive", work.read_bytes()?, read_file_or_empty(sidecar(work, "-wal")), true, true, shm_passive)?
  stats = check_str(stats, "ckpt.passive.sqlite", "ok", check_passive.integrity)
  stats = check_str(stats, "ckpt.passive.rows", expected1.rows, check_passive.rows)

  let base2 = generation_for_image(t1_bytes, page_size, o1.header.salt, o1.header.max_frame)?
  let salt2 = salt_from(12)?
  let c2 = wal_write.commit(ops, session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, base2)?, limits, transaction.SyncFull, 0, salt2, 5000)
  session.wal = c2.wal
  stats = check_str(stats, "ckpt.commit2_restart", "ok", commit_kind(c2.result))
  var o2 = o1
  match c2.result { Ok(value) => { o2 = value }, Err(_) => {} }
  stats = check_bool(stats, "ckpt.restart.salt_changed", o2.header.salt.hex() != o1.header.salt.hex(), true)
  stats = check_bytes(stats, "ckpt.restart.salt_used", salt2, o2.header.salt)
  let wal_after_restart = read_file_or_empty(sidecar(work, "-wal"))
  let wal_head = wal_format.decode_header(wal_after_restart)?
  stats = check_int(stats, "ckpt.restart.ckpt_seq", 1, wal_head.checkpoint_sequence)
  stats = check_bytes(stats, "ckpt.restart.wal_salt", o2.header.salt, wal_head.salt)
  stats = check_int(stats, "ckpt.restart.max_frame_reset", o2.frames, o2.header.max_frame)
  stats = check_bytes(stats, "ckpt.restart.db_stays_t1", t1_bytes, work.read_bytes()?)
  let expected2 = sqlite_probe_image_only(dir, "ckpt_expected2", t2_bytes)?
  let check_restart = sqlite_probe_image(dir, "ckpt_check_restart", work.read_bytes()?, wal_after_restart, true, true, read_file_or_empty(sidecar(work, "-shm")))?
  stats = check_str(stats, "ckpt.restart.sqlite", "ok", check_restart.integrity)
  stats = check_str(stats, "ckpt.restart.rows", expected2.rows, check_restart.rows)

  let cp2 = wal_write.checkpoint(ops, session.wal, .Full, limits, transaction.SyncFull, null, 0)
  session.wal = cp2.wal
  match cp2.result {
    Ok(value) => {
      stats = check_bool(stats, "ckpt.full.busy", false, value.busy)
      stats = check_int(stats, "ckpt.full.log", o2.header.max_frame, value.log)
      stats = check_int(stats, "ckpt.full.checkpointed", o2.header.max_frame, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "ckpt.full.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "ckpt.full.db", t2_bytes, work.read_bytes()?)

  let base3 = generation_for_image(t2_bytes, page_size, o2.header.salt, o2.header.max_frame)?
  let salt3 = salt_from(13)?
  let c3 = wal_write.commit(ops, session.wal, snapshot_for(t2_bytes, t3_bytes, page_size, base3)?, limits, transaction.SyncFull, 0, salt3, 5000)
  session.wal = c3.wal
  stats = check_str(stats, "ckpt.commit3", "ok", commit_kind(c3.result))
  var o3 = o2
  match c3.result { Ok(value) => { o3 = value }, Err(_) => {} }
  let wal_before_restart_cp = read_file_or_empty(sidecar(work, "-wal"))
  let cp3 = wal_write.checkpoint(ops, session.wal, .Restart, limits, transaction.SyncFull, null, 0)
  session.wal = cp3.wal
  match cp3.result {
    Ok(value) => {
      stats = check_bool(stats, "ckpt.restart_mode.busy", false, value.busy)
      stats = check_int(stats, "ckpt.restart_mode.log", o3.header.max_frame, value.log)
      stats = check_int(stats, "ckpt.restart_mode.checkpointed", o3.header.max_frame, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "ckpt.restart_mode.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "ckpt.restart_mode.db", t3_bytes, work.read_bytes()?)
  stats = check_int(stats, "ckpt.restart_mode.wal_len_kept", wal_before_restart_cp.len(), read_file_or_empty(sidecar(work, "-wal")).len())

  let base4 = generation_for_image(t3_bytes, page_size, o3.header.salt, o3.header.max_frame)?
  let salt4 = salt_from(14)?
  let c4 = wal_write.commit(ops, session.wal, snapshot_for(t3_bytes, t4_bytes, page_size, base4)?, limits, transaction.SyncFull, 0, salt4, 5000)
  session.wal = c4.wal
  stats = check_str(stats, "ckpt.commit4", "ok", commit_kind(c4.result))
  var o4 = o3
  match c4.result { Ok(value) => { o4 = value }, Err(_) => {} }
  stats = check_bytes(stats, "ckpt.restart_next_salt", salt4, o4.header.salt)
  let expected4 = sqlite_probe_image_only(dir, "ckpt_expected4", t4_bytes)?
  let check4 = sqlite_probe_image(dir, "ckpt_check4", work.read_bytes()?, read_file_or_empty(sidecar(work, "-wal")), true, true, read_file_or_empty(sidecar(work, "-shm")))?
  stats = check_str(stats, "ckpt.check4.sqlite", "ok", check4.integrity)
  stats = check_str(stats, "ckpt.check4.rows", expected4.rows, check4.rows)

  let salt5 = salt_from(15)?
  let cp4 = wal_write.checkpoint(ops, session.wal, .Truncate, limits, transaction.SyncFull, salt5, 0)
  session.wal = cp4.wal
  match cp4.result {
    Ok(value) => {
      stats = check_bool(stats, "ckpt.truncate.busy", false, value.busy)
      stats = check_int(stats, "ckpt.truncate.log", 0, value.log)
      stats = check_int(stats, "ckpt.truncate.checkpointed", 0, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "ckpt.truncate.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "ckpt.truncate.db", t4_bytes, work.read_bytes()?)
  stats = check_int(stats, "ckpt.truncate.wal_len", 0, read_file_or_empty(sidecar(work, "-wal")).len())
  let shm_trunc = read_file_or_empty(sidecar(work, "-shm"))
  let h_trunc = shm_header(shm_trunc)?
  let info_trunc = shm_ckpt(shm_trunc)?
  stats = check_int(stats, "ckpt.truncate.header_max", 0, h_trunc.max_frame)
  stats = check_bytes(stats, "ckpt.truncate.header_salt", salt5, h_trunc.salt)
  stats = check_int(stats, "ckpt.truncate.nbackfill", 0, info_trunc.n_backfill)
  stats = check_int(stats, "ckpt.truncate.mark0", 0, info_trunc.read_marks[0])
  stats = check_int(stats, "ckpt.truncate.mark1", 0, info_trunc.read_marks[1])
  var slot = 2
  while slot < 5 {
    stats = check_int(stats, f"ckpt.truncate.mark{slot}", wal_format.READ_MARK_NOT_USED, info_trunc.read_marks[slot])
    slot += 1
  }
  let t5_bytes = sqlite_variant(t4_bytes, dir / "ckpt_t5.db", ["UPDATE t SET v = 'fifth' WHERE id = 40"])?
  let base5 = generation_for_image(t4_bytes, page_size, null, 0)?
  let salt6 = salt_from(16)?
  let c5 = wal_write.commit(ops, session.wal, snapshot_for(t4_bytes, t5_bytes, page_size, base5)?, limits, transaction.SyncFull, 0, salt6, 5000)
  session.wal = c5.wal
  stats = check_str(stats, "ckpt.commit5_after_truncate", "ok", commit_kind(c5.result))
  var o5 = o4
  match c5.result { Ok(value) => { o5 = value }, Err(_) => {} }
  stats = check_bytes(stats, "ckpt.commit5.salt", salt5, o5.header.salt)
  let wal_after5 = read_file_or_empty(sidecar(work, "-wal"))
  let head5 = wal_format.decode_header(wal_after5)?
  stats = check_int(stats, "ckpt.commit5.ckpt_seq", 4, head5.checkpoint_sequence)
  let expected5 = sqlite_probe_image_only(dir, "ckpt_expected5", t5_bytes)?
  let check5 = sqlite_probe_image(dir, "ckpt_check5", work.read_bytes()?, wal_after5, true, true, read_file_or_empty(sidecar(work, "-shm")))?
  stats = check_str(stats, "ckpt.check5.sqlite", "ok", check5.integrity)
  stats = check_str(stats, "ckpt.check5.rows", expected5.rows, check5.rows)
  let closed = host_session_close(ops, session)
  stats = check_str(stats, "ckpt.close", "ok", result_kind(closed))

  let autocp = dir / "autocp_work.db"
  clean_dir_case(autocp)
  autocp.write(base_bytes)?
  let auto_open = host_session_open(ops, autocp, limits, 5000)
  var auto_session = match auto_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let t1_snap = snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?
  let ac1 = wal_write.commit(ops, auto_session.wal, t1_snap, limits, transaction.SyncFull, 1000, salt1, 5000)
  auto_session.wal = ac1.wal
  stats = check_str(stats, "autocheckpoint.below_threshold", "ok", commit_kind(ac1.result))
  match ac1.result {
    Ok(value) => stats = check_bool(stats, "autocheckpoint.below_none", value.autocheckpoint == null, true)
    Err(_) => {}
  }
  stats = check_bytes(stats, "autocheckpoint.below_db", base_bytes, autocp.read_bytes()?)
  let auto_closed = host_session_close(ops, auto_session)
  stats = check_str(stats, "autocheckpoint.close1", "ok", result_kind(auto_closed))

  let auto2 = dir / "autocp2_work.db"
  clean_dir_case(auto2)
  auto2.write(base_bytes)?
  let auto2_open = host_session_open(ops, auto2, limits, 5000)
  var auto2_session = match auto2_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let t1_snap2 = snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?
  let ac2 = wal_write.commit(ops, auto2_session.wal, t1_snap2, limits, transaction.SyncFull, 1, salt1, 5000)
  auto2_session.wal = ac2.wal
  stats = check_str(stats, "autocheckpoint.trigger", "ok", commit_kind(ac2.result))
  match ac2.result {
    Ok(value) => {
      if value.autocheckpoint != null {
        let cp = value.autocheckpoint
        stats = check_int(stats, "autocheckpoint.trigger.log", value.header.max_frame, cp.log)
        stats = check_int(stats, "autocheckpoint.trigger.ckpt", value.header.max_frame, cp.checkpointed)
        stats = check_bool(stats, "autocheckpoint.trigger.busy", false, cp.busy)
      } else {
        stats = check_str(stats, "autocheckpoint.trigger.present", "some", "none")
      }
    }
    Err(_) => {}
  }
  stats = check_bytes(stats, "autocheckpoint.trigger.db", t1_bytes, auto2.read_bytes()?)
  let auto2_info = shm_ckpt(read_file_or_empty(sidecar(auto2, "-shm")))?
  stats = check_int(stats, "autocheckpoint.trigger.nbackfill", 1, auto2_info.n_backfill)
  let auto2_closed = host_session_close(ops, auto2_session)
  stats = check_str(stats, "autocheckpoint.close2", "ok", result_kind(auto2_closed))

  let dirty = dir / "dirty_work.db"
  clean_dir_case(dirty)
  dirty.write(base_bytes)?
  let dirty_open = host_session_open(ops, dirty, limits, 5000)
  var dirty_session = match dirty_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let dc = wal_write.commit(ops, dirty_session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt1, 5000)
  dirty_session.wal = dc.wal
  stats = check_str(stats, "dirty_commit", "ok", commit_kind(dc.result))
  var dirty_max = 0
  match dc.result { Ok(value) => { dirty_max = value.header.max_frame }, Err(_) => {} }
  let dirty_closed = host_session_close(ops, dirty_session)
  stats = check_str(stats, "dirty.close", "ok", result_kind(dirty_closed))
  let saved_wal = read_file_or_empty(sidecar(dirty, "-wal"))
  clean_db(dirty)
  dirty.write(base_bytes)?
  sidecar(dirty, "-wal").write(saved_wal)?
  let dirty2_open = host_session_open(ops, dirty, limits, 5000)
  var dirty2_session = match dirty2_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let dirty_cp = wal_write.checkpoint(ops, dirty2_session.wal, .Full, limits, transaction.SyncFull, null, 0)
  dirty2_session.wal = dirty_cp.wal
  match dirty_cp.result {
    Ok(value) => {
      stats = check_bool(stats, "dirty_checkpoint.busy", false, value.busy)
      stats = check_int(stats, "dirty_checkpoint.log", dirty_max, value.log)
      stats = check_int(stats, "dirty_checkpoint.ckpt", dirty_max, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "dirty_checkpoint.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "dirty_checkpoint.db", t1_bytes, dirty.read_bytes()?)
  let dirty2_closed = host_session_close(ops, dirty2_session)
  stats = check_str(stats, "dirty2.close", "ok", result_kind(dirty2_closed))
  Ok(stats)
}


proc check_checkpoint_matches_sqlite(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(100, 1000000)
  let page_size = 512
  let base_img = dir / "cp_match_base.bin"
  clean_dir_case(base_img)
  sqlite_make_base(base_img, page_size)?
  let base_bytes = base_img.read_bytes()?
  let t1_bytes = sqlite_variant(base_bytes, dir / "cp_match_t1.db", ["INSERT INTO t(id, v) VALUES (400, 'four-hundred')"])?
  let t2_bytes = sqlite_variant(t1_bytes, dir / "cp_match_t2.db", ["UPDATE t SET v = 'matched' WHERE id = 4"])?
  let work = dir / "cp_match_work.db"
  clean_dir_case(work)
  work.write(base_bytes)?
  let opened = host_session_open(ops, work, limits, 5000)?
  var session = opened
  let salt1 = salt_from(81)?
  let c1 = wal_write.commit(ops, session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt1, 5000)
  session.wal = c1.wal
  stats = check_str(stats, "cp_match.commit1", "ok", commit_kind(c1.result))
  var o1 = wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0))
  match c1.result { Ok(value) => { o1 = value.header }, Err(_) => {} }
  let c2 = wal_write.commit(ops, session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, generation_for_image(t1_bytes, page_size, o1.salt, o1.max_frame)?)?, limits, transaction.SyncFull, 0, salt_from(82)?, 5000)
  session.wal = c2.wal
  stats = check_str(stats, "cp_match.commit2", "ok", commit_kind(c2.result))
  let closed = host_session_close(ops, session)
  stats = check_str(stats, "cp_match.close", "ok", result_kind(closed))
  let artifact_db = work.read_bytes()?
  let artifact_wal = read_file_or_empty(sidecar(work, "-wal"))
  let artifact_shm = read_file_or_empty(sidecar(work, "-shm"))
  let expected = sqlite_probe_image_only(dir, "cp_match_expected", t2_bytes)?
  let modes: List[wal_write.CheckpointMode] = [wal_write.Passive, wal_write.Full, wal_write.Restart, wal_write.Truncate]
  let names = ["passive", "full", "restart", "truncate"]
  let sql_modes = ["PASSIVE", "FULL", "RESTART", "TRUNCATE"]
  var index = 0
  while index < modes.len() {
    let mode = modes[index]
    let name = names[index]
    let sql_mode = sql_modes[index]
    index += 1
    let sql_path = dir / f"cp_match_sql_{name}.db"
    clean_dir_case(sql_path)
    sql_path.write(artifact_db)?
    sidecar(sql_path, "-wal").write(artifact_wal)?
    sidecar(sql_path, "-shm").write(artifact_shm)?
    var vals: List[Int] = []
    let sql_db = sqlite.open(sql_path)?
    let out = sql_db.query(f"PRAGMA wal_checkpoint({sql_mode})")?
    let text = rows_text(out.rows)
    let parts = text.trim().split(separator: "|")
    for part in parts { vals += [part.parse_int_decimal()?] }
    let _ = sql_db.close()?
    let sql_final = sql_path.read_bytes()?
    let our_path = dir / f"cp_match_our_{name}.db"
    clean_dir_case(our_path)
    our_path.write(artifact_db)?
    sidecar(our_path, "-wal").write(artifact_wal)?
    sidecar(our_path, "-shm").write(artifact_shm)?
    let our_open = host_session_open(ops, our_path, limits, 5000)?
    var our_session = our_open
    let cp = wal_write.checkpoint(ops, our_session.wal, mode, limits, transaction.SyncFull, salt_from(83 + index)?, 0)
    our_session.wal = cp.wal
    var our_final = bytes.from_text("")
    match cp.result {
      Ok(value) => {
        stats = check_bool(stats, f"cp_match.{name}.busy", vals[0] != 0, value.busy)
        stats = check_int(stats, f"cp_match.{name}.log", vals[1], value.log)
        stats = check_int(stats, f"cp_match.{name}.checkpointed", vals[2], value.checkpointed)
      }
      Err(error) => { stats = check_str(stats, f"cp_match.{name}.result", "ok", db_kind(error)) }
    }
    let our_closed = host_session_close(ops, our_session)
    stats = check_str(stats, f"cp_match.{name}.close", "ok", result_kind(our_closed))
    our_final = our_path.read_bytes()?
    stats = check_bytes(stats, f"cp_match.{name}.db_bytes", sql_final, our_final)
    let check = sqlite_probe_image_only(dir, f"cp_match_check_{name}", our_final)?
    stats = check_str(stats, f"cp_match.{name}.integrity", "ok", check.integrity)
    stats = check_str(stats, f"cp_match.{name}.rows", expected.rows, check.rows)
    clean_dir_case(sql_path)
    clean_dir_case(our_path)
  }
  Ok(stats)
}

proc check_mode_transitions(dir: Path, exe: Path, script: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(100, 1000000)
  let page_size = 1024
  let seed = dir / "mode_seed.db"
  clean_dir_case(seed)
  let db = sqlite.open(seed)?
  let _ = db.execute(f"PRAGMA page_size={page_size}")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
  let _ = db.execute("INSERT INTO t VALUES (1, 'one'), (2, 'two')")?
  let _ = db.close()?
  let seed_bytes = seed.read_bytes()?

  let sql_wal = dir / "mode_sql_wal.db"
  clean_dir_case(sql_wal)
  sql_wal.write(seed_bytes)?
  {
    let s = sqlite.open(sql_wal)?
    let _ = s.query("PRAGMA journal_mode=WAL")?
    let _ = s.close()?
  }
  let sql_wal_bytes = sql_wal.read_bytes()?
  let ours = dir / "mode_ours.db"
  clean_dir_case(ours)
  ours.write(seed_bytes)?
  let h = ops.open(model.HostStore, ours, model.OpenOptions()).result?
  let st = lock.State(store: model.HostStore, handle: h, level: transaction.Unlocked)
  let entered = wal_write.enter_wal(ops, st, sidecar(ours, "-journal"), limits, transaction.SyncFull)
  stats = check_str(stats, "mode.enter", "ok", result_kind(entered.result))
  let _ = lock.unlock(ops, entered.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, h).result
  stats = check_bytes(stats, "mode.enter.sqlite_bytes", sql_wal_bytes, ours.read_bytes()?)
  let check_enter = sqlite_probe_image_only(dir, "mode_enter_check", ours.read_bytes()?)?
  stats = check_str(stats, "mode.enter.integrity", "ok", check_enter.integrity)
  stats = check_str(stats, "mode.enter.rows", "1|one;2|two", check_enter.rows)
  let opened_enter = sqlite.open(ours)?
  let jm = opened_enter.query("PRAGMA journal_mode")?
  stats = check_str(stats, "mode.enter.journal_mode", "wal", rows_text(jm.rows))
  let _ = opened_enter.close()?
  let h_noop = ops.open(model.HostStore, ours, model.OpenOptions()).result?
  let st_noop = lock.State(store: model.HostStore, handle: h_noop, level: transaction.Unlocked)
  let before_noop = ours.read_bytes()?
  let noop_enter = wal_write.enter_wal(ops, st_noop, sidecar(ours, "-journal"), limits, transaction.SyncFull)
  stats = check_str(stats, "mode.enter_noop", "ok", result_kind(noop_enter.result))
  let _ = lock.unlock(ops, noop_enter.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, h_noop).result
  stats = check_bytes(stats, "mode.enter_noop.bytes", before_noop, ours.read_bytes()?)

  let hot_db = dir / "mode_hot.db"
  clean_dir_case(hot_db)
  hot_db.write(seed_bytes)?
  sidecar(hot_db, "-journal").write(bytes.from_ints([1, 2, 3, 4, 5, 6, 7, 8])?)?
  let h_hot = ops.open(model.HostStore, hot_db, model.OpenOptions()).result?
  let st_hot = lock.State(store: model.HostStore, handle: h_hot, level: transaction.Unlocked)
  let hot_enter = wal_write.enter_wal(ops, st_hot, sidecar(hot_db, "-journal"), limits, transaction.SyncFull)
  stats = check_str(stats, "mode.enter_hot", "busyrecovery", result_kind(hot_enter.result))
  let _ = lock.unlock(ops, hot_enter.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, h_hot).result
  stats = check_bytes(stats, "mode.enter_hot.db_unchanged", seed_bytes, hot_db.read_bytes()?)
  stats = check_bytes(stats, "mode.enter_hot.journal_unchanged", bytes.from_ints([1, 2, 3, 4, 5, 6, 7, 8])?, sidecar(hot_db, "-journal").read_bytes()?)

  let bad = dir / "mode_bad.db"
  clean_dir_case(bad)
  let bad_bytes = bytes.concat([seed_bytes[..18], bytes.from_ints([2, 1])?, seed_bytes[20..]])?
  bad.write(bad_bytes)?
  let h_bad = ops.open(model.HostStore, bad, model.OpenOptions()).result?
  let st_bad = lock.State(store: model.HostStore, handle: h_bad, level: transaction.Unlocked)
  let bad_before = bad.read_bytes()?
  let bad_enter = wal_write.enter_wal(ops, st_bad, sidecar(bad, "-journal"), limits, transaction.SyncFull)
  stats = check_str(stats, "mode.enter_bad_version", "corrupt", result_kind(bad_enter.result))
  let _ = lock.unlock(ops, bad_enter.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, h_bad).result
  stats = check_bytes(stats, "mode.enter_bad.bytes", bad_before, bad.read_bytes()?)

  let target = dir / "mode_target.db"
  clean_dir_case(target)
  target.write(sql_wal_bytes)?
  {
    let s = sqlite.open(target)?
    let _ = s.execute("INSERT INTO t VALUES (3, 'three'), (4, 'four')")?
    let _ = s.execute("UPDATE t SET v = 'TWO' WHERE id = 2")?
    let _ = s.close()?
  }
  let target_bytes = target.read_bytes()?
  let leave_work = dir / "mode_leave_work.db"
  clean_dir_case(leave_work)
  leave_work.write(sql_wal_bytes)?
  let lw_open = host_session_open(ops, leave_work, limits, 5000)
  var lw_session = match lw_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let lc = wal_write.commit(ops, lw_session.wal, snapshot_for(sql_wal_bytes, target_bytes, page_size, generation_for_image(sql_wal_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt_from(21)?, 5000)
  lw_session.wal = lc.wal
  stats = check_str(stats, "mode.leave_prepare_commit", "ok", commit_kind(lc.result))
  let lw_closed = host_session_close(ops, lw_session)
  stats = check_str(stats, "mode.leave_prepare_close", "ok", result_kind(lw_closed))
  let live_db = leave_work.read_bytes()?
  let live_wal = read_file_or_empty(sidecar(leave_work, "-wal"))
  let live_shm = read_file_or_empty(sidecar(leave_work, "-shm"))

  let sql_leave = dir / "mode_sql_leave.db"
  clean_dir_case(sql_leave)
  sql_leave.write(live_db)?
  sidecar(sql_leave, "-wal").write(live_wal)?
  sidecar(sql_leave, "-shm").write(live_shm)?
  {
    let s = sqlite.open(sql_leave)?
    let _ = s.query("PRAGMA journal_mode=DELETE")?
    let _ = s.close()?
  }
  let sql_leave_bytes = sql_leave.read_bytes()?

  let our_leave = dir / "mode_our_leave.db"
  clean_dir_case(our_leave)
  our_leave.write(live_db)?
  sidecar(our_leave, "-wal").write(live_wal)?
  sidecar(our_leave, "-shm").write(live_shm)?
  let lh = ops.open(model.HostStore, our_leave, model.OpenOptions()).result?
  let lst = lock.State(store: model.HostStore, handle: lh, level: transaction.Unlocked)
  let left = wal_write.leave_wal(ops, lst, sidecar(our_leave, "-wal"), sidecar(our_leave, "-shm"), sidecar(our_leave, "-journal"), limits, transaction.SyncFull, 5000)
  stats = check_str(stats, "mode.leave", "ok", result_kind(left.result))
  let _ = lock.unlock(ops, left.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, lh).result
  stats = check_bytes(stats, "mode.leave.sqlite_bytes", sql_leave_bytes, our_leave.read_bytes()?)
  stats = check_bool(stats, "mode.leave.wal_absent", true, !(sidecar(our_leave, "-wal").exists() ?? false))
  stats = check_bool(stats, "mode.leave.shm_absent", true, !(sidecar(our_leave, "-shm").exists() ?? false))
  stats = check_bool(stats, "mode.leave.journal_absent", true, !(sidecar(our_leave, "-journal").exists() ?? false))
  let expected_leave = sqlite_probe_image_only(dir, "mode_leave_expected", target_bytes)?
  let check_leave = sqlite_probe_image_only(dir, "mode_leave_check", our_leave.read_bytes()?)?
  stats = check_str(stats, "mode.leave.integrity", "ok", check_leave.integrity)
  stats = check_str(stats, "mode.leave.rows", expected_leave.rows, check_leave.rows)
  let opened_leave = sqlite.open(our_leave)?
  let jm_leave = opened_leave.query("PRAGMA journal_mode")?
  stats = check_str(stats, "mode.leave.journal_mode", "delete", rows_text(jm_leave.rows))
  let _ = opened_leave.close()?

  let leave_noop_before = our_leave.read_bytes()?
  let nh = ops.open(model.HostStore, our_leave, model.OpenOptions()).result?
  let nst = lock.State(store: model.HostStore, handle: nh, level: transaction.Unlocked)
  let noop_leave = wal_write.leave_wal(ops, nst, sidecar(our_leave, "-wal"), sidecar(our_leave, "-shm"), sidecar(our_leave, "-journal"), limits, transaction.SyncFull, 0)
  stats = check_str(stats, "mode.leave_noop", "ok", result_kind(noop_leave.result))
  let _ = lock.unlock(ops, noop_leave.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, nh).result
  stats = check_bytes(stats, "mode.leave_noop.bytes", leave_noop_before, our_leave.read_bytes()?)

  let busy_leave = dir / "mode_busy_leave.db"
  clean_dir_case(busy_leave)
  busy_leave.write(live_db)?
  sidecar(busy_leave, "-wal").write(live_wal)?
  sidecar(busy_leave, "-shm").write(live_shm)?
  let busy_ready = dir / "mode_reader.ready"
  let busy_release = dir / "mode_reader.release"
  let busy_out = dir / "mode_reader.out"
  remove_path(busy_ready)
  remove_path(busy_release)
  remove_path(busy_out)
  let busy_spec = ChildSpec(mode: "sqlite_reader", db: busy_leave.display(), ready: busy_ready.display(), release: busy_release.display(), out: busy_out.display(), shm: "", locks: "", row: "")
  let busy_child = process.spawn_duplex(child_command(exe, script, busy_spec), 120s)?
  var busy_reaped = false
  defer { if !busy_reaped { kill_child(busy_child) } }
  wait_for_path(busy_ready, 45000)?
  let busy_before_db = busy_leave.read_bytes()?
  let busy_before_wal = read_file_or_empty(sidecar(busy_leave, "-wal"))
  let bh = ops.open(model.HostStore, busy_leave, model.OpenOptions()).result?
  let bst = lock.State(store: model.HostStore, handle: bh, level: transaction.Unlocked)
  let blocked_leave = wal_write.leave_wal(ops, bst, sidecar(busy_leave, "-wal"), sidecar(busy_leave, "-shm"), sidecar(busy_leave, "-journal"), limits, transaction.SyncFull, 0)
  stats = check_str(stats, "mode.leave_busy_reader", "busy", result_kind(blocked_leave.result))
  let _ = lock.unlock(ops, blocked_leave.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, bh).result
  stats = check_bytes(stats, "mode.leave_busy.db_unchanged", busy_before_db, busy_leave.read_bytes()?)
  stats = check_bytes(stats, "mode.leave_busy.wal_unchanged", busy_before_wal, read_file_or_empty(sidecar(busy_leave, "-wal")))
  stats = check_bool(stats, "mode.leave_busy.wal_present", true, sidecar(busy_leave, "-wal").exists() ?? false)
  stats = check_bool(stats, "mode.leave_busy.no_journal", true, !(sidecar(busy_leave, "-journal").exists() ?? false))
  busy_release.write("go")?
  let busy_status = wait busy_child?
  busy_reaped = true
  stats = check_bool(stats, "mode.leave_busy.child_exit", true, busy_status.ok)
  let bh2 = ops.open(model.HostStore, busy_leave, model.OpenOptions()).result?
  let bst2 = lock.State(store: model.HostStore, handle: bh2, level: transaction.Unlocked)
  let retried_leave = wal_write.leave_wal(ops, bst2, sidecar(busy_leave, "-wal"), sidecar(busy_leave, "-shm"), sidecar(busy_leave, "-journal"), limits, transaction.SyncFull, 5000)
  stats = check_str(stats, "mode.leave_after_reader", "ok", result_kind(retried_leave.result))
  let _ = lock.unlock(ops, retried_leave.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, bh2).result
  stats = check_bool(stats, "mode.leave_after.wal_absent", true, !(sidecar(busy_leave, "-wal").exists() ?? false))
  let busy_check = sqlite_probe_image_only(dir, "mode_busy_check", busy_leave.read_bytes()?)?
  stats = check_str(stats, "mode.leave_after.integrity", "ok", busy_check.integrity)
  stats = check_str(stats, "mode.leave_after.rows", expected_leave.rows, busy_check.rows)

  let rogue_db = dir / "mode_rogue.db"
  clean_dir_case(rogue_db)
  let rogue_base = sqlite_variant(sql_wal_bytes, dir / "mode_rogue_t1.db", ["INSERT INTO t(id, v) VALUES (10, 'ten')"])?
  let rogue_t2 = sqlite_variant(rogue_base, dir / "mode_rogue_t2.db", ["INSERT INTO t(id, v) VALUES (11, 'eleven')"])?
  rogue_db.write(sql_wal_bytes)?
  let rogue_open = host_session_open(ops, rogue_db, limits, 5000)
  var rogue_session = match rogue_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let rc1 = wal_write.commit(ops, rogue_session.wal, snapshot_for(sql_wal_bytes, rogue_base, page_size, generation_for_image(sql_wal_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt_from(22)?, 5000)
  rogue_session.wal = rc1.wal
  stats = check_str(stats, "mode.rogue_commit1", "ok", commit_kind(rc1.result))
  var ro1 = wal_write.CommitOutcome(frames: 0, header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0)), autocheckpoint: null)
  match rc1.result { Ok(value) => { ro1 = value }, Err(_) => {} }
  let rc2 = wal_write.commit(ops, rogue_session.wal, snapshot_for(rogue_base, rogue_t2, page_size, generation_for_image(rogue_base, page_size, ro1.header.salt, ro1.header.max_frame)?)?, limits, transaction.SyncFull, 0, salt_from(23)?, 5000)
  rogue_session.wal = rc2.wal
  stats = check_str(stats, "mode.rogue_commit2", "ok", commit_kind(rc2.result))
  let rogue_closed = host_session_close(ops, rogue_session)
  stats = check_str(stats, "mode.rogue_close", "ok", result_kind(rogue_closed))
  let rogue_shm_bytes = read_file_or_empty(sidecar(rogue_db, "-shm"))
  let patched_mark = bytes.concat([rogue_shm_bytes[..104], bytes.from_ints([1, 0, 0, 0])?, rogue_shm_bytes[108..]])?
  sidecar(rogue_db, "-shm").write(patched_mark)?
  let rogue_ready = dir / "rogue.ready"
  let rogue_release = dir / "rogue.release"
  remove_path(rogue_ready)
  remove_path(rogue_release)
  let rogue_spec = ChildSpec(mode: "locker", db: "", ready: rogue_ready.display(), release: rogue_release.display(), out: "", shm: sidecar(rogue_db, "-shm").display(), locks: "128:shared,124:shared", row: "")
  let rogue_child = process.spawn_duplex(child_command(exe, script, rogue_spec), 120s)?
  var rogue_reaped = false
  defer { if !rogue_reaped { kill_child(rogue_child) } }
  wait_for_path(rogue_ready, 45000)?
  let rh = ops.open(model.HostStore, rogue_db, model.OpenOptions()).result?
  let rst = lock.State(store: model.HostStore, handle: rh, level: transaction.Unlocked)
  let rogue_leave = wal_write.leave_wal(ops, rst, sidecar(rogue_db, "-wal"), sidecar(rogue_db, "-shm"), sidecar(rogue_db, "-journal"), limits, transaction.SyncFull, 200)
  stats = check_str(stats, "mode.leave_rogue_mark", "busy", result_kind(rogue_leave.result))
  let _ = lock.unlock(ops, rogue_leave.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, rh).result
  stats = check_bool(stats, "mode.leave_rogue.wal_present", true, sidecar(rogue_db, "-wal").exists() ?? false)
  stats = check_bool(stats, "mode.leave_rogue.shm_present", true, sidecar(rogue_db, "-shm").exists() ?? false)
  stats = check_bool(stats, "mode.leave_rogue.no_journal", true, !(sidecar(rogue_db, "-journal").exists() ?? false))
  rogue_release.write("go")?
  let rogue_status = wait rogue_child?
  rogue_reaped = true
  stats = check_bool(stats, "mode.leave_rogue.child_exit", true, rogue_status.ok)
  let rh2 = ops.open(model.HostStore, rogue_db, model.OpenOptions()).result?
  let rst2 = lock.State(store: model.HostStore, handle: rh2, level: transaction.Unlocked)
  let rogue_retry = wal_write.leave_wal(ops, rst2, sidecar(rogue_db, "-wal"), sidecar(rogue_db, "-shm"), sidecar(rogue_db, "-journal"), limits, transaction.SyncFull, 5000)
  stats = check_str(stats, "mode.leave_rogue_retry", "ok", result_kind(rogue_retry.result))
  let _ = lock.unlock(ops, rogue_retry.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, rh2).result
  stats = check_bool(stats, "mode.leave_rogue_retry.wal_absent", true, !(sidecar(rogue_db, "-wal").exists() ?? false))
  stats = check_bool(stats, "mode.leave_rogue_retry.shm_absent", true, !(sidecar(rogue_db, "-shm").exists() ?? false))
  let rogue_expected = sqlite_probe_image_only(dir, "mode_rogue_expected", rogue_t2)?
  let rogue_check = sqlite_probe_image_only(dir, "mode_rogue_check", rogue_db.read_bytes()?)?
  stats = check_str(stats, "mode.leave_rogue.integrity", "ok", rogue_check.integrity)
  stats = check_str(stats, "mode.leave_rogue.rows", rogue_expected.rows, rogue_check.rows)
  Ok(stats)
}


proc wait_for_path(path: Path, timeout_ms: Int) -> Result[Unit] {
  var seen = false
  let rounds = timeout_ms / 10 + 1
  for i in range(rounds) {
    if path.exists() ?? false {
      seen = true
      break
    }
    time.sleep(10ms)?
  }
  if !seen {
    fail f"timed out waiting for {path.display()}"
  }
  Ok(())
}

proc child_spec(mode: Str) -> ChildSpec {
  ChildSpec(mode: mode, db: "", ready: "", release: "", out: "", shm: "", locks: "", row: "")
}

proc child_command(exe: Path, script: Path, spec: ChildSpec) -> Command {
  process.command_argv(exe, [exe.display(), script.display()], env: {
    WW_CHILD: "true",
    WW_MODE: spec.mode,
    WW_DB: spec.db,
    WW_READY: spec.ready,
    WW_RELEASE: spec.release,
    WW_OUT: spec.out,
    WW_SHM: spec.shm,
    WW_LOCKS: spec.locks,
    WW_ROW: spec.row,
  })
}

proc locker_child(ops: model.Ops, exe: Path, script: Path, dir: Path, tag: Str, shm_path: Path, locks: Str) -> Result[ProcessHandle] {
  let ready = dir / f"{tag}.ready"
  let release = dir / f"{tag}.release"
  remove_path(ready)
  remove_path(release)
  let spec = ChildSpec(mode: "locker", db: "", ready: ready.display(), release: release.display(), out: "", shm: shm_path.display(), locks: locks, row: "")
  let command = child_command(exe, script, spec)
  let child = process.spawn_duplex(command, 120s)?
  Ok(child)
}

proc release_child(ops: model.Ops, dir: Path, tag: Str, child: ProcessHandle) -> Result[Unit] {
  let release = dir / f"{tag}.release"
  release.write("go")?
  let status = wait child?
  if !status.ok {
    fail f"child {tag} exited with failure"
  }
  Ok(())
}

proc kill_child(child: ProcessHandle) {
  let _ = process.kill(child.pid, signal: "KILL")
  let _ = wait child
}

proc run_locker() -> Result[Unit] {
  let shm_path = fp"{env.get_or("WW_SHM", "")?}"
  let ready_path = fp"{env.get_or("WW_READY", "")?}"
  let release_path = fp"{env.get_or("WW_RELEASE", "")?}"
  let locks_text = env.get_or("WW_LOCKS", "")?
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
  wait_for_path(release_path, 60000)?
  var index = 0
  while index < offsets.len() {
    fs.set_range(file, offsets[index] as UInt, 1 as UInt, .Unlocked)?
    index += 1
  }
  let _ = file.close()?
  Ok(())
}

proc run_sqlite_reader() -> Result[Unit] {
  let db_path = fp"{env.get_or("WW_DB", "")?}"
  let ready_path = fp"{env.get_or("WW_READY", "")?}"
  let release_path = fp"{env.get_or("WW_RELEASE", "")?}"
  let out_path = fp"{env.get_or("WW_OUT", "")?}"
  let db = sqlite.open(db_path, busy_timeout: 5000ms)?
  let _ = db.begin()?
  let first = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
  ready_path.write(rows_text(first.rows))?
  wait_for_path(release_path, 60000)?
  let second = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
  out_path.write(rows_text(second.rows))?
  let _ = db.rollback()?
  let _ = db.close()?
  Ok(())
}

proc run_sqlite_checkpoint() -> Result[Unit] {
  let db_path = fp"{env.get_or("WW_DB", "")?}"
  let out_path = fp"{env.get_or("WW_OUT", "")?}"
  let db = sqlite.open(db_path, busy_timeout: 5000ms)?
  let result = db.query("PRAGMA wal_checkpoint(PASSIVE)")?
  out_path.write(rows_text(result.rows))?
  let _ = db.close()?
  Ok(())
}

proc run_sqlite_insert() -> Result[Unit] {
  let db_path = fp"{env.get_or("WW_DB", "")?}"
  let row_id = env.int("WW_ROW", 900)?
  let db = sqlite.open(db_path, busy_timeout: 5000ms)?
  let _ = db.execute("INSERT INTO t(id, v) VALUES (?, ?)", params: [row_id, "from-sqlite"])?
  let _ = db.close()?
  Ok(())
}

proc run_wal_reader() -> Result[Unit] {
  let db_path = fp"{env.get_or("WW_DB", "")?}"
  let ready_path = fp"{env.get_or("WW_READY", "")?}"
  let release_path = fp"{env.get_or("WW_RELEASE", "")?}"
  let out_path = fp"{env.get_or("WW_OUT", "")?}"
  let db_file = fs.open_file(db_path)?
  let wal_file = fs.open_file(sidecar(db_path, "-wal"))?
  let shm_file = fs.open_file(sidecar(db_path, "-shm"), writable: true)?
  let ops = hostfile.host_operations()
  let state = lock.State(store: model.HostStore, handle: model.HostHandle(db_file), level: transaction.Unlocked)
  let began = wal_read.begin_read(ops, state, wal_file, shm_file, lim(0, 1000000), 0)
  match began.result {
    Ok(_) => {}
    Err(error) => {
      fail f"wal reader child begin failed: {error.message}"
    }
  }
  if began.snapshot == null {
    fail "wal reader child got no snapshot"
  }
  let snap = began.snapshot
  var image = bytes.from_text("")
  var number = 1
  while number <= snap.page_count {
    image = bytes.concat([image, wal_read.read_page(snap, number)?])
    number += 1
  }
  ready_path.write(f"{snap.read_mark}")?
  wait_for_path(release_path, 60000)?
  var image_after = bytes.from_text("")
  number = 1
  while number <= snap.page_count {
    image_after = bytes.concat([image_after, wal_read.read_page(snap, number)?])
    number += 1
  }
  if image.hex() != image_after.hex() {
    fail "wal reader snapshot changed while held"
  }
  out_path.write(image)?
  match wal_read.end_read(snap) {
    Ok(_) => {}
    Err(error) => { fail f"wal reader child end failed: {error.message}" }
  }
  let _ = lock.unlock(ops, began.state, transaction.Unlocked)
  let _ = db_file.close()?
  let _ = wal_file.close()?
  let _ = shm_file.close()?
  Ok(())
}

proc run_child() -> Result[Unit] {
  let mode = env.get_or("WW_MODE", "")?
  if mode == "locker" {
    run_locker()?
    return Ok(())
  }
  if mode == "sqlite_reader" {
    run_sqlite_reader()?
    return Ok(())
  }
  if mode == "sqlite_checkpoint" {
    run_sqlite_checkpoint()?
    return Ok(())
  }
  if mode == "sqlite_insert" {
    run_sqlite_insert()?
    return Ok(())
  }
  if mode == "wal_reader" {
    run_wal_reader()?
    return Ok(())
  }
  fail f"unknown child mode {mode}"
}

proc parse_checkpoint_row(text: Str) -> Result[List[Int]] {
  var values: List[Int] = []
  let parts = text.trim().split(separator: "|")
  for part in parts {
    values += [part.parse_int_decimal()?]
  }
  Ok(values)
}

proc image_from_wal_snapshot(snapshot: wal_read.Snapshot) -> Result[Bytes] {
  var logical = bytes.from_text("")
  var number = 1
  while number <= snapshot.page_count {
    let data = wal_read.read_page(snapshot, number)?
    logical = bytes.concat([logical, data])
    number += 1
  }
  Ok(logical)
}

proc check_marks_and_concurrency(dir: Path, exe: Path, script: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(200, 1000000)
  let page_size = 512
  let base_img = dir / "conc_base.bin"
  clean_dir_case(base_img)
  sqlite_make_base(base_img, page_size)?
  let base_bytes = base_img.read_bytes()?
  let t1_bytes = sqlite_variant(base_bytes, dir / "conc_t1.db", ["INSERT INTO t(id, v) VALUES (50, 'fifty')"])?
  let t2_bytes = sqlite_variant(t1_bytes, dir / "conc_t2.db", ["UPDATE t SET v = 'forty-plus' WHERE id = 40"])?
  let expected1 = sqlite_probe_image_only(dir, "conc_expected1", t1_bytes)?
  let expected2 = sqlite_probe_image_only(dir, "conc_expected2", t2_bytes)?
  let expected1_summary = f"{expected1.summary.count}|{expected1.summary.total}"
  let expected2_summary = f"{expected2.summary.count}|{expected2.summary.total}"

  let work = dir / "conc_work.db"
  clean_dir_case(work)
  work.write(base_bytes)?
  let opened = host_session_open(ops, work, limits, 5000)
  var session = match opened {
    Ok(value) => value,
    Err(error) => { return Err(error) },
  }
  let salt1 = salt_from(31)?
  let c1 = wal_write.commit(ops, session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt1, 5000)
  session.wal = c1.wal
  stats = check_str(stats, "conc.commit1", "ok", commit_kind(c1.result))
  var o1 = wal_write.CommitOutcome(frames: 0, header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0)), autocheckpoint: null)
  match c1.result { Ok(value) => { o1 = value }, Err(_) => {} }
  let reader_ready = dir / "reader.ready"
  let reader_release = dir / "reader.release"
  let reader_out = dir / "reader.out"
  remove_path(reader_ready)
  remove_path(reader_release)
  remove_path(reader_out)
  let reader_spec = ChildSpec(mode: "sqlite_reader", db: work.display(), ready: reader_ready.display(), release: reader_release.display(), out: reader_out.display(), shm: "", locks: "", row: "")
  let reader_child = process.spawn_duplex(child_command(exe, script, reader_spec), 120s)?
  var reader_reaped = false
  defer {
    if !reader_reaped { kill_child(reader_child) }
  }
  wait_for_path(reader_ready, 45000)?
  let reader_first = reader_ready.read_text()?.trim()
  stats = check_str(stats, "conc.reader.started_at_t1", expected1_summary, reader_first)
  let base2 = generation_for_image(t1_bytes, page_size, o1.header.salt, o1.header.max_frame)?
  let c2 = wal_write.commit(ops, session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, base2)?, limits, transaction.SyncFull, 0, salt_from(32)?, 5000)
  session.wal = c2.wal
  stats = check_str(stats, "conc.commit2_with_reader", "ok", commit_kind(c2.result))
  var o2 = o1
  match c2.result { Ok(value) => { o2 = value }, Err(_) => {} }
  let mark1 = o1.header.max_frame
  let max2 = o2.header.max_frame
  stats = check_bool(stats, "conc.mark_older", mark1 < max2, true)
  let cp_passive = wal_write.checkpoint(ops, session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  session.wal = cp_passive.wal
  match cp_passive.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.passive.busy", false, value.busy)
      stats = check_int(stats, "conc.passive.log", max2, value.log)
      stats = check_int(stats, "conc.passive.checkpointed", mark1, value.checkpointed)
      stats = check_bool(stats, "conc.passive.not_past_mark", true, value.checkpointed <= mark1)
    }
    Err(error) => { stats = check_str(stats, "conc.passive.result", "ok", db_kind(error)) }
  }
  let cp_full = wal_write.checkpoint(ops, session.wal, .Full, limits, transaction.SyncFull, null, 120)
  session.wal = cp_full.wal
  match cp_full.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.full.busy", true, value.busy)
      stats = check_int(stats, "conc.full.log", max2, value.log)
      stats = check_int(stats, "conc.full.checkpointed", mark1, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.full.result", "ok", db_kind(error)) }
  }
  let wal_before = read_file_or_empty(sidecar(work, "-wal"))
  let shm_before = read_file_or_empty(sidecar(work, "-shm"))
  let header_before = shm_header(shm_before)?
  let cp_restart = wal_write.checkpoint(ops, session.wal, .Restart, limits, transaction.SyncFull, null, 120)
  session.wal = cp_restart.wal
  match cp_restart.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.restart.busy", true, value.busy)
      stats = check_int(stats, "conc.restart.log", max2, value.log)
      stats = check_int(stats, "conc.restart.checkpointed", mark1, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.restart.result", "ok", db_kind(error)) }
  }
  let cp_trunc = wal_write.checkpoint(ops, session.wal, .Truncate, limits, transaction.SyncFull, salt_from(33)?, 120)
  session.wal = cp_trunc.wal
  match cp_trunc.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.truncate.busy", true, value.busy)
      stats = check_int(stats, "conc.truncate.log", max2, value.log)
      stats = check_int(stats, "conc.truncate.checkpointed", mark1, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.truncate.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "conc.truncate.wal_unchanged", wal_before, read_file_or_empty(sidecar(work, "-wal")))
  let header_after_blocked = shm_header(read_file_or_empty(sidecar(work, "-shm")))?
  stats = check_bytes(stats, "conc.truncate.header_salt_unchanged", header_before.salt, header_after_blocked.salt)
  stats = check_int(stats, "conc.truncate.header_max_unchanged", max2, header_after_blocked.max_frame)
  reader_release.write("go")?
  let reader_status = wait reader_child?
  reader_reaped = true
  stats = check_bool(stats, "conc.reader.exit", true, reader_status.ok)
  let reader_second = reader_out.read_text()?.trim()
  stats = check_str(stats, "conc.reader.snapshot_stable", expected1_summary, reader_second)
  let cp_final = wal_write.checkpoint(ops, session.wal, .Truncate, limits, transaction.SyncFull, salt_from(34)?, 5000)
  session.wal = cp_final.wal
  match cp_final.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.final_truncate.busy", false, value.busy)
      stats = check_int(stats, "conc.final_truncate.log", 0, value.log)
      stats = check_int(stats, "conc.final_truncate.ckpt", 0, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.final_truncate.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "conc.final_db", t2_bytes, work.read_bytes()?)
  let final_check = sqlite_probe_image_only(dir, "conc_final_check", work.read_bytes()?)?
  stats = check_str(stats, "conc.final.integrity", "ok", final_check.integrity)
  stats = check_str(stats, "conc.final.rows", expected2.rows, final_check.rows)
  let closed = host_session_close(ops, session)
  stats = check_str(stats, "conc.close", "ok", result_kind(closed))

  let work2 = dir / "conc_work2.db"
  clean_dir_case(work2)
  work2.write(base_bytes)?
  let w2_open = host_session_open(ops, work2, limits, 5000)
  var w2_session = match w2_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let w2c1 = wal_write.commit(ops, w2_session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt_from(35)?, 5000)
  w2_session.wal = w2c1.wal
  stats = check_str(stats, "conc.work2.commit", "ok", commit_kind(w2c1.result))
  var w2o1 = o1
  match w2c1.result { Ok(value) => { w2o1 = value }, Err(_) => {} }
  let w2_closed = host_session_close(ops, w2_session)
  stats = check_str(stats, "conc.work2.close", "ok", result_kind(w2_closed))
  let rd_db = fs.open_file(work2, writable: false)?
  let rd_wal = fs.open_file(sidecar(work2, "-wal"), writable: false)?
  let rd_shm = fs.open_file(sidecar(work2, "-shm"))?
  let rd_state = lock.State(store: model.HostStore, handle: model.HostHandle(rd_db), level: transaction.Unlocked)
  let snap_begin = wal_read.begin_read(ops, rd_state, rd_wal, rd_shm, limits, 5000)
  match snap_begin.result {
    Ok(_) => {}
    Err(error) => { stats = check_str(stats, "conc.our_reader.begin", "ok", db_kind(error)) }
  }
  if snap_begin.snapshot != null {
    let snap = snap_begin.snapshot
    let mark_before = snap.read_mark
    stats = check_int(stats, "conc.our_reader.mark", w2o1.header.max_frame, mark_before)
    let image_before = image_from_wal_snapshot(snap)?
    stats = check_bytes(stats, "conc.our_reader.image", t1_bytes, image_before)
    let insert_spec = ChildSpec(mode: "sqlite_insert", db: work2.display(), ready: "", release: "", out: "", shm: "", locks: "", row: "900")
    let insert_child = process.spawn_duplex(child_command(exe, script, insert_spec), 120s)?
    let insert_status = wait insert_child?
    stats = check_bool(stats, "conc.sqlite_insert.exit", true, insert_status.ok)
    let checkpoint_out = dir / "sqlite_ckpt.out"
    remove_path(checkpoint_out)
    let ckpt_spec = ChildSpec(mode: "sqlite_checkpoint", db: work2.display(), ready: "", release: "", out: checkpoint_out.display(), shm: "", locks: "", row: "")
    let ckpt_child = process.spawn_duplex(child_command(exe, script, ckpt_spec), 120s)?
    let ckpt_status = wait ckpt_child?
    stats = check_bool(stats, "conc.sqlite_checkpoint.exit", true, ckpt_status.ok)
    let ckpt_text = checkpoint_out.read_text()?.trim()
    let ckpt_values = parse_checkpoint_row(ckpt_text)?
    if ckpt_values.len() == 3 {
      stats = check_int(stats, "conc.sqlite_ckpt.busy", 0, ckpt_values[0])
      stats = check_bool(stats, "conc.sqlite_ckpt.respects_mark", true, ckpt_values[2] <= mark_before)
      stats = check_bool(stats, "conc.sqlite_ckpt.advanced_log", true, ckpt_values[1] > mark_before)
      stats = check_bool(stats, "conc.sqlite_ckpt.did_not_pass", true, ckpt_values[2] < ckpt_values[1])
    } else {
      stats = check_int(stats, "conc.sqlite_ckpt.columns", 3, ckpt_values.len())
    }
    let image_after = image_from_wal_snapshot(snap)?
    stats = check_bytes(stats, "conc.our_reader.image_stable", image_before, image_after)
    stats = check_str(stats, "conc.our_reader.end", "ok", result_kind(wal_read.end_read(snap)))
  }
  let _ = lock.unlock(ops, snap_begin.state, transaction.Unlocked)
  let _ = rd_shm.close()?
  let _ = rd_wal.close()?
  let _ = rd_db.close()?
  let w2_live_db = work2.read_bytes()?
  let w2_live_wal = read_file_or_empty(sidecar(work2, "-wal"))
  let w2_live_shm = read_file_or_empty(sidecar(work2, "-shm"))
  let probe2 = sqlite_probe_image(dir, "conc_work2_probe", w2_live_db, w2_live_wal, true, true, w2_live_shm)?
  stats = check_str(stats, "conc.work2.probe.integrity", "ok", probe2.integrity)
  stats = check_int(stats, "conc.work2.probe.count", expected1.summary.count + 1, probe2.summary.count)
  let w2_reopen = host_session_open(ops, work2, limits, 5000)
  var w2r_session = match w2_reopen { Ok(value) => value, Err(error) => { return Err(error) } }
  let w2r_trunc = wal_write.checkpoint(ops, w2r_session.wal, .Truncate, limits, transaction.SyncFull, salt_from(36)?, 5000)
  w2r_session.wal = w2r_trunc.wal
  match w2r_trunc.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.work2.truncate.busy", false, value.busy)
      stats = check_int(stats, "conc.work2.truncate.log", 0, value.log)
      stats = check_int(stats, "conc.work2.truncate.ckpt", 0, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.work2.truncate.result", "ok", db_kind(error)) }
  }
  let w2r_closed = host_session_close(ops, w2r_session)
  stats = check_str(stats, "conc.work2.reopen.close", "ok", result_kind(w2r_closed))
  let w2_final = sqlite_probe_image_only(dir, "conc_work2_final", work2.read_bytes()?)?
  stats = check_str(stats, "conc.work2.final.integrity", "ok", w2_final.integrity)
  stats = check_int(stats, "conc.work2.final.count", expected1.summary.count + 1, w2_final.summary.count)

  let work3 = dir / "conc_work3.db"
  clean_dir_case(work3)
  work3.write(base_bytes)?
  let w3_open = host_session_open(ops, work3, limits, 5000)
  var w3_session = match w3_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let w3c1 = wal_write.commit(ops, w3_session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt_from(37)?, 5000)
  w3_session.wal = w3c1.wal
  stats = check_str(stats, "conc.work3.commit1", "ok", commit_kind(w3c1.result))
  var w3o1 = o1
  match w3c1.result { Ok(value) => { w3o1 = value }, Err(_) => {} }
  let locker1 = locker_child(ops, exe, script, dir, "write_lock", sidecar(work3, "-shm"), "128:shared,120:excl")?
  var locker1_reaped = false
  defer { if !locker1_reaped { kill_child(locker1) } }
  wait_for_path(dir / "write_lock.ready", 45000)?
  let base3 = generation_for_image(t1_bytes, page_size, w3o1.header.salt, w3o1.header.max_frame)?
  let c_blocked = wal_write.commit(ops, w3_session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, base3)?, limits, transaction.SyncFull, 0, salt_from(38)?, 0)
  w3_session.wal = c_blocked.wal
  stats = check_str(stats, "conc.write_lock_busy", "busy", commit_kind(c_blocked.result))
  let c_blocked_wait = wal_write.commit(ops, w3_session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, base3)?, limits, transaction.SyncFull, 0, salt_from(39)?, 80)
  w3_session.wal = c_blocked_wait.wal
  stats = check_str(stats, "conc.write_lock_busy_wait", "busy", commit_kind(c_blocked_wait.result))
  let cp_during_writer = wal_write.checkpoint(ops, w3_session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  w3_session.wal = cp_during_writer.wal
  match cp_during_writer.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.passive_during_writer.busy", false, value.busy)
      stats = check_int(stats, "conc.passive_during_writer.log", w3o1.header.max_frame, value.log)
      stats = check_int(stats, "conc.passive_during_writer.ckpt", w3o1.header.max_frame, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.passive_during_writer.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "conc.passive_during_writer.db", t1_bytes, work3.read_bytes()?)
  let cp_full_busy = wal_write.checkpoint(ops, w3_session.wal, .Full, limits, transaction.SyncFull, null, 80)
  w3_session.wal = cp_full_busy.wal
  match cp_full_busy.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.full_write_lock.busy", true, value.busy)
      stats = check_int(stats, "conc.full_write_lock.log", w3o1.header.max_frame, value.log)
    }
    Err(error) => { stats = check_str(stats, "conc.full_write_lock.result", "ok", db_kind(error)) }
  }
  release_child(ops, dir, "write_lock", locker1)?
  locker1_reaped = true
  let c_after_release = wal_write.commit(ops, w3_session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, base3)?, limits, transaction.SyncFull, 0, salt_from(40)?, 5000)
  w3_session.wal = c_after_release.wal
  stats = check_str(stats, "conc.commit_after_release", "ok", commit_kind(c_after_release.result))
  var w3o2 = w3o1
  match c_after_release.result { Ok(value) => { w3o2 = value }, Err(_) => {} }
  let locker2 = locker_child(ops, exe, script, dir, "ckpt_lock", sidecar(work3, "-shm"), "128:shared,121:excl")?
  var locker2_reaped = false
  defer { if !locker2_reaped { kill_child(locker2) } }
  wait_for_path(dir / "ckpt_lock.ready", 45000)?
  let cp_ckpt_busy = wal_write.checkpoint(ops, w3_session.wal, .Passive, limits, transaction.SyncFull, null, 100)
  w3_session.wal = cp_ckpt_busy.wal
  match cp_ckpt_busy.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.ckpt_lock_busy.flag", true, value.busy)
      stats = check_int(stats, "conc.ckpt_lock_busy.log", -1, value.log)
      stats = check_int(stats, "conc.ckpt_lock_busy.ckpt", -1, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.ckpt_lock_busy.result", "ok", db_kind(error)) }
  }
  let base4 = generation_for_image(t2_bytes, page_size, w3o2.header.salt, w3o2.header.max_frame)?
  let t3_bytes = sqlite_variant(t2_bytes, dir / "conc_t3.db", ["UPDATE t SET v = 'thirty-nine' WHERE id = 39"])?
  let c_during_ckpt_lock = wal_write.commit(ops, w3_session.wal, snapshot_for(t2_bytes, t3_bytes, page_size, base4)?, limits, transaction.SyncFull, 0, salt_from(41)?, 5000)
  w3_session.wal = c_during_ckpt_lock.wal
  stats = check_str(stats, "conc.commit_during_ckpt_lock", "ok", commit_kind(c_during_ckpt_lock.result))
  release_child(ops, dir, "ckpt_lock", locker2)?
  locker2_reaped = true
  let w3_closed = host_session_close(ops, w3_session)
  stats = check_str(stats, "conc.work3.close", "ok", result_kind(w3_closed))

  let work4 = dir / "conc_work4.db"
  clean_dir_case(work4)
  work4.write(base_bytes)?
  let dms_shm = sidecar(work4, "-shm")
  let dms_ready = dir / "dms.ready"
  let dms_release = dir / "dms.release"
  remove_path(dms_ready)
  remove_path(dms_release)
  let dms_spec = ChildSpec(mode: "locker", db: "", ready: dms_ready.display(), release: dms_release.display(), out: "", shm: dms_shm.display(), locks: "128:excl", row: "")
  let dms_child = process.spawn_duplex(child_command(exe, script, dms_spec), 120s)?
  var dms_reaped = false
  defer { if !dms_reaped { kill_child(dms_child) } }
  wait_for_path(dms_ready, 45000)?
  let dms_open = host_session_open(ops, work4, limits, 150)
  match dms_open {
    Err(error) => stats = check_str(stats, "conc.dms_exclusive.open", "busy", db_kind(error)),
    Ok(session_value) => {
      stats = check_str(stats, "conc.dms_exclusive.open", "busy", "ok")
      let _ = host_session_close(ops, session_value)
    }
  }
  release_child(ops, dir, "dms", dms_child)?
  dms_reaped = true
  let dms_after = host_session_open(ops, work4, limits, 5000)
  match dms_after {
    Ok(session_value) => {
      stats = check_str(stats, "conc.dms_after.open", "ok", "ok")
      let _ = host_session_close(ops, session_value)
    }
    Err(error) => stats = check_str(stats, "conc.dms_after.open", "ok", db_kind(error)),
  }

  let work5 = dir / "conc_work5.db"
  clean_dir_case(work5)
  work5.write(base_bytes)?
  let w5_open = host_session_open(ops, work5, limits, 5000)
  var w5_session = match w5_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let w5_salt = salt_from(43)?
  let w5c1 = wal_write.commit(ops, w5_session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, w5_salt, 5000)
  w5_session.wal = w5c1.wal
  stats = check_str(stats, "conc.work5.commit1", "ok", commit_kind(w5c1.result))
  var w5o1 = wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0))
  match w5c1.result { Ok(value) => { w5o1 = value.header }, Err(_) => {} }
  let eng_ready = dir / "eng_reader.ready"
  let eng_release = dir / "eng_reader.release"
  let eng_out = dir / "eng_reader.out"
  remove_path(eng_ready)
  remove_path(eng_release)
  remove_path(eng_out)
  let eng_spec = ChildSpec(mode: "wal_reader", db: work5.display(), ready: eng_ready.display(), release: eng_release.display(), out: eng_out.display(), shm: "", locks: "", row: "")
  let eng_child = process.spawn_duplex(child_command(exe, script, eng_spec), 120s)?
  var eng_reaped = false
  defer { if !eng_reaped { kill_child(eng_child) } }
  wait_for_path(eng_ready, 45000)?
  let eng_mark = eng_ready.read_text()?.trim().parse_int_decimal()?
  stats = check_int(stats, "conc.eng_reader.mark", w5o1.max_frame, eng_mark)
  let w5_base2 = generation_for_image(t1_bytes, page_size, w5o1.salt, w5o1.max_frame)?
  let w5c2 = wal_write.commit(ops, w5_session.wal, snapshot_for(t1_bytes, t2_bytes, page_size, w5_base2)?, limits, transaction.SyncFull, 0, salt_from(44)?, 5000)
  w5_session.wal = w5c2.wal
  stats = check_str(stats, "conc.work5.commit2", "ok", commit_kind(w5c2.result))
  var w5o2 = w5o1
  match w5c2.result { Ok(value) => { w5o2 = value.header }, Err(_) => {} }
  let w5cp1 = wal_write.checkpoint(ops, w5_session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  w5_session.wal = w5cp1.wal
  match w5cp1.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.eng_reader_checkpoint.busy", false, value.busy)
      stats = check_bool(stats, "conc.eng_reader_checkpoint.below_mark", true, value.checkpointed <= eng_mark)
      stats = check_bool(stats, "conc.eng_reader_checkpoint.partial", true, value.checkpointed < w5o2.max_frame)
    }
    Err(error) => { stats = check_str(stats, "conc.eng_reader_checkpoint.result", "ok", db_kind(error)) }
  }
  let w5cp2 = wal_write.checkpoint(ops, w5_session.wal, .Full, limits, transaction.SyncFull, null, 100)
  w5_session.wal = w5cp2.wal
  match w5cp2.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.eng_reader_full.busy", true, value.busy)
      stats = check_bool(stats, "conc.eng_reader_full.below_mark", true, value.checkpointed <= eng_mark)
    }
    Err(error) => { stats = check_str(stats, "conc.eng_reader_full.result", "ok", db_kind(error)) }
  }
  eng_release.write("go")?
  let eng_status = wait eng_child?
  eng_reaped = true
  stats = check_bool(stats, "conc.eng_reader.exit", true, eng_status.ok)
  stats = check_bytes(stats, "conc.eng_reader.image", t1_bytes, eng_out.read_bytes()?)
  let w5cp3 = wal_write.checkpoint(ops, w5_session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  w5_session.wal = w5cp3.wal
  match w5cp3.result {
    Ok(value) => {
      stats = check_bool(stats, "conc.eng_reader_released.busy", false, value.busy)
      stats = check_int(stats, "conc.eng_reader_released.ckpt", w5o2.max_frame, value.checkpointed)
    }
    Err(error) => { stats = check_str(stats, "conc.eng_reader_released.result", "ok", db_kind(error)) }
  }
  stats = check_bytes(stats, "conc.eng_reader_released.db", t2_bytes, work5.read_bytes()?)
  let w5_closed = host_session_close(ops, w5_session)
  stats = check_str(stats, "conc.work5.close", "ok", result_kind(w5_closed))
  Ok(stats)
}


proc be_u32_test(value: Int) -> Result[Bytes] {
  match bytes.pack_be(value, 4) {
    Ok(data) => Ok(data),
    Err(error) => Err(failure.DbError.Range(message: error.message)),
  }
}

proc check_commit_failure(stats: Stats, label: Str, expected: Str, call: wal_write.CommitCall, db_path: Path, before_db: Bytes, before_wal: Bytes, before_shm: Bytes) -> Stats {
  var next = check_str(stats, label, expected, commit_kind(call.result))
  next = check_bytes(next, label + ".db", before_db, read_file_or_empty(db_path))
  next = check_bytes(next, label + ".wal", before_wal, read_file_or_empty(sidecar(db_path, "-wal")))
  next = check_bytes(next, label + ".shm", before_shm, read_file_or_empty(sidecar(db_path, "-shm")))
  next
}

proc check_fail_closed(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ops = host_operations()
  let limits = lim(100, 1000000)
  let page_size = 512
  let base_img = dir / "fc_base.bin"
  clean_dir_case(base_img)
  sqlite_make_base(base_img, page_size)?
  let base_bytes = base_img.read_bytes()?
  let t1_bytes = sqlite_variant(base_bytes, dir / "fc_t1.db", ["INSERT INTO t(id, v) VALUES (600, 'six-hundred')"])?
  let t2_bytes = sqlite_variant(t1_bytes, dir / "fc_t2.db", ["UPDATE t SET v = 'five-hundred' WHERE id = 39"])?

  let neg_db = dir / "fc_neg.db"
  clean_dir_case(neg_db)
  neg_db.write(base_bytes)?
  let neg_db_handle = ops.open(model.HostStore, neg_db, model.OpenOptions()).result?
  let neg_wal_handle = ops.open(model.HostStore, sidecar(neg_db, "-wal"), model.OpenOptions(create: true)).result?
  let neg_shm_handle = ops.open(model.HostStore, sidecar(neg_db, "-shm"), model.OpenOptions(create: true)).result?
  let neg_state = lock.State(store: model.HostStore, handle: neg_db_handle, level: transaction.Unlocked)
  let neg_before_wal = read_file_or_empty(sidecar(neg_db, "-wal"))
  let neg_before_shm = read_file_or_empty(sidecar(neg_db, "-shm"))
  let neg_limits = wal_write.open_wal(ops, neg_state, neg_wal_handle, neg_shm_handle, sidecar(neg_db, "-wal"), lim(-1, 1000000), 0)
  stats = check_str(stats, "fc.open_negative_limits", "misuse", result_kind(neg_limits.result))
  let neg_timeout = wal_write.open_wal(ops, neg_state, neg_wal_handle, neg_shm_handle, sidecar(neg_db, "-wal"), limits, -1)
  stats = check_str(stats, "fc.open_negative_timeout", "misuse", result_kind(neg_timeout.result))
  stats = check_bytes(stats, "fc.open_negative_wal", neg_before_wal, read_file_or_empty(sidecar(neg_db, "-wal")))
  stats = check_bytes(stats, "fc.open_negative_shm", neg_before_shm, read_file_or_empty(sidecar(neg_db, "-shm")))
  let _ = ops.close(model.HostStore, neg_shm_handle)
  let _ = ops.close(model.HostStore, neg_wal_handle)
  let _ = ops.close(model.HostStore, neg_db_handle)

  let work = dir / "fc_work.db"
  clean_dir_case(work)
  work.write(base_bytes)?
  let opened = host_session_open(ops, work, limits, 5000)
  var session = match opened { Ok(value) => value, Err(error) => { return Err(error) } }
  let salt1 = salt_from(51)?
  let c1 = wal_write.commit(ops, session.wal, snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?, limits, transaction.SyncFull, 0, salt1, 5000)
  session.wal = c1.wal
  stats = check_str(stats, "fc.commit1", "ok", commit_kind(c1.result))
  var o1 = wal_write.CommitOutcome(frames: 0, header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: wal_format.Checksum(s1: 0, s2: 0), salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0)), autocheckpoint: null)
  match c1.result { Ok(value) => { o1 = value }, Err(_) => {} }
  let base2 = generation_for_image(t1_bytes, page_size, o1.header.salt, o1.header.max_frame)?
  let snap_valid = snapshot_for(t1_bytes, t2_bytes, page_size, base2)?
  let before_db = work.read_bytes()?
  let before_wal = read_file_or_empty(sidecar(work, "-wal"))
  let before_shm = read_file_or_empty(sidecar(work, "-shm"))
  let page512 = image_slice(t2_bytes, 2, page_size)
  let bad_salt_len = salt_from(52)?
  let short_salt = bad_salt_len.slice(0, 7)

  let neg_lim = wal_write.commit(ops, session.wal, snap_valid, lim(-1, 1000000), transaction.SyncFull, 0, null, 0)
  session.wal = neg_lim.wal
  stats = check_commit_failure(stats, "fc.commit_negative_limits", "misuse", neg_lim, work, before_db, before_wal, before_shm)
  let neg_tmo = wal_write.commit(ops, session.wal, snap_valid, limits, transaction.SyncFull, 0, null, -1)
  session.wal = neg_tmo.wal
  stats = check_commit_failure(stats, "fc.commit_negative_timeout", "misuse", neg_tmo, work, before_db, before_wal, before_shm)
  let bad_salt = wal_write.commit(ops, session.wal, snap_valid, limits, transaction.SyncFull, 0, short_salt, 5000)
  session.wal = bad_salt.wal
  stats = check_commit_failure(stats, "fc.commit_short_salt", "range", bad_salt, work, before_db, before_wal, before_shm)
  let dirty = wal_write.commit(ops, session.wal, snap_valid, lim(0, 1000000), transaction.SyncFull, 0, null, 5000)
  session.wal = dirty.wal
  stats = check_commit_failure(stats, "fc.commit_dirty_pages", "resourcelimit", dirty, work, before_db, before_wal, before_shm)

  var s_badkey = snap_valid
  var overlay_badkey: Map[Bytes] = {}
  overlay_badkey["not-a-number"] = page512
  s_badkey.overlay = overlay_badkey
  let c_badkey = wal_write.commit(ops, session.wal, s_badkey, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badkey.wal
  stats = check_commit_failure(stats, "fc.commit_bad_overlay_key", "misuse", c_badkey, work, before_db, before_wal, before_shm)

  var s_page0 = snap_valid
  var overlay_page0: Map[Bytes] = {}
  overlay_page0["0"] = page512
  s_page0.overlay = overlay_page0
  let c_page0 = wal_write.commit(ops, session.wal, s_page0, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_page0.wal
  stats = check_commit_failure(stats, "fc.commit_page_zero", "misuse", c_page0, work, before_db, before_wal, before_shm)

  var s_beyond = snap_valid
  var overlay_beyond: Map[Bytes] = {}
  overlay_beyond[f"{snap_valid.page_count + 1}"] = page512
  s_beyond.overlay = overlay_beyond
  let c_beyond = wal_write.commit(ops, session.wal, s_beyond, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_beyond.wal
  stats = check_commit_failure(stats, "fc.commit_page_beyond", "misuse", c_beyond, work, before_db, before_wal, before_shm)

  var s_short = snap_valid
  var overlay_short: Map[Bytes] = {}
  overlay_short["2"] = bytes.from_text("short")
  s_short.overlay = overlay_short
  let c_short = wal_write.commit(ops, session.wal, s_short, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_short.wal
  stats = check_commit_failure(stats, "fc.commit_short_image", "misuse", c_short, work, before_db, before_wal, before_shm)

  let lock_page = pagecodec.lock_byte_page(page_size)?
  var s_lock = snap_valid
  s_lock.page_count = lock_page
  var overlay_lock: Map[Bytes] = {}
  overlay_lock[f"{lock_page}"] = page512
  s_lock.overlay = overlay_lock
  let c_lock = wal_write.commit(ops, session.wal, s_lock, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_lock.wal
  stats = check_commit_failure(stats, "fc.commit_lock_byte_page", "misuse", c_lock, work, before_db, before_wal, before_shm)

  var s_empty_grow = snap_valid
  s_empty_grow.page_count = base2.page_count + 1
  s_empty_grow.overlay = {}
  let c_empty_grow = wal_write.commit(ops, session.wal, s_empty_grow, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_empty_grow.wal
  stats = check_commit_failure(stats, "fc.commit_empty_grow", "misuse", c_empty_grow, work, before_db, before_wal, before_shm)

  var s_badfmt = snap_valid
  s_badfmt.format = page.PageFormat(page_size: 1000, usable_size: 1000)
  let c_badfmt = wal_write.commit(ops, session.wal, s_badfmt, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badfmt.wal
  stats = check_commit_failure(stats, "fc.commit_bad_format", "misuse", c_badfmt, work, before_db, before_wal, before_shm)

  var s_versions = snap_valid
  let p1 = image_slice(t1_bytes, 1, page_size)
  let p1_old_versions = bytes.concat([p1[..18], bytes.from_ints([1, 1])?, p1[20..]])?
  var overlay_versions: Map[Bytes] = {}
  overlay_versions["1"] = p1_old_versions
  s_versions.overlay = overlay_versions
  let c_versions = wal_write.commit(ops, session.wal, s_versions, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_versions.wal
  stats = check_commit_failure(stats, "fc.commit_page1_non_wal", "unsupported", c_versions, work, before_db, before_wal, before_shm)

  var s_badcounter = snap_valid
  s_badcounter.base = page.Generation(change_counter: base2.change_counter + 1, page_count: base2.page_count, wal_salt: base2.wal_salt, wal_frame: base2.wal_frame)
  let c_badcounter = wal_write.commit(ops, session.wal, s_badcounter, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badcounter.wal
  stats = check_commit_failure(stats, "fc.commit_wrong_change_counter", "busysnapshot", c_badcounter, work, before_db, before_wal, before_shm)

  var s_badcount = snap_valid
  s_badcount.base = page.Generation(change_counter: base2.change_counter, page_count: base2.page_count + 1, wal_salt: base2.wal_salt, wal_frame: base2.wal_frame)
  let c_badcount = wal_write.commit(ops, session.wal, s_badcount, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badcount.wal
  stats = check_commit_failure(stats, "fc.commit_wrong_page_count", "busysnapshot", c_badcount, work, before_db, before_wal, before_shm)

  var s_badsalt = snap_valid
  s_badsalt.base = page.Generation(change_counter: base2.change_counter, page_count: base2.page_count, wal_salt: salt_from(99)?, wal_frame: base2.wal_frame)
  let c_badsalt = wal_write.commit(ops, session.wal, s_badsalt, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badsalt.wal
  stats = check_commit_failure(stats, "fc.commit_wrong_salt", "busysnapshot", c_badsalt, work, before_db, before_wal, before_shm)

  var s_badframe = snap_valid
  s_badframe.base = page.Generation(change_counter: base2.change_counter, page_count: base2.page_count, wal_salt: base2.wal_salt, wal_frame: base2.wal_frame + 1)
  let c_badframe = wal_write.commit(ops, session.wal, s_badframe, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badframe.wal
  stats = check_commit_failure(stats, "fc.commit_wrong_frame", "busysnapshot", c_badframe, work, before_db, before_wal, before_shm)

  var s_badnum = snap_valid
  s_badnum.base = page.Generation(change_counter: -1, page_count: base2.page_count, wal_salt: base2.wal_salt, wal_frame: base2.wal_frame)
  let c_badnum = wal_write.commit(ops, session.wal, s_badnum, limits, transaction.SyncFull, 0, null, 5000)
  session.wal = c_badnum.wal
  stats = check_commit_failure(stats, "fc.commit_bad_generation", "misuse", c_badnum, work, before_db, before_wal, before_shm)

  let cp_neg_lim = wal_write.checkpoint(ops, session.wal, .Passive, lim(-1, 1000000), transaction.SyncFull, null, 0)
  session.wal = cp_neg_lim.wal
  stats = check_str(stats, "fc.checkpoint_negative_limits", "misuse", checkpoint_kind(cp_neg_lim.result))
  let cp_neg_tmo = wal_write.checkpoint(ops, session.wal, .Passive, limits, transaction.SyncFull, null, -1)
  session.wal = cp_neg_tmo.wal
  stats = check_str(stats, "fc.checkpoint_negative_timeout", "misuse", checkpoint_kind(cp_neg_tmo.result))
  stats = check_bytes(stats, "fc.checkpoint_invalid_db", before_db, work.read_bytes()?)
  stats = check_bytes(stats, "fc.checkpoint_invalid_wal", before_wal, read_file_or_empty(sidecar(work, "-wal")))
  stats = check_bytes(stats, "fc.checkpoint_invalid_shm", before_shm, read_file_or_empty(sidecar(work, "-shm")))
  let fc_closed = host_session_close(ops, session)
  stats = check_str(stats, "fc.close", "ok", result_kind(fc_closed))

  let bad_version_db = dir / "fc_badversion.db"
  clean_dir_case(bad_version_db)
  bad_version_db.write(base_bytes)?
  let salt = salt_from(53)?
  let good_header = wal_format.encode_header(page_size, 0, salt, false)?
  let patched_prefix = bytes.concat([good_header[..4], be_u32_test(3007001)?, good_header[8..]])?
  let sum = wal_format.checksum(patched_prefix[..24], false, wal_format.Checksum(s1: 0, s2: 0))?
  let bad_header = bytes.concat([patched_prefix[..24], be_u32_test(sum.s1)?, be_u32_test(sum.s2)?])?
  let bad_wal = bytes.concat([bad_header, bytes.from_ints([0])?])?
  sidecar(bad_version_db, "-wal").write(bad_wal)?
  let bv_open = host_session_open(ops, bad_version_db, limits, 5000)
  var bv_session = match bv_open { Ok(value) => value, Err(error) => { return Err(error) } }
  let bv_snap = snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?
  let bv_commit = wal_write.commit(ops, bv_session.wal, bv_snap, limits, transaction.SyncFull, 0, null, 5000)
  bv_session.wal = bv_commit.wal
  stats = check_str(stats, "fc.unsupported_wal_version_commit", "cantopen", commit_kind(bv_commit.result))
  let bv_cp = wal_write.checkpoint(ops, bv_session.wal, .Passive, limits, transaction.SyncFull, null, 0)
  bv_session.wal = bv_cp.wal
  stats = check_str(stats, "fc.unsupported_wal_version_checkpoint", "cantopen", checkpoint_kind(bv_cp.result))
  stats = check_bytes(stats, "fc.unsupported_wal_version_bytes", bad_wal, read_file_or_empty(sidecar(bad_version_db, "-wal")))
  let bv_closed = host_session_close(ops, bv_session)
  stats = check_str(stats, "fc.badversion_close", "ok", result_kind(bv_closed))

  let hot_leave = dir / "fc_hot_leave.db"
  clean_dir_case(hot_leave)
  let sql_wal_db = dir / "fc_wal_mode.db"
  clean_dir_case(sql_wal_db)
  sql_wal_db.write(base_bytes)?
  {
    let s = sqlite.open(sql_wal_db)?
    let _ = s.query("PRAGMA journal_mode=WAL")?
    let _ = s.close()?
  }
  hot_leave.write(sql_wal_db.read_bytes()?)
  let dummy_wal = bytes.from_text("stale-wal-bytes")
  sidecar(hot_leave, "-wal").write(dummy_wal)?
  let hot_journal = bytes.from_ints([5, 6, 7, 8])?
  sidecar(hot_leave, "-journal").write(hot_journal)?
  let hh = ops.open(model.HostStore, hot_leave, model.OpenOptions()).result?
  let hst = lock.State(store: model.HostStore, handle: hh, level: transaction.Unlocked)
  let hot_left = wal_write.leave_wal(ops, hst, sidecar(hot_leave, "-wal"), sidecar(hot_leave, "-shm"), sidecar(hot_leave, "-journal"), limits, transaction.SyncFull, 0)
  stats = check_str(stats, "fc.leave_hot_journal", "busyrecovery", result_kind(hot_left.result))
  let _ = lock.unlock(ops, hot_left.state, transaction.Unlocked)
  let _ = ops.close(model.HostStore, hh).result
  stats = check_bytes(stats, "fc.leave_hot_journal.wal", dummy_wal, read_file_or_empty(sidecar(hot_leave, "-wal")))
  stats = check_bytes(stats, "fc.leave_hot_journal.journal", hot_journal, read_file_or_empty(sidecar(hot_leave, "-journal")))
  Ok(stats)
}


type SimFileCall = {store: model.Store, data: Bytes?}
type SimRun = {store: model.Store, c1_ok: Bool, c2_ok: Bool, c1_kind: Str, c2_kind: Str, c1_code: Int, c2_code: Int, start_step: Int, commit_end_step: Int, end_step: Int}
type SimCheckRun = {store: model.Store, ok: Bool, kind: Str, code: Int, start_step: Int, commit_end_step: Int, checkpoint_end_step: Int, end_step: Int}
type SimTransRun = {store: model.Store, ok: Bool, kind: Str, code: Int, start_step: Int, end_step: Int}

proc store_with_files(files: List[FileSpec], plan: model.Plan) -> Result[model.Store, model.IoError] {
  let io = model.operations()
  var store = model.new_store(plan)
  for spec in files {
    let opened = io.open(store, spec.path, model.OpenOptions(create: true))
    store = opened.store
    let handle = opened.result?
    var offset = 0
    while offset < spec.data.len() {
      let written = io.write(store, handle, offset, spec.data[offset..])
      store = written.store
      let count = written.result?
      if count <= 0 {
        return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "setup write made no progress"))
      }
      offset += count
    }
    let synced = io.sync(store, handle)
    store = synced.store
    let _ = synced.result?
    let closed = io.close(store, handle)
    store = closed.store
    let _ = closed.result?
  }
  let directory = io.sync_dir(store, p".")
  store = directory.store
  let _ = directory.result?
  Ok(store)
}

proc sim_read_file(ops: model.Ops, store_in: model.Store, path: Path) -> Result[SimFileCall, model.IoError] {
  let opened = ops.open(store_in, path, model.OpenOptions(writable: false))
  match opened.result {
    Err(error) => match error {
      model.IoError.NotFound {..} => Ok(SimFileCall(store: opened.store, data: null)),
      else => Err(error),
    }
    Ok(handle) => {
      let sized = ops.size(opened.store, handle)
      var store = sized.store
      let size = sized.result?
      var data = bytes.from_text("")
      var offset = 0
      while offset < size {
        let call = ops.read(store, handle, offset, size - offset)
        store = call.store
        let chunk = call.result?
        if chunk.len() == 0 { break }
        data = bytes.concat([data, chunk])
        offset += chunk.len()
      }
      let closed = ops.close(store, handle)
      store = closed.store
      let _ = closed.result?
      Ok(SimFileCall(store: store, data: data))
    }
  }
}

pure error_primary(error: failure.DbError) -> Int {
  failure.result_code(error).primary
}

proc effective_image(db_bytes: Bytes, wal_bytes: Bytes, page_size: Int) -> Result[ImageBytes] {
  let scan = wal_format.recover(wal_bytes)?
  if scan.last_commit_frame == 0 {
    return Ok(ImageBytes(ok: true, data: db_bytes))
  }
  let page_count = scan.database_size
  if page_count <= 0 or page_count > 1000000 {
    return Ok(ImageBytes(ok: false, data: bytes.from_text("")))
  }
  var frames: Map[Bytes] = {}
  for frame in scan.frames {
    if frame.index <= scan.last_commit_frame {
      frames[f"{frame.page_number}"] = frame.page
    }
  }
  var out = bytes.from_text("")
  var number = 1
  while number <= page_count {
    let key = f"{number}"
    if key in frames {
      out = bytes.concat([out, frames[key]])
    } else {
      let slice = image_slice(db_bytes, number, page_size)
      if slice.len() != page_size {
        return Ok(ImageBytes(ok: false, data: bytes.from_text("")))
      }
      out = bytes.concat([out, slice])
    }
    number += 1
  }
  Ok(ImageBytes(ok: true, data: out))
}

proc run_sim_commit(ops: model.Ops, plan: model.Plan, base_bytes: Bytes, snap1: page.Snapshot, snap2: page.Snapshot, salt1: Bytes, salt2: Bytes, sync: transaction.SyncLevel, rounds: Int) -> Result[SimRun] {
  let store0 = store_with_files([FileSpec(path: p"sw.db", data: base_bytes)], plan)?
  var store = store0
  let start_step = model.trace(store).len() + 1
  var c1_ok = false
  var c2_ok = false
  var c1_kind = ""
  var c2_kind = ""
  var c1_code = 0
  var c2_code = 0
  let db_call = ops.open(store, p"sw.db", model.OpenOptions())
  store = db_call.store
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      let end_step = model.trace(store).len()
      return Ok(SimRun(store: store, c1_ok: false, c2_ok: false, c1_kind: db_kind(mapped), c2_kind: "", c1_code: error_primary(mapped), c2_code: 0, start_step: start_step, commit_end_step: end_step, end_step: end_step))
    }
  }
  let wal_call = ops.open(store, p"sw.db-wal", model.OpenOptions(create: true))
  store = wal_call.store
  let wal_handle = match wal_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      let end_step = model.trace(store).len()
      return Ok(SimRun(store: store, c1_ok: false, c2_ok: false, c1_kind: db_kind(mapped), c2_kind: "", c1_code: error_primary(mapped), c2_code: 0, start_step: start_step, commit_end_step: end_step, end_step: end_step))
    }
  }
  let shm_call = ops.open(store, p"sw.db-shm", model.OpenOptions(create: true))
  store = shm_call.store
  let shm_handle = match shm_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      let end_step = model.trace(store).len()
      return Ok(SimRun(store: store, c1_ok: false, c2_ok: false, c1_kind: db_kind(mapped), c2_kind: "", c1_code: error_primary(mapped), c2_code: 0, start_step: start_step, commit_end_step: end_step, end_step: end_step))
    }
  }
  let state = lock.State(store: store, handle: db_handle, level: transaction.Unlocked)
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, p"sw.db-wal", lim(100, 1000000), 0)
  var wal = opened.wal
  store = wal.state.store
  match opened.result {
    Ok(_) => {}
    Err(error) => {
      c1_kind = db_kind(error)
      c1_code = error_primary(error)
      let end_step = model.trace(store).len()
      return Ok(SimRun(store: store, c1_ok: false, c2_ok: false, c1_kind: c1_kind, c2_kind: "", c1_code: c1_code, c2_code: 0, start_step: start_step, commit_end_step: end_step, end_step: end_step))
    }
  }
  let call1 = wal_write.commit(ops, wal, snap1, lim(100, 1000000), sync, 0, salt1, 0)
  wal = call1.wal
  store = wal.state.store
  match call1.result {
    Ok(_) => { c1_ok = true }
    Err(error) => { c1_kind = db_kind(error); c1_code = error_primary(error) }
  }
  if rounds > 1 and c1_ok {
    let call2 = wal_write.commit(ops, wal, snap2, lim(100, 1000000), sync, 0, salt2, 0)
    wal = call2.wal
    store = wal.state.store
    match call2.result {
      Ok(_) => { c2_ok = true }
      Err(error) => { c2_kind = db_kind(error); c2_code = error_primary(error) }
    }
  }
  let commit_end_step = model.trace(store).len()
  let closed = wal_write.close_wal(ops, wal)
  wal = closed.wal
  store = wal.state.store
  let unlocked = lock.unlock(ops, wal.state, transaction.Unlocked)
  store = unlocked.state.store
  let closed_shm = ops.close(store, shm_handle)
  store = closed_shm.store
  let closed_wal = ops.close(store, wal_handle)
  store = closed_wal.store
  let closed_db = ops.close(store, db_handle)
  store = closed_db.store
  let end_step = model.trace(store).len()
  Ok(SimRun(store: store, c1_ok: c1_ok, c2_ok: c2_ok, c1_kind: c1_kind, c2_kind: c2_kind, c1_code: c1_code, c2_code: c2_code, start_step: start_step, commit_end_step: commit_end_step, end_step: end_step))
}

proc run_sim_checkpoint(ops: model.Ops, plan: model.Plan, base_bytes: Bytes, snap1: page.Snapshot, salt1: Bytes, mode: wal_write.CheckpointMode, salt2: Bytes, sync: transaction.SyncLevel) -> Result[SimCheckRun] {
  let store0 = store_with_files([FileSpec(path: p"ck.db", data: base_bytes)], plan)?
  var store = store0
  let start_step = model.trace(store).len() + 1
  let db_call = ops.open(store, p"ck.db", model.OpenOptions())
  store = db_call.store
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(_) => { return Ok(SimCheckRun(store: store, ok: false, kind: "open", code: 0, start_step: start_step, commit_end_step: start_step, checkpoint_end_step: start_step, end_step: model.trace(store).len())) }
  }
  let wal_call = ops.open(store, p"ck.db-wal", model.OpenOptions(create: true))
  store = wal_call.store
  let wal_handle = match wal_call.result {
    Ok(value) => value,
    Err(_) => { return Ok(SimCheckRun(store: store, ok: false, kind: "open", code: 0, start_step: start_step, commit_end_step: start_step, checkpoint_end_step: start_step, end_step: model.trace(store).len())) }
  }
  let shm_call = ops.open(store, p"ck.db-shm", model.OpenOptions(create: true))
  store = shm_call.store
  let shm_handle = match shm_call.result {
    Ok(value) => value,
    Err(_) => { return Ok(SimCheckRun(store: store, ok: false, kind: "open", code: 0, start_step: start_step, commit_end_step: start_step, checkpoint_end_step: start_step, end_step: model.trace(store).len())) }
  }
  let state = lock.State(store: store, handle: db_handle, level: transaction.Unlocked)
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, p"ck.db-wal", lim(100, 1000000), 0)
  var wal = opened.wal
  store = wal.state.store
  match opened.result {
    Err(error) => {
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(error), code: error_primary(error), start_step: start_step, commit_end_step: model.trace(store).len(), checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
    Ok(_) => {}
  }
  let commit1 = wal_write.commit(ops, wal, snap1, lim(100, 1000000), sync, 0, salt1, 0)
  wal = commit1.wal
  store = wal.state.store
  match commit1.result {
    Ok(_) => {}
    Err(error) => {
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(error), code: error_primary(error), start_step: start_step, commit_end_step: model.trace(store).len(), checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
  }
  let commit_end_step = model.trace(store).len()
  let cp = wal_write.checkpoint(ops, wal, mode, lim(100, 1000000), sync, salt2, 0)
  wal = cp.wal
  store = wal.state.store
  let checkpoint_end_step = model.trace(store).len()
  var ok = false
  var kind = ""
  var code = 0
  match cp.result {
    Ok(_) => { ok = true }
    Err(error) => { kind = db_kind(error); code = error_primary(error) }
  }
  let closed = wal_write.close_wal(ops, wal)
  wal = closed.wal
  store = wal.state.store
  let unlocked = lock.unlock(ops, wal.state, transaction.Unlocked)
  store = unlocked.state.store
  let closed_shm = ops.close(store, shm_handle)
  store = closed_shm.store
  let closed_wal = ops.close(store, wal_handle)
  store = closed_wal.store
  let closed_db = ops.close(store, db_handle)
  store = closed_db.store
  Ok(SimCheckRun(store: store, ok: ok, kind: kind, code: code, start_step: start_step, commit_end_step: commit_end_step, checkpoint_end_step: checkpoint_end_step, end_step: model.trace(store).len()))
}

proc sqlite_probe_crash(dir: Path, name: Str, db_bytes: Bytes, wal_bytes: Bytes?, journal_bytes: Bytes?) -> Result[SqlCheck] {
  let path = dir / f"{name}.db"
  clean_dir_case(path)
  path.write(db_bytes)?
  if wal_bytes != null {
    let wal = wal_bytes
    if wal.len() > 0 {
      sidecar(path, "-wal").write(wal)?
    }
  }
  if journal_bytes != null {
    let journal = journal_bytes
    if journal.len() > 0 {
      sidecar(path, "-journal").write(journal)?
    }
  }
  let db = sqlite.open(path)?
  let integrity = db.query("PRAGMA integrity_check")?
  let summary = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
  let rows = db.query("SELECT id, v FROM t ORDER BY id")?
  var count = -1
  var total = -1
  if summary.rows.len() > 0 and summary.rows[0].len() >= 2 {
    let c: Any = summary.rows[0][0]
    let s: Any = summary.rows[0][1]
    if c is Int { count = c }
    if s is Int { total = s }
  }
  let check = SqlCheck(integrity: rows_text(integrity.rows), summary: Summary(count: count, total: total), rows: rows_text(rows.rows))
  let _ = db.close()?
  clean_db(path)
  Ok(check)
}

proc trace_steps(store: model.Store, from_step: Int, to_step: Int) -> List[Int] {
  var steps: List[Int] = []
  for entry in model.trace(store) {
    if entry.step >= from_step and entry.step <= to_step {
      steps += [entry.step]
    }
  }
  steps
}

proc check_commit_crash_sweep(dir: Path, base_bytes: Bytes, t1_bytes: Bytes, t2_bytes: Bytes, snap1: page.Snapshot, snap2: page.Snapshot, salt1: Bytes, salt2: Bytes) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let page_size = 512
  let expected1 = sqlite_probe_image_only(dir, "sweep_expected1", t1_bytes)?
  let expected2 = sqlite_probe_image_only(dir, "sweep_expected2", t2_bytes)?
  for sync in [transaction.SyncNormal, transaction.SyncFull, transaction.SyncExtra] {
    let sync_name = match sync {
      transaction.SyncOff => "off",
      transaction.SyncNormal => "normal",
      transaction.SyncFull => "full",
      transaction.SyncExtra => "extra",
    }
    let baseline_plan = model.Plan(seed: 7, chaos: false)
    let baseline = run_sim_commit(ops, baseline_plan, base_bytes, snap1, snap2, salt1, salt2, sync, 2)?
    assert baseline.c1_ok and baseline.c2_ok, f"baseline two-commit run failed: {baseline.c1_kind}/{baseline.c2_kind}"
    let steps = trace_steps(baseline.store, baseline.start_step, baseline.end_step)
    assert steps.len() > 0, "baseline performed operations"
    stats = check_bool(stats, f"sweep.{sync_name}.has_steps", true, steps.len() > 0)
    var sqlite_checked = 0
    for step in steps {
      for fault_name in ["before", "after"] {
        let fault = if fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
        for chaos_seed in [7, 19] {
          let chaos = chaos_seed != 7
          let plan = model.Plan(seed: chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
          let sim_result = run_sim_commit(ops, plan, base_bytes, snap1, snap2, salt1, salt2, sync, 2)?
          let recovered = model.crash(sim_result.store)?
          let db_call = sim_read_file(ops, recovered, p"sw.db")?
          let wal_call = sim_read_file(ops, db_call.store, p"sw.db-wal")?
          let db_bytes = db_call.data ?? bytes.from_text("")
          let wal_bytes = wal_call.data ?? bytes.from_text("")
          let image = effective_image(db_bytes, wal_bytes, page_size)?
          assert image.ok, f"crash sweep {sync_name} step {step} {fault_name} chaos {chaos}: effective image is missing pages"
          let is_base = image.data.hex() == base_bytes.hex()
          let is_t1 = image.data.hex() == t1_bytes.hex()
          let is_t2 = image.data.hex() == t2_bytes.hex()
          assert is_base or is_t1 or is_t2, f"crash sweep {sync_name} step {step} {fault_name} chaos {chaos}: logical state is not one of the committed states"
          if sync == transaction.SyncFull or sync == transaction.SyncExtra {
            if sim_result.c2_ok {
              assert is_t2, f"crash sweep {sync_name} step {step} {fault_name} chaos {chaos}: acknowledged second commit did not survive"
            } else if sim_result.c1_ok {
              assert is_t1 or is_t2, f"crash sweep {sync_name} step {step} {fault_name} chaos {chaos}: acknowledged first commit did not survive"
            } else {
              assert is_base or is_t1 or is_t2, f"crash sweep {sync_name} step {step} {fault_name} chaos {chaos}: unexpected state"
            }
          }
          stats = note(stats, true, f"sweep.{sync_name}.{step}.{fault_name}.{chaos_seed}", "")
          if !chaos and fault_name == "after" and sqlite_checked < 4 and (step == steps[0] or step == steps[steps.len() - 1] or step == steps[steps.len() / 2]) {
            let check = sqlite_probe_crash(dir, "sweep_check", db_bytes, wal_bytes, null)?
            assert check.integrity == "ok", f"crash sweep sqlite integrity failed at step {step}"
            let wanted = if is_t2 { expected2 } else if is_t1 { expected1 } else { sqlite_probe_image_only(dir, "sweep_expected0", base_bytes)? }
            assert check.rows == wanted.rows, f"crash sweep sqlite rows disagree at step {step}"
            sqlite_checked += 1
            stats = note(stats, true, f"sweep.{sync_name}.{step}.sqlite", "")
          }
        }
      }
    }
  }
  Ok(stats)
}



proc check_commit_faults(dir: Path, base_bytes: Bytes, t1_bytes: Bytes, snap1: page.Snapshot, salt1: Bytes) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let page_size = 512
  let baseline = run_sim_commit(ops, model.Plan(seed: 9, chaos: false), base_bytes, snap1, snap1, salt1, salt1, transaction.SyncFull, 1)?
  assert baseline.c1_ok, f"commit fault baseline failed: {baseline.c1_kind}"
  let steps = trace_steps(baseline.store, baseline.start_step, baseline.commit_end_step)
  assert steps.len() > 0, "baseline commit performed operations"
  for step in steps {
    for fault_name in ["eio", "full"] {
      let fault = if fault_name == "eio" { model.FaultEio } else { model.FaultFull }
      let expected_kind = if fault_name == "eio" { "io" } else { "full" }
      let expected_code = if fault_name == "eio" { 10 } else { 13 }
      let plan = model.Plan(seed: 91, chaos: false, injections: [model.Injection(step: step, fault: fault)])
      let sim_result = run_sim_commit(ops, plan, base_bytes, snap1, snap1, salt1, salt1, transaction.SyncFull, 1)?
      assert !sim_result.c1_ok, f"commit fault {fault_name} at step {step} must fail"
      assert sim_result.c1_kind == expected_kind, f"commit fault {fault_name} at step {step} kind {sim_result.c1_kind}, expected {expected_kind}"
      assert sim_result.c1_code == expected_code, f"commit fault {fault_name} at step {step} code {sim_result.c1_code}, expected {expected_code}"
      stats = note(stats, true, f"commit_fault.{fault_name}.{step}.error", "")
      let db_call = sim_read_file(ops, sim_result.store, p"sw.db")?
      let wal_call = sim_read_file(ops, db_call.store, p"sw.db-wal")?
      let db_bytes = db_call.data ?? bytes.from_text("")
      let wal_bytes = wal_call.data ?? bytes.from_text("")
      let image = effective_image(db_bytes, wal_bytes, page_size)?
      assert image.ok, f"commit fault {fault_name} at step {step}: effective image missing pages"
      let is_base = image.data.hex() == base_bytes.hex()
      let is_t1 = image.data.hex() == t1_bytes.hex()
      assert is_base or is_t1, f"commit fault {fault_name} at step {step}: database is neither old nor new state"
      stats = note(stats, true, f"commit_fault.{fault_name}.{step}.state", "")
    }
  }
  Ok(stats)
}

proc check_checkpoint_crash_sweep(dir: Path, base_bytes: Bytes, t1_bytes: Bytes, snap1: page.Snapshot, salt1: Bytes, salt2: Bytes) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let page_size = 512
  let expected1 = sqlite_probe_image_only(dir, "ck_sweep_expected", t1_bytes)?
  let modes: List[wal_write.CheckpointMode] = [wal_write.Passive, wal_write.Full, wal_write.Restart, wal_write.Truncate]
  let mode_names = ["passive", "full", "restart", "truncate"]
  var mode_index = 0
  while mode_index < modes.len() {
    let mode = modes[mode_index]
    let mode_name = mode_names[mode_index]
    mode_index += 1
    let baseline = run_sim_checkpoint(ops, model.Plan(seed: 13, chaos: false), base_bytes, snap1, salt1, mode, salt2, transaction.SyncFull)?
    assert baseline.ok, f"checkpoint baseline {mode_name} failed: {baseline.kind}"
    let steps = trace_steps(baseline.store, baseline.commit_end_step + 1, baseline.end_step)
    assert steps.len() > 0, f"checkpoint {mode_name} performed operations"
    let baseline_db = sim_read_file(ops, baseline.store, p"ck.db")?
    let baseline_wal = sim_read_file(ops, baseline_db.store, p"ck.db-wal")?
    let baseline_check = sqlite_probe_crash(dir, f"ck_baseline_{mode_name}", baseline_db.data ?? bytes.from_text(""), baseline_wal.data ?? bytes.from_text(""), null)?
    assert baseline_check.integrity == "ok", f"checkpoint baseline {mode_name} sqlite integrity"
    assert baseline_check.rows == expected1.rows, f"checkpoint baseline {mode_name} sqlite rows"
    stats = note(stats, true, f"ck_sweep.{mode_name}.baseline_sqlite", "")
    for step in steps {
      for fault_name in ["before", "after"] {
        let fault = if fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
        for chaos_seed in [13, 29] {
          let chaos = chaos_seed != 13
          let plan = model.Plan(seed: chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
          let sim_result = run_sim_checkpoint(ops, plan, base_bytes, snap1, salt1, mode, salt2, transaction.SyncFull)?
          let recovered = model.crash(sim_result.store)?
          let db_call = sim_read_file(ops, recovered, p"ck.db")?
          let wal_call = sim_read_file(ops, db_call.store, p"ck.db-wal")?
          let db_bytes = db_call.data ?? bytes.from_text("")
          let wal_bytes = wal_call.data ?? bytes.from_text("")
          let image = effective_image(db_bytes, wal_bytes, page_size)?
          assert image.ok, f"checkpoint crash {mode_name} step {step} {fault_name} chaos {chaos_seed}: effective image missing pages"
          assert image.data.hex() == t1_bytes.hex(), f"checkpoint crash {mode_name} step {step} {fault_name} chaos {chaos_seed}: committed state changed"
          stats = note(stats, true, f"ck_sweep.{mode_name}.{step}.{fault_name}.{chaos_seed}", "")
        }
      }
    }
  }
  Ok(stats)
}

proc check_checkpoint_faults(dir: Path, base_bytes: Bytes, t1_bytes: Bytes, snap1: page.Snapshot, salt1: Bytes, salt2: Bytes) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let page_size = 512
  let modes: List[wal_write.CheckpointMode] = [wal_write.Full, wal_write.Truncate]
  let mode_names = ["full", "truncate"]
  var mode_index = 0
  while mode_index < modes.len() {
    let mode = modes[mode_index]
    let mode_name = mode_names[mode_index]
    mode_index += 1
    let baseline = run_sim_checkpoint(ops, model.Plan(seed: 17, chaos: false), base_bytes, snap1, salt1, mode, salt2, transaction.SyncFull)?
    assert baseline.ok, f"checkpoint fault baseline {mode_name} failed: {baseline.kind}"
    let steps = trace_steps(baseline.store, baseline.commit_end_step + 1, baseline.checkpoint_end_step)
    assert steps.len() > 0, f"checkpoint {mode_name} performed operations"
    for step in steps {
      for fault_name in ["eio", "full"] {
        let fault = if fault_name == "eio" { model.FaultEio } else { model.FaultFull }
        let expected_kind = if fault_name == "eio" { "io" } else { "full" }
        let expected_code = if fault_name == "eio" { 10 } else { 13 }
        let plan = model.Plan(seed: 97, chaos: false, injections: [model.Injection(step: step, fault: fault)])
        let sim_result = run_sim_checkpoint(ops, plan, base_bytes, snap1, salt1, mode, salt2, transaction.SyncFull)?
        assert !sim_result.ok, f"checkpoint fault {mode_name} {fault_name} at step {step} must fail"
        assert sim_result.kind == expected_kind, f"checkpoint fault {mode_name} {fault_name} at step {step} kind {sim_result.kind}, expected {expected_kind}"
        assert sim_result.code == expected_code, f"checkpoint fault {mode_name} {fault_name} at step {step} code {sim_result.code}, expected {expected_code}"
        stats = note(stats, true, f"ck_fault.{mode_name}.{fault_name}.{step}.error", "")
        let db_call = sim_read_file(ops, sim_result.store, p"ck.db")?
        let wal_call = sim_read_file(ops, db_call.store, p"ck.db-wal")?
        let image = effective_image(db_call.data ?? bytes.from_text(""), wal_call.data ?? bytes.from_text(""), page_size)?
        assert image.ok, f"checkpoint fault {mode_name} {fault_name} at step {step}: effective image missing pages"
        assert image.data.hex() == t1_bytes.hex(), f"checkpoint fault {mode_name} {fault_name} at step {step}: committed state changed"
        stats = note(stats, true, f"ck_fault.{mode_name}.{fault_name}.{step}.state", "")
      }
    }
  }
  Ok(stats)
}

proc run_sim_enter(ops: model.Ops, plan: model.Plan, seed_bytes: Bytes, sync: transaction.SyncLevel) -> Result[SimTransRun] {
  let store0 = store_with_files([FileSpec(path: p"ent.db", data: seed_bytes)], plan)?
  var store = store0
  let start_step = model.trace(store).len() + 1
  let db_call = ops.open(store, p"ent.db", model.OpenOptions())
  store = db_call.store
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      return Ok(SimTransRun(store: store, ok: false, kind: db_kind(mapped), code: error_primary(mapped), start_step: start_step, end_step: model.trace(store).len()))
    }
  }
  let state = lock.State(store: store, handle: db_handle, level: transaction.Unlocked)
  let entered = wal_write.enter_wal(ops, state, p"ent.db-journal", lim(100, 1000000), sync)
  store = entered.state.store
  var ok = false
  var kind = ""
  var code = 0
  match entered.result {
    Ok(_) => { ok = true }
    Err(error) => { kind = db_kind(error); code = error_primary(error) }
  }
  let unlocked = lock.unlock(ops, entered.state, transaction.Unlocked)
  store = unlocked.state.store
  let closed = ops.close(store, db_handle)
  store = closed.store
  Ok(SimTransRun(store: store, ok: ok, kind: kind, code: code, start_step: start_step, end_step: model.trace(store).len()))
}

proc run_sim_leave(ops: model.Ops, plan: model.Plan, live_db: Bytes, live_wal: Bytes, live_shm: Bytes, sync: transaction.SyncLevel) -> Result[SimTransRun] {
  let files = [
    FileSpec(path: p"lv.db", data: live_db),
    FileSpec(path: p"lv.db-wal", data: live_wal),
    FileSpec(path: p"lv.db-shm", data: live_shm),
  ]
  let store0 = store_with_files(files, plan)?
  var store = store0
  let start_step = model.trace(store).len() + 1
  let db_call = ops.open(store, p"lv.db", model.OpenOptions())
  store = db_call.store
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      return Ok(SimTransRun(store: store, ok: false, kind: db_kind(mapped), code: error_primary(mapped), start_step: start_step, end_step: model.trace(store).len()))
    }
  }
  let state = lock.State(store: store, handle: db_handle, level: transaction.Unlocked)
  let left = wal_write.leave_wal(ops, state, p"lv.db-wal", p"lv.db-shm", p"lv.db-journal", lim(100, 1000000), sync, 0)
  store = left.state.store
  var ok = false
  var kind = ""
  var code = 0
  match left.result {
    Ok(_) => { ok = true }
    Err(error) => { kind = db_kind(error); code = error_primary(error) }
  }
  let unlocked = lock.unlock(ops, left.state, transaction.Unlocked)
  store = unlocked.state.store
  let closed = ops.close(store, db_handle)
  store = closed.store
  Ok(SimTransRun(store: store, ok: ok, kind: kind, code: code, start_step: start_step, end_step: model.trace(store).len()))
}

proc sim_file_bytes(ops: model.Ops, store_in: model.Store, path: Path) -> Result[SimFileCall] {
  let call = sim_read_file(ops, store_in, path)?
  Ok(call)
}


proc check_enter_crash_sweep(dir: Path, seed_bytes: Bytes, expected: SqlCheck) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let baseline = run_sim_enter(ops, model.Plan(seed: 23, chaos: false), seed_bytes, transaction.SyncFull)?
  assert baseline.ok, f"enter_wal baseline failed: {baseline.kind}"
  let steps = trace_steps(baseline.store, baseline.start_step, baseline.end_step)
  assert steps.len() > 0, "enter_wal performed operations"
  let baseline_recovered = model.crash(baseline.store)?
  let base_db = sim_read_file(ops, baseline_recovered, p"ent.db")?
  let base_journal = sim_read_file(ops, base_db.store, p"ent.db-journal")?
  assert base_journal.data == null, "enter_wal leaves no journal"
  let base_head = dbheader.decode((base_db.data ?? bytes.from_text(""))[..100])?
  assert base_head.read_version == 2 and base_head.write_version == 2, "enter_wal durable header is WAL version 2"
  let base_check = sqlite_probe_crash(dir, "ent_baseline", base_db.data ?? bytes.from_text(""), null, null)?
  assert base_check.integrity == "ok" and base_check.rows == expected.rows, "enter_wal baseline sqlite check"
  stats = note(stats, true, "enter.baseline", "")
  for step in steps {
    for fault_name in ["before", "after"] {
      let fault = if fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
      for chaos_seed in [23, 41] {
        let chaos = chaos_seed != 23
        let plan = model.Plan(seed: chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
        let sim_result = run_sim_enter(ops, plan, seed_bytes, transaction.SyncFull)?
        let recovered = model.crash(sim_result.store)?
        let db_call = sim_read_file(ops, recovered, p"ent.db")?
        let journal_call = sim_read_file(ops, db_call.store, p"ent.db-journal")?
        let db_bytes = db_call.data ?? bytes.from_text("")
        let journal_bytes = journal_call.data ?? bytes.from_text("")
        assert db_bytes.len() >= 100, f"enter crash step {step} {fault_name}: database disappeared"
        let check = sqlite_probe_crash(dir, "ent_crash", db_bytes, null, journal_bytes)?
        assert check.integrity == "ok", f"enter crash step {step} {fault_name} chaos {chaos_seed}: sqlite integrity {check.integrity}"
        assert check.rows == expected.rows, f"enter crash step {step} {fault_name} chaos {chaos_seed}: rows changed"
        if sim_result.ok {
          assert journal_bytes.len() == 0, f"enter crash step {step} {fault_name}: acknowledged transition leaves no journal"
          let head = dbheader.decode(db_bytes[..100])?
          assert head.read_version == 2 and head.write_version == 2, f"enter crash step {step} {fault_name}: acknowledged transition header is version 2"
        }
        stats = note(stats, true, f"enter.{step}.{fault_name}.{chaos_seed}", "")
      }
    }
  }
  Ok(stats)
}

proc check_leave_crash_sweep(dir: Path, live_db: Bytes, live_wal: Bytes, live_shm: Bytes, expected: SqlCheck) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let baseline = run_sim_leave(ops, model.Plan(seed: 31, chaos: false), live_db, live_wal, live_shm, transaction.SyncFull)?
  assert baseline.ok, f"leave_wal baseline failed: {baseline.kind}"
  let steps = trace_steps(baseline.store, baseline.start_step, baseline.end_step)
  assert steps.len() > 0, "leave_wal performed operations"
  let baseline_recovered = model.crash(baseline.store)?
  let base_db = sim_read_file(ops, baseline_recovered, p"lv.db")?
  let base_wal = sim_read_file(ops, base_db.store, p"lv.db-wal")?
  let base_journal = sim_read_file(ops, base_wal.store, p"lv.db-journal")?
  assert base_wal.data == null, "leave_wal removes the WAL"
  assert base_journal.data == null, "leave_wal removes the journal"
  let base_head = dbheader.decode((base_db.data ?? bytes.from_text(""))[..100])?
  assert base_head.read_version == 1 and base_head.write_version == 1, "leave_wal durable header is version 1"
  let base_check = sqlite_probe_crash(dir, "lv_baseline", base_db.data ?? bytes.from_text(""), null, null)?
  assert base_check.integrity == "ok" and base_check.rows == expected.rows, "leave_wal baseline sqlite check"
  stats = note(stats, true, "leave.baseline", "")
  for step in steps {
    for fault_name in ["before", "after"] {
      let fault = if fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
      for chaos_seed in [31, 47] {
        let chaos = chaos_seed != 31
        let plan = model.Plan(seed: chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
        let sim_result = run_sim_leave(ops, plan, live_db, live_wal, live_shm, transaction.SyncFull)?
        let recovered = model.crash(sim_result.store)?
        let db_call = sim_read_file(ops, recovered, p"lv.db")?
        let wal_call = sim_read_file(ops, db_call.store, p"lv.db-wal")?
        let journal_call = sim_read_file(ops, wal_call.store, p"lv.db-journal")?
        let db_bytes = db_call.data ?? bytes.from_text("")
        let wal_bytes = wal_call.data ?? bytes.from_text("")
        let journal_bytes = journal_call.data ?? bytes.from_text("")
        assert db_bytes.len() >= 100, f"leave crash step {step} {fault_name}: database disappeared"
        let check = sqlite_probe_crash(dir, "lv_crash", db_bytes, wal_bytes, journal_bytes)?
        assert check.integrity == "ok", f"leave crash step {step} {fault_name} chaos {chaos_seed}: sqlite integrity {check.integrity}"
        assert check.rows == expected.rows, f"leave crash step {step} {fault_name} chaos {chaos_seed}: rows changed"
        if sim_result.ok {
          assert wal_bytes.len() == 0, f"leave crash step {step} {fault_name}: acknowledged leave removes WAL"
          assert journal_bytes.len() == 0, f"leave crash step {step} {fault_name}: acknowledged leave removes journal"
          let head = dbheader.decode(db_bytes[..100])?
          assert head.read_version == 1 and head.write_version == 1, f"leave crash step {step} {fault_name}: acknowledged leave header is version 1"
        }
        stats = note(stats, true, f"leave.{step}.{fault_name}.{chaos_seed}", "")
      }
    }
  }
  Ok(stats)
}


proc run_sim_recovery_checkpoint(ops: model.Ops, plan: model.Plan, db_bytes: Bytes, wal_bytes: Bytes, salt: Bytes, mode: wal_write.CheckpointMode, sync: transaction.SyncLevel) -> Result[SimCheckRun] {
  let files = [
    FileSpec(path: p"rc.db", data: db_bytes),
    FileSpec(path: p"rc.db-wal", data: wal_bytes),
  ]
  let store0 = store_with_files(files, plan)?
  var store = store0
  let start_step = model.trace(store).len() + 1
  let db_call = ops.open(store, p"rc.db", model.OpenOptions())
  store = db_call.store
  let db_handle = match db_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(mapped), code: error_primary(mapped), start_step: start_step, commit_end_step: start_step - 1, checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
  }
  let wal_call = ops.open(store, p"rc.db-wal", model.OpenOptions())
  store = wal_call.store
  let wal_handle = match wal_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(mapped), code: error_primary(mapped), start_step: start_step, commit_end_step: start_step - 1, checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
  }
  let shm_call = ops.open(store, p"rc.db-shm", model.OpenOptions(create: true))
  store = shm_call.store
  let shm_handle = match shm_call.result {
    Ok(value) => value,
    Err(error) => {
      let mapped = map_model_error(error)
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(mapped), code: error_primary(mapped), start_step: start_step, commit_end_step: start_step - 1, checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
  }
  let state = lock.State(store: store, handle: db_handle, level: transaction.Unlocked)
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, p"rc.db-wal", lim(100, 1000000), 0)
  var wal = opened.wal
  store = wal.state.store
  match opened.result {
    Err(error) => {
      return Ok(SimCheckRun(store: store, ok: false, kind: db_kind(error), code: error_primary(error), start_step: start_step, commit_end_step: start_step - 1, checkpoint_end_step: model.trace(store).len(), end_step: model.trace(store).len()))
    }
    Ok(_) => {}
  }
  let cp = wal_write.checkpoint(ops, wal, mode, lim(100, 1000000), sync, salt, 0)
  wal = cp.wal
  store = wal.state.store
  let checkpoint_end_step = model.trace(store).len()
  var ok = false
  var kind = ""
  var code = 0
  match cp.result {
    Ok(_) => { ok = true }
    Err(error) => { kind = db_kind(error); code = error_primary(error) }
  }
  let closed = wal_write.close_wal(ops, wal)
  wal = closed.wal
  store = wal.state.store
  let unlocked = lock.unlock(ops, wal.state, transaction.Unlocked)
  store = unlocked.state.store
  let closed_shm = ops.close(store, shm_handle)
  store = closed_shm.store
  let closed_wal = ops.close(store, wal_handle)
  store = closed_wal.store
  let closed_db = ops.close(store, db_handle)
  store = closed_db.store
  Ok(SimCheckRun(store: store, ok: ok, kind: kind, code: code, start_step: start_step, commit_end_step: start_step - 1, checkpoint_end_step: checkpoint_end_step, end_step: model.trace(store).len()))
}

proc check_recovery_crash_sweep(dir: Path, db_bytes: Bytes, wal_bytes: Bytes, t1_bytes: Bytes) -> Result[Stats] {
  var stats = zero_stats()
  let ops = model.operations()
  let page_size = 512
  let salt = salt_from(71)?
  let baseline = run_sim_recovery_checkpoint(ops, model.Plan(seed: 37, chaos: false), db_bytes, wal_bytes, salt, wal_write.Full, transaction.SyncFull)?
  assert baseline.ok, f"recovery checkpoint baseline failed: {baseline.kind}"
  let steps = trace_steps(baseline.store, baseline.start_step, baseline.end_step)
  assert steps.len() > 0, "recovery checkpoint performed operations"
  let base_db = sim_read_file(ops, baseline.store, p"rc.db")?
  let base_wal = sim_read_file(ops, base_db.store, p"rc.db-wal")?
  let base_check = sqlite_probe_crash(dir, "rc_baseline", base_db.data ?? bytes.from_text(""), base_wal.data ?? bytes.from_text(""), null)?
  assert base_check.integrity == "ok", "recovery checkpoint baseline sqlite integrity"
  stats = note(stats, true, "recovery.baseline", "")
  for step in steps {
    for fault_name in ["before", "after"] {
      let fault = if fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
      for chaos_seed in [37, 53] {
        let chaos = chaos_seed != 37
        let plan = model.Plan(seed: chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
        let sim_result = run_sim_recovery_checkpoint(ops, plan, db_bytes, wal_bytes, salt, wal_write.Full, transaction.SyncFull)?
        let recovered = model.crash(sim_result.store)?
        let db_call = sim_read_file(ops, recovered, p"rc.db")?
        let wal_call = sim_read_file(ops, db_call.store, p"rc.db-wal")?
        let image = effective_image(db_call.data ?? bytes.from_text(""), wal_call.data ?? bytes.from_text(""), page_size)?
        assert image.ok, f"recovery crash step {step} {fault_name} chaos {chaos_seed}: effective image missing pages"
        assert image.data.hex() == t1_bytes.hex(), f"recovery crash step {step} {fault_name} chaos {chaos_seed}: recovered state changed"
        stats = note(stats, true, f"recovery_crash.{step}.{fault_name}.{chaos_seed}", "")
      }
    }
  }
  let fault_steps = trace_steps(baseline.store, baseline.start_step, baseline.checkpoint_end_step)
  for step in fault_steps {
    for fault_name in ["eio", "full"] {
      let fault = if fault_name == "eio" { model.FaultEio } else { model.FaultFull }
      let expected_kind = if fault_name == "eio" { "io" } else { "full" }
      let expected_code = if fault_name == "eio" { 10 } else { 13 }
      let plan = model.Plan(seed: 103, chaos: false, injections: [model.Injection(step: step, fault: fault)])
      let sim_result = run_sim_recovery_checkpoint(ops, plan, db_bytes, wal_bytes, salt, wal_write.Full, transaction.SyncFull)?
      assert !sim_result.ok, f"recovery fault {fault_name} at step {step} must fail"
      assert sim_result.kind == expected_kind, f"recovery fault {fault_name} at step {step} kind {sim_result.kind}, expected {expected_kind}"
      assert sim_result.code == expected_code, f"recovery fault {fault_name} at step {step} code {sim_result.code}, expected {expected_code}"
      stats = note(stats, true, f"recovery_fault.{fault_name}.{step}.error", "")
      let db_call = sim_read_file(ops, sim_result.store, p"rc.db")?
      let wal_call = sim_read_file(ops, db_call.store, p"rc.db-wal")?
      let image = effective_image(db_call.data ?? bytes.from_text(""), wal_call.data ?? bytes.from_text(""), page_size)?
      assert image.ok, f"recovery fault {fault_name} at step {step}: effective image missing pages"
      assert image.data.hex() == t1_bytes.hex(), f"recovery fault {fault_name} at step {step}: recovered state changed"
      stats = note(stats, true, f"recovery_fault.{fault_name}.{step}.state", "")
    }
  }
  Ok(stats)
}

proc check_fault_model(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let page_size = 512
  let base_img = dir / "sweep_base.bin"
  clean_dir_case(base_img)
  sqlite_make_base(base_img, page_size)?
  let base_bytes = base_img.read_bytes()?
  let t1_bytes = sqlite_variant(base_bytes, dir / "sweep_t1.db", ["INSERT INTO t(id, v) VALUES (700, 'seven-hundred')"])?
  let t2_bytes = sqlite_variant(t1_bytes, dir / "sweep_t2.db", ["UPDATE t SET v = 'sweep-changed' WHERE id = 2"])?
  let salt1 = salt_from(61)?
  let salt2 = salt_from(62)?
  let snap1 = snapshot_for(base_bytes, t1_bytes, page_size, generation_for_image(base_bytes, page_size, null, 0)?)?
  let gen2 = generation_for_image(t1_bytes, page_size, salt1, snap1.overlay.len())?
  let snap2 = snapshot_for(t1_bytes, t2_bytes, page_size, gen2)?
  let commit_sweep = check_commit_crash_sweep(dir, base_bytes, t1_bytes, t2_bytes, snap1, snap2, salt1, salt2)?
  stats = merge_stats(stats, commit_sweep)
  let commit_faults = check_commit_faults(dir, base_bytes, t1_bytes, snap1, salt1)?
  stats = merge_stats(stats, commit_faults)
  let checkpoint_crashes = check_checkpoint_crash_sweep(dir, base_bytes, t1_bytes, snap1, salt1, salt2)?
  stats = merge_stats(stats, checkpoint_crashes)
  let checkpoint_faults = check_checkpoint_faults(dir, base_bytes, t1_bytes, snap1, salt1, salt2)?
  stats = merge_stats(stats, checkpoint_faults)
  let seed_path = dir / "trans_seed.db"
  clean_dir_case(seed_path)
  {
    let db = sqlite.open(seed_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
    let _ = db.execute("INSERT INTO t VALUES (1, 'one'), (2, 'two')")?
    let _ = db.close()?
  }
  let seed_bytes = seed_path.read_bytes()?
  let seed_summary = sqlite_probe_image_only(dir, "trans_seed_expected", seed_bytes)?
  let enter_ok = check_enter_crash_sweep(dir, seed_bytes, seed_summary)?
  stats = merge_stats(stats, enter_ok)
  let live_db = dir / "lv_base.bin"
  clean_dir_case(live_db)
  sqlite_make_base(live_db, page_size)?
  let live_base_bytes = live_db.read_bytes()?
  let live_t1_bytes = sqlite_variant(live_base_bytes, dir / "lv_t1.db", ["INSERT INTO t(id, v) VALUES (800, 'eight-hundred')"])?
  let live_work = dir / "lv_work.db"
  clean_dir_case(live_work)
  live_work.write(live_base_bytes)?
  let ops = host_operations()
  let opened = host_session_open(ops, live_work, lim(100, 1000000), 5000)?
  var session = opened
  let c1 = wal_write.commit(ops, session.wal, snapshot_for(live_base_bytes, live_t1_bytes, page_size, generation_for_image(live_base_bytes, page_size, null, 0)?)?, lim(100, 1000000), transaction.SyncFull, 0, salt_from(63)?, 5000)
  session.wal = c1.wal
  assert commit_kind(c1.result) == "ok", "leave fixture commit failed"
  let closed = host_session_close(ops, session)
  assert result_kind(closed) == "ok", "leave fixture close failed"
  let lv_db = live_work.read_bytes()?
  let lv_wal = read_file_or_empty(sidecar(live_work, "-wal"))
  let lv_shm = read_file_or_empty(sidecar(live_work, "-shm"))
  let lv_expected = sqlite_probe_image_only(dir, "lv_expected", live_t1_bytes)?
  let leave_stats = check_leave_crash_sweep(dir, lv_db, lv_wal, lv_shm, lv_expected)?
  stats = merge_stats(stats, leave_stats)
  let recovery_stats = check_recovery_crash_sweep(dir, lv_db, lv_wal, live_t1_bytes)?
  stats = merge_stats(stats, recovery_stats)
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_str(zero_stats(), "negative_control", "ok", "busy")
  assert stats.comparisons == 1 and stats.disagreements == 1, "deliberate mismatch is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  if env.bool("WW_CHILD", false)? {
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
  let commits = check_commit_and_stale(dir)?
  let checkpoints = check_checkpoint_modes(dir)?
  let modes = check_mode_transitions(dir, exe, script)?
  let checkpoint_sqlite = check_checkpoint_matches_sqlite(dir)?
  let concurrency = check_marks_and_concurrency(dir, exe, script)?
  let fail_closed = check_fail_closed(dir)?
  let fault_model = check_fault_model(dir)?
  let negative = negative_control()
  let total = merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(zero_stats(), commits), checkpoints), modes), checkpoint_sqlite), concurrency), fail_closed), fault_model)
  assert total.comparisons > 0, "reference made no comparisons"
  assert total.disagreements == 0, f"reference found {total.disagreements} disagreements"
  print f"comparisons={total.comparisons} disagreements={total.disagreements} commits={commits.comparisons} checkpoints={checkpoints.comparisons} modes={modes.comparisons} checkpoint_sqlite={checkpoint_sqlite.comparisons} concurrency={concurrency.comparisons} fail_closed={fail_closed.comparisons} fault_model={fault_model.comparisons} negative_controls={negative.comparisons}"
  print "wal_write reference ok"
}
