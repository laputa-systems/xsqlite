##! Compiled expression evaluator for hot per-row paths. compile translates a supported expression subset into a tree with columns resolved to scope depths and positions and comparison affinities, collations and explicit-collation metadata fixed; eval runs that tree over split rows with no environment allocation or name resolution. Unsupported nodes compile to null and callers fall back to rel_expr.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.value.affinity as value_affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number

## A compiled expression node over an expression subset.
export enum FExpr {
  FLiteral(value.Value),
  FBoolean(Bool),
  FParameter(Int),
  FColumn(Int, Int, value.Affinity, Str?),
  FUnary(ast.UnaryOp, FExpr, Str?, Bool),
  FCollate(FExpr, Str),
  FCompare(ast.BinaryOp, FExpr, FExpr, value.Affinity, value.Collation, Str?, Bool),
  FIs(FExpr, FExpr, Bool, value.Affinity, value.Collation, Str?, Bool),
  FIsTruth(FExpr, Bool, Bool, Str?, Bool),
  FBoolOf(FExpr, Str?, Bool),
  FLogical(FExpr, FExpr, Bool, Str?, Bool),
  FArith(ast.BinaryOp, FExpr, FExpr, Str?, Bool),
  FBetween(FExpr, FExpr, FExpr, Bool, value.Affinity, value.Affinity, value.Collation, value.Collation, Str?, Bool),
  FInList(FExpr, List[FExpr], Bool, value.Affinity, value.Collation, Str?, Bool),
  FCase(Bool, List[FExpr], List[FExpr], Bool, FExpr, Str?, Bool),
  FCast(FExpr, Bytes, value.Affinity),
}

type EvMeta = {affinity: value.Affinity, collation: Str?, explicit: Bool}
type FoundColumn = {depth: Int, position: Int, column: relation.ScopeColumn}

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

pure is_rowid_name(name: Str) -> Bool {
  let folded = ascii_fold(name)
  folded == "rowid" or folded == "_rowid_" or folded == "oid"
}

pure collation_name(kind: value.Collation) -> Str {
  match kind {
    value.Binary => "BINARY",
    value.NoCase => "NOCASE",
    value.RTrim => "RTRIM",
  }
}

pure parse_collation_opt(name: Str) -> value.Collation? {
  let folded = ascii_fold(name)
  if folded == "binary" { let out: value.Collation? = value.Binary; out } else if folded == "nocase" { let out: value.Collation? = value.NoCase; out } else if folded == "rtrim" { let out: value.Collation? = value.RTrim; out } else { null }
}

pure is_known_affinity(kind: value.Affinity) -> Bool {
  match kind {
    value.NoAffinity => false,
    else => true,
  }
}

pure is_numeric_affinity(kind: value.Affinity) -> Bool {
  match kind {
    value.NumericAffinity => true,
    value.IntegerAffinity => true,
    value.RealAffinity => true,
    else => false,
  }
}

pure compare_affinity(left: value.Affinity, right: value.Affinity) -> value.Affinity {
  if is_known_affinity(left) and is_known_affinity(right) {
    if is_numeric_affinity(left) or is_numeric_affinity(right) { value.NumericAffinity } else { value.BlobAffinity }
  } else if is_known_affinity(left) { left } else { right }
}

