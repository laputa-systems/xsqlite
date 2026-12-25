##! Deterministic in-memory filesystem, fault injector and crash model for storage tests.
##!
##! Durability contract. Every inode has a live image and a durable image, and the filesystem has a live namespace and a durable namespace. Reads, writes, truncates and path operations change live state immediately. A successful sync copies one inode's live image, content and size, to its durable image and clears its pending log. A successful sync_dir applies the pending directory operations recorded for that directory, in call order, to the durable namespace and clears them. File sync never makes a directory entry durable and directory sync never makes file contents durable.
##! Pending file operations are the successful writes, accepted prefix only, and successful resizes since the last file sync, in call order. Pending directory operations are file creation by open, unlink, same-directory rename as one atomic operation for that directory, and cross-directory rename as one remove record in the source directory plus one add record in the destination directory, each durable only by syncing that directory.
##! Injected faults apply at their step before any live change: FaultEio fails with Device code 5, FaultFull fails with Full code 28, and FaultCrashBefore skips the operation, records a crash_before entry and marks the store crashed. FaultCrashAfter performs the operation, records its normal entry and a crash marker, and marks the store crashed; later calls return Crashed without advancing steps until crash() recovers the store. An explicit crash() on a live store is an external power loss now; on a crashed store it completes recovery.
##! A crash discards live state and rebuilds it from durable state plus pending operations. Durable bytes, durable names and successful syncs never revert. With chaos enabled, recovery draws from a seeded 31-bit LCG; pending file operations apply in seeded priority order. Each 512-byte sector fragment (SECTOR_BYTES) of a write is independently new, lost or torn with equal likelihood: torn applies a seeded non-empty proper prefix of that fragment and leaves the previous bytes after it, and a one-byte fragment has no proper prefix so a torn draw is lost. Each resize is kept or lost with equal likelihood, and pending directory operations apply in seeded priority order after a keep-or-lose draw each. Bytes beyond the old image are zero, and a surviving write or torn prefix extends the image to its furthest written byte. Without chaos every pending file and directory operation is lost cleanly and recovery draws no randomness. A replayed create or add sets its name, unlink and remove delete only a name still pointing at their inode, and rename moves only when its source still points at its inode and either replaces the destination or finds it absent. A recover trace entry carries structured RecoveryCounts and a rendered detail summary. The same seed, plan and operation sequence produce the same images and trace.
##! A write returns the accepted byte count and a short write caller retries the rest. When the optional total live-byte capacity, the sum of live image lengths of every inode in the store, would overflow, a write accepts a prefix that fits and fails with Full when no byte fits; a resize that would exceed capacity fails with Full. Device carries code 5 for EIO, Full carries code 28 for ENOSPC, and semantic failures carry code 0; the host implementation uses the same family and keeps the operating-system errno in code. Lock ranges are open-file-description locks: a zero length reaches the end of the address space, same-handle changes replace its own ranges atomically, another open handle on the same inode conflicts by mode, closing any handle releases only that handle's locks, and a crash closes every handle and drops every lock. Paths are normalized as display strings, directories are implicit in slash-separated names, `.` and `/` are the root, a path whose ancestor is a file fails with Invalid, opening or unlinking a directory fails with Invalid, sync_dir accepts any path that is not a live file, and the simulator rejects a host store or host handle with Unsupported. A cross-directory rename records independent remove and add halves, so syncing only one directory leaves the durable namespace with that half and a crash between the two syncs can keep the source name, the destination name or both.
##! Each operation call on a live simulator takes the next 1-based step; calls on a crashed store fail with Crashed without advancing steps or trace, and crash recovery keeps the step count.

## Torn write and recovery sector size in bytes.
export const SECTOR_BYTES = 512

## A fault to inject at one operation step. FaultShort(limit) limits a write to at most limit accepted bytes and has no effect on other operations.
export enum Fault { FaultEio, FaultFull, FaultShort(Int), FaultCrashBefore, FaultCrashAfter }

## One scheduled injection. step is the 1-based operation call number; the first matching injection in plan order applies.
export type Injection = {step: Int, fault: Fault}

## Simulator configuration. capacity bounds total live bytes of every inode when set; chaos selects seeded partial writeback on crash; injections schedule faults by operation step.
export type Plan = {seed: Int, capacity: Int? = null, chaos: Bool = true, injections: List[Injection] = []}

## Operation names recorded in traces and failures.
export enum Operation { OpOpen, OpClose, OpIdentity, OpSize, OpRead, OpWrite, OpSync, OpTruncate, OpLock, OpUnlock, OpBlocked, OpRename, OpUnlink, OpSyncDir, OpCrash, OpRecover, OpAllocate }

## Operation outcomes recorded in traces.
export enum Outcome { OutcomeOk, OutcomeShort, OutcomeEio, OutcomeFull, OutcomeWouldBlock, OutcomeClosed, OutcomeReadOnly, OutcomeMissing, OutcomeExists, OutcomeInvalid, OutcomeUnsupported, OutcomeCrashed, OutcomeCrashBefore, OutcomeCrashAfter, OutcomeCrashExternal }

## Counts from one crash recovery: sector fragments new, lost or torn; resizes kept or lost; directory operations kept or lost; surviving names and files.
export type RecoveryCounts = {new_sectors: Int, lost_sectors: Int, torn_sectors: Int, resize_kept: Int, resize_lost: Int, dir_kept: Int, dir_lost: Int, names: Int, files: Int}

## One recorded operation, crash or recovery event. detail is rendered diagnostic text; recovery carries structured counts on recover entries.
export type TraceEntry = {step: Int, operation: Operation, target: Str, offset: Int, length: Int, outcome: Outcome, detail: Str, recovery: RecoveryCounts? = null}

## Byte-range lock mode. RangeUnlocked releases the range.
export enum RangeMode { RangeShared, RangeExclusive, RangeUnlocked }

## Rename destination policy. RenameNoReplace refuses an existing destination; RenameReplace replaces it.
export enum RenameMode { RenameNoReplace, RenameReplace }

## Open flags. exclusive requires create and refuses an existing path.
export type OpenOptions = {writable: Bool = true, create: Bool = false, exclusive: Bool = false}

