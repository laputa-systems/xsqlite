##! Compiled expression evaluator for hot per-row paths. compile translates a supported expression subset into a tree with columns resolved to scope depths and positions and comparison affinities, collations and explicit-collation metadata fixed; eval runs that tree over split rows with no environment allocation or name resolution. Unsupported nodes compile to null and callers fall back to rel_expr.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.operators.sort
use src.rel.query.subquery as subquery
use src.rel.value.affinity as value_affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number

## A precomputed IN subquery key set: the comparison affinity and collation the membership was built under, the right operand's affinity and collation used to re-derive them, and the encoded key set.
export type InMembership = {affinity: value.Affinity, collation: value.Collation, column_affinity: value.Affinity, column_collation: value.Collation, keys: Map[Bool], has_null: Bool, row_count: Int}

## A non-correlated scalar subquery value computed at compile time with the affinity of its result column.
export type ScalarValue = {value: value.Value, affinity: value.Affinity}

## What fast_expr needs to know about one subquery entry at marker index: an IN key set or a precomputed scalar value.
export enum SubqueryBinding { BindingIn(InMembership), BindingScalar(ScalarValue) }

## A flattened compiled-expression node. Children are indices into the node list so evaluating a row walks ints instead of copying nested expression trees.
export enum FlatNode {
  FLit(value.Value),
  FLitTyped(value.Value, value.Affinity),
  FCol(Int, Int),
  FParam(Int),
  FColConst(ast.BinaryOp, Int, Int, value.Affinity, value.Collation, value.Value),
  FColIsNull(Int, Int, Bool),
  FLogical(List[Int], Bool),
  FUnaryOp(ast.UnaryOp, Int),
  FCollateNode(Int),
  FCompareNode(ast.BinaryOp, Int, Int, value.Affinity, value.Collation),
  FIsNode(Int, Int, Bool, value.Affinity, value.Collation),
  FIsTruthNode(Int, Bool, Bool),
  FBoolOfNode(Int),
  FArithNode(ast.BinaryOp, Int, Int),
  FBetweenNode(Int, Int, Int, Bool, value.Affinity, value.Affinity, value.Collation, value.Collation),
  FInListNode(Int, List[Int], Bool, value.Affinity, value.Collation),
  FInSubqueryNode(Int, Bool, InMembership),
  FCaseNode(Bool, List[Int], List[Int], Bool, Int),
  FCastNode(Int, Bytes, value.Affinity),
}

## A flattened compiled expression: nodes holds post-order nodes and root is the final node index.
export type FlatExpr = {nodes: List[FlatNode], root: Int}

type FlatBuild = {nodes: List[FlatNode], index: Int}

## A compiled expression node over an expression subset.
export enum FExpr {
  FLiteral(value.Value),
  FLitAffinity(value.Value, value.Affinity),
  FBoolean(Bool),
  FParameter(Int),
  FColumn(Int, Int, value.Affinity, Str?),
  FColumnConst(ast.BinaryOp, Int, Int, value.Affinity, value.Collation, value.Value),
  FColumnIsNull(Int, Int, Bool),
  FUnary(ast.UnaryOp, FExpr, Str?, Bool),
  FCollate(FExpr, Str),
  FCompare(ast.BinaryOp, FExpr, FExpr, value.Affinity, value.Collation, Str?, Bool),
  FIs(FExpr, FExpr, Bool, value.Affinity, value.Collation, Str?, Bool),
  FIsTruth(FExpr, Bool, Bool, Str?, Bool),
  FBoolOf(FExpr, Str?, Bool),
  FLogicalChain(List[FExpr], Bool, Str?, Bool),
  FArith(ast.BinaryOp, FExpr, FExpr, Str?, Bool),
  FBetween(FExpr, FExpr, FExpr, Bool, value.Affinity, value.Affinity, value.Collation, value.Collation, Str?, Bool),
  FInList(FExpr, List[FExpr], Bool, value.Affinity, value.Collation, Str?, Bool),
  FInSubquery(FExpr, Bool, InMembership, Str?, Bool),
  FCase(Bool, List[FExpr], List[FExpr], Bool, FExpr, Str?, Bool),
  FCast(FExpr, Bytes, value.Affinity),
}

type FoundColumn = {depth: Int, position: Int, column: relation.ScopeColumn}
type CompiledNode = {expr: FExpr, syn: Str?, truth: Int?}

pure ascii_fold(text: Str) -> Str {
  let lowered = text.lower()
  if lowered == text { return text }
  let n = text.byte_len()
  var i = 0
  while i < n {
    if (text.byte_at(i) ?? 0) >= 128 { return bytes.from_text(text).lower().utf8() ?? text }
    i += 1
  }
  lowered
}

pure ident_eq(left: Str, right: Str) -> Bool {
  if left == right { return true }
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
  ident_eq(name, "rowid") or ident_eq(name, "_rowid_") or ident_eq(name, "oid")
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

## The comparison affinity of a pair with SQLite's unknown-affinity rule: a known affinity wins over NoAffinity.
export pure compare_pair_affinity(left: value.Affinity, right: value.Affinity) -> value.Affinity {
  if is_known_affinity(left) and is_known_affinity(right) {
    if is_numeric_affinity(left) or is_numeric_affinity(right) { value.NumericAffinity } else { value.BlobAffinity }
  } else if is_known_affinity(left) { left } else { right }
}

pure effective_in_collation(left_collation: Str?, right_collation: value.Collation) -> value.Collation? {
  if left_collation != null { return parse_collation_opt(left_collation ?? "") }
  parse_collation_opt(collation_name(right_collation))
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

pure first_syn(first: Str?, second: Str?) -> Str? {
  if first != null { return first }
  second
}

pure is_text_value(item: value.Value) -> Bool {
  match item {
    value.SqlText(_) => true,
    else => false,
  }
}

pure needs_affinity_pair(affinity_kind: value.Affinity, left: value.Value, right: value.Value) -> Bool {
  match affinity_kind {
    value.NumericAffinity => is_text_value(left) or is_text_value(right),
    value.IntegerAffinity => is_text_value(left) or is_text_value(right),
    value.RealAffinity => is_text_value(left) or is_text_value(right),
    value.TextAffinity => {
      let left_text = is_text_value(left)
      let right_text = is_text_value(right)
      if left_text or right_text {
        !(left_text and right_text)
      } else {
        false
      }
    },
    else => false,
  }
}

pure compare_order(left: value.Value, right: value.Value, collation: value.Collation) -> Int {
  match left {
    value.SqlInt(li) => match right {
      value.SqlInt(ri) => if li < ri { -1 } else if li > ri { 1 } else { 0 },
      value.SqlReal(_) => value_compare.compare_values(left, right, collation),
      else => -1,
    },
    value.SqlReal(lr) => match right {
      value.SqlInt(_) => value_compare.compare_values(left, right, collation),
      value.SqlReal(rr) => if lr < rr { -1 } else if lr > rr { 1 } else { 0 },
      else => -1,
    },
    value.SqlText(ld) => match right {
      value.SqlText(rd) => value_compare.collate(collation, ld, rd),
      value.SqlBlob(_) => -1,
      else => 1,
    },
    value.SqlNull => match right {
      value.SqlNull => 0,
      else => -1,
    },
    value.SqlBlob(_) => value_compare.compare_values(left, right, collation),
  }
}

pure compare_truth_fast(affinity_kind: value.Affinity, op: ast.BinaryOp, left_in: value.Value, right_in: value.Value, collation: value.Collation) -> value.Truth {
  var fast_order = 0
  var fast = false
  match left_in {
    value.SqlNull => { return value.IsUnknown },
    value.SqlInt(li) => match right_in {
      value.SqlNull => { return value.IsUnknown },
      value.SqlInt(ri) => {
        fast_order = if li < ri { -1 } else if li > ri { 1 } else { 0 }
        fast = true
      },
      value.SqlReal(rr) => {
        if number.real_is_nan(rr) { return value.IsUnknown }
        fast_order = value_compare.compare_values(left_in, right_in, collation)
        fast = true
      },
      value.SqlBlob(_) => {
        fast_order = -1
        fast = true
      },
      else => {},
    },
    value.SqlReal(lr) => match right_in {
      value.SqlNull => { return value.IsUnknown },
      value.SqlReal(rr) => {
        if number.real_is_nan(lr) or number.real_is_nan(rr) { return value.IsUnknown }
        fast_order = if lr < rr { -1 } else if lr > rr { 1 } else { 0 }
        fast = true
      },
      value.SqlInt(_) => {
        if number.real_is_nan(lr) { return value.IsUnknown }
        fast_order = value_compare.compare_values(left_in, right_in, collation)
        fast = true
      },
      value.SqlBlob(_) => {
        if number.real_is_nan(lr) { return value.IsUnknown }
        fast_order = -1
        fast = true
      },
      else => {},
    },
    value.SqlText(ld) => match right_in {
      value.SqlNull => { return value.IsUnknown },
      value.SqlText(rd) => {
        if !is_numeric_affinity(affinity_kind) {
          fast_order = value_compare.collate(collation, ld, rd)
          fast = true
        }
      },
      else => {},
    },
    value.SqlBlob(ld) => match right_in {
      value.SqlNull => { return value.IsUnknown },
      value.SqlBlob(rd) => {
        fast_order = value_compare.compare_values(left_in, right_in, collation)
        fast = true
      },
      value.SqlInt(_) => {
        fast_order = 1
        fast = true
      },
      value.SqlReal(rr) => {
        if number.real_is_nan(rr) { return value.IsUnknown }
        fast_order = 1
        fast = true
      },
      else => {},
    },
  }
  if fast {
    return match op {
      ast.Less => if fast_order < 0 { value.IsTrue } else { value.IsFalse },
      ast.LessEqual => if fast_order <= 0 { value.IsTrue } else { value.IsFalse },
      ast.Greater => if fast_order > 0 { value.IsTrue } else { value.IsFalse },
      ast.GreaterEqual => if fast_order >= 0 { value.IsTrue } else { value.IsFalse },
      ast.NotEqual => if fast_order != 0 { value.IsTrue } else { value.IsFalse },
      else => if fast_order == 0 { value.IsTrue } else { value.IsFalse },
    }
  }
  var left = left_in
  var right = right_in
  let left_text = match left {
    value.SqlText(_) => true,
    else => false,
  }
  let right_text = match right {
    value.SqlText(_) => true,
    else => false,
  }
  var convert = false
  match affinity_kind {
    value.NumericAffinity => convert = left_text or right_text,
    value.IntegerAffinity => convert = left_text or right_text,
    value.RealAffinity => convert = left_text or right_text,
    value.TextAffinity => convert = if left_text or right_text { !(left_text and right_text) } else { false },
    else => convert = false,
  }
  if convert {
    let pair = value_affinity.comparison_pair(affinity_kind, left, right)
    left = pair.left
    right = pair.right
  }
  match left {
    value.SqlNull => { return value.IsUnknown },
    value.SqlReal(real_value) => { if number.real_is_nan(real_value) { return value.IsUnknown } },
    else => {},
  }
  match right {
    value.SqlNull => { return value.IsUnknown },
    value.SqlReal(real_value) => { if number.real_is_nan(real_value) { return value.IsUnknown } },
    else => {},
  }
  var order = 0
  match left {
    value.SqlInt(li) => match right {
      value.SqlInt(ri) => { order = if li < ri { -1 } else if li > ri { 1 } else { 0 } },
      else => { order = compare_order(left, right, collation) },
    },
    value.SqlReal(lr) => match right {
      value.SqlReal(rr) => { order = if lr < rr { -1 } else if lr > rr { 1 } else { 0 } },
      else => { order = compare_order(left, right, collation) },
    },
    else => { order = compare_order(left, right, collation) },
  }
  let holds = match op {
    ast.Less => order < 0,
    ast.LessEqual => order <= 0,
    ast.Greater => order > 0,
    ast.GreaterEqual => order >= 0,
    ast.NotEqual => order != 0,
    else => order == 0,
  }
  if holds { value.IsTrue } else { value.IsFalse }
}

pure holds_truth(op: ast.BinaryOp, order: Int) -> value.Truth {
  let holds = match op {
    ast.Less => order < 0,
    ast.LessEqual => order <= 0,
    ast.Greater => order > 0,
    ast.GreaterEqual => order >= 0,
    ast.NotEqual => order != 0,
    else => order == 0,
  }
  if holds { value.IsTrue } else { value.IsFalse }
}

pure compare_column_literal(op: ast.BinaryOp, affinity_kind: value.Affinity, collation: value.Collation, left_value: value.Value, right_value: value.Value) -> value.Truth {
  var order = 0
  var fast = false
  match left_value {
    value.SqlNull => { return value.IsUnknown },
    value.SqlInt(li) => match right_value {
      value.SqlInt(ri) => {
        order = if li < ri { -1 } else if li > ri { 1 } else { 0 }
        fast = true
      },
      else => {},
    },
    value.SqlReal(lr) => {
      if lr != lr { return value.IsUnknown }
      match right_value {
        value.SqlReal(rr) => {
          if rr != rr { return value.IsUnknown }
          order = if lr < rr { -1 } else if lr > rr { 1 } else { 0 }
          fast = true
        },
        else => {},
      }
    },
    else => {},
  }
  if fast {
    return match op {
      ast.Less => if order < 0 { value.IsTrue } else { value.IsFalse },
      ast.LessEqual => if order <= 0 { value.IsTrue } else { value.IsFalse },
      ast.Greater => if order > 0 { value.IsTrue } else { value.IsFalse },
      ast.GreaterEqual => if order >= 0 { value.IsTrue } else { value.IsFalse },
      ast.NotEqual => if order != 0 { value.IsTrue } else { value.IsFalse },
      else => if order == 0 { value.IsTrue } else { value.IsFalse },
    }
  }
  compare_truth_fast(affinity_kind, op, left_value, right_value, collation)
}

pure is_equal_raw(left_in: value.Value, right_in: value.Value, collation: value.Collation) -> Bool {
  let left = match left_in {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { left_in },
    else => left_in,
  }
  let right = match right_in {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { right_in },
    else => right_in,
  }
  match left {
    value.SqlNull => return match right {
      value.SqlNull => true,
      else => false,
    },
    else => {},
  }
  match right {
    value.SqlNull => return false,
    else => {},
  }
  compare_order(left, right, collation) == 0
}

pure is_equal_fast(affinity_kind: value.Affinity, left_in: value.Value, right_in: value.Value, collation: value.Collation) -> Bool {
  if needs_affinity_pair(affinity_kind, left_in, right_in) {
    let pair = value_affinity.comparison_pair(affinity_kind, left_in, right_in)
    return is_equal_raw(pair.left, pair.right, collation)
  }
  is_equal_raw(left_in, right_in, collation)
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
    FLitAffinity(_, affinity) => affinity,
    FBoolean(_) => value.NoAffinity,
    FParameter(_) => value.NoAffinity,
    FColumn(_, _, affinity, _) => affinity,
    FColumnConst(_, _, _, _, _, _) => value.NoAffinity,
    FColumnIsNull(_, _, _) => value.NoAffinity,
    FUnary(_, _, _, _) => value.NoAffinity,
    FCollate(inner, _) => affinity_of(inner),
    FCompare(_, _, _, _, _, _, _) => value.NoAffinity,
    FIs(_, _, _, _, _, _, _) => value.NoAffinity,
    FIsTruth(_, _, _, _, _) => value.NoAffinity,
    FBoolOf(_, _, _) => value.NoAffinity,
    FLogicalChain(_, _, _, _) => value.NoAffinity,
    FArith(_, _, _, _, _) => value.NoAffinity,
    FBetween(_, _, _, _, _, _, _, _, _, _) => value.NoAffinity,
    FInList(_, _, _, _, _, _, _) => value.NoAffinity,
    FInSubquery(_, _, _, _, _) => value.NoAffinity,
    FCase(_, _, _, _, _, _, _) => value.NoAffinity,
    FCast(_, _, target) => target,
  }
}

pure collation_of(expr: FExpr) -> Str? {
  match expr {
    FLiteral(_) => null,
    FLitAffinity(_, _) => null,
    FBoolean(_) => null,
    FParameter(_) => null,
    FColumn(_, _, _, collation) => collation,
    FColumnConst(_, _, _, _, _, _) => null,
    FColumnIsNull(_, _, _) => null,
    FUnary(_, _, collation, _) => collation,
    FCollate(_, name) => name,
    FCompare(_, _, _, _, _, meta, _) => meta,
    FIs(_, _, _, _, _, meta, _) => meta,
    FIsTruth(_, _, _, meta, _) => meta,
    FBoolOf(_, meta, _) => meta,
    FLogicalChain(_, _, meta, _) => meta,
    FArith(_, _, _, meta, _) => meta,
    FBetween(_, _, _, _, _, _, _, _, meta, _) => meta,
    FInList(_, _, _, _, _, meta, _) => meta,
    FInSubquery(_, _, _, meta, _) => meta,
    FCase(_, _, _, _, _, meta, _) => meta,
    FCast(inner, _, _) => collation_of(inner),
  }
}

pure explicit_of(expr: FExpr) -> Bool {
  match expr {
    FLiteral(_) => false,
    FLitAffinity(_, _) => false,
    FBoolean(_) => false,
    FParameter(_) => false,
    FColumn(_, _, _, _) => false,
    FColumnConst(_, _, _, _, _, _) => false,
    FColumnIsNull(_, _, _) => false,
    FUnary(_, _, _, explicit) => explicit,
    FCollate(_, _) => true,
    FCompare(_, _, _, _, _, _, explicit) => explicit,
    FIs(_, _, _, _, _, _, explicit) => explicit,
    FIsTruth(_, _, _, _, explicit) => explicit,
    FBoolOf(_, _, explicit) => explicit,
    FLogicalChain(_, _, _, explicit) => explicit,
    FArith(_, _, _, _, explicit) => explicit,
    FBetween(_, _, _, _, _, _, _, _, _, explicit) => explicit,
    FInList(_, _, _, _, _, _, explicit) => explicit,
    FInSubquery(_, _, _, _, explicit) => explicit,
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
  let allow_rowid_name = is_rowid_name(reference.name)
  var depth = 0
  while depth < scopes.len() {
    let scope = scopes[depth]
    var real_index = -1
    var real_count = 0
    var rowid_index = -1
    var rowid_count = 0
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
          if allow_rowid_name or ident_eq(column.name, reference.name) {
            rowid_count += 1
            rowid_index = index
          }
        } else if ident_eq(column.name, reference.name) {
          real_count += 1
          real_index = index
        }
      }
      index += 1
    }
    if real_count == 1 {
      let found: FoundColumn? = FoundColumn(depth: depth, position: real_index, column: scope.columns[real_index])
      return found
    }
    if real_count > 1 { return null }
    if rowid_count == 1 {
      let found: FoundColumn? = FoundColumn(depth: depth, position: rowid_index, column: scope.columns[rowid_index])
      return found
    }
    if rowid_count > 1 { return null }
    depth += 1
  }
  null
}

