##! Reference tests for the host implementation of the fault-model file operations over XSH open-file handles: descriptor-bound reads, writes, truncates, syncs, identities and byte-range locks, session descriptors, path rename and replacement not redirecting I/O, operating-system errno preservation, randomized agreement with the deterministic model, and agreement with SQLite 3.54.1 on database copies and lock states.

use src.contracts.session
use src.io.file as hostfile
use src.io.model as model
use sqlite

type Stats = {comparisons: Int, disagreements: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type FailureView = {kind: Str, code: Int}
type Panel = {sim: model.Handle, host: model.Handle, writable: Bool}
type Slot = {name: Str, sim: Path, host: Path}
type OpenChecked = {stats: Stats, sim: model.Handle?, host: model.Handle?}
type ModelOpen = {stats: Stats, sim_store: model.Store, sim: model.Handle?, host: model.Handle?}
type ModelCheckpoint = {stats: Stats, sim_store: model.Store}
type ModelPanelCheck = {stats: Stats, sim_store: model.Store}

const SQLITE_RESERVED_BYTE = 1073741825
const SQLITE_SHARED_FIRST = 1073741826
const SQLITE_SHARED_SIZE = 510

pure zero_stats() -> Stats {
  Stats(comparisons: 0, disagreements: 0)
}

pure merge_stats(left: Stats, right: Stats) -> Stats {
  Stats(comparisons: left.comparisons + right.comparisons, disagreements: left.disagreements + right.disagreements)
}

proc note(stats: Stats, ok: Bool, label: Str, detail: Str) -> Stats {
  var next = Stats(comparisons: stats.comparisons + 1, disagreements: stats.disagreements)
  if !ok {
    next.disagreements += 1
    print f"mismatch {label}: {detail}"
  }
  next
}

proc check_bool(stats: Stats, label: Str, actual: Bool, expected: Bool) -> Stats {
  note(stats, actual == expected, label, f"expected {expected} actual {actual}")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

proc check_str(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, expected == actual, label, f"expected [{expected}] actual [{actual}]")
}

proc check_bytes(stats: Stats, label: Str, expected: Bytes, actual: Bytes) -> Stats {
  if expected.hex() == actual.hex() {
    return note(stats, true, label, "")
  }
  var first = -1
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(n) {
    if first < 0 and (expected.byte_at(i) ?? -1) != (actual.byte_at(i) ?? -2) {
      first = i
    }
  }
  note(stats, false, label, f"lengths {expected.len()} {actual.len()} first byte diff {first}")
}

pure error_view(error: model.IoError) -> FailureView {
  match error {
    model.IoError.Device {code, ..} => FailureView(kind: "Device", code: code)
    model.IoError.Full {code, ..} => FailureView(kind: "Full", code: code)
    model.IoError.WouldBlock {code, ..} => FailureView(kind: "WouldBlock", code: code)
    model.IoError.Closed {code, ..} => FailureView(kind: "Closed", code: code)
    model.IoError.ReadOnly {code, ..} => FailureView(kind: "ReadOnly", code: code)
    model.IoError.NotFound {code, ..} => FailureView(kind: "NotFound", code: code)
    model.IoError.Exists {code, ..} => FailureView(kind: "Exists", code: code)
    model.IoError.Invalid {code, ..} => FailureView(kind: "Invalid", code: code)
    model.IoError.Unsupported {code, ..} => FailureView(kind: "Unsupported", code: code)
    model.IoError.Crashed {code, ..} => FailureView(kind: "Crashed", code: code)
  }
}

proc note_error(stats: Stats, label: Str, error: model.IoError, kind: Str, code: Int) -> Stats {
  let view = error_view(error)
  var next = check_str(stats, label + ".kind", kind, view.kind)
  next = check_int(next, label + ".code", code, view.code)
  next
}

pure cell_key(cell: SqlCell) -> Str {
  let anycell: Any = cell
  if anycell == null {
    "n"
  } else if anycell is Int {
    "i:" + f"{anycell}"
  } else if anycell is Float {
    "r:" + f"{anycell}"
  } else if anycell is Str {
    "t:" + anycell
  } else if anycell is Bytes {
    "b:" + anycell.hex()
  } else {
    "?"
  }
}

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

pure is_host_handle(handle: model.Handle) -> Bool {
  match handle {
    model.HostHandle(_) => true
    else => false
  }
}

proc compare_unit_result(stats: Stats, label: Str, sim_result: Result[Unit, model.IoError], host_result: Result[Unit, model.IoError]) -> Stats {
  match sim_result {
    Ok(_) => match host_result {
      Ok(_) => check_bool(stats, label + ".ok", true, true)
      Err(host_error) => note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded")
    }
    Err(sim_error) => match host_result {
      Ok(_) => note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}")
      Err(host_error) => check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind)
    }
  }
}

proc compare_count_result(stats: Stats, label: Str, sim_result: Result[Int, model.IoError], host_result: Result[Int, model.IoError]) -> Stats {
  match sim_result {
    Ok(sim_value) => match host_result {
      Ok(host_value) => check_int(stats, label + ".value", sim_value, host_value)
      Err(host_error) => note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded")
    }
    Err(sim_error) => match host_result {
      Ok(_) => note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}")
      Err(host_error) => check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind)
    }
  }
}

proc compare_bytes_result(stats: Stats, label: Str, sim_result: Result[Bytes, model.IoError], host_result: Result[Bytes, model.IoError]) -> Stats {
  match sim_result {
    Ok(sim_value) => match host_result {
      Ok(host_value) => check_bytes(stats, label + ".value", sim_value, host_value)
      Err(host_error) => note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded")
    }
    Err(sim_error) => match host_result {
      Ok(_) => note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}")
      Err(host_error) => check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind)
    }
  }
}

proc compare_bool_result(stats: Stats, label: Str, sim_result: Result[Bool, model.IoError], host_result: Result[Bool, model.IoError]) -> Stats {
  match sim_result {
    Ok(sim_value) => match host_result {
      Ok(host_value) => check_bool(stats, label + ".value", host_value, sim_value)
      Err(host_error) => note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded")
    }
    Err(sim_error) => match host_result {
      Ok(_) => note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}")
      Err(host_error) => check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind)
    }
  }
}

proc compare_identity_result(stats: Stats, label: Str, sim_result: Result[model.FileIdentity, model.IoError], host_result: Result[model.FileIdentity, model.IoError]) -> Stats {
  match sim_result {
    Ok(_) => match host_result {
      Ok(_) => check_bool(stats, label + ".ok", true, true)
      Err(host_error) => note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded")
    }
    Err(sim_error) => match host_result {
      Ok(_) => note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}")
      Err(host_error) => check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind)
    }
  }
}

