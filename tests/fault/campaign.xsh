##! Seeded crash campaign over the engine on the deterministic fault model, plus real SIGKILL checks on file databases. Random transactions run through the statement engine, each journal commit runs on the model store with a seeded crash injected at a random operation step, recovery restores the store, and the recovered database is compared with the last acknowledged commit. The file layer is exercised on real files by killing a spawned driver process while it writes and comparing engine recovery with SQLite's recovery of the same rolled-back database. Process kills exercise kernel crash semantics and are not storage-device evidence.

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
use src.io.journal as journal
use src.io.lock
use src.io.model as model
use src.sql.parser
use src.storage.codec.header
use src.storage.tree.source

const DEFAULT_SEEDS = 6
const INITIAL_ROWS = 16
const MODEL_SEED_BASE = 4101
const DRIVER_ENTRY = "src/cli/main.xsh"

type FileSpec = {path: Path, data: Bytes}
type StmtSpec = {sql: Str, params: List[value.Value]}
type TxSpec = {statements: List[StmtSpec]}
type Draw = {state: Int, value: Int}
type Generated = {state: Int, txs: List[TxSpec], next_id: Int}
type DmlResult = {state: Int, stmt: StmtSpec, next_id: Int}
type Template = {page_size: Int, data: Bytes}
type Scenario = {seed: Int, plan_seed: Int, txs: List[TxSpec], crash_ordinal: Int, fault_name: Str, chaos: Bool, sync_name: Str, page_size: Int}
type RunResult = {
  store: model.Store,
  crashed: Bool,
  unexpected: Str,
  ack_bytes: Bytes,
  ack_rows: List[Str],
  ack_count: Int,
  pending_bytes: Bytes?,
  pending_rows: List[Str]?,
  db_synced: Bool,
  start_step: Int,
}
type TrialOutcome = {ok: Bool, kind: Str, reason: Str, crash_step: Int, compared: Int, details: List[Str], source: Scenario}
type CampaignStats = {seeds: Int, trials: Int, comparisons: Int, negative_controls: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type RowInfo = {count: Int, sum: Int, integrity: Str, rows: List[Str]}
type FileStep = {db: file.Database, columns: List[Str], rows: List[List[value.Value]]}
type KilledFiles = {label: Str, page_size: Int, before: Bytes, after: Bytes, journal: Bytes, wal: Bytes?}
type KillStats = {comparisons: Int, engine_killed: Int, sqlite_killed: Int, wal_recovered: Int, processes_killed: Int}
type EngineCheck = {integrity: Str, rows: List[Str]}
type JournalCase = {label: Str, page_size: Int, cache_size: Int, inserts: Int, blob_len: Int}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure sync_level(name: Str) -> transaction.SyncLevel {
  if name == "extra" { return transaction.SyncExtra }
  transaction.SyncFull
}

pure sidecar_path(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc remove_quiet(path: Path) {
  let _ = path.unlink()
  Ok(())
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
    let lengths = if page_size == 4096 { [0, 64, 300, 600, 4400, 4500] } else { [0, 16, 64, 160, 300, 600] }
    let blob_len = lengths[blob_draw.value]
    let blob = pattern_bytes(blob_len, id)?
    let text = f"ins-{tag}-{id}-" + "abcdefghij".repeat(2)?
    stmt = StmtSpec(sql: "INSERT INTO t VALUES(?, ?, ?)", params: [value.SqlInt(id), value.SqlText(bytes.from_text(text)), value.SqlBlob(blob)])
  } else if op.value <= 8 {
    let pick = next_draw(state, INITIAL_ROWS)
    state = pick.state
    let blob_draw = next_draw(state, 5)
    state = blob_draw.state
    let lengths = if page_size == 4096 { [0, 128, 500, 4400, 4500] } else { [0, 32, 96, 160, 480] }
    let blob_len = lengths[blob_draw.value]
    let blob = pattern_bytes(blob_len, pick.value + 50)?
    let text = f"upd-{tag}-{pick.value}-" + "klmnopqrst".repeat(3)?
    stmt = StmtSpec(sql: "UPDATE t SET v = ?, b = ? WHERE id = ?", params: [value.SqlText(bytes.from_text(text)), value.SqlBlob(blob), value.SqlInt(pick.value + 1)])
  } else {
    let pick = next_draw(state, INITIAL_ROWS)
    state = pick.state
    stmt = StmtSpec(sql: "DELETE FROM t WHERE id = ?", params: [value.SqlInt(pick.value + 1)])
  }
  Ok({state: state, stmt: stmt, next_id: next_id})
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

proc make_template(dir: Path, page_size: Int, rows: Int) -> Result[Template] {
  let pth = dir / f"template_{page_size}_{rows}.db"
  clean_database_files(pth)
  {
    let db = sqlite.open(pth)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT, b BLOB)")?
    var index = 1
    while index <= rows {
      let blob = pattern_bytes(24, index + page_size)?
      let text = f"init-{index}-" + "abcdefgh".repeat(3)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [index, text, blob])?
      index += 1
    }
    db.close()?
  }
  Ok(Template(page_size: page_size, data: pth.read_bytes()?))
}

pure template_for(templates: List[Template], page_size: Int) -> Template {
  for item in templates {
    if item.page_size == page_size { return item }
  }
  templates[0]
}