## Stable inode identity of an open handle. dev is 1 for the simulator.
export type FileIdentity = {dev: Int, ino: Int}

## Operation failures. operation names the failing Operation; code is the host errno or 5 for Device EIO, 28 for Full ENOSPC and 0 for semantic failures. Device is an injected or host device error; Full is ENOSPC; WouldBlock is a conflicting lock; Closed is a missing or closed handle; ReadOnly is a write through a read-only handle; NotFound, Exists and Invalid are path and argument failures; Unsupported is a host store or handle passed to the simulator; Crashed means the store needs recovery.
export error IoError =
  Device(operation: Operation, code: Int, message: Str) |
  Full(operation: Operation, code: Int, message: Str) |
  WouldBlock(operation: Operation, code: Int, message: Str) |
  Closed(operation: Operation, code: Int, message: Str) |
  ReadOnly(operation: Operation, code: Int, message: Str) |
  NotFound(operation: Operation, code: Int, message: Str) |
  Exists(operation: Operation, code: Int, message: Str) |
  Invalid(operation: Operation, code: Int, message: Str) |
  Unsupported(operation: Operation, code: Int, message: Str) |
  Crashed(operation: Operation, code: Int, message: Str)

## One open handle: a simulated inode number or a real host file handle.
export enum Handle { SimulatedHandle(Int), HostHandle(FsFile) }

## Backend state threaded through every operation: simulator state or the real host backend.
export enum Store { SimulatedStore(SimState), HostStore }

## One operation result with the next backend state. Callers thread call.store into the next operation.
export type OpCall[T] = {store: Store, result: Result[T, IoError]}

## File operation interface implemented by the simulator and by the host VFS on XSH open-file handles.
export type Ops = {
  open: proc(store: Store, path: Path, options: OpenOptions) -> OpCall[Handle],
  close: proc(store: Store, handle: Handle) -> OpCall[Unit],
  identity: proc(store: Store, handle: Handle) -> OpCall[FileIdentity],
  size: proc(store: Store, handle: Handle) -> OpCall[Int],
  read: proc(store: Store, handle: Handle, offset: Int, length: Int) -> OpCall[Bytes],
  write: proc(store: Store, handle: Handle, offset: Int, data: Bytes) -> OpCall[Int],
  sync: proc(store: Store, handle: Handle) -> OpCall[Unit],
  truncate: proc(store: Store, handle: Handle, size: Int) -> OpCall[Unit],
  lock: proc(store: Store, handle: Handle, offset: Int, length: Int, mode: RangeMode) -> OpCall[Unit],
  blocked: proc(store: Store, handle: Handle, offset: Int, length: Int, mode: RangeMode) -> OpCall[Bool],
  rename: proc(store: Store, from: Path, to: Path, mode: RenameMode) -> OpCall[Unit],
  unlink: proc(store: Store, path: Path) -> OpCall[Unit],
  sync_dir: proc(store: Store, path: Path) -> OpCall[Unit],
}

type SimFile = {durable: Bytes, live: Bytes, pending: List[FileOp]}
type HandleState = {inode: Int, writable: Bool, locks: List[RangeLock]}
type RangeLock = {start: Int, end: Int, mode: RangeMode}
type WriteOp = {offset: Int, data: Bytes}
type ResizeOp = {size: Int}
type CreateOp = {path: Str, inode: Int}
type UnlinkOp = {path: Str, inode: Int}
type RenameOp = {from: Str, to: Str, inode: Int, overwrite: Bool}
type RemoveOp = {from: Str, inode: Int}
type AddOp = {to: Str, inode: Int}
enum FileOp { FileWrite(WriteOp), FileResize(ResizeOp) }
enum PathKind { PathKindFile, PathKindDir, PathKindMissing }
enum DirOp { DirOpCreate(CreateOp), DirOpUnlink(UnlinkOp), DirOpRename(RenameOp), DirOpRemove(RemoveOp), DirOpAdd(AddOp) }
type DirLog = {ops: List[DirOp]}
type SimState = {
  plan: Plan,
  steps: Int,
  rng: Int,
  crashed: Bool,
  next_inode: Int,
  next_handle: Int,
  files: Map[SimFile],
  names: Map[Int],
  durable_names: Map[Int],
  dir_pending: Map[DirLog],
  handles: Map[HandleState],
  trace: List[TraceEntry],
}
type Done[T] = {sim: SimState, value: T, outcome: Outcome, detail: Str}
type Begin = {sim: SimState, error: IoError?, short_limit: Int, crash_after: Bool}
type Draw = {next: Int, value: Int}
type OrderedDirOp = {priority: Int, tie: Int, op: DirOp}
type OrderedFileOp = {priority: Int, tie: Int, op: FileOp}

pure norm_path(path: Path) -> Str {
  path.normalize().display()
}

pure parent_key(path: Path) -> Str {
  path.normalize().parent().normalize().display()
}

pure is_root_key(key: Str) -> Bool {
  key == p".".display() or key == p"/".display()
}

pure path_kind(names: Map[Int], key: Str) -> PathKind {
  if key in names { return PathKindFile }
  if is_root_key(key) { return PathKindDir }
  let prefix = key + "/"
  for {key: name, value: _} in names {
    if name.starts_with(prefix) { return PathKindDir }
  }
  PathKindMissing
}

pure ancestor_is_file(names: Map[Int], key: Str) -> Bool {
  for {key: existing, value: _} in names {
    if key.starts_with(existing + "/") { return true }
  }
  false
}

pure dir_ops_of(dir_pending: Map[DirLog], key: Str) -> List[DirOp] {
  if key in dir_pending { return dir_pending[key].ops }
  let none: List[DirOp] = []
  none
}

pure used_bytes(files: Map[SimFile]) -> Int {
  var total = 0
  for {key: _, value: file} in files {
    total += file.live.len()
  }
  total
}

pure zero_fill(count: Int) -> Result[Bytes, IoError] {
  match bytes.zero(count) {
    Ok(data) => Ok(data)
    Err(error) => Err(IoError.Device(operation: OpAllocate, code: 12, message: error.message))
  }
}