pure compile_marker(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  let scalar = subquery.scalar_marker(expr)
  if scalar != null {
    let sinfo = scalar ?? subquery.ScalarMarker(index: 0, affinity: value.NoAffinity, width: 1)
    if sinfo.width != 1 { return null }
    if sinfo.index < 0 or sinfo.index >= subqueries.len() { return null }
    let scalar_binding = subqueries[sinfo.index]
    if scalar_binding == null { return null }
    let chosen = scalar_binding ?? BindingScalar(ScalarValue(value: value.SqlNull, affinity: value.NoAffinity))
    match chosen {
      BindingScalar(sv) => {
        if sv.affinity != sinfo.affinity { return null }
        let out: CompiledNode? = CompiledNode(expr: FLitAffinity(sv.value, sv.affinity), syn: null, truth: null)
        return out
      },
      else => { return null },
    }
  }
  let marker = subquery.in_marker(expr)
  if marker == null { return null }
  let info = marker ?? subquery.InMarker(subject: ast.Literal(value.SqlNull), index: 0, negated: false, collation: null)
  if info.index < 0 or info.index >= subqueries.len() { return null }
  let binding_opt = subqueries[info.index]
  if binding_opt == null { return null }
  let in_binding = binding_opt ?? BindingIn(InMembership(affinity: value.NoAffinity, collation: value.Binary, column_affinity: value.NoAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0))
  var membership_opt: InMembership? = null
  match in_binding {
    BindingIn(m) => { membership_opt = m },
    else => {},
  }
  if membership_opt == null { return null }
  let membership = membership_opt ?? InMembership(affinity: value.NoAffinity, collation: value.Binary, column_affinity: value.NoAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0)
  let subject = compile_node(info.subject, scopes, subqueries)
  if subject == null { return null }
  let s = subject ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let affinity_kind = compare_pair_affinity(affinity_of(s.expr), membership.column_affinity)
  if affinity_kind != membership.affinity { return null }
  let collation_opt = effective_in_collation(collation_of(s.expr), membership.column_collation)
  if collation_opt == null { return null }
  let collation_kind = collation_opt ?? value.Binary
  if collation_kind != membership.collation { return null }
  let meta = info.collation
  let out: CompiledNode? = CompiledNode(expr: FInSubquery(s.expr, info.negated, membership, meta, meta != null), syn: meta, truth: null)
  out
}

pure compile_node(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  match expr {
    ast.Literal(item) => CompiledNode(expr: FLiteral(item), syn: null, truth: always_truth(expr)),
    ast.Boolean(flag) => CompiledNode(expr: FBoolean(flag), syn: null, truth: always_truth(expr)),
    ast.Parameter(index) => CompiledNode(expr: FParameter(index), syn: null, truth: null),
    ast.Column(reference) => {
      let found = find_column(reference, scopes)
      if found != null {
        let info = found ?? FoundColumn(depth: 0, position: 0, column: relation.ScopeColumn(source: null, name: "", affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: true))
        let collation_text: Str? = if info.column.rowid { null } else { collation_name(info.column.collation) }
        let out: CompiledNode? = CompiledNode(expr: FColumn(info.depth, info.position, info.column.affinity, collation_text), syn: null, truth: null)
        out
      } else if reference.double_quoted and reference.table == null and reference.schema == null {
        let out: CompiledNode? = CompiledNode(expr: FLiteral(value.SqlText(bytes.from_text(reference.name))), syn: null, truth: null)
        out
      } else {
        null
      }
    },
    ast.Cast(inner, declared) => {
      let child = compile_node(inner, scopes, subqueries)
      if child == null { return null }
      let c = child ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let declared_bytes = bytes.from_text(declared)
      let target = value_affinity.affinity_from_declared_type(declared_bytes)
      let out: CompiledNode? = CompiledNode(expr: FCast(c.expr, declared_bytes, target), syn: c.syn, truth: always_truth(expr))
      out
    },
    ast.Collate(inner, name) => {
      let parsed = parse_collation_opt(name)
      if parsed == null { return null }
      let child = compile_node(inner, scopes, subqueries)
      if child == null { return null }
      let c = child ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let out: CompiledNode? = CompiledNode(expr: FCollate(c.expr, name), syn: name, truth: always_truth(expr))
      out
    },
    ast.Unary(op, inner) => {
      let child = compile_node(inner, scopes, subqueries)
      if child == null { return null }
      let c = child ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let inner_expr = c.expr
      let inner_explicit = explicit_of(inner_expr)
      let inner_coll = collation_of(inner_expr)
      let built = match op {
        ast.Identity => FUnary(op, inner_expr, inner_coll, inner_explicit),
        else => {
          let meta: Str? = if inner_explicit { inner_coll } else { null }
          FUnary(op, inner_expr, meta, meta != null)
        },
      }
      let out: CompiledNode? = CompiledNode(expr: built, syn: c.syn, truth: always_truth(expr))
      out
    },
    ast.Binary(op, left, right) => compile_binary(op, left, right, scopes, expr, subqueries),
    ast.Between(range) => {
      let subject = compile_node(range.subject, scopes, subqueries)
      if subject == null { return null }
      let low = compile_node(range.low, scopes, subqueries)
      if low == null { return null }
      let high = compile_node(range.high, scopes, subqueries)
      if high == null { return null }
      let s = subject ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let l = low ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let h = high ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
      let low_coll = resolve_compare_meta(s.expr, l.expr)
      if low_coll == null { return null }
      let high_coll = resolve_compare_meta(s.expr, h.expr)
      if high_coll == null { return null }
      let meta = first_syn(s.syn, first_syn(l.syn, h.syn))
      let out: CompiledNode? = CompiledNode(expr: FBetween(s.expr, l.expr, h.expr, range.negated, compare_affinity(affinity_of(s.expr), affinity_of(l.expr)), compare_affinity(affinity_of(s.expr), affinity_of(h.expr)), low_coll ?? value.Binary, high_coll ?? value.Binary, meta, meta != null), syn: meta, truth: always_truth(expr))
      out
    },
    ast.In(test) => match test.source {
      ast.InList(items) => {
        if is_row_value(test.subject) { return null }
        let subject = compile_node(test.subject, scopes, subqueries)
        if subject == null { return null }
        let s = subject ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
        var compiled_items: List[FExpr] = []
        var syn: Str? = s.syn
        for item in items {
          let compiled = compile_node(item, scopes, subqueries)
          if compiled == null { return null }
          let item_node = compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
          if syn == null and item_node.syn != null { syn = item_node.syn }
          compiled_items += [item_node.expr]
        }
        if compiled_items.len() == 0 {
          if test.negated {
            let out: CompiledNode? = CompiledNode(expr: FLiteral(value.SqlInt(1)), syn: syn, truth: always_truth(expr))
            out
          } else {
            let out: CompiledNode? = CompiledNode(expr: FLiteral(value.SqlInt(0)), syn: syn, truth: always_truth(expr))
            out
          }
        } else {
          let meta = syn
          let subject_coll = collation_of(s.expr)
          let collation_kind: value.Collation? = if subject_coll != null { parse_collation_opt(subject_coll ?? "") } else { let out: value.Collation? = value.Binary; out }
          if collation_kind == null { return null }
          let out: CompiledNode? = CompiledNode(expr: FInList(s.expr, compiled_items, test.negated, affinity_of(s.expr), collation_kind ?? value.Binary, meta, meta != null), syn: meta, truth: always_truth(expr))
          out
        }
      },
      else => null,
    },
    ast.Case(node) => {
      var has_subject = false
      var subject_expr: FExpr? = null
      var syn: Str? = null
      if node.subject != null {
        let subject_compiled = compile_node(node.subject ?? ast.Literal(value.SqlNull), scopes, subqueries)
        if subject_compiled == null { return null }
        let s = subject_compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
        has_subject = true
        subject_expr = s.expr
        if s.syn != null { syn = s.syn }
      }
      var conditions: List[FExpr] = []
      var results: List[FExpr] = []
      for arm in node.arms {
        let cond_compiled = compile_node(arm.condition, scopes, subqueries)
        if cond_compiled == null { return null }
        let result_compiled = compile_node(arm.result, scopes, subqueries)
        if result_compiled == null { return null }
        let cn = cond_compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
        let rn = result_compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
        if syn == null and cn.syn != null { syn = cn.syn }
        if syn == null and rn.syn != null { syn = rn.syn }
        if has_subject {
          let subject_opt = subject_expr
          if subject_opt == null { return null }
          let subject = subject_opt
          let cond = cn.expr
          let collation_kind = resolve_compare_meta(subject, cond)
          if collation_kind == null { return null }
          let meta_cmp = explicit_of_pair(subject, cond)
          conditions += [FCompare(ast.Equal, subject, cond, compare_affinity(affinity_of(subject), affinity_of(cond)), collation_kind ?? value.Binary, meta_cmp, meta_cmp != null)]
        } else {
          conditions += [cn.expr]
        }
        results += [rn.expr]
      }
      var has_otherwise = false
      var otherwise_expr = FLiteral(value.SqlNull)
      if node.otherwise != null {
        let otherwise_compiled = compile_node(node.otherwise ?? ast.Literal(value.SqlNull), scopes, subqueries)
        if otherwise_compiled == null { return null }
        let on = otherwise_compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
        if syn == null and on.syn != null { syn = on.syn }
        has_otherwise = true
        otherwise_expr = on.expr
      }
      let meta = syn
      let out: CompiledNode? = CompiledNode(expr: FCase(has_subject, conditions, results, has_otherwise, otherwise_expr, meta, meta != null), syn: meta, truth: always_truth(expr))
      out
    },
    ast.Function(_) => compile_marker(expr, scopes, subqueries),
    else => null,
  }
}

pure compile_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  match op {
    ast.LogicalAnd => compile_logical_binary(true, left, right, scopes, original, subqueries),
    ast.LogicalOr => compile_logical_binary(false, left, right, scopes, original, subqueries),
    ast.Is => compile_is_binary(false, left, right, scopes, original, subqueries),
    ast.IsNot => compile_is_binary(true, left, right, scopes, original, subqueries),
    ast.Less => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.LessEqual => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.Greater => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.GreaterEqual => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.Equal => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.NotEqual => compile_comparison_binary(op, left, right, scopes, original, subqueries),
    ast.JsonExtract => null,
    ast.JsonExtractText => null,
    else => compile_arithmetic_binary(op, left, right, scopes, original, subqueries),
  }
}

pure compile_logical_binary(is_and: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  let l = compile_node(left, scopes, subqueries)
  if l == null { return null }
  let r = compile_node(right, scopes, subqueries)
  if r == null { return null }
  let ln = l ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let rn = r ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let meta = first_syn(ln.syn, rn.syn)
  let left_truth = ln.truth
  let right_truth = rn.truth
  var folded = false
  var chosen = ln
  if left_truth == 1 or right_truth == 0 {
    folded = true
    if !is_and { chosen = ln } else { chosen = rn }
  } else if right_truth == 1 or left_truth == 0 {
    folded = true
    if is_and { chosen = ln } else { chosen = rn }
  }
  if !folded {
    var items: List[FExpr] = []
    match ln.expr {
      FLogicalChain(inner, flag, _, _) => if flag == is_and { items = inner } else { items += [ln.expr] },
      else => { items += [ln.expr] },
    }
    match rn.expr {
      FLogicalChain(inner, flag, _, _) => if flag == is_and { items += inner } else { items += [rn.expr] },
      else => { items += [rn.expr] },
    }
    let out: CompiledNode? = CompiledNode(expr: FLogicalChain(items, is_and, meta, meta != null), syn: meta, truth: null)
    return out
  }
  let chosen_expr = chosen.expr
  let built = match chosen_expr {
    FLogicalChain(items, flag, _, _) => FLogicalChain(items, flag, meta, meta != null),
    else => FBoolOf(chosen_expr, meta, meta != null),
  }
  let out: CompiledNode? = CompiledNode(expr: built, syn: meta, truth: chosen.truth)
  out
}

pure compile_comparison_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  if is_row_value(left) or is_row_value(right) { return null }
  let l = compile_node(left, scopes, subqueries)
  if l == null { return null }
  let r = compile_node(right, scopes, subqueries)
  if r == null { return null }
  let ln = l ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let rn = r ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let collation_kind = resolve_compare_meta(ln.expr, rn.expr)
  if collation_kind == null { return null }
  let meta = explicit_of_pair(ln.expr, rn.expr)
  let syn = first_syn(ln.syn, rn.syn)
  let cmp_affinity = compare_affinity(affinity_of(ln.expr), affinity_of(rn.expr))
  if meta == null {
    match ln.expr {
      FColumn(depth, position, _, _) => match rn.expr {
        FLiteral(item) => match item {
          value.SqlInt(_) => {
            let out: CompiledNode? = CompiledNode(expr: FColumnConst(op, depth, position, cmp_affinity, collation_kind ?? value.Binary, item), syn: syn, truth: always_truth(original))
            return out
          },
          value.SqlReal(_) => {
            let out: CompiledNode? = CompiledNode(expr: FColumnConst(op, depth, position, cmp_affinity, collation_kind ?? value.Binary, item), syn: syn, truth: always_truth(original))
            return out
          },
          else => {},
        },
        else => {},
      },
      else => {},
    }
  }
  let out: CompiledNode? = CompiledNode(expr: FCompare(op, ln.expr, rn.expr, cmp_affinity, collation_kind ?? value.Binary, meta, meta != null), syn: syn, truth: always_truth(original))
  out
}

pure compile_is_binary(negated: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  let flag = truth_literal(right)
  if flag != null {
    let l = compile_node(left, scopes, subqueries)
    if l == null { return null }
    let ln = l ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
    let meta: Str? = if explicit_of(ln.expr) { collation_of(ln.expr) } else { null }
    let out: CompiledNode? = CompiledNode(expr: FIsTruth(ln.expr, flag ?? false, negated, meta, meta != null), syn: ln.syn, truth: always_truth(original))
    out
  } else {
    if is_row_value(left) or is_row_value(right) { return null }
    let l = compile_node(left, scopes, subqueries)
    if l == null { return null }
    let r = compile_node(right, scopes, subqueries)
    if r == null { return null }
    let ln = l ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
    let rn = r ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
    let collation_kind = resolve_compare_meta(ln.expr, rn.expr)
    if collation_kind == null { return null }
    let meta = explicit_of_pair(ln.expr, rn.expr)
    let syn = first_syn(ln.syn, rn.syn)
    if meta == null {
      match rn.expr {
        FLiteral(value.SqlNull) => match ln.expr {
          FColumn(depth, position, _, _) => {
            let out: CompiledNode? = CompiledNode(expr: FColumnIsNull(depth, position, negated), syn: syn, truth: always_truth(original))
            return out
          },
          else => {},
        },
        else => {},
      }
      match ln.expr {
        FLiteral(value.SqlNull) => match rn.expr {
          FColumn(depth, position, _, _) => {
            let out: CompiledNode? = CompiledNode(expr: FColumnIsNull(depth, position, negated), syn: syn, truth: always_truth(original))
            return out
          },
          else => {},
        },
        else => {},
      }
    }
    let out: CompiledNode? = CompiledNode(expr: FIs(ln.expr, rn.expr, negated, compare_affinity(affinity_of(ln.expr), affinity_of(rn.expr)), collation_kind ?? value.Binary, meta, meta != null), syn: syn, truth: always_truth(original))
    out
  }
}

pure compile_arithmetic_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[SubqueryBinding?]) -> CompiledNode? {
  if is_row_value(left) or is_row_value(right) { return null }
  let l = compile_node(left, scopes, subqueries)
  if l == null { return null }
  let r = compile_node(right, scopes, subqueries)
  if r == null { return null }
  let ln = l ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let rn = r ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let meta = explicit_of_pair(ln.expr, rn.expr)
  let syn = first_syn(ln.syn, rn.syn)
  let out: CompiledNode? = CompiledNode(expr: FArith(op, ln.expr, rn.expr, meta, meta != null), syn: syn, truth: always_truth(original))
  out
}

pure constant_fexpr(expr: FExpr) -> Bool {
  match expr {
    FLiteral(_) => true,
    FLitAffinity(_, _) => false,
    FBoolean(_) => true,
    FParameter(_) => false,
    FColumn(_, _, _, _) => false,
    FColumnConst(_, _, _, _, _, _) => false,
    FColumnIsNull(_, _, _) => false,
    FUnary(_, inner, _, _) => constant_fexpr(inner),
    FCollate(inner, _) => constant_fexpr(inner),
    FCompare(_, left, right, _, _, _, _) => constant_fexpr(left) and constant_fexpr(right),
    FIs(left, right, _, _, _, _, _) => constant_fexpr(left) and constant_fexpr(right),
    FIsTruth(left, _, _, _, _) => constant_fexpr(left),
    FBoolOf(left, _, _) => constant_fexpr(left),
    FLogicalChain(items, _, _, _) => {
      for item in items {
        if !constant_fexpr(item) { return false }
      }
      true
    },
    FArith(_, left, right, _, _) => constant_fexpr(left) and constant_fexpr(right),
    FBetween(subject, low, high, _, _, _, _, _, _, _) => constant_fexpr(subject) and constant_fexpr(low) and constant_fexpr(high),
    FInList(subject, items, _, _, _, _, _) => {
      if !constant_fexpr(subject) { return false }
      for item in items {
        if !constant_fexpr(item) { return false }
      }
      true
    },
    FInSubquery(_, _, _, _, _) => false,
    FCase(_, conditions, results, has_otherwise, otherwise, _, _) => {
      for condition in conditions {
        if !constant_fexpr(condition) { return false }
      }
      for result in results {
        if !constant_fexpr(result) { return false }
      }
      if has_otherwise and !constant_fexpr(otherwise) { return false }
      true
    },
    FCast(inner, _, _) => constant_fexpr(inner),
  }
}

