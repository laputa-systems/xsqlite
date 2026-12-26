##! Atomic rollback-journal commits in DELETE mode, spill-safe write transactions with savepoints, synchronous levels and hot-journal recovery over the fault-model operation interface.
##!
##! A write transaction starts by taking SHARED then RESERVED authority on the database handle and creating the named journal file. The journal holds the old image of every page it overwrites, its original page count, the page size and a nonce checksum for each record. Pages reach the database only after the journal is durable: SyncNormal patches the record count and syncs the journal once, then makes the journal directory durable; SyncFull and SyncExtra first sync the journal with a zeroed header magic, patch the magic and record count, then sync it a second time, so a torn header never names missing records. Before writing database pages the transaction upgrades to EXCLUSIVE authority. Commit writes the remaining pages with page 1's change counter advanced past the base generation, resizes the file to the snapshot page count, syncs the database unless the level is SyncOff, closes and unlinks the journal, and syncs the journal directory again. SyncExtra also syncs the directory after the database sync while the journal is still present. SyncOff performs no syncs, writes the derived record count 0xffffffff into the journal header and does not promise durability. Recovery and rollback always sync the database before removing the journal so an interrupted recovery replays again and still yields the old state.
##!
##! Spilling happens when a dirty snapshot exceeds limits.dirty_pages: spill writes dirty pages other than page 1 to the database after journaling their old images, and returns a snapshot whose overlay holds only the pages still dirty. Rollback restores the original database from the journal; rollback_to restores the original database, journals and writes the savepoint's remaining pages, and leaves the journal hot for the transaction's eventual commit or rollback, so retained savepoint snapshots stay consistent with the file.
##!
##! commit_no_journal is the explicit UnsafeNonDurable commit path: it validates limits, format, snapshot and the live base generation, takes EXCLUSIVE authority, writes every overlay page directly with page 1's change counter advanced, resizes the file, and syncs the database unless the level is SyncOff (plus the database directory for SyncExtra), creating no journal file and therefore offering no rollback atomicity. Any other durability profile is refused before a page is written.

use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.journal_format as jf
use src.io.lock
use src.io.model as model
use src.storage.codec.header
use src.storage.codec.page as pagecodec

## Journal header and record sector size in bytes.
export const SECTOR_SIZE = 512

## What hot-journal recovery found. Absent means no journal file exists; Cold means a journal exists but needs no rollback (empty, zeroed first byte, or protected by another connection's RESERVED lock); Recovered means the journal was played back and removed.
export enum RecoveryOutcome { Absent, Cold, Recovered }

## One live write transaction: the lock state, open journal descriptor, base generation, journal offsets and the page numbers already journaled or spilled.
export type WriteTxn = {
  state: lock.State,
  journal_path: Path,
  journal_handle: model.Handle,
  page_size: Int,
  base: page.Generation,
  sync: transaction.SyncLevel,
  nonce: Int,
  original_pages: Int,
  offset: Int,
  record_count: Int,
  dir_synced: Bool,
  journaled: Map[Bool],
  spilled: Map[Bool],
}

## The state after beginning a write transaction, the transaction when it exists, and its result.
export type BeginCall = {state: lock.State, txn: WriteTxn?, result: Result[Unit, failure.DbError]}

## The updated transaction and snapshot after one spill and its result.
export type SpillCall = {txn: WriteTxn, snapshot: page.Snapshot, result: Result[Unit, failure.DbError]}

## The state after committing a snapshot and its result.
export type CommitCall = {state: lock.State, result: Result[Unit, failure.DbError]}

## The state after rolling back a transaction and its result.
export type RollbackCall = {state: lock.State, result: Result[Unit, failure.DbError]}

## The transaction after rolling back to a savepoint snapshot and the result.
export type RollbackToCall = {txn: WriteTxn, result: Result[Unit, failure.DbError]}

## The state after a hot-journal recovery attempt and its outcome.
export type RecoverCall = {state: lock.State, result: Result[RecoveryOutcome, failure.DbError]}

type TxnCall = {txn: WriteTxn, result: Result[Unit, failure.DbError]}
type WorkCall = {txn: WriteTxn, snapshot: page.Snapshot, result: Result[Unit, failure.DbError]}
type StateUnitCall = {state: lock.State, result: Result[Unit, failure.DbError]}
type StateIntCall = {state: lock.State, result: Result[Int, failure.DbError]}
type StateBytesCall = {state: lock.State, result: Result[Bytes, failure.DbError]}

pure map_io(operation: Str, error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked")
    model.IoError.Full {message, ..} => failure.DbError.Full(message: message)
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message)
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message)
    model.IoError.NotFound {message, ..} => failure.DbError.CantOpen(message: message)
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "journal operations", message: message)
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message)
  }
}

