##! Trigger programs for BEFORE, AFTER and INSTEAD OF triggers: matches triggers by target, time, event, UPDATE OF columns and reverse schema order, evaluates WHEN and NEW/OLD expressions, executes body statements through caller callbacks, applies RAISE actions, enforces limits.trigger_depth, skips triggers already active on the call stack unless PRAGMA recursive_triggers is on.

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
use src.rel.expr as rel_expr
use src.rel.query.core as query
use src.rel.query.functions as function_dispatch
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.storage.codec.record
use src.storage.tree.table as table_tree
use src.storage.tree.types as tree

## What a failed trigger program does to the enclosing statement.
export enum StopAction { StopAbort, StopFail, StopRollback }

## A failed statement with the connection state the action leaves behind.
export type DmlStop = {action: StopAction, connection: conn.Connection, cause: failure.DbError}

## NEW and OLD rows of one firing trigger. Each scope is null when that pseudo-row does not exist for the event.
export type TriggerFrame = {new_scope: relation.Scope?, new_row: List[value.Value], old_scope: relation.Scope?, old_row: List[value.Value]}

## Active trigger program state: the current NEW/OLD frame, trigger names on the call stack and nesting depth.
export type TriggerContext = {frame: TriggerFrame?, active: List[Str], depth: Int}

## A trigger context outside any trigger program.
export pure no_trigger_context() -> TriggerContext {
  TriggerContext(frame: null, active: [], depth: 0)
}

## Callbacks that execute trigger body statements with the enclosing trigger context.
export type TriggerHost = {
  insert_rows: proc(connection: conn.Connection, insert: ast.Insert, parameters: List[value.Value], context: TriggerContext) -> Result[conn.Execution, DmlStop],
  update_rows: proc(connection: conn.Connection, update: ast.Update, parameters: List[value.Value], context: TriggerContext) -> Result[conn.Execution, DmlStop],
  delete_rows: proc(connection: conn.Connection, deletion: ast.Delete, parameters: List[value.Value], context: TriggerContext) -> Result[conn.Execution, DmlStop],
}

## The connection after one trigger sequence, and whether the row operation is skipped by RAISE(IGNORE).
export type TriggerRun = {connection: conn.Connection, skip: Bool}

enum RaiseSignal { NoRaise, RaiseIgnoreSignal, RaiseAbortSignal(Str), RaiseFailSignal(Str), RaiseRollbackSignal(Str) }
enum EvalOutcome { EvalOperand(relation.Operand), EvalSignal(RaiseSignal) }
enum SelectOutcome { SelectDone, SelectIgnore, SelectAbort(Str), SelectFail(Str), SelectRollback(Str) }
enum BodyOutcome { BodyContinue(conn.Connection), BodySkip(conn.Connection) }
enum SimpleRowOutcome { SimpleNoRow, SimpleRow(List[value.Value]), SimpleSignal(RaiseSignal) }
type RawFlags = {has_parameter: Bool, has_raise: Bool, has_frame: Bool, has_returning: Bool}
type CompiledViewAssignment = {positions: List[Int], expr: ast.Expr}

pure empty_flags() -> RawFlags {
  RawFlags(has_parameter: false, has_raise: false, has_frame: false, has_returning: false)
}

