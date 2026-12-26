##! WAL write transactions, checkpoints, autocheckpoint and WAL journal-mode transitions over the fault-model operation interface.
##!
##! A Wal attaches to the -shm file through the shared mapping when the shm handle is a host open file, following SQLite's wal-index protocol: both 48-byte wal-index header copies are written in reverse order with a barrier between them, hash and page-number entries are updated in the mapped wal-index, and the -shm dead-man switch lock is held shared while a mapping is live so no process truncates the mapped file. On the fault-model simulator the same wal-index bytes are accessed through the simulated shm handle, so crash runs exercise the identical header, hash, read-mark and backfill code over model.Ops.
##!
##! commit validates snapshot format, page images and limits before taking the WAL write lock, recovers the wal-index from the WAL when it is dirty, compares the snapshot base generation with the live wal-index header while holding the write lock and fails with BusySnapshot when it differs, restarts the WAL only when every frame is backfilled and no reader holds a WAL read-slot lock, writes frames with the WAL salt and cumulative checksums, syncs the WAL per SQLite's WAL rules (header always unless SyncOff, frames only for SyncFull and SyncExtra), appends the wal-index entries, publishes the committed header, and runs a PASSIVE autocheckpoint when the configured frame threshold is reached.
##!
##! checkpoint implements PASSIVE, FULL, RESTART and TRUNCATE with SQLite's lock and read-mark rules: it takes the checkpoint lock, takes the write lock for modes above PASSIVE (downgrading to PASSIVE on timeout and reporting busy), lowers the safe backfill frame to any read mark whose exclusive lock is held by a reader whether that reader is SQLite or this engine, locks read slot 0 while copying pages, syncs the WAL before backfilling, truncates and syncs the database only on complete coverage, stores nBackfill after the copy, and only restarts or truncates the WAL after exclusive locks on read slots 1 through 4 show no WAL readers remain. enter_wal and leave_wal rewrite the database header version atomically with a rollback journal encoded through journal_format, because journal.xsh refuses snapshots whose page 1 carries WAL format versions; leave_wal checkpoints and removes the WAL only when every frame is backfilled and refuses with Busy rather than deleting a WAL a reader still needs.

use random
use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.lock
use src.io.model as model
use src.io.wal_format
use src.io.wal_read as wal_proto
use src.io.journal_format as jf
use src.storage.codec.header as dbheader
use src.storage.codec.page as pagecodec

const LOCK_WRITE = wal_proto.WAL_WRITE_LOCK_OFFSET
const LOCK_CKPT = wal_proto.WAL_CHECKPOINT_LOCK_OFFSET
const LOCK_RECYCLE = wal_proto.WAL_RECOVERY_LOCK_OFFSET
const LOCK_READ_BASE = wal_proto.WAL_READ_LOCK_OFFSET
const LOCK_DEADMAN = wal_proto.WAL_DEADMAN_OFFSET
const MAX_INDEX_PAGES = 1073741824
const U32_LIMIT = 4294967295
const JOURNAL_SECTOR = 512

## Checkpoint modes in SQLite's order of increasing completeness.
export enum CheckpointMode { Passive, Full, Restart, Truncate }

## An open WAL writer context: the database lock state and handle, the open WAL and shm handles, the live shared mapping when the shm handle is a host file, its mapped length, the dead-man switch hold and the last checkpoint sequence seen or assigned.
export type Wal = {
  state: lock.State,
  wal: model.Handle,
  shm: model.Handle,
  mapping: SharedMap?,
  mapping_length: Int,
  deadman: Bool,
  checkpoint_sequence: Int,
  wal_path: Path?,
}

## The context after opening a WAL writer and the call result.
export type OpenCall = {wal: Wal, result: Result[Unit, failure.DbError]}

## The context after closing a WAL writer and the call result.
export type CloseCall = {wal: Wal, result: Result[Unit, failure.DbError]}

## The result of one checkpoint: busy reports an incomplete requested mode, log is the wal-index frame count and checkpointed is nBackfill, both -1 when the header could not be read.
export type CheckpointOutcome = {busy: Bool, log: Int, checkpointed: Int}

## The context after one checkpoint and the call result.
export type CheckpointCall = {wal: Wal, result: Result[CheckpointOutcome, failure.DbError]}

## The result of one commit: the newly appended frame count, the published wal-index header and the autocheckpoint outcome when one ran.
export type CommitOutcome = {frames: Int, header: wal_format.WalIndexHeader, autocheckpoint: CheckpointOutcome?}

## The context after one commit and the call result.
export type CommitCall = {wal: Wal, result: Result[CommitOutcome, failure.DbError]}

## The database lock state after a journal-mode transition and the call result.
export type ModeCall = {state: lock.State, result: Result[Unit, failure.DbError]}

enum HeaderState { HeaderValid(wal_format.WalIndexHeader, Bytes), HeaderDirty }

type WalUnit = {wal: Wal, result: Result[Unit, failure.DbError]}
type WalBytes = {wal: Wal, result: Result[Bytes, failure.DbError]}
type WalInt = {wal: Wal, result: Result[Int, failure.DbError]}
type WalBool = {wal: Wal, result: Result[Bool, failure.DbError]}
type HeaderOutcome = {header: wal_format.WalIndexHeader, raw: Bytes}
type HeaderCall = {wal: Wal, result: Result[HeaderOutcome, failure.DbError]}
type HeaderProbe = {wal: Wal, result: Result[HeaderState, failure.DbError]}
type BackfillCall = {wal: Wal, result: Result[Int, failure.DbError]}
type MarkCall = {wal: Wal, mx_safe: Int, result: Result[Unit, failure.DbError]}
type HandleCall = {wal: Wal, handle: model.Handle, result: Result[Unit, failure.DbError]}
type StateUnit = {state: lock.State, result: Result[Unit, failure.DbError]}
type StateBytes = {state: lock.State, result: Result[Bytes, failure.DbError]}
type StateInt = {state: lock.State, result: Result[Int, failure.DbError]}
type StateHandle = {state: lock.State, handle: model.Handle, result: Result[Unit, failure.DbError]}
type Plan = {numbers: List[Int], pages: Map[Bytes], page_count: Int, page_size: Int, usable_size: Int}

pure zero_checksum() -> wal_format.Checksum {
  wal_format.Checksum(s1: 0, s2: 0)
}

pure map_io(operation: Str, error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked"),
    model.IoError.Full {message, ..} => failure.DbError.Full(message: message),
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message),
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message),
    model.IoError.NotFound {message, ..} => failure.DbError.CantOpen(message: message),
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: operation, message: message),
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "wal operations", message: message),
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message),
  }
}

proc map_host_error(operation: Str, error: Error) -> failure.DbError {
  if error is WouldBlock {
    return failure.DbError.Busy(message: f"{operation}: {error.message}")
  }
  failure.DbError.Io(operation: operation, message: error.message)
}

pure to_u(value: Int, what: Str) -> Result[UInt, failure.DbError] {
  match value.require(UInt) {
    Ok(converted) => Ok(converted)
    Err(error) => Err(failure.DbError.Range(message: f"{what} value {value} is invalid: {error.message}"))
  }
}

pure with_state(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

pure with_wal_state(wal: Wal, state: lock.State) -> Wal {
  var next = wal
  next.state = state
  next
}

pure with_wal_store(wal: Wal, store: model.Store) -> Wal {
  var next = wal
  next.state = with_state(wal.state, store)
  next
}

pure wal_page_size_valid(size: Int) -> Bool {
  size >= 512 and size <= 65536 and size.word_and(size - 1) == 0
}

pure format_valid(format: page.PageFormat) -> Bool {
  if !wal_page_size_valid(format.page_size) {
    return false
  }
  format.usable_size >= 480 and format.usable_size <= format.page_size and format.page_size - format.usable_size <= 255
}

pure base_valid(base: page.Generation) -> Bool {
  if base.change_counter < 0 or base.change_counter > U32_LIMIT or base.page_count < 0 or base.page_count > U32_LIMIT or base.wal_frame < 0 or base.wal_frame > U32_LIMIT {
    return false
  }
  if base.wal_salt != null {
    let salt = base.wal_salt
    if salt.len() != 8 {
      return false
    }
  }
  true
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

pure pack_le(value: Int, width: Int, what: Str) -> Result[Bytes, failure.DbError] {
  match bytes.pack_le(value, width) {
    Ok(data) => Ok(data)
    Err(error) => Err(failure.DbError.Range(message: f"{what} value {value} does not fit in {width} bytes: {error.message}"))
  }
}

pure unpack_le_at(data: Bytes, width: Int, offset: Int, what: Str) -> Result[Int, failure.DbError] {
  if offset < 0 or offset + width > data.len() {
    return Err(failure.DbError.Corrupt(page: 0, message: f"{what}: bytes at offset {offset} width {width} are outside {data.len()} bytes"))
  }
  let off = match offset.require(UInt) {
    Ok(value) => value
    Err(error) => { return Err(failure.DbError.Corrupt(page: 0, message: f"{what}: {error.message}")) }
  }
  match bytes.unpack_le(data, width, off) {
    Ok(value) => Ok(value)
    Err(error) => Err(failure.DbError.Corrupt(page: 0, message: f"{what}: {error.message}"))
  }
}

pure unpack_be_at(data: Bytes, width: Int, offset: Int, what: Str) -> Result[Int, failure.DbError] {
  if offset < 0 or offset + width > data.len() {
    return Err(failure.DbError.Corrupt(page: 0, message: f"{what}: bytes at offset {offset} width {width} are outside {data.len()} bytes"))
  }
  let off = match offset.require(UInt) {
    Ok(value) => value
    Err(error) => { return Err(failure.DbError.Corrupt(page: 0, message: f"{what}: {error.message}")) }
  }
  match bytes.unpack_be(data, width, off) {
    Ok(value) => Ok(value)
    Err(error) => Err(failure.DbError.Corrupt(page: 0, message: f"{what}: {error.message}"))
  }
}

pure zero_bytes(length: Int) -> Result[Bytes, failure.DbError] {
  match bytes.zero(length) {
    Ok(data) => Ok(data)
    Err(error) => Err(failure.DbError.Full(message: f"cannot allocate {length} bytes: {error.message}"))
  }
}

pure salt_all_zero(salt: Bytes) -> Bool {
  for i in range(salt.len()) {
    if (salt.byte_at(i) ?? 0) != 0 { return false }
  }
  true
}

proc elapsed_ms(started: Int) -> Result[Int, failure.DbError] {
  match time.monotonic() {
    Ok(now) => Ok((now - started) / 1000000)
    Err(error) => Err(failure.DbError.Io(operation: "wal write clock", message: error.message))
  }
}

proc sleep_ms(ms: Int) -> Result[Unit, failure.DbError] {
  if ms <= 0 { return Ok(()) }
  match time.sleep(time.millis(ms)) {
    Ok(_) => Ok(())
    Err(error) => Err(failure.DbError.Io(operation: "wal write sleep", message: error.message))
  }
}

pure retry_delay(attempt: Int) -> Int {
  if attempt < 5 { 1 } else if attempt < 10 { 2 } else if attempt < 15 { 5 } else if attempt < 20 { 10 } else { 25 }
}

proc resolve_salt(supplied: Bytes?, what: Str) -> Result[Bytes, failure.DbError] {
  if supplied != null {
    let salt = supplied
    if salt.len() != 8 {
      return Err(failure.DbError.Range(message: f"{what} salt has length {salt.len()}, expected 8"))
    }
    return Ok(salt)
  }
  match random.bytes(8) {
    Ok(salt) => Ok(salt)
    Err(error) => Err(failure.DbError.Io(operation: "generate WAL salt", message: error.message))
  }
}

proc wal_write_all(ops: model.Ops, wal_in: Wal, handle: model.Handle, offset: Int, data: Bytes, what: Str) -> WalUnit {
  var wal = wal_in
  var written = 0
  while written < data.len() {
    let chunk = data[written..]
    let call = ops.write(wal.state.store, handle, offset + written, chunk)
    wal = with_wal_store(wal, call.store)
    match call.result {
      Err(error) => { return WalUnit(wal: wal, result: Err(map_io(what, error))) }
      Ok(count) => {
        if count <= 0 {
          return WalUnit(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"write made no progress at offset {offset + written}")))
        }
        if count > chunk.len() {
          return WalUnit(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"write returned {count} bytes for a {chunk.len()}-byte request")))
        }
        written += count
      }
    }
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc wal_read_exact(ops: model.Ops, wal_in: Wal, handle: model.Handle, offset: Int, length: Int, what: Str) -> WalBytes {
  var wal = wal_in
  var collected = bytes.from_text("")
  var read = 0
  while read < length {
    let remaining = length - read
    let want = if remaining > 1048576 { 1048576 } else { remaining }
    let call = ops.read(wal.state.store, handle, offset + read, want)
    wal = with_wal_store(wal, call.store)
    match call.result {
      Err(error) => { return WalBytes(wal: wal, result: Err(map_io(what, error))) }
      Ok(data) => {
        if data.len() == 0 {
          return WalBytes(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"{what}: read of {length} bytes at offset {offset} ended after {read} bytes")))
        }
        if data.len() > want {
          return WalBytes(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"read returned {data.len()} bytes for a {want}-byte request")))
        }
        collected = bytes.concat([collected, data])
        read += data.len()
      }
    }
  }
  WalBytes(wal: wal, result: Ok(collected))
}

proc wal_handle_size(ops: model.Ops, wal_in: Wal, handle: model.Handle, what: Str) -> WalInt {
  let call = ops.size(wal_in.state.store, handle)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(size) => WalInt(wal: wal, result: Ok(size))
    Err(error) => WalInt(wal: wal, result: Err(map_io(what, error)))
  }
}

proc wal_handle_sync(ops: model.Ops, wal_in: Wal, handle: model.Handle, what: Str) -> WalUnit {
  let call = ops.sync(wal_in.state.store, handle)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(_) => WalUnit(wal: wal, result: Ok(()))
    Err(error) => WalUnit(wal: wal, result: Err(map_io(what, error)))
  }
}

proc wal_handle_truncate(ops: model.Ops, wal_in: Wal, handle: model.Handle, size: Int, what: Str) -> WalUnit {
  let call = ops.truncate(wal_in.state.store, handle, size)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(_) => WalUnit(wal: wal, result: Ok(()))
    Err(error) => WalUnit(wal: wal, result: Err(map_io(what, error)))
  }
}

proc wal_handle_open(ops: model.Ops, wal_in: Wal, path: Path, options: model.OpenOptions, what: Str) -> HandleCall {
  let call = ops.open(wal_in.state.store, path, options)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(handle) => HandleCall(wal: wal, handle: handle, result: Ok(()))
    Err(error) => HandleCall(wal: wal, handle: wal.wal, result: Err(map_io(what, error)))
  }
}

proc wal_handle_close(ops: model.Ops, wal_in: Wal, handle: model.Handle, what: Str) -> WalUnit {
  let call = ops.close(wal_in.state.store, handle)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(_) => WalUnit(wal: wal, result: Ok(()))
    Err(error) => WalUnit(wal: wal, result: Err(map_io(what, error)))
  }
}

