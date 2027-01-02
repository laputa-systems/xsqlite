##! File-backed database connections over the host file operations. A connection opens a real database file read-only, read-write or create, takes SQLite's rollback-journal lock bytes through one open handle, recovers a hot journal before its first read, commits every autocommit statement or explicit transaction with src/io/journal.xsh in DELETE mode or src/io/wal_write.xsh in WAL mode, reads WAL snapshots through src/io/wal_read.xsh, switches journal mode through enter_wal and leave_wal, runs checkpoints on demand and by autocheckpoint, retries lock conflicts for the connection's busy_timeout, notices a file generation or schema changed by another process before each statement, and releases the handle and locks on close.

use src.api.engine as engine
use src.api.pragma as pragma
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema as cschema
use src.contracts.transaction
use src.contracts.value
use src.io.file as hostfile
use src.io.journal as journal
use src.io.lock
use src.io.model as model
use src.io.wal_read
use src.io.wal_write
use src.storage.codec.header
use src.storage.space
use src.storage.tree.source

const CANT_OPEN_MESSAGE = "unable to open database file"
const READONLY_MESSAGE = "attempt to write a readonly database"
const FRESH_PAGE_SIZE = 4096

## One open database file and its logical connection. state holds the opened descriptor and current lock level; connection.snapshot.path is path and the snapshot overlay holds uncommitted pages.
export type Database = {
  path: Path,
  journal_path: Path,
  state: lock.State,
  connection: conn.Connection,
}

## One completed statement's columns and materialized rows with the connection it leaves behind.
export type StepResult = {connection: conn.Connection, columns: List[Str], rows: List[List[value.Value]]}

## The database after one statement and its outcome. A failed outcome carries the connection state the failed statement left behind.
export type Call = {database: Database, result: Result[StepResult, failure.DbError]}

type StateBytes = {state: lock.State, result: Result[Bytes, failure.DbError]}
type StateMap = {state: lock.State, result: Result[Map[Bytes], failure.DbError]}
type Locked = {database: Database, result: Result[Unit, failure.DbError]}
type CommitOutcome = {database: Database, result: Result[Unit, failure.DbError]}
type StateUnit = {state: lock.State, result: Result[Unit, failure.DbError]}
type WalMaterial = {snapshot: cpage.Snapshot, schema_cookie: Int}
type WalReadOutcome = {state: lock.State, result: Result[WalMaterial, failure.DbError]}
type WalSession = {wal: wal_write.Wal, wal_handle: model.Handle, shm_handle: model.Handle}
type WalSessionOpen = {state: lock.State, session: WalSession?, result: Result[Unit, failure.DbError]}

pure map_io(operation: Str, error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked"),
    model.IoError.Full {..} => failure.DbError.Full(message: "database is full"),
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message),
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message),
    model.IoError.NotFound {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message)
  }
}

pure map_open_error(error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message),
    model.IoError.Full {..} => failure.DbError.Full(message: "database is full"),
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked"),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: "open database", message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    else => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)
  }
}

pure to_db_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error")
  }
}

