##! Common table expression scoping and recursive body analysis for the query compiler. A scope keeps the WITH clause's tables unevaluated and records the lexical outer scopes of the query that owns them, so references resolve innermost first and forward references work. Recursive analysis classifies a CTE body as ordinary or as initial terms followed by recursive terms separated by UNION or UNION ALL, and reports SQLite's circular and multiple reference errors.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.value

## A WITH clause's tables with the enclosing CTE scope and the lexical outer query scopes.
export type CteScope = {tables: List[ast.Cte], recursive: Bool, outer: CteScopeRef, outer_scopes: List[relation.Scope], depth: Int}

## An optional enclosing CTE scope.
export enum CteScopeRef { CteScopeMissing, CteScopePresent(CteScope) }

## A resolved CTE name together with the scope that declares it.
export type CteMatch = {cte: ast.Cte, scope: CteScope}

## How a CTE body is executed.
export enum RecursiveShapeKind { ShapeOrdinary, ShapeRecursive }

## A classified CTE body: ordinary queries use no self reference, recursive ones split into initial and recursive terms.
export type RecursiveShape = {kind: RecursiveShapeKind, initial: List[ast.SelectBody], recursive: List[ast.SelectBody], distinct: Bool}

type BodyShape = {bodies: List[ast.SelectBody], ops: List[ast.CompoundOp]}
type RefCount = {direct: Int, nested: Int}

pure ascii_fold(text: Str) -> Str {
  bytes.from_text(text).lower().utf8() ?? text
}

pure ident_eq(left: Str, right: Str) -> Bool {
  let length = left.byte_len()
  if length != right.byte_len() { return false }
  var index = 0
  while index < length {
    var a = left.byte_at(index) ?? 0
    var b = right.byte_at(index) ?? 0
    if a >= 65 and a <= 90 { a += 32 }
    if b >= 65 and b <= 90 { b += 32 }
    if a != b { return false }
    index += 1
  }
  true
}

## Rejects a WITH clause that defines the same table name twice.
export pure check_duplicate_names(tables: List[ast.Cte]) -> Result[Unit, failure.DbError] {
  var seen: List[Str] = []
  for table in tables {
    let folded = ascii_fold(table.name)
    for existing in seen {
      if existing == folded {
        return Err(failure.DbError.Sql(message: "duplicate WITH table name: " + table.name))
      }
    }
    seen += [folded]
  }
  Ok(())
}

## Finds the innermost CTE definition with the given name.
export pure find_cte(scope: CteScopeRef, name: Str) -> CteMatch? {
  match scope {
    CteScopeMissing => null,
    CteScopePresent(current) => {
      for table in current.tables {
        if ident_eq(table.name, name) {
          let found: CteMatch? = CteMatch(cte: table, scope: current)
          return found
        }
      }
      find_cte(current.outer, name)
    },
  }
}

pure zero_refs() -> RefCount {
  RefCount(direct: 0, nested: 0)
}

pure add_refs(left: RefCount, right: RefCount) -> RefCount {
  RefCount(direct: left.direct + right.direct, nested: left.nested + right.nested)
}

pure nested_refs(count: RefCount) -> RefCount {
  RefCount(direct: 0, nested: count.direct + count.nested)
}

pure table_ref(table: ast.TableName, folded_name: Str) -> RefCount {
  if table.schema != null { return zero_refs() }
  if ascii_fold(table.name) == folded_name {
    return RefCount(direct: 1, nested: 0)
  }
  zero_refs()
}

pure list_expr_refs(items: List[ast.Expr], folded_name: Str) -> RefCount {
  var total = zero_refs()
  for item in items {
    total = add_refs(total, expr_refs(item, folded_name))
  }
  total
}

pure order_expr_refs(terms: List[ast.OrderTerm], folded_name: Str) -> RefCount {
  var total = zero_refs()
  for term in terms {
    total = add_refs(total, expr_refs(term.expr, folded_name))
  }
  total
}

pure frame_refs(frame: ast.Frame?, folded_name: Str) -> RefCount {
  if frame == null { return zero_refs() }
  let actual = frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
  var total = zero_refs()
  match actual.start {
    ast.Preceding(expr) => { total = add_refs(total, expr_refs(expr, folded_name)) },
    ast.Following(expr) => { total = add_refs(total, expr_refs(expr, folded_name)) },
    else => {},
  }
  match actual.end {
    ast.Preceding(expr) => { total = add_refs(total, expr_refs(expr, folded_name)) },
    ast.Following(expr) => { total = add_refs(total, expr_refs(expr, folded_name)) },
    else => {},
  }
  total
}