proc model_store_with_files(files: List[FileSpec], plan: model.Plan) -> Result[model.Store, model.IoError] {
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

proc model_read_optional(io: model.Ops, store_in: model.Store, path: Path) -> Result[Bytes?] {
  let opened = io.open(store_in, path, model.OpenOptions(writable: false))
  let s1 = opened.store
  match opened.result {
    Err(error) => match error {
      model.IoError.NotFound {..} => Ok(null),
      else => { fail io_error_text(error) }
    },
    Ok(handle) => {
      let sized = io.size(s1, handle)
      let s2 = sized.store
      let size = match sized.result {
        Ok(value) => value,
        Err(error) => {
          let _ = io.close(s2, handle)
          fail io_error_text(error)
        }
      }
      let read = io.read(s2, handle, 0, size)
      let s3 = read.store
      let data = match read.result {
        Ok(value) => value,
        Err(error) => {
          let _ = io.close(s3, handle)
          fail io_error_text(error)
        }
      }
      let closed = io.close(s3, handle)
      let _ = closed.result
      Ok(data)
    }
  }
}

pure handle_target(handle: model.Handle) -> Str {
  match handle {
    model.SimulatedHandle(id) => f"handle {id}",
    model.HostHandle(_) => "host"
  }
}

proc store_crashed(store: model.Store) -> Bool {
  var crashed = false
  for entry in model.trace(store) {
    if entry.outcome == model.OutcomeCrashBefore or (entry.operation == model.OpCrash and entry.outcome == model.OutcomeCrashAfter) {
      crashed = true
    }
    if entry.operation == model.OpRecover and entry.outcome == model.OutcomeOk {
      crashed = false
    }
  }
  crashed
}

proc trace_db_synced(store: model.Store, from_step: Int, db_target: Str) -> Bool {
  for entry in model.trace(store) {
    if entry.step >= from_step and entry.operation == model.OpSync and entry.target == db_target and entry.outcome == model.OutcomeOk {
      return true
    }
  }
  false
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

proc apply_overlay(old: Bytes, snap: cpage.Snapshot) -> Result[Bytes] {
  let page_size = snap.format.page_size
  let target_len = snap.page_count * page_size
  var base = old
  if base.len() < target_len {
    let pad = bytes.zero(target_len - base.len())?
    base = bytes.concat([base, pad])
  } else if base.len() > target_len {
    base = base[..target_len]
  }
  for {key: key, value: data} in snap.overlay {
    let number = key.parse_int_decimal()?
    var image = data
    if number == 1 {
      let previous = header.decode(data[..100])?
      var next = previous
      let counter = (snap.base.change_counter + 1) % 4294967296
      next.change_counter = counter
      next.page_count = snap.page_count
      next.version_valid_for = counter
      let encoded = header.encode(next)?
      image = bytes.concat([encoded, data[100..]])
    }
    let start = (number - 1) * page_size
    base = bytes.concat([base[..start], image, base[start + page_size..]])
  }
  Ok(base)
}

proc run_engine_sequence(tx_specs: List[TxSpec], template: Template, shadow: Path, plan: model.Plan, sync: transaction.SyncLevel) -> Result[RunResult] {
  let io = model.operations()
  clean_database_files(shadow)
  shadow.write(template.data)?
  let initial_snap = source.open_quiescent(shadow)?
  let initial_schema = catalog.load(initial_snap, lim())?
  var connection = conn.Connection(mode: conn.OpenReadWrite, snapshot: initial_snap, schema: initial_schema, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: sync, limits: lim(), foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
  let store_setup = model_store_with_files([FileSpec(path: p"db", data: template.data)], plan)?
  let opened = io.open(store_setup, p"db", model.OpenOptions(writable: true))
  var store = opened.store
  let handle = opened.result?
  let db_target = handle_target(handle)
  var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
  let start_step = model.trace(state.store).len() + 1
  var committed_snapshot = initial_snap
  var shadow_bytes = template.data
  var ack_bytes = template.data
  var ack_rows = engine_rows_keys(connection, "SELECT id, v, b FROM t ORDER BY id")?
  var ack_count = 0
  var pending_bytes: Bytes? = null
  var pending_rows: List[Str]? = null
  var db_synced = false
  var crashed = false
  var unexpected = ""
  var stopped = false
  var tx_index = 0
  while tx_index < tx_specs.len() and !stopped {
    let tx = tx_specs[tx_index]
    var stmt_index = 0
    while stmt_index < tx.statements.len() and !stopped {
      let item = tx.statements[stmt_index]
      let maybe = parser.parse_next(item.sql, lim())?
      let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
      if maybe == null {
        unexpected = "empty generated statement"
        stopped = true
        break
      }
      let stepped = engine.step(connection, parsed, item.params)
      match stepped {
        Err(failed) => match failed {
          engine.StatementFailure.Failed {connection: _, cause: cause} => {
            unexpected = "engine statement failed: " + item.sql + ": " + db_error_text(cause)
            stopped = true
          }
        },
        Ok(execution) => {
          connection = execution.connection
        }
      }
      if stopped { break }
      if connection.state == transaction.AutoCommit and snapshot_changed(committed_snapshot, connection.snapshot) {
        let predicted = apply_overlay(shadow_bytes, connection.snapshot)?
        let pred_rows = engine_rows_keys(connection, "SELECT id, v, b FROM t ORDER BY id")?
        pending_bytes = predicted
        pending_rows = pred_rows
        let commit_start = model.trace(state.store).len() + 1
        let call = journal.commit(io, state, p"db-journal", connection.snapshot, lim(), sync)
        state = call.state
        let crashed_now = store_crashed(state.store)
        if crashed_now {
          db_synced = trace_db_synced(state.store, commit_start, db_target)
        }
        match call.result {
          Ok(_) => {
            ack_bytes = predicted
            ack_rows = pred_rows
            ack_count += 1
            shadow_bytes = predicted
            shadow.write(predicted)?
            let next_snap = source.open_quiescent(shadow)?
            let next_schema = catalog.load(next_snap, lim())?
            committed_snapshot = next_snap
            var next_conn = connection
            next_conn.snapshot = next_snap
            next_conn.schema = next_schema
            connection = next_conn
            pending_bytes = null
            pending_rows = null
            db_synced = false
            if crashed_now {
              crashed = true
              stopped = true
            } else {
              let released = lock.unlock(io, state, transaction.Unlocked)
              state = released.state
              let unlock_crashed = store_crashed(state.store)
              match released.result {
                Ok(_) => {},
                Err(error) => if !unlock_crashed { unexpected = "unlock failed: " + db_error_text(error) }
              }
              if unlock_crashed {
                crashed = true
                stopped = true
              }
            }
          },
          Err(error) => {
            if crashed_now {
              crashed = true
              stopped = true
            } else {
              unexpected = "commit failed: " + db_error_text(error)
              stopped = true
            }
          }
        }
      }
      stmt_index += 1
    }
    tx_index += 1
  }
  Ok(RunResult(store: state.store, crashed: crashed, unexpected: unexpected, ack_bytes: ack_bytes, ack_rows: ack_rows, ack_count: ack_count, pending_bytes: pending_bytes, pending_rows: pending_rows, db_synced: db_synced, start_step: start_step))
}

proc steps_since(store: model.Store, start_step: Int) -> List[Int] {
  var steps: List[Int] = []
  for entry in model.trace(store) {
    if entry.step >= start_step { steps += [entry.step] }
  }
  steps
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

proc file_run_sql(db: file.Database, sql: Str) -> Result[FileStep] {
  let maybe = parser.parse_next(sql, lim())?
  if maybe == null { return Err(failure.DbError.Sql(message: "empty file query")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, [])
  match call.result {
    Err(error) => Err(error),
    Ok(ready) => Ok(FileStep(db: call.database, columns: ready.columns, rows: ready.rows))
  }
}

proc engine_file_rows(path: Path) -> Result[List[Str]] {
  var db = file.open(path, conn.OpenReadWrite, lim())?
  let query = file_run_sql(db, "SELECT id, v, b FROM t ORDER BY id")
  db = match query {
    Ok(value) => value.db,
    Err(error) => {
      let _ = file.close(db)
      return Err(error)
    }
  }
  let rows = match query {
    Ok(value) => value.rows,
    Err(_) => { let none: List[List[value.Value]] = []; none }
  }
  let closed = file.close(db)
  match closed {
    Err(error) => return Err(error),
    Ok(_) => {}
  }
  var keys: List[Str] = []
  for row in rows {
    var key = ""
    for cell in row {
      if key != "" { key = key + "|" }
      key = key + value_key(cell)
    }
    keys += [key]
  }
  Ok(keys)
}

proc evaluate_scenario(templates: List[Template], source: Scenario, corrupt_row_expectation: Bool, corrupt_byte_expectation: Bool, shadow: Path, dir: Path) -> Result[TrialOutcome] {
  let template = template_for(templates, source.page_size)
  let baseline_plan = model.Plan(seed: source.plan_seed, chaos: false, injections: [])
  let baseline = run_engine_sequence(source.txs, template, shadow, baseline_plan, sync_level(source.sync_name))?
  if baseline.unexpected != "" {
    return Ok(TrialOutcome(ok: false, kind: "baseline_error", reason: baseline.unexpected, crash_step: 0, compared: 0, details: [], source: source))
  }
  let steps = steps_since(baseline.store, baseline.start_step)
  if steps.len() == 0 {
    return Ok(TrialOutcome(ok: false, kind: "invalid_no_steps", reason: "baseline performed no operations", crash_step: 0, compared: 0, details: [], source: source))
  }
  let ordinal = if source.crash_ordinal < 0 { 0 } else if source.crash_ordinal >= steps.len() { steps.len() - 1 } else { source.crash_ordinal }
  let crash_step = steps[ordinal]
  let fault = if source.fault_name == "before" { model.FaultCrashBefore } else { model.FaultCrashAfter }
  let fault_plan = model.Plan(seed: source.plan_seed, chaos: source.chaos, injections: [model.Injection(step: crash_step, fault: fault)])
  let faulted = run_engine_sequence(source.txs, template, shadow, fault_plan, sync_level(source.sync_name))?
  if faulted.unexpected != "" {
    return Ok(TrialOutcome(ok: false, kind: "run_error", reason: faulted.unexpected, crash_step: crash_step, compared: 0, details: [], source: source))
  }
  if !faulted.crashed {
    return Ok(TrialOutcome(ok: false, kind: "no_crash", reason: f"crash injection at step {crash_step} did not stop the store", crash_step: crash_step, compared: 0, details: [], source: source))
  }
  let recovered_store = match model.crash(faulted.store) {
    Ok(value) => value,
    Err(error) => { return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: "model crash failed: " + io_error_text(error), crash_step: crash_step, compared: 0, details: [], source: source)) }
  }
  let io = model.operations()
  let journal_pre = model_read_optional(io, recovered_store, p"db-journal")?
  let hot_pre = journal_pre != null and (journal_pre ?? b"").len() > 0 and ((journal_pre ?? b"").byte_at(0) ?? 0) != 0
  let opened = io.open(recovered_store, p"db", model.OpenOptions(writable: true))
  let store_open = opened.store
  let handle = match opened.result {
    Ok(value) => value,
    Err(error) => { return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: "open recovered database failed: " + io_error_text(error), crash_step: crash_step, compared: 0, details: [], source: source)) }
  }
  let st0 = lock.State(store: store_open, handle: handle, level: transaction.Unlocked)
  let shared = lock.lock(io, st0, transaction.Shared)
  let shared_state = shared.state
  match shared.result {
    Ok(_) => {},
    Err(error) => { return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: "lock recovered database failed: " + db_error_text(error), crash_step: crash_step, compared: 0, details: [], source: source)) }
  }
  let rec = journal.recover(io, shared_state, p"db-journal", lim())
  let rec_state = rec.state
  var rec_name = "error"
  match rec.result {
    Ok(journal.Absent) => { rec_name = "absent" },
    Ok(journal.Cold) => { rec_name = "cold" },
    Ok(journal.Recovered) => { rec_name = "recovered" },
    Err(error) => {
      let unlocked = lock.unlock(io, rec_state, transaction.Unlocked)
      let closed = io.close(unlocked.state.store, handle)
      let _ = closed.result
      return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: "journal recovery failed: " + db_error_text(error), crash_step: crash_step, compared: 0, details: [], source: source))
    }
  }
  let unlocked = lock.unlock(io, rec_state, transaction.Unlocked)
  let rec_store = unlocked.state.store
  let closed = io.close(rec_store, handle)
  let store_after = closed.store
  let recovered_bytes = match model_read_optional(io, store_after, p"db") {
    Ok(maybe) => maybe ?? bytes.from_text(""),
    Err(error) => {
      return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: "read recovered database failed: " + error.message, crash_step: crash_step, compared: 0, details: [], source: source))
    }
  }
  let journal_after = model_read_optional(io, store_after, p"db-journal")?
  var compared = 0
  var details: List[Str] = []
  if hot_pre and rec_name != "recovered" {
    return Ok(TrialOutcome(ok: false, kind: "recovery_error", reason: f"hot journal recovery outcome was {rec_name}", crash_step: crash_step, compared: compared, details: [], source: source))
  }
  let journal_after_bytes = journal_after ?? b""
  let journal_hot_after = journal_after != null and journal_after_bytes.len() > 0 and (journal_after_bytes.byte_at(0) ?? 0) != 0
  if journal_hot_after or (hot_pre and rec_name == "recovered" and journal_after != null) {
    return Ok(TrialOutcome(ok: false, kind: "journal_remains", reason: f"journal remains after recovery with {journal_after_bytes.len()} bytes", crash_step: crash_step, compared: compared, details: [], source: source))
  }
  compared += 1
  let expected_ack = if corrupt_byte_expectation { tamper_byte(faulted.ack_bytes)? } else { faulted.ack_bytes }
  let ack_rows_expected = if corrupt_row_expectation { corrupt_rows(faulted.ack_rows) } else { faulted.ack_rows }
  var matched = "none"
  var expected_rows = ack_rows_expected
  if recovered_bytes == expected_ack {
    matched = "ack"
    compared += 1
  } else {
    let maybe_pending = faulted.pending_bytes
    if maybe_pending != null and faulted.db_synced and !hot_pre {
      let pbytes = maybe_pending ?? faulted.ack_bytes
      let expected_pending = if corrupt_byte_expectation { tamper_byte(pbytes)? } else { pbytes }
      if recovered_bytes == expected_pending {
        matched = "pending"
        let prs = faulted.pending_rows
        var base_rows = faulted.ack_rows
        if prs != null {
          base_rows = prs ?? faulted.ack_rows
        }
        expected_rows = if corrupt_row_expectation { corrupt_rows(base_rows) } else { base_rows }
        compared += 1
      }
    }
  }
  if matched == "none" {
    details += [f"ack_bytes={faulted.ack_bytes.len()} recovered_bytes={recovered_bytes.len()} db_synced={faulted.db_synced} hot_pre_pre={hot_pre}"]
    return Ok(TrialOutcome(ok: false, kind: "bytes_mismatch", reason: "recovered bytes match neither the last acknowledged commit nor an allowed ambiguous commit", crash_step: crash_step, compared: compared, details: details, source: source))
  }
  let out_db = dir / f"recovered_check.db"
  clean_database_files(out_db)
  out_db.write(recovered_bytes)?
  let sql_check = try {
    let db = sqlite.open(out_db, mode: .ReadWrite, busy_timeout: 0ms)?
    let integrity = sqlite_integrity(db)?
    let rows = sqlite_rows_keys(db, "SELECT id, v, b FROM t ORDER BY id")?
    let closed_sql = db.close()
    Ok(RowInfo(count: rows.len(), sum: 0, integrity: integrity, rows: rows))
  }
  var sql_rows: List[Str] = []
  let sql_ok = match sql_check {
    Ok(info) => {
      sql_rows = info.rows
      if info.integrity != "ok" {
        details += [f"sqlite_integrity={info.integrity}"]
        false
      } else {
        compared += 1
        true
      }
    },
    Err(error) => {
      details += [f"sqlite_open_error={error.message}"]
      false
    }
  }
  if !sql_ok {
    let outcome_kind = if details.len() > 0 and details[details.len() - 1].starts_with("sqlite_integrity=") { "integrity_failure" } else { "sqlite_error" }
    return Ok(TrialOutcome(ok: false, kind: outcome_kind, reason: "SQLite could not validate recovered database", crash_step: crash_step, compared: compared, details: details, source: source))
  }
  let sql_diff = row_mismatch_text(expected_rows, sql_rows)
  if sql_diff != "" {
    details += ["sqlite_rows: " + sql_diff]
    return Ok(TrialOutcome(ok: false, kind: "rows_mismatch", reason: "SQLite rows differ from the expected commit", crash_step: crash_step, compared: compared, details: details, source: source))
  }
  compared += 1
  let eng_rows_result = try { engine_file_rows(out_db)? }
  var eng_rows: List[Str] = []
  let eng_ok = match eng_rows_result {
    Ok(rows) => {
      eng_rows = rows
      true
    },
    Err(error) => {
      details += [f"engine_file_open_error={error.message}"]
      false
    }
  }
  if !eng_ok {
    return Ok(TrialOutcome(ok: false, kind: "engine_file_error", reason: "engine file API could not read recovered database", crash_step: crash_step, compared: compared, details: details, source: source))
  }
  let eng_diff = row_mismatch_text(expected_rows, eng_rows)
  if eng_diff != "" {
    details += ["engine_rows: " + eng_diff]
    return Ok(TrialOutcome(ok: false, kind: "rows_mismatch", reason: "engine rows differ from the expected commit", crash_step: crash_step, compared: compared, details: details, source: source))
  }
  compared += 1
  Ok(TrialOutcome(ok: true, kind: matched, reason: "", crash_step: crash_step, compared: compared, details: details, source: source))
}

