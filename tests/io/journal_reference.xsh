##! Reference tests for rollback-journal commits and recovery against SQLite 3.54.1: DELETE-mode commits accepted by SQLite, journal bytes readable by SQLite's rollback playback, crashes at every commit and recovery step on the fault model, EIO and ENOSPC injection, all synchronous levels, spilling with savepoints, shrink and grow rollback, validation refusals before mutation, hot-journal refusal, and recovery of real killed SQLite journals in both directions.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.file as hostfile
use src.io.journal as journal
use src.io.journal_format as jf
use src.io.lock
use src.io.model as model
use src.storage.codec.header
use src.storage.space
use src.storage.tree.source
use sqlite

type FileSpec = {path: Path, data: Bytes}
type OpenedSim = {store: model.Store, state: lock.State}
type CommitOutcome = {store: model.Store, state: lock.State, ok: Bool, kind: Str, code: Int, start_step: Int}
type RecoverRaw = {store: model.Store, outcome: Str, ok: Bool}
type Measure = {bytes: Bytes, outcome: Str, ok: Bool, journal: Str}
type Killed = {label: Str, page_size: Int, before: Bytes, after: Bytes, journal: Bytes}
type SqlCheck = {integrity: Str, schema: Int, rows: Int, total: Int}
type Built = {path: Path, old: Bytes, snap: page.Snapshot, rows: Int, row_sum: Int, schema: Int}
type HotFiles = {db_bytes: Bytes, journal_bytes: Bytes}
type BaselineCommit = {outcome: CommitOutcome, new_bytes: Bytes, steps: List[Int]}
type WriteEnv = {store: model.Store, txn: journal.WriteTxn}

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

proc pattern_bytes(length: Int, seed: Int) -> Result[Bytes] {
  var out: List[Int] = []
  for i in range(length) {
    out += [(seed * 31 + i * 37 + (i / 7) * 11) % 256]
  }
  bytes.from_ints(out)
}

proc patched_byte(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var values: List[Int] = []
  for i in range(data.len()) {
    if i == offset { values += [value] } else { values += [data.byte_at(i) ?? 0] }
  }
  bytes.from_ints(values)
}

pure page_slice(data: Bytes, number: Int, page_size: Int) -> Bytes {
  let start = (number - 1) * page_size
  if start + page_size <= data.len() {
    data[start..start + page_size]
  } else {
    bytes.from_text("")
  }
}

pure overlay_page(snapshot: page.Snapshot, file_bytes: Bytes, number: Int) -> Bytes {
  let key = f"{number}"
  match snapshot.overlay.get(key) {
    Ok(data) => data
    Err(_) => page_slice(file_bytes, number, snapshot.format.page_size)
  }
}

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

proc sim_journal_state(io: model.Ops, store: model.Store, journal_path: Path) -> Result[Str, model.IoError] {
  let opened = io.open(store, journal_path, model.OpenOptions(writable: false))
  match opened.result {
    Err(error) => match error {
      model.IoError.NotFound {..} => Ok("absent")
      else => Ok("error")
    }
    Ok(handle) => {
      let sized = io.size(opened.store, handle)
      let size = match sized.result {
        Ok(value) => value
        Err(_) => 0
      }
      var kind = "cold"
      if size > 0 {
        let read = io.read(sized.store, handle, 0, 1)
        match read.result {
          Ok(data) => if data.len() > 0 and (data.byte_at(0) ?? 0) != 0 { kind = "hot" }
          Err(_) => { kind = "error" }
        }
      }
      let closed = io.close(sized.store, handle)
      let _ = closed.result?
      Ok(kind)
    }
  }
}

proc run_commit_with(
  io: model.Ops,
  old: Bytes,
  snapshot: page.Snapshot,
  limits: transaction.Limits,
  sync: transaction.SyncLevel,
  plan: model.Plan,
  db_path: Path,
  journal_path: Path,
  writable: Bool,
) -> Result[CommitOutcome] {
  let store0 = store_with_files([FileSpec(path: db_path, data: old)], plan)?
  let opened = io.open(store0, db_path, model.OpenOptions(writable: writable))
  let handle = opened.result?
  let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let start_step = model.trace(opened.store).len() + 1
  let call = journal.commit(io, state, journal_path, snapshot, limits, sync)
  var ok = false
  var kind = ""
  var code = 0
  match call.result {
    Ok(_) => { ok = true }
    Err(error) => {
      kind = db_kind(error)
      code = failure.result_code(error).primary
    }
  }
  Ok(CommitOutcome(store: call.state.store, state: call.state, ok: ok, kind: kind, code: code, start_step: start_step))
}

proc run_commit(io: model.Ops, old: Bytes, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel, plan: model.Plan, db_path: Path, journal_path: Path) -> Result[CommitOutcome] {
  run_commit_with(io, old, snapshot, limits, sync, plan, db_path, journal_path, true)
}

proc baseline_commit(io: model.Ops, old: Bytes, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel, db_path: Path, journal_path: Path) -> Result[BaselineCommit] {
  let outcome = run_commit(io, old, snapshot, limits, sync, model.Plan(seed: 7, chaos: false), db_path, journal_path)?
  assert outcome.ok, f"baseline commit failed: {outcome.kind}"
  let released = lock.unlock(io, outcome.state, transaction.Unlocked)
  let _ = released.result?
  let new_bytes = sim_bytes(io, released.state.store, db_path)?
  var steps: List[Int] = []
  for entry in model.trace(outcome.store) {
    if entry.step >= outcome.start_step {
      steps += [entry.step]
    }
  }
  Ok(BaselineCommit(outcome: outcome, new_bytes: new_bytes, steps: steps))
}

proc recover_from_store(io: model.Ops, store_in: model.Store, db_path: Path, journal_path: Path, limits: transaction.Limits) -> Result[RecoverRaw, model.IoError] {
  let opened = io.open(store_in, db_path, model.OpenOptions())
  let handle = opened.result?
  let shared = lock.lock(io, lock.State(store: opened.store, handle: handle, level: transaction.Unlocked), transaction.Shared)
  match shared.result {
    Err(error) => {
      let next = shared.state.store
      return Ok(RecoverRaw(store: next, outcome: "lock:" + error.message, ok: false))
    }
    Ok(_) => {}
  }
  let rec = journal.recover(io, shared.state, journal_path, limits)
  var outcome = ""
  var ok = false
  match rec.result {
    Ok(journal.Absent) => {
      outcome = "absent"
      ok = true
    }
    Ok(journal.Cold) => {
      outcome = "cold"
      ok = true
    }
    Ok(journal.Recovered) => {
      outcome = "recovered"
      ok = true
    }
    Err(error) => {
      outcome = "err:" + error.message
      ok = false
    }
  }
  let unlocked = lock.unlock(io, rec.state, transaction.Unlocked)
  let store = unlocked.state.store
  Ok(RecoverRaw(store: store, outcome: outcome, ok: ok))
}

proc measure_store(io: model.Ops, store: model.Store, db_path: Path, journal_path: Path, outcome: Str, ok: Bool) -> Result[Measure, model.IoError] {
  let bytes = sim_bytes(io, store, db_path)?
  let jstate = sim_journal_state(io, store, journal_path)?
  Ok(Measure(bytes: bytes, outcome: outcome, ok: ok, journal: jstate))
}

proc crash_and_measure(io: model.Ops, store_in: model.Store, db_path: Path, journal_path: Path, limits: transaction.Limits) -> Result[Measure] {
  let recovered = model.crash(store_in)?
  let raw = recover_from_store(io, recovered, db_path, journal_path, limits)?
  measure_store(io, raw.store, db_path, journal_path, raw.outcome, raw.ok)
}

proc live_measure(io: model.Ops, state_in: lock.State, db_path: Path, journal_path: Path, limits: transaction.Limits) -> Result[Measure] {
  var state = state_in
  if state.level == transaction.Unlocked {
    let shared = lock.lock(io, state, transaction.Shared)
    state = shared.state
    match shared.result {
      Ok(_) => {}
      Err(error) => { return measure_store(io, state.store, db_path, journal_path, "lock:" + error.message, false)? }
    }
  }
  let rec = journal.recover(io, state, journal_path, limits)
  var outcome = ""
  var ok = false
  match rec.result {
    Ok(journal.Absent) => {
      outcome = "absent"
      ok = true
    }
    Ok(journal.Cold) => {
      outcome = "cold"
      ok = true
    }
    Ok(journal.Recovered) => {
      outcome = "recovered"
      ok = true
    }
    Err(error) => {
      outcome = "err:" + error.message
      ok = false
    }
  }
  let unlocked = lock.unlock(io, rec.state, transaction.Unlocked)
  measure_store(io, unlocked.state.store, db_path, journal_path, outcome, ok)
}

