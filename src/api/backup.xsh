##! Online backup and VACUUM INTO for file-backed databases. backup_file copies one committed state of a source database while writers are active: it takes a SHARED lock, recovers a hot journal when recovery is possible, reads every committed page under that lock, releases the source, writes a temporary path beside the target, syncs it and publishes it by atomic rename. A failure or crash before the rename leaves the target absent or unchanged. vacuum_into_file builds a compacted database from the same committed state: free pages are dropped, page numbers are remapped, cells are repacked, the schema table is rebuilt with new root pages, page 1 keeps the source settings with the schema cookie advanced by one and the change counter reset to one, and the result is published only if the target does not exist or is a zero-length file, matching SQLite's VACUUM INTO. Source files in WAL mode fail closed in both operations; VACUUM INTO also refuses auto-vacuum sources before any target change while backup copies them byte for byte. The snapshot exports expose the same operations to engine connections, including VACUUM INTO's read-only source and transaction checks and the exact SQLite error messages.

use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.contracts.value
use src.io.file as hostfile
use src.io.journal as journal
use src.io.lock
use src.io.model as model
use src.storage.codec.header
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.codec.varint
use src.storage.space
use src.storage.tree.source
use src.storage.tree.table as tree_table
use src.storage.tree.table_write
use src.storage.tree.types as tree

## A backup or vacuum operation over a fault-model store, carrying the store it leaves behind.
export type BackupCall = {store: model.Store, result: Result[Unit, failure.DbError]}

type LoadedSource = {store: model.Store, result: Result[page.Snapshot, failure.DbError]}
type DropCall = {store: model.Store, result: Result[Unit, failure.DbError]}
type WriteCall = {store: model.Store, result: Result[Unit, failure.DbError]}
enum SourceOpen { SourceOpened(model.Handle), SourceMissing }
type OpenedSource = {store: model.Store, opened: SourceOpen, result: Result[Unit, failure.DbError]}
type StateBytesCall = {state: lock.State, result: Result[Bytes, failure.DbError]}
type StateIntCall = {state: lock.State, result: Result[Int, failure.DbError]}
type StateUnitCall = {state: lock.State, result: Result[Unit, failure.DbError]}
type ProbeResult = {store: model.Store, state: TargetState, result: Result[Unit, failure.DbError]}
enum TargetState { TargetAbsent, TargetEmpty, TargetOccupied }
type SchemaEntry = {rowid: Int, root: Int, fields: List[value.Value]}
type Assigned = {mapping: Map[Int], last: Int}

const CANT_OPEN_MESSAGE = "unable to open database file"
const FULL_MESSAGE = "database or disk is full"
const EXISTS_MESSAGE = "output file already exists"
const READONLY_MESSAGE = "attempt to write a readonly database"
const DISTINCT_MESSAGE = "source and destination must be distinct"
const TRANSACTION_MESSAGE = "cannot VACUUM from within a transaction"
const NON_TEXT_MESSAGE = "non-text filename"
const FRESH_PAGE_SIZE = 4096
const BUILD_DIRTY_PAGES = 1000000

pure map_source_open(error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.NotFound {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Invalid {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.ReadOnly {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Full {..} => failure.DbError.Full(message: FULL_MESSAGE),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: "open source", message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    else => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)
  }
}

pure map_target_open(error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.NotFound {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Invalid {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Full {..} => failure.DbError.Full(message: FULL_MESSAGE),
    model.IoError.ReadOnly {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: "open target", message: message),
    model.IoError.Exists {..} => failure.DbError.Sql(message: EXISTS_MESSAGE),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    else => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)
  }
}

pure map_io(operation: Str, error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked"),
    model.IoError.Full {..} => failure.DbError.Full(message: FULL_MESSAGE),
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message),
    model.IoError.ReadOnly {..} => failure.DbError.ReadOnly(message: READONLY_MESSAGE),
    model.IoError.NotFound {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file operations", message: message),
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message)
  }
}

pure map_rename(error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.Exists {..} => failure.DbError.Sql(message: EXISTS_MESSAGE),
    model.IoError.NotFound {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Invalid {..} => failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE),
    model.IoError.Full {..} => failure.DbError.Full(message: FULL_MESSAGE),
    model.IoError.ReadOnly {..} => failure.DbError.ReadOnly(message: READONLY_MESSAGE),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: "rename target", message: message),
    else => failure.DbError.Io(operation: "rename target", message: "rename failed")
  }
}

pure sidecar_path(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

pure with_store(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

proc open_source(ops: model.Ops, store_in: model.Store, source: Path) -> OpenedSource {
  let first = ops.open(store_in, source, model.OpenOptions(writable: true, create: false))
  match first.result {
    Ok(handle) => OpenedSource(store: first.store, opened: SourceOpened(handle), result: Ok(())),
    Err(error) => match error {
      model.IoError.NotFound {..} => OpenedSource(store: first.store, opened: SourceMissing, result: Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))),
      else => {
        let second = ops.open(first.store, source, model.OpenOptions(writable: false, create: false))
        match second.result {
          Ok(handle) => OpenedSource(store: second.store, opened: SourceOpened(handle), result: Ok(())),
          Err(second_error) => OpenedSource(store: second.store, opened: SourceMissing, result: Err(map_source_open(second_error)))
        }
      }
    }
  }
}

proc drop_source(ops: model.Ops, state_in: lock.State) -> DropCall {
  var current = state_in
  if current.level != transaction.Unlocked {
    let call = lock.unlock(ops, current, transaction.Unlocked)
    current = call.state
    match call.result {
      Err(error) => {
        let closed = ops.close(current.store, current.handle)
        return DropCall(store: closed.store, result: Err(error))
      },
      Ok(_) => {}
    }
  }
  let closed = ops.close(current.store, current.handle)
  match closed.result {
    Ok(_) => DropCall(store: closed.store, result: Ok(())),
    Err(error) => DropCall(store: closed.store, result: Err(map_io("close source", error)))
  }
}

proc read_exact(ops: model.Ops, state_in: lock.State, offset: Int, length: Int) -> StateBytesCall {
  var current = state_in
  var chunks: List[Bytes] = []
  var collected = 0
  while collected < length {
    let call = ops.read(current.store, current.handle, offset + collected, length - collected)
    current = with_store(current, call.store)
    let chunk = match call.result {
      Ok(value) => value,
      Err(error) => {
        return StateBytesCall(state: current, result: Err(map_io("read database", error)))
      }
    }
    if chunk.len() == 0 { break }
    chunks += [chunk]
    collected += chunk.len()
  }
  StateBytesCall(state: current, result: Ok(bytes.concat(chunks)))
}

