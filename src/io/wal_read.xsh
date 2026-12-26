##! Read transactions over a SQLite WAL database while SQLite or another writer is active.
##!
##! The wal-index in the -shm file is accessed only through a shared mapping from fs.map_shared, never with positioned reads or writes. The caller supplies open descriptors and keeps them open until end_read: database, wal and shm. begin_read takes a SHARED lock on the database handle from the lock state, maps the wal-index, reads both 48-byte wal-index header copies with a barrier between them, verifies the header checksum and version, selects and locks a read-mark slot, rechecks the mark and header, and returns a snapshot. When the header is dirty or malformed and no other process is recovering, begin_read holds the WAL write, checkpoint and recovery locks, rebuilds the wal-index from the WAL file and publishes the recovered header, checkpoint info and read marks exactly as SQLite's walIndexRecover does. Lock conflicts return Busy or BusyRecovery, retried until timeout_ms when it is positive; negative limits or timeouts fail with Misuse before any lock or mapping.
##!
##! Each active snapshot holds a shared lock on the shm dead-man switch byte and on its read-mark byte, so no other process truncates the mapped -shm file or backfills past the snapshot's mark. A snapshot stays valid, and read_page keeps returning its committed page images, after later commits, checkpoints and header updates, until end_read releases the read-mark lock, unmaps the shared mapping and releases the dead-man switch. The caller must hold the database SHARED lock for the snapshot lifetime so SQLite cannot unlink the WAL or shm files. A shm handle is borrowed for one active snapshot at a time because the byte-range locks belong to its open file description.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.lock
use src.io.model as model
use src.io.wal_format
use src.storage.codec.header as dbheader
use src.storage.codec.page as pagecodec

## Byte offset in the -shm lock range of the WAL write lock.
export const WAL_WRITE_LOCK_OFFSET = 120
## Byte offset in the -shm lock range of the WAL checkpoint lock.
export const WAL_CHECKPOINT_LOCK_OFFSET = 121
## Byte offset in the -shm lock range of the WAL recovery lock.
export const WAL_RECOVERY_LOCK_OFFSET = 122
## Byte offset in the -shm lock range of read-mark slot 0.
export const WAL_READ_LOCK_OFFSET = 123
## Byte offset in the -shm lock range of the dead-man switch.
export const WAL_DEADMAN_OFFSET = 128

## An open read snapshot over a WAL database. It owns one live shared mapping of the -shm file and the read-mark lock named by read_slot; the database, wal and shm descriptors are borrowed and stay open until end_read. min_frame is the first WAL frame not backfilled at snapshot open; max_frame is the header's last committed frame. read_slot 0 means the snapshot ignores the WAL and reads every page from the database file.
export type Snapshot = {
  header: wal_format.WalIndexHeader,
  raw_header: Bytes,
  base: page.Generation,
  min_frame: Int,
  read_slot: Int,
  read_mark: Int,
  page_size: Int,
  page_count: Int,
  format: page.PageFormat,
  mapping: SharedMap,
  mapping_length: Int,
  shm: FsFile,
  wal: FsFile,
  database: FsFile,
}

## The database lock state reached by begin_read, the snapshot when it opened, and the call result.
export type BeginCall = {state: lock.State, snapshot: Snapshot?, result: Result[Unit, failure.DbError]}

enum MapHolder { NoMap, HasMap(SharedMap) }
type MapState = {holder: MapHolder, length: Int}
enum HeaderState { HeaderValid(wal_format.WalIndexHeader, Bytes), HeaderDirty }
enum HeaderOutcome { HeaderAcquired(wal_format.WalIndexHeader, Bytes) }
type HeaderCall = {map_state: MapState, result: Result[HeaderOutcome, failure.DbError]}
type RecoveryInfo = {
  big_endian_flag: Int,
  salt: Bytes,
  encoded_page_size: Int,
  max_frame: Int,
  database_size: Int,
  frame_checksum: wal_format.Checksum,
  valid_frames: Int,
  wal_page_size: Int,
}
type RecoveredHeader = {header: wal_format.WalIndexHeader, raw: Bytes}
type RecoveryCall = {map_state: MapState, result: Result[RecoveredHeader, failure.DbError]}
type PopulateCall = {map_state: MapState, result: Result[Unit, failure.DbError]}
enum SlotOutcome { SlotReady(Int, Int, Int), SlotRetry }

pure zero_checksum() -> wal_format.Checksum {
  wal_format.Checksum(s1: 0, s2: 0)
}

pure map_host_error(operation: Str, error: Error) -> failure.DbError {
  if error is WouldBlock {
    return failure.DbError.Busy(message: f"{operation}: {error.message}")
  }
  failure.DbError.Io(operation: operation, message: error.message)
}

proc to_u(value: Int, what: Str) -> Result[UInt, failure.DbError] {
  match value.require(UInt) {
    Ok(converted) => Ok(converted)
    Err(error) => Err(failure.DbError.Range(message: f"{what} offset {value} is invalid: {error.message}"))
  }
}