pure fold_fexpr(expr: FExpr) -> FExpr {
  if constant_fexpr(expr) {
    return FLiteral(eval(expr, [], []))
  }
  match expr {
    FUnary(op, inner, meta, explicit) => FUnary(op, fold_fexpr(inner), meta, explicit),
    FCollate(inner, name) => FCollate(fold_fexpr(inner), name),
    FArith(op, left, right, meta, explicit) => FArith(op, fold_fexpr(left), fold_fexpr(right), meta, explicit),
    FCast(inner, declared, affinity) => FCast(fold_fexpr(inner), declared, affinity),
    FLogicalChain(items, is_and, meta, explicit) => {
      var folded: List[FExpr] = []
      for item in items {
        folded += [fold_fexpr(item)]
      }
      FLogicalChain(folded, is_and, meta, explicit)
    },
    FCompare(op, left, right, affinity, collation, meta, explicit) => FCompare(op, fold_fexpr(left), fold_fexpr(right), affinity, collation, meta, explicit),
    FInList(subject, items, negated, affinity, collation, meta, explicit) => {
      var folded: List[FExpr] = []
      for item in items {
        folded += [fold_fexpr(item)]
      }
      FInList(fold_fexpr(subject), folded, negated, affinity, collation, meta, explicit)
    },
    else => expr,
  }
}

## Compiles expr for scopes into a fast tree, or null when any node is outside the supported subset.
export pure compile(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[SubqueryBinding?]) -> FExpr? {
  let compiled = compile_node(expr, scopes, subqueries)
  if compiled == null { return null }
  let node = compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let out: FExpr? = fold_fexpr(node.expr)
  out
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

pure membership_truth(subject_value: value.Value, membership: InMembership, negated: Bool) -> value.Truth {
  let converted = value_affinity.comparison_pair(membership.affinity, subject_value, subject_value).left
  let converted_null = match converted {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
  var base_truth = value.IsFalse
  if converted_null {
    if membership.row_count > 0 { base_truth = value.IsUnknown }
  } else {
    let key = sort.value_key(converted, membership.collation)
    match membership.keys.get(key) {
      Ok(_) => { base_truth = value.IsTrue },
      Err(_) => { if membership.has_null { base_truth = value.IsUnknown } },
    }
  }
  if negated { arithmetic.not_truth(base_truth) } else { base_truth }
}

pure eval_operand(expr: FExpr, rows: List[List[value.Value]], parameters: List[value.Value]) -> value.Value {
  match expr {
    FLiteral(item) => item,
    FColumn(depth, position, _, _) => rows[depth][position],
    else => eval(expr, rows, parameters),
  }
}

## Evaluates a compiled expression over split rows and parameters. Columns index rows[depth][position].
export pure eval(expr: FExpr, rows: List[List[value.Value]], parameters: List[value.Value]) -> value.Value {
  match expr {
    FLiteral(item) => item,
    FLitAffinity(item, _) => item,
    FBoolean(flag) => if flag { value.SqlInt(1) } else { value.SqlInt(0) },
    FParameter(index) => if index >= 1 and index <= parameters.len() { parameters[index - 1] } else { value.SqlNull },
    FColumn(depth, position, _, _) => rows[depth][position],
    FColumnConst(op, depth, position, affinity, collation, literal_item) => truth_value(compare_column_literal(op, affinity, collation, rows[depth][position], literal_item)),
    FColumnIsNull(depth, position, negated) => {
      let item = rows[depth][position]
      let isnull = match item {
        value.SqlNull => true,
        value.SqlReal(real_value) => real_value != real_value,
        else => false,
      }
      let answer = if negated { !isnull } else { isnull }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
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
      let left_value = match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      }
      let right_value = match right {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(right, rows, parameters),
      }
      truth_value(compare_truth_fast(cmp_affinity, op, left_value, right_value, cmp_collation))
    },
    FIs(left, right, negated, cmp_affinity, cmp_collation, _, _) => {
      let left_value = match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      }
      let right_value = match right {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(right, rows, parameters),
      }
      let equal = is_equal_fast(cmp_affinity, left_value, right_value, cmp_collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let left_truth = arithmetic.truth_of(match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      })
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FBoolOf(child, _, _) => truth_value(arithmetic.truth_of(eval(child, rows, parameters))),
    FLogicalChain(items, is_and, _, _) => {
      if is_and {
        var saw_unknown = false
        for item in items {
          let item_truth = eval_truth(item, rows, parameters)
          if item_truth == value.IsFalse { return value.SqlInt(0) }
          if item_truth == value.IsUnknown { saw_unknown = true }
        }
        if saw_unknown { return value.SqlNull }
        return value.SqlInt(1)
      }
      var saw_unknown = false
      for item in items {
        let item_truth = eval_truth(item, rows, parameters)
        if item_truth == value.IsTrue { return value.SqlInt(1) }
        if item_truth == value.IsUnknown { saw_unknown = true }
      }
      if saw_unknown { return value.SqlNull }
      value.SqlInt(0)
    },
    FArith(op, left, right, _, _) => {
      let left_value = match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      }
      let right_value = match right {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(right, rows, parameters),
      }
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
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      let low_value = match low {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(low, rows, parameters),
      }
      let high_value = match high {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(high, rows, parameters),
      }
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      let combined = arithmetic.and_truth(left_truth, right_truth)
      let final_truth = if negated { arithmetic.not_truth(combined) } else { combined }
      truth_value(final_truth)
    },
    FInList(subject, items, negated, cmp_affinity, cmp_collation, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let right_value = match items[index] {
          FLiteral(item) => item,
          FColumn(depth, position, _, _) => rows[depth][position],
          else => eval(items[index], rows, parameters),
        }
        let field_truth = compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation)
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
    FInSubquery(subject, negated, membership, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      truth_value(membership_truth(subject_value, membership, negated))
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
  match expr {
    FLogicalChain(items, is_and, _, _) => {
      if is_and {
        var saw_unknown = false
        for item in items {
          let item_truth = eval_truth(item, rows, parameters)
          if item_truth == value.IsFalse { return value.IsFalse }
          if item_truth == value.IsUnknown { saw_unknown = true }
        }
        if saw_unknown { return value.IsUnknown }
        return value.IsTrue
      }
      var saw_unknown = false
      for item in items {
        let item_truth = eval_truth(item, rows, parameters)
        if item_truth == value.IsTrue { return value.IsTrue }
        if item_truth == value.IsUnknown { saw_unknown = true }
      }
      if saw_unknown { return value.IsUnknown }
      value.IsFalse
    },
    FColumnConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, rows[depth][position], literal_item),
    FColumnIsNull(depth, position, negated) => {
      let item = rows[depth][position]
      let isnull = match item {
        value.SqlNull => true,
        value.SqlReal(real_value) => real_value != real_value,
        else => false,
      }
      let answer = if negated { !isnull } else { isnull }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FCompare(op, left, right, cmp_affinity, cmp_collation, _, _) => {
      let left_value = match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      }
      let right_value = match right {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(right, rows, parameters),
      }
      compare_truth_fast(cmp_affinity, op, left_value, right_value, cmp_collation)
    },
    FIs(left, right, negated, cmp_affinity, cmp_collation, _, _) => {
      let left_value = match left {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(left, rows, parameters),
      }
      let right_value = match right {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(right, rows, parameters),
      }
      let equal = is_equal_fast(cmp_affinity, left_value, right_value, cmp_collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let left_truth = eval_truth(left, rows, parameters)
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FBoolOf(child, _, _) => eval_truth(child, rows, parameters),
    FCollate(inner, _) => eval_truth(inner, rows, parameters),
    FUnary(ast.LogicalNot, inner, _, _) => {
      let inner_truth = eval_truth(inner, rows, parameters)
      if inner_truth == value.IsTrue { value.IsFalse } else if inner_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
    },
    FUnary(ast.IsNullTest, inner, _, _) => {
      let v = match inner {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(inner, rows, parameters),
      }
      let isnull = match v {
        value.SqlNull => true,
        value.SqlReal(x) => number.real_is_nan(x),
        else => false,
      }
      if isnull { value.IsTrue } else { value.IsFalse }
    },
    FUnary(ast.NotNullTest, inner, _, _) => {
      let v = match inner {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(inner, rows, parameters),
      }
      let isnull = match v {
        value.SqlNull => true,
        value.SqlReal(x) => number.real_is_nan(x),
        else => false,
      }
      if isnull { value.IsFalse } else { value.IsTrue }
    },
    FBetween(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      let low_value = match low {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(low, rows, parameters),
      }
      let high_value = match high {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(high, rows, parameters),
      }
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      var combined = value.IsUnknown
      if left_truth == value.IsFalse or right_truth == value.IsFalse {
        combined = value.IsFalse
      } else if left_truth == value.IsTrue and right_truth == value.IsTrue {
        combined = value.IsTrue
      }
      if negated {
        if combined == value.IsTrue { value.IsFalse } else if combined == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        combined
      }
    },
    FInList(subject, items, negated, cmp_affinity, cmp_collation, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let right_value = match items[index] {
          FLiteral(item) => item,
          FColumn(depth, position, _, _) => rows[depth][position],
          else => eval(items[index], rows, parameters),
        }
        let field_truth = compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation)
        if field_truth == value.IsTrue {
          matched = true
          break
        }
        if field_truth == value.IsUnknown { saw_unknown = true }
        index += 1
      }
      var base_truth = value.IsFalse
      if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
      if negated {
        if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        base_truth
      }
    },
    FInSubquery(subject, negated, membership, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => rows[depth][position],
        else => eval(subject, rows, parameters),
      }
      membership_truth(subject_value, membership, negated)
    },
    FLiteral(item) => arithmetic.truth_of(item),
    else => arithmetic.truth_of(eval(expr, rows, parameters)),
  }
}


