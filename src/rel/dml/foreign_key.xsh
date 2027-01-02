##! Foreign key enforcement over a snapshot: resolves child and parent key indexes against the catalog, validates and applies ON DELETE and ON UPDATE actions (CASCADE, SET NULL, SET DEFAULT, RESTRICT, NO ACTION), checks parent key existence with the parent column affinity and collation, reports foreign key mismatch and missing parent tables exactly as SQLite does, and checks new violations introduced by a statement or transaction for immediate and deferred constraints. Unsupported schema interactions fail closed before mutation.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.expr as rel_expr
use src.rel.query.functions as function_dispatch
use src.rel.row_expr as row_expr
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.tree.index as index_tree
use src.storage.tree.index_write
use src.storage.tree.table as table_tree
use src.storage.tree.table_write
use src.storage.tree.types as tree

const FOREIGN_KEY_FAILED = "FOREIGN KEY constraint failed"

## The kind of row change a statement reports for enforcement.
export enum TouchKind { TouchInsert, TouchDelete, TouchUpdate }

## The statement target and columns it assigns, used even when no rows change.
export type StatementTouch = {kind: TouchKind, table: Str, modified_columns: List[Int], rowid_modified: Bool, multiwrite: Bool}

## One row change reported by DML for foreign key processing.
export type RowChange = {kind: TouchKind, table: Str, old_row: schema.Row, new_row: schema.Row, modified_columns: List[Int], rowid_modified: Bool}

type ResolvedFk = {
  child: schema.Table,
  parent: schema.Table,
  parent_reference: Str,
  child_positions: List[Int],
  parent_positions: List[Int],
  collations: List[value.Collation],
  affinities: List[value.Affinity],
  using_rowid: Bool,
  on_delete: ast.ForeignAction,
  on_update: ast.ForeignAction,
  deferred: Bool,
}

type FkEnv = {
  cat: catalog.Catalog,
  facts: relation.Facts,
  parameters: List[value.Value],
  limits: transaction.Limits,
  max_payload: Int,
  defer_all: Bool,
  max_depth: Int,
}

type RowRef = {rowid: Int?, pk_values: List[value.Value]}
type ActionResult = {snapshot: cpage.Snapshot, actions: Int}

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  let length = text.byte_len()
  var index = 0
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

pure contains_int(items: List[Int], target: Int) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
}

pure clone_values(items: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for item in items {
    out += [item]
  }
  out
}

pure max_payload_of(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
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
    else => failure.DbError.Misuse(message: "unclassified foreign key error"),
  }
}

pure foreign_key_failed() -> failure.DbError {
  failure.DbError.Constraint(kind: failure.ForeignKeyConstraint, message: FOREIGN_KEY_FAILED)
}

pure restrict_failed() -> failure.DbError {
  failure.DbError.Constraint(kind: failure.TriggerConstraint, message: FOREIGN_KEY_FAILED)
}

proc dispatch_scalar(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

pure column_affinity(table: schema.Table, column: schema.Column) -> value.Affinity {
  row_expr.column_affinity(table, column)
}

pure table_scope(table: schema.Table, source_name: Str) -> relation.Scope {
  row_expr.table_scope(table, source_name)
}

pure extended_row(values: List[value.Value], rowid: Int?, without_rowid: Bool) -> List[value.Value] {
  row_expr.extended_row(values, rowid, without_rowid)
}

proc evaluate_default(column: schema.Column, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[value.Value, failure.DbError] {
  if column.definition.default_value == null {
    return Ok(value.SqlNull)
  }
  let expr = column.definition.default_value ?? ast.Literal(value.SqlNull)
  let scope = relation.Scope(columns: [])
  let fkenv = relation.Env(scopes: [scope], rows: [[]], parameters: parameters, facts: facts, limits: limits)
  let operand = rel_expr.evaluate(expr, fkenv, dispatch_scalar, no_subquery)?
  Ok(operand.value)
}

pure table_has_checks(table: schema.Table) -> Bool {
  if table.body.checks.len() > 0 { return true }
  for column in table.columns {
    if column.definition.checks.len() > 0 { return true }
  }
  false
}

proc evaluate_check_rule(rule: ast.CheckRule, scope: relation.Scope, extended: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let fkenv = relation.Env(scopes: [scope], rows: [extended], parameters: parameters, facts: facts, limits: limits)
  let operand = rel_expr.evaluate(rule.expr, fkenv, dispatch_scalar, no_subquery)?
  if arithmetic.truth_of(operand.value) == value.IsFalse {
    let label = if rule.name != null { rule.name ?? rule.source_text } else { rule.source_text }
    return Err(failure.DbError.Constraint(kind: failure.CheckConstraint, message: "CHECK constraint failed: " + label))
  }
  Ok(())
}

proc check_table_checks(table: schema.Table, scope: relation.Scope, extended: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  for column in table.columns {
    for rule in column.definition.checks {
      evaluate_check_rule(rule, scope, extended, facts, parameters, limits)?
    }
  }
  for rule in table.body.checks {
    evaluate_check_rule(rule, scope, extended, facts, parameters, limits)?
  }
  Ok(())
}

pure strict_value_ok(kind: affinity.StrictType, item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    else => match kind {
      affinity.StrictInt => match item { value.SqlInt(_) => true, else => false },
      affinity.StrictInteger => match item { value.SqlInt(_) => true, else => false },
      affinity.StrictReal => match item { value.SqlReal(_) => true, else => false },
      affinity.StrictText => match item { value.SqlText(_) => true, else => false },
      affinity.StrictBlob => match item { value.SqlBlob(_) => true, else => false },
      affinity.StrictAny => true,
    },
  }
}

pure strict_type_label(kind: affinity.StrictType) -> Str {
  match kind {
    affinity.StrictInt => "INT",
    affinity.StrictInteger => "INTEGER",
    affinity.StrictReal => "REAL",
    affinity.StrictText => "TEXT",
    affinity.StrictBlob => "BLOB",
    affinity.StrictAny => "ANY",
  }
}

pure strict_actual_name(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(_) => "INT",
    value.SqlReal(_) => "REAL",
    value.SqlText(_) => "TEXT",
    value.SqlBlob(_) => "BLOB",
  }
}

proc check_strict(table: schema.Table, values: List[value.Value]) -> Result[Unit, failure.DbError] {
  var j = 0
  while j < table.columns.len() {
    let column = table.columns[j]
    let declared = column.definition.declared_type ?? ""
    let kind = affinity.strict_type(bytes.from_text(declared))?
    if !strict_value_ok(kind, values[j]) {
      return Err(failure.DbError.Constraint(kind: failure.DatatypeConstraint, message: f"cannot store {strict_actual_name(values[j])} value in {strict_type_label(kind)} column {table.name}.{column.definition.name}"))
    }
    j += 1
  }
  Ok(())
}

pure find_synthetic_primary(table: schema.Table) -> Result[schema.Index, failure.DbError] {
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      return Ok(index)
    }
  }
  Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has no primary key index"))
}

