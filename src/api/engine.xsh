##! Statement engine over one logical connection: SELECT, INSERT, UPDATE, DELETE, DDL, ANALYZE and REINDEX dispatch, SQL load_extension() calls refused with SQLite's not authorized error, autocommit, explicit transactions and nested savepoints over retained snapshots, temporary views held in a connection-local temp database that savepoints and rollback restore, VACUUM INTO for file and memory connections, plain VACUUM compaction on file connections, with every other statement refused by name before any change. A statement that fails mid-way reports the connection it leaves behind (FAIL keeps partial changes, ROLLBACK rolls back the transaction) through step; execute drops that state.

use src.api.backup as backup
use src.api.pragma as pragma
use src.api.schema_route as schema_route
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
use src.rel.row_expr as row_expr
use src.storage.space
use src.storage.stat
use src.storage.tree.index_write
use time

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

proc vacuum_function(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  match scalar_fn.call(name, args, facts)? {
    null => Ok(null),
    found => {
      let operand: relation.Operand? = relation.Operand(value: found ?? value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
      Ok(operand)
    },
  }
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

## Opens an in-memory database with an empty schema for the given open mode and durability profile. Loadable extensions are always refused: ExtensionEnabled fails closed with SQLite's not authorized refusal before the database is created.
export proc open_memory(mode: conn.OpenMode, limits: transaction.Limits, profile: conn.DurabilityProfile = conn.Durable, extensions: conn.ExtensionLoading = conn.ExtensionDisabled) -> Result[conn.Connection, failure.DbError] {
  if extensions == conn.ExtensionEnabled {
    return Err(failure.DbError.Unsupported(feature: "load_extension", message: "not authorized"))
  }
  let snapshot = space.new_database(4096)?
  let loaded = catalog.load(snapshot, limits)?
  Ok(conn.Connection(mode: mode, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits, foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: pragma.encode(pragma.defaults(profile)), attached: []))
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

proc created_select_execution(connection: conn.Connection, parsed: ast.Parsed, stmt: ast.CreateTable, select: ast.Select, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  let _ = write_check(connection)?
  let skip = create.create_table_as_precheck(connection.snapshot, stmt, connection.limits)?
  if skip {
    return Ok(empty_execution(upgrade_state(connection)))
  }
  let result_columns = query.create_select_columns(connection, select, parameters)?
  var table_columns: List[create.TableColumn] = []
  for item in result_columns {
    table_columns += [create.TableColumn(name: item.name, affinity: item.affinity)]
  }
  let cursor = query.run_select(connection, select, parameters)?
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in cursor.rows {
      rows += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => {},
    Err(error) => { return Err(storage_failure(error)) },
  }
  let created = create.create_table_as(connection.snapshot, parsed, stmt, table_columns, rows, connection.limits)?
  Ok(empty_execution(with_written(connection, created.snapshot, created.schema)))
}

proc changed_execution(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  let _ = write_check(connection)?
  let facts = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: time.now())
  let changed = change.change_checked(connection.snapshot, parsed, connection.limits, connection.foreign_keys, facts, parameters, connection.state != transaction.AutoCommit)?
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

pure le_chain(first: failure.DbError?, second: failure.DbError?) -> failure.DbError? {
  if first != null { return first }
  second
}

pure le_exprs(items: List[ast.Expr]) -> failure.DbError? {
  var found: failure.DbError? = null
  var index = 0
  while index < items.len() and found == null {
    found = le_expr(items[index])
    index += 1
  }
  found
}

pure le_outputs(items: List[ast.OutputColumn]) -> failure.DbError? {
  var found: failure.DbError? = null
  var index = 0
  while index < items.len() and found == null {
    match items[index] {
      ast.Output(item) => { found = le_expr(item.expr) },
      else => {}
    }
    index += 1
  }
  found
}

pure le_orders(items: List[ast.OrderTerm]) -> failure.DbError? {
  var found: failure.DbError? = null
  var index = 0
  while index < items.len() and found == null {
    found = le_expr(items[index].expr)
    index += 1
  }
  found
}

pure le_frame_bound(bound: ast.FrameBound) -> failure.DbError? {
  match bound {
    ast.Preceding(inner) => le_expr(inner),
    ast.Following(inner) => le_expr(inner),
    else => null,
  }
}

pure le_window_spec(spec: ast.WindowSpec) -> failure.DbError? {
  var found = le_exprs(spec.partition_by)
  found = le_chain(found, le_orders(spec.order_by))
  if found == null and spec.frame != null {
    let frame = spec.frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
    found = le_chain(le_frame_bound(frame.start), le_frame_bound(frame.end))
  }
  found
}

pure le_window_ref(reference: ast.WindowRef?) -> failure.DbError? {
  if reference == null { return null }
  match reference ?? ast.WindowName("") {
    ast.WindowInline(spec) => le_window_spec(spec),
    ast.WindowName(_name) => null,
  }
}

pure le_function_call(call: ast.FunctionCall) -> failure.DbError? {
  if ascii_fold(call.name) == "load_extension" {
    if call.args.len() == 1 or call.args.len() == 2 {
      return failure.DbError.Unsupported(feature: "load_extension", message: "not authorized")
    }
    return failure.DbError.Sql(message: "wrong number of arguments to function load_extension()")
  }
  var found = le_exprs(call.args)
  found = le_chain(found, le_orders(call.order_by))
  if found == null and call.filter != null {
    found = le_expr(call.filter ?? ast.Literal(value.SqlNull))
  }
  le_chain(found, le_window_ref(call.over))
}

pure le_source(source: ast.Source) -> failure.DbError? {
  match source {
    ast.FromTable(_table) => null,
    ast.FromSelect(item) => le_select(item.select),
    ast.FromFunction(item) => le_exprs(item.args),
    ast.FromJoin(join) => {
      var found = le_chain(le_source(join.left), le_source(join.right))
      if found == null and join.on != null {
        found = le_expr(join.on ?? ast.Literal(value.SqlNull))
      }
      found
    },
  }
}

pure le_select_body(body: ast.SelectBody) -> failure.DbError? {
  match body {
    ast.Core(core) => {
      var found = le_outputs(core.columns)
      if found == null and core.source != null {
        found = le_source(core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)))
      }
      found = le_chain(found, le_exprs(core.group_by))
      if found == null and core.filter != null {
        found = le_expr(core.filter ?? ast.Literal(value.SqlNull))
      }
      if found == null and core.having != null {
        found = le_expr(core.having ?? ast.Literal(value.SqlNull))
      }
      if found == null {
        for window in core.windows {
          if found == null {
            found = le_window_spec(window.spec)
          }
        }
      }
      found
    },
    ast.Values(rows) => {
      var found: failure.DbError? = null
      for row in rows {
        if found == null { found = le_exprs(row) }
      }
      found
    },
    ast.Compound(_op, left, right) => le_chain(le_select_body(left), le_select_body(right)),
  }
}

pure le_with_clause(clause: ast.WithClause?) -> failure.DbError? {
  if clause == null { return null }
  let actual = clause ?? ast.WithClause(recursive: false, tables: [])
  var found: failure.DbError? = null
  for cte in actual.tables {
    if found == null {
      match cte.body {
        ast.CteSelect(inner) => { found = le_select(inner) },
      }
    }
  }
  found
}

pure le_select(select: ast.Select) -> failure.DbError? {
  var found = le_chain(le_with_clause(select.with_clause), le_select_body(select.body))
  found = le_chain(found, le_orders(select.order_by))
  if found == null and select.limit != null {
    found = le_expr(select.limit ?? ast.Literal(value.SqlNull))
  }
  if found == null and select.offset != null {
    found = le_expr(select.offset ?? ast.Literal(value.SqlNull))
  }
  found
}

pure le_expr(expr: ast.Expr) -> failure.DbError? {
  match expr {
    ast.Literal(_item) => null,
    ast.Boolean(_flag) => null,
    ast.Parameter(_index) => null,
    ast.Column(_reference) => null,
    ast.Unary(_op, inner) => le_expr(inner),
    ast.Binary(_op, left, right) => le_chain(le_expr(left), le_expr(right)),
    ast.Pattern(test) => {
      var found = le_chain(le_expr(test.subject), le_expr(test.pattern))
      if found == null and test.escape != null {
        found = le_expr(test.escape ?? ast.Literal(value.SqlNull))
      }
      found
    },
    ast.Between(range) => le_chain(le_expr(range.subject), le_chain(le_expr(range.low), le_expr(range.high))),
    ast.In(test) => {
      let subject = le_expr(test.subject)
      if subject != null { return subject }
      match test.source {
        ast.InList(items) => le_exprs(items),
        ast.InSelect(inner) => le_select(inner),
        ast.InTable(_table) => null,
      }
    },
    ast.Collate(inner, _name) => le_expr(inner),
    ast.Cast(inner, _name) => le_expr(inner),
    ast.Case(node) => {
      var found: failure.DbError? = null
      if node.subject != null { found = le_expr(node.subject ?? ast.Literal(value.SqlNull)) }
      for arm in node.arms {
        if found == null { found = le_chain(le_expr(arm.condition), le_expr(arm.result)) }
      }
      if found == null and node.otherwise != null {
        found = le_expr(node.otherwise ?? ast.Literal(value.SqlNull))
      }
      found
    },
    ast.Function(call) => le_function_call(call),
    ast.Exists(inner) => le_select(inner),
    ast.Scalar(inner) => le_select(inner),
    ast.RowValue(items) => le_exprs(items),
    ast.Raise(_action, message) => {
      if message != null { le_expr(message ?? ast.Literal(value.SqlNull)) } else { null }
    },
  }
}

pure le_indexed_columns(columns: List[ast.IndexedColumn]) -> failure.DbError? {
  var found: failure.DbError? = null
  for column in columns {
    if found == null { found = le_expr(column.expr) }
  }
  found
}

pure le_column_def(column: ast.ColumnDef) -> failure.DbError? {
  var found: failure.DbError? = null
  if column.default_value != null {
    found = le_expr(column.default_value ?? ast.Literal(value.SqlNull))
  }
  for check in column.checks {
    if found == null { found = le_expr(check.expr) }
  }
  if found == null and column.generated != null {
    let generated = column.generated ?? ast.Generated(expr: ast.Literal(value.SqlNull), stored: false)
    found = le_expr(generated.expr)
  }
  found
}

pure le_column_defs(columns: List[ast.ColumnDef]) -> failure.DbError? {
  var found: failure.DbError? = null
  for column in columns {
    if found == null { found = le_column_def(column) }
  }
  found
}

pure le_table_body(body: ast.TableBody) -> failure.DbError? {
  var found = le_column_defs(body.columns)
  for key in body.keys {
    if found == null { found = le_indexed_columns(key.columns) }
  }
  for check in body.checks {
    if found == null { found = le_expr(check.expr) }
  }
  found
}

pure le_statement_list(statements: List[ast.Statement]) -> failure.DbError? {
  var found: failure.DbError? = null
  for statement in statements {
    if found == null { found = le_statement(statement) }
  }
  found
}

pure le_statement(statement: ast.Statement) -> failure.DbError? {
  match statement {
    ast.Query(select) => le_select(select),
    ast.InsertRows(insert) => {
      var found = le_with_clause(insert.with_clause)
      match insert.source {
        ast.InsertSelect(select) => { found = le_chain(found, le_select(select)) },
        ast.InsertDefaults => {},
      }
      for upsert in insert.upserts {
        if found == null {
          found = le_indexed_columns(upsert.target)
        }
        if found == null and upsert.target_filter != null {
          found = le_expr(upsert.target_filter ?? ast.Literal(value.SqlNull))
        }
        if found == null and upsert.filter != null {
          found = le_expr(upsert.filter ?? ast.Literal(value.SqlNull))
        }
        if upsert.assignments != null and found == null {
          let assignments = upsert.assignments ?? []
          for assignment in assignments {
            if found == null { found = le_expr(assignment.expr) }
          }
        }
      }
      le_chain(found, le_outputs(insert.returning))
    },
    ast.UpdateRows(update) => {
      var found = le_with_clause(update.with_clause)
      for assignment in update.assignments {
        if found == null { found = le_expr(assignment.expr) }
      }
      if found == null and update.source != null {
        found = le_source(update.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)))
      }
      if found == null and update.filter != null {
        found = le_expr(update.filter ?? ast.Literal(value.SqlNull))
      }
      le_chain(found, le_outputs(update.returning))
    },
    ast.DeleteRows(deletion) => {
      var found = le_with_clause(deletion.with_clause)
      if found == null and deletion.filter != null {
        found = le_expr(deletion.filter ?? ast.Literal(value.SqlNull))
      }
      le_chain(found, le_outputs(deletion.returning))
    },
    ast.MakeTable(create) => match create.definition {
      ast.DefineColumns(body) => le_table_body(body),
      ast.DefineSelect(select) => le_select(select),
    },
    ast.MakeIndex(create) => {
      var found = le_indexed_columns(create.columns)
      if found == null and create.filter != null {
        found = le_expr(create.filter ?? ast.Literal(value.SqlNull))
      }
      found
    },
    ast.MakeView(create) => le_select(create.select),
    ast.MakeTrigger(create) => {
      var found: failure.DbError? = null
      if create.condition != null {
        found = le_expr(create.condition ?? ast.Literal(value.SqlNull))
      }
      le_chain(found, le_statement_list(create.body))
    },
    ast.MakeVirtual(_create) => null,
    ast.Drop(_object) => null,
    ast.Alter(alter) => match alter.action {
      ast.AddColumn(column) => le_column_def(column),
      else => null,
    },
    ast.Begin(_mode) => null,
    ast.Commit => null,
    ast.RollbackAll => null,
    ast.RollbackTo(_name) => null,
    ast.Savepoint(_name) => null,
    ast.Release(_name) => null,
    ast.RunPragma(item) => {
      if item.argument != null { le_expr(item.argument ?? ast.Literal(value.SqlNull)) } else { null }
    },
    ast.RunVacuum(vacuum) => {
      if vacuum.into != null { le_expr(vacuum.into ?? ast.Literal(value.SqlNull)) } else { null }
    },
    ast.Attach(item) => le_expr(item.file),
    ast.Detach(_name) => null,
    ast.Analyze(_target) => null,
    ast.Reindex(_target) => null,
  }
}

