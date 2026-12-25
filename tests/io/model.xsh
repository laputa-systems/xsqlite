##! Tests for the deterministic fault-model filesystem: operation semantics, short writes, capacity, injected faults, crash before and after every boundary, clean and chaotic recovery, locks, identities, directories, determinism and trace recording.

use src.io.model as model

type Opened = {store: model.Store, handle: model.Handle}
type Written = {store: model.Store, count: Int}
type ReadBack = {store: model.Store, data: Bytes}
type PathData = {store: model.Store, data: Bytes}
enum TestKind { KindDevice, KindFull, KindWouldBlock, KindClosed, KindReadOnly, KindMissing, KindExists, KindInvalid, KindUnsupported, KindCrashed }

pure kind_of(error: model.IoError) -> TestKind {
  match error {
    model.IoError.Device {..} => KindDevice
    model.IoError.Full {..} => KindFull
    model.IoError.WouldBlock {..} => KindWouldBlock
    model.IoError.Closed {..} => KindClosed
    model.IoError.ReadOnly {..} => KindReadOnly
    model.IoError.NotFound {..} => KindMissing
    model.IoError.Exists {..} => KindExists
    model.IoError.Invalid {..} => KindInvalid
    model.IoError.Unsupported {..} => KindUnsupported
    model.IoError.Crashed {..} => KindCrashed
  }
}

pure code_of(error: model.IoError) -> Int {
  match error {
    model.IoError.Device {code, ..} => code
    model.IoError.Full {code, ..} => code
    model.IoError.WouldBlock {code, ..} => code
    model.IoError.Closed {code, ..} => code
    model.IoError.ReadOnly {code, ..} => code
    model.IoError.NotFound {code, ..} => code
    model.IoError.Exists {code, ..} => code
    model.IoError.Invalid {code, ..} => code
    model.IoError.Unsupported {code, ..} => code
    model.IoError.Crashed {code, ..} => code
  }
}

pure filled(byte: Int, count: Int) -> Result[Bytes, model.IoError] {
  let values = [byte for index in range(count)]
  match bytes.from_ints(values) {
    Ok(data) => Ok(data)
    Err(error) => Err(model.IoError.Invalid(operation: model.OpAllocate, code: 0, message: error.message))
  }
}

pure join_lines(lines: List[Str]) -> Str {
  var text = ""
  for line in lines {
    if text != "" { text = text + "\n" }
    text = text + line
  }
  text
}

pure any_line(lines: List[Str], needle: Str) -> Bool {
  for line in lines {
    if line.find(needle) != null { return true }
  }
  false
}

proc recovery_counts(store: model.Store) -> Result[model.RecoveryCounts, model.IoError] {
  var found = false
  var counts = model.RecoveryCounts(new_sectors: 0, lost_sectors: 0, torn_sectors: 0, resize_kept: 0, resize_lost: 0, dir_kept: 0, dir_lost: 0, names: 0, files: 0)
  for entry in model.trace(store) {
    if entry.operation == model.OpRecover {
      let maybe = entry.recovery
      if maybe != null {
        let rec = maybe
        counts = rec
        found = true
      }
    }
  }
  if !found {
    return Err(model.IoError.Invalid(operation: model.OpRecover, code: 0, message: "trace has no recover entry"))
  }
  Ok(counts)
}

pure classify_sector(data: Bytes, start: Int, old_byte: Int, new_byte: Int) -> Str {
  var saw_old = false
  var saw_new = false
  var new_phase = true
  for index in range(model.SECTOR_BYTES) {
    let value = data.byte_at(start + index) ?? -1
    if value == new_byte {
      if !new_phase { return "bad" }
      saw_new = true
    } else if value == old_byte {
      new_phase = false
      saw_old = true
    } else {
      return "bad"
    }
  }
  if saw_new and saw_old { return "torn" }
  if saw_new { return "new" }
  if saw_old { return "old" }
  "bad"
}

proc open_ok(io: model.Ops, store: model.Store, path: Path, options: model.OpenOptions) -> Result[Opened, model.IoError] {
  let call = io.open(store, path, options)
  let handle = call.result?
  Ok(Opened(store: call.store, handle: handle))
}

proc open_create(io: model.Ops, store: model.Store, path: Path) -> Result[Opened, model.IoError] {
  open_ok(io, store, path, model.OpenOptions(create: true))
}

proc write_ok(io: model.Ops, store: model.Store, handle: model.Handle, offset: Int, data: Bytes) -> Result[Written, model.IoError] {
  let call = io.write(store, handle, offset, data)
  let count = call.result?
  Ok(Written(store: call.store, count: count))
}

proc read_ok(io: model.Ops, store: model.Store, handle: model.Handle, offset: Int, length: Int) -> Result[ReadBack, model.IoError] {
  let call = io.read(store, handle, offset, length)
  let data = call.result?
  Ok(ReadBack(store: call.store, data: data))
}

proc sync_ok(io: model.Ops, store: model.Store, handle: model.Handle) -> Result[model.Store, model.IoError] {
  let call = io.sync(store, handle)
  let _ = call.result?
  Ok(call.store)
}

proc sync_dir_ok(io: model.Ops, store: model.Store, path: Path) -> Result[model.Store, model.IoError] {
  let call = io.sync_dir(store, path)
  let _ = call.result?
  Ok(call.store)
}

proc truncate_ok(io: model.Ops, store: model.Store, handle: model.Handle, size: Int) -> Result[model.Store, model.IoError] {
  let call = io.truncate(store, handle, size)
  let _ = call.result?
  Ok(call.store)
}

proc lock_ok(io: model.Ops, store: model.Store, handle: model.Handle, offset: Int, length: Int, mode: model.RangeMode) -> Result[model.Store, model.IoError] {
  let call = io.lock(store, handle, offset, length, mode)
  let _ = call.result?
  Ok(call.store)
}

proc close_ok(io: model.Ops, store: model.Store, handle: model.Handle) -> Result[model.Store, model.IoError] {
  let call = io.close(store, handle)
  let _ = call.result?
  Ok(call.store)
}

proc rename_ok(io: model.Ops, store: model.Store, from: Path, to: Path, mode: model.RenameMode) -> Result[model.Store, model.IoError] {
  let call = io.rename(store, from, to, mode)
  let _ = call.result?
  Ok(call.store)
}

proc unlink_ok(io: model.Ops, store: model.Store, path: Path) -> Result[model.Store, model.IoError] {
  let call = io.unlink(store, path)
  let _ = call.result?
  Ok(call.store)
}

proc read_path(io: model.Ops, store: model.Store, path: Path) -> Result[PathData, model.IoError] {
  let opened = open_ok(io, store, path, model.OpenOptions(writable: false))?
  let read = read_ok(io, opened.store, opened.handle, 0, 1048576)?
  let closed = close_ok(io, read.store, opened.handle)?
  Ok(PathData(store: closed, data: read.data))
}