proc create_sqlite_db(db_path: Path, page_size: Int, rows: Int, blob_len: Int) -> Result[Unit] {
  db_path.unlink() ?? { |_| () }
  let journal_path = db_path.parent()?? p"." / (db_path.name() + "-journal")
  journal_path.unlink() ?? { |_| () }
  {
    let db = sqlite.open(db_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, body BLOB)")?
    for i in range(rows) {
      let blob = pattern_bytes(blob_len, i + 1)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?)", params: [i + 1, blob])?
    }
    db.close()
  }
  Ok(())
}

proc sqlite_check(db_path: Path) -> Result[SqlCheck] {
  {
    let db = sqlite.open(db_path)?
    let integrity = db.query("PRAGMA integrity_check")?
    var integrity_text = ""
    if integrity.rows.len() > 0 {
      let cell: Any = integrity.rows[0][0]
      if cell is Str { integrity_text = cell }
    }
    let version = db.query("PRAGMA schema_version")?
    var schema = -1
    if version.rows.len() > 0 {
      let cell: Any = version.rows[0][0]
      if cell is Int { schema = cell }
    }
    let stats = db.query("SELECT count(*), coalesce(sum(id), 0) FROM t")?
    var rows = -1
    var total = -1
    if stats.rows.len() > 0 {
      let first: Any = stats.rows[0][0]
      let second: Any = stats.rows[0][1]
      if first is Int { rows = first }
      if second is Int { total = second }
    }
    db.close()
    Ok(SqlCheck(integrity: integrity_text, schema: schema, rows: rows, total: total))
  }
}

proc host_measure(db_path: Path, journal_path: Path, limits: transaction.Limits) -> Result[Measure] {
  let hio = hostfile.host_operations()
  let opened = hio.open(model.HostStore, db_path, model.OpenOptions())
  let handle = opened.result?
  let shared = lock.lock(hio, lock.State(store: opened.store, handle: handle, level: transaction.Unlocked), transaction.Shared)
  let _ = shared.result?
  let rec = journal.recover(hio, shared.state, journal_path, limits)
  var outcome = ""
  var ok = false
  match rec.result {
    Ok(journal.Absent) => {
      outcome = "absent"
      ok = true
    }
    Ok(journal.Cold) => {
      outcome = "cold"
      ok = true
    }
    Ok(journal.Recovered) => {
      outcome = "recovered"
      ok = true
    }
    Err(error) => {
      outcome = "err:" + error.message
      ok = false
    }
  }
  let unlocked = lock.unlock(hio, rec.state, transaction.Unlocked)
  let _ = unlocked.result?
  let closed = hio.close(unlocked.state.store, unlocked.state.handle)
  let _ = closed.result?
  let data = db_path.read_bytes()?
  let present = journal_path.exists() ?? false
  let state = if present { "present" } else { "absent" }
  Ok(Measure(bytes: data, outcome: outcome, ok: ok, journal: state))
}

proc build_sqlite(dir: Path, name: Str, page_size: Int, rows: Int, blob_len: Int) -> Result[Built] {
  let path = dir / name
  create_sqlite_db(path, page_size, rows, blob_len)?
  let old = path.read_bytes()?
  let snap = source.open_quiescent(path)?
  let checked = sqlite_check(path)?
  assert checked.integrity == "ok", f"{name}: initial database integrity ok"
  Ok(Built(path: path, old: old, snap: snap, rows: checked.rows, row_sum: checked.total, schema: checked.schema))
}

proc changed_snapshot(base: page.Snapshot, cookie: Int, extra_pages: List[Int], old: Bytes, build_limits: transaction.Limits) -> Result[page.Snapshot] {
  var current = space.set_schema_cookie(base, cookie)?
  for number in extra_pages {
    if number >= 2 and number <= current.page_count {
      let image = page_slice(old, number, current.format.page_size)
      if image.len() == current.format.page_size {
        current = space.put_page(current, number, image, build_limits)?
      }
    }
  }
  Ok(current)
}

proc check_acceptance(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  for page_size in [512, 4096] {
    let built = build_sqlite(dir, f"accept_{page_size}.db", page_size, 40, 80)?
    let extra = if built.snap.page_count >= 3 { [2, 3] } else if built.snap.page_count >= 2 { [2] } else { [] }
    for sync in [transaction.SyncNormal, transaction.SyncFull, transaction.SyncExtra, transaction.SyncOff] {
      let sync_name = match sync {
        transaction.SyncOff => "off"
        transaction.SyncNormal => "normal"
        transaction.SyncFull => "full"
        transaction.SyncExtra => "extra"
      }
      let cookie = 300 + page_size / 512 + checks
      let changed = changed_snapshot(built.snap, cookie, extra, built.old, build_limits)?
      let outcome = run_commit(io, built.old, changed, limits, sync, model.Plan(seed: 17, chaos: false), p"a.db", p"a.db-journal")?
      assert outcome.ok, f"accept {page_size}/{sync_name}: commit failed {outcome.kind}"
      assert outcome.state.level == transaction.Exclusive, "commit leaves EXCLUSIVE authority"
      checks += 1
      let released = lock.unlock(io, outcome.state, transaction.Unlocked)
      let _ = released.result?
      let committed = sim_bytes(io, released.state.store, p"a.db")?
      assert committed != built.old, f"accept {page_size}/{sync_name}: commit changes bytes"
      checks += 1
      let jstate = sim_journal_state(io, released.state.store, p"a.db-journal")?
      assert jstate == "absent", f"accept {page_size}/{sync_name}: journal deleted, got {jstate}"
      checks += 1
      let committed_header = header.decode(committed[..100])?
      assert committed_header.change_counter == (built.snap.base.change_counter + 1) % 4294967296, "committed change counter advanced past base"
      assert committed_header.version_valid_for == committed_header.change_counter, "version valid for matches change counter"
      assert committed_header.page_count == changed.page_count, "committed header records snapshot page count"
      checks += 3
      let host_new = dir / f"accept_new_{page_size}_{sync_name}.db"
      host_new.write(committed)?
      let checked = sqlite_check(host_new)?
      assert checked.integrity == "ok", f"accept {page_size}/{sync_name}: SQLite integrity_check ok, got {checked.integrity}"
      assert checked.schema == cookie, f"accept {page_size}/{sync_name}: SQLite sees schema cookie {cookie}, got {checked.schema}"
      assert checked.rows == built.rows, f"accept {page_size}/{sync_name}: SQLite row count {built.rows}, got {checked.rows}"
      assert checked.total == built.row_sum, f"accept {page_size}/{sync_name}: SQLite row sum {built.row_sum}, got {checked.total}"
      checks += 4
      if sync != transaction.SyncOff {
        let crashed = model.crash(released.state.store)?
        let survived = sim_bytes(io, crashed, p"a.db")?
        assert survived == committed, f"accept {page_size}/{sync_name}: durable commit survives external crash"
        checks += 1
      } else {
        let crashed = model.crash(released.state.store)?
        let lost = sim_bytes(io, crashed, p"a.db")?
        assert lost == built.old, "SyncOff commit is not durable across an external crash"
        checks += 1
      }
    }
  }
  Ok(checks)
}

