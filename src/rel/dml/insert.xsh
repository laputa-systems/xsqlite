##! INSERT over a snapshot: VALUES, DEFAULT VALUES and SELECT rows with column defaults, affinity, STRICT checks, NOT NULL, CHECK, UNIQUE and primary key enforcement, rowid choice, AUTOINCREMENT, index maintenance, WITHOUT ROWID, RETURNING, last_rowid, changes and foreign key actions and checks when the connection flag is on. Conflict clauses, upserts, triggers, expression indexes and partial indexes fail with Unsupported before any change; a failed statement leaves the caller's snapshot untouched.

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
use src.rel.query.core as query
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

proc refuse_conflict_clauses(insert: ast.Insert, table: schema.Table) -> Result[Unit, failure.DbError] {
  if insert.conflict != ast.ConflictDefault {
    return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "INSERT OR " + conflict_clause_name(insert.conflict) + " is not supported"))
  }
  if insert.upserts.len() > 0 {
    let first = insert.upserts[0]
    if first.assignments == null {
      return Err(failure.DbError.Unsupported(feature: "upsert", message: "ON CONFLICT DO NOTHING is not supported"))
    }
    return Err(failure.DbError.Unsupported(feature: "upsert", message: "ON CONFLICT DO UPDATE is not supported"))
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

proc check_no_insert_triggers(cat: catalog.Catalog, table_name: Str) -> Result[Unit, failure.DbError] {
  for {key: ignored, value: trigger} in cat.schema.triggers {
    match trigger.definition.event {
      ast.OnInsert => {
        if ident_eq(trigger.definition.table.name, table_name) {
          return Err(failure.DbError.Unsupported(feature: "trigger", message: f"trigger {trigger.name} is not supported"))
        }
      },
      else => {},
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
        check_no_insert_triggers(cat, object.name)?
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
      check_no_insert_triggers(cat, table.name)?
      return Ok(table)
    },
    Err(_) => {},
  }
  match cat.schema.views.get(key) {
    Ok(view) => {
      check_no_insert_triggers(cat, view.name)?
      return Err(failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view"))
    },
    Err(_) => {},
  }
  let display = if schema_name != null { (schema_name ?? "") + "." + name.name } else { name.name }
  Err(failure.DbError.Sql(message: "no such table: " + display))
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

## Applies one parsed INSERT statement to a connection and returns the next connection with its RETURNING cursor. Failed statements return an error without changing the caller's connection or snapshot.
export proc run_insert(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  let ignore_checks = pragma.decode(connection.pragmas).ignore_check_constraints
  if insert.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  if insert.conflict != ast.ConflictDefault {
    return Err(failure.DbError.Unsupported(feature: "conflict clause", message: "INSERT OR " + conflict_clause_name(insert.conflict) + " is not supported"))
  }
  if insert.upserts.len() > 0 {
    let first = insert.upserts[0]
    if first.assignments == null {
      return Err(failure.DbError.Unsupported(feature: "upsert", message: "ON CONFLICT DO NOTHING is not supported"))
    }
    return Err(failure.DbError.Unsupported(feature: "upsert", message: "ON CONFLICT DO UPDATE is not supported"))
  }
  let stmt_now = time.now()
  let limits = connection.limits
  let cap = max_payload(limits)
  let facts_pre = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
  let writable = space.open(connection.snapshot)?
  let cat = catalog.load_catalog(writable, limits)?
  let table = resolve_target(cat, insert.table)?
  refuse_conflict_clauses(insert, table)?
  validate_table_indexes(table, cat)?
  let mapping = build_column_mapping(table, insert.columns)?
  var source_rows: List[List[value.Value]] = []
  var defaults_row = false
  match insert.source {
    ast.InsertDefaults => {
      if insert.columns.len() > 0 {
        return Err(failure.DbError.Sql(message: f"0 values for {insert.columns.len()} columns"))
      }
      defaults_row = true
      source_rows += [[]]
    },
    ast.InsertSelect(select) => {
      let source_connection = conn.Connection(mode: connection.mode, snapshot: connection.snapshot, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, pragmas: connection.pragmas)
      let cursor = query.run_select(source_connection, select, parameters)?
      let actual = cursor.columns.len()
      let expected = if insert.columns.len() > 0 { insert.columns.len() } else { table.columns.len() }
      if actual != expected {
        if insert.columns.len() > 0 {
          return Err(failure.DbError.Sql(message: f"{actual} values for {expected} columns"))
        }
        return Err(failure.DbError.Sql(message: f"table {table.name} has {expected} columns but {actual} values were supplied"))
      }
      source_rows = collect_value_rows(cursor.rows)?
    },
  }
  let scope = table_scope(table, table.name)
  var return_plan: ReturnPlanOption = NoReturnPlan
  var return_names: List[Str] = []
  if insert.returning.len() > 0 {
    let compiled = compile_returning(table, scope, insert.returning)?
    return_names = compiled.names
    return_plan = HasReturnPlan(compiled)
  }
  var return_rows: List[List[value.Value]] = []
  var current = writable
  var max_present = false
  var max_rowid = 0
  if !table.body.without_rowid {
    let maybe_max = max_existing_rowid(current, table.root_page, cap)?
    if maybe_max != null {
      max_present = true
      max_rowid = maybe_max ?? 0
    }
  }
  let autoinc = has_autoincrement(table)
  var seq_present = false
  var seq_rowid = 0
  var seq_old = 0
  var seq_value = 0
  if autoinc {
    let loaded = load_sequence(current, cat, table.name, cap)?
    seq_present = loaded.present
    seq_rowid = loaded.rowid
    seq_old = loaded.value
    seq_value = loaded.value
  }
  let origins = cat.origins
  let pk_columns = primary_key_columns(table, origins)
  var inserted = 0
  var last_rowid = connection.last_rowid
  var changes: List[foreign_key.RowChange] = []
  for source_row in source_rows {
    var raw_values: List[value.Value] = []
    var j = 0
    while j < table.columns.len() {
      let column = table.columns[j]
      if table.rowid_alias != null and j == (table.rowid_alias ?? -1) {
        raw_values += [value.SqlNull]
      } else if defaults_row or mapping.column_sources[j] < 0 {
        raw_values += [evaluate_default(column, facts_pre, parameters, limits)?]
      } else {
        raw_values += [source_row[mapping.column_sources[j]]]
      }
      j += 1
    }
    let uses_rowid = !table.body.without_rowid
    var rowid_value = 0
    if uses_rowid {
      var rowid_raw = value.SqlNull
      if !defaults_row {
        if mapping.rowid_source != null {
          let source_index = mapping.rowid_source ?? 0
          rowid_raw = source_row[source_index]
        }
      }
      let converted_rowid = affinity.apply_for_storage(value.IntegerAffinity, rowid_raw)
      var explicit_rowid = false
      var explicit_number = 0
      match converted_rowid {
        value.SqlNull => {},
        value.SqlInt(number) => {
          explicit_rowid = true
          explicit_number = number
        },
        else => { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) },
      }
      if explicit_rowid {
        rowid_value = explicit_number
      } else if autoinc {
        let chosen = choose_autoincrement_rowid(max_present, max_rowid, seq_value)?
        rowid_value = chosen
        seq_value = chosen
      } else {
        let chosen = choose_plain_rowid(current, table.root_page, max_present, max_rowid, cap)?
        rowid_value = chosen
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
    check_not_null(table, pk_columns, row_values)?
    let has_checks = table_has_checks(table)
    if table.body.strict and has_checks {
      check_strict(table, row_values)?
    }
    var extended_row = row_values
    if uses_rowid {
      extended_row += [value.SqlInt(rowid_value)]
    }
    if !ignore_checks {
      check_table_checks(table, scope, extended_row, facts_pre, parameters, limits)?
    }
    if uses_rowid {
      check_rowid_conflict(current, table, rowid_value, cap)?
    }
    if table.body.strict and !has_checks {
      check_strict(table, row_values)?
    }
    check_unique_indexes_reverse(current, table, row_values, origins, cap)?
    if uses_rowid {
      current = insert_rowid_row(current, table, rowid_value, row_values, limits)?
      current = insert_rowid_indexes(current, table, row_values, rowid_value, limits)?
      if !max_present or rowid_value > max_rowid {
        max_present = true
        max_rowid = rowid_value
      }
      if autoinc and rowid_value > seq_value {
        seq_value = rowid_value
      }
      last_rowid = rowid_value
    } else {
      current = insert_without_rowid_row(current, table, row_values, limits)?
      current = insert_without_rowid_indexes(current, table, row_values, limits)?
    }
    inserted += 1
    var inserted_rowid: Int? = null
    if uses_rowid { inserted_rowid = rowid_value }
    changes += [foreign_key.inserted_change(table.name, schema.Row(rowid: inserted_rowid, values: row_values))]
    match return_plan {
      HasReturnPlan(plan) => {
        let row_facts = relation.Facts(last_rowid: if uses_rowid { rowid_value } else { connection.last_rowid }, changes: connection.changes, total_changes: connection.total_changes, now_ms: stmt_now)
        let out_row = eval_returning(plan, scope, extended_row, parameters, row_facts, limits)?
        return_rows += [out_row]
      },
      NoReturnPlan => {},
    }
  }
  if autoinc {
    if !seq_present or seq_value > seq_old {
      var existing_rowid: Int? = null
      if seq_present {
        existing_rowid = seq_rowid
      }
      current = write_sequence(current, cat, table.name, existing_rowid, seq_value, limits, cap)?
    }
  }
  var action_changes = 0
  if connection.foreign_keys {
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchInsert, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: insert_is_multiwrite(insert, source_rows.len()))
    let enforced = match foreign_key.enforce_statement(connection.snapshot, current, cat, touch, changes, facts_pre, parameters, limits, false, connection.state != transaction.AutoCommit) {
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
    current = enforced.snapshot
    action_changes = enforced.action_changes
  }
  let updated = conn.Connection(mode: connection.mode, snapshot: current, schema: connection.schema, state: connection.state, journal: connection.journal, sync: connection.sync, limits: connection.limits, foreign_keys: connection.foreign_keys, savepoints: connection.savepoints, last_rowid: last_rowid, changes: inserted, total_changes: connection.total_changes + inserted + action_changes, pragmas: connection.pragmas)
  let cursor = conn.Cursor(columns: return_names, rows: materialized_rows(return_rows))
  Ok(conn.Execution(connection: updated, cursor: cursor))
}