pure merge_flags(left: RawFlags, right: RawFlags) -> RawFlags {
  RawFlags(has_parameter: left.has_parameter or right.has_parameter, has_raise: left.has_raise or right.has_raise, has_frame: left.has_frame or right.has_frame, has_returning: left.has_returning or right.has_returning)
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

pure contains_str(items: List[Str], target: Str) -> Bool {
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

pure column_display(reference: ast.ColumnRef) -> Str {
  if reference.schema != null {
    return f"{(reference.schema ?? "")}.{(reference.table ?? "")}.{reference.name}"
  }
  if reference.table != null {
    return f"{(reference.table ?? "")}.{reference.name}"
  }
  reference.name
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
    else => failure.DbError.Misuse(message: "unclassified trigger error"),
  }
}

proc dispatch_scalar(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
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

pure view_scope(columns: List[Str], source_name: Str) -> relation.Scope {
  var out: List[relation.ScopeColumn] = []
  for name in columns {
    out += [relation.ScopeColumn(source: source_name, name: name, affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)]
  }
  relation.Scope(columns: out)
}

## Builds the NEW and OLD frame for a table trigger.
export pure make_frame(table: schema.Table, have_new: Bool, new_extended: List[value.Value], have_old: Bool, old_extended: List[value.Value]) -> TriggerFrame {
  let new_s: relation.Scope? = if have_new { table_scope(table, "new") } else { null }
  let old_s: relation.Scope? = if have_old { table_scope(table, "old") } else { null }
  TriggerFrame(new_scope: new_s, new_row: if have_new { clone_values(new_extended) } else { [] }, old_scope: old_s, old_row: if have_old { clone_values(old_extended) } else { [] })
}

proc frame_scope_from_template(template: relation.Scope, source: Str) -> relation.Scope {
  var out: List[relation.ScopeColumn] = []
  for column in template.columns {
    out += [relation.ScopeColumn(source: source, name: column.name, affinity: column.affinity, collation: column.collation, hidden: false, rowid: false)]
  }
  relation.Scope(columns: out)
}

proc make_view_frame_from_scope(template: relation.Scope, have_new: Bool, new_values: List[value.Value], have_old: Bool, old_values: List[value.Value]) -> TriggerFrame {
  let new_s: relation.Scope? = if have_new { frame_scope_from_template(template, "new") } else { null }
  let old_s: relation.Scope? = if have_old { frame_scope_from_template(template, "old") } else { null }
  TriggerFrame(new_scope: new_s, new_row: if have_new { clone_values(new_values) } else { [] }, old_scope: old_s, old_row: if have_old { clone_values(old_values) } else { [] })
}

## Scopes contributed by a trigger frame for expression evaluation, NEW before OLD.
export pure frame_scopes(frame: TriggerFrame?) -> List[relation.Scope] {
  if frame == null { return [] }
  let f = frame ?? TriggerFrame(new_scope: null, new_row: [], old_scope: null, old_row: [])
  var out: List[relation.Scope] = []
  if f.new_scope != null { out += [f.new_scope ?? relation.Scope(columns: [])] }
  if f.old_scope != null { out += [f.old_scope ?? relation.Scope(columns: [])] }
  out
}

## Rows aligned with frame_scopes.
export pure frame_rows(frame: TriggerFrame?) -> List[List[value.Value]] {
  if frame == null { return [] }
  let f = frame ?? TriggerFrame(new_scope: null, new_row: [], old_scope: null, old_row: [])
  var out: List[List[value.Value]] = []
  if f.new_scope != null { out += [clone_values(f.new_row)] }
  if f.old_scope != null { out += [clone_values(f.old_row)] }
  out
}

pure frame_side_scope(frame: TriggerFrame, table_name: Str) -> relation.Scope? {
  if ident_eq(table_name, "new") { return frame.new_scope }
  if ident_eq(table_name, "old") { return frame.old_scope }
  null
}

## Validates a NEW or OLD qualified column reference against a trigger frame. Returns Ok(false) when the reference names another table.
export proc check_frame_column(frame: TriggerFrame?, reference: ast.ColumnRef) -> Result[Bool, failure.DbError] {
  if frame == null { return Ok(false) }
  if reference.table == null { return Ok(false) }
  let table_name = reference.table ?? ""
  if !ident_eq(table_name, "new") and !ident_eq(table_name, "old") { return Ok(false) }
  let f = frame ?? TriggerFrame(new_scope: null, new_row: [], old_scope: null, old_row: [])
  if reference.schema != null {
    return Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
  }
  let scope_opt = frame_side_scope(f, table_name)
  if scope_opt == null {
    return Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
  }
  let scope = scope_opt ?? relation.Scope(columns: [])
  var real_matches: List[Int] = []
  var rowid_matches: List[Int] = []
  var index = 0
  while index < scope.columns.len() {
    let column = scope.columns[index]
    if column.rowid {
      if is_rowid_name(reference.name) or ident_eq(column.name, reference.name) {
        rowid_matches += [index]
      }
    } else if ident_eq(column.name, reference.name) {
      real_matches += [index]
    }
    index += 1
  }
  if real_matches.len() == 1 { return Ok(true) }
  if real_matches.len() > 1 {
    return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
  }
  if rowid_matches.len() == 1 { return Ok(true) }
  if rowid_matches.len() > 1 {
    return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
  }
  Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
}

pure resolve_scope_column(reference: ast.ColumnRef, scopes: List[relation.Scope]) -> Result[Str, failure.DbError] {
  if reference.schema != null {
    if reference.double_quoted and reference.table == null {
      return Ok("string")
    }
    return Ok("missing")
  }
  var depth = 0
  while depth < scopes.len() {
    let scope = scopes[depth]
    var real_matches: List[Int] = []
    var rowid_matches: List[Int] = []
    var index = 0
    while index < scope.columns.len() {
      let column = scope.columns[index]
      let qualified = if reference.table != null {
        column.source != null and ident_eq(column.source ?? "", reference.table ?? "")
      } else {
        true
      }
      if qualified {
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
    if real_matches.len() == 1 { return Ok("found") }
    if real_matches.len() > 1 {
      return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
    }
    if rowid_matches.len() == 1 { return Ok("found") }
    if rowid_matches.len() > 1 {
      return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
    }
    depth += 1
  }
  if reference.double_quoted and reference.table == null and reference.schema == null {
    return Ok("string")
  }
  Ok("missing")
}

## Validates an expression against table scopes plus an optional trigger frame, enforcing that NEW and OLD columns must be qualified.
export proc validate_expr_frame(expr: ast.Expr, scopes: List[relation.Scope], frame: TriggerFrame?) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Ok(()),
    ast.Column(reference) => {
      let handled = check_frame_column(frame, reference)?
      if handled { return Ok(()) }
      let state = resolve_scope_column(reference, scopes)?
      if state == "found" or state == "string" {
        Ok(())
      } else {
        Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
      }
    },
    ast.Unary(_, inner) => validate_expr_frame(inner, scopes, frame),
    ast.Binary(op, left, right) => {
      let _ = op
      validate_expr_frame(left, scopes, frame)?
      validate_expr_frame(right, scopes, frame)
    },
    ast.Pattern(test) => {
      validate_expr_frame(test.subject, scopes, frame)?
      validate_expr_frame(test.pattern, scopes, frame)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_expr_frame(inner, scopes, frame)?
      }
      Ok(())
    },
    ast.Between(range) => {
      validate_expr_frame(range.subject, scopes, frame)?
      validate_expr_frame(range.low, scopes, frame)?
      validate_expr_frame(range.high, scopes, frame)
    },
    ast.In(test) => {
      validate_expr_frame(test.subject, scopes, frame)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_expr_frame(item, scopes, frame)?
          }
          Ok(())
        },
        ast.InSelect(_) => Ok(()),
        ast.InTable(_) => Ok(()),
      }
    },
    ast.Collate(inner, name) => {
      let _ = parse_collation(name)?
      validate_expr_frame(inner, scopes, frame)
    },
    ast.Cast(inner, _) => validate_expr_frame(inner, scopes, frame),
    ast.Case(node) => {
      if node.subject != null {
        let subject = node.subject ?? ast.Literal(value.SqlNull)
        validate_expr_frame(subject, scopes, frame)?
      }
      for arm in node.arms {
        validate_expr_frame(arm.condition, scopes, frame)?
        validate_expr_frame(arm.result, scopes, frame)?
      }
      if node.otherwise != null {
        let other = node.otherwise ?? ast.Literal(value.SqlNull)
        validate_expr_frame(other, scopes, frame)?
      }
      Ok(())
    },
    ast.Function(call) => {
      for arg in call.args {
        validate_expr_frame(arg, scopes, frame)?
      }
      for term in call.order_by {
        validate_expr_frame(term.expr, scopes, frame)?
      }
      if call.filter != null {
        let filter = call.filter ?? ast.Literal(value.SqlNull)
        validate_expr_frame(filter, scopes, frame)?
      }
      let _ = function_dispatch.check_call(call.name, call.args.len(), call.star, call.distinct, call.order_by.len() > 0, call.filter != null, call.over != null)?
      Ok(())
    },
    ast.Exists(_) => Ok(()),
    ast.Scalar(_) => Ok(()),
    ast.RowValue(items) => {
      for item in items {
        validate_expr_frame(item, scopes, frame)?
      }
      Ok(())
    },
    ast.Raise(_, message) => {
      if message != null {
        let inner = message ?? ast.Literal(value.SqlNull)
        validate_expr_frame(inner, scopes, frame)?
      }
      Ok(())
    },
  }
}

pure raise_message_text(item: value.Value) -> Str {
  match item {
    value.SqlNull => "",
    value.SqlInt(number) => f"{number}",
    value.SqlReal(number) => f"{number}",
    value.SqlText(data) => data.utf8() ?? "",
    value.SqlBlob(data) => data.decode_lossy(),
  }
}

proc eval_raise(action: ast.RaiseAction, message: ast.Expr?, env: relation.Env) -> Result[RaiseSignal, failure.DbError] {
  var text = ""
  if message != null {
    let inner = message ?? ast.Literal(value.SqlNull)
    let operand = rel_expr.evaluate(inner, env, dispatch_scalar, no_subquery)?
    text = raise_message_text(operand.value)
  }
  match action {
    ast.RaiseIgnore => Ok(RaiseIgnoreSignal),
    ast.RaiseAbort => Ok(RaiseAbortSignal(text)),
    ast.RaiseFail => Ok(RaiseFailSignal(text)),
    ast.RaiseRollback => Ok(RaiseRollbackSignal(text)),
  }
}

