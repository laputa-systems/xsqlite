##! SQLite rollback-journal lock protocol on the database file's lock bytes: SHARED, RESERVED, PENDING and EXCLUSIVE levels over the pending byte, reserved byte and shared range, upgrades, downgrades, busy retry and hot-journal checks. Every lock operation acts on the given open handle through the fault-model operation interface.

use src.contracts.failure
use src.contracts.transaction
use src.io.model as model

## Byte offset of SQLite's PENDING lock byte.
export const PENDING_BYTE = 1073741824
## Byte offset of SQLite's RESERVED lock byte, immediately after PENDING_BYTE.
export const RESERVED_BYTE = 1073741825
## Byte offset of the first byte of SQLite's SHARED lock range.
export const SHARED_FIRST = 1073741826
## Size in bytes of SQLite's SHARED lock range.
export const SHARED_SIZE = 510

## One connection's lock protocol state on an open database handle. level is the last lock level this state acquired; the descriptor holds the byte-range locks.
export type State = {store: model.Store, handle: model.Handle, level: transaction.LockLevel}

## The state after one lock or unlock request and its outcome.
export type LockCall = {state: State, result: Result[Unit, failure.DbError]}

## Classification of a rollback journal beside the database. Absent means no journal file; Cold covers a zeroed first byte, a journal protected by another connection's RESERVED lock, or a leftover journal beside a zero-length read-only database; Hot means recovery is required.
export enum JournalStatus { Absent, Cold, Hot }

## The state after a hot-journal check and the journal classification.
export type HotCall = {state: State, result: Result[JournalStatus, failure.DbError]}

## The state after a reserved-lock check and whether a RESERVED lock is held.
export type ReservedCall = {state: State, result: Result[Bool, failure.DbError]}

type Closed = {state: State, result: Result[Unit, failure.DbError]}

pure level_rank(level: transaction.LockLevel) -> Int {
  match level {
    transaction.Unlocked => 0
    transaction.Shared => 1
    transaction.Reserved => 2
    transaction.Pending => 3
    transaction.Exclusive => 4
  }
}

