##! Conflict resolution for INSERT, UPDATE and DELETE over a snapshot: statement and constraint ON CONFLICT algorithms (ROLLBACK, ABORT, FAIL, IGNORE, REPLACE), REPLACE row selection and deletion, NOT NULL replacement by default values, upsert targets, DO NOTHING and DO UPDATE with WHERE and excluded, and BEFORE, AFTER and INSTEAD OF trigger programs with WHEN, NEW, OLD, RAISE, changes and last rowid scoping, recursive triggers per PRAGMA recursive_triggers and limits.trigger_depth. A failed statement fails with the connection it leaves behind so FAIL partial changes and ROLLBACK transaction rollback stay readable; validation failures and unsupported features fail before any change.

use src.api.pragma as pragma
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.fts.sql as fts_sql
use src.rel.dml.foreign_key as foreign_key
use src.rel.dml.trigger as trig
use src.rel.expr as rel_expr
use src.rel.query.core as query
use src.rel.query.cte as cte
use src.rel.query.group as grouping
use src.rel.row_expr as row_expr
use src.rel.query.fast_expr as fast_expr
use src.rel.query.functions as function_dispatch
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index as index_tree
use src.storage.tree.index_write
use src.storage.tree.table as table_tree
use src.storage.tree.table_write
use src.storage.tree.types as tree

## Failure that keeps the resulting connection: FAIL leaves the rows changed before the violation, ROLLBACK leaves the transaction rolled back; validation failures leave the connection untouched.
export error DmlFailure = Failed(connection: conn.Connection, cause: failure.DbError)


const MAX_ROWID = 9223372036854775807

type ColumnMapping = {column_sources: List[Int], rowid_source: Int?}

type ReturnItem = {name: Str, source: ReturnSource}
enum ReturnSource { ReturnColumn(Int), ReturnExpr(ast.Expr) }
type ReturnPlan = {names: List[Str], items: List[ReturnItem]}
enum ReturnPlanOption { NoReturnPlan, HasReturnPlan(ReturnPlan) }

type SequenceRow = {present: Bool, rowid: Int, value: Int}

enum ColumnResolution { ColumnFound(Int, Int, Bool), ColumnString, ColumnMissing }

pure max_payload(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
}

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

pure is_rowid_name(name: Str) -> Bool {
  let folded = ascii_fold(name)
  folded == "rowid" or folded == "_rowid_" or folded == "oid"
}

pure parse_collation(name: Str) -> Result[value.Collation, failure.DbError] {
  let folded = ascii_fold(name)
  if folded == "binary" {
    Ok(value.Binary)
  } else if folded == "nocase" {
    Ok(value.NoCase)
  } else if folded == "rtrim" {
    Ok(value.RTrim)
  } else {
    Err(failure.DbError.Sql(message: "no such collation sequence: " + name))
  }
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
    else => failure.DbError.Misuse(message: "unclassified insert error"),
  }
}

proc dispatch_scalar(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

enum AssignTarget { AssignColumn(Int), AssignRowid }
type CompiledAssignment = {targets: List[AssignTarget], expr: ast.Expr}
type TableSourcePlan = {scope: relation.Scope, rows: List[List[value.Value]]}
enum SourcePlan { NoSourcePlan, HasSourcePlan(TableSourcePlan) }
type NewRow = {rowid: Int?, values: List[value.Value], extended: List[value.Value], modified_columns: List[Int], rowid_modified: Bool}

proc check_unsupported_objects(cat: catalog.Catalog, table: schema.Table) -> Result[Unit, failure.DbError] {
  for {key: ignored, value: object} in cat.unsupported {
    if ident_eq(object.table, table.name) and (object.kind == "index" or object.kind == "trigger") {
      return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
    }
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

proc validate_table_indexes(table: schema.Table, cat: catalog.Catalog) -> Result[Unit, failure.DbError] {
  check_unsupported_objects(cat, table)?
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
  Ok(())
}

proc build_column_mapping(table: schema.Table, columns: List[Str]) -> Result[ColumnMapping, failure.DbError] {
  var sources: List[Int] = []
  for _ in range(table.columns.len()) {
    sources += [-1]
  }
  if columns.len() == 0 {
    var j = 0
    while j < table.columns.len() {
      if table.rowid_alias == null or j != (table.rowid_alias ?? -1) {
        sources[j] = j
      }
      j += 1
    }
    let rowid_source: Int? = table.rowid_alias
    return Ok(ColumnMapping(column_sources: sources, rowid_source: rowid_source))
  }
  var rowid_source: Int? = null
  var i = 0
  while i < columns.len() {
    let given = columns[i]
    var matched = -1
    var j = 0
    while j < table.columns.len() and matched < 0 {
      if ident_eq(table.columns[j].definition.name, given) {
        matched = j
      }
      j += 1
    }
    if matched >= 0 {
      if table.rowid_alias != null and matched == (table.rowid_alias ?? -1) {
        rowid_source = i
      } else if sources[matched] < 0 {
        sources[matched] = i
      }
    } else if !table.body.without_rowid and is_rowid_name(given) {
      rowid_source = i
    } else {
      return Err(failure.DbError.Sql(message: f"table {table.name} has no column named {given}"))
    }
    i += 1
  }
  Ok(ColumnMapping(column_sources: sources, rowid_source: rowid_source))
}

pure column_affinity(table: schema.Table, column: schema.Column) -> value.Affinity {
  row_expr.column_affinity(table, column)
}

pure table_scope(table: schema.Table, source_name: Str) -> relation.Scope {
  row_expr.table_scope(table, source_name)
}

pure column_qualifies(column: relation.ScopeColumn, reference: ast.ColumnRef) -> Bool {
  if reference.table != null {
    if column.source == null { return false }
    return ident_eq(column.source ?? "", reference.table ?? "")
  }
  true
}

pure column_display(reference: ast.ColumnRef) -> Str {
  if reference.schema != null {
    return f"{(reference.schema ?? "")}.{(reference.table ?? "")}.{reference.name}"
  }
  if reference.table != null {
    return f"{(reference.table ?? "")}.{reference.name}"
  }
  reference.name
}

pure resolve_column_ref(reference: ast.ColumnRef, scopes: List[relation.Scope]) -> Result[ColumnResolution, failure.DbError] {
  let schema_ok = reference.schema == null
  if schema_ok {
    var depth = 0
    while depth < scopes.len() {
      let scope = scopes[depth]
      var real_matches: List[Int] = []
      var rowid_matches: List[Int] = []
      var index = 0
      while index < scope.columns.len() {
        let column = scope.columns[index]
        if column_qualifies(column, reference) {
          if column.rowid {
            if is_rowid_name(reference.name) or ident_eq(column.name, reference.name) {
              rowid_matches += [index]
            }
          } else if ident_eq(column.name, reference.name) {
            real_matches += [index]
          }
        }
        index += 1
      }
      if real_matches.len() == 1 {
        return Ok(ColumnFound(depth, real_matches[0], false))
      }
      if real_matches.len() > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      if rowid_matches.len() == 1 {
        return Ok(ColumnFound(depth, rowid_matches[0], true))
      }
      if rowid_matches.len() > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      depth += 1
    }
  }
  if reference.double_quoted and reference.table == null and reference.schema == null {
    return Ok(ColumnString)
  }
  Ok(ColumnMissing)
}

proc resolve_column_ref_ctx(reference: ast.ColumnRef, scopes: List[relation.Scope], context: trig.TriggerContext) -> Result[ColumnResolution, failure.DbError] {
  if context.frame != null {
    match trig.check_frame_column(context.frame, reference) {
      Ok(handled) => if handled { return Ok(ColumnFound(0, 0, false)) },
      Err(error) => return Err(error),
    }
  }
  resolve_column_ref(reference, scopes)
}

proc with_frame_scopes(scopes: List[relation.Scope], context: trig.TriggerContext) -> List[relation.Scope] {
  scopes + trig.frame_scopes(context.frame)
}

proc with_frame_rows(rows: List[List[value.Value]], context: trig.TriggerContext) -> List[List[value.Value]] {
  rows + trig.frame_rows(context.frame)
}

proc validate_expr(expr: ast.Expr, scopes: List[relation.Scope]) -> Result[Unit, failure.DbError] {
  validate_expr_ctx(expr, scopes, trig.no_trigger_context())
}

proc validate_expr_ctx(expr: ast.Expr, scopes: List[relation.Scope], context: trig.TriggerContext) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Ok(()),
    ast.Column(reference) => {
      let resolved = resolve_column_ref_ctx(reference, scopes, context)?
      match resolved {
        ColumnFound(_, _, _) => Ok(()),
        ColumnString => Ok(()),
        ColumnMissing => Err(failure.DbError.Sql(message: "no such column: " + column_display(reference))),
      }
    },
    ast.Unary(_, inner) => validate_expr_ctx(inner, scopes, context),
    ast.Binary(op, left, right) => {
      let _ = op
      validate_expr_ctx(left, scopes, context)?
      validate_expr_ctx(right, scopes, context)
    },
    ast.Pattern(test) => {
      validate_expr_ctx(test.subject, scopes, context)?
      validate_expr_ctx(test.pattern, scopes, context)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_expr_ctx(inner, scopes, context)?
      }
      Ok(())
    },
    ast.Between(range) => {
      validate_expr_ctx(range.subject, scopes, context)?
      validate_expr_ctx(range.low, scopes, context)?
      validate_expr_ctx(range.high, scopes, context)
    },
    ast.In(test) => {
      validate_expr_ctx(test.subject, scopes, context)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_expr_ctx(item, scopes, context)?
          }
          Ok(())
        },
        ast.InSelect(_) => Ok(()),
        ast.InTable(_) => Ok(())
      }
    },
    ast.Collate(inner, name) => {
      let _ = parse_collation(name)?
      validate_expr_ctx(inner, scopes, context)
    },
    ast.Cast(inner, _) => validate_expr_ctx(inner, scopes, context),
    ast.Case(node) => {
      if node.subject != null {
        let subject = node.subject ?? ast.Literal(value.SqlNull)
        validate_expr_ctx(subject, scopes, context)?
      }
      for arm in node.arms {
        validate_expr_ctx(arm.condition, scopes, context)?
        validate_expr_ctx(arm.result, scopes, context)?
      }
      if node.otherwise != null {
        let other = node.otherwise ?? ast.Literal(value.SqlNull)
        validate_expr_ctx(other, scopes, context)?
      }
      Ok(())
    },
    ast.Function(call) => {
      for arg in call.args {
        validate_expr_ctx(arg, scopes, context)?
      }
      for term in call.order_by {
        validate_expr_ctx(term.expr, scopes, context)?
      }
      if call.filter != null {
        let filter = call.filter ?? ast.Literal(value.SqlNull)
        validate_expr_ctx(filter, scopes, context)?
      }
      let _ = function_dispatch.check_call(call.name, call.args.len(), call.star, call.distinct, call.order_by.len() > 0, call.filter != null, call.over != null)?
      Ok(())
    },
    ast.Exists(_) => Ok(()),
    ast.Scalar(_) => Ok(())
    ast.RowValue(items) => {
      for item in items {
        validate_expr_ctx(item, scopes, context)?
      }
      Ok(())
    },
    ast.Raise(_, _) => Err(failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program")),
  }
}

proc default_output_name(expr: ast.Expr, scope: relation.Scope, source_text: Str) -> Result[Str, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, [scope])? {
        ColumnFound(_, position, _) => Ok(scope.columns[position].name),
        ColumnString => Ok("\"" + reference.name.replace("\"", with: "\"\"") + "\""),
        ColumnMissing => Ok(source_text),
      }
    },
    else => Ok(source_text),
  }
}

proc compile_returning(table: schema.Table, scope: relation.Scope, columns: List[ast.OutputColumn]) -> Result[ReturnPlan, failure.DbError] {
  var items: List[ReturnItem] = []
  var names: List[Str] = []
  for column in columns {
    match column {
      ast.AllColumns => {
        let scope_columns = scope.columns
        var index = 0
        while index < scope_columns.len() {
          let sc = scope_columns[index]
          if !sc.rowid and !sc.hidden {
            items += [ReturnItem(name: sc.name, source: ReturnColumn(index))]
            names += [sc.name]
          }
          index += 1
        }
      },
      ast.TableColumns(_) => {
        return Err(failure.DbError.Sql(message: "RETURNING may not use \"TABLE.*\" wildcards"))
      },
      ast.Output(out) => {
        let _ = validate_expr(out.expr, [scope])?
        let name = if out.alias != null {
          out.alias ?? out.source_text
        } else {
          default_output_name(out.expr, scope, out.source_text)?
        }
        items += [ReturnItem(name: name, source: ReturnExpr(out.expr))]
        names += [name]
      },
    }
  }
  Ok(ReturnPlan(names: names, items: items))
}

pure with_snapshot(connection: conn.Connection, snapshot: cpage.Snapshot) -> conn.Connection {
  var next = connection
  next.snapshot = snapshot
  next
}

