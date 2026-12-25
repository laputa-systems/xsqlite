##! Reference tests for the rollback-journal lock protocol: byte ranges and transitions on the pending byte, reserved byte and shared range, busy retry, hot-journal checks, agreement with the deterministic simulator, two connections in one process, an unrelated descriptor being closed, and lock conflicts in both directions with SQLite 3.54.1 connections and child processes.

use src.contracts.failure
use src.contracts.transaction
use src.io.file as hostfile
use src.io.lock
use src.io.model as model
use sqlite

type Stats = {comparisons: Int, disagreements: Int}
type Probe = {kind: Str, code: Int}
type SqliteAttempt = {kind: Str, code: Int, extended: Int}
type SimOpened = {store: model.Store, handle: model.Handle}
type SimExists = {store: model.Store, exists: Bool}
type LockAttempt = {state: lock.State, result: Result[Unit, failure.DbError]}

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

proc check_bool(stats: Stats, label: Str, expected: Bool, actual: Bool) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

proc check_str(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, expected == actual, label, f"expected [{expected}] actual [{actual}]")
}

proc check_list_bool(stats: Stats, label: Str, expected: List[Bool], actual: List[Bool]) -> Stats {
  var next = check_int(stats, label + ".len", expected.len(), actual.len())
  var index = 0
  while index < expected.len() and index < actual.len() {
    next = check_bool(next, f"{label}.{index}", expected[index], actual[index])
    index += 1
  }
  next
}

proc check_probe(stats: Stats, label: Str, expected: Probe, actual: Probe) -> Stats {
  let next = check_str(stats, label + ".kind", expected.kind, actual.kind)
  check_int(next, label + ".code", expected.code, actual.code)
}

proc check_probes(stats: Stats, label: Str, expected: List[Probe], actual: List[Probe]) -> Stats {
  var next = check_int(stats, label + ".len", expected.len(), actual.len())
  var index = 0
  while index < expected.len() and index < actual.len() {
    next = check_probe(next, f"{label}.{index}", expected[index], actual[index])
    index += 1
  }
  next
}

pure db_kind(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {..} => "sql"
    failure.DbError.Unsupported {..} => "unsupported"
    failure.DbError.Constraint {..} => "constraint"
    failure.DbError.Mismatch {..} => "mismatch"
    failure.DbError.TooBig {..} => "toobig"
    failure.DbError.Range {..} => "range"
    failure.DbError.Misuse {..} => "misuse"
    failure.DbError.Busy {..} => "busy"
    failure.DbError.BusyRecovery {..} => "busyrecovery"
    failure.DbError.BusySnapshot {..} => "busysnapshot"
    failure.DbError.Locked {..} => "locked"
    failure.DbError.ReadOnly {..} => "readonly"
    failure.DbError.Interrupted {..} => "interrupted"
    failure.DbError.SchemaChanged {..} => "schemachanged"
    failure.DbError.CantOpen {..} => "cantopen"
    failure.DbError.NotADatabase {..} => "notadatabase"
    failure.DbError.Corrupt {..} => "corrupt"
    failure.DbError.Full {..} => "full"
    failure.DbError.Io {..} => "io"
    failure.DbError.ResourceLimit {..} => "resourcelimit"
  }
}

pure io_error_kind(error: model.IoError) -> Str {
  match error {
    model.IoError.Device {..} => "device"
    model.IoError.Full {..} => "full"
    model.IoError.WouldBlock {..} => "wouldblock"
    model.IoError.Closed {..} => "closed"
    model.IoError.ReadOnly {..} => "readonly"
    model.IoError.NotFound {..} => "notfound"
    model.IoError.Exists {..} => "exists"
    model.IoError.Invalid {..} => "invalid"
    model.IoError.Unsupported {..} => "unsupported"
    model.IoError.Crashed {..} => "crashed"
  }
}

pure probe_from_result(result: Result[Unit, failure.DbError]) -> Probe {
  match result {
    Ok(_) => Probe(kind: "ok", code: 0)
    Err(error) => Probe(kind: db_kind(error), code: failure.result_code(error).primary)
  }
}

pure expected_probe(kind: Str) -> Probe {
  match kind {
    "ok" => Probe(kind: "ok", code: 0)
    "busy" => Probe(kind: "busy", code: 5)
    "misuse" => Probe(kind: "misuse", code: 21)
    "readonly" => Probe(kind: "readonly", code: 8)
    "error" => Probe(kind: "error", code: 10)
    else => Probe(kind: kind, code: -1)
  }
}

proc check_call_kind(stats: Stats, label: Str, call: lock.LockCall, kind: Str) -> Stats {
  check_probe(stats, label, expected_probe(kind), probe_from_result(call.result))
}

proc check_hot_kind(stats: Stats, label: Str, call: lock.HotCall, kind: Str) -> Stats {
  match call.result {
    Ok(status) => check_str(stats, label, kind, hot_status_name(status))
    Err(error) => check_str(stats, label, kind, "err:" + db_kind(error))
  }
}

proc check_hot_error(stats: Stats, label: Str, call: lock.HotCall, kind: Str, code: Int) -> Stats {
  match call.result {
    Ok(status) => check_str(stats, label, kind, hot_status_name(status))
    Err(error) => {
      let next = check_str(stats, label + ".kind", kind, db_kind(error))
      check_int(next, label + ".code", code, failure.result_code(error).primary)
    }
  }
}

pure hot_status_name(status: lock.JournalStatus) -> Str {
  match status {
    lock.Absent => "absent"
    lock.Cold => "cold"
    lock.Hot => "hot"
  }
}

pure level_name(level: transaction.LockLevel) -> Str {
  match level {
    transaction.Unlocked => "unlocked"
    transaction.Shared => "shared"
    transaction.Reserved => "reserved"
    transaction.Pending => "pending"
    transaction.Exclusive => "exclusive"
  }
}

pure probe_ops() -> List[Str] {
  ["read", "immediate", "exclusive", "write"]
}

proc step_lock(ops: model.Ops, state: lock.State, target: transaction.LockLevel) -> Result[lock.State] {
  let call = lock.lock(ops, state, target)
  match call.result {
    Ok(_) => Ok(call.state)
    Err(error) => fail f"unexpected lock {level_name(target)} failure: {db_kind(error)}"
  }
}

proc step_unlock(ops: model.Ops, state: lock.State, target: transaction.LockLevel) -> Result[lock.State] {
  let call = lock.unlock(ops, state, target)
  match call.result {
    Ok(_) => Ok(call.state)
    Err(error) => fail f"unexpected unlock {level_name(target)} failure: {db_kind(error)}"
  }
}

proc blocked_with(handle: model.Handle) -> Result[List[Bool]] {
  let io = hostfile.host_operations()
  let store = model.HostStore
  let p_shared = io.blocked(store, handle, lock.PENDING_BYTE, 1, model.RangeShared).result?
  let p_exclusive = io.blocked(store, handle, lock.PENDING_BYTE, 1, model.RangeExclusive).result?
  let r_exclusive = io.blocked(store, handle, lock.RESERVED_BYTE, 1, model.RangeExclusive).result?
  let s_shared = io.blocked(store, handle, lock.SHARED_FIRST, lock.SHARED_SIZE, model.RangeShared).result?
  let s_exclusive = io.blocked(store, handle, lock.SHARED_FIRST, lock.SHARED_SIZE, model.RangeExclusive).result?
  Ok([p_shared, p_exclusive, r_exclusive, s_shared, s_exclusive])
}

proc blocked_matrix(db_path: Path) -> Result[List[Bool]] {
  let io = hostfile.host_operations()
  let store = model.HostStore
  let opened = io.open(store, db_path, model.OpenOptions(writable: false))
  let handle = opened.result?
  let matrix = blocked_with(handle)?
  let _ = io.close(store, handle).result?
  Ok(matrix)
}

proc our_probe_on(ops: model.Ops, state_in: lock.State, op: Str) -> LockAttempt {
  var state = state_in
  var targets: List[transaction.LockLevel] = []
  if op == "read" {
    targets = [transaction.Shared]
  } else if op == "immediate" {
    targets = [transaction.Shared, transaction.Reserved]
  } else {
    targets = [transaction.Shared, transaction.Reserved, transaction.Exclusive]
  }
  var outcome: Result[Unit, failure.DbError] = Ok(())
  for target in targets {
    if outcome is Ok(_) {
      let call = lock.lock(ops, state, target)
      state = call.state
      outcome = call.result
    }
  }
  if outcome is Ok(_) {
    let released = lock.unlock(ops, state, transaction.Unlocked)
    state = released.state
    outcome = released.result
  }
  LockAttempt(state: state, result: outcome)
}

proc our_probe_fresh(db_path: Path, op: Str) -> Result[Probe] {
  let io = hostfile.host_operations()
  let store = model.HostStore
  let opened = io.open(store, db_path, model.OpenOptions())
  let handle = opened.result?
  let attempt = our_probe_on(io, lock.State(store: opened.store, handle: handle, level: transaction.Unlocked), op)
  var outcome = attempt.result
  let closed = io.close(attempt.state.store, attempt.state.handle)
  match closed.result {
    Ok(_) => {}
    Err(error) => { outcome = Err(failure.DbError.Io(operation: "close", message: error.message)) }
  }
  Ok(probe_from_result(outcome))
}

proc our_probe_set(db_path: Path) -> Result[List[Probe]] {
  let io = hostfile.host_operations()
  let store = model.HostStore
  let opened = io.open(store, db_path, model.OpenOptions())
  let handle = opened.result?
  var state = lock.State(store: opened.store, handle: handle, level: transaction.Unlocked)
  var probes: List[Probe] = []
  for op in probe_ops() {
    let attempt = our_probe_on(io, state, op)
    state = attempt.state
    probes += [probe_from_result(attempt.result)]
    if state.level != transaction.Unlocked {
      let released = lock.unlock(io, state, transaction.Unlocked)
      state = released.state
    }
  }
  let closed = io.close(state.store, handle)
  let _ = closed.result?
  Ok(probes)
}

proc sqlite_probe_fresh(db_path: Path, op: Str) -> Result[Probe] {
  let db = sqlite.open(db_path, busy_timeout: 0ms)?
  let observed = match op {
    "read" => match db.begin(mode: .Deferred) {
      Ok(_) => {
        let queried = db.query("SELECT count(*) FROM t")
        let outcome = match queried {
          Ok(_) => Probe(kind: "ok", code: 0)
          Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
          Err(_) => Probe(kind: "error", code: -1)
        }
        let _ = db.rollback()
        outcome
      }
      Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
      Err(_) => Probe(kind: "error", code: -1)
    }
    "schema" => match db.begin(mode: .Deferred) {
      Ok(_) => {
        let queried = db.query("SELECT count(*) FROM sqlite_schema")
        let outcome = match queried {
          Ok(_) => Probe(kind: "ok", code: 0)
          Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
          Err(_) => Probe(kind: "error", code: -1)
        }
        let _ = db.rollback()
        outcome
      }
      Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
      Err(_) => Probe(kind: "error", code: -1)
    }
    "immediate" => match db.begin(mode: .Immediate) {
      Ok(_) => {
        let _ = db.rollback()
        Probe(kind: "ok", code: 0)
      }
      Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
      Err(_) => Probe(kind: "error", code: -1)
    }
    "exclusive" => match db.begin(mode: .Exclusive) {
      Ok(_) => {
        let _ = db.rollback()
        Probe(kind: "ok", code: 0)
      }
      Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
      Err(_) => Probe(kind: "error", code: -1)
    }
    "write" => match db.begin(mode: .Immediate) {
      Ok(_) => {
        let inserted = db.execute("INSERT INTO t VALUES(424242)")
        let outcome = match inserted {
          Ok(_) => match db.commit() {
            Ok(_) => Probe(kind: "ok", code: 0)
            Err(.Busy {code, ..}) => {
              let _ = db.rollback()
              Probe(kind: "busy", code: code ?? 5)
            }
            Err(_) => {
              let _ = db.rollback()
              Probe(kind: "error", code: -1)
            }
          }
          Err(.Busy {code, ..}) => {
            let _ = db.rollback()
            Probe(kind: "busy", code: code ?? 5)
          }
          Err(_) => {
            let _ = db.rollback()
            Probe(kind: "error", code: -1)
          }
        }
        outcome
      }
      Err(.Busy {code, ..}) => Probe(kind: "busy", code: code ?? 5)
      Err(_) => Probe(kind: "error", code: -1)
    }
    else => Probe(kind: "error", code: -1)
  }
  db.close()?
  Ok(observed)
}