pure plain_operand(item: value.Value) -> relation.Operand {
  relation.Operand(value: item, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
}

proc eval_controlled_case(connection: conn.Connection, node: ast.CaseExpr, environment: relation.Env) -> Result[EvalOutcome, failure.DbError] {
  if node.subject != null {
    let subject = node.subject ?? ast.Literal(value.SqlNull)
    let subject_flags = expr_flags(subject)
    if subject_flags.has_raise {
      return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE nested inside an expression is not supported"))
    }
    for arm in node.arms {
      let arm_flags = expr_flags(arm.condition)
      if arm_flags.has_raise {
        return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE nested inside a simple CASE is not supported"))
      }
    }
    if rel_expr.contains_subquery(ast.Case(node)) {
      let computed = query.evaluate_over_rows(connection, ast.Case(node), environment.scopes, [environment.rows], environment.parameters)?
      let item = if computed.len() > 0 { computed[0] } else { value.SqlNull }
      return Ok(EvalOperand(plain_operand(item)))
    }
    let operand = rel_expr.evaluate(ast.Case(node), environment, dispatch_scalar, no_subquery)?
    return Ok(EvalOperand(operand))
  }
  for arm in node.arms {
    let condition_flags = expr_flags(arm.condition)
    if condition_flags.has_raise {
      return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE nested inside an expression is not supported"))
    }
    match eval_controlled(connection, arm.condition, environment)? {
      EvalSignal(signal) => { return Ok(EvalSignal(signal)) },
      EvalOperand(condition) => {
        if arithmetic.truth_of(condition.value) == value.IsTrue {
          return eval_controlled(connection, arm.result, environment)
        }
      },
    }
  }
  let fallback = node.otherwise
  if fallback == null {
    return Ok(EvalOperand(plain_operand(value.SqlNull)))
  }
  eval_controlled(connection, fallback ?? ast.Literal(value.SqlNull), environment)
}

proc eval_controlled(connection: conn.Connection, expr: ast.Expr, environment: relation.Env) -> Result[EvalOutcome, failure.DbError] {
  match expr {
    ast.Raise(action, message) => {
      let signal = eval_raise(action, message, environment)?
      Ok(EvalSignal(signal))
    },
    ast.Case(node) => eval_controlled_case(connection, node, environment),
    else => {
      let flags = expr_flags(expr)
      if flags.has_raise {
        return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE nested inside an expression is not supported"))
      }
      if rel_expr.contains_subquery(expr) {
        let computed = query.evaluate_over_rows(connection, expr, environment.scopes, [environment.rows], environment.parameters)?
        let item = if computed.len() > 0 { computed[0] } else { value.SqlNull }
        return Ok(EvalOperand(plain_operand(item)))
      }
      let operand = rel_expr.evaluate(expr, environment, dispatch_scalar, no_subquery)?
      Ok(EvalOperand(operand))
    },
  }
}

proc flags_merge_expr(flags_in: RawFlags, expr: ast.Expr) -> RawFlags {
  merge_flags(flags_in, expr_flags(expr))
}

proc flags_merge_select(flags_in: RawFlags, select: ast.Select) -> RawFlags {
  merge_flags(flags_in, select_flags(select))
}

proc flags_merge_order(flags_in: RawFlags, terms: List[ast.OrderTerm]) -> RawFlags {
  var flags = flags_in
  for term in terms {
    flags = merge_flags(flags, expr_flags(term.expr))
  }
  flags
}

proc flags_merge_outputs(flags_in: RawFlags, columns: List[ast.OutputColumn]) -> RawFlags {
  var flags = flags_in
  for column in columns {
    match column {
      ast.Output(out) => { flags = merge_flags(flags, expr_flags(out.expr)) },
      else => {},
    }
  }
  flags
}

proc window_flags(flags_in: RawFlags, window: ast.WindowSpec) -> RawFlags {
  var flags = flags_in
  for part in window.partition_by {
    flags = merge_flags(flags, expr_flags(part))
  }
  flags = flags_merge_order(flags, window.order_by)
  if window.frame != null {
    let frame = window.frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
    flags = merge_flags(flags, frame_bound_flags(frame.start))
    flags = merge_flags(flags, frame_bound_flags(frame.end))
  }
  flags
}

proc frame_bound_flags(bound: ast.FrameBound) -> RawFlags {
  match bound {
    ast.Preceding(inner) => expr_flags(inner),
    ast.Following(inner) => expr_flags(inner),
    else => empty_flags(),
  }
}

proc expr_flags(expr: ast.Expr) -> RawFlags {
  match expr {
    ast.Literal(_) => empty_flags(),
    ast.Boolean(_) => empty_flags(),
    ast.Parameter(_) => RawFlags(has_parameter: true, has_raise: false, has_frame: false, has_returning: false),
    ast.Column(reference) => {
      let frame = reference.table != null and (ident_eq(reference.table ?? "", "new") or ident_eq(reference.table ?? "", "old"))
      RawFlags(has_parameter: false, has_raise: false, has_frame: frame, has_returning: false)
    },
    ast.Unary(_, inner) => expr_flags(inner),
    ast.Binary(_, left, right) => merge_flags(expr_flags(left), expr_flags(right)),
    ast.Pattern(test) => {
      var flags = merge_flags(expr_flags(test.subject), expr_flags(test.pattern))
      if test.escape != null {
        flags = merge_flags(flags, expr_flags(test.escape ?? ast.Literal(value.SqlNull)))
      }
      flags
    },
    ast.Between(range) => merge_flags(merge_flags(expr_flags(range.subject), expr_flags(range.low)), expr_flags(range.high)),
    ast.In(test) => {
      var flags = expr_flags(test.subject)
      match test.source {
        ast.InList(items) => {
          for item in items {
            flags = merge_flags(flags, expr_flags(item))
          }
        },
        ast.InSelect(select) => { flags = merge_flags(flags, select_flags(select)) },
        ast.InTable(_) => {},
      }
      flags
    },
    ast.Collate(inner, _) => expr_flags(inner),
    ast.Cast(inner, _) => expr_flags(inner),
    ast.Case(node) => {
      var flags = empty_flags()
      if node.subject != null { flags = merge_flags(flags, expr_flags(node.subject ?? ast.Literal(value.SqlNull))) }
      for arm in node.arms {
        flags = merge_flags(flags, expr_flags(arm.condition))
        flags = merge_flags(flags, expr_flags(arm.result))
      }
      if node.otherwise != null { flags = merge_flags(flags, expr_flags(node.otherwise ?? ast.Literal(value.SqlNull))) }
      flags
    },
    ast.Function(call) => {
      var flags = empty_flags()
      for arg in call.args {
        flags = merge_flags(flags, expr_flags(arg))
      }
      flags = flags_merge_order(flags, call.order_by)
      if call.filter != null { flags = merge_flags(flags, expr_flags(call.filter ?? ast.Literal(value.SqlNull))) }
      if call.over != null {
        let over = call.over ?? ast.WindowName("")
        match over {
          ast.WindowName(_) => {},
          ast.WindowInline(spec) => { flags = window_flags(flags, spec) },
        }
      }
      flags
    },
    ast.Exists(select) => select_flags(select),
    ast.Scalar(select) => select_flags(select),
    ast.RowValue(items) => {
      var flags = empty_flags()
      for item in items {
        flags = merge_flags(flags, expr_flags(item))
      }
      flags
    },
    ast.Raise(_, message) => {
      var flags = RawFlags(has_parameter: false, has_raise: true, has_frame: false, has_returning: false)
      if message != null { flags = merge_flags(flags, expr_flags(message ?? ast.Literal(value.SqlNull))) }
      flags
    },
  }
}

proc source_flags(source: ast.Source?) -> RawFlags {
  if source == null { return empty_flags() }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(_) => empty_flags(),
    ast.FromSelect(select_source) => select_flags(select_source.select),
    ast.FromFunction(fn) => {
      var flags = empty_flags()
      for arg in fn.args {
        flags = merge_flags(flags, expr_flags(arg))
      }
      flags
    },
    ast.FromJoin(join) => {
      let left = source_flags(join.left)
      let right = source_flags(join.right)
      var flags = merge_flags(left, right)
      if join.on != null { flags = merge_flags(flags, expr_flags(join.on ?? ast.Literal(value.SqlNull))) }
      flags
    },
  }
}

proc select_core_flags(core: ast.SelectCore) -> RawFlags {
  var flags = flags_merge_outputs(empty_flags(), core.columns)
  flags = merge_flags(flags, source_flags(core.source))
  if core.filter != null { flags = merge_flags(flags, expr_flags(core.filter ?? ast.Literal(value.SqlNull))) }
  for item in core.group_by {
    flags = merge_flags(flags, expr_flags(item))
  }
  if core.having != null { flags = merge_flags(flags, expr_flags(core.having ?? ast.Literal(value.SqlNull))) }
  for window in core.windows {
    flags = window_flags(flags, window.spec)
  }
  flags
}