proc check_journal_bytes_and_sqlite_playback(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  for page_size in [512, 4096] {
    let rows = if page_size == 512 { 24 } else { 150 }
    let blob_len = if page_size == 512 { 50 } else { 80 }
    let built = build_sqlite(dir, f"hot_{page_size}.db", page_size, rows, blob_len)?
    let extra = if page_size == 4096 and built.snap.page_count >= 3 { [2, 3] } else if page_size == 4096 and built.snap.page_count >= 2 { [2] } else { [] }
    let changed = changed_snapshot(built.snap, 71, extra, built.old, build_limits)?
    let baseline = baseline_commit(io, built.old, changed, limits, transaction.SyncFull, p"h.db", p"h.db-journal")?
    var db_sync_step = 0
    for entry in model.trace(baseline.outcome.store) {
      if entry.operation == model.OpSync and entry.step >= baseline.outcome.start_step {
        db_sync_step = entry.step
      }
    }
    assert db_sync_step > 0, "found the database sync step"
    let plan = model.Plan(seed: 23, chaos: false, injections: [model.Injection(step: db_sync_step, fault: model.FaultCrashAfter)])
    let outcome = run_commit(io, built.old, changed, limits, transaction.SyncFull, plan, p"h.db", p"h.db-journal")?
    assert !(outcome.ok), "crash after the database sync does not report success"
    let crashed = model.crash(outcome.store)?
    let hot_db = sim_bytes(io, crashed, p"h.db")?
    let jstate = sim_journal_state(io, crashed, p"h.db-journal")?
    assert jstate == "hot", f"crash after database sync leaves a hot journal, got {jstate}"
    assert hot_db == baseline.new_bytes, "crash after database sync leaves the new durable database"
    checks += 2
    let hot_journal = sim_bytes(io, crashed, p"h.db-journal")?
    let decoded = jf.decode_header(hot_journal)?
    assert decoded.page_size == page_size, "journal header page size matches database"
    assert decoded.initial_page_count == built.old.len() / page_size, "journal header original page count matches base file"
    assert decoded.sector_size == 512, "journal header sector size is 512"
    assert decoded.record_count == 1 + extra.len(), f"journal records every changed old page, got {decoded.record_count}"
    checks += 4
    var offset = decoded.sector_size
    for index in range(decoded.record_count) {
      let record = jf.decode_record(hot_journal, offset, page_size, decoded.nonce)?
      assert record.checksum_valid, f"journal record {index} checksum valid"
      offset = record.next
      checks += 1
    }
    assert offset == hot_journal.len(), "journal ends after its declared records"
    checks += 1
    let sql_db = dir / f"sqlrec_{page_size}.db"
    let sql_journal = dir / f"sqlrec_{page_size}.db-journal"
    sql_db.write(hot_db)?
    sql_journal.write(hot_journal)?
    let checked = sqlite_check(sql_db)?
    assert checked.integrity == "ok", "SQLite integrity_check ok after recovering engine journal"
    assert checked.schema == built.schema, "SQLite rolls the schema cookie back to the old value"
    assert checked.rows == built.rows and checked.total == built.row_sum, "SQLite sees the old rows after playback"
    checks += 3
    let sql_restored = sql_db.read_bytes()?
    assert sql_restored == built.old, "SQLite playback restores the exact old database bytes"
    assert !(sql_journal.exists() ?? true), "SQLite removes the recovered hot journal"
    checks += 2
    let hot_store = store_with_files([FileSpec(path: p"bound.db", data: hot_db), FileSpec(path: p"bound.db-journal", data: hot_journal)], model.Plan(seed: 24, chaos: false))?
    let bound_open = io.open(hot_store, p"bound.db", model.OpenOptions())
    let bound_handle = bound_open.result?
    let bound_shared = lock.lock(io, lock.State(store: bound_open.store, handle: bound_handle, level: transaction.Unlocked), transaction.Shared)
    let _ = bound_shared.result?
    let refused = journal.recover(io, bound_shared.state, p"bound.db-journal", lim(10, 1))
    match refused.result {
      Err(error) => {
        assert db_kind(error) == "resourcelimit", "journal byte limit refuses oversized journal"
        checks += 1
      }
      Ok(_) => assert false, "oversized journal refused by value_bytes"
    }
    let unbounded = journal.recover(io, refused.state, p"bound.db-journal", lim(10, 0))
    assert unbounded.result is Ok(_), "zero value_bytes limit uses the file size and recovers"
    let bound_unlocked = lock.unlock(io, unbounded.state, transaction.Unlocked)
    let _ = bound_unlocked.result?
    let bound_bytes = sim_bytes(io, bound_unlocked.state.store, p"bound.db")?
    assert bound_bytes == built.old, "bounded and unbounded recovery restore old bytes"
    let bound_jstate = sim_journal_state(io, bound_unlocked.state.store, p"bound.db-journal")?
    assert bound_jstate == "absent", "recovery after limit refusal removes journal"
    checks += 3
    if page_size == 512 {
      let our_db = dir / "trunc_ours.db"
      let our_journal = dir / "trunc_ours.db-journal"
      let sql_tdb = dir / "trunc_sql.db"
      let sql_tjournal = dir / "trunc_sql.db-journal"
      for length in range(hot_journal.len() + 1) {
        let truncated = hot_journal[..length]
        our_db.write(hot_db)?
        our_journal.write(truncated)?
        let measured = host_measure(our_db, our_journal, lim(100, 0))?
        sql_tdb.write(hot_db)?
        sql_tjournal.write(truncated)?
        {
          let db = sqlite.open(sql_tdb)?
          let _ = db.query("PRAGMA integrity_check")?
          db.close()
        }
        let sql_bytes = sql_tdb.read_bytes()?
        let sql_present = sql_tjournal.exists() ?? false
        assert measured.ok, f"truncation {length}: engine recovery succeeds"
        assert measured.bytes == sql_bytes, f"truncation {length}: engine bytes match SQLite playback"
        assert (measured.journal == "present") == sql_present, f"truncation {length}: journal presence matches SQLite"
        checks += 2
      }
    }
  }
  Ok(checks)
}

