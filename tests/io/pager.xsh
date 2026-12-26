##! Tests for pager page reads and snapshot commits: bounded caching, lock authority, generation checks that refuse copied or stale snapshots, validation and limits, truncation and growth, fault-model short writes, EIO, ENOSPC and crashes, and SQLite acceptance.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.io.lock
use src.io.model as model
use src.io.pager
use src.storage.codec.header
use src.storage.space
use src.storage.tree.source
use sqlite

type SimOpened = {store: model.Store, handle: model.Handle}
type Existing = {snapshot: page.Snapshot, initial: Bytes}
type Run = {result: Result[Unit, failure.DbError], store: model.Store, state: lock.State}
enum FailureKind { KindSql, KindUnsupported, KindConstraint, KindMismatch, KindTooBig, KindRange, KindMisuse, KindBusy, KindBusyRecovery, KindBusySnapshot, KindLocked, KindReadOnly, KindInterrupted, KindSchemaChanged, KindCantOpen, KindNotADatabase, KindCorrupt, KindFull, KindIo, KindResourceLimit }

pure lim(dirty_pages: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: dirty_pages, sort_rows: 0)
}

pure failure_kind(error: failure.DbError) -> FailureKind {
  match error {
    failure.DbError.Sql {..} => KindSql
    failure.DbError.Unsupported {..} => KindUnsupported
    failure.DbError.Constraint {..} => KindConstraint
    failure.DbError.Mismatch {..} => KindMismatch
    failure.DbError.TooBig {..} => KindTooBig
    failure.DbError.Range {..} => KindRange
    failure.DbError.Misuse {..} => KindMisuse
    failure.DbError.Busy {..} => KindBusy
    failure.DbError.BusyRecovery {..} => KindBusyRecovery
    failure.DbError.BusySnapshot {..} => KindBusySnapshot
    failure.DbError.Locked {..} => KindLocked
    failure.DbError.ReadOnly {..} => KindReadOnly
    failure.DbError.Interrupted {..} => KindInterrupted
    failure.DbError.SchemaChanged {..} => KindSchemaChanged
    failure.DbError.CantOpen {..} => KindCantOpen
    failure.DbError.NotADatabase {..} => KindNotADatabase
    failure.DbError.Corrupt {..} => KindCorrupt
    failure.DbError.Full {..} => KindFull
    failure.DbError.Io {..} => KindIo
    failure.DbError.ResourceLimit {..} => KindResourceLimit
  }
}

pure kind_name(kind: FailureKind) -> Str {
  match kind {
    KindSql => "sql"
    KindUnsupported => "unsupported"
    KindConstraint => "constraint"
    KindMismatch => "mismatch"
    KindTooBig => "toobig"
    KindRange => "range"
    KindMisuse => "misuse"
    KindBusy => "busy"
    KindBusyRecovery => "busyrecovery"
    KindBusySnapshot => "busysnapshot"
    KindLocked => "locked"
    KindReadOnly => "readonly"
    KindInterrupted => "interrupted"
    KindSchemaChanged => "schemachanged"
    KindCantOpen => "cantopen"
    KindNotADatabase => "notadatabase"
    KindCorrupt => "corrupt"
    KindFull => "full"
    KindIo => "io"
    KindResourceLimit => "resourcelimit"
  }
}

pure text_cell(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let any: Any = cell
  if any is Str { any } else if any is Int { f"{any}" } else { "" }
}

pure int_cell(cell: Union[Int, Float, Str, Bytes]?) -> Int {
  let any: Any = cell
  if any is Int { any } else { -1 }
}

proc expect_unit(result: Result[Unit, failure.DbError], kind: FailureKind, label: Str) {
  match result {
    Ok(_) => assert false, f"{label}: expected {kind_name(kind)} failure, got ok"
    Err(error) => assert failure_kind(error) == kind, f"{label}: expected {kind_name(kind)}, got {kind_name(failure_kind(error))}: {error.message}"
  }
}

proc expect_bytes(result: Result[Bytes, failure.DbError], kind: FailureKind, label: Str) {
  match result {
    Ok(_) => assert false, f"{label}: expected {kind_name(kind)} failure, got bytes"
    Err(error) => assert failure_kind(error) == kind, f"{label}: expected {kind_name(kind)}, got {kind_name(failure_kind(error))}: {error.message}"
  }
}

proc page_pattern(tag: Int, size: Int) -> Result[Bytes] {
  var values: List[Int] = []
  for i in range(size) {
    values += [(tag * 41 + i * 13 + (i / 3) * 7) % 256]
  }
  let data = bytes.from_ints(values)?
  Ok(data)
}

proc patched_u32(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var out = data
  for i in range(4) {
    let byte = value.word_shr((3 - i) * 8).word_and(255)
    var pieces: List[Int] = []
    for j in range(out.len()) {
      if j == offset + i { pieces += [byte] } else { pieces += [out.byte_at(j) ?? 0] }
    }
    out = bytes.from_ints(pieces)?
  }
  Ok(out)
}

proc patched_byte(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var pieces: List[Int] = []
  for j in range(data.len()) {
    if j == offset { pieces += [value] } else { pieces += [data.byte_at(j) ?? 0] }
  }
  bytes.from_ints(pieces)
}

proc count_op(entries: List[model.TraceEntry], operation: model.Operation) -> Int {
  var total = 0
  for entry in entries {
    if entry.operation == operation { total += 1 }
  }
  total
}

proc sim_open(io: model.Ops, store_in: model.Store, target: Path, options: model.OpenOptions) -> Result[SimOpened, model.IoError] {
  let opened = io.open(store_in, target, options)
  let handle = opened.result?
  Ok(SimOpened(store: opened.store, handle: handle))
}