pure is_null_value(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

pure truth_value(truth: value.Truth) -> value.Value {
  match truth {
    value.IsTrue => value.SqlInt(1),
    value.IsFalse => value.SqlInt(0),
    value.IsUnknown => value.SqlNull,
  }
}

pure comparison_operator(op: ast.BinaryOp) -> value_compare.Comparison {
  match op {
    ast.Less => value_compare.Less,
    ast.LessEqual => value_compare.LessEqual,
    ast.Greater => value_compare.Greater,
    ast.GreaterEqual => value_compare.GreaterEqual,
    ast.NotEqual => value_compare.NotEqual,
    else => value_compare.Equal,
  }
}

pure syntactic_collation(expr: ast.Expr) -> Str? {
  match expr {
    ast.Collate(_, name) => name,
    ast.Cast(inner, _) => syntactic_collation(inner),
    ast.Unary(_, inner) => syntactic_collation(inner),
    ast.Binary(_, left, right) => {
      let left_name = syntactic_collation(left)
      if left_name != null { return left_name }
      syntactic_collation(right)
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
        ast.InList(items) => {
          for item in items {
            let name = syntactic_collation(item)
            if name != null { return name }
          }
          null
        },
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
      for arg in call.args {
        let name = syntactic_collation(arg)
        if name != null { return name }
      }
      null
    },
    else => null,
  }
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
      else => false,
    },
    else => false,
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
      else => null,
    },
    ast.Unary(ast.IsNullTest, inner) => if constant_literal_leaf(inner) { 0 } else { null },
    ast.Unary(ast.NotNullTest, inner) => if constant_literal_leaf(inner) { 1 } else { null },
    ast.Binary(ast.Is, left, right) => match right {
      ast.Literal(value.SqlNull) => if constant_literal_leaf(left) { 0 } else { null },
      else => null,
    },
    ast.Binary(ast.IsNot, left, right) => match right {
      ast.Literal(value.SqlNull) => if constant_literal_leaf(left) { 1 } else { null },
      else => null,
    },
    else => null,
  }
}

pure simplify_pair(is_and: Bool, left: ast.Expr, right: ast.Expr) -> ast.Expr {
  let left_truth = always_truth(left)
  let right_truth = always_truth(right)
  if left_truth == 1 or right_truth == 0 {
    if is_and { right } else { left }
  } else if right_truth == 1 or left_truth == 0 {
    if is_and { left } else { right }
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
      else => expr,
    },
    else => expr,
  }
}

pure truth_literal(expr: ast.Expr) -> Bool? {
  match expr {
    ast.Boolean(flag) => flag,
    ast.Collate(inner, _) => truth_literal(inner),
    else => null,
  }
}

pure affinity_of(expr: FExpr) -> value.Affinity {
  match expr {
    FLiteral(_) => value.NoAffinity,
    FBoolean(_) => value.NoAffinity,
    FParameter(_) => value.NoAffinity,
    FColumn(_, _, affinity, _) => affinity,
    FUnary(_, _, _, _) => value.NoAffinity,
    FCollate(inner, _) => affinity_of(inner),
    FCompare(_, _, _, _, _, _, _) => value.NoAffinity,
    FIs(_, _, _, _, _, _, _) => value.NoAffinity,
    FIsTruth(_, _, _, _, _) => value.NoAffinity,
    FBoolOf(_, _, _) => value.NoAffinity,
    FLogical(_, _, _, _, _) => value.NoAffinity,
    FArith(_, _, _, _, _) => value.NoAffinity,
    FBetween(_, _, _, _, _, _, _, _, _, _) => value.NoAffinity,
    FInList(_, _, _, _, _, _, _) => value.NoAffinity,
    FCase(_, _, _, _, _, _, _) => value.NoAffinity,
    FCast(_, _, target) => target,
  }
}

pure collation_of(expr: FExpr) -> Str? {
  match expr {
    FLiteral(_) => null,
    FBoolean(_) => null,
    FParameter(_) => null,
    FColumn(_, _, _, collation) => collation,
    FUnary(_, _, collation, _) => collation,
    FCollate(_, name) => name,
    FCompare(_, _, _, _, _, meta, _) => meta,
    FIs(_, _, _, _, _, meta, _) => meta,
    FIsTruth(_, _, _, meta, _) => meta,
    FBoolOf(_, meta, _) => meta,
    FLogical(_, _, _, meta, _) => meta,
    FArith(_, _, _, meta, _) => meta,
    FBetween(_, _, _, _, _, _, _, _, meta, _) => meta,
    FInList(_, _, _, _, _, meta, _) => meta,
    FCase(_, _, _, _, _, meta, _) => meta,
    FCast(inner, _, _) => collation_of(inner),
  }
}