pure sidecar(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

pure journal_path_for(path: Path) -> Path {
  sidecar(path, "-journal")
}

pure wal_path_for(path: Path) -> Path {
  sidecar(path, "-wal")
}

pure shm_path_for(path: Path) -> Path {
  sidecar(path, "-shm")
}

pure header_is_wal(decoded: header.DbHeader) -> Bool {
  decoded.read_version == 2 or decoded.write_version == 2
}

pure with_state(db: Database, state: lock.State) -> Database {
  var next = db
  next.state = state
  next
}

pure with_connection(db: Database, connection: conn.Connection) -> Database {
  var next = db
  next.connection = connection
  next
}

pure with_store(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

pure busy_timeout(connection: conn.Connection) -> Int {
  pragma.decode(connection.pragmas).busy_timeout
}

pure same_generation(left: cpage.Generation, right: cpage.Generation) -> Bool {
  left.change_counter == right.change_counter and left.page_count == right.page_count and left.wal_frame == right.wal_frame and same_optional_bytes(left.wal_salt, right.wal_salt)
}

pure same_optional_bytes(left: Bytes?, right: Bytes?) -> Bool {
  if left == null { return right == null }
  if right == null { return false }
  let a = left
  let b = right
  a == b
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

pure level_rank(level: transaction.LockLevel) -> Int {
  match level {
    transaction.Unlocked => 0,
    transaction.Shared => 1,
    transaction.Reserved => 2,
    transaction.Pending => 3,
    transaction.Exclusive => 4
  }
}

proc lock_to(db: Database, target: transaction.LockLevel, timeout_ms: Int) -> Locked {
  let ops = hostfile.host_operations()
  let call = lock.lock_with_timeout(ops, db.state, target, timeout_ms)
  Locked(database: with_state(db, call.state), result: call.result)
}

pure retry_delay(attempt: Int) -> Int {
  if attempt == 0 { return 1 }
  if attempt == 1 { return 2 }
  if attempt == 2 { return 5 }
  if attempt == 3 { return 10 }
  if attempt == 4 { return 15 }
  if attempt == 5 { return 20 }
  if attempt < 9 { return 25 }
  if attempt < 11 { return 50 }
  100
}

proc acquire_write_intent(db: Database, timeout_ms: Int) -> Locked {
  let started_call = time.monotonic()
  let started = match started_call {
    Ok(value) => value,
    Err(error) => { return Locked(database: db, result: Err(failure.DbError.Io(operation: "busy clock", message: error.message))) }
  }
  var current = db
  var attempt = 0
  loop {
    if current.state.level != transaction.Unlocked {
      let released = release_all(current)
      current = with_state(current, released.state)
      match released.result {
        Err(error) => { return Locked(database: current, result: Err(error)) },
        Ok(_) => {}
      }
    }
    let prepared = prepare_lock(current, 0, true)
    current = prepared.database
    var should_wait = false
    match prepared.result {
      Ok(_) => {
        let reserved = acquire_reserved(current, 0)
        current = reserved.database
        match reserved.result {
          Ok(_) => { return Locked(database: current, result: Ok(())) },
          Err(error) => match error {
            failure.DbError.Busy {..} => { should_wait = true },
            else => { return Locked(database: current, result: Err(error)) }
          }
        }
      },
      Err(error) => match error {
        failure.DbError.Busy {..} => { should_wait = true },
        else => { return Locked(database: current, result: Err(error)) }
      }
    }
    if should_wait {
      let released = release_all(current)
      current = with_state(current, released.state)
      match released.result {
        Err(error) => { return Locked(database: current, result: Err(error)) },
        Ok(_) => {}
      }
    }
    let now_call = time.monotonic()
    let now = match now_call {
      Ok(value) => value,
      Err(error) => { return Locked(database: current, result: Err(failure.DbError.Io(operation: "busy clock", message: error.message))) }
    }
    let elapsed = (now - started) / 1000000
    if elapsed >= timeout_ms {
      return Locked(database: current, result: Err(failure.DbError.Busy(message: "database is locked")))
    }
    let remaining = timeout_ms - elapsed
    let wanted = retry_delay(attempt)
    let sleep_ms = if wanted < remaining { wanted } else { remaining }
    match time.sleep(time.millis(sleep_ms)) {
      Ok(_) => { attempt += 1 },
      Err(error) => { return Locked(database: current, result: Err(failure.DbError.Io(operation: "busy sleep", message: error.message))) }
    }
  }
  Locked(database: current, result: Err(failure.DbError.Busy(message: "database is locked")))
}

proc acquire_shared(db: Database, timeout_ms: Int) -> Locked {
  if level_rank(db.state.level) >= level_rank(transaction.Shared) {
    return Locked(database: db, result: Ok(()))
  }
  lock_to(db, transaction.Shared, timeout_ms)
}

proc acquire_reserved(db: Database, timeout_ms: Int) -> Locked {
  if level_rank(db.state.level) >= level_rank(transaction.Reserved) {
    return Locked(database: db, result: Ok(()))
  }
  let shared = acquire_shared(db, timeout_ms)
  match shared.result {
    Err(error) => Locked(database: shared.database, result: Err(error)),
    Ok(_) => {
      if level_rank(shared.database.state.level) >= level_rank(transaction.Reserved) {
        return Locked(database: shared.database, result: Ok(()))
      }
      lock_to(shared.database, transaction.Reserved, timeout_ms)
    }
  }
}

proc acquire_exclusive(db: Database, timeout_ms: Int) -> Locked {
  if level_rank(db.state.level) >= level_rank(transaction.Exclusive) {
    return Locked(database: db, result: Ok(()))
  }
  let reserved = acquire_reserved(db, timeout_ms)
  match reserved.result {
    Err(error) => Locked(database: reserved.database, result: Err(error)),
    Ok(_) => {
      if level_rank(reserved.database.state.level) >= level_rank(transaction.Exclusive) {
        return Locked(database: reserved.database, result: Ok(()))
      }
      lock_to(reserved.database, transaction.Exclusive, timeout_ms)
    }
  }
}

proc release_all(db: Database) -> StateUnit {
  let ops = hostfile.host_operations()
  if db.state.level == transaction.Unlocked {
    return StateUnit(state: db.state, result: Ok(()))
  }
  let call = lock.unlock(ops, db.state, transaction.Unlocked)
  StateUnit(state: call.state, result: call.result)
}

proc recover_journal(db: Database, timeout_ms: Int) -> Locked {
  let ops = hostfile.host_operations()
  let limits = db.connection.limits
  let first = journal.recover(ops, db.state, db.journal_path, limits)
  let current = with_state(db, first.state)
  match first.result {
    Ok(_) => Locked(database: current, result: Ok(())),
    Err(error) => match error {
      failure.DbError.Busy {..} => {
        if timeout_ms <= 0 {
          return Locked(database: current, result: Err(error))
        }
        let waited = lock_to(current, transaction.Exclusive, timeout_ms)
        match waited.result {
          Err(lock_error) => Locked(database: waited.database, result: Err(lock_error)),
          Ok(_) => {
            let second = journal.recover(ops, waited.database.state, waited.database.journal_path, limits)
            let after = with_state(waited.database, second.state)
            match second.result {
              Ok(_) => Locked(database: after, result: Ok(())),
              Err(second_error) => Locked(database: after, result: Err(second_error))
            }
          }
        }
      },
      else => Locked(database: current, result: Err(error))
    }
  }
}

proc load_fresh(db: Database, state: lock.State) -> Result[Database, failure.DbError] {
  let fresh = space.new_database(FRESH_PAGE_SIZE)?
  let snapshot = cpage.Snapshot(
    path: db.path,
    base: fresh.base,
    format: fresh.format,
    page_count: fresh.page_count,
    overlay: fresh.overlay,
    frames: fresh.frames,
    wal_path: fresh.wal_path,
  )
  let loaded = catalog.load(snapshot, db.connection.limits)?
  var connection = db.connection
  connection.snapshot = snapshot
  connection.schema = loaded
  var next = db
  next.state = state
  next.connection = connection
  Ok(next)
}

proc read_header_bytes(ops: model.Ops, state_in: lock.State, handle: model.Handle, length: Int) -> StateBytes {
  var state = state_in
  var collected = bytes.from_text("")
  var read = 0
  while read < length {
    let call = ops.read(state.store, handle, read, length - read)
    state = with_store(state, call.store)
    let chunk = match call.result {
      Ok(value) => value,
      Err(error) => {
        return StateBytes(state: state, result: Err(map_io("read header", error)))
      }
    }
    if chunk.len() == 0 { break }
    collected = bytes.concat([collected, chunk])
    read += chunk.len()
  }
  StateBytes(state: state, result: Ok(collected))
}

proc read_page_images(ops: model.Ops, state_in: lock.State, handle: model.Handle, page_count: Int, page_size: Int) -> StateMap {
  var state = state_in
  var pages: Map[Bytes] = {}
  var number = 1
  while number <= page_count {
    let offset = (number - 1) * page_size
    var collected = bytes.from_text("")
    var read = 0
    while read < page_size {
      let call = ops.read(state.store, handle, offset + read, page_size - read)
      state = with_store(state, call.store)
      let chunk = match call.result {
        Ok(value) => value,
        Err(error) => { return StateMap(state: state, result: Err(map_io("read page", error))) }
      }
      if chunk.len() == 0 { break }
      collected = bytes.concat([collected, chunk])
      read += chunk.len()
    }
    if collected.len() != page_size {
      return StateMap(state: state, result: Err(failure.DbError.Corrupt(page: number, message: f"page {number} has {collected.len()} bytes, expected {page_size}")))
    }
    pages[f"{number}"] = collected
    number += 1
  }
  StateMap(state: state, result: Ok(pages))
}

proc close_sidecar(ops: model.Ops, handle: model.Handle, what: Str, first_in: failure.DbError?) -> failure.DbError? {
  var first = first_in
  match ops.close(model.HostStore, handle).result {
    Ok(_) => {},
    Err(error) => if first == null { first = map_io(what, error) }
  }
  first
}

proc materialize_wal(ops: model.Ops, state: lock.State, db_path: Path, limits: transaction.Limits, timeout_ms: Int) -> WalReadOutcome {
  let wal_call = ops.open(model.HostStore, wal_path_for(db_path), model.OpenOptions(writable: true, create: true))
  let wal_handle = match wal_call.result {
    Ok(handle) => handle,
    Err(error) => { return WalReadOutcome(state: state, result: Err(map_io("open WAL", error))) }
  }
  let shm_call = ops.open(model.HostStore, shm_path_for(db_path), model.OpenOptions(writable: true, create: true))
  let shm_handle = match shm_call.result {
    Ok(handle) => handle,
    Err(error) => {
      let _ = ops.close(model.HostStore, wal_handle)
      return WalReadOutcome(state: state, result: Err(map_io("open wal-index", error)))
    }
  }
  let wal_file = match wal_handle {
    model.HostHandle(file) => file,
    else => {
      let _ = ops.close(model.HostStore, shm_handle)
      let _ = ops.close(model.HostStore, wal_handle)
      return WalReadOutcome(state: state, result: Err(failure.DbError.Unsupported(feature: "wal shared mapping", message: "the wal-index requires a host file handle for the shared mapping")))
    }
  }
  let shm_file = match shm_handle {
    model.HostHandle(file) => file,
    else => {
      let _ = ops.close(model.HostStore, shm_handle)
      let _ = ops.close(model.HostStore, wal_handle)
      return WalReadOutcome(state: state, result: Err(failure.DbError.Unsupported(feature: "wal shared mapping", message: "the wal-index requires a host file handle for the shared mapping")))
    }
  }
  let began = wal_read.begin_read(ops, state, wal_file, shm_file, limits, timeout_ms)
  let current_state = began.state
  var failure_error: failure.DbError? = null
  var built: WalMaterial? = null
  match began.result {
    Err(error) => { failure_error = error },
    Ok(_) => {
      if began.snapshot != null {
        let snap = began.snapshot
        var overlay: Map[Bytes] = {}
        var number = 1
        while number <= snap.page_count and failure_error == null {
          match wal_read.read_page(snap, number) {
            Ok(image) => { overlay[f"{number}"] = image },
            Err(error) => { failure_error = error }
          }
          number += 1
        }
        if failure_error == null {
          match overlay.get("1") {
            Ok(page_one) => match header.decode(page_one[..100]) {
              Ok(decoded) => {
                let snapshot = cpage.Snapshot(path: db_path, base: snap.base, format: snap.format, page_count: snap.page_count, overlay: overlay, frames: {}, wal_path: wal_path_for(db_path))
                built = WalMaterial(snapshot: snapshot, schema_cookie: decoded.schema_cookie)
              },
              Err(error) => { failure_error = error }
            },
            Err(_) => { failure_error = failure.DbError.Corrupt(page: 1, message: "WAL snapshot has no page 1") }
          }
        }
        match wal_read.end_read(snap) {
          Ok(_) => {},
          Err(error) => if failure_error == null { failure_error = error }
        }
      } else {
        failure_error = failure.DbError.Misuse(message: "wal read returned no snapshot")
      }
    }
  }
  var first = failure_error
  first = close_sidecar(ops, shm_handle, "close wal-index", first)
  first = close_sidecar(ops, wal_handle, "close WAL", first)
  if first != null {
    let cause = first ?? failure.DbError.Misuse(message: "WAL read failed")
    return WalReadOutcome(state: current_state, result: Err(cause))
  }
  if built != null {
    let material = built
    return WalReadOutcome(state: current_state, result: Ok(material))
  }
  WalReadOutcome(state: current_state, result: Err(failure.DbError.Misuse(message: "WAL snapshot was not built")))
}

proc open_wal_session(ops: model.Ops, state: lock.State, db_path: Path, limits: transaction.Limits, timeout_ms: Int) -> WalSessionOpen {
  let wal_call = ops.open(model.HostStore, wal_path_for(db_path), model.OpenOptions(writable: true, create: true))
  let wal_handle = match wal_call.result {
    Ok(handle) => handle,
    Err(error) => { return WalSessionOpen(state: state, session: null, result: Err(map_io("open WAL", error))) }
  }
  let shm_call = ops.open(model.HostStore, shm_path_for(db_path), model.OpenOptions(writable: true, create: true))
  let shm_handle = match shm_call.result {
    Ok(handle) => handle,
    Err(error) => {
      let _ = ops.close(model.HostStore, wal_handle)
      return WalSessionOpen(state: state, session: null, result: Err(map_io("open wal-index", error)))
    }
  }
  let opened = wal_write.open_wal(ops, state, wal_handle, shm_handle, wal_path_for(db_path), limits, timeout_ms)
  match opened.result {
    Ok(_) => WalSessionOpen(state: opened.wal.state, session: WalSession(wal: opened.wal, wal_handle: wal_handle, shm_handle: shm_handle), result: Ok(())),
    Err(error) => {
      let closed = wal_write.close_wal(ops, opened.wal)
      let _ = ops.close(model.HostStore, shm_handle)
      let _ = ops.close(model.HostStore, wal_handle)
      WalSessionOpen(state: closed.wal.state, session: null, result: Err(error))
    }
  }
}

proc close_wal_session(ops: model.Ops, session: WalSession) -> StateUnit {
  var first: failure.DbError? = null
  let closed = wal_write.close_wal(ops, session.wal)
  match closed.result {
    Ok(_) => {},
    Err(error) => if first == null { first = error }
  }
  first = close_sidecar(ops, session.shm_handle, "close wal-index", first)
  first = close_sidecar(ops, session.wal_handle, "close WAL", first)
  if first != null {
    let cause = first ?? failure.DbError.Misuse(message: "WAL session close failed")
    return StateUnit(state: closed.wal.state, result: Err(cause))
  }
  StateUnit(state: closed.wal.state, result: Ok(()))
}

proc refresh_wal_snapshot(db: Database, state: lock.State, timeout_ms: Int) -> Result[Database, failure.DbError] {
  if state.level == transaction.Unlocked {
    return Err(failure.DbError.Misuse(message: "refreshing a WAL snapshot requires a SHARED lock"))
  }
  let ops = hostfile.host_operations()
  let limits = db.connection.limits
  let got = materialize_wal(ops, state, db.path, limits, timeout_ms)
  match got.result {
    Err(error) => Err(error),
    Ok(material) => {
      let snapshot = material.snapshot
      let existing = db.connection.snapshot
      var connection = db.connection
      connection.journal = transaction.WalJournal
      if existing.frames.len() == 0 and existing.overlay.len() == snapshot.page_count and same_generation(existing.base, snapshot.base) and existing.format.page_size == snapshot.format.page_size and existing.format.usable_size == snapshot.format.usable_size and existing.page_count == snapshot.page_count and db.connection.schema.cookie == material.schema_cookie {
        var same = db
        same.state = got.state
        same.connection = connection
        return Ok(same)
      }
      let loaded = catalog.load(snapshot, limits)?
      connection.snapshot = snapshot
      connection.schema = loaded
      var next = db
      next.state = got.state
      next.connection = connection
      Ok(next)
    }
  }
}

proc refresh_snapshot(db: Database, timeout_ms: Int) -> Result[Database, failure.DbError] {
  let ops = hostfile.host_operations()
  var state = db.state
  let size_call = ops.size(state.store, state.handle)
  state = with_store(state, size_call.store)
  let size = match size_call.result {
    Ok(value) => value,
    Err(error) => { return Err(map_io("size database", error)) }
  }
  if size == 0 {
    let existing = db.connection.snapshot
    if existing.base.change_counter == 1 and existing.base.page_count == 1 and existing.page_count == 1 and existing.format.page_size == FRESH_PAGE_SIZE and existing.overlay.len() > 0 and existing.frames.len() == 0 {
      return Ok(with_state(db, state))
    }
    return load_fresh(db, state)
  }
  let head_len = if size < 100 { size } else { 100 }
  let head_call = read_header_bytes(ops, state, state.handle, head_len)
  state = head_call.state
  let head = match head_call.result {
    Ok(value) => value,
    Err(error) => { return Err(error) }
  }
  let decoded = header.decode(head)?
  if db.connection.mode != conn.OpenReadOnly {
    header.validate_for_write(decoded)?
  }
  if header_is_wal(decoded) {
    return refresh_wal_snapshot(with_state(db, state), state, timeout_ms)
  }
  let page_size = decoded.page_size
  let usable = decoded.usable_size
  let file_pages = size / page_size
  let trusted = decoded.page_count > 0 and decoded.version_valid_for == decoded.change_counter
  let page_count = if trusted { decoded.page_count } else { file_pages }
  if page_count < 1 {
    return Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes has no complete {page_size}-byte page"))
  }
  if size < page_count * page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is shorter than {page_count} pages"))
  }
  let generation = cpage.Generation(change_counter: decoded.change_counter, page_count: page_count, wal_salt: null, wal_frame: 0)
  let existing = db.connection.snapshot
  if existing.overlay.len() == page_count and same_generation(existing.base, generation) and existing.format.page_size == page_size and existing.format.usable_size == usable and existing.page_count == page_count and db.connection.schema.cookie == decoded.schema_cookie {
    var same = with_state(db, state)
    var same_connection = db.connection
    same_connection.journal = if db.connection.journal == transaction.NoJournal { transaction.NoJournal } else { transaction.DeleteJournal }
    same.connection = same_connection
    return Ok(same)
  }
  let images = read_page_images(ops, state, state.handle, page_count, page_size)
  state = images.state
  let overlay = match images.result {
    Ok(value) => value,
    Err(error) => { return Err(error) }
  }
  let snapshot = cpage.Snapshot(
    path: db.path,
    base: generation,
    format: cpage.PageFormat(page_size: page_size, usable_size: usable),
    page_count: page_count,
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
  let loaded = catalog.load(snapshot, db.connection.limits)?
  var connection = db.connection
  connection.journal = if db.connection.journal == transaction.NoJournal { transaction.NoJournal } else { transaction.DeleteJournal }
  connection.snapshot = snapshot
  connection.schema = loaded
  var next = db
  next.state = state
  next.connection = connection
  Ok(next)
}

proc refresh_transaction_frames(connection: conn.Connection, old_snapshot: cpage.Snapshot) -> conn.Connection {
  var next = connection
  var frames: List[conn.SavepointFrame] = []
  for frame in connection.savepoints {
    if same_generation(frame.snapshot.base, old_snapshot.base) and same_overlay(frame.snapshot.overlay, old_snapshot.overlay) {
      frames += [conn.SavepointFrame(name: frame.name, base: frame.base, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)]
    } else {
      frames += [frame]
    }
  }
  next.savepoints = frames
  next
}

proc prepare_lock(db: Database, timeout_ms: Int, allow_recover: Bool) -> Locked {
  let shared = acquire_shared(db, timeout_ms)
  match shared.result {
    Err(error) => Locked(database: shared.database, result: Err(error)),
    Ok(_) => {
      var current = shared.database
      if allow_recover {
        let recovered = recover_journal(current, timeout_ms)
        current = recovered.database
        match recovered.result {
          Err(error) => { return Locked(database: current, result: Err(error)) },
          Ok(_) => {}
        }
      }
      let refreshed = refresh_snapshot(current, timeout_ms)
      match refreshed {
        Err(error) => Locked(database: current, result: Err(error)),
        Ok(value) => Locked(database: value, result: Ok(()))
      }
    }
  }
}

proc resolve_target(path: Path, mode: conn.OpenMode) -> Result[Path, failure.DbError] {
  let present = match path.exists() {
    Ok(value) => value,
    Err(error) => { return Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)) }
  }
  if present {
    match path.resolve() {
      Ok(real) => Ok(real),
      Err(error) => Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
    }
  } else {
    if mode != conn.OpenCreate {
      return Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
    }
    let parent = path.parent() ?? p"."
    let resolved_parent = match parent.resolve() {
      Ok(real) => real,
      Err(error) => { return Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)) }
    }
    Ok(resolved_parent / path.name())
  }
}