pure primary_key_positions(primary: schema.Index) -> List[Int] {
  var positions: List[Int] = []
  for key in primary.keys {
    positions += [key.column ?? -1]
  }
  positions
}

pure primary_key_parts(primary: schema.Index) -> List[ordering.KeyPart] {
  var parts: List[ordering.KeyPart] = []
  for key in primary.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  parts
}

proc primary_key_columns(table: schema.Table, origins: Map[Str]) -> List[Int] {
  var out: List[Int] = []
  if table.rowid_alias != null {
    out += [table.rowid_alias ?? 0]
  }
  for index in table.indexes {
    match origins.get(ascii_fold(index.name)) {
      Ok(origin) => {
        if origin == "pk" {
          for key in index.keys {
            let column = key.column ?? -1
            if column >= 0 and !contains_int(out, column) {
              out += [column]
            }
          }
        }
      },
      Err(_) => {},
    }
  }
  out
}

proc identity_positions(table: schema.Table) -> Result[List[Int], failure.DbError> {
  if !table.body.without_rowid { return Ok([]) }
  let primary = find_synthetic_primary(table)?
  Ok(primary_key_positions(primary))
}

proc row_identity(table: schema.Table, row: schema.Row) -> Result[RowRef, failure.DbError] {
  if !table.body.without_rowid {
    return Ok(RowRef(rowid: row.rowid, pk_values: []))
  }
  let positions = identity_positions(table)?
  var pk_values: List[value.Value] = []
  for position in positions {
    if position >= 0 and position < row.values.len() {
      pk_values += [row.values[position]]
    } else {
      pk_values += [value.SqlNull]
    }
  }
  Ok(RowRef(rowid: null, pk_values: pk_values))
}

pure row_matches_ref(table: schema.Table, row: schema.Row, target: RowRef, pk_positions: List[Int]) -> Bool {
  if !table.body.without_rowid {
    return row.rowid == target.rowid
  }
  if pk_positions.len() != target.pk_values.len() { return false }
  var i = 0
  while i < pk_positions.len() {
    let pos = pk_positions[i]
    if pos < 0 or pos >= row.values.len() or pos >= row.values.len() { return false }
    let left = value_signature(row.values[pos])
    let right = value_signature(target.pk_values[i])
    if left != right { return false }
    i += 1
  }
  true
}

pure value_signature(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(number) => "i" + f"{number}",
    value.SqlReal(number) => "r" + (bytes.pack_float(number, "binary64", "big") ?? b"").hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
}

proc collect_rows_stream(rows: Stream[schema.Row]) -> Result[List[schema.Row], failure.DbError] {
  var out: List[schema.Row] = []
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

proc scan_table(snapshot: cpage.Snapshot, table: schema.Table, max_payload: Int) -> Result[List[schema.Row], failure.DbError> {
  collect_rows_stream(catalog.scan_rows(snapshot, table, max_payload))
}

proc find_row_in(snapshot: cpage.Snapshot, table: schema.Table, target: RowRef, cap: Int) -> Result[schema.Row?, failure.DbError> {
  let pk_positions = identity_positions(table)?
  let rows = scan_table(snapshot, table, cap)?
  for row in rows {
    if row_matches_ref(table, row, target, pk_positions) {
      let found: schema.Row? = row
      return Ok(found)
    }
  }
  Ok(null)
}

proc insert_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError> {
  var record_values: List[value.Value] = []
  var j = 0
  while j < table.columns.len() {
    if table.rowid_alias != null and j == (table.rowid_alias ?? -1) {
      record_values += [value.SqlNull]
    } else {
      record_values += [row_values[j]]
    }
    j += 1
  }
  let encoded = record.encode(record_values)?
  table_write.insert(snapshot, table.root_page, rowid, encoded, limits)
}

proc insert_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    let applies = row_expr.index_applies(table, index, row_values, rowid, parameters, facts, limits)?
    if !applies { continue }
    let values = row_expr.index_entry(table, index, row_values, rowid, parameters, facts, limits)?
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.insert(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc without_rowid_storage_values(table: schema.Table, row_values: List[value.Value]) -> Result[List[value.Value], failure.DbError> {
  let primary = find_synthetic_primary(table)?
  let pk_positions = primary_key_positions(primary)
  var storage_values: List[value.Value] = []
  for position in pk_positions {
    storage_values += [row_values[position]]
  }
  var j = 0
  while j < table.columns.len() {
    if !contains_int(pk_positions, j) {
      storage_values += [row_values[j]]
    }
    j += 1
  }
  Ok(storage_values)
}

proc insert_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError> {
  let primary = find_synthetic_primary(table)?
  let storage_values = without_rowid_storage_values(table, row_values)?
  let parts = primary_key_parts(primary)
  index_write.insert(snapshot, table.root_page, parts, storage_values, limits)
}

proc insert_without_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      continue
    }
    let applies = row_expr.index_applies(table, index, row_values, null, parameters, facts, limits)?
    if !applies { continue }
    let values = row_expr.index_entry(table, index, row_values, null, parameters, facts, limits)?
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.insert(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc insert_row_into(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int?, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  if table.body.without_rowid {
    let written = insert_without_rowid_row(snapshot, table, row_values, limits)?
    return insert_without_rowid_indexes(written, table, row_values, parameters, facts, limits)
  }
  let actual_rowid = rowid ?? 0
  let written = insert_rowid_row(snapshot, table, actual_rowid, row_values, limits)?
  insert_rowid_indexes(written, table, row_values, actual_rowid, parameters, facts, limits)
}

proc delete_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError> {
  table_write.delete(snapshot, table.root_page, rowid, limits)
}

proc delete_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    let applies = row_expr.index_applies(table, index, row_values, rowid, parameters, facts, limits)?
    if !applies { continue }
    let values = row_expr.index_entry(table, index, row_values, rowid, parameters, facts, limits)?
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.delete(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc delete_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError> {
  let primary = find_synthetic_primary(table)?
  let storage_values = without_rowid_storage_values(table, row_values)?
  let parts = primary_key_parts(primary)
  index_write.delete(snapshot, table.root_page, parts, storage_values, limits)
}

proc delete_without_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      continue
    }
    let applies = row_expr.index_applies(table, index, row_values, null, parameters, facts, limits)?
    if !applies { continue }
    let values = row_expr.index_entry(table, index, row_values, null, parameters, facts, limits)?
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.delete(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc delete_row_from(snapshot: cpage.Snapshot, table: schema.Table, row: schema.Row, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  if table.body.without_rowid {
    let removed = delete_without_rowid_row(snapshot, table, row.values, limits)?
    return delete_without_rowid_indexes(removed, table, row.values, parameters, facts, limits)
  }
  let rowid = row.rowid ?? 0
  let removed = delete_rowid_row(snapshot, table, rowid, limits)?
  delete_rowid_indexes(removed, table, row.values, rowid, parameters, facts, limits)
}

pure index_column_names(table: schema.Table, index: schema.Index) -> Str {
  var parts: List[Str] = []
  for key in index.keys {
    let position = key.column ?? 0
    parts += [table.name + "." + table.columns[position].definition.name]
  }
  parts.join(", ")
}

pure index_is_primary(index: schema.Index, origins: Map[Str]) -> Bool {
  match origins.get(ascii_fold(index.name)) {
    Ok(origin) => origin == "pk",
    Err(_) => false,
  }
}

proc check_rowid_conflict(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, max_payload: Int) -> Result[Unit, failure.DbError> {
  let found = table_tree.seek(snapshot, table.root_page, rowid, max_payload)?
  if found == null { return Ok(()) }
  if table.rowid_alias != null {
    let position = table.rowid_alias ?? 0
    return Err(failure.DbError.Constraint(kind: failure.PrimaryKeyConstraint, message: f"UNIQUE constraint failed: {table.name}.{table.columns[position].definition.name}"))
  }
  Err(failure.DbError.Constraint(kind: failure.RowidConstraint, message: f"UNIQUE constraint failed: {table.name}.rowid"))
}

proc check_unique_index(snapshot: cpage.Snapshot, table: schema.Table, index: schema.Index, row_values: List[value.Value], rowid: Int?, origins: Map[Str], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, max_payload: Int) -> Result[Unit, failure.DbError] {
  if !index.unique { return Ok(()) }
  let applies = row_expr.index_applies(table, index, row_values, rowid, parameters, facts, limits)?
  if !applies { return Ok(()) }
  let target = row_expr.index_key_values(table, index, row_values, rowid, parameters, facts, limits)?
  var has_null = false
  for item in target {
    match item {
      value.SqlNull => { has_null = true },
      else => {},
    }
  }
  if has_null { return Ok(()) }
  let parts = catalog.index_key_parts(table, index)?
  let prefix = index.keys.len()
  let found = index_tree.seek(snapshot, index.root_page, parts, target, max_payload)?
  if found != null {
    let record_values = (found ?? index_tree.KeyRecord(values: [])).values
    let order = ordering.compare_index(record_values, target, parts, prefix)?
    if order == 0 {
      let kind = if index_is_primary(index, origins) { failure.PrimaryKeyConstraint } else { failure.UniqueConstraint }
      return Err(failure.DbError.Constraint(kind: kind, message: "UNIQUE constraint failed: " + index_column_names(table, index)))
    }
  }
  Ok(())
}

proc check_unique_indexes_reverse(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int?, origins: Map[Str], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, max_payload: Int) -> Result[Unit, failure.DbError] {
  var i = table.indexes.len() - 1
  while i >= 0 {
    check_unique_index(snapshot, table, table.indexes[i], row_values, rowid, origins, parameters, facts, limits, max_payload)?
    i -= 1
  }
  Ok(())
}

proc check_not_null(table: schema.Table, pk_columns: List[Int], values: List[value.Value]) -> Result[Unit, failure.DbError> {
  var j = 0
  while j < table.columns.len() {
    let column = table.columns[j]
    var required = column.definition.not_null
    if table.body.strict and contains_int(pk_columns, j) { required = true }
    if table.body.without_rowid and contains_int(pk_columns, j) { required = true }
    if required {
      match values[j] {
        value.SqlNull => {
          return Err(failure.DbError.Constraint(kind: failure.NotNullConstraint, message: f"NOT NULL constraint failed: {table.name}.{column.definition.name}"))
        },
        else => {},
      }
    }
    j += 1
  }
  Ok(())
}

proc validate_action_table(cat: catalog.Catalog, table: schema.Table) -> Result[Unit, failure.DbError] {
  for {key: ignored, value: object} in cat.unsupported {
    if ident_eq(object.table, table.name) and (object.kind == "index" or object.kind == "trigger") {
      return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
    }
  }
  for index in table.indexes {
    let synthetic_pk = index.automatic and index.root_page == table.root_page
    if synthetic_pk {
      for key in index.keys {
        if key.column == null {
          return Err(failure.DbError.Unsupported(feature: "expression primary key", message: "expression primary key is not supported"))
        }
      }
    }
  }
  for {key: ignored, value: trigger} in cat.schema.triggers {
    if ident_eq(trigger.definition.table.name, table.name) {
      return Err(failure.DbError.Unsupported(feature: "trigger", message: f"trigger {trigger.name} is not supported"))
    }
  }
  Ok(())
}

pure raw_foreign_keys(table: schema.Table) -> List[ast.ForeignKey] {
  var out: List[ast.ForeignKey] = []
  for column in table.columns {
    if column.definition.references != null {
      let fk = column.definition.references ?? ast.ForeignKey(columns: [], table: "", parent_columns: [], on_delete: ast.NoAction, on_update: ast.NoAction, deferred: false)
      out += [fk]
    }
  }
  for fk in table.body.foreign_keys {
    out += [fk]
  }
  out
}

pure column_position_by_name(table: schema.Table, name: Str) -> Int? {
  var i = 0
  while i < table.columns.len() {
    if ident_eq(table.columns[i].definition.name, name) {
      let found: Int? = i
      return found
    }
    i += 1
  }
  null
}

pure mismatch_error(child_name: Str, parent_reference: Str) -> failure.DbError {
  failure.DbError.Sql(message: "foreign key mismatch - \"" + child_name + "\" referencing \"" + parent_reference + "\"")
}

proc resolve_one_fk(cat: catalog.Catalog, child: schema.Table, fk: ast.ForeignKey) -> Result[ResolvedFk, failure.DbError> {
  let key = ascii_fold(fk.table)
  match cat.unsupported.get(key) {
    Ok(object) => {
      if object.kind == "table" {
        return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
      }
    },
    Err(_) => {},
  }
  let parent = match cat.schema.tables.get(key) {
    Ok(found) => found,
    Err(_) => { return Err(failure.DbError.Sql(message: "no such table: main." + fk.table)) },
  }
  let child_count = fk.columns.len()
  if child_count == 0 {
    return Err(mismatch_error(child.name, fk.table))
  }
  if fk.parent_columns.len() > 0 and fk.parent_columns.len() != child_count {
    return Err(failure.DbError.Sql(message: "number of columns in foreign key does not match the number of columns in the referenced table"))
  }
  var child_positions: List[Int] = []
  for name in fk.columns {
    let pos = column_position_by_name(child, name)
    if pos == null {
      return Err(mismatch_error(child.name, fk.table))
    }
    child_positions += [pos ?? -1]
  }
  if child_count == 1 and parent.rowid_alias != null {
    let alias_pos = parent.rowid_alias ?? 0
    let alias_name = parent.columns[alias_pos].definition.name
    if fk.parent_columns.len() == 0 or ident_eq(fk.parent_columns[0], alias_name) {
      let parent_col = parent.columns[alias_pos]
      let resolved = ResolvedFk(
        child: child,
        parent: parent,
        parent_reference: fk.table,
        child_positions: child_positions,
        parent_positions: [alias_pos],
        collations: [parent_col.collation],
        affinities: [column_affinity(parent, parent_col)],
        using_rowid: true,
        on_delete: fk.on_delete,
        on_update: fk.on_update,
        deferred: fk.deferred,
      )
      return Ok(resolved)
    }
  }
  var found_index: schema.Index? = null
  var found_positions: List[Int] = []
  var found_child_positions: List[Int] = []
  var found_collations: List[value.Collation] = []
  var found_affinities: List[value.Affinity] = []
  for index in parent.indexes {
    if found_index != null { continue }
    if !index.unique or index.filter != null or index.keys.len() != child_count { continue }
    var valid = true
    var positions: List[Int] = []
    var mapped: List[Int] = []
    var collations: List[value.Collation] = []
    var affinities: List[value.Affinity] = []
    if fk.parent_columns.len() == 0 {
      var is_primary = false
      match cat.origins.get(ascii_fold(index.name)) {
        Ok(origin) => { is_primary = origin == "pk" },
        Err(_) => {},
      }
      if !is_primary { valid = false }
      if valid {
        var i = 0
        while i < child_count and valid {
          let key_col = index.keys[i].column
          if key_col == null {
            valid = false
          } else {
            let pos = key_col ?? 0
            positions += [pos]
            let parent_col = parent.columns[pos]
            collations += [parent_col.collation]
            affinities += [column_affinity(parent, parent_col)]
            mapped += [child_positions[i]]
          }
          i += 1
        }
      }
    } else {
      var i = 0
      while i < child_count and valid {
        let key = index.keys[i]
        let key_col = key.column
        if key_col == null {
          valid = false
        } else {
          let parent_pos = key_col ?? 0
          let parent_col = parent.columns[parent_pos]
          if key.collation != parent_col.collation {
            valid = false
          } else {
            let parent_name = parent_col.definition.name
            var matched: Int? = null
            var j = 0
            while j < fk.parent_columns.len() and matched == null {
              if ident_eq(fk.parent_columns[j], parent_name) {
                matched = j
              }
              j += 1
            }
            if matched == null {
              valid = false
            } else {
              positions += [parent_pos]
              mapped += [child_positions[matched ?? 0]]
              collations += [parent_col.collation]
              affinities += [column_affinity(parent, parent_col)]
            }
          }
        }
        i += 1
      }
    }
    if valid {
      found_index = index
      found_positions = positions
      found_child_positions = mapped
      found_collations = collations
      found_affinities = affinities
    }
  }
  let index = found_index
  if index == null {
    return Err(mismatch_error(child.name, fk.table))
  }
  let resolved = ResolvedFk(
    child: child,
    parent: parent,
    parent_reference: fk.table,
    child_positions: found_child_positions,
    parent_positions: found_positions,
    collations: found_collations,
    affinities: found_affinities,
    using_rowid: false,
    on_delete: fk.on_delete,
    on_update: fk.on_update,
    deferred: fk.deferred,
  )
  Ok(resolved)
}

proc resolve_child_fks(cat: catalog.Catalog, table: schema.Table) -> Result[List[ResolvedFk], failure.DbError> {
  var out: List[ResolvedFk] = []
  for fk in raw_foreign_keys(table) {
    out += [resolve_one_fk(cat, table, fk)?]
  }
  Ok(out)
}

proc resolve_referencing_fks(cat: catalog.Catalog, parent: schema.Table) -> Result[List[ResolvedFk], failure.DbError> {
  var out: List[ResolvedFk] = []
  for {key: ignored, value: child} in cat.schema.tables {
    for fk in raw_foreign_keys(child) {
      if ident_eq(fk.table, parent.name) {
        out += [resolve_one_fk(cat, child, fk)?]
      }
    }
  }
  Ok(out)
}

pure table_by_name(cat: catalog.Catalog, name: Str) -> Result[schema.Table, failure.DbError] {
  let key = ascii_fold(name)
  match cat.schema.tables.get(key) {
    Ok(table) => Ok(table),
    Err(_) => Err(failure.DbError.Corrupt(page: 1, message: "foreign key target table vanished: " + name)),
  }
}

proc find_parent_rows_raw(snapshot: cpage.Snapshot, parent: schema.Table, cap: Int) -> Result[List[schema.Row], failure.DbError> {
  scan_table(snapshot, parent, cap)
}

pure raw_key_from_row(table: schema.Table, row: schema.Row, positions: List[Int]) -> List[value.Value] {
  var out: List[value.Value] = []
  for pos in positions {
    if pos >= 0 and pos < row.values.len() {
      out += [row.values[pos]]
    } else {
      out += [value.SqlNull]
    }
  }
  out
}

pure key_has_null(items: List[value.Value]) -> Bool {
  for item in items {
    match item {
      value.SqlNull => return true,
      else => {},
    }
  }
  false
}

pure child_key_raw(row: schema.Row, fk: ResolvedFk) -> List[value.Value] {
  raw_key_from_row(fk.child, row, fk.child_positions)
}

pure normalize_child_key(raw: List[value.Value], fk: ResolvedFk) -> List[value.Value] {
  var out: List[value.Value] = []
  var i = 0
  while i < raw.len() {
    out += [affinity.apply_for_storage(fk.affinities[i], raw[i])]
    i += 1
  }
  out
}

pure keys_match(left: List[value.Value], right: List[value.Value], collations: List[value.Collation]) -> Bool {
  if left.len() != right.len() { return false }
  var i = 0
  while i < left.len() {
    let order = ordering.compare_values(left[i], right[i], collations[i])
    if order != 0 { return false }
    i += 1
  }
  true
}

proc parent_exists_in(snapshot: cpage.Snapshot, fk: ResolvedFk, raw_child_key: List[value.Value], cap: Int) -> Result[Bool, failure.DbError> {
  if key_has_null(raw_child_key) { return Ok(true) }
  let normalized = normalize_child_key(raw_child_key, fk)
  let parent_rows = find_parent_rows_raw(snapshot, fk.parent, cap)?
  for parent_row in parent_rows {
    let parent_key = raw_key_from_row(fk.parent, parent_row, fk.parent_positions)
    if key_has_null(parent_key) { continue }
    if keys_match(normalized, parent_key, fk.collations) {
      return Ok(true)
    }
  }
  Ok(false)
}

proc child_rows_matching_key(snapshot: cpage.Snapshot, fk: ResolvedFk, raw_parent_key: List[value.Value], cap: Int) -> Result[List[schema.Row], failure.DbError> {
  var out: List[schema.Row] = []
  if key_has_null(raw_parent_key) { return Ok(out) }
  let rows = scan_table(snapshot, fk.child, cap)?
  for row in rows {
    let raw_child = child_key_raw(row, fk)
    if key_has_null(raw_child) { continue }
    let normalized = normalize_child_key(raw_child, fk)
    if keys_match(normalized, raw_parent_key, fk.collations) {
      out += [row]
    }
  }
  Ok(out)
}

pure row_ref_of(table: schema.Table, row: schema.Row, pk_positions: List[Int]) -> RowRef {
  if !table.body.without_rowid {
    return RowRef(rowid: row.rowid, pk_values: [])
  }
  var pk_values: List[value.Value] = []
  for pos in pk_positions {
    if pos >= 0 and pos < row.values.len() {
      pk_values += [row.values[pos]]
    } else {
      pk_values += [value.SqlNull]
    }
  }
  RowRef(rowid: null, pk_values: pk_values)
}

proc check_child_after_update(current: cpage.Snapshot, fkenv: FkEnv, table: schema.Table, new_row: schema.Row, modified_columns: List[Int], rowid_modified: Bool) -> Result[Unit, failure.DbError> {
  let fks = resolve_child_fks(fkenv.cat, table)?
  for fk in fks {
    var affected = false
    for pos in fk.child_positions {
      if contains_int(modified_columns, pos) { affected = true }
    }
    if rowid_modified and table.rowid_alias != null {
      if contains_int(fk.child_positions, table.rowid_alias ?? -1) { affected = true }
    }
    if !affected { continue }
    if fk.deferred or fkenv.defer_all { continue }
    let raw = child_key_raw(new_row, fk)
    if key_has_null(raw) { continue }
    let exists = parent_exists_in(current, fk, raw, fkenv.max_payload)?
    if !exists {
      return Err(foreign_key_failed())
    }
  }
  Ok(())
}

pure raw_fk_parent_columns(table: schema.Table, cat: catalog.Catalog, fk: ast.ForeignKey) -> List[Int] {
  var out: List[Int] = []
  if fk.parent_columns.len() > 0 {
    for name in fk.parent_columns {
      let pos = column_position_by_name(table, name)
      if pos != null { out += [pos ?? -1] }
    }
  } else {
    if table.rowid_alias != null {
      out += [table.rowid_alias ?? 0]
    } else {
      for index in table.indexes {
        match cat.origins.get(ascii_fold(index.name)) {
          Ok(origin) => {
            if origin == "pk" {
              for key in index.keys {
                let pos = key.column ?? -1
                if pos >= 0 and !contains_int(out, pos) { out += [pos] }
              }
            }
          },
          Err(_) => {},
        }
      }
    }
  }
  out
}

pure raw_fk_child_columns(table: schema.Table, fk: ast.ForeignKey) -> List[Int] {
  var out: List[Int] = []
  for name in fk.columns {
    let pos = column_position_by_name(table, name)
    if pos != null { out += [pos ?? -1] }
  }
  out
}

pure raw_fk_columns_affected(positions: List[Int], modified_columns: List[Int], rowid_modified: Bool, table: schema.Table) -> Bool {
  for pos in positions {
    if contains_int(modified_columns, pos) { return true }
    if rowid_modified and table.rowid_alias != null and pos == (table.rowid_alias ?? -1) { return true }
  }
  false
}

proc relevant_referencing_fks(cat: catalog.Catalog, table: schema.Table, modified_columns: List[Int], rowid_modified: Bool) -> Result[List[ResolvedFk], failure.DbError> {
  var out: List[ResolvedFk] = []
  for {key: ignored, value: child} in cat.schema.tables {
    for fk in raw_foreign_keys(child) {
      if !ident_eq(fk.table, table.name) { continue }
      let parent_positions = raw_fk_parent_columns(table, cat, fk)
      if !raw_fk_columns_affected(parent_positions, modified_columns, rowid_modified, table) { continue }
      out += [resolve_one_fk(cat, child, fk)?]
    }
  }
  Ok(out)
}

proc apply_update_referencing(current_in: cpage.Snapshot, fkenv: FkEnv, table: schema.Table, old_row: schema.Row, new_row: schema.Row, modified_columns: List[Int], rowid_modified: Bool, depth: Int) -> Result[ActionResult, failure.DbError> {
  if depth > fkenv.max_depth {
    return Err(failure.DbError.Sql(message: "too many levels of trigger recursion"))
  }
  var current = current_in
  var actions = 0
  let referencing = relevant_referencing_fks(fkenv.cat, table, modified_columns, rowid_modified)?
  if referencing.len() > 0 {
    let all_referencing = resolve_referencing_fks(fkenv.cat, table)?
    let _ = all_referencing
  }
  for fk in referencing {
    let old_key = raw_key_from_row(table, old_row, fk.parent_positions)
    let new_key = raw_key_from_row(table, new_row, fk.parent_positions)
    if key_has_null(old_key) { continue }
    if keys_match(old_key, new_key, fk.collations) { continue }
    match fk.on_update {
      ast.Restrict => {
        if fkenv.defer_all { continue }
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        if matching.len() > 0 {
          return Err(restrict_failed())
        }
      },
      ast.Cascade => {
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          var values = clone_values(live.values)
          var modified: List[Int] = []
          var i = 0
          while i < fk.child_positions.len() {
            let child_pos = fk.child_positions[i]
            let parent_pos = fk.parent_positions[i]
            let new_parent_value = new_row.values[parent_pos] ?? value.SqlNull
            values[child_pos] = affinity.apply_for_storage(column_affinity(fk.child, fk.child.columns[child_pos]), new_parent_value)
            modified += [child_pos]
            i += 1
          }
          let rowid_modified = fk.child.rowid_alias != null and contains_int(modified, fk.child.rowid_alias ?? -1)
          let applied = update_action_row(current, fkenv, fk.child, live, values, modified, rowid_modified, depth + 1)?
          current = applied.snapshot
          actions += applied.actions
        }
      },
      ast.SetNull => {
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          var values = clone_values(live.values)
          var modified: List[Int] = []
          for child_pos in fk.child_positions {
            values[child_pos] = value.SqlNull
            modified += [child_pos]
          }
          let rowid_modified = fk.child.rowid_alias != null and contains_int(modified, fk.child.rowid_alias ?? -1)
          let applied = update_action_row(current, fkenv, fk.child, live, values, modified, rowid_modified, depth + 1)?
          current = applied.snapshot
          actions += applied.actions
        }
      },
      ast.SetDefault => {
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          var values = clone_values(live.values)
          var modified: List[Int] = []
          for child_pos in fk.child_positions {
            let column = fk.child.columns[child_pos]
            let default_raw = evaluate_default(column, fkenv.facts, fkenv.parameters, fkenv.limits)?
            values[child_pos] = affinity.apply_for_storage(column_affinity(fk.child, column), default_raw)
            modified += [child_pos]
          }
          let rowid_modified = fk.child.rowid_alias != null and contains_int(modified, fk.child.rowid_alias ?? -1)
          let applied = update_action_row(current, fkenv, fk.child, live, values, modified, rowid_modified, depth + 1)?
          current = applied.snapshot
          actions += applied.actions
        }
      },
      ast.NoAction => {},
    }
  }
  Ok(ActionResult(snapshot: current, actions: actions))
}

proc apply_delete_referencing(current_in: cpage.Snapshot, fkenv: FkEnv, table: schema.Table, old_row: schema.Row, depth: Int) -> Result[ActionResult, failure.DbError> {
  if depth > fkenv.max_depth {
    return Err(failure.DbError.Sql(message: "too many levels of trigger recursion"))
  }
  var current = current_in
  var actions = 0
  let referencing = resolve_referencing_fks(fkenv.cat, table)?
  for fk in referencing {
    let old_key = raw_key_from_row(table, old_row, fk.parent_positions)
    if key_has_null(old_key) { continue }
    match fk.on_delete {
      ast.Restrict => {
        if fkenv.defer_all { continue }
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        if matching.len() > 0 {
          return Err(restrict_failed())
        }
      },
      ast.Cascade => {
        validate_action_table(fkenv.cat, fk.child)?
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          let removed = delete_row_from(current, fk.child, live, fkenv.parameters, fkenv.facts, fkenv.limits)?
          let recurse = apply_delete_referencing(removed, fkenv, fk.child, live, depth + 1)?
          current = recurse.snapshot
          actions += 1 + recurse.actions
        }
      },
      ast.SetNull => {
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          var values = clone_values(live.values)
          var modified: List[Int] = []
          for child_pos in fk.child_positions {
            values[child_pos] = value.SqlNull
            modified += [child_pos]
          }
          let rowid_modified = fk.child.rowid_alias != null and contains_int(modified, fk.child.rowid_alias ?? -1)
          let applied = update_action_row(current, fkenv, fk.child, live, values, modified, rowid_modified, depth + 1)?
          current = applied.snapshot
          actions += applied.actions
        }
      },
      ast.SetDefault => {
        let matching = child_rows_matching_key(current, fk, old_key, fkenv.max_payload)?
        let pk_positions = identity_positions(fk.child)?
        for child_row in matching {
          let ref = row_ref_of(fk.child, child_row, pk_positions)
          let maybe_current = find_row_in(current, fk.child, ref, fkenv.max_payload)?
          if maybe_current == null { continue }
          let live = maybe_current ?? child_row
          var values = clone_values(live.values)
          var modified: List[Int] = []
          for child_pos in fk.child_positions {
            let column = fk.child.columns[child_pos]
            let default_raw = evaluate_default(column, fkenv.facts, fkenv.parameters, fkenv.limits)?
            values[child_pos] = affinity.apply_for_storage(column_affinity(fk.child, column), default_raw)
            modified += [child_pos]
          }
          let rowid_modified = fk.child.rowid_alias != null and contains_int(modified, fk.child.rowid_alias ?? -1)
          let applied = update_action_row(current, fkenv, fk.child, live, values, modified, rowid_modified, depth + 1)?
          current = applied.snapshot
          actions += applied.actions
        }
      },
      ast.NoAction => {},
    }
  }
  Ok(ActionResult(snapshot: current, actions: actions))
}

proc update_action_row(snapshot: cpage.Snapshot, fkenv: FkEnv, table: schema.Table, old_row: schema.Row, new_values_in: List[value.Value], modified_columns: List[Int], rowid_modified: Bool, depth: Int) -> Result[ActionResult, failure.DbError> {
  if depth > fkenv.max_depth {
    return Err(failure.DbError.Sql(message: "too many levels of trigger recursion"))
  }
  validate_action_table(fkenv.cat, table)?
  var values = clone_values(new_values_in)
  var new_rowid: Int? = old_row.rowid
  if !table.body.without_rowid {
    if table.rowid_alias != null {
      let alias_pos = table.rowid_alias ?? 0
      var alias_value = values[alias_pos]
      if rowid_modified or contains_int(modified_columns, alias_pos) {
        alias_value = affinity.apply_for_storage(value.IntegerAffinity, alias_value)
      }
      match alias_value {
        value.SqlInt(number) => {
          new_rowid = number
          values[alias_pos] = value.SqlInt(number)
        },
        else => {
          if rowid_modified or contains_int(modified_columns, alias_pos) {
            return Err(failure.DbError.Mismatch(message: "datatype mismatch"))
          }
        },
      }
    }
  } else {
    new_rowid = null
  }
  let origins = fkenv.cat.origins
  let pk_columns = primary_key_columns(table, origins)
  check_not_null(table, pk_columns, values)?
  let has_checks = table_has_checks(table)
  if table.body.strict and has_checks {
    check_strict(table, values)?
  }
  let scope = table_scope(table, table.name)
  let check_extended = extended_row(values, new_rowid, table.body.without_rowid)
  if has_checks {
    check_table_checks(table, scope, check_extended, fkenv.facts, fkenv.parameters, fkenv.limits)?
  }
  let deleted = delete_row_from(snapshot, table, old_row, fkenv.parameters, fkenv.facts, fkenv.limits)?
  let new_rowid_value = new_rowid ?? 0
  if !table.body.without_rowid {
    check_rowid_conflict(deleted, table, new_rowid_value, fkenv.max_payload)?
  }
  if table.body.strict and !has_checks {
    check_strict(table, values)?
  }
  check_unique_indexes_reverse(deleted, table, values, new_rowid, origins, fkenv.parameters, fkenv.facts, fkenv.limits, fkenv.max_payload)?
  let inserted = insert_row_into(deleted, table, values, new_rowid, fkenv.parameters, fkenv.facts, fkenv.limits)?
  let new_row = schema.Row(rowid: new_rowid, values: values)
  check_child_after_update(inserted, fkenv, table, new_row, modified_columns, rowid_modified)?
  let recurse = apply_update_referencing(inserted, fkenv, table, old_row, new_row, modified_columns, rowid_modified, depth + 1)?
  Ok(ActionResult(snapshot: recurse.snapshot, actions: 1 + recurse.actions))
}

proc play_change(current_in: cpage.Snapshot, fkenv: FkEnv, change: RowChange, depth: Int) -> Result[ActionResult, failure.DbError> {
  let table = table_by_name(fkenv.cat, change.table)?
  match change.kind {
    TouchInsert => Ok(ActionResult(snapshot: current_in, actions: 0)),
    TouchDelete => apply_delete_referencing(current_in, fkenv, table, change.old_row, depth),
    TouchUpdate => apply_update_referencing(current_in, fkenv, table, change.old_row, change.new_row, change.modified_columns, change.rowid_modified, depth),
  }
}

pure change_is_update_fk_affected(change: RowChange, fk: ResolvedFk, table: schema.Table) -> Bool {
  for pos in fk.child_positions {
    if contains_int(change.modified_columns, pos) { return true }
  }
  if change.rowid_modified and table.rowid_alias != null {
    if contains_int(fk.child_positions, table.rowid_alias ?? -1) { return true }
  }
  false
}

proc check_touched_updates(current: cpage.Snapshot, fkenv: FkEnv, changes: List[RowChange], include_deferred: Bool) -> Result[Unit, failure.DbError> {
  for change in changes {
    if change.kind != TouchUpdate { continue }
    let table = table_by_name(fkenv.cat, change.table)?
    let pk_positions = identity_positions(table)?
    let target = row_ref_of(table, change.new_row, pk_positions)
    let found = find_row_in(current, table, target, fkenv.max_payload)?
    if found == null { continue }
    let row = found ?? change.new_row
    let fks = resolve_child_fks(fkenv.cat, table)?
    for fk in fks {
      let active_deferred = fk.deferred or fkenv.defer_all
      if active_deferred != include_deferred { continue }
      if !change_is_update_fk_affected(change, fk, table) { continue }
      let raw = child_key_raw(row, fk)
      if key_has_null(raw) { continue }
      let exists = parent_exists_in(current, fk, raw, fkenv.max_payload)?
      if !exists {
        return Err(foreign_key_failed())
      }
    }
  }
  Ok(())
}

proc violation_signature(table: schema.Table, row: schema.Row, fk: ResolvedFk, pk_positions: List[Int]) -> Str {
  var parts: List[Str] = []
  if !table.body.without_rowid {
    parts += ["r" + f"{row.rowid ?? 0}"]
  } else {
    var i = 0
    while i < pk_positions.len() {
      let pos = pk_positions[i]
      if pos >= 0 and pos < row.values.len() {
        parts += [value_signature(row.values[pos])]
      } else {
        parts += ["n"]
      }
      i += 1
    }
  }
  parts += ["|"]
  let raw = child_key_raw(row, fk)
  for item in raw {
    parts += [value_signature(item)]
  }
  parts.join(",")
}

proc check_diff(before: cpage.Snapshot, after: cpage.Snapshot, cat: catalog.Catalog, limits: transaction.Limits, include_immediate: Bool, include_deferred: Bool, defer_all: Bool) -> Result[Unit, failure.DbError> {
  let cap = max_payload_of(limits)
  for {key: ignored, value: child} in cat.schema.tables {
    let fks = match resolve_child_fks(cat, child) {
      Ok(found) => found,
      Err(failure.DbError.Sql {..}) => { continue },
      Err(error) => { return Err(error) },
    }
    if fks.len() == 0 { continue }
    let pk_positions = identity_positions(child)?
    var after_rows: List[schema.Row] = []
    var before_rows: List[schema.Row] = []
    var after_loaded = false
    var before_loaded = false
    for fk in fks {
      let active_deferred = fk.deferred or defer_all
      if active_deferred and !include_deferred { continue }
      if !active_deferred and !include_immediate { continue }
      if !after_loaded {
        after_rows = scan_table(after, child, cap)?
        after_loaded = true
      }
      if !before_loaded {
        before_rows = scan_table(before, child, cap)?
        before_loaded = true
      }
      let parent_after = scan_table(after, fk.parent, cap)?
      let parent_before = scan_table(before, fk.parent, cap)?
      var before_violations: Map[Bool] = {}
      for row in before_rows {
        let raw = child_key_raw(row, fk)
        if key_has_null(raw) { continue }
        let normalized = normalize_child_key(raw, fk)
        var found = false
        for parent_row in parent_before {
          let pkey = raw_key_from_row(fk.parent, parent_row, fk.parent_positions)
          if key_has_null(pkey) { continue }
          if keys_match(normalized, pkey, fk.collations) {
            found = true
            break
          }
        }
        if !found {
          let sig = violation_signature(child, row, fk, pk_positions)
          before_violations[sig] = true
        }
      }
      for row in after_rows {
        let raw = child_key_raw(row, fk)
        if key_has_null(raw) { continue }
        let normalized = normalize_child_key(raw, fk)
        var found = false
        for parent_row in parent_after {
          let pkey = raw_key_from_row(fk.parent, parent_row, fk.parent_positions)
          if key_has_null(pkey) { continue }
          if keys_match(normalized, pkey, fk.collations) {
            found = true
            break
          }
        }
        if !found {
          let sig = violation_signature(child, row, fk, pk_positions)
          match before_violations.get(sig) {
            Ok(_) => {},
            Err(_) => {
              return Err(foreign_key_failed())
            },
          }
        }
      }
    }
  }
  Ok(())
}

## Validates the foreign key definitions a statement touches at prepare time, reporting missing parent tables and foreign key mismatches before execution.
export proc validate_touch(cat: catalog.Catalog, touch: StatementTouch) -> Result[Unit, failure.DbError> {
  let table = table_by_name(cat, touch.table)?
  match touch.kind {
    TouchInsert => {
      let child_fks = resolve_child_fks(cat, table)?
      let _ = child_fks
      if touch.multiwrite {
        let referencing = resolve_referencing_fks(cat, table)?
        let _ = referencing
      }
      Ok(())
    },
    TouchDelete => {
      let child_fks = resolve_child_fks(cat, table)?
      let _ = child_fks
      let referencing = resolve_referencing_fks(cat, table)?
      let _ = referencing
      Ok(())
    },
    TouchUpdate => {
      for fk in raw_foreign_keys(table) {
        let positions = raw_fk_child_columns(table, fk)
        if !raw_fk_columns_affected(positions, touch.modified_columns, touch.rowid_modified, table) { continue }
        let _ = resolve_one_fk(cat, table, fk)?
      }
      let referencing = relevant_referencing_fks(cat, table, touch.modified_columns, touch.rowid_modified)?
      if referencing.len() > 0 {
        let all_referencing = resolve_referencing_fks(cat, table)?
        let _ = all_referencing
      }
      Ok(())
    },
  }
}

## The snapshot after foreign key enforcement, the number of rows changed by foreign key actions, and the deferred violations created and resolved by the statement.
export type Enforced = {snapshot: cpage.Snapshot, action_changes: Int, deferred_created: Int, deferred_resolved: Int}

## A rejected statement, with deferred_commit true when the rejection came from the implicit commit of an autocommit statement's deferred constraints.
export error FkEnforcementError = Rejected(cause: failure.DbError, deferred_commit: Bool)

## Returns the snapshot after enforcing all foreign key effects of one statement over the changes it reports, with the count of rows changed by actions.
export proc enforce_statement(before: cpage.Snapshot, after: cpage.Snapshot, cat: catalog.Catalog, touch: StatementTouch, changes: List[RowChange], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, defer_all: Bool, explicit_transaction: Bool) -> Result[Enforced, FkEnforcementError] {
  match validate_touch(cat, touch) {
    Err(cause) => { return Err(FkEnforcementError.Rejected(cause: cause, deferred_commit: false)) },
    Ok(_) => {},
  }
  let fkenv = FkEnv(
    cat: cat,
    facts: facts,
    parameters: parameters,
    limits: limits,
    max_payload: max_payload_of(limits),
    defer_all: defer_all,
    max_depth: limits.trigger_depth,
  )
  var current = after
  var action_changes = 0
  for change in changes {
    let played = match play_change(current, fkenv, change, 0) {
      Ok(found) => found,
      Err(cause) => { return Err(FkEnforcementError.Rejected(cause: cause, deferred_commit: false)) },
    }
    current = played.snapshot
    action_changes += played.actions
  }
  match check_diff(before, current, cat, limits, true, false, defer_all) {
    Err(cause) => { return Err(FkEnforcementError.Rejected(cause: cause, deferred_commit: false)) },
    Ok(_) => {},
  }
  match check_touched_updates(current, fkenv, changes, false) {
    Err(cause) => { return Err(FkEnforcementError.Rejected(cause: cause, deferred_commit: false)) },
    Ok(_) => {},
  }
  let delta = match deferred_delta(before, current, cat, limits, defer_all, changes) {
    Ok(found) => found,
    Err(cause) => { return Err(FkEnforcementError.Rejected(cause: cause, deferred_commit: false)) },
  }
  if !explicit_transaction and delta.created != 0 {
    return Err(FkEnforcementError.Rejected(cause: foreign_key_failed(), deferred_commit: true))
  }
  Ok(Enforced(snapshot: current, action_changes: action_changes, deferred_created: delta.created, deferred_resolved: delta.resolved))
}

## Reports whether any deferred foreign key violation is pending, as SQLite checks its constraint counters at COMMIT and a transaction-ending RELEASE.
export proc check_pending(pending: Int) -> Result[Unit, failure.DbError> {
  if pending != 0 { return Err(foreign_key_failed()) }
  Ok(())
}

## Violations created and resolved between two snapshots for deferred-active foreign keys, matching the pending constraint count SQLite tracks per statement.
export type ViolationDelta = {created: Int, resolved: Int}

proc violation_signatures(snapshot: cpage.Snapshot, child: schema.Table, fk: ResolvedFk, pk_positions: List[Int], cap: Int) -> Result[Map[Bool], failure.DbError> {
  var out: Map[Bool] = {}
  let rows = scan_table(snapshot, child, cap)?
  let parent_rows = scan_table(snapshot, fk.parent, cap)?
  for row in rows {
    let raw = child_key_raw(row, fk)
    if key_has_null(raw) { continue }
    let normalized = normalize_child_key(raw, fk)
    var found = false
    for parent_row in parent_rows {
      let pkey = raw_key_from_row(fk.parent, parent_row, fk.parent_positions)
      if key_has_null(pkey) { continue }
      if keys_match(normalized, pkey, fk.collations) {
        found = true
        break
      }
    }
    if !found {
      out[violation_signature(child, row, fk, pk_positions)] = true
    }
  }
  Ok(out)
}

## Counts violations created and resolved by one statement for foreign keys whose checks are deferred by the schema or by PRAGMA defer_foreign_keys, including a violation a statement resolves then recreates with the same row signature; SQLite applies the resolve before the recreate and skips it when no violation is pending.
export proc deferred_delta(before: cpage.Snapshot, after: cpage.Snapshot, cat: catalog.Catalog, limits: transaction.Limits, defer_all: Bool, changes: List[RowChange]) -> Result[ViolationDelta, failure.DbError] {
  let cap = max_payload_of(limits)
  var created = 0
  var resolved = 0
  for {key: ignored, value: child} in cat.schema.tables {
    let fks = match resolve_child_fks(cat, child) {
      Ok(found) => found,
      Err(failure.DbError.Sql {..}) => { continue },
      Err(error) => { return Err(error) },
    }
    if fks.len() == 0 { continue }
    let pk_positions = identity_positions(child)?
    for fk in fks {
      if !(fk.deferred or defer_all) { continue }
      let before_set = violation_signatures(before, child, fk, pk_positions, cap)?
      let after_set = violation_signatures(after, child, fk, pk_positions, cap)?
      for {key: signature, value: present} in after_set {
        let _ = present
        match before_set.get(signature) {
          Ok(_) => {},
          Err(_) => { created += 1 },
        }
      }
      for {key: signature, value: present} in before_set {
        let _ = present
        match after_set.get(signature) {
          Ok(_) => {},
          Err(_) => { resolved += 1 },
        }
      }
      var touched: Map[Bool] = {}
      for change in changes {
        if change.table != child.name { continue }
        match change.kind {
          TouchInsert => {
            let signature = violation_signature(child, change.new_row, fk, pk_positions)
            if pair_present(before_set, after_set, signature) { touched[signature] = true }
          },
          TouchDelete => {
            let signature = violation_signature(child, change.old_row, fk, pk_positions)
            if pair_present(before_set, after_set, signature) { touched[signature] = true }
          },
          TouchUpdate => {
            if !change_is_update_fk_affected(change, fk, child) { continue }
            let old_signature = violation_signature(child, change.old_row, fk, pk_positions)
            let new_signature = violation_signature(child, change.new_row, fk, pk_positions)
            if old_signature == new_signature and pair_present(before_set, after_set, old_signature) {
              touched[old_signature] = true
            }
          },
        }
      }
      for {key: signature, value: present} in touched {
        let _ = signature
        let _ = present
        created += 1
        resolved += 1
      }
    }
  }
  Ok(ViolationDelta(created: created, resolved: resolved))
}

pure pair_present(before_set: Map[Bool], after_set: Map[Bool], signature: Str) -> Bool {
  match before_set.get(signature) {
    Ok(_) => {},
    Err(_) => { return false },
  }
  match after_set.get(signature) {
    Ok(_) => true,
    Err(_) => false,
  }
}

## A foreign key violation reported by PRAGMA foreign_key_check. WITHOUT ROWID rows report rowid 0.
export type ForeignKeyViolation = {table: Str, rowid: Int?, parent: Str, fkid: Int}

## Returns the violations present in one snapshot as {table, rowid, parent, fkid} rows for PRAGMA foreign_key_check.
export proc check_database(snapshot: cpage.Snapshot, cat: catalog.Catalog, limits: transaction.Limits) -> Result[List[ForeignKeyViolation], failure.DbError> {
  let cap = max_payload_of(limits)
  var out: List[ForeignKeyViolation] = []
  for {key: ignored, value: child} in cat.schema.tables {
    let fks = resolve_child_fks(cat, child)?
    if fks.len() == 0 { continue }
    let rows = scan_table(snapshot, child, cap)?
    var fkid = 0
    for fk in fks {
      let parent_rows = scan_table(snapshot, fk.parent, cap)?
      for row in rows {
        let raw = child_key_raw(row, fk)
        if key_has_null(raw) { continue }
        let normalized = normalize_child_key(raw, fk)
        var found = false
        for parent_row in parent_rows {
          let pkey = raw_key_from_row(fk.parent, parent_row, fk.parent_positions)
          if key_has_null(pkey) { continue }
          if keys_match(normalized, pkey, fk.collations) {
            found = true
            break
          }
        }
        if !found {
          out += [ForeignKeyViolation(table: child.name, rowid: row.rowid, parent: fk.parent_reference, fkid: fkid)]
        }
      }
      fkid += 1
    }
  }
  Ok(out)
}

## Builds the change record of an inserted row.
export pure inserted_change(table: Str, row: schema.Row) -> RowChange {
  RowChange(kind: TouchInsert, table: table, old_row: schema.Row(rowid: null, values: []), new_row: row, modified_columns: [], rowid_modified: false)
}

## Builds the change record of a deleted row.
export pure deleted_change(table: Str, row: schema.Row) -> RowChange {
  RowChange(kind: TouchDelete, table: table, old_row: row, new_row: schema.Row(rowid: null, values: []), modified_columns: [], rowid_modified: false)
}

## Builds the change record of an updated row.
export pure updated_change(table: Str, old_row: schema.Row, new_row: schema.Row, modified_columns: List[Int], rowid_modified: Bool) -> RowChange {
  RowChange(kind: TouchUpdate, table: table, old_row: old_row, new_row: new_row, modified_columns: modified_columns, rowid_modified: rowid_modified)
}
