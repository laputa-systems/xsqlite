##! Pager page reads and snapshot commits over an open database handle.
##!
##! A commit takes write authority by acquiring an EXCLUSIVE lock through the handle in the lock state, then compares the snapshot's base generation (change counter and page count) with the file header and fails with BusySnapshot when they differ, so a copied or stale snapshot never commits. A zero-length file has the fresh-database generation of space.new_database: change counter 1 and page count 1. Every successful commit writes page 1 with a change counter one past the snapshot base, so the committed file generation advances even when the overlay came from a fresh snapshot. Overlay pages are written one at a time in page order, the file is resized to the snapshot page count, and the handle is synced unless SyncOff is requested. Reads return overlay pages first and cache file pages in a bounded least-recently-used cache.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.lock
use src.io.model as model
use src.storage.codec.header
use src.storage.codec.page as pagecodec

## A bounded page cache: pages holds at most capacity images and order lists page numbers oldest first. base is the snapshot generation the cached pages belong to; reading another generation drops every cached page.
export type Cache = {capacity: Int, pages: Map[Bytes], order: List[Int], base: page.Generation?}

## The state after one cached page read and its result.
export type ReadCall = {state: lock.State, cache: Cache, result: Result[Bytes, failure.DbError]}

## The state after one overlay commit and its result.
export type CommitCall = {state: lock.State, result: Result[Unit, failure.DbError]}

type OverlayPlan = {header: header.DbHeader?, pages: Map[Bytes], numbers: List[Int]}
type GenerationRead = {state: lock.State, result: Result[page.Generation, failure.DbError]}
type WriteCall = {state: lock.State, result: Result[Unit, failure.DbError]}

## Creates an empty cache that retains at most capacity page images. Capacity zero reads through without caching; a negative capacity is Misuse.
export proc new_cache(capacity: Int) -> Result[Cache, failure.DbError] {
  if capacity < 0 {
    return Err(failure.DbError.Misuse(message: "page cache capacity must not be negative"))
  }
  var pages: Map[Bytes] = {}
  var order: List[Int] = []
  Ok(Cache(capacity: capacity, pages: pages, order: order, base: null))
}

## Reads page number through snapshot and the open handle: the snapshot overlay first, then the file through the bounded cache. Requires at least a SHARED lock. WAL frames, out-of-range pages and the lock-byte page fail before any read.
export proc read_page(ops: model.Ops, state: lock.State, cache: Cache, snapshot: page.Snapshot, number: Int) -> ReadCall {
  if snapshot.frames.len() > 0 {
    return ReadCall(state: state, cache: cache, result: Err(failure.DbError.Unsupported(feature: "WAL frames", message: "reading a snapshot with WAL frames is not supported")))
  }
  let page_size = snapshot.format.page_size
  let lock_page = match pagecodec.lock_byte_page(page_size) {
    Ok(value) => value
    Err(error) => { return ReadCall(state: state, cache: cache, result: Err(error)) }
  }
  if number < 1 or number > snapshot.page_count {
    return ReadCall(state: state, cache: cache, result: Err(failure.DbError.Corrupt(page: number, message: f"page {number} is outside 1..{snapshot.page_count}")))
  }
  if number == lock_page {
    return ReadCall(state: state, cache: cache, result: Err(failure.DbError.Corrupt(page: number, message: f"page {number} is the lock-byte page")))
  }
  if state.level == transaction.Unlocked {
    return ReadCall(state: state, cache: cache, result: Err(failure.DbError.Misuse(message: "reading a page requires a SHARED lock")))
  }
  let aligned = align_cache(cache, snapshot.base)
  let key = f"{number}"
  match snapshot.overlay.get(key) {
    Ok(data) => {
      if data.len() != page_size {
        return ReadCall(state: state, cache: aligned, result: Err(failure.DbError.Corrupt(page: number, message: f"overlay page {number} has {data.len()} bytes, expected {page_size}")))
      }
      return ReadCall(state: state, cache: aligned, result: Ok(data))
    }
    Err(_) => {}
  }
  match aligned.pages.get(key) {
    Ok(data) => {
      let touched = Cache(capacity: aligned.capacity, pages: aligned.pages, order: touch_order(aligned.order, number), base: aligned.base)
      return ReadCall(state: state, cache: touched, result: Ok(data))
    }
    Err(_) => {}
  }
  let offset_result = page_offset(number, page_size)
  let offset = match offset_result {
    Ok(value) => value
    Err(error) => { return ReadCall(state: state, cache: aligned, result: Err(error)) }
  }
  let call = ops.read(state.store, state.handle, offset, page_size)
  let next = with_store(state, call.store)
  match call.result {
    Err(error) => ReadCall(state: next, cache: aligned, result: Err(map_io("read page", error)))
    Ok(data) => {
      if data.len() != page_size {
        return ReadCall(state: next, cache: aligned, result: Err(failure.DbError.Corrupt(page: number, message: f"page {number} has {data.len()} bytes, expected {page_size}")))
      }
      ReadCall(state: next, cache: cache_store(aligned, number, data), result: Ok(data))
    }
  }
}

