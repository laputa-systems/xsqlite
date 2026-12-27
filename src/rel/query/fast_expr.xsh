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

## A compiled expression node over an expression subset.
export enum FExpr {
  FLiteral(value.Value),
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
  bytes.from_text(text).lower().utf8() ?? text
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
  match left_value {
    value.SqlNull => { return value.IsUnknown },
    value.SqlInt(li) => match right_value {
      value.SqlInt(ri) => {
        let order = if li < ri { -1 } else if li > ri { 1 } else { 0 }
        return holds_truth(op, order)
      },
      else => {},
    },
    value.SqlReal(lr) => {
      if lr != lr { return value.IsUnknown }
      match right_value {
        value.SqlReal(rr) => {
          if rr != rr { return value.IsUnknown }
          let order = if lr < rr { -1 } else if lr > rr { 1 } else { 0 }
          return holds_truth(op, order)
        },
        else => {},
      }
    },
    else => {},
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

pure compile_marker(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[InMembership?]) -> CompiledNode? {
  let marker = subquery.in_marker(expr)
  if marker == null { return null }
  let info = marker ?? subquery.InMarker(subject: ast.Literal(value.SqlNull), index: 0, negated: false, collation: null)
  if info.index < 0 or info.index >= subqueries.len() { return null }
  let membership_opt = subqueries[info.index]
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

pure compile_node(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[InMembership?]) -> CompiledNode? {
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

pure compile_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[InMembership?]) -> CompiledNode? {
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

pure compile_logical_binary(is_and: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[InMembership?]) -> CompiledNode? {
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

pure compile_comparison_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[InMembership?]) -> CompiledNode? {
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

pure compile_is_binary(negated: Bool, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[InMembership?]) -> CompiledNode? {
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

pure compile_arithmetic_binary(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, scopes: List[relation.Scope], original: ast.Expr, subqueries: List[InMembership?]) -> CompiledNode? {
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

## Compiles expr for scopes into a fast tree, or null when any node is outside the supported subset.
export pure compile(expr: ast.Expr, scopes: List[relation.Scope], subqueries: List[InMembership?]) -> FExpr? {
  let compiled = compile_node(expr, scopes, subqueries)
  if compiled == null { return null }
  let node = compiled ?? CompiledNode(expr: FLiteral(value.SqlNull), syn: null, truth: null)
  let out: FExpr? = node.expr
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

## One conjunct of a compiled filter comparing an inner row column with an outer-only expression.
export type InnerComparison = {column: Int, op: ast.BinaryOp, affinity: value.Affinity, collation: value.Collation, outer: FExpr}

## Whether expr reads a column from the given scope depth.
export pure references_depth(expr: FExpr, depth: Int) -> Bool {
  match expr {
    FLiteral(_) => false,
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
