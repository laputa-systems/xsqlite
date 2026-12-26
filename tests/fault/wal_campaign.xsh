##! Seeded WAL crash campaign through the engine's file connections plus real SIGKILL checks on file databases. Random SQL workloads run through the statement engine; every WAL commit, checkpoint in PASSIVE, FULL, RESTART and TRUNCATE modes, and WAL index recovery runs through src/io/wal_write.xsh over the deterministic fault-model store with a seeded crash injected at a random operation step. The recovered WAL and database images are reopened through the engine's WAL file connection and by SQLite 3.54.1, and both must agree with the last acknowledged commit (or a complete permitted pending commit) and SQLite's integrity_check. A spawned driver is killed with SIGKILL while WAL frames are being written; copies of the killed database and WAL are recovered by the engine and by SQLite with equal rows. Process kills exercise kernel process death, not power-loss safety.

use bytes
use process
use sqlite
use src.api.engine as engine
use src.api.file as file
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.io.lock
use src.io.model as model
use src.io.wal_format
use src.io.wal_write
use src.sql.parser
use src.storage.codec.header
use src.storage.tree.source

const DEFAULT_SEEDS = 4
const INITIAL_ROWS = 8
const DRIVER_ENTRY = "src/cli/main.xsh"
const CHECKPOINT_MODES = ["passive", "full", "restart", "truncate"]

type FileSpec = {path: Path, data: Bytes}
type StmtSpec = {sql: Str, params: List[value.Value]}
type TxSpec = {statements: List[StmtSpec]}
type CheckpointSpec = {after_tx: Int, mode: Str}
type Draw = {state: Int, value: Int}
type DmlResult = {state: Int, stmt: StmtSpec, next_id: Int}
type Generated = {state: Int, txs: List[TxSpec], next_id: Int}
type Template = {page_size: Int, data: Bytes}
type ActionRange = {kind: Str, mode: Str, start_step: Int, end_step: Int}
type Scenario = {
  seed: Int,
  plan_seed: Int,
  page_size: Int,
  sync_name: Str,
  chaos: Bool,
  phase: Str,
  checkpoint_mode: Str,
  txs: List[TxSpec],
  checkpoints: List[CheckpointSpec],
  crash_ordinal: Int,
  fault_name: Str,
}
type TrialOutcome = {ok: Bool, kind: Str, reason: Str, crash_step: Int, compared: Int, details: List[Str], source: Scenario}
type CampaignStats = {seeds: Int, trials: Int, comparisons: Int, negative_controls: Int, commit_trials: Int, checkpoint_trials: Int, recovery_trials: Int}
type ActionOutcome = {state: lock.State, crashed: Bool, ok: Bool, error: Str, start_step: Int, end_step: Int, max_frame: Int, salt: Bytes, busy: Bool, log: Int}
type TimelineResult = {
  store: model.Store,
  crashed: Bool,
  unexpected: Str,
  ack_rows: List[Str],
  ack_image: Bytes,
  pending_rows: List[Str]?,
  pending_image: Bytes?,
  ack_count: Int,
  crash_kind: Str,
  crash_mode: Str,
  crash_step: Int,
  ranges: List[ActionRange],
  final_generation: cpage.Generation,
  final_format: cpage.PageFormat,
  final_page_count: Int,
}
type RecoveryFixture = {db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes, expected_image: Bytes, expected_rows: List[Str], base_generation: cpage.Generation, format: cpage.PageFormat, page_count: Int}
type RecoveryResult = {store: model.Store, crashed: Bool, unexpected: Str, start_step: Int, end_step: Int}
type SimFileCall = {store: model.Store, data: Bytes?}
type ImageBytes = {ok: Bool, data: Bytes}
type RowInfo = {count: Int, sum: Int, integrity: Str, rows: List[Str]}
type EngineCheck = {integrity: Str, rows: List[Str]}
type SqlCell = Union[Int, Float, Str, Bytes]?
type StepView = {database: file.Database, rows: List[List[value.Value]]}
type KillStats = {comparisons: Int, processes_killed: Int, engine_driver_killed: Int, wal_uncommitted_frames: Int, sqlite_writer_killed: Int}
type KilledWal = {label: Str, page_size: Int, db_bytes: Bytes, wal_bytes: Bytes, shm_bytes: Bytes, baseline_frames: Int, last_commit_frame: Int, total_frames: Int, expected_small: List[Str], expected_full: List[Str], expected_rows: List[Str]}
type SqlFacts = {integrity: Str, rows: List[Str]}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure sync_level(name: Str) -> transaction.SyncLevel {
  if name == "extra" { return transaction.SyncExtra }
  transaction.SyncFull
}

proc sidecar_path(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc clean_database_files(path: Path) {
  let _ = path.unlink()
  let _ = sidecar_path(path, "-journal").unlink()
  let _ = sidecar_path(path, "-wal").unlink()
  let _ = sidecar_path(path, "-shm").unlink()
  Ok(())
}

pure next_draw(state: Int, bound: Int) -> Draw {
  let raw = (state * 1103515245 + 12345) % 2147483648
  let next = if raw < 0 { raw + 2147483648 } else { raw }
  let value = if bound <= 1 { 0 } else { (next / 65536) % bound }
  Draw(state: next, value: value)
}

proc pattern_bytes(length: Int, seed: Int) -> Result[Bytes] {
  if length <= 0 { return Ok(bytes.from_text("")) }
  var values: List[Int] = []
  var index = 0
  while index < length {
    values += [(seed * 31 + index * 37 + (index / 7) * 11) % 256]
    index += 1
  }
  match bytes.from_ints(values) {
    Ok(data) => Ok(data),
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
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

pure db_error_text(error: failure.DbError) -> Str {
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

pure io_error_text(error: model.IoError) -> Str {
  match error {
    model.IoError.Device {message, ..} => message,
    model.IoError.Full {message, ..} => message,
    model.IoError.WouldBlock {message, ..} => message,
    model.IoError.Closed {message, ..} => message,
    model.IoError.ReadOnly {message, ..} => message,
    model.IoError.NotFound {message, ..} => message,
    model.IoError.Exists {message, ..} => message,
    model.IoError.Invalid {message, ..} => message,
    model.IoError.Unsupported {message, ..} => message,
    model.IoError.Crashed {message, ..} => message
  }
}

proc salt_from(seed: Int) -> Result[Bytes] {
  var values: List[Int] = []
  for i in range(8) {
    values += [(seed * 37 + i * 53 + 11) % 256]
  }
  bytes.from_ints(values)
}

pure checkpoint_enum(name: Str) -> wal_write.CheckpointMode {
  if name == "full" { return wal_write.Full }
  if name == "restart" { return wal_write.Restart }
  if name == "truncate" { return wal_write.Truncate }
  wal_write.Passive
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

proc engine_rows_keys(connection: conn.Connection, sql: Str) -> Result[List[Str]] {
  let maybe = parser.parse_next(sql, lim())?
  if maybe == null { return Err(failure.DbError.Sql(message: "empty generated query")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let stepped = engine.step(connection, parsed, [])
  match stepped {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: _, cause: cause} => {
        return Err(cause)
      }
    },
    Ok(execution) => {
      var rows: List[Str] = []
      let attempt = try {
        for row in execution.cursor.rows {
          var key = ""
          for cell in row {
            if key != "" { key = key + "|" }
            key = key + value_key(cell)
          }
          rows += [key]
        }
        Ok(())
      }
      match attempt {
        Ok(_) => Ok(rows),
        Err(error) => Err(failure.DbError.Misuse(message: error.message))
      }
    }
  }
}

proc file_run_sql(db: file.Database, sql: Str) -> Result[StepView] {
  let maybe = parser.parse_next(sql, lim())?
  if maybe == null { return Err(failure.DbError.Sql(message: "empty file query")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, [])
  match call.result {
    Err(error) => Err(error),
    Ok(ready) => Ok(StepView(database: call.database, rows: ready.rows))
  }
}

proc make_wal_template(dir: Path, page_size: Int, rows: Int) -> Result[Template] {
  let pth = dir / f"wal_template_{page_size}_{rows}.db"
  clean_database_files(pth)
  {
    let db = sqlite.open(pth)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB)")?
    var index = 1
    while index <= rows {
      let blob = pattern_bytes(24, index + page_size)?
      let text = f"init-{index}-" + "abcdefghij".repeat(2)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [index, text, blob])?
      index += 1
    }
    let _ = db.query("PRAGMA journal_mode=WAL")?
    db.close()?
  }
  let data = pth.read_bytes()?
  let decoded = header.decode(data[..100])?
  if decoded.read_version != 2 or decoded.write_version != 2 {
    return Err(failure.DbError.Misuse(message: "SQLite WAL template header is not version 2"))
  }
  if decoded.page_size != page_size {
    return Err(failure.DbError.Misuse(message: f"SQLite WAL template page size {decoded.page_size} is not {page_size}"))
  }
  clean_database_files(pth)
  Ok(Template(page_size: page_size, data: data))
}

pure template_for(templates: List[Template], page_size: Int) -> Template {
  for item in templates {
    if item.page_size == page_size { return item }
  }
  templates[0]
}

proc snapshot_from_image(data: Bytes, page_size: Int) -> Result[cpage.Snapshot] {
  if data.len() < 100 { return Err(failure.DbError.Corrupt(page: 1, message: "database image is shorter than its header")) }
  let decoded = header.decode(data[..100])?
  if data.len() % page_size != 0 or data.len() < page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: "database image length is not a whole number of pages"))
  }
  let pages = data.len() / page_size
  var overlay: Map[Bytes] = {}
  var index = 1
  while index <= pages {
    let start = (index - 1) * page_size
    overlay[f"{index}"] = data[start..start + page_size]
    index += 1
  }
  Ok(cpage.Snapshot(path: null, base: cpage.Generation(change_counter: decoded.change_counter, page_count: pages, wal_salt: null, wal_frame: 0), format: cpage.PageFormat(page_size: decoded.page_size, usable_size: decoded.usable_size), page_count: pages, overlay: overlay, frames: {}, wal_path: null))
}

proc overlay_image(snapshot: cpage.Snapshot) -> Result[Bytes] {
  let page_size = snapshot.format.page_size
  var parts: List[Bytes] = []
  var number = 1
  while number <= snapshot.page_count {
    match snapshot.overlay.get(f"{number}") {
      Ok(image) => {
        if image.len() != page_size {
          return Err(failure.DbError.Corrupt(page: number, message: f"overlay page {number} has {image.len()} bytes, expected {page_size}"))
        }
        parts += [image]
      },
      Err(_) => return Err(failure.DbError.Corrupt(page: number, message: "snapshot overlay is missing a page"))
    }
    number += 1
  }
  Ok(bytes.concat(parts))
}

proc engine_connection(template: Template, sync: transaction.SyncLevel) -> Result[conn.Connection] {
  let snapshot = snapshot_from_image(template.data, template.page_size)?
  let schema = catalog.load(snapshot, lim())?
  Ok(conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: schema, state: transaction.AutoCommit, journal: transaction.WalJournal, sync: sync, limits: lim(), foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: []))
}