test read_write_truncate_and_handle_lifecycle { |_|
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 1, chaos: false))
  let missing = io.open(store, p"db", model.OpenOptions())
  store = missing.store
  match missing.result {
    Ok(_) => assert false, "open without create refuses a missing file"
    Err(error) => {
      assert kind_of(error) == KindMissing, "missing open reports NotFound"
      assert code_of(error) == 0, "semantic errors carry code 0"
    }
  }
  let bad = io.open(store, p"db", model.OpenOptions(exclusive: true, create: false))
  store = bad.store
  match bad.result {
    Ok(_) => assert false, "exclusive without create is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "exclusive without create is Invalid"
  }
  let made = open_create(io, store, p"db")?
  store = made.store
  let handle = made.handle
  let id_call = io.identity(store, handle)
  store = id_call.store
  let identity = id_call.result?
  assert identity.dev == 1 and identity.ino == 1, "first created file has inode 1 on device 1"
  let size_call = io.size(store, handle)
  store = size_call.store
  assert size_call.result? == 0, "new file is empty"
  let exclusive = io.open(store, p"db", model.OpenOptions(create: true, exclusive: true))
  store = exclusive.store
  match exclusive.result {
    Ok(_) => assert false, "exclusive create refuses an existing file"
    Err(error) => assert kind_of(error) == KindExists, "exclusive create reports Exists"
  }
  let second = open_ok(io, store, p"db", model.OpenOptions())?
  store = second.store
  let second_id = io.identity(store, second.handle)
  store = second_id.store
  assert second_id.result?.ino == 1, "a second open reaches the same inode"

  let first_write = write_ok(io, store, handle, 0, bytes.from_text("hello"))?
  store = first_write.store
  assert first_write.count == 5, "full write reports every byte"
  let read = read_ok(io, store, handle, 0, 100)?
  store = read.store
  assert read.data.utf8()? == "hello", "read returns written bytes"

  let overwrite = write_ok(io, store, handle, 3, bytes.from_text("pXYZ"))?
  store = overwrite.store
  assert overwrite.count == 4, "overwrite count"
  let after_shorter = read_ok(io, store, handle, 0, 100)?
  store = after_shorter.store
  assert after_shorter.data.utf8()? == "helpXYZ", "overwrite inside size keeps the tail"

  let extend = write_ok(io, store, handle, 10, bytes.from_text("!"))?
  store = extend.store
  let extended = read_ok(io, store, handle, 0, 100)?
  store = extended.store
  assert extended.data.hex() == "68656c7058595a00000021", "write past end zero-fills the gap"
  let size_extended = io.size(store, handle)
  store = size_extended.store
  assert size_extended.result? == 11, "write past end extends the size"
  let zero_write = write_ok(io, store, handle, 20, bytes.from_text(""))?
  store = zero_write.store
  assert zero_write.count == 0, "zero-length write returns zero"
  let size_after_zero = io.size(store, handle)
  store = size_after_zero.store
  assert size_after_zero.result? == 11, "zero-length write does not extend"

  let tail = read_ok(io, store, handle, 3, 100)?
  store = tail.store
  assert tail.data.hex() == "7058595a00000021", "read returns a short tail"
  let past = read_ok(io, store, handle, 100, 5)?
  store = past.store
  assert past.data.len() == 0, "read past end is empty"
  let empty_read = read_ok(io, store, handle, 11, 0)?
  store = empty_read.store
  assert empty_read.data.len() == 0, "read at end with zero length is empty"
  let bad_read = io.read(store, handle, -1, 2)
  store = bad_read.store
  match bad_read.result {
    Ok(_) => assert false, "negative read offset is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "negative offset is Invalid"
  }
  let bad_length = io.read(store, handle, 0, -2)
  store = bad_length.store
  match bad_length.result {
    Ok(_) => assert false, "negative read length is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "negative length is Invalid"
  }

  store = truncate_ok(io, store, handle, 3)?
  let shrunk = read_ok(io, store, handle, 0, 100)?
  store = shrunk.store
  assert shrunk.data.utf8()? == "hel", "truncate shrinks"
  store = truncate_ok(io, store, handle, 6)?
  let grown = read_ok(io, store, handle, 0, 100)?
  store = grown.store
  assert grown.data.hex() == "68656c000000", "truncate extends with zeros"
  let bad_truncate = io.truncate(store, handle, -1)
  store = bad_truncate.store
  match bad_truncate.result {
    Ok(_) => assert false, "negative truncate is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "negative truncate is Invalid"
  }

  let read_only = open_ok(io, store, p"db", model.OpenOptions(writable: false))?
  store = read_only.store
  let ro_read = read_ok(io, store, read_only.handle, 0, 100)?
  store = ro_read.store
  assert ro_read.data.hex() == "68656c000000", "read-only handle reads"
  let ro_write = io.write(store, read_only.handle, 0, bytes.from_text("x"))
  store = ro_write.store
  match ro_write.result {
    Ok(_) => assert false, "read-only handle refuses writes"
    Err(error) => assert kind_of(error) == KindReadOnly, "read-only write reports ReadOnly"
  }
  let ro_truncate = io.truncate(store, read_only.handle, 1)
  store = ro_truncate.store
  match ro_truncate.result {
    Ok(_) => assert false, "read-only handle refuses truncate"
    Err(error) => assert kind_of(error) == KindReadOnly, "read-only truncate reports ReadOnly"
  }
  store = sync_ok(io, store, read_only.handle)?
  let size_after_ro = io.size(store, read_only.handle)
  store = size_after_ro.store
  assert size_after_ro.result? == 6, "refused read-only operations change nothing"

  let unknown = io.read(store, model.SimulatedHandle(999), 0, 1)
  store = unknown.store
  match unknown.result {
    Ok(_) => assert false, "unknown handle is refused"
    Err(error) => assert kind_of(error) == KindClosed, "unknown handle reports Closed"
  }
  store = close_ok(io, store, handle)?
  let closed_read = io.read(store, handle, 0, 1)
  store = closed_read.store
  match closed_read.result {
    Ok(_) => assert false, "closed handle refuses reads"
    Err(error) => assert kind_of(error) == KindClosed, "closed handle reports Closed"
  }
  let double_close = io.close(store, handle)
  store = double_close.store
  match double_close.result {
    Ok(_) => assert false, "double close is refused"
    Err(error) => assert kind_of(error) == KindClosed, "double close reports Closed"
  }
  let second_read = read_ok(io, store, second.handle, 0, 100)?
  store = second_read.store
  assert second_read.data.hex() == "68656c000000", "other handle keeps the file after close"
  store = close_ok(io, store, second.handle)?
  store = close_ok(io, store, read_only.handle)?

  let lines = model.trace_lines(model.trace(store))
  assert lines.len() > 20, "trace records every operation"
  assert any_line(lines, "open\tdb\tmissing"), "trace records the failed open"
  assert any_line(lines, "write\thandle 3\treadonly"), "trace records the read-only write failure"
  assert any_line(lines, "truncate\thandle 1\tok\t0\t6"), "trace records truncate size"
  for line in lines {
    let fields = line.split(separator: "\t")
    assert fields.len() == 7, "trace line has seven tab fields"
  }
}

test short_writes_capacity_and_full_disk { |_|
  let io = model.operations()
  let plan = model.Plan(seed: 2, capacity: 8, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultShort(3))])
  var store = model.new_store(plan)
  let opened = open_create(io, store, p"f")?
  store = opened.store
  let handle = opened.handle

  let first = io.write(store, handle, 0, bytes.from_text("abcdef"))
  store = first.store
  assert first.result? == 3, "injected short write accepts three bytes"
  let after_first = read_ok(io, store, handle, 0, 100)?
  store = after_first.store
  assert after_first.data.utf8()? == "abc", "short write stores only the accepted prefix"
  let short_trace = join_lines(model.trace_lines(model.trace(store)))
  assert short_trace.find("short") != null, "trace records the short write"

  let second = write_ok(io, store, handle, 3, bytes.from_text("def"))?
  store = second.store
  assert second.count == 3, "retry writes the remainder"
  let complete = read_ok(io, store, handle, 0, 100)?
  store = complete.store
  assert complete.data.utf8()? == "abcdef", "retried write completes the file"

  let zero_plan = model.Plan(seed: 2, capacity: 8, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultShort(0))])
  var zero_store = model.new_store(zero_plan)
  let zero_open = open_create(io, zero_store, p"z")?
  zero_store = zero_open.store
  let zero_write = io.write(zero_store, zero_open.handle, 0, bytes.from_text("XY"))
  zero_store = zero_write.store
  assert zero_write.result? == 0, "short write zero accepts nothing"
  let zero_read = read_ok(io, zero_store, zero_open.handle, 0, 10)?
  zero_store = zero_read.store
  assert zero_read.data.len() == 0, "zero short write changes nothing"
  let zero_retry = write_ok(io, zero_store, zero_open.handle, 0, bytes.from_text("XY"))?
  zero_store = zero_retry.store
  assert zero_retry.count == 2, "retry after zero short write succeeds"

  let overwrite = write_ok(io, store, handle, 0, bytes.from_text("XY"))?
  store = overwrite.store
  assert overwrite.count == 2, "overwrite inside capacity and size succeeds"

  let fill = io.write(store, handle, 6, bytes.from_text("ghij"))
  store = fill.store
  assert fill.result? == 2, "write stops at capacity with a short prefix"
  let full_read = read_ok(io, store, handle, 0, 100)?
  store = full_read.store
  assert full_read.data.utf8()? == "XYcdefgh", "capacity keeps the fitting bytes"

  let full = io.write(store, handle, 8, bytes.from_text("ij"))
  store = full.store
  match full.result {
    Ok(_) => assert false, "write with no capacity is refused"
    Err(error) => {
      assert kind_of(error) == KindFull, "no capacity reports Full"
      assert code_of(error) == 28, "Full carries ENOSPC code 28"
    }
  }
  let size_full = io.size(store, handle)
  store = size_full.store
  assert size_full.result? == 8, "refused full write leaves size"

  let overwrite_full = write_ok(io, store, handle, 0, bytes.from_text("Z"))?
  store = overwrite_full.store
  assert overwrite_full.count == 1, "overwrite needs no extra capacity"

  let over_truncate = io.truncate(store, handle, 9)
  store = over_truncate.store
  match over_truncate.result {
    Ok(_) => assert false, "truncate past capacity is refused"
    Err(error) => assert kind_of(error) == KindFull, "truncate past capacity reports Full"
  }
  let size_unchanged = io.size(store, handle)
  store = size_unchanged.store
  assert size_unchanged.result? == 8, "refused truncate leaves size"

  store = truncate_ok(io, store, handle, 4)?
  let refill = write_ok(io, store, handle, 4, bytes.from_text("wxyz"))?
  store = refill.store
  assert refill.count == 4, "freed capacity is reusable"
  let other = open_create(io, store, p"g")?
  store = other.store
  let other_full = io.write(store, other.handle, 0, bytes.from_text("!"))
  store = other_full.store
  match other_full.result {
    Ok(_) => assert false, "capacity is shared across inodes"
    Err(error) => assert kind_of(error) == KindFull, "shared capacity reports Full"
  }
  store = truncate_ok(io, store, handle, 7)?
  let other_ok = write_ok(io, store, other.handle, 0, bytes.from_text("!"))?
  store = other_ok.store
  assert other_ok.count == 1, "shrinking one file frees capacity for another"

  let generous_plan = model.Plan(seed: 2, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultShort(10))])
  var generous_store = model.new_store(generous_plan)
  let generous_open = open_create(io, generous_store, p"g2")?
  generous_store = generous_open.store
  let generous = io.write(generous_store, generous_open.handle, 0, bytes.from_text("abc"))
  generous_store = generous.store
  assert generous.result? == 3, "short-write limit above request writes all bytes"
}