pure open_options(mode: conn.OpenMode) -> model.OpenOptions {
  match mode {
    conn.OpenReadOnly => model.OpenOptions(writable: false, create: false),
    conn.OpenReadWrite => model.OpenOptions(writable: true, create: false),
    conn.OpenCreate => model.OpenOptions(writable: true, create: true)
  }
}

## Opens a database file in read-only, read-write or create mode under a durability profile. Durable is the default and keeps DELETE/WAL journaling with crash-consistent recovery; UnsafeNonDurable is an explicit opt-in required for PRAGMA journal_mode = OFF and PRAGMA synchronous = OFF. Loadable extensions are always refused: ExtensionDisabled is the default, and ExtensionEnabled fails closed with SQLite's not authorized refusal before any file is opened or created. A missing file fails with CantOpen unless creating. The file is validated and its schema loaded under a SHARED lock after hot-journal recovery; unsupported files fail before any change.
export proc open(path: Path, mode: conn.OpenMode, limits: transaction.Limits, profile: conn.DurabilityProfile = conn.Durable, extensions: conn.ExtensionLoading = conn.ExtensionDisabled) -> Result[Database, failure.DbError] {
  if extensions == conn.ExtensionEnabled {
    return Err(failure.DbError.Unsupported(feature: "load_extension", message: "not authorized"))
  }
  let target = resolve_target(path, mode)?
  let ops = hostfile.host_operations()
  let opened = ops.open(model.HostStore, target, open_options(mode))
  let handle = match opened.result {
    Ok(value) => value,
    Err(error) => { return Err(map_open_error(error)) }
  }
  let state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let empty_snapshot = cpage.Snapshot(
    path: target,
    base: cpage.Generation(change_counter: 0, page_count: 0, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 4096, usable_size: 4096),
    page_count: 0,
    overlay: {},
    frames: {},
    wal_path: null,
  )
  let placeholder = conn.Connection(mode: mode, snapshot: empty_snapshot, schema: cschema.Schema(cookie: 0, tables: {}, views: {}, triggers: {}), state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits, foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: pragma.encode(pragma.defaults(profile)), attached: [])
  let seed = Database(path: target, journal_path: journal_path_for(target), state: state, connection: placeholder)
  let prepared = prepare_lock(seed, 0, true)
  var prepared_db = prepared.database
  match prepared.result {
    Err(error) => {
      let released = release_all(prepared_db)
      let _ = ops.close(released.state.store, released.state.handle)
      return Err(error)
    },
    Ok(_) => {}
  }
  let released = release_all(prepared_db)
  let db = with_state(prepared_db, released.state)
  match released.result {
    Ok(_) => Ok(db),
    Err(error) => {
      let _ = ops.close(db.state.store, db.state.handle)
      Err(error)
    }
  }
}