proc read_size(ops: model.Ops, state_in: lock.State) -> StateIntCall {
  let call = ops.size(state_in.store, state_in.handle)
  let current = with_store(state_in, call.store)
  match call.result {
    Ok(value) => StateIntCall(state: current, result: Ok(value)),
    Err(error) => StateIntCall(state: current, result: Err(map_io("size database", error)))
  }
}

proc recover_source(ops: model.Ops, state_in: lock.State, journal_path: Path, limits: transaction.Limits, timeout_ms: Int) -> StateUnitCall {
  let first = journal.recover(ops, state_in, journal_path, limits)
  let first_state = first.state
  match first.result {
    Ok(_) => StateUnitCall(state: first_state, result: Ok(())),
    Err(error) => match error {
      failure.DbError.Busy {..} => {
        if timeout_ms <= 0 {
          return StateUnitCall(state: first_state, result: Err(error))
        }
        let waited = lock.lock_with_timeout(ops, first_state, transaction.Exclusive, timeout_ms)
        match waited.result {
          Err(lock_error) => StateUnitCall(state: waited.state, result: Err(lock_error)),
          Ok(_) => {
            let second = journal.recover(ops, waited.state, journal_path, limits)
            match second.result {
              Ok(_) => StateUnitCall(state: second.state, result: Ok(())),
              Err(second_error) => StateUnitCall(state: second.state, result: Err(second_error))
            }
          }
        }
      },
      else => StateUnitCall(state: first_state, result: Err(error))
    }
  }
}

proc load_source_snapshot(ops: model.Ops, store_in: model.Store, source: Path, limits: transaction.Limits, timeout_ms: Int) -> LoadedSource {
  let opened = open_source(ops, store_in, source)
  match opened.result {
    Err(error) => { return LoadedSource(store: opened.store, result: Err(error)) },
    Ok(_) => {}
  }
  let handle = match opened.opened {
    SourceOpened(value) => value,
    SourceMissing => { return LoadedSource(store: opened.store, result: Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))) }
  }
  let initial = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  let shared = lock.lock_with_timeout(ops, initial, transaction.Shared, timeout_ms)
  var state = shared.state
  match shared.result {
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    },
    Ok(_) => {}
  }
  let journal_path = sidecar_path(source, "-journal")
  let recovered = recover_source(ops, state, journal_path, limits, timeout_ms)
  state = recovered.state
  match recovered.result {
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    },
    Ok(_) => {}
  }
  if state.level == transaction.Exclusive or state.level == transaction.Pending {
    let lowered = lock.unlock(ops, state, transaction.Shared)
    state = lowered.state
    match lowered.result {
      Err(error) => {
        let dropped = drop_source(ops, state)
        return LoadedSource(store: dropped.store, result: Err(error))
      },
      Ok(_) => {}
    }
  }
  let sized = read_size(ops, state)
  state = sized.state
  let size = match sized.result {
    Ok(value) => value,
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    }
  }
  if size == 0 {
    let dropped = drop_source(ops, state)
    let empty = page.Snapshot(
      path: null,
      base: page.Generation(change_counter: 0, page_count: 0, wal_salt: null, wal_frame: 0),
      format: page.PageFormat(page_size: FRESH_PAGE_SIZE, usable_size: FRESH_PAGE_SIZE),
      page_count: 0,
      overlay: {},
      frames: {},
      wal_path: null,
    )
    match dropped.result {
      Err(error) => { return LoadedSource(store: dropped.store, result: Err(error)) },
      Ok(_) => { return LoadedSource(store: dropped.store, result: Ok(empty)) }
    }
  }
  let head_len = if size < 100 { size } else { 100 }
  let headed = read_exact(ops, state, 0, head_len)
  state = headed.state
  let head = match headed.result {
    Ok(value) => value,
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    }
  }
  let decoded = match header.decode(head) {
    Ok(value) => value,
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    }
  }
  if decoded.read_version == 2 or decoded.write_version == 2 {
    let dropped = drop_source(ops, state)
    let refused = failure.DbError.Unsupported(feature: "WAL mode", message: "WAL-mode databases are not supported")
    return LoadedSource(store: dropped.store, result: Err(refused))
  }
  let page_size = decoded.page_size
  let usable = decoded.usable_size
  let file_pages = size / page_size
  let trusted = decoded.page_count > 0 and decoded.version_valid_for == decoded.change_counter
  let page_count = if trusted { decoded.page_count } else { file_pages }
  if page_count < 1 {
    let dropped = drop_source(ops, state)
    let corrupt = failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes has no complete {page_size}-byte page")
    return LoadedSource(store: dropped.store, result: Err(corrupt))
  }
  if size < page_count * page_size {
    let dropped = drop_source(ops, state)
    let corrupt = failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is shorter than {page_count} pages")
    return LoadedSource(store: dropped.store, result: Err(corrupt))
  }
  let lock_page = match pagecodec.lock_byte_page(page_size) {
    Ok(value) => value,
    Err(error) => {
      let dropped = drop_source(ops, state)
      return LoadedSource(store: dropped.store, result: Err(error))
    }
  }
  var overlay: Map[Bytes] = {}
  var number = 1
  while number <= page_count {
    if number == lock_page {
      let zeros = match bytes.zero(page_size) {
        Ok(value) => value,
        Err(error) => {
          let dropped = drop_source(ops, state)
          let failure_value = failure.DbError.Misuse(message: error.message)
          return LoadedSource(store: dropped.store, result: Err(failure_value))
        }
      }
      overlay[f"{number}"] = zeros
    } else {
      let offset = (number - 1) * page_size
      let read = read_exact(ops, state, offset, page_size)
      state = read.state
      let image = match read.result {
        Ok(value) => value,
        Err(error) => {
          let dropped = drop_source(ops, state)
          return LoadedSource(store: dropped.store, result: Err(error))
        }
      }
      if image.len() != page_size {
        let dropped = drop_source(ops, state)
        let corrupt = failure.DbError.Corrupt(page: number, message: f"page {number} has {image.len()} bytes, expected {page_size}")
        return LoadedSource(store: dropped.store, result: Err(corrupt))
      }
      overlay[f"{number}"] = image
    }
    number += 1
  }
  let dropped = drop_source(ops, state)
  let snapshot = page.Snapshot(
    path: null,
    base: page.Generation(change_counter: decoded.change_counter, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: usable),
    page_count: page_count,
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
  match dropped.result {
    Err(error) => LoadedSource(store: dropped.store, result: Err(error)),
    Ok(_) => LoadedSource(store: dropped.store, result: Ok(snapshot))
  }
}

