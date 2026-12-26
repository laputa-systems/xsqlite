##! SQL DML over FTS5 virtual tables: mapped INSERT with conflict handling and commands, and UPDATE and DELETE evaluated through the query executor and rewritten through the FTS5 writer.

use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.schema
use src.contracts.value
use src.fts.write as fts_write
use src.rel.query.core as query

type InsertMapping = {column_sources: List[Int], rowid_source: Int?}
enum UpdateTarget { TargetColumn(Int), TargetRowid }
type CompiledSet = {target: UpdateTarget, expr: ast.Expr}

## Whether a resolved table is an FTS5 virtual table.
export pure is_virtual(table: schema.Table) -> Bool {
  table.root_page == 0
}

pure to_db_error(error: Error) -> failure.DbError {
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
    else => failure.DbError.Misuse(message: "unclassified fts5 statement error"),
  }
}

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  var index = 0
  let length = text.byte_len()
  while index < length {
    var byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 { byte += 32 }
    codes += [byte]
    index += 1
  }
  let packed = bytes.from_ints(codes) ?? b""
  packed.utf8() ?? text
}

pure ident_eq(left: Str, right: Str) -> Bool {
  ascii_fold(left) == ascii_fold(right)
}

pure is_rowid_name(name: Str) -> Bool {
  let folded = ascii_fold(name)
  folded == "rowid" or folded == "_rowid_" or folded == "oid"
}

pure column_index(table: schema.Table, name: Str) -> Int? {
  var index = 0
  while index < table.columns.len() {
    if ident_eq(table.columns[index].definition.name, name) {
      let found: Int? = index
      return found
    }
    index += 1
  }
  null
}

pure clone_values(items: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for item in items {
    out += [item]
  }
  out
}

pure repeat_negative(count: Int) -> List[Int] {
  var out: List[Int] = []
  for _ in range(count) {
    out += [-1]
  }
  out
}

