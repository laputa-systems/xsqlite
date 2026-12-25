##! UPDATE and DELETE over a snapshot: WHERE, several assignments, row values, table aliases, UPDATE FROM a table source, primary key and rowid changes, RETURNING, index maintenance, constraint enforcement and foreign key actions and checks when the connection flag is on. Conflict clauses, common table expressions, triggers for the target event, expression and partial indexes, subqueries, joins and views as UPDATE FROM sources fail Unsupported before any change; a failed statement leaves the caller's snapshot untouched.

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
use src.rel.dml.foreign_key as foreign_key
use src.rel.expr as rel_expr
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

type ReturnItem = {name: Str, source: ReturnSource}
enum ReturnSource { ReturnColumn(Int), ReturnExpr(ast.Expr) }
type ReturnPlan = {names: List[Str], items: List[ReturnItem]}
enum ReturnPlanOption { NoReturnPlan, HasReturnPlan(ReturnPlan) }

enum ColumnResolution { ColumnFound(Int, Int, Bool), ColumnString, ColumnMissing }
enum AssignTarget { AssignColumn(Int), AssignRowid }
type CompiledAssignment = {targets: List[AssignTarget], expr: ast.Expr}
type TargetMatch = {old_rowid: Int?, old_values: List[value.Value], source_values: List[value.Value]}
type TableSourcePlan = {scope: relation.Scope, rows: List[List[value.Value]]}
enum SourcePlan { NoSourcePlan, HasSourcePlan(TableSourcePlan) }
type NewRow = {rowid: Int?, values: List[value.Value], extended: List[value.Value], modified_columns: List[Int], rowid_modified: Bool}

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
    else => failure.DbError.Misuse(message: "unclassified update error"),
  }
}

proc dispatch_scalar(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

pure conflict_clause_name(conflict: ast.Conflict) -> Str {
  match conflict {
    ast.ConflictRollback => "ROLLBACK",
    ast.ConflictAbort => "ABORT",
    ast.ConflictFail => "FAIL",
    ast.ConflictIgnore => "IGNORE",
    ast.ConflictReplace => "REPLACE",
    ast.ConflictDefault => "ABORT",
  }
}

proc refuse_update_conflict_clauses(update: ast.Update, table: schema.Table) -> Result[Unit, failure.DbError] {
  if update.conflict != ast.ConflictDefault {
    return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "UPDATE OR " + conflict_clause_name(update.conflict) + " is not supported"))
  }
  for column in table.columns {
    if column.definition.primary_key_conflict != ast.ConflictDefault {
      return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "PRIMARY KEY ON CONFLICT " + conflict_clause_name(column.definition.primary_key_conflict) + " is not supported"))
    }
    if column.definition.not_null_conflict != ast.ConflictDefault {
      return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "NOT NULL ON CONFLICT " + conflict_clause_name(column.definition.not_null_conflict) + " is not supported"))
    }
    if column.definition.unique_conflict != ast.ConflictDefault {
      return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "UNIQUE ON CONFLICT " + conflict_clause_name(column.definition.unique_conflict) + " is not supported"))
    }
  }
  for key in table.body.keys {
    if key.conflict != ast.ConflictDefault {
      return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "ON CONFLICT " + conflict_clause_name(key.conflict) + " is not supported"))
    }
  }
  Ok(())
}

proc check_target_triggers(cat: catalog.Catalog, table_name: Str, is_update: Bool) -> Result[Unit, failure.DbError] {
  for {key: ignored, value: trigger} in cat.schema.triggers {
    if ident_eq(trigger.definition.table.name, table_name) {
      let fires = match trigger.definition.event {
        ast.OnInsert => false,
        ast.OnDelete => !is_update,
        ast.OnUpdate(_) => is_update,
      }
      if fires {
        return Err(failure.DbError.Unsupported(feature: "trigger", message: f"trigger {trigger.name} is not supported"))
      }
    }
  }
  Ok(())
}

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
    if index.filter != null {
      return Err(failure.DbError.Unsupported(feature: "partial index", message: "partial indexes are not supported"))
    }
    let synthetic_pk = index.automatic and index.root_page == table.root_page
    for key in index.keys {
      if key.column == null {
        if synthetic_pk {
          return Err(failure.DbError.Unsupported(feature: "expression primary key", message: "expression primary key is not supported"))
        }
        return Err(failure.DbError.Unsupported(feature: "expression index", message: "expression indexes are not supported"))
      }
    }
  }
  Ok(())
}

