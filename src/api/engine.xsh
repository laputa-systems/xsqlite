##! Statement engine over one logical connection: SELECT, INSERT, UPDATE, DELETE and DDL dispatch, autocommit, explicit transactions and nested savepoints over retained snapshots, VACUUM INTO for file and memory connections, plain VACUUM compaction on file connections, with every other statement refused by name before any change. A statement that fails mid-way reports the connection it leaves behind (FAIL keeps partial changes, ROLLBACK rolls back the transaction) through step; execute drops that state.

use src.api.backup as backup
use src.api.pragma as pragma
use src.catalog.catalog
use src.catalog.change
use src.catalog.create
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.dml.conflict as dml_conflict
use src.rel.dml.foreign_key
use src.rel.dml.update_delete as dml_update_delete
use src.rel.expr as rel_expr
use src.rel.functions.scalar as scalar_fn
use src.rel.query.core as query
use src.storage.space

const READONLY_MESSAGE = "attempt to write a readonly database"

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc empty_execution(connection: conn.Connection) -> conn.Execution {
  let rows: List[List[value.Value]] = []
  conn.Execution(connection: connection, cursor: conn.Cursor(columns: [], rows: materialized_rows(rows)))
}

pure unsupported(feature: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: feature, message: "unsupported: " + feature)
}

proc vacuum_function(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  scalar_fn.call(name, args, facts)
}

proc vacuum_no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  let _ = select
  let _ = outer
  let _ = row_limit
  Err(unsupported("VACUUM INTO subquery"))
}

proc evaluate_vacuum_target(connection: conn.Connection, into: ast.Expr, parameters: List[value.Value]) -> Result[Path, failure.DbError] {
  let environment = relation.Env(scopes: [], rows: [], parameters: parameters, facts: relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: 0), limits: connection.limits)
  let operand = rel_expr.evaluate(into, environment, vacuum_function, vacuum_no_subquery)?
  backup.target_path(operand.value)
}

proc run_vacuum(connection: conn.Connection, vacuum: ast.Vacuum, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  if vacuum.schema != null {
    let schema_name = ascii_fold(vacuum.schema ?? "")
    if schema_name != "main" {
      return Err(failure.DbError.Unsupported(feature: "VACUUM schema", message: "unsupported: VACUUM schema " + schema_name))
    }
  }
  if vacuum.into != null {
    let into = vacuum.into ?? ast.Literal(value.SqlNull)
    let target = evaluate_vacuum_target(connection, into, parameters)?
    backup.vacuum_into(connection, target)?
    return Ok(empty_execution(connection))
  }
  let path_check: Path? = connection.snapshot.path
  if path_check == null {
    return Err(unsupported("VACUUM"))
  }
  if connection.state != transaction.AutoCommit {
    return Err(failure.DbError.Sql(message: "cannot VACUUM from within a transaction"))
  }
  let _ = write_check(connection)?
  let original_path = path_check
  let compacted = backup.compact_snapshot(connection.snapshot, connection.limits)?
  let original = connection.snapshot
  let next_snapshot = cpage.Snapshot(path: original_path, base: original.base, format: compacted.format, page_count: compacted.page_count, overlay: compacted.overlay, frames: {}, wal_path: original.wal_path)
  let loaded = catalog.load(next_snapshot, connection.limits)?
  var next = connection
  next.snapshot = next_snapshot
  next.schema = loaded
  Ok(empty_execution(next))
}

## Opens an in-memory database with an empty schema for the given open mode.
export proc open_memory(mode: conn.OpenMode, limits: transaction.Limits) -> Result[conn.Connection, failure.DbError] {
  let snapshot = space.new_database(4096)?
  let loaded = catalog.load(snapshot, limits)?
  Ok(conn.Connection(mode: mode, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits, foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: ""))
}

pure write_check(connection: conn.Connection) -> Result[Unit, failure.DbError] {
  if connection.mode == conn.OpenReadOnly or pragma.decode(connection.pragmas).query_only {
    return Err(failure.DbError.ReadOnly(message: READONLY_MESSAGE))
  }
  Ok(())
}

pure write_refused(connection: conn.Connection, error: failure.DbError, is_dml: Bool) -> StatementFailure {
  var next = connection
  if is_dml {
    next.changes = 0
  }
  StatementFailure.Failed(connection: next, cause: error)
}