proc build_scenario(templates: List[Template], seed: Int, shadow: Path) -> Result[Scenario] {
  let page_size = if seed % 3 == 0 { 4096 } else { 512 }
  let generated = generate_transactions(seed, page_size)?
  let sync_name = if seed % 2 == 0 { "extra" } else { "full" }
  let chaos = seed % 2 == 0
  let template = template_for(templates, page_size)
  let baseline = run_engine_sequence(generated.txs, template, shadow, model.Plan(seed: seed, chaos: false, injections: []), sync_level(sync_name))?
  if baseline.unexpected != "" {
    return Err(failure.DbError.Misuse(message: "baseline generation failed: " + baseline.unexpected))
  }
  let steps = steps_since(baseline.store, baseline.start_step)
  if steps.len() == 0 {
    return Err(failure.DbError.Misuse(message: "generated transactions performed no commit operations"))
  }
  let draw_step = next_draw(generated.state, steps.len())
  let draw_fault = next_draw(draw_step.state, 2)
  let draw_seed = next_draw(draw_fault.state, 1000003)
  let fault_name = if draw_fault.value == 0 { "before" } else { "after" }
  let plan_seed = seed + draw_seed.value
  Ok(Scenario(seed: seed, plan_seed: plan_seed, txs: generated.txs, crash_ordinal: draw_step.value, fault_name: fault_name, chaos: chaos, sync_name: sync_name, page_size: page_size))
}