proc resolve_target(cat: catalog.Catalog, name: ast.TableName, is_update: Bool) -> Result[schema.Table, failure.DbError] {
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
        check_target_triggers(cat, object.name, is_update)?
        return Err(failure.DbError.Sql(message: f"cannot modify {object.name} because it is a view"))
      }
      if object.kind == "table" {
        return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
      }
    },
    Err(_) => {},
  }
  match cat.schema.tables.get(key) {
    Ok(table) => {
      check_target_triggers(cat, table.name, is_update)?
      return Ok(table)
    },
    Err(_) => {},
  }
  match cat.schema.views.get(key) {
    Ok(view) => {
      check_target_triggers(cat, view.name, is_update)?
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

pure column_affinity(table: schema.Table, column: schema.Column) -> value.Affinity {
  if table.body.strict {
    let declared = column.definition.declared_type ?? ""
    if ascii_fold(declared) == "any" {
      return value.BlobAffinity
    }
  }
  column.affinity
}

pure table_scope(table: schema.Table, source_name: Str) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  for column in table.columns {
    columns += [relation.ScopeColumn(source: source_name, name: column.definition.name, affinity: column_affinity(table, column), collation: column.collation, hidden: column.hidden, rowid: false)]
  }
  if !table.body.without_rowid {
    var rowid_name = "rowid"
    if table.rowid_alias != null {
      rowid_name = table.columns[table.rowid_alias ?? 0].definition.name
    }
    columns += [relation.ScopeColumn(source: source_name, name: rowid_name, affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true)]
  }
  relation.Scope(columns: columns)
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

proc validate_expr(expr: ast.Expr, scopes: List[relation.Scope]) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Ok(()),
    ast.Column(reference) => {
      let resolved = resolve_column_ref(reference, scopes)?
      match resolved {
        ColumnFound(_, _, _) => Ok(()),
        ColumnString => Ok(()),
        ColumnMissing => Err(failure.DbError.Sql(message: "no such column: " + column_display(reference))),
      }
    },
    ast.Unary(_, inner) => validate_expr(inner, scopes),
    ast.Binary(op, left, right) => {
      match op {
        ast.JsonExtract => Err(failure.DbError.Unsupported(feature: "json function", message: "JSON operator is not supported")),
        ast.JsonExtractText => Err(failure.DbError.Unsupported(feature: "json function", message: "JSON operator is not supported")),
        else => {
          validate_expr(left, scopes)?
          validate_expr(right, scopes)
        },
      }
    },
    ast.Pattern(test) => {
      validate_expr(test.subject, scopes)?
      validate_expr(test.pattern, scopes)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_expr(inner, scopes)?
      }
      Ok(())
    },
    ast.Between(range) => {
      validate_expr(range.subject, scopes)?
      validate_expr(range.low, scopes)?
      validate_expr(range.high, scopes)
    },
    ast.In(test) => {
      validate_expr(test.subject, scopes)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_expr(item, scopes)?
          }
          Ok(())
        },
        ast.InSelect(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
        ast.InTable(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
      }
    },
    ast.Collate(inner, name) => {
      let _ = parse_collation(name)?
      validate_expr(inner, scopes)
    },
    ast.Cast(inner, _) => validate_expr(inner, scopes),
    ast.Case(node) => {
      if node.subject != null {
        let subject = node.subject ?? ast.Literal(value.SqlNull)
        validate_expr(subject, scopes)?
      }
      for arm in node.arms {
        validate_expr(arm.condition, scopes)?
        validate_expr(arm.result, scopes)?
      }
      if node.otherwise != null {
        let other = node.otherwise ?? ast.Literal(value.SqlNull)
        validate_expr(other, scopes)?
      }
      Ok(())
    },
    ast.Function(call) => {
      for arg in call.args {
        validate_expr(arg, scopes)?
      }
      for term in call.order_by {
        validate_expr(term.expr, scopes)?
      }
      if call.filter != null {
        let filter = call.filter ?? ast.Literal(value.SqlNull)
        validate_expr(filter, scopes)?
      }
      let _ = function_dispatch.check_call(call.name, call.args.len(), call.star, call.distinct, call.order_by.len() > 0, call.filter != null, call.over != null)?
      Ok(())
    },
    ast.Exists(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
    ast.Scalar(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
    ast.RowValue(items) => {
      for item in items {
        validate_expr(item, scopes)?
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

proc eval_returning(plan: ReturnPlan, scope: relation.Scope, row: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[value.Value], failure.DbError] {
  var out: List[value.Value] = []
  for item in plan.items {
    match item.source {
      ReturnColumn(index) => out += [row[index]],
      ReturnExpr(expr) => {
        let env = relation.Env(scopes: [scope], rows: [row], parameters: parameters, facts: facts, limits: limits)
        let operand = rel_expr.evaluate(expr, env, dispatch_scalar, no_subquery)?
        out += [operand.value]
      },
    }
  }
  Ok(out)
}

pure contains_int(items: List[Int], target: Int) -> Bool {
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

proc check_not_null(table: schema.Table, pk_columns: List[Int], values: List[value.Value]) -> Result[Unit, failure.DbError] {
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

proc evaluate_check_rule(rule: ast.CheckRule, scope: relation.Scope, extended_row: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let env = relation.Env(scopes: [scope], rows: [extended_row], parameters: parameters, facts: facts, limits: limits)
  let operand = rel_expr.evaluate(rule.expr, env, dispatch_scalar, no_subquery)?
  if arithmetic.truth_of(operand.value) == value.IsFalse {
    let label = if rule.name != null { rule.name ?? rule.source_text } else { rule.source_text }
    return Err(failure.DbError.Constraint(kind: failure.CheckConstraint, message: "CHECK constraint failed: " + label))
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

proc check_table_checks(table: schema.Table, scope: relation.Scope, extended_row: List[value.Value], facts: relation.Facts, parameters: List[value.Value], limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  for column in table.columns {
    for rule in column.definition.checks {
      evaluate_check_rule(rule, scope, extended_row, facts, parameters, limits)?
    }
  }
  for rule in table.body.checks {
    evaluate_check_rule(rule, scope, extended_row, facts, parameters, limits)?
  }
  Ok(())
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

proc check_unique_index(snapshot: cpage.Snapshot, table: schema.Table, index: schema.Index, row_values: List[value.Value], origins: Map[Str], max_payload: Int) -> Result[Unit, failure.DbError] {
  if !index.unique { return Ok(()) }
  var target: List[value.Value] = []
  var has_null = false
  for key in index.keys {
    let position = key.column ?? 0
    let item = row_values[position]
    match item {
      value.SqlNull => { has_null = true },
      else => {},
    }
    target += [item]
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

proc check_unique_indexes_reverse(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], origins: Map[Str], max_payload: Int) -> Result[Unit, failure.DbError] {
  var i = table.indexes.len() - 1
  while i >= 0 {
    check_unique_index(snapshot, table, table.indexes[i], row_values, origins, max_payload)?
    i -= 1
  }
  Ok(())
}

proc check_rowid_conflict(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, max_payload: Int) -> Result[Unit, failure.DbError] {
  let found = table_tree.seek(snapshot, table.root_page, rowid, max_payload)?
  if found == null { return Ok(()) }
  if table.rowid_alias != null {
    let position = table.rowid_alias ?? 0
    return Err(failure.DbError.Constraint(kind: failure.PrimaryKeyConstraint, message: f"UNIQUE constraint failed: {table.name}.{table.columns[position].definition.name}"))
  }
  Err(failure.DbError.Constraint(kind: failure.RowidConstraint, message: f"UNIQUE constraint failed: {table.name}.rowid"))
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

proc delete_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, rowid: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  table_write.delete(snapshot, table.root_page, rowid, limits)
}

proc insert_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    var values: List[value.Value] = []
    for key in index.keys {
      let position = key.column ?? 0
      values += [row_values[position]]
    }
    values += [value.SqlInt(rowid)]
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.insert(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc delete_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], rowid: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    var values: List[value.Value] = []
    for key in index.keys {
      let position = key.column ?? 0
      values += [row_values[position]]
    }
    values += [value.SqlInt(rowid)]
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.delete(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

pure primary_key_parts(primary: schema.Index) -> List[ordering.KeyPart] {
  var parts: List[ordering.KeyPart] = []
  for key in primary.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  parts
}

pure primary_key_positions(primary: schema.Index) -> List[Int] {
  var positions: List[Int] = []
  for key in primary.keys {
    positions += [key.column ?? -1]
  }
  positions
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

proc insert_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let primary = find_synthetic_primary(table)?
  let storage_values = without_rowid_storage_values(table, row_values)?
  let parts = primary_key_parts(primary)
  index_write.insert(snapshot, table.root_page, parts, storage_values, limits)
}

proc delete_without_rowid_row(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let primary = find_synthetic_primary(table)?
  let storage_values = without_rowid_storage_values(table, row_values)?
  let parts = primary_key_parts(primary)
  index_write.delete(snapshot, table.root_page, parts, storage_values, limits)
}

proc without_rowid_index_values(table: schema.Table, index: schema.Index, row_values: List[value.Value]) -> Result[List[value.Value], failure.DbError] {
  let primary = find_synthetic_primary(table)?
  var values: List[value.Value] = []
  for key in index.keys {
    let position = key.column ?? 0
    values += [row_values[position]]
  }
  for pk_key in primary.keys {
    let pk_column = pk_key.column ?? -1
    var covered = false
    for existing in index.keys {
      let current_column = existing.column ?? -2
      if current_column == pk_column and existing.collation == pk_key.collation {
        covered = true
      }
    }
    if !covered {
      values += [row_values[pk_column]]
    }
  }
  Ok(values)
}

proc insert_without_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      continue
    }
    let values = without_rowid_index_values(table, index, row_values)?
    let parts = catalog.index_key_parts(table, index)?
    current = index_write.insert(current, index.root_page, parts, values, limits)?
  }
  Ok(current)
}

proc delete_without_rowid_indexes(snapshot: cpage.Snapshot, table: schema.Table, row_values: List[value.Value], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      continue
    }
    let values = without_rowid_index_values(table, index, row_values)?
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
  if without_rowid { return values }
  var out = values
  out += [value.SqlInt(rowid ?? 0)]
  out
}

proc resolve_update_source(snapshot: cpage.Snapshot, cat: catalog.Catalog, source: ast.Source?, max_payload: Int) -> Result[SourcePlan, failure.DbError] {
  if source == null { return Ok(NoSourcePlan) }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(ts) => {
      check_index_hint(ts.hint)?
      let table = resolve_update_source_table(cat, ts.table)?
      let source_name = if ts.alias != null { ts.alias ?? table.name } else { table.name }
      let scope = table_scope(table, source_name)
      let scanned = collect_scan_rows(snapshot, table, max_payload)?
      var rows: List[List[value.Value]] = []
      for row in scanned {
        rows += [extended_row(row.values, row.rowid, table.body.without_rowid)]
      }
      Ok(HasSourcePlan(TableSourcePlan(scope: scope, rows: rows)))
    },
    ast.FromSelect(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries in FROM are not supported")),
    ast.FromFunction(_) => Err(failure.DbError.Unsupported(feature: "table-valued function", message: "table-valued functions are not supported")),
    ast.FromJoin(_) => Err(failure.DbError.Unsupported(feature: "join", message: "joins are not supported")),
  }
}

proc filter_accepts(filter: ast.Expr?, scope: relation.Scope, row: List[value.Value], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[Bool, failure.DbError] {
  if filter == null { return Ok(true) }
  let expr = filter ?? ast.Literal(value.SqlNull)
  let env = relation.Env(scopes: [scope], rows: [row], parameters: parameters, facts: facts, limits: limits)
  let operand = rel_expr.evaluate(expr, env, dispatch_scalar, no_subquery)?
  Ok(arithmetic.truth_of(operand.value) == value.IsTrue)
}

proc compile_assignments(table: schema.Table, target_scope: relation.Scope, assignments: List[ast.Assignment], expr_scope: relation.Scope) -> Result[List[CompiledAssignment], failure.DbError] {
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
    validate_expr(assignment.expr, [expr_scope])?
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

pure clone_values(items: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  for item in items {
    out += [item]
  }
  out
}

proc apply_assignments(table: schema.Table, compiled: List[CompiledAssignment], old_values: List[value.Value], old_rowid: Int?, env: relation.Env) -> Result[NewRow, failure.DbError] {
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
          let operand = rel_expr.evaluate(item, env, dispatch_scalar, no_subquery)?
          incoming += [operand.value]
        }
      },
      else => {
        let operand = rel_expr.evaluate(assignment.expr, env, dispatch_scalar, no_subquery)?
        incoming += [operand.value]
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

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc finish_execution(connection: conn.Connection, snapshot: cpage.Snapshot, return_names: List[Str], return_rows: List[List[value.Value]], changed: Int, action_changes: Int, last_rowid: Int) -> Result[conn.Execution, failure.DbError] {
  let updated = conn.Connection(mode: connection.mode, snapshot: snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: last_rowid, changes: changed, total_changes: connection.total_changes + changed + action_changes, pragmas: connection.pragmas)
  let cursor = conn.Cursor(columns: return_names, rows: materialized_rows(return_rows))
  Ok(conn.Execution(connection: updated, cursor: cursor))
}

## Applies one parsed UPDATE statement to a connection and returns the next connection with its RETURNING cursor. Failed statements return an error without changing the caller's connection or snapshot.
export proc run_update(connection: conn.Connection, update: ast.Update, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  let ignore_checks = pragma.decode(connection.pragmas).ignore_check_constraints
  if update.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  if update.conflict != ast.ConflictDefault {
    return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "UPDATE OR " + conflict_clause_name(update.conflict) + " is not supported"))
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let table = resolve_target(cat, update.target.table, true)?
  check_index_hint(update.target.hint)?
  refuse_update_conflict_clauses(update, table)?
  validate_table_indexes(table, cat)?
  let target_name = if update.target.alias != null { update.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  let source_plan = resolve_update_source(connection.snapshot, cat, update.source, cap)?
  var combined_scope = target_scope
  match source_plan {
    HasSourcePlan(plan) => {
      combined_scope = relation.Scope(columns: target_scope.columns + plan.scope.columns)
    },
    NoSourcePlan => {},
  }
  if update.filter != null {
    let filter = update.filter ?? ast.Literal(value.SqlNull)
    validate_expr(filter, [combined_scope])?
  }
  let compiled = compile_assignments(table, target_scope, update.assignments, combined_scope)?
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if update.returning.len() > 0 {
    let compiled_return = compile_returning(table, returning_scope, update.returning)?
    return_names = compiled_return.names
    return_plan = HasReturnPlan(compiled_return)
  }
  var touch_columns: List[Int] = []
  var touch_rowid_modified = false
  for assignment in compiled {
    for target in assignment.targets {
      match target {
        AssignColumn(position) => {
          if !contains_int(touch_columns, position) { touch_columns += [position] }
        },
        AssignRowid => {
          touch_rowid_modified = true
          if table.rowid_alias != null and !contains_int(touch_columns, table.rowid_alias ?? -1) {
            touch_columns += [table.rowid_alias ?? -1]
          }
        },
      }
    }
  }
  let target_rows = collect_scan_rows(connection.snapshot, table, cap)?
  var matches: List[TargetMatch] = []
  for row in target_rows {
    let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
    var matched = false
    var matched_source: List[value.Value] = []
    match source_plan {
      NoSourcePlan => {
        matched = filter_accepts(update.filter, combined_scope, old_extended, parameters, facts_pre, limits)?
      },
      HasSourcePlan(plan) => {
        for source_row in plan.rows {
          let combined_row = old_extended + source_row
          if filter_accepts(update.filter, combined_scope, combined_row, parameters, facts_pre, limits)? {
            matched = true
            matched_source = source_row
          }
        }
      },
    }
    if matched {
      matches += [TargetMatch(old_rowid: row.rowid, old_values: row.values, source_values: matched_source)]
    }
  }
  let origins = cat.origins
  let pk_columns = primary_key_columns(table, origins)
  let check_scope = table_scope(table, table.name)
  var current = writable
  var changed = 0
  var return_rows: List[List[value.Value]] = []
  var changes: List[foreign_key.RowChange] = []
  for item in matches {
    let old_rowid = item.old_rowid ?? 0
    let old_extended = extended_row(item.old_values, item.old_rowid, table.body.without_rowid)
    let combined_row = old_extended + item.source_values
    let env = relation.Env(scopes: [combined_scope], rows: [combined_row], parameters: parameters, facts: facts_pre, limits: limits)
    let new_row = apply_assignments(table, compiled, item.old_values, item.old_rowid, env)?
    if table.body.without_rowid {
      current = delete_without_rowid_row(current, table, item.old_values, limits)?
      current = delete_without_rowid_indexes(current, table, item.old_values, limits)?
    } else {
      current = delete_rowid_row(current, table, old_rowid, limits)?
      current = delete_rowid_indexes(current, table, item.old_values, old_rowid, limits)?
    }
    check_not_null(table, pk_columns, new_row.values)?
    let has_checks = table_has_checks(table)
    if table.body.strict and has_checks {
      check_strict(table, new_row.values)?
    }
    if !ignore_checks {
      check_table_checks(table, check_scope, new_row.extended, facts_pre, parameters, limits)?
    }
    let new_rowid = new_row.rowid ?? 0
    if !table.body.without_rowid {
      check_rowid_conflict(current, table, new_rowid, cap)?
    }
    if table.body.strict and !has_checks {
      check_strict(table, new_row.values)?
    }
    check_unique_indexes_reverse(current, table, new_row.values, origins, cap)?
    if table.body.without_rowid {
      current = insert_without_rowid_row(current, table, new_row.values, limits)?
      current = insert_without_rowid_indexes(current, table, new_row.values, limits)?
    } else {
      current = insert_rowid_row(current, table, new_rowid, new_row.values, limits)?
      current = insert_rowid_indexes(current, table, new_row.values, new_rowid, limits)?
    }
    changed += 1
    changes += [foreign_key.updated_change(table.name, schema.Row(rowid: item.old_rowid, values: item.old_values), schema.Row(rowid: new_row.rowid, values: new_row.values), new_row.modified_columns, new_row.rowid_modified)]
    match return_plan {
      HasReturnPlan(plan) => {
        return_rows += [eval_returning(plan, returning_scope, new_row.extended, parameters, facts_pre, limits)?]
      },
      NoReturnPlan => {},
    }
  }
  var snapshot = if changed == 0 { connection.snapshot } else { current }
  var action_changes = 0
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchUpdate, table: table.name, modified_columns: touch_columns, rowid_modified: touch_rowid_modified, multiwrite: matches.len() > 1)
    let enforced = match foreign_key.enforce_statement(connection.snapshot, snapshot, cat, touch, changes, facts_pre, parameters, limits, false, connection.state != transaction.AutoCommit) {
      Ok(found) => found,
      Err(error) => {
        match error {
          foreign_key.FkEnforcementError.Rejected {cause, deferred_commit: ignored} => {
            let _ = ignored
            return Err(cause)
          },
        }
      },
    }
    snapshot = enforced.snapshot
    action_changes = enforced.action_changes
  }
  finish_execution(connection, snapshot, return_names, return_rows, changed, action_changes, connection.last_rowid)
}

## Applies one parsed DELETE statement to a connection and returns the next connection with its RETURNING cursor. Failed statements return an error without changing the caller's connection or snapshot.
export proc run_delete(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  if deletion.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let table = resolve_target(cat, deletion.target.table, false)?
  check_index_hint(deletion.target.hint)?
  validate_table_indexes(table, cat)?
  let target_name = if deletion.target.alias != null { deletion.target.alias ?? table.name } else { table.name }
  let target_scope = table_scope(table, target_name)
  let returning_scope = table_scope(table, table.name)
  if deletion.filter != null {
    let filter = deletion.filter ?? ast.Literal(value.SqlNull)
    validate_expr(filter, [target_scope])?
  }
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if deletion.returning.len() > 0 {
    let compiled_return = compile_returning(table, returning_scope, deletion.returning)?
    return_names = compiled_return.names
    return_plan = HasReturnPlan(compiled_return)
  }
  let target_rows = collect_scan_rows(connection.snapshot, table, cap)?
  var matches: List[TargetMatch] = []
  for row in target_rows {
    let old_extended = extended_row(row.values, row.rowid, table.body.without_rowid)
    let matched = filter_accepts(deletion.filter, target_scope, old_extended, parameters, facts_pre, limits)?
    if matched {
      matches += [TargetMatch(old_rowid: row.rowid, old_values: row.values, source_values: [])]
    }
  }
  var current = writable
  var changed = 0
  var return_rows: List[List[value.Value]] = []
  var changes: List[foreign_key.RowChange] = []
  for item in matches {
    let old_rowid = item.old_rowid ?? 0
    let old_extended = extended_row(item.old_values, item.old_rowid, table.body.without_rowid)
    changes += [foreign_key.deleted_change(table.name, schema.Row(rowid: item.old_rowid, values: item.old_values))]
    if table.body.without_rowid {
      current = delete_without_rowid_row(current, table, item.old_values, limits)?
      current = delete_without_rowid_indexes(current, table, item.old_values, limits)?
    } else {
      current = delete_rowid_row(current, table, old_rowid, limits)?
      current = delete_rowid_indexes(current, table, item.old_values, old_rowid, limits)?
    }
    changed += 1
    match return_plan {
      HasReturnPlan(plan) => {
        return_rows += [eval_returning(plan, returning_scope, old_extended, parameters, facts_pre, limits)?]
      },
      NoReturnPlan => {},
    }
  }
  var snapshot = if changed == 0 { connection.snapshot } else { current }
  var action_changes = 0
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchDelete, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: matches.len() > 1)
    let enforced = match foreign_key.enforce_statement(connection.snapshot, snapshot, cat, touch, changes, facts_pre, parameters, limits, false, connection.state != transaction.AutoCommit) {
      Ok(found) => found,
      Err(error) => {
        match error {
          foreign_key.FkEnforcementError.Rejected {cause, deferred_commit: ignored} => {
            let _ = ignored
            return Err(cause)
          },
        }
      },
    }
    snapshot = enforced.snapshot
    action_changes = enforced.action_changes
  }
  finish_execution(connection, snapshot, return_names, return_rows, changed, action_changes, connection.last_rowid)
}
