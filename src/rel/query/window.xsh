##! Window clause resolution, window call extraction and window pass plans for SELECT execution. Named windows resolve base inheritance with SQLite's override errors, inline and named references report no such window, and output and ORDER BY window calls are replaced with hidden parameter references before ordinary expression compilation. Pass plans carry evaluated partition keys, order keys, frame offsets and call expressions for the window operator.

use src.contracts.ast
use src.contracts.failure
use src.contracts.value
use src.rel.functions.aggregate
use src.rel.operators.sort
use src.rel.operators.window as window_ops
use src.rel.query.functions as function_dispatch
use src.rel.query.group as grouping

## One PARTITION BY expression and the collation used to compare its values.
export type PartitionPlan = {expr: ast.Expr, collation: value.Collation}

## One window ORDER BY expression with its collation, direction and NULL placement.
export type OrderPlan = {expr: ast.Expr, collation: value.Collation, direction: sort.Direction, nulls: sort.NullsOrder}

## One compiled window function call over a partition.
export type WindowCallPlan = {kind: window_ops.WindowKind, args: List[ast.Expr], collation: value.Collation, filter: ast.Expr?}

## One window pass: the partition, ordering, frame and the single call it computes.
export type WindowPassPlan = {partitions: List[PartitionPlan], orders: List[OrderPlan], frame: window_ops.Frame?, call: WindowCallPlan}

## One window call found in a SELECT output expression or ORDER BY term with its resolved OVER specification.
export type WindowCallDef = {call: ast.FunctionCall, spec: ast.WindowSpec}

## Output columns and ORDER BY terms with window calls replaced by hidden parameters, plus the extracted calls.
export type PreparedWindows = {columns: List[ast.OutputColumn], order_by: List[ast.OrderTerm], calls: List[WindowCallDef], output_calls: Int}

## A named window after base inheritance has been resolved.
export type ResolvedWindow = {name: Str, spec: ast.WindowSpec}

type ExtractState = {calls: List[WindowCallDef], next: Int}
type ExtractedExpr = {state: ExtractState, expr: ast.Expr}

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

pure empty_spec() -> ast.WindowSpec {
  ast.WindowSpec(base: null, partition_by: [], order_by: [], frame: null)
}

pure find_resolved(named: List[ResolvedWindow], name: Str) -> ResolvedWindow? {
  var found: ResolvedWindow? = null
  let target = ascii_fold(name)
  for item in named {
    if ascii_fold(item.name) == target {
      let chosen: ResolvedWindow? = item
      found = chosen
    }
  }
  found
}

pure override_error(clause: Str, base_name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"cannot override {clause} of window: {base_name}")
}

pure merge_spec(base: ast.WindowSpec, extension: ast.WindowSpec, base_name: Str) -> Result[ast.WindowSpec, failure.DbError] {
  if extension.partition_by.len() > 0 {
    return Err(override_error("PARTITION clause", base_name))
  }
  if extension.order_by.len() > 0 {
    if base.order_by.len() > 0 {
      return Err(override_error("ORDER BY clause", base_name))
    }
    if base.frame != null {
      return Err(override_error("frame specification", base_name))
    }
  }
  if extension.frame != null and base.frame != null {
    return Err(override_error("frame specification", base_name))
  }
  let order = if extension.order_by.len() > 0 { extension.order_by } else { base.order_by }
  let frame = if extension.frame != null { extension.frame } else { base.frame }
  Ok(ast.WindowSpec(base: null, partition_by: base.partition_by, order_by: order, frame: frame))
}

proc resolve_named_windows(windows: List[ast.NamedWindow]) -> Result[List[ResolvedWindow], failure.DbError] {
  var resolved: List[ResolvedWindow] = []
  for item in windows {
    let raw = item.spec
    let standalone = ast.WindowSpec(base: null, partition_by: raw.partition_by, order_by: raw.order_by, frame: raw.frame)
    var chosen_spec = standalone
    if raw.base != null {
      let base_name = raw.base ?? ""
      let found = find_resolved(resolved, base_name)
      if found != null {
        let base_window = found ?? ResolvedWindow(name: base_name, spec: empty_spec())
        chosen_spec = merge_spec(base_window.spec, raw, base_name)?
      }
    }
    let folded = ascii_fold(item.name)
    var kept: List[ResolvedWindow] = []
    for existing in resolved {
      if ascii_fold(existing.name) != folded {
        kept += [existing]
      }
    }
    kept += [ResolvedWindow(name: item.name, spec: chosen_spec)]
    resolved = kept
  }
  Ok(resolved)
}