pure with_store(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

pure with_level(state: lock.State, level: transaction.LockLevel) -> lock.State {
  lock.State(store: state.store, handle: state.handle, level: level)
}

pure with_txn_state(txn: WriteTxn, state: lock.State) -> WriteTxn {
  var next = txn
  next.state = state
  next
}

pure be_bytes(value: Int, width: Int) -> Bytes {
  var out: List[Int] = []
  var shift = (width - 1) * 8
  while shift >= 0 {
    out += [value.word_shr(shift).word_and(255)]
    shift -= 8
  }
  match bytes.from_ints(out) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}

pure zero_bytes(count: Int) -> Result[Bytes, failure.DbError] {
  match bytes.zero(count) {
    Ok(buffer) => Ok(buffer)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

pure page_offset(number: Int, page_size: Int) -> Result[Int, failure.DbError] {
  if number < 1 {
    return Err(failure.DbError.Misuse(message: f"page {number} is not positive"))
  }
  if page_size <= 0 or number - 1 > 9223372036854775807 / page_size {
    return Err(failure.DbError.Corrupt(page: number, message: f"page {number} offset overflows"))
  }
  Ok((number - 1) * page_size)
}

pure sort_ints(values: List[Int]) -> List[Int] {
  var out: List[Int] = []
  for value in values {
    var placed = false
    var built: List[Int] = []
    for existing in out {
      if !placed and value < existing {
        built += [value]
        placed = true
      }
      built += [existing]
    }
    if !placed { built += [value] }
    out = built
  }
  out
}

proc write_all(ops: model.Ops, state: lock.State, handle: model.Handle, offset: Int, data: Bytes) -> StateUnitCall {
  var current = state
  var written = 0
  while written < data.len() {
    let chunk = data[written..]
    let call = ops.write(current.store, handle, offset + written, chunk)
    current = with_store(current, call.store)
    match call.result {
      Err(error) => { return StateUnitCall(state: current, result: Err(map_io("write file", error))) }
      Ok(count) => {
        if count <= 0 {
          return StateUnitCall(state: current, result: Err(failure.DbError.Io(operation: "write file", message: f"write made no progress at offset {offset + written}")))
        }
        if count > chunk.len() {
          return StateUnitCall(state: current, result: Err(failure.DbError.Io(operation: "write file", message: f"write returned {count} bytes for a {chunk.len()}-byte request")))
        }
        written += count
      }
    }
  }
  StateUnitCall(state: current, result: Ok(()))
}

proc read_exact(ops: model.Ops, state: lock.State, handle: model.Handle, offset: Int, length: Int) -> StateBytesCall {
  var current = state
  var collected = bytes.from_text("")
  var read = 0
  while read < length {
    let remaining = length - read
    let want = if remaining > 1048576 { 1048576 } else { remaining }
    let call = ops.read(current.store, handle, offset + read, want)
    current = with_store(current, call.store)
    match call.result {
      Err(error) => { return StateBytesCall(state: current, result: Err(map_io("read file", error))) }
      Ok(data) => {
        if data.len() == 0 {
          return StateBytesCall(state: current, result: Err(failure.DbError.Corrupt(page: 0, message: f"read of {length} bytes at offset {offset} ended after {read} bytes")))
        }
        if data.len() > want {
          return StateBytesCall(state: current, result: Err(failure.DbError.Io(operation: "read file", message: f"read returned {data.len()} bytes for a {want}-byte request")))
        }
        collected = bytes.concat([collected, data])
        read += data.len()
      }
    }
  }
  StateBytesCall(state: current, result: Ok(collected))
}

proc file_size(ops: model.Ops, state: lock.State, handle: model.Handle) -> StateIntCall {
  let call = ops.size(state.store, handle)
  let next = with_store(state, call.store)
  match call.result {
    Ok(size) => StateIntCall(state: next, result: Ok(size))
    Err(error) => StateIntCall(state: next, result: Err(map_io("size file", error)))
  }
}

proc ensure_exclusive(ops: model.Ops, state: lock.State) -> StateUnitCall {
  match state.level {
    transaction.Exclusive => StateUnitCall(state: state, result: Ok(()))
    transaction.Reserved => {
      let call = lock.lock(ops, state, transaction.Exclusive)
      StateUnitCall(state: call.state, result: call.result)
    }
    transaction.Pending => {
      let call = lock.lock(ops, state, transaction.Exclusive)
      StateUnitCall(state: call.state, result: call.result)
    }
    transaction.Shared => StateUnitCall(state: state, result: Err(failure.DbError.Misuse(message: "writing database pages requires a RESERVED lock")))
    transaction.Unlocked => StateUnitCall(state: state, result: Err(failure.DbError.Misuse(message: "writing database pages requires a RESERVED lock")))
  }
}

pure same_generation(left: page.Generation, right: page.Generation) -> Bool {
  left.change_counter == right.change_counter and left.page_count == right.page_count and left.wal_frame == right.wal_frame and same_optional_bytes(left.wal_salt, right.wal_salt)
}

pure same_optional_bytes(left: Bytes?, right: Bytes?) -> Bool {
  if left == null { return right == null }
  if right == null { return false }
  let a = left
  let b = right
  a == b
}

pure snapshot_format_valid(format: page.PageFormat) -> Bool {
  if format.page_size < 512 or format.page_size > 65536 {
    return false
  }
  let usable = format.usable_size
  usable >= 480 and usable <= format.page_size and format.page_size - usable <= 255
}

pure validate_generation(base: page.Generation) -> Result[Unit, failure.DbError] {
  if base.change_counter < 0 or base.change_counter > 4294967295 or base.page_count < 0 or base.page_count > 4294967295 {
    return Err(failure.DbError.Misuse(message: "snapshot base generation is outside the unsigned 32-bit range"))
  }
  if base.wal_salt != null or base.wal_frame != 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL snapshot", message: "journaled commits of a WAL snapshot are not supported"))
  }
  Ok(())
}

pure validate_format(format: page.PageFormat) -> Result[Unit, failure.DbError] {
  let _ = pagecodec.lock_byte_page(format.page_size)?
  if !snapshot_format_valid(format) {
    return Err(failure.DbError.Misuse(message: f"snapshot usable size {format.usable_size} is invalid for page size {format.page_size}"))
  }
  Ok(())
}

proc validate_snapshot(snapshot: page.Snapshot, spilled: Map[Bool], require_page_one: Bool) -> Result[Unit, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "journaled commits with WAL frames are not supported"))
  }
  validate_generation(snapshot.base)?
  if snapshot.page_count < 1 or snapshot.page_count > 4294967295 {
    return Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no valid page 1"))
  }
  validate_format(snapshot.format)?
  let page_size = snapshot.format.page_size
  let lock_page = pagecodec.lock_byte_page(page_size)?
  var parsed_pages: Map[Bytes] = {}
  for {key: key, value: data} in snapshot.overlay {
    let parsed = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => { return Err(failure.DbError.Misuse(message: f"overlay page key {key} is not a decimal page number")) }
    }
    if parsed < 1 or parsed > snapshot.page_count {
      return Err(failure.DbError.Misuse(message: f"page {parsed} is outside 1..{snapshot.page_count}"))
    }
    if parsed == lock_page {
      return Err(failure.DbError.Misuse(message: f"page {parsed} is the lock-byte page"))
    }
    if data.len() != page_size {
      return Err(failure.DbError.Misuse(message: f"page image has {data.len()} bytes, expected {page_size}"))
    }
    parsed_pages[f"{parsed}"] = data
  }
  if snapshot.overlay.len() > 0 or require_page_one {
    match parsed_pages.get("1") {
      Ok(page_one) => {
        let decoded = header.decode(page_one[..100])?
        header.validate_for_write(decoded)?
        if decoded.write_version == 2 or decoded.read_version == 2 {
          return Err(failure.DbError.Unsupported(feature: "WAL mode", message: "journaled commits of a WAL-mode database are not supported"))
        }
        if decoded.page_size != page_size {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header page size {decoded.page_size} does not match snapshot page size {page_size}"))
        }
        if decoded.usable_size != snapshot.format.usable_size {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header usable size {decoded.usable_size} does not match snapshot usable size {snapshot.format.usable_size}"))
        }
        if decoded.page_count != snapshot.page_count {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header page count {decoded.page_count} does not match snapshot page count {snapshot.page_count}"))
        }
      }
      Err(_) => {
        return Err(failure.DbError.Misuse(message: "a commit overlay must include page 1"))
      }
    }
  }
  let old_count = snapshot.base.page_count
  if snapshot.page_count >= old_count + 1 {
    var expected = snapshot.page_count - old_count
    if lock_page >= old_count + 1 and lock_page <= snapshot.page_count {
      expected -= 1
    }
    var seen: Map[Bool] = {}
    var found = 0
    for {key: key, value: _} in parsed_pages {
      let number = match key.parse_int_decimal() {
        Ok(value) => value
        Err(_) => 0
      }
      if number > old_count and number <= snapshot.page_count and !(f"{number}" in seen) {
        seen[f"{number}"] = true
        found += 1
      }
    }
    for {key: key, value: _} in spilled {
      let number = match key.parse_int_decimal() {
        Ok(value) => value
        Err(_) => 0
      }
      if number > old_count and number <= snapshot.page_count and !(f"{number}" in seen) {
        seen[f"{number}"] = true
        found += 1
      }
    }
    if found != expected {
      return Err(failure.DbError.Corrupt(page: snapshot.page_count, message: f"snapshot page count {snapshot.page_count} requires {expected} new pages in the overlay, found {found}"))
    }
  }
  Ok(())
}

pure journal_header_bytes(nonce: Int, original_pages: Int, page_size: Int, record_count: Int, zero_magic: Bool) -> Result[Bytes, failure.DbError] {
  let header = jf.Header(record_count: record_count, nonce: nonce, initial_page_count: original_pages, sector_size: SECTOR_SIZE, page_size: page_size)
  let encoded = jf.encode_header(header)?
  if zero_magic {
    let prefix = zero_bytes(8)?
    return Ok(bytes.concat([prefix, encoded[8..]]))
  }
  Ok(encoded)
}