pure null_truth_single(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

pure operand_single(expr: FExpr, row: List[value.Value], parameters: List[value.Value]) -> value.Value {
  match expr {
    FLiteral(item) => item,
    FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
    FColumnConst(op, depth, position, affinity, collation, literal_item) => truth_value(compare_column_literal(op, affinity, collation, row[position], literal_item)),
    FColumnIsNull(depth, position, negated) => {
      let item = row[position]
      let isnull = null_truth_single(item)
      truth_value(if negated { if isnull { value.IsFalse } else { value.IsTrue } } else { if isnull { value.IsTrue } else { value.IsFalse } })
    },
    FParameter(index) => if index >= 1 and index <= parameters.len() { parameters[index - 1] } else { value.SqlNull },
    else => eval_single(expr, row, parameters),
  }
}

## Evaluates a compiled expression over one already-split source row, without wrapping the row in a scope list. Only depth-0 column references are read; callers guarantee no enclosing outer rows are visible.
export pure eval_single(expr: FExpr, row: List[value.Value], parameters: List[value.Value]) -> value.Value {
  match expr {
    FLiteral(item) => item,
    FLitAffinity(item, _) => item,
    FBoolean(flag) => if flag { value.SqlInt(1) } else { value.SqlInt(0) },
    FParameter(index) => if index >= 1 and index <= parameters.len() { parameters[index - 1] } else { value.SqlNull },
    FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
    FColumnConst(op, depth, position, affinity, collation, literal_item) => truth_value(compare_column_literal(op, affinity, collation, row[position], literal_item)),
    FColumnIsNull(depth, position, negated) => {
      let isnull = null_truth_single(row[position])
      let answer = if negated { !isnull } else { isnull }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FUnary(op, inner, _, _) => {
      if op == ast.Identity {
        match inner {
          FColumn(depth, position, _, _) => {
            if depth == 0 {
              let item = row[position]
              return match item {
                value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { item },
                else => item,
              }
            }
          },
          else => {},
        }
      }
      let item = operand_single(inner, row, parameters)
      match op {
        ast.Negate => arithmetic.negate(item),
        ast.Identity => arithmetic.plus(item),
        ast.BitNot => arithmetic.bit_not(item),
        ast.LogicalNot => truth_value(arithmetic.not_truth(arithmetic.truth_of(item))),
        ast.IsNullTest => if null_truth_single(item) { value.SqlInt(1) } else { value.SqlInt(0) },
        ast.NotNullTest => if null_truth_single(item) { value.SqlInt(0) } else { value.SqlInt(1) },
      }
    },
    FCollate(inner, _) => eval_single(inner, row, parameters),
    FCompare(op, left, right, cmp_affinity, cmp_collation, _, _) => {
      let left_value = operand_single(left, row, parameters)
      let right_value = operand_single(right, row, parameters)
      truth_value(compare_truth_fast(cmp_affinity, op, left_value, right_value, cmp_collation))
    },
    FIs(left, right, negated, cmp_affinity, cmp_collation, _, _) => {
      let left_value = operand_single(left, row, parameters)
      let right_value = operand_single(right, row, parameters)
      let equal = is_equal_fast(cmp_affinity, left_value, right_value, cmp_collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let left_truth = arithmetic.truth_of(operand_single(left, row, parameters))
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FBoolOf(child, _, _) => truth_value(arithmetic.truth_of(operand_single(child, row, parameters))),
    FLogicalChain(items, is_and, _, _) => {
      if is_and {
        var saw_unknown = false
        for item in items {
          let item_truth = eval_truth_single(item, row, parameters)
          if item_truth == value.IsFalse { return value.SqlInt(0) }
          if item_truth == value.IsUnknown { saw_unknown = true }
        }
        if saw_unknown { return value.SqlNull }
        return value.SqlInt(1)
      }
      var saw_unknown = false
      for item in items {
        let item_truth = eval_truth_single(item, row, parameters)
        if item_truth == value.IsTrue { return value.SqlInt(1) }
        if item_truth == value.IsUnknown { saw_unknown = true }
      }
      if saw_unknown { return value.SqlNull }
      value.SqlInt(0)
    },
    FArith(op, left, right, _, _) => {
      let left_value = operand_single(left, row, parameters)
      let right_value = operand_single(right, row, parameters)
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
      let subject_value = operand_single(subject, row, parameters)
      let low_value = operand_single(low, row, parameters)
      let high_value = operand_single(high, row, parameters)
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      let combined = arithmetic.and_truth(left_truth, right_truth)
      let final_truth = if negated { arithmetic.not_truth(combined) } else { combined }
      truth_value(final_truth)
    },
    FInList(subject, items, negated, cmp_affinity, cmp_collation, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
        else => operand_single(subject, row, parameters),
      }
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let item_expr = items[index]
        let right_value = match item_expr {
          FLiteral(item) => item,
          FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
          else => operand_single(item_expr, row, parameters),
        }
        let field_truth = match subject_value {
          value.SqlInt(si) => match right_value {
            value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
          },
          value.SqlReal(sr) => match right_value {
            value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
          },
          else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
        }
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
    FInSubquery(subject, negated, membership, _, _) => {
      let subject_value = operand_single(subject, row, parameters)
      truth_value(membership_truth(subject_value, membership, negated))
    },
    FCase(_, _, _, _, _, _, _) => eval(expr, [row], parameters),
    FCast(inner, declared, _) => {
      let item = operand_single(inner, row, parameters)
      match value_affinity.cast_value(item, declared) {
        Ok(converted) => converted,
        Err(_) => value.SqlNull,
      }
    },
  }
}

## Evaluates a compiled expression over one already-split source row to SQLite three-valued truth without wrapping the row in a scope list.
export pure eval_truth_single(expr: FExpr, row: List[value.Value], parameters: List[value.Value]) -> value.Truth {
  match expr {
    FLogicalChain(items, is_and, _, _) => {
      if is_and {
        var saw_unknown = false
        for item in items {
          let item_truth = match item {
            FColumnConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
            FColumnIsNull(depth, position, negated) => {
              let isnull = null_truth_single(row[position])
              if (if negated { !isnull } else { isnull }) { value.IsTrue } else { value.IsFalse }
            },
            else => eval_truth_single(item, row, parameters),
          }
          if item_truth == value.IsFalse { return value.IsFalse }
          if item_truth == value.IsUnknown { saw_unknown = true }
        }
        if saw_unknown { return value.IsUnknown }
        return value.IsTrue
      }
      var saw_unknown = false
      for item in items {
        let item_truth = match item {
          FColumnConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
          FColumnIsNull(depth, position, negated) => {
            let isnull = null_truth_single(row[position])
            if (if negated { !isnull } else { isnull }) { value.IsTrue } else { value.IsFalse }
          },
          else => eval_truth_single(item, row, parameters),
        }
        if item_truth == value.IsTrue { return value.IsTrue }
        if item_truth == value.IsUnknown { saw_unknown = true }
      }
      if saw_unknown { return value.IsUnknown }
      value.IsFalse
    },
    FColumnConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
    FColumnIsNull(depth, position, negated) => {
      let isnull = null_truth_single(row[position])
      let answer = if negated { !isnull } else { isnull }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FCompare(op, left, right, cmp_affinity, cmp_collation, _, _) => {
      let left_value = operand_single(left, row, parameters)
      let right_value = operand_single(right, row, parameters)
      compare_truth_fast(cmp_affinity, op, left_value, right_value, cmp_collation)
    },
    FIs(left, right, negated, cmp_affinity, cmp_collation, _, _) => {
      let left_value = operand_single(left, row, parameters)
      let right_value = operand_single(right, row, parameters)
      let equal = is_equal_fast(cmp_affinity, left_value, right_value, cmp_collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let left_truth = eval_truth_single(left, row, parameters)
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FBoolOf(child, _, _) => eval_truth_single(child, row, parameters),
    FCollate(inner, _) => eval_truth_single(inner, row, parameters),
    FUnary(ast.LogicalNot, inner, _, _) => {
      let inner_truth = eval_truth_single(inner, row, parameters)
      if inner_truth == value.IsTrue { value.IsFalse } else if inner_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
    },
    FUnary(ast.IsNullTest, inner, _, _) => {
      if null_truth_single(operand_single(inner, row, parameters)) { value.IsTrue } else { value.IsFalse }
    },
    FUnary(ast.NotNullTest, inner, _, _) => {
      if null_truth_single(operand_single(inner, row, parameters)) { value.IsFalse } else { value.IsTrue }
    },
    FBetween(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation, _, _) => {
      let subject_value = operand_single(subject, row, parameters)
      let low_value = operand_single(low, row, parameters)
      let high_value = operand_single(high, row, parameters)
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      var combined = value.IsUnknown
      if left_truth == value.IsFalse or right_truth == value.IsFalse {
        combined = value.IsFalse
      } else if left_truth == value.IsTrue and right_truth == value.IsTrue {
        combined = value.IsTrue
      }
      if negated {
        if combined == value.IsTrue { value.IsFalse } else if combined == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        combined
      }
    },
    FInList(subject, items, negated, cmp_affinity, cmp_collation, _, _) => {
      let subject_value = match subject {
        FLiteral(item) => item,
        FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
        else => operand_single(subject, row, parameters),
      }
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let item_expr = items[index]
        let right_value = match item_expr {
          FLiteral(item) => item,
          FColumn(depth, position, _, _) => if depth == 0 { row[position] } else { value.SqlNull },
          else => operand_single(item_expr, row, parameters),
        }
        let field_truth = match subject_value {
          value.SqlInt(si) => match right_value {
            value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
          },
          value.SqlReal(sr) => match right_value {
            value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
          },
          else => compare_truth_fast(cmp_affinity, ast.Equal, subject_value, right_value, cmp_collation),
        }
        if field_truth == value.IsTrue {
          matched = true
          break
        }
        if field_truth == value.IsUnknown { saw_unknown = true }
        index += 1
      }
      var base_truth = value.IsFalse
      if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
      if negated {
        if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        base_truth
      }
    },
    FInSubquery(subject, negated, membership, _, _) => {
      let subject_value = operand_single(subject, row, parameters)
      membership_truth(subject_value, membership, negated)
    },
    FLiteral(item) => arithmetic.truth_of(item),
    else => eval_truth(expr, [row], parameters),
  }
}


pure flat_add(nodes: List[FlatNode], node: FlatNode) -> FlatBuild {
  FlatBuild(nodes: nodes + [node], index: nodes.len())
}

pure flatten_node(expr: FExpr, nodes_in: List[FlatNode]) -> FlatBuild {
  match expr {
    FLiteral(item) => flat_add(nodes_in, FLit(item)),
    FLitAffinity(item, affinity) => flat_add(nodes_in, FLitTyped(item, affinity)),
    FBoolean(flag) => flat_add(nodes_in, FLit(if flag { value.SqlInt(1) } else { value.SqlInt(0) })),
    FParameter(index) => flat_add(nodes_in, FParam(index)),
    FColumn(depth, position, _, _) => flat_add(nodes_in, FCol(depth, position)),
    FColumnConst(op, depth, position, affinity, collation, literal_item) => flat_add(nodes_in, FColConst(op, depth, position, affinity, collation, literal_item)),
    FColumnIsNull(depth, position, negated) => flat_add(nodes_in, FColIsNull(depth, position, negated)),
    FUnary(op, inner, _, _) => {
      let built = flatten_node(inner, nodes_in)
      flat_add(built.nodes, FUnaryOp(op, built.index))
    },
    FCollate(inner, _) => {
      let built = flatten_node(inner, nodes_in)
      flat_add(built.nodes, FCollateNode(built.index))
    },
    FCompare(op, left, right, affinity, collation, _, _) => {
      let l = flatten_node(left, nodes_in)
      let r = flatten_node(right, l.nodes)
      flat_add(r.nodes, FCompareNode(op, l.index, r.index, affinity, collation))
    },
    FIs(left, right, negated, affinity, collation, _, _) => {
      let l = flatten_node(left, nodes_in)
      let r = flatten_node(right, l.nodes)
      flat_add(r.nodes, FIsNode(l.index, r.index, negated, affinity, collation))
    },
    FIsTruth(left, expected_true, negated, _, _) => {
      let l = flatten_node(left, nodes_in)
      flat_add(l.nodes, FIsTruthNode(l.index, expected_true, negated))
    },
    FBoolOf(child, _, _) => {
      let c = flatten_node(child, nodes_in)
      flat_add(c.nodes, FBoolOfNode(c.index))
    },
    FLogicalChain(items, is_and, _, _) => {
      var current = FlatBuild(nodes: nodes_in, index: -1)
      var child_indices: List[Int] = []
      for item in items {
        current = flatten_node(item, current.nodes)
        child_indices += [current.index]
      }
      flat_add(current.nodes, FLogical(child_indices, is_and))
    },
    FArith(op, left, right, _, _) => {
      let l = flatten_node(left, nodes_in)
      let r = flatten_node(right, l.nodes)
      flat_add(r.nodes, FArithNode(op, l.index, r.index))
    },
    FBetween(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation, _, _) => {
      let sub = flatten_node(subject, nodes_in)
      let low_built = flatten_node(low, sub.nodes)
      let high_built = flatten_node(high, low_built.nodes)
      flat_add(high_built.nodes, FBetweenNode(sub.index, low_built.index, high_built.index, negated, low_affinity, high_affinity, low_collation, high_collation))
    },
    FInList(subject, items, negated, affinity, collation, _, _) => {
      let sub = flatten_node(subject, nodes_in)
      var current = sub
      var item_indices: List[Int] = []
      for item in items {
        current = flatten_node(item, current.nodes)
        item_indices += [current.index]
      }
      flat_add(current.nodes, FInListNode(sub.index, item_indices, negated, affinity, collation))
    },
    FInSubquery(subject, negated, membership, _, _) => {
      let sub = flatten_node(subject, nodes_in)
      flat_add(sub.nodes, FInSubqueryNode(sub.index, negated, membership))
    },
    FCase(has_subject, conditions, results, has_otherwise, otherwise_expr, _, _) => {
      var current = FlatBuild(nodes: nodes_in, index: -1)
      var cond_indices: List[Int] = []
      for condition in conditions {
        current = flatten_node(condition, current.nodes)
        cond_indices += [current.index]
      }
      var result_indices: List[Int] = []
      for result in results {
        current = flatten_node(result, current.nodes)
        result_indices += [current.index]
      }
      var else_index = -1
      if has_otherwise {
        current = flatten_node(otherwise_expr, current.nodes)
        else_index = current.index
      }
      flat_add(current.nodes, FCaseNode(has_subject, cond_indices, result_indices, has_otherwise, else_index))
    },
    FCast(inner, declared, affinity) => {
      let c = flatten_node(inner, nodes_in)
      flat_add(c.nodes, FCastNode(c.index, declared, affinity))
    },
  }
}

## Flattens a compiled expression into a node list whose children are integer indices.
export pure flatten(expr: FExpr) -> FlatExpr {
  let built = flatten_node(expr, [])
  FlatExpr(nodes: built.nodes, root: built.index)
}

pure eval_flat_value_at(nodes: List[FlatNode], index: Int, row: List[value.Value], parameters: List[value.Value]) -> value.Value {
  match nodes[index] {
    FLit(item) => item,
    FLitTyped(item, _) => item,
    FCol(depth, position) => if depth == 0 { row[position] } else { value.SqlNull },
    FParam(index) => if index >= 1 and index <= parameters.len() { parameters[index - 1] } else { value.SqlNull },
    FColConst(op, depth, position, affinity, collation, literal_item) => truth_value(compare_column_literal(op, affinity, collation, row[position], literal_item)),
    FColIsNull(depth, position, negated) => {
      let isnull = null_truth_single(row[position])
      let answer = if negated { !isnull } else { isnull }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FUnaryOp(op, child) => {
      let item = eval_flat_value_at(nodes, child, row, parameters)
      match op {
        ast.Negate => arithmetic.negate(item),
        ast.Identity => arithmetic.plus(item),
        ast.BitNot => arithmetic.bit_not(item),
        ast.LogicalNot => truth_value(arithmetic.not_truth(arithmetic.truth_of(item))),
        ast.IsNullTest => if null_truth_single(item) { value.SqlInt(1) } else { value.SqlInt(0) },
        ast.NotNullTest => if null_truth_single(item) { value.SqlInt(0) } else { value.SqlInt(1) },
      }
    },
    FCollateNode(child) => eval_flat_value_at(nodes, child, row, parameters),
    FCompareNode(op, l, r, affinity, collation) => {
      let left_value = eval_flat_value_at(nodes, l, row, parameters)
      let right_value = eval_flat_value_at(nodes, r, row, parameters)
      truth_value(compare_truth_fast(affinity, op, left_value, right_value, collation))
    },
    FIsNode(l, r, negated, affinity, collation) => {
      let left_value = eval_flat_value_at(nodes, l, row, parameters)
      let right_value = eval_flat_value_at(nodes, r, row, parameters)
      let equal = is_equal_fast(affinity, left_value, right_value, collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FIsTruthNode(child, expected_true, negated) => {
      let left_truth = eval_flat_truth_at(nodes, child, row, parameters)
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.SqlInt(1) } else { value.SqlInt(0) }
    },
    FBoolOfNode(child) => truth_value(eval_flat_truth_at(nodes, child, row, parameters)),
    FLogical(children, is_and) => truth_value(eval_flat_logic(nodes, children, is_and, row, parameters)),
    FArithNode(op, l, r) => {
      let left_value = eval_flat_value_at(nodes, l, row, parameters)
      let right_value = eval_flat_value_at(nodes, r, row, parameters)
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
    FBetweenNode(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      let low_value = eval_flat_value_at(nodes, low, row, parameters)
      let high_value = eval_flat_value_at(nodes, high, row, parameters)
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      let combined = arithmetic.and_truth(left_truth, right_truth)
      let final_truth = if negated { arithmetic.not_truth(combined) } else { combined }
      truth_value(final_truth)
    },
    FInListNode(subject, items, negated, affinity, collation) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let right_value = eval_flat_value_at(nodes, items[index], row, parameters)
        let field_truth = match subject_value {
          value.SqlInt(si) => match right_value {
            value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
          },
          value.SqlReal(sr) => match right_value {
            value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
          },
          else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
        }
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
    FInSubqueryNode(subject, negated, membership) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      truth_value(membership_truth(subject_value, membership, negated))
    },
    FCaseNode(has_subject, conditions, results, has_otherwise, otherwise_index) => {
      var index = 0
      while index < conditions.len() {
        if has_subject {
          let found = eval_flat_value_at(nodes, conditions[index], row, parameters)
          match found {
            value.SqlInt(1) => { return eval_flat_value_at(nodes, results[index], row, parameters) },
            else => {},
          }
        } else {
          let cond_truth = eval_flat_truth_at(nodes, conditions[index], row, parameters)
          if cond_truth == value.IsTrue {
            return eval_flat_value_at(nodes, results[index], row, parameters)
          }
        }
        index += 1
      }
      if has_otherwise { eval_flat_value_at(nodes, otherwise_index, row, parameters) } else { value.SqlNull }
    },
    FCastNode(child, declared, _) => {
      let item = eval_flat_value_at(nodes, child, row, parameters)
      match value_affinity.cast_value(item, declared) {
        Ok(converted) => converted,
        Err(_) => value.SqlNull,
      }
    },
  }
}

pure eval_flat_logic(nodes: List[FlatNode], children: List[Int], is_and: Bool, row: List[value.Value], parameters: List[value.Value]) -> value.Truth {
  if is_and {
    var saw_unknown = false
    for child in children {
      let item_truth = match nodes[child] {
        FColConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
        FColIsNull(depth, position, negated) => {
          let isnull = null_truth_single(row[position])
          if (if negated { !isnull } else { isnull }) { value.IsTrue } else { value.IsFalse }
        },
        FCompareNode(op, l, r, affinity, collation) => {
          let left_value = eval_flat_value_at(nodes, l, row, parameters)
          let right_value = eval_flat_value_at(nodes, r, row, parameters)
          compare_truth_fast(affinity, op, left_value, right_value, collation)
        },
        FInListNode(subject, items, negated, affinity, collation) => {
          let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
          var matched = false
          var saw_unknown = false
          var index = 0
          while index < items.len() {
            let right_value = eval_flat_value_at(nodes, items[index], row, parameters)
            let field_truth = match subject_value {
              value.SqlInt(si) => match right_value {
                value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
                else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
              },
              value.SqlReal(sr) => match right_value {
                value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
                else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
              },
              else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
            }
            if field_truth == value.IsTrue { matched = true; break }
            if field_truth == value.IsUnknown { saw_unknown = true }
            index += 1
          }
          var base_truth = value.IsFalse
          if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
          if negated {
            if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
          } else { base_truth }
        },
        else => eval_flat_truth_at(nodes, child, row, parameters),
      }
      if item_truth == value.IsFalse { return value.IsFalse }
      if item_truth == value.IsUnknown { saw_unknown = true }
    }
    if saw_unknown { return value.IsUnknown }
    return value.IsTrue
  }
  var saw_unknown = false
  for child in children {
    let item_truth = match nodes[child] {
      FColConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
      FColIsNull(depth, position, negated) => {
        let isnull = null_truth_single(row[position])
        if (if negated { !isnull } else { isnull }) { value.IsTrue } else { value.IsFalse }
      },
      FCompareNode(op, l, r, affinity, collation) => {
        let left_value = eval_flat_value_at(nodes, l, row, parameters)
        let right_value = eval_flat_value_at(nodes, r, row, parameters)
        compare_truth_fast(affinity, op, left_value, right_value, collation)
      },
      FInListNode(subject, items, negated, affinity, collation) => {
        let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
        var matched = false
        var saw_unknown = false
        var index = 0
        while index < items.len() {
          let right_value = eval_flat_value_at(nodes, items[index], row, parameters)
          let field_truth = match subject_value {
            value.SqlInt(si) => match right_value {
              value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
              else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
            },
            value.SqlReal(sr) => match right_value {
              value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
              else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
            },
            else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
          }
          if field_truth == value.IsTrue { matched = true; break }
          if field_truth == value.IsUnknown { saw_unknown = true }
          index += 1
        }
        var base_truth = value.IsFalse
        if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
        if negated {
          if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
        } else { base_truth }
      },
      else => eval_flat_truth_at(nodes, child, row, parameters),
    }
    if item_truth == value.IsTrue { return value.IsTrue }
    if item_truth == value.IsUnknown { saw_unknown = true }
  }
  if saw_unknown { return value.IsUnknown }
  value.IsFalse
}

pure eval_flat_truth_at(nodes: List[FlatNode], index: Int, row: List[value.Value], parameters: List[value.Value]) -> value.Truth {
  match nodes[index] {
    FLogical(children, is_and) => eval_flat_logic(nodes, children, is_and, row, parameters),
    FColConst(op, depth, position, affinity, collation, literal_item) => compare_column_literal(op, affinity, collation, row[position], literal_item),
    FColIsNull(depth, position, negated) => {
      let isnull = null_truth_single(row[position])
      let answer = if negated { !isnull } else { isnull }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FCompareNode(op, l, r, affinity, collation) => {
      let left_value = eval_flat_value_at(nodes, l, row, parameters)
      let right_value = eval_flat_value_at(nodes, r, row, parameters)
      compare_truth_fast(affinity, op, left_value, right_value, collation)
    },
    FIsNode(l, r, negated, affinity, collation) => {
      let left_value = eval_flat_value_at(nodes, l, row, parameters)
      let right_value = eval_flat_value_at(nodes, r, row, parameters)
      let equal = is_equal_fast(affinity, left_value, right_value, collation)
      let answer = if negated { !equal } else { equal }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FIsTruthNode(child, expected_true, negated) => {
      let left_truth = eval_flat_truth_at(nodes, child, row, parameters)
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if negated { !matched } else { matched }
      if answer { value.IsTrue } else { value.IsFalse }
    },
    FBoolOfNode(child) => eval_flat_truth_at(nodes, child, row, parameters),
    FCollateNode(child) => eval_flat_truth_at(nodes, child, row, parameters),
    FUnaryOp(ast.LogicalNot, child) => {
      let inner_truth = eval_flat_truth_at(nodes, child, row, parameters)
      if inner_truth == value.IsTrue { value.IsFalse } else if inner_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
    },
    FUnaryOp(ast.IsNullTest, child) => {
      if null_truth_single(eval_flat_value_at(nodes, child, row, parameters)) { value.IsTrue } else { value.IsFalse }
    },
    FUnaryOp(ast.NotNullTest, child) => {
      if null_truth_single(eval_flat_value_at(nodes, child, row, parameters)) { value.IsFalse } else { value.IsTrue }
    },
    FBetweenNode(subject, low, high, negated, low_affinity, high_affinity, low_collation, high_collation) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      let low_value = eval_flat_value_at(nodes, low, row, parameters)
      let high_value = eval_flat_value_at(nodes, high, row, parameters)
      let left_truth = compare_truth_fast(low_affinity, ast.GreaterEqual, subject_value, low_value, low_collation)
      let right_truth = compare_truth_fast(high_affinity, ast.LessEqual, subject_value, high_value, high_collation)
      var combined = value.IsUnknown
      if left_truth == value.IsFalse or right_truth == value.IsFalse {
        combined = value.IsFalse
      } else if left_truth == value.IsTrue and right_truth == value.IsTrue {
        combined = value.IsTrue
      }
      if negated {
        if combined == value.IsTrue { value.IsFalse } else if combined == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        combined
      }
    },
    FInListNode(subject, items, negated, affinity, collation) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      var matched = false
      var saw_unknown = false
      var index = 0
      while index < items.len() {
        let right_value = eval_flat_value_at(nodes, items[index], row, parameters)
        let field_truth = match subject_value {
          value.SqlInt(si) => match right_value {
            value.SqlInt(ri) => if si == ri { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
          },
          value.SqlReal(sr) => match right_value {
            value.SqlReal(rr) => if number.real_is_nan(sr) or number.real_is_nan(rr) { value.IsUnknown } else if sr == rr { value.IsTrue } else { value.IsFalse },
            else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
          },
          else => compare_truth_fast(affinity, ast.Equal, subject_value, right_value, collation),
        }
        if field_truth == value.IsTrue { matched = true; break }
        if field_truth == value.IsUnknown { saw_unknown = true }
        index += 1
      }
      var base_truth = value.IsFalse
      if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
      if negated {
        if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
      } else {
        base_truth
      }
    },
    FInSubqueryNode(subject, negated, membership) => {
      let subject_value = eval_flat_value_at(nodes, subject, row, parameters)
      membership_truth(subject_value, membership, negated)
    },
    FLit(item) => arithmetic.truth_of(item),
    else => arithmetic.truth_of(eval_flat_value_at(nodes, index, row, parameters)),
  }
}

## Evaluates a flattened compiled expression over one already-split source row to SQLite three-valued truth.
export pure eval_flat_truth(program: FlatExpr, row: List[value.Value], parameters: List[value.Value]) -> value.Truth {
  eval_flat_truth_at(program.nodes, program.root, row, parameters)
}

## Evaluates a flattened compiled expression over one already-split source row to a value.
export pure eval_flat_value(program: FlatExpr, row: List[value.Value], parameters: List[value.Value]) -> value.Value {
  eval_flat_value_at(program.nodes, program.root, row, parameters)
}


type FilterStep = {
  kind: Int,
  col: Int,
  op: Int,
  ival: Int,
  ival2: Int,
  rval: Float,
  rval2: Float,
  target: Int,
  ivals: List[Int],
  rvals: List[Float],
  negated: Bool,
}

type FilterMeta = {
  affinity: value.Affinity,
  collation: value.Collation,
  aff_low: value.Affinity,
  aff_high: value.Affinity,
  coll_low: value.Collation,
  coll_high: value.Collation,
  values: List[value.Value],
  membership: InMembership?,
}

## A boolean predicate node over atom indices into a FilterProgram's step list.
export enum PredNode { PredAtom(Int), PredAnd(List[Int]), PredOr(List[Int]), PredNot(Int) }

## A compiled filter program: atom FilterStep records plus a short-circuit-and/or tree whose leaves index those atoms. FilterMeta carries metadata needed by rare fallbacks and subquery membership.
export type FilterProgram = {steps: List[FilterStep], metas: List[FilterMeta], nodes: List[PredNode], root: Int}

type FilterBuild = {steps: List[FilterStep], metas: List[FilterMeta], ok: Bool}

pure empty_filter_meta() -> FilterMeta {
  FilterMeta(affinity: value.BlobAffinity, collation: value.Binary, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: [], membership: null)
}

pure filter_step(kind: Int, col: Int, op: Int, ival: Int, ival2: Int, rval: Float, rval2: Float, target: Int, ivals: List[Int], rvals: List[Float], negated: Bool) -> FilterStep {
  FilterStep(kind: kind, col: col, op: op, ival: ival, ival2: ival2, rval: rval, rval2: rval2, target: target, ivals: ivals, rvals: rvals, negated: negated)
}

pure filter_append(build: FilterBuild, step: FilterStep, meta: FilterMeta) -> FilterBuild {
  FilterBuild(steps: build.steps + [step], metas: build.metas + [meta], ok: build.ok)
}

pure filter_fail() -> FilterBuild {
  FilterBuild(steps: [], metas: [], ok: false)
}

pure op_to_code(op: ast.BinaryOp) -> Int {
  match op {
    ast.Less => 0,
    ast.LessEqual => 1,
    ast.Greater => 2,
    ast.GreaterEqual => 3,
    ast.NotEqual => 4,
    else => 5,
  }
}

pure op_from_code(code: Int) -> ast.BinaryOp {
  if code == 0 { return ast.Less }
  if code == 1 { return ast.LessEqual }
  if code == 2 { return ast.Greater }
  if code == 3 { return ast.GreaterEqual }
  if code == 4 { return ast.NotEqual }
  ast.Equal
}

pure flip_op_code(code: Int) -> Int {
  if code == 0 { return 2 }
  if code == 1 { return 3 }
  if code == 2 { return 0 }
  if code == 3 { return 1 }
  code
}

pure truth_to_code(truth: value.Truth) -> Int {
  match truth {
    value.IsTrue => 1,
    value.IsFalse => 0,
    value.IsUnknown => 2,
  }
}

pure truth_from_code(code: Int) -> value.Truth {
  if code == 1 { return value.IsTrue }
  if code == 0 { return value.IsFalse }
  value.IsUnknown
}

pure flat_is_constant(nodes: List[FlatNode], index: Int) -> Bool {
  match nodes[index] {
    FLit(_) => true,
    FLitTyped(_, _) => true,
    FParam(_) => false,
    FCol(_, _) => false,
    FColConst(_, _, _, _, _, _) => false,
    FColIsNull(_, _, _) => false,
    FLogical(children, _) => {
      for child in children {
        if !flat_is_constant(nodes, child) { return false }
      }
      true
    },
    FUnaryOp(_, child) => flat_is_constant(nodes, child),
    FCollateNode(child) => flat_is_constant(nodes, child),
    FCompareNode(_, left, right, _, _) => flat_is_constant(nodes, left) and flat_is_constant(nodes, right),
    FIsNode(left, right, _, _, _) => flat_is_constant(nodes, left) and flat_is_constant(nodes, right),
    FIsTruthNode(child, _, _) => flat_is_constant(nodes, child),
    FBoolOfNode(child) => flat_is_constant(nodes, child),
    FArithNode(_, left, right) => flat_is_constant(nodes, left) and flat_is_constant(nodes, right),
    FBetweenNode(subject, low, high, _, _, _, _, _) => flat_is_constant(nodes, subject) and flat_is_constant(nodes, low) and flat_is_constant(nodes, high),
    FInListNode(subject, items, _, _, _) => {
      if !flat_is_constant(nodes, subject) { return false }
      for item in items {
        if !flat_is_constant(nodes, item) { return false }
      }
      true
    },
    FInSubqueryNode(_, _, _) => false,
    FCaseNode(_, _, _, _, _) => false,
    FCastNode(child, _, _) => flat_is_constant(nodes, child),
  }
}

pure flat_constant_is_null(nodes: List[FlatNode], index: Int) -> Bool {
  if !flat_is_constant(nodes, index) { return false }
  let evaluated = eval_flat_value(FlatExpr(nodes: nodes, root: index), [], [])
  match evaluated {
    value.SqlNull => true,
    value.SqlReal(real_value) => real_value != real_value,
    else => false,
  }
}

pure compile_filter_atom(col: Int, op_code: Int, literal: value.Value, affinity: value.Affinity, collation: value.Collation, build: FilterBuild) -> FilterBuild {
  match literal {
    value.SqlInt(integer) => filter_append(build, filter_step(0, col, op_code, integer, 0, 0.0, 0.0, 0, [], [], false), FilterMeta(affinity: affinity, collation: collation, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: [], membership: null)),
    value.SqlReal(real_value) => if real_value != real_value { filter_fail() } else { filter_append(build, filter_step(1, col, op_code, 0, 0, real_value, 0.0, 0, [], [], false), FilterMeta(affinity: affinity, collation: collation, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: [], membership: null)) },
    else => filter_fail(),
  }
}

pure compile_filter_node(build_in: FilterBuild, nodes: List[FlatNode], index: Int) -> FilterBuild {
  if !build_in.ok { return build_in }
  match nodes[index] {
    FLit(item) => filter_append(build_in, filter_step(9, 0, truth_to_code(arithmetic.truth_of(item)), 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta()),
    FCol(depth, position) => {
      if depth != 0 { return filter_fail() }
      filter_append(build_in, filter_step(8, position, 0, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
    },
    FColConst(op, depth, position, affinity, collation, literal_item) => {
      if depth != 0 { return filter_fail() }
      compile_filter_atom(position, op_to_code(op), literal_item, affinity, collation, build_in)
    },
    FColIsNull(depth, position, negated) => {
      if depth != 0 { return filter_fail() }
      filter_append(build_in, filter_step(2, position, 0, 0, 0, 0.0, 0.0, 0, [], [], negated), empty_filter_meta())
    },
    FLogical(children, is_and) => {
      if children.len() == 0 { return filter_fail() }
      var current = compile_filter_node(build_in, nodes, children[0])
      if !current.ok { return current }
      var jump_positions: List[Int] = []
      var child_pos = 1
      while child_pos < children.len() {
        let jump_kind = if is_and { 13 } else { 14 }
        jump_positions += [current.steps.len()]
        current = filter_append(current, filter_step(jump_kind, 0, 0, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
        current = compile_filter_node(current, nodes, children[child_pos])
        if !current.ok { return current }
        let combine_kind = if is_and { 10 } else { 11 }
        current = filter_append(current, filter_step(combine_kind, 0, 0, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
        child_pos += 1
      }
      let end_index = current.steps.len()
      for jump_at in jump_positions {
        let old = current.steps[jump_at]
        let patched = FilterStep(kind: old.kind, col: old.col, op: old.op, ival: old.ival, ival2: old.ival2, rval: old.rval, rval2: old.rval2, target: end_index, ivals: old.ivals, rvals: old.rvals, negated: old.negated)
        current = FilterBuild(steps: current.steps[..jump_at] + [patched] + current.steps[jump_at + 1..], metas: current.metas, ok: current.ok)
      }
      current
    },
    FCompareNode(op, left_index, right_index, affinity, collation) => {
      let left_node = nodes[left_index]
      let right_node = nodes[right_index]
      if flat_constant_is_null(nodes, left_index) or flat_constant_is_null(nodes, right_index) {
        return filter_append(build_in, filter_step(9, 0, 2, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
      }
      if flat_is_constant(nodes, left_index) and flat_is_constant(nodes, right_index) {
        let left_value = eval_flat_value(FlatExpr(nodes: nodes, root: left_index), [], [])
        let right_value = eval_flat_value(FlatExpr(nodes: nodes, root: right_index), [], [])
        let truth = compare_truth_fast(affinity, op, left_value, right_value, collation)
        return filter_append(build_in, filter_step(9, 0, truth_to_code(truth), 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
      }
      match left_node {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          match right_node {
            FLit(literal) => compile_filter_atom(position, op_to_code(op), literal, affinity, collation, build_in),
            FLitTyped(literal, _) => compile_filter_atom(position, op_to_code(op), literal, affinity, collation, build_in),
            else => filter_fail(),
          }
        },
        FLit(literal) => {
          match right_node {
            FCol(depth, position) => {
              if depth != 0 { return filter_fail() }
              compile_filter_atom(position, flip_op_code(op_to_code(op)), literal, affinity, collation, build_in)
            },
            FLit(right_literal) => {
              let truth = compare_truth_fast(affinity, op, literal, right_literal, collation)
              filter_append(build_in, filter_step(9, 0, truth_to_code(truth), 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
            },
            else => filter_fail(),
          }
        },
        FLitTyped(literal, _) => match right_node {
          FCol(depth, position) => {
            if depth != 0 { return filter_fail() }
            compile_filter_atom(position, flip_op_code(op_to_code(op)), literal, affinity, collation, build_in)
          },
          else => filter_fail(),
        },
        else => filter_fail(),
      }
    },
    FBetweenNode(subject_index, low_index, high_index, negated, low_affinity, high_affinity, low_collation, high_collation) => {
      if flat_constant_is_null(nodes, subject_index) {
        return filter_append(build_in, filter_step(9, 0, 2, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
      }
      let subject_node = nodes[subject_index]
      let low_node = nodes[low_index]
      let high_node = nodes[high_index]
      match subject_node {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          match low_node {
            FLit(low_literal) => match high_node {
              FLit(high_literal) => {
                match low_literal {
                  value.SqlInt(low_int) => match high_literal {
                    value.SqlInt(high_int) => filter_append(build_in, filter_step(3, position, 0, low_int, high_int, 0.0, 0.0, 0, [], [], negated), FilterMeta(affinity: low_affinity, collation: low_collation, aff_low: low_affinity, aff_high: high_affinity, coll_low: low_collation, coll_high: high_collation, values: [], membership: null)),
                    else => filter_fail(),
                  },
                  value.SqlReal(low_real) => match high_literal {
                    value.SqlReal(high_real) => if low_real != low_real or high_real != high_real { filter_fail() } else { filter_append(build_in, filter_step(4, position, 0, 0, 0, low_real, high_real, 0, [], [], negated), FilterMeta(affinity: low_affinity, collation: low_collation, aff_low: low_affinity, aff_high: high_affinity, coll_low: low_collation, coll_high: high_collation, values: [], membership: null)) },
                    else => filter_fail(),
                  },
                  else => filter_fail(),
                }
              },
              else => filter_fail(),
            },
            else => filter_fail(),
          }
        },
        else => filter_fail(),
      }
    },
    FInListNode(subject_index, item_indices, negated, affinity, collation) => {
      if flat_constant_is_null(nodes, subject_index) {
        if item_indices.len() > 0 {
          return filter_append(build_in, filter_step(9, 0, 2, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
        }
        return filter_fail()
      }
      let subject_node = nodes[subject_index]
      match subject_node {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          var all_int = item_indices.len() > 0
          var all_real = item_indices.len() > 0
          var ivals: List[Int] = []
          var rvals: List[Float] = []
          var values: List[value.Value] = []
          for item_index in item_indices {
            var item_value: value.Value? = null
            match nodes[item_index] {
              FLit(item) => { item_value = item },
              FLitTyped(item, _) => { item_value = item },
              else => {},
            }
            if item_value == null {
              all_int = false
              all_real = false
            } else {
              let item = item_value ?? value.SqlNull
              values += [item]
              match item {
                value.SqlInt(integer) => { ivals += [integer]; all_real = false },
                value.SqlReal(real_value) => {
                  if real_value != real_value { all_int = false; all_real = false } else { rvals += [real_value]; all_int = false }
                },
                else => { all_int = false; all_real = false },
              }
            }
          }
          if all_int {
            filter_append(build_in, filter_step(5, position, 0, 0, 0, 0.0, 0.0, 0, ivals, [], negated), FilterMeta(affinity: affinity, collation: collation, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: values, membership: null))
          } else if all_real {
            filter_append(build_in, filter_step(6, position, 0, 0, 0, 0.0, 0.0, 0, [], rvals, negated), FilterMeta(affinity: affinity, collation: collation, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: values, membership: null))
          } else {
            filter_fail()
          }
        },
        else => filter_fail(),
      }
    },
    FInSubqueryNode(subject_index, negated, membership) => {
      match nodes[subject_index] {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          filter_append(build_in, filter_step(7, position, 0, 0, 0, 0.0, 0.0, 0, [], [], negated), FilterMeta(affinity: value.BlobAffinity, collation: value.Binary, aff_low: value.BlobAffinity, aff_high: value.BlobAffinity, coll_low: value.Binary, coll_high: value.Binary, values: [], membership: membership))
        },
        else => filter_fail(),
      }
    },
    FUnaryOp(ast.LogicalNot, child_index) => {
      let inner = compile_filter_node(build_in, nodes, child_index)
      if !inner.ok { return inner }
      let inner_count = inner.steps.len()
      if inner_count > 0 and inner.steps[inner_count - 1].kind == 9 {
        let last = inner.steps[inner_count - 1]
        let flipped = if last.op == 1 { 0 } else if last.op == 0 { 1 } else { 2 }
        let patched = FilterStep(kind: 9, col: 0, op: flipped, ival: 0, ival2: 0, rval: 0.0, rval2: 0.0, target: 0, ivals: [], rvals: [], negated: false)
        return FilterBuild(steps: inner.steps[..inner_count - 1] + [patched], metas: inner.metas, ok: inner.ok)
      }
      filter_append(inner, filter_step(12, 0, 0, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
    },
    FIsNode(left_index, right_index, negated, affinity, collation) => {
      if flat_is_constant(nodes, left_index) and flat_is_constant(nodes, right_index) {
        let left_value = eval_flat_value(FlatExpr(nodes: nodes, root: left_index), [], [])
        let right_value = eval_flat_value(FlatExpr(nodes: nodes, root: right_index), [], [])
        var equal = is_equal_fast(affinity, left_value, right_value, collation)
        if negated { equal = !equal }
        let code = if equal { 1 } else { 0 }
        filter_append(build_in, filter_step(9, 0, code, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
      } else {
        filter_fail()
      }
    },
    FUnaryOp(ast.IsNullTest, child_index) => {
      match nodes[child_index] {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          filter_append(build_in, filter_step(2, position, 0, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
        },
        else => {
          if flat_is_constant(nodes, child_index) {
            let evaluated = eval_flat_value(FlatExpr(nodes: nodes, root: child_index), [], [])
            let isnull = match evaluated {
              value.SqlNull => true,
              value.SqlReal(real_value) => real_value != real_value,
              else => false,
            }
            let code = if isnull { 1 } else { 0 }
            return filter_append(build_in, filter_step(9, 0, code, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
          }
          filter_fail()
        },
      }
    },
    FUnaryOp(ast.NotNullTest, child_index) => {
      match nodes[child_index] {
        FCol(depth, position) => {
          if depth != 0 { return filter_fail() }
          filter_append(build_in, filter_step(2, position, 0, 0, 0, 0.0, 0.0, 0, [], [], true), empty_filter_meta())
        },
        else => {
          if flat_is_constant(nodes, child_index) {
            let evaluated = eval_flat_value(FlatExpr(nodes: nodes, root: child_index), [], [])
            let isnull = match evaluated {
              value.SqlNull => true,
              value.SqlReal(real_value) => real_value != real_value,
              else => false,
            }
            let code = if isnull { 0 } else { 1 }
            return filter_append(build_in, filter_step(9, 0, code, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
          }
          filter_fail()
        },
      }
    },
    FIsTruthNode(child_index, expected_true, negated) => {
      if flat_is_constant(nodes, child_index) {
        let truth = eval_flat_truth(FlatExpr(nodes: nodes, root: child_index), [], [])
        let matched = if expected_true { truth == value.IsTrue } else { truth == value.IsFalse }
        let answer = if negated { !matched } else { matched }
        let code = if answer { 1 } else { 0 }
        filter_append(build_in, filter_step(9, 0, code, 0, 0, 0.0, 0.0, 0, [], [], false), empty_filter_meta())
      } else {
        filter_fail()
      }
    },
    FBoolOfNode(child_index) => compile_filter_node(build_in, nodes, child_index),
    FCollateNode(child_index) => compile_filter_node(build_in, nodes, child_index),
    else => filter_fail(),
  }
}

type PredBuild = {nodes: List[PredNode], steps: List[FilterStep], metas: List[FilterMeta]}
type PredResult = {build: PredBuild, root: Int}

type BoundAtom = {op: Int, value: value.Value}

pure predicate_constant(nodes: List[PredNode], steps: List[FilterStep], root: Int) -> Int? {
  match nodes[root] {
    PredAtom(step_index) => {
      if step_index >= 0 and step_index < steps.len() and steps[step_index].kind == 9 {
        return steps[step_index].op
      }
      null
    },
    else => null,
  }
}

pure constant_predicate(build: PredBuild, code: Int) -> PredResult {
  let step_index = build.steps.len()
  let next_steps = build.steps + [filter_step(9, 0, code, 0, 0, 0.0, 0.0, 0, [], [], false)]
  let node_index = build.nodes.len()
  let next = PredBuild(nodes: build.nodes + [PredAtom(step_index)], steps: next_steps, metas: build.metas + [empty_filter_meta()])
  PredResult(build: next, root: node_index)
}

pure compare_bound_values(left: value.Value, right: value.Value) -> Int {
  value_compare.compare_values(left, right, value.Binary)
}

pure step_bound_value(step: FilterStep) -> value.Value {
  if step.kind == 0 { value.SqlInt(step.ival) } else { value.SqlReal(step.rval) }
}

pure step_in_values(step: FilterStep) -> List[value.Value] {
  var out: List[value.Value] = []
  if step.kind == 5 {
    for item in step.ivals { out += [value.SqlInt(item)] }
  } else if step.kind == 6 {
    for item in step.rvals { out += [value.SqlReal(item)] }
  }
  out
}

pure is_comparison_kind(kind: Int) -> Bool {
  kind == 0 or kind == 1
}

pure is_in_kind(kind: Int) -> Bool {
  kind == 5 or kind == 6
}

pure comparison_op_holds(op: Int, order: Int) -> Bool {
  if op == 0 { return order < 0 }
  if op == 1 { return order <= 0 }
  if op == 2 { return order > 0 }
  if op == 3 { return order >= 0 }
  if op == 4 { return order != 0 }
  order == 0
}

pure comparisons_conflict(op_a: Int, va: value.Value, op_b: Int, vb: value.Value) -> Bool {
  if op_a == 4 and op_b == 4 { return false }
  if op_a == 4 { return op_b == 5 and compare_bound_values(va, vb) == 0 }
  if op_b == 4 { return op_a == 5 and compare_bound_values(va, vb) == 0 }
  if op_a == 5 and op_b == 5 { return compare_bound_values(va, vb) != 0 }
  if op_a == 5 { return !comparison_op_holds(op_b, compare_bound_values(va, vb)) }
  if op_b == 5 { return !comparison_op_holds(op_a, compare_bound_values(vb, va)) }
  let lower_a = op_a == 2 or op_a == 3
  let lower_b = op_b == 2 or op_b == 3
  if lower_a == lower_b { return false }
  var lo = va
  var lo_op = op_a
  var hi = vb
  var hi_op = op_b
  if !lower_a {
    lo = vb
    lo_op = op_b
    hi = va
    hi_op = op_a
  }
  let order = compare_bound_values(lo, hi)
  if order > 0 { return true }
  if order < 0 { return false }
  lo_op == 2 or hi_op == 0
}

pure comparison_holds(op: Int, left: value.Value, right: value.Value) -> Bool {
  comparison_op_holds(op, compare_bound_values(left, right))
}

pure is_between_kind(kind: Int) -> Bool {
  kind == 3
}

pure step_bounds(step: FilterStep) -> List[BoundAtom] {
  var out: List[BoundAtom] = []
  if is_comparison_kind(step.kind) {
    out += [BoundAtom(op: step.op, value: step_bound_value(step))]
  } else if is_between_kind(step.kind) {
    out += [BoundAtom(op: 3, value: value.SqlInt(step.ival))]
    out += [BoundAtom(op: 1, value: value.SqlInt(step.ival2))]
  }
  out
}

pure in_list_satisfies_all(step: FilterStep, bounds: List[BoundAtom]) -> Bool {
  for item in step_in_values(step) {
    var ok = true
    for bound in bounds {
      if !comparison_holds(bound.op, item, bound.value) { ok = false }
    }
    if ok { return true }
  }
  false
}

pure in_lists_conflict(a: FilterStep, b: FilterStep) -> Bool {
  for item in step_in_values(a) {
    for other in step_in_values(b) {
      if compare_bound_values(item, other) == 0 { return false }
    }
  }
  true
}

pure bounds_conflict(left_bounds: List[BoundAtom], right_bounds: List[BoundAtom]) -> Bool {
  for left in left_bounds {
    for right in right_bounds {
      if comparisons_conflict(left.op, left.value, right.op, right.value) { return true }
    }
  }
  false
}

pure atom_pair_conflicts(a: FilterStep, ma: FilterMeta, b: FilterStep, mb: FilterMeta) -> Bool {
  if a.col != b.col { return false }
  if a.kind == 2 or b.kind == 2 {
    if a.kind == 2 and b.kind == 2 { return a.negated != b.negated }
    let null_step = if a.kind == 2 { a } else { b }
    let other = if a.kind == 2 { b } else { a }
    if null_step.negated { return false }
    return is_comparison_kind(other.kind) or is_in_kind(other.kind) or is_between_kind(other.kind)
  }
  if ma.affinity == value.TextAffinity or mb.affinity == value.TextAffinity { return false }
  if ma.affinity != mb.affinity or ma.collation != mb.collation { return false }
  if a.kind == 3 and (compare_bound_values(value.SqlInt(a.ival), value.SqlInt(a.ival2)) > 0) {
    if !a.negated { return true }
  }
  if b.kind == 3 and (compare_bound_values(value.SqlInt(b.ival), value.SqlInt(b.ival2)) > 0) {
    if !b.negated { return true }
  }
  if a.negated or b.negated { return false }
  let a_bounds = step_bounds(a)
  let b_bounds = step_bounds(b)
  let a_in = is_in_kind(a.kind)
  let b_in = is_in_kind(b.kind)
  if !a_in and !b_in and a_bounds.len() > 0 and b_bounds.len() > 0 {
    return bounds_conflict(a_bounds, b_bounds)
  }
  if a_in and b_in { return in_lists_conflict(a, b) }
  if a_in and b_bounds.len() > 0 { return !in_list_satisfies_all(a, b_bounds) }
  if b_in and a_bounds.len() > 0 { return !in_list_satisfies_all(b, a_bounds) }
  false
}

pure and_chain_contradiction(nodes: List[PredNode], steps: List[FilterStep], metas: List[FilterMeta], roots: List[Int]) -> Bool {
  var atoms: List[Int] = []
  for root in roots {
    match nodes[root] {
      PredAtom(step_index) => { atoms += [step_index] },
      else => {},
    }
  }
  var i = 0
  while i < atoms.len() {
    let si = atoms[i]
    var j = i + 1
    while j < atoms.len() {
      let sj = atoms[j]
      if atom_pair_conflicts(steps[si], metas[si], steps[sj], metas[sj]) { return true }
      j += 1
    }
    i += 1
  }
  false
}

pure negate_step(step: FilterStep) -> FilterStep? {
  let kind = step.kind
  if kind == 0 or kind == 1 {
    let op = step.op
    var flipped = -1
    if op == 0 { flipped = 3 } else if op == 1 { flipped = 2 } else if op == 2 { flipped = 1 } else if op == 3 { flipped = 0 } else if op == 4 { flipped = 5 } else if op == 5 { flipped = 4 }
    if flipped < 0 { return null }
    let out: FilterStep? = FilterStep(kind: kind, col: step.col, op: flipped, ival: step.ival, ival2: step.ival2, rval: step.rval, rval2: step.rval2, target: step.target, ivals: step.ivals, rvals: step.rvals, negated: step.negated)
    out
  } else if kind >= 2 and kind <= 7 {
    let out: FilterStep? = FilterStep(kind: kind, col: step.col, op: step.op, ival: step.ival, ival2: step.ival2, rval: step.rval, rval2: step.rval2, target: step.target, ivals: step.ivals, rvals: step.rvals, negated: !step.negated)
    out
  } else {
    null
  }
}

pure compile_pred_node(flat_nodes: List[FlatNode], index: Int, build: PredBuild, positive: Bool) -> PredResult? {
  match flat_nodes[index] {
    FLogical(children, is_and) => {
      if children.len() == 0 {
        let none: PredResult? = null
        return none
      }
      var current = build
      var child_roots: List[Int] = []
      for child in children {
        let compiled = compile_pred_node(flat_nodes, child, current, positive)
        if compiled == null {
          let none: PredResult? = null
          return none
        }
        let done = compiled
        current = done.build
        child_roots += [done.root]
      }
      var kept: List[Int] = []
      var unknown_root = -1
      var unknown_present = false
      var nonconstant_present = false
      for root in child_roots {
        let constant = predicate_constant(current.nodes, current.steps, root)
        if constant == null {
          nonconstant_present = true
          kept += [root]
        } else {
          let code = constant ?? 0
          if is_and {
            if code == 0 {
              let always_false = constant_predicate(current, 0)
              let out: PredResult? = always_false
              return out
            }
            if code == 2 {
              unknown_present = true
              unknown_root = root
              kept += [root]
            }
          } else {
            if code == 1 {
              let always_true = PredResult(build: current, root: root)
              let out: PredResult? = always_true
              return out
            }
            if code == 2 {
              unknown_present = true
              unknown_root = root
              kept += [root]
            }
          }
        }
      }
      if kept.len() == 0 {
        let all_true = constant_predicate(current, if is_and { 1 } else { 0 })
        let out: PredResult? = all_true
        return out
      }
      if unknown_present and !nonconstant_present {
        let unknown_only = PredResult(build: current, root: unknown_root)
        let out: PredResult? = unknown_only
        return out
      }
      if positive and unknown_present {
        if is_and {
          let never_true = constant_predicate(current, 0)
          let out: PredResult? = never_true
          return out
        }
        var filtered: List[Int] = []
        for root in kept {
          if predicate_constant(current.nodes, current.steps, root) == null { filtered += [root] }
        }
        kept = filtered
      }
      var flat_kept: List[Int] = []
      for root in kept {
        match current.nodes[root] {
          PredAnd(inner) => if is_and { flat_kept += inner } else { flat_kept += [root] },
          PredOr(inner) => if is_and { flat_kept += [root] } else { flat_kept += inner },
          else => { flat_kept += [root] },
        }
      }
      kept = flat_kept
      if kept.len() == 1 {
        let out: PredResult? = PredResult(build: current, root: kept[0])
        return out
      }
      if positive and is_and {
        if and_chain_contradiction(current.nodes, current.steps, current.metas, kept) {
          let never_true = constant_predicate(current, 0)
          let out: PredResult? = never_true
          return out
        }
      }
      let node_index = current.nodes.len()
      let node = if is_and { PredAnd(kept) } else { PredOr(kept) }
      let next = PredBuild(nodes: current.nodes + [node], steps: current.steps, metas: current.metas)
      let out: PredResult? = PredResult(build: next, root: node_index)
      out
    },
    FUnaryOp(ast.LogicalNot, child) => {
      let compiled = compile_pred_node(flat_nodes, child, build, !positive)
      if compiled == null {
        let none: PredResult? = null
        return none
      }
      let done = compiled
      let child_constant = predicate_constant(done.build.nodes, done.build.steps, done.root)
      if child_constant != null {
        let code = child_constant ?? 0
        let flipped = if code == 1 { 0 } else if code == 0 { 1 } else { 2 }
        match done.build.nodes[done.root] {
          PredAtom(step_index) => {
            let old = done.build.steps[step_index]
            let patched = FilterStep(kind: 9, col: 0, op: flipped, ival: 0, ival2: 0, rval: 0.0, rval2: 0.0, target: 0, ivals: [], rvals: [], negated: false)
            let next = PredBuild(nodes: done.build.nodes, steps: done.build.steps[..step_index] + [patched] + done.build.steps[step_index + 1..], metas: done.build.metas)
            let out: PredResult? = PredResult(build: next, root: done.root)
            return out
          },
          else => {},
        }
      }
      match done.build.nodes[done.root] {
        PredAtom(step_index) => {
          let old = done.build.steps[step_index]
          let flipped = negate_step(old)
          if flipped != null {
            let patched = flipped ?? old
            let steps = done.build.steps[..step_index] + [patched] + done.build.steps[step_index + 1..]
            let next = PredBuild(nodes: done.build.nodes, steps: steps, metas: done.build.metas)
            let out: PredResult? = PredResult(build: next, root: done.root)
            return out
          }
        },
        else => {},
      }
      let node_index = done.build.nodes.len()
      let next = PredBuild(nodes: done.build.nodes + [PredNot(done.root)], steps: done.build.steps, metas: done.build.metas)
      let out: PredResult? = PredResult(build: next, root: node_index)
      out
    },
    FBoolOfNode(child) => compile_pred_node(flat_nodes, child, build, positive),
    FCollateNode(child) => compile_pred_node(flat_nodes, child, build, positive),
    else => {
      let before = build.steps.len()
      let atom_build = compile_filter_node(FilterBuild(steps: build.steps, metas: build.metas, ok: true), flat_nodes, index)
      if !atom_build.ok or atom_build.steps.len() != before + 1 {
        let none: PredResult? = null
        return none
      }
      let node_index = build.nodes.len()
      let next = PredBuild(nodes: build.nodes + [PredAtom(before)], steps: atom_build.steps, metas: atom_build.metas)
      let out: PredResult? = PredResult(build: next, root: node_index)
      out
    },
  }
}

type NormState = {nodes: List[PredNode], steps: List[FilterStep]}
type NormResult = {state: NormState, root: Int}

pure nnf_chain(state_in: NormState, children: List[Int], is_and_out: Bool, negate_children: Bool) -> NormResult {
  var state = state_in
  var roots: List[Int] = []
  for child in children {
    let result = nnf_node(state, child, negate_children)
    state = result.state
    roots += [result.root]
  }
  var flat: List[Int] = []
  for root in roots {
    match state.nodes[root] {
      PredAnd(inner) => if is_and_out { flat += inner } else { flat += [root] },
      PredOr(inner) => if is_and_out { flat += [root] } else { flat += inner },
      else => { flat += [root] },
    }
  }
  if flat.len() == 1 {
    let single: NormResult = NormResult(state: state, root: flat[0])
    return single
  }
  let node = if is_and_out { PredAnd(flat) } else { PredOr(flat) }
  let root = state.nodes.len()
  NormResult(state: NormState(nodes: state.nodes + [node], steps: state.steps), root: root)
}

pure nnf_node(state: NormState, index: Int, negate: Bool) -> NormResult {
  match state.nodes[index] {
    PredAtom(step_index) => if !negate {
      NormResult(state: state, root: index)
    } else {
      let old = state.steps[step_index]
      let flipped = negate_step(old)
      if flipped != null {
        let patched = flipped ?? old
        let steps = state.steps[..step_index] + [patched] + state.steps[step_index + 1..]
        NormResult(state: NormState(nodes: state.nodes, steps: steps), root: index)
      } else {
        let root = state.nodes.len()
        NormResult(state: NormState(nodes: state.nodes + [PredNot(index)], steps: state.steps), root: root)
      }
    },
    PredNot(child) => nnf_node(state, child, !negate),
    PredAnd(children) => nnf_chain(state, children, !negate, negate),
    PredOr(children) => nnf_chain(state, children, negate, negate),
  }
}

## Compiles a filter expression into atom steps and a predicate tree, or null when it uses shapes outside the fast subset.
export pure compile_filter(expr: FExpr) -> FilterProgram? {
  let flat = flatten(expr)
  let built = compile_pred_node(flat.nodes, flat.root, PredBuild(nodes: [], steps: [], metas: []), true)
  if built == null {
    let none: FilterProgram? = null
    return none
  }
  let done = built
  let normalized = nnf_node(NormState(nodes: done.build.nodes, steps: done.build.steps), done.root, false)
  let program: FilterProgram? = FilterProgram(steps: normalized.state.steps, metas: done.build.metas, nodes: normalized.state.nodes, root: normalized.root)
  program
}

## Returns 1 when the program is true for every row, 0 when it is never true (false or unknown), 2 when it is always unknown, or null when it depends on the row.
export pure filter_program_constant(program: FilterProgram) -> Int? {
  if program.root < 0 or program.root >= program.nodes.len() { return null }
  predicate_constant(program.nodes, program.steps, program.root)
}

## One-step filter program specialization for the common column comparison shapes.
export type SimpleFilter = {kind: Int, col: Int, op: Int, ival: Int, ival2: Int, rval: Float, rval2: Float, negated: Bool, ivals: List[Int], rvals: List[Float]}

## Projects a one-step filter program into a SimpleFilter, or null for longer or unsupported programs.
export pure compile_simple_filter(program: FilterProgram) -> SimpleFilter? {
  if program.steps.len() != 1 or program.nodes.len() != 1 {
    let none: SimpleFilter? = null
    return none
  }
  let node = program.nodes[0]
  match node {
    PredAtom(_) => {},
    else => {
      let none: SimpleFilter? = null
      return none
    },
  }
  let step = program.steps[0]
  let out: SimpleFilter? = SimpleFilter(kind: step.kind, col: step.col, op: step.op, ival: step.ival, ival2: step.ival2, rval: step.rval, rval2: step.rval2, negated: step.negated, ivals: step.ivals, rvals: step.rvals)
  out
}

## Evaluates a SimpleFilter with fast integer/real paths and falls back to the full program for mixed values.
export pure eval_simple_filter(simple: SimpleFilter, program: FilterProgram, row: List[value.Value]) -> value.Truth {
  let kind = simple.kind
  if kind == 0 {
    let left = row[simple.col]
    let code = simple.op
    let ival = simple.ival
    match left {
      value.SqlInt(li) => {
        let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
        if holds { return value.IsTrue }
        return value.IsFalse
      },
      value.SqlNull => return value.IsUnknown,
      else => return eval_filter_program(program, row),
    }
  }
  if kind == 1 {
    let left = row[simple.col]
    let code = simple.op
    let rval = simple.rval
    match left {
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { return value.IsUnknown }
        let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }
        if holds { return value.IsTrue }
        return value.IsFalse
      },
      value.SqlNull => return value.IsUnknown,
      else => return eval_filter_program(program, row),
    }
  }
  if kind == 2 {
    let item = row[simple.col]
    let isnull = match item {
      value.SqlNull => true,
      value.SqlReal(real_value) => number.real_is_nan(real_value),
      else => false,
    }
    let answer = if simple.negated { !isnull } else { isnull }
    if answer { return value.IsTrue }
    return value.IsFalse
  }
  if kind == 3 {
    let left = row[simple.col]
    let low = simple.ival
    let high = simple.ival2
    match left {
      value.SqlInt(li) => {
        var code = 1
        if li < low or li > high { code = 0 }
        if simple.negated { code = if code == 1 { 0 } else { 1 } }
        return truth_from_code(code)
      },
      value.SqlNull => return value.IsUnknown,
      else => return eval_filter_program(program, row),
    }
  }
  if kind == 5 {
    let left = row[simple.col]
    match left {
      value.SqlInt(si) => {
        var matched = false
        for item in simple.ivals {
          if item == si { matched = true; break }
        }
        var base = if matched { 1 } else { 0 }
        if simple.negated { base = if base == 1 { 0 } else { 1 } }
        return truth_from_code(base)
      },
      value.SqlNull => return value.IsUnknown,
      else => return eval_filter_program(program, row),
    }
  }
  if kind == 6 {
    let left = row[simple.col]
    match left {
      value.SqlReal(sr) => {
        if number.real_is_nan(sr) { return value.IsUnknown }
        var matched = false
        for item in simple.rvals {
          if item == sr { matched = true; break }
        }
        var base = if matched { 1 } else { 0 }
        if simple.negated { base = if base == 1 { 0 } else { 1 } }
        return truth_from_code(base)
      },
      value.SqlNull => return value.IsUnknown,
      else => return eval_filter_program(program, row),
    }
  }
  if kind == 8 {
    return arithmetic.truth_of(row[simple.col])
  }
  if kind == 9 {
    return truth_from_code(simple.op)
  }
  eval_filter_program(program, row)
}

## Rewrites a filter program's column references through a source-position to compact-index map, or returns null when a referenced position is absent.
export pure filter_remap(program: FilterProgram, position_map: List[Int]) -> FilterProgram? {
  var steps: List[FilterStep] = []
  for step in program.steps {
    let kind = step.kind
    var col = step.col
    if kind <= 8 {
      if col < 0 or col >= position_map.len() {
        let none: FilterProgram? = null
        return none
      }
      let mapped = position_map[col]
      if mapped < 0 {
        let none: FilterProgram? = null
        return none
      }
      col = mapped
    } else {
      col = 0
    }
    steps += [FilterStep(kind: kind, col: col, op: step.op, ival: step.ival, ival2: step.ival2, rval: step.rval, rval2: step.rval2, target: step.target, ivals: step.ivals, rvals: step.rvals, negated: step.negated)]
  }
  let out: FilterProgram? = FilterProgram(steps: steps, metas: program.metas, nodes: program.nodes, root: program.root)
  out
}

pure append_expr_positions(expr: FExpr, positions: List[Int]) -> List[Int]? {
  match expr {
    FLiteral(_) => positions,
    FLitAffinity(_, _) => positions,
    FBoolean(_) => positions,
    FParameter(_) => positions,
    FColumn(depth, position, _, _) => if depth == 0 { positions + [position] } else { null },
    FColumnConst(_, depth, position, _, _, _) => if depth == 0 { positions + [position] } else { null },
    FColumnIsNull(depth, position, _) => if depth == 0 { positions + [position] } else { null },
    FUnary(_, inner, _, _) => append_expr_positions(inner, positions),
    FCollate(inner, _) => append_expr_positions(inner, positions),
    FCompare(_, left, right, _, _, _, _) => {
      let first = append_expr_positions(left, positions)
      if first == null { return null }
      append_expr_positions(right, first ?? positions)
    },
    FIs(left, right, _, _, _, _, _) => {
      let first = append_expr_positions(left, positions)
      if first == null { return null }
      append_expr_positions(right, first ?? positions)
    },
    FIsTruth(left, _, _, _, _) => append_expr_positions(left, positions),
    FBoolOf(left, _, _) => append_expr_positions(left, positions),
    FLogicalChain(items, _, _, _) => {
      var current = positions
      for item in items {
        let next = append_expr_positions(item, current)
        if next == null { return null }
        current = next ?? current
      }
      current
    },
    FArith(_, left, right, _, _) => {
      let first = append_expr_positions(left, positions)
      if first == null { return null }
      append_expr_positions(right, first ?? positions)
    },
    FBetween(subject, low, high, _, _, _, _, _, _, _) => {
      let first = append_expr_positions(subject, positions)
      if first == null { return null }
      let second = append_expr_positions(low, first ?? positions)
      if second == null { return null }
      append_expr_positions(high, second ?? positions)
    },
    FInList(subject, items, _, _, _, _, _) => {
      let first = append_expr_positions(subject, positions)
      if first == null { return null }
      var current = first ?? positions
      for item in items {
        let next = append_expr_positions(item, current)
        if next == null { return null }
        current = next ?? current
      }
      current
    },
    FInSubquery(subject, _, _, _, _) => append_expr_positions(subject, positions),
    FCase(_, conditions, results, has_otherwise, otherwise, _, _) => {
      var current = positions
      for condition in conditions {
        let next = append_expr_positions(condition, current)
        if next == null { return null }
        current = next ?? current
      }
      for result in results {
        let next = append_expr_positions(result, current)
        if next == null { return null }
        current = next ?? current
      }
      if has_otherwise { return append_expr_positions(otherwise, current) }
      current
    },
    FCast(inner, _, _) => append_expr_positions(inner, positions),
  }
}

## Column positions read by a compiled expression at scope depth zero, or null when it reads another depth.
export pure fexpr_positions(expr: FExpr) -> List[Int]? {
  append_expr_positions(expr, [])
}

## Column positions referenced by atoms of a compiled filter program.
export pure filter_positions(program: FilterProgram) -> List[Int] {
  var out: List[Int] = []
  for step in program.steps {
    if step.kind <= 8 {
      var seen = false
      for existing in out {
        if existing == step.col { seen = true }
      }
      if !seen { out += [step.col] }
    }
  }
  out
}

pure filter_in_list_truth(subject: value.Value, items: List[value.Value], negated: Bool, affinity: value.Affinity, collation: value.Collation) -> value.Truth {
  var matched = false
  var saw_unknown = false
  var index = 0
  while index < items.len() {
    let field_truth = compare_truth_fast(affinity, ast.Equal, subject, items[index], collation)
    if field_truth == value.IsTrue {
      matched = true
      break
    }
    if field_truth == value.IsUnknown { saw_unknown = true }
    index += 1
  }
  var base_truth = value.IsFalse
  if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
  if negated {
    if base_truth == value.IsTrue { value.IsFalse } else if base_truth == value.IsFalse { value.IsTrue } else { value.IsUnknown }
  } else {
    base_truth
  }
}

pure int_real_order(integer: Int, real_value: Float) -> Int {
  if real_value < -9223372036854775808.0 { return 1 }
  if real_value >= 9223372036854775808.0 { return -1 }
  let truncated = number.real_to_integer(real_value)
  if integer < truncated { return -1 }
  if integer > truncated { return 1 }
  let as_real = integer.float()
  if as_real < real_value { return -1 }
  if as_real > real_value { return 1 }
  0
}

pure eval_atom_code(step: FilterStep, meta: FilterMeta, row: List[value.Value]) -> Int {
  let kind = step.kind
  if kind == 0 {
    let left = row[step.col]
    let ival = step.ival
    let code = step.op
    let truth = match left {
      value.SqlInt(li) => {
        let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
        if holds { 1 } else { 0 }
      },
      value.SqlNull => 2,
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else {
          let order = 0 - int_real_order(ival, lr)
          let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
          if holds { 1 } else { 0 }
        }
      },
      else => truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival))),
    }
    return truth
  }
  if kind == 1 {
    let left = row[step.col]
    let rval = step.rval
    let code = step.op
    let truth = match left {
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }; if holds { 1 } else { 0 } }
      },
      value.SqlInt(li) => {
        let order = int_real_order(li, rval)
        let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
        if holds { 1 } else { 0 }
      },
      value.SqlNull => 2,
      else => truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval))),
    }
    return truth
  }
  if kind == 2 {
    let item = row[step.col]
    let isnull = null_truth_single(item)
    let answer = if step.negated { !isnull } else { isnull }
    if answer { return 1 }
    return 0
  }
  if kind == 3 {
    let left = row[step.col]
    let low = step.ival
    let high = step.ival2
    let truth = match left {
      value.SqlInt(li) => {
        var code = 1
        if li < low or li > high { code = 0 }
        if step.negated { code = if code == 1 { 0 } else { 1 } }
        code
      },
      value.SqlNull => 2,
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { truth_to_code(between_fallback(meta, left, value.SqlInt(low), value.SqlInt(high), step.negated)) }
      },
      else => truth_to_code(between_fallback(meta, left, value.SqlInt(low), value.SqlInt(high), step.negated)),
    }
    return truth
  }
  if kind == 4 {
    let left = row[step.col]
    let low = step.rval
    let high = step.rval2
    let truth = match left {
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { var code = 1; if lr < low or lr > high { code = 0 }; if step.negated { code = if code == 1 { 0 } else { 1 } }; code }
      },
      value.SqlNull => 2,
      else => truth_to_code(between_fallback(meta, left, value.SqlReal(low), value.SqlReal(high), step.negated)),
    }
    return truth
  }
  if kind == 5 {
    let left = row[step.col]
    let ivals = step.ivals
    let truth = match left {
      value.SqlInt(si) => {
        let matched = si in ivals
        var base = if matched { 1 } else { 0 }
        if step.negated { base = if base == 1 { 0 } else { 1 } }
        base
      },
      value.SqlNull => 2,
      else => truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation)),
    }
    return truth
  }
  if kind == 6 {
    let left = row[step.col]
    let rvals = step.rvals
    let truth = match left {
      value.SqlReal(sr) => {
        if number.real_is_nan(sr) { 2 } else {
          let matched = sr in rvals
          var base = if matched { 1 } else { 0 }
          if step.negated { base = if base == 1 { 0 } else { 1 } }
          base
        }
      },
      value.SqlNull => 2,
      else => truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation)),
    }
    return truth
  }
  if kind == 7 {
    let subject = row[step.col]
    let membership = meta.membership ?? InMembership(affinity: value.BlobAffinity, collation: value.Binary, column_affinity: value.BlobAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0)
    return truth_to_code(membership_truth(subject, membership, step.negated))
  }
  if kind == 8 {
    return truth_to_code(arithmetic.truth_of(row[step.col]))
  }
  if kind == 9 {
    return step.op
  }
  2
}

pure eval_predicate_code(program: FilterProgram, index: Int, row: List[value.Value]) -> Int {
  match program.nodes[index] {
    PredAtom(step_index) => eval_atom_code(program.steps[step_index], program.metas[step_index], row),
    PredNot(child) => {
      let truth = eval_predicate_code(program, child, row)
      if truth == 1 { return 0 } else if truth == 0 { return 1 } else { return 2 }
    },
    PredAnd(children) => {
      var saw_unknown = false
      for child in children {
        let child_node = program.nodes[child]
        var truth = 0
        match child_node {
          PredAtom(step_index) => {
            let step = program.steps[step_index]
            let kind = step.kind
            if kind == 0 {
              let left = row[step.col]
              let ival = step.ival
              let code = step.op
              match left {
                value.SqlInt(li) => {
                  let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if number.real_is_nan(lr) { truth = 2 } else {
                    let order = 0 - int_real_order(ival, lr)
                    let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival)))
                },
              }
            } else if kind == 1 {
              let left = row[step.col]
              let rval = step.rval
              let code = step.op
              match left {
                value.SqlReal(lr) => {
                  if number.real_is_nan(lr) { truth = 2 } else {
                    let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                value.SqlInt(li) => {
                  let order = int_real_order(li, rval)
                  let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval)))
                },
              }
            } else if kind == 2 {
              let item = row[step.col]
              let isnull = match item {
                value.SqlNull => true,
                value.SqlReal(real_value) => number.real_is_nan(real_value),
                else => false,
              }
              let answer = if step.negated { !isnull } else { isnull }
              truth = if answer { 1 } else { 0 }
            } else if kind == 5 {
              let left = row[step.col]
              let ivals = step.ivals
              match left {
                value.SqlInt(si) => {
                  let matched = si in ivals
                  var base = if matched { 1 } else { 0 }
                  if step.negated { base = if base == 1 { 0 } else { 1 } }
                  truth = base
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation))
                },
              }
            } else if kind == 6 {
              let left = row[step.col]
              let rvals = step.rvals
              match left {
                value.SqlReal(sr) => {
                  if number.real_is_nan(sr) { truth = 2 } else {
                    let matched = sr in rvals
                    var base = if matched { 1 } else { 0 }
                    if step.negated { base = if base == 1 { 0 } else { 1 } }
                    truth = base
                  }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation))
                },
              }
            } else {
              truth = eval_atom_code(step, program.metas[step_index], row)
            }
          },
          else => { truth = eval_predicate_code(program, child, row) },
        }
        if truth == 0 { return 0 }
        if truth == 2 { saw_unknown = true }
      }
      if saw_unknown { return 2 }
      1
    },
    PredOr(children) => {
      var saw_unknown = false
      for child in children {
        let child_node = program.nodes[child]
        var truth = 0
        match child_node {
          PredAtom(step_index) => {
            let step = program.steps[step_index]
            let kind = step.kind
            if kind == 0 {
              let left = row[step.col]
              let ival = step.ival
              let code = step.op
              match left {
                value.SqlInt(li) => {
                  let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if number.real_is_nan(lr) { truth = 2 } else {
                    let order = 0 - int_real_order(ival, lr)
                    let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival)))
                },
              }
            } else if kind == 1 {
              let left = row[step.col]
              let rval = step.rval
              let code = step.op
              match left {
                value.SqlReal(lr) => {
                  if number.real_is_nan(lr) { truth = 2 } else {
                    let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                value.SqlInt(li) => {
                  let order = int_real_order(li, rval)
                  let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval)))
                },
              }
            } else if kind == 2 {
              let item = row[step.col]
              let isnull = match item {
                value.SqlNull => true,
                value.SqlReal(real_value) => number.real_is_nan(real_value),
                else => false,
              }
              let answer = if step.negated { !isnull } else { isnull }
              truth = if answer { 1 } else { 0 }
            } else if kind == 5 {
              let left = row[step.col]
              let ivals = step.ivals
              match left {
                value.SqlInt(si) => {
                  let matched = si in ivals
                  var base = if matched { 1 } else { 0 }
                  if step.negated { base = if base == 1 { 0 } else { 1 } }
                  truth = base
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation))
                },
              }
            } else if kind == 6 {
              let left = row[step.col]
              let rvals = step.rvals
              match left {
                value.SqlReal(sr) => {
                  if number.real_is_nan(sr) { truth = 2 } else {
                    let matched = sr in rvals
                    var base = if matched { 1 } else { 0 }
                    if step.negated { base = if base == 1 { 0 } else { 1 } }
                    truth = base
                  }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, step.negated, meta.affinity, meta.collation))
                },
              }
            } else {
              truth = eval_atom_code(step, program.metas[step_index], row)
            }
          },
          else => { truth = eval_predicate_code(program, child, row) },
        }
        if truth == 1 { return 1 }
        if truth == 2 { saw_unknown = true }
      }
      if saw_unknown { return 2 }
      0
    },
  }
}

