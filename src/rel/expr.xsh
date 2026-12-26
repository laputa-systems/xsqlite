##! SQLite 3.54.1 expression evaluation over relation.Env operands. Resolves columns from the innermost scope outward, applies SQLite comparison affinity and collation, short-circuits the operators SQLite short-circuits, and delegates named functions, pattern operators and JSON arrows through the supplied FunctionCaller.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number

type Ev = {value: value.Value, affinity: value.Affinity, collation: Str?, explicit: Bool, json: Bool}

type Eval = {single: Bool, fields: List[Ev]}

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

pure ident_eq(left: Str, right: Str) -> Bool {
  ascii_fold(left) == ascii_fold(right)
}

pure is_rowid_name(name: Str) -> Bool {
  let folded = ascii_fold(name)
  folded == "rowid" or folded == "_rowid_" or folded == "oid"
}

pure collation_name(kind: value.Collation) -> Str {
  match kind {
    value.Binary => "BINARY"
    value.NoCase => "NOCASE"
    value.RTrim => "RTRIM"
  }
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

pure plain(value_in: value.Value, affinity_in: value.Affinity) -> Ev {
  Ev(value: value_in, affinity: affinity_in, collation: null, explicit: false, json: false)
}

pure same_raw(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false },
    value.SqlInt(a) => match right { value.SqlInt(b) => a == b, else => false },
    value.SqlReal(a) => match right { value.SqlReal(b) => a == b, else => false },
    value.SqlText(a) => match right { value.SqlText(b) => a == b, else => false },
    value.SqlBlob(a) => match right { value.SqlBlob(b) => a == b, else => false },
  }
}

pure value_is_null(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true
    value.SqlReal(real_value) => number.real_is_nan(real_value)
    else => false
  }
}

pure is_numeric_affinity(kind: value.Affinity) -> Bool {
  match kind {
    value.NumericAffinity => true
    value.IntegerAffinity => true
    value.RealAffinity => true
    else => false
  }
}

pure is_known_affinity(kind: value.Affinity) -> Bool {
  match kind {
    value.NoAffinity => false
    else => true
  }
}

pure compare_affinity(left: value.Affinity, right: value.Affinity) -> value.Affinity {
  if is_known_affinity(left) and is_known_affinity(right) {
    if is_numeric_affinity(left) or is_numeric_affinity(right) {
      value.NumericAffinity
    } else {
      value.BlobAffinity
    }
  } else if is_known_affinity(left) {
    left
  } else {
    right
  }
}

pure truth_value(truth: value.Truth) -> value.Value {
  match truth {
    value.IsTrue => value.SqlInt(1)
    value.IsFalse => value.SqlInt(0)
    value.IsUnknown => value.SqlNull
  }
}

pure syntactic_collation(expr: ast.Expr) -> Str? {
  match expr {
    ast.Collate(_, name) => name,
    ast.Cast(inner, _) => syntactic_collation(inner),
    ast.Unary(_, inner) => syntactic_collation(inner),
    ast.Binary(_, left, right) => {
      let left_name = syntactic_collation(left)
      if left_name != null {
        return left_name ?? ""
      }
      return syntactic_collation(right)
    },
    ast.Pattern(test) => {
      let first = syntactic_collation(test.pattern)
      if first != null {
        return first ?? ""
      }
      let second = syntactic_collation(test.subject)
      if second != null {
        return second ?? ""
      }
      if test.escape != null {
        return syntactic_collation(test.escape ?? ast.Literal(value.SqlNull))
      }
      return null
    },
    ast.Between(range) => {
      let first = syntactic_collation(range.subject)
      if first != null {
        return first ?? ""
      }
      let second = syntactic_collation(range.low)
      if second != null {
        return second ?? ""
      }
      return syntactic_collation(range.high)
    },
    ast.In(test) => {
      let subject_name = syntactic_collation(test.subject)
      if subject_name != null {
        return subject_name ?? ""
      }
      match test.source {
        ast.InList(items) => first_explicit(items),
        else => null
      }
    },
    ast.Case(node) => {
      if node.subject != null {
        let subject_name = syntactic_collation(node.subject ?? ast.Literal(value.SqlNull))
        if subject_name != null {
          return subject_name ?? ""
        }
      }
      var index = 0
      while index < node.arms.len() {
        let arm = node.arms[index]
        let condition_name = syntactic_collation(arm.condition)
        if condition_name != null {
          return condition_name ?? ""
        }
        let result_name = syntactic_collation(arm.result)
        if result_name != null {
          return result_name ?? ""
        }
        index += 1
      }
      if node.otherwise != null {
        return syntactic_collation(node.otherwise ?? ast.Literal(value.SqlNull))
      }
      return null
    },
    ast.Function(call) => first_explicit(call.args),
    else => null
  }
}

pure first_explicit(exprs: List[ast.Expr]) -> Str? {
  var index = 0
  while index < exprs.len() {
    let name = syntactic_collation(exprs[index])
    if name != null {
      return name ?? ""
    }
    index += 1
  }
  null
}