## Closes the database handle and releases its locks. An uncommitted transaction is discarded.
export proc close(database: Database) -> Result[Unit, failure.DbError] {
  let ops = hostfile.host_operations()
  let released = release_all(database)
  let closed = ops.close(released.state.store, released.state.handle)
  match closed.result {
    Err(error) => Err(map_io("close database", error)),
    Ok(_) => match released.result {
      Ok(_) => Ok(()),
      Err(error) => Err(error)
    }
  }
}

proc materialize_execution(execution: conn.Execution) -> Result[StepResult, failure.DbError] {
  var rows: List[List[value.Value]] = []
  if execution.cursor.columns.len() > 0 {
    let attempt = try {
      for row in execution.cursor.rows {
        rows += [row]
      }
      Ok(())
    }
    match attempt {
      Ok(_) => {}
      Err(error) => { return Err(to_db_error(error)) }
    }
  }
  Ok(StepResult(connection: execution.connection, columns: execution.cursor.columns, rows: rows))
}

proc check_journal_mode(after: conn.Connection) -> Result[Unit, failure.DbError] {
  if after.journal == transaction.DeleteJournal or after.journal == transaction.WalJournal {
    return Ok(())
  }
  if after.journal == transaction.NoJournal {
    if pragma.durability_of(after) == conn.UnsafeNonDurable {
      return Ok(())
    }
    return Err(failure.DbError.Unsupported(feature: "journal mode", message: "unsupported: journal mode OFF requires the unsafe non-durable connection profile (PRAGMA journal_mode = OFF)"))
  }
  Err(failure.DbError.Unsupported(feature: "journal mode", message: "file databases support only DELETE and WAL journal modes"))
}

proc fresh_generation(committed: cpage.Snapshot) -> cpage.Generation {
  cpage.Generation(change_counter: (committed.base.change_counter + 1) % 4294967296, page_count: committed.page_count, wal_salt: null, wal_frame: 0)
}

proc commit_wal_snapshot(database: Database, connection: conn.Connection, base: cpage.Snapshot, timeout_ms: Int) -> CommitOutcome {
  let ops = hostfile.host_operations()
  var db = database
  if level_rank(db.state.level) < level_rank(transaction.Shared) {
    let shared = lock_to(db, transaction.Shared, timeout_ms)
    db = shared.database
    match shared.result {
      Err(error) => { return CommitOutcome(database: db, result: Err(error)) },
      Ok(_) => {}
    }
  }
  var snapshot = connection.snapshot
  match space.auto_vacuum_commit(snapshot, connection.limits) {
    Ok(next) => { snapshot = next },
    Err(error) => { return CommitOutcome(database: db, result: Err(error)) },
  }
  var delta: Map[Bytes] = {}
  for {key: key, value: image} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value,
      Err(_) => { return CommitOutcome(database: db, result: Err(failure.DbError.Misuse(message: f"overlay page key {key} is not a decimal page number"))) }
    }
    if number > snapshot.page_count {
      return CommitOutcome(database: db, result: Err(failure.DbError.Misuse(message: f"page {number} is outside 1..{snapshot.page_count}")))
    }
    var changed = true
    match base.overlay.get(key) {
      Ok(previous) => if previous == image { changed = false },
      Err(_) => {}
    }
    if changed { delta[key] = image }
  }
  if delta.len() == 0 {
    return CommitOutcome(database: db, result: Ok(()))
  }
  let wal_path = wal_path_for(db.path)
  let delta_snapshot = cpage.Snapshot(path: db.path, base: base.base, format: snapshot.format, page_count: snapshot.page_count, overlay: delta, frames: {}, wal_path: wal_path)
  let opened = open_wal_session(ops, db.state, db.path, connection.limits, timeout_ms)
  db = with_state(db, opened.state)
  var failure_error: failure.DbError? = null
  var built: cpage.Snapshot? = null
  match opened.result {
    Err(error) => { failure_error = error },
    Ok(_) => {
      if opened.session != null {
        let session = opened.session
        let autocheckpoint = pragma.decode(connection.pragmas).wal_autocheckpoint
        let committed = wal_write.commit(ops, session.wal, delta_snapshot, connection.limits, connection.sync, autocheckpoint, null, timeout_ms)
        var updated = session
        updated.wal = committed.wal
        match committed.result {
          Err(error) => { failure_error = error },
          Ok(outcome) => {
            let page_one = match snapshot.overlay.get("1") {
              Ok(value) => value,
              Err(_) => b""
            }
            if page_one.len() < 100 {
              failure_error = failure.DbError.Misuse(message: "committed snapshot has no page 1 overlay")
            } else {
              match header.decode(page_one[..100]) {
                Err(error) => { failure_error = error },
                Ok(decoded) => {
                  var salt: Bytes? = null
                  if outcome.header.max_frame > 0 { salt = outcome.header.salt }
                  let generation = cpage.Generation(change_counter: decoded.change_counter, page_count: snapshot.page_count, wal_salt: salt, wal_frame: outcome.header.max_frame)
                  built = cpage.Snapshot(path: db.path, base: generation, format: snapshot.format, page_count: snapshot.page_count, overlay: snapshot.overlay, frames: {}, wal_path: wal_path)
                }
              }
            }
          }
        }
        let closed = close_wal_session(ops, updated)
        db = with_state(db, closed.state)
        match closed.result {
          Err(error) => if failure_error == null and built == null { failure_error = error },
          Ok(_) => {}
        }
      } else {
        failure_error = failure.DbError.Misuse(message: "wal writer session missing")
      }
    }
  }
  if failure_error != null {
    let cause = failure_error ?? failure.DbError.Misuse(message: "WAL commit failed")
    return CommitOutcome(database: db, result: Err(cause))
  }
  if built != null {
    let committed_snapshot = built
    var finished = connection
    finished.snapshot = committed_snapshot
    return CommitOutcome(database: with_connection(db, finished), result: Ok(()))
  }
  CommitOutcome(database: db, result: Err(failure.DbError.Misuse(message: "WAL commit did not produce a snapshot")))
}