pure load_extension_refusal(statement: ast.Statement) -> failure.DbError? {
  le_statement(statement)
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

pure storage_failure(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified storage error"),
  }
}

pure temp_present(connection: conn.Connection) -> Bool {
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" { return true }
  }
  false
}

pure temp_view_named(connection: conn.Connection, name: Str) -> schema.View? {
  let key = ascii_fold(name)
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      match item.schema.views.get(key) {
        Ok(view) => { let found: schema.View? = view; return found },
        Err(_) => {},
      }
    }
  }
  null
}

pure temp_view_refusal(connection: conn.Connection, stmt: ast.CreateView) -> failure.DbError? {
  if stmt.name.schema != null {
    let given = stmt.name.schema ?? ""
    let folded = ascii_fold(given)
    if folded == "temp" { return null }
    if folded == "main" {
      return failure.DbError.Sql(message: "temporary table name must be unqualified")
    }
    for item in connection.attached {
      if ascii_fold(item.name) == folded {
        return failure.DbError.Sql(message: "temporary table name must be unqualified")
      }
    }
    return failure.DbError.Sql(message: "unknown database " + given)
  }
  null
}

pure temp_view_modification(connection: conn.Connection, name: ast.TableName) -> failure.DbError? {
  if name.schema != null {
    let folded = ascii_fold(name.schema ?? "")
    if folded != "temp" { return null }
  }
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      match item.schema.views.get(ascii_fold(name.name)) {
        Ok(view) => { return failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view") },
        Err(_) => {},
      }
    }
  }
  null
}