proc resolve_ref(ref: ast.WindowRef, named: List[ResolvedWindow]) -> Result[ast.WindowSpec, failure.DbError] {
  match ref {
    ast.WindowName(name) => {
      let found = find_resolved(named, name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such window: " + name))
      }
      let chosen = found ?? ResolvedWindow(name: name, spec: empty_spec())
      Ok(chosen.spec)
    },
    ast.WindowInline(spec) => {
      if spec.base == null { return Ok(spec) }
      let base_name = spec.base ?? ""
      let found = find_resolved(named, base_name)
      if found == null {
        return Err(failure.DbError.Sql(message: "no such window: " + base_name))
      }
      let chosen = found ?? ResolvedWindow(name: base_name, spec: empty_spec())
      merge_spec(chosen.spec, spec, base_name)
    },
  }
}

proc extract_expr(state: ExtractState, expr: ast.Expr, named: List[ResolvedWindow], window_base: Int) -> Result[ExtractedExpr, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(ExtractedExpr(state: state, expr: expr)),
    ast.Boolean(_) => Ok(ExtractedExpr(state: state, expr: expr)),
    ast.Parameter(_) => Ok(ExtractedExpr(state: state, expr: expr)),
    ast.Column(_) => Ok(ExtractedExpr(state: state, expr: expr)),
    ast.Unary(op, inner) => {
      let got = extract_expr(state, inner, named, window_base)?
      Ok(ExtractedExpr(state: got.state, expr: ast.Unary(op, got.expr)))
    },
    ast.Binary(op, left, right) => {
      let left_got = extract_expr(state, left, named, window_base)?
      let right_got = extract_expr(left_got.state, right, named, window_base)?
      Ok(ExtractedExpr(state: right_got.state, expr: ast.Binary(op, left_got.expr, right_got.expr)))
    },
    ast.Pattern(test) => {
      let subject = extract_expr(state, test.subject, named, window_base)?
      let pattern = extract_expr(subject.state, test.pattern, named, window_base)?
      var escape_expr: ast.Expr? = null
      var current = pattern.state
      if test.escape != null {
        let got = extract_expr(current, test.escape ?? ast.Literal(value.SqlNull), named, window_base)?
        current = got.state
        escape_expr = got.expr
      }
      Ok(ExtractedExpr(state: current, expr: ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject.expr, pattern: pattern.expr, escape: escape_expr))))
    },
    ast.Between(range) => {
      let subject = extract_expr(state, range.subject, named, window_base)?
      let low = extract_expr(subject.state, range.low, named, window_base)?
      let high = extract_expr(low.state, range.high, named, window_base)?
      Ok(ExtractedExpr(state: high.state, expr: ast.Between(ast.RangeTest(negated: range.negated, subject: subject.expr, low: low.expr, high: high.expr))))
    },
    ast.In(test) => {
      let subject = extract_expr(state, test.subject, named, window_base)?
      match test.source {
        ast.InList(items) => {
          var current = subject.state
          var rebuilt: List[ast.Expr] = []
          for item in items {
            let got = extract_expr(current, item, named, window_base)?
            current = got.state
            rebuilt += [got.expr]
          }
          Ok(ExtractedExpr(state: current, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InList(rebuilt)))))
        },
        ast.InSelect(select) => Ok(ExtractedExpr(state: subject.state, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InSelect(select))))),
        ast.InTable(table) => Ok(ExtractedExpr(state: subject.state, expr: ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InTable(table))))),
      }
    },
    ast.Collate(inner, name) => {
      let got = extract_expr(state, inner, named, window_base)?
      Ok(ExtractedExpr(state: got.state, expr: ast.Collate(got.expr, name)))
    },
    ast.Cast(inner, name) => {
      let got = extract_expr(state, inner, named, window_base)?
      Ok(ExtractedExpr(state: got.state, expr: ast.Cast(got.expr, name)))
    },
    ast.Case(node) => {
      var current = state
      var subject_expr: ast.Expr? = null
      if node.subject != null {
        let got = extract_expr(current, node.subject ?? ast.Literal(value.SqlNull), named, window_base)?
        current = got.state
        subject_expr = got.expr
      }
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = extract_expr(current, arm.condition, named, window_base)?
        current = condition.state
        let result = extract_expr(current, arm.result, named, window_base)?
        current = result.state
        arms += [ast.CaseArm(condition: condition.expr, result: result.expr)]
      }
      var otherwise_expr: ast.Expr? = null
      if node.otherwise != null {
        let got = extract_expr(current, node.otherwise ?? ast.Literal(value.SqlNull), named, window_base)?
        current = got.state
        otherwise_expr = got.expr
      }
      Ok(ExtractedExpr(state: current, expr: ast.Case(ast.CaseExpr(subject: subject_expr, arms: arms, otherwise: otherwise_expr))))
    },
    ast.Function(call) => {
      if call.over != null {
        let ref = call.over ?? ast.WindowName("")
        let spec = resolve_ref(ref, named)?
        let index = state.next
        let next_state = ExtractState(calls: state.calls + [WindowCallDef(call: call, spec: spec)], next: index + 1)
        return Ok(ExtractedExpr(state: next_state, expr: ast.Parameter(window_base + index)))
      }
      let classification = function_dispatch.classify_call(call.name, call.args.len())
      let is_aggregate = match classification {
        function_dispatch.CallAggregate => true,
        else => false,
      }
      if is_aggregate {
        return Ok(ExtractedExpr(state: state, expr: expr))
      }
      var current = state
      var args: List[ast.Expr] = []
      for arg in call.args {
        let got = extract_expr(current, arg, named, window_base)?
        current = got.state
        args += [got.expr]
      }
      var order_by: List[ast.OrderTerm] = []
      for term in call.order_by {
        let got = extract_expr(current, term.expr, named, window_base)?
        current = got.state
        order_by += [ast.OrderTerm(expr: got.expr, descending: term.descending, nulls_first: term.nulls_first)]
      }
      var filter_expr: ast.Expr? = null
      if call.filter != null {
        let got = extract_expr(current, call.filter ?? ast.Literal(value.SqlNull), named, window_base)?
        current = got.state
        filter_expr = got.expr
      }
      let rebuilt = ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: filter_expr, over: call.over))
      Ok(ExtractedExpr(state: current, expr: rebuilt))
    },
    ast.Exists(select) => Ok(ExtractedExpr(state: state, expr: ast.Exists(select))),
    ast.Scalar(select) => Ok(ExtractedExpr(state: state, expr: ast.Scalar(select))),
    ast.RowValue(items) => {
      var current = state
      var rebuilt: List[ast.Expr] = []
      for item in items {
        let got = extract_expr(current, item, named, window_base)?
        current = got.state
        rebuilt += [got.expr]
      }
      Ok(ExtractedExpr(state: current, expr: ast.RowValue(rebuilt)))
    },
    ast.Raise(action, payload) => {
      if payload == null {
        return Ok(ExtractedExpr(state: state, expr: ast.Raise(action, null)))
      }
      let got = extract_expr(state, payload ?? ast.Literal(value.SqlNull), named, window_base)?
      let rebuilt_payload: ast.Expr? = got.expr
      Ok(ExtractedExpr(state: got.state, expr: ast.Raise(action, rebuilt_payload)))
    },
  }
}