pure pack_le_value(value: Int, width: Int, what: Str) -> Result[Bytes, failure.DbError] {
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

proc file_size(file: FsFile, operation: Str) -> Result[Int, failure.DbError] {
  match file.size() {
    Ok(value) => Ok(value)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc file_read_at(file: FsFile, offset: Int, length: Int, operation: Str) -> Result[Bytes, failure.DbError] {
  let off = to_u(offset, operation)?
  let len = to_u(length, operation)?
  match file.read_at(off, len) {
    Ok(data) => Ok(data)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc file_write_at(file: FsFile, offset: Int, data: Bytes, operation: Str) -> Result[Unit, failure.DbError] {
  let off = to_u(offset, operation)?
  match file.write_at(off, data) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc file_resize(file: FsFile, size: Int, operation: Str) -> Result[Unit, failure.DbError] {
  let target = to_u(size, operation)?
  match file.resize(target) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc shm_set_range(shm: FsFile, offset: Int, length: Int, mode: fs.RangeMode, operation: Str) -> Result[Unit, failure.DbError] {
  let off = to_u(offset, operation)?
  let len = to_u(length, operation)?
  match fs.set_range(shm, off, len, mode) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc shm_try_range(shm: FsFile, offset: Int, length: Int, mode: fs.RangeMode, operation: Str) -> Result[Bool, failure.DbError] {
  let off = to_u(offset, operation)?
  let len = to_u(length, operation)?
  match fs.set_range(shm, off, len, mode) {
    Ok(_) => Ok(true)
    Err(error) => {
      if error is WouldBlock {
        Ok(false)
      } else {
        Err(map_host_error(operation, error))
      }
    }
  }
}

proc shm_range_blocked(shm: FsFile, offset: Int, length: Int, mode: fs.RangeMode, operation: Str) -> Result[Bool, failure.DbError] {
  let off = to_u(offset, operation)?
  let len = to_u(length, operation)?
  match fs.range_blocked(shm, off, len, mode) {
    Ok(blocked) => Ok(blocked)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc shm_unlock_quiet(shm: FsFile, offset: Int, length: Int) {
  let _ = fs.set_range(shm, offset as UInt, length as UInt, .Unlocked)
}

proc map_shm(shm: FsFile, length: Int, operation: Str) -> Result[SharedMap, failure.DbError] {
  if length <= 0 {
    return Err(failure.DbError.Misuse(message: f"wal-index mapping length {length} is not positive"))
  }
  let len = to_u(length, operation)?
  match fs.map_shared(shm, len) {
    Ok(mapping) => Ok(mapping)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc map_read_at(mapping: SharedMap, offset: Int, length: Int, operation: Str) -> Result[Bytes, failure.DbError] {
  let off = to_u(offset, operation)?
  let len = to_u(length, operation)?
  match mapping.read_at(off, len) {
    Ok(data) => Ok(data)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc map_write_at(mapping: SharedMap, offset: Int, data: Bytes, operation: Str) -> Result[Unit, failure.DbError] {
  let off = to_u(offset, operation)?
  match mapping.write_at(off, data) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc map_load_u32(mapping: SharedMap, offset: Int, order: fs.MemoryOrder, operation: Str) -> Result[Int, failure.DbError] {
  let off = to_u(offset, operation)?
  match mapping.load_u32(off, order) {
    Ok(value) => Ok(value)
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc map_store_u32(mapping: SharedMap, offset: Int, value: Int, order: fs.MemoryOrder, operation: Str) -> Result[Unit, failure.DbError] {
  let off = to_u(offset, operation)?
  let stored = to_u(value, operation)?
  match mapping.store_u32(off, stored, order) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

proc map_fence(mapping: SharedMap, order: fs.MemoryOrder, operation: Str) -> Result[Unit, failure.DbError] {
  match mapping.fence(order) {
    Ok(_) => Ok(())
    Err(error) => Err(map_host_error(operation, error))
  }
}

pure holder_has_map(holder: MapHolder) -> Bool {
  match holder {
    NoMap => false
    HasMap(_) => true
  }
}

proc ensure_map(shm: FsFile, state: MapState, length: Int) -> Result[MapState, failure.DbError] {
  if holder_has_map(state.holder) and state.length >= length {
    return Ok(state)
  }
  let next = map_shm(shm, length, "map wal-index")?
  match state.holder {
    NoMap => {}
    HasMap(previous) => match previous.close() {
      Ok(_) => {}
      Err(error) => {
        let _ = next.close()
        return Err(map_host_error("replace wal-index mapping", error))
      }
    }
  }
  Ok(MapState(holder: HasMap(next), length: length))
}

proc close_map_state(state: MapState) {
  match state.holder {
    NoMap => {}
    HasMap(mapping) => {
      let _ = mapping.close()
    }
  }
}

proc abandon(shm: FsFile, holder: MapHolder, held_slot: Int, error: failure.DbError) -> Result[Snapshot, failure.DbError] {
  if held_slot >= 0 {
    shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + held_slot, 1)
  }
  match holder {
    NoMap => {}
    HasMap(mapping) => {
      let _ = mapping.close()
    }
  }
  Err(error)
}

pure header_from_bytes(first: Bytes) -> Result[wal_format.WalIndexHeader, failure.DbError] {
  let version = unpack_le_at(first, 4, 0, "wal-index version")?
  if version != wal_format.WAL_INDEX_VERSION {
    return Err(failure.DbError.CantOpen(message: f"unsupported wal-index version {version}"))
  }
  let unused = unpack_le_at(first, 4, 4, "wal-index unused field")?
  let change_counter = unpack_le_at(first, 4, 8, "wal-index change counter")?
  let big_end = first.byte_at(13) ?? 0
  let encoded_size = unpack_le_at(first, 2, 14, "wal-index page size")?
  let page_size = encoded_size.word_and(65024) + encoded_size.word_and(1) * 65536
  let max_frame = unpack_le_at(first, 4, 16, "wal-index max frame")?
  let database_size = unpack_le_at(first, 4, 20, "wal-index database size")?
  let frame_checksum = wal_format.Checksum(
    s1: unpack_le_at(first, 4, 24, "wal-index frame checksum")?,
    s2: unpack_le_at(first, 4, 28, "wal-index frame checksum")?,
  )
  let checksum = wal_format.Checksum(
    s1: unpack_le_at(first, 4, 40, "wal-index header checksum")?,
    s2: unpack_le_at(first, 4, 44, "wal-index header checksum")?,
  )
  Ok(wal_format.WalIndexHeader(
    version: version,
    unused: unused,
    change_counter: change_counter,
    initialized: true,
    big_endian_checksums: big_end != 0,
    page_size: page_size,
    max_frame: max_frame,
    database_size: database_size,
    frame_checksum: frame_checksum,
    salt: first.slice(32, 8),
    checksum: checksum,
  ))
}

proc read_header_state(state: MapState) -> Result[HeaderState, failure.DbError] {
  match state.holder {
    NoMap => Err(failure.DbError.Misuse(message: "wal-index mapping is not open")),
    HasMap(mapping) => {
      let first = map_read_at(mapping, 0, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy")?
      map_fence(mapping, .SeqCst, "wal-index header barrier")?
      let second = map_read_at(mapping, wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy")?
      if first.hex() != second.hex() {
        return Ok(HeaderDirty)
      }
      if (first.byte_at(12) ?? 0) == 0 {
        return Ok(HeaderDirty)
      }
      let sum = wal_format.checksum(first[..40], false, zero_checksum())?
      let stored_s1 = unpack_le_at(first, 4, 40, "wal-index header checksum")?
      let stored_s2 = unpack_le_at(first, 4, 44, "wal-index header checksum")?
      if sum.s1 != stored_s1 or sum.s2 != stored_s2 {
        return Ok(HeaderDirty)
      }
      let header = header_from_bytes(first)?
      Ok(HeaderValid(header, first))
    }
  }
}

pure wal_page_size_is_valid(size: Int) -> Bool {
  size >= 512 and size <= 65536 and size.word_and(size - 1) == 0
}

pure encode_sz_field(size: Int) -> Int {
  size.word_and(65024) + size.word_shr(16)
}

proc scan_wal_recovery(wal: FsFile, limits: transaction.Limits) -> Result[RecoveryInfo, failure.DbError] {
  let empty_salt = match bytes.zero(8) {
    Ok(data) => data
    Err(error) => { return Err(failure.DbError.Full(message: f"cannot allocate WAL salt buffer: {error.message}")) }
  }
  let empty = RecoveryInfo(
    big_endian_flag: 0,
    salt: empty_salt,
    encoded_page_size: 0,
    max_frame: 0,
    database_size: 0,
    frame_checksum: zero_checksum(),
    valid_frames: 0,
    wal_page_size: 0,
  )
  let size = file_size(wal, "size WAL")?
  if limits.value_bytes > 0 and size > limits.value_bytes {
    return Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: f"WAL of {size} bytes exceeds the value_bytes limit of {limits.value_bytes}"))
  }
  if size <= wal_format.WAL_HEADER_SIZE {
    return Ok(empty)
  }
  let header_bytes = file_read_at(wal, 0, wal_format.WAL_HEADER_SIZE, "read WAL header")?
  if header_bytes.len() < wal_format.WAL_HEADER_SIZE {
    return Ok(empty)
  }
  let magic = unpack_be_at(header_bytes, 4, 0, "WAL magic")?
  let page_size_raw = unpack_be_at(header_bytes, 4, 8, "WAL page size")?
  if magic.word_and(4294967294) != 931071618 or !wal_page_size_is_valid(page_size_raw) {
    return Ok(empty)
  }
  let big_endian_flag = magic.word_and(1)
  let salt = header_bytes.slice(16, 8)
  let header_sum = wal_format.checksum(header_bytes[..24], big_endian_flag == 1, zero_checksum())?
  let stored_s1 = unpack_be_at(header_bytes, 4, 24, "WAL header checksum")?
  let stored_s2 = unpack_be_at(header_bytes, 4, 28, "WAL header checksum")?
  if header_sum.s1 != stored_s1 or header_sum.s2 != stored_s2 {
    return Ok(RecoveryInfo(
      big_endian_flag: big_endian_flag,
      salt: salt,
      encoded_page_size: 0,
      max_frame: 0,
      database_size: 0,
      frame_checksum: zero_checksum(),
      valid_frames: 0,
      wal_page_size: 0,
    ))
  }
  let version = unpack_be_at(header_bytes, 4, 4, "WAL version")?
  if version != wal_format.WAL_VERSION {
    return Err(failure.DbError.CantOpen(message: f"unsupported WAL format version {version}"))
  }
  let stride = page_size_raw + wal_format.WAL_FRAME_HEADER_SIZE
  let total_frames = (size - wal_format.WAL_HEADER_SIZE) / stride
  var previous = header_sum
  var valid_frames = 0
  var max_frame = 0
  var database_size = 0
  var encoded_page_size = 0
  var frame_checksum = zero_checksum()
  var frame = 1
  var stopped = false
  while frame <= total_frames and !stopped {
    let offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * stride
    let frame_bytes = file_read_at(wal, offset, stride, "read WAL frame")?
    if frame_bytes.len() != stride {
      stopped = true
    } else {
      let page_number = unpack_be_at(frame_bytes, 4, 0, "WAL frame page number")?
      let truncate_size = unpack_be_at(frame_bytes, 4, 4, "WAL frame database size")?
      let frame_salt = frame_bytes.slice(8, 8)
      if page_number == 0 or frame_salt.hex() != salt.hex() {
        stopped = true
      } else {
        let prefix_sum = wal_format.checksum(frame_bytes[..8], big_endian_flag == 1, previous)?
        let page_image = frame_bytes.slice(wal_format.WAL_FRAME_HEADER_SIZE, page_size_raw)
        let sum = wal_format.checksum(page_image, big_endian_flag == 1, prefix_sum)?
        let frame_s1 = unpack_be_at(frame_bytes, 4, 16, "WAL frame checksum")?
        let frame_s2 = unpack_be_at(frame_bytes, 4, 20, "WAL frame checksum")?
        if sum.s1 != frame_s1 or sum.s2 != frame_s2 {
          stopped = true
        } else {
          valid_frames = frame
          previous = sum
          if truncate_size != 0 {
            max_frame = frame
            database_size = truncate_size
            encoded_page_size = encode_sz_field(page_size_raw)
            frame_checksum = sum
          }
          frame += 1
        }
      }
    }
  }
  Ok(RecoveryInfo(
    big_endian_flag: big_endian_flag,
    salt: salt,
    encoded_page_size: encoded_page_size,
    max_frame: max_frame,
    database_size: database_size,
    frame_checksum: frame_checksum,
    valid_frames: valid_frames,
    wal_page_size: page_size_raw,
  ))
}

proc encode_recovery_header(info: RecoveryInfo) -> Result[Bytes, failure.DbError] {
  let flags = 1 + info.big_endian_flag * 256 + info.encoded_page_size * 65536
  let prefix = bytes.concat([
    pack_le_value(wal_format.WAL_INDEX_VERSION, 4, "wal-index version")?,
    pack_le_value(0, 4, "wal-index unused field")?,
    pack_le_value(0, 4, "wal-index change counter")?,
    pack_le_value(flags, 4, "wal-index flags")?,
    pack_le_value(info.max_frame, 4, "wal-index max frame")?,
    pack_le_value(info.database_size, 4, "wal-index database size")?,
    pack_le_value(info.frame_checksum.s1, 4, "wal-index frame checksum")?,
    pack_le_value(info.frame_checksum.s2, 4, "wal-index frame checksum")?,
    info.salt,
  ])
  let sum = wal_format.checksum(prefix, false, zero_checksum())?
  Ok(bytes.concat([
    prefix,
    pack_le_value(sum.s1, 4, "wal-index header checksum")?,
    pack_le_value(sum.s2, 4, "wal-index header checksum")?,
  ]))
}

proc populate_index(shm: FsFile, wal: FsFile, state_in: MapState, info: RecoveryInfo) -> PopulateCall {
  let last_page = if info.valid_frames > 0 {
    match wal_format.wal_index_frame_page(info.valid_frames) {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state_in, result: Err(error)) }
    }
  } else { 0 }
  let required_pages = last_page + 1
  if required_pages > 1073741824 {
    return PopulateCall(map_state: state_in, result: Err(failure.DbError.ResourceLimit(limit: "wal-index pages", message: f"recovery needs {required_pages} wal-index pages")))
  }
  let required_len = required_pages * wal_format.WAL_INDEX_PAGE_SIZE
  let current_size = match file_size(shm, "size wal-index") {
    Ok(value) => value
    Err(error) => { return PopulateCall(map_state: state_in, result: Err(error)) }
  }
  if current_size < required_len {
    match file_resize(shm, required_len, "grow wal-index") {
      Ok(_) => {}
      Err(error) => { return PopulateCall(map_state: state_in, result: Err(error)) }
    }
  }
  let state = match ensure_map(shm, state_in, required_len) {
    Ok(value) => value
    Err(error) => { return PopulateCall(map_state: state_in, result: Err(error)) }
  }
  let mapping = match state.holder {
    HasMap(value) => value
    NoMap => { return PopulateCall(map_state: state, result: Err(failure.DbError.Misuse(message: "wal-index mapping is not open"))) }
  }
  let zero_page = match bytes.zero(wal_format.WAL_INDEX_PAGE_SIZE) {
    Ok(value) => value
    Err(error) => { return PopulateCall(map_state: state, result: Err(failure.DbError.Full(message: f"cannot allocate wal-index page buffer: {error.message}"))) }
  }
  var page = 0
  while page < required_pages {
    let offset = page * wal_format.WAL_INDEX_PAGE_SIZE
    let data = if page == 0 { zero_page.slice(0, wal_format.WAL_INDEX_PAGE_SIZE - wal_format.WAL_INDEX_HEADER_AREA_SIZE) } else { zero_page }
    let write_offset = if page == 0 { wal_format.WAL_INDEX_HEADER_AREA_SIZE } else { offset }
    match map_write_at(mapping, write_offset, data, "clear wal-index page") {
      Ok(_) => {}
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    page += 1
  }
  var frame = 1
  while frame <= info.valid_frames {
    let offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * (info.wal_page_size + wal_format.WAL_FRAME_HEADER_SIZE)
    let frame_header = match file_read_at(wal, offset, wal_format.WAL_FRAME_HEADER_SIZE, "read WAL frame header") {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    if frame_header.len() != wal_format.WAL_FRAME_HEADER_SIZE {
      return PopulateCall(map_state: state, result: Err(failure.DbError.Corrupt(page: 0, message: f"WAL frame {frame} header disappeared during recovery")))
    }
    let page_number = match unpack_be_at(frame_header, 4, 0, "WAL frame page number") {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    let hash_page = match wal_format.wal_index_frame_page(frame) {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    let slot_value = match wal_format.wal_index_slot_value(frame) {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    let page_number_offset = match wal_format.wal_index_page_number_offset(frame) {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    match map_store_u32(mapping, page_number_offset, page_number, .Relaxed, "store wal-index page number") {
      Ok(_) => {}
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    let key_start = match wal_format.wal_index_hash(page_number) {
      Ok(value) => value
      Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
    }
    var key = key_start
    var placed = false
    var probes = 0
    while !placed and probes < wal_format.WAL_INDEX_HASH_SLOTS {
      let hash_offset = match wal_format.wal_index_hash_slot_offset(hash_page, key) {
        Ok(value) => value
        Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
      }
      let raw_slot = match map_read_at(mapping, hash_offset, 2, "read wal-index hash slot") {
        Ok(value) => value
        Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
      }
      let occupied = match unpack_le_at(raw_slot, 2, 0, "wal-index hash slot") {
        Ok(value) => value
        Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
      }
      if occupied == 0 {
        let encoded_slot = match pack_le_value(slot_value, 2, "wal-index slot") {
          Ok(value) => value
          Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
        }
        match map_write_at(mapping, hash_offset, encoded_slot, "write wal-index hash slot") {
          Ok(_) => {}
          Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
        }
        placed = true
      } else {
        key = match wal_format.wal_index_next_hash(key) {
          Ok(value) => value
          Err(error) => { return PopulateCall(map_state: state, result: Err(error)) }
        }
        probes += 1
      }
    }
    if !placed {
      return PopulateCall(map_state: state, result: Err(failure.DbError.Corrupt(page: 0, message: "wal-index hash table is full during recovery")))
    }
    frame += 1
  }
  PopulateCall(map_state: state, result: Ok(()))
}

proc recover_index(shm: FsFile, wal: FsFile, state_in: MapState, limits: transaction.Limits) -> RecoveryCall {
  let info = match scan_wal_recovery(wal, limits) {
    Ok(value) => value
    Err(error) => { return RecoveryCall(map_state: state_in, result: Err(error)) }
  }
  let populated = populate_index(shm, wal, state_in, info)
  let state = populated.map_state
  match populated.result {
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
    Ok(_) => {}
  }
  let raw = match encode_recovery_header(info) {
    Ok(value) => value
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  let mapping = match state.holder {
    HasMap(value) => value
    NoMap => { return RecoveryCall(map_state: state, result: Err(failure.DbError.Misuse(message: "wal-index mapping is not open"))) }
  }
  match map_write_at(mapping, wal_format.WAL_INDEX_HEADER_SIZE, raw, "write wal-index header copy") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  match map_fence(mapping, .SeqCst, "wal-index header barrier") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  match map_write_at(mapping, 0, raw, "write wal-index header copy") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  match map_store_u32(mapping, 96, 0, .Relaxed, "write wal-index nBackfill") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  match map_store_u32(mapping, 100, 0, .Relaxed, "write wal-index read mark 0") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  match map_store_u32(mapping, 128, info.max_frame, .Relaxed, "write wal-index nBackfillAttempted") {
    Ok(_) => {}
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  var slot = 1
  while slot < wal_format.WAL_READ_MARK_COUNT {
    let locked = match shm_try_range(shm, WAL_READ_LOCK_OFFSET + slot, 1, .Exclusive, "lock wal-index read mark") {
      Ok(value) => value
      Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
    }
    if locked {
      let mark_value = if slot == 1 and info.max_frame != 0 { info.max_frame } else { wal_format.READ_MARK_NOT_USED }
      match map_store_u32(mapping, 100 + slot * 4, mark_value, .Relaxed, "write wal-index read mark") {
        Ok(_) => {}
        Err(error) => {
          shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + slot, 1)
          return RecoveryCall(map_state: state, result: Err(error))
        }
      }
      match shm_set_range(shm, WAL_READ_LOCK_OFFSET + slot, 1, .Unlocked, "unlock wal-index read mark") {
        Ok(_) => {}
        Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
      }
    }
    slot += 1
  }
  let header = match header_from_bytes(raw) {
    Ok(value) => value
    Err(error) => { return RecoveryCall(map_state: state, result: Err(error)) }
  }
  RecoveryCall(map_state: state, result: Ok(RecoveredHeader(header: header, raw: raw)))
}

proc acquire_header(shm: FsFile, wal: FsFile, state_in: MapState, limits: transaction.Limits) -> HeaderCall {
  var state = state_in
  let size = match file_size(shm, "size wal-index") {
    Ok(value) => value
    Err(error) => { return HeaderCall(map_state: state, result: Err(error)) }
  }
  if size >= wal_format.WAL_INDEX_PAGE_SIZE {
    state = match ensure_map(shm, state, wal_format.WAL_INDEX_PAGE_SIZE) {
      Ok(value) => value
      Err(error) => { return HeaderCall(map_state: state, result: Err(error)) }
    }
    let header_state = match read_header_state(state) {
      Ok(value) => value
      Err(error) => { return HeaderCall(map_state: state, result: Err(error)) }
    }
    match header_state {
      HeaderValid(header, raw) => {
        return HeaderCall(map_state: state, result: Ok(HeaderAcquired(header, raw)))
      }
      HeaderDirty => {}
    }
  }
  let got_write = match shm_try_range(shm, WAL_WRITE_LOCK_OFFSET, 1, .Exclusive, "lock WAL write") {
    Ok(value) => value
    Err(error) => { return HeaderCall(map_state: state, result: Err(error)) }
  }
  if !got_write {
    let recovery_blocked = match shm_range_blocked(shm, WAL_RECOVERY_LOCK_OFFSET, 1, .Shared, "probe WAL recovery") {
      Ok(value) => value
      Err(error) => { return HeaderCall(map_state: state, result: Err(error)) }
    }
    if recovery_blocked {
      return HeaderCall(map_state: state, result: Err(failure.DbError.BusyRecovery(message: "wal-index recovery is running in another process")))
    }
    return HeaderCall(map_state: state, result: Err(failure.DbError.Busy(message: "WAL write lock is held by another process")))
  }
  let current_size = match file_size(shm, "size wal-index") {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
      return HeaderCall(map_state: state, result: Err(error))
    }
  }
  if current_size < wal_format.WAL_INDEX_PAGE_SIZE {
    match file_resize(shm, wal_format.WAL_INDEX_PAGE_SIZE, "grow wal-index") {
      Ok(_) => {}
      Err(error) => {
        shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
        return HeaderCall(map_state: state, result: Err(error))
      }
    }
  }
  state = match ensure_map(shm, state, wal_format.WAL_INDEX_PAGE_SIZE) {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
      return HeaderCall(map_state: state, result: Err(error))
    }
  }
  let header_state = match read_header_state(state) {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
      return HeaderCall(map_state: state, result: Err(error))
    }
  }
  match header_state {
    HeaderValid(header, raw) => {
      shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
      return HeaderCall(map_state: state, result: Ok(HeaderAcquired(header, raw)))
    }
    HeaderDirty => {}
  }
  let got_recover = match shm_try_range(shm, WAL_CHECKPOINT_LOCK_OFFSET, 2, .Exclusive, "lock WAL recovery") {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
      return HeaderCall(map_state: state, result: Err(error))
    }
  }
  if !got_recover {
    shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
    return HeaderCall(map_state: state, result: Err(failure.DbError.BusyRecovery(message: "wal-index checkpoint or recovery lock is held by another process")))
  }
  let recovered = recover_index(shm, wal, state, limits)
  state = recovered.map_state
  shm_unlock_quiet(shm, WAL_CHECKPOINT_LOCK_OFFSET, 2)
  shm_unlock_quiet(shm, WAL_WRITE_LOCK_OFFSET, 1)
  match recovered.result {
    Ok(header) => HeaderCall(map_state: state, result: Ok(HeaderAcquired(header.header, header.raw)))
    Err(error) => HeaderCall(map_state: state, result: Err(error))
  }
}

proc select_read_slot(shm: FsFile, state: MapState, header: wal_format.WalIndexHeader, raw: Bytes) -> Result[SlotOutcome, failure.DbError] {
  let mapping = match state.holder {
    HasMap(value) => value
    NoMap => { return Err(failure.DbError.Misuse(message: "wal-index mapping is not open")) }
  }
  let max_frame = header.max_frame
  let n_backfill = map_load_u32(mapping, 96, .Acquire, "read wal-index nBackfill")?
  if n_backfill == max_frame {
    let got_zero = shm_try_range(shm, WAL_READ_LOCK_OFFSET, 1, .Shared, "lock read mark 0")?
    if got_zero {
      map_fence(mapping, .SeqCst, "wal-index read barrier")?
      let current_raw = map_read_at(mapping, 0, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy")?
      if current_raw.hex() == raw.hex() {
        return Ok(SlotReady(0, 0, n_backfill + 1))
      }
      shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET, 1)
      return Ok(SlotRetry)
    }
  }
  var max_mark = 0
  var chosen = 0
  var slot = 1
  while slot < wal_format.WAL_READ_MARK_COUNT {
    let mark = map_load_u32(mapping, 100 + slot * 4, .Acquire, "read wal-index read mark")?
    if max_mark <= mark and mark <= max_frame {
      max_mark = mark
      chosen = slot
    }
    slot += 1
  }
  if max_mark < max_frame or chosen == 0 {
    var found = false
    var index = 1
    while index < wal_format.WAL_READ_MARK_COUNT and !found {
      let got = shm_try_range(shm, WAL_READ_LOCK_OFFSET + index, 1, .Exclusive, "lock wal-index read mark slot")?
      if got {
        match map_store_u32(mapping, 100 + index * 4, max_frame, .Release, "write wal-index read mark") {
          Ok(_) => {}
          Err(error) => {
            shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + index, 1)
            return Err(error)
          }
        }
        match shm_set_range(shm, WAL_READ_LOCK_OFFSET + index, 1, .Unlocked, "unlock wal-index read mark slot") {
          Ok(_) => {}
          Err(error) => { return Err(error) }
        }
        max_mark = max_frame
        chosen = index
        found = true
      }
      index += 1
    }
    if !found {
      return Ok(SlotRetry)
    }
  }
  let got_shared = shm_try_range(shm, WAL_READ_LOCK_OFFSET + chosen, 1, .Shared, "lock wal-index read mark")?
  if !got_shared {
    return Ok(SlotRetry)
  }
  let backfill = match map_load_u32(mapping, 96, .Acquire, "read wal-index nBackfill") {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + chosen, 1)
      return Err(error)
    }
  }
  let min_frame = backfill + 1
  match map_fence(mapping, .SeqCst, "wal-index read barrier") {
    Ok(_) => {}
    Err(error) => {
      shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + chosen, 1)
      return Err(error)
    }
  }
  let mark_now = match map_load_u32(mapping, 100 + chosen * 4, .Acquire, "read wal-index read mark") {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + chosen, 1)
      return Err(error)
    }
  }
  let raw_now = match map_read_at(mapping, 0, wal_format.WAL_INDEX_HEADER_SIZE, "read wal-index header copy") {
    Ok(value) => value
    Err(error) => {
      shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + chosen, 1)
      return Err(error)
    }
  }
  if mark_now != max_mark or raw_now.hex() != raw.hex() {
    shm_unlock_quiet(shm, WAL_READ_LOCK_OFFSET + chosen, 1)
    return Ok(SlotRetry)
  }
  Ok(SlotReady(chosen, max_mark, min_frame))
}

proc check_database_header(db_file: FsFile) -> Result[Unit, failure.DbError] {
  let size = file_size(db_file, "size database")?
  if size < 100 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  let head = file_read_at(db_file, 0, 20, "read database header prefix")?
  if head.len() < 20 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  if head[..16].hex() != "53514c69746520666f726d6174203300" {
    return Err(failure.DbError.NotADatabase(message: "file is not a database"))
  }
  let raw_size = unpack_be_at(head, 2, 16, "database page size")?
  let page_size_ok = raw_size == 1 or (raw_size >= 512 and raw_size <= 32768 and raw_size.word_and(raw_size - 1) == 0)
  if !page_size_ok {
    return Err(failure.DbError.NotADatabase(message: f"invalid page size {raw_size}"))
  }
  let read_version = head.byte_at(19) ?? 0
  if read_version != 2 {
    return Err(failure.DbError.Unsupported(feature: "non-WAL database", message: f"database read version is {read_version}, expected WAL version 2"))
  }
  Ok(())
}

proc read_database_page(db_file: FsFile, page_size: Int) -> Result[Bytes, failure.DbError] {
  let image = file_read_at(db_file, 0, page_size, "read database page 1")?
  if image.len() != page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"page 1 is {image.len()} bytes, expected {page_size}"))
  }
  Ok(image)
}

proc read_wal_page(wal_file: FsFile, header: wal_format.WalIndexHeader, frame: Int, page_number: Int) -> Result[Bytes, failure.DbError] {
  let page_size = header.page_size
  let frame_offset = wal_format.WAL_HEADER_SIZE + (frame - 1) * (page_size + wal_format.WAL_FRAME_HEADER_SIZE)
  let frame_header = file_read_at(wal_file, frame_offset, wal_format.WAL_FRAME_HEADER_SIZE, "read WAL frame header")?
  if frame_header.len() != wal_format.WAL_FRAME_HEADER_SIZE {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"WAL frame {frame} header is truncated"))
  }
  let stored_page = unpack_be_at(frame_header, 4, 0, "WAL frame page number")?
  let stored_salt = frame_header.slice(8, 8)
  if stored_page != page_number {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"WAL frame {frame} holds page {stored_page}, not page {page_number}"))
  }
  if stored_salt.hex() != header.salt.hex() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"WAL frame {frame} salt does not match the snapshot"))
  }
  let image = file_read_at(wal_file, frame_offset + wal_format.WAL_FRAME_HEADER_SIZE, page_size, "read WAL frame page")?
  if image.len() != page_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"WAL frame {frame} page is {image.len()} bytes, expected {page_size}"))
  }
  Ok(image)
}