proc with_temp_database(connection: conn.Connection, snapshot: cpage.Snapshot, loaded: schema.Schema) -> conn.Connection {
  var updated: List[conn.AttachedDatabase] = []
  var present = false
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      updated += [conn.AttachedDatabase(seq: item.seq, name: item.name, snapshot: snapshot, schema: loaded)]
      present = true
    } else {
      updated += [item]
    }
  }
  if !present {
    updated += [conn.AttachedDatabase(seq: 1, name: "temp", snapshot: snapshot, schema: loaded)]
  }
  var next = connection
  next.attached = updated
  upgrade_state(next)
}

proc temp_view_execution(connection: conn.Connection, parsed: ast.Parsed, stmt: ast.CreateView) -> Result[conn.Execution, failure.DbError] {
  if parsed.parameter_names.len() > 0 {
    return Err(failure.DbError.Sql(message: "parameters are not allowed in views"))
  }
  let refusal = temp_view_refusal(connection, stmt)
  if refusal != null {
    return Err(refusal ?? unsupported("temporary view"))
  }
  var snapshot = connection.snapshot
  var present = false
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      present = true
      snapshot = item.snapshot
    }
  }
  if !present {
    snapshot = space.new_database(4096)?
  }
  let rewritten = ast.CreateView(name: ast.TableName(schema: null, name: stmt.name.name), temporary: true, if_not_exists: stmt.if_not_exists, columns: stmt.columns, select: stmt.select)
  let outcome = create.create_temp_view(snapshot, parsed, rewritten, connection.limits)?
  if !outcome.created {
    return Ok(empty_execution(connection))
  }
  let _ = write_check(connection)?
  Ok(empty_execution(with_temp_database(connection, outcome.snapshot, outcome.schema)))
}

pure temp_drop_applies(connection: conn.Connection, object: ast.DropObject) -> Bool {
  if object.name.schema != null {
    return ascii_fold(object.name.schema ?? "") == "temp"
  }
  if temp_view_named(connection, object.name.name) != null {
    match object.kind {
      ast.ViewObject => return true,
      ast.TableObject => return true,
      else => return false,
    }
  }
  false
}

proc temp_drop_execution(connection: conn.Connection, parsed: ast.Parsed, object: ast.DropObject) -> Result[conn.Execution, failure.DbError] {
  let display = if object.name.schema != null {
    (object.name.schema ?? "") + "." + object.name.name
  } else {
    object.name.name
  }
  let view_key = ascii_fold(object.name.name)
  match object.kind {
    ast.ViewObject => {
      var found = false
      for item in connection.attached {
        if ascii_fold(item.name) == "temp" {
          match item.schema.views.get(view_key) {
            Ok(_view) => { found = true },
            Err(_) => {},
          }
        }
      }
      if !found {
        if object.if_exists {
          return Ok(empty_execution(connection))
        }
        return Err(failure.DbError.Sql(message: "no such view: " + display))
      }
    },
    ast.TableObject => {
      for item in connection.attached {
        if ascii_fold(item.name) == "temp" {
          match item.schema.views.get(view_key) {
            Ok(view) => { return Err(failure.DbError.Sql(message: "use DROP VIEW to delete view " + view.name)) },
            Err(_) => {},
          }
        }
      }
      if object.if_exists {
        return Ok(empty_execution(connection))
      }
      return Err(failure.DbError.Sql(message: "no such table: " + display))
    },
    ast.IndexObject => {
      if object.if_exists {
        return Ok(empty_execution(connection))
      }
      return Err(failure.DbError.Sql(message: "no such index: " + display))
    },
    ast.TriggerObject => {
      if object.if_exists {
        return Ok(empty_execution(connection))
      }
      return Err(failure.DbError.Sql(message: "no such trigger: " + display))
    },
  }
  let _ = write_check(connection)?
  var snapshot = connection.snapshot
  var present = false
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      present = true
      snapshot = item.snapshot
    }
  }
  if !present {
    return Err(failure.DbError.Misuse(message: "temporary database is missing"))
  }
  let rewritten = ast.DropObject(kind: object.kind, name: ast.TableName(schema: null, name: object.name.name), if_exists: object.if_exists)
  let routed = ast.Parsed(statement: ast.Drop(rewritten), text: parsed.text, parameter_names: [], tail: "")
  let changed = change.change(snapshot, routed, connection.limits)?
  Ok(empty_execution(with_temp_database(connection, changed.snapshot, changed.schema)))
}

proc temp_aware_database_list(connection: conn.Connection) -> List[List[value.Value]] {
  var rows: List[List[value.Value]] = []
  var main_file = ""
  let path_opt = connection.snapshot.path
  if path_opt != null {
    let actual = path_opt ?? p"."
    main_file = actual.display()
  }
  rows += [[value.SqlInt(0), value.SqlText(bytes.from_text("main")), value.SqlText(bytes.from_text(main_file))]]
  var used: List[Bool] = []
  for _item in connection.attached {
    used += [false]
  }
  var placed = 0
  while placed < connection.attached.len() {
    var pick = -1
    var pick_seq = 0
    var index = 0
    while index < connection.attached.len() {
      if !used[index] {
        if pick < 0 or connection.attached[index].seq < pick_seq {
          pick = index
          pick_seq = connection.attached[index].seq
        }
      }
      index += 1
    }
    if pick >= 0 {
      used[pick] = true
      let item = connection.attached[pick]
      rows += [[value.SqlInt(item.seq), value.SqlText(bytes.from_text(item.name)), value.SqlText(b"")]]
    }
    placed += 1
  }
  rows
}

enum ReindexDbKind { ReindexMain, ReindexTemp, ReindexAttached }
type ReindexDb = {kind: ReindexDbKind, seq: Int, snapshot: cpage.Snapshot, catalog: catalog.Catalog}
type ReindexTableJob = {table: schema.Table, indexes: List[schema.Index]}
type ReindexDbJob = {db: ReindexDb, tables: List[ReindexTableJob]}
type ReindexUpdate = {kind: ReindexDbKind, seq: Int, snapshot: cpage.Snapshot}

pure schema_table_name(folded: Str) -> Bool {
  folded == "sqlite_schema" or folded == "sqlite_master"
}

pure temp_schema_table_name(folded: Str) -> Bool {
  folded == "sqlite_temp_schema" or folded == "sqlite_temp_master"
}

pure collation_by_folded(folded: Str) -> value.Collation? {
  if folded == "binary" { return value.Binary }
  if folded == "nocase" { return value.NoCase }
  if folded == "rtrim" { return value.RTrim }
  null
}

pure has_collation(list: List[value.Collation], item: value.Collation) -> Bool {
  for existing in list {
    if existing == item { return true }
  }
  false
}