proc select_body_flags(body: ast.SelectBody) -> RawFlags {
  match body {
    ast.Core(core) => select_core_flags(core),
    ast.Values(rows) => {
      var flags = empty_flags()
      for row in rows {
        for item in row {
          flags = merge_flags(flags, expr_flags(item))
        }
      }
      flags
    },
    ast.Compound(_, left, right) => merge_flags(select_body_flags(left), select_body_flags(right)),
  }
}

proc select_flags(select: ast.Select) -> RawFlags {
  var flags = empty_flags()
  if select.with_clause != null {
    let with_clause = select.with_clause ?? ast.WithClause(recursive: false, tables: [])
    for cte in with_clause.tables {
      match cte.body {
        ast.CteSelect(inner) => { flags = merge_flags(flags, select_flags(inner)) },
      }
    }
  }
  flags = merge_flags(flags, select_body_flags(select.body))
  flags = flags_merge_order(flags, select.order_by)
  if select.limit != null { flags = merge_flags(flags, expr_flags(select.limit ?? ast.Literal(value.SqlNull))) }
  if select.offset != null { flags = merge_flags(flags, expr_flags(select.offset ?? ast.Literal(value.SqlNull))) }
  flags
}

proc assignment_flags(assignment: ast.Assignment) -> RawFlags {
  expr_flags(assignment.expr)
}

proc upsert_flags(upsert: ast.Upsert) -> RawFlags {
  var flags = empty_flags()
  for part in upsert.target {
    flags = merge_flags(flags, expr_flags(part.expr))
  }
  if upsert.target_filter != null { flags = merge_flags(flags, expr_flags(upsert.target_filter ?? ast.Literal(value.SqlNull))) }
  if upsert.assignments != null {
    for assignment in upsert.assignments ?? [] {
      flags = merge_flags(flags, assignment_flags(assignment))
    }
  }
  if upsert.filter != null { flags = merge_flags(flags, expr_flags(upsert.filter ?? ast.Literal(value.SqlNull))) }
  flags
}

proc statement_flags(stmt: ast.Statement) -> RawFlags {
  match stmt {
    ast.Query(select) => select_flags(select),
    ast.InsertRows(insert) => {
      var flags = empty_flags()
      match insert.source {
        ast.InsertSelect(select) => { flags = merge_flags(flags, select_flags(select)) },
        ast.InsertDefaults => {},
      }
      for upsert in insert.upserts {
        flags = merge_flags(flags, upsert_flags(upsert))
      }
      if insert.returning.len() > 0 {
        flags = merge_flags(flags, RawFlags(has_parameter: false, has_raise: false, has_frame: false, has_returning: true))
        flags = flags_merge_outputs(flags, insert.returning)
      }
      flags
    },
    ast.UpdateRows(update) => {
      var flags = empty_flags()
      for assignment in update.assignments {
        flags = merge_flags(flags, assignment_flags(assignment))
      }
      flags = merge_flags(flags, source_flags(update.source))
      if update.filter != null { flags = merge_flags(flags, expr_flags(update.filter ?? ast.Literal(value.SqlNull))) }
      if update.returning.len() > 0 {
        flags = merge_flags(flags, RawFlags(has_parameter: false, has_raise: false, has_frame: false, has_returning: true))
        flags = flags_merge_outputs(flags, update.returning)
      }
      flags
    },
    ast.DeleteRows(deletion) => {
      var flags = empty_flags()
      if deletion.filter != null { flags = merge_flags(flags, expr_flags(deletion.filter ?? ast.Literal(value.SqlNull))) }
      if deletion.returning.len() > 0 {
        flags = merge_flags(flags, RawFlags(has_parameter: false, has_raise: false, has_frame: false, has_returning: true))
        flags = flags_merge_outputs(flags, deletion.returning)
      }
      flags
    },
    else => empty_flags(),
  }
}

proc validate_trigger_program(trigger: schema.Trigger) -> Result[Unit, failure.DbError> {
  if trigger.definition.condition != null {
    let cond = trigger.definition.condition ?? ast.Literal(value.SqlNull)
    let flags = expr_flags(cond)
    if flags.has_parameter {
      return Err(failure.DbError.Sql(message: "trigger cannot use variables"))
    }
  }
  for stmt in trigger.definition.body {
    let flags = statement_flags(stmt)
    if flags.has_parameter {
      return Err(failure.DbError.Sql(message: "trigger cannot use variables"))
    }
    if flags.has_returning {
      return Err(failure.DbError.Sql(message: "cannot use RETURNING in a trigger"))
    }
  }
  Ok(())
}

proc schema_trigger_names(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[Str], failure.DbError> {
  if snapshot.page_count == 0 { return Ok([]) }
  let max_payload = limits.sql_bytes + limits.value_bytes + 4096
  var names: List[Str] = []
  let attempt = try {
    for item in table_tree.scan(snapshot, 1, tree.Forward, null, max_payload) {
      let vals = match record.decode(item.record) {
        Ok(decoded) => decoded,
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: " + message)) },
        Err(error) => { return Err(error) },
      }
      if vals.len() == 5 {
        let kind = match vals[0] {
          value.SqlText(data) => data.utf8() ?? "",
          else => "",
        }
        if kind == "trigger" {
          let name = match vals[1] {
            value.SqlText(data) => data.utf8() ?? "",
            else => "",
          }
          names += [name]
        }
      }
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(names),
    Err(error) => Err(to_db_error(error)),
  }
}

pure trigger_event_matches(want: ast.TriggerEvent, event: ast.TriggerEvent) -> Bool {
  match want {
    ast.OnInsert => match event {
      ast.OnInsert => true,
      else => false,
    },
    ast.OnDelete => match event {
      ast.OnDelete => true,
      else => false,
    },
    ast.OnUpdate(of_columns) => match event {
      ast.OnUpdate(assigned) => {
        if of_columns.len() == 0 { return true }
        for want_name in of_columns {
          for got_name in assigned {
            if ident_eq(want_name, got_name) { return true }
          }
        }
        false
      },
      else => false,
    },
  }
}

## Returns the triggers on a table or view that fire for a time and event, newest schema row first.
export proc triggers_for(snapshot: cpage.Snapshot, cat: catalog.Catalog, table_name: Str, time: ast.TriggerTime, event: ast.TriggerEvent, limits: transaction.Limits) -> Result[List[schema.Trigger], failure.DbError> {
  let names = schema_trigger_names(snapshot, limits)?
  var out: List[schema.Trigger] = []
  var index = names.len()
  while index > 0 {
    index -= 1
    let name = names[index]
    match cat.schema.triggers.get(ascii_fold(name)) {
      Ok(trigger) => {
        if !ident_eq(trigger.definition.table.name, table_name) { continue }
        if trigger.definition.time != time { continue }
        if trigger_event_matches(trigger.definition.event, event) {
          out += [trigger]
        }
      },
      Err(_) => {},
    }
  }
  Ok(out)
}

proc facts_of(connection: conn.Connection) -> relation.Facts {
  relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: time.now())
}

proc frame_env(connection: conn.Connection, frame: TriggerFrame, limits: transaction.Limits) -> relation.Env {
  relation.Env(scopes: frame_scopes(frame), rows: frame_rows(frame), parameters: [], facts: facts_of(connection), limits: limits)
}

proc restore_exit(connection: conn.Connection, last_rowid: Int, changes: Int) -> conn.Connection {
  var next = connection
  next.last_rowid = last_rowid
  next.changes = changes
  next
}

proc signal_cause(signal: RaiseSignal) -> failure.DbError {
  match signal {
    RaiseAbortSignal(message) => failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message),
    RaiseFailSignal(message) => failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message),
    RaiseRollbackSignal(message) => failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message),
    else => failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program"),
  }
}