proc store_with_initial(path: Path, data: Bytes, plan: model.Plan) -> Result[model.Store, model.IoError] {
  let io = model.operations()
  var store = model.new_store(plan)
  let opened = io.open(store, path, model.OpenOptions(create: true))
  store = opened.store
  let handle = opened.result?
  var offset = 0
  while offset < data.len() {
    let call = io.write(store, handle, offset, data[offset..])
    store = call.store
    let count = call.result?
    if count <= 0 {
      return Err(model.IoError.Invalid(operation: model.OpWrite, code: 0, message: "initial write made no progress"))
    }
    offset += count
  }
  let synced = io.sync(store, handle)
  store = synced.store
  let _ = synced.result?
  let closed = io.close(store, handle)
  store = closed.store
  let _ = closed.result?
  let directory = io.sync_dir(store, p".")
  store = directory.store
  let _ = directory.result?
  Ok(store)
}

proc durable_store(path: Path, data: Bytes) -> Result[model.Store, model.IoError] {
  store_with_initial(path, data, model.Plan(seed: 21, chaos: false))
}

proc sim_file_bytes(io: model.Ops, store: model.Store, path: Path) -> Result[Bytes, model.IoError] {
  let opened = io.open(store, path, model.OpenOptions(writable: false))
  let handle = opened.result?
  let sized = io.size(opened.store, handle)
  let size = sized.result?
  let read = io.read(sized.store, handle, 0, size)
  let data = read.result?
  let closed = io.close(read.store, handle)
  let _ = closed.result?
  Ok(data)
}

proc existing_case() -> Result[Existing, failure.DbError] {
  let fresh = space.new_database(512)?
  let page1 = source.read_page(fresh, 1)?
  let changed = space.set_schema_cookie(fresh, 123)?
  Ok(Existing(snapshot: changed, initial: page1))
}

proc run_existing(case: Existing, path: Path, plan: model.Plan, sync: transaction.SyncLevel) -> Result[Run, model.IoError] {
  let io = model.operations()
  let store0 = store_with_initial(path, case.initial, plan)?
  let opened = sim_open(io, store0, path, model.OpenOptions())?
  let call = pager.commit(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), case.snapshot, lim(10), sync)
  Ok(Run(result: call.result, store: call.state.store, state: call.state))
}

proc host_write(path: Path, data: Bytes) -> Result[Unit] {
  let file = fs.open_file(path, create: true)?
  let _ = file.write_at(0, data)?
  let _ = file.resize(data.len().require(UInt)?)?
  let _ = file.sync(durability: .Full)?
  file.close()?
  Ok(())
}