## Evaluates a compiled filter program over one already-split source row to SQLite three-valued truth.
export pure eval_filter_program(program: FilterProgram, row: List[value.Value]) -> value.Truth {
  truth_from_code(eval_predicate_code(program, program.root, row))
}

## A lowered filter program with parallel step arrays so hot row evaluation reads primitives by index instead of copying step records.
export type FastProgram = {
  kinds: List[Int],
  cols: List[Int],
  ops: List[Int],
  ivals: List[Int],
  ivals2: List[Int],
  rvals: List[Float],
  rvals2: List[Float],
  ival_lists: List[List[Int]],
  rval_lists: List[List[Float]],
  negations: List[Bool],
  metas: List[FilterMeta],
  nodes: List[PredNode],
  root: Int,
  child_codes: List[List[Int]],
}

## A FastProgram with no steps or predicate nodes.
export pure empty_program() -> FastProgram {
  FastProgram(kinds: [], cols: [], ops: [], ivals: [], ivals2: [], rvals: [], rvals2: [], ival_lists: [], rval_lists: [], negations: [], metas: [], nodes: [], root: 0, child_codes: [])
}

pure build_child_codes(nodes: List[PredNode]) -> List[List[Int]] {
  var out: List[List[Int]] = []
  for node in nodes {
    match node {
      PredAnd(children) => {
        var codes: List[Int] = []
        for child in children {
          match nodes[child] {
            PredAtom(step_index) => { codes += [step_index + 1] },
            else => { codes += [0 - child - 1] },
          }
        }
        out += [codes]
      },
      PredOr(children) => {
        var codes: List[Int] = []
        for child in children {
          match nodes[child] {
            PredAtom(step_index) => { codes += [step_index + 1] },
            else => { codes += [0 - child - 1] },
          }
        }
        out += [codes]
      },
      else => { out += [[]] },
    }
  }
  out
}