proc eval_returning(connection: conn.Connection, plan: ReturnPlan, scope: relation.Scope, row: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, with_clause: ast.WithClause?) -> Result[List[value.Value], failure.DbError> {
  var out: List[value.Value] = []
  for item in plan.items {
    match item.source {
      ReturnColumn(position) => { out += [row[position]] },
      ReturnExpr(expr) => {
        let computed = evaluate_expr_value(connection, expr, [scope], rows_of(row), parameters, facts, limits, with_clause)?
        out += [computed]
      },
    }
  }
  Ok(out)
}

pure rows_of(row: List[value.Value]) -> List[List[value.Value]] {
  let single: List[List[value.Value]] = [row]
  single
}

proc single_column_select(expr: ast.Expr, with_clause: ast.WithClause?) -> ast.Select {
  let columns: List[ast.OutputColumn] = [ast.Output(ast.OutputExpr(expr: expr, alias: null, source_text: ""))]
  let core = ast.SelectCore(distinct: false, columns: columns, source: null, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: with_clause, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

proc subquery_wrapper_select(inner: ast.Select, with_clause: ast.WithClause?) -> ast.Select {
  let columns: List[ast.OutputColumn] = [ast.AllColumns]
  let source: ast.Source = ast.FromSelect(ast.SelectSource(select: inner, alias: null))
  let core = ast.SelectCore(distinct: false, columns: columns, source: source, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: with_clause, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

proc cte_wrapper_select(name: Str, with_clause: ast.WithClause?) -> ast.Select {
  let columns: List[ast.OutputColumn] = [ast.AllColumns]
  let source: ast.Source = ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: name), alias: null, hint: ast.AnyIndex))
  let core = ast.SelectCore(distinct: false, columns: columns, source: source, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: with_clause, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

proc evaluate_expr_value(connection: conn.Connection, expr: ast.Expr, scopes: List[relation.Scope], rows: List[List[value.Value]], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, with_clause: ast.WithClause?) -> Result[value.Value, failure.DbError] {
  if with_clause == null {
    if !rel_expr.contains_subquery(expr) {
      let env = relation.Env(scopes: scopes, rows: rows, parameters: parameters, facts: facts, limits: limits)
      let operand = rel_expr.evaluate(expr, env, dispatch_scalar, no_subquery)?
      return Ok(operand.value)
    }
    let values = query.evaluate_over_rows(connection, expr, scopes, [rows], parameters)?
    return Ok(if values.len() > 0 { values[0] } else { value.SqlNull })
  }
  let env = relation.Env(scopes: scopes, rows: rows, parameters: parameters, facts: facts, limits: limits)
  if !rel_expr.contains_subquery(expr) {
    let operand = rel_expr.evaluate(expr, env, dispatch_scalar, no_subquery)?
    return Ok(operand.value)
  }
  let select = single_column_select(expr, with_clause)
  let cursor = query.run_select_scoped(connection, select, parameters, scopes, rows)?
  var result = value.SqlNull
  let attempt = try {
    for row in cursor.rows {
      if row.len() > 0 { result = row[0] }
      break
    }
    Ok(())
  }
  match attempt {
    Ok(_) => {},
    Err(error) => { return Err(to_db_error(error)) },
  }
  Ok(result)
}

proc compile_subquery_width(connection: conn.Connection, inner: ast.Select, scopes: List[relation.Scope], parameters: List[value.Value], with_clause: ast.WithClause?) -> Result[Int, failure.DbError] {
  let wrapper = subquery_wrapper_select(inner, with_clause)
  let cursor = query.run_select_scoped(connection, wrapper, parameters, scopes, [])?
  Ok(cursor.columns.len())
}

proc evaluate_row_subquery(connection: conn.Connection, inner: ast.Select, scopes: List[relation.Scope], rows: List[List[value.Value]], parameters: List[value.Value], with_clause: ast.WithClause?) -> Result[List[value.Value], failure.DbError] {
  let wrapper = subquery_wrapper_select(inner, with_clause)
  let cursor = query.run_select_scoped(connection, wrapper, parameters, scopes, rows)?
  let width = cursor.columns.len()
  var result: List[value.Value] = []
  for _ in range(width) { result += [value.SqlNull] }
  let attempt = try {
    for row in cursor.rows {
      var index = 0
      while index < width and index < row.len() {
        result[index] = row[index]
        index += 1
      }
      break
    }
    Ok(())
  }
  match attempt {
    Ok(_) => {},
    Err(error) => { return Err(to_db_error(error)) },
  }
  Ok(result)
}

proc collect_select_rows(cursor: conn.Cursor) -> Result[List[List[value.Value]], failure.DbError] {
  var out: List[List[value.Value]] = []
  let attempt = try {
    for row in cursor.rows {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

proc evaluate_default(column: schema.Column, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[value.Value, failure.DbError] {
  if column.definition.default_value == null {
    return Ok(value.SqlNull)
  }
  let expr = column.definition.default_value ?? ast.Literal(value.SqlNull)
  let scope = relation.Scope(columns: [])
  let env = relation.Env(scopes: [scope], rows: [[]], parameters: parameters, facts: facts, limits: limits)
  let operand = rel_expr.evaluate(expr, env, dispatch_scalar, no_subquery)?
  Ok(operand.value)
}

pure contains_int(items: List[Int], target: Int) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
}

pure contains_str(items: List[Str], target: Str) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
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

pure table_has_checks(table: schema.Table) -> Bool {
  if table.body.checks.len() > 0 { return true }
  for column in table.columns {
    if column.definition.checks.len() > 0 { return true }
  }
  false
}

pure index_column_names(table: schema.Table, index: schema.Index) -> Str {
  var parts: List[Str] = []
  for key in index.keys {
    if key.column == null {
      return "index '" + index.name + "'"
    }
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

proc insert_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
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

proc primary_key_parts(primary: schema.Index) -> List[ordering.KeyPart] {
  var parts: List[ordering.KeyPart] = []
  for key in primary.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  parts
}

proc primary_key_positions(primary: schema.Index) -> List[Int] {
  var positions: List[Int] = []
  for key in primary.keys {
    positions += [key.column ?? -1]
  }
  positions
}

proc insert_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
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

proc collect_value_rows(rows: Stream[List[value.Value]]) -> Result[List[List[value.Value]], failure.DbError] {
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

proc max_existing_rowid(snapshot: cpage.Snapshot, root: Int, max_payload: Int) -> Result[Int?, failure.DbError] {
  var found: Int? = null
  let attempt = try {
    for row in table_tree.scan(snapshot, root, tree.Backward, null, max_payload) {
      found = row.rowid
      break
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(found),
    Err(error) => Err(to_db_error(error)),
  }
}

proc sequence_table(cat: catalog.Catalog) -> Result[schema.Table, failure.DbError] {
  match cat.schema.tables.get("sqlite_sequence") {
    Ok(table) => {
      if table.body.without_rowid or table.columns.len() != 2 {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed sqlite_sequence table"))
      }
      return Ok(table)
    },
    Err(_) => Err(failure.DbError.Corrupt(page: 1, message: "malformed sqlite_sequence table")),
  }
}

proc load_sequence(snapshot: cpage.Snapshot, cat: catalog.Catalog, table_name: Str, max_payload: Int) -> Result[SequenceRow, failure.DbError] {
  let seq_table = sequence_table(cat)?
  let raw_rows = collect_table_rows(table_tree.scan(snapshot, seq_table.root_page, tree.Forward, null, max_payload))?
  let wanted = bytes.from_text(table_name)
  for item in raw_rows {
    let values = match record.decode(item.record) {
      Ok(decoded) => decoded,
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: seq_table.root_page, message: message)) },
      Err(error) => { return Err(error) },
    }
    if values.len() >= 2 {
      let matches = match values[0] {
        value.SqlText(data) => data == wanted,
        else => false,
      }
      if matches {
        let seq_value = match values[1] {
          value.SqlInt(number) => number,
          else => { return Err(failure.DbError.Corrupt(page: seq_table.root_page, message: "sqlite_sequence seq is not an integer")) },
        }
        return Ok(SequenceRow(present: true, rowid: item.rowid, value: seq_value))
      }
    }
  }
  Ok(SequenceRow(present: false, rowid: 0, value: 0))
}

proc collect_table_rows(rows: Stream[table_tree.TableRow]) -> Result[List[table_tree.TableRow], failure.DbError] {
  var out: List[table_tree.TableRow] = []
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

proc write_sequence(snapshot: cpage.Snapshot, cat: catalog.Catalog, table_name: Str, existing_rowid: Int?, value_number: Int, limits: transaction.Limits, max_payload: Int) -> Result[cpage.Snapshot, failure.DbError] {
  let seq_table = sequence_table(cat)?
  var rowid = 0
  var have = false
  if existing_rowid != null {
    rowid = existing_rowid ?? 0
    have = true
  }
  if !have {
    let maybe_max = max_existing_rowid(snapshot, seq_table.root_page, max_payload)?
    if maybe_max == null {
      rowid = 1
    } else {
      let top = maybe_max ?? 0
      if top == MAX_ROWID {
        return Err(failure.DbError.Full(message: "database or disk is full"))
      }
      rowid = top + 1
    }
  }
  let encoded = record.encode([value.SqlText(bytes.from_text(table_name)), value.SqlInt(value_number)])?
  table_write.insert(snapshot, seq_table.root_page, rowid, encoded, limits)
}

proc choose_autoincrement_rowid(max_present: Bool, max_rowid: Int, seq_value: Int) -> Result[Int, failure.DbError] {
  if max_present and max_rowid == MAX_ROWID {
    return Err(failure.DbError.Full(message: "database or disk is full"))
  }
  if seq_value == MAX_ROWID {
    return Err(failure.DbError.Full(message: "database or disk is full"))
  }
  var candidate = if max_present { max_rowid + 1 } else { 1 }
  if candidate <= seq_value {
    candidate = seq_value + 1
  }
  Ok(candidate)
}

proc choose_plain_rowid(snapshot: cpage.Snapshot, root: Int, max_present: Bool, max_rowid: Int, max_payload: Int) -> Result[Int, failure.DbError] {
  if !max_present { return Ok(1) }
  if max_rowid < MAX_ROWID { return Ok(max_rowid + 1) }
  var attempts = 0
  var state = 305419896
  while attempts < 100 {
    let next_one = (state * 1103515245 + 12345).word_and(2147483647)
    let next_two = (next_one * 1103515245 + 12345).word_and(2147483647)
    let combined = next_one.word_shl(31).word_or(next_two)
    let candidate = combined.word_and(4611686018427387903) + 1
    let found = table_tree.seek(snapshot, root, candidate, max_payload)?
    if found == null { return Ok(candidate) }
    state = next_two
    attempts += 1
  }
  Err(failure.DbError.Full(message: "database or disk is full"))
}

proc has_autoincrement(table: schema.Table) -> Bool {
  if table.body.without_rowid { return false }
  if table.rowid_alias == null { return false }
  let position = table.rowid_alias ?? 0
  table.columns[position].definition.autoincrement
}

pure insert_is_multiwrite(insert: ast.Insert, row_count: Int) -> Bool {
  if insert.conflict != ast.ConflictDefault { return true }
  if insert.upserts.len() > 0 { return true }
  if row_count > 1 { return true }
  match insert.source {
    ast.InsertSelect(select) => match select.body {
      ast.Values(rows) => rows.len() > 1,
      else => true,
    },
    ast.InsertDefaults => false,
  }
}

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc resolve_target(cat: catalog.Catalog, name: ast.TableName) -> Result[schema.Table, failure.DbError] {
  let schema_name = name.schema
  if schema_name != null and !ident_eq(schema_name ?? "", "main") {
    return Err(failure.DbError.Sql(message: "no such table: " + (schema_name ?? "") + "." + name.name))
  }
  let key = ascii_fold(name.name)
  if key == "sqlite_master" or key == "sqlite_schema" or key == "sqlite_temp_master" or key == "sqlite_temp_schema" {
    return Err(failure.DbError.Sql(message: "table sqlite_master may not be modified"))
  }
  match cat.unsupported.get(key) {
    Ok(object) => {
      if object.kind == "view" {
        return Err(failure.DbError.Sql(message: f"cannot modify {object.name} because it is a view"))
      }
      if object.kind == "table" {
        return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
      }
    },
    Err(_) => {},
  }
  match cat.schema.tables.get(key) {
    Ok(table) => { return Ok(table) },
    Err(_) => {},
  }
  match cat.schema.views.get(key) {
    Ok(view) => {
      return Err(failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view"))
    },
    Err(_) => {},
  }
  let display = if schema_name != null { (schema_name ?? "") + "." + name.name } else { name.name }
  Err(failure.DbError.Sql(message: "no such table: " + display))
}


proc resolve_update_target(cat: catalog.Catalog, name: ast.TableName, is_update: Bool) -> Result[schema.Table, failure.DbError] {
  let schema_name = name.schema
  if schema_name != null and !ident_eq(schema_name ?? "", "main") {
    return Err(failure.DbError.Sql(message: "no such table: " + (schema_name ?? "") + "." + name.name))
  }
  let key = ascii_fold(name.name)
  if key == "sqlite_master" or key == "sqlite_schema" or key == "sqlite_temp_master" or key == "sqlite_temp_schema" {
    return Err(failure.DbError.Sql(message: "table sqlite_master may not be modified"))
  }
  match cat.unsupported.get(key) {
    Ok(object) => {
      if object.kind == "view" {
        return Err(failure.DbError.Sql(message: f"cannot modify {object.name} because it is a view"))
      }
      if object.kind == "table" {
        return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
      }
    },
    Err(_) => {},
  }
  match cat.schema.tables.get(key) {
    Ok(table) => { return Ok(table) },
    Err(_) => {},
  }
  match cat.schema.views.get(key) {
    Ok(view) => {
      return Err(failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view"))
    },
    Err(_) => {},
  }
  let display = if schema_name != null { (schema_name ?? "") + "." + name.name } else { name.name }
  Err(failure.DbError.Sql(message: "no such table: " + display))
}

proc check_index_hint(hint: ast.IndexHint) -> Result[Unit, failure.DbError] {
  match hint {
    ast.AnyIndex => Ok(()),
    else => Err(failure.DbError.Unsupported(feature: "index hint", message: "index hints are not supported")),
  }
}

proc resolve_update_source_table(cat: catalog.Catalog, name: ast.TableName) -> Result[schema.Table, failure.DbError] {
  let schema_name = name.schema
  if schema_name != null and !ident_eq(schema_name ?? "", "main") {
    return Err(failure.DbError.Sql(message: "no such table: " + (schema_name ?? "") + "." + name.name))
  }
  let key = ascii_fold(name.name)
  if key == "sqlite_master" or key == "sqlite_schema" or key == "sqlite_temp_master" or key == "sqlite_temp_schema" {
    return Err(failure.DbError.Unsupported(feature: "system table", message: "system tables are not supported as an UPDATE FROM source"))
  }
  match cat.unsupported.get(key) {
    Ok(object) => {
      if object.kind == "view" {
        return Err(failure.DbError.Unsupported(feature: "view", message: f"view {object.name} is not supported as an UPDATE FROM source"))
      }
      if object.kind == "table" {
        return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
      }
    },
    Err(_) => {},
  }
  match cat.schema.tables.get(key) {
    Ok(table) => { return Ok(table) },
    Err(_) => {},
  }
  match cat.schema.views.get(key) {
    Ok(view) => {
      return Err(failure.DbError.Unsupported(feature: "view", message: f"view {view.name} is not supported as an UPDATE FROM source"))
    },
    Err(_) => {},
  }
  let display = if schema_name != null { (schema_name ?? "") + "." + name.name } else { name.name }
  Err(failure.DbError.Sql(message: "no such table: " + display))
}

proc delete_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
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

proc without_rowid_storage_values(table: schema.Table, row_values: List[value.Value]) -> Result[List[value.Value], failure.DbError] {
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

proc delete_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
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

proc collect_scan_rows(snapshot: cpage.Snapshot, table: schema.Table, max_payload: Int) -> Result[List[schema.Row], failure.DbError] {
  var out: List[schema.Row] = []
  let attempt = try {
    for row in catalog.scan_rows(snapshot, table, max_payload) {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

pure extended_row(values: List[value.Value], rowid: Int?, without_rowid: Bool) -> List[value.Value] {
  row_expr.extended_row(values, rowid, without_rowid)
}

type OutputMeta = {affinity: value.Affinity, collation: value.Collation}

pure empty_select() -> ast.Select {
  let columns: List[ast.OutputColumn] = []
  let core = ast.SelectCore(distinct: false, columns: columns, source: null, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

pure find_cte_in_clauses(clauses: List[ast.WithClause], name: Str) -> ast.Cte? {
  for clause in clauses {
    for table in clause.tables {
      if ident_eq(table.name, name) {
        let found: ast.Cte? = table
        return found
      }
    }
  }
  null
}

proc infer_expr_meta(expr: ast.Expr, scope: relation.Scope) -> OutputMeta {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, [scope]) {
        Ok(found) => match found {
          ColumnFound(_, position, is_rowid) => {
            if is_rowid {
              return OutputMeta(affinity: value.IntegerAffinity, collation: value.Binary)
            }
            let column = scope.columns[position]
            OutputMeta(affinity: column.affinity, collation: column.collation)
          },
          ColumnString => OutputMeta(affinity: value.NoAffinity, collation: value.Binary),
          ColumnMissing => OutputMeta(affinity: value.NoAffinity, collation: value.Binary),
        },
        Err(_) => OutputMeta(affinity: value.NoAffinity, collation: value.Binary),
      }
    },
    ast.Collate(inner, name) => {
      let base = infer_expr_meta(inner, scope)
      let parsed = match parse_collation(name) {
        Ok(found) => found,
        Err(_) => value.Binary,
      }
      OutputMeta(affinity: base.affinity, collation: parsed)
    },
    ast.Cast(inner, declared) => {
      let _ = inner
      OutputMeta(affinity: affinity.affinity_from_declared_type(bytes.from_text(declared)), collation: value.Binary)
    },
    else => OutputMeta(affinity: value.NoAffinity, collation: value.Binary),
  }
}

proc cte_declared_scope(names: List[Str], source_name: Str?) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  for name in names {
    columns += [relation.ScopeColumn(source: source_name, name: name, affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)]
  }
  relation.Scope(columns: columns)
}

proc infer_select_scope(cat: catalog.Catalog, clauses_in: List[ast.WithClause], select: ast.Select, source_name: Str?, depth: Int, active: List[Str]) -> relation.Scope {
  if depth > 12 { return relation.Scope(columns: []) }
  var clauses = clauses_in
  match select.with_clause {
    null => {},
    else => {
      let own = select.with_clause ?? ast.WithClause(recursive: false, tables: [])
      clauses = [own] + clauses
    },
  }
  match select.body {
    ast.Core(core) => {
      let src = infer_source_scope(cat, clauses, core.source, depth, active)
      var columns: List[relation.ScopeColumn] = []
      for output_column in core.columns {
        match output_column {
          ast.AllColumns => {
            for col in src.columns {
              if !col.rowid {
                columns += [relation.ScopeColumn(source: source_name, name: col.name, affinity: col.affinity, collation: col.collation, hidden: col.hidden, rowid: false)]
              }
            }
          },
          ast.TableColumns(qualifier) => {
            for col in src.columns {
              if !col.rowid and col.source != null and ident_eq(col.source ?? "", qualifier) {
                columns += [relation.ScopeColumn(source: source_name, name: col.name, affinity: col.affinity, collation: col.collation, hidden: col.hidden, rowid: false)]
              }
            }
          },
          ast.Output(out) => {
            let meta = infer_expr_meta(out.expr, src)
            var name = out.source_text
            if out.alias != null {
              name = out.alias ?? out.source_text
            } else {
              match out.expr {
                ast.Column(reference) => {
                  match resolve_column_ref(reference, [src]) {
                    Ok(found) => match found {
                      ColumnFound(_, position, _) => { name = src.columns[position].name },
                      ColumnString => { name = reference.name },
                      ColumnMissing => {},
                    },
                    Err(_) => {},
                  }
                },
                else => {},
              }
            }
            columns += [relation.ScopeColumn(source: source_name, name: name, affinity: meta.affinity, collation: meta.collation, hidden: false, rowid: false)]
          },
        }
      }
      relation.Scope(columns: columns)
    },
    ast.Values(rows) => {
      var columns: List[relation.ScopeColumn] = []
      if rows.len() > 0 {
        let first = rows[0]
        var index = 0
        while index < first.len() {
          let meta = infer_expr_meta(first[index], relation.Scope(columns: []))
          columns += [relation.ScopeColumn(source: source_name, name: f"column{index + 1}", affinity: meta.affinity, collation: meta.collation, hidden: false, rowid: false)]
          index += 1
        }
      }
      relation.Scope(columns: columns)
    },
    ast.Compound(op, left, right) => {
      let _ = op
      let _ = right
      let synthetic = ast.Select(with_clause: null, body: left, order_by: [], limit: null, offset: null)
      infer_select_scope(cat, clauses, synthetic, source_name, depth + 1, active)
    },
  }
}

proc infer_cte_scope(cat: catalog.Catalog, clauses: List[ast.WithClause], cte: ast.Cte, source_name: Str?, depth: Int, active: List[Str]) -> relation.Scope {
  let folded = ascii_fold(cte.name)
  if contains_str(active, folded) {
    return cte_declared_scope(cte.columns, source_name)
  }
  let body_select = match cte.body {
    ast.CteSelect(select) => select,
  }
  let body_scope = infer_select_scope(cat, clauses, body_select, source_name, depth + 1, active + [folded])
  if cte.columns.len() == 0 { return body_scope }
  var columns: List[relation.ScopeColumn] = []
  var index = 0
  while index < cte.columns.len() {
    if index < body_scope.columns.len() {
      let col = body_scope.columns[index]
      columns += [relation.ScopeColumn(source: source_name, name: cte.columns[index], affinity: col.affinity, collation: col.collation, hidden: false, rowid: false)]
    } else {
      columns += [relation.ScopeColumn(source: source_name, name: cte.columns[index], affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)]
    }
    index += 1
  }
  relation.Scope(columns: columns)
}

proc infer_source_scope(cat: catalog.Catalog, clauses: List[ast.WithClause], source: ast.Source?, depth: Int, active: List[Str]) -> relation.Scope {
  if source == null { return relation.Scope(columns: []) }
  if depth > 12 { return relation.Scope(columns: []) }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(ts) => {
      let alias_name = if ts.alias != null { ts.alias ?? ts.table.name } else { ts.table.name }
      if ts.table.schema == null {
        let matched = find_cte_in_clauses(clauses, ts.table.name)
        match matched {
          null => {},
          else => {
            let found = matched ?? ast.Cte(name: ts.table.name, columns: [], materialize: ast.MaterializeDefault, body: ast.CteSelect(empty_select()))
            return infer_cte_scope(cat, clauses, found, alias_name, depth + 1, active)
          },
        }
      }
      let key = ascii_fold(ts.table.name)
      match cat.schema.tables.get(key) {
        Ok(table) => return table_scope(table, alias_name),
        Err(_) => {},
      }
      match cat.schema.views.get(key) {
        Ok(view) => {
          let definition = view.definition
          let _ = definition
          return relation.Scope(columns: [])
        },
        Err(_) => {},
      }
      relation.Scope(columns: [])
    },
    ast.FromSelect(ss) => infer_select_scope(cat, clauses, ss.select, ss.alias, depth + 1, active),
    ast.FromJoin(join) => {
      let left_scope = infer_source_scope(cat, clauses, join.left, depth + 1, active)
      let right_scope = infer_source_scope(cat, clauses, join.right, depth + 1, active)
      relation.Scope(columns: left_scope.columns + right_scope.columns)
    },
    ast.FromFunction(_) => relation.Scope(columns: []),
  }
}

proc scope_from_cursor(names: List[Str], metas: relation.Scope, source_name: Str?) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  var index = 0
  while index < names.len() {
    var aff = value.NoAffinity
    var coll = value.Binary
    if index < metas.columns.len() {
      aff = metas.columns[index].affinity
      coll = metas.columns[index].collation
    }
    columns += [relation.ScopeColumn(source: source_name, name: names[index], affinity: aff, collation: coll, hidden: false, rowid: false)]
    index += 1
  }
  relation.Scope(columns: columns)
}

proc resolve_update_source(connection: conn.Connection, cat: catalog.Catalog, source: ast.Source?, parameters: List[value.Value], with_clause: ast.WithClause?, max_payload: Int, load_rows: Bool = true) -> Result[SourcePlan, failure.DbError] {
  if source == null { return Ok(NoSourcePlan) }
  let snapshot = connection.snapshot
  var clauses: List[ast.WithClause] = []
  if with_clause != null {
    clauses += [with_clause ?? ast.WithClause(recursive: false, tables: [])]
  }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(ts) => {
      check_index_hint(ts.hint)?
      if ts.table.schema == null {
        let matched = find_cte_in_clauses(clauses, ts.table.name)
        match matched {
          null => {},
          else => {
            let cte_def = matched ?? ast.Cte(name: ts.table.name, columns: [], materialize: ast.MaterializeDefault, body: ast.CteSelect(empty_select()))
            let source_name: Str? = if ts.alias != null { ts.alias ?? ts.table.name } else { ts.table.name }
            let metas = infer_cte_scope(cat, clauses, cte_def, source_name, 0, [])
            let wrapper = cte_wrapper_select(ts.table.name, with_clause)
            let cursor = query.run_select_scoped(connection, wrapper, parameters, [], [])?
            let names = cursor.columns
            let scope = scope_from_cursor(names, metas, source_name)
            if !load_rows {
              let empty: List[List[value.Value]] = []
              return Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: empty)))
            }
            let rows = collect_select_rows(cursor)?
            return Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: rows)))
          },
        }
      }
      let table = resolve_update_source_table(cat, ts.table)?
      let source_name = if ts.alias != null { ts.alias ?? table.name } else { table.name }
      let scope = table_scope(table, source_name)
      if !load_rows {
        let empty: List[List[value.Value]] = []
        return Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: empty)))
      }
      let scanned = collect_scan_rows(snapshot, table, max_payload)?
      var rows: List[List[value.Value]] = []
      for row in scanned {
        rows += [extended_row(row.values, row.rowid, table.body.without_rowid)]
      }
      Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: rows)))
    },
    ast.FromSelect(ss) => {
      let source_name: Str? = ss.alias
      let metas = infer_select_scope(cat, clauses, ss.select, source_name, 0, [])
      let wrapper = subquery_wrapper_select(ss.select, with_clause)
      let cursor = query.run_select_scoped(connection, wrapper, parameters, [], [])?
      let names = cursor.columns
      let scope = scope_from_cursor(names, metas, source_name)
      if !load_rows {
        let empty: List[List[value.Value]] = []
        return Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: empty)))
      }
      let rows = collect_select_rows(cursor)?
      Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: rows)))
    },
    ast.FromFunction(_) => Err(failure.DbError.Unsupported(feature: "table-valued function", message: "table-valued functions are not supported")),
    ast.FromJoin(_) => Err(failure.DbError.Unsupported(feature: "join", message: "joins are not supported")),
  }
}