proc sqlite_probe_set(db_path: Path) -> Result[List[Probe]] {
  var probes: List[Probe] = []
  for op in probe_ops() {
    probes += [sqlite_probe_fresh(db_path, op)?]
  }
  Ok(probes)
}

proc sqlite_probe_child(exe: Path, script: Path, db_path: Path, op: Str) -> Result[Probe] {
  let out = env ({ LC_CHILD: "true", LC_MODE: "probe", LC_DB: db_path.display(), LC_OP: op }) {
    run.capture --text $exe $script
  }?
  assert (out.status.exit_code() ?? -1) == 0, f"probe child failed for {op}: {out.stderr.trim()}"
  let fields = out.stdout.trim().fields()
  assert fields.len() == 2, f"probe child output for {op}: [{out.stdout.trim()}]"
  Ok(Probe(kind: fields[0], code: fields[1].parse_int() ?? -1))
}

proc wait_for_path(target: Path, timeout_ms: Int) -> Result[Unit] {
  var seen = false
  let rounds = timeout_ms / 10 + 1
  for i in range(rounds) {
    if target.exists() ?? false {
      seen = true
      break
    }
    time.sleep(10ms)?
  }
  if !seen {
    fail f"timed out waiting for {target.display()}"
  }
  Ok(())
}

proc remove_path(target: Path) {
  match target.unlink() {
    Ok(_) => {}
    Err(_) => {}
  }
}

proc build_base_database(path: Path) -> Result[Unit] {
  remove_path(path)
  remove_path(fp"{path.display()}-journal")
  remove_path(fp"{path.display()}-wal")
  remove_path(fp"{path.display()}-shm")
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.query("PRAGMA journal_mode=DELETE")?
  let _ = db.execute("CREATE TABLE t(x INTEGER)")?
  let _ = db.execute("INSERT INTO t VALUES(1)")?
  let _ = db.execute("INSERT INTO t VALUES(2)")?
  db.close()?
  Ok(())
}

proc copy_base(base_path: Path, target: Path) -> Result[Unit] {
  target.write(base_path.read_bytes()?)?
  remove_path(fp"{target.display()}-journal")
  Ok(())
}