pure constant_literal_leaf(expr: ast.Expr) -> Bool {
  match expr {
    ast.Unary(ast.Negate, inner) => constant_literal_leaf(inner),
    ast.Unary(ast.Identity, inner) => constant_literal_leaf(inner),
    ast.Literal(item) => match item {
      value.SqlInt(_) => true,
      value.SqlReal(_) => true,
      value.SqlText(_) => true,
      value.SqlBlob(_) => true,
      else => false
    },
    else => false
  }
}

pure always_truth(expr: ast.Expr) -> Int? {
  match expr {
    ast.Boolean(flag) => if flag { 1 } else { 0 },
    ast.Literal(item) => match item {
      value.SqlInt(integer) => if integer >= -2147483648 and integer <= 2147483647 {
        if integer != 0 { 1 } else { 0 }
      } else {
        null
      },
      else => null
    },
    ast.Unary(ast.IsNullTest, inner) => if constant_literal_leaf(inner) { 0 } else { null },
    ast.Unary(ast.NotNullTest, inner) => if constant_literal_leaf(inner) { 1 } else { null },
    ast.Binary(ast.Is, left, right) => match right {
      ast.Literal(value.SqlNull) => if constant_literal_leaf(left) { 0 } else { null },
      else => null
    },
    ast.Binary(ast.IsNot, left, right) => match right {
      ast.Literal(value.SqlNull) => if constant_literal_leaf(left) { 1 } else { null },
      else => null
    },
    else => null
  }
}

pure simplify_pair(is_and: Bool, left: ast.Expr, right: ast.Expr) -> ast.Expr {
  let left_truth = always_truth(left)
  let right_truth = always_truth(right)
  if left_truth == 1 or right_truth == 0 {
    if is_and {
      right
    } else {
      left
    }
  } else if right_truth == 1 or left_truth == 0 {
    if is_and {
      left
    } else {
      right
    }
  } else if is_and {
    ast.Binary(ast.LogicalAnd, left, right)
  } else {
    ast.Binary(ast.LogicalOr, left, right)
  }
}

pure simplify_and_or(expr: ast.Expr) -> ast.Expr {
  match expr {
    ast.Binary(op, left, right) => match op {
      ast.LogicalAnd => simplify_pair(true, simplify_and_or(left), simplify_and_or(right)),
      ast.LogicalOr => simplify_pair(false, simplify_and_or(left), simplify_and_or(right)),
      else => expr
    },
    else => expr
  }
}

## Whether an expression contains an EXISTS, scalar, IN (SELECT) or IN table subquery.
export pure contains_subquery(expr: ast.Expr) -> Bool {
  match expr {
    ast.Exists(_) => true,
    ast.Scalar(_) => true,
    ast.Unary(_, inner) => contains_subquery(inner),
    ast.Binary(_, left, right) => contains_subquery(left) or contains_subquery(right),
    ast.Pattern(test) => contains_subquery(test.pattern) or contains_subquery(test.subject) or (test.escape != null and contains_subquery(test.escape ?? ast.Literal(value.SqlNull))),
    ast.Between(range) => contains_subquery(range.subject) or contains_subquery(range.low) or contains_subquery(range.high),
    ast.In(test) => {
      if contains_subquery(test.subject) {
        return true
      }
      match test.source {
        ast.InList(items) => {
          var index = 0
          while index < items.len() {
            if contains_subquery(items[index]) {
              return true
            }
            index += 1
          }
          false
        },
        ast.InSelect(_) => true,
        ast.InTable(_) => true
      }
    },
    ast.Collate(inner, _) => contains_subquery(inner),
    ast.Cast(inner, _) => contains_subquery(inner),
    ast.Case(node) => {
      if node.subject != null and contains_subquery(node.subject ?? ast.Literal(value.SqlNull)) {
        return true
      }
      var index = 0
      while index < node.arms.len() {
        let arm = node.arms[index]
        if contains_subquery(arm.condition) or contains_subquery(arm.result) {
          return true
        }
        index += 1
      }
      node.otherwise != null and contains_subquery(node.otherwise ?? ast.Literal(value.SqlNull))
    },
    ast.Function(call) => {
      var index = 0
      while index < call.args.len() {
        if contains_subquery(call.args[index]) {
          return true
        }
        index += 1
      }
      false
    },
    ast.RowValue(items) => {
      var index = 0
      while index < items.len() {
        if contains_subquery(items[index]) {
          return true
        }
        index += 1
      }
      false
    },
    ast.Raise(_, message) => message != null and contains_subquery(message ?? ast.Literal(value.SqlNull)),
    else => false
  }
}

pure truth_literal(expr: ast.Expr) -> Bool? {
  match expr {
    ast.Boolean(flag) => flag,
    ast.Collate(inner, _) => truth_literal(inner),
    else => null
  }
}

pure resolve_compare_collation(left: Ev, right: Ev) -> Result[value.Collation, failure.DbError] {
  if left.explicit {
    return parse_collation(left.collation ?? "")
  }
  if right.explicit {
    return parse_collation(right.collation ?? "")
  }
  if left.collation != null {
    return parse_collation(left.collation ?? "")
  }
  if right.collation != null {
    return parse_collation(right.collation ?? "")
  }
  Ok(value.Binary)
}

pure resolve_single_collation(item: Ev) -> Result[value.Collation, failure.DbError] {
  if item.collation != null {
    return parse_collation(item.collation ?? "")
  }
  Ok(value.Binary)
}