## Commits snapshot's overlay to the open file in state. Acquires EXCLUSIVE authority through the lock handle, compares the snapshot base generation with the file header, refuses a stale or copied snapshot with BusySnapshot, bounds the overlay by limits.dirty_pages, writes page 1 with an advanced change counter, resizes the file to the snapshot page count and syncs unless sync is SyncOff. The returned state carries the lock state reached.
export proc commit(ops: model.Ops, state: lock.State, snapshot: page.Snapshot, limits: transaction.Limits, sync: transaction.SyncLevel) -> CommitCall {
  let plan = match validate_overlay(snapshot, limits) {
    Ok(value) => value
    Err(error) => { return CommitCall(state: state, result: Err(error)) }
  }
  let authority = acquire_exclusive(ops, state)
  var current = authority.state
  match authority.result {
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
    Ok(_) => {}
  }
  let observed = read_generation(ops, current, snapshot.format)
  current = observed.state
  let generation = match observed.result {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  if generation.change_counter != snapshot.base.change_counter or generation.page_count != snapshot.base.page_count {
    return CommitCall(state: current, result: Err(failure.DbError.BusySnapshot(message: f"snapshot base change counter {snapshot.base.change_counter} page count {snapshot.base.page_count} does not match file change counter {generation.change_counter} page count {generation.page_count}")))
  }
  let coverage = check_new_pages(snapshot, plan, generation.page_count)
  match coverage {
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
    Ok(_) => {}
  }
  if plan.numbers.len() == 0 {
    return CommitCall(state: current, result: Ok(()))
  }
  let page_size = snapshot.format.page_size
  let encoded_result = commit_page_one(snapshot, plan)
  let page_one = match encoded_result {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current, result: Err(error)) }
  }
  for number in plan.numbers {
    let image = if number == 1 { page_one } else { plan.pages[f"{number}"] }
    let offset_result = page_offset(number, page_size)
    let offset = match offset_result {
      Ok(value) => value
      Err(error) => { return CommitCall(state: current, result: Err(error)) }
    }
    let written = write_all(ops, current, offset, image)
    current = written.state
    match written.result {
      Err(error) => { return CommitCall(state: current, result: Err(error)) }
      Ok(_) => {}
    }
  }
  let target = snapshot.page_count * page_size
  let size_call = ops.size(current.store, current.handle)
  current = with_store(current, size_call.store)
  let size = match size_call.result {
    Ok(value) => value
    Err(error) => { return CommitCall(state: current, result: Err(map_io("size database", error))) }
  }
  if size != target {
    let truncated = ops.truncate(current.store, current.handle, target)
    current = with_store(current, truncated.store)
    match truncated.result {
      Err(error) => { return CommitCall(state: current, result: Err(map_io("truncate database", error))) }
      Ok(_) => {}
    }
  }
  if sync != transaction.SyncOff {
    let synced = ops.sync(current.store, current.handle)
    current = with_store(current, synced.store)
    match synced.result {
      Err(error) => { return CommitCall(state: current, result: Err(map_io("sync database", error))) }
      Ok(_) => {}
    }
  }
  CommitCall(state: current, result: Ok(()))
}

pure with_store(state: lock.State, store: model.Store) -> lock.State {
  lock.State(store: store, handle: state.handle, level: state.level)
}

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
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "pager operations", message: message)
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message)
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

pure same_optional_bytes(left: Bytes?, right: Bytes?) -> Bool {
  if left == null { return right == null }
  if right == null { return false }
  let a = left
  let b = right
  a == b
}

pure same_generation(left: page.Generation, right: page.Generation) -> Bool {
  left.change_counter == right.change_counter and left.page_count == right.page_count and left.wal_frame == right.wal_frame and same_optional_bytes(left.wal_salt, right.wal_salt)
}

pure align_cache(cache: Cache, base: page.Generation) -> Cache {
  let existing = cache.base
  if existing != null {
    let previous = existing
    if same_generation(previous, base) { return cache }
  }
  var pages: Map[Bytes] = {}
  var order: List[Int] = []
  Cache(capacity: cache.capacity, pages: pages, order: order, base: base)
}