proc index_collations(table: schema.Table, target: schema.Index) -> Result[List[value.Collation], failure.DbError] {
  var out: List[value.Collation] = []
  for key in target.keys {
    if !has_collation(out, key.collation) { out += [key.collation] }
  }
  if !table.body.without_rowid {
    if !has_collation(out, value.Binary) { out += [value.Binary] }
    return Ok(out)
  }
  if index_is_storage_primary(table, target) {
    var position = 0
    while position < table.columns.len() {
      var covered = false
      for key in target.keys {
        if key.column != null and (key.column ?? -2) == position { covered = true }
      }
      if !covered {
        let coll = table.columns[position].collation
        if !has_collation(out, coll) { out += [coll] }
      }
      position += 1
    }
    return Ok(out)
  }
  let primary = row_expr.synthetic_primary(table)?
  for key in primary.keys {
    if !has_collation(out, key.collation) { out += [key.collation] }
  }
  Ok(out)
}

pure index_has_expression(target: schema.Index) -> Bool {
  for key in target.keys {
    if key.column == null { return true }
  }
  false
}

pure index_is_storage_primary(table: schema.Table, target: schema.Index) -> Bool {
  table.body.without_rowid and target.automatic and target.root_page == table.root_page
}

proc reindex_rows(snapshot: cpage.Snapshot, table: schema.Table, max_payload: Int) -> Result[List[schema.Row], failure.DbError] {
  var out: List[schema.Row] = []
  let attempt = try {
    for row in catalog.scan_rows(snapshot, table, max_payload) {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(storage_failure(error)),
  }
}

proc rebuild_index(snapshot: cpage.Snapshot, table: schema.Table, target: schema.Index, rows: List[schema.Row], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let parts = catalog.index_key_parts(table, target)?
  var entries: List[List[value.Value]] = []
  if index_is_storage_primary(table, target) {
    let primary = row_expr.synthetic_primary(table)?
    var pk_positions: List[Int] = []
    for key in primary.keys {
      if key.column == null {
        return Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has an expression primary key"))
      }
      pk_positions += [key.column ?? 0]
    }
    for row in rows {
      var storage_values: List[value.Value] = []
      for position in pk_positions {
        storage_values += [row.values[position]]
      }
      var position = 0
      while position < table.columns.len() {
        var covered = false
        for pk in pk_positions {
          if pk == position { covered = true }
        }
        if !covered { storage_values += [row.values[position]] }
        position += 1
      }
      entries += [storage_values]
    }
  } else {
    let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
    for row in rows {
      if !row_expr.index_applies(table, target, row.values, row.rowid, [], facts, limits)? { continue }
      let values = row_expr.index_entry(table, target, row.values, row.rowid, [], facts, limits)?
      entries += [values]
    }
  }
  var current = index_write.clear(snapshot, target.root_page, limits)?
  for values in entries {
    current = index_write.insert(current, target.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc reindex_connection(connection: conn.Connection, target: ast.ReindexTarget) -> Result[conn.Connection, failure.DbError] {
  let limits = connection.limits
  let cap = limits.value_bytes + limits.sql_bytes + 4096
  var restricted = false
  var restrict_kind = ReindexMain
  var restrict_seq = 0
  if target.schema != null {
    let given = target.schema ?? ""
    let folded = ascii_fold(given)
    restricted = true
    if folded == "main" {
      restrict_kind = ReindexMain
    } else if folded == "temp" {
      restrict_kind = ReindexTemp
    } else {
      var found = false
      for entry in connection.attached {
        if ascii_fold(entry.name) == folded {
          found = true
          restrict_kind = ReindexAttached
          restrict_seq = entry.seq
        }
      }
      if !found {
        return Err(failure.DbError.Sql(message: "unknown database " + given))
      }
    }
  }
  let temp_scope = !restricted or restrict_kind == ReindexTemp
  let main_scope = !restricted or restrict_kind == ReindexMain
  let attached_scope = !restricted or restrict_kind == ReindexAttached
  var dbs: List[ReindexDb] = []
  if temp_scope {
    for entry in connection.attached {
      if ascii_fold(entry.name) == "temp" {
        let loaded = catalog.load_catalog(entry.snapshot, limits)?
        dbs += [ReindexDb(kind: ReindexTemp, seq: 0, snapshot: entry.snapshot, catalog: loaded)]
      }
    }
  }
  if main_scope {
    let loaded = catalog.load_catalog(connection.snapshot, limits)?
    dbs += [ReindexDb(kind: ReindexMain, seq: 0, snapshot: connection.snapshot, catalog: loaded)]
  }
  if attached_scope {
    for entry in connection.attached {
      if ascii_fold(entry.name) == "temp" { continue }
      if restricted and entry.seq != restrict_seq { continue }
      let loaded = catalog.load_catalog(entry.snapshot, limits)?
      dbs += [ReindexDb(kind: ReindexAttached, seq: entry.seq, snapshot: entry.snapshot, catalog: loaded)]
    }
  }
  let all_flag = target.name == null
  var name_folded = ""
  var z_coll: value.Collation? = null
  var expr_flag = false
  var table_matched = false
  var table_kind = ReindexMain
  var table_seq = 0
  var table_name = ""
  var index_matched = false
  var index_kind = ReindexMain
  var index_seq = 0
  var index_name = ""
  var matched = all_flag
  if target.name != null {
    name_folded = ascii_fold(target.name ?? "")
    if !restricted and name_folded == "expressions" {
      expr_flag = true
      matched = true
    }
    if !restricted and collation_by_folded(name_folded) != null {
      z_coll = collation_by_folded(name_folded)
      matched = true
    }
    if z_coll == null {
      if schema_table_name(name_folded) { matched = true }
      if temp_schema_table_name(name_folded) and (!restricted or restrict_kind == ReindexTemp) { matched = true }
      var scanning = true
      for db in dbs {
        if scanning {
          match db.catalog.schema.tables.get(name_folded) {
            Ok(found) => {
              table_matched = true
              table_kind = db.kind
              table_seq = db.seq
              table_name = ascii_fold(found.name)
              matched = true
              scanning = false
            },
            Err(_) => {
              match db.catalog.schema.views.get(name_folded) {
                Ok(found) => {
                  table_matched = true
                  table_kind = db.kind
                  table_seq = db.seq
                  table_name = ascii_fold(found.name)
                  matched = true
                  scanning = false
                },
                Err(_) => {},
              }
            },
          }
        }
      }
      scanning = true
      for db in dbs {
        if scanning {
          for table_key in db.catalog.schema.tables.keys() {
            match db.catalog.schema.tables.get(table_key) {
              Ok(found) => {
                for idx in found.indexes {
                  if ascii_fold(idx.name) == name_folded and scanning {
                    index_matched = true
                    index_kind = db.kind
                    index_seq = db.seq
                    index_name = name_folded
                    matched = true
                    scanning = false
                  }
                }
              },
              Err(_) => {},
            }
          }
        }
      }
    }
  }
  if !matched {
    return Err(failure.DbError.Sql(message: "unable to identify the object to be reindexed"))
  }
  var jobs: List[ReindexDbJob] = []
  var total = 0
  for db in dbs {
    var tables: List[ReindexTableJob] = []
    for table_key in db.catalog.schema.tables.keys() {
      match db.catalog.schema.tables.get(table_key) {
        Ok(found) => {
          if found.root_page != 0 {
            var picked: List[schema.Index] = []
            for idx in found.indexes {
              var take = all_flag
              if !take and table_matched and table_kind == db.kind and table_seq == db.seq and table_name == ascii_fold(found.name) { take = true }
              if !take and index_matched and index_kind == db.kind and index_seq == db.seq and ascii_fold(idx.name) == index_name { take = true }
              if !take and expr_flag and index_has_expression(idx) { take = true }
              if !take and z_coll != null {
                let wanted = z_coll ?? value.Binary
                let colls = index_collations(found, idx)?
                if has_collation(colls, wanted) { take = true }
              }
              if take { picked += [idx] }
            }
            if picked.len() > 0 {
              tables += [ReindexTableJob(table: found, indexes: picked)]
              total += picked.len()
            }
          }
        },
        Err(_) => {},
      }
    }
    jobs += [ReindexDbJob(db: db, tables: tables)]
  }
  if total == 0 {
    return Ok(connection)
  }
  let _ = write_check(connection)?
  var updates: List[ReindexUpdate] = []
  for job in jobs {
    var snapshot = job.db.snapshot
    for table_job in job.tables {
      let rows = reindex_rows(snapshot, table_job.table, cap)?
      for idx in table_job.indexes {
        snapshot = rebuild_index(snapshot, table_job.table, idx, rows, limits)?
      }
    }
    if job.tables.len() > 0 {
      updates += [ReindexUpdate(kind: job.db.kind, seq: job.db.seq, snapshot: snapshot)]
    }
  }
  var next = connection
  for update in updates {
    if update.kind == ReindexMain {
      next.snapshot = update.snapshot
    } else {
      var rebuilt: List[conn.AttachedDatabase] = []
      for item in next.attached {
        if update.kind == ReindexTemp and ascii_fold(item.name) == "temp" {
          rebuilt += [conn.AttachedDatabase(seq: item.seq, name: item.name, snapshot: update.snapshot, schema: item.schema)]
        } else if update.kind == ReindexAttached and ascii_fold(item.name) != "temp" and item.seq == update.seq {
          rebuilt += [conn.AttachedDatabase(seq: item.seq, name: item.name, snapshot: update.snapshot, schema: item.schema)]
        } else {
          rebuilt += [item]
        }
      }
      next.attached = rebuilt
    }
  }
  Ok(upgrade_state(next))
}

proc dispatch(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  match parsed.statement {
    ast.Query(select) => {
      let cursor = query.run_select(connection, select, parameters)?
      Ok(conn.Execution(connection: connection, cursor: cursor))
    },
    ast.MakeTable(stmt) => match stmt.definition {
      ast.DefineColumns(_) => created_execution(connection, parsed),
      ast.DefineSelect(select) => created_select_execution(connection, parsed, stmt, select, parameters),
    },
    ast.MakeIndex(_) => created_execution(connection, parsed),
    ast.MakeView(_) => created_execution(connection, parsed),
    ast.MakeTrigger(_) => created_execution(connection, parsed),
    ast.MakeVirtual(_) => created_execution(connection, parsed),
    ast.Drop(_) => changed_execution(connection, parsed, parameters),
    ast.Alter(_) => changed_execution(connection, parsed, parameters),
    ast.Begin(_) => {
      if connection.state != transaction.AutoCommit {
        return Err(failure.DbError.Sql(message: "cannot start a transaction within a transaction"))
      }
      let frame = conn.SavepointFrame(name: "", base: true, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)
      var next = pragma.push_deferred_savepoint(connection)
      next.state = transaction.ReadTransaction
      next.savepoints = [frame]
      Ok(empty_execution(next))
    },
    ast.Commit => {
      if connection.state == transaction.AutoCommit {
        return Err(failure.DbError.Sql(message: "cannot commit - no transaction is active"))
      }
      if connection.foreign_keys {
        foreign_key.check_pending(pragma.deferred_pending(connection))?
      }
      var next = pragma.reset_defer_foreign_keys(connection)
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
      var next = pragma.reset_defer_foreign_keys(connection)
      next.snapshot = base.snapshot
      next.schema = base.schema
      next.attached = base.attached
      next.state = transaction.AutoCommit
      next.savepoints = []
      Ok(empty_execution(next))
    },
    ast.Analyze(target) => {
      let _ = write_check(connection)?
      let analyzed = stat.analyze(connection, target, connection.limits)?
      Ok(empty_execution(upgrade_state(analyzed)))
    },
    ast.RollbackTo(name) => {
      let found = find_savepoint(connection.savepoints, name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such savepoint: " + name))
      }
      let index = found ?? 0
      let frame = connection.savepoints[index]
      var next = pragma.restore_deferred_savepoint(connection, index)
      next.snapshot = frame.snapshot
      next.schema = frame.schema
      next.attached = frame.attached
      next.savepoints = connection.savepoints[..index + 1]
      if next.state == transaction.AutoCommit {
        next.state = transaction.ReadTransaction
      }
      Ok(empty_execution(next))
    },
    ast.Savepoint(name) => {
      let frame = conn.SavepointFrame(name: name, base: false, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)
      var frames = connection.savepoints
      frames += [frame]
      var next = pragma.push_deferred_savepoint(connection)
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
        foreign_key.check_pending(pragma.deferred_pending(connection))?
      }
      var next = if remaining.len() == 0 { pragma.reset_defer_foreign_keys(connection) } else { pragma.trim_deferred_savepoints(connection, remaining.len()) }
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
      if temp_present(connection) and item.schema == null and ascii_fold(item.name) == "database_list" {
        let columns: List[Str] = ["seq", "name", "file"]
        return Ok(conn.Execution(connection: connection, cursor: conn.Cursor(columns: columns, rows: materialized_rows(temp_aware_database_list(connection)))))
      }
      let current = pragma.State(connection: connection, settings: pragma.decode(connection.pragmas))
      let run_value = pragma.execute(current, item)?
      var next = run_value.state.connection
      next.pragmas = pragma.encode(run_value.state.settings)
      Ok(conn.Execution(connection: next, cursor: run_value.cursor))
    },
    ast.RunVacuum(vacuum) => run_vacuum(connection, vacuum, parameters),
    ast.Attach(_) => Err(unsupported("ATTACH")),
    ast.Detach(_) => Err(unsupported("DETACH")),
    ast.Reindex(target) => {
      let reindexed = reindex_connection(connection, target)?
      Ok(empty_execution(reindexed))
    },
  }
}

proc attach_database(connection: conn.Connection, item: ast.AttachDatabase, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  var file_text = ""
  match item.file {
    ast.Literal(value.SqlText(data)) => { file_text = data.decode_lossy() },
    ast.Parameter(index) => {
      if index < 1 or index > parameters.len() {
        return Err(failure.DbError.Sql(message: "no such binding"))
      }
      match parameters[index - 1] {
        value.SqlText(data) => { file_text = data.decode_lossy() },
        else => { return Err(failure.DbError.Sql(message: "invalid attach file")) },
      }
    },
    else => { return Err(failure.DbError.Unsupported(feature: "ATTACH expression", message: "ATTACH file must be a text literal")) },
  }
  let folded = ascii_fold(item.name)
  if folded == "main" or folded == "temp" {
    return Err(failure.DbError.Sql(message: "database " + item.name + " is already in use"))
  }
  for existing in connection.attached {
    if ascii_fold(existing.name) == folded {
      return Err(failure.DbError.Sql(message: "database " + item.name + " is already in use"))
    }
  }
  if file_text != ":memory:" {
    return Err(failure.DbError.Unsupported(feature: "ATTACH file database", message: "ATTACH of a file database is not supported"))
  }
  let snapshot = space.new_database(4096)?
  let loaded = catalog.load(snapshot, connection.limits)?
  var max_seq = 1
  for existing in connection.attached {
    if existing.seq > max_seq { max_seq = existing.seq }
  }
  let entry = conn.AttachedDatabase(seq: max_seq + 1, name: item.name, snapshot: snapshot, schema: loaded)
  var next = connection
  next.attached = connection.attached + [entry]
  var frames = connection.savepoints
  var updated_frames: List[conn.SavepointFrame] = []
  for frame in frames {
    updated_frames += [conn.SavepointFrame(name: frame.name, base: frame.base, snapshot: frame.snapshot, schema: frame.schema, attached: frame.attached + [entry])]
  }
  next.savepoints = updated_frames
  Ok(empty_execution(next))
}

proc detach_database(connection: conn.Connection, name: Str) -> Result[conn.Execution, failure.DbError] {
  let folded = ascii_fold(name)
  if folded == "main" or folded == "temp" {
    return Err(failure.DbError.Sql(message: "cannot detach database " + name))
  }
  var found = false
  var kept: List[conn.AttachedDatabase] = []
  for existing in connection.attached {
    if ascii_fold(existing.name) == folded {
      found = true
    } else {
      kept += [existing]
    }
  }
  if !found {
    return Err(failure.DbError.Sql(message: "no such database: " + name))
  }
  var next = connection
  next.attached = kept
  var updated_frames: List[conn.SavepointFrame] = []
  for frame in connection.savepoints {
    var frame_kept: List[conn.AttachedDatabase] = []
    for item in frame.attached {
      if ascii_fold(item.name) != folded {
        frame_kept += [item]
      }
    }
    updated_frames += [conn.SavepointFrame(name: frame.name, base: frame.base, snapshot: frame.snapshot, schema: frame.schema, attached: frame_kept)]
  }
  next.savepoints = updated_frames
  Ok(empty_execution(next))
}

type RouteTarget = {connection: conn.Connection, parsed: ast.Parsed, attached_seq: Int, attached_name: Str}

pure has_attached(connection: conn.Connection, folded: Str) -> Int {
  if folded == "temp" { return 0 }
  for item in connection.attached {
    if ascii_fold(item.name) == folded {
      return item.seq
    }
  }
  0
}

proc rewrite_routed(connection: conn.Connection, parsed: ast.Parsed) -> Result[RouteTarget, failure.DbError] {
  let rewritten = schema_route.rewrite_statement(parsed.statement, "__xsqlite_no_schema__")
  let names = schema_route.distinct_schemas(rewritten.names)
  var has_main = false
  var attached_names: List[Str] = []
  var has_unknown = false
  var chosen_seq = 0
  var chosen_name = ""
  for item in names {
    if item == "main" {
      has_main = true
    } else {
      let seq = has_attached(connection, item)
      if seq > 0 {
        attached_names += [item]
        chosen_seq = seq
        for entry in connection.attached {
          if entry.seq == seq { chosen_name = entry.name }
        }
      } else {
        has_unknown = true
      }
    }
  }
  if has_unknown {
    return Ok(RouteTarget(connection: connection, parsed: parsed, attached_seq: 0, attached_name: ""))
  }
  if attached_names.len() == 0 {
    return Ok(RouteTarget(connection: connection, parsed: parsed, attached_seq: 0, attached_name: ""))
  }
  if has_main or attached_names.len() > 1 {
    return Err(failure.DbError.Unsupported(feature: "attached schema", message: "a statement may not reference more than one database"))
  }
  let routed_stmt = schema_route.rewrite_statement(parsed.statement, chosen_name)
  let next_parsed = ast.Parsed(statement: routed_stmt.statement, text: parsed.text, parameter_names: parsed.parameter_names, tail: parsed.tail)
  var selected = connection
  for entry in connection.attached {
    if entry.seq == chosen_seq {
      selected = conn.Connection(mode: connection.mode, snapshot: entry.snapshot, schema: entry.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, pragmas: connection.pragmas, attached: connection.attached)
    }
  }
  Ok(RouteTarget(connection: selected, parsed: next_parsed, attached_seq: chosen_seq, attached_name: chosen_name))
}

type QueryRoute = {connection: conn.Connection, select: ast.Select, seq: Int, name: Str}

## A failed statement: the connection it leaves behind (FAIL keeps partial changes, ROLLBACK rolls the transaction back) and the error it reports.
export error StatementFailure = Failed(connection: conn.Connection, cause: failure.DbError)

proc merge_attached(original: conn.Connection, routed: conn.Connection, seq: Int) -> conn.Connection {
  var out = original
  out.last_rowid = routed.last_rowid
  out.changes = routed.changes
  out.total_changes = routed.total_changes
  out.pragmas = routed.pragmas
  var updated: List[conn.AttachedDatabase] = []
  for item in original.attached {
    if item.seq == seq {
      updated += [conn.AttachedDatabase(seq: item.seq, name: item.name, snapshot: routed.snapshot, schema: routed.schema)]
    } else {
      updated += [item]
    }
  }
  out.attached = updated
  out
}

pure routed_error(error: failure.DbError, schema_name: Str, seq: Int) -> failure.DbError {
  if seq == 0 { return error }
  match error {
    failure.DbError.Sql {message} => {
      let prefix = "no such table: "
      if message.starts_with(prefix) {
        let rest = message.byte_slice(offset: prefix.byte_len())
        if rest.find(".") == null {
          return failure.DbError.Sql(message: prefix + schema_name + "." + rest)
        }
      }
      error
    },
    else => error,
  }
}

proc merged_write(original: conn.Connection, routed: conn.Connection, seq: Int) -> conn.Connection {
  if seq == 0 { return routed }
  merge_attached(original, routed, seq)
}

proc route_query(connection: conn.Connection, select: ast.Select) -> Result[QueryRoute, failure.DbError] {
  let parsed = ast.Parsed(statement: ast.Query(select), text: "", parameter_names: [], tail: "")
  let routed = rewrite_routed(connection, parsed)?
  match routed.parsed.statement {
    ast.Query(inner) => Ok(QueryRoute(connection: routed.connection, select: inner, seq: routed.attached_seq, name: routed.attached_name)),
    else => Ok(QueryRoute(connection: connection, select: select, seq: 0, name: "")),
  }
}

## Runs one parsed statement and reports the connection state even when it fails mid-way.
export proc step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, StatementFailure] {
  let outcome = step_statement(connection, parsed, parameters)
  finish_autocommit_defer(connection, parsed, parameters, outcome)
}

proc step_statement(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, StatementFailure] {
  let extension_refusal = load_extension_refusal(parsed.statement)
  if extension_refusal != null {
    let cause = extension_refusal ?? unsupported("load_extension")
    return Err(StatementFailure.Failed(connection: connection, cause: cause))
  }
  match parsed.statement {
    ast.Attach(item) => match attach_database(connection, item, parameters) {
      Ok(execution) => Ok(execution),
      Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error)),
    },
    ast.Detach(name) => match detach_database(connection, name) {
      Ok(execution) => Ok(execution),
      Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error)),
    },
    ast.MakeView(stmt) => make_view_step(connection, parsed, parameters, stmt),
    ast.Drop(object) => drop_step(connection, parsed, parameters, object),
    ast.Reindex(target) => match reindex_connection(connection, target) {
      Ok(next) => Ok(empty_execution(next)),
      Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error)),
    },
    ast.Query(select) => {
      let routed = match route_query(connection, select) {
        Ok(found) => found,
        Err(error) => { return Err(StatementFailure.Failed(connection: connection, cause: error)) },
      }
      match query.run_select(routed.connection, routed.select, parameters) {
        Ok(cursor) => Ok(conn.Execution(connection: if routed.seq == 0 { connection } else { merge_attached(connection, routed.connection, routed.seq) }, cursor: cursor)),
        Err(error) => Err(StatementFailure.Failed(connection: connection, cause: routed_error(error, routed.name, routed.seq))),
      }
    },
    ast.InsertRows(insert) => {
      let blocked = temp_view_modification(connection, insert.table)
      if blocked != null {
        return Err(StatementFailure.Failed(connection: connection, cause: blocked ?? unsupported("INSERT")))
      }
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => {
          let routed = match rewrite_routed(connection, parsed) {
            Ok(found) => found,
            Err(error) => { return Err(StatementFailure.Failed(connection: connection, cause: error)) },
          }
          match routed.parsed.statement {
            ast.InsertRows(stmt) => match dml_conflict.run_insert(routed.connection, stmt, parameters) {
              Ok(execution) => Ok(conn.Execution(connection: merged_write(connection, upgrade_state(execution.connection), routed.attached_seq), cursor: execution.cursor)),
              Err(failure_value) => match failure_value {
                dml_conflict.DmlFailure.Failed {connection: next, cause} => Err(StatementFailure.Failed(connection: merged_write(connection, next, routed.attached_seq), cause: cause)),
              },
            },
            else => Err(StatementFailure.Failed(connection: connection, cause: unsupported("INSERT"))),
          }
        },
      }
    },
    ast.UpdateRows(update) => {
      let blocked = temp_view_modification(connection, update.target.table)
      if blocked != null {
        return Err(StatementFailure.Failed(connection: connection, cause: blocked ?? unsupported("UPDATE")))
      }
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => {
          let routed = match rewrite_routed(connection, parsed) {
            Ok(found) => found,
            Err(error) => { return Err(StatementFailure.Failed(connection: connection, cause: error)) },
          }
          match routed.parsed.statement {
            ast.UpdateRows(stmt) => match dml_conflict.run_update(routed.connection, stmt, parameters) {
              Ok(execution) => Ok(conn.Execution(connection: merged_write(connection, upgrade_state(execution.connection), routed.attached_seq), cursor: execution.cursor)),
              Err(failure_value) => match failure_value {
                dml_conflict.DmlFailure.Failed {connection: next, cause} => Err(StatementFailure.Failed(connection: merged_write(connection, next, routed.attached_seq), cause: cause)),
              },
            },
            else => Err(StatementFailure.Failed(connection: connection, cause: unsupported("UPDATE"))),
          }
        },
      }
    },
    ast.DeleteRows(deletion) => {
      let blocked = temp_view_modification(connection, deletion.target.table)
      if blocked != null {
        return Err(StatementFailure.Failed(connection: connection, cause: blocked ?? unsupported("DELETE")))
      }
      match write_check(connection) {
        Err(error) => Err(write_refused(connection, error, true)),
        Ok(_) => {
          let routed = match rewrite_routed(connection, parsed) {
            Ok(found) => found,
            Err(error) => { return Err(StatementFailure.Failed(connection: connection, cause: error)) },
          }
          match routed.parsed.statement {
            ast.DeleteRows(stmt) => match dml_update_delete.run_delete(routed.connection, stmt, parameters) {
              Ok(execution) => Ok(conn.Execution(connection: merged_write(connection, upgrade_state(execution.connection), routed.attached_seq), cursor: execution.cursor)),
              Err(failure_value) => match failure_value {
                dml_conflict.DmlFailure.Failed {connection: next, cause} => Err(StatementFailure.Failed(connection: merged_write(connection, next, routed.attached_seq), cause: cause)),
              },
            },
            else => Err(StatementFailure.Failed(connection: connection, cause: unsupported("DELETE"))),
          }
        },
      }
    },
    else => routed_step(connection, parsed, parameters),
  }
}