proc page_image(snapshot: page.Snapshot, number: Int) -> Result[Bytes, failure.DbError] {
  let page_size = snapshot.format.page_size
  match snapshot.overlay.get(f"{number}") {
    Ok(data) => {
      if data.len() != page_size {
        return Err(failure.DbError.Corrupt(page: number, message: f"page {number} has {data.len()} bytes, expected {page_size}"))
      }
      Ok(data)
    },
    Err(_) => {
      let lock_page = pagecodec.lock_byte_page(page_size)?
      if number == lock_page {
        match bytes.zero(page_size) {
          Ok(data) => Ok(data),
          Err(error) => Err(failure.DbError.Misuse(message: error.message))
        }
      } else {
        Err(failure.DbError.Corrupt(page: number, message: f"page {number} is missing from the snapshot"))
      }
    }
  }
}

proc write_all_state(ops: model.Ops, store_in: model.Store, handle: model.Handle, offset: Int, data: Bytes) -> WriteCall {
  var store = store_in
  var written = 0
  while written < data.len() {
    let call = ops.write(store, handle, offset + written, data[written..])
    store = call.store
    match call.result {
      Ok(count) => {
        if count <= 0 {
          return WriteCall(store: store, result: Err(failure.DbError.Io(operation: "write target", message: "write made no progress")))
        }
        written += count
      },
      Err(error) => { return WriteCall(store: store, result: Err(map_io("write target", error))) }
    }
  }
  WriteCall(store: store, result: Ok(()))
}

proc abandon_temp(ops: model.Ops, store_in: model.Store, handle: model.Handle, temp: Path) -> model.Store {
  let closed = ops.close(store_in, handle)
  let unlinked = ops.unlink(closed.store, temp)
  unlinked.store
}

proc write_snapshot_file(ops: model.Ops, store_in: model.Store, snapshot: page.Snapshot, target: Path, temp: Path, mode: model.RenameMode, limits: transaction.Limits) -> BackupCall {
  if snapshot.frames.len() > 0 {
    return BackupCall(store: store_in, result: Err(failure.DbError.Unsupported(feature: "WAL frames", message: "writing a snapshot with WAL frames is not supported")))
  }
  if snapshot.page_count < 1 {
    return BackupCall(store: store_in, result: Err(failure.DbError.Misuse(message: "snapshot has no pages to write")))
  }
  let opened = ops.open(store_in, temp, model.OpenOptions(writable: true, create: true, exclusive: true))
  var store = opened.store
  let handle = match opened.result {
    Ok(value) => value,
    Err(error) => { return BackupCall(store: store, result: Err(map_target_open(error))) }
  }
  let page_size = snapshot.format.page_size
  var number = 1
  while number <= snapshot.page_count {
    let image = match page_image(snapshot, number) {
      Ok(value) => value,
      Err(error) => {
        let settled = abandon_temp(ops, store, handle, temp)
        return BackupCall(store: settled, result: Err(error))
      }
    }
    let offset = (number - 1) * page_size
    let written = write_all_state(ops, store, handle, offset, image)
    store = written.store
    match written.result {
      Err(error) => {
        let settled = abandon_temp(ops, store, handle, temp)
        return BackupCall(store: settled, result: Err(error))
      },
      Ok(_) => {}
    }
    number += 1
  }
  let synced = ops.sync(store, handle)
  store = synced.store
  match synced.result {
    Err(error) => {
      let settled = abandon_temp(ops, store, handle, temp)
      return BackupCall(store: settled, result: Err(map_io("sync target", error)))
    },
    Ok(_) => {}
  }
  let closed = ops.close(store, handle)
  store = closed.store
  match closed.result {
    Err(error) => {
      let unlinked = ops.unlink(store, temp)
      return BackupCall(store: unlinked.store, result: Err(map_io("close target", error)))
    },
    Ok(_) => {}
  }
  let renamed = ops.rename(store, temp, target, mode)
  store = renamed.store
  match renamed.result {
    Err(error) => {
      let unlinked = ops.unlink(store, temp)
      return BackupCall(store: unlinked.store, result: Err(map_rename(error)))
    },
    Ok(_) => {}
  }
  let parent = target.parent() ?? p"."
  let synced_dir = ops.sync_dir(store, parent)
  store = synced_dir.store
  match synced_dir.result {
    Err(error) => BackupCall(store: store, result: Err(map_io("sync target directory", error))),
    Ok(_) => BackupCall(store: store, result: Ok(()))
  }
}

proc probe_target(ops: model.Ops, store_in: model.Store, target: Path) -> ProbeResult {
  let opened = ops.open(store_in, target, model.OpenOptions(writable: false, create: false))
  var store = opened.store
  let handle = match opened.result {
    Ok(value) => value,
    Err(error) => {
      return match error {
        model.IoError.NotFound {..} => ProbeResult(store: store, state: TargetAbsent, result: Ok(())),
        else => ProbeResult(store: store, state: TargetAbsent, result: Err(map_target_open(error)))
      }
    }
  }
  let sized = ops.size(store, handle)
  store = sized.store
  let closed = ops.close(store, handle)
  store = closed.store
  let size = match sized.result {
    Ok(value) => value,
    Err(error) => { return ProbeResult(store: store, state: TargetAbsent, result: Err(map_io("size target", error))) }
  }
  if size > 0 {
    ProbeResult(store: store, state: TargetOccupied, result: Err(failure.DbError.Sql(message: EXISTS_MESSAGE)))
  } else {
    ProbeResult(store: store, state: TargetEmpty, result: Ok(()))
  }
}

proc effective_snapshot(snapshot: page.Snapshot) -> Result[page.Snapshot, failure.DbError] {
  if snapshot.page_count == 0 {
    space.new_database(FRESH_PAGE_SIZE)
  } else {
    Ok(snapshot)
  }
}

## Copies one committed state of source to target over a fault-model store, writing temp beside target and renaming over target only after the copy is synced. A failure before the rename leaves the target absent or unchanged.
export proc backup_with_ops(ops: model.Ops, store_in: model.Store, source: Path, target: Path, temp: Path, limits: transaction.Limits, timeout_ms: Int = 0) -> BackupCall {
  let loaded = load_source_snapshot(ops, store_in, source, limits, timeout_ms)
  let snapshot = match loaded.result {
    Ok(value) => value,
    Err(error) => { return BackupCall(store: loaded.store, result: Err(error)) }
  }
  let effective = match effective_snapshot(snapshot) {
    Ok(value) => value,
    Err(error) => { return BackupCall(store: loaded.store, result: Err(error)) }
  }
  write_snapshot_file(ops, loaded.store, effective, target, temp, model.RenameReplace, limits)
}

