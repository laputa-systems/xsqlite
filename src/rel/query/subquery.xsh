##! Subquery marker encoding and expression metadata helpers shared by the query compiler and evaluator. A compiled expression refers to its subquery plans through marker function calls that the evaluator intercepts before expression evaluation.

use src.contracts.ast
use src.contracts.failure
use src.contracts.value

## A field evaluated from an expression with its SQLite affinity, collation and JSON subtype metadata.
export type QField = {value: value.Value, affinity: value.Affinity, collation: Str?, explicit: Bool, json: Bool}

## An evaluated expression, single when it is a scalar and multi-field when it is a row value.
export type QEval = {single: Bool, fields: List[QField]}

const MARK_SCALAR = "__xsqlite_subquery_scalar__"
const MARK_EXISTS = "__xsqlite_subquery_exists__"
const MARK_IN = "__xsqlite_subquery_in__"

## A decoded scalar subquery marker.
export type ScalarMarker = {index: Int, affinity: value.Affinity, width: Int}

## A decoded IN subquery marker.
export type InMarker = {subject: ast.Expr, index: Int, negated: Bool, collation: Str?}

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

pure affinity_name(kind: value.Affinity) -> Str {
  match kind {
    value.NoAffinity => "none"
    value.BlobAffinity => "blob"
    value.TextAffinity => "text"
    value.NumericAffinity => "numeric"
    value.IntegerAffinity => "integer"
    value.RealAffinity => "real"
  }
}

pure parse_affinity(name: Str) -> value.Affinity {
  let folded = ascii_fold(name)
  if folded == "blob" { value.BlobAffinity } else if folded == "text" { value.TextAffinity } else if folded == "numeric" { value.NumericAffinity } else if folded == "integer" { value.IntegerAffinity } else if folded == "real" { value.RealAffinity } else { value.NoAffinity }
}

## The SQL spelling of a collation sequence.
export pure collation_name(kind: value.Collation) -> Str {
  match kind {
    value.Binary => "BINARY"
    value.NoCase => "NOCASE"
    value.RTrim => "RTRIM"
  }
}

## Parses a collation sequence name by ASCII case-insensitive match.
export pure parse_collation(name: Str) -> Result[value.Collation, failure.DbError] {
  let folded = ascii_fold(name)
  if folded == "binary" { Ok(value.Binary) } else if folded == "nocase" { Ok(value.NoCase) } else if folded == "rtrim" { Ok(value.RTrim) } else { Err(failure.DbError.Sql(message: "no such collation sequence: " + name)) }
}

pure literal_int(expr: ast.Expr) -> Int? {
  match expr {
    ast.Literal(value.SqlInt(integer)) => {
      let out: Int? = integer
      out
    },
    else => null,
  }
}

pure literal_text(expr: ast.Expr) -> Str? {
  match expr {
    ast.Literal(value.SqlText(data)) => {
      let out: Str? = data.utf8() ?? ""
      out
    },
    else => null,
  }
}

pure literal_bool(expr: ast.Expr) -> Bool? {
  match expr {
    ast.Boolean(flag) => {
      let out: Bool? = flag
      out
    },
    else => null,
  }
}

pure marker_call(name: Str, args: List[ast.Expr]) -> ast.Expr {
  ast.Function(ast.FunctionCall(name: name, distinct: false, star: false, args: args, order_by: [], filter: null, over: null))
}

## Builds a scalar subquery marker carrying its plan index, result affinity and column count.
export pure make_scalar_marker(index: Int, affinity: value.Affinity, width: Int) -> ast.Expr {
  let args: List[ast.Expr] = [
    ast.Literal(value.SqlInt(index)),
    ast.Literal(value.SqlText(bytes.from_text(affinity_name(affinity)))),
    ast.Literal(value.SqlInt(width)),
  ]
  marker_call(MARK_SCALAR, args)
}

