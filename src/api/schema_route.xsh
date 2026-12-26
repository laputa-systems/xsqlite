##! Schema routing for attached databases: collects every schema qualifier a statement uses, strips the qualifiers of the schema a statement runs against, and reports the remaining schema names so a cross-schema statement fails closed.

use src.contracts.ast
use src.contracts.value

## A rewritten table name and every schema qualifier met so far.
export type TableOut = {names: List[Str], name: ast.TableName}
## A rewritten expression and every schema qualifier met so far.
export type ExprOut = {names: List[Str], expr: ast.Expr}
## A rewritten select and every schema qualifier met so far.
export type SelectOut = {names: List[Str], select: ast.Select}
## A rewritten source and every schema qualifier met so far.
export type SourceOut = {names: List[Str], source: ast.Source}
## A rewritten statement and every schema qualifier met so far.
export type StatementOut = {names: List[Str], statement: ast.Statement}
## A rewritten output column and every schema qualifier met so far.
export type OutputOut = {names: List[Str], columns: List[ast.OutputColumn]}
## A rewritten assignment list and every schema qualifier met so far.
export type AssignOut = {names: List[Str], assignments: List[ast.Assignment]}
## A rewritten order term list and every schema qualifier met so far.
export type OrderOut = {names: List[Str], terms: List[ast.OrderTerm]}

pure ident_eq(left: Str, right: Str) -> Bool {
  left.byte_len() == right.byte_len() and ascii_fold(left) == ascii_fold(right)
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

pure collect(names_in: List[Str], schema_name: Str?) -> List[Str] {
  if schema_name == null { return names_in }
  let given = schema_name ?? ""
  if given.byte_len() == 0 { return names_in }
  names_in + [given]
}

pure join_names(left: List[Str], right: List[Str]) -> List[Str] {
  left + right
}

pure table_name_out(names_in: List[Str], ref: ast.TableName, target: Str) -> TableOut {
  var names = names_in
  var out = ref
  if ref.schema != null {
    let given = ref.schema ?? ""
    names = collect(names, given)
    if ident_eq(given, target) {
      out = ast.TableName(schema: null, name: ref.name)
    }
  }
  TableOut(names: names, name: out)
}

type NamesStatements = {names: List[Str], statements: List[ast.Statement]}
type WindowOut = {names: List[Str], spec: ast.WindowSpec}
type ColumnOut = {names: List[Str], definition: ast.ColumnDef}

pure expr_list_out(names_in: List[Str], items: List[ast.Expr], target: Str) -> ExprListOut {
  var names = names_in
  var out: List[ast.Expr] = []
  for item in items {
    let got = expr_out(names, item, target)
    names = got.names
    out += [got.expr]
  }
  ExprListOut(names: names, items: out)
}

type ExprListOut = {names: List[Str], items: List[ast.Expr]}
type ExprOptionOut = {names: List[Str], value: ast.Expr?}

pure expr_option_out(names_in: List[Str], item: ast.Expr?, target: Str) -> ExprOptionOut {
  if item == null { return ExprOptionOut(names: names_in, value: null) }
  let got = expr_out(names_in, item ?? ast.Literal(value.SqlNull), target)
  let kept: ast.Expr? = got.expr
  ExprOptionOut(names: got.names, value: kept)
}

pure order_terms_out(names_in: List[Str], terms: List[ast.OrderTerm], target: Str) -> OrderOut {
  var names = names_in
  var out: List[ast.OrderTerm] = []
  for term in terms {
    let got = expr_out(names, term.expr, target)
    names = got.names
    out += [ast.OrderTerm(expr: got.expr, descending: term.descending, nulls_first: term.nulls_first)]
  }
  OrderOut(names: names, terms: out)
}

pure frame_bound_out(names_in: List[Str], bound: ast.FrameBound, target: Str) -> FrameBoundOut {
  match bound {
    ast.Preceding(inner) => {
      let got = expr_out(names_in, inner, target)
      FrameBoundOut(names: got.names, bound: ast.Preceding(got.expr))
    },
    ast.Following(inner) => {
      let got = expr_out(names_in, inner, target)
      FrameBoundOut(names: got.names, bound: ast.Following(got.expr))
    },
    else => FrameBoundOut(names: names_in, bound: bound),
  }
}

type FrameBoundOut = {names: List[Str], bound: ast.FrameBound}

pure window_spec_out(names_in: List[Str], spec: ast.WindowSpec, target: Str) -> WindowOut {
  let parts = expr_list_out(names_in, spec.partition_by, target)
  let orders = order_terms_out(parts.names, spec.order_by, target)
  var names = orders.names
  var new_frame: ast.Frame? = null
  if spec.frame != null {
    let actual = spec.frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
    let start = frame_bound_out(names, actual.start, target)
    let end = frame_bound_out(start.names, actual.end, target)
    names = end.names
    let built = ast.Frame(unit: actual.unit, start: start.bound, end: end.bound, exclude: actual.exclude)
    new_frame = built
  }
  WindowOut(names: names, spec: ast.WindowSpec(base: spec.base, partition_by: parts.items, order_by: orders.terms, frame: new_frame))
}

pure window_ref_out(names_in: List[Str], reference: ast.WindowRef?, target: Str) -> WindowRefOut {
  if reference == null { return WindowRefOut(names: names_in, value: null) }
  let actual = reference ?? ast.WindowName("")
  match actual {
    ast.WindowName(name) => WindowRefOut(names: names_in, value: actual),
    ast.WindowInline(spec) => {
      let got = window_spec_out(names_in, spec, target)
      let kept: ast.WindowRef? = ast.WindowInline(got.spec)
      WindowRefOut(names: got.names, value: kept)
    },
  }
}

type WindowRefOut = {names: List[Str], value: ast.WindowRef?}

pure function_out(names_in: List[Str], call: ast.FunctionCall, target: Str) -> FunctionOut {
  let args = expr_list_out(names_in, call.args, target)
  let orders = order_terms_out(args.names, call.order_by, target)
  let filtered = expr_option_out(orders.names, call.filter, target)
  let over = window_ref_out(filtered.names, call.over, target)
  FunctionOut(names: over.names, call: ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args.items, order_by: orders.terms, filter: filtered.value, over: over.value))
}