proc compile_assignments(connection: conn.Connection, table: schema.Table, target_scope: relation.Scope, assignments: List[ast.Assignment], expr_scope: relation.Scope, parameters: List[value.Value], with_clause: ast.WithClause?, context: trig.TriggerContext) -> Result[List[CompiledAssignment], failure.DbError] {
  var out: List[CompiledAssignment] = []
  for assignment in assignments {
    let count = assignment.columns.len()
    var targets: List[AssignTarget] = []
    for name in assignment.columns {
      let reference = ast.ColumnRef(schema: null, table: null, name: name, double_quoted: false)
      let resolved = resolve_column_ref(reference, [target_scope])?
      match resolved {
        ColumnFound(_, position, is_rowid) => {
          if is_rowid {
            targets += [AssignRowid]
          } else if !table.body.without_rowid and table.rowid_alias != null and position == (table.rowid_alias ?? -1) {
            targets += [AssignRowid]
          } else {
            targets += [AssignColumn(position)]
          }
        },
        ColumnString => {
          return Err(failure.DbError.Sql(message: "no such column: " + name))
        },
        ColumnMissing => {
          return Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
        },
      }
    }
    validate_expr_ctx(assignment.expr, [expr_scope], context)?
    match assignment.expr {
      ast.RowValue(items) => {
        if count == 1 {
          return Err(failure.DbError.Sql(message: "row value misused"))
        }
        if items.len() != count {
          return Err(failure.DbError.Sql(message: f"{count} columns assigned {items.len()} values"))
        }
      },
      ast.Scalar(sub_select) => {
        let scopes = with_frame_scopes([expr_scope], context)
        let width = compile_subquery_width(connection, sub_select, scopes, parameters, with_clause)?
        if count > 1 {
          if width != count {
            return Err(failure.DbError.Sql(message: f"{count} columns assigned {width} values"))
          }
        } else if width != 1 {
          return Err(failure.DbError.Sql(message: f"sub-select returns {width} columns - expected 1"))
        }
      },
      else => {
        if count != 1 {
          return Err(failure.DbError.Sql(message: f"{count} columns assigned 1 values"))
        }
      },
    }
    out += [CompiledAssignment(targets: targets, expr: assignment.expr)]
  }
  Ok(out)
}

pure clone_values(items: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for item in items {
    out += [item]
  }
  out
}

proc apply_assignments(connection: conn.Connection, table: schema.Table, compiled: List[CompiledAssignment], old_values: List[value.Value], old_rowid: Int?, environment: relation.Env, with_clause: ast.WithClause?) -> Result[NewRow, failure.DbError] {
  var values = clone_values(old_values)
  var rowid_value = old_rowid ?? 0
  var rowid_assigned = false
  var rowid_raw = value.SqlNull
  var modified_columns: List[Int] = []
  var rowid_modified = false
  for assignment in compiled {
    var incoming: List[value.Value] = []
    match assignment.expr {
      ast.RowValue(items) => {
        for item in items {
          let computed = evaluate_expr_value(connection, item, environment.scopes, environment.rows, environment.parameters, environment.facts, environment.limits, with_clause)?
          incoming += [computed]
        }
      },
      ast.Scalar(sub_select) => {
        if assignment.targets.len() > 1 {
          let values = evaluate_row_subquery(connection, sub_select, environment.scopes, environment.rows, environment.parameters, with_clause)?
          if values.len() != assignment.targets.len() {
            return Err(failure.DbError.Sql(message: f"{assignment.targets.len()} columns assigned {values.len()} values"))
          }
          for item in values {
            incoming += [item]
          }
        } else {
          let computed = evaluate_expr_value(connection, assignment.expr, environment.scopes, environment.rows, environment.parameters, environment.facts, environment.limits, with_clause)?
          incoming += [computed]
        }
      },
      else => {
        let computed = evaluate_expr_value(connection, assignment.expr, environment.scopes, environment.rows, environment.parameters, environment.facts, environment.limits, with_clause)?
        incoming += [computed]
      },
    }
    var k = 0
    while k < assignment.targets.len() {
      let raw = incoming[k]
      match assignment.targets[k] {
        AssignColumn(position) => {
          values[position] = affinity.apply_for_storage(column_affinity(table, table.columns[position]), raw)
          if !contains_int(modified_columns, position) { modified_columns += [position] }
        },
        AssignRowid => {
          rowid_assigned = true
          rowid_modified = true
          rowid_raw = raw
          if table.rowid_alias != null and !contains_int(modified_columns, table.rowid_alias ?? -1) {
            modified_columns += [table.rowid_alias ?? -1]
          }
        },
      }
      k += 1
    }
  }
  if !table.body.without_rowid {
    if rowid_assigned {
      let converted = affinity.apply_for_storage(value.IntegerAffinity, rowid_raw)
      match converted {
        value.SqlInt(number) => { rowid_value = number },
        else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
      }
    }
    if table.rowid_alias != null {
      values[table.rowid_alias ?? 0] = value.SqlInt(rowid_value)
    }
    let extended = extended_row(values, rowid_value, false)
    Ok(NewRow(rowid: rowid_value, values: values, extended: extended, modified_columns: modified_columns, rowid_modified: rowid_modified))
  } else {
    Ok(NewRow(rowid: null, values: values, extended: values, modified_columns: modified_columns, rowid_modified: rowid_modified))
  }
}

pure normalize_conflict(conflict: ast.Conflict) -> ast.Conflict {
  match conflict {
    ast.ConflictDefault => ast.ConflictAbort,
    else => conflict,
  }
}

pure effective_conflict(statement: ast.Conflict, constraint: ast.Conflict) -> ast.Conflict {
  if statement != ast.ConflictDefault { return statement }
  normalize_conflict(constraint)
}

pure combine_conflict(first: ast.Conflict, second: ast.Conflict) -> ast.Conflict {
  if first != ast.ConflictDefault { return first }
  second
}

pure collation_by_name_lower(name: Str) -> value.Collation? {
  let folded = ascii_fold(name)
  if folded == "binary" { return value.Binary }
  if folded == "nocase" { return value.NoCase }
  if folded == "rtrim" { return value.RTrim }
  null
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

pure indexed_column_matches(table: schema.Table, part: ast.IndexedColumn, index: schema.Index, position: Int) -> Bool {
  let key = index.keys[position]
  var resolved = -1
  match part.expr {
    ast.Column(reference) => {
      let found = column_position_by_name(table, reference.name)
      if found != null { resolved = found ?? -1 }
    },
    else => {},
  }
  if resolved < 0 { return false }
  if key.column == null { return false }
  if (key.column ?? -1) != resolved { return false }
  if key.descending != part.descending { return false }
  let expected = if part.collation != null {
    collation_by_name_lower(part.collation ?? "") ?? value.Binary
  } else {
    table.columns[resolved].collation
  }
  if part.collation != null and collation_by_name_lower(part.collation ?? "") == null { return false }
  expected == key.collation
}

pure constraint_key_matches(table: schema.Table, parts: List[ast.IndexedColumn], index: schema.Index) -> Bool {
  if parts.len() != index.keys.len() { return false }
  var i = 0
  while i < parts.len() {
    if !indexed_column_matches(table, parts[i], index, i) { return false }
    i += 1
  }
  true
}

pure index_constraint_conflict(table: schema.Table, index: schema.Index, origins: Map[Str]) -> ast.Conflict {
  let origin = match origins.get(ascii_fold(index.name)) {
    Ok(found) => found,
    Err(_) => "c",
  }
  if origin != "pk" and origin != "u" { return ast.ConflictDefault }
  var found = ast.ConflictDefault
  for key in table.body.keys {
    let matches_origin = if origin == "pk" { key.primary } else { !key.primary }
    if matches_origin and constraint_key_matches(table, key.columns, index) {
      found = combine_conflict(found, key.conflict)
    }
  }
  if index.keys.len() == 1 {
    let key = index.keys[0]
    if key.column != null {
      let position = key.column ?? 0
      let column = table.columns[position]
      if origin == "pk" and column.definition.primary_key and !key.descending {
        found = combine_conflict(found, column.definition.primary_key_conflict)
      }
      if origin == "pk" and column.definition.primary_key and key.descending == column.definition.primary_key_descending {
        found = combine_conflict(found, column.definition.primary_key_conflict)
      }
      if origin == "u" and column.definition.unique and !key.descending {
        found = combine_conflict(found, column.definition.unique_conflict)
      }
    }
  }
  found
}

pure rowid_alias_conflict(table: schema.Table) -> ast.Conflict {
  let alias = table.rowid_alias
  if alias == null { return ast.ConflictDefault }
  let position = alias ?? 0
  let column = table.columns[position]
  var found = column.definition.primary_key_conflict
  if found == ast.ConflictDefault {
    for key in table.body.keys {
      if key.primary and key.columns.len() == 1 {
        let part = key.columns[0]
        match part.expr {
          ast.Column(reference) => {
            if ident_eq(reference.name, column.definition.name) {
              found = combine_conflict(found, key.conflict)
            }
          },
          else => {},
        }
      }
    }
  }
  found
}

pure index_conflict_clause(table: schema.Table, index_position: Int, origins: Map[Str]) -> ast.Conflict {
  if index_position < 0 or index_position >= table.indexes.len() {
    return ast.ConflictDefault
  }
  index_constraint_conflict(table, table.indexes[index_position], origins)
}

pure rowid_conflict_clause(table: schema.Table) -> ast.Conflict {
  if table.body.without_rowid { return ast.ConflictDefault }
  if table.rowid_alias != null { return rowid_alias_conflict(table) }
  ast.ConflictDefault
}

pure unique_conflict_error(table: schema.Table, index: schema.Index, origins: Map[Str]) -> failure.DbError {
  let kind = if index_is_primary(index, origins) { failure.PrimaryKeyConstraint } else { failure.UniqueConstraint }
  failure.DbError.Constraint(kind: kind, message: "UNIQUE constraint failed: " + index_column_names(table, index))
}

pure rowid_conflict_error(table: schema.Table) -> failure.DbError {
  match table.rowid_alias {
    null => failure.DbError.Constraint(kind: failure.RowidConstraint, message: f"UNIQUE constraint failed: {table.name}.rowid"),
    else => {
      let position = table.rowid_alias ?? 0
      failure.DbError.Constraint(kind: failure.PrimaryKeyConstraint, message: f"UNIQUE constraint failed: {table.name}.{table.columns[position].definition.name}")
    },
  }
}

pure not_null_conflict_error(table: schema.Table, column: schema.Column) -> failure.DbError {
  failure.DbError.Constraint(kind: failure.NotNullConstraint, message: f"NOT NULL constraint failed: {table.name}.{column.definition.name}")
}

pure stored_convert(affinity_kind: value.Affinity, item: value.Value) -> value.Value {
  match affinity_kind {
    value.RealAffinity => match item {
      value.SqlInt(number) => value.SqlReal(number.float()),
      else => item,
    },
    else => item,
  }
}

proc stored_row_values(table: schema.Table, raw: List[value.Value], rowid: Int?, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[List[value.Value], failure.DbError] {
  var out: List[value.Value] = []
  var i = 0
  while i < table.columns.len() {
    let column = table.columns[i]
    var cell = value.SqlNull
    var alias_filled = false
    if table.rowid_alias != null and i == (table.rowid_alias ?? -1) and rowid != null {
      cell = value.SqlInt(rowid ?? 0)
      alias_filled = true
    }
    if !alias_filled {
      if i < raw.len() {
        cell = stored_convert(column.affinity, raw[i])
      } else {
        let raw_default = evaluate_default(column, facts, parameters, limits)?
        cell = affinity.apply_for_storage(column_affinity(table, column), raw_default)
      }
    }
    out += [cell]
    i += 1
  }
  Ok(out)
}

proc without_rowid_positions(table: schema.Table, primary: schema.Index) -> List[Int] {
  let pk_positions = primary_key_positions(primary)
  var positions: List[Int] = []
  for _ in range(table.columns.len()) {
    positions += [-1]
  }
  var next = 0
  for pk_pos in pk_positions {
    if pk_pos >= 0 and pk_pos < positions.len() {
      positions[pk_pos] = next
      next += 1
    }
  }
  var i = 0
  while i < table.columns.len() {
    if positions[i] == -1 {
      positions[i] = next
      next += 1
    }
    i += 1
  }
  positions
}

proc without_rowid_row_values(table: schema.Table, raw: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[List[value.Value], failure.DbError] {
  let primary = find_synthetic_primary(table)?
  let positions = without_rowid_positions(table, primary)
  var out: List[value.Value] = []
  var i = 0
  while i < table.columns.len() {
    let column = table.columns[i]
    let position = positions[i]
    if position >= 0 and position < raw.len() {
      out += [stored_convert(column.affinity, raw[position])]
    } else {
      let raw_default = evaluate_default(column, facts, parameters, limits)?
      out += [affinity.apply_for_storage(column_affinity(table, column), raw_default)]
    }
    i += 1
  }
  Ok(out)
}

proc decode_table_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int) -> Result[schema.Row?, failure.DbError] {
  let found = table_tree.seek(snapshot, table.root_page, rowid, max_payload)?
  if found == null { return Ok(null) }
  let raw_bytes = (found ?? table_tree.TableRow(rowid: rowid, record: b"")).record
  let raw = match record.decode(raw_bytes) {
    Ok(values) => values,
    Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: table.root_page, message: message)) },
    Err(error) => { return Err(error) },
  }
  let values = stored_row_values(table, raw, rowid, facts, parameters, limits)?
  let row = schema.Row(rowid: rowid, values: values)
  Ok(row)
}