proc compare_open_result(stats: Stats, label: Str, sim_result: Result[model.Handle, model.IoError], host_result: Result[model.Handle, model.IoError]) -> OpenChecked {
  match sim_result {
    Ok(sim_handle) => match host_result {
      Ok(host_handle) => OpenChecked(stats: check_bool(stats, label + ".ok", true, true), sim: sim_handle, host: host_handle)
      Err(host_error) => OpenChecked(stats: note(stats, false, label, f"host failed {error_view(host_error).kind} but model succeeded"), sim: null, host: null)
    }
    Err(sim_error) => match host_result {
      Ok(_) => OpenChecked(stats: note(stats, false, label, f"host succeeded but model failed {error_view(sim_error).kind}"), sim: null, host: null)
      Err(host_error) => OpenChecked(stats: check_str(stats, label + ".error", error_view(sim_error).kind, error_view(host_error).kind), sim: null, host: null)
    }
  }
}

proc model_open(sim_io: model.Ops, sim_store_in: model.Store, host_io: model.Ops, host_store: model.Store, sim_path: Path, host_path: Path, options: model.OpenOptions, label: Str, stats_in: Stats) -> ModelOpen {
  let sim_call = sim_io.open(sim_store_in, sim_path, options)
  let host_call = host_io.open(host_store, host_path, options)
  let checked = compare_open_result(stats_in, label, sim_call.result, host_call.result)
  ModelOpen(stats: checked.stats, sim_store: sim_call.store, sim: checked.sim, host: checked.host)
}

proc add_panel(panels_in: List[Panel], opened: ModelOpen, writable: Bool) -> List[Panel] {
  var panels = panels_in
  let maybe_sim = opened.sim
  if maybe_sim != null {
    let sim_handle = maybe_sim
    let maybe_host = opened.host
    if maybe_host != null {
      let host_handle = maybe_host
      panels += [Panel(sim: sim_handle, host: host_handle, writable: writable)]
    }
  }
  panels
}

proc writable_panels(panels: List[Panel]) -> List[Panel] {
  var selected: List[Panel] = []
  for panel in panels {
    if panel.writable { selected += [panel] }
  }
  selected
}

proc check_basics(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let basic = dir / "basic.bin"
  let moved = dir / "basic_moved.bin"
  let open_call = io.open(store, basic, model.OpenOptions(create: true))
  let handle = open_call.result?
  stats = check_bool(stats, "basic.handle.is_host", is_host_handle(handle), true)
  let write_call = io.write(store, handle, 0, bytes.from_text("hello world"))
  stats = check_int(stats, "basic.write.count", 11, write_call.result?)
  stats = check_bytes(stats, "basic.path.contents", bytes.from_text("hello world"), basic.read_bytes()?)
  stats = check_int(stats, "basic.size.initial", 11, io.size(store, handle).result?)
  stats = check_bytes(stats, "basic.read.head", bytes.from_text("hello"), io.read(store, handle, 0, 5).result?)
  stats = check_bytes(stats, "basic.read.middle", bytes.from_text("world"), io.read(store, handle, 6, 5).result?)
  stats = check_bytes(stats, "basic.read.short_eof", bytes.from_text("world"), io.read(store, handle, 6, 50).result?)
  stats = check_bytes(stats, "basic.read.past_eof", bytes.from_text(""), io.read(store, handle, 20, 5).result?)
  let _ = io.write(store, handle, 6, bytes.from_text("X")).result?
  stats = check_bytes(stats, "basic.write.in_place", bytes.from_text("hello Xorld"), io.read(store, handle, 0, 11).result?)
  let _ = io.write(store, handle, 13, bytes.from_text("!")).result?
  stats = check_int(stats, "basic.write.extends.size", 14, io.size(store, handle).result?)
  stats = check_bytes(stats, "basic.write.gap.zeroes", bytes.from_ints([0, 0, 33])?, io.read(store, handle, 11, 3).result?)
  stats = check_bytes(stats, "basic.path.after_gap", bytes.from_text("hello Xorld"), (basic.read_bytes()?)[0..11])
  let identity_call = io.identity(store, handle)
  let identity = identity_call.result?
  let original_stat = fs.stat(basic)?
  stats = check_int(stats, "basic.identity.dev", original_stat.dev, identity.dev)
  stats = check_int(stats, "basic.identity.ino", original_stat.ino, identity.ino)
  let _ = io.sync(store, handle).result?

  let rename_call = io.rename(store, basic, moved, model.RenameNoReplace)
  match rename_call.result {
    Ok(_) => stats = check_bool(stats, "basic.rename.ok", true, true)
    Err(error) => stats = note_error(stats, "basic.rename", error, "NotFound", 2)
  }
  stats = check_bool(stats, "basic.rename.old_missing", basic.exists() ?? true, false)
  stats = check_bytes(stats, "basic.rename.moved.contents", bytes.from_text("hello Xorld"), (moved.read_bytes()?)[0..11])
  stats = check_bytes(stats, "basic.rename.handle.read", bytes.from_text("hello Xorld"), io.read(store, handle, 0, 11).result?)
  let moved_identity = io.identity(store, handle).result?
  let moved_stat = fs.stat(moved)?
  stats = check_int(stats, "basic.rename.identity.dev", moved_stat.dev, moved_identity.dev)
  stats = check_int(stats, "basic.rename.identity.ino", moved_stat.ino, moved_identity.ino)

  let replacement_call = io.open(store, basic, model.OpenOptions(create: true))
  let replacement_handle = replacement_call.result?
  let _ = io.write(store, replacement_handle, 0, bytes.from_text("new")).result?
  let _ = io.write(store, handle, 0, bytes.from_text("H")).result?
  stats = check_bytes(stats, "basic.rename.handle.write", bytes.from_text("Hello Xorld"), io.read(store, handle, 0, 11).result?)
  stats = check_bytes(stats, "basic.replace.old_path", bytes.from_text("new"), io.read(store, replacement_handle, 0, 10).result?)
  stats = check_bytes(stats, "basic.replace.old_path.fs", bytes.from_text("new"), basic.read_bytes()?)
  stats = check_bytes(stats, "basic.rename.moved.after_write", bytes.concat([bytes.from_text("Hello Xorld"), bytes.from_ints([0, 0, 33])?]), moved.read_bytes()?)

  let unlink_call = io.unlink(store, moved)
  match unlink_call.result {
    Ok(_) => stats = check_bool(stats, "basic.unlink.ok", true, true)
    Err(error) => stats = note_error(stats, "basic.unlink", error, "NotFound", 2)
  }
  stats = check_bool(stats, "basic.unlink.missing", moved.exists() ?? true, false)
  let _ = io.write(store, handle, 0, bytes.from_text("!")).result?
  stats = check_bytes(stats, "basic.unlink.handle.read", bytes.from_text("!ello Xorld"), io.read(store, handle, 0, 11).result?)
  let unlinked_identity = io.identity(store, handle).result?
  stats = check_int(stats, "basic.unlink.identity.dev", identity.dev, unlinked_identity.dev)
  stats = check_int(stats, "basic.unlink.identity.ino", identity.ino, unlinked_identity.ino)
  stats = check_int(stats, "basic.unlink.size", 14, io.size(store, handle).result?)
  let _ = io.close(store, handle).result?
  let _ = io.close(store, replacement_handle).result?

  let trunc = dir / "trunc.bin"
  let trunc_call = io.open(store, trunc, model.OpenOptions(create: true))
  let trunc_handle = trunc_call.result?
  let _ = io.write(store, trunc_handle, 0, bytes.from_text("abcdef")).result?
  let _ = io.truncate(store, trunc_handle, 3).result?
  stats = check_bytes(stats, "basic.truncate.shrink", bytes.from_text("abc"), io.read(store, trunc_handle, 0, 10).result?)
  stats = check_int(stats, "basic.truncate.shrink.size", 3, io.size(store, trunc_handle).result?)
  let _ = io.truncate(store, trunc_handle, 6).result?
  stats = check_bytes(stats, "basic.truncate.extend", bytes.from_ints([97, 98, 99, 0, 0, 0])?, io.read(store, trunc_handle, 0, 10).result?)
  stats = check_int(stats, "basic.truncate.extend.size", 6, io.size(store, trunc_handle).result?)
  let _ = io.close(store, trunc_handle).result?
  Ok(stats)
}