pure upgrade_state(connection: conn.Connection) -> conn.Connection {
  var next = connection
  if next.state == transaction.ReadTransaction {
    next.state = transaction.WriteTransaction
  }
  next
}

pure with_written(connection: conn.Connection, snapshot: cpage.Snapshot, loaded: schema.Schema) -> conn.Connection {
  var next = connection
  next.snapshot = snapshot
  next.schema = loaded
  upgrade_state(next)
}

proc created_execution(connection: conn.Connection, parsed: ast.Parsed) -> Result[conn.Execution, failure.DbError] {
  let _ = write_check(connection)?
  let created = create.create(connection.snapshot, parsed, connection.limits)?
  Ok(empty_execution(with_written(connection, created.snapshot, created.schema)))
}

proc changed_execution(connection: conn.Connection, parsed: ast.Parsed) -> Result[conn.Execution, failure.DbError] {
  let _ = write_check(connection)?
  let changed = change.change(connection.snapshot, parsed, connection.limits)?
  Ok(empty_execution(with_written(connection, changed.snapshot, changed.schema)))
}

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  var index = 0
  while index < text.byte_len() {
    var byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 { byte += 32 }
    codes += [byte]
    index += 1
  }
  let packed = bytes.from_ints(codes) ?? b""
  packed.utf8() ?? text
}

pure find_savepoint(frames: List[conn.SavepointFrame], name: Str) -> Int? {
  var index = frames.len()
  while index > 0 {
    index -= 1
    if !frames[index].base and ascii_fold(frames[index].name) == ascii_fold(name) {
      let found: Int? = index
      return found
    }
  }
  null
}

pure delete_failure_connection(connection: conn.Connection, error: failure.DbError) -> conn.Connection {
  match error {
    failure.DbError.Constraint {..} => {
      var next = connection
      next.changes = 0
      next
    },
    else => connection,
  }
}

proc dispatch(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  match parsed.statement {
    ast.Query(select) => {
      let cursor = query.run_select(connection, select, parameters)?
      Ok(conn.Execution(connection: connection, cursor: cursor))
    },
    ast.MakeTable(_) => created_execution(connection, parsed),
    ast.MakeIndex(_) => created_execution(connection, parsed),
    ast.MakeView(_) => created_execution(connection, parsed),
    ast.MakeTrigger(_) => created_execution(connection, parsed),
    ast.MakeVirtual(_) => created_execution(connection, parsed),
    ast.Drop(_) => changed_execution(connection, parsed),
    ast.Alter(_) => changed_execution(connection, parsed),
    ast.Begin(_) => {
      if connection.state != transaction.AutoCommit {
        return Err(failure.DbError.Sql(message: "cannot start a transaction within a transaction"))
      }
      let frame = conn.SavepointFrame(name: "", base: true, snapshot: connection.snapshot, schema: connection.schema)
      var next = connection
      next.state = transaction.ReadTransaction
      next.savepoints = [frame]
      Ok(empty_execution(next))
    },
    ast.Commit => {
      if connection.state == transaction.AutoCommit {
        return Err(failure.DbError.Sql(message: "cannot commit - no transaction is active"))
      }
      if connection.foreign_keys and connection.savepoints.len() > 0 {
        let base = connection.savepoints[0]
        let cat = catalog.load_catalog(connection.snapshot, connection.limits)?
        foreign_key.check_commit(base.snapshot, connection.snapshot, cat, connection.limits, false)?
      }
      var next = connection
      next.state = transaction.AutoCommit
      next.savepoints = []
      Ok(empty_execution(next))
    },
    ast.RollbackAll => {
      if connection.state == transaction.AutoCommit {
        return Err(failure.DbError.Sql(message: "cannot rollback - no transaction is active"))
      }
      if connection.savepoints.len() == 0 {
        return Err(failure.DbError.Misuse(message: "transaction has no base snapshot"))
      }
      let base = connection.savepoints[0]
      var next = connection
      next.snapshot = base.snapshot
      next.schema = base.schema
      next.state = transaction.AutoCommit
      next.savepoints = []
      Ok(empty_execution(next))
    },
    ast.RollbackTo(name) => {
      let found = find_savepoint(connection.savepoints, name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such savepoint: " + name))
      }
      let index = found ?? 0
      let frame = connection.savepoints[index]
      var next = connection
      next.snapshot = frame.snapshot
      next.schema = frame.schema
      next.savepoints = connection.savepoints[..index + 1]
      if next.state == transaction.AutoCommit {
        next.state = transaction.ReadTransaction
      }
      Ok(empty_execution(next))
    },
    ast.Savepoint(name) => {
      let frame = conn.SavepointFrame(name: name, base: false, snapshot: connection.snapshot, schema: connection.schema)
      var frames = connection.savepoints
      frames += [frame]
      var next = connection
      next.savepoints = frames
      if next.state == transaction.AutoCommit {
        next.state = transaction.ReadTransaction
      }
      Ok(empty_execution(next))
    },
    ast.Release(name) => {
      let found = find_savepoint(connection.savepoints, name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such savepoint: " + name))
      }
      let index = found ?? 0
      let remaining = connection.savepoints[..index]
      if remaining.len() == 0 and connection.foreign_keys {
        let base = connection.savepoints[0]
        let cat = catalog.load_catalog(connection.snapshot, connection.limits)?
        foreign_key.check_commit(base.snapshot, connection.snapshot, cat, connection.limits, false)?
      }
      var next = connection
      next.savepoints = remaining
      if next.savepoints.len() == 0 {
        next.state = transaction.AutoCommit
      }
      Ok(empty_execution(next))
    },
    ast.InsertRows(_) => Err(unsupported("INSERT")),
    ast.UpdateRows(_) => Err(unsupported("UPDATE")),
    ast.DeleteRows(_) => Err(unsupported("DELETE")),
    ast.RunPragma(item) => {
      let current = pragma.State(connection: connection, settings: pragma.decode(connection.pragmas))
      let run_value = pragma.execute(current, item)?
      var next = run_value.state.connection
      next.pragmas = pragma.encode(run_value.state.settings)
      Ok(conn.Execution(connection: next, cursor: run_value.cursor))
    },
    ast.RunVacuum(vacuum) => run_vacuum(connection, vacuum, parameters)
  }
}