pure window_spec_refs(spec: ast.WindowSpec, folded_name: Str) -> RefCount {
  var total = list_expr_refs(spec.partition_by, folded_name)
  total = add_refs(total, order_expr_refs(spec.order_by, folded_name))
  add_refs(total, frame_refs(spec.frame, folded_name))
}

pure window_ref_refs(window: ast.WindowRef?, folded_name: Str) -> RefCount {
  if window == null { return zero_refs() }
  let actual = window ?? ast.WindowName("")
  match actual {
    ast.WindowName(_) => zero_refs(),
    ast.WindowInline(spec) => window_spec_refs(spec, folded_name),
  }
}

pure expr_refs(expr: ast.Expr, folded_name: Str) -> RefCount {
  match expr {
    ast.Literal(_) => zero_refs(),
    ast.Boolean(_) => zero_refs(),
    ast.Parameter(_) => zero_refs(),
    ast.Column(_) => zero_refs(),
    ast.Unary(_, inner) => expr_refs(inner, folded_name),
    ast.Binary(_, left, right) => add_refs(expr_refs(left, folded_name), expr_refs(right, folded_name)),
    ast.Pattern(test) => {
      var total = add_refs(expr_refs(test.subject, folded_name), expr_refs(test.pattern, folded_name))
      if test.escape != null {
        total = add_refs(total, expr_refs(test.escape ?? ast.Literal(value.SqlNull), folded_name))
      }
      total
    },
    ast.Between(range) => {
      var total = add_refs(expr_refs(range.subject, folded_name), expr_refs(range.low, folded_name))
      add_refs(total, expr_refs(range.high, folded_name))
    },
    ast.In(test) => {
      var total = expr_refs(test.subject, folded_name)
      match test.source {
        ast.InList(items) => { total = add_refs(total, list_expr_refs(items, folded_name)) },
        ast.InSelect(select) => { total = add_refs(total, nested_refs(select_refs(select, folded_name))) },
        ast.InTable(table) => {
          if table.schema == null and ascii_fold(table.name) == folded_name {
            total = add_refs(total, RefCount(direct: 0, nested: 1))
          }
        },
      }
      total
    },
    ast.Collate(inner, _) => expr_refs(inner, folded_name),
    ast.Cast(inner, _) => expr_refs(inner, folded_name),
    ast.Case(node) => {
      var total = zero_refs()
      if node.subject != null {
        total = add_refs(total, expr_refs(node.subject ?? ast.Literal(value.SqlNull), folded_name))
      }
      for arm in node.arms {
        total = add_refs(total, expr_refs(arm.condition, folded_name))
        total = add_refs(total, expr_refs(arm.result, folded_name))
      }
      if node.otherwise != null {
        total = add_refs(total, expr_refs(node.otherwise ?? ast.Literal(value.SqlNull), folded_name))
      }
      total
    },
    ast.Function(call) => {
      var total = list_expr_refs(call.args, folded_name)
      total = add_refs(total, order_expr_refs(call.order_by, folded_name))
      if call.filter != null {
        total = add_refs(total, expr_refs(call.filter ?? ast.Literal(value.SqlNull), folded_name))
      }
      add_refs(total, window_ref_refs(call.over, folded_name))
    },
    ast.Exists(select) => nested_refs(select_refs(select, folded_name)),
    ast.Scalar(select) => nested_refs(select_refs(select, folded_name)),
    ast.RowValue(items) => list_expr_refs(items, folded_name),
    ast.Raise(_, payload) => {
      if payload == null { zero_refs() } else { expr_refs(payload ?? ast.Literal(value.SqlNull), folded_name) }
    },
  }
}

pure source_refs(source: ast.Source, folded_name: Str) -> RefCount {
  match source {
    ast.FromTable(ts) => table_ref(ts.table, folded_name),
    ast.FromSelect(ss) => nested_refs(select_refs(ss.select, folded_name)),
    ast.FromFunction(fs) => nested_refs(list_expr_refs(fs.args, folded_name)),
    ast.FromJoin(join) => {
      var total = add_refs(source_refs(join.left, folded_name), source_refs(join.right, folded_name))
      if join.on != null {
        total = add_refs(total, nested_refs(expr_refs(join.on ?? ast.Literal(value.SqlNull), folded_name)))
      }
      total
    },
  }
}