proc delta_snapshot(snapshot: cpage.Snapshot, base: cpage.Snapshot) -> Result[cpage.Snapshot] {
  var delta: Map[Bytes] = {}
  for {key: key, value: image} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value,
      Err(_) => { return Err(failure.DbError.Misuse(message: f"overlay page key {key} is not a decimal page number")) }
    }
    if number > snapshot.page_count {
      return Err(failure.DbError.Misuse(message: f"page {number} is outside 1..{snapshot.page_count}"))
    }
    var changed = true
    match base.overlay.get(key) {
      Ok(previous) => if previous == image { changed = false },
      Err(_) => {}
    }
    if changed { delta[key] = image }
  }
  Ok(cpage.Snapshot(path: snapshot.path, base: base.base, format: snapshot.format, page_count: snapshot.page_count, overlay: delta, frames: {}, wal_path: null))
}

pure same_overlay(left: Map[Bytes], right: Map[Bytes]) -> Bool {
  if left.len() != right.len() { return false }
  for {key: key, value: data} in left {
    match right.get(key) {
      Ok(other) => if data != other { return false },
      Err(_) => { return false }
    }
  }
  true
}

pure snapshot_changed(before: cpage.Snapshot, after: cpage.Snapshot) -> Bool {
  if before.page_count != after.page_count { return true }
  if before.base.change_counter != after.base.change_counter or before.base.page_count != after.base.page_count { return true }
  !same_overlay(before.overlay, after.overlay)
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
  var parts: List[Bytes] = []
  var number = 1
  while number <= page_count {
    let key = f"{number}"
    if key in frames {
      parts += [frames[key]]
    } else {
      let start = (number - 1) * page_size
      if start + page_size > db_bytes.len() {
        return Ok(ImageBytes(ok: false, data: bytes.from_text("")))
      }
      parts += [db_bytes[start..start + page_size]]
    }
    number += 1
  }
  Ok(ImageBytes(ok: true, data: bytes.concat(parts)))
}

proc tamper_byte(data: Bytes) -> Result[Bytes] {
  if data.len() == 0 { return Ok(bytes.from_text("x")) }
  let first = data.byte_at(0) ?? 0
  let changed = if first == 255 { 0 } else { first + 1 }
  var values: List[Int] = [changed]
  var index = 1
  while index < data.len() {
    values += [data.byte_at(index) ?? 0]
    index += 1
  }
  bytes.from_ints(values)
}

pure corrupt_rows(rows: List[Str]) -> List[Str] {
  rows + ["injected-wrong-expectation"]
}

proc row_mismatch_text(expected: List[Str], actual: List[Str]) -> Str {
  if expected.len() != actual.len() {
    return f"row count expected={expected.len()} actual={actual.len()}"
  }
  var index = 0
  while index < expected.len() {
    if expected[index] != actual[index] {
      return f"row {index} expected={expected[index]} actual={actual[index]}"
    }
    index += 1
  }
  ""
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

proc sim_read_file(ops: model.Ops, store_in: model.Store, path: Path) -> Result[SimFileCall, model.IoError] {
  let opened = ops.open(store_in, path, model.OpenOptions(writable: false))
  match opened.result {
    Err(error) => match error {
      model.IoError.NotFound {..} => Ok(SimFileCall(store: opened.store, data: null)),
      else => Err(error),
    },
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

proc sim_data(ops: model.Ops, store_in: model.Store, path: Path) -> Result[Bytes] {
  let call = sim_read_file(ops, store_in, path)?
  Ok(call.data ?? bytes.from_text(""))
}

proc store_crashed(store: model.Store) -> Bool {
  var crashed = false
  for entry in model.trace(store) {
    if entry.outcome == model.OutcomeCrashBefore or entry.outcome == model.OutcomeCrashAfter {
      crashed = true
    }
    if entry.operation == model.OpRecover and entry.outcome == model.OutcomeOk {
      crashed = false
    }
  }
  crashed
}

proc crash_step_of(store: model.Store) -> Int {
  var found = 0
  for entry in model.trace(store) {
    if (entry.outcome == model.OutcomeCrashBefore or entry.outcome == model.OutcomeCrashAfter) and entry.step > found {
      found = entry.step
    }
  }
  found
}

proc trace_steps_between(store: model.Store, start_step: Int, end_step: Int) -> List[Int] {
  var steps: List[Int] = []
  for entry in model.trace(store) {
    if entry.step >= start_step and entry.step <= end_step {
      steps += [entry.step]
    }
  }
  steps
}

pure with_store(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

proc crash_outcome(state: lock.State, start_step: Int) -> ActionOutcome {
  ActionOutcome(state: state, crashed: true, ok: false, error: "", start_step: start_step, end_step: model.trace(state.store).len(), max_frame: 0, salt: b"", busy: false, log: 0)
}

proc error_outcome(state: lock.State, start_step: Int, message: Str) -> ActionOutcome {
  ActionOutcome(state: state, crashed: false, ok: false, error: message, start_step: start_step, end_step: model.trace(state.store).len(), max_frame: 0, salt: b"", busy: false, log: 0)
}

proc success_outcome(state: lock.State, start_step: Int, max_frame: Int, salt: Bytes, busy: Bool, log: Int) -> ActionOutcome {
  ActionOutcome(state: state, crashed: false, ok: true, error: "", start_step: start_step, end_step: model.trace(state.store).len(), max_frame: max_frame, salt: salt, busy: busy, log: log)
}

proc wal_commit_action(ops: model.Ops, state_in: lock.State, delta: cpage.Snapshot, sync: transaction.SyncLevel, salt: Bytes) -> ActionOutcome {
  var state = state_in
  let start_step = model.trace(state.store).len() + 1
  let shared = lock.lock(ops, state, transaction.Shared)
  state = shared.state
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match shared.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let wal_call = ops.open(state.store, p"wal.db-wal", model.OpenOptions(writable: true, create: true))
  state = with_store(state, wal_call.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  let wal_handle = match wal_call.result {
    Ok(value) => value,
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) }
  }
  let shm_call = ops.open(state.store, p"wal.db-shm", model.OpenOptions(writable: true, create: true))
  state = with_store(state, shm_call.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  let shm_handle = match shm_call.result {
    Ok(value) => value,
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) }
  }
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, p"wal.db-wal", lim(), 0)
  var wal = opened.wal
  state = with_store(state, wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match opened.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let committed = wal_write.commit(ops, wal, delta, lim(), sync, 0, salt, 0)
  wal = committed.wal
  state = with_store(state, wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  var max_frame = 0
  var out_salt = b""
  match committed.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(outcome) => {
      max_frame = outcome.header.max_frame
      out_salt = outcome.header.salt
    }
  }
  let closed = wal_write.close_wal(ops, wal)
  state = with_store(state, closed.wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let closed_shm = ops.close(state.store, shm_handle)
  state = with_store(state, closed_shm.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed_shm.result {
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) },
    Ok(_) => {}
  }
  let closed_wal = ops.close(state.store, wal_handle)
  state = with_store(state, closed_wal.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed_wal.result {
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) },
    Ok(_) => {}
  }
  let unlocked = lock.unlock(ops, state, transaction.Unlocked)
  state = unlocked.state
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match unlocked.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  success_outcome(state, start_step, max_frame, out_salt, false, 0)
}

proc wal_checkpoint_action(ops: model.Ops, state_in: lock.State, mode_name: Str, sync: transaction.SyncLevel, salt: Bytes) -> ActionOutcome {
  var state = state_in
  let start_step = model.trace(state.store).len() + 1
  let shared = lock.lock(ops, state, transaction.Shared)
  state = shared.state
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match shared.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let wal_call = ops.open(state.store, p"wal.db-wal", model.OpenOptions(writable: true, create: true))
  state = with_store(state, wal_call.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  let wal_handle = match wal_call.result {
    Ok(value) => value,
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) }
  }
  let shm_call = ops.open(state.store, p"wal.db-shm", model.OpenOptions(writable: true, create: true))
  state = with_store(state, shm_call.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  let shm_handle = match shm_call.result {
    Ok(value) => value,
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) }
  }
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, p"wal.db-wal", lim(), 0)
  var wal = opened.wal
  state = with_store(state, wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match opened.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let call = wal_write.checkpoint(ops, wal, checkpoint_enum(mode_name), lim(), sync, salt, 0)
  wal = call.wal
  state = with_store(state, wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  var busy = false
  var log_frames = 0
  match call.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(outcome) => {
      busy = outcome.busy
      log_frames = outcome.log
    }
  }
  let closed = wal_write.close_wal(ops, wal)
  state = with_store(state, closed.wal.state.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  let closed_shm = ops.close(state.store, shm_handle)
  state = with_store(state, closed_shm.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed_shm.result {
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) },
    Ok(_) => {}
  }
  let closed_wal = ops.close(state.store, wal_handle)
  state = with_store(state, closed_wal.store)
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match closed_wal.result {
    Err(error) => { return error_outcome(state, start_step, io_error_text(error)) },
    Ok(_) => {}
  }
  let unlocked = lock.unlock(ops, state, transaction.Unlocked)
  state = unlocked.state
  if store_crashed(state.store) { return crash_outcome(state, start_step) }
  match unlocked.result {
    Err(error) => { return error_outcome(state, start_step, db_error_text(error)) },
    Ok(_) => {}
  }
  success_outcome(state, start_step, 0, b"", busy, log_frames)
}