test page_reads_are_cache_bounded_and_handle_backed { |_|
  let io = model.operations()
  let size = 512
  let p1 = page_pattern(1, size)?
  let p2 = page_pattern(2, size)?
  let p3 = page_pattern(3, size)?
  let p4 = page_pattern(4, size)?
  let store0 = durable_store(p"cache.db", bytes.concat([p1, p2, p3, p4]))?
  let opened = sim_open(io, store0, p"cache.db", model.OpenOptions(writable: false))?
  let format = page.PageFormat(page_size: size, usable_size: size)
  let snapshot = page.Snapshot(path: null, base: page.Generation(change_counter: 1, page_count: 4, wal_salt: null, wal_frame: 0), format: format, page_count: 4, overlay: {}, frames: {}, wal_path: null)
  let empty_cache = pager.new_cache(2)?

  let unlocked = pager.read_page(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), empty_cache, snapshot, 1)
  expect_bytes(unlocked.result, KindMisuse, "read without a shared lock")

  let shared = lock.lock(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), transaction.Shared)
  match shared.result {
    Ok(_) => {}
    Err(error) => assert false, f"shared lock failed: {error.message}"
  }
  var state = shared.state
  var cache = empty_cache
  let first = pager.read_page(io, state, cache, snapshot, 1)
  state = first.state
  cache = first.cache
  assert first.result? == p1, "page 1 image comes from the file handle"
  assert cache.pages.len() == 1, "one page is cached"
  assert count_op(model.trace(state.store), model.OpRead) == 1, "a cache miss reads once"

  let second = pager.read_page(io, state, cache, snapshot, 2)
  state = second.state
  cache = second.cache
  assert second.result? == p2, "page 2 image comes from the file handle"
  assert cache.pages.len() == 2, "two pages fill the two-page cache"
  assert count_op(model.trace(state.store), model.OpRead) == 2, "the second miss reads once"

  let third = pager.read_page(io, state, cache, snapshot, 3)
  state = third.state
  cache = third.cache
  assert third.result? == p3, "page 3 image comes from the file handle"
  assert cache.pages.len() == 2, "the cache stays at its bound"
  assert cache.pages.get("1") is Err(_), "the least recently used page is evicted"
  assert count_op(model.trace(state.store), model.OpRead) == 3, "the third miss reads once"

  let hit = pager.read_page(io, state, cache, snapshot, 2)
  state = hit.state
  cache = hit.cache
  assert hit.result? == p2, "a cached page still returns its image"
  assert count_op(model.trace(state.store), model.OpRead) == 3, "a cache hit performs no read"
  assert cache.order.len() == 2 and cache.order[1] == 2, "a cache hit refreshes recency"

  let evict = pager.read_page(io, state, cache, snapshot, 1)
  state = evict.state
  cache = evict.cache
  assert evict.result? == p1, "evicted page reloads"
  assert cache.pages.len() == 2 and cache.pages.get("3") is Err(_), "the old second page is evicted"
  assert count_op(model.trace(state.store), model.OpRead) == 4, "the reload reads once"

  let moved = page.Snapshot(path: null, base: page.Generation(change_counter: 2, page_count: 4, wal_salt: null, wal_frame: 0), format: format, page_count: 4, overlay: {}, frames: {}, wal_path: null)
  let reads_before_moved = count_op(model.trace(state.store), model.OpRead)
  let moved_read = pager.read_page(io, state, cache, moved, 2)
  state = moved_read.state
  assert moved_read.result? == p2, "a new generation reads the page again"
  assert count_op(model.trace(state.store), model.OpRead) == reads_before_moved + 1, "a new generation invalidates the cache"
  assert moved_read.cache.pages.len() == 1, "cached pages from the old generation are dropped"

  let no_cache = pager.new_cache(0)?
  let reads_before = count_op(model.trace(state.store), model.OpRead)
  let direct = pager.read_page(io, state, no_cache, snapshot, 4)
  state = direct.state
  assert direct.result? == p4, "a zero-capacity cache reads through"
  assert direct.cache.pages.len() == 0, "a zero-capacity cache stores nothing"
  let again = pager.read_page(io, state, direct.cache, snapshot, 4)
  state = again.state
  assert again.result? == p4, "a zero-capacity cache reads through again"
  assert count_op(model.trace(state.store), model.OpRead) == reads_before + 2, "both read-through accesses read the file"

  var overlay: Map[Bytes] = {}
  let custom = page_pattern(9, size)?
  overlay["2"] = custom
  let overlaid = page.Snapshot(path: null, base: snapshot.base, format: format, page_count: 4, overlay: overlay, frames: {}, wal_path: null)
  let reads_before_overlay = count_op(model.trace(state.store), model.OpRead)
  let over = pager.read_page(io, state, no_cache, overlaid, 2)
  state = over.state
  assert over.result? == custom, "the overlay takes precedence over the file and cache"
  assert count_op(model.trace(state.store), model.OpRead) == reads_before_overlay, "an overlay read touches no file page"

  expect_bytes(pager.read_page(io, state, no_cache, overlaid, 0).result, KindCorrupt, "page zero")
  expect_bytes(pager.read_page(io, state, no_cache, overlaid, 5).result, KindCorrupt, "page past the page count")
  var bad_overlay: Map[Bytes] = {}
  bad_overlay["2"] = p2[..100]
  let bad_snap = page.Snapshot(path: null, base: snapshot.base, format: format, page_count: 4, overlay: bad_overlay, frames: {}, wal_path: null)
  expect_bytes(pager.read_page(io, state, no_cache, bad_snap, 2).result, KindCorrupt, "short overlay page")
  var frames: Map[Int] = {}
  frames["1"] = 1
  let wal_snap = page.Snapshot(path: null, base: snapshot.base, format: format, page_count: 4, overlay: {}, frames: frames, wal_path: null)
  let wal_read = pager.read_page(io, state, no_cache, wal_snap, 1)
  expect_bytes(wal_read.result, KindUnsupported, "WAL frame read")

  let short_store = durable_store(p"short.db", p1)?
  let short_open = sim_open(io, short_store, p"short.db", model.OpenOptions(writable: false))?
  let short_shared = lock.lock(io, lock.State(store: short_open.store, handle: short_open.handle, level: transaction.Unlocked), transaction.Shared)
  assert short_shared.result is Ok(_)
  let short_snap = page.Snapshot(path: null, base: page.Generation(change_counter: 1, page_count: 2, wal_salt: null, wal_frame: 0), format: format, page_count: 2, overlay: {}, frames: {}, wal_path: null)
  expect_bytes(pager.read_page(io, short_shared.state, no_cache, short_snap, 2).result, KindCorrupt, "truncated file page")

  var lock_overlay: Map[Bytes] = {}
  lock_overlay["2097153"] = p1
  let lock_snap = page.Snapshot(path: null, base: snapshot.base, format: format, page_count: 2097153, overlay: lock_overlay, frames: {}, wal_path: null)
  expect_bytes(pager.read_page(io, state, no_cache, lock_snap, 2097153).result, KindCorrupt, "lock-byte page read")

  let bad_format = page.PageFormat(page_size: 1000, usable_size: 1000)
  let bad_format_snap = page.Snapshot(path: null, base: snapshot.base, format: bad_format, page_count: 4, overlay: {}, frames: {}, wal_path: null)
  expect_bytes(pager.read_page(io, state, no_cache, bad_format_snap, 1).result, KindRange, "invalid page size read")
  match pager.new_cache(-1) {
    Ok(_) => assert false, "negative cache capacity is refused"
    Err(error) => assert failure_kind(error) == KindMisuse, "negative cache capacity is Misuse"
  }
}

test commit_creates_fresh_database_and_advances_generation { |_|
  let io = model.operations()
  let fresh = space.new_database(512)?
  let fresh_page1 = source.read_page(fresh, 1)?
  let opened = sim_open(io, model.new_store(model.Plan(seed: 22, chaos: false)), p"new.db", model.OpenOptions(create: true))?
  let call = pager.commit(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), fresh, lim(10), transaction.SyncFull)
  match call.result {
    Ok(_) => {}
    Err(error) => assert false, f"fresh commit failed: {error.message}"
  }
  assert call.state.level == transaction.Exclusive, "commit leaves EXCLUSIVE authority on the lock handle"
  let released = lock.unlock(io, call.state, transaction.Unlocked)
  assert released.result is Ok(_), "commit authority can be released"
  let store1 = released.state.store
  let committed = sim_file_bytes(io, store1, p"new.db")?
  assert committed.len() == 512, "a fresh database commits one page"
  assert committed[100..].hex() == fresh_page1[100..].hex(), "the page 1 body is unchanged"
  let committed_header = header.decode(committed[..100])?
  assert committed_header.change_counter == 2 and committed_header.version_valid_for == 2, "commit advances the change counter past the base generation"
  assert committed_header.page_count == 1, "the committed header names the snapshot page count"

  let opened2 = sim_open(io, store1, p"new.db", model.OpenOptions())?
  let replay = pager.commit(io, lock.State(store: opened2.store, handle: opened2.handle, level: transaction.Unlocked), fresh, lim(10), transaction.SyncFull)
  expect_unit(replay.result, KindBusySnapshot, "a copied fresh snapshot cannot commit twice")
  let store2 = replay.state.store
  let after_replay = sim_file_bytes(io, store2, p"new.db")?
  assert after_replay == committed, "the refused replay changes no bytes"
  assert count_op(model.trace(store2), model.OpWrite) == 1, "only the first commit wrote the page"
}