proc shm_lock_once(ops: model.Ops, wal_in: Wal, offset: Int, length: Int, mode: model.RangeMode, what: Str) -> WalBool {
  let call = ops.lock(wal_in.state.store, wal_in.shm, offset, length, mode)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(_) => WalBool(wal: wal, result: Ok(true))
    Err(error) => match error {
      model.IoError.WouldBlock {..} => WalBool(wal: wal, result: Ok(false))
      else => WalBool(wal: wal, result: Err(map_io(what, error)))
    }
  }
}

proc shm_unlock(ops: model.Ops, wal_in: Wal, offset: Int, length: Int, what: Str) -> WalUnit {
  let call = ops.lock(wal_in.state.store, wal_in.shm, offset, length, model.RangeUnlocked)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(_) => WalUnit(wal: wal, result: Ok(()))
    Err(error) => WalUnit(wal: wal, result: Err(map_io(what, error)))
  }
}

proc shm_lock_range(ops: model.Ops, wal_in: Wal, offset: Int, length: Int, mode: model.RangeMode, timeout_ms: Int, what: Str) -> WalBool {
  var wal = wal_in
  let started = match time.monotonic() {
    Ok(value) => value
    Err(error) => { return WalBool(wal: wal, result: Err(failure.DbError.Io(operation: what, message: error.message))) }
  }
  var attempt = 0
  while true {
    let call = shm_lock_once(ops, wal, offset, length, mode, what)
    wal = call.wal
    match call.result {
      Err(error) => { return WalBool(wal: wal, result: Err(error)) }
      Ok(acquired) => {
        if acquired {
          return WalBool(wal: wal, result: Ok(true))
        }
        let elapsed = elapsed_ms(started)
        match elapsed {
          Err(error) => { return WalBool(wal: wal, result: Err(error)) }
          Ok(ms) => {
            if timeout_ms <= 0 or ms >= timeout_ms {
              return WalBool(wal: wal, result: Ok(false))
            }
            let remaining = timeout_ms - ms
            let delay = retry_delay(attempt)
            let slept = sleep_ms(if delay < remaining { delay } else { remaining })
            match slept {
              Ok(_) => attempt += 1
              Err(error) => { return WalBool(wal: wal, result: Err(error)) }
            }
          }
        }
      }
    }
  }
  WalBool(wal: wal, result: Ok(false))
}

proc shm_range_blocked(ops: model.Ops, wal_in: Wal, offset: Int, length: Int, mode: model.RangeMode, what: Str) -> WalBool {
  let call = ops.blocked(wal_in.state.store, wal_in.shm, offset, length, mode)
  let wal = with_wal_store(wal_in, call.store)
  match call.result {
    Ok(value) => WalBool(wal: wal, result: Ok(value))
    Err(error) => WalBool(wal: wal, result: Err(map_io(what, error)))
  }
}

proc index_read(ops: model.Ops, wal_in: Wal, offset: Int, length: Int, what: Str) -> WalBytes {
  var wal = wal_in
  if offset < 0 or length < 0 or offset > wal.mapping_length - length {
    return WalBytes(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: byte range {offset}..{offset + length} is outside the wal-index mapping of {wal.mapping_length} bytes")))
  }
  match wal.shm {
    model.HostHandle(_) => {
      if wal.mapping == null {
        return WalBytes(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index mapping is not open")))
      }
      let mapping = wal.mapping
      let off = match to_u(offset, what) {
        Ok(value) => value
        Err(error) => { return WalBytes(wal: wal, result: Err(error)) }
      }
      let len = match to_u(length, what) {
        Ok(value) => value
        Err(error) => { return WalBytes(wal: wal, result: Err(error)) }
      }
      match mapping.read_at(off, len) {
        Ok(data) => WalBytes(wal: wal, result: Ok(data)),
        Err(error) => WalBytes(wal: wal, result: Err(map_host_error(what, error))),
      }
    }
    model.SimulatedHandle(_) => {
      let call = ops.read(wal.state.store, wal.shm, offset, length)
      wal = with_wal_store(wal, call.store)
      match call.result {
        Err(error) => WalBytes(wal: wal, result: Err(map_io(what, error))),
        Ok(data) => if data.len() != length {
          WalBytes(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"{what}: simulated read returned {data.len()} bytes for a {length}-byte request")))
        } else {
          WalBytes(wal: wal, result: Ok(data))
        }
      }
    }
  }
}

proc index_write(ops: model.Ops, wal_in: Wal, offset: Int, data: Bytes, what: Str) -> WalUnit {
  var wal = wal_in
  if offset < 0 or offset > wal.mapping_length - data.len() {
    return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: byte range {offset}..{offset + data.len()} is outside the wal-index mapping of {wal.mapping_length} bytes")))
  }
  match wal.shm {
    model.HostHandle(_) => {
      if wal.mapping == null {
        return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index mapping is not open")))
      }
      let mapping = wal.mapping
      let off = match to_u(offset, what) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      match mapping.write_at(off, data) {
        Ok(_) => WalUnit(wal: wal, result: Ok(())),
        Err(error) => WalUnit(wal: wal, result: Err(map_host_error(what, error))),
      }
    }
    model.SimulatedHandle(_) => {
      var written = 0
      while written < data.len() {
        let chunk = data[written..]
        let call = ops.write(wal.state.store, wal.shm, offset + written, chunk)
        wal = with_wal_store(wal, call.store)
        match call.result {
          Err(error) => { return WalUnit(wal: wal, result: Err(map_io(what, error))) }
          Ok(count) => {
            if count <= 0 {
              return WalUnit(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"simulated wal-index write made no progress at offset {offset + written}")))
            }
            if count > chunk.len() {
              return WalUnit(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"simulated wal-index write returned {count} bytes for a {chunk.len()}-byte request")))
            }
            written += count
          }
        }
      }
      WalUnit(wal: wal, result: Ok(()))
    }
  }
}

proc index_load_u32(ops: model.Ops, wal_in: Wal, offset: Int, order: fs.MemoryOrder, what: Str) -> WalInt {
  var wal = wal_in
  if offset < 0 or offset % 4 != 0 or offset + 4 > wal.mapping_length {
    return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"{what}: aligned word at offset {offset} is outside the wal-index mapping")))
  }
  match wal.shm {
    model.HostHandle(_) => {
      if wal.mapping == null {
        return WalInt(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index mapping is not open")))
      }
      let mapping = wal.mapping
      let off = match to_u(offset, what) {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      match mapping.load_u32(off, order) {
        Ok(value) => WalInt(wal: wal, result: Ok(value)),
        Err(error) => WalInt(wal: wal, result: Err(map_host_error(what, error))),
      }
    }
    model.SimulatedHandle(_) => {
      let got = index_read(ops, wal, offset, 4, what)
      wal = got.wal
      match got.result {
        Err(error) => WalInt(wal: wal, result: Err(error)),
        Ok(data) => match unpack_le_at(data, 4, 0, what) {
          Ok(value) => WalInt(wal: wal, result: Ok(value)),
          Err(error) => WalInt(wal: wal, result: Err(error)),
        }
      }
    }
  }
}

proc index_store_u32(ops: model.Ops, wal_in: Wal, offset: Int, value: Int, order: fs.MemoryOrder, what: Str) -> WalUnit {
  var wal = wal_in
  if value < 0 or value > U32_LIMIT {
    return WalUnit(wal: wal, result: Err(failure.DbError.Range(message: f"{what}: value {value} is outside the unsigned 32-bit range")))
  }
  if offset < 0 or offset % 4 != 0 or offset + 4 > wal.mapping_length {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"{what}: aligned word at offset {offset} is outside the wal-index mapping")))
  }
  match wal.shm {
    model.HostHandle(_) => {
      if wal.mapping == null {
        return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index mapping is not open")))
      }
      let mapping = wal.mapping
      let off = match to_u(offset, what) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let stored = match to_u(value, what) {
        Ok(converted) => converted
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      match mapping.store_u32(off, stored, order) {
        Ok(_) => WalUnit(wal: wal, result: Ok(())),
        Err(error) => WalUnit(wal: wal, result: Err(map_host_error(what, error))),
      }
    }
    model.SimulatedHandle(_) => {
      let encoded = match pack_le(value, 4, what) {
        Ok(data) => data
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      index_write(ops, wal, offset, encoded, what)
    }
  }
}

proc index_fence(ops: model.Ops, wal_in: Wal, order: fs.MemoryOrder, what: Str) -> WalUnit {
  let wal = wal_in
  match wal.shm {
    model.HostHandle(_) => {
      if wal.mapping == null {
        return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index mapping is not open")))
      }
      let mapping = wal.mapping
      match mapping.fence(order) {
        Ok(_) => WalUnit(wal: wal, result: Ok(())),
        Err(error) => WalUnit(wal: wal, result: Err(map_host_error(what, error))),
      }
    }
    model.SimulatedHandle(_) => WalUnit(wal: wal, result: Ok(())),
  }
}

proc grow_shm(ops: model.Ops, wal_in: Wal, target_len: Int, what: Str) -> WalUnit {
  var wal = wal_in
  if target_len <= 0 or target_len % 4096 != 0 {
    return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: f"{what}: wal-index growth target {target_len} is not a positive multiple of 4096")))
  }
  let sized = wal_handle_size(ops, wal, wal.shm, what)
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if size >= target_len {
    return WalUnit(wal: wal, result: Ok(()))
  }
  let one = zero_bytes(1)
  let zero = match one {
    Ok(data) => data
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let pages = target_len / 4096
  var index = size / 4096
  while index < pages {
    let offset = index * 4096 + 4095
    let call = ops.write(wal.state.store, wal.shm, offset, zero)
    wal = with_wal_store(wal, call.store)
    match call.result {
      Err(error) => { return WalUnit(wal: wal, result: Err(map_io(what, error))) }
      Ok(count) => {
        if count != 1 {
          return WalUnit(wal: wal, result: Err(failure.DbError.Io(operation: what, message: f"extending wal-index wrote {count} bytes at offset {offset}")))
        }
      }
    }
    index += 1
  }
  WalUnit(wal: wal, result: Ok(()))
}

pure index_length_for_frame(max_frame: Int) -> Result[Int, failure.DbError] {
  if max_frame < 0 or max_frame > U32_LIMIT {
    return Err(failure.DbError.Range(message: f"wal-index max frame {max_frame} is outside the unsigned 32-bit range"))
  }
  let pages = if max_frame == 0 {
    1
  } else {
    match wal_format.wal_index_frame_page(max_frame) {
      Ok(index_page) => index_page + 1
      Err(error) => { return Err(error) }
    }
  }
  if pages > MAX_INDEX_PAGES {
    return Err(failure.DbError.ResourceLimit(limit: "wal-index pages", message: f"wal-index needs {pages} pages"))
  }
  Ok(pages * wal_format.WAL_INDEX_PAGE_SIZE)
}

proc ensure_mapping_length(ops: model.Ops, wal_in: Wal, needed_len: Int, what: Str) -> WalUnit {
  var wal = wal_in
  if needed_len <= wal.mapping_length {
    return WalUnit(wal: wal, result: Ok(()))
  }
  let grown = grow_shm(ops, wal, needed_len, what)
  wal = grown.wal
  match grown.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  match wal.shm {
    model.HostHandle(file) => {
      let len = match to_u(needed_len, what) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let mapped = match fs.map_shared(file, len) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(map_host_error(what, error))) }
      }
      if wal.mapping != null {
        let previous = wal.mapping
        match previous.close() {
          Ok(_) => {}
          Err(error) => {
            let _ = mapped.close()
            return WalUnit(wal: wal, result: Err(map_host_error(what, error)))
          }
        }
      }
      wal.mapping = mapped
      wal.mapping_length = needed_len
      WalUnit(wal: wal, result: Ok(()))
    }
    model.SimulatedHandle(_) => {
      wal.mapping_length = needed_len
      WalUnit(wal: wal, result: Ok(()))
    }
  }
}

proc ensure_frame_mapping(ops: model.Ops, wal_in: Wal, max_frame: Int, what: Str) -> WalUnit {
  let needed = match index_length_for_frame(max_frame) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal_in, result: Err(error)) }
  }
  ensure_mapping_length(ops, wal_in, needed, what)
}

proc probe_header(ops: model.Ops, wal_in: Wal) -> HeaderProbe {
  var wal = wal_in
  let first_call = index_read(ops, wal, 0, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy")
  wal = first_call.wal
  let first = match first_call.result {
    Ok(data) => data
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let fenced = index_fence(ops, wal, .SeqCst, "wal-index header barrier")
  wal = fenced.wal
  match fenced.result {
    Ok(_) => {}
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let second_call = index_read(ops, wal, wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy")
  wal = second_call.wal
  let second = match second_call.result {
    Ok(data) => data
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  if first.hex() != second.hex() {
    return HeaderProbe(wal: wal, result: Ok(HeaderDirty))
  }
  let is_init = first.byte_at(12) ?? 0
  if is_init == 0 {
    return HeaderProbe(wal: wal, result: Ok(HeaderDirty))
  }
  let computed = match wal_format.checksum(first[..40], false, zero_checksum()) {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let stored_s1 = match unpack_le_at(first, 4, 40, "wal-index header checksum") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let stored_s2 = match unpack_le_at(first, 4, 44, "wal-index header checksum") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  if computed.s1 != stored_s1 or computed.s2 != stored_s2 {
    return HeaderProbe(wal: wal, result: Ok(HeaderDirty))
  }
  if is_init != 1 {
    return HeaderProbe(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"invalid wal-index initialized flag {is_init}")))
  }
  let big_end = first.byte_at(13) ?? 0
  if big_end > 1 {
    return HeaderProbe(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"invalid wal-index checksum order flag {big_end}")))
  }
  let version = match unpack_le_at(first, 4, 0, "wal-index version") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  if version != wal_format.WAL_INDEX_VERSION {
    return HeaderProbe(wal: wal, result: Err(failure.DbError.CantOpen(message: f"unsupported wal-index version {version}")))
  }
  let unused = match unpack_le_at(first, 4, 4, "wal-index unused field") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let change_counter = match unpack_le_at(first, 4, 8, "wal-index change counter") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let encoded_size = match unpack_le_at(first, 2, 14, "wal-index page size") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let page_size = encoded_size.word_and(65024) + encoded_size.word_and(1) * 65536
  let max_frame = match unpack_le_at(first, 4, 16, "wal-index max frame") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let database_size = match unpack_le_at(first, 4, 20, "wal-index database size") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let frame_s1 = match unpack_le_at(first, 4, 24, "wal-index frame checksum") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  let frame_s2 = match unpack_le_at(first, 4, 28, "wal-index frame checksum") {
    Ok(value) => value
    Err(error) => { return HeaderProbe(wal: wal, result: Err(error)) }
  }
  if max_frame > 0 and !wal_page_size_valid(page_size) {
    return HeaderProbe(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index header page size {page_size} is invalid for {max_frame} frames")))
  }
  if page_size != 0 and !wal_page_size_valid(page_size) {
    return HeaderProbe(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: f"wal-index header page size {page_size} is invalid")))
  }
  let header = wal_format.WalIndexHeader(
    version: version,
    unused: unused,
    change_counter: change_counter,
    initialized: true,
    big_endian_checksums: big_end == 1,
    page_size: page_size,
    max_frame: max_frame,
    database_size: database_size,
    frame_checksum: wal_format.Checksum(s1: frame_s1, s2: frame_s2),
    salt: first.slice(32, 8),
    checksum: wal_format.Checksum(s1: stored_s1, s2: stored_s2),
  )
  HeaderProbe(wal: wal, result: Ok(HeaderValid(header, first)))
}

proc write_index_header(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader) -> WalUnit {
  var wal = wal_in
  let raw = match wal_format.encode_index_header(header) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let copy_one = index_write(ops, wal, wal_format.WAL_INDEX_HEADER_SIZE, raw, "write wal-index header copy")
  wal = copy_one.wal
  match copy_one.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let fenced = index_fence(ops, wal, .SeqCst, "wal-index header barrier")
  wal = fenced.wal
  match fenced.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  index_write(ops, wal, 0, raw, "write wal-index header copy")
}

proc slot_value(frame: Int) -> Result[Int, failure.DbError] {
  wal_format.wal_index_slot_value(frame)
}

proc clear_index_page(ops: model.Ops, wal_in: Wal, index_page: Int, what: Str) -> WalUnit {
  let start = if index_page == 0 { wal_format.WAL_INDEX_HEADER_AREA_SIZE } else { index_page * wal_format.WAL_INDEX_PAGE_SIZE }
  let end = (index_page + 1) * wal_format.WAL_INDEX_PAGE_SIZE
  let length = end - start
  let zeros = match zero_bytes(length) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal_in, result: Err(error)) }
  }
  index_write(ops, wal_in, start, zeros, what)
}