proc check_ranges_and_transitions(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let data_path = dir / "ranges.bin"
  data_path.write("0123456789")?
  let handle_a = io.open(store, data_path, model.OpenOptions()).result?
  let handle_b = io.open(store, data_path, model.OpenOptions()).result?
  var a = lock.State(store: store, handle: handle_a, level: transaction.Unlocked)
  var b = lock.State(store: store, handle: handle_b, level: transaction.Unlocked)

  let empty_matrix = [false, false, false, false, false]
  stats = check_list_bool(stats, "ranges.unlocked", empty_matrix, blocked_matrix(data_path)?)
  stats = check_bool(stats, "ranges.reserved_check.unlocked", false, lock.check_reserved_lock(io, a).result?)

  let c_shared = lock.lock(io, a, transaction.Shared)
  stats = check_call_kind(stats, "ranges.shared", c_shared, "ok")
  a = c_shared.state
  stats = check_str(stats, "ranges.shared.level", "shared", level_name(a.level))
  stats = check_list_bool(stats, "ranges.shared.matrix", [false, false, false, false, true], blocked_matrix(data_path)?)
  stats = check_bool(stats, "ranges.shared.reserved_check", false, lock.check_reserved_lock(io, a).result?)

  let c_reserved = lock.lock(io, a, transaction.Reserved)
  stats = check_call_kind(stats, "ranges.reserved", c_reserved, "ok")
  a = c_reserved.state
  stats = check_list_bool(stats, "ranges.reserved.matrix", [false, false, true, false, true], blocked_matrix(data_path)?)
  stats = check_bool(stats, "ranges.reserved.reserved_check.self", true, lock.check_reserved_lock(io, a).result?)
  let cb_shared = lock.lock(io, b, transaction.Shared)
  stats = check_call_kind(stats, "ranges.reserved.other_shared", cb_shared, "ok")
  b = cb_shared.state
  let cb_reserved = lock.lock(io, b, transaction.Reserved)
  stats = check_call_kind(stats, "ranges.reserved.other_reserved_busy", cb_reserved, "busy")
  b = cb_reserved.state
  stats = check_str(stats, "ranges.reserved.other_level", "shared", level_name(b.level))
  stats = check_bool(stats, "ranges.reserved.reserved_check.other", true, lock.check_reserved_lock(io, b).result?)

  let c_pending = lock.lock(io, a, transaction.Exclusive)
  stats = check_call_kind(stats, "ranges.pending.busy", c_pending, "busy")
  a = c_pending.state
  stats = check_str(stats, "ranges.pending.level", "pending", level_name(a.level))
  stats = check_list_bool(stats, "ranges.pending.matrix", [true, true, true, false, true], blocked_matrix(data_path)?)
  let c_pending_retry = lock.lock(io, a, transaction.Exclusive)
  stats = check_call_kind(stats, "ranges.pending.retry_busy", c_pending_retry, "busy")
  a = c_pending_retry.state
  stats = check_str(stats, "ranges.pending.retry_level", "pending", level_name(a.level))

  let cb_unlock = lock.unlock(io, b, transaction.Unlocked)
  stats = check_call_kind(stats, "ranges.release.other_unlock", cb_unlock, "ok")
  b = cb_unlock.state
  let c_exclusive = lock.lock(io, a, transaction.Exclusive)
  stats = check_call_kind(stats, "ranges.exclusive_from_pending", c_exclusive, "ok")
  a = c_exclusive.state
  stats = check_str(stats, "ranges.exclusive.level", "exclusive", level_name(a.level))
  stats = check_list_bool(stats, "ranges.exclusive.matrix", [true, true, true, true, true], blocked_matrix(data_path)?)

  let c_down = lock.unlock(io, a, transaction.Shared)
  stats = check_call_kind(stats, "ranges.downgrade", c_down, "ok")
  a = c_down.state
  stats = check_str(stats, "ranges.downgrade.level", "shared", level_name(a.level))
  stats = check_list_bool(stats, "ranges.downgrade.matrix", [false, false, false, false, true], blocked_matrix(data_path)?)

  let c_unlock = lock.unlock(io, a, transaction.Unlocked)
  stats = check_call_kind(stats, "ranges.unlock", c_unlock, "ok")
  a = c_unlock.state
  stats = check_list_bool(stats, "ranges.unlock.matrix", empty_matrix, blocked_matrix(data_path)?)
  stats = check_bool(stats, "ranges.unlock.reserved_check", false, lock.check_reserved_lock(io, a).result?)

  let c_shared2 = lock.lock(io, a, transaction.Shared)
  a = c_shared2.state
  let c_direct = lock.lock(io, a, transaction.Exclusive)
  stats = check_call_kind(stats, "ranges.direct_exclusive", c_direct, "ok")
  a = c_direct.state
  stats = check_str(stats, "ranges.direct_exclusive.level", "exclusive", level_name(a.level))
  stats = check_list_bool(stats, "ranges.direct_exclusive.matrix", [false, false, false, true, true], blocked_matrix(data_path)?)
  let c_direct_down = lock.unlock(io, a, transaction.Shared)
  a = c_direct_down.state
  stats = check_list_bool(stats, "ranges.direct_downgrade.matrix", [false, false, false, false, true], blocked_matrix(data_path)?)

  let c_res_again = lock.lock(io, a, transaction.Reserved)
  stats = check_call_kind(stats, "ranges.reserved_again", c_res_again, "ok")
  a = c_res_again.state
  let c_res_down = lock.unlock(io, a, transaction.Shared)
  stats = check_call_kind(stats, "ranges.reserved_downgrade", c_res_down, "ok")
  a = c_res_down.state
  stats = check_str(stats, "ranges.reserved_downgrade.level", "shared", level_name(a.level))
  stats = check_list_bool(stats, "ranges.reserved_downgrade.matrix", [false, false, false, false, true], blocked_matrix(data_path)?)
  let c_b_shared2 = lock.lock(io, b, transaction.Shared)
  stats = check_call_kind(stats, "ranges.pending_downgrade.other_shared", c_b_shared2, "ok")
  b = c_b_shared2.state
  let c_a_res2 = lock.lock(io, a, transaction.Reserved)
  a = c_a_res2.state
  let c_a_pend2 = lock.lock(io, a, transaction.Exclusive)
  stats = check_call_kind(stats, "ranges.pending_downgrade.pending", c_a_pend2, "busy")
  a = c_a_pend2.state
  stats = check_str(stats, "ranges.pending_downgrade.pending_level", "pending", level_name(a.level))
  let c_a_pend_down = lock.unlock(io, a, transaction.Shared)
  stats = check_call_kind(stats, "ranges.pending_downgrade.downgrade", c_a_pend_down, "ok")
  a = c_a_pend_down.state
  stats = check_str(stats, "ranges.pending_downgrade.level", "shared", level_name(a.level))
  stats = check_list_bool(stats, "ranges.pending_downgrade.matrix", [false, false, false, false, true], blocked_matrix(data_path)?)
  let c_b_unlock2 = lock.unlock(io, b, transaction.Unlocked)
  stats = check_call_kind(stats, "ranges.pending_downgrade.other_unlock", c_b_unlock2, "ok")
  b = c_b_unlock2.state

  let c_down_again = lock.unlock(io, a, transaction.Shared)
  stats = check_call_kind(stats, "ranges.unlock_shared_noop", c_down_again, "ok")
  a = c_down_again.state
  let c_release = lock.unlock(io, a, transaction.Unlocked)
  a = c_release.state
  stats = check_list_bool(stats, "ranges.release.matrix", empty_matrix, blocked_matrix(data_path)?)

  stats = check_call_kind(stats, "ranges.misuse.lock_unlocked", lock.lock(io, a, transaction.Unlocked), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.lock_pending", lock.lock(io, a, transaction.Pending), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.lock_reserved_unlocked", lock.lock(io, a, transaction.Reserved), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.lock_exclusive_unlocked", lock.lock(io, a, transaction.Exclusive), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.unlock_reserved", lock.unlock(io, a, transaction.Reserved), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.unlock_pending", lock.unlock(io, a, transaction.Pending), "misuse")
  stats = check_call_kind(stats, "ranges.misuse.unlock_exclusive", lock.unlock(io, a, transaction.Exclusive), "misuse")
  stats = check_list_bool(stats, "ranges.misuse.matrix", empty_matrix, blocked_matrix(data_path)?)

  let _ = io.close(a.store, handle_a).result?
  let _ = io.close(b.store, handle_b).result?
  Ok(stats)
}

proc lock_trace_steps(entries: List[model.TraceEntry]) -> List[Str] {
  var steps: List[Str] = []
  for line in model.trace_lines(entries) {
    let fields = line.split(separator: "\t")
    if fields.len() >= 7 and (fields[1] == "lock" or fields[1] == "unlock") {
      steps += [f"{fields[1]} {fields[4]} {fields[5]} {fields[6]}"]
    }
  }
  steps
}

proc check_trace() -> Result[Stats] {
  var stats = zero_stats()
  let io = model.operations()
  var store = model.new_store(model.Plan(seed: 31, chaos: false))
  let opened = io.open(store, p"trace.db", model.OpenOptions(create: true))
  store = opened.store
  let handle = opened.result?
  var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
  var seen = 0
  let c_shared = lock.lock(io, state, transaction.Shared)
  state = c_shared.state
  let all_after_shared = model.trace(state.store)
  let shared_steps = lock_trace_steps(all_after_shared[seen..])
  seen = all_after_shared.len()
  stats = check_str(stats, "trace.shared.steps", "lock 1073741824 1 mode=shared|lock 1073741826 510 mode=shared|unlock 1073741824 1 mode=unlocked", shared_steps.join("|"))
  stats = check_str(stats, "trace.shared.level", "shared", level_name(state.level))

  let c_reserved = lock.lock(io, state, transaction.Reserved)
  state = c_reserved.state
  let all_after_reserved = model.trace(state.store)
  let reserved_steps = lock_trace_steps(all_after_reserved[seen..])
  seen = all_after_reserved.len()
  stats = check_str(stats, "trace.reserved.steps", "lock 1073741825 1 mode=exclusive", reserved_steps.join("|"))

  let c_exclusive = lock.lock(io, state, transaction.Exclusive)
  state = c_exclusive.state
  let all_after_exclusive = model.trace(state.store)
  let exclusive_steps = lock_trace_steps(all_after_exclusive[seen..])
  seen = all_after_exclusive.len()
  stats = check_str(stats, "trace.exclusive.steps", "lock 1073741824 1 mode=exclusive|lock 1073741826 510 mode=exclusive", exclusive_steps.join("|"))

  let c_down = lock.unlock(io, state, transaction.Shared)
  state = c_down.state
  let all_after_down = model.trace(state.store)
  let down_steps = lock_trace_steps(all_after_down[seen..])
  seen = all_after_down.len()
  stats = check_str(stats, "trace.downgrade.steps", "lock 1073741826 510 mode=shared|unlock 1073741824 2 mode=unlocked", down_steps.join("|"))

  let c_unlock = lock.unlock(io, state, transaction.Unlocked)
  state = c_unlock.state
  let all_after_unlock = model.trace(state.store)
  let unlock_steps = lock_trace_steps(all_after_unlock[seen..])
  seen = all_after_unlock.len()
  stats = check_str(stats, "trace.unlock.steps", "unlock 0 0 mode=unlocked", unlock_steps.join("|"))

  let c_shared2 = lock.lock(io, state, transaction.Shared)
  state = c_shared2.state
  let all_after_shared2 = model.trace(state.store)
  seen = all_after_shared2.len()
  let c_direct = lock.lock(io, state, transaction.Exclusive)
  state = c_direct.state
  let all_after_direct = model.trace(state.store)
  let direct_steps = lock_trace_steps(all_after_direct[seen..])
  stats = check_str(stats, "trace.direct_exclusive.steps", "lock 1073741826 510 mode=exclusive", direct_steps.join("|"))
  stats = check_str(stats, "trace.direct_exclusive.level", "exclusive", level_name(state.level))

  let c_direct_down = lock.unlock(io, state, transaction.Shared)
  state = c_direct_down.state
  let c_final = lock.unlock(io, state, transaction.Unlocked)
  state = c_final.state
  let _ = io.close(state.store, handle).result?
  Ok(stats)
}

proc sim_write_file(store_in: model.Store, target: Path, data: Bytes) -> Result[model.Store] {
  let io = model.operations()
  let opened = io.open(store_in, target, model.OpenOptions(create: true))
  let handle = opened.result?
  let written = io.write(opened.store, handle, 0, data)
  let _ = written.result?
  let closed = io.close(written.store, handle)
  let _ = closed.result?
  Ok(closed.store)
}

proc sim_open(store_in: model.Store, target: Path, options: model.OpenOptions) -> Result[SimOpened] {
  let io = model.operations()
  let opened = io.open(store_in, target, options)
  let handle = opened.result?
  Ok(SimOpened(store: opened.store, handle: handle))
}

proc check_random_agreement(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let host_io = hostfile.host_operations()
  let host_store = model.HostStore
  let host_path = dir / "random.db"
  host_path.write("0123456789")?
  let sim_io = model.operations()
  var sim_store = model.new_store(model.Plan(seed: 909090, chaos: false))
  sim_store = sim_write_file(sim_store, p"random.db", bytes.from_text("0123456789"))?
  var host_handles: List[model.Handle] = []
  var sim_handles: List[model.Handle] = []
  for index in range(4) {
    let host_open = host_io.open(host_store, host_path, model.OpenOptions())
    host_handles += [host_open.result?]
    let sim_open_call = sim_io.open(sim_store, p"random.db", model.OpenOptions())
    sim_store = sim_open_call.store
    sim_handles += [sim_open_call.result?]
  }
  var host_levels: Map[transaction.LockLevel] = {"0": transaction.Unlocked, "1": transaction.Unlocked, "2": transaction.Unlocked, "3": transaction.Unlocked}
  var sim_levels: Map[transaction.LockLevel] = {"0": transaction.Unlocked, "1": transaction.Unlocked, "2": transaction.Unlocked, "3": transaction.Unlocked}
  let offsets = [lock.PENDING_BYTE, lock.RESERVED_BYTE, lock.SHARED_FIRST, lock.SHARED_FIRST + lock.SHARED_SIZE, 0]
  let lengths = [1, 1, lock.SHARED_SIZE, 1, 16]
  var seed = 20261225
  let steps = 320
  for step in range(steps) {
    seed = advance_seed(seed)
    let choice = seed % 100
    seed = advance_seed(seed)
    let handle_index = seed % 3
    seed = advance_seed(seed)
    let arg1 = seed
    seed = advance_seed(seed)
    let arg2 = seed
    let key = f"{handle_index}"
    if choice < 34 {
      let target = match arg1 % 5 {
        0 => transaction.Shared
        1 => transaction.Reserved
        2 => transaction.Exclusive
        3 => transaction.Pending
        else => transaction.Unlocked
      }
      let sim_in = lock.State(store: sim_store, handle: sim_handles[handle_index], level: sim_levels[key])
      let sim_call = lock.lock(sim_io, sim_in, target)
      sim_store = sim_call.state.store
      sim_levels[key] = sim_call.state.level
      let host_in = lock.State(store: host_store, handle: host_handles[handle_index], level: host_levels[key])
      let host_call = lock.lock(host_io, host_in, target)
      host_levels[key] = host_call.state.level
      stats = check_probe(stats, f"random.step{step}.lock", probe_from_result(sim_call.result), probe_from_result(host_call.result))
      stats = check_str(stats, f"random.step{step}.lock.level", level_name(sim_levels[key]), level_name(host_levels[key]))
    } else if choice < 54 {
      let target = match arg1 % 4 {
        0 => transaction.Shared
        1 => transaction.Unlocked
        2 => transaction.Reserved
        else => transaction.Pending
      }
      let sim_in = lock.State(store: sim_store, handle: sim_handles[handle_index], level: sim_levels[key])
      let sim_call = lock.unlock(sim_io, sim_in, target)
      sim_store = sim_call.state.store
      sim_levels[key] = sim_call.state.level
      let host_in = lock.State(store: host_store, handle: host_handles[handle_index], level: host_levels[key])
      let host_call = lock.unlock(host_io, host_in, target)
      host_levels[key] = host_call.state.level
      stats = check_probe(stats, f"random.step{step}.unlock", probe_from_result(sim_call.result), probe_from_result(host_call.result))
      stats = check_str(stats, f"random.step{step}.unlock.level", level_name(sim_levels[key]), level_name(host_levels[key]))
    } else if choice < 68 {
      let sim_in = lock.State(store: sim_store, handle: sim_handles[handle_index], level: sim_levels[key])
      let sim_call = lock.check_reserved_lock(sim_io, sim_in)
      sim_store = sim_call.state.store
      let host_in = lock.State(store: host_store, handle: host_handles[handle_index], level: host_levels[key])
      let host_call = lock.check_reserved_lock(host_io, host_in)
      match sim_call.result {
        Ok(sim_blocked) => match host_call.result {
          Ok(host_blocked) => { stats = check_bool(stats, f"random.step{step}.reserved", sim_blocked, host_blocked) }
          Err(error) => { stats = note(stats, false, f"random.step{step}.reserved", f"host error {db_kind(error)}") }
        }
        Err(error) => { stats = note(stats, false, f"random.step{step}.reserved", f"model error {db_kind(error)}") }
      }
    } else if choice < 86 {
      let offset_index = arg1 % 5
      let offset = offsets[offset_index]
      let length = lengths[offset_index]
      let mode = match arg2 % 3 {
        0 => model.RangeShared
        1 => model.RangeExclusive
        else => model.RangeUnlocked
      }
      let sim_call = sim_io.blocked(sim_store, sim_handles[3], offset, length, mode)
      sim_store = sim_call.store
      let host_call = host_io.blocked(host_store, host_handles[3], offset, length, mode)
      match sim_call.result {
        Ok(sim_blocked) => match host_call.result {
          Ok(host_blocked) => { stats = check_bool(stats, f"random.step{step}.blocked", sim_blocked, host_blocked) }
          Err(error) => { stats = note(stats, false, f"random.step{step}.blocked", f"host error {io_error_kind(error)}") }
        }
        Err(error) => { stats = note(stats, false, f"random.step{step}.blocked", f"model error {io_error_kind(error)}") }
      }
    } else {
      let sim_in = lock.State(store: sim_store, handle: sim_handles[handle_index], level: sim_levels[key])
      let sim_call = lock.lock_with_timeout(sim_io, sim_in, transaction.Unlocked, 0)
      sim_store = sim_call.state.store
      sim_levels[key] = sim_call.state.level
      let host_in = lock.State(store: host_store, handle: host_handles[handle_index], level: host_levels[key])
      let host_call = lock.lock_with_timeout(host_io, host_in, transaction.Unlocked, 0)
      host_levels[key] = host_call.state.level
      stats = check_probe(stats, f"random.step{step}.timeout", probe_from_result(sim_call.result), probe_from_result(host_call.result))
      stats = check_str(stats, f"random.step{step}.timeout.level", level_name(sim_levels[key]), level_name(host_levels[key]))
    }
  }
  for index in range(4) {
    let host_close = host_io.close(host_store, host_handles[index])
    let _ = host_close.result?
    let sim_close = sim_io.close(sim_store, sim_handles[index])
    sim_store = sim_close.store
    let _ = sim_close.result?
  }
  Ok(stats)
}

proc advance_seed(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

proc run_our_holder_probes(exe: Path, script: Path, dir: Path, base_path: Path, state_name: Str, use_child: Bool) -> Result[List[Probe]] {
  let db_path = dir / f"ourhold_{state_name}.db"
  copy_base(base_path, db_path)?
  let io = hostfile.host_operations()
  let store = model.HostStore
  let handle_a = io.open(store, db_path, model.OpenOptions()).result?
  var state_a = lock.State(store: store, handle: handle_a, level: transaction.Unlocked)
  if state_name == "pending" {
    let handle_b = io.open(store, db_path, model.OpenOptions()).result?
    var state_b = lock.State(store: store, handle: handle_b, level: transaction.Unlocked)
    state_a = step_lock(io, state_a, transaction.Shared)?
    state_a = step_lock(io, state_a, transaction.Reserved)?
    state_b = step_lock(io, state_b, transaction.Shared)?
    let blocked = lock.lock(io, state_a, transaction.Exclusive)
    state_a = blocked.state
    assert state_a.level == transaction.Pending, "our pending holder enters pending"
    var probes: List[Probe] = []
    for op in probe_ops() {
      if use_child {
        probes += [sqlite_probe_child(exe, script, db_path, op)?]
      } else {
        probes += [sqlite_probe_fresh(db_path, op)?]
      }
    }
    state_a = step_unlock(io, state_a, transaction.Unlocked)?
    state_b = step_unlock(io, state_b, transaction.Unlocked)?
    let _ = io.close(state_a.store, handle_a).result?
    let _ = io.close(state_b.store, handle_b).result?
    return Ok(probes)
  }
  state_a = step_lock(io, state_a, transaction.Shared)?
  if state_name == "reserved" or state_name == "exclusive" {
    state_a = step_lock(io, state_a, transaction.Reserved)?
  }
  if state_name == "exclusive" {
    state_a = step_lock(io, state_a, transaction.Exclusive)?
  }
  var probes: List[Probe] = []
  for op in probe_ops() {
    if use_child {
      probes += [sqlite_probe_child(exe, script, db_path, op)?]
    } else {
      probes += [sqlite_probe_fresh(db_path, op)?]
    }
  }
  state_a = step_unlock(io, state_a, transaction.Unlocked)?
  let _ = io.close(state_a.store, handle_a).result?
  Ok(probes)
}

proc sqlite_holder_probes(dir: Path, base_path: Path, state_name: Str, use_our: Bool) -> Result[List[Probe]] {
  let db_path = dir / f"sqlhold_{state_name}.db"
  copy_base(base_path, db_path)?
  if state_name == "pending" {
    let writer = sqlite.open(db_path, busy_timeout: 0ms)?
    let reader = sqlite.open(db_path, busy_timeout: 0ms)?
    let _ = reader.begin(mode: .Deferred)?
    let _ = reader.query("SELECT count(*) FROM t")?
    let _ = writer.begin(mode: .Immediate)?
    let _ = writer.execute("INSERT INTO t VALUES(424242)")?
    let commit_busy = writer.commit() is Err(_)
    assert commit_busy, "sqlite pending holder needs a busy commit"
    let probes = if use_our { our_probe_set(db_path)? } else { sqlite_probe_set(db_path)? }
    let _ = writer.rollback()
    let _ = reader.rollback()
    writer.close()?
    reader.close()?
    return Ok(probes)
  }
  let holder = sqlite.open(db_path, busy_timeout: 0ms)?
  if state_name == "shared" {
    let _ = holder.begin(mode: .Deferred)?
    let _ = holder.query("SELECT count(*) FROM t")?
  } else if state_name == "reserved" {
    let _ = holder.begin(mode: .Immediate)?
  } else {
    let _ = holder.begin(mode: .Exclusive)?
  }
  let probes = if use_our { our_probe_set(db_path)? } else { sqlite_probe_set(db_path)? }
  let _ = holder.rollback()
  holder.close()?
  Ok(probes)
}

proc check_reference_matrix(exe: Path, script: Path, dir: Path, base_path: Path) -> Result[Stats] {
  var stats = zero_stats()
  let ref_shared = sqlite_holder_probes(dir, base_path, "shared", false)?
  let ref_reserved = sqlite_holder_probes(dir, base_path, "reserved", false)?
  let ref_exclusive = sqlite_holder_probes(dir, base_path, "exclusive", false)?
  let ref_pending = sqlite_holder_probes(dir, base_path, "pending", false)?

  let our_shared = run_our_holder_probes(exe, script, dir, base_path, "shared", false)?
  let our_reserved = run_our_holder_probes(exe, script, dir, base_path, "reserved", false)?
  let our_exclusive = run_our_holder_probes(exe, script, dir, base_path, "exclusive", false)?
  let our_pending = run_our_holder_probes(exe, script, dir, base_path, "pending", false)?
  stats = check_probes(stats, "matrix.ourholder.shared.sqlite_probes", ref_shared, our_shared)
  stats = check_probes(stats, "matrix.ourholder.reserved.sqlite_probes", ref_reserved, our_reserved)
  stats = check_probes(stats, "matrix.ourholder.exclusive.sqlite_probes", ref_exclusive, our_exclusive)
  stats = check_probes(stats, "matrix.ourholder.pending.sqlite_probes", ref_pending, our_pending)

  let sql_shared = sqlite_holder_probes(dir, base_path, "shared", true)?
  let sql_reserved = sqlite_holder_probes(dir, base_path, "reserved", true)?
  let sql_exclusive = sqlite_holder_probes(dir, base_path, "exclusive", true)?
  let sql_pending = sqlite_holder_probes(dir, base_path, "pending", true)?
  stats = check_probes(stats, "matrix.sqliteholder.shared.our_probes", ref_shared, sql_shared)
  stats = check_probes(stats, "matrix.sqliteholder.reserved.our_probes", ref_reserved, sql_reserved)
  stats = check_probes(stats, "matrix.sqliteholder.exclusive.our_probes", ref_exclusive, sql_exclusive)
  stats = check_probes(stats, "matrix.sqliteholder.pending.our_probes", ref_pending, sql_pending)

  let child_shared = run_our_holder_probes(exe, script, dir, base_path, "shared", true)?
  let child_reserved = run_our_holder_probes(exe, script, dir, base_path, "reserved", true)?
  let child_exclusive = run_our_holder_probes(exe, script, dir, base_path, "exclusive", true)?
  let child_pending = run_our_holder_probes(exe, script, dir, base_path, "pending", true)?
  stats = check_probes(stats, "matrix.ourholder.shared.child_probes", ref_shared, child_shared)
  stats = check_probes(stats, "matrix.ourholder.reserved.child_probes", ref_reserved, child_reserved)
  stats = check_probes(stats, "matrix.ourholder.exclusive.child_probes", ref_exclusive, child_exclusive)
  stats = check_probes(stats, "matrix.ourholder.pending.child_probes", ref_pending, child_pending)

  let holder_shared = sqlite_child_holder_probes(exe, script, dir, base_path, "shared")?
  let holder_reserved = sqlite_child_holder_probes(exe, script, dir, base_path, "reserved")?
  let holder_exclusive = sqlite_child_holder_probes(exe, script, dir, base_path, "exclusive")?
  let holder_pending = sqlite_child_pending_probes(exe, script, dir, base_path)?
  stats = check_probes(stats, "matrix.childholder.shared.our_probes", ref_shared, holder_shared)
  stats = check_probes(stats, "matrix.childholder.reserved.our_probes", ref_reserved, holder_reserved)
  stats = check_probes(stats, "matrix.childholder.exclusive.our_probes", ref_exclusive, holder_exclusive)
  stats = check_probes(stats, "matrix.childholder.pending.our_probes", ref_pending, holder_pending)
  Ok(stats)
}

proc sqlite_child_holder_probes(exe: Path, script: Path, dir: Path, base_path: Path, state_name: Str) -> Result[List[Probe]] {
  let db_path = dir / f"childhold_{state_name}.db"
  copy_base(base_path, db_path)?
  let hold_kind = if state_name == "shared" { "read" } else if state_name == "reserved" { "immediate" } else { "exclusive" }
  let ready_path = dir / f"childhold_{state_name}.ready"
  let release_path = dir / f"childhold_{state_name}.release"
  remove_path(ready_path)
  remove_path(release_path)
  env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: hold_kind, LC_DB: db_path.display(), LC_READY: ready_path.display(), LC_GO: "", LC_RESULT: "", LC_RELEASE: release_path.display() }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(ready_path, 10000)?
    var probes: List[Probe] = []
    for op in probe_ops() {
      probes += [our_probe_fresh(db_path, op)?]
    }
    release_path.write("go")?
    let status = wait child?
    reaped = true
    assert status.ok, f"sqlite child holder {state_name} exited cleanly"
    probes
  }?
}