proc check_session(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let path_a = dir / "session_a.bin"
  let path_b = dir / "session_b.bin"
  let file = fs.open_file(path_a, create: true)?
  file.write_at(0, "session")?
  let held = session.Session(path: path_a, database: file, wal_index: null)
  let io = hostfile.host_operations()
  let store = model.HostStore
  let other_open = io.open(store, path_a, model.OpenOptions())
  let other = other_open.result?
  let _ = fs.set_range(held.database, 0, 4, .Exclusive)?
  stats = check_bool(stats, "session.lock.blocks.other", io.blocked(store, other, 2, 1, model.RangeShared).result?, true)
  let _ = fs.set_range(held.database, 0, 4, .Unlocked)?
  stats = check_bool(stats, "session.lock.release", io.blocked(store, other, 2, 1, model.RangeShared).result?, false)
  let _ = io.rename(store, path_a, path_b, model.RenameNoReplace).result?
  stats = check_bool(stats, "session.rename.old_missing", path_a.exists() ?? true, false)
  stats = check_bytes(stats, "session.rename.descriptor_read", bytes.from_text("session"), held.database.read_at(0, 16)?)
  held.database.write_at(0, "S")?
  stats = check_bytes(stats, "session.rename.descriptor_write", bytes.from_text("Session"), path_b.read_bytes()?)
  let replacement = fs.open_file(path_a, create: true, exclusive: true)?
  replacement.write_at(0, "other")?
  let descriptor_identity = held.database.identity()?
  let moved_stat = fs.stat(path_b)?
  stats = check_int(stats, "session.identity.dev", moved_stat.dev, descriptor_identity.dev)
  stats = check_int(stats, "session.identity.ino", moved_stat.ino, descriptor_identity.ino)
  held.database.write_at(0, "!")?
  stats = check_bytes(stats, "session.replace.not_redirected", bytes.from_text("other"), path_a.read_bytes()?)
  stats = check_bytes(stats, "session.replace.moved_changed", bytes.from_text("!ession"), path_b.read_bytes()?)
  replacement.close()?
  held.database.close()?
  let _ = io.close(store, other).result?
  Ok(stats)
}

proc build_oracle_db(db_path: Path) -> Result[Unit] {
  let db = sqlite.open(db_path)?
  let _ = db.execute("PRAGMA page_size=4096")?
  let _ = db.query("PRAGMA journal_mode=DELETE")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, payload BLOB, score REAL)")?
  let _ = db.execute("INSERT INTO t VALUES (1, 'alpha', X'00010203', 1.5)")?
  let _ = db.execute("INSERT INTO t VALUES (2, 'beta', NULL, NULL)")?
  let _ = db.execute("INSERT INTO t VALUES (3, NULL, X'', -2.25)")?
  let _ = db.execute("INSERT INTO t VALUES (4, '', X'FFFE', 0.5)")?
  for i in range(60) {
    let _ = db.execute("INSERT INTO t VALUES (?, ?, ?, ?)", params: [10 + i, f"row-{i}", bytes.from_ints([i, i + 1, i + 2])?, 0.5])?
  }
  db.close()
  Ok(())
}

proc check_query(stats: Stats, label: Str, expected_columns: List[Str], expected_rows: List[List[SqlCell]], actual_columns: List[Str], actual_rows: List[List[SqlCell]]) -> Stats {
  var next = check_int(stats, label + ".columns.len", expected_columns.len(), actual_columns.len())
  var index = 0
  while index < expected_columns.len() and index < actual_columns.len() {
    next = check_str(next, f"{label}.column{index}", expected_columns[index], actual_columns[index])
    index += 1
  }
  next = check_int(next, label + ".rows.len", expected_rows.len(), actual_rows.len())
  var row_index = 0
  while row_index < expected_rows.len() and row_index < actual_rows.len() {
    let expected_row = expected_rows[row_index]
    let actual_row = actual_rows[row_index]
    next = check_int(next, f"{label}.row{row_index}.width", expected_row.len(), actual_row.len())
    var cell_index = 0
    while cell_index < expected_row.len() and cell_index < actual_row.len() {
      next = check_str(next, f"{label}.row{row_index}.cell{cell_index}", cell_key(expected_row[cell_index]), cell_key(actual_row[cell_index]))
      cell_index += 1
    }
    row_index += 1
  }
  next
}