## Builds an EXISTS subquery marker carrying its plan index.
export pure make_exists_marker(index: Int) -> ast.Expr {
  let args: List[ast.Expr] = [ast.Literal(value.SqlInt(index))]
  marker_call(MARK_EXISTS, args)
}

## Builds an IN subquery marker carrying the subject expression, plan index, negation and result collation.
export pure make_in_marker(subject: ast.Expr, index: Int, negated: Bool, collation: Str?) -> ast.Expr {
  let name = collation ?? ""
  let args: List[ast.Expr] = [
    subject,
    ast.Literal(value.SqlInt(index)),
    ast.Boolean(negated),
    ast.Literal(value.SqlText(bytes.from_text(name))),
  ]
  marker_call(MARK_IN, args)
}

## Decodes a scalar subquery marker, or null for any other expression.
export pure scalar_marker(expr: ast.Expr) -> ScalarMarker? {
  match expr {
    ast.Function(call) => {
      if call.name != MARK_SCALAR { return null }
      if call.distinct or call.star or call.args.len() != 3 or call.order_by.len() != 0 or call.filter != null or call.over != null { return null }
      let index = literal_int(call.args[0])
      let affinity_text = literal_text(call.args[1])
      let width = literal_int(call.args[2])
      if index == null or affinity_text == null or width == null { return null }
      let out: ScalarMarker? = ScalarMarker(index: index ?? 0, affinity: parse_affinity(affinity_text ?? ""), width: width ?? 0)
      out
    },
    else => null,
  }
}

## Whether the expression is an EXISTS subquery marker, returning its plan index.
export pure exists_marker(expr: ast.Expr) -> Int? {
  match expr {
    ast.Function(call) => {
      if call.name != MARK_EXISTS { return null }
      if call.distinct or call.star or call.args.len() != 1 or call.order_by.len() != 0 or call.filter != null or call.over != null { return null }
      literal_int(call.args[0])
    },
    else => null,
  }
}

## Decodes an IN subquery marker, or null for any other expression.
export pure in_marker(expr: ast.Expr) -> InMarker? {
  match expr {
    ast.Function(call) => {
      if call.name != MARK_IN { return null }
      if call.distinct or call.star or call.args.len() != 4 or call.order_by.len() != 0 or call.filter != null or call.over != null { return null }
      let index = literal_int(call.args[1])
      let negated = literal_bool(call.args[2])
      let collation_text = literal_text(call.args[3])
      if index == null or negated == null or collation_text == null { return null }
      let spelling = collation_text ?? ""
      let collation: Str? = if spelling == "" { null } else { spelling }
      let out: InMarker? = InMarker(subject: call.args[0], index: index ?? 0, negated: negated ?? false, collation: collation)
      out
    },
    else => null,
  }
}

## Whether an expression is one of the compiled subquery markers.
export pure is_marker(expr: ast.Expr) -> Bool {
  match expr {
    ast.Function(call) => call.name == MARK_SCALAR or call.name == MARK_EXISTS or call.name == MARK_IN,
    else => false,
  }
}