## Lowers a compiled filter program into parallel step arrays once per statement.
export pure lower_program(program: FilterProgram) -> FastProgram {
  var kinds: List[Int] = []
  var cols: List[Int] = []
  var ops: List[Int] = []
  var ivals: List[Int] = []
  var ivals2: List[Int] = []
  var rvals: List[Float] = []
  var rvals2: List[Float] = []
  var ival_lists: List[List[Int]] = []
  var rval_lists: List[List[Float]] = []
  var negations: List[Bool] = []
  for step in program.steps {
    kinds += [step.kind]
    cols += [step.col]
    ops += [step.op]
    ivals += [step.ival]
    ivals2 += [step.ival2]
    rvals += [step.rval]
    rvals2 += [step.rval2]
    ival_lists += [step.ivals]
    rval_lists += [step.rvals]
    negations += [step.negated]
  }
  FastProgram(kinds: kinds, cols: cols, ops: ops, ivals: ivals, ivals2: ivals2, rvals: rvals, rvals2: rvals2, ival_lists: ival_lists, rval_lists: rval_lists, negations: negations, metas: program.metas, nodes: program.nodes, root: program.root, child_codes: build_child_codes(program.nodes))
}

pure eval_fast_atom(program: FastProgram, step_index: Int, row: List[value.Value]) -> Int {
  let kind = program.kinds[step_index]
  if kind == 0 {
    let left = row[program.cols[step_index]]
    let ival = program.ivals[step_index]
    let code = program.ops[step_index]
    let truth = match left {
      value.SqlInt(li) => {
        let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
        if holds { 1 } else { 0 }
      },
      value.SqlNull => 2,
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else {
          let order = 0 - int_real_order(ival, lr)
          let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
          if holds { 1 } else { 0 }
        }
      },
      else => {
        let meta = program.metas[step_index]
        truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival)))
      },
    }
    return truth
  }
  if kind == 1 {
    let left = row[program.cols[step_index]]
    let rval = program.rvals[step_index]
    let code = program.ops[step_index]
    let truth = match left {
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }; if holds { 1 } else { 0 } }
      },
      value.SqlInt(li) => {
        let order = int_real_order(li, rval)
        let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
        if holds { 1 } else { 0 }
      },
      value.SqlNull => 2,
      else => {
        let meta = program.metas[step_index]
        truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval)))
      },
    }
    return truth
  }
  if kind == 2 {
    let item = row[program.cols[step_index]]
    let isnull = match item {
      value.SqlNull => true,
      value.SqlReal(real_value) => number.real_is_nan(real_value),
      else => false,
    }
    let answer = if program.negations[step_index] { !isnull } else { isnull }
    if answer { return 1 }
    return 0
  }
  if kind == 3 {
    let left = row[program.cols[step_index]]
    let low = program.ivals[step_index]
    let high = program.ivals2[step_index]
    let negated = program.negations[step_index]
    let truth = match left {
      value.SqlInt(li) => {
        var code = 1
        if li < low or li > high { code = 0 }
        if negated { code = if code == 1 { 0 } else { 1 } }
        code
      },
      value.SqlNull => 2,
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)) }
      },
      else => truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)),
    }
    return truth
  }
  if kind == 4 {
    let left = row[program.cols[step_index]]
    let low = program.rvals[step_index]
    let high = program.rvals2[step_index]
    let negated = program.negations[step_index]
    let truth = match left {
      value.SqlReal(lr) => {
        if number.real_is_nan(lr) { 2 } else { var code = 1; if lr < low or lr > high { code = 0 }; if negated { code = if code == 1 { 0 } else { 1 } }; code }
      },
      value.SqlNull => 2,
      else => truth_to_code(between_fallback(program.metas[step_index], left, value.SqlReal(low), value.SqlReal(high), negated)),
    }
    return truth
  }
  if kind == 5 {
    let left = row[program.cols[step_index]]
    let ivals = program.ival_lists[step_index]
    let negated = program.negations[step_index]
    let truth = match left {
      value.SqlInt(si) => {
        let matched = si in ivals
        var base = if matched { 1 } else { 0 }
        if negated { base = if base == 1 { 0 } else { 1 } }
        base
      },
      value.SqlNull => 2,
      else => {
        let meta = program.metas[step_index]
        truth_to_code(filter_in_list_truth(left, meta.values, negated, meta.affinity, meta.collation))
      },
    }
    return truth
  }
  if kind == 6 {
    let left = row[program.cols[step_index]]
    let rvals = program.rval_lists[step_index]
    let negated = program.negations[step_index]
    let truth = match left {
      value.SqlReal(sr) => {
        if number.real_is_nan(sr) { 2 } else {
          let matched = sr in rvals
          var base = if matched { 1 } else { 0 }
          if negated { base = if base == 1 { 0 } else { 1 } }
          base
        }
      },
      value.SqlNull => 2,
      else => {
        let meta = program.metas[step_index]
        truth_to_code(filter_in_list_truth(left, meta.values, negated, meta.affinity, meta.collation))
      },
    }
    return truth
  }
  if kind == 7 {
    let subject = row[program.cols[step_index]]
    let meta = program.metas[step_index]
    let membership = meta.membership ?? InMembership(affinity: value.BlobAffinity, collation: value.Binary, column_affinity: value.BlobAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0)
    return truth_to_code(membership_truth(subject, membership, program.negations[step_index]))
  }
  if kind == 8 {
    return truth_to_code(arithmetic.truth_of(row[program.cols[step_index]]))
  }
  if kind == 9 {
    return program.ops[step_index]
  }
  2
}