proc check_sqlite_copy(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let oracle_path = dir / "oracle.db"
  let copy_path = dir / "copy.db"
  build_oracle_db(oracle_path)?
  let oracle = sqlite.open(oracle_path, mode: .ReadOnly)?
  let expected_rows = oracle.query("SELECT id, name, payload, score FROM t ORDER BY id")?
  let expected_integrity = oracle.query("PRAGMA integrity_check")?
  oracle.close()?
  let source_bytes = oracle_path.read_bytes()?
  let source_call = io.open(store, oracle_path, model.OpenOptions(writable: false))
  let source_handle = source_call.result?
  let dest_call = io.open(store, copy_path, model.OpenOptions(create: true, exclusive: true))
  let dest_handle = dest_call.result?
  let total = io.size(store, source_handle).result?
  stats = check_int(stats, "sqlite.copy.size_file", source_bytes.len(), total)
  let chunk_size = 2048
  var offset = 0
  var chunks = 0
  while offset < total {
    let want = if total - offset < chunk_size { total - offset } else { chunk_size }
    let read_call = io.read(store, source_handle, offset, chunk_size)
    let chunk = read_call.result?
    stats = check_bytes(stats, f"sqlite.copy.chunk{chunks}", source_bytes[offset..offset + want], chunk)
    let write_call = io.write(store, dest_handle, offset, chunk)
    stats = check_int(stats, f"sqlite.copy.write{chunks}", chunk.len(), write_call.result?)
    offset += chunk.len()
    chunks += 1
    if chunk.len() == 0 { break }
  }
  stats = check_int(stats, "sqlite.copy.chunks", chunks, (total + chunk_size - 1) / chunk_size)
  let _ = io.sync(store, dest_handle).result?
  stats = check_int(stats, "sqlite.copy.size_dest", total, io.size(store, dest_handle).result?)
  let _ = io.close(store, source_handle).result?
  let _ = io.close(store, dest_handle).result?
  stats = check_bytes(stats, "sqlite.copy.file_bytes", source_bytes, copy_path.read_bytes()?)
  let copied = sqlite.open(copy_path, mode: .ReadOnly)?
  let actual_rows = copied.query("SELECT id, name, payload, score FROM t ORDER BY id")?
  let actual_integrity = copied.query("PRAGMA integrity_check")?
  copied.close()?
  stats = check_query(stats, "sqlite.copy.rows", expected_rows.columns, expected_rows.rows, actual_rows.columns, actual_rows.rows)
  stats = check_query(stats, "sqlite.copy.integrity", expected_integrity.columns, expected_integrity.rows, actual_integrity.columns, actual_integrity.rows)
  stats = check_str(stats, "sqlite.copy.integrity.ok", "t:ok", cell_key(actual_integrity.rows[0][0]))
  Ok(stats)
}

proc check_locks(dir: Path, would_block_errno: Int) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let lock_path = dir / "locks.bin"
  lock_path.write("0123456789abcdefghijklmnopqrstuvwxyz")?
  let a_open = io.open(store, lock_path, model.OpenOptions())
  let a = a_open.result?
  let b_open = io.open(store, lock_path, model.OpenOptions())
  let b = b_open.result?
  let _ = io.lock(store, a, 0, 10, model.RangeShared).result?
  let _ = io.lock(store, b, 0, 10, model.RangeShared).result?
  stats = check_bool(stats, "locks.shared.shared.free", io.blocked(store, b, 0, 10, model.RangeShared).result?, false)
  stats = check_bool(stats, "locks.shared.exclusive.blocked", io.blocked(store, b, 0, 10, model.RangeExclusive).result?, true)
  stats = check_bool(stats, "locks.unlocked.never_blocked", io.blocked(store, b, 0, 10, model.RangeUnlocked).result?, false)
  match io.lock(store, b, 0, 10, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "locks.conflict.fails", false, true)
    Err(error) => stats = note_error(stats, "locks.conflict", error, "WouldBlock", would_block_errno)
  }
  let _ = io.lock(store, a, 20, 10, model.RangeExclusive).result?
  stats = check_bool(stats, "locks.range.inside.blocked", io.blocked(store, b, 25, 1, model.RangeShared).result?, true)
  stats = check_bool(stats, "locks.range.end.free", io.blocked(store, b, 30, 10, model.RangeShared).result?, false)
  let _ = io.lock(store, b, 0, 10, model.RangeUnlocked).result?
  let _ = io.lock(store, a, 0, 30, model.RangeExclusive).result?
  stats = check_bool(stats, "locks.extended.blocked", io.blocked(store, b, 5, 1, model.RangeShared).result?, true)
  let _ = io.lock(store, a, 0, 30, model.RangeShared).result?
  stats = check_bool(stats, "locks.downgrade", io.blocked(store, b, 5, 1, model.RangeShared).result?, false)
  let _ = io.lock(store, a, 25, 0, model.RangeExclusive).result?
  stats = check_bool(stats, "locks.zero.reaches.eof", io.blocked(store, b, 100, 1, model.RangeShared).result?, true)
  let _ = io.lock(store, a, 0, 0, model.RangeUnlocked).result?
  stats = check_bool(stats, "locks.zero.released", io.blocked(store, b, 25, 1, model.RangeShared).result?, false)
  let _ = io.lock(store, a, 0, 4, model.RangeExclusive).result?
  match io.lock(store, a, 2, 4, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "locks.same_handle.replace", true, true)
    Err(error) => stats = check_str(stats, "locks.same_handle.replace", "Ok", error_view(error).kind)
  }
  let _ = io.lock(store, a, 0, 0, model.RangeUnlocked).result?
  let _ = io.lock(store, a, 0, 10, model.RangeExclusive).result?
  let c_open = io.open(store, lock_path, model.OpenOptions())
  let c = c_open.result?
  match io.lock(store, c, 0, 10, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "locks.third_handle.conflict", false, true)
    Err(error) => stats = note_error(stats, "locks.third_handle.conflict", error, "WouldBlock", would_block_errno)
  }
  let _ = io.close(store, c).result?
  stats = check_bool(stats, "locks.close_other.keeps", io.blocked(store, b, 0, 10, model.RangeShared).result?, true)
  let _ = io.close(store, a).result?
  stats = check_bool(stats, "locks.close_releases", io.blocked(store, b, 0, 10, model.RangeShared).result?, false)
  match io.lock(store, b, 0, 10, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "locks.after_release.acquired", true, true)
    Err(error) => stats = check_str(stats, "locks.after_release.acquired", "Ok", error_view(error).kind)
  }
  let _ = io.lock(store, b, 0, 0, model.RangeUnlocked).result?
  let _ = io.close(store, b).result?

  let db_path = dir / "sqlite_locks.db"
  let setup = sqlite.open(db_path, busy_timeout: 0ms)?
  let _ = setup.query("PRAGMA journal_mode=DELETE")?
  let _ = setup.execute("CREATE TABLE t(x INTEGER)")?
  let _ = setup.execute("INSERT INTO t VALUES (1)")?
  setup.close()?
  let db_open = io.open(store, db_path, model.OpenOptions())
  let db_handle = db_open.result?
  let s1 = sqlite.open(db_path, busy_timeout: 0ms)?
  let s2 = sqlite.open(db_path, busy_timeout: 0ms)?
  match s1.begin(mode: .Immediate) {
    Ok(_) => stats = check_bool(stats, "sqlite.reserved.started", true, true)
    Err(error) => stats = check_bool(stats, "sqlite.reserved.started", false, true)
  }
  let sqlite_second_blocked = s2.begin(mode: .Immediate) is Err(_)
  stats = check_bool(stats, "sqlite.reserved.sqlite_blocked", sqlite_second_blocked, true)
  let ops_reserved_blocked = io.blocked(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeExclusive).result?
  stats = check_bool(stats, "sqlite.reserved.ops_blocked", ops_reserved_blocked, true)
  stats = check_bool(stats, "sqlite.reserved.agree", ops_reserved_blocked == sqlite_second_blocked, true)
  match io.lock(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "sqlite.reserved.lock_fails", false, true)
    Err(error) => stats = note_error(stats, "sqlite.reserved.lock", error, "WouldBlock", would_block_errno)
  }
  stats = check_bool(stats, "sqlite.reserved.shared_range_blocked", io.blocked(store, db_handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, model.RangeExclusive).result?, true)
  let _ = s1.rollback()?
  let sqlite_second_unblocked = s2.begin(mode: .Immediate) is Ok(_)
  match io.lock(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "sqlite.after_rollback.agree", sqlite_second_unblocked, true)
    Err(error) => stats = note_error(stats, "sqlite.after_rollback.lock", error, "WouldBlock", would_block_errno)
  }
  let _ = io.lock(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeUnlocked).result?
  match s2.rollback() {
    Ok(_) => {}
    Err(_) => {}
  }
  s2.close()?
  let s3 = sqlite.open(db_path, busy_timeout: 0ms)?
  let _ = s3.begin(mode: .Deferred)?
  let _ = s3.query("SELECT x FROM t")?
  stats = check_bool(stats, "sqlite.reader.blocks", io.blocked(store, db_handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, model.RangeExclusive).result?, true)
  match io.lock(store, db_handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "sqlite.reader.lock_fails", false, true)
    Err(error) => stats = note_error(stats, "sqlite.reader.lock", error, "WouldBlock", would_block_errno)
  }
  let _ = s3.rollback()?
  stats = check_bool(stats, "sqlite.reader.released", io.blocked(store, db_handle, SQLITE_SHARED_FIRST, SQLITE_SHARED_SIZE, model.RangeExclusive).result?, false)
  s3.close()?
  let _ = io.lock(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeExclusive).result?
  let s4 = sqlite.open(db_path, busy_timeout: 0ms)?
  let sqlite_under_ops_blocked = s4.begin(mode: .Immediate) is Err(_)
  stats = check_bool(stats, "sqlite.reverse.blocks", sqlite_under_ops_blocked, true)
  let _ = io.lock(store, db_handle, SQLITE_RESERVED_BYTE, 1, model.RangeUnlocked).result?
  let sqlite_after_release = s4.begin(mode: .Immediate) is Ok(_)
  stats = check_bool(stats, "sqlite.reverse.release", sqlite_after_release, true)
  if sqlite_after_release {
    let _ = s4.rollback()?
  }
  s4.close()?
  let _ = io.close(store, db_handle).result?
  Ok(stats)
}