type FunctionOut = {names: List[Str], call: ast.FunctionCall}

pure expr_out(names_in: List[Str], expr: ast.Expr, target: Str) -> ExprOut {
  match expr {
    ast.Literal(_) => ExprOut(names: names_in, expr: expr),
    ast.Boolean(_) => ExprOut(names: names_in, expr: expr),
    ast.Parameter(_) => ExprOut(names: names_in, expr: expr),
    ast.Column(reference) => ExprOut(names: collect(names_in, reference.schema), expr: expr),
    ast.Unary(op, inner) => {
      let got = expr_out(names_in, inner, target)
      ExprOut(names: got.names, expr: ast.Unary(op, got.expr))
    },
    ast.Binary(op, left, right) => {
      let l = expr_out(names_in, left, target)
      let r = expr_out(l.names, right, target)
      ExprOut(names: r.names, expr: ast.Binary(op, l.expr, r.expr))
    },
    ast.Pattern(test) => {
      let subject = expr_out(names_in, test.subject, target)
      let pattern = expr_out(subject.names, test.pattern, target)
      let escape = expr_option_out(pattern.names, test.escape, target)
      ExprOut(names: escape.names, expr: ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject.expr, pattern: pattern.expr, escape: escape.value)))
    },
    ast.Between(range) => {
      let subject = expr_out(names_in, range.subject, target)
      let low = expr_out(subject.names, range.low, target)
      let high = expr_out(low.names, range.high, target)
      ExprOut(names: high.names, expr: ast.Between(ast.RangeTest(negated: range.negated, subject: subject.expr, low: low.expr, high: high.expr)))
    },
    ast.In(test) => {
      let subject = expr_out(names_in, test.subject, target)
      match test.source {
        ast.InList(items) => {
          let listed = expr_list_out(subject.names, items, target)
          ExprOut(names: listed.names, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InList(listed.items))))
        },
        ast.InSelect(inner) => {
          let sub = select_out(subject.names, inner, target)
          ExprOut(names: sub.names, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InSelect(sub.select))))
        },
        ast.InTable(table) => {
          let named = table_name_out(subject.names, table, target)
          ExprOut(names: named.names, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InTable(named.name))))
        },
      }
    },
    ast.Collate(inner, name) => {
      let got = expr_out(names_in, inner, target)
      ExprOut(names: got.names, expr: ast.Collate(got.expr, name))
    },
    ast.Cast(inner, name) => {
      let got = expr_out(names_in, inner, target)
      ExprOut(names: got.names, expr: ast.Cast(got.expr, name))
    },
    ast.Case(node) => {
      let subject = expr_option_out(names_in, node.subject, target)
      var names = subject.names
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = expr_out(names, arm.condition, target)
        let result = expr_out(condition.names, arm.result, target)
        names = result.names
        arms += [ast.CaseArm(condition: condition.expr, result: result.expr)]
      }
      let otherwise = expr_option_out(names, node.otherwise, target)
      ExprOut(names: otherwise.names, expr: ast.Case(ast.CaseExpr(subject: subject.value, arms: arms, otherwise: otherwise.value)))
    },
    ast.Function(call) => {
      let got = function_out(names_in, call, target)
      ExprOut(names: got.names, expr: ast.Function(got.call))
    },
    ast.Exists(inner) => {
      let sub = select_out(names_in, inner, target)
      ExprOut(names: sub.names, expr: ast.Exists(sub.select))
    },
    ast.Scalar(inner) => {
      let sub = select_out(names_in, inner, target)
      ExprOut(names: sub.names, expr: ast.Scalar(sub.select))
    },
    ast.RowValue(items) => {
      let listed = expr_list_out(names_in, items, target)
      ExprOut(names: listed.names, expr: ast.RowValue(listed.items))
    },
    ast.Raise(action, message) => {
      let got = expr_option_out(names_in, message, target)
      ExprOut(names: got.names, expr: ast.Raise(action, got.value))
    },
  }
}