pure is_structural(sql: Str) -> Bool {
  let text = sql.trim()
  text.starts_with("BEGIN") or text.starts_with("COMMIT") or text.starts_with("ROLLBACK") or text.starts_with("SAVEPOINT") or text.starts_with("RELEASE")
}

proc scenario_reproduces(templates: List[Template], candidate: Scenario, corrupt_rows_flag: Bool, corrupt_bytes_flag: Bool, shadow: Path, dir: Path, original_kind: Str) -> Result[Bool] {
  let outcome = evaluate_scenario(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, shadow, dir)?
  if !outcome.ok and outcome.kind == original_kind {
    return Ok(true)
  }
  Ok(false)
}

proc minimize_scenario(templates: List[Template], scenario: Scenario, corrupt_rows_flag: Bool, corrupt_bytes_flag: Bool, original_kind: Str, shadow: Path, dir: Path) -> Result[Scenario] {
  var current = scenario
  var found_prefix = false
  var length = 1
  while length < current.txs.len() and !found_prefix {
    let candidate = {...current, txs: current.txs[..length]}
    if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, shadow, dir, original_kind)? {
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
          if cursor != index {
            remaining += [current.txs[cursor]]
          }
          cursor += 1
        }
        let candidate = {...current, txs: remaining}
        if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, shadow, dir, original_kind)? {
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
            if cursor != stmt_index {
              remaining += [tx.statements[cursor]]
            }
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
          if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, shadow, dir, original_kind)? {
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
    if scenario_reproduces(templates, candidate, corrupt_rows_flag, corrupt_bytes_flag, shadow, dir, original_kind)? {
      current = candidate
      lowered = true
    }
  }
  Ok(current)
}