test injected_eio_and_full_are_precise_and_recoverable { |_|
  let io = model.operations()

  var open_store = model.new_store(model.Plan(seed: 10, chaos: false, injections: [model.Injection(step: 1, fault: model.FaultEio)]))
  let failed_open = io.open(open_store, p"e", model.OpenOptions(create: true))
  open_store = failed_open.store
  match failed_open.result {
    Ok(_) => assert false, "EIO fails open"
    Err(error) => {
      assert kind_of(error) == KindDevice, "EIO reports Device"
      assert code_of(error) == 5, "EIO carries code 5"
    }
  }
  assert any_line(model.trace_lines(model.trace(open_store)), "open\te\teio"), "trace records injected EIO"
  let retry_open = open_create(io, open_store, p"e")?
  open_store = retry_open.store
  let failed_open_full = io.open(model.new_store(model.Plan(seed: 10, chaos: false, injections: [model.Injection(step: 1, fault: model.FaultFull)])), p"x", model.OpenOptions(create: true))
  match failed_open_full.result {
    Ok(_) => assert false, "ENOSPC fails open"
    Err(error) => {
      assert kind_of(error) == KindFull, "ENOSPC reports Full"
      assert code_of(error) == 28, "ENOSPC carries code 28"
    }
  }

  var write_store = model.new_store(model.Plan(seed: 10, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultEio), model.Injection(step: 4, fault: model.FaultFull)]))
  let write_open = open_create(io, write_store, p"w")?
  write_store = write_open.store
  let eio_write = io.write(write_store, write_open.handle, 0, bytes.from_text("abc"))
  write_store = eio_write.store
  match eio_write.result {
    Ok(_) => assert false, "EIO fails write"
    Err(error) => assert kind_of(error) == KindDevice and code_of(error) == 5, "write EIO is Device code 5"
  }
  let good_write = write_ok(io, write_store, write_open.handle, 0, bytes.from_text("abc"))?
  write_store = good_write.store
  let full_write = io.write(write_store, write_open.handle, 0, bytes.from_text("Z"))
  write_store = full_write.store
  match full_write.result {
    Ok(_) => assert false, "Full fails write"
    Err(error) => assert kind_of(error) == KindFull and code_of(error) == 28, "write ENOSPC is Full code 28"
  }
  let content = read_ok(io, write_store, write_open.handle, 0, 10)?
  write_store = content.store
  assert content.data.utf8()? == "abc", "failed writes leave content intact"

  var identity_store = model.new_store(model.Plan(seed: 10, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultEio)]))
  let identity_open = open_create(io, identity_store, p"id")?
  identity_store = identity_open.store
  let identity_fail = io.identity(identity_store, identity_open.handle)
  identity_store = identity_fail.store
  match identity_fail.result {
    Ok(_) => assert false, "EIO fails identity"
    Err(error) => assert kind_of(error) == KindDevice and code_of(error) == 5, "identity EIO is Device code 5"
  }
  let identity_retry = io.identity(identity_store, identity_open.handle)
  identity_store = identity_retry.store
  assert identity_retry.result?.ino == 1, "identity retry succeeds"

  var mixed_store = model.new_store(model.Plan(seed: 10, chaos: false, injections: [
    model.Injection(step: 3, fault: model.FaultFull),
    model.Injection(step: 5, fault: model.FaultEio),
    model.Injection(step: 7, fault: model.FaultFull),
    model.Injection(step: 8, fault: model.FaultEio),
    model.Injection(step: 10, fault: model.FaultFull),
  ]))
  let mixed_open = open_create(io, mixed_store, p"m")?
  mixed_store = mixed_open.store
  let mixed_write = write_ok(io, mixed_store, mixed_open.handle, 0, bytes.from_text("hello"))?
  mixed_store = mixed_write.store
  let full_read = io.read(mixed_store, mixed_open.handle, 0, 10)
  mixed_store = full_read.store
  match full_read.result {
    Ok(_) => assert false, "Full fails read"
    Err(error) => assert kind_of(error) == KindFull, "read ENOSPC reports Full"
  }
  let read_ok_call = read_ok(io, mixed_store, mixed_open.handle, 0, 10)?
  mixed_store = read_ok_call.store
  assert read_ok_call.data.utf8()? == "hello", "retry read succeeds"
  let eio_sync = io.sync(mixed_store, mixed_open.handle)
  mixed_store = eio_sync.store
  match eio_sync.result {
    Ok(_) => assert false, "EIO fails sync"
    Err(error) => assert kind_of(error) == KindDevice and code_of(error) == 5, "sync EIO is Device code 5"
  }
  mixed_store = sync_ok(io, mixed_store, mixed_open.handle)?
  let full_truncate = io.truncate(mixed_store, mixed_open.handle, 2)
  mixed_store = full_truncate.store
  match full_truncate.result {
    Ok(_) => assert false, "Full fails truncate"
    Err(error) => assert kind_of(error) == KindFull, "truncate ENOSPC reports Full"
  }
  let eio_size = io.size(mixed_store, mixed_open.handle)
  mixed_store = eio_size.store
  match eio_size.result {
    Ok(_) => assert false, "EIO fails size"
    Err(error) => assert kind_of(error) == KindDevice, "size EIO reports Device"
  }
  let size_call = io.size(mixed_store, mixed_open.handle)
  mixed_store = size_call.store
  assert size_call.result? == 5, "size retry reports unchanged size"
  let full_close = io.close(mixed_store, mixed_open.handle)
  mixed_store = full_close.store
  match full_close.result {
    Ok(_) => assert false, "Full fails close"
    Err(error) => assert kind_of(error) == KindFull, "close ENOSPC reports Full"
  }
  let still_open = read_ok(io, mixed_store, mixed_open.handle, 0, 10)?
  mixed_store = still_open.store
  assert still_open.data.utf8()? == "hello", "failed close keeps handle open"
  mixed_store = close_ok(io, mixed_store, mixed_open.handle)?
  let mixed_lines = model.trace_lines(model.trace(mixed_store))
  assert any_line(mixed_lines, "read\thandle 1\tfull"), "trace records read Full"
  assert any_line(mixed_lines, "sync\thandle 1\teio"), "trace records sync EIO"
  assert any_line(mixed_lines, "truncate\thandle 1\tfull"), "trace records truncate Full"
  assert any_line(mixed_lines, "size\thandle 1\teio"), "trace records size EIO"
  assert any_line(mixed_lines, "close\thandle 1\tfull"), "trace records close Full"

  var path_store = model.new_store(model.Plan(seed: 10, chaos: false, injections: [
    model.Injection(step: 4, fault: model.FaultEio),
    model.Injection(step: 6, fault: model.FaultFull),
    model.Injection(step: 8, fault: model.FaultEio),
    model.Injection(step: 10, fault: model.FaultFull),
    model.Injection(step: 12, fault: model.FaultEio),
    model.Injection(step: 14, fault: model.FaultFull),
  ]))
  let path_open = open_create(io, path_store, p"a")?
  path_store = path_open.store
  let path_write = write_ok(io, path_store, path_open.handle, 0, bytes.from_text("data"))?
  path_store = path_write.store
  path_store = sync_dir_ok(io, path_store, p".")?
  let eio_lock = io.lock(path_store, path_open.handle, 0, 10, model.RangeShared)
  path_store = eio_lock.store
  match eio_lock.result {
    Ok(_) => assert false, "EIO fails lock"
    Err(error) => assert kind_of(error) == KindDevice and code_of(error) == 5, "lock EIO is Device code 5"
  }
  path_store = lock_ok(io, path_store, path_open.handle, 0, 10, model.RangeShared)?
  let full_blocked = io.blocked(path_store, path_open.handle, 0, 10, model.RangeExclusive)
  path_store = full_blocked.store
  match full_blocked.result {
    Ok(_) => assert false, "Full fails blocked probe"
    Err(error) => assert kind_of(error) == KindFull and code_of(error) == 28, "blocked ENOSPC is Full code 28"
  }
  let blocked_ok = io.blocked(path_store, path_open.handle, 0, 10, model.RangeExclusive)
  path_store = blocked_ok.store
  assert blocked_ok.result? == false, "own lock does not block the same handle"
  let eio_unlock = io.lock(path_store, path_open.handle, 0, 10, model.RangeUnlocked)
  path_store = eio_unlock.store
  match eio_unlock.result {
    Ok(_) => assert false, "EIO fails unlock"
    Err(error) => assert kind_of(error) == KindDevice, "unlock EIO reports Device"
  }
  path_store = lock_ok(io, path_store, path_open.handle, 0, 10, model.RangeUnlocked)?
  let full_rename = io.rename(path_store, p"a", p"b", model.RenameNoReplace)
  path_store = full_rename.store
  match full_rename.result {
    Ok(_) => assert false, "Full fails rename"
    Err(error) => assert kind_of(error) == KindFull, "rename ENOSPC reports Full"
  }
  path_store = rename_ok(io, path_store, p"a", p"b", model.RenameNoReplace)?
  let eio_unlink = io.unlink(path_store, p"b")
  path_store = eio_unlink.store
  match eio_unlink.result {
    Ok(_) => assert false, "EIO fails unlink"
    Err(error) => assert kind_of(error) == KindDevice, "unlink EIO reports Device"
  }
  path_store = unlink_ok(io, path_store, p"b")?
  let full_sync_dir = io.sync_dir(path_store, p".")
  path_store = full_sync_dir.store
  match full_sync_dir.result {
    Ok(_) => assert false, "Full fails sync_dir"
    Err(error) => assert kind_of(error) == KindFull, "sync_dir ENOSPC reports Full"
  }
  path_store = sync_dir_ok(io, path_store, p".")?
  let path_lines = model.trace_lines(model.trace(path_store))
  assert any_line(path_lines, "lock\thandle 1\teio"), "trace records lock EIO"
  assert any_line(path_lines, "blocked\thandle 1\tfull"), "trace records blocked Full"
  assert any_line(path_lines, "unlock\thandle 1\teio"), "trace records unlock EIO"
  assert any_line(path_lines, "rename\ta->b\tfull"), "trace records rename Full"
  assert any_line(path_lines, "unlink\tb\teio"), "trace records unlink EIO"
  assert any_line(path_lines, "sync_dir\t.\tfull"), "trace records sync_dir Full"
}