pure journal_nonce(base: page.Generation, original_pages: Int, page_size: Int) -> Int {
  let mixed = (base.change_counter.word_and(65535) * 2654435761) % 4294967296
  (mixed + original_pages * 131 + page_size) % 4294967296
}

pure journal_dir(journal_path: Path) -> Path {
  journal_path.parent() ?? p"."
}

proc read_generation(ops: model.Ops, state: lock.State, base: page.Generation, format: page.PageFormat) -> StateIntCall {
  let sized = file_size(ops, state, state.handle)
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return StateIntCall(state: sized.state, result: Err(error)) }
  }
  let page_size = format.page_size
  if size == 0 {
    let generation = page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 0)
    if !same_generation(generation, base) {
      return StateIntCall(state: sized.state, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base change counter {base.change_counter} page count {base.page_count} does not match file change counter {generation.change_counter} page count {generation.page_count}")))
    }
    return StateIntCall(state: sized.state, result: Ok(0))
  }
  if size % page_size != 0 {
    return StateIntCall(state: sized.state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is not a whole number of {page_size}-byte pages")))
  }
  let head = read_exact(ops, sized.state, state.handle, 0, 100)
  let data = match head.result {
    Ok(value) => value
    Err(error) => { return StateIntCall(state: head.state, result: Err(error)) }
  }
  let decoded = match header.decode(data) {
    Ok(value) => value
    Err(error) => { return StateIntCall(state: head.state, result: Err(error)) }
  }
  match header.validate_for_write(decoded) {
    Ok(_) => {}
    Err(error) => { return StateIntCall(state: head.state, result: Err(error)) }
  }
  if decoded.write_version == 2 or decoded.read_version == 2 {
    return StateIntCall(state: head.state, result: Err(failure.DbError.Unsupported(feature: "WAL mode", message: "journaled commits to a WAL-mode database are not supported")))
  }
  if decoded.page_size != format.page_size or decoded.usable_size != format.usable_size {
    return StateIntCall(state: head.state, result: Err(failure.DbError.BusySnapshot(message: f"file page size {decoded.page_size} usable size {decoded.usable_size} does not match snapshot page size {format.page_size} usable size {format.usable_size}")))
  }
  let trusted = decoded.page_count > 0 and decoded.version_valid_for == decoded.change_counter
  let file_pages = size / page_size
  let page_count = if trusted { decoded.page_count } else { file_pages }
  if size < page_count * page_size {
    return StateIntCall(state: head.state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is shorter than {page_count} pages")))
  }
  let generation = page.Generation(change_counter: decoded.change_counter, page_count: page_count, wal_salt: null, wal_frame: 0)
  if !same_generation(generation, base) {
    return StateIntCall(state: head.state, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base change counter {base.change_counter} page count {base.page_count} does not match file change counter {generation.change_counter} page count {generation.page_count}")))
  }
  StateIntCall(state: head.state, result: Ok(file_pages))
}

## Begins a journaled write transaction over the database handle in state and creates journal_path. Requires the base snapshot's generation to match the file, takes SHARED then RESERVED authority, writes a journal header with the original page count and returns the transaction. Negative limits, WAL snapshots, WAL-mode databases, invalid snapshots and a hot journal already at journal_path fail before the journal is created or truncated; a hot journal refusal is BusyRecovery.
export proc begin(ops: model.Ops, state: lock.State, journal_path: Path, base: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel) -> BeginCall {
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return BeginCall(state: state, txn: null, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if base.overlay.len() != 0 {
    return BeginCall(state: state, txn: null, result: Err(failure.DbError.Misuse(message: "a begin base snapshot must have an empty overlay")))
  }
  if base.page_count < 1 or base.page_count > 4294967295 {
    return BeginCall(state: state, txn: null, result: Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no valid page 1")))
  }
  if base.frames.len() > 0 {
    return BeginCall(state: state, txn: null, result: Err(failure.DbError.Unsupported(feature: "WAL frames", message: "journaled commits with WAL frames are not supported")))
  }
  match validate_generation(base.base) {
    Ok(_) => {}
    Err(error) => { return BeginCall(state: state, txn: null, result: Err(error)) }
  }
  match validate_format(base.format) {
    Ok(_) => {}
    Err(error) => { return BeginCall(state: state, txn: null, result: Err(error)) }
  }
  var current = state
  if current.level == transaction.Unlocked {
    let shared = lock.lock(ops, current, transaction.Shared)
    current = shared.state
    match shared.result {
      Ok(_) => {}
      Err(error) => { return BeginCall(state: current, txn: null, result: Err(error)) }
    }
  }
  if current.level == transaction.Shared {
    let reserved = lock.lock(ops, current, transaction.Reserved)
    current = reserved.state
    match reserved.result {
      Ok(_) => {}
      Err(error) => { return BeginCall(state: current, txn: null, result: Err(error)) }
    }
  }
  let existing = ops.open(current.store, journal_path, model.OpenOptions(writable: false))
  current = with_store(current, existing.store)
  match existing.result {
    Ok(handle) => {
      let sized = file_size(ops, current, handle)
      current = sized.state
      var hot = false
      match sized.result {
        Ok(size) => if size > 0 {
          let first = ops.read(current.store, handle, 0, 1)
          current = with_store(current, first.store)
          match first.result {
            Ok(data) => if data.len() > 0 and (data.byte_at(0) ?? 0) != 0 { hot = true }
            Err(error) => {
              let closed = ops.close(current.store, handle)
              let after = with_store(current, closed.store)
              return BeginCall(state: after, txn: null, result: Err(map_io("read journal", error)))
            }
          }
        }
        Err(error) => {
          let closed = ops.close(current.store, handle)
          let after = with_store(current, closed.store)
          return BeginCall(state: after, txn: null, result: Err(error))
        }
      }
      let closed = ops.close(current.store, handle)
      current = with_store(current, closed.store)
      match closed.result {
        Ok(_) => {}
        Err(error) => { return BeginCall(state: current, txn: null, result: Err(map_io("close journal", error))) }
      }
      if hot {
        return BeginCall(state: current, txn: null, result: Err(failure.DbError.BusyRecovery(message: "a hot rollback journal requires recovery before a new commit")))
      }
    }
    Err(error) => match error {
      model.IoError.NotFound {..} => {}
      else => { return BeginCall(state: current, txn: null, result: Err(map_io("open journal", error))) }
    }
  }
  let generation = read_generation(ops, current, base.base, base.format)
  current = generation.state
  let original_pages = match generation.result {
    Ok(value) => value
    Err(error) => { return BeginCall(state: current, txn: null, result: Err(error)) }
  }
  let opened = ops.open(current.store, journal_path, model.OpenOptions(writable: true, create: true))
  current = with_store(current, opened.store)
  let journal_handle = match opened.result {
    Ok(handle) => handle
    Err(error) => { return BeginCall(state: current, txn: null, result: Err(map_io("open journal", error))) }
  }
  let cleared = ops.truncate(current.store, journal_handle, 0)
  current = with_store(current, cleared.store)
  match cleared.result {
    Ok(_) => {}
    Err(error) => {
      let closed = ops.close(current.store, journal_handle)
      let after = with_store(current, closed.store)
      return BeginCall(state: after, txn: null, result: Err(map_io("truncate journal", error)))
    }
  }
  let page_size = base.format.page_size
  let nonce = journal_nonce(base.base, original_pages, page_size)
  let initial_count = match sync {
    transaction.SyncOff => 4294967295
    else => 0
  }
  let zero_magic = sync != transaction.SyncOff
  let header_bytes = match journal_header_bytes(nonce, original_pages, page_size, initial_count, zero_magic) {
    Ok(value) => value
    Err(error) => {
      let closed = ops.close(current.store, journal_handle)
      let after = with_store(current, closed.store)
      return BeginCall(state: after, txn: null, result: Err(error))
    }
  }
  let written = write_all(ops, current, journal_handle, 0, header_bytes)
  current = written.state
  match written.result {
    Ok(_) => {}
    Err(error) => {
      let closed = ops.close(current.store, journal_handle)
      let after = with_store(current, closed.store)
      return BeginCall(state: after, txn: null, result: Err(error))
    }
  }
  var journaled: Map[Bool] = {}
  var spilled: Map[Bool] = {}
  let active = WriteTxn(
    state: current,
    journal_path: journal_path,
    journal_handle: journal_handle,
    page_size: page_size,
    base: base.base,
    sync: sync,
    nonce: nonce,
    original_pages: original_pages,
    offset: SECTOR_SIZE,
    record_count: 0,
    dir_synced: false,
    journaled: journaled,
    spilled: spilled,
  )
  BeginCall(state: current, txn: active, result: Ok(()))
}

proc sync_journal(ops: model.Ops, txn: WriteTxn) -> TxnCall {
  let exclusive = ensure_exclusive(ops, txn.state)
  var current = with_txn_state(txn, exclusive.state)
  match exclusive.result {
    Ok(_) => {}
    Err(error) => { return TxnCall(txn: current, result: Err(error)) }
  }
  match current.sync {
    transaction.SyncOff => { return TxnCall(txn: current, result: Ok(())) }
    transaction.SyncNormal => {
      let prefix = bytes.concat([jf.magic(), be_bytes(current.record_count, 4)])
      let patched = write_all(ops, current.state, current.journal_handle, 0, prefix)
      current = with_txn_state(current, patched.state)
      match patched.result {
        Ok(_) => {}
        Err(error) => { return TxnCall(txn: current, result: Err(error)) }
      }
      let synced = ops.sync(current.state.store, current.journal_handle)
      current = with_txn_state(current, with_store(current.state, synced.store))
      match synced.result {
        Ok(_) => {}
        Err(error) => { return TxnCall(txn: current, result: Err(map_io("sync journal", error))) }
      }
    }
    else => {
      let first = ops.sync(current.state.store, current.journal_handle)
      current = with_txn_state(current, with_store(current.state, first.store))
      match first.result {
        Ok(_) => {}
        Err(error) => { return TxnCall(txn: current, result: Err(map_io("sync journal", error))) }
      }
      let prefix = bytes.concat([jf.magic(), be_bytes(current.record_count, 4)])
      let patched = write_all(ops, current.state, current.journal_handle, 0, prefix)
      current = with_txn_state(current, patched.state)
      match patched.result {
        Ok(_) => {}
        Err(error) => { return TxnCall(txn: current, result: Err(error)) }
      }
      let second = ops.sync(current.state.store, current.journal_handle)
      current = with_txn_state(current, with_store(current.state, second.store))
      match second.result {
        Ok(_) => {}
        Err(error) => { return TxnCall(txn: current, result: Err(map_io("sync journal", error))) }
      }
    }
  }
  if !current.dir_synced {
    let directory = ops.sync_dir(current.state.store, journal_dir(current.journal_path))
    current = with_txn_state(current, with_store(current.state, directory.store))
    match directory.result {
      Ok(_) => {}
      Err(error) => { return TxnCall(txn: current, result: Err(map_io("sync journal directory", error))) }
    }
    current.dir_synced = true
  }
  TxnCall(txn: current, result: Ok(()))
}

pure journal_page_for_write(page_number: Int, snapshot: page.Snapshot, page_size: Int) -> Result[Unit, failure.DbError] {
  let lock_page = pagecodec.lock_byte_page(page_size)?
  if page_number < 1 or page_number > snapshot.page_count {
    return Err(failure.DbError.Misuse(message: f"page {page_number} is outside 1..{snapshot.page_count}"))
  }
  if page_number == lock_page {
    return Err(failure.DbError.Misuse(message: f"page {page_number} is the lock-byte page"))
  }
  Ok(())
}

proc journal_page(ops: model.Ops, txn: WriteTxn, page_number: Int) -> TxnCall {
  if page_number > txn.original_pages {
    return TxnCall(txn: txn, result: Ok(()))
  }
  let key = f"{page_number}"
  if key in txn.journaled {
    return TxnCall(txn: txn, result: Ok(()))
  }
  if page_number < 1 {
    return TxnCall(txn: txn, result: Err(failure.DbError.Misuse(message: f"page {page_number} is not positive")))
  }
  let offset = match page_offset(page_number, txn.page_size) {
    Ok(value) => value
    Err(error) => { return TxnCall(txn: txn, result: Err(error)) }
  }
  let old = read_exact(ops, txn.state, txn.state.handle, offset, txn.page_size)
  var current = with_txn_state(txn, old.state)
  let old_data = match old.result {
    Ok(value) => value
    Err(error) => { return TxnCall(txn: current, result: Err(error)) }
  }
  let record = match jf.make_record(page_number, old_data, txn.nonce) {
    Ok(value) => value
    Err(error) => { return TxnCall(txn: current, result: Err(error)) }
  }
  let encoded = match jf.encode_record(record) {
    Ok(value) => value
    Err(error) => { return TxnCall(txn: current, result: Err(error)) }
  }
  let written = write_all(ops, current.state, current.journal_handle, current.offset, encoded)
  current = with_txn_state(current, written.state)
  match written.result {
    Ok(_) => {}
    Err(error) => { return TxnCall(txn: current, result: Err(error)) }
  }
  var next = current
  next.offset += 4 + txn.page_size + 4
  next.record_count += 1
  var journaled = next.journaled
  journaled[key] = true
  next.journaled = journaled
  TxnCall(txn: next, result: Ok(()))
}

proc journal_remaining(ops: model.Ops, txn: WriteTxn, snapshot: page.Snapshot) -> TxnCall {
  var numbers: List[Int] = []
  for {key: key, value: _} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    if number >= 1 and number <= txn.original_pages {
      numbers += [number]
    }
  }
  if snapshot.page_count < txn.original_pages {
    var number = snapshot.page_count + 1
    while number <= txn.original_pages {
      numbers += [number]
      number += 1
    }
  }
  var current = txn
  for number in sort_ints(numbers) {
    let call = journal_page(ops, current, number)
    current = call.txn
    match call.result {
      Ok(_) => {}
      Err(error) => { return TxnCall(txn: current, result: Err(error)) }
    }
  }
  TxnCall(txn: current, result: Ok(()))
}

proc spill_selected(ops: model.Ops, txn: WriteTxn, snapshot: page.Snapshot, selected: List[Int]) -> WorkCall {
  let exclusive = ensure_exclusive(ops, txn.state)
  var current = with_txn_state(txn, exclusive.state)
  match exclusive.result {
    Ok(_) => {}
    Err(error) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(error)) }
  }
  for number in selected {
    match journal_page_for_write(number, snapshot, current.page_size) {
      Ok(_) => {}
      Err(error) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(error)) }
    }
    let journaled = journal_page(ops, current, number)
    current = journaled.txn
    match journaled.result {
      Ok(_) => {}
      Err(error) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(error)) }
    }
  }
  let synced = sync_journal(ops, current)
  current = synced.txn
  match synced.result {
    Ok(_) => {}
    Err(error) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(error)) }
  }
  for number in selected {
    let image = match snapshot.overlay.get(f"{number}") {
      Ok(value) => value
      Err(_) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(failure.DbError.Misuse(message: f"page {number} is missing from the overlay"))) }
    }
    let offset = match page_offset(number, current.page_size) {
      Ok(value) => value
      Err(error) => { return WorkCall(txn: current, snapshot: snapshot, result: Err(error)) }
    }
    let written = write_all(ops, current.state, current.state.handle, offset, image)
    current = with_txn_state(current, written.state)
    match written.result {
      Ok(_) => {}
      Err(error) => {
        let cleaned = abandon_on_readonly(ops, current, error)
        let after = with_txn_state(current, cleaned.state)
        return WorkCall(txn: after, snapshot: snapshot, result: Err(error))
      }
    }
  }
  var overlay: Map[Bytes] = {}
  var spilled = current.spilled
  for number in selected {
    spilled[f"{number}"] = true
  }
  for {key: key, value: data} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    var kept = true
    for chosen in selected {
      if chosen == number { kept = false }
    }
    if kept {
      overlay[key] = data
    }
  }
  current.spilled = spilled
  let reduced = page.Snapshot(
    path: snapshot.path,
    base: snapshot.base,
    format: snapshot.format,
    page_count: snapshot.page_count,
    overlay: overlay,
    frames: snapshot.frames,
    wal_path: snapshot.wal_path,
  )
  WorkCall(txn: current, snapshot: reduced, result: Ok(()))
}

