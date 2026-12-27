##! Grouping and aggregate analysis for the query executor. strip_select_scalar_distinct removes DISTINCT and * from non-aggregate function calls because SQLite ignores them there, while aggregate calls keep them. collect_aggregates, expr_has_aggregate and first_aggregate_name inspect aggregate calls with structural equality, and rewrite_aggregates replaces each aggregate call with a hidden parameter slot.

use src.contracts.ast
use src.contracts.relation
use src.contracts.value
use src.rel.operators.sort
use src.rel.query.functions as function_dispatch

pure ascii_fold(text: Str) -> Str {
  bytes.from_text(text).lower().utf8() ?? text
}

## One ORDER BY term inside an aggregate call.
export type OrderSpec = {expr: ast.Expr, collation: value.Collation, direction: sort.Direction, nulls: sort.NullsOrder}

## One aggregate call after analysis.
export type AggregatePlan = {call: ast.FunctionCall, args: List[ast.Expr], distinct: Bool, distinct_collations: List[value.Collation], filter: ast.Expr?, order_by: List[OrderSpec], is_minmax: Bool, is_max: Bool}

## Where a group key comes from.
export enum GroupKeySource { GroupKeyColumn(Int), GroupKeyExpr(ast.Expr) }

## One GROUP BY key with its comparison collation.
export type GroupKeyPlan = {source: GroupKeySource, collation: value.Collation}

## Grouping and aggregate plan of one SELECT.
export type GroupPlan = {keys: List[GroupKeyPlan], aggregates: List[AggregatePlan]}

## The scope and row splitting used to evaluate source expressions.
export type EnvShape = {scopes: List[relation.Scope], groups: List[List[Int]], identity: Bool}

## One group's accumulator source row and finalized aggregate values.
export type GroupResult = {source_row: List[value.Value], keys: List[value.Value], values: List[value.Value]}

pure real_equal(left: Float, right: Float) -> Bool {
  let left_bits = bytes.pack_float(left, "binary64", "big") ?? b""
  let right_bits = bytes.pack_float(right, "binary64", "big") ?? b""
  left_bits == right_bits
}

pure value_equal(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false },
    value.SqlInt(a) => match right { value.SqlInt(b) => a == b, else => false },
    value.SqlReal(a) => match right { value.SqlReal(b) => real_equal(a, b), else => false },
    value.SqlText(a) => match right { value.SqlText(b) => a == b, else => false },
    value.SqlBlob(a) => match right { value.SqlBlob(b) => a == b, else => false },
  }
}

pure column_equal(left: ast.ColumnRef, right: ast.ColumnRef) -> Bool {
  let names_equal = ascii_fold(left.name) == ascii_fold(right.name)
  let tables_equal = match left.table { null => right.table == null, else => match right.table { null => false, else => ascii_fold(left.table ?? "") == ascii_fold(right.table ?? "") } }
  let schemas_equal = match left.schema { null => right.schema == null, else => match right.schema { null => false, else => ascii_fold(left.schema ?? "") == ascii_fold(right.schema ?? "") } }
  names_equal and tables_equal and schemas_equal and left.double_quoted == right.double_quoted
}

pure order_term_equal(left: ast.OrderTerm, right: ast.OrderTerm) -> Bool {
  if left.descending != right.descending { return false }
  if !option_bool_equal(left.nulls_first, right.nulls_first) { return false }
  expr_equal(left.expr, right.expr)
}

pure option_bool_equal(left: Bool?, right: Bool?) -> Bool {
  match left {
    null => right == null,
    else => match right {
      null => false,
      else => (left ?? false) == (right ?? false),
    },
  }
}

pure expr_option_equal(left: ast.Expr?, right: ast.Expr?) -> Bool {
  match left {
    null => right == null,
    else => match right {
      null => false,
      else => expr_equal(left ?? ast.Literal(value.SqlNull), right ?? ast.Literal(value.SqlNull)),
    },
  }
}

pure expr_list_equal(left: List[ast.Expr], right: List[ast.Expr]) -> Bool {
  if left.len() != right.len() { return false }
  var index = 0
  while index < left.len() {
    if !expr_equal(left[index], right[index]) { return false }
    index += 1
  }
  true
}