pure explicit_of_pair(left: Ev, right: Ev) -> Str? {
  if left.explicit {
    return left.collation ?? ""
  }
  if right.explicit {
    return right.collation ?? ""
  }
  null
}

pure explicit_of_eval_pair(left: Eval, right: Eval) -> Str? {
  if left.fields.len() > 0 and right.fields.len() > 0 {
    return explicit_of_pair(left.fields[0], right.fields[0])
  }
  null
}

pure comparison_operator(op: ast.BinaryOp) -> value_compare.Comparison {
  match op {
    ast.Less => value_compare.Less,
    ast.LessEqual => value_compare.LessEqual,
    ast.Greater => value_compare.Greater,
    ast.GreaterEqual => value_compare.GreaterEqual,
    ast.NotEqual => value_compare.NotEqual,
    else => value_compare.Equal
  }
}

pure compare_scalar_fields(left: Ev, right: Ev, op: ast.BinaryOp) -> Result[value.Truth, failure.DbError] {
  let affinity_kind = compare_affinity(left.affinity, right.affinity)
  let collation_kind = resolve_compare_collation(left, right)?
  Ok(value_compare.compare_truth_with_affinity(affinity_kind, comparison_operator(op), left.value, right.value, collation_kind))
}

pure row_equality(left: List[Ev], right: List[Ev], negate: Bool) -> Result[value.Truth, failure.DbError] {
  var combined = value.IsTrue
  var index = 0
  while index < left.len() {
    let field_truth = compare_scalar_fields(left[index], right[index], ast.Equal)?
    combined = arithmetic.and_truth(combined, field_truth)
    index += 1
  }
  if negate {
    Ok(arithmetic.not_truth(combined))
  } else {
    Ok(combined)
  }
}

pure row_ordering(left: List[Ev], right: List[Ev], op: ast.BinaryOp) -> Result[value.Truth, failure.DbError] {
  let last_index = left.len() - 1
  var result = compare_scalar_fields(left[last_index], right[last_index], op)?
  let head_op = match op {
    ast.LessEqual => ast.Less,
    ast.GreaterEqual => ast.Greater,
    else => op
  }
  var index = last_index - 1
  while index >= 0 {
    let head = compare_scalar_fields(left[index], right[index], head_op)?
    let equal = compare_scalar_fields(left[index], right[index], ast.Equal)?
    result = arithmetic.or_truth(head, arithmetic.and_truth(equal, result))
    index -= 1
  }
  Ok(result)
}

pure compare_evals(left: Eval, right: Eval, op: ast.BinaryOp) -> Result[value.Truth, failure.DbError] {
  if left.single != right.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  if left.single {
    return compare_scalar_fields(left.fields[0], right.fields[0], op)
  }
  if left.fields.len() != right.fields.len() {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  match op {
    ast.Equal => row_equality(left.fields, right.fields, false),
    ast.NotEqual => row_equality(left.fields, right.fields, true),
    ast.Less => row_ordering(left.fields, right.fields, op),
    ast.LessEqual => row_ordering(left.fields, right.fields, op),
    ast.Greater => row_ordering(left.fields, right.fields, op),
    ast.GreaterEqual => row_ordering(left.fields, right.fields, op),
    else => Err(failure.DbError.Sql(message: "row value misused"))
  }
}

pure to_public_operand(item: Ev) -> Result[relation.Operand, failure.DbError] {
  let public_collation: value.Collation? = if item.collation != null {
    let parsed = parse_collation(item.collation ?? "")?
    let named: value.Collation? = parsed
    named
  } else {
    null
  }
  Ok(relation.Operand(value: item.value, affinity: item.affinity, collation: public_collation, explicit: item.explicit, json: item.json))
}

pure table_select(table: ast.TableName) -> ast.Select {
  let source: ast.Source = ast.FromTable(ast.TableSource(table: table, alias: null, hint: ast.AnyIndex))
  let columns: List[ast.OutputColumn] = [ast.AllColumns]
  let core = ast.SelectCore(distinct: false, columns: columns, source: source, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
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

pure column_qualifies(column: relation.ScopeColumn, reference: ast.ColumnRef) -> Bool {
  if reference.table != null {
    if column.source == null {
      return false
    }
    return ident_eq(column.source ?? "", reference.table ?? "")
  }
  true
}

pure column_operand(column: relation.ScopeColumn, position: Int, depth: Int, environment: relation.Env) -> Ev {
  let row = environment.rows[depth]
  let item = row[position]
  let raw_collation: Str? = if column.rowid { null } else { collation_name(column.collation) }
  Ev(value: item, affinity: column.affinity, collation: raw_collation, explicit: false, json: false)
}

pure cast_keeps_json(item: Ev, casted: value.Value) -> Bool {
  if !item.json { return false }
  match casted {
    value.SqlText(_) => true,
    else => false,
  }
}

pure function_result(value_in: value.Value, explicit_name: Str?, json_in: Bool) -> Ev {
  Ev(value: value_in, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: json_in)
}

pure eval_parameter(index: Int, environment: relation.Env) -> Ev {
  if index >= 1 and index <= environment.parameters.len() {
    return plain(environment.parameters[index - 1], value.NoAffinity)
  }
  plain(value.SqlNull, value.NoAffinity)
}

proc eval_column(reference: ast.ColumnRef, environment: relation.Env) -> Result[Ev, failure.DbError] {
  let schema_ok = if reference.schema != null { ident_eq(reference.schema ?? "", "main") } else { true }
  if schema_ok {
    var depth = 0
    while depth < environment.scopes.len() {
      let scope = environment.scopes[depth]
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
        return Ok(column_operand(scope.columns[real_matches[0]], real_matches[0], depth, environment))
      }
      if real_matches.len() > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      if rowid_matches.len() == 1 {
        return Ok(column_operand(scope.columns[rowid_matches[0]], rowid_matches[0], depth, environment))
      }
      if rowid_matches.len() > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      depth += 1
    }
  }
  if reference.double_quoted and reference.table == null and reference.schema == null {
    return Ok(plain(value.SqlText(bytes.from_text(reference.name)), value.NoAffinity))
  }
  Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
}

proc eval_single(expr: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  let evaluated = eval_expr(expr, environment, functions, run_query)?
  if !evaluated.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  Ok(evaluated.fields[0])
}

proc eval_args(args: List[ast.Expr], environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[List[Ev], failure.DbError] {
  var out: List[Ev] = []
  var index = 0
  while index < args.len() {
    out += [eval_single(args[index], environment, functions, run_query)?]
    index += 1
  }
  Ok(out)
}

proc eval_unary(op: ast.UnaryOp, inner: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  let item = eval_single(inner, environment, functions, run_query)?
  let explicit_name: Str? = if item.explicit { item.collation } else { null }
  match op {
    ast.Negate => {
      let result = arithmetic.negate(item.value)
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: false))
    },
    ast.Identity => {
      let result = arithmetic.plus(item.value)
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: item.collation, explicit: item.explicit, json: false))
    },
    ast.BitNot => {
      let result = arithmetic.bit_not(item.value)
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: false))
    },
    ast.LogicalNot => {
      let truth = arithmetic.truth_of(item.value)
      let result = truth_value(arithmetic.not_truth(truth))
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: false))
    },
    ast.IsNullTest => {
      let flag = value_is_null(item.value)
      let result = if flag { value.SqlInt(1) } else { value.SqlInt(0) }
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: false))
    },
    ast.NotNullTest => {
      let flag = !value_is_null(item.value)
      let result = if flag { value.SqlInt(1) } else { value.SqlInt(0) }
      Ok(Ev(value: result, affinity: value.NoAffinity, collation: explicit_name, explicit: explicit_name != null, json: false))
    }
  }
}