proc commit_snapshot(database: Database, connection: conn.Connection, base: cpage.Snapshot, timeout_ms: Int) -> CommitOutcome {
  if connection.journal == transaction.WalJournal {
    return commit_wal_snapshot(database, connection, base, timeout_ms)
  }
  let ops = hostfile.host_operations()
  let locked = acquire_exclusive(database, timeout_ms)
  let db = locked.database
  match locked.result {
    Err(error) => { return CommitOutcome(database: db, result: Err(error)) },
    Ok(_) => {}
  }
  var snapshot = connection.snapshot
  match space.auto_vacuum_commit(snapshot, connection.limits) {
    Ok(next) => { snapshot = next },
    Err(error) => { return CommitOutcome(database: db, result: Err(error)) },
  }
  var current = db
  if connection.journal == transaction.NoJournal {
    let call = journal.commit_no_journal(ops, db.state, snapshot, connection.limits, connection.sync, pragma.durability_of(connection))
    current = with_state(db, call.state)
    match call.result {
      Err(error) => { return CommitOutcome(database: current, result: Err(error)) },
      Ok(_) => {}
    }
  } else {
    let call = journal.commit(ops, db.state, db.journal_path, snapshot, connection.limits, connection.sync)
    current = with_state(db, call.state)
    match call.result {
      Err(error) => {
        let recovered = recover_journal(current, 0)
        current = recovered.database
        return CommitOutcome(database: current, result: Err(error))
      },
      Ok(_) => {}
    }
  }
  let generation = fresh_generation(snapshot)
  let page_one = match snapshot.overlay.get("1") {
    Ok(value) => value,
    Err(_) => { return CommitOutcome(database: current, result: Err(failure.DbError.Misuse(message: "committed snapshot has no page 1 overlay"))) }
  }
  let previous = match header.decode(page_one[..100]) {
    Ok(value) => value,
    Err(error) => { return CommitOutcome(database: current, result: Err(error)) }
  }
  var next_header = previous
  let next_counter = generation.change_counter
  next_header.change_counter = next_counter
  next_header.page_count = snapshot.page_count
  next_header.version_valid_for = next_counter
  let prefix = match header.encode(next_header) {
    Ok(value) => value,
    Err(error) => { return CommitOutcome(database: current, result: Err(error)) }
  }
  let committed_page_one = bytes.concat([prefix, page_one[100..]])
  var committed_overlay = snapshot.overlay
  committed_overlay["1"] = committed_page_one
  let committed = cpage.Snapshot(
    path: current.path,
    base: generation,
    format: snapshot.format,
    page_count: snapshot.page_count,
    overlay: committed_overlay,
    frames: {},
    wal_path: null,
  )
  var finished = connection
  finished.snapshot = committed
  CommitOutcome(database: with_connection(current, finished), result: Ok(()))
}

proc fail_call(db: Database, connection: conn.Connection, cause: failure.DbError) -> Call {
  Call(database: with_connection(db, connection), result: Err(cause))
}

proc ok_call(db: Database, result: StepResult) -> Call {
  let updated = with_connection(db, result.connection)
  Call(database: updated, result: Ok(result))
}

proc committed_result(ready: StepResult, settled: Database) -> StepResult {
  StepResult(connection: settled.connection, columns: ready.columns, rows: ready.rows)
}

pure is_write_statement(statement: ast.Statement) -> Bool {
  match statement {
    ast.InsertRows(_) => true,
    ast.UpdateRows(_) => true,
    ast.DeleteRows(_) => true,
    ast.MakeTable(_) => true,
    ast.MakeIndex(_) => true,
    ast.MakeView(_) => true,
    ast.MakeTrigger(_) => true,
    ast.MakeVirtual(_) => true,
    ast.Drop(_) => true,
    ast.Alter(_) => true,
    ast.RunVacuum(vacuum) => vacuum.into == null,
    ast.Analyze(_) => true,
    ast.Reindex(_) => true,
    else => false
  }
}

pure pragma_writes_header(item: ast.Pragma) -> Bool {
  if item.argument == null { return false }
  let lower = ascii_lower_name(item.name)
  lower == "application_id" or lower == "auto_vacuum" or lower == "incremental_vacuum" or lower == "page_size" or lower == "schema_version" or lower == "user_version"
}

pure pragma_is_connection_local(item: ast.Pragma) -> Bool {
  let lower = ascii_lower_name(item.name)
  lower == "busy_timeout" or lower == "foreign_keys" or lower == "ignore_check_constraints" or lower == "legacy_alter_table" or lower == "cache_size" or lower == "query_only" or lower == "recursive_triggers" or lower == "trusted_schema" or lower == "temp_store" or lower == "mmap_size" or lower == "wal_autocheckpoint" or lower == "journal_size_limit" or lower == "synchronous" or lower == "journal_mode" or lower == "locking_mode"
}