proc abandon_journal(ops: model.Ops, txn: WriteTxn) -> StateUnitCall {
  var current = txn.state
  let closed = ops.close(current.store, txn.journal_handle)
  current = with_store(current, closed.store)
  let unlinked = ops.unlink(current.store, txn.journal_path)
  current = with_store(current, unlinked.store)
  let directory = ops.sync_dir(current.store, journal_dir(txn.journal_path))
  current = with_store(current, directory.store)
  StateUnitCall(state: current, result: Ok(()))
}

proc abandon_on_readonly(ops: model.Ops, txn: WriteTxn, error: failure.DbError) -> StateUnitCall {
  match error {
    failure.DbError.ReadOnly {..} => abandon_journal(ops, txn)
    else => StateUnitCall(state: txn.state, result: Ok(()))
  }
}

pure select_spill_pages(snapshot: page.Snapshot, target: Int) -> List[Int] {
  var candidates: List[Int] = []
  for {key: key, value: _} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    if number > 1 {
      candidates += [number]
    }
  }
  let ordered = sort_ints(candidates)
  let excess = if snapshot.overlay.len() > target { snapshot.overlay.len() - target } else { 0 }
  let take = if excess < ordered.len() { excess } else { ordered.len() }
  var chosen: List[Int] = []
  var index = ordered.len() - take
  while index < ordered.len() {
    chosen += [ordered[index]]
    index += 1
  }
  sort_ints(chosen)
}