pure holds_code(code: Int, order: Int) -> Int {
  let holds = if code == 0 { order < 0 } else if code == 1 { order <= 0 } else if code == 2 { order > 0 } else if code == 3 { order >= 0 } else if code == 4 { order != 0 } else { order == 0 }
  if holds { 1 } else { 0 }
}

pure eval_fast_node(program: FastProgram, index: Int, row: List[value.Value]) -> Int {
  match program.nodes[index] {
    PredAtom(step_index) => eval_fast_atom(program, step_index, row),
    PredNot(child) => {
      let truth = eval_fast_node(program, child, row)
      if truth == 1 { return 0 } else if truth == 0 { return 1 } else { return 2 }
    },
    PredAnd(children) => {
      let codes = program.child_codes[index]
      var saw_unknown = false
      for child_code in codes {
        var truth = 0
        if child_code > 0 {
            let step_index = child_code - 1
            let kind = program.kinds[step_index]
            if kind == 0 {
              let left = row[program.cols[step_index]]
              let ival = program.ivals[step_index]
              let code = program.ops[step_index]
              match left {
                value.SqlInt(li) => {
                  let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    let order = 0 - int_real_order(ival, lr)
                    truth = holds_code(code, order)
                  }
                },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival)))
                },
              }
            } else if kind == 1 {
              let left = row[program.cols[step_index]]
              let rval = program.rvals[step_index]
              let code = program.ops[step_index]
              match left {
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                value.SqlInt(li) => {
                  let order = int_real_order(li, rval)
                  truth = holds_code(code, order)
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval)))
                },
              }
            } else if kind == 2 {
              let item = row[program.cols[step_index]]
              let isnull = match item {
                value.SqlNull => true,
                value.SqlReal(real_value) => real_value != real_value,
                else => false,
              }
              let answer = if program.negations[step_index] { !isnull } else { isnull }
              truth = if answer { 1 } else { 0 }
            } else if kind == 3 {
              let left = row[program.cols[step_index]]
              let low = program.ivals[step_index]
              let high = program.ivals2[step_index]
              let negated = program.negations[step_index]
              match left {
                value.SqlInt(li) => {
                  var code = 1
                  if li < low or li > high { code = 0 }
                  if negated { code = if code == 1 { 0 } else { 1 } }
                  truth = code
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)) }
                },
                else => { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)) },
              }
            } else if kind == 4 {
              let left = row[program.cols[step_index]]
              let low = program.rvals[step_index]
              let high = program.rvals2[step_index]
              let negated = program.negations[step_index]
              match left {
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    var code = 1
                    if lr < low or lr > high { code = 0 }
                    if negated { code = if code == 1 { 0 } else { 1 } }
                    truth = code
                  }
                },
                value.SqlNull => { truth = 2 },
                else => { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlReal(low), value.SqlReal(high), negated)) },
              }
            } else if kind == 5 {
              let left = row[program.cols[step_index]]
              let ivals = program.ival_lists[step_index]
              match left {
                value.SqlInt(si) => {
                  let matched = si in ivals
                  var base = if matched { 1 } else { 0 }
                  if program.negations[step_index] { base = if base == 1 { 0 } else { 1 } }
                  truth = base
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, program.negations[step_index], meta.affinity, meta.collation))
                },
              }
            } else if kind == 6 {
              let left = row[program.cols[step_index]]
              let rvals = program.rval_lists[step_index]
              match left {
                value.SqlReal(sr) => {
                  if sr != sr { truth = 2 } else {
                    let matched = sr in rvals
                    var base = if matched { 1 } else { 0 }
                    if program.negations[step_index] { base = if base == 1 { 0 } else { 1 } }
                    truth = base
                  }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, program.negations[step_index], meta.affinity, meta.collation))
                },
              }
            } else {
              truth = eval_fast_atom(program, step_index, row)
            }
        } else {
          truth = eval_fast_node(program, 0 - child_code - 1, row)
        }
        if truth == 0 { return 0 }
        if truth == 2 { saw_unknown = true }
      }
      if saw_unknown { return 2 }
      1
    },
    PredOr(children) => {
      let codes = program.child_codes[index]
      var saw_unknown = false
      for child_code in codes {
        var truth = 0
        if child_code > 0 {
            let step_index = child_code - 1
            let kind = program.kinds[step_index]
            if kind == 0 {
              let left = row[program.cols[step_index]]
              let ival = program.ivals[step_index]
              let code = program.ops[step_index]
              match left {
                value.SqlInt(li) => {
                  let holds = if code == 0 { li < ival } else if code == 1 { li <= ival } else if code == 2 { li > ival } else if code == 3 { li >= ival } else if code == 4 { li != ival } else { li == ival }
                  truth = if holds { 1 } else { 0 }
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    let order = 0 - int_real_order(ival, lr)
                    truth = holds_code(code, order)
                  }
                },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlInt(ival)))
                },
              }
            } else if kind == 1 {
              let left = row[program.cols[step_index]]
              let rval = program.rvals[step_index]
              let code = program.ops[step_index]
              match left {
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    let holds = if code == 0 { lr < rval } else if code == 1 { lr <= rval } else if code == 2 { lr > rval } else if code == 3 { lr >= rval } else if code == 4 { lr != rval } else { lr == rval }
                    truth = if holds { 1 } else { 0 }
                  }
                },
                value.SqlInt(li) => {
                  let order = int_real_order(li, rval)
                  truth = holds_code(code, order)
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(compare_column_literal(op_from_code(code), meta.affinity, meta.collation, left, value.SqlReal(rval)))
                },
              }
            } else if kind == 2 {
              let item = row[program.cols[step_index]]
              let isnull = match item {
                value.SqlNull => true,
                value.SqlReal(real_value) => real_value != real_value,
                else => false,
              }
              let answer = if program.negations[step_index] { !isnull } else { isnull }
              truth = if answer { 1 } else { 0 }
            } else if kind == 3 {
              let left = row[program.cols[step_index]]
              let low = program.ivals[step_index]
              let high = program.ivals2[step_index]
              let negated = program.negations[step_index]
              match left {
                value.SqlInt(li) => {
                  var code = 1
                  if li < low or li > high { code = 0 }
                  if negated { code = if code == 1 { 0 } else { 1 } }
                  truth = code
                },
                value.SqlNull => { truth = 2 },
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)) }
                },
                else => { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlInt(low), value.SqlInt(high), negated)) },
              }
            } else if kind == 4 {
              let left = row[program.cols[step_index]]
              let low = program.rvals[step_index]
              let high = program.rvals2[step_index]
              let negated = program.negations[step_index]
              match left {
                value.SqlReal(lr) => {
                  if lr != lr { truth = 2 } else {
                    var code = 1
                    if lr < low or lr > high { code = 0 }
                    if negated { code = if code == 1 { 0 } else { 1 } }
                    truth = code
                  }
                },
                value.SqlNull => { truth = 2 },
                else => { truth = truth_to_code(between_fallback(program.metas[step_index], left, value.SqlReal(low), value.SqlReal(high), negated)) },
              }
            } else if kind == 5 {
              let left = row[program.cols[step_index]]
              let ivals = program.ival_lists[step_index]
              match left {
                value.SqlInt(si) => {
                  let matched = si in ivals
                  var base = if matched { 1 } else { 0 }
                  if program.negations[step_index] { base = if base == 1 { 0 } else { 1 } }
                  truth = base
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, program.negations[step_index], meta.affinity, meta.collation))
                },
              }
            } else if kind == 6 {
              let left = row[program.cols[step_index]]
              let rvals = program.rval_lists[step_index]
              match left {
                value.SqlReal(sr) => {
                  if sr != sr { truth = 2 } else {
                    let matched = sr in rvals
                    var base = if matched { 1 } else { 0 }
                    if program.negations[step_index] { base = if base == 1 { 0 } else { 1 } }
                    truth = base
                  }
                },
                value.SqlNull => { truth = 2 },
                else => {
                  let meta = program.metas[step_index]
                  truth = truth_to_code(filter_in_list_truth(left, meta.values, program.negations[step_index], meta.affinity, meta.collation))
                },
              }
            } else {
              truth = eval_fast_atom(program, step_index, row)
            }
        } else {
          truth = eval_fast_node(program, 0 - child_code - 1, row)
        }
        if truth == 1 { return 1 }
        if truth == 2 { saw_unknown = true }
      }
      if saw_unknown { return 2 }
      0
    },
  }
}