proc sqlite_child_pending_writer_probes(exe: Path, script: Path, db_path: Path, writer_ready: Path, writer_go: Path, writer_result: Path, writer_release: Path) -> Result[List[Probe]] {
  env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: "pending_commit", LC_DB: db_path.display(), LC_READY: writer_ready.display(), LC_GO: writer_go.display(), LC_RESULT: writer_result.display(), LC_RELEASE: writer_release.display() }) {
    let writer = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(writer.pid, signal: "KILL")
        let _ = wait writer
      }
    }
    wait_for_path(writer_ready, 10000)?
    writer_go.write("go")?
    wait_for_path(writer_result, 10000)?
    assert writer_result.read_text()? == "busy", "sqlite pending writer reports busy commit"
    var probes: List[Probe] = []
    for op in probe_ops() {
      probes += [our_probe_fresh(db_path, op)?]
    }
    writer_release.write("go")?
    let status = wait writer?
    reaped = true
    assert status.ok, "sqlite pending writer exited cleanly"
    probes
  }?
}

proc sqlite_child_pending_probes(exe: Path, script: Path, dir: Path, base_path: Path) -> Result[List[Probe]] {
  let db_path = dir / "childhold_pending.db"
  copy_base(base_path, db_path)?
  let reader_ready = dir / "childpending_reader.ready"
  let reader_release = dir / "childpending_reader.release"
  let writer_ready = dir / "childpending_writer.ready"
  let writer_go = dir / "childpending_writer.go"
  let writer_result = dir / "childpending_writer.result"
  let writer_release = dir / "childpending_writer.release"
  for target in [reader_ready, reader_release, writer_ready, writer_go, writer_result, writer_release] {
    remove_path(target)
  }
  env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: "read", LC_DB: db_path.display(), LC_READY: reader_ready.display(), LC_GO: "", LC_RESULT: "", LC_RELEASE: reader_release.display() }) {
    let reader = spawn run $exe $script ?
    var reader_reaped = false
    defer {
      if !reader_reaped {
        let _ = process.kill(reader.pid, signal: "KILL")
        let _ = wait reader
      }
    }
    wait_for_path(reader_ready, 10000)?
    let probes = sqlite_child_pending_writer_probes(exe, script, db_path, writer_ready, writer_go, writer_result, writer_release)?
    reader_release.write("go")?
    let status = wait reader?
    reader_reaped = true
    assert status.ok, "sqlite pending reader exited cleanly"
    probes
  }?
}