proc load_logical_page_one(
  db_file: FsFile,
  wal_file: FsFile,
  header: wal_format.WalIndexHeader,
  mapping: SharedMap,
  min_frame: Int,
  read_slot: Int,
) -> Result[dbheader.DbHeader, failure.DbError] {
  let db_size = file_size(db_file, "size database")?
  if db_size < 100 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  let prefix = file_read_at(db_file, 0, 20, "read database header prefix")?
  if prefix.len() < 20 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  if prefix[..16].hex() != "53514c69746520666f726d6174203300" {
    return Err(failure.DbError.NotADatabase(message: "file is not a database"))
  }
  let raw_size = unpack_be_at(prefix, 2, 16, "database page size")?
  let database_page_size = if raw_size == 1 { 65536 } else { raw_size }
  if header.page_size != 0 and database_page_size != header.page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"WAL page size {header.page_size} does not match database page size {database_page_size}"))
  }
  let wal_visible = read_slot > 0 and header.max_frame > 0
  var page_one = bytes.from_text("")
  if wal_visible {
    let found = lookup_frame(mapping, header, min_frame, 1)?
    let frame_one = found ?? 0
    if frame_one > 0 {
      page_one = read_wal_page(wal_file, header, frame_one, 1)?
    } else {
      page_one = read_database_page(db_file, database_page_size)?
    }
  } else {
    page_one = read_database_page(db_file, database_page_size)?
  }
  let decoded = dbheader.decode(page_one[..100])?
  if decoded.read_version != 2 {
    return Err(failure.DbError.Unsupported(feature: "non-WAL database", message: f"snapshot page 1 read version is {decoded.read_version}, expected WAL version 2"))
  }
  if decoded.page_size != database_page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"snapshot page 1 page size {decoded.page_size} does not match database page size {database_page_size}"))
  }
  if header.page_size != 0 and decoded.page_size != header.page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"WAL page size {header.page_size} does not match snapshot page 1 page size {decoded.page_size}"))
  }
  Ok(decoded)
}