pure touch_order(order: List[Int], number: Int) -> List[Int] {
  var out: List[Int] = []
  for item in order {
    if item != number { out += [item] }
  }
  out += [number]
  out
}

pure cache_store(cache: Cache, number: Int, data: Bytes) -> Cache {
  if cache.capacity <= 0 {
    return cache
  }
  var pages = cache.pages
  pages[f"{number}"] = data
  var order = touch_order(cache.order, number)
  while order.len() > cache.capacity {
    let oldest = order[0]
    order = order[1..]
    pages = pages.remove(f"{oldest}")
  }
  Cache(capacity: cache.capacity, pages: pages, order: order, base: cache.base)
}

pure sorted_numbers(values: List[Int]) -> List[Int] {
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

proc validate_overlay(snapshot: page.Snapshot, limits: transaction.Limits) -> Result[OverlayPlan, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "committing a snapshot with WAL frames is not supported"))
  }
  if snapshot.base.wal_salt != null or snapshot.base.wal_frame != 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL snapshot", message: "committing a snapshot from a WAL is not supported"))
  }
  if snapshot.page_count < 1 or snapshot.page_count > 4294967295 {
    return Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no valid page 1"))
  }
  if snapshot.base.change_counter < 0 or snapshot.base.change_counter > 4294967295 or snapshot.base.page_count < 0 or snapshot.base.page_count > 4294967295 {
    return Err(failure.DbError.Misuse(message: "snapshot base generation is outside the unsigned 32-bit range"))
  }
  let page_size = snapshot.format.page_size
  let lock_page = pagecodec.lock_byte_page(page_size)?
  if snapshot.format.usable_size < 480 or snapshot.format.usable_size > page_size {
    return Err(failure.DbError.Misuse(message: f"snapshot usable size {snapshot.format.usable_size} is invalid for page size {page_size}"))
  }
  if page_size - snapshot.format.usable_size > 255 {
    return Err(failure.DbError.Misuse(message: "snapshot reserved byte count exceeds 255"))
  }
  if snapshot.overlay.len() > limits.dirty_pages {
    return Err(failure.DbError.ResourceLimit(limit: "dirty_pages", message: f"snapshot overlay has {snapshot.overlay.len()} pages, above the limit of {limits.dirty_pages}"))
  }
  var pages: Map[Bytes] = {}
  var numbers: List[Int] = []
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
    pages[f"{parsed}"] = data
    numbers += [parsed]
  }
  var ordered_header: header.DbHeader? = null
  if snapshot.overlay.len() > 0 {
    match pages.get("1") {
      Ok(page_one) => {
        let decoded = header.decode(page_one[..100])?
        header.validate_for_write(decoded)?
        if decoded.write_version == 2 or decoded.read_version == 2 {
          return Err(failure.DbError.Unsupported(feature: "WAL mode", message: "committing a WAL-mode database is not supported"))
        }
        if decoded.page_size != snapshot.format.page_size {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header page size {decoded.page_size} does not match snapshot page size {snapshot.format.page_size}"))
        }
        if decoded.usable_size != snapshot.format.usable_size {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header usable size {decoded.usable_size} does not match snapshot usable size {snapshot.format.usable_size}"))
        }
        if decoded.page_count != snapshot.page_count {
          return Err(failure.DbError.Misuse(message: f"overlay page 1 header page count {decoded.page_count} does not match snapshot page count {snapshot.page_count}"))
        }
        ordered_header = decoded
      }
      Err(_) => {
        return Err(failure.DbError.Misuse(message: "a commit overlay must include page 1"))
      }
    }
  }
  Ok(OverlayPlan(header: ordered_header, pages: pages, numbers: sorted_numbers(numbers)))
}

proc acquire_exclusive(ops: model.Ops, state: lock.State) -> lock.LockCall {
  if state.level == transaction.Exclusive {
    let call = ops.lock(state.store, state.handle, lock.SHARED_FIRST, lock.SHARED_SIZE, model.RangeExclusive)
    let next = with_store(state, call.store)
    match call.result {
      Ok(_) => { return lock.LockCall(state: next, result: Ok(())) }
      Err(error) => {
        let primary = map_io("lock exclusive", error)
        let released = lock.unlock(ops, with_level(next, transaction.Exclusive), transaction.Unlocked)
        return lock.LockCall(state: released.state, result: Err(primary))
      }
    }
  }
  var current = state
  if current.level == transaction.Unlocked {
    let shared = lock.lock(ops, current, transaction.Shared)
    current = shared.state
    match shared.result {
      Ok(_) => {}
      Err(error) => { return lock.LockCall(state: current, result: Err(error)) }
    }
  }
  lock.lock(ops, current, transaction.Exclusive)
}