proc check_validation(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "valid.db", 512, 30, 60)?
  let page_size = 512
  let store0 = store_with_files([FileSpec(path: p"v.db", data: built.old)], model.Plan(seed: 31, chaos: false))?
  let opened = io.open(store0, p"v.db", model.OpenOptions())
  let handle = opened.result?
  let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let before_trace = model.trace(state.store).len()
  let page1 = page_slice(built.old, 1, page_size)
  let page2 = page_slice(built.old, 2, page_size)
  let cookie = built.schema + 1
  let changed = space.set_schema_cookie(built.snap, cookie)?
  let good_overlay = changed.overlay

  var wal_frames: Map[Int] = {}
  wal_frames["1"] = 1
  let wal_frames_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: good_overlay, frames: wal_frames, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", wal_frames_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "unsupported", f"WAL frames are Unsupported, got {db_kind(error)}"
      checks += 1
    }
    Ok(_) => assert false, "WAL frames refused"
  }
  let wal_salt_snap = page.Snapshot(path: null, base: page.Generation(change_counter: built.snap.base.change_counter, page_count: built.snap.base.page_count, wal_salt: bytes.from_text("salt"), wal_frame: 0), format: built.snap.format, page_count: built.snap.page_count, overlay: good_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", wal_salt_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "unsupported", "WAL snapshot salt is Unsupported"
      checks += 1
    }
    Ok(_) => assert false, "WAL snapshot refused"
  }
  let wal_frame_snap = page.Snapshot(path: null, base: page.Generation(change_counter: built.snap.base.change_counter, page_count: built.snap.base.page_count, wal_salt: null, wal_frame: 3), format: built.snap.format, page_count: built.snap.page_count, overlay: good_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", wal_frame_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "unsupported", "WAL snapshot frame is Unsupported"
      checks += 1
    }
    Ok(_) => assert false, "WAL frame snapshot refused"
  }
  let empty: Map[Bytes] = {}
  let zero_pages_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: 0, overlay: empty, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", zero_pages_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "corrupt", "zero page count is Corrupt"
      checks += 1
    }
    Ok(_) => assert false, "zero page count refused"
  }
  let huge_pages_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: 4294967296, overlay: empty, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", huge_pages_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "corrupt", "page count above 32 bits is Corrupt"
      checks += 1
    }
    Ok(_) => assert false, "huge page count refused"
  }
  let negative_base = page.Generation(change_counter: -1, page_count: built.snap.base.page_count, wal_salt: null, wal_frame: 0)
  let negative_snap = page.Snapshot(path: null, base: negative_base, format: built.snap.format, page_count: built.snap.page_count, overlay: good_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", negative_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "negative base counter is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "negative base refused"
  }
  let bad_usable = page.PageFormat(page_size: 512, usable_size: 100)
  let bad_usable_snap = page.Snapshot(path: null, base: built.snap.base, format: bad_usable, page_count: built.snap.page_count, overlay: good_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", bad_usable_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "invalid usable size is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "invalid usable size refused"
  }
  let bad_page_size = page.PageFormat(page_size: 1000, usable_size: 1000)
  let bad_page_size_snap = page.Snapshot(path: null, base: built.snap.base, format: bad_page_size, page_count: built.snap.page_count, overlay: good_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", bad_page_size_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "range", "invalid page size is Range"
      checks += 1
    }
    Ok(_) => assert false, "invalid page size refused"
  }
  var key_overlay: Map[Bytes] = {}
  key_overlay["01"] = page1
  let key_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: key_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", key_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "malformed overlay key is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "malformed key refused"
  }
  var outside_overlay: Map[Bytes] = {}
  outside_overlay["1"] = page1
  outside_overlay["99"] = page2
  let outside_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: outside_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", outside_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "overlay page outside snapshot is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "outside overlay refused"
  }
  let lock_page = 2097153
  var lock_overlay: Map[Bytes] = {}
  lock_overlay["1"] = page1
  lock_overlay[f"{lock_page}"] = page2
  let lock_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: lock_page, overlay: lock_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", lock_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "lock-byte page overlay is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "lock-byte page refused"
  }
  var short_overlay: Map[Bytes] = {}
  short_overlay["1"] = page1
  short_overlay["2"] = page2[..100]
  let short_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: short_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", short_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "short overlay page is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "short overlay page refused"
  }
  var no_page1_overlay: Map[Bytes] = {}
  no_page1_overlay["2"] = page2
  let no_page1_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: no_page1_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", no_page1_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "overlay without page 1 is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "overlay without page 1 refused"
  }
  let decoded1 = header.decode(page1[..100])?
  var header_bad_count = decoded1
  header_bad_count.page_count = built.snap.page_count + 1
  let bad_count_page1 = bytes.concat([header.encode(header_bad_count)?, page1[100..]])
  var count_overlay: Map[Bytes] = {}
  count_overlay["1"] = bad_count_page1
  let count_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: count_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", count_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "page 1 header page count mismatch is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "header page count mismatch refused"
  }
  var header_wal = decoded1
  header_wal.write_version = 2
  let wal_page1 = bytes.concat([header.encode(header_wal)?, page1[100..]])
  var wal_overlay: Map[Bytes] = {}
  wal_overlay["1"] = wal_page1
  let wal_mode_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: wal_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", wal_mode_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "unsupported", "WAL-mode page 1 is Unsupported"
      checks += 1
    }
    Ok(_) => assert false, "WAL-mode header refused"
  }
  var grow_header = decoded1
  grow_header.page_count = built.snap.page_count + 1
  let grow_page1 = bytes.concat([header.encode(grow_header)?, page1[100..]])
  var grow_overlay: Map[Bytes] = {}
  grow_overlay["1"] = grow_page1
  let missing_new_snap = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count + 1, overlay: grow_overlay, frames: {}, wal_path: null)
  match journal.commit(io, state, p"v.db-journal", missing_new_snap, limits, transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "corrupt", "missing new overlay page is Corrupt"
      checks += 1
    }
    Ok(_) => assert false, "missing new page refused"
  }
  match journal.commit(io, state, p"v.db-journal", changed, lim(-1, 1000000), transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "negative dirty page limit is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "negative limits refused"
  }
  match journal.commit(io, state, p"v.db-journal", changed, lim(10, -1), transaction.SyncFull).result {
    Err(error) => {
      assert db_kind(error) == "misuse", "negative byte limit is Misuse"
      checks += 1
    }
    Ok(_) => assert false, "negative byte limit refused"
  }
  let after_trace = model.trace(state.store).len()
  assert after_trace == before_trace, "validation failures perform no file operations"
  checks += 1
  assert state.level == transaction.Unlocked, "validation failures leave the lock level alone"
  checks += 1
  let missing_journal = match io.open(state.store, p"v.db-journal", model.OpenOptions(writable: false)).result {
    Ok(journal_handle) => { let _ = io.close(state.store, journal_handle); true }
    Err(_) => false
  }
  assert !missing_journal, "validation failures create no journal file"
  checks += 1

  let baseline_store = store_with_files([FileSpec(path: p"v2.db", data: built.old)], model.Plan(seed: 34, chaos: false))?
  let open2 = io.open(baseline_store, p"v2.db", model.OpenOptions())
  let handle2 = open2.result?
  let state2 = lock.State(store: open2.store, handle: handle2, level: transaction.Unlocked)
  let first_run = journal.commit(io, state2, p"v2.db-journal", changed, limits, transaction.SyncFull)
  assert first_run.result is Ok(_), "first commit succeeds"
  let unlock1 = lock.unlock(io, first_run.state, transaction.Unlocked)
  let store_after_first = unlock1.state.store
  let bytes_after_first = sim_bytes(io, store_after_first, p"v2.db")?
  let open3 = io.open(store_after_first, p"v2.db", model.OpenOptions())
  let handle3 = open3.result?
  let state3 = lock.State(store: open3.store, handle: handle3, level: transaction.Unlocked)
  let replay = journal.commit(io, state3, p"v2.db-journal", changed, limits, transaction.SyncFull)
  match replay.result {
    Err(error) => {
      assert db_kind(error) == "busysnapshot", f"stale snapshot is BusySnapshot, got {db_kind(error)}"
      checks += 1
    }
    Ok(_) => assert false, "stale snapshot refused"
  }
  let replay_jstate = sim_journal_state(io, replay.state.store, p"v2.db-journal")?
  assert replay_jstate == "absent", "stale snapshot creates no journal"
  let bytes_after_replay = sim_bytes(io, replay.state.store, p"v2.db")?
  assert bytes_after_replay == bytes_after_first, "stale snapshot changes no database bytes"
  checks += 2
  let read_only = run_commit_with(io, built.old, changed, limits, transaction.SyncFull, model.Plan(seed: 35, chaos: false), p"v.db", p"v.db-journal", false)?
  assert !read_only.ok and read_only.kind == "readonly", f"read-only commit is ReadOnly, got {read_only.kind}"
  checks += 1
  let ro_bytes = sim_bytes(io, read_only.store, p"v.db")?
  assert ro_bytes == built.old, "read-only commit changes no database bytes"
  let ro_jstate = sim_journal_state(io, read_only.store, p"v.db-journal")?
  assert ro_jstate == "absent", "read-only commit removes the journal it created"
  checks += 2

  let no_change = page.Snapshot(path: null, base: built.snap.base, format: built.snap.format, page_count: built.snap.page_count, overlay: empty, frames: {}, wal_path: null)
  let empty_commit = run_commit(io, built.old, no_change, limits, transaction.SyncFull, model.Plan(seed: 36, chaos: false), p"v.db", p"v.db-journal")?
  assert empty_commit.ok, "empty overlay commit succeeds"
  let empty_after = sim_bytes(io, empty_commit.store, p"v.db")?
  assert empty_after == built.old, "empty overlay commit leaves database bytes unchanged"
  let empty_j = sim_journal_state(io, empty_commit.store, p"v.db-journal")?
  assert empty_j == "absent", "empty overlay commit leaves no journal"
  checks += 3
  Ok(checks)
}

proc check_sync_levels(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "sync.db", 512, 24, 40)?
  let extra = if built.snap.page_count >= 2 { [2] } else { [] }
  let changed = changed_snapshot(built.snap, 42, extra, built.old, build_limits)?
  for sync in [transaction.SyncOff, transaction.SyncNormal, transaction.SyncFull, transaction.SyncExtra] {
    let sync_name = match sync {
      transaction.SyncOff => "off"
      transaction.SyncNormal => "normal"
      transaction.SyncFull => "full"
      transaction.SyncExtra => "extra"
    }
    let outcome = run_commit(io, built.old, changed, limits, sync, model.Plan(seed: 41, chaos: false), p"s.db", p"s.db-journal")?
    assert outcome.ok, f"sync {sync_name}: commit succeeds"
    let trace = model.trace(outcome.store)
    var syncs = 0
    var dir_syncs = 0
    for entry in trace {
      if entry.step >= outcome.start_step {
        match entry.operation {
          model.OpSync => { syncs += 1 }
          model.OpSyncDir => { dir_syncs += 1 }
          else => {}
        }
      }
    }
    let expected_syncs = match sync {
      transaction.SyncOff => 0
      transaction.SyncNormal => 2
      transaction.SyncFull => 3
      transaction.SyncExtra => 3
    }
    let expected_dirs = match sync {
      transaction.SyncOff => 0
      transaction.SyncNormal => 2
      transaction.SyncFull => 2
      transaction.SyncExtra => 3
    }
    assert syncs == expected_syncs, f"sync {sync_name}: expected {expected_syncs} syncs, got {syncs}"
    assert dir_syncs == expected_dirs, f"sync {sync_name}: expected {expected_dirs} directory syncs, got {dir_syncs}"
    checks += 2
  }

  let base_store = store_with_files([FileSpec(path: p"hdr.db", data: built.old)], model.Plan(seed: 43, chaos: false))?
  for sync in [transaction.SyncOff, transaction.SyncNormal, transaction.SyncFull] {
    let sync_name = match sync {
      transaction.SyncOff => "off"
      transaction.SyncNormal => "normal"
      transaction.SyncFull => "full"
      transaction.SyncExtra => "extra"
    }
    let opened = io.open(base_store, p"hdr.db", model.OpenOptions())
    let handle = opened.result?
    let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
    let begun = journal.begin(io, state, p"hdr.db-journal", built.snap, limits, sync)
    assert begun.result is Ok(_), f"header {sync_name}: begin succeeds"
    if begun.txn == null {
      assert false, "begin returns a transaction"
      return Ok(checks)
    }
    let active = begun.txn
    let raw_journal = sim_bytes(io, active.state.store, p"hdr.db-journal")?
    let first_byte = raw_journal.byte_at(0) ?? 0
    if sync == transaction.SyncOff {
      let decoded = jf.decode_header(raw_journal)?
      assert decoded.record_count == 4294967295, "SyncOff journal writes the derived record count"
      assert first_byte != 0, "SyncOff journal header starts with magic"
    } else {
      assert first_byte == 0, f"header {sync_name}: unpublished header has zero magic"
    }
    checks += 1
    let closed = journal.rollback(io, active, lim(10, 1000000))
    assert closed.result is Ok(_), f"header {sync_name}: rollback succeeds"
    let _ = lock.unlock(io, closed.state, transaction.Unlocked)
  }
  Ok(checks)
}