proc row_from_index_entry(snapshot: cpage.Snapshot, table: schema.Table, index: schema.Index, values: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int) -> Result[schema.Row, failure.DbError] {
  if !table.body.without_rowid {
    let rowid_at = index.keys.len()
    if values.len() <= rowid_at {
      return Err(failure.DbError.Corrupt(page: index.root_page, message: "index record is missing the appended rowid"))
    }
    match values[rowid_at] {
      value.SqlInt(rowid) => {
        let decoded = decode_table_row(snapshot, table, rowid, facts, parameters, limits, max_payload)?
        if decoded != null { return Ok(decoded ?? schema.Row(rowid: rowid, values: [])) }
        return Err(failure.DbError.Corrupt(page: index.root_page, message: "index entry references a missing row"))
      },
      else  => { return Err(failure.DbError.Corrupt(page: index.root_page, message: "index rowid key is not an integer")) },
    }
  }
  let primary = find_synthetic_primary(table)?
  if index.automatic and index.root_page == table.root_page {
    let mapped = without_rowid_row_values(table, values, facts, parameters, limits)?
    return Ok(schema.Row(rowid: null, values: mapped))
  }
  let pk_positions = primary_key_positions(primary)
  var pk_target: List[value.Value] = []
  var appended = index.keys.len()
  for pk_pos in pk_positions {
    var pk_collation = value.Binary
    for pk_key in primary.keys {
      if (pk_key.column ?? -2) == pk_pos {
        pk_collation = pk_key.collation
      }
    }
    var found_pos = -1
    var k = 0
    while k < index.keys.len() and found_pos < 0 {
      let key = index.keys[k]
      if key.column != null and (key.column ?? -1) == pk_pos and key.collation == pk_collation {
        found_pos = k
      }
      k += 1
    }
    if found_pos >= 0 {
      pk_target += [values[found_pos]]
    } else {
      if appended >= values.len() {
        return Err(failure.DbError.Corrupt(page: index.root_page, message: "index record is missing an appended primary key column"))
      }
      pk_target += [values[appended]]
      appended += 1
    }
  }
  let parts = primary_key_parts(primary)
  let prefix = pk_target.len()
  let found = index_tree.seek(snapshot, table.root_page, parts, pk_target, max_payload)?
  if found == null {
    return Err(failure.DbError.Corrupt(page: index.root_page, message: "index entry references a missing WITHOUT ROWID row"))
  }
  let record_values = (found ?? index_tree.KeyRecord(values: [])).values
  let order = ordering.compare_index(record_values, pk_target, parts, prefix)?
  if order != 0 {
    return Err(failure.DbError.Corrupt(page: index.root_page, message: "index entry references a missing WITHOUT ROWID row"))
  }
  let mapped = without_rowid_row_values(table, record_values, facts, parameters, limits)?
  Ok(schema.Row(rowid: null, values: mapped))
}

proc find_index_conflict(snapshot: cpage.Snapshot, table: schema.Table, index: schema.Index, row_values: List[value.Value], rowid: Int?, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int) -> Result[schema.Row?, failure.DbError] {
  if !index.unique { return Ok(null) }
  let applies = row_expr.index_applies(table, index, row_values, rowid, parameters, facts, limits)?
  if !applies { return Ok(null) }
  var target = row_expr.index_key_values(table, index, row_values, rowid, parameters, facts, limits)?
  var has_null = false
  for item in target {
    match item {
      value.SqlNull => { has_null = true },
      else => {},
    }
  }
  if has_null { return Ok(null) }
  let parts = catalog.index_key_parts(table, index)?
  let prefix = index.keys.len()
  let found = index_tree.seek(snapshot, index.root_page, parts, target, max_payload)?
  if found == null { return Ok(null) }
  let record_values = (found ?? index_tree.KeyRecord(values: [])).values
  let order = ordering.compare_index(record_values, target, parts, prefix)?
  if order != 0 { return Ok(null) }
  let row = row_from_index_entry(snapshot, table, index, record_values, facts, parameters, limits, max_payload)?
  let existing: schema.Row? = row
  Ok(existing)
}

proc find_rowid_conflict(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int) -> Result[schema.Row?, failure.DbError] {
  if table.body.without_rowid { return Ok(null) }
  decode_table_row(snapshot, table, rowid, facts, parameters, limits, max_payload)
}

proc delete_existing_row(snapshot: cpage.Snapshot, table: schema.Table, row: schema.Row, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  if table.body.without_rowid {
    let removed = delete_without_rowid_row(snapshot, table, row.values, limits)?
    return delete_without_rowid_indexes(removed, table, row.values, parameters, facts, limits)
  }
  let rowid = row.rowid ?? 0
  let removed = delete_rowid_row(snapshot, table, rowid, limits)?
  delete_rowid_indexes(removed, table, row.values, rowid, parameters, facts, limits)
}

proc insert_row_values(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int?, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  if table.body.without_rowid {
    let written = insert_without_rowid_row(snapshot, table, row_values, limits)?
    return insert_without_rowid_indexes(written, table, row_values, parameters, facts, limits)
  }
  let actual_rowid = rowid ?? 0
  let written = insert_rowid_row(snapshot, table, actual_rowid, row_values, limits)?
  insert_rowid_indexes(written, table, row_values, actual_rowid, parameters, facts, limits)
}

type ErrorStop = {error: failure.DbError}
type AdjustedValues = {values: List[value.Value], raw: List[value.Value]}
enum AdjustOutcome { AdjustOk(AdjustedValues), AdjustSkip, AdjustFail(ErrorStop), AdjustAbort(ErrorStop), AdjustRollback(ErrorStop) }
enum ActionOutcome { ActionOk, ActionSkip, ActionFail(ErrorStop), ActionAbort(ErrorStop), ActionRollback(ErrorStop) }
type WrittenRow = {snapshot: cpage.Snapshot, rowid: Int?, extended: List[value.Value], values: List[value.Value], replaced: List[schema.Row]}
type UpdatedRow = {snapshot: cpage.Snapshot, extended: List[value.Value], old_row: schema.Row, new_row: schema.Row, modified_columns: List[Int], rowid_modified: Bool, replaced: List[schema.Row]}
enum RowResolution { RowInserted(WrittenRow), RowUpdated(UpdatedRow), RowSkipped, RowFailed(ErrorStop), RowAborted(ErrorStop), RowRolledBack(ErrorStop) }
enum ConstraintRef { RowidRef, IndexRef(Int) }
type CompiledUpsert = {targets: List[ConstraintRef], wildcard: Bool, assignments: List[CompiledAssignment]?, filter: ast.Expr?}
type TargetSpec = {column: Int, rowid_pseudo: Bool, explicit_collation: value.Collation?}

proc resolve_not_null(table: schema.Table, pk_columns: List[Int], values_in: List[value.Value], raw_in: List[value.Value], statement_conflict: ast.Conflict, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[AdjustOutcome, failure.DbError] {
  var values = clone_values(values_in)
  var raw = clone_values(raw_in)
  var j = 0
  while j < table.columns.len() {
    let column = table.columns[j]
    var required = column.definition.not_null
    if table.body.strict and contains_int(pk_columns, j) { required = true }
    if table.body.without_rowid and contains_int(pk_columns, j) { required = true }
    if required {
      match values[j] {
        value.SqlNull => {
          let action = effective_conflict(statement_conflict, column.definition.not_null_conflict)
          let error = not_null_conflict_error(table, column)
          match action {
            ast.ConflictIgnore => return Ok(AdjustSkip),
            ast.ConflictFail => return Ok(AdjustFail(ErrorStop(error: error))),
            ast.ConflictRollback => return Ok(AdjustRollback(ErrorStop(error: error))),
            ast.ConflictReplace => {
              if column.definition.default_value != null {
                let raw_default = evaluate_default(column, facts, parameters, limits)?
                let converted = affinity.apply_for_storage(column_affinity(table, column), raw_default)
                match converted {
                  value.SqlNull => return Ok(AdjustAbort(ErrorStop(error: error))),
                  else => {
                    values[j] = converted
                    raw[j] = raw_default
                  },
                }
              } else {
                return Ok(AdjustAbort(ErrorStop(error: error)))
              }
            },
            else => return Ok(AdjustAbort(ErrorStop(error: error))),
          }
        },
        else => {},
      }
    }
    j += 1
  }
  Ok(AdjustOk(AdjustedValues(values: values, raw: raw)))
}

proc resolve_checks(table: schema.Table, scope: relation.Scope, extended: List[value.Value], statement_conflict: ast.Conflict, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, ignore_checks: Bool) -> Result[ActionOutcome, failure.DbError] {
  if ignore_checks { return Ok(ActionOk) }
  let action = normalize_conflict(statement_conflict)
  var rules: List[ast.CheckRule] = []
  for column in table.columns {
    for rule in column.definition.checks {
      rules += [rule]
    }
  }
  for rule in table.body.checks {
    rules += [rule]
  }
  for rule in rules {
    let env = relation.Env(scopes: [scope], rows: [extended], parameters: parameters, facts: facts, limits: limits)
    let operand = rel_expr.evaluate(rule.expr, env, dispatch_scalar, no_subquery)?
    if arithmetic.truth_of(operand.value) == value.IsFalse {
      let label = if rule.name != null { rule.name ?? rule.source_text } else { rule.source_text }
      let error = failure.DbError.Constraint(kind: failure.CheckConstraint, message: "CHECK constraint failed: " + label)
      match action {
        ast.ConflictIgnore => return Ok(ActionSkip),
        ast.ConflictFail => return Ok(ActionFail(ErrorStop(error: error))),
        ast.ConflictRollback => return Ok(ActionRollback(ErrorStop(error: error))),
        else => return Ok(ActionAbort(ErrorStop(error: error))),
      }
    }
  }
  Ok(ActionOk)
}

proc resolve_statement_check_strict(table: schema.Table, values: List[value.Value]) -> Result[ActionOutcome, failure.DbError] {
  match check_strict(table, values) {
    Ok(_) => Ok(ActionOk),
    Err(error) => Ok(ActionAbort(ErrorStop(error: error))),
  }
}

pure normalize_target_column(reference: ast.ColumnRef, scope: relation.Scope) -> ast.Expr {
  match resolve_column_ref(reference, [scope]) {
    Ok(found) => match found {
      ColumnFound(_, position, _) => {
        let name = if position < scope.columns.len() { scope.columns[position].name } else { reference.name }
        ast.Column(ast.ColumnRef(schema: null, table: null, name: name, double_quoted: false))
      },
      ColumnString => ast.Literal(value.SqlText(bytes.from_text(reference.name))),
      ColumnMissing => ast.Column(reference),
    },
    Err(_) => ast.Column(reference),
  }
}

proc normalize_target_optional(expr: ast.Expr?, scope: relation.Scope) -> ast.Expr? {
  match expr {
    null => null,
    else => {
      let actual = expr ?? ast.Literal(value.SqlNull)
      let out: ast.Expr? = normalize_target_expr(actual, scope)
      out
    },
  }
}

proc normalize_target_order(terms: List[ast.OrderTerm], scope: relation.Scope) -> List[ast.OrderTerm] {
  var out: List[ast.OrderTerm] = []
  for term in terms {
    out += [ast.OrderTerm(expr: normalize_target_expr(term.expr, scope), descending: term.descending, nulls_first: term.nulls_first)]
  }
  out
}

proc normalize_target_expr(expr: ast.Expr, scope: relation.Scope) -> ast.Expr {
  match expr {
    ast.Literal(_) => expr,
    ast.Boolean(_) => expr,
    ast.Parameter(_) => expr,
    ast.Column(reference) => normalize_target_column(reference, scope),
    ast.Unary(op, inner) => ast.Unary(op, normalize_target_expr(inner, scope)),
    ast.Binary(op, left, right) => ast.Binary(op, normalize_target_expr(left, scope), normalize_target_expr(right, scope)),
    ast.Pattern(test) => ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: normalize_target_expr(test.subject, scope), pattern: normalize_target_expr(test.pattern, scope), escape: normalize_target_optional(test.escape, scope))),
    ast.Between(range) => ast.Between(ast.RangeTest(negated: range.negated, subject: normalize_target_expr(range.subject, scope), low: normalize_target_expr(range.low, scope), high: normalize_target_expr(range.high, scope))),
    ast.In(test) => {
      let subject = normalize_target_expr(test.subject, scope)
      match test.source {
        ast.InList(items) => {
          var out: List[ast.Expr] = []
          for item in items {
            out += [normalize_target_expr(item, scope)]
          }
          ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InList(out)))
        },
        ast.InSelect(select) => ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InSelect(select))),
        ast.InTable(name) => ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InTable(name))),
      }
    },
    ast.Collate(inner, name) => ast.Collate(normalize_target_expr(inner, scope), name),
    ast.Cast(inner, type_name) => ast.Cast(normalize_target_expr(inner, scope), type_name),
    ast.Case(node) => {
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        arms += [ast.CaseArm(condition: normalize_target_expr(arm.condition, scope), result: normalize_target_expr(arm.result, scope))]
      }
      ast.Case(ast.CaseExpr(subject: normalize_target_optional(node.subject, scope), arms: arms, otherwise: normalize_target_optional(node.otherwise, scope)))
    },
    ast.Function(call) => {
      var args: List[ast.Expr] = []
      for arg in call.args {
        args += [normalize_target_expr(arg, scope)]
      }
      ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: normalize_target_order(call.order_by, scope), filter: normalize_target_optional(call.filter, scope), over: call.over))
    },
    ast.Exists(_) => expr,
    ast.Scalar(_) => expr,
    ast.RowValue(items) => {
      var out: List[ast.Expr] = []
      for item in items {
        out += [normalize_target_expr(item, scope)]
      }
      ast.RowValue(out)
    },
    ast.Raise(action, payload) => ast.Raise(action, normalize_target_optional(payload, scope)),
  }
}