proc signal_stop(signal: RaiseSignal, connection: conn.Connection) -> DmlStop {
  let action = match signal {
    RaiseAbortSignal(_) => StopAbort,
    RaiseFailSignal(_) => StopFail,
    RaiseRollbackSignal(_) => StopRollback,
    else => StopAbort,
  }
  DmlStop(action: action, connection: connection, cause: signal_cause(signal))
}

proc signal_select_outcome(signal: RaiseSignal) -> SelectOutcome {
  match signal {
    RaiseIgnoreSignal => SelectIgnore,
    RaiseAbortSignal(message) => SelectAbort(message),
    RaiseFailSignal(message) => SelectFail(message),
    RaiseRollbackSignal(message) => SelectRollback(message),
    else => SelectDone,
  }
}

proc simple_select_row(connection: conn.Connection, core: ast.SelectCore, frame: TriggerFrame, limits: transaction.Limits) -> Result[SimpleRowOutcome, failure.DbError> {
  let env = frame_env(connection, frame, limits)
  if core.filter != null {
    let filter = core.filter ?? ast.Literal(value.SqlNull)
    match eval_controlled(connection, filter, env)? {
      EvalSignal(signal) => { return Ok(SimpleSignal(signal)) },
      EvalOperand(operand) => {
        if arithmetic.truth_of(operand.value) != value.IsTrue {
          return Ok(SimpleNoRow)
        }
      },
    }
  }
  var row: List[value.Value] = []
  for column in core.columns {
    match column {
      ast.Output(out) => {
        match eval_controlled(connection, out.expr, env)? {
          EvalSignal(signal) => { return Ok(SimpleSignal(signal)) },
          EvalOperand(operand) => { row += [operand.value] },
        }
      },
      ast.AllColumns => { return Err(failure.DbError.Sql(message: "no tables specified")) },
      ast.TableColumns(name) => { return Err(failure.DbError.Sql(message: "no such column: " + name)) },
    }
  }
  Ok(SimpleRow(row))
}

proc collect_cursor_rows(cursor: conn.Cursor) -> Result[List[List[value.Value]], failure.DbError> {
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

proc drain_cursor(cursor: conn.Cursor) -> Result[Unit, failure.DbError> {
  let attempt = try {
    for row in cursor.rows {
      let _ = row.len()
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(()),
    Err(error) => Err(to_db_error(error)),
  }
}

## Evaluates the source rows of an INSERT inside a trigger body, supporting NEW/OLD in VALUES and FROM-less SELECTs.
export proc eval_insert_source_rows(connection: conn.Connection, select: ast.Select, frame: TriggerFrame, limits: transaction.Limits) -> Result[List[List[value.Value]], failure.DbError> {
  if select.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  match select.body {
    ast.Values(rows) => {
      let env = frame_env(connection, frame, limits)
      var out: List[List[value.Value]] = []
      for row_exprs in rows {
        var row: List[value.Value] = []
        for item in row_exprs {
          validate_expr_frame(item, [], frame)?
          match eval_controlled(connection, item, env)? {
            EvalSignal(_) => { return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE in an INSERT source is not supported")) },
            EvalOperand(operand) => { row += [operand.value] },
          }
        }
        out += [row]
      }
      Ok(out)
    },
    ast.Core(core) => {
      if core.source == null and !core.distinct and core.group_by.len() == 0 and core.having == null and core.windows.len() == 0 and select.order_by.len() == 0 and select.limit == null and select.offset == null {
        if core.filter != null { validate_expr_frame(core.filter ?? ast.Literal(value.SqlNull), [], frame)? }
        for column in core.columns {
          match column {
            ast.Output(out) => { validate_expr_frame(out.expr, [], frame)? },
            else => {},
          }
        }
        match simple_select_row(connection, core, frame, limits)? {
          SimpleNoRow => Ok([]),
          SimpleSignal(_) => Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE in an INSERT source is not supported")),
          SimpleRow(row) => Ok([row]),
        }
      } else {
        let flags = select_flags(select)
        if flags.has_raise {
          return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE inside a SELECT with FROM is not supported"))
        }
        let cursor = if flags.has_frame {
          query.run_select_scoped(connection, select, [], frame_scopes(frame), frame_rows(frame))?
        } else {
          query.run_select(connection, select, [])?
        }
        collect_cursor_rows(cursor)
      }
    },
    ast.Compound(_, _, _) => {
      let flags = select_flags(select)
      if flags.has_raise {
        return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE inside a SELECT with FROM is not supported"))
      }
      let cursor = if flags.has_frame {
        query.run_select_scoped(connection, select, [], frame_scopes(frame), frame_rows(frame))?
      } else {
        query.run_select(connection, select, [])?
      }
      collect_cursor_rows(cursor)
    },
  }
}

proc run_body_select(connection: conn.Connection, select: ast.Select, frame: TriggerFrame, limits: transaction.Limits) -> Result[SelectOutcome, failure.DbError> {
  if select.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  match select.body {
    ast.Core(core) => {
      if core.source == null {
        if core.distinct or core.group_by.len() > 0 or core.having != null or core.windows.len() > 0 {
          return Err(failure.DbError.Unsupported(feature: "trigger", message: "unsupported SELECT inside a trigger"))
        }
        if core.filter != null { validate_expr_frame(core.filter ?? ast.Literal(value.SqlNull), [], frame)? }
        for column in core.columns {
          match column {
            ast.Output(out) => { validate_expr_frame(out.expr, [], frame)? },
            ast.AllColumns => { return Err(failure.DbError.Sql(message: "no tables specified")) },
            ast.TableColumns(name) => { return Err(failure.DbError.Sql(message: "no such column: " + name)) },
          }
        }
        match simple_select_row(connection, core, frame, limits)? {
          SimpleNoRow => Ok(SelectDone),
          SimpleSignal(signal) => Ok(signal_select_outcome(signal)),
          SimpleRow(_) => Ok(SelectDone),
        }
      } else {
        let flags = select_flags(select)
        if flags.has_raise {
          return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE inside a SELECT with FROM is not supported"))
        }
        let cursor = if flags.has_frame {
          query.run_select_scoped(connection, select, [], frame_scopes(frame), frame_rows(frame))?
        } else {
          query.run_select(connection, select, [])?
        }
        drain_cursor(cursor)?
        Ok(SelectDone)
      }
    },
    ast.Values(rows) => {
      let env = frame_env(connection, frame, limits)
      for row_exprs in rows {
        for item in row_exprs {
          validate_expr_frame(item, [], frame)?
          match eval_controlled(connection, item, env)? {
            EvalSignal(signal) => { return Ok(signal_select_outcome(signal)) },
            EvalOperand(_) => {},
          }
        }
      }
      Ok(SelectDone)
    },
    ast.Compound(_, _, _) => {
      let flags = select_flags(select)
      if flags.has_raise {
        return Err(failure.DbError.Unsupported(feature: "trigger", message: "RAISE inside a SELECT with FROM is not supported"))
      }
      let cursor = if flags.has_frame {
        query.run_select_scoped(connection, select, [], frame_scopes(frame), frame_rows(frame))?
      } else {
        query.run_select(connection, select, [])?
      }
      drain_cursor(cursor)?
      Ok(SelectDone)
    },
  }
}

proc run_body_statement(host: TriggerHost, connection: conn.Connection, stmt: ast.Statement, frame: TriggerFrame, child: TriggerContext, limits: transaction.Limits) -> Result[BodyOutcome, DmlStop] {
  match stmt {
    ast.Query(select) => {
      let outcome = match run_body_select(connection, select, frame, limits) {
        Ok(found) => found,
        Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
      }
      match outcome {
        SelectDone => Ok(BodyContinue(connection)),
        SelectIgnore => Ok(BodySkip(connection)),
        SelectAbort(message) => Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message))),
        SelectFail(message) => Err(DmlStop(action: StopFail, connection: connection, cause: failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message))),
        SelectRollback(message) => Err(DmlStop(action: StopRollback, connection: connection, cause: failure.DbError.Constraint(kind: failure.TriggerConstraint, message: message))),
      }
    },
    ast.InsertRows(insert) => {
      match host.insert_rows(connection, insert, [], child) {
        Ok(execution) => Ok(BodyContinue(execution.connection)),
        Err(stop) => Err(stop),
      }
    },
    ast.UpdateRows(update) => {
      match host.update_rows(connection, update, [], child) {
        Ok(execution) => Ok(BodyContinue(execution.connection)),
        Err(stop) => Err(stop),
      }
    },
    ast.DeleteRows(deletion) => {
      match host.delete_rows(connection, deletion, [], child) {
        Ok(execution) => Ok(BodyContinue(execution.connection)),
        Err(stop) => Err(stop),
      }
    },
    else => Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "trigger", message: "unsupported statement in a trigger body"))),
  }
}

proc run_one(host: TriggerHost, connection: conn.Connection, trigger: schema.Trigger, frame: TriggerFrame, context: TriggerContext, limits: transaction.Limits) -> Result[TriggerRun, DmlStop] {
  let entry_last_rowid = connection.last_rowid
  let entry_changes = connection.changes
  if context.depth >= limits.trigger_depth {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.ResourceLimit(limit: "trigger_depth", message: "triggers nested too deep")))
  }
  match validate_trigger_program(trigger) {
    Ok(_) => {},
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  if trigger.definition.condition != null {
    let condition = trigger.definition.condition ?? ast.Literal(value.SqlNull)
    match validate_expr_frame(condition, [], frame) {
      Ok(_) => {},
      Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
    }
    let env = frame_env(connection, frame, limits)
    let evaluated = match eval_controlled(connection, condition, env) {
      Ok(found) => found,
      Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
    }
    match evaluated {
      EvalSignal(signal) => {
        match signal {
          RaiseIgnoreSignal => { return Ok(TriggerRun(connection: restore_exit(connection, entry_last_rowid, entry_changes), skip: true)) },
          else => { return Err(signal_stop(signal, restore_exit(connection, entry_last_rowid, entry_changes))) },
        }
      },
      EvalOperand(operand) => {
        if arithmetic.truth_of(operand.value) != value.IsTrue {
          return Ok(TriggerRun(connection: restore_exit(connection, entry_last_rowid, entry_changes), skip: false))
        }
      },
    }
  }
  let child = TriggerContext(frame: frame, active: context.active + [ascii_fold(trigger.name)], depth: context.depth + 1)
  var local = connection
  for stmt in trigger.definition.body {
    let outcome = run_body_statement(host, local, stmt, frame, child, limits)?
    match outcome {
      BodyContinue(next) => { local = next },
      BodySkip(next) => { return Ok(TriggerRun(connection: restore_exit(next, entry_last_rowid, entry_changes), skip: true)) },
    }
  }
  Ok(TriggerRun(connection: restore_exit(local, entry_last_rowid, entry_changes), skip: false))
}