## Copies one committed state of a database file while other connections may be writing. It holds a SHARED lock while reading, recovers a hot journal when possible, retries busy locks for timeout_ms, releases the source, then writes a temporary sibling and atomically renames it over target. The result opens in SQLite with integrity_check ok.
export proc backup_file(source: Path, target: Path, limits: transaction.Limits, timeout_ms: Int = 0) -> Result[Unit, failure.DbError] {
  let resolved = resolve_host_source(source)?
  let target_link = resolve_host_target(target)?
  if resolved.display() == target_link.display() {
    return Err(failure.DbError.Sql(message: DISTINCT_MESSAGE))
  }
  let temp = temp_sibling(target_link)?
  let ops = hostfile.host_operations()
  let call = backup_with_ops(ops, model.HostStore, resolved, target_link, temp, limits, timeout_ms)
  call.result
}

proc resolve_host_source(path: Path) -> Result[Path, failure.DbError] {
  let present = match path.exists() {
    Ok(value) => value,
    Err(_) => { return Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE)) }
  }
  if !present {
    return Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
  }
  match path.resolve() {
    Ok(real) => Ok(real),
    Err(_) => Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
  }
}

proc resolve_host_target(path: Path) -> Result[Path, failure.DbError] {
  let present = match path.exists() {
    Ok(value) => value,
    Err(_) => false
  }
  if present {
    match path.resolve() {
      Ok(real) => Ok(real),
      Err(_) => Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
    }
  } else {
    let parent = path.parent() ?? p"."
    match parent.resolve() {
      Ok(real) => Ok(real / path.name()),
      Err(_) => Err(failure.DbError.CantOpen(message: CANT_OPEN_MESSAGE))
    }
  }
}

proc temp_sibling(target: Path) -> Result[Path, failure.DbError] {
  match fs.temp_sibling(target) {
    Ok(value) => Ok(value),
    Err(error) => Err(failure.DbError.Io(operation: "temporary path", message: error.message))
  }
}

pure sort_ints(values: List[Int]) -> List[Int] {
  var out: List[Int] = []
  for item in values {
    var placed = false
    var built: List[Int] = []
    for existing in out {
      if !placed and item < existing {
        built += [item]
        placed = true
      }
      built += [existing]
    }
    if !placed { built += [item] }
    out = built
  }
  out
}

proc fresh_base(page_size: Int, usable_size: Int, reserved_bytes: Int) -> Result[page.Snapshot, failure.DbError] {
  let db_header = header.DbHeader(
    page_size: page_size,
    write_version: 1,
    read_version: 1,
    reserved_bytes: reserved_bytes,
    usable_size: usable_size,
    max_embedded_payload: 64,
    min_embedded_payload: 32,
    leaf_payload_fraction: 32,
    change_counter: 1,
    page_count: 1,
    freelist_trunk: 0,
    freelist_pages: 0,
    schema_cookie: 1,
    schema_format: 0,
    default_cache_size: 0,
    largest_root_page: 0,
    text_encoding: 0,
    user_version: 0,
    incremental_vacuum: 0,
    application_id: 0,
    version_valid_for: 1,
    sqlite_version: 3054001,
  )
  let prefix = header.encode(db_header)?
  let content = pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null)
  let page1 = pagecodec.encode(content, 1, page_size, usable_size, prefix)?
  var overlay: Map[Bytes] = {}
  overlay["1"] = page1
  Ok(page.Snapshot(
    path: null,
    base: page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: usable_size),
    page_count: 1,
    overlay: overlay,
    frames: {},
    wal_path: null,
  ))
}

pure build_limits(limits: transaction.Limits) -> transaction.Limits {
  transaction.Limits(
    value_bytes: limits.value_bytes,
    sql_bytes: limits.sql_bytes,
    expression_depth: limits.expression_depth,
    compound_terms: limits.compound_terms,
    columns: limits.columns,
    parameters: limits.parameters,
    trigger_depth: limits.trigger_depth,
    dirty_pages: BUILD_DIRTY_PAGES,
    sort_rows: limits.sort_rows,
  )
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
    else => failure.DbError.Misuse(message: "unclassified compact error")
  }
}

proc read_schema_entries(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[List[SchemaEntry]] {
  let raw_cap = limits.value_bytes + limits.sql_bytes + 4096
  let cap = if raw_cap < 4096 { 4096 } else { raw_cap }
  var entries: List[SchemaEntry] = []
  for row in tree_table.scan(snapshot, 1, tree.Forward, null, cap) {
    let fields = match record.decode(row.record) {
      Ok(value) => value,
      Err(error) => { return Err(error) }
    }
    if fields.len() != 5 {
      return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: expected 5 fields, found {fields.len()}"))
    }
    let root = match fields[3] {
      value.SqlInt(number) => if number < 0 {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: negative rootpage"))
      } else {
        number
      },
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: rootpage is not an integer")) }
    }
    entries += [SchemaEntry(rowid: row.rowid, root: root, fields: fields)]
  }
  Ok(entries)
}

proc mark_overflow(snapshot: page.Snapshot, first: Int, kinds_in: Map[Str]) -> Result[Map[Str], failure.DbError] {
  var kinds = kinds_in
  var next = first
  let usable = snapshot.format.usable_size
  let lock_page = pagecodec.lock_byte_page(snapshot.format.page_size)?
  while next != 0 {
    if next < 1 or next > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside 1..{snapshot.page_count}"))
    }
    if next == lock_page {
      return Err(failure.DbError.Corrupt(page: next, message: f"page {next} is the lock-byte page"))
    }
    let key = f"{next}"
    match kinds.get(key) {
      Ok(_) => { return Err(failure.DbError.Corrupt(page: next, message: f"page {next} is referenced more than once")) },
      Err(_) => {}
    }
    kinds[key] = "overflow"
    let image = source.read_page(snapshot, next)?
    let decoded = pagecodec.decode_overflow_page(image, next, usable)?
    next = decoded.next_page
  }
  Ok(kinds)
}