## Resolves the WINDOW clause and replaces window calls in output columns and ORDER BY terms with hidden parameters starting at window_base, returning the extracted calls in parameter order.
export proc prepare_select(windows: List[ast.NamedWindow], columns: List[ast.OutputColumn], order_by: List[ast.OrderTerm], window_base: Int) -> Result[PreparedWindows, failure.DbError] {
  let named = resolve_named_windows(windows)?
  var state = ExtractState(calls: [], next: 0)
  var new_columns: List[ast.OutputColumn] = []
  for column in columns {
    match column {
      ast.AllColumns => new_columns += [column],
      ast.TableColumns(_) => new_columns += [column],
      ast.Output(out) => {
        let got = extract_expr(state, out.expr, named, window_base)?
        state = got.state
        new_columns += [ast.Output(ast.OutputExpr(expr: got.expr, alias: out.alias, source_text: out.source_text))]
      },
    }
  }
  let output_calls = state.calls.len()
  var new_order: List[ast.OrderTerm] = []
  for term in order_by {
    let got = extract_expr(state, term.expr, named, window_base)?
    state = got.state
    new_order += [ast.OrderTerm(expr: got.expr, descending: term.descending, nulls_first: term.nulls_first)]
  }
  Ok(PreparedWindows(columns: new_columns, order_by: new_order, calls: state.calls, output_calls: output_calls))
}

pure wrong_arguments(name: Str) -> failure.DbError {
  failure.DbError.Sql(message: f"wrong number of arguments to function {name}()")
}

pure window_arity(lower: Str, name: Str, argc: Int) -> Result[Unit, failure.DbError] {
  var ok = false
  if lower == "row_number" or lower == "rank" or lower == "dense_rank" or lower == "percent_rank" or lower == "cume_dist" {
    ok = argc == 0
  } else if lower == "ntile" {
    ok = argc == 1
  } else if lower == "lag" or lower == "lead" {
    ok = argc >= 1 and argc <= 3
  } else if lower == "first_value" or lower == "last_value" {
    ok = argc == 1
  } else if lower == "nth_value" {
    ok = argc == 2
  }
  if ok { Ok(()) } else { Err(wrong_arguments(name)) }
}