## Runs a trigger sequence in order, skipping triggers already active on the call stack unless PRAGMA recursive_triggers is on, and stopping on RAISE(IGNORE).
export proc run_triggers(host: TriggerHost, connection: conn.Connection, triggers: List[schema.Trigger], frame: TriggerFrame, context: TriggerContext, limits: transaction.Limits) -> Result[TriggerRun, DmlStop] {
  var current = connection
  let recursive = pragma.decode(connection.pragmas).recursive_triggers
  for trigger in triggers {
    let folded = ascii_fold(trigger.name)
    if !recursive and contains_str(context.active, folded) { continue }
    let result = run_one(host, current, trigger, frame, context, limits)?
    current = result.connection
    if result.skip {
      return Ok(TriggerRun(connection: current, skip: true))
    }
  }
  Ok(TriggerRun(connection: current, skip: false))
}

proc view_select_all(connection: conn.Connection, view: schema.View) -> Result[conn.Cursor, failure.DbError] {
  let columns: List[ast.OutputColumn] = [ast.AllColumns]
  let source: ast.Source = ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: view.name), alias: null, hint: ast.AnyIndex))
  let core = ast.SelectCore(distinct: false, columns: columns, source: source, filter: null, group_by: [], having: null, windows: [])
  let select = ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
  query.run_select(connection, select, [])
}

proc view_output_column_scope(column: ast.OutputColumn, table: schema.Table, source_alias: Str?) -> List[relation.ScopeColumn] {
  match column {
    ast.AllColumns => {
      var out: List[relation.ScopeColumn] = []
      for tc in table.columns {
        out += [relation.ScopeColumn(source: null, name: tc.definition.name, affinity: column_affinity(table, tc), collation: tc.collation, hidden: false, rowid: false)]
      }
      out
    },
    ast.TableColumns(_) => {
      var out: List[relation.ScopeColumn] = []
      for tc in table.columns {
        out += [relation.ScopeColumn(source: null, name: tc.definition.name, affinity: column_affinity(table, tc), collation: tc.collation, hidden: false, rowid: false)]
      }
      out
    },
    ast.Output(out_item) => {
      let default_col = relation.ScopeColumn(source: null, name: out_item.source_text, affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)
      match out_item.expr {
        ast.Column(reference) => {
          let qualified_ok = if reference.table == null { true } else { ident_eq(reference.table ?? "", source_alias ?? table.name) or ident_eq(reference.table ?? "", table.name) }
          if reference.schema != null or !qualified_ok {
            [default_col]
          } else {
            var found = -1
            var i = 0
            while i < table.columns.len() {
              if ident_eq(table.columns[i].definition.name, reference.name) { found = i }
              i += 1
            }
            if found >= 0 {
              let tc = table.columns[found]
              [relation.ScopeColumn(source: null, name: tc.definition.name, affinity: column_affinity(table, tc), collation: tc.collation, hidden: false, rowid: false)]
            } else {
              [default_col]
            }
          }
        },
        else => [default_col],
      }
    },
  }
}

proc view_scope_for_names(cat: catalog.Catalog, view: schema.View, names: List[Str]) -> relation.Scope {
  match view.definition.select.body {
    ast.Core(core) => {
      if core.source == null { return view_scope(names, view.name) }
      let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
      match source {
        ast.FromTable(ts) => {
          match cat.schema.tables.get(ascii_fold(ts.table.name)) {
            Ok(table) => {
              var cols: List[relation.ScopeColumn] = []
              for column in core.columns {
                for item in view_output_column_scope(column, table, ts.alias) {
                  cols += [item]
                }
              }
              if cols.len() != names.len() {
                return view_scope(names, view.name)
              }
              var out: List[relation.ScopeColumn] = []
              var i = 0
              while i < names.len() {
                let item = cols[i]
                out += [relation.ScopeColumn(source: view.name, name: names[i], affinity: item.affinity, collation: item.collation, hidden: false, rowid: false)]
                i += 1
              }
              relation.Scope(columns: out)
            },
            Err(_) => view_scope(names, view.name),
          }
        },
        else => view_scope(names, view.name),
      }
    },
    else => view_scope(names, view.name),
  }
}