proc check_errors(dir: Path, would_block_errno: Int) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let missing = dir / "errors_missing.bin"
  match io.open(store, missing, model.OpenOptions()).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.missing.open", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.missing.open", error, "NotFound", 2)
  }
  let existing = dir / "errors_existing.bin"
  existing.write("data")?
  match io.open(store, existing, model.OpenOptions(create: true, exclusive: true)).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.exclusive.existing", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.exclusive.existing", error, "Exists", 17)
  }
  match io.open(store, existing, model.OpenOptions(exclusive: true)).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.exclusive.no_create", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.exclusive.no_create", error, "Invalid", 0)
  }
  match io.open(store, dir, model.OpenOptions()).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.open.directory", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.open.directory", error, "Invalid", 0)
  }
  match io.open(store, existing / "child", model.OpenOptions()).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.open.notdir", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.open.notdir", error, "Invalid", 20)
  }
  let ro_open = io.open(store, existing, model.OpenOptions(writable: false))
  let ro = ro_open.result?
  stats = check_bytes(stats, "errors.readonly.read", bytes.from_text("data"), io.read(store, ro, 0, 4).result?)
  match io.write(store, ro, 0, bytes.from_text("no")).result {
    Ok(_) => stats = check_bool(stats, "errors.readonly.write", false, true)
    Err(error) => stats = note_error(stats, "errors.readonly.write", error, "ReadOnly", 9)
  }
  match io.truncate(store, ro, 1).result {
    Ok(_) => stats = check_bool(stats, "errors.readonly.truncate", false, true)
    Err(error) => stats = note_error(stats, "errors.readonly.truncate", error, "ReadOnly", 22)
  }
  stats = check_int(stats, "errors.readonly.unchanged", 4, io.size(store, ro).result?)
  let _ = io.close(store, ro).result?

  let rw_open = io.open(store, existing, model.OpenOptions())
  let rw = rw_open.result?
  match io.read(store, rw, -1, 1).result {
    Ok(_) => stats = check_bool(stats, "errors.read.negative_offset", false, true)
    Err(error) => stats = note_error(stats, "errors.read.negative_offset", error, "Invalid", 0)
  }
  match io.read(store, rw, 0, -1).result {
    Ok(_) => stats = check_bool(stats, "errors.read.negative_length", false, true)
    Err(error) => stats = note_error(stats, "errors.read.negative_length", error, "Invalid", 0)
  }
  match io.read(store, rw, 9223372036854775807, 1).result {
    Ok(_) => stats = check_bool(stats, "errors.read.overflow", false, true)
    Err(error) => stats = note_error(stats, "errors.read.overflow", error, "Invalid", 0)
  }
  match io.write(store, rw, -1, bytes.from_text("x")).result {
    Ok(_) => stats = check_bool(stats, "errors.write.negative_offset", false, true)
    Err(error) => stats = note_error(stats, "errors.write.negative_offset", error, "Invalid", 0)
  }
  match io.truncate(store, rw, -1).result {
    Ok(_) => stats = check_bool(stats, "errors.truncate.negative", false, true)
    Err(error) => stats = note_error(stats, "errors.truncate.negative", error, "Invalid", 0)
  }
  match io.lock(store, rw, -1, 1, model.RangeShared).result {
    Ok(_) => stats = check_bool(stats, "errors.lock.negative_offset", false, true)
    Err(error) => stats = note_error(stats, "errors.lock.negative_offset", error, "Invalid", 0)
  }
  match io.lock(store, rw, 9223372036854775807, 1, model.RangeShared).result {
    Ok(_) => stats = check_bool(stats, "errors.lock.overflow", false, true)
    Err(error) => stats = note_error(stats, "errors.lock.overflow", error, "Invalid", 0)
  }
  match io.blocked(store, rw, 0, -1, model.RangeShared).result {
    Ok(_) => stats = check_bool(stats, "errors.blocked.negative_length", false, true)
    Err(error) => stats = note_error(stats, "errors.blocked.negative_length", error, "Invalid", 0)
  }
  let close_call = io.close(store, rw)
  stats = check_bool(stats, "errors.close.ok", close_call.result is Ok(_), true)
  match io.size(store, rw).result {
    Ok(_) => stats = check_bool(stats, "errors.closed.size", false, true)
    Err(error) => stats = note_error(stats, "errors.closed.size", error, "Closed", 0)
  }
  match io.read(store, rw, 0, 1).result {
    Ok(_) => stats = check_bool(stats, "errors.closed.read", false, true)
    Err(error) => stats = note_error(stats, "errors.closed.read", error, "Closed", 0)
  }
  match io.write(store, rw, 0, bytes.from_text("x")).result {
    Ok(_) => stats = check_bool(stats, "errors.closed.write", false, true)
    Err(error) => stats = note_error(stats, "errors.closed.write", error, "Closed", 0)
  }
  match io.close(store, rw).result {
    Ok(_) => stats = check_bool(stats, "errors.closed.close", false, true)
    Err(error) => stats = note_error(stats, "errors.closed.close", error, "Closed", 0)
  }

  let gone = dir / "errors_gone.bin"
  let missing_dest = dir / "errors_missing_dest.bin"
  match io.unlink(store, gone).result {
    Ok(_) => stats = check_bool(stats, "errors.unlink.missing", false, true)
    Err(error) => stats = note_error(stats, "errors.unlink.missing", error, "NotFound", 2)
  }
  match io.rename(store, gone, missing_dest, model.RenameNoReplace).result {
    Ok(_) => stats = check_bool(stats, "errors.rename.missing", false, true)
    Err(error) => stats = note_error(stats, "errors.rename.missing", error, "NotFound", 2)
  }
  let target = dir / "errors_target.bin"
  target.write("exists")?
  match io.rename(store, existing, target, model.RenameNoReplace).result {
    Ok(_) => stats = check_bool(stats, "errors.rename.existing", false, true)
    Err(error) => stats = note_error(stats, "errors.rename.existing", error, "Exists", 17)
  }
  match io.unlink(store, dir).result {
    Ok(_) => stats = check_bool(stats, "errors.unlink.directory", false, true)
    Err(error) => stats = note_error(stats, "errors.unlink.directory", error, "Invalid", 0)
  }
  match io.sync_dir(store, existing).result {
    Ok(_) => stats = check_bool(stats, "errors.sync_dir.file", false, true)
    Err(error) => stats = note_error(stats, "errors.sync_dir.file", error, "Invalid", 0)
  }
  match io.sync_dir(store, gone).result {
    Ok(_) => stats = check_bool(stats, "errors.sync_dir.missing", false, true)
    Err(error) => stats = note_error(stats, "errors.sync_dir.missing", error, "NotFound", 2)
  }
  match io.sync_dir(store, dir).result {
    Ok(_) => stats = check_bool(stats, "errors.sync_dir.directory", true, true)
    Err(error) => stats = check_str(stats, "errors.sync_dir.directory", "Ok", error_view(error).kind)
  }

  let sim_store = model.new_store(model.Plan(seed: 7, chaos: false))
  match io.open(sim_store, existing, model.OpenOptions()).result {
    Ok(handle) => {
      stats = check_bool(stats, "errors.simulated_store", false, true)
      let _ = io.close(store, handle).result?
    }
    Err(error) => stats = note_error(stats, "errors.simulated_store", error, "Unsupported", 0)
  }
  let host_handle = io.open(store, existing, model.OpenOptions(writable: false)).result?
  match io.size(sim_store, host_handle).result {
    Ok(_) => stats = check_bool(stats, "errors.simulated_store_host_handle", false, true)
    Err(error) => stats = note_error(stats, "errors.simulated_store_host_handle", error, "Unsupported", 0)
  }
  let sim_call = model.operations().open(sim_store, p"simfile", model.OpenOptions(create: true))
  let sim_handle = sim_call.result?
  match io.size(store, sim_handle).result {
    Ok(_) => stats = check_bool(stats, "errors.simulated_handle", false, true)
    Err(error) => stats = note_error(stats, "errors.simulated_handle", error, "Unsupported", 0)
  }
  let lock_a = io.open(store, existing, model.OpenOptions()).result?
  let lock_b = io.open(store, existing, model.OpenOptions()).result?
  let _ = io.lock(store, lock_a, 0, 4, model.RangeExclusive).result?
  match io.lock(store, lock_b, 0, 4, model.RangeExclusive).result {
    Ok(_) => stats = check_bool(stats, "errors.wouldblock", false, true)
    Err(error) => stats = note_error(stats, "errors.wouldblock", error, "WouldBlock", would_block_errno)
  }
  let _ = io.lock(store, lock_a, 0, 0, model.RangeUnlocked).result?
  let _ = io.close(store, lock_a).result?
  let _ = io.close(store, lock_b).result?
  let _ = io.close(store, host_handle).result?
  Ok(stats)
}