pure output_columns_out(names_in: List[Str], columns: List[ast.OutputColumn], target: Str) -> OutputOut {
  var names = names_in
  var out: List[ast.OutputColumn] = []
  for column in columns {
    match column {
      ast.Output(item) => {
        let got = expr_out(names, item.expr, target)
        names = got.names
        out += [ast.Output(ast.OutputExpr(expr: got.expr, alias: item.alias, source_text: item.source_text))]
      },
      else => out += [column],
    }
  }
  OutputOut(names: names, columns: out)
}

pure source_out(names_in: List[Str], source: ast.Source?, target: Str) -> SourceOut {
  if source == null { return SourceOut(names: names_in, source: ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))) }
  let actual = source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
  match actual {
    ast.FromTable(ts) => {
      let named = table_name_out(names_in, ts.table, target)
      let built: ast.Source = ast.FromTable(ast.TableSource(table: named.name, alias: ts.alias, hint: ts.hint))
      SourceOut(names: named.names, source: built)
    },
    ast.FromSelect(ss) => {
      let sub = select_out(names_in, ss.select, target)
      let built: ast.Source = ast.FromSelect(ast.SelectSource(select: sub.select, alias: ss.alias))
      SourceOut(names: sub.names, source: built)
    },
    ast.FromFunction(fn) => {
      let named = table_name_out(names_in, fn.name, target)
      let args = expr_list_out(named.names, fn.args, target)
      let built: ast.Source = ast.FromFunction(ast.FunctionSource(name: named.name, args: args.items, alias: fn.alias))
      SourceOut(names: args.names, source: built)
    },
    ast.FromJoin(join) => {
      let left = source_out(names_in, join.left, target)
      let right = source_out(left.names, join.right, target)
      let on = expr_option_out(right.names, join.on, target)
      let built: ast.Source = ast.FromJoin(ast.JoinSource(kind: join.kind, natural: join.natural, left: left.source, right: right.source, on: on.value, using_columns: join.using_columns, alias: join.alias))
      SourceOut(names: on.names, source: built)
    },
  }
}