proc finalize_snapshot(
  db_file: FsFile,
  wal_file: FsFile,
  shm_file: FsFile,
  state_in: MapState,
  header: wal_format.WalIndexHeader,
  raw: Bytes,
  read_slot: Int,
  read_mark: Int,
  min_frame: Int,
) -> Result[Snapshot, failure.DbError] {
  if header.max_frame > 0 and !wal_page_size_is_valid(header.page_size) {
    return abandon(shm_file, state_in.holder, read_slot, failure.DbError.Corrupt(page: 0, message: f"wal-index header page size {header.page_size} is invalid for {header.max_frame} frames"))
  }
  let required_pages = if header.max_frame > 0 {
    match wal_format.wal_index_frame_page(header.max_frame) {
      Ok(value) => value + 1
      Err(error) => { return abandon(shm_file, state_in.holder, read_slot, error) }
    }
  } else {
    1
  }
  if required_pages > 1073741824 {
    return abandon(shm_file, state_in.holder, read_slot, failure.DbError.ResourceLimit(limit: "wal-index pages", message: f"snapshot needs {required_pages} wal-index pages"))
  }
  let required_len = required_pages * wal_format.WAL_INDEX_PAGE_SIZE
  let shm_size = match file_size(shm_file, "size wal-index") {
    Ok(value) => value
    Err(error) => { return abandon(shm_file, state_in.holder, read_slot, error) }
  }
  if shm_size < required_len {
    return abandon(shm_file, state_in.holder, read_slot, failure.DbError.Corrupt(page: 0, message: f"wal-index max frame {header.max_frame} needs {required_len} mapped bytes but the shm file has {shm_size}"))
  }
  let state = match ensure_map(shm_file, state_in, required_len) {
    Ok(value) => value
    Err(error) => { return abandon(shm_file, state_in.holder, read_slot, error) }
  }
  let mapping = match state.holder {
    HasMap(value) => value
    NoMap => { return abandon(shm_file, state.holder, read_slot, failure.DbError.Misuse(message: "wal-index mapping is not open")) }
  }
  let db_size = match file_size(db_file, "size database") {
    Ok(value) => value
    Err(error) => { return abandon(shm_file, state.holder, read_slot, error) }
  }
  let logical_header = match load_logical_page_one(db_file, wal_file, header, mapping, min_frame, read_slot) {
    Ok(value) => value
    Err(error) => { return abandon(shm_file, state.holder, read_slot, error) }
  }
  let wal_visible = read_slot > 0 and header.max_frame > 0
  let page_count = if header.database_size > 0 {
    header.database_size
  } else if logical_header.page_count > 0 and logical_header.version_valid_for == logical_header.change_counter {
    logical_header.page_count
  } else {
    (db_size + logical_header.page_size - 1) / logical_header.page_size
  }
  if page_count < 0 or page_count > 4294967295 {
    return abandon(shm_file, state.holder, read_slot, failure.DbError.Corrupt(page: 1, message: f"snapshot page count {page_count} is outside the unsigned 32-bit range"))
  }
  if min_frame <= 0 or min_frame > header.max_frame + 1 {
    return abandon(shm_file, state.holder, read_slot, failure.DbError.Corrupt(page: 0, message: f"wal-index nBackfill puts min frame {min_frame} outside 1..{header.max_frame + 1}"))
  }
  let base = page.Generation(
    change_counter: logical_header.change_counter,
    page_count: page_count,
    wal_salt: if wal_visible { header.salt } else { null },
    wal_frame: if wal_visible { header.max_frame } else { 0 },
  )
  Ok(Snapshot(
    header: header,
    raw_header: raw,
    base: base,
    min_frame: min_frame,
    read_slot: read_slot,
    read_mark: read_mark,
    page_size: logical_header.page_size,
    page_count: page_count,
    format: page.PageFormat(page_size: logical_header.page_size, usable_size: logical_header.usable_size),
    mapping: mapping,
    mapping_length: state.length,
    shm: shm_file,
    wal: wal_file,
    database: db_file,
  ))
}