test crash_before_and_after_path_boundaries { |_|
  let io = model.operations()
  for k in [5, 6, 7, 8] {
    for before in [true, false] {
      let fault = if before { model.FaultCrashBefore } else { model.FaultCrashAfter }
      let plan = model.Plan(seed: 17, chaos: false, injections: [model.Injection(step: k, fault: fault)])
      var store = model.new_store(plan)
      let opened = open_create(io, store, p"f")?
      store = opened.store
      store = sync_dir_ok(io, store, p".")?
      store = write_ok(io, store, opened.handle, 0, bytes.from_text("DATA"))?.store
      store = sync_ok(io, store, opened.handle)?

      let rename_call = io.rename(store, p"f", p"g", model.RenameNoReplace)
      store = rename_call.store
      let rename_ok = if k > 5 { true } else if k == 5 and !before { true } else { false }
      if rename_ok {
        assert rename_call.result is Ok(_), f"rename succeeds at k={k} before={before}"
      } else {
        match rename_call.result {
          Ok(_) => assert false, "rename must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "rename failure is Crashed"
        }
      }
      let dir_sync_call = io.sync_dir(store, p".")
      store = dir_sync_call.store
      let dir_sync_ok = if k > 6 { true } else if k == 6 and !before { true } else { false }
      if dir_sync_ok {
        assert dir_sync_call.result is Ok(_), f"sync_dir succeeds at k={k} before={before}"
      } else {
        match dir_sync_call.result {
          Ok(_) => assert false, "sync_dir must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "sync_dir failure is Crashed"
        }
      }
      let unlink_call = io.unlink(store, p"g")
      store = unlink_call.store
      let unlink_ok = if k > 7 { true } else if k == 7 and !before { true } else { false }
      if unlink_ok {
        assert unlink_call.result is Ok(_), f"unlink succeeds at k={k} before={before}"
      } else {
        match unlink_call.result {
          Ok(_) => assert false, "unlink must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "unlink failure is Crashed"
        }
      }
      let last_sync_call = io.sync_dir(store, p".")
      store = last_sync_call.store
      let last_sync_ok = if k == 8 and !before { true } else { false }
      if last_sync_ok {
        assert last_sync_call.result is Ok(_), "final sync_dir succeeds after crash at step 8"
      } else {
        match last_sync_call.result {
          Ok(_) => assert false, "final sync_dir must fail"
          Err(error) => assert kind_of(error) == KindCrashed, "final sync_dir failure is Crashed"
        }
      }

      let recovered = model.crash(store)?
      let rename_durable = k > 6 or (k == 6 and !before)
      let unlink_durable = k == 8 and !before
      let f_exists = io.open(recovered, p"f", model.OpenOptions())
      let g_exists = io.open(recovered, p"g", model.OpenOptions())
      let expected_f = !rename_durable
      let expected_g = rename_durable and !unlink_durable
      assert (f_exists.result is Ok(_)) == expected_f, f"f existence at k={k} before={before}"
      assert (g_exists.result is Ok(_)) == expected_g, f"g existence at k={k} before={before}"
      if expected_f {
        let read = read_path(io, recovered, p"f")?
        assert read.data.utf8()? == "DATA", "f keeps synced content"
      }
      if expected_g {
        let read = read_path(io, recovered, p"g")?
        assert read.data.utf8()? == "DATA", "g keeps synced content"
      }
    }
  }
}

test crash_before_and_after_every_step { |_|
  let io = model.operations()
  for k in range(1, 8) {
    for before in [true, false] {
      let fault = if before { model.FaultCrashBefore } else { model.FaultCrashAfter }
      let plan = model.Plan(seed: 11, chaos: false, injections: [model.Injection(step: k, fault: fault)])
      var store = model.new_store(plan)
      var handle: model.Handle = model.SimulatedHandle(7)

      let open_call = io.open(store, p"f", model.OpenOptions(create: true))
      store = open_call.store
      let open_ok = if k == 1 and before { false } else { true }
      if open_ok {
        assert open_call.result is Ok(_), f"open succeeds before crash at k={k}"
        handle = open_call.result?
      } else {
        match open_call.result {
          Ok(_) => assert false, "open must fail on crash before"
          Err(error) => assert kind_of(error) == KindCrashed, "crash before returns Crashed"
        }
      }

      let sync_dir_call = io.sync_dir(store, p".")
      store = sync_dir_call.store
      let sync_dir_ok = if k > 2 { true } else if k == 2 and !before { true } else { false }
      if sync_dir_ok {
        assert sync_dir_call.result is Ok(_), f"sync_dir succeeds at k={k} before={before}"
      } else {
        match sync_dir_call.result {
          Ok(_) => assert false, "sync_dir must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "sync_dir failure is Crashed"
        }
      }

      let write_call = io.write(store, handle, 0, bytes.from_text("DATA"))
      store = write_call.store
      let write_ok = if k > 3 { true } else if k == 3 and !before { true } else { false }
      if write_ok {
        assert write_call.result is Ok(_), f"write succeeds at k={k} before={before}"
        assert write_call.result? == 4, "write writes four bytes"
      } else {
        match write_call.result {
          Ok(_) => assert false, "write must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "write failure is Crashed"
        }
      }

      let sync_call = io.sync(store, handle)
      store = sync_call.store
      let sync_ok = if k > 4 { true } else if k == 4 and !before { true } else { false }
      if sync_ok {
        assert sync_call.result is Ok(_), f"sync succeeds at k={k} before={before}"
      } else {
        match sync_call.result {
          Ok(_) => assert false, "sync must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "sync failure is Crashed"
        }
      }

      let truncate_call = io.truncate(store, handle, 2)
      store = truncate_call.store
      let truncate_ok = if k > 5 { true } else if k == 5 and !before { true } else { false }
      if truncate_ok {
        assert truncate_call.result is Ok(_), f"truncate succeeds at k={k} before={before}"
      } else {
        match truncate_call.result {
          Ok(_) => assert false, "truncate must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "truncate failure is Crashed"
        }
      }

      let second_sync = io.sync(store, handle)
      store = second_sync.store
      let second_sync_ok = if k > 6 { true } else if k == 6 and !before { true } else { false }
      if second_sync_ok {
        assert second_sync.result is Ok(_), f"second sync succeeds at k={k} before={before}"
      } else {
        match second_sync.result {
          Ok(_) => assert false, "second sync must fail after crash"
          Err(error) => assert kind_of(error) == KindCrashed, "second sync failure is Crashed"
        }
      }

      let close_call = io.close(store, handle)
      store = close_call.store
      let close_ok = if k > 7 { true } else if k == 7 and !before { true } else { false }
      if close_ok {
        assert close_call.result is Ok(_), f"close succeeds at k={k} before={before}"
      } else {
        match close_call.result {
          Ok(_) => assert false, "close must fail before crash"
          Err(error) => assert kind_of(error) == KindCrashed, "close failure is Crashed"
        }
      }

      let pre_lines = model.trace_lines(model.trace(store))
      if before {
        assert any_line(pre_lines, "\tcrash_before\t"), f"trace records crash before step {k}"
      } else {
        assert any_line(pre_lines, f"{k}\tcrash\t"), f"trace records crash after step {k}"
      }

      let recovered = model.crash(store)?
      let post_lines = model.trace_lines(model.trace(recovered))
      assert post_lines.len() > pre_lines.len(), "recovery appends trace"
      assert post_lines[post_lines.len() - 1].starts_with(f"{k}\trecover\t"), "recovery keeps the step count"

      let expected_exists = if k >= 3 { true } else if k == 2 and !before { true } else { false }
      let expected_content = if k > 6 or (k == 6 and !before) { "DA" } else if k > 4 or (k == 4 and !before) { "DATA" } else { "" }
      if expected_exists {
        let read = read_path(io, recovered, p"f")?
        assert read.data.utf8()? == expected_content, f"recovered content at k={k} before={before}"
      } else {
        let absent = io.open(recovered, p"f", model.OpenOptions())
        match absent.result {
          Ok(_) => assert false, f"path must be absent at k={k} before={before}"
          Err(error) => assert kind_of(error) == KindMissing, "lost creation reports missing"
        }
      }
      let stale = io.read(recovered, handle, 0, 1)
      match stale.result {
        Ok(_) => assert false, "crash closes every handle"
        Err(error) => assert kind_of(error) == KindClosed, "stale handle after crash is Closed"
      }
    }
  }
}