pure ascii_lower_name(text: Str) -> Str {
  let length = text.byte_len()
  var out: List[Int] = []
  for index in range(length) {
    let byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 {
      out += [byte + 32]
    } else {
      out += [byte]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

proc statement_writes(parsed: ast.Parsed) -> Bool {
  if is_write_statement(parsed.statement) { return true }
  match parsed.statement {
    ast.RunPragma(item) => pragma_writes_header(item),
    else => false
  }
}

proc autocommit_failure(database: Database, active: conn.Connection, next: conn.Connection, cause: failure.DbError, timeout_ms: Int) -> Call {
  var failed = next
  failed.snapshot = active.snapshot
  failed.schema = active.schema
  failed.state = transaction.AutoCommit
  failed.savepoints = []
  let mode_check = check_journal_mode(next)
  match mode_check {
    Err(error) => {
      let released = release_all(database)
      return fail_call(with_state(database, released.state), active, error)
    },
    Ok(_) => {}
  }
  if next.state == transaction.AutoCommit and snapshot_changed(active.snapshot, next.snapshot) {
    let outcome = commit_snapshot(database, next, active.snapshot, timeout_ms)
    let released = release_all(outcome.database)
    let settled = with_state(outcome.database, released.state)
    match outcome.result {
      Ok(_) => return fail_call(settled, settled.connection, cause),
      Err(commit_error) => return fail_call(settled, active, commit_error)
    }
  }
  let released = release_all(database)
  let settled = with_state(database, released.state)
  match released.result {
    Ok(_) => fail_call(settled, if next.state == transaction.AutoCommit { failed } else { active }, cause),
    Err(unlock_error) => fail_call(settled, active, unlock_error)
  }
}

pure pragma_expr_text(argument: ast.Expr) -> Str {
  match argument {
    ast.Column(reference) => reference.name,
    ast.Literal(value.SqlText(data)) => data.decode_lossy(),
    ast.Literal(value.SqlInt(number)) => f"{number}",
    ast.Literal(value.SqlReal(number)) => f"{number}",
    ast.Literal(value.SqlNull) => "",
    ast.Literal(value.SqlBlob(data)) => data.decode_lossy(),
    ast.Unary(ast.Identity, inner) => pragma_expr_text(inner),
    ast.Unary(ast.Negate, inner) => "-" + pragma_expr_text(inner),
    ast.Boolean(flag) => if flag { "1" } else { "0" },
    else => ""
  }
}

proc refresh_after_mode_change(db_in: Database, timeout_ms: Int) -> Locked {
  let ops = hostfile.host_operations()
  var db = db_in
  let released = release_all(db)
  db = with_state(db, released.state)
  match released.result {
    Err(error) => { return Locked(database: db, result: Err(error)) },
    Ok(_) => {}
  }
  let prepared = prepare_lock(db, timeout_ms, true)
  db = prepared.database
  match prepared.result {
    Err(error) => {
      let released_again = release_all(db)
      return Locked(database: with_state(db, released_again.state), result: Err(error))
    },
    Ok(_) => {}
  }
  let settled = release_all(db)
  db = with_state(db, settled.state)
  match settled.result {
    Err(error) => Locked(database: db, result: Err(error)),
    Ok(_) => Locked(database: db, result: Ok(()))
  }
}

proc journal_mode_statement(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  let stepped = engine.step(before, parsed, parameters)
  match stepped {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
    },
    Ok(execution) => {
      let ready = match materialize_execution(execution) {
        Err(error) => { return fail_call(database, before, error) },
        Ok(value) => value
      }
      let target = ready.connection.journal
      if target == before.journal {
        return ok_call(database, ready)
      }
      let off_opted_in = pragma.durability_of(before) == conn.UnsafeNonDurable
      if target != transaction.DeleteJournal and target != transaction.WalJournal {
        if target != transaction.NoJournal or !off_opted_in {
          let message = if target == transaction.NoJournal {
            "unsupported: journal mode OFF requires the unsafe non-durable connection profile (PRAGMA journal_mode = OFF)"
          } else {
            "file databases support only DELETE and WAL journal modes"
          }
          return fail_call(database, before, failure.DbError.Unsupported(feature: "journal mode", message: message))
        }
      }
      if before.state != transaction.AutoCommit {
        let message = if target == transaction.WalJournal {
          "cannot change into wal mode from within a transaction"
        } else if target == transaction.NoJournal {
          "cannot change into off mode from within a transaction"
        } else {
          "cannot change out of wal mode from within a transaction"
        }
        return fail_call(database, before, failure.DbError.Sql(message: message))
      }
      if target == transaction.NoJournal and before.journal == transaction.DeleteJournal {
        let mode_check = check_journal_mode(ready.connection)
        match mode_check {
          Err(error) => { return fail_call(database, before, error) },
          Ok(_) => {}
        }
        return ok_call(database, ready)
      }
      if before.mode == conn.OpenReadOnly {
        return fail_call(database, before, failure.DbError.ReadOnly(message: READONLY_MESSAGE))
      }
      let ops = hostfile.host_operations()
      let timeout_ms = busy_timeout(before)
      var db = database
      let released = release_all(db)
      db = with_state(db, released.state)
      match released.result {
        Err(error) => { return fail_call(db, before, error) },
        Ok(_) => {}
      }
      var transition_error: failure.DbError? = null
      if target == transaction.WalJournal {
        let sized = ops.size(db.state.store, db.state.handle)
        db = with_state(db, with_store(db.state, sized.store))
        let file_size = match sized.result {
          Ok(value) => value,
          Err(error) => { return fail_call(db, before, map_io("size database", error)) }
        }
        if file_size == 0 {
          let committed = commit_snapshot(db, db.connection, db.connection.snapshot, timeout_ms)
          db = committed.database
          match committed.result {
            Err(error) => { transition_error = error },
            Ok(_) => {}
          }
        }
        if transition_error == null {
          let entered = wal_write.enter_wal(ops, db.state, db.journal_path, before.limits, before.sync)
          db = with_state(db, entered.state)
          match entered.result {
            Err(error) => { transition_error = error },
            Ok(_) => {}
          }
        }
      } else if before.journal == transaction.WalJournal {
        let left = wal_write.leave_wal(ops, db.state, wal_path_for(db.path), shm_path_for(db.path), db.journal_path, before.limits, before.sync, timeout_ms)
        db = with_state(db, left.state)
        match left.result {
          Err(error) => { transition_error = error },
          Ok(_) => {}
        }
      }
      if transition_error != null {
        let released_after = release_all(db)
        db = with_state(db, released_after.state)
        let cause = transition_error ?? failure.DbError.Misuse(message: "journal mode transition failed")
        return fail_call(db, before, cause)
      }
      let refreshed = refresh_after_mode_change(db, timeout_ms)
      db = refreshed.database
      match refreshed.result {
        Err(error) => { return fail_call(db, before, error) },
        Ok(_) => {}
      }
      var merged = ready.connection
      merged.snapshot = db.connection.snapshot
      merged.schema = db.connection.schema
      merged.journal = target
      db = with_connection(db, merged)
      ok_call(db, StepResult(connection: merged, columns: ready.columns, rows: ready.rows))
    }
  }
}

proc wal_checkpoint_call(database: Database, item: ast.Pragma) -> Call {
  let before = database.connection
  let columns = ["busy", "log", "checkpointed"]
  var mode: wal_write.CheckpointMode = .Passive
  if item.argument != null {
    let argument = item.argument ?? ast.Literal(value.SqlNull)
    let text = ascii_lower_name(pragma_expr_text(argument))
    if text == "full" {
      mode = .Full
    } else if text == "restart" {
      mode = .Restart
    } else if text == "truncate" {
      mode = .Truncate
    }
  }
  if before.journal != transaction.WalJournal {
    let rows: List[List[value.Value]] = [[value.SqlInt(0), value.SqlInt(-1), value.SqlInt(-1)]]
    return ok_call(database, StepResult(connection: before, columns: columns, rows: rows))
  }
  let ops = hostfile.host_operations()
  let timeout_ms = busy_timeout(before)
  let original_level = database.state.level
  let opened = open_wal_session(ops, database.state, database.path, before.limits, timeout_ms)
  var db = with_state(database, opened.state)
  var failure_error: failure.DbError? = null
  var cp_busy = false
  var cp_log = -1
  var cp_checkpointed = -1
  match opened.result {
    Err(error) => { failure_error = error },
    Ok(_) => {
      if opened.session != null {
        let session = opened.session
        let cp = wal_write.checkpoint(ops, session.wal, mode, before.limits, before.sync, null, timeout_ms)
        var updated = session
        updated.wal = cp.wal
        match cp.result {
          Err(error) => { failure_error = error },
          Ok(outcome) => {
            cp_busy = outcome.busy
            cp_log = outcome.log
            cp_checkpointed = outcome.checkpointed
          }
        }
        let closed = close_wal_session(ops, updated)
        db = with_state(db, closed.state)
        match closed.result {
          Err(error) => if failure_error == null { failure_error = error },
          Ok(_) => {}
        }
      } else {
        failure_error = failure.DbError.Misuse(message: "wal writer session missing")
      }
    }
  }
  if original_level == transaction.Unlocked and db.state.level != transaction.Unlocked {
    let unlocked = lock.unlock(ops, db.state, transaction.Unlocked)
    db = with_state(db, unlocked.state)
    match unlocked.result {
      Err(error) => if failure_error == null { failure_error = error },
      Ok(_) => {}
    }
  }
  if failure_error != null {
    let cause = failure_error ?? failure.DbError.Misuse(message: "wal checkpoint failed")
    return fail_call(db, before, cause)
  }
  let busy_int = if cp_busy { 1 } else { 0 }
  let rows: List[List[value.Value]] = [[value.SqlInt(busy_int), value.SqlInt(cp_log), value.SqlInt(cp_checkpointed)]]
  ok_call(db, StepResult(connection: before, columns: columns, rows: rows))
}

proc local_pragma_statement(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  let stepped = engine.step(before, parsed, parameters)
  match stepped {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
    },
    Ok(execution) => {
      match materialize_execution(execution) {
        Err(error) => fail_call(database, before, error),
        Ok(ready) => {
          let mode_check = check_journal_mode(ready.connection)
          match mode_check {
            Err(error) => fail_call(database, before, error),
            Ok(_) => ok_call(database, ready)
          }
        }
      }
    }
  }
}

proc autocommit_statement(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  let timeout_ms = busy_timeout(before)
  match parsed.statement {
    ast.RunPragma(item) => if pragma_is_connection_local(item) {
      return local_pragma_statement(database, parsed, parameters)
    },
    else => {}
  }
  var db = database
  if statement_writes(parsed) and before.mode != conn.OpenReadOnly {
    let locked = acquire_write_intent(database, timeout_ms)
    db = locked.database
    match locked.result {
      Err(error) => {
        let released = release_all(db)
        return fail_call(with_state(db, released.state), db.connection, error)
      },
      Ok(_) => {}
    }
  } else {
    let prepared = prepare_lock(database, timeout_ms, true)
    db = prepared.database
    match prepared.result {
      Err(error) => {
        let released = release_all(db)
        return fail_call(with_state(db, released.state), before, error)
      },
      Ok(_) => {}
    }
  }
  let active = db.connection
  let step_result = engine.step(db.connection, parsed, parameters)
  match step_result {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => {
        autocommit_failure(db, active, next, cause, timeout_ms)
      }
    },
    Ok(execution) => {
      let materialized = materialize_execution(execution)
      match materialized {
        Err(error) => autocommit_failure(db, active, db.connection, error, timeout_ms),
        Ok(ready) => {
          let mode_check = check_journal_mode(ready.connection)
          match mode_check {
            Err(error) => {
              let released = release_all(db)
              return fail_call(with_state(db, released.state), active, error)
            },
            Ok(_) => {}
          }
          if snapshot_changed(active.snapshot, ready.connection.snapshot) {
            let outcome = commit_snapshot(db, ready.connection, active.snapshot, timeout_ms)
            let released = release_all(outcome.database)
            let settled = with_state(outcome.database, released.state)
            match outcome.result {
              Ok(_) => {
                match released.result {
                  Ok(_) => ok_call(settled, committed_result(ready, settled)),
                  Err(error) => fail_call(settled, settled.connection, error)
                }
              },
              Err(error) => {
                var restored = active
                restored.changes = 0
                fail_call(settled, restored, error)
              }
            }
          } else {
            let released = release_all(db)
            let settled = with_state(db, released.state)
            match released.result {
              Ok(_) => ok_call(settled, ready),
              Err(error) => fail_call(settled, ready.connection, error)
            }
          }
        }
      }
    }
  }
}