proc print_scenario_trace(scenario: Scenario, outcome: TrialOutcome) {
  print f"CRASH CAMPAIGN FAILED seed={scenario.seed} kind={outcome.kind} reason={outcome.reason}"
  print f"smallest failing trace: seed={scenario.seed} plan_seed={scenario.plan_seed} page_size={scenario.page_size} sync={scenario.sync_name} chaos={scenario.chaos} fault={scenario.fault_name} crash_ordinal={scenario.crash_ordinal} crash_step={outcome.crash_step}"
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
  for detail in outcome.details {
    print f"  detail: {detail}"
  }
}

proc run_negative_control(templates: List[Template], shadow: Path, dir: Path) -> Result[CampaignStats] {
  let template = template_for(templates, 512)
  let tx0 = TxSpec(statements: [StmtSpec(sql: "INSERT INTO t VALUES(?, ?, ?)", params: [value.SqlInt(9000), value.SqlText(bytes.from_text("control")), value.SqlBlob(bytes.zero(16)?)])])
  let tx1 = TxSpec(statements: [StmtSpec(sql: "BEGIN", params: []), StmtSpec(sql: "UPDATE t SET v = ? WHERE id = ?", params: [value.SqlText(bytes.from_text("control-updated")), value.SqlInt(1)]), StmtSpec(sql: "COMMIT", params: [])])
  let tx2 = TxSpec(statements: [StmtSpec(sql: "BEGIN", params: []), StmtSpec(sql: "DELETE FROM t WHERE id = ?", params: [value.SqlInt(2)]), StmtSpec(sql: "COMMIT", params: [])])
  let scenario = Scenario(seed: 7, plan_seed: 7, txs: [tx0, tx1, tx2], crash_ordinal: 0, fault_name: "before", chaos: false, sync_name: "full", page_size: 512)
  let good = evaluate_scenario(templates, scenario, false, false, shadow, dir)?
  if !good.ok {
    return Err(failure.DbError.Misuse(message: "negative control honest scenario failed: " + good.kind + " " + good.reason))
  }
  let row_bad = evaluate_scenario(templates, scenario, true, false, shadow, dir)?
  if row_bad.ok or row_bad.kind != "rows_mismatch" {
    return Err(failure.DbError.Misuse(message: "injected wrong row expectation was not caught"))
  }
  let byte_bad = evaluate_scenario(templates, scenario, false, true, shadow, dir)?
  if byte_bad.ok or byte_bad.kind != "bytes_mismatch" {
    return Err(failure.DbError.Misuse(message: "injected wrong byte expectation was not caught"))
  }
  let minimal = minimize_scenario(templates, scenario, true, false, "rows_mismatch", shadow, dir)?
  let minimal_outcome = evaluate_scenario(templates, minimal, true, false, shadow, dir)?
  if minimal_outcome.ok or minimal_outcome.kind != "rows_mismatch" {
    return Err(failure.DbError.Misuse(message: "minimized negative control trace does not reproduce"))
  }
  if minimal.txs.len() >= scenario.txs.len() {
    return Err(failure.DbError.Misuse(message: "negative control minimizer did not shrink the trace"))
  }
  print f"negative_control: wrong_row_expectation_caught=1 wrong_byte_expectation_caught=1 minimized_txs={minimal.txs.len()} original_txs={scenario.txs.len()}"
  Ok(CampaignStats(seeds: 0, trials: 0, comparisons: good.compared + row_bad.compared + byte_bad.compared + minimal_outcome.compared, negative_controls: 2))
}


proc sleep_ms(ms: Int) {
  time.sleep(time.millis(ms))?
  Ok(())
}

proc wait_path_exists(path: Path, timeout_ms: Int) -> Result[Unit] {
  var rounds = timeout_ms / 10 + 1
  while rounds > 0 {
    if path.exists() ?? false { return Ok(()) }
    time.sleep(10ms)?
    rounds -= 1
  }
  fail f"timed out waiting for {path.display()}"
}

proc prepare_kill_db(path: Path, page_size: Int, rows: Int) -> Result[Unit] {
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
    db.close()?
  }
  Ok(())
}

proc read_sqlite_rows_file(path: Path) -> Result[RowInfo] {
  let db = sqlite.open(path, mode: .ReadWrite, busy_timeout: 0ms)?
  let integrity = sqlite_integrity(db)?
  let rows = sqlite_rows_keys(db, "SELECT id, v, b FROM t ORDER BY id")?
  db.close()?
  Ok(RowInfo(count: rows.len(), sum: 0, integrity: integrity, rows: rows))
}

proc rows_from_sqlite_bytes(dir: Path, label: Str, data: Bytes) -> Result[RowInfo] {
  let path = dir / f"{label}.db"
  clean_database_files(path)
  path.write(data)?
  let info = try { read_sqlite_rows_file(path)? }
  match info {
    Ok(value) => Ok(value),
    Err(error) => Err(failure.DbError.Misuse(message: "sqlite probe failed: " + error.message))
  }
}