test stale_and_copied_snapshots_never_commit { |_|
  let io = model.operations()
  let fresh = space.new_database(512)?
  let page1 = source.read_page(fresh, 1)?
  let base = fresh.base
  let format = fresh.format
  let current = space.set_schema_cookie(fresh, 1)?
  var overlay_a: Map[Bytes] = {}
  overlay_a["1"] = source.read_page(current, 1)?
  let start = page.Snapshot(path: null, base: base, format: format, page_count: 1, overlay: overlay_a, frames: {}, wal_path: null)
  let snap_a = space.set_schema_cookie(start, 11)?
  let snap_b = space.set_schema_cookie(start, 22)?
  let copy_a = snap_a

  let store0 = durable_store(p"stale.db", page1)?
  let opened_a = sim_open(io, store0, p"stale.db", model.OpenOptions())?
  let commit_a = pager.commit(io, lock.State(store: opened_a.store, handle: opened_a.handle, level: transaction.Unlocked), snap_a, lim(10), transaction.SyncFull)
  match commit_a.result {
    Ok(_) => {}
    Err(error) => assert false, f"first commit failed: {error.message}"
  }
  let released_a = lock.unlock(io, commit_a.state, transaction.Unlocked)
  assert released_a.result is Ok(_), "first commit unlocks"
  let store1 = released_a.state.store
  let after_a = sim_file_bytes(io, store1, p"stale.db")?
  let header_a = header.decode(after_a[..100])?
  assert header_a.schema_cookie == 11 and header_a.change_counter == 2 and header_a.version_valid_for == 2, "the first commit stores its header and generation"

  let opened_b = sim_open(io, store1, p"stale.db", model.OpenOptions())?
  let replay = pager.commit(io, lock.State(store: opened_b.store, handle: opened_b.handle, level: transaction.Unlocked), copy_a, lim(10), transaction.SyncFull)
  expect_unit(replay.result, KindBusySnapshot, "a copied committed snapshot cannot commit again")
  let released_b = lock.unlock(io, replay.state, transaction.Unlocked)
  let store2 = released_b.state.store
  let after_copy = sim_file_bytes(io, store2, p"stale.db")?
  assert after_copy == after_a, "the copied snapshot changes nothing"

  let opened_c = sim_open(io, store2, p"stale.db", model.OpenOptions())?
  let commit_b = pager.commit(io, lock.State(store: opened_c.store, handle: opened_c.handle, level: transaction.Unlocked), snap_b, lim(10), transaction.SyncFull)
  expect_unit(commit_b.result, KindBusySnapshot, "a snapshot from the same old generation cannot commit")
  let released_c = lock.unlock(io, commit_b.state, transaction.Unlocked)
  let store3 = released_c.state.store
  let after_b = sim_file_bytes(io, store3, p"stale.db")?
  assert after_b == after_a, "the stale snapshot changes nothing"
  assert count_op(model.trace(store3), model.OpWrite) == 2, "only the setup write and the first commit wrote bytes"

  let wrong_counter_snap = page.Snapshot(path: null, base: page.Generation(change_counter: 9, page_count: 1, wal_salt: null, wal_frame: 0), format: format, page_count: 1, overlay: snap_b.overlay, frames: {}, wal_path: null)
  let opened_d = sim_open(io, store3, p"stale.db", model.OpenOptions())?
  let wrong_counter = pager.commit(io, lock.State(store: opened_d.store, handle: opened_d.handle, level: transaction.Unlocked), wrong_counter_snap, lim(10), transaction.SyncFull)
  expect_unit(wrong_counter.result, KindBusySnapshot, "a wrong change counter is BusySnapshot")
  let released_d = lock.unlock(io, wrong_counter.state, transaction.Unlocked)
  let store4 = released_d.state.store

  let wrong_pages_snap = page.Snapshot(path: null, base: page.Generation(change_counter: 2, page_count: 5, wal_salt: null, wal_frame: 0), format: format, page_count: 1, overlay: snap_b.overlay, frames: {}, wal_path: null)
  let opened_e = sim_open(io, store4, p"stale.db", model.OpenOptions())?
  let wrong_pages = pager.commit(io, lock.State(store: opened_e.store, handle: opened_e.handle, level: transaction.Unlocked), wrong_pages_snap, lim(10), transaction.SyncFull)
  expect_unit(wrong_pages.result, KindBusySnapshot, "a wrong base page count is BusySnapshot")
  let store5 = lock.unlock(io, wrong_pages.state, transaction.Unlocked).state.store
  let final_bytes = sim_file_bytes(io, store5, p"stale.db")?
  assert final_bytes == after_a, "generation failures write nothing"
}