type ViewData = {scope: relation.Scope, rows: List[List[value.Value]]}

proc view_data(connection: conn.Connection, cat: catalog.Catalog, view: schema.View) -> Result[ViewData, failure.DbError> {
  let cursor = view_select_all(connection, view)?
  let scope = view_scope_for_names(cat, view, cursor.columns)
  let rows = collect_cursor_rows(cursor)?
  Ok(ViewData(scope: scope, rows: rows))
}

proc view_stop(base: conn.Connection, stop: DmlStop) -> DmlStop {
  match stop.action {
    StopAbort => {
      var next = base
      next.changes = 0
      next.total_changes = stop.connection.total_changes
      DmlStop(action: StopAbort, connection: next, cause: stop.cause)
    },
    StopFail => {
      var partial = stop.connection
      partial.last_rowid = base.last_rowid
      partial.changes = 0
      partial.total_changes = stop.connection.total_changes
      DmlStop(action: StopFail, connection: partial, cause: stop.cause)
    },
    StopRollback => {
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
      next.total_changes = stop.connection.total_changes
      DmlStop(action: StopRollback, connection: next, cause: stop.cause)
    },
  }
}

proc view_modified_connection(base: conn.Connection, snapshot: cpage.Snapshot, last_rowid: Int, changes: Int, total_changes: Int) -> conn.Connection {
  var next = base
  next.snapshot = snapshot
  next.last_rowid = last_rowid
  next.changes = changes
  next.total_changes = total_changes
  next
}

proc check_view_unsupported(cat: catalog.Catalog, view: schema.View) -> Result[Unit, failure.DbError> {
  for {key: ignored, value: object} in cat.unsupported {
    if ident_eq(object.table, view.name) and object.kind == "trigger" {
      return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
    }
  }
  Ok(())
}

proc view_insert_trigger_list(snapshot: cpage.Snapshot, cat: catalog.Catalog, view: schema.View, limits: transaction.Limits) -> Result[List[schema.Trigger], failure.DbError> {
  triggers_for(snapshot, cat, view.name, ast.InsteadOf, ast.OnInsert, limits)
}

proc view_update_trigger_list(snapshot: cpage.Snapshot, cat: catalog.Catalog, view: schema.View, assigned: List[Str], limits: transaction.Limits) -> Result[List[schema.Trigger], failure.DbError> {
  triggers_for(snapshot, cat, view.name, ast.InsteadOf, ast.OnUpdate(assigned), limits)
}

proc view_delete_trigger_list(snapshot: cpage.Snapshot, cat: catalog.Catalog, view: schema.View, limits: transaction.Limits) -> Result[List[schema.Trigger], failure.DbError> {
  triggers_for(snapshot, cat, view.name, ast.InsteadOf, ast.OnDelete, limits)
}

pure view_column_position(columns: List[Str], name: Str) -> Int? {
  var index = 0
  while index < columns.len() {
    if ident_eq(columns[index], name) {
      let found: Int? = index
      return found
    }
    index += 1
  }
  null
}

proc view_insert_mapping(view: schema.View, columns: List[Str], view_columns: List[Str]) -> Result[List[Int], failure.DbError> {
  var mapping: List[Int] = []
  if columns.len() == 0 {
    var index = 0
    while index < view_columns.len() {
      mapping += [index]
      index += 1
    }
    return Ok(mapping)
  }
  var used: List[Bool] = []
  for _ in view_columns { used += [false] }
  for name in columns {
    let found = view_column_position(view_columns, name)
    if found == null {
      return Err(failure.DbError.Sql(message: f"table {view.name} has no column named {name}"))
    }
    let position = found ?? 0
    if used[position] {
      mapping += [-1]
    } else {
      used[position] = true
      mapping += [position]
    }
  }
  Ok(mapping)
}

pure empty_view_row(width: Int) -> List[value.Value] {
  var row: List[value.Value] = []
  var index = 0
  while index < width {
    row += [value.SqlNull]
    index += 1
  }
  row
}

## Runs an INSERT INTO a view through its INSTEAD OF triggers.
export proc view_insert(host: TriggerHost, connection: conn.Connection, cat: catalog.Catalog, view: schema.View, insert: ast.Insert, parameters: List[value.Value], context: TriggerContext, limits: transaction.Limits) -> Result[conn.Execution, DmlStop> {
  let fail_conn = connection
  if insert.with_clause != null {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported")))
  }
  if insert.returning.len() > 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "returning", message: "RETURNING on a view is not supported")))
  }
  match check_view_unsupported(cat, view) {
    Ok(_) => {},
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  let triggers = match view_insert_trigger_list(connection.snapshot, cat, view, limits) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  if triggers.len() == 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view")))
  }
  let data = match view_data(connection, cat, view) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  let view_columns = data.scope.columns
  var names: List[Str] = []
  for column in view_columns { names += [column.name] }
  let mapping = match view_insert_mapping(view, insert.columns, names) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  var source_rows: List[List[value.Value]] = []
  var defaults_row = false
  match insert.source {
    ast.InsertDefaults => {
      if insert.upserts.len() > 0 {
        return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: "near \"ON\": syntax error")))
      }
      if insert.columns.len() > 0 {
        return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"0 values for {insert.columns.len()} columns")))
      }
      defaults_row = true
      source_rows += [[]]
    },
    ast.InsertSelect(select) => {
      if context.frame != null {
        let frame = context.frame ?? TriggerFrame(new_scope: null, new_row: [], old_scope: null, old_row: [])
        source_rows = match eval_insert_source_rows(connection, select, frame, limits) {
          Ok(rows) => rows,
          Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
        }
        let expected = if insert.columns.len() > 0 { insert.columns.len() } else { names.len() }
        for row in source_rows {
          if row.len() != expected {
            if insert.columns.len() > 0 {
              return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"{row.len()} values for {expected} columns")))
            }
            return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"table {view.name} has {expected} columns but {row.len()} values were supplied")))
          }
        }
      } else {
        let cursor = match query.run_select(connection, select, parameters) {
          Ok(found) => found,
          Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
        }
        let actual = cursor.columns.len()
        let expected = if insert.columns.len() > 0 { insert.columns.len() } else { names.len() }
        if actual != expected {
          if insert.columns.len() > 0 {
            return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"{actual} values for {expected} columns")))
          }
          return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"table {view.name} has {expected} columns but {actual} values were supplied")))
        }
        source_rows = match collect_cursor_rows(cursor) {
          Ok(rows) => rows,
          Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
        }
      }
    },
  }
  let expected_width = if insert.columns.len() > 0 { insert.columns.len() } else { names.len() }
  var current = connection
  for source_row in source_rows {
    if !defaults_row and source_row.len() != expected_width {
      let cause = if insert.columns.len() > 0 { failure.DbError.Sql(message: f"{source_row.len()} values for {expected_width} columns") } else { failure.DbError.Sql(message: f"table {view.name} has {expected_width} columns but {source_row.len()} values were supplied") }
      return Err(DmlStop(action: StopAbort, connection: fail_conn, cause: cause))
    }
    var new_values = empty_view_row(names.len())
    if !defaults_row {
      var index = 0
      while index < mapping.len() {
        let position = mapping[index]
        if position >= 0 {
          new_values[position] = source_row[index]
        }
        index += 1
      }
    }
    let frame = make_view_frame_from_scope(data.scope, true, new_values, false, [])
    let entry_last = current.last_rowid
    let entry_changes = current.changes
    let result = match run_triggers(host, current, triggers, frame, context, limits) {
      Ok(found) => found,
      Err(stop) => { return Err(view_stop(connection, stop)) },
    }
    var next = result.connection
    next.last_rowid = entry_last
    next.changes = entry_changes
    current = next
  }
  let finished = view_modified_connection(connection, current.snapshot, connection.last_rowid, 0, current.total_changes)
  Ok(conn.Execution(connection: finished, cursor: conn.Cursor(columns: [], rows: materialized_rows([]))))
}

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc compile_view_assignments(view: schema.View, names: List[Str], assignments: List[ast.Assignment], scopes: List[relation.Scope], frame: TriggerFrame?) -> Result[List[CompiledViewAssignment], failure.DbError> {
  var out: List[CompiledViewAssignment] = []
  for assignment in assignments {
    let count = assignment.columns.len()
    var positions: List[Int] = []
    for name in assignment.columns {
      let found = view_column_position(names, name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such column: " + name))
      }
      positions += [found ?? 0]
    }
    validate_expr_frame(assignment.expr, scopes, frame)?
    match assignment.expr {
      ast.RowValue(items) => {
        if count == 1 { return Err(failure.DbError.Sql(message: "row value misused")) }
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
    out += [CompiledViewAssignment(positions: positions, expr: assignment.expr)]
  }
  Ok(out)
}

proc apply_view_assignments(old_values: List[value.Value], compiled: List[CompiledViewAssignment], env: relation.Env, affinities: List[value.Affinity]) -> Result[List[value.Value], failure.DbError> {
  var values = clone_values(old_values)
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
    var index = 0
    while index < assignment.positions.len() {
      let position = assignment.positions[index]
      let kind = if position >= 0 and position < affinities.len() { affinities[position] } else { value.NoAffinity }
      values[position] = affinity.apply_for_storage(kind, incoming[index])
      index += 1
    }
  }
  Ok(values)
}

proc view_update_trigger_names(view: schema.View, assignments: List[ast.Assignment]) -> List[Str] {
  var out: List[Str] = []
  for assignment in assignments {
    for name in assignment.columns {
      out += [name]
    }
  }
  out
}

## Runs an UPDATE of a view through its INSTEAD OF triggers.
export proc view_update(host: TriggerHost, connection: conn.Connection, cat: catalog.Catalog, view: schema.View, update: ast.Update, parameters: List[value.Value], context: TriggerContext, limits: transaction.Limits) -> Result[conn.Execution, DmlStop> {
  if update.with_clause != null {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported")))
  }
  if update.conflict != ast.ConflictDefault {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "conflict clause", message: "conflict clause is not supported on a view")))
  }
  if update.returning.len() > 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "returning", message: "RETURNING on a view is not supported")))
  }
  if update.source != null {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "view", message: "UPDATE FROM on a view is not supported")))
  }
  match check_view_unsupported(cat, view) {
    Ok(_) => {},
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  let data = match view_data(connection, cat, view) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  var names: List[Str] = []
  for column in data.scope.columns { names += [column.name] }
  let assigned_names = view_update_trigger_names(view, update.assignments)
  let triggers = match view_update_trigger_list(connection.snapshot, cat, view, assigned_names, limits) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  if triggers.len() == 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view")))
  }
  let frame_ctx = context.frame
  let scopes: List[relation.Scope] = [data.scope] + frame_scopes(frame_ctx)
  let compiled = match compile_view_assignments(view, names, update.assignments, [data.scope], frame_ctx) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  if update.filter != null {
    match validate_expr_frame(update.filter ?? ast.Literal(value.SqlNull), [data.scope], frame_ctx) {
      Ok(_) => {},
      Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
    }
  }
  var view_affinities: List[value.Affinity] = []
  for column in data.scope.columns { view_affinities += [column.affinity] }
  var current = connection
  for old_values in data.rows {
    let env = relation.Env(scopes: scopes, rows: [old_values] + frame_rows(frame_ctx), parameters: parameters, facts: facts_of(current), limits: limits)
    if update.filter != null {
      let filter = update.filter ?? ast.Literal(value.SqlNull)
      let operand = match rel_expr.evaluate(filter, env, dispatch_scalar, no_subquery) {
        Ok(found) => found,
        Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
      }
      if arithmetic.truth_of(operand.value) != value.IsTrue { continue }
    }
    let new_values = match apply_view_assignments(old_values, compiled, env, view_affinities) {
      Ok(found) => found,
      Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
    }
    let trigger_frame = make_view_frame_from_scope(data.scope, true, new_values, true, old_values)
    let entry_last = current.last_rowid
    let entry_changes = current.changes
    let result = match run_triggers(host, current, triggers, trigger_frame, context, limits) {
      Ok(found) => found,
      Err(stop) => { return Err(view_stop(connection, stop)) },
    }
    var next = result.connection
    next.last_rowid = entry_last
    next.changes = entry_changes
    current = next
  }
  let finished = view_modified_connection(connection, current.snapshot, connection.last_rowid, 0, current.total_changes)
  Ok(conn.Execution(connection: finished, cursor: conn.Cursor(columns: [], rows: materialized_rows([]))))
}