proc eval_logical_pair(is_and: Bool, left: ast.Expr, right: ast.Expr, meta: Str?, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let left_has_sub = contains_subquery(left)
  let right_has_sub = contains_subquery(right)
  var left_truth = value.IsUnknown
  var right_truth = value.IsUnknown
  if left_has_sub and !right_has_sub {
    let right_item = eval_single(right, environment, functions, run_query)?
    right_truth = arithmetic.truth_of(right_item.value)
    if is_and and right_truth == value.IsFalse {
      return Ok(Eval(single: true, fields: [Ev(value: value.SqlInt(0), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
    }
    if !is_and and right_truth == value.IsTrue {
      return Ok(Eval(single: true, fields: [Ev(value: value.SqlInt(1), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
    }
    let left_item = eval_single(left, environment, functions, run_query)?
    left_truth = arithmetic.truth_of(left_item.value)
  } else {
    let left_item = eval_single(left, environment, functions, run_query)?
    left_truth = arithmetic.truth_of(left_item.value)
    if right_has_sub {
      if is_and and left_truth == value.IsFalse {
        return Ok(Eval(single: true, fields: [Ev(value: value.SqlInt(0), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
      }
      if !is_and and left_truth == value.IsTrue {
        return Ok(Eval(single: true, fields: [Ev(value: value.SqlInt(1), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
      }
    }
    let right_item = eval_single(right, environment, functions, run_query)?
    right_truth = arithmetic.truth_of(right_item.value)
  }
  let combined = if is_and { arithmetic.and_truth(left_truth, right_truth) } else { arithmetic.or_truth(left_truth, right_truth) }
  Ok(Eval(single: true, fields: [Ev(value: truth_value(combined), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
}

proc eval_bool_of(expr: ast.Expr, meta: Str?, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let item = eval_single(expr, environment, functions, run_query)?
  let truth = arithmetic.truth_of(item.value)
  Ok(Eval(single: true, fields: [Ev(value: truth_value(truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
}

proc eval_logical(is_and: Bool, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let original = if is_and { ast.Binary(ast.LogicalAnd, left, right) } else { ast.Binary(ast.LogicalOr, left, right) }
  let meta = syntactic_collation(original)
  let simplified = simplify_and_or(original)
  match simplified {
    ast.Binary(op, left2, right2) => match op {
      ast.LogicalAnd => eval_logical_pair(true, left2, right2, meta, environment, functions, run_query),
      ast.LogicalOr => eval_logical_pair(false, left2, right2, meta, environment, functions, run_query),
      else => eval_bool_of(simplified, meta, environment, functions, run_query)
    },
    else => eval_bool_of(simplified, meta, environment, functions, run_query)
  }
}

proc eval_comparison(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let left_eval = eval_expr(left, environment, functions, run_query)?
  let right_eval = eval_expr(right, environment, functions, run_query)?
  let truth = compare_evals(left_eval, right_eval, op)?
  let meta = explicit_of_eval_pair(left_eval, right_eval)
  Ok(Eval(single: true, fields: [Ev(value: truth_value(truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
}

proc eval_is(negated: Bool, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let truth_flag = truth_literal(right)
  if truth_flag != null {
    let left_item = eval_single(left, environment, functions, run_query)?
    let expected_true = truth_flag ?? false
    let left_truth = arithmetic.truth_of(left_item.value)
    let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
    let answer = if negated { !matched } else { matched }
    let meta: Str? = if left_item.explicit { left_item.collation } else { null }
    let result = if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    return Ok(Eval(single: true, fields: [Ev(value: result, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
  }
  let left_eval = eval_expr(left, environment, functions, run_query)?
  let right_eval = eval_expr(right, environment, functions, run_query)?
  if left_eval.single != right_eval.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  var equal = true
  if left_eval.single {
    let l = left_eval.fields[0]
    let r = right_eval.fields[0]
    let affinity_kind = compare_affinity(l.affinity, r.affinity)
    let collation_kind = resolve_compare_collation(l, r)?
    equal = value_compare.is_equal_with_affinity(affinity_kind, l.value, r.value, collation_kind)
  } else {
    if left_eval.fields.len() != right_eval.fields.len() {
      return Err(failure.DbError.Sql(message: "row value misused"))
    }
    var index = 0
    while index < left_eval.fields.len() {
      let l = left_eval.fields[index]
      let r = right_eval.fields[index]
      let affinity_kind = compare_affinity(l.affinity, r.affinity)
      let collation_kind = resolve_compare_collation(l, r)?
      if !value_compare.is_equal_with_affinity(affinity_kind, l.value, r.value, collation_kind) {
        equal = false
      }
      index += 1
    }
  }
  let answer = if negated { !equal } else { equal }
  let result = if answer { value.SqlInt(1) } else { value.SqlInt(0) }
  let meta = explicit_of_eval_pair(left_eval, right_eval)
  Ok(Eval(single: true, fields: [Ev(value: result, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
}

proc eval_arithmetic(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let left_item = eval_single(left, environment, functions, run_query)?
  let right_item = eval_single(right, environment, functions, run_query)?
  let result = match op {
    ast.Concat => arithmetic.concat(left_item.value, right_item.value),
    ast.Multiply => arithmetic.multiply(left_item.value, right_item.value),
    ast.Divide => arithmetic.divide(left_item.value, right_item.value),
    ast.Remainder => arithmetic.remainder(left_item.value, right_item.value),
    ast.Add => arithmetic.add(left_item.value, right_item.value),
    ast.Subtract => arithmetic.subtract(left_item.value, right_item.value),
    ast.BitAnd => arithmetic.bit_and(left_item.value, right_item.value),
    ast.BitOr => arithmetic.bit_or(left_item.value, right_item.value),
    ast.ShiftLeft => arithmetic.shift_left(left_item.value, right_item.value),
    ast.ShiftRight => arithmetic.shift_right(left_item.value, right_item.value),
    else => value.SqlNull
  }
  let meta = explicit_of_pair(left_item, right_item)
  Ok(Eval(single: true, fields: [Ev(value: result, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)]))
}

proc eval_json_arrow(extract_text: Bool, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let left_item = eval_single(left, environment, functions, run_query)?
  let right_item = eval_single(right, environment, functions, run_query)?
  let name = if extract_text { "->>" } else { "->" }
  let args: List[relation.Operand] = [to_public_operand(left_item)?, to_public_operand(right_item)?]
  match functions(name, args, environment.facts) {
    Ok(result_opt) => {
      if result_opt == null {
        return Err(failure.DbError.Sql(message: "no such function: " + name))
      }
      let result = result_opt ?? relation.Operand(value: value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
      let meta = explicit_of_pair(left_item, right_item)
      Ok(Eval(single: true, fields: [Ev(value: result.value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: result.json)]))
    },
    Err(error_value) => Err(error_value)
  }
}

proc eval_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  match op {
    ast.LogicalAnd => eval_logical(true, left, right, environment, functions, run_query),
    ast.LogicalOr => eval_logical(false, left, right, environment, functions, run_query),
    ast.Is => eval_is(false, left, right, environment, functions, run_query),
    ast.IsNot => eval_is(true, left, right, environment, functions, run_query),
    ast.Less => eval_comparison(op, left, right, environment, functions, run_query),
    ast.LessEqual => eval_comparison(op, left, right, environment, functions, run_query),
    ast.Greater => eval_comparison(op, left, right, environment, functions, run_query),
    ast.GreaterEqual => eval_comparison(op, left, right, environment, functions, run_query),
    ast.Equal => eval_comparison(op, left, right, environment, functions, run_query),
    ast.NotEqual => eval_comparison(op, left, right, environment, functions, run_query),
    ast.JsonExtract => eval_json_arrow(false, left, right, environment, functions, run_query),
    ast.JsonExtractText => eval_json_arrow(true, left, right, environment, functions, run_query),
    else => eval_arithmetic(op, left, right, environment, functions, run_query)
  }
}

proc eval_pattern(test: ast.PatternTest, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  let pattern_item = eval_single(test.pattern, environment, functions, run_query)?
  let subject_item = eval_single(test.subject, environment, functions, run_query)?
  var has_escape = false
  var escape_item = plain(value.SqlNull, value.NoAffinity)
  if test.escape != null {
    has_escape = true
    escape_item = eval_single(test.escape ?? ast.Literal(value.SqlNull), environment, functions, run_query)?
  }
  var meta: Str? = null
  if pattern_item.explicit {
    meta = pattern_item.collation
  } else if subject_item.explicit {
    meta = subject_item.collation
  } else if has_escape and escape_item.explicit {
    meta = escape_item.collation
  }
  let name = match test.op {
    ast.Like => "like",
    ast.Glob => "glob",
    ast.Regexp => "regexp",
    ast.Match => "match"
  }
  var args: List[relation.Operand] = [to_public_operand(pattern_item)?, to_public_operand(subject_item)?]
  if has_escape {
    args += [to_public_operand(escape_item)?]
  }
  match functions(name, args, environment.facts) {
    Ok(result_opt) => {
      if result_opt == null {
        return Err(failure.DbError.Sql(message: "no such function: " + name))
      }
      let raw_result = (result_opt ?? relation.Operand(value: value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)).value
      let final_result = if test.negated {
        if value_is_null(raw_result) {
          value.SqlNull
        } else {
          truth_value(arithmetic.not_truth(arithmetic.truth_of(raw_result)))
        }
      } else {
        raw_result
      }
      Ok(function_result(final_result, meta, false))
    },
    Err(error_value) => Err(error_value)
  }
}

proc eval_between(range: ast.RangeTest, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  let subject = eval_expr(range.subject, environment, functions, run_query)?
  let low = eval_expr(range.low, environment, functions, run_query)?
  let high = eval_expr(range.high, environment, functions, run_query)?
  let left_truth = compare_evals(subject, low, ast.GreaterEqual)?
  let right_truth = compare_evals(subject, high, ast.LessEqual)?
  let combined = arithmetic.and_truth(left_truth, right_truth)
  let final_truth = if range.negated { arithmetic.not_truth(combined) } else { combined }
  let meta = syntactic_collation(ast.Between(range))
  Ok(Ev(value: truth_value(final_truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false))
}

proc eval_in_rows(subject: Eval, rows: List[List[value.Value]], negated: Bool, meta: Str?) -> Result[Ev, failure.DbError] {
  let expected = if subject.single { 1 } else { subject.fields.len() }
  var row_index = 0
  while row_index < rows.len() {
    let row = rows[row_index]
    if row.len() != expected {
      return Err(failure.DbError.Sql(message: f"sub-select returns {row.len()} columns - expected {expected}"))
    }
    row_index += 1
  }
  var matched = false
  var saw_unknown = false
  row_index = 0
  while row_index < rows.len() {
    let row = rows[row_index]
    if subject.single {
      let left = subject.fields[0]
      var right = plain(row[0], value.NoAffinity)
      let affinity_kind = compare_affinity(left.affinity, right.affinity)
      let collation_kind = resolve_compare_collation(left, right)?
      let field_truth = value_compare.compare_truth_with_affinity(affinity_kind, value_compare.Equal, left.value, right.value, collation_kind)
      if field_truth == value.IsTrue {
        matched = true
        break
      }
      if field_truth == value.IsUnknown {
        saw_unknown = true
      }
    } else {
      var right_fields: List[Ev] = []
      var field_index = 0
      while field_index < row.len() {
        right_fields += [plain(row[field_index], value.NoAffinity)]
        field_index += 1
      }
      let row_eval = Eval(single: false, fields: right_fields)
      let truth = compare_evals(subject, row_eval, ast.Equal)?
      if truth == value.IsTrue {
        matched = true
        break
      }
      if truth == value.IsUnknown {
        saw_unknown = true
      }
    }
    row_index += 1
  }
  var base_truth = value.IsFalse
  if matched {
    base_truth = value.IsTrue
  } else if saw_unknown {
    base_truth = value.IsUnknown
  }
  let final_truth = if negated { arithmetic.not_truth(base_truth) } else { base_truth }
  Ok(Ev(value: truth_value(final_truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false))
}

proc eval_in_list(test: ast.InTest, items: List[ast.Expr], subject: Eval, meta: Str?, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  var matched = false
  var saw_unknown = false
  if subject.single {
    let left = subject.fields[0]
    let collation_kind = resolve_single_collation(left)?
    var index = 0
    while index < items.len() {
      let item_eval = eval_expr(items[index], environment, functions, run_query)?
      if !item_eval.single {
        return Err(failure.DbError.Sql(message: "row value misused"))
      }
      let right = item_eval.fields[0]
      let field_truth = value_compare.compare_truth_with_affinity(left.affinity, value_compare.Equal, left.value, right.value, collation_kind)
      if field_truth == value.IsTrue {
        matched = true
        break
      }
      if field_truth == value.IsUnknown {
        saw_unknown = true
      }
      index += 1
    }
  } else {
    let width = subject.fields.len()
    var index = 0
    while index < items.len() {
      let item_eval = eval_expr(items[index], environment, functions, run_query)?
      if item_eval.fields.len() != width {
        let word = if item_eval.fields.len() == 1 { "term" } else { "terms" }
        return Err(failure.DbError.Sql(message: f"IN(...) element has {item_eval.fields.len()} {word} - expected {width}"))
      }
      let truth = compare_evals(subject, item_eval, ast.Equal)?
      if truth == value.IsTrue {
        matched = true
        break
      }
      if truth == value.IsUnknown {
        saw_unknown = true
      }
      index += 1
    }
  }
  var base_truth = value.IsFalse
  if matched {
    base_truth = value.IsTrue
  } else if saw_unknown {
    base_truth = value.IsUnknown
  }
  let final_truth = if test.negated { arithmetic.not_truth(base_truth) } else { base_truth }
  Ok(Ev(value: truth_value(final_truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false))
}

proc eval_in(test: ast.InTest, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  match test.source {
    ast.InList(items) => {
      if items.len() == 0 {
        let result = if test.negated { value.SqlInt(1) } else { value.SqlInt(0) }
        return Ok(Eval(single: true, fields: [plain(result, value.NoAffinity)]))
      }
      let subject = eval_expr(test.subject, environment, functions, run_query)?
      let meta = syntactic_collation(ast.In(test))
      let result = eval_in_list(test, items, subject, meta, environment, functions, run_query)?
      Ok(Eval(single: true, fields: [result]))
    },
    ast.InSelect(select) => {
      let subject = eval_expr(test.subject, environment, functions, run_query)?
      let rows = run_query(select, environment, environment.limits.sort_rows)?
      let meta = syntactic_collation(ast.In(test))
      let result = eval_in_rows(subject, rows, test.negated, meta)?
      Ok(Eval(single: true, fields: [result]))
    },
    ast.InTable(table) => {
      let subject = eval_expr(test.subject, environment, functions, run_query)?
      let rows = run_query(table_select(table), environment, environment.limits.sort_rows)?
      let meta = syntactic_collation(ast.In(test))
      let result = eval_in_rows(subject, rows, test.negated, meta)?
      Ok(Eval(single: true, fields: [result]))
    }
  }
}

proc eval_case(node: ast.CaseExpr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  let meta = syntactic_collation(ast.Case(node))
  if node.subject != null {
    let subject_item = eval_single(node.subject ?? ast.Literal(value.SqlNull), environment, functions, run_query)?
    var index = 0
    while index < node.arms.len() {
      let arm = node.arms[index]
      let condition_item = eval_single(arm.condition, environment, functions, run_query)?
      let truth = compare_scalar_fields(subject_item, condition_item, ast.Equal)?
      if truth == value.IsTrue {
        let chosen = eval_single(arm.result, environment, functions, run_query)?
        return Ok(Ev(value: chosen.value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: chosen.json))
      }
      index += 1
    }
  } else {
    var index = 0
    while index < node.arms.len() {
      let arm = node.arms[index]
      let condition_item = eval_single(arm.condition, environment, functions, run_query)?
      if arithmetic.truth_of(condition_item.value) == value.IsTrue {
        let chosen = eval_single(arm.result, environment, functions, run_query)?
        return Ok(Ev(value: chosen.value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: chosen.json))
      }
      index += 1
    }
  }
  if node.otherwise != null {
    let fallback = eval_single(node.otherwise ?? ast.Literal(value.SqlNull), environment, functions, run_query)?
    return Ok(Ev(value: fallback.value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: fallback.json))
  }
  Ok(Ev(value: value.SqlNull, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false))
}

proc eval_function(call: ast.FunctionCall, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Ev, failure.DbError] {
  if call.distinct or call.star or call.order_by.len() > 0 or call.filter != null or call.over != null {
    return Err(failure.DbError.Unsupported(feature: "aggregate or window function", message: "function call is not a scalar expression"))
  }
  let lowered = ascii_fold(call.name)
  let meta = first_explicit(call.args)
  if lowered == "coalesce" {
    if call.args.len() < 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    var index = 0
    while index < call.args.len() {
      let item = eval_single(call.args[index], environment, functions, run_query)?
      if !value_is_null(item.value) {
        return Ok(function_result(item.value, meta, item.json))
      }
      index += 1
    }
    return Ok(function_result(value.SqlNull, meta, false))
  }
  if lowered == "ifnull" {
    if call.args.len() != 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    let first = eval_single(call.args[0], environment, functions, run_query)?
    if !value_is_null(first.value) {
      return Ok(function_result(first.value, meta, first.json))
    }
    let second = eval_single(call.args[1], environment, functions, run_query)?
    return Ok(function_result(second.value, meta, second.json))
  }
  if lowered == "iif" or lowered == "if" {
    if call.args.len() < 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    var index = 0
    while index + 1 < call.args.len() {
      let condition = eval_single(call.args[index], environment, functions, run_query)?
      if arithmetic.truth_of(condition.value) == value.IsTrue {
        let chosen = eval_single(call.args[index + 1], environment, functions, run_query)?
        return Ok(function_result(chosen.value, meta, chosen.json))
      }
      index += 2
    }
    if index < call.args.len() {
      let fallback = eval_single(call.args[index], environment, functions, run_query)?
      return Ok(function_result(fallback.value, meta, fallback.json))
    }
    return Ok(function_result(value.SqlNull, meta, false))
  }
  let args = eval_args(call.args, environment, functions, run_query)?
  var public_args: List[relation.Operand] = []
  var index = 0
  while index < args.len() {
    public_args += [to_public_operand(args[index])?]
    index += 1
  }
  match functions(lowered, public_args, environment.facts) {
    Ok(result_opt) => {
      if result_opt == null {
        return Err(failure.DbError.Sql(message: "no such function: " + call.name))
      }
      let result = result_opt ?? relation.Operand(value: value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
      var result_json = result.json
      if lowered == "nullif" or lowered == "min" or lowered == "max" {
        result_json = matching_argument_json(args, result.value)
        if lowered == "nullif" {
          result_json = result_json and !value_is_null(args[0].value)
        }
      }
      Ok(function_result(result.value, meta, result_json))
    },
    Err(error_value) => Err(error_value)
  }
}

pure matching_argument_json(args: List[Ev], result: value.Value) -> Bool {
  for item in args {
    if item.json and same_raw(item.value, result) {
      return true
    }
  }
  false
}

proc eval_scalar(select: ast.Select, environment: relation.Env, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  let rows = run_query(select, environment, 1)?
  if rows.len() == 0 {
    return Ok(Eval(single: true, fields: [plain(value.SqlNull, value.NoAffinity)]))
  }
  let row = rows[0]
  if row.len() != 1 {
    return Err(failure.DbError.Sql(message: f"sub-select returns {row.len()} columns - expected 1"))
  }
  Ok(Eval(single: true, fields: [plain(row[0], value.NoAffinity)]))
}

proc eval_expr(expr: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[Eval, failure.DbError] {
  match expr {
    ast.Literal(item) => Ok(Eval(single: true, fields: [plain(item, value.NoAffinity)])),
    ast.Boolean(flag) => {
      let item = if flag { value.SqlInt(1) } else { value.SqlInt(0) }
      Ok(Eval(single: true, fields: [plain(item, value.NoAffinity)]))
    },
    ast.Parameter(index) => Ok(Eval(single: true, fields: [eval_parameter(index, environment)])),
    ast.Column(reference) => Ok(Eval(single: true, fields: [eval_column(reference, environment)?])),
    ast.Unary(op, inner) => Ok(Eval(single: true, fields: [eval_unary(op, inner, environment, functions, run_query)?])),
    ast.Binary(op, left, right) => eval_binary(op, left, right, environment, functions, run_query),
    ast.Pattern(test) => Ok(Eval(single: true, fields: [eval_pattern(test, environment, functions, run_query)?])),
    ast.Between(range) => Ok(Eval(single: true, fields: [eval_between(range, environment, functions, run_query)?])),
    ast.In(test) => eval_in(test, environment, functions, run_query),
    ast.Collate(inner, name) => {
      let item = eval_single(inner, environment, functions, run_query)?
      Ok(Eval(single: true, fields: [Ev(value: item.value, affinity: item.affinity, collation: name, explicit: true, json: item.json)]))
    },
    ast.Cast(inner, declared) => {
      let item = eval_single(inner, environment, functions, run_query)?
      let declared_bytes = bytes.from_text(declared)
      let casted = affinity.cast_value(item.value, declared_bytes)?
      let target_affinity = affinity.affinity_from_declared_type(declared_bytes)
      let cast_json = cast_keeps_json(item, casted)
      Ok(Eval(single: true, fields: [Ev(value: casted, affinity: target_affinity, collation: item.collation, explicit: item.explicit, json: cast_json)]))
    },
    ast.Case(node) => Ok(Eval(single: true, fields: [eval_case(node, environment, functions, run_query)?])),
    ast.Function(call) => Ok(Eval(single: true, fields: [eval_function(call, environment, functions, run_query)?])),
    ast.Exists(select) => {
      let rows = run_query(select, environment, 1)?
      let result = if rows.len() > 0 { value.SqlInt(1) } else { value.SqlInt(0) }
      Ok(Eval(single: true, fields: [plain(result, value.NoAffinity)]))
    },
    ast.Scalar(select) => eval_scalar(select, environment, run_query),
    ast.RowValue(items) => {
      var fields: List[Ev] = []
      var index = 0
      while index < items.len() {
        fields += [eval_single(items[index], environment, functions, run_query)?]
        index += 1
      }
      Ok(Eval(single: false, fields: fields))
    },
    ast.Raise(_, _) => Err(failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program"))
  }
}

## Evaluates one expression against environment. Column names resolve inner scope outward; comparisons use SQLite's comparison affinity and collation, and functions, pattern operators and JSON arrows go through functions. Nested SELECTs run through run_query with row_limit one for EXISTS and scalar subqueries and limits.sort_rows for IN.
export proc evaluate(expr: ast.Expr, environment: relation.Env, functions: relation.FunctionCaller, run_query: relation.QueryRunner) -> Result[relation.Operand, failure.DbError] {
  let evaluated = eval_expr(expr, environment, functions, run_query)?
  if !evaluated.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  to_public_operand(evaluated.fields[0])
}