proc elapsed_ms(started: Int) -> Result[Int, failure.DbError] {
  match time.monotonic() {
    Ok(now) => Ok((now - started) / 1000000)
    Err(error) => Err(failure.DbError.Io(operation: "wal read clock", message: error.message))
  }
}

proc sleep_ms(ms: Int) -> Result[Unit, failure.DbError] {
  if ms <= 0 {
    return Ok(())
  }
  match time.sleep(time.millis(ms)) {
    Ok(_) => Ok(())
    Err(error) => Err(failure.DbError.Io(operation: "wal read sleep", message: error.message))
  }
}

pure retry_delay(attempt: Int) -> Int {
  if attempt < 5 { 1 } else if attempt < 10 { 2 } else if attempt < 15 { 5 } else { 10 }
}

proc attach_deadman(shm: FsFile) -> Result[Unit, failure.DbError] {
  let exclusive_blocked = shm_range_blocked(shm, WAL_DEADMAN_OFFSET, 1, .Shared, "probe wal-index dead-man switch")?
  if exclusive_blocked {
    return Err(failure.DbError.Busy(message: "wal-index dead-man switch is locked exclusively"))
  }
  let shared_blocked = shm_range_blocked(shm, WAL_DEADMAN_OFFSET, 1, .Exclusive, "probe wal-index dead-man switch")?
  if shared_blocked {
    return shm_set_range(shm, WAL_DEADMAN_OFFSET, 1, .Shared, "lock wal-index dead-man switch")
  }
  match shm_set_range(shm, WAL_DEADMAN_OFFSET, 1, .Exclusive, "lock wal-index dead-man switch") {
    Ok(_) => {}
    Err(error) => { return Err(error) }
  }
  match file_resize(shm, 3, "truncate wal-index for first attach") {
    Ok(_) => {}
    Err(error) => {
      shm_unlock_quiet(shm, WAL_DEADMAN_OFFSET, 1)
      return Err(error)
    }
  }
  match shm_set_range(shm, WAL_DEADMAN_OFFSET, 1, .Shared, "downgrade wal-index dead-man switch") {
    Ok(_) => {}
    Err(error) => {
      shm_unlock_quiet(shm, WAL_DEADMAN_OFFSET, 1)
      return Err(error)
    }
  }
  Ok(())
}