proc make_view_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value], stmt: ast.CreateView) -> Result[conn.Execution, StatementFailure] {
  if !stmt.temporary {
    return routed_step(connection, parsed, parameters)
  }
  match temp_view_execution(connection, parsed, stmt) {
    Ok(execution) => Ok(execution),
    Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error)),
  }
}

proc drop_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value], object: ast.DropObject) -> Result[conn.Execution, StatementFailure] {
  if !temp_drop_applies(connection, object) {
    return routed_step(connection, parsed, parameters)
  }
  match temp_drop_execution(connection, parsed, object) {
    Ok(execution) => Ok(execution),
    Err(error) => Err(StatementFailure.Failed(connection: connection, cause: error)),
  }
}

proc routed_step(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[conn.Execution, StatementFailure] {
  let routed = match rewrite_routed(connection, parsed) {
    Ok(found) => found,
    Err(error) => { return Err(StatementFailure.Failed(connection: connection, cause: error)) },
  }
  match dispatch(routed.connection, routed.parsed, parameters) {
    Ok(execution) => Ok(conn.Execution(connection: merged_write(connection, execution.connection, routed.attached_seq), cursor: execution.cursor)),
    Err(error) => Err(StatementFailure.Failed(connection: connection, cause: routed_error(error, routed.attached_name, routed.attached_seq))),
  }
}


proc statement_prepare_rejected(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value], cause: failure.DbError) -> Bool {
  match cause {
    failure.DbError.Unsupported {..} => true,
    failure.DbError.Misuse {..} => true,
    failure.DbError.ReadOnly {..} => true,
    failure.DbError.Sql {..} => match parsed.statement {
      ast.InsertRows(insert) => match dml_conflict.validate_insert(connection, insert, parameters) {
        Ok(_) => false,
        Err(_) => true,
      },
      ast.UpdateRows(update) => match dml_conflict.validate_update(connection, update, parameters) {
        Ok(_) => false,
        Err(_) => true,
      },
      ast.DeleteRows(deletion) => match dml_conflict.validate_delete(connection, deletion, parameters) {
        Ok(_) => false,
        Err(_) => true,
      },
      else => true,
    },
    else => false,
  }
}