pure explicit_of(expr: FExpr) -> Bool {
  match expr {
    FLiteral(_) => false,
    FBoolean(_) => false,
    FParameter(_) => false,
    FColumn(_, _, _, _) => false,
    FUnary(_, _, _, explicit) => explicit,
    FCollate(_, _) => true,
    FCompare(_, _, _, _, _, _, explicit) => explicit,
    FIs(_, _, _, _, _, _, explicit) => explicit,
    FIsTruth(_, _, _, _, explicit) => explicit,
    FBoolOf(_, _, explicit) => explicit,
    FLogical(_, _, _, _, explicit) => explicit,
    FArith(_, _, _, _, explicit) => explicit,
    FBetween(_, _, _, _, _, _, _, _, _, explicit) => explicit,
    FInList(_, _, _, _, _, _, explicit) => explicit,
    FCase(_, _, _, _, _, _, explicit) => explicit,
    FCast(inner, _, _) => explicit_of(inner),
  }
}

pure resolve_compare_meta(left: FExpr, right: FExpr) -> value.Collation? {
  let left_explicit = explicit_of(left)
  let right_explicit = explicit_of(right)
  let left_coll = collation_of(left)
  let right_coll = collation_of(right)
  if left_explicit { return parse_collation_opt(left_coll ?? "") }
  if right_explicit { return parse_collation_opt(right_coll ?? "") }
  if left_coll != null { return parse_collation_opt(left_coll ?? "") }
  if right_coll != null { return parse_collation_opt(right_coll ?? "") }
  let out: value.Collation? = value.Binary
  out
}

pure explicit_of_pair(left: FExpr, right: FExpr) -> Str? {
  if explicit_of(left) { return collation_of(left) ?? "" }
  if explicit_of(right) { return collation_of(right) ?? "" }
  null
}

pure is_row_value(expr: ast.Expr) -> Bool {
  match expr {
    ast.RowValue(_) => true,
    else => false,
  }
}

pure find_column(reference: ast.ColumnRef, scopes: List[relation.Scope]) -> FoundColumn? {
  if reference.schema != null {
    if !ident_eq(reference.schema ?? "", "main") { return null }
  }
  var depth = 0
  while depth < scopes.len() {
    let scope = scopes[depth]
    var real_matches: List[Int] = []
    var rowid_matches: List[Int] = []
    var index = 0
    while index < scope.columns.len() {
      let column = scope.columns[index]
      var qualified = true
      if reference.table != null {
        if column.source == null {
          qualified = false
        } else {
          qualified = ident_eq(column.source ?? "", reference.table ?? "")
        }
      }
      if qualified {
        if column.rowid {
          if is_rowid_name(reference.name) or ident_eq(column.name, reference.name) { rowid_matches += [index] }
        } else if ident_eq(column.name, reference.name) {
          real_matches += [index]
        }
      }
      index += 1
    }
    if real_matches.len() == 1 {
      let position = real_matches[0]
      let found: FoundColumn? = FoundColumn(depth: depth, position: position, column: scope.columns[position])
      return found
    }
    if real_matches.len() > 1 { return null }
    if rowid_matches.len() == 1 {
      let position = rowid_matches[0]
      let found: FoundColumn? = FoundColumn(depth: depth, position: position, column: scope.columns[position])
      return found
    }
    if rowid_matches.len() > 1 { return null }
    depth += 1
  }
  null
}