proc attempt_read(
  db_file: FsFile,
  wal_file: FsFile,
  shm_file: FsFile,
  limits: transaction.Limits,
  timeout_ms: Int,
  started: Int,
) -> Result[Snapshot, failure.DbError] {
  var state = MapState(holder: NoMap, length: 0)
  var attempt = 0
  while attempt < 100 {
    attempt += 1
    let acquired = acquire_header(shm_file, wal_file, state, limits)
    state = acquired.map_state
    match acquired.result {
      Ok(outcome) => {
        match outcome {
          HeaderAcquired(header, raw) => {
            let slot_result = select_read_slot(shm_file, state, header, raw)
            match slot_result {
              Ok(outcome) => match outcome {
                SlotReady(slot, mark, min_frame) => {
                  return finalize_snapshot(db_file, wal_file, shm_file, state, header, raw, slot, mark, min_frame)
                }
                SlotRetry => {
                  if attempt > 10 {
                    match sleep_ms(1) {
                      Ok(_) => {}
                      Err(error) => {
                        close_map_state(state)
                        return Err(error)
                      }
                    }
                  }
                }
              }
              Err(error) => {
                close_map_state(state)
                return Err(error)
              }
            }
          }
        }
      }
      Err(error) => match error {
        failure.DbError.Busy {..} => {
          let elapsed = elapsed_ms(started)
          match elapsed {
            Ok(ms) => {
              if timeout_ms <= 0 or ms >= timeout_ms {
                close_map_state(state)
                return Err(error)
              }
              let remaining = timeout_ms - ms
              let delay = retry_delay(attempt)
              match sleep_ms(if delay < remaining { delay } else { remaining }) {
                Ok(_) => {}
                Err(sleep_error) => {
                  close_map_state(state)
                  return Err(sleep_error)
                }
              }
            }
            Err(clock_error) => {
              close_map_state(state)
              return Err(clock_error)
            }
          }
        }
        failure.DbError.BusyRecovery {..} => {
          let elapsed = elapsed_ms(started)
          match elapsed {
            Ok(ms) => {
              if timeout_ms <= 0 or ms >= timeout_ms {
                close_map_state(state)
                return Err(error)
              }
              let remaining = timeout_ms - ms
              let delay = retry_delay(attempt)
              match sleep_ms(if delay < remaining { delay } else { remaining }) {
                Ok(_) => {}
                Err(sleep_error) => {
                  close_map_state(state)
                  return Err(sleep_error)
                }
              }
            }
            Err(clock_error) => {
              close_map_state(state)
              return Err(clock_error)
            }
          }
        }
        else => {
          close_map_state(state)
          return Err(error)
        }
      }
    }
  }
  close_map_state(state)
  Err(failure.DbError.Busy(message: "wal-index did not stabilize after 100 attempts"))
}