proc collect_tree(snapshot: page.Snapshot, root: Int, kinds_in: Map[Str]) -> Result[Map[Str], failure.DbError] {
  var kinds = kinds_in
  let usable = snapshot.format.usable_size
  let lock_page = pagecodec.lock_byte_page(snapshot.format.page_size)?
  var stack: List[Int] = [root]
  while stack.len() > 0 {
    let number = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    if number < 1 or number > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is outside 1..{snapshot.page_count}"))
    }
    if number == lock_page {
      return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is the lock-byte page"))
    }
    let key = f"{number}"
    match kinds.get(key) {
      Ok(_) => { return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is referenced more than once")) },
      Err(_) => {}
    }
    kinds[key] = "btree"
    let image = source.read_page(snapshot, number)?
    let decoded = pagecodec.decode(image, number, usable)?
    match decoded.kind {
      pagecodec.LeafTable => {
        for cell in decoded.cells {
          match cell {
            pagecodec.TableLeaf(c) => {
              if c.overflow_page != null {
                let first = c.overflow_page ?? 0
                kinds = mark_overflow(snapshot, first, kinds)?
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: number, message: "table leaf cell on a non-leaf page")) }
          }
        }
      },
      pagecodec.InteriorTable => {
        for cell in decoded.cells {
          match cell {
            pagecodec.TableInterior(c) => stack += [c.left_child],
            else => { return Err(failure.DbError.Corrupt(page: number, message: "table interior cell on a non-interior page")) }
          }
        }
        let right = decoded.right_child ?? 0
        if right == 0 {
          return Err(failure.DbError.Corrupt(page: number, message: "interior table page has no right child"))
        }
        stack += [right]
      },
      pagecodec.LeafIndex => {
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexLeaf(c) => {
              if c.overflow_page != null {
                let first = c.overflow_page ?? 0
                kinds = mark_overflow(snapshot, first, kinds)?
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: number, message: "index leaf cell on a non-leaf page")) }
          }
        }
      },
      pagecodec.InteriorIndex => {
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexInterior(c) => {
              stack += [c.left_child]
              if c.overflow_page != null {
                let first = c.overflow_page ?? 0
                kinds = mark_overflow(snapshot, first, kinds)?
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: number, message: "index interior cell on a non-interior page")) }
          }
        }
        let right = decoded.right_child ?? 0
        if right == 0 {
          return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
        }
        stack += [right]
      }
    }
  }
  Ok(kinds)
}

proc assign_pages(old_pages: List[Int], start: Int, lock_page: Int) -> Result[Assigned, failure.DbError] {
  var mapping: Map[Int] = {}
  var counter = start
  var last = start - 1
  for old in old_pages {
    if counter == lock_page {
      counter += 1
    }
    mapping[f"{old}"] = counter
    last = counter
    counter += 1
  }
  Ok(Assigned(mapping: mapping, last: last))
}

pure entry_text(entry: SchemaEntry, position: Int) -> Str {
  match entry.fields[position] {
    value.SqlText(data) => ascii_lower_text(data.decode_lossy()),
    else => ""
  }
}