pure case_equal(left: ast.CaseExpr, right: ast.CaseExpr) -> Bool {
  if !expr_option_equal(left.subject, right.subject) { return false }
  if left.arms.len() != right.arms.len() { return false }
  var index = 0
  while index < left.arms.len() {
    if !expr_equal(left.arms[index].condition, right.arms[index].condition) { return false }
    if !expr_equal(left.arms[index].result, right.arms[index].result) { return false }
    index += 1
  }
  expr_option_equal(left.otherwise, right.otherwise)
}

pure pattern_equal(left: ast.PatternTest, right: ast.PatternTest) -> Bool {
  let op_equal = match left.op { ast.Like => match right.op { ast.Like => true, else => false }, ast.Glob => match right.op { ast.Glob => true, else => false }, ast.Regexp => match right.op { ast.Regexp => true, else => false }, ast.Match => match right.op { ast.Match => true, else => false } }
  op_equal and left.negated == right.negated and expr_equal(left.subject, right.subject) and expr_equal(left.pattern, right.pattern) and expr_option_equal(left.escape, right.escape)
}

pure range_equal(left: ast.RangeTest, right: ast.RangeTest) -> Bool {
  left.negated == right.negated and expr_equal(left.subject, right.subject) and expr_equal(left.low, right.low) and expr_equal(left.high, right.high)
}

pure in_equal(left: ast.InTest, right: ast.InTest) -> Bool {
  if left.negated != right.negated { return false }
  if !expr_equal(left.subject, right.subject) { return false }
  match left.source {
    ast.InList(left_items) => match right.source {
      ast.InList(right_items) => expr_list_equal(left_items, right_items),
      else => false,
    },
    else => false,
  }
}

pure function_time_equal(left: ast.FunctionCall, right: ast.FunctionCall) -> Bool {
  if ascii_fold(left.name) != ascii_fold(right.name) { return false }
  if left.distinct != right.distinct or left.star != right.star { return false }
  if !expr_list_equal(left.args, right.args) { return false }
  if left.order_by.len() != right.order_by.len() { return false }
  var index = 0
  while index < left.order_by.len() {
    if !order_term_equal(left.order_by[index], right.order_by[index]) { return false }
    index += 1
  }
  if !expr_option_equal(left.filter, right.filter) { return false }
  match left.over {
    null => right.over == null,
    else => false,
  }
}

## Structural equality of two expressions, comparing function names and column names case-insensitively and literal values exactly.
export pure expr_equal(left: ast.Expr, right: ast.Expr) -> Bool {
  match left {
    ast.Literal(a) => match right { ast.Literal(b) => value_equal(a, b), else => false },
    ast.Boolean(a) => match right { ast.Boolean(b) => a == b, else => false },
    ast.Parameter(a) => match right { ast.Parameter(b) => a == b, else => false },
    ast.Column(a) => match right { ast.Column(b) => column_equal(a, b), else => false },
    ast.Unary(op, inner) => match right {
      ast.Unary(op2, inner2) => match op {
        ast.Negate => match op2 { ast.Negate => expr_equal(inner, inner2), else => false },
        ast.Identity => match op2 { ast.Identity => expr_equal(inner, inner2), else => false },
        ast.BitNot => match op2 { ast.BitNot => expr_equal(inner, inner2), else => false },
        ast.LogicalNot => match op2 { ast.LogicalNot => expr_equal(inner, inner2), else => false },
        ast.IsNullTest => match op2 { ast.IsNullTest => expr_equal(inner, inner2), else => false },
        ast.NotNullTest => match op2 { ast.NotNullTest => expr_equal(inner, inner2), else => false },
      },
      else => false,
    },
    ast.Binary(op, a, b) => match right {
      ast.Binary(op2, a2, b2) => binary_op_equal(op, op2) and expr_equal(a, a2) and expr_equal(b, b2),
      else => false,
    },
    ast.Pattern(a) => match right { ast.Pattern(b) => pattern_equal(a, b), else => false },
    ast.Between(a) => match right { ast.Between(b) => range_equal(a, b), else => false },
    ast.In(a) => match right { ast.In(b) => in_equal(a, b), else => false },
    ast.Collate(inner, name) => match right { ast.Collate(inner2, name2) => ascii_fold(name) == ascii_fold(name2) and expr_equal(inner, inner2), else => false },
    ast.Cast(inner, name) => match right { ast.Cast(inner2, name2) => ascii_fold(name) == ascii_fold(name2) and expr_equal(inner, inner2), else => false },
    ast.Case(node) => match right { ast.Case(node2) => case_equal(node, node2), else => false },
    ast.Function(call) => match right { ast.Function(call2) => function_time_equal(call, call2), else => false },
    ast.RowValue(items) => match right { ast.RowValue(items2) => expr_list_equal(items, items2), else => false },
    ast.Raise(action, payload) => match right {
      ast.Raise(action2, payload2) => raise_action_equal(action, action2) and expr_option_equal(payload, payload2),
      else => false,
    },
    else => false,
  }
}