pure overlay_bytes(image: Bytes, offset: Int, data: Bytes, take: Int) -> Result[Bytes, IoError] {
  if take == 0 { return Ok(image) }
  var base = image
  if base.len() < offset {
    let pad = zero_fill(offset - base.len())?
    base = bytes.concat([base, pad])
  }
  let head = base[..offset]
  let written = data[..take]
  let tail_start = offset + take
  let tail = if tail_start < base.len() { base[tail_start..] } else { bytes.from_text("") }
  Ok(bytes.concat([head, written, tail]))
}

pure resize_image(image: Bytes, size: Int) -> Result[Bytes, IoError] {
  if size <= image.len() { return Ok(image[..size]) }
  let pad = zero_fill(size - image.len())?
  Ok(bytes.concat([image, pad]))
}

pure require_handle(handles: Map[HandleState], id: Int, operation: Operation) -> Result[HandleState, IoError] {
  let key = f"{id}"
  if key in handles { return Ok(handles[key]) }
  Err(IoError.Closed(operation: operation, code: 0, message: f"handle {id} is not open"))
}

pure require_file(files: Map[SimFile], inode: Int, operation: Operation) -> Result[SimFile, IoError] {
  let key = f"{inode}"
  if key in files { return Ok(files[key]) }
  Err(IoError.Invalid(operation: operation, code: 0, message: f"inode {inode} is missing"))
}

pure error_outcome(error: IoError) -> Outcome {
  match error {
    IoError.Device {..} => OutcomeEio
    IoError.Full {..} => OutcomeFull
    IoError.WouldBlock {..} => OutcomeWouldBlock
    IoError.Closed {..} => OutcomeClosed
    IoError.ReadOnly {..} => OutcomeReadOnly
    IoError.NotFound {..} => OutcomeMissing
    IoError.Exists {..} => OutcomeExists
    IoError.Invalid {..} => OutcomeInvalid
    IoError.Unsupported {..} => OutcomeUnsupported
    IoError.Crashed {..} => OutcomeCrashed
  }
}

pure op_name(operation: Operation) -> Str {
  match operation {
    OpOpen => "open"
    OpClose => "close"
    OpIdentity => "identity"
    OpSize => "size"
    OpRead => "read"
    OpWrite => "write"
    OpSync => "sync"
    OpTruncate => "truncate"
    OpLock => "lock"
    OpUnlock => "unlock"
    OpBlocked => "blocked"
    OpRename => "rename"
    OpUnlink => "unlink"
    OpSyncDir => "sync_dir"
    OpCrash => "crash"
    OpRecover => "recover"
    OpAllocate => "allocate"
  }
}

pure outcome_name(outcome: Outcome) -> Str {
  match outcome {
    OutcomeOk => "ok"
    OutcomeShort => "short"
    OutcomeEio => "eio"
    OutcomeFull => "full"
    OutcomeWouldBlock => "wouldblock"
    OutcomeClosed => "closed"
    OutcomeReadOnly => "readonly"
    OutcomeMissing => "missing"
    OutcomeExists => "exists"
    OutcomeInvalid => "invalid"
    OutcomeUnsupported => "unsupported"
    OutcomeCrashed => "crashed"
    OutcomeCrashBefore => "crash_before"
    OutcomeCrashAfter => "after"
    OutcomeCrashExternal => "external"
  }
}

pure finish_sim(sim: SimState, crash_after: Bool, entry: TraceEntry) -> SimState {
  var next = {...sim, trace: sim.trace + [entry]}
  if crash_after {
    let marker = TraceEntry(step: sim.steps, operation: OpCrash, target: op_name(entry.operation), offset: 0, length: 0, outcome: OutcomeCrashAfter, detail: f"crash after step {sim.steps}")
    next = {...next, trace: next.trace + [marker], crashed: true}
  }
  next
}

pure fail_sim(sim: SimState, crash_after: Bool, operation: Operation, target: Str, offset: Int, length: Int, error: IoError) -> SimState {
  let entry = TraceEntry(step: sim.steps, operation: operation, target: target, offset: offset, length: length, outcome: error_outcome(error), detail: error.message)
  finish_sim(sim, crash_after, entry)
}

pure draw_next(state: Int, bound: Int) -> Draw {
  let raw = (state * 1103515245 + 12345) % 2147483648
  let next = if raw < 0 { raw + 2147483648 } else { raw }
  let value = if bound <= 1 { 0 } else { (next / 65536) % bound }
  Draw(next: next, value: value)
}

pure injection_for(plan: Plan, step: Int) -> Fault? {
  for injection in plan.injections {
    if injection.step == step { return injection.fault }
  }
  null
}

pure begin_step(sim: SimState, operation: Operation, target: Str, offset: Int, length: Int) -> Begin {
  let step = sim.steps + 1
  let base = {...sim, steps: step}
  let found = injection_for(sim.plan, step)
  if found == null {
    return Begin(sim: base, error: null, short_limit: -1, crash_after: false)
  }
  let fault = found
  match fault {
    FaultEio => {
      let message = f"injected EIO at step {step}"
      let entry = TraceEntry(step: step, operation: operation, target: target, offset: offset, length: length, outcome: OutcomeEio, detail: message)
      Begin(sim: {...base, trace: base.trace + [entry]}, error: IoError.Device(operation: operation, code: 5, message: message), short_limit: -1, crash_after: false)
    }
    FaultFull => {
      let message = f"injected ENOSPC at step {step}"
      let entry = TraceEntry(step: step, operation: operation, target: target, offset: offset, length: length, outcome: OutcomeFull, detail: message)
      Begin(sim: {...base, trace: base.trace + [entry]}, error: IoError.Full(operation: operation, code: 28, message: message), short_limit: -1, crash_after: false)
    }
    FaultShort(limit) => {
      let bound = if limit < 0 { 0 } else { limit }
      Begin(sim: base, error: null, short_limit: bound, crash_after: false)
    }
    FaultCrashBefore => {
      let message = f"injected crash before step {step}"
      let entry = TraceEntry(step: step, operation: operation, target: target, offset: offset, length: length, outcome: OutcomeCrashBefore, detail: message)
      Begin(sim: {...base, crashed: true, trace: base.trace + [entry]}, error: IoError.Crashed(operation: operation, code: 0, message: message), short_limit: -1, crash_after: false)
    }
    FaultCrashAfter => Begin(sim: base, error: null, short_limit: -1, crash_after: true)
  }
}