## Opens a read snapshot over the WAL database. Uses the database handle in state, taking a SHARED lock when the state is unlocked, and borrows the open wal and shm descriptors. Reads the paired wal-index header copies from a shared mapping with a barrier, verifies the checksum and version, selects and locks a read-mark slot, rechecks the mark and header, and rebuilds the wal-index from the WAL under the write, checkpoint and recovery locks when the header is dirty or malformed. Lock contention returns Busy or BusyRecovery after retrying until timeout_ms when it is positive. Negative limits or timeout return Misuse before taking any lock or mapping. The returned snapshot owns the live mapping and read-mark lock; release it with end_read.
export proc begin_read(ops: model.Ops, state: lock.State, wal_file: FsFile, shm_file: FsFile, limits: transaction.Limits, timeout_ms: Int) -> BeginCall {
  if limits.value_bytes < 0 or limits.dirty_pages < 0 or timeout_ms < 0 {
    return BeginCall(state: state, snapshot: null, result: Err(failure.DbError.Misuse(message: "transaction limits and timeout must not be negative")))
  }
  let shared_call = lock.lock(ops, state, transaction.Shared)
  var current = shared_call.state
  match shared_call.result {
    Ok(_) => {}
    Err(error) => { return BeginCall(state: current, snapshot: null, result: Err(error)) }
  }
  let db_file = match current.handle {
    model.HostHandle(file) => file
    else => {
      return BeginCall(state: current, snapshot: null, result: Err(failure.DbError.Unsupported(feature: "wal shared mapping", message: "the wal-index requires a host file handle for the shared mapping")))
    }
  }
  match check_database_header(db_file) {
    Ok(_) => {}
    Err(error) => { return BeginCall(state: current, snapshot: null, result: Err(error)) }
  }
  let started = match time.monotonic() {
    Ok(value) => value
    Err(error) => {
      return BeginCall(state: current, snapshot: null, result: Err(failure.DbError.Io(operation: "wal read clock", message: error.message)))
    }
  }
  var attached = false
  var attach_attempt = 0
  while !attached {
    match attach_deadman(shm_file) {
      Ok(_) => { attached = true }
      Err(error) => match error {
        failure.DbError.Busy {..} => {
          let elapsed = elapsed_ms(started)
          match elapsed {
            Ok(ms) => {
              if timeout_ms <= 0 or ms >= timeout_ms {
                return BeginCall(state: current, snapshot: null, result: Err(error))
              }
              let remaining = timeout_ms - ms
              let delay = retry_delay(attach_attempt)
              attach_attempt += 1
              match sleep_ms(if delay < remaining { delay } else { remaining }) {
                Ok(_) => {}
                Err(sleep_error) => {
                  return BeginCall(state: current, snapshot: null, result: Err(sleep_error))
                }
              }
            }
            Err(clock_error) => {
              return BeginCall(state: current, snapshot: null, result: Err(clock_error))
            }
          }
        }
        else => { return BeginCall(state: current, snapshot: null, result: Err(error)) }
      }
    }
  }
  let opened = attempt_read(db_file, wal_file, shm_file, limits, timeout_ms, started)
  match opened {
    Ok(snapshot) => {
      return BeginCall(state: current, snapshot: snapshot, result: Ok(()))
    }
    Err(error) => {
      shm_unlock_quiet(shm_file, WAL_DEADMAN_OFFSET, 1)
      return BeginCall(state: current, snapshot: null, result: Err(error))
    }
  }
}