proc check_two_connections(dir: Path, base_path: Path) -> Result[Stats] {
  var stats = zero_stats()
  let our_db = dir / "two_our.db"
  let sql_db = dir / "two_sql.db"
  copy_base(base_path, our_db)?
  copy_base(base_path, sql_db)?

  let io = hostfile.host_operations()
  let store = model.HostStore
  let handle_a = io.open(store, our_db, model.OpenOptions()).result?
  let handle_b = io.open(store, our_db, model.OpenOptions()).result?
  var state_a = lock.State(store: store, handle: handle_a, level: transaction.Unlocked)
  var state_b = lock.State(store: store, handle: handle_b, level: transaction.Unlocked)
  let a_shared = step_lock(io, state_a, transaction.Shared)?
  state_a = a_shared
  let a_reserved = step_lock(io, state_a, transaction.Reserved)?
  state_a = a_reserved
  let b_shared = step_lock(io, state_b, transaction.Shared)?
  state_b = b_shared
  let a_pending_call = lock.lock(io, state_a, transaction.Exclusive)
  state_a = a_pending_call.state
  stats = check_call_kind(stats, "two.our.pending_busy", a_pending_call, "busy")
  stats = check_str(stats, "two.our.pending_level", "pending", level_name(state_a.level))
  let our_pending_matrix = blocked_matrix(our_db)?
  let handle_c = io.open(store, our_db, model.OpenOptions()).result?
  var state_c = lock.State(store: store, handle: handle_c, level: transaction.Unlocked)
  let c_call = lock.lock(io, state_c, transaction.Shared)
  state_c = c_call.state
  let our_new_reader = probe_from_result(c_call.result)
  let _ = io.close(state_c.store, handle_c).result?
  let b_unlock = step_unlock(io, state_b, transaction.Unlocked)?
  state_b = b_unlock
  let a_exclusive = lock.lock(io, state_a, transaction.Exclusive)
  state_a = a_exclusive.state
  stats = check_call_kind(stats, "two.our.after_reader_goes.exclusive", a_exclusive, "ok")
  stats = check_str(stats, "two.our.after_reader_goes.level", "exclusive", level_name(state_a.level))
  let a_unlock = step_unlock(io, state_a, transaction.Unlocked)?
  state_a = a_unlock
  let _ = io.close(state_a.store, handle_a).result?
  let _ = io.close(state_b.store, handle_b).result?
  let our_released_matrix = blocked_matrix(our_db)?

  let sql_probe_open = io.open(store, sql_db, model.OpenOptions(writable: false))
  let sql_probe_handle = sql_probe_open.result?
  let writer = sqlite.open(sql_db, busy_timeout: 0ms)?
  let reader = sqlite.open(sql_db, busy_timeout: 0ms)?
  let began_writer = writer.begin(mode: .Immediate) is Ok(_)
  let began_reader = reader.begin(mode: .Deferred) is Ok(_)
  let read_ok = reader.query("SELECT count(*) FROM t") is Ok(_)
  let inserted = writer.execute("INSERT INTO t VALUES(424242)") is Ok(_)
  stats = check_bool(stats, "two.sqlite.writer_reserved", true, began_writer)
  stats = check_bool(stats, "two.sqlite.reader_shared", true, began_reader and read_ok)
  stats = check_bool(stats, "two.sqlite.insert_before_commit", true, inserted)
  let commit_busy = writer.commit() is Err(_)
  stats = check_bool(stats, "two.sqlite.commit_pending_busy", true, commit_busy)
  stats = check_bool(stats, "two.sqlite.still_in_transaction", true, writer.in_transaction() ?? false)
  let sql_pending_matrix = blocked_with(sql_probe_handle)?
  stats = check_list_bool(stats, "two.matrix.pending_vs_sqlite", sql_pending_matrix, our_pending_matrix)
  let sql_new_reader = sqlite_probe_fresh(sql_db, "read")?
  stats = check_probe(stats, "two.new_reader.blocked", sql_new_reader, our_new_reader)
  let rolled_back = reader.rollback() is Ok(_)
  stats = check_bool(stats, "two.sqlite.reader_rollback", true, rolled_back)
  let committed = writer.commit() is Ok(_)
  stats = check_bool(stats, "two.sqlite.commit_after_reader", true, committed)
  stats = check_bool(stats, "two.sqlite.autocommit_restored", false, writer.in_transaction() ?? false)
  let sql_released_matrix = blocked_with(sql_probe_handle)?
  stats = check_list_bool(stats, "two.matrix.released_vs_sqlite", sql_released_matrix, our_released_matrix)
  stats = check_list_bool(stats, "two.sqlite.released_all_false", [false, false, false, false, false], sql_released_matrix)
  let _ = io.close(store, sql_probe_handle).result?
  reader.close()?
  writer.close()?
  Ok(stats)
}

proc check_unrelated_descriptor(dir: Path, base_path: Path) -> Result[Stats] {
  var stats = zero_stats()
  let db_path = dir / "unrelated.db"
  copy_base(base_path, db_path)?
  let io = hostfile.host_operations()
  let store = model.HostStore
  let handle_a = io.open(store, db_path, model.OpenOptions()).result?
  var state_a = lock.State(store: store, handle: handle_a, level: transaction.Unlocked)
  state_a = step_lock(io, state_a, transaction.Shared)?
  state_a = step_lock(io, state_a, transaction.Reserved)?
  let before = sqlite_probe_fresh(db_path, "immediate")?
  let extra = fs.open_file(db_path)?
  let _ = extra.read_at(0, 16)?
  extra.close()?
  let _ = db_path.read_bytes()?
  stats = check_str(stats, "unrelated.reserved.level", "reserved", level_name(state_a.level))
  stats = check_bool(stats, "unrelated.reserved.check_reserved", true, lock.check_reserved_lock(io, state_a).result?)
  let after = sqlite_probe_fresh(db_path, "immediate")?
  stats = check_probe(stats, "unrelated.reserved.still_blocks_sqlite", before, after)
  stats = check_list_bool(stats, "unrelated.reserved.matrix", [false, false, true, false, true], blocked_matrix(db_path)?)
  state_a = step_lock(io, state_a, transaction.Exclusive)?
  let exclusive_before = sqlite_probe_fresh(db_path, "read")?
  let extra2 = fs.open_file(db_path)?
  let _ = extra2.read_at(0, 16)?
  extra2.close()?
  let _ = db_path.read_bytes()?
  stats = check_bool(stats, "unrelated.exclusive.check_reserved", true, lock.check_reserved_lock(io, state_a).result?)
  let exclusive_after = sqlite_probe_fresh(db_path, "read")?
  stats = check_probe(stats, "unrelated.exclusive.still_blocks_sqlite", exclusive_before, exclusive_after)
  stats = check_list_bool(stats, "unrelated.exclusive.matrix", [true, true, true, true, true], blocked_matrix(db_path)?)
  state_a = step_unlock(io, state_a, transaction.Unlocked)?
  let _ = io.close(state_a.store, handle_a).result?
  stats = check_list_bool(stats, "unrelated.released.matrix", [false, false, false, false, false], blocked_matrix(db_path)?)
  Ok(stats)
}

proc check_busy_timeout(exe: Path, script: Path, dir: Path, base_path: Path) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let negative_path = dir / "busy_negative.bin"
  negative_path.write("x")?
  let negative_handle = io.open(store, negative_path, model.OpenOptions()).result?
  let negative_state = lock.State(store: store, handle: negative_handle, level: transaction.Unlocked)
  let negative_call = lock.lock_with_timeout(io, negative_state, transaction.Shared, -1)
  stats = check_call_kind(stats, "busy.negative_timeout", negative_call, "misuse")
  stats = check_str(stats, "busy.negative_timeout.level", "unlocked", level_name(negative_call.state.level))
  let _ = io.close(store, negative_handle).result?

  let wait_db = dir / "busy_wait.db"
  copy_base(base_path, wait_db)?
  let wait_ready = dir / "busy_wait.ready"
  let wait_release = dir / "busy_wait.release"
  remove_path(wait_ready)
  remove_path(wait_release)
  let wait_stats = env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: "immediate", LC_DB: wait_db.display(), LC_READY: wait_ready.display(), LC_GO: "", LC_RESULT: "", LC_RELEASE: wait_release.display() }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(wait_ready, 10000)?
    let handle = io.open(store, wait_db, model.OpenOptions()).result?
    var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
    state = step_lock(io, state, transaction.Shared)?
    var inner = zero_stats()
    let immediate_busy = lock.lock_with_timeout(io, state, transaction.Reserved, 0)
    state = immediate_busy.state
    inner = check_call_kind(inner, "busy.wait.zero_timeout_busy", immediate_busy, "busy")
    inner = check_str(inner, "busy.wait.zero_level", "shared", level_name(state.level))
    wait_release.write("go")?
    let started = time.monotonic()?
    let waited = lock.lock_with_timeout(io, state, transaction.Reserved, 3000)
    state = waited.state
    let finished = time.monotonic()?
    inner = check_call_kind(inner, "busy.wait.retry_succeeds", waited, "ok")
    inner = check_str(inner, "busy.wait.retry_level", "reserved", level_name(state.level))
    inner = check_bool(inner, "busy.wait.elapsed_within_timeout", (finished - started) / 1000000 <= 3000, true)
    state = step_unlock(io, state, transaction.Unlocked)?
    let _ = io.close(state.store, handle).result?
    let status = wait child?
    reaped = true
    assert status.ok, "sqlite immediate holder exited cleanly"
    inner
  }?
  stats = merge_stats(stats, wait_stats)

  let timeout_db = dir / "busy_timeout.db"
  copy_base(base_path, timeout_db)?
  let timeout_ready = dir / "busy_timeout.ready"
  let timeout_release = dir / "busy_timeout.release"
  remove_path(timeout_ready)
  remove_path(timeout_release)
  let timeout_stats = env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: "immediate", LC_DB: timeout_db.display(), LC_READY: timeout_ready.display(), LC_GO: "", LC_RESULT: "", LC_RELEASE: timeout_release.display() }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(timeout_ready, 10000)?
    let handle = io.open(store, timeout_db, model.OpenOptions()).result?
    var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
    state = step_lock(io, state, transaction.Shared)?
    var inner = zero_stats()
    let started = time.monotonic()?
    let expired = lock.lock_with_timeout(io, state, transaction.Reserved, 120)
    state = expired.state
    let finished = time.monotonic()?
    inner = check_call_kind(inner, "busy.timeout.expires_busy", expired, "busy")
    inner = check_bool(inner, "busy.timeout.waited_full_duration", (finished - started) / 1000000 >= 120, true)
    inner = check_str(inner, "busy.timeout.level_stays_shared", "shared", level_name(state.level))
    process.kill(child.pid, signal: "KILL")?
    let killed = wait child?
    reaped = true
    assert !killed.ok, "busy timeout holder was killed"
    let after_kill = lock.lock_with_timeout(io, state, transaction.Reserved, 2000)
    state = after_kill.state
    inner = check_call_kind(inner, "busy.timeout.acquires_after_kill", after_kill, "ok")
    state = step_unlock(io, state, transaction.Unlocked)?
    let _ = io.close(state.store, handle).result?
    inner
  }?
  stats = merge_stats(stats, timeout_stats)

  let pending_db = dir / "busy_pending.db"
  copy_base(base_path, pending_db)?
  let pending_ready = dir / "busy_pending.ready"
  let pending_release = dir / "busy_pending.release"
  remove_path(pending_ready)
  remove_path(pending_release)
  let pending_stats = env ({ LC_CHILD: "true", LC_MODE: "hold", LC_HOLD: "read", LC_DB: pending_db.display(), LC_READY: pending_ready.display(), LC_GO: "", LC_RESULT: "", LC_RELEASE: pending_release.display() }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    wait_for_path(pending_ready, 10000)?
    let handle = io.open(store, pending_db, model.OpenOptions()).result?
    var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
    state = step_lock(io, state, transaction.Shared)?
    state = step_lock(io, state, transaction.Reserved)?
    var inner = zero_stats()
    let pending_busy = lock.lock_with_timeout(io, state, transaction.Exclusive, 0)
    state = pending_busy.state
    inner = check_call_kind(inner, "busy.pending.zero_timeout_busy", pending_busy, "busy")
    inner = check_str(inner, "busy.pending.level", "pending", level_name(state.level))
    let matrix = blocked_matrix(pending_db)?
    inner = check_list_bool(inner, "busy.pending.matrix", [true, true, true, false, true], matrix)
    let in_process_read = sqlite_probe_fresh(pending_db, "schema")?
    let child_read = sqlite_probe_child(exe, script, pending_db, "schema")?
    inner = check_probe(inner, "busy.pending.child_sees_pending", in_process_read, child_read)
    pending_release.write("go")?
    let acquired = lock.lock_with_timeout(io, state, transaction.Exclusive, 3000)
    state = acquired.state
    inner = check_call_kind(inner, "busy.pending.retry_acquires", acquired, "ok")
    inner = check_str(inner, "busy.pending.retry_level", "exclusive", level_name(state.level))
    state = step_unlock(io, state, transaction.Unlocked)?
    let _ = io.close(state.store, handle).result?
    let status = wait child?
    reaped = true
    assert status.ok, "sqlite read holder exited cleanly"
    inner
  }?
  stats = merge_stats(stats, pending_stats)
  Ok(stats)
}