test crash_clean_volatile_vs_durable { |_|
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 3, chaos: false))
  let opened = open_create(io, store, p"db")?
  store = opened.store
  let handle = opened.handle
  store = sync_dir_ok(io, store, p".")?
  let old = write_ok(io, store, handle, 0, bytes.from_text("old"))?
  store = old.store
  store = sync_ok(io, store, handle)?
  let fresh = write_ok(io, store, handle, 0, bytes.from_text("new"))?
  store = fresh.store
  let live = read_ok(io, store, handle, 0, 10)?
  store = live.store
  assert live.data.utf8()? == "new", "live image shows the unsynced write"

  let first_crash = model.crash(store)?
  let stale = io.read(first_crash, handle, 0, 1)
  match stale.result {
    Ok(_) => assert false, "crash closes open handles"
    Err(error) => assert kind_of(error) == KindClosed, "old handle is Closed after crash"
  }
  let durable_read = read_path(io, first_crash, p"db")?
  assert durable_read.data.utf8()? == "old", "unsynced write is lost on clean crash"

  var trunc_store = durable_read.store
  let reopen = open_ok(io, trunc_store, p"db", model.OpenOptions())?
  trunc_store = reopen.store
  trunc_store = truncate_ok(io, trunc_store, reopen.handle, 1)?
  let live_trunc = read_ok(io, trunc_store, reopen.handle, 0, 10)?
  trunc_store = live_trunc.store
  assert live_trunc.data.utf8()? == "o", "live image shows the unsynced truncate"
  let trunc_crash = model.crash(trunc_store)?
  let after_trunc = read_path(io, trunc_crash, p"db")?
  assert after_trunc.data.utf8()? == "old", "unsynced truncate is lost on clean crash"

  let timed_reopen = open_ok(io, after_trunc.store, p"db", model.OpenOptions())?
  var sync_store = truncate_ok(io, timed_reopen.store, timed_reopen.handle, 1)?
  sync_store = sync_ok(io, sync_store, timed_reopen.handle)?
  let sync_crash = model.crash(sync_store)?
  let after_sync = read_path(io, sync_crash, p"db")?
  assert after_sync.data.utf8()? == "o", "synced truncate survives"

  let again = model.crash(sync_crash)?
  let twice = read_path(io, again, p"db")?
  assert twice.data.utf8()? == "o", "crash recovery is idempotent"
  let again_counts = recovery_counts(again)?
  assert again_counts.new_sectors == 0 and again_counts.lost_sectors == 0 and again_counts.torn_sectors == 0, "second recovery has no pending work"
  assert again_counts.names == 1 and again_counts.files == 1, "second recovery keeps durable state"

  var create_store = model.new_store(model.Plan(seed: 4, chaos: false))
  let created = open_create(io, create_store, p"fresh")?
  create_store = created.store
  let created_write = write_ok(io, create_store, created.handle, 0, bytes.from_text("data"))?
  create_store = created_write.store
  create_store = sync_ok(io, create_store, created.handle)?
  let create_crash = model.crash(create_store)?
  let lost_name = io.open(create_crash, p"fresh", model.OpenOptions())
  match lost_name.result {
    Ok(_) => assert false, "unsynced directory entry is lost"
    Err(error) => assert kind_of(error) == KindMissing, "lost creation reports missing"
  }

  var unlink_store = model.new_store(model.Plan(seed: 5, chaos: false))
  let u_open = open_create(io, unlink_store, p"u")?
  unlink_store = u_open.store
  unlink_store = sync_dir_ok(io, unlink_store, p".")?
  let u_write = write_ok(io, unlink_store, u_open.handle, 0, bytes.from_text("KEEP"))?
  unlink_store = u_write.store
  unlink_store = sync_ok(io, unlink_store, u_open.handle)?
  unlink_store = unlink_ok(io, unlink_store, p"u")?
  let gone_live = io.open(unlink_store, p"u", model.OpenOptions())
  match gone_live.result {
    Ok(_) => assert false, "unlink removes the live name"
    Err(error) => assert kind_of(error) == KindMissing, "live unlink is visible immediately"
  }
  let unlink_crash = model.crash(unlink_store)?
  let resurrected = read_path(io, unlink_crash, p"u")?
  assert resurrected.data.utf8()? == "KEEP", "unsynced unlink is lost on clean crash"

  var gone_store = resurrected.store
  gone_store = unlink_ok(io, gone_store, p"u")?
  gone_store = sync_dir_ok(io, gone_store, p".")?
  let gone_crash = model.crash(gone_store)?
  let gone_after = io.open(gone_crash, p"u", model.OpenOptions())
  match gone_after.result {
    Ok(_) => assert false, "synced unlink is durable"
    Err(error) => assert kind_of(error) == KindMissing, "durable unlink reports missing"
  }

  var rename_store = model.new_store(model.Plan(seed: 6, chaos: false))
  let ra = open_create(io, rename_store, p"a")?
  rename_store = ra.store
  let wa = write_ok(io, rename_store, ra.handle, 0, bytes.from_text("A"))?
  rename_store = wa.store
  rename_store = sync_ok(io, rename_store, ra.handle)?
  let rb = open_create(io, rename_store, p"b")?
  rename_store = rb.store
  let wb = write_ok(io, rename_store, rb.handle, 0, bytes.from_text("B"))?
  rename_store = wb.store
  rename_store = sync_ok(io, rename_store, rb.handle)?
  rename_store = sync_dir_ok(io, rename_store, p".")?
  let no_replace = io.rename(rename_store, p"a", p"b", model.RenameNoReplace)
  rename_store = no_replace.store
  match no_replace.result {
    Ok(_) => assert false, "rename without replace refuses an existing destination"
    Err(error) => assert kind_of(error) == KindExists, "rename refusal reports Exists"
  }
  rename_store = rename_ok(io, rename_store, p"a", p"c", model.RenameNoReplace)?
  let live_c = read_path(io, rename_store, p"c")?
  assert live_c.data.utf8()? == "A", "live rename moves the name"
  let rename_crash = model.crash(rename_store)?
  let old_a = read_path(io, rename_crash, p"a")?
  assert old_a.data.utf8()? == "A", "unsynced rename keeps the old name after crash"
  let old_c = io.open(old_a.store, p"c", model.OpenOptions())
  match old_c.result {
    Ok(_) => assert false, "unsynced rename is lost on clean crash"
    Err(error) => assert kind_of(error) == KindMissing, "lost rename leaves destination absent"
  }
  var rename_sync_store = rename_ok(io, old_a.store, p"a", p"c", model.RenameNoReplace)?
  rename_sync_store = sync_dir_ok(io, rename_sync_store, p".")?
  let rename_sync_crash = model.crash(rename_sync_store)?
  let synced_c = read_path(io, rename_sync_crash, p"c")?
  assert synced_c.data.utf8()? == "A", "synced rename survives"
  let gone_a = io.open(synced_c.store, p"a", model.OpenOptions())
  match gone_a.result {
    Ok(_) => assert false, "synced rename removes the old name"
    Err(error) => assert kind_of(error) == KindMissing, "synced rename old name is missing"
  }

  var replace_store = model.new_store(model.Plan(seed: 7, chaos: false))
  let pr_a = open_create(io, replace_store, p"a")?
  replace_store = pr_a.store
  replace_store = write_ok(io, replace_store, pr_a.handle, 0, bytes.from_text("A"))?.store
  replace_store = sync_ok(io, replace_store, pr_a.handle)?
  let pr_b = open_create(io, replace_store, p"b")?
  replace_store = pr_b.store
  replace_store = write_ok(io, replace_store, pr_b.handle, 0, bytes.from_text("B"))?.store
  replace_store = sync_ok(io, replace_store, pr_b.handle)?
  replace_store = sync_dir_ok(io, replace_store, p".")?
  replace_store = rename_ok(io, replace_store, p"a", p"b", model.RenameReplace)?
  let replaced_live = read_path(io, replace_store, p"b")?
  assert replaced_live.data.utf8()? == "A", "replace rename changes the live destination"
  let replace_crash = model.crash(replace_store)?
  let old_ra = read_path(io, replace_crash, p"a")?
  assert old_ra.data.utf8()? == "A", "unsynced replace rename keeps source"
  let old_rb = read_path(io, old_ra.store, p"b")?
  assert old_rb.data.utf8()? == "B", "unsynced replace rename keeps old destination"
  var replace_sync = rename_ok(io, old_rb.store, p"a", p"b", model.RenameReplace)?
  replace_sync = sync_dir_ok(io, replace_sync, p".")?
  let replace_sync_crash = model.crash(replace_sync)?
  let synced_b = read_path(io, replace_sync_crash, p"b")?
  assert synced_b.data.utf8()? == "A", "synced replace rename survives"
  let gone_src = io.open(synced_b.store, p"a", model.OpenOptions())
  match gone_src.result {
    Ok(_) => assert false, "synced replace rename removes source"
    Err(error) => assert kind_of(error) == KindMissing, "synced replace source is missing"
  }

  var cross_store = model.new_store(model.Plan(seed: 8, chaos: false))
  let cx = open_create(io, cross_store, p"sub/x")?
  cross_store = cx.store
  cross_store = sync_dir_ok(io, cross_store, p"sub")?
  cross_store = write_ok(io, cross_store, cx.handle, 0, bytes.from_text("X"))?.store
  cross_store = sync_ok(io, cross_store, cx.handle)?
  let cy = open_create(io, cross_store, p"other/y")?
  cross_store = cy.store
  cross_store = sync_dir_ok(io, cross_store, p"other")?
  cross_store = write_ok(io, cross_store, cy.handle, 0, bytes.from_text("Y"))?.store
  cross_store = sync_ok(io, cross_store, cy.handle)?
  cross_store = rename_ok(io, cross_store, p"sub/x", p"other/z", model.RenameNoReplace)?
  let z_live = read_path(io, cross_store, p"other/z")?
  assert z_live.data.utf8()? == "X", "cross-directory rename moves live content"
  cross_store = sync_dir_ok(io, z_live.store, p"sub")?
  let half_crash = model.crash(cross_store)?
  let half_x = io.open(half_crash, p"sub/x", model.OpenOptions())
  match half_x.result {
    Ok(_) => assert false, "synced source half removes sub/x"
    Err(error) => assert kind_of(error) == KindMissing, "source half removed in crash"
  }
  let half_z = io.open(half_crash, p"other/z", model.OpenOptions())
  match half_z.result {
    Ok(_) => assert false, "unsynced destination half is lost"
    Err(error) => assert kind_of(error) == KindMissing, "destination half lost in crash"
  }
  let y_alive = read_path(io, half_crash, p"other/y")?
  assert y_alive.data.utf8()? == "Y", "unrelated durable file survives cross-directory crash"

  var alias_store = model.new_store(model.Plan(seed: 9, chaos: false))
  let az = open_create(io, alias_store, p"sub/z")?
  alias_store = az.store
  alias_store = sync_dir_ok(io, alias_store, p"sub")?
  alias_store = write_ok(io, alias_store, az.handle, 0, bytes.from_text("Z"))?.store
  alias_store = sync_ok(io, alias_store, az.handle)?
  alias_store = rename_ok(io, alias_store, p"sub/z", p"other/q", model.RenameNoReplace)?
  alias_store = sync_dir_ok(io, alias_store, p"other")?
  let alias_crash = model.crash(alias_store)?
  let source_alias = read_path(io, alias_crash, p"sub/z")?
  assert source_alias.data.utf8()? == "Z", "destination half sync keeps the source name as a durable alias"
  let dest_alias = read_path(io, source_alias.store, p"other/q")?
  assert dest_alias.data.utf8()? == "Z", "destination half sync adds the destination name"

  var shared_store = model.new_store(model.Plan(seed: 18, chaos: false))
  let shared_owner = open_create(io, shared_store, p"shared")?
  shared_store = shared_owner.store
  shared_store = sync_dir_ok(io, shared_store, p".")?
  let shared_peer = open_ok(io, shared_store, p"shared", model.OpenOptions())?
  shared_store = shared_peer.store
  shared_store = write_ok(io, shared_store, shared_owner.handle, 0, bytes.from_text("both"))?.store
  shared_store = sync_ok(io, shared_store, shared_peer.handle)?
  let shared_crash = model.crash(shared_store)?
  let shared_read = read_path(io, shared_crash, p"shared")?
  assert shared_read.data.utf8()? == "both", "sync through one handle flushes the shared inode"
}