pure map_error(operation: Str, error: model.IoError) -> failure.DbError {
  match error {
    model.IoError.WouldBlock {..} => failure.DbError.Busy(message: "database is locked")
    model.IoError.Full {message, ..} => failure.DbError.Full(message: message)
    model.IoError.Closed {message, ..} => failure.DbError.Misuse(message: message)
    model.IoError.ReadOnly {message, ..} => failure.DbError.ReadOnly(message: message)
    model.IoError.NotFound {message, ..} => failure.DbError.CantOpen(message: message)
    model.IoError.Exists {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Invalid {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Device {message, ..} => failure.DbError.Io(operation: operation, message: message)
    model.IoError.Unsupported {message, ..} => failure.DbError.Unsupported(feature: "file lock operations", message: message)
    model.IoError.Crashed {message, ..} => failure.DbError.Io(operation: operation, message: message)
  }
}

pure with_store(state: State, store: model.Store) -> State {
  State(store: store, handle: state.handle, level: state.level)
}

pure with_level(state: State, level: transaction.LockLevel) -> State {
  State(store: state.store, handle: state.handle, level: level)
}

proc lock_range(ops: model.Ops, state: State, offset: Int, length: Int, mode: model.RangeMode, operation: Str) -> LockCall {
  let call = ops.lock(state.store, state.handle, offset, length, mode)
  let next = with_store(state, call.store)
  match call.result {
    Ok(_) => LockCall(state: next, result: Ok(()))
    Err(error) => LockCall(state: next, result: Err(map_error(operation, error)))
  }
}

proc upgrade_pending(ops: model.Ops, state: State) -> LockCall {
  let pending = ops.lock(state.store, state.handle, PENDING_BYTE, 1, model.RangeExclusive)
  var current = with_store(state, pending.store)
  match pending.result {
    Ok(_) => {}
    Err(error) => return LockCall(state: current, result: Err(map_error("lock pending byte", error)))
  }
  let pending_state = with_level(current, transaction.Pending)
  return lock_range(ops, pending_state, SHARED_FIRST, SHARED_SIZE, model.RangeExclusive, "lock exclusive")
}

proc acquire_shared(ops: model.Ops, state: State) -> LockCall {
  let pending = ops.lock(state.store, state.handle, PENDING_BYTE, 1, model.RangeShared)
  var current = with_store(state, pending.store)
  match pending.result {
    Ok(_) => {}
    Err(error) => return LockCall(state: current, result: Err(map_error("lock pending byte", error)))
  }
  let shared = ops.lock(current.store, current.handle, SHARED_FIRST, SHARED_SIZE, model.RangeShared)
  current = with_store(current, shared.store)
  let released = ops.lock(current.store, current.handle, PENDING_BYTE, 1, model.RangeUnlocked)
  current = with_store(current, released.store)
  match shared.result {
    Ok(_) => match released.result {
      Ok(_) => LockCall(state: with_level(current, transaction.Shared), result: Ok(()))
      Err(error) => LockCall(state: current, result: Err(map_error("unlock pending byte", error)))
    }
    Err(error) => LockCall(state: current, result: Err(map_error("lock shared range", error)))
  }
}

## Acquires target, which must be Shared, Reserved or Exclusive, from the current lock level. Already-held levels are a no-op. Shared takes a temporary shared lock on the pending byte, then the shared range, then releases the pending byte. Reserved takes the reserved byte. Exclusive from Shared takes the shared range directly; from Reserved it takes the pending byte first and stays Pending when that upgrade is busy; from Pending it retries the shared range. Conflicts return Busy with the state that the protocol reached.
export proc lock(ops: model.Ops, state: State, target: transaction.LockLevel) -> LockCall {
  if target == transaction.Unlocked or target == transaction.Pending {
    return LockCall(state: state, result: Err(failure.DbError.Misuse(message: "lock target must be Shared, Reserved or Exclusive")))
  }
  if state.level == transaction.Unlocked and target != transaction.Shared {
    return LockCall(state: state, result: Err(failure.DbError.Misuse(message: "lock above Shared requires a SHARED lock first")))
  }
  if level_rank(state.level) >= level_rank(target) {
    return LockCall(state: state, result: Ok(()))
  }
  match state.level {
    transaction.Unlocked => acquire_shared(ops, state)
    transaction.Shared => if target == transaction.Reserved {
      let call = ops.lock(state.store, state.handle, RESERVED_BYTE, 1, model.RangeExclusive)
      let next = with_store(state, call.store)
      match call.result {
        Ok(_) => LockCall(state: with_level(next, transaction.Reserved), result: Ok(()))
        Err(error) => LockCall(state: next, result: Err(map_error("lock reserved byte", error)))
      }
    } else {
      let direct = lock_range(ops, state, SHARED_FIRST, SHARED_SIZE, model.RangeExclusive, "lock exclusive")
      match direct.result {
        Ok(_) => LockCall(state: with_level(direct.state, transaction.Exclusive), result: Ok(()))
        Err(_) => direct
      }
    }
    transaction.Reserved => {
      let upgraded = upgrade_pending(ops, state)
      match upgraded.result {
        Ok(_) => LockCall(state: with_level(upgraded.state, transaction.Exclusive), result: Ok(()))
        Err(_) => upgraded
      }
    }
    transaction.Pending => {
      let resolved = lock_range(ops, state, SHARED_FIRST, SHARED_SIZE, model.RangeExclusive, "lock exclusive")
      match resolved.result {
        Ok(_) => LockCall(state: with_level(resolved.state, transaction.Exclusive), result: Ok(()))
        Err(_) => resolved
      }
    }
    transaction.Exclusive => LockCall(state: state, result: Ok(()))
  }
}

## Lowers the lock level to Shared or Unlocked. Unlocked releases every byte-range lock on the handle in one operation. Shared keeps the shared range read-locked and releases the pending and reserved bytes; from Exclusive it first downgrades the shared range to a shared lock. Lowering to a level already held or below is a no-op.
export proc unlock(ops: model.Ops, state: State, target: transaction.LockLevel) -> LockCall {
  if target != transaction.Unlocked and target != transaction.Shared {
    return LockCall(state: state, result: Err(failure.DbError.Misuse(message: "unlock target must be Shared or Unlocked")))
  }
  if level_rank(state.level) <= level_rank(target) {
    return LockCall(state: state, result: Ok(()))
  }
  if target == transaction.Unlocked {
    let call = ops.lock(state.store, state.handle, 0, 0, model.RangeUnlocked)
    let next = with_store(state, call.store)
    match call.result {
      Ok(_) => LockCall(state: with_level(next, transaction.Unlocked), result: Ok(()))
      Err(error) => LockCall(state: next, result: Err(map_error("unlock database", error)))
    }
  } else {
    let downgraded = ops.lock(state.store, state.handle, SHARED_FIRST, SHARED_SIZE, model.RangeShared)
    var current = with_store(state, downgraded.store)
    match downgraded.result {
      Ok(_) => {}
      Err(error) => return LockCall(state: current, result: Err(map_error("downgrade shared range", error)))
    }
    let released = ops.lock(current.store, current.handle, PENDING_BYTE, 2, model.RangeUnlocked)
    current = with_store(current, released.store)
    match released.result {
      Ok(_) => LockCall(state: with_level(current, transaction.Shared), result: Ok(()))
      Err(error) => LockCall(state: current, result: Err(map_error("release pending and reserved bytes", error)))
    }
  }
}

## Retries lock target while it reports Busy until timeout_ms milliseconds have elapsed. A zero timeout makes one attempt. Negative timeouts fail with Misuse before any lock call. Busy sleeps use SQLite's busy-handler delays, capped by the remaining timeout.
export proc lock_with_timeout(ops: model.Ops, state: State, target: transaction.LockLevel, timeout_ms: Int) -> LockCall {
  if timeout_ms < 0 {
    return LockCall(state: state, result: Err(failure.DbError.Misuse(message: "busy timeout must not be negative")))
  }
  let started = time.monotonic()
  var start = 0
  match started {
    Ok(value) => { start = value }
    Err(error) => return LockCall(state: state, result: Err(failure.DbError.Io(operation: "busy clock", message: error.message)))
  }
  var current = state
  var attempt = 0
  var finished = false
  var outcome = LockCall(state: state, result: Ok(()))
  while !finished {
    let call = lock(ops, current, target)
    current = call.state
    match call.result {
      Ok(_) => {
        outcome = LockCall(state: current, result: Ok(()))
        finished = true
      }
      Err(failure.DbError.Busy {..}) => {
        let now_call = time.monotonic()
        match now_call {
          Ok(now) => {
            let elapsed_ms = (now - start) / 1000000
            if elapsed_ms >= timeout_ms {
              outcome = LockCall(state: current, result: call.result)
              finished = true
            } else {
              let remaining = timeout_ms - elapsed_ms
              let wanted = busy_delay(attempt)
              let sleep_ms = if wanted < remaining { wanted } else { remaining }
              match time.sleep(time.millis(sleep_ms)) {
                Ok(_) => attempt += 1
                Err(error) => {
                  outcome = LockCall(state: current, result: Err(failure.DbError.Io(operation: "busy sleep", message: error.message)))
                  finished = true
                }
              }
            }
          }
          Err(error) => {
            outcome = LockCall(state: current, result: Err(failure.DbError.Io(operation: "busy clock", message: error.message)))
            finished = true
          }
        }
      }
      Err(_) => {
        outcome = LockCall(state: current, result: call.result)
        finished = true
      }
    }
  }
  outcome
}

pure busy_delay(attempt: Int) -> Int {
  match attempt {
    0 => 1
    1 => 2
    2 => 5
    3 => 10
    4 => 15
    5 => 20
    6 => 25
    7 => 25
    8 => 25
    9 => 50
    10 => 50
    11 => 100
    else => 100
  }
}

## Reports whether a RESERVED lock is held on the database handle by this state or another connection. A state holding Reserved, Pending or Exclusive reports true; otherwise the reserved byte is probed without taking a lock.
export proc check_reserved_lock(ops: model.Ops, state: State) -> ReservedCall {
  if level_rank(state.level) > level_rank(transaction.Shared) {
    return ReservedCall(state: state, result: Ok(true))
  }
  let call = ops.blocked(state.store, state.handle, RESERVED_BYTE, 1, model.RangeExclusive)
  let next = with_store(state, call.store)
  match call.result {
    Ok(blocked) => ReservedCall(state: next, result: Ok(blocked))
    Err(error) => ReservedCall(state: next, result: Err(map_error("check reserved lock", error)))
  }
}

proc close_journal(ops: model.Ops, state: State, handle: model.Handle) -> Closed {
  let call = ops.close(state.store, handle)
  let next = with_store(state, call.store)
  match call.result {
    Ok(_) => Closed(state: next, result: Ok(()))
    Err(error) => Closed(state: next, result: Err(map_error("close journal", error)))
  }
}

proc close_after_error(ops: model.Ops, state: State, handle: model.Handle, primary: failure.DbError) -> HotCall {
  let closed = close_journal(ops, state, handle)
  match closed.result {
    Ok(_) => HotCall(state: closed.state, result: Err(primary))
    Err(error) => HotCall(state: closed.state, result: Err(error))
  }
}

proc classify_after_read(ops: model.Ops, state_in: State, handle: model.Handle, read_call: model.OpCall[Bytes], read_only: Bool) -> HotCall {
  let closed = close_journal(ops, state_in, handle)
  match read_call.result {
    Err(error) => {
      let primary = map_error("read journal", error)
      match closed.result {
        Ok(_) => HotCall(state: closed.state, result: Err(primary))
        Err(close_error) => HotCall(state: closed.state, result: Err(close_error))
      }
    }
    Ok(data) => match closed.result {
      Err(close_error) => HotCall(state: closed.state, result: Err(close_error))
      Ok(_) => {
        let first = if data.len() > 0 { data.byte_at(0) ?? 0 } else { 0 }
        if first == 0 {
          HotCall(state: closed.state, result: Ok(Cold))
        } else if read_only {
          HotCall(state: closed.state, result: Err(failure.DbError.ReadOnly(message: "attempt to write a readonly database")))
        } else {
          HotCall(state: closed.state, result: Ok(Hot))
        }
      }
    }
  }
}

proc check_open_journal(ops: model.Ops, state_in: State, handle: model.Handle, journal: Path, read_only: Bool) -> HotCall {
  let reserved = check_reserved_lock(ops, state_in)
  var current = reserved.state
  match reserved.result {
    Err(error) => return close_after_error(ops, current, handle, error)
    Ok(has_reserved) => if has_reserved {
      let closed = close_journal(ops, current, handle)
      match closed.result {
        Ok(_) => return HotCall(state: closed.state, result: Ok(Cold))
        Err(error) => return HotCall(state: closed.state, result: Err(error))
      }
    }
  }
  let size_call = ops.size(current.store, current.handle)
  current = with_store(current, size_call.store)
  var db_size = 0
  match size_call.result {
    Ok(value) => { db_size = value }
    Err(error) => return close_after_error(ops, current, handle, map_error("size database", error))
  }
  if db_size != 0 {
    let read_call = ops.read(current.store, handle, 0, 1)
    let read_state = with_store(current, read_call.store)
    let observed = model.OpCall(store: read_state.store, result: read_call.result)
    return classify_after_read(ops, read_state, handle, observed, read_only)
  }
  let closed = close_journal(ops, current, handle)
  current = closed.state
  match closed.result {
    Err(error) => return HotCall(state: current, result: Err(error))
    Ok(_) => {}
  }
  if read_only {
    return HotCall(state: current, result: Ok(Cold))
  }
  let acquired = lock(ops, current, transaction.Reserved)
  current = acquired.state
  match acquired.result {
    Ok(_) => {}
    Err(failure.DbError.Busy {..}) => return HotCall(state: current, result: Ok(Cold))
    Err(error) => return HotCall(state: current, result: Err(error))
  }
  let unlinked = ops.unlink(current.store, journal)
  current = with_store(current, unlinked.store)
  var classification: JournalStatus = Cold
  if unlinked.result is Ok(_) {
    classification = Absent
  }
  let downgraded = unlock(ops, current, transaction.Shared)
  match downgraded.result {
    Ok(_) => HotCall(state: downgraded.state, result: Ok(classification))
    Err(error) => HotCall(state: downgraded.state, result: Err(error))
  }
}

## Checks whether journal requires rollback recovery while the database handle holds a SHARED lock. Absent means the journal is absent. A journal with a nonzero first byte is Hot when no RESERVED lock is held and Cold when another connection holds one. A zero first byte is Cold. A leftover journal beside a zero-length database is deleted under a temporary RESERVED lock and reported as Absent, or as Cold when the deletion does not happen. A hot journal with read_only set fails with ReadOnly and leaves the file untouched. The database lock level stays Shared when no error occurs.
export proc check_hot_journal(ops: model.Ops, state: State, journal: Path, read_only: Bool) -> HotCall {
  if state.level != transaction.Shared {
    return HotCall(state: state, result: Err(failure.DbError.Misuse(message: "hot journal check requires a SHARED lock")))
  }
  let opened = ops.open(state.store, journal, model.OpenOptions(writable: false))
  let current = with_store(state, opened.store)
  match opened.result {
    Ok(handle) => check_open_journal(ops, current, handle, journal, read_only)
    Err(error) => match error {
      model.IoError.NotFound {..} => HotCall(state: current, result: Ok(Absent))
      model.IoError.Invalid {..} => HotCall(state: current, result: Ok(Hot))
      model.IoError.ReadOnly {..} => HotCall(state: current, result: Ok(Hot))
      else => HotCall(state: current, result: Err(map_error("open journal", error)))
    }
  }
}