pure select_out(names_in: List[Str], select: ast.Select, target: Str) -> SelectOut {
  var names = names_in
  var with_clause: ast.WithClause? = null
  if select.with_clause != null {
    let clause = select.with_clause ?? ast.WithClause(recursive: false, tables: [])
    var tables: List[ast.Cte] = []
    for cte in clause.tables {
      match cte.body {
        ast.CteSelect(inner) => {
          let sub = select_out(names, inner, target)
          names = sub.names
          tables += [ast.Cte(name: cte.name, columns: cte.columns, materialize: cte.materialize, body: ast.CteSelect(sub.select))]
        },
      }
    }
    let built = ast.WithClause(recursive: clause.recursive, tables: tables)
    with_clause = built
  }
  var body = select.body
  match select.body {
    ast.Core(core) => {
      let columns = output_columns_out(names, core.columns, target)
      names = columns.names
      var new_source: ast.Source? = null
      if core.source != null {
        let source = source_out(names, core.source, target)
        names = source.names
        new_source = source.source
      }
      let filter = expr_option_out(names, core.filter, target)
      names = filter.names
      let grouped = expr_list_out(names, core.group_by, target)
      names = grouped.names
      let having = expr_option_out(names, core.having, target)
      names = having.names
      var windows: List[ast.NamedWindow] = []
      for window in core.windows {
        let spec = window_spec_out(names, window.spec, target)
        names = spec.names
        windows += [ast.NamedWindow(name: window.name, spec: spec.spec)]
      }
      let core_built = ast.SelectCore(distinct: core.distinct, columns: columns.columns, source: new_source, filter: filter.value, group_by: grouped.items, having: having.value, windows: windows)
      body = ast.Core(core_built)
    },
    ast.Values(rows) => {
      var rebuilt: List[List[ast.Expr]] = []
      for row in rows {
        let got = expr_list_out(names, row, target)
        names = got.names
        rebuilt += [got.items]
      }
      body = ast.Values(rebuilt)
    },
    ast.Compound(op, left, right) => {
      let l = body_out(names, left, target)
      let r = body_out(l.names, right, target)
      names = r.names
      body = ast.Compound(op, l.body, r.body)
    },
  }
  let orders = order_terms_out(names, select.order_by, target)
  names = orders.names
  let limit = expr_option_out(names, select.limit, target)
  names = limit.names
  let offset = expr_option_out(names, select.offset, target)
  names = offset.names
  SelectOut(names: names, select: ast.Select(with_clause: with_clause, body: body, order_by: orders.terms, limit: limit.value, offset: offset.value))
}

type BodyOut = {names: List[Str], body: ast.SelectBody}

pure body_out(names_in: List[Str], body: ast.SelectBody, target: Str) -> BodyOut {
  match body {
    ast.Core(core) => {
      let wrapped = ast.Select(with_clause: null, body: body, order_by: [], limit: null, offset: null)
      let got = select_out(names_in, wrapped, target)
      match got.select.body {
        ast.Core(rebuilt) => BodyOut(names: got.names, body: ast.Core(rebuilt)),
        else => BodyOut(names: got.names, body: body),
      }
    },
    ast.Values(rows) => {
      var names = names_in
      var rebuilt: List[List[ast.Expr]] = []
      for row in rows {
        let got = expr_list_out(names, row, target)
        names = got.names
        rebuilt += [got.items]
      }
      BodyOut(names: names, body: ast.Values(rebuilt))
    },
    ast.Compound(op, left, right) => {
      let l = body_out(names_in, left, target)
      let r = body_out(l.names, right, target)
      BodyOut(names: r.names, body: ast.Compound(op, l.body, r.body))
    },
  }
}

pure assignments_out(names_in: List[Str], assignments: List[ast.Assignment], target: Str) -> AssignOut {
  var names = names_in
  var out: List[ast.Assignment] = []
  for assignment in assignments {
    let got = expr_out(names, assignment.expr, target)
    names = got.names
    out += [ast.Assignment(columns: assignment.columns, expr: got.expr)]
  }
  AssignOut(names: names, assignments: out)
}