proc checkpoint_slots(stats_in: Stats, sim_io: model.Ops, sim_store_in: model.Store, host_io: model.Ops, host_store: model.Store, slots: List[Slot]) -> Result[ModelCheckpoint] {
  var stats = stats_in
  var sim_store = sim_store_in
  for slot in slots {
    let sim_open = sim_io.open(sim_store, slot.sim, model.OpenOptions(writable: false))
    sim_store = sim_open.store
    let host_open = host_io.open(host_store, slot.host, model.OpenOptions(writable: false))
    match sim_open.result {
      Ok(sim_handle) => match host_open.result {
        Ok(host_handle) => {
          stats = check_bool(stats, f"checkpoint.{slot.name}.open", true, true)
          let sim_read = sim_io.read(sim_store, sim_handle, 0, 4096)
          sim_store = sim_read.store
          let host_read = host_io.read(host_store, host_handle, 0, 4096)
          match sim_read.result {
            Ok(sim_bytes) => match host_read.result {
              Ok(host_bytes) => stats = check_bytes(stats, f"checkpoint.{slot.name}.bytes", sim_bytes, host_bytes)
              Err(host_error) => stats = note(stats, false, f"checkpoint.{slot.name}.bytes", f"host failed {error_view(host_error).kind}")
            }
            Err(sim_error) => stats = note(stats, false, f"checkpoint.{slot.name}.read", f"model failed {error_view(sim_error).kind}")
          }
          let sim_size = sim_io.size(sim_store, sim_handle)
          sim_store = sim_size.store
          let host_size = host_io.size(host_store, host_handle)
          match sim_size.result {
            Ok(sim_value) => match host_size.result {
              Ok(host_value) => stats = check_int(stats, f"checkpoint.{slot.name}.size", sim_value, host_value)
              Err(host_error) => stats = note(stats, false, f"checkpoint.{slot.name}.size", f"host failed {error_view(host_error).kind}")
            }
            Err(sim_error) => stats = note(stats, false, f"checkpoint.{slot.name}.size", f"model failed {error_view(sim_error).kind}")
          }
          let sim_close = sim_io.close(sim_store, sim_handle)
          sim_store = sim_close.store
          let host_close = host_io.close(host_store, host_handle)
          stats = compare_unit_result(stats, f"checkpoint.{slot.name}.close", sim_close.result, host_close.result)
        }
        Err(host_error) => stats = note(stats, false, f"checkpoint.{slot.name}.open", f"host failed {error_view(host_error).kind} but model succeeded")
      }
      Err(sim_error) => match host_open.result {
        Ok(host_handle) => {
          stats = note(stats, false, f"checkpoint.{slot.name}.open", f"host succeeded but model failed {error_view(sim_error).kind}")
          let _ = host_io.close(host_store, host_handle)
        }
        Err(host_error) => stats = check_str(stats, f"checkpoint.{slot.name}.open.error", error_view(sim_error).kind, error_view(host_error).kind)
      }
    }
  }
  Ok(ModelCheckpoint(stats: stats, sim_store: sim_store))
}