proc target_matches_index(table: schema.Table, specs: List[TargetSpec], index: schema.Index, target_filter: ast.Expr?, scope: relation.Scope) -> Bool {
  if index.keys.len() != specs.len() { return false }
  for spec in specs {
    if spec.rowid_pseudo { return false }
  }
  var used: List[Bool] = []
  for _ in range(index.keys.len()) { used += [false] }
  var i = 0
  while i < specs.len() {
    let spec = specs[i]
    var found_at = -1
    var k = 0
    while k < index.keys.len() and found_at < 0 {
      if !used[k] {
        let key = index.keys[k]
        if key.column != null and (key.column ?? -1) == spec.column {
          let collation_ok = if spec.explicit_collation == null { true } else { (spec.explicit_collation ?? value.Binary) == key.collation }
          if collation_ok { found_at = k }
        }
      }
      k += 1
    }
    if found_at < 0 { return false }
    used[found_at] = true
    i += 1
  }
  if index.filter != null {
    if target_filter == null { return false }
    let wanted = index.filter ?? ast.Literal(value.SqlNull)
    let offered = target_filter ?? ast.Literal(value.SqlNull)
    if !grouping.expr_equal(normalize_target_expr(wanted, scope), normalize_target_expr(offered, scope)) { return false }
  }
  true
}

proc target_matches_rowid(table: schema.Table, specs: List[TargetSpec]) -> Bool {
  if table.body.without_rowid { return false }
  if specs.len() != 1 { return false }
  let spec = specs[0]
  let collation_ok = if spec.explicit_collation == null { true } else { (spec.explicit_collation ?? value.Binary) == value.Binary }
  if !collation_ok { return false }
  if spec.rowid_pseudo { return true }
  match table.rowid_alias {
    null => false,
    else => spec.column == (table.rowid_alias ?? -1),
  }
}

proc resolve_target_specs(upsert: ast.Upsert, table: schema.Table) -> Result[List[TargetSpec], failure.DbError> {
  var specs: List[TargetSpec] = []
  for part in upsert.target {
    match part.expr {
      ast.Column(reference) => {
        if reference.schema != null or reference.table != null {
          return Err(failure.DbError.Sql(message: "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"))
        }
        var explicit_collation: value.Collation? = null
        if part.collation != null {
          let parsed = parse_collation(part.collation ?? "")?
          explicit_collation = parsed
        }
        let found = column_position_by_name(table, reference.name)
        if found != null {
          specs += [TargetSpec(column: found ?? 0, rowid_pseudo: false, explicit_collation: explicit_collation)]
        } else if !table.body.without_rowid and is_rowid_name(reference.name) {
          specs += [TargetSpec(column: -1, rowid_pseudo: true, explicit_collation: explicit_collation)]
        } else {
          return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
        }
      },
      else  => { return Err(failure.DbError.Sql(message: "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint")) },
    }
  }
  Ok(specs)
}

proc compile_upsert_assignments(table: schema.Table, target_scope: relation.Scope, expr_scopes: List[relation.Scope], assignments: List[ast.Assignment], context: trig.TriggerContext) -> Result[List[CompiledAssignment], failure.DbError] {
  var out: List[CompiledAssignment] = []
  for assignment in assignments {
    let count = assignment.columns.len()
    var targets: List[AssignTarget] = []
    for name in assignment.columns {
      let reference = ast.ColumnRef(schema: null, table: null, name: name, double_quoted: false)
      let resolved = resolve_column_ref(reference, [target_scope])?
      match resolved {
        ColumnFound(_, position, is_rowid) => {
          if is_rowid {
            targets += [AssignRowid]
          } else if !table.body.without_rowid and table.rowid_alias != null and position == (table.rowid_alias ?? -1) {
            targets += [AssignRowid]
          } else {
            targets += [AssignColumn(position)]
          }
        },
        ColumnString  => { return Err(failure.DbError.Sql(message: "no such column: " + name)) },
        ColumnMissing  => { return Err(failure.DbError.Sql(message: "no such column: " + column_display(reference))) },
      }
    }
    validate_expr_ctx(assignment.expr, expr_scopes, context)?
    match assignment.expr {
      ast.RowValue(items) => {
        if count == 1 {
          return Err(failure.DbError.Sql(message: "row value misused"))
        }
        if items.len() != count {
          return Err(failure.DbError.Sql(message: f"{count} columns assigned {items.len()} values"))
        }
      },
      else => {
        if count != 1 {
          return Err(failure.DbError.Sql(message: f"{count} columns assigned 1 values"))
        }
      },
    }
    out += [CompiledAssignment(targets: targets, expr: assignment.expr)]
  }
  Ok(out)
}

proc compile_upserts(upserts: List[ast.Upsert], table: schema.Table, target_scope: relation.Scope, excluded: relation.Scope, context: trig.TriggerContext) -> Result[List[CompiledUpsert], failure.DbError] {
  let expr_scopes = [target_scope, excluded]
  var out: List[CompiledUpsert] = []
  for upsert in upserts {
    var targets: List[ConstraintRef] = []
    var wildcard = upsert.target.len() == 0
    if !wildcard {
      let specs = resolve_target_specs(upsert, table)?
      if upsert.target_filter != null {
        let filter = upsert.target_filter ?? ast.Literal(value.SqlNull)
        validate_expr_ctx(filter, [target_scope], trig.no_trigger_context())?
      }
      if target_matches_rowid(table, specs) {
        targets += [RowidRef]
      }
      var index_position = 0
      while index_position < table.indexes.len() {
        let index = table.indexes[index_position]
        if index.unique and target_matches_index(table, specs, index, upsert.target_filter, target_scope) {
          targets += [IndexRef(index_position)]
        }
        index_position += 1
      }
      if targets.len() == 0 {
        return Err(failure.DbError.Sql(message: "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"))
      }
    }
    var assignments: List[CompiledAssignment]? = null
    if upsert.assignments != null {
      let listed = upsert.assignments ?? []
      assignments = compile_upsert_assignments(table, target_scope, expr_scopes, listed, context)?
    }
    if upsert.filter != null {
      let filter = upsert.filter ?? ast.Literal(value.SqlNull)
      validate_expr_ctx(filter, expr_scopes, context)?
    }
    out += [CompiledUpsert(targets: targets, wildcard: wildcard, assignments: assignments, filter: upsert.filter)]
  }
  Ok(out)
}

proc resolve_update_row(snapshot_in: cpage.Snapshot, table: schema.Table, origins: Map[Str], pk_columns: List[Int], old_row: schema.Row, new_row: NewRow, statement_conflict: ast.Conflict, check_scope: relation.Scope, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int, ignore_checks: Bool) -> Result[RowResolution, failure.DbError] {
  var values = clone_values(new_row.values)
  let uses_rowid = !table.body.without_rowid
  let new_rowid = new_row.rowid ?? 0
  let raw_dummy = clone_values(values)
  match resolve_not_null(table, pk_columns, values, raw_dummy, statement_conflict, facts, parameters, limits)? {
    AdjustOk(adjusted) => { values = adjusted.values },
    AdjustSkip => { return Ok(RowSkipped) },
    AdjustFail(stop) => { return Ok(RowFailed(stop)) },
    AdjustAbort(stop) => { return Ok(RowAborted(stop)) },
    AdjustRollback(stop) => { return Ok(RowRolledBack(stop)) },
  }
  let has_checks = table_has_checks(table)
  if table.body.strict and has_checks {
    match resolve_statement_check_strict(table, values)? {
      ActionAbort(stop) => { return Ok(RowAborted(stop)) },
      else => {},
    }
  }
  let extended_for_checks = if uses_rowid {
    var built = clone_values(values)
    built += [value.SqlInt(new_rowid)]
    built
  } else {
    clone_values(values)
  }
  match resolve_checks(table, check_scope, extended_for_checks, statement_conflict, facts, parameters, limits, ignore_checks)? {
    ActionOk => {},
    ActionSkip => { return Ok(RowSkipped) },
    ActionFail(stop) => { return Ok(RowFailed(stop)) },
    ActionAbort(stop) => { return Ok(RowAborted(stop)) },
    ActionRollback(stop) => { return Ok(RowRolledBack(stop)) },
  }
  var new_rowid_arg: Int? = null
  if uses_rowid { new_rowid_arg = new_rowid }
  var current = delete_existing_row(snapshot_in, table, old_row, parameters, facts, limits)?
  var pending: List[schema.Row] = []
  if uses_rowid {
    let conflict = find_rowid_conflict(current, table, new_rowid, facts, parameters, limits, max_payload)?
    if conflict != null {
      let action = effective_conflict(statement_conflict, rowid_conflict_clause(table))
      let error = rowid_conflict_error(table)
      match action {
        ast.ConflictIgnore => { return Ok(RowSkipped) },
        ast.ConflictFail => { return Ok(RowFailed(ErrorStop(error: error))) },
        ast.ConflictRollback => { return Ok(RowRolledBack(ErrorStop(error: error))) },
        ast.ConflictReplace => { pending += [conflict ?? schema.Row(rowid: 0, values: [])] },
        else => { return Ok(RowAborted(ErrorStop(error: error))) },
      }
    }
  }
  if table.body.strict and !has_checks {
    match resolve_statement_check_strict(table, values)? {
      ActionAbort(stop) => { return Ok(RowAborted(stop)) },
      else => {},
    }
  }
  var i = table.indexes.len()
  while i > 0 {
    i -= 1
    let index = table.indexes[i]
    if index.unique {
      let conflict = find_index_conflict(current, table, index, values, new_rowid_arg, facts, parameters, limits, max_payload)?
      if conflict != null {
        let action = effective_conflict(statement_conflict, index_conflict_clause(table, i, origins))
        let error = unique_conflict_error(table, index, origins)
        match action {
          ast.ConflictIgnore => { return Ok(RowSkipped) },
          ast.ConflictFail => { return Ok(RowFailed(ErrorStop(error: error))) },
          ast.ConflictRollback => { return Ok(RowRolledBack(ErrorStop(error: error))) },
          ast.ConflictReplace => { pending += [conflict ?? schema.Row(rowid: 0, values: [])] },
          else => { return Ok(RowAborted(ErrorStop(error: error))) },
        }
      }
    }
  }
  for row in pending {
    current = delete_existing_row(current, table, row, parameters, facts, limits)?
  }
  var rowid_arg: Int? = null
  if uses_rowid { rowid_arg = new_rowid }
  current = insert_row_values(current, table, values, rowid_arg, parameters, facts, limits)?
  let final_extended = if uses_rowid {
    var built = clone_values(values)
    built += [value.SqlInt(new_rowid)]
    built
  } else {
    clone_values(values)
  }
  var final_rowid: Int? = null
  if uses_rowid { final_rowid = new_rowid }
  let final_row = schema.Row(rowid: final_rowid, values: clone_values(values))
  Ok(RowUpdated(UpdatedRow(snapshot: current, extended: final_extended, old_row: old_row, new_row: final_row, modified_columns: new_row.modified_columns, rowid_modified: new_row.rowid_modified, replaced: pending)))
}

proc apply_upsert_clause(connection: conn.Connection, snapshot: cpage.Snapshot, table: schema.Table, origins: Map[Str], pk_columns: List[Int], upsert: CompiledUpsert, existing: schema.Row, ref_is_rowid: Bool, raw_values: List[value.Value], row_values: List[value.Value], rowid_value: Int, uses_rowid: Bool, target_scope: relation.Scope, excluded_scope: relation.Scope, check_scope: relation.Scope, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int, ignore_checks: Bool, context: trig.TriggerContext) -> Result[RowResolution, failure.DbError] {
  var excluded_base = clone_values(row_values)
  if ref_is_rowid {
    excluded_base = clone_values(raw_values)
    if uses_rowid and table.rowid_alias != null {
      excluded_base[table.rowid_alias ?? 0] = value.SqlInt(rowid_value)
    }
  }
  let excluded_extended = if uses_rowid {
    var built = clone_values(excluded_base)
    built += [value.SqlInt(rowid_value)]
    built
  } else {
    clone_values(excluded_base)
  }
  let assignments = upsert.assignments
  if assignments == null {
    return Ok(RowSkipped)
  }
  let old_extended = if uses_rowid {
    var built = clone_values(existing.values)
    built += [value.SqlInt(existing.rowid ?? 0)]
    built
  } else {
    clone_values(existing.values)
  }
  let scopes = with_frame_scopes([target_scope, excluded_scope], context)
  let rows = with_frame_rows([old_extended, excluded_extended], context)
  if upsert.filter != null {
    let filter = upsert.filter ?? ast.Literal(value.SqlNull)
    let env = relation.Env(scopes: scopes, rows: rows, parameters: parameters, facts: facts, limits: limits)
    if rel_expr.contains_subquery(filter) {
      let computed = query.evaluate_over_rows(connection, filter, scopes, [rows], parameters)?
      let item = if computed.len() > 0 { computed[0] } else { value.SqlNull }
      if arithmetic.truth_of(item) != value.IsTrue {
        return Ok(RowSkipped)
      }
    } else {
      let operand = rel_expr.evaluate(filter, env, dispatch_scalar, no_subquery)?
      if arithmetic.truth_of(operand.value) != value.IsTrue {
        return Ok(RowSkipped)
      }
    }
  }
  let env = relation.Env(scopes: scopes, rows: rows, parameters: parameters, facts: facts, limits: limits)
  let computed = match apply_assignments(connection, table, assignments ?? [], existing.values, existing.rowid, env, null) {
    Ok(computed) => computed,
    Err(error) => { return Ok(RowAborted(ErrorStop(error: error))) },
  }
  let applied = resolve_update_row(snapshot, table, origins, pk_columns, existing, computed, ast.ConflictAbort, check_scope, facts, parameters, limits, max_payload, ignore_checks)?
  match applied {
    RowUpdated(updated) => Ok(RowUpdated(updated)),
    RowSkipped => Ok(RowSkipped),
    RowFailed(stop) => Ok(RowAborted(stop)),
    RowAborted(stop) => Ok(RowAborted(stop)),
    RowRolledBack(stop) => Ok(RowAborted(stop)),
    RowInserted(written) => Ok(RowInserted(written)),
  }
}

proc resolve_insert_candidate(connection: conn.Connection, snapshot_in: cpage.Snapshot, table: schema.Table, origins: Map[Str], pk_columns: List[Int], rowid_value: Int, uses_rowid: Bool, raw_values_in: List[value.Value], row_values_in: List[value.Value], statement_conflict: ast.Conflict, upserts: List[CompiledUpsert], target_scope: relation.Scope, excluded_scope: relation.Scope, check_scope: relation.Scope, facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int, ignore_checks: Bool, context: trig.TriggerContext) -> Result[RowResolution, failure.DbError] {
  var values = clone_values(row_values_in)
  var raw = clone_values(raw_values_in)
  match resolve_not_null(table, pk_columns, values, raw, statement_conflict, facts, parameters, limits)? {
    AdjustOk(adjusted) => {
      values = adjusted.values
      raw = adjusted.raw
    },
    AdjustSkip => { return Ok(RowSkipped) },
    AdjustFail(stop) => { return Ok(RowFailed(stop)) },
    AdjustAbort(stop) => { return Ok(RowAborted(stop)) },
    AdjustRollback(stop) => { return Ok(RowRolledBack(stop)) },
  }
  let has_checks = table_has_checks(table)
  if table.body.strict and has_checks {
    match resolve_statement_check_strict(table, values)? {
      ActionAbort(stop) => { return Ok(RowAborted(stop)) },
      else => {},
    }
  }
  let extended_for_checks = if uses_rowid {
    var built = clone_values(values)
    built += [value.SqlInt(rowid_value)]
    built
  } else {
    clone_values(values)
  }
  match resolve_checks(table, check_scope, extended_for_checks, statement_conflict, facts, parameters, limits, ignore_checks)? {
    ActionOk => {},
    ActionSkip => { return Ok(RowSkipped) },
    ActionFail(stop) => { return Ok(RowFailed(stop)) },
    ActionAbort(stop) => { return Ok(RowAborted(stop)) },
    ActionRollback(stop) => { return Ok(RowRolledBack(stop)) },
  }
  var candidate_rowid: Int? = null
  if uses_rowid { candidate_rowid = rowid_value }
  for upsert in upserts {
    if upsert.wildcard { continue }
    for target_ref in upsert.targets {
      match target_ref {
        RowidRef => {
          if uses_rowid {
            let conflict = find_rowid_conflict(snapshot_in, table, rowid_value, facts, parameters, limits, max_payload)?
            if conflict != null {
              return apply_upsert_clause(connection, snapshot_in, table, origins, pk_columns, upsert, conflict ?? schema.Row(rowid: 0, values: []), true, raw, values, rowid_value, uses_rowid, target_scope, excluded_scope, check_scope, facts, parameters, limits, max_payload, ignore_checks, context)
            }
          }
        },
        IndexRef(position) => {
          let index = table.indexes[position]
          let conflict = find_index_conflict(snapshot_in, table, index, values, candidate_rowid, facts, parameters, limits, max_payload)?
          if conflict != null {
            return apply_upsert_clause(connection, snapshot_in, table, origins, pk_columns, upsert, conflict ?? schema.Row(rowid: 0, values: []), false, raw, values, rowid_value, uses_rowid, target_scope, excluded_scope, check_scope, facts, parameters, limits, max_payload, ignore_checks, context)
          }
        },
      }
    }
  }
  var wildcard_upsert: CompiledUpsert? = null
  for upsert in upserts {
    if upsert.wildcard and wildcard_upsert == null {
      wildcard_upsert = upsert
    }
  }
  var pending: List[schema.Row] = []
  if uses_rowid {
    let conflict = find_rowid_conflict(snapshot_in, table, rowid_value, facts, parameters, limits, max_payload)?
    if conflict != null {
      let hit = conflict ?? schema.Row(rowid: 0, values: [])
      if wildcard_upsert != null {
        return apply_upsert_clause(connection, snapshot_in, table, origins, pk_columns, wildcard_upsert ?? CompiledUpsert(targets: [], wildcard: true, assignments: null, filter: null), hit, true, raw, values, rowid_value, uses_rowid, target_scope, excluded_scope, check_scope, facts, parameters, limits, max_payload, ignore_checks, context)
      }
      let action = effective_conflict(statement_conflict, rowid_conflict_clause(table))
      let error = rowid_conflict_error(table)
      match action {
        ast.ConflictIgnore => { return Ok(RowSkipped) },
        ast.ConflictFail => { return Ok(RowFailed(ErrorStop(error: error))) },
        ast.ConflictRollback => { return Ok(RowRolledBack(ErrorStop(error: error))) },
        ast.ConflictReplace => { pending += [hit] },
        else => { return Ok(RowAborted(ErrorStop(error: error))) },
      }
    }
  }
  if table.body.strict and !has_checks {
    match resolve_statement_check_strict(table, values)? {
      ActionAbort(stop) => { return Ok(RowAborted(stop)) },
      else => {},
    }
  }
  var i = table.indexes.len()
  while i > 0 {
    i -= 1
    let index = table.indexes[i]
    if index.unique {
      let conflict = find_index_conflict(snapshot_in, table, index, values, candidate_rowid, facts, parameters, limits, max_payload)?
      if conflict != null {
        let hit = conflict ?? schema.Row(rowid: 0, values: [])
        if wildcard_upsert != null {
          return apply_upsert_clause(connection, snapshot_in, table, origins, pk_columns, wildcard_upsert ?? CompiledUpsert(targets: [], wildcard: true, assignments: null, filter: null), hit, false, raw, values, rowid_value, uses_rowid, target_scope, excluded_scope, check_scope, facts, parameters, limits, max_payload, ignore_checks, context)
        }
        let action = effective_conflict(statement_conflict, index_conflict_clause(table, i, origins))
        let error = unique_conflict_error(table, index, origins)
        match action {
          ast.ConflictIgnore => { return Ok(RowSkipped) },
          ast.ConflictFail => { return Ok(RowFailed(ErrorStop(error: error))) },
          ast.ConflictRollback => { return Ok(RowRolledBack(ErrorStop(error: error))) },
          ast.ConflictReplace => { pending += [hit] },
          else => { return Ok(RowAborted(ErrorStop(error: error))) },
        }
      }
    }
  }
  var current = snapshot_in
  for row in pending {
    current = delete_existing_row(current, table, row, parameters, facts, limits)?
  }
  var rowid_arg: Int? = null
  if uses_rowid { rowid_arg = rowid_value }
  current = insert_row_values(current, table, values, rowid_arg, parameters, facts, limits)?
  let final_extended = if uses_rowid {
    var built = clone_values(values)
    built += [value.SqlInt(rowid_value)]
    built
  } else {
    clone_values(values)
  }
  var written_rowid: Int? = null
  if uses_rowid { written_rowid = rowid_value }
  Ok(RowInserted(WrittenRow(snapshot: current, rowid: written_rowid, extended: final_extended, values: clone_values(values), replaced: pending)))
}

type UpdateTargetRef = {rowid: Int?, pk_values: List[value.Value], source_values: List[value.Value]}

pure make_failure(connection: conn.Connection, cause: failure.DbError) -> DmlFailure {
  DmlFailure.Failed(connection: connection, cause: cause)
}

proc abort_connection(base: conn.Connection, live_last_rowid: Int) -> conn.Connection {
  var next = base
  next.changes = 0
  next.last_rowid = live_last_rowid
  next
}

proc rolled_back_connection(base: conn.Connection, live_last_rowid: Int) -> conn.Connection {
  var next = base
  if base.state != transaction.AutoCommit {
    if base.savepoints.len() > 0 {
      let frame = base.savepoints[0]
      next.snapshot = frame.snapshot
      next.schema = frame.schema
    }
    next.savepoints = []
    next.state = transaction.AutoCommit
  }
  next.changes = 0
  next.last_rowid = live_last_rowid
  next
}

proc find_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, pk_values: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits, max_payload: Int) -> Result[schema.Row?, failure.DbError] {
  let primary = find_synthetic_primary(table)?
  let parts = primary_key_parts(primary)
  let prefix = pk_values.len()
  let found = index_tree.seek(snapshot, table.root_page, parts, pk_values, max_payload)?
  if found == null { return Ok(null) }
  let record_values = (found ?? index_tree.KeyRecord(values: [])).values
  let order = ordering.compare_index(record_values, pk_values, parts, prefix)?
  if order != 0 { return Ok(null) }
  let mapped = without_rowid_row_values(table, record_values, facts, parameters, limits)?
  let row = schema.Row(rowid: null, values: mapped)
  Ok(row)
}