proc run_timeline(template: Template, txs: List[TxSpec], checkpoints: List[CheckpointSpec], plan: model.Plan, sync: transaction.SyncLevel, seed: Int) -> Result[TimelineResult] {
  let ops = model.operations()
  let base_store = store_with_files([FileSpec(path: p"wal.db", data: template.data)], plan)?
  let opened = ops.open(base_store, p"wal.db", model.OpenOptions(writable: true))
  let db_handle = match opened.result {
    Ok(value) => value,
    Err(error) => { return Err(failure.DbError.Misuse(message: "setup open failed: " + io_error_text(error))) }
  }
  var state = lock.State(store: opened.store, handle: db_handle, level: transaction.Unlocked)
  var connection = engine_connection(template, sync)?
  let initial_rows = engine_rows_keys(connection, "SELECT id, v, b FROM t ORDER BY id")?
  let initial_image = overlay_image(connection.snapshot)?
  var ack_rows = initial_rows
  var ack_image = initial_image
  var pending_rows: List[Str]? = null
  var pending_image: Bytes? = null
  var ack_count = 0
  var ranges: List[ActionRange] = []
  var unexpected = ""
  var crashed = false
  var crash_kind = ""
  var crash_mode = ""
  var stopped = false
  var commit_counter = 0
  var checkpoint_counter = 0
  var tx_index = 0
  while tx_index < txs.len() and !stopped {
    let tx = txs[tx_index]
    var stmt_index = 0
    while stmt_index < tx.statements.len() and !stopped {
      let item = tx.statements[stmt_index]
      let maybe = parser.parse_next(item.sql, lim())?
      if maybe == null {
        return Ok(TimelineResult(store: state.store, crashed: false, unexpected: "empty generated statement", ack_rows: ack_rows, ack_image: ack_image, pending_rows: pending_rows, pending_image: pending_image, ack_count: ack_count, crash_kind: crash_kind, crash_mode: crash_mode, crash_step: 0, ranges: ranges, final_generation: connection.snapshot.base, final_format: connection.snapshot.format, final_page_count: connection.snapshot.page_count))
      }
      let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
      var base_frame = connection.snapshot
      if connection.savepoints.len() > 0 {
        base_frame = connection.savepoints[0].snapshot
      }
      let stepped = engine.step(connection, parsed, item.params)
      match stepped {
        Err(failed) => match failed {
          engine.StatementFailure.Failed {connection: _, cause: cause} => {
            unexpected = "engine statement failed: " + item.sql + ": " + db_error_text(cause)
            stopped = true
          }
        },
        Ok(execution) => { connection = execution.connection }
      }
      if stopped { break }
      if connection.state == transaction.AutoCommit and snapshot_changed(base_frame, connection.snapshot) {
        let predicted_image = overlay_image(connection.snapshot)?
        let predicted_rows = engine_rows_keys(connection, "SELECT id, v, b FROM t ORDER BY id")?
        pending_image = predicted_image
        pending_rows = predicted_rows
        let delta = delta_snapshot(connection.snapshot, base_frame)?
        let salt = salt_from(seed + commit_counter * 17 + 1)?
        commit_counter += 1
        let outcome = wal_commit_action(ops, state, delta, sync, salt)
        state = outcome.state
        ranges += [ActionRange(kind: "commit", mode: "", start_step: outcome.start_step, end_step: outcome.end_step)]
        if outcome.crashed or store_crashed(state.store) {
          crashed = true
          crash_kind = "commit"
          crash_mode = ""
          let crash_step_value = crash_step_of(state.store)
          return Ok(TimelineResult(store: state.store, crashed: true, unexpected: "", ack_rows: ack_rows, ack_image: ack_image, pending_rows: pending_rows, pending_image: pending_image, ack_count: ack_count, crash_kind: crash_kind, crash_mode: crash_mode, crash_step: crash_step_value, ranges: ranges, final_generation: connection.snapshot.base, final_format: connection.snapshot.format, final_page_count: connection.snapshot.page_count))
        }
        if !outcome.ok {
          unexpected = "commit failed: " + outcome.error
          stopped = true
        } else {
          ack_rows = predicted_rows
          ack_image = predicted_image
          ack_count += 1
          pending_rows = null
          pending_image = null
          let page_one = match connection.snapshot.overlay.get("1") {
            Ok(value) => value,
            Err(_) => { unexpected = "committed snapshot has no page 1"; stopped = true; b"" }
          }
          if !stopped {
            let decoded = header.decode(page_one[..100])?
            var salt_value: Bytes? = null
            if outcome.max_frame > 0 { salt_value = outcome.salt }
            var committed_snapshot = connection.snapshot
            committed_snapshot.base = cpage.Generation(change_counter: decoded.change_counter, page_count: connection.snapshot.page_count, wal_salt: salt_value, wal_frame: outcome.max_frame)
            connection.snapshot = committed_snapshot
          }
        }
      }
      stmt_index += 1
    }
    if !stopped {
      var cp_index = 0
      while cp_index < checkpoints.len() and !stopped {
        let cp = checkpoints[cp_index]
        if cp.after_tx == tx_index {
          let cp_salt = salt_from(seed + 500 + checkpoint_counter * 13)?
          checkpoint_counter += 1
          let outcome = wal_checkpoint_action(ops, state, cp.mode, sync, cp_salt)
          state = outcome.state
          ranges += [ActionRange(kind: "checkpoint", mode: cp.mode, start_step: outcome.start_step, end_step: outcome.end_step)]
          if outcome.crashed or store_crashed(state.store) {
            crashed = true
            crash_kind = "checkpoint"
            crash_mode = cp.mode
            let crash_step_value = crash_step_of(state.store)
            return Ok(TimelineResult(store: state.store, crashed: true, unexpected: "", ack_rows: ack_rows, ack_image: ack_image, pending_rows: pending_rows, pending_image: pending_image, ack_count: ack_count, crash_kind: crash_kind, crash_mode: crash_mode, crash_step: crash_step_value, ranges: ranges, final_generation: connection.snapshot.base, final_format: connection.snapshot.format, final_page_count: connection.snapshot.page_count))
          }
          if !outcome.ok {
            unexpected = "checkpoint " + cp.mode + " failed: " + outcome.error
            stopped = true
          } else if cp.mode == "truncate" and !outcome.busy {
            var truncated_snapshot = connection.snapshot
            let current = truncated_snapshot.base
            truncated_snapshot.base = cpage.Generation(change_counter: current.change_counter, page_count: truncated_snapshot.page_count, wal_salt: null, wal_frame: 0)
            connection.snapshot = truncated_snapshot
          }
        }
        cp_index += 1
      }
    }
    tx_index += 1
  }
  Ok(TimelineResult(store: state.store, crashed: crashed, unexpected: unexpected, ack_rows: ack_rows, ack_image: ack_image, pending_rows: pending_rows, pending_image: pending_image, ack_count: ack_count, crash_kind: crash_kind, crash_mode: crash_mode, crash_step: crash_step_of(state.store), ranges: ranges, final_generation: connection.snapshot.base, final_format: connection.snapshot.format, final_page_count: connection.snapshot.page_count))
}

proc build_recovery_fixture(template: Template, txs: List[TxSpec], plan: model.Plan, sync: transaction.SyncLevel, seed: Int) -> Result[RecoveryFixture] {
  let timeline = run_timeline(template, txs, [], plan, sync, seed)?
  if timeline.unexpected != "" {
    return Err(failure.DbError.Misuse(message: "recovery fixture baseline failed: " + timeline.unexpected))
  }
  if timeline.crashed {
    return Err(failure.DbError.Misuse(message: "recovery fixture baseline crashed without injections"))
  }
  let ops = model.operations()
  let db_bytes = sim_data(ops, timeline.store, p"wal.db")?
  let wal_bytes = sim_data(ops, timeline.store, p"wal.db-wal")?
  let shm_bytes = sim_data(ops, timeline.store, p"wal.db-shm")?
  if wal_bytes.len() <= wal_format.WAL_HEADER_SIZE {
    return Err(failure.DbError.Misuse(message: "recovery fixture has no committed WAL frames"))
  }
  Ok(RecoveryFixture(db_bytes: db_bytes, wal_bytes: wal_bytes, shm_bytes: shm_bytes, expected_image: timeline.ack_image, expected_rows: timeline.ack_rows, base_generation: timeline.final_generation, format: timeline.final_format, page_count: timeline.final_page_count))
}

proc recovery_dirty(seed: Int) -> Bool {
  seed % 2 == 0
}