pure upserts_out(names_in: List[Str], upserts: List[ast.Upsert], target: Str) -> UpsertOut {
  var names = names_in
  var out: List[ast.Upsert] = []
  for upsert in upserts {
    var parts: List[ast.IndexedColumn] = []
    for part in upsert.target {
      let got = expr_out(names, part.expr, target)
      names = got.names
      parts += [ast.IndexedColumn(expr: got.expr, collation: part.collation, descending: part.descending)]
    }
    let target_filter = expr_option_out(names, upsert.target_filter, target)
    names = target_filter.names
    var new_assignments: List[ast.Assignment]? = null
    if upsert.assignments != null {
      let listed = assignments_out(names, upsert.assignments ?? [], target)
      names = listed.names
      let kept: List[ast.Assignment]? = listed.assignments
      new_assignments = kept
    }
    let filter = expr_option_out(names, upsert.filter, target)
    names = filter.names
    out += [ast.Upsert(target: parts, target_filter: target_filter.value, assignments: new_assignments, filter: filter.value)]
  }
  UpsertOut(names: names, upserts: out)
}

type UpsertOut = {names: List[Str], upserts: List[ast.Upsert]}

pure column_def_out(names_in: List[Str], definition: ast.ColumnDef, target: Str) -> ColumnOut {
  var names = names_in
  let default_value = expr_option_out(names, definition.default_value, target)
  names = default_value.names
  var checks: List[ast.CheckRule] = []
  for rule in definition.checks {
    let got = expr_out(names, rule.expr, target)
    names = got.names
    checks += [ast.CheckRule(name: rule.name, expr: got.expr, source_text: rule.source_text)]
  }
  var generated: ast.Generated? = null
  if definition.generated != null {
    let actual = definition.generated ?? ast.Generated(expr: ast.Literal(value.SqlNull), stored: false)
    let got = expr_out(names, actual.expr, target)
    names = got.names
    let built = ast.Generated(expr: got.expr, stored: actual.stored)
    generated = built
  }
  ColumnOut(names: names, definition: ast.ColumnDef(name: definition.name, declared_type: definition.declared_type, primary_key: definition.primary_key, primary_key_descending: definition.primary_key_descending, primary_key_conflict: definition.primary_key_conflict, autoincrement: definition.autoincrement, not_null: definition.not_null, not_null_conflict: definition.not_null_conflict, unique: definition.unique, unique_conflict: definition.unique_conflict, default_value: default_value.value, default_text: definition.default_text, collation: definition.collation, checks: checks, references: definition.references, generated: generated))
}

pure table_body_out(names_in: List[Str], body: ast.TableBody, target: Str) -> TableBodyOut {
  var names = names_in
  var columns: List[ast.ColumnDef] = []
  for column in body.columns {
    let got = column_def_out(names, column, target)
    names = got.names
    columns += [got.definition]
  }
  var keys: List[ast.KeyConstraint] = []
  for constraint in body.keys {
    var indexed: List[ast.IndexedColumn] = []
    for part in constraint.columns {
      let got = expr_out(names, part.expr, target)
      names = got.names
      indexed += [ast.IndexedColumn(expr: got.expr, collation: part.collation, descending: part.descending)]
    }
    keys += [ast.KeyConstraint(name: constraint.name, primary: constraint.primary, columns: indexed, conflict: constraint.conflict)]
  }
  var checks: List[ast.CheckRule] = []
  for rule in body.checks {
    let got = expr_out(names, rule.expr, target)
    names = got.names
    checks += [ast.CheckRule(name: rule.name, expr: got.expr, source_text: rule.source_text)]
  }
  TableBodyOut(names: names, body: ast.TableBody(columns: columns, keys: keys, checks: checks, foreign_keys: body.foreign_keys, strict: body.strict, without_rowid: body.without_rowid))
}

type TableBodyOut = {names: List[Str], body: ast.TableBody}

pure statement_list_out(names_in: List[Str], items: List[ast.Statement], target: Str) -> NamesStatements {
  var names = names_in
  var out: List[ast.Statement] = []
  for item in items {
    let got = statement_out(names, item, target)
    names = got.names
    out += [got.statement]
  }
  NamesStatements(names: names, statements: out)
}