proc checkpoint_panels(stats_in: Stats, sim_io: model.Ops, sim_store_in: model.Store, host_io: model.Ops, host_store: model.Store, panels: List[Panel]) -> Result[ModelPanelCheck] {
  var stats = stats_in
  var sim_store = sim_store_in
  for panel in panels {
    let sim_read = sim_io.read(sim_store, panel.sim, 0, 4096)
    sim_store = sim_read.store
    let host_read = host_io.read(host_store, panel.host, 0, 4096)
    stats = compare_bytes_result(stats, "panel.read", sim_read.result, host_read.result)
    let sim_blocked = sim_io.blocked(sim_store, panel.sim, 0, 512, model.RangeShared)
    sim_store = sim_blocked.store
    let host_blocked = host_io.blocked(host_store, panel.host, 0, 512, model.RangeShared)
    stats = compare_bool_result(stats, "panel.blocked", sim_blocked.result, host_blocked.result)
  }
  Ok(ModelPanelCheck(stats: stats, sim_store: sim_store))
}

proc check_model_agreement(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let sim_io = model.operations()
  let host_io = hostfile.host_operations()
  let host_store = model.HostStore
  var sim_store = model.new_store(model.Plan(seed: 424242, chaos: false))
  let subdir = dir / "sub"
  subdir.mkdir()?
  let slots = [
    Slot(name: "a", sim: p"a", host: dir / "model_a"),
    Slot(name: "b", sim: p"b", host: dir / "model_b"),
    Slot(name: "c", sim: p"c", host: dir / "model_c"),
    Slot(name: "sub/d", sim: p"sub/d", host: dir / "sub" / "model_d"),
  ]
  var panels: List[Panel] = []

  let o0 = model_open(sim_io, sim_store, host_io, host_store, slots[0].sim, slots[0].host, model.OpenOptions(), "model.open.missing", stats)
  stats = o0.stats
  sim_store = o0.sim_store
  let o1 = model_open(sim_io, sim_store, host_io, host_store, slots[0].sim, slots[0].host, model.OpenOptions(create: true), "model.open.a.create", stats)
  stats = o1.stats
  sim_store = o1.sim_store
  panels = add_panel(panels, o1, true)
  let o2 = model_open(sim_io, sim_store, host_io, host_store, slots[0].sim, slots[0].host, model.OpenOptions(create: true, exclusive: true), "model.open.a.exclusive_existing", stats)
  stats = o2.stats
  sim_store = o2.sim_store
  let o3 = model_open(sim_io, sim_store, host_io, host_store, slots[1].sim, slots[1].host, model.OpenOptions(create: true, exclusive: true), "model.open.b.exclusive_create", stats)
  stats = o3.stats
  sim_store = o3.sim_store
  panels = add_panel(panels, o3, true)
  let o4 = model_open(sim_io, sim_store, host_io, host_store, slots[1].sim, slots[1].host, model.OpenOptions(create: true, exclusive: true), "model.open.b.exclusive_again", stats)
  stats = o4.stats
  sim_store = o4.sim_store
  let o5 = model_open(sim_io, sim_store, host_io, host_store, slots[1].sim, slots[1].host, model.OpenOptions(create: true), "model.open.b.create_existing", stats)
  stats = o5.stats
  sim_store = o5.sim_store
  panels = add_panel(panels, o5, true)
  let o6 = model_open(sim_io, sim_store, host_io, host_store, slots[1].sim, slots[1].host, model.OpenOptions(writable: false), "model.open.b.readonly", stats)
  stats = o6.stats
  sim_store = o6.sim_store
  panels = add_panel(panels, o6, false)
  let o7 = model_open(sim_io, sim_store, host_io, host_store, slots[3].sim, slots[3].host, model.OpenOptions(create: true), "model.open.sub_d.create", stats)
  stats = o7.stats
  sim_store = o7.sim_store
  panels = add_panel(panels, o7, true)
  let o8 = model_open(sim_io, sim_store, host_io, host_store, slots[0].sim, slots[0].host, model.OpenOptions(exclusive: true), "model.open.exclusive_no_create", stats)
  stats = o8.stats
  sim_store = o8.sim_store
  let o9 = model_open(sim_io, sim_store, host_io, host_store, p"sub", subdir, model.OpenOptions(), "model.open.directory", stats)
  stats = o9.stats
  sim_store = o9.sim_store
  let o10 = model_open(sim_io, sim_store, host_io, host_store, p"a/child", slots[0].host / "child", model.OpenOptions(), "model.open.file_ancestor", stats)
  stats = o10.stats
  sim_store = o10.sim_store

  var seed = 20261225
  let steps = 360
  for step in range(steps) {
    seed = advance(seed)
    let choice = seed % 100
    seed = advance(seed)
    let panel_index = seed % panels.len()
    seed = advance(seed)
    let arg1 = seed
    seed = advance(seed)
    let arg2 = seed
    if choice < 12 {
      let panel = panels[panel_index]
      let offset = arg1 % 200
      let length = arg2 % 128
      let sim_call = sim_io.read(sim_store, panel.sim, offset, length)
      sim_store = sim_call.store
      let host_call = host_io.read(host_store, panel.host, offset, length)
      stats = compare_bytes_result(stats, f"model.step{step}.read", sim_call.result, host_call.result)
    } else if choice < 30 {
      let panel = panels[panel_index]
      let offset = arg1 % 200
      let count = 1 + arg2 % 64
      var octets: List[Int] = []
      for j in range(count) {
        octets += [(arg1 + j * 37) % 256]
      }
      let data = bytes.from_ints(octets)?
      let sim_call = sim_io.write(sim_store, panel.sim, offset, data)
      sim_store = sim_call.store
      let host_call = host_io.write(host_store, panel.host, offset, data)
      stats = compare_count_result(stats, f"model.step{step}.write", sim_call.result, host_call.result)
    } else if choice < 40 {
      let panel = panels[panel_index]
      let target_size = arg1 % 200
      let sim_call = sim_io.truncate(sim_store, panel.sim, target_size)
      sim_store = sim_call.store
      let host_call = host_io.truncate(host_store, panel.host, target_size)
      stats = compare_unit_result(stats, f"model.step{step}.truncate", sim_call.result, host_call.result)
    } else if choice < 48 {
      let panel = panels[panel_index]
      let sim_call = sim_io.size(sim_store, panel.sim)
      sim_store = sim_call.store
      let host_call = host_io.size(host_store, panel.host)
      stats = compare_count_result(stats, f"model.step{step}.size", sim_call.result, host_call.result)
    } else if choice < 54 {
      let panel = panels[panel_index]
      let sim_call = sim_io.identity(sim_store, panel.sim)
      sim_store = sim_call.store
      let host_call = host_io.identity(host_store, panel.host)
      stats = compare_identity_result(stats, f"model.step{step}.identity", sim_call.result, host_call.result)
    } else if choice < 60 {
      let panel = panels[panel_index]
      let sim_call = sim_io.sync(sim_store, panel.sim)
      sim_store = sim_call.store
      let host_call = host_io.sync(host_store, panel.host)
      stats = compare_unit_result(stats, f"model.step{step}.sync", sim_call.result, host_call.result)
    } else if choice < 72 {
      let writable = writable_panels(panels)
      if writable.len() > 0 {
        let panel = writable[arg1 % writable.len()]
        let mode = match arg2 % 3 {
          0 => model.RangeShared
          1 => model.RangeExclusive
          else => model.RangeUnlocked
        }
        let lock_offset = (arg1 / 3) % 64
        let lock_length = (arg2 / 3) % 40
        let sim_call = sim_io.lock(sim_store, panel.sim, lock_offset, lock_length, mode)
        sim_store = sim_call.store
        let host_call = host_io.lock(host_store, panel.host, lock_offset, lock_length, mode)
        stats = compare_unit_result(stats, f"model.step{step}.lock", sim_call.result, host_call.result)
      } else {
        stats = check_bool(stats, f"model.step{step}.writable_missing", false, true)
      }
    } else if choice < 82 {
      let writable = writable_panels(panels)
      if writable.len() > 0 {
        let panel = writable[arg1 % writable.len()]
        let mode = match arg2 % 3 {
          0 => model.RangeShared
          1 => model.RangeExclusive
          else => model.RangeUnlocked
        }
        let lock_offset = (arg1 / 3) % 64
        let lock_length = (arg2 / 3) % 40
        let sim_call = sim_io.blocked(sim_store, panel.sim, lock_offset, lock_length, mode)
        sim_store = sim_call.store
        let host_call = host_io.blocked(host_store, panel.host, lock_offset, lock_length, mode)
        stats = compare_bool_result(stats, f"model.step{step}.blocked", sim_call.result, host_call.result)
      } else {
        stats = check_bool(stats, f"model.step{step}.writable_missing", false, true)
      }
    } else if choice < 88 {
      if panels.len() > 3 {
        let panel = panels[panel_index]
        let sim_call = sim_io.close(sim_store, panel.sim)
        sim_store = sim_call.store
        let host_call = host_io.close(host_store, panel.host)
        stats = compare_unit_result(stats, f"model.step{step}.close", sim_call.result, host_call.result)
        var remaining: List[Panel] = []
        for i in range(panels.len()) {
          if i != panel_index { remaining += [panels[i]] }
        }
        panels = remaining
      } else {
        let panel = panels[panel_index]
        let sim_call = sim_io.size(sim_store, panel.sim)
        sim_store = sim_call.store
        let host_call = host_io.size(host_store, panel.host)
        stats = compare_count_result(stats, f"model.step{step}.size", sim_call.result, host_call.result)
      }
    } else if choice < 94 {
      let from_index = arg1 % slots.len()
      var to_index = arg2 % slots.len()
      if to_index == from_index { to_index = (to_index + 1) % slots.len() }
      let mode = if ((arg1 / 4) % 2) == 0 { model.RenameReplace } else { model.RenameNoReplace }
      let sim_call = sim_io.rename(sim_store, slots[from_index].sim, slots[to_index].sim, mode)
      sim_store = sim_call.store
      let host_call = host_io.rename(host_store, slots[from_index].host, slots[to_index].host, mode)
      stats = compare_unit_result(stats, f"model.step{step}.rename", sim_call.result, host_call.result)
    } else if choice < 98 {
      let slot = slots[arg1 % slots.len()]
      let sim_call = sim_io.unlink(sim_store, slot.sim)
      sim_store = sim_call.store
      let host_call = host_io.unlink(host_store, slot.host)
      stats = compare_unit_result(stats, f"model.step{step}.unlink", sim_call.result, host_call.result)
    } else {
      let sim_call = sim_io.sync_dir(sim_store, p"sub")
      sim_store = sim_call.store
      let host_call = host_io.sync_dir(host_store, subdir)
      stats = compare_unit_result(stats, f"model.step{step}.sync_dir", sim_call.result, host_call.result)
    }
    if step % 30 == 29 {
      let slot_check = checkpoint_slots(stats, sim_io, sim_store, host_io, host_store, slots)?
      stats = slot_check.stats
      sim_store = slot_check.sim_store
      let panel_check = checkpoint_panels(stats, sim_io, sim_store, host_io, host_store, panels)?
      stats = panel_check.stats
      sim_store = panel_check.sim_store
    }
  }
  let final_slots = checkpoint_slots(stats, sim_io, sim_store, host_io, host_store, slots)?
  stats = final_slots.stats
  sim_store = final_slots.sim_store
  let final_panels = checkpoint_panels(stats, sim_io, sim_store, host_io, host_store, panels)?
  stats = final_panels.stats
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_bytes(zero_stats(), "negative_control", bytes.from_text("expected"), bytes.from_text("actual"))
  assert stats.disagreements == 1, "deliberate mismatch is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let sysname = system.uname()?.sysname
  assert sysname == "Darwin" or sysname == "Linux", f"unsupported platform {sysname}"
  let would_block_errno = if sysname == "Darwin" { 35 } else { 11 }
  let basic = check_basics(dir)?
  let held = check_session(dir)?
  let copy = check_sqlite_copy(dir)?
  let locks = check_locks(dir, would_block_errno)?
  let errors = check_errors(dir, would_block_errno)?
  let model_check = check_model_agreement(dir)?
  let negative = negative_control()
  let total = merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(basic, held), copy), locks), errors), model_check)
  assert negative.comparisons == 1 and negative.disagreements == 1, "negative control catches one wrong expectation"
  assert total.comparisons > 0, "reference made no comparisons"
  assert total.disagreements == 0, f"reference found {total.disagreements} disagreements"
  print f"comparisons={total.comparisons} disagreements={total.disagreements} basic={basic.comparisons} session={held.comparisons} sqlite_copy={copy.comparisons} locks={locks.comparisons} errors={errors.comparisons} model={model_check.comparisons}"
  print "file reference ok"
}