proc run_recovery_action(fixture: RecoveryFixture, plan: model.Plan, sync: transaction.SyncLevel, dirty_shm: Bool) -> Result[RecoveryResult] {
  let ops = model.operations()
  var files: List[FileSpec] = [
    FileSpec(path: p"wal.db", data: fixture.db_bytes),
    FileSpec(path: p"wal.db-wal", data: fixture.wal_bytes),
  ]
  if dirty_shm {
    var dirty = fixture.shm_bytes
    if dirty.len() >= 16 {
      dirty = bytes.concat([bytes.from_ints([7, 6, 5, 4, 3, 2, 1, 0])?, dirty[8..]])
    } else {
      dirty = bytes.from_ints([7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 3, 4, 5, 6, 7, 8])?
    }
    files += [FileSpec(path: p"wal.db-shm", data: dirty)]
  }
  let setup = store_with_files(files, plan)?
  let start_step = model.trace(setup).len() + 1
  let opened = ops.open(setup, p"wal.db", model.OpenOptions(writable: true))
  if store_crashed(opened.store) {
    return Ok(RecoveryResult(store: opened.store, crashed: true, unexpected: "", start_step: start_step, end_step: model.trace(opened.store).len()))
  }
  let db_handle = match opened.result {
    Ok(value) => value,
    Err(error) => { return Ok(RecoveryResult(store: opened.store, crashed: false, unexpected: "recovery open failed: " + io_error_text(error), start_step: start_step, end_step: model.trace(opened.store).len())) }
  }
  let state = lock.State(store: opened.store, handle: db_handle, level: transaction.Unlocked)
  let empty_snapshot = cpage.Snapshot(path: null, base: fixture.base_generation, format: fixture.format, page_count: fixture.page_count, overlay: {}, frames: {}, wal_path: null)
  let outcome = wal_commit_action(ops, state, empty_snapshot, sync, salt_from(3)?)
  let end_step = model.trace(outcome.state.store).len()
  if outcome.crashed or store_crashed(outcome.state.store) {
    return Ok(RecoveryResult(store: outcome.state.store, crashed: true, unexpected: "", start_step: start_step, end_step: end_step))
  }
  if !outcome.ok {
    return Ok(RecoveryResult(store: outcome.state.store, crashed: false, unexpected: "recovery commit failed: " + outcome.error, start_step: start_step, end_step: end_step))
  }
  Ok(RecoveryResult(store: outcome.state.store, crashed: false, unexpected: "", start_step: start_step, end_step: end_step))
}

proc read_sqlite_rows_file(path: Path) -> Result[RowInfo] {
  let db = sqlite.open(path, mode: .ReadWrite, busy_timeout: 0ms)?
  let integrity = sqlite_integrity(db)?
  let rows = sqlite_rows_keys(db, "SELECT id, v, b FROM t ORDER BY id")?
  db.close()?
  Ok(RowInfo(count: rows.len(), sum: 0, integrity: integrity, rows: rows))
}

proc file_validation(path: Path) -> Result[EngineCheck] {
  let db = file.open(path, conn.OpenReadWrite, lim())?
  let rows_query = file_run_sql(db, "SELECT id, v, b FROM t ORDER BY id")
  var current = match rows_query {
    Ok(step) => step.database,
    Err(error) => {
      let _ = file.close(db)
      return Err(error)
    }
  }
  var rows_keys: List[Str] = []
  let rows_ok = match rows_query {
    Ok(step) => {
      for row in step.rows {
        var key = ""
        for cell in row {
          if key != "" { key = key + "|" }
          key = key + value_key(cell)
        }
        rows_keys += [key]
      }
      true
    },
    Err(_) => false
  }
  let integrity_query = file_run_sql(current, "PRAGMA integrity_check")
  var integrity = "query_error"
  let integrity_ok = match integrity_query {
    Ok(step) => {
      current = step.database
      if step.rows.len() == 1 and step.rows[0].len() == 1 {
        integrity = value_key(step.rows[0][0])
        true
      } else {
        false
      }
    },
    Err(_) => false
  }
  let closed = file.close(current)
  match closed {
    Err(error) => return Err(error),
    Ok(_) => {}
  }
  if !rows_ok or !integrity_ok {
    return Err(failure.DbError.Misuse(message: "engine file validation query failed"))
  }
  Ok(EngineCheck(integrity: integrity, rows: rows_keys))
}

proc write_artifacts(dir: Path, name: Str, db_bytes: Bytes, wal_bytes: Bytes) -> Result[Path] {
  let path = dir / (name + ".db")
  clean_database_files(path)
  path.write(db_bytes)?
  if wal_bytes.len() > 0 {
    sidecar_path(path, "-wal").write(wal_bytes)?
  }
  Ok(path)
}