proc outcome_executed(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value], outcome: Result[conn.Execution, StatementFailure]) -> Bool {
  match outcome {
    Ok(_) => true,
    Err(failed) => match failed {
      StatementFailure.Failed {connection: _, cause} => !statement_prepare_rejected(connection, parsed, parameters, cause),
    },
  }
}

pure schema_has_foreign_keys(loaded: schema.Schema) -> Bool {
  for {key: ignored, value: table} in loaded.tables {
    if table.body.foreign_keys.len() > 0 { return true }
    for column in table.columns {
      if column.definition.references != null { return true }
    }
  }
  false
}

proc pragma_clears_defer(connection: conn.Connection, item: ast.Pragma) -> Bool {
  let name = ascii_fold(item.name)
  if pragma.pragma_reads_database(name) { return true }
  if name == "auto_vacuum" {
    return connection.schema.tables.len() == 0 and connection.schema.views.len() == 0 and connection.schema.triggers.len() == 0
  }
  if name == "foreign_key_check" { return schema_has_foreign_keys(connection.schema) }
  false
}

pure contains_folded(items: List[Str], name: Str) -> Bool {
  for item in items {
    if item == name { return true }
  }
  false
}

pure find_schema_cte(tables: List[ast.Cte], name: Str) -> ast.Cte? {
  for table in tables {
    if ascii_fold(table.name) == ascii_fold(name) {
      let found: ast.Cte? = table
      return found
    }
  }
  null
}