## Classifies and validates one window call's function name, arity, DISTINCT, ORDER BY and FILTER rules with SQLite's messages.
export pure call_kind(call: ast.FunctionCall) -> Result[window_ops.WindowKind, failure.DbError] {
  if call.distinct {
    return Err(failure.DbError.Sql(message: "DISTINCT is not supported for window functions"))
  }
  if call.order_by.len() > 0 {
    return Err(failure.DbError.Sql(message: f"ORDER BY may not be used with non-aggregate {call.name}()"))
  }
  let lower = ascii_fold(call.name)
  let builtin = function_dispatch.window_kind(call.name)
  if builtin != null {
    let _ = window_arity(lower, call.name, call.args.len())?
    let kind = builtin ?? window_ops.RowNumber
    match kind {
      window_ops.Aggregate(_) => (),
      else => if call.filter != null {
        return Err(failure.DbError.Sql(message: "FILTER clause may only be used with aggregate window functions"))
      },
    }
    return Ok(kind)
  }
  if function_dispatch.aggregate_kind_name(call.name) {
    match aggregate.start(call.name, call.args.len()) {
      Err(error_value) => return Err(error_value),
      Ok(state) => {
        if state == null {
          if lower == "min" or lower == "max" {
            return Err(failure.DbError.Sql(message: f"{lower}() may not be used as a window function"))
          }
          return Err(failure.DbError.Sql(message: f"{call.name}() may not be used as a window function"))
        }
      },
    }
    return Ok(window_ops.Aggregate(call.name))
  }
  let classification = function_dispatch.classify_call(call.name, call.args.len())
  match classification {
    function_dispatch.CallJson => {
      let _ = function_dispatch.check_json_call(call.name, call.args.len())?
      Err(failure.DbError.Sql(message: f"{call.name}() may not be used as a window function"))
    },
    function_dispatch.CallUnknown => Err(failure.DbError.Sql(message: "no such function: " + call.name)),
    else => Err(failure.DbError.Sql(message: f"{call.name}() may not be used as a window function")),
  }
}

## The first hidden window parameter index in expr relative to window_base, or null.
export pure first_window_parameter(expr: ast.Expr, window_base: Int) -> Int? {
  match expr {
    ast.Parameter(index) => {
      if index >= window_base {
        let out: Int? = index - window_base
        return out
      }
      null
    },
    ast.Unary(_, inner) => first_window_parameter(inner, window_base),
    ast.Binary(_, left, right) => {
      let left_index = first_window_parameter(left, window_base)
      if left_index != null { return left_index }
      first_window_parameter(right, window_base)
    },
    ast.Pattern(test) => {
      let subject = first_window_parameter(test.subject, window_base)
      if subject != null { return subject }
      let pattern = first_window_parameter(test.pattern, window_base)
      if pattern != null { return pattern }
      if test.escape != null { return first_window_parameter(test.escape ?? ast.Literal(value.SqlNull), window_base) }
      null
    },
    ast.Between(range) => {
      let subject = first_window_parameter(range.subject, window_base)
      if subject != null { return subject }
      let low = first_window_parameter(range.low, window_base)
      if low != null { return low }
      first_window_parameter(range.high, window_base)
    },
    ast.In(test) => {
      let subject = first_window_parameter(test.subject, window_base)
      if subject != null { return subject }
      match test.source {
        ast.InList(items) => {
          for item in items {
            let found = first_window_parameter(item, window_base)
            if found != null { return found }
          }
          null
        },
        else => null,
      }
    },
    ast.Collate(inner, _) => first_window_parameter(inner, window_base),
    ast.Cast(inner, _) => first_window_parameter(inner, window_base),
    ast.Case(node) => {
      if node.subject != null {
        let subject = first_window_parameter(node.subject ?? ast.Literal(value.SqlNull), window_base)
        if subject != null { return subject }
      }
      for arm in node.arms {
        let condition = first_window_parameter(arm.condition, window_base)
        if condition != null { return condition }
        let result = first_window_parameter(arm.result, window_base)
        if result != null { return result }
      }
      if node.otherwise != null { return first_window_parameter(node.otherwise ?? ast.Literal(value.SqlNull), window_base) }
      null
    },
    ast.Function(call) => {
      for arg in call.args {
        let found = first_window_parameter(arg, window_base)
        if found != null { return found }
      }
      for term in call.order_by {
        let found = first_window_parameter(term.expr, window_base)
        if found != null { return found }
      }
      if call.filter != null { return first_window_parameter(call.filter ?? ast.Literal(value.SqlNull), window_base) }
      null
    },
    ast.RowValue(items) => {
      for item in items {
        let found = first_window_parameter(item, window_base)
        if found != null { return found }
      }
      null
    },
    ast.Raise(_, payload) => {
      if payload != null { return first_window_parameter(payload ?? ast.Literal(value.SqlNull), window_base) }
      null
    },
    else => null,
  }
}