## Releases the snapshot's read-mark lock, closes its shared mapping and releases the dead-man switch lock, returning the first failure while still attempting the remaining cleanup.
export proc end_read(snapshot: Snapshot) -> Result[Unit, failure.DbError] {
  var first: failure.DbError? = null
  match shm_set_range(snapshot.shm, WAL_READ_LOCK_OFFSET + snapshot.read_slot, 1, .Unlocked, "unlock wal-index read mark") {
    Ok(_) => {}
    Err(error) => { first = error }
  }
  match snapshot.mapping.close() {
    Ok(_) => {}
    Err(error) => {
      if first == null {
        first = map_host_error("close wal-index mapping", error)
      }
    }
  }
  match shm_set_range(snapshot.shm, WAL_DEADMAN_OFFSET, 1, .Unlocked, "unlock wal-index dead-man switch") {
    Ok(_) => {}
    Err(error) => {
      if first == null {
        first = error
      }
    }
  }
  if first != null {
    let reported = first ?? failure.DbError.Io(operation: "end wal read", message: "unknown cleanup failure")
    return Err(reported)
  }
  Ok(())
}

## Looks up the last WAL frame for page_number in the wal-index mapping between min_frame and header.max_frame inclusive, returning null when the page must be read from the database file. Searches the highest wal-index page first, probes the hash table with a bounded collision count, and checks each candidate's page-number entry.
export proc lookup_frame(mapping: SharedMap, header: wal_format.WalIndexHeader, min_frame: Int, page_number: Int) -> Result[Int?, failure.DbError] {
  if page_number <= 0 or page_number > 4294967295 {
    return Err(failure.DbError.Range(message: f"wal-index lookup page number {page_number} is outside 1 to 4294967295"))
  }
  if min_frame <= 0 {
    return Err(failure.DbError.Range(message: f"wal-index lookup minimum frame {min_frame} is not positive"))
  }
  if header.max_frame == 0 or min_frame > header.max_frame {
    return Ok(null)
  }
  let last_page = wal_format.wal_index_frame_page(header.max_frame)?
  let first_page = wal_format.wal_index_frame_page(min_frame)?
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
    var key = wal_format.wal_index_hash(page_number)?
    var probes = 0
    var finished = false
    while !finished {
      let slot_offset = hash_base + key * 2
      let raw_slot = map_read_at(mapping, slot_offset, 2, "read wal-index hash slot")?
      let slot_value = unpack_le_at(raw_slot, 2, 0, "wal-index hash slot")?
      if slot_value == 0 {
        finished = true
      } else {
        if probes >= wal_format.WAL_INDEX_HASH_SLOTS {
          return Err(failure.DbError.Corrupt(page: 0, message: f"wal-index hash probe for page {page_number} exceeded {wal_format.WAL_INDEX_HASH_SLOTS} slots"))
        }
        let frame_number = slot_value + zero_frame
        if frame_number <= header.max_frame and frame_number >= min_frame {
          let apgno_offset = page_number_base + (slot_value - 1).word_and(wal_format.WAL_INDEX_FRAMES_PER_PAGE - 1) * 4
          let stored_page = map_load_u32(mapping, apgno_offset, .Acquire, "read wal-index page number")?
          if stored_page == page_number and frame_number > best {
            best = frame_number
          }
        }
        key = wal_format.wal_index_next_hash(key)?
        probes += 1
      }
    }
    if best == 0 {
      hash_page -= 1
    }
  }
  if best == 0 {
    Ok(null)
  } else {
    Ok(best)
  }
}

## Reads the checkpoint information from the wal-index mapping: nBackfill, the five read marks and nBackfillAttempted, each by an atomic 32-bit load.
export proc checkpoint_info(mapping: SharedMap) -> Result[wal_format.WalIndexCkptInfo, failure.DbError] {
  let n_backfill = map_load_u32(mapping, 96, .Acquire, "read wal-index nBackfill")?
  var marks: List[Int] = []
  var index = 0
  while index < wal_format.WAL_READ_MARK_COUNT {
    marks += [map_load_u32(mapping, 100 + index * 4, .Acquire, "read wal-index read mark")?]
    index += 1
  }
  let attempted = map_load_u32(mapping, 128, .Acquire, "read wal-index nBackfillAttempted")?
  Ok(wal_format.WalIndexCkptInfo(n_backfill: n_backfill, read_marks: marks, n_backfill_attempted: attempted))
}

## Reads page_number from the snapshot: the latest matching WAL frame between min_frame and max_frame when the snapshot uses the WAL, otherwise the database file. Validates the frame header page number and salt and that the page image has the full database page size; out-of-range pages and the lock-byte page fail with Corrupt.
export proc read_page(snapshot: Snapshot, page_number: Int) -> Result[Bytes, failure.DbError] {
  if page_number < 1 or page_number > snapshot.page_count {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is outside 1..{snapshot.page_count}"))
  }
  if pagecodec.is_lock_byte_page(page_number, snapshot.page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is the lock-byte page"))
  }
  let uses_wal = snapshot.read_slot > 0 and snapshot.header.max_frame > 0
  if uses_wal {
    let found = lookup_frame(snapshot.mapping, snapshot.header, snapshot.min_frame, page_number)?
    let frame = found ?? 0
    if frame > 0 {
      return read_wal_page(snapshot.wal, snapshot.header, frame, page_number)
    }
  }
  let offset = (page_number - 1) * snapshot.page_size
  let image = file_read_at(snapshot.database, offset, snapshot.page_size, "read database page")?
  if image.len() != snapshot.page_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is {image.len()} bytes, expected {snapshot.page_size}"))
  }
  Ok(image)
}