pure raise_action_equal(left: ast.RaiseAction, right: ast.RaiseAction) -> Bool {
  match left {
    ast.RaiseIgnore => match right { ast.RaiseIgnore => true, else => false },
    ast.RaiseRollback => match right { ast.RaiseRollback => true, else => false },
    ast.RaiseAbort => match right { ast.RaiseAbort => true, else => false },
    ast.RaiseFail => match right { ast.RaiseFail => true, else => false },
  }
}

pure binary_op_equal(left: ast.BinaryOp, right: ast.BinaryOp) -> Bool {
  match left {
    ast.Concat => match right { ast.Concat => true, else => false },
    ast.Multiply => match right { ast.Multiply => true, else => false },
    ast.Divide => match right { ast.Divide => true, else => false },
    ast.Remainder => match right { ast.Remainder => true, else => false },
    ast.Add => match right { ast.Add => true, else => false },
    ast.Subtract => match right { ast.Subtract => true, else => false },
    ast.BitAnd => match right { ast.BitAnd => true, else => false },
    ast.BitOr => match right { ast.BitOr => true, else => false },
    ast.ShiftLeft => match right { ast.ShiftLeft => true, else => false },
    ast.ShiftRight => match right { ast.ShiftRight => true, else => false },
    ast.Less => match right { ast.Less => true, else => false },
    ast.LessEqual => match right { ast.LessEqual => true, else => false },
    ast.Greater => match right { ast.Greater => true, else => false },
    ast.GreaterEqual => match right { ast.GreaterEqual => true, else => false },
    ast.Equal => match right { ast.Equal => true, else => false },
    ast.NotEqual => match right { ast.NotEqual => true, else => false },
    ast.Is => match right { ast.Is => true, else => false },
    ast.IsNot => match right { ast.IsNot => true, else => false },
    ast.LogicalAnd => match right { ast.LogicalAnd => true, else => false },
    ast.LogicalOr => match right { ast.LogicalOr => true, else => false },
    ast.JsonExtract => match right { ast.JsonExtract => true, else => false },
    ast.JsonExtractText => match right { ast.JsonExtractText => true, else => false },
  }
}

pure normalize_order_term(term: ast.OrderTerm) -> ast.OrderTerm {
  ast.OrderTerm(expr: normalize_expr(term.expr), descending: term.descending, nulls_first: term.nulls_first)
}

pure normalize_expr_option(expr: ast.Expr?) -> ast.Expr? {
  if expr == null { return null }
  let out: ast.Expr? = normalize_expr(expr ?? ast.Literal(value.SqlNull))
  out
}

pure normalize_function(call: ast.FunctionCall) -> ast.FunctionCall {
  var args: List[ast.Expr] = []
  for arg in call.args { args += [normalize_expr(arg)] }
  var order_by: List[ast.OrderTerm] = []
  for term in call.order_by { order_by += [normalize_order_term(term)] }
  let kind = function_dispatch.classify_call(call.name, call.args.len())
  let aggregate_call = match kind {
    function_dispatch.CallAggregate => true,
    else => false,
  }
  let distinct = if aggregate_call { call.distinct } else { false }
  let star = if aggregate_call { call.star } else { false }
  ast.FunctionCall(name: call.name, distinct: distinct, star: star, args: args, order_by: order_by, filter: normalize_expr_option(call.filter), over: call.over)
}