pure range_end(offset: Int, length: Int, operation: Operation) -> Result[Int, IoError] {
  if offset < 0 or length < 0 {
    return Err(IoError.Invalid(operation: operation, code: 0, message: "lock offset and length must be nonnegative"))
  }
  if length == 0 { return Ok(9223372036854775807) }
  if offset > 9223372036854775807 - length {
    return Err(IoError.Invalid(operation: operation, code: 0, message: "lock range overflows"))
  }
  Ok(offset + length)
}

pure ranges_overlap(a_start: Int, a_end: Int, b_start: Int, b_end: Int) -> Bool {
  a_start < b_end and b_start < a_end
}

pure range_conflict(handles: Map[HandleState], inode: Int, self_id: Int, start: Int, end: Int, mode: RangeMode) -> Bool {
  let self_key = f"{self_id}"
  for {key: other_key, value: other} in handles {
    if other_key == self_key { continue }
    if other.inode != inode { continue }
    for lock in other.locks {
      if ranges_overlap(lock.start, lock.end, start, end) {
        if mode == RangeExclusive or lock.mode == RangeExclusive { return true }
      }
    }
  }
  false
}

pure insert_range_lock(items: List[RangeLock], item: RangeLock) -> List[RangeLock] {
  var result: List[RangeLock] = []
  var placed = false
  for existing in items {
    if !placed and item.start < existing.start {
      result += [item]
      placed = true
    }
    result += [existing]
  }
  if !placed { result += [item] }
  result
}

pure apply_lock(locks: List[RangeLock], start: Int, end: Int, mode: RangeMode) -> List[RangeLock] {
  var pieces: List[RangeLock] = []
  for lock in locks {
    if lock.end <= start or lock.start >= end {
      pieces += [lock]
    } else {
      if lock.start < start {
        pieces += [RangeLock(start: lock.start, end: start, mode: lock.mode)]
      }
      if lock.end > end {
        pieces += [RangeLock(start: end, end: lock.end, mode: lock.mode)]
      }
    }
  }
  if mode != RangeUnlocked {
    pieces += [RangeLock(start: start, end: end, mode: mode)]
  }
  var sorted: List[RangeLock] = []
  for piece in pieces {
    sorted = insert_range_lock(sorted, piece)
  }
  var merged: List[RangeLock] = []
  for piece in sorted {
    if merged.len() > 0 {
      let last = merged[merged.len() - 1]
      if last.mode == piece.mode and last.end >= piece.start {
        let combined_end = if piece.end > last.end { piece.end } else { last.end }
        merged[merged.len() - 1] = RangeLock(start: last.start, end: combined_end, mode: last.mode)
      } else {
        merged += [piece]
      }
    } else {
      merged += [piece]
    }
  }
  merged
}

pure apply_dir_op(original: Map[Int], op: DirOp) -> Map[Int] {
  match op {
    DirOpCreate(create) => {
      var updated = original
      updated[create.path] = create.inode
      updated
    }
    DirOpUnlink(unlink) => {
      if unlink.path in original and original[unlink.path] == unlink.inode {
        original.remove(unlink.path)
      } else {
        original
      }
    }
    DirOpRemove(remove) => {
      if remove.from in original and original[remove.from] == remove.inode {
        original.remove(remove.from)
      } else {
        original
      }
    }
    DirOpAdd(add) => {
      var updated = original
      updated[add.to] = add.inode
      updated
    }
    DirOpRename(rename) => {
      if !(rename.from in original) or original[rename.from] != rename.inode {
        return original
      }
      if !rename.overwrite and rename.to in original {
        return original
      }
      var updated = original.remove(rename.from)
      updated[rename.to] = rename.inode
      updated
    }
  }
}

pure core_open(sim: SimState, path: Path, options: OpenOptions) -> Result[Done[Handle], IoError] {
  if options.exclusive and !options.create {
    return Err(IoError.Invalid(operation: OpOpen, code: 0, message: "exclusive open requires create"))
  }
  let key = norm_path(path)
  if ancestor_is_file(sim.names, key) {
    return Err(IoError.Invalid(operation: OpOpen, code: 0, message: f"{key} has a file as an ancestor"))
  }
  let kind = path_kind(sim.names, key)
  if kind == PathKindDir {
    return Err(IoError.Invalid(operation: OpOpen, code: 0, message: f"{key} is a directory"))
  }
  var inode = 0
  var created = false
  var files = sim.files
  var names = sim.names
  var dir_pending = sim.dir_pending
  var next_inode = sim.next_inode
  if kind == PathKindFile {
    if options.create and options.exclusive {
      return Err(IoError.Exists(operation: OpOpen, code: 0, message: f"{key} already exists"))
    }
    inode = names[key]
  } else {
    if !options.create {
      return Err(IoError.NotFound(operation: OpOpen, code: 0, message: f"{key} does not exist"))
    }
    inode = next_inode
    next_inode += 1
    created = true
    files[f"{inode}"] = SimFile(durable: bytes.from_text(""), live: bytes.from_text(""), pending: [])
    names[key] = inode
    let dkey = parent_key(path)
    let existing = dir_ops_of(dir_pending, dkey)
    dir_pending[dkey] = DirLog(ops: existing + [DirOpCreate(CreateOp(path: key, inode: inode))])
  }
  let id = sim.next_handle
  var handles = sim.handles
  handles[f"{id}"] = HandleState(inode: inode, writable: options.writable, locks: [])
  let next = {...sim, next_inode: next_inode, next_handle: id + 1, files: files, names: names, dir_pending: dir_pending, handles: handles}
  let detail = if created { f"inode={inode},created=true" } else { f"inode={inode},created=false" }
  Ok(Done(sim: next, value: SimulatedHandle(id), outcome: OutcomeOk, detail: detail))
}

pure core_close(sim: SimState, id: Int) -> Result[Done[Unit], IoError] {
  let handle = require_handle(sim.handles, id, OpClose)?
  var handles = sim.handles
  handles = handles.remove(f"{id}")
  Ok(Done(sim: {...sim, handles: handles}, value: (), outcome: OutcomeOk, detail: f"inode={handle.inode}"))
}