## Runs a DELETE of a view through its INSTEAD OF triggers.
export proc view_delete(host: TriggerHost, connection: conn.Connection, cat: catalog.Catalog, view: schema.View, deletion: ast.Delete, parameters: List[value.Value], context: TriggerContext, limits: transaction.Limits) -> Result[conn.Execution, DmlStop> {
  if deletion.with_clause != null {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported")))
  }
  if deletion.returning.len() > 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Unsupported(feature: "returning", message: "RETURNING on a view is not supported")))
  }
  match check_view_unsupported(cat, view) {
    Ok(_) => {},
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  let triggers = match view_delete_trigger_list(connection.snapshot, cat, view, limits) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  if triggers.len() == 0 {
    return Err(DmlStop(action: StopAbort, connection: connection, cause: failure.DbError.Sql(message: f"cannot modify {view.name} because it is a view")))
  }
  let data = match view_data(connection, cat, view) {
    Ok(found) => found,
    Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
  }
  var names: List[Str] = []
  for column in data.scope.columns { names += [column.name] }
  let frame_ctx = context.frame
  let scopes: List[relation.Scope] = [data.scope] + frame_scopes(frame_ctx)
  if deletion.filter != null {
    match validate_expr_frame(deletion.filter ?? ast.Literal(value.SqlNull), [data.scope], frame_ctx) {
      Ok(_) => {},
      Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
    }
  }
  var current = connection
  for old_values in data.rows {
    let env = relation.Env(scopes: scopes, rows: [old_values] + frame_rows(frame_ctx), parameters: parameters, facts: facts_of(current), limits: limits)
    if deletion.filter != null {
      let filter = deletion.filter ?? ast.Literal(value.SqlNull)
      let operand = match rel_expr.evaluate(filter, env, dispatch_scalar, no_subquery) {
        Ok(found) => found,
        Err(error) => { return Err(DmlStop(action: StopAbort, connection: connection, cause: error)) },
      }
      if arithmetic.truth_of(operand.value) != value.IsTrue { continue }
    }
    let trigger_frame = make_view_frame_from_scope(data.scope, false, [], true, old_values)
    let entry_last = current.last_rowid
    let entry_changes = current.changes
    let result = match run_triggers(host, current, triggers, trigger_frame, context, limits) {
      Ok(found) => found,
      Err(stop) => { return Err(view_stop(connection, stop)) },
    }
    var next = result.connection
    next.last_rowid = entry_last
    next.changes = entry_changes
    current = next
  }
  let finished = view_modified_connection(connection, current.snapshot, connection.last_rowid, 0, current.total_changes)
  Ok(conn.Execution(connection: finished, cursor: conn.Cursor(columns: [], rows: materialized_rows([]))))
}