proc begin_control(database: Database, parsed: ast.Parsed, parameters: List[value.Value], mode: ast.BeginMode) -> Call {
  let before = database.connection
  if before.state != transaction.AutoCommit {
    let stepped = engine.step(before, parsed, parameters)
    match stepped {
      Err(failed) => match failed {
        engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
      },
      Ok(execution) => {
        match materialize_execution(execution) {
          Ok(ready) => ok_call(database, ready),
          Err(error) => fail_call(database, before, error)
        }
      }
    }
  } else {
    let timeout_ms = busy_timeout(before)
    var db = database
    if db.state.level != transaction.Unlocked {
      let released = release_all(db)
      db = with_state(db, released.state)
      match released.result {
        Err(error) => { return fail_call(db, before, error) },
        Ok(_) => {}
      }
    }
    var locked = false
    match mode {
      ast.BeginDeferred => {},
      ast.BeginImmediate => {
        if before.mode == conn.OpenReadOnly {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), before, failure.DbError.ReadOnly(message: READONLY_MESSAGE))
        }
        let acquired = acquire_write_intent(db, timeout_ms)
        db = acquired.database
        match acquired.result {
          Ok(_) => { locked = true },
          Err(error) => {
            let released = release_all(db)
            return fail_call(with_state(db, released.state), before, error)
          }
        }
      },
      ast.BeginExclusive => {
        if before.mode == conn.OpenReadOnly {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), before, failure.DbError.ReadOnly(message: READONLY_MESSAGE))
        }
        let acquired = acquire_write_intent(db, timeout_ms)
        db = acquired.database
        match acquired.result {
          Ok(_) => {
            let exclusive = lock_to(db, transaction.Exclusive, timeout_ms)
            db = exclusive.database
            match exclusive.result {
              Ok(_) => { locked = true },
              Err(error) => {
                let released = release_all(db)
                return fail_call(with_state(db, released.state), before, error)
              }
            }
          },
          Err(error) => {
            let released = release_all(db)
            return fail_call(with_state(db, released.state), before, error)
          }
        }
      }
    }
    if locked {
      let recovered = recover_journal(db, timeout_ms)
      db = recovered.database
      match recovered.result {
        Err(error) => {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), before, error)
        },
        Ok(_) => {}
      }
      let refreshed = refresh_snapshot(db, timeout_ms)
      match refreshed {
        Ok(value) => { db = value },
        Err(error) => {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), before, error)
        }
      }
    }
    let stepped = engine.step(db.connection, parsed, parameters)
    match stepped {
      Err(failed) => match failed {
        engine.StatementFailure.Failed {connection: next, cause} => {
          let released = release_all(db)
          fail_call(with_state(db, released.state), before, cause)
        }
      },
      Ok(execution) => {
        let materialized = materialize_execution(execution)
        match materialized {
          Err(error) => {
            let released = release_all(db)
            fail_call(with_state(db, released.state), before, error)
          },
          Ok(ready) => ok_call(db, ready)
        }
      }
    }
  }
}

proc transaction_statement(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let starting = database.connection
  let timeout_ms = busy_timeout(starting)
  var db = database
  if level_rank(db.state.level) < level_rank(transaction.Shared) {
    let old_snapshot = starting.snapshot
    if statement_writes(parsed) and starting.mode != conn.OpenReadOnly {
      let locked = acquire_write_intent(db, timeout_ms)
      db = locked.database
      match locked.result {
        Err(error) => {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), db.connection, error)
        },
        Ok(_) => {}
      }
    } else {
      let prepared = prepare_lock(db, timeout_ms, true)
      db = prepared.database
      match prepared.result {
        Err(error) => {
          let released = release_all(db)
          return fail_call(with_state(db, released.state), starting, error)
        },
        Ok(_) => {}
      }
    }
    let refreshed = refresh_transaction_frames(db.connection, old_snapshot)
    db = with_connection(db, refreshed)
  }
  let active = db.connection
  if statement_writes(parsed) and db.connection.mode != conn.OpenReadOnly and level_rank(db.state.level) < level_rank(transaction.Reserved) {
    let reserved = acquire_reserved(db, 0)
    db = reserved.database
    match reserved.result {
      Err(error) => { return fail_call(db, active, error) },
      Ok(_) => {}
    }
  }
  let base_frame = if db.connection.savepoints.len() > 0 { db.connection.savepoints[0].snapshot } else { db.connection.snapshot }
  let base_schema = if db.connection.savepoints.len() > 0 { db.connection.savepoints[0].schema } else { db.connection.schema }
  let stepped = engine.step(db.connection, parsed, parameters)
  match stepped {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => {
        if next.state == transaction.AutoCommit {
          let released = release_all(db)
          let settled = with_state(db, released.state)
          return fail_call(settled, next, cause)
        }
        fail_call(db, next, cause)
      }
    },
    Ok(execution) => {
      let materialized = materialize_execution(execution)
      match materialized {
        Err(error) => fail_call(db, active, error),
        Ok(ready) => {
          let mode_check = check_journal_mode(ready.connection)
          match mode_check {
            Err(error) => { return fail_call(db, active, error) },
            Ok(_) => {}
          }
          var settled_connection = ready.connection
          if active.journal == transaction.NoJournal {
            match parsed.statement {
              ast.RollbackTo(_) => {
                settled_connection.snapshot = active.snapshot
                settled_connection.schema = active.schema
                settled_connection.attached = active.attached
              },
              else => {}
            }
          }
          if settled_connection.state == transaction.AutoCommit {
            var ending = settled_connection
            ending.savepoints = []
            let anchor = if ending.journal == transaction.NoJournal { active.snapshot } else { base_frame }
            let anchor_schema = if ending.journal == transaction.NoJournal { active.schema } else { base_schema }
            if snapshot_changed(anchor, ending.snapshot) {
              let outcome = commit_snapshot(db, ending, anchor, timeout_ms)
              match outcome.result {
                Ok(_) => {
                  let released = release_all(outcome.database)
                  let settled = with_state(outcome.database, released.state)
                  let ready_result = StepResult(connection: ending, columns: ready.columns, rows: ready.rows)
                  return ok_call(settled, committed_result(ready_result, settled))
                },
                Err(error) => {
                  match error {
                    failure.DbError.Busy {..} => {
                      return fail_call(outcome.database, db.connection, error)
                    },
                    failure.DbError.BusySnapshot {..} => {
                      return fail_call(outcome.database, db.connection, error)
                    },
                    else => {
                      let released = release_all(outcome.database)
                      let settled = with_state(outcome.database, released.state)
                      var rolled = db.connection
                      rolled.snapshot = anchor
                      rolled.schema = anchor_schema
                      rolled.state = transaction.AutoCommit
                      rolled.savepoints = []
                      return fail_call(settled, rolled, error)
                    }
                  }
                }
              }
            } else {
              let released = release_all(db)
              let settled = with_state(db, released.state)
              return ok_call(with_connection(settled, ending), StepResult(connection: ending, columns: ready.columns, rows: ready.rows))
            }
          }
          if active.journal == transaction.NoJournal and snapshot_changed(active.snapshot, settled_connection.snapshot) {
            let outcome = commit_snapshot(db, settled_connection, active.snapshot, timeout_ms)
            match outcome.result {
              Ok(_) => {
                let finished = outcome.database.connection
                return ok_call(outcome.database, StepResult(connection: finished, columns: ready.columns, rows: ready.rows))
              },
              Err(error) => {
                let released = release_all(outcome.database)
                let settled = with_state(outcome.database, released.state)
                return fail_call(settled, active, error)
              }
            }
          }
          let updated = with_connection(db, settled_connection)
          ok_call(updated, StepResult(connection: settled_connection, columns: ready.columns, rows: ready.rows))
        }
      }
    }
  }
}