pure core_identity(sim: SimState, id: Int) -> Result[Done[FileIdentity], IoError] {
  let handle = require_handle(sim.handles, id, OpIdentity)?
  Ok(Done(sim: sim, value: FileIdentity(dev: 1, ino: handle.inode), outcome: OutcomeOk, detail: f"ino={handle.inode}"))
}

pure core_size(sim: SimState, id: Int) -> Result[Done[Int], IoError] {
  let handle = require_handle(sim.handles, id, OpSize)?
  let file = require_file(sim.files, handle.inode, OpSize)?
  let size = file.live.len()
  Ok(Done(sim: sim, value: size, outcome: OutcomeOk, detail: f"size={size}"))
}

pure core_read(sim: SimState, id: Int, offset: Int, length: Int) -> Result[Done[Bytes], IoError] {
  let handle = require_handle(sim.handles, id, OpRead)?
  if offset < 0 or length < 0 {
    return Err(IoError.Invalid(operation: OpRead, code: 0, message: "read offset and length must be nonnegative"))
  }
  let file = require_file(sim.files, handle.inode, OpRead)?
  let size = file.live.len()
  if length == 0 or offset >= size {
    return Ok(Done(sim: sim, value: bytes.from_text(""), outcome: OutcomeOk, detail: "bytes=0"))
  }
  let available = size - offset
  let take = if length < available { length } else { available }
  let data = file.live[offset..offset + take]
  Ok(Done(sim: sim, value: data, outcome: OutcomeOk, detail: f"bytes={take}"))
}

pure core_write(sim: SimState, id: Int, offset: Int, data: Bytes, short_limit: Int) -> Result[Done[Int], IoError] {
  let handle = require_handle(sim.handles, id, OpWrite)?
  if offset < 0 {
    return Err(IoError.Invalid(operation: OpWrite, code: 0, message: "write offset must be nonnegative"))
  }
  if !handle.writable {
    return Err(IoError.ReadOnly(operation: OpWrite, code: 0, message: f"handle {id} is read-only"))
  }
  let requested = data.len()
  if requested == 0 {
    return Ok(Done(sim: sim, value: 0, outcome: OutcomeOk, detail: "written=0,requested=0"))
  }
  let file = require_file(sim.files, handle.inode, OpWrite)?
  let short_forced = short_limit >= 0 and short_limit < requested
  if short_forced and short_limit == 0 {
    return Ok(Done(sim: sim, value: 0, outcome: OutcomeShort, detail: f"written=0,requested={requested}"))
  }
  var limit = requested
  if short_forced { limit = short_limit }
  let cap_value = sim.plan.capacity
  if cap_value != null {
    let cap = cap_value
    var available = cap - used_bytes(sim.files)
    if available < 0 { available = 0 }
    let room = available + file.live.len() - offset
    if room <= 0 {
      return Err(IoError.Full(operation: OpWrite, code: 28, message: f"capacity {cap} has no room at offset {offset}"))
    }
    if room < limit { limit = room }
  }
  let accepted = limit
  if accepted > 0 and offset > 9223372036854775807 - accepted {
    return Err(IoError.Invalid(operation: OpWrite, code: 0, message: "write range overflows"))
  }
  let new_live = overlay_bytes(file.live, offset, data, accepted)?
  let prefix = data[..accepted]
  var files = sim.files
  files[f"{handle.inode}"] = SimFile(durable: file.durable, live: new_live, pending: file.pending + [FileWrite(WriteOp(offset: offset, data: prefix))])
  let outcome = if accepted < requested { OutcomeShort } else { OutcomeOk }
  Ok(Done(sim: {...sim, files: files}, value: accepted, outcome: outcome, detail: f"written={accepted},requested={requested}"))
}

pure core_sync(sim: SimState, id: Int) -> Result[Done[Unit], IoError] {
  let handle = require_handle(sim.handles, id, OpSync)?
  let file = require_file(sim.files, handle.inode, OpSync)?
  let count = file.pending.len()
  var files = sim.files
  files[f"{handle.inode}"] = SimFile(durable: file.live, live: file.live, pending: [])
  Ok(Done(sim: {...sim, files: files}, value: (), outcome: OutcomeOk, detail: f"inode={handle.inode},pending={count}"))
}

pure core_truncate(sim: SimState, id: Int, size: Int) -> Result[Done[Unit], IoError] {
  let handle = require_handle(sim.handles, id, OpTruncate)?
  if size < 0 {
    return Err(IoError.Invalid(operation: OpTruncate, code: 0, message: "truncate size must be nonnegative"))
  }
  if !handle.writable {
    return Err(IoError.ReadOnly(operation: OpTruncate, code: 0, message: f"handle {id} is read-only"))
  }
  let file = require_file(sim.files, handle.inode, OpTruncate)?
  if size > file.live.len() {
    let extra = size - file.live.len()
    let cap_value = sim.plan.capacity
    if cap_value != null {
      let cap = cap_value
      let used = used_bytes(sim.files)
      if used + extra > cap {
        return Err(IoError.Full(operation: OpTruncate, code: 28, message: f"truncate to {size} exceeds capacity {cap}"))
      }
    }
  }
  let new_live = resize_image(file.live, size)?
  var files = sim.files
  files[f"{handle.inode}"] = SimFile(durable: file.durable, live: new_live, pending: file.pending + [FileResize(ResizeOp(size: size))])
  Ok(Done(sim: {...sim, files: files}, value: (), outcome: OutcomeOk, detail: f"size={size}"))
}

pure core_lock(sim: SimState, id: Int, offset: Int, length: Int, mode: RangeMode) -> Result[Done[Unit], IoError] {
  let operation = if mode == RangeUnlocked { OpUnlock } else { OpLock }
  let handle = require_handle(sim.handles, id, operation)?
  let end = range_end(offset, length, operation)?
  if mode != RangeUnlocked and range_conflict(sim.handles, handle.inode, id, offset, end, mode) {
    return Err(IoError.WouldBlock(operation: operation, code: 0, message: f"range [{offset},{end}) conflicts with another handle"))
  }
  let locks = apply_lock(handle.locks, offset, end, mode)
  var handles = sim.handles
  handles[f"{id}"] = HandleState(inode: handle.inode, writable: handle.writable, locks: locks)
  let mode_text = if mode == RangeShared { "shared" } else if mode == RangeExclusive { "exclusive" } else { "unlocked" }
  Ok(Done(sim: {...sim, handles: handles}, value: (), outcome: OutcomeOk, detail: f"mode={mode_text}"))
}