pure compile_node(expr: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  match expr {
    ast.Literal(item) => FLiteral(item),
    ast.Boolean(flag) => FBoolean(flag),
    ast.Parameter(index) => FParameter(index),
    ast.Column(reference) => {
      let found = find_column(reference, scopes)
      if found != null {
        let info = found ?? FoundColumn(depth: 0, position: 0, column: relation.ScopeColumn(source: null, name: "", affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: true))
        let collation_text: Str? = if info.column.rowid { null } else { collation_name(info.column.collation) }
        FColumn(info.depth, info.position, info.column.affinity, collation_text)
      } else if reference.double_quoted and reference.table == null and reference.schema == null {
        FLiteral(value.SqlText(bytes.from_text(reference.name)))
      } else {
        null
      }
    },
    ast.Cast(inner, declared) => {
      let child = compile_node(inner, scopes)
      if child == null { return null }
      let declared_bytes = bytes.from_text(declared)
      let target = value_affinity.affinity_from_declared_type(declared_bytes)
      FCast(child ?? FLiteral(value.SqlNull), declared_bytes, target)
    },
    ast.Collate(inner, name) => {
      let parsed = parse_collation_opt(name)
      if parsed == null { return null }
      let child = compile_node(inner, scopes)
      if child == null { return null }
      FCollate(child ?? FLiteral(value.SqlNull), name)
    },
    ast.Unary(op, inner) => {
      let child = compile_node(inner, scopes)
      if child == null { return null }
      let inner_expr = child ?? FLiteral(value.SqlNull)
      let inner_explicit = explicit_of(inner_expr)
      let inner_coll = collation_of(inner_expr)
      match op {
        ast.Identity => FUnary(op, inner_expr, inner_coll, inner_explicit),
        else => {
          let meta: Str? = if inner_explicit { inner_coll } else { null }
          FUnary(op, inner_expr, meta, meta != null)
        },
      }
    },
    ast.Binary(op, left, right) => compile_binary(op, left, right, scopes),
    ast.Between(range) => {
      let subject = compile_node(range.subject, scopes)
      if subject == null { return null }
      let low = compile_node(range.low, scopes)
      if low == null { return null }
      let high = compile_node(range.high, scopes)
      if high == null { return null }
      let s = subject ?? FLiteral(value.SqlNull)
      let l = low ?? FLiteral(value.SqlNull)
      let h = high ?? FLiteral(value.SqlNull)
      let low_coll = resolve_compare_meta(s, l)
      if low_coll == null { return null }
      let high_coll = resolve_compare_meta(s, h)
      if high_coll == null { return null }
      let meta = syntactic_collation(expr)
      FBetween(s, l, h, range.negated, compare_affinity(affinity_of(s), affinity_of(l)), compare_affinity(affinity_of(s), affinity_of(h)), low_coll ?? value.Binary, high_coll ?? value.Binary, meta, meta != null)
    },
    ast.In(test) => match test.source {
      ast.InList(items) => {
        if is_row_value(test.subject) { return null }
        let subject = compile_node(test.subject, scopes)
        if subject == null { return null }
        let s = subject ?? FLiteral(value.SqlNull)
        var compiled_items: List[FExpr] = []
        for item in items {
          let compiled = compile_node(item, scopes)
          if compiled == null { return null }
          compiled_items += [compiled ?? FLiteral(value.SqlNull)]
        }
        if compiled_items.len() == 0 {
          if test.negated { FLiteral(value.SqlInt(1)) } else { FLiteral(value.SqlInt(0)) }
        } else {
          let meta = syntactic_collation(expr)
          let subject_coll = collation_of(s)
          let collation_kind: value.Collation? = if subject_coll != null { parse_collation_opt(subject_coll ?? "") } else { let out: value.Collation? = value.Binary; out }
          if collation_kind == null { return null }
          FInList(s, compiled_items, test.negated, affinity_of(s), collation_kind ?? value.Binary, meta, meta != null)
        }
      },
      else => null,
    },
    ast.Case(node) => {
      var has_subject = false
      var subject_expr: FExpr? = null
      if node.subject != null {
        let subject_compiled = compile_node(node.subject ?? ast.Literal(value.SqlNull), scopes)
        if subject_compiled == null { return null }
        has_subject = true
        subject_expr = subject_compiled
      }
      var conditions: List[FExpr] = []
      var results: List[FExpr] = []
      for arm in node.arms {
        let cond_compiled = compile_node(arm.condition, scopes)
        if cond_compiled == null { return null }
        let result_compiled = compile_node(arm.result, scopes)
        if result_compiled == null { return null }
        if has_subject {
          let subject_opt = subject_expr
          if subject_opt == null { return null }
          let subject = subject_opt
          let cond = cond_compiled
          let collation_kind = resolve_compare_meta(subject, cond)
          if collation_kind == null { return null }
          let meta_cmp = explicit_of_pair(subject, cond)
          conditions += [FCompare(ast.Equal, subject, cond, compare_affinity(affinity_of(subject), affinity_of(cond)), collation_kind ?? value.Binary, meta_cmp, meta_cmp != null)]
        } else {
          conditions += [cond_compiled]
        }
        results += [result_compiled]
      }
      var has_otherwise = false
      var otherwise_expr = FLiteral(value.SqlNull)
      if node.otherwise != null {
        let otherwise_compiled = compile_node(node.otherwise ?? ast.Literal(value.SqlNull), scopes)
        if otherwise_compiled == null { return null }
        has_otherwise = true
        otherwise_expr = otherwise_compiled
      }
      let meta = syntactic_collation(expr)
      FCase(has_subject, conditions, results, has_otherwise, otherwise_expr, meta, meta != null)
    },
    else => null,
  }
}

