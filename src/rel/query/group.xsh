##! Grouping and aggregate execution for the query executor. strip_select_scalar_distinct removes DISTINCT and * from non-aggregate function calls because SQLite ignores them there, while aggregate calls keep them. collect_aggregates, expr_has_aggregate and first_aggregate_name inspect aggregate calls with structural equality. rewrite_aggregates replaces each aggregate call with a hidden parameter slot. groups consumes source rows, evaluates group keys, FILTER, DISTINCT arguments, aggregate ORDER BY buffers and min/max bare-column selection with SQLite's accumulator rules, holds groups and buffered aggregate rows within limits.sort_rows, and yields each group's accumulator row with its finalized aggregate values.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.transaction
use src.contracts.value
use src.rel.expr as rel_expr
use src.rel.functions.aggregate
use src.rel.operators.sort
use src.rel.query.functions as function_dispatch
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number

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

type BufferedRow = {keys: List[value.Value], args: List[value.Value]}
type Runner = {plan: AggregatePlan, state: aggregate.AggregateState, seen: List[List[value.Value]], pending: List[BufferedRow], best: value.Value, has_best: Bool}
type GroupAccum = {keys: List[value.Value], source_row: List[value.Value], row_count: Int, reg_hit: Bool, runners: List[Runner]}
type StepResult = {group: GroupAccum, buffered: Int}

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