pure core_blocked(sim: SimState, id: Int, offset: Int, length: Int, mode: RangeMode) -> Result[Done[Bool], IoError] {
  let handle = require_handle(sim.handles, id, OpBlocked)?
  let end = range_end(offset, length, OpBlocked)?
  let blocked = if mode == RangeUnlocked { false } else { range_conflict(sim.handles, handle.inode, id, offset, end, mode) }
  let detail = if blocked { "blocked=true" } else { "blocked=false" }
  Ok(Done(sim: sim, value: blocked, outcome: OutcomeOk, detail: detail))
}

pure core_rename(sim: SimState, from: Path, to: Path, mode: RenameMode) -> Result[Done[Unit], IoError] {
  let from_key = norm_path(from)
  let to_key = norm_path(to)
  if is_root_key(from_key) or is_root_key(to_key) {
    return Err(IoError.Invalid(operation: OpRename, code: 0, message: "cannot rename the root directory"))
  }
  if ancestor_is_file(sim.names, from_key) or ancestor_is_file(sim.names, to_key) {
    return Err(IoError.Invalid(operation: OpRename, code: 0, message: "a path has a file as an ancestor"))
  }
  let from_kind = path_kind(sim.names, from_key)
  if from_kind == PathKindDir {
    return Err(IoError.Invalid(operation: OpRename, code: 0, message: f"{from_key} is a directory"))
  }
  if from_kind == PathKindMissing {
    return Err(IoError.NotFound(operation: OpRename, code: 0, message: f"{from_key} does not exist"))
  }
  let to_kind = path_kind(sim.names, to_key)
  if to_kind == PathKindDir {
    return Err(IoError.Invalid(operation: OpRename, code: 0, message: f"{to_key} is a directory"))
  }
  let inode = sim.names[from_key]
  if from_key == to_key {
    return Ok(Done(sim: sim, value: (), outcome: OutcomeOk, detail: f"inode={inode},same_path=true"))
  }
  if to_kind == PathKindFile and mode == RenameNoReplace {
    return Err(IoError.Exists(operation: OpRename, code: 0, message: f"{to_key} already exists"))
  }
  var names = sim.names
  names = names.remove(from_key)
  names[to_key] = inode
  var dir_pending = sim.dir_pending
  let from_dir = parent_key(from)
  let to_dir = parent_key(to)
  if from_dir == to_dir {
    let existing = dir_ops_of(dir_pending, from_dir)
    dir_pending[from_dir] = DirLog(ops: existing + [DirOpRename(RenameOp(from: from_key, to: to_key, inode: inode, overwrite: mode == RenameReplace))])
  } else {
    let source_ops = dir_ops_of(dir_pending, from_dir)
    dir_pending[from_dir] = DirLog(ops: source_ops + [DirOpRemove(RemoveOp(from: from_key, inode: inode))])
    let target_ops = dir_ops_of(dir_pending, to_dir)
    dir_pending[to_dir] = DirLog(ops: target_ops + [DirOpAdd(AddOp(to: to_key, inode: inode))])
  }
  Ok(Done(sim: {...sim, names: names, dir_pending: dir_pending}, value: (), outcome: OutcomeOk, detail: f"inode={inode}"))
}

pure core_unlink(sim: SimState, path: Path) -> Result[Done[Unit], IoError] {
  let key = norm_path(path)
  if ancestor_is_file(sim.names, key) {
    return Err(IoError.Invalid(operation: OpUnlink, code: 0, message: f"{key} has a file as an ancestor"))
  }
  let kind = path_kind(sim.names, key)
  if kind == PathKindDir {
    return Err(IoError.Invalid(operation: OpUnlink, code: 0, message: f"{key} is a directory"))
  }
  if kind == PathKindMissing {
    return Err(IoError.NotFound(operation: OpUnlink, code: 0, message: f"{key} does not exist"))
  }
  let inode = sim.names[key]
  var names = sim.names
  names = names.remove(key)
  var dir_pending = sim.dir_pending
  let dkey = parent_key(path)
  let existing = dir_ops_of(dir_pending, dkey)
  dir_pending[dkey] = DirLog(ops: existing + [DirOpUnlink(UnlinkOp(path: key, inode: inode))])
  Ok(Done(sim: {...sim, names: names, dir_pending: dir_pending}, value: (), outcome: OutcomeOk, detail: f"inode={inode}"))
}

pure core_sync_dir(sim: SimState, path: Path) -> Result[Done[Unit], IoError] {
  let key = norm_path(path)
  if ancestor_is_file(sim.names, key) or path_kind(sim.names, key) == PathKindFile {
    return Err(IoError.Invalid(operation: OpSyncDir, code: 0, message: f"{key} is not a directory"))
  }
  let ops = dir_ops_of(sim.dir_pending, key)
  var names = sim.durable_names
  for op in ops {
    names = apply_dir_op(names, op)
  }
  var dir_pending = sim.dir_pending
  dir_pending = dir_pending.remove(key)
  Ok(Done(sim: {...sim, durable_names: names, dir_pending: dir_pending}, value: (), outcome: OutcomeOk, detail: f"dir={key},ops={ops.len()}"))
}

pure dir_op_before(a: OrderedDirOp, b: OrderedDirOp) -> Bool {
  if a.priority != b.priority { return a.priority < b.priority }
  a.tie < b.tie
}

pure sort_dir_ops(items: List[OrderedDirOp]) -> List[OrderedDirOp] {
  var result: List[OrderedDirOp] = []
  for item in items {
    var placed = false
    var built: List[OrderedDirOp] = []
    for existing in result {
      if !placed and dir_op_before(item, existing) {
        built += [item]
        placed = true
      }
      built += [existing]
    }
    if !placed { built += [item] }
    result = built
  }
  result
}

pure file_op_before(a: OrderedFileOp, b: OrderedFileOp) -> Bool {
  if a.priority != b.priority { return a.priority < b.priority }
  a.tie < b.tie
}