pure with_level(state: lock.State, level: transaction.LockLevel) -> lock.State {
  lock.State(store: state.store, handle: state.handle, level: level)
}

proc read_generation(ops: model.Ops, state: lock.State, format: page.PageFormat) -> GenerationRead {
  let size_call = ops.size(state.store, state.handle)
  var current = with_store(state, size_call.store)
  let size = match size_call.result {
    Ok(value) => value
    Err(error) => { return GenerationRead(state: current, result: Err(map_io("size database", error))) }
  }
  if size == 0 {
    return GenerationRead(state: current, result: Ok(page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 0)))
  }
  let read_call = ops.read(current.store, current.handle, 0, 100)
  current = with_store(current, read_call.store)
  let data = match read_call.result {
    Ok(value) => value
    Err(error) => { return GenerationRead(state: current, result: Err(map_io("read database header", error))) }
  }
  let decoded = match header.decode(data) {
    Ok(value) => value
    Err(error) => { return GenerationRead(state: current, result: Err(error)) }
  }
  match header.validate_for_write(decoded) {
    Err(error) => { return GenerationRead(state: current, result: Err(error)) }
    Ok(_) => {}
  }
  if decoded.write_version == 2 or decoded.read_version == 2 {
    return GenerationRead(state: current, result: Err(failure.DbError.Unsupported(feature: "WAL mode", message: "committing to a WAL-mode database is not supported")))
  }
  if decoded.page_size != format.page_size or decoded.usable_size != format.usable_size {
    return GenerationRead(state: current, result: Err(failure.DbError.BusySnapshot(message: f"file page size {decoded.page_size} usable size {decoded.usable_size} does not match snapshot page size {format.page_size} usable size {format.usable_size}")))
  }
  let trusted = decoded.page_count > 0 and decoded.version_valid_for == decoded.change_counter
  let file_pages = size / decoded.page_size
  let page_count = if trusted { decoded.page_count } else { file_pages }
  if size < page_count * decoded.page_size {
    return GenerationRead(state: current, result: Err(failure.DbError.Corrupt(page: 1, message: f"database of {size} bytes is shorter than {page_count} pages")))
  }
  GenerationRead(state: current, result: Ok(page.Generation(change_counter: decoded.change_counter, page_count: page_count, wal_salt: null, wal_frame: 0)))
}

proc check_new_pages(snapshot: page.Snapshot, plan: OverlayPlan, old_count: Int) -> Result[Unit, failure.DbError] {
  let lower = old_count + 1
  if snapshot.page_count < lower {
    return Ok(())
  }
  let lock_page = pagecodec.lock_byte_page(snapshot.format.page_size)?
  var expected = snapshot.page_count - old_count
  if lock_page >= lower and lock_page <= snapshot.page_count {
    expected -= 1
  }
  var found = 0
  for number in plan.numbers {
    if number >= lower {
      found += 1
    }
  }
  if found != expected {
    return Err(failure.DbError.Corrupt(page: snapshot.page_count, message: f"snapshot page count {snapshot.page_count} requires {expected} new pages in the overlay, found {found}"))
  }
  Ok(())
}

proc commit_page_one(snapshot: page.Snapshot, plan: OverlayPlan) -> Result[Bytes, failure.DbError] {
  let maybe_header = plan.header
  if maybe_header == null {
    return Err(failure.DbError.Misuse(message: "a commit overlay must include page 1"))
  }
  let previous = maybe_header
  let next_counter = (snapshot.base.change_counter + 1) % 4294967296
  var next_header = previous
  next_header.change_counter = next_counter
  next_header.page_count = snapshot.page_count
  next_header.version_valid_for = next_counter
  let encoded = header.encode(next_header)?
  let page_one = plan.pages["1"]
  Ok(bytes.concat([encoded, page_one[100..]]))
}

proc write_all(ops: model.Ops, state: lock.State, offset: Int, data: Bytes) -> WriteCall {
  var current = state
  var written = 0
  while written < data.len() {
    let chunk = data[written..]
    let call = ops.write(current.store, current.handle, offset + written, chunk)
    current = with_store(current, call.store)
    match call.result {
      Err(error) => { return WriteCall(state: current, result: Err(map_io("write page", error))) }
      Ok(count) => {
        if count <= 0 {
          return WriteCall(state: current, result: Err(failure.DbError.Io(operation: "write page", message: f"write made no progress at offset {offset + written}")))
        }
        if count > chunk.len() {
          return WriteCall(state: current, result: Err(failure.DbError.Io(operation: "write page", message: f"write returned {count} bytes for a {chunk.len()}-byte request")))
        }
        written += count
      }
    }
  }
  WriteCall(state: current, result: Ok(()))
}