pure compile_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  match op {
    ast.LogicalAnd => compile_logical(true, left, right, scopes),
    ast.LogicalOr => compile_logical(false, left, right, scopes),
    ast.Is => compile_is(false, left, right, scopes),
    ast.IsNot => compile_is(true, left, right, scopes),
    ast.Less => compile_comparison(op, left, right, scopes),
    ast.LessEqual => compile_comparison(op, left, right, scopes),
    ast.Greater => compile_comparison(op, left, right, scopes),
    ast.GreaterEqual => compile_comparison(op, left, right, scopes),
    ast.Equal => compile_comparison(op, left, right, scopes),
    ast.NotEqual => compile_comparison(op, left, right, scopes),
    ast.JsonExtract => null,
    ast.JsonExtractText => null,
    else => compile_arithmetic(op, left, right, scopes),
  }
}

pure compile_logical(is_and: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  let original = if is_and { ast.Binary(ast.LogicalAnd, left, right) } else { ast.Binary(ast.LogicalOr, left, right) }
  let meta = syntactic_collation(original)
  let simplified = simplify_and_or(original)
  match simplified {
    ast.Binary(op, left2, right2) => match op {
      ast.LogicalAnd => {
        let l = compile_node(left2, scopes)
        if l == null { return null }
        let r = compile_node(right2, scopes)
        if r == null { return null }
        FLogical(l ?? FLiteral(value.SqlNull), r ?? FLiteral(value.SqlNull), true, meta, meta != null)
      },
      ast.LogicalOr => {
        let l = compile_node(left2, scopes)
        if l == null { return null }
        let r = compile_node(right2, scopes)
        if r == null { return null }
        FLogical(l ?? FLiteral(value.SqlNull), r ?? FLiteral(value.SqlNull), false, meta, meta != null)
      },
      else => {
        let child = compile_node(simplified, scopes)
        if child == null { return null }
        FBoolOf(child ?? FLiteral(value.SqlNull), meta, meta != null)
      },
    },
    else => {
      let child = compile_node(simplified, scopes)
      if child == null { return null }
      FBoolOf(child ?? FLiteral(value.SqlNull), meta, meta != null)
    },
  }
}

pure compile_comparison(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  if is_row_value(left) or is_row_value(right) { return null }
  let l = compile_node(left, scopes)
  if l == null { return null }
  let r = compile_node(right, scopes)
  if r == null { return null }
  let left_expr = l ?? FLiteral(value.SqlNull)
  let right_expr = r ?? FLiteral(value.SqlNull)
  let collation_kind = resolve_compare_meta(left_expr, right_expr)
  if collation_kind == null { return null }
  let meta = explicit_of_pair(left_expr, right_expr)
  FCompare(op, left_expr, right_expr, compare_affinity(affinity_of(left_expr), affinity_of(right_expr)), collation_kind ?? value.Binary, meta, meta != null)
}