## Whether a pass carries an aggregate call in its arguments, filter, partition or ordering expressions.
export pure pass_has_aggregate(pass: WindowPassPlan) -> Bool {
  for arg in pass.call.args {
    if grouping.expr_has_aggregate(arg) { return true }
  }
  if pass.call.filter != null {
    if grouping.expr_has_aggregate(pass.call.filter ?? ast.Literal(value.SqlNull)) { return true }
  }
  for item in pass.partitions {
    if grouping.expr_has_aggregate(item.expr) { return true }
  }
  for item in pass.orders {
    if grouping.expr_has_aggregate(item.expr) { return true }
  }
  false
}

## The name of the first aggregate inside a pass, or null.
export pure pass_first_aggregate(pass: WindowPassPlan) -> Str? {
  for arg in pass.call.args {
    let found = grouping.first_aggregate_name(arg)
    if found != null { return found }
  }
  if pass.call.filter != null {
    let found = grouping.first_aggregate_name(pass.call.filter ?? ast.Literal(value.SqlNull))
    if found != null { return found }
  }
  for item in pass.partitions {
    let found = grouping.first_aggregate_name(item.expr)
    if found != null { return found }
  }
  for item in pass.orders {
    let found = grouping.first_aggregate_name(item.expr)
    if found != null { return found }
  }
  null
}

## Appends the distinct aggregate calls inside a pass to specs.
export pure collect_pass_aggregates(pass: WindowPassPlan, specs_in: List[ast.FunctionCall]) -> List[ast.FunctionCall] {
  var specs = specs_in
  for arg in pass.call.args {
    specs = grouping.collect_aggregates(arg, specs)
  }
  if pass.call.filter != null {
    specs = grouping.collect_aggregates(pass.call.filter ?? ast.Literal(value.SqlNull), specs)
  }
  for item in pass.partitions {
    specs = grouping.collect_aggregates(item.expr, specs)
  }
  for item in pass.orders {
    specs = grouping.collect_aggregates(item.expr, specs)
  }
  specs
}

## Replaces aggregate calls inside a pass with hidden parameters starting at base.
export pure rewrite_pass_aggregates(pass: WindowPassPlan, specs: List[ast.FunctionCall], base: Int) -> WindowPassPlan {
  var args: List[ast.Expr] = []
  for arg in pass.call.args {
    args += [grouping.rewrite_aggregates(arg, specs, base)]
  }
  var filter: ast.Expr? = null
  if pass.call.filter != null {
    let rewritten = grouping.rewrite_aggregates(pass.call.filter ?? ast.Literal(value.SqlNull), specs, base)
    let chosen: ast.Expr? = rewritten
    filter = chosen
  }
  var partitions: List[PartitionPlan] = []
  for item in pass.partitions {
    partitions += [PartitionPlan(expr: grouping.rewrite_aggregates(item.expr, specs, base), collation: item.collation)]
  }
  var orders: List[OrderPlan] = []
  for item in pass.orders {
    orders += [OrderPlan(expr: grouping.rewrite_aggregates(item.expr, specs, base), collation: item.collation, direction: item.direction, nulls: item.nulls)]
  }
  let call = WindowCallPlan(kind: pass.call.kind, args: args, collation: pass.call.collation, filter: filter)
  WindowPassPlan(partitions: partitions, orders: orders, frame: pass.frame, call: call)
}

## Maps a parsed frame unit to the window operator's frame unit.
export pure frame_unit(unit: ast.FrameUnit) -> window_ops.FrameUnit {
  match unit {
    ast.Rows => window_ops.Rows,
    ast.Range => window_ops.Range,
    ast.Groups => window_ops.Groups,
  }
}

## Maps a parsed frame exclusion to the window operator's exclusion.
export pure frame_exclude(exclude: ast.FrameExclude) -> window_ops.FrameExclude {
  match exclude {
    ast.ExcludeNoOthers => window_ops.ExcludeNoOthers,
    ast.ExcludeCurrentRow => window_ops.ExcludeCurrentRow,
    ast.ExcludeGroup => window_ops.ExcludeGroup,
    ast.ExcludeTies => window_ops.ExcludeTies,
  }
}