## Spills dirty pages from snapshot when its overlay exceeds limits.dirty_pages, journaling each old page image and writing page images other than page 1 to the database. Returns a snapshot whose overlay keeps page 1 and at most the limit, or only page 1 when the limit is zero; when the overlay already fits, nothing is written and the same snapshot is returned.
export proc spill(ops: model.Ops, txn: WriteTxn, snapshot: page.Snapshot, limits: transaction.Limits) -> SpillCall {
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return SpillCall(txn: txn, snapshot: snapshot, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if !same_generation(snapshot.base, txn.base) {
    return SpillCall(txn: txn, snapshot: snapshot, result: Err(failure.DbError.BusySnapshot(message: "snapshot base generation does not match the transaction base")))
  }
  if snapshot.format.page_size != txn.page_size {
    return SpillCall(txn: txn, snapshot: snapshot, result: Err(failure.DbError.Misuse(message: f"snapshot page size {snapshot.format.page_size} does not match transaction page size {txn.page_size}")))
  }
  match validate_snapshot(snapshot, txn.spilled, snapshot.overlay.len() > 0 or snapshot.page_count != txn.base.page_count) {
    Ok(_) => {}
    Err(error) => { return SpillCall(txn: txn, snapshot: snapshot, result: Err(error)) }
  }
  let target = if limits.dirty_pages < 1 { 1 } else { limits.dirty_pages }
  if snapshot.overlay.len() <= target {
    return SpillCall(txn: txn, snapshot: snapshot, result: Ok(()))
  }
  let selected = select_spill_pages(snapshot, target)
  if selected.len() == 0 {
    return SpillCall(txn: txn, snapshot: snapshot, result: Ok(()))
  }
  let work = spill_selected(ops, txn, snapshot, selected)
  SpillCall(txn: work.txn, snapshot: work.snapshot, result: work.result)
}

proc commit_page_one(snapshot: page.Snapshot, base: page.Generation) -> Result[Bytes, failure.DbError] {
  let page_one = match snapshot.overlay.get("1") {
    Ok(value) => value
    Err(_) => { return Err(failure.DbError.Misuse(message: "a commit overlay must include page 1")) }
  }
  let previous = header.decode(page_one[..100])?
  header.validate_for_write(previous)?
  let next_counter = (base.change_counter + 1) % 4294967296
  var next_header = previous
  next_header.change_counter = next_counter
  next_header.page_count = snapshot.page_count
  next_header.version_valid_for = next_counter
  let encoded = header.encode(next_header)?
  Ok(bytes.concat([encoded, page_one[100..]]))
}

proc close_journal(ops: model.Ops, txn: WriteTxn) -> StateUnitCall {
  let call = ops.close(txn.state.store, txn.journal_handle)
  let next = with_store(txn.state, call.store)
  match call.result {
    Ok(_) => StateUnitCall(state: next, result: Ok(()))
    Err(error) => StateUnitCall(state: next, result: Err(map_io("close journal", error)))
  }
}

## Finishes a live write transaction with a journaled commit of snapshot, spilling dirty pages above limits.dirty_pages, writing the remaining pages with page 1's advanced change counter, syncing per the transaction's level, and deleting the journal. The returned state carries EXCLUSIVE authority.
export proc finish(ops: model.Ops, txn: WriteTxn, snapshot: page.Snapshot, limits: transaction.Limits) -> CommitCall {
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return CommitCall(state: txn.state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if !same_generation(snapshot.base, txn.base) {
    return CommitCall(state: txn.state, result: Err(failure.DbError.BusySnapshot(message: "snapshot base generation does not match the transaction base")))
  }
  if snapshot.format.page_size != txn.page_size {
    return CommitCall(state: txn.state, result: Err(failure.DbError.Misuse(message: f"snapshot page size {snapshot.format.page_size} does not match transaction page size {txn.page_size}")))
  }
  match validate_snapshot(snapshot, txn.spilled, snapshot.overlay.len() > 0 or snapshot.page_count != txn.base.page_count) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: txn.state, result: Err(error)) }
  }
  var current = txn
  var final_snapshot = snapshot
  let target = if limits.dirty_pages < 1 { 1 } else { limits.dirty_pages }
  if final_snapshot.overlay.len() > target {
    let selected = select_spill_pages(final_snapshot, target)
    if selected.len() > 0 {
      let spilled = spill_selected(ops, current, final_snapshot, selected)
      current = spilled.txn
      final_snapshot = spilled.snapshot
      match spilled.result {
        Ok(_) => {}
        Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
      }
    }
  }
  if final_snapshot.overlay.len() == 0 {
    if current.record_count > 0 or current.spilled.len() > 0 {
      let restored = rollback(ops, current, limits)
      return CommitCall(state: restored.state, result: restored.result)
    }
    let closed = close_journal(ops, current)
    current = with_txn_state(current, closed.state)
    match closed.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
    }
    let unlinked = ops.unlink(current.state.store, current.journal_path)
    current = with_txn_state(current, with_store(current.state, unlinked.store))
    match unlinked.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current.state, result: Err(map_io("delete journal", error))) }
    }
    if current.sync != transaction.SyncOff {
      let directory = ops.sync_dir(current.state.store, journal_dir(current.journal_path))
      current = with_txn_state(current, with_store(current.state, directory.store))
      match directory.result {
        Ok(_) => {}
        Err(error) => { return CommitCall(state: current.state, result: Err(map_io("sync journal directory", error))) }
      }
    }
    return CommitCall(state: current.state, result: Ok(()))
  }
  let remaining = journal_remaining(ops, current, final_snapshot)
  current = remaining.txn
  match remaining.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
  }
  let page_size = current.page_size
  let page_one = match commit_page_one(final_snapshot, current.base) {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
  }
  let synced = sync_journal(ops, current)
  current = synced.txn
  match synced.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
  }
  var numbers: List[Int] = []
  for {key: key, value: _} in final_snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    numbers += [number]
  }
  for number in sort_ints(numbers) {
    let image = if number == 1 {
      page_one
    } else {
      match final_snapshot.overlay.get(f"{number}") {
        Ok(value) => value
        Err(_) => { return CommitCall(state: current.state, result: Err(failure.DbError.Misuse(message: f"page {number} is missing from the overlay"))) }
      }
    }
    let offset = match page_offset(number, page_size) {
      Ok(value) => value
      Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
    }
    let written = write_all(ops, current.state, current.state.handle, offset, image)
    current = with_txn_state(current, written.state)
    match written.result {
      Ok(_) => {}
      Err(error) => {
        let cleaned = abandon_on_readonly(ops, current, error)
        let after = with_txn_state(current, cleaned.state)
        return CommitCall(state: after.state, result: Err(error))
      }
    }
  }
  let target_bytes = final_snapshot.page_count * page_size
  let sized = file_size(ops, current.state, current.state.handle)
  current = with_txn_state(current, sized.state)
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
  }
  if size != target_bytes {
    let resized = ops.truncate(current.state.store, current.state.handle, target_bytes)
    current = with_txn_state(current, with_store(current.state, resized.store))
    match resized.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current.state, result: Err(map_io("resize database", error))) }
    }
  }
  if current.sync != transaction.SyncOff {
    let synced_db = ops.sync(current.state.store, current.state.handle)
    current = with_txn_state(current, with_store(current.state, synced_db.store))
    match synced_db.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current.state, result: Err(map_io("sync database", error))) }
    }
    match current.sync {
      transaction.SyncExtra => {
        let directory = ops.sync_dir(current.state.store, journal_dir(current.journal_path))
        current = with_txn_state(current, with_store(current.state, directory.store))
        match directory.result {
          Ok(_) => {}
          Err(error) => { return CommitCall(state: current.state, result: Err(map_io("sync database directory", error))) }
        }
      }
      else => {}
    }
  }
  let closed = close_journal(ops, current)
  current = with_txn_state(current, closed.state)
  match closed.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current.state, result: Err(error)) }
  }
  let unlinked = ops.unlink(current.state.store, current.journal_path)
  current = with_txn_state(current, with_store(current.state, unlinked.store))
  match unlinked.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current.state, result: Err(map_io("delete journal", error))) }
  }
  if current.sync != transaction.SyncOff {
    let directory = ops.sync_dir(current.state.store, journal_dir(current.journal_path))
    current = with_txn_state(current, with_store(current.state, directory.store))
    match directory.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current.state, result: Err(map_io("sync journal directory", error))) }
    }
  }
  CommitCall(state: current.state, result: Ok(()))
}