pure expr_needs_normalize_list(items: List[ast.Expr]) -> Bool {
  for item in items {
    if expr_needs_normalize(item) { return true }
  }
  false
}

pure expr_needs_normalize(expr: ast.Expr) -> Bool {
  match expr {
    ast.Function(_) => true,
    ast.Unary(_, inner) => expr_needs_normalize(inner),
    ast.Binary(_, left, right) => expr_needs_normalize(left) or expr_needs_normalize(right),
    ast.Pattern(test) => {
      if expr_needs_normalize(test.subject) or expr_needs_normalize(test.pattern) { return true }
      if test.escape != null and expr_needs_normalize(test.escape ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    ast.Between(range) => expr_needs_normalize(range.subject) or expr_needs_normalize(range.low) or expr_needs_normalize(range.high),
    ast.In(test) => {
      if expr_needs_normalize(test.subject) { return true }
      match test.source {
        ast.InList(items) => expr_needs_normalize_list(items),
        else => false,
      }
    },
    ast.Collate(inner, _) => expr_needs_normalize(inner),
    ast.Cast(inner, _) => expr_needs_normalize(inner),
    ast.Case(node) => {
      if node.subject != null and expr_needs_normalize(node.subject ?? ast.Literal(value.SqlNull)) { return true }
      for arm in node.arms {
        if expr_needs_normalize(arm.condition) or expr_needs_normalize(arm.result) { return true }
      }
      if node.otherwise != null and expr_needs_normalize(node.otherwise ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    ast.RowValue(items) => expr_needs_normalize_list(items),
    ast.Raise(_, payload) => {
      if payload != null and expr_needs_normalize(payload ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    else => false,
  }
}

pure normalize_expr(expr: ast.Expr) -> ast.Expr {
  if !expr_needs_normalize(expr) { return expr }
  match expr {
    ast.Literal(_) => expr,
    ast.Boolean(_) => expr,
    ast.Parameter(_) => expr,
    ast.Column(_) => expr,
    ast.Unary(op, inner) => ast.Unary(op, normalize_expr(inner)),
    ast.Binary(op, left, right) => ast.Binary(op, normalize_expr(left), normalize_expr(right)),
    ast.Pattern(test) => ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: normalize_expr(test.subject), pattern: normalize_expr(test.pattern), escape: normalize_expr_option(test.escape))),
    ast.Between(range) => ast.Between(ast.RangeTest(negated: range.negated, subject: normalize_expr(range.subject), low: normalize_expr(range.low), high: normalize_expr(range.high))),
    ast.In(test) => {
      let source = match test.source {
        ast.InList(items) => {
          var normalized: List[ast.Expr] = []
          for item in items { normalized += [normalize_expr(item)] }
          ast.InList(normalized)
        },
        ast.InSelect(select) => ast.InSelect(select),
        ast.InTable(table) => ast.InTable(table),
      }
      ast.In(ast.InTest(negated: test.negated, subject: normalize_expr(test.subject), source: source))
    },
    ast.Collate(inner, name) => ast.Collate(normalize_expr(inner), name),
    ast.Cast(inner, name) => ast.Cast(normalize_expr(inner), name),
    ast.Case(node) => {
      var arms: List[ast.CaseArm] = []
      for arm in node.arms { arms += [ast.CaseArm(condition: normalize_expr(arm.condition), result: normalize_expr(arm.result))] }
      ast.Case(ast.CaseExpr(subject: normalize_expr_option(node.subject), arms: arms, otherwise: normalize_expr_option(node.otherwise)))
    },
    ast.Function(call) => ast.Function(normalize_function(call)),
    ast.Exists(select) => ast.Exists(select),
    ast.Scalar(select) => ast.Scalar(select),
    ast.RowValue(items) => {
      var normalized: List[ast.Expr] = []
      for item in items { normalized += [normalize_expr(item)] }
      ast.RowValue(normalized)
    },
    ast.Raise(action, payload) => ast.Raise(action, normalize_expr_option(payload)),
  }
}

pure normalize_output_column(column: ast.OutputColumn) -> ast.OutputColumn {
  match column {
    ast.Output(out) => ast.Output(ast.OutputExpr(expr: normalize_expr(out.expr), alias: out.alias, source_text: out.source_text)),
    else => column,
  }
}

pure normalize_table_source(ts: ast.TableSource) -> ast.TableSource {
  ts
}

pure normalize_function_source(fs: ast.FunctionSource) -> ast.FunctionSource {
  var args: List[ast.Expr] = []
  for arg in fs.args { args += [normalize_expr(arg)] }
  ast.FunctionSource(name: fs.name, args: args, alias: fs.alias)
}

pure normalize_source(source: ast.Source) -> ast.Source {
  match source {
    ast.FromTable(ts) => ast.FromTable(normalize_table_source(ts)),
    ast.FromSelect(ss) => ast.FromSelect(ast.SelectSource(select: normalize_select(ss.select), alias: ss.alias)),
    ast.FromFunction(fs) => ast.FromFunction(normalize_function_source(fs)),
    ast.FromJoin(join) => ast.FromJoin(ast.JoinSource(kind: join.kind, natural: join.natural, left: normalize_source(join.left), right: normalize_source(join.right), on: normalize_expr_option(join.on), using_columns: join.using_columns, alias: join.alias)),
  }
}

pure normalize_source_option(source: ast.Source?) -> ast.Source? {
  if source == null { return null }
  let out: ast.Source? = normalize_source(source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)))
  out
}

pure normalize_window_spec(spec: ast.WindowSpec) -> ast.WindowSpec {
  var partition_by: List[ast.Expr] = []
  for item in spec.partition_by { partition_by += [normalize_expr(item)] }
  var order_by: List[ast.OrderTerm] = []
  for term in spec.order_by { order_by += [normalize_order_term(term)] }
  ast.WindowSpec(base: spec.base, partition_by: partition_by, order_by: order_by, frame: spec.frame)
}

pure normalize_window_ref(window: ast.WindowRef?) -> ast.WindowRef? {
  if window == null { return null }
  let value = window ?? ast.WindowName("")
  match value {
    ast.WindowName(name) => {
      let out: ast.WindowRef? = ast.WindowName(name)
      out
    },
    ast.WindowInline(spec) => {
      let out: ast.WindowRef? = ast.WindowInline(normalize_window_spec(spec))
      out
    },
  }
}

pure normalize_select_core(core: ast.SelectCore) -> ast.SelectCore {
  var columns: List[ast.OutputColumn] = []
  for column in core.columns { columns += [normalize_output_column(column)] }
  var group_by: List[ast.Expr] = []
  for item in core.group_by { group_by += [normalize_expr(item)] }
  var windows: List[ast.NamedWindow] = []
  for item in core.windows { windows += [ast.NamedWindow(name: item.name, spec: normalize_window_spec(item.spec))] }
  ast.SelectCore(distinct: core.distinct, columns: columns, source: normalize_source_option(core.source), filter: normalize_expr_option(core.filter), group_by: group_by, having: normalize_expr_option(core.having), windows: windows)
}

pure normalize_body(body: ast.SelectBody) -> ast.SelectBody {
  match body {
    ast.Core(core) => ast.Core(normalize_select_core(core)),
    ast.Values(rows) => {
      var normalized: List[List[ast.Expr]] = []
      for row in rows {
        var out: List[ast.Expr] = []
        for item in row { out += [normalize_expr(item)] }
        normalized += [out]
      }
      ast.Values(normalized)
    },
    ast.Compound(op, left, right) => ast.Compound(op, normalize_body(left), normalize_body(right)),
  }
}

pure normalize_select(select: ast.Select) -> ast.Select {
  var order_by: List[ast.OrderTerm] = []
  for term in select.order_by { order_by += [normalize_order_term(term)] }
  ast.Select(with_clause: select.with_clause, body: normalize_body(select.body), order_by: order_by, limit: normalize_expr_option(select.limit), offset: normalize_expr_option(select.offset))
}

## Removes DISTINCT and * from non-aggregate function calls in a SELECT, because SQLite ignores them there; aggregate calls keep both.
export pure strip_select_scalar_distinct(select: ast.Select) -> ast.Select {
  normalize_select(select)
}

pure expr_list_has_aggregate(items: List[ast.Expr]) -> Bool {
  for item in items {
    if expr_has_aggregate(item) { return true }
  }
  false
}

pure expr_option_has_aggregate(expr: ast.Expr?) -> Bool {
  if expr == null { return false }
  expr_has_aggregate(expr ?? ast.Literal(value.SqlNull))
}

## Whether an expression contains any aggregate function call.
export pure expr_has_aggregate(expr: ast.Expr) -> Bool {
  match expr {
    ast.Function(call) => {
      let kind = function_dispatch.classify_call(call.name, call.args.len())
      let is_aggregate = match kind {
        function_dispatch.CallAggregate => call.over == null,
        else => false,
      }
      if is_aggregate { return true }
      if expr_list_has_aggregate(call.args) { return true }
      for term in call.order_by {
        if expr_has_aggregate(term.expr) { return true }
      }
      expr_option_has_aggregate(call.filter)
    },
    ast.Unary(_, inner) => expr_has_aggregate(inner),
    ast.Binary(_, left, right) => expr_has_aggregate(left) or expr_has_aggregate(right),
    ast.Pattern(test) => expr_has_aggregate(test.subject) or expr_has_aggregate(test.pattern) or expr_option_has_aggregate(test.escape),
    ast.Between(range) => expr_has_aggregate(range.subject) or expr_has_aggregate(range.low) or expr_has_aggregate(range.high),
    ast.In(test) => {
      if expr_has_aggregate(test.subject) { return true }
      match test.source {
        ast.InList(items) => expr_list_has_aggregate(items),
        else => false,
      }
    },
    ast.Collate(inner, _) => expr_has_aggregate(inner),
    ast.Cast(inner, _) => expr_has_aggregate(inner),
    ast.Case(node) => {
      if expr_has_aggregate(node.subject ?? ast.Literal(value.SqlNull)) and node.subject != null { return true }
      for arm in node.arms {
        if expr_has_aggregate(arm.condition) or expr_has_aggregate(arm.result) { return true }
      }
      expr_option_has_aggregate(node.otherwise)
    },
    ast.RowValue(items) => expr_list_has_aggregate(items),
    ast.Raise(_, payload) => expr_option_has_aggregate(payload),
    else => false,
  }
}

pure list_first_aggregate(items: List[ast.Expr]) -> Str? {
  for item in items {
    let found = first_aggregate_name(item)
    if found != null { return found }
  }
  null
}

pure option_first_aggregate(expr: ast.Expr?) -> Str? {
  if expr == null { return null }
  first_aggregate_name(expr ?? ast.Literal(value.SqlNull))
}

## The name of the first aggregate function call in expression order, or null.
export pure first_aggregate_name(expr: ast.Expr) -> Str? {
  match expr {
    ast.Function(call) => {
      let kind = function_dispatch.classify_call(call.name, call.args.len())
      let is_aggregate = match kind {
        function_dispatch.CallAggregate => call.over == null,
        else => false,
      }
      if is_aggregate { return call.name }
      let arg_name = list_first_aggregate(call.args)
      if arg_name != null { return arg_name }
      for term in call.order_by {
        let term_name = first_aggregate_name(term.expr)
        if term_name != null { return term_name }
      }
      option_first_aggregate(call.filter)
    },
    ast.Unary(_, inner) => first_aggregate_name(inner),
    ast.Binary(_, left, right) => {
      let left_name = first_aggregate_name(left)
      if left_name != null { return left_name }
      first_aggregate_name(right)
    },
    ast.Pattern(test) => {
      let subject_name = first_aggregate_name(test.subject)
      if subject_name != null { return subject_name }
      let pattern_name = first_aggregate_name(test.pattern)
      if pattern_name != null { return pattern_name }
      option_first_aggregate(test.escape)
    },
    ast.Between(range) => {
      let subject_name = first_aggregate_name(range.subject)
      if subject_name != null { return subject_name }
      let low_name = first_aggregate_name(range.low)
      if low_name != null { return low_name }
      first_aggregate_name(range.high)
    },
    ast.In(test) => {
      let subject_name = first_aggregate_name(test.subject)
      if subject_name != null { return subject_name }
      match test.source {
        ast.InList(items) => list_first_aggregate(items),
        else => null,
      }
    },
    ast.Collate(inner, _) => first_aggregate_name(inner),
    ast.Cast(inner, _) => first_aggregate_name(inner),
    ast.Case(node) => {
      if node.subject != null {
        let subject_name = first_aggregate_name(node.subject ?? ast.Literal(value.SqlNull))
        if subject_name != null { return subject_name }
      }
      for arm in node.arms {
        let condition_name = first_aggregate_name(arm.condition)
        if condition_name != null { return condition_name }
        let result_name = first_aggregate_name(arm.result)
        if result_name != null { return result_name }
      }
      option_first_aggregate(node.otherwise)
    },
    ast.RowValue(items) => list_first_aggregate(items),
    ast.Raise(_, payload) => option_first_aggregate(payload),
    else => null,
  }
}

pure find_aggregate_call(specs: List[ast.FunctionCall], call: ast.FunctionCall) -> Int {
  var index = 0
  while index < specs.len() {
    if function_time_equal(specs[index], call) { return index }
    index += 1
  }
  -1
}

pure collect_expr(expr: ast.Expr, specs_in: List[ast.FunctionCall]) -> List[ast.FunctionCall] {
  var specs = specs_in
  match expr {
    ast.Function(call) => {
      let kind = function_dispatch.classify_call(call.name, call.args.len())
      let is_aggregate = match kind {
        function_dispatch.CallAggregate => call.over == null,
        else => false,
      }
      if is_aggregate {
        if find_aggregate_call(specs, call) < 0 {
          specs += [call]
        }
        return specs
      }
      for arg in call.args { specs = collect_expr(arg, specs) }
      for term in call.order_by { specs = collect_expr(term.expr, specs) }
      if call.filter != null { specs = collect_expr(call.filter ?? ast.Literal(value.SqlNull), specs) }
      specs
    },
    ast.Unary(_, inner) => collect_expr(inner, specs),
    ast.Binary(_, left, right) => {
      let after_left = collect_expr(left, specs)
      collect_expr(right, after_left)
    },
    ast.Pattern(test) => {
      var out = collect_expr(test.subject, specs)
      out = collect_expr(test.pattern, out)
      if test.escape != null { out = collect_expr(test.escape ?? ast.Literal(value.SqlNull), out) }
      out
    },
    ast.Between(range) => {
      var out = collect_expr(range.subject, specs)
      out = collect_expr(range.low, out)
      collect_expr(range.high, out)
    },
    ast.In(test) => {
      var out = collect_expr(test.subject, specs)
      match test.source {
        ast.InList(items) => {
          for item in items { out = collect_expr(item, out) }
          out
        },
        else => out,
      }
    },
    ast.Collate(inner, _) => collect_expr(inner, specs),
    ast.Cast(inner, _) => collect_expr(inner, specs),
    ast.Case(node) => {
      var out = specs
      if node.subject != null { out = collect_expr(node.subject ?? ast.Literal(value.SqlNull), out) }
      for arm in node.arms {
        out = collect_expr(arm.condition, out)
        out = collect_expr(arm.result, out)
      }
      if node.otherwise != null { out = collect_expr(node.otherwise ?? ast.Literal(value.SqlNull), out) }
      out
    },
    ast.RowValue(items) => {
      var out = specs
      for item in items { out = collect_expr(item, out) }
      out
    },
    ast.Raise(_, payload) => {
      if payload != null { return collect_expr(payload ?? ast.Literal(value.SqlNull), specs) }
      specs
    },
    else => specs,
  }
}

## Appends the distinct aggregate calls of an expression to specs in discovery order, matching structurally equal calls.
export pure collect_aggregates(expr: ast.Expr, specs: List[ast.FunctionCall]) -> List[ast.FunctionCall] {
  collect_expr(expr, specs)
}

pure rewrite_order_term(term: ast.OrderTerm, specs: List[ast.FunctionCall], base: Int) -> ast.OrderTerm {
  ast.OrderTerm(expr: rewrite_expr(term.expr, specs, base), descending: term.descending, nulls_first: term.nulls_first)
}

pure rewrite_expr_option(expr: ast.Expr?, specs: List[ast.FunctionCall], base: Int) -> ast.Expr? {
  if expr == null { return null }
  let out: ast.Expr? = rewrite_expr(expr ?? ast.Literal(value.SqlNull), specs, base)
  out
}

pure rewrite_function(call: ast.FunctionCall, specs: List[ast.FunctionCall], base: Int) -> ast.FunctionCall {
  var args: List[ast.Expr] = []
  for arg in call.args { args += [rewrite_expr(arg, specs, base)] }
  var order_by: List[ast.OrderTerm] = []
  for term in call.order_by { order_by += [rewrite_order_term(term, specs, base)] }
  ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: rewrite_expr_option(call.filter, specs, base), over: call.over)
}

pure rewrite_expr(expr: ast.Expr, specs: List[ast.FunctionCall], base: Int) -> ast.Expr {
  match expr {
    ast.Literal(_) => expr,
    ast.Boolean(_) => expr,
    ast.Parameter(_) => expr,
    ast.Column(_) => expr,
    ast.Unary(op, inner) => ast.Unary(op, rewrite_expr(inner, specs, base)),
    ast.Binary(op, left, right) => ast.Binary(op, rewrite_expr(left, specs, base), rewrite_expr(right, specs, base)),
    ast.Pattern(test) => ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: rewrite_expr(test.subject, specs, base), pattern: rewrite_expr(test.pattern, specs, base), escape: rewrite_expr_option(test.escape, specs, base))),
    ast.Between(range) => ast.Between(ast.RangeTest(negated: range.negated, subject: rewrite_expr(range.subject, specs, base), low: rewrite_expr(range.low, specs, base), high: rewrite_expr(range.high, specs, base))),
    ast.In(test) => {
      let source = match test.source {
        ast.InList(items) => {
          var rewritten: List[ast.Expr] = []
          for item in items { rewritten += [rewrite_expr(item, specs, base)] }
          ast.InList(rewritten)
        },
        ast.InSelect(select) => ast.InSelect(select),
        ast.InTable(table) => ast.InTable(table),
      }
      ast.In(ast.InTest(negated: test.negated, subject: rewrite_expr(test.subject, specs, base), source: source))
    },
    ast.Collate(inner, name) => ast.Collate(rewrite_expr(inner, specs, base), name),
    ast.Cast(inner, name) => ast.Cast(rewrite_expr(inner, specs, base), name),
    ast.Case(node) => {
      var arms: List[ast.CaseArm] = []
      for arm in node.arms { arms += [ast.CaseArm(condition: rewrite_expr(arm.condition, specs, base), result: rewrite_expr(arm.result, specs, base))] }
      ast.Case(ast.CaseExpr(subject: rewrite_expr_option(node.subject, specs, base), arms: arms, otherwise: rewrite_expr_option(node.otherwise, specs, base)))
    },
    ast.Function(call) => {
      let kind = function_dispatch.classify_call(call.name, call.args.len())
      let is_aggregate = match kind {
        function_dispatch.CallAggregate => call.over == null,
        else => false,
      }
      if is_aggregate {
        let index = find_aggregate_call(specs, call)
        if index >= 0 {
          return ast.Parameter(base + index)
        }
        return expr
      }
      ast.Function(rewrite_function(call, specs, base))
    },
    ast.Exists(select) => ast.Exists(select),
    ast.Scalar(select) => ast.Scalar(select),
    ast.RowValue(items) => {
      var rewritten: List[ast.Expr] = []
      for item in items { rewritten += [rewrite_expr(item, specs, base)] }
      ast.RowValue(rewritten)
    },
    ast.Raise(action, payload) => ast.Raise(action, rewrite_expr_option(payload, specs, base)),
  }
}

## Replaces each aggregate call in expr that matches specs with the hidden parameter base+index.
export pure rewrite_aggregates(expr: ast.Expr, specs: List[ast.FunctionCall], base: Int) -> ast.Expr {
  rewrite_expr(expr, specs, base)
}