proc fail_snapshot_connection(base: conn.Connection, snapshot: cpage.Snapshot, changed: Int, live_last_rowid: Int) -> conn.Connection {
  conn.Connection(mode: base.mode, snapshot: snapshot, schema: base.schema, state: base.state, journal: base.journal, sync: base.sync, limits: base.limits, foreign_keys: base.foreign_keys, savepoints: base.savepoints, last_rowid: live_last_rowid, changes: changed, total_changes: base.total_changes + changed, pragmas: base.pragmas, attached: base.attached)
}

proc sequence_pending(seq_present: Bool, seq_value: Int, seq_old: Int) -> Bool {
  !seq_present or seq_value > seq_old
}

proc trigger_connection(connection: conn.Connection, snapshot: cpage.Snapshot, last_rowid: Int, total_changes: Int) -> conn.Connection {
  conn.Connection(mode: connection.mode, snapshot: snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: last_rowid, changes: connection.changes, total_changes: total_changes, pragmas: connection.pragmas, attached: connection.attached)
}

proc outer_stop(base: conn.Connection, stop: trig.DmlStop, modified: Int, live_last_rowid: Int) -> trig.DmlStop {
  match stop.action {
    trig.StopAbort => {
      var next = abort_connection(base, live_last_rowid)
      next.total_changes = stop.connection.total_changes
      trig.DmlStop(action: trig.StopAbort, connection: next, cause: stop.cause)
    },
    trig.StopFail => {
      var partial = stop.connection
      partial.last_rowid = live_last_rowid
      partial.changes = modified
      partial.total_changes = stop.connection.total_changes + modified
      trig.DmlStop(action: trig.StopFail, connection: partial, cause: stop.cause)
    },
    trig.StopRollback => {
      var next = rolled_back_connection(base, live_last_rowid)
      next.total_changes = stop.connection.total_changes
      trig.DmlStop(action: trig.StopRollback, connection: next, cause: stop.cause)
    },
  }
}

proc host_insert_rows(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  run_insert_core(connection, insert, parameters, context)
}

proc host_update_rows(connection: conn.Connection, update: ast.Update, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  run_update_core(connection, update, parameters, context)
}

proc host_delete_rows(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  run_delete_core(connection, deletion, parameters, context)
}

proc trigger_host() -> trig.TriggerHost {
  trig.TriggerHost(insert_rows: host_insert_rows, update_rows: host_update_rows, delete_rows: host_delete_rows)
}

pure column_names_for_positions(table: schema.Table, positions: List[Int]) -> List[Str] {
  var out: List[Str] = []
  for position in positions {
    if position >= 0 and position < table.columns.len() {
      out += [table.columns[position].definition.name]
    }
  }
  out
}

proc run_insert_core(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  let settings = pragma.decode(connection.pragmas)
  let ignore_checks = settings.ignore_check_constraints
  if insert.with_clause != null {
    match insert.source {
      ast.InsertSelect(_) => {},
      else => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported on this insert"))) },
    }
  }
  match insert.source {
    ast.InsertDefaults => {
      if insert.upserts.len() > 0 {
        return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: "near \"ON\": syntax error")))
      }
    },
    else => {},
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = match space.open(connection.snapshot) {
    Ok(snapshot) => snapshot,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let cat = match catalog.load_catalog(writable, limits) {
    Ok(loaded) => loaded,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let schema_name = insert.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(insert.table.name)) {
      Ok(view) => {
        return trig.view_insert(trigger_host(), connection, cat, view, insert, parameters, context, limits)
      },
      Err(_) => {},
    }
  }
  let table = match resolve_target(cat, insert.table) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  match validate_table_indexes(table, cat) {
    Ok(_) => {},
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  if fts_sql.is_virtual(table) {
    match fts_sql.insert_rows(connection, insert, parameters, table) {
      Ok(execution) => { return Ok(execution) },
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
    }
  }
  let mapping = match build_column_mapping(table, insert.columns) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let check_scope = table_scope(table, table.name)
  let target_name = if insert.alias != null { insert.alias ?? table.name } else { table.name }
  let upsert_scope = table_scope(table, target_name)
  let excluded_scope = table_scope(table, "excluded")
  var source_rows: List[List[value.Value]] = []
  var pending_cursor: conn.Cursor? = null
  var defaults_row = false
  match insert.source {
    ast.InsertDefaults => {
      if insert.columns.len() > 0 {
        return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"0 values for {insert.columns.len()} columns")))
      }
      defaults_row = true
      source_rows += [[]]
    },
    ast.InsertSelect(source_select) => {
      let select = ast.Select(with_clause: insert.with_clause, body: source_select.body, order_by: source_select.order_by, limit: source_select.limit, offset: source_select.offset)
      if context.frame != null {
        let frame = context.frame ?? trig.make_frame(table, false, [], false, [])
        source_rows = match trig.eval_insert_source_rows(connection, select, frame, limits) {
          Ok(rows) => rows,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
        }
        let expected = if insert.columns.len() > 0 { insert.columns.len() } else { table.columns.len() }
        for row in source_rows {
          if row.len() != expected {
            if insert.columns.len() > 0 {
              return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"{row.len()} values for {expected} columns")))
            }
            return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"table {table.name} has {expected} columns but {row.len()} values were supplied")))
          }
        }
      } else {
        let source_connection = conn.Connection(mode: connection.mode, snapshot: connection.snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, pragmas: connection.pragmas, attached: connection.attached)
        let cursor = match query.run_select(source_connection, select, parameters) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
        }
        let actual = cursor.columns.len()
        let expected = if insert.columns.len() > 0 { insert.columns.len() } else { table.columns.len() }
        if actual != expected {
          if insert.columns.len() > 0 {
            return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"{actual} values for {expected} columns")))
          }
          return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"table {table.name} has {expected} columns but {actual} values were supplied")))
        }
        pending_cursor = cursor
      }
    },
  }
  let compiled_upserts = match compile_upserts(insert.upserts, table, upsert_scope, excluded_scope, context) {
    Ok(compiled) => compiled,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if insert.returning.len() > 0 {
    let compiled_return = match compile_returning(table, check_scope, insert.returning) {
      Ok(plan) => plan,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    return_names = compiled_return.names
    return_plan = HasReturnPlan(compiled_return)
  }
  if pending_cursor != null {
    let cursor = pending_cursor ?? conn.Cursor(columns: [], rows: materialized_rows([]))
    source_rows = match collect_value_rows(cursor.rows) {
      Ok(rows) => rows,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
  }
  let before_insert = match trig.triggers_for(writable, cat, table.name, ast.Before, ast.OnInsert, limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let after_insert = match trig.triggers_for(writable, cat, table.name, ast.After, ast.OnInsert, limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let host = trigger_host()
  let origins = cat.origins
  let pk_columns = primary_key_columns(table, origins)
  var current = writable
  var body_total = connection.total_changes
  var max_present = false
  var max_rowid = 0
  var max_loaded = false
  let autoinc = has_autoincrement(table)
  if !table.body.without_rowid and autoinc {
    let maybe_max = match max_existing_rowid(current, table.root_page, cap) {
      Ok(found) => found,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    if maybe_max != null {
      max_present = true
      max_rowid = maybe_max ?? 0
    }
    max_loaded = true
  }
  var seq_present = false
  var seq_rowid = 0
  var seq_old = 0
  var seq_value = 0
  if autoinc {
    let loaded = match load_sequence(current, cat, table.name, cap) {
      Ok(found) => found,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    seq_present = loaded.present
    seq_rowid = loaded.rowid
    seq_old = loaded.value
    seq_value = loaded.value
  }
  var modified = 0
  var last_rowid = connection.last_rowid
  var return_rows: List[List[value.Value]] = []
  var changes: List[foreign_key.RowChange] = []
  let uses_rowid = !table.body.without_rowid
  for source_row in source_rows {
    var raw_values: List[value.Value] = []
    var j = 0
    while j < table.columns.len() {
      let column = table.columns[j]
      if table.rowid_alias != null and j == (table.rowid_alias ?? -1) {
        raw_values += [value.SqlNull]
      } else if defaults_row or mapping.column_sources[j] < 0 {
        let raw_default = match evaluate_default(column, facts_pre, parameters, limits) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
        }
        raw_values += [raw_default]
      } else {
        raw_values += [source_row[mapping.column_sources[j]]]
      }
      j += 1
    }
    var rowid_value = 0
    var explicit_rowid = false
    var chosen_auto = false
    if uses_rowid {
      var rowid_raw = value.SqlNull
      if !defaults_row and mapping.rowid_source != null {
        let source_index = mapping.rowid_source ?? 0
        rowid_raw = source_row[source_index]
      }
      let converted_rowid = affinity.apply_for_storage(value.IntegerAffinity, rowid_raw)
      match converted_rowid {
        value.SqlNull => {},
        value.SqlInt(number) => {
          explicit_rowid = true
          rowid_value = number
        },
        else => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: failure.DbError.Mismatch(message: "datatype mismatch"))) },
      }
      if !explicit_rowid {
        if autoinc {
          let chosen = match choose_autoincrement_rowid(max_present, max_rowid, seq_value) {
            Ok(found) => found,
            Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
          }
          rowid_value = chosen
          chosen_auto = true
        } else {
          if !max_loaded {
            let maybe_max = match max_existing_rowid(current, table.root_page, cap) {
              Ok(found) => found,
              Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
            }
            if maybe_max != null {
              max_present = true
              max_rowid = maybe_max ?? 0
            }
            max_loaded = true
          }
          let chosen = match choose_plain_rowid(current, table.root_page, max_present, max_rowid, cap) {
            Ok(found) => found,
            Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
          }
          rowid_value = chosen
        }
      }
    }
    var row_values: List[value.Value] = []
    j = 0
    while j < table.columns.len() {
      let column = table.columns[j]
      if table.rowid_alias != null and j == (table.rowid_alias ?? -1) {
        row_values += [value.SqlInt(rowid_value)]
      } else {
        row_values += [affinity.apply_for_storage(column_affinity(table, column), raw_values[j])]
      }
      j += 1
    }
    var tentative_seq = seq_value
    if autoinc {
      if chosen_auto {
        if rowid_value > tentative_seq { tentative_seq = rowid_value }
      }
    }
    if before_insert.len() > 0 {
      var before_values = clone_values(row_values)
      var before_rowid = rowid_value
      if uses_rowid and !explicit_rowid {
        before_rowid = -1
        if table.rowid_alias != null {
          before_values[table.rowid_alias ?? 0] = value.SqlInt(-1)
        }
      }
      let before_extended = if uses_rowid { extended_row(before_values, before_rowid, false) } else { clone_values(before_values) }
      let frame = trig.make_frame(table, true, before_extended, false, [])
      let trig_conn = trigger_connection(connection, current, last_rowid, body_total)
      match trig.run_triggers(host, trig_conn, before_insert, frame, context, limits) {
        Ok(run_result) => {
          current = run_result.connection.snapshot
          body_total = run_result.connection.total_changes
          if run_result.skip { continue }
        },
        Err(stop) => { return Err(outer_stop(connection, stop, modified, last_rowid)) },
      }
    }
    let resolution = match resolve_insert_candidate(connection, current, table, origins, pk_columns, rowid_value, uses_rowid, raw_values, row_values, insert.conflict, compiled_upserts, upsert_scope, excluded_scope, check_scope, facts_pre, parameters, limits, cap, ignore_checks, context) {
      Ok(found) => found,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
    }
    match resolution {
      RowInserted(written) => {
        current = written.snapshot
        modified += 1
        for removed_row in written.replaced {
          changes += [foreign_key.deleted_change(table.name, removed_row)]
        }
        changes += [foreign_key.inserted_change(table.name, schema.Row(rowid: written.rowid, values: written.values))]
        if autoinc {
          if tentative_seq > seq_value { seq_value = tentative_seq }
          let written_id = written.rowid
          if written_id != null and (written_id ?? 0) > seq_value { seq_value = written_id ?? 0 }
        }
        if written.rowid != null {
          let written_id = written.rowid ?? 0
          last_rowid = written_id
          if !table.body.without_rowid {
            if !max_present or written_id > max_rowid {
              max_present = true
              max_rowid = written_id
            }
          }
        }
        match return_plan {
          HasReturnPlan(plan) => {
            let ret_facts = relation.Facts(last_rowid: if uses_rowid { written.rowid ?? connection.last_rowid } else { connection.last_rowid }, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
            let out_row = match eval_returning(with_snapshot(connection, current), plan, check_scope, written.extended, parameters, ret_facts, limits, insert.with_clause) {
              Ok(row) => row,
              Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
            }
            return_rows += [out_row]
          },
          NoReturnPlan => {},
        }
        if after_insert.len() > 0 {
          let frame = trig.make_frame(table, true, written.extended, false, [])
          let trig_conn = trigger_connection(connection, current, last_rowid, body_total)
          match trig.run_triggers(host, trig_conn, after_insert, frame, context, limits) {
            Ok(run_result) => {
              current = run_result.connection.snapshot
              body_total = run_result.connection.total_changes
            },
            Err(stop) => { return Err(outer_stop(connection, stop, modified, last_rowid)) },
          }
        }
      },
      RowUpdated(updated) => {
        current = updated.snapshot
        modified += 1
        for removed_row in updated.replaced {
          changes += [foreign_key.deleted_change(table.name, removed_row)]
        }
        changes += [foreign_key.updated_change(table.name, updated.old_row, updated.new_row, updated.modified_columns, updated.rowid_modified)]
        if autoinc {
          if tentative_seq > seq_value { seq_value = tentative_seq }
        }
        match return_plan {
          HasReturnPlan(plan) => {
            let ret_facts = relation.Facts(last_rowid: last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
            let out_row = match eval_returning(with_snapshot(connection, current), plan, check_scope, updated.extended, parameters, ret_facts, limits, insert.with_clause) {
              Ok(row) => row,
              Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
            }
            return_rows += [out_row]
          },
          NoReturnPlan => {},
        }
        let assigned_names = column_names_for_positions(table, updated.modified_columns)
        let before_update = match trig.triggers_for(current, cat, table.name, ast.Before, ast.OnUpdate(assigned_names), limits) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
        }
        let after_update = match trig.triggers_for(current, cat, table.name, ast.After, ast.OnUpdate(assigned_names), limits) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
        }
        if before_update.len() > 0 or after_update.len() > 0 {
          let old_extended = if uses_rowid { extended_row(updated.old_row.values, updated.old_row.rowid, false) } else { clone_values(updated.old_row.values) }
          let frame = trig.make_frame(table, true, updated.extended, true, old_extended)
          if before_update.len() > 0 {
            let trig_conn = trigger_connection(connection, current, last_rowid, body_total)
            match trig.run_triggers(host, trig_conn, before_update, frame, context, limits) {
              Ok(run_result) => {
                current = run_result.connection.snapshot
                body_total = run_result.connection.total_changes
              },
              Err(stop) => { return Err(outer_stop(connection, stop, modified, last_rowid)) },
            }
          }
          if after_update.len() > 0 {
            let trig_conn = trigger_connection(connection, current, last_rowid, body_total)
            match trig.run_triggers(host, trig_conn, after_update, frame, context, limits) {
              Ok(run_result) => {
                current = run_result.connection.snapshot
                body_total = run_result.connection.total_changes
              },
              Err(stop) => { return Err(outer_stop(connection, stop, modified, last_rowid)) },
            }
          }
        }
      },
      RowSkipped => {
        if autoinc {
          if tentative_seq > seq_value { seq_value = tentative_seq }
        }
      },
      RowFailed(stop) => {
        let failed = fail_snapshot_connection(connection, current, modified, last_rowid)
        var partial = failed
        partial.total_changes = body_total + modified
        return Err(trig.DmlStop(action: trig.StopFail, connection: partial, cause: stop.error))
      },
      RowAborted(stop) => {
        var next = abort_connection(connection, last_rowid)
        next.total_changes = body_total
        return Err(trig.DmlStop(action: trig.StopAbort, connection: next, cause: stop.error))
      },
      RowRolledBack(stop) => {
        var next = rolled_back_connection(connection, last_rowid)
        next.total_changes = body_total
        return Err(trig.DmlStop(action: trig.StopRollback, connection: next, cause: stop.error))
      },
    }
  }
  if autoinc and sequence_pending(seq_present, seq_value, seq_old) {
    var existing_rowid: Int? = null
    if seq_present { existing_rowid = seq_rowid }
    current = match write_sequence(current, cat, table.name, existing_rowid, seq_value, limits, cap) {
      Ok(snapshot) => snapshot,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, last_rowid), cause: error)) },
    }
  }
  var action_changes = 0
  var final_pragmas = connection.pragmas
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchInsert, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: insert_is_multiwrite(insert, source_rows.len()))
    let enforced = match foreign_key.enforce_statement(connection.snapshot, current, cat, touch, changes, facts_pre, parameters, limits, settings.defer_foreign_keys, connection.state != transaction.AutoCommit) {
      Ok(found) => found,
      Err(error) => {
        match error {
          foreign_key.FkEnforcementError.Rejected {cause, deferred_commit} => {
            let multiwrite = insert_is_multiwrite(insert, source_rows.len())
            let keep_rowid = match cause {
              failure.DbError.Constraint {..} => if deferred_commit or multiwrite { last_rowid } else { connection.last_rowid },
              else => connection.last_rowid,
            }
            return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, keep_rowid), cause: cause))
          },
        }
      },
    }
    current = enforced.snapshot
    action_changes = enforced.action_changes
    final_pragmas = pragma.note_deferred_violations(connection, enforced.deferred_created, enforced.deferred_resolved).pragmas
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: current, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: last_rowid, changes: modified, total_changes: body_total + modified + action_changes, pragmas: final_pragmas, attached: connection.attached)
  let cursor = conn.Cursor(columns: return_names, rows: materialized_rows(return_rows))
  Ok(conn.Execution(connection: updated, cursor: cursor))
}