test commit_requires_exclusive_authority { |_|
  let io = model.operations()
  let case = existing_case()?
  let store0 = durable_store(p"busy.db", case.initial)?
  let h1 = sim_open(io, store0, p"busy.db", model.OpenOptions())?
  let h2 = sim_open(io, h1.store, p"busy.db", model.OpenOptions())?
  let shared = lock.lock(io, lock.State(store: h2.store, handle: h1.handle, level: transaction.Unlocked), transaction.Shared)
  assert shared.result is Ok(_), "the first connection takes SHARED"
  let blocked = pager.commit(io, lock.State(store: shared.state.store, handle: h2.handle, level: transaction.Unlocked), case.snapshot, lim(10), transaction.SyncFull)
  expect_unit(blocked.result, KindBusy, "commit while another handle holds SHARED")
  let after_blocked = sim_file_bytes(io, blocked.state.store, p"busy.db")?
  assert after_blocked == case.initial, "a blocked commit writes nothing"
  assert count_op(model.trace(blocked.state.store), model.OpWrite) == 1, "the blocked commit performed no write"

  let released_second = lock.unlock(io, blocked.state, transaction.Unlocked)
  let store1 = released_second.state.store
  let forged = pager.commit(io, lock.State(store: store1, handle: h2.handle, level: transaction.Exclusive), case.snapshot, lim(10), transaction.SyncFull)
  expect_unit(forged.result, KindBusy, "a claimed EXCLUSIVE state without the descriptor lock")
  assert forged.state.level == transaction.Unlocked, "a failed forged claim does not keep a lock level"
  assert sim_file_bytes(io, forged.state.store, p"busy.db")? == case.initial, "a forged authority claim writes nothing"
  let store1_forged = forged.state.store
  let reserved = lock.lock(io, lock.State(store: store1_forged, handle: h1.handle, level: transaction.Shared), transaction.Reserved)
  assert reserved.result is Ok(_), "the first connection takes RESERVED"
  let blocked_reserved = pager.commit(io, lock.State(store: reserved.state.store, handle: h2.handle, level: transaction.Unlocked), case.snapshot, lim(10), transaction.SyncFull)
  expect_unit(blocked_reserved.result, KindBusy, "commit while another handle holds RESERVED")
  let after_reserved = sim_file_bytes(io, blocked_reserved.state.store, p"busy.db")?
  assert after_reserved == case.initial, "the RESERVED holder blocks the write"
  assert count_op(model.trace(blocked_reserved.state.store), model.OpWrite) == 1, "no write happened under RESERVED"

  let unlocked_first = lock.unlock(io, reserved.state, transaction.Unlocked)
  let store2 = unlocked_first.state.store
  let exclusive = lock.lock(io, lock.State(store: store2, handle: h1.handle, level: transaction.Unlocked), transaction.Shared)
  assert exclusive.result is Ok(_)
  let upgraded = lock.lock(io, exclusive.state, transaction.Exclusive)
  assert upgraded.result is Ok(_), "the first connection takes EXCLUSIVE"
  let blocked_exclusive = pager.commit(io, lock.State(store: upgraded.state.store, handle: h2.handle, level: transaction.Unlocked), case.snapshot, lim(10), transaction.SyncFull)
  expect_unit(blocked_exclusive.result, KindBusy, "commit while another handle holds EXCLUSIVE")
  assert sim_file_bytes(io, blocked_exclusive.state.store, p"busy.db")? == case.initial, "the EXCLUSIVE holder blocks the write"

  let read_only_store = durable_store(p"readonly.db", case.initial)?
  let read_only = sim_open(io, read_only_store, p"readonly.db", model.OpenOptions(writable: false))?
  let read_only_commit = pager.commit(io, lock.State(store: read_only.store, handle: read_only.handle, level: transaction.Unlocked), case.snapshot, lim(10), transaction.SyncFull)
  expect_unit(read_only_commit.result, KindReadOnly, "commit through a read-only handle")
  assert sim_file_bytes(io, read_only_commit.state.store, p"readonly.db")? == case.initial, "a read-only commit changes nothing"
}