test chaos_loss_torn_reorder_and_durable_preservation { |_|
  let io = model.operations()
  var seen_lengths: Map[Bool] = {}
  var torn_single_seen = false
  for seed in range(1, 81) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("AAAA"))?.store
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"f")?
    let expected = filled(65, read.data.len())?
    assert read.data.hex() == expected.hex(), "recovered bytes are a prefix or full write"
    assert read.data.len() <= 4, "recovered size cannot exceed the write"
    seen_lengths[f"{read.data.len()}"] = true
    if read.data.len() > 0 and read.data.len() < 4 {
      torn_single_seen = true
      let counts = recovery_counts(crashed)?
      assert counts.torn_sectors > 0, "torn outcome is counted in recovery trace"
    }
  }
  assert torn_single_seen, "some seed tears the single write"
  for length in range(5) {
    assert f"{length}" in seen_lengths, f"recovery observes length {length}"
  }

  var reordered_seen = false
  var in_order_seen = false
  var durable_old_seen = false
  for seed in range(1, 81) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("AAAA"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("BBBB"))?.store
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("CCCC"))?.store
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"f")?
    assert read.data.len() == 4, "two overwrites keep the file size"
    let text = read.data.utf8()?
    let counts = recovery_counts(crashed)?
    for byte in read.data {
      assert byte == 65 or byte == 66 or byte == 67, "bytes come only from writes or old data"
    }
    if text == "BBBB" and counts.new_sectors == 2 {
      reordered_seen = true
    }
    if text == "CCCC" and counts.new_sectors == 2 {
      in_order_seen = true
    }
    if text == "AAAA" {
      durable_old_seen = true
    }
  }
  assert reordered_seen, "a seed applies later write before earlier write with both sectors new"
  assert in_order_seen, "a seed applies both writes in call order"
  assert durable_old_seen, "a seed loses every unsynced write back to durable bytes"

  var torn_sector_seen = false
  var new_sector_seen = false
  var lost_sector_seen = false
  let old_block = filled(81, 2048)?
  let new_block = filled(88, 1024)?
  for seed in range(1, 31) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"page")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, old_block)?.store
    store = sync_ok(io, store, opened.handle)?
    store = write_ok(io, store, opened.handle, 0, new_block)?.store
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"page")?
    assert read.data.len() == 2048, "torn writes keep the durable length"
    for index in range(1024, 2048) {
      assert (read.data.byte_at(index) ?? -1) == 81, "bytes outside the write are untouched"
    }
    let first = classify_sector(read.data, 0, 81, 88)
    let second = classify_sector(read.data, 512, 81, 88)
    if first == "torn" or second == "torn" { torn_sector_seen = true }
    if first == "new" or second == "new" { new_sector_seen = true }
    if first == "old" or second == "old" { lost_sector_seen = true }
    assert first != "bad" and second != "bad", "each sector is old, new or a new prefix then old"
  }
  assert torn_sector_seen, "some seed tears a sector inside the write"
  assert new_sector_seen, "some seed persists a sector fully"
  assert lost_sector_seen, "some seed loses a sector"

  var combo_seen: Map[Bool] = {}
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("0123456789"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = write_ok(io, store, opened.handle, 2, bytes.from_text("XX"))?.store
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"f")?
    assert read.data.len() == 10, "partial overwrite keeps durable length"
    let text = read.data.utf8()?
    assert text.starts_with("01") and text.ends_with("456789"), "bytes outside the overwrite stay durable"
    let middle = text.byte_slice(2, 2)
    assert middle == "23" or middle == "XX" or middle == "X3", "middle is old, new or torn"
    combo_seen[middle] = true
  }
  assert "23" in combo_seen, "some seed loses the overwrite"
  assert "XX" in combo_seen, "some seed keeps the overwrite"
  assert "X3" in combo_seen, "some seed tears the two-byte overwrite"

  var shrink_seen_old = false
  var shrink_seen_new = false
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("12345678"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = truncate_ok(io, store, opened.handle, 4)?
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"f")?
    let text = read.data.utf8()?
    assert text == "12345678" or text == "1234", "unsynced shrink is kept or lost"
    if text == "12345678" { shrink_seen_old = true }
    if text == "1234" { shrink_seen_new = true }
  }
  assert shrink_seen_old and shrink_seen_new, "shrink is both kept and lost across seeds"

  var extend_seen_old = false
  var extend_seen_new = false
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("1234"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = truncate_ok(io, store, opened.handle, 8)?
    let crashed = model.crash(store)?
    let read = read_path(io, crashed, p"f")?
    assert read.data.hex() == "31323334" or read.data.hex() == "3132333400000000", "unsynced extend is kept or lost"
    if read.data.len() == 4 { extend_seen_old = true }
    if read.data.len() == 8 { extend_seen_new = true }
  }
  assert extend_seen_old and extend_seen_new, "extend is both kept and lost across seeds"
}

test chaos_directory_metadata_is_kept_or_lost { |_|
  let io = model.operations()
  var create_present = false
  var create_absent = false
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"f")?
    store = opened.store
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("D"))?.store
    store = sync_ok(io, store, opened.handle)?
    let crashed = model.crash(store)?
    let try_open = io.open(crashed, p"f", model.OpenOptions())
    match try_open.result {
      Ok(_) => {
        create_present = true
        let read = read_path(io, crashed, p"f")?
        assert read.data.utf8()? == "D", "surviving directory entry keeps synced file bytes"
      }
      Err(error) => {
        assert kind_of(error) == KindMissing, "lost directory entry reports missing"
        create_absent = true
      }
    }
  }
  assert create_present and create_absent, "chaos keeps and loses unsynced creation"

  var unlink_kept = false
  var unlink_lost = false
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"u")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("U"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = unlink_ok(io, store, p"u")?
    let crashed = model.crash(store)?
    let try_open = io.open(crashed, p"u", model.OpenOptions())
    match try_open.result {
      Ok(_) => {
        unlink_lost = true
        let read = read_path(io, crashed, p"u")?
        assert read.data.utf8()? == "U", "resurrected entry keeps durable bytes"
      }
      Err(error) => {
        assert kind_of(error) == KindMissing, "kept unlink reports missing"
        unlink_kept = true
      }
    }
  }
  assert unlink_kept and unlink_lost, "chaos keeps and loses unsynced unlink"

  var rename_kept = false
  var rename_lost = false
  for seed in range(1, 41) {
    var store = model.new_store(model.Plan(seed: seed, chaos: true))
    let opened = open_create(io, store, p"a")?
    store = opened.store
    store = sync_dir_ok(io, store, p".")?
    store = write_ok(io, store, opened.handle, 0, bytes.from_text("R"))?.store
    store = sync_ok(io, store, opened.handle)?
    store = rename_ok(io, store, p"a", p"b", model.RenameNoReplace)?
    let crashed = model.crash(store)?
    let a_open = io.open(crashed, p"a", model.OpenOptions())
    let b_open = io.open(crashed, p"b", model.OpenOptions())
    let a_exists = a_open.result is Ok(_)
    let b_exists = b_open.result is Ok(_)
    assert a_exists != b_exists, "single rename is atomic in the durable namespace"
    if b_exists {
      rename_kept = true
      let read = read_path(io, crashed, p"b")?
      assert read.data.utf8()? == "R", "renamed entry keeps durable bytes"
    } else {
      rename_lost = true
    }
  }
  assert rename_kept and rename_lost, "chaos keeps and loses unsynced rename"
}