pure ascii_lower_text(text: Str) -> Str {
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

proc order_schema_entries(entries: List[SchemaEntry]) -> List[SchemaEntry] {
  var tables: List[SchemaEntry] = []
  var autos: List[SchemaEntry] = []
  var explicit_indexes: List[SchemaEntry] = []
  var rest: List[SchemaEntry] = []
  for entry in entries {
    let kind = entry_text(entry, 0)
    let is_index = kind == "index"
    let is_table = kind == "table"
    if is_table {
      tables += [entry]
    } else if is_index {
      let sql_null = match entry.fields[4] {
        value.SqlNull => true,
        else => false
      }
      if sql_null {
        autos += [entry]
      } else {
        explicit_indexes += [entry]
      }
    } else {
      rest += [entry]
    }
  }
  var ordered: List[SchemaEntry] = []
  for table in tables {
    ordered += [table]
    let table_name = entry_text(table, 1)
    for auto in autos {
      if entry_text(auto, 2) == table_name {
        ordered += [auto]
      }
    }
  }
  ordered += explicit_indexes
  ordered += rest
  ordered
}

type PreparedCell = {rowid: Int, payload_size: Int, local_payload: Bytes, tail: Bytes, cell_len: Int}
type PreparedPage = List[PreparedCell]
type IntList = List[Int]
type IntLevel = List[IntList]

proc prepare_schema_cell(rowid: Int, data: Bytes, usable: Int) -> Result[PreparedCell, failure.DbError] {
  let local_len = pagecodec.table_leaf_local_length(usable, data.len())?
  let local = data[..local_len]
  let tail = if local_len < data.len() { data[local_len..] } else { b"" }
  let overflow_len = if tail.len() > 0 { 4 } else { 0 }
  let raw_len = varint.encode(data.len()).len() + varint.encode(rowid).len() + local_len + overflow_len
  let cell_len = if raw_len < 4 { 4 } else { raw_len }
  Ok(PreparedCell(rowid: rowid, payload_size: data.len(), local_payload: local, tail: tail, cell_len: cell_len))
}

pure schema_page_max(cells: PreparedPage) -> Int {
  if cells.len() == 0 { return 0 }
  cells[cells.len() - 1].rowid
}

proc pack_schema_leaves(cells: List[PreparedCell], usable: Int) -> List[PreparedPage] {
  var pages: List[PreparedPage] = []
  var current: PreparedPage = []
  var used = 8
  for cell in cells {
    let needed = cell.cell_len + 2
    if current.len() > 0 and used + needed > usable {
      pages += [current]
      current = []
      used = 8
    }
    current += [cell]
    used += needed
  }
  pages += [current]
  pages
}

pure interior_key_len(rowid: Int) -> Int {
  4 + varint.encode(rowid).len()
}

proc pack_interior_children(child_count: Int, child_max: List[Int], usable: Int) -> IntLevel {
  let capacity = usable - 100 - 12
  var groups: IntLevel = []
  var current: IntList = []
  var used = 0
  var index = 0
  while index < child_count {
    if current.len() == 0 {
      current = [index]
      used = 0
      index += 1
    } else {
      let previous_child = current[current.len() - 1]
      let cost = interior_key_len(child_max[previous_child]) + 2
      if used + cost > capacity {
        groups += [current]
        current = [index]
        used = 0
        index += 1
      } else {
        used += cost
        current += [index]
        index += 1
      }
    }
  }
  if current.len() > 0 {
    groups += [current]
  }
  if groups.len() > 1 {
    let last_group = groups[groups.len() - 1]
    if last_group.len() == 1 {
      let previous_group = groups[groups.len() - 2]
      if previous_group.len() > 1 {
        let moved = previous_group[previous_group.len() - 1]
        let shorter = previous_group[..previous_group.len() - 1]
        var replacement: IntList = [moved]
        replacement += last_group
        groups[groups.len() - 2] = shorter
        groups[groups.len() - 1] = replacement
      }
    }
  }
  groups
}

proc build_schema_snapshot(db_header: header.DbHeader, entries: List[SchemaEntry], mapping: Map[Int], limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  let base = fresh_base(db_header.page_size, db_header.usable_size, db_header.reserved_bytes)?
  let base_page1 = page_image(base, 1)?
  let prefix = base_page1[..100]
  let usable = db_header.usable_size
  let page_size = db_header.page_size
  var cells: List[PreparedCell] = []
  var next_rowid = 1
  for entry in entries {
    var fields = entry.fields
    if entry.root == 0 {
      fields[3] = value.SqlInt(0)
    } else {
      let new_root = match mapping.get(f"{entry.root}") {
        Ok(found) => found,
        Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"schema row {entry.rowid} root page {entry.root} is not in the compacted database")) }
      }
      fields[3] = value.SqlInt(new_root)
    }
    let encoded = record.encode(fields)?
    cells += [prepare_schema_cell(next_rowid, encoded, usable)?]
    next_rowid += 1
  }
  var leaf_pages = pack_schema_leaves(cells, usable)
  var force_root_interior = false
  if leaf_pages.len() == 1 {
    let only = leaf_pages[0]
    var used = 108 + 2 * only.len()
    for cell in only {
      used += cell.cell_len
    }
    if used > usable {
      if only.len() > 1 {
        let half = only.len() / 2
        leaf_pages = [only[..half], only[half..]]
      } else {
        force_root_interior = true
      }
    }
  }
  var leaf_maxes: IntList = []
  for leaf in leaf_pages {
    leaf_maxes += [schema_page_max(leaf)]
  }
  var interior_levels: List[IntLevel] = []
  var interior_maxes: List[IntList] = []
  var previous_maxes = leaf_maxes
  if force_root_interior {
    let only_child: IntList = [0]
    let root_level: IntLevel = [only_child]
    interior_levels += [root_level]
    interior_maxes += [leaf_maxes]
  } else {
    while previous_maxes.len() > 1 {
      let groups = pack_interior_children(previous_maxes.len(), previous_maxes, usable)
      var group_maxes: IntList = []
      for group in groups {
        let tail_child = group[group.len() - 1]
        group_maxes += [previous_maxes[tail_child]]
      }
      interior_levels += [groups]
      interior_maxes += [group_maxes]
      previous_maxes = group_maxes
    }
  }
  let lock_page = pagecodec.lock_byte_page(page_size)?
  var leaf_page_of: Map[Int] = {}
  var interior_page_of: Map[Int] = {}
  var last_node_page = 1
  if interior_levels.len() == 0 {
    leaf_page_of["0"] = 1
  } else {
    let top_level = interior_levels.len() - 1
    interior_page_of[f"{top_level}:0"] = 1
    var counter = 2
    var level_index = top_level
    while level_index >= 0 {
      let node_count = interior_levels[level_index].len()
      var node_index = 0
      while node_index < node_count {
        if !(level_index == top_level and node_index == 0) {
          if counter == lock_page { counter += 1 }
          interior_page_of[f"{level_index}:{node_index}"] = counter
          last_node_page = counter
          counter += 1
        }
        node_index += 1
      }
      if level_index == 0 { break }
      level_index -= 1
    }
    var leaf_index = 0
    while leaf_index < leaf_pages.len() {
      if counter == lock_page { counter += 1 }
      leaf_page_of[f"{leaf_index}"] = counter
      last_node_page = counter
      counter += 1
      leaf_index += 1
    }
  }
  var overlay: Map[Bytes] = {}
  var next_overflow = last_node_page + 1
  var last_page = last_node_page
  var leaf_index = 0
  while leaf_index < leaf_pages.len() {
    let page_cells = leaf_pages[leaf_index]
    var encoded_cells: List[pagecodec.Cell] = []
    for cell in page_cells {
      var overflow: Int? = null
      if cell.tail.len() > 0 {
        let capacity = usable - 4
        let count = (cell.tail.len() + capacity - 1) / capacity
        var numbers: List[Int] = []
        var chunk = 0
        while chunk < count {
          if next_overflow == lock_page { next_overflow += 1 }
          numbers += [next_overflow]
          last_page = next_overflow
          next_overflow += 1
          chunk += 1
        }
        chunk = 0
        while chunk < count {
          let start = chunk * capacity
          var stop = start + capacity
          if stop > cell.tail.len() { stop = cell.tail.len() }
          let next = if chunk + 1 < count { numbers[chunk + 1] } else { 0 }
          let overflow_page = pagecodec.OverflowPage(next_page: next, data: cell.tail[start..stop])
          overlay[f"{numbers[chunk]}"] = pagecodec.encode_overflow_page(overflow_page, numbers[chunk], page_size, usable)?
          chunk += 1
        }
        let first: Int? = numbers[0]
        overflow = first
      }
      let leaf_cell = pagecodec.TableLeafCell(rowid: cell.rowid, payload_size: cell.payload_size, local_payload: cell.local_payload, overflow_page: overflow)
      encoded_cells += [pagecodec.TableLeaf(leaf_cell)]
    }
    let page_number = leaf_page_of[f"{leaf_index}"] ?? 0
    if page_number < 1 {
      return Err(failure.DbError.Misuse(message: "schema leaf page was not assigned"))
    }
    let header_prefix: Bytes? = if page_number == 1 { let value: Bytes? = prefix; value } else { null }
    let content = pagecodec.PageContent(kind: pagecodec.LeafTable, cells: encoded_cells, right_child: null)
    overlay[f"{page_number}"] = pagecodec.encode(content, page_number, page_size, usable, header_prefix)?
    leaf_index += 1
  }
  var level_index = 0
  while level_index < interior_levels.len() {
    let nodes = interior_levels[level_index]
    var node_index = 0
    while node_index < nodes.len() {
      let children = nodes[node_index]
      var encoded_cells: List[pagecodec.Cell] = []
      var key_index = 0
      while key_index + 1 < children.len() {
        let child = children[key_index]
        let child_max = if level_index == 0 { leaf_maxes[child] } else { interior_maxes[level_index - 1][child] }
        let child_page = if level_index == 0 {
          leaf_page_of[f"{child}"] ?? 0
        } else {
          interior_page_of[f"{level_index - 1}:{child}"] ?? 0
        }
        encoded_cells += [pagecodec.TableInterior(pagecodec.TableInteriorCell(left_child: child_page, key: child_max))]
        key_index += 1
      }
      let right_child = children[children.len() - 1]
      let right_page = if level_index == 0 {
        leaf_page_of[f"{right_child}"] ?? 0
      } else {
        interior_page_of[f"{level_index - 1}:{right_child}"] ?? 0
      }
      let page_number = interior_page_of[f"{level_index}:{node_index}"] ?? 0
      if page_number < 1 or right_page < 1 {
        return Err(failure.DbError.Misuse(message: "schema interior page was not assigned"))
      }
      let header_prefix: Bytes? = if page_number == 1 { let value: Bytes? = prefix; value } else { null }
      let content = pagecodec.PageContent(kind: pagecodec.InteriorTable, cells: encoded_cells, right_child: right_page)
      overlay[f"{page_number}"] = pagecodec.encode(content, page_number, page_size, usable, header_prefix)?
      node_index += 1
    }
    level_index += 1
  }
  Ok(page.Snapshot(
    path: null,
    base: page.Generation(change_counter: 1, page_count: last_page, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: usable),
    page_count: last_page,
    overlay: overlay,
    frames: {},
    wal_path: null,
  ))
}