pure statement_out(names_in: List[Str], stmt: ast.Statement, target: Str) -> StatementOut {
  match stmt {
    ast.Query(select) => {
      let got = select_out(names_in, select, target)
      StatementOut(names: got.names, statement: ast.Query(got.select))
    },
    ast.InsertRows(insert) => {
      var names = names_in
      var with_clause: ast.WithClause? = insert.with_clause
      if with_clause != null {
        let clause = with_clause ?? ast.WithClause(recursive: false, tables: [])
        var tables: List[ast.Cte] = []
        for cte in clause.tables {
          match cte.body {
            ast.CteSelect(inner) => {
              let sub = select_out(names, inner, target)
              names = sub.names
              tables += [ast.Cte(name: cte.name, columns: cte.columns, materialize: cte.materialize, body: ast.CteSelect(sub.select))]
            },
          }
        }
        let built = ast.WithClause(recursive: clause.recursive, tables: tables)
        with_clause = built
      }
      let named = table_name_out(names, insert.table, target)
      names = named.names
      var source = insert.source
      match insert.source {
        ast.InsertSelect(inner) => {
          let sub = select_out(names, inner, target)
          names = sub.names
          source = ast.InsertSelect(sub.select)
        },
        ast.InsertDefaults => {},
      }
      let upserts = upserts_out(names, insert.upserts, target)
      names = upserts.names
      let returning = output_columns_out(names, insert.returning, target)
      names = returning.names
      StatementOut(names: names, statement: ast.InsertRows(ast.Insert(with_clause: with_clause, conflict: insert.conflict, table: named.name, alias: insert.alias, columns: insert.columns, source: source, upserts: upserts.upserts, returning: returning.columns)))
    },
    ast.UpdateRows(update) => {
      var names = names_in
      var with_clause: ast.WithClause? = null
      if update.with_clause != null {
        let clause = update.with_clause ?? ast.WithClause(recursive: false, tables: [])
        var tables: List[ast.Cte] = []
        for cte in clause.tables {
          match cte.body {
            ast.CteSelect(inner) => {
              let sub = select_out(names, inner, target)
              names = sub.names
              tables += [ast.Cte(name: cte.name, columns: cte.columns, materialize: cte.materialize, body: ast.CteSelect(sub.select))]
            },
          }
        }
        let built = ast.WithClause(recursive: clause.recursive, tables: tables)
        with_clause = built
      }
      let target_source = source_out(names, ast.FromTable(update.target), target)
      names = target_source.names
      let table_source = match target_source.source {
        ast.FromTable(ts) => ts,
        else => update.target,
      }
      let assigns = assignments_out(names, update.assignments, target)
      names = assigns.names
      var new_source: ast.Source? = null
      if update.source != null {
        let source = source_out(names, update.source, target)
        names = source.names
        new_source = source.source
      }
      let filter = expr_option_out(names, update.filter, target)
      names = filter.names
      let returning = output_columns_out(names, update.returning, target)
      names = returning.names
      StatementOut(names: names, statement: ast.UpdateRows(ast.Update(with_clause: with_clause, conflict: update.conflict, target: table_source, assignments: assigns.assignments, source: new_source, filter: filter.value, returning: returning.columns)))
    },
    ast.DeleteRows(deletion) => {
      var names = names_in
      var with_clause: ast.WithClause? = null
      if deletion.with_clause != null {
        let clause = deletion.with_clause ?? ast.WithClause(recursive: false, tables: [])
        var tables: List[ast.Cte] = []
        for cte in clause.tables {
          match cte.body {
            ast.CteSelect(inner) => {
              let sub = select_out(names, inner, target)
              names = sub.names
              tables += [ast.Cte(name: cte.name, columns: cte.columns, materialize: cte.materialize, body: ast.CteSelect(sub.select))]
            },
          }
        }
        let built = ast.WithClause(recursive: clause.recursive, tables: tables)
        with_clause = built
      }
      let target_source = source_out(names, ast.FromTable(deletion.target), target)
      let table_source = match target_source.source {
        ast.FromTable(ts) => ts,
        else => deletion.target,
      }
      let filter = expr_option_out(target_source.names, deletion.filter, target)
      let returning = output_columns_out(filter.names, deletion.returning, target)
      StatementOut(names: returning.names, statement: ast.DeleteRows(ast.Delete(with_clause: with_clause, target: table_source, filter: filter.value, returning: returning.columns)))
    },
    ast.MakeTable(create) => {
      let named = table_name_out(names_in, create.name, target)
      var definition = create.definition
      match create.definition {
        ast.DefineColumns(body) => {
          let got = table_body_out(named.names, body, target)
          definition = ast.DefineColumns(got.body)
          StatementOut(names: got.names, statement: ast.MakeTable(ast.CreateTable(name: named.name, temporary: create.temporary, if_not_exists: create.if_not_exists, definition: definition)))
        },
        ast.DefineSelect(inner) => {
          let sub = select_out(named.names, inner, target)
          let built: ast.TableDefinition = ast.DefineSelect(sub.select)
          StatementOut(names: sub.names, statement: ast.MakeTable(ast.CreateTable(name: named.name, temporary: create.temporary, if_not_exists: create.if_not_exists, definition: built)))
        },
      }
    },
    ast.MakeIndex(create) => {
      let named = table_name_out(names_in, create.name, target)
      var names = named.names
      var columns: List[ast.IndexedColumn] = []
      for part in create.columns {
        let got = expr_out(names, part.expr, target)
        names = got.names
        columns += [ast.IndexedColumn(expr: got.expr, collation: part.collation, descending: part.descending)]
      }
      let filter = expr_option_out(names, create.filter, target)
      StatementOut(names: filter.names, statement: ast.MakeIndex(ast.CreateIndex(name: named.name, unique: create.unique, if_not_exists: create.if_not_exists, table: create.table, columns: columns, filter: filter.value)))
    },
    ast.MakeView(create) => {
      let named = table_name_out(names_in, create.name, target)
      let sub = select_out(named.names, create.select, target)
      StatementOut(names: sub.names, statement: ast.MakeView(ast.CreateView(name: named.name, temporary: create.temporary, if_not_exists: create.if_not_exists, columns: create.columns, select: sub.select)))
    },
    ast.MakeTrigger(create) => {
      let named = table_name_out(names_in, create.name, target)
      let table = table_name_out(named.names, create.table, target)
      let condition = expr_option_out(table.names, create.condition, target)
      let body = statement_list_out(condition.names, create.body, target)
      StatementOut(names: body.names, statement: ast.MakeTrigger(ast.CreateTrigger(name: named.name, temporary: create.temporary, if_not_exists: create.if_not_exists, time: create.time, event: create.event, table: table.name, condition: condition.value, body: body.statements)))
    },
    ast.MakeVirtual(create) => {
      let named = table_name_out(names_in, create.name, target)
      StatementOut(names: named.names, statement: ast.MakeVirtual(ast.CreateVirtual(name: named.name, if_not_exists: create.if_not_exists, module_name: create.module_name, args: create.args)))
    },
    ast.Drop(object) => {
      let named = table_name_out(names_in, object.name, target)
      StatementOut(names: named.names, statement: ast.Drop(ast.DropObject(kind: object.kind, name: named.name, if_exists: object.if_exists)))
    },
    ast.Alter(alter) => {
      let named = table_name_out(names_in, alter.table, target)
      var action = alter.action
      match alter.action {
        ast.AddColumn(column) => {
          let got = column_def_out(named.names, column, target)
          action = ast.AddColumn(got.definition)
          StatementOut(names: got.names, statement: ast.Alter(ast.AlterTable(table: named.name, action: action)))
        },
        else => StatementOut(names: named.names, statement: ast.Alter(ast.AlterTable(table: named.name, action: action))),
      }
    },
    else => StatementOut(names: names_in, statement: stmt),
  }
}

## Rewrites every table reference qualified with target to the unqualified name and returns the rewritten statement beside every schema name the statement mentions.
export proc rewrite_statement(stmt: ast.Statement, target: Str) -> StatementOut {
  statement_out([], stmt, target)
}

## The distinct schema names, folded, of a list in first-seen order.
export pure distinct_schemas(names: List[Str]) -> List[Str] {
  var out: List[Str] = []
  for name in names {
    let folded = ascii_fold(name)
    var seen = false
    for existing in out {
      if existing == folded { seen = true }
    }
    if !seen { out += [folded] }
  }
  out
}