## Applies one parsed INSERT statement with conflict clauses and upserts to a connection, returning the next connection and its RETURNING cursor. Constraint failures return DmlFailure carrying the connection that SQLite leaves behind: FAIL keeps rows changed before the violation, ROLLBACK rolls back the transaction, ABORT and validation errors leave the snapshot unchanged.
export proc run_insert(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value]) -> Result[conn.Execution, DmlFailure] {
  match run_insert_core(connection, insert, parameters, trig.no_trigger_context()) {
    Ok(execution) => Ok(execution),
    Err(stop) => Err(DmlFailure.Failed(connection: stop.connection, cause: stop.cause)),
  }
}

pure compile_row_filter(filter: ast.Expr, scope: relation.Scope, with_clause: ast.WithClause?) -> fast_expr.FastProgram? {
  if with_clause != null { return null }
  if rel_expr.contains_subquery(filter) { return null }
  let compiled = fast_expr.compile(filter, [scope], [])
  if compiled == null { return null }
  let base = compiled ?? fast_expr.FLiteral(value.SqlNull)
  let program = fast_expr.compile_filter(base)
  if program == null { return null }
  let lowered = fast_expr.lower_program(program ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0))
  let out: fast_expr.FastProgram? = lowered
  out
}

proc filter_accepts(connection: conn.Connection, filter: ast.Expr?, scope: relation.Scope, row: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, context: trig.TriggerContext, with_clause: ast.WithClause?) -> Result[Bool, failure.DbError] {
  if filter == null { return Ok(true) }
  let expr = filter ?? ast.Literal(value.SqlNull)
  let scopes = with_frame_scopes([scope], context)
  let rows = with_frame_rows([row], context)
  let item = evaluate_expr_value(connection, expr, scopes, rows, parameters, facts, limits, with_clause)?
  Ok(arithmetic.truth_of(item) == value.IsTrue)
}

type CompiledTouch = {columns: List[Int], rowid_modified: Bool}

pure compiled_touch(table: schema.Table, compiled: List[CompiledAssignment]) -> CompiledTouch {
  var columns: List[Int] = []
  var rowid_modified = false
  for assignment in compiled {
    for target in assignment.targets {
      match target {
        AssignColumn(position) => {
          if !contains_int(columns, position) { columns += [position] }
        },
        AssignRowid => {
          rowid_modified = true
          if table.rowid_alias != null and !contains_int(columns, table.rowid_alias ?? -1) {
            columns += [table.rowid_alias ?? -1]
          }
        },
      }
    }
  }
  CompiledTouch(columns: columns, rowid_modified: rowid_modified)
}