test locks_are_open_file_description_scoped { |_|
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 12, chaos: false))
  let opened = open_create(io, store, p"lockfile")?
  store = opened.store
  let h1 = opened.handle
  let second = open_ok(io, store, p"lockfile", model.OpenOptions())?
  store = second.store
  let h2 = second.handle
  let third = open_ok(io, store, p"lockfile", model.OpenOptions())?
  store = third.store
  let h3 = third.handle

  store = lock_ok(io, store, h1, 0, 10, model.RangeShared)?
  let probe_shared = io.blocked(store, h2, 0, 10, model.RangeShared)
  store = probe_shared.store
  assert probe_shared.result? == false, "shared range does not block shared probe"
  let probe_exclusive = io.blocked(store, h2, 0, 10, model.RangeExclusive)
  store = probe_exclusive.store
  assert probe_exclusive.result? == true, "shared range blocks exclusive probe"
  let own_probe = io.blocked(store, h1, 0, 10, model.RangeExclusive)
  store = own_probe.store
  assert own_probe.result? == false, "same handle never blocks itself"
  store = lock_ok(io, store, h2, 0, 10, model.RangeShared)?
  let conflict_upgrade = io.lock(store, h2, 5, 5, model.RangeExclusive)
  store = conflict_upgrade.store
  match conflict_upgrade.result {
    Ok(_) => assert false, "exclusive conflicts with another shared handle"
    Err(error) => {
      assert kind_of(error) == KindWouldBlock, "lock conflict reports WouldBlock"
      assert code_of(error) == 0, "model lock conflict has semantic code"
    }
  }
  let h1_upgrade = io.lock(store, h1, 0, 10, model.RangeExclusive)
  store = h1_upgrade.store
  match h1_upgrade.result {
    Ok(_) => assert false, "upgrade conflicts with another shared handle"
    Err(error) => assert kind_of(error) == KindWouldBlock, "upgrade conflict reports WouldBlock"
  }
  store = lock_ok(io, store, h2, 0, 10, model.RangeUnlocked)?
  store = lock_ok(io, store, h1, 0, 10, model.RangeExclusive)?
  let h2_shared = io.lock(store, h2, 0, 10, model.RangeShared)
  store = h2_shared.store
  match h2_shared.result {
    Ok(_) => assert false, "exclusive blocks another shared"
    Err(error) => assert kind_of(error) == KindWouldBlock, "shared conflict reports WouldBlock"
  }
  let h2_blocked_shared = io.blocked(store, h2, 0, 10, model.RangeShared)
  store = h2_blocked_shared.store
  assert h2_blocked_shared.result? == true, "exclusive range blocks shared probe"
  store = lock_ok(io, store, h1, 0, 10, model.RangeUnlocked)?
  store = lock_ok(io, store, h1, 0, 10, model.RangeShared)?
  store = lock_ok(io, store, h2, 0, 10, model.RangeShared)?
  let h2_exclusive = io.lock(store, h2, 0, 10, model.RangeExclusive)
  store = h2_exclusive.store
  match h2_exclusive.result {
    Ok(_) => assert false, "two shared handles block exclusive"
    Err(error) => assert kind_of(error) == KindWouldBlock, "shared pair blocks exclusive"
  }

  store = lock_ok(io, store, h1, 0, 10, model.RangeUnlocked)?
  store = lock_ok(io, store, h2, 0, 10, model.RangeUnlocked)?
  store = lock_ok(io, store, h1, 0, 10, model.RangeExclusive)?
  store = lock_ok(io, store, h1, 2, 3, model.RangeShared)?
  assert io.blocked(store, h2, 2, 3, model.RangeShared).result? == false, "downgraded subrange allows shared"
  let h2_probe_left = io.blocked(store, h2, 0, 2, model.RangeShared)
  store = h2_probe_left.store
  assert h2_probe_left.result? == true, "remaining exclusive left part blocks shared"
  let h2_probe_mid = io.blocked(store, h2, 2, 3, model.RangeExclusive)
  store = h2_probe_mid.store
  assert h2_probe_mid.result? == true, "downgraded shared part blocks exclusive"
  let h2_probe_right = io.blocked(store, h2, 5, 5, model.RangeShared)
  store = h2_probe_right.store
  assert h2_probe_right.result? == true, "remaining exclusive right part blocks shared"

  store = lock_ok(io, store, h1, 0, 10, model.RangeUnlocked)?
  let unrelated_close = close_ok(io, store, h3)?
  store = unrelated_close
  store = lock_ok(io, store, h1, 0, 10, model.RangeExclusive)?
  let after_other_close = io.lock(store, h2, 0, 10, model.RangeExclusive)
  store = after_other_close.store
  match after_other_close.result {
    Ok(_) => assert false, "closing unrelated descriptor keeps the held range"
    Err(error) => assert kind_of(error) == KindWouldBlock, "unrelated close does not release OFD lock"
  }
  store = close_ok(io, store, h1)?
  store = lock_ok(io, store, h2, 0, 10, model.RangeExclusive)?

  var zero_store = model.new_store(model.Plan(seed: 13, chaos: false))
  let z_opened = open_create(io, zero_store, p"z")?
  zero_store = z_opened.store
  let z_other = open_ok(io, zero_store, p"z", model.OpenOptions())?
  zero_store = z_other.store
  zero_store = lock_ok(io, zero_store, z_opened.handle, 4, 0, model.RangeExclusive)?
  let inside = io.blocked(zero_store, z_other.handle, 100, 1, model.RangeShared)
  zero_store = inside.store
  assert inside.result? == true, "zero length reaches past the file end"
  let before = io.blocked(zero_store, z_other.handle, 3, 1, model.RangeShared)
  zero_store = before.store
  assert before.result? == false, "range before zero-length start is free"

  let bad_offset = io.lock(zero_store, z_opened.handle, -1, 1, model.RangeShared)
  zero_store = bad_offset.store
  match bad_offset.result {
    Ok(_) => assert false, "negative lock offset is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "negative lock offset is Invalid"
  }
  let bad_length = io.lock(zero_store, z_opened.handle, 0, -1, model.RangeShared)
  match bad_length.result {
    Ok(_) => assert false, "negative lock length is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "negative lock length is Invalid"
  }

  zero_store = lock_ok(io, zero_store, z_opened.handle, 4, 0, model.RangeUnlocked)?
  var other_file = open_create(io, zero_store, p"other")?
  zero_store = other_file.store
  zero_store = lock_ok(io, zero_store, other_file.handle, 4, 10, model.RangeExclusive)?
  let cross_inode = io.blocked(zero_store, z_other.handle, 4, 10, model.RangeExclusive)
  match cross_inode.result {
    Ok(value) => assert value == false, "locks on different inodes do not conflict"
    Err(_) => assert false, "probe across inodes succeeds"
  }

  zero_store = sync_dir_ok(io, zero_store, p".")?
  let recovered = model.crash(zero_store)?
  let reopened = open_ok(io, recovered, p"z", model.OpenOptions())?
  let recovered_store = lock_ok(io, reopened.store, reopened.handle, 4, 0, model.RangeExclusive)?
  assert model.trace_lines(model.trace(recovered_store)).len() > 0, "lock state resets after crash"
  let stale = io.lock(recovered_store, z_opened.handle, 0, 1, model.RangeShared)
  match stale.result {
    Ok(_) => assert false, "crash closes locked handles"
    Err(error) => assert kind_of(error) == KindClosed, "crashed handle is Closed"
  }
}

test rename_replace_unlink_keeps_open_handles { |_|
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 14, chaos: false))
  let first = open_create(io, store, p"a")?
  store = first.store
  let old_handle = first.handle
  store = write_ok(io, store, old_handle, 0, bytes.from_text("old"))?.store
  store = sync_ok(io, store, old_handle)?
  store = sync_dir_ok(io, store, p".")?
  let old_identity_call = io.identity(store, old_handle)
  store = old_identity_call.store
  let old_identity = old_identity_call.result?

  let second = open_create(io, store, p"b")?
  store = second.store
  store = write_ok(io, store, second.handle, 0, bytes.from_text("new"))?.store
  store = sync_ok(io, store, second.handle)?
  store = close_ok(io, store, second.handle)?
  store = rename_ok(io, store, p"b", p"a", model.RenameReplace)?

  let path_data = read_path(io, store, p"a")?
  store = path_data.store
  assert path_data.data.utf8()? == "new", "renamed replacement owns the path"
  let new_handle = open_ok(io, store, p"a", model.OpenOptions())?
  store = new_handle.store
  let new_identity_call = io.identity(store, new_handle.handle)
  store = new_identity_call.store
  let new_identity = new_identity_call.result?
  assert new_identity.ino != old_identity.ino, "replacement has a different inode"
  let old_identity_again_call = io.identity(store, old_handle)
  store = old_identity_again_call.store
  assert old_identity_again_call.result?.ino == old_identity.ino, "old handle keeps its inode identity after replacement"
  let old_read = read_ok(io, store, old_handle, 0, 10)?
  store = old_read.store
  assert old_read.data.utf8()? == "old", "old handle still reads its old inode"
  store = write_ok(io, store, old_handle, 0, bytes.from_text("OLD"))?.store
  let old_again = read_ok(io, store, old_handle, 0, 10)?
  store = old_again.store
  assert old_again.data.utf8()? == "OLD", "old handle writes its own inode"
  let path_again = read_ok(io, store, new_handle.handle, 0, 10)?
  store = path_again.store
  assert path_again.data.utf8()? == "new", "path replacement is not redirected by old handle writes"
  let moved = rename_ok(io, store, p"a", p"c", model.RenameNoReplace)?
  let moved_read = read_path(io, moved, p"c")?
  assert moved_read.data.utf8()? == "new", "rename keeps content"
  let old_missing = io.open(moved_read.store, p"a", model.OpenOptions())
  match old_missing.result {
    Ok(_) => assert false, "rename removes the old path"
    Err(error) => assert kind_of(error) == KindMissing, "renamed source path reports missing"
  }
  let still_old = read_ok(io, moved_read.store, old_handle, 0, 10)?
  assert still_old.data.utf8()? == "OLD", "renaming another inode keeps old handle"

  var unlink_store = still_old.store
  let held = open_ok(io, unlink_store, p"c", model.OpenOptions())?
  unlink_store = held.store
  unlink_store = unlink_ok(io, unlink_store, p"c")?
  let gone = io.open(unlink_store, p"c", model.OpenOptions())
  match gone.result {
    Ok(_) => assert false, "unlink removes the path"
    Err(error) => assert kind_of(error) == KindMissing, "unlinked path reports missing"
  }
  let live_after_unlink = read_ok(io, unlink_store, held.handle, 0, 10)?
  unlink_store = live_after_unlink.store
  assert live_after_unlink.data.utf8()? == "new", "open handle survives unlink"
  unlink_store = write_ok(io, unlink_store, held.handle, 0, bytes.from_text("still"))?.store
  let still_there = read_ok(io, unlink_store, held.handle, 0, 10)?
  unlink_store = still_there.store
  assert still_there.data.utf8()? == "still", "unlinked inode stays writable through handle"
  unlink_store = sync_dir_ok(io, unlink_store, p".")?
  let crash = model.crash(unlink_store)?
  let after_crash = io.open(crash, p"c", model.OpenOptions())
  match after_crash.result {
    Ok(_) => assert false, "durable unlink removes the path after crash"
    Err(error) => assert kind_of(error) == KindMissing, "unlinked path stays missing after crash"
  }
  let stale = io.read(crash, held.handle, 0, 10)
  match stale.result {
    Ok(_) => assert false, "crash closes the unlinked handle"
    Err(error) => assert kind_of(error) == KindClosed, "unlinked handle is Closed after crash"
  }
}