proc sqlite_readonly_query(db_path: Path, query: Str) -> Result[SqliteAttempt] {
  let db = sqlite.open(db_path, mode: .ReadOnly, busy_timeout: 0ms)?
  let observed = match db.query(query) {
    Ok(_) => SqliteAttempt(kind: "ok", code: 0, extended: 0)
    Err(.Busy {code, extended_code, ..}) => SqliteAttempt(kind: "busy", code: code ?? -1, extended: extended_code ?? -1)
    Err(.Open {code, extended_code, ..}) => SqliteAttempt(kind: "open", code: code ?? -1, extended: extended_code ?? -1)
    Err(_) => SqliteAttempt(kind: "error", code: -1, extended: -1)
  }
  db.close()?
  Ok(observed)
}

proc check_hot_journals(dir: Path, base_path: Path) -> Result[Stats] {
  var stats = zero_stats()
  let io = hostfile.host_operations()
  let store = model.HostStore
  let base_bytes = base_path.read_bytes()?

  let absent_db = dir / "hot_absent.db"
  let absent_journal = dir / "hot_absent.db-journal"
  copy_base(base_path, absent_db)?
  remove_path(absent_journal)
  let absent_handle = io.open(store, absent_db, model.OpenOptions()).result?
  var absent_state = lock.State(store: store, handle: absent_handle, level: transaction.Unlocked)
  absent_state = step_lock(io, absent_state, transaction.Shared)?
  let absent_call = lock.check_hot_journal(io, absent_state, absent_journal, false)
  absent_state = absent_call.state
  stats = check_hot_kind(stats, "hot.absent.our", absent_call, "absent")
  stats = check_str(stats, "hot.absent.level", "shared", level_name(absent_state.level))
  stats = check_bool(stats, "hot.absent.journal_absent", false, absent_journal.exists() ?? true)
  absent_state = step_unlock(io, absent_state, transaction.Unlocked)?
  let _ = io.close(absent_state.store, absent_handle).result?
  let absent_sql = sqlite_probe_fresh(absent_db, "schema")?
  stats = check_str(stats, "hot.absent.sqlite_ok", "ok", absent_sql.kind)
  stats = check_bool(stats, "hot.absent.sqlite_no_journal", false, absent_journal.exists() ?? true)

  let cold_db = dir / "hot_cold.db"
  let cold_journal = dir / "hot_cold.db-journal"
  copy_base(base_path, cold_db)?
  cold_journal.write(bytes.from_ints([0, 0, 0])?)?
  let cold_handle = io.open(store, cold_db, model.OpenOptions()).result?
  var cold_state = lock.State(store: store, handle: cold_handle, level: transaction.Unlocked)
  cold_state = step_lock(io, cold_state, transaction.Shared)?
  let cold_call = lock.check_hot_journal(io, cold_state, cold_journal, false)
  cold_state = cold_call.state
  stats = check_hot_kind(stats, "hot.cold.our", cold_call, "cold")
  stats = check_bool(stats, "hot.cold.journal_kept", true, cold_journal.exists() ?? false)
  stats = check_int(stats, "hot.cold.journal_bytes", 3, cold_journal.read_bytes()?.len())
  cold_state = step_unlock(io, cold_state, transaction.Unlocked)?
  let _ = io.close(cold_state.store, cold_handle).result?
  let cold_sql = sqlite_probe_fresh(cold_db, "schema")?
  stats = check_str(stats, "hot.cold.sqlite_ok", "ok", cold_sql.kind)
  stats = check_bool(stats, "hot.cold.sqlite_keeps_journal", true, cold_journal.exists() ?? false)
  stats = check_int(stats, "hot.cold.sqlite_journal_bytes", 3, cold_journal.read_bytes()?.len())

  let hot_db = dir / "hot_hot.db"
  let hot_journal = dir / "hot_hot.db-journal"
  copy_base(base_path, hot_db)?
  hot_journal.write(bytes.from_ints([1])?)?
  let hot_bytes_before = hot_db.read_bytes()?
  let hot_handle = io.open(store, hot_db, model.OpenOptions()).result?
  var hot_state = lock.State(store: store, handle: hot_handle, level: transaction.Unlocked)
  hot_state = step_lock(io, hot_state, transaction.Shared)?
  let hot_call = lock.check_hot_journal(io, hot_state, hot_journal, false)
  hot_state = hot_call.state
  stats = check_hot_kind(stats, "hot.hot.our", hot_call, "hot")
  stats = check_bool(stats, "hot.hot.journal_untouched", true, hot_journal.exists() ?? false)
  stats = check_bool(stats, "hot.hot.db_untouched", true, hot_db.read_bytes()? == hot_bytes_before)
  hot_state = step_unlock(io, hot_state, transaction.Unlocked)?
  let _ = io.close(hot_state.store, hot_handle).result?

  let hot_ref_db = dir / "hot_ref.db"
  let hot_ref_journal = dir / "hot_ref.db-journal"
  copy_base(base_path, hot_ref_db)?
  hot_ref_journal.write(bytes.from_ints([1])?)?
  let hot_sql = sqlite_probe_fresh(hot_ref_db, "schema")?
  stats = check_str(stats, "hot.hot.sqlite_recovers", "ok", hot_sql.kind)
  stats = check_bool(stats, "hot.hot.sqlite_removes_journal", false, hot_ref_journal.exists() ?? true)
  stats = check_bool(stats, "hot.hot.sqlite_db_restored", true, hot_ref_db.read_bytes()? == base_bytes)

  let ro_db = dir / "hot_ro.db"
  let ro_journal = dir / "hot_ro.db-journal"
  copy_base(base_path, ro_db)?
  ro_journal.write(bytes.from_ints([1])?)?
  let ro_handle = io.open(store, ro_db, model.OpenOptions(writable: false)).result?
  var ro_state = lock.State(store: store, handle: ro_handle, level: transaction.Unlocked)
  ro_state = step_lock(io, ro_state, transaction.Shared)?
  let ro_call = lock.check_hot_journal(io, ro_state, ro_journal, true)
  ro_state = ro_call.state
  stats = check_hot_error(stats, "hot.readonly.our", ro_call, "readonly", 8)
  stats = check_str(stats, "hot.readonly.level", "shared", level_name(ro_state.level))
  stats = check_bool(stats, "hot.readonly.journal_untouched", true, ro_journal.exists() ?? false)
  let _ = io.close(ro_state.store, ro_handle).result?
  let ro_attempt = sqlite_readonly_query(ro_db, "SELECT count(*) FROM sqlite_schema")?
  stats = check_str(stats, "hot.readonly.sqlite_kind", "open", ro_attempt.kind)
  stats = check_int(stats, "hot.readonly.sqlite_primary", 8, ro_attempt.code)
  stats = check_int(stats, "hot.readonly.sqlite_extended", 776, ro_attempt.extended)
  stats = check_bool(stats, "hot.readonly.sqlite_journal_untouched", true, ro_journal.exists() ?? false)

  let held_db = dir / "hot_held.db"
  let held_journal = dir / "hot_held.db-journal"
  copy_base(base_path, held_db)?
  held_journal.write(bytes.from_ints([1])?)?
  let held_a = io.open(store, held_db, model.OpenOptions()).result?
  let held_b = io.open(store, held_db, model.OpenOptions()).result?
  var held_state_a = lock.State(store: store, handle: held_a, level: transaction.Unlocked)
  var held_state_b = lock.State(store: store, handle: held_b, level: transaction.Unlocked)
  held_state_a = step_lock(io, held_state_a, transaction.Shared)?
  held_state_a = step_lock(io, held_state_a, transaction.Reserved)?
  held_state_b = step_lock(io, held_state_b, transaction.Shared)?
  let held_call = lock.check_hot_journal(io, held_state_b, held_journal, false)
  held_state_b = held_call.state
  stats = check_hot_kind(stats, "hot.reserved_held.our", held_call, "cold")
  stats = check_bool(stats, "hot.reserved_held.journal_kept", true, held_journal.exists() ?? false)
  held_state_a = step_unlock(io, held_state_a, transaction.Unlocked)?
  held_state_b = step_unlock(io, held_state_b, transaction.Unlocked)?
  let _ = io.close(held_state_a.store, held_a).result?
  let _ = io.close(held_state_b.store, held_b).result?
  let held_ref_db = dir / "hot_held_ref.db"
  let held_ref_journal = dir / "hot_held_ref.db-journal"
  copy_base(base_path, held_ref_db)?
  let held_sql_writer = sqlite.open(held_ref_db, busy_timeout: 0ms)?
  let held_begin = held_sql_writer.begin(mode: .Immediate) is Ok(_)
  held_ref_journal.write(bytes.from_ints([1])?)?
  let held_sql_reader = sqlite_probe_fresh(held_ref_db, "schema")?
  stats = check_bool(stats, "hot.reserved_held.sqlite_writer", true, held_begin)
  stats = check_str(stats, "hot.reserved_held.sqlite_reads", "ok", held_sql_reader.kind)
  stats = check_bool(stats, "hot.reserved_held.sqlite_keeps_journal", true, held_ref_journal.exists() ?? false)
  let _ = held_sql_writer.rollback()
  held_sql_writer.close()?

  let empty_db = dir / "hot_empty.db"
  let empty_journal = dir / "hot_empty.db-journal"
  remove_path(empty_db)
  remove_path(empty_journal)
  empty_db.write(bytes.from_text(""))?
  empty_journal.write(bytes.from_ints([1])?)?
  let empty_handle = io.open(store, empty_db, model.OpenOptions()).result?
  var empty_state = lock.State(store: store, handle: empty_handle, level: transaction.Unlocked)
  empty_state = step_lock(io, empty_state, transaction.Shared)?
  let empty_call = lock.check_hot_journal(io, empty_state, empty_journal, false)
  empty_state = empty_call.state
  stats = check_hot_kind(stats, "hot.empty.our", empty_call, "absent")
  stats = check_str(stats, "hot.empty.level", "shared", level_name(empty_state.level))
  stats = check_bool(stats, "hot.empty.journal_deleted", false, empty_journal.exists() ?? true)
  stats = check_int(stats, "hot.empty.db_size", 0, fs.stat(empty_db)?.size)
  empty_state = step_unlock(io, empty_state, transaction.Unlocked)?
  let _ = io.close(empty_state.store, empty_handle).result?

  let empty_ref_db = dir / "hot_empty_ref.db"
  let empty_ref_journal = dir / "hot_empty_ref.db-journal"
  remove_path(empty_ref_db)
  remove_path(empty_ref_journal)
  empty_ref_db.write(bytes.from_text(""))?
  empty_ref_journal.write(bytes.from_ints([1])?)?
  let empty_sql = sqlite_probe_fresh(empty_ref_db, "schema")?
  stats = check_str(stats, "hot.empty.sqlite_ok", "ok", empty_sql.kind)
  stats = check_bool(stats, "hot.empty.sqlite_deletes_journal", false, empty_ref_journal.exists() ?? true)
  stats = check_int(stats, "hot.empty.sqlite_db_size", 0, fs.stat(empty_ref_db)?.size)

  let empty_ro_db = dir / "hot_empty_ro.db"
  let empty_ro_journal = dir / "hot_empty_ro.db-journal"
  remove_path(empty_ro_db)
  remove_path(empty_ro_journal)
  empty_ro_db.write(bytes.from_text(""))?
  empty_ro_journal.write(bytes.from_ints([1])?)?
  let empty_ro_handle = io.open(store, empty_ro_db, model.OpenOptions(writable: false)).result?
  var empty_ro_state = lock.State(store: store, handle: empty_ro_handle, level: transaction.Unlocked)
  empty_ro_state = step_lock(io, empty_ro_state, transaction.Shared)?
  let empty_ro_call = lock.check_hot_journal(io, empty_ro_state, empty_ro_journal, true)
  empty_ro_state = empty_ro_call.state
  stats = check_hot_kind(stats, "hot.empty_readonly.our", empty_ro_call, "cold")
  stats = check_bool(stats, "hot.empty_readonly.journal_kept", true, empty_ro_journal.exists() ?? false)
  let _ = io.close(empty_ro_state.store, empty_ro_handle).result?
  let empty_ro_attempt = sqlite_readonly_query(empty_ro_db, "SELECT count(*) FROM sqlite_schema")?
  stats = check_str(stats, "hot.empty_readonly.sqlite_ok", "ok", empty_ro_attempt.kind)
  stats = check_bool(stats, "hot.empty_readonly.sqlite_keeps_journal", true, empty_ro_journal.exists() ?? false)

  let contend_db = dir / "hot_contend.db"
  let contend_journal = dir / "hot_contend.db-journal"
  copy_base(base_path, contend_db)?
  contend_journal.write(bytes.from_ints([1])?)?
  let contend_a = io.open(store, contend_db, model.OpenOptions()).result?
  let contend_b = io.open(store, contend_db, model.OpenOptions()).result?
  var contend_state_a = lock.State(store: store, handle: contend_a, level: transaction.Unlocked)
  var contend_state_b = lock.State(store: store, handle: contend_b, level: transaction.Unlocked)
  contend_state_a = step_lock(io, contend_state_a, transaction.Shared)?
  contend_state_b = step_lock(io, contend_state_b, transaction.Shared)?
  let contend_call = lock.check_hot_journal(io, contend_state_a, contend_journal, false)
  contend_state_a = contend_call.state
  stats = check_hot_kind(stats, "hot.contended.our", contend_call, "hot")
  let contend_exclusive = lock.lock(io, contend_state_a, transaction.Exclusive)
  contend_state_a = contend_exclusive.state
  stats = check_call_kind(stats, "hot.contended.our_exclusive_busy", contend_exclusive, "busy")
  stats = check_str(stats, "hot.contended.our_level_stays_shared", "shared", level_name(contend_state_a.level))
  stats = check_bool(stats, "hot.contended.journal_kept", true, contend_journal.exists() ?? false)
  contend_state_b = step_unlock(io, contend_state_b, transaction.Unlocked)?
  let contend_exclusive2 = lock.lock(io, contend_state_a, transaction.Exclusive)
  contend_state_a = contend_exclusive2.state
  stats = check_call_kind(stats, "hot.contended.our_exclusive_after_release", contend_exclusive2, "ok")
  contend_state_a = step_unlock(io, contend_state_a, transaction.Unlocked)?
  let _ = io.close(contend_state_a.store, contend_a).result?
  let _ = io.close(contend_state_b.store, contend_b).result?
  let contend_ref_db = dir / "hot_contend_ref.db"
  let contend_ref_journal = dir / "hot_contend_ref.db-journal"
  copy_base(base_path, contend_ref_db)?
  let contend_reader = sqlite.open(contend_ref_db, busy_timeout: 0ms)?
  let _ = contend_reader.begin(mode: .Deferred)?
  let _ = contend_reader.query("SELECT count(*) FROM t")?
  contend_ref_journal.write(bytes.from_ints([1])?)?
  let contend_sql_busy = sqlite_probe_fresh(contend_ref_db, "schema")?
  stats = check_str(stats, "hot.contended.sqlite_busy", "busy", contend_sql_busy.kind)
  stats = check_int(stats, "hot.contended.sqlite_busy_code", 5, contend_sql_busy.code)
  stats = check_bool(stats, "hot.contended.sqlite_journal_kept", true, contend_ref_journal.exists() ?? false)
  let _ = contend_reader.rollback()
  contend_reader.close()?
  let contend_sql_ok = sqlite_probe_fresh(contend_ref_db, "schema")?
  stats = check_str(stats, "hot.contended.sqlite_after_release", "ok", contend_sql_ok.kind)
  stats = check_bool(stats, "hot.contended.sqlite_recovered", false, contend_ref_journal.exists() ?? true)

  let misuse_handle = io.open(store, absent_db, model.OpenOptions()).result?
  let misuse_state = lock.State(store: store, handle: misuse_handle, level: transaction.Unlocked)
  let misuse_call = lock.check_hot_journal(io, misuse_state, absent_journal, false)
  stats = check_hot_error(stats, "hot.misuse.unlocked", misuse_call, "misuse", 21)
  let _ = io.close(store, misuse_handle).result?
  Ok(stats)
}