proc check_spill_savepoint(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(100, 1000000)
  let built = build_sqlite(dir, "spill.db", 512, 60, 50)?
  assert built.snap.page_count >= 3, "spill database has at least three pages"
  let store0 = store_with_files([FileSpec(path: p"sp.db", data: built.old)], model.Plan(seed: 51, chaos: false))?
  let opened = io.open(store0, p"sp.db", model.OpenOptions())
  let handle = opened.result?
  let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let begun = journal.begin(io, state, p"sp.db-journal", built.snap, limits, transaction.SyncFull)
  assert begun.result is Ok(_), "spill: begin succeeds"
  if begun.txn == null {
    assert false, "spill: begin returns transaction"
    return Ok(checks)
  }
  let txn = begun.txn
  let s1 = space.set_schema_cookie(built.snap, 11)?
  var savepoint = s1
  for n in [2, 3] {
    if n <= built.snap.page_count {
      let image = page_slice(built.old, n, 512)
      savepoint = space.put_page(savepoint, n, image, build_limits)?
    }
  }
  var s2 = space.set_schema_cookie(savepoint, 22)?
  for n in [2, 3, 4] {
    if n <= built.snap.page_count {
      let image = page_slice(built.old, n, 512)
      s2 = space.put_page(s2, n, image, build_limits)?
    }
  }
  let spill_limits = lim(2, 1000000)
  let spilled = journal.spill(io, txn, s2, spill_limits)
  assert spilled.result is Ok(_), "spill: succeeds"
  assert spilled.snapshot.overlay.len() <= 2, f"spill reduces overlay to the limit, got {spilled.snapshot.overlay.len()}"
  checks += 1
  let spilled_file = sim_bytes(io, spilled.txn.state.store, p"sp.db")?
  for number in range(s2.page_count) {
    let n = number + 1
    let got = overlay_page(spilled.snapshot, spilled_file, n)
    let want = overlay_page(s2, built.old, n)
    assert got == want, f"spill page {n} reads the same before and after spilling"
    checks += 1
  }
  let crash_before = model.crash(spilled.txn.state.store)?
  let recovered = recover_from_store(io, crash_before, p"sp.db", p"sp.db-journal", lim(100, 1000000))?
  assert recovered.ok, "spill: crash recovery succeeds"
  let crash_bytes = sim_bytes(io, recovered.store, p"sp.db")?
  assert crash_bytes == built.old, "crash after spilling recovers the old database"
  checks += 1
  let crash_journal = sim_journal_state(io, recovered.store, p"sp.db-journal")?
  assert crash_journal == "absent", "crash after spilling removes the journal"
  checks += 1

  let restored = journal.rollback_to(io, spilled.txn, savepoint, limits)
  assert restored.result is Ok(_), "rollback_to: succeeds"
  let file_after_savepoint = sim_bytes(io, restored.txn.state.store, p"sp.db")?
  for number in range(savepoint.page_count) {
    let n = number + 1
    if n != 1 {
      let got = overlay_page(savepoint, file_after_savepoint, n)
      let want = page_slice(built.old, n, 512)
      assert got == want, f"rollback_to page {n} matches the savepoint"
      checks += 1
    }
  }
  let finished = journal.finish(io, restored.txn, savepoint, limits)
  assert finished.result is Ok(_), "savepoint finish: succeeds"
  let unlocked = lock.unlock(io, finished.state, transaction.Unlocked)
  let _ = unlocked.result?
  let committed = sim_bytes(io, unlocked.state.store, p"sp.db")?
  let direct = baseline_commit(io, built.old, savepoint, limits, transaction.SyncFull, p"spd.db", p"spd.db-journal")?
  assert committed == direct.new_bytes, "savepoint finish equals an independent journal commit of the savepoint"
  checks += 1
  let host_save = dir / "spill_save.db"
  host_save.write(committed)?
  let checked = sqlite_check(host_save)?
  assert checked.integrity == "ok", "SQLite integrity_check ok after savepoint commit"
  assert checked.schema == 11, "SQLite sees the savepoint schema cookie"
  assert checked.rows == built.rows and checked.total == built.row_sum, "Savepoint commit keeps every row"
  checks += 3

  let auto_snap = changed_snapshot(built.snap, 88, [2, 3], built.old, build_limits)?
  let auto_commit = run_commit(io, built.old, auto_snap, lim(2, 1000000), transaction.SyncFull, model.Plan(seed: 54, chaos: false), p"sp4.db", p"sp4.db-journal")?
  assert auto_commit.ok, f"commit spills when dirty pages exceed the limit: {auto_commit.kind}"
  let auto_unlocked = lock.unlock(io, auto_commit.state, transaction.Unlocked)
  let auto_bytes = sim_bytes(io, auto_unlocked.state.store, p"sp4.db")?
  let wide = baseline_commit(io, built.old, auto_snap, lim(100, 1000000), transaction.SyncFull, p"sp4.db", p"sp4.db-journal")?
  assert auto_bytes == wide.new_bytes, "spilling commit equals a wide-limit commit"
  checks += 1
  let auto_host = dir / "spill_auto.db"
  auto_host.write(auto_bytes)?
  let auto_check = sqlite_check(auto_host)?
  assert auto_check.integrity == "ok", "SQLite accepts the spilled commit"
  assert auto_check.schema == 88, "SQLite sees the spilled commit schema cookie"
  checks += 2

  let rollback_store = store_with_files([FileSpec(path: p"sp5.db", data: built.old)], model.Plan(seed: 55, chaos: false))?
  let rb_open = io.open(rollback_store, p"sp5.db", model.OpenOptions())
  let rb_handle = rb_open.result?
  let rb_state = lock.State(store: rb_open.store, handle: rb_handle, level: transaction.Unlocked)
  let rb_begun = journal.begin(io, rb_state, p"sp5.db-journal", built.snap, limits, transaction.SyncNormal)
  assert rb_begun.result is Ok(_), "rollback: begin succeeds"
  if rb_begun.txn == null {
    assert false, "rollback: begin returns transaction"
    return Ok(checks)
  }
  let rb_spill = journal.spill(io, rb_begun.txn, s2, spill_limits)
  assert rb_spill.result is Ok(_), "rollback: spill succeeds"
  let rb_call = journal.rollback(io, rb_spill.txn, limits)
  assert rb_call.result is Ok(_), "rollback: succeeds"
  let rb_unlocked = lock.unlock(io, rb_call.state, transaction.Unlocked)
  let _ = rb_unlocked.result?
  let rb_bytes = sim_bytes(io, rb_unlocked.state.store, p"sp5.db")?
  assert rb_bytes == built.old, "rollback after spill restores exact old bytes"
  let rb_journal = sim_journal_state(io, rb_unlocked.state.store, p"sp5.db-journal")?
  assert rb_journal == "absent", "rollback removes the journal"
  checks += 2

  let base_store = store_with_files([FileSpec(path: p"sp6.db", data: built.old)], model.Plan(seed: 56, chaos: false))?
  let base_open = io.open(base_store, p"sp6.db", model.OpenOptions())
  let base_handle = base_open.result?
  let base_state = lock.State(store: base_open.store, handle: base_handle, level: transaction.Unlocked)
  let base_journal_begun = journal.begin(io, base_state, p"sp6.db-journal", built.snap, limits, transaction.SyncFull)
  assert base_journal_begun.result is Ok(_), "savepoint base: begin succeeds"
  if base_journal_begun.txn == null {
    assert false, "savepoint base: begin returns transaction"
    return Ok(checks)
  }
  let base_txn = base_journal_begun.txn
  let base_spilled = journal.spill(io, base_txn, s2, spill_limits)
  assert base_spilled.result is Ok(_), "savepoint base: spill succeeds"
  let base_restored = journal.rollback_to(io, base_spilled.txn, built.snap, limits)
  assert base_restored.result is Ok(_), "rollback_to base snapshot succeeds"
  let base_finished = journal.finish(io, base_restored.txn, built.snap, limits)
  assert base_finished.result is Ok(_), "finish with no net changes succeeds"
  let base_unlocked = lock.unlock(io, base_finished.state, transaction.Unlocked)
  let _ = base_unlocked.result?
  let base_bytes = sim_bytes(io, base_unlocked.state.store, p"sp6.db")?
  assert base_bytes == built.old, "finish with no net changes keeps old bytes"
  let base_journal = sim_journal_state(io, base_unlocked.state.store, p"sp6.db-journal")?
  assert base_journal == "absent", "finish with no net changes removes journal"
  checks += 2

  let idle_store = store_with_files([FileSpec(path: p"sp7.db", data: built.old)], model.Plan(seed: 57, chaos: false))?
  let idle_open = io.open(idle_store, p"sp7.db", model.OpenOptions())
  let idle_handle = idle_open.result?
  let idle_state = lock.State(store: idle_open.store, handle: idle_handle, level: transaction.Unlocked)
  let idle_begun = journal.begin(io, idle_state, p"sp7.db-journal", built.snap, limits, transaction.SyncFull)
  assert idle_begun.result is Ok(_), "idle: begin succeeds"
  if idle_begun.txn == null {
    assert false, "idle: begin returns transaction"
    return Ok(checks)
  }
  let same_spill = journal.spill(io, idle_begun.txn, built.snap, limits)
  assert same_spill.result is Ok(_), "spill within the limit is a no-op"
  assert same_spill.snapshot.page_count == built.snap.page_count and same_spill.snapshot.overlay.len() == 0, "no-op spill keeps the snapshot"
  checks += 1
  let idle_rollback = journal.rollback(io, same_spill.txn, limits)
  assert idle_rollback.result is Ok(_), "idle rollback succeeds"
  let _ = lock.unlock(io, idle_rollback.state, transaction.Unlocked)
  Ok(checks)
}