test commit_validates_snapshot_before_any_file_operation { |_|
  let io = model.operations()
  let fresh = space.new_database(512)?
  let page1 = source.read_page(fresh, 1)?
  let zero = bytes.zero(512)?
  let opened = sim_open(io, model.new_store(model.Plan(seed: 23, chaos: false)), p"validate.db", model.OpenOptions(create: true))?
  let state = lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked)
  let before = model.trace(state.store).len()

  var frames: Map[Int] = {}
  frames["1"] = 1
  let wal_frames = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: fresh.overlay, frames: frames, wal_path: null)
  let frames_call = pager.commit(io, state, wal_frames, lim(10), transaction.SyncFull)
  expect_unit(frames_call.result, KindUnsupported, "WAL frames")
  assert model.trace(frames_call.state.store).len() == before, "WAL frames fail before file operations"

  let wal_salt = page.Snapshot(path: null, base: page.Generation(change_counter: 1, page_count: 1, wal_salt: bytes.from_text("salt"), wal_frame: 0), format: fresh.format, page_count: 1, overlay: fresh.overlay, frames: {}, wal_path: null)
  let salt_call = pager.commit(io, state, wal_salt, lim(10), transaction.SyncFull)
  expect_unit(salt_call.result, KindUnsupported, "WAL salt")
  assert model.trace(salt_call.state.store).len() == before, "a WAL salt fails before file operations"

  let wal_frame = page.Snapshot(path: null, base: page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 4), format: fresh.format, page_count: 1, overlay: fresh.overlay, frames: {}, wal_path: null)
  let frame_call = pager.commit(io, state, wal_frame, lim(10), transaction.SyncFull)
  expect_unit(frame_call.result, KindUnsupported, "WAL frame number")
  assert model.trace(frame_call.state.store).len() == before, "a WAL frame number fails before file operations"

  var bad_key: Map[Bytes] = {}
  bad_key["01"] = page1
  let key_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: bad_key, frames: {}, wal_path: null)
  let key_call = pager.commit(io, state, key_snap, lim(10), transaction.SyncFull)
  expect_unit(key_call.result, KindMisuse, "malformed overlay key")
  assert model.trace(key_call.state.store).len() == before, "a malformed key fails before file operations"

  var outside: Map[Bytes] = {}
  outside["2"] = zero
  let outside_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: outside, frames: {}, wal_path: null)
  expect_unit(pager.commit(io, state, outside_snap, lim(10), transaction.SyncFull).result, KindMisuse, "overlay page outside the snapshot")

  var lock_page_overlay: Map[Bytes] = {}
  lock_page_overlay["2097153"] = zero
  let lock_page_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 2097153, overlay: lock_page_overlay, frames: {}, wal_path: null)
  expect_unit(pager.commit(io, state, lock_page_snap, lim(10), transaction.SyncFull).result, KindMisuse, "lock-byte page in overlay")

  var short_overlay: Map[Bytes] = {}
  short_overlay["1"] = page1[..256]
  let short_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: short_overlay, frames: {}, wal_path: null)
  expect_unit(pager.commit(io, state, short_snap, lim(10), transaction.SyncFull).result, KindMisuse, "short overlay page")

  var missing_page1: Map[Bytes] = {}
  missing_page1["2"] = zero
  let missing_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 2, overlay: missing_page1, frames: {}, wal_path: null)
  let missing_call = pager.commit(io, state, missing_snap, lim(10), transaction.SyncFull)
  expect_unit(missing_call.result, KindMisuse, "overlay without page 1")
  assert model.trace(missing_call.state.store).len() == before, "a missing page 1 fails before file operations"

  let decoded = header.decode(page1[..100])?
  var mismatched = decoded
  mismatched.page_count = 2
  let mismatched_prefix = header.encode(mismatched)?
  var mismatch_overlay: Map[Bytes] = {}
  mismatch_overlay["1"] = bytes.concat([mismatched_prefix, page1[100..]])
  let mismatch_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: mismatch_overlay, frames: {}, wal_path: null)
  expect_unit(pager.commit(io, state, mismatch_snap, lim(10), transaction.SyncFull).result, KindMisuse, "overlay header page count mismatch")

  let wal_page1 = patched_byte(patched_byte(page1, 18, 2)?, 19, 2)?
  var wal_mode_overlay: Map[Bytes] = {}
  wal_mode_overlay["1"] = wal_page1
  let wal_mode_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: wal_mode_overlay, frames: {}, wal_path: null)
  let wal_mode_call = pager.commit(io, state, wal_mode_snap, lim(10), transaction.SyncFull)
  expect_unit(wal_mode_call.result, KindUnsupported, "WAL-mode header")
  assert model.trace(wal_mode_call.state.store).len() == before, "a WAL-mode header fails before file operations"

  var two_overlay: Map[Bytes] = {}
  two_overlay["1"] = page1
  two_overlay["2"] = zero
  let two_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 2, overlay: two_overlay, frames: {}, wal_path: null)
  let limited = pager.commit(io, state, two_snap, lim(1), transaction.SyncFull)
  match limited.result {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "dirty_pages", "the overlay limit names dirty_pages"
    else => assert false, "an overlay above dirty_pages is ResourceLimit"
  }
  assert model.trace(limited.state.store).len() == before, "the overlay limit fails before file operations"

  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let auto_page1 = patched_u32(page1, 52, 1)?
  var auto_overlay: Map[Bytes] = {}
  auto_overlay["1"] = auto_page1
  let auto_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 1, overlay: auto_overlay, frames: {}, wal_path: null)
  let auto_store = durable_store(p"auto.db", page1)?
  let auto_opened = sim_open(io, auto_store, p"auto.db", model.OpenOptions())?
  let auto_call = pager.commit(io, lock.State(store: auto_opened.store, handle: auto_opened.handle, level: transaction.Unlocked), auto_snap, lim(10), transaction.SyncFull)
  match auto_call.result {
    Ok(_) => {}
    Err(error) => assert false, f"auto-vacuum commit failed: {error.message}"
  }
  let auto_bytes = sim_file_bytes(io, auto_call.state.store, p"auto.db")?
  assert auto_bytes.len() == 512, "the committed auto-vacuum database is one page"
  let auto_header = header.decode(auto_bytes[..100])?
  assert auto_header.largest_root_page == 1 and auto_header.incremental_vacuum == 0, "the committed header keeps SQLite's auto-vacuum marker"
  assert auto_header.change_counter == 2 and auto_header.version_valid_for == 2 and auto_header.page_count == 1, "the auto-vacuum commit records the next generation"
  let auto_host = dir / "auto.db"
  host_write(auto_host, auto_bytes)?
  {
    let db = sqlite.open(auto_host)?
    let mode = db.query("PRAGMA auto_vacuum")?
    let integrity = db.query("PRAGMA integrity_check")?
    assert int_cell(mode.rows[0][0]) == 1, "SQLite reads the committed database as full auto-vacuum"
    assert integrity.rows.len() == 1 and text_cell(integrity.rows[0][0]) == "ok", "SQLite accepts the committed auto-vacuum database"
    let _ = db.execute("CREATE TABLE t(x INTEGER PRIMARY KEY, v TEXT)")?
    let _ = db.execute("INSERT INTO t VALUES (1, 'a'), (2, 'b')")?
    let total = db.query("SELECT sum(x) FROM t")?
    assert int_cell(total.rows[0][0]) == 3, "SQLite writes and reads rows in the committed auto-vacuum database"
    db.close()
  }
}