## Evaluates a lowered filter program over one already-split source row to SQLite three-valued truth.
export pure eval_fast_program(program: FastProgram, row: List[value.Value]) -> value.Truth {
  let code = eval_fast_node(program, program.root, row)
  if code == 1 {
    value.IsTrue
  } else if code == 0 {
    value.IsFalse
  } else {
    value.IsUnknown
  }
}

## Reports whether a lowered filter program holds for one already-split source row.
export pure eval_fast_keep(program: FastProgram, row: List[value.Value]) -> Bool {
  eval_fast_node(program, program.root, row) == 1
}

pure reorder_children(program: FastProgram, children: List[Int], rows: List[List[value.Value]], is_and: Bool) -> List[Int] {
  var scores: List[Int] = []
  var high = -1
  var low = 1000000
  for child in children {
    var score = 0
    for row in rows {
      let truth = eval_fast_node(program, child, row)
      if is_and {
        if truth == 0 { score += 1 }
      } else {
        if truth == 1 { score += 1 }
      }
    }
    if score > high { high = score }
    if score < low { low = score }
    scores += [score]
  }
  if high == low { return children }
  var order: List[Int] = []
  var i = 0
  while i < children.len() {
    let key = i
    let key_score = scores[key]
    order += [key]
    var b = order.len() - 2
    while b >= 0 and scores[order[b]] < key_score {
      order[b + 1] = order[b]
      b -= 1
    }
    order[b + 1] = key
    i += 1
  }
  var out: List[Int] = []
  for item in order {
    out += [children[item]]
  }
  out
}

## Reorders the children of wide AND/OR nodes so the children that short-circuit most often on the sample rows evaluate first; AND and OR are commutative in three-valued logic, so results are unchanged.
export pure reorder_program(program: FastProgram, rows: List[List[value.Value]]) -> FastProgram {
  if rows.len() == 0 { return program }
  var nodes: List[PredNode] = []
  for node in program.nodes {
    match node {
      PredAnd(children) => if children.len() >= 3 {
        nodes += [PredAnd(reorder_children(program, children, rows, true))]
      } else {
        nodes += [node]
      },
      PredOr(children) => if children.len() >= 3 {
        nodes += [PredOr(reorder_children(program, children, rows, false))]
      } else {
        nodes += [node]
      },
      else => { nodes += [node] },
    }
  }
  FastProgram(kinds: program.kinds, cols: program.cols, ops: program.ops, ivals: program.ivals, ivals2: program.ivals2, rvals: program.rvals, rvals2: program.rvals2, ival_lists: program.ival_lists, rval_lists: program.rval_lists, negations: program.negations, metas: program.metas, nodes: nodes, root: program.root, child_codes: build_child_codes(nodes))
}

pure between_fallback(meta: FilterMeta, subject: value.Value, low: value.Value, high: value.Value, negated: Bool) -> value.Truth {
  let left_truth = compare_truth_fast(meta.aff_low, ast.GreaterEqual, subject, low, meta.coll_low)
  let right_truth = compare_truth_fast(meta.aff_high, ast.LessEqual, subject, high, meta.coll_high)
  var combined = value.IsUnknown
  if left_truth == value.IsFalse or right_truth == value.IsFalse {
    combined = value.IsFalse
  } else if left_truth == value.IsTrue and right_truth == value.IsTrue {
    combined = value.IsTrue
  }
  if negated {
    if combined == value.IsTrue { value.IsFalse } else if combined == value.IsFalse { value.IsTrue } else { value.IsUnknown }
  } else {
    combined
  }
}

## One conjunct of a compiled filter comparing an inner row column with an outer-only expression.
export type InnerComparison = {column: Int, op: ast.BinaryOp, affinity: value.Affinity, collation: value.Collation, outer: FExpr}

## Whether expr reads a column from the given scope depth.
export pure references_depth(expr: FExpr, depth: Int) -> Bool {
  match expr {
    FLiteral(_) => false,
    FLitAffinity(_, _) => false,
    FBoolean(_) => false,
    FParameter(_) => false,
    FColumn(d, _, _, _) => d == depth,
    FColumnConst(_, d, _, _, _, _) => d == depth,
    FColumnIsNull(d, _, _) => d == depth,
    FUnary(_, inner, _, _) => references_depth(inner, depth),
    FCollate(inner, _) => references_depth(inner, depth),
    FCompare(_, left, right, _, _, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FIs(left, right, _, _, _, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FIsTruth(left, _, _, _, _) => references_depth(left, depth),
    FBoolOf(left, _, _) => references_depth(left, depth),
    FLogicalChain(items, _, _, _) => {
      for item in items {
        if references_depth(item, depth) { return true }
      }
      false
    },
    FArith(_, left, right, _, _) => references_depth(left, depth) or references_depth(right, depth),
    FBetween(subject, low, high, _, _, _, _, _, _, _) => references_depth(subject, depth) or references_depth(low, depth) or references_depth(high, depth),
    FInList(subject, items, _, _, _, _, _) => {
      if references_depth(subject, depth) { return true }
      for item in items {
        if references_depth(item, depth) { return true }
      }
      false
    },
    FInSubquery(subject, _, _, _, _) => references_depth(subject, depth),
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
    FLogicalChain(items, is_and, _, _) => {
      if !is_and { return null }
      var out: List[InnerComparison] = []
      for item in items {
        let part = conjunct_comparisons(item)
        if part == null { return null }
        out += part ?? []
      }
      return out
    },
    FColumnConst(op, depth, position, affinity, collation, literal_item) => {
      if depth != 0 { return null }
      return [InnerComparison(column: position, op: op, affinity: affinity, collation: collation, outer: FLiteral(literal_item))]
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
  compare_truth_fast(affinity_kind, op, left, right, collation)
}