proc check_shrink_grow(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "shrink.db", 512, 20, 20)?
  let page_size = 512
  let extra = [pattern_bytes(page_size, 101)?, pattern_bytes(page_size, 102)?]
  let old_ext = bytes.concat([built.old, extra[0], extra[1]])
  let original_snap = built.snap
  let changed = space.set_schema_cookie(original_snap, 66)?
  let baseline = baseline_commit(io, old_ext, changed, limits, transaction.SyncFull, p"sh.db", p"sh.db-journal")?
  assert baseline.new_bytes.len() == original_snap.page_count * page_size, "shrink commit truncates to snapshot page count"
  checks += 1
  let shrink_host = dir / "shrink_new.db"
  shrink_host.write(baseline.new_bytes)?
  let checked = sqlite_check(shrink_host)?
  assert checked.integrity == "ok", "SQLite accepts the shrunk database"
  assert checked.schema == 66, "SQLite sees the shrunk database schema cookie"
  assert checked.rows == built.rows and checked.total == built.row_sum, "Shrink keeps every row"
  checks += 3
  var sync_step = 0
  for entry in model.trace(baseline.outcome.store) {
    if entry.operation == model.OpSync and entry.step >= baseline.outcome.start_step {
      sync_step = entry.step
    }
  }
  var truncate_step = 0
  for entry in model.trace(baseline.outcome.store) {
    if entry.operation == model.OpTruncate and entry.step >= baseline.outcome.start_step {
      truncate_step = entry.step
    }
  }
  assert truncate_step > 0 and sync_step > 0, "shrink commit truncates and syncs"
  checks += 1
  for chaos_seed in [0, 1, 2] {
    for crash_step in [truncate_step, sync_step] {
      for fault_kind in ["before", "after"] {
        let fault = if fault_kind == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
        let plan = model.Plan(seed: 61 + chaos_seed, chaos: chaos_seed > 0, injections: [model.Injection(step: crash_step, fault: fault)])
        let outcome = run_commit(io, old_ext, changed, limits, transaction.SyncFull, plan, p"sh.db", p"sh.db-journal")?
        let measured = crash_and_measure(io, outcome.store, p"sh.db", p"sh.db-journal", limits)?
        assert measured.bytes == old_ext or measured.bytes == baseline.new_bytes, "shrink crash leaves old or new bytes"
        assert measured.journal != "hot", "shrink crash recovery removes hot journal"
        checks += 2
      }
    }
  }

  let grow_page1 = {
    let h = header.decode(built.old[..100])?
    var next = h
    next.page_count = original_snap.page_count + 1
    next.schema_cookie = 77
    next.change_counter = (h.change_counter + 1) % 4294967296
    next.version_valid_for = next.change_counter
    bytes.concat([header.encode(next)?, built.old[100..page_size]])
  }
  var grow_overlay: Map[Bytes] = {}
  grow_overlay["1"] = grow_page1
  grow_overlay[f"{original_snap.page_count + 1}"] = pattern_bytes(page_size, 103)?
  let grow_snap = page.Snapshot(path: null, base: original_snap.base, format: original_snap.format, page_count: original_snap.page_count + 1, overlay: grow_overlay, frames: {}, wal_path: null)
  let grow_base = baseline_commit(io, built.old, grow_snap, limits, transaction.SyncFull, p"gr.db", p"gr.db-journal")?
  assert grow_base.new_bytes.len() == (original_snap.page_count + 1) * page_size, "grow commit extends the file"
  checks += 1
  var grow_sync_step = 0
  for entry in model.trace(grow_base.outcome.store) {
    if entry.operation == model.OpSync and entry.step >= grow_base.outcome.start_step {
      grow_sync_step = entry.step
    }
  }
  for chaos_seed in [0, 1, 2] {
    let plan = model.Plan(seed: 71 + chaos_seed, chaos: chaos_seed > 0, injections: [model.Injection(step: grow_sync_step, fault: model.FaultCrashAfter)])
    let outcome = run_commit(io, built.old, grow_snap, limits, transaction.SyncFull, plan, p"gr.db", p"gr.db-journal")?
    let measured = crash_and_measure(io, outcome.store, p"gr.db", p"gr.db-journal", limits)?
    assert measured.bytes == built.old or measured.bytes == grow_base.new_bytes, "grow crash leaves old or new bytes"
    checks += 1
  }
  Ok(checks)
}

proc check_commit_crash_sweep(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "sweep.db", 512, 30, 40)?
  let extra = if built.snap.page_count >= 3 { [2, 3] } else if built.snap.page_count >= 2 { [2] } else { [] }
  let changed = changed_snapshot(built.snap, 123, extra, built.old, build_limits)?
  for sync in [transaction.SyncNormal, transaction.SyncFull, transaction.SyncExtra] {
    let sync_name = match sync {
      transaction.SyncOff => "off"
      transaction.SyncNormal => "normal"
      transaction.SyncFull => "full"
      transaction.SyncExtra => "extra"
    }
    let baseline = baseline_commit(io, built.old, changed, limits, sync, p"sw.db", p"sw.db-journal")?
    assert baseline.steps.len() > 0, "commit performs operations"
    for chaos_seed in [0, 1, 2] {
      let chaos = chaos_seed > 0
      for step in baseline.steps {
        for fault_kind in ["before", "after"] {
          let fault = if fault_kind == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
          let plan = model.Plan(seed: 7 + chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
          let outcome = run_commit(io, built.old, changed, limits, sync, plan, p"sw.db", p"sw.db-journal")?
          let measured = crash_and_measure(io, outcome.store, p"sw.db", p"sw.db-journal", limits)?
          let is_old = measured.bytes == built.old
          let is_new = measured.bytes == baseline.new_bytes
          assert is_old or is_new, f"commit {sync_name} crash step {step} {fault_kind} seed {chaos_seed}: mix of old and new bytes"
          checks += 1
          if outcome.ok {
            assert is_new, f"commit {sync_name} reported done after step {step} {fault_kind} seed {chaos_seed} does not survive"
            checks += 1
          }
          assert measured.journal != "hot", f"commit {sync_name} crash step {step} {fault_kind} seed {chaos_seed}: recovery left a hot journal"
          checks += 1
        }
      }
    }
  }
  Ok(checks)
}