proc file_validation(path: Path) -> Result[EngineCheck] {
  let opened = file.open(path, conn.OpenReadWrite, lim())?
  var db = opened
  let rows_query = file_run_sql(db, "SELECT id, v, b FROM t ORDER BY id")
  match rows_query {
    Err(error) => {
      let _ = file.close(db)
      return Err(error)
    },
    Ok(step) => { db = step.db }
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
  let integrity_query = file_run_sql(db, "PRAGMA integrity_check")
  var integrity = "query_error"
  let integrity_ok = match integrity_query {
    Ok(step) => {
      db = step.db
      if step.rows.len() == 1 and step.rows[0].len() == 1 {
        integrity = value_key(step.rows[0][0])
        true
      } else {
        false
      }
    },
    Err(_) => false
  }
  let closed = file.close(db)
  match closed {
    Err(error) => return Err(error),
    Ok(_) => {}
  }
  if !rows_ok or !integrity_ok {
    return Err(failure.DbError.Misuse(message: "engine file validation query failed"))
  }
  Ok(EngineCheck(integrity: integrity, rows: rows_keys))
}

proc recover_pair_and_compare(label: Str, page_size: Int, before: Bytes, after: Bytes, journal_bytes: Bytes, dir: Path) -> Result[Int] {
  let before_info = rows_from_sqlite_bytes(dir, label + "_expected", before)?
  if before_info.integrity != "ok" {
    fail f"{label}: prepared database integrity is {before_info.integrity}"
  }
  let eng_db = dir / f"{label}_eng.db"
  let eng_journal = sidecar_path(eng_db, "-journal")
  clean_database_files(eng_db)
  eng_db.write(after)?
  eng_journal.write(journal_bytes)?
  let eng_check_result = try { file_validation(eng_db)? }
  let eng_check = match eng_check_result {
    Ok(value) => value,
    Err(error) => { fail f"{label}: engine recovery failed: {error.message}" }
  }
  let eng_bytes = eng_db.read_bytes()?
  if eng_journal.exists() ?? false {
    fail f"{label}: engine recovery left the journal"
  }
  let sql_db = dir / f"{label}_sql.db"
  let sql_journal = sidecar_path(sql_db, "-journal")
  clean_database_files(sql_db)
  sql_db.write(after)?
  sql_journal.write(journal_bytes)?
  let sql_check_result = try { read_sqlite_rows_file(sql_db)? }
  let sql_check = match sql_check_result {
    Ok(value) => value,
    Err(error) => { fail f"{label}: SQLite recovery failed: {error.message}" }
  }
  let sql_bytes = sql_db.read_bytes()?
  if sql_journal.exists() ?? false {
    fail f"{label}: SQLite recovery left the journal"
  }
  if sql_check.integrity != "ok" {
    fail f"{label}: SQLite integrity_check after recovery is {sql_check.integrity}"
  }
  if eng_check.integrity != value_key(value.SqlText(bytes.from_text("ok"))) {
    fail f"{label}: engine integrity_check after recovery is {eng_check.integrity}"
  }
  if eng_bytes != before {
    fail f"{label}: engine recovery did not restore the old database bytes"
  }
  if sql_bytes != before {
    fail f"{label}: SQLite recovery did not restore the old database bytes"
  }
  if eng_bytes != sql_bytes {
    fail f"{label}: engine and SQLite recovery differ"
  }
  let diff = row_mismatch_text(before_info.rows, sql_check.rows)
  if diff != "" {
    fail f"{label}: SQLite recovered rows differ from before: {diff}"
  }
  let eng_diff = row_mismatch_text(before_info.rows, eng_check.rows)
  if eng_diff != "" {
    fail f"{label}: engine recovered rows differ from before: {eng_diff}"
  }
  Ok(7 + before_info.rows.len())
}

proc run_sqlite_child() -> Result[Unit] {
  let mode = env.get_or("CR_CHILD", "")?
  let db_path = fp"{env.get_or("CR_DB", "")?}"
  let ready_path = fp"{env.get_or("CR_READY", "")?}"
  let cache = env.int("CR_CACHE", 1)?
  let inserts = env.int("CR_INSERTS", 1)?
  let blob_len = env.int("CR_BLOB", 1)?
  let db = sqlite.open(db_path)?
  if mode == "sqlite_journal" {
    let _ = db.query("PRAGMA journal_mode=DELETE")?
    let _ = db.execute(f"PRAGMA cache_size={cache}")?
    let _ = db.execute("BEGIN")?
    var index = 0
    while index < inserts {
      let blob = bytes.zero(blob_len)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [100 + index, f"sql-{index}", blob])?
      index += 1
    }
    ready_path.write("ready")?
    time.sleep(60s)?
    db.close()?
    return Ok(())
  }
  if mode == "sqlite_wal" {
    let _ = db.query("PRAGMA journal_mode=WAL")?
    let _ = db.query("PRAGMA wal_autocheckpoint=0")?
    let _ = db.execute(f"PRAGMA cache_size={cache}")?
    let small_blob = bytes.zero(16)?
    let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [50, "wal-50", small_blob])?
    let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [51, "wal-51", small_blob])?
    let _ = db.execute("BEGIN")?
    var index = 0
    while index < inserts {
      let blob = bytes.zero(blob_len)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?, ?)", params: [100 + index, f"walu-{index}", blob])?
      index += 1
    }
    ready_path.write("ready")?
    time.sleep(60s)?
    db.close()?
    return Ok(())
  }
  fail f"unknown child mode {mode}"
}