## Atomically commits snapshot's overlay to the database handle in state with a DELETE-mode rollback journal at journal_path. Validates the snapshot and its base generation before creating the journal, spills dirty pages above limits.dirty_pages, and honours sync's durability level. The returned state carries the EXCLUSIVE authority reached; on failure after the journal is created it is left for rollback or recovery, except that a read-only handle's commit removes the journal it created without touching the database.
export proc commit(ops: model.Ops, state: lock.State, journal_path: Path, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel) -> CommitCall {
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return CommitCall(state: state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if snapshot.page_count < 1 or snapshot.page_count > 4294967295 {
    return CommitCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no valid page 1")))
  }
  match validate_generation(snapshot.base) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  match validate_format(snapshot.format) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  var empty_overlay: Map[Bytes] = {}
  var no_spilled: Map[Bool] = {}
  let require_page_one = snapshot.overlay.len() > 0 or snapshot.page_count != snapshot.base.page_count
  match validate_snapshot(snapshot, no_spilled, require_page_one) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  let base_snapshot = page.Snapshot(
    path: snapshot.path,
    base: snapshot.base,
    format: snapshot.format,
    page_count: snapshot.base.page_count,
    overlay: empty_overlay,
    frames: snapshot.frames,
    wal_path: snapshot.wal_path,
  )
  let begun = begin(ops, state, journal_path, base_snapshot, limits, sync)
  match begun.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: begun.state, result: Err(error)) }
  }
  let active = match begun.txn {
    txn_value => txn_value
  }
  if active == null {
    return CommitCall(state: begun.state, result: Err(failure.DbError.Misuse(message: "journal begin returned no transaction")))
  }
  let txn = active
  finish(ops, txn, snapshot, limits)
}

## Commits snapshot's overlay directly to the database handle without a rollback journal. Requires the UnsafeNonDurable durability profile; refuses negative limits, invalid snapshots, WAL snapshots, WAL-mode databases and a stale base generation before writing any page. Writes every overlay page in page order with page 1's change counter advanced, resizes the file to the snapshot page count, syncs unless sync is SyncOff, syncs the database directory for SyncExtra, and creates no journal file so a failed or interrupted commit cannot be rolled back. The returned state carries EXCLUSIVE authority.
export proc commit_no_journal(ops: model.Ops, state: lock.State, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel, profile: conn.DurabilityProfile) -> CommitCall {
  if profile != conn.UnsafeNonDurable {
    return CommitCall(state: state, result: Err(failure.DbError.Unsupported(feature: "journal mode", message: "unsupported: journal mode OFF requires the unsafe non-durable connection profile (PRAGMA journal_mode = OFF)")))
  }
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return CommitCall(state: state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if snapshot.page_count < 1 or snapshot.page_count > 4294967295 {
    return CommitCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no valid page 1")))
  }
  match validate_generation(snapshot.base) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  match validate_format(snapshot.format) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  var empty_spilled: Map[Bool] = {}
  let require_page_one = snapshot.overlay.len() > 0 or snapshot.page_count != snapshot.base.page_count
  match validate_snapshot(snapshot, empty_spilled, require_page_one) {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  let exclusive = ensure_exclusive(ops, state)
  var current = exclusive.state
  match exclusive.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  let generation = read_generation(ops, current, snapshot.base, snapshot.format)
  current = generation.state
  match generation.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  if snapshot.overlay.len() == 0 {
    return CommitCall(state: current, result: Ok(()))
  }
  let page_one = match commit_page_one(snapshot, snapshot.base) {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  let page_size = snapshot.format.page_size
  var numbers: List[Int] = []
  for {key: key, value: _} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    numbers += [number]
  }
  for number in sort_ints(numbers) {
    let image = if number == 1 {
      page_one
    } else {
      match snapshot.overlay.get(f"{number}") {
        Ok(value) => value
        Err(_) => { return CommitCall(state: current, result: Err(failure.DbError.Misuse(message: f"page {number} is missing from the overlay"))) }
      }
    }
    let offset = match page_offset(number, page_size) {
      Ok(value) => value
      Err(error) => { return CommitCall(state: current, result: Err(error)) }
    }
    let written = write_all(ops, current, current.handle, offset, image)
    current = written.state
    match written.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current, result: Err(error)) }
    }
  }
  let target_bytes = snapshot.page_count * page_size
  let sized = file_size(ops, current, current.handle)
  current = sized.state
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  if size != target_bytes {
    let resized = ops.truncate(current.store, current.handle, target_bytes)
    current = with_store(current, resized.store)
    match resized.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current, result: Err(map_io("resize database", error))) }
    }
  }
  if sync != transaction.SyncOff {
    let synced = ops.sync(current.store, current.handle)
    current = with_store(current, synced.store)
    match synced.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(state: current, result: Err(map_io("sync database", error))) }
    }
    match sync {
      transaction.SyncExtra => {
        let db_path: Path? = snapshot.path
        if db_path != null {
          let parent = (db_path ?? p".").parent() ?? p"."
          let directory = ops.sync_dir(current.store, parent)
          current = with_store(current, directory.store)
          match directory.result {
            Ok(_) => {}
            Err(error) => { return CommitCall(state: current, result: Err(map_io("sync database directory", error))) }
          }
        }
      },
      else => {}
    }
  }
  CommitCall(state: current, result: Ok(()))
}