pure compile_is(negated: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  let flag = truth_literal(right)
  if flag != null {
    let l = compile_node(left, scopes)
    if l == null { return null }
    let left_expr = l ?? FLiteral(value.SqlNull)
    let meta: Str? = if explicit_of(left_expr) { collation_of(left_expr) } else { null }
    FIsTruth(left_expr, flag ?? false, negated, meta, meta != null)
  } else {
    if is_row_value(left) or is_row_value(right) { return null }
    let l = compile_node(left, scopes)
    if l == null { return null }
    let r = compile_node(right, scopes)
    if r == null { return null }
    let left_expr = l ?? FLiteral(value.SqlNull)
    let right_expr = r ?? FLiteral(value.SqlNull)
    let collation_kind = resolve_compare_meta(left_expr, right_expr)
    if collation_kind == null { return null }
    let meta = explicit_of_pair(left_expr, right_expr)
    FIs(left_expr, right_expr, negated, compare_affinity(affinity_of(left_expr), affinity_of(right_expr)), collation_kind ?? value.Binary, meta, meta != null)
  }
}

pure compile_arithmetic(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  if is_row_value(left) or is_row_value(right) { return null }
  let l = compile_node(left, scopes)
  if l == null { return null }
  let r = compile_node(right, scopes)
  if r == null { return null }
  let left_expr = l ?? FLiteral(value.SqlNull)
  let right_expr = r ?? FLiteral(value.SqlNull)
  let meta = explicit_of_pair(left_expr, right_expr)
  FArith(op, left_expr, right_expr, meta, meta != null)
}

## Compiles expr for scopes into a fast tree, or null when any node is outside the supported subset.
export pure compile(expr: ast.Expr, scopes: List[relation.Scope]) -> FExpr? {
  compile_node(expr, scopes)
}

## The comparison affinity two compiled operands use together.
export pure compare_affinity_of(left: FExpr, right: FExpr) -> value.Affinity {
  compare_affinity(affinity_of(left), affinity_of(right))
}

## The affinity metadata of one compiled operand.
export pure operand_affinity(expr: FExpr) -> value.Affinity {
  affinity_of(expr)
}

## The collation metadata name of one compiled operand.
export pure operand_collation(expr: FExpr) -> Str? {
  collation_of(expr)
}

## Whether one compiled operand carries an explicit COLLATE.
export pure operand_explicit(expr: FExpr) -> Bool {
  explicit_of(expr)
}

## The collation two compiled operands compare under, or null when a collation name is unknown.
export pure compare_collation_of(left: FExpr, right: FExpr) -> value.Collation? {
  resolve_compare_meta(left, right)
}