proc verify_recovered(dir: Path, page_size: Int, db_bytes: Bytes, wal_bytes: Bytes, ack_image: Bytes, ack_rows: List[Str], pending_image: Bytes?, pending_rows: List[Str]?, corrupt_row_expectation: Bool, corrupt_byte_expectation: Bool, source: Scenario, crash_step_in: Int) -> Result[TrialOutcome] {
  var compared = 0
  var details: List[Str] = []
  let image = effective_image(db_bytes, wal_bytes, page_size)?
  if !image.ok {
    return Ok(TrialOutcome(ok: false, kind: "image_error", reason: "recovered WAL/database image is missing pages", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  let expected_ack_image = if corrupt_byte_expectation { tamper_byte(ack_image)? } else { ack_image }
  let expected_ack_rows = if corrupt_row_expectation { corrupt_rows(ack_rows) } else { ack_rows }
  var matched = ""
  var expected_rows = expected_ack_rows
  if image.data == expected_ack_image {
    matched = "ack"
  } else if pending_image != null and pending_rows != null {
    let pimage = pending_image ?? ack_image
    let prows = pending_rows ?? ack_rows
    let expected_pending_image = if corrupt_byte_expectation { tamper_byte(pimage)? } else { pimage }
    if image.data == expected_pending_image {
      matched = "pending"
      expected_rows = if corrupt_row_expectation { corrupt_rows(prows) } else { prows }
    }
  }
  if matched == "" {
    details += [f"recovered_image={image.data.len()} ack_image={ack_image.len()} pending={pending_image != null}"]
    return Ok(TrialOutcome(ok: false, kind: "bytes_mismatch", reason: "recovered logical image matches neither the last acknowledged commit nor an allowed pending commit", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  let eng_path = write_artifacts(dir, "recovered_engine", db_bytes, wal_bytes)?
  let eng_check = match try { file_validation(eng_path)? } {
    Ok(value) => value,
    Err(error) => {
      details += ["engine_file_open_error=" + error.message]
      return Ok(TrialOutcome(ok: false, kind: "engine_file_error", reason: "engine file API could not read recovered WAL database", crash_step: crash_step_in, compared: compared, details: details, source: source))
    }
  }
  let ok_text = value_key(value.SqlText(bytes.from_text("ok")))
  if eng_check.integrity != ok_text {
    details += ["engine_integrity=" + eng_check.integrity]
    return Ok(TrialOutcome(ok: false, kind: "integrity_failure", reason: "engine integrity_check after WAL recovery is not ok", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  let eng_diff = row_mismatch_text(expected_rows, eng_check.rows)
  if eng_diff != "" {
    details += ["engine_rows: " + eng_diff]
    return Ok(TrialOutcome(ok: false, kind: "rows_mismatch", reason: "engine rows after WAL recovery differ from the expected commit", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  let sql_path = write_artifacts(dir, "recovered_sqlite", db_bytes, wal_bytes)?
  let sql_info = match try { read_sqlite_rows_file(sql_path)? } {
    Ok(value) => value,
    Err(error) => {
      details += ["sqlite_error=" + error.message]
      return Ok(TrialOutcome(ok: false, kind: "sqlite_error", reason: "SQLite could not read recovered WAL database", crash_step: crash_step_in, compared: compared, details: details, source: source))
    }
  }
  if sql_info.integrity != "ok" {
    details += ["sqlite_integrity=" + sql_info.integrity]
    return Ok(TrialOutcome(ok: false, kind: "integrity_failure", reason: "SQLite integrity_check after WAL recovery is not ok", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  let sql_diff = row_mismatch_text(expected_rows, sql_info.rows)
  if sql_diff != "" {
    details += ["sqlite_rows: " + sql_diff]
    return Ok(TrialOutcome(ok: false, kind: "rows_mismatch", reason: "SQLite rows after WAL recovery differ from the expected commit", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  let cross_diff = row_mismatch_text(sql_info.rows, eng_check.rows)
  if cross_diff != "" {
    details += ["engine_vs_sqlite: " + cross_diff]
    return Ok(TrialOutcome(ok: false, kind: "rows_mismatch", reason: "engine and SQLite disagree on recovered WAL rows", crash_step: crash_step_in, compared: compared, details: details, source: source))
  }
  compared += 1
  Ok(TrialOutcome(ok: true, kind: matched, reason: "", crash_step: crash_step_in, compared: compared, details: details, source: source))
}


proc failure_trial(source: Scenario, kind: Str, reason: Str, crash_step: Int, compared: Int, details: List[Str]) -> TrialOutcome {
  TrialOutcome(ok: false, kind: kind, reason: reason, crash_step: crash_step, compared: compared, details: details, source: source)
}

proc candidate_steps(store: model.Store, ranges: List[ActionRange], phase: Str, mode: Str) -> List[Int] {
  var steps: List[Int] = []
  for range in ranges {
    if range.kind == phase and (mode == "" or range.mode == mode) {
      steps += trace_steps_between(store, range.start_step, range.end_step)
    }
  }
  steps
}

proc evaluate_scenario(templates: List[Template], source: Scenario, corrupt_row: Bool, corrupt_byte: Bool, dir: Path) -> Result[TrialOutcome] {
  let template = template_for(templates, source.page_size)
  let sync = sync_level(source.sync_name)
  let baseline_plan = model.Plan(seed: source.seed, chaos: false, injections: [])
  if source.phase == "recovery" {
    let fixture_res = try { build_recovery_fixture(template, source.txs, baseline_plan, sync, source.seed)? }
    let fixture = match fixture_res {
      Ok(value) => value,
      Err(error) => { return Ok(failure_trial(source, "baseline_error", "recovery fixture failed: " + error.message, 0, 0, [])) }
    }
    let dirty = recovery_dirty(source.seed)
    let base_res = try { run_recovery_action(fixture, model.Plan(seed: source.seed, chaos: false, injections: []), sync, dirty)? }
    let base_run = match base_res {
      Ok(value) => value,
      Err(error) => { return Ok(failure_trial(source, "baseline_error", "recovery baseline failed: " + error.message, 0, 0, [])) }
    }
    if base_run.unexpected != "" { return Ok(failure_trial(source, "baseline_error", base_run.unexpected, 0, 0, [])) }
    if base_run.crashed { return Ok(failure_trial(source, "baseline_error", "recovery baseline crashed without injections", 0, 0, [])) }
    let steps = trace_steps_between(base_run.store, base_run.start_step, base_run.end_step)
    if steps.len() == 0 { return Ok(failure_trial(source, "invalid_no_steps", "recovery baseline performed no operations", 0, 0, [])) }
    let ordinal = if source.crash_ordinal < 0 { 0 } else if source.crash_ordinal >= steps.len() { steps.len() - 1 } else { source.crash_ordinal }
    let crash_step = steps[ordinal]
    let fault = if source.fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
    let crash_plan = model.Plan(seed: source.plan_seed, chaos: source.chaos, injections: [model.Injection(step: crash_step, fault: fault)])
    let crash_res = try { run_recovery_action(fixture, crash_plan, sync, dirty)? }
    let crash_run = match crash_res {
      Ok(value) => value,
      Err(error) => { return Ok(failure_trial(source, "run_error", "recovery crash run failed: " + error.message, crash_step, 0, [])) }
    }
    if crash_run.unexpected != "" { return Ok(failure_trial(source, "run_error", crash_run.unexpected, crash_step, 0, [])) }
    if !crash_run.crashed { return Ok(failure_trial(source, "no_crash", f"crash injection at step {crash_step} did not stop the store", crash_step, 0, [])) }
    let recovered = match model.crash(crash_run.store) {
      Ok(value) => value,
      Err(error) => { return Ok(failure_trial(source, "recovery_error", "model crash failed: " + io_error_text(error), crash_step, 0, [])) }
    }
    let ops = model.operations()
    let db_bytes = sim_data(ops, recovered, p"wal.db")?
    let wal_bytes = sim_data(ops, recovered, p"wal.db-wal")?
    let outcome = verify_recovered(dir, template.page_size, db_bytes, wal_bytes, fixture.expected_image, fixture.expected_rows, null, null, corrupt_row, corrupt_byte, source, crash_step)?
    return Ok(outcome)
  }
  let baseline_res = try { run_timeline(template, source.txs, source.checkpoints, baseline_plan, sync, source.seed)? }
  let baseline = match baseline_res {
    Ok(value) => value,
    Err(error) => { return Ok(failure_trial(source, "baseline_error", "baseline failed: " + error.message, 0, 0, [])) }
  }
  if baseline.unexpected != "" { return Ok(failure_trial(source, "baseline_error", baseline.unexpected, 0, 0, [])) }
  if baseline.crashed { return Ok(failure_trial(source, "baseline_error", "baseline crashed without injections", 0, 0, [])) }
  let mode_filter = if source.phase == "checkpoint" { source.checkpoint_mode } else { "" }
  let steps = candidate_steps(baseline.store, baseline.ranges, source.phase, mode_filter)
  if steps.len() == 0 { return Ok(failure_trial(source, "invalid_no_steps", "baseline performed no operations in the requested phase", 0, 0, [])) }
  let ordinal = if source.crash_ordinal < 0 { 0 } else if source.crash_ordinal >= steps.len() { steps.len() - 1 } else { source.crash_ordinal }
  let crash_step = steps[ordinal]
  let fault = if source.fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
  let fault_plan = model.Plan(seed: source.plan_seed, chaos: source.chaos, injections: [model.Injection(step: crash_step, fault: fault)])
  let faulted_res = try { run_timeline(template, source.txs, source.checkpoints, fault_plan, sync, source.seed)? }
  let faulted = match faulted_res {
    Ok(value) => value,
    Err(error) => { return Ok(failure_trial(source, "run_error", "crash run failed: " + error.message, crash_step, 0, [])) }
  }
  if faulted.unexpected != "" { return Ok(failure_trial(source, "run_error", faulted.unexpected, crash_step, 0, [])) }
  if !faulted.crashed { return Ok(failure_trial(source, "no_crash", f"crash injection at step {crash_step} did not stop the store", crash_step, 0, [])) }
  if faulted.crash_kind != source.phase {
    return Ok(failure_trial(source, "phase_mismatch", f"crash at step {crash_step} landed in {faulted.crash_kind}, expected {source.phase}", crash_step, 0, []))
  }
  if source.phase == "checkpoint" and source.checkpoint_mode != "" and faulted.crash_mode != source.checkpoint_mode {
    return Ok(failure_trial(source, "phase_mismatch", f"crash at step {crash_step} landed in checkpoint {faulted.crash_mode}, expected {source.checkpoint_mode}", crash_step, 0, []))
  }
  let recovered = match model.crash(faulted.store) {
    Ok(value) => value,
    Err(error) => { return Ok(failure_trial(source, "recovery_error", "model crash failed: " + io_error_text(error), crash_step, 0, [])) }
  }
  let ops = model.operations()
  let db_bytes = sim_data(ops, recovered, p"wal.db")?
  let wal_bytes = sim_data(ops, recovered, p"wal.db-wal")?
  let outcome = verify_recovered(dir, template.page_size, db_bytes, wal_bytes, faulted.ack_image, faulted.ack_rows, faulted.pending_image, faulted.pending_rows, corrupt_row, corrupt_byte, source, crash_step)?
  Ok(outcome)
}

proc generated_dml(state_in: Int, next_id_in: Int, page_size: Int, tag: Str) -> Result[DmlResult] {
  let op = next_draw(state_in, 10)
  var state = op.state
  var next_id = next_id_in
  var stmt = StmtSpec(sql: "DELETE FROM t WHERE id = ?", params: [value.SqlInt(1)])
  if op.value <= 4 {
    let id = next_id
    next_id += 1
    let blob_draw = next_draw(state, 6)
    state = blob_draw.state
    let lengths = if page_size == 4096 { [0, 64, 300, 600, 2200, 4400] } else { [0, 16, 64, 160, 300, 600] }
    let blob_len = lengths[blob_draw.value]
    let blob = pattern_bytes(blob_len, id)?
    let text = f"ins-{tag}-{id}-" + "abcdefghij".repeat(2)?
    stmt = StmtSpec(sql: "INSERT INTO t VALUES(?, ?, ?)", params: [value.SqlInt(id), value.SqlText(bytes.from_text(text)), value.SqlBlob(blob)])
  } else if op.value <= 8 {
    let pick = next_draw(state, INITIAL_ROWS)
    state = pick.state
    let blob_draw = next_draw(state, 5)
    state = blob_draw.state
    let lengths = if page_size == 4096 { [0, 128, 500, 2200, 4400] } else { [0, 32, 96, 160, 480] }
    let blob_len = lengths[blob_draw.value]
    let blob = pattern_bytes(blob_len, pick.value + 50)?
    let text = f"upd-{tag}-{pick.value}-" + "klmnopqrst".repeat(3)?
    stmt = StmtSpec(sql: "UPDATE t SET v = ?, b = ? WHERE id = ?", params: [value.SqlText(bytes.from_text(text)), value.SqlBlob(blob), value.SqlInt(pick.value + 1)])
  } else {
    let pick = next_draw(state, INITIAL_ROWS)
    state = pick.state
    stmt = StmtSpec(sql: "DELETE FROM t WHERE id = ?", params: [value.SqlInt(pick.value + 1)])
  }
  Ok(DmlResult(state: state, stmt: stmt, next_id: next_id))
}

proc generate_transactions(seed: Int, page_size: Int) -> Result[Generated] {
  let init = next_draw(seed, 2147483647)
  var state = init.state
  let count_draw = next_draw(state, 3)
  state = count_draw.state
  let tx_count = 5 + count_draw.value
  var txs: List[TxSpec] = []
  var next_id = 5000
  var tx_index = 0
  while tx_index < tx_count {
    let kind_draw = next_draw(state, 10)
    state = kind_draw.state
    var kind = kind_draw.value
    if tx_index < 2 and kind == 8 { kind = 3 }
    var statements: List[StmtSpec] = []
    if kind <= 1 {
      let dml = generated_dml(state, next_id, page_size, f"a{tx_index}")?
      state = dml.state
      next_id = dml.next_id
      statements += [dml.stmt]
    } else if kind == 8 {
      statements += [StmtSpec(sql: "BEGIN", params: [])]
      let dml = generated_dml(state, next_id, page_size, f"r{tx_index}")?
      state = dml.state
      next_id = dml.next_id
      statements += [dml.stmt]
      statements += [StmtSpec(sql: "ROLLBACK", params: [])]
    } else if kind == 9 {
      statements += [StmtSpec(sql: "BEGIN", params: [])]
      let first = generated_dml(state, next_id, page_size, f"s{tx_index}a")?
      state = first.state
      next_id = first.next_id
      statements += [first.stmt]
      statements += [StmtSpec(sql: "SAVEPOINT sp", params: [])]
      let second = generated_dml(state, next_id, page_size, f"s{tx_index}b")?
      state = second.state
      next_id = second.next_id
      statements += [second.stmt]
      let rollback_draw = next_draw(state, 2)
      state = rollback_draw.state
      if rollback_draw.value == 0 {
        statements += [StmtSpec(sql: "ROLLBACK TO sp", params: [])]
      }
      statements += [StmtSpec(sql: "RELEASE sp", params: [])]
      let third_draw = next_draw(state, 2)
      state = third_draw.state
      if third_draw.value == 0 {
        let third = generated_dml(state, next_id, page_size, f"s{tx_index}c")?
        state = third.state
        next_id = third.next_id
        statements += [third.stmt]
      }
      statements += [StmtSpec(sql: "COMMIT", params: [])]
    } else {
      statements += [StmtSpec(sql: "BEGIN", params: [])]
      let stmt_count_draw = next_draw(state, 3)
      state = stmt_count_draw.state
      let stmt_count = 1 + stmt_count_draw.value
      var s_index = 0
      while s_index < stmt_count {
        let dml = generated_dml(state, next_id, page_size, f"t{tx_index}_{s_index}")?
        state = dml.state
        next_id = dml.next_id
        statements += [dml.stmt]
        s_index += 1
      }
      statements += [StmtSpec(sql: "COMMIT", params: [])]
    }
    txs += [TxSpec(statements: statements)]
    tx_index += 1
  }
  Ok(Generated(state: state, txs: txs, next_id: next_id))
}

type TrialPick = {ordinal: Int, fault_name: Str, plan_seed: Int}

pure trial_pick(seed: Int, tag: Int) -> TrialPick {
  let first = next_draw(seed * 104729 + tag * 7919 + 13, 64)
  let second = next_draw(first.state, 2)
  let third = next_draw(second.state, 1000003)
  let fault_name = if second.value == 0 { "before" } else { "after" }
  TrialPick(ordinal: first.value, fault_name: fault_name, plan_seed: seed * 31 + tag * 17 + third.value)
}

pure is_structural(sql: Str) -> Bool {
  let text = sql.trim()
  text.starts_with("BEGIN") or text.starts_with("COMMIT") or text.starts_with("ROLLBACK") or text.starts_with("SAVEPOINT") or text.starts_with("RELEASE")
}

proc scenario_reproduces(templates: List[Template], candidate: Scenario, corrupt_rows_flag: Bool, corrupt_bytes_flag: Bool, dir: Path, original_kind: Str) -> Result[Bool] {
  let outcome = evaluate_scenario(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, dir)?
  if !outcome.ok and outcome.kind == original_kind {
    return Ok(true)
  }
  Ok(false)
}

pure trim_checkpoints_prefix(checkpoints: List[CheckpointSpec], length: Int) -> List[CheckpointSpec] {
  var kept: List[CheckpointSpec] = []
  for cp in checkpoints {
    if cp.after_tx < length { kept += [cp] }
  }
  kept
}

pure adjust_checkpoints_remove(checkpoints: List[CheckpointSpec], removed: Int) -> List[CheckpointSpec] {
  var kept: List[CheckpointSpec] = []
  for cp in checkpoints {
    if cp.after_tx < removed {
      kept += [cp]
    } else if cp.after_tx > removed {
      kept += [CheckpointSpec(after_tx: cp.after_tx - 1, mode: cp.mode)]
    }
  }
  kept
}

proc minimize_scenario(templates: List[Template], scenario: Scenario, corrupt_rows_flag: Bool, corrupt_bytes_flag: Bool, original_kind: Str, dir: Path) -> Result[Scenario] {
  var current = scenario
  var found_prefix = false
  var length = 1
  while length < current.txs.len() and !found_prefix {
    let candidate = {...current, txs: current.txs[..length], checkpoints: trim_checkpoints_prefix(current.checkpoints, length)}
    if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, dir, original_kind)? {
      current = candidate
      found_prefix = true
    } else {
      length += 1
    }
  }
  var removing = true
  while removing {
    removing = false
    var index = 0
    while index < current.txs.len() and !removing {
      if current.txs.len() > 1 {
        var remaining: List[TxSpec] = []
        var cursor = 0
        while cursor < current.txs.len() {
          if cursor != index { remaining += [current.txs[cursor]] }
          cursor += 1
        }
        let candidate = {...current, txs: remaining, checkpoints: adjust_checkpoints_remove(current.checkpoints, index)}
        if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, dir, original_kind)? {
          current = candidate
          removing = true
        }
      }
      index += 1
    }
  }
  var tx_index = 0
  while tx_index < current.txs.len() {
    var shrinking = true
    while shrinking {
      shrinking = false
      let tx = current.txs[tx_index]
      var stmt_index = 0
      while stmt_index < tx.statements.len() and !shrinking {
        let stmt = tx.statements[stmt_index]
        if !is_structural(stmt.sql) {
          var remaining: List[StmtSpec] = []
          var cursor = 0
          while cursor < tx.statements.len() {
            if cursor != stmt_index { remaining += [tx.statements[cursor]] }
            cursor += 1
          }
          var next_txs: List[TxSpec] = []
          var outer = 0
          while outer < current.txs.len() {
            if outer == tx_index {
              next_txs += [TxSpec(statements: remaining)]
            } else {
              next_txs += [current.txs[outer]]
            }
            outer += 1
          }
          let candidate = {...current, txs: next_txs}
          if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, dir, original_kind)? {
            current = candidate
            shrinking = true
          }
        }
        stmt_index += 1
      }
    }
    tx_index += 1
  }
  var lowered = true
  while lowered and current.crash_ordinal > 0 {
    lowered = false
    let candidate = {...current, crash_ordinal: current.crash_ordinal - 1}
    if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, dir, original_kind)? {
      current = candidate
      lowered = true
    }
  }
  Ok(current)
}

proc print_scenario_trace(scenario: Scenario, outcome: TrialOutcome) {
  print f"WAL CRASH CAMPAIGN FAILED seed={scenario.seed} kind={outcome.kind} reason={outcome.reason}"
  print f"smallest failing trace: seed={scenario.seed} plan_seed={scenario.plan_seed} page_size={scenario.page_size} sync={scenario.sync_name} chaos={scenario.chaos} phase={scenario.phase} checkpoint_mode={scenario.checkpoint_mode} fault={scenario.fault_name} crash_ordinal={scenario.crash_ordinal} crash_step={outcome.crash_step}"
  var tx_index = 0
  while tx_index < scenario.txs.len() {
    print f"  tx {tx_index}:"
    for stmt in scenario.txs[tx_index].statements {
      var psummary = ""
      for param in stmt.params {
        var item = ""
        match param {
          value.SqlNull => { item = "null" },
          value.SqlInt(number) => { item = f"int:{number}" },
          value.SqlReal(number) => { item = f"real:{number}" },
          value.SqlText(data) => { item = f"text_len:{data.len()}" },
          value.SqlBlob(data) => { item = f"blob_len:{data.len()}" }
        }
        if psummary != "" { psummary = psummary + "," }
        psummary = psummary + item
      }
      print f"    {stmt.sql} [{psummary}]"
    }
    tx_index += 1
  }
  for cp in scenario.checkpoints {
    print f"  checkpoint after_tx={cp.after_tx} mode={cp.mode}"
  }
  for detail in outcome.details {
    print f"  detail: {detail}"
  }
}

proc run_negative_control(templates: List[Template], dir: Path) -> Result[CampaignStats] {
  let tx0 = TxSpec(statements: [StmtSpec(sql: "INSERT INTO t VALUES(?, ?, ?)", params: [value.SqlInt(9000), value.SqlText(bytes.from_text("control")), value.SqlBlob(bytes.zero(16)?)])])
  let tx1 = TxSpec(statements: [StmtSpec(sql: "BEGIN", params: []), StmtSpec(sql: "UPDATE t SET v = ? WHERE id = ?", params: [value.SqlText(bytes.from_text("control-updated")), value.SqlInt(1)]), StmtSpec(sql: "COMMIT", params: [])])
  let tx2 = TxSpec(statements: [StmtSpec(sql: "BEGIN", params: []), StmtSpec(sql: "DELETE FROM t WHERE id = ?", params: [value.SqlInt(2)]), StmtSpec(sql: "COMMIT", params: [])])
  let scenario = Scenario(seed: 7, plan_seed: 7, page_size: 512, sync_name: "full", chaos: false, phase: "commit", checkpoint_mode: "", txs: [tx0, tx1, tx2], checkpoints: [], crash_ordinal: 0, fault_name: "after")
  let good = evaluate_scenario(templates, scenario, false, false, dir)?
  if !good.ok {
    return Err(failure.DbError.Misuse(message: "negative control honest scenario failed: " + good.kind + " " + good.reason))
  }
  let row_bad = evaluate_scenario(templates, scenario, true, false, dir)?
  if row_bad.ok or row_bad.kind != "rows_mismatch" {
    return Err(failure.DbError.Misuse(message: "injected wrong row expectation was not caught: " + row_bad.kind))
  }
  let byte_bad = evaluate_scenario(templates, scenario, false, true, dir)?
  if byte_bad.ok or byte_bad.kind != "bytes_mismatch" {
    return Err(failure.DbError.Misuse(message: "injected wrong byte expectation was not caught: " + byte_bad.kind))
  }
  let minimal = minimize_scenario(templates, scenario, true, false, "rows_mismatch", dir)?
  let minimal_outcome = evaluate_scenario(templates, minimal, true, false, dir)?
  if minimal_outcome.ok or minimal_outcome.kind != "rows_mismatch" {
    return Err(failure.DbError.Misuse(message: "minimized negative control trace does not reproduce"))
  }
  if minimal.txs.len() >= scenario.txs.len() {
    return Err(failure.DbError.Misuse(message: "negative control minimizer did not shrink the trace"))
  }
  print f"negative_control: wrong_row_expectation_caught=1 wrong_byte_expectation_caught=1 minimized_txs={minimal.txs.len()} original_txs={scenario.txs.len()}"
  Ok(CampaignStats(seeds: 0, trials: 0, comparisons: good.compared + row_bad.compared + byte_bad.compared + minimal_outcome.compared, negative_controls: 2, commit_trials: 0, checkpoint_trials: 0, recovery_trials: 0))
}

proc check_trial(templates: List[Template], scenario: Scenario, dir: Path, label: Str) -> Result[TrialOutcome] {
  let outcome = evaluate_scenario(templates, scenario, false, false, dir)?
  if !outcome.ok {
    let minimal = minimize_scenario(templates, scenario, false, false, outcome.kind, dir)?
    let min_outcome = evaluate_scenario(templates, minimal, false, false, dir)?
    print_scenario_trace(minimal, min_outcome)
    Err(failure.DbError.Misuse(message: f"WAL crash campaign failed at {label} seed={scenario.seed} kind={outcome.kind}"))
  } else {
    Ok(outcome)
  }
}

proc prepare_wal_kill_db(path: Path, page_size: Int, rows: Int) -> Result[Unit] {
  clean_database_files(path)
  {
    let db = sqlite.open(path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB)")?
    var index = 1
    while index <= rows {
      let blob = pattern_bytes(16, index)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [index, f"base-{index}", blob])?
      index += 1
    }
    let _ = db.query("PRAGMA journal_mode=WAL")?
    db.close()?
  }
  let _ = sidecar_path(path, "-wal").unlink()
  let _ = sidecar_path(path, "-shm").unlink()
  let _ = sidecar_path(path, "-journal").unlink()
  Ok(())
}

proc expected_base_rows(rows: Int) -> Result[List[Str]] {
  var keys: List[Str] = []
  var index = 1
  while index <= rows {
    let blob = pattern_bytes(16, index)?
    keys += [value_key(value.SqlInt(index)) + "|" + value_key(value.SqlText(bytes.from_text(f"base-{index}"))) + "|" + value_key(value.SqlBlob(blob))]
    index += 1
  }
  Ok(keys)
}

proc expected_big_rows(row_count: Int, payload_len: Int) -> Result[List[Str]] {
  let pad = "abcdefghij".repeat(payload_len / 10)?
  var keys: List[Str] = []
  var index = 0
  while index < row_count {
    let value_text = f"wal-{index}-" + pad
    keys += [value_key(value.SqlInt(1000 + index)) + "|" + value_key(value.SqlText(bytes.from_text(value_text))) + "|n"]
    index += 1
  }
  Ok(keys)
}

proc build_driver_wal_sql(row_count: Int, payload_len: Int) -> Result[Str] {
  let pad = "abcdefghij".repeat(payload_len / 10)?
  var tuples: List[Str] = []
  var index = 0
  while index < row_count {
    let value_text = f"wal-{index}-" + pad
    tuples += [f"({1000 + index}, '{value_text}', NULL)"]
    index += 1
  }
  Ok("BEGIN; INSERT INTO t VALUES " + tuples.join(", ") + "; COMMIT")
}

proc send_driver_line(handle: ProcessHandle, line: Str) -> Result[Unit] {
  let data = bytes.from_text(line + "\n")
  var offset = 0
  while offset < data.len() {
    let remaining = data.len() - offset
    let length = if remaining > 65536 { 65536 } else { remaining }
    let written = handle.write_stdin(data.slice(offset: offset, length: length))?
    if written <= 0 {
      return Err(failure.DbError.Io(operation: "driver stdin", message: "driver stdin accepted no bytes"))
    }
    offset += written
  }
  Ok(())
}

proc driver_read_until_end(handle: ProcessHandle) -> Result[Unit] {
  var going = true
  while going {
    let raw = handle.read_stdout_line(max_bytes: 1048576)?
    if raw == null {
      return Err(failure.DbError.Io(operation: "driver stdout", message: "driver closed output before end"))
    }
    let decoded = (raw ?? b"").utf8()
    match decoded {
      Err(_) => return Err(failure.DbError.Io(operation: "driver stdout", message: "driver output is not UTF-8")),
      Ok(line) => {
        if line == "end" { going = false } else if line.starts_with("err") {
          return Err(failure.DbError.Sql(message: "driver error: " + line))
        }
      }
    }
  }
  Ok(())
}

proc path_size(path: Path) -> Int {
  match fs.stat(path) {
    Ok(meta) => meta.size,
    Err(_) => 0
  }
}

proc kill_driver_wal_once(exe: Path, driver: Path, dir: Path, label: Str, row_count: Int, payload_len: Int) -> Result[KilledWal?] {
  let db_path = dir / f"{label}.db"
  clean_database_files(db_path)
  prepare_wal_kill_db(db_path, 512, 4)?
  let small_text = "ack-small"
  let small_key = value_key(value.SqlInt(900)) + "|" + value_key(value.SqlText(bytes.from_text(small_text))) + "|n"
  let base_rows = expected_base_rows(4)?
  let small_rows = base_rows + [small_key]
  let big_rows = expected_big_rows(row_count, payload_len)?
  let full_rows = small_rows + big_rows
  let command = process.command_argv(exe, [exe.display(), driver.display()])
  let child = process.spawn_duplex(command, 600s)?
  var reaped = false
  defer {
    if !reaped {
      let _ = process.kill(child.pid, signal: "KILL")
      let _ = wait child
    }
  }
  send_driver_line(child, f"open\tcr\t{bytes.from_text(db_path.display()).hex()}\trw")?
  driver_read_until_end(child)?
  send_driver_line(child, f"exec\tcr\t{bytes.from_text("PRAGMA wal_autocheckpoint = 0").hex()}")?
  driver_read_until_end(child)?
  send_driver_line(child, f"exec\tcr\t{bytes.from_text("INSERT INTO t VALUES(900, '" + small_text + "', NULL)").hex()}")?
  driver_read_until_end(child)?
  let wal_path = sidecar_path(db_path, "-wal")
  if !(wal_path.exists() ?? false) {
    let _ = process.kill(child.pid, signal: "KILL")
    let _ = wait child
    reaped = true
    fail f"{label}: driver did not create a WAL before the kill"
  }
  let baseline_wal = wal_path.read_bytes()?
  let baseline_scan = wal_format.recover(baseline_wal)?
  let baseline_frames = baseline_scan.last_commit_frame
  if baseline_frames <= 0 {
    let _ = process.kill(child.pid, signal: "KILL")
    let _ = wait child
    reaped = true
    fail f"{label}: acknowledged small commit left no WAL commit frame"
  }
  let baseline_size = baseline_wal.len()
  let baseline_total = baseline_scan.frames.len()
  let big_sql = build_driver_wal_sql(row_count, payload_len)?
  send_driver_line(child, f"exec\tcr\t{bytes.from_text(big_sql).hex()}")?
  let threshold = baseline_size + 2 * (512 + 24)
  let started = time.monotonic()?
  var caught = false
  var expired = false
  while !caught and !expired {
    let now = time.monotonic()?
    if (now - started) / 1000000 > 120000 {
      expired = true
      break
    }
    if path_size(wal_path) >= threshold {
      caught = true
      break
    }
    time.sleep(1ms)?
  }
  process.kill(child.pid, signal: "KILL")?
  let waited = wait child
  reaped = true
  match waited {
    Err(error) => return Err(failure.DbError.Misuse(message: "driver wait failed: " + error.message)),
    Ok(status) => if status.ok { fail f"{label}: driver exited cleanly instead of being killed" }
  }
  if !caught or expired {
    return Ok(null)
  }
  let wal_bytes = wal_path.read_bytes()?
  let db_bytes = db_path.read_bytes()?
  let shm_path = sidecar_path(db_path, "-shm")
  var shm_bytes = b""
  if shm_path.exists() ?? false {
    shm_bytes = shm_path.read_bytes()?
  }
  let scan = wal_format.recover(wal_bytes)?
  let new_frames = scan.frames.len() - baseline_total
  if scan.last_commit_frame != baseline_frames or new_frames <= 0 {
    return Ok(null)
  }
  Ok(KilledWal(label: label, page_size: 512, db_bytes: db_bytes, wal_bytes: wal_bytes, shm_bytes: shm_bytes, baseline_frames: baseline_frames, last_commit_frame: scan.last_commit_frame, total_frames: scan.frames.len(), expected_small: small_rows, expected_full: full_rows, expected_rows: small_rows))
}

proc verify_killed_wal(dir: Path, killed: KilledWal, with_shm: Bool) -> Result[Int] {
  var compared = 0
  let tag = if with_shm { "with_shm" } else { "without_shm" }
  let eng_path = dir / f"killed_engine_{tag}.db"
  clean_database_files(eng_path)
  eng_path.write(killed.db_bytes)?
  sidecar_path(eng_path, "-wal").write(killed.wal_bytes)?
  if with_shm and killed.shm_bytes.len() > 0 {
    sidecar_path(eng_path, "-shm").write(killed.shm_bytes)?
  }
  let eng_attempt = try { file_validation(eng_path)? }
  let eng_check = match eng_attempt {
    Ok(value) => value,
    Err(error) => { fail f"killed WAL engine recovery failed ({tag}): {error.message}" }
  }
  let ok_text = value_key(value.SqlText(bytes.from_text("ok")))
  if eng_check.integrity != ok_text {
    fail f"killed WAL engine integrity_check is {eng_check.integrity} ({tag})"
  }
  compared += 1
  let eng_diff = row_mismatch_text(killed.expected_rows, eng_check.rows)
  if eng_diff != "" {
    fail f"killed WAL engine rows differ ({tag}): {eng_diff}"
  }
  compared += 1
  if eng_path.read_bytes()? != killed.db_bytes {
    fail f"killed WAL engine recovery changed the database bytes ({tag})"
  }
  if sidecar_path(eng_path, "-wal").read_bytes()? != killed.wal_bytes {
    fail f"killed WAL engine recovery changed the WAL bytes ({tag})"
  }
  compared += 2
  let sql_path = dir / f"killed_sqlite_{tag}.db"
  clean_database_files(sql_path)
  sql_path.write(killed.db_bytes)?
  sidecar_path(sql_path, "-wal").write(killed.wal_bytes)?
  if with_shm and killed.shm_bytes.len() > 0 {
    sidecar_path(sql_path, "-shm").write(killed.shm_bytes)?
  }
  let sql_info = match try { read_sqlite_rows_file(sql_path)? } {
    Ok(value) => value,
    Err(error) => { fail f"killed WAL SQLite recovery failed ({tag}): {error.message}" }
  }
  if sql_info.integrity != "ok" {
    fail f"killed WAL SQLite integrity_check is {sql_info.integrity} ({tag})"
  }
  compared += 1
  let sql_diff = row_mismatch_text(killed.expected_rows, sql_info.rows)
  if sql_diff != "" {
    fail f"killed WAL SQLite rows differ ({tag}): {sql_diff}"
  }
  compared += 1
  let cross_diff = row_mismatch_text(sql_info.rows, eng_check.rows)
  if cross_diff != "" {
    fail f"killed WAL engine and SQLite disagree ({tag}): {cross_diff}"
  }
  compared += 1
  Ok(compared)
}

proc run_sigkill_checks(exe: Path, script: Path, dir: Path) -> Result[KillStats] {
  let script_parent = script.parent() ?? p"."
  let tests_dir = script_parent.parent() ?? p"."
  let root = tests_dir.parent() ?? p"."
  let driver = root / DRIVER_ENTRY
  if !(driver.exists() ?? false) {
    fail f"driver entry is missing at {driver.display()}"
  }
  var stats = KillStats(comparisons: 0, processes_killed: 0, engine_driver_killed: 0, wal_uncommitted_frames: 0, sqlite_writer_killed: 0)
  var captured: KilledWal? = null
  var attempt = 0
  let row_counts = [60, 120, 200]
  while attempt < row_counts.len() and captured == null {
    let maybe = kill_driver_wal_once(exe, driver, dir, f"wal_driver_kill_{attempt}", row_counts[attempt], 700)?
    if maybe != null {
      captured = maybe
    }
    attempt += 1
  }
  if captured == null {
    fail "engine driver WAL kill did not capture uncommitted WAL frames"
  }
  let killed = captured ?? KilledWal(label: "wal_driver_kill", page_size: 512, db_bytes: b"", wal_bytes: b"", shm_bytes: b"", baseline_frames: 0, last_commit_frame: 0, total_frames: 0, expected_small: [], expected_full: [], expected_rows: [])
  stats.processes_killed += 1
  stats.engine_driver_killed += 1
  let uncommitted = killed.total_frames - killed.baseline_frames
  stats.wal_uncommitted_frames = uncommitted
  let without_shm = verify_killed_wal(dir, killed, false)?
  let with_shm = verify_killed_wal(dir, killed, true)?
  stats.comparisons = without_shm + with_shm
  print f"sigkill engine_driver_wal_killed=1 uncommitted_frames={uncommitted} committed_frames={killed.last_commit_frame} rows={killed.expected_rows.len()} comparisons={stats.comparisons} processes_killed={stats.processes_killed}"
  Ok(stats)
}

proc run_pending_control(templates: List[Template], dir: Path) -> Result[CampaignStats] {
  let tx = TxSpec(statements: [StmtSpec(sql: "INSERT INTO t VALUES(?, ?, ?)", params: [value.SqlInt(9100), value.SqlText(bytes.from_text("pending")), value.SqlBlob(bytes.zero(16)?)])])
  let baseline = run_timeline(template_for(templates, 512), [tx], [], model.Plan(seed: 77, chaos: false, injections: []), transaction.SyncFull, 77)?
  if baseline.unexpected != "" { return Err(failure.DbError.Misuse(message: "pending control baseline failed: " + baseline.unexpected)) }
  let steps = candidate_steps(baseline.store, baseline.ranges, "commit", "")
  var sync_indices: List[Int] = []
  var index = 0
  while index < steps.len() {
    let step = steps[index]
    for entry in model.trace(baseline.store) {
      if entry.step == step and entry.operation == model.OpSync {
        sync_indices += [index]
      }
    }
    index += 1
  }
  if sync_indices.len() == 0 {
    return Err(failure.DbError.Misuse(message: "pending control found no commit sync step"))
  }
  var stats = CampaignStats(seeds: 0, trials: 0, comparisons: 0, negative_controls: 0, commit_trials: 0, checkpoint_trials: 0, recovery_trials: 0)
  var pending = 0
  for sync_index in sync_indices {
    let scenario = Scenario(seed: 77, plan_seed: 77, page_size: 512, sync_name: "full", chaos: false, phase: "commit", checkpoint_mode: "", txs: [tx], checkpoints: [], crash_ordinal: sync_index, fault_name: "after")
    let outcome = evaluate_scenario(templates, scenario, false, false, dir)?
    if !outcome.ok {
      return Err(failure.DbError.Misuse(message: "pending control honest sync crash failed: " + outcome.kind + " " + outcome.reason))
    }
    stats.trials += 1
    stats.comparisons += outcome.compared
    if outcome.kind == "pending" { pending += 1 }
  }
  if pending == 0 {
    return Err(failure.DbError.Misuse(message: "pending control observed no complete pending commit after a WAL sync crash"))
  }
  print f"pending_control: sync_boundaries={sync_indices.len()} pending_recovered={pending} comparisons={stats.comparisons}"
  Ok(stats)
}

proc main(...argv: List[Str]) {
  let seed_text = env.get_or("WC_SEEDS", "")?
  var seeds = DEFAULT_SEEDS
  if seed_text != "" {
    match seed_text.parse_int() {
      Ok(value) => { seeds = value },
      Err(_) => {
        eprint f"wal_campaign: WC_SEEDS must be an integer: {seed_text}"
        exit 2
      },
    }
  }
  var arg_index = 0
  while arg_index < argv.len() {
    let item = argv[arg_index]
    if item == "--seeds" {
      if arg_index + 1 >= argv.len() {
        eprint "wal_campaign: --seeds needs a value"
        exit 2
      }
      match argv[arg_index + 1].parse_int() {
        Ok(value) => { seeds = value },
        Err(_) => {
          eprint f"wal_campaign: --seeds must be an integer: {argv[arg_index + 1]}"
          exit 2
        },
      }
      arg_index += 2
    } else if item.starts_with("--seeds=") {
      let value_text = item.byte_slice(offset: 8)
      match value_text.parse_int() {
        Ok(value) => { seeds = value },
        Err(_) => {
          eprint f"wal_campaign: --seeds must be an integer: {value_text}"
          exit 2
        },
      }
      arg_index += 1
    } else {
      eprint f"wal_campaign: unknown argument: {item}"
      exit 2
    }
  }
  if seeds < 1 or seeds > 64 {
    eprint f"wal_campaign: seeds must be between 1 and 64: {seeds}"
    exit 2
  }
  let base = p".work/tmp"
  base.mkdir() ?? { |_| () }
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let templates = [make_wal_template(dir, 512, INITIAL_ROWS)?, make_wal_template(dir, 4096, INITIAL_ROWS)?]
  var stats = CampaignStats(seeds: 0, trials: 0, comparisons: 0, negative_controls: 0, commit_trials: 0, checkpoint_trials: 0, recovery_trials: 0)
  let control = run_negative_control(templates, dir)?
  stats.comparisons += control.comparisons
  stats.negative_controls += control.negative_controls
  let pending_control = run_pending_control(templates, dir)?
  stats.comparisons += pending_control.comparisons
  var index = 0
  while index < seeds {
    let seed = 9101 + index
    let page_size = if seed % 2 == 0 { 4096 } else { 512 }
    let sync_name = if seed % 2 == 0 { "extra" } else { "full" }
    let chaos = seed % 2 == 0
    let generated = generate_transactions(seed, page_size)?
    let checkpoints = [
      CheckpointSpec(after_tx: 0, mode: "passive"),
      CheckpointSpec(after_tx: 1, mode: "full"),
      CheckpointSpec(after_tx: 2, mode: "restart"),
      CheckpointSpec(after_tx: 3, mode: "truncate"),
    ]
    let commit_pick = trial_pick(seed, 1)
    let commit_scenario = Scenario(seed: seed, plan_seed: commit_pick.plan_seed, page_size: page_size, sync_name: sync_name, chaos: chaos, phase: "commit", checkpoint_mode: "", txs: generated.txs, checkpoints: checkpoints, crash_ordinal: commit_pick.ordinal, fault_name: commit_pick.fault_name)
    let commit_outcome = check_trial(templates, commit_scenario, dir, "commit")?
    stats.trials += 1
    stats.commit_trials += 1
    stats.comparisons += commit_outcome.compared
    print f"seed={seed} page_size={page_size} sync={sync_name} chaos={chaos} phase=commit mode=- fault={commit_scenario.fault_name} crash_ordinal={commit_scenario.crash_ordinal} crash_step={commit_outcome.crash_step} state={commit_outcome.kind} comparisons={commit_outcome.compared}"
    var mode_index = 0
    while mode_index < CHECKPOINT_MODES.len() {
      let mode = CHECKPOINT_MODES[mode_index]
      let cp_pick = trial_pick(seed, 10 + mode_index)
      let cp_scenario = Scenario(seed: seed, plan_seed: cp_pick.plan_seed, page_size: page_size, sync_name: sync_name, chaos: chaos, phase: "checkpoint", checkpoint_mode: mode, txs: generated.txs, checkpoints: checkpoints, crash_ordinal: cp_pick.ordinal, fault_name: cp_pick.fault_name)
      let cp_outcome = check_trial(templates, cp_scenario, dir, "checkpoint_" + mode)?
      stats.trials += 1
      stats.checkpoint_trials += 1
      stats.comparisons += cp_outcome.compared
      print f"seed={seed} page_size={page_size} sync={sync_name} chaos={chaos} phase=checkpoint mode={mode} fault={cp_scenario.fault_name} crash_ordinal={cp_scenario.crash_ordinal} crash_step={cp_outcome.crash_step} state={cp_outcome.kind} comparisons={cp_outcome.compared}"
      mode_index += 1
    }
    let recovery_pick = trial_pick(seed, 30)
    let recovery_scenario = Scenario(seed: seed, plan_seed: recovery_pick.plan_seed, page_size: page_size, sync_name: sync_name, chaos: chaos, phase: "recovery", checkpoint_mode: "", txs: generated.txs, checkpoints: [], crash_ordinal: recovery_pick.ordinal, fault_name: recovery_pick.fault_name)
    let recovery_outcome = check_trial(templates, recovery_scenario, dir, "recovery")?
    stats.trials += 1
    stats.recovery_trials += 1
    stats.comparisons += recovery_outcome.compared
    print f"seed={seed} page_size={page_size} sync={sync_name} chaos={chaos} phase=recovery mode=- fault={recovery_scenario.fault_name} crash_ordinal={recovery_scenario.crash_ordinal} crash_step={recovery_outcome.crash_step} state={recovery_outcome.kind} comparisons={recovery_outcome.compared}"
    stats.seeds += 1
    index += 1
  }
  let exe = path.absolute(applet.current_exe()?)? 
  let script = path.absolute(process.script_path()?)? 
  let sigkill = run_sigkill_checks(exe, script, dir)?
  stats.comparisons += sigkill.comparisons
  print f"limitation: process kills exercise kernel process death, not power-loss safety"
  print f"wal_model_campaign seeds={stats.seeds} trials={stats.trials} commit_trials={stats.commit_trials} checkpoint_trials={stats.checkpoint_trials} recovery_trials={stats.recovery_trials} comparisons={stats.comparisons} negative_controls={stats.negative_controls}"
  print f"wal crash campaign ok seeds={stats.seeds} trials={stats.trials} comparisons={stats.comparisons} negative_controls={stats.negative_controls} engine_driver_wal_killed={sigkill.engine_driver_killed} uncommitted_frames={sigkill.wal_uncommitted_frames}"
}