proc commit_control(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  if before.state == transaction.AutoCommit {
    let stepped = engine.step(before, parsed, parameters)
    match stepped {
      Err(failed) => match failed {
        engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
      },
      Ok(execution) => {
        match materialize_execution(execution) {
          Ok(ready) => ok_call(database, ready),
          Err(error) => fail_call(database, before, error)
        }
      }
    }
  } else {
    if before.journal == transaction.NoJournal {
      let stepped = engine.step(before, parsed, parameters)
      match stepped {
        Err(failed) => match failed {
          engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
        },
        Ok(execution) => {
          match materialize_execution(execution) {
            Err(error) => fail_call(database, before, error),
            Ok(ready) => {
              let released = release_all(database)
              let settled = with_state(database, released.state)
              ok_call(settled, ready)
            }
          }
        }
      }
    } else {
    let timeout_ms = busy_timeout(before)
    let base_frame = if before.savepoints.len() > 0 { before.savepoints[0].snapshot } else { before.snapshot }
    let base_schema = if before.savepoints.len() > 0 { before.savepoints[0].schema } else { before.schema }
    if !snapshot_changed(base_frame, before.snapshot) {
      let stepped = engine.step(before, parsed, parameters)
      match stepped {
        Err(failed) => match failed {
          engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
        },
        Ok(execution) => {
          let materialized = materialize_execution(execution)
          match materialized {
            Err(error) => fail_call(database, before, error),
            Ok(ready) => {
              let released = release_all(database)
              let settled = with_state(database, released.state)
              ok_call(settled, ready)
            }
          }
        }
      }
    } else {
      var db = database
      if before.journal == transaction.WalJournal {
        if level_rank(db.state.level) < level_rank(transaction.Shared) {
          let shared = lock_to(db, transaction.Shared, timeout_ms)
          db = shared.database
          match shared.result {
            Err(error) => { return fail_call(db, before, error) },
            Ok(_) => {}
          }
        }
      } else {
        let locked = acquire_exclusive(database, timeout_ms)
        db = locked.database
        match locked.result {
          Err(error) => { return fail_call(db, before, error) },
          Ok(_) => {}
        }
      }
      let stepped = engine.step(db.connection, parsed, parameters)
      match stepped {
        Err(failed) => match failed {
          engine.StatementFailure.Failed {connection: next, cause} => fail_call(db, next, cause)
        },
        Ok(execution) => {
          let materialized = materialize_execution(execution)
          match materialized {
            Err(error) => {
              let released = release_all(db)
              return fail_call(with_state(db, released.state), before, error)
            },
            Ok(ready) => {
              let outcome = commit_snapshot(db, ready.connection, base_frame, timeout_ms)
              match outcome.result {
                Ok(_) => {
                  let released = release_all(outcome.database)
                  let settled = with_state(outcome.database, released.state)
                  ok_call(settled, committed_result(ready, settled))
                },
                Err(error) => {
                  match error {
                    failure.DbError.Busy {..} => fail_call(outcome.database, before, error),
                    failure.DbError.BusySnapshot {..} => fail_call(outcome.database, before, error),
                    else => {
                      let released = release_all(outcome.database)
                      let settled = with_state(outcome.database, released.state)
                      var rolled = before
                      rolled.snapshot = base_frame
                      rolled.schema = base_schema
                      rolled.state = transaction.AutoCommit
                      rolled.savepoints = []
                      fail_call(settled, rolled, error)
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    }
  }
}

proc rollback_control(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  let stepped = engine.step(before, parsed, parameters)
  match stepped {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
    },
    Ok(execution) => {
      let materialized = materialize_execution(execution)
      match materialized {
        Err(error) => fail_call(database, before, error),
        Ok(ready) => {
          var kept = ready.connection
          if before.journal == transaction.NoJournal {
            kept.snapshot = before.snapshot
            kept.schema = before.schema
            kept.attached = before.attached
          }
          let released = release_all(database)
          let settled = with_state(database, released.state)
          ok_call(settled, StepResult(connection: kept, columns: ready.columns, rows: ready.rows))
        }
      }
    }
  }
}

proc savepoint_control(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  let before = database.connection
  if before.state == transaction.AutoCommit {
    let stepped = engine.step(before, parsed, parameters)
    match stepped {
      Err(failed) => match failed {
        engine.StatementFailure.Failed {connection: next, cause} => fail_call(database, next, cause)
      },
      Ok(execution) => {
        let materialized = materialize_execution(execution)
        match materialized {
          Err(error) => fail_call(database, before, error),
          Ok(ready) => ok_call(database, ready)
        }
      }
    }
  } else {
    transaction_statement(database, parsed, parameters)
  }
}

## Runs one parsed statement over a file-backed connection: refreshes the snapshot when another process changed the file, takes SHARED, RESERVED and EXCLUSIVE locks with the connection's busy_timeout, commits autocommit changes and COMMIT/RELEASE endings through a rollback journal or WAL frames, runs journal-mode switches and WAL checkpoints, and leaves the connection and locks in the state SQLite leaves after a failure.
export proc step(database: Database, parsed: ast.Parsed, parameters: List[value.Value]) -> Call {
  match parsed.statement {
    ast.RunPragma(item) => {
      let schema_ok = item.schema == null or ascii_lower_name(item.schema ?? "") == "main"
      if schema_ok {
        let lower = ascii_lower_name(item.name)
        if lower == "journal_mode" and item.argument != null {
          return journal_mode_statement(database, parsed, parameters)
        }
        if lower == "wal_checkpoint" {
          return wal_checkpoint_call(database, item)
        }
      }
    },
    else => {}
  }
  match parsed.statement {
    ast.Begin(mode) => begin_control(database, parsed, parameters, mode),
    ast.Commit => commit_control(database, parsed, parameters),
    ast.RollbackAll => rollback_control(database, parsed, parameters),
    ast.Savepoint(_) => savepoint_control(database, parsed, parameters),
    ast.Release(_) => savepoint_control(database, parsed, parameters),
    ast.RollbackTo(_) => savepoint_control(database, parsed, parameters),
    else => if database.connection.state == transaction.AutoCommit {
      autocommit_statement(database, parsed, parameters)
    } else {
      transaction_statement(database, parsed, parameters)
    }
  }
}