## A failed statement: the connection it leaves behind (FAIL keeps partial changes, ROLLBACK rolls the transaction back) and the error it reports.
export error StatementFailure = Failed(connection: conn.Connection, cause: failure.DbError)

pure conflict_outcome(result: Result[conn.Execution, dml_conflict.DmlFailure], connection: conn.Connection) -> Result[conn.Execution, StatementFailure] {
  match result {
    Ok(execution) => Ok(conn.Execution(connection: upgrade_state(execution.connection), cursor: execution.cursor)),
    Err(failure_value) => match failure_value {
      dml_conflict.DmlFailure.Failed {connection: next, cause} => Err(StatementFailure.Failed(connection: next, cause: cause))
    }
  }
}

## Runs one parsed statement and reports the connection state even when it fails mid-way.
export proc step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, StatementFailure] {
  match parsed.statement {
    ast.InsertRows(stmt) => {
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => conflict_outcome(dml_conflict.run_insert(connection, stmt, parameters), connection)
      }
    },
    ast.UpdateRows(stmt) => {
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => conflict_outcome(dml_conflict.run_update(connection, stmt, parameters), connection)
      }
    },
    ast.DeleteRows(stmt) => {
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => match dml_update_delete.run_delete(connection, stmt, parameters) {
          Ok(execution) => Ok(conn.Execution(connection: upgrade_state(execution.connection), cursor: execution.cursor)),
          Err(error) => Err(StatementFailure.Failed(connection: delete_failure_connection(connection, error), cause: error))
        }
      }
    },
    else => match dispatch(connection, parsed, parameters) {
      Ok(execution) => Ok(execution),
      Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error))
    }
  }
}

## Runs one parsed statement on a connection and returns the next connection and its cursor. A failed statement returns an error and leaves the caller's connection and snapshot as they were; use step to see the state a failed statement leaves behind.
export proc execute(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  match step(connection, parsed, parameters) {
    Ok(execution) => Ok(execution),
    Err(failed) => match failed {
      StatementFailure.Failed {connection: _, cause: cause} => Err(cause)
    }
  }
}