proc sim_exists(store_in: model.Store, target: Path) -> Result[SimExists] {
  let io = model.operations()
  let opened = io.open(store_in, target, model.OpenOptions(writable: false))
  match opened.result {
    Ok(handle) => {
      let closed = io.close(opened.store, handle)
      let _ = closed.result?
      Ok(SimExists(store: closed.store, exists: true))
    }
    Err(error) => match error {
      model.IoError.NotFound {..} => Ok(SimExists(store: opened.store, exists: false))
      else => fail "unexpected existence open result"
    }
  }
}

proc trace_contains(entries: List[model.TraceEntry], operation: Str, target: Str, outcome: Str) -> Bool {
  for line in model.trace_lines(entries) {
    let fields = line.split(separator: "\t")
    if fields.len() >= 7 and fields[1] == operation and fields[2] == target and fields[3] == outcome {
      return true
    }
  }
  false
}

proc check_model_hot_journals() -> Result[Stats] {
  var stats = zero_stats()
  let io = model.operations()
  let db_bytes = bytes.from_text("0123456789")

  var store_absent = model.new_store(model.Plan(seed: 71, chaos: false))
  store_absent = sim_write_file(store_absent, p"absent.db", db_bytes)?
  let open_absent = sim_open(store_absent, p"absent.db", model.OpenOptions())?
  var state_absent = lock.State(store: open_absent.store, handle: open_absent.handle, level: transaction.Unlocked)
  state_absent = step_lock(io, state_absent, transaction.Shared)?
  let absent_call = lock.check_hot_journal(io, state_absent, p"absent.db-journal", false)
  state_absent = absent_call.state
  stats = check_hot_kind(stats, "model.hot.absent", absent_call, "absent")
  stats = check_str(stats, "model.hot.absent.level", "shared", level_name(state_absent.level))
  state_absent = step_unlock(io, state_absent, transaction.Unlocked)?
  let absent_closed = io.close(state_absent.store, open_absent.handle)
  let _ = absent_closed.result?
  let absent_exists = sim_exists(absent_closed.store, p"absent.db-journal")?
  stats = check_bool(stats, "model.hot.absent.journal_absent", false, absent_exists.exists)

  var store_cold = model.new_store(model.Plan(seed: 72, chaos: false))
  store_cold = sim_write_file(store_cold, p"cold.db", db_bytes)?
  store_cold = sim_write_file(store_cold, p"cold.db-journal", bytes.from_ints([0, 0])?)?
  let open_cold = sim_open(store_cold, p"cold.db", model.OpenOptions())?
  var state_cold = lock.State(store: open_cold.store, handle: open_cold.handle, level: transaction.Unlocked)
  state_cold = step_lock(io, state_cold, transaction.Shared)?
  let cold_call = lock.check_hot_journal(io, state_cold, p"cold.db-journal", false)
  state_cold = cold_call.state
  stats = check_hot_kind(stats, "model.hot.cold", cold_call, "cold")
  state_cold = step_unlock(io, state_cold, transaction.Unlocked)?
  let cold_closed = io.close(state_cold.store, open_cold.handle)
  let _ = cold_closed.result?
  let cold_exists = sim_exists(cold_closed.store, p"cold.db-journal")?
  stats = check_bool(stats, "model.hot.cold.journal_kept", true, cold_exists.exists)

  var store_hot = model.new_store(model.Plan(seed: 73, chaos: false))
  store_hot = sim_write_file(store_hot, p"hot.db", db_bytes)?
  store_hot = sim_write_file(store_hot, p"hot.db-journal", bytes.from_ints([1])?)?
  let open_hot = sim_open(store_hot, p"hot.db", model.OpenOptions())?
  var state_hot = lock.State(store: open_hot.store, handle: open_hot.handle, level: transaction.Unlocked)
  state_hot = step_lock(io, state_hot, transaction.Shared)?
  let hot_call = lock.check_hot_journal(io, state_hot, p"hot.db-journal", false)
  state_hot = hot_call.state
  stats = check_hot_kind(stats, "model.hot.hot", hot_call, "hot")
  stats = check_str(stats, "model.hot.hot.level", "shared", level_name(state_hot.level))
  state_hot = step_unlock(io, state_hot, transaction.Unlocked)?
  let hot_closed = io.close(state_hot.store, open_hot.handle)
  let _ = hot_closed.result?
  let hot_exists = sim_exists(hot_closed.store, p"hot.db-journal")?
  stats = check_bool(stats, "model.hot.hot.journal_kept", true, hot_exists.exists)

  var store_zero = model.new_store(model.Plan(seed: 74, chaos: false))
  store_zero = sim_write_file(store_zero, p"zero.db", bytes.from_text(""))?
  store_zero = sim_write_file(store_zero, p"zero.db-journal", bytes.from_ints([1])?)?
  let open_zero = sim_open(store_zero, p"zero.db", model.OpenOptions())?
  var state_zero = lock.State(store: open_zero.store, handle: open_zero.handle, level: transaction.Unlocked)
  state_zero = step_lock(io, state_zero, transaction.Shared)?
  let zero_call = lock.check_hot_journal(io, state_zero, p"zero.db-journal", false)
  state_zero = zero_call.state
  stats = check_hot_kind(stats, "model.hot.zero", zero_call, "absent")
  stats = check_str(stats, "model.hot.zero.level", "shared", level_name(state_zero.level))
  state_zero = step_unlock(io, state_zero, transaction.Unlocked)?
  let zero_closed = io.close(state_zero.store, open_zero.handle)
  let _ = zero_closed.result?
  let zero_exists = sim_exists(zero_closed.store, p"zero.db-journal")?
  stats = check_bool(stats, "model.hot.zero.journal_deleted", false, zero_exists.exists)
  stats = check_bool(stats, "model.hot.zero.unlink_traced", true, trace_contains(model.trace(zero_exists.store), "unlink", "zero.db-journal", "ok"))
  let zero_steps = lock_trace_steps(model.trace(zero_exists.store)).join("|")
  stats = check_bool(stats, "model.hot.zero.reserved_step", true, zero_steps.find("lock 1073741825 1 mode=exclusive") != null)
  stats = check_bool(stats, "model.hot.zero.downgrade_step", true, zero_steps.find("unlock 1073741824 2 mode=unlocked") != null)

  var store_ro = model.new_store(model.Plan(seed: 75, chaos: false))
  store_ro = sim_write_file(store_ro, p"ro.db", db_bytes)?
  store_ro = sim_write_file(store_ro, p"ro.db-journal", bytes.from_ints([1])?)?
  let open_ro = sim_open(store_ro, p"ro.db", model.OpenOptions(writable: false))?
  var state_ro = lock.State(store: open_ro.store, handle: open_ro.handle, level: transaction.Unlocked)
  state_ro = step_lock(io, state_ro, transaction.Shared)?
  let ro_call = lock.check_hot_journal(io, state_ro, p"ro.db-journal", true)
  state_ro = ro_call.state
  stats = check_hot_error(stats, "model.hot.readonly", ro_call, "readonly", 8)
  stats = check_str(stats, "model.hot.readonly.level", "shared", level_name(state_ro.level))
  state_ro = step_unlock(io, state_ro, transaction.Unlocked)?
  let ro_closed = io.close(state_ro.store, open_ro.handle)
  let _ = ro_closed.result?
  let ro_exists = sim_exists(ro_closed.store, p"ro.db-journal")?
  stats = check_bool(stats, "model.hot.readonly.journal_kept", true, ro_exists.exists)

  let fault_plan = model.Plan(seed: 76, chaos: false, injections: [model.Injection(step: 14, fault: model.FaultEio)])
  var store_fault = model.new_store(fault_plan)
  store_fault = sim_write_file(store_fault, p"fault.db", db_bytes)?
  store_fault = sim_write_file(store_fault, p"fault.db-journal", bytes.from_ints([1])?)?
  let open_fault = sim_open(store_fault, p"fault.db", model.OpenOptions())?
  var state_fault = lock.State(store: open_fault.store, handle: open_fault.handle, level: transaction.Unlocked)
  state_fault = step_lock(io, state_fault, transaction.Shared)?
  let fault_call = lock.check_hot_journal(io, state_fault, p"fault.db-journal", false)
  state_fault = fault_call.state
  stats = check_hot_error(stats, "model.hot.read_fault", fault_call, "io", 10)
  stats = check_str(stats, "model.hot.read_fault.level", "shared", level_name(state_fault.level))
  state_fault = step_unlock(io, state_fault, transaction.Unlocked)?
  let fault_closed = io.close(state_fault.store, open_fault.handle)
  let _ = fault_closed.result?
  let fault_exists = sim_exists(fault_closed.store, p"fault.db-journal")?
  stats = check_bool(stats, "model.hot.read_fault.journal_kept", true, fault_exists.exists)
  stats = check_bool(stats, "model.hot.read_fault.eio_traced", true, trace_contains(model.trace(fault_exists.store), "read", "handle 4", "eio"))
  Ok(stats)
}