proc remap_page(mapping: Map[Int], old: Int) -> Result[Int, failure.DbError] {
  match mapping.get(f"{old}") {
    Ok(value) => Ok(value),
    Err(_) => Err(failure.DbError.Corrupt(page: old, message: f"page {old} is not part of the compacted database"))
  }
}

proc remap_optional(mapping: Map[Int], old: Int?) -> Result[Int?, failure.DbError] {
  if old == null {
    let none: Int? = null
    return Ok(none)
  }
  let mapped = remap_page(mapping, old ?? 0)?
  let result: Int? = mapped
  Ok(result)
}

proc rewrite_object_page(snapshot: page.Snapshot, old_num: Int, new_num: Int, mapping: Map[Int], kind: Str, page_size: Int, usable_size: Int) -> Result[Bytes, failure.DbError] {
  let image = source.read_page(snapshot, old_num)?
  if kind == "overflow" {
    let decoded = pagecodec.decode_overflow_page(image, old_num, usable_size)?
    let next_new = if decoded.next_page == 0 {
      0
    } else {
      remap_page(mapping, decoded.next_page)?
    }
    pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: next_new, data: decoded.data), new_num, page_size, usable_size)
  } else if kind == "btree" {
    let decoded = pagecodec.decode(image, old_num, usable_size)?
    var cells: List[pagecodec.Cell] = []
    for cell in decoded.cells {
      match cell {
        pagecodec.TableLeaf(c) => {
          let overflow = remap_optional(mapping, c.overflow_page)?
          let rewritten = pagecodec.TableLeafCell(rowid: c.rowid, payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: overflow)
          cells += [pagecodec.TableLeaf(rewritten)]
        },
        pagecodec.TableInterior(c) => {
          let child = remap_page(mapping, c.left_child)?
          cells += [pagecodec.TableInterior(pagecodec.TableInteriorCell(left_child: child, key: c.key))]
        },
        pagecodec.IndexLeaf(c) => {
          let overflow = remap_optional(mapping, c.overflow_page)?
          let rewritten = pagecodec.IndexLeafCell(payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: overflow)
          cells += [pagecodec.IndexLeaf(rewritten)]
        },
        pagecodec.IndexInterior(c) => {
          let child = remap_page(mapping, c.left_child)?
          let overflow = remap_optional(mapping, c.overflow_page)?
          let rewritten = pagecodec.IndexInteriorCell(left_child: child, payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: overflow)
          cells += [pagecodec.IndexInterior(rewritten)]
        }
      }
    }
    let right: Int? = if decoded.right_child == null {
      null
    } else {
      let mapped = remap_page(mapping, decoded.right_child ?? 0)?
      let out: Int? = mapped
      out
    }
    let content = pagecodec.PageContent(kind: decoded.kind, cells: cells, right_child: right)
    pagecodec.encode(content, new_num, page_size, usable_size, null)
  } else {
    Err(failure.DbError.Corrupt(page: old_num, message: f"page {old_num} has an unknown compacted kind"))
  }
}

## Builds a compacted copy of snapshot: unreachable and free pages are dropped, page numbers are remapped, b-tree pages are repacked without freeblocks or fragments, the schema table is rebuilt with its new root pages in SQLite's VACUUM order, sequential rowids and each row's original text preserved, and page 1 keeps the source settings with schema cookie advanced by one and change counter set to one.
export proc compact_snapshot(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "compacting a snapshot with WAL frames is not supported"))
  }
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  if snapshot.page_count == 0 {
    return fresh_base(page_size, usable_size, page_size - usable_size)
  }
  let page1 = source.read_page(snapshot, 1)?
  let db_header = header.decode(page1[..100])?
  if db_header.read_version == 2 or db_header.write_version == 2 {
    return Err(failure.DbError.Unsupported(feature: "WAL mode", message: "WAL-mode databases are not supported"))
  }
  let _ = header.validate_for_write(db_header)?
  if db_header.page_size != page_size or db_header.usable_size != usable_size {
    return Err(failure.DbError.Corrupt(page: 1, message: "database header geometry does not match the snapshot"))
  }
  let schema_kinds = collect_tree(snapshot, 1, {})?
  let raw_entries = match read_schema_entries(snapshot, limits) {
    Ok(value) => value,
    Err(error) => { return Err(to_db_error(error)) }
  }
  let entries = order_schema_entries(raw_entries)
  var kinds = schema_kinds
  var roots_seen: Map[Bool] = {}
  for entry in entries {
    if entry.root > 0 {
      let root_key = f"{entry.root}"
      match roots_seen.get(root_key) {
        Ok(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"schema root page {entry.root} is used more than once")) },
        Err(_) => {}
      }
      roots_seen[root_key] = true
      kinds = collect_tree(snapshot, entry.root, kinds)?
    }
  }
  var object_pages: List[Int] = []
  for key in kinds.keys() {
    match schema_kinds.get(key) {
      Ok(_) => {},
      Err(_) => {
        let number = key.parse_int() ?? 0
        if number < 2 {
          return Err(failure.DbError.Corrupt(page: 1, message: f"object tree uses invalid page {number}"))
        }
        object_pages += [number]
      }
    }
  }
  let sorted_objects = sort_ints(object_pages)
  let lock_page = pagecodec.lock_byte_page(page_size)?
  var guess = 1
  var final_schema: page.Snapshot? = null
  var final_assigned: Assigned? = null
  var attempt = 0
  while attempt < 8 and final_schema == null {
    let assigned = assign_pages(sorted_objects, guess + 1, lock_page)?
    let built = build_schema_snapshot(db_header, entries, assigned.mapping, limits)?
    if built.page_count == guess {
      let kept_schema: page.Snapshot? = built
      final_schema = kept_schema
      let kept_assigned: Assigned? = assigned
      final_assigned = kept_assigned
    } else {
      guess = built.page_count
      attempt += 1
    }
  }
  if final_schema == null or final_assigned == null {
    return Err(failure.DbError.Misuse(message: "compacting the schema table did not converge"))
  }
  let schema_snapshot = final_schema ?? snapshot
  let assigned_final = final_assigned ?? Assigned(mapping: {}, last: 0)
  var total = schema_snapshot.page_count
  if assigned_final.last > total {
    total = assigned_final.last
  }
  var final_header = db_header
  final_header.change_counter = 1
  final_header.page_count = total
  final_header.freelist_trunk = 0
  final_header.freelist_pages = 0
  final_header.schema_cookie = (db_header.schema_cookie + 1) % 4294967296
  final_header.version_valid_for = 1
  final_header.largest_root_page = 0
  final_header.incremental_vacuum = 0
  let prefix = header.encode(final_header)?
  var overlay: Map[Bytes] = {}
  var schema_number = 1
  while schema_number <= schema_snapshot.page_count {
    let image = page_image(schema_snapshot, schema_number)?
    if schema_number == 1 {
      overlay["1"] = bytes.concat([prefix, image[100..]])
    } else {
      overlay[f"{schema_number}"] = image
    }
    schema_number += 1
  }
  for old in sorted_objects {
    let new_number = match assigned_final.mapping.get(f"{old}") {
      Ok(value) => value,
      Err(_) => { return Err(failure.DbError.Corrupt(page: old, message: f"page {old} has no assigned output page")) }
    }
    if new_number < 2 {
      return Err(failure.DbError.Corrupt(page: old, message: f"page {old} was assigned invalid output page {new_number}"))
    }
    let kind = match kinds.get(f"{old}") {
      Ok(value) => value,
      Err(_) => { return Err(failure.DbError.Corrupt(page: old, message: f"page {old} has no compacted page kind")) }
    }
    let rewritten = rewrite_object_page(snapshot, old, new_number, assigned_final.mapping, kind, page_size, usable_size)?
    overlay[f"{new_number}"] = rewritten
  }
  Ok(page.Snapshot(
    path: null,
    base: page.Generation(change_counter: 1, page_count: total, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: usable_size),
    page_count: total,
    overlay: overlay,
    frames: {},
    wal_path: null,
  ))
}