pure core_refs(core: ast.SelectCore, folded_name: Str) -> RefCount {
  var total = zero_refs()
  if core.source != null {
    total = add_refs(total, source_refs(core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)), folded_name))
  }
  for column in core.columns {
    match column {
      ast.Output(item) => { total = add_refs(total, nested_refs(expr_refs(item.expr, folded_name))) },
      else => {},
    }
  }
  if core.filter != null {
    total = add_refs(total, nested_refs(expr_refs(core.filter ?? ast.Literal(value.SqlNull), folded_name)))
  }
  total = add_refs(total, nested_refs(list_expr_refs(core.group_by, folded_name)))
  if core.having != null {
    total = add_refs(total, nested_refs(expr_refs(core.having ?? ast.Literal(value.SqlNull), folded_name)))
  }
  for named in core.windows {
    total = add_refs(total, nested_refs(window_spec_refs(named.spec, folded_name)))
  }
  total
}

pure body_refs(body: ast.SelectBody, folded_name: Str) -> RefCount {
  match body {
    ast.Core(core) => core_refs(core, folded_name),
    ast.Values(rows) => {
      var total = zero_refs()
      for row in rows {
        total = add_refs(total, nested_refs(list_expr_refs(row, folded_name)))
      }
      total
    },
    ast.Compound(_, left, right) => add_refs(body_refs(left, folded_name), body_refs(right, folded_name)),
  }
}

pure select_refs(select: ast.Select, folded_name: Str) -> RefCount {
  var total = body_refs(select.body, folded_name)
  total = add_refs(total, nested_refs(order_expr_refs(select.order_by, folded_name)))
  if select.limit != null {
    total = add_refs(total, nested_refs(expr_refs(select.limit ?? ast.Literal(value.SqlNull), folded_name)))
  }
  if select.offset != null {
    total = add_refs(total, nested_refs(expr_refs(select.offset ?? ast.Literal(value.SqlNull), folded_name)))
  }
  if select.with_clause != null {
    let clause = select.with_clause ?? ast.WithClause(recursive: false, tables: [])
    for table in clause.tables {
      match table.body {
        ast.CteSelect(inner) => { total = add_refs(total, nested_refs(select_refs(inner, folded_name))) },
      }
    }
  }
  total
}

pure flatten_body(body: ast.SelectBody) -> BodyShape {
  match body {
    ast.Compound(op, left, right) => {
      let left_shape = flatten_body(left)
      let right_shape = flatten_body(right)
      BodyShape(bodies: left_shape.bodies + right_shape.bodies, ops: left_shape.ops + [op] + right_shape.ops)
    },
    else => BodyShape(bodies: [body], ops: []),
  }
}

## Classifies a CTE body and validates recursive references against SQLite's rules.
export pure analyze_body(cte_name: Str, body: ast.SelectBody, recursive_allowed: Bool) -> Result[RecursiveShape, failure.DbError] {
  let shape = flatten_body(body)
  let folded_name = ascii_fold(cte_name)
  var first_reference = -1
  var index = 0
  while index < shape.bodies.len() {
    let counts = body_refs(shape.bodies[index], folded_name)
    if counts.direct + counts.nested > 0 and first_reference < 0 {
      first_reference = index
    }
    index += 1
  }
  if first_reference < 0 {
    return Ok(RecursiveShape(kind: ShapeOrdinary, initial: [], recursive: [], distinct: false))
  }
  if !recursive_allowed {
    return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
  }
  if shape.bodies.len() < 2 or first_reference == 0 {
    return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
  }
  if shape.ops.len() != shape.bodies.len() - 1 {
    return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
  }
  let first_op = shape.ops[0]
  let op_ok = match first_op {
    ast.UnionAll => true,
    ast.UnionDistinct => true,
    else => false,
  }
  if !op_ok {
    return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
  }
  for op in shape.ops {
    let same = match op {
      ast.UnionAll => match first_op { ast.UnionAll => true, else => false },
      ast.UnionDistinct => match first_op { ast.UnionDistinct => true, else => false },
      else => false,
    }
    if !same {
      return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
    }
  }
  var recursive_index = first_reference
  while recursive_index < shape.bodies.len() {
    let counts = body_refs(shape.bodies[recursive_index], folded_name)
    if counts.direct + counts.nested == 0 {
      return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
    }
    if counts.direct > 1 {
      return Err(failure.DbError.Sql(message: "multiple references to recursive table: " + cte_name))
    }
    if counts.direct == 0 {
      return Err(failure.DbError.Sql(message: "circular reference: " + cte_name))
    }
    if counts.nested > 0 {
      return Err(failure.DbError.Sql(message: "multiple recursive references: " + cte_name))
    }
    recursive_index += 1
  }
  let distinct = match first_op {
    ast.UnionDistinct => true,
    else => false,
  }
  Ok(RecursiveShape(kind: ShapeRecursive, initial: shape.bodies[..first_reference], recursive: shape.bodies[first_reference..], distinct: distinct))
}