pure sort_file_ops(items: List[OrderedFileOp]) -> List[OrderedFileOp] {
  var result: List[OrderedFileOp] = []
  for item in items {
    var placed = false
    var built: List[OrderedFileOp] = []
    for existing in result {
      if !placed and file_op_before(item, existing) {
        built += [item]
        placed = true
      }
      built += [existing]
    }
    if !placed { built += [item] }
    result = built
  }
  result
}

pure write_sector_count(offset: Int, length: Int) -> Int {
  if length <= 0 { return 0 }
  let end = offset + length
  var position = offset
  var count = 0
  while position < end {
    let sector_end = (position / SECTOR_BYTES + 1) * SECTOR_BYTES
    position = if end < sector_end { end } else { sector_end }
    count += 1
  }
  count
}

pure recover_sim(sim: SimState) -> Result[SimState, IoError] {
  var rng = sim.rng
  var new_sectors = 0
  var torn_sectors = 0
  var lost_sectors = 0
  var resizes_kept = 0
  var resizes_lost = 0
  var dir_ops_kept = 0
  var dir_ops_lost = 0
  let chaos = sim.plan.chaos
  var names = sim.durable_names
  if chaos {
    var dir_entries: List[OrderedDirOp] = []
    var dir_tie = 0
    for {key: _, value: log} in sim.dir_pending {
      for op in log.ops {
        dir_tie += 1
        let keep_draw = draw_next(rng, 2)
        rng = keep_draw.next
        if keep_draw.value == 0 {
          let priority_draw = draw_next(rng, 32768)
          rng = priority_draw.next
          dir_entries += [OrderedDirOp(priority: priority_draw.value, tie: dir_tie, op: op)]
          dir_ops_kept += 1
        } else {
          dir_ops_lost += 1
        }
      }
    }
    let sorted_dirs = sort_dir_ops(dir_entries)
    for entry in sorted_dirs {
      names = apply_dir_op(names, entry.op)
    }
  }
  if !chaos {
    for {key: _, value: log} in sim.dir_pending {
      dir_ops_lost += log.ops.len()
    }
    for {key: _, value: file} in sim.files {
      for op in file.pending {
        match op {
          FileWrite(write) => { lost_sectors += write_sector_count(write.offset, write.data.len()) }
          FileResize(_) => { resizes_lost += 1 }
        }
      }
    }
  }
  var rebuilt: Map[SimFile] = {}
  for {key: inode_key, value: file} in sim.files {
    var image = file.durable
    if chaos {
      var ordered: List[OrderedFileOp] = []
      var file_tie = 0
      for op in file.pending {
        file_tie += 1
        let priority_draw = draw_next(rng, 32768)
        rng = priority_draw.next
        ordered += [OrderedFileOp(priority: priority_draw.value, tie: file_tie, op: op)]
      }
      let sorted_ops = sort_file_ops(ordered)
      for entry in sorted_ops {
        match entry.op {
          FileWrite(write) => {
            let end = write.offset + write.data.len()
            var position = write.offset
            while position < end {
              let sector_start = (position / SECTOR_BYTES) * SECTOR_BYTES
              let sector_end = sector_start + SECTOR_BYTES
              let fragment_end = if end < sector_end { end } else { sector_end }
              let fragment_len = fragment_end - position
              let data_start = position - write.offset
              let fragment = write.data[data_start..data_start + fragment_len]
              let decision = draw_next(rng, 3)
              rng = decision.next
              if decision.value == 0 {
                image = overlay_bytes(image, position, fragment, fragment_len)?
                new_sectors += 1
              } else if decision.value == 1 {
                lost_sectors += 1
              } else {
                if fragment_len >= 2 {
                  let cut_draw = draw_next(rng, fragment_len - 1)
                  rng = cut_draw.next
                  let cut = 1 + cut_draw.value
                  image = overlay_bytes(image, position, fragment, cut)?
                  torn_sectors += 1
                } else {
                  lost_sectors += 1
                }
              }
              position = fragment_end
            }
          }
          FileResize(resize) => {
            let decision = draw_next(rng, 2)
            rng = decision.next
            if decision.value == 0 {
              image = resize_image(image, resize.size)?
              resizes_kept += 1
            } else {
              resizes_lost += 1
            }
          }
        }
      }
    }
    rebuilt[inode_key] = SimFile(durable: image, live: image, pending: [])
  }
  var referenced: Map[Bool] = {}
  for {key: _, value: inode} in names {
    referenced[f"{inode}"] = true
  }
  var reachable: Map[SimFile] = {}
  for {key: inode_key, value: file} in rebuilt {
    if inode_key in referenced {
      reachable[inode_key] = file
    }
  }
  let counts = RecoveryCounts(new_sectors: new_sectors, lost_sectors: lost_sectors, torn_sectors: torn_sectors, resize_kept: resizes_kept, resize_lost: resizes_lost, dir_kept: dir_ops_kept, dir_lost: dir_ops_lost, names: names.len(), files: reachable.len())
  let summary = f"new={counts.new_sectors},lost={counts.lost_sectors},torn={counts.torn_sectors},resize_kept={counts.resize_kept},resize_lost={counts.resize_lost},dir_kept={counts.dir_kept},dir_lost={counts.dir_lost},names={counts.names},files={counts.files}"
  var trace = sim.trace
  if !sim.crashed {
    trace = trace + [TraceEntry(step: sim.steps, operation: OpCrash, target: "", offset: 0, length: 0, outcome: OutcomeCrashExternal, detail: "simulated power loss")]
  }
  trace = trace + [TraceEntry(step: sim.steps, operation: OpRecover, target: "", offset: 0, length: 0, outcome: OutcomeOk, detail: summary, recovery: counts)]
  Ok({...sim, rng: rng, crashed: false, files: reachable, names: names, durable_names: names, dir_pending: {}, handles: {}, trace: trace})
}