stream materialized(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc collect_cursor_rows(rows: Stream[List[value.Value]]) -> Result[List[List[value.Value]], failure.DbError] {
  var out: List[List[value.Value]] = []
  let attempt = try {
    for row in rows {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

proc run_built_select(connection: conn.Connection, select: ast.Select, parameters: List[value.Value]) -> Result[List[List[value.Value]], failure.DbError] {
  let cursor = query.run_select(connection, select, parameters)?
  collect_cursor_rows(cursor.rows)
}

proc empty_execution(connection: conn.Connection) -> conn.Execution {
  let rows: List[List[value.Value]] = []
  conn.Execution(connection: connection, cursor: conn.Cursor(columns: [], rows: materialized(rows)))
}

proc build_insert_mapping(table: schema.Table, columns: List[Str]) -> Result[InsertMapping, failure.DbError] {
  var sources = repeat_negative(table.columns.len())
  if columns.len() == 0 {
    var i = 0
    while i < table.columns.len() {
      sources[i] = i
      i += 1
    }
    return Ok(InsertMapping(column_sources: sources, rowid_source: null))
  }
  var rowid_source: Int? = null
  var i = 0
  while i < columns.len() {
    let given = columns[i]
    let found = column_index(table, given)
    if found != null {
      let position = found ?? 0
      if sources[position] >= 0 {
        return Err(failure.DbError.Sql(message: f"duplicate column name: {given}"))
      }
      sources[position] = i
    } else if is_rowid_name(given) {
      if rowid_source != null {
        return Err(failure.DbError.Sql(message: f"duplicate column name: {given}"))
      }
      let chosen: Int? = i
      rowid_source = chosen
    } else if ident_eq(given, table.name) {
      return Err(failure.DbError.Sql(message: f"table {table.name} has no column named {given}"))
    } else {
      return Err(failure.DbError.Sql(message: f"table {table.name} has no column named {given}"))
    }
    i += 1
  }
  Ok(InsertMapping(column_sources: sources, rowid_source: rowid_source))
}

proc insert_source_rows(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value]) -> Result[List[List[value.Value]], failure.DbError] {
  match insert.source {
    ast.InsertDefaults => Err(failure.DbError.Unsupported(feature: "default values", message: "DEFAULT VALUES is not supported")),
    ast.InsertSelect(select) => run_built_select(connection, select, parameters),
  }
}

proc apply_insert_command(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value], table: schema.Table) -> Result[conn.Execution, failure.DbError] {
  let rows = insert_source_rows(connection, insert, parameters)?
  var snapshot = connection.snapshot
  for row in rows {
    if row.len() != 1 {
      return Err(failure.DbError.Sql(message: "fts5 command requires one value"))
    }
    var command_text = ""
    match row[0] {
      value.SqlText(data) => { command_text = data.decode_lossy() },
      else => { return Err(failure.DbError.Sql(message: "fts5 command requires text")) },
    }
    snapshot = fts_write.command(snapshot, table.name, command_text, connection.limits)?
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: 0, total_changes: connection.total_changes, pragmas: connection.pragmas, attached: connection.attached)
  Ok(empty_execution(updated))
}

## Applies one parsed INSERT to an FTS5 virtual table, handling mapped columns, rowid conflicts and special commands.
export proc insert_rows(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value], table: schema.Table) -> Result[conn.Execution, failure.DbError] {
  if insert.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  if insert.upserts.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "upsert", message: "upserts are not supported"))
  }
  if insert.returning.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "returning", message: "RETURNING is not supported"))
  }
  if insert.columns.len() == 1 and ident_eq(insert.columns[0], table.name) {
    return apply_insert_command(connection, insert, parameters, table)
  }
  let mapping = build_insert_mapping(table, insert.columns)?
  let source_rows = insert_source_rows(connection, insert, parameters)?
  let expected = if insert.columns.len() == 0 { table.columns.len() } else { insert.columns.len() }
  var inputs: List[fts_write.RowInput] = []
  for row in source_rows {
    if row.len() != expected {
      if insert.columns.len() == 0 {
        return Err(failure.DbError.Sql(message: f"table {table.name} has {expected} columns but {row.len()} values were supplied"))
      }
      return Err(failure.DbError.Sql(message: f"{row.len()} values for {expected} columns"))
    }
    var values: List[value.Value] = []
    var i = 0
    while i < table.columns.len() {
      let source_index = mapping.column_sources[i]
      if source_index >= 0 {
        values += [row[source_index]]
      } else {
        values += [value.SqlNull]
      }
      i += 1
    }
    var rowid_value: Int? = null
    let rowid_source = mapping.rowid_source
    if rowid_source != null {
      let position = rowid_source ?? 0
      match row[position] {
        value.SqlInt(number_value) => {
          let chosen: Int? = number_value
          rowid_value = chosen
        },
        value.SqlNull => { rowid_value = null },
        else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
      }
    }
    inputs += [fts_write.RowInput(rowid: rowid_value, values: values)]
  }
  let written = fts_write.insert_rows(connection.snapshot, table.name, inputs, insert.conflict, connection.limits)?
  let last_rowid = match written.last_rowid {
    null => connection.last_rowid,
    else => written.last_rowid ?? connection.last_rowid,
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: written.snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: last_rowid, changes: written.changes, total_changes: connection.total_changes + written.changes, pragmas: connection.pragmas, attached: connection.attached)
  Ok(empty_execution(updated))
}

pure output_expr(expr: ast.Expr, name: Str) -> ast.OutputColumn {
  ast.Output(ast.OutputExpr(expr: expr, alias: name, source_text: ""))
}

pure built_select(table: schema.Table, alias: Str?, remote_filter: ast.Expr?, outputs: List[ast.OutputColumn]) -> ast.Select {
  let source: ast.Source = ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: table.name), alias: alias, hint: ast.AnyIndex))
  let core = ast.SelectCore(distinct: false, columns: outputs, source: source, filter: remote_filter, group_by: [], having: null, windows: [])
  ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