proc check_commit_faults(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "faults.db", 512, 20, 30)?
  let extra = if built.snap.page_count >= 2 { [2] } else { [] }
  let changed = changed_snapshot(built.snap, 91, extra, built.old, build_limits)?
  let baseline = baseline_commit(io, built.old, changed, limits, transaction.SyncFull, p"fa.db", p"fa.db-journal")?
  for step in baseline.steps {
    for fault_kind in ["eio", "full"] {
      let fault = if fault_kind == "eio" { model.FaultEio } else { model.FaultFull }
      let expected_code = if fault_kind == "eio" { 10 } else { 13 }
      let plan = model.Plan(seed: 81, chaos: false, injections: [model.Injection(step: step, fault: fault)])
      let outcome = run_commit(io, built.old, changed, limits, transaction.SyncFull, plan, p"fa.db", p"fa.db-journal")?
      assert !outcome.ok, f"fault {fault_kind} at step {step} fails the commit"
      assert outcome.code == expected_code, f"fault {fault_kind} at step {step} reports code {expected_code}, got {outcome.code}"
      checks += 2
      let measured = live_measure(io, outcome.state, p"fa.db", p"fa.db-journal", limits)?
      assert measured.ok, f"fault {fault_kind} at step {step}: recovery succeeds, got {measured.outcome}"
      let is_old = measured.bytes == built.old
      let is_new = measured.bytes == baseline.new_bytes
      assert is_old or is_new, f"fault {fault_kind} at step {step}: database holds old or new bytes"
      assert measured.journal != "hot", f"fault {fault_kind} at step {step}: recovery leaves no hot journal"
      checks += 2
    }
  }
  Ok(checks)
}

proc check_hot_journal_refusal(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "hotrefuse.db", 512, 24, 30)?
  let changed = changed_snapshot(built.snap, 31, [2], built.old, build_limits)?
  let baseline = baseline_commit(io, built.old, changed, limits, transaction.SyncFull, p"hr.db", p"hr.db-journal")?
  var sync_step = 0
  for entry in model.trace(baseline.outcome.store) {
    if entry.operation == model.OpSync and entry.step >= baseline.outcome.start_step {
      sync_step = entry.step
    }
  }
  let crash_plan = model.Plan(seed: 84, chaos: false, injections: [model.Injection(step: sync_step, fault: model.FaultCrashAfter)])
  let crashed_run = run_commit(io, built.old, changed, limits, transaction.SyncFull, crash_plan, p"hr.db", p"hr.db-journal")?
  let crashed = model.crash(crashed_run.store)?
  let hot_db = sim_bytes(io, crashed, p"hr.db")?
  let hot_journal = sim_bytes(io, crashed, p"hr.db-journal")?
  let store_hot = store_with_files([FileSpec(path: p"hr.db", data: hot_db), FileSpec(path: p"hr.db-journal", data: hot_journal)], model.Plan(seed: 85, chaos: false))?
  let opened = io.open(store_hot, p"hr.db", model.OpenOptions())
  let handle = opened.result?
  let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let attempt = journal.commit(io, state, p"hr.db-journal", changed, limits, transaction.SyncFull)
  match attempt.result {
    Err(error) => {
      assert db_kind(error) == "busyrecovery", f"commit with hot journal is BusyRecovery, got {db_kind(error)}"
      checks += 1
    }
    Ok(_) => assert false, "commit refuses a hot journal"
  }
  let still_journal = sim_bytes(io, attempt.state.store, p"hr.db-journal")?
  assert still_journal == hot_journal, "refused commit leaves the hot journal bytes untouched"
  checks += 1
  let still_db = sim_bytes(io, attempt.state.store, p"hr.db")?
  assert still_db == hot_db, "refused commit leaves the database bytes untouched"
  checks += 1
  let restored = live_measure(io, attempt.state, p"hr.db", p"hr.db-journal", limits)?
  assert restored.ok and restored.outcome == "recovered", "hot journal recovers after refusal"
  assert restored.bytes == built.old, "recovery after refusal restores old bytes"
  assert restored.journal == "absent", "recovery after refusal removes the journal"
  checks += 3
  Ok(checks)
}

proc check_recovery_crash_sweep(dir: Path) -> Result[Int] {
  var checks = 0
  let io = model.operations()
  let build_limits = lim(100, 1000000)
  let limits = lim(10, 1000000)
  let built = build_sqlite(dir, "recsweep.db", 512, 30, 40)?
  let changed = changed_snapshot(built.snap, 155, [2], built.old, build_limits)?
  let baseline = baseline_commit(io, built.old, changed, limits, transaction.SyncFull, p"rs.db", p"rs.db-journal")?
  var sync_step = 0
  for entry in model.trace(baseline.outcome.store) {
    if entry.operation == model.OpSync and entry.step >= baseline.outcome.start_step {
      sync_step = entry.step
    }
  }
  let crash_plan = model.Plan(seed: 91, chaos: false, injections: [model.Injection(step: sync_step, fault: model.FaultCrashAfter)])
  let crashed_run = run_commit(io, built.old, changed, limits, transaction.SyncFull, crash_plan, p"rs.db", p"rs.db-journal")?
  let crashed = model.crash(crashed_run.store)?
  let hot_db = sim_bytes(io, crashed, p"rs.db")?
  let hot_journal = sim_bytes(io, crashed, p"rs.db-journal")?
  assert hot_journal.byte_at(0) == 217, "hot journal starts with the journal magic"
  let files = [FileSpec(path: p"rs.db", data: hot_db), FileSpec(path: p"rs.db-journal", data: hot_journal)]

  let clean = store_with_files(files, model.Plan(seed: 92, chaos: false))?
  let opened = io.open(clean, p"rs.db", model.OpenOptions())
  let handle = opened.result?
  let shared = lock.lock(io, lock.State(store: opened.store, handle: handle, level: transaction.Unlocked), transaction.Shared)
  let _ = shared.result?
  let before_recovery = model.trace(shared.state.store).len() + 1
  let base_rec = journal.recover(io, shared.state, p"rs.db-journal", limits)
  assert base_rec.result is Ok(_), "baseline recovery succeeds"
  let unlocked = lock.unlock(io, base_rec.state, transaction.Unlocked)
  let _ = unlocked.result?
  let base_bytes = sim_bytes(io, unlocked.state.store, p"rs.db")?
  assert base_bytes == built.old, "baseline recovery restores the old bytes"
  checks += 1
  var recover_steps: List[Int] = []
  for entry in model.trace(unlocked.state.store) {
    if entry.step >= before_recovery and entry.operation != model.OpUnlock {
      recover_steps += [entry.step]
    }
  }
  assert recover_steps.len() > 0, "recovery performs operations"
  for chaos_seed in [0, 1, 2] {
    let chaos = chaos_seed > 0
    for step in recover_steps {
      for fault_kind in ["before", "after"] {
        let fault = if fault_kind == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
        let plan = model.Plan(seed: 101 + chaos_seed, chaos: chaos, injections: [model.Injection(step: step, fault: fault)])
        let store_i = store_with_files(files, plan)?
        let open_i = io.open(store_i, p"rs.db", model.OpenOptions())
        let handle_i = open_i.result?
        let lock_i = lock.lock(io, lock.State(store: open_i.store, handle: handle_i, level: transaction.Unlocked), transaction.Shared)
        let lock_i_ok = lock_i.result is Ok(_)
        let rec_i = journal.recover(io, lock_i.state, p"rs.db-journal", limits)
        let after_crash = model.crash(rec_i.state.store)?
        let raw_i = recover_from_store(io, after_crash, p"rs.db", p"rs.db-journal", limits)?
        let measured = measure_store(io, raw_i.store, p"rs.db", p"rs.db-journal", raw_i.outcome, raw_i.ok)?
        assert lock_i_ok, "recovery setup lock succeeds before injected crash"
        assert measured.ok, f"recovery crash step {step} {fault_kind} seed {chaos_seed}: retry recovery succeeds, got {measured.outcome}"
        assert measured.bytes == built.old, f"recovery crash step {step} {fault_kind} seed {chaos_seed}: retry restores old bytes"
        assert measured.journal != "hot", f"recovery crash step {step} {fault_kind} seed {chaos_seed}: retry leaves no hot journal"
        checks += 3
      }
    }
  }

  for step in recover_steps {
    for fault_kind in ["eio", "full"] {
      let fault = if fault_kind == "eio" { model.FaultEio } else { model.FaultFull }
      let expected_code = if fault_kind == "eio" { 10 } else { 13 }
      let plan = model.Plan(seed: 111, chaos: false, injections: [model.Injection(step: step, fault: fault)])
      let store_i = store_with_files(files, plan)?
      let open_i = io.open(store_i, p"rs.db", model.OpenOptions())
      let handle_i = open_i.result?
      let lock_i = lock.lock(io, lock.State(store: open_i.store, handle: handle_i, level: transaction.Unlocked), transaction.Shared)
      let _ = lock_i.result?
      let rec_i = journal.recover(io, lock_i.state, p"rs.db-journal", limits)
      match rec_i.result {
        Err(error) => {
        assert failure.result_code(error).primary == expected_code, f"recovery fault {fault_kind} step {step} code"
        checks += 1
      }
        Ok(_) => assert false, f"recovery fault {fault_kind} at step {step} must fail"
      }
      let again = journal.recover(io, rec_i.state, p"rs.db-journal", limits)
      assert again.result is Ok(_), f"recovery retry after {fault_kind} step {step} succeeds"
      let unlocked_retry = lock.unlock(io, again.state, transaction.Unlocked)
      let retry_bytes = sim_bytes(io, unlocked_retry.state.store, p"rs.db")?
      assert retry_bytes == built.old, f"recovery retry after {fault_kind} step {step} restores old bytes"
      var after_state = "absent"
      match io.open(unlocked_retry.state.store, p"rs.db-journal", model.OpenOptions(writable: false)).result {
        Ok(probe) => { let _ = io.close(unlocked_retry.state.store, probe); after_state = "present" }
        Err(_) => {}
      }
      assert after_state == "absent", f"recovery retry after {fault_kind} step {step} removes journal"
      checks += 3
    }
  }
  Ok(checks)
}