## The collation name an expression passes outward syntactically, or null when it has none. Markers report the metadata encoded at compile time rather than scanning literal arguments.
export pure syntactic_collation(expr: ast.Expr) -> Str? {
  match expr {
    ast.Collate(_, name) => name,
    ast.Cast(inner, _) => syntactic_collation(inner),
    ast.Unary(_, inner) => syntactic_collation(inner),
    ast.Binary(_, left, right) => {
      let left_name = syntactic_collation(left)
      if left_name != null { return left_name }
      syntactic_collation(right)
    },
    ast.Pattern(test) => {
      let first = syntactic_collation(test.pattern)
      if first != null { return first }
      let second = syntactic_collation(test.subject)
      if second != null { return second }
      if test.escape != null { return syntactic_collation(test.escape ?? ast.Literal(value.SqlNull)) }
      null
    },
    ast.Between(range) => {
      let first = syntactic_collation(range.subject)
      if first != null { return first }
      let second = syntactic_collation(range.low)
      if second != null { return second }
      syntactic_collation(range.high)
    },
    ast.In(test) => {
      let subject_name = syntactic_collation(test.subject)
      if subject_name != null { return subject_name }
      match test.source {
        ast.InList(items) => first_explicit(items),
        else => null,
      }
    },
    ast.Case(node) => {
      if node.subject != null {
        let subject_name = syntactic_collation(node.subject ?? ast.Literal(value.SqlNull))
        if subject_name != null { return subject_name }
      }
      for arm in node.arms {
        let condition_name = syntactic_collation(arm.condition)
        if condition_name != null { return condition_name }
        let result_name = syntactic_collation(arm.result)
        if result_name != null { return result_name }
      }
      if node.otherwise != null { return syntactic_collation(node.otherwise ?? ast.Literal(value.SqlNull)) }
      null
    },
    ast.Function(call) => {
      if call.name == MARK_IN {
        let marker = in_marker(expr)
        if marker == null { return null }
        return (marker ?? InMarker(subject: ast.Literal(value.SqlNull), index: 0, negated: false, collation: null)).collation
      }
      if call.name == MARK_SCALAR or call.name == MARK_EXISTS { return null }
      first_explicit(call.args)
    },
    else => null,
  }
}

## The first syntactic collation name among a list of expressions, or null.
export pure first_explicit(exprs: List[ast.Expr]) -> Str? {
  var index = 0
  while index < exprs.len() {
    let name = syntactic_collation(exprs[index])
    if name != null { return name }
    index += 1
  }
  null
}

## A literal Boolean operand for IS TRUE and IS NOT FALSE tests.
export pure truth_literal(expr: ast.Expr) -> Bool? {
  match expr {
    ast.Boolean(flag) => {
      let out: Bool? = flag
      out
    },
    ast.Collate(inner, _) => truth_literal(inner),
    else => null,
  }
}

## Whether an expression contains a compiled subquery marker anywhere inside.
export pure contains_marker(expr: ast.Expr) -> Bool {
  if is_marker(expr) { return true }
  match expr {
    ast.Unary(_, inner) => contains_marker(inner),
    ast.Binary(_, left, right) => contains_marker(left) or contains_marker(right),
    ast.Pattern(test) => {
      if contains_marker(test.subject) { return true }
      if contains_marker(test.pattern) { return true }
      if test.escape != null { return contains_marker(test.escape ?? ast.Literal(value.SqlNull)) }
      false
    },
    ast.Between(range) => contains_marker(range.subject) or contains_marker(range.low) or contains_marker(range.high),
    ast.In(test) => {
      if contains_marker(test.subject) { return true }
      match test.source {
        ast.InList(items) => {
          for item in items { if contains_marker(item) { return true } }
          false
        },
        else => false,
      }
    },
    ast.Collate(inner, _) => contains_marker(inner),
    ast.Cast(inner, _) => contains_marker(inner),
    ast.Case(node) => {
      if node.subject != null and contains_marker(node.subject ?? ast.Literal(value.SqlNull)) { return true }
      for arm in node.arms {
        if contains_marker(arm.condition) { return true }
        if contains_marker(arm.result) { return true }
      }
      node.otherwise != null and contains_marker(node.otherwise ?? ast.Literal(value.SqlNull))
    },
    ast.Function(call) => {
      for arg in call.args { if contains_marker(arg) { return true } }
      for term in call.order_by { if contains_marker(term.expr) { return true } }
      call.filter != null and contains_marker(call.filter ?? ast.Literal(value.SqlNull))
    },
    ast.RowValue(items) => {
      for item in items { if contains_marker(item) { return true } }
      false
    },
    ast.Raise(_, payload) => payload != null and contains_marker(payload ?? ast.Literal(value.SqlNull)),
    else => false,
  }
}