proc check_persist_journal(dir: Path) -> Result[Stats] {
  var stats = zero_stats()
  let db_path = dir / "persist.db"
  let journal_path = dir / "persist.db-journal"
  remove_path(db_path)
  remove_path(journal_path)
  {
    let db = sqlite.open(db_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(x INTEGER)")?
    let _ = db.query("PRAGMA journal_mode=PERSIST")?
    let _ = db.execute("INSERT INTO t VALUES(1)")?
    db.close()?
  }
  stats = check_bool(stats, "hot.persist.journal_created", true, journal_path.exists() ?? false)
  if journal_path.exists() ?? false {
    let journal_bytes = journal_path.read_bytes()?
    stats = check_bool(stats, "hot.persist.journal_nonempty", true, journal_bytes.len() > 0)
    let first = if journal_bytes.len() > 0 { journal_bytes.byte_at(0) ?? 1 } else { 1 }
    stats = check_int(stats, "hot.persist.first_byte_zero", 0, first)
    let io = hostfile.host_operations()
    let store = model.HostStore
    let handle = io.open(store, db_path, model.OpenOptions()).result?
    var state = lock.State(store: store, handle: handle, level: transaction.Unlocked)
    state = step_lock(io, state, transaction.Shared)?
    let call = lock.check_hot_journal(io, state, journal_path, false)
    state = call.state
    stats = check_hot_kind(stats, "hot.persist.our", call, "cold")
    stats = check_bool(stats, "hot.persist.our_keeps_journal", true, journal_path.exists() ?? false)
    state = step_unlock(io, state, transaction.Unlocked)?
    let _ = io.close(state.store, handle).result?
    let sql = sqlite_probe_fresh(db_path, "schema")?
    stats = check_str(stats, "hot.persist.sqlite_ok", "ok", sql.kind)
    stats = check_bool(stats, "hot.persist.sqlite_keeps_journal", true, journal_path.exists() ?? false)
  }
  Ok(stats)
}

proc negative_control() -> Stats {
  let stats = check_str(zero_stats(), "negative_control", "ok", "busy")
  assert stats.comparisons == 1 and stats.disagreements == 1, "deliberate mismatch is caught"
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  stats
}

proc run_child() -> Result[Unit] {
  let mode = env.get_or("LC_MODE", "")?
  if mode == "probe" {
    let db_path = fp"{env.get_or("LC_DB", "")?}"
    let op = env.get_or("LC_OP", "read")?
    let observed = sqlite_probe_fresh(db_path, op)?
    print f"{observed.kind} {observed.code}"
    return Ok(())
  }
  if mode == "hold" {
    let hold_kind = env.get_or("LC_HOLD", "")?
    let db_path = fp"{env.get_or("LC_DB", "")?}"
    let ready_path = fp"{env.get_or("LC_READY", "")?}"
    let go_path = fp"{env.get_or("LC_GO", "")?}"
    let result_path = fp"{env.get_or("LC_RESULT", "")?}"
    let release_path = fp"{env.get_or("LC_RELEASE", "")?}"
    let db = sqlite.open(db_path, busy_timeout: 0ms)?
    if hold_kind == "read" {
      let _ = db.begin(mode: .Deferred)?
      let _ = db.query("SELECT count(*) FROM t")?
      ready_path.write("ready")?
      wait_for_path(release_path, 30000)?
      let _ = db.rollback()
    } else if hold_kind == "immediate" {
      let _ = db.begin(mode: .Immediate)?
      ready_path.write("ready")?
      wait_for_path(release_path, 30000)?
      let _ = db.rollback()
    } else if hold_kind == "exclusive" {
      let _ = db.begin(mode: .Exclusive)?
      ready_path.write("ready")?
      wait_for_path(release_path, 30000)?
      let _ = db.rollback()
    } else if hold_kind == "pending_commit" {
      let _ = db.begin(mode: .Immediate)?
      let _ = db.execute("INSERT INTO t VALUES(424242)")?
      ready_path.write("ready")?
      wait_for_path(go_path, 30000)?
      let outcome = match db.commit() {
        Ok(_) => "ok"
        Err(.Busy {..}) => "busy"
        Err(_) => "error"
      }
      result_path.write(outcome)?
      wait_for_path(release_path, 30000)?
      if db.in_transaction() ?? false {
        let _ = db.rollback()
      }
    } else {
      fail f"unknown hold kind {hold_kind}"
    }
    db.close()?
    return Ok(())
  }
  fail f"unknown child mode {mode}"
}

proc main() {
  let child_flag = env.bool("LC_CHILD", false)?
  if child_flag {
    run_child()?
    return
  }
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?
  let sysname = system.uname()?.sysname
  assert sysname == "Darwin" or sysname == "Linux", f"unsupported platform {sysname}"
  let exe = applet.current_exe()?
  let script = path.absolute(process.script_path()?)? 
  let base_db = dir / "base.db"
  build_base_database(base_db)?
  let ranges = check_ranges_and_transitions(dir)?
  let trace = check_trace()?
  let random = check_random_agreement(dir)?
  let matrix = check_reference_matrix(exe, script, dir, base_db)?
  let two = check_two_connections(dir, base_db)?
  let unrelated = check_unrelated_descriptor(dir, base_db)?
  let busy = check_busy_timeout(exe, script, dir, base_db)?
  let hot = check_hot_journals(dir, base_db)?
  let persist = check_persist_journal(dir)?
  let model_hot = check_model_hot_journals()?
  let negative = negative_control()
  let total = merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(merge_stats(zero_stats(), ranges), trace), random), matrix), two), unrelated), busy), hot), persist), model_hot)
  assert negative.comparisons == 1 and negative.disagreements == 1, "negative control catches one wrong expectation"
  assert total.comparisons > 0, "reference made no comparisons"
  assert total.disagreements == 0, f"reference found {total.disagreements} disagreements"
  print f"platform={sysname}"
  print f"comparisons={total.comparisons} disagreements={total.disagreements} ranges={ranges.comparisons} trace={trace.comparisons} random={random.comparisons} matrix={matrix.comparisons} two={two.comparisons} unrelated={unrelated.comparisons} busy={busy.comparisons} hot={hot.comparisons} persist={persist.comparisons} model_hot={model_hot.comparisons} negative_controls={negative.comparisons}"
  print "lock reference ok"
}