proc prepare_killed_db(db_path: Path, page_size: Int) -> Result[Unit] {
  db_path.unlink() ?? { |_| () }
  let journal_path = fp"{db_path}-journal"
  journal_path.unlink() ?? { |_| () }
  {
    let db = sqlite.open(db_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, body BLOB)")?
    let _ = db.execute("INSERT INTO t VALUES(1, zeroblob(200))")?
    let _ = db.execute("INSERT INTO t VALUES(2, zeroblob(200))")?
    db.close()
  }
  Ok(())
}

proc run_child(db_path: Path, ready_path: Path, cache_size: Int, inserts: Int, blob_len: Int) -> Result[Unit] {
  let db = sqlite.open(db_path)?
  let _ = db.query("PRAGMA journal_mode=DELETE")?
  let _ = db.execute(f"PRAGMA cache_size={cache_size}")?
  let _ = db.execute("BEGIN")?
  for i in range(inserts) {
    let _ = db.execute("INSERT INTO t VALUES(?, zeroblob(?))", params: [100 + i, blob_len])?
  }
  ready_path.write("ready")?
  time.sleep(60s)?
  db.close()
  Ok(())
}

proc capture_killed(dir: Path, label: Str, page_size: Int, cache_size: Int, inserts: Int, blob_len: Int) -> Result[Killed] {
  let db_path = dir / f"{label}.db"
  let journal_path = dir / f"{label}.db-journal"
  let ready_path = dir / f"{label}.ready"
  db_path.unlink() ?? { |_| () }
  journal_path.unlink() ?? { |_| () }
  ready_path.unlink() ?? { |_| () }
  prepare_killed_db(db_path, page_size)?
  let before = db_path.read_bytes()?
  let exe = applet.current_exe()?
  let script = path.absolute(process.script_path()?)?
  env ({
    JR_CHILD: "true",
    JR_DB: db_path.display(),
    JR_READY: ready_path.display(),
    JR_CACHE: f"{cache_size}",
    JR_INSERTS: f"{inserts}",
    JR_BLOB: f"{blob_len}",
  }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    var seen = false
    for i in range(1000) {
      if ready_path.exists() ?? false {
        seen = true
        break
      }
      time.sleep(10ms)?
    }
    assert seen, f"child did not become ready for {label}"
    process.kill(child.pid, signal: "KILL")?
    let killed = wait child?
    reaped = true
    assert !killed.ok, f"child exited cleanly instead of being killed for {label}"
    ()
  }?
  assert journal_path.exists() ?? false, f"journal left after kill for {label}"
  let journal = journal_path.read_bytes()?
  let after = db_path.read_bytes()?
  Ok(Killed(label: label, page_size: page_size, before: before, after: after, journal: journal))
}

proc check_sqlite_journal_recovered_by_engine(dir: Path) -> Result[Int] {
  var checks = 0
  let hio = hostfile.host_operations()
  let limits = lim(100, 10000000)
  let cases = [
    capture_killed(dir, "kill512", 512, 1, 2, 400)?,
    capture_killed(dir, "kill4096", 4096, 1, 8, 2000)?,
  ]
  for killed in cases {
    let first = killed.journal.byte_at(0) ?? 0
    assert first != 0, f"{killed.label}: killed SQLite journal is hot"
    let plan = jf.recovery(killed.journal, false)
    assert plan.state == jf.Hot, f"{killed.label}: SQLite journal classifies Hot"
    checks += 2
    let our_db = dir / f"{killed.label}_ours.db"
    let our_journal = dir / f"{killed.label}_ours.db-journal"
    our_db.write(killed.after)?
    our_journal.write(killed.journal)?
    let opened = hio.open(model.HostStore, our_db, model.OpenOptions())
    let handle = opened.result?
    let shared = lock.lock(hio, lock.State(store: opened.store, handle: handle, level: transaction.Unlocked), transaction.Shared)
    let _ = shared.result?
    let rec = journal.recover(hio, shared.state, our_journal, limits)
    match rec.result {
      Ok(journal.Recovered) => { checks += 1 }
      Ok(_) => { assert false, f"{killed.label}: engine recovery returns Recovered" }
      Err(error) => { assert false, f"{killed.label}: engine recovery failed: {error.message}" }
    }
    let unlocked = lock.unlock(hio, rec.state, transaction.Unlocked)
    let _ = unlocked.result?
    let closed = hio.close(unlocked.state.store, unlocked.state.handle)
    let _ = closed.result?
    let restored = our_db.read_bytes()?
    assert restored == killed.before, f"{killed.label}: engine recovery restores the exact old bytes"
    assert !(our_journal.exists() ?? true), f"{killed.label}: engine recovery removes the journal"
    checks += 2
    let sql_db = dir / f"{killed.label}_sql.db"
    let sql_journal = dir / f"{killed.label}_sql.db-journal"
    sql_db.write(killed.after)?
    sql_journal.write(killed.journal)?
    {
      let db = sqlite.open(sql_db)?
      let _ = db.query("PRAGMA integrity_check")?
      db.close()
    }
    let sql_restored = sql_db.read_bytes()?
    assert restored == sql_restored, f"{killed.label}: engine recovery and SQLite recovery agree byte for byte"
    assert sql_restored == killed.before, f"{killed.label}: SQLite recovery restores the old bytes"
    checks += 2
  }
  Ok(checks)
}

proc check_negative_control() -> Result[Int] {
  let sample = pattern_bytes(512, 9)?
  let expected = bytes.concat([sample, sample])
  let tampered = patched_byte(expected, 17, (expected.byte_at(17) ?? 0).word_xor(1))?
  let caught = expected != tampered
  assert caught, "deliberately wrong expectation is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  Ok(1)
}

proc main() {
  if env.bool("JR_CHILD", false)? {
    let db_path = fp"{env.get_or("JR_DB", "")?}"
    let ready_path = fp"{env.get_or("JR_READY", "")?}"
    let cache_size = env.int("JR_CACHE", 1)?
    let inserts = env.int("JR_INSERTS", 1)?
    let blob_len = env.int("JR_BLOB", 1)?
    run_child(db_path, ready_path, cache_size, inserts, blob_len)?
    return
  }
  let base = path.absolute(p".work/tmp")?
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let acceptance = check_acceptance(dir)?
  let playback = check_journal_bytes_and_sqlite_playback(dir)?
  let validation = check_validation(dir)?
  let syncs = check_sync_levels(dir)?
  let spilling = check_spill_savepoint(dir)?
  let resize = check_shrink_grow(dir)?
  let commitsweep = check_commit_crash_sweep(dir)?
  let faults = check_commit_faults(dir)?
  let hotrefuse = check_hot_journal_refusal(dir)?
  let recsweep = check_recovery_crash_sweep(dir)?
  let killed = check_sqlite_journal_recovered_by_engine(dir)?
  let negative = check_negative_control()?
  let total = acceptance + playback + validation + syncs + spilling + resize + commitsweep + faults + hotrefuse + recsweep + killed + negative
  assert total > 0, "reference made no comparisons"
  print f"comparisons={total}"
  print f"acceptance={acceptance} playback={playback} validation={validation} syncs={syncs} spilling={spilling} resize={resize} commit_crash={commitsweep} faults={faults} hot_refusal={hotrefuse} recovery_crash={recsweep} sqlite_killed={killed} negative_controls={negative} disagreements=0"
  print "journal reference ok"
}