proc compile_sets(table: schema.Table, assignments: List[ast.Assignment]) -> Result[List[CompiledSet], failure.DbError> {
  var compiled: List[CompiledSet] = []
  for assignment in assignments {
    if assignment.columns.len() != 1 {
      return Err(failure.DbError.Unsupported(feature: "row value assignment", message: "row value assignment is not supported"))
    }
    let name = assignment.columns[0]
    if is_rowid_name(name) {
      compiled += [CompiledSet(target: TargetRowid, expr: assignment.expr)]
    } else {
      let found = column_index(table, name)
      if found == null {
        return Err(failure.DbError.Sql(message: f"no such column: {name}"))
      }
      compiled += [CompiledSet(target: TargetColumn(found ?? 0), expr: assignment.expr)]
    }
  }
  Ok(compiled)
}

pure find_content_index(rows: List[fts_write.ContentRow], rowid: Int) -> Int {
  var index = 0
  while index < rows.len() {
    if rows[index].rowid == rowid { return index }
    index += 1
  }
  -1
}

## Applies one parsed UPDATE to an FTS5 virtual table by evaluating its filter and assignments as a SELECT over the old rows and rewriting the content and index.
export proc update_rows(connection: conn.Connection, update: ast.Update, parameters: List[value.Value], table: schema.Table) -> Result[conn.Execution, failure.DbError] {
  if update.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  if update.source != null {
    return Err(failure.DbError.Unsupported(feature: "update from", message: "UPDATE FROM is not supported"))
  }
  if update.returning.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "returning", message: "RETURNING is not supported"))
  }
  if update.conflict != ast.ConflictDefault {
    return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "UPDATE OR is not supported"))
  }
  let compiled = compile_sets(table, update.assignments)?
  let rowid_expr: ast.Expr = ast.Column(ast.ColumnRef(schema: null, table: null, name: "rowid", double_quoted: false))
  var outputs: List[ast.OutputColumn] = [output_expr(rowid_expr, "__fts_rowid__")]
  var set_index = 0
  while set_index < compiled.len() {
    outputs += [output_expr(compiled[set_index].expr, f"__fts_set_{set_index}__")]
    set_index += 1
  }
  let select = built_select(table, update.target.alias, update.filter, outputs)
  let selected = run_built_select(connection, select, parameters)?
  let content = fts_write.content_rows(connection.snapshot, table.name, connection.limits)?
  var working = content
  var matched = 0
  for row in selected {
    if row.len() != 1 + compiled.len() {
      return Err(failure.DbError.Misuse(message: "fts5 update returned an unexpected row width"))
    }
    var old_rowid = 0
    match row[0] {
      value.SqlInt(number_value) => { old_rowid = number_value },
      else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
    }
    let index = find_content_index(working, old_rowid)
    if index < 0 {
      continue
    }
    let existing = working[index]
    var values = clone_values(existing.values)
    var new_rowid = old_rowid
    var assignment_index = 0
    while assignment_index < compiled.len() {
      let item = compiled[assignment_index]
      let new_value = row[assignment_index + 1]
      match item.target {
        TargetColumn(position) => { values[position] = new_value },
        TargetRowid => {
          match new_value {
            value.SqlInt(number_value) => { new_rowid = number_value },
            else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
          }
        },
      }
      assignment_index += 1
    }
    working[index] = fts_write.ContentRow(rowid: new_rowid, values: values)
    matched += 1
  }
  var seen: Map[Bool] = {}
  for item in working {
    let key = f"{item.rowid}"
    if seen.get(key) is Ok(_) {
      return Err(failure.DbError.Constraint(kind: failure.RowidConstraint, message: f"UNIQUE constraint failed: {table.name}.rowid"))
    }
    seen[key] = true
  }
  var snapshot = connection.snapshot
  if matched > 0 {
    snapshot = fts_write.write_rows(connection.snapshot, table.name, working, connection.limits)?
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: matched, total_changes: connection.total_changes + matched, pragmas: connection.pragmas, attached: connection.attached)
  Ok(empty_execution(updated))
}

## Applies one parsed DELETE to an FTS5 virtual table by evaluating its filter as a SELECT of rowids and rewriting the remaining content and index.
export proc delete_rows(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value], table: schema.Table) -> Result[conn.Execution, failure.DbError] {
  if deletion.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  if deletion.returning.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "returning", message: "RETURNING is not supported"))
  }
  let rowid_expr: ast.Expr = ast.Column(ast.ColumnRef(schema: null, table: null, name: "rowid", double_quoted: false))
  let select = built_select(table, deletion.target.alias, deletion.filter, [output_expr(rowid_expr, "__fts_rowid__")])
  let selected = run_built_select(connection, select, parameters)?
  var doomed: Map[Bool] = {}
  var doomed_count = 0
  for row in selected {
    if row.len() != 1 {
      return Err(failure.DbError.Misuse(message: "fts5 delete returned an unexpected row width"))
    }
    match row[0] {
      value.SqlInt(number_value) => {
        let key = f"{number_value}"
        if doomed.get(key) is Err(_) {
          doomed[key] = true
          doomed_count += 1
        }
      },
      else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
    }
  }
  var working: List[fts_write.ContentRow] = []
  var removed = 0
  if doomed_count == 0 {
    working = fts_write.content_rows(connection.snapshot, table.name, connection.limits)?
  } else {
    let content = fts_write.content_rows(connection.snapshot, table.name, connection.limits)?
    for item in content {
      if doomed.get(f"{item.rowid}") is Ok(_) {
        removed += 1
      } else {
        working += [item]
      }
    }
  }
  var snapshot = connection.snapshot
  if removed > 0 {
    snapshot = fts_write.write_rows(connection.snapshot, table.name, working, connection.limits)?
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: removed, total_changes: connection.total_changes + removed, pragmas: connection.pragmas, attached: connection.attached)
  Ok(empty_execution(updated))
}