proc apply_plan(ops: model.Ops, state: lock.State, plan: jf.RecoveryPlan, page_size: Int) -> StateUnitCall {
  var current = state
  let target_pages = plan.target_page_count
  if target_pages != null {
    let target = target_pages
    let target_bytes = target * page_size
    let sized = file_size(ops, current, current.handle)
    current = sized.state
    let size = match sized.result {
      Ok(value) => value
      Err(error) => { return StateUnitCall(state: current, result: Err(error)) }
    }
    if size != target_bytes {
      let resized = ops.truncate(current.store, current.handle, target_bytes)
      current = with_store(current, resized.store)
      match resized.result {
        Ok(_) => {}
        Err(error) => { return StateUnitCall(state: current, result: Err(map_io("resize database", error))) }
      }
    }
  }
  for entry in plan.pages {
    let offset = match page_offset(entry.page_number, page_size) {
      Ok(value) => value
      Err(error) => { return StateUnitCall(state: current, result: Err(error)) }
    }
    let written = write_all(ops, current, current.handle, offset, entry.data)
    current = written.state
    match written.result {
      Ok(_) => {}
      Err(error) => { return StateUnitCall(state: current, result: Err(error)) }
    }
  }
  StateUnitCall(state: current, result: Ok(()))
}

proc read_journal_bytes(ops: model.Ops, state: lock.State, handle: model.Handle, limits: transaction.Limits) -> StateBytesCall {
  let sized = file_size(ops, state, handle)
  var current = sized.state
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return StateBytesCall(state: current, result: Err(error)) }
  }
  if limits.value_bytes > 0 and size > limits.value_bytes {
    return StateBytesCall(state: current, result: Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: f"journal of {size} bytes exceeds the value_bytes limit of {limits.value_bytes}")))
  }
  if size == 0 {
    return StateBytesCall(state: current, result: Ok(bytes.from_text("")))
  }
  let data = read_exact(ops, current, handle, 0, size)
  current = data.state
  match data.result {
    Ok(value) => StateBytesCall(state: current, result: Ok(value))
    Err(error) => StateBytesCall(state: current, result: Err(error))
  }
}

proc unlink_journal(ops: model.Ops, state: lock.State, journal_path: Path) -> StateUnitCall {
  let unlinked = ops.unlink(state.store, journal_path)
  let next = with_store(state, unlinked.store)
  match unlinked.result {
    Ok(_) => {}
    Err(error) => { return StateUnitCall(state: next, result: Err(map_io("delete journal", error))) }
  }
  let directory = ops.sync_dir(next.store, journal_dir(journal_path))
  let after = with_store(next, directory.store)
  match directory.result {
    Ok(_) => {}
    Err(error) => { return StateUnitCall(state: after, result: Err(map_io("sync journal directory", error))) }
  }
  StateUnitCall(state: after, result: Ok(()))
}