test directory_paths_and_errors { |_|
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 15, chaos: false))
  let a = open_create(io, store, p"a")?
  store = a.store
  let under = io.open(store, p"a/b", model.OpenOptions(create: true))
  store = under.store
  match under.result {
    Ok(_) => assert false, "path below a file is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "file ancestor reports Invalid"
  }
  let unlink_under = io.unlink(store, p"a/b")
  store = unlink_under.store
  match unlink_under.result {
    Ok(_) => assert false, "unlink below a file is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "unlink below file reports Invalid"
  }
  let nested = open_create(io, store, p"dir/child")?
  store = nested.store
  let nested_write = write_ok(io, store, nested.handle, 0, bytes.from_text("child"))?
  store = nested_write.store
  store = sync_dir_ok(io, store, p"dir")?
  let dir_open = io.open(store, p"dir", model.OpenOptions(create: true))
  store = dir_open.store
  match dir_open.result {
    Ok(_) => assert false, "opening a directory is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "directory open reports Invalid"
  }
  let dir_create = io.open(store, p"dir", model.OpenOptions(create: true))
  match dir_create.result {
    Ok(_) => assert false, "creating over a directory is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "create over directory reports Invalid"
  }
  let dir_unlink = io.unlink(store, p"dir")
  store = dir_unlink.store
  match dir_unlink.result {
    Ok(_) => assert false, "unlink of directory is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "directory unlink reports Invalid"
  }
  let dir_rename = io.rename(store, p"dir", p"dir2", model.RenameNoReplace)
  store = dir_rename.store
  match dir_rename.result {
    Ok(_) => assert false, "rename of directory is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "directory rename reports Invalid"
  }
  let file_sync_dir = io.sync_dir(store, p"a")
  store = file_sync_dir.store
  match file_sync_dir.result {
    Ok(_) => assert false, "sync_dir on a file is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "sync_dir on file reports Invalid"
  }
  let missing_unlink = io.unlink(store, p"missing")
  store = missing_unlink.store
  match missing_unlink.result {
    Ok(_) => assert false, "unlink missing is refused"
    Err(error) => assert kind_of(error) == KindMissing, "missing unlink reports NotFound"
  }
  let missing_rename = io.rename(store, p"missing", p"other", model.RenameNoReplace)
  store = missing_rename.store
  match missing_rename.result {
    Ok(_) => assert false, "rename missing is refused"
    Err(error) => assert kind_of(error) == KindMissing, "missing rename reports NotFound"
  }
  let same = rename_ok(io, store, p"dir/child", p"dir/child", model.RenameNoReplace)?
  store = same
  let still_child = read_path(io, store, p"dir/child")?
  assert still_child.data.utf8()? == "child", "rename to same path is a no-op"
  let to_dir = io.rename(still_child.store, p"dir/child", p"dir", model.RenameNoReplace)
  store = to_dir.store
  match to_dir.result {
    Ok(_) => assert false, "rename onto directory is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "rename onto directory reports Invalid"
  }
  let root_rename = io.rename(store, p".", p"x", model.RenameNoReplace)
  store = root_rename.store
  match root_rename.result {
    Ok(_) => assert false, "rename of root is refused"
    Err(error) => assert kind_of(error) == KindInvalid, "root rename reports Invalid"
  }
  let norm_open = open_ok(io, store, p"./dir/child", model.OpenOptions())?
  store = norm_open.store
  let norm_read = read_ok(io, store, norm_open.handle, 0, 10)?
  store = norm_read.store
  assert norm_read.data.utf8()? == "child", "normalized paths reach the same file"
  store = close_ok(io, store, norm_open.handle)?
}

test trace_records_every_operation { |_|
  let io = model.operations()
  let plan = model.Plan(seed: 16, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultShort(2))])
  var store = model.new_store(plan)
  let opened = open_create(io, store, p"a")?
  store = opened.store
  let handle = opened.handle
  let short = io.write(store, handle, 0, bytes.from_text("abcd"))
  store = short.store
  assert short.result? == 2, "short write accepts two bytes"
  store = write_ok(io, store, handle, 2, bytes.from_text("cd"))?.store
  store = read_ok(io, store, handle, 0, 4)?.store
  store = sync_ok(io, store, handle)?
  store = truncate_ok(io, store, handle, 3)?
  store = lock_ok(io, store, handle, 0, 10, model.RangeShared)?
  store = lock_ok(io, store, handle, 0, 10, model.RangeUnlocked)?
  let blocked = io.blocked(store, handle, 0, 10, model.RangeExclusive)
  store = blocked.store
  assert blocked.result? == false, "blocked probe has no conflict"
  store = rename_ok(io, store, p"a", p"b", model.RenameNoReplace)?
  store = sync_dir_ok(io, store, p".")?
  store = unlink_ok(io, store, p"b")?
  store = close_ok(io, store, handle)?

  let entries = model.trace(store)
  let names = [entry.operation for entry in entries]
  assert names == [model.OpOpen, model.OpWrite, model.OpWrite, model.OpRead, model.OpSync, model.OpTruncate, model.OpLock, model.OpUnlock, model.OpBlocked, model.OpRename, model.OpSyncDir, model.OpUnlink, model.OpClose], "trace records every operation in order"
  var step = 1
  for entry in entries {
    assert entry.step == step, f"trace step {step}"
    step += 1
  }
  let first_write = entries[1]
  assert first_write.outcome == model.OutcomeShort and first_write.detail == "written=2,requested=4", "short write trace detail"
  let sync_entry = entries[4]
  assert sync_entry.operation == model.OpSync and sync_entry.outcome == model.OutcomeOk, "sync is traced"
  let truncate_entry = entries[5]
  assert truncate_entry.offset == 0 and truncate_entry.length == 3, "truncate records the new size"
  let rename_entry = entries[9]
  assert rename_entry.target == "a->b", "rename records both paths"
  let sync_dir_entry = entries[10]
  assert sync_dir_entry.target == "." and sync_dir_entry.outcome == model.OutcomeOk, "directory sync records its directory"
}

proc deterministic_run(seed: Int) -> Result[List[Str], model.IoError] {
  let io = model.operations()
  let plan = model.Plan(seed: seed, chaos: true, injections: [
    model.Injection(step: 3, fault: model.FaultShort(4)),
    model.Injection(step: 7, fault: model.FaultEio),
  ])
  var store = model.new_store(plan)
  let opened = open_create(io, store, p"f")?
  store = opened.store
  store = sync_dir_ok(io, store, p".")?
  let short = io.write(store, opened.handle, 0, bytes.from_text("0123456789"))
  store = short.store
  let first = short.result?
  let rest = write_ok(io, store, opened.handle, first, bytes.from_text("456789"))?
  store = rest.store
  store = read_ok(io, store, opened.handle, 0, 10)?.store
  store = sync_ok(io, store, opened.handle)?
  let eio = io.write(store, opened.handle, 0, bytes.from_text("XY"))
  store = eio.store
  if eio.result is Ok(_) {
    return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "expected injected EIO"))
  }
  let live = write_ok(io, store, opened.handle, 0, bytes.from_text("XY"))?
  store = live.store
  let crashed = model.crash(store)?
  let read = read_path(io, crashed, p"f")?
  var lines = model.trace_lines(model.trace(crashed))
  lines += [read.data.hex()]
  Ok(lines)
}

test same_seed_same_trace_and_replay { |_|
  let first = deterministic_run(21)?
  let second = deterministic_run(21)?
  assert first == second, "same seed and operations produce the same trace"
  let other = deterministic_run(22)?
  assert first != other, "a different seed changes recovery trace or bytes"
  let joined = join_lines(first)
  assert joined.find("\tshort\t") != null, "deterministic trace records the short write"
  assert joined.find("\teio\t") != null, "deterministic trace records EIO"
  assert joined.find("\trecover\t") != null, "deterministic trace records recovery"
  assert first[first.len() - 1].byte_len() == 20, "recovered bytes are length 10"

  let io = model.operations()
  var ignored_store = model.new_store(model.Plan(seed: 1, chaos: false, injections: [model.Injection(step: 2, fault: model.FaultShort(0))]))
  let ignored_open = open_create(io, ignored_store, p"g")?
  ignored_store = ignored_open.store
  let ignored_read = io.read(ignored_store, ignored_open.handle, 0, 5)
  ignored_store = ignored_read.store
  assert ignored_read.result?.len() == 0, "short injection on a read has no effect"
  let ignored_trace = model.trace_lines(model.trace(ignored_store))
  assert any_line(ignored_trace, "read\thandle 1\tok"), "read trace is normal after unused short injection"

  let host = model.HostStore
  let host_open = io.open(host, p"x", model.OpenOptions())
  match host_open.result {
    Ok(_) => assert false, "simulator refuses a host store"
    Err(error) => {
      assert kind_of(error) == KindUnsupported, "host store reports Unsupported"
      assert code_of(error) == 0, "Unsupported uses semantic code"
    }
  }
  assert model.trace(host).len() == 0, "host store has no simulator trace"
  match model.crash(host) {
    Ok(_) => assert false, "simulator refuses to crash a host store"
    Err(error) => assert kind_of(error) == KindUnsupported, "host crash reports Unsupported"
  }
}