proc capture_sqlite_kill(exe: Path, script: Path, dir: Path, case: JournalCase) -> Result[KilledFiles] {
  let db_path = dir / f"{case.label}.db"
  let journal_path = sidecar_path(db_path, "-journal")
  let ready_path = dir / f"{case.label}.ready"
  prepare_kill_db(db_path, case.page_size, 4)?
  let before = db_path.read_bytes()?
  let _ = ready_path.unlink()
  let outcome = env ({
    CR_CHILD: "sqlite_journal",
    CR_DB: db_path.display(),
    CR_READY: ready_path.display(),
    CR_CACHE: f"{case.cache_size}",
    CR_INSERTS: f"{case.inserts}",
    CR_BLOB: f"{case.blob_len}",
  }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_path_exists(ready_path, 120000)?
    process.kill(child.pid, signal: "KILL")?
    let status = wait child?
    reaped = true
    if status.ok { fail f"{case.label}: child exited cleanly instead of being killed" }
    ()
  }
  match outcome {
    Err(error) => return Err(failure.DbError.Misuse(message: "child wait failed: " + error.message)),
    Ok(_) => {}
  }
  let _ = ready_path.unlink()
  if !(journal_path.exists() ?? false) {
    fail f"{case.label}: no journal left after kill"
  }
  let journal = journal_path.read_bytes()?
  if journal.len() == 0 or (journal.byte_at(0) ?? 0) == 0 {
    fail f"{case.label}: journal after kill is not hot"
  }
  let after = db_path.read_bytes()?
  Ok(KilledFiles(label: case.label, page_size: case.page_size, before: before, after: after, journal: journal, wal: null))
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

proc build_driver_sql(row_count: Int, payload_len: Int) -> Result[Str] {
  let pad = "abcdefghij".repeat(payload_len / 10)?
  var statements: List[Str] = ["BEGIN"]
  var index = 0
  while index < row_count {
    let value_text = f"r{index}-" + pad
    statements += [f"INSERT INTO t VALUES({1000 + index}, '{value_text}', NULL)"]
    index += 1
  }
  statements += ["COMMIT"]
  Ok(statements.join("; "))
}

proc kill_engine_driver_once(exe: Path, driver: Path, dir: Path, label: Str, row_count: Int, payload_len: Int) -> Result[KilledFiles?] {
  let db_path = dir / f"{label}.db"
  let journal_path = sidecar_path(db_path, "-journal")
  clean_database_files(db_path)
  prepare_kill_db(db_path, 512, 4)?
  let before = db_path.read_bytes()?
  let before_head = if before.len() >= 100 { before[..100] } else { before }
  let command = process.command_argv(exe, [exe.display(), driver.display()])
  let child = process.spawn_duplex(command, 600s)?
  var reaped = false
  defer {
    if !reaped {
      let _ = process.kill(child.pid, signal: "KILL")
      let _ = wait child
    }
  }
  let open_line = f"open\tcr\t{bytes.from_text(db_path.display()).hex()}\trw"
  send_driver_line(child, open_line)?
  driver_read_until_end(child)?
  let sql = build_driver_sql(row_count, payload_len)?
  let exec_line = f"exec\tcr\t{bytes.from_text(sql).hex()}"
  send_driver_line(child, exec_line)?
  var captured = false
  var saw_hot = false
  let started = time.monotonic()?
  var expired = false
  while !captured and !expired {
    let now = time.monotonic()?
    if (now - started) / 1000000 > 180000 {
      expired = true
      break
    }
    let journal_present = journal_path.exists() ?? false
    if journal_present {
      var hot = false
      let one = try { journal_path.read_prefix(1)? }
      match one {
        Ok(data) => if data.len() > 0 and (data.byte_at(0) ?? 0) != 0 { hot = true },
        Err(_) => {}
      }
      if hot {
        saw_hot = true
        let head_read = try { db_path.read_prefix(100)? }
        match head_read {
          Ok(head) => if head.len() == before_head.len() and head != before_head {
            captured = true
            break
          },
          Err(_) => {}
        }
      }
    } else {
      let head_read = try { db_path.read_prefix(100)? }
      match head_read {
        Ok(head) => if head.len() == before_head.len() and head != before_head {
          expired = true
          break
        },
        Err(_) => {}
      }
    }
    if saw_hot {
      time.sleep(1ms)?
    } else {
      time.sleep(5ms)?
    }
  }
  if !captured {
    let _ = process.kill(child.pid, signal: "KILL")
    let _ = wait child
    reaped = true
    return Ok(null)
  }
  process.kill(child.pid, signal: "KILL")?
  let waited = wait child
  reaped = true
  match waited {
    Err(error) => return Err(failure.DbError.Misuse(message: "driver wait failed: " + error.message)),
    Ok(status) => if status.ok { fail f"{label}: driver exited cleanly instead of being killed" }
  }
  if !(journal_path.exists() ?? false) {
    return Ok(null)
  }
  let journal = journal_path.read_bytes()?
  if journal.len() == 0 or (journal.byte_at(0) ?? 0) == 0 {
    return Ok(null)
  }
  let after = db_path.read_bytes()?
  if after == before {
    return Ok(null)
  }
  Ok(KilledFiles(label: label, page_size: 512, before: before, after: after, journal: journal, wal: null))
}

proc check_wal_kill(exe: Path, script: Path, dir: Path) -> Result[Int] {
  let db_path = dir / "wal_kill.db"
  let ready_path = dir / "wal_kill.ready"
  prepare_kill_db(db_path, 512, 4)?
  let before = db_path.read_bytes()?
  let before_info = rows_from_sqlite_bytes(dir, "wal_kill_expected", before)?
  let _ = ready_path.unlink()
  let outcome = env ({
    CR_CHILD: "sqlite_wal",
    CR_DB: db_path.display(),
    CR_READY: ready_path.display(),
    CR_CACHE: "1",
    CR_INSERTS: "6",
    CR_BLOB: "500",
  }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_path_exists(ready_path, 120000)?
    process.kill(child.pid, signal: "KILL")?
    let status = wait child?
    reaped = true
    if status.ok { fail "wal child exited cleanly instead of being killed" }
    ()
  }
  match outcome {
    Err(error) => return Err(failure.DbError.Misuse(message: "wal child wait failed: " + error.message)),
    Ok(_) => {}
  }
  let _ = ready_path.unlink()
  let wal_path = sidecar_path(db_path, "-wal")
  if !(wal_path.exists() ?? false) {
    fail "WAL file missing after killing WAL writer"
  }
  let wal_bytes = wal_path.read_bytes()?
  if wal_bytes.len() == 0 {
    fail "WAL file is empty after killing WAL writer"
  }
  let after = db_path.read_bytes()?
  let expected_tail = [
    value_key(value.SqlInt(50)) + "|" + value_key(value.SqlText(bytes.from_text("wal-50"))) + "|" + value_key(value.SqlBlob(bytes.zero(16)?)),
    value_key(value.SqlInt(51)) + "|" + value_key(value.SqlText(bytes.from_text("wal-51"))) + "|" + value_key(value.SqlBlob(bytes.zero(16)?)),
  ]
  var expected_rows = before_info.rows
  expected_rows += expected_tail
  let sql_db = dir / "wal_kill_sql.db"
  let sql_wal = sidecar_path(sql_db, "-wal")
  clean_database_files(sql_db)
  sql_db.write(after)?
  sql_wal.write(wal_bytes)?
  let sql_check_result = try { read_sqlite_rows_file(sql_db)? }
  let sql_check = match sql_check_result {
    Ok(value) => value,
    Err(error) => { fail f"sqlite WAL recovery failed: {error.message}" }
  }
  if sql_check.integrity != "ok" {
    fail f"sqlite WAL recovery integrity is {sql_check.integrity}"
  }
  let diff = row_mismatch_text(expected_rows, sql_check.rows)
  if diff != "" {
    fail f"sqlite WAL recovery rows differ: {diff}"
  }
  let eng_db = dir / "wal_kill_eng.db"
  let eng_wal = sidecar_path(eng_db, "-wal")
  let eng_journal = sidecar_path(eng_db, "-journal")
  clean_database_files(eng_db)
  eng_db.write(after)?
  eng_wal.write(wal_bytes)?
  let eng_attempt = try { file_validation(eng_db)? }
  let eng_check = match eng_attempt {
    Ok(value) => value,
    Err(error) => { fail f"engine WAL recovery failed: {error.message}" }
  }
  if eng_check.integrity != value_key(value.SqlText(bytes.from_text("ok"))) {
    fail f"engine WAL recovery integrity_check is {eng_check.integrity}"
  }
  let eng_diff = row_mismatch_text(expected_rows, eng_check.rows)
  if eng_diff != "" {
    fail f"engine WAL recovery rows differ: {eng_diff}"
  }
  if eng_db.read_bytes()? != after {
    fail "engine WAL recovery changed the database bytes"
  }
  if eng_wal.read_bytes()? != wal_bytes {
    fail "engine WAL recovery changed the WAL bytes"
  }
  if eng_journal.exists() ?? false {
    fail "engine WAL recovery created a rollback journal"
  }
  Ok(10 + expected_rows.len())
}

proc run_sigkill_checks(exe: Path, script: Path, dir: Path) -> Result[KillStats] {
  let script_parent = script.parent() ?? p"."
  let tests_dir = script_parent.parent() ?? p"."
  let root = tests_dir.parent() ?? p"."
  let driver = root / DRIVER_ENTRY
  if !(driver.exists() ?? false) {
    fail f"driver entry is missing at {driver.display()}"
  }
  var stats = KillStats(comparisons: 0, engine_killed: 0, sqlite_killed: 0, wal_recovered: 0, processes_killed: 0)
  var captured: KilledFiles? = null
  var attempt = 0
  while attempt < 4 and captured == null {
    let rows = 40 * (attempt + 1)
    let maybe = kill_engine_driver_once(exe, driver, dir, f"engine_kill_{attempt}", rows, 900)?
    if maybe != null {
      captured = maybe
    }
    attempt += 1
  }
  if captured == null {
    fail "engine driver kill did not capture a hot journal during commit"
  }
  let killed = captured ?? KilledFiles(label: "engine_kill", page_size: 512, before: b"", after: b"", journal: b"", wal: null)
  stats.processes_killed += 1
  let comparisons = recover_pair_and_compare(killed.label, killed.page_size, killed.before, killed.after, killed.journal, dir)?
  stats.comparisons += comparisons
  stats.engine_killed += 1
  let cases = [
    JournalCase(label: "sqlite_kill_512", page_size: 512, cache_size: 1, inserts: 8, blob_len: 400),
    JournalCase(label: "sqlite_kill_4096", page_size: 4096, cache_size: 1, inserts: 8, blob_len: 2000),
  ]
  for item in cases {
    let killed_sqlite = capture_sqlite_kill(exe, script, dir, item)?
    stats.processes_killed += 1
    let case_comparisons = recover_pair_and_compare(killed_sqlite.label, killed_sqlite.page_size, killed_sqlite.before, killed_sqlite.after, killed_sqlite.journal, dir)?
    stats.comparisons += case_comparisons
    stats.sqlite_killed += 1
  }
  let wal_comparisons = check_wal_kill(exe, script, dir)?
  stats.processes_killed += 1
  stats.comparisons += wal_comparisons
  stats.wal_recovered += 1
  Ok(stats)
}

proc main() {
  let seed_text = env.get_or("CR_SEEDS", "")?
  var seeds = DEFAULT_SEEDS
  if seed_text != "" {
    match seed_text.parse_int() {
      Ok(value) => { seeds = value },
      Err(_) => {
        eprint f"campaign: CR_SEEDS must be an integer: {seed_text}"
        exit 2
      },
    }
  }
  if seeds < 1 or seeds > 64 {
    eprint f"campaign: CR_SEEDS must be between 1 and 64: {seeds}"
    exit 2
  }
  let child_mode = env.get_or("CR_CHILD", "")?
  if child_mode != "" {
    if child_mode == "sqlite_journal" or child_mode == "sqlite_wal" {
      run_sqlite_child()?
      return
    }
    fail f"unknown child mode {child_mode}"
  }
  let base = p".work/tmp"
  base.mkdir() ?? { |_| () }
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let templates = [make_template(dir, 512, INITIAL_ROWS)?, make_template(dir, 4096, INITIAL_ROWS)?]
  let shadow = dir / "shadow.db"
  var stats = CampaignStats(seeds: 0, trials: 0, comparisons: 0, negative_controls: 0)
  let control = run_negative_control(templates, shadow, dir)?
  stats.comparisons += control.comparisons
  stats.negative_controls += control.negative_controls
  var index = 0
  while index < seeds {
    let seed = MODEL_SEED_BASE + index
    let scenario = build_scenario(templates, seed, shadow)?
    let outcome = evaluate_scenario(templates, scenario, false, false, shadow, dir)?
    if !outcome.ok {
      let minimal = minimize_scenario(templates, scenario, false, false, outcome.kind, shadow, dir)?
      let min_outcome = evaluate_scenario(templates, minimal, false, false, shadow, dir)?
      print_scenario_trace(minimal, min_outcome)
      exit 1
    }
    stats.seeds += 1
    stats.trials += 1
    stats.comparisons += outcome.compared
    print f"model seed={seed} page_size={scenario.page_size} sync={scenario.sync_name} chaos={scenario.chaos} fault={scenario.fault_name} crash_ordinal={scenario.crash_ordinal} crash_step={outcome.crash_step} state={outcome.kind} comparisons={outcome.compared}"
    index += 1
  }
  let exe = path.absolute(applet.current_exe()?)? 
  let script = path.absolute(process.script_path()?)? 
  let sigkill = run_sigkill_checks(exe, script, dir)?
  stats.comparisons += sigkill.comparisons
  print f"sigkill engine_journal_killed={sigkill.engine_killed} sqlite_journal_recovered_cases={sigkill.sqlite_killed} wal_kill_recovered={sigkill.wal_recovered} processes_killed={sigkill.processes_killed} comparisons={sigkill.comparisons}"
  print f"limitation: SIGKILL exercises kernel process death, rollback-journal and WAL recovery, not storage-device persistence"
  print f"model_campaign seeds={stats.seeds} trials={stats.trials} comparisons={stats.comparisons} mismatches=0 negative_controls={stats.negative_controls}"
  print f"crash campaign ok seeds={stats.seeds} comparisons={stats.comparisons} negative_controls={stats.negative_controls}"
}