pure normalize_expr(expr: ast.Expr) -> ast.Expr {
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

pure normalized_value(item: value.Value) -> value.Value {
  match item {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { item },
    else => item,
  }
}

pure null_values(count: Int) -> List[value.Value] {
  var out: List[value.Value] = []
  var index = 0
  while index < count { out += [value.SqlNull]; index += 1 }
  out
}

pure shape_width(shape: EnvShape) -> Int {
  var width = 0
  for scope in shape.scopes { width += scope.columns.len() }
  width
}

pure split_row(shape: EnvShape, row: List[value.Value]) -> List[List[value.Value]] {
  if shape.identity {
    let rows: List[List[value.Value]] = [row]
    rows
  } else {
    var rows: List[List[value.Value]] = []
    for group in shape.groups {
      var values: List[value.Value] = []
      for position in group { values += [row[position]] }
      rows += [values]
    }
    rows
  }
}

pure keys_equal(left: List[value.Value], right: List[value.Value], keys: List[GroupKeyPlan]) -> Bool {
  var index = 0
  while index < keys.len() {
    if value_compare.compare_values(left[index], right[index], keys[index].collation) != 0 { return false }
    index += 1
  }
  true
}

pure tuple_seen(seen: List[List[value.Value]], values: List[value.Value], collations: List[value.Collation]) -> Bool {
  for previous in seen {
    if previous.len() == values.len() {
      var equal = true
      var index = 0
      while index < values.len() {
        let collation = if index < collations.len() { collations[index] } else { value.Binary }
        if value_compare.compare_values(previous[index], values[index], collation) != 0 {
          equal = false
        }
        index += 1
      }
      if equal { return true }
    }
  }
  false
}

pure is_null_item(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

pure compare_order_value(left: value.Value, right: value.Value, spec: OrderSpec) -> Int {
  let left_null = is_null_item(left)
  let right_null = is_null_item(right)
  if left_null or right_null {
    if left_null and right_null { return 0 }
    let nulls_first = match spec.nulls {
      sort.NullsFirst => true,
      sort.NullsLast => false,
    }
    if left_null { if nulls_first { return -1 } else { return 1 } }
    if nulls_first { return 1 } else { return -1 }
  }
  let order = value_compare.compare_values(left, right, spec.collation)
  if order == 0 { return 0 }
  let signed = if order < 0 { -1 } else { 1 }
  match spec.direction {
    sort.Ascending => signed,
    sort.Descending => 0 - signed,
  }
}

pure compare_order_rows(left: List[value.Value], right: List[value.Value], specs: List[OrderSpec]) -> Int {
  var index = 0
  while index < specs.len() {
    let order = compare_order_value(left[index], right[index], specs[index])
    if order != 0 { return order }
    index += 1
  }
  0
}

pure merge_order_rows(left: List[List[value.Value]], right: List[List[value.Value]], specs: List[OrderSpec]) -> List[List[value.Value]] {
  var merged: List[List[value.Value]] = []
  var left_index = 0
  var right_index = 0
  while left_index < left.len() and right_index < right.len() {
    if compare_order_rows(left[left_index], right[right_index], specs) <= 0 {
      merged += [left[left_index]]
      left_index += 1
    } else {
      merged += [right[right_index]]
      right_index += 1
    }
  }
  while left_index < left.len() { merged += [left[left_index]]; left_index += 1 }
  while right_index < right.len() { merged += [right[right_index]]; right_index += 1 }
  merged
}

pure order_rows_stable(rows: List[List[value.Value]], specs: List[OrderSpec]) -> List[List[value.Value]] {
  if rows.len() <= 1 { return rows }
  let middle = rows.len() / 2
  let left = order_rows_stable(rows[..middle], specs)
  let right = order_rows_stable(rows[middle..], specs)
  merge_order_rows(left, right, specs)
}

pure plan_has_needcoll(plan: GroupPlan) -> Bool {
  for item in plan.aggregates {
    if item.is_minmax { return true }
  }
  false
}

pure plan_has_unfiltered_minmax(plan: GroupPlan) -> Bool {
  for item in plan.aggregates {
    if item.is_minmax and item.filter == null { return true }
  }
  false
}

pure check_group_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"group by would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

pure check_buffer_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"aggregate would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

proc start_runners(plan: GroupPlan) -> Result[List[Runner], failure.DbError] {
  var runners: List[Runner] = []
  for ap in plan.aggregates {
    match aggregate.start(ap.call.name, ap.call.args.len()) {
      Err(error_value) => return Err(error_value),
      Ok(state_value) => {
        if state_value != null {
          runners += [Runner(plan: ap, state: state_value, seen: [], pending: [], best: value.SqlNull, has_best: false)]
        } else {
          return Err(failure.DbError.Mismatch(message: "aggregate lookup returned no state"))
        }
      },
    }
  }
  Ok(runners)
}

proc evaluate_value(expr: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[value.Value, failure.DbError] {
  let operand = rel_expr.evaluate(expr, environment, functions, run_query)?
  Ok(operand.value)
}

proc step_group_row(group_in: GroupAccum, source_row: List[value.Value], environment: relation.Env, use_first_row_flag: Bool, plan: GroupPlan, limits: transaction.Limits, functions: relation.FunctionCaller, run_query: relation.QueryRunner, buffered_in: Int) -> Result[StepResult, failure.DbError] {
  let first_row = group_in.row_count == 0
  let reg_acc = if first_row { false } else { true }
  var reg_hit = group_in.reg_hit
  var buffered = buffered_in
  var next_runners: List[Runner] = []
  var index = 0
  while index < group_in.runners.len() {
    let runner = group_in.runners[index]
    let ap = plan.aggregates[index]
    var state_now = runner.state
    var seen = runner.seen
    var pending = runner.pending
    var best = runner.best
    var has_best = runner.has_best
    var should_step = true
    if ap.filter != null {
      if ap.is_minmax and use_first_row_flag {
        reg_hit = reg_acc
      }
      let filter_value = evaluate_value(ap.filter ?? ast.Literal(value.SqlNull), environment, functions, run_query)?
      let passes = match arithmetic.truth_of(filter_value) { value.IsTrue => true, else => false }
      if !passes { should_step = false }
    }
    if should_step {
      var arg_operands: List[relation.Operand] = []
      var arg_values: List[value.Value] = []
      for arg in ap.args {
        let operand = rel_expr.evaluate(arg, environment, functions, run_query)?
        arg_operands += [operand]
        arg_values += [operand.value]
      }
      if ap.distinct {
        if tuple_seen(seen, arg_values, ap.distinct_collations) {
          should_step = false
        } else {
          let _ = check_buffer_capacity(buffered, limits)?
          buffered += 1
          seen = seen + [arg_values]
        }
      }
      if should_step {
        if ap.is_minmax {
          reg_hit = false
          let operand = arg_operands[0]
          let effective_collation = operand.collation ?? value.Binary
          let candidate = normalized_value(operand.value)
          var skip = false
          match candidate {
            value.SqlNull => {
              if has_best { skip = true } else { skip = false }
            },
            else => {
              if !has_best {
                has_best = true
                best = candidate
                skip = false
              } else {
                let order = value_compare.compare_values(best, candidate, effective_collation)
                let better = if ap.is_max { order < 0 } else { order > 0 }
                if better {
                  best = candidate
                  skip = false
                } else {
                  skip = true
                }
              }
            },
          }
          if skip { reg_hit = true }
          state_now = aggregate.step(state_now, arg_operands)?
        } else if ap.order_by.len() > 0 {
          var keys: List[value.Value] = []
          for spec in ap.order_by {
            let key_value = evaluate_value(spec.expr, environment, functions, run_query)?
            keys += [key_value]
          }
          let _ = check_buffer_capacity(buffered, limits)?
          buffered += 1
          pending = pending + [BufferedRow(keys: keys, args: arg_values)]
        } else {
          state_now = aggregate.step(state_now, arg_operands)?
        }
      }
    }
    next_runners += [Runner(plan: ap, state: state_now, seen: seen, pending: pending, best: best, has_best: has_best)]
    index += 1
  }
  let has_needcoll = plan_has_needcoll(plan)
  var assign = false
  if has_needcoll {
    assign = !reg_hit
  } else {
    assign = first_row
  }
  var new_source = group_in.source_row
  if assign { new_source = source_row }
  let updated = GroupAccum(keys: group_in.keys, source_row: new_source, row_count: group_in.row_count + 1, reg_hit: reg_hit, runners: next_runners)
  Ok(StepResult(group: updated, buffered: buffered))
}

proc finalize_group(group: GroupAccum, plan: GroupPlan, limits: transaction.Limits) -> Result[GroupResult, failure.DbError] {
  var values: List[value.Value] = []
  var index = 0
  while index < group.runners.len() {
    let runner = group.runners[index]
    let ap = plan.aggregates[index]
    var state = runner.state
    if ap.order_by.len() > 0 and runner.pending.len() > 0 {
      var flat_rows: List[List[value.Value]] = []
      for item in runner.pending {
        var flat = item.keys
        for arg_value in item.args { flat += [arg_value] }
        flat_rows += [flat]
      }
      let sorted = order_rows_stable(flat_rows, ap.order_by)
      let key_count = ap.order_by.len()
      for flat in sorted {
        var operands: List[relation.Operand] = []
        var position = key_count
        while position < flat.len() {
          operands += [relation.Operand(value: flat[position], affinity: value.NoAffinity, collation: null, explicit: false)]
          position += 1
        }
        state = aggregate.step(state, operands)?
      }
    }
    let finished = aggregate.finish(state)?
    values += [finished]
    index += 1
  }
  Ok(GroupResult(source_row: group.source_row, keys: group.keys, values: values))
}

## Consumes source rows and yields one GroupResult per group. Group keys, FILTER, aggregate arguments and aggregate ORDER BY keys evaluate per source row; min/max bare columns follow SQLite's accumulator register rules, including DISTINCT duplicates and filtered min/max; groups and buffered aggregate rows fail with ResourceLimit beyond limits.sort_rows. A query without GROUP BY yields one group even for zero input rows, with a NULL accumulator row.
export stream groups(rows: Stream[List[value.Value]], plan: GroupPlan, shape: EnvShape, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Stream[GroupResult] {
  var group_list: List[GroupAccum] = []
  var buffered = 0
  let source_width = shape_width(shape)
  let use_first_row_flag = if plan.keys.len() > 0 { true } else { !plan_has_unfiltered_minmax(plan) }
  for row in rows {
    let split = split_row(shape, row)
    let environment = relation.Env(scopes: shape.scopes, rows: split, parameters: parameters, facts: facts, limits: limits)
    var key_values: List[value.Value] = []
    for key in plan.keys {
      match key.source {
        GroupKeyColumn(index) => { key_values += [row[index]] },
        GroupKeyExpr(expr) => {
          let item = evaluate_value(expr, environment, functions, run_query)?
          key_values += [item]
        },
      }
    }
    var found = -1
    if plan.keys.len() == 0 {
      if group_list.len() > 0 { found = 0 }
    } else {
      var group_index = 0
      while group_index < group_list.len() and found < 0 {
        if keys_equal(group_list[group_index].keys, key_values, plan.keys) { found = group_index }
        group_index += 1
      }
    }
    if found < 0 {
      let _ = check_group_capacity(group_list.len(), limits)?
      let started = start_runners(plan)?
      let fresh = GroupAccum(keys: key_values, source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)
      let stepped = step_group_row(fresh, row, environment, use_first_row_flag, plan, limits, functions, run_query, buffered)?
      group_list += [stepped.group]
      buffered = stepped.buffered
    } else {
      let current = group_list[found]
      let stepped = step_group_row(current, row, environment, use_first_row_flag, plan, limits, functions, run_query, buffered)?
      group_list = group_list[..found] + [stepped.group] + group_list[found+1..]
      buffered = stepped.buffered
    }
  }
  if group_list.len() == 0 and plan.keys.len() == 0 {
    let started = start_runners(plan)?
    group_list += [GroupAccum(keys: [], source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)]
  }
  for group in group_list {
    let finished = finalize_group(group, plan, limits)?
    yield finished
  }
}