pure empty_select_ast() -> ast.Select {
  let core = ast.SelectCore(distinct: false, columns: [], source: null, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

pure select_reads_database(select: ast.Select) -> Bool {
  select_reads_in(select, [], [])
}

pure select_reads_in(select: ast.Select, ctes_in: List[ast.Cte], visiting: List[Str]) -> Bool {
  var ctes = ctes_in
  match select.with_clause {
    null => {},
    else => {
      let clause = select.with_clause ?? ast.WithClause(recursive: false, tables: [])
      ctes = ctes + clause.tables
    },
  }
  if select_body_reads(select.body, ctes, visiting) { return true }
  for term in select.order_by {
    if expr_reads_database(term.expr, ctes, visiting) { return true }
  }
  if select.limit != null and expr_reads_database(select.limit ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
  select.offset != null and expr_reads_database(select.offset ?? ast.Literal(value.SqlNull), ctes, visiting)
}

pure select_body_reads(body: ast.SelectBody, ctes: List[ast.Cte], visiting: List[Str]) -> Bool {
  match body {
    ast.Core(core) => {
      if source_reads_database(core.source, ctes, visiting) { return true }
      for column in core.columns {
        match column {
          ast.Output(out) => {
            if expr_reads_database(out.expr, ctes, visiting) { return true }
          },
          else => {},
        }
      }
      if core.filter != null and expr_reads_database(core.filter ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
      for item in core.group_by {
        if expr_reads_database(item, ctes, visiting) { return true }
      }
      if core.having != null and expr_reads_database(core.having ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
      for window in core.windows {
        if window_spec_reads_database(window.spec, ctes, visiting) { return true }
      }
      false
    },
    ast.Values(rows) => {
      for row in rows {
        for item in row {
          if expr_reads_database(item, ctes, visiting) { return true }
        }
      }
      false
    },
    ast.Compound(_, left, right) => select_body_reads(left, ctes, visiting) or select_body_reads(right, ctes, visiting),
  }
}

pure window_bound_reads(bound: ast.FrameBound, ctes: List[ast.Cte], visiting: List[Str]) -> Bool {
  match bound {
    ast.Preceding(inner) => expr_reads_database(inner, ctes, visiting),
    ast.Following(inner) => expr_reads_database(inner, ctes, visiting),
    else => false,
  }
}

pure window_spec_reads_database(spec: ast.WindowSpec, ctes: List[ast.Cte], visiting: List[Str]) -> Bool {
  for item in spec.partition_by {
    if expr_reads_database(item, ctes, visiting) { return true }
  }
  for term in spec.order_by {
    if expr_reads_database(term.expr, ctes, visiting) { return true }
  }
  if spec.frame != null {
    let frame = spec.frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
    if window_bound_reads(frame.start, ctes, visiting) { return true }
    if window_bound_reads(frame.end, ctes, visiting) { return true }
  }
  false
}

pure source_reads_database(source: ast.Source?, ctes: List[ast.Cte], visiting: List[Str]) -> Bool {
  if source == null { return false }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(ts) => {
      if ts.table.schema != null { return true }
      let found = find_schema_cte(ctes, ts.table.name)
      match found {
        null => true,
        else => {
          let cte = found ?? ast.Cte(name: ts.table.name, columns: [], materialize: ast.MaterializeDefault, body: ast.CteSelect(empty_select_ast()))
          let folded = ascii_fold(cte.name)
          if contains_folded(visiting, folded) { return false }
          let body_select = match cte.body {
            ast.CteSelect(inner) => inner,
          }
          select_reads_in(body_select, ctes, visiting + [folded])
        },
      }
    },
    ast.FromSelect(ss) => select_reads_in(ss.select, ctes, visiting),
    ast.FromFunction(_) => true,
    ast.FromJoin(join) => {
      if source_reads_database(join.left, ctes, visiting) { return true }
      if source_reads_database(join.right, ctes, visiting) { return true }
      if join.on != null and expr_reads_database(join.on ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
      false
    },
  }
}

pure expr_reads_database(expr: ast.Expr, ctes: List[ast.Cte], visiting: List[Str]) -> Bool {
  match expr {
    ast.Literal(_) => false,
    ast.Boolean(_) => false,
    ast.Parameter(_) => false,
    ast.Column(_) => false,
    ast.Unary(_, inner) => expr_reads_database(inner, ctes, visiting),
    ast.Binary(_, left, right) => expr_reads_database(left, ctes, visiting) or expr_reads_database(right, ctes, visiting),
    ast.Pattern(test) => expr_reads_database(test.subject, ctes, visiting) or expr_reads_database(test.pattern, ctes, visiting) or (test.escape != null and expr_reads_database(test.escape ?? ast.Literal(value.SqlNull), ctes, visiting)),
    ast.Between(range) => expr_reads_database(range.subject, ctes, visiting) or expr_reads_database(range.low, ctes, visiting) or expr_reads_database(range.high, ctes, visiting),
    ast.In(test) => {
      if expr_reads_database(test.subject, ctes, visiting) { return true }
      match test.source {
        ast.InList(items) => {
          for item in items {
            if expr_reads_database(item, ctes, visiting) { return true }
          }
          false
        },
        ast.InSelect(sub) => select_reads_in(sub, ctes, visiting),
        ast.InTable(_) => true,
      }
    },
    ast.Collate(inner, _) => expr_reads_database(inner, ctes, visiting),
    ast.Cast(inner, _) => expr_reads_database(inner, ctes, visiting),
    ast.Case(node) => {
      if node.subject != null and expr_reads_database(node.subject ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
      for arm in node.arms {
        if expr_reads_database(arm.condition, ctes, visiting) { return true }
        if expr_reads_database(arm.result, ctes, visiting) { return true }
      }
      node.otherwise != null and expr_reads_database(node.otherwise ?? ast.Literal(value.SqlNull), ctes, visiting)
    },
    ast.Function(call) => {
      for arg in call.args {
        if expr_reads_database(arg, ctes, visiting) { return true }
      }
      for term in call.order_by {
        if expr_reads_database(term.expr, ctes, visiting) { return true }
      }
      if call.filter != null and expr_reads_database(call.filter ?? ast.Literal(value.SqlNull), ctes, visiting) { return true }
      match call.over {
        null => false,
        else => {
          let over = call.over ?? ast.WindowName("")
          match over {
            ast.WindowName(_) => false,
            ast.WindowInline(spec) => window_spec_reads_database(spec, ctes, visiting),
          }
        },
      }
    },
    ast.Exists(sub) => select_reads_in(sub, ctes, visiting),
    ast.Scalar(sub) => select_reads_in(sub, ctes, visiting),
    ast.RowValue(items) => {
      for item in items {
        if expr_reads_database(item, ctes, visiting) { return true }
      }
      false
    },
    ast.Raise(_, payload) => payload != null and expr_reads_database(payload ?? ast.Literal(value.SqlNull), ctes, visiting),
  }
}

proc finish_autocommit_defer(connection: conn.Connection, parsed: ast.Parsed, parameters: List[value.Value], outcome: Result[conn.Execution, StatementFailure]) -> Result[conn.Execution, StatementFailure] {
  if connection.state != transaction.AutoCommit { return outcome }
  let settings = pragma.decode(connection.pragmas)
  if !settings.defer_foreign_keys and settings.deferred_pending == 0 { return outcome }
  var clear = false
  match parsed.statement {
    ast.Begin(_) => {},
    ast.Savepoint(_) => {},
    ast.Commit => { clear = true },
    ast.RollbackAll => { clear = true },
    ast.RollbackTo(_) => { clear = true },
    ast.Release(_) => { clear = true },
    ast.InsertRows(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.UpdateRows(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.DeleteRows(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.MakeTable(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.MakeIndex(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.MakeView(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.MakeTrigger(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.MakeVirtual(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Drop(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Alter(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Reindex(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.RunVacuum(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Analyze(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Attach(_) => { clear = outcome_executed(connection, parsed, parameters, outcome) },
    ast.Detach(_) => { clear = true },
    ast.Query(select) => {
      match outcome {
        Ok(_) => { clear = select_reads_database(select) },
        Err(_) => {},
      }
    },
    ast.RunPragma(item) => {
      match outcome {
        Ok(_) => { clear = pragma_clears_defer(connection, item) },
        Err(_) => {},
      }
    },
  }
  if !clear { return outcome }
  match outcome {
    Ok(execution) => Ok(conn.Execution(connection: pragma.reset_defer_foreign_keys(execution.connection), cursor: execution.cursor)),
    Err(failed) => match failed {
      StatementFailure.Failed {connection: next, cause} => Err(StatementFailure.Failed(connection: pragma.reset_defer_foreign_keys(next), cause: cause)),
    },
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