proc run_update_core(connection: conn.Connection, update: ast.Update, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  let settings = pragma.decode(connection.pragmas)
  let ignore_checks = settings.ignore_check_constraints
  if update.with_clause != null {
    let clause = update.with_clause ?? ast.WithClause(recursive: false, tables: [])
    match cte.check_duplicate_names(clause.tables) {
      Ok(_) => {},
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = match space.open(connection.snapshot) {
    Ok(snapshot) => snapshot,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let cat = match catalog.load_catalog(writable, limits) {
    Ok(loaded) => loaded,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let schema_name = update.target.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(update.target.table.name)) {
      Ok(view) => {
        return trig.view_update(trigger_host(), connection, cat, view, update, parameters, context, limits)
      },
      Err(_) => {},
    }
  }
  let table = match resolve_update_target(cat, update.target.table, true) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  match check_index_hint(update.target.hint) {
    Ok(_) => {},
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  match validate_table_indexes(table, cat) {
    Ok(_) => {},
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  if fts_sql.is_virtual(table) {
    match fts_sql.update_rows(connection, update, parameters, table) {
      Ok(execution) => { return Ok(execution) },
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
    }
  }
  let target_name = if update.target.alias != null { update.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  let check_scope = table_scope(table, table.name)
  let source_plan = match resolve_update_source(connection, cat, update.source, parameters, update.with_clause, cap) {
    Ok(plan) => plan,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  var combined_scope = target_scope
  match source_plan {
    HasSourcePlan(plan) => {
      combined_scope = relation.Scope(columns: target_scope.columns + plan.scope.columns)
    },
    NoSourcePlan => {},
  }
  if update.filter != null {
    let filter = update.filter ?? ast.Literal(value.SqlNull)
    match validate_expr_ctx(filter, [combined_scope], context) {
      Ok(_) => {},
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
  }
  let compiled = match compile_assignments(connection, table, target_scope, update.assignments, combined_scope, parameters, update.with_clause, context) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if update.returning.len() > 0 {
    let compiled_return = match compile_returning(table, returning_scope, update.returning) {
      Ok(plan) => plan,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    return_names = compiled_return.names
    return_plan = HasReturnPlan(compiled_return)
  }
  var assigned_names: List[Str] = []
  for assignment in update.assignments {
    for name in assignment.columns {
      if !contains_str(assigned_names, ascii_fold(name)) {
        assigned_names += [name]
      }
    }
  }
  let touch_info = compiled_touch(table, compiled)
  let touch_columns = touch_info.columns
  let touch_rowid_modified = touch_info.rowid_modified
  let before_update = match trig.triggers_for(writable, cat, table.name, ast.Before, ast.OnUpdate(assigned_names), limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let after_update = match trig.triggers_for(writable, cat, table.name, ast.After, ast.OnUpdate(assigned_names), limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let host = trigger_host()
  let origins = cat.origins
  let pk_columns = primary_key_columns(table, origins)
  var primary_positions: List[Int] = []
  if table.body.without_rowid {
    let primary = match find_synthetic_primary(table) {
      Ok(found) => found,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    primary_positions = primary_key_positions(primary)
  }
  let target_rows = match collect_scan_rows(connection.snapshot, table, cap) {
    Ok(rows) => rows,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  var refs: List[UpdateTargetRef] = []
  for row in target_rows {
    let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
    var matched = false
    var matched_source: List[value.Value] = []
    match source_plan {
      NoSourcePlan => {
        let accepted = match filter_accepts(connection, update.filter, combined_scope, old_extended, parameters, facts_pre, limits, context, update.with_clause) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
        }
        matched = accepted
      },
      HasSourcePlan(plan) => {
        for source_row in plan.rows {
          let combined_row = old_extended + source_row
          let accepted = match filter_accepts(connection, update.filter, combined_scope, combined_row, parameters, facts_pre, limits, context, update.with_clause) {
            Ok(found) => found,
            Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
          }
          if accepted {
            matched = true
            matched_source = source_row
          }
        }
      },
    }
    if matched {
      var pk_values: List[value.Value] = []
      for position in primary_positions {
        pk_values += [row.values[position]]
      }
      refs += [UpdateTargetRef(rowid: row.rowid, pk_values: pk_values, source_values: matched_source)]
    }
  }
  var current = writable
  var touched = false
  var changed = 0
  var body_total = connection.total_changes
  var return_rows: List[List[value.Value]] = []
  var changes: List[foreign_key.RowChange] = []
  for ref in refs {
    var found_row: schema.Row? = null
    if !table.body.without_rowid {
      let rowid = ref.rowid ?? 0
      let decoded = match decode_table_row(current, table, rowid, facts_pre, parameters, limits, cap) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
      found_row = decoded
    } else {
      let decoded = match find_without_rowid_row(current, table, ref.pk_values, facts_pre, parameters, limits, cap) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
      found_row = decoded
    }
    if found_row == null { continue }
    let old_row = found_row ?? schema.Row(rowid: ref.rowid, values: [])
    let old_extended = extended_row(old_row.values, old_row.rowid, table.body.without_rowid)
    let combined_row = old_extended + ref.source_values
    let env = relation.Env(scopes: with_frame_scopes([combined_scope], context), rows: with_frame_rows([combined_row], context), parameters: parameters, facts: facts_pre, limits: limits)
    let new_row = match apply_assignments(connection, table, compiled, old_row.values, old_row.rowid, env, update.with_clause) {
      Ok(computed) => computed,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
    }
    if before_update.len() > 0 {
      let frame = trig.make_frame(table, true, new_row.extended, true, old_extended)
      let trig_conn = trigger_connection(connection, current, connection.last_rowid, body_total)
      touched = true
      match trig.run_triggers(host, trig_conn, before_update, frame, context, limits) {
        Ok(run_result) => {
          current = run_result.connection.snapshot
          body_total = run_result.connection.total_changes
          if run_result.skip { continue }
        },
        Err(stop) => { return Err(outer_stop(connection, stop, changed, connection.last_rowid)) },
      }
    }
    let row_base = current
    let resolution = match resolve_update_row(current, table, origins, pk_columns, old_row, new_row, update.conflict, check_scope, facts_pre, parameters, limits, cap, ignore_checks) {
      Ok(found) => found,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
    }
    match resolution {
      RowUpdated(updated) => {
        current = updated.snapshot
        changed += 1
        for removed_row in updated.replaced {
          changes += [foreign_key.deleted_change(table.name, removed_row)]
        }
        changes += [foreign_key.updated_change(table.name, updated.old_row, updated.new_row, updated.modified_columns, updated.rowid_modified)]
        match return_plan {
          HasReturnPlan(plan) => {
            let out_row = match eval_returning(with_snapshot(connection, current), plan, returning_scope, updated.extended, parameters, facts_pre, limits, update.with_clause) {
              Ok(row) => row,
              Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
            }
            return_rows += [out_row]
          },
          NoReturnPlan => {},
        }
        if after_update.len() > 0 {
          let old_frame_extended = if table.body.without_rowid { clone_values(updated.old_row.values) } else { extended_row(updated.old_row.values, updated.old_row.rowid, false) }
          let frame = trig.make_frame(table, true, updated.extended, true, old_frame_extended)
          let trig_conn = trigger_connection(connection, current, connection.last_rowid, body_total)
          touched = true
          match trig.run_triggers(host, trig_conn, after_update, frame, context, limits) {
            Ok(run_result) => {
              current = run_result.connection.snapshot
              body_total = run_result.connection.total_changes
            },
            Err(stop) => { return Err(outer_stop(connection, stop, changed, connection.last_rowid)) },
          }
        }
      },
      RowSkipped => { current = row_base },
      RowFailed(stop) => {
        let failed = fail_snapshot_connection(connection, row_base, changed, connection.last_rowid)
        var partial = failed
        partial.total_changes = body_total + changed
        return Err(trig.DmlStop(action: trig.StopFail, connection: partial, cause: stop.error))
      },
      RowAborted(stop) => {
        var next = abort_connection(connection, connection.last_rowid)
        next.total_changes = body_total
        return Err(trig.DmlStop(action: trig.StopAbort, connection: next, cause: stop.error))
      },
      RowRolledBack(stop) => {
        var next = rolled_back_connection(connection, connection.last_rowid)
        next.total_changes = body_total
        return Err(trig.DmlStop(action: trig.StopRollback, connection: next, cause: stop.error))
      },
      RowInserted(written) => {
        current = written.snapshot
        changed += 1
        for removed_row in written.replaced {
          changes += [foreign_key.deleted_change(table.name, removed_row)]
        }
        changes += [foreign_key.inserted_change(table.name, schema.Row(rowid: written.rowid, values: written.values))]
      },
    }
  }
  var final_snapshot = if changed == 0 and !touched { connection.snapshot } else { current }
  var action_changes = 0
  var final_pragmas = connection.pragmas
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchUpdate, table: table.name, modified_columns: touch_columns, rowid_modified: touch_rowid_modified, multiwrite: refs.len() > 1)
    let enforced = match foreign_key.enforce_statement(connection.snapshot, final_snapshot, cat, touch, changes, facts_pre, parameters, limits, settings.defer_foreign_keys, connection.state != transaction.AutoCommit) {
      Ok(found) => found,
      Err(error) => {
        match error {
          foreign_key.FkEnforcementError.Rejected {cause, deferred_commit: ignored} => {
            let _ = ignored
            return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: cause))
          },
        }
      },
    }
    final_snapshot = enforced.snapshot
    action_changes = enforced.action_changes
    final_pragmas = pragma.note_deferred_violations(connection, enforced.deferred_created, enforced.deferred_resolved).pragmas
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: final_snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: changed, total_changes: body_total + changed + action_changes, pragmas: final_pragmas, attached: connection.attached)
  let cursor = conn.Cursor(columns: return_names, rows: materialized_rows(return_rows))
  Ok(conn.Execution(connection: updated, cursor: cursor))
}

## Applies one parsed UPDATE statement with conflict clauses over the initial set of matched row identifiers: conflicting REPLACE deletions and rowid moves let a later identifier address the row now at that position, matching SQLite. Constraint failures return DmlFailure with the connection SQLite leaves behind.
export proc run_update(connection: conn.Connection, update: ast.Update, parameters: List[value.Value]) -> Result[conn.Execution, DmlFailure] {
  match run_update_core(connection, update, parameters, trig.no_trigger_context()) {
    Ok(execution) => Ok(execution),
    Err(stop) => Err(DmlFailure.Failed(connection: stop.connection, cause: stop.cause)),
  }
}

proc run_delete_core(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value], context: trig.TriggerContext) -> Result[conn.Execution, trig.DmlStop] {
  if deletion.with_clause != null {
    let clause = deletion.with_clause ?? ast.WithClause(recursive: false, tables: [])
    match cte.check_duplicate_names(clause.tables) {
      Ok(_) => {},
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = match space.open(connection.snapshot) {
    Ok(snapshot) => snapshot,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let cat = match catalog.load_catalog(writable, limits) {
    Ok(loaded) => loaded,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let schema_name = deletion.target.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(deletion.target.table.name)) {
      Ok(view) => {
        return trig.view_delete(trigger_host(), connection, cat, view, deletion, parameters, context, limits)
      },
      Err(_) => {},
    }
  }
  let table = match resolve_update_target(cat, deletion.target.table, false) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  match check_index_hint(deletion.target.hint) {
    Ok(_) => {},
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  match validate_table_indexes(table, cat) {
    Ok(_) => {},
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  if fts_sql.is_virtual(table) {
    match fts_sql.delete_rows(connection, deletion, parameters, table) {
      Ok(execution) => { return Ok(execution) },
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
    }
  }
  let target_name = if deletion.target.alias != null { deletion.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  if deletion.filter != null {
    let filter = deletion.filter ?? ast.Literal(value.SqlNull)
    match validate_expr_ctx(filter, [target_scope], context) {
      Ok(_) => {},
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
  }
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if deletion.returning.len() > 0 {
    let compiled_return = match compile_returning(table, returning_scope, deletion.returning) {
      Ok(plan) => plan,
      Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
    }
    return_names = compiled_return.names
    return_plan = HasReturnPlan(compiled_return)
  }
  let before_delete = match trig.triggers_for(writable, cat, table.name, ast.Before, ast.OnDelete, limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let after_delete = match trig.triggers_for(writable, cat, table.name, ast.After, ast.OnDelete, limits) {
    Ok(found) => found,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  let host = trigger_host()
  let target_rows = match collect_scan_rows(connection.snapshot, table, cap) {
    Ok(rows) => rows,
    Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
  }
  var matches: List[schema.Row] = target_rows
  if deletion.filter != null {
    let fast_filter = compile_row_filter(deletion.filter ?? ast.Literal(value.SqlNull), target_scope, deletion.with_clause)
    var selected: List[schema.Row] = []
    for row in target_rows {
      let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
      let matched = if fast_filter != null {
        fast_expr.eval_fast_keep(fast_filter ?? fast_expr.empty_program(), old_extended)
      } else {
        match filter_accepts(connection, deletion.filter, target_scope, old_extended, parameters, facts_pre, limits, context, deletion.with_clause) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: connection, cause: error)) },
        }
      }
      if matched {
        selected += [row]
      }
    }
    matches = selected
  }
  var current = writable
  var touched = false
  var changed = 0
  var body_total = connection.total_changes
  var return_rows: List[List[value.Value]] = []
  var changes: List[foreign_key.RowChange] = []
  for row in matches {
    let old_rowid = row.rowid ?? 0
    if before_delete.len() > 0 {
      let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
      let frame = trig.make_frame(table, false, [], true, old_extended)
      let trig_conn = trigger_connection(connection, current, connection.last_rowid, body_total)
      touched = true
      match trig.run_triggers(host, trig_conn, before_delete, frame, context, limits) {
        Ok(run_result) => {
          current = run_result.connection.snapshot
          body_total = run_result.connection.total_changes
          if run_result.skip { continue }
        },
        Err(stop) => { return Err(outer_stop(connection, stop, changed, connection.last_rowid)) },
      }
    }
    changes += [foreign_key.deleted_change(table.name, schema.Row(rowid: row.rowid, values: row.values))]
    if table.body.without_rowid {
      let removed = match delete_without_rowid_row(current, table, row.values, limits) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
      current = match delete_without_rowid_indexes(removed, table, row.values, parameters, facts_pre, limits) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
    } else {
      let removed = match delete_rowid_row(current, table, old_rowid, limits) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
      current = match delete_rowid_indexes(removed, table, row.values, old_rowid, parameters, facts_pre, limits) {
        Ok(found) => found,
        Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
      }
    }
    changed += 1
    match return_plan {
      HasReturnPlan(plan) => {
        let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
        let out_row = match eval_returning(with_snapshot(connection, current), plan, returning_scope, old_extended, parameters, facts_pre, limits, deletion.with_clause) {
          Ok(found) => found,
          Err(error) => { return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: error)) },
        }
        return_rows += [out_row]
      },
      NoReturnPlan => {},
    }
    if after_delete.len() > 0 {
      let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
      let frame = trig.make_frame(table, false, [], true, old_extended)
      let trig_conn = trigger_connection(connection, current, connection.last_rowid, body_total)
      touched = true
      match trig.run_triggers(host, trig_conn, after_delete, frame, context, limits) {
        Ok(run_result) => {
          current = run_result.connection.snapshot
          body_total = run_result.connection.total_changes
        },
        Err(stop) => { return Err(outer_stop(connection, stop, changed, connection.last_rowid)) },
      }
    }
  }
  var final_snapshot = if changed == 0 and !touched { connection.snapshot } else { current }
  var action_changes = 0
  var final_pragmas = connection.pragmas
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchDelete, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: matches.len() > 1)
    let enforced = match foreign_key.enforce_statement(connection.snapshot, final_snapshot, cat, touch, changes, facts_pre, parameters, limits, pragma.decode(connection.pragmas).defer_foreign_keys, connection.state != transaction.AutoCommit) {
      Ok(found) => found,
      Err(error) => {
        match error {
          foreign_key.FkEnforcementError.Rejected {cause, deferred_commit: ignored} => {
            let _ = ignored
            return Err(trig.DmlStop(action: trig.StopAbort, connection: abort_connection(connection, connection.last_rowid), cause: cause))
          },
        }
      },
    }
    final_snapshot = enforced.snapshot
    action_changes = enforced.action_changes
    final_pragmas = pragma.note_deferred_violations(connection, enforced.deferred_created, enforced.deferred_resolved).pragmas
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: final_snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: changed, total_changes: body_total + changed + action_changes, pragmas: final_pragmas, attached: connection.attached)
  let cursor = conn.Cursor(columns: return_names, rows: materialized_rows(return_rows))
  Ok(conn.Execution(connection: updated, cursor: cursor))
}

## Applies one parsed DELETE statement to a connection and returns the next connection with its RETURNING cursor. Constraint and trigger failures return DmlFailure carrying the connection that SQLite leaves behind: FAIL keeps rows changed before the violation, ROLLBACK rolls back the transaction, ABORT and validation errors leave the snapshot unchanged.
export proc run_delete(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value]) -> Result[conn.Execution, DmlFailure] {
  match run_delete_core(connection, deletion, parameters, trig.no_trigger_context()) {
    Ok(execution) => Ok(execution),
    Err(stop) => Err(DmlFailure.Failed(connection: stop.connection, cause: stop.cause)),
  }
}

## Runs the prepare-time validation of one INSERT without executing it, so a caller can tell a rejected statement from a runtime failure.
export proc validate_insert(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value]) -> Result[Unit, failure.DbError] {
  let context = trig.no_trigger_context()
  if insert.with_clause != null {
    match insert.source {
      ast.InsertSelect(_) => {},
      else => { return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported on this insert")) },
    }
  }
  match insert.source {
    ast.InsertDefaults => {
      if insert.upserts.len() > 0 {
        return Err(failure.DbError.Sql(message: "near \"ON\": syntax error"))
      }
    },
    else => {},
  }
  let limits = connection.limits
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let schema_name = insert.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(insert.table.name)) {
      Ok(view) => {
        let _ = view
        return Ok(())
      },
      Err(_) => {},
    }
  }
  let table = resolve_target(cat, insert.table)?
  validate_table_indexes(table, cat)?
  if fts_sql.is_virtual(table) { return Ok(()) }
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchInsert, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: insert_is_multiwrite(insert, 0))
    foreign_key.validate_touch(cat, touch)?
  }
  let _ = build_column_mapping(table, insert.columns)?
  let check_scope = table_scope(table, table.name)
  let target_name = if insert.alias != null { insert.alias ?? table.name } else { table.name }
  let upsert_scope = table_scope(table, target_name)
  let excluded_scope = table_scope(table, "excluded")
  match insert.source {
    ast.InsertDefaults => {
      if insert.columns.len() > 0 {
        return Err(failure.DbError.Sql(message: f"0 values for {insert.columns.len()} columns"))
      }
    },
    ast.InsertSelect(source_select) => {
      let select = ast.Select(with_clause: insert.with_clause, body: source_select.body, order_by: source_select.order_by, limit: source_select.limit, offset: source_select.offset)
      let cursor = query.run_select(connection, select, parameters)?
      let actual = cursor.columns.len()
      let expected = if insert.columns.len() > 0 { insert.columns.len() } else { table.columns.len() }
      if actual != expected {
        if insert.columns.len() > 0 {
          return Err(failure.DbError.Sql(message: f"{actual} values for {expected} columns"))
        }
        return Err(failure.DbError.Sql(message: f"table {table.name} has {expected} columns but {actual} values were supplied"))
      }
    },
  }
  let _ = compile_upserts(insert.upserts, table, upsert_scope, excluded_scope, context)?
  if insert.returning.len() > 0 {
    let _ = compile_returning(table, check_scope, insert.returning)?
  }
  Ok(())
}

## Runs the prepare-time validation of one UPDATE without executing it.
export proc validate_update(connection: conn.Connection, update: ast.Update, parameters: List[value.Value]) -> Result[Unit, failure.DbError] {
  let context = trig.no_trigger_context()
  if update.with_clause != null {
    let clause = update.with_clause ?? ast.WithClause(recursive: false, tables: [])
    match cte.check_duplicate_names(clause.tables) {
      Ok(_) => {},
      Err(error) => { return Err(error) },
    }
  }
  let limits = connection.limits
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let schema_name = update.target.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(update.target.table.name)) {
      Ok(view) => {
        let _ = view
        return Ok(())
      },
      Err(_) => {},
    }
  }
  let table = resolve_update_target(cat, update.target.table, true)?
  check_index_hint(update.target.hint)?
  validate_table_indexes(table, cat)?
  if fts_sql.is_virtual(table) { return Ok(()) }
  let target_name = if update.target.alias != null { update.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  let source_plan = match resolve_update_source(connection, cat, update.source, parameters, update.with_clause, max_payload(limits), false) {
    Ok(plan) => plan,
    Err(error) => { return Err(error) },
  }
  var source_scope = relation.Scope(columns: [])
  match source_plan {
    HasSourcePlan(plan) => { source_scope = plan.scope },
    NoSourcePlan => {},
  }
  let combined_scope = relation.Scope(columns: target_scope.columns + source_scope.columns)
  if update.filter != null {
    let filter = update.filter ?? ast.Literal(value.SqlNull)
    validate_expr_ctx(filter, [combined_scope], context)?
  }
  let compiled = compile_assignments(connection, table, target_scope, update.assignments, combined_scope, parameters, update.with_clause, context)?
  if update.returning.len() > 0 {
    let _ = compile_returning(table, returning_scope, update.returning)?
  }
  if connection.foreign_keys {
    let touch_info = compiled_touch(table, compiled)
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchUpdate, table: table.name, modified_columns: touch_info.columns, rowid_modified: touch_info.rowid_modified, multiwrite: false)
    foreign_key.validate_touch(cat, touch)?
  }
  Ok(())
}

## Runs the prepare-time validation of one DELETE without executing it.
export proc validate_delete(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value]) -> Result[Unit, failure.DbError] {
  let context = trig.no_trigger_context()
  let _ = parameters
  if deletion.with_clause != null {
    let clause = deletion.with_clause ?? ast.WithClause(recursive: false, tables: [])
    match cte.check_duplicate_names(clause.tables) {
      Ok(_) => {},
      Err(error) => { return Err(error) },
    }
  }
  let limits = connection.limits
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let schema_name = deletion.target.table.schema
  if schema_name == null or ident_eq(schema_name ?? "", "main") {
    match cat.schema.views.get(ascii_fold(deletion.target.table.name)) {
      Ok(view) => {
        let _ = view
        return Ok(())
      },
      Err(_) => {},
    }
  }
  let table = resolve_update_target(cat, deletion.target.table, false)?
  check_index_hint(deletion.target.hint)?
  validate_table_indexes(table, cat)?
  if fts_sql.is_virtual(table) { return Ok(()) }
  let target_name = if deletion.target.alias != null { deletion.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  if deletion.filter != null {
    let filter = deletion.filter ?? ast.Literal(value.SqlNull)
    validate_expr_ctx(filter, [target_scope], context)?
  }
  if deletion.returning.len() > 0 {
    let _ = compile_returning(table, returning_scope, deletion.returning)?
  }
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchDelete, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: false)
    foreign_key.validate_touch(cat, touch)?
  }
  Ok(())
}