## Evaluates a compiled expression over split rows and parameters. Columns index rows[depth][position].
export pure eval(expr: FExpr, rows: List[List[value.Value]], parameters: List[value.Value]) -> value.Value {
  match expr {
    FLiteral(item) => item,
    FBoolean(flag) => if flag { value.SqlInt(1) } else { value.SqlInt(0) },
    FParameter(index) => if index >= 1 and index <= parameters.len() { parameters[index - 1] } else { value.SqlNull },
    FColumn(depth, position, _, _) => rows[depth][position],
    FUnary(op, inner, _, _) => {
      let item = eval(inner, rows, parameters)
      match op {
        ast.Negate => arithmetic.negate(item),
        ast.Identity => arithmetic.plus(item),
        ast.BitNot => arithmetic.bit_not(item),
        ast.LogicalNot => truth_value(arithmetic.not_truth(arithmetic.truth_of(item))),
        ast.IsNullTest => if is_null_value(item) { value.SqlInt(1) } else { value.SqlInt(0) },
        ast.NotNullTest => if !is_null_value(item) { value.SqlInt(1) } else { value.SqlInt(0) },
      }
    },
    FCollate(inner, _) => eval(inner, rows, parameters),
    FCompare(op, left, right, cmp_affinity, cmp_collation, _, _) => {
      let left_value = eval(left, rows, parameters)
      let right_value = eval(right, rows, parameters)
      truth_value(value_compare.compare_truth_with_affinity(cmp_affinity, comparison_operator(op), left_value, right_value, cmp_collation))
    },
    FIs(left, right, negated, cmp_affinity, cmp_collation, _, _) => {
      let left_value = eval(left, rows, parameters)
      let right_value = eval(right, rows, parameters)
      let equal = value_compare.is_equal_with_affinity(cmp_affinity, left_value, right_value, cmp_collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let left_truth = arithmetic.truth_of(eval(left, rows, parameters))
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FBoolOf(child, _, _) => truth_value(arithmetic.truth_of(eval(child, rows, parameters))),
    FLogical(left, right, is_and, _, _) => {
      let left_truth = arithmetic.truth_of(eval(left, rows, parameters))
      let right_truth = arithmetic.truth_of(eval(right, rows, parameters))
      if is_and { truth_value(arithmetic.and_truth(left_truth, right_truth)) } else { truth_value(arithmetic.or_truth(left_truth, right_truth)) }
    },
    FArith(op, left, right, _, _) => {
      let left_value = eval(left, rows, parameters)
      let right_value = eval(right, rows, parameters)
      match op {
        ast.Concat => arithmetic.concat(left_value, right_value),
        ast.Multiply => arithmetic.multiply(left_value, right_value),
        ast.Divide => arithmetic.divide(left_value, right_value),
        ast.Remainder => arithmetic.remainder(left_value, right_value),
        ast.Add => arithmetic.add(left_value, right_value),
        ast.Subtract => arithmetic.subtract(left_value, right_value),
        ast.BitAnd => arithmetic.bit_and(left_value, right_value),
        ast.BitOr => arithmetic.bit_or(left_value, right_value),
        ast.ShiftLeft => arithmetic.shift_left(left_value, right_value),
        ast.ShiftRight => arithmetic.shift_right(left_value, right_value),
        else => value.SqlNull,
      }
    },
    FBetween(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation, _, _) => {
      let subject_value = eval(subject, rows, parameters)
      let low_value = eval(low, rows, parameters)
      let high_value = eval(high, rows, parameters)
      let left_truth = value_compare.compare_truth_with_affinity(low_affinity, value_compare.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = value_compare.compare_truth_with_affinity(high_affinity, value_compare.LessEqual, subject_value, high_value, high_collation)
      let combined = arithmetic.and_truth(left_truth, right_truth)
      let final_truth = if negated { arithmetic.not_truth(combined) } else { combined }
      truth_value(final_truth)
    },
    FInList(subject, items, negated, cmp_affinity, cmp_collation, _, _) => {
      let subject_value = eval(subject, rows, parameters)
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let right_value = eval(items[index], rows, parameters)
        let field_truth = value_compare.compare_truth_with_affinity(cmp_affinity, value_compare.Equal, subject_value, right_value, cmp_collation)
        if field_truth == value.IsTrue {
          matched = true
          break
        }
        if field_truth == value.IsUnknown { saw_unknown = true }
        index += 1
      }
      var base_truth = value.IsFalse
      if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
      let final_truth = if negated { arithmetic.not_truth(base_truth) } else { base_truth }
      truth_value(final_truth)
    },
    FCase(has_subject, conditions, results, has_otherwise, otherwise_expr, _, _) => {
      var index = 0
      while index < conditions.len() {
        if has_subject {
          let found = eval(conditions[index], rows, parameters)
          match found {
            value.SqlInt(1) => { return eval(results[index], rows, parameters) },
            else => {},
          }
        } else {
          let cond_value = eval(conditions[index], rows, parameters)
          if arithmetic.truth_of(cond_value) == value.IsTrue {
            return eval(results[index], rows, parameters)
          }
        }
        index += 1
      }
      if has_otherwise { eval(otherwise_expr, rows, parameters) } else { value.SqlNull }
    },
    FCast(inner, declared, _) => {
      let item = eval(inner, rows, parameters)
      match value_affinity.cast_value(item, declared) {
        Ok(converted) => converted,
        Err(_) => value.SqlNull,
      }
    },
  }
}

## Evaluates a compiled expression to SQLite three-valued truth.
export pure eval_truth(expr: FExpr, rows: List[List[value.Value]], parameters: List[value.Value]) -> value.Truth {
  arithmetic.truth_of(eval(expr, rows, parameters))
}

## One conjunct of a compiled filter comparing an inner row column with an outer-only expression.
export type InnerComparison = {column: Int, op: ast.BinaryOp, affinity: value.Affinity, collation: value.Collation, outer: FExpr}

## Whether expr reads a column from the given scope depth.
export pure references_depth(expr: FExpr, depth: Int) -> Bool {
  match expr {
    FLiteral(_) => false,
    FBoolean(_) => false,
    FParameter(_) => false,
    FColumn(d, _, _, _) => d == depth,
    FUnary(_, inner, _, _) => references_depth(inner, depth),
    FCollate(inner, _) => references_depth(inner, depth),
    FCompare(_, left, right, _, _, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FIs(left, right, _, _, _, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FIsTruth(left, _, _, _, _) => references_depth(left, depth),
    FBoolOf(left, _, _) => references_depth(left, depth),
    FLogical(left, right, _, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FArith(_, left, right, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FBetween(subject, low, high, _, _, _, _, _, _, _) => references_depth(subject, depth) or references_depth(low, depth) or references_depth(high, depth),
    FInList(subject, items, _, _, _, _, _) => {
      if references_depth(subject, depth) { return true }
      for item in items {
        if references_depth(item, depth) { return true }
      }
      false
    },
    FCase(_, conditions, results, _, otherwise, _, _) => {
      for condition in conditions {
        if references_depth(condition, depth) { return true }
      }
      for result in results {
        if references_depth(result, depth) { return true }
      }
      references_depth(otherwise, depth)
    },
    FCast(inner, _, _) => references_depth(inner, depth),
  }
}

pure flip_comparison(op: ast.BinaryOp) -> ast.BinaryOp {
  match op {
    ast.Less => ast.Greater,
    ast.LessEqual => ast.GreaterEqual,
    ast.Greater => ast.Less,
    ast.GreaterEqual => ast.LessEqual,
    else => op,
  }
}

pure conjunct_comparisons(expr: FExpr) -> List[InnerComparison]? {
  match expr {
    FCompare(op, left, right, affinity, collation, _, _) => {
      let left_inner = match left {
        FColumn(0, position, _, _) => {
          let found: Int? = position
          found
        },
        else => null,
      }
      if left_inner != null {
        if references_depth(right, 0) { return null }
        return [InnerComparison(column: left_inner ?? -1, op: op, affinity: affinity, collation: collation, outer: right)]
      }
      let right_inner = match right {
        FColumn(0, position, _, _) => {
          let found: Int? = position
          found
        },
        else => null,
      }
      if right_inner != null {
        if references_depth(left, 0) { return null }
        return [InnerComparison(column: right_inner ?? -1, op: flip_comparison(op), affinity: affinity, collation: collation, outer: left)]
      }
      null
    },
    FLogical(left, right, is_and, _, _) => {
      if !is_and { return null }
      let left_opt = conjunct_comparisons(left)
      if left_opt == null { return null }
      let right_opt = conjunct_comparisons(right)
      if right_opt == null { return null }
      let left_list = left_opt
      let right_list = right_opt
      return left_list + right_list
    },
    else => null,
  }
}

## Extracts an AND chain of comparisons between an inner row column (depth 0) and outer operands, or null when the filter has any other shape.
export pure extract_inner_comparisons(expr: FExpr) -> List[InnerComparison]? {
  conjunct_comparisons(expr)
}

## The scope column index when expr is directly a depth-0 column reference, else null.
export pure depth0_column(expr: FExpr) -> Int? {
  match expr {
    FColumn(0, position, _, _) => {
      let found: Int? = position
      found
    },
    else => null,
  }
}

## Evaluates one comparison operator after applying comparison affinity and collation, matching FCompare evaluation.
export pure compare_condition(affinity_kind: value.Affinity, op: ast.BinaryOp, left: value.Value, right: value.Value, collation: value.Collation) -> value.Truth {
  value_compare.compare_truth_with_affinity(affinity_kind, comparison_operator(op), left, right, collation)
}