proc op_open(store: Store, path: Path, options: OpenOptions) -> OpCall[Handle] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpOpen, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let target = norm_path(path)
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpOpen, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpOpen, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_open(begun.sim, path, options) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpOpen, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpOpen, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_close(store: Store, handle: Handle) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpClose, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpClose, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpClose, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpClose, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_close(begun.sim, id) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpClose, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpClose, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_identity(store: Store, handle: Handle) -> OpCall[FileIdentity] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpIdentity, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpIdentity, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpIdentity, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpIdentity, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_identity(begun.sim, id) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpIdentity, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpIdentity, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_size(store: Store, handle: Handle) -> OpCall[Int] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpSize, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpSize, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpSize, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpSize, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_size(begun.sim, id) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpSize, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpSize, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_read(store: Store, handle: Handle, offset: Int, length: Int) -> OpCall[Bytes] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpRead, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpRead, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpRead, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpRead, target, offset, length)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_read(begun.sim, id, offset, length) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpRead, target: target, offset: offset, length: length, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpRead, target, offset, length, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_write(store: Store, handle: Handle, offset: Int, data: Bytes) -> OpCall[Int] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpWrite, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpWrite, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpWrite, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpWrite, target, offset, data.len())
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_write(begun.sim, id, offset, data, begun.short_limit) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpWrite, target: target, offset: offset, length: data.len(), outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpWrite, target, offset, data.len(), error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_sync(store: Store, handle: Handle) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpSync, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpSync, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpSync, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpSync, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_sync(begun.sim, id) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpSync, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpSync, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_truncate(store: Store, handle: Handle, size: Int) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpTruncate, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpTruncate, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpTruncate, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpTruncate, target, 0, size)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_truncate(begun.sim, id, size) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpTruncate, target: target, offset: 0, length: size, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpTruncate, target, 0, size, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_lock(store: Store, handle: Handle, offset: Int, length: Int, mode: RangeMode) -> OpCall[Unit] {
  let operation = if mode == RangeUnlocked { OpUnlock } else { OpLock }
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: operation, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: operation, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: operation, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, operation, target, offset, length)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_lock(begun.sim, id, offset, length, mode) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: operation, target: target, offset: offset, length: length, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, operation, target, offset, length, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_blocked(store: Store, handle: Handle, offset: Int, length: Int, mode: RangeMode) -> OpCall[Bool] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpBlocked, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let id = match handle {
        HostHandle(_) => { return OpCall(store: store, result: Err(IoError.Unsupported(operation: OpBlocked, code: 0, message: "the simulator cannot operate on a host handle"))) }
        SimulatedHandle(id) => id
      }
      let target = f"handle {id}"
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpBlocked, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpBlocked, target, offset, length)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_blocked(begun.sim, id, offset, length, mode) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpBlocked, target: target, offset: offset, length: length, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpBlocked, target, offset, length, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_rename(store: Store, from: Path, to: Path, mode: RenameMode) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpRename, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let target = norm_path(from) + "->" + norm_path(to)
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpRename, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpRename, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_rename(begun.sim, from, to, mode) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpRename, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpRename, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_unlink(store: Store, path: Path) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpUnlink, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let target = norm_path(path)
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpUnlink, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpUnlink, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_unlink(begun.sim, path) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpUnlink, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpUnlink, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

proc op_sync_dir(store: Store, path: Path) -> OpCall[Unit] {
  match store {
    HostStore => OpCall(store: store, result: Err(IoError.Unsupported(operation: OpSyncDir, code: 0, message: "the simulator cannot operate on a host store")))
    SimulatedStore(sim) => {
      let target = norm_path(path)
      if sim.crashed {
        return OpCall(store: store, result: Err(IoError.Crashed(operation: OpSyncDir, code: 0, message: "the simulated filesystem is crashed; recover it first")))
      }
      let begun = begin_step(sim, OpSyncDir, target, 0, 0)
      let failure = begun.error
      if failure != null {
        return OpCall(store: SimulatedStore(begun.sim), result: Err(failure))
      }
      match core_sync_dir(begun.sim, path) {
        Ok(done) => {
          let entry = TraceEntry(step: begun.sim.steps, operation: OpSyncDir, target: target, offset: 0, length: 0, outcome: done.outcome, detail: done.detail)
          let final = finish_sim(done.sim, begun.crash_after, entry)
          OpCall(store: SimulatedStore(final), result: Ok(done.value))
        }
        Err(error) => {
          let final = fail_sim(begun.sim, begun.crash_after, OpSyncDir, target, 0, 0, error)
          OpCall(store: SimulatedStore(final), result: Err(error))
        }
      }
    }
  }
}

## Creates a simulator store with the given plan and an empty filesystem.
export proc new_store(plan: Plan) -> Store {
  var seed = plan.seed % 2147483648
  if seed < 0 { seed += 2147483648 }
  SimulatedStore(SimState(plan: plan, steps: 0, rng: seed, crashed: false, next_inode: 1, next_handle: 1, files: {}, names: {}, durable_names: {}, dir_pending: {}, handles: {}, trace: []))
}

## The simulator's implementation of the file operation interface.
export proc operations() -> Ops {
  Ops(open: op_open, close: op_close, identity: op_identity, size: op_size, read: op_read, write: op_write, sync: op_sync, truncate: op_truncate, lock: op_lock, blocked: op_blocked, rename: op_rename, unlink: op_unlink, sync_dir: op_sync_dir)
}

## Simulates an abrupt power loss now, or completes recovery after an injected crash, and returns the recovered store.
export proc crash(store: Store) -> Result[Store, IoError] {
  match store {
    HostStore => Err(IoError.Unsupported(operation: OpCrash, code: 0, message: "the simulator cannot crash a host store"))
    SimulatedStore(sim) => {
      let recovered = recover_sim(sim)?
      Ok(SimulatedStore(recovered))
    }
  }
}

## Returns the recorded operation, crash and recovery events in call order.
export proc trace(store: Store) -> List[TraceEntry] {
  match store {
    HostStore => {
      let none: List[TraceEntry] = []
      none
    }
    SimulatedStore(sim) => sim.trace
  }
}

## Formats trace entries as one deterministic tab-separated line each.
export pure trace_lines(entries: List[TraceEntry]) -> List[Str] {
  var lines: List[Str] = []
  for entry in entries {
    lines += [f"{entry.step}\t{op_name(entry.operation)}\t{entry.target}\t{outcome_name(entry.outcome)}\t{entry.offset}\t{entry.length}\t{entry.detail}"]
  }
  lines
}