## Rolls back the live transaction to its original database state by playing the journal back, syncing the database, closing and removing the journal. The returned state carries EXCLUSIVE authority.
export proc rollback(ops: model.Ops, txn: WriteTxn, limits: transaction.Limits) -> RollbackCall {
  if limits.value_bytes < 0 {
    return RollbackCall(state: txn.state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  let synced = sync_journal(ops, txn)
  var current = synced.txn
  match synced.result {
    Ok(_) => {}
    Err(error) => { return RollbackCall(state: current.state, result: Err(error)) }
  }
  let bytes_call = read_journal_bytes(ops, current.state, current.journal_handle, limits)
  current = with_txn_state(current, bytes_call.state)
  let data = match bytes_call.result {
    Ok(value) => value
    Err(error) => {
      let closed = close_journal(ops, current)
      return RollbackCall(state: closed.state, result: Err(error))
    }
  }
  let closed = close_journal(ops, current)
  current = with_txn_state(current, closed.state)
  match closed.result {
    Ok(_) => {}
    Err(error) => { return RollbackCall(state: current.state, result: Err(error)) }
  }
  if data.len() == 0 or (data.byte_at(0) ?? 0) == 0 or jf.decode_super_journal(data) != null {
    return RollbackCall(state: current.state, result: Err(failure.DbError.Corrupt(page: 0, message: "live journal has no valid header for rollback")))
  }
  let plan = jf.recovery(data, false)
  let page_size = current.page_size
  let applied = apply_plan(ops, current.state, plan, page_size)
  current = with_txn_state(current, applied.state)
  match applied.result {
    Ok(_) => {}
    Err(error) => { return RollbackCall(state: current.state, result: Err(error)) }
  }
  let synced_db = ops.sync(current.state.store, current.state.handle)
  current = with_txn_state(current, with_store(current.state, synced_db.store))
  match synced_db.result {
    Ok(_) => {}
    Err(error) => { return RollbackCall(state: current.state, result: Err(map_io("sync database", error))) }
  }
  let removed = unlink_journal(ops, current.state, current.journal_path)
  current = with_txn_state(current, removed.state)
  match removed.result {
    Ok(_) => {}
    Err(error) => { return RollbackCall(state: current.state, result: Err(error)) }
  }
  RollbackCall(state: current.state, result: Ok(()))
}

## Restores the database to a retained savepoint snapshot inside the live transaction: plays the journal back to the original state, journals the savepoint's remaining overlay pages, syncs the journal and writes the savepoint's non-header pages, keeping the transaction's journal hot for its later commit or rollback.
export proc rollback_to(ops: model.Ops, txn: WriteTxn, savepoint: page.Snapshot, limits: transaction.Limits) -> RollbackToCall {
  if limits.value_bytes < 0 {
    return RollbackToCall(txn: txn, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if !same_generation(savepoint.base, txn.base) {
    return RollbackToCall(txn: txn, result: Err(failure.DbError.BusySnapshot(message: "savepoint base generation does not match the transaction base")))
  }
  if savepoint.format.page_size != txn.page_size {
    return RollbackToCall(txn: txn, result: Err(failure.DbError.Misuse(message: f"savepoint page size {savepoint.format.page_size} does not match transaction page size {txn.page_size}")))
  }
  match validate_snapshot(savepoint, txn.spilled, savepoint.overlay.len() > 0 or savepoint.page_count != txn.base.page_count) {
    Ok(_) => {}
    Err(error) => { return RollbackToCall(txn: txn, result: Err(error)) }
  }
  let synced = sync_journal(ops, txn)
  var current = synced.txn
  match synced.result {
    Ok(_) => {}
    Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
  }
  let bytes_call = read_journal_bytes(ops, current.state, current.journal_handle, limits)
  current = with_txn_state(current, bytes_call.state)
  let data = match bytes_call.result {
    Ok(value) => value
    Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
  }
  if data.len() == 0 or (data.byte_at(0) ?? 0) == 0 or jf.decode_super_journal(data) != null {
    return RollbackToCall(txn: current, result: Err(failure.DbError.Corrupt(page: 0, message: "live journal has no valid header for rollback")))
  }
  let plan = jf.recovery(data, false)
  let applied = apply_plan(ops, current.state, plan, current.page_size)
  current = with_txn_state(current, applied.state)
  match applied.result {
    Ok(_) => {}
    Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
  }
  var savepoint_pages: List[Int] = []
  for {key: key, value: _} in savepoint.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => 0
    }
    if number > 1 {
      savepoint_pages += [number]
    }
  }
  for number in sort_ints(savepoint_pages) {
    let journaled = journal_page(ops, current, number)
    current = journaled.txn
    match journaled.result {
      Ok(_) => {}
      Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
    }
  }
  let published = sync_journal(ops, current)
  current = published.txn
  match published.result {
    Ok(_) => {}
    Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
  }
  for number in sort_ints(savepoint_pages) {
    let image = match savepoint.overlay.get(f"{number}") {
      Ok(value) => value
      Err(_) => { return RollbackToCall(txn: current, result: Err(failure.DbError.Misuse(message: f"savepoint page {number} is missing from the overlay"))) }
    }
    let offset = match page_offset(number, current.page_size) {
      Ok(value) => value
      Err(error) => { return RollbackToCall(txn: current, result: Err(error)) }
    }
    let written = write_all(ops, current.state, current.state.handle, offset, image)
    current = with_txn_state(current, written.state)
    match written.result {
      Ok(_) => {}
      Err(error) => {
        let cleaned = abandon_on_readonly(ops, current, error)
        let after = with_txn_state(current, cleaned.state)
        return RollbackToCall(txn: after, result: Err(error))
      }
    }
  }
  var empty_spilled: Map[Bool] = {}
  current.spilled = empty_spilled
  RollbackToCall(txn: current, result: Ok(()))
}

## Recovers the database behind an open handle from the rollback journal at journal_path while state holds at least a SHARED lock. Absent means no journal file; Cold means a journal exists with a zero first byte or, while holding only SHARED, another connection's RESERVED lock; otherwise the journal is played back, the database synced, and the journal removed before returning Recovered with EXCLUSIVE authority. Reads the journal only within limits.value_bytes when it is positive; super-journal pointers fail closed as Unsupported.
export proc recover(ops: model.Ops, state: lock.State, journal_path: Path, limits: transaction.Limits) -> RecoverCall {
  if limits.value_bytes < 0 {
    return RecoverCall(state: state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if state.level == transaction.Unlocked {
    return RecoverCall(state: state, result: Err(failure.DbError.Misuse(message: "hot journal recovery requires at least a SHARED lock")))
  }
  let opened = ops.open(state.store, journal_path, model.OpenOptions(writable: false))
  var current = with_store(state, opened.store)
  let handle = match opened.result {
    Ok(value) => value
    Err(error) => match error {
      model.IoError.NotFound {..} => { return RecoverCall(state: current, result: Ok(Absent)) }
      else => { return RecoverCall(state: current, result: Err(map_io("open journal", error))) }
    }
  }
  let bytes_call = read_journal_bytes(ops, current, handle, limits)
  current = bytes_call.state
  let data = match bytes_call.result {
    Ok(value) => value
    Err(error) => {
      let closed = ops.close(current.store, handle)
      let after = with_store(current, closed.store)
      return RecoverCall(state: after, result: Err(error))
    }
  }
  let closed = ops.close(current.store, handle)
  current = with_store(current, closed.store)
  match closed.result {
    Ok(_) => {}
    Err(error) => { return RecoverCall(state: current, result: Err(map_io("close journal", error))) }
  }
  if data.len() == 0 or (data.byte_at(0) ?? 0) == 0 {
    return RecoverCall(state: current, result: Ok(Cold))
  }
  if jf.decode_super_journal(data) != null {
    return RecoverCall(state: current, result: Err(failure.DbError.Unsupported(feature: "super-journal", message: "multi-database super-journal recovery is not supported")))
  }
  if current.level == transaction.Shared {
    let reserved = lock.check_reserved_lock(ops, current)
    current = reserved.state
    match reserved.result {
      Ok(held) => {
        if held {
          return RecoverCall(state: current, result: Ok(Cold))
        }
      }
      Err(error) => { return RecoverCall(state: current, result: Err(error)) }
    }
  }
  if current.level != transaction.Exclusive {
    let exclusive = lock.lock(ops, current, transaction.Exclusive)
    current = exclusive.state
    match exclusive.result {
      Ok(_) => {}
      Err(error) => { return RecoverCall(state: current, result: Err(error)) }
    }
  }
  let plan = jf.recovery(data, false)
  if plan.target_page_count != null or plan.pages.len() > 0 {
    let header_call = jf.decode_header(data)
    let journal_header = match header_call {
      Ok(decoded) => decoded
      Err(error) => { return RecoverCall(state: current, result: Err(error)) }
    }
    let page_size = journal_header.page_size
    let sized = file_size(ops, current, current.handle)
    current = sized.state
    let db_size = match sized.result {
      Ok(value) => value
      Err(error) => { return RecoverCall(state: current, result: Err(error)) }
    }
    if db_size >= 100 {
      let db_head = read_exact(ops, current, current.handle, 0, 100)
      current = db_head.state
      match db_head.result {
        Ok(head_data) => match header.decode(head_data) {
          Ok(decoded) => if decoded.page_size != page_size {
            return RecoverCall(state: current, result: Err(failure.DbError.Corrupt(page: 1, message: f"journal page size {page_size} does not match database page size {decoded.page_size}")))
          }
          Err(_) => {}
        }
        Err(error) => { return RecoverCall(state: current, result: Err(error)) }
      }
    }
    let applied = apply_plan(ops, current, plan, page_size)
    current = applied.state
    match applied.result {
      Ok(_) => {}
      Err(error) => { return RecoverCall(state: current, result: Err(error)) }
    }
  }
  let synced_db = ops.sync(current.store, current.handle)
  current = with_store(current, synced_db.store)
  match synced_db.result {
    Ok(_) => {}
    Err(error) => { return RecoverCall(state: current, result: Err(map_io("sync database", error))) }
  }
  let removed = unlink_journal(ops, current, journal_path)
  current = removed.state
  match removed.result {
    Ok(_) => {}
    Err(error) => { return RecoverCall(state: current, result: Err(error)) }
  }
  RecoverCall(state: current, result: Ok(Recovered))
}