test commit_grows_truncates_and_rejects_missing_new_pages { |_|
  let io = model.operations()
  let fresh = space.new_database(512)?
  let page1 = source.read_page(fresh, 1)?
  let p2 = page_pattern(20, 512)?
  let p3 = page_pattern(30, 512)?
  let base_header = header.decode(page1[..100])?

  var header3 = base_header
  header3.page_count = 3
  let prefix3 = header.encode(header3)?
  let page1_three = bytes.concat([prefix3, page1[100..]])
  let initial = bytes.concat([page1_three, p2, p3])
  let store0 = durable_store(p"shrink.db", initial)?
  let opened = sim_open(io, store0, p"shrink.db", model.OpenOptions())?

  var header2 = base_header
  header2.page_count = 2
  header2.change_counter = 2
  header2.version_valid_for = 2
  let prefix2 = header.encode(header2)?
  var shrink_overlay: Map[Bytes] = {}
  shrink_overlay["1"] = bytes.concat([prefix2, page1[100..]])
  let shrink_snap = page.Snapshot(path: null, base: page.Generation(change_counter: 1, page_count: 3, wal_salt: null, wal_frame: 0), format: fresh.format, page_count: 2, overlay: shrink_overlay, frames: {}, wal_path: null)
  let shrunk = pager.commit(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), shrink_snap, lim(10), transaction.SyncFull)
  match shrunk.result {
    Ok(_) => {}
    Err(error) => assert false, f"shrink commit failed: {error.message}"
  }
  let after_shrink = sim_file_bytes(io, shrunk.state.store, p"shrink.db")?
  assert after_shrink.len() == 1024, "the file is truncated to the snapshot page count"
  let shrink_header = header.decode(after_shrink[..100])?
  assert shrink_header.page_count == 2 and shrink_header.change_counter == 2 and shrink_header.version_valid_for == 2, "the truncated header records the new generation"
  assert after_shrink[512..1024] == p2, "the surviving second page is unchanged"
  assert count_op(model.trace(shrunk.state.store), model.OpTruncate) == 1, "the commit truncated the file once"

  let grow_ok_store = durable_store(p"grow_ok.db", page1)?
  let grow_ok_open = sim_open(io, grow_ok_store, p"grow_ok.db", model.OpenOptions())?
  var header_two = base_header
  header_two.page_count = 2
  var grow_ok_overlay: Map[Bytes] = {}
  grow_ok_overlay["1"] = bytes.concat([header.encode(header_two)?, page1[100..]])
  grow_ok_overlay["2"] = bytes.zero(512)?
  let grow_ok_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 2, overlay: grow_ok_overlay, frames: {}, wal_path: null)
  let grown = pager.commit(io, lock.State(store: grow_ok_open.store, handle: grow_ok_open.handle, level: transaction.Unlocked), grow_ok_snap, lim(10), transaction.SyncFull)
  match grown.result {
    Ok(_) => {}
    Err(error) => assert false, f"growth commit failed: {error.message}"
  }
  let grown_bytes = sim_file_bytes(io, grown.state.store, p"grow_ok.db")?
  assert grown_bytes.len() == 1024, "growth writes the new page and extends the file"
  let grown_header = header.decode(grown_bytes[..100])?
  assert grown_header.page_count == 2 and grown_header.change_counter == 2 and grown_header.version_valid_for == 2, "the grown header records two pages"
  assert grown_bytes[512..1024] == bytes.zero(512)?, "the grown page is the overlay image"

  let grow_store = durable_store(p"grow.db", page1)?
  let grow_open = sim_open(io, grow_store, p"grow.db", model.OpenOptions())?
  var grow_header = base_header
  grow_header.page_count = 3
  let grow_prefix = header.encode(grow_header)?
  var grow_overlay: Map[Bytes] = {}
  grow_overlay["1"] = bytes.concat([grow_prefix, page1[100..]])
  let grow_snap = page.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: 3, overlay: grow_overlay, frames: {}, wal_path: null)
  let grow_call = pager.commit(io, lock.State(store: grow_open.store, handle: grow_open.handle, level: transaction.Unlocked), grow_snap, lim(10), transaction.SyncFull)
  expect_unit(grow_call.result, KindCorrupt, "missing new overlay pages")
  let grow_after = sim_file_bytes(io, grow_call.state.store, p"grow.db")?
  assert grow_after == page1, "the refused growth writes nothing"
  assert count_op(model.trace(grow_call.state.store), model.OpWrite) == 1, "only the setup write happened"
}

test fault_model_short_writes_and_errors_are_bounded { |_|
  let io = model.operations()
  let case = existing_case()?
  let baseline = run_existing(case, p"fault.db", model.Plan(seed: 21, chaos: false), transaction.SyncFull)?
  match baseline.result {
    Ok(_) => {}
    Err(error) => assert false, f"baseline commit failed: {error.message}"
  }
  let baseline_trace = model.trace(baseline.store)
  let setup_steps = 6
  var commit_steps: List[Int] = []
  var write_steps: List[Int] = []
  for entry in baseline_trace {
    if entry.step > setup_steps {
      commit_steps += [entry.step]
      if entry.operation == model.OpWrite {
        write_steps += [entry.step]
      }
    }
  }
  assert commit_steps.len() == 9, f"baseline commit performs nine file operations, has {commit_steps.len()}"
  assert write_steps.len() == 1, "the one-page commit performs one write"
  let new_bytes = sim_file_bytes(io, baseline.store, p"fault.db")?
  let old_bytes = case.initial
  assert new_bytes != old_bytes, "the baseline commit changes the database"

  for step in write_steps {
    let plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: step, fault: model.FaultShort(37))])
    let short_run = run_existing(case, p"fault.db", plan, transaction.SyncFull)?
    match short_run.result {
      Ok(_) => {}
      Err(error) => assert false, f"short write at step {step} should retry: {error.message}"
    }
    let bytes = sim_file_bytes(io, short_run.store, p"fault.db")?
    assert bytes == new_bytes, "a short write retries the remaining bytes"
    assert count_op(model.trace(short_run.store), model.OpWrite) == 3, "the short write performed a second write for the remainder"
  }

  let zero_plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: write_steps[0], fault: model.FaultShort(0))])
  let zero_run = run_existing(case, p"fault.db", zero_plan, transaction.SyncFull)?
  expect_unit(zero_run.result, KindIo, "a zero-length short write makes no progress")
  match zero_run.result {
    Err(error) => assert failure.result_code(error).primary == 10, "no progress reports SQLITE_IOERR"
    Ok(_) => assert false
  }

  let short_elsewhere = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: commit_steps[4], fault: model.FaultShort(1))])
  let elsewhere_run = run_existing(case, p"fault.db", short_elsewhere, transaction.SyncFull)?
  match elsewhere_run.result {
    Ok(_) => {}
    Err(error) => assert false, f"FaultShort on a non-write operation has no effect: {error.message}"
  }
  assert sim_file_bytes(io, elsewhere_run.store, p"fault.db")? == new_bytes, "FaultShort on a non-write operation still commits"

  for step in commit_steps {
    let eio_plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: step, fault: model.FaultEio)])
    let eio_run = run_existing(case, p"fault.db", eio_plan, transaction.SyncFull)?
    expect_unit(eio_run.result, KindIo, f"EIO at step {step}")
    match eio_run.result {
      Err(error) => assert failure.result_code(error).primary == 10, "EIO maps to SQLITE_IOERR"
      Ok(_) => assert false
    }
    let full_plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: step, fault: model.FaultFull)])
    let full_run = run_existing(case, p"fault.db", full_plan, transaction.SyncFull)?
    expect_unit(full_run.result, KindFull, f"ENOSPC at step {step}")
    match full_run.result {
      Err(error) => assert failure.result_code(error).primary == 13, "ENOSPC maps to SQLITE_FULL"
      Ok(_) => assert false
    }
  }

  let capacity_plan = model.Plan(seed: 21, chaos: false, capacity: 100)
  let capacity_open = sim_open(io, model.new_store(capacity_plan), p"capacity.db", model.OpenOptions(create: true))?
  let fresh = space.new_database(512)?
  let capacity = pager.commit(io, lock.State(store: capacity_open.store, handle: capacity_open.handle, level: transaction.Unlocked), fresh, lim(10), transaction.SyncFull)
  expect_unit(capacity.result, KindFull, "capacity exhaustion while writing")
  match capacity.result {
    Err(error) => assert failure.result_code(error).primary == 13, "capacity exhaustion maps to SQLITE_FULL"
    Ok(_) => assert false
  }
}