## Compacts one committed state of source over a fault-model store and writes it to target through temp. It refuses an existing non-zero target with SQLite's output-file-exists error and an existing zero-length target is replaced. A failure or crash before the rename leaves the target absent or unchanged.
export proc vacuum_into_with_ops(ops: model.Ops, store_in: model.Store, source: Path, target: Path, temp: Path, limits: transaction.Limits, timeout_ms: Int = 0) -> BackupCall {
  let probe = probe_target(ops, store_in, target)
  match probe.result {
    Err(error) => { return BackupCall(store: probe.store, result: Err(error)) },
    Ok(_) => {}
  }
  let mode = if probe.state == TargetEmpty { model.RenameReplace } else { model.RenameNoReplace }
  let loaded = load_source_snapshot(ops, probe.store, source, limits, timeout_ms)
  let snapshot = match loaded.result {
    Ok(value) => value,
    Err(error) => { return BackupCall(store: loaded.store, result: Err(error)) }
  }
  let compacted = match compact_snapshot(snapshot, limits) {
    Ok(value) => value,
    Err(error) => { return BackupCall(store: loaded.store, result: Err(error)) }
  }
  write_snapshot_file(ops, loaded.store, compacted, target, temp, mode, limits)
}

## Compacts one committed state of a database file into target with VACUUM INTO semantics. The source is read under a SHARED lock after hot-journal recovery and may be read-only; the output is written through a temporary sibling and published only if the target is absent or zero-length. An existing non-zero target fails with "output file already exists".
export proc vacuum_into_file(source: Path, target: Path, limits: transaction.Limits, timeout_ms: Int = 0) -> Result[Unit, failure.DbError] {
  let resolved = resolve_host_source(source)?
  let target_link = resolve_host_target(target)?
  let temp = temp_sibling(target_link)?
  let ops = hostfile.host_operations()
  let call = vacuum_into_with_ops(ops, model.HostStore, resolved, target_link, temp, limits, timeout_ms)
  call.result
}

## Compacts snapshot into target with VACUUM INTO semantics for a connection snapshot. No source lock is taken because the snapshot already holds one committed state; the target rules match vacuum_into_file.
export proc vacuum_into_snapshot(snapshot: page.Snapshot, target: Path, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let ops = hostfile.host_operations()
  let target_link = resolve_host_target(target)?
  let probe = probe_target(ops, model.HostStore, target_link)
  match probe.result {
    Err(error) => { return Err(error) },
    Ok(_) => {}
  }
  let mode = if probe.state == TargetEmpty { model.RenameReplace } else { model.RenameNoReplace }
  let compacted = compact_snapshot(snapshot, limits)?
  let temp = temp_sibling(target_link)?
  let call = write_snapshot_file(ops, probe.store, compacted, target_link, temp, mode, limits)
  call.result
}

## Runs VACUUM INTO for an engine connection: refuses inside a transaction with SQLite's message and otherwise compacts connection.snapshot into target.
export proc vacuum_into(connection: conn.Connection, target: Path) -> Result[Unit, failure.DbError] {
  if connection.state != transaction.AutoCommit {
    return Err(failure.DbError.Sql(message: TRANSACTION_MESSAGE))
  }
  vacuum_into_snapshot(connection.snapshot, target, connection.limits)
}

## Copies a connection snapshot to target with backup semantics: a temporary sibling is synced and atomically renamed over target, so failure leaves the target absent or unchanged.
export proc backup_snapshot(snapshot: page.Snapshot, target: Path, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let ops = hostfile.host_operations()
  let target_link = resolve_host_target(target)?
  let effective = effective_snapshot(snapshot)?
  let temp = temp_sibling(target_link)?
  let call = write_snapshot_file(ops, model.HostStore, effective, target_link, temp, model.RenameReplace, limits)
  call.result
}

## Copies an engine connection's snapshot to target with backup semantics. A write transaction is refused with SQLite's busy message because its snapshot is not a committed state.
export proc backup_connection(connection: conn.Connection, target: Path) -> Result[Unit, failure.DbError] {
  if connection.state == transaction.WriteTransaction {
    return Err(failure.DbError.Busy(message: "database is locked"))
  }
  backup_snapshot(connection.snapshot, target, connection.limits)
}

## Converts the evaluated VACUUM INTO filename expression into a path, rejecting non-text values with SQLite's message.
export proc target_path(item: value.Value) -> Result[Path, failure.DbError] {
  match item {
    value.SqlText(data) => {
      let text = match data.utf8() {
        Ok(value) => value,
        Err(_) => { return Err(failure.DbError.Sql(message: NON_TEXT_MESSAGE)) }
      }
      Ok(fp"{text}")
    },
    else => Err(failure.DbError.Sql(message: NON_TEXT_MESSAGE))
  }
}