proc place_hash_slot(ops: model.Ops, wal_in: Wal, hash_page: Int, page_number: Int, slot_val: Int) -> WalUnit {
  var wal = wal_in
  let key_start = match wal_format.wal_index_hash(page_number) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  var key = key_start
  var placed = false
  var probes = 0
  while !placed and probes < wal_format.WAL_INDEX_HASH_SLOTS {
    let hash_offset = match wal_format.wal_index_hash_slot_offset(hash_page, key) {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    let raw_slot = index_read(ops, wal, hash_offset, 2, "read wal-index hash slot")
    wal = raw_slot.wal
    let slot_bytes = match raw_slot.result {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    let occupied = match unpack_le_at(slot_bytes, 2, 0, "wal-index hash slot") {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    if occupied == 0 {
      let encoded_slot = match pack_le(slot_val, 2, "wal-index slot") {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let fenced = index_fence(ops, wal, .Release, "wal-index hash barrier")
      wal = fenced.wal
      match fenced.result {
        Ok(_) => {}
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let wrote = index_write(ops, wal, hash_offset, encoded_slot, "write wal-index hash slot")
      wal = wrote.wal
      match wrote.result {
        Ok(_) => { placed = true }
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
    } else {
      key = match wal_format.wal_index_next_hash(key) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      probes += 1
    }
  }
  if !placed {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: "wal-index hash table is full")))
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc cleanup_hash_page(ops: model.Ops, wal_in: Wal, index_page: Int, max_frame: Int) -> WalUnit {
  var wal = wal_in
  let zero_frame = if index_page == 0 { 0 } else { wal_format.WAL_INDEX_FRAMES_FIRST_PAGE + (index_page - 1) * wal_format.WAL_INDEX_FRAMES_PER_PAGE }
  let capacity = if index_page == 0 { wal_format.WAL_INDEX_FRAMES_FIRST_PAGE } else { wal_format.WAL_INDEX_FRAMES_PER_PAGE }
  let allowed = if max_frame > zero_frame {
    let remaining = max_frame - zero_frame
    if remaining > capacity { capacity } else { remaining }
  } else { 0 }
  var page_numbers: List[Int] = []
  var relative = 1
  while relative <= allowed {
    let frame = zero_frame + relative
    let offset = match wal_format.wal_index_page_number_offset(frame) {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    let loaded = index_load_u32(ops, wal, offset, .Relaxed, "read wal-index page number")
    wal = loaded.wal
    let number = match loaded.result {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    page_numbers += [number]
    relative += 1
  }
  let cleared = clear_index_page(ops, wal, index_page, "clear wal-index hash page")
  wal = cleared.wal
  match cleared.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  var slot = 1
  while slot <= allowed {
    let frame = zero_frame + slot
    let page_number = page_numbers[slot - 1]
    if page_number != 0 {
      let offset = match wal_format.wal_index_page_number_offset(frame) {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let stored = index_store_u32(ops, wal, offset, page_number, .Relaxed, "store wal-index page number")
      wal = stored.wal
      match stored.result {
        Ok(_) => {}
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      let placed = place_hash_slot(ops, wal, index_page, page_number, slot)
      wal = placed.wal
      match placed.result {
        Ok(_) => {}
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
    }
    slot += 1
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc append_index_frame(ops: model.Ops, wal_in: Wal, frame: Int, page_number: Int, max_frame: Int) -> WalUnit {
  var wal = wal_in
  if page_number <= 0 or page_number > U32_LIMIT {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"WAL frame {frame} page number {page_number} is invalid")))
  }
  let mapped = ensure_frame_mapping(ops, wal, frame, "grow wal-index mapping")
  wal = mapped.wal
  match mapped.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let index_page = match wal_format.wal_index_frame_page(frame) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let idx = match slot_value(frame) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let page_number_offset = match wal_format.wal_index_page_number_offset(frame) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if idx == 1 {
    let cleared = clear_index_page(ops, wal, index_page, "clear wal-index hash page")
    wal = cleared.wal
    match cleared.result {
      Ok(_) => {}
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
  } else {
    let existing = index_load_u32(ops, wal, page_number_offset, .Relaxed, "read wal-index page number")
    wal = existing.wal
    let old = match existing.result {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    if old != 0 {
      let cleaned = cleanup_hash_page(ops, wal, index_page, max_frame)
      wal = cleaned.wal
      match cleaned.result {
        Ok(_) => {}
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
    }
  }
  let stored = index_store_u32(ops, wal, page_number_offset, page_number, .Relaxed, "store wal-index page number")
  wal = stored.wal
  match stored.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let placed = place_hash_slot(ops, wal, index_page, page_number, idx)
  wal = placed.wal
  match placed.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc reset_checkpoint_info(ops: model.Ops, wal_in: Wal, mx_frame: Int, reset_marks: Bool, slots_held: Bool) -> WalUnit {
  var wal = wal_in
  let backfill = index_store_u32(ops, wal, 96, 0, .Relaxed, "store wal-index nBackfill")
  wal = backfill.wal
  match backfill.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let attempted = index_store_u32(ops, wal, 128, if reset_marks { 0 } else { mx_frame }, .Relaxed, "store wal-index nBackfillAttempted")
  wal = attempted.wal
  match attempted.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let mark_zero = index_store_u32(ops, wal, 100, 0, .Relaxed, "store wal-index read mark 0")
  wal = mark_zero.wal
  match mark_zero.result {
    Ok(_) => {}
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  var slot = 1
  while slot < wal_format.WAL_READ_MARK_COUNT {
    let mark_value = if reset_marks {
      if slot == 1 { 0 } else { wal_format.READ_MARK_NOT_USED }
    } else if slot == 1 and mx_frame != 0 {
      mx_frame
    } else {
      wal_format.READ_MARK_NOT_USED
    }
    if slots_held {
      let stored = index_store_u32(ops, wal, 100 + slot * 4, mark_value, .Relaxed, "store wal-index read mark")
      wal = stored.wal
      match stored.result {
        Ok(_) => {}
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
    } else {
      let locked = shm_lock_once(ops, wal, LOCK_READ_BASE + slot, 1, .RangeExclusive, "lock wal-index read mark")
      wal = locked.wal
      let got = match locked.result {
        Ok(value) => value
        Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
      }
      if got {
        let stored = index_store_u32(ops, wal, 100 + slot * 4, mark_value, .Relaxed, "store wal-index read mark")
        wal = stored.wal
        match stored.result {
          Ok(_) => {}
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + slot, 1, "unlock wal-index read mark")
            let next = unlocked.wal
            let _ = unlocked.result
            return WalUnit(wal: next, result: Err(error))
          }
        }
        let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + slot, 1, "unlock wal-index read mark")
        wal = unlocked.wal
        match unlocked.result {
          Ok(_) => {}
          Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
        }
      }
    }
    slot += 1
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc db_page_size_hint(ops: model.Ops, wal_in: Wal) -> WalInt {
  var wal = wal_in
  let sized = wal_handle_size(ops, wal, wal.state.handle, "size database")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  if size < 100 {
    return WalInt(wal: wal, result: Ok(0))
  }
  let head = wal_read_exact(ops, wal, wal.state.handle, 0, 100, "read database header")
  wal = head.wal
  let data = match head.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  match dbheader.decode(data) {
    Ok(decoded) => WalInt(wal: wal, result: Ok(decoded.page_size)),
    Err(_) => WalInt(wal: wal, result: Ok(0)),
  }
}

proc recover_index(ops: model.Ops, wal_in: Wal, page_size_hint: Int, max_bytes: Int) -> HeaderCall {
  var wal = wal_in
  let fallback_size = if wal_page_size_valid(page_size_hint) { page_size_hint } else { 512 }
  let sized = wal_handle_size(ops, wal, wal.wal, "size WAL")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  if max_bytes > 0 and size > max_bytes {
    return HeaderCall(wal: wal, result: Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: f"WAL of {size} bytes exceeds the value_bytes limit of {max_bytes}")))
  }
  var wal_valid = false
  var big_endian = false
  var header_page_size = fallback_size
  var header_salt = match zero_bytes(8) {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  var header_checksum = zero_checksum()
  var checkpoint_sequence = 0
  if size > wal_format.WAL_HEADER_SIZE {
    let head_call = wal_read_exact(ops, wal, wal.wal, 0, wal_format.WAL_HEADER_SIZE, "read WAL header")
    wal = head_call.wal
    let head = match head_call.result {
      Ok(value) => value
      Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
    }
    let magic = match unpack_be_at(head, 4, 0, "WAL magic") {
      Ok(value) => value
      Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
    }
    let page_size = match unpack_be_at(head, 4, 8, "WAL page size") {
      Ok(value) => value
      Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
    }
    if magic.word_and(4294967294) == 931071618 and wal_page_size_valid(page_size) {
      big_endian = magic.word_and(1) == 1
      let sum = match wal_format.checksum(head[..24], big_endian, zero_checksum()) {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      let stored_s1 = match unpack_be_at(head, 4, 24, "WAL header checksum") {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      let stored_s2 = match unpack_be_at(head, 4, 28, "WAL header checksum") {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      if sum.s1 == stored_s1 and sum.s2 == stored_s2 {
        let version = match unpack_be_at(head, 4, 4, "WAL version") {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        if version != wal_format.WAL_VERSION {
          return HeaderCall(wal: wal, result: Err(failure.DbError.CantOpen(message: f"unsupported WAL format version {version}")))
        }
        wal_valid = true
        header_page_size = page_size
        header_salt = head.slice(16, 8)
        header_checksum = sum
        checkpoint_sequence = match unpack_be_at(head, 4, 12, "WAL checkpoint sequence") {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
      }
    }
  }
  var max_frame = 0
  var database_size = 0
  var frame_checksum = zero_checksum()
  if wal_valid {
    let stride = header_page_size + wal_format.WAL_FRAME_HEADER_SIZE
    let total_frames = (size - wal_format.WAL_HEADER_SIZE) / stride
    var previous = header_checksum
    var frame = 1
    var stopped = false
    while frame <= total_frames and !stopped {
      let offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * stride
      let frame_header_call = wal_read_exact(ops, wal, wal.wal, offset, wal_format.WAL_FRAME_HEADER_SIZE, "read WAL frame header")
      wal = frame_header_call.wal
      let frame_header = match frame_header_call.result {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      let page_number = match unpack_be_at(frame_header, 4, 0, "WAL frame page number") {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      let truncate_size = match unpack_be_at(frame_header, 4, 4, "WAL frame database size") {
        Ok(value) => value
        Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
      }
      let frame_salt = frame_header.slice(8, 8)
      if page_number == 0 or frame_salt.hex() != header_salt.hex() {
        stopped = true
      } else {
        let page_call = wal_read_exact(ops, wal, wal.wal, offset + wal_format.WAL_FRAME_HEADER_SIZE, header_page_size, "read WAL frame page")
        wal = page_call.wal
        let page_data = match page_call.result {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        let prefix = match wal_format.checksum(frame_header[..8], big_endian, previous) {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        let sum = match wal_format.checksum(page_data, big_endian, prefix) {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        let stored_s1 = match unpack_be_at(frame_header, 4, 16, "WAL frame checksum") {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        let stored_s2 = match unpack_be_at(frame_header, 4, 20, "WAL frame checksum") {
          Ok(value) => value
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
        }
        if sum.s1 != stored_s1 or sum.s2 != stored_s2 {
          stopped = true
        } else {
          let appended = append_index_frame(ops, wal, frame, page_number, 0)
          wal = appended.wal
          match appended.result {
            Ok(_) => {}
            Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
          }
          previous = sum
          if truncate_size != 0 {
            max_frame = frame
            database_size = truncate_size
            frame_checksum = sum
          }
          frame += 1
        }
      }
    }
  }
  let header = wal_format.WalIndexHeader(
    version: wal_format.WAL_INDEX_VERSION,
    unused: 0,
    change_counter: 0,
    initialized: true,
    big_endian_checksums: big_endian,
    page_size: if wal_valid { header_page_size } else { fallback_size },
    max_frame: max_frame,
    database_size: database_size,
    frame_checksum: frame_checksum,
    salt: header_salt,
    checksum: zero_checksum(),
  )
  let written = write_index_header(ops, wal, header)
  wal = written.wal
  match written.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  wal.checkpoint_sequence = checkpoint_sequence
  let info = reset_checkpoint_info(ops, wal, max_frame, false, false)
  wal = info.wal
  match info.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let raw = match wal_format.encode_index_header(wal_format.WalIndexHeader(
    version: header.version,
    unused: header.unused,
    change_counter: header.change_counter,
    initialized: header.initialized,
    big_endian_checksums: header.big_endian_checksums,
    page_size: header.page_size,
    max_frame: header.max_frame,
    database_size: header.database_size,
    frame_checksum: header.frame_checksum,
    salt: header.salt,
    checksum: zero_checksum(),
  )) {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let decoded = match wal_format.decode_index_header(raw) {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  HeaderCall(wal: wal, result: Ok(HeaderOutcome(header: decoded, raw: raw)))
}

proc recover_with_checkpoint_locks(ops: model.Ops, wal_in: Wal, page_size_hint: Int, max_bytes: Int) -> HeaderCall {
  var wal = wal_in
  let locked = shm_lock_once(ops, wal, LOCK_RECYCLE, 1, .RangeExclusive, "lock WAL recovery")
  wal = locked.wal
  let got = match locked.result {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  if !got {
    return HeaderCall(wal: wal, result: Err(failure.DbError.BusyRecovery(message: "wal-index recovery lock is held by another process")))
  }
  let recovered = recover_index(ops, wal, page_size_hint, max_bytes)
  wal = recovered.wal
  let unlocked = shm_unlock(ops, wal, LOCK_RECYCLE, 1, "unlock WAL recovery")
  wal = unlocked.wal
  match unlocked.result {
    Ok(_) => {}
    Err(error) => match recovered.result {
      Err(_) => { return HeaderCall(wal: wal, result: Err(error)) }
      Ok(_) => { return HeaderCall(wal: wal, result: Err(error)) }
    }
  }
  HeaderCall(wal: wal, result: recovered.result)
}

proc recover_with_write_locks(ops: model.Ops, wal_in: Wal, page_size_hint: Int, max_bytes: Int) -> HeaderCall {
  var wal = wal_in
  let locked = shm_lock_once(ops, wal, LOCK_CKPT, 2, .RangeExclusive, "lock WAL checkpoint and recovery")
  wal = locked.wal
  let got = match locked.result {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  if !got {
    return HeaderCall(wal: wal, result: Err(failure.DbError.BusyRecovery(message: "wal-index checkpoint or recovery lock is held by another process")))
  }
  let recovered = recover_index(ops, wal, page_size_hint, max_bytes)
  wal = recovered.wal
  let unlocked = shm_unlock(ops, wal, LOCK_CKPT, 2, "unlock WAL checkpoint and recovery")
  wal = unlocked.wal
  match unlocked.result {
    Ok(_) => {}
    Err(error) => {
      return HeaderCall(wal: wal, result: Err(error))
    }
  }
  HeaderCall(wal: wal, result: recovered.result)
}

proc ensure_header(ops: model.Ops, wal_in: Wal, write_held: Bool, ckpt_held: Bool, page_size_hint: Int, max_bytes: Int) -> HeaderCall {
  var wal = wal_in
  let mapped = ensure_mapping_length(ops, wal, wal_format.WAL_INDEX_PAGE_SIZE, "map wal-index")
  wal = mapped.wal
  match mapped.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let probe = probe_header(ops, wal)
  wal = probe.wal
  match probe.result {
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
    Ok(state) => match state {
      HeaderValid(header, raw) => HeaderCall(wal: wal, result: Ok(HeaderOutcome(header: header, raw: raw))),
      HeaderDirty => {
        var recovered: Result[HeaderOutcome, failure.DbError] = Ok(HeaderOutcome(header: wal_format.WalIndexHeader(version: 0, unused: 0, change_counter: 0, initialized: true, big_endian_checksums: false, page_size: 0, max_frame: 0, database_size: 0, frame_checksum: zero_checksum(), salt: bytes.from_text(""), checksum: zero_checksum()), raw: bytes.from_text("")))
        if write_held and ckpt_held {
          let rec = recover_with_checkpoint_locks(ops, wal, page_size_hint, max_bytes)
          wal = rec.wal
          recovered = rec.result
        } else if write_held {
          let rec = recover_with_write_locks(ops, wal, page_size_hint, max_bytes)
          wal = rec.wal
          recovered = rec.result
        } else {
          return HeaderCall(wal: wal, result: Err(failure.DbError.Misuse(message: "wal-index recovery requires the WAL write lock")))
        }
        match recovered {
          Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
          Ok(outcome) => { return HeaderCall(wal: wal, result: Ok(outcome)) }
        }
      }
    }
  }
}

proc read_db_page1_header(ops: model.Ops, wal_in: Wal) -> WalBytes {
  var wal = wal_in
  let sized = wal_handle_size(ops, wal, wal.state.handle, "size database")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalBytes(wal: wal, result: Err(error)) }
  }
  if size < 100 {
    return WalBytes(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: "database file is shorter than its header")))
  }
  wal_read_exact(ops, wal, wal.state.handle, 0, 100, "read database page 1 header")
}

proc lookup_latest_frame(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, page_number: Int, min_frame: Int) -> WalInt {
  var wal = wal_in
  if header.max_frame == 0 or min_frame > header.max_frame {
    return WalInt(wal: wal, result: Ok(0))
  }
  let last_page = match wal_format.wal_index_frame_page(header.max_frame) {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  let first_page = match wal_format.wal_index_frame_page(min_frame) {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  var hash_page = last_page
  var best = 0
  while hash_page >= first_page and best == 0 {
    let page_base = hash_page * wal_format.WAL_INDEX_PAGE_SIZE
    let hash_base = page_base + wal_format.WAL_INDEX_HASH_OFFSET
    var page_number_base = 0
    var zero_frame = 0
    if hash_page == 0 {
      page_number_base = wal_format.WAL_INDEX_HEADER_AREA_SIZE
      zero_frame = 0
    } else {
      page_number_base = page_base
      zero_frame = wal_format.WAL_INDEX_FRAMES_FIRST_PAGE + (hash_page - 1) * wal_format.WAL_INDEX_FRAMES_PER_PAGE
    }
    var key = match wal_format.wal_index_hash(page_number) {
      Ok(value) => value
      Err(error) => { return WalInt(wal: wal, result: Err(error)) }
    }
    var probes = 0
    var finished = false
    while !finished {
      let slot_offset = hash_base + key * 2
      let raw_call = index_read(ops, wal, slot_offset, 2, "read wal-index hash slot")
      wal = raw_call.wal
      let raw_slot = match raw_call.result {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      let slot_val = match unpack_le_at(raw_slot, 2, 0, "wal-index hash slot") {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      if slot_val == 0 {
        finished = true
      } else {
        if probes >= wal_format.WAL_INDEX_HASH_SLOTS {
          return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index hash probe for page {page_number} exceeded {wal_format.WAL_INDEX_HASH_SLOTS} slots")))
        }
        let frame_number = slot_val + zero_frame
        if frame_number <= header.max_frame and frame_number >= min_frame {
          let apgno_offset = page_number_base + (slot_val - 1).word_and(wal_format.WAL_INDEX_FRAMES_PER_PAGE - 1) * 4
          let loaded = index_load_u32(ops, wal, apgno_offset, .Acquire, "read wal-index page number")
          wal = loaded.wal
          let stored_page = match loaded.result {
            Ok(value) => value
            Err(error) => { return WalInt(wal: wal, result: Err(error)) }
          }
          if stored_page == page_number and frame_number > best {
            best = frame_number
          }
        }
        key = match wal_format.wal_index_next_hash(key) {
          Ok(value) => value
          Err(error) => { return WalInt(wal: wal, result: Err(error)) }
        }
        probes += 1
      }
    }
    if best == 0 {
      hash_page -= 1
    }
  }
  WalInt(wal: wal, result: Ok(best))
}

proc logical_page1_change_counter(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader) -> WalInt {
  var wal = wal_in
  if header.max_frame > 0 {
    let found = lookup_latest_frame(ops, wal, header, 1, 1)
    wal = found.wal
    let frame = match found.result {
      Ok(value) => value
      Err(error) => { return WalInt(wal: wal, result: Err(error)) }
    }
    if frame > 0 {
      let page_size = header.page_size
      if !wal_page_size_valid(page_size) {
        return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index header page size {page_size} is invalid")))
      }
      let offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * (page_size + wal_format.WAL_FRAME_HEADER_SIZE)
      let frame_head_call = wal_read_exact(ops, wal, wal.wal, offset, wal_format.WAL_FRAME_HEADER_SIZE, "read WAL page 1 frame header")
      wal = frame_head_call.wal
      let frame_head = match frame_head_call.result {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      let pgno = match unpack_be_at(frame_head, 4, 0, "WAL frame page number") {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      let salt = frame_head.slice(8, 8)
      if pgno != 1 or salt.hex() != header.salt.hex() {
        return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: f"WAL page 1 frame {frame} disagrees with the wal-index header")))
      }
      let page_head_call = wal_read_exact(ops, wal, wal.wal, offset + wal_format.WAL_FRAME_HEADER_SIZE, 100, "read WAL page 1 header")
      wal = page_head_call.wal
      let page_head = match page_head_call.result {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      let decoded = match dbheader.decode(page_head) {
        Ok(value) => value
        Err(error) => { return WalInt(wal: wal, result: Err(error)) }
      }
      return WalInt(wal: wal, result: Ok(decoded.change_counter))
    }
  }
  let sized = wal_handle_size(ops, wal, wal.state.handle, "size database")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  if size == 0 {
    return WalInt(wal: wal, result: Ok(1))
  }
  let head_call = read_db_page1_header(ops, wal)
  wal = head_call.wal
  let head = match head_call.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  let decoded = match dbheader.decode(head) {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  WalInt(wal: wal, result: Ok(decoded.change_counter))
}

proc current_logical_page_count(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader) -> WalInt {
  var wal = wal_in
  if header.database_size > 0 {
    return WalInt(wal: wal, result: Ok(header.database_size))
  }
  let sized = wal_handle_size(ops, wal, wal.state.handle, "size database")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  if size == 0 {
    return WalInt(wal: wal, result: Ok(1))
  }
  let hint = db_page_size_hint(ops, wal)
  wal = hint.wal
  let page_size = match hint.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  if !wal_page_size_valid(page_size) {
    return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: "database page size is invalid")))
  }
  if size % page_size != 0 {
    return WalInt(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is not a whole number of {page_size}-byte pages")))
  }
  WalInt(wal: wal, result: Ok(size / page_size))
}

proc check_base_generation(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, base: page.Generation) -> WalUnit {
  var wal = wal_in
  if !base_valid(base) {
    return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: "snapshot base generation is outside the unsigned 32-bit range or has a malformed WAL salt")))
  }
  let logical_count = current_logical_page_count(ops, wal, header)
  wal = logical_count.wal
  let page_count = match logical_count.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if base.wal_salt != null {
    let salt = base.wal_salt
    if header.max_frame == 0 or base.wal_frame != header.max_frame or salt.hex() != header.salt.hex() {
      return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base WAL frame {base.wal_frame} does not match live wal-index frame {header.max_frame} or its salt")))
    }
    if base.page_count != page_count {
      return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base page count {base.page_count} does not match live database page count {page_count}")))
    }
    let counter = logical_page1_change_counter(ops, wal, header)
    wal = counter.wal
    let actual = match counter.result {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    if base.change_counter != actual {
      return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base change counter {base.change_counter} does not match live change counter {actual}")))
    }
    return WalUnit(wal: wal, result: Ok(()))
  }
  if base.wal_frame != 0 {
    return WalUnit(wal: wal, result: Err(failure.DbError.Misuse(message: "snapshot base has a WAL frame without a WAL salt")))
  }
  if header.max_frame > 0 {
    let backfill = index_load_u32(ops, wal, 96, .Acquire, "read wal-index nBackfill")
    wal = backfill.wal
    let n_backfill = match backfill.result {
      Ok(value) => value
      Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
    }
    if n_backfill != header.max_frame {
      return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: "snapshot base has no visible WAL frame while WAL frames are not backfilled")))
    }
  }
  if base.page_count != page_count {
    return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base page count {base.page_count} does not match live database page count {page_count}")))
  }
  let counter = logical_page1_change_counter(ops, wal, header)
  wal = counter.wal
  let actual = match counter.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if base.change_counter != actual {
    return WalUnit(wal: wal, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base change counter {base.change_counter} does not match live change counter {actual}")))
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc validate_commit_snapshot(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[Plan, failure.DbError] {
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return Err(failure.DbError.Misuse(message: "transaction limits must not be negative"))
  }
  if snapshot.page_count < 1 or snapshot.page_count > U32_LIMIT {
    return Err(failure.DbError.Misuse(message: "snapshot has no valid page 1"))
  }
  if !format_valid(snapshot.format) {
    return Err(failure.DbError.Misuse(message: f"snapshot usable size {snapshot.format.usable_size} is invalid for page size {snapshot.format.page_size}"))
  }
  let _ = pagecodec.lock_byte_page(snapshot.format.page_size)?
  if snapshot.overlay.len() > limits.dirty_pages {
    return Err(failure.DbError.ResourceLimit(limit: "dirty_pages", message: f"snapshot overlay has {snapshot.overlay.len()} pages, above the limit of {limits.dirty_pages}"))
  }
  if snapshot.overlay.len() == 0 {
    if snapshot.page_count != snapshot.base.page_count {
      return Err(failure.DbError.Misuse(message: "a WAL commit with no page images cannot change the database page count"))
    }
    return Ok(Plan(numbers: [], pages: {}, page_count: snapshot.page_count, page_size: snapshot.format.page_size, usable_size: snapshot.format.usable_size))
  }
  let page_size = snapshot.format.page_size
  let lock_page = match pagecodec.lock_byte_page(page_size) {
    Ok(value) => value
    Err(error) => { return Err(error) }
  }
  var pages: Map[Bytes] = {}
  var numbers: List[Int] = []
  for {key: key, value: data} in snapshot.overlay {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => { return Err(failure.DbError.Misuse(message: f"overlay page key {key} is not a decimal page number")) }
    }
    if number < 1 or number > snapshot.page_count {
      return Err(failure.DbError.Misuse(message: f"page {number} is outside 1..{snapshot.page_count}"))
    }
    if number == lock_page {
      return Err(failure.DbError.Misuse(message: f"page {number} is the lock-byte page"))
    }
    if data.len() != page_size {
      return Err(failure.DbError.Misuse(message: f"page image has {data.len()} bytes, expected {page_size}"))
    }
    pages[f"{number}"] = data
    numbers += [number]
  }
  match pages.get("1") {
    Ok(page_one) => {
      let decoded = match dbheader.decode(page_one[..100]) {
        Ok(value) => value
        Err(error) => { return Err(error) }
      }
      if decoded.read_version != 2 or decoded.write_version != 2 {
        return Err(failure.DbError.Unsupported(feature: "non-WAL database", message: f"WAL commit page 1 has read version {decoded.read_version} and write version {decoded.write_version}, expected WAL version 2"))
      }
      if decoded.page_size != page_size {
        return Err(failure.DbError.Misuse(message: f"overlay page 1 header page size {decoded.page_size} does not match snapshot page size {page_size}"))
      }
      if decoded.usable_size != snapshot.format.usable_size {
        return Err(failure.DbError.Misuse(message: f"overlay page 1 header usable size {decoded.usable_size} does not match snapshot usable size {snapshot.format.usable_size}"))
      }
    }
    Err(_) => {}
  }
  Ok(Plan(numbers: sort_ints(numbers), pages: pages, page_count: snapshot.page_count, page_size: page_size, usable_size: snapshot.format.usable_size))
}

proc commit_locked(ops: model.Ops, wal_in: Wal, snapshot: page.Snapshot, plan: Plan, limits: transaction.Limits, sync: transaction.SyncLevel, salt_supplied: Bytes?) -> CommitCall {
  var wal = wal_in
  let page_size = plan.page_size
  let mapped = ensure_mapping_length(ops, wal, wal_format.WAL_INDEX_PAGE_SIZE, "map wal-index")
  wal = mapped.wal
  match mapped.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  let ensured = ensure_header(ops, wal, true, false, page_size, limits.value_bytes)
  wal = ensured.wal
  let acquired = match ensured.result {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  var header = acquired.header
  if header.page_size != 0 and header.page_size != page_size {
    return CommitCall(wal: wal, result: Err(failure.DbError.Corrupt(page: 1, message: f"WAL page size {header.page_size} does not match snapshot page size {page_size}")))
  }
  let checked = check_base_generation(ops, wal, header, snapshot.base)
  wal = checked.wal
  match checked.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  if plan.numbers.len() == 0 {
    return CommitCall(wal: wal, result: Ok(CommitOutcome(frames: 0, header: header, autocheckpoint: null)))
  }
  let backfill = index_load_u32(ops, wal, 96, .Acquire, "read wal-index nBackfill")
  wal = backfill.wal
  let n_backfill = match backfill.result {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  var start_frame = header.max_frame
  var previous = header.frame_checksum
  var need_wal_header = false
  var restarted = false
  if header.max_frame > 0 and n_backfill == header.max_frame {
    let locked = shm_lock_once(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, .RangeExclusive, "lock wal-index WAL readers")
    wal = locked.wal
    let got = match locked.result {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    if got {
      let new_salt = match resolve_salt(salt_supplied, "WAL restart") {
        Ok(value) => value
        Err(error) => {
          let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
          wal = unlocked.wal
          return CommitCall(wal: wal, result: Err(error))
        }
      }
      let reset_header = wal_format.WalIndexHeader(
        version: header.version,
        unused: header.unused,
        change_counter: header.change_counter,
        initialized: true,
        big_endian_checksums: false,
        page_size: page_size,
        max_frame: 0,
        database_size: header.database_size,
        frame_checksum: header.frame_checksum,
        salt: new_salt,
        checksum: zero_checksum(),
      )
      let wrote = write_index_header(ops, wal, reset_header)
      wal = wrote.wal
      match wrote.result {
        Ok(_) => {}
        Err(error) => {
          let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
          wal = unlocked.wal
          return CommitCall(wal: wal, result: Err(error))
        }
      }
      let info = reset_checkpoint_info(ops, wal, 0, true, true)
      wal = info.wal
      match info.result {
        Ok(_) => {}
        Err(error) => {
          let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
          wal = unlocked.wal
          return CommitCall(wal: wal, result: Err(error))
        }
      }
      let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
      wal = unlocked.wal
      match unlocked.result {
        Ok(_) => {}
        Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
      }
      header = reset_header
      start_frame = 0
      need_wal_header = true
      restarted = true
      let seq_call = wal_sequence_and_validate(ops, wal)
      wal = seq_call.wal
      let seq = match seq_call.result {
        Ok(value) => value
        Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
      }
      wal.checkpoint_sequence = seq + 1
    }
  }
  if header.max_frame == 0 {
    need_wal_header = true
  }
  if need_wal_header and start_frame == 0 {
    let wal_size_call = wal_handle_size(ops, wal, wal.wal, "size WAL")
    wal = wal_size_call.wal
    let wal_size = match wal_size_call.result {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    var chosen_salt = header.salt
    if header.max_frame == 0 and !restarted and (salt_all_zero(header.salt) or header.page_size != page_size or wal_size > wal_format.WAL_HEADER_SIZE) {
      chosen_salt = match resolve_salt(salt_supplied, "WAL header") {
        Ok(value) => value
        Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
      }
    }
    header = wal_format.WalIndexHeader(
      version: header.version,
      unused: header.unused,
      change_counter: header.change_counter,
      initialized: true,
      big_endian_checksums: false,
      page_size: page_size,
      max_frame: 0,
      database_size: header.database_size,
      frame_checksum: zero_checksum(),
      salt: chosen_salt,
      checksum: zero_checksum(),
    )
  } else if start_frame > 0 {
    let verified = verify_wal_append_point(ops, wal, header, page_size)
    wal = verified.wal
    match verified.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    previous = header.frame_checksum
  }
  let target_max = start_frame + plan.numbers.len()
  if target_max > U32_LIMIT {
    return CommitCall(wal: wal, result: Err(failure.DbError.Range(message: "WAL frame count exceeds the unsigned 32-bit range")))
  }
  let mapped_target = ensure_frame_mapping(ops, wal, target_max, "grow wal-index mapping")
  wal = mapped_target.wal
  match mapped_target.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  if start_frame == 0 {
    let encoded_header = match wal_format.encode_header(page_size, wal.checkpoint_sequence, header.salt, false) {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    let decoded_header = match wal_format.decode_header(encoded_header) {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    let wrote = wal_write_all(ops, wal, wal.wal, 0, encoded_header, "write WAL header")
    wal = wrote.wal
    match wrote.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    if sync != transaction.SyncOff {
      let synced = wal_handle_sync(ops, wal, wal.wal, "sync WAL header")
      wal = synced.wal
      match synced.result {
        Ok(_) => {}
        Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
      }
      if wal.wal_path != null {
        let wal_path_value = wal.wal_path
        let dir_path = wal_path_value.parent() ?? p"."
        let dir_call = ops.sync_dir(wal.state.store, dir_path)
        wal = with_wal_store(wal, dir_call.store)
        match dir_call.result {
          Ok(_) => {}
          Err(error) => { return CommitCall(wal: wal, result: Err(map_io("sync WAL directory", error))) }
        }
      }
    }
    previous = decoded_header.checksum
    header = wal_format.WalIndexHeader(
      version: header.version,
      unused: header.unused,
      change_counter: header.change_counter,
      initialized: true,
      big_endian_checksums: false,
      page_size: page_size,
      max_frame: 0,
      database_size: header.database_size,
      frame_checksum: previous,
      salt: header.salt,
      checksum: zero_checksum(),
    )
  }
  let frame_header = wal_format.WalHeader(
    magic: if header.big_endian_checksums { 931071619 } else { 931071618 },
    version: wal_format.WAL_VERSION,
    page_size: page_size,
    checkpoint_sequence: wal.checkpoint_sequence,
    salt: header.salt,
    checksum: previous,
    big_endian_checksums: header.big_endian_checksums,
  )
  var frame = start_frame + 1
  var remaining = plan.numbers.len()
  for number in plan.numbers {
    let image = match plan.pages.get(f"{number}") {
      Ok(value) => value
      Err(_) => { return CommitCall(wal: wal, result: Err(failure.DbError.Misuse(message: f"page {number} is missing from the overlay"))) }
    }
    let database_size = if remaining == 1 { plan.page_count } else { 0 }
    let encoded = match wal_format.encode_frame(frame_header, number, database_size, image, previous) {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    let offset = match wal_format.frame_offset(frame, page_size) {
      Ok(value) => value
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    let wrote = wal_write_all(ops, wal, wal.wal, offset, encoded.bytes, "write WAL frame")
    wal = wrote.wal
    match wrote.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    previous = encoded.checksum
    frame += 1
    remaining -= 1
  }
  if sync == transaction.SyncFull or sync == transaction.SyncExtra {
    let synced = wal_handle_sync(ops, wal, wal.wal, "sync WAL")
    wal = synced.wal
    match synced.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
  }
  var frame_number = start_frame + 1
  for number in plan.numbers {
    let appended = append_index_frame(ops, wal, frame_number, number, start_frame)
    wal = appended.wal
    match appended.result {
      Ok(_) => {}
      Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
    }
    frame_number += 1
  }
  let published = wal_format.WalIndexHeader(
    version: wal_format.WAL_INDEX_VERSION,
    unused: header.unused,
    change_counter: (header.change_counter + 1) % 4294967296,
    initialized: true,
    big_endian_checksums: header.big_endian_checksums,
    page_size: page_size,
    max_frame: target_max,
    database_size: plan.page_count,
    frame_checksum: previous,
    salt: header.salt,
    checksum: zero_checksum(),
  )
  let wrote_header = write_index_header(ops, wal, published)
  wal = wrote_header.wal
  match wrote_header.result {
    Ok(_) => {}
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  let raw = match wal_format.encode_index_header(published) {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  let decoded = match wal_format.decode_index_header(raw) {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  CommitCall(wal: wal, result: Ok(CommitOutcome(frames: plan.numbers.len(), header: decoded, autocheckpoint: null)))
}

proc wal_sequence_and_validate(ops: model.Ops, wal_in: Wal) -> WalInt {
  var wal = wal_in
  let sized = wal_handle_size(ops, wal, wal.wal, "size WAL")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  if size < wal_format.WAL_HEADER_SIZE {
    return WalInt(wal: wal, result: Ok(0))
  }
  let head_call = wal_read_exact(ops, wal, wal.wal, 0, wal_format.WAL_HEADER_SIZE, "read WAL header")
  wal = head_call.wal
  let head = match head_call.result {
    Ok(value) => value
    Err(error) => { return WalInt(wal: wal, result: Err(error)) }
  }
  match wal_format.decode_header(head) {
    Ok(decoded) => WalInt(wal: wal, result: Ok(decoded.checkpoint_sequence)),
    Err(_) => WalInt(wal: wal, result: Ok(0)),
  }
}

proc verify_wal_append_point(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, page_size: Int) -> WalUnit {
  var wal = wal_in
  let sized = wal_handle_size(ops, wal, wal.wal, "size WAL")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  let required = wal_format.WAL_HEADER_SIZE + header.max_frame * stride
  if size < required {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"WAL file of {size} bytes is shorter than {header.max_frame} frames of {stride} bytes")))
  }
  let head_call = wal_read_exact(ops, wal, wal.wal, 0, wal_format.WAL_HEADER_SIZE, "read WAL header")
  wal = head_call.wal
  let head = match head_call.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  let decoded = match wal_format.decode_header(head) {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if decoded.page_size != page_size {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"WAL header page size {decoded.page_size} does not match {page_size}")))
  }
  if decoded.salt.hex() != header.salt.hex() {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: "WAL header salt does not match the wal-index header")))
  }
  if decoded.big_endian_checksums != header.big_endian_checksums {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: "WAL header checksum byte order does not match the wal-index header")))
  }
  WalUnit(wal: wal, result: Ok(()))
}

## Opens a WAL writer context over the database handle in state and the open WAL and shm handles. Takes a SHARED lock on the database handle when it is unlocked, attaches to the shm dead-man switch (first attach truncates the shm to 3 bytes under the exclusive switch), grows the shm to one wal-index page and maps it when the handle is a host file. Negative limits or timeout return Misuse before any lock or mapping.
export proc open_wal(ops: model.Ops, state: lock.State, wal_handle: model.Handle, shm_handle: model.Handle, wal_path: Path?, limits: transaction.Limits, timeout_ms: Int) -> OpenCall {
  var wal = Wal(state: state, wal: wal_handle, shm: shm_handle, mapping: null, mapping_length: 0, deadman: false, checkpoint_sequence: 0, wal_path: wal_path)
  if limits.value_bytes < 0 or limits.dirty_pages < 0 or timeout_ms < 0 {
    return OpenCall(wal: wal, result: Err(failure.DbError.Misuse(message: "transaction limits and timeout must not be negative")))
  }
  let shared = lock.lock(ops, state, transaction.Shared)
  var current = shared.state
  wal.state = current
  match shared.result {
    Ok(_) => {}
    Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
  }
  let started = match time.monotonic() {
    Ok(value) => value
    Err(error) => { return OpenCall(wal: wal, result: Err(failure.DbError.Io(operation: "wal attach clock", message: error.message))) }
  }
  var attempt = 0
  var attached = false
  while !attached {
    let exclusive_blocked_call = shm_range_blocked(ops, wal, LOCK_DEADMAN, 1, .RangeShared, "probe wal-index dead-man switch")
    wal = exclusive_blocked_call.wal
    let exclusive_blocked = match exclusive_blocked_call.result {
      Ok(value) => value
      Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
    }
    if exclusive_blocked {
      let elapsed = elapsed_ms(started)
      match elapsed {
        Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
        Ok(ms) => {
          if timeout_ms <= 0 or ms >= timeout_ms {
            return OpenCall(wal: wal, result: Err(failure.DbError.Busy(message: "wal-index dead-man switch is locked exclusively")))
          }
          let remaining = timeout_ms - ms
          let delay = retry_delay(attempt)
          let slept = sleep_ms(if delay < remaining { delay } else { remaining })
          match slept {
            Ok(_) => attempt += 1
            Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
          }
        }
      }
    } else {
      let shared_blocked_call = shm_range_blocked(ops, wal, LOCK_DEADMAN, 1, .RangeExclusive, "probe wal-index dead-man switch")
      wal = shared_blocked_call.wal
      let shared_blocked = match shared_blocked_call.result {
        Ok(value) => value
        Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
      }
      if shared_blocked {
        let got = shm_lock_once(ops, wal, LOCK_DEADMAN, 1, .RangeShared, "lock wal-index dead-man switch")
        wal = got.wal
        let locked = match got.result {
          Ok(value) => value
          Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
        }
        if locked {
          wal.deadman = true
          attached = true
        } else {
          let elapsed = elapsed_ms(started)
          match elapsed {
            Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
            Ok(ms) => {
              if timeout_ms <= 0 or ms >= timeout_ms {
                return OpenCall(wal: wal, result: Err(failure.DbError.Busy(message: "wal-index dead-man switch is busy")))
              }
              let remaining = timeout_ms - ms
              let delay = retry_delay(attempt)
              let slept = sleep_ms(if delay < remaining { delay } else { remaining })
              match slept {
                Ok(_) => attempt += 1
                Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
              }
            }
          }
        }
      } else {
        let got = shm_lock_once(ops, wal, LOCK_DEADMAN, 1, .RangeExclusive, "lock wal-index dead-man switch")
        wal = got.wal
        let locked = match got.result {
          Ok(value) => value
          Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
        }
        if !locked {
          let elapsed = elapsed_ms(started)
          match elapsed {
            Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
            Ok(ms) => {
              if timeout_ms <= 0 or ms >= timeout_ms {
                return OpenCall(wal: wal, result: Err(failure.DbError.Busy(message: "wal-index dead-man switch is busy")))
              }
              let remaining = timeout_ms - ms
              let delay = retry_delay(attempt)
              let slept = sleep_ms(if delay < remaining { delay } else { remaining })
              match slept {
                Ok(_) => attempt += 1
                Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
              }
            }
          }
        } else {
          let truncated = wal_handle_truncate(ops, wal, wal.shm, 3, "truncate wal-index for first attach")
          wal = truncated.wal
          match truncated.result {
            Ok(_) => {}
            Err(error) => {
              let unlocked = shm_unlock(ops, wal, LOCK_DEADMAN, 1, "unlock wal-index dead-man switch")
              wal = unlocked.wal
              return OpenCall(wal: wal, result: Err(error))
            }
          }
          let downgraded = shm_lock_once(ops, wal, LOCK_DEADMAN, 1, .RangeShared, "downgrade wal-index dead-man switch")
          wal = downgraded.wal
          let down_ok = match downgraded.result {
            Ok(value) => value
            Err(error) => { return OpenCall(wal: wal, result: Err(error)) }
          }
          if !down_ok {
            let unlocked = shm_unlock(ops, wal, LOCK_DEADMAN, 1, "unlock wal-index dead-man switch")
            wal = unlocked.wal
            return OpenCall(wal: wal, result: Err(failure.DbError.Busy(message: "wal-index dead-man switch is busy")))
          }
          wal.deadman = true
          attached = true
        }
      }
    }
  }
  let grown = ensure_mapping_length(ops, wal, wal_format.WAL_INDEX_PAGE_SIZE, "map wal-index")
  wal = grown.wal
  match grown.result {
    Ok(_) => {}
    Err(error) => {
      let unlocked = shm_unlock(ops, wal, LOCK_DEADMAN, 1, "unlock wal-index dead-man switch")
      wal = unlocked.wal
      return OpenCall(wal: wal, result: Err(error))
    }
  }
  OpenCall(wal: wal, result: Ok(()))
}

## Releases the shared mapping and the dead-man switch lock of a WAL writer context. The caller keeps ownership of the database, WAL and shm handles.
export proc close_wal(ops: model.Ops, wal_in: Wal) -> CloseCall {
  var wal = wal_in
  var first: failure.DbError? = null
  if wal.mapping != null {
    let mapping = wal.mapping
    match mapping.close() {
      Ok(_) => { wal.mapping = null }
      Err(error) => {
        wal.mapping = null
        if first == null { first = map_host_error("close wal-index mapping", error) }
      }
    }
  }
  if wal.deadman {
    let unlocked = shm_unlock(ops, wal, LOCK_DEADMAN, 1, "unlock wal-index dead-man switch")
    wal = unlocked.wal
    match unlocked.result {
      Ok(_) => { wal.deadman = false }
      Err(error) => {
        wal.deadman = false
        if first == null { first = error }
      }
    }
  }
  if first != null {
    let reported = first ?? failure.DbError.Io(operation: "close wal writer", message: "unknown cleanup failure")
    return CloseCall(wal: wal, result: Err(reported))
  }
  CloseCall(wal: wal, result: Ok(()))
}

proc update_read_marks(ops: model.Ops, wal_in: Wal, mx_frame: Int, mx_safe_in: Int, effective: CheckpointMode, timeout_ms: Int) -> MarkCall {
  var wal = wal_in
  var mx_safe = mx_safe_in
  var wait_enabled = effective != Passive
  var slot = 1
  while slot < wal_format.WAL_READ_MARK_COUNT {
    let loaded = index_load_u32(ops, wal, 100 + slot * 4, .Acquire, "read wal-index read mark")
    wal = loaded.wal
    let mark = match loaded.result {
      Ok(value) => value
      Err(error) => { return MarkCall(wal: wal, mx_safe: mx_safe, result: Err(error)) }
    }
    if mx_safe > mark {
      let locked = if wait_enabled {
        shm_lock_range(ops, wal, LOCK_READ_BASE + slot, 1, .RangeExclusive, timeout_ms, "lock wal-index read mark")
      } else {
        shm_lock_once(ops, wal, LOCK_READ_BASE + slot, 1, .RangeExclusive, "lock wal-index read mark")
      }
      wal = locked.wal
      let got = match locked.result {
        Ok(value) => value
        Err(error) => { return MarkCall(wal: wal, mx_safe: mx_safe, result: Err(error)) }
      }
      if got {
        let new_mark = if slot == 1 { mx_safe } else { wal_format.READ_MARK_NOT_USED }
        let stored = index_store_u32(ops, wal, 100 + slot * 4, new_mark, .Relaxed, "store wal-index read mark")
        wal = stored.wal
        match stored.result {
          Ok(_) => {}
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + slot, 1, "unlock wal-index read mark")
            wal = unlocked.wal
            return MarkCall(wal: wal, mx_safe: mx_safe, result: Err(error))
          }
        }
        let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + slot, 1, "unlock wal-index read mark")
        wal = unlocked.wal
        match unlocked.result {
          Ok(_) => {}
          Err(error) => { return MarkCall(wal: wal, mx_safe: mx_safe, result: Err(error)) }
        }
      } else {
        mx_safe = mark
        wait_enabled = false
      }
    }
    slot += 1
  }
  MarkCall(wal: wal, mx_safe: mx_safe, result: Ok(()))
}

proc backfill_frames(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, n_backfill: Int, mx_safe: Int, sync: transaction.SyncLevel) -> BackfillCall {
  var wal = wal_in
  let page_size = header.page_size
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  let live_salt = index_read(ops, wal, 32, 8, "read live wal-index salt")
  wal = live_salt.wal
  let salt = match live_salt.result {
    Ok(value) => value
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  if salt.hex() != header.salt.hex() {
    return BackfillCall(wal: wal, result: Ok(n_backfill))
  }
  let attempted = index_store_u32(ops, wal, 128, mx_safe, .Relaxed, "store wal-index nBackfillAttempted")
  wal = attempted.wal
  match attempted.result {
    Ok(_) => {}
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  if sync != transaction.SyncOff {
    let synced = wal_handle_sync(ops, wal, wal.wal, "sync WAL for checkpoint")
    wal = synced.wal
    match synced.result {
      Ok(_) => {}
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
  }
  var frames_by_page: Map[Int] = {}
  var frame = n_backfill + 1
  while frame <= header.max_frame {
    let offset = match wal_format.wal_index_page_number_offset(frame) {
      Ok(value) => value
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    let loaded = index_load_u32(ops, wal, offset, .Acquire, "read wal-index page number")
    wal = loaded.wal
    let page_number = match loaded.result {
      Ok(value) => value
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    if page_number == 0 {
      return BackfillCall(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index has no page number for frame {frame}")))
    }
    frames_by_page[f"{page_number}"] = frame
    frame += 1
  }
  var pages: List[Int] = []
  for {key: key, value: _} in frames_by_page {
    let number = match key.parse_int_decimal() {
      Ok(value) => value
      Err(_) => { return BackfillCall(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index page number {key} is not decimal"))) }
    }
    pages += [number]
  }
  let sized = wal_handle_size(ops, wal, wal.state.handle, "size database")
  wal = sized.wal
  let db_size = match sized.result {
    Ok(value) => value
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  let target_bytes = header.database_size * page_size
  if header.database_size > 0 and db_size < target_bytes {
    let wal_bytes = header.max_frame * page_size
    if target_bytes > db_size + 65536 + wal_bytes {
      return BackfillCall(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: "WAL header database size is larger than the database plus the WAL contents")))
    }
  }
  for number in sort_ints(pages) {
    let frame_number = frames_by_page[f"{number}"]
    if frame_number <= n_backfill or frame_number > mx_safe or number > header.database_size {
      continue
    }
    if pagecodec.is_lock_byte_page(number, page_size) {
      return BackfillCall(wal: wal, result: Err(failure.DbError.Corrupt(page: number, message: f"WAL frame {frame_number} targets the lock-byte page")))
    }
    let offset = wal_format.WAL_HEADER_SIZE + (frame_number - 1) * stride
    let frame_head_call = wal_read_exact(ops, wal, wal.wal, offset, wal_format.WAL_FRAME_HEADER_SIZE, "read WAL frame header")
    wal = frame_head_call.wal
    let frame_head = match frame_head_call.result {
      Ok(value) => value
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    let stored_pgno = match unpack_be_at(frame_head, 4, 0, "WAL frame page number") {
      Ok(value) => value
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    let frame_salt = frame_head.slice(8, 8)
    if stored_pgno != number or frame_salt.hex() != header.salt.hex() {
      return BackfillCall(wal: wal, result: Err(failure.DbError.Corrupt(page: number, message: f"WAL frame {frame_number} disagrees with the wal-index")))
    }
    let page_call = wal_read_exact(ops, wal, wal.wal, offset + wal_format.WAL_FRAME_HEADER_SIZE, page_size, "read WAL frame page")
    wal = page_call.wal
    let image = match page_call.result {
      Ok(value) => value
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    let db_offset = (number - 1) * page_size
    let wrote = wal_write_all(ops, wal, wal.state.handle, db_offset, image, "write database page")
    wal = wrote.wal
    match wrote.result {
      Ok(_) => {}
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
  }
  let live_mx = index_load_u32(ops, wal, 16, .Acquire, "read live wal-index max frame")
  wal = live_mx.wal
  let live_max = match live_mx.result {
    Ok(value) => value
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  if mx_safe == live_max {
    let truncated = wal_handle_truncate(ops, wal, wal.state.handle, target_bytes, "truncate database after checkpoint")
    wal = truncated.wal
    match truncated.result {
      Ok(_) => {}
      Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
    }
    if sync != transaction.SyncOff {
      let synced = wal_handle_sync(ops, wal, wal.state.handle, "sync database after checkpoint")
      wal = synced.wal
      match synced.result {
        Ok(_) => {}
        Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
      }
    }
  }
  let stored = index_store_u32(ops, wal, 96, mx_safe, .Release, "store wal-index nBackfill")
  wal = stored.wal
  match stored.result {
    Ok(_) => {}
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  BackfillCall(wal: wal, result: Ok(mx_safe))
}

proc backfill_with_slot_zero(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, n_backfill: Int, mx_safe: Int, effective: CheckpointMode, sync: transaction.SyncLevel, timeout_ms: Int) -> BackfillCall {
  var wal = wal_in
  let locked = if effective != Passive {
    shm_lock_range(ops, wal, LOCK_READ_BASE, 1, .RangeExclusive, timeout_ms, "lock wal-index read slot 0")
  } else {
    shm_lock_once(ops, wal, LOCK_READ_BASE, 1, .RangeExclusive, "lock wal-index read slot 0")
  }
  wal = locked.wal
  let got = match locked.result {
    Ok(value) => value
    Err(error) => { return BackfillCall(wal: wal, result: Err(error)) }
  }
  if !got {
    return BackfillCall(wal: wal, result: Ok(n_backfill))
  }
  let copied = backfill_frames(ops, wal, header, n_backfill, mx_safe, sync)
  wal = copied.wal
  let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE, 1, "unlock wal-index read slot 0")
  wal = unlocked.wal
  match unlocked.result {
    Ok(_) => {}
    Err(error) => match copied.result {
      Ok(_) => { return BackfillCall(wal: wal, result: Err(error)) }
      Err(_) => { return BackfillCall(wal: wal, result: copied.result) }
    }
  }
  BackfillCall(wal: wal, result: copied.result)
}

proc restart_header(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, page_size_fallback: Int, salt: Bytes) -> HeaderCall {
  var wal = wal_in
  let page_size = if wal_page_size_valid(header.page_size) { header.page_size } else if wal_page_size_valid(page_size_fallback) { page_size_fallback } else { 512 }
  let reset_header = wal_format.WalIndexHeader(
    version: header.version,
    unused: header.unused,
    change_counter: header.change_counter,
    initialized: true,
    big_endian_checksums: header.big_endian_checksums,
    page_size: page_size,
    max_frame: 0,
    database_size: header.database_size,
    frame_checksum: header.frame_checksum,
    salt: salt,
    checksum: zero_checksum(),
  )
  let wrote = write_index_header(ops, wal, reset_header)
  wal = wrote.wal
  match wrote.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let backfill = index_store_u32(ops, wal, 96, 0, .Relaxed, "store wal-index nBackfill")
  wal = backfill.wal
  match backfill.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let attempted = index_store_u32(ops, wal, 128, 0, .Relaxed, "store wal-index nBackfillAttempted")
  wal = attempted.wal
  match attempted.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let mark_one = index_store_u32(ops, wal, 104, 0, .Relaxed, "store wal-index read mark 1")
  wal = mark_one.wal
  match mark_one.result {
    Ok(_) => {}
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  var slot = 2
  while slot < wal_format.WAL_READ_MARK_COUNT {
    let stored = index_store_u32(ops, wal, 100 + slot * 4, wal_format.READ_MARK_NOT_USED, .Relaxed, "store wal-index read mark")
    wal = stored.wal
    match stored.result {
      Ok(_) => {}
      Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
    }
    slot += 1
  }
  let raw = match wal_format.encode_index_header(reset_header) {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  let decoded = match wal_format.decode_index_header(raw) {
    Ok(value) => value
    Err(error) => { return HeaderCall(wal: wal, result: Err(error)) }
  }
  HeaderCall(wal: wal, result: Ok(HeaderOutcome(header: decoded, raw: raw)))
}

proc validate_checkpoint_header(ops: model.Ops, wal_in: Wal, header: wal_format.WalIndexHeader, max_bytes: Int) -> WalUnit {
  var wal = wal_in
  if header.max_frame == 0 {
    return WalUnit(wal: wal, result: Ok(()))
  }
  if !wal_page_size_valid(header.page_size) {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index page size {header.page_size} is invalid")))
  }
  if header.database_size == 0 or header.database_size > U32_LIMIT {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"wal-index database size {header.database_size} is invalid for {header.max_frame} frames")))
  }
  let sized = wal_handle_size(ops, wal, wal.wal, "size WAL")
  wal = sized.wal
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return WalUnit(wal: wal, result: Err(error)) }
  }
  if max_bytes > 0 and size > max_bytes {
    return WalUnit(wal: wal, result: Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: f"WAL of {size} bytes exceeds the value_bytes limit of {max_bytes}")))
  }
  let stride = header.page_size + wal_format.WAL_FRAME_HEADER_SIZE
  let required = wal_format.WAL_HEADER_SIZE + header.max_frame * stride
  if size < required {
    return WalUnit(wal: wal, result: Err(failure.DbError.Corrupt(page: 0, message: f"WAL file of {size} bytes is shorter than {header.max_frame} frames of {stride} bytes")))
  }
  WalUnit(wal: wal, result: Ok(()))
}

proc run_checkpoint(ops: model.Ops, wal_in: Wal, effective: CheckpointMode, write_held: Bool, limits: transaction.Limits, sync: transaction.SyncLevel, salt_supplied: Bytes?, timeout_ms: Int) -> CheckpointCall {
  var wal = wal_in
  let mapped = ensure_mapping_length(ops, wal, wal_format.WAL_INDEX_PAGE_SIZE, "map wal-index")
  wal = mapped.wal
  match mapped.result {
    Ok(_) => {}
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  let size_hint = db_page_size_hint(ops, wal)
  wal = size_hint.wal
  let hint_value = match size_hint.result {
    Ok(value) => value
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  var probe = probe_header(ops, wal)
  wal = probe.wal
  var header_outcome: HeaderOutcome? = null
  let first_state = match probe.result {
    Ok(state) => state
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  match first_state {
    HeaderValid(header, raw) => { header_outcome = HeaderOutcome(header: header, raw: raw) }
    HeaderDirty => {
      var temp_write = false
      if !write_held {
        let got = shm_lock_once(ops, wal, LOCK_WRITE, 1, .RangeExclusive, "lock WAL write for recovery")
        wal = got.wal
        let locked = match got.result {
          Ok(value) => value
          Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
        }
        if !locked {
          return CheckpointCall(wal: wal, result: Ok(CheckpointOutcome(busy: true, log: -1, checkpointed: -1)))
        }
        temp_write = true
      }
      let recovered = if write_held or temp_write {
        recover_with_checkpoint_locks(ops, wal, hint_value, limits.value_bytes)
      } else {
        HeaderCall(wal: wal, result: Err(failure.DbError.Misuse(message: "wal-index recovery requires the WAL write lock")))
      }
      wal = recovered.wal
      if temp_write {
        let unlocked = shm_unlock(ops, wal, LOCK_WRITE, 1, "unlock WAL write after recovery")
        wal = unlocked.wal
        match unlocked.result {
          Ok(_) => {}
          Err(error) => match recovered.result {
            Ok(_) => { return CheckpointCall(wal: wal, result: Err(error)) }
            Err(_) => { return CheckpointCall(wal: wal, result: Err(error)) }
          }
        }
      }
      match recovered.result {
        Err(error) => {
          return CheckpointCall(wal: wal, result: Err(error))
        }
        Ok(outcome) => { header_outcome = outcome }
      }
    }
  }
  if header_outcome == null {
    return CheckpointCall(wal: wal, result: Err(failure.DbError.Misuse(message: "checkpoint header is unavailable")))
  }
  let header = header_outcome.header
  let validated = validate_checkpoint_header(ops, wal, header, limits.value_bytes)
  wal = validated.wal
  match validated.result {
    Ok(_) => {}
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  var busy = effective != Passive and !write_held
  if !write_held and effective != Passive {
    busy = true
  }
  let backfill_load = index_load_u32(ops, wal, 96, .Acquire, "read wal-index nBackfill")
  wal = backfill_load.wal
  var n_backfill = match backfill_load.result {
    Ok(value) => value
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  var mx_safe = header.max_frame
  if n_backfill < header.max_frame {
    let marks = update_read_marks(ops, wal, header.max_frame, mx_safe, effective, timeout_ms)
    wal = marks.wal
    mx_safe = marks.mx_safe
    match marks.result {
      Ok(_) => {}
      Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
    }
    if n_backfill < mx_safe {
      let copied = backfill_with_slot_zero(ops, wal, header, n_backfill, mx_safe, effective, sync, timeout_ms)
      wal = copied.wal
      n_backfill = match copied.result {
        Ok(value) => value
        Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
      }
    }
  }
  if effective != Passive {
    if n_backfill < header.max_frame {
      busy = true
    } else if effective == Restart or effective == Truncate {
      let locked = shm_lock_range(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, .RangeExclusive, timeout_ms, "lock wal-index WAL readers")
      wal = locked.wal
      let got = match locked.result {
        Ok(value) => value
        Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
      }
      if !got {
        busy = true
      } else if effective == Truncate {
        let new_salt = match resolve_salt(salt_supplied, "WAL truncate") {
          Ok(value) => value
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
            wal = unlocked.wal
            return CheckpointCall(wal: wal, result: Err(error))
          }
        }
        let seq_call = wal_sequence_and_validate(ops, wal)
        wal = seq_call.wal
        let seq = match seq_call.result {
          Ok(value) => value
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
            wal = unlocked.wal
            return CheckpointCall(wal: wal, result: Err(error))
          }
        }
        wal.checkpoint_sequence = seq + 1
        let restarted = restart_header(ops, wal, header, hint_value, new_salt)
        wal = restarted.wal
        match restarted.result {
          Ok(_) => {}
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
            wal = unlocked.wal
            return CheckpointCall(wal: wal, result: Err(error))
          }
        }
        let truncated = wal_handle_truncate(ops, wal, wal.wal, 0, "truncate WAL for checkpoint")
        wal = truncated.wal
        match truncated.result {
          Ok(_) => {}
          Err(error) => {
            let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
            wal = unlocked.wal
            return CheckpointCall(wal: wal, result: Err(error))
          }
        }
        let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
        wal = unlocked.wal
        match unlocked.result {
          Ok(_) => {}
          Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
        }
        return CheckpointCall(wal: wal, result: Ok(CheckpointOutcome(busy: busy, log: 0, checkpointed: 0)))
      } else {
        let unlocked = shm_unlock(ops, wal, LOCK_READ_BASE + 1, wal_format.WAL_READ_MARK_COUNT - 1, "unlock wal-index WAL readers")
        wal = unlocked.wal
        match unlocked.result {
          Ok(_) => {}
          Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
        }
      }
    }
  }
  CheckpointCall(wal: wal, result: Ok(CheckpointOutcome(busy: busy, log: header.max_frame, checkpointed: n_backfill)))
}

## Runs a checkpoint in one of PASSIVE, FULL, RESTART or TRUNCATE mode. The checkpoint lock is tried once; FULL, RESTART and TRUNCATE wait up to timeout_ms for the WAL write lock and for reader marks, downgrading to PASSIVE and reporting busy when the write lock stays held. Read marks with a held slot lock limit the backfill; read slot 0 is locked exclusively while pages are copied. TRUNCATE resets the wal-index header salt, marks and backfill and truncates the WAL only after exclusive locks on read slots 1 through 4 show no WAL readers remain. The outcome reports busy, final log frames and checkpointed frames, with -1 values when the wal-index header could not be read.
export proc checkpoint(ops: model.Ops, wal_in: Wal, mode: CheckpointMode, limits: transaction.Limits, sync: transaction.SyncLevel, salt: Bytes?, timeout_ms: Int) -> CheckpointCall {
  if limits.value_bytes < 0 or limits.dirty_pages < 0 or timeout_ms < 0 {
    return CheckpointCall(wal: wal_in, result: Err(failure.DbError.Misuse(message: "checkpoint limits and timeout must not be negative")))
  }
  var wal = wal_in
  let ckpt_lock = shm_lock_once(ops, wal, LOCK_CKPT, 1, .RangeExclusive, "lock WAL checkpoint")
  wal = ckpt_lock.wal
  let got_ckpt = match ckpt_lock.result {
    Ok(value) => value
    Err(error) => { return CheckpointCall(wal: wal, result: Err(error)) }
  }
  if !got_ckpt {
    return CheckpointCall(wal: wal, result: Ok(CheckpointOutcome(busy: true, log: -1, checkpointed: -1)))
  }
  var effective = mode
  var write_held = false
  var write_lock_failed = false
  if mode != Passive {
    let write_lock = shm_lock_range(ops, wal, LOCK_WRITE, 1, .RangeExclusive, timeout_ms, "lock WAL write for checkpoint")
    wal = write_lock.wal
    let got_write = match write_lock.result {
      Ok(value) => value
      Err(error) => {
        let unlocked = shm_unlock(ops, wal, LOCK_CKPT, 1, "unlock WAL checkpoint")
        let _ = unlocked.result
        return CheckpointCall(wal: unlocked.wal, result: Err(error))
      }
    }
    if got_write {
      write_held = true
    } else {
      write_lock_failed = true
      effective = Passive
    }
  }
  let ran = run_checkpoint(ops, wal, effective, write_held, limits, sync, salt, timeout_ms)
  wal = ran.wal
  var outcome = ran.result
  if write_held {
    let unlocked = shm_unlock(ops, wal, LOCK_WRITE, 1, "unlock WAL write after checkpoint")
    wal = unlocked.wal
    match unlocked.result {
      Ok(_) => {}
      Err(error) => match outcome {
        Ok(_) => { outcome = Err(error) }
        Err(_) => {}
      }
    }
  }
  let released = shm_unlock(ops, wal, LOCK_CKPT, 1, "unlock WAL checkpoint")
  wal = released.wal
  match released.result {
    Ok(_) => {}
    Err(error) => match outcome {
      Ok(_) => { outcome = Err(error) }
      Err(_) => {}
    }
  }
  match outcome {
    Err(error) => CheckpointCall(wal: wal, result: Err(error)),
    Ok(value) => if write_lock_failed {
      CheckpointCall(wal: wal, result: Ok(CheckpointOutcome(busy: true, log: value.log, checkpointed: value.checkpointed)))
    } else {
      CheckpointCall(wal: wal, result: Ok(value))
    }
  }
}

## Appends a committed snapshot to the WAL and publishes it in the wal-index. Validates snapshot format, page images and limits before taking the WAL write lock; recovers a dirty wal-index; compares the snapshot base generation with the live header and fails with BusySnapshot when it differs; restarts the WAL only when every frame is backfilled and no reader holds a WAL read-slot lock; writes frames with the salt and cumulative checksums, syncing the header unless SyncOff and syncing frames for SyncFull and SyncExtra; appends the wal-index entries; publishes the new header with both copies and a barrier. When autocheckpoint is positive and the committed WAL holds at least that many frames, a PASSIVE checkpoint runs after releasing the write lock and its outcome is reported. salt supplies 8 deterministic salt bytes when a new WAL header or restart is written, and null generates fresh bytes.
export proc commit(ops: model.Ops, wal_in: Wal, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel, autocheckpoint: Int, salt: Bytes?, timeout_ms: Int) -> CommitCall {
  if limits.value_bytes < 0 or limits.dirty_pages < 0 or timeout_ms < 0 {
    return CommitCall(wal: wal_in, result: Err(failure.DbError.Misuse(message: "transaction limits and timeout must not be negative")))
  }
  if salt != null {
    let supplied = salt
    if supplied.len() != 8 {
      return CommitCall(wal: wal_in, result: Err(failure.DbError.Range(message: f"WAL salt has length {supplied.len()}, expected 8")))
    }
  }
  let plan = match validate_commit_snapshot(snapshot, limits) {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal_in, result: Err(error)) }
  }
  var wal = wal_in
  let write_lock = shm_lock_range(ops, wal, LOCK_WRITE, 1, .RangeExclusive, timeout_ms, "lock WAL write")
  wal = write_lock.wal
  let got_write = match write_lock.result {
    Ok(value) => value
    Err(error) => { return CommitCall(wal: wal, result: Err(error)) }
  }
  if !got_write {
    return CommitCall(wal: wal, result: Err(failure.DbError.Busy(message: "WAL write lock is held by another process")))
  }
  let attempted = commit_locked(ops, wal, snapshot, plan, limits, sync, salt)
  wal = attempted.wal
  let unlocked = shm_unlock(ops, wal, LOCK_WRITE, 1, "unlock WAL write after commit")
  wal = unlocked.wal
  var outcome = attempted.result
  match unlocked.result {
    Ok(_) => {}
    Err(error) => match outcome {
      Ok(_) => { outcome = Err(error) }
      Err(_) => {}
    }
  }
  match outcome {
    Err(error) => CommitCall(wal: wal, result: Err(error)),
    Ok(committed) => {
      if autocheckpoint > 0 and committed.frames > 0 and committed.header.max_frame >= autocheckpoint {
        let ran = checkpoint(ops, wal, .Passive, limits, sync, salt, 0)
        wal = ran.wal
        match ran.result {
          Ok(cp) => {
            let updated = CommitOutcome(frames: committed.frames, header: committed.header, autocheckpoint: cp)
            return CommitCall(wal: wal, result: Ok(updated))
          }
          Err(_) => {}
        }
      }
      CommitCall(wal: wal, result: Ok(committed))
    }
  }
}

proc state_write_all(ops: model.Ops, state_in: lock.State, handle: model.Handle, offset: Int, data: Bytes, what: Str) -> StateUnit {
  var state = state_in
  var written = 0
  while written < data.len() {
    let chunk = data[written..]
    let call = ops.write(state.store, handle, offset + written, chunk)
    state = with_state(state, call.store)
    match call.result {
      Err(error) => { return StateUnit(state: state, result: Err(map_io(what, error))) }
      Ok(count) => {
        if count <= 0 {
          return StateUnit(state: state, result: Err(failure.DbError.Io(operation: what, message: f"write made no progress at offset {offset + written}")))
        }
        if count > chunk.len() {
          return StateUnit(state: state, result: Err(failure.DbError.Io(operation: what, message: f"write returned {count} bytes for a {chunk.len()}-byte request")))
        }
        written += count
      }
    }
  }
  StateUnit(state: state, result: Ok(()))
}

proc state_read_exact(ops: model.Ops, state_in: lock.State, handle: model.Handle, offset: Int, length: Int, what: Str) -> StateBytes {
  var state = state_in
  var collected = bytes.from_text("")
  var read = 0
  while read < length {
    let remaining = length - read
    let want = if remaining > 1048576 { 1048576 } else { remaining }
    let call = ops.read(state.store, handle, offset + read, want)
    state = with_state(state, call.store)
    match call.result {
      Err(error) => { return StateBytes(state: state, result: Err(map_io(what, error))) }
      Ok(data) => {
        if data.len() == 0 {
          return StateBytes(state: state, result: Err(failure.DbError.Corrupt(page: 0, message: f"{what}: read of {length} bytes at offset {offset} ended after {read} bytes")))
        }
        if data.len() > want {
          return StateBytes(state: state, result: Err(failure.DbError.Io(operation: what, message: f"read returned {data.len()} bytes for a {want}-byte request")))
        }
        collected = bytes.concat([collected, data])
        read += data.len()
      }
    }
  }
  StateBytes(state: state, result: Ok(collected))
}

proc state_file_size(ops: model.Ops, state_in: lock.State, handle: model.Handle, what: Str) -> StateInt {
  let call = ops.size(state_in.store, handle)
  let state = with_state(state_in, call.store)
  match call.result {
    Ok(size) => StateInt(state: state, result: Ok(size)),
    Err(error) => StateInt(state: state, result: Err(map_io(what, error))),
  }
}

proc state_sync(ops: model.Ops, state_in: lock.State, handle: model.Handle, what: Str) -> StateUnit {
  let call = ops.sync(state_in.store, handle)
  let state = with_state(state_in, call.store)
  match call.result {
    Ok(_) => StateUnit(state: state, result: Ok(())),
    Err(error) => StateUnit(state: state, result: Err(map_io(what, error))),
  }
}

proc state_truncate(ops: model.Ops, state_in: lock.State, handle: model.Handle, size: Int, what: Str) -> StateUnit {
  let call = ops.truncate(state_in.store, handle, size)
  let state = with_state(state_in, call.store)
  match call.result {
    Ok(_) => StateUnit(state: state, result: Ok(())),
    Err(error) => StateUnit(state: state, result: Err(map_io(what, error))),
  }
}

proc state_close(ops: model.Ops, state_in: lock.State, handle: model.Handle, what: Str) -> StateUnit {
  let call = ops.close(state_in.store, handle)
  let state = with_state(state_in, call.store)
  match call.result {
    Ok(_) => StateUnit(state: state, result: Ok(())),
    Err(error) => StateUnit(state: state, result: Err(map_io(what, error))),
  }
}

proc state_open(ops: model.Ops, state_in: lock.State, path: Path, options: model.OpenOptions, what: Str) -> StateHandle {
  let call = ops.open(state_in.store, path, options)
  let state = with_state(state_in, call.store)
  match call.result {
    Ok(handle) => StateHandle(state: state, handle: handle, result: Ok(())),
    Err(error) => StateHandle(state: state, handle: state.handle, result: Err(map_io(what, error))),
  }
}

proc ensure_no_hot_journal(ops: model.Ops, state_in: lock.State, journal_path: Path, what: Str) -> StateUnit {
  var state = state_in
  let existing = ops.open(state.store, journal_path, model.OpenOptions(writable: false))
  state = with_state(state, existing.store)
  match existing.result {
    Ok(handle) => {
      let sized = state_file_size(ops, state, handle, "size journal")
      state = sized.state
      var hot = false
      match sized.result {
        Ok(journal_size) => if journal_size > 0 {
          let first = ops.read(state.store, handle, 0, 1)
          state = with_state(state, first.store)
          match first.result {
            Ok(data) => if data.len() > 0 and (data.byte_at(0) ?? 0) != 0 { hot = true }
            Err(error) => {
              let closed = state_close(ops, state, handle, "close journal")
              return StateUnit(state: closed.state, result: Err(map_io("read journal", error)))
            }
          }
        }
        Err(error) => {
          let closed = state_close(ops, state, handle, "close journal")
          return StateUnit(state: closed.state, result: Err(error))
        }
      }
      let closed = state_close(ops, state, handle, "close journal")
      state = closed.state
      match closed.result {
        Ok(_) => {}
        Err(error) => { return StateUnit(state: state, result: Err(error)) }
      }
      if hot {
        return StateUnit(state: state, result: Err(failure.DbError.BusyRecovery(message: f"a hot rollback journal requires recovery before {what}")))
      }
      StateUnit(state: state, result: Ok(()))
    }
    Err(error) => match error {
      model.IoError.NotFound {..} => StateUnit(state: state, result: Ok(())),
      else => StateUnit(state: state, result: Err(map_io("open journal", error))),
    }
  }
}

proc rewrite_header_version(ops: model.Ops, state_in: lock.State, journal_path: Path, expected_version: Int, target_version: Int, limits: transaction.Limits, sync: transaction.SyncLevel) -> ModeCall {
  var state = state_in
  if limits.dirty_pages < 0 or limits.value_bytes < 0 {
    return ModeCall(state: state, result: Err(failure.DbError.Misuse(message: "transaction limits must not be negative")))
  }
  if (expected_version != 1 and expected_version != 2) or (target_version != 1 and target_version != 2) {
    return ModeCall(state: state, result: Err(failure.DbError.Misuse(message: "database header version must be 1 or 2")))
  }
  let original_level = state.level
  if state.level == transaction.Unlocked {
    let shared = lock.lock(ops, state, transaction.Shared)
    state = shared.state
    match shared.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
    }
  }
  if state.level == transaction.Shared {
    let reserved = lock.lock(ops, state, transaction.Reserved)
    state = reserved.state
    match reserved.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
    }
  }
  let sized = state_file_size(ops, state, state.handle, "size database")
  state = sized.state
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  if size < 100 {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: "database file is shorter than its header")))
  }
  let head_call = state_read_exact(ops, state, state.handle, 0, 100, "read database header")
  state = head_call.state
  let head = match head_call.result {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let decoded = match dbheader.decode(head) {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  if decoded.read_version == target_version and decoded.write_version == target_version {
    if original_level == transaction.Unlocked {
      let unlocked = lock.unlock(ops, state, transaction.Unlocked)
      return ModeCall(state: unlocked.state, result: unlocked.result)
    }
    if original_level == transaction.Shared {
      let downgraded = lock.unlock(ops, state, transaction.Shared)
      return ModeCall(state: downgraded.state, result: downgraded.result)
    }
    return ModeCall(state: state, result: Ok(()))
  }
  if decoded.read_version != expected_version or decoded.write_version != expected_version {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database header versions are {decoded.read_version} and {decoded.write_version}, expected {expected_version}")))
  }
  let page_size = decoded.page_size
  if !wal_page_size_valid(page_size) {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database page size {page_size} is invalid")))
  }
  if size % page_size != 0 {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is not a whole number of {page_size}-byte pages")))
  }
  let file_pages = size / page_size
  let old_call = state_read_exact(ops, state, state.handle, 0, page_size, "read database page 1")
  state = old_call.state
  let old_page = match old_call.result {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let journal_check = ensure_no_hot_journal(ops, state, journal_path, "a journal-mode change")
  state = journal_check.state
  match journal_check.result {
    Ok(_) => {}
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let next_counter = (decoded.change_counter + 1) % 4294967296
  var next_header = decoded
  next_header.read_version = target_version
  next_header.write_version = target_version
  next_header.change_counter = next_counter
  next_header.version_valid_for = next_counter
  next_header.page_count = file_pages
  let encoded_header = match dbheader.encode(next_header) {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let new_page = bytes.concat([encoded_header, old_page[100..]])
  let nonce = (next_counter.word_and(65535) * 2654435761 + file_pages * 131 + page_size) % 4294967296
  let opened = state_open(ops, state, journal_path, model.OpenOptions(writable: true, create: true), "open journal")
  state = opened.state
  let journal_handle = match opened.result {
    Ok(_) => opened.handle
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let cleared = state_truncate(ops, state, journal_handle, 0, "truncate journal")
  state = cleared.state
  match cleared.result {
    Ok(_) => {}
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let initial_count = if sync == transaction.SyncOff { 4294967295 } else { 0 }
  let zero_magic = sync != transaction.SyncOff
  let header_obj = jf.Header(record_count: initial_count, nonce: nonce, initial_page_count: file_pages, sector_size: JOURNAL_SECTOR, page_size: page_size)
  let header_bytes_base = match jf.encode_header(header_obj) {
    Ok(value) => value
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let header_bytes = if zero_magic {
    bytes.concat([bytes.from_ints([0, 0, 0, 0, 0, 0, 0, 0]) ?? bytes.from_text(""), header_bytes_base[8..]])
  } else {
    header_bytes_base
  }
  let wrote_head = state_write_all(ops, state, journal_handle, 0, header_bytes, "write journal header")
  state = wrote_head.state
  match wrote_head.result {
    Ok(_) => {}
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let record = match jf.make_record(1, old_page, nonce) {
    Ok(value) => value
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let record_bytes = match jf.encode_record(record) {
    Ok(value) => value
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let wrote_record = state_write_all(ops, state, journal_handle, JOURNAL_SECTOR, record_bytes, "write journal record")
  state = wrote_record.state
  match wrote_record.result {
    Ok(_) => {}
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let exclusive = if state.level == transaction.Exclusive {
    lock.LockCall(state: state, result: Ok(()))
  } else {
    lock.lock(ops, state, transaction.Exclusive)
  }
  state = exclusive.state
  match exclusive.result {
    Ok(_) => {}
    Err(error) => {
      let closed = state_close(ops, state, journal_handle, "close journal")
      return ModeCall(state: closed.state, result: Err(error))
    }
  }
  let dir_path = journal_path.parent() ?? p"."
  if sync != transaction.SyncOff {
    if sync == transaction.SyncNormal {
      let patched = state_write_all(ops, state, journal_handle, 0, bytes.concat([jf.magic(), bytes.from_ints([0, 0, 0, 1]) ?? bytes.from_text("")]), "patch journal header")
      state = patched.state
      match patched.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(error)) }
      }
      let synced = state_sync(ops, state, journal_handle, "sync journal")
      state = synced.state
      match synced.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(error)) }
      }
    } else {
      let first_sync = state_sync(ops, state, journal_handle, "sync journal")
      state = first_sync.state
      match first_sync.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(error)) }
      }
      let patched = state_write_all(ops, state, journal_handle, 0, bytes.concat([jf.magic(), bytes.from_ints([0, 0, 0, 1]) ?? bytes.from_text("")]), "patch journal header")
      state = patched.state
      match patched.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(error)) }
      }
      let second_sync = state_sync(ops, state, journal_handle, "sync journal")
      state = second_sync.state
      match second_sync.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(error)) }
      }
    }
  }
  if sync != transaction.SyncOff {
    let dir_call = ops.sync_dir(state.store, dir_path)
    state = with_state(state, dir_call.store)
    match dir_call.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(map_io("sync journal directory", error))) }
    }
  }
  let wrote_page = state_write_all(ops, state, state.handle, 0, new_page, "write database page 1")
  state = wrote_page.state
  match wrote_page.result {
    Ok(_) => {}
    Err(error) => {
      if error is failure.DbError.ReadOnly {
        let closed_ro = state_close(ops, state, journal_handle, "close journal")
        state = closed_ro.state
        let unlinked_ro = ops.unlink(state.store, journal_path)
        state = with_state(state, unlinked_ro.store)
        if sync != transaction.SyncOff {
          let dir_ro = ops.sync_dir(state.store, dir_path)
          state = with_state(state, dir_ro.store)
        }
      }
      return ModeCall(state: state, result: Err(error))
    }
  }
  if sync != transaction.SyncOff {
    let synced_db = state_sync(ops, state, state.handle, "sync database")
    state = synced_db.state
    match synced_db.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
    }
    if sync == transaction.SyncExtra {
      let dir_call = ops.sync_dir(state.store, dir_path)
      state = with_state(state, dir_call.store)
      match dir_call.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(map_io("sync database directory", error))) }
      }
    }
  }
  let closed_journal = state_close(ops, state, journal_handle, "close journal")
  state = closed_journal.state
  match closed_journal.result {
    Ok(_) => {}
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let unlinked = ops.unlink(state.store, journal_path)
  state = with_state(state, unlinked.store)
  match unlinked.result {
    Ok(_) => {}
    Err(error) => { return ModeCall(state: state, result: Err(map_io("delete journal", error))) }
  }
  if sync != transaction.SyncOff {
    let dir_call = ops.sync_dir(state.store, dir_path)
    state = with_state(state, dir_call.store)
    match dir_call.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(map_io("sync journal directory", error))) }
    }
  }
  ModeCall(state: state, result: Ok(()))
}

## Switches the database in state to WAL mode by rewriting page 1's read and write format versions to 2 through a rollback-journal commit at journal_path. A database already at version 2 is a no-op; other version pairs fail with Corrupt and a hot journal fails with BusyRecovery before any change. The returned state carries the lock level reached.
export proc enter_wal(ops: model.Ops, state: lock.State, journal_path: Path, limits: transaction.Limits, sync: transaction.SyncLevel) -> ModeCall {
  rewrite_header_version(ops, state, journal_path, 1, 2, limits, sync)
}

## Switches the database in state out of WAL mode. Takes EXCLUSIVE authority with timeout_ms, checkpoints the WAL in PASSIVE mode when a WAL file exists and refuses with Busy without deleting the WAL when any frame remains unbackfilled or a reader still holds a log mark, closes the mapping, removes the WAL and shm sidecars, then rewrites page 1's format versions to 1 through a rollback-journal commit at journal_path. A database already at version 1 is a no-op. The returned state carries EXCLUSIVE authority on success.
export proc leave_wal(ops: model.Ops, state_in: lock.State, wal_path: Path, shm_path: Path, journal_path: Path, limits: transaction.Limits, sync: transaction.SyncLevel, timeout_ms: Int) -> ModeCall {
  if limits.value_bytes < 0 or limits.dirty_pages < 0 or timeout_ms < 0 {
    return ModeCall(state: state_in, result: Err(failure.DbError.Misuse(message: "transaction limits and timeout must not be negative")))
  }
  var state = state_in
  let original_level = state.level
  if state.level == transaction.Unlocked {
    let shared = lock.lock_with_timeout(ops, state, transaction.Shared, timeout_ms)
    state = shared.state
    match shared.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
    }
  }
  if state.level != transaction.Exclusive {
    let exclusive = lock.lock_with_timeout(ops, state, transaction.Exclusive, timeout_ms)
    state = exclusive.state
    match exclusive.result {
      Ok(_) => {}
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
    }
  }
  let journal_check = ensure_no_hot_journal(ops, state, journal_path, "leaving WAL mode")
  state = journal_check.state
  match journal_check.result {
    Ok(_) => {}
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let sized = state_file_size(ops, state, state.handle, "size database")
  state = sized.state
  let size = match sized.result {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  if size < 100 {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: "database file is shorter than its header")))
  }
  let head_call = state_read_exact(ops, state, state.handle, 0, 100, "read database header")
  state = head_call.state
  let head = match head_call.result {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  let decoded = match dbheader.decode(head) {
    Ok(value) => value
    Err(error) => { return ModeCall(state: state, result: Err(error)) }
  }
  if decoded.read_version == 1 and decoded.write_version == 1 {
    if original_level == transaction.Unlocked {
      let unlocked = lock.unlock(ops, state, transaction.Unlocked)
      return ModeCall(state: unlocked.state, result: unlocked.result)
    }
    if original_level == transaction.Shared {
      let downgraded = lock.unlock(ops, state, transaction.Shared)
      return ModeCall(state: downgraded.state, result: downgraded.result)
    }
    return ModeCall(state: state, result: Ok(()))
  }
  if decoded.read_version != 2 or decoded.write_version != 2 {
    return ModeCall(state: state, result: Err(failure.DbError.Corrupt(page: 1, message: f"database header versions are {decoded.read_version} and {decoded.write_version}, expected WAL version 2")))
  }
  let opened_wal = state_open(ops, state, wal_path, model.OpenOptions(writable: true, create: false), "open WAL")
  state = opened_wal.state
  var wal_present = false
  var wal_handle = state.handle
  match opened_wal.result {
    Ok(_) => { wal_present = true; wal_handle = opened_wal.handle }
    Err(error) => match error {
      failure.DbError.CantOpen {..} => {}
      else => { return ModeCall(state: state, result: Err(error)) }
    }
  }
  if wal_present {
    let opened_shm = state_open(ops, state, shm_path, model.OpenOptions(writable: true, create: true), "open wal-index")
    state = opened_shm.state
    let shm_handle = match opened_shm.result {
      Ok(_) => opened_shm.handle
      Err(error) => {
        let closed = state_close(ops, state, wal_handle, "close WAL")
        return ModeCall(state: closed.state, result: Err(error))
      }
    }
    let opened = open_wal(ops, state, wal_handle, shm_handle, wal_path, limits, timeout_ms)
    var writer = opened.wal
    state = writer.state
    var failure_result = opened.result
    match failure_result {
      Ok(_) => {
        let cp = checkpoint(ops, writer, .Passive, limits, sync, null, timeout_ms)
        writer = cp.wal
        state = writer.state
        match cp.result {
          Ok(outcome) => {
            if outcome.busy or outcome.log < 0 or outcome.log != outcome.checkpointed {
              failure_result = Err(failure.DbError.Busy(message: f"WAL checkpoint could not complete: busy={outcome.busy} log={outcome.log} checkpointed={outcome.checkpointed}"))
            }
          }
          Err(error) => { failure_result = Err(error) }
        }
      }
      Err(_) => {}
    }
    let closed_writer = close_wal(ops, writer)
    writer = closed_writer.wal
    state = writer.state
    match closed_writer.result {
      Ok(_) => {}
      Err(error) => match failure_result {
        Ok(_) => { failure_result = Err(error) }
        Err(_) => {}
      }
    }
    let closed_shm = state_close(ops, state, shm_handle, "close wal-index")
    state = closed_shm.state
    match closed_shm.result {
      Ok(_) => {}
      Err(error) => match failure_result {
        Ok(_) => { failure_result = Err(error) }
        Err(_) => {}
      }
    }
    let closed_wal = state_close(ops, state, wal_handle, "close WAL")
    state = closed_wal.state
    match closed_wal.result {
      Ok(_) => {}
      Err(error) => match failure_result {
        Ok(_) => { failure_result = Err(error) }
        Err(_) => {}
      }
    }
    match failure_result {
      Err(error) => { return ModeCall(state: state, result: Err(error)) }
      Ok(_) => {}
    }
    let removed_shm = ops.unlink(state.store, shm_path)
    state = with_state(state, removed_shm.store)
    match removed_shm.result {
      Ok(_) => {}
      Err(error) => match error {
        model.IoError.NotFound {..} => {}
        else => { return ModeCall(state: state, result: Err(map_io("delete wal-index", error))) }
      }
    }
    let removed_wal = ops.unlink(state.store, wal_path)
    state = with_state(state, removed_wal.store)
    match removed_wal.result {
      Ok(_) => {}
      Err(error) => match error {
        model.IoError.NotFound {..} => {}
        else => { return ModeCall(state: state, result: Err(map_io("delete WAL", error))) }
      }
    }
    if sync != transaction.SyncOff {
      let dir_path = wal_path.parent() ?? p"."
      let dir_call = ops.sync_dir(state.store, dir_path)
      state = with_state(state, dir_call.store)
      match dir_call.result {
        Ok(_) => {}
        Err(error) => { return ModeCall(state: state, result: Err(map_io("sync WAL directory", error))) }
      }
    }
  } else {
    let removed_shm = ops.unlink(state.store, shm_path)
    state = with_state(state, removed_shm.store)
    match removed_shm.result {
      Ok(_) => {}
      Err(error) => match error {
        model.IoError.NotFound {..} => {}
        else => { return ModeCall(state: state, result: Err(map_io("delete wal-index", error))) }
      }
    }
  }
  rewrite_header_version(ops, state, journal_path, 2, 1, limits, sync)
}