test fault_model_crashes_keep_the_durable_boundary { |_|
  let io = model.operations()
  let case = existing_case()?
  let baseline = run_existing(case, p"crash.db", model.Plan(seed: 21, chaos: false), transaction.SyncFull)?
  assert baseline.result is Ok(_), "baseline commit succeeds"
  let baseline_trace = model.trace(baseline.store)
  var commit_steps: List[Int] = []
  for entry in baseline_trace {
    if entry.step > 6 { commit_steps += [entry.step] }
  }
  let last_step = commit_steps[commit_steps.len() - 1]
  let new_bytes = sim_file_bytes(io, baseline.store, p"crash.db")?
  let old_bytes = case.initial

  let external_crash = model.crash(baseline.store)?
  assert sim_file_bytes(io, external_crash, p"crash.db")? == new_bytes, "a commit reported done survives an external crash"

  for step in commit_steps {
    let before_plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: step, fault: model.FaultCrashBefore)])
    let before_run = run_existing(case, p"crash.db", before_plan, transaction.SyncFull)?
    expect_unit(before_run.result, KindIo, f"crash before step {step}")
    let before_recovered = model.crash(before_run.store)?
    let before_bytes = sim_file_bytes(io, before_recovered, p"crash.db")?
    assert before_bytes == old_bytes, f"a crash before step {step} leaves the old database"

    let after_plan = model.Plan(seed: 21, chaos: false, injections: [model.Injection(step: step, fault: model.FaultCrashAfter)])
    let after_run = run_existing(case, p"crash.db", after_plan, transaction.SyncFull)?
    let after_recovered = model.crash(after_run.store)?
    let after_bytes = sim_file_bytes(io, after_recovered, p"crash.db")?
    if step == last_step {
      assert after_run.result is Ok(_), "a crash after the final sync keeps the commit reported done"
      assert after_bytes == new_bytes, "the reported commit survives the crash"
    } else {
      expect_unit(after_run.result, KindIo, f"crash after step {step}")
      assert after_bytes == old_bytes, f"an unfinished commit after step {step} leaves the old database"
    }
  }

  let no_sync = run_existing(case, p"nosync.db", model.Plan(seed: 21, chaos: false), transaction.SyncOff)?
  assert no_sync.result is Ok(_), "a SyncOff commit reports success"
  let lost = model.crash(no_sync.store)?
  assert sim_file_bytes(io, lost, p"nosync.db")? == old_bytes, "a SyncOff commit is not durable across a crash"
  assert count_op(model.trace(no_sync.store), model.OpSync) == 1, "SyncOff skips the commit sync after setup"
}

test commit_interoperates_with_sqlite { |_|
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let io = model.operations()
  let fresh = space.new_database(512)?
  let opened = sim_open(io, model.new_store(model.Plan(seed: 31, chaos: false)), p"new.db", model.OpenOptions(create: true))?
  let call = pager.commit(io, lock.State(store: opened.store, handle: opened.handle, level: transaction.Unlocked), fresh, lim(10), transaction.SyncFull)
  match call.result {
    Ok(_) => {}
    Err(error) => assert false, f"fresh commit failed: {error.message}"
  }
  let data = sim_file_bytes(io, call.state.store, p"new.db")?
  let host_new = dir / "new.db"
  host_write(host_new, data)?
  {
    let db = sqlite.open(host_new)?
    let integrity = db.query("PRAGMA integrity_check")?
    assert integrity.rows.len() == 1 and text_cell(integrity.rows[0][0]) == "ok", "SQLite accepts a database the pager created"
    let _ = db.execute("CREATE TABLE t(x)")?
    let _ = db.execute("INSERT INTO t VALUES (1), (2), (3)")?
    let total = db.query("SELECT sum(x) FROM t")?
    assert int_cell(total.rows[0][0]) == 6, "SQLite writes and reads rows in the pager-created database"
    db.close()
  }

  let host_existing = dir / "existing.db"
  {
    let db = sqlite.open(host_existing)?
    let _ = db.execute("CREATE TABLE t(x)")?
    let _ = db.execute("INSERT INTO t VALUES (10), (20)")?
    db.close()
  }
  let original = host_existing.read_bytes()?
  let snapshot = source.open_quiescent(host_existing)?
  let changed = space.set_schema_cookie(snapshot, 77)?
  let store0 = durable_store(p"existing.db", original)?
  let opened2 = sim_open(io, store0, p"existing.db", model.OpenOptions())?
  let call2 = pager.commit(io, lock.State(store: opened2.store, handle: opened2.handle, level: transaction.Unlocked), changed, lim(10), transaction.SyncFull)
  match call2.result {
    Ok(_) => {}
    Err(error) => assert false, f"existing commit failed: {error.message}"
  }
  let updated = sim_file_bytes(io, call2.state.store, p"existing.db")?
  host_write(host_existing, updated)?
  {
    let db = sqlite.open(host_existing)?
    let integrity = db.query("PRAGMA integrity_check")?
    assert integrity.rows.len() == 1 and text_cell(integrity.rows[0][0]) == "ok", "SQLite integrity_check is ok after an overlay commit"
    let version = db.query("PRAGMA schema_version")?
    assert int_cell(version.rows[0][0]) == 77, "SQLite sees the committed schema cookie"
    let total = db.query("SELECT sum(x) FROM t")?
    assert int_cell(total.rows[0][0]) == 30, "SQLite's rows survive the pager commit"
    db.close()
  }
}
